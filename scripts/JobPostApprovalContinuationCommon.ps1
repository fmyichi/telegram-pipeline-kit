<#
.SYNOPSIS
  Pipeline-owned post-approval → Ready Runner/Finalizer continuation.

.DESCRIPTION
  Observes AWAITING_APPROVAL Jobs with trusted Telegram APPROVED (hash-bound),
  re-validates Agent/Typed/scope/expected base, advances lifecycle to APPROVED,
  gates Ready Runner terminal→IDLE when needed, ensures a READY report, then
  invokes existing Invoke-ReadyFinalizerRunner exactly once (DryRun→Apply).
  DISPATCH-027: after READY + scope the Job parks at AWAITING_PUBLICATION_DECISION; the
  Runner starts only once a local publication decision binds that exact READY.
  Does not send Telegram COMPLETED (JobIntake observes Finalizer FINALIZED+verify_ok).
  Does not embed into Cursor adapter, Agent Bridge, Typed Bridge, Job Intake, or
  JobApprovalContinuation.
#>

Set-StrictMode -Version Latest

$script:JobPostApprovalContinuationDryRun = $false
# Effective expected repo comes from Get-PipelineRepoBinding (default documented in RepoBindingCommon).
if (-not (Get-Variable -Name PipelineRepoBindingDefaultRepo -Scope Script -ErrorAction SilentlyContinue)) {
    $rbDir = $PSScriptRoot
    if ([string]::IsNullOrWhiteSpace($rbDir) -and $MyInvocation.MyCommand.Path) {
        $rbDir = Split-Path -Parent $MyInvocation.MyCommand.Path
    }
    if (-not [string]::IsNullOrWhiteSpace($rbDir)) {
        . (Join-Path $rbDir 'RepoBindingCommon.ps1')
    }
}
if (-not (Get-Variable -Name PipelineRepoBindingDefaultRepo -Scope Script -ErrorAction SilentlyContinue)) {
    throw 'RepoBindingCommon must be available before JobPostApprovalContinuationCommon'
}
$script:JobPostApprovalContinuationExpectedRepo = [string]$script:PipelineRepoBindingDefaultRepo
$extWsCommon = Join-Path $PSScriptRoot 'ExternalWorkspaceCommon.ps1'
if (Test-Path -LiteralPath $extWsCommon) { . $extWsCommon }
# Injectable for LocalValidation (returns pscustomobject: Ok, Result, Reason, Commit, Output, DryOk, ApplyInvoked)
$script:JobPostApprovalContinuationRunnerInvoker = $null
# Publication-base tip: fetch origin/main unless skipped (validation fixtures set tip via override).
$script:JobPostApprovalSkipCanonicalFetch = $false
$script:JobPostApprovalCanonicalTipOverride = $null
# DISPATCH-027: local publication decision store (park / Publish / Runner auth).
$script:JobPostApprovalPublicationDecisionCommon = Join-Path $PSScriptRoot 'PublicationDecisionCommon.ps1'
if (Test-Path -LiteralPath $script:JobPostApprovalPublicationDecisionCommon) {
    . $script:JobPostApprovalPublicationDecisionCommon
}

function Resolve-JobPostApprovalContinuationExpectedRepo {
    param([Parameter(Mandatory = $true)][string]$RepoRoot)
    if (-not (Get-Command Get-PipelineRepoBinding -ErrorAction SilentlyContinue)) {
        return [pscustomobject]@{ Ok = $false; Repo = ''; Reason = 'BINDING_HELPER_MISSING' }
    }
    $bind = Get-PipelineRepoBinding -RepoRoot $RepoRoot
    if (-not $bind.Ok) {
        return [pscustomobject]@{ Ok = $false; Repo = ''; Reason = $bind.Reason }
    }
    $script:JobPostApprovalContinuationExpectedRepo = [string]$bind.Repo
    return [pscustomobject]@{ Ok = $true; Repo = [string]$bind.Repo; Reason = ''; Source = [string]$bind.Source }
}

function Get-JobPostApprovalContinuationProp($Obj, [string]$Name, $Default = $null) {
    if ($null -eq $Obj) { return $Default }
    if ($Obj -is [hashtable]) {
        if ($Obj.ContainsKey($Name)) { return $Obj[$Name] }
        return $Default
    }
    if ($null -ne $Obj.PSObject.Properties[$Name]) { return $Obj.$Name }
    return $Default
}

function Save-JobPostApprovalContinuationPatch {
    param([string]$RepoRoot, [string]$JobId, $Rec, [hashtable]$Patch)
    $h = [ordered]@{}
    if ($Rec -is [hashtable]) {
        foreach ($k in @($Rec.Keys)) { $h[$k] = $Rec[$k] }
    }
    elseif ($null -ne $Rec) {
        foreach ($p in $Rec.PSObject.Properties) { $h[$p.Name] = $p.Value }
    }
    foreach ($k in @($Patch.Keys)) { $h[$k] = $Patch[$k] }
    Save-JobIntakeJobRecord -RepoRoot $RepoRoot -JobId $JobId -Rec $h
    return $h
}

function Test-JobPostApprovalBool($v) {
    return ($v -eq $true) -or ([string]$v -eq 'True') -or ([string]$v -eq 'true')
}

function Test-JobPostApprovalRetryableWaitReason([string]$Reason) {
    # Not-yet-approved / approval row not present yet — park and re-evaluate later.
    # Do NOT persist as sticky post_approval_blocked.
    return $Reason -in @('APPROVAL_NOT_APPROVED', 'APPROVAL_MISSING')
}

function Test-JobPostApprovalDriftFamilyBlockReason([string]$Reason) {
    # Publication-base drift / tip unreadability: re-evaluate every cycle (Finding 1b option b).
    return $Reason -in @('BASE_SHA_DRIFT', 'CANONICAL_TIP_FETCH_FAILED', 'CANONICAL_TIP_UNREADABLE')
}

function Clear-JobPostApprovalDriftFamilyStickyBlock {
    <#
      Finding 1b option (b): if sticky block reason is solely the drift family, clear it
      so preconditions re-run on the already-recorded approval (no second Telegram approve).
      DISPATCH-082: once the finalization-wait bound has been reached, the Blocked
      state stays. Publish rebase is the exit.
    #>
    param([string]$RepoRoot, [string]$JobId, $Rec)
    $blocked = Test-JobPostApprovalBool (Get-JobIntakeRecProp $Rec 'post_approval_blocked')
    if (-not $blocked) { return $Rec }
    $br = [string](Get-JobIntakeRecProp $Rec 'post_approval_block_reason')
    if (-not (Test-JobPostApprovalDriftFamilyBlockReason -Reason $br)) { return $Rec }
    if (Test-JobPostApprovalBool (Get-JobIntakeRecProp $Rec 'finalization_wait_bounded')) { return $Rec }
    [void](Save-JobPostApprovalContinuationPatch -RepoRoot $RepoRoot -JobId $JobId -Rec $Rec -Patch @{
            post_approval_blocked      = $false
            post_approval_block_reason = ''
        })
    return (Read-JobIntakeJobRecord -RepoRoot $RepoRoot -JobId $JobId)
}

# DISPATCH-082. Owner approved 5 consecutive waiting cycles, the same count as
# the resident loop's only consecutive-cycle ceiling ($cycleErrorLimit).
$script:FinalizationWaitCycleBound = 5

function Get-JobPostApprovalFinalizationWaitCount($Rec) {
    $raw = Get-JobIntakeRecProp $Rec 'finalization_wait_count'
    if ($null -eq $raw -or [string]::IsNullOrWhiteSpace([string]$raw)) { return 0 }
    $n = 0
    if (-not [int]::TryParse([string]$raw, [ref]$n)) { return 0 }
    if ($n -lt 0) { return 0 }
    return $n
}

function Get-JobPostApprovalFinalizationWaitPaths {
    param([string[]]$Paths = @())
    $sorted = New-Object System.Collections.Generic.List[string]
    $seen = @{}
    foreach ($p in @($Paths)) {
        $n = ([string]$p -replace '\\', '/').Trim()
        if ([string]::IsNullOrWhiteSpace($n)) { continue }
        $k = $n.ToLowerInvariant()
        if ($seen.ContainsKey($k)) { continue }
        $seen[$k] = $true
        [void]$sorted.Add($n)
    }
    return @($sorted.ToArray() | Sort-Object)
}

function Get-JobPostApprovalFinalizationWaitFingerprint {
    param(
        [Parameter(Mandatory = $true)][string]$JobId,
        [Parameter(Mandatory = $true)][string]$Reason,
        [string[]]$Paths = @()
    )
    $names = @(Get-JobPostApprovalFinalizationWaitPaths -Paths $Paths)
    $payload = ($JobId + '|' + $Reason + '|' + ($names -join ';'))
    if (Get-Command Get-FinalizerSha256HexFromText -ErrorAction SilentlyContinue) {
        return (Get-FinalizerSha256HexFromText $payload)
    }
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        $bytes = (New-Object System.Text.UTF8Encoding $false).GetBytes($payload)
        $hash = $sha.ComputeHash($bytes)
        $sb = New-Object System.Text.StringBuilder
        foreach ($b in $hash) { [void]$sb.AppendFormat('{0:x2}', $b) }
        return $sb.ToString()
    }
    finally { $sha.Dispose() }
}

function Get-JobPostApprovalFinalizationWaitNotifyPath {
    param([string]$RepoRoot, [string]$JobId)
    $safe = ($JobId -replace '[^A-Za-z0-9._-]', '_')
    $dir = Join-Path $RepoRoot '.pipeline-local\github-resident-dispatch'
    if (Get-Command Get-GitHubResidentDispatchDir -ErrorAction SilentlyContinue) {
        $dir = Get-GitHubResidentDispatchDir -RepoRoot $RepoRoot
    }
    elseif (-not (Test-Path -LiteralPath $dir)) {
        New-Item -ItemType Directory -Force -Path $dir | Out-Null
    }
    return (Join-Path $dir ('finalization-wait-notify-' + $safe + '.json'))
}

function Send-JobPostApprovalFinalizationWaitNotice {
    <#
      DISPATCH-082: one Blocked notice per wait episode. Fingerprint is
      job id + reason + sorted path names, stored on disk so a restart
      does not send the same episode again. A changed path set is a new episode.
    #>
    param(
        [string]$RepoRoot,
        [string]$JobId,
        [string]$Reason,
        [string[]]$Paths = @()
    )
    $names = @(Get-JobPostApprovalFinalizationWaitPaths -Paths $Paths)
    $fp = Get-JobPostApprovalFinalizationWaitFingerprint -JobId $JobId -Reason $Reason -Paths $names
    $notifyPath = Get-JobPostApprovalFinalizationWaitNotifyPath -RepoRoot $RepoRoot -JobId $JobId
    $prevFp = ''
    if (Test-Path -LiteralPath $notifyPath) {
        try {
            $prev = Get-Content -LiteralPath $notifyPath -Raw -Encoding UTF8 | ConvertFrom-Json
            if ($null -ne $prev.PSObject.Properties['fingerprint']) { $prevFp = [string]$prev.fingerprint }
        }
        catch { $prevFp = '' }
    }
    if ($prevFp -eq $fp) {
        return [pscustomobject]@{ Ok = $true; Reason = 'NOTIFY_SKIPPED_SAME_FINGERPRINT'; Fingerprint = $fp; Sent = $false }
    }
    $detail = $Reason
    if ($Reason -eq 'BASE_SHA_DRIFT' -and @($names).Count -gt 0) {
        $detail = ('BASE_SHA_DRIFT ' + ($names -join ', '))
    }
    $captureDir = Split-Path -Parent $notifyPath
    if (-not (Test-Path -LiteralPath $captureDir)) {
        New-Item -ItemType Directory -Force -Path $captureDir | Out-Null
    }
    $capture = Join-Path $captureDir ('BLOCKED-' + $JobId + '.json')
    $sent = $false
    $sendReason = 'SKIPPED_NO_SENDER'
    if (Get-Command Invoke-JobIntakeLifecycleNotify -ErrorAction SilentlyContinue) {
        $prevCap = $script:JobIntakeNotifyCaptureDir
        $prevDry = $script:JobIntakeNotifyDryRun
        try {
            $script:JobIntakeNotifyCaptureDir = $captureDir
            if ($script:GitHubResidentDispatchLifecycleNotifyDryRun -eq $true) { $script:JobIntakeNotifyDryRun = $true }
            if ([string]$env:RESIDENT_DISPATCH_LIFECYCLE_NOTIFY_DRY_RUN -eq '1') { $script:JobIntakeNotifyDryRun = $true }
            $note = Invoke-JobIntakeLifecycleNotify -RepoRoot $RepoRoot -JobId $JobId -Kind 'BLOCKED' `
                -Stage 'finalization' -Detail $detail
            if ([bool]$note.Ok) {
                $sent = $true
                $sendReason = $(if ($script:JobIntakeNotifyDryRun) { 'DRY_RUN_CAPTURED' } else { 'SENT' })
            }
            else {
                $sendReason = [string]$note.Reason
            }
        }
        finally {
            $script:JobIntakeNotifyCaptureDir = $prevCap
            $script:JobIntakeNotifyDryRun = $prevDry
        }
    }
    $utf8 = New-Object System.Text.UTF8Encoding $false
    $rec = [ordered]@{
        fingerprint = $fp
        job_id      = $JobId
        reason      = $Reason
        paths       = @($names)
        notified_at = (Get-Date).ToUniversalTime().ToString('o')
        send_reason = $sendReason
        capture     = $capture
    }
    [System.IO.File]::WriteAllText($notifyPath, (($rec | ConvertTo-Json -Depth 5) + "`n"), $utf8)
    $fp8 = $fp.Substring(0, [Math]::Min(8, $fp.Length))
    $line = ('FINALIZATION_WAIT_NOTIFY job={0} reason={1} send={2} fp={3}' -f $JobId, $Reason, $sendReason, $fp8)
    Write-Host $line
    if (Get-Command Write-GitHubResidentDispatchLog -ErrorAction SilentlyContinue) {
        Write-GitHubResidentDispatchLog -RepoRoot $RepoRoot -Message $line
    }
    return [pscustomobject]@{
        Ok = $true; Reason = $sendReason; Fingerprint = $fp; Sent = $sent; CapturePath = $capture
    }
}

function Complete-JobPostApprovalFinalizationWait {
    <#
      DISPATCH-082: a finalization wait counts consecutive cycles. The same
      reason and path set increment; a changed path set starts a new episode.
      At the bound the job becomes Blocked and one notice is sent.
    #>
    param(
        [string]$RepoRoot,
        [string]$JobId,
        $Rec,
        [string]$Reason,
        [string[]]$Paths = @()
    )
    $names = @(Get-JobPostApprovalFinalizationWaitPaths -Paths $Paths)
    $fp = Get-JobPostApprovalFinalizationWaitFingerprint -JobId $JobId -Reason $Reason -Paths $names
    $prevFp = [string](Get-JobIntakeRecProp $Rec 'finalization_wait_fingerprint')
    $count = 1
    if ($prevFp -eq $fp) {
        $count = (Get-JobPostApprovalFinalizationWaitCount $Rec) + 1
    }
    $bound = [int]$script:FinalizationWaitCycleBound
    if ($bound -lt 1) { $bound = 5 }
    if ($count -ge $bound) {
        [void](Save-JobPostApprovalContinuationPatch -RepoRoot $RepoRoot -JobId $JobId -Rec $Rec -Patch @{
                post_approval_blocked           = $true
                post_approval_block_reason      = $Reason
                finalization_wait_count         = $count
                finalization_wait_fingerprint   = $fp
                finalization_wait_bounded       = $true
            })
        [void](Send-JobPostApprovalFinalizationWaitNotice -RepoRoot $RepoRoot -JobId $JobId -Reason $Reason -Paths $names)
        return [pscustomobject]@{
            Status = 'BLOCKED'; Reason = $Reason; JobId = $JobId
            Claimed = $true; ActionTaken = $true; RunnerStarted = $false
        }
    }
    [void](Save-JobPostApprovalContinuationPatch -RepoRoot $RepoRoot -JobId $JobId -Rec $Rec -Patch @{
            finalization_wait_count       = $count
            finalization_wait_fingerprint = $fp
            finalization_wait_bounded     = $false
        })
    return [pscustomobject]@{
        Status = 'WAITING'; Reason = $Reason; JobId = $JobId
        Claimed = $false; ActionTaken = $false; RunnerStarted = $false
    }
}

function Get-JobPostApprovalDeliverableFingerprint {
    param([string]$RepoRoot, [string[]]$Paths, [string]$ReadyRel)
    if (-not (Get-Command Get-FinalizerDeliverableFingerprint -ErrorAction SilentlyContinue)) { return '' }
    return [string](Get-FinalizerDeliverableFingerprint -RepoRoot $RepoRoot -Paths $Paths -ExcludeRel $ReadyRel)
}

function Clear-JobPostApprovalStaleRunnerStickyBlock {
    <#
      DISPATCH-006 Finding 1: STALE_RUNNER_STATE_OTHER_JOB_NON_TERMINAL re-evaluates the
      runner gate each cycle. Clear sticky only when the gate now returns Ok; otherwise
      leave the intake record byte-identical (do not rewrite the same reason).
    #>
    param([string]$RepoRoot, [string]$JobId, $Rec)
    $blocked = Test-JobPostApprovalBool (Get-JobIntakeRecProp $Rec 'post_approval_blocked')
    if (-not $blocked) { return $Rec }
    $br = [string](Get-JobIntakeRecProp $Rec 'post_approval_block_reason')
    if ($br -ne 'STALE_RUNNER_STATE_OTHER_JOB_NON_TERMINAL') { return $Rec }
    $gate = Test-JobPostApprovalRunnerGate -RepoRoot $RepoRoot -JobId $JobId
    if (-not [bool]$gate.Ok) { return $Rec }
    [void](Save-JobPostApprovalContinuationPatch -RepoRoot $RepoRoot -JobId $JobId -Rec $Rec -Patch @{
            post_approval_blocked      = $false
            post_approval_block_reason = ''
        })
    return (Read-JobIntakeJobRecord -RepoRoot $RepoRoot -JobId $JobId)
}

function Test-JobPostApprovalDryRunFamilyBlockReason([string]$Reason) {
    # PAC prefixes runner/finalizer dry-run failures as DRY_RUN_<reason>.
    if ([string]::IsNullOrWhiteSpace($Reason)) { return $false }
    return $Reason.StartsWith('DRY_RUN_', [System.StringComparison]::Ordinal)
}

function Test-JobPostApprovalDryRunReevalEligible {
    <#
      DISPATCH-024: FINALIZING + sticky DRY_RUN_* block + consumed approve gate with
      matching job_sha256. All conditions required; otherwise no re-evaluation.
    #>
    param([string]$RepoRoot, [string]$JobId, $Rec)
    $life = [string](Get-JobIntakeRecProp $Rec 'lifecycle')
    if ($life -ne 'FINALIZING') {
        return [pscustomobject]@{ Ok = $false; Reason = 'LIFECYCLE_NOT_FINALIZING' }
    }
    $blocked = Test-JobPostApprovalBool (Get-JobIntakeRecProp $Rec 'post_approval_blocked')
    if (-not $blocked) {
        return [pscustomobject]@{ Ok = $false; Reason = 'NOT_BLOCKED' }
    }
    $br = [string](Get-JobIntakeRecProp $Rec 'post_approval_block_reason')
    if (-not (Test-JobPostApprovalDryRunFamilyBlockReason -Reason $br)) {
        return [pscustomobject]@{ Ok = $false; Reason = 'NOT_DRY_RUN_FAMILY' }
    }
    $boundSha = [string](Get-JobIntakeRecProp $Rec 'content_sha256')
    if ([string]::IsNullOrWhiteSpace($boundSha)) {
        $boundSha = [string](Get-JobPostApprovalContinuationProp $Rec 'bound_content_sha256' '')
    }
    $apprPath = Get-ApprovalStatePath -Repo $RepoRoot
    $appr = Read-ApprovalState -Path $apprPath
    if ($null -eq $appr -or $null -eq $appr.jobs -or -not $appr.jobs.ContainsKey($JobId)) {
        return [pscustomobject]@{ Ok = $false; Reason = 'APPROVAL_MISSING' }
    }
    $grec = $appr.jobs[$JobId]
    $used = Test-JobPostApprovalBool (Get-JobProperty $grec 'used')
    $decision = [string](Get-JobProperty $grec 'decision')
    $gateSha = [string](Get-JobProperty $grec 'job_sha256')
    if (-not $used) {
        return [pscustomobject]@{ Ok = $false; Reason = 'GATE_UNCONSUMED' }
    }
    if ($decision -ne 'approve') {
        return [pscustomobject]@{ Ok = $false; Reason = 'GATE_NOT_APPROVE' }
    }
    if ([string]::IsNullOrWhiteSpace($boundSha) -or
        $gateSha.ToLowerInvariant() -ne $boundSha.ToLowerInvariant()) {
        return [pscustomobject]@{ Ok = $false; Reason = 'GATE_HASH_MISMATCH' }
    }
    return [pscustomobject]@{ Ok = $true; Reason = '' }
}

function Invoke-JobPostApprovalDryRunFamilyReevaluate {
    <#
      DISPATCH-024: at DISPATCH-005 cadence (same Cycle entries as drift-family clear),
      re-run the post-approval dry run for an eligible FINALIZING DRY_RUN_* sticky block.
      Pass → clear block, set dry_run_ok, continue ReadyRunner (DryRun→Apply) in this pass.
      Fail → keep blocked with the fresh DRY_RUN_* reason.
    #>
    param([string]$RepoRoot, [string]$JobId, $Rec)
    $elig = Test-JobPostApprovalDryRunReevalEligible -RepoRoot $RepoRoot -JobId $JobId -Rec $Rec
    if (-not [bool]$elig.Ok) { return $Rec }

    $reportRel = [string](Get-JobIntakeRecProp $Rec 'post_approval_report_rel')
    $reportPath = ''
    if (-not [string]::IsNullOrWhiteSpace($reportRel)) {
        $reportPath = Join-Path $RepoRoot ($reportRel -replace '/', '\')
    }
    if ([string]::IsNullOrWhiteSpace($reportPath) -or -not (Test-Path -LiteralPath $reportPath)) {
        $allow = @(Get-JobIntakeRecProp $Rec 'approval_finalize_allow_paths')
        if (@($allow).Count -eq 0) { $allow = @(Get-JobIntakeRecProp $Rec 'allow_paths') }
        $base = [string](Get-JobIntakeRecProp $Rec 'approval_expected_base_sha')
        $ready = Ensure-JobPostApprovalReadyReport -RepoRoot $RepoRoot -JobId $JobId `
            -AllowPaths $allow -ExpectedBaseSha $base
        if (-not [bool]$ready.Ok) {
            Write-Host ("POST_APPROVAL_DRY_RUN_REEVALUATED job={0} ok=false reason={1}" -f `
                    $JobId, ('DRY_RUN_' + [string]$ready.Reason))
            [void](Save-JobPostApprovalContinuationPatch -RepoRoot $RepoRoot -JobId $JobId -Rec $Rec -Patch @{
                    post_approval_blocked      = $true
                    post_approval_block_reason = ('DRY_RUN_' + [string]$ready.Reason)
                    post_approval_dry_run_ok   = $false
                })
            return (Read-JobIntakeJobRecord -RepoRoot $RepoRoot -JobId $JobId)
        }
        $reportPath = [string]$ready.ReportPath
        $reportRel = [string]$ready.ReportRel
    }

    $run = Invoke-JobPostApprovalReadyRunner -RepoRoot $RepoRoot -JobId $JobId -ReportPath $reportPath
    if (-not [bool]$run.DryOk) {
        $fresh = ('DRY_RUN_' + [string]$run.Reason)
        Write-Host ("POST_APPROVAL_DRY_RUN_REEVALUATED job={0} ok=false reason={1}" -f $JobId, $fresh)
        [void](Save-JobPostApprovalContinuationPatch -RepoRoot $RepoRoot -JobId $JobId -Rec $Rec -Patch @{
                post_approval_blocked      = $true
                post_approval_block_reason = $fresh
                post_approval_dry_run_ok   = $false
                post_approval_runner_started = $true
                post_approval_report_rel   = $(if ($reportRel) { $reportRel } else { [string](Get-JobIntakeRecProp $Rec 'post_approval_report_rel') })
            })
        return (Read-JobIntakeJobRecord -RepoRoot $RepoRoot -JobId $JobId)
    }

    Write-Host ("POST_APPROVAL_DRY_RUN_REEVALUATED job={0} ok=true reason=" -f $JobId)
    if (-not [bool]$run.Ok) {
        [void](Save-JobPostApprovalContinuationPatch -RepoRoot $RepoRoot -JobId $JobId -Rec $Rec -Patch @{
                post_approval_blocked        = $true
                post_approval_block_reason   = ('APPLY_' + [string]$run.Reason)
                post_approval_dry_run_ok     = $true
                post_approval_runner_started = $true
                post_approval_report_rel     = $(if ($reportRel) { $reportRel } else { [string](Get-JobIntakeRecProp $Rec 'post_approval_report_rel') })
            })
        return (Read-JobIntakeJobRecord -RepoRoot $RepoRoot -JobId $JobId)
    }

    [void](Save-JobPostApprovalContinuationPatch -RepoRoot $RepoRoot -JobId $JobId -Rec $Rec -Patch @{
            post_approval_blocked        = $false
            post_approval_block_reason   = ''
            post_approval_dry_run_ok     = $true
            post_approval_runner_started = $true
            post_approval_runner_done    = $true
            post_approval_commit         = [string]$run.Commit
            post_approval_report_rel     = $(if ($reportRel) { $reportRel } else { [string](Get-JobIntakeRecProp $Rec 'post_approval_report_rel') })
            lifecycle                    = 'VERIFIED'
            post_approval_observe        = [string]$run.Result
        })
    return (Read-JobIntakeJobRecord -RepoRoot $RepoRoot -JobId $JobId)
}

function Get-JobPostApprovalCanonicalPublicationTipSha {
    <#
      Fresh tip of the canonical publication base (origin/main), not local HEAD.
      Source of truth: refs/remotes/origin/main after fetch (unless SkipCanonicalFetch / TipOverride).
    #>
    param([Parameter(Mandatory = $true)][string]$RepoRoot)
    if (-not [string]::IsNullOrWhiteSpace([string]$script:JobPostApprovalCanonicalTipOverride)) {
        return [pscustomobject]@{
            Ok = $true; Sha = ([string]$script:JobPostApprovalCanonicalTipOverride).Trim().ToLowerInvariant(); Reason = ''
        }
    }
    if (-not [bool]$script:JobPostApprovalSkipCanonicalFetch) {
        $fetch = Invoke-FinalizerGit -RepoRoot $RepoRoot -GitArgs @('fetch', 'origin', 'main')
        if ($fetch.ExitCode -ne 0) {
            return [pscustomobject]@{ Ok = $false; Sha = ''; Reason = 'CANONICAL_TIP_FETCH_FAILED' }
        }
    }
    $sha = ''
    try { $sha = [string](Get-FinalizerRefSha -RepoRoot $RepoRoot -Ref 'refs/remotes/origin/main') } catch { $sha = '' }
    if ([string]::IsNullOrWhiteSpace($sha)) {
        try { $sha = [string](Get-FinalizerRefSha -RepoRoot $RepoRoot -Ref 'origin/main') } catch { $sha = '' }
    }
    if ([string]::IsNullOrWhiteSpace($sha)) {
        return [pscustomobject]@{ Ok = $false; Sha = ''; Reason = 'CANONICAL_TIP_UNREADABLE' }
    }
    return [pscustomobject]@{ Ok = $true; Sha = $sha.Trim().ToLowerInvariant(); Reason = '' }
}

function Get-JobPostApprovalAllowPaths($Rec) {
    $allow = New-Object System.Collections.Generic.List[string]
    $raw = Get-JobPostApprovalContinuationProp $Rec 'approval_finalize_allow_paths' $null
    if ($null -eq $raw) { $raw = Get-JobPostApprovalContinuationProp $Rec 'allow_paths' $null }
    foreach ($p in @(Get-JobLifecycleContinuationChangedPaths $raw)) {
        if (-not [string]::IsNullOrWhiteSpace([string]$p)) { [void]$allow.Add([string]$p) }
    }
    return @($allow.ToArray())
}

function Get-JobPostApprovalNormalizedRel([string]$Rel) {
    if ($null -eq $Rel) { return '' }
    $t = ([string]$Rel) -replace '\\', '/'
    return $t.Trim().TrimStart('/')
}

function Test-JobPostApprovalRelLooksLikeFile([string]$Rel) {
    $n = Get-JobPostApprovalNormalizedRel $Rel
    if ([string]::IsNullOrWhiteSpace($n)) { return $false }
    $leaf = $n
    $idx = $n.LastIndexOf('/')
    if ($idx -ge 0 -and $idx -lt ($n.Length - 1)) { $leaf = $n.Substring($idx + 1) }
    if ([string]::IsNullOrWhiteSpace($leaf) -or $leaf -eq '.' -or $leaf -eq '..') { return $false }
    return [bool]($leaf -match '\.[A-Za-z0-9_-]+$')
}

function Test-JobPostApprovalNoPathEscape {
    <#
      Fail-closed: reject traversal/absolute; if path exists, reject symlink/junction
      targets that resolve outside RepoRoot.
    #>
    param(
        [string]$RepoRoot,
        [string]$Rel
    )
    $n = Get-JobPostApprovalNormalizedRel $Rel
    if ([string]::IsNullOrWhiteSpace($n)) { return $false }
    if ($n -match '\.\.|^[a-zA-Z]:' -or $n.StartsWith('/') -or $n.Contains('\\')) { return $false }
    if ([string]::IsNullOrWhiteSpace($RepoRoot)) { return $true }
    $full = Join-Path $RepoRoot ($n -replace '/', '\')
    if (-not (Test-Path -LiteralPath $full)) { return $true }
    try {
        $item = Get-Item -LiteralPath $full -Force
        $target = [string]$item.FullName
        if (-not [string]::IsNullOrWhiteSpace([string]$item.LinkType)) {
            # Symlink / junction — resolve to target when present.
            if ($item.PSObject.Properties['Target'] -and $null -ne $item.Target) {
                $t0 = @($item.Target)[0]
                if (-not [string]::IsNullOrWhiteSpace([string]$t0)) {
                    if ([System.IO.Path]::IsPathRooted([string]$t0)) {
                        $target = [string]$t0
                    }
                    else {
                        $target = Join-Path (Split-Path -Parent $item.FullName) ([string]$t0)
                    }
                }
            }
        }
        $repoNorm = Get-FinalizerNormalizedPath $RepoRoot
        $tgtNorm = Get-FinalizerNormalizedPath $target
        if ([string]::IsNullOrWhiteSpace($repoNorm) -or [string]::IsNullOrWhiteSpace($tgtNorm)) { return $false }
        if ($tgtNorm.Equals($repoNorm, [System.StringComparison]::OrdinalIgnoreCase)) { return $true }
        $prefix = $repoNorm.TrimEnd('\') + '\'
        if (-not $tgtNorm.StartsWith($prefix, [System.StringComparison]::OrdinalIgnoreCase)) { return $false }
        return $true
    }
    catch {
        return $false
    }
}

function Get-JobPostApprovalVerifiedExactFilePaths {
    <#
      RELIABILITY-005 shape: Job allow_paths are directory roots (scripts/tests/docs) while
      Agent changed_paths include an exact file under them (scripts/pipeline-cursor-nonui-marker.md).
      Get-WorkingTreeClassification matches allow entries exactly — so directory roots alone do
      not cover descendant files. Return only Job-verified exact file paths (never blanket **).
    #>
    param(
        [string]$RepoRoot = '',
        [string[]]$JobAllowPaths = @(),
        [string[]]$ChangedPaths = @(),
        [string[]]$BookedChangedPaths = @()
    )
    $allow = @()
    foreach ($a in @($JobAllowPaths)) {
        $n = Get-JobPostApprovalNormalizedRel $a
        if (-not [string]::IsNullOrWhiteSpace($n)) { $allow += $n }
    }
    $bookedSet = @{}
    foreach ($b in @($BookedChangedPaths)) {
        $bn = Get-JobPostApprovalNormalizedRel $b
        if (-not [string]::IsNullOrWhiteSpace($bn)) { $bookedSet[$bn.ToLowerInvariant()] = $true }
    }
    $haveBooked = ($bookedSet.Count -gt 0)

    $out = New-Object System.Collections.Generic.List[string]
    $seen = @{}
    foreach ($raw in @($ChangedPaths)) {
        $rel = Get-JobPostApprovalNormalizedRel $raw
        if ([string]::IsNullOrWhiteSpace($rel)) { continue }
        if ($haveBooked -and -not $bookedSet.ContainsKey($rel.ToLowerInvariant())) { continue }
        # Directory roots listed in changed_paths are not exact file allows.
        if (-not (Test-JobPostApprovalRelLooksLikeFile -Rel $rel)) {
            if (-not [string]::IsNullOrWhiteSpace($RepoRoot)) {
                $full = Join-Path $RepoRoot ($rel -replace '/', '\')
                if (Test-Path -LiteralPath $full) {
                    $it = Get-Item -LiteralPath $full -Force
                    if ($it -is [System.IO.DirectoryInfo]) { continue }
                    if ($it -isnot [System.IO.FileInfo]) { continue }
                }
                else { continue }
            }
            else { continue }
        }
        if (-not (Test-JobLifecycleContinuationPathInAllow -Rel $rel -AllowPaths $allow)) { continue }
        if (-not (Test-JobPostApprovalNoPathEscape -RepoRoot $RepoRoot -Rel $rel)) { continue }
        if (-not [string]::IsNullOrWhiteSpace($RepoRoot)) {
            $full2 = Join-Path $RepoRoot ($rel -replace '/', '\')
            if (Test-Path -LiteralPath $full2) {
                $it2 = Get-Item -LiteralPath $full2 -Force
                if ($it2 -is [System.IO.DirectoryInfo]) { continue }
            }
        }
        $key = $rel.ToLowerInvariant()
        if ($seen.ContainsKey($key)) { continue }
        $seen[$key] = $true
        [void]$out.Add($rel)
    }
    return @($out.ToArray())
}

function Merge-JobPostApprovalAllowWithVerifiedFiles {
    param(
        [string[]]$JobAllowPaths = @(),
        [string[]]$VerifiedExactFiles = @()
    )
    $list = New-Object System.Collections.Generic.List[string]
    $seen = @{}
    foreach ($p in @($JobAllowPaths + $VerifiedExactFiles)) {
        $n = Get-JobPostApprovalNormalizedRel $p
        if ([string]::IsNullOrWhiteSpace($n)) { continue }
        $k = $n.ToLowerInvariant()
        if ($seen.ContainsKey($k)) { continue }
        $seen[$k] = $true
        [void]$list.Add($n)
    }
    return @($list.ToArray())
}

function Test-JobPostApprovalTrustedApproved {
    param([string]$RepoRoot, [string]$JobId, [string]$LiveSha)
    $apprPath = Get-ApprovalStatePath -Repo $RepoRoot
    $appr = Read-ApprovalState -Path $apprPath
    if ($null -eq $appr -or $null -eq $appr.jobs -or -not $appr.jobs.ContainsKey($JobId)) {
        return [pscustomobject]@{ Ok = $false; Reason = 'APPROVAL_MISSING'; Status = ''; Decision = ''; BoundSha = ''; Used = $false }
    }
    # Refuse if ApprovalState binds a different job_id key (caller always uses same key).
    $rec = $appr.jobs[$JobId]
    $status = [string](Get-JobProperty $rec 'status')
    $decision = [string](Get-JobProperty $rec 'decision')
    $bound = [string](Get-JobProperty $rec 'job_sha256')
    $usedRaw = Get-JobProperty $rec 'used'
    $used = Test-JobPostApprovalBool $usedRaw

    if ($status -eq 'REJECTED') {
        return [pscustomobject]@{ Ok = $false; Reason = 'APPROVAL_REJECTED'; Status = $status; Decision = $decision; BoundSha = $bound; Used = $used }
    }
    if ($status -ne 'APPROVED') {
        return [pscustomobject]@{ Ok = $false; Reason = 'APPROVAL_NOT_APPROVED'; Status = $status; Decision = $decision; BoundSha = $bound; Used = $used }
    }
    if ($decision -ne 'approve') {
        return [pscustomobject]@{ Ok = $false; Reason = 'APPROVAL_DECISION_NOT_APPROVE'; Status = $status; Decision = $decision; BoundSha = $bound; Used = $used }
    }
    if ([string]::IsNullOrWhiteSpace($bound) -or $bound -notmatch '^[a-fA-F0-9]{64}$') {
        return [pscustomobject]@{ Ok = $false; Reason = 'APPROVAL_HASH_MISSING'; Status = $status; Decision = $decision; BoundSha = $bound; Used = $used }
    }
    if ([string]::IsNullOrWhiteSpace($LiveSha) -or $LiveSha.ToLowerInvariant() -ne $bound.ToLowerInvariant()) {
        return [pscustomobject]@{ Ok = $false; Reason = 'JOB_HASH_MISMATCH'; Status = $status; Decision = $decision; BoundSha = $bound; Used = $used }
    }
    # used=true alone is NOT finalize authorization — only proves approval was consumed.
    return [pscustomobject]@{
        Ok = $true; Reason = ''; Status = $status; Decision = $decision; BoundSha = $bound.ToLowerInvariant(); Used = $used
    }
}

function Test-JobPostApprovalPreconditions {
    param([string]$RepoRoot, [string]$JobId, $Rec)

    $life = Get-JobIntakeRecProp $Rec 'lifecycle'
    if ($life -notin @('AWAITING_APPROVAL', 'APPROVED', 'FINALIZING', 'AWAITING_PUBLICATION_DECISION')) {
        return [pscustomobject]@{ Ok = $false; Reason = 'LIFECYCLE_NOT_ELIGIBLE'; Lifecycle = $life }
    }

    $live = Get-LiveJobInboxSha256 -RepoRoot $RepoRoot -JobId $JobId
    if (-not $live.Ok) {
        return [pscustomobject]@{ Ok = $false; Reason = $live.Reason }
    }
    $booked = Get-JobIntakeRecProp $Rec 'content_sha256'
    if ([string]::IsNullOrWhiteSpace($booked) -or
        $booked.ToLowerInvariant() -ne $live.Sha256.ToLowerInvariant()) {
        return [pscustomobject]@{ Ok = $false; Reason = 'INTAKE_HASH_MISMATCH'; LiveSha = $live.Sha256 }
    }

    $auth = Test-JobPostApprovalTrustedApproved -RepoRoot $RepoRoot -JobId $JobId -LiveSha $live.Sha256
    if (-not $auth.Ok) {
        return [pscustomobject]@{ Ok = $false; Reason = $auth.Reason; LiveSha = $live.Sha256; ApprovalStatus = $auth.Status }
    }

    $agentRid = Get-JobIntakeRecProp $Rec 'request_id'
    if ([string]::IsNullOrWhiteSpace($agentRid)) {
        return [pscustomobject]@{ Ok = $false; Reason = 'AGENT_REQUEST_ID_MISSING' }
    }
    $agent = Read-JobLifecycleContinuationAgentTerminal -RepoRoot $RepoRoot -AgentRequestId $agentRid
    if (-not $agent.Ok) {
        return [pscustomobject]@{ Ok = $false; Reason = $agent.Reason }
    }
    # DISPATCH-031: reuse DISPATCH-030 gate-proven noop rule (same agent Diagnostics).
    if ([string]$agent.Status -ne 'SUCCEEDED' -or
        -not (Test-JobLifecycleContinuationOutcomeAcceptable -OutcomeKind ([string]$agent.OutcomeKind) -Diagnostics $agent.Diagnostics)) {
        return [pscustomobject]@{ Ok = $false; Reason = 'AGENT_NOT_COMPLETED_EDIT' }
    }

    $allow = @(Get-JobPostApprovalAllowPaths $Rec)
    if ($allow.Count -lt 1) {
        return [pscustomobject]@{ Ok = $false; Reason = 'ALLOW_PATHS_MISSING' }
    }
    foreach ($cp in @($agent.ChangedPaths)) {
        if (-not (Test-JobLifecycleContinuationPathInAllow -Rel $cp -AllowPaths $allow)) {
            return [pscustomobject]@{ Ok = $false; Reason = 'SCOPE_VIOLATION' }
        }
    }

    $typedRid = Get-JobIntakeRecProp $Rec 'validation_request_id'
    if ([string]::IsNullOrWhiteSpace($typedRid)) {
        return [pscustomobject]@{ Ok = $false; Reason = 'VALIDATION_REQUEST_ID_MISSING' }
    }
    $term = Read-JobLifecycleContinuationTypedTerminal -RepoRoot $RepoRoot -TypedRequestId $typedRid
    if (-not $term.Ok) {
        return [pscustomobject]@{ Ok = $false; Reason = $term.Reason }
    }
    if ([string]$term.Status -ne 'SUCCEEDED' -or -not [bool]$term.Passed) {
        return [pscustomobject]@{ Ok = $false; Reason = 'TYPED_NOT_PASSED' }
    }

    $vs = Get-JobIntakeRecProp $Rec 'validation_status'
    if ($vs -ne 'PASSED') {
        return [pscustomobject]@{ Ok = $false; Reason = 'VALIDATION_STATUS_NOT_PASSED' }
    }

    $expectedBase = [string](Get-JobIntakeRecProp $Rec 'approval_expected_base_sha')
    if ([string]::IsNullOrWhiteSpace($expectedBase)) {
        return [pscustomobject]@{ Ok = $false; Reason = 'EXPECTED_BASE_MISSING' }
    }
    # Publication base = canonical origin/main tip (not execution-clone HEAD / review checkout).
    $canon = Get-JobPostApprovalCanonicalPublicationTipSha -RepoRoot $RepoRoot
    if (-not [bool]$canon.Ok) {
        return [pscustomobject]@{
            Ok = $false; Reason = [string]$canon.Reason; ExpectedBase = $expectedBase
        }
    }
    if ([string]$canon.Sha -ne $expectedBase.Trim().ToLowerInvariant()) {
        # DISPATCH-055: the finalizer's install-only rule is the early gate.
        # ExpectedBase stays the approval value. A refusal stays BASE_SHA_DRIFT (wait).
        $drift = $null
        $baseSha = $expectedBase.Trim().ToLowerInvariant()
        $tipSha = [string]$canon.Sha
        if (Get-Command Test-FinalizerInstallOnlyBaseDrift -ErrorAction SilentlyContinue) {
            $drift = Test-FinalizerInstallOnlyBaseDrift -RepoRoot $RepoRoot `
                -ExpectedBaseSha $baseSha -TipSha $tipSha -CanonicalTipSha $tipSha
        }
        $accepted = ($null -ne $drift -and [bool]$drift.Ok -and [bool]$drift.Accepted)
        if (-not $accepted) {
            $paths = @()
            if ($null -ne $drift -and $null -ne $drift.PSObject.Properties['NonBenignPaths']) {
                $paths = @($drift.NonBenignPaths)
            }
            return [pscustomobject]@{
                Ok = $false; Reason = 'BASE_SHA_DRIFT'
                ExpectedBase = $expectedBase; CanonicalTip = [string]$canon.Sha
                NonBenignPaths = @($paths)
            }
        }
    }

    return [pscustomobject]@{
        Ok             = $true
        Reason         = ''
        LiveSha        = $live.Sha256
        AllowPaths     = @($allow)
        ExpectedBaseSha = $expectedBase
        CanonicalTip    = [string]$canon.Sha
        ChangedPaths   = @($agent.ChangedPaths)
        ApprovalUsed   = [bool]$auth.Used
        Lifecycle      = $life
    }
}

function Test-JobPostApprovalWorktreeScope {
    param(
        [string]$RepoRoot,
        [string[]]$AllowPaths,
        [string]$ReportRel,
        [string[]]$VerifiedExactFiles = @(),
        [string]$JobId = '',
        [string]$BoundContentSha256 = ''
    )
    $paths = New-Object System.Collections.Generic.List[string]
    foreach ($a in @(Merge-JobPostApprovalAllowWithVerifiedFiles -JobAllowPaths $AllowPaths -VerifiedExactFiles $VerifiedExactFiles)) {
        if (-not [string]::IsNullOrWhiteSpace($a)) { [void]$paths.Add($a) }
    }
    if (-not [string]::IsNullOrWhiteSpace($ReportRel)) {
        $found = $false
        foreach ($a in @($paths)) {
            if ((Normalize-AllowPathToken $a).ToLowerInvariant() -eq (Normalize-AllowPathToken $ReportRel).ToLowerInvariant()) {
                $found = $true; break
            }
        }
        if (-not $found) { [void]$paths.Add($ReportRel) }
    }
    $tree = Get-WorkingTreeClassification -RepoRoot $RepoRoot -AllowPaths @($paths.ToArray()) `
        -JobId $JobId -BoundContentSha256 $BoundContentSha256
    if (-not $tree.Ok) {
        $reason = [string]$tree.Reason
        if ($reason -eq 'UNRELATED_MODIFIED') { $reason = 'UNEXPECTED_DIRTY_PATH' }
        if ($reason -eq 'UNRELATED_UNTRACKED') { $reason = 'UNEXPECTED_DIRTY_PATH' }
        if ($reason -eq 'UNRELATED_STAGED') { $reason = 'UNEXPECTED_DIRTY_PATH' }
        return [pscustomobject]@{
            Ok = $false; Reason = $reason
            Unrelated = @($tree.UnrelatedChanged + $tree.UnrelatedUntracked + $tree.UnrelatedStaged)
            AllowPathsUsed = @($paths.ToArray())
            IntegrityKnownUntracked = @($tree.IntegrityKnownUntracked)
            IntegrityKnownSha256 = @($tree.IntegrityKnownSha256)
        }
    }
    return [pscustomobject]@{
        Ok = $true; Reason = ''
        Unrelated = @()
        AllowPathsUsed = @($paths.ToArray())
        IntegrityKnownUntracked = @($tree.IntegrityKnownUntracked)
        IntegrityKnownSha256 = @($tree.IntegrityKnownSha256)
    }
}

function Get-JobPostApprovalReadyReportRel([string]$JobId) {
    if (Get-Command Get-SingleJobExecutionScopePrivateReadyRel -ErrorAction SilentlyContinue) {
        $privateRel = Get-SingleJobExecutionScopePrivateReadyRel -JobId $JobId
        if (-not [string]::IsNullOrWhiteSpace($privateRel)) { return $privateRel }
    }
    $safe = ($JobId -replace '[^A-Za-z0-9_-]', '_').ToLowerInvariant()
    return ('docs/reports/pipeline-ready-{0}.md' -f $safe)
}

function Ensure-JobPostApprovalReadyReport {
    param(
        [string]$RepoRoot,
        [string]$JobId,
        [string[]]$AllowPaths,
        [string]$ExpectedBaseSha,
        [string]$CommitMessage = ''
    )
    $preferredRel = Get-JobPostApprovalReadyReportRel -JobId $JobId
    $isPrivateReady = $preferredRel.StartsWith('docs/recovery/', [StringComparison]::OrdinalIgnoreCase)

    # Discover authoritative READY for this Job first (public reports and optional private READY).
    $discoverRoots = New-Object System.Collections.Generic.List[string]
    $reportsDir = Join-Path $RepoRoot 'docs\reports'
    if (Test-Path -LiteralPath $reportsDir) { [void]$discoverRoots.Add($reportsDir) }
    if ($isPrivateReady) {
        $privFull = Join-Path $RepoRoot ($preferredRel -replace '/', '\')
        $privDir = Split-Path -Parent $privFull
        if ((Test-Path -LiteralPath $privDir) -and -not ($discoverRoots -contains $privDir)) {
            [void]$discoverRoots.Add($privDir)
        }
    }
    $expectedBind = Resolve-JobPostApprovalContinuationExpectedRepo -RepoRoot $RepoRoot
    if (-not $expectedBind.Ok) {
        return [pscustomobject]@{
            Ok = $false; Reason = ('BINDING_' + $expectedBind.Reason); ReportRel = ''; ReportPath = ''
            Created = $false; AllowPaths = @()
        }
    }
    foreach ($rootDir in @($discoverRoots)) {
        foreach ($f in @(Get-ChildItem -LiteralPath $rootDir -Filter '*.md' -File | Sort-Object FullName)) {
            $raw = Get-Content -LiteralPath $f.FullName -Raw -Encoding UTF8
            $parsed = Parse-ReadyForFinalizeReport -ReportText $raw `
                -ExpectedJobId $JobId -ExpectedWorkspace $RepoRoot `
                -ExpectedRepo ([string]$expectedBind.Repo)
            if ($parsed.Ok) {
                $rel = ConvertTo-RepoRelativePath -RepoRoot $RepoRoot -Path $f.FullName
                if ($isPrivateReady -and $rel.ToLowerInvariant() -ne $preferredRel.ToLowerInvariant()) {
                    # Prefer the fixed private READY path for scoped trials.
                    continue
                }
                $parsedAllow = @()
                try {
                    $rawAllow = @()
                    if ($null -ne $parsed.Data -and $null -ne $parsed.Data['allow_paths']) {
                        $rawAllow = @($parsed.Data['allow_paths'])
                    }
                    $parsedAllow = @($rawAllow | ForEach-Object { Get-JobPostApprovalNormalizedRel ([string]$_) })
                }
                catch { $parsedAllow = @() }
                $missing = $false
                foreach ($need in @($AllowPaths)) {
                    $nn = Get-JobPostApprovalNormalizedRel $need
                    if ([string]::IsNullOrWhiteSpace($nn)) { continue }
                    $hit = $false
                    foreach ($pa in @($parsedAllow)) {
                        if ($pa.ToLowerInvariant() -eq $nn.ToLowerInvariant()) { $hit = $true; break }
                    }
                    if (-not $hit) { $missing = $true; break }
                }
                if (-not $missing) {
                    return [pscustomobject]@{
                        Ok = $true; Reason = 'DISCOVERED'; ReportRel = $rel; ReportPath = $f.FullName
                        Created = $false; AllowPaths = @($parsedAllow)
                    }
                }
                # Incomplete allow_paths (e.g. missing verified marker file) → refresh below.
            }
        }
    }

    $reportRel = $preferredRel
    $reportFull = Join-Path $RepoRoot ($reportRel -replace '/', '\')
    $dir = Split-Path -Parent $reportFull
    if (-not (Test-Path -LiteralPath $dir)) {
        New-Item -ItemType Directory -Force -Path $dir | Out-Null
    }

    $allow = New-Object System.Collections.Generic.List[string]
    foreach ($a in @($AllowPaths)) {
        if (-not [string]::IsNullOrWhiteSpace($a)) { [void]$allow.Add((Normalize-AllowPathToken $a)) }
    }
    # Private operational READY must never enter publication allow_paths.
    if (-not $isPrivateReady) {
        $repNorm = Normalize-AllowPathToken $reportRel
        $hasRep = $false
        foreach ($a in @($allow)) {
            if ($a.ToLowerInvariant() -eq $repNorm.ToLowerInvariant()) { $hasRep = $true; break }
        }
        if (-not $hasRep) { [void]$allow.Add($repNorm) }
    }

    if ([string]::IsNullOrWhiteSpace($CommitMessage)) {
        $CommitMessage = ('Finalize {0} (Pipeline post-approval continuation).' -f $JobId)
    }
    $ws = (Get-FinalizerNormalizedPath $RepoRoot) -replace '\\', '/'
    $lines = New-Object System.Collections.Generic.List[string]
    [void]$lines.Add(('# Pipeline READY — {0}' -f $JobId))
    [void]$lines.Add('')
    [void]$lines.Add('Pipeline-owned READY_FOR_FINALIZE produced by JobPostApprovalContinuation.')
    [void]$lines.Add('')
    [void]$lines.Add('## READY_FOR_FINALIZE')
    [void]$lines.Add('')
    [void]$lines.Add('```yaml')
    [void]$lines.Add('schema_version: 1')
    [void]$lines.Add('status: READY_FOR_FINALIZE')
    [void]$lines.Add(('job_id: {0}' -f $JobId))
    [void]$lines.Add(('repo: {0}' -f ([string]$expectedBind.Repo)))
    [void]$lines.Add(('workspace_root: "{0}"' -f $ws))
    [void]$lines.Add('expected_branch: main')
    [void]$lines.Add(('commit_message: "{0}"' -f ($CommitMessage -replace '"', '''')))
    [void]$lines.Add(('expected_base_sha: {0}' -f $ExpectedBaseSha.Trim()))
    [void]$lines.Add('allow_paths:')
    foreach ($a in @($allow)) { [void]$lines.Add(('  - {0}' -f $a)) }
    [void]$lines.Add('```')
    [void]$lines.Add('')

    $utf8 = New-Object System.Text.UTF8Encoding $true
    [System.IO.File]::WriteAllText($reportFull, (($lines.ToArray()) -join "`n"), $utf8)
    return [pscustomobject]@{
        Ok = $true; Reason = 'CREATED'; ReportRel = $reportRel; ReportPath = $reportFull; Created = $true
        AllowPaths = @($allow.ToArray())
    }
}

function Get-JobPostApprovalReadyFingerprint {
    param([string]$RepoRoot, [string]$JobId, [string]$ReportPath)
    if ([string]::IsNullOrWhiteSpace($ReportPath) -or -not (Test-Path -LiteralPath $ReportPath)) {
        return [pscustomobject]@{ Ok = $false; Reason = 'READY_REPORT_MISSING'; Fingerprint = '' }
    }
    $expectedBind = Resolve-JobPostApprovalContinuationExpectedRepo -RepoRoot $RepoRoot
    if (-not $expectedBind.Ok) {
        return [pscustomobject]@{ Ok = $false; Reason = ('BINDING_' + $expectedBind.Reason); Fingerprint = '' }
    }
    $raw = Get-Content -LiteralPath $ReportPath -Raw -Encoding UTF8
    $parsed = Parse-ReadyForFinalizeReport -ReportText $raw -ExpectedJobId $JobId `
        -ExpectedWorkspace $RepoRoot -ExpectedRepo ([string]$expectedBind.Repo)
    if (-not $parsed.Ok) {
        return [pscustomobject]@{ Ok = $false; Reason = ('READY_' + [string]$parsed.Reason); Fingerprint = '' }
    }
    $ready = @{}
    foreach ($k in $parsed.Data.Keys) { $ready[$k] = $parsed.Data[$k] }
    return [pscustomobject]@{ Ok = $true; Reason = ''; Fingerprint = (Get-ReadyFingerprint -Ready $ready) }
}

function Test-JobPostApprovalPublicationDecision {
    <#
      DISPATCH-027: Telegram approval authorizes execution only. The Runner may start only
      when the local publication decision binds this exact READY (job_id + fingerprint).
      Fail closed (park) when the decision helpers are not loaded.
    #>
    param([string]$RepoRoot, [string]$JobId, [string]$ReportPath, [string]$LiveSha)
    $fp = Get-JobPostApprovalReadyFingerprint -RepoRoot $RepoRoot -JobId $JobId -ReportPath $ReportPath
    if (-not [bool]$fp.Ok) {
        return [pscustomobject]@{ Ok = $false; Reason = [string]$fp.Reason; Fingerprint = '' }
    }
    if (-not (Get-Command Test-PublicationDecisionAuthorization -ErrorAction SilentlyContinue)) {
        return [pscustomobject]@{ Ok = $false; Reason = 'PUBLICATION_HELPER_MISSING'; Fingerprint = [string]$fp.Fingerprint }
    }
    $auth = Test-PublicationDecisionAuthorization -RepoRoot $RepoRoot -JobId $JobId `
        -ReadyFingerprint ([string]$fp.Fingerprint) -LiveJobSha256 $LiveSha
    return [pscustomobject]@{ Ok = [bool]$auth.Ok; Reason = [string]$auth.Reason; Fingerprint = [string]$fp.Fingerprint }
}

function Test-JobPostApprovalPublicationDecisionPresent {
    param([string]$RepoRoot, [string]$JobId)
    if (-not (Get-Command Test-PublicationDecisionExists -ErrorAction SilentlyContinue)) { return $false }
    return [bool](Test-PublicationDecisionExists -RepoRoot $RepoRoot -JobId $JobId)
}

function Test-JobPostApprovalRunnerGate {
    param([string]$RepoRoot, [string]$JobId)
    $statePath = Get-ReadyRunnerStatePath -Repo $RepoRoot
    $st = Read-ReadyRunnerState -Path $statePath
    $sj = [string]$st['job_id']
    $ss = [string]$st['status']

    if ([string]::IsNullOrWhiteSpace($sj) -or $ss -eq 'IDLE') {
        return [pscustomobject]@{ Ok = $true; Reason = 'IDLE'; NeedIdle = $false; State = $st }
    }
    if ($sj -eq $JobId) {
        return [pscustomobject]@{ Ok = $true; Reason = 'SAME_JOB'; NeedIdle = $false; State = $st }
    }
    # Other Job — only terminal FINALIZED / ALREADY_FINALIZED may transition via empty IDLE.
    if ($ss -in @('FINALIZED', 'ALREADY_FINALIZED')) {
        return [pscustomobject]@{ Ok = $true; Reason = 'OTHER_TERMINAL'; NeedIdle = $true; State = $st }
    }
    # DISPATCH-084: a terminal, unselected predecessor is archived like Reset, then the gate is clear.
    if (Get-Command Clear-StaleReadyRunnerStateIfOtherJobTerminal -ErrorAction SilentlyContinue) {
        $cleared = Clear-StaleReadyRunnerStateIfOtherJobTerminal -RepoRoot $RepoRoot
        if ([bool]$cleared.Archived) {
            $st2 = Read-ReadyRunnerState -Path $statePath
            return [pscustomobject]@{ Ok = $true; Reason = 'OTHER_JOB_ARCHIVED'; NeedIdle = $false; State = $st2 }
        }
    }
    return [pscustomobject]@{
        Ok = $false; Reason = 'STALE_RUNNER_STATE_OTHER_JOB_NON_TERMINAL'
        NeedIdle = $false; State = $st; StateJob = $sj; StateStatus = $ss
    }
}

function Invoke-JobPostApprovalRunnerIdleTransition {
    param([string]$RepoRoot)
    $statePath = Get-ReadyRunnerStatePath -Repo $RepoRoot
    $idle = New-EmptyReadyRunnerState
    Save-ReadyRunnerState -Path $statePath -State $idle
    return [pscustomobject]@{ Ok = $true; Reason = 'IDLE' }
}

function Invoke-JobPostApprovalReadyRunner {
    param(
        [string]$RepoRoot,
        [string]$JobId,
        [string]$ReportPath
    )
    if ($null -ne $script:JobPostApprovalContinuationRunnerInvoker) {
        $inv = $script:JobPostApprovalContinuationRunnerInvoker
        return & $inv $RepoRoot $JobId $ReportPath
    }
    if ($script:JobPostApprovalContinuationDryRun) {
        return [pscustomobject]@{
            Ok = $true; Result = 'FINALIZED'; Reason = ''; Commit = 'dryrun000'; Output = 'DRY_RUN_INVOKER'
            DryOk = $true; ApplyInvoked = $true
        }
    }

    $runner = Join-Path $RepoRoot 'scripts\Invoke-ReadyFinalizerRunner.ps1'
    if (-not (Test-Path -LiteralPath $runner)) {
        return [pscustomobject]@{
            Ok = $false; Result = ''; Reason = 'RUNNER_SCRIPT_MISSING'; Commit = ''; Output = ''
            DryOk = $false; ApplyInvoked = $false
        }
    }

    # DryRun first (StopAfterDryRun) — fail-closed before Apply.
    $dryArgs = @(
        '-NoProfile', '-ExecutionPolicy', 'Bypass',
        '-File', $runner,
        '-ReportPath', $ReportPath,
        '-ExpectedJobId', $JobId,
        '-RepoRoot', $RepoRoot,
        '-StopAfterDryRun'
    )
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    $dryOut = & powershell.exe @dryArgs 2>&1
    $dryCode = $LASTEXITCODE
    $ErrorActionPreference = $prev
    $dryText = (($dryOut | ForEach-Object { "$_" }) -join "`n")
    $dryResult = ''
    if ($dryText -match '(?m)^RUNNER_RESULT=(.+)$') { $dryResult = $Matches[1].Trim() }
    $dryReason = ''
    if ($dryText -match '(?m)^REASON=(.+)$') { $dryReason = $Matches[1].Trim() }
    $finReason = ''
    if ($dryText -match '(?m)^FINALIZER_REASON=(.+)$') { $finReason = $Matches[1].Trim() }
    if ($dryCode -ne 0 -or $dryResult -ne 'DRY_RUN_READY') {
        $r = $(if ($finReason) { $finReason } elseif ($dryReason) { $dryReason } else { 'DRY_RUN_NOT_READY' })
        return [pscustomobject]@{
            Ok = $false; Result = $dryResult; Reason = $r; Commit = ''; Output = $dryText
            DryOk = $false; ApplyInvoked = $false
        }
    }

    $applyArgs = @(
        '-NoProfile', '-ExecutionPolicy', 'Bypass',
        '-File', $runner,
        '-ReportPath', $ReportPath,
        '-ExpectedJobId', $JobId,
        '-RepoRoot', $RepoRoot
    )
    $ErrorActionPreference = 'Continue'
    $applyOut = & powershell.exe @applyArgs 2>&1
    $applyCode = $LASTEXITCODE
    $ErrorActionPreference = $prev
    $applyText = (($applyOut | ForEach-Object { "$_" }) -join "`n")
    $applyResult = ''
    if ($applyText -match '(?m)^RUNNER_RESULT=(.+)$') { $applyResult = $Matches[1].Trim() }
    $applyReason = ''
    if ($applyText -match '(?m)^REASON=(.+)$') { $applyReason = $Matches[1].Trim() }
    $commit = ''
    if ($applyText -match '(?m)^COMMIT=([a-fA-F0-9]{7,40})\s*$') { $commit = $Matches[1].Trim() }
    $named = New-Object System.Collections.Generic.List[string]
    if ($applyText -match '(?m)^NONBENIGN_PATHS=(.*)$') {
        foreach ($part in @($Matches[1].Split(','))) {
            $token = ([string]$part).Trim()
            if (-not [string]::IsNullOrWhiteSpace($token)) { [void]$named.Add($token) }
        }
    }
    $ok = ($applyCode -eq 0 -and $applyResult -in @('FINALIZED', 'ALREADY_FINALIZED'))
    return [pscustomobject]@{
        Ok = $ok
        Result = $applyResult
        Reason = $(if ($ok) { '' } else { $(if ($applyReason) { $applyReason } else { 'APPLY_FAILED' }) })
        Commit = $commit
        Output = ($dryText + "`n" + $applyText)
        DryOk = $true
        ApplyInvoked = $true
        NonBenignPaths = @($named.ToArray())
    }
}

function Get-JobPostApprovalHashtableProp($Map, [string]$Name, $Default = $null) {
    if ($null -eq $Map) { return $Default }
    if ($Map -is [hashtable] -or $Map -is [System.Collections.IDictionary]) {
        if ($Map.Contains($Name)) { return $Map[$Name] }
        if ($Map.ContainsKey($Name)) { return $Map[$Name] }
        return $Default
    }
    return $Default
}

function Invoke-JobPostApprovalObserveTerminal {
    param([string]$RepoRoot, [string]$JobId, $Rec)

    $life = Get-JobIntakeRecProp $Rec 'lifecycle'
    $fstate = Read-FinalizerState -Path (Get-FinalizerStatePath -Repo $RepoRoot)
    $fsJob = [string](Get-JobPostApprovalHashtableProp $fstate 'job_id' '')
    $fsStatus = [string](Get-JobPostApprovalHashtableProp $fstate 'status' '')
    $fsVerify = Test-JobPostApprovalBool (Get-JobPostApprovalHashtableProp $fstate 'verify_ok' $false)
    $fsCommit = [string](Get-JobPostApprovalHashtableProp $fstate 'created_commit_sha' '')

    $rstate = Read-ReadyRunnerState -Path (Get-ReadyRunnerStatePath -Repo $RepoRoot)
    $rsJob = [string](Get-JobPostApprovalHashtableProp $rstate 'job_id' '')
    $rsStatus = [string](Get-JobPostApprovalHashtableProp $rstate 'status' '')

    if ($fsJob -eq $JobId -and $fsStatus -eq 'FINALIZED' -and $fsVerify) {
        # Do not send COMPLETED here — JobIntake Advance observes Finalizer and notifies.
        [void](Save-JobPostApprovalContinuationPatch -RepoRoot $RepoRoot -JobId $JobId -Rec $Rec -Patch @{
                lifecycle                 = 'VERIFIED'
                post_approval_observe     = 'FINALIZER_VERIFIED'
                post_approval_commit      = $fsCommit
                post_approval_runner_done = $true
            })
        return [pscustomobject]@{
            Status = 'VERIFIED'; Reason = 'FINALIZER_VERIFIED'; JobId = $JobId
            Claimed = $true; ActionTaken = $true; RunnerStarted = $false
        }
    }

    if ($rsJob -eq $JobId -and $rsStatus -in @('APPLYING', 'AUTHORIZED', 'DRY_RUN_READY')) {
        if ($life -ne 'FINALIZING') {
            [void](Save-JobPostApprovalContinuationPatch -RepoRoot $RepoRoot -JobId $JobId -Rec $Rec -Patch @{
                    lifecycle = 'FINALIZING'
                    post_approval_observe = ('RUNNER_' + $rsStatus)
                })
        }
        return [pscustomobject]@{
            Status = 'FINALIZING'; Reason = ('RUNNER_' + $rsStatus); JobId = $JobId
            Claimed = $true; ActionTaken = $false; RunnerStarted = $false
        }
    }

    if ($rsJob -eq $JobId -and $rsStatus -eq 'BLOCKED_NEEDS_ALPHA') {
        [void](Save-JobPostApprovalContinuationPatch -RepoRoot $RepoRoot -JobId $JobId -Rec $Rec -Patch @{
                post_approval_blocked = $true
                post_approval_block_reason = 'RUNNER_BLOCKED_NEEDS_ALPHA'
            })
        return [pscustomobject]@{
            Status = 'BLOCKED'; Reason = 'RUNNER_BLOCKED_NEEDS_ALPHA'; JobId = $JobId
            Claimed = $true; ActionTaken = $false; RunnerStarted = $false
        }
    }

    return [pscustomobject]@{
        Status = 'OBSERVE_IDLE'; Reason = 'NO_TERMINAL'; JobId = $JobId
        Claimed = $false; ActionTaken = $false; RunnerStarted = $false
    }
}

function Invoke-JobPostApprovalContinuationForJob {
    param([string]$RepoRoot, [string]$JobId, $Rec)

    $life = Get-JobIntakeRecProp $Rec 'lifecycle'

    if ($life -eq 'FIXED_OPERATION_PENDING') {
        return (Invoke-FixedOperationPostApproval -RepoRoot $RepoRoot -JobId $JobId -Rec $Rec)
    }
    if ($life -eq 'EXTERNAL_WORKSPACE_PENDING') {
        return (Invoke-ExternalWorkspaceExecution -RepoRoot $RepoRoot -JobId $JobId -Rec $Rec)
    }
    if ($life -eq 'EXTERNAL_SCRIPT_PENDING') {
        return (Invoke-ExternalScriptExecution -RepoRoot $RepoRoot -JobId $JobId -Rec $Rec)
    }

    # DISPATCH-024: eligible FINALIZING + DRY_RUN_* sticky — re-run dry run before observe/park.
    if ($life -eq 'FINALIZING' -and (Test-JobPostApprovalBool (Get-JobIntakeRecProp $Rec 'post_approval_blocked'))) {
        $elig = Test-JobPostApprovalDryRunReevalEligible -RepoRoot $RepoRoot -JobId $JobId -Rec $Rec
        if ([bool]$elig.Ok) {
            $Rec = Invoke-JobPostApprovalDryRunFamilyReevaluate -RepoRoot $RepoRoot -JobId $JobId -Rec $Rec
            $life = Get-JobIntakeRecProp $Rec 'lifecycle'
            if ($life -eq 'VERIFIED' -or (Test-JobPostApprovalBool (Get-JobIntakeRecProp $Rec 'post_approval_runner_done'))) {
                return [pscustomobject]@{
                    Status = 'VERIFIED'; Reason = [string](Get-JobIntakeRecProp $Rec 'post_approval_observe')
                    JobId = $JobId; Claimed = $true; ActionTaken = $true; RunnerStarted = $true
                    ApplyInvoked = $true; Commit = [string](Get-JobIntakeRecProp $Rec 'post_approval_commit')
                }
            }
            if (Test-JobPostApprovalBool (Get-JobIntakeRecProp $Rec 'post_approval_blocked')) {
                return [pscustomobject]@{
                    Status = 'BLOCKED'; Reason = [string](Get-JobIntakeRecProp $Rec 'post_approval_block_reason')
                    JobId = $JobId; Claimed = $true; ActionTaken = $true; RunnerStarted = $true
                    ApplyInvoked = $false
                }
            }
        }
    }

    # Observation path for in-flight / post-runner Jobs (no new Apply).
    if ($life -in @('APPROVED', 'FINALIZING', 'VERIFIED')) {
        $done = Test-JobPostApprovalBool (Get-JobIntakeRecProp $Rec 'post_approval_runner_done')
        $started = Test-JobPostApprovalBool (Get-JobIntakeRecProp $Rec 'post_approval_runner_started')
        if ($done -or $life -eq 'VERIFIED') {
            $obs = Invoke-JobPostApprovalObserveTerminal -RepoRoot $RepoRoot -JobId $JobId -Rec $Rec
            if ($obs.Status -eq 'VERIFIED') { return $obs }
            return [pscustomobject]@{
                Status = 'ALREADY_DONE'; Reason = 'RUNNER_ALREADY_COMPLETED'; JobId = $JobId
                Claimed = $false; ActionTaken = $false; RunnerStarted = $false
            }
        }
        if ($started) {
            return (Invoke-JobPostApprovalObserveTerminal -RepoRoot $RepoRoot -JobId $JobId -Rec $Rec)
        }
        # APPROVED but runner not started yet — fall through to start (idempotent).
    }

    if ($life -eq 'AWAITING_APPROVAL' -or $life -eq 'AWAITING_PUBLICATION_DECISION' -or
        ($life -eq 'APPROVED' -and -not (Test-JobPostApprovalBool (Get-JobIntakeRecProp $Rec 'post_approval_runner_started')))) {
        $Rec = Clear-JobPostApprovalDriftFamilyStickyBlock -RepoRoot $RepoRoot -JobId $JobId -Rec $Rec
        $Rec = Clear-JobPostApprovalStaleRunnerStickyBlock -RepoRoot $RepoRoot -JobId $JobId -Rec $Rec
        $blocked = Test-JobPostApprovalBool (Get-JobIntakeRecProp $Rec 'post_approval_blocked')
        if ($blocked) {
            return [pscustomobject]@{
                Status = 'BLOCKED'; Reason = [string](Get-JobIntakeRecProp $Rec 'post_approval_block_reason')
                JobId = $JobId; Claimed = $false; ActionTaken = $false; RunnerStarted = $false
            }
        }

        $fixedPublication = $false
        $extPublication = $false
        if ($life -eq 'AWAITING_PUBLICATION_DECISION' -and (Test-JobPostApprovalPublicationDecisionPresent -RepoRoot $RepoRoot -JobId $JobId)) {
            $fixedPublication = Test-FixedOperationPublicationCandidate -RepoRoot $RepoRoot -JobId $JobId
            if (-not $fixedPublication -and (Get-Command Test-ExternalWorkspacePublicationCandidate -ErrorAction SilentlyContinue)) {
                $extPublication = Test-ExternalWorkspacePublicationCandidate -RepoRoot $RepoRoot -JobId $JobId
            }
        }
        if ($fixedPublication -or $extPublication) {
            if ($extPublication) {
                $pre = Test-ExternalWorkspacePublicationPreconditions -RepoRoot $RepoRoot -JobId $JobId -Rec $Rec
            }
            else {
                $pre = Test-FixedOperationPublicationPreconditions -RepoRoot $RepoRoot -JobId $JobId -Rec $Rec
            }
            if (-not $pre.Ok) {
                if (Test-JobPostApprovalDriftFamilyBlockReason -Reason ([string]$pre.Reason)) {
                    $waitPaths = @()
                    if ($null -ne $pre.PSObject.Properties['NonBenignPaths']) { $waitPaths = @($pre.NonBenignPaths) }
                    return (Complete-JobPostApprovalFinalizationWait -RepoRoot $RepoRoot -JobId $JobId -Rec $Rec `
                            -Reason ([string]$pre.Reason) -Paths $waitPaths)
                }
                [void](Save-JobPostApprovalContinuationPatch -RepoRoot $RepoRoot -JobId $JobId -Rec $Rec -Patch @{
                        post_approval_blocked      = $true
                        post_approval_block_reason = [string]$pre.Reason
                    })
                return [pscustomobject]@{
                    Status = 'BLOCKED'; Reason = [string]$pre.Reason; JobId = $JobId
                    Claimed = $true; ActionTaken = $false; RunnerStarted = $false
                }
            }
        }
        else {
        $pre = Test-JobPostApprovalPreconditions -RepoRoot $RepoRoot -JobId $JobId -Rec $Rec
        if (-not $pre.Ok) {
            # Temporary wait: AWAITING_APPROVAL before trusted APPROVED — never sticky-block.
            if (Test-JobPostApprovalRetryableWaitReason -Reason ([string]$pre.Reason)) {
                return [pscustomobject]@{
                    Status = 'WAITING'; Reason = [string]$pre.Reason; JobId = $JobId
                    Claimed = $false; ActionTaken = $false; RunnerStarted = $false
                }
            }
            # Drift family: wait and re-evaluate (do not sticky-block; Finding 1b).
            if (Test-JobPostApprovalDriftFamilyBlockReason -Reason ([string]$pre.Reason)) {
                $waitPaths = @()
                if ($null -ne $pre.PSObject.Properties['NonBenignPaths']) { $waitPaths = @($pre.NonBenignPaths) }
                return (Complete-JobPostApprovalFinalizationWait -RepoRoot $RepoRoot -JobId $JobId -Rec $Rec `
                        -Reason ([string]$pre.Reason) -Paths $waitPaths)
            }
            if ($pre.Reason -in @(
                    'JOB_HASH_MISMATCH', 'INTAKE_HASH_MISMATCH', 'APPROVAL_REJECTED',
                    'APPROVAL_DECISION_NOT_APPROVE', 'APPROVAL_HASH_MISSING',
                    'AGENT_NOT_COMPLETED_EDIT', 'AGENT_RESULT_MISSING', 'AGENT_RESULT_MALFORMED',
                    'AGENT_RESULT_INCOMPLETE', 'TYPED_NOT_PASSED', 'TYPED_RESULT_MALFORMED',
                    'TYPED_RESULT_PENDING', 'VALIDATION_REQUEST_ID_MISSING', 'ALLOW_PATHS_MISSING',
                    'SCOPE_VIOLATION', 'EXPECTED_BASE_MISSING', 'VALIDATION_STATUS_NOT_PASSED'
                )) {
                [void](Save-JobPostApprovalContinuationPatch -RepoRoot $RepoRoot -JobId $JobId -Rec $Rec -Patch @{
                        post_approval_blocked      = $true
                        post_approval_block_reason = [string]$pre.Reason
                    })
                return [pscustomobject]@{
                    Status = 'BLOCKED'; Reason = [string]$pre.Reason; JobId = $JobId
                    Claimed = $true; ActionTaken = $false; RunnerStarted = $false
                }
            }
            return [pscustomobject]@{
                Status = 'SKIP'; Reason = [string]$pre.Reason; JobId = $JobId
                Claimed = $false; ActionTaken = $false; RunnerStarted = $false
            }
        }
        }

        # DISPATCH-082: a cleared wait starts the next episode at zero.
        if ((Get-JobPostApprovalFinalizationWaitCount $Rec) -gt 0 -or
            -not [string]::IsNullOrWhiteSpace([string](Get-JobIntakeRecProp $Rec 'finalization_wait_fingerprint'))) {
            [void](Save-JobPostApprovalContinuationPatch -RepoRoot $RepoRoot -JobId $JobId -Rec $Rec -Patch @{
                    finalization_wait_count       = 0
                    finalization_wait_fingerprint = ''
                    finalization_wait_bounded     = $false
                })
            $Rec = Read-JobIntakeJobRecord -RepoRoot $RepoRoot -JobId $JobId
        }

        # Advance AWAITING_APPROVAL → APPROVED only after full preconditions (not used=true alone).
        if ($life -eq 'AWAITING_APPROVAL') {
            [void](Save-JobPostApprovalContinuationPatch -RepoRoot $RepoRoot -JobId $JobId -Rec $Rec -Patch @{
                    lifecycle = 'APPROVED'
                    post_approval_approved_at = (Get-Date).ToString('o')
                })
            $Rec = Read-JobIntakeJobRecord -RepoRoot $RepoRoot -JobId $JobId
        }

        # Without a publication decision the Job only parks (no Runner) — leave Runner state untouched.
        $decisionPresent = Test-JobPostApprovalPublicationDecisionPresent -RepoRoot $RepoRoot -JobId $JobId
        if ($decisionPresent) {
            $gate = Test-JobPostApprovalRunnerGate -RepoRoot $RepoRoot -JobId $JobId
            if (-not $gate.Ok) {
                [void](Save-JobPostApprovalContinuationPatch -RepoRoot $RepoRoot -JobId $JobId -Rec $Rec -Patch @{
                        post_approval_blocked      = $true
                        post_approval_block_reason = [string]$gate.Reason
                    })
                return [pscustomobject]@{
                    Status = 'BLOCKED'; Reason = [string]$gate.Reason; JobId = $JobId
                    Claimed = $true; ActionTaken = $false; RunnerStarted = $false
                    StateJob = [string]$gate.StateJob; StateStatus = [string]$gate.StateStatus
                }
            }
            if ([bool]$gate.NeedIdle) {
                [void](Invoke-JobPostApprovalRunnerIdleTransition -RepoRoot $RepoRoot)
            }
        }

        $bookedChanged = @(Get-JobLifecycleContinuationChangedPaths (
                Get-JobPostApprovalContinuationProp $Rec 'agent_changed_paths' $null))
        $verifiedExact = @(Get-JobPostApprovalVerifiedExactFilePaths -RepoRoot $RepoRoot `
                -JobAllowPaths @($pre.AllowPaths) -ChangedPaths @($pre.ChangedPaths) `
                -BookedChangedPaths $bookedChanged)
        $allowWithVerified = @(Merge-JobPostApprovalAllowWithVerifiedFiles `
                -JobAllowPaths @($pre.AllowPaths) -VerifiedExactFiles $verifiedExact)

        $ready = Ensure-JobPostApprovalReadyReport -RepoRoot $RepoRoot -JobId $JobId `
            -AllowPaths $allowWithVerified -ExpectedBaseSha $pre.ExpectedBaseSha
        if (-not $ready.Ok) {
            return [pscustomobject]@{
                Status = 'BLOCKED'; Reason = 'READY_REPORT_FAILED'; JobId = $JobId
                Claimed = $true; ActionTaken = $false; RunnerStarted = $false
            }
        }

        $allowForTree = @($allowWithVerified)
        if ($ready.PSObject.Properties['AllowPaths'] -and $null -ne $ready.AllowPaths) {
            $allowForTree = @(Merge-JobPostApprovalAllowWithVerifiedFiles `
                    -JobAllowPaths @($ready.AllowPaths) -VerifiedExactFiles $verifiedExact)
        }
        $boundSha = [string](Get-JobIntakeRecProp $Rec 'content_sha256')
        if ([string]::IsNullOrWhiteSpace($boundSha)) {
            $boundSha = [string](Get-JobPostApprovalContinuationProp $Rec 'bound_content_sha256' '')
        }
        $scope = Test-JobPostApprovalWorktreeScope -RepoRoot $RepoRoot -AllowPaths $allowForTree `
            -ReportRel $ready.ReportRel -VerifiedExactFiles $verifiedExact `
            -JobId $JobId -BoundContentSha256 $boundSha
        if ($scope.Ok -and @($scope.IntegrityKnownUntracked).Count -gt 0) {
            Write-Host ("POST_APPROVAL_INTEGRITY_KNOWN_JOB_INBOX path={0} sha256={1}" -f `
                    ([string]@($scope.IntegrityKnownUntracked)[0]), ([string]@($scope.IntegrityKnownSha256)[0]))
        }
        # LocalValidation injects a Runner invoker — skip live worktree gate (fixture isolation).
        if (-not $scope.Ok -and $null -eq $script:JobPostApprovalContinuationRunnerInvoker) {
            [void](Save-JobPostApprovalContinuationPatch -RepoRoot $RepoRoot -JobId $JobId -Rec $Rec -Patch @{
                    post_approval_blocked      = $true
                    post_approval_block_reason = [string]$scope.Reason
                })
            return [pscustomobject]@{
                Status = 'BLOCKED'; Reason = [string]$scope.Reason; JobId = $JobId
                Claimed = $true; ActionTaken = $false; RunnerStarted = $false
            }
        }

        # Mark started before invoke so crash/restart does not double-Apply blindly.
        # Replay: if already started and finalizer finalized same job → observe only.
        $fCheck = Read-FinalizerState -Path (Get-FinalizerStatePath -Repo $RepoRoot)
        $fJob = [string](Get-JobPostApprovalHashtableProp $fCheck 'job_id' '')
        $fStat = [string](Get-JobPostApprovalHashtableProp $fCheck 'status' '')
        $fVer = Test-JobPostApprovalBool (Get-JobPostApprovalHashtableProp $fCheck 'verify_ok' $false)
        if ($fJob -eq $JobId -and $fStat -eq 'FINALIZED' -and $fVer) {
            [void](Save-JobPostApprovalContinuationPatch -RepoRoot $RepoRoot -JobId $JobId -Rec $Rec -Patch @{
                    lifecycle = 'VERIFIED'
                    post_approval_runner_done = $true
                    post_approval_runner_started = $true
                    post_approval_commit = [string](Get-JobPostApprovalHashtableProp $fCheck 'created_commit_sha' '')
                })
            return [pscustomobject]@{
                Status = 'VERIFIED'; Reason = 'ALREADY_FINALIZED_OBSERVED'; JobId = $JobId
                Claimed = $true; ActionTaken = $true; RunnerStarted = $false
            }
        }

        # DISPATCH-027: park the READY result until the operator's local publication decision
        # binds this exact READY (Publish-GitHubResidentReadyJob.ps1). No Runner/Finalizer here.
        $pub = Test-JobPostApprovalPublicationDecision -RepoRoot $RepoRoot -JobId $JobId `
            -ReportPath $ready.ReportPath -LiveSha ([string]$pre.LiveSha)
        if (-not [bool]$pub.Ok) {
            $curLife = [string](Get-JobIntakeRecProp $Rec 'lifecycle')
            $curRel = [string](Get-JobIntakeRecProp $Rec 'post_approval_report_rel')
            $curFp = [string](Get-JobIntakeRecProp $Rec 'post_approval_ready_fingerprint')
            $curWhy = [string](Get-JobIntakeRecProp $Rec 'post_approval_publication_reason')
            $changed = ($curLife -ne 'AWAITING_PUBLICATION_DECISION' -or $curRel -ne [string]$ready.ReportRel `
                    -or $curFp -ne [string]$pub.Fingerprint -or $curWhy -ne [string]$pub.Reason)
            if ($changed) {
                $parkedAt = [string](Get-JobIntakeRecProp $Rec 'post_approval_parked_at')
                if ([string]::IsNullOrWhiteSpace($parkedAt)) { $parkedAt = (Get-Date).ToString('o') }
                $delivFp = Get-JobPostApprovalDeliverableFingerprint -RepoRoot $RepoRoot `
                    -Paths @($allowForTree) -ReadyRel ([string]$ready.ReportRel)
                [void](Save-JobPostApprovalContinuationPatch -RepoRoot $RepoRoot -JobId $JobId -Rec $Rec -Patch @{
                        lifecycle                        = 'AWAITING_PUBLICATION_DECISION'
                        post_approval_report_rel         = [string]$ready.ReportRel
                        post_approval_ready_fingerprint  = [string]$pub.Fingerprint
                        post_approval_deliverable_fingerprint = $delivFp
                        post_approval_publication_reason = [string]$pub.Reason
                        post_approval_parked_at          = $parkedAt
                    })
                Write-Host ("POST_APPROVAL_PARKED job={0} reason={1} report={2}" -f $JobId, [string]$pub.Reason, [string]$ready.ReportRel)
                $autoDone = [pscustomobject]@{ Ok = $false }
                if ((Test-AgentTaskPublicationAuto -RepoRoot $RepoRoot -JobId $JobId) -and (Get-Command Invoke-FixedOperationAutoPublication -ErrorAction SilentlyContinue)) {
                    $autoDone = Invoke-FixedOperationAutoPublication -RepoRoot $RepoRoot -JobId $JobId `
                        -Fingerprint ([string]$pub.Fingerprint) -LiveSha ([string]$pre.LiveSha) `
                        -ReportRel ([string]$ready.ReportRel) -Auto $true
                }
                # DISPATCH-029 Change 3: park notice once on the transition only.
                Send-FixedOperationParkNotice -RepoRoot $RepoRoot -JobId $JobId `
                    -PublicationReason ([string]$pub.Reason) -Auto:([bool]$autoDone.Ok)
            }
            return [pscustomobject]@{
                Status = 'PARKED'; Reason = [string]$pub.Reason; JobId = $JobId
                Claimed = $changed; ActionTaken = $changed; RunnerStarted = $false
                ReportRel = [string]$ready.ReportRel; ReadyFingerprint = [string]$pub.Fingerprint
            }
        }

        if (Test-JobPostApprovalBool (Get-JobIntakeRecProp $Rec 'post_approval_runner_started') `
                -and -not (Test-JobPostApprovalBool (Get-JobIntakeRecProp $Rec 'post_approval_dry_run_ok'))) {
            # Prior DryRun failed — never Apply on replay.
            return [pscustomobject]@{
                Status = 'BLOCKED'; Reason = 'DRY_RUN_PREVIOUSLY_FAILED'; JobId = $JobId
                Claimed = $false; ActionTaken = $false; RunnerStarted = $false
            }
        }

        [void](Save-JobPostApprovalContinuationPatch -RepoRoot $RepoRoot -JobId $JobId -Rec $Rec -Patch @{
                lifecycle                    = 'FINALIZING'
                post_approval_runner_started = $true
                post_approval_report_rel     = [string]$ready.ReportRel
                post_approval_action_at      = (Get-Date).ToString('o')
            })

        $run = Invoke-JobPostApprovalReadyRunner -RepoRoot $RepoRoot -JobId $JobId -ReportPath $ready.ReportPath
        if (-not [bool]$run.DryOk) {
            [void](Save-JobPostApprovalContinuationPatch -RepoRoot $RepoRoot -JobId $JobId `
                    -Rec (Read-JobIntakeJobRecord -RepoRoot $RepoRoot -JobId $JobId) -Patch @{
                    post_approval_blocked      = $true
                    post_approval_block_reason = ('DRY_RUN_' + [string]$run.Reason)
                    post_approval_dry_run_ok   = $false
                })
            return [pscustomobject]@{
                Status = 'BLOCKED'; Reason = ('DRY_RUN_' + [string]$run.Reason); JobId = $JobId
                Claimed = $true; ActionTaken = $true; RunnerStarted = $true; ApplyInvoked = $false
            }
        }

        [void](Save-JobPostApprovalContinuationPatch -RepoRoot $RepoRoot -JobId $JobId `
                -Rec (Read-JobIntakeJobRecord -RepoRoot $RepoRoot -JobId $JobId) -Patch @{
                post_approval_dry_run_ok = $true
            })

        if (-not [bool]$run.Ok) {
            if (Test-JobPostApprovalDriftFamilyBlockReason -Reason ([string]$run.Reason)) {
                $waitList = New-Object System.Collections.Generic.List[string]
                if ($null -ne $run.PSObject.Properties['NonBenignPaths'] -and $null -ne $run.NonBenignPaths) {
                    $rawPaths = $run.NonBenignPaths
                    if ($rawPaths -is [string]) {
                        if (-not [string]::IsNullOrWhiteSpace($rawPaths)) { [void]$waitList.Add($rawPaths) }
                    }
                    else {
                        foreach ($rawPath in $rawPaths) {
                            $token = [string]$rawPath
                            if (-not [string]::IsNullOrWhiteSpace($token)) { [void]$waitList.Add($token) }
                        }
                    }
                }
                return (Complete-JobPostApprovalFinalizationWait -RepoRoot $RepoRoot -JobId $JobId `
                        -Rec (Read-JobIntakeJobRecord -RepoRoot $RepoRoot -JobId $JobId) `
                        -Reason ([string]$run.Reason) -Paths $waitList)
            }
            [void](Save-JobPostApprovalContinuationPatch -RepoRoot $RepoRoot -JobId $JobId `
                    -Rec (Read-JobIntakeJobRecord -RepoRoot $RepoRoot -JobId $JobId) -Patch @{
                    post_approval_blocked      = $true
                    post_approval_block_reason = ('APPLY_' + [string]$run.Reason)
                })
            return [pscustomobject]@{
                Status = 'BLOCKED'; Reason = ('APPLY_' + [string]$run.Reason); JobId = $JobId
                Claimed = $true; ActionTaken = $true; RunnerStarted = $true
                ApplyInvoked = [bool]$run.ApplyInvoked
            }
        }

        [void](Save-JobPostApprovalContinuationPatch -RepoRoot $RepoRoot -JobId $JobId `
                -Rec (Read-JobIntakeJobRecord -RepoRoot $RepoRoot -JobId $JobId) -Patch @{
                post_approval_runner_done = $true
                post_approval_commit      = [string]$run.Commit
                lifecycle                 = 'VERIFIED'
                post_approval_observe     = [string]$run.Result
            })

        return [pscustomobject]@{
            Status = 'VERIFIED'; Reason = [string]$run.Result; JobId = $JobId
            Claimed = $true; ActionTaken = $true; RunnerStarted = $true
            ApplyInvoked = [bool]$run.ApplyInvoked; Commit = [string]$run.Commit
        }
    }

    return [pscustomobject]@{
        Status = 'SKIP'; Reason = 'LIFECYCLE_NOT_ACTIONABLE'; JobId = $JobId
        Claimed = $false; ActionTaken = $false; RunnerStarted = $false
    }
}

function Invoke-JobPostApprovalContinuationCycle {
    param([string]$RepoRoot)

    Initialize-JobIntakeStore $RepoRoot | Out-Null
    $jobsDir = Join-Path (Get-JobIntakeRoot $RepoRoot) 'jobs'
    if (-not (Test-Path -LiteralPath $jobsDir)) {
        return [pscustomobject]@{
            Status = 'IDLE'; Reason = 'NO_JOBS'; JobId = ''
            Claimed = $false; ActionTaken = $false; Parked = 0; RunnerStarted = $false
        }
    }

    $observe = New-Object System.Collections.Generic.List[object]
    $actionable = New-Object System.Collections.Generic.List[object]
    $parked = 0

    $files = @(Get-ChildItem -LiteralPath $jobsDir -Filter '*.json' -File | Sort-Object Name)
    foreach ($f in $files) {
        $rec = Read-JobIntakeJsonFile $f.FullName
        if ($null -eq $rec) { continue }
        $jobId = Get-JobIntakeRecProp $rec 'job_id'
        $life = Get-JobIntakeRecProp $rec 'lifecycle'
        if ([string]::IsNullOrWhiteSpace($jobId)) { continue }
        if (Get-Command Test-SingleJobExecutionScopeAllowsJobId -ErrorAction SilentlyContinue) {
            $scopeId = Test-SingleJobExecutionScopeAllowsJobId -JobId $jobId
            if (-not $scopeId.Allowed) { continue }
        }

        # Historical terminals must not consume action budget (anti-starvation).
        if ($life -in @('COMPLETED', 'FAILED', 'BLOCKED', 'REJECTED', 'SKIPPED', 'DISCARDED', 'INTAKED',
                'AGENT_RUNNING', 'AGENT_DONE', 'VALIDATING', 'AWAITING_EXECUTION_APPROVAL')) {
            if ($life -in @('COMPLETED', 'FAILED', 'BLOCKED', 'REJECTED', 'SKIPPED', 'DISCARDED')) { $parked++ }
            continue
        }

        # DISPATCH-027: parked READY consumes no action budget until a publication decision exists.
        # DISPATCH-046: a fixed-operation park with an empty fingerprint completes once, in this scan.
        if ($life -eq 'AWAITING_PUBLICATION_DECISION') {
            $rec = Clear-JobPostApprovalDriftFamilyStickyBlock -RepoRoot $RepoRoot -JobId $jobId -Rec $rec
            $rec = Clear-JobPostApprovalStaleRunnerStickyBlock -RepoRoot $RepoRoot -JobId $jobId -Rec $rec
            $fpNow = [string](Get-JobIntakeRecProp $rec 'post_approval_ready_fingerprint')
            if ([string]::IsNullOrWhiteSpace($fpNow)) {
                $rec = Invoke-FixedOperationParkCompletion -RepoRoot $RepoRoot -JobId $jobId -Rec $rec
            }
            $blocked = Test-JobPostApprovalBool (Get-JobIntakeRecProp $rec 'post_approval_blocked')
            if ($blocked -or -not (Test-JobPostApprovalPublicationDecisionPresent -RepoRoot $RepoRoot -JobId $jobId)) {
                $parked++
                continue
            }
            [void]$actionable.Add([pscustomobject]@{ JobId = $jobId; Rec = $rec; Kind = 'publish' })
            continue
        }

        if ($life -eq 'VERIFIED') {
            $parked++
            continue
        }

        if ($life -in @('APPROVED', 'FINALIZING')) {
            $rec = Clear-JobPostApprovalDriftFamilyStickyBlock -RepoRoot $RepoRoot -JobId $jobId -Rec $rec
            $rec = Clear-JobPostApprovalStaleRunnerStickyBlock -RepoRoot $RepoRoot -JobId $jobId -Rec $rec
            # DISPATCH-024: same cadence as drift-family clear — re-run dry run for eligible
            # FINALIZING + DRY_RUN_* sticky blocks (may finalize in this pass).
            $rec = Invoke-JobPostApprovalDryRunFamilyReevaluate -RepoRoot $RepoRoot -JobId $jobId -Rec $rec
            $life = Get-JobIntakeRecProp $rec 'lifecycle'
            $started = Test-JobPostApprovalBool (Get-JobIntakeRecProp $rec 'post_approval_runner_started')
            $done = Test-JobPostApprovalBool (Get-JobIntakeRecProp $rec 'post_approval_runner_done')
            $blocked = Test-JobPostApprovalBool (Get-JobIntakeRecProp $rec 'post_approval_blocked')
            if ($blocked) { $parked++; continue }
            if ($done -or $life -eq 'VERIFIED') { $parked++; continue }
            if ($started -or $life -eq 'FINALIZING') {
                [void]$observe.Add([pscustomobject]@{ JobId = $jobId; Rec = $rec; Kind = 'observe' })
            }
            elseif ($life -eq 'APPROVED') {
                [void]$actionable.Add([pscustomobject]@{ JobId = $jobId; Rec = $rec; Kind = 'start' })
            }
            else { $parked++ }
            continue
        }

        if ($life -eq 'AWAITING_APPROVAL') {
            $rec = Clear-JobPostApprovalDriftFamilyStickyBlock -RepoRoot $RepoRoot -JobId $jobId -Rec $rec
            $rec = Clear-JobPostApprovalStaleRunnerStickyBlock -RepoRoot $RepoRoot -JobId $jobId -Rec $rec
            $blocked = Test-JobPostApprovalBool (Get-JobIntakeRecProp $rec 'post_approval_blocked')
            if ($blocked) { $parked++; continue }
            [void]$actionable.Add([pscustomobject]@{ JobId = $jobId; Rec = $rec; Kind = 'await' })
            continue
        }

        if ($life -eq 'FIXED_OPERATION_PENDING') {
            [void]$actionable.Add([pscustomobject]@{ JobId = $jobId; Rec = $rec; Kind = 'fixed_operation' })
            continue
        }
        if ($life -eq 'EXTERNAL_WORKSPACE_PENDING') {
            [void]$actionable.Add([pscustomobject]@{ JobId = $jobId; Rec = $rec; Kind = 'external_workspace' })
            continue
        }
        if ($life -eq 'EXTERNAL_SCRIPT_PENDING') {
            [void]$actionable.Add([pscustomobject]@{ JobId = $jobId; Rec = $rec; Kind = 'external_script' })
            continue
        }

        $parked++
    }

    $last = [pscustomobject]@{
        Status = 'IDLE'; Reason = 'NO_CANDIDATE'; JobId = ''
        Claimed = $false; ActionTaken = $false; Parked = $parked; RunnerStarted = $false
    }

    # Observe in-flight first (cheap, no new Apply) — does not starve new approvals.
    $observeArr = @($observe.ToArray())
    foreach ($o in $observeArr) {
        $r = Invoke-JobPostApprovalContinuationForJob -RepoRoot $RepoRoot -JobId ([string]$o.JobId) -Rec $o.Rec
        if ([bool]$r.ActionTaken -or [bool]$r.Claimed) {
            $last = [pscustomobject]@{
                Status = [string]$r.Status; Reason = [string]$r.Reason; JobId = [string]$r.JobId
                Claimed = [bool]$r.Claimed; ActionTaken = [bool]$r.ActionTaken
                Parked = $parked; RunnerStarted = [bool]$r.RunnerStarted
            }
        }
    }

    # At most one mutating start per cycle among actionable AWAITING/APPROVED.
    $actionArr = @($actionable.ToArray())
    foreach ($a in $actionArr) {
        $fresh = Read-JobIntakeJobRecord -RepoRoot $RepoRoot -JobId ([string]$a.JobId)
        if ($null -eq $fresh) { continue }
        $r = Invoke-JobPostApprovalContinuationForJob -RepoRoot $RepoRoot -JobId ([string]$a.JobId) -Rec $fresh
        if ($r.Status -in @('SKIP', 'WAITING') -and -not [bool]$r.Claimed) {
            $parked++
            $last = [pscustomobject]@{
                Status = [string]$r.Status; Reason = [string]$r.Reason; JobId = [string]$r.JobId
                Claimed = $false; ActionTaken = $false; Parked = $parked; RunnerStarted = $false
            }
            continue
        }
        $last = [pscustomobject]@{
            Status = [string]$r.Status; Reason = [string]$r.Reason; JobId = [string]$r.JobId
            Claimed = [bool]$r.Claimed; ActionTaken = [bool]$r.ActionTaken
            Parked = $parked; RunnerStarted = [bool]$r.RunnerStarted
        }
        if ([bool]$r.ActionTaken -or [bool]$r.Claimed -or [bool]$r.RunnerStarted) {
            break
        }
    }

    if ($last.Status -eq 'IDLE' -and $parked -gt 0 -and $actionArr.Count -eq 0 -and $observeArr.Count -eq 0) {
        $last = [pscustomobject]@{
            Status = 'IDLE'; Reason = 'PARKED_ONLY'; JobId = ''
            Claimed = $false; ActionTaken = $false; Parked = $parked; RunnerStarted = $false
        }
    }
    return $last
}

function Get-FixedOperationPorcelainPaths([string]$RepoRoot) {
    if (-not (Get-Command Invoke-FinalizerGit -ErrorAction SilentlyContinue)) { return $null }
    $st = Invoke-FinalizerGit -RepoRoot $RepoRoot -GitArgs @('status', '--porcelain', '-uall')
    if ($st.ExitCode -ne 0) { return $null }
    $paths = New-Object System.Collections.Generic.List[string]
    foreach ($line in ([string]$st.Text -split "`n")) {
        $l = $line.TrimEnd("`r")
        if ([string]::IsNullOrWhiteSpace($l) -or $l.Length -lt 4) { continue }
        $rel = $l.Substring(3).Trim().Trim('"').Replace('\', '/')
        if (-not [string]::IsNullOrWhiteSpace($rel)) { [void]$paths.Add($rel) }
    }
    return ,([string[]]$paths.ToArray())
}

function Get-FixedOperationRecordChangedPaths($Rec) {
    $raw = $null
    if ($null -ne $Rec) {
        if ($Rec -is [System.Collections.IDictionary]) {
            if ($Rec.Contains('changed_paths')) { $raw = $Rec['changed_paths'] }
        }
        elseif ($null -ne $Rec.PSObject.Properties['changed_paths']) {
            $raw = $Rec.changed_paths
        }
    }
    $list = New-Object System.Collections.Generic.List[string]
    if ($null -eq $raw) { return ,([string[]]@()) }
    if ($raw -is [string]) {
        $s = ([string]$raw).Trim()
        if (-not [string]::IsNullOrWhiteSpace($s)) { [void]$list.Add($s) }
        return ,([string[]]$list.ToArray())
    }
    foreach ($item in @($raw)) {
        if ($null -eq $item) { continue }
        $s = ([string]$item).Trim()
        if (-not [string]::IsNullOrWhiteSpace($s)) { [void]$list.Add($s) }
    }
    return ,([string[]]$list.ToArray())
}

function Test-FixedOperationPorcelainSet([string]$RepoRoot, [string[]]$Expected) {
    $actual = Get-FixedOperationPorcelainPaths $RepoRoot
    if ($null -eq $actual) { return $false }
    $a = @($actual | ForEach-Object { ([string]$_).Replace('\', '/').Trim() } | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
    $e = @($Expected | ForEach-Object { ([string]$_).Replace('\', '/').Trim() } | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
    if ($a.Count -ne $e.Count) { return $false }
    foreach ($p in $e) {
        $hit = $false
        foreach ($q in $a) {
            if ($q -eq $p) { $hit = $true; break }
        }
        if (-not $hit) { return $false }
    }
    return $true
}

function Remove-FixedOperationFiles([string[]]$Paths) {
    foreach ($p in @($Paths)) {
        $full = [string]$p
        if ([string]::IsNullOrWhiteSpace($full)) { continue }
        if (Test-Path -LiteralPath $full) {
            Remove-Item -LiteralPath $full -Force -ErrorAction SilentlyContinue
        }
    }
}

function Send-FixedOperationParkNotice {
    param([string]$RepoRoot, [string]$JobId, [string]$PublicationReason, [switch]$Auto)
    if ($Auto) {
        $parkDetail = 'Work finished; publishing automatically.'
    }
    else {
        $parkDetail = ('Work finished; results parked. Next: local publish or discard ({0}).' -f $PublicationReason)
        try {
            $held = Get-JobPostApprovalPaperPublication -RepoRoot $RepoRoot -JobId $JobId
            if ([string]$held.State -eq 'hold') {
                $parkDetail = 'Work finished; results parked by the paper (publication: hold).'
            }
        }
        catch { }
    }
    try {
        if (Get-Command Send-GitHubResidentDispatchLifecycleNotice -ErrorAction SilentlyContinue) {
            [void](Send-GitHubResidentDispatchLifecycleNotice -RepoRoot $RepoRoot -Kind 'COMPLETED' `
                    -JobId $JobId -Detail $parkDetail `
                    -CaptureName ('park-notice-{0}.capture.json' -f $JobId) `
                    -LogTag 'PARK_NOTICE')
            if (-not $Auto -and (Get-Command Send-PublicationReleaseOffer -ErrorAction SilentlyContinue)) {
                [void](Send-PublicationReleaseOffer -RepoRoot $RepoRoot -JobId $JobId)
            }
        }
        elseif (Get-Command Invoke-JobIntakeLifecycleNotify -ErrorAction SilentlyContinue) {
            $prevCap = $script:JobIntakeNotifyCaptureDir
            $prevDry = $script:JobIntakeNotifyDryRun
            try {
                $capDir = Join-Path $RepoRoot '.pipeline-local\github-resident-dispatch'
                if (-not (Test-Path -LiteralPath $capDir)) {
                    New-Item -ItemType Directory -Force -Path $capDir | Out-Null
                }
                $script:JobIntakeNotifyCaptureDir = $capDir
                if ([string]$env:RESIDENT_DISPATCH_LIFECYCLE_NOTIFY_DRY_RUN -eq '1') {
                    $script:JobIntakeNotifyDryRun = $true
                }
                [void](Invoke-JobIntakeLifecycleNotify -RepoRoot $RepoRoot -JobId $JobId -Kind 'COMPLETED' `
                        -Stage 'parked' -Detail $parkDetail)
            }
            finally {
                $script:JobIntakeNotifyCaptureDir = $prevCap
                $script:JobIntakeNotifyDryRun = $prevDry
            }
        }
    }
    catch { }
}

function Get-JobPostApprovalPaperPublication {
    <# DISPATCH-076. Publication state of the live paper, for any type. #>
    param([string]$RepoRoot, [string]$JobId)
    $none = [pscustomobject]@{ Ok = $false; Reason = ''; Auto = $false; State = '' }
    if (-not (Get-Command Get-LiveJobInboxSha256 -ErrorAction SilentlyContinue)) { return $none }
    if (-not (Get-Command Get-JobIntakeFrontMatterMap -ErrorAction SilentlyContinue)) { return $none }
    if (-not (Get-Command Test-DispatchPublicationField -ErrorAction SilentlyContinue)) { return $none }
    $live = Get-LiveJobInboxSha256 -RepoRoot $RepoRoot -JobId $JobId
    if (-not $live.Ok) { return $none }
    $full = Join-Path $RepoRoot (($live.Path -replace '/', '\'))
    if (-not (Test-Path -LiteralPath $full)) { return $none }
    $fm = Get-JobIntakeFrontMatterMap ([System.IO.File]::ReadAllText($full))
    $map = @{}
    if ($null -ne $fm.Map) {
        foreach ($k in @($fm.Map.Keys)) { $map[[string]$k] = $fm.Map[$k] }
    }
    return (Test-DispatchPublicationField -Map $map)
}

function Test-AgentTaskPublicationAuto {
    <# DISPATCH-076. Auto unless the live paper declares hold or an invalid value. Any type. #>
    param([string]$RepoRoot, [string]$JobId)
    $paper = Get-JobPostApprovalPaperPublication -RepoRoot $RepoRoot -JobId $JobId
    return ([string]$paper.State -eq 'auto')
}

function Resolve-FixedOperationParkPaper {
    param([string]$RepoRoot, [string]$JobId)
    if (-not (Get-Command Test-FixedOperationIntake -ErrorAction SilentlyContinue)) {
        return [pscustomobject]@{ Ok = $false; Reason = 'OP_CATALOG_HELPER_MISSING'; LiveSha = '' }
    }
    if (-not (Get-Command Get-LiveJobInboxSha256 -ErrorAction SilentlyContinue)) {
        return [pscustomobject]@{ Ok = $false; Reason = 'LIVE_HASH_HELPER_MISSING'; LiveSha = '' }
    }
    $live = Get-LiveJobInboxSha256 -RepoRoot $RepoRoot -JobId $JobId
    if (-not $live.Ok) {
        return [pscustomobject]@{ Ok = $false; Reason = [string]$live.Reason; LiveSha = '' }
    }
    $full = Join-Path $RepoRoot (($live.Path -replace '/', '\'))
    $paperText = Get-Content -LiteralPath $full -Raw -Encoding UTF8
    $fm = Get-JobIntakeFrontMatterMap $paperText
    $map = @{}
    foreach ($k in @($fm.Map.Keys)) { $map[$k] = $fm.Map[$k] }
    $intake = Test-FixedOperationIntake -Map $map -RepoRoot $RepoRoot
    if ($intake.Ok) {
        return [pscustomobject]@{ Ok = $true; Reason = ''; LiveSha = [string]$live.Sha256; PublicationAuto = [bool]$intake.PublicationAuto }
    }
    # A parked deliverable trips the new-file guard before the catalog check. Finish that check
    # without treating the existing report as an invalid paper. Intake itself is unchanged.
    if ([string]$intake.Reason -ne 'OP_REPORT_EXISTS') {
        return [pscustomobject]@{ Ok = $false; Reason = [string]$intake.Reason; LiveSha = [string]$live.Sha256 }
    }
    $paperOnly = Test-FixedOperationPaperFields -Map $map -RepoRoot ''
    if (-not $paperOnly.Ok) {
        return [pscustomobject]@{ Ok = $false; Reason = [string]$paperOnly.Reason; LiveSha = [string]$live.Sha256 }
    }
    $cat = Read-FixedOperationCatalog -RepoRoot $RepoRoot
    if (-not $cat.Ok) {
        return [pscustomobject]@{ Ok = $false; Reason = [string]$cat.Reason; LiveSha = [string]$live.Sha256 }
    }
    if (-not $cat.Entries.ContainsKey([string]$paperOnly.Operation)) {
        return [pscustomobject]@{ Ok = $false; Reason = 'OP_NOT_REGISTERED'; LiveSha = [string]$live.Sha256 }
    }
    $argChk = Test-FixedOperationArgsObject -ArgMap $paperOnly.Args -Entry $cat.Entries[[string]$paperOnly.Operation]
    if (-not $argChk.Ok) {
        return [pscustomobject]@{ Ok = $false; Reason = [string]$argChk.Reason; LiveSha = [string]$live.Sha256 }
    }
    return [pscustomobject]@{ Ok = $true; Reason = ''; LiveSha = [string]$live.Sha256; PublicationAuto = [bool]$paperOnly.PublicationAuto }
}

function Get-FixedOperationPublicationPaper {
    param([string]$RepoRoot, [string]$JobId)
    if (-not (Get-Command Get-LiveJobInboxSha256 -ErrorAction SilentlyContinue)) {
        return [pscustomobject]@{ Ok = $false; Reason = 'LIVE_HASH_HELPER_MISSING'; LiveSha = ''; Type = ''; Map = $null; IsFixed = $false }
    }
    $live = Get-LiveJobInboxSha256 -RepoRoot $RepoRoot -JobId $JobId
    if (-not $live.Ok) {
        return [pscustomobject]@{ Ok = $false; Reason = [string]$live.Reason; LiveSha = ''; Type = ''; Map = $null; IsFixed = $false }
    }
    $full = Join-Path $RepoRoot (($live.Path -replace '/', '\'))
    $paperText = Get-Content -LiteralPath $full -Raw -Encoding UTF8
    $fm = Get-JobIntakeFrontMatterMap $paperText
    $map = @{}
    foreach ($k in @($fm.Map.Keys)) { $map[$k] = $fm.Map[$k] }
    $type = ''
    if ($map.ContainsKey('type')) { $type = [string]$map['type'] }
    $isFixed = ($type -eq 'fixed_operation_poc')
    return [pscustomobject]@{
        Ok = $true; Reason = ''; LiveSha = [string]$live.Sha256; Type = $type; Map = $map; IsFixed = $isFixed
    }
}

function Test-FixedOperationPublicationCandidate {
    param([string]$RepoRoot, [string]$JobId)
    $paper = Get-FixedOperationPublicationPaper -RepoRoot $RepoRoot -JobId $JobId
    if (-not $paper.Ok) { return $false }
    return [bool]$paper.IsFixed
}

function Get-FixedOperationPaperAllowPaths($Map) {
    $raw = ''
    if ($null -ne $Map -and $Map.ContainsKey('intake_allow_paths')) { $raw = [string]$Map['intake_allow_paths'] }
    $list = New-Object System.Collections.Generic.List[string]
    foreach ($p in @(([string]$raw) -split ',')) {
        $t = ([string]$p).Trim()
        if (-not [string]::IsNullOrWhiteSpace($t)) { [void]$list.Add($t) }
    }
    return ,([string[]]$list.ToArray())
}

function Get-FixedOperationRecordPathList($Rec, [string]$Name) {
    $raw = $null
    if ($null -ne $Rec) {
        if ($Rec -is [System.Collections.IDictionary]) {
            if ($Rec.Contains($Name)) { $raw = $Rec[$Name] }
        }
        elseif ($null -ne $Rec.PSObject.Properties[$Name]) {
            $raw = $Rec.$Name
        }
    }
    $list = New-Object System.Collections.Generic.List[string]
    if ($null -eq $raw) { return ,([string[]]@()) }
    if ($raw -is [string]) {
        $s = ([string]$raw).Trim()
        if (-not [string]::IsNullOrWhiteSpace($s)) { [void]$list.Add($s) }
        return ,([string[]]$list.ToArray())
    }
    foreach ($item in @($raw)) {
        if ($null -eq $item) { continue }
        $s = ([string]$item).Trim()
        if (-not [string]::IsNullOrWhiteSpace($s)) { [void]$list.Add($s) }
    }
    return ,([string[]]$list.ToArray())
}

function Test-FixedOperationPathInsideAllow {
    param([string]$Rel, [string[]]$AllowPaths)
    $t = ($Rel -replace '\\', '/').Trim().TrimStart('/')
    if ([string]::IsNullOrWhiteSpace($t)) { return $false }
    if ($t -match '\.\.|^[a-zA-Z]:' -or $t.StartsWith('/')) { return $false }
    foreach ($a in @($AllowPaths)) {
        $ap = ([string]$a -replace '\\', '/').Trim().TrimStart('/')
        if ([string]::IsNullOrWhiteSpace($ap)) { continue }
        if ($t -eq $ap -or $t.StartsWith($ap.TrimEnd('/') + '/')) { return $true }
    }
    return $false
}

function Test-FixedOperationPublicationPreconditions {
    <#
      DISPATCH-047. Parked fixed-operation publication readiness.
      Generic and editor jobs keep Test-JobPostApprovalPreconditions.
      On success the return shape matches that function so the runner gate is shared.
    #>
    param([string]$RepoRoot, [string]$JobId, $Rec)
    $fail = {
        param([string]$Reason)
        return [pscustomobject]@{
            Ok = $false; Reason = $Reason; LiveSha = ''; AllowPaths = @(); ExpectedBaseSha = ''
            CanonicalTip = ''; ChangedPaths = @(); ApprovalUsed = $false; Lifecycle = ''
        }
    }
    $paper = Get-FixedOperationPublicationPaper -RepoRoot $RepoRoot -JobId $JobId
    if (-not $paper.Ok) { return (& $fail ([string]$paper.Reason)) }
    $resolved = Resolve-FixedOperationParkPaper -RepoRoot $RepoRoot -JobId $JobId
    if (-not $resolved.Ok) { return (& $fail ([string]$resolved.Reason)) }
    $liveSha = [string]$paper.LiveSha
    $booked = [string](Get-JobIntakeRecProp $Rec 'content_sha256')
    if ($booked.Trim().ToLowerInvariant() -ne $liveSha.Trim().ToLowerInvariant()) {
        return (& $fail 'INTAKE_HASH_MISMATCH')
    }
    $auth = Test-JobPostApprovalTrustedApproved -RepoRoot $RepoRoot -JobId $JobId -LiveSha $liveSha
    if (-not $auth.Ok) { return (& $fail ([string]$auth.Reason)) }
    $opStatus = [string](Get-JobIntakeRecProp $Rec 'operation_status')
    if ($opStatus -cne 'ok') {
        return (& $fail ('OPERATION_STATUS_NOT_OK:' + $opStatus))
    }
    $recordedFp = [string](Get-JobIntakeRecProp $Rec 'post_approval_ready_fingerprint')
    if ([string]::IsNullOrWhiteSpace($recordedFp)) { return (& $fail 'READY_FINGERPRINT_MISSING') }
    $reportRel = [string](Get-JobIntakeRecProp $Rec 'post_approval_report_rel')
    $preferred = Get-JobPostApprovalReadyReportRel -JobId $JobId
    if ((Get-JobPostApprovalNormalizedRel $reportRel).ToLowerInvariant() -ne (Get-JobPostApprovalNormalizedRel $preferred).ToLowerInvariant()) {
        return (& $fail 'READY_FINGERPRINT_MISMATCH')
    }
    $reportFull = Join-Path $RepoRoot ($reportRel -replace '/', '\')
    $fpNow = Get-JobPostApprovalReadyFingerprint -RepoRoot $RepoRoot -JobId $JobId -ReportPath $reportFull
    if (-not $fpNow.Ok) { return (& $fail ([string]$fpNow.Reason)) }
    if ($fpNow.Fingerprint.Trim().ToLowerInvariant() -ne $recordedFp.Trim().ToLowerInvariant()) {
        return (& $fail 'READY_FINGERPRINT_MISMATCH')
    }
    $allow = New-Object System.Collections.Generic.List[string]
    $seenAllow = @{}
    $recordAllow = @((Get-FixedOperationRecordPathList $Rec 'approval_finalize_allow_paths') + (Get-FixedOperationRecordPathList $Rec 'allow_paths'))
    if (@($recordAllow).Count -eq 0) { $recordAllow = Get-FixedOperationPaperAllowPaths $paper.Map }
    foreach ($p in @($recordAllow + @($preferred))) {
        $n = Get-JobPostApprovalNormalizedRel $p
        if ([string]::IsNullOrWhiteSpace($n)) { continue }
        $k = $n.ToLowerInvariant()
        if ($seenAllow.ContainsKey($k)) { continue }
        $seenAllow[$k] = $true
        [void]$allow.Add($n)
    }
    $changed = Get-FixedOperationRecordChangedPaths $Rec
    foreach ($c in @($changed)) {
        if (-not (Test-FixedOperationPathInsideAllow -Rel $c -AllowPaths @($allow.ToArray()))) {
            return (& $fail 'SCOPE_VIOLATION')
        }
    }
    $expectedBind = Resolve-JobPostApprovalContinuationExpectedRepo -RepoRoot $RepoRoot
    if (-not $expectedBind.Ok) { return (& $fail ('BINDING_' + [string]$expectedBind.Reason)) }
    $readyText = Get-Content -LiteralPath $reportFull -Raw -Encoding UTF8
    $parsed = Parse-ReadyForFinalizeReport -ReportText $readyText -ExpectedJobId $JobId `
        -ExpectedWorkspace $RepoRoot -ExpectedRepo ([string]$expectedBind.Repo)
    if (-not $parsed.Ok) { return (& $fail ('READY_' + [string]$parsed.Reason)) }
    $expectedBase = ''
    if ($null -ne $parsed.Data -and $null -ne $parsed.Data['expected_base_sha']) {
        $expectedBase = [string]$parsed.Data['expected_base_sha']
    }
    if ([string]::IsNullOrWhiteSpace($expectedBase)) { return (& $fail 'EXPECTED_BASE_MISSING') }
    $canon = Get-JobPostApprovalCanonicalPublicationTipSha -RepoRoot $RepoRoot
    if (-not $canon.Ok) { return (& $fail ([string]$canon.Reason)) }
    $tipSha = $canon.Sha.Trim().ToLowerInvariant()
    $baseSha = $expectedBase.Trim().ToLowerInvariant()
    if ($tipSha -ne $baseSha) {
        # DISPATCH-048: the finalizer's install-only rule is the early gate.
        # ExpectedBaseSha stays the READY value. A refusal stays BASE_SHA_DRIFT (wait).
        $drift = $null
        if (Get-Command Test-FinalizerInstallOnlyBaseDrift -ErrorAction SilentlyContinue) {
            $drift = Test-FinalizerInstallOnlyBaseDrift -RepoRoot $RepoRoot `
                -ExpectedBaseSha $baseSha -TipSha $tipSha -CanonicalTipSha $tipSha
        }
        $accepted = ($null -ne $drift -and [bool]$drift.Ok -and [bool]$drift.Accepted)
        if (-not $accepted) {
            $paths = @()
            if ($null -ne $drift -and $null -ne $drift.PSObject.Properties['NonBenignPaths']) {
                $paths = @($drift.NonBenignPaths)
            }
            return [pscustomobject]@{
                Ok = $false; Reason = 'BASE_SHA_DRIFT'; LiveSha = ''; AllowPaths = @(); ExpectedBaseSha = ''
                CanonicalTip = ''; ChangedPaths = @(); ApprovalUsed = $false; Lifecycle = ''
                NonBenignPaths = @($paths)
            }
        }
    }
    $life = [string](Get-JobIntakeRecProp $Rec 'lifecycle')
    return [pscustomobject]@{
        Ok = $true; Reason = ''; LiveSha = $liveSha
        AllowPaths = @($allow.ToArray())
        ExpectedBaseSha = $expectedBase.Trim().ToLowerInvariant()
        CanonicalTip = [string]$canon.Sha
        ChangedPaths = @($changed)
        ApprovalUsed = [bool]$auth.Used
        Lifecycle = $life
    }
}

function Invoke-FixedOperationReadyHandoff {
    param([string]$RepoRoot, [string]$JobId, [string[]]$AllowPaths, [string]$LiveSha)
    $head = ''
    if (Get-Command Get-FinalizerHeadSha -ErrorAction SilentlyContinue) {
        $head = [string](Get-FinalizerHeadSha -RepoRoot $RepoRoot)
    }
    if ([string]::IsNullOrWhiteSpace($head)) {
        return [pscustomobject]@{
            Ok = $false; Reason = 'EXPECTED_BASE_MISSING'; ReportRel = ''; ReportPath = ''
            Created = $false; Fingerprint = ''; PublicationReason = ''
        }
    }
    $ready = Ensure-JobPostApprovalReadyReport -RepoRoot $RepoRoot -JobId $JobId `
        -AllowPaths $AllowPaths -ExpectedBaseSha $head
    if (-not [bool]$ready.Ok) {
        return [pscustomobject]@{
            Ok = $false; Reason = [string]$ready.Reason; ReportRel = [string]$ready.ReportRel
            ReportPath = [string]$ready.ReportPath; Created = [bool]$ready.Created
            Fingerprint = ''; PublicationReason = ''
        }
    }
    $pub = Test-JobPostApprovalPublicationDecision -RepoRoot $RepoRoot -JobId $JobId `
        -ReportPath ([string]$ready.ReportPath) -LiveSha $LiveSha
    $fp = [string]$pub.Fingerprint
    $why = [string]$pub.Reason
    if ([string]::IsNullOrWhiteSpace($fp)) {
        $reason = $why
        if ([string]::IsNullOrWhiteSpace($reason)) { $reason = 'READY_FINGERPRINT_MISSING' }
        return [pscustomobject]@{
            Ok = $false; Reason = $reason; ReportRel = [string]$ready.ReportRel
            ReportPath = [string]$ready.ReportPath; Created = [bool]$ready.Created
            Fingerprint = ''; PublicationReason = $why
        }
    }
    return [pscustomobject]@{
        Ok = $true; Reason = $why; ReportRel = [string]$ready.ReportRel
        ReportPath = [string]$ready.ReportPath; Created = [bool]$ready.Created
        Fingerprint = $fp; PublicationReason = $why
    }
}

function Write-FixedOperationAutoPublicationSkip([string]$RepoRoot, [string]$JobId, [string]$Reason) {
    $line = ('AUTO_PUBLICATION_SKIPPED job={0} reason={1}' -f $JobId, $Reason)
    Write-Host $line
    if (Get-Command Write-GitHubResidentDispatchLog -ErrorAction SilentlyContinue) {
        Write-GitHubResidentDispatchLog -RepoRoot $RepoRoot -Message $line
    }
}

function Invoke-FixedOperationAutoPublication {
    param(
        [string]$RepoRoot,
        [string]$JobId,
        [string]$Fingerprint,
        [string]$LiveSha,
        [string]$ReportRel,
        [bool]$Auto
    )
    if (-not $Auto) {
        return [pscustomobject]@{ Ok = $false; Auto = $false; Reason = '' }
    }
    $drop = {
        if (Get-Command Remove-PublicationDecisionRecord -ErrorAction SilentlyContinue) {
            Remove-PublicationDecisionRecord -RepoRoot $RepoRoot -JobId $JobId
        }
    }
    if ([string]::IsNullOrWhiteSpace($Fingerprint)) {
        & $drop
        Write-FixedOperationAutoPublicationSkip -RepoRoot $RepoRoot -JobId $JobId -Reason 'FINGERPRINT_EMPTY'
        return [pscustomobject]@{ Ok = $false; Auto = $false; Reason = 'FINGERPRINT_EMPTY' }
    }
    if (-not (Get-Command Write-PublicationDecisionRecord -ErrorAction SilentlyContinue) -or -not (Get-Command Test-PublicationDecisionAuthorization -ErrorAction SilentlyContinue)) {
        & $drop
        Write-FixedOperationAutoPublicationSkip -RepoRoot $RepoRoot -JobId $JobId -Reason 'DECISION_HELPER_MISSING'
        return [pscustomobject]@{ Ok = $false; Auto = $false; Reason = 'DECISION_HELPER_MISSING' }
    }
    try {
        $null = Write-PublicationDecisionRecord -RepoRoot $RepoRoot -JobId $JobId -ReadyFingerprint $Fingerprint `
            -JobSha256 $LiveSha -ReportRel $ReportRel -DecisionSource 'auto'
    }
    catch {
        & $drop
        Write-FixedOperationAutoPublicationSkip -RepoRoot $RepoRoot -JobId $JobId -Reason 'WRITE_FAILED'
        return [pscustomobject]@{ Ok = $false; Auto = $false; Reason = 'WRITE_FAILED' }
    }
    $auth = Test-PublicationDecisionAuthorization -RepoRoot $RepoRoot -JobId $JobId `
        -ReadyFingerprint $Fingerprint -LiveJobSha256 $LiveSha
    if (-not [bool]$auth.Ok) {
        & $drop
        Write-FixedOperationAutoPublicationSkip -RepoRoot $RepoRoot -JobId $JobId -Reason ([string]$auth.Reason)
        return [pscustomobject]@{ Ok = $false; Auto = $false; Reason = [string]$auth.Reason }
    }
    return [pscustomobject]@{ Ok = $true; Auto = $true; Reason = '' }
}

function Write-FixedOperationParkSkip([string]$RepoRoot, [string]$JobId, [string]$Detail) {
    $line = ('PARK_COMPLETION_SKIPPED job={0} detail={1}' -f $JobId, $Detail)
    Write-Host $line
    if (Get-Command Write-GitHubResidentDispatchLog -ErrorAction SilentlyContinue) {
        Write-GitHubResidentDispatchLog -RepoRoot $RepoRoot -Message $line
    }
}

function Invoke-FixedOperationParkCompletion {
    param([string]$RepoRoot, [string]$JobId, $Rec)
    $fp = [string](Get-JobIntakeRecProp $Rec 'post_approval_ready_fingerprint')
    if (-not [string]::IsNullOrWhiteSpace($fp)) { return $Rec }
    $paper = Resolve-FixedOperationParkPaper -RepoRoot $RepoRoot -JobId $JobId
    if (-not $paper.Ok) { return $Rec }
    $paths = Get-FixedOperationRecordChangedPaths $Rec
    $deliverable = ''
    if ($paths.Count -ge 1) { $deliverable = [string]$paths[0] }
    $readyRel = Get-JobPostApprovalReadyReportRel -JobId $JobId
    $readyFull = Join-Path $RepoRoot ($readyRel -replace '/', '\')
    $deliverableFull = ''
    if (-not [string]::IsNullOrWhiteSpace($deliverable)) {
        $deliverableFull = Join-Path $RepoRoot ($deliverable -replace '/', '\')
    }
    $readyPresent = (Test-Path -LiteralPath $readyFull)
    if ([string]::IsNullOrWhiteSpace($deliverable) -or -not (Test-Path -LiteralPath $deliverableFull)) {
        Write-FixedOperationParkSkip -RepoRoot $RepoRoot -JobId $JobId -Detail 'DELIVERABLE_MISSING'
        return $Rec
    }
    $expect = New-Object System.Collections.Generic.List[string]
    [void]$expect.Add($deliverable)
    if ($readyPresent) { [void]$expect.Add($readyRel) }
    if (-not (Test-FixedOperationPorcelainSet -RepoRoot $RepoRoot -Expected @($expect.ToArray()))) {
        Write-FixedOperationParkSkip -RepoRoot $RepoRoot -JobId $JobId -Detail 'PORCELAIN'
        return $Rec
    }
    $handoff = Invoke-FixedOperationReadyHandoff -RepoRoot $RepoRoot -JobId $JobId `
        -AllowPaths @($paths) -LiveSha ([string]$paper.LiveSha)
    if (-not $handoff.Ok) {
        if ([bool]$handoff.Created -and -not $readyPresent) {
            Remove-FixedOperationFiles @([string]$handoff.ReportPath)
        }
        Write-FixedOperationParkSkip -RepoRoot $RepoRoot -JobId $JobId -Detail ([string]$handoff.Reason)
        return $Rec
    }
    $parkedAt = [string](Get-JobIntakeRecProp $Rec 'post_approval_parked_at')
    $delivFp = Get-JobPostApprovalDeliverableFingerprint -RepoRoot $RepoRoot -Paths @($paths) -ReadyRel ([string]$handoff.ReportRel)
    try {
        [void](Save-JobPostApprovalContinuationPatch -RepoRoot $RepoRoot -JobId $JobId -Rec $Rec -Patch @{
                lifecycle                        = 'AWAITING_PUBLICATION_DECISION'
                post_approval_report_rel         = [string]$handoff.ReportRel
                post_approval_ready_fingerprint  = [string]$handoff.Fingerprint
                post_approval_deliverable_fingerprint = $delivFp
                post_approval_publication_reason = [string]$handoff.PublicationReason
                post_approval_parked_at          = $parkedAt
            })
    }
    catch {
        if ([bool]$handoff.Created -and -not $readyPresent) {
            Remove-FixedOperationFiles @([string]$handoff.ReportPath)
        }
        Write-FixedOperationParkSkip -RepoRoot $RepoRoot -JobId $JobId -Detail 'PATCH_FAILED'
        return $Rec
    }
    $autoDone = Invoke-FixedOperationAutoPublication -RepoRoot $RepoRoot -JobId $JobId `
        -Fingerprint ([string]$handoff.Fingerprint) -LiveSha ([string]$paper.LiveSha) `
        -ReportRel ([string]$handoff.ReportRel) -Auto ([bool]$paper.PublicationAuto)
    Send-FixedOperationParkNotice -RepoRoot $RepoRoot -JobId $JobId `
        -PublicationReason ([string]$handoff.PublicationReason) -Auto:([bool]$autoDone.Ok)
    $fresh = Read-JobIntakeJobRecord -RepoRoot $RepoRoot -JobId $JobId
    if ($null -eq $fresh) { return $Rec }
    return $fresh
}

function Invoke-FixedOperationPostApproval {
    param([string]$RepoRoot, [string]$JobId, $Rec)
    $killedAfterResult = $false
    $killedGraceSec = 0
    $killedExitCode = $null
    $killedProcessIds = [int[]]@()
    $executionFinished = $false
    $fail = {
        param([string]$Reason, [string]$Message)
        $why = $Reason
        if (-not [string]::IsNullOrWhiteSpace($Message)) { $why = $Message }
        $patch = @{
            lifecycle = 'FAILED'
            intake_status = 'FAILED'
            reason = $why
            failed_notified = $false
        }
        if ($executionFinished) {
            try {
                $check = Get-DeclaredInputPaperCheck -RepoRoot $RepoRoot -JobId $JobId
                $patch['paper_check'] = @{ checked = [int]$check.Checked; missing = [string[]]@($check.Missing) }
                $missing = [string[]]@($check.Missing)
                if (@($missing).Count -gt 0 -and -not [string]::IsNullOrWhiteSpace([string]$missing[0])) {
                    $patch['failure_notice'] = 'declared input not found: ' + [string]$missing[0]
                }
            }
            catch { }
        }
        if ($killedAfterResult) {
            $patch['process_killed_after_result'] = $true
            $patch['process_killed_after_result_grace_sec'] = $killedGraceSec
            if ($null -ne $killedExitCode) { $patch['exit_code'] = [int]$killedExitCode }
        }
        if (@($killedProcessIds).Count -gt 0) { $patch['killed_process_ids'] = [int[]]@($killedProcessIds) }
        [void](Save-JobPostApprovalContinuationPatch -RepoRoot $RepoRoot -JobId $JobId -Rec $Rec -Patch $patch)
        return [pscustomobject]@{
            Status = 'FAILED'; Reason = $why; JobId = $JobId
            Claimed = $true; ActionTaken = $true; RunnerStarted = $false
        }
    }
    if (-not (Get-Command Test-FixedOperationIntake -ErrorAction SilentlyContinue)) {
        return (& $fail 'OP_CATALOG_HELPER_MISSING' '')
    }
    $live = Get-LiveJobInboxSha256 -RepoRoot $RepoRoot -JobId $JobId
    if (-not $live.Ok) { return (& $fail ([string]$live.Reason) '') }
    $full = Join-Path $RepoRoot (($live.Path -replace '/', '\'))
    $paperText = Get-Content -LiteralPath $full -Raw -Encoding UTF8
    $fm = Get-JobIntakeFrontMatterMap $paperText
    $map = @{}
    foreach ($k in @($fm.Map.Keys)) { $map[$k] = $fm.Map[$k] }
    $intake = Test-FixedOperationIntake -Map $map -RepoRoot $RepoRoot
    if (-not $intake.Ok) { return (& $fail ([string]$intake.Reason) '') }
    $approved = $false
    if (Get-Command Get-GitHubResidentDispatchExecutionGateDecision -ErrorAction SilentlyContinue) {
        $decision = Get-GitHubResidentDispatchExecutionGateDecision -RepoRoot $RepoRoot -JobId $JobId -ContentSha256 ([string]$live.Sha256)
        $approved = ([string]$decision.Kind -eq 'APPROVED')
    }
    elseif ((Get-Command Read-ApprovalState -ErrorAction SilentlyContinue) -and (Get-Command Get-ApprovalStatePath -ErrorAction SilentlyContinue) -and (Get-Command Get-JobProperty -ErrorAction SilentlyContinue)) {
        $st = Read-ApprovalState -Path (Get-ApprovalStatePath -Repo $RepoRoot)
        if ($null -ne $st -and $null -ne $st.jobs -and $st.jobs.ContainsKey($JobId)) {
            $row = $st.jobs[$JobId]
            $status = [string](Get-JobProperty $row 'status')
            $decisionName = ([string](Get-JobProperty $row 'decision')).ToLowerInvariant()
            $usedRaw = Get-JobProperty $row 'used'
            $used = ($usedRaw -eq $true -or [string]$usedRaw -in @('True', 'true', '1'))
            $bound = ([string](Get-JobProperty $row 'job_sha256')).Trim().ToLowerInvariant()
            $want = ([string]$live.Sha256).Trim().ToLowerInvariant()
            $approved = ($used -and $decisionName -eq 'approve' -and $status -in @('APPROVED', 'COMPLETED') -and $bound -eq $want)
        }
    }
    else {
        return [pscustomobject]@{
            Status = 'WAITING'; Reason = 'EXECUTION_GATE_HELPER_MISSING'; JobId = $JobId
            Claimed = $false; ActionTaken = $false; RunnerStarted = $false
        }
    }
    if (-not $approved) {
        return [pscustomobject]@{
            Status = 'WAITING'; Reason = 'EXECUTION_GATE_NOT_APPROVED'; JobId = $JobId
            Claimed = $false; ActionTaken = $false; RunnerStarted = $false
        }
    }
    $scope = Set-SingleJobExecutionScope -JobId $JobId -ExpectedLiveContentHash ([string]$live.Sha256)
    if (-not $scope.Ok) { return (& $fail ([string]$scope.Reason) '') }
    $bind = Resolve-JobPostApprovalContinuationExpectedRepo -RepoRoot $RepoRoot
    if (-not $bind.Ok) { return (& $fail ([string]$bind.Reason) '') }
    $requestId = ('op' + [guid]::NewGuid().ToString('n'))
    $rootNorm = $RepoRoot
    if (Get-Command Get-FinalizerNormalizedPath -ErrorAction SilentlyContinue) {
        $rootNorm = Get-FinalizerNormalizedPath $RepoRoot
    }
    $req = [ordered]@{
        schema_version = 1
        operation = 'RUN_REGISTERED_OPERATION'
        operation_version = 1
        request_id = $requestId
        correlation_id = [guid]::NewGuid().ToString('n')
        job_id = $JobId
        repo = [string]$bind.Repo
        workspace_root = $rootNorm
        params = [ordered]@{
            operation_name = [string]$intake.Operation
            args = $intake.Args
        }
    }
    $othersBefore = Get-TypedBridgeOtherPendingCount -RepoRoot $RepoRoot -ExceptPath ''
    $submitted = Submit-TypedBridgePendingRequest -RepoRoot $RepoRoot -Request $req
    if (-not $submitted.Ok) { return (& $fail ([string]$submitted.Reason) '') }
    $others = Get-TypedBridgeOtherPendingCount -RepoRoot $RepoRoot -ExceptPath ([string]$submitted.Path)
    $claim = Claim-TypedBridgeSpecificRequest -RepoRoot $RepoRoot -PendingPath ([string]$submitted.Path)
    if (-not $claim.Ok) { return (& $fail ([string]$claim.Reason) '') }
    # The wrapper stays up through the 120s result grace. The operation timeout itself is unchanged.
    $timeout = [int]$intake.TimeoutSec + 120
    $exec = Invoke-TypedBridgeClaimedRequest -RepoRoot $RepoRoot -RequestPath ([string]$claim.RequestPath) -TimeoutSec $timeout
    $executionFinished = $true
    Complete-TypedBridgeRequest -RepoRoot $RepoRoot -RequestPath ([string]$claim.RequestPath) -Status ([string]$exec.Status)
    $opStatus = ''
    $opMessage = ''
    $executedAt = ''
    $fields = @{}
    $parsedInner = $false
    try {
        $art = Get-Content -LiteralPath ([string]$exec.ResultPath) -Raw -Encoding UTF8 | ConvertFrom-Json
        $inner = $null
        if ($null -ne $art.result -and $null -ne $art.result.result) { $inner = $art.result.result }
        elseif ($null -ne $art.result) { $inner = $art.result }
        if ($null -ne $inner) {
            $parsedInner = $true
            if ($null -ne $inner.PSObject.Properties['operation_status']) { $opStatus = [string]$inner.operation_status }
            if ($null -ne $inner.PSObject.Properties['message']) { $opMessage = [string]$inner.message }
            if ($null -ne $inner.PSObject.Properties['executed_at']) { $executedAt = [string]$inner.executed_at }
            if ($null -ne $inner.PSObject.Properties['fields'] -and $null -ne $inner.fields) {
                $fields = ConvertTo-FixedOperationHashtable $inner.fields
                if ($fields -isnot [hashtable]) { $fields = @{} }
            }
            if ($null -ne $inner.PSObject.Properties['process_killed_after_result'] -and ($inner.process_killed_after_result -eq $true)) {
                $killedAfterResult = $true
                if ($null -ne $inner.PSObject.Properties['process_killed_after_result_grace_sec']) { $killedGraceSec = [int]$inner.process_killed_after_result_grace_sec }
                if ($null -ne $inner.PSObject.Properties['exit_code'] -and $null -ne $inner.exit_code) { $killedExitCode = [int]$inner.exit_code }
            }
            if ($null -ne $inner.PSObject.Properties['killed_process_ids']) { $killedProcessIds = [int[]]@(ConvertTo-KilledProcessIdList $inner.killed_process_ids) }
        }
    }
    catch { }
    if ([string]$exec.Status -ne 'SUCCEEDED') { return (& $fail ([string]$exec.Reason) '') }
    if (-not $parsedInner) { return (& $fail 'OP_RESULT_INVALID' '') }
    if ($opStatus -eq 'failed') { return (& $fail 'OP_OPERATION_FAILED' $opMessage) }
    if ($opStatus -ne 'ok' -or [string]::IsNullOrWhiteSpace($executedAt)) { return (& $fail 'OP_RESULT_INVALID' '') }
    $cat = Read-FixedOperationCatalog -RepoRoot $RepoRoot
    if (-not $cat.Ok -or -not $cat.Entries.ContainsKey([string]$intake.Operation)) {
        return (& $fail $(if ($cat.Ok) { 'OP_NOT_REGISTERED' } else { [string]$cat.Reason }) '')
    }
    $entry = $cat.Entries[[string]$intake.Operation]
    $reportRel = [string]((Get-FixedOperationList $intake.AllowPaths)[0])
    $reportText = New-FixedOperationReportText -JobId $JobId -Operation ([string]$intake.Operation) `
        -ArgsRaw ([string]$intake.OperationArgsRaw) -ExecutedAt $executedAt -Status 'ok' `
        -Entry $entry -Fields $fields -Message $opMessage `
        -KilledAfterResult:$killedAfterResult -GraceSec $killedGraceSec -ExitCode $killedExitCode `
        -KilledProcessIds $killedProcessIds
    $before = Get-FixedOperationPorcelainPaths $RepoRoot
    if ($null -eq $before -or @($before).Count -ne 0) { return (& $fail 'OP_CHANGED_PATHS' '') }
    $handoff = Invoke-FixedOperationReadyHandoff -RepoRoot $RepoRoot -JobId $JobId `
        -AllowPaths @($reportRel) -LiveSha ([string]$live.Sha256)
    $readyFull = [string]$handoff.ReportPath
    if (-not $handoff.Ok) {
        if ([bool]$handoff.Created) { Remove-FixedOperationFiles @($readyFull) }
        return (& $fail ([string]$handoff.Reason) '')
    }
    $reportFull = Join-Path $RepoRoot ($reportRel -replace '/', '\')
    $reportDir = Split-Path -Parent $reportFull
    if (-not (Test-Path -LiteralPath $reportDir)) { New-Item -ItemType Directory -Force -Path $reportDir | Out-Null }
    $utf8 = New-Object System.Text.UTF8Encoding $false
    try {
        [System.IO.File]::WriteAllText($reportFull, $reportText, $utf8)
    }
    catch {
        Remove-FixedOperationFiles @($reportFull, $readyFull)
        return (& $fail 'OP_REPORT_MISMATCH' '')
    }
    $again = New-FixedOperationReportText -JobId $JobId -Operation ([string]$intake.Operation) `
        -ArgsRaw ([string]$intake.OperationArgsRaw) -ExecutedAt $executedAt -Status 'ok' `
        -Entry $entry -Fields $fields -Message $opMessage `
        -KilledAfterResult:$killedAfterResult -GraceSec $killedGraceSec -ExitCode $killedExitCode `
        -KilledProcessIds $killedProcessIds
    $onDisk = [System.IO.File]::ReadAllText($reportFull)
    if ($onDisk -ne $reportText -or $again -ne $reportText) {
        Remove-FixedOperationFiles @($reportFull, $readyFull)
        return (& $fail 'OP_REPORT_MISMATCH' '')
    }
    $okPaths = Test-FixedOperationPorcelainSet -RepoRoot $RepoRoot -Expected @($reportRel, [string]$handoff.ReportRel)
    if (-not $okPaths) {
        Remove-FixedOperationFiles @($reportFull, $readyFull)
        return (& $fail 'OP_CHANGED_PATHS' '')
    }
    $parkedAt = (Get-Date).ToString('o')
    $delivFp = Get-JobPostApprovalDeliverableFingerprint -RepoRoot $RepoRoot -Paths @($reportRel) -ReadyRel ([string]$handoff.ReportRel)
    $parkPatch = @{
        lifecycle                        = 'AWAITING_PUBLICATION_DECISION'
        post_approval_report_rel         = [string]$handoff.ReportRel
        post_approval_ready_fingerprint  = [string]$handoff.Fingerprint
        post_approval_deliverable_fingerprint = $delivFp
        post_approval_publication_reason = [string]$handoff.PublicationReason
        post_approval_parked_at          = $parkedAt
        changed_paths                    = @($reportRel)
        operation_status                 = 'ok'
        executed_at                      = $executedAt
        reason                           = ''
    }
    if ($killedAfterResult) {
        $parkPatch['process_killed_after_result'] = $true
        $parkPatch['process_killed_after_result_grace_sec'] = $killedGraceSec
        if ($null -ne $killedExitCode) { $parkPatch['exit_code'] = [int]$killedExitCode }
    }
    if (@($killedProcessIds).Count -gt 0) { $parkPatch['killed_process_ids'] = [int[]]@($killedProcessIds) }
    try {
        [void](Save-JobPostApprovalContinuationPatch -RepoRoot $RepoRoot -JobId $JobId -Rec $Rec -Patch $parkPatch)
    }
    catch {
        Remove-FixedOperationFiles @($reportFull, $readyFull)
        return (& $fail 'OP_PARK_RECORD_FAILED' '')
    }
    $autoDone = Invoke-FixedOperationAutoPublication -RepoRoot $RepoRoot -JobId $JobId `
        -Fingerprint ([string]$handoff.Fingerprint) -LiveSha ([string]$live.Sha256) `
        -ReportRel ([string]$handoff.ReportRel) -Auto ([bool]$intake.PublicationAuto)
    Send-FixedOperationParkNotice -RepoRoot $RepoRoot -JobId $JobId `
        -PublicationReason ([string]$handoff.PublicationReason) -Auto:([bool]$autoDone.Ok)
    Write-Host ("POST_APPROVAL_PARKED job={0} reason={1} report={2} other_pending={3}" -f $JobId, [string]$handoff.PublicationReason, [string]$handoff.ReportRel, [int]$others.Count)
    return [pscustomobject]@{
        Status = 'PARKED'; Reason = [string]$handoff.PublicationReason; JobId = $JobId
        Claimed = $true; ActionTaken = $true; RunnerStarted = $false
        ReportRel = [string]$handoff.ReportRel; OtherPending = [int]$others.Count
        OtherPendingBefore = [int]$othersBefore.Count
    }
}