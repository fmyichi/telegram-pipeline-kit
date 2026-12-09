<#
.SYNOPSIS
  Pipeline-owned Validation → Telegram ACTION REQUIRED continuation.

.DESCRIPTION
  Observes JobIntake records that reached approval_ready after authoritative Typed
  RUN_VALIDATION success, re-validates Agent/Typed/scope/live Job hash, then issues
  exactly one Telegram ACTION REQUIRED via existing Send-TelegramJobApprovalRequest.
  DISPATCH-027: when the resident dispatcher already consumed an execution approval for
  the exact live hash, binds the finalize fields and sends nothing.
  Does not embed into Cursor adapter, Agent Bridge, Typed Bridge, or Job Intake.
#>

Set-StrictMode -Version Latest

# Captured at dotsource time (this file's directory); helpers must not rely on caller's $PSScriptRoot alone.
$script:JobApprovalContinuationScriptDir = $PSScriptRoot

$script:JobApprovalContinuationDryRun = $false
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
    throw 'RepoBindingCommon must be available before JobApprovalContinuationCommon'
}
$script:JobApprovalContinuationExpectedRepo = [string]$script:PipelineRepoBindingDefaultRepo

function Resolve-JobApprovalContinuationExpectedRepo {
    param([Parameter(Mandatory = $true)][string]$RepoRoot)
    if (-not (Get-Command Get-PipelineRepoBinding -ErrorAction SilentlyContinue)) {
        return [pscustomobject]@{ Ok = $false; Repo = ''; Reason = 'BINDING_HELPER_MISSING' }
    }
    $bind = Get-PipelineRepoBinding -RepoRoot $RepoRoot
    if (-not $bind.Ok) {
        return [pscustomobject]@{ Ok = $false; Repo = ''; Reason = $bind.Reason }
    }
    $script:JobApprovalContinuationExpectedRepo = [string]$bind.Repo
    return [pscustomobject]@{ Ok = $true; Repo = [string]$bind.Repo; Reason = ''; Source = [string]$bind.Source }
}

function Get-JobApprovalContinuationProp($Obj, [string]$Name, $Default = $null) {
    if ($null -eq $Obj) { return $Default }
    # OrderedDictionary / Hashtable / other IDictionary (re-arm path returns [ordered]).
    if ($Obj -is [System.Collections.IDictionary]) {
        if ($Obj.Contains($Name)) { return $Obj[$Name] }
        return $Default
    }
    if ($null -ne $Obj.PSObject.Properties[$Name]) { return $Obj.$Name }
    return $Default
}

function Save-JobApprovalContinuationPatch {
    param([string]$RepoRoot, [string]$JobId, $Rec, [hashtable]$Patch)
    $h = [ordered]@{}
    if ($Rec -is [System.Collections.IDictionary]) {
        foreach ($k in @($Rec.Keys)) { $h[$k] = $Rec[$k] }
    }
    elseif ($null -ne $Rec) {
        foreach ($p in $Rec.PSObject.Properties) { $h[$p.Name] = $p.Value }
    }
    foreach ($k in @($Patch.Keys)) { $h[$k] = $Patch[$k] }
    Save-JobIntakeJobRecord -RepoRoot $RepoRoot -JobId $JobId -Rec $h
    return $h
}

function Get-JobApprovalContinuationInstallSha {
    <#
      DISPATCH-032: served-clone installation tip from PIPELINE_INSTALLATION.md.
      Line form: - **Canonical commit:** `<40-hex>` (backticks optional).
      Unreadable / missing → empty string (fail-safe: disable re-evaluation).
    #>
    param([Parameter(Mandatory = $true)][string]$RepoRoot)
    try {
        $path = Join-Path $RepoRoot 'PIPELINE_INSTALLATION.md'
        if (-not (Test-Path -LiteralPath $path)) { return '' }
        $raw = Get-Content -LiteralPath $path -Raw -Encoding UTF8
        if ([string]::IsNullOrWhiteSpace($raw)) { return '' }
        if ($raw -match '(?m)^\s*-\s*\*\*Canonical commit:\*\*\s*`?([0-9a-fA-F]{40})`?\s*$') {
            return ([string]$Matches[1]).ToLowerInvariant()
        }
    }
    catch { }
    return ''
}

function Test-JobApprovalContinuationTruthy($v) {
    return ($v -eq $true -or [string]$v -in @('True', 'true', '1'))
}

function Send-JobApprovalContinuationBlockNotice {
    <#
      DISPATCH-034 Change 2: one BLOCKED notice per approval-continuation block episode.
      Gated on approval_block_notified; retries while blocked and unnotified.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$RepoRoot,
        [Parameter(Mandatory = $true)][string]$JobId,
        $Rec = $null,
        [string]$Detail = ''
    )
    if ($null -eq $Rec) {
        $Rec = Read-JobIntakeJobRecord -RepoRoot $RepoRoot -JobId $JobId
    }
    if ($null -eq $Rec) {
        return [pscustomobject]@{ Ok = $false; Reason = 'RECORD_MISSING'; Sent = $false }
    }
    $already = Get-JobIntakeRecProp $Rec 'approval_block_notified'
    if (Test-JobApprovalContinuationTruthy $already) {
        return [pscustomobject]@{ Ok = $true; Reason = 'ALREADY_NOTIFIED'; Sent = $false }
    }
    if (-not (Get-Command Invoke-JobIntakeLifecycleNotify -ErrorAction SilentlyContinue)) {
        return [pscustomobject]@{ Ok = $false; Reason = 'NOTIFY_HELPER_MISSING'; Sent = $false }
    }
    $detailText = $Detail
    if ([string]::IsNullOrWhiteSpace($detailText)) {
        $detailText = [string](Get-JobIntakeRecProp $Rec 'approval_action_reason')
    }
    if ([string]::IsNullOrWhiteSpace($detailText)) { $detailText = 'approval_blocked' }
    $n = Invoke-JobIntakeLifecycleNotify -RepoRoot $RepoRoot -JobId $JobId `
        -Kind 'BLOCKED' -Stage 'approval' -Detail $detailText
    if ([bool]$n.Ok) {
        [void](Save-JobApprovalContinuationPatch -RepoRoot $RepoRoot -JobId $JobId -Rec $Rec -Patch @{
                approval_block_notified = $true
            })
        return [pscustomobject]@{ Ok = $true; Reason = [string]$n.Reason; Sent = $true }
    }
    Write-Host ("APPROVAL_BLOCK_NOTIFY_FAILED job={0} reason={1}" -f $JobId, [string]$n.Reason)
    return [pscustomobject]@{ Ok = $false; Reason = [string]$n.Reason; Sent = $false }
}

function Test-JobApprovalContinuationBlockNeedsReevaluation {
    param(
        [Parameter(Mandatory = $true)]$Rec,
        [string]$CurrentInstallSha = ''
    )
    if ([string]::IsNullOrWhiteSpace($CurrentInstallSha)) { return $false }
    $life = Get-JobIntakeRecProp $Rec 'lifecycle'
    $vs = Get-JobIntakeRecProp $Rec 'validation_status'
    $blocked = Get-JobIntakeRecProp $Rec 'approval_blocked'
    $done = Get-JobIntakeRecProp $Rec 'approval_action_notified'
    if ($life -ne 'VALIDATING') { return $false }
    if ($vs -ne 'PASSED') { return $false }
    if (-not (Test-JobApprovalContinuationTruthy $blocked)) { return $false }
    if (Test-JobApprovalContinuationTruthy $done) { return $false }
    $stamp = ([string](Get-JobIntakeRecProp $Rec 'approval_blocked_install_sha')).Trim().ToLowerInvariant()
    # Missing/empty stamp counts as different (pre-DISPATCH-032 blocks such as REAL-010).
    return ($stamp -ne $CurrentInstallSha.ToLowerInvariant())
}

function Get-JobApprovalContinuationFrontMatter {
    param([string]$RepoRoot, [string]$JobId)
    $rel = Get-CanonicalJobInboxRelPath -JobId $JobId
    if ([string]::IsNullOrWhiteSpace($rel)) {
        return [pscustomobject]@{ Ok = $false; Reason = 'BAD_JOB_ID'; Map = @{}; TargetAgent = ''; Type = '' }
    }
    $full = Join-Path $RepoRoot ($rel -replace '/', '\')
    if (-not (Test-Path -LiteralPath $full)) {
        return [pscustomobject]@{ Ok = $false; Reason = 'JOB_FILE_MISSING'; Map = @{}; TargetAgent = ''; Type = '' }
    }
    $raw = Get-Content -LiteralPath $full -Raw -Encoding UTF8
    $fm = Get-JobIntakeFrontMatterMap $raw
    $map = @{}
    foreach ($k in @($fm.Map.Keys)) { $map[$k] = $fm.Map[$k] }
    $agent = ''
    $type = ''
    if ($map.ContainsKey('target_agent')) { $agent = [string]$map['target_agent'] }
    if ($map.ContainsKey('type')) { $type = [string]$map['type'] }
    return [pscustomobject]@{
        Ok = $true; Reason = ''; Map = $map; TargetAgent = $agent; Type = $type; Raw = $raw; Rel = $rel
    }
}

function Test-JobApprovalContinuationPreconditions {
    param([string]$RepoRoot, [string]$JobId, $Rec)

    $life = Get-JobIntakeRecProp $Rec 'lifecycle'
    $ready = Get-JobIntakeRecProp $Rec 'approval_ready'
    $vs = Get-JobIntakeRecProp $Rec 'validation_status'
    if ($life -ne 'VALIDATING') {
        return [pscustomobject]@{ Ok = $false; Reason = 'LIFECYCLE_NOT_VALIDATING' }
    }
    if ($ready -ne 'True' -and $ready -ne 'true') {
        return [pscustomobject]@{ Ok = $false; Reason = 'NOT_APPROVAL_READY' }
    }
    if ($vs -ne 'PASSED') {
        return [pscustomobject]@{ Ok = $false; Reason = 'VALIDATION_NOT_PASSED' }
    }

    $notified = Get-JobIntakeRecProp $Rec 'approval_action_notified'
    if ($notified -eq 'True' -or $notified -eq 'true') {
        return [pscustomobject]@{ Ok = $false; Reason = 'ALREADY_NOTIFIED'; Already = $true }
    }

    # Live Job hash must match intake booking (fail-closed on mismatch).
    $live = Get-LiveJobInboxSha256 -RepoRoot $RepoRoot -JobId $JobId
    if (-not $live.Ok) {
        return [pscustomobject]@{ Ok = $false; Reason = $live.Reason }
    }
    $booked = Get-JobIntakeRecProp $Rec 'content_sha256'
    if ([string]::IsNullOrWhiteSpace($booked) -or
        $booked.ToLowerInvariant() -ne $live.Sha256.ToLowerInvariant()) {
        return [pscustomobject]@{ Ok = $false; Reason = 'JOB_HASH_MISMATCH'; LiveSha = $live.Sha256 }
    }

    # Do not reuse another Job's approval row.
    $execConsumed = $false
    $apprPath = Get-ApprovalStatePath -Repo $RepoRoot
    $appr = Read-ApprovalState -Path $apprPath
    if ($null -ne $appr -and $null -ne $appr.jobs) {
        foreach ($otherId in @($appr.jobs.Keys)) {
            if ([string]$otherId -eq $JobId) { continue }
            # Presence of other jobs is fine; we only act on $JobId key.
        }
        if ($appr.jobs.ContainsKey($JobId)) {
            $st = [string](Get-JobProperty $appr.jobs[$JobId] 'status')
            $n = [bool](Get-JobProperty $appr.jobs[$JobId] 'notified')
            $shaPrev = [string](Get-JobProperty $appr.jobs[$JobId] 'job_sha256')
            if ($st -eq 'PENDING_APPROVAL' -and $n -and
                $shaPrev.ToLowerInvariant() -eq $live.Sha256.ToLowerInvariant()) {
                return [pscustomobject]@{ Ok = $false; Reason = 'ALREADY_NOTIFIED'; Already = $true; LiveSha = $live.Sha256 }
            }
            $decPrev = [string](Get-JobProperty $appr.jobs[$JobId] 'decision')
            $usedPrevRaw = Get-JobProperty $appr.jobs[$JobId] 'used'
            $usedPrev = ($usedPrevRaw -eq $true -or [string]$usedPrevRaw -in @('True', 'true', '1'))
            if ($st -in @('APPROVED', 'COMPLETED') -and $decPrev -eq 'approve' -and $usedPrev -and
                -not [string]::IsNullOrWhiteSpace($shaPrev) -and
                $shaPrev.ToLowerInvariant() -eq $live.Sha256.ToLowerInvariant()) {
                # DISPATCH-027: execution approval consumed before launch for this exact hash.
                # Bind finalize fields after the remaining checks; send nothing.
                $execConsumed = $true
            }
            elseif ($st -in @('APPROVED', 'COMPLETED', 'REJECTED')) {
                # Terminal for this Job — do not re-issue (no ForceResend from this component).
                return [pscustomobject]@{ Ok = $false; Reason = 'APPROVAL_TERMINAL'; Already = $true; LiveSha = $live.Sha256 }
            }
            # Wrong hash on same Job id → refuse (stale/other binding).
            if (-not [string]::IsNullOrWhiteSpace($shaPrev) -and
                $shaPrev.ToLowerInvariant() -ne $live.Sha256.ToLowerInvariant() -and
                $st -eq 'PENDING_APPROVAL') {
                return [pscustomobject]@{ Ok = $false; Reason = 'APPROVAL_HASH_CONFLICT'; LiveSha = $live.Sha256 }
            }
        }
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

    $allow = @()
    $apRaw = Get-JobApprovalContinuationProp $Rec 'allow_paths' $null
    if ($null -ne $apRaw) {
        foreach ($p in @(Get-JobLifecycleContinuationChangedPaths $apRaw)) { $allow += $p }
    }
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

    $fm = Get-JobApprovalContinuationFrontMatter -RepoRoot $RepoRoot -JobId $JobId
    if (-not $fm.Ok) {
        return [pscustomobject]@{ Ok = $false; Reason = $fm.Reason }
    }
    if ([string]::IsNullOrWhiteSpace($fm.TargetAgent) -or [string]::IsNullOrWhiteSpace($fm.Type)) {
        return [pscustomobject]@{ Ok = $false; Reason = 'JOB_FRONT_MATTER_INCOMPLETE' }
    }

    $baseSha = ''
    try {
        $baseSha = [string](Get-FinalizerRefSha -RepoRoot $RepoRoot -Ref 'origin/main')
    }
    catch { $baseSha = '' }
    if ([string]::IsNullOrWhiteSpace($baseSha)) {
        try { $baseSha = [string](Get-FinalizerHeadSha $RepoRoot) } catch { $baseSha = '' }
    }

    return [pscustomobject]@{
        Ok          = $true
        Reason      = ''
        LiveSha     = $live.Sha256
        TargetAgent = $fm.TargetAgent
        Type        = $fm.Type
        AllowPaths  = @($allow)
        ExpectedBaseSha = $baseSha
        ChangedPaths = @($agent.ChangedPaths)
        TypedRequestId = $typedRid
        ExecutionApprovalConsumed = $execConsumed
    }
}

function Build-JobApprovalContinuationSummary {
    param(
        [string]$JobId,
        [string]$ExpectedBaseSha
    )
    $base = ('Pipeline validation passed for {0}. Approving accepts the validated result only; publishing still needs a local decision (allow_paths fixed; expected_base={1}).' -f `
            $JobId, $(if ([string]$ExpectedBaseSha.Length -gt 12) { $ExpectedBaseSha.Substring(0, 12) } else { $ExpectedBaseSha }))
    return [pscustomobject]@{ Ok = $true; Reason = ''; Summary = $base }
}

function Invoke-JobApprovalContinuationNotify {
    param(
        [string]$RepoRoot,
        [string]$JobId,
        [string]$JobSha256,
        [string]$TargetAgent,
        [string]$Type,
        [string]$Summary,
        [ValidateSet('execution', 'result')][string]$Stage = 'result'
    )
    $scriptPath = Join-Path $PSScriptRoot 'Send-TelegramJobApprovalRequest.ps1'
    if (-not (Test-Path -LiteralPath $scriptPath)) {
        $scriptPath = Join-Path $RepoRoot 'scripts\Send-TelegramJobApprovalRequest.ps1'
    }
    if (-not (Test-Path -LiteralPath $scriptPath)) {
        return [pscustomobject]@{ Ok = $false; Reason = 'APPROVAL_SCRIPT_MISSING'; Output = '' }
    }

    $args = @(
        '-NoProfile', '-ExecutionPolicy', 'Bypass',
        '-File', $scriptPath,
        '-JobId', $JobId,
        '-JobSha256', $JobSha256,
        '-TargetAgent', $TargetAgent,
        '-Type', $Type,
        '-Summary', $Summary,
        '-RepoRoot', $RepoRoot,
        '-Stage', $Stage
    )
    if ($script:JobApprovalContinuationDryRun) { $args += '-DryRun' }

    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    $out = & powershell.exe @args 2>&1
    $code = $LASTEXITCODE
    $ErrorActionPreference = $prev
    $text = (($out | ForEach-Object { "$_" }) -join "`n")
    if ($code -eq 0 -and ($text -match 'APPROVAL_NOTIFY=(OK|DRY_RUN|SKIPPED)')) {
        $skipped = ($text -match 'APPROVAL_NOTIFY=SKIPPED')
        return [pscustomobject]@{
            Ok = $true
            Reason = $(if ($skipped) { 'ALREADY_NOTIFIED' } else { 'NOTIFIED' })
            Output = $text
            Skipped = $skipped
        }
    }
    return [pscustomobject]@{ Ok = $false; Reason = 'NOTIFY_FAILED'; Output = $text; ExitCode = $code }
}

function Invoke-JobApprovalContinuationForJob {
    param([string]$RepoRoot, [string]$JobId, $Rec)

    $pre = Test-JobApprovalContinuationPreconditions -RepoRoot $RepoRoot -JobId $JobId -Rec $Rec
    if (-not $pre.Ok) {
        if ($pre.PSObject.Properties['Already'] -and [bool]$pre.Already) {
            # Heal bookkeeping if telegram already notified.
            [void](Save-JobApprovalContinuationPatch -RepoRoot $RepoRoot -JobId $JobId -Rec $Rec -Patch @{
                    approval_action_notified = $true
                    approval_action_reason   = [string]$pre.Reason
                })
            return [pscustomobject]@{
                Status = 'ALREADY_NOTIFIED'; Reason = [string]$pre.Reason; JobId = $JobId
                Notified = $false; Claimed = $false
            }
        }
        # Hard fail-closed reasons that must not issue approval.
        if ($pre.Reason -in @(
                'JOB_HASH_MISMATCH', 'SCOPE_VIOLATION', 'TYPED_NOT_PASSED',
                'AGENT_NOT_COMPLETED_EDIT', 'AGENT_RESULT_MISSING', 'AGENT_RESULT_MALFORMED',
                'AGENT_RESULT_INCOMPLETE', 'TYPED_RESULT_MALFORMED', 'TYPED_RESULT_PENDING',
                'VALIDATION_REQUEST_ID_MISSING', 'ALLOW_PATHS_MISSING', 'APPROVAL_HASH_CONFLICT'
            )) {
            [void](Save-JobApprovalContinuationPatch -RepoRoot $RepoRoot -JobId $JobId -Rec $Rec -Patch @{
                    approval_ready               = $false
                    approval_action_reason       = [string]$pre.Reason
                    approval_blocked             = $true
                    approval_blocked_install_sha = (Get-JobApprovalContinuationInstallSha -RepoRoot $RepoRoot)
                })
            $blockRec = Read-JobIntakeJobRecord -RepoRoot $RepoRoot -JobId $JobId
            [void](Send-JobApprovalContinuationBlockNotice -RepoRoot $RepoRoot -JobId $JobId -Rec $blockRec `
                    -Detail ([string]$pre.Reason))
            return [pscustomobject]@{
                Status = 'BLOCKED'; Reason = [string]$pre.Reason; JobId = $JobId
                Notified = $false; Claimed = $true
            }
        }
        return [pscustomobject]@{
            Status = 'SKIP'; Reason = [string]$pre.Reason; JobId = $JobId
            Notified = $false; Claimed = $false
        }
    }

    if ($null -ne $pre.PSObject.Properties['ExecutionApprovalConsumed'] -and [bool]$pre.ExecutionApprovalConsumed) {
        # DISPATCH-027: the operator already approved execution before launch. No second
        # ACTION REQUIRED; publication is decided locally after the READY park.
        $patchExec = @{
            approval_expected_base_sha    = [string]$pre.ExpectedBaseSha
            approval_finalize_allow_paths = @($pre.AllowPaths)
            approval_live_sha256          = [string]$pre.LiveSha
            approval_action_notified      = $true
            approval_action_reason        = 'EXECUTION_APPROVAL_CONSUMED'
            approval_action_at            = (Get-Date).ToString('o')
            execution_gate_consumed       = $true
        }
        [void](Save-JobApprovalContinuationPatch -RepoRoot $RepoRoot -JobId $JobId -Rec $Rec -Patch $patchExec)
        return [pscustomobject]@{
            Status = 'ALREADY_NOTIFIED'; Reason = 'EXECUTION_APPROVAL_CONSUMED'; JobId = $JobId
            Notified = $false; Claimed = $true; LiveSha = $pre.LiveSha
        }
    }

    $sumBuild = Build-JobApprovalContinuationSummary -JobId $JobId `
        -ExpectedBaseSha ([string]$pre.ExpectedBaseSha)
    if (-not $sumBuild.Ok) {
        [void](Save-JobApprovalContinuationPatch -RepoRoot $RepoRoot -JobId $JobId -Rec $Rec -Patch @{
                approval_ready               = $false
                approval_action_reason       = [string]$sumBuild.Reason
                approval_blocked             = $true
                approval_blocked_install_sha = (Get-JobApprovalContinuationInstallSha -RepoRoot $RepoRoot)
            })
        $blockRec2 = Read-JobIntakeJobRecord -RepoRoot $RepoRoot -JobId $JobId
        [void](Send-JobApprovalContinuationBlockNotice -RepoRoot $RepoRoot -JobId $JobId -Rec $blockRec2 `
                -Detail ([string]$sumBuild.Reason))
        return [pscustomobject]@{
            Status = 'BLOCKED'; Reason = [string]$sumBuild.Reason; JobId = $JobId
            Notified = $false; Claimed = $true
        }
    }
    $summary = [string]$sumBuild.Summary

    # Persist bind before notify so crash mid-send still records intent (idempotent Send skips duplicate).
    $patchNotify = @{
        approval_expected_base_sha    = [string]$pre.ExpectedBaseSha
        approval_finalize_allow_paths = @($pre.AllowPaths)
        approval_live_sha256          = [string]$pre.LiveSha
        approval_action_reason        = 'NOTIFYING'
    }
    [void](Save-JobApprovalContinuationPatch -RepoRoot $RepoRoot -JobId $JobId -Rec $Rec -Patch $patchNotify)

    $n = Invoke-JobApprovalContinuationNotify -RepoRoot $RepoRoot -JobId $JobId `
        -JobSha256 $pre.LiveSha -TargetAgent $pre.TargetAgent -Type $pre.Type -Summary $summary
    if (-not $n.Ok) {
        [void](Save-JobApprovalContinuationPatch -RepoRoot $RepoRoot -JobId $JobId `
                -Rec (Read-JobIntakeJobRecord -RepoRoot $RepoRoot -JobId $JobId) -Patch @{
                approval_action_reason = $n.Reason
                approval_action_notified = $false
            })
        return [pscustomobject]@{
            Status = 'FAILED'; Reason = $n.Reason; JobId = $JobId
            Notified = $false; Claimed = $true
        }
    }

    [void](Save-JobApprovalContinuationPatch -RepoRoot $RepoRoot -JobId $JobId `
            -Rec (Read-JobIntakeJobRecord -RepoRoot $RepoRoot -JobId $JobId) -Patch @{
            approval_action_notified = $true
            approval_action_reason   = $n.Reason
            approval_action_at       = (Get-Date).ToString('o')
        })

    return [pscustomobject]@{
        Status   = $(if ($n.Skipped) { 'ALREADY_NOTIFIED' } else { 'ACTION_REQUIRED_SENT' })
        Reason   = $n.Reason
        JobId    = $JobId
        Notified = (-not [bool]$n.Skipped)
        Claimed  = (-not [bool]$n.Skipped)
        LiveSha  = $pre.LiveSha
    }
}

function Invoke-JobApprovalContinuationCycle {
    param([string]$RepoRoot)

    Initialize-JobIntakeStore $RepoRoot | Out-Null
    $jobsDir = Join-Path (Get-JobIntakeRoot $RepoRoot) 'jobs'
    if (-not (Test-Path -LiteralPath $jobsDir)) {
        return [pscustomobject]@{
            Status = 'IDLE'; Reason = 'NO_JOBS'; JobId = ''; Claimed = $false; Notified = $false
        }
    }

    $last = [pscustomobject]@{
        Status = 'IDLE'; Reason = 'NO_CANDIDATE'; JobId = ''; Claimed = $false; Notified = $false
    }

    # DISPATCH-032: installation tip gates stale-block re-evaluation (empty → no reeval).
    $installSha = Get-JobApprovalContinuationInstallSha -RepoRoot $RepoRoot

    $files = @(Get-ChildItem -LiteralPath $jobsDir -Filter '*.json' -File | Sort-Object Name)
    foreach ($f in $files) {
        $rec = Read-JobIntakeJsonFile $f.FullName
        if ($null -eq $rec) { continue }
        $jobId = Get-JobIntakeRecProp $rec 'job_id'
        $life = Get-JobIntakeRecProp $rec 'lifecycle'
        $ready = Get-JobIntakeRecProp $rec 'approval_ready'
        $vs = Get-JobIntakeRecProp $rec 'validation_status'
        $done = Get-JobIntakeRecProp $rec 'approval_action_notified'
        if ([string]::IsNullOrWhiteSpace($jobId)) { continue }
        if (Get-Command Test-SingleJobExecutionScopeAllowsJobId -ErrorAction SilentlyContinue) {
            $scopeId = Test-SingleJobExecutionScopeAllowsJobId -JobId $jobId
            if (-not $scopeId.Allowed) { continue }
        }
        if ($life -ne 'VALIDATING') { continue }
        if ($vs -ne 'PASSED') { continue }
        if (Test-JobApprovalContinuationTruthy $done) { continue }

        $isReady = Test-JobApprovalContinuationTruthy $ready
        $needsReeval = (-not $isReady) -and `
            (Test-JobApprovalContinuationBlockNeedsReevaluation -Rec $rec -CurrentInstallSha $installSha)
        if (-not $isReady -and -not $needsReeval) {
            # DISPATCH-034 Change 2: still-blocked + unnotified → retry BLOCKED notice (Change 1 pattern).
            $stillBlocked = Test-JobApprovalContinuationTruthy (Get-JobIntakeRecProp $rec 'approval_blocked')
            $blockNotified = Test-JobApprovalContinuationTruthy (Get-JobIntakeRecProp $rec 'approval_block_notified')
            if ($stillBlocked -and -not $blockNotified) {
                $detailRetry = [string](Get-JobIntakeRecProp $rec 'approval_action_reason')
                [void](Send-JobApprovalContinuationBlockNotice -RepoRoot $RepoRoot -JobId $jobId -Rec $rec `
                        -Detail $detailRetry)
            }
            continue
        }

        if ($needsReeval) {
            # Re-arm once for this installation, then evaluate via the normal per-job path.
            # DISPATCH-034: clearing approval_block_notified so a re-block notifies again.
            [void](Save-JobApprovalContinuationPatch -RepoRoot $RepoRoot -JobId $jobId -Rec $rec -Patch @{
                    approval_ready                   = $true
                    approval_blocked                 = $false
                    approval_block_notified          = $false
                    approval_reevaluated_install_sha = $installSha
                    approval_reevaluated_at          = (Get-Date).ToString('o')
                })
            Write-Host ("APPROVAL_CONTINUATION_REEVAL job={0} install_sha={1}" -f $jobId, $installSha)
            # Re-read as object so allow_paths / other fields bind like a normal cycle candidate.
            $rec = Read-JobIntakeJobRecord -RepoRoot $RepoRoot -JobId $jobId
        }

        $r = Invoke-JobApprovalContinuationForJob -RepoRoot $RepoRoot -JobId $jobId -Rec $rec
        if ($r.Status -in @('SKIP', 'ALREADY_NOTIFIED') -and -not [bool]$r.Claimed) {
            $last = [pscustomobject]@{
                Status = [string]$r.Status; Reason = [string]$r.Reason; JobId = [string]$r.JobId
                Claimed = $false; Notified = [bool]$r.Notified
            }
            continue
        }
        $last = [pscustomobject]@{
            Status = [string]$r.Status; Reason = [string]$r.Reason; JobId = [string]$r.JobId
            Claimed = [bool]$r.Claimed; Notified = [bool]$r.Notified
        }
        break
    }
    return $last
}
