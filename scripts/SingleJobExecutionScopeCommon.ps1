<#
.SYNOPSIS
  Optional single-Job execution scope (deny-only narrowing).

.DESCRIPTION
  When active, Host/Intake/bridges/continuations process only the selected Job ID
  whose live inbox SHA-256 matches ExpectedLiveContentHash.
  Grants no approval, no extra operation types, and never mutates nonselected records
  or spool files (pending/processing left in place; no fabricated REJECTED/COMPLETED).
  Inactive mode leaves existing semantics unchanged.
#>

Set-StrictMode -Version Latest

$script:SingleJobExecutionScopeJobId = ''
$script:SingleJobExecutionScopeExpectedLiveContentHash = ''
$script:SingleJobExecutionScopeDeadlineUtc = $null
$script:SingleJobExecutionScopeMaxRuntimeSec = 0
$script:SingleJobExecutionScopeDefaultMaxRuntimeSec = 3600
$script:SingleJobExecutionScopeStopDispatch = $false
$script:SingleJobExecutionScopeStopReason = ''
# Explicit opt-in: after selected Job reaches AWAITING_APPROVAL, Host may keep
# Receive+PAC past the development deadline until existing approval expires_at.
# Opt-in never extends/resets SingleJobExecutionScopeDeadlineUtc.
$script:SingleJobExecutionScopeApprovalWaitOptIn = $false
$script:SingleJobExecutionScopeApprovalWaitActive = $false
$script:SingleJobExecutionScopeApprovalWaitExpiresUtc = $null
# LocalValidation clock only — production never sets this (no approval forgery surface).
$script:SingleJobExecutionScopeUtcNowOverride = $null
# LocalValidation isolated approval-state path only (never points production at runtime Host).
$script:SingleJobExecutionScopeApprovalStatePathOverride = $null

# Fixed Pipeline-owned validation suite selection by Job ID (never Job-body/AI chosen).
# Explicit 011 + 012 only — no arbitrary Job→suite map from callers.
$script:SingleJobExecutionScopeValidationSuiteByJobId = @{
    'JOB-MOBILE-FIRST-TELEGRAM-E2E-011' = 'mobile_first_telegram_e2e_011'
    'JOB-MOBILE-FIRST-TELEGRAM-E2E-012' = 'mobile_first_telegram_e2e_012'
}

# Fixed operational READY (private) for reserved trials — not publication candidates.
$script:SingleJobExecutionScopePrivateReadyRelByJobId = @{
    'JOB-MOBILE-FIRST-TELEGRAM-E2E-011' = 'docs/recovery/rel007-external/mobile-first-telegram-e2e-011-ready.md'
    'JOB-MOBILE-FIRST-TELEGRAM-E2E-012' = 'docs/recovery/rel007-external/mobile-first-telegram-e2e-012-ready.md'
}

# Reserved JOB-MOBILE-FIRST-DOCS-<IDENTIFIER> → ignored recovery READY (derive only; never publish candidate).
$script:SingleJobExecutionScopeMobileFirstDocsReservedIds = @{
    'TELEGRAM-SINGLE-JOB' = $true
}

$script:SingleJobExecutionScopeTerminalLifecycles = @(
    'COMPLETED', 'FAILED', 'BLOCKED', 'REJECTED', 'SKIPPED', 'DISCARDED'
)
# DISPATCH-027: parked for the operator's local publication decision. Ends the child Host
# while no decision exists; with a decision the same Host continues to publication.
$script:SingleJobExecutionScopeParkedLifecycle = 'AWAITING_PUBLICATION_DECISION'

function Clear-SingleJobExecutionScope {
    $script:SingleJobExecutionScopeJobId = ''
    $script:SingleJobExecutionScopeExpectedLiveContentHash = ''
    $script:SingleJobExecutionScopeDeadlineUtc = $null
    $script:SingleJobExecutionScopeMaxRuntimeSec = 0
    $script:SingleJobExecutionScopeStopDispatch = $false
    $script:SingleJobExecutionScopeStopReason = ''
    $script:SingleJobExecutionScopeApprovalWaitOptIn = $false
    $script:SingleJobExecutionScopeApprovalWaitActive = $false
    $script:SingleJobExecutionScopeApprovalWaitExpiresUtc = $null
    $script:SingleJobExecutionScopeUtcNowOverride = $null
    # ApprovalStatePathOverride is LocalValidation-owned; cleared by validation finally, not here.
}

function Get-SingleJobExecutionScopeApprovalStatePath {
    param([string]$RepoRoot)
    if (-not [string]::IsNullOrWhiteSpace($script:SingleJobExecutionScopeApprovalStatePathOverride)) {
        return [string]$script:SingleJobExecutionScopeApprovalStatePathOverride
    }
    return (Get-ApprovalStatePath -Repo $RepoRoot)
}

function Get-SingleJobExecutionScopeUtcNow {
    if ($null -ne $script:SingleJobExecutionScopeUtcNowOverride) {
        return [datetime]$script:SingleJobExecutionScopeUtcNowOverride
    }
    return [datetime]::UtcNow
}

function Set-SingleJobExecutionScopeApprovalWaitOptIn {
    param([bool]$Enabled)
    if (-not (Test-SingleJobExecutionScopeActive)) {
        $script:SingleJobExecutionScopeApprovalWaitOptIn = $false
        return [pscustomobject]@{ Ok = $false; Reason = 'APPROVAL_WAIT_REQUIRES_SCOPE' }
    }
    $script:SingleJobExecutionScopeApprovalWaitOptIn = [bool]$Enabled
    if (-not $Enabled) {
        $script:SingleJobExecutionScopeApprovalWaitActive = $false
        $script:SingleJobExecutionScopeApprovalWaitExpiresUtc = $null
    }
    return [pscustomobject]@{ Ok = $true; Reason = $(if ($Enabled) { 'OPT_IN' } else { 'OPT_OUT' }) }
}

function Test-SingleJobExecutionScopeApprovalWaitOptIn {
    return [bool]$script:SingleJobExecutionScopeApprovalWaitOptIn
}

function Test-SingleJobExecutionScopeApprovalWaitActive {
    return [bool]$script:SingleJobExecutionScopeApprovalWaitActive
}

function Test-SingleJobExecutionScopeActive {
    return (-not [string]::IsNullOrWhiteSpace($script:SingleJobExecutionScopeJobId))
}

function Get-SingleJobExecutionScopeSnapshot {
    $deadline = ''
    if ($null -ne $script:SingleJobExecutionScopeDeadlineUtc) {
        $deadline = ([datetime]$script:SingleJobExecutionScopeDeadlineUtc).ToUniversalTime().ToString('o')
    }
    $waitExp = ''
    if ($null -ne $script:SingleJobExecutionScopeApprovalWaitExpiresUtc) {
        $waitExp = ([datetime]$script:SingleJobExecutionScopeApprovalWaitExpiresUtc).ToUniversalTime().ToString('o')
    }
    return [pscustomobject]@{
        Active                  = (Test-SingleJobExecutionScopeActive)
        JobId                   = [string]$script:SingleJobExecutionScopeJobId
        ExpectedLiveContentHash = [string]$script:SingleJobExecutionScopeExpectedLiveContentHash
        MaxRuntimeSec           = [int]$script:SingleJobExecutionScopeMaxRuntimeSec
        DeadlineUtc             = $deadline
        StopDispatch            = [bool]$script:SingleJobExecutionScopeStopDispatch
        StopReason              = [string]$script:SingleJobExecutionScopeStopReason
        ApprovalWaitOptIn       = [bool]$script:SingleJobExecutionScopeApprovalWaitOptIn
        ApprovalWaitActive      = [bool]$script:SingleJobExecutionScopeApprovalWaitActive
        ApprovalWaitExpiresUtc  = $waitExp
    }
}

function Set-SingleJobExecutionScope {
    param(
        [string]$JobId,
        [string]$ExpectedLiveContentHash,
        [int]$MaxRuntimeSec = -1
    )
    $jid = if ($null -eq $JobId) { '' } else { $JobId.Trim() }
    $hash = if ($null -eq $ExpectedLiveContentHash) { '' } else { $ExpectedLiveContentHash.Trim().ToUpperInvariant() }
    $hasJob = -not [string]::IsNullOrWhiteSpace($jid)
    $hasHash = -not [string]::IsNullOrWhiteSpace($hash)
    if ($hasJob -xor $hasHash) {
        return [pscustomobject]@{ Ok = $false; Reason = 'SINGLE_JOB_SCOPE_INCOMPLETE' }
    }
    if (-not $hasJob) {
        Clear-SingleJobExecutionScope
        return [pscustomobject]@{ Ok = $true; Reason = 'SCOPE_INACTIVE' }
    }
    if ($jid -notmatch '^JOB-[A-Z0-9][A-Z0-9_-]{0,120}$') {
        return [pscustomobject]@{ Ok = $false; Reason = 'SINGLE_JOB_ID_INVALID' }
    }
    if ($hash -notmatch '^[A-F0-9]{64}$') {
        return [pscustomobject]@{ Ok = $false; Reason = 'EXPECTED_LIVE_HASH_INVALID' }
    }
    $runtime = $MaxRuntimeSec
    if ($runtime -lt 0) { $runtime = [int]$script:SingleJobExecutionScopeDefaultMaxRuntimeSec }
    if ($runtime -le 0) {
        return [pscustomobject]@{ Ok = $false; Reason = 'SINGLE_JOB_MAX_RUNTIME_REQUIRED' }
    }
    $script:SingleJobExecutionScopeJobId = $jid
    $script:SingleJobExecutionScopeExpectedLiveContentHash = $hash
    $script:SingleJobExecutionScopeMaxRuntimeSec = $runtime
    $script:SingleJobExecutionScopeDeadlineUtc = [datetime]::UtcNow.AddSeconds($runtime)
    $script:SingleJobExecutionScopeStopDispatch = $false
    $script:SingleJobExecutionScopeStopReason = ''
    return [pscustomobject]@{ Ok = $true; Reason = 'SCOPE_ACTIVE' }
}

function Set-SingleJobExecutionScopeStopDispatch {
    param([string]$Reason)
    if (-not (Test-SingleJobExecutionScopeActive)) { return }
    $script:SingleJobExecutionScopeStopDispatch = $true
    if (-not [string]::IsNullOrWhiteSpace($Reason)) {
        $script:SingleJobExecutionScopeStopReason = $Reason.Trim()
    }
}

function Get-SingleJobScopeJobIdFromJsonFile {
    param([string]$Path)
    if ([string]::IsNullOrWhiteSpace($Path) -or -not (Test-Path -LiteralPath $Path)) {
        return [pscustomobject]@{ Ok = $false; JobId = ''; Reason = 'PATH_MISSING' }
    }
    try {
        $item = Get-Item -LiteralPath $Path -Force -ErrorAction Stop
        if ($item.PSIsContainer -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
            return [pscustomobject]@{ Ok = $false; JobId = ''; Reason = 'PATH_UNSAFE' }
        }
        $obj = Get-Content -LiteralPath $Path -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($null -eq $obj) {
            return [pscustomobject]@{ Ok = $false; JobId = ''; Reason = 'JSON_NULL' }
        }
        if ($null -ne $obj.PSObject.Properties['job_id'] -and -not [string]::IsNullOrWhiteSpace([string]$obj.job_id)) {
            return [pscustomobject]@{ Ok = $true; JobId = ([string]$obj.job_id).Trim(); Reason = '' }
        }
        return [pscustomobject]@{ Ok = $false; JobId = ''; Reason = 'JOB_ID_MISSING' }
    }
    catch {
        return [pscustomobject]@{ Ok = $false; JobId = ''; Reason = 'JSON_UNREADABLE' }
    }
}

function Test-SingleJobExecutionScopeAllowsJobId {
    param([string]$JobId)
    if (-not (Test-SingleJobExecutionScopeActive)) {
        return [pscustomobject]@{ Allowed = $true; Reason = 'SCOPE_INACTIVE'; Code = 'OK' }
    }
    $jid = if ($null -eq $JobId) { '' } else { $JobId.Trim() }
    if ([string]::IsNullOrWhiteSpace($jid)) {
        return [pscustomobject]@{ Allowed = $false; Reason = 'JOB_ID_EMPTY'; Code = 'SCOPE_JOB_ID_EMPTY' }
    }
    if ($jid -cne $script:SingleJobExecutionScopeJobId) {
        return [pscustomobject]@{ Allowed = $false; Reason = 'JOB_NOT_SELECTED'; Code = 'SCOPE_JOB_MISMATCH' }
    }
    return [pscustomobject]@{ Allowed = $true; Reason = 'JOB_SELECTED'; Code = 'OK' }
}

function Test-SingleJobExecutionScopeDispatchAllowed {
    if (-not (Test-SingleJobExecutionScopeActive)) {
        return [pscustomobject]@{ Allowed = $true; Reason = 'SCOPE_INACTIVE'; Code = 'OK' }
    }
    if ([bool]$script:SingleJobExecutionScopeStopDispatch) {
        return [pscustomobject]@{ Allowed = $false; Reason = 'STOP_DISPATCH'; Code = 'SCOPE_STOP_DISPATCH' }
    }
    if ([bool]$script:SingleJobExecutionScopeApprovalWaitActive) {
        # Approval-wait Host does not enqueue Agent/Typed; refuse dispatch without stopping Host.
        return [pscustomobject]@{
            Allowed = $false; Reason = 'APPROVAL_WAIT_NO_DISPATCH'; Code = 'SCOPE_APPROVAL_WAIT'
            RemainingSec = 0
        }
    }
    $dl = Test-SingleJobExecutionScopeDeadline
    if ([bool]$dl.Exceeded) {
        Set-SingleJobExecutionScopeStopDispatch -Reason ([string]$dl.Reason)
        return [pscustomobject]@{ Allowed = $false; Reason = [string]$dl.Reason; Code = 'SCOPE_DEADLINE' }
    }
    return [pscustomobject]@{ Allowed = $true; Reason = ''; Code = 'OK'; RemainingSec = [int]$dl.RemainingSec }
}

function Test-SingleJobExecutionScopeAllowsLiveJob {
    param(
        [string]$RepoRoot,
        [string]$JobId,
        [string]$KnownLiveSha256 = ''
    )
    $idCheck = Test-SingleJobExecutionScopeAllowsJobId -JobId $JobId
    if (-not $idCheck.Allowed) { return $idCheck }
    if (-not (Test-SingleJobExecutionScopeActive)) {
        return [pscustomobject]@{ Allowed = $true; Reason = 'SCOPE_INACTIVE'; Code = 'OK'; LiveSha256 = '' }
    }
    $liveSha = ''
    if (-not [string]::IsNullOrWhiteSpace($KnownLiveSha256)) {
        $liveSha = $KnownLiveSha256.Trim().ToUpperInvariant()
    }
    else {
        if (Get-Command Get-LiveJobInboxSha256 -ErrorAction SilentlyContinue) {
            $live = Get-LiveJobInboxSha256 -RepoRoot $RepoRoot -JobId $JobId
            if (-not $live.Ok) {
                return [pscustomobject]@{
                    Allowed = $false; Reason = [string]$live.Reason; Code = 'SCOPE_LIVE_HASH_UNAVAILABLE'; LiveSha256 = ''
                }
            }
            $liveSha = ([string]$live.Sha256).Trim().ToUpperInvariant()
        }
        else {
            return [pscustomobject]@{
                Allowed = $false; Reason = 'LIVE_HASH_HELPER_MISSING'; Code = 'SCOPE_LIVE_HASH_UNAVAILABLE'; LiveSha256 = ''
            }
        }
    }
    if ($liveSha -cne $script:SingleJobExecutionScopeExpectedLiveContentHash) {
        return [pscustomobject]@{
            Allowed = $false; Reason = 'LIVE_HASH_MISMATCH'; Code = 'SCOPE_HASH_MISMATCH'; LiveSha256 = $liveSha
        }
    }
    return [pscustomobject]@{ Allowed = $true; Reason = 'JOB_AND_HASH_MATCH'; Code = 'OK'; LiveSha256 = $liveSha }
}

function Test-SingleJobExecutionScopeSpoolFile {
    <#
      Scope gate for pending/processing spool files.
      Out-of-scope / unreadable / missing job_id under active scope => do not mutate.
    #>
    param(
        [string]$RepoRoot,
        [string]$Path,
        [switch]$RequireLiveHash
    )
    if (-not (Test-SingleJobExecutionScopeActive)) {
        return [pscustomobject]@{ Allowed = $true; Mutate = $true; Reason = 'SCOPE_INACTIVE'; Code = 'OK'; JobId = '' }
    }
    $dispatch = Test-SingleJobExecutionScopeDispatchAllowed
    if (-not $dispatch.Allowed) {
        return [pscustomobject]@{ Allowed = $false; Mutate = $false; Reason = [string]$dispatch.Reason; Code = [string]$dispatch.Code; JobId = '' }
    }
    $parsed = Get-SingleJobScopeJobIdFromJsonFile -Path $Path
    if (-not $parsed.Ok) {
        return [pscustomobject]@{
            Allowed = $false; Mutate = $false; Reason = [string]$parsed.Reason
            Code = 'SCOPE_SPOOL_UNREADABLE'; JobId = ''
        }
    }
    $idCheck = Test-SingleJobExecutionScopeAllowsJobId -JobId $parsed.JobId
    if (-not $idCheck.Allowed) {
        return [pscustomobject]@{
            Allowed = $false; Mutate = $false; Reason = [string]$idCheck.Reason
            Code = [string]$idCheck.Code; JobId = [string]$parsed.JobId
        }
    }
    if ($RequireLiveHash) {
        $liveCheck = Test-SingleJobExecutionScopeAllowsLiveJob -RepoRoot $RepoRoot -JobId $parsed.JobId
        if (-not $liveCheck.Allowed) {
            return [pscustomobject]@{
                Allowed = $false; Mutate = $false; Reason = [string]$liveCheck.Reason
                Code = [string]$liveCheck.Code; JobId = [string]$parsed.JobId
            }
        }
    }
    return [pscustomobject]@{ Allowed = $true; Mutate = $true; Reason = 'IN_SCOPE'; Code = 'OK'; JobId = [string]$parsed.JobId }
}

function Get-SingleJobExecutionScopeValidationSuite {
    param([string]$JobId, [string]$DefaultSuite)
    $jid = if ($null -eq $JobId) { '' } else { $JobId.Trim() }
    if (-not [string]::IsNullOrWhiteSpace($jid) -and
        $script:SingleJobExecutionScopeValidationSuiteByJobId.ContainsKey($jid)) {
        return [string]$script:SingleJobExecutionScopeValidationSuiteByJobId[$jid]
    }
    return $DefaultSuite
}

function Get-SingleJobExecutionScopePrivateReadyRel {
    param([string]$JobId)
    $jid = if ($null -eq $JobId) { '' } else { $JobId.Trim() }
    if (-not [string]::IsNullOrWhiteSpace($jid) -and
        $script:SingleJobExecutionScopePrivateReadyRelByJobId.ContainsKey($jid)) {
        return [string]$script:SingleJobExecutionScopePrivateReadyRelByJobId[$jid]
    }
    if (-not [string]::IsNullOrWhiteSpace($jid) -and
        $jid -match '^JOB-MOBILE-FIRST-DOCS-([A-Z0-9]+(?:-[A-Z0-9]+)*)$') {
        $ident = [string]$Matches[1]
        if ($script:SingleJobExecutionScopeMobileFirstDocsReservedIds.ContainsKey($ident)) {
            return ('docs/recovery/rel007-external/mobile-first-docs-' + $ident.ToLowerInvariant() + '-ready.md')
        }
    }
    return ''
}

function Test-FixedOperationPublicationRelaunchEligible {
    <#
      DISPATCH-047. True only for a parked fixed-operation job whose READY fingerprint
      is already recorded and whose publication decision file exists.
    #>
    param([string]$RepoRoot, [string]$JobId)
    if (-not (Get-Command Read-JobIntakeJobRecord -ErrorAction SilentlyContinue)) { return $false }
    if (-not (Get-Command Test-PublicationDecisionExists -ErrorAction SilentlyContinue)) { return $false }
    $rec = $null
    try { $rec = Read-JobIntakeJobRecord -RepoRoot $RepoRoot -JobId $JobId } catch { return $false }
    if ($null -eq $rec) { return $false }
    $life = ''
    $fp = ''
    if (Get-Command Get-JobIntakeRecProp -ErrorAction SilentlyContinue) {
        $life = [string](Get-JobIntakeRecProp $rec 'lifecycle')
        $fp = [string](Get-JobIntakeRecProp $rec 'post_approval_ready_fingerprint')
    }
    elseif ($rec -is [System.Collections.IDictionary]) {
        if ($rec.Contains('lifecycle')) { $life = [string]$rec['lifecycle'] }
        if ($rec.Contains('post_approval_ready_fingerprint')) { $fp = [string]$rec['post_approval_ready_fingerprint'] }
    }
    else {
        if ($null -ne $rec.PSObject.Properties['lifecycle']) { $life = [string]$rec.lifecycle }
        if ($null -ne $rec.PSObject.Properties['post_approval_ready_fingerprint']) { $fp = [string]$rec.post_approval_ready_fingerprint }
    }
    if ($life -ne 'AWAITING_PUBLICATION_DECISION') { return $false }
    if ([string]::IsNullOrWhiteSpace($fp)) { return $false }
    return [bool](Test-PublicationDecisionExists -RepoRoot $RepoRoot -JobId $JobId)
}

function Test-SingleJobExecutionScopePreLaunchIntakeEligibility {
    <#
      Read-only pre-cycle gate for active SingleJob Host scope.
      Confirms canonical tip list contains the selected Job and intake eligibility
      (adapter / allow_paths / live hash) before Host enters the receive loop.
      Does NOT fetch, place Jobs, save approval, or enqueue spools.
    #>
    param([string]$RepoRoot)
    if (-not (Test-SingleJobExecutionScopeActive)) {
        return [pscustomobject]@{
            Ok = $true; Reason = 'SCOPE_INACTIVE'; Eligible = $true; Dispatch = $true
        }
    }
    $jobId = [string]$script:SingleJobExecutionScopeJobId
    $expectHash = [string]$script:SingleJobExecutionScopeExpectedLiveContentHash
    if ([string]::IsNullOrWhiteSpace($RepoRoot) -or [string]::IsNullOrWhiteSpace($jobId) `
            -or [string]::IsNullOrWhiteSpace($expectHash)) {
        return [pscustomobject]@{
            Ok = $false; Reason = 'PRELAUNCH_SCOPE_INCOMPLETE'; Eligible = $false; Dispatch = $false
        }
    }
    if (-not (Get-Command Get-JobIntakeCanonicalJobTexts -ErrorAction SilentlyContinue) `
            -or -not (Get-Command Test-JobIntakeEligibility -ErrorAction SilentlyContinue) `
            -or -not (Get-Command Get-JobIntakeFrontMatterMap -ErrorAction SilentlyContinue) `
            -or -not (Get-Command Get-Sha256HexFromText -ErrorAction SilentlyContinue)) {
        return [pscustomobject]@{
            Ok = $false; Reason = 'PRELAUNCH_INTAKE_HELPERS_MISSING'; Eligible = $false; Dispatch = $false
        }
    }
    $jobs = @(Get-JobIntakeCanonicalJobTexts -RepoRoot $RepoRoot)
    $hit = $null
    foreach ($j in $jobs) {
        if ([string]$j.JobId -ceq $jobId) { $hit = $j; break }
    }
    if ($null -eq $hit) {
        return [pscustomobject]@{
            Ok = $false; Reason = 'CANONICAL_JOB_ABSENT'; Eligible = $false; Dispatch = $false
        }
    }
    $raw = [string]$hit.Content
    if ([string]::IsNullOrWhiteSpace($raw)) {
        return [pscustomobject]@{
            Ok = $false; Reason = 'CANONICAL_JOB_EMPTY'; Eligible = $false; Dispatch = $false
        }
    }
    $liveSha = ([string](Get-Sha256HexFromText -Text $raw)).Trim().ToUpperInvariant()
    if ($liveSha -cne $expectHash.Trim().ToUpperInvariant()) {
        return [pscustomobject]@{
            Ok = $false; Reason = 'PRELAUNCH_LIVE_HASH_MISMATCH'; Eligible = $false; Dispatch = $false
            LiveSha256 = $liveSha
        }
    }
    $rel = [string]$hit.RelPath
    if ([string]::IsNullOrWhiteSpace($rel)) {
        $rel = ('jobs/inbox/' + $jobId + '.md')
    }
    $fm = Get-JobIntakeFrontMatterMap $raw
    $map = @{}
    foreach ($k in @($fm.Map.Keys)) { $map[$k] = $fm.Map[$k] }
    $el = Test-JobIntakeEligibility -JobId $jobId -RelPath $rel -Map $map -RawContent $raw `
        -RepoRoot $RepoRoot -ContentSha256 $liveSha
    if (-not $el.Ok -or -not $el.Eligible) {
        $why = [string]$el.Reason
        if ([string]::IsNullOrWhiteSpace($why)) { $why = 'PRELAUNCH_NOT_ELIGIBLE' }
        if ($why -eq 'OP_REPORT_EXISTS' -and (Test-FixedOperationPublicationRelaunchEligible -RepoRoot $RepoRoot -JobId $jobId)) {
            return [pscustomobject]@{
                Ok = $true
                Reason = 'PUBLICATION_RELAUNCH_TOLERANCE'
                Eligible = $true
                Dispatch = $true
                LiveSha256 = $liveSha
                PreferredAdapter = $(if ($el.PSObject.Properties['PreferredAdapter']) { [string]$el.PreferredAdapter } else { '' })
                AllowPaths = $(if ($el.PSObject.Properties['AllowPaths']) { @($el.AllowPaths) } else { @() })
            }
        }
        return [pscustomobject]@{
            Ok = $false; Reason = $why; Eligible = $false; Dispatch = $false; LiveSha256 = $liveSha
        }
    }
    return [pscustomobject]@{
        Ok = $true
        Reason = ''
        Eligible = $true
        Dispatch = $true
        LiveSha256 = $liveSha
        PreferredAdapter = $(if ($el.PSObject.Properties['PreferredAdapter']) { [string]$el.PreferredAdapter } else { '' })
        AllowPaths = $(if ($el.PSObject.Properties['AllowPaths']) { @($el.AllowPaths) } else { @() })
    }
}

function Test-SingleJobExecutionScopeDeadline {
    if (-not (Test-SingleJobExecutionScopeActive)) {
        return [pscustomobject]@{ Exceeded = $false; Reason = 'SCOPE_INACTIVE'; RemainingSec = -1 }
    }
    if ($null -eq $script:SingleJobExecutionScopeDeadlineUtc) {
        return [pscustomobject]@{ Exceeded = $true; Reason = 'DEADLINE_UNSET'; RemainingSec = 0 }
    }
    $now = Get-SingleJobExecutionScopeUtcNow
    $deadline = [datetime]$script:SingleJobExecutionScopeDeadlineUtc
    $remain = [int][Math]::Floor(($deadline - $now).TotalSeconds)
    if ($remain -le 0) {
        return [pscustomobject]@{ Exceeded = $true; Reason = 'DEADLINE_EXCEEDED'; RemainingSec = 0 }
    }
    return [pscustomobject]@{ Exceeded = $false; Reason = ''; RemainingSec = $remain }
}

function Get-SingleJobExecutionScopeCappedWaitSec {
    <#
      Cap a child/start/wait budget against the SAME absolute scope deadline.
      Does not restart a per-child budget. Scope inactive => pass RequestedSec through.
      Remaining <= 0 or StopDispatch => Ok=false, WaitSec=0 (caller must refuse new start/wait).
      When ApprovalWaitActive: cap against existing approval expires_at only (dev deadline unchanged).
    #>
    param([int]$RequestedSec)
    if ($RequestedSec -lt 0) { $RequestedSec = 0 }
    if (-not (Test-SingleJobExecutionScopeActive)) {
        return [pscustomobject]@{
            Ok = $true; WaitSec = $RequestedSec; Reason = 'SCOPE_INACTIVE'
            CapApplied = $false; RemainingSec = -1
        }
    }
    if ([bool]$script:SingleJobExecutionScopeApprovalWaitActive) {
        return (Get-SingleJobExecutionScopeApprovalWaitCappedWaitSec -RequestedSec $RequestedSec)
    }
    if ([bool]$script:SingleJobExecutionScopeStopDispatch) {
        return [pscustomobject]@{
            Ok = $false; WaitSec = 0; Reason = $(if ([string]::IsNullOrWhiteSpace($script:SingleJobExecutionScopeStopReason)) { 'STOP_DISPATCH' } else { [string]$script:SingleJobExecutionScopeStopReason })
            CapApplied = $true; RemainingSec = 0
        }
    }
    $dl = Test-SingleJobExecutionScopeDeadline
    if ([bool]$dl.Exceeded -or [int]$dl.RemainingSec -le 0) {
        $reason = [string]$dl.Reason
        if ([string]::IsNullOrWhiteSpace($reason)) { $reason = 'DEADLINE_EXCEEDED' }
        Set-SingleJobExecutionScopeStopDispatch -Reason $reason
        return [pscustomobject]@{
            Ok = $false; WaitSec = 0; Reason = $reason
            CapApplied = $true; RemainingSec = 0
        }
    }
    $remain = [int]$dl.RemainingSec
    $wait = $RequestedSec
    if ($wait -gt $remain) { $wait = $remain }
    return [pscustomobject]@{
        Ok = $true; WaitSec = $wait; Reason = ''
        CapApplied = ($wait -lt $RequestedSec); RemainingSec = $remain
    }
}

function Get-SingleJobExecutionScopeApprovalWaitCappedWaitSec {
    param([int]$RequestedSec)
    if ($RequestedSec -lt 0) { $RequestedSec = 0 }
    if (-not [bool]$script:SingleJobExecutionScopeApprovalWaitActive) {
        return [pscustomobject]@{
            Ok = $false; WaitSec = 0; Reason = 'APPROVAL_WAIT_INACTIVE'
            CapApplied = $true; RemainingSec = 0
        }
    }
    if ([bool]$script:SingleJobExecutionScopeStopDispatch) {
        return [pscustomobject]@{
            Ok = $false; WaitSec = 0; Reason = $(if ([string]::IsNullOrWhiteSpace($script:SingleJobExecutionScopeStopReason)) { 'STOP_DISPATCH' } else { [string]$script:SingleJobExecutionScopeStopReason })
            CapApplied = $true; RemainingSec = 0
        }
    }
    if ($null -eq $script:SingleJobExecutionScopeApprovalWaitExpiresUtc) {
        return [pscustomobject]@{
            Ok = $false; WaitSec = 0; Reason = 'APPROVAL_WAIT_EXPIRES_UNSET'
            CapApplied = $true; RemainingSec = 0
        }
    }
    $now = Get-SingleJobExecutionScopeUtcNow
    $exp = [datetime]$script:SingleJobExecutionScopeApprovalWaitExpiresUtc
    $remain = [int][Math]::Floor(($exp - $now).TotalSeconds)
    if ($remain -le 0) {
        Set-SingleJobExecutionScopeStopDispatch -Reason 'APPROVAL_WAIT_EXPIRED'
        return [pscustomobject]@{
            Ok = $false; WaitSec = 0; Reason = 'APPROVAL_WAIT_EXPIRED'
            CapApplied = $true; RemainingSec = 0
        }
    }
    $wait = $RequestedSec
    if ($wait -gt $remain) { $wait = $remain }
    return [pscustomobject]@{
        Ok = $true; WaitSec = $wait; Reason = 'APPROVAL_WAIT_CAP'
        CapApplied = ($wait -lt $RequestedSec); RemainingSec = $remain
    }
}

function Test-SingleJobExecutionScopeSelectedTerminal {
    param([string]$RepoRoot)
    if (-not (Test-SingleJobExecutionScopeActive)) {
        return [pscustomobject]@{ Terminal = $false; Reason = 'SCOPE_INACTIVE'; Lifecycle = '' }
    }
    if (-not (Get-Command Read-JobIntakeJobRecord -ErrorAction SilentlyContinue)) {
        return [pscustomobject]@{ Terminal = $false; Reason = 'INTAKE_HELPER_UNAVAILABLE'; Lifecycle = '' }
    }
    $rec = Read-JobIntakeJobRecord -RepoRoot $RepoRoot -JobId $script:SingleJobExecutionScopeJobId
    if ($null -eq $rec) {
        return [pscustomobject]@{ Terminal = $false; Reason = 'NO_RECORD'; Lifecycle = '' }
    }
    $life = ''
    if (Get-Command Get-JobIntakeRecProp -ErrorAction SilentlyContinue) {
        $life = [string](Get-JobIntakeRecProp $rec 'lifecycle')
    }
    elseif ($null -ne $rec.PSObject.Properties['lifecycle']) {
        $life = [string]$rec.lifecycle
    }
    if ($script:SingleJobExecutionScopeTerminalLifecycles -contains $life) {
        return [pscustomobject]@{ Terminal = $true; Reason = 'SELECTED_TERMINAL'; Lifecycle = $life }
    }
    if ($life -eq $script:SingleJobExecutionScopeParkedLifecycle) {
        $decided = $false
        if (Get-Command Test-PublicationDecisionExists -ErrorAction SilentlyContinue) {
            $decided = [bool](Test-PublicationDecisionExists -RepoRoot $RepoRoot -JobId $script:SingleJobExecutionScopeJobId)
        }
        if (-not $decided) {
            return [pscustomobject]@{ Terminal = $true; Reason = 'SELECTED_PARKED'; Lifecycle = $life }
        }
    }
    return [pscustomobject]@{ Terminal = $false; Reason = 'NOT_TERMINAL'; Lifecycle = $life }
}

function Update-SingleJobExecutionScopeDispatchGate {
    param([string]$RepoRoot)
    if (-not (Test-SingleJobExecutionScopeActive)) {
        return [pscustomobject]@{ Stop = $false; Reason = 'SCOPE_INACTIVE' }
    }
    if ([bool]$script:SingleJobExecutionScopeStopDispatch) {
        return [pscustomobject]@{ Stop = $true; Reason = [string]$script:SingleJobExecutionScopeStopReason }
    }
    if ([bool]$script:SingleJobExecutionScopeApprovalWaitActive) {
        $termWait = Test-SingleJobExecutionScopeSelectedTerminal -RepoRoot $RepoRoot
        if ([bool]$termWait.Terminal) {
            Set-SingleJobExecutionScopeStopDispatch -Reason ('TERMINAL_' + [string]$termWait.Lifecycle)
            return [pscustomobject]@{ Stop = $true; Reason = ('TERMINAL_' + [string]$termWait.Lifecycle) }
        }
        $aw = Test-SingleJobExecutionScopeApprovalWaitStop -RepoRoot $RepoRoot
        if ([bool]$aw.Stop) {
            Set-SingleJobExecutionScopeStopDispatch -Reason ([string]$aw.Reason)
            return [pscustomobject]@{ Stop = $true; Reason = [string]$aw.Reason }
        }
        # Development deadline is NOT a Host-stop reason while approval-wait is active.
        $dlActive = Test-SingleJobExecutionScopeDeadline
        return [pscustomobject]@{
            Stop = $false; Reason = 'APPROVAL_WAIT_ACTIVE'
            RemainingSec = [int]$aw.RemainingSec
            DevDeadlineExceeded = [bool]$dlActive.Exceeded
        }
    }
    # Legacy order (opt-in off): development deadline before terminal reason.
    $dl = Test-SingleJobExecutionScopeDeadline
    if ([bool]$dl.Exceeded) {
        Set-SingleJobExecutionScopeStopDispatch -Reason ([string]$dl.Reason)
        return [pscustomobject]@{ Stop = $true; Reason = [string]$dl.Reason }
    }
    $term = Test-SingleJobExecutionScopeSelectedTerminal -RepoRoot $RepoRoot
    if ([bool]$term.Terminal) {
        Set-SingleJobExecutionScopeStopDispatch -Reason ('TERMINAL_' + [string]$term.Lifecycle)
        return [pscustomobject]@{ Stop = $true; Reason = ('TERMINAL_' + [string]$term.Lifecycle) }
    }
    return [pscustomobject]@{ Stop = $false; Reason = ''; RemainingSec = [int]$dl.RemainingSec }
}

function Test-SingleJobExecutionScopeForeignActiveWorker {
    param([string]$RepoRoot)
    if (-not (Test-SingleJobExecutionScopeActive)) {
        return [pscustomobject]@{
            Blocked = $false; Reason = 'SCOPE_INACTIVE'; ActiveJobId = ''; ActiveRequestId = ''; Certainty = 'CONFIRMED_INACTIVE'
        }
    }
    if (-not (Get-Command Read-AgentTaskBridgeActive -ErrorAction SilentlyContinue)) {
        return [pscustomobject]@{
            Blocked = $true; Reason = 'ACTIVE_HELPER_UNAVAILABLE'; ActiveJobId = ''; ActiveRequestId = ''; Certainty = 'UNKNOWN'
        }
    }
    try {
        $active = Read-AgentTaskBridgeActive -RepoRoot $RepoRoot
    }
    catch {
        return [pscustomobject]@{
            Blocked = $true; Reason = 'ACTIVE_READ_FAILED'; ActiveJobId = ''; ActiveRequestId = ''; Certainty = 'UNKNOWN'
        }
    }
    if ($null -eq $active) {
        return [pscustomobject]@{
            Blocked = $false; Reason = 'NO_ACTIVE'; ActiveJobId = ''; ActiveRequestId = ''; Certainty = 'CONFIRMED_ABSENT'
        }
    }
    if ($active -isnot [pscustomobject] -and $active -isnot [hashtable]) {
        return [pscustomobject]@{
            Blocked = $true; Reason = 'ACTIVE_RECORD_INVALID'; ActiveJobId = ''; ActiveRequestId = ''; Certainty = 'UNKNOWN'
        }
    }
    $status = ''
    if ($null -ne $active.PSObject.Properties['status']) { $status = [string]$active.status }
    # active.json may omit status while pid/request_path present (running worker).
    $hasPid = ($null -ne $active.PSObject.Properties['pid'] -and [string]$active.pid -match '^[1-9][0-9]*$')
    $reqPath = ''
    if ($null -ne $active.PSObject.Properties['request_path']) { $reqPath = [string]$active.request_path }
    $rid = ''
    if ($null -ne $active.PSObject.Properties['request_id']) { $rid = [string]$active.request_id }

    if (([string]::IsNullOrWhiteSpace($status) -or $status -eq 'IDLE') -and -not $hasPid -and [string]::IsNullOrWhiteSpace($reqPath)) {
        return [pscustomobject]@{
            Blocked = $false; Reason = 'NO_ACTIVE'; ActiveJobId = ''; ActiveRequestId = ''; Certainty = 'CONFIRMED_ABSENT'
        }
    }
    if ($status -eq 'IDLE' -and -not $hasPid) {
        return [pscustomobject]@{
            Blocked = $false; Reason = 'NO_ACTIVE'; ActiveJobId = ''; ActiveRequestId = ''; Certainty = 'CONFIRMED_ABSENT'
        }
    }

    $aj = ''
    $parseReason = ''
    if (-not [string]::IsNullOrWhiteSpace($reqPath)) {
        $parsed = Get-SingleJobScopeJobIdFromJsonFile -Path $reqPath
        if ($parsed.Ok) { $aj = [string]$parsed.JobId }
        else { $parseReason = [string]$parsed.Reason }
    }
    if ([string]::IsNullOrWhiteSpace($aj) -and $null -ne $active.PSObject.Properties['job_id']) {
        $aj = [string]$active.job_id
    }
    if ([string]::IsNullOrWhiteSpace($aj)) {
        $reason = 'ACTIVE_AFFILIATION_UNKNOWN'
        if (-not [string]::IsNullOrWhiteSpace($parseReason)) { $reason = 'ACTIVE_REQUEST_' + $parseReason }
        return [pscustomobject]@{
            Blocked = $true; Reason = $reason; ActiveJobId = ''; ActiveRequestId = $rid; Certainty = 'UNKNOWN'
        }
    }
    if ($aj -cne $script:SingleJobExecutionScopeJobId) {
        return [pscustomobject]@{
            Blocked = $true; Reason = 'FOREIGN_ACTIVE_WORKER'; ActiveJobId = $aj; ActiveRequestId = $rid; Certainty = 'CONFIRMED_FOREIGN'
        }
    }
    return [pscustomobject]@{
        Blocked = $false; Reason = 'ACTIVE_IN_SCOPE'; ActiveJobId = $aj; ActiveRequestId = $rid; Certainty = 'CONFIRMED_IN_SCOPE'
    }
}

function Get-SingleJobExecutionScopeApprovalWaitSpoolRoots {
    param([string]$RepoRoot)
    $roots = New-Object System.Collections.Generic.List[string]
    $agentRoot = ''
    if (-not [string]::IsNullOrWhiteSpace($script:AgentTaskBridgeSpoolOverride)) {
        $agentRoot = [string]$script:AgentTaskBridgeSpoolOverride
    }
    elseif (-not [string]::IsNullOrWhiteSpace($env:AGENT_TASK_BRIDGE_SPOOL_OVERRIDE)) {
        $agentRoot = [string]$env:AGENT_TASK_BRIDGE_SPOOL_OVERRIDE
    }
    else {
        $agentRoot = Join-Path $RepoRoot '.pipeline-local\agent-tasks'
    }
    $typedRoot = ''
    if (-not [string]::IsNullOrWhiteSpace($script:TypedBridgeSpoolOverride)) {
        $typedRoot = [string]$script:TypedBridgeSpoolOverride
    }
    elseif (-not [string]::IsNullOrWhiteSpace($env:TYPED_BRIDGE_SPOOL_OVERRIDE)) {
        $typedRoot = [string]$env:TYPED_BRIDGE_SPOOL_OVERRIDE
    }
    else {
        $typedRoot = Join-Path $RepoRoot '.pipeline-local\typed-executor'
    }
    $adapterRoot = Join-Path $RepoRoot '.pipeline-local\agent-adapter\tasks'
    foreach ($pair in @(
            @{ Root = $agentRoot; Leaves = @('pending', 'processing') },
            @{ Root = (Join-Path $typedRoot 'requests'); Leaves = @('pending', 'processing') },
            @{ Root = $adapterRoot; Leaves = @('pending', 'processing') }
        )) {
        foreach ($leaf in @($pair.Leaves)) {
            [void]$roots.Add((Join-Path $pair.Root $leaf))
        }
    }
    return @($roots.ToArray())
}

function Test-SingleJobExecutionScopeApprovalWaitSpoolsIdle {
    param([string]$RepoRoot)
    $count = 0
    foreach ($d in @(Get-SingleJobExecutionScopeApprovalWaitSpoolRoots -RepoRoot $RepoRoot)) {
        if (-not (Test-Path -LiteralPath $d)) { continue }
        $count += @(Get-ChildItem -LiteralPath $d -File -ErrorAction SilentlyContinue).Count
    }
    if ($count -gt 0) {
        return [pscustomobject]@{ Ok = $false; Reason = 'SPOOL_NOT_IDLE'; Count = $count }
    }
    return [pscustomobject]@{ Ok = $true; Reason = 'SPOOL_IDLE'; Count = 0 }
}

function Test-SingleJobExecutionScopeApprovalWaitEligible {
    <#
      Enter approval-wait only when selected Job is AWAITING_APPROVAL, Agent/Typed succeeded,
      approval request already notified, no worker / pending / processing, and approval still pending.
      Does not mutate approval expires_at / tokens. Unknown worker affiliation => refuse.
    #>
    param([string]$RepoRoot)
    if (-not (Test-SingleJobExecutionScopeActive)) {
        return [pscustomobject]@{ Ok = $false; Reason = 'SCOPE_INACTIVE' }
    }
    if (-not [bool]$script:SingleJobExecutionScopeApprovalWaitOptIn) {
        return [pscustomobject]@{ Ok = $false; Reason = 'OPT_IN_OFF' }
    }
    if ([bool]$script:SingleJobExecutionScopeApprovalWaitActive) {
        return [pscustomobject]@{ Ok = $false; Reason = 'ALREADY_ACTIVE' }
    }
    if (-not (Get-Command Read-JobIntakeJobRecord -ErrorAction SilentlyContinue)) {
        return [pscustomobject]@{ Ok = $false; Reason = 'INTAKE_HELPER_UNAVAILABLE' }
    }
    $rec = Read-JobIntakeJobRecord -RepoRoot $RepoRoot -JobId $script:SingleJobExecutionScopeJobId
    if ($null -eq $rec) {
        return [pscustomobject]@{ Ok = $false; Reason = 'NO_INTAKE_RECORD' }
    }
    $life = [string](Get-JobIntakeRecProp $rec 'lifecycle')
    if ($life -ne 'AWAITING_APPROVAL') {
        return [pscustomobject]@{ Ok = $false; Reason = 'LIFECYCLE_NOT_AWAITING'; Lifecycle = $life }
    }
    $agent = [string](Get-JobIntakeRecProp $rec 'agent_status')
    $typed = [string](Get-JobIntakeRecProp $rec 'typed_status')
    $vs = [string](Get-JobIntakeRecProp $rec 'validation_status')
    if ($agent -ne 'SUCCEEDED' -or $typed -ne 'SUCCEEDED' -or $vs -ne 'PASSED') {
        return [pscustomobject]@{ Ok = $false; Reason = 'AGENT_TYPED_NOT_SUCCEEDED' }
    }
    $notified = Get-JobIntakeRecProp $rec 'approval_action_notified'
    if ($notified -ne 'True' -and $notified -ne 'true' -and $notified -ne $true) {
        return [pscustomobject]@{ Ok = $false; Reason = 'APPROVAL_NOT_NOTIFIED' }
    }
    $foreign = Test-SingleJobExecutionScopeForeignActiveWorker -RepoRoot $RepoRoot
    if ([bool]$foreign.Blocked) {
        return [pscustomobject]@{ Ok = $false; Reason = [string]$foreign.Reason; Certainty = [string]$foreign.Certainty }
    }
    if ([string]$foreign.Certainty -eq 'UNKNOWN') {
        return [pscustomobject]@{ Ok = $false; Reason = 'WORKER_AFFILIATION_UNKNOWN' }
    }
    if ([string]$foreign.Reason -eq 'ACTIVE_IN_SCOPE') {
        return [pscustomobject]@{ Ok = $false; Reason = 'SELECTED_WORKER_ACTIVE' }
    }
    $spool = Test-SingleJobExecutionScopeApprovalWaitSpoolsIdle -RepoRoot $RepoRoot
    if (-not [bool]$spool.Ok) {
        return [pscustomobject]@{ Ok = $false; Reason = [string]$spool.Reason; Count = [int]$spool.Count }
    }
    if (-not (Get-Command Read-ApprovalState -ErrorAction SilentlyContinue)) {
        return [pscustomobject]@{ Ok = $false; Reason = 'APPROVAL_HELPER_UNAVAILABLE' }
    }
    $apprPath = Get-SingleJobExecutionScopeApprovalStatePath -RepoRoot $RepoRoot
    $appr = Read-ApprovalState -Path $apprPath
    $jobId = [string]$script:SingleJobExecutionScopeJobId
    if ($null -eq $appr -or $null -eq $appr.jobs -or -not $appr.jobs.ContainsKey($jobId)) {
        return [pscustomobject]@{ Ok = $false; Reason = 'APPROVAL_MISSING' }
    }
    $row = $appr.jobs[$jobId]
    $status = [string](Get-JobProperty $row 'status')
    $usedRaw = Get-JobProperty $row 'used'
    $used = ($usedRaw -eq $true -or [string]$usedRaw -eq 'True')
    $bound = [string](Get-JobProperty $row 'job_sha256')
    $expRaw = [string](Get-JobProperty $row 'expires_at')
    if ($status -ne 'PENDING_APPROVAL') {
        return [pscustomobject]@{ Ok = $false; Reason = 'APPROVAL_NOT_PENDING'; Status = $status }
    }
    if ($used) {
        return [pscustomobject]@{ Ok = $false; Reason = 'APPROVAL_ALREADY_USED' }
    }
    if ([string]::IsNullOrWhiteSpace($bound) -or
        $bound.ToUpperInvariant() -cne $script:SingleJobExecutionScopeExpectedLiveContentHash) {
        return [pscustomobject]@{ Ok = $false; Reason = 'APPROVAL_HASH_MISMATCH' }
    }
    if ([string]::IsNullOrWhiteSpace($expRaw)) {
        return [pscustomobject]@{ Ok = $false; Reason = 'APPROVAL_EXPIRES_MISSING' }
    }
    try {
        $exp = [datetime]::Parse($expRaw, $null, [System.Globalization.DateTimeStyles]::RoundtripKind)
    }
    catch {
        return [pscustomobject]@{ Ok = $false; Reason = 'APPROVAL_EXPIRES_UNPARSEABLE' }
    }
    $now = Get-SingleJobExecutionScopeUtcNow
    if ($now -ge $exp.ToUniversalTime()) {
        return [pscustomobject]@{ Ok = $false; Reason = 'APPROVAL_ALREADY_EXPIRED' }
    }
    return [pscustomobject]@{
        Ok = $true; Reason = 'ELIGIBLE'; ExpiresUtc = $exp.ToUniversalTime(); Status = $status
    }
}

function Enter-SingleJobExecutionScopeApprovalWait {
    param([string]$RepoRoot)
    $elig = Test-SingleJobExecutionScopeApprovalWaitEligible -RepoRoot $RepoRoot
    if (-not [bool]$elig.Ok) {
        return [pscustomobject]@{ Ok = $false; Reason = [string]$elig.Reason; Entered = $false }
    }
    # Copy existing expires_at only — never refresh / resend / forge.
    $script:SingleJobExecutionScopeApprovalWaitExpiresUtc = [datetime]$elig.ExpiresUtc
    $script:SingleJobExecutionScopeApprovalWaitActive = $true
    return [pscustomobject]@{
        Ok = $true; Reason = 'ENTERED'; Entered = $true
        ExpiresUtc = ([datetime]$script:SingleJobExecutionScopeApprovalWaitExpiresUtc).ToUniversalTime().ToString('o')
        DevDeadlineUtc = $(if ($null -ne $script:SingleJobExecutionScopeDeadlineUtc) {
                ([datetime]$script:SingleJobExecutionScopeDeadlineUtc).ToUniversalTime().ToString('o')
            } else { '' })
    }
}

function Test-SingleJobExecutionScopeApprovalWaitStop {
    param([string]$RepoRoot)
    if (-not [bool]$script:SingleJobExecutionScopeApprovalWaitActive) {
        return [pscustomobject]@{ Stop = $false; Reason = 'APPROVAL_WAIT_INACTIVE'; RemainingSec = -1 }
    }
    if ($null -eq $script:SingleJobExecutionScopeApprovalWaitExpiresUtc) {
        return [pscustomobject]@{ Stop = $true; Reason = 'APPROVAL_WAIT_EXPIRES_UNSET'; RemainingSec = 0 }
    }
    $now = Get-SingleJobExecutionScopeUtcNow
    $exp = [datetime]$script:SingleJobExecutionScopeApprovalWaitExpiresUtc
    $remain = [int][Math]::Floor(($exp - $now).TotalSeconds)
    if ($remain -le 0) {
        return [pscustomobject]@{ Stop = $true; Reason = 'APPROVAL_WAIT_EXPIRED'; RemainingSec = 0 }
    }
    if (Get-Command Read-ApprovalState -ErrorAction SilentlyContinue) {
        $appr = Read-ApprovalState -Path (Get-SingleJobExecutionScopeApprovalStatePath -RepoRoot $RepoRoot)
        $jobId = [string]$script:SingleJobExecutionScopeJobId
        if ($null -eq $appr -or $null -eq $appr.jobs -or -not $appr.jobs.ContainsKey($jobId)) {
            return [pscustomobject]@{ Stop = $true; Reason = 'APPROVAL_MISSING'; RemainingSec = $remain }
        }
        $row = $appr.jobs[$jobId]
        $status = [string](Get-JobProperty $row 'status')
        if ($status -eq 'REJECTED') {
            return [pscustomobject]@{ Stop = $true; Reason = 'APPROVAL_REJECTED'; RemainingSec = $remain }
        }
        $bound = [string](Get-JobProperty $row 'job_sha256')
        if (-not [string]::IsNullOrWhiteSpace($bound) -and
            $bound.ToUpperInvariant() -cne $script:SingleJobExecutionScopeExpectedLiveContentHash) {
            return [pscustomobject]@{ Stop = $true; Reason = 'APPROVAL_HASH_MISMATCH'; RemainingSec = $remain }
        }
    }
    return [pscustomobject]@{ Stop = $false; Reason = ''; RemainingSec = $remain }
}

function Get-SingleJobExecutionScopeApprovalWaitCyclePlan {
    <#
      Host phase plan. Approval-wait: Receive + PAC (+ lifecycle advance for COMPLETED) only.
      Intake enqueue / Agent / Typed / approval resend are not invoked.
    #>
    if ([bool]$script:SingleJobExecutionScopeApprovalWaitActive) {
        return [pscustomobject]@{
            Mode                 = 'APPROVAL_WAIT'
            RunReceive           = $true
            RunJobIntake         = $false
            RunTypedBridge       = $false
            RunAgentBridge       = $false
            RunLifecycleCont     = $false
            RunApprovalCont      = $false
            RunPostApprovalCont  = $true
            RunAdvanceLifecycle  = $true
        }
    }
    return [pscustomobject]@{
        Mode                 = 'FULL'
        RunReceive           = $true
        RunJobIntake         = $true
        RunTypedBridge       = $true
        RunAgentBridge       = $true
        RunLifecycleCont     = $true
        RunApprovalCont      = $true
        RunPostApprovalCont  = $true
        RunAdvanceLifecycle  = $true
    }
}
