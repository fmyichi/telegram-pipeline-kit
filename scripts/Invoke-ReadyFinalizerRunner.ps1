<#
.SYNOPSIS
  Ready Finalizer Runner — authorized READY_FOR_FINALIZE -> Finalizer DryRun then Apply.

.DESCRIPTION
  Proves the local publication decision (DISPATCH-027; written only by
  Publish-GitHubResidentReadyJob.ps1) for the exact job_id + READY fingerprint before
  invoking the repository-owned Pipeline Finalizer. Telegram approval is execution-only.
  Does not stage/commit/push itself. Not a generic shell/command runner.
  No Task Scheduler registration. No daemon.

.EXAMPLE
  powershell -NoProfile -ExecutionPolicy Bypass -File .\scripts\Invoke-ReadyFinalizerRunner.ps1 `
    -ReportPath .\docs\reports\example.md -ExpectedJobId JOB-X
#>
[CmdletBinding()]
param(
    [string]$ReportPath = '',
    [string]$ExpectedJobId = '',
    [string]$RepoRoot = '',
    [switch]$DiscoverReports,
    [switch]$SkipTelegram,
    [switch]$InjectTelegramFail,
    [switch]$StopAfterDryRun
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$here = Split-Path -Parent $PSCommandPath
. (Join-Path $here 'ApprovalGateCommon.ps1')
. (Join-Path $here 'PipelineFinalizerCommon.ps1')
. (Join-Path $here 'ReadyFinalizerRunnerCommon.ps1')
. (Join-Path $here 'PublicationDecisionCommon.ps1')

function Write-Run([string]$m) { Write-Host $m }

function Get-RepoRoot([string]$Hint) {
    if (-not [string]::IsNullOrWhiteSpace($Hint)) {
        return (Get-FinalizerNormalizedPath (Resolve-Path -LiteralPath $Hint).Path)
    }
    return (Get-FinalizerNormalizedPath (Resolve-Path -LiteralPath (Join-Path $here '..')).Path)
}

function Emit-RunnerResult {
    param(
        [string]$Result,
        [string]$Reason = '',
        [hashtable]$Extra = $null
    )
    Write-Run ("RUNNER_RESULT={0}" -f $Result)
    if (-not [string]::IsNullOrWhiteSpace($Reason)) {
        Write-Run ("REASON={0}" -f $Reason)
    }
    if ($null -ne $Extra) {
        foreach ($k in ($Extra.Keys | Sort-Object)) {
            Write-Run ("{0}={1}" -f $k, $Extra[$k])
        }
    }
}

$lock = $null
$repo = $null
try {
    $repo = Get-RepoRoot -Hint $RepoRoot
    Write-Run ("RUNNER_REPO={0}" -f $repo)

    # Stamp ExpectedRepo from the installation binding before identity compare
    # (DISPATCH-023 / TRIAL-011). Fail closed when binding cannot resolve.
    if (-not (Get-Command Initialize-PipelineRepoBindingForProcess -ErrorAction SilentlyContinue)) {
        Emit-RunnerResult -Result 'BLOCKED_NEEDS_ALPHA' -Reason 'BINDING_HELPER_MISSING'
        exit 4
    }
    $bind = Initialize-PipelineRepoBindingForProcess -RepoRoot $repo
    if (-not $bind.Ok) {
        Emit-RunnerResult -Result 'BLOCKED_NEEDS_ALPHA' -Reason ('BINDING_' + [string]$bind.Reason)
        exit 4
    }
    Write-Run ("REPO_BINDING repo={0} source={1}" -f $bind.Repo, $bind.Source)

    $id = Get-FinalizerRepoIdentity -RepoRoot $repo
    if (-not $id.Ok -or $id.Identity -ne $script:PipelineFinalizerExpectedRepo) {
        Emit-RunnerResult -Result 'BLOCKED_NEEDS_ALPHA' -Reason 'REPO_IDENTITY_MISMATCH' `
            -Extra @{ OBSERVED = $id.Identity }
        exit 4
    }

    if ($DiscoverReports -and -not [string]::IsNullOrWhiteSpace($ReportPath)) {
        Emit-RunnerResult -Result 'BLOCKED_NEEDS_ALPHA' -Reason 'INPUT_MODE_CONFLICT' `
            -Extra @{ DETAIL = 'Pass either -ReportPath or -DiscoverReports, not both.' }
        exit 2
    }
    if (-not $DiscoverReports -and [string]::IsNullOrWhiteSpace($ReportPath)) {
        Emit-RunnerResult -Result 'BLOCKED_NEEDS_ALPHA' -Reason 'INPUT_REQUIRED' `
            -Extra @{ DETAIL = 'Pass -ReportPath <path> or -DiscoverReports.' }
        exit 2
    }

    $lockPath = Get-ReadyRunnerLockPath -Repo $repo
    try {
        $lock = Enter-ReadyRunnerLock -LockPath $lockPath -TimeoutMs 8000
    }
    catch {
        Emit-RunnerResult -Result 'BLOCKED_NEEDS_ALPHA' -Reason 'LOCK_BUSY'
        exit 5
    }

    $approvalPath = Get-ApprovalStatePath -Repo $repo
    $approval = Read-ApprovalState -Path $approvalPath
    $statePath = Get-ReadyRunnerStatePath -Repo $repo
    $rstate = Read-ReadyRunnerState -Path $statePath

    $reportFull = ''
    if ($DiscoverReports) {
        $disc = Find-EligibleReadyReports -RepoRoot $repo -ApprovalState $approval
        if (-not $disc.Ok) {
            Emit-RunnerResult -Result 'BLOCKED_NEEDS_ALPHA' -Reason $disc.Reason `
                -Extra @{ COUNT = @($disc.Candidates).Count }
            if (-not $SkipTelegram) {
                $n = Send-RunnerBlockedNotification -JobId $(if ($ExpectedJobId) { $ExpectedJobId } else { 'UNKNOWN' }) `
                    -Reason $disc.Reason -ForceFail:$InjectTelegramFail
                Write-Run ("BLOCK_NOTIFY ok={0} reason={1}" -f $n.Ok, $n.Reason)
            }
            exit 4
        }
        $reportFull = [string]$disc.Candidates[0].ReportPath
        if ([string]::IsNullOrWhiteSpace($ExpectedJobId)) {
            $ExpectedJobId = [string]$disc.Candidates[0].JobId
        }
        Write-Run 'DISCOVERY=SINGLE_ELIGIBLE'
    }
    else {
        if (-not (Test-Path -LiteralPath $ReportPath)) {
            Emit-RunnerResult -Result 'BLOCKED_NEEDS_ALPHA' -Reason 'REPORT_MISSING'
            exit 3
        }
        $reportFull = (Resolve-Path -LiteralPath $ReportPath).Path
    }

    $reportRel = ConvertTo-RepoRelativePath -RepoRoot $repo -Path $reportFull
    if ($null -eq $reportRel) {
        Emit-RunnerResult -Result 'BLOCKED_NEEDS_ALPHA' -Reason 'REPORT_OUTSIDE_REPO'
        exit 3
    }
    $reportRel = (Normalize-AllowPathToken $reportRel).ToLowerInvariant()
    Write-Run ("REPORT={0}" -f $reportRel)

    $raw = Get-Content -LiteralPath $reportFull -Raw -Encoding UTF8
    $parsed = Parse-ReadyForFinalizeReport -ReportText $raw `
        -ExpectedJobId $ExpectedJobId -ExpectedWorkspace $repo `
        -ExpectedRepo $script:PipelineFinalizerExpectedRepo
    if (-not $parsed.Ok) {
        $extra = @{}
        if ($parsed.PSObject.Properties['Detail'] -and -not [string]::IsNullOrWhiteSpace([string]$parsed.Detail)) {
            $extra['DETAIL'] = [string]$parsed.Detail
        }
        Emit-RunnerResult -Result 'BLOCKED_NEEDS_ALPHA' -Reason $parsed.Reason -Extra $extra
        if (-not $SkipTelegram) {
            $n = Send-RunnerBlockedNotification -JobId $(if ($ExpectedJobId) { $ExpectedJobId } else { 'UNKNOWN' }) `
                -Reason $parsed.Reason -ForceFail:$InjectTelegramFail
            Write-Run ("BLOCK_NOTIFY ok={0} reason={1}" -f $n.Ok, $n.Reason)
        }
        exit 4
    }
    $ready = @{}
    foreach ($k in $parsed.Data.Keys) { $ready[$k] = $parsed.Data[$k] }
    $jobId = [string]$ready['job_id']
    Write-Run ("JOB_ID={0}" -f $jobId)
    Write-Run 'READY_BLOCK=OK'

    $readyFp = Get-ReadyFingerprint -Ready $ready
    $liveJob = Get-LiveJobInboxSha256 -RepoRoot $repo -JobId $jobId
    if (-not $liveJob.Ok) {
        Emit-RunnerResult -Result 'BLOCKED_NEEDS_ALPHA' -Reason $liveJob.Reason
        exit 4
    }
    Write-Run ("JOB_INBOX={0}" -f $liveJob.Path)

    # DISPATCH-027: Telegram approval authorizes execution only; publication needs the
    # local decision record for this exact job_id + READY fingerprint.
    $auth = Test-PublicationDecisionAuthorization -RepoRoot $repo -JobId $jobId `
        -ReadyFingerprint $readyFp -LiveJobSha256 $liveJob.Sha256
    if (-not $auth.Ok) {
        Emit-RunnerResult -Result 'BLOCKED_NEEDS_ALPHA' -Reason $auth.Reason `
            -Extra @{ AUTHORIZATION_SOURCE = 'publication_decision' }
        # A parked Job awaiting the operator's decision is not an alert.
        if (-not $SkipTelegram -and [string]$auth.Reason -ne 'PUBLICATION_NOT_DECIDED') {
            $n = Send-RunnerBlockedNotification -JobId $jobId -Reason $auth.Reason -ForceFail:$InjectTelegramFail
            Write-Run ("BLOCK_NOTIFY ok={0} reason={1}" -f $n.Ok, $n.Reason)
        }
        exit 4
    }
    Write-Run ("AUTHORIZATION=OK source=publication_decision decided_at={0}" -f $auth.DecidedAt)

    # Bind approval path metadata when present.
    $apprRec = $null
    if ($null -ne $approval -and $null -ne $approval.jobs -and $approval.jobs.ContainsKey($jobId)) {
        $apprRec = $approval.jobs[$jobId]
    }
    $apprPath = [string](Get-JobProperty $apprRec 'path')
    if (-not [string]::IsNullOrWhiteSpace($apprPath)) {
        $normAppr = (Normalize-AllowPathToken $apprPath).ToLowerInvariant()
        $normLive = (Normalize-AllowPathToken $liveJob.Path).ToLowerInvariant()
        if ($normAppr -ne $normLive) {
            Emit-RunnerResult -Result 'BLOCKED_NEEDS_ALPHA' -Reason 'JOB_PATH_MISMATCH' `
                -Extra @{ EXPECTED = $normAppr; OBSERVED = $normLive }
            exit 4
        }
    }
    $targetAgent = [string](Get-JobProperty $apprRec 'target_agent')
    if (-not [string]::IsNullOrWhiteSpace($targetAgent) -and $targetAgent -ne 'gamma') {
        Emit-RunnerResult -Result 'BLOCKED_NEEDS_ALPHA' -Reason 'TARGET_AGENT_NOT_PERMITTED' `
            -Extra @{ OBSERVED = $targetAgent }
        exit 4
    }

    $same = Test-SameRunnerAttempt -State $rstate -JobId $jobId -ReportRel $reportRel `
        -ReadyFp $readyFp -JobSha $liveJob.Sha256
    if ($same -and ([string]$rstate['status'] -eq 'FINALIZED' -or [string]$rstate['status'] -eq 'ALREADY_FINALIZED')) {
        Emit-RunnerResult -Result 'ALREADY_FINALIZED' -Reason '' -Extra @{
            COMMIT = [string]$rstate['finalizer_commit']
            JOB_ID = $jobId
        }
        exit 0
    }
    if (-not $same -and -not [string]::IsNullOrWhiteSpace([string]$rstate['job_id']) `
            -and [string]$rstate['status'] -ne 'IDLE' -and [string]$rstate['job_id'] -ne $jobId) {
        $cleared = Clear-StaleReadyRunnerStateIfOtherJobTerminal -RepoRoot $repo
        if ([bool]$cleared.Archived) {
            $rstate = Read-ReadyRunnerState -Path (Get-ReadyRunnerStatePath -Repo $repo)
        }
    }
    if (-not $same -and -not [string]::IsNullOrWhiteSpace([string]$rstate['job_id']) `
            -and [string]$rstate['status'] -ne 'IDLE' -and [string]$rstate['job_id'] -ne $jobId) {
        Emit-RunnerResult -Result 'BLOCKED_NEEDS_ALPHA' -Reason 'STALE_RUNNER_STATE_OTHER_JOB' `
            -Extra @{ STATE_JOB = [string]$rstate['job_id'] }
        exit 4
    }
    if (-not $same -and [string]$rstate['status'] -eq 'FINALIZED' `
            -and -not [string]::IsNullOrWhiteSpace([string]$rstate['ready_fingerprint']) `
            -and [string]$rstate['ready_fingerprint'] -ne $readyFp) {
        Emit-RunnerResult -Result 'BLOCKED_NEEDS_ALPHA' -Reason 'READY_FINGERPRINT_MISMATCH_STATE'
        exit 4
    }

    $priorCommit = ''
    if ($same) { $priorCommit = [string]$rstate['finalizer_commit'] }
    $rstate = [ordered]@{
        version           = 1
        job_id            = $jobId
        report_rel        = $reportRel
        ready_fingerprint = $readyFp
        job_sha256        = $liveJob.Sha256
        status            = 'AUTHORIZED'
        dry_run_ok        = $false
        apply_result      = ''
        finalizer_commit  = $priorCommit
        notify_ok         = $false
        notify_error      = ''
        updated_at        = ''
    }
    Save-ReadyRunnerState -Path $statePath -State $rstate
    Write-Run 'STATE=AUTHORIZED'

    # If Finalizer already finalized this exact READY, skip DryRun (base SHA in Report is pre-finalize)
    # and invoke Apply for idempotent ALREADY_FINALIZED / notify retry only.
    $fstate = Read-FinalizerState -Path (Get-FinalizerStatePath -Repo $repo)
    $fVerify = ($fstate['verify_ok'] -eq $true) -or ([string]$fstate['verify_ok'] -eq 'True')
    $fSame = ([string]$fstate['job_id'] -eq $jobId) `
        -and ([string]$fstate['ready_fingerprint'] -eq $readyFp) `
        -and ([string]$fstate['status'] -eq 'FINALIZED') `
        -and $fVerify
    if ($fSame) {
        Write-Run 'PHASE=FINALIZER_ALREADY_FINALIZED_SHORTCUT'
        Write-Run 'PHASE=FINALIZER_APPLY'
        $rstate['status'] = 'APPLYING'
        $rstate['dry_run_ok'] = $true
        Save-ReadyRunnerState -Path $statePath -State $rstate
        $apply = Invoke-KnownPipelineFinalizer -RepoRoot $repo -ReportPath $reportFull `
            -ExpectedJobId $jobId -Mode Apply -SkipTelegram:$SkipTelegram -InjectTelegramFail:$InjectTelegramFail
        Write-Run ("FINALIZER_APPLY_EXIT={0}" -f $apply.ExitCode)
        Write-Run ("FINALIZER_APPLY_RESULT={0}" -f $apply.Result)
        if ($apply.Result -eq 'FINALIZED' -or $apply.Result -eq 'ALREADY_FINALIZED') {
            $term = $(if ($apply.Result -eq 'ALREADY_FINALIZED') { 'ALREADY_FINALIZED' } else { 'FINALIZED' })
            $rstate['status'] = $term
            $rstate['apply_result'] = $apply.Result
            $rstate['finalizer_commit'] = $apply.Commit
            $rstate['notify_ok'] = $true
            Save-ReadyRunnerState -Path $statePath -State $rstate
            Emit-RunnerResult -Result $term -Reason '' -Extra @{
                COMMIT = $apply.Commit
                JOB_ID = $jobId
                FINALIZER_RESULT = $apply.Result
            }
            exit 0
        }
        $rstate['status'] = 'FAILED_SAFE'
        $rstate['apply_result'] = $apply.Result
        Save-ReadyRunnerState -Path $statePath -State $rstate
        Emit-RunnerResult -Result 'FAILED_SAFE' -Reason 'APPLY_NOT_FINALIZED' `
            -Extra @{ FINALIZER_RESULT = $apply.Result; FINALIZER_REASON = $apply.Reason }
        exit 6
    }

    # Crash recovery: always re-run DryRun (cheap, fail-closed) for non-finalized attempts.
    Write-Run 'PHASE=FINALIZER_DRY_RUN'
    $dry = Invoke-KnownPipelineFinalizer -RepoRoot $repo -ReportPath $reportFull `
        -ExpectedJobId $jobId -Mode DryRun -SkipTelegram:$SkipTelegram
    Write-Run ("FINALIZER_DRY_EXIT={0}" -f $dry.ExitCode)
    Write-Run ("FINALIZER_DRY_RESULT={0}" -f $dry.Result)
    if ($dry.Result -ne 'DRY_RUN_READY') {
        $rstate['status'] = 'BLOCKED_NEEDS_ALPHA'
        $rstate['dry_run_ok'] = $false
        Save-ReadyRunnerState -Path $statePath -State $rstate
        $blockExtra = @{ FINALIZER_RESULT = $dry.Result; FINALIZER_REASON = $dry.Reason }
        # DISPATCH-029 Change 7: when dry-run fails on BASE_SHA_MISMATCH, log full SHAs.
        if ([string]$dry.Reason -eq 'BASE_SHA_MISMATCH' -or [string]$dry.Output -match 'REASON=BASE_SHA_MISMATCH') {
            $expSha = ''
            $locSha = ''
            if ([string]$dry.Output -match '(?m)^EXPECTED_BASE_SHA=([a-fA-F0-9]{7,40})\s*$') {
                $expSha = $Matches[1].Trim().ToLowerInvariant()
            }
            if ([string]$dry.Output -match '(?m)^LOCAL_HEAD_SHA=([a-fA-F0-9]{7,40})\s*$') {
                $locSha = $Matches[1].Trim().ToLowerInvariant()
            }
            elseif ([string]$dry.Output -match '(?m)^LOCAL_HEAD=([a-fA-F0-9]{7,40})\s*$') {
                $locSha = $Matches[1].Trim().ToLowerInvariant()
            }
            if (-not [string]::IsNullOrWhiteSpace($expSha)) { $blockExtra['EXPECTED_BASE_SHA'] = $expSha }
            if (-not [string]::IsNullOrWhiteSpace($locSha)) { $blockExtra['LOCAL_HEAD_SHA'] = $locSha }
            Write-Run ("DRY_RUN_BASE_SHA_MISMATCH expected_base_sha={0} local_head_sha={1}" -f $expSha, $locSha)
        }
        Emit-RunnerResult -Result 'BLOCKED_NEEDS_ALPHA' -Reason 'DRY_RUN_NOT_READY' -Extra $blockExtra
        if (-not $SkipTelegram) {
            $n = Send-RunnerBlockedNotification -JobId $jobId -Reason ('DRY_RUN_' + $dry.Reason) `
                -ForceFail:$InjectTelegramFail
            Write-Run ("BLOCK_NOTIFY ok={0} reason={1}" -f $n.Ok, $n.Reason)
        }
        exit 4
    }
    $rstate['status'] = 'DRY_RUN_READY'
    $rstate['dry_run_ok'] = $true
    Save-ReadyRunnerState -Path $statePath -State $rstate
    Write-Run 'STATE=DRY_RUN_READY'

    if ($StopAfterDryRun) {
        Emit-RunnerResult -Result 'DRY_RUN_READY' -Reason 'STOP_AFTER_DRY_RUN' -Extra @{ JOB_ID = $jobId }
        exit 0
    }

    Write-Run 'PHASE=FINALIZER_APPLY'
    $rstate['status'] = 'APPLYING'
    Save-ReadyRunnerState -Path $statePath -State $rstate

    $apply = Invoke-KnownPipelineFinalizer -RepoRoot $repo -ReportPath $reportFull `
        -ExpectedJobId $jobId -Mode Apply -SkipTelegram:$SkipTelegram -InjectTelegramFail:$InjectTelegramFail
    Write-Run ("FINALIZER_APPLY_EXIT={0}" -f $apply.ExitCode)
    Write-Run ("FINALIZER_APPLY_RESULT={0}" -f $apply.Result)

    if ($apply.Result -eq 'FINALIZED' -or $apply.Result -eq 'ALREADY_FINALIZED') {
        $term = $(if ($apply.Result -eq 'ALREADY_FINALIZED') { 'ALREADY_FINALIZED' } else { 'FINALIZED' })
        $rstate['status'] = $term
        $rstate['apply_result'] = $apply.Result
        $rstate['finalizer_commit'] = $apply.Commit
        $rstate['notify_ok'] = $true
        Save-ReadyRunnerState -Path $statePath -State $rstate
        Emit-RunnerResult -Result $term -Reason '' -Extra @{
            COMMIT = $apply.Commit
            JOB_ID = $jobId
            FINALIZER_RESULT = $apply.Result
        }
        exit 0
    }

    $rstate['status'] = 'FAILED_SAFE'
    $rstate['apply_result'] = $apply.Result
    Save-ReadyRunnerState -Path $statePath -State $rstate
    # DISPATCH-083: origin drift stays in the BASE_SHA_DRIFT family so the
    # post-approval wait can send one Blocked notice and Publish can rebase.
    # Do not fold it into APPLY_NOT_FINALIZED, and do not send a second notice.
    if ([string]$apply.Reason -eq 'BASE_SHA_DRIFT') {
        $driftExtra = @{ FINALIZER_RESULT = $apply.Result; FINALIZER_REASON = $apply.Reason }
        $namedPaths = ''
        if ([string]$apply.Output -match '(?m)^NONBENIGN_PATHS=(.*)$') { $namedPaths = $Matches[1].Trim() }
        if (-not [string]::IsNullOrWhiteSpace($namedPaths)) { $driftExtra['NONBENIGN_PATHS'] = $namedPaths }
        Emit-RunnerResult -Result 'FAILED_SAFE' -Reason 'BASE_SHA_DRIFT' -Extra $driftExtra
        exit 6
    }
    Emit-RunnerResult -Result 'FAILED_SAFE' -Reason 'APPLY_NOT_FINALIZED' `
        -Extra @{ FINALIZER_RESULT = $apply.Result; FINALIZER_REASON = $apply.Reason }
    if (-not $SkipTelegram) {
        $n = Send-RunnerBlockedNotification -JobId $jobId -Reason ('APPLY_' + $apply.Reason) `
            -ForceFail:$InjectTelegramFail
        Write-Run ("BLOCK_NOTIFY ok={0} reason={1}" -f $n.Ok, $n.Reason)
    }
    exit 6
}
catch {
    Emit-RunnerResult -Result 'FAILED_SAFE' -Reason 'SCRIPT_ERROR' `
        -Extra @{ DETAIL = $_.Exception.Message }
    exit 1
}
finally {
    Exit-ReadyRunnerLock $lock
}
