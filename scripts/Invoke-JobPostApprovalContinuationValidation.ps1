<#
.SYNOPSIS
  LocalValidation for JobPostApprovalContinuation (APPROVED → Ready Runner/Finalizer).
#>
[CmdletBinding()]
param([string]$RepoRoot = '')

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$here = Split-Path -Parent $PSCommandPath
. (Join-Path $here 'RepoBindingCommon.ps1')
. (Join-Path $here 'ApprovalGateCommon.ps1')
. (Join-Path $here 'PipelineFinalizerCommon.ps1')
. (Join-Path $here 'ReadyFinalizerRunnerCommon.ps1')
. (Join-Path $here 'TypedExecutorBridgeCommon.ps1')
. (Join-Path $here 'AgentTaskBridgeCommon.ps1')
. (Join-Path $here 'JobIntakeCommon.ps1')
. (Join-Path $here 'JobLifecycleContinuationCommon.ps1')
. (Join-Path $here 'PublicationDecisionCommon.ps1')
. (Join-Path $here 'JobPostApprovalContinuationCommon.ps1')
# Fixture tip is local refs/remotes/origin/main — do not fetch real origin.
$script:JobPostApprovalSkipCanonicalFetch = $true

function Write-Val([string]$m) { Write-Host $m }

function Get-MainRepo([string]$Hint) {
    if (-not [string]::IsNullOrWhiteSpace($Hint)) {
        return (Get-FinalizerNormalizedPath (Resolve-Path -LiteralPath $Hint).Path)
    }
    return (Get-FinalizerNormalizedPath (Resolve-Path -LiteralPath (Join-Path $here '..')).Path)
}

function New-FxJobMd {
    param(
        [string]$InboxDir,
        [string]$JobId,
        [string]$Allow = 'docs/fixtures/job-intake/smoke.md',
        [string]$Type = 'full_e2e_validation',
        [string]$Publication = ''
    )
    $lines = @(
        '---',
        "job_id: $JobId",
        'created_at: 2026-10-05T23:00:00+09:00',
        'created_by: alpha',
        'target_agent: gamma',
        "type: $Type",
        "intake_allow_paths: $Allow"
    )
    if (-not [string]::IsNullOrWhiteSpace($Publication)) { $lines += ("publication: " + $Publication) }
    $lines += @('---', '', '# Fixture post-approval continuation job', '')
    $body = $lines -join "`n"
    $path = Join-Path $InboxDir ($JobId + '.md')
    $utf8 = New-Object System.Text.UTF8Encoding $false
    [System.IO.File]::WriteAllText($path, $body + "`n", $utf8)
    return (Get-Sha256HexFromText ($body + "`n"))
}

function Write-AgentOk {
    param(
        [string]$RepoRoot, [string]$Rid, [string]$JobId, [object]$Paths,
        [string]$Status = 'SUCCEEDED', [string]$Kind = 'completed_edit',
        [hashtable]$Diagnostics = $null
    )
    Initialize-AgentTaskBridgeSpool $RepoRoot
    $inner = [ordered]@{
        schema_version = 1; request_id = $Rid; attempt_id = ('att-' + $Rid); job_id = $JobId
        status = $Status; outcome = @{ kind = $Kind }; summary = 'ok'
        changed_paths = $Paths; selected_adapter_id = 'fixture_v1'
    }
    if ($null -ne $Diagnostics) {
        $inner['diagnostics'] = $Diagnostics
    }
    $payload = [ordered]@{
        schema_version = 1; component = 'agent-task-bridge'; request_id = $Rid
        status = $Status; reason = ''; exit_code = 0
        result = [ordered]@{
            schema_version = 1; operation = 'START_TASK'; status = $Status; request_id = $Rid
            result = [ordered]@{ attempt_id = ('att-' + $Rid); task_status = $Status; result = $inner }
        }
    }
    [void](Write-AgentTaskBridgeResultArtifact -RepoRoot $RepoRoot -RequestId $Rid -Payload $payload)
}

function Write-TypedOk {
    param([string]$RepoRoot, [string]$Rid, [string]$Status = 'SUCCEEDED', [bool]$Passed = $true)
    Initialize-TypedBridgeSpool $RepoRoot
    $payload = [ordered]@{
        schema_version = 1; component = 'typed-executor-bridge'; request_id = $Rid
        status = $Status; reason = ''; exit_code = $(if ($Passed) { 0 } else { 1 })
        result = [ordered]@{
            schema_version = 1; operation = 'RUN_VALIDATION'; status = $Status; request_id = $Rid
            result = @{ suite = 'approval_gate_local'; exit_code = $(if ($Passed) { 0 } else { 1 }); passed = $Passed }
        }
    }
    [void](Write-TypedBridgeResultArtifact -RepoRoot $RepoRoot -RequestId $Rid -Payload $payload)
}

function Set-FxApproval {
    param([string]$RepoRoot, [string]$JobId, [string]$Sha, [string]$Status = 'APPROVED', [string]$Decision = 'approve', [bool]$Used = $true)
    $path = Get-ApprovalStatePath -Repo $RepoRoot
    $st = Read-ApprovalState -Path $path
    Set-ApprovalJob -State $st -JobId $JobId -Fields @{
        status      = $Status
        decision    = $Decision
        used        = $Used
        used_at     = (Get-Date).ToString('o')
        approved_at = (Get-Date).ToString('o')
        job_sha256  = $Sha
        notified    = $true
        path        = ('jobs/inbox/' + $JobId + '.md')
        type        = 'full_e2e_validation'
        target_agent = 'gamma'
        reason      = ''
    }
    Save-ApprovalState -Path $path -State $st
}

function New-AwaitRec {
    param(
        [string]$JobId, [string]$Rid, [string]$TypedRid, [string]$Sha, [string]$BaseSha,
        [string[]]$Allow = @('docs/fixtures/job-intake/smoke.md')
    )
    return [ordered]@{
        schema_version                 = 1
        job_id                         = $JobId
        content_sha256                 = $Sha
        lifecycle                      = 'AWAITING_APPROVAL'
        request_id                     = $Rid
        allow_paths                    = @($Allow)
        approval_finalize_allow_paths  = @($Allow)
        approval_expected_base_sha     = $BaseSha
        approval_live_sha256           = $Sha
        validation_request_id          = $TypedRid
        validation_status              = 'PASSED'
        approval_ready                 = $true
        approval_action_notified       = $true
        started_notified               = $true
        failed_notified                = $false
        completed_notified             = $false
        post_approval_runner_started   = $false
        post_approval_runner_done      = $false
        post_approval_blocked          = $false
    }
}

function New-MockRunner {
    param([scriptblock]$Body)
    return $Body
}

function Set-FxPublishDecisionFromPark {
    <# Operator Publish stand-in: decision bound to the READY fingerprint recorded at park time. #>
    param([string]$RepoRoot, [string]$JobId)
    $rec = Read-JobIntakeJobRecord -RepoRoot $RepoRoot -JobId $JobId
    if ($null -eq $rec) { return $false }
    if ([string](Get-JobIntakeRecProp $rec 'lifecycle') -ne 'AWAITING_PUBLICATION_DECISION') { return $false }
    $fp = [string](Get-JobIntakeRecProp $rec 'post_approval_ready_fingerprint')
    if ([string]::IsNullOrWhiteSpace($fp)) { return $false }
    $null = Write-PublicationDecisionRecord -RepoRoot $RepoRoot -JobId $JobId -ReadyFingerprint $fp `
        -JobSha256 ([string](Get-JobIntakeRecProp $rec 'content_sha256')) `
        -ReportRel ([string](Get-JobIntakeRecProp $rec 'post_approval_report_rel'))
    return $true
}

function Invoke-FxPublishForJob {
    param([string]$RepoRoot, [string]$JobId)
    $r = Invoke-JobPostApprovalContinuationForJob -RepoRoot $RepoRoot -JobId $JobId `
        -Rec (Read-JobIntakeJobRecord -RepoRoot $RepoRoot -JobId $JobId)
    if ([string]$r.Status -eq 'PARKED' -and (Set-FxPublishDecisionFromPark -RepoRoot $RepoRoot -JobId $JobId)) {
        $r = Invoke-JobPostApprovalContinuationForJob -RepoRoot $RepoRoot -JobId $JobId `
            -Rec (Read-JobIntakeJobRecord -RepoRoot $RepoRoot -JobId $JobId)
    }
    return $r
}

function Invoke-FxPublishCycle {
    param([string]$RepoRoot, [string]$JobId = '')
    if (-not [string]::IsNullOrWhiteSpace($JobId)) {
        $null = Set-FxPublishDecisionFromPark -RepoRoot $RepoRoot -JobId $JobId
    }
    $r = Invoke-JobPostApprovalContinuationCycle -RepoRoot $RepoRoot
    if ([string]$r.Status -eq 'PARKED' -and -not [string]::IsNullOrWhiteSpace([string]$r.JobId) `
            -and (Set-FxPublishDecisionFromPark -RepoRoot $RepoRoot -JobId ([string]$r.JobId))) {
        $r = Invoke-JobPostApprovalContinuationCycle -RepoRoot $RepoRoot
    }
    return $r
}

$fail = 0
$main = Get-MainRepo -Hint $RepoRoot
Write-Val 'JOB_POST_APPROVAL_CONTINUATION_LOCAL_VALIDATION=START'
Write-Val ("REPO={0}" -f $main)

$hostSrc = Get-Content -LiteralPath (Join-Path $main 'scripts\Start-PipelineControlPlaneHost.ps1') -Raw -Encoding UTF8
$postSrc = Get-Content -LiteralPath (Join-Path $main 'scripts\JobPostApprovalContinuationCommon.ps1') -Raw -Encoding UTF8
$cursorPath = Join-Path $main 'scripts\agent-adapters\cursor\CursorAgentAdapterCommon.ps1'
$cursorSrc = ''
if (Test-Path -LiteralPath $cursorPath) { $cursorSrc = Get-Content -LiteralPath $cursorPath -Raw -Encoding UTF8 }
$intakeSrc = Get-Content -LiteralPath (Join-Path $main 'scripts\JobIntakeCommon.ps1') -Raw -Encoding UTF8
$apprContSrc = Get-Content -LiteralPath (Join-Path $main 'scripts\JobApprovalContinuationCommon.ps1') -Raw -Encoding UTF8

if ($hostSrc -match 'Invoke-JobPostApprovalContinuationCycle' -and $hostSrc -match 'PHASE=POST_APPROVAL_CONTINUATION') {
    Write-Val 'VAL_HOST_POST_APPROVAL_WIRED=PASS'
} else { Write-Val 'VAL_HOST_POST_APPROVAL_WIRED=FAIL'; $fail++ }

# DISPATCH-029: park transition may emit a format-v1 COMPLETED-kind notice via
# Send-GitHubResidentDispatchLifecycleNotice / Invoke-JobIntakeLifecycleNotify.
# Still forbid a direct Send-TelegramLifecycleNotification call from PAC.
if ($postSrc -match 'Send-TelegramLifecycleNotification') {
    Write-Val 'VAL_NO_DIRECT_COMPLETED=FAIL'; $fail++
}
elseif (($postSrc -match "Kind 'COMPLETED'") -and ($postSrc -notmatch 'results parked')) {
    Write-Val 'VAL_NO_DIRECT_COMPLETED=FAIL'; $fail++
}
else { Write-Val 'VAL_NO_DIRECT_COMPLETED=PASS' }

if ($cursorSrc -match 'Invoke-JobPostApprovalContinuation' -or $intakeSrc -match 'Invoke-ReadyFinalizerRunner' `
        -or $apprContSrc -match 'Invoke-ReadyFinalizerRunner') {
    Write-Val 'VAL_NO_EMBED_FINALIZE=FAIL'; $fail++
} else { Write-Val 'VAL_NO_EMBED_FINALIZE=PASS' }

$fx = Join-Path $main ('.pipeline-local\fixtures\post-appr-cont-val-' + [guid]::NewGuid().ToString('n').Substring(0, 12))
$fxInbox = Join-Path $fx 'jobs\inbox'
$fxIntake = Join-Path $fx 'job-intake'
$fxAgent = Join-Path $fx 'agent-tasks'
$fxTyped = Join-Path $fx 'typed-executor'
$fxReports = Join-Path $fx 'docs\reports'
New-Item -ItemType Directory -Force -Path $fxInbox, $fxIntake, $fxAgent, $fxTyped, $fxReports, (Join-Path $fx '.pipeline-local') | Out-Null

# Minimal git identity for HEAD/base checks via Finalizer helpers
$safe = ($fx -replace '\\', '/')
$prevEap = $ErrorActionPreference
$ErrorActionPreference = 'Continue'
$null = & git -c ("safe.directory={0}" -f $safe) -C $fx init 2>&1
$null = & git -c ("safe.directory={0}" -f $safe) -C $fx checkout -b main 2>&1
Set-Content -LiteralPath (Join-Path $fx 'README.md') -Value "fixture`n" -Encoding UTF8
$null = & git -c ("safe.directory={0}" -f $safe) -C $fx add README.md 2>&1
$null = & git -c ("safe.directory={0}" -f $safe) -C $fx -c user.email='t@t' -c user.name='t' commit -m 'base' 2>&1
$baseSha = ((& git -c ("safe.directory={0}" -f $safe) -C $fx rev-parse HEAD 2>&1) | Out-String).Trim()
$null = & git -c ("safe.directory={0}" -f $safe) -C $fx remote add origin 'https://github.com/example/kit-repo.git' 2>&1
$null = & git -c ("safe.directory={0}" -f $safe) -C $fx update-ref refs/remotes/origin/main $baseSha 2>&1
$ErrorActionPreference = $prevEap
if ($baseSha -notmatch '^[0-9a-f]{40}$') { throw ("FIXTURE_BASE_SHA_BAD [{0}]" -f $baseSha) }

$script:JobIntakeStateOverride = $fxIntake
$script:AgentTaskBridgeSpoolOverride = $fxAgent
$script:TypedBridgeSpoolOverride = $fxTyped
$env:JOB_INTAKE_STATE_OVERRIDE = $fxIntake
$env:AGENT_TASK_BRIDGE_SPOOL_OVERRIDE = $fxAgent
$env:TYPED_BRIDGE_SPOOL_OVERRIDE = $fxTyped

$script:MockApplyCount = 0
$script:MockDryFail = $false
$script:DefaultPostApprovalRunnerInvoker = {
    param($RepoRoot, $JobId, $ReportPath)
    if ($script:MockDryFail) {
        return [pscustomobject]@{
            Ok = $false; Result = 'BLOCKED_NEEDS_ALPHA'; Reason = 'UNRELATED_WORKTREE_CHANGE'
            Commit = ''; Output = 'dryfail'; DryOk = $false; ApplyInvoked = $false
        }
    }
    $script:MockApplyCount++
    $commit = ('c' + $script:MockApplyCount.ToString() + ('0' * 38)).Substring(0, 40)
    # Write Finalizer state as FINALIZED+verify for observe/COMPLETED path tests
    $fp = Get-FinalizerStatePath -Repo $RepoRoot
    Save-FinalizerState -Path $fp -State (@{
            version               = 1
            job_id                = $JobId
            status                = 'FINALIZED'
            verify_ok             = $true
            push_ok               = $true
            created_commit_sha    = $commit
            ready_fingerprint     = 'fp'
            candidate_fingerprint = 'cf'
            report_rel            = 'docs/reports/x.md'
            base_sha              = $baseSha
            commit_message        = 'x'
            notify_ok             = $true
            notify_error          = ''
            updated_at            = (Get-Date).ToString('o')
        })
    $rp = Get-ReadyRunnerStatePath -Repo $RepoRoot
    Save-ReadyRunnerState -Path $rp -State (@{
            version = 1; job_id = $JobId; status = 'FINALIZED'; dry_run_ok = $true
            apply_result = 'FINALIZED'; finalizer_commit = $commit; report_rel = 'docs/reports/x.md'
            ready_fingerprint = 'fp'; job_sha256 = ('a' * 64); notify_ok = $true; notify_error = ''
            updated_at = ''
        })
    return [pscustomobject]@{
        Ok = $true; Result = 'FINALIZED'; Reason = ''; Commit = $commit; Output = 'mock'
        DryOk = $true; ApplyInvoked = $true
    }
}
$script:JobPostApprovalContinuationRunnerInvoker = $script:DefaultPostApprovalRunnerInvoker

try {
    Initialize-JobIntakeStore $fx | Out-Null

    # --- 1) valid AWAITING_APPROVAL + trusted APPROVED → APPROVED/VERIFIED + Apply once ---
    $job1 = 'JOB-POST-APPR-VAL-HAPPY-001'
    $rid1 = 'intake-posthappy01'
    $typed1 = Get-JobLifecycleContinuationTypedRequestId $rid1
    $sha1 = New-FxJobMd -InboxDir $fxInbox -JobId $job1
    Save-JobIntakeJobRecord -RepoRoot $fx -JobId $job1 -Rec (New-AwaitRec -JobId $job1 -Rid $rid1 -TypedRid $typed1 -Sha $sha1 -BaseSha $baseSha)
    Write-AgentOk -RepoRoot $fx -Rid $rid1 -JobId $job1 -Paths @('docs/fixtures/job-intake/smoke.md')
    Write-TypedOk -RepoRoot $fx -Rid $typed1
    Set-FxApproval -RepoRoot $fx -JobId $job1 -Sha $sha1
    $script:MockApplyCount = 0
    # DISPATCH-076: the first cycle parks and writes the auto decision. The second cycle starts the Runner.
    $r1p = Invoke-JobPostApprovalContinuationCycle -RepoRoot $fx
    $rec1p = Read-JobIntakeJobRecord -RepoRoot $fx -JobId $job1
    $dec1p = Read-PublicationDecisionRecord -RepoRoot $fx -JobId $job1
    $src1p = ''
    if ($null -ne $dec1p) { $src1p = (Get-PublicationDecisionProp $dec1p 'decision_source') }
    $r1p2 = Invoke-JobPostApprovalContinuationCycle -RepoRoot $fx
    if ($r1p.Status -eq 'PARKED' -and $r1p.Reason -eq 'PUBLICATION_NOT_DECIDED' -and $script:MockApplyCount -eq 1 `
            -and (Get-JobIntakeRecProp $rec1p 'lifecycle') -eq 'AWAITING_PUBLICATION_DECISION' `
            -and -not [string]::IsNullOrWhiteSpace([string](Get-JobIntakeRecProp $rec1p 'post_approval_ready_fingerprint')) `
            -and -not (Test-JobPostApprovalBool (Get-JobIntakeRecProp $rec1p 'post_approval_runner_started')) `
            -and $src1p -eq 'auto' -and $r1p2.Status -eq 'VERIFIED') {
        Write-Val 'VAL_PUBSEP_PARK=PASS'
    }
    else {
        Write-Val ("VAL_PUBSEP_PARK=FAIL status={0} reason={1} life={2} apply={3} again={4} source={5}" -f `
                $r1p.Status, $r1p.Reason, (Get-JobIntakeRecProp $rec1p 'lifecycle'), $script:MockApplyCount, $r1p2.Status, $src1p)
        $fail++
    }
    $r1 = Invoke-FxPublishCycle -RepoRoot $fx -JobId $job1
    $rec1 = Read-JobIntakeJobRecord -RepoRoot $fx -JobId $job1
    $life1 = Get-JobIntakeRecProp $rec1 'lifecycle'
    # The second cycle above already verified this job, so the publish helper finds nothing left to run.
    if ($r1.Status -eq 'IDLE' -and $life1 -eq 'VERIFIED' -and $script:MockApplyCount -eq 1 `
            -and (Test-JobPostApprovalBool (Get-JobIntakeRecProp $rec1 'post_approval_runner_started'))) {
        Write-Val 'VAL_AWAITING_TO_APPROVED_RUNNER=PASS'
    }
    else {
        Write-Val ("VAL_AWAITING_TO_APPROVED_RUNNER=FAIL status={0} life={1} apply={2}" -f $r1.Status, $life1, $script:MockApplyCount)
        $fail++
    }

    # --- 2) replay → duplicate Apply 0 ---
    $before = $script:MockApplyCount
    $r1b = Invoke-JobPostApprovalContinuationCycle -RepoRoot $fx
    $r1c = Invoke-JobPostApprovalContinuationForJob -RepoRoot $fx -JobId $job1 `
        -Rec (Read-JobIntakeJobRecord -RepoRoot $fx -JobId $job1)
    if ($script:MockApplyCount -eq $before -and $r1c.Status -in @('ALREADY_DONE', 'VERIFIED') `
            -and -not [bool]$r1c.RunnerStarted) {
        Write-Val 'VAL_REPLAY_NO_DUP_APPLY=PASS'
    }
    else {
        Write-Val ("VAL_REPLAY_NO_DUP_APPLY=FAIL apply={0}->{1} c={2}" -f $before, $script:MockApplyCount, $r1c.Status)
        $fail++
    }

    # --- 3) hash mismatch → no Runner ---
    $job2 = 'JOB-POST-APPR-VAL-HASH-001'
    $rid2 = 'intake-posthash01'
    $typed2 = Get-JobLifecycleContinuationTypedRequestId $rid2
    $sha2 = New-FxJobMd -InboxDir $fxInbox -JobId $job2
    Save-JobIntakeJobRecord -RepoRoot $fx -JobId $job2 -Rec (New-AwaitRec -JobId $job2 -Rid $rid2 -TypedRid $typed2 -Sha $sha2 -BaseSha $baseSha)
    Write-AgentOk -RepoRoot $fx -Rid $rid2 -JobId $job2 -Paths @('docs/fixtures/job-intake/smoke.md')
    Write-TypedOk -RepoRoot $fx -Rid $typed2
    Set-FxApproval -RepoRoot $fx -JobId $job2 -Sha ('b' * 64)
    $before = $script:MockApplyCount
    $r2 = Invoke-JobPostApprovalContinuationForJob -RepoRoot $fx -JobId $job2 `
        -Rec (Read-JobIntakeJobRecord -RepoRoot $fx -JobId $job2)
    if ($r2.Status -eq 'BLOCKED' -and $r2.Reason -eq 'JOB_HASH_MISMATCH' -and $script:MockApplyCount -eq $before) {
        Write-Val 'VAL_HASH_MISMATCH_NO_RUNNER=PASS'
    }
    else {
        Write-Val ("VAL_HASH_MISMATCH_NO_RUNNER=FAIL status={0} reason={1}" -f $r2.Status, $r2.Reason)
        $fail++
    }

    # --- 4) approval other Job only → WAITING (retryable; no sticky; no Runner) ---
    $job3 = 'JOB-POST-APPR-VAL-OTHER-001'
    $rid3 = 'intake-postother01'
    $typed3 = Get-JobLifecycleContinuationTypedRequestId $rid3
    $sha3 = New-FxJobMd -InboxDir $fxInbox -JobId $job3
    Save-JobIntakeJobRecord -RepoRoot $fx -JobId $job3 -Rec (New-AwaitRec -JobId $job3 -Rid $rid3 -TypedRid $typed3 -Sha $sha3 -BaseSha $baseSha)
    Write-AgentOk -RepoRoot $fx -Rid $rid3 -JobId $job3 -Paths @('docs/fixtures/job-intake/smoke.md')
    Write-TypedOk -RepoRoot $fx -Rid $typed3
    Set-FxApproval -RepoRoot $fx -JobId 'JOB-OTHER-APPROVAL-ROW' -Sha $sha3
    $before = $script:MockApplyCount
    $r3 = Invoke-JobPostApprovalContinuationForJob -RepoRoot $fx -JobId $job3 `
        -Rec (Read-JobIntakeJobRecord -RepoRoot $fx -JobId $job3)
    $rec3 = Read-JobIntakeJobRecord -RepoRoot $fx -JobId $job3
    $blocked3 = Test-JobPostApprovalBool (Get-JobIntakeRecProp $rec3 'post_approval_blocked')
    if ($r3.Status -eq 'WAITING' -and $r3.Reason -eq 'APPROVAL_MISSING' -and -not $blocked3 `
            -and $script:MockApplyCount -eq $before) {
        Write-Val 'VAL_APPROVAL_OTHER_JOB_NO_RUNNER=PASS'
    }
    else {
        Write-Val ("VAL_APPROVAL_OTHER_JOB_NO_RUNNER=FAIL status={0} reason={1} blocked={2}" -f $r3.Status, $r3.Reason, $blocked3)
        $fail++
    }

    # --- 5) Agent failure → no Runner ---
    $job4 = 'JOB-POST-APPR-VAL-AGENT-001'
    $rid4 = 'intake-postagent01'
    $typed4 = Get-JobLifecycleContinuationTypedRequestId $rid4
    $sha4 = New-FxJobMd -InboxDir $fxInbox -JobId $job4
    Save-JobIntakeJobRecord -RepoRoot $fx -JobId $job4 -Rec (New-AwaitRec -JobId $job4 -Rid $rid4 -TypedRid $typed4 -Sha $sha4 -BaseSha $baseSha)
    Write-AgentOk -RepoRoot $fx -Rid $rid4 -JobId $job4 -Paths @('docs/fixtures/job-intake/smoke.md') -Status 'FAILED' -Kind 'failed'
    Write-TypedOk -RepoRoot $fx -Rid $typed4
    Set-FxApproval -RepoRoot $fx -JobId $job4 -Sha $sha4
    $before = $script:MockApplyCount
    $r4 = Invoke-JobPostApprovalContinuationForJob -RepoRoot $fx -JobId $job4 `
        -Rec (Read-JobIntakeJobRecord -RepoRoot $fx -JobId $job4)
    if ($r4.Status -eq 'BLOCKED' -and $r4.Reason -match 'AGENT' -and $script:MockApplyCount -eq $before) {
        Write-Val 'VAL_AGENT_FAIL_NO_RUNNER=PASS'
    }
    else {
        Write-Val ("VAL_AGENT_FAIL_NO_RUNNER=FAIL status={0} reason={1}" -f $r4.Status, $r4.Reason)
        $fail++
    }

    # --- 6) Typed failure → no Runner ---
    $job5 = 'JOB-POST-APPR-VAL-TYPED-001'
    $rid5 = 'intake-posttyped01'
    $typed5 = Get-JobLifecycleContinuationTypedRequestId $rid5
    $sha5 = New-FxJobMd -InboxDir $fxInbox -JobId $job5
    Save-JobIntakeJobRecord -RepoRoot $fx -JobId $job5 -Rec (New-AwaitRec -JobId $job5 -Rid $rid5 -TypedRid $typed5 -Sha $sha5 -BaseSha $baseSha)
    Write-AgentOk -RepoRoot $fx -Rid $rid5 -JobId $job5 -Paths @('docs/fixtures/job-intake/smoke.md')
    Write-TypedOk -RepoRoot $fx -Rid $typed5 -Status 'FAILED' -Passed:$false
    Set-FxApproval -RepoRoot $fx -JobId $job5 -Sha $sha5
    $before = $script:MockApplyCount
    $r5 = Invoke-JobPostApprovalContinuationForJob -RepoRoot $fx -JobId $job5 `
        -Rec (Read-JobIntakeJobRecord -RepoRoot $fx -JobId $job5)
    if ($r5.Status -eq 'BLOCKED' -and $r5.Reason -eq 'TYPED_NOT_PASSED' -and $script:MockApplyCount -eq $before) {
        Write-Val 'VAL_TYPED_FAIL_NO_RUNNER=PASS'
    }
    else {
        Write-Val ("VAL_TYPED_FAIL_NO_RUNNER=FAIL status={0} reason={1}" -f $r5.Status, $r5.Reason)
        $fail++
    }

    # --- 7) previous Runner other Job FINALIZED → IDLE then DryRun/Apply ---
    $job6 = 'JOB-POST-APPR-VAL-IDLE-001'
    $rid6 = 'intake-postidle01'
    $typed6 = Get-JobLifecycleContinuationTypedRequestId $rid6
    $sha6 = New-FxJobMd -InboxDir $fxInbox -JobId $job6
    Save-JobIntakeJobRecord -RepoRoot $fx -JobId $job6 -Rec (New-AwaitRec -JobId $job6 -Rid $rid6 -TypedRid $typed6 -Sha $sha6 -BaseSha $baseSha)
    Write-AgentOk -RepoRoot $fx -Rid $rid6 -JobId $job6 -Paths @('docs/fixtures/job-intake/smoke.md')
    Write-TypedOk -RepoRoot $fx -Rid $typed6
    Set-FxApproval -RepoRoot $fx -JobId $job6 -Sha $sha6
    Save-ReadyRunnerState -Path (Get-ReadyRunnerStatePath -Repo $fx) -State (@{
            version = 1; job_id = 'JOB-OTHER-FINALIZED'; status = 'FINALIZED'; dry_run_ok = $true
            apply_result = 'FINALIZED'; finalizer_commit = ('d' * 40); report_rel = 'docs/reports/o.md'
            ready_fingerprint = 'x'; job_sha256 = ('c' * 64); notify_ok = $true; notify_error = ''
            updated_at = ''
        })
    $before = $script:MockApplyCount
    $r6 = Invoke-FxPublishForJob -RepoRoot $fx -JobId $job6
    $rs6 = Read-ReadyRunnerState -Path (Get-ReadyRunnerStatePath -Repo $fx)
    if ($r6.Status -eq 'VERIFIED' -and $script:MockApplyCount -eq ($before + 1) `
            -and [string]$rs6['job_id'] -eq $job6) {
        Write-Val 'VAL_OTHER_FINALIZED_IDLE_THEN_RUN=PASS'
    }
    else {
        Write-Val ("VAL_OTHER_FINALIZED_IDLE_THEN_RUN=FAIL status={0} rsJob={1} apply={2}" -f $r6.Status, $rs6['job_id'], $script:MockApplyCount)
        $fail++
    }

    # --- 8) previous Runner other Job non-terminal → BLOCKED, no overwrite ---
    $job7 = 'JOB-POST-APPR-VAL-STALE-001'
    $rid7 = 'intake-poststale01'
    $typed7 = Get-JobLifecycleContinuationTypedRequestId $rid7
    $sha7 = New-FxJobMd -InboxDir $fxInbox -JobId $job7
    Save-JobIntakeJobRecord -RepoRoot $fx -JobId $job7 -Rec (New-AwaitRec -JobId $job7 -Rid $rid7 -TypedRid $typed7 -Sha $sha7 -BaseSha $baseSha)
    Write-AgentOk -RepoRoot $fx -Rid $rid7 -JobId $job7 -Paths @('docs/fixtures/job-intake/smoke.md')
    Write-TypedOk -RepoRoot $fx -Rid $typed7
    Set-FxApproval -RepoRoot $fx -JobId $job7 -Sha $sha7
    Save-ReadyRunnerState -Path (Get-ReadyRunnerStatePath -Repo $fx) -State (@{
            version = 1; job_id = 'JOB-OTHER-APPLYING'; status = 'APPLYING'; dry_run_ok = $true
            apply_result = ''; finalizer_commit = ''; report_rel = 'docs/reports/o.md'
            ready_fingerprint = 'x'; job_sha256 = ('c' * 64); notify_ok = $false; notify_error = ''
            updated_at = ''
        })
    $before = $script:MockApplyCount
    $r7 = Invoke-FxPublishForJob -RepoRoot $fx -JobId $job7
    $rs7 = Read-ReadyRunnerState -Path (Get-ReadyRunnerStatePath -Repo $fx)
    if ($r7.Status -eq 'BLOCKED' -and $r7.Reason -eq 'STALE_RUNNER_STATE_OTHER_JOB_NON_TERMINAL' `
            -and [string]$rs7['job_id'] -eq 'JOB-OTHER-APPLYING' -and [string]$rs7['status'] -eq 'APPLYING' `
            -and $script:MockApplyCount -eq $before) {
        Write-Val 'VAL_OTHER_NON_TERMINAL_NO_OVERWRITE=PASS'
    }
    else {
        Write-Val ("VAL_OTHER_NON_TERMINAL_NO_OVERWRITE=FAIL status={0} reason={1} rs={2}/{3}" -f `
                $r7.Status, $r7.Reason, $rs7['job_id'], $rs7['status'])
        $fail++
    }
    # DISPATCH-006: stale sticky re-evaluates when the runner later becomes IDLE/terminal.
    # Park this fixture Job as intake-terminal so later Cycle cases stay isolated.
    $park7 = Read-JobIntakeJobRecord -RepoRoot $fx -JobId $job7
    if ($null -ne $park7) {
        $h7 = [ordered]@{}
        foreach ($p in @($park7.PSObject.Properties)) { $h7[$p.Name] = $p.Value }
        $h7['lifecycle'] = 'BLOCKED'
        Save-JobIntakeJobRecord -RepoRoot $fx -JobId $job7 -Rec $h7
    }

    # --- 9) DryRun FAIL → Apply 0 ---
    $job8 = 'JOB-POST-APPR-VAL-DRYFAIL-001'
    $rid8 = 'intake-postdryfail01'
    $typed8 = Get-JobLifecycleContinuationTypedRequestId $rid8
    $sha8 = New-FxJobMd -InboxDir $fxInbox -JobId $job8
    Save-JobIntakeJobRecord -RepoRoot $fx -JobId $job8 -Rec (New-AwaitRec -JobId $job8 -Rid $rid8 -TypedRid $typed8 -Sha $sha8 -BaseSha $baseSha)
    Write-AgentOk -RepoRoot $fx -Rid $rid8 -JobId $job8 -Paths @('docs/fixtures/job-intake/smoke.md')
    Write-TypedOk -RepoRoot $fx -Rid $typed8
    Set-FxApproval -RepoRoot $fx -JobId $job8 -Sha $sha8
    Save-ReadyRunnerState -Path (Get-ReadyRunnerStatePath -Repo $fx) -State (New-EmptyReadyRunnerState)
    $script:MockDryFail = $true
    $before = $script:MockApplyCount
    $r8 = Invoke-FxPublishForJob -RepoRoot $fx -JobId $job8
    $script:MockDryFail = $false
    if ($r8.Status -eq 'BLOCKED' -and $r8.Reason -match 'DRY_RUN_' -and $script:MockApplyCount -eq $before `
            -and -not [bool]$r8.ApplyInvoked) {
        Write-Val 'VAL_DRYRUN_FAIL_NO_APPLY=PASS'
    }
    else {
        Write-Val ("VAL_DRYRUN_FAIL_NO_APPLY=FAIL status={0} reason={1}" -f $r8.Status, $r8.Reason)
        $fail++
    }
    # Park so later Cycle/DISPATCH-024 re-eval does not revive this fixture.
    $park8 = Read-JobIntakeJobRecord -RepoRoot $fx -JobId $job8
    if ($null -ne $park8) {
        $h8 = [ordered]@{}
        foreach ($p in @($park8.PSObject.Properties)) { $h8[$p.Name] = $p.Value }
        $h8['lifecycle'] = 'BLOCKED'
        Save-JobIntakeJobRecord -RepoRoot $fx -JobId $job8 -Rec $h8
    }

    # --- 10) Finalizer FINALIZED+verify → lifecycle VERIFIED (COMPLETED via JobIntake, not here) ---
    $job9 = 'JOB-POST-APPR-VAL-OBS-001'
    $rid9 = 'intake-postobs01'
    $typed9 = Get-JobLifecycleContinuationTypedRequestId $rid9
    $sha9 = New-FxJobMd -InboxDir $fxInbox -JobId $job9
    $rec9 = New-AwaitRec -JobId $job9 -Rid $rid9 -TypedRid $typed9 -Sha $sha9 -BaseSha $baseSha
    $rec9['lifecycle'] = 'FINALIZING'
    $rec9['post_approval_runner_started'] = $true
    $rec9['post_approval_runner_done'] = $false
    Save-JobIntakeJobRecord -RepoRoot $fx -JobId $job9 -Rec $rec9
    Write-AgentOk -RepoRoot $fx -Rid $rid9 -JobId $job9 -Paths @('docs/fixtures/job-intake/smoke.md')
    Write-TypedOk -RepoRoot $fx -Rid $typed9
    Set-FxApproval -RepoRoot $fx -JobId $job9 -Sha $sha9
    Save-FinalizerState -Path (Get-FinalizerStatePath -Repo $fx) -State (@{
            version = 1; job_id = $job9; status = 'FINALIZED'; verify_ok = $true; push_ok = $true
            created_commit_sha = ('e' * 40); ready_fingerprint = 'f'; candidate_fingerprint = 'c'
            report_rel = 'docs/reports/x.md'; base_sha = $baseSha; commit_message = 'x'
            notify_ok = $true; notify_error = ''; updated_at = (Get-Date).ToString('o')
        })
    $r9 = Invoke-JobPostApprovalContinuationForJob -RepoRoot $fx -JobId $job9 `
        -Rec (Read-JobIntakeJobRecord -RepoRoot $fx -JobId $job9)
    $life9 = Get-JobIntakeRecProp (Read-JobIntakeJobRecord -RepoRoot $fx -JobId $job9) 'lifecycle'
    if ($r9.Status -eq 'VERIFIED' -and $life9 -eq 'VERIFIED') {
        Write-Val 'VAL_FINALIZER_OBSERVE_VERIFIED=PASS'
    }
    else {
        Write-Val ("VAL_FINALIZER_OBSERVE_VERIFIED=FAIL status={0} life={1}" -f $r9.Status, $life9)
        $fail++
    }

    # --- 11) starvation: historical COMPLETED + new AWAITING APPROVED → new Job acted ---
    $jobOld = 'JOB-POST-APPR-VAL-OLD-001'
    Save-JobIntakeJobRecord -RepoRoot $fx -JobId $jobOld -Rec ([ordered]@{
            schema_version = 1; job_id = $jobOld; lifecycle = 'COMPLETED'; content_sha256 = ('f' * 64)
            completed_notified = $true; request_id = 'old'; allow_paths = @('docs/fixtures/job-intake/smoke.md')
        })
    $job10 = 'JOB-POST-APPR-VAL-STARVE-001'
    $rid10 = 'intake-poststarve01'
    $typed10 = Get-JobLifecycleContinuationTypedRequestId $rid10
    $sha10 = New-FxJobMd -InboxDir $fxInbox -JobId $job10
    Save-JobIntakeJobRecord -RepoRoot $fx -JobId $job10 -Rec (New-AwaitRec -JobId $job10 -Rid $rid10 -TypedRid $typed10 -Sha $sha10 -BaseSha $baseSha)
    Write-AgentOk -RepoRoot $fx -Rid $rid10 -JobId $job10 -Paths @('docs/fixtures/job-intake/smoke.md')
    Write-TypedOk -RepoRoot $fx -Rid $typed10
    Set-FxApproval -RepoRoot $fx -JobId $job10 -Sha $sha10
    Save-ReadyRunnerState -Path (Get-ReadyRunnerStatePath -Repo $fx) -State (New-EmptyReadyRunnerState)
    $before = $script:MockApplyCount
    $r10 = Invoke-FxPublishCycle -RepoRoot $fx
    if ($r10.JobId -eq $job10 -and $r10.Status -eq 'VERIFIED' -and $script:MockApplyCount -eq ($before + 1)) {
        Write-Val 'VAL_NO_STARVATION_BY_TERMINAL=PASS'
    }
    else {
        Write-Val ("VAL_NO_STARVATION_BY_TERMINAL=FAIL job={0} status={1}" -f $r10.JobId, $r10.Status)
        $fail++
    }

    # --- 12) AWAITING_APPROVAL + not approved → WAITING, not sticky blocked ---
    $jobW = 'JOB-POST-APPR-VAL-WAIT-001'
    $ridW = 'intake-postwait01'
    $typedW = Get-JobLifecycleContinuationTypedRequestId $ridW
    $shaW = New-FxJobMd -InboxDir $fxInbox -JobId $jobW
    Save-JobIntakeJobRecord -RepoRoot $fx -JobId $jobW -Rec (New-AwaitRec -JobId $jobW -Rid $ridW -TypedRid $typedW -Sha $shaW -BaseSha $baseSha)
    Write-AgentOk -RepoRoot $fx -Rid $ridW -JobId $jobW -Paths @('docs/fixtures/job-intake/smoke.md')
    Write-TypedOk -RepoRoot $fx -Rid $typedW
    Set-FxApproval -RepoRoot $fx -JobId $jobW -Sha $shaW -Status 'PENDING_APPROVAL' -Decision '' -Used:$false
    $before = $script:MockApplyCount
    $rW = Invoke-JobPostApprovalContinuationCycle -RepoRoot $fx
    $recW = Read-JobIntakeJobRecord -RepoRoot $fx -JobId $jobW
    $blockedW = Test-JobPostApprovalBool (Get-JobIntakeRecProp $recW 'post_approval_blocked')
    $lifeW = Get-JobIntakeRecProp $recW 'lifecycle'
    if ($rW.Status -eq 'WAITING' -and $rW.Reason -eq 'APPROVAL_NOT_APPROVED' -and -not $blockedW `
            -and $lifeW -eq 'AWAITING_APPROVAL' -and $script:MockApplyCount -eq $before) {
        Write-Val 'VAL_NOT_APPROVED_RETRYABLE_WAITING=PASS'
    }
    else {
        Write-Val ("VAL_NOT_APPROVED_RETRYABLE_WAITING=FAIL status={0} reason={1} blocked={2} life={3}" -f `
                $rW.Status, $rW.Reason, $blockedW, $lifeW)
        $fail++
    }

    # --- 13) next cycle same Job APPROVED → PAC re-evaluates and progresses ---
    Set-FxApproval -RepoRoot $fx -JobId $jobW -Sha $shaW -Status 'APPROVED' -Decision 'approve' -Used:$true
    Save-ReadyRunnerState -Path (Get-ReadyRunnerStatePath -Repo $fx) -State (New-EmptyReadyRunnerState)
    $before = $script:MockApplyCount
    $rW2 = Invoke-FxPublishCycle -RepoRoot $fx
    $recW2 = Read-JobIntakeJobRecord -RepoRoot $fx -JobId $jobW
    if ($rW2.JobId -eq $jobW -and $rW2.Status -eq 'VERIFIED' `
            -and (Get-JobIntakeRecProp $recW2 'lifecycle') -eq 'VERIFIED' `
            -and $script:MockApplyCount -eq ($before + 1)) {
        Write-Val 'VAL_NEXT_CYCLE_APPROVED_PROGRESSES=PASS'
    }
    else {
        Write-Val ("VAL_NEXT_CYCLE_APPROVED_PROGRESSES=FAIL status={0} life={1} apply={2}" -f `
                $rW2.Status, (Get-JobIntakeRecProp $recW2 'lifecycle'), $script:MockApplyCount)
        $fail++
    }

    # --- 14) invalid / hash-mismatched approval stays fail-closed sticky ---
    $jobBad = 'JOB-POST-APPR-VAL-BADHASH-001'
    $ridBad = 'intake-postbadhash01'
    $typedBad = Get-JobLifecycleContinuationTypedRequestId $ridBad
    $shaBad = New-FxJobMd -InboxDir $fxInbox -JobId $jobBad
    Save-JobIntakeJobRecord -RepoRoot $fx -JobId $jobBad -Rec (New-AwaitRec -JobId $jobBad -Rid $ridBad -TypedRid $typedBad -Sha $shaBad -BaseSha $baseSha)
    Write-AgentOk -RepoRoot $fx -Rid $ridBad -JobId $jobBad -Paths @('docs/fixtures/job-intake/smoke.md')
    Write-TypedOk -RepoRoot $fx -Rid $typedBad
    Set-FxApproval -RepoRoot $fx -JobId $jobBad -Sha ('c' * 64)
    $before = $script:MockApplyCount
    $rBad = Invoke-JobPostApprovalContinuationForJob -RepoRoot $fx -JobId $jobBad `
        -Rec (Read-JobIntakeJobRecord -RepoRoot $fx -JobId $jobBad)
    $recBad = Read-JobIntakeJobRecord -RepoRoot $fx -JobId $jobBad
    if ($rBad.Status -eq 'BLOCKED' -and $rBad.Reason -eq 'JOB_HASH_MISMATCH' `
            -and (Test-JobPostApprovalBool (Get-JobIntakeRecProp $recBad 'post_approval_blocked')) `
            -and $script:MockApplyCount -eq $before) {
        Write-Val 'VAL_INVALID_HASH_FAIL_CLOSED=PASS'
    }
    else {
        Write-Val ("VAL_INVALID_HASH_FAIL_CLOSED=FAIL status={0} reason={1}" -f $rBad.Status, $rBad.Reason)
        $fail++
    }

    # --- 15) same APPROVED observed across multiple cycles → Runner exactly once ---
    $before = $script:MockApplyCount
    $null = Invoke-JobPostApprovalContinuationForJob -RepoRoot $fx -JobId $jobW `
        -Rec (Read-JobIntakeJobRecord -RepoRoot $fx -JobId $jobW)
    $null = Invoke-JobPostApprovalContinuationForJob -RepoRoot $fx -JobId $jobW `
        -Rec (Read-JobIntakeJobRecord -RepoRoot $fx -JobId $jobW)
    if ($script:MockApplyCount -eq $before) {
        Write-Val 'VAL_APPROVED_MULTI_CYCLE_EXACTLY_ONCE=PASS'
    }
    else {
        Write-Val ("VAL_APPROVED_MULTI_CYCLE_EXACTLY_ONCE=FAIL apply={0}->{1}" -f $before, $script:MockApplyCount)
        $fail++
    }

    # --- 16) restart-shaped: wait PENDING → (simulate restart) → APPROVED progresses ---
    $jobR = 'JOB-POST-APPR-VAL-RESTART-001'
    $ridR = 'intake-postrestart01'
    $typedR = Get-JobLifecycleContinuationTypedRequestId $ridR
    $shaR = New-FxJobMd -InboxDir $fxInbox -JobId $jobR
    Save-JobIntakeJobRecord -RepoRoot $fx -JobId $jobR -Rec (New-AwaitRec -JobId $jobR -Rid $ridR -TypedRid $typedR -Sha $shaR -BaseSha $baseSha)
    Write-AgentOk -RepoRoot $fx -Rid $ridR -JobId $jobR -Paths @('docs/fixtures/job-intake/smoke.md')
    Write-TypedOk -RepoRoot $fx -Rid $typedR
    Set-FxApproval -RepoRoot $fx -JobId $jobR -Sha $shaR -Status 'PENDING_APPROVAL' -Decision '' -Used:$false
    $null = Invoke-JobPostApprovalContinuationCycle -RepoRoot $fx
    $recR1 = Read-JobIntakeJobRecord -RepoRoot $fx -JobId $jobR
    if (Test-JobPostApprovalBool (Get-JobIntakeRecProp $recR1 'post_approval_blocked')) {
        Write-Val 'VAL_RESTART_WAIT_THEN_APPROVE=FAIL sticky_after_pending'
        $fail++
    }
    else {
        # Simulate Host restart: re-read persisted intake, then APPROVED arrives.
        Set-FxApproval -RepoRoot $fx -JobId $jobR -Sha $shaR -Status 'APPROVED' -Decision 'approve' -Used:$true
        Save-ReadyRunnerState -Path (Get-ReadyRunnerStatePath -Repo $fx) -State (New-EmptyReadyRunnerState)
        $before = $script:MockApplyCount
        $rR2 = Invoke-FxPublishForJob -RepoRoot $fx -JobId $jobR
        $recR2 = Read-JobIntakeJobRecord -RepoRoot $fx -JobId $jobR
        if ($rR2.Status -eq 'VERIFIED' -and $script:MockApplyCount -eq ($before + 1) `
                -and -not (Test-JobPostApprovalBool (Get-JobIntakeRecProp $recR2 'post_approval_blocked'))) {
            Write-Val 'VAL_RESTART_WAIT_THEN_APPROVE=PASS'
        }
        else {
            Write-Val ("VAL_RESTART_WAIT_THEN_APPROVE=FAIL status={0} apply={1}" -f $rR2.Status, $script:MockApplyCount)
            $fail++
        }
    }

    # --- 17) DISPATCH-006: stale-runner sticky re-eval + guarded operator reset ---
    function New-StickyStaleRunnerRec {
        param([string]$JobId, [string]$Rid, [string]$TypedRid, [string]$Sha, [string]$BaseSha)
        $rec = New-AwaitRec -JobId $JobId -Rid $Rid -TypedRid $TypedRid -Sha $Sha -BaseSha $BaseSha
        $rec['lifecycle'] = 'APPROVED'
        $rec['post_approval_approved_at'] = (Get-Date).ToString('o')
        $rec['post_approval_blocked'] = $true
        $rec['post_approval_block_reason'] = 'STALE_RUNNER_STATE_OTHER_JOB_NON_TERMINAL'
        $rec['post_approval_runner_started'] = $false
        $rec['post_approval_runner_done'] = $false
        return $rec
    }

    function Write-FxDispatchState {
        param([string]$Root, [string]$SelectedJobId = '')
        $dir = Join-Path $Root '.pipeline-local\github-resident-dispatch'
        New-Item -ItemType Directory -Force -Path $dir | Out-Null
        $st = [ordered]@{
            schema_version = 1; component = 'github-resident-dispatch'
            activated = $true; shutdown = $false; status = 'ACTIVE'; reason = 'SYNC_OK'
            selected_job_id = $SelectedJobId; selected_content_sha256 = ''; selected_child_pid = 0
            updated_at = (Get-Date).ToString('o')
        }
        $utf8 = New-Object System.Text.UTF8Encoding $false
        [System.IO.File]::WriteAllText((Join-Path $dir 'state.json'), (($st | ConvertTo-Json -Depth 6) + "`n"), $utf8)
    }

    function Write-FxDispatchQueueTerminal {
        param([string]$Root, [string]$JobId, [string]$Life = 'BLOCKED', [string]$Status = 'terminal')
        $dir = Join-Path $Root '.pipeline-local\github-resident-dispatch'
        New-Item -ItemType Directory -Force -Path $dir | Out-Null
        $q = [ordered]@{
            schema_version = 1
            items          = @(
                [ordered]@{
                    job_id             = $JobId
                    status             = $Status
                    terminal_lifecycle = $(if ($Status -eq 'terminal') { $Life } else { '' })
                    content_sha256     = ('a' * 64)
                    enqueue_reason     = 'POST_BASELINE_INTERVAL'
                }
            )
            updated_at     = (Get-Date).ToString('o')
        }
        $utf8 = New-Object System.Text.UTF8Encoding $false
        [System.IO.File]::WriteAllText((Join-Path $dir 'queue.json'), (($q | ConvertTo-Json -Depth 6) + "`n"), $utf8)
    }

    function Get-FileSha256Hex([string]$Path) {
        return (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToLowerInvariant()
    }

    # VAL_STALE_RUNNER_CLEARS_WHEN_IDLE
    $jobS1 = 'JOB-POST-APPR-VAL-STALECLR-IDLE-001'
    $ridS1 = 'intake-staleclr-idle01'
    $typedS1 = Get-JobLifecycleContinuationTypedRequestId $ridS1
    $shaS1 = New-FxJobMd -InboxDir $fxInbox -JobId $jobS1
    Save-JobIntakeJobRecord -RepoRoot $fx -JobId $jobS1 -Rec (New-StickyStaleRunnerRec -JobId $jobS1 -Rid $ridS1 -TypedRid $typedS1 -Sha $shaS1 -BaseSha $baseSha)
    Write-AgentOk -RepoRoot $fx -Rid $ridS1 -JobId $jobS1 -Paths @('docs/fixtures/job-intake/smoke.md')
    Write-TypedOk -RepoRoot $fx -Rid $typedS1
    Set-FxApproval -RepoRoot $fx -JobId $jobS1 -Sha $shaS1
    Save-ReadyRunnerState -Path (Get-ReadyRunnerStatePath -Repo $fx) -State (New-EmptyReadyRunnerState)
    $before = $script:MockApplyCount
    $rS1 = Invoke-FxPublishForJob -RepoRoot $fx -JobId $jobS1
    $recS1 = Read-JobIntakeJobRecord -RepoRoot $fx -JobId $jobS1
    if ($rS1.Status -eq 'VERIFIED' -and $script:MockApplyCount -eq ($before + 1) `
            -and -not (Test-JobPostApprovalBool (Get-JobIntakeRecProp $recS1 'post_approval_blocked')) `
            -and [string](Get-JobIntakeRecProp $recS1 'post_approval_block_reason') -eq '') {
        Write-Val 'VAL_STALE_RUNNER_CLEARS_WHEN_IDLE=PASS'
    }
    else {
        Write-Val ("VAL_STALE_RUNNER_CLEARS_WHEN_IDLE=FAIL status={0} reason={1} blocked={2} apply={3}" -f `
                $rS1.Status, $rS1.Reason, (Get-JobIntakeRecProp $recS1 'post_approval_blocked'), $script:MockApplyCount)
        $fail++
    }

    # VAL_STALE_RUNNER_STAYS_WHEN_BLOCKED
    $jobS2 = 'JOB-POST-APPR-VAL-STALESTAY-001'
    $ridS2 = 'intake-stalestay01'
    $typedS2 = Get-JobLifecycleContinuationTypedRequestId $ridS2
    # DISPATCH-076: hold keeps this leftover fixture parked so a later cycle does not auto-publish it.
    $shaS2 = New-FxJobMd -InboxDir $fxInbox -JobId $jobS2 -Publication 'hold'
    Save-JobIntakeJobRecord -RepoRoot $fx -JobId $jobS2 -Rec (New-StickyStaleRunnerRec -JobId $jobS2 -Rid $ridS2 -TypedRid $typedS2 -Sha $shaS2 -BaseSha $baseSha)
    Write-AgentOk -RepoRoot $fx -Rid $ridS2 -JobId $jobS2 -Paths @('docs/fixtures/job-intake/smoke.md')
    Write-TypedOk -RepoRoot $fx -Rid $typedS2
    Set-FxApproval -RepoRoot $fx -JobId $jobS2 -Sha $shaS2
    Save-ReadyRunnerState -Path (Get-ReadyRunnerStatePath -Repo $fx) -State (@{
            version = 1; job_id = 'JOB-OTHER-NEEDS-ALPHA'; status = 'BLOCKED_NEEDS_ALPHA'; dry_run_ok = $false
            apply_result = ''; finalizer_commit = ''; report_rel = 'docs/reports/o.md'
            ready_fingerprint = 'x'; job_sha256 = ('c' * 64); notify_ok = $false; notify_error = ''
            updated_at = ''
        })
    $pathS2 = Get-JobIntakeJobStatePath -RepoRoot $fx -JobId $jobS2
    $bytesBeforeS2 = [System.IO.File]::ReadAllBytes($pathS2)
    $before = $script:MockApplyCount
    $rS2 = Invoke-JobPostApprovalContinuationForJob -RepoRoot $fx -JobId $jobS2 `
        -Rec (Read-JobIntakeJobRecord -RepoRoot $fx -JobId $jobS2)
    $bytesAfterS2 = [System.IO.File]::ReadAllBytes($pathS2)
    $sameBytes = ($bytesBeforeS2.Length -eq $bytesAfterS2.Length)
    if ($sameBytes) {
        for ($i = 0; $i -lt $bytesBeforeS2.Length; $i++) {
            if ($bytesBeforeS2[$i] -ne $bytesAfterS2[$i]) { $sameBytes = $false; break }
        }
    }
    if ($rS2.Status -eq 'BLOCKED' -and $rS2.Reason -eq 'STALE_RUNNER_STATE_OTHER_JOB_NON_TERMINAL' `
            -and $sameBytes -and $script:MockApplyCount -eq $before) {
        Write-Val 'VAL_STALE_RUNNER_STAYS_WHEN_BLOCKED=PASS'
    }
    else {
        Write-Val ("VAL_STALE_RUNNER_STAYS_WHEN_BLOCKED=FAIL status={0} reason={1} sameBytes={2} apply={3}" -f `
                $rS2.Status, $rS2.Reason, $sameBytes, $script:MockApplyCount)
        $fail++
    }

    # VAL_STALE_RUNNER_CLEARS_WHEN_OTHER_TERMINAL
    $jobS3 = 'JOB-POST-APPR-VAL-STALECLR-TERM-001'
    $ridS3 = 'intake-staleclr-term01'
    $typedS3 = Get-JobLifecycleContinuationTypedRequestId $ridS3
    $shaS3 = New-FxJobMd -InboxDir $fxInbox -JobId $jobS3
    Save-JobIntakeJobRecord -RepoRoot $fx -JobId $jobS3 -Rec (New-StickyStaleRunnerRec -JobId $jobS3 -Rid $ridS3 -TypedRid $typedS3 -Sha $shaS3 -BaseSha $baseSha)
    Write-AgentOk -RepoRoot $fx -Rid $ridS3 -JobId $jobS3 -Paths @('docs/fixtures/job-intake/smoke.md')
    Write-TypedOk -RepoRoot $fx -Rid $typedS3
    Set-FxApproval -RepoRoot $fx -JobId $jobS3 -Sha $shaS3
    Save-ReadyRunnerState -Path (Get-ReadyRunnerStatePath -Repo $fx) -State (@{
            version = 1; job_id = 'JOB-OTHER-FINALIZED-006'; status = 'FINALIZED'; dry_run_ok = $true
            apply_result = 'FINALIZED'; finalizer_commit = ('d' * 40); report_rel = 'docs/reports/o.md'
            ready_fingerprint = 'x'; job_sha256 = ('c' * 64); notify_ok = $true; notify_error = ''
            updated_at = ''
        })
    $before = $script:MockApplyCount
    $rS3 = Invoke-FxPublishForJob -RepoRoot $fx -JobId $jobS3
    $recS3 = Read-JobIntakeJobRecord -RepoRoot $fx -JobId $jobS3
    $rsS3 = Read-ReadyRunnerState -Path (Get-ReadyRunnerStatePath -Repo $fx)
    if ($rS3.Status -eq 'VERIFIED' -and $script:MockApplyCount -eq ($before + 1) `
            -and -not (Test-JobPostApprovalBool (Get-JobIntakeRecProp $recS3 'post_approval_blocked')) `
            -and [string]$rsS3['job_id'] -eq $jobS3) {
        Write-Val 'VAL_STALE_RUNNER_CLEARS_WHEN_OTHER_TERMINAL=PASS'
    }
    else {
        Write-Val ("VAL_STALE_RUNNER_CLEARS_WHEN_OTHER_TERMINAL=FAIL status={0} reason={1} rsJob={2} apply={3}" -f `
                $rS3.Status, $rS3.Reason, $rsS3['job_id'], $script:MockApplyCount)
        $fail++
    }

    # VAL_RESET_OK
    $jobRok = 'JOB-RESET-OK-TERMINAL-001'
    Write-FxDispatchState -Root $fx -SelectedJobId ''
    Write-FxDispatchQueueTerminal -Root $fx -JobId $jobRok -Life 'BLOCKED' -Status 'terminal'
    Save-ReadyRunnerState -Path (Get-ReadyRunnerStatePath -Repo $fx) -State (@{
            version = 1; job_id = $jobRok; status = 'BLOCKED_NEEDS_ALPHA'; dry_run_ok = $false
            apply_result = ''; finalizer_commit = ''; report_rel = 'docs/reports/o.md'
            ready_fingerprint = 'x'; job_sha256 = ('c' * 64); notify_ok = $false; notify_error = ''
            updated_at = ''
        })
    $rpRok = Get-ReadyRunnerStatePath -Repo $fx
    $preBytesRok = [System.IO.File]::ReadAllBytes($rpRok)
    $preShaRok = [System.BitConverter]::ToString(
        [System.Security.Cryptography.SHA256]::Create().ComputeHash($preBytesRok)
    ).Replace('-', '').ToLowerInvariant()
    $resetOut = & powershell.exe -NoProfile -ExecutionPolicy Bypass `
        -File (Join-Path $main 'scripts\Reset-ReadyFinalizerRunnerState.ps1') `
        -RepoRoot $fx -StaleJobId $jobRok 2>&1
    $resetCode = $LASTEXITCODE
    $resetText = (($resetOut | ForEach-Object { $_.ToString() }) -join "`n")
    $archPath = ''
    $archSha = ''
    if ($resetText -match 'archive_path=(\S+)') { $archPath = $Matches[1].Trim() }
    if ($resetText -match 'archive_sha256=([a-f0-9]{64})') { $archSha = $Matches[1].Trim() }
    $rsAfterRok = Read-ReadyRunnerState -Path $rpRok
    $archOk = $false
    if (-not [string]::IsNullOrWhiteSpace($archPath) -and (Test-Path -LiteralPath $archPath)) {
        $archOk = ((Get-FileSha256Hex $archPath) -eq $preShaRok) -and ($archSha -eq $preShaRok)
    }
    if ($resetCode -eq 0 -and $resetText -match 'RESET_OK' -and $archOk `
            -and [string]::IsNullOrWhiteSpace([string]$rsAfterRok['job_id']) `
            -and [string]$rsAfterRok['status'] -eq 'IDLE') {
        Write-Val 'VAL_RESET_OK=PASS'
    }
    else {
        Write-Val ("VAL_RESET_OK=FAIL code={0} text={1} archOk={2} rs={3}/{4}" -f `
                $resetCode, ($resetText -replace '\s+', ' ').Substring(0, [Math]::Min(180, ($resetText -replace '\s+', ' ').Length)), `
                $archOk, $rsAfterRok['job_id'], $rsAfterRok['status'])
        $fail++
    }

    # VAL_RESET_REFUSES_NON_TERMINAL
    $jobRnt = 'JOB-RESET-NONTERM-001'
    Write-FxDispatchState -Root $fx -SelectedJobId ''
    Write-FxDispatchQueueTerminal -Root $fx -JobId $jobRnt -Life '' -Status 'queued'
    Save-ReadyRunnerState -Path (Get-ReadyRunnerStatePath -Repo $fx) -State (@{
            version = 1; job_id = $jobRnt; status = 'BLOCKED_NEEDS_ALPHA'; dry_run_ok = $false
            apply_result = ''; finalizer_commit = ''; report_rel = 'docs/reports/o.md'
            ready_fingerprint = 'x'; job_sha256 = ('c' * 64); notify_ok = $false; notify_error = ''
            updated_at = ''
        })
    $rpRnt = Get-ReadyRunnerStatePath -Repo $fx
    $bytesBeforeRnt = [System.IO.File]::ReadAllBytes($rpRnt)
    $resetOut2 = & powershell.exe -NoProfile -ExecutionPolicy Bypass `
        -File (Join-Path $main 'scripts\Reset-ReadyFinalizerRunnerState.ps1') `
        -RepoRoot $fx -StaleJobId $jobRnt 2>&1
    $resetCode2 = $LASTEXITCODE
    $resetText2 = (($resetOut2 | ForEach-Object { $_.ToString() }) -join "`n")
    $bytesAfterRnt = [System.IO.File]::ReadAllBytes($rpRnt)
    $sameRnt = ($bytesBeforeRnt.Length -eq $bytesAfterRnt.Length)
    if ($sameRnt) {
        for ($i = 0; $i -lt $bytesBeforeRnt.Length; $i++) {
            if ($bytesBeforeRnt[$i] -ne $bytesAfterRnt[$i]) { $sameRnt = $false; break }
        }
    }
    if ($resetCode2 -ne 0 -and $resetText2 -match 'JOB_NOT_TERMINAL' -and $sameRnt) {
        Write-Val 'VAL_RESET_REFUSES_NON_TERMINAL=PASS'
    }
    else {
        Write-Val ("VAL_RESET_REFUSES_NON_TERMINAL=FAIL code={0} text={1} same={2}" -f `
                $resetCode2, ($resetText2 -replace '\s+', ' ').Substring(0, [Math]::Min(160, ($resetText2 -replace '\s+', ' ').Length)), $sameRnt)
        $fail++
    }

    # VAL_RESET_REFUSES_MISMATCH
    $jobRm = 'JOB-RESET-MATCH-001'
    Write-FxDispatchState -Root $fx -SelectedJobId ''
    Write-FxDispatchQueueTerminal -Root $fx -JobId $jobRm -Life 'BLOCKED' -Status 'terminal'
    Save-ReadyRunnerState -Path (Get-ReadyRunnerStatePath -Repo $fx) -State (@{
            version = 1; job_id = $jobRm; status = 'BLOCKED_NEEDS_ALPHA'; dry_run_ok = $false
            apply_result = ''; finalizer_commit = ''; report_rel = 'docs/reports/o.md'
            ready_fingerprint = 'x'; job_sha256 = ('c' * 64); notify_ok = $false; notify_error = ''
            updated_at = ''
        })
    $rpRm = Get-ReadyRunnerStatePath -Repo $fx
    $bytesBeforeRm = [System.IO.File]::ReadAllBytes($rpRm)
    $resetOut3 = & powershell.exe -NoProfile -ExecutionPolicy Bypass `
        -File (Join-Path $main 'scripts\Reset-ReadyFinalizerRunnerState.ps1') `
        -RepoRoot $fx -StaleJobId 'JOB-RESET-OTHER-999' 2>&1
    $resetCode3 = $LASTEXITCODE
    $resetText3 = (($resetOut3 | ForEach-Object { $_.ToString() }) -join "`n")
    $bytesAfterRm = [System.IO.File]::ReadAllBytes($rpRm)
    $sameRm = ($bytesBeforeRm.Length -eq $bytesAfterRm.Length)
    if ($sameRm) {
        for ($i = 0; $i -lt $bytesBeforeRm.Length; $i++) {
            if ($bytesBeforeRm[$i] -ne $bytesAfterRm[$i]) { $sameRm = $false; break }
        }
    }
    if ($resetCode3 -ne 0 -and $resetText3 -match 'STATE_JOB_MISMATCH' -and $sameRm) {
        Write-Val 'VAL_RESET_REFUSES_MISMATCH=PASS'
    }
    else {
        Write-Val ("VAL_RESET_REFUSES_MISMATCH=FAIL code={0} text={1} same={2}" -f `
                $resetCode3, ($resetText3 -replace '\s+', ' ').Substring(0, [Math]::Min(160, ($resetText3 -replace '\s+', ' ').Length)), $sameRm)
        $fail++
    }

    # VAL_PAC_DRYRUN_REARM — DISPATCH-023: prove DISPATCH-006 reset does NOT re-arm
    # TRIAL-011 shape (FINALIZING + DRY_RUN_* sticky). Guarded re-arm that only clears the
    # four sticky fields leaves lifecycle=FINALIZING + !started → LIFECYCLE_NOT_ACTIONABLE
    # (PAC never re-invokes DryRun without lifecycle→APPROVED or scheduling change). STOP.
    $jobRearm = 'JOB-DRYRUN-REARM-011'
    Write-FxDispatchState -Root $fx -SelectedJobId ''
    Write-FxDispatchQueueTerminal -Root $fx -JobId $jobRearm -Life '' -Status 'queued'
    $shaRearm = ('d' * 64)
    Save-JobIntakeJobRecord -RepoRoot $fx -JobId $jobRearm -Rec ([ordered]@{
            schema_version               = 1
            job_id                       = $jobRearm
            content_sha256               = $shaRearm
            lifecycle                    = 'FINALIZING'
            post_approval_runner_started = $true
            post_approval_runner_done    = $false
            post_approval_blocked        = $true
            post_approval_block_reason   = 'DRY_RUN_REPO_IDENTITY_MISMATCH'
            post_approval_dry_run_ok     = $false
            allow_paths                  = @('docs/fixtures/job-intake/smoke.md')
            approval_finalize_allow_paths = @('docs/fixtures/job-intake/smoke.md')
            approval_expected_base_sha   = ('a' * 40)
            approval_live_sha256         = $shaRearm
            validation_status            = 'PASSED'
            approval_ready               = $true
        })
    Save-ReadyRunnerState -Path (Get-ReadyRunnerStatePath -Repo $fx) -State (@{
            version = 1; job_id = $jobRearm; status = 'BLOCKED_NEEDS_ALPHA'; dry_run_ok = $false
            apply_result = ''; finalizer_commit = ''; report_rel = 'docs/reports/o.md'
            ready_fingerprint = 'x'; job_sha256 = $shaRearm; notify_ok = $false; notify_error = ''
            updated_at = ''
        })
    $rpRearm = Get-ReadyRunnerStatePath -Repo $fx
    $bytesBeforeRearm = [System.IO.File]::ReadAllBytes($rpRearm)
    $resetRearmOut = & powershell.exe -NoProfile -ExecutionPolicy Bypass `
        -File (Join-Path $main 'scripts\Reset-ReadyFinalizerRunnerState.ps1') `
        -RepoRoot $fx -StaleJobId $jobRearm 2>&1
    $resetRearmCode = $LASTEXITCODE
    $resetRearmText = (($resetRearmOut | ForEach-Object { $_.ToString() }) -join "`n")
    $bytesAfterRearm = [System.IO.File]::ReadAllBytes($rpRearm)
    $sameRearm = ($bytesBeforeRearm.Length -eq $bytesAfterRearm.Length)
    if ($sameRearm) {
        for ($i = 0; $i -lt $bytesBeforeRearm.Length; $i++) {
            if ($bytesBeforeRearm[$i] -ne $bytesAfterRearm[$i]) { $sameRearm = $false; break }
        }
    }
    # Simulate proposed sticky-only clear (no lifecycle mutation) and show PAC skips start.
    Save-JobIntakeJobRecord -RepoRoot $fx -JobId $jobRearm -Rec ([ordered]@{
            schema_version                = 1
            job_id                        = $jobRearm
            content_sha256                = $shaRearm
            lifecycle                     = 'FINALIZING'
            post_approval_runner_started  = $false
            post_approval_runner_done     = $false
            post_approval_blocked         = $false
            post_approval_block_reason    = ''
            post_approval_dry_run_ok      = $false
            allow_paths                   = @('docs/fixtures/job-intake/smoke.md')
            approval_finalize_allow_paths = @('docs/fixtures/job-intake/smoke.md')
            approval_expected_base_sha    = ('a' * 40)
            approval_live_sha256          = $shaRearm
            validation_status             = 'PASSED'
            approval_ready                = $true
        })
    $script:MockApplyCount = 0
    $script:JobPostApprovalContinuationRunnerInvoker = New-MockRunner {
        param($RepoRoot, $JobId, $ReportPath)
        $script:MockApplyCount++
        return [pscustomobject]@{
            Ok = $true; Result = 'FINALIZED'; Reason = ''; Commit = 'rearm000'; Output = 'REARM'
            DryOk = $true; ApplyInvoked = $true
        }
    }
    $rRearm = Invoke-JobPostApprovalContinuationForJob -RepoRoot $fx -JobId $jobRearm `
        -Rec (Read-JobIntakeJobRecord -RepoRoot $fx -JobId $jobRearm)
    $script:JobPostApprovalContinuationRunnerInvoker = $script:DefaultPostApprovalRunnerInvoker
    if ($resetRearmCode -ne 0 -and $resetRearmText -match 'JOB_NOT_TERMINAL' -and $sameRearm `
            -and $rRearm.Status -eq 'SKIP' -and $rRearm.Reason -eq 'LIFECYCLE_NOT_ACTIONABLE' `
            -and $script:MockApplyCount -eq 0) {
        Write-Val 'VAL_PAC_DRYRUN_REARM=PASS'
        Write-Val 'VAL_PAC_DRYRUN_REARM_ROUTE=STOP_NEEDS_PAC_OR_LIFECYCLE'
    }
    else {
        $rearmSnip = ($resetRearmText -replace '\s+', ' ')
        if ($rearmSnip.Length -gt 80) { $rearmSnip = $rearmSnip.Substring(0, 80) }
        Write-Val ("VAL_PAC_DRYRUN_REARM=FAIL reset={0}/{1} pac={2}/{3} apply={4} same={5}" -f `
                $resetRearmCode, $rearmSnip, $rRearm.Status, $rRearm.Reason, $script:MockApplyCount, $sameRearm)
        $fail++
    }
    # Park REARM fixture (FINALIZING cleared) so DISPATCH-024 Cycle cases stay isolated.
    Save-JobIntakeJobRecord -RepoRoot $fx -JobId $jobRearm -Rec ([ordered]@{
            schema_version = 1; job_id = $jobRearm; content_sha256 = $shaRearm
            lifecycle = 'BLOCKED'; post_approval_blocked = $true
            post_approval_block_reason = 'PARKED_AFTER_REARM_VAL'
        })

    # --- DISPATCH-024: PAC DRY_RUN_* re-evaluation ---
    function New-DryRunReevalRec {
        param([string]$JobId, [string]$Sha, [string]$Reason = 'DRY_RUN_REPO_IDENTITY_MISMATCH', [string]$Life = 'FINALIZING')
        return [ordered]@{
            schema_version                = 1
            job_id                        = $JobId
            content_sha256                = $Sha
            lifecycle                     = $Life
            post_approval_runner_started  = $true
            post_approval_runner_done     = $false
            post_approval_blocked         = $true
            post_approval_block_reason    = $Reason
            post_approval_dry_run_ok      = $false
            post_approval_report_rel      = 'docs/reports/reeval.md'
            allow_paths                   = @('docs/fixtures/job-intake/smoke.md')
            approval_finalize_allow_paths = @('docs/fixtures/job-intake/smoke.md')
            approval_expected_base_sha    = $baseSha
            approval_live_sha256          = $Sha
            validation_status             = 'PASSED'
            approval_ready                = $true
        }
    }

    # VAL_PAC_DRYRUN_REEVAL_PASS
    $jobRp = 'JOB-DRYRUN-REEVAL-PASS-001'
    $shaRp = ('e' * 64)
    New-Item -ItemType Directory -Force -Path (Join-Path $fx 'docs\reports') | Out-Null
    Set-Content -LiteralPath (Join-Path $fx 'docs\reports\reeval.md') -Value "reeval`n" -Encoding UTF8
    Save-JobIntakeJobRecord -RepoRoot $fx -JobId $jobRp -Rec (New-DryRunReevalRec -JobId $jobRp -Sha $shaRp)
    Set-FxApproval -RepoRoot $fx -JobId $jobRp -Sha $shaRp -Status 'APPROVED' -Decision 'approve' -Used $true
    Save-ReadyRunnerState -Path (Get-ReadyRunnerStatePath -Repo $fx) -State (New-EmptyReadyRunnerState)
    $script:MockDryFail = $false
    $beforeRp = $script:MockApplyCount
    $rRp = Invoke-JobPostApprovalContinuationCycle -RepoRoot $fx
    $recRp = Read-JobIntakeJobRecord -RepoRoot $fx -JobId $jobRp
    $lifeRp = [string](Get-JobIntakeRecProp $recRp 'lifecycle')
    $blockedRp = Test-JobPostApprovalBool (Get-JobIntakeRecProp $recRp 'post_approval_blocked')
    $dryOkRp = Test-JobPostApprovalBool (Get-JobIntakeRecProp $recRp 'post_approval_dry_run_ok')
    if ($lifeRp -eq 'VERIFIED' -and -not $blockedRp -and $dryOkRp `
            -and $script:MockApplyCount -gt $beforeRp) {
        Write-Val 'VAL_PAC_DRYRUN_REEVAL_PASS=PASS'
    }
    else {
        Write-Val ("VAL_PAC_DRYRUN_REEVAL_PASS=FAIL life={0} blocked={1} dryOk={2} apply={3}->{4} cycle={5}/{6}" -f `
                $lifeRp, $blockedRp, $dryOkRp, $beforeRp, $script:MockApplyCount, $rRp.Status, $rRp.Reason)
        $fail++
    }
    Save-JobIntakeJobRecord -RepoRoot $fx -JobId $jobRp -Rec ([ordered]@{
            schema_version = 1; job_id = $jobRp; content_sha256 = $shaRp; lifecycle = 'COMPLETED'
        })

    # VAL_PAC_DRYRUN_REEVAL_STILL_FAILS
    $jobRf = 'JOB-DRYRUN-REEVAL-FAIL-001'
    $shaRf = ('f' * 64)
    Save-JobIntakeJobRecord -RepoRoot $fx -JobId $jobRf -Rec (New-DryRunReevalRec -JobId $jobRf -Sha $shaRf)
    Set-FxApproval -RepoRoot $fx -JobId $jobRf -Sha $shaRf -Status 'APPROVED' -Decision 'approve' -Used $true
    Save-ReadyRunnerState -Path (Get-ReadyRunnerStatePath -Repo $fx) -State (New-EmptyReadyRunnerState)
    $script:MockDryFail = $true
    $beforeRf = $script:MockApplyCount
    $rRf = Invoke-JobPostApprovalContinuationCycle -RepoRoot $fx
    $script:MockDryFail = $false
    $recRf = Read-JobIntakeJobRecord -RepoRoot $fx -JobId $jobRf
    $lifeRf = [string](Get-JobIntakeRecProp $recRf 'lifecycle')
    $blockedRf = Test-JobPostApprovalBool (Get-JobIntakeRecProp $recRf 'post_approval_blocked')
    $reasonRf = [string](Get-JobIntakeRecProp $recRf 'post_approval_block_reason')
    if ($lifeRf -eq 'FINALIZING' -and $blockedRf -and $reasonRf -eq 'DRY_RUN_UNRELATED_WORKTREE_CHANGE' `
            -and $script:MockApplyCount -eq $beforeRf) {
        Write-Val 'VAL_PAC_DRYRUN_REEVAL_STILL_FAILS=PASS'
    }
    else {
        Write-Val ("VAL_PAC_DRYRUN_REEVAL_STILL_FAILS=FAIL life={0} blocked={1} reason={2} apply={3} cycle={4}/{5}" -f `
                $lifeRf, $blockedRf, $reasonRf, $script:MockApplyCount, $rRf.Status, $rRf.Reason)
        $fail++
    }
    Save-JobIntakeJobRecord -RepoRoot $fx -JobId $jobRf -Rec ([ordered]@{
            schema_version = 1; job_id = $jobRf; content_sha256 = $shaRf; lifecycle = 'BLOCKED'
            post_approval_blocked = $true; post_approval_block_reason = $reasonRf
        })

    # VAL_PAC_DRYRUN_REEVAL_GUARDS (four sub-cases; no runner invoke)
    $guardFail = 0
    $script:MockDryFail = $false

    # 1) reason outside DRY_RUN_* (and outside drift/stale auto-clear families)
    $jobG1 = 'JOB-DRYRUN-REEVAL-GUARD-REASON'
    $shaG1 = ('a' * 64)
    Save-JobIntakeJobRecord -RepoRoot $fx -JobId $jobG1 -Rec (
        New-DryRunReevalRec -JobId $jobG1 -Sha $shaG1 -Reason 'SCOPE_VIOLATION')
    Set-FxApproval -RepoRoot $fx -JobId $jobG1 -Sha $shaG1 -Used $true
    $beforeG = $script:MockApplyCount
    $null = Invoke-JobPostApprovalContinuationCycle -RepoRoot $fx
    $recG1 = Read-JobIntakeJobRecord -RepoRoot $fx -JobId $jobG1
    if ((Test-JobPostApprovalBool (Get-JobIntakeRecProp $recG1 'post_approval_blocked')) `
            -and [string](Get-JobIntakeRecProp $recG1 'post_approval_block_reason') -eq 'SCOPE_VIOLATION' `
            -and [string](Get-JobIntakeRecProp $recG1 'lifecycle') -eq 'FINALIZING' `
            -and $script:MockApplyCount -eq $beforeG) { }
    else { $guardFail++ }
    Save-JobIntakeJobRecord -RepoRoot $fx -JobId $jobG1 -Rec ([ordered]@{
            schema_version = 1; job_id = $jobG1; content_sha256 = $shaG1; lifecycle = 'BLOCKED'
        })

    # 2) gate unconsumed
    $jobG2 = 'JOB-DRYRUN-REEVAL-GUARD-UNUSED'
    $shaG2 = ('b' * 64)
    Save-JobIntakeJobRecord -RepoRoot $fx -JobId $jobG2 -Rec (New-DryRunReevalRec -JobId $jobG2 -Sha $shaG2)
    Set-FxApproval -RepoRoot $fx -JobId $jobG2 -Sha $shaG2 -Used $false
    $beforeG = $script:MockApplyCount
    $null = Invoke-JobPostApprovalContinuationCycle -RepoRoot $fx
    $recG2 = Read-JobIntakeJobRecord -RepoRoot $fx -JobId $jobG2
    if ((Test-JobPostApprovalBool (Get-JobIntakeRecProp $recG2 'post_approval_blocked')) `
            -and [string](Get-JobIntakeRecProp $recG2 'post_approval_block_reason') -eq 'DRY_RUN_REPO_IDENTITY_MISMATCH' `
            -and $script:MockApplyCount -eq $beforeG) { }
    else { $guardFail++ }
    Save-JobIntakeJobRecord -RepoRoot $fx -JobId $jobG2 -Rec ([ordered]@{
            schema_version = 1; job_id = $jobG2; content_sha256 = $shaG2; lifecycle = 'BLOCKED'
        })

    # 3) decision=reject
    $jobG3 = 'JOB-DRYRUN-REEVAL-GUARD-REJECT'
    $shaG3 = ('c' * 64)
    Save-JobIntakeJobRecord -RepoRoot $fx -JobId $jobG3 -Rec (New-DryRunReevalRec -JobId $jobG3 -Sha $shaG3)
    Set-FxApproval -RepoRoot $fx -JobId $jobG3 -Sha $shaG3 -Status 'APPROVED' -Decision 'reject' -Used $true
    $beforeG = $script:MockApplyCount
    $null = Invoke-JobPostApprovalContinuationCycle -RepoRoot $fx
    $recG3 = Read-JobIntakeJobRecord -RepoRoot $fx -JobId $jobG3
    if ((Test-JobPostApprovalBool (Get-JobIntakeRecProp $recG3 'post_approval_blocked')) `
            -and [string](Get-JobIntakeRecProp $recG3 'post_approval_block_reason') -eq 'DRY_RUN_REPO_IDENTITY_MISMATCH' `
            -and $script:MockApplyCount -eq $beforeG) { }
    else { $guardFail++ }
    Save-JobIntakeJobRecord -RepoRoot $fx -JobId $jobG3 -Rec ([ordered]@{
            schema_version = 1; job_id = $jobG3; content_sha256 = $shaG3; lifecycle = 'BLOCKED'
        })

    # 4) lifecycle not FINALIZING
    $jobG4 = 'JOB-DRYRUN-REEVAL-GUARD-LIFE'
    $shaG4 = ('d' * 64)
    Save-JobIntakeJobRecord -RepoRoot $fx -JobId $jobG4 -Rec (
        New-DryRunReevalRec -JobId $jobG4 -Sha $shaG4 -Life 'APPROVED')
    Set-FxApproval -RepoRoot $fx -JobId $jobG4 -Sha $shaG4 -Used $true
    $beforeG = $script:MockApplyCount
    $null = Invoke-JobPostApprovalContinuationCycle -RepoRoot $fx
    $recG4 = Read-JobIntakeJobRecord -RepoRoot $fx -JobId $jobG4
    if ((Test-JobPostApprovalBool (Get-JobIntakeRecProp $recG4 'post_approval_blocked')) `
            -and [string](Get-JobIntakeRecProp $recG4 'lifecycle') -eq 'APPROVED' `
            -and [string](Get-JobIntakeRecProp $recG4 'post_approval_block_reason') -eq 'DRY_RUN_REPO_IDENTITY_MISMATCH' `
            -and $script:MockApplyCount -eq $beforeG) { }
    else { $guardFail++ }
    Save-JobIntakeJobRecord -RepoRoot $fx -JobId $jobG4 -Rec ([ordered]@{
            schema_version = 1; job_id = $jobG4; content_sha256 = $shaG4; lifecycle = 'BLOCKED'
        })

    if ($guardFail -eq 0) { Write-Val 'VAL_PAC_DRYRUN_REEVAL_GUARDS=PASS' }
    else { Write-Val ("VAL_PAC_DRYRUN_REEVAL_GUARDS=FAIL count={0}" -f $guardFail); $fail++ }

    # --- 18) directory marker dirty-path contract (RELIABILITY-005 shape) ---
    # Isolated mini-repo so fixture spool/inbox dirt does not pollute classification.
    $fxScope = Join-Path $fx 'dirty-scope-repo'
    New-Item -ItemType Directory -Force -Path $fxScope | Out-Null
    $safeScope = ($fxScope -replace '\\', '/')
    $prevEap2 = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    $null = & git -c ("safe.directory={0}" -f $safeScope) -C $fxScope init 2>&1
    $null = & git -c ("safe.directory={0}" -f $safeScope) -C $fxScope checkout -b main 2>&1
    Set-Content -LiteralPath (Join-Path $fxScope 'README.md') -Value "scope`n" -Encoding UTF8
    $null = & git -c ("safe.directory={0}" -f $safeScope) -C $fxScope add README.md 2>&1
    $null = & git -c ("safe.directory={0}" -f $safeScope) -C $fxScope -c user.email='t@t' -c user.name='t' commit -m 'scope-base' 2>&1
    $ErrorActionPreference = $prevEap2

    $dirAllow = @('scripts', 'tests', 'docs')
    $markerRel = 'scripts/pipeline-cursor-nonui-marker.md'
    $reportRel = 'docs/reports/pipeline-ready-job-pac-marker-val.md'
    New-Item -ItemType Directory -Force -Path (Join-Path $fxScope 'scripts'), (Join-Path $fxScope 'docs\reports') | Out-Null
    Set-Content -LiteralPath (Join-Path $fxScope ($markerRel -replace '/', '\')) -Value "marker`n" -Encoding UTF8
    Set-Content -LiteralPath (Join-Path $fxScope ($reportRel -replace '/', '\')) -Value "ready`n" -Encoding UTF8

    $verified = @(Get-JobPostApprovalVerifiedExactFilePaths -RepoRoot $fxScope `
            -JobAllowPaths $dirAllow `
            -ChangedPaths @('scripts', $markerRel) `
            -BookedChangedPaths @('scripts', $markerRel))
    if ($verified.Count -ne 1 -or $verified[0] -ne $markerRel) {
        Write-Val ("VAL_VERIFIED_EXACT_MARKER=FAIL got={0}" -f ($verified -join ',')); $fail++
    }
    else { Write-Val 'VAL_VERIFIED_EXACT_MARKER=PASS' }

    $scopeOk = Test-JobPostApprovalWorktreeScope -RepoRoot $fxScope -AllowPaths $dirAllow `
        -ReportRel $reportRel -VerifiedExactFiles $verified
    if (-not $scopeOk.Ok) {
        Write-Val ("VAL_MARKER_DIRTY_ALLOWED=FAIL reason={0} unrelated={1}" -f `
                $scopeOk.Reason, ($scopeOk.Unrelated -join ',')); $fail++
    }
    else { Write-Val 'VAL_MARKER_DIRTY_ALLOWED=PASS' }

    $evilRel = 'evil-unrelated.txt'
    Set-Content -LiteralPath (Join-Path $fxScope $evilRel) -Value "x`n" -Encoding UTF8
    $scopeEvil = Test-JobPostApprovalWorktreeScope -RepoRoot $fxScope -AllowPaths $dirAllow `
        -ReportRel $reportRel -VerifiedExactFiles $verified
    if ($scopeEvil.Ok -or $scopeEvil.Reason -ne 'UNEXPECTED_DIRTY_PATH' `
            -or ($scopeEvil.Unrelated -notcontains ($evilRel.ToLowerInvariant()) `
                -and $scopeEvil.Unrelated -notcontains $evilRel)) {
        Write-Val ("VAL_UNRELATED_DIRTY_REJECT=FAIL reason={0} unrelated={1}" -f `
                $scopeEvil.Reason, ($scopeEvil.Unrelated -join ',')); $fail++
    }
    else { Write-Val 'VAL_UNRELATED_DIRTY_REJECT=PASS' }
    Remove-Item -LiteralPath (Join-Path $fxScope $evilRel) -Force -ErrorAction SilentlyContinue

    $sibRel = 'scripts/unverified-sibling.md'
    Set-Content -LiteralPath (Join-Path $fxScope ($sibRel -replace '/', '\')) -Value "sib`n" -Encoding UTF8
    $scopeSib = Test-JobPostApprovalWorktreeScope -RepoRoot $fxScope -AllowPaths $dirAllow `
        -ReportRel $reportRel -VerifiedExactFiles $verified
    if ($scopeSib.Ok -or ($scopeSib.Unrelated -notcontains $sibRel `
                -and $scopeSib.Unrelated -notcontains $sibRel.ToLowerInvariant())) {
        Write-Val ("VAL_UNVERIFIED_SAME_DIR_REJECT=FAIL reason={0} unrelated={1}" -f `
                $scopeSib.Reason, ($scopeSib.Unrelated -join ',')); $fail++
    }
    else { Write-Val 'VAL_UNVERIFIED_SAME_DIR_REJECT=PASS' }
    Remove-Item -LiteralPath (Join-Path $fxScope ($sibRel -replace '/', '\')) -Force -ErrorAction SilentlyContinue

    # file allow_path: exact file entry (commit smoke so dirty=none except none)
    $fileAllow = @('docs/fixtures/job-intake/smoke.md')
    $fxSmokeDir = Join-Path $fxScope 'docs\fixtures\job-intake'
    New-Item -ItemType Directory -Force -Path $fxSmokeDir | Out-Null
    $fxSmoke = Join-Path $fxSmokeDir 'smoke.md'
    Set-Content -LiteralPath $fxSmoke -Value "smoke`n" -Encoding UTF8
    Remove-Item -LiteralPath (Join-Path $fxScope ($markerRel -replace '/', '\')) -Force -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath (Join-Path $fxScope ($reportRel -replace '/', '\')) -Force -ErrorAction SilentlyContinue
    $prevEap3 = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    $null = & git -c ("safe.directory={0}" -f $safeScope) -C $fxScope add -- 'docs/fixtures/job-intake/smoke.md' 2>&1
    $null = & git -c ("safe.directory={0}" -f $safeScope) -C $fxScope -c user.email='t@t' -c user.name='t' commit -m 'smoke' 2>&1
    $ErrorActionPreference = $prevEap3
    $scopeFile = Test-JobPostApprovalWorktreeScope -RepoRoot $fxScope -AllowPaths $fileAllow `
        -ReportRel 'docs/fixtures/job-intake/smoke.md' -VerifiedExactFiles @()
    if (-not $scopeFile.Ok) {
        Write-Val ("VAL_FILE_ALLOWPATH_DIRTY=FAIL reason={0} unrelated={1}" -f `
                $scopeFile.Reason, ($scopeFile.Unrelated -join ',')); $fail++
    }
    else { Write-Val 'VAL_FILE_ALLOWPATH_DIRTY=PASS' }

    Set-Content -LiteralPath (Join-Path $fxScope ($markerRel -replace '/', '\')) -Value "marker`n" -Encoding UTF8
    $trav2 = @(Get-JobPostApprovalVerifiedExactFilePaths -RepoRoot $fxScope `
            -JobAllowPaths $dirAllow `
            -ChangedPaths @('../secrets.txt', 'scripts/../../etc/passwd', 'C:/Windows/system.ini', $markerRel) `
            -BookedChangedPaths @('../secrets.txt', 'scripts/../../etc/passwd', 'C:/Windows/system.ini', $markerRel))
    if ($trav2.Count -ne 1 -or $trav2[0] -ne $markerRel) {
        Write-Val ("VAL_TRAVERSAL_REJECT=FAIL got={0}" -f ($trav2 -join ',')); $fail++
    }
    else { Write-Val 'VAL_TRAVERSAL_REJECT=PASS' }

    $v1 = @(Get-JobPostApprovalVerifiedExactFilePaths -RepoRoot $fxScope -JobAllowPaths $dirAllow `
            -ChangedPaths @($markerRel) -BookedChangedPaths @($markerRel))
    Set-Content -LiteralPath (Join-Path $fxScope 'scripts\extra-dirty.md') -Value "e`n" -Encoding UTF8
    $v2 = @(Get-JobPostApprovalVerifiedExactFilePaths -RepoRoot $fxScope -JobAllowPaths $dirAllow `
            -ChangedPaths @($markerRel) -BookedChangedPaths @($markerRel))
    Set-Content -LiteralPath (Join-Path $fxScope ($reportRel -replace '/', '\')) -Value "ready`n" -Encoding UTF8
    $scopeReplay = Test-JobPostApprovalWorktreeScope -RepoRoot $fxScope -AllowPaths $dirAllow `
        -ReportRel $reportRel -VerifiedExactFiles $v2
    if (($v1 -join ',') -ne ($v2 -join ',') -or $v2.Count -ne 1 `
            -or $scopeReplay.Ok `
            -or (($scopeReplay.Unrelated -notcontains 'scripts/extra-dirty.md') `
                -and ($scopeReplay.Unrelated -notcontains 'scripts/extra-dirty.md'.ToLowerInvariant()))) {
        Write-Val ("VAL_REPLAY_NO_ALLOW_GROWTH=FAIL v1={0} v2={1} scopeOk={2} unrelated={3}" -f `
                ($v1 -join ','), ($v2 -join ','), $scopeReplay.Ok, ($scopeReplay.Unrelated -join ',')); $fail++
    }
    else { Write-Val 'VAL_REPLAY_NO_ALLOW_GROWTH=PASS' }

    # --- DISPATCH-008 PAC binding + Finding 3 project line ---
    $bindCfgDir = Join-Path $fx 'bind-cfg'
    New-Item -ItemType Directory -Force -Path $bindCfgDir | Out-Null
    $vfBind = Join-Path $bindCfgDir 'repo-binding.json'
    $utf8nb = New-Object System.Text.UTF8Encoding $false
    [System.IO.File]::WriteAllText($vfBind, ((@{ repo = 'example/VirtualFactory58'; bound_at_utc = '2026-11-12T00:00:00Z'; bound_by = 'fixture' } | ConvertTo-Json -Compress) + "`n"), $utf8nb)
    $env:PIPELINE_REPO_BINDING_PATH = $vfBind
    Clear-PipelineRepoBindingCache
    $rb = Resolve-JobPostApprovalContinuationExpectedRepo -RepoRoot $main
    $readyTxt = @(
        '# Pipeline READY — JOB-PAC-BIND-MISMATCH'
        ''
        '## READY_FOR_FINALIZE'
        ''
        '```yaml'
        'schema_version: 1'
        'status: READY_FOR_FINALIZE'
        'job_id: JOB-PAC-BIND-MISMATCH'
        'repo: example/kit-repo'
        ('workspace_root: "{0}"' -f (($main -replace '\\', '/')))
        'expected_branch: main'
        'commit_message: "x"'
        'expected_base_sha: deadbeef'
        'allow_paths:'
        '  - docs/fixtures/job-intake/smoke.md'
        '```'
    ) -join "`n"
    $parsedMis = Parse-ReadyForFinalizeReport -ReportText $readyTxt `
        -ExpectedJobId 'JOB-PAC-BIND-MISMATCH' -ExpectedWorkspace $main `
        -ExpectedRepo ([string]$rb.Repo)
    if ($rb.Ok -and $rb.Repo -eq 'example/VirtualFactory58' `
            -and -not $parsedMis.Ok -and $parsedMis.Reason -eq 'REPO_MISMATCH') {
        Write-Val 'VAL_BIND_MISMATCH_PAC=PASS'
    }
    else {
        Write-Val ("VAL_BIND_MISMATCH_PAC=FAIL rb={0}/{1} parsed={2}/{3}" -f `
                $rb.Ok, $rb.Repo, $parsedMis.Ok, $parsedMis.Reason)
        $fail++
    }

    $vfProjRoot = Join-Path $fx 'vf-project'
    New-Item -ItemType Directory -Force -Path $vfProjRoot | Out-Null
    $prevEapP = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    $null = & git -C $vfProjRoot init 2>&1
    $null = & git -C $vfProjRoot config user.email 'p@p' 2>&1
    $null = & git -C $vfProjRoot config user.name 'p' 2>&1
    Set-Content -LiteralPath (Join-Path $vfProjRoot 'README.md') -Value "vf`n" -Encoding UTF8
    $null = & git -C $vfProjRoot add -- README.md 2>&1
    $null = & git -C $vfProjRoot commit -m 'vf' 2>&1
    $null = & git -C $vfProjRoot remote add origin 'https://github.com/example/VirtualFactory58.git' 2>&1
    $ErrorActionPreference = $prevEapP
    $proj = Get-ServedRepoProjectIdentity -RepoRoot $vfProjRoot
    $apprTxt = Build-ApprovalRequestText -JobId 'JOB-FMT-BOUND' -Summary 'Fixture bound project line.' -Project $proj
    if ($proj -eq 'example/VirtualFactory58' -and $apprTxt -match '(?m)^Project: example/VirtualFactory58\s*$') {
        Write-Val 'VAL_FMT_PROJECT_BOUND=PASS'
    }
    else {
        Write-Val ("VAL_FMT_PROJECT_BOUND=FAIL proj={0} text={1}" -f $proj, `
                ($(if ($apprTxt.Length -gt 200) { $apprTxt.Substring(0, 200) } else { $apprTxt })))
        $fail++
    }
    # --- DISPATCH-012 Get-ServedRepoProjectIdentity URL parse (TrimEnd char-set bug) ---
    $projParseRoot = Join-Path $fx 'project-identity-parse'
    New-Item -ItemType Directory -Force -Path $projParseRoot | Out-Null
    function New-ProjectIdentityParseRepo([string]$DirName, [string]$RemoteUrl) {
        $d = Join-Path $projParseRoot $DirName
        New-Item -ItemType Directory -Force -Path $d | Out-Null
        $prev = $ErrorActionPreference
        $ErrorActionPreference = 'Continue'
        $null = & git -C $d init 2>&1
        $null = & git -C $d config user.email 'p@parse.invalid' 2>&1
        $null = & git -C $d config user.name 'pparse' 2>&1
        Set-Content -LiteralPath (Join-Path $d 'README.md') -Value "p`n" -Encoding UTF8
        $null = & git -C $d add -- README.md 2>&1
        $null = & git -C $d commit -m 'p' 2>&1
        $null = & git -C $d remote add origin $RemoteUrl 2>&1
        $ErrorActionPreference = $prev
        return $d
    }
    $projCases = @(
        @{ Name = 'HTTPS_GIT'; Url = 'https://github.com/example/served-repo.git'; Expect = 'example/served-repo' }
        @{ Name = 'HTTPS_NOGIT'; Url = 'https://github.com/example/served-repo'; Expect = 'example/served-repo' }
        @{ Name = 'SSH_GIT'; Url = 'git@github.com:example/served-repo.git'; Expect = 'example/served-repo' }
        @{ Name = 'ENDS_G_GIT'; Url = 'https://github.com/synthowner/RepoEndingG.git'; Expect = 'synthowner/RepoEndingG' }
        @{ Name = 'ENDS_G_NOGIT'; Url = 'https://github.com/synthowner/RepoEndingG'; Expect = 'synthowner/RepoEndingG' }
        @{ Name = 'ENDS_I_GIT'; Url = 'https://github.com/synthowner/RepoEndingI.git'; Expect = 'synthowner/RepoEndingI' }
        @{ Name = 'ENDS_I_NOGIT'; Url = 'https://github.com/synthowner/RepoEndingI'; Expect = 'synthowner/RepoEndingI' }
        @{ Name = 'REGRESSION_PIPELINE'; Url = 'https://github.com/example/kit-repo.git'; Expect = 'example/kit-repo' }
    )
    foreach ($c in $projCases) {
        $repoDir = New-ProjectIdentityParseRepo -DirName $c.Name -RemoteUrl $c.Url
        $got = Get-ServedRepoProjectIdentity -RepoRoot $repoDir
        if ([string]$got -eq [string]$c.Expect) {
            Write-Val ("VAL_PROJECT_IDENT_PARSE_{0}=PASS" -f $c.Name)
        }
        else {
            Write-Val ("VAL_PROJECT_IDENT_PARSE_{0}=FAIL got={1} expect={2}" -f $c.Name, $got, $c.Expect)
            $fail++
        }
    }

    Remove-Item Env:PIPELINE_REPO_BINDING_PATH -ErrorAction SilentlyContinue
    Clear-PipelineRepoBindingCache

    # --- DISPATCH-031: VAL_CONT_NOOP_* (post-approval continuation) ---
    $reportRelPa = 'docs/telegram-pilot/work/telegramtest-real-noop-fixture.md'
    $gateDiagPa = @{
        ue_editor_gate_applied  = $true
        ue_editor_gate_reason   = 'OK'
        ue_editor_pre_gate_kind = 'noop'
    }

    $jobPaOk = 'JOB-POST-APPR-VAL-NOOP-GATE-OK-001'
    $ridPaOk = 'intake-postnoopok01'
    $typedPaOk = Get-JobLifecycleContinuationTypedRequestId $ridPaOk
    $shaPaOk = New-FxJobMd -InboxDir $fxInbox -JobId $jobPaOk -Allow $reportRelPa
    Save-JobIntakeJobRecord -RepoRoot $fx -JobId $jobPaOk -Rec (New-AwaitRec -JobId $jobPaOk -Rid $ridPaOk `
            -TypedRid $typedPaOk -Sha $shaPaOk -BaseSha $baseSha -Allow @($reportRelPa))
    Write-AgentOk -RepoRoot $fx -Rid $ridPaOk -JobId $jobPaOk -Paths @($reportRelPa) `
        -Kind 'noop' -Diagnostics $gateDiagPa
    Write-TypedOk -RepoRoot $fx -Rid $typedPaOk
    Set-FxApproval -RepoRoot $fx -JobId $jobPaOk -Sha $shaPaOk
    $script:MockApplyCount = 0
    $rPaOk = Invoke-JobPostApprovalContinuationForJob -RepoRoot $fx -JobId $jobPaOk `
        -Rec (Read-JobIntakeJobRecord -RepoRoot $fx -JobId $jobPaOk)
    if ($rPaOk.Status -eq 'PARKED' -and [string]$rPaOk.Reason -eq 'PUBLICATION_NOT_DECIDED' `
            -and [string]$rPaOk.Reason -ne 'AGENT_NOT_COMPLETED_EDIT') {
        Write-Val 'VAL_CONT_NOOP_GATE_OK=PASS'
    }
    else {
        Write-Val ("VAL_CONT_NOOP_GATE_OK=FAIL status={0} reason={1}" -f $rPaOk.Status, $rPaOk.Reason)
        $fail++
    }

    $jobPaNg = 'JOB-POST-APPR-VAL-NOOP-NO-GATE-001'
    $ridPaNg = 'intake-postnoopng01'
    $typedPaNg = Get-JobLifecycleContinuationTypedRequestId $ridPaNg
    $shaPaNg = New-FxJobMd -InboxDir $fxInbox -JobId $jobPaNg -Allow $reportRelPa
    Save-JobIntakeJobRecord -RepoRoot $fx -JobId $jobPaNg -Rec (New-AwaitRec -JobId $jobPaNg -Rid $ridPaNg `
            -TypedRid $typedPaNg -Sha $shaPaNg -BaseSha $baseSha -Allow @($reportRelPa))
    Write-AgentOk -RepoRoot $fx -Rid $ridPaNg -JobId $jobPaNg -Paths @($reportRelPa) -Kind 'noop'
    Write-TypedOk -RepoRoot $fx -Rid $typedPaNg
    Set-FxApproval -RepoRoot $fx -JobId $jobPaNg -Sha $shaPaNg
    $rPaNg = Invoke-JobPostApprovalContinuationForJob -RepoRoot $fx -JobId $jobPaNg `
        -Rec (Read-JobIntakeJobRecord -RepoRoot $fx -JobId $jobPaNg)
    if ($rPaNg.Status -eq 'BLOCKED' -and [string]$rPaNg.Reason -eq 'AGENT_NOT_COMPLETED_EDIT') {
        Write-Val 'VAL_CONT_NOOP_NO_GATE=PASS'
    }
    else {
        Write-Val ("VAL_CONT_NOOP_NO_GATE=FAIL status={0} reason={1}" -f $rPaNg.Status, $rPaNg.Reason)
        $fail++
    }

    $jobPaBad = 'JOB-POST-APPR-VAL-NOOP-GATE-BAD-001'
    $ridPaBad = 'intake-postnoopbad01'
    $typedPaBad = Get-JobLifecycleContinuationTypedRequestId $ridPaBad
    $shaPaBad = New-FxJobMd -InboxDir $fxInbox -JobId $jobPaBad -Allow $reportRelPa
    Save-JobIntakeJobRecord -RepoRoot $fx -JobId $jobPaBad -Rec (New-AwaitRec -JobId $jobPaBad -Rid $ridPaBad `
            -TypedRid $typedPaBad -Sha $shaPaBad -BaseSha $baseSha -Allow @($reportRelPa))
    Write-AgentOk -RepoRoot $fx -Rid $ridPaBad -JobId $jobPaBad -Paths @($reportRelPa) `
        -Kind 'noop' -Diagnostics @{
            ue_editor_gate_applied = $true
            ue_editor_gate_reason  = 'STATUS_NOT_SUCCEEDED:BLOCKED'
        }
    Write-TypedOk -RepoRoot $fx -Rid $typedPaBad
    Set-FxApproval -RepoRoot $fx -JobId $jobPaBad -Sha $shaPaBad
    $rPaBad = Invoke-JobPostApprovalContinuationForJob -RepoRoot $fx -JobId $jobPaBad `
        -Rec (Read-JobIntakeJobRecord -RepoRoot $fx -JobId $jobPaBad)
    if ($rPaBad.Status -eq 'BLOCKED' -and [string]$rPaBad.Reason -eq 'AGENT_NOT_COMPLETED_EDIT') {
        Write-Val 'VAL_CONT_NOOP_GATE_NON_OK=PASS'
    }
    else {
        Write-Val ("VAL_CONT_NOOP_GATE_NON_OK=FAIL status={0} reason={1}" -f $rPaBad.Status, $rPaBad.Reason)
        $fail++
    }

    # DISPATCH-062: agent_task_poc publication: auto writes the existing decision binding and finalizes.
    $jobAuto = 'JOB-POST-APPR-VAL-AUTO-001'
    $ridAuto = 'intake-postauto01'
    $typedAuto = Get-JobLifecycleContinuationTypedRequestId $ridAuto
    $shaAuto = New-FxJobMd -InboxDir $fxInbox -JobId $jobAuto -Type 'agent_task_poc' -Publication 'auto'
    Save-JobIntakeJobRecord -RepoRoot $fx -JobId $jobAuto -Rec (New-AwaitRec -JobId $jobAuto -Rid $ridAuto -TypedRid $typedAuto -Sha $shaAuto -BaseSha $baseSha)
    Write-AgentOk -RepoRoot $fx -Rid $ridAuto -JobId $jobAuto -Paths @('docs/fixtures/job-intake/smoke.md')
    Write-TypedOk -RepoRoot $fx -Rid $typedAuto
    Set-FxApproval -RepoRoot $fx -JobId $jobAuto -Sha $shaAuto
    $script:MockApplyCount = 0
    $rAuto1 = Invoke-JobPostApprovalContinuationForJob -RepoRoot $fx -JobId $jobAuto `
        -Rec (Read-JobIntakeJobRecord -RepoRoot $fx -JobId $jobAuto)
    $recAuto1 = Read-JobIntakeJobRecord -RepoRoot $fx -JobId $jobAuto
    $fpAuto = [string](Get-JobIntakeRecProp $recAuto1 'post_approval_ready_fingerprint')
    $decAuto = Read-PublicationDecisionRecord -RepoRoot $fx -JobId $jobAuto
    $srcAuto = ''
    if ($null -ne $decAuto) { $srcAuto = (Get-PublicationDecisionProp $decAuto 'decision_source') }
    $authAuto = Test-PublicationDecisionAuthorization -RepoRoot $fx -JobId $jobAuto -ReadyFingerprint $fpAuto -LiveJobSha256 $shaAuto
    $rAuto2 = Invoke-JobPostApprovalContinuationForJob -RepoRoot $fx -JobId $jobAuto `
        -Rec (Read-JobIntakeJobRecord -RepoRoot $fx -JobId $jobAuto)
    $lifeAuto = [string](Get-JobIntakeRecProp (Read-JobIntakeJobRecord -RepoRoot $fx -JobId $jobAuto) 'lifecycle')
    if (-not (Get-Command Write-GitHubResidentOutcomeRecordFile -ErrorAction SilentlyContinue)) {
        . (Join-Path $here 'GitHubResidentDispatchCommon.ps1')
    }
    $outAuto = Write-GitHubResidentOutcomeRecordFile -RepoRoot $fx -JobId $jobAuto -JobSha256 $shaAuto -Outcome 'VERIFIED' -RecordedBy 'dispatch-062'
    $outObj = $null
    try { $outObj = Get-Content -LiteralPath $outAuto -Raw -Encoding UTF8 | ConvertFrom-Json } catch { $outObj = $null }
    $outSource = ''
    if ($null -ne $outObj -and $null -ne $outObj.PSObject.Properties['decision_source']) { $outSource = [string]$outObj.decision_source }
    $sumAuto = Build-ExecutionApprovalSummary -JobId $jobAuto -AllowPaths @('docs/fixtures/job-intake/smoke.md') -PublicationAuto
    if ($rAuto1.Status -eq 'PARKED' -and $script:MockApplyCount -eq 1 -and $srcAuto -eq 'auto' -and [bool]$authAuto.Ok `
            -and $rAuto2.Status -eq 'VERIFIED' -and $lifeAuto -eq 'VERIFIED' -and $outSource -eq 'auto' `
            -and $sumAuto.Contains('Publication is automatic; this approval covers it.')) {
        Write-Val 'VAL_AGENT_AUTO_PUBLICATION=PASS'
    }
    else {
        Write-Val ("VAL_AGENT_AUTO_PUBLICATION=FAIL park={0} apply={1} source={2} auth={3}/{4} run={5} life={6} out={7}" -f `
                $rAuto1.Status, $script:MockApplyCount, $srcAuto, [bool]$authAuto.Ok, [string]$authAuto.Reason, $rAuto2.Status, $lifeAuto, $outSource)
        $fail++
    }

    $jobAbsent = 'JOB-POST-APPR-VAL-AUTO-ABSENT-001'
    $ridAbsent = 'intake-postabsent01'
    $typedAbsent = Get-JobLifecycleContinuationTypedRequestId $ridAbsent
    $shaAbsent = New-FxJobMd -InboxDir $fxInbox -JobId $jobAbsent -Type 'agent_task_poc'
    Save-JobIntakeJobRecord -RepoRoot $fx -JobId $jobAbsent -Rec (New-AwaitRec -JobId $jobAbsent -Rid $ridAbsent -TypedRid $typedAbsent -Sha $shaAbsent -BaseSha $baseSha)
    Write-AgentOk -RepoRoot $fx -Rid $ridAbsent -JobId $jobAbsent -Paths @('docs/fixtures/job-intake/smoke.md')
    Write-TypedOk -RepoRoot $fx -Rid $typedAbsent
    Set-FxApproval -RepoRoot $fx -JobId $jobAbsent -Sha $shaAbsent
    $beforeAbsent = $script:MockApplyCount
    $rAbs1 = Invoke-JobPostApprovalContinuationForJob -RepoRoot $fx -JobId $jobAbsent `
        -Rec (Read-JobIntakeJobRecord -RepoRoot $fx -JobId $jobAbsent)
    $rAbs2 = Invoke-JobPostApprovalContinuationForJob -RepoRoot $fx -JobId $jobAbsent `
        -Rec (Read-JobIntakeJobRecord -RepoRoot $fx -JobId $jobAbsent)
    $lifeAbs = [string](Get-JobIntakeRecProp (Read-JobIntakeJobRecord -RepoRoot $fx -JobId $jobAbsent) 'lifecycle')
    $decAbs = Read-PublicationDecisionRecord -RepoRoot $fx -JobId $jobAbsent
    $srcAbs = ''
    if ($null -ne $decAbs) { $srcAbs = (Get-PublicationDecisionProp $decAbs 'decision_source') }
    $fpAbs = [string](Get-JobIntakeRecProp (Read-JobIntakeJobRecord -RepoRoot $fx -JobId $jobAbsent) 'post_approval_ready_fingerprint')
    $authAbs = Test-PublicationDecisionAuthorization -RepoRoot $fx -JobId $jobAbsent -ReadyFingerprint $fpAbs -LiveJobSha256 $shaAbsent
    if ($rAbs1.Status -eq 'PARKED' -and $rAbs1.Reason -eq 'PUBLICATION_NOT_DECIDED' -and $srcAbs -eq 'auto' -and [bool]$authAbs.Ok `
            -and $rAbs2.Status -eq 'VERIFIED' -and $lifeAbs -eq 'VERIFIED' -and $script:MockApplyCount -eq ($beforeAbsent + 1)) {
        Write-Val 'VAL_AGENT_PUBLICATION_ABSENT_AUTO=PASS'
    }
    else {
        Write-Val ("VAL_AGENT_PUBLICATION_ABSENT_AUTO=FAIL s1={0}/{1} s2={2} life={3} source={4} auth={5} apply={6}" -f `
                $rAbs1.Status, $rAbs1.Reason, $rAbs2.Status, $lifeAbs, $srcAbs, [bool]$authAbs.Ok, $script:MockApplyCount)
        $fail++
    }

    $jobHold = 'JOB-POST-APPR-VAL-HOLD-001'
    $ridHold = 'intake-posthold01'
    $typedHold = Get-JobLifecycleContinuationTypedRequestId $ridHold
    $shaHold = New-FxJobMd -InboxDir $fxInbox -JobId $jobHold -Type 'agent_task_poc' -Publication 'hold'
    Save-JobIntakeJobRecord -RepoRoot $fx -JobId $jobHold -Rec (New-AwaitRec -JobId $jobHold -Rid $ridHold -TypedRid $typedHold -Sha $shaHold -BaseSha $baseSha)
    Write-AgentOk -RepoRoot $fx -Rid $ridHold -JobId $jobHold -Paths @('docs/fixtures/job-intake/smoke.md')
    Write-TypedOk -RepoRoot $fx -Rid $typedHold
    Set-FxApproval -RepoRoot $fx -JobId $jobHold -Sha $shaHold
    $beforeHold = $script:MockApplyCount
    $rHold1 = Invoke-JobPostApprovalContinuationForJob -RepoRoot $fx -JobId $jobHold `
        -Rec (Read-JobIntakeJobRecord -RepoRoot $fx -JobId $jobHold)
    $rHold2 = Invoke-JobPostApprovalContinuationForJob -RepoRoot $fx -JobId $jobHold `
        -Rec (Read-JobIntakeJobRecord -RepoRoot $fx -JobId $jobHold)
    $lifeHold = [string](Get-JobIntakeRecProp (Read-JobIntakeJobRecord -RepoRoot $fx -JobId $jobHold) 'lifecycle')
    $decHold = Test-Path -LiteralPath (Get-PublicationDecisionPath -RepoRoot $fx -JobId $jobHold)
    $holdDir = Join-Path $fx '.pipeline-local\github-resident-dispatch'
    if (Get-Command Get-GitHubResidentDispatchDir -ErrorAction SilentlyContinue) {
        $holdDir = Get-GitHubResidentDispatchDir -RepoRoot $fx
    }
    $holdNotice = ''
    foreach ($holdName in @('park-notice-' + $jobHold + '.capture.json', 'COMPLETED-' + $jobHold + '.json')) {
        $holdCap = Join-Path $holdDir $holdName
        if (Test-Path -LiteralPath $holdCap) {
            try { $holdNotice = [string]((Get-Content -LiteralPath $holdCap -Raw -Encoding UTF8 | ConvertFrom-Json).text) } catch { $holdNotice = '' }
            if (-not [string]::IsNullOrWhiteSpace($holdNotice)) { break }
        }
    }
    if ([string]::IsNullOrWhiteSpace($holdNotice)) {
        $holdLog = Join-Path $holdDir 'logs\resident-dispatch.log'
        if (Test-Path -LiteralPath $holdLog) {
            $holdNotice = [string](Get-Content -LiteralPath $holdLog -Raw -Encoding UTF8)
        }
    }
    if ($rHold1.Status -eq 'PARKED' -and $rHold1.Reason -eq 'PUBLICATION_NOT_DECIDED' -and $rHold2.Status -eq 'PARKED' `
            -and $lifeHold -eq 'AWAITING_PUBLICATION_DECISION' -and -not $decHold -and $script:MockApplyCount -eq $beforeHold `
            -and $holdNotice.Contains('Work finished; results parked by the paper (publication: hold).') `
            -and -not $holdNotice.Contains('Next: use the Publish / Discard buttons on the release notice that follows.')) {
        Write-Val 'VAL_AGENT_PUBLICATION_HOLD_PARKS=PASS'
    }
    else {
        Write-Val ("VAL_AGENT_PUBLICATION_HOLD_PARKS=FAIL s1={0}/{1} s2={2} life={3} dec={4} apply={5} notice={6}" -f `
                $rHold1.Status, $rHold1.Reason, $rHold2.Status, $lifeHold, $decHold, $script:MockApplyCount, $holdNotice)
        $fail++
    }

    # DISPATCH-076 (f): generic approval summary. hold is accepted and not auto; an absent field is auto; bogus is refused.
    $script:GitHubResidentDispatchExecGateNotifyDryRun = $true
    function Invoke-FxSummaryNotify([string]$JobId, [string]$Publication) {
        $sha = New-FxJobMd -InboxDir $fxInbox -JobId $JobId -Type 'agent_task_poc' -Publication $Publication
        $paperPath = Join-Path $fxInbox ($JobId + '.md')
        $paper = [System.IO.File]::ReadAllText($paperPath)
        $live = Get-LiveJobInboxSha256 -RepoRoot $fx -JobId $JobId
        $useSha = $sha
        if ($live.Ok) { $useSha = [string]$live.Sha256 }
        return (Invoke-GitHubResidentDispatchExecutionGateNotify -RepoRoot $fx -JobId $JobId -ContentSha256 $useSha -PaperText $paper)
    }
    $nFHold = Invoke-FxSummaryNotify 'JOB-POST-APPR-VAL-SUM-HOLD' 'hold'
    $nFAbs = Invoke-FxSummaryNotify 'JOB-POST-APPR-VAL-SUM-ABSENT' ''
    $nFBad = Invoke-FxSummaryNotify 'JOB-POST-APPR-VAL-SUM-BOGUS' 'bogus'
    $holdText = [string]$nFHold.Output
    $absText = [string]$nFAbs.Output
    if ([string]$nFHold.Reason -eq 'APPROVAL_NOTIFY_DRY_RUN' -and $holdText.Contains('Results are parked for a local publish decision.') `
            -and -not $holdText.Contains('Publication is automatic; this approval covers it.') `
            -and [string]$nFAbs.Reason -eq 'APPROVAL_NOTIFY_DRY_RUN' -and $absText.Contains('Publication is automatic; this approval covers it.') `
            -and [string]$nFBad.Reason -eq 'PUBLICATION_VALUE_INVALID' -and [string]$nFBad.Output -notmatch 'APPROVAL_NOTIFY') {
        Write-Val 'VAL_AGENT_APPROVAL_SUMMARY_PUBLICATION=PASS'
    }
    else {
        Write-Val ("VAL_AGENT_APPROVAL_SUMMARY_PUBLICATION=FAIL hold={0} absent={1} bogus={2}" -f $nFHold.Reason, $nFAbs.Reason, $nFBad.Reason)
        $fail++
    }

    # DISPATCH-083 (b): local HEAD stays at the READY base; origin/main is a non-benign commit.
    # The publication precondition blocks in the drift family and sends one notice at the bound.
    $job83 = 'JOB-DISPATCH-083-PAC-ORIGIN'
    $rid83 = 'intake-dispatch083b'
    $typed83 = Get-JobLifecycleContinuationTypedRequestId $rid83
    $sha83 = New-FxJobMd -InboxDir $fxInbox -JobId $job83 -Type 'agent_task_poc' -Publication 'hold'
    Save-JobIntakeJobRecord -RepoRoot $fx -JobId $job83 -Rec (New-AwaitRec -JobId $job83 -Rid $rid83 -TypedRid $typed83 -Sha $sha83 -BaseSha $baseSha)
    Write-AgentOk -RepoRoot $fx -Rid $rid83 -JobId $job83 -Paths @('docs/fixtures/job-intake/smoke.md')
    Write-TypedOk -RepoRoot $fx -Rid $typed83
    Set-FxApproval -RepoRoot $fx -JobId $job83 -Sha $sha83
    $adv83 = Join-Path $fx '083-origin-advance'
    $prev83 = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    $null = & git -c ("safe.directory={0}" -f $safe) -C $fx worktree add -b dispatch-083-origin $adv83 HEAD 2>&1
    if ($LASTEXITCODE -ne 0) { $ErrorActionPreference = $prev83; throw 'DISPATCH083_WORKTREE_ADD_FAILED' }
    $foreign83 = 'docs/dispatch-083-foreign.md'
    $foreignFull = Join-Path $adv83 ($foreign83 -replace '/', '\')
    New-Item -ItemType Directory -Force -Path (Split-Path -Parent $foreignFull) | Out-Null
    $utf8nb83 = New-Object System.Text.UTF8Encoding $false
    [System.IO.File]::WriteAllText($foreignFull, "foreign`n", $utf8nb83)
    $advSafe = ($adv83 -replace '\\', '/')
    $null = & git -c ("safe.directory={0}" -f $advSafe) -C $adv83 add -- $foreign83 2>&1
    if ($LASTEXITCODE -ne 0) { $ErrorActionPreference = $prev83; throw 'DISPATCH083_ADVANCE_ADD_FAILED' }
    $null = & git -c ("safe.directory={0}" -f $advSafe) -C $adv83 -c user.email='t@t' -c user.name='t' commit -m 'nonbenign origin' 2>&1
    if ($LASTEXITCODE -ne 0) { $ErrorActionPreference = $prev83; throw 'DISPATCH083_ADVANCE_COMMIT_FAILED' }
    $tip83 = ((& git -c ("safe.directory={0}" -f $advSafe) -C $adv83 rev-parse HEAD 2>&1) | Out-String).Trim().ToLowerInvariant()
    $null = & git -c ("safe.directory={0}" -f $safe) -C $fx update-ref refs/remotes/origin/main $tip83 2>&1
    if ($LASTEXITCODE -ne 0) { $ErrorActionPreference = $prev83; throw 'DISPATCH083_ORIGIN_REF_FAILED' }
    $null = & git -c ("safe.directory={0}" -f $safe) -C $fx worktree remove $adv83 2>&1
    if ($LASTEXITCODE -ne 0) { $ErrorActionPreference = $prev83; throw 'DISPATCH083_WORKTREE_REMOVE_FAILED' }
    $headBefore83 = ((& git -c ("safe.directory={0}" -f $safe) -C $fx rev-parse HEAD 2>&1) | Out-String).Trim().ToLowerInvariant()
    $ErrorActionPreference = $prev83
    $script:GitHubResidentDispatchLifecycleNotifyDryRun = $true
    $script:JobIntakeNotifyDryRun = $true
    $statuses83 = New-Object System.Collections.Generic.List[string]
    $run83 = $null
    for ($i83 = 0; $i83 -lt 6; $i83++) {
        $run83 = Invoke-JobPostApprovalContinuationForJob -RepoRoot $fx -JobId $job83 `
            -Rec (Read-JobIntakeJobRecord -RepoRoot $fx -JobId $job83)
        [void]$statuses83.Add([string]$run83.Status)
    }
    $rec83 = Read-JobIntakeJobRecord -RepoRoot $fx -JobId $job83
    $safeJob83 = ($job83 -replace '[^A-Za-z0-9._-]', '_')
    $notice83 = Join-Path $fx ('.pipeline-local\github-resident-dispatch\finalization-wait-notify-' + $safeJob83 + '.json')
    $capture83 = Join-Path $fx ('.pipeline-local\github-resident-dispatch\BLOCKED-' + $job83 + '.json')
    $noticeText83 = ''
    if (Test-Path -LiteralPath $capture83) { $noticeText83 = [System.IO.File]::ReadAllText($capture83) }
    $headAfter83 = ((& git -c ("safe.directory={0}" -f $safe) -C $fx rev-parse HEAD 2>&1) | Out-String).Trim().ToLowerInvariant()
    $early83 = ($statuses83[0] -eq 'WAITING' -and $statuses83[1] -eq 'WAITING' -and $statuses83[2] -eq 'WAITING' -and $statuses83[3] -eq 'WAITING')
    $bound83 = ($statuses83[4] -eq 'BLOCKED' -and $statuses83[5] -eq 'BLOCKED')
    $blocked83 = (Test-JobPostApprovalBool (Get-JobIntakeRecProp $rec83 'post_approval_blocked'))
    $reason83 = [string](Get-JobIntakeRecProp $rec83 'post_approval_block_reason')
    $noticeOk83 = (Test-Path -LiteralPath $notice83) -and $noticeText83.Contains($foreign83) -and $noticeText83.Contains('Blocked')
    if ($early83 -and $bound83 -and $blocked83 -and $reason83 -eq 'BASE_SHA_DRIFT' `
            -and $noticeOk83 -and ($headAfter83 -eq $headBefore83) -and ($headAfter83 -eq $baseSha.Trim().ToLowerInvariant()) `
            -and ($tip83 -ne $headAfter83)) {
        Write-Val 'VAL_083_PAC_ORIGIN_NONBENIGN=PASS'
    }
    else {
        Write-Val ("VAL_083_PAC_ORIGIN_NONBENIGN=FAIL statuses={0} blocked={1} reason={2} head={3} tip={4} notice={5}" -f `
                ($statuses83 -join ','), $blocked83, $reason83, $headAfter83, $tip83, $noticeOk83)
        $fail++
    }
    $null = & git -c ("safe.directory={0}" -f $safe) -C $fx update-ref refs/remotes/origin/main $baseSha 2>&1

    if ($fail -eq 0) {
        Write-Val 'JOB_POST_APPROVAL_CONTINUATION_LOCAL_VALIDATION=PASS'
        exit 0
    }
    Write-Val ("JOB_POST_APPROVAL_CONTINUATION_LOCAL_VALIDATION=FAIL count={0}" -f $fail)
    exit 1
}
catch {
    Write-Val 'JOB_POST_APPROVAL_CONTINUATION_LOCAL_VALIDATION=FAIL'
    Write-Val ("REASON=SCRIPT_ERROR DETAIL={0}" -f $_.Exception.Message)
    Write-Val ("STACK={0}" -f $_.ScriptStackTrace)
    exit 1
}
finally {
    $script:JobPostApprovalContinuationRunnerInvoker = $null
    $script:JobIntakeStateOverride = $null
    $script:AgentTaskBridgeSpoolOverride = $null
    $script:TypedBridgeSpoolOverride = $null
    Remove-Item Env:JOB_INTAKE_STATE_OVERRIDE -ErrorAction SilentlyContinue
    Remove-Item Env:AGENT_TASK_BRIDGE_SPOOL_OVERRIDE -ErrorAction SilentlyContinue
    Remove-Item Env:TYPED_BRIDGE_SPOOL_OVERRIDE -ErrorAction SilentlyContinue
    Remove-Item Env:PIPELINE_REPO_BINDING_PATH -ErrorAction SilentlyContinue
    if (Test-Path -LiteralPath $fx) {
        try { Remove-Item -LiteralPath $fx -Recurse -Force -ErrorAction SilentlyContinue } catch { }
    }
}
