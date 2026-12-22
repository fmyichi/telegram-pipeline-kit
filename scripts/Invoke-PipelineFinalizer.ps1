<#
.SYNOPSIS
  Pipeline Finalizer — DryRun validation or explicit -Apply mutation.

.DESCRIPTION
  Modes (mutually exclusive, required):
    -DryRun  read-only plan validation
    -Apply   stage/commit/push/verify under fail-closed preflight

  Never force-pushes. Never mutates without -Apply.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$ReportPath,
    [string]$RepoRoot = '',
    [string]$ExpectedJobId = '',
    [switch]$DryRun,
    [switch]$Apply,
    [switch]$Json,
    [switch]$SkipTelegram,
    [switch]$InjectTelegramFail
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$here = Split-Path -Parent $PSCommandPath
. (Join-Path $here 'ApprovalGateCommon.ps1')
. (Join-Path $here 'PipelineFinalizerCommon.ps1')

function Write-Fin([string]$m) { Write-Host $m }

function Get-RepoRoot([string]$Hint) {
    if (-not [string]::IsNullOrWhiteSpace($Hint)) {
        return (Get-FinalizerNormalizedPath (Resolve-Path -LiteralPath $Hint).Path)
    }
    return (Get-FinalizerNormalizedPath (Resolve-Path -LiteralPath (Join-Path $here '..')).Path)
}

function Emit-Result {
    param(
        [string]$Result,
        [string]$Reason = '',
        [hashtable]$Extra = $null,
        [string[]]$Mutations = @()
    )
    Write-Fin ("FINALIZER_RESULT={0}" -f $Result)
    if (-not [string]::IsNullOrWhiteSpace($Reason)) {
        Write-Fin ("REASON={0}" -f $Reason)
    }
    if ($null -ne $Extra) {
        foreach ($k in ($Extra.Keys | Sort-Object)) {
            Write-Fin ("{0}={1}" -f $k, $Extra[$k])
        }
    }
    if ($null -eq $Mutations -or $Mutations.Length -eq 0) {
        Write-Fin 'MUTATIONS_EXECUTED=NONE'
    }
    else {
        Write-Fin ("MUTATIONS_EXECUTED={0}" -f ($Mutations -join ','))
    }
}

function Test-SameFinalizeAttempt {
    param([hashtable]$State, [string]$JobId, [string]$ReadyFp, [string]$CandFp, [string]$CommitMsg)
    if ([string]$State['job_id'] -ne $JobId) { return $false }
    if ([string]$State['ready_fingerprint'] -ne $ReadyFp) { return $false }
    if ([string]$State['candidate_fingerprint'] -ne $CandFp) { return $false }
    if ([string]$State['commit_message'] -ne $CommitMsg) { return $false }
    return $true
}

$lock = $null
$repo = $null
$mutations = New-Object System.Collections.Generic.List[string]
try {
    if ($DryRun -and $Apply) {
        Emit-Result -Result 'BLOCKED_NEEDS_ALPHA' -Reason 'MODE_CONFLICT'
        exit 2
    }
    if (-not $DryRun -and -not $Apply) {
        Emit-Result -Result 'BLOCKED_NEEDS_ALPHA' -Reason 'MODE_REQUIRED' `
            -Extra @{ DETAIL = 'Pass exactly one of -DryRun or -Apply.' }
        exit 2
    }

    $repo = Get-RepoRoot -Hint $RepoRoot
    $mode = $(if ($Apply) { 'APPLY' } else { 'DRY_RUN' })
    Write-Fin ("FINALIZER_REPO={0}" -f $repo)
    Write-Fin ("MODE={0}" -f $mode)

    # Stamp ExpectedRepo from the installation binding before Parse / identity
    # (DISPATCH-025 / TRIAL-011 DRY_RUN_REPO_MISMATCH). Fail closed when binding
    # cannot resolve. Comparison semantics and reason codes unchanged.
    if (-not (Get-Command Initialize-PipelineRepoBindingForProcess -ErrorAction SilentlyContinue)) {
        Emit-Result -Result 'BLOCKED_NEEDS_ALPHA' -Reason 'BINDING_HELPER_MISSING'
        exit 4
    }
    $bind = Initialize-PipelineRepoBindingForProcess -RepoRoot $repo
    if (-not $bind.Ok) {
        Emit-Result -Result 'BLOCKED_NEEDS_ALPHA' -Reason ('BINDING_' + [string]$bind.Reason)
        exit 4
    }
    Write-Fin ("REPO_BINDING repo={0} source={1}" -f $bind.Repo, $bind.Source)

    if (-not (Test-Path -LiteralPath $ReportPath)) {
        Emit-Result -Result 'BLOCKED_NEEDS_ALPHA' -Reason 'REPORT_MISSING' -Extra @{ PATH = $ReportPath }
        exit 3
    }
    $reportFull = (Resolve-Path -LiteralPath $ReportPath).Path
    $reportRel = ConvertTo-RepoRelativePath -RepoRoot $repo -Path $reportFull
    if ($null -eq $reportRel) {
        Emit-Result -Result 'BLOCKED_NEEDS_ALPHA' -Reason 'REPORT_OUTSIDE_REPO'
        exit 3
    }

    $lockPath = Get-FinalizerLockPath -Repo $repo
    try {
        $lock = Enter-FinalizerLock -LockPath $lockPath -TimeoutMs 8000
    }
    catch {
        Emit-Result -Result 'BLOCKED_NEEDS_ALPHA' -Reason 'LOCK_BUSY'
        exit 5
    }

    $raw = Get-Content -LiteralPath $reportFull -Raw -Encoding UTF8
    $parsed = Parse-ReadyForFinalizeReport -ReportText $raw `
        -ExpectedJobId $ExpectedJobId -ExpectedWorkspace $repo `
        -ExpectedRepo $script:PipelineFinalizerExpectedRepo
    if (-not $parsed.Ok) {
        $extra = @{}
        if ($parsed.PSObject.Properties['Detail'] -and -not [string]::IsNullOrWhiteSpace([string]$parsed.Detail)) {
            $extra['DETAIL'] = [string]$parsed.Detail
        }
        Emit-Result -Result 'BLOCKED_NEEDS_ALPHA' -Reason $parsed.Reason -Extra $extra
        exit 4
    }
    $ready = @{}
    foreach ($k in $parsed.Data.Keys) { $ready[$k] = $parsed.Data[$k] }
    Write-Fin 'READY_BLOCK=OK'
    Write-Fin ("JOB_ID={0}" -f $ready['job_id'])

    $readyFp = Get-ReadyFingerprint -Ready $ready
    $statePath = Get-FinalizerStatePath -Repo $repo
    $state = Read-FinalizerState -Path $statePath

    $id = Get-FinalizerRepoIdentity -RepoRoot $repo
    if (-not $id.Ok -or $id.Identity -ne $script:PipelineFinalizerExpectedRepo) {
        Emit-Result -Result 'BLOCKED_NEEDS_ALPHA' -Reason 'REPO_IDENTITY_MISMATCH' -Extra @{ OBSERVED = $id.Identity }
        exit 4
    }

    $branch = Get-FinalizerBranchName -RepoRoot $repo
    if ([string]::IsNullOrWhiteSpace($branch) -or $branch -eq 'HEAD') {
        Emit-Result -Result 'BLOCKED_NEEDS_ALPHA' -Reason 'DETACHED_OR_UNKNOWN_HEAD'
        exit 4
    }
    if ($branch -ne [string]$ready['expected_branch']) {
        Emit-Result -Result 'BLOCKED_NEEDS_ALPHA' -Reason 'BRANCH_MISMATCH' `
            -Extra @{ OBSERVED = $branch; EXPECTED = [string]$ready['expected_branch'] }
        exit 4
    }

    # Apply: fetch before relation checks.
    if ($Apply) {
        $fetch = Invoke-FinalizerGit -RepoRoot $repo -GitArgs @('fetch', 'origin', 'main')
        if ($fetch.ExitCode -ne 0) {
            Emit-Result -Result 'BLOCKED_NEEDS_ALPHA' -Reason 'FETCH_FAILED'
            exit 4
        }
        [void]$mutations.Add('fetch')
    }

    $head = Get-FinalizerHeadSha -RepoRoot $repo
    $originMain = Get-FinalizerRefSha -RepoRoot $repo -Ref 'refs/remotes/origin/main'
    if ([string]::IsNullOrWhiteSpace($originMain)) {
        $originMain = Get-FinalizerRefSha -RepoRoot $repo -Ref 'origin/main'
    }

    $finalizeJobId = [string]$ready['job_id']
    $boundSha = Resolve-FinalizerBoundJobContentSha256 -RepoRoot $repo -JobId $finalizeJobId
    $tree = Get-WorkingTreeClassification -RepoRoot $repo -AllowPaths @($ready['allow_paths']) `
        -JobId $finalizeJobId -BoundContentSha256 $boundSha
    if (@($tree.IntegrityKnownUntracked).Count -gt 0) {
        Write-Fin ("INTEGRITY_KNOWN_JOB_INBOX path={0} sha256={1}" -f `
                ([string]@($tree.IntegrityKnownUntracked)[0]), ([string]@($tree.IntegrityKnownSha256)[0]))
    }
    if (-not $tree.Ok) {
        $reason = $tree.Reason
        if ($reason -eq 'UNRELATED_MODIFIED') { $reason = 'UNRELATED_WORKTREE_CHANGE' }
        Emit-Result -Result 'BLOCKED_NEEDS_ALPHA' -Reason $reason -Extra @{
            UNRELATED_MODIFIED  = (($tree.UnrelatedChanged) -join ',')
            UNRELATED_UNTRACKED = (($tree.UnrelatedUntracked) -join ',')
            UNRELATED_STAGED    = (($tree.UnrelatedStaged) -join ',')
        }
        exit 4
    }

    $candidates = Build-CandidateList -Tree $tree -AllowPaths @($ready['allow_paths']) -ReportRel $reportRel
    # Fingerprint the authorized allow_paths contents (not only dirty paths) for idempotency.
    $candFp = Get-CandidateFingerprint -RepoRoot $repo -CandidatePaths @($ready['allow_paths'])

    # Idempotent already finalized (remote or local state).
    if ($Apply) {
        $same = Test-SameFinalizeAttempt -State $state -JobId ([string]$ready['job_id']) `
            -ReadyFp $readyFp -CandFp $candFp -CommitMsg ([string]$ready['commit_message'])
        $verifyOk = ($state['verify_ok'] -eq $true) -or ([string]$state['verify_ok'] -eq 'True')
        if ($same -and [string]$state['status'] -eq 'FINALIZED' -and $verifyOk) {
            # Retry notify only if needed.
            if (-not $SkipTelegram -and -not $state['notify_ok']) {
                $n = Send-FinalizerCompletionNotification -JobId ([string]$ready['job_id']) -Branch $branch `
                    -CommitSha ([string]$state['created_commit_sha']) -ForceFail:$InjectTelegramFail
                $state['notify_ok'] = [bool]$n.Ok
                $state['notify_error'] = $(if ($n.Ok) { '' } else { [string]$n.Reason })
                Save-FinalizerState -Path $statePath -State $state
                Write-Fin ("NOTIFY_RETRY ok={0} reason={1}" -f $n.Ok, $n.Reason)
            }
            Emit-Result -Result 'ALREADY_FINALIZED' -Reason '' -Extra @{
                COMMIT = [string]$state['created_commit_sha']
                JOB_ID = [string]$ready['job_id']
            } -Mutations @()
            exit 0
        }

        # Remote already has our recorded commit.
        if ($same -and -not [string]::IsNullOrWhiteSpace([string]$state['created_commit_sha'])) {
            if ($originMain.ToLowerInvariant() -eq ([string]$state['created_commit_sha']).ToLowerInvariant()) {
                $state['status'] = 'FINALIZED'
                $state['push_ok'] = $true
                $state['verify_ok'] = $true
                Save-FinalizerState -Path $statePath -State $state
                if (-not $SkipTelegram -and -not $state['notify_ok']) {
                    $n = Send-FinalizerCompletionNotification -JobId ([string]$ready['job_id']) -Branch $branch `
                        -CommitSha ([string]$state['created_commit_sha']) -ForceFail:$InjectTelegramFail
                    $state['notify_ok'] = [bool]$n.Ok
                    $state['notify_error'] = $(if ($n.Ok) { '' } else { [string]$n.Reason })
                    Save-FinalizerState -Path $statePath -State $state
                }
                Emit-Result -Result 'ALREADY_FINALIZED' -Reason 'REMOTE_ALREADY_HAS_COMMIT' -Extra @{
                    COMMIT = [string]$state['created_commit_sha']
                } -Mutations @()
                exit 0
            }
        }
    }

    if (-not [string]::IsNullOrWhiteSpace([string]$ready['expected_base_sha'])) {
        $exp = [string]$ready['expected_base_sha'].Trim().ToLowerInvariant()
        # For push-retry of same attempt, base binds to recorded pre-finalization base.
        $bindHead = $head
        if ($Apply -and (Test-SameFinalizeAttempt -State $state -JobId ([string]$ready['job_id']) `
                -ReadyFp $readyFp -CandFp $candFp -CommitMsg ([string]$ready['commit_message'])) `
            -and [string]$state['status'] -eq 'COMMITTED_LOCAL' `
            -and $head.ToLowerInvariant() -eq ([string]$state['created_commit_sha']).ToLowerInvariant()) {
            $bindHead = [string]$state['base_sha']
        }
        if ([string]::IsNullOrWhiteSpace($bindHead) -or $bindHead.ToLowerInvariant() -ne $exp) {
            # DISPATCH-026: accept tip when drift is installation-surface only
            # (scripts/** or PIPELINE_INSTALLATION.md), per-commit path lists.
            $drift = Test-FinalizerInstallOnlyBaseDrift -RepoRoot $repo `
                -ExpectedBaseSha $exp -TipSha $bindHead -CanonicalTipSha $originMain
            if ([bool]$drift.Ok -and [bool]$drift.Accepted) {
                Write-Fin ("FINALIZER_BASE_DRIFT_INSTALL_ONLY job={0} from={1} to={2} commits={3}" -f `
                        [string]$ready['job_id'], $exp, $bindHead.ToLowerInvariant(), [int]$drift.CommitCount)
            }
            else {
                # DISPATCH-029 Change 7: name the compared SHAs (diagnostics only).
                $extraMismatch = @{
                    LOCAL_HEAD           = $head
                    EXPECTED_BASE_SHA    = $exp
                    LOCAL_HEAD_SHA       = ([string]$bindHead).Trim().ToLowerInvariant()
                    CANONICAL_TIP_SHA    = ([string]$originMain).Trim().ToLowerInvariant()
                }
                if ($null -ne $drift.PSObject.Properties['expected_base_sha']) {
                    $extraMismatch['EXPECTED_BASE_SHA'] = [string]$drift.expected_base_sha
                }
                if ($null -ne $drift.PSObject.Properties['local_head_sha']) {
                    $extraMismatch['LOCAL_HEAD_SHA'] = [string]$drift.local_head_sha
                }
                if ($null -ne $drift.PSObject.Properties['canonical_tip_sha'] `
                        -and -not [string]::IsNullOrWhiteSpace([string]$drift.canonical_tip_sha)) {
                    $extraMismatch['CANONICAL_TIP_SHA'] = [string]$drift.canonical_tip_sha
                }
                Emit-Result -Result 'BLOCKED_NEEDS_ALPHA' -Reason 'BASE_SHA_MISMATCH' -Extra $extraMismatch
                exit 4
            }
        }
    }

    $rel = Get-RemoteBaseRelation -RepoRoot $repo -HeadSha $head -OriginMainSha $originMain
    if ($Apply) {
        if ($rel.Relation -eq 'REMOTE_AHEAD') {
            # DISPATCH-083: origin advanced while local HEAD was held. Judge the
            # commits between the READY base and origin/main (fetched above) with
            # the unchanged DISPATCH-082 classification. Benign drift fast-forwards
            # onto origin and finalizes. Any other path is BASE_SHA_DRIFT.
            $judgeBase = ([string]$head).Trim().ToLowerInvariant()
            if (-not [string]::IsNullOrWhiteSpace([string]$ready['expected_base_sha'])) {
                $judgeBase = [string]$ready['expected_base_sha'].Trim().ToLowerInvariant()
            }
            $originTip = ([string]$originMain).Trim().ToLowerInvariant()
            $originDrift = Test-FinalizerInstallOnlyBaseDrift -RepoRoot $repo `
                -ExpectedBaseSha $judgeBase -TipSha $originTip -CanonicalTipSha $originTip
            $benignOrigin = ([bool]$originDrift.Ok -and [bool]$originDrift.Accepted)
            $originAtBase = ($judgeBase -eq $originTip)
            if ($benignOrigin -or $originAtBase) {
                $ff = Invoke-FinalizerGit -RepoRoot $repo -GitArgs @('merge', '--ff-only', $originTip)
                $head = Get-FinalizerHeadSha -RepoRoot $repo
                if ($ff.ExitCode -ne 0 -or ([string]$head).Trim().ToLowerInvariant() -ne $originTip) {
                    Emit-Result -Result 'BLOCKED_NEEDS_ALPHA' -Reason 'FF_REFUSED' -Extra @{
                        EXPECTED_BASE_SHA = $judgeBase
                        CANONICAL_TIP_SHA = $originTip
                        LOCAL_HEAD_SHA    = ([string]$head).Trim().ToLowerInvariant()
                    } -Mutations @($mutations.ToArray())
                    exit 4
                }
                [void]$mutations.Add('ff_origin')
                if ($benignOrigin) {
                    Write-Fin ("FINALIZER_ORIGIN_DRIFT_BENIGN job={0} from={1} to={2} commits={3}" -f `
                            [string]$ready['job_id'], $judgeBase, $originTip, [int]$originDrift.CommitCount)
                }
            }
            else {
                $badNames = New-Object System.Collections.Generic.List[string]
                if ($null -ne $originDrift.PSObject.Properties['NonBenignPaths']) {
                    foreach ($badPath in @($originDrift.NonBenignPaths)) {
                        $badText = [string]$badPath
                        if (-not [string]::IsNullOrWhiteSpace($badText)) { [void]$badNames.Add($badText) }
                    }
                }
                Emit-Result -Result 'BLOCKED_NEEDS_ALPHA' -Reason 'BASE_SHA_DRIFT' -Extra @{
                    NONBENIGN_PATHS   = ($badNames -join ',')
                    EXPECTED_BASE_SHA = $judgeBase
                    CANONICAL_TIP_SHA = $originTip
                    LOCAL_HEAD_SHA    = ([string]$head).Trim().ToLowerInvariant()
                } -Mutations @($mutations.ToArray())
                exit 4
            }
        }
        if ($rel.Relation -eq 'DIVERGED' -or $rel.Relation -eq 'UNKNOWN') {
            Emit-Result -Result 'BLOCKED_NEEDS_ALPHA' -Reason $(if ($rel.Reason) { $rel.Reason } else { 'DIVERGED' })
            exit 4
        }
        if ($rel.Relation -eq 'LOCAL_AHEAD') {
            $same = Test-SameFinalizeAttempt -State $state -JobId ([string]$ready['job_id']) `
                -ReadyFp $readyFp -CandFp $candFp -CommitMsg ([string]$ready['commit_message'])
            $created = [string]$state['created_commit_sha']
            $parent = Get-CommitParentSha -RepoRoot $repo -CommitSha $head
            $okRetry = $same -and ($created.ToLowerInvariant() -eq $head.ToLowerInvariant()) `
                -and ($parent.ToLowerInvariant() -eq ([string]$state['base_sha']).ToLowerInvariant()) `
                -and ($originMain.ToLowerInvariant() -eq ([string]$state['base_sha']).ToLowerInvariant()) `
                -and (([string]$state['status'] -eq 'COMMITTED_LOCAL') -or ([string]$state['status'] -eq 'FINALIZED'))
            if (-not $okRetry) {
                Emit-Result -Result 'BLOCKED_NEEDS_ALPHA' -Reason 'LOCAL_AHEAD_UNRELATED'
                exit 4
            }
        }
    }

    $cleanup = Test-CleanupExpectations -RepoRoot $repo -CandidatePaths $candidates
    if (-not $cleanup.Ok) {
        Emit-Result -Result 'BLOCKED_NEEDS_ALPHA' -Reason $cleanup.Reason
        exit 4
    }

    $secret = Invoke-FinalizerSecretScan -RepoRoot $repo -CandidatePaths $candidates
    if (-not $secret.Ok) {
        $paths = @($secret.Hits | ForEach-Object { $_.Path }) -join ','
        $reasons = @($secret.Hits | ForEach-Object { $_.Reason }) -join ','
        Emit-Result -Result 'BLOCKED_NEEDS_ALPHA' -Reason 'SECRET_SCAN_FAILED' `
            -Extra @{ PATHS = $paths; DETAILS = $reasons; REDACTION = 'ON' }
        exit 4
    }

    Write-Fin 'SECRET_SCAN=PASS'
    Write-Fin ("BRANCH={0}" -f $branch)
    Write-Fin ("LOCAL_HEAD={0}" -f $head)
    Write-Fin ("ORIGIN_MAIN={0}" -f $originMain)
    Write-Fin ("COMMIT_MESSAGE={0}" -f [string]$ready['commit_message'])
    Write-Fin 'CANDIDATE_FILES_BEGIN'
    foreach ($c in @($candidates)) { Write-Fin ("CANDIDATE={0}" -f $c) }
    Write-Fin 'CANDIDATE_FILES_END'

    if ($DryRun) {
        Write-Fin 'PLANNED_OPS=stage->commit->push->verify'
        Write-Fin 'PLANNED_OPS_EXECUTED=NONE'
        Emit-Result -Result 'DRY_RUN_READY' -Mutations @()
        if ($Json) {
            $plan = Build-FinalizerDryRunPlan -Ready $ready -Tree $tree -Secret $secret `
                -HeadSha $head -OriginMainSha $originMain -Branch $branch -RepoIdentity $id.Identity
            $plan['candidate_files'] = @($candidates)
            Write-Fin 'PLAN_JSON_BEGIN'
            Write-Host ($plan | ConvertTo-Json -Depth 6)
            Write-Fin 'PLAN_JSON_END'
        }
        exit 0
    }

    # ----- Apply mutation path -----
    $baseShaForAttempt = $head
    $pushOnly = $false
    if ((Test-SameFinalizeAttempt -State $state -JobId ([string]$ready['job_id']) `
            -ReadyFp $readyFp -CandFp $candFp -CommitMsg ([string]$ready['commit_message'])) `
        -and [string]$state['status'] -eq 'COMMITTED_LOCAL' `
        -and $head.ToLowerInvariant() -eq ([string]$state['created_commit_sha']).ToLowerInvariant()) {
        $pushOnly = $true
        $baseShaForAttempt = [string]$state['base_sha']
        Write-Fin 'APPLY_PHASE=PUSH_RETRY'
    }
    else {
        Write-Fin 'APPLY_PHASE=STAGE_COMMIT_PUSH'
        if ($candidates.Length -eq 0 -and $rel.Relation -eq 'EQUAL') {
            Emit-Result -Result 'BLOCKED_NEEDS_ALPHA' -Reason 'NO_CANDIDATES'
            exit 4
        }

        # Block if unrelated already staged (classification should catch; re-check index).
        $preStaged = @(Get-StagedPaths -RepoRoot $repo)
        foreach ($s in $preStaged) {
            $allowHit = $false
            foreach ($a in @($ready['allow_paths'])) {
                if ((Normalize-AllowPathToken $a).ToLowerInvariant() -eq $s) { $allowHit = $true; break }
            }
            if (-not $allowHit) {
                Emit-Result -Result 'BLOCKED_NEEDS_ALPHA' -Reason 'UNRELATED_STAGED_FILE' -Extra @{ PATH = $s }
                exit 4
            }
        }

        foreach ($c in @($candidates)) {
            $stagePath = Resolve-CanonicalAllowPath -RelPath $c -AllowPaths @($ready['allow_paths'])
            # Use repo-relative forward slashes; preserve allow_paths casing for Windows git pathspecs.
            $add = Invoke-FinalizerGit -RepoRoot $repo -GitArgs @('add', '--', $stagePath)
            if ($add.ExitCode -ne 0) {
                Emit-Result -Result 'APPLY_FAILED_SAFE' -Reason 'STAGE_FAILED' -Extra @{ PATH = $stagePath } `
                    -Mutations @($mutations.ToArray())
                exit 6
            }
            $stagedNow = @(Get-StagedPaths -RepoRoot $repo)
            $want = $stagePath.ToLowerInvariant()
            if (-not ($stagedNow -contains $want)) {
                Emit-Result -Result 'APPLY_FAILED_SAFE' -Reason 'STAGE_NOT_REFLECTED' -Extra @{ PATH = $stagePath } `
                    -Mutations @($mutations.ToArray())
                exit 6
            }
        }
        [void]$mutations.Add('stage')

        $idx = Test-IndexMatchesAllowPaths -RepoRoot $repo -AllowPaths @($ready['allow_paths']) `
            -ExpectedCandidates $candidates
        if (-not $idx.Ok) {
            Emit-Result -Result 'BLOCKED_NEEDS_ALPHA' -Reason $idx.Reason -Extra @{ PATH = [string]$idx.Path } `
                -Mutations @($mutations.ToArray())
            exit 4
        }

        $msgFile = Join-Path $repo ('.pipeline-local\finalizer-commit-msg.txt')
        $utf8 = New-Object System.Text.UTF8Encoding $false
        [System.IO.File]::WriteAllText($msgFile, ([string]$ready['commit_message']).Trim() + "`n", $utf8)
        $commit = Invoke-FinalizerGit -RepoRoot $repo -GitArgs @(
            '-c', 'user.name=PipelineFinalizer',
            '-c', 'user.email=pipeline-finalizer@users.noreply.local',
            'commit', '--file', $msgFile
        )
        Remove-Item -LiteralPath $msgFile -Force -ErrorAction SilentlyContinue
        if ($commit.ExitCode -ne 0) {
            Emit-Result -Result 'APPLY_FAILED_SAFE' -Reason 'COMMIT_FAILED' -Mutations @($mutations.ToArray())
            exit 6
        }
        [void]$mutations.Add('commit')
        $created = Get-FinalizerHeadSha -RepoRoot $repo
        $state = [ordered]@{
            version               = 1
            job_id                = [string]$ready['job_id']
            report_rel            = (Normalize-AllowPathToken $reportRel).ToLowerInvariant()
            ready_fingerprint     = $readyFp
            candidate_fingerprint = $candFp
            base_sha              = $baseShaForAttempt
            commit_message        = [string]$ready['commit_message']
            created_commit_sha    = $created
            status                = 'COMMITTED_LOCAL'
            push_ok               = $false
            verify_ok             = $false
            notify_ok             = $false
            notify_error          = ''
            updated_at            = ''
        }
        Save-FinalizerState -Path $statePath -State $state
        Write-Fin ("CREATED_COMMIT={0}" -f $created)
        $head = $created
    }

    # Push (normal only)
    $push = Invoke-FinalizerGit -RepoRoot $repo -GitArgs @('push', 'origin', 'main')
    if ($push.ExitCode -ne 0) {
        $state['status'] = 'COMMITTED_LOCAL'
        $state['push_ok'] = $false
        Save-FinalizerState -Path $statePath -State $state
        Emit-Result -Result 'BLOCKED_NEEDS_ALPHA' -Reason 'PUSH_REJECTED_REMOTE_MOVED' `
            -Extra @{ COMMIT = [string]$state['created_commit_sha'] } -Mutations @($mutations.ToArray() + @('push_attempt'))
        exit 7
    }
    [void]$mutations.Add('push')

    $fetch2 = Invoke-FinalizerGit -RepoRoot $repo -GitArgs @('fetch', 'origin', 'main')
    if ($fetch2.ExitCode -ne 0) {
        Emit-Result -Result 'APPLY_FAILED_SAFE' -Reason 'POST_PUSH_FETCH_FAILED' `
            -Extra @{ COMMIT = [string]$state['created_commit_sha'] } -Mutations @($mutations.ToArray())
        exit 7
    }
    [void]$mutations.Add('fetch_verify')
    $originMain2 = Get-FinalizerRefSha -RepoRoot $repo -Ref 'refs/remotes/origin/main'
    if ([string]::IsNullOrWhiteSpace($originMain2)) {
        $originMain2 = Get-FinalizerRefSha -RepoRoot $repo -Ref 'origin/main'
    }
    $createdSha = [string]$state['created_commit_sha']
    if ($originMain2.ToLowerInvariant() -ne $createdSha.ToLowerInvariant()) {
        Emit-Result -Result 'APPLY_FAILED_SAFE' -Reason 'REMOTE_VERIFY_FAILED' `
            -Extra @{ COMMIT = $createdSha; ORIGIN_MAIN = $originMain2 } -Mutations @($mutations.ToArray())
        exit 7
    }
    [void]$mutations.Add('verify')

    $state['status'] = 'FINALIZED'
    $state['push_ok'] = $true
    $state['verify_ok'] = $true
    Save-FinalizerState -Path $statePath -State $state
    Write-Fin ("REMOTE_VERIFY=OK commit={0}" -f $createdSha)

    if (-not $SkipTelegram) {
        $n = Send-FinalizerCompletionNotification -JobId ([string]$ready['job_id']) -Branch $branch `
            -CommitSha $createdSha -ForceFail:$InjectTelegramFail
        $state['notify_ok'] = [bool]$n.Ok
        $state['notify_error'] = $(if ($n.Ok) { '' } else { [string]$n.Reason })
        Save-FinalizerState -Path $statePath -State $state
        Write-Fin ("NOTIFY ok={0} reason={1}" -f $n.Ok, $(if ($n.Ok) { '' } else { $n.Reason }))
    }
    else {
        Write-Fin 'NOTIFY=SKIPPED'
    }

    Emit-Result -Result 'FINALIZED' -Extra @{
        COMMIT = $createdSha
        JOB_ID = [string]$ready['job_id']
        BRANCH = $branch
    } -Mutations @($mutations.ToArray())
    exit 0
}
catch {
    $msg = $_.Exception.Message
    if ($msg -eq 'FINALIZER_LOCK_TIMEOUT') {
        Emit-Result -Result 'BLOCKED_NEEDS_ALPHA' -Reason 'LOCK_BUSY'
        exit 5
    }
    Emit-Result -Result 'APPLY_FAILED_SAFE' -Reason 'SCRIPT_ERROR' -Extra @{ DETAIL = $msg } `
        -Mutations @($mutations.ToArray())
    exit 1
}
finally {
    Exit-FinalizerLock $lock
    $lock = $null
}
