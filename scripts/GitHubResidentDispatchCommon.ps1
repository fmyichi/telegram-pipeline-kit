<#
.SYNOPSIS
  Opt-in resident GitHub Job dispatcher (deny-only orchestration).

.DESCRIPTION
  Activates against a fixed trusted workspace for the bound repository.
  Records an auditable baseline of tip Job identities/hashes (not forged lifecycle),
  durably queues Jobs that appear after activation (commit-interval aware), and
  launches the existing SingleJob Control Plane Host one Job at a time with
  -SingleJobId + -ExpectedLiveContentHash + -SingleJobApprovalWait.

  Does not own Agent execution, Apply, or publication. Does not clear foreign workers.
  Does not rewind approval offsets.

  DISPATCH-027: before launching a selected Job, requests a Telegram EXECUTION approval
  bound to the exact content hash and does one scoped Receive (-SingleJobId) while no
  child Host runs. The child Host parks the READY result at AWAITING_PUBLICATION_DECISION;
  publication runs only after the operator's local decision (Publish-GitHubResidentReadyJob.ps1)
  or is undone by Discard-GitHubResidentReadyJob.ps1.
#>

Set-StrictMode -Version Latest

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
    throw 'RepoBindingCommon must be available before GitHubResidentDispatchCommon'
}
$script:GitHubResidentDispatchExpectedRepo = [string]$script:PipelineRepoBindingDefaultRepo
$script:GitHubResidentDispatchOriginRef = 'origin/main'
$script:GitHubResidentDispatchSkipFetch = $false
$script:GitHubResidentDispatchHostScriptOverride = ''
$script:GitHubResidentDispatchTrustOverride = $null  # $true / $false / $null=probe
$script:GitHubResidentDispatchStateDirOverride = ''
$script:GitHubResidentDispatchUtcNowOverride = $null
# Bounded wait after terminal lifecycle for notify flags (seconds). Named; not a buried magic constant.
$script:GitHubResidentDispatchNotifyWaitTimeoutSec = 900
# DISPATCH-011: fixture/dry-run for selection-cleanliness Telegram notice.
$script:GitHubResidentDispatchSelectionNotifyDryRun = $false
# DISPATCH-007: fixture/dry-run for sync fast-forward blockage Telegram notice.
$script:GitHubResidentDispatchSyncFfNotifyDryRun = $false
# DISPATCH-011: validation-only hook to force MATERIALIZE_WRITE_FAILED without foreign porcelain.
$script:GitHubResidentDispatchMaterializeForceWriteFail = $false
# DISPATCH-027: selection-time execution gate. Invokers are validation hooks
# (scriptblock: notify RepoRoot JobId Sha PaperText / receive RepoRoot JobId Sha).
$script:GitHubResidentDispatchScriptDir = $PSScriptRoot
$script:GitHubResidentDispatchExecGateNotifyInvoker = $null
$script:GitHubResidentDispatchExecGateReceiveInvoker = $null
# Last EXECUTION_GATE_RECEIVE (ok, reason) per job+hash for this process. Not persisted.
$script:GitHubResidentDispatchExecGateReceiveLog = @{}
$script:GitHubResidentDispatchExecGateNotifyDryRun = $false
$script:GitHubResidentDispatchExecGateReceiveDisabled = $false
# Isolation fixtures only: skip Telegram notify/receive and allow launch without a gate row.
# VAL_EXECGATE_* clears this and seeds real approve/reject rows.
$script:GitHubResidentDispatchExecGateAutoApprove = $false
# DISPATCH-034 Change 3: editor MCP probe hooks (fixtures / HttpListener stub).
$script:GitHubResidentDispatchEditorProbeInvoker = $null
$script:GitHubResidentDispatchEditorProbeUrlOverride = ''
# DISPATCH-028/029: resilience + lifecycle visibility notices (production: send for real).
$script:GitHubResidentDispatchResilienceNotifyDryRun = $false
$script:GitHubResidentDispatchLifecycleNotifyDryRun = $false
# DISPATCH-085: fixture stand-in for getUpdates. Null in production.
# Scriptblock: RepoRoot, Offset → { Ok; Reason; Updates }.
$script:GitHubResidentDispatchTelegramPollInvoker = $null
# DISPATCH-088: fixture stand-in for editMessageReplyMarkup. Null in production.
# Scriptblock: RepoRoot, JobId, ChatId, MessageId, MarkupJson → { Ok; Reason }.
$script:GitHubResidentDispatchReleaseKeyboardInvoker = $null

$script:GitHubResidentDispatchPublicationDecisionCommon = Join-Path $PSScriptRoot 'PublicationDecisionCommon.ps1'
if (Test-Path -LiteralPath $script:GitHubResidentDispatchPublicationDecisionCommon) {
    . $script:GitHubResidentDispatchPublicationDecisionCommon
}

# Isolation env (child Start-*.ps1 process cannot inherit $script: overrides).
if ([string]$env:RESIDENT_DISPATCH_SKIP_FETCH -eq '1') {
    $script:GitHubResidentDispatchSkipFetch = $true
}
if ([string]$env:RESIDENT_DISPATCH_SELECTION_NOTIFY_DRY_RUN -eq '1') {
    $script:GitHubResidentDispatchSelectionNotifyDryRun = $true
}
if ([string]$env:RESIDENT_DISPATCH_SYNC_FF_NOTIFY_DRY_RUN -eq '1') {
    $script:GitHubResidentDispatchSyncFfNotifyDryRun = $true
}
if ([string]$env:RESIDENT_DISPATCH_EXEC_GATE_NOTIFY_DRY_RUN -eq '1') {
    $script:GitHubResidentDispatchExecGateNotifyDryRun = $true
}
if ([string]$env:RESIDENT_DISPATCH_EXEC_GATE_RECEIVE_DISABLED -eq '1') {
    $script:GitHubResidentDispatchExecGateReceiveDisabled = $true
}
if ([string]$env:RESIDENT_DISPATCH_RESILIENCE_NOTIFY_DRY_RUN -eq '1') {
    $script:GitHubResidentDispatchResilienceNotifyDryRun = $true
}
if ([string]$env:RESIDENT_DISPATCH_LIFECYCLE_NOTIFY_DRY_RUN -eq '1') {
    $script:GitHubResidentDispatchLifecycleNotifyDryRun = $true
}
if (-not [string]::IsNullOrWhiteSpace([string]$env:RESIDENT_DISPATCH_HOST_SCRIPT)) {
    $script:GitHubResidentDispatchHostScriptOverride = [string]$env:RESIDENT_DISPATCH_HOST_SCRIPT
}
if (-not [string]::IsNullOrWhiteSpace([string]$env:RESIDENT_DISPATCH_STATE_DIR)) {
    $script:GitHubResidentDispatchStateDirOverride = [string]$env:RESIDENT_DISPATCH_STATE_DIR
}
if ([string]$env:RESIDENT_DISPATCH_TRUST_OVERRIDE -eq '1') {
    $script:GitHubResidentDispatchTrustOverride = $true
}
elseif ([string]$env:RESIDENT_DISPATCH_TRUST_OVERRIDE -eq '0') {
    $script:GitHubResidentDispatchTrustOverride = $false
}
if (-not [string]::IsNullOrWhiteSpace([string]$env:RESIDENT_DISPATCH_ORIGIN_REF)) {
    $script:GitHubResidentDispatchOriginRef = [string]$env:RESIDENT_DISPATCH_ORIGIN_REF
}
if (-not [string]::IsNullOrWhiteSpace([string]$env:RESIDENT_DISPATCH_NOTIFY_WAIT_TIMEOUT_SEC)) {
    $n = 0
    if ([int]::TryParse([string]$env:RESIDENT_DISPATCH_NOTIFY_WAIT_TIMEOUT_SEC, [ref]$n) -and $n -gt 0) {
        $script:GitHubResidentDispatchNotifyWaitTimeoutSec = $n
    }
}

function Get-GitHubResidentDispatchNotifyWaitTimeoutSec {
    $n = 0
    try { $n = [int]$script:GitHubResidentDispatchNotifyWaitTimeoutSec } catch { $n = 0 }
    if ($n -le 0) { return 900 }
    return $n
}

function Get-GitHubResidentDispatchUtcNow {
    if ($null -ne $script:GitHubResidentDispatchUtcNowOverride) {
        return [datetime]$script:GitHubResidentDispatchUtcNowOverride
    }
    return [datetime]::UtcNow
}

function Get-GitHubResidentDispatchDir {
    param([Parameter(Mandatory = $true)][string]$RepoRoot)
    if (-not [string]::IsNullOrWhiteSpace($script:GitHubResidentDispatchStateDirOverride)) {
        $dir = [string]$script:GitHubResidentDispatchStateDirOverride
        if (-not (Test-Path -LiteralPath $dir)) {
            New-Item -ItemType Directory -Force -Path $dir | Out-Null
        }
        return $dir
    }
    $dir = Join-Path $RepoRoot '.pipeline-local\github-resident-dispatch'
    if (-not (Test-Path -LiteralPath $dir)) {
        New-Item -ItemType Directory -Force -Path $dir | Out-Null
    }
    return $dir
}

function Get-GitHubResidentDispatchStatePath {
    param([Parameter(Mandatory = $true)][string]$RepoRoot)
    return (Join-Path (Get-GitHubResidentDispatchDir -RepoRoot $RepoRoot) 'state.json')
}

function Get-GitHubResidentDispatchBaselinePath {
    param([Parameter(Mandatory = $true)][string]$RepoRoot)
    return (Join-Path (Get-GitHubResidentDispatchDir -RepoRoot $RepoRoot) 'baseline.json')
}

function Get-GitHubResidentDispatchQueuePath {
    param([Parameter(Mandatory = $true)][string]$RepoRoot)
    return (Join-Path (Get-GitHubResidentDispatchDir -RepoRoot $RepoRoot) 'queue.json')
}

function Get-GitHubResidentDispatchLockPath {
    param([Parameter(Mandatory = $true)][string]$RepoRoot)
    return (Join-Path (Get-GitHubResidentDispatchDir -RepoRoot $RepoRoot) 'resident.lock')
}

function Get-GitHubResidentDispatchLogPath {
    param([Parameter(Mandatory = $true)][string]$RepoRoot)
    $logDir = Join-Path (Get-GitHubResidentDispatchDir -RepoRoot $RepoRoot) 'logs'
    if (-not (Test-Path -LiteralPath $logDir)) {
        New-Item -ItemType Directory -Force -Path $logDir | Out-Null
    }
    return (Join-Path $logDir 'resident-dispatch.log')
}

function Write-GitHubResidentDispatchBestEffortLine {
    <#
      DISPATCH-028: append one line with ReadWrite sharing; retry briefly; never throw.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][string]$Line
    )
    try {
        $dir = Split-Path -Parent $Path
        if (-not [string]::IsNullOrWhiteSpace($dir) -and -not (Test-Path -LiteralPath $dir)) {
            New-Item -ItemType Directory -Force -Path $dir | Out-Null
        }
    }
    catch { }
    $payload = $Line + [Environment]::NewLine
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($payload)
    for ($attempt = 0; $attempt -lt 3; $attempt++) {
        try {
            $fs = [System.IO.File]::Open(
                $Path,
                [System.IO.FileMode]::Append,
                [System.IO.FileAccess]::Write,
                [System.IO.FileShare]::ReadWrite)
            try {
                $fs.Write($bytes, 0, $bytes.Length)
                $fs.Flush()
            }
            finally { $fs.Dispose() }
            return
        }
        catch {
            Start-Sleep -Milliseconds 100
        }
    }
}

function Write-GitHubResidentDispatchLog {
    param([Parameter(Mandatory = $true)][string]$RepoRoot, [Parameter(Mandatory = $true)][string]$Message)
    try {
        $path = Get-GitHubResidentDispatchLogPath -RepoRoot $RepoRoot
        $line = '{0} {1}' -f (Get-GitHubResidentDispatchUtcNow).ToString('o'), $Message
        Write-GitHubResidentDispatchBestEffortLine -Path $path -Line $line
    }
    catch { }
}

function ConvertTo-GitHubResidentDispatchHashtable {
    param($Obj)
    if ($null -eq $Obj) { return @{} }
    if ($Obj -is [hashtable]) { return $Obj }
    if ($Obj -is [System.Collections.IDictionary]) {
        $h = @{}
        foreach ($k in @($Obj.Keys)) { $h[[string]$k] = $Obj[$k] }
        return $h
    }
    $h = @{}
    foreach ($p in @($Obj.PSObject.Properties)) {
        $h[$p.Name] = $p.Value
    }
    return $h
}

function Get-GitHubResidentDispatchProp {
    param($Obj, [string]$Name, $Default = $null)
    if ($null -eq $Obj) { return $Default }
    if ($Obj -is [System.Collections.IDictionary]) {
        if ($Obj.Contains($Name)) { return $Obj[$Name] }
        return $Default
    }
    if ($null -ne $Obj.PSObject.Properties[$Name]) {
        return $Obj.PSObject.Properties[$Name].Value
    }
    return $Default
}

function Save-GitHubResidentDispatchJson {
    <#
      Crash-safe replace: write *.tmp then Move-Item over the target (same volume).
    #>
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)]$Object
    )
    $dir = Split-Path -Parent $Path
    if (-not (Test-Path -LiteralPath $dir)) {
        New-Item -ItemType Directory -Force -Path $dir | Out-Null
    }
    $json = ($Object | ConvertTo-Json -Depth 12)
    $utf8 = New-Object System.Text.UTF8Encoding $false
    $tmp = $Path + '.tmp'
    [System.IO.File]::WriteAllText($tmp, $json + "`n", $utf8)
    Move-Item -LiteralPath $tmp -Destination $Path -Force
}

function Read-GitHubResidentDispatchJson {
    param([Parameter(Mandatory = $true)][string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return $null }
    $raw = Get-Content -LiteralPath $Path -Raw -Encoding UTF8
    if ([string]::IsNullOrWhiteSpace($raw)) { return $null }
    return ($raw | ConvertFrom-Json)
}

function New-GitHubResidentDispatchEmptyState {
    return [pscustomobject]@{
        schema_version                 = 1
        component                      = 'github-resident-dispatch'
        activated                      = $false
        shutdown                       = $false
        status                         = 'IDLE'
        reason                         = ''
        expected_repo                  = $script:GitHubResidentDispatchExpectedRepo
        binding_source                 = 'default'
        baseline_origin_sha            = ''
        last_seen_origin_sha           = ''
        tip_origin_sha                 = ''
        selected_job_id                = ''
        selected_content_sha256        = ''
        selected_child_pid             = 0
        selected_started_at            = ''
        selected_child_start_time_utc  = ''
        selected_child_exe             = ''
        selected_child_host_script     = ''
        selected_child_args_fp         = ''
        selected_child_cmdline_fp      = ''
        selected_start_intent_at       = ''
        selected_start_intent_phase    = ''
        selected_terminal_observed_at  = ''
        selected_terminal_lifecycle    = ''
        last_materialized_job_id       = ''
        last_materialized_content_sha256 = ''
        last_materialized_tip_sha      = ''
        last_materialized_at           = ''
        last_materialized_cleanup_job_id = ''
        last_materialized_cleanup_path = ''
        last_materialized_cleanup_expected_sha256 = ''
        last_materialized_cleanup_actual_sha256 = ''
        last_materialized_cleanup_reason = ''
        last_materialized_cleanup_outcome = ''
        last_materialized_cleanup_at   = ''
        consecutive_cycle_errors       = 0
        last_error                     = ''
        last_error_at                  = ''
        updated_at                     = (Get-GitHubResidentDispatchUtcNow).ToString('o')
    }
}

function New-GitHubResidentDispatchEmptyQueue {
    return [pscustomobject]@{
        schema_version = 1
        items          = @()
        updated_at     = (Get-GitHubResidentDispatchUtcNow).ToString('o')
    }
}

function Read-GitHubResidentDispatchState {
    param([Parameter(Mandatory = $true)][string]$RepoRoot)
    $obj = Read-GitHubResidentDispatchJson -Path (Get-GitHubResidentDispatchStatePath -RepoRoot $RepoRoot)
    if ($null -eq $obj) { return (New-GitHubResidentDispatchEmptyState) }
    return $obj
}

function Save-GitHubResidentDispatchState {
    param([Parameter(Mandatory = $true)][string]$RepoRoot, [Parameter(Mandatory = $true)]$State)
    $h = ConvertTo-GitHubResidentDispatchHashtable $State
    $h['updated_at'] = (Get-GitHubResidentDispatchUtcNow).ToString('o')
    Save-GitHubResidentDispatchJson -Path (Get-GitHubResidentDispatchStatePath -RepoRoot $RepoRoot) -Object $h
}

function Read-GitHubResidentDispatchBaseline {
    param([Parameter(Mandatory = $true)][string]$RepoRoot)
    return (Read-GitHubResidentDispatchJson -Path (Get-GitHubResidentDispatchBaselinePath -RepoRoot $RepoRoot))
}

function Read-GitHubResidentDispatchQueue {
    param([Parameter(Mandatory = $true)][string]$RepoRoot)
    $obj = Read-GitHubResidentDispatchJson -Path (Get-GitHubResidentDispatchQueuePath -RepoRoot $RepoRoot)
    if ($null -eq $obj) { return (New-GitHubResidentDispatchEmptyQueue) }
    return $obj
}

function Save-GitHubResidentDispatchQueue {
    param([Parameter(Mandatory = $true)][string]$RepoRoot, [Parameter(Mandatory = $true)]$Queue)
    $h = ConvertTo-GitHubResidentDispatchHashtable $Queue
    $h['updated_at'] = (Get-GitHubResidentDispatchUtcNow).ToString('o')
    if ($null -eq $h['items']) { $h['items'] = @() }
    Save-GitHubResidentDispatchJson -Path (Get-GitHubResidentDispatchQueuePath -RepoRoot $RepoRoot) -Object $h
}

function Test-GitHubResidentDispatchProcessAlive {
    param([int]$ProcessId)
    if ($ProcessId -le 0) { return $false }
    try {
        $p = Get-Process -Id $ProcessId -ErrorAction Stop
        return ($null -ne $p)
    }
    catch {
        return $false
    }
}

# DISPATCH-084: freshness bound for dispatcher liveness. Dispatcher cycles are a few
# seconds; the watchdog task repeats every 5 minutes, so two intervals are 600s.
# 480s is inside that cap and far above one cycle.
$script:GitHubResidentDispatcherStateFreshnessBoundSeconds = 480

function Get-GitHubResidentDispatcherStateFreshnessBoundSeconds {
    return [int]$script:GitHubResidentDispatcherStateFreshnessBoundSeconds
}

function Get-GitHubResidentDispatcherLiveness {
    <#
      DISPATCH-084: alive iff the lock file names a running pid AND state.json
      updated_at is within the freshness bound. The process command line is not an input.
      Kind: ALIVE, HUNG (live pid, stale or unreadable updated_at), DEAD (no lock or dead pid).
    #>
    param(
        [Parameter(Mandatory = $true)][string]$RepoRoot,
        [int]$FreshnessBoundSeconds = -1
    )
    $bound = $FreshnessBoundSeconds
    if ($bound -lt 0) { $bound = (Get-GitHubResidentDispatcherStateFreshnessBoundSeconds) }
    $none = {
        param([string]$Kind, [string]$Reason, [int]$LockPid, [bool]$Fresh)
        return [pscustomobject]@{
            Kind = $Kind; Reason = $Reason; Pid = $LockPid; Fresh = $Fresh; BoundSeconds = $bound
        }
    }
    $lockPath = Get-GitHubResidentDispatchLockPath -RepoRoot $RepoRoot
    if (-not (Test-Path -LiteralPath $lockPath)) {
        return (& $none 'DEAD' 'NO_LOCK' 0 $false)
    }
    $raw = ''
    try { $raw = Get-Content -LiteralPath $lockPath -Raw -Encoding UTF8 } catch { $raw = '' }
    $lockPid = 0
    if ($raw -match 'pid\s*=\s*(\d+)') { $lockPid = [int]$Matches[1] }
    $pidAlive = Test-GitHubResidentDispatchProcessAlive -ProcessId $lockPid
    $fresh = $false
    $statePath = Get-GitHubResidentDispatchStatePath -RepoRoot $RepoRoot
    if (Test-Path -LiteralPath $statePath) {
        $updated = ''
        try {
            $st = Read-GitHubResidentDispatchState -RepoRoot $RepoRoot
            $updated = [string](Get-GitHubResidentDispatchProp $st 'updated_at' '')
        }
        catch { $updated = '' }
        if (-not [string]::IsNullOrWhiteSpace($updated)) {
            try {
                $parsed = [datetimeoffset]::Parse(
                    $updated,
                    [System.Globalization.CultureInfo]::InvariantCulture,
                    [System.Globalization.DateTimeStyles]::RoundtripKind)
                $age = ([datetimeoffset]::UtcNow - $parsed).TotalSeconds
                if ($age -le $bound) { $fresh = $true }
            }
            catch { $fresh = $false }
        }
    }
    if ($pidAlive -and $fresh) { return (& $none 'ALIVE' 'FRESH' $lockPid $true) }
    if ($pidAlive) { return (& $none 'HUNG' 'STATE_STALE' $lockPid $false) }
    $why = if ($lockPid -le 0) { 'LOCK_PID_MISSING' } else { 'PID_NOT_RUNNING' }
    return (& $none 'DEAD' $why $lockPid $fresh)
}

function Acquire-GitHubResidentDispatchLock {
    <#
      Atomic CreateNew lock. Stale (dead pid) locks are removed once, then CreateNew retried.
    #>
    param([Parameter(Mandatory = $true)][string]$RepoRoot)
    $lockPath = Get-GitHubResidentDispatchLockPath -RepoRoot $RepoRoot
    $payload = @(
        ('pid={0}' -f $PID)
        ('started_at={0}' -f (Get-GitHubResidentDispatchUtcNow).ToString('o'))
        ('host={0}' -f $env:COMPUTERNAME)
        'component=github-resident-dispatch'
    ) -join "`n"
    $utf8 = New-Object System.Text.UTF8Encoding $false
    $bytes = $utf8.GetBytes($payload + "`n")

    function Write-NewLockFile {
        $fs = $null
        try {
            $fs = [System.IO.File]::Open(
                $lockPath,
                [System.IO.FileMode]::CreateNew,
                [System.IO.FileAccess]::Write,
                [System.IO.FileShare]::None
            )
            $fs.Write($bytes, 0, $bytes.Length)
            $fs.Flush()
            return $true
        }
        finally {
            if ($null -ne $fs) { $fs.Dispose() }
        }
    }

    for ($attempt = 0; $attempt -lt 2; $attempt++) {
        try {
            [void](Write-NewLockFile)
            return [pscustomobject]@{ Ok = $true; Reason = ''; LockPath = $lockPath }
        }
        catch {
            if (-not (Test-Path -LiteralPath $lockPath)) {
                return [pscustomobject]@{ Ok = $false; Reason = 'LOCK_CREATE_FAILED'; LockPath = $lockPath }
            }
            $raw = ''
            try { $raw = Get-Content -LiteralPath $lockPath -Raw -Encoding UTF8 } catch { $raw = '' }
            $oldPid = 0
            if ($raw -match 'pid\s*=\s*(\d+)') { $oldPid = [int]$Matches[1] }
            if ($oldPid -gt 0 -and (Test-GitHubResidentDispatchProcessAlive -ProcessId $oldPid)) {
                return [pscustomobject]@{ Ok = $false; Reason = ('LOCK_HELD_BY_PID=' + $oldPid); LockPath = $lockPath }
            }
            # Stale lock: remove once and retry CreateNew.
            Remove-Item -Force -LiteralPath $lockPath -ErrorAction SilentlyContinue
        }
    }
    return [pscustomobject]@{ Ok = $false; Reason = 'LOCK_HELD_OR_RACE'; LockPath = $lockPath }
}

function Release-GitHubResidentDispatchLock {
    param([Parameter(Mandatory = $true)][string]$LockPath)
    if (-not (Test-Path -LiteralPath $LockPath)) { return }
    try {
        $raw = Get-Content -LiteralPath $LockPath -Raw -Encoding UTF8
        if ($raw -match 'pid\s*=\s*(\d+)' -and [int]$Matches[1] -eq $PID) {
            Remove-Item -Force -LiteralPath $LockPath
        }
    }
    catch { }
}

function Invoke-GitHubResidentDispatchGit {
    param(
        [Parameter(Mandatory = $true)][string]$RepoRoot,
        [Parameter(Mandatory = $true)][string[]]$GitArgs
    )
    if (Get-Command Invoke-FinalizerGit -ErrorAction SilentlyContinue) {
        return (Invoke-FinalizerGit -RepoRoot $RepoRoot -GitArgs $GitArgs)
    }
    $safe = $RepoRoot -replace '\\', '/'
    $all = @('-c', ("safe.directory=$safe"), '-C', $RepoRoot) + $GitArgs
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    $output = & git @all 2>&1
    $code = $LASTEXITCODE
    $ErrorActionPreference = $prev
    $text = ($output | ForEach-Object { "$_" }) -join "`n"
    return [pscustomobject]@{ ExitCode = $code; Text = $text.TrimEnd(); Ok = ($code -eq 0) }
}

function Test-GitHubResidentDispatchRepoIdentity {
    param([Parameter(Mandatory = $true)][string]$RepoRoot)
    if (-not (Get-Command Get-PipelineRepoBinding -ErrorAction SilentlyContinue)) {
        return [pscustomobject]@{ Ok = $false; Reason = 'BINDING_HELPER_MISSING' }
    }
    $bind = Get-PipelineRepoBinding -RepoRoot $RepoRoot
    if (-not $bind.Ok) {
        return [pscustomobject]@{ Ok = $false; Reason = ('BINDING_' + $bind.Reason) }
    }
    $script:GitHubResidentDispatchExpectedRepo = [string]$bind.Repo
    if (-not (Get-Command Get-FinalizerRepoIdentity -ErrorAction SilentlyContinue)) {
        return [pscustomobject]@{ Ok = $false; Reason = 'IDENTITY_HELPER_MISSING' }
    }
    $id = Get-FinalizerRepoIdentity -RepoRoot $RepoRoot
    if (-not $id.Ok -or [string]$id.Identity -ne [string]$bind.Repo) {
        return [pscustomobject]@{ Ok = $false; Reason = 'REPO_IDENTITY_MISMATCH' }
    }
    return [pscustomobject]@{ Ok = $true; Reason = ''; Identity = [string]$id.Identity; BindingSource = [string]$bind.Source }
}

function Get-GitHubResidentDispatchCursorProjectSlug {
    param([Parameter(Mandatory = $true)][string]$RepoRoot)
    $norm = $RepoRoot.TrimEnd('\', '/')
    $norm = $norm -replace '^[A-Za-z]:', ''
    $norm = $norm.TrimStart('\', '/')
    $slug = ($norm -replace '[\\/:\s]', '-').ToLowerInvariant()
    return $slug
}

function Test-GitHubResidentDispatchWorkspaceTrust {
    <#
      Read-only probe for a saved Cursor workspace trust marker covering RepoRoot.
      Does not fabricate markers, force flags, or change settings.
    #>
    param([Parameter(Mandatory = $true)][string]$RepoRoot)
    if ($null -ne $script:GitHubResidentDispatchTrustOverride) {
        $ok = [bool]$script:GitHubResidentDispatchTrustOverride
        return [pscustomobject]@{
            Ok     = $ok
            Reason = $(if ($ok) { 'TRUST_OVERRIDE_TRUE' } else { 'TRUST_OVERRIDE_FALSE' })
            Path   = ''
        }
    }
    $normRoot = (Resolve-Path -LiteralPath $RepoRoot).Path.TrimEnd('\')
    $slug = Get-GitHubResidentDispatchCursorProjectSlug -RepoRoot $normRoot
    $marker = Join-Path $env:USERPROFILE (Join-Path '.cursor\projects' (Join-Path $slug '.workspace-trusted'))
    if (-not (Test-Path -LiteralPath $marker)) {
        # Also accept IDE-opened folder slug variants that match path suffix.
        $projRoot = Join-Path $env:USERPROFILE '.cursor\projects'
        $found = $false
        $foundPath = ''
        if (Test-Path -LiteralPath $projRoot) {
            foreach ($d in @(Get-ChildItem -LiteralPath $projRoot -Directory -ErrorAction SilentlyContinue)) {
                $m = Join-Path $d.FullName '.workspace-trusted'
                if (-not (Test-Path -LiteralPath $m)) { continue }
                try {
                    $j = Get-Content -LiteralPath $m -Raw -Encoding UTF8 | ConvertFrom-Json
                    $wp = [string]$j.workspacePath
                    if ([string]::IsNullOrWhiteSpace($wp)) { continue }
                    $wpNorm = $wp.TrimEnd('\')
                    if ($wpNorm -ieq $normRoot) {
                        $found = $true
                        $foundPath = $m
                        break
                    }
                }
                catch { }
            }
        }
        if (-not $found) {
            return [pscustomobject]@{ Ok = $false; Reason = 'TRUST_MARKER_ABSENT'; Path = $marker }
        }
        return [pscustomobject]@{ Ok = $true; Reason = 'TRUST_MARKER_MATCH'; Path = $foundPath }
    }
    try {
        $j = Get-Content -LiteralPath $marker -Raw -Encoding UTF8 | ConvertFrom-Json
        $wp = [string]$j.workspacePath
        if ([string]::IsNullOrWhiteSpace($wp)) {
            return [pscustomobject]@{ Ok = $false; Reason = 'TRUST_MARKER_PATH_MISSING'; Path = $marker }
        }
        if ($wp.TrimEnd('\') -ieq $normRoot) {
            return [pscustomobject]@{ Ok = $true; Reason = 'TRUST_MARKER_MATCH'; Path = $marker }
        }
        return [pscustomobject]@{ Ok = $false; Reason = 'TRUST_MARKER_PATH_MISMATCH'; Path = $marker }
    }
    catch {
        return [pscustomobject]@{ Ok = $false; Reason = 'TRUST_MARKER_UNREADABLE'; Path = $marker }
    }
}

function Get-GitHubResidentDispatchOriginTipSha {
    param([Parameter(Mandatory = $true)][string]$RepoRoot)
    $ref = [string]$script:GitHubResidentDispatchOriginRef
    if (-not $script:GitHubResidentDispatchSkipFetch) {
        $fetch = Invoke-GitHubResidentDispatchGit -RepoRoot $RepoRoot -GitArgs @('fetch', 'origin', '--prune')
        if ($fetch.ExitCode -ne 0) {
            return [pscustomobject]@{ Ok = $false; Reason = 'FETCH_FAILED'; Sha = ''; Detail = [string]$fetch.Text }
        }
    }
    $rev = Invoke-GitHubResidentDispatchGit -RepoRoot $RepoRoot -GitArgs @('rev-parse', $ref)
    if ($rev.ExitCode -ne 0 -or [string]::IsNullOrWhiteSpace($rev.Text)) {
        return [pscustomobject]@{ Ok = $false; Reason = 'TIP_RESOLVE_FAILED'; Sha = ''; Detail = [string]$rev.Text }
    }
    return [pscustomobject]@{ Ok = $true; Reason = ''; Sha = $rev.Text.Trim(); Detail = '' }
}

function Test-GitHubResidentDispatchRefAncestry {
    param(
        [Parameter(Mandatory = $true)][string]$RepoRoot,
        [Parameter(Mandatory = $true)][string]$Ancestor,
        [Parameter(Mandatory = $true)][string]$Descendant
    )
    if ([string]::IsNullOrWhiteSpace($Ancestor)) {
        return [pscustomobject]@{ Ok = $true; Reason = 'NO_PRIOR' }
    }
    if ($Ancestor -eq $Descendant) {
        return [pscustomobject]@{ Ok = $true; Reason = 'SAME' }
    }
    $mb = Invoke-GitHubResidentDispatchGit -RepoRoot $RepoRoot -GitArgs @(
        'merge-base', '--is-ancestor', $Ancestor, $Descendant
    )
    if ($mb.ExitCode -eq 0) {
        return [pscustomobject]@{ Ok = $true; Reason = 'ANCESTOR' }
    }
    return [pscustomobject]@{ Ok = $false; Reason = 'REF_REWIND_OR_DIVERGENCE' }
}

function Get-GitHubResidentDispatchSha256HexFromBytes {
    param([Parameter(Mandatory = $true)][byte[]]$Bytes)
    if ($null -eq $Bytes) { $Bytes = [byte[]]@() }
    $sha = [Security.Cryptography.SHA256]::Create()
    try {
        return ([BitConverter]::ToString($sha.ComputeHash($Bytes))).Replace('-', '').ToLowerInvariant()
    }
    finally {
        $sha.Dispose()
    }
}

function Get-GitHubResidentDispatchGitBlobBytes {
    <#
      Read canonical git blob bytes for <Ref>:<rel> without Trim / newline rewrite.
      Uses Process stdout BaseStream (not PowerShell string capture).
    #>
    param(
        [Parameter(Mandatory = $true)][string]$RepoRoot,
        [Parameter(Mandatory = $true)][string]$Spec
    )
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = 'git'
    $psi.Arguments = '-C "' + $RepoRoot + '" cat-file blob "' + $Spec + '"'
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.CreateNoWindow = $true
    $proc = New-Object System.Diagnostics.Process
    $proc.StartInfo = $psi
    [void]$proc.Start()
    $ms = New-Object System.IO.MemoryStream
    $proc.StandardOutput.BaseStream.CopyTo($ms)
    $err = $proc.StandardError.ReadToEnd()
    $proc.WaitForExit()
    if ($proc.ExitCode -ne 0) {
        return [pscustomobject]@{ Ok = $false; Bytes = [byte[]]@(); Reason = 'BLOB_READ_FAILED'; Detail = $err }
    }
    return [pscustomobject]@{ Ok = $true; Bytes = $ms.ToArray(); Reason = ''; Detail = '' }
}

function Get-GitHubResidentDispatchJobContentShaAtRef {
    param(
        [Parameter(Mandatory = $true)][string]$RepoRoot,
        [Parameter(Mandatory = $true)][string]$Ref,
        [Parameter(Mandatory = $true)][string]$JobId
    )
    $rel = 'jobs/inbox/' + $JobId + '.md'
    $spec = $Ref + ':' + $rel
    $blob = Get-GitHubResidentDispatchGitBlobBytes -RepoRoot $RepoRoot -Spec $spec
    if (-not $blob.Ok) {
        return [pscustomobject]@{
            Ok = $false; Reason = 'JOB_BLOB_ABSENT'; Sha256 = ''; Content = ''; RelPath = $rel; Bytes = [byte[]]@()
        }
    }
    $bytes = [byte[]]$blob.Bytes
    $sha = Get-GitHubResidentDispatchSha256HexFromBytes -Bytes $bytes
    # Decode for eligibility only; hash remains over raw bytes (no Trim / rewrite).
    # Strip UTF-8 BOM from decoded text so front-matter `\A---` matches; bytes/SHA unchanged.
    $content = [System.Text.Encoding]::UTF8.GetString($bytes)
    if ($content.Length -gt 0 -and [int][char]$content[0] -eq 0xFEFF) {
        $content = $content.Substring(1)
    }
    return [pscustomobject]@{
        Ok      = $true
        Reason  = ''
        Sha256  = $sha
        Content = $content
        RelPath = $rel
        Bytes   = $bytes
    }
}

function Test-GitHubResidentDispatchLiveShaParity {
    <#
      Compare canonical tip blob SHA to Get-LiveJobInboxSha256 (SingleJob live binding).
      Requires the Job file present on disk (checked-out tip or dispatcher-materialized).
    #>
    param(
        [Parameter(Mandatory = $true)][string]$RepoRoot,
        [Parameter(Mandatory = $true)][string]$JobId,
        [Parameter(Mandatory = $true)][string]$TipSha
    )
    $blob = Get-GitHubResidentDispatchJobContentShaAtRef -RepoRoot $RepoRoot -Ref $TipSha -JobId $JobId
    if (-not $blob.Ok) {
        return [pscustomobject]@{ Ok = $false; Reason = $blob.Reason; BlobSha = ''; LiveSha = '' }
    }
    if (-not (Get-Command Get-LiveJobInboxSha256 -ErrorAction SilentlyContinue)) {
        return [pscustomobject]@{ Ok = $false; Reason = 'LIVE_SHA_HELPER_MISSING'; BlobSha = $blob.Sha256; LiveSha = '' }
    }
    $live = Get-LiveJobInboxSha256 -RepoRoot $RepoRoot -JobId $JobId
    if (-not $live.Ok) {
        return [pscustomobject]@{ Ok = $false; Reason = $live.Reason; BlobSha = $blob.Sha256; LiveSha = '' }
    }
    $liveSha = ([string]$live.Sha256).ToLowerInvariant()
    if ($liveSha -ne $blob.Sha256) {
        return [pscustomobject]@{
            Ok = $false; Reason = 'BLOB_LIVE_SHA_MISMATCH'; BlobSha = $blob.Sha256; LiveSha = $liveSha
        }
    }
    return [pscustomobject]@{ Ok = $true; Reason = 'MATCH'; BlobSha = $blob.Sha256; LiveSha = $liveSha }
}

function Write-GitHubResidentDispatchMaterializedJobInboxFile {
    <#
      Materialize one selected Job inbox file from verified canonical blob bytes when absent on disk.
      Never overwrites an existing file. Atomic tmp+Move. Does not alter git checkout/branch.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$RepoRoot,
        [Parameter(Mandatory = $true)][string]$JobId,
        [Parameter(Mandatory = $true)][string]$TipSha,
        [Parameter(Mandatory = $true)][string]$ExpectedSha256,
        [Parameter(Mandatory = $true)][byte[]]$Bytes
    )
    $rel = 'jobs/inbox/' + $JobId + '.md'
    $full = Join-Path $RepoRoot ($rel -replace '/', '\')
    if (Test-Path -LiteralPath $full) {
        return [pscustomobject]@{
            Ok = $true; Written = $false; Reason = 'ALREADY_ON_DISK'; Path = $rel; Sha256 = ''
        }
    }
    if ($script:GitHubResidentDispatchMaterializeForceWriteFail -eq $true) {
        return [pscustomobject]@{
            Ok = $false; Written = $false; Reason = 'MATERIALIZE_WRITE_FAILED'
            Path = $rel; Sha256 = ''; Detail = 'forced_by_validation_hook'
        }
    }
    $expect = $ExpectedSha256.ToLowerInvariant()
    $sha = Get-GitHubResidentDispatchSha256HexFromBytes -Bytes $Bytes
    if ($sha -ne $expect) {
        return [pscustomobject]@{
            Ok = $false; Written = $false; Reason = 'MATERIALIZE_HASH_MISMATCH'; Path = $rel; Sha256 = $sha
        }
    }
    $dir = Split-Path -Parent $full
    try {
        if (-not (Test-Path -LiteralPath $dir)) {
            New-Item -ItemType Directory -Force -Path $dir | Out-Null
        }
        $tmp = $full + '.resident-materialize.tmp'
        if (Test-Path -LiteralPath $tmp) {
            Remove-Item -Force -LiteralPath $tmp -ErrorAction Stop
        }
        [IO.File]::WriteAllBytes($tmp, $Bytes)
        # Race: if another writer created the target between our exists-check and move, refuse overwrite.
        if (Test-Path -LiteralPath $full) {
            Remove-Item -Force -LiteralPath $tmp -ErrorAction SilentlyContinue
            return [pscustomobject]@{
                Ok = $true; Written = $false; Reason = 'ALREADY_ON_DISK'; Path = $rel; Sha256 = ''
            }
        }
        Move-Item -LiteralPath $tmp -Destination $full
    }
    catch {
        try { if (Test-Path -LiteralPath ($full + '.resident-materialize.tmp')) { Remove-Item -Force -LiteralPath ($full + '.resident-materialize.tmp') -ErrorAction SilentlyContinue } } catch { }
        return [pscustomobject]@{
            Ok = $false; Written = $false; Reason = 'MATERIALIZE_WRITE_FAILED'
            Path = $rel; Sha256 = $sha; Detail = $_.Exception.Message
        }
    }
    # Confirm on-disk bytes
    try {
        $disk = [IO.File]::ReadAllBytes($full)
        $diskSha = Get-GitHubResidentDispatchSha256HexFromBytes -Bytes $disk
        if ($diskSha -ne $expect) {
            return [pscustomobject]@{
                Ok = $false; Written = $true; Reason = 'MATERIALIZE_VERIFY_FAILED'; Path = $rel; Sha256 = $diskSha
            }
        }
    }
    catch {
        return [pscustomobject]@{
            Ok = $false; Written = $true; Reason = 'MATERIALIZE_VERIFY_FAILED'
            Path = $rel; Sha256 = ''; Detail = $_.Exception.Message
        }
    }
    Write-GitHubResidentDispatchLog -RepoRoot $RepoRoot -Message (
        "JOB_MATERIALIZED job={0} tip={1} sha={2} path={3}" -f $JobId, $TipSha, $expect, $rel)
    return [pscustomobject]@{
        Ok = $true; Written = $true; Reason = 'MATERIALIZED'; Path = $rel; Sha256 = $expect
    }
}

function Test-GitHubResidentDispatchPathTrackedInIndex {
    param(
        [Parameter(Mandatory = $true)][string]$RepoRoot,
        [Parameter(Mandatory = $true)][string]$RelPath
    )
    $rel = ($RelPath -replace '\\', '/').TrimStart('/')
    $r = Invoke-GitHubResidentDispatchGit -RepoRoot $RepoRoot -GitArgs @('ls-files', '--error-unmatch', '--', $rel)
    return ([int]$r.ExitCode -eq 0)
}

function Write-GitHubResidentDispatchMaterializedCleanupEvidence {
    <#
      Persist last cleanup/refusal evidence on dispatcher state + optional queue item fields + log.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$RepoRoot,
        [Parameter(Mandatory = $true)][string]$JobId,
        [Parameter(Mandatory = $true)][string]$Path,
        [string]$ExpectedSha256 = '',
        [string]$ActualSha256 = '',
        [Parameter(Mandatory = $true)][string]$Reason,
        [Parameter(Mandatory = $true)][string]$Outcome,
        [string]$ContentSha256 = ''
    )
    $state = Read-GitHubResidentDispatchState -RepoRoot $RepoRoot
    $h = ConvertTo-GitHubResidentDispatchHashtable $state
    $h['last_materialized_cleanup_job_id'] = $JobId
    $h['last_materialized_cleanup_path'] = $Path
    $h['last_materialized_cleanup_expected_sha256'] = ([string]$ExpectedSha256).ToLowerInvariant()
    $h['last_materialized_cleanup_actual_sha256'] = ([string]$ActualSha256).ToLowerInvariant()
    $h['last_materialized_cleanup_reason'] = $Reason
    $h['last_materialized_cleanup_outcome'] = $Outcome
    $h['last_materialized_cleanup_at'] = (Get-GitHubResidentDispatchUtcNow).ToString('o')
    Save-GitHubResidentDispatchState -RepoRoot $RepoRoot -State $h
    if (-not [string]::IsNullOrWhiteSpace($ContentSha256)) {
        $queue = Read-GitHubResidentDispatchQueue -RepoRoot $RepoRoot
        $queue = Update-GitHubResidentDispatchQueueItemFields -Queue $queue -JobId $JobId `
            -ContentSha256 $ContentSha256 -Set @{
            materialized_cleanup_outcome         = $Outcome
            materialized_cleanup_reason          = $Reason
            materialized_cleanup_expected_sha256 = ([string]$ExpectedSha256).ToLowerInvariant()
            materialized_cleanup_actual_sha256   = ([string]$ActualSha256).ToLowerInvariant()
            materialized_cleanup_path            = $Path
            materialized_cleanup_at              = [string]$h['last_materialized_cleanup_at']
        }
        Save-GitHubResidentDispatchQueue -RepoRoot $RepoRoot -Queue $queue
    }
    Write-GitHubResidentDispatchLog -RepoRoot $RepoRoot -Message (
        "MATERIALIZED_CLEANUP job={0} path={1} outcome={2} reason={3} expected={4} actual={5}" -f `
            $JobId, $Path, $Outcome, $Reason, $ExpectedSha256, $ActualSha256)
}

function Remove-GitHubResidentDispatchMaterializedJobPaper {
    <#
      Hash-verified removal of dispatcher-materialized jobs/inbox/<JobId>.md paper.
      Never deletes tracked files, other paths, or files with no recorded hash.
      On SHA mismatch: refuse deletion and record anomaly evidence.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$RepoRoot,
        [Parameter(Mandatory = $true)][string]$JobId,
        [Parameter(Mandatory = $true)][string]$ExpectedSha256,
        [Parameter(Mandatory = $true)][ValidateSet('terminal_cleanup', 'startup_sweep', 'selection_sweep')][string]$Reason,
        [string]$ContentSha256 = ''
    )
    $rel = 'jobs/inbox/' + $JobId + '.md'
    $full = Join-Path $RepoRoot ($rel -replace '/', '\')
    $expect = ([string]$ExpectedSha256).Trim().ToLowerInvariant()
    $bindSha = if (-not [string]::IsNullOrWhiteSpace($ContentSha256)) { $ContentSha256 } else { $expect }
    if (-not (Test-Path -LiteralPath $full)) {
        return [pscustomobject]@{
            Ok = $true; Removed = $false; Outcome = 'absent'; Reason = $Reason
            Path = $rel; ExpectedSha256 = $expect; ActualSha256 = ''
        }
    }
    if ([string]::IsNullOrWhiteSpace($expect) -or ($expect -notmatch '^[0-9a-f]{64}$')) {
        Write-GitHubResidentDispatchMaterializedCleanupEvidence -RepoRoot $RepoRoot -JobId $JobId `
            -Path $rel -ExpectedSha256 $expect -ActualSha256 '' -Reason $Reason `
            -Outcome 'refused_no_hash' -ContentSha256 $bindSha
        return [pscustomobject]@{
            Ok = $false; Removed = $false; Outcome = 'refused_no_hash'; Reason = $Reason
            Path = $rel; ExpectedSha256 = $expect; ActualSha256 = ''
        }
    }
    if (Test-GitHubResidentDispatchPathTrackedInIndex -RepoRoot $RepoRoot -RelPath $rel) {
        Write-GitHubResidentDispatchMaterializedCleanupEvidence -RepoRoot $RepoRoot -JobId $JobId `
            -Path $rel -ExpectedSha256 $expect -ActualSha256 '' -Reason $Reason `
            -Outcome 'refused_tracked' -ContentSha256 $bindSha
        return [pscustomobject]@{
            Ok = $true; Removed = $false; Outcome = 'refused_tracked'; Reason = $Reason
            Path = $rel; ExpectedSha256 = $expect; ActualSha256 = ''
        }
    }
    $actual = ''
    try {
        $actual = Get-GitHubResidentDispatchSha256HexFromBytes -Bytes ([IO.File]::ReadAllBytes($full))
    }
    catch {
        Write-GitHubResidentDispatchMaterializedCleanupEvidence -RepoRoot $RepoRoot -JobId $JobId `
            -Path $rel -ExpectedSha256 $expect -ActualSha256 '' -Reason $Reason `
            -Outcome 'refused_unreadable' -ContentSha256 $bindSha
        return [pscustomobject]@{
            Ok = $false; Removed = $false; Outcome = 'refused_unreadable'; Reason = $Reason
            Path = $rel; ExpectedSha256 = $expect; ActualSha256 = ''
        }
    }
    if ($actual -ne $expect) {
        Write-GitHubResidentDispatchMaterializedCleanupEvidence -RepoRoot $RepoRoot -JobId $JobId `
            -Path $rel -ExpectedSha256 $expect -ActualSha256 $actual -Reason $Reason `
            -Outcome 'refused_hash_mismatch' -ContentSha256 $bindSha
        return [pscustomobject]@{
            Ok = $false; Removed = $false; Outcome = 'refused_hash_mismatch'; Reason = $Reason
            Path = $rel; ExpectedSha256 = $expect; ActualSha256 = $actual
        }
    }
    try {
        Remove-Item -Force -LiteralPath $full -ErrorAction Stop
    }
    catch {
        Write-GitHubResidentDispatchMaterializedCleanupEvidence -RepoRoot $RepoRoot -JobId $JobId `
            -Path $rel -ExpectedSha256 $expect -ActualSha256 $actual -Reason $Reason `
            -Outcome 'refused_delete_failed' -ContentSha256 $bindSha
        return [pscustomobject]@{
            Ok = $false; Removed = $false; Outcome = 'refused_delete_failed'; Reason = $Reason
            Path = $rel; ExpectedSha256 = $expect; ActualSha256 = $actual; Detail = $_.Exception.Message
        }
    }
    Write-GitHubResidentDispatchMaterializedCleanupEvidence -RepoRoot $RepoRoot -JobId $JobId `
        -Path $rel -ExpectedSha256 $expect -ActualSha256 $actual -Reason $Reason `
        -Outcome 'removed' -ContentSha256 $bindSha
    return [pscustomobject]@{
        Ok = $true; Removed = $true; Outcome = 'removed'; Reason = $Reason
        Path = $rel; ExpectedSha256 = $expect; ActualSha256 = $actual
    }
}

function Invoke-GitHubResidentDispatchMaterializedInboxSweep {
    <#
      For every terminal queue item whose materialized inbox paper remains on disk,
      apply hash-verified removal. Skips the currently selected Job (still mid-run).
    #>
    param(
        [Parameter(Mandatory = $true)][string]$RepoRoot,
        [Parameter(Mandatory = $true)][ValidateSet('startup_sweep', 'selection_sweep')][string]$Reason
    )
    $state = Read-GitHubResidentDispatchState -RepoRoot $RepoRoot
    $skipId = [string](Get-GitHubResidentDispatchProp $state 'selected_job_id' '')
    $queue = Read-GitHubResidentDispatchQueue -RepoRoot $RepoRoot
    $results = New-Object System.Collections.Generic.List[object]
    foreach ($it in @($queue.items)) {
        $status = [string](Get-GitHubResidentDispatchProp $it 'status' '')
        if ($status -ne 'terminal') { continue }
        $jobId = [string](Get-GitHubResidentDispatchProp $it 'job_id' '')
        if ([string]::IsNullOrWhiteSpace($jobId)) { continue }
        if (-not [string]::IsNullOrWhiteSpace($skipId) -and $jobId -ceq $skipId) { continue }
        $hash = [string](Get-GitHubResidentDispatchProp $it 'content_sha256' '')
        $r = Remove-GitHubResidentDispatchMaterializedJobPaper -RepoRoot $RepoRoot -JobId $jobId `
            -ExpectedSha256 $hash -Reason $Reason -ContentSha256 $hash
        [void]$results.Add($r)
    }
    return [pscustomobject]@{
        Ok = $true; Reason = $Reason; Count = $results.Count; Results = @($results.ToArray())
    }
}

function Get-GitHubResidentDispatchArgsFingerprint {
    <#
      Canonical fingerprint form: UTF-8 SHA256 of the logical argv elements joined by
      U+0000 (NUL). Elements are the unquoted argument values (same order as launched).
      Shell quoting for ProcessStartInfo.Arguments is applied separately via
      Format-GitHubResidentDispatchProcessArguments and is NOT part of this digest.
    #>
    param([Parameter(Mandatory = $true)][string[]]$ArgList)
    $joined = ($ArgList -join "`0")
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($joined)
    return (Get-GitHubResidentDispatchSha256HexFromBytes -Bytes $bytes)
}

function Format-GitHubResidentDispatchProcessArguments {
    <#
      Compose a single ProcessStartInfo.Arguments / Start-Process -ArgumentList string
      from logical argv. Elements containing whitespace are double-quoted; embedded
      double-quotes are escaped as \". Mirrors Invoke-ControlPlaneHostOwnedPowerShellWait.
    #>
    param([Parameter(Mandatory = $true)][AllowEmptyCollection()][string[]]$ArgList)
    return (($ArgList | ForEach-Object {
                $s = [string]$_
                if ($s -match '\s') { '"{0}"' -f ($s -replace '"', '\"') } else { $s }
            }) -join ' ')
}

function ConvertTo-GitHubResidentDispatchUtcDateTime {
    <#
      Get-CimInstance Win32_Process.CreationDate is often [datetime];
      Get-WmiObject may yield a DMTF string. Accept both.
    #>
    param($Value)
    if ($null -eq $Value) { return $null }
    if ($Value -is [datetime]) {
        $dt = [datetime]$Value
        if ($dt.Kind -eq [DateTimeKind]::Utc) { return $dt }
        return $dt.ToUniversalTime()
    }
    $s = [string]$Value
    if ([string]::IsNullOrWhiteSpace($s)) { return $null }
    try {
        return [Management.ManagementDateTimeConverter]::ToDateTime($s).ToUniversalTime()
    }
    catch {
        try {
            return [datetime]::Parse($s, $null, [Globalization.DateTimeStyles]::RoundtripKind).ToUniversalTime()
        }
        catch { return $null }
    }
}

function Clear-GitHubResidentDispatchSelectionFields {
    param($State)
    $h = ConvertTo-GitHubResidentDispatchHashtable $State
    $h['selected_job_id'] = ''
    $h['selected_content_sha256'] = ''
    $h['selected_child_pid'] = 0
    $h['selected_started_at'] = ''
    $h['selected_child_start_time_utc'] = ''
    $h['selected_child_exe'] = ''
    $h['selected_child_host_script'] = ''
    $h['selected_child_args_fp'] = ''
    $h['selected_child_cmdline_fp'] = ''
    $h['selected_start_intent_at'] = ''
    $h['selected_start_intent_phase'] = ''
    $h['selected_terminal_observed_at'] = ''
    $h['selected_terminal_lifecycle'] = ''
    return [pscustomobject]$h
}

function Resume-GitHubResidentDispatchFromShutdown {
    <#
      Explicit resume: clear shutdown only. Does not reset baseline/queue/selection/attempts.
      Also clears non-sticky STOPPED (DISPATCH-028 error exits) back to ACTIVE.
    #>
    param([Parameter(Mandatory = $true)][string]$RepoRoot)
    $state = Read-GitHubResidentDispatchState -RepoRoot $RepoRoot
    if (-not [bool](Get-GitHubResidentDispatchProp $state 'activated' $false)) {
        return [pscustomobject]@{ Ok = $false; Reason = 'NOT_ACTIVATED' }
    }
    $h = ConvertTo-GitHubResidentDispatchHashtable $state
    $h['shutdown'] = $false
    $st = [string]$h['status']
    if ($st -eq 'SHUTDOWN' -or $st -eq 'STOPPED' -or $st -eq 'IDLE' -or [string]::IsNullOrWhiteSpace($st)) {
        $h['status'] = 'ACTIVE'
        $h['reason'] = 'RESUMED_FROM_SHUTDOWN'
    }
    elseif ($st -eq 'BLOCKED') {
        # Keep BLOCKED if ownership/hash reasons remain; only clear shutdown flag.
        $h['reason'] = 'RESUMED_FROM_SHUTDOWN'
    }
    else {
        $h['reason'] = 'RESUMED_FROM_SHUTDOWN'
    }
    $h['consecutive_cycle_errors'] = 0
    Save-GitHubResidentDispatchState -RepoRoot $RepoRoot -State $h
    $sweepResume = Invoke-GitHubResidentDispatchMaterializedInboxSweep -RepoRoot $RepoRoot -Reason 'startup_sweep'
    Write-GitHubResidentDispatchLog -RepoRoot $RepoRoot -Message 'RESUMED_FROM_SHUTDOWN'
    return [pscustomobject]@{ Ok = $true; Reason = 'RESUMED_FROM_SHUTDOWN'; MaterializedSweep = $sweepResume }
}

function Test-GitHubResidentDispatchOwnedChild {
    <#
      Ownership is PID + start time + exe + host script + job/hash args — not PID alone.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$RepoRoot,
        [Parameter(Mandatory = $true)]$State
    )
    $childPid = 0
    try { $childPid = [int](Get-GitHubResidentDispatchProp $State 'selected_child_pid' 0) } catch { $childPid = 0 }
    $jobId = [string](Get-GitHubResidentDispatchProp $State 'selected_job_id' '')
    $hash = [string](Get-GitHubResidentDispatchProp $State 'selected_content_sha256' '')
    $hostScript = [string](Get-GitHubResidentDispatchProp $State 'selected_child_host_script' '')
    $argsFp = [string](Get-GitHubResidentDispatchProp $State 'selected_child_args_fp' '')
    $expectStart = [string](Get-GitHubResidentDispatchProp $State 'selected_child_start_time_utc' '')
    $expectExe = [string](Get-GitHubResidentDispatchProp $State 'selected_child_exe' '')

    if ($childPid -le 0) {
        return [pscustomobject]@{ Ok = $false; Reason = 'NO_CHILD_PID'; Alive = $false; Certainty = 'ABSENT' }
    }
    if (-not (Test-GitHubResidentDispatchProcessAlive -ProcessId $childPid)) {
        return [pscustomobject]@{ Ok = $false; Reason = 'CHILD_NOT_ALIVE'; Alive = $false; Certainty = 'DEAD' }
    }
    $proc = $null
    try {
        $proc = Get-CimInstance Win32_Process -Filter ("ProcessId = $childPid") -ErrorAction Stop
    }
    catch {
        return [pscustomobject]@{ Ok = $false; Reason = 'CHILD_QUERY_FAILED'; Alive = $true; Certainty = 'UNKNOWN' }
    }
    if ($null -eq $proc) {
        return [pscustomobject]@{ Ok = $false; Reason = 'CHILD_QUERY_EMPTY'; Alive = $true; Certainty = 'UNKNOWN' }
    }
    $cmd = [string]$proc.CommandLine
    $exe = [string]$proc.ExecutablePath
    if ([string]::IsNullOrWhiteSpace($exe)) { $exe = [string]$proc.Name }
    if (-not [string]::IsNullOrWhiteSpace($expectExe) -and -not [string]::IsNullOrWhiteSpace($exe)) {
        if ([IO.Path]::GetFileName($exe).ToLowerInvariant() -ne [IO.Path]::GetFileName($expectExe).ToLowerInvariant() `
                -and $exe -ine $expectExe) {
            # soft: powershell.exe vs full path — compare leaf only already; if still mismatch:
            if ([IO.Path]::GetFileName($exe) -ine [IO.Path]::GetFileName($expectExe)) {
                return [pscustomobject]@{ Ok = $false; Reason = 'CHILD_EXE_MISMATCH'; Alive = $true; Certainty = 'UNKNOWN' }
            }
        }
    }
    if (-not [string]::IsNullOrWhiteSpace($hostScript)) {
        $leaf = [IO.Path]::GetFileName($hostScript)
        if ($cmd -notlike ('*' + $leaf + '*')) {
            return [pscustomobject]@{ Ok = $false; Reason = 'CHILD_HOST_SCRIPT_MISMATCH'; Alive = $true; Certainty = 'UNKNOWN' }
        }
    }
    if (-not [string]::IsNullOrWhiteSpace($jobId) -and $cmd -notlike ('*' + $jobId + '*')) {
        return [pscustomobject]@{ Ok = $false; Reason = 'CHILD_JOB_ARG_MISMATCH'; Alive = $true; Certainty = 'UNKNOWN' }
    }
    if (-not [string]::IsNullOrWhiteSpace($hash) -and $cmd -notlike ('*' + $hash + '*')) {
        return [pscustomobject]@{ Ok = $false; Reason = 'CHILD_HASH_ARG_MISMATCH'; Alive = $true; Certainty = 'UNKNOWN' }
    }
    if (-not [string]::IsNullOrWhiteSpace($RepoRoot)) {
        $rootLeaf = [IO.Path]::GetFileName($RepoRoot.TrimEnd('\', '/'))
        if ($cmd -notlike ('*' + $rootLeaf + '*') -and $cmd -notlike ('*' + $RepoRoot.Replace('\', '\\') + '*')) {
            # RepoRoot may appear as -RepoRoot arg; require at least leaf match when present in cmdline
            if ($cmd -match '-RepoRoot') {
                if ($cmd -notlike ('*' + $rootLeaf + '*')) {
                    return [pscustomobject]@{ Ok = $false; Reason = 'CHILD_REPO_ARG_MISMATCH'; Alive = $true; Certainty = 'UNKNOWN' }
                }
            }
        }
    }
    if (-not [string]::IsNullOrWhiteSpace($expectStart)) {
        $created = ConvertTo-GitHubResidentDispatchUtcDateTime -Value $proc.CreationDate
        if ($null -eq $created) {
            return [pscustomobject]@{ Ok = $false; Reason = 'CHILD_START_TIME_UNREADABLE'; Alive = $true; Certainty = 'UNKNOWN' }
        }
        try {
            $expectDt = [datetime]::Parse($expectStart, $null, [Globalization.DateTimeStyles]::RoundtripKind).ToUniversalTime()
        }
        catch {
            return [pscustomobject]@{ Ok = $false; Reason = 'CHILD_START_TIME_UNREADABLE'; Alive = $true; Certainty = 'UNKNOWN' }
        }
        $skewSec = [Math]::Abs(($created - $expectDt).TotalSeconds)
        if ($skewSec -gt 120) {
            return [pscustomobject]@{ Ok = $false; Reason = 'CHILD_START_TIME_MISMATCH'; Alive = $true; Certainty = 'UNKNOWN' }
        }
    }
    if (-not [string]::IsNullOrWhiteSpace($argsFp)) {
        # CommandLine fingerprint is best-effort (quoting differs); require job+hash+script already.
    }
    return [pscustomobject]@{
        Ok = $true; Reason = 'OWNED'; Alive = $true; Certainty = 'CONFIRMED'
        Pid = $childPid; CommandLine = $cmd
    }
}

function Find-GitHubResidentDispatchMatchingChildProcess {
    param(
        [Parameter(Mandatory = $true)][string]$RepoRoot,
        [Parameter(Mandatory = $true)][string]$JobId,
        [Parameter(Mandatory = $true)][string]$ContentSha256,
        [Parameter(Mandatory = $true)][string]$HostScript
    )
    $leaf = [IO.Path]::GetFileName($HostScript)
    $hash = $ContentSha256.ToLowerInvariant()
    $rootLeaf = [IO.Path]::GetFileName($RepoRoot.TrimEnd('\', '/'))
    try {
        $procs = @(Get-CimInstance Win32_Process -Filter "Name = 'powershell.exe'" -ErrorAction SilentlyContinue)
    }
    catch { $procs = @() }
    foreach ($p in $procs) {
        $cmd = [string]$p.CommandLine
        if ([string]::IsNullOrWhiteSpace($cmd)) { continue }
        if ($cmd -notlike ('*' + $leaf + '*')) { continue }
        if ($cmd -notlike ('*' + $JobId + '*')) { continue }
        if ($cmd -notlike ('*' + $hash + '*')) { continue }
        if ($cmd -notlike ('*' + $rootLeaf + '*')) { continue }
        return [pscustomobject]@{
            Ok = $true; Pid = [int]$p.ProcessId; CommandLine = $cmd
            CreationDate = [string]$p.CreationDate; ExecutablePath = [string]$p.ExecutablePath
        }
    }
    return [pscustomobject]@{ Ok = $false; Pid = 0 }
}

function Test-GitHubResidentDispatchJobEligibleContent {
    param(
        [Parameter(Mandatory = $true)][string]$JobId,
        [Parameter(Mandatory = $true)][string]$RawContent,
        [Parameter(Mandatory = $true)][string]$ContentSha256,
        [Parameter(Mandatory = $true)][string]$RepoRoot
    )
    if (-not (Get-Command Get-JobIntakeFrontMatterMap -ErrorAction SilentlyContinue) `
            -or -not (Get-Command Test-JobIntakeEligibility -ErrorAction SilentlyContinue)) {
        return [pscustomobject]@{ Ok = $false; Eligible = $false; Reason = 'INTAKE_HELPERS_MISSING' }
    }
    $fm = Get-JobIntakeFrontMatterMap $RawContent
    $map = @{}
    foreach ($k in @($fm.Map.Keys)) { $map[$k] = $fm.Map[$k] }
    $rel = 'jobs/inbox/' + $JobId + '.md'
    $el = Test-JobIntakeEligibility -JobId $JobId -RelPath $rel -Map $map -RawContent $RawContent `
        -RepoRoot $RepoRoot -ContentSha256 $ContentSha256
    return [pscustomobject]@{
        Ok                = [bool]$el.Ok
        Eligible          = [bool]$el.Eligible
        Reason            = [string]$el.Reason
        PreferredAdapter  = $(if ($el.PSObject.Properties['PreferredAdapter']) { [string]$el.PreferredAdapter } else { '' })
        AllowPaths        = $(if ($el.PSObject.Properties['AllowPaths']) { @($el.AllowPaths) } else { @() })
    }
}

function Get-GitHubResidentDispatchTipJobMap {
    param(
        [Parameter(Mandatory = $true)][string]$RepoRoot,
        [Parameter(Mandatory = $true)][string]$TipSha
    )
    $map = @{}
    $ls = Invoke-GitHubResidentDispatchGit -RepoRoot $RepoRoot -GitArgs @(
        'ls-tree', '-r', '--name-only', $TipSha, '--', 'jobs/inbox/'
    )
    if ($ls.ExitCode -ne 0 -or [string]::IsNullOrWhiteSpace($ls.Text)) {
        return $map
    }
    foreach ($rel in @($ls.Text -split '\r?\n' | Where-Object { $_ -match '\.md$' })) {
        $relUnix = ($rel -replace '\\', '/')
        $jid = [IO.Path]::GetFileNameWithoutExtension($relUnix)
        $blob = Get-GitHubResidentDispatchJobContentShaAtRef -RepoRoot $RepoRoot -Ref $TipSha -JobId $jid
        if ($blob.Ok) {
            $map[$jid] = [pscustomobject]@{
                JobId    = $jid
                Sha256   = $blob.Sha256
                Content  = $blob.Content
                RelPath  = $blob.RelPath
            }
        }
    }
    return $map
}

function Initialize-GitHubResidentDispatchActivation {
    <#
      First activation: durable baseline of tip Job id→hash. Not a forged terminal lifecycle.
    #>
    param([Parameter(Mandatory = $true)][string]$RepoRoot)
    $id = Test-GitHubResidentDispatchRepoIdentity -RepoRoot $RepoRoot
    if (-not $id.Ok) {
        return [pscustomobject]@{ Ok = $false; Reason = $id.Reason; BaselineCount = 0 }
    }
    $state = Read-GitHubResidentDispatchState -RepoRoot $RepoRoot
    if ([bool]$state.activated) {
        return [pscustomobject]@{
            Ok            = $true
            Reason        = 'ALREADY_ACTIVATED'
            BaselineCount = 0
            OriginSha     = [string]$state.baseline_origin_sha
        }
    }
    $tip = Get-GitHubResidentDispatchOriginTipSha -RepoRoot $RepoRoot
    if (-not $tip.Ok) {
        return [pscustomobject]@{ Ok = $false; Reason = $tip.Reason; BaselineCount = 0 }
    }
    $jobs = Get-GitHubResidentDispatchTipJobMap -RepoRoot $RepoRoot -TipSha $tip.Sha
    $baselineJobs = [ordered]@{}
    foreach ($jid in @($jobs.Keys | Sort-Object)) {
        $baselineJobs[$jid] = [string]$jobs[$jid].Sha256
    }
    $baseline = [ordered]@{
        schema_version = 1
        kind           = 'activation_baseline'
        origin_sha     = $tip.Sha
        recorded_at    = (Get-GitHubResidentDispatchUtcNow).ToString('o')
        jobs           = $baselineJobs
        note           = 'Historical tip identities only; not forged FAILED/COMPLETED lifecycle.'
    }
    Save-GitHubResidentDispatchJson -Path (Get-GitHubResidentDispatchBaselinePath -RepoRoot $RepoRoot) -Object $baseline
    $bind = Get-PipelineRepoBinding -RepoRoot $RepoRoot
    if (-not $bind.Ok) {
        return [pscustomobject]@{ Ok = $false; Reason = ('BINDING_' + $bind.Reason); BaselineCount = 0 }
    }
    $script:GitHubResidentDispatchExpectedRepo = [string]$bind.Repo
    $state = New-GitHubResidentDispatchEmptyState
    $state.activated = $true
    $state.status = 'ACTIVE'
    $state.reason = 'BASELINE_RECORDED'
    $state.expected_repo = [string]$bind.Repo
    $state.binding_source = [string]$bind.Source
    $state.baseline_origin_sha = $tip.Sha
    $state.last_seen_origin_sha = $tip.Sha
    $state.tip_origin_sha = $tip.Sha
    Save-GitHubResidentDispatchState -RepoRoot $RepoRoot -State $state
    if ($null -eq (Read-GitHubResidentDispatchQueue -RepoRoot $RepoRoot).items `
            -or @((Read-GitHubResidentDispatchQueue -RepoRoot $RepoRoot).items).Count -eq 0) {
        Save-GitHubResidentDispatchQueue -RepoRoot $RepoRoot -Queue (New-GitHubResidentDispatchEmptyQueue)
    }
    Write-GitHubResidentDispatchLog -RepoRoot $RepoRoot -Message ("ACTIVATED baseline_jobs={0} tip={1}" -f $baselineJobs.Count, $tip.Sha)
    return [pscustomobject]@{
        Ok            = $true
        Reason        = 'ACTIVATED'
        BaselineCount = $baselineJobs.Count
        OriginSha     = $tip.Sha
    }
}

function Find-GitHubResidentDispatchQueueItem {
    param($Queue, [string]$JobId, [string]$ContentSha256)
    $items = @()
    if ($null -ne $Queue -and $null -ne $Queue.items) { $items = @($Queue.items) }
    foreach ($it in $items) {
        if ([string]$it.job_id -ceq $JobId -and ([string]$it.content_sha256).ToLowerInvariant() -eq $ContentSha256.ToLowerInvariant()) {
            return $it
        }
    }
    return $null
}

function Add-GitHubResidentDispatchQueueItem {
    param(
        [Parameter(Mandatory = $true)]$Queue,
        [Parameter(Mandatory = $true)][string]$JobId,
        [Parameter(Mandatory = $true)][string]$ContentSha256,
        [Parameter(Mandatory = $true)][string]$OriginSha,
        [string]$EnqueueReason = 'NEW_AFTER_BASELINE'
    )
    $existing = Find-GitHubResidentDispatchQueueItem -Queue $Queue -JobId $JobId -ContentSha256 $ContentSha256
    if ($null -ne $existing) {
        return [pscustomobject]@{ Added = $false; Reason = 'ALREADY_QUEUED'; Queue = $Queue }
    }
    $item = [ordered]@{
        job_id               = $JobId
        content_sha256       = $ContentSha256.ToLowerInvariant()
        enqueued_at_origin   = $OriginSha
        enqueued_at          = (Get-GitHubResidentDispatchUtcNow).ToString('o')
        status               = 'queued'
        enqueue_reason       = $EnqueueReason
        terminal_lifecycle   = ''
        observed_lifecycle   = ''
        block_reason         = ''
        observed_hash_rejected = ''
        request_id           = ''
        attempt_id           = ''
    }
    $list = New-Object System.Collections.Generic.List[object]
    if ($null -ne $Queue.items) {
        foreach ($x in @($Queue.items)) { [void]$list.Add($x) }
    }
    [void]$list.Add([pscustomobject]$item)
    $q = ConvertTo-GitHubResidentDispatchHashtable $Queue
    $q['items'] = @($list.ToArray())
    return [pscustomobject]@{ Added = $true; Reason = 'QUEUED'; Queue = $q }
}

function Get-GitHubResidentDispatchKnownJobHash {
    <#
      First durable known content hash for a Job ID (selection → queue → baseline → intake).
      Used to reject same-ID rewritten content (JOB_ID_HASH_CHANGED).
    #>
    param(
        [Parameter(Mandatory = $true)][string]$RepoRoot,
        [Parameter(Mandatory = $true)][string]$JobId,
        $State = $null,
        $Queue = $null,
        $Baseline = $null
    )
    if ($null -eq $State) { $State = Read-GitHubResidentDispatchState -RepoRoot $RepoRoot }
    if ($null -eq $Queue) { $Queue = Read-GitHubResidentDispatchQueue -RepoRoot $RepoRoot }
    if ($null -eq $Baseline) { $Baseline = Read-GitHubResidentDispatchBaseline -RepoRoot $RepoRoot }

    $selId = [string](Get-GitHubResidentDispatchProp $State 'selected_job_id' '')
    $selHash = [string](Get-GitHubResidentDispatchProp $State 'selected_content_sha256' '')
    if ($selId -ceq $JobId -and -not [string]::IsNullOrWhiteSpace($selHash)) {
        return [pscustomobject]@{ Found = $true; Hash = $selHash.ToLowerInvariant(); Source = 'selection' }
    }

    if ($null -ne $Queue -and $null -ne $Queue.items) {
        foreach ($it in @($Queue.items)) {
            if ([string]$it.job_id -ceq $JobId -and -not [string]::IsNullOrWhiteSpace([string]$it.content_sha256)) {
                return [pscustomobject]@{
                    Found = $true
                    Hash  = ([string]$it.content_sha256).ToLowerInvariant()
                    Source = ('queue:' + [string]$it.status)
                }
            }
        }
    }

    if ($null -ne $Baseline -and $null -ne $Baseline.jobs) {
        foreach ($p in @($Baseline.jobs.PSObject.Properties)) {
            if ($p.Name -ceq $JobId -and -not [string]::IsNullOrWhiteSpace([string]$p.Value)) {
                return [pscustomobject]@{
                    Found = $true
                    Hash  = ([string]$p.Value).ToLowerInvariant()
                    Source = 'baseline'
                }
            }
        }
    }

    if (Get-Command Read-JobIntakeJobRecord -ErrorAction SilentlyContinue) {
        $prev = Read-JobIntakeJobRecord -RepoRoot $RepoRoot -JobId $JobId
        if ($null -ne $prev -and (Get-Command Get-JobIntakeRecProp -ErrorAction SilentlyContinue)) {
            $prevSha = [string](Get-JobIntakeRecProp $prev 'content_sha256')
            if (-not [string]::IsNullOrWhiteSpace($prevSha)) {
                return [pscustomobject]@{
                    Found = $true
                    Hash  = $prevSha.ToLowerInvariant()
                    Source = 'intake'
                }
            }
        }
    }
    return [pscustomobject]@{ Found = $false; Hash = ''; Source = '' }
}

function Write-GitHubResidentDispatchJobIdHashChangedEvidence {
    <#
      Visible BLOCKED evidence for same-ID hash rewrite. Keeps known hash immutable.
      Retires any still-queued items for that ID so Select does not HASH_DRIFT-block the dispatcher.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$RepoRoot,
        [Parameter(Mandatory = $true)][string]$JobId,
        [Parameter(Mandatory = $true)][string]$KnownHash,
        [Parameter(Mandatory = $true)][string]$ObservedHash,
        [Parameter(Mandatory = $true)][string]$Source,
        $Queue
    )
    $known = $KnownHash.ToLowerInvariant()
    $obs = $ObservedHash.ToLowerInvariant()
    Write-GitHubResidentDispatchLog -RepoRoot $RepoRoot -Message (
        "JOB_ID_HASH_CHANGED job={0} known={1} observed={2} source={3}" -f $JobId, $known, $obs, $Source)

    if ($null -eq $Queue) { $Queue = Read-GitHubResidentDispatchQueue -RepoRoot $RepoRoot }
    $list = New-Object System.Collections.Generic.List[object]
    $foundKnown = $false
    if ($null -ne $Queue.items) {
        foreach ($it in @($Queue.items)) {
            if ([string]$it.job_id -cne $JobId) {
                [void]$list.Add($it)
                continue
            }
            $h = ConvertTo-GitHubResidentDispatchHashtable $it
            $itemHash = ([string]$h['content_sha256']).ToLowerInvariant()
            if ($itemHash -eq $known) {
                $foundKnown = $true
                # Do not overwrite known hash. Preserve prior lifecycle evidence if present.
                $priorLife = ''
                if ($h.ContainsKey('observed_lifecycle') -and -not [string]::IsNullOrWhiteSpace([string]$h['observed_lifecycle'])) {
                    $priorLife = [string]$h['observed_lifecycle']
                }
                elseif ($h.ContainsKey('terminal_lifecycle') -and -not [string]::IsNullOrWhiteSpace([string]$h['terminal_lifecycle']) `
                        -and [string]$h['terminal_lifecycle'] -ne 'BLOCKED') {
                    $priorLife = [string]$h['terminal_lifecycle']
                }
                $h['status'] = 'terminal'
                $h['terminal_lifecycle'] = 'BLOCKED'
                $h['block_reason'] = 'JOB_ID_HASH_CHANGED'
                $h['observed_hash_rejected'] = $obs
                if (-not [string]::IsNullOrWhiteSpace($priorLife)) {
                    $h['observed_lifecycle'] = $priorLife
                }
                elseif (-not $h.ContainsKey('observed_lifecycle')) {
                    $h['observed_lifecycle'] = ''
                }
            }
            elseif ([string]$h['status'] -eq 'queued') {
                # Do not leave a stale queued row that can starve Sync/Select.
                $h['status'] = 'terminal'
                $h['terminal_lifecycle'] = 'BLOCKED'
                $h['block_reason'] = 'JOB_ID_HASH_CHANGED'
                $h['observed_hash_rejected'] = $obs
            }
            [void]$list.Add([pscustomobject]$h)
        }
    }
    if (-not $foundKnown) {
        [void]$list.Add([pscustomobject]@{
                job_id                 = $JobId
                content_sha256         = $known
                enqueued_at_origin     = ''
                enqueued_at            = (Get-GitHubResidentDispatchUtcNow).ToString('o')
                status                 = 'terminal'
                enqueue_reason         = 'JOB_ID_HASH_CHANGED_EVIDENCE'
                terminal_lifecycle     = 'BLOCKED'
                observed_lifecycle     = ''
                block_reason           = 'JOB_ID_HASH_CHANGED'
                observed_hash_rejected = $obs
                request_id             = ''
                attempt_id             = ''
            })
    }
    $q = ConvertTo-GitHubResidentDispatchHashtable $Queue
    $q['items'] = @($list.ToArray())
    Save-GitHubResidentDispatchQueue -RepoRoot $RepoRoot -Queue $q
    return $q
}

function Sync-GitHubResidentDispatchQueue {
    <#
      Inspect verified commit interval last_seen..tip for inbox Job changes; enqueue
      eligible Jobs not covered by activation baseline (same id+hash). Tip must still
      present the Job for dispatch.
    #>
    param([Parameter(Mandatory = $true)][string]$RepoRoot)
    $state = Read-GitHubResidentDispatchState -RepoRoot $RepoRoot
    if (-not [bool](Get-GitHubResidentDispatchProp $state 'activated' $false)) {
        return [pscustomobject]@{ Ok = $false; Reason = 'NOT_ACTIVATED'; Enqueued = 0 }
    }
    if ([bool](Get-GitHubResidentDispatchProp $state 'shutdown' $false)) {
        return [pscustomobject]@{ Ok = $true; Reason = 'SHUTDOWN_NO_SYNC'; Enqueued = 0 }
    }
    $baseline = Read-GitHubResidentDispatchBaseline -RepoRoot $RepoRoot
    if ($null -eq $baseline -or $null -eq $baseline.jobs) {
        return [pscustomobject]@{ Ok = $false; Reason = 'BASELINE_MISSING'; Enqueued = 0 }
    }
    $tip = Get-GitHubResidentDispatchOriginTipSha -RepoRoot $RepoRoot
    if (-not $tip.Ok) {
        return [pscustomobject]@{ Ok = $false; Reason = $tip.Reason; Enqueued = 0 }
    }
    # DISPATCH-038 Change 3: after sync fetch, defend the seat (self-stop if lost).
    $seatHold = Test-GitHubResidentSeatHeldBySelfAfterSync -RepoRoot $RepoRoot
    if (-not [bool]$seatHold.Ok) {
        return [pscustomobject]@{ Ok = $false; Reason = 'SEAT_LOST'; Enqueued = 0; Seat = $seatHold }
    }
    $anc = Test-GitHubResidentDispatchRefAncestry -RepoRoot $RepoRoot `
        -Ancestor ([string]$state.last_seen_origin_sha) -Descendant $tip.Sha
    if (-not $anc.Ok) {
        $state.status = 'BLOCKED'
        $state.reason = $anc.Reason
        $state.tip_origin_sha = $tip.Sha
        Save-GitHubResidentDispatchState -RepoRoot $RepoRoot -State $state
        return [pscustomobject]@{ Ok = $false; Reason = $anc.Reason; Enqueued = 0 }
    }

    $baseMap = @{}
    foreach ($p in @($baseline.jobs.PSObject.Properties)) {
        $baseMap[$p.Name] = ([string]$p.Value).ToLowerInvariant()
    }

    $candidates = @{}  # jobId -> @{ Sha, OriginSha, Content }
    $last = [string]$state.last_seen_origin_sha
    if (-not [string]::IsNullOrWhiteSpace($last) -and $last -ne $tip.Sha) {
        $range = $last + '..' + $tip.Sha
        $revs = Invoke-GitHubResidentDispatchGit -RepoRoot $RepoRoot -GitArgs @(
            'rev-list', '--reverse', $range
        )
        if ($revs.ExitCode -eq 0 -and -not [string]::IsNullOrWhiteSpace($revs.Text)) {
            foreach ($csha in @($revs.Text -split '\r?\n' | Where-Object { $_ })) {
                $diff = Invoke-GitHubResidentDispatchGit -RepoRoot $RepoRoot -GitArgs @(
                    'diff-tree', '--no-commit-id', '--name-status', '-r', $csha, '--', 'jobs/inbox/'
                )
                if ($diff.ExitCode -ne 0 -or [string]::IsNullOrWhiteSpace($diff.Text)) { continue }
                foreach ($line in @($diff.Text -split '\r?\n' | Where-Object { $_ })) {
                    if ($line -notmatch '^(A|M)\s+(.+\.md)$') { continue }
                    $rel = ($Matches[2] -replace '\\', '/')
                    $jid = [IO.Path]::GetFileNameWithoutExtension($rel)
                    $blob = Get-GitHubResidentDispatchJobContentShaAtRef -RepoRoot $RepoRoot -Ref $csha -JobId $jid
                    if (-not $blob.Ok) { continue }
                    $candidates[$jid] = @{
                        Sha      = $blob.Sha256
                        OriginSha = $csha
                        Content  = $blob.Content
                    }
                }
            }
        }
    }

    # Tip reconciliation: catch Jobs present at tip (authoritative for dispatch).
    $tipJobs = Get-GitHubResidentDispatchTipJobMap -RepoRoot $RepoRoot -TipSha $tip.Sha
    foreach ($jid in @($tipJobs.Keys)) {
        $candidates[$jid] = @{
            Sha       = [string]$tipJobs[$jid].Sha256
            OriginSha = $tip.Sha
            Content   = [string]$tipJobs[$jid].Content
        }
    }

    $queue = Read-GitHubResidentDispatchQueue -RepoRoot $RepoRoot
    $outcomeIndex = @{}
    if ($candidates.Count -gt 0) {
        $outcomeIndex = Get-GitHubResidentOutcomeTipIndex -RepoRoot $RepoRoot -TipSha $tip.Sha
    }
    $enqueued = 0
    foreach ($jid in @($candidates.Keys | Sort-Object)) {
        $sha = [string]$candidates[$jid].Sha
        $content = [string]$candidates[$jid].Content
        $at = [string]$candidates[$jid].OriginSha
        if ($baseMap.ContainsKey($jid) -and $baseMap[$jid] -eq $sha.ToLowerInvariant()) {
            continue
        }
        if (-not $tipJobs.ContainsKey($jid)) {
            # Intermediate-only Job no longer at tip: retain audit via queue? Skip dispatch.
            continue
        }
        if ([string]$tipJobs[$jid].Sha256 -ne $sha.ToLowerInvariant()) {
            # Prefer tip bytes for binding.
            $sha = [string]$tipJobs[$jid].Sha256
            $content = [string]$tipJobs[$jid].Content
            $at = $tip.Sha
        }
        if ($baseMap.ContainsKey($jid) -and $baseMap[$jid] -eq $sha.ToLowerInvariant()) {
            continue
        }
        # DISPATCH-052 Change 3: a tip outcome record for this exact paper hash suppresses the offer.
        # Missing, unparsable, or other-hash records suppress nothing.
        if ($outcomeIndex.ContainsKey($jid)) {
            $orec = Read-GitHubResidentOutcomeRecordAtRef -RepoRoot $RepoRoot -Ref $tip.Sha -JobId $jid
            if ([bool]$orec.Ok -and [string]$orec.JobSha256 -eq $sha.ToLowerInvariant()) {
                [void](Write-GitHubResidentDispatchSyncIneligibleOnce -RepoRoot $RepoRoot -JobId $jid `
                        -ContentSha256 $sha -Reason 'OUTCOME_RECORDED')
                continue
            }
        }

        # Same Job ID with a different hash must never enqueue/select/dispatch.
        $known = Get-GitHubResidentDispatchKnownJobHash -RepoRoot $RepoRoot -JobId $jid `
            -State $state -Queue $queue -Baseline $baseline
        if ([bool]$known.Found -and [string]$known.Hash -ne $sha.ToLowerInvariant()) {
            $queue = Write-GitHubResidentDispatchJobIdHashChangedEvidence -RepoRoot $RepoRoot `
                -JobId $jid -KnownHash ([string]$known.Hash) -ObservedHash $sha `
                -Source ([string]$known.Source) -Queue $queue
            continue
        }

        $el = Test-GitHubResidentDispatchJobEligibleContent -JobId $jid -RawContent $content `
            -ContentSha256 $sha -RepoRoot $RepoRoot
        if (-not $el.Eligible) {
            # DISPATCH-029 Change 6: durable one-line trace per paper blob (not enqueued).
            # DISPATCH-089 Section B: the same first judgment sends one Blocked notice.
            $loggedIneligible = Write-GitHubResidentDispatchSyncIneligibleOnce -RepoRoot $RepoRoot -JobId $jid `
                -ContentSha256 $sha -Reason ([string]$el.Reason)
            if ($loggedIneligible) {
                if (Test-GitHubResidentDispatchJobWasSelected -RepoRoot $RepoRoot -JobId $jid) {
                    $shaShort = $sha.ToLowerInvariant()
                    if ($shaShort.Length -gt 8) { $shaShort = $shaShort.Substring(0, 8) }
                    Write-GitHubResidentDispatchLog -RepoRoot $RepoRoot -Message (
                        ('SYNC_INELIGIBLE_NOTIFY job={0} reason={1} key={2} send={3}' -f $jid, [string]$el.Reason, $shaShort, 'SUPPRESSED_WAS_SELECTED'))
                }
                else {
                    [void](Send-GitHubResidentDispatchSyncIneligibleNotice -RepoRoot $RepoRoot -JobId $jid `
                            -ContentSha256 $sha -Reason ([string]$el.Reason))
                }
            }
            continue
        }
        # Do not re-queue same id+hash if intake already terminal for that hash.
        if (Get-Command Read-JobIntakeJobRecord -ErrorAction SilentlyContinue) {
            $prev = Read-JobIntakeJobRecord -RepoRoot $RepoRoot -JobId $jid
            if ($null -ne $prev) {
                $prevSha = ''
                $prevLife = ''
                if (Get-Command Get-JobIntakeRecProp -ErrorAction SilentlyContinue) {
                    $prevSha = [string](Get-JobIntakeRecProp $prev 'content_sha256')
                    $prevLife = [string](Get-JobIntakeRecProp $prev 'lifecycle')
                }
                if ($prevSha.ToLowerInvariant() -eq $sha.ToLowerInvariant() `
                        -and $prevLife -in @('COMPLETED', 'FAILED', 'BLOCKED', 'REJECTED', 'SKIPPED', 'DISCARDED',
                        'INTAKED', 'AGENT_RUNNING', 'AGENT_DONE', 'VALIDATING', 'AWAITING_APPROVAL',
                        'APPROVED', 'FINALIZING', 'VERIFIED', 'AWAITING_PUBLICATION_DECISION')) {
                    # Already known to intake for this exact hash — queue only if not yet tracked.
                    $hit = Find-GitHubResidentDispatchQueueItem -Queue $queue -JobId $jid -ContentSha256 $sha
                    if ($null -ne $hit) { continue }
                    # Historical in-flight/terminal at activation window: do not invent new dispatch.
                    if ($prevLife -in @('COMPLETED', 'FAILED', 'BLOCKED', 'REJECTED', 'SKIPPED', 'DISCARDED')) {
                        continue
                    }
                }
            }
        }
        # Final for id+hash after NOTIFY_TIMEOUT / JOB_ID_HASH_CHANGED: never resurrect.
        $hitFinal = Find-GitHubResidentDispatchQueueItem -Queue $queue -JobId $jid -ContentSha256 $sha
        if ($null -ne $hitFinal) {
            $br = ''
            if ($null -ne $hitFinal.PSObject.Properties['block_reason']) { $br = [string]$hitFinal.block_reason }
            if ([string]$hitFinal.status -eq 'terminal' -and $br -in @('NOTIFY_TIMEOUT_AFTER_TERMINAL', 'JOB_ID_HASH_CHANGED')) {
                continue
            }
            if ([string]$hitFinal.status -eq 'terminal') { continue }
            if ([string]$hitFinal.status -eq 'parked') { continue }
        }
        # DISPATCH-019: consumed gate reject (used + decision=reject + matching job_sha256)
        # must not re-enqueue; reconcile intake lifecycle to REJECTED. Fail-open otherwise.
        $gateRejectStop = $false
        $hasGatePathCmd = [bool](Get-Command Get-ApprovalStatePath -ErrorAction SilentlyContinue)
        $hasGateReadCmd = [bool](Get-Command Read-ApprovalState -ErrorAction SilentlyContinue)
        if ($hasGatePathCmd -and $hasGateReadCmd) {
            try {
                $apSync = Get-ApprovalStatePath -Repo $RepoRoot
                $gstSync = Read-ApprovalState -Path $apSync
                if ($null -ne $gstSync -and $null -ne $gstSync.jobs -and $gstSync.jobs.ContainsKey($jid)) {
                    $gjob = $gstSync.jobs[$jid]
                    $gDec = ''
                    $gUsed = $false
                    $gSha = ''
                    $hasJobPropCmd = [bool](Get-Command Get-JobProperty -ErrorAction SilentlyContinue)
                    if ($hasJobPropCmd) {
                        $gDec = [string](Get-JobProperty $gjob 'decision')
                        $usedRaw = Get-JobProperty $gjob 'used'
                        $gUsed = ($usedRaw -eq $true -or [string]$usedRaw -eq 'True' `
                                -or [string]$usedRaw -eq 'true' -or [string]$usedRaw -eq '1')
                        $gSha = [string](Get-JobProperty $gjob 'job_sha256')
                    }
                    elseif ($gjob -is [hashtable]) {
                        if ($gjob.ContainsKey('decision')) { $gDec = [string]$gjob['decision'] }
                        if ($gjob.ContainsKey('used')) {
                            $usedRaw = $gjob['used']
                            $gUsed = ($usedRaw -eq $true -or [string]$usedRaw -eq 'True' `
                                    -or [string]$usedRaw -eq 'true' -or [string]$usedRaw -eq '1')
                        }
                        if ($gjob.ContainsKey('job_sha256')) { $gSha = [string]$gjob['job_sha256'] }
                    }
                    else {
                        if ($null -ne $gjob.PSObject.Properties['decision']) { $gDec = [string]$gjob.decision }
                        if ($null -ne $gjob.PSObject.Properties['used']) {
                            $usedRaw = $gjob.used
                            $gUsed = ($usedRaw -eq $true -or [string]$usedRaw -eq 'True' `
                                    -or [string]$usedRaw -eq 'true' -or [string]$usedRaw -eq '1')
                        }
                        if ($null -ne $gjob.PSObject.Properties['job_sha256']) { $gSha = [string]$gjob.job_sha256 }
                    }
                    if ($gUsed -and $gDec.ToLowerInvariant() -eq 'reject' `
                            -and -not [string]::IsNullOrWhiteSpace($gSha) `
                            -and $gSha.ToLowerInvariant() -eq $sha.ToLowerInvariant()) {
                        if ((Get-Command Save-JobIntakeJobRecord -ErrorAction SilentlyContinue) `
                                -and (Get-Command Read-JobIntakeJobRecord -ErrorAction SilentlyContinue)) {
                            $irec = Read-JobIntakeJobRecord -RepoRoot $RepoRoot -JobId $jid
                            if ($null -ne $irec) {
                                $ih = [ordered]@{}
                                if ($irec -is [hashtable]) {
                                    foreach ($ik in @($irec.Keys)) { $ih[$ik] = $irec[$ik] }
                                }
                                else {
                                    foreach ($ip in $irec.PSObject.Properties) { $ih[$ip.Name] = $ip.Value }
                                }
                                $ih['lifecycle'] = 'REJECTED'
                                Save-JobIntakeJobRecord -RepoRoot $RepoRoot -JobId $jid -Rec $ih
                            }
                        }
                        Write-GitHubResidentDispatchLog -RepoRoot $RepoRoot -Message (
                            'SYNC_GATE_REJECTED_RECONCILED job={0} hash={1}' -f $jid, $sha.ToLowerInvariant()
                        )
                        $gateRejectStop = $true
                    }
                }
            }
            catch { }
        }
        if ($gateRejectStop) { continue }
        $add = Add-GitHubResidentDispatchQueueItem -Queue $queue -JobId $jid -ContentSha256 $sha `
            -OriginSha $at -EnqueueReason 'POST_BASELINE_INTERVAL'
        $queue = $add.Queue
        if ([bool]$add.Added) { $enqueued++ }
    }

    Save-GitHubResidentDispatchQueue -RepoRoot $RepoRoot -Queue $queue
    $state.tip_origin_sha = $tip.Sha
    $state.last_seen_origin_sha = $tip.Sha
    if ($state.status -eq 'BLOCKED' -and $state.reason -eq 'REF_REWIND_OR_DIVERGENCE') {
        # left blocked
    }
    elseif (-not [bool]$state.shutdown) {
        $state.status = 'ACTIVE'
        $state.reason = 'SYNC_OK'
    }
    Save-GitHubResidentDispatchState -RepoRoot $RepoRoot -State $state
    Write-GitHubResidentDispatchLog -RepoRoot $RepoRoot -Message ("SYNC tip={0} enqueued={1}" -f $tip.Sha, $enqueued)
    return [pscustomobject]@{ Ok = $true; Reason = 'SYNC_OK'; Enqueued = $enqueued; TipSha = $tip.Sha }
}

function Get-GitHubResidentDispatchHostScriptPath {
    param([Parameter(Mandatory = $true)][string]$RepoRoot)
    if (-not [string]::IsNullOrWhiteSpace($script:GitHubResidentDispatchHostScriptOverride)) {
        return [string]$script:GitHubResidentDispatchHostScriptOverride
    }
    return (Join-Path $RepoRoot 'scripts\Start-PipelineControlPlaneHost.ps1')
}

function Test-GitHubResidentDispatchCompetingHost {
    param([Parameter(Mandatory = $true)][string]$RepoRoot)
    if (-not (Get-Command Get-ControlPlaneHostLockPath -ErrorAction SilentlyContinue)) {
        return [pscustomobject]@{ Blocked = $true; Reason = 'HOST_LOCK_HELPER_MISSING' }
    }
    $lockPath = Get-ControlPlaneHostLockPath -Repo $RepoRoot
    if (-not (Test-Path -LiteralPath $lockPath)) {
        return [pscustomobject]@{ Blocked = $false; Reason = 'NO_HOST_LOCK' }
    }
    $raw = ''
    try { $raw = Get-Content -LiteralPath $lockPath -Raw -Encoding UTF8 } catch { $raw = '' }
    $oldPid = 0
    if ($raw -match 'pid\s*=\s*(\d+)') { $oldPid = [int]$Matches[1] }
    $state = Read-GitHubResidentDispatchState -RepoRoot $RepoRoot
    $own = Test-GitHubResidentDispatchOwnedChild -RepoRoot $RepoRoot -State $state
    if ([bool]$own.Ok -and [int]$own.Pid -eq $oldPid) {
        return [pscustomobject]@{ Blocked = $false; Reason = 'OWNED_CHILD_LOCK'; Pid = $oldPid }
    }
    if ($oldPid -gt 0 -and (Test-GitHubResidentDispatchProcessAlive -ProcessId $oldPid)) {
        return [pscustomobject]@{ Blocked = $true; Reason = 'FOREIGN_HOST_LOCK'; Pid = $oldPid }
    }
    return [pscustomobject]@{ Blocked = $false; Reason = 'STALE_HOST_LOCK' }
}

function Update-GitHubResidentDispatchQueueItemFields {
    param(
        [Parameter(Mandatory = $true)]$Queue,
        [Parameter(Mandatory = $true)][string]$JobId,
        [Parameter(Mandatory = $true)][string]$ContentSha256,
        [hashtable]$Set
    )
    $list = New-Object System.Collections.Generic.List[object]
    foreach ($it in @($Queue.items)) {
        if ([string]$it.job_id -ceq $JobId -and ([string]$it.content_sha256).ToLowerInvariant() -eq $ContentSha256.ToLowerInvariant()) {
            $h = ConvertTo-GitHubResidentDispatchHashtable $it
            foreach ($k in @($Set.Keys)) { $h[$k] = $Set[$k] }
            [void]$list.Add([pscustomobject]$h)
        }
        else {
            [void]$list.Add($it)
        }
    }
    $q = ConvertTo-GitHubResidentDispatchHashtable $Queue
    $q['items'] = @($list.ToArray())
    return $q
}

function Start-GitHubResidentDispatchSelectedHost {
    param(
        [Parameter(Mandatory = $true)][string]$RepoRoot,
        [Parameter(Mandatory = $true)][string]$JobId,
        [Parameter(Mandatory = $true)][string]$ExpectedLiveContentHash,
        [int]$SingleJobMaxRuntimeSec = 14400
    )
    $hostPs1 = Get-GitHubResidentDispatchHostScriptPath -RepoRoot $RepoRoot
    if (-not (Test-Path -LiteralPath $hostPs1)) {
        return [pscustomobject]@{ Ok = $false; Reason = 'HOST_SCRIPT_MISSING'; Pid = 0 }
    }
    $hash = $ExpectedLiveContentHash.Trim().ToLowerInvariant()
    $argList = @(
        '-NoProfile', '-ExecutionPolicy', 'Bypass',
        '-File', $hostPs1,
        '-Mode', 'Watch',
        '-RepoRoot', $RepoRoot,
        '-SingleJobId', $JobId,
        '-ExpectedLiveContentHash', $hash,
        '-SingleJobMaxRuntimeSec', "$SingleJobMaxRuntimeSec",
        '-SingleJobApprovalWait'
    )
    $argsFp = Get-GitHubResidentDispatchArgsFingerprint -ArgList $argList
    $exePath = (Get-Command powershell.exe -ErrorAction SilentlyContinue).Source
    if ([string]::IsNullOrWhiteSpace($exePath)) { $exePath = 'powershell.exe' }

    # Persist start intent BEFORE process create (crash between start and PID save must reconcile).
    $state = Read-GitHubResidentDispatchState -RepoRoot $RepoRoot
    $h = ConvertTo-GitHubResidentDispatchHashtable $state
    $h['selected_job_id'] = $JobId
    $h['selected_content_sha256'] = $hash
    $h['selected_child_host_script'] = $hostPs1
    $h['selected_child_args_fp'] = $argsFp
    $h['selected_child_exe'] = $exePath
    $h['selected_start_intent_at'] = (Get-GitHubResidentDispatchUtcNow).ToString('o')
    $h['selected_start_intent_phase'] = 'STARTING'
    $h['selected_child_pid'] = 0
    $h['status'] = 'STARTING'
    $h['reason'] = 'CHILD_START_INTENT'
    Save-GitHubResidentDispatchState -RepoRoot $RepoRoot -State $h

    # If a matching child already exists (prior crash after create), adopt — do not duplicate.
    $existing = Find-GitHubResidentDispatchMatchingChildProcess -RepoRoot $RepoRoot -JobId $JobId `
        -ContentSha256 $hash -HostScript $hostPs1
    if ([bool]$existing.Ok -and [int]$existing.Pid -gt 0) {
        $h2 = ConvertTo-GitHubResidentDispatchHashtable (Read-GitHubResidentDispatchState -RepoRoot $RepoRoot)
        $h2['selected_child_pid'] = [int]$existing.Pid
        $h2['selected_started_at'] = (Get-GitHubResidentDispatchUtcNow).ToString('o')
        $createdAdopt = ConvertTo-GitHubResidentDispatchUtcDateTime -Value $existing.CreationDate
        if ($null -ne $createdAdopt) { $h2['selected_child_start_time_utc'] = $createdAdopt.ToString('o') }
        else { $h2['selected_child_start_time_utc'] = $h2['selected_started_at'] }
        $h2['selected_child_cmdline_fp'] = Get-GitHubResidentDispatchSha256HexFromBytes `
            -Bytes ([Text.Encoding]::UTF8.GetBytes([string]$existing.CommandLine))
        $h2['selected_start_intent_phase'] = 'ADOPTED'
        $h2['status'] = 'SELECTED'
        $h2['reason'] = 'CHILD_ADOPTED_AFTER_INTENT'
        Save-GitHubResidentDispatchState -RepoRoot $RepoRoot -State $h2
        Write-GitHubResidentDispatchLog -RepoRoot $RepoRoot -Message ("CHILD_HOST_ADOPT job={0} pid={1}" -f $JobId, $existing.Pid)
        try {
            Set-GitHubResidentDispatchExecutionAttemptStartIfEmpty -RepoRoot $RepoRoot -JobId $JobId -ContentSha256 $hash
        } catch { }
        return [pscustomobject]@{
            Ok = $true; Reason = 'ADOPTED'; Pid = [int]$existing.Pid
            ArgsFingerprint = $argsFp; HostScript = $hostPs1; Exe = $exePath
        }
    }

    $outLog = Join-Path (Get-GitHubResidentDispatchDir -RepoRoot $RepoRoot) ('child-host-{0}.stdout.log' -f $JobId)
    $errLog = Join-Path (Get-GitHubResidentDispatchDir -RepoRoot $RepoRoot) ('child-host-{0}.stderr.log' -f $JobId)
    # DISPATCH-034 Change 4: rotate prior generation instead of truncating on relaunch.
    [void](Invoke-GitHubResidentDispatchRotateChildHostLog -RepoRoot $RepoRoot -JobId $JobId `
            -Stream 'stdout' -CurrentPath $outLog)
    [void](Invoke-GitHubResidentDispatchRotateChildHostLog -RepoRoot $RepoRoot -JobId $JobId `
            -Stream 'stderr' -CurrentPath $errLog)
    try {
        # Pass a single pre-quoted Arguments string. Start-Process -ArgumentList <string[]>
        # joins elements with spaces and does NOT quote, which splits paths like
        # "Unreal Projects". Fingerprint stays over the logical $argList (NUL-joined).
        $argString = Format-GitHubResidentDispatchProcessArguments -ArgList $argList
        $p = Start-Process -FilePath $exePath -ArgumentList $argString -WorkingDirectory $RepoRoot `
            -PassThru -WindowStyle Minimized -RedirectStandardOutput $outLog -RedirectStandardError $errLog
    }
    catch {
        $hFail = ConvertTo-GitHubResidentDispatchHashtable (Read-GitHubResidentDispatchState -RepoRoot $RepoRoot)
        $hFail['status'] = 'BLOCKED'
        $hFail['reason'] = 'HOST_START_FAILED'
        $hFail['selected_start_intent_phase'] = 'FAILED'
        Save-GitHubResidentDispatchState -RepoRoot $RepoRoot -State $hFail
        return [pscustomobject]@{ Ok = $false; Reason = 'HOST_START_FAILED'; Pid = 0; Detail = $_.Exception.Message }
    }

    # Prefer CIM CreationDate so later ownership checks compare the same clock source.
    $startUtc = ''
    try {
        $wmi = Get-CimInstance Win32_Process -Filter ("ProcessId = " + [int]$p.Id) -ErrorAction Stop
        $createdUtc = ConvertTo-GitHubResidentDispatchUtcDateTime -Value $wmi.CreationDate
        if ($null -ne $createdUtc) { $startUtc = $createdUtc.ToString('o') }
    }
    catch { }
    if ([string]::IsNullOrWhiteSpace($startUtc)) {
        try { $startUtc = $p.StartTime.ToUniversalTime().ToString('o') }
        catch { $startUtc = (Get-GitHubResidentDispatchUtcNow).ToString('o') }
    }
    $h3 = ConvertTo-GitHubResidentDispatchHashtable (Read-GitHubResidentDispatchState -RepoRoot $RepoRoot)
    $h3['selected_child_pid'] = [int]$p.Id
    $h3['selected_started_at'] = (Get-GitHubResidentDispatchUtcNow).ToString('o')
    $h3['selected_child_start_time_utc'] = $startUtc
    $h3['selected_start_intent_phase'] = 'STARTED'
    $h3['status'] = 'SELECTED'
    $h3['reason'] = 'CHILD_HOST_STARTED'
    Save-GitHubResidentDispatchState -RepoRoot $RepoRoot -State $h3
    Write-GitHubResidentDispatchLog -RepoRoot $RepoRoot -Message ("CHILD_HOST_START job={0} pid={1} hash={2}" -f $JobId, $p.Id, $hash)
    try {
        Set-GitHubResidentDispatchExecutionAttemptStartIfEmpty -RepoRoot $RepoRoot -JobId $JobId -ContentSha256 $hash
    } catch { }
    return [pscustomobject]@{
        Ok = $true; Reason = 'STARTED'; Pid = [int]$p.Id
        StdoutLog = $outLog; StderrLog = $errLog
        ArgsFingerprint = $argsFp; HostScript = $hostPs1; Exe = $exePath
        StartTimeUtc = $startUtc
    }
}

function Invoke-GitHubResidentDispatchRotateChildHostLog {
    <#
      DISPATCH-034 Change 4: archive existing current-generation child-host log before relaunch.
      Rename to child-host-<job_id>.<yyyyMMdd-HHmmss>.<stream>.log (UTC; counter on collision).
      Keep newest 5 archives per job per stream.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$RepoRoot,
        [Parameter(Mandatory = $true)][string]$JobId,
        [Parameter(Mandatory = $true)][ValidateSet('stdout', 'stderr')][string]$Stream,
        [Parameter(Mandatory = $true)][string]$CurrentPath
    )
    if (-not (Test-Path -LiteralPath $CurrentPath)) {
        return [pscustomobject]@{ Ok = $true; Reason = 'NO_EXISTING'; Archived = $false }
    }
    $dir = Split-Path -Parent $CurrentPath
    $stamp = (Get-GitHubResidentDispatchUtcNow).ToString('yyyyMMdd-HHmmss')
    $dest = Join-Path $dir ('child-host-{0}.{1}.{2}.log' -f $JobId, $stamp, $Stream)
    $n = 0
    while (Test-Path -LiteralPath $dest) {
        $n++
        $dest = Join-Path $dir ('child-host-{0}.{1}.{2}.{3}.log' -f $JobId, $stamp, $Stream, $n)
    }
    try {
        Move-Item -LiteralPath $CurrentPath -Destination $dest -Force
        # Move preserves prior mtime; stamp this generation as newest so retention keeps it.
        $touched = Get-Item -LiteralPath $dest
        $touched.LastWriteTimeUtc = (Get-GitHubResidentDispatchUtcNow)
    }
    catch {
        return [pscustomobject]@{ Ok = $false; Reason = 'RENAME_FAILED'; Detail = $_.Exception.Message; Archived = $false }
    }
    $pattern = ('child-host-{0}.*.{1}.log' -f $JobId, $Stream)
    $archives = @(Get-ChildItem -LiteralPath $dir -Filter $pattern -File -ErrorAction SilentlyContinue |
            Where-Object { $_.Name -ne ('child-host-{0}.{1}.log' -f $JobId, $Stream) } |
            Sort-Object LastWriteTimeUtc -Descending)
    # Also match collision-suffixed names; exclude the fixed current-generation name.
    $keep = 5
    if ($archives.Count -gt $keep) {
        foreach ($old in @($archives | Select-Object -Skip $keep)) {
            try { Remove-Item -LiteralPath $old.FullName -Force -ErrorAction SilentlyContinue } catch { }
        }
    }
    Write-GitHubResidentDispatchLog -RepoRoot $RepoRoot -Message (
        ("CHILD_HOST_LOG_ROTATED job={0} stream={1} archive={2}" -f $JobId, $Stream, (Split-Path -Leaf $dest)))
    return [pscustomobject]@{ Ok = $true; Reason = 'ROTATED'; Archived = $true; ArchivePath = $dest }
}

function Get-GitHubResidentDispatchChildHostStdoutPath {
    param(
        [Parameter(Mandatory = $true)][string]$RepoRoot,
        [Parameter(Mandatory = $true)][string]$JobId
    )
    return (Join-Path (Get-GitHubResidentDispatchDir -RepoRoot $RepoRoot) ('child-host-{0}.stdout.log' -f $JobId))
}

function Test-GitHubResidentDispatchChildDeadlineExitEvidence {
    <#
      DISPATCH-033: decide whether a just-exited child ended on its host deadline,
      using evidence that belongs to the CURRENT selection generation.

      Tie (exact):
        1) child-host-<job_id>.stdout.log exists under the dispatch state dir.
        2) File LastWriteTimeUtc is not older than selected_child_start_time_utc
           (Start-Process -RedirectStandardOutput truncates this file on each
           fresh Start; a prior generation's log is stale by mtime vs start).
        3) The last CONTROL_PLANE_HOST_RESULT=... line in that file is
           SINGLE_JOB_DEADLINE (host also prints SINGLE_JOB_STOP_DISPATCH
           reason=DEADLINE_EXCEEDED; the RESULT line is the declared end).

      Unreadable start time, missing log, stale mtime, or any other result
      => IsDeadline=false (fail closed to CHILD_EXIT_WITHOUT_TERMINAL).
    #>
    param(
        [Parameter(Mandatory = $true)][string]$RepoRoot,
        [Parameter(Mandatory = $true)][string]$JobId,
        [string]$SelectedChildStartTimeUtc = ''
    )
    $path = Get-GitHubResidentDispatchChildHostStdoutPath -RepoRoot $RepoRoot -JobId $JobId
    if (-not (Test-Path -LiteralPath $path)) {
        return [pscustomobject]@{ Ok = $true; IsDeadline = $false; Reason = 'NO_STDOUT_LOG' }
    }
    $startDt = $null
    if (-not [string]::IsNullOrWhiteSpace($SelectedChildStartTimeUtc)) {
        try {
            $startDt = [datetime]::Parse(
                $SelectedChildStartTimeUtc, $null,
                [Globalization.DateTimeStyles]::RoundtripKind).ToUniversalTime()
        }
        catch { $startDt = $null }
    }
    if ($null -eq $startDt) {
        return [pscustomobject]@{ Ok = $true; IsDeadline = $false; Reason = 'START_TIME_UNREADABLE' }
    }
    $writeUtc = [datetime]::SpecifyKind(
        (Get-Item -LiteralPath $path).LastWriteTimeUtc, [DateTimeKind]::Utc)
    if ($writeUtc -lt $startDt) {
        return [pscustomobject]@{
            Ok = $true; IsDeadline = $false; Reason = 'STALE_LOG_MTIME'
            LogWriteUtc = $writeUtc.ToString('o'); StartUtc = $startDt.ToString('o')
        }
    }
    $text = ''
    try {
        $fs = [IO.File]::Open(
            $path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
        try {
            $sr = New-Object System.IO.StreamReader($fs, [Text.Encoding]::UTF8, $true)
            try { $text = $sr.ReadToEnd() } finally { $sr.Dispose() }
        }
        finally { $fs.Dispose() }
    }
    catch {
        return [pscustomobject]@{ Ok = $true; IsDeadline = $false; Reason = 'STDOUT_READ_FAILED' }
    }
    $lastResult = ''
    foreach ($line in ($text -split '\r?\n')) {
        if ($line -match 'CONTROL_PLANE_HOST_RESULT=(\S+)') {
            $lastResult = [string]$Matches[1]
        }
    }
    if ($lastResult -eq 'SINGLE_JOB_DEADLINE') {
        return [pscustomobject]@{
            Ok = $true; IsDeadline = $true; Reason = 'DEADLINE_EVIDENCE'
            LastResult = $lastResult
            LogWriteUtc = $writeUtc.ToString('o'); StartUtc = $startDt.ToString('o')
        }
    }
    return [pscustomobject]@{
        Ok = $true; IsDeadline = $false; Reason = 'NOT_DEADLINE_RESULT'
        LastResult = $lastResult
    }
}

function Observe-GitHubResidentDispatchSelected {
    param(
        [Parameter(Mandatory = $true)][string]$RepoRoot,
        [int]$NotifyWaitTimeoutSec = 0
    )
    if ($NotifyWaitTimeoutSec -le 0) {
        $NotifyWaitTimeoutSec = Get-GitHubResidentDispatchNotifyWaitTimeoutSec
    }
    $state = Read-GitHubResidentDispatchState -RepoRoot $RepoRoot
    $jobId = [string](Get-GitHubResidentDispatchProp $state 'selected_job_id' '')
    $hash = [string](Get-GitHubResidentDispatchProp $state 'selected_content_sha256' '')
    $childPid = 0
    try { $childPid = [int](Get-GitHubResidentDispatchProp $state 'selected_child_pid' 0) } catch { $childPid = 0 }
    $intentPhase = [string](Get-GitHubResidentDispatchProp $state 'selected_start_intent_phase' '')
    if ([string]::IsNullOrWhiteSpace($jobId)) {
        return [pscustomobject]@{ Ok = $true; Reason = 'NO_SELECTION'; Terminal = $false; Lifecycle = '' }
    }

    # Intent without PID: reconcile matching child or stay blocked (no duplicate start here).
    if ($childPid -le 0 -and $intentPhase -eq 'STARTING') {
        $hostScript = [string](Get-GitHubResidentDispatchProp $state 'selected_child_host_script' '')
        $found = Find-GitHubResidentDispatchMatchingChildProcess -RepoRoot $RepoRoot -JobId $jobId `
            -ContentSha256 $hash -HostScript $hostScript
        if ([bool]$found.Ok) {
            $h = ConvertTo-GitHubResidentDispatchHashtable $state
            $h['selected_child_pid'] = [int]$found.Pid
            $h['selected_start_intent_phase'] = 'ADOPTED'
            $h['status'] = 'SELECTED'
            $h['reason'] = 'CHILD_ADOPTED_ON_OBSERVE'
            $createdFound = ConvertTo-GitHubResidentDispatchUtcDateTime -Value $found.CreationDate
            if ($null -ne $createdFound) { $h['selected_child_start_time_utc'] = $createdFound.ToString('o') }
            Save-GitHubResidentDispatchState -RepoRoot $RepoRoot -State $h
            $state = Read-GitHubResidentDispatchState -RepoRoot $RepoRoot
            $childPid = [int]$found.Pid
        }
        else {
            # Intent persisted but no matching child yet: do not BLOCK here.
            # Repair/Start reconciles (adopt-or-start-once). Blocking would prevent crash recovery.
            return [pscustomobject]@{
                Ok = $true; Reason = 'START_INTENT_PENDING_START'; Terminal = $false
                Lifecycle = ''; JobId = $jobId; ChildAlive = $false
            }
        }
    }

    $own = Test-GitHubResidentDispatchOwnedChild -RepoRoot $RepoRoot -State $state
    if ($childPid -gt 0 -and -not [bool]$own.Ok -and [string]$own.Certainty -eq 'UNKNOWN') {
        $h = ConvertTo-GitHubResidentDispatchHashtable $state
        $h['status'] = 'BLOCKED'
        $h['reason'] = 'CHILD_OWNERSHIP_UNKNOWN'
        Save-GitHubResidentDispatchState -RepoRoot $RepoRoot -State $h
        # Do not stop the process; do not clear selection; do not free queue for next Job.
        Write-GitHubResidentDispatchLog -RepoRoot $RepoRoot -Message ("CHILD_OWNERSHIP_UNKNOWN job={0} pid={1}" -f $jobId, $childPid)
        return [pscustomobject]@{
            Ok = $false; Reason = 'CHILD_OWNERSHIP_UNKNOWN'; Terminal = $false
            Lifecycle = ''; JobId = $jobId; ChildAlive = [bool]$own.Alive
        }
    }

    $life = ''
    $rid = ''
    $aid = ''
    $completedNotified = $false
    $failedNotified = $false
    if (Get-Command Read-JobIntakeJobRecord -ErrorAction SilentlyContinue) {
        $rec = Read-JobIntakeJobRecord -RepoRoot $RepoRoot -JobId $jobId
        if ($null -ne $rec -and (Get-Command Get-JobIntakeRecProp -ErrorAction SilentlyContinue)) {
            $recSha = [string](Get-JobIntakeRecProp $rec 'content_sha256')
            if ($recSha.ToLowerInvariant() -eq $hash.ToLowerInvariant()) {
                $life = [string](Get-JobIntakeRecProp $rec 'lifecycle')
                $rid = [string](Get-JobIntakeRecProp $rec 'request_id')
                $aid = [string](Get-JobIntakeRecProp $rec 'attempt_id')
                # Get-JobIntakeRecProp stringifies bools; [bool]"False" is True — parse explicitly.
                $cn = Get-JobIntakeRecProp $rec 'completed_notified' 'false'
                $fn = Get-JobIntakeRecProp $rec 'failed_notified' 'false'
                $completedNotified = ($cn -eq $true -or [string]$cn -eq 'True' -or [string]$cn -eq 'true' -or [string]$cn -eq '1')
                $failedNotified = ($fn -eq $true -or [string]$fn -eq 'True' -or [string]$fn -eq 'true' -or [string]$fn -eq '1')
            }
        }
    }
    $childAlive = ($childPid -gt 0 -and (Test-GitHubResidentDispatchProcessAlive -ProcessId $childPid))

    # DISPATCH-027: READY result parked for the operator's local publication decision.
    # Free the selection once the child exits; keep the paper and the deliverables.
    if ($life -eq 'AWAITING_PUBLICATION_DECISION' -and -not (Test-GitHubResidentDispatchPublicationDecided -RepoRoot $RepoRoot -JobId $jobId)) {
        if ($childAlive) {
            if (-not [bool]$own.Ok -and [string]$own.Certainty -ne 'DEAD') {
                $h = ConvertTo-GitHubResidentDispatchHashtable $state
                $h['status'] = 'BLOCKED'
                $h['reason'] = 'CHILD_OWNERSHIP_UNKNOWN'
                Save-GitHubResidentDispatchState -RepoRoot $RepoRoot -State $h
                return [pscustomobject]@{
                    Ok = $false; Reason = 'CHILD_OWNERSHIP_UNKNOWN'; Terminal = $false
                    Lifecycle = $life; JobId = $jobId; ChildAlive = $true
                }
            }
            return [pscustomobject]@{
                Ok = $true; Reason = 'WAITING_CHILD_EXIT_AFTER_PARK'; Terminal = $false
                Lifecycle = $life; JobId = $jobId; ChildAlive = $true
            }
        }
        $queue = Read-GitHubResidentDispatchQueue -RepoRoot $RepoRoot
        $queue = Update-GitHubResidentDispatchQueueItemFields -Queue $queue -JobId $jobId -ContentSha256 $hash -Set @{
            status                             = 'parked'
            observed_lifecycle                 = $life
            parked_at                          = (Get-GitHubResidentDispatchUtcNow).ToString('o')
            request_id                         = $rid
            attempt_id                         = $aid
            execution_attempt_started_at       = ''
            still_running_heartbeat_attempt_at = ''
        }
        Save-GitHubResidentDispatchQueue -RepoRoot $RepoRoot -Queue $queue
        $cleared = Clear-GitHubResidentDispatchSelectionFields -State $state
        $ch = ConvertTo-GitHubResidentDispatchHashtable $cleared
        $ch['status'] = 'ACTIVE'
        $ch['reason'] = 'SELECTED_PARKED_AWAITING_PUBLICATION'
        Save-GitHubResidentDispatchState -RepoRoot $RepoRoot -State $ch
        Write-GitHubResidentDispatchLog -RepoRoot $RepoRoot -Message ("SELECTED_PARKED job={0} hash={1}" -f $jobId, $hash)
        return [pscustomobject]@{
            Ok = $true; Reason = 'PARKED'; Terminal = $false; Parked = $true; Lifecycle = $life
            JobId = $jobId; ChildAlive = $false
        }
    }

    $terminalSet = @('COMPLETED', 'FAILED', 'BLOCKED', 'REJECTED', 'SKIPPED', 'DISCARDED')
    if ($life -in $terminalSet) {
        # Persist first-observed terminal timestamp (survives restart); measure notify wait from it.
        $termAt = [string](Get-GitHubResidentDispatchProp $state 'selected_terminal_observed_at' '')
        if ([string]::IsNullOrWhiteSpace($termAt)) {
            $hTerm = ConvertTo-GitHubResidentDispatchHashtable $state
            $termAt = (Get-GitHubResidentDispatchUtcNow).ToString('o')
            $hTerm['selected_terminal_observed_at'] = $termAt
            $hTerm['selected_terminal_lifecycle'] = $life
            Save-GitHubResidentDispatchState -RepoRoot $RepoRoot -State $hTerm
            $state = Read-GitHubResidentDispatchState -RepoRoot $RepoRoot
        }

        # Wait for owned child normal exit + notify flags; never Force-kill on terminal detect.
        if ($childAlive) {
            if (-not [bool]$own.Ok -and [string]$own.Certainty -ne 'DEAD') {
                $h = ConvertTo-GitHubResidentDispatchHashtable $state
                $h['status'] = 'BLOCKED'
                $h['reason'] = 'CHILD_OWNERSHIP_UNKNOWN'
                Save-GitHubResidentDispatchState -RepoRoot $RepoRoot -State $h
                return [pscustomobject]@{
                    Ok = $false; Reason = 'CHILD_OWNERSHIP_UNKNOWN'; Terminal = $false
                    Lifecycle = $life; JobId = $jobId; ChildAlive = $true
                }
            }
            return [pscustomobject]@{
                Ok = $true; Reason = 'WAITING_CHILD_EXIT_AFTER_TERMINAL'; Terminal = $false
                Lifecycle = $life; JobId = $jobId; ChildAlive = $true
            }
        }
        $notifyOk = $true
        if ($life -eq 'COMPLETED' -and -not $completedNotified) { $notifyOk = $false }
        if ($life -eq 'FAILED' -and -not $failedNotified) { $notifyOk = $false }
        if ($life -eq 'BLOCKED' -and -not $failedNotified -and -not $completedNotified) {
            # BLOCKED may set either flag depending on path; allow if request_id present.
            if ([string]::IsNullOrWhiteSpace($rid)) { $notifyOk = $false }
        }
        if (-not $notifyOk) {
            $timedOut = $false
            try {
                $observedDt = [datetime]::Parse($termAt, $null, [Globalization.DateTimeStyles]::RoundtripKind).ToUniversalTime()
                $ageSec = ((Get-GitHubResidentDispatchUtcNow) - $observedDt).TotalSeconds
                if ($ageSec -ge $NotifyWaitTimeoutSec) { $timedOut = $true }
            }
            catch {
                # Unreadable timestamp: fail closed to timeout path so selection cannot starve forever.
                $timedOut = $true
            }
            if ($timedOut) {
                # DISPATCH-034 Change 1b: speak once before terminalizing when FAILED/BLOCKED stayed unnotified.
                if ($life -in @('FAILED', 'BLOCKED')) {
                    $fbKind = $(if ($life -eq 'BLOCKED') { 'BLOCKED' } else { 'FAILED' })
                    $fbDetail = 'NOTIFY_TIMEOUT_AFTER_TERMINAL: terminal notice was not delivered'
                    [void](Send-GitHubResidentDispatchLifecycleNotice -RepoRoot $RepoRoot -Kind $fbKind `
                            -JobId $jobId -Detail $fbDetail `
                            -CaptureName ('notify-timeout-fallback-' + $jobId + '.capture.json') `
                            -LogTag 'NOTIFY_TIMEOUT_FALLBACK')
                }
                # Do NOT kill child (already exited), do NOT fabricate notify flags, do NOT mark completed.
                $queue = Read-GitHubResidentDispatchQueue -RepoRoot $RepoRoot
                $queue = Update-GitHubResidentDispatchQueueItemFields -Queue $queue -JobId $jobId -ContentSha256 $hash -Set @{
                    status               = 'terminal'
                    terminal_lifecycle   = 'BLOCKED'
                    observed_lifecycle   = $life
                    block_reason         = 'NOTIFY_TIMEOUT_AFTER_TERMINAL'
                    request_id           = $rid
                    attempt_id           = $aid
                }
                Save-GitHubResidentDispatchQueue -RepoRoot $RepoRoot -Queue $queue
                $cleared = Clear-GitHubResidentDispatchSelectionFields -State $state
                $ch = ConvertTo-GitHubResidentDispatchHashtable $cleared
                $ch['status'] = 'ACTIVE'
                $ch['reason'] = 'NOTIFY_TIMEOUT_AFTER_TERMINAL'
                Save-GitHubResidentDispatchState -RepoRoot $RepoRoot -State $ch
                $cleanupNto = Remove-GitHubResidentDispatchMaterializedJobPaper -RepoRoot $RepoRoot -JobId $jobId `
                    -ExpectedSha256 $hash -Reason 'terminal_cleanup' -ContentSha256 $hash
                Write-GitHubResidentDispatchLog -RepoRoot $RepoRoot -Message (
                    "NOTIFY_TIMEOUT_AFTER_TERMINAL job={0} observed_life={1} timeout_sec={2}" -f `
                        $jobId, $life, $NotifyWaitTimeoutSec)
                return [pscustomobject]@{
                    Ok = $true; Reason = 'NOTIFY_TIMEOUT_AFTER_TERMINAL'; Terminal = $true
                    Lifecycle = 'BLOCKED'; ObservedLifecycle = $life
                    JobId = $jobId; ChildAlive = $false; MaterializedCleanup = $cleanupNto
                }
            }
            return [pscustomobject]@{
                Ok = $true; Reason = 'WAITING_NOTIFY_AFTER_TERMINAL'; Terminal = $false
                Lifecycle = $life; JobId = $jobId; ChildAlive = $false
            }
        }
        $queue = Read-GitHubResidentDispatchQueue -RepoRoot $RepoRoot
        $queue = Update-GitHubResidentDispatchQueueItemFields -Queue $queue -JobId $jobId -ContentSha256 $hash -Set @{
            status             = 'terminal'
            terminal_lifecycle = $life
            request_id         = $rid
            attempt_id         = $aid
        }
        Save-GitHubResidentDispatchQueue -RepoRoot $RepoRoot -Queue $queue
        $cleared = Clear-GitHubResidentDispatchSelectionFields -State $state
        $ch = ConvertTo-GitHubResidentDispatchHashtable $cleared
        $ch['status'] = 'ACTIVE'
        $ch['reason'] = ('SELECTED_TERMINAL_' + $life)
        Save-GitHubResidentDispatchState -RepoRoot $RepoRoot -State $ch
        # Finding 3: paper cleanup strictly after terminal record (own Host no longer needs the file).
        $cleanupTerm = Remove-GitHubResidentDispatchMaterializedJobPaper -RepoRoot $RepoRoot -JobId $jobId `
            -ExpectedSha256 $hash -Reason 'terminal_cleanup' -ContentSha256 $hash
        Write-GitHubResidentDispatchLog -RepoRoot $RepoRoot -Message ("SELECTED_TERMINAL job={0} life={1}" -f $jobId, $life)
        return [pscustomobject]@{
            Ok = $true; Reason = 'TERMINAL'; Terminal = $true; Lifecycle = $life
            JobId = $jobId; ChildAlive = $false; MaterializedCleanup = $cleanupTerm
        }
    }
    if (-not $childAlive) {
        # Dead without terminal lifecycle: BLOCKED; keep immutable evidence; free selection only when ownership was confirmed dead.
        if ($childPid -gt 0 -and [string]$own.Certainty -eq 'UNKNOWN') {
            $h = ConvertTo-GitHubResidentDispatchHashtable $state
            $h['status'] = 'BLOCKED'
            $h['reason'] = 'CHILD_OWNERSHIP_UNKNOWN'
            Save-GitHubResidentDispatchState -RepoRoot $RepoRoot -State $h
            return [pscustomobject]@{
                Ok = $false; Reason = 'CHILD_OWNERSHIP_UNKNOWN'; Terminal = $false
                Lifecycle = $life; JobId = $jobId; ChildAlive = $false
            }
        }
        # DISPATCH-033: a current-generation host deadline returns the job to the queue
        # (fresh host window). Ownership UNKNOWN above wins; stale/foreign deadline
        # evidence falls through to CHILD_EXIT_WITHOUT_TERMINAL.
        $startUtcSel = [string](Get-GitHubResidentDispatchProp $state 'selected_child_start_time_utc' '')
        $dlEv = Test-GitHubResidentDispatchChildDeadlineExitEvidence -RepoRoot $RepoRoot `
            -JobId $jobId -SelectedChildStartTimeUtc $startUtcSel
        if ([bool]$dlEv.IsDeadline) {
            $queue = Read-GitHubResidentDispatchQueue -RepoRoot $RepoRoot
            $qItem = Find-GitHubResidentDispatchQueueItem -Queue $queue -JobId $jobId -ContentSha256 $hash
            $prevExits = 0
            if ($null -ne $qItem) {
                try {
                    $prevExits = [int](Get-GitHubResidentDispatchProp $qItem 'child_deadline_exits' 0)
                }
                catch { $prevExits = 0 }
            }
            $nowDl = (Get-GitHubResidentDispatchUtcNow).ToString('o')
            $queue = Update-GitHubResidentDispatchQueueItemFields -Queue $queue -JobId $jobId -ContentSha256 $hash -Set @{
                status                             = 'queued'
                child_deadline_exits               = ($prevExits + 1)
                last_child_deadline_at             = $nowDl
                request_id                         = $rid
                attempt_id                         = $aid
                execution_attempt_started_at       = ''
                still_running_heartbeat_attempt_at = ''
            }
            Save-GitHubResidentDispatchQueue -RepoRoot $RepoRoot -Queue $queue
            $cleared = Clear-GitHubResidentDispatchSelectionFields -State $state
            $ch = ConvertTo-GitHubResidentDispatchHashtable $cleared
            $ch['status'] = 'ACTIVE'
            $ch['reason'] = 'CHILD_DEADLINE_RESPAWN'
            Save-GitHubResidentDispatchState -RepoRoot $RepoRoot -State $ch
            # Do NOT run terminal materialized-paper cleanup — job is still in flight.
            Write-GitHubResidentDispatchLog -RepoRoot $RepoRoot -Message (
                "CHILD_HOST_DEADLINE_RESPAWN job={0}" -f $jobId)
            return [pscustomobject]@{
                Ok = $true; Reason = 'CHILD_DEADLINE_RESPAWN'; Terminal = $false
                Lifecycle = $life; JobId = $jobId; ChildAlive = $false
                DeadlineExits = ($prevExits + 1)
            }
        }
        $queue = Read-GitHubResidentDispatchQueue -RepoRoot $RepoRoot
        $queue = Update-GitHubResidentDispatchQueueItemFields -Queue $queue -JobId $jobId -ContentSha256 $hash -Set @{
            status             = 'terminal'
            terminal_lifecycle = 'BLOCKED'
            request_id         = $rid
            attempt_id         = $aid
        }
        Save-GitHubResidentDispatchQueue -RepoRoot $RepoRoot -Queue $queue
        $cleared = Clear-GitHubResidentDispatchSelectionFields -State $state
        $ch = ConvertTo-GitHubResidentDispatchHashtable $cleared
        $ch['status'] = 'ACTIVE'
        $ch['reason'] = 'CHILD_EXIT_WITHOUT_TERMINAL'
        Save-GitHubResidentDispatchState -RepoRoot $RepoRoot -State $ch
        $cleanupCex = Remove-GitHubResidentDispatchMaterializedJobPaper -RepoRoot $RepoRoot -JobId $jobId `
            -ExpectedSha256 $hash -Reason 'terminal_cleanup' -ContentSha256 $hash
        Write-GitHubResidentDispatchLog -RepoRoot $RepoRoot -Message ("CHILD_EXIT_BLOCKED job={0} life={1}" -f $jobId, $life)
        return [pscustomobject]@{
            Ok = $true; Reason = 'CHILD_EXIT_WITHOUT_TERMINAL'; Terminal = $true
            Lifecycle = 'BLOCKED'; JobId = $jobId; ChildAlive = $false; MaterializedCleanup = $cleanupCex
        }
    }
    # DISPATCH-072: heartbeat only on this still-executing return. Terminal, parked,
    # and deadline-respawn returns above do not send one.
    try {
        Invoke-GitHubResidentDispatchStillRunningHeartbeat -RepoRoot $RepoRoot -JobId $jobId -ContentSha256 $hash
    }
    catch {
        Write-GitHubResidentDispatchLog -RepoRoot $RepoRoot -Message ("STILL_RUNNING_NOTIFY_FAILED job={0}" -f $jobId)
    }
    return [pscustomobject]@{
        Ok = $true; Reason = 'IN_FLIGHT'; Terminal = $false; Lifecycle = $life
        JobId = $jobId; ChildAlive = $true
    }
}

function Get-GitHubResidentDispatchSelectionCleanlinessBlockPath {
    param([Parameter(Mandatory = $true)][string]$RepoRoot)
    return (Join-Path (Get-GitHubResidentDispatchDir -RepoRoot $RepoRoot) 'selection-cleanliness-block.json')
}

function Get-GitHubResidentDispatchSelectionCleanlinessNotifyPath {
    param([Parameter(Mandatory = $true)][string]$RepoRoot)
    return (Join-Path (Get-GitHubResidentDispatchDir -RepoRoot $RepoRoot) 'selection-cleanliness-notify.json')
}

function Normalize-GitHubResidentDispatchRelPath([string]$Raw) {
    if ($null -eq $Raw) { return '' }
    $p = [string]$Raw
    $p = $p.Trim().Trim('"').Trim("'")
    if ($p.StartsWith('./')) { $p = $p.Substring(2) }
    $p = $p -replace '\\', '/'
    while ($p.Contains('//')) { $p = $p -replace '//', '/' }
    return $p.TrimStart('/')
}

function Test-GitHubResidentDispatchAllowTokenInterpretable {
    <#
      DISPATCH-011: refuse to interpret absolute / traversal / empty tokens.
      Uninterpretable tokens are skipped (do NOT widen allowance).
    #>
    param([string]$Token)
    $t = Normalize-GitHubResidentDispatchRelPath $Token
    if ([string]::IsNullOrWhiteSpace($t)) {
        return [pscustomobject]@{ Ok = $false; Reason = 'EMPTY'; Token = $t }
    }
    if ($t.Contains(':') -or $t.StartsWith('/')) {
        return [pscustomobject]@{ Ok = $false; Reason = 'ABSOLUTE'; Token = $t }
    }
    if ($t -match '(^|/)\.\.(/|$)') {
        return [pscustomobject]@{ Ok = $false; Reason = 'TRAVERSAL'; Token = $t }
    }
    return [pscustomobject]@{ Ok = $true; Reason = ''; Token = $t }
}

function Get-GitHubResidentDispatchJobAllowPathTokensFromPaper {
    <#
      Read candidate allow_paths / intake_allow_paths from Job paper front matter.
      Supports YAML list under allow_paths: and comma forms.
    #>
    param([Parameter(Mandatory = $true)][string]$PaperText)
    $tokens = New-Object System.Collections.Generic.List[string]
    $uninterpreted = New-Object System.Collections.Generic.List[string]
    if ([string]::IsNullOrWhiteSpace($PaperText)) {
        return [pscustomobject]@{ Tokens = @(); Uninterpreted = @() }
    }
    $fm = ''
    if ($PaperText -match '(?s)\A---\r?\n(.*?)\r?\n---\r?\n') {
        $fm = [string]$Matches[1]
    }
    if ([string]::IsNullOrWhiteSpace($fm)) {
        return [pscustomobject]@{ Tokens = @(); Uninterpreted = @() }
    }

    if ($fm -match '(?ms)^allow_paths\s*:\s*\r?\n((?:\s*-\s+.+\r?\n?)+)') {
        $block = [string]$Matches[1]
        foreach ($line in ($block -split '\r?\n')) {
            if ($line -match '^\s*-\s+(.+?)\s*$') {
                $raw = [string]$Matches[1].Trim().Trim('"').Trim("'")
                $chk = Test-GitHubResidentDispatchAllowTokenInterpretable -Token $raw
                if ($chk.Ok) { [void]$tokens.Add([string]$chk.Token) }
                else { [void]$uninterpreted.Add($raw) }
            }
        }
    }
    elseif ($fm -match '(?m)^allow_paths\s*:\s*(.+?)\s*$') {
        $rawLine = [string]$Matches[1]
        if ($rawLine -match '^\s*\[') {
            [void]$uninterpreted.Add($rawLine)
        }
        else {
            foreach ($part in @($rawLine -split ',')) {
                $raw = $part.Trim().Trim('"').Trim("'")
                if ([string]::IsNullOrWhiteSpace($raw)) { continue }
                $chk = Test-GitHubResidentDispatchAllowTokenInterpretable -Token $raw
                if ($chk.Ok) { [void]$tokens.Add([string]$chk.Token) }
                else { [void]$uninterpreted.Add($raw) }
            }
        }
    }

    if ($fm -match '(?m)^intake_allow_paths\s*:\s*(.+?)\s*$') {
        $rawLine = [string]$Matches[1]
        if ($rawLine -match '[\r\n]' -or $rawLine -match '^\s*\[' -or $rawLine -match '^\s*-') {
            [void]$uninterpreted.Add($rawLine)
        }
        else {
            foreach ($part in @($rawLine -split ',')) {
                $raw = $part.Trim().Trim('"').Trim("'")
                if ([string]::IsNullOrWhiteSpace($raw)) { continue }
                $chk = Test-GitHubResidentDispatchAllowTokenInterpretable -Token $raw
                if ($chk.Ok) { [void]$tokens.Add([string]$chk.Token) }
                else { [void]$uninterpreted.Add($raw) }
            }
        }
    }

    $seen = @{}
    $uniq = New-Object System.Collections.Generic.List[string]
    foreach ($t in @($tokens)) {
        $k = $t.ToLowerInvariant()
        if ($seen.ContainsKey($k)) { continue }
        $seen[$k] = $true
        [void]$uniq.Add($t)
    }
    return [pscustomobject]@{
        Tokens        = @($uniq.ToArray())
        Uninterpreted = @($uninterpreted.ToArray())
    }
}

function Test-GitHubResidentDispatchDirtPathAllowed {
    param(
        [Parameter(Mandatory = $true)][string]$RelPath,
        [Parameter(Mandatory = $true)][string]$JobId,
        [string[]]$AllowTokens = @()
    )
    $n = (Normalize-GitHubResidentDispatchRelPath $RelPath).ToLowerInvariant()
    if ([string]::IsNullOrWhiteSpace($n)) { return $false }
    $paper = ('jobs/inbox/' + $JobId + '.md').ToLowerInvariant()
    if ($n -eq $paper) { return $true }
    if ($n -eq '.pipeline-local' -or $n.StartsWith('.pipeline-local/')) { return $true }
    foreach ($tok in @($AllowTokens)) {
        $chk = Test-GitHubResidentDispatchAllowTokenInterpretable -Token $tok
        if (-not $chk.Ok) { continue }
        $t = ([string]$chk.Token).ToLowerInvariant()
        if ($t.Contains('*') -or $t.Contains('?')) {
            if ($n -like $t) { return $true }
            continue
        }
        if ($t.EndsWith('/')) {
            if ($n.StartsWith($t) -or (($n + '/') -eq $t)) { return $true }
            continue
        }
        if ($n -eq $t) { return $true }
        if ($n.StartsWith($t + '/')) { return $true }
    }
    return $false
}

function Get-GitHubResidentDispatchPorcelainDirtyPaths {
    param([Parameter(Mandatory = $true)][string]$RepoRoot)
    $safe = $RepoRoot -replace '\\', '/'
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    $o = & git -c "safe.directory=$safe" -C $RepoRoot status --porcelain=v1 -uall 2>&1
    $c = $LASTEXITCODE
    $ErrorActionPreference = $prev
    if ($c -ne 0) {
        $detail = (($o | ForEach-Object { "$_" }) -join "`n").Trim()
        return [pscustomobject]@{
            Ok = $false; Reason = 'GIT_STATUS_FAILED'; Paths = @(); Detail = $detail
        }
    }
    $paths = New-Object System.Collections.Generic.List[string]
    foreach ($line in @($o)) {
        $s = [string]$line
        if ([string]::IsNullOrWhiteSpace($s)) { continue }
        if ($s.Length -lt 4) { continue }
        $rest = $s.Substring(3)
        if ($rest -match '\s+->\s+') {
            $parts = $rest -split '\s+->\s+', 2
            foreach ($side in @($parts)) {
                $p = Normalize-GitHubResidentDispatchRelPath ($side.Trim().Trim('"'))
                if (-not [string]::IsNullOrWhiteSpace($p)) { [void]$paths.Add($p) }
            }
        }
        else {
            $p = Normalize-GitHubResidentDispatchRelPath ($rest.Trim().Trim('"'))
            if (-not [string]::IsNullOrWhiteSpace($p)) { [void]$paths.Add($p) }
        }
    }
    $seen = @{}
    $uniq = New-Object System.Collections.Generic.List[string]
    foreach ($p in @($paths)) {
        $k = $p.ToLowerInvariant()
        if ($seen.ContainsKey($k)) { continue }
        $seen[$k] = $true
        [void]$uniq.Add($p)
    }
    return [pscustomobject]@{
        Ok = $true; Reason = ''; Paths = @($uniq.ToArray()); Detail = ''
    }
}

function Test-GitHubResidentDispatchSelectionCleanliness {
    param(
        [Parameter(Mandatory = $true)][string]$RepoRoot,
        [Parameter(Mandatory = $true)][string]$JobId,
        [Parameter(Mandatory = $true)][string]$PaperText,
        [string[]]$ExtraAllowTokens = @()
    )
    $dirty = Get-GitHubResidentDispatchPorcelainDirtyPaths -RepoRoot $RepoRoot
    if (-not $dirty.Ok) {
        return [pscustomobject]@{
            Ok                 = $false
            Reason             = 'WORKSPACE_DIRT_MEASUREMENT_FAILED'
            ForeignPaths       = @()
            DirtyPaths         = @()
            AllowTokens        = @()
            UninterpretedAllow = @()
            Detail             = [string]$dirty.Detail
        }
    }
    $parsed = Get-GitHubResidentDispatchJobAllowPathTokensFromPaper -PaperText $PaperText
    $allowAll = @(@($parsed.Tokens) + @($ExtraAllowTokens | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) }))
    $foreign = New-Object System.Collections.Generic.List[string]
    foreach ($p in @($dirty.Paths)) {
        if (-not (Test-GitHubResidentDispatchDirtPathAllowed -RelPath $p -JobId $JobId -AllowTokens $allowAll)) {
            [void]$foreign.Add($p)
        }
    }
    if ($foreign.Count -gt 0) {
        return [pscustomobject]@{
            Ok                 = $false
            Reason             = 'WORKSPACE_FOREIGN_DIRT'
            ForeignPaths       = @($foreign.ToArray())
            DirtyPaths         = @($dirty.Paths)
            AllowTokens        = @($parsed.Tokens)
            UninterpretedAllow = @($parsed.Uninterpreted)
            Detail             = ''
        }
    }
    return [pscustomobject]@{
        Ok                 = $true
        Reason             = 'CLEAN'
        ForeignPaths       = @()
        DirtyPaths         = @($dirty.Paths)
        AllowTokens        = @($parsed.Tokens)
        UninterpretedAllow = @($parsed.Uninterpreted)
        Detail             = ''
    }
}

function Save-GitHubResidentDispatchSelectionCleanlinessBlock {
    param(
        [Parameter(Mandatory = $true)][string]$RepoRoot,
        [Parameter(Mandatory = $true)][string]$JobId,
        [Parameter(Mandatory = $true)][string]$ContentSha256,
        [Parameter(Mandatory = $true)][string]$Reason,
        [string[]]$ForeignPaths = @(),
        [string]$Detail = ''
    )
    $path = Get-GitHubResidentDispatchSelectionCleanlinessBlockPath -RepoRoot $RepoRoot
    $obj = [ordered]@{
        schema_version = 1
        job_id         = $JobId
        content_sha256 = $ContentSha256.ToLowerInvariant()
        reason         = $Reason
        foreign_paths  = @($ForeignPaths)
        detail         = $Detail
        blocked_at     = (Get-GitHubResidentDispatchUtcNow).ToString('o')
    }
    $utf8 = New-Object System.Text.UTF8Encoding $false
    [System.IO.File]::WriteAllText($path, (($obj | ConvertTo-Json -Depth 6) + "`n"), $utf8)
    return $path
}

function Clear-GitHubResidentDispatchSelectionCleanlinessBlock {
    param([Parameter(Mandatory = $true)][string]$RepoRoot)
    $path = Get-GitHubResidentDispatchSelectionCleanlinessBlockPath -RepoRoot $RepoRoot
    if (Test-Path -LiteralPath $path) {
        Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue
    }
}

function Get-GitHubResidentDispatchSelectionCleanlinessFingerprint {
    param(
        [Parameter(Mandatory = $true)][string]$JobId,
        [string[]]$ForeignPaths = @(),
        [Parameter(Mandatory = $true)][string]$Reason
    )
    $sorted = @($ForeignPaths | ForEach-Object { (Normalize-GitHubResidentDispatchRelPath $_).ToLowerInvariant() } | Sort-Object)
    $payload = ($JobId + '|' + $Reason + '|' + ($sorted -join ';'))
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($payload)
    return (Get-GitHubResidentDispatchSha256HexFromBytes -Bytes $bytes)
}

function Send-GitHubResidentDispatchSelectionCleanlinessNotice {
    <#
      DISPATCH-009 v1 skeleton via Send-TelegramLifecycleNotification.
      Notify on transition into blocked fingerprint only (not every cycle).
    #>
    param(
        [Parameter(Mandatory = $true)][string]$RepoRoot,
        [Parameter(Mandatory = $true)][string]$JobId,
        [Parameter(Mandatory = $true)][string]$Reason,
        [string[]]$ForeignPaths = @(),
        [string]$Detail = ''
    )
    $fp = Get-GitHubResidentDispatchSelectionCleanlinessFingerprint -JobId $JobId -ForeignPaths $ForeignPaths -Reason $Reason
    $notifyPath = Get-GitHubResidentDispatchSelectionCleanlinessNotifyPath -RepoRoot $RepoRoot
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

    $capPaths = @($ForeignPaths | Select-Object -First 8)
    $more = [Math]::Max(0, @($ForeignPaths).Count - $capPaths.Count)
    if (@($ForeignPaths).Count -eq 0) {
        $pathLine = $(if ([string]::IsNullOrWhiteSpace($Detail)) { 'Workspace dirt could not be measured.' } else { $Detail })
    }
    else {
        $pathLine = 'Foreign dirty: ' + ($capPaths -join ', ')
        if ($more -gt 0) { $pathLine = $pathLine + (' (+{0} more)' -f $more) }
    }
    $detailText = $pathLine
    if ($Reason -eq 'WORKSPACE_DIRT_MEASUREMENT_FAILED' -and -not [string]::IsNullOrWhiteSpace($Detail)) {
        $detailText = 'Dirt measurement failed. ' + $Detail
    }

    $capture = Join-Path (Get-GitHubResidentDispatchDir -RepoRoot $RepoRoot) 'selection-cleanliness-notice.capture.json'
    $hereCommon = Split-Path -Parent $PSCommandPath
    if ([string]::IsNullOrWhiteSpace($hereCommon)) { $hereCommon = (Get-Location).Path }
    $sendPs1 = Join-Path $hereCommon 'Send-TelegramLifecycleNotification.ps1'

    $dry = $false
    if ($script:GitHubResidentDispatchSelectionNotifyDryRun -eq $true) { $dry = $true }
    if ([string]$env:RESIDENT_DISPATCH_SELECTION_NOTIFY_DRY_RUN -eq '1') { $dry = $true }

    $sent = $false
    $sendReason = 'SKIPPED_NO_SENDER'
    if (Test-Path -LiteralPath $sendPs1) {
        $arg = @(
            '-NoProfile', '-ExecutionPolicy', 'Bypass',
            '-File', $sendPs1,
            '-Kind', 'BLOCKED',
            '-JobId', $JobId,
            '-Detail', $detailText,
            '-RepoRoot', $RepoRoot,
            '-CapturePath', $capture
        )
        if ($dry) { $arg += '-DryRun' }
        $prevEap = $ErrorActionPreference
        $ErrorActionPreference = 'Continue'
        $null = & 'C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe' @arg 2>&1
        $code = [int]$LASTEXITCODE
        $ErrorActionPreference = $prevEap
        if ($code -eq 0) {
            $sent = $true
            $sendReason = $(if ($dry) { 'DRY_RUN_CAPTURED' } else { 'SENT' })
        }
        else {
            $sendReason = 'SEND_FAILED_' + $code
        }
    }

    $utf8 = New-Object System.Text.UTF8Encoding $false
    $rec = [ordered]@{
        fingerprint = $fp
        job_id      = $JobId
        reason      = $Reason
        notified_at = (Get-GitHubResidentDispatchUtcNow).ToString('o')
        send_reason = $sendReason
        capture     = $capture
    }
    [System.IO.File]::WriteAllText($notifyPath, (($rec | ConvertTo-Json -Depth 5) + "`n"), $utf8)
    Write-GitHubResidentDispatchLog -RepoRoot $RepoRoot -Message (
        ("SELECTION_CLEANLINESS_NOTIFY job={0} reason={1} send={2} fp={3}" -f $JobId, $Reason, $sendReason, $fp.Substring(0, [Math]::Min(8, $fp.Length))))
    return [pscustomobject]@{
        Ok = $true; Reason = $sendReason; Fingerprint = $fp; Sent = $sent; CapturePath = $capture
    }
}

function Test-GitHubResidentDispatchForeignDirtIsParkedDeliverablesOnly {
    <#
      DISPATCH-090 Section 3: each foreign path is attributed to a parked job when
      that job's parked context lists it as a paper allow path or a READY deliverable.
      If any foreign path cannot be attributed, the Blocked notice stays.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$RepoRoot,
        [string[]]$ForeignPaths = @()
    )
    $paths = @($ForeignPaths | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) })
    if ($paths.Count -eq 0) { return $false }
    $queue = Read-GitHubResidentDispatchQueue -RepoRoot $RepoRoot
    $parked = New-Object System.Collections.Generic.List[string]
    if ($null -ne $queue -and $null -ne $queue.items) {
        foreach ($it in @($queue.items)) {
            if ([string]$it.status -eq 'parked' -and -not [string]::IsNullOrWhiteSpace([string]$it.job_id)) {
                [void]$parked.Add([string]$it.job_id)
            }
        }
    }
    if ($parked.Count -eq 0) { return $false }
    $contexts = @{}
    foreach ($jid in @($parked)) {
        $ctx = Get-GitHubResidentDispatchParkedJobContext -RepoRoot $RepoRoot -JobId $jid
        if ([bool]$ctx.Ok) { $contexts[$jid] = $ctx }
    }
    if ($contexts.Count -eq 0) { return $false }
    foreach ($p in $paths) {
        $hit = $false
        foreach ($jid in @($contexts.Keys)) {
            $ctx = $contexts[$jid]
            $allow = @(@($ctx.PaperTokens) + @($ctx.ReadyTokens))
            if (Test-GitHubResidentDispatchDirtPathAllowed -RelPath $p -JobId $jid -AllowTokens $allow) {
                $hit = $true
                break
            }
        }
        if (-not $hit) { return $false }
    }
    return $true
}

function Invoke-GitHubResidentDispatchSelectionCleanlinessGate {
    param(
        [Parameter(Mandatory = $true)][string]$RepoRoot,
        [Parameter(Mandatory = $true)][string]$JobId,
        [Parameter(Mandatory = $true)][string]$ContentSha256,
        [Parameter(Mandatory = $true)][string]$PaperText,
        [string[]]$ExtraAllowTokens = @()
    )
    $clean = Test-GitHubResidentDispatchSelectionCleanliness -RepoRoot $RepoRoot -JobId $JobId -PaperText $PaperText `
        -ExtraAllowTokens $ExtraAllowTokens
    if ([bool]$clean.Ok) {
        Clear-GitHubResidentDispatchSelectionCleanlinessBlock -RepoRoot $RepoRoot
        $np = Get-GitHubResidentDispatchSelectionCleanlinessNotifyPath -RepoRoot $RepoRoot
        if (Test-Path -LiteralPath $np) {
            Remove-Item -LiteralPath $np -Force -ErrorAction SilentlyContinue
        }
        return [pscustomobject]@{
            Ok = $true; Reason = 'CLEAN'; Selected = $true
            ForeignPaths = @(); BlockPath = ''; Notify = $null
        }
    }

    $blockPath = Save-GitHubResidentDispatchSelectionCleanlinessBlock -RepoRoot $RepoRoot `
        -JobId $JobId -ContentSha256 $ContentSha256 -Reason ([string]$clean.Reason) `
        -ForeignPaths @($clean.ForeignPaths) -Detail ([string]$clean.Detail)
    Write-GitHubResidentDispatchLog -RepoRoot $RepoRoot -Message (
        ("SELECTION_CLEANLINESS_BLOCK job={0} reason={1} foreign={2}" -f `
                $JobId, [string]$clean.Reason, ((@($clean.ForeignPaths) -join ','))))
    $notify = $null
    $parkedOnly = $false
    if ([string]$clean.Reason -eq 'WORKSPACE_FOREIGN_DIRT') {
        $parkedOnly = Test-GitHubResidentDispatchForeignDirtIsParkedDeliverablesOnly -RepoRoot $RepoRoot `
            -ForeignPaths @($clean.ForeignPaths)
    }
    if ($parkedOnly) {
        Write-GitHubResidentDispatchLog -RepoRoot $RepoRoot -Message (
            ("SELECTION_CLEANLINESS_NOTIFY job={0} reason={1} send={2}" -f $JobId, [string]$clean.Reason, 'SUPPRESSED_PARKED_DELIVERABLES'))
        $notify = [pscustomobject]@{ Ok = $true; Reason = 'SUPPRESSED_PARKED_DELIVERABLES'; Sent = $false }
    }
    else {
        $notify = Send-GitHubResidentDispatchSelectionCleanlinessNotice -RepoRoot $RepoRoot `
            -JobId $JobId -Reason ([string]$clean.Reason) -ForeignPaths @($clean.ForeignPaths) `
            -Detail ([string]$clean.Detail)
    }
    return [pscustomobject]@{
        Ok           = $false
        Reason       = [string]$clean.Reason
        Selected     = $false
        ForeignPaths = @($clean.ForeignPaths)
        BlockPath    = $blockPath
        Notify       = $notify
    }
}

function Test-GitHubResidentDispatchPublicationDecided {
    param([Parameter(Mandatory = $true)][string]$RepoRoot, [Parameter(Mandatory = $true)][string]$JobId)
    if (-not (Get-Command Test-PublicationDecisionExists -ErrorAction SilentlyContinue)) { return $false }
    return [bool](Test-PublicationDecisionExists -RepoRoot $RepoRoot -JobId $JobId)
}

function Get-GitHubResidentDispatchFrontMatterValue {
    param([string]$PaperText, [string]$Key)
    if ([string]::IsNullOrWhiteSpace($PaperText)) { return '' }
    if ($PaperText -notmatch '(?s)\A\uFEFF?---\r?\n(.*?)\r?\n---\r?\n') { return '' }
    $fm = [string]$Matches[1]
    if ($fm -match ('(?m)^{0}\s*:\s*(.+?)\s*$' -f [regex]::Escape($Key))) {
        return ([string]$Matches[1]).Trim().Trim('"').Trim("'")
    }
    return ''
}

function Get-GitHubResidentDispatchExecutionGateDecision {
    <#
      DISPATCH-027: classify the Telegram approval row for this Job against the exact hash.
      APPROVED = consumed approve for this hash (launch). REJECTED = consumed reject for this hash.
      HASH_MISMATCH = consumed decision bound to a different hash (never launch).
    #>
    param(
        [Parameter(Mandatory = $true)][string]$RepoRoot,
        [Parameter(Mandatory = $true)][string]$JobId,
        [Parameter(Mandatory = $true)][string]$ContentSha256
    )
    $want = $ContentSha256.Trim().ToLowerInvariant()
    if (-not (Get-Command Read-ApprovalState -ErrorAction SilentlyContinue) -or
        -not (Get-Command Get-ApprovalStatePath -ErrorAction SilentlyContinue) -or
        -not (Get-Command Get-JobProperty -ErrorAction SilentlyContinue)) {
        return [pscustomobject]@{ Kind = 'HELPER_MISSING'; Status = ''; Notified = $false; BoundSha = '' }
    }
    $st = $null
    try { $st = Read-ApprovalState -Path (Get-ApprovalStatePath -Repo $RepoRoot) } catch { $st = $null }
    if ($null -eq $st -or $null -eq $st.jobs -or -not $st.jobs.ContainsKey($JobId)) {
        return [pscustomobject]@{ Kind = 'NONE'; Status = ''; Notified = $false; BoundSha = '' }
    }
    $row = $st.jobs[$JobId]
    $status = [string](Get-JobProperty $row 'status')
    $decision = ([string](Get-JobProperty $row 'decision')).ToLowerInvariant()
    $usedRaw = Get-JobProperty $row 'used'
    $used = ($usedRaw -eq $true -or [string]$usedRaw -in @('True', 'true', '1'))
    $notifiedRaw = Get-JobProperty $row 'notified'
    $notified = ($notifiedRaw -eq $true -or [string]$notifiedRaw -in @('True', 'true', '1'))
    $bound = ([string](Get-JobProperty $row 'job_sha256')).Trim().ToLowerInvariant()
    $same = (-not [string]::IsNullOrWhiteSpace($bound) -and $bound -eq $want)
    $kind = 'INVALID'
    if ($used -and $decision -eq 'approve' -and $status -in @('APPROVED', 'COMPLETED')) {
        $kind = $(if ($same) { 'APPROVED' } else { 'HASH_MISMATCH' })
    }
    elseif (($used -and $decision -eq 'reject') -or $status -eq 'REJECTED') {
        $kind = $(if ($same) { 'REJECTED' } else { 'HASH_MISMATCH' })
    }
    elseif ($status -eq 'PENDING_APPROVAL') {
        $kind = $(if ($same) { 'PENDING' } else { 'PENDING_OTHER_HASH' })
    }
    return [pscustomobject]@{ Kind = $kind; Status = $status; Notified = $notified; BoundSha = $bound }
}

function Test-GitHubResidentDispatchIsEditorFamilyJob {
    param([string]$JobId)
    $jid = if ($null -eq $JobId) { '' } else { $JobId.Trim() }
    return ($jid.StartsWith('JOB-UE-EDITOR-', [StringComparison]::Ordinal))
}

function Get-GitHubResidentDispatchEditorWaitPath {
    param([Parameter(Mandatory = $true)][string]$RepoRoot)
    return (Join-Path (Get-GitHubResidentDispatchDir -RepoRoot $RepoRoot) 'exec-gate-editor-wait.json')
}

function Get-GitHubResidentDispatchEditorWaitNotifyPath {
    param([Parameter(Mandatory = $true)][string]$RepoRoot)
    return (Join-Path (Get-GitHubResidentDispatchDir -RepoRoot $RepoRoot) 'exec-gate-editor-wait-notify.json')
}

function Clear-GitHubResidentDispatchEditorWaitState {
    param([Parameter(Mandatory = $true)][string]$RepoRoot)
    foreach ($p in @(
            (Get-GitHubResidentDispatchEditorWaitPath -RepoRoot $RepoRoot),
            (Get-GitHubResidentDispatchEditorWaitNotifyPath -RepoRoot $RepoRoot)
        )) {
        if (Test-Path -LiteralPath $p) {
            try { Remove-Item -LiteralPath $p -Force -ErrorAction SilentlyContinue } catch { }
        }
    }
}

function Get-GitHubResidentDispatchEditorMcpUrl {
    <#
      DISPATCH-034 Change 3: read unreal-mcp url from served clone .cursor/mcp.json.
      Unconfigured (missing / absent / unparsable) → Ok=false, Unconfigured=true.
    #>
    param([Parameter(Mandatory = $true)][string]$RepoRoot)
    if (Get-Variable -Name GitHubResidentDispatchEditorProbeUrlOverride -Scope Script -ErrorAction SilentlyContinue) {
        $ov = [string]$script:GitHubResidentDispatchEditorProbeUrlOverride
        if (-not [string]::IsNullOrWhiteSpace($ov)) {
            return [pscustomobject]@{ Ok = $true; Unconfigured = $false; Url = $ov; Reason = 'OVERRIDE' }
        }
    }
    $mcpPath = Join-Path $RepoRoot '.cursor\mcp.json'
    if (-not (Test-Path -LiteralPath $mcpPath)) {
        return [pscustomobject]@{ Ok = $false; Unconfigured = $true; Url = ''; Reason = 'MCP_JSON_MISSING' }
    }
    try {
        $j = Get-Content -LiteralPath $mcpPath -Raw -Encoding UTF8 | ConvertFrom-Json
    }
    catch {
        return [pscustomobject]@{ Ok = $false; Unconfigured = $true; Url = ''; Reason = 'MCP_JSON_PARSE' }
    }
    if ($null -eq $j.mcpServers) {
        return [pscustomobject]@{ Ok = $false; Unconfigured = $true; Url = ''; Reason = 'MCP_SERVERS_MISSING' }
    }
    $srv = $null
    if ($null -ne $j.mcpServers.PSObject.Properties['unreal-mcp']) {
        $srv = $j.mcpServers.'unreal-mcp'
    }
    if ($null -eq $srv) {
        return [pscustomobject]@{ Ok = $false; Unconfigured = $true; Url = ''; Reason = 'MCP_SERVER_ABSENT' }
    }
    $url = ''
    if ($null -ne $srv.PSObject.Properties['url']) { $url = [string]$srv.url }
    if ([string]::IsNullOrWhiteSpace($url)) {
        return [pscustomobject]@{ Ok = $false; Unconfigured = $true; Url = ''; Reason = 'MCP_URL_EMPTY' }
    }
    try {
        $uri = [Uri]$url
        if (-not $uri.IsAbsoluteUri) {
            return [pscustomobject]@{ Ok = $false; Unconfigured = $true; Url = $url; Reason = 'MCP_URL_UNPARSABLE' }
        }
    }
    catch {
        return [pscustomobject]@{ Ok = $false; Unconfigured = $true; Url = $url; Reason = 'MCP_URL_UNPARSABLE' }
    }
    return [pscustomobject]@{ Ok = $true; Unconfigured = $false; Url = $url; Reason = 'OK' }
}

function Test-GitHubResidentDispatchEditorMcpProbe {
    <#
      MCP initialize POST to the configured url; success = HTTP 200.
      Fixtures may inject GitHubResidentDispatchEditorProbeInvoker.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$RepoRoot,
        [int]$TimeoutMs = 1500
    )
    if (Get-Variable -Name GitHubResidentDispatchEditorProbeInvoker -Scope Script -ErrorAction SilentlyContinue) {
        if ($null -ne $script:GitHubResidentDispatchEditorProbeInvoker) {
            return (& $script:GitHubResidentDispatchEditorProbeInvoker $RepoRoot)
        }
    }
    $cfg = Get-GitHubResidentDispatchEditorMcpUrl -RepoRoot $RepoRoot
    if ([bool]$cfg.Unconfigured -or -not [bool]$cfg.Ok) {
        return [pscustomobject]@{
            Ok = $false; Unconfigured = $true; Reason = [string]$cfg.Reason; StatusCode = 0; Url = [string]$cfg.Url
        }
    }
    $body = '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2024-11-05","capabilities":{},"clientInfo":{"name":"pipeline-editor-probe","version":"1.0"}}}'
    try {
        $resp = Invoke-WebRequest -Uri ([string]$cfg.Url) -Method Post -Body $body `
            -ContentType 'application/json' -TimeoutSec ([Math]::Max(1, [int][Math]::Ceiling($TimeoutMs / 1000.0))) `
            -UseBasicParsing -ErrorAction Stop
        $code = [int]$resp.StatusCode
        if ($code -eq 200) {
            return [pscustomobject]@{
                Ok = $true; Unconfigured = $false; Reason = 'HTTP_200'; StatusCode = $code; Url = [string]$cfg.Url
            }
        }
        return [pscustomobject]@{
            Ok = $false; Unconfigured = $false; Reason = ('HTTP_' + $code); StatusCode = $code; Url = [string]$cfg.Url
        }
    }
    catch {
        return [pscustomobject]@{
            Ok = $false; Unconfigured = $false; Reason = 'PROBE_FAILED'; StatusCode = 0
            Url = [string]$cfg.Url; Detail = $_.Exception.Message
        }
    }
}

function Send-GitHubResidentDispatchEditorWaitNotice {
    <#
      One Telegram notice per waiting episode (fingerprint = job_id + content hash),
      styled after DISPATCH-007 sync-ff notify records.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$RepoRoot,
        [Parameter(Mandatory = $true)][string]$JobId,
        [Parameter(Mandatory = $true)][string]$ContentSha256
    )
    $hash = $ContentSha256.Trim().ToLowerInvariant()
    $fp = Get-GitHubResidentDispatchSha256HexFromBytes -Bytes (
        [Text.Encoding]::UTF8.GetBytes(($JobId + '|' + $hash + '|EDITOR_WAIT')))
    $notifyPath = Get-GitHubResidentDispatchEditorWaitNotifyPath -RepoRoot $RepoRoot
    $prevFp = ''
    if (Test-Path -LiteralPath $notifyPath) {
        try {
            $prev = Get-Content -LiteralPath $notifyPath -Raw -Encoding UTF8 | ConvertFrom-Json
            if ($null -ne $prev.PSObject.Properties['fingerprint']) { $prevFp = [string]$prev.fingerprint }
        }
        catch { $prevFp = '' }
    }
    if ($prevFp -eq $fp) {
        return [pscustomobject]@{ Ok = $true; Reason = 'NOTIFY_SKIPPED_SAME_EPISODE'; Sent = $false; Fingerprint = $fp }
    }
    $detail = ('Waiting for Unreal Editor MCP before execution approval request (job={0}).' -f $JobId)
    $n = Send-GitHubResidentDispatchLifecycleNotice -RepoRoot $RepoRoot -Kind 'BLOCKED' -JobId $JobId `
        -Detail $detail -CaptureName ('exec-gate-editor-wait-' + $JobId + '.capture.json') `
        -LogTag 'EXEC_GATE_WAITING_EDITOR_NOTIFY'
    $utf8 = New-Object System.Text.UTF8Encoding $false
    $rec = [ordered]@{
        fingerprint = $fp
        job_id      = $JobId
        content_sha256 = $hash
        notified_at = (Get-GitHubResidentDispatchUtcNow).ToString('o')
        send_reason = [string]$n.Reason
    }
    [System.IO.File]::WriteAllText($notifyPath, (($rec | ConvertTo-Json -Depth 5) + "`n"), $utf8)
    $waitPath = Get-GitHubResidentDispatchEditorWaitPath -RepoRoot $RepoRoot
    $waitRec = [ordered]@{
        job_id         = $JobId
        content_sha256 = $hash
        waiting_at     = (Get-GitHubResidentDispatchUtcNow).ToString('o')
        fingerprint    = $fp
    }
    [System.IO.File]::WriteAllText($waitPath, (($waitRec | ConvertTo-Json -Depth 5) + "`n"), $utf8)
    return [pscustomobject]@{
        Ok = [bool]$n.Ok; Reason = [string]$n.Reason; Sent = [bool]$n.Sent; Fingerprint = $fp
    }
}

function Invoke-GitHubResidentDispatchExecutionGateNotify {
    param(
        [Parameter(Mandatory = $true)][string]$RepoRoot,
        [Parameter(Mandatory = $true)][string]$JobId,
        [Parameter(Mandatory = $true)][string]$ContentSha256,
        [string]$PaperText = ''
    )
    $typeEarly = Get-GitHubResidentDispatchFrontMatterValue -PaperText $PaperText -Key 'type'
    if ([string]$typeEarly -eq 'fixed_operation_poc') {
        if (-not (Get-Command Test-FixedOperationIntake -ErrorAction SilentlyContinue) -or -not (Get-Command Build-FixedOperationApprovalSummary -ErrorAction SilentlyContinue)) {
            return [pscustomobject]@{ Ok = $false; Reason = 'OP_CATALOG_HELPER_MISSING'; Output = ''; Notified = $false }
        }
        $fmFixed = Get-JobIntakeFrontMatterMap $PaperText
        $mapFixed = @{}
        foreach ($k in @($fmFixed.Map.Keys)) { $mapFixed[$k] = $fmFixed.Map[$k] }
        $fixedChk = Test-FixedOperationIntake -Map $mapFixed -RepoRoot $RepoRoot
        if (-not $fixedChk.Ok) {
            return [pscustomobject]@{ Ok = $false; Reason = [string]$fixedChk.Reason; Output = ''; Notified = $false }
        }
    }
    if ([string]$typeEarly -in @('external_workspace_poc', 'external_script_poc')) {
        if (-not (Get-Command Test-ExternalWorkspaceGateHold -ErrorAction SilentlyContinue)) {
            $extWsNotify = Join-Path $script:GitHubResidentDispatchScriptDir 'ExternalWorkspaceCommon.ps1'
            if (Test-Path -LiteralPath $extWsNotify) { . $extWsNotify }
        }
        if (-not (Get-Command Test-ExternalWorkspaceGateHold -ErrorAction SilentlyContinue) -or -not (Get-Command Build-ExternalWorkspaceApprovalSummary -ErrorAction SilentlyContinue) -or -not (Get-Command Build-ExternalScriptApprovalSummary -ErrorAction SilentlyContinue)) {
            return [pscustomobject]@{ Ok = $false; Reason = 'EXTERNAL_WORKSPACE_HELPER_MISSING'; Output = ''; Notified = $false }
        }
        $extHoldNotify = Test-ExternalWorkspaceGateHold -RepoRoot $RepoRoot -PaperText $PaperText
        if ([bool]$extHoldNotify.Applies -and -not [bool]$extHoldNotify.Ok) {
            return [pscustomobject]@{ Ok = $false; Reason = [string]$extHoldNotify.Reason; Output = ''; Notified = $false }
        }
    }
    if ($null -ne $script:GitHubResidentDispatchExecGateNotifyInvoker) {
        return (& $script:GitHubResidentDispatchExecGateNotifyInvoker $RepoRoot $JobId $ContentSha256 $PaperText)
    }
    $targetAgent = Get-GitHubResidentDispatchFrontMatterValue -PaperText $PaperText -Key 'target_agent'
    $type = Get-GitHubResidentDispatchFrontMatterValue -PaperText $PaperText -Key 'type'
    if ([string]::IsNullOrWhiteSpace($targetAgent) -or [string]::IsNullOrWhiteSpace($type)) {
        return [pscustomobject]@{ Ok = $false; Reason = 'JOB_FRONT_MATTER_INCOMPLETE'; Output = '' }
    }
    $allow = @((Get-GitHubResidentDispatchJobAllowPathTokensFromPaper -PaperText $PaperText).Tokens)
    $summary = ('Run {0} now? Results are parked for a local publish decision.' -f $JobId)
    if ([string]$type -eq 'fixed_operation_poc') {
        $builtFixed = Build-FixedOperationApprovalSummary -RepoRoot $RepoRoot -PaperText $PaperText -JobId $JobId
        if (-not $builtFixed.Ok) {
            return [pscustomobject]@{ Ok = $false; Reason = [string]$builtFixed.Reason; Output = ''; Notified = $false }
        }
        $summary = [string]$builtFixed.Summary
    }
    elseif ([string]$type -eq 'external_workspace_poc') {
        $builtExt = Build-ExternalWorkspaceApprovalSummary -RepoRoot $RepoRoot -PaperText $PaperText -JobId $JobId
        if (-not $builtExt.Ok) {
            return [pscustomobject]@{ Ok = $false; Reason = [string]$builtExt.Reason; Output = ''; Notified = $false }
        }
        $summary = [string]$builtExt.Summary
    }
    elseif ([string]$type -eq 'external_script_poc') {
        $builtScript = Build-ExternalScriptApprovalSummary -RepoRoot $RepoRoot -PaperText $PaperText -JobId $JobId
        if (-not $builtScript.Ok) {
            return [pscustomobject]@{ Ok = $false; Reason = [string]$builtScript.Reason; Output = ''; Notified = $false }
        }
        $summary = [string]$builtScript.Summary
    }
    elseif (Get-Command Build-ExecutionApprovalSummary -ErrorAction SilentlyContinue) {
        $pubRaw = Get-GitHubResidentDispatchFrontMatterValue -PaperText $PaperText -Key 'publication'
        $pubText = [string]$pubRaw
        if ([string]$type -eq 'agent_task_poc' -and -not [string]::IsNullOrWhiteSpace($pubText) -and $pubText -cne 'auto' -and $pubText -cne 'hold') {
            return [pscustomobject]@{ Ok = $false; Reason = 'PUBLICATION_VALUE_INVALID'; Output = ''; Notified = $false }
        }
        $agentAuto = ([string]::IsNullOrWhiteSpace($pubText) -or $pubText -ceq 'auto')
        $intakeModel = [string](Get-GitHubResidentDispatchFrontMatterValue -PaperText $PaperText -Key 'intake_model')
        if (-not [string]::IsNullOrWhiteSpace($intakeModel)) {
            $prefModel = [string](Get-GitHubResidentDispatchFrontMatterValue -PaperText $PaperText -Key 'intake_preferred_adapter')
            if (-not (Get-Command Test-CursorAdapterPaperIntakeModel -ErrorAction SilentlyContinue)) {
                $cursorModelNotify = Join-Path $script:GitHubResidentDispatchScriptDir 'agent-adapters\cursor\CursorAgentAdapterCommon.ps1'
                if (Test-Path -LiteralPath $cursorModelNotify) { . $cursorModelNotify }
            }
            $modelMap = @{ intake_model = $intakeModel }
            if (-not (Get-Command Test-CursorAdapterPaperIntakeModel -ErrorAction SilentlyContinue)) {
                return [pscustomobject]@{ Ok = $false; Reason = 'MODEL_NOT_ALLOWED'; Output = ''; Notified = $false }
            }
            $modelNotify = Test-CursorAdapterPaperIntakeModel -Map $modelMap -RunsCursorAdapter:($prefModel -ceq 'cursor_cli_v1')
            if (-not $modelNotify.Ok) {
                return [pscustomobject]@{ Ok = $false; Reason = 'MODEL_NOT_ALLOWED'; Output = ''; Notified = $false }
            }
            $intakeModel = [string]$modelNotify.Model
        }
        $summary = Build-ExecutionApprovalSummary -JobId $JobId -AllowPaths $allow -PublicationAuto:$agentAuto -IntakeModel $intakeModel
    }
    $send = Join-Path $RepoRoot 'scripts\Send-TelegramJobApprovalRequest.ps1'
    if (-not (Test-Path -LiteralPath $send)) {
        $send = Join-Path $script:GitHubResidentDispatchScriptDir 'Send-TelegramJobApprovalRequest.ps1'
    }
    if (-not (Test-Path -LiteralPath $send)) {
        return [pscustomobject]@{ Ok = $false; Reason = 'APPROVAL_SCRIPT_MISSING'; Output = '' }
    }
    $argList = @(
        '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $send,
        '-JobId', $JobId,
        '-JobSha256', $ContentSha256.Trim().ToLowerInvariant(),
        '-TargetAgent', $targetAgent,
        '-Type', $type,
        '-Summary', $summary,
        '-RepoRoot', $RepoRoot,
        '-Stage', 'execution'
    )
    if ([bool]$script:GitHubResidentDispatchExecGateNotifyDryRun) { $argList += '-DryRun' }
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    if ($summary.Contains([char]34) -or $summary.Contains([string][char]10)) {
        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = 'powershell.exe'
        $psi.Arguments = (Format-GitHubResidentDispatchProcessArguments -ArgList $argList)
        $psi.UseShellExecute = $false
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError = $true
        $psi.CreateNoWindow = $true
        $proc = New-Object System.Diagnostics.Process
        $proc.StartInfo = $psi
        [void]$proc.Start()
        $outText = $proc.StandardOutput.ReadToEnd()
        $errText = $proc.StandardError.ReadToEnd()
        [void]$proc.WaitForExit()
        $code = $proc.ExitCode
        $text = ($outText + "`n" + $errText)
    }
    else {
        $out = & powershell.exe @argList 2>&1
        $code = $LASTEXITCODE
        $text = (($out | ForEach-Object { "$_" }) -join "`n")
    }
    $ErrorActionPreference = $prev
    if ($code -eq 0 -and $text -match 'APPROVAL_NOTIFY=(OK|DRY_RUN|SKIPPED)') {
        return [pscustomobject]@{ Ok = $true; Reason = ('APPROVAL_NOTIFY_' + $Matches[1]); Output = $text }
    }
    return [pscustomobject]@{ Ok = $false; Reason = 'EXECUTION_GATE_NOTIFY_FAILED'; Output = $text; ExitCode = $code }
}

function Invoke-GitHubResidentDispatchExecutionGateReceive {
    <# One scoped Receive pass (-SingleJobId/-ExpectedLiveContentHash) while no child Host runs. #>
    param(
        [Parameter(Mandatory = $true)][string]$RepoRoot,
        [Parameter(Mandatory = $true)][string]$JobId,
        [Parameter(Mandatory = $true)][string]$ContentSha256
    )
    if ($null -ne $script:GitHubResidentDispatchExecGateReceiveInvoker) {
        return (& $script:GitHubResidentDispatchExecGateReceiveInvoker $RepoRoot $JobId $ContentSha256)
    }
    if ([bool]$script:GitHubResidentDispatchExecGateReceiveDisabled) {
        return [pscustomobject]@{ Ok = $true; Reason = 'RECEIVE_DISABLED'; Output = '' }
    }
    $recv = Join-Path $RepoRoot 'scripts\Receive-TelegramApprovals.ps1'
    if (-not (Test-Path -LiteralPath $recv)) {
        $recv = Join-Path $script:GitHubResidentDispatchScriptDir 'Receive-TelegramApprovals.ps1'
    }
    if (-not (Test-Path -LiteralPath $recv)) {
        return [pscustomobject]@{ Ok = $false; Reason = 'RECEIVE_SCRIPT_MISSING'; Output = '' }
    }
    $argList = @(
        '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $recv,
        '-Mode', 'OneShot',
        '-RepoRoot', $RepoRoot,
        '-LongPollSeconds', '0',
        '-SingleJobId', $JobId,
        '-ExpectedLiveContentHash', $ContentSha256.Trim().ToLowerInvariant()
    )
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    $out = & powershell.exe @argList 2>&1
    $code = $LASTEXITCODE
    $ErrorActionPreference = $prev
    $text = (($out | ForEach-Object { "$_" }) -join "`n")
    return [pscustomobject]@{ Ok = ($code -eq 0); Reason = $(if ($code -eq 0) { 'RECEIVED' } else { 'RECEIVE_FAILED' }); Output = $text }
}

function Set-GitHubResidentDispatchExecutionGateAwaiting {
    param(
        [Parameter(Mandatory = $true)][string]$RepoRoot,
        [Parameter(Mandatory = $true)][string]$JobId,
        [Parameter(Mandatory = $true)][string]$ContentSha256,
        [Parameter(Mandatory = $true)][string]$GateReason,
        [bool]$Notified = $false
    )
    $hash = $ContentSha256.Trim().ToLowerInvariant()
    $now = (Get-GitHubResidentDispatchUtcNow).ToString('o')
    if ((Get-Command Read-JobIntakeJobRecord -ErrorAction SilentlyContinue) -and
        (Get-Command Save-JobIntakeJobRecord -ErrorAction SilentlyContinue)) {
        $rec = Read-JobIntakeJobRecord -RepoRoot $RepoRoot -JobId $JobId
        $life = ''
        $recSha = ''
        $recWhy = ''
        if ($null -ne $rec) {
            $life = [string](Get-GitHubResidentDispatchProp $rec 'lifecycle' '')
            $recSha = ([string](Get-GitHubResidentDispatchProp $rec 'content_sha256' '')).ToLowerInvariant()
            $recWhy = [string](Get-GitHubResidentDispatchProp $rec 'execution_gate_reason' '')
        }
        # Placeholder only: never overwrite a real intake lifecycle.
        if ($null -eq $rec -or ($life -eq 'AWAITING_EXECUTION_APPROVAL' -and ($recSha -ne $hash -or $recWhy -ne $GateReason))) {
            Save-JobIntakeJobRecord -RepoRoot $RepoRoot -JobId $JobId -Rec ([ordered]@{
                    schema_version        = 1
                    job_id                = $JobId
                    content_sha256        = $hash
                    lifecycle             = 'AWAITING_EXECUTION_APPROVAL'
                    intake_status         = 'AWAITING_EXECUTION_APPROVAL'
                    execution_gate_reason = $GateReason
                    execution_gate_at     = $now
                })
        }
    }
    $queue = Read-GitHubResidentDispatchQueue -RepoRoot $RepoRoot
    $item = Find-GitHubResidentDispatchQueueItem -Queue $queue -JobId $JobId -ContentSha256 $hash
    $prevGate = ''
    if ($null -ne $item) { $prevGate = [string](Get-GitHubResidentDispatchProp $item 'exec_gate_status' '') }
    if ($null -ne $item -and ($prevGate -ne $GateReason -or $Notified)) {
        $set = @{ exec_gate_status = $GateReason; exec_gate_updated_at = $now }
        if ($Notified) { $set['exec_gate_notified_at'] = $now }
        $queue = Update-GitHubResidentDispatchQueueItemFields -Queue $queue -JobId $JobId -ContentSha256 $hash -Set $set
        Save-GitHubResidentDispatchQueue -RepoRoot $RepoRoot -Queue $queue
    }
    if ($prevGate -ne $GateReason) {
        Write-GitHubResidentDispatchLog -RepoRoot $RepoRoot -Message (
            'EXECUTION_GATE_AWAITING job={0} hash={1} reason={2}' -f $JobId, $hash, $GateReason)
    }
    $state = Read-GitHubResidentDispatchState -RepoRoot $RepoRoot
    if ([string](Get-GitHubResidentDispatchProp $state 'reason' '') -ne 'AWAITING_EXECUTION_APPROVAL') {
        $h = ConvertTo-GitHubResidentDispatchHashtable $state
        if ([string]$h['status'] -ne 'BLOCKED') { $h['status'] = 'ACTIVE' }
        $h['reason'] = 'AWAITING_EXECUTION_APPROVAL'
        Save-GitHubResidentDispatchState -RepoRoot $RepoRoot -State $h
    }
}

function Complete-GitHubResidentDispatchExecutionGateReject {
    param(
        [Parameter(Mandatory = $true)][string]$RepoRoot,
        [Parameter(Mandatory = $true)][string]$JobId,
        [Parameter(Mandatory = $true)][string]$ContentSha256
    )
    $hash = $ContentSha256.Trim().ToLowerInvariant()
    if ((Get-Command Read-JobIntakeJobRecord -ErrorAction SilentlyContinue) -and
        (Get-Command Save-JobIntakeJobRecord -ErrorAction SilentlyContinue)) {
        $rec = Read-JobIntakeJobRecord -RepoRoot $RepoRoot -JobId $JobId
        $h = [ordered]@{}
        if ($null -ne $rec) {
            foreach ($p in $rec.PSObject.Properties) { $h[$p.Name] = $p.Value }
        }
        else {
            $h['schema_version'] = 1
            $h['job_id'] = $JobId
            $h['content_sha256'] = $hash
        }
        $h['lifecycle'] = 'REJECTED'
        $h['intake_status'] = 'EXECUTION_GATE_REJECTED'
        $h['reason'] = 'EXECUTION_GATE_REJECTED'
        Save-JobIntakeJobRecord -RepoRoot $RepoRoot -JobId $JobId -Rec $h
    }
    $queue = Read-GitHubResidentDispatchQueue -RepoRoot $RepoRoot
    $queue = Update-GitHubResidentDispatchQueueItemFields -Queue $queue -JobId $JobId -ContentSha256 $hash -Set @{
        status             = 'terminal'
        terminal_lifecycle = 'REJECTED'
        block_reason       = 'EXECUTION_GATE_REJECTED'
        exec_gate_status   = 'EXECUTION_GATE_REJECTED'
    }
    Save-GitHubResidentDispatchQueue -RepoRoot $RepoRoot -Queue $queue
    $state = Read-GitHubResidentDispatchState -RepoRoot $RepoRoot
    $hs = ConvertTo-GitHubResidentDispatchHashtable $state
    if ([string]$hs['status'] -ne 'BLOCKED') { $hs['status'] = 'ACTIVE' }
    $hs['reason'] = 'EXECUTION_GATE_REJECTED'
    Save-GitHubResidentDispatchState -RepoRoot $RepoRoot -State $hs
    Write-GitHubResidentDispatchLog -RepoRoot $RepoRoot -Message ('EXECUTION_GATE_REJECTED job={0} hash={1}' -f $JobId, $hash)
    # DISPATCH-029 Change 4/5: ack + close (best-effort; never changes gate outcome).
    try {
        [void](Send-GitHubResidentDispatchLifecycleNotice -RepoRoot $RepoRoot -Kind 'BLOCKED' `
                -JobId $JobId `
                -Detail 'Execution rejected; nothing ran. Results were not produced.' `
                -CaptureName ('exec-gate-reject-ack-{0}.capture.json' -f $JobId) `
                -LogTag 'EXEC_GATE_REJECT_ACK')
    } catch { }
    try {
        [void](Close-GitHubResidentDispatchExecutionGateMessages -RepoRoot $RepoRoot -JobId $JobId -StatusKind 'rejected')
    } catch { }
    return [pscustomobject]@{
        Ok = $true; Launch = $false; Reason = 'EXECUTION_GATE_REJECTED'; Decision = 'REJECTED'; Rejected = $true
    }
}

function Get-GitHubResidentDispatchExecGateAckRecordPath {
    param(
        [Parameter(Mandatory = $true)][string]$RepoRoot,
        [Parameter(Mandatory = $true)][string]$JobId
    )
    return (Join-Path (Get-GitHubResidentDispatchDir -RepoRoot $RepoRoot) ('exec-gate-ack-{0}.json' -f $JobId))
}

function Write-GitHubResidentDispatchExecGateAckRecord {
    <#
      DISPATCH-035 Change 1: single-writer ack evidence beside the queue flag.
      Only Confirm-GitHubResidentDispatchExecutionGateApproveAck calls this.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$RepoRoot,
        [Parameter(Mandatory = $true)][string]$JobId,
        [Parameter(Mandatory = $true)][string]$ContentSha256,
        [Parameter(Mandatory = $true)][string]$AckedAt
    )
    $hash = $ContentSha256.Trim().ToLowerInvariant()
    $path = Get-GitHubResidentDispatchExecGateAckRecordPath -RepoRoot $RepoRoot -JobId $JobId
    $obj = [ordered]@{
        job_id         = [string]$JobId
        content_sha256 = $hash
        exec_gate_ack  = 'APPROVED_ACKED'
        acked_at       = [string]$AckedAt
    }
    $utf8 = New-Object System.Text.UTF8Encoding $false
    $tmp = $path + '.tmp'
    [System.IO.File]::WriteAllText($tmp, (($obj | ConvertTo-Json -Depth 4) + "`n"), $utf8)
    Move-Item -LiteralPath $tmp -Destination $path -Force
}

function Confirm-GitHubResidentDispatchExecutionGateApproveAck {
    <#
      DISPATCH-029 Change 4/5: approve consumption ack + message close, once per job+hash.
      Resident Start-* emits no Telegram STARTED; this is the acknowledgment.
      DISPATCH-035 Change 1: also writes exec-gate-ack-<job_id>.json (dedupe evidence).
    #>
    param(
        [Parameter(Mandatory = $true)][string]$RepoRoot,
        [Parameter(Mandatory = $true)][string]$JobId,
        [Parameter(Mandatory = $true)][string]$ContentSha256
    )
    $hash = $ContentSha256.Trim().ToLowerInvariant()
    $queue = Read-GitHubResidentDispatchQueue -RepoRoot $RepoRoot
    $item = Find-GitHubResidentDispatchQueueItem -Queue $queue -JobId $JobId -ContentSha256 $hash
    $prev = ''
    if ($null -ne $item) { $prev = [string](Get-GitHubResidentDispatchProp $item 'exec_gate_ack' '') }
    if ($prev -eq 'APPROVED_ACKED') {
        # Converge evidence for pre-035 acks / wiped record files.
        $ackedAt = ''
        if ($null -ne $item) {
            $ackedAt = [string](Get-GitHubResidentDispatchProp $item 'exec_gate_acked_at' '')
        }
        if ([string]::IsNullOrWhiteSpace($ackedAt)) {
            $ackedAt = (Get-GitHubResidentDispatchUtcNow).ToString('o')
        }
        $recPath = Get-GitHubResidentDispatchExecGateAckRecordPath -RepoRoot $RepoRoot -JobId $JobId
        $needRec = $true
        if (Test-Path -LiteralPath $recPath) {
            try {
                $raw = Get-Content -LiteralPath $recPath -Raw -Encoding UTF8
                $rec = $raw | ConvertFrom-Json
                if ([string]$rec.job_id -ceq $JobId `
                        -and ([string]$rec.content_sha256).ToLowerInvariant() -eq $hash `
                        -and [string]$rec.exec_gate_ack -eq 'APPROVED_ACKED') {
                    $needRec = $false
                }
            }
            catch { $needRec = $true }
        }
        if ($needRec) {
            Write-GitHubResidentDispatchExecGateAckRecord -RepoRoot $RepoRoot -JobId $JobId `
                -ContentSha256 $hash -AckedAt $ackedAt
        }
        return [pscustomobject]@{ Ok = $true; Reason = 'ALREADY_ACKED'; Sent = $false }
    }
    try {
        [void](Send-GitHubResidentDispatchLifecycleNotice -RepoRoot $RepoRoot -Kind 'STARTED' `
                -JobId $JobId `
                -Detail 'Execution approved; starting work now.' `
                -CaptureName ('exec-gate-approve-ack-{0}.capture.json' -f $JobId) `
                -LogTag 'EXEC_GATE_APPROVE_ACK')
    } catch { }
    try {
        [void](Close-GitHubResidentDispatchExecutionGateMessages -RepoRoot $RepoRoot -JobId $JobId -StatusKind 'approved')
    } catch { }
    $ackedAt = (Get-GitHubResidentDispatchUtcNow).ToString('o')
    $queue2 = Read-GitHubResidentDispatchQueue -RepoRoot $RepoRoot
    $queue2 = Update-GitHubResidentDispatchQueueItemFields -Queue $queue2 -JobId $JobId -ContentSha256 $hash -Set @{
        exec_gate_ack                      = 'APPROVED_ACKED'
        exec_gate_status                   = 'EXECUTION_APPROVED'
        exec_gate_acked_at                 = $ackedAt
        execution_attempt_started_at       = $ackedAt
        still_running_heartbeat_attempt_at = ''
    }
    Save-GitHubResidentDispatchQueue -RepoRoot $RepoRoot -Queue $queue2
    Write-GitHubResidentDispatchExecGateAckRecord -RepoRoot $RepoRoot -JobId $JobId `
        -ContentSha256 $hash -AckedAt $ackedAt
    return [pscustomobject]@{ Ok = $true; Reason = 'ACKED'; Sent = $true }
}

function Invoke-GitHubResidentDispatchExecutionGate {
    <#
      DISPATCH-027 execution gate (resident auto-executed Jobs only). Launch only on a consumed
      Telegram approve bound to this exact content hash. Otherwise notify once (light
      selection-time request), Receive once, and leave the queue item queued.
      -DecisionOnly (Repair resume): evaluate the recorded decision; never notify/receive.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$RepoRoot,
        [Parameter(Mandatory = $true)][string]$JobId,
        [Parameter(Mandatory = $true)][string]$ContentSha256,
        [string]$PaperText = '',
        [switch]$DecisionOnly
    )
    $hash = $ContentSha256.Trim().ToLowerInvariant()
    $d = Get-GitHubResidentDispatchExecutionGateDecision -RepoRoot $RepoRoot -JobId $JobId -ContentSha256 $hash
    if ([string]$d.Kind -eq 'APPROVED') {
        return [pscustomobject]@{ Ok = $true; Launch = $true; Reason = 'EXECUTION_APPROVED'; Decision = 'APPROVED'; Rejected = $false }
    }
    if ([string]$d.Kind -eq 'REJECTED') {
        return (Complete-GitHubResidentDispatchExecutionGateReject -RepoRoot $RepoRoot -JobId $JobId -ContentSha256 $hash)
    }
    if (-not (Get-Command Test-ExternalWorkspaceGateHold -ErrorAction SilentlyContinue)) {
        $extWsGate = Join-Path $script:GitHubResidentDispatchScriptDir 'ExternalWorkspaceCommon.ps1'
        if (Test-Path -LiteralPath $extWsGate) { . $extWsGate }
    }
    if (Get-Command Test-ExternalWorkspaceGateHold -ErrorAction SilentlyContinue) {
        $extHold = Test-ExternalWorkspaceGateHold -RepoRoot $RepoRoot -PaperText $PaperText
        if ([bool]$extHold.Applies -and -not [bool]$extHold.Ok) {
            return [pscustomobject]@{
                Ok = $true; Launch = $false; Reason = [string]$extHold.Reason
                Decision = 'NONE'; Rejected = $false; Notified = $false
            }
        }
    }
    if ([bool]$script:GitHubResidentDispatchExecGateAutoApprove) {
        if ([string]$d.Kind -eq 'HASH_MISMATCH') {
            return [pscustomobject]@{
                Ok = $true; Launch = $false; Reason = 'EXECUTION_GATE_HASH_MISMATCH'
                Decision = 'HASH_MISMATCH'; Rejected = $false
            }
        }
        return [pscustomobject]@{
            Ok = $true; Launch = $true; Reason = 'EXECUTION_APPROVED_AUTO'
            Decision = 'AUTO'; Rejected = $false
        }
    }
    if ($DecisionOnly) {
        return [pscustomobject]@{
            Ok = $true; Launch = $false; Reason = 'EXECUTION_GATE_NOT_APPROVED'; Decision = [string]$d.Kind; Rejected = $false
        }
    }
    $gateReason = 'AWAITING_EXECUTION_APPROVAL'
    $notified = $false
    switch ([string]$d.Kind) {
        'HASH_MISMATCH' { $gateReason = 'EXECUTION_GATE_HASH_MISMATCH' }
        'PENDING_OTHER_HASH' { $gateReason = 'EXECUTION_GATE_STALE_PENDING' }
        'INVALID' { $gateReason = ('EXECUTION_GATE_APPROVAL_' + [string]$d.Status) }
        'HELPER_MISSING' { $gateReason = 'EXECUTION_GATE_HELPER_MISSING' }
    }
    if ([string]$d.Kind -eq 'NONE' -or ([string]$d.Kind -eq 'PENDING' -and -not [bool]$d.Notified)) {
        # DISPATCH-034 Change 3: editor-family jobs wait for MCP probe before approval request.
        $holdForEditor = $false
        if (Test-GitHubResidentDispatchIsEditorFamilyJob -JobId $JobId) {
            $probe = Test-GitHubResidentDispatchEditorMcpProbe -RepoRoot $RepoRoot
            if ([bool]$probe.Unconfigured) {
                Write-GitHubResidentDispatchLog -RepoRoot $RepoRoot -Message (
                    'EXEC_GATE_EDITOR_PROBE_UNCONFIGURED job={0} hash={1} reason={2}' -f `
                        $JobId, $hash, [string]$probe.Reason)
            }
            elseif (-not [bool]$probe.Ok) {
                $holdForEditor = $true
                Write-GitHubResidentDispatchLog -RepoRoot $RepoRoot -Message (
                    'EXEC_GATE_WAITING_EDITOR job={0} hash={1} reason={2}' -f `
                        $JobId, $hash, [string]$probe.Reason)
                [void](Send-GitHubResidentDispatchEditorWaitNotice -RepoRoot $RepoRoot -JobId $JobId `
                        -ContentSha256 $hash)
            }
            else {
                Clear-GitHubResidentDispatchEditorWaitState -RepoRoot $RepoRoot
            }
        }
        if ($holdForEditor) {
            Set-GitHubResidentDispatchExecutionGateAwaiting -RepoRoot $RepoRoot -JobId $JobId -ContentSha256 $hash `
                -GateReason 'AWAITING_EXECUTION_APPROVAL' -Notified $false
            return [pscustomobject]@{
                Ok = $true; Launch = $false; Reason = 'EXEC_GATE_WAITING_EDITOR'
                Decision = 'NONE'; Rejected = $false; Notified = $false; WaitingEditor = $true
            }
        }
        $n = Invoke-GitHubResidentDispatchExecutionGateNotify -RepoRoot $RepoRoot -JobId $JobId `
            -ContentSha256 $hash -PaperText $PaperText
        if (-not [bool]$n.Ok) {
            $gateReason = 'EXECUTION_GATE_NOTIFY_FAILED'
            Write-GitHubResidentDispatchLog -RepoRoot $RepoRoot -Message (
                'EXECUTION_GATE_NOTIFY_FAILED job={0} hash={1} reason={2}' -f $JobId, $hash, [string]$n.Reason)
        }
        else {
            $notified = $true
            Clear-GitHubResidentDispatchEditorWaitState -RepoRoot $RepoRoot
            Write-GitHubResidentDispatchLog -RepoRoot $RepoRoot -Message (
                'EXECUTION_GATE_NOTIFIED job={0} hash={1} reason={2}' -f $JobId, $hash, [string]$n.Reason)
        }
    }
    if ($gateReason -eq 'AWAITING_EXECUTION_APPROVAL') {
        $recv = Invoke-GitHubResidentDispatchExecutionGateReceive -RepoRoot $RepoRoot -JobId $JobId -ContentSha256 $hash
        $recvReason = [string]$recv.Reason
        $recvOut = ''
        if ($null -ne $recv.PSObject.Properties['Output']) { $recvOut = [string]$recv.Output }
        $recvReasonMatch = [regex]::Match($recvOut, '(?m)^REASON=(.+)$')
        if ($recvReasonMatch.Success -and -not [string]::IsNullOrWhiteSpace($recvReasonMatch.Groups[1].Value)) {
            $recvReason = $recvReasonMatch.Groups[1].Value.Trim()
        }
        $recvOkText = $(if ([bool]$recv.Ok) { 'True' } else { 'False' })
        $recvKey = $JobId + '|' + $hash
        $recvSig = $recvOkText + '|' + $recvReason
        $prevSig = ''
        if ($script:GitHubResidentDispatchExecGateReceiveLog.ContainsKey($recvKey)) {
            $prevSig = [string]$script:GitHubResidentDispatchExecGateReceiveLog[$recvKey]
        }
        if ($prevSig -cne $recvSig) {
            $script:GitHubResidentDispatchExecGateReceiveLog[$recvKey] = $recvSig
            Write-GitHubResidentDispatchLog -RepoRoot $RepoRoot -Message (
                'EXECUTION_GATE_RECEIVE job={0} ok={1} reason={2}' -f $JobId, $recvOkText, $recvReason)
        }
        $d2 = Get-GitHubResidentDispatchExecutionGateDecision -RepoRoot $RepoRoot -JobId $JobId -ContentSha256 $hash
        if ([string]$d2.Kind -eq 'APPROVED') {
            return [pscustomobject]@{
                Ok = $true; Launch = $true; Reason = 'EXECUTION_APPROVED'; Decision = 'APPROVED'
                Rejected = $false; Notified = $notified
            }
        }
        if ([string]$d2.Kind -eq 'REJECTED') {
            return (Complete-GitHubResidentDispatchExecutionGateReject -RepoRoot $RepoRoot -JobId $JobId -ContentSha256 $hash)
        }
        if ([string]$d2.Kind -eq 'HASH_MISMATCH') { $gateReason = 'EXECUTION_GATE_HASH_MISMATCH' }
    }
    Set-GitHubResidentDispatchExecutionGateAwaiting -RepoRoot $RepoRoot -JobId $JobId -ContentSha256 $hash `
        -GateReason $gateReason -Notified $notified
    return [pscustomobject]@{
        Ok = $true; Launch = $false; Reason = 'AWAITING_EXECUTION_APPROVAL'; GateReason = $gateReason
        Decision = [string]$d.Kind; Rejected = $false; Notified = $notified
    }
}

function Get-GitHubResidentDispatchParkedReadyAllowTokens {
    <#
      DISPATCH-011 x 027: a parked Job's own deliverables (READY report + READY allow_paths)
      must not block its own publication relaunch. Tokens stay subject to the usual
      interpretability checks; other Jobs never receive them.
    #>
    param([Parameter(Mandatory = $true)][string]$RepoRoot, [Parameter(Mandatory = $true)][string]$JobId)
    $tokens = New-Object System.Collections.Generic.List[string]
    if (-not (Get-Command Read-JobIntakeJobRecord -ErrorAction SilentlyContinue)) { return @() }
    $rec = Read-JobIntakeJobRecord -RepoRoot $RepoRoot -JobId $JobId
    if ($null -eq $rec) { return @() }
    $rel = [string](Get-GitHubResidentDispatchProp $rec 'post_approval_report_rel' '')
    $chk = Test-GitHubResidentDispatchAllowTokenInterpretable -Token $rel
    if (-not $chk.Ok) { return @() }
    [void]$tokens.Add([string]$chk.Token)
    $full = Join-Path $RepoRoot (([string]$chk.Token) -replace '/', '\')
    if (Test-Path -LiteralPath $full -PathType Leaf) {
        $raw = [System.IO.File]::ReadAllText($full)
        if ($raw -match '(?ms)^allow_paths:\s*\r?\n((?:[ \t]+-[ \t]+.+\r?\n?)+)') {
            foreach ($line in ([string]$Matches[1] -split '\r?\n')) {
                if ($line -match '^\s*-\s+(.+?)\s*$') {
                    $c2 = Test-GitHubResidentDispatchAllowTokenInterpretable -Token ([string]$Matches[1])
                    if ($c2.Ok) { [void]$tokens.Add([string]$c2.Token) }
                }
            }
        }
    }
    return @($tokens.ToArray())
}

function Save-GitHubResidentDispatchSelectedQueueStatus {
    <#
      DISPATCH-073: re-read the queue and set status=selected only.
      The ack path may have written fields after an earlier snapshot.
      Those stored values stay; this save does not change them.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$RepoRoot,
        [Parameter(Mandatory = $true)][string]$JobId,
        [Parameter(Mandatory = $true)][string]$ContentSha256
    )
    $fresh = Read-GitHubResidentDispatchQueue -RepoRoot $RepoRoot
    $fresh = Update-GitHubResidentDispatchQueueItemFields -Queue $fresh -JobId $JobId -ContentSha256 $ContentSha256 -Set @{
        status = 'selected'
    }
    Save-GitHubResidentDispatchQueue -RepoRoot $RepoRoot -Queue $fresh
    return $fresh
}

function Select-GitHubResidentDispatchNextJob {
    param([Parameter(Mandatory = $true)][string]$RepoRoot)
    $state = Read-GitHubResidentDispatchState -RepoRoot $RepoRoot
    if (-not [bool](Get-GitHubResidentDispatchProp $state 'activated' $false)) {
        return [pscustomobject]@{ Ok = $false; Reason = 'NOT_ACTIVATED' }
    }
    if ([bool](Get-GitHubResidentDispatchProp $state 'shutdown' $false)) {
        return [pscustomobject]@{ Ok = $true; Reason = 'SHUTDOWN'; Selected = $false }
    }
    $statusNow = [string](Get-GitHubResidentDispatchProp $state 'status' '')
    $reasonNow = [string](Get-GitHubResidentDispatchProp $state 'reason' '')
    if ($statusNow -eq 'BLOCKED' -and $reasonNow -match 'OWNERSHIP|START_INTENT_UNCONFIRMED') {
        return [pscustomobject]@{ Ok = $false; Reason = $reasonNow; Selected = $false }
    }
    if (-not [string]::IsNullOrWhiteSpace([string](Get-GitHubResidentDispatchProp $state 'selected_job_id' ''))) {
        return [pscustomobject]@{
            Ok = $true; Reason = 'ALREADY_SELECTED'; Selected = $true
            JobId = [string]$state.selected_job_id
            ContentSha256 = [string]$state.selected_content_sha256
        }
    }
    # Finding 3: sweep prior terminal Jobs' leftover paper before selecting the next Job.
    [void](Invoke-GitHubResidentDispatchMaterializedInboxSweep -RepoRoot $RepoRoot -Reason 'selection_sweep')
    $trust = Test-GitHubResidentDispatchWorkspaceTrust -RepoRoot $RepoRoot
    if (-not $trust.Ok) {
        $h = ConvertTo-GitHubResidentDispatchHashtable $state
        $h['status'] = 'BLOCKED'
        $h['reason'] = $trust.Reason
        Save-GitHubResidentDispatchState -RepoRoot $RepoRoot -State $h
        return [pscustomobject]@{ Ok = $false; Reason = $trust.Reason; Selected = $false }
    }
    $comp = Test-GitHubResidentDispatchCompetingHost -RepoRoot $RepoRoot
    if ([bool]$comp.Blocked) {
        $h = ConvertTo-GitHubResidentDispatchHashtable $state
        $h['status'] = 'BLOCKED'
        $h['reason'] = [string]$comp.Reason
        Save-GitHubResidentDispatchState -RepoRoot $RepoRoot -State $h
        return [pscustomobject]@{ Ok = $false; Reason = [string]$comp.Reason; Selected = $false }
    }
    if (Get-Command Read-AgentTaskBridgeActive -ErrorAction SilentlyContinue) {
        try {
            $active = Read-AgentTaskBridgeActive -RepoRoot $RepoRoot
            if ($null -ne $active) {
                $st = ''
                if ($null -ne $active.PSObject.Properties['status']) { $st = [string]$active.status }
                $hasPid = ($null -ne $active.PSObject.Properties['pid'] -and [string]$active.pid -match '^[1-9][0-9]*$')
                if (($st -and $st -ne 'IDLE') -or $hasPid) {
                    $h = ConvertTo-GitHubResidentDispatchHashtable $state
                    $h['status'] = 'BLOCKED'
                    $h['reason'] = 'FOREIGN_OR_UNKNOWN_ACTIVE_WORKER'
                    Save-GitHubResidentDispatchState -RepoRoot $RepoRoot -State $h
                    return [pscustomobject]@{ Ok = $false; Reason = 'FOREIGN_OR_UNKNOWN_ACTIVE_WORKER'; Selected = $false }
                }
            }
        }
        catch {
            $h = ConvertTo-GitHubResidentDispatchHashtable $state
            $h['status'] = 'BLOCKED'
            $h['reason'] = 'ACTIVE_WORKER_READ_FAILED'
            Save-GitHubResidentDispatchState -RepoRoot $RepoRoot -State $h
            return [pscustomobject]@{ Ok = $false; Reason = 'ACTIVE_WORKER_READ_FAILED'; Selected = $false }
        }
    }

    $queue = Read-GitHubResidentDispatchQueue -RepoRoot $RepoRoot
    $next = $null
    $publishRelaunch = $false
    # DISPATCH-027: a parked Job with a local publication decision relaunches first.
    foreach ($it in @($queue.items)) {
        if ([string]$it.status -eq 'parked' -and
            (Test-GitHubResidentDispatchPublicationDecided -RepoRoot $RepoRoot -JobId ([string]$it.job_id))) {
            $next = $it
            $publishRelaunch = $true
            break
        }
    }
    if ($null -eq $next) {
        foreach ($it in @($queue.items)) {
            if ([string]$it.status -eq 'queued') { $next = $it; break }
        }
    }
    if ($null -eq $next) {
        return [pscustomobject]@{ Ok = $true; Reason = 'QUEUE_EMPTY'; Selected = $false }
    }

    $jobId = [string]$next.job_id
    $hash = [string]$next.content_sha256
    $tip = Get-GitHubResidentDispatchOriginTipSha -RepoRoot $RepoRoot
    if (-not $tip.Ok) {
        return [pscustomobject]@{ Ok = $false; Reason = $tip.Reason; Selected = $false }
    }
    $blob = Get-GitHubResidentDispatchJobContentShaAtRef -RepoRoot $RepoRoot -Ref $tip.Sha -JobId $jobId
    if (-not $blob.Ok) {
        $queue = Update-GitHubResidentDispatchQueueItemFields -Queue $queue -JobId $jobId -ContentSha256 $hash -Set @{
            status             = 'terminal'
            terminal_lifecycle = 'BLOCKED'
        }
        Save-GitHubResidentDispatchQueue -RepoRoot $RepoRoot -Queue $queue
        return [pscustomobject]@{ Ok = $false; Reason = 'SELECTED_JOB_ABSENT_AT_TIP'; Selected = $false }
    }
    if ($blob.Sha256 -ne $hash.ToLowerInvariant()) {
        $h = ConvertTo-GitHubResidentDispatchHashtable $state
        $h['status'] = 'BLOCKED'
        $h['reason'] = 'HASH_DRIFT'
        Save-GitHubResidentDispatchState -RepoRoot $RepoRoot -State $h
        return [pscustomobject]@{ Ok = $false; Reason = 'HASH_DRIFT'; Selected = $false; LiveSha = $blob.Sha256; Expected = $hash }
    }

    # DISPATCH-011: selection-time foreign-dirt gate (new selections only; queue stays queued).
    $extraAllow = @()
    if ($publishRelaunch) {
        $extraAllow = @(Get-GitHubResidentDispatchParkedReadyAllowTokens -RepoRoot $RepoRoot -JobId $jobId)
    }
    $gate = Invoke-GitHubResidentDispatchSelectionCleanlinessGate -RepoRoot $RepoRoot `
        -JobId $jobId -ContentSha256 $hash -PaperText ([string]$blob.Content) -ExtraAllowTokens $extraAllow
    if (-not [bool]$gate.Ok) {
        return [pscustomobject]@{
            Ok            = $true
            Reason        = [string]$gate.Reason
            Selected      = $false
            JobId         = $jobId
            ContentSha256 = $hash
            ForeignPaths  = @($gate.ForeignPaths)
            BlockPath     = [string]$gate.BlockPath
        }
    }

    # When the worktree lacks the Job file (e.g. review checkout while Jobs land on main),
    # materialize exact tip blob bytes for this selected queued item only — never overwrite.
    $inboxRel = 'jobs/inbox/' + $jobId + '.md'
    $inboxFull = Join-Path $RepoRoot ($inboxRel -replace '/', '\')
    if (-not (Test-Path -LiteralPath $inboxFull)) {
        $mat = Write-GitHubResidentDispatchMaterializedJobInboxFile -RepoRoot $RepoRoot -JobId $jobId `
            -TipSha $tip.Sha -ExpectedSha256 $hash -Bytes ([byte[]]$blob.Bytes)
        if (-not [bool]$mat.Ok) {
            $h = ConvertTo-GitHubResidentDispatchHashtable $state
            $h['status'] = 'BLOCKED'
            $h['reason'] = [string]$mat.Reason
            Save-GitHubResidentDispatchState -RepoRoot $RepoRoot -State $h
            # Queue item stays queued; no child start.
            return [pscustomobject]@{
                Ok = $false; Reason = [string]$mat.Reason; Selected = $false
                JobId = $jobId; Detail = $(if ($mat.PSObject.Properties['Detail']) { [string]$mat.Detail } else { '' })
            }
        }
        if ([bool]$mat.Written) {
            $hMat = ConvertTo-GitHubResidentDispatchHashtable (Read-GitHubResidentDispatchState -RepoRoot $RepoRoot)
            $hMat['last_materialized_job_id'] = $jobId
            $hMat['last_materialized_content_sha256'] = $hash.ToLowerInvariant()
            $hMat['last_materialized_tip_sha'] = $tip.Sha
            $hMat['last_materialized_at'] = (Get-GitHubResidentDispatchUtcNow).ToString('o')
            Save-GitHubResidentDispatchState -RepoRoot $RepoRoot -State $hMat
            $qMat = Update-GitHubResidentDispatchQueueItemFields -Queue (Read-GitHubResidentDispatchQueue -RepoRoot $RepoRoot) `
                -JobId $jobId -ContentSha256 $hash -Set @{
                dispatcher_materialized         = $true
                dispatcher_materialized_sha256  = $hash.ToLowerInvariant()
                dispatcher_materialized_at      = [string]$hMat['last_materialized_at']
            }
            Save-GitHubResidentDispatchQueue -RepoRoot $RepoRoot -Queue $qMat
            $state = Read-GitHubResidentDispatchState -RepoRoot $RepoRoot
        }
    }

    # SingleJob binds Get-LiveJobInboxSha256 (on-disk). Require disk bytes == canonical tip blob.
    $parity = Test-GitHubResidentDispatchLiveShaParity -RepoRoot $RepoRoot -JobId $jobId -TipSha $tip.Sha
    if (-not $parity.Ok) {
        $h = ConvertTo-GitHubResidentDispatchHashtable $state
        $h['status'] = 'BLOCKED'
        $h['reason'] = $parity.Reason
        Save-GitHubResidentDispatchState -RepoRoot $RepoRoot -State $h
        return [pscustomobject]@{
            Ok = $false; Reason = $parity.Reason; Selected = $false
            BlobSha = $parity.BlobSha; LiveSha = $parity.LiveSha
        }
    }

    # DISPATCH-027: Telegram EXECUTION approval for this exact hash before any child starts.
    $exec = Invoke-GitHubResidentDispatchExecutionGate -RepoRoot $RepoRoot -JobId $jobId `
        -ContentSha256 $hash -PaperText ([string]$blob.Content)
    if (-not [bool]$exec.Launch) {
        $gateDetail = ''
        if ($null -ne $exec.PSObject.Properties['GateReason']) { $gateDetail = [string]$exec.GateReason }
        return [pscustomobject]@{
            Ok = $true; Reason = [string]$exec.Reason; Selected = $false
            JobId = $jobId; ContentSha256 = $hash; GateReason = $gateDetail
        }
    }

    # DISPATCH-029: no prior Telegram STARTED on resident path — ack approve + close messages.
    try {
        [void](Confirm-GitHubResidentDispatchExecutionGateApproveAck -RepoRoot $RepoRoot `
                -JobId $jobId -ContentSha256 $hash)
    } catch { }

    $start = Start-GitHubResidentDispatchSelectedHost -RepoRoot $RepoRoot -JobId $jobId `
        -ExpectedLiveContentHash $hash
    if (-not $start.Ok) {
        return [pscustomobject]@{ Ok = $false; Reason = [string]$start.Reason; Selected = $false }
    }

    # DISPATCH-073: do not save the snapshot read at the start of this function.
    # The ack path has written the attempt clock since that read.
    [void](Save-GitHubResidentDispatchSelectedQueueStatus -RepoRoot $RepoRoot -JobId $jobId -ContentSha256 $hash)
    if ($publishRelaunch) {
        Write-GitHubResidentDispatchLog -RepoRoot $RepoRoot -Message ("PUBLICATION_RELAUNCH job={0} hash={1}" -f $jobId, $hash)
    }
    # Start-* already persisted ownership fields; refresh tip only.
    $st2 = Read-GitHubResidentDispatchState -RepoRoot $RepoRoot
    $h2 = ConvertTo-GitHubResidentDispatchHashtable $st2
    $h2['tip_origin_sha'] = $tip.Sha
    Save-GitHubResidentDispatchState -RepoRoot $RepoRoot -State $h2
    return [pscustomobject]@{
        Ok = $true; Reason = 'SELECTED'; Selected = $true
        JobId = $jobId; ContentSha256 = $hash; Pid = [int]$start.Pid
    }
}

function Repair-GitHubResidentDispatchRestart {
    <#
      Reconcile durable selection/queue with owned child evidence. Never clears foreign workers.
      Never duplicates by starting a second child while an owned/matching child is alive.
    #>
    param([Parameter(Mandatory = $true)][string]$RepoRoot)
    $state = Read-GitHubResidentDispatchState -RepoRoot $RepoRoot
    if (-not [bool](Get-GitHubResidentDispatchProp $state 'activated' $false)) {
        return [pscustomobject]@{ Ok = $true; Reason = 'NOT_ACTIVATED' }
    }
    $jobId = [string](Get-GitHubResidentDispatchProp $state 'selected_job_id' '')
    if ([string]::IsNullOrWhiteSpace($jobId)) {
        return [pscustomobject]@{ Ok = $true; Reason = 'NO_SELECTION' }
    }
    $own = Test-GitHubResidentDispatchOwnedChild -RepoRoot $RepoRoot -State $state
    if ([bool]$own.Ok -and [bool]$own.Alive) {
        return [pscustomobject]@{ Ok = $true; Reason = 'OWNED_CHILD_ALIVE'; Pid = [int]$own.Pid }
    }
    if ([string]$own.Certainty -eq 'UNKNOWN') {
        $h = ConvertTo-GitHubResidentDispatchHashtable $state
        $h['status'] = 'BLOCKED'
        $h['reason'] = 'CHILD_OWNERSHIP_UNKNOWN'
        Save-GitHubResidentDispatchState -RepoRoot $RepoRoot -State $h
        return [pscustomobject]@{ Ok = $false; Reason = 'CHILD_OWNERSHIP_UNKNOWN' }
    }
    $obs = Observe-GitHubResidentDispatchSelected -RepoRoot $RepoRoot
    if (-not [bool]$obs.Ok -and [string]$obs.Reason -match 'OWNERSHIP|START_INTENT') {
        return [pscustomobject]@{ Ok = $false; Reason = [string]$obs.Reason }
    }
    if ([bool]$obs.Terminal) {
        return [pscustomobject]@{ Ok = $true; Reason = 'RECONCILED_TERMINAL'; Lifecycle = [string]$obs.Lifecycle }
    }
    if ([string]$obs.Reason -eq 'WAITING_CHILD_EXIT_AFTER_TERMINAL' `
            -or [string]$obs.Reason -eq 'WAITING_NOTIFY_AFTER_TERMINAL' `
            -or [string]$obs.Reason -eq 'WAITING_CHILD_EXIT_AFTER_PARK') {
        return [pscustomobject]@{ Ok = $true; Reason = [string]$obs.Reason }
    }
    $state2 = Read-GitHubResidentDispatchState -RepoRoot $RepoRoot
    if ([string]::IsNullOrWhiteSpace([string](Get-GitHubResidentDispatchProp $state2 'selected_job_id' ''))) {
        return [pscustomobject]@{ Ok = $true; Reason = 'RECONCILED_CLEARED' }
    }
    # Intent STARTING with no live child: Start-* adopts or creates once (intent-gated).
    $phase = [string](Get-GitHubResidentDispatchProp $state2 'selected_start_intent_phase' '')
    $pid2 = 0
    try { $pid2 = [int](Get-GitHubResidentDispatchProp $state2 'selected_child_pid' 0) } catch { $pid2 = 0 }
    if ($pid2 -gt 0) {
        # Dead owned child mid-flight without terminal — Observe should have blocked/cleared.
        return [pscustomobject]@{ Ok = $true; Reason = 'WAIT_OBSERVE' }
    }
    if ($phase -eq 'STARTING' -or $phase -eq 'FAILED' -or [string]::IsNullOrWhiteSpace($phase)) {
        $hash = [string]$state2.selected_content_sha256
        $jid = [string]$state2.selected_job_id
        $comp = Test-GitHubResidentDispatchCompetingHost -RepoRoot $RepoRoot
        if ([bool]$comp.Blocked) {
            $h = ConvertTo-GitHubResidentDispatchHashtable $state2
            $h['status'] = 'BLOCKED'
            $h['reason'] = [string]$comp.Reason
            Save-GitHubResidentDispatchState -RepoRoot $RepoRoot -State $h
            return [pscustomobject]@{ Ok = $false; Reason = [string]$comp.Reason }
        }
        # DISPATCH-027: resume only on a consumed execution approve for this exact hash.
        $exec = Invoke-GitHubResidentDispatchExecutionGate -RepoRoot $RepoRoot -JobId $jid `
            -ContentSha256 $hash -DecisionOnly
        if (-not [bool]$exec.Launch) {
            $qR = Read-GitHubResidentDispatchQueue -RepoRoot $RepoRoot
            $itR = Find-GitHubResidentDispatchQueueItem -Queue $qR -JobId $jid -ContentSha256 $hash
            if ($null -ne $itR -and [string]$itR.status -eq 'selected') {
                $qR = Update-GitHubResidentDispatchQueueItemFields -Queue $qR -JobId $jid -ContentSha256 $hash -Set @{
                    status = 'queued'
                }
                Save-GitHubResidentDispatchQueue -RepoRoot $RepoRoot -Queue $qR
            }
            $cleared = Clear-GitHubResidentDispatchSelectionFields -State (Read-GitHubResidentDispatchState -RepoRoot $RepoRoot)
            $ch = ConvertTo-GitHubResidentDispatchHashtable $cleared
            $ch['status'] = 'ACTIVE'
            $ch['reason'] = [string]$exec.Reason
            Save-GitHubResidentDispatchState -RepoRoot $RepoRoot -State $ch
            Write-GitHubResidentDispatchLog -RepoRoot $RepoRoot -Message (
                'EXECUTION_GATE_RESUME_REFUSED job={0} hash={1} reason={2}' -f $jid, $hash, [string]$exec.Reason)
            return [pscustomobject]@{ Ok = $true; Reason = [string]$exec.Reason }
        }
        try {
            [void](Confirm-GitHubResidentDispatchExecutionGateApproveAck -RepoRoot $RepoRoot `
                    -JobId $jid -ContentSha256 $hash)
        } catch { }
        $start = Start-GitHubResidentDispatchSelectedHost -RepoRoot $RepoRoot -JobId $jid `
            -ExpectedLiveContentHash $hash
        if (-not $start.Ok) {
            return [pscustomobject]@{ Ok = $false; Reason = [string]$start.Reason }
        }
        Write-GitHubResidentDispatchLog -RepoRoot $RepoRoot -Message ("CHILD_HOST_RESUME job={0} pid={1}" -f $jid, $start.Pid)
        return [pscustomobject]@{ Ok = $true; Reason = 'RESUMED'; Pid = [int]$start.Pid }
    }
    return [pscustomobject]@{ Ok = $true; Reason = 'NO_REPAIR_ACTION' }
}

function Normalize-GitHubResidentDispatcherRepoPath {
    param([string]$Path)
    if ([string]::IsNullOrWhiteSpace($Path)) { return '' }
    $p = $Path.Trim().Trim('"').Trim("'")
    try {
        if (Test-Path -LiteralPath $p) {
            $p = (Resolve-Path -LiteralPath $p).Path
        }
    }
    catch { }
    return ($p -replace '/', '\').TrimEnd('\').ToLowerInvariant()
}

function Find-GitHubResidentDispatcherProcesses {
    <#
      DISPATCH-010: locate live Start-GitHubResidentDispatcher hosts for a clone.
      Matches CommandLine containing the start script and the normalized RepoRoot.
    #>
    param([Parameter(Mandatory = $true)][string]$RepoRoot)
    $want = Normalize-GitHubResidentDispatcherRepoPath -Path $RepoRoot
    $hits = New-Object System.Collections.Generic.List[object]
    if ([string]::IsNullOrWhiteSpace($want)) { return @() }
    $procs = @(Get-CimInstance Win32_Process -Filter "Name='powershell.exe' OR Name='pwsh.exe'" -ErrorAction SilentlyContinue)
    foreach ($proc in $procs) {
        $cmd = [string]$proc.CommandLine
        if ([string]::IsNullOrWhiteSpace($cmd)) { continue }
        if ($cmd -notmatch 'Start-GitHubResidentDispatcher\.ps1') { continue }
        # Exclude the guarded wrapper itself (Start-GitHubResidentDispatcherGuarded.ps1).
        if ($cmd -match 'Start-GitHubResidentDispatcherGuarded\.ps1') { continue }
        $normCmd = $cmd.ToLowerInvariant() -replace '/', '\'
        if ($normCmd -notlike ('*' + $want + '*')) { continue }
        $mode = 'Watch'
        if ($cmd -match '(?i)-Mode\s+OneShot') { $mode = 'OneShot' }
        elseif ($cmd -match '(?i)-Mode\s+Watch') { $mode = 'Watch' }
        [void]$hits.Add([pscustomobject]@{
                Pid         = [int]$proc.ProcessId
                Mode        = $mode
                CommandLine = $cmd
            })
    }
    return @($hits.ToArray())
}

function Get-GitHubResidentDispatcherShutdownFlag {
    param([Parameter(Mandatory = $true)][string]$RepoRoot)
    $state = Read-GitHubResidentDispatchState -RepoRoot $RepoRoot
    return [bool](Get-GitHubResidentDispatchProp $state 'shutdown' $false)
}

# --- DISPATCH-038: installation seat ---
function Get-GitHubResidentInstallationIdentityPath {
    param([Parameter(Mandatory = $true)][string]$RepoRoot)
    return (Join-Path $RepoRoot '.pipeline-local\installation.json')
}

function Get-GitHubResidentSeatRelPath {
    return 'control/active-installation.json'
}

function Get-GitHubResidentSeatWorktreePath {
    param([Parameter(Mandatory = $true)][string]$RepoRoot)
    return (Join-Path $RepoRoot ((Get-GitHubResidentSeatRelPath) -replace '/', '\'))
}

function Get-GitHubResidentSeatLostMarkerPath {
    param([Parameter(Mandatory = $true)][string]$RepoRoot)
    return (Join-Path (Get-GitHubResidentDispatchDir -RepoRoot $RepoRoot) 'seat-lost.marker')
}

function Read-GitHubResidentInstallationIdentity {
    <#
      DISPATCH-038: local untracked installation identity. Absent => seat disabled.
    #>
    param([Parameter(Mandatory = $true)][string]$RepoRoot)
    $path = Get-GitHubResidentInstallationIdentityPath -RepoRoot $RepoRoot
    if (-not (Test-Path -LiteralPath $path)) {
        return [pscustomobject]@{
            Enabled             = $false
            InstallationId      = ''
            PeerInstallationId  = ''
            Path                = $path
            Reason              = 'IDENTITY_ABSENT'
        }
    }
    try {
        $raw = Get-Content -LiteralPath $path -Raw -Encoding UTF8
        $obj = $raw | ConvertFrom-Json
        $id = ''
        $peer = ''
        if ($null -ne $obj.PSObject.Properties['installation_id']) {
            $id = [string]$obj.installation_id
        }
        if ($null -ne $obj.PSObject.Properties['peer_installation_id']) {
            $peer = [string]$obj.peer_installation_id
        }
        if ([string]::IsNullOrWhiteSpace($id)) {
            return [pscustomobject]@{
                Enabled = $false; InstallationId = ''; PeerInstallationId = $peer
                Path = $path; Reason = 'IDENTITY_ID_MISSING'
            }
        }
        return [pscustomobject]@{
            Enabled            = $true
            InstallationId     = $id.Trim()
            PeerInstallationId = $(if ([string]::IsNullOrWhiteSpace($peer)) { '' } else { $peer.Trim() })
            Path               = $path
            Reason             = ''
        }
    }
    catch {
        return [pscustomobject]@{
            Enabled = $false; InstallationId = ''; PeerInstallationId = ''
            Path = $path; Reason = 'IDENTITY_UNREADABLE'
        }
    }
}

function Test-GitHubResidentSeatBehaviorEnabled {
    param([Parameter(Mandatory = $true)][string]$RepoRoot)
    $id = Read-GitHubResidentInstallationIdentity -RepoRoot $RepoRoot
    return [bool]$id.Enabled
}

function Get-GitHubResidentSeatLostMarker {
    param([Parameter(Mandatory = $true)][string]$RepoRoot)
    $path = Get-GitHubResidentSeatLostMarkerPath -RepoRoot $RepoRoot
    if (-not (Test-Path -LiteralPath $path)) {
        return [pscustomobject]@{ Present = $false; Path = $path; Raw = '' }
    }
    $raw = ''
    try { $raw = Get-Content -LiteralPath $path -Raw -Encoding UTF8 } catch { $raw = '' }
    return [pscustomobject]@{ Present = $true; Path = $path; Raw = $raw }
}

function Set-GitHubResidentSeatLostMarker {
    param(
        [Parameter(Mandatory = $true)][string]$RepoRoot,
        [string]$Holder = ''
    )
    $path = Get-GitHubResidentSeatLostMarkerPath -RepoRoot $RepoRoot
    $dir = Split-Path -Parent $path
    if (-not (Test-Path -LiteralPath $dir)) {
        New-Item -ItemType Directory -Force -Path $dir | Out-Null
    }
    $payload = [ordered]@{
        schema_version = 1
        lost_at        = (Get-GitHubResidentDispatchUtcNow).ToString('o')
        holder         = $Holder
    }
    $utf8 = New-Object System.Text.UTF8Encoding $false
    [System.IO.File]::WriteAllText($path, (($payload | ConvertTo-Json -Compress) + "`n"), $utf8)
    return $path
}

function Clear-GitHubResidentSeatLostMarker {
    param([Parameter(Mandatory = $true)][string]$RepoRoot)
    $path = Get-GitHubResidentSeatLostMarkerPath -RepoRoot $RepoRoot
    if (Test-Path -LiteralPath $path) {
        Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue
    }
    return $true
}

function ConvertTo-GitHubResidentSeatObject {
    param($RawObject)
    $holder = $null
    $handover = $null
    $updatedAt = ''
    $updatedBy = ''
    if ($null -eq $RawObject) {
        return [pscustomobject]@{
            Present = $false; Holder = $null; HandoverTo = $null
            UpdatedAt = ''; UpdatedBy = ''; Unreadable = $false
        }
    }
    try {
        if ($null -ne $RawObject.PSObject.Properties['holder']) {
            $hv = $RawObject.holder
            if ($null -eq $hv -or [string]$hv -eq '' -or [string]$hv -eq 'null') {
                $holder = $null
            }
            else { $holder = [string]$hv }
        }
        if ($null -ne $RawObject.PSObject.Properties['handover_to']) {
            $ho = $RawObject.handover_to
            if ($null -eq $ho -or [string]$ho -eq '' -or [string]$ho -eq 'null') {
                $handover = $null
            }
            else { $handover = [string]$ho }
        }
        if ($null -ne $RawObject.PSObject.Properties['updated_at']) {
            $updatedAt = [string]$RawObject.updated_at
        }
        if ($null -ne $RawObject.PSObject.Properties['updated_by']) {
            $updatedBy = [string]$RawObject.updated_by
        }
        return [pscustomobject]@{
            Present = $true; Holder = $holder; HandoverTo = $handover
            UpdatedAt = $updatedAt; UpdatedBy = $updatedBy; Unreadable = $false
        }
    }
    catch {
        return [pscustomobject]@{
            Present = $false; Holder = $null; HandoverTo = $null
            UpdatedAt = ''; UpdatedBy = ''; Unreadable = $true
        }
    }
}

function Read-GitHubResidentSeatLocal {
    <#
      Read seat from the local worktree file (switch display). Absent => vacant.
    #>
    param([Parameter(Mandatory = $true)][string]$RepoRoot)
    $path = Get-GitHubResidentSeatWorktreePath -RepoRoot $RepoRoot
    if (-not (Test-Path -LiteralPath $path)) {
        return [pscustomobject]@{
            Ok = $true; Present = $false; Holder = $null; HandoverTo = $null
            UpdatedAt = ''; UpdatedBy = ''; Reason = 'SEAT_ABSENT'; Path = $path
        }
    }
    try {
        $raw = Get-Content -LiteralPath $path -Raw -Encoding UTF8
        if ([string]::IsNullOrWhiteSpace($raw)) {
            return [pscustomobject]@{
                Ok = $false; Present = $false; Holder = $null; HandoverTo = $null
                UpdatedAt = ''; UpdatedBy = ''; Reason = 'SEAT_UNREADABLE'; Path = $path
            }
        }
        $obj = $raw | ConvertFrom-Json
        $s = ConvertTo-GitHubResidentSeatObject -RawObject $obj
        if ($s.Unreadable) {
            return [pscustomobject]@{
                Ok = $false; Present = $false; Holder = $null; HandoverTo = $null
                UpdatedAt = ''; UpdatedBy = ''; Reason = 'SEAT_UNREADABLE'; Path = $path
            }
        }
        return [pscustomobject]@{
            Ok = $true; Present = $true; Holder = $s.Holder; HandoverTo = $s.HandoverTo
            UpdatedAt = $s.UpdatedAt; UpdatedBy = $s.UpdatedBy; Reason = ''; Path = $path
        }
    }
    catch {
        return [pscustomobject]@{
            Ok = $false; Present = $false; Holder = $null; HandoverTo = $null
            UpdatedAt = ''; UpdatedBy = ''; Reason = 'SEAT_UNREADABLE'; Path = $path
        }
    }
}

function Read-GitHubResidentSeatFromOrigin {
    <#
      Fetch (unless skipped) and read seat from origin/main tip blob.
      Absent blob => vacant migration path (Ok=true, Present=false).
      Unreadable JSON => Ok=false, Reason=SEAT_UNREADABLE.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$RepoRoot,
        [switch]$SkipFetch
    )
    if (-not $SkipFetch -and -not $script:GitHubResidentDispatchSkipFetch) {
        $fetch = Invoke-GitHubResidentDispatchGit -RepoRoot $RepoRoot -GitArgs @('fetch', 'origin', '--prune')
        if ($fetch.ExitCode -ne 0) {
            return [pscustomobject]@{
                Ok = $false; Present = $false; Holder = $null; HandoverTo = $null
                UpdatedAt = ''; UpdatedBy = ''; Reason = 'SEAT_FETCH_FAILED'; Detail = [string]$fetch.Text
            }
        }
    }
    $ref = [string]$script:GitHubResidentDispatchOriginRef
    if ([string]::IsNullOrWhiteSpace($ref)) { $ref = 'origin/main' }
    $rel = Get-GitHubResidentSeatRelPath
    $show = Invoke-GitHubResidentDispatchGit -RepoRoot $RepoRoot -GitArgs @('show', ($ref + ':' + $rel))
    if ($show.ExitCode -ne 0) {
        # Missing path on tip => vacant (migration).
        $txt = [string]$show.Text
        if ($txt -match 'does not exist|exists on disk|path.*not in|fatal:') {
            return [pscustomobject]@{
                Ok = $true; Present = $false; Holder = $null; HandoverTo = $null
                UpdatedAt = ''; UpdatedBy = ''; Reason = 'SEAT_ABSENT'; Detail = ''
            }
        }
        return [pscustomobject]@{
            Ok = $false; Present = $false; Holder = $null; HandoverTo = $null
            UpdatedAt = ''; UpdatedBy = ''; Reason = 'SEAT_UNREADABLE'; Detail = $txt
        }
    }
    $raw = [string]$show.Text
    if ([string]::IsNullOrWhiteSpace($raw)) {
        return [pscustomobject]@{
            Ok = $false; Present = $false; Holder = $null; HandoverTo = $null
            UpdatedAt = ''; UpdatedBy = ''; Reason = 'SEAT_UNREADABLE'; Detail = 'EMPTY'
        }
    }
    try {
        $obj = $raw | ConvertFrom-Json
        $s = ConvertTo-GitHubResidentSeatObject -RawObject $obj
        if ($s.Unreadable) {
            return [pscustomobject]@{
                Ok = $false; Present = $false; Holder = $null; HandoverTo = $null
                UpdatedAt = ''; UpdatedBy = ''; Reason = 'SEAT_UNREADABLE'; Detail = 'PARSE'
            }
        }
        return [pscustomobject]@{
            Ok = $true; Present = $true; Holder = $s.Holder; HandoverTo = $s.HandoverTo
            UpdatedAt = $s.UpdatedAt; UpdatedBy = $s.UpdatedBy; Reason = ''; Detail = ''
        }
    }
    catch {
        return [pscustomobject]@{
            Ok = $false; Present = $false; Holder = $null; HandoverTo = $null
            UpdatedAt = ''; UpdatedBy = ''; Reason = 'SEAT_UNREADABLE'; Detail = $_.Exception.Message
        }
    }
}

function Write-GitHubResidentSeatFile {
    param(
        [Parameter(Mandatory = $true)][string]$RepoRoot,
        $Holder,
        $HandoverTo,
        [Parameter(Mandatory = $true)][string]$UpdatedBy
    )
    $path = Get-GitHubResidentSeatWorktreePath -RepoRoot $RepoRoot
    $dir = Split-Path -Parent $path
    if (-not (Test-Path -LiteralPath $dir)) {
        New-Item -ItemType Directory -Force -Path $dir | Out-Null
    }
    $holderOut = $null
    if ($null -ne $Holder -and -not [string]::IsNullOrWhiteSpace([string]$Holder)) {
        $holderOut = [string]$Holder
    }
    $handoverOut = $null
    if ($null -ne $HandoverTo -and -not [string]::IsNullOrWhiteSpace([string]$HandoverTo)) {
        $handoverOut = [string]$HandoverTo
    }
    $payload = [ordered]@{
        holder      = $holderOut
        handover_to = $handoverOut
        updated_at  = (Get-GitHubResidentDispatchUtcNow).ToString('o')
        updated_by  = $UpdatedBy
    }
    # Emit JSON nulls explicitly for vacant fields.
    $json = ($payload | ConvertTo-Json -Depth 4)
    $utf8 = New-Object System.Text.UTF8Encoding $false
    [System.IO.File]::WriteAllText($path, ($json.TrimEnd() + "`n"), $utf8)
    return $path
}

function Test-GitHubResidentSeatPorcelainCleanIgnoringLocal {
    <#
      DISPATCH-039: porcelain empty aside from .pipeline-local/** (local-only).
    #>
    param([Parameter(Mandatory = $true)][string]$RepoRoot)
    $dirty = Get-GitHubResidentDispatchPorcelainDirtyPaths -RepoRoot $RepoRoot
    if (-not [bool]$dirty.Ok) {
        return [pscustomobject]@{
            Ok = $false; Reason = 'SEAT_LOCAL_DIRTY'; Detail = [string]$dirty.Reason; Paths = @()
        }
    }
    $foreign = New-Object System.Collections.Generic.List[string]
    foreach ($p in @($dirty.Paths)) {
        $n = ([string]$p -replace '\\', '/').TrimStart('/')
        if ($n.StartsWith('.pipeline-local/', [System.StringComparison]::OrdinalIgnoreCase) `
                -or $n.Equals('.pipeline-local', [System.StringComparison]::OrdinalIgnoreCase)) {
            continue
        }
        [void]$foreign.Add($n)
    }
    if ($foreign.Count -gt 0) {
        return [pscustomobject]@{
            Ok = $false; Reason = 'SEAT_LOCAL_DIRTY'; Detail = ($foreign -join ','); Paths = @($foreign.ToArray())
        }
    }
    return [pscustomobject]@{ Ok = $true; Reason = ''; Detail = ''; Paths = @() }
}

function Invoke-GitHubResidentSeatSyncBeforeWrite {
    <#
      DISPATCH-040: refuse unless HEAD is exactly main, before any fetch.
      DISPATCH-039 Change 1: fetch; FF when safe; else refuse (no write).
    #>
    param([Parameter(Mandatory = $true)][string]$RepoRoot)
    $branchProbe = Invoke-GitHubResidentDispatchGit -RepoRoot $RepoRoot -GitArgs @('rev-parse', '--abbrev-ref', 'HEAD')
    $probeOut = [string]$branchProbe.Text
    if ($null -eq $probeOut) { $probeOut = '' }
    $probeOut = $probeOut.Trim()
    if ($branchProbe.ExitCode -ne 0 -or [string]::IsNullOrWhiteSpace($probeOut) -or $probeOut -eq 'HEAD' -or $probeOut -cne 'main') {
        return [pscustomobject]@{
            Ok = $false
            Reason = 'SEAT_WRONG_BRANCH'
            Detail = ('branch={0} expected=main' -f $probeOut)
            Head = ''
            Synced = $false
        }
    }
    $fetch = Invoke-GitHubResidentDispatchGit -RepoRoot $RepoRoot -GitArgs @('fetch', 'origin', '--prune')
    if ($fetch.ExitCode -ne 0) {
        return [pscustomobject]@{
            Ok = $false; Reason = 'SEAT_FETCH_FAILED'; Detail = [string]$fetch.Text; Head = ''; Synced = $false
        }
    }
    $headR = Invoke-GitHubResidentDispatchGit -RepoRoot $RepoRoot -GitArgs @('rev-parse', 'HEAD')
    if ($headR.ExitCode -ne 0 -or [string]::IsNullOrWhiteSpace($headR.Text)) {
        return [pscustomobject]@{
            Ok = $false; Reason = 'SEAT_LOCAL_DIVERGED'; Detail = 'HEAD_UNRESOLVED'; Head = ''; Synced = $false
        }
    }
    $head = [string]$headR.Text.Trim().ToLowerInvariant()
    $originR = Invoke-GitHubResidentDispatchGit -RepoRoot $RepoRoot -GitArgs @('rev-parse', 'origin/main')
    if ($originR.ExitCode -ne 0 -or [string]::IsNullOrWhiteSpace($originR.Text)) {
        $originR = Invoke-GitHubResidentDispatchGit -RepoRoot $RepoRoot -GitArgs @('rev-parse', 'refs/remotes/origin/main')
    }
    if ($originR.ExitCode -ne 0 -or [string]::IsNullOrWhiteSpace($originR.Text)) {
        return [pscustomobject]@{
            Ok = $false; Reason = 'SEAT_FETCH_FAILED'; Detail = 'ORIGIN_MAIN_MISSING'; Head = $head; Synced = $false
        }
    }
    $origin = [string]$originR.Text.Trim().ToLowerInvariant()
    if ($head -eq $origin) {
        $clean0 = Test-GitHubResidentSeatPorcelainCleanIgnoringLocal -RepoRoot $RepoRoot
        if (-not [bool]$clean0.Ok) {
            return [pscustomobject]@{
                Ok = $false; Reason = 'SEAT_LOCAL_DIRTY'; Detail = [string]$clean0.Detail; Head = $head; Synced = $false
            }
        }
        return [pscustomobject]@{ Ok = $true; Reason = ''; Detail = ''; Head = $head; Synced = $false }
    }

    $clean = Test-GitHubResidentSeatPorcelainCleanIgnoringLocal -RepoRoot $RepoRoot
    if (-not [bool]$clean.Ok) {
        return [pscustomobject]@{
            Ok = $false; Reason = 'SEAT_LOCAL_DIRTY'; Detail = [string]$clean.Detail; Head = $head; Synced = $false
        }
    }

    $anc = Invoke-GitHubResidentDispatchGit -RepoRoot $RepoRoot -GitArgs @(
        'merge-base', '--is-ancestor', $head, $origin
    )
    if ($anc.ExitCode -ne 0) {
        return [pscustomobject]@{
            Ok = $false; Reason = 'SEAT_LOCAL_DIVERGED'; Detail = ('head={0} origin={1}' -f $head, $origin)
            Head = $head; Synced = $false
        }
    }

    $ff = Invoke-GitHubResidentDispatchGit -RepoRoot $RepoRoot -GitArgs @('merge', '--ff-only', 'origin/main')
    if ($ff.ExitCode -ne 0) {
        $ff = Invoke-GitHubResidentDispatchGit -RepoRoot $RepoRoot -GitArgs @('merge', '--ff-only', 'refs/remotes/origin/main')
    }
    if ($ff.ExitCode -ne 0) {
        return [pscustomobject]@{
            Ok = $false; Reason = 'SEAT_LOCAL_DIVERGED'; Detail = [string]$ff.Text; Head = $head; Synced = $false
        }
    }
    $head2R = Invoke-GitHubResidentDispatchGit -RepoRoot $RepoRoot -GitArgs @('rev-parse', 'HEAD')
    $head2 = $(if ($head2R.ExitCode -eq 0) { [string]$head2R.Text.Trim().ToLowerInvariant() } else { $origin })
    Write-GitHubResidentDispatchLog -RepoRoot $RepoRoot -Message (
        'SEAT_SYNCED_BEFORE_WRITE from={0} to={1}' -f $head, $head2)
    return [pscustomobject]@{ Ok = $true; Reason = 'SEAT_SYNCED_BEFORE_WRITE'; Detail = ''; Head = $head2; Synced = $true }
}

function Invoke-GitHubResidentSeatWriteRollback {
    <#
      DISPATCH-039 Change 1(2): reset to attempt-start HEAD so a failed write leaves
      no commit of its own. Only removes attempt commits / worktree dirt from the attempt.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$RepoRoot,
        [Parameter(Mandatory = $true)][string]$AttemptStartHead
    )
    $want = ([string]$AttemptStartHead).Trim().ToLowerInvariant()
    if ([string]::IsNullOrWhiteSpace($want) -or $want -notmatch '^[0-9a-f]{40}$') {
        return [pscustomobject]@{ Ok = $false; Reason = 'BAD_ATTEMPT_HEAD' }
    }
    $curR = Invoke-GitHubResidentDispatchGit -RepoRoot $RepoRoot -GitArgs @('rev-parse', 'HEAD')
    $cur = $(if ($curR.ExitCode -eq 0) { [string]$curR.Text.Trim().ToLowerInvariant() } else { '' })
    $reset = Invoke-GitHubResidentDispatchGit -RepoRoot $RepoRoot -GitArgs @('reset', '--hard', $want)
    if ($reset.ExitCode -ne 0) {
        return [pscustomobject]@{ Ok = $false; Reason = 'RESET_FAILED'; Detail = [string]$reset.Text }
    }
    if ($cur -ne $want) {
        Write-GitHubResidentDispatchLog -RepoRoot $RepoRoot -Message (
            'SEAT_WRITE_ROLLED_BACK from={0} to={1}' -f $cur, $want)
    }
    else {
        # Still log when we cleared a dirty seat-file worktree without a new commit.
        $clean = Test-GitHubResidentSeatPorcelainCleanIgnoringLocal -RepoRoot $RepoRoot
        if (-not [bool]$clean.Ok) {
            # reset --hard should have cleaned; if not, report
            Write-GitHubResidentDispatchLog -RepoRoot $RepoRoot -Message (
                'SEAT_WRITE_ROLLED_BACK from={0} to={1} note=worktree' -f $cur, $want)
        }
        else {
            Write-GitHubResidentDispatchLog -RepoRoot $RepoRoot -Message (
                'SEAT_WRITE_ROLLED_BACK from={0} to={1}' -f $cur, $want)
        }
    }
    return [pscustomobject]@{ Ok = $true; Reason = 'ROLLED_BACK'; From = $cur; To = $want }
}

function Invoke-GitHubResidentSeatCommitPush {
    <#
      Single-file seat commit + push. Caller must SyncBeforeWrite first (DISPATCH-039).
      DISPATCH-040 Change 1b: refuse unless HEAD is exactly main, before any stage.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$RepoRoot,
        [Parameter(Mandatory = $true)][string]$CommitMessage,
        [Parameter(Mandatory = $true)][string]$UpdatedBy
    )
    $branchProbe = Invoke-GitHubResidentDispatchGit -RepoRoot $RepoRoot -GitArgs @('rev-parse', '--abbrev-ref', 'HEAD')
    $probeOut = [string]$branchProbe.Text
    if ($null -eq $probeOut) { $probeOut = '' }
    $probeOut = $probeOut.Trim()
    if ($branchProbe.ExitCode -ne 0 -or [string]::IsNullOrWhiteSpace($probeOut) -or $probeOut -eq 'HEAD' -or $probeOut -cne 'main') {
        return [pscustomobject]@{
            Ok = $false
            Reason = 'SEAT_WRONG_BRANCH'
            Detail = ('branch={0} expected=main' -f $probeOut)
            Sha = ''
        }
    }
    $rel = Get-GitHubResidentSeatRelPath
    $add = Invoke-GitHubResidentDispatchGit -RepoRoot $RepoRoot -GitArgs @('add', '--', $rel)
    if ($add.ExitCode -ne 0) {
        return [pscustomobject]@{ Ok = $false; Reason = 'SEAT_STAGE_FAILED'; Detail = [string]$add.Text; Sha = '' }
    }
    $msgFile = Join-Path $RepoRoot '.pipeline-local\seat-commit-msg.txt'
    $msgDir = Split-Path -Parent $msgFile
    if (-not (Test-Path -LiteralPath $msgDir)) {
        New-Item -ItemType Directory -Force -Path $msgDir | Out-Null
    }
    $utf8 = New-Object System.Text.UTF8Encoding $false
    [System.IO.File]::WriteAllText($msgFile, ($CommitMessage.Trim() + "`n"), $utf8)
    $commit = Invoke-GitHubResidentDispatchGit -RepoRoot $RepoRoot -GitArgs @(
        '-c', 'user.name=PipelineSeat',
        '-c', 'user.email=pipeline-seat@users.noreply.local',
        'commit', '--file', $msgFile
    )
    Remove-Item -LiteralPath $msgFile -Force -ErrorAction SilentlyContinue
    if ($commit.ExitCode -ne 0) {
        return [pscustomobject]@{ Ok = $false; Reason = 'SEAT_COMMIT_FAILED'; Detail = [string]$commit.Text; Sha = '' }
    }
    $sha = ''
    $rev = Invoke-GitHubResidentDispatchGit -RepoRoot $RepoRoot -GitArgs @('rev-parse', 'HEAD')
    if ($rev.ExitCode -eq 0) { $sha = [string]$rev.Text.Trim() }
    $push = Invoke-GitHubResidentDispatchGit -RepoRoot $RepoRoot -GitArgs @('push', 'origin', 'main')
    if ($push.ExitCode -ne 0) {
        return [pscustomobject]@{ Ok = $false; Reason = 'SEAT_PUSH_FAILED'; Detail = [string]$push.Text; Sha = $sha }
    }
    return [pscustomobject]@{ Ok = $true; Reason = ''; Detail = ''; Sha = $sha }
}

function Test-GitHubResidentSeatClaimable {
    param(
        $Seat,
        [Parameter(Mandatory = $true)][string]$SelfId,
        [switch]$Force
    )
    if ($null -eq $Seat -or -not [bool]$Seat.Ok) {
        return [pscustomobject]@{ Claimable = $false; Reason = $(if ($null -ne $Seat) { [string]$Seat.Reason } else { 'SEAT_UNREADABLE' }) }
    }
    if ($Force) {
        return [pscustomobject]@{ Claimable = $true; Reason = 'FORCE' }
    }
    $holder = $Seat.Holder
    $handover = $Seat.HandoverTo
    if ($null -ne $holder -and -not [string]::IsNullOrWhiteSpace([string]$holder)) {
        if ([string]$holder -eq $SelfId) {
            return [pscustomobject]@{ Claimable = $true; Reason = 'ALREADY_SELF' }
        }
        return [pscustomobject]@{ Claimable = $false; Reason = 'SEAT_HELD'; Holder = [string]$holder }
    }
    # Vacant
    if ($null -ne $handover -and -not [string]::IsNullOrWhiteSpace([string]$handover)) {
        if ([string]$handover -eq $SelfId) {
            return [pscustomobject]@{ Claimable = $true; Reason = 'HANDOVER_TO_SELF' }
        }
        return [pscustomobject]@{ Claimable = $false; Reason = 'SEAT_RESERVED'; For = [string]$handover }
    }
    return [pscustomobject]@{ Claimable = $true; Reason = 'VACANT' }
}

function Invoke-GitHubResidentSeatClaim {
    <#
      Claim seat for self (or force-claim). DISPATCH-039: sync-before-write; failed
      attempts roll back to attempt-start HEAD. Push failure => re-fetch/re-read once;
      if still claimable retry once; second failure => SEAT_CLAIM_FAILED.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$RepoRoot,
        [switch]$Force
    )
    $ident = Read-GitHubResidentInstallationIdentity -RepoRoot $RepoRoot
    if (-not $ident.Enabled) {
        return [pscustomobject]@{ Ok = $true; Reason = 'SEAT_DISABLED'; Claimed = $false }
    }
    $self = [string]$ident.InstallationId

    $sync = Invoke-GitHubResidentSeatSyncBeforeWrite -RepoRoot $RepoRoot
    if (-not [bool]$sync.Ok) {
        return [pscustomobject]@{
            Ok = $false; Reason = [string]$sync.Reason; Claimed = $false; Detail = [string]$sync.Detail
        }
    }
    $attemptStart = [string]$sync.Head

    function Invoke-OneClaimAttempt {
        param([string]$AttemptLabel, [switch]$SkipFetch)
        $seat = Read-GitHubResidentSeatFromOrigin -RepoRoot $RepoRoot -SkipFetch:$SkipFetch
        if (-not $seat.Ok) {
            return [pscustomobject]@{
                Ok = $false; Reason = $(if ($seat.Reason) { $seat.Reason } else { 'SEAT_UNREADABLE' })
                Claimed = $false; Holder = $seat.Holder; Attempt = $AttemptLabel; Wrote = $false
            }
        }
        $c = Test-GitHubResidentSeatClaimable -Seat $seat -SelfId $self -Force:$Force
        if (-not $c.Claimable) {
            return [pscustomobject]@{
                Ok = $false; Reason = [string]$c.Reason; Claimed = $false
                Holder = $(if ($c.PSObject.Properties['Holder']) { $c.Holder } else { $null })
                For = $(if ($c.PSObject.Properties['For']) { $c.For } else { $null })
                Attempt = $AttemptLabel; Wrote = $false
            }
        }
        if ([string]$c.Reason -eq 'ALREADY_SELF' -and -not $Force) {
            Clear-GitHubResidentSeatLostMarker -RepoRoot $RepoRoot | Out-Null
            return [pscustomobject]@{
                Ok = $true; Reason = 'ALREADY_SELF'; Claimed = $false; Holder = $self
                Attempt = $AttemptLabel; Wrote = $false
            }
        }
        $msg = if ($Force) {
            ('seat: force-claim {0}' -f $self)
        }
        else {
            ('seat: claim {0}' -f $self)
        }
        [void](Write-GitHubResidentSeatFile -RepoRoot $RepoRoot -Holder $self -HandoverTo $null -UpdatedBy $self)
        $pub = Invoke-GitHubResidentSeatCommitPush -RepoRoot $RepoRoot -CommitMessage $msg -UpdatedBy $self
        if ($pub.Ok) {
            Clear-GitHubResidentSeatLostMarker -RepoRoot $RepoRoot | Out-Null
            if ($Force) {
                Write-GitHubResidentDispatchLog -RepoRoot $RepoRoot -Message ("SEAT_FORCE_CLAIMED holder={0}" -f $self)
            }
            else {
                Write-GitHubResidentDispatchLog -RepoRoot $RepoRoot -Message ("SEAT_CLAIMED holder={0}" -f $self)
            }
            return [pscustomobject]@{
                Ok = $true; Reason = $(if ($Force) { 'FORCE_CLAIMED' } else { 'CLAIMED' })
                Claimed = $true; Holder = $self; Sha = $pub.Sha; Attempt = $AttemptLabel; Wrote = $true
            }
        }
        return [pscustomobject]@{
            Ok = $false; Reason = 'SEAT_PUSH_FAILED'; Claimed = $false
            Detail = [string]$pub.Detail; Attempt = $AttemptLabel; Wrote = $true; Sha = [string]$pub.Sha
        }
    }

    function Complete-FailedClaim {
        param($Result)
        [void](Invoke-GitHubResidentSeatWriteRollback -RepoRoot $RepoRoot -AttemptStartHead $attemptStart)
        return $Result
    }

    # First read after sync: skip redundant fetch.
    $first = Invoke-OneClaimAttempt -AttemptLabel '1' -SkipFetch
    if ($first.Ok) { return $first }
    if ($first.Reason -in @('SEAT_HELD', 'SEAT_RESERVED', 'SEAT_UNREADABLE', 'SEAT_FETCH_FAILED',
            'SEAT_LOCAL_DIVERGED', 'SEAT_LOCAL_DIRTY')) {
        if ([bool]$first.Wrote) { return (Complete-FailedClaim -Result $first) }
        # No commit created; still clear any unstaged seat file dirt.
        [void](Invoke-GitHubResidentSeatWriteRollback -RepoRoot $RepoRoot -AttemptStartHead $attemptStart)
        return $first
    }
    if ($first.Reason -ne 'SEAT_PUSH_FAILED') {
        return (Complete-FailedClaim -Result $first)
    }

    # Push failed: re-fetch and re-read once (may reveal race winner).
    $seat2 = Read-GitHubResidentSeatFromOrigin -RepoRoot $RepoRoot
    if (-not $seat2.Ok) {
        return (Complete-FailedClaim -Result ([pscustomobject]@{
                    Ok = $false; Reason = $(if ($seat2.Reason) { $seat2.Reason } else { 'SEAT_UNREADABLE' })
                    Claimed = $false
                }))
    }
    $c2 = Test-GitHubResidentSeatClaimable -Seat $seat2 -SelfId $self -Force:$Force
    if (-not $c2.Claimable) {
        return (Complete-FailedClaim -Result ([pscustomobject]@{
                    Ok = $false; Reason = [string]$c2.Reason; Claimed = $false
                    Holder = $(if ($c2.PSObject.Properties['Holder']) { $c2.Holder } else { $null })
                    For = $(if ($c2.PSObject.Properties['For']) { $c2.For } else { $null })
                }))
    }
    # Still claimable: reset orphans from first attempt, re-sync, retry once.
    [void](Invoke-GitHubResidentSeatWriteRollback -RepoRoot $RepoRoot -AttemptStartHead $attemptStart)
    $sync2 = Invoke-GitHubResidentSeatSyncBeforeWrite -RepoRoot $RepoRoot
    if (-not [bool]$sync2.Ok) {
        return [pscustomobject]@{
            Ok = $false; Reason = [string]$sync2.Reason; Claimed = $false; Detail = [string]$sync2.Detail
        }
    }
    $attemptStart = [string]$sync2.Head
    $second = Invoke-OneClaimAttempt -AttemptLabel '2' -SkipFetch
    if ($second.Ok) { return $second }
    if ($second.Reason -in @('SEAT_HELD', 'SEAT_RESERVED', 'SEAT_UNREADABLE', 'SEAT_FETCH_FAILED')) {
        return (Complete-FailedClaim -Result $second)
    }
    return (Complete-FailedClaim -Result ([pscustomobject]@{
                Ok = $false; Reason = 'SEAT_CLAIM_FAILED'; Claimed = $false
                Detail = $(if ($second.Detail) { $second.Detail } else { [string]$second.Reason })
            }))
}

function Invoke-GitHubResidentSeatRelease {
    <#
      Release seat to vacant, or handover_to target. Caller ensures holder==self.
      DISPATCH-039: sync-before-write; failed write rolls back.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$RepoRoot,
        [string]$HandoverTo = ''
    )
    $ident = Read-GitHubResidentInstallationIdentity -RepoRoot $RepoRoot
    if (-not $ident.Enabled) {
        return [pscustomobject]@{ Ok = $true; Reason = 'SEAT_DISABLED'; Released = $false }
    }
    $self = [string]$ident.InstallationId

    $sync = Invoke-GitHubResidentSeatSyncBeforeWrite -RepoRoot $RepoRoot
    if (-not [bool]$sync.Ok) {
        return [pscustomobject]@{
            Ok = $false; Reason = [string]$sync.Reason; Released = $false; Detail = [string]$sync.Detail
        }
    }
    $attemptStart = [string]$sync.Head

    $seat = Read-GitHubResidentSeatFromOrigin -RepoRoot $RepoRoot -SkipFetch
    if (-not $seat.Ok) {
        [void](Invoke-GitHubResidentSeatWriteRollback -RepoRoot $RepoRoot -AttemptStartHead $attemptStart)
        return [pscustomobject]@{ Ok = $false; Reason = [string]$seat.Reason; Released = $false }
    }
    if ($null -eq $seat.Holder -or [string]$seat.Holder -ne $self) {
        Write-GitHubResidentDispatchLog -RepoRoot $RepoRoot -Message (
            'SEAT_NOT_HELD holder={0} self={1}' -f $(if ($null -eq $seat.Holder) { 'none' } else { $seat.Holder }), $self)
        return [pscustomobject]@{ Ok = $true; Reason = 'SEAT_NOT_HELD'; Released = $false; Holder = $seat.Holder }
    }
    $handover = $null
    $mode = 'VACANT'
    $msg = 'seat: release vacant'
    if (-not [string]::IsNullOrWhiteSpace($HandoverTo)) {
        $handover = $HandoverTo.Trim()
        $mode = 'HANDOVER'
        $msg = ('seat: handover to {0}' -f $handover)
    }
    [void](Write-GitHubResidentSeatFile -RepoRoot $RepoRoot -Holder $null -HandoverTo $handover -UpdatedBy $self)
    $pub = Invoke-GitHubResidentSeatCommitPush -RepoRoot $RepoRoot -CommitMessage $msg -UpdatedBy $self
    if (-not $pub.Ok) {
        [void](Invoke-GitHubResidentSeatWriteRollback -RepoRoot $RepoRoot -AttemptStartHead $attemptStart)
        return [pscustomobject]@{ Ok = $false; Reason = 'SEAT_RELEASE_FAILED'; Detail = [string]$pub.Detail; Released = $false }
    }
    if ($mode -eq 'HANDOVER') {
        Write-GitHubResidentDispatchLog -RepoRoot $RepoRoot -Message ("SEAT_RELEASED mode=HANDOVER to={0}" -f $handover)
    }
    else {
        Write-GitHubResidentDispatchLog -RepoRoot $RepoRoot -Message 'SEAT_RELEASED mode=VACANT'
    }
    return [pscustomobject]@{
        Ok = $true; Reason = 'RELEASED'; Released = $true; Mode = $mode; HandoverTo = $handover; Sha = $pub.Sha
    }
}

function Get-GitHubResidentNonTerminalJobIds {
    <#
      Non-terminal queue items: selected / parked / queued (not terminal).
    #>
    param([Parameter(Mandatory = $true)][string]$RepoRoot)
    $empty = [string[]]@()
    try {
        $qPath = Get-GitHubResidentDispatchQueuePath -RepoRoot $RepoRoot
        if (-not (Test-Path -LiteralPath $qPath)) {
            return [pscustomobject]@{ Ok = $true; Ids = $empty }
        }
        $raw = ''
        $fs = $null
        $sr = $null
        try {
            $fs = [System.IO.File]::Open(
                $qPath,
                [System.IO.FileMode]::Open,
                [System.IO.FileAccess]::Read,
                [System.IO.FileShare]::ReadWrite)
            $sr = New-Object System.IO.StreamReader($fs, [System.Text.Encoding]::UTF8, $true)
            $raw = $sr.ReadToEnd()
        }
        finally {
            if ($null -ne $sr) { $sr.Dispose() }
            if ($null -ne $fs) { $fs.Dispose() }
        }
        if ([string]::IsNullOrWhiteSpace($raw)) {
            return [pscustomobject]@{ Ok = $true; Ids = $empty }
        }
        $obj = $raw | ConvertFrom-Json
        $ids = New-Object System.Collections.Generic.List[string]
        foreach ($it in @($obj.items)) {
            if ($null -eq $it) { continue }
            $st = ''
            $jid = ''
            if ($null -ne $it.PSObject.Properties['status']) { $st = [string]$it.status }
            if ($null -ne $it.PSObject.Properties['job_id']) { $jid = [string]$it.job_id }
            if ($st -in @('selected', 'parked', 'queued') -and -not [string]::IsNullOrWhiteSpace($jid)) {
                [void]$ids.Add($jid)
            }
            elseif ($st -ne 'terminal' -and -not [string]::IsNullOrWhiteSpace($jid) -and $st -ne '') {
                # Treat any other non-terminal status the same (defensive).
                if ($st -ne 'terminal') { [void]$ids.Add($jid) }
            }
        }
        return [pscustomobject]@{ Ok = $true; Ids = [string[]]@($ids.ToArray()) }
    }
    catch {
        return [pscustomobject]@{ Ok = $false; Ids = $empty }
    }
}

function Test-GitHubResidentWatchdogSeatAllowsStart {
    <#
      Watchdog gate after dispatcher-not-alive. Returns Allow / Skip reason.
    #>
    param([Parameter(Mandatory = $true)][string]$RepoRoot)
    $ident = Read-GitHubResidentInstallationIdentity -RepoRoot $RepoRoot
    if (-not $ident.Enabled) {
        return [pscustomobject]@{ Allow = $true; Reason = 'SEAT_DISABLED' }
    }
    $marker = Get-GitHubResidentSeatLostMarker -RepoRoot $RepoRoot
    if ($marker.Present) {
        return [pscustomobject]@{ Allow = $false; Reason = 'SEAT_LOST_MARKER' }
    }
    $seat = Read-GitHubResidentSeatFromOrigin -RepoRoot $RepoRoot
    if (-not $seat.Ok) {
        return [pscustomobject]@{
            Allow = $false; Reason = 'WATCHDOG_SKIP_SEAT'
            SeatReason = [string]$seat.Reason; Holder = $null; HandoverTo = $null
        }
    }
    $self = [string]$ident.InstallationId
    if (-not $seat.Present) {
        # Pre-seat world / absent record: allow Guarded Start (first claim creates it).
        return [pscustomobject]@{ Allow = $true; Reason = 'SEAT_ABSENT' }
    }
    $holder = $seat.Holder
    $handover = $seat.HandoverTo
    if ($null -ne $holder -and [string]$holder -eq $self) {
        return [pscustomobject]@{ Allow = $true; Reason = 'HOLDER_SELF'; Holder = $self }
    }
    if (($null -eq $holder -or [string]::IsNullOrWhiteSpace([string]$holder)) `
            -and ($null -ne $handover -and [string]$handover -eq $self)) {
        return [pscustomobject]@{ Allow = $true; Reason = 'HANDOVER_TO_SELF'; HandoverTo = $self }
    }
    return [pscustomobject]@{
        Allow = $false; Reason = 'WATCHDOG_SKIP_SEAT'
        Holder = $holder; HandoverTo = $handover
    }
}

function Invoke-GitHubResidentSeatLostSelfStop {
    <#
      DISPATCH-038 Change 3: seat no longer names self. Marker + notice; no seat write;
      no intentional-shutdown flag.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$RepoRoot,
        $Holder
    )
    $holderLabel = 'none'
    if ($null -ne $Holder -and -not [string]::IsNullOrWhiteSpace([string]$Holder)) {
        $holderLabel = [string]$Holder
    }
    Write-GitHubResidentDispatchLog -RepoRoot $RepoRoot -Message ("SEAT_LOST_SELF_STOP holder={0}" -f $holderLabel)
    [void](Set-GitHubResidentSeatLostMarker -RepoRoot $RepoRoot -Holder $holderLabel)
    try {
        [void](Send-GitHubResidentDispatchResilienceNotice -RepoRoot $RepoRoot -Kind 'RECOVERED' `
                -Detail ('Dispatcher stopped because the active seat moved (holder={0}).' -f $holderLabel) `
                -CaptureName 'seat-lost.capture.json')
    }
    catch { }
    return [pscustomobject]@{ Ok = $true; Reason = 'SEAT_LOST'; Holder = $holderLabel }
}

function Test-GitHubResidentSeatHeldBySelfAfterSync {
    <#
      After sync fetch: if seat enabled and holder != self, run self-stop side effects
      and return Ok=false Reason=SEAT_LOST.
    #>
    param([Parameter(Mandatory = $true)][string]$RepoRoot)
    $ident = Read-GitHubResidentInstallationIdentity -RepoRoot $RepoRoot
    if (-not $ident.Enabled) {
        return [pscustomobject]@{ Ok = $true; Reason = 'SEAT_DISABLED' }
    }
    $seat = Read-GitHubResidentSeatFromOrigin -RepoRoot $RepoRoot -SkipFetch
    if (-not $seat.Ok) {
        # Fail closed for running holder: cannot verify seat => treat as lost.
        [void](Invoke-GitHubResidentSeatLostSelfStop -RepoRoot $RepoRoot -Holder 'unreadable')
        return [pscustomobject]@{ Ok = $false; Reason = 'SEAT_LOST'; Detail = [string]$seat.Reason }
    }
    $self = [string]$ident.InstallationId
    if (-not $seat.Present) {
        # Record absent while we are running: treat as lost (someone removed it) fail-closed.
        [void](Invoke-GitHubResidentSeatLostSelfStop -RepoRoot $RepoRoot -Holder $null)
        return [pscustomobject]@{ Ok = $false; Reason = 'SEAT_LOST'; Detail = 'SEAT_ABSENT' }
    }
    if ($null -ne $seat.Holder -and [string]$seat.Holder -eq $self) {
        return [pscustomobject]@{ Ok = $true; Reason = 'HOLDER_SELF' }
    }
    [void](Invoke-GitHubResidentSeatLostSelfStop -RepoRoot $RepoRoot -Holder $seat.Holder)
    return [pscustomobject]@{ Ok = $false; Reason = 'SEAT_LOST'; Holder = $seat.Holder }
}

function Stop-GitHubResidentDispatch {
    <#
      Deliberate operator stop only (Guarded Stop). Sticky shutdown=true by default.
      DISPATCH-039: -SkipIntentionalShutdown for handover stops (flag stays false).
      DISPATCH-028: error exits must use Record-GitHubResidentDispatchErrorStop instead.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$RepoRoot,
        [switch]$StopOwnedChild,
        [switch]$SkipIntentionalShutdown
    )
    $state = Read-GitHubResidentDispatchState -RepoRoot $RepoRoot
    $h = ConvertTo-GitHubResidentDispatchHashtable $state
    if ($SkipIntentionalShutdown) {
        $h['shutdown'] = $false
        $h['status'] = 'STOPPED'
        $h['reason'] = 'HANDOVER_STOP'
    }
    else {
        $h['shutdown'] = $true
        $h['status'] = 'SHUTDOWN'
        $h['reason'] = 'OPERATOR_SHUTDOWN'
    }
    Save-GitHubResidentDispatchState -RepoRoot $RepoRoot -State $h
    if ($StopOwnedChild) {
        $own = Test-GitHubResidentDispatchOwnedChild -RepoRoot $RepoRoot -State $state
        if ([bool]$own.Ok -and [bool]$own.Alive) {
            try { Stop-Process -Id ([int]$own.Pid) -Force -ErrorAction SilentlyContinue } catch { }
            Write-GitHubResidentDispatchLog -RepoRoot $RepoRoot -Message ("OWNED_CHILD_STOP pid={0}" -f $own.Pid)
        }
        elseif ([string]$own.Certainty -eq 'UNKNOWN') {
            Write-GitHubResidentDispatchLog -RepoRoot $RepoRoot -Message 'OWNED_CHILD_STOP_SKIPPED reason=CHILD_OWNERSHIP_UNKNOWN'
        }
    }
    if ($SkipIntentionalShutdown) {
        Write-GitHubResidentDispatchLog -RepoRoot $RepoRoot -Message 'SHUTDOWN_FLAG_SKIPPED reason=HANDOVER'
        return [pscustomobject]@{ Ok = $true; Reason = 'HANDOVER_STOP'; Shutdown = $false }
    }
    Write-GitHubResidentDispatchLog -RepoRoot $RepoRoot -Message 'SHUTDOWN_RECORDED'
    return [pscustomobject]@{ Ok = $true; Reason = 'SHUTDOWN'; Shutdown = $true }
}

function Record-GitHubResidentDispatchErrorStop {
    <#
      DISPATCH-028: non-sticky death record (shutdown=false). Plain Guarded Start can resume.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$RepoRoot,
        [Parameter(Mandatory = $true)][string]$Reason,
        [string]$Detail = '',
        [switch]$StopOwnedChild
    )
    $state = Read-GitHubResidentDispatchState -RepoRoot $RepoRoot
    $h = ConvertTo-GitHubResidentDispatchHashtable $state
    $h['shutdown'] = $false
    $h['status'] = 'STOPPED'
    $h['reason'] = $Reason
    $summary = $Reason
    if (-not [string]::IsNullOrWhiteSpace($Detail)) {
        $summary = ($Reason + ': ' + $Detail)
        if ($summary.Length -gt 400) { $summary = $summary.Substring(0, 400) }
    }
    $h['last_error'] = $summary
    $h['last_error_at'] = (Get-GitHubResidentDispatchUtcNow).ToString('o')
    Save-GitHubResidentDispatchState -RepoRoot $RepoRoot -State $h
    if ($StopOwnedChild) {
        $own = Test-GitHubResidentDispatchOwnedChild -RepoRoot $RepoRoot -State $state
        if ([bool]$own.Ok -and [bool]$own.Alive) {
            try { Stop-Process -Id ([int]$own.Pid) -Force -ErrorAction SilentlyContinue } catch { }
            Write-GitHubResidentDispatchLog -RepoRoot $RepoRoot -Message ("OWNED_CHILD_STOP pid={0}" -f $own.Pid)
        }
    }
    Write-GitHubResidentDispatchLog -RepoRoot $RepoRoot -Message ("ERROR_STOP reason={0}" -f $Reason)
    return [pscustomobject]@{ Ok = $true; Reason = $Reason; Shutdown = $false }
}

function Set-GitHubResidentDispatchCycleErrorCount {
    param(
        [Parameter(Mandatory = $true)][string]$RepoRoot,
        [Parameter(Mandatory = $true)][int]$Count
    )
    $state = Read-GitHubResidentDispatchState -RepoRoot $RepoRoot
    $h = ConvertTo-GitHubResidentDispatchHashtable $state
    $h['consecutive_cycle_errors'] = [Math]::Max(0, $Count)
    Save-GitHubResidentDispatchState -RepoRoot $RepoRoot -State $h
    return [int]$h['consecutive_cycle_errors']
}

function Send-GitHubResidentDispatchResilienceNotice {
    <#
      DISPATCH-028: Telegram format-v1 notice/alert via lifecycle sender.
      DISPATCH-044: -Kind defaults to BLOCKED. RECOVERED is opt-in.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$RepoRoot,
        [Parameter(Mandatory = $true)][string]$Detail,
        [string]$JobId = 'github-resident-dispatch',
        [string]$CaptureName = 'resilience-notice.capture.json',
        [ValidateSet('BLOCKED', 'RECOVERED')]
        [string]$Kind = 'BLOCKED'
    )
    $capture = Join-Path (Get-GitHubResidentDispatchDir -RepoRoot $RepoRoot) $CaptureName
    $hereCommon = Split-Path -Parent $PSCommandPath
    if ([string]::IsNullOrWhiteSpace($hereCommon)) { $hereCommon = (Get-Location).Path }
    $sendPs1 = Join-Path $hereCommon 'Send-TelegramLifecycleNotification.ps1'
    # DISPATCH-029: never read an unset script: var under StrictMode.
    $dry = $false
    if (Get-Variable -Name GitHubResidentDispatchResilienceNotifyDryRun -Scope Script -ErrorAction SilentlyContinue) {
        if ($script:GitHubResidentDispatchResilienceNotifyDryRun -eq $true) { $dry = $true }
    }
    if ([string]$env:RESIDENT_DISPATCH_RESILIENCE_NOTIFY_DRY_RUN -eq '1') { $dry = $true }
    $sent = $false
    $sendReason = 'SKIPPED_NO_SENDER'
    if (Test-Path -LiteralPath $sendPs1) {
        $arg = @(
            '-NoProfile', '-ExecutionPolicy', 'Bypass',
            '-File', $sendPs1,
            '-Kind', $Kind,
            '-JobId', $JobId,
            '-Detail', $Detail,
            '-RepoRoot', $RepoRoot,
            '-CapturePath', $capture
        )
        if ($dry) { $arg += '-DryRun' }
        $prevEap = $ErrorActionPreference
        $ErrorActionPreference = 'Continue'
        $null = & 'C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe' @arg 2>&1
        $code = [int]$LASTEXITCODE
        $ErrorActionPreference = $prevEap
        if ($code -eq 0) {
            $sent = $true
            $sendReason = $(if ($dry) { 'DRY_RUN_CAPTURED' } else { 'SENT' })
        }
        else {
            $sendReason = 'SEND_FAILED_' + $code
        }
    }
    $detailLog = [string]$Detail
    if ($detailLog.Length -gt 120) { $detailLog = $detailLog.Substring(0, 120) }
    Write-GitHubResidentDispatchLog -RepoRoot $RepoRoot -Message (
        ("RESILIENCE_NOTIFY send={0} detail={1}" -f $sendReason, $detailLog))
    return [pscustomobject]@{
        Ok = $true; Reason = $sendReason; Sent = $sent; CapturePath = $capture
    }
}

function Test-GitHubResidentDispatchLifecycleNotifyDryRun {
    $dry = $false
    if (Get-Variable -Name GitHubResidentDispatchLifecycleNotifyDryRun -Scope Script -ErrorAction SilentlyContinue) {
        if ($script:GitHubResidentDispatchLifecycleNotifyDryRun -eq $true) { $dry = $true }
    }
    if ([string]$env:RESIDENT_DISPATCH_LIFECYCLE_NOTIFY_DRY_RUN -eq '1') { $dry = $true }
    return $dry
}

function Send-GitHubResidentDispatchLifecycleNotice {
    <#
      DISPATCH-029: park / execution-gate ack notices via lifecycle sender.
      Production default: send for real. CapturePath always written when DryRun or CaptureName set.
      DISPATCH-084: optional ReplyMarkupJson is a release keyboard for one parked job.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$RepoRoot,
        [Parameter(Mandatory = $true)][ValidateSet('STARTED', 'COMPLETED', 'BLOCKED', 'FAILED', 'RELEASE_DECISION')][string]$Kind,
        [Parameter(Mandatory = $true)][string]$JobId,
        [Parameter(Mandatory = $true)][string]$Detail,
        [string]$CaptureName = 'lifecycle-notice.capture.json',
        [string]$LogTag = 'LIFECYCLE_NOTIFY',
        [string]$ReplyMarkupJson = '',
        [switch]$RecordSentCoordinates
    )
    $capture = Join-Path (Get-GitHubResidentDispatchDir -RepoRoot $RepoRoot) $CaptureName
    $hereCommon = Split-Path -Parent $PSCommandPath
    if ([string]::IsNullOrWhiteSpace($hereCommon)) { $hereCommon = (Get-Location).Path }
    $sendPs1 = Join-Path $hereCommon 'Send-TelegramLifecycleNotification.ps1'
    $dry = Test-GitHubResidentDispatchLifecycleNotifyDryRun
    $sent = $false
    $sendReason = 'SKIPPED_NO_SENDER'
    if (Test-Path -LiteralPath $sendPs1) {
        $arg = @(
            '-NoProfile', '-ExecutionPolicy', 'Bypass',
            '-File', $sendPs1,
            '-Kind', $Kind,
            '-JobId', $JobId,
            '-Detail', $Detail,
            '-RepoRoot', $RepoRoot,
            '-CapturePath', $capture
        )
        if (-not [string]::IsNullOrWhiteSpace($ReplyMarkupJson)) {
            $markupArg = [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($ReplyMarkupJson))
            $arg += @('-ReplyMarkupJson', $markupArg)
        }
        if ($RecordSentCoordinates) { $arg += '-RecordSentCoordinates' }
        if ($dry) { $arg += '-DryRun' }
        $prevEap = $ErrorActionPreference
        $ErrorActionPreference = 'Continue'
        $null = & 'C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe' @arg 2>&1
        $code = [int]$LASTEXITCODE
        $ErrorActionPreference = $prevEap
        if ($code -eq 0) {
            $sent = $true
            $sendReason = $(if ($dry) { 'DRY_RUN_CAPTURED' } else { 'SENT' })
        }
        else {
            $sendReason = 'SEND_FAILED_' + $code
        }
    }
    $detailLog = [string]$Detail
    if ($detailLog.Length -gt 160) { $detailLog = $detailLog.Substring(0, 160) }
    Write-GitHubResidentDispatchLog -RepoRoot $RepoRoot -Message (
        ("{0} kind={1} job={2} send={3} detail={4}" -f $LogTag, $Kind, $JobId, $sendReason, $detailLog))
    return [pscustomobject]@{
        Ok = $true; Reason = $sendReason; Sent = $sent; CapturePath = $capture; Kind = $Kind
    }
}

function Format-GitHubResidentDispatchElapsed {
    <# Hours and zero-padded minutes, or minutes only under one hour. #>
    param([TimeSpan]$Elapsed)
    if ($Elapsed.Ticks -lt 0) { $Elapsed = [TimeSpan]::Zero }
    $totalMin = [int][Math]::Floor($Elapsed.TotalMinutes)
    if ($totalMin -lt 60) { return ('{0}m' -f $totalMin) }
    $hours = [int][Math]::Floor($totalMin / 60.0)
    $mins = $totalMin % 60
    return ('{0}h {1:D2}m' -f $hours, $mins)
}

function Test-GitHubResidentDispatchStillRunningHeartbeatDue {
    <#
      DISPATCH-072: pure due decision. Due when JobState is executing and at least
      30 minutes have passed since the later of execution start and the last
      heartbeat attempt. No queue or Telegram access.
    #>
    param(
        [string]$ExecutionStartedAt = '',
        [string]$LastHeartbeatAttemptAt = '',
        [datetime]$NowUtc = ([datetime]::UtcNow),
        [string]$JobState = ''
    )
    $notDue = {
        param([string]$Why)
        return [pscustomobject]@{ Due = $false; Reason = $Why; ElapsedText = '' }
    }
    if ($JobState -cne 'executing') { return (& $notDue 'NOT_EXECUTING') }
    $started = ConvertTo-GitHubResidentDispatchUtcDateTime -Value $ExecutionStartedAt
    if ($null -eq $started) { return (& $notDue 'NO_START') }
    $now = $NowUtc
    if ($now.Kind -ne [DateTimeKind]::Utc) { $now = $now.ToUniversalTime() }
    $anchor = $started
    if (-not [string]::IsNullOrWhiteSpace($LastHeartbeatAttemptAt)) {
        $last = ConvertTo-GitHubResidentDispatchUtcDateTime -Value $LastHeartbeatAttemptAt
        if ($null -ne $last -and $last -gt $anchor) { $anchor = $last }
    }
    $sinceStart = $now - $started
    $elapsedText = Format-GitHubResidentDispatchElapsed -Elapsed $sinceStart
    if (($now - $anchor) -ge [TimeSpan]::FromMinutes(30)) {
        return [pscustomobject]@{ Due = $true; Reason = 'DUE'; ElapsedText = $elapsedText }
    }
    return [pscustomobject]@{ Due = $false; Reason = 'INTERVAL'; ElapsedText = $elapsedText }
}

function Set-GitHubResidentDispatchExecutionAttemptStartIfEmpty {
    <# Record a fresh attempt clock only when the queue item does not already have one. #>
    param(
        [Parameter(Mandatory = $true)][string]$RepoRoot,
        [Parameter(Mandatory = $true)][string]$JobId,
        [Parameter(Mandatory = $true)][string]$ContentSha256
    )
    $queue = Read-GitHubResidentDispatchQueue -RepoRoot $RepoRoot
    $item = Find-GitHubResidentDispatchQueueItem -Queue $queue -JobId $JobId -ContentSha256 $ContentSha256
    if ($null -eq $item) { return }
    $existing = [string](Get-GitHubResidentDispatchProp $item 'execution_attempt_started_at' '')
    if (-not [string]::IsNullOrWhiteSpace($existing)) { return }
    $now = (Get-GitHubResidentDispatchUtcNow).ToString('o')
    $queue = Update-GitHubResidentDispatchQueueItemFields -Queue $queue -JobId $JobId -ContentSha256 $ContentSha256 -Set @{
        execution_attempt_started_at       = $now
        still_running_heartbeat_attempt_at = ''
    }
    Save-GitHubResidentDispatchQueue -RepoRoot $RepoRoot -Queue $queue
}

function Send-GitHubResidentDispatchStillRunningNotice {
    <#
      Format v1, composed here. The lifecycle sender's Kind set has no Still-running
      headline, and that sender is unchanged so existing notices stay as they are.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$RepoRoot,
        [Parameter(Mandatory = $true)][string]$JobId,
        [Parameter(Mandatory = $true)][string]$ElapsedText
    )
    $noticeCommon = Join-Path $script:GitHubResidentDispatchScriptDir 'ApprovalGateCommon.ps1'
    if (-not (Get-Command Get-NotificationEmoji -ErrorAction SilentlyContinue) -and (Test-Path -LiteralPath $noticeCommon)) {
        . $noticeCommon
    }
    if (-not (Get-Command Get-NotificationEmoji -ErrorAction SilentlyContinue)) {
        return [pscustomobject]@{ Ok = $false; Sent = $false; Reason = 'NOTICE_HELPER_MISSING' }
    }
    $emoji = Get-NotificationEmoji 'yellow'
    $dash = Get-NotificationEmDash
    $proj = Get-ServedRepoProjectIdentity -RepoRoot $RepoRoot
    $clock = Get-NotificationJstClockLine
    $text = (@(
            ('{0} Still running {1} {2}' -f $emoji, $dash, $JobId),
            ('Project: {0}' -f $proj),
            ('Elapsed: {0}' -f $ElapsedText),
            'Next: No action needed.',
            $clock
        ) -join "`n")
    $capture = Join-Path (Get-GitHubResidentDispatchDir -RepoRoot $RepoRoot) ('still-running-{0}.capture.json' -f $JobId)
    $dry = Test-GitHubResidentDispatchLifecycleNotifyDryRun
    $capObj = [ordered]@{
        kind     = 'STILL_RUNNING'
        job_id   = $JobId
        text     = $text
        keyboard = $null
    }
    $utf8 = New-Object System.Text.UTF8Encoding $false
    $capDir = Split-Path -Parent $capture
    if (-not (Test-Path -LiteralPath $capDir)) { New-Item -ItemType Directory -Force -Path $capDir | Out-Null }
    [System.IO.File]::WriteAllText($capture, (($capObj | ConvertTo-Json -Depth 5) + "`n"), $utf8)
    if ($dry) {
        return [pscustomobject]@{ Ok = $true; Sent = $true; Reason = 'DRY_RUN_CAPTURED'; CapturePath = $capture }
    }
    $token = ''
    $chat = ''
    try {
        if (Get-Command Get-PipelineEnvValue -ErrorAction SilentlyContinue) {
            $token = [string](Get-PipelineEnvValue -Name 'TELEGRAM_BOT_TOKEN')
            $chat = [string](Get-PipelineEnvValue -Name 'TELEGRAM_CHAT_ID')
        }
    }
    catch { $token = ''; $chat = '' }
    if ([string]::IsNullOrWhiteSpace($token) -or [string]::IsNullOrWhiteSpace($chat)) {
        return [pscustomobject]@{ Ok = $false; Sent = $false; Reason = 'MISSING_TELEGRAM_ENV'; CapturePath = $capture }
    }
    if (-not (Get-Command Invoke-TelegramApiJson -ErrorAction SilentlyContinue)) {
        return [pscustomobject]@{ Ok = $false; Sent = $false; Reason = 'SEND_HELPER_MISSING'; CapturePath = $capture }
    }
    $payload = @{
        chat_id                  = $chat
        text                     = $text
        disable_web_page_preview = $true
    }
    $r = Invoke-TelegramApiJson -Token $token -Method 'sendMessage' -Payload $payload
    $apiOk = $false
    if ($null -ne $r -and $null -ne $r.PSObject.Properties['ok']) { $apiOk = [bool]$r.ok }
    if (-not $apiOk) {
        return [pscustomobject]@{ Ok = $false; Sent = $false; Reason = 'SEND_FAILED'; CapturePath = $capture }
    }
    return [pscustomobject]@{ Ok = $true; Sent = $true; Reason = 'SENT'; CapturePath = $capture }
}

function Invoke-GitHubResidentDispatchStillRunningHeartbeat {
    <#
      One watch-cycle attempt. Records the attempt time before the send so a
      failure cannot retry until the next interval. Does not change job status.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$RepoRoot,
        [Parameter(Mandatory = $true)][string]$JobId,
        [Parameter(Mandatory = $true)][string]$ContentSha256
    )
    $queue = Read-GitHubResidentDispatchQueue -RepoRoot $RepoRoot
    $item = Find-GitHubResidentDispatchQueueItem -Queue $queue -JobId $JobId -ContentSha256 $ContentSha256
    if ($null -eq $item) { return }
    $startedAt = [string](Get-GitHubResidentDispatchProp $item 'execution_attempt_started_at' '')
    $lastAt = [string](Get-GitHubResidentDispatchProp $item 'still_running_heartbeat_attempt_at' '')
    $decision = Test-GitHubResidentDispatchStillRunningHeartbeatDue -ExecutionStartedAt $startedAt `
        -LastHeartbeatAttemptAt $lastAt -NowUtc (Get-GitHubResidentDispatchUtcNow) -JobState 'executing'
    if (-not [bool]$decision.Due) { return }
    $attemptAt = (Get-GitHubResidentDispatchUtcNow).ToString('o')
    $queue = Update-GitHubResidentDispatchQueueItemFields -Queue $queue -JobId $JobId -ContentSha256 $ContentSha256 -Set @{
        still_running_heartbeat_attempt_at = $attemptAt
    }
    Save-GitHubResidentDispatchQueue -RepoRoot $RepoRoot -Queue $queue
    $notice = $null
    try {
        $notice = Send-GitHubResidentDispatchStillRunningNotice -RepoRoot $RepoRoot -JobId $JobId `
            -ElapsedText ([string]$decision.ElapsedText)
    }
    catch {
        $notice = [pscustomobject]@{ Sent = $false; Reason = 'SEND_THREW' }
    }
    if ($null -ne $notice -and [bool]$notice.Sent) {
        Write-GitHubResidentDispatchLog -RepoRoot $RepoRoot -Message (
            'STILL_RUNNING_NOTIFY job={0} elapsed={1}' -f $JobId, [string]$decision.ElapsedText)
    }
    else {
        Write-GitHubResidentDispatchLog -RepoRoot $RepoRoot -Message (
            'STILL_RUNNING_NOTIFY_FAILED job={0}' -f $JobId)
    }
}

function Get-GitHubResidentDispatchSyncIneligibleStampPath {
    param(
        [Parameter(Mandatory = $true)][string]$RepoRoot,
        [Parameter(Mandatory = $true)][string]$ContentSha256
    )
    $sha = ([string]$ContentSha256).Trim().ToLowerInvariant()
    $dir = Join-Path (Get-GitHubResidentDispatchDir -RepoRoot $RepoRoot) 'sync-ineligible'
    if (-not (Test-Path -LiteralPath $dir)) {
        New-Item -ItemType Directory -Force -Path $dir | Out-Null
    }
    return (Join-Path $dir ("{0}.stamp" -f $sha))
}

function Test-GitHubResidentDispatchSyncIneligibleAlreadyLogged {
    param(
        [Parameter(Mandatory = $true)][string]$RepoRoot,
        [Parameter(Mandatory = $true)][string]$ContentSha256
    )
    $p = Get-GitHubResidentDispatchSyncIneligibleStampPath -RepoRoot $RepoRoot -ContentSha256 $ContentSha256
    return (Test-Path -LiteralPath $p)
}

function Set-GitHubResidentDispatchSyncIneligibleLogged {
    param(
        [Parameter(Mandatory = $true)][string]$RepoRoot,
        [Parameter(Mandatory = $true)][string]$ContentSha256,
        [string]$JobId = '',
        [string]$Reason = ''
    )
    $p = Get-GitHubResidentDispatchSyncIneligibleStampPath -RepoRoot $RepoRoot -ContentSha256 $ContentSha256
    $line = ('{0}|job={1}|reason={2}' -f (Get-Date).ToUniversalTime().ToString('o'), $JobId, $Reason)
    Set-Content -LiteralPath $p -Value $line -Encoding utf8
    return $p
}

function Test-GitHubResidentDispatchJobWasSelected {
    <#
      DISPATCH-090 Section 2: a refusal notice is only for a paper never taken up.
      Was-selected signals, read at the sync verdict:
      - dispatcher state selected_job_id (in flight)
      - queue item status selected or parked
      - intake record lifecycle, which is written only after the job is taken up
    #>
    param(
        [Parameter(Mandatory = $true)][string]$RepoRoot,
        [Parameter(Mandatory = $true)][string]$JobId
    )
    $state = Read-GitHubResidentDispatchState -RepoRoot $RepoRoot
    if ([string](Get-GitHubResidentDispatchProp $state 'selected_job_id' '') -ceq $JobId) { return $true }
    $queue = Read-GitHubResidentDispatchQueue -RepoRoot $RepoRoot
    if ($null -ne $queue -and $null -ne $queue.items) {
        foreach ($it in @($queue.items)) {
            if ([string]$it.job_id -cne $JobId) { continue }
            $st = [string]$it.status
            if ($st -eq 'selected' -or $st -eq 'parked') { return $true }
        }
    }
    if (Get-Command Read-JobIntakeJobRecord -ErrorAction SilentlyContinue) {
        $rec = Read-JobIntakeJobRecord -RepoRoot $RepoRoot -JobId $JobId
        if ($null -ne $rec) {
            $life = ''
            if (Get-Command Get-JobIntakeRecProp -ErrorAction SilentlyContinue) {
                $life = [string](Get-JobIntakeRecProp $rec 'lifecycle')
            }
            elseif ($null -ne $rec.PSObject.Properties['lifecycle']) {
                $life = [string]$rec.lifecycle
            }
            if (-not [string]::IsNullOrWhiteSpace($life)) { return $true }
        }
    }
    return $false
}

function Write-GitHubResidentDispatchSyncIneligibleOnce {
    <#
      DISPATCH-029 Change 6: one SYNC_INELIGIBLE line per unique paper blob (content SHA).
      Terminal for enqueue when Eligible=false (MALFORMED_FRONT_MATTER, missing/invalid
      required fields, BAD_*, JOB_ID_*, UNSUPPORTED_*, etc.).
    #>
    param(
        [Parameter(Mandatory = $true)][string]$RepoRoot,
        [Parameter(Mandatory = $true)][string]$JobId,
        [Parameter(Mandatory = $true)][string]$ContentSha256,
        [Parameter(Mandatory = $true)][string]$Reason
    )
    $sha = ([string]$ContentSha256).Trim().ToLowerInvariant()
    if ([string]::IsNullOrWhiteSpace($sha)) { return $false }
    if (Test-GitHubResidentDispatchSyncIneligibleAlreadyLogged -RepoRoot $RepoRoot -ContentSha256 $sha) {
        return $false
    }
    $short = $sha
    if ($short.Length -gt 8) { $short = $short.Substring(0, 8) }
    Write-GitHubResidentDispatchLog -RepoRoot $RepoRoot -Message (
        ('SYNC_INELIGIBLE job={0} reason={1} sha={2}' -f $JobId, $Reason, $short))
    [void](Set-GitHubResidentDispatchSyncIneligibleLogged -RepoRoot $RepoRoot -ContentSha256 $sha `
            -JobId $JobId -Reason $Reason)
    return $true
}

function Send-GitHubResidentDispatchSyncIneligibleNotice {
    <#
      DISPATCH-089 Section B: one Blocked notice per paper blob.
      Dedup is the existing sync-ineligible stamp, keyed by the paper content SHA.
      The stamp survives a dispatcher restart. A changed paper has a new SHA and
      notifies again. The SYNC_FF fingerprint file stores only the latest sync-ff
      blockage and cannot key one notice per paper version.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$RepoRoot,
        [Parameter(Mandatory = $true)][string]$JobId,
        [Parameter(Mandatory = $true)][string]$ContentSha256,
        [Parameter(Mandatory = $true)][string]$Reason
    )
    $sha = ([string]$ContentSha256).Trim().ToLowerInvariant()
    $short = $sha
    if ($short.Length -gt 8) { $short = $short.Substring(0, 8) }
    $detailText = ('[SYNC_INELIGIBLE] {0}' -f $Reason) + "`n" + ('Key: {0}' -f $short)
    $capture = Join-Path (Get-GitHubResidentDispatchDir -RepoRoot $RepoRoot) ('sync-ineligible-notice-' + $short + '.capture.json')
    $hereCommon = Split-Path -Parent $PSCommandPath
    if ([string]::IsNullOrWhiteSpace($hereCommon)) { $hereCommon = (Get-Location).Path }
    $sendPs1 = Join-Path $hereCommon 'Send-TelegramLifecycleNotification.ps1'
    $dry = Test-GitHubResidentDispatchLifecycleNotifyDryRun
    $sent = $false
    $sendReason = 'SKIPPED_NO_SENDER'
    if (Test-Path -LiteralPath $sendPs1) {
        $arg = @(
            '-NoProfile', '-ExecutionPolicy', 'Bypass',
            '-File', $sendPs1,
            '-Kind', 'BLOCKED',
            '-JobId', $JobId,
            '-Detail', $detailText,
            '-RepoRoot', $RepoRoot,
            '-CapturePath', $capture
        )
        if ($dry) { $arg += '-DryRun' }
        $prevEap = $ErrorActionPreference
        $ErrorActionPreference = 'Continue'
        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = 'C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe'
        $psi.Arguments = (Format-GitHubResidentDispatchProcessArguments -ArgList $arg)
        $psi.UseShellExecute = $false
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError = $true
        $psi.CreateNoWindow = $true
        $proc = New-Object System.Diagnostics.Process
        $proc.StartInfo = $psi
        [void]$proc.Start()
        $null = $proc.StandardOutput.ReadToEnd()
        $null = $proc.StandardError.ReadToEnd()
        [void]$proc.WaitForExit()
        $code = [int]$proc.ExitCode
        $ErrorActionPreference = $prevEap
        if ($code -eq 0) {
            $sent = $true
            $sendReason = $(if ($dry) { 'DRY_RUN_CAPTURED' } else { 'SENT' })
        }
        else {
            $sendReason = 'SEND_FAILED_' + $code
        }
    }
    Write-GitHubResidentDispatchLog -RepoRoot $RepoRoot -Message (
        ('SYNC_INELIGIBLE_NOTIFY job={0} reason={1} key={2} send={3}' -f $JobId, $Reason, $short, $sendReason))
    return [pscustomobject]@{
        Ok = $true; Reason = $sendReason; Sent = $sent; CapturePath = $capture; Key = $short
    }
}

function Close-GitHubResidentDispatchExecutionGateMessages {
    <#
      DISPATCH-029 Change 5: best-effort close of execution-gate Telegram messages.
      Uses existing cleared flags only (additive). Never throws; never reverts trusted
      gate/approval decision fields on edit failure.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$RepoRoot,
        [Parameter(Mandatory = $true)][string]$JobId,
        [Parameter(Mandatory = $true)][ValidateSet('approved', 'rejected', 'superseded', 'expired', 'invalid')][string]$StatusKind
    )
    $closed = 0
    $failed = 0
    try {
        if (-not (Get-Command Read-ApprovalState -ErrorAction SilentlyContinue)) {
            $appr = Join-Path $script:GitHubResidentDispatchScriptDir 'ApprovalGateCommon.ps1'
            if (Test-Path -LiteralPath $appr) { . $appr }
        }
        if (-not (Get-Command Read-ApprovalState -ErrorAction SilentlyContinue)) {
            return [pscustomobject]@{ Ok = $true; Reason = 'APPROVAL_COMMON_MISSING'; Closed = 0; Failed = 0 }
        }
        if (-not (Get-Command Disable-TelegramApprovalMessageKeyboard -ErrorAction SilentlyContinue)) {
            return [pscustomobject]@{ Ok = $true; Reason = 'DISABLE_HELPER_MISSING'; Closed = 0; Failed = 0 }
        }
        $statePath = Get-ApprovalStatePath $RepoRoot
        if (-not (Test-Path -LiteralPath $statePath)) {
            return [pscustomobject]@{ Ok = $true; Reason = 'NO_STATE'; Closed = 0; Failed = 0 }
        }
        $st = Read-ApprovalState $statePath
        if (-not $st.jobs.ContainsKey($JobId)) {
            return [pscustomobject]@{ Ok = $true; Reason = 'NO_JOB'; Closed = 0; Failed = 0 }
        }
        $job = $st.jobs[$JobId]
        $msgs = @(Get-JobTelegramMessageList $job)
        if ($msgs.Count -eq 0) {
            return [pscustomobject]@{ Ok = $true; Reason = 'NO_MESSAGES'; Closed = 0; Failed = 0 }
        }
        $dry = (Test-GitHubResidentDispatchLifecycleNotifyDryRun) `
            -or ([string]$env:RESIDENT_DISPATCH_EXEC_GATE_NOTIFY_DRY_RUN -eq '1') `
            -or ([string]$env:RESIDENT_DISPATCH_LIFECYCLE_NOTIFY_DRY_RUN -eq '1')
        $token = ''
        $chatId = ''
        if (-not $dry) {
            try {
                if (Get-Command Get-PipelineEnvValue -ErrorAction SilentlyContinue) {
                    $token = [string](Get-PipelineEnvValue -Name 'TELEGRAM_BOT_TOKEN')
                    $chatId = [string](Get-PipelineEnvValue -Name 'TELEGRAM_CHAT_ID')
                }
                elseif (Get-Command Get-PipelineEnv -ErrorAction SilentlyContinue) {
                    $token = [string](Get-PipelineEnv 'TELEGRAM_BOT_TOKEN')
                    $chatId = [string](Get-PipelineEnv 'TELEGRAM_CHAT_ID')
                }
            } catch { $token = ''; $chatId = '' }
            if ([string]::IsNullOrWhiteSpace($token) -or [string]::IsNullOrWhiteSpace($chatId)) {
                return [pscustomobject]@{ Ok = $true; Reason = 'NO_TELEGRAM_CREDS'; Closed = 0; Failed = 0 }
            }
        }
        $statusLine = Get-ApprovalUxStatusLine $StatusKind
        $updated = New-Object System.Collections.Generic.List[object]
        foreach ($m in $msgs) {
            $entry = @{
                message_id = [string]$m.message_id
                token      = [string]$m.token
                cleared    = [bool]$m.cleared
                note       = [string]$m.note
            }
            if ([bool]$entry.cleared) {
                [void]$updated.Add($entry)
                continue
            }
            $mid = [string]$entry.message_id
            if ([string]::IsNullOrWhiteSpace($mid)) {
                [void]$updated.Add($entry)
                continue
            }
            $okEdit = $false
            if ($dry) {
                $okEdit = $true
            }
            else {
                $ux = Disable-TelegramApprovalMessageKeyboard -BotToken $token -ChatId $chatId `
                    -MessageId $mid -JobId $JobId -StatusKind $StatusKind -OldText ''
                $okEdit = [bool]$ux.Ok
            }
            if ($okEdit) {
                $entry.cleared = $true
                $entry.note = ('closed:{0}' -f $StatusKind)
                $closed++
            }
            else {
                $failed++
            }
            [void]$updated.Add($entry)
        }
        if ($closed -gt 0) {
            if (Get-Command Set-ApprovalJob -ErrorAction SilentlyContinue) {
                Set-ApprovalJob -State $st -JobId $JobId -Fields @{ telegram_messages = @($updated.ToArray()) }
            }
            else {
                $st.jobs[$JobId]['telegram_messages'] = @($updated.ToArray())
            }
            try { Save-ApprovalState $statePath $st } catch { }
        }
        $cap = Join-Path (Get-GitHubResidentDispatchDir -RepoRoot $RepoRoot) (
            'exec-gate-msg-close-{0}.capture.json' -f $JobId)
        $capObj = [ordered]@{
            ok            = $true
            method        = 'editMessageText'
            reply_markup  = @{ inline_keyboard = @() }
            text_status   = $statusLine
            status_kind   = $StatusKind
            closed        = $closed
            failed        = $failed
            dry_run       = [bool]$dry
            message_ids   = @($updated | ForEach-Object { [string]$_.message_id })
        }
        try { ($capObj | ConvertTo-Json -Depth 6) | Set-Content -LiteralPath $cap -Encoding utf8 } catch { }
        Write-GitHubResidentDispatchLog -RepoRoot $RepoRoot -Message (
            ("EXEC_GATE_MSG_CLOSE job={0} kind={1} closed={2} failed={3} status={4}" -f `
                $JobId, $StatusKind, $closed, $failed, $statusLine))
        return [pscustomobject]@{
            Ok = $true; Reason = $(if ($dry) { 'DRY_LOCAL_CLEARED' } else { 'DONE' })
            Closed = $closed; Failed = $failed; CapturePath = $cap; StatusLine = $statusLine
        }
    }
    catch {
        Write-GitHubResidentDispatchLog -RepoRoot $RepoRoot -Message (
            ("EXEC_GATE_MSG_CLOSE job={0} kind={1} error={2}" -f $JobId, $StatusKind, $_.Exception.Message))
        return [pscustomobject]@{ Ok = $true; Reason = 'BEST_EFFORT_ERROR'; Closed = $closed; Failed = $failed }
    }
}

function Test-GitHubResidentDispatchImmediateCycleStopReason {
    <#
      DISPATCH-028: reasons that remain immediate (exit Watch), not cycle-isolated.
    #>
    param([string]$Reason)
    if ([string]::IsNullOrWhiteSpace($Reason)) { return $false }
    return [bool]($Reason -match 'REF_REWIND|HASH_DRIFT|FOREIGN|TRUST_|OWNERSHIP|START_INTENT|REPO_IDENTITY|BINDING_')
}

function Get-GitHubResidentDispatchSyncFfBlockPath {
    param([Parameter(Mandatory = $true)][string]$RepoRoot)
    return (Join-Path (Get-GitHubResidentDispatchDir -RepoRoot $RepoRoot) 'sync-ff-block.json')
}

function Get-GitHubResidentDispatchSyncFfNotifyPath {
    param([Parameter(Mandatory = $true)][string]$RepoRoot)
    return (Join-Path (Get-GitHubResidentDispatchDir -RepoRoot $RepoRoot) 'sync-ff-notify.json')
}

function Clear-GitHubResidentDispatchSyncFfBlockageState {
    param([Parameter(Mandatory = $true)][string]$RepoRoot)
    foreach ($p in @(
            (Get-GitHubResidentDispatchSyncFfBlockPath -RepoRoot $RepoRoot),
            (Get-GitHubResidentDispatchSyncFfNotifyPath -RepoRoot $RepoRoot)
        )) {
        if (Test-Path -LiteralPath $p) {
            Remove-Item -LiteralPath $p -Force -ErrorAction SilentlyContinue
        }
    }
}

function Get-GitHubResidentDispatchSyncFfFingerprint {
    param(
        [Parameter(Mandatory = $true)][string]$Reason,
        [string[]]$Paths = @()
    )
    $sorted = @($Paths | ForEach-Object { (Normalize-GitHubResidentDispatchRelPath $_).ToLowerInvariant() } |
            Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | Sort-Object -Unique)
    $payload = ($Reason + '|' + ($sorted -join ';'))
    return (Get-GitHubResidentDispatchSha256HexFromBytes -Bytes ([Text.Encoding]::UTF8.GetBytes($payload)))
}

function Save-GitHubResidentDispatchSyncFfBlock {
    param(
        [Parameter(Mandatory = $true)][string]$RepoRoot,
        [Parameter(Mandatory = $true)][string]$Reason,
        [string[]]$Paths = @(),
        [string]$Detail = '',
        [string]$FromSha = '',
        [string]$ToSha = ''
    )
    $path = Get-GitHubResidentDispatchSyncFfBlockPath -RepoRoot $RepoRoot
    $obj = [ordered]@{
        schema_version = 1
        reason         = $Reason
        paths          = @($Paths)
        detail         = $Detail
        from_sha       = $FromSha
        to_sha         = $ToSha
        blocked_at     = (Get-GitHubResidentDispatchUtcNow).ToString('o')
    }
    $utf8 = New-Object System.Text.UTF8Encoding $false
    [System.IO.File]::WriteAllText($path, (($obj | ConvertTo-Json -Depth 6) + "`n"), $utf8)
    return $path
}

function Send-GitHubResidentDispatchSyncFfNotice {
    <#
      DISPATCH-007: one Telegram notice per distinct blockage fingerprint
      (reason + sorted path set). Unchanged fingerprint skips; DryRun/capture in fixtures.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$RepoRoot,
        [Parameter(Mandatory = $true)][string]$Reason,
        [string[]]$Paths = @(),
        [string]$Detail = ''
    )
    $fp = Get-GitHubResidentDispatchSyncFfFingerprint -Reason $Reason -Paths $Paths
    $notifyPath = Get-GitHubResidentDispatchSyncFfNotifyPath -RepoRoot $RepoRoot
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

    $capPaths = @($Paths | Select-Object -First 8)
    $more = [Math]::Max(0, @($Paths).Count - $capPaths.Count)
    if (@($Paths).Count -eq 0) {
        $pathLine = $(if ([string]::IsNullOrWhiteSpace($Detail)) { 'Sync fast-forward blocked.' } else { $Detail })
    }
    else {
        $pathLine = 'Sync FF blocked paths: ' + ($capPaths -join ', ')
        if ($more -gt 0) { $pathLine = $pathLine + (' (+{0} more)' -f $more) }
    }
    $detailText = ('[{0}] {1}' -f $Reason, $pathLine)

    $capture = Join-Path (Get-GitHubResidentDispatchDir -RepoRoot $RepoRoot) 'sync-ff-notice.capture.json'
    $hereCommon = Split-Path -Parent $PSCommandPath
    if ([string]::IsNullOrWhiteSpace($hereCommon)) { $hereCommon = (Get-Location).Path }
    $sendPs1 = Join-Path $hereCommon 'Send-TelegramLifecycleNotification.ps1'

    $dry = $false
    if ($script:GitHubResidentDispatchSyncFfNotifyDryRun -eq $true) { $dry = $true }
    if ([string]$env:RESIDENT_DISPATCH_SYNC_FF_NOTIFY_DRY_RUN -eq '1') { $dry = $true }
    # Fixtures that already dry-run selection notices also dry-run sync-ff notices.
    if ($script:GitHubResidentDispatchSelectionNotifyDryRun -eq $true) { $dry = $true }
    if ([string]$env:RESIDENT_DISPATCH_SELECTION_NOTIFY_DRY_RUN -eq '1') { $dry = $true }

    $sent = $false
    $sendReason = 'SKIPPED_NO_SENDER'
    if (Test-Path -LiteralPath $sendPs1) {
        $arg = @(
            '-NoProfile', '-ExecutionPolicy', 'Bypass',
            '-File', $sendPs1,
            '-Kind', 'BLOCKED',
            '-JobId', 'DISPATCH-SYNC-FF',
            '-Detail', $detailText,
            '-RepoRoot', $RepoRoot,
            '-CapturePath', $capture
        )
        if ($dry) { $arg += '-DryRun' }
        $prevEap = $ErrorActionPreference
        $ErrorActionPreference = 'Continue'
        $null = & 'C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe' @arg 2>&1
        $code = [int]$LASTEXITCODE
        $ErrorActionPreference = $prevEap
        if ($code -eq 0) {
            $sent = $true
            $sendReason = $(if ($dry) { 'DRY_RUN_CAPTURED' } else { 'SENT' })
        }
        else {
            $sendReason = 'SEND_FAILED_' + $code
        }
    }

    $utf8 = New-Object System.Text.UTF8Encoding $false
    $rec = [ordered]@{
        fingerprint = $fp
        reason      = $Reason
        paths       = @($Paths)
        notified_at = (Get-GitHubResidentDispatchUtcNow).ToString('o')
        send_reason = $sendReason
        capture     = $capture
    }
    [System.IO.File]::WriteAllText($notifyPath, (($rec | ConvertTo-Json -Depth 5) + "`n"), $utf8)
    Write-GitHubResidentDispatchLog -RepoRoot $RepoRoot -Message (
        ("SYNC_FF_NOTIFY reason={0} send={1} fp={2}" -f $Reason, $sendReason, $fp.Substring(0, [Math]::Min(8, $fp.Length))))
    return [pscustomobject]@{
        Ok = $true; Reason = $sendReason; Fingerprint = $fp; Sent = $sent; CapturePath = $capture
    }
}

function Get-GitHubResidentDispatchPorcelainEntries {
    <#
      Porcelain v1 entries with XY status codes. Paths normalized to repo-relative '/'.
    #>
    param([Parameter(Mandatory = $true)][string]$RepoRoot)
    $safe = $RepoRoot -replace '\\', '/'
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    $o = & git -c "safe.directory=$safe" -C $RepoRoot status --porcelain=v1 -uall 2>&1
    $c = $LASTEXITCODE
    $ErrorActionPreference = $prev
    if ($c -ne 0) {
        $detail = (($o | ForEach-Object { "$_" }) -join "`n").Trim()
        return [pscustomobject]@{ Ok = $false; Reason = 'GIT_STATUS_FAILED'; Entries = @(); Detail = $detail }
    }
    $list = New-Object System.Collections.Generic.List[object]
    foreach ($line in @($o)) {
        $s = [string]$line
        if ([string]::IsNullOrWhiteSpace($s) -or $s.Length -lt 4) { continue }
        $xy = $s.Substring(0, 2)
        $rest = $s.Substring(3)
        $path = ''
        if ($rest -match '\s+->\s+') {
            $parts = $rest -split '\s+->\s+', 2
            $path = Normalize-GitHubResidentDispatchRelPath ($parts[-1].Trim().Trim('"'))
        }
        else {
            $path = Normalize-GitHubResidentDispatchRelPath ($rest.Trim().Trim('"'))
        }
        if ([string]::IsNullOrWhiteSpace($path)) { continue }
        [void]$list.Add([pscustomobject]@{
                XY   = $xy
                Path = $path
                Untracked = ($xy -eq '??')
            })
    }
    return [pscustomobject]@{ Ok = $true; Reason = ''; Entries = @($list.ToArray()); Detail = '' }
}

function Test-GitHubResidentDispatchPathRawBytesMatchTipBlob {
    <#
      DISPATCH-007: raw-byte identity between a worktree file and <TipSha>:<RelPath>.
      Uses Get-GitHubResidentDispatchGitBlobBytes (Process BaseStream) + ReadAllBytes.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$RepoRoot,
        [Parameter(Mandatory = $true)][string]$TipSha,
        [Parameter(Mandatory = $true)][string]$RelPath
    )
    $rel = Normalize-GitHubResidentDispatchRelPath $RelPath
    if ([string]::IsNullOrWhiteSpace($rel)) {
        return [pscustomobject]@{ Ok = $false; Match = $false; Reason = 'EMPTY_PATH' }
    }
    $full = Join-Path $RepoRoot ($rel -replace '/', '\')
    if (-not (Test-Path -LiteralPath $full)) {
        return [pscustomobject]@{ Ok = $false; Match = $false; Reason = 'FILE_MISSING' }
    }
    $spec = $TipSha + ':' + ($rel -replace '\\', '/')
    $blob = Get-GitHubResidentDispatchGitBlobBytes -RepoRoot $RepoRoot -Spec $spec
    if (-not [bool]$blob.Ok) {
        return [pscustomobject]@{ Ok = $true; Match = $false; Reason = 'PATH_ABSENT_AT_TIP' }
    }
    try {
        $disk = [IO.File]::ReadAllBytes($full)
    }
    catch {
        return [pscustomobject]@{ Ok = $false; Match = $false; Reason = 'DISK_READ_FAILED' }
    }
    $diskSha = Get-GitHubResidentDispatchSha256HexFromBytes -Bytes $disk
    $tipShaFile = Get-GitHubResidentDispatchSha256HexFromBytes -Bytes ([byte[]]$blob.Bytes)
    $match = ($diskSha -eq $tipShaFile)
    return [pscustomobject]@{
        Ok = $true; Match = $match; Reason = $(if ($match) { 'RAW_BYTES_MATCH' } else { 'RAW_BYTES_MISMATCH' })
        DiskSha256 = $diskSha; TipSha256 = $tipShaFile
    }
}

function Get-GitHubResidentDispatchLiveReadyOwnedPaths {
    <#
      DISPATCH-082: paths a live READY still awaiting finalization lists.
      Sync fast-forward must not treat them as FOREIGN_DIRT and must not
      rewrite their bytes. The dispatcher loads JobIntake before this file.
    #>
    param([Parameter(Mandatory = $true)][string]$RepoRoot)
    $owned = New-Object System.Collections.Generic.List[string]
    $seen = @{}
    $add = {
        param([string]$Rel)
        $n = Normalize-GitHubResidentDispatchRelPath ([string]$Rel)
        if ([string]::IsNullOrWhiteSpace($n)) { return }
        $k = $n.ToLowerInvariant()
        if ($seen.ContainsKey($k)) { return }
        $seen[$k] = $true
        [void]$owned.Add($n)
    }
    if (-not (Get-Command Get-JobIntakeRoot -ErrorAction SilentlyContinue)) { return @() }
    if (-not (Get-Command Read-JobIntakeJsonFile -ErrorAction SilentlyContinue)) { return @() }
    $jobsDir = Join-Path (Get-JobIntakeRoot -RepoRoot $RepoRoot) 'jobs'
    if (-not (Test-Path -LiteralPath $jobsDir)) { return @() }
    foreach ($file in @(Get-ChildItem -LiteralPath $jobsDir -Filter '*.json' -File -ErrorAction SilentlyContinue)) {
        $rec = Read-JobIntakeJsonFile -Path $file.FullName
        if ($null -eq $rec) { continue }
        $life = [string](Get-GitHubResidentDispatchProp $rec 'lifecycle' '')
        if ($life -ne 'AWAITING_PUBLICATION_DECISION' -and $life -ne 'FINALIZING') { continue }
        $done = Get-GitHubResidentDispatchProp $rec 'post_approval_runner_done' $false
        if ($done -eq $true -or [string]$done -eq 'True' -or [string]$done -eq 'true') { continue }
        & $add ([string](Get-GitHubResidentDispatchProp $rec 'post_approval_report_rel' ''))
        foreach ($key in @('changed_paths', 'allow_paths', 'approval_finalize_allow_paths')) {
            $raw = Get-GitHubResidentDispatchProp $rec $key $null
            foreach ($one in @($raw)) {
                if ($null -eq $one) { continue }
                & $add ([string]$one)
            }
        }
        $jobId = [string](Get-GitHubResidentDispatchProp $rec 'job_id' '')
        if (-not [string]::IsNullOrWhiteSpace($jobId) -and
            (Get-Command Get-GitHubResidentDispatchParkedReadyAllowTokens -ErrorAction SilentlyContinue)) {
            foreach ($tok in @(Get-GitHubResidentDispatchParkedReadyAllowTokens -RepoRoot $RepoRoot -JobId $jobId)) {
                & $add ([string]$tok)
            }
        }
    }
    return @($owned.ToArray())
}

function Invoke-GitHubResidentDispatchSyncFastForward {
    <#
      DISPATCH-007: after Sync, before Select — advance the served clone to origin/main
      when idle and safe. Never advances under a selected/parked job or live child.
    #>
    param([Parameter(Mandatory = $true)][string]$RepoRoot)

    function Complete-SyncFfBlockage {
        param(
            [string]$Root, [string]$Reason, [string[]]$Paths = @(),
            [string]$Detail = '', [string]$FromSha = '', [string]$ToSha = ''
        )
        $sorted = @($Paths | ForEach-Object { Normalize-GitHubResidentDispatchRelPath $_ } |
                Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | Sort-Object -Unique)
        Write-GitHubResidentDispatchLog -RepoRoot $Root -Message (
            ("SYNC_FF_BLOCK reason={0} paths={1} from={2} to={3}" -f `
                    $Reason, ($sorted -join ','), $FromSha, $ToSha))
        [void](Save-GitHubResidentDispatchSyncFfBlock -RepoRoot $Root -Reason $Reason `
                -Paths $sorted -Detail $Detail -FromSha $FromSha -ToSha $ToSha)
        $notify = Send-GitHubResidentDispatchSyncFfNotice -RepoRoot $Root -Reason $Reason `
            -Paths $sorted -Detail $Detail
        return [pscustomobject]@{
            Ok = $true; Advanced = $false; Reason = $Reason; Paths = $sorted
            FromSha = $FromSha; ToSha = $ToSha; Notify = $notify
        }
    }

    $state = Read-GitHubResidentDispatchState -RepoRoot $RepoRoot
    $selId = [string](Get-GitHubResidentDispatchProp $state 'selected_job_id' '')
    $childPid = 0
    try { $childPid = [int](Get-GitHubResidentDispatchProp $state 'selected_child_pid' 0) } catch { $childPid = 0 }
    $childAlive = ($childPid -gt 0 -and (Test-GitHubResidentDispatchProcessAlive -ProcessId $childPid))
    $queue = Read-GitHubResidentDispatchQueue -RepoRoot $RepoRoot
    $busyQ = $false
    foreach ($it in @($queue.items)) {
        $qs = [string](Get-GitHubResidentDispatchProp $it 'status' '')
        if ($qs -eq 'selected' -or $qs -eq 'parked') { $busyQ = $true; break }
    }
    if (-not [string]::IsNullOrWhiteSpace($selId) -or $childAlive -or $busyQ) {
        Write-GitHubResidentDispatchLog -RepoRoot $RepoRoot -Message (
            ("SYNC_FF_SKIP reason=PARKED_OR_IN_FLIGHT selected={0} child_alive={1} busy_queue={2}" -f `
                    $selId, $childAlive, $busyQ))
        return [pscustomobject]@{
            Ok = $true; Advanced = $false; Reason = 'PARKED_OR_IN_FLIGHT'
            Selected = $selId; ChildAlive = $childAlive; BusyQueue = $busyQ
        }
    }

    $branch = Invoke-GitHubResidentDispatchGit -RepoRoot $RepoRoot -GitArgs @('rev-parse', '--abbrev-ref', 'HEAD')
    $branchName = ''
    if ($branch.ExitCode -eq 0) { $branchName = [string]$branch.Text.Trim() }
    $servedLeaf = 'main'
    $originRef = [string]$script:GitHubResidentDispatchOriginRef
    if ($originRef -match '[\\/]([^\\/]+)$') { $servedLeaf = $Matches[1] }
    if ([string]::IsNullOrWhiteSpace($branchName) -or $branchName -eq 'HEAD' -or $branchName -cne $servedLeaf) {
        return (Complete-SyncFfBlockage -Root $RepoRoot -Reason 'WRONG_BRANCH' `
                -Detail ("branch={0} expected={1}" -f $branchName, $servedLeaf))
    }

    $tip = Get-GitHubResidentDispatchOriginTipSha -RepoRoot $RepoRoot
    if (-not $tip.Ok) {
        return (Complete-SyncFfBlockage -Root $RepoRoot -Reason 'TIP_RESOLVE_FAILED' -Detail ([string]$tip.Reason))
    }
    $head = Invoke-GitHubResidentDispatchGit -RepoRoot $RepoRoot -GitArgs @('rev-parse', 'HEAD')
    if ($head.ExitCode -ne 0 -or [string]::IsNullOrWhiteSpace($head.Text)) {
        return (Complete-SyncFfBlockage -Root $RepoRoot -Reason 'HEAD_RESOLVE_FAILED' -Detail ([string]$head.Text) `
                -ToSha $tip.Sha)
    }
    $headSha = $head.Text.Trim()
    $tipSha = $tip.Sha
    if ($headSha -eq $tipSha) {
        Clear-GitHubResidentDispatchSyncFfBlockageState -RepoRoot $RepoRoot
        return [pscustomobject]@{
            Ok = $true; Advanced = $false; Reason = 'ALREADY_CURRENT'
            FromSha = $headSha; ToSha = $tipSha
        }
    }

    $anc = Test-GitHubResidentDispatchRefAncestry -RepoRoot $RepoRoot -Ancestor $headSha -Descendant $tipSha
    if (-not [bool]$anc.Ok) {
        return (Complete-SyncFfBlockage -Root $RepoRoot -Reason 'DIVERGED' `
                -Detail ([string]$anc.Reason) -FromSha $headSha -ToSha $tipSha)
    }

    $porc = Get-GitHubResidentDispatchPorcelainEntries -RepoRoot $RepoRoot
    if (-not [bool]$porc.Ok) {
        return (Complete-SyncFfBlockage -Root $RepoRoot -Reason 'FOREIGN_DIRT' `
                -Detail ([string]$porc.Detail) -FromSha $headSha -ToSha $tipSha)
    }

    $removable = New-Object System.Collections.Generic.List[string]
    $blockPaths = New-Object System.Collections.Generic.List[string]
    $ownedReady = @{}
    foreach ($ownedPath in @(Get-GitHubResidentDispatchLiveReadyOwnedPaths -RepoRoot $RepoRoot)) {
        $ownedReady[((Normalize-GitHubResidentDispatchRelPath $ownedPath).ToLowerInvariant())] = $true
    }
    foreach ($ent in @($porc.Entries)) {
        $p = [string]$ent.Path
        $pn = (Normalize-GitHubResidentDispatchRelPath $p).ToLowerInvariant()
        # Served-clone bookkeeping (gitignored in production installs; fixtures may surface it).
        if ($pn -eq '.pipeline-local' -or $pn.StartsWith('.pipeline-local/')) { continue }
        # DISPATCH-082: a live READY's own deliverables stay on disk and do not block the advance.
        if ($ownedReady.ContainsKey($pn)) { continue }
        if ([bool]$ent.Untracked) {
            $cmp = Test-GitHubResidentDispatchPathRawBytesMatchTipBlob -RepoRoot $RepoRoot `
                -TipSha $tipSha -RelPath $p
            if ([bool]$cmp.Ok -and [bool]$cmp.Match) {
                [void]$removable.Add($p)
            }
            else {
                [void]$blockPaths.Add($p)
            }
        }
        else {
            [void]$blockPaths.Add($p)
        }
    }
    if ($blockPaths.Count -gt 0) {
        $reason = 'FOREIGN_DIRT'
        # Paper naming: mismatch at an incoming path is still a blockage (notice once).
        $onlyMismatch = ($blockPaths.Count -gt 0) -and ($removable.Count -eq 0) -and (
            @($porc.Entries | Where-Object { -not [bool]$_.Untracked }).Count -eq 0)
        if ($onlyMismatch) {
            $allMismatchAtTip = $true
            foreach ($bp in @($blockPaths)) {
                $c = Test-GitHubResidentDispatchPathRawBytesMatchTipBlob -RepoRoot $RepoRoot `
                    -TipSha $tipSha -RelPath $bp
                if (-not ([bool]$c.Ok -and [string]$c.Reason -eq 'RAW_BYTES_MISMATCH')) {
                    $allMismatchAtTip = $false
                    break
                }
            }
            if ($allMismatchAtTip) { $reason = 'PAPER_MISMATCH' }
        }
        return (Complete-SyncFfBlockage -Root $RepoRoot -Reason $reason `
                -Paths @($blockPaths.ToArray()) -FromSha $headSha -ToSha $tipSha)
    }

    foreach ($rp in @($removable)) {
        $full = Join-Path $RepoRoot ($rp -replace '/', '\')
        if (Test-Path -LiteralPath $full) {
            Remove-Item -LiteralPath $full -Force -ErrorAction SilentlyContinue
        }
    }

    $ff = Invoke-GitHubResidentDispatchGit -RepoRoot $RepoRoot -GitArgs @(
        'merge', '--ff-only', $tipSha
    )
    $headAfter = Invoke-GitHubResidentDispatchGit -RepoRoot $RepoRoot -GitArgs @('rev-parse', 'HEAD')
    $afterSha = ''
    if ($headAfter.ExitCode -eq 0) { $afterSha = $headAfter.Text.Trim() }
    if ($ff.ExitCode -ne 0 -or $afterSha -ne $tipSha) {
        return (Complete-SyncFfBlockage -Root $RepoRoot -Reason 'FF_REFUSED' `
                -Detail ([string]$ff.Text) -FromSha $headSha -ToSha $tipSha -Paths @())
    }

    Clear-GitHubResidentDispatchSyncFfBlockageState -RepoRoot $RepoRoot
    Write-GitHubResidentDispatchLog -RepoRoot $RepoRoot -Message (
        ("SYNC_FF_ADVANCED from={0} to={1}" -f $headSha, $tipSha))
    return [pscustomobject]@{
        Ok = $true; Advanced = $true; Reason = 'ADVANCED'
        FromSha = $headSha; ToSha = $tipSha
        RemovedMaterialized = @($removable.ToArray())
    }
}

# --- DISPATCH-052: shared terminal-outcome records ---
$script:GitHubResidentOutcomeTerminalLifecycles = @('COMPLETED', 'VERIFIED', 'FAILED', 'REJECTED', 'DISCARDED', 'SKIPPED')

function Get-GitHubResidentOutcomeRelDir {
    return 'control/job-outcomes'
}

function Test-GitHubResidentOutcomeJobIdSafe([string]$JobId) {
    return (-not [string]::IsNullOrWhiteSpace($JobId) -and $JobId -cmatch '^[A-Za-z0-9][A-Za-z0-9._-]*$')
}

function Get-GitHubResidentOutcomeRelPath([string]$JobId) {
    return ((Get-GitHubResidentOutcomeRelDir) + '/' + $JobId + '.json')
}

function Get-GitHubResidentOutcomeWorktreePath {
    param([Parameter(Mandatory = $true)][string]$RepoRoot, [Parameter(Mandatory = $true)][string]$JobId)
    return (Join-Path $RepoRoot ((Get-GitHubResidentOutcomeRelPath -JobId $JobId) -replace '/', '\'))
}

function ConvertFrom-GitHubResidentOutcomeText([string]$Text) {
    <#
      Ok only when the text parses and carries a 64-hex job_sha256.
    #>
    if ([string]::IsNullOrWhiteSpace($Text)) {
        return [pscustomobject]@{ Ok = $false; JobSha256 = '' }
    }
    try {
        $obj = $Text | ConvertFrom-Json
        if ($null -eq $obj -or $null -eq $obj.PSObject.Properties['job_sha256']) {
            return [pscustomobject]@{ Ok = $false; JobSha256 = '' }
        }
        $h = ([string]$obj.job_sha256).Trim().ToLowerInvariant()
        if ($h -notmatch '^[0-9a-f]{64}$') {
            return [pscustomobject]@{ Ok = $false; JobSha256 = '' }
        }
        return [pscustomobject]@{ Ok = $true; JobSha256 = $h }
    }
    catch {
        return [pscustomobject]@{ Ok = $false; JobSha256 = '' }
    }
}

function Get-GitHubResidentOutcomeTipIndex {
    <#
      Job ids with an outcome record in the tip tree. Any git failure => empty (offer).
    #>
    param([Parameter(Mandatory = $true)][string]$RepoRoot, [Parameter(Mandatory = $true)][string]$TipSha)
    $index = @{}
    $ls = Invoke-GitHubResidentDispatchGit -RepoRoot $RepoRoot -GitArgs @(
        'ls-tree', '--name-only', $TipSha, '--', ((Get-GitHubResidentOutcomeRelDir) + '/')
    )
    if ($ls.ExitCode -ne 0 -or [string]::IsNullOrWhiteSpace([string]$ls.Text)) { return $index }
    foreach ($line in @(([string]$ls.Text) -split '\r?\n')) {
        $n = ([string]$line).Trim() -replace '\\', '/'
        if ($n -notmatch '^control/job-outcomes/([^/]+)\.json$') { continue }
        $index[$Matches[1]] = $true
    }
    return $index
}

function Read-GitHubResidentOutcomeRecordAtRef {
    param(
        [Parameter(Mandatory = $true)][string]$RepoRoot,
        [Parameter(Mandatory = $true)][string]$Ref,
        [Parameter(Mandatory = $true)][string]$JobId
    )
    $show = Invoke-GitHubResidentDispatchGit -RepoRoot $RepoRoot -GitArgs @(
        'show', ($Ref + ':' + (Get-GitHubResidentOutcomeRelPath -JobId $JobId))
    )
    if ($show.ExitCode -ne 0) {
        return [pscustomobject]@{ Ok = $false; JobSha256 = '' }
    }
    return (ConvertFrom-GitHubResidentOutcomeText -Text ([string]$show.Text))
}

function Get-GitHubResidentOutcomeLocalTerminals {
    <#
      Local intake records in a Change 2 terminal lifecycle with a usable content hash.
    #>
    param([Parameter(Mandatory = $true)][string]$RepoRoot)
    $list = New-Object System.Collections.Generic.List[object]
    if (-not (Get-Command Get-JobIntakeRoot -ErrorAction SilentlyContinue)) { return ,$list.ToArray() }
    $dir = Join-Path (Get-JobIntakeRoot $RepoRoot) 'jobs'
    if (-not (Test-Path -LiteralPath $dir -PathType Container)) { return ,$list.ToArray() }
    foreach ($f in @(Get-ChildItem -LiteralPath $dir -Filter '*.json' -File -ErrorAction SilentlyContinue | Sort-Object Name)) {
        $rec = $null
        try { $rec = (Get-Content -LiteralPath $f.FullName -Raw -Encoding UTF8 | ConvertFrom-Json) } catch { $rec = $null }
        if ($null -eq $rec) { continue }
        $jid = ''
        $life = ''
        $sha = ''
        if ($null -ne $rec.PSObject.Properties['job_id']) { $jid = ([string]$rec.job_id).Trim() }
        if ($null -ne $rec.PSObject.Properties['lifecycle']) { $life = ([string]$rec.lifecycle).Trim() }
        if ($null -ne $rec.PSObject.Properties['content_sha256']) { $sha = ([string]$rec.content_sha256).Trim().ToLowerInvariant() }
        if (-not (Test-GitHubResidentOutcomeJobIdSafe $jid)) { continue }
        if ($life -cnotin $script:GitHubResidentOutcomeTerminalLifecycles) { continue }
        if ($sha -notmatch '^[0-9a-f]{64}$') { continue }
        [void]$list.Add([pscustomobject]@{ JobId = $jid; Outcome = $life; JobSha256 = $sha })
    }
    return ,$list.ToArray()
}

function Test-GitHubResidentOutcomeWriterIdle {
    <#
      Same idle rule as the DISPATCH-007 sync fast-forward: no selected Job, no live
      child, no selected/parked queue item.
    #>
    param([Parameter(Mandatory = $true)][string]$RepoRoot)
    $state = Read-GitHubResidentDispatchState -RepoRoot $RepoRoot
    $selId = [string](Get-GitHubResidentDispatchProp $state 'selected_job_id' '')
    $childPid = 0
    try { $childPid = [int](Get-GitHubResidentDispatchProp $state 'selected_child_pid' 0) } catch { $childPid = 0 }
    if (-not [string]::IsNullOrWhiteSpace($selId)) { return $false }
    if ($childPid -gt 0 -and (Test-GitHubResidentDispatchProcessAlive -ProcessId $childPid)) { return $false }
    $queue = Read-GitHubResidentDispatchQueue -RepoRoot $RepoRoot
    foreach ($it in @($queue.items)) {
        $qs = [string](Get-GitHubResidentDispatchProp $it 'status' '')
        if ($qs -eq 'selected' -or $qs -eq 'parked') { return $false }
    }
    return $true
}

function Write-GitHubResidentOutcomeRecordFile {
    param(
        [Parameter(Mandatory = $true)][string]$RepoRoot,
        [Parameter(Mandatory = $true)][string]$JobId,
        [Parameter(Mandatory = $true)][string]$JobSha256,
        [Parameter(Mandatory = $true)][string]$Outcome,
        [Parameter(Mandatory = $true)][string]$RecordedBy
    )
    $path = Get-GitHubResidentOutcomeWorktreePath -RepoRoot $RepoRoot -JobId $JobId
    $dir = Split-Path -Parent $path
    if (-not (Test-Path -LiteralPath $dir)) {
        New-Item -ItemType Directory -Force -Path $dir | Out-Null
    }
    $payload = [ordered]@{
        schema_version = 1
        job_id         = $JobId
        job_sha256     = $JobSha256.ToLowerInvariant()
        outcome        = $Outcome
        recorded_at    = (Get-Date).ToString('yyyy-MM-ddTHH:mm:ss.fffffffzzz')
        recorded_by    = $RecordedBy
    }
    if (Get-Command Read-PublicationDecisionRecord -ErrorAction SilentlyContinue) {
        $dec = Read-PublicationDecisionRecord -RepoRoot $RepoRoot -JobId $JobId
        $source = ''
        if ($null -ne $dec) { $source = (Get-PublicationDecisionProp $dec 'decision_source').Trim() }
        if (-not [string]::IsNullOrWhiteSpace($source)) { $payload['decision_source'] = $source }
    }
    $utf8 = New-Object System.Text.UTF8Encoding $false
    [System.IO.File]::WriteAllText($path, ((($payload | ConvertTo-Json -Depth 4).TrimEnd()) + "`n"), $utf8)
    return $path
}

function Invoke-GitHubResidentOutcomeCommitPush {
    <#
      One-file outcome commit + push in the shape of Invoke-GitHubResidentSeatCommitPush.
      Caller must run Invoke-GitHubResidentSeatSyncBeforeWrite first.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$RepoRoot,
        [Parameter(Mandatory = $true)][string]$RelPath,
        [Parameter(Mandatory = $true)][string]$CommitMessage
    )
    $branchProbe = Invoke-GitHubResidentDispatchGit -RepoRoot $RepoRoot -GitArgs @('rev-parse', '--abbrev-ref', 'HEAD')
    $probeOut = [string]$branchProbe.Text
    if ($null -eq $probeOut) { $probeOut = '' }
    $probeOut = $probeOut.Trim()
    if ($branchProbe.ExitCode -ne 0 -or [string]::IsNullOrWhiteSpace($probeOut) -or $probeOut -eq 'HEAD' -or $probeOut -cne 'main') {
        return [pscustomobject]@{
            Ok = $false; Reason = 'OUTCOME_WRONG_BRANCH'; Detail = ('branch={0} expected=main' -f $probeOut); Sha = ''
        }
    }
    $add = Invoke-GitHubResidentDispatchGit -RepoRoot $RepoRoot -GitArgs @('add', '--', $RelPath)
    if ($add.ExitCode -ne 0) {
        return [pscustomobject]@{ Ok = $false; Reason = 'OUTCOME_STAGE_FAILED'; Detail = [string]$add.Text; Sha = '' }
    }
    $msgFile = Join-Path $RepoRoot '.pipeline-local\outcome-commit-msg.txt'
    $msgDir = Split-Path -Parent $msgFile
    if (-not (Test-Path -LiteralPath $msgDir)) {
        New-Item -ItemType Directory -Force -Path $msgDir | Out-Null
    }
    $utf8 = New-Object System.Text.UTF8Encoding $false
    [System.IO.File]::WriteAllText($msgFile, ($CommitMessage.Trim() + "`n"), $utf8)
    $commit = Invoke-GitHubResidentDispatchGit -RepoRoot $RepoRoot -GitArgs @(
        '-c', 'user.name=PipelineOutcome',
        '-c', 'user.email=pipeline-outcome@users.noreply.local',
        'commit', '--file', $msgFile
    )
    Remove-Item -LiteralPath $msgFile -Force -ErrorAction SilentlyContinue
    if ($commit.ExitCode -ne 0) {
        return [pscustomobject]@{ Ok = $false; Reason = 'OUTCOME_COMMIT_FAILED'; Detail = [string]$commit.Text; Sha = '' }
    }
    $sha = ''
    $rev = Invoke-GitHubResidentDispatchGit -RepoRoot $RepoRoot -GitArgs @('rev-parse', 'HEAD')
    if ($rev.ExitCode -eq 0) { $sha = [string]$rev.Text.Trim() }
    $push = Invoke-GitHubResidentDispatchGit -RepoRoot $RepoRoot -GitArgs @('push', 'origin', 'main')
    if ($push.ExitCode -ne 0) {
        return [pscustomobject]@{ Ok = $false; Reason = 'OUTCOME_PUSH_FAILED'; Detail = [string]$push.Text; Sha = $sha }
    }
    return [pscustomobject]@{ Ok = $true; Reason = ''; Detail = ''; Sha = $sha }
}

function Write-GitHubResidentOutcomeWriteFailed {
    <#
      OUTCOME_WRITE_FAILED, logged when the job+reason differs from the last logged failure.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$RepoRoot,
        [string]$JobId = '',
        [Parameter(Mandatory = $true)][string]$Reason
    )
    $stamp = Join-Path (Get-GitHubResidentDispatchDir -RepoRoot $RepoRoot) 'outcome-write-failed.stamp'
    $key = ('{0}|{1}' -f $JobId, $Reason)
    $prev = ''
    if (Test-Path -LiteralPath $stamp) {
        try { $prev = ([string](Get-Content -LiteralPath $stamp -Raw -Encoding UTF8)).Trim() } catch { $prev = '' }
    }
    if ($prev -ceq $key) { return $false }
    Write-GitHubResidentDispatchLog -RepoRoot $RepoRoot -Message ('OUTCOME_WRITE_FAILED job={0} reason={1}' -f $JobId, $Reason)
    $utf8 = New-Object System.Text.UTF8Encoding $false
    [System.IO.File]::WriteAllText($stamp, ($key + "`n"), $utf8)
    return $true
}

function Clear-GitHubResidentOutcomeWriteFailed {
    param([Parameter(Mandatory = $true)][string]$RepoRoot)
    $stamp = Join-Path (Get-GitHubResidentDispatchDir -RepoRoot $RepoRoot) 'outcome-write-failed.stamp'
    if (Test-Path -LiteralPath $stamp) { Remove-Item -LiteralPath $stamp -Force -ErrorAction SilentlyContinue }
}

function Write-GitHubResidentOutcomeHashMismatchOnce {
    param(
        [Parameter(Mandatory = $true)][string]$RepoRoot,
        [Parameter(Mandatory = $true)][string]$JobId,
        [string]$RecordedSha = '',
        [string]$LocalSha = ''
    )
    $dir = Join-Path (Get-GitHubResidentDispatchDir -RepoRoot $RepoRoot) 'outcome-mismatch'
    if (-not (Test-Path -LiteralPath $dir)) {
        New-Item -ItemType Directory -Force -Path $dir | Out-Null
    }
    $stamp = Join-Path $dir ($JobId + '.stamp')
    if (Test-Path -LiteralPath $stamp) { return $false }
    $rec = $RecordedSha
    if ([string]::IsNullOrWhiteSpace($rec)) { $rec = 'unreadable' }
    $line = ('OUTCOME_RECORD_HASH_MISMATCH job={0} recorded={1} local={2}' -f $JobId, $rec, $LocalSha)
    Write-GitHubResidentDispatchLog -RepoRoot $RepoRoot -Message $line
    $utf8 = New-Object System.Text.UTF8Encoding $false
    [System.IO.File]::WriteAllText($stamp, ($line + "`n"), $utf8)
    return $true
}

function Remove-GitHubResidentOutcomeUntrackedFile {
    param([Parameter(Mandatory = $true)][string]$RepoRoot, [Parameter(Mandatory = $true)][string]$JobId)
    $rel = Get-GitHubResidentOutcomeRelPath -JobId $JobId
    $path = Get-GitHubResidentOutcomeWorktreePath -RepoRoot $RepoRoot -JobId $JobId
    if (-not (Test-Path -LiteralPath $path)) { return }
    $tracked = Invoke-GitHubResidentDispatchGit -RepoRoot $RepoRoot -GitArgs @('cat-file', '-e', ('HEAD:' + $rel))
    if ($tracked.ExitCode -ne 0) {
        Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue
    }
}

function Test-GitHubResidentOutcomeSeatHeldBySelf {
    param([Parameter(Mandatory = $true)][string]$RepoRoot, [Parameter(Mandatory = $true)][string]$SelfId)
    $seat = Read-GitHubResidentSeatFromOrigin -RepoRoot $RepoRoot -SkipFetch
    if (-not [bool]$seat.Ok -or -not [bool]$seat.Present) { return $false }
    return ($null -ne $seat.Holder -and [string]$seat.Holder -eq $SelfId)
}

function Invoke-GitHubResidentOutcomeMaintenance {
    <#
      DISPATCH-052 Change 2: write control/job-outcomes/<job_id>.json for local terminal
      intake records that have no record in the working tree. Seat write discipline,
      author PipelineOutcome, one commit per record. Never throws.
    #>
    param([Parameter(Mandatory = $true)][string]$RepoRoot)
    $written = New-Object System.Collections.Generic.List[string]
    $attemptStart = ''
    $currentJob = ''
    try {
        $ident = Read-GitHubResidentInstallationIdentity -RepoRoot $RepoRoot
        if (-not [bool]$ident.Enabled) {
            return [pscustomobject]@{ Ok = $true; Reason = 'SEAT_DISABLED'; Written = [string[]]@() }
        }
        $self = [string]$ident.InstallationId

        $pending = New-Object System.Collections.Generic.List[object]
        $terminals = Get-GitHubResidentOutcomeLocalTerminals -RepoRoot $RepoRoot
        foreach ($t in $terminals) {
            $path = Get-GitHubResidentOutcomeWorktreePath -RepoRoot $RepoRoot -JobId ([string]$t.JobId)
            if (Test-Path -LiteralPath $path) {
                $raw = ''
                try { $raw = [System.IO.File]::ReadAllText($path) } catch { $raw = '' }
                $existing = ConvertFrom-GitHubResidentOutcomeText -Text $raw
                if (-not ([bool]$existing.Ok -and [string]$existing.JobSha256 -eq [string]$t.JobSha256)) {
                    [void](Write-GitHubResidentOutcomeHashMismatchOnce -RepoRoot $RepoRoot -JobId ([string]$t.JobId) `
                            -RecordedSha ([string]$existing.JobSha256) -LocalSha ([string]$t.JobSha256))
                }
                continue
            }
            [void]$pending.Add($t)
        }
        if ($pending.Count -eq 0) {
            return [pscustomobject]@{ Ok = $true; Reason = 'NOTHING_TO_WRITE'; Written = [string[]]@() }
        }
        if (-not (Test-GitHubResidentOutcomeWriterIdle -RepoRoot $RepoRoot)) {
            return [pscustomobject]@{ Ok = $true; Reason = 'DEFERRED_BUSY'; Written = [string[]]@() }
        }
        if (-not (Test-GitHubResidentOutcomeSeatHeldBySelf -RepoRoot $RepoRoot -SelfId $self)) {
            return [pscustomobject]@{ Ok = $true; Reason = 'SEAT_NOT_HELD'; Written = [string[]]@() }
        }

        $sync = Invoke-GitHubResidentSeatSyncBeforeWrite -RepoRoot $RepoRoot
        if (-not [bool]$sync.Ok) {
            [void](Write-GitHubResidentOutcomeWriteFailed -RepoRoot $RepoRoot -JobId ([string]$pending[0].JobId) `
                    -Reason ([string]$sync.Reason))
            return [pscustomobject]@{ Ok = $false; Reason = [string]$sync.Reason; Written = [string[]]@() }
        }
        if (-not (Test-GitHubResidentOutcomeSeatHeldBySelf -RepoRoot $RepoRoot -SelfId $self)) {
            return [pscustomobject]@{ Ok = $true; Reason = 'SEAT_NOT_HELD'; Written = [string[]]@() }
        }
        $attemptStart = [string]$sync.Head

        foreach ($t in @($pending.ToArray())) {
            $jid = [string]$t.JobId
            $currentJob = $jid
            $path = Get-GitHubResidentOutcomeWorktreePath -RepoRoot $RepoRoot -JobId $jid
            if (Test-Path -LiteralPath $path) {
                # Arrived with the sync fast-forward.
                $raw = ''
                try { $raw = [System.IO.File]::ReadAllText($path) } catch { $raw = '' }
                $existing = ConvertFrom-GitHubResidentOutcomeText -Text $raw
                if (-not ([bool]$existing.Ok -and [string]$existing.JobSha256 -eq [string]$t.JobSha256)) {
                    [void](Write-GitHubResidentOutcomeHashMismatchOnce -RepoRoot $RepoRoot -JobId $jid `
                            -RecordedSha ([string]$existing.JobSha256) -LocalSha ([string]$t.JobSha256))
                }
                continue
            }
            [void](Write-GitHubResidentOutcomeRecordFile -RepoRoot $RepoRoot -JobId $jid `
                    -JobSha256 ([string]$t.JobSha256) -Outcome ([string]$t.Outcome) -RecordedBy $self)
            $pub = Invoke-GitHubResidentOutcomeCommitPush -RepoRoot $RepoRoot `
                -RelPath (Get-GitHubResidentOutcomeRelPath -JobId $jid) `
                -CommitMessage ('outcome: {0} {1}' -f [string]$t.Outcome, $jid)
            if (-not [bool]$pub.Ok) {
                [void](Invoke-GitHubResidentSeatWriteRollback -RepoRoot $RepoRoot -AttemptStartHead $attemptStart)
                Remove-GitHubResidentOutcomeUntrackedFile -RepoRoot $RepoRoot -JobId $jid
                [void](Write-GitHubResidentOutcomeWriteFailed -RepoRoot $RepoRoot -JobId $jid -Reason ([string]$pub.Reason))
                return [pscustomobject]@{ Ok = $false; Reason = [string]$pub.Reason; Written = [string[]]@($written.ToArray()) }
            }
            $attemptStart = [string]$pub.Sha
            [void]$written.Add($jid)
            Clear-GitHubResidentOutcomeWriteFailed -RepoRoot $RepoRoot
            Write-GitHubResidentDispatchLog -RepoRoot $RepoRoot -Message (
                'OUTCOME_RECORD_WRITTEN job={0} outcome={1} commit={2}' -f $jid, [string]$t.Outcome, [string]$pub.Sha)
        }
        return [pscustomobject]@{ Ok = $true; Reason = 'WRITTEN'; Written = [string[]]@($written.ToArray()) }
    }
    catch {
        $msg = [string]$_.Exception.Message
        try {
            if ($attemptStart -match '^[0-9a-fA-F]{40}$') {
                [void](Invoke-GitHubResidentSeatWriteRollback -RepoRoot $RepoRoot -AttemptStartHead $attemptStart)
            }
            if (-not [string]::IsNullOrWhiteSpace($currentJob)) {
                Remove-GitHubResidentOutcomeUntrackedFile -RepoRoot $RepoRoot -JobId $currentJob
            }
            [void](Write-GitHubResidentOutcomeWriteFailed -RepoRoot $RepoRoot -JobId $currentJob -Reason ('EXCEPTION:' + $msg))
        }
        catch { }
        return [pscustomobject]@{ Ok = $false; Reason = 'EXCEPTION'; Written = [string[]]@($written.ToArray()) }
    }
}

function Parse-PublicationReleaseCallback([string]$Data) {
    # DISPATCH-086: one definition, inside the resident load set. No other dependency.
    if ([string]::IsNullOrWhiteSpace($Data)) {
        return [pscustomobject]@{ Ok = $false; Action = ''; Token = '' }
    }
    if ($Data -notmatch '^(yp|yd):([a-f0-9]{16})$') {
        return [pscustomobject]@{ Ok = $false; Action = ''; Token = '' }
    }
    $action = if ($Matches[1] -eq 'yp') { 'publish' } else { 'discard' }
    return [pscustomobject]@{ Ok = $true; Action = $action; Token = $Matches[2] }
}

function Import-GitHubResidentDispatchReleaseReceiver {
    <#
      Dot-source the callback receiver for Process-CallbackUpdate. Does not run its poll loop.
      Definitions are copied to script scope: a dot-source inside this function would
      otherwise disappear when the function returns.
    #>
    if (Get-Command Process-CallbackUpdate -ErrorAction SilentlyContinue) { return $true }
    $recv = Join-Path $script:GitHubResidentDispatchScriptDir 'Receive-TelegramApprovals.ps1'
    if (-not (Test-Path -LiteralPath $recv)) { return $false }
    $before = @{}
    foreach ($c in @(Get-Command -CommandType Function -ErrorAction SilentlyContinue)) {
        $before[$c.Name] = $true
    }
    $prev = $ErrorActionPreference
    try {
        $ErrorActionPreference = 'Stop'
        . $recv -FunctionsOnly
    }
    finally {
        $ErrorActionPreference = $prev
    }
    foreach ($c in @(Get-Command -CommandType Function -ErrorAction SilentlyContinue)) {
        if (-not $before.ContainsKey($c.Name)) {
            Set-Item -Path ('function:script:' + $c.Name) -Value $c.ScriptBlock
        }
    }
    return [bool](Get-Command Process-CallbackUpdate -ErrorAction SilentlyContinue)
}

function Get-GitHubResidentDispatchParkedReleaseJobIds {
    <#
      Jobs the resident cycle may hear a release tap for: queue status parked,
      or intake still at AWAITING_PUBLICATION_DECISION, and a live offer file.
    #>
    param([Parameter(Mandatory = $true)][string]$RepoRoot)
    $ids = New-Object System.Collections.Generic.List[string]
    $seen = @{}
    $add = {
        param([string]$JobId)
        if ([string]::IsNullOrWhiteSpace($JobId)) { return }
        if ($seen.ContainsKey($JobId)) { return }
        if ($null -eq (Read-PublicationReleaseOffer -RepoRoot $RepoRoot -JobId $JobId)) { return }
        $seen[$JobId] = $true
        [void]$ids.Add($JobId)
    }
    $queue = Read-GitHubResidentDispatchQueue -RepoRoot $RepoRoot
    foreach ($it in @($queue.items)) {
        if ([string](Get-GitHubResidentDispatchProp $it 'status' '') -eq 'parked') {
            & $add ([string](Get-GitHubResidentDispatchProp $it 'job_id' ''))
        }
    }
    if (Get-Command Get-JobIntakeRoot -ErrorAction SilentlyContinue) {
        $jobsDir = Join-Path (Get-JobIntakeRoot -RepoRoot $RepoRoot) 'jobs'
        if (Test-Path -LiteralPath $jobsDir) {
            foreach ($file in @(Get-ChildItem -LiteralPath $jobsDir -Filter '*.json' -File -ErrorAction SilentlyContinue)) {
                $rec = $null
                if (Get-Command Read-JobIntakeJsonFile -ErrorAction SilentlyContinue) {
                    $rec = Read-JobIntakeJsonFile -Path $file.FullName
                }
                if ($null -eq $rec) { continue }
                $life = [string](Get-GitHubResidentDispatchProp $rec 'lifecycle' '')
                if ($life -ne 'AWAITING_PUBLICATION_DECISION') { continue }
                & $add ([string](Get-GitHubResidentDispatchProp $rec 'job_id' ''))
            }
        }
    }
    return @($ids.ToArray())
}

function Invoke-GitHubResidentDispatchTelegramCallbackPoll {
    <#
      DISPATCH-085: the same getUpdates callback channel the approval receiver uses.
      Offset is the approval-gate telegram_offset. Timeout is 0 so the resident
      cycle does not long-poll. A fixture may set GitHubResidentDispatchTelegramPollInvoker.
    #>
    param([Parameter(Mandatory = $true)][string]$RepoRoot)
    $offset = [int64]0
    if (Get-Command Read-ApprovalState -ErrorAction SilentlyContinue) {
        try {
            $st = Read-ApprovalState -Path (Get-ApprovalStatePath -Repo $RepoRoot)
            if ($null -ne $st -and $null -ne $st.telegram_offset) { $offset = [int64]$st.telegram_offset }
        }
        catch { $offset = [int64]0 }
    }
    if ($null -ne $script:GitHubResidentDispatchTelegramPollInvoker) {
        $polled = & $script:GitHubResidentDispatchTelegramPollInvoker $RepoRoot $offset
        $updates = @()
        if ($null -ne $polled -and $null -ne $polled.PSObject.Properties['Updates']) {
            $updates = @($polled.Updates)
        }
        $ok = $false
        $reason = 'POLL_INVOKER'
        if ($null -ne $polled) {
            if ($null -ne $polled.PSObject.Properties['Ok']) { $ok = [bool]$polled.Ok }
            if ($null -ne $polled.PSObject.Properties['Reason']) { $reason = [string]$polled.Reason }
        }
        return [pscustomobject]@{ Ok = $ok; Reason = $reason; Updates = $updates; Offset = $offset }
    }
    if (-not (Get-Command Get-PipelineEnvValue -ErrorAction SilentlyContinue) -or
        -not (Get-Command Invoke-TelegramApiGet -ErrorAction SilentlyContinue)) {
        return [pscustomobject]@{ Ok = $false; Reason = 'TELEGRAM_HELPER_MISSING'; Updates = @(); Offset = $offset }
    }
    $token = [string](Get-PipelineEnvValue -Name 'TELEGRAM_BOT_TOKEN')
    $chat = [string](Get-PipelineEnvValue -Name 'TELEGRAM_CHAT_ID')
    if ([string]::IsNullOrWhiteSpace($token) -or [string]::IsNullOrWhiteSpace($chat)) {
        return [pscustomobject]@{ Ok = $false; Reason = 'TELEGRAM_ENV_MISSING'; Updates = @(); Offset = $offset }
    }
    $query = @{
        timeout         = '0'
        limit           = '50'
        allowed_updates = '["callback_query"]'
    }
    if ($offset -gt 0) { $query['offset'] = [string]$offset }
    try {
        $resp = Invoke-TelegramApiGet -Token $token -Method 'getUpdates' -Query $query -TimeoutMs 10000
    }
    catch {
        return [pscustomobject]@{ Ok = $false; Reason = 'TELEGRAM_HTTP_ERROR'; Updates = @(); Offset = $offset }
    }
    if (-not $resp -or $resp.ok -ne $true) {
        return [pscustomobject]@{ Ok = $false; Reason = 'TELEGRAM_API_NOT_OK'; Updates = @(); Offset = $offset }
    }
    return [pscustomobject]@{ Ok = $true; Reason = 'POLLED'; Updates = @($resp.result); Offset = $offset }
}

function Invoke-GitHubResidentDispatchParkedReleaseReceive {
    <#
      DISPATCH-085: one resident-cycle pass. Release taps call
      Invoke-PublicationReleaseFromTelegram (shared decision functions).
      An execution-approval callback is left unconsumed for the continuation.
    #>
    param([Parameter(Mandatory = $true)][string]$RepoRoot)
    $root = (Resolve-Path -LiteralPath $RepoRoot).Path
    $parked = @(Get-GitHubResidentDispatchParkedReleaseJobIds -RepoRoot $root)
    if ($parked.Count -eq 0) {
        return [pscustomobject]@{ Ok = $true; Reason = 'NO_PARKED_JOB'; Consumed = 0; Held = $false }
    }
    if (-not (Import-GitHubResidentDispatchReleaseReceiver)) {
        Write-GitHubResidentDispatchLog -RepoRoot $root -Message 'PARKED_RELEASE_RECEIVE_FAILED reason=RECEIVER_MISSING'
        return [pscustomobject]@{ Ok = $false; Reason = 'RECEIVER_MISSING'; Consumed = 0; Held = $false }
    }
    $chat = ''
    $user = ''
    if (Get-Command Get-PipelineEnvValue -ErrorAction SilentlyContinue) {
        $chat = [string](Get-PipelineEnvValue -Name 'TELEGRAM_CHAT_ID')
        $user = [string](Get-PipelineEnvValue -Name 'TELEGRAM_ALLOWED_USER_ID')
    }
    if ([string]::IsNullOrWhiteSpace($chat)) {
        Write-GitHubResidentDispatchLog -RepoRoot $root -Message 'PARKED_RELEASE_RECEIVE_SKIPPED reason=TELEGRAM_ENV_MISSING'
        return [pscustomobject]@{ Ok = $false; Reason = 'TELEGRAM_ENV_MISSING'; Consumed = 0; Held = $false }
    }
    $poll = Invoke-GitHubResidentDispatchTelegramCallbackPoll -RepoRoot $root
    if (-not [bool]$poll.Ok) {
        Write-GitHubResidentDispatchLog -RepoRoot $root -Message (
            'PARKED_RELEASE_RECEIVE_SKIPPED reason=' + [string]$poll.Reason)
        return [pscustomobject]@{ Ok = $false; Reason = [string]$poll.Reason; Consumed = 0; Held = $false }
    }
    $statePath = Get-ApprovalStatePath -Repo $root
    $state = Read-ApprovalState -Path $statePath
    $offset = [int64]$state.telegram_offset
    $selected = ''
    if ($parked.Count -eq 1) { $selected = [string]$parked[0] }
    $consumed = 0
    $held = $false
    $holdReason = ''
    $advanceTo = $offset
    foreach ($u in @($poll.Updates)) {
        if ($null -eq $u -or $null -eq $u.update_id) {
            $held = $true
            $holdReason = 'UPDATE_UNREADABLE'
            break
        }
        $uid = [int64]$u.update_id
        if ($uid -lt $offset) { continue }
        $data = ''
        $cq = $null
        if ($null -ne $u.PSObject.Properties['callback_query']) { $cq = $u.callback_query }
        if ($null -ne $cq -and $null -ne $cq.PSObject.Properties['data']) { $data = [string]$cq.data }
        $rel = Parse-PublicationReleaseCallback -Data $data
        if (-not [bool]$rel.Ok) {
            $held = $true
            $holdReason = 'NOT_RELEASE_CALLBACK'
            break
        }
        $sel = $selected
        if ($parked.Count -ne 1) {
            $offer = Find-PublicationReleaseOfferByToken -RepoRoot $root -Action ([string]$rel.Action) -Token ([string]$rel.Token)
            $offerJob = ''
            if ($null -ne $offer) { $offerJob = [string]$offer.job_id }
            if (-not [string]::IsNullOrWhiteSpace($offerJob) -and ($parked -contains $offerJob)) {
                $sel = $offerJob
            }
            elseif ($parked.Count -gt 0) { $sel = [string]$parked[0] }
        }
        $null = Process-CallbackUpdate -State $state -Update $u -ExpectedChatId $chat -AllowedUserId $user `
            -Token '' -DoAnswer:$false -ResolveLiveSha { param($JobId) return '' } `
            -RepoRoot $root -SelectedJobId $sel
        $consumed++
        $next = $uid + 1
        if ($next -gt $advanceTo) { $advanceTo = $next }
    }
    if ($advanceTo -gt [int64]$state.telegram_offset) {
        $state.telegram_offset = $advanceTo
        Save-ApprovalState -Path $statePath -State $state
    }
    Write-GitHubResidentDispatchLog -RepoRoot $root -Message (
        'PARKED_RELEASE_RECEIVE parked={0} consumed={1} held={2} hold_reason={3}' -f `
            ($parked -join ','), $consumed, $held, $holdReason)
    return [pscustomobject]@{
        Ok = $true; Reason = 'RECEIVED'; Consumed = $consumed; Held = $held; HoldReason = $holdReason
        Parked = @($parked)
    }
}

function Invoke-GitHubResidentDispatchCycle {
    param([Parameter(Mandatory = $true)][string]$RepoRoot)
    $state = Read-GitHubResidentDispatchState -RepoRoot $RepoRoot
    if (-not [bool]$state.activated) {
        $act = Initialize-GitHubResidentDispatchActivation -RepoRoot $RepoRoot
        if (-not $act.Ok) {
            return [pscustomobject]@{ Ok = $false; Reason = $act.Reason; Phase = 'ACTIVATE' }
        }
    }
    $repair = Repair-GitHubResidentDispatchRestart -RepoRoot $RepoRoot
    if (-not $repair.Ok -and [string]$repair.Reason -notin @('NOT_ACTIVATED', 'NO_SELECTION')) {
        # Competing host etc.
        if ([string]$repair.Reason -match 'FOREIGN|BLOCKED|FAILED|DRIFT|LOCK') {
            return [pscustomobject]@{ Ok = $false; Reason = $repair.Reason; Phase = 'REPAIR' }
        }
    }
    # Finding 3: startup/resume sweep so a prior terminal Job's leftover cannot meet the next Finalize.
    [void](Invoke-GitHubResidentDispatchMaterializedInboxSweep -RepoRoot $RepoRoot -Reason 'startup_sweep')
    # DISPATCH-085: hear a parked job's release tap in this process. The continuation has already exited.
    $releaseRecv = $null
    try {
        $releaseRecv = Invoke-GitHubResidentDispatchParkedReleaseReceive -RepoRoot $RepoRoot
    }
    catch {
        Write-GitHubResidentDispatchLog -RepoRoot $RepoRoot -Message (
            'PARKED_RELEASE_RECEIVE_FAILED reason=THREW detail=' + $_.Exception.Message)
        $releaseRecv = [pscustomobject]@{ Ok = $false; Reason = 'THREW'; Consumed = 0; Held = $false }
    }
    $obs = Observe-GitHubResidentDispatchSelected -RepoRoot $RepoRoot
    $sync = Sync-GitHubResidentDispatchQueue -RepoRoot $RepoRoot
    if (-not $sync.Ok) {
        return [pscustomobject]@{ Ok = $false; Reason = $sync.Reason; Phase = 'SYNC'; Observe = $obs }
    }
    # DISPATCH-007: advance served clone after sync, before selection (idle-only).
    $ff = Invoke-GitHubResidentDispatchSyncFastForward -RepoRoot $RepoRoot
    # DISPATCH-052: terminal-outcome records; never fails the cycle.
    $outcome = $null
    try { $outcome = Invoke-GitHubResidentOutcomeMaintenance -RepoRoot $RepoRoot } catch { $outcome = $null }
    $sel = Select-GitHubResidentDispatchNextJob -RepoRoot $RepoRoot
    return [pscustomobject]@{
        Ok      = [bool]$sel.Ok
        Reason  = [string]$sel.Reason
        Phase   = 'CYCLE'
        Observe = $obs
        Sync    = $sync
        SyncFf  = $ff
        Outcome = $outcome
        Select  = $sel
        Release = $releaseRecv
    }
}

function Get-GitHubResidentDispatchRetireTerminalEvidence {
    <#
      Operator-retire evidence kinds (first match wins):
        consumed_gate | intake_terminal_divergence | finalizer_terminal | dispatch_log_terminal
      Returns empty Evidence when none match. Never mutates state.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$RepoRoot,
        [Parameter(Mandatory = $true)][string]$JobId,
        [Parameter(Mandatory = $true)][string]$ContentSha256,
        $QueueItem = $null
    )
    $hash = $ContentSha256.ToLowerInvariant()
    $terminalLife = @('COMPLETED', 'FAILED', 'BLOCKED', 'REJECTED', 'SKIPPED', 'DISCARDED')

    # 1) Consumed approval-gate decision
    $hasGatePath = [bool](Get-Command Get-ApprovalStatePath -ErrorAction SilentlyContinue)
    $hasGateRead = [bool](Get-Command Read-ApprovalState -ErrorAction SilentlyContinue)
    if ($hasGatePath -and $hasGateRead) {
        try {
            $ap = Get-ApprovalStatePath -Repo $RepoRoot
            $st = Read-ApprovalState -Path $ap
            if ($null -ne $st -and $null -ne $st.jobs -and $st.jobs.ContainsKey($JobId)) {
                $job = $st.jobs[$JobId]
                $dec = ''
                $used = $false
                $status = ''
                $jobSha = ''
                $hasJobProp = [bool](Get-Command Get-JobProperty -ErrorAction SilentlyContinue)
                if ($hasJobProp) {
                    $dec = [string](Get-JobProperty $job 'decision')
                    $usedRaw = Get-JobProperty $job 'used'
                    $used = ($usedRaw -eq $true -or [string]$usedRaw -eq 'True' -or [string]$usedRaw -eq 'true' -or [string]$usedRaw -eq '1')
                    $status = [string](Get-JobProperty $job 'status')
                    $jobSha = [string](Get-JobProperty $job 'job_sha256')
                }
                else {
                    if ($job -is [hashtable]) {
                        if ($job.ContainsKey('decision')) { $dec = [string]$job['decision'] }
                        if ($job.ContainsKey('used')) {
                            $usedRaw = $job['used']
                            $used = ($usedRaw -eq $true -or [string]$usedRaw -eq 'True' -or [string]$usedRaw -eq 'true' -or [string]$usedRaw -eq '1')
                        }
                        if ($job.ContainsKey('status')) { $status = [string]$job['status'] }
                        if ($job.ContainsKey('job_sha256')) { $jobSha = [string]$job['job_sha256'] }
                    }
                    else {
                        if ($null -ne $job.PSObject.Properties['decision']) { $dec = [string]$job.decision }
                        if ($null -ne $job.PSObject.Properties['used']) {
                            $usedRaw = $job.used
                            $used = ($usedRaw -eq $true -or [string]$usedRaw -eq 'True' -or [string]$usedRaw -eq 'true' -or [string]$usedRaw -eq '1')
                        }
                        if ($null -ne $job.PSObject.Properties['status']) { $status = [string]$job.status }
                        if ($null -ne $job.PSObject.Properties['job_sha256']) { $jobSha = [string]$job.job_sha256 }
                    }
                }
                $shaOk = [string]::IsNullOrWhiteSpace($jobSha) -or ($jobSha.ToLowerInvariant() -eq $hash)
                $decNorm = $dec.ToLowerInvariant()
                $consumed = $used -and $shaOk -and (
                    ($decNorm -in @('reject', 'approve', 'rejected', 'approved')) -or ($status -in @('REJECTED', 'APPROVED'))
                )
                if ($consumed) {
                    return [pscustomobject]@{ Ok = $true; Evidence = 'consumed_gate' }
                }
            }
        }
        catch { }
    }

    # 2) Intake lifecycle terminal while queue item is not (divergence)
    $qStatus = ''
    if ($null -ne $QueueItem) {
        $qStatus = [string](Get-GitHubResidentDispatchProp $QueueItem 'status' '')
    }
    $hasIntakeRead = [bool](Get-Command Read-JobIntakeJobRecord -ErrorAction SilentlyContinue)
    if ($hasIntakeRead) {
        try {
            $rec = Read-JobIntakeJobRecord -RepoRoot $RepoRoot -JobId $JobId
            if ($null -ne $rec) {
                $life = ''
                $prevSha = ''
                $hasRecProp = [bool](Get-Command Get-JobIntakeRecProp -ErrorAction SilentlyContinue)
                if ($hasRecProp) {
                    $life = [string](Get-JobIntakeRecProp $rec 'lifecycle')
                    $prevSha = [string](Get-JobIntakeRecProp $rec 'content_sha256')
                }
                if ($prevSha.ToLowerInvariant() -eq $hash -and $life -in $terminalLife -and $qStatus -ne 'terminal') {
                    return [pscustomobject]@{ Ok = $true; Evidence = 'intake_terminal_divergence' }
                }
            }
        }
        catch { }
    }

    # 3) Ready-finalizer / blocked runner record in terminal form
    $hasRunnerPath = [bool](Get-Command Get-ReadyRunnerStatePath -ErrorAction SilentlyContinue)
    $hasRunnerRead = [bool](Get-Command Read-ReadyRunnerState -ErrorAction SilentlyContinue)
    if ($hasRunnerPath -and $hasRunnerRead) {
        try {
            $rp = Get-ReadyRunnerStatePath -Repo $RepoRoot
            $rs = Read-ReadyRunnerState -Path $rp
            $rj = [string]$rs['job_id']
            $rstat = [string]$rs['status']
            $rsha = ''
            if ($rs.ContainsKey('job_sha256')) { $rsha = [string]$rs['job_sha256'] }
            $shaOk = [string]::IsNullOrWhiteSpace($rsha) -or ($rsha.ToLowerInvariant() -eq $hash)
            if ($rj -ceq $JobId -and $shaOk -and $rstat -in @(
                    'FINALIZED', 'ALREADY_FINALIZED', 'BLOCKED_NEEDS_ALPHA', 'BLOCKED')) {
                return [pscustomobject]@{ Ok = $true; Evidence = 'finalizer_terminal' }
            }
        }
        catch { }
    }

    # 4) Resident dispatch log terminal sequence (DISPATCH-020)
    #    LAST matching CHILD_HOST_START (hash=ContentSha256), then BOTH
    #    CHILD_EXIT_BLOCKED and MATERIALIZED_CLEANUP reason=terminal_cleanup
    #    expected=<hash> after it, with no newer CHILD_HOST_START for the Job.
    try {
        $logPath = Get-GitHubResidentDispatchLogPath -RepoRoot $RepoRoot
        if (Test-Path -LiteralPath $logPath) {
            $allLines = @(Get-Content -LiteralPath $logPath -ErrorAction Stop)
            $jobNeedle = [string]$JobId
            $startIdx = -1
            for ($i = 0; $i -lt $allLines.Count; $i++) {
                $line = [string]$allLines[$i]
                if ($line.IndexOf($jobNeedle, [System.StringComparison]::Ordinal) -lt 0) { continue }
                if ($line -notmatch 'CHILD_HOST_START') { continue }
                if ($line -notmatch ('job=' + [regex]::Escape($jobNeedle) + '(?:\s|$)')) { continue }
                $m = [regex]::Match($line, 'hash=([0-9a-fA-F]{64})')
                if (-not $m.Success) { continue }
                if ($m.Groups[1].Value.ToLowerInvariant() -eq $hash) {
                    $startIdx = $i
                }
            }
            if ($startIdx -ge 0) {
                $exitIdx = -1
                $cleanupIdx = -1
                for ($i = $startIdx + 1; $i -lt $allLines.Count; $i++) {
                    $line = [string]$allLines[$i]
                    if ($line.IndexOf($jobNeedle, [System.StringComparison]::Ordinal) -lt 0) { continue }
                    if ($exitIdx -lt 0 -and $line -match 'CHILD_EXIT_BLOCKED' `
                            -and $line -match ('job=' + [regex]::Escape($jobNeedle) + '(?:\s|$)')) {
                        $exitIdx = $i
                    }
                    if ($cleanupIdx -lt 0 -and $line -match 'MATERIALIZED_CLEANUP' `
                            -and $line -match ('job=' + [regex]::Escape($jobNeedle) + '(?:\s|$)') `
                            -and $line -match 'reason=terminal_cleanup') {
                        $em = [regex]::Match($line, 'expected=([0-9a-fA-F]{64})')
                        if ($em.Success -and $em.Groups[1].Value.ToLowerInvariant() -eq $hash) {
                            $cleanupIdx = $i
                        }
                    }
                }
                if ($exitIdx -ge 0 -and $cleanupIdx -ge 0) {
                    $laterIdx = [Math]::Max($exitIdx, $cleanupIdx)
                    $restarted = $false
                    for ($i = $laterIdx + 1; $i -lt $allLines.Count; $i++) {
                        $line = [string]$allLines[$i]
                        if ($line.IndexOf($jobNeedle, [System.StringComparison]::Ordinal) -lt 0) { continue }
                        if ($line -match 'CHILD_HOST_START' `
                                -and $line -match ('job=' + [regex]::Escape($jobNeedle) + '(?:\s|$)')) {
                            $restarted = $true
                            break
                        }
                    }
                    if (-not $restarted) {
                        return [pscustomobject]@{ Ok = $true; Evidence = 'dispatch_log_terminal' }
                    }
                }
            }
        }
    }
    catch { }

    return [pscustomobject]@{ Ok = $false; Evidence = '' }
}

function Retire-GitHubResidentDispatchQueueItem {
    <#
      Operator-only: mark a stale queue item terminal (OPERATOR_RETIRED) when
      shutdown, no live owned child, exact id+hash match, and terminal evidence exist.
      Never starts processes; never mutates intake/gate/PAC/finalizer records.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$RepoRoot,
        [Parameter(Mandatory = $true)][string]$JobId,
        [Parameter(Mandatory = $true)][string]$ContentSha256
    )
    $root = (Resolve-Path -LiteralPath $RepoRoot).Path
    $jid = [string]$JobId
    $hash = ([string]$ContentSha256).ToLowerInvariant()
    if ([string]::IsNullOrWhiteSpace($jid) -or [string]::IsNullOrWhiteSpace($hash)) {
        return [pscustomobject]@{ Ok = $false; Reason = 'RETIRE_REFUSED:QUEUE_ITEM_NOT_FOUND' }
    }

    $state = Read-GitHubResidentDispatchState -RepoRoot $root
    if (-not [bool](Get-GitHubResidentDispatchProp $state 'shutdown' $false)) {
        return [pscustomobject]@{ Ok = $false; Reason = 'RETIRE_REFUSED:NOT_SHUTDOWN' }
    }

    $own = Test-GitHubResidentDispatchOwnedChild -RepoRoot $root -State $state
    if ([bool]$own.Ok -and [bool]$own.Alive) {
        return [pscustomobject]@{ Ok = $false; Reason = 'RETIRE_REFUSED:OWNED_CHILD_ALIVE'; Pid = [int]$own.Pid }
    }

    $queue = Read-GitHubResidentDispatchQueue -RepoRoot $root
    $item = Find-GitHubResidentDispatchQueueItem -Queue $queue -JobId $jid -ContentSha256 $hash
    if ($null -eq $item) {
        return [pscustomobject]@{ Ok = $false; Reason = 'RETIRE_REFUSED:QUEUE_ITEM_NOT_FOUND' }
    }

    $qStatus = [string](Get-GitHubResidentDispatchProp $item 'status' '')
    if ($qStatus -eq 'terminal') {
        return [pscustomobject]@{
            Ok = $true; Reason = 'ALREADY_TERMINAL'; JobId = $jid; ContentSha256 = $hash
        }
    }

    $ev = Get-GitHubResidentDispatchRetireTerminalEvidence -RepoRoot $root -JobId $jid `
        -ContentSha256 $hash -QueueItem $item
    if (-not [bool]$ev.Ok -or [string]::IsNullOrWhiteSpace([string]$ev.Evidence)) {
        return [pscustomobject]@{ Ok = $false; Reason = 'RETIRE_REFUSED:NO_TERMINAL_EVIDENCE' }
    }

    $retiredAt = (Get-GitHubResidentDispatchUtcNow).ToString('o')
    $queue2 = Update-GitHubResidentDispatchQueueItemFields -Queue $queue -JobId $jid -ContentSha256 $hash -Set @{
        status             = 'terminal'
        terminal_lifecycle = 'BLOCKED'
        block_reason       = 'OPERATOR_RETIRED'
        retired_at         = $retiredAt
        retired_evidence   = [string]$ev.Evidence
    }
    Save-GitHubResidentDispatchQueue -RepoRoot $root -Queue $queue2

    $selId = [string](Get-GitHubResidentDispatchProp $state 'selected_job_id' '')
    $selHash = [string](Get-GitHubResidentDispatchProp $state 'selected_content_sha256' '')
    if ($selId -ceq $jid -and $selHash.ToLowerInvariant() -eq $hash) {
        $cleared = Clear-GitHubResidentDispatchSelectionFields -State $state
        $ch = ConvertTo-GitHubResidentDispatchHashtable $cleared
        $ch['shutdown'] = $true
        $ch['status'] = 'SHUTDOWN'
        $ch['reason'] = 'SELECTION_RETIRED'
        Save-GitHubResidentDispatchState -RepoRoot $root -State $ch
    }

    Write-GitHubResidentDispatchLog -RepoRoot $root -Message (
        "OPERATOR_RETIRED job={0} hash={1} evidence={2}" -f $jid, $hash, [string]$ev.Evidence)
    return [pscustomobject]@{
        Ok = $true; Reason = 'RETIRED'; JobId = $jid; ContentSha256 = $hash
        Evidence = [string]$ev.Evidence; RetiredAt = $retiredAt
    }
}

function Get-GitHubResidentDispatchParkedJobContext {
    <#
      DISPATCH-027: shared inspection for the Publish / Discard operator tools.
      Fails with a refusal reason unless the Job is parked at AWAITING_PUBLICATION_DECISION
      with a live Job hash equal to the intake booking.
    #>
    param([Parameter(Mandatory = $true)][string]$RepoRoot, [Parameter(Mandatory = $true)][string]$JobId)
    $fail = { param($r, $d) [pscustomobject]@{ Ok = $false; Reason = $r; Detail = $d } }
    if (-not (Get-Command Test-PublicationDecisionJobIdSafe -ErrorAction SilentlyContinue) -or
        -not (Get-Command Read-JobIntakeJobRecord -ErrorAction SilentlyContinue) -or
        -not (Get-Command Get-LiveJobInboxSha256 -ErrorAction SilentlyContinue)) {
        return (& $fail 'HELPER_MISSING' '')
    }
    if (-not (Test-PublicationDecisionJobIdSafe $JobId)) { return (& $fail 'JOB_ID_INVALID' '') }
    $rec = Read-JobIntakeJobRecord -RepoRoot $RepoRoot -JobId $JobId
    if ($null -eq $rec) { return (& $fail 'INTAKE_RECORD_MISSING' '') }
    $life = [string](Get-GitHubResidentDispatchProp $rec 'lifecycle' '')
    if ($life -ne 'AWAITING_PUBLICATION_DECISION') { return (& $fail 'NOT_PARKED' $life) }
    $booked = ([string](Get-GitHubResidentDispatchProp $rec 'content_sha256' '')).ToLowerInvariant()
    $live = Get-LiveJobInboxSha256 -RepoRoot $RepoRoot -JobId $JobId
    if (-not $live.Ok) { return (& $fail 'LIVE_JOB_UNAVAILABLE' ([string]$live.Reason)) }
    if ([string]::IsNullOrWhiteSpace($booked) -or $booked -ne ([string]$live.Sha256).ToLowerInvariant()) {
        return (& $fail 'JOB_HASH_MISMATCH' '')
    }
    $paperText = [System.IO.File]::ReadAllText((Join-Path $RepoRoot (([string]$live.Path) -replace '/', '\')))
    $paperTokens = @((Get-GitHubResidentDispatchJobAllowPathTokensFromPaper -PaperText $paperText).Tokens)
    $reportRel = [string](Get-GitHubResidentDispatchProp $rec 'post_approval_report_rel' '')
    $repChk = Test-GitHubResidentDispatchAllowTokenInterpretable -Token $reportRel
    $readyTokens = @()
    if ($repChk.Ok) {
        $readyTokens = @(Get-GitHubResidentDispatchParkedReadyAllowTokens -RepoRoot $RepoRoot -JobId $JobId)
    }
    return [pscustomobject]@{
        Ok = $true; Reason = ''; Detail = ''
        Rec = $rec; LiveSha = ([string]$live.Sha256).ToLowerInvariant(); PaperRel = ('jobs/inbox/' + $JobId + '.md')
        ReportRel = $(if ($repChk.Ok) { [string]$repChk.Token } else { '' })
        PaperTokens = $paperTokens; ReadyTokens = $readyTokens
        RecordedFingerprint = ([string](Get-GitHubResidentDispatchProp $rec 'post_approval_ready_fingerprint' '')).ToLowerInvariant()
    }
}

function Get-GitHubResidentDispatchParkedDeliverables {
    <# Porcelain dirt split into this Job's deliverables vs foreign paths (paper/.pipeline-local excluded). #>
    param([Parameter(Mandatory = $true)][string]$RepoRoot, [Parameter(Mandatory = $true)][string]$JobId, $Context)
    $dirty = Get-GitHubResidentDispatchPorcelainDirtyPaths -RepoRoot $RepoRoot
    if (-not $dirty.Ok) {
        return [pscustomobject]@{ Ok = $false; Reason = 'WORKSPACE_DIRT_MEASUREMENT_FAILED'; Deliverables = @(); Foreign = @() }
    }
    $allow = @(@($Context.PaperTokens) + @($Context.ReadyTokens))
    $deliv = New-Object System.Collections.Generic.List[string]
    $foreign = New-Object System.Collections.Generic.List[string]
    $paperLow = ([string]$Context.PaperRel).ToLowerInvariant()
    foreach ($p in @($dirty.Paths)) {
        $n = (Normalize-GitHubResidentDispatchRelPath $p)
        $low = $n.ToLowerInvariant()
        if ($low -eq $paperLow -or $low -eq '.pipeline-local' -or $low.StartsWith('.pipeline-local/')) { continue }
        if (Test-GitHubResidentDispatchDirtPathAllowed -RelPath $n -JobId $JobId -AllowTokens $allow) {
            [void]$deliv.Add($n)
        }
        else {
            [void]$foreign.Add($n)
        }
    }
    return [pscustomobject]@{ Ok = $true; Reason = ''; Deliverables = @($deliv.ToArray()); Foreign = @($foreign.ToArray()) }
}

function Publish-GitHubResidentReadyJobDecision {
    <#
      Operator-only (DISPATCH-027): record the local publication decision for a parked Job.
      Verifies parked lifecycle, READY fingerprint == the parked one, and that workspace dirt
      is exactly this Job's deliverables.
      DISPATCH-082: a job Blocked on drift is rebased onto current main when the recorded
      deliverable fingerprint still matches disk, then finalized. A mismatch is refused.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$RepoRoot,
        [Parameter(Mandatory = $true)][string]$JobId,
        [string]$ReadyFingerprint = '',
        [string]$DecisionSource = ''
    )
    $root = (Resolve-Path -LiteralPath $RepoRoot).Path
    if (-not (Get-Command Write-PublicationDecisionRecord -ErrorAction SilentlyContinue) -or
        -not (Get-Command Parse-ReadyForFinalizeReport -ErrorAction SilentlyContinue) -or
        -not (Get-Command Get-ReadyFingerprint -ErrorAction SilentlyContinue)) {
        return [pscustomobject]@{ Ok = $false; Reason = 'HELPER_MISSING'; Detail = '' }
    }
    if ((Test-PublicationDecisionJobIdSafe $JobId) -and (Test-PublicationDecisionDiscarded -RepoRoot $root -JobId $JobId)) {
        return [pscustomobject]@{ Ok = $false; Reason = 'PUBLICATION_DISCARDED'; Detail = '' }
    }
    $ctx = Get-GitHubResidentDispatchParkedJobContext -RepoRoot $root -JobId $JobId
    if (-not [bool]$ctx.Ok) {
        return [pscustomobject]@{ Ok = $false; Reason = [string]$ctx.Reason; Detail = [string]$ctx.Detail }
    }
    if ([string]::IsNullOrWhiteSpace([string]$ctx.ReportRel)) {
        return [pscustomobject]@{ Ok = $false; Reason = 'READY_REPORT_MISSING'; Detail = '' }
    }
    $reportFull = Join-Path $root (([string]$ctx.ReportRel) -replace '/', '\')
    if (-not (Test-Path -LiteralPath $reportFull -PathType Leaf)) {
        return [pscustomobject]@{ Ok = $false; Reason = 'READY_REPORT_MISSING'; Detail = [string]$ctx.ReportRel }
    }
    if (Get-Command Initialize-PipelineRepoBindingForProcess -ErrorAction SilentlyContinue) {
        $bind = Initialize-PipelineRepoBindingForProcess -RepoRoot $root
        if (-not $bind.Ok) {
            return [pscustomobject]@{ Ok = $false; Reason = ('BINDING_' + [string]$bind.Reason); Detail = '' }
        }
    }
    $raw = Get-Content -LiteralPath $reportFull -Raw -Encoding UTF8
    $parsed = Parse-ReadyForFinalizeReport -ReportText $raw -ExpectedJobId $JobId `
        -ExpectedWorkspace (Get-FinalizerNormalizedPath $root) -ExpectedRepo $script:PipelineFinalizerExpectedRepo
    if (-not $parsed.Ok) {
        return [pscustomobject]@{ Ok = $false; Reason = ('READY_' + [string]$parsed.Reason); Detail = '' }
    }
    $ready = @{}
    foreach ($k in $parsed.Data.Keys) { $ready[$k] = $parsed.Data[$k] }
    $fp = (Get-ReadyFingerprint -Ready $ready).ToLowerInvariant()
    if ([string]::IsNullOrWhiteSpace([string]$ctx.RecordedFingerprint) -or $fp -ne [string]$ctx.RecordedFingerprint) {
        return [pscustomobject]@{ Ok = $false; Reason = 'READY_FINGERPRINT_MISMATCH'; Detail = 'parked_ready_changed' }
    }
    if (-not [string]::IsNullOrWhiteSpace($ReadyFingerprint) -and $fp -ne $ReadyFingerprint.Trim().ToLowerInvariant()) {
        return [pscustomobject]@{ Ok = $false; Reason = 'READY_FINGERPRINT_MISMATCH'; Detail = 'operator_fingerprint' }
    }
    $split = Get-GitHubResidentDispatchParkedDeliverables -RepoRoot $root -JobId $JobId -Context $ctx
    if (-not [bool]$split.Ok) {
        return [pscustomobject]@{ Ok = $false; Reason = [string]$split.Reason; Detail = '' }
    }
    if (@($split.Foreign).Count -gt 0) {
        return [pscustomobject]@{ Ok = $false; Reason = 'FOREIGN_DIRT'; Detail = (@($split.Foreign) -join ',') }
    }
    $reportLow = ([string]$ctx.ReportRel).ToLowerInvariant()
    if (@($split.Deliverables | Where-Object { ([string]$_).ToLowerInvariant() -ne $reportLow }).Count -lt 1) {
        return [pscustomobject]@{ Ok = $false; Reason = 'NO_DELIVERABLES'; Detail = '' }
    }
    $recordedDelivEarly = ([string](Get-GitHubResidentDispatchProp $ctx.Rec 'post_approval_deliverable_fingerprint' '')).Trim().ToLowerInvariant()
    if (-not [string]::IsNullOrWhiteSpace($recordedDelivEarly)) {
        if (-not (Get-Command Get-FinalizerDeliverableFingerprint -ErrorAction SilentlyContinue)) {
            return [pscustomobject]@{ Ok = $false; Reason = 'HELPER_MISSING'; Detail = 'deliverable_fingerprint' }
        }
        $allowEarly = @()
        if ($ready.ContainsKey('allow_paths')) { $allowEarly = @($ready['allow_paths']) }
        $nowDelivEarly = ([string](Get-FinalizerDeliverableFingerprint -RepoRoot $root -Paths $allowEarly -ExcludeRel ([string]$ctx.ReportRel))).Trim().ToLowerInvariant()
        if ($nowDelivEarly -ne $recordedDelivEarly) {
            return [pscustomobject]@{ Ok = $false; Reason = 'DELIVERABLE_FINGERPRINT_MISMATCH'; Detail = 'deliverable_bytes_changed' }
        }
    }
    $blockedRaw = Get-GitHubResidentDispatchProp $ctx.Rec 'post_approval_blocked' $false
    $isBlocked = ($blockedRaw -eq $true -or [string]$blockedRaw -eq 'True' -or [string]$blockedRaw -eq 'true')
    $boundedRaw = Get-GitHubResidentDispatchProp $ctx.Rec 'finalization_wait_bounded' $false
    $isBounded = ($boundedRaw -eq $true -or [string]$boundedRaw -eq 'True' -or [string]$boundedRaw -eq 'true')
    $blockReason = [string](Get-GitHubResidentDispatchProp $ctx.Rec 'post_approval_block_reason' '')
    $driftBlocked = $isBounded -or ($isBlocked -and $blockReason -eq 'BASE_SHA_DRIFT')
    if ($driftBlocked) {
        $recordedDeliv = ([string](Get-GitHubResidentDispatchProp $ctx.Rec 'post_approval_deliverable_fingerprint' '')).Trim().ToLowerInvariant()
        if ([string]::IsNullOrWhiteSpace($recordedDeliv)) {
            return [pscustomobject]@{ Ok = $false; Reason = 'DELIVERABLE_FINGERPRINT_MISSING'; Detail = '' }
        }
        if (-not (Get-Command Get-FinalizerDeliverableFingerprint -ErrorAction SilentlyContinue)) {
            return [pscustomobject]@{ Ok = $false; Reason = 'HELPER_MISSING'; Detail = 'deliverable_fingerprint' }
        }
        $allowNow = @()
        if ($ready.ContainsKey('allow_paths')) { $allowNow = @($ready['allow_paths']) }
        $nowDeliv = ([string](Get-FinalizerDeliverableFingerprint -RepoRoot $root -Paths $allowNow -ExcludeRel ([string]$ctx.ReportRel))).Trim().ToLowerInvariant()
        if ($nowDeliv -ne $recordedDeliv) {
            return [pscustomobject]@{ Ok = $false; Reason = 'DELIVERABLE_FINGERPRINT_MISMATCH'; Detail = 'deliverable_bytes_changed' }
        }
        $tip = Get-GitHubResidentDispatchOriginTipSha -RepoRoot $root
        if (-not [bool]$tip.Ok -or [string]::IsNullOrWhiteSpace([string]$tip.Sha)) {
            return [pscustomobject]@{ Ok = $false; Reason = 'CANONICAL_TIP_UNREADABLE'; Detail = [string]$tip.Reason }
        }
        $tipSha = ([string]$tip.Sha).Trim().ToLowerInvariant()
        $headNow = Invoke-GitHubResidentDispatchGit -RepoRoot $root -GitArgs @('rev-parse', 'HEAD')
        if ($headNow.ExitCode -ne 0 -or [string]::IsNullOrWhiteSpace([string]$headNow.Text)) {
            return [pscustomobject]@{ Ok = $false; Reason = 'HEAD_RESOLVE_FAILED'; Detail = [string]$headNow.Text }
        }
        $headSha = ([string]$headNow.Text).Trim().ToLowerInvariant()
        if ($headSha -ne $tipSha) {
            $anc = Test-GitHubResidentDispatchRefAncestry -RepoRoot $root -Ancestor $headSha -Descendant $tipSha
            if (-not [bool]$anc.Ok) {
                return [pscustomobject]@{ Ok = $false; Reason = 'BASE_SHA_DRIFT'; Detail = [string]$anc.Reason }
            }
            $ff = Invoke-GitHubResidentDispatchGit -RepoRoot $root -GitArgs @('merge', '--ff-only', $tipSha)
            $headAfter = Invoke-GitHubResidentDispatchGit -RepoRoot $root -GitArgs @('rev-parse', 'HEAD')
            $afterSha = ''
            if ($headAfter.ExitCode -eq 0) { $afterSha = ([string]$headAfter.Text).Trim().ToLowerInvariant() }
            if ($ff.ExitCode -ne 0 -or $afterSha -ne $tipSha) {
                return [pscustomobject]@{ Ok = $false; Reason = 'FF_REFUSED'; Detail = [string]$ff.Text }
            }
        }
        $reportText = [System.IO.File]::ReadAllText($reportFull)
        if ($reportText -notmatch '(?m)^expected_base_sha:\s*\S+') {
            return [pscustomobject]@{ Ok = $false; Reason = 'EXPECTED_BASE_MISSING'; Detail = '' }
        }
        $rewritten = [regex]::Replace($reportText, '(?m)^expected_base_sha:\s*\S+', ('expected_base_sha: ' + $tipSha), 1)
        $utf8Ready = New-Object System.Text.UTF8Encoding $true
        [System.IO.File]::WriteAllText($reportFull, $rewritten, $utf8Ready)
        $raw2 = Get-Content -LiteralPath $reportFull -Raw -Encoding UTF8
        $parsed2 = Parse-ReadyForFinalizeReport -ReportText $raw2 -ExpectedJobId $JobId `
            -ExpectedWorkspace (Get-FinalizerNormalizedPath $root) -ExpectedRepo $script:PipelineFinalizerExpectedRepo
        if (-not $parsed2.Ok) {
            return [pscustomobject]@{ Ok = $false; Reason = ('READY_' + [string]$parsed2.Reason); Detail = 'rebase' }
        }
        $ready2 = @{}
        foreach ($k in $parsed2.Data.Keys) { $ready2[$k] = $parsed2.Data[$k] }
        $fp = (Get-ReadyFingerprint -Ready $ready2).ToLowerInvariant()
        if (-not (Get-Command Invoke-JobPostApprovalContinuationForJob -ErrorAction SilentlyContinue)) {
            $cont = Join-Path $PSScriptRoot 'JobPostApprovalContinuationCommon.ps1'
            if (-not (Test-Path -LiteralPath $cont)) {
                return [pscustomobject]@{ Ok = $false; Reason = 'HELPER_MISSING'; Detail = 'continuation' }
            }
            . $cont
        }
        $recNow = Read-JobIntakeJobRecord -RepoRoot $root -JobId $JobId
        [void](Save-JobPostApprovalContinuationPatch -RepoRoot $root -JobId $JobId -Rec $recNow -Patch @{
                post_approval_ready_fingerprint       = $fp
                post_approval_blocked                 = $false
                post_approval_block_reason            = ''
                finalization_wait_count               = 0
                finalization_wait_fingerprint         = ''
                finalization_wait_bounded             = $false
            })
        $decisionSource = [string]$DecisionSource
        if ([string]::IsNullOrWhiteSpace($decisionSource)) {
        $decPathExisting = Get-PublicationDecisionPath $root $JobId
        if (Test-Path -LiteralPath $decPathExisting) {
            try {
                $oldDec = Get-Content -LiteralPath $decPathExisting -Raw -Encoding UTF8 | ConvertFrom-Json
                if ($null -ne $oldDec.PSObject.Properties['decision_source']) {
                    $decisionSource = [string]$oldDec.decision_source
                }
            }
            catch { $decisionSource = '' }
        }
        }
        $path = Write-PublicationDecisionRecord -RepoRoot $root -JobId $JobId -ReadyFingerprint $fp `
            -JobSha256 ([string]$ctx.LiveSha) -ReportRel ([string]$ctx.ReportRel) -DecisionSource $decisionSource
        $run = Invoke-JobPostApprovalContinuationForJob -RepoRoot $root -JobId $JobId `
            -Rec (Read-JobIntakeJobRecord -RepoRoot $root -JobId $JobId)
        Write-GitHubResidentDispatchLog -RepoRoot $root -Message (
            'PUBLISH_REBASE job={0} tip={1} ready_fp={2} status={3} reason={4}' -f `
                $JobId, $tipSha, $fp, [string]$run.Status, [string]$run.Reason)
        if ([string]$run.Status -ne 'VERIFIED') {
            return [pscustomobject]@{
                Ok = $false; Reason = [string]$run.Reason; Detail = [string]$run.Status
                JobId = $JobId; ReadyFingerprint = $fp; DecisionPath = $path
                Deliverables = @($split.Deliverables)
            }
        }
        return [pscustomobject]@{
            Ok = $true; Reason = 'PUBLISH_REBASE_FINALIZED'; Detail = ''
            JobId = $JobId; ReadyFingerprint = $fp; DecisionPath = $path
            Deliverables = @($split.Deliverables)
        }
    }
    $path = Write-PublicationDecisionRecord -RepoRoot $root -JobId $JobId -ReadyFingerprint $fp `
        -JobSha256 ([string]$ctx.LiveSha) -ReportRel ([string]$ctx.ReportRel) -DecisionSource $DecisionSource
    Write-GitHubResidentDispatchLog -RepoRoot $root -Message (
        'PUBLISH_DECISION job={0} hash={1} ready_fp={2}' -f $JobId, [string]$ctx.LiveSha, $fp)
    return [pscustomobject]@{
        Ok = $true; Reason = 'PUBLISH_DECISION_WRITTEN'; Detail = ''
        JobId = $JobId; ReadyFingerprint = $fp; DecisionPath = $path
        Deliverables = @($split.Deliverables)
    }
}

function Get-PublicationReleaseOfferDir {
    param([Parameter(Mandatory = $true)][string]$RepoRoot)
    $dir = Join-Path (Get-GitHubResidentDispatchDir -RepoRoot $RepoRoot) 'publication-release-offers'
    if (-not (Test-Path -LiteralPath $dir)) {
        New-Item -ItemType Directory -Force -Path $dir | Out-Null
    }
    return $dir
}

function Get-PublicationReleaseOfferPath {
    param([Parameter(Mandatory = $true)][string]$RepoRoot, [Parameter(Mandatory = $true)][string]$JobId)
    return (Join-Path (Get-PublicationReleaseOfferDir -RepoRoot $RepoRoot) ($JobId + '.json'))
}

function New-PublicationReleaseToken {
    $bytes = New-Object byte[] 8
    $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
    try { $rng.GetBytes($bytes) }
    finally { $rng.Dispose() }
    return ([System.BitConverter]::ToString($bytes).Replace('-', '').ToLowerInvariant())
}

function Read-PublicationReleaseOffer {
    param([Parameter(Mandatory = $true)][string]$RepoRoot, [Parameter(Mandatory = $true)][string]$JobId)
    if (-not (Get-Command Test-PublicationDecisionJobIdSafe -ErrorAction SilentlyContinue)) { return $null }
    if (-not (Test-PublicationDecisionJobIdSafe $JobId)) { return $null }
    $path = Get-PublicationReleaseOfferPath -RepoRoot $RepoRoot -JobId $JobId
    if (-not (Test-Path -LiteralPath $path)) { return $null }
    try { return (Get-Content -LiteralPath $path -Raw -Encoding UTF8 | ConvertFrom-Json) }
    catch { return $null }
}

function Find-PublicationReleaseOfferByToken {
    param(
        [Parameter(Mandatory = $true)][string]$RepoRoot,
        [Parameter(Mandatory = $true)][string]$Action,
        [Parameter(Mandatory = $true)][string]$Token
    )
    $dir = Get-PublicationReleaseOfferDir -RepoRoot $RepoRoot
    $field = if ($Action -eq 'publish') { 'publish_token' } else { 'discard_token' }
    foreach ($file in @(Get-ChildItem -LiteralPath $dir -Filter '*.json' -File -ErrorAction SilentlyContinue)) {
        try {
            $obj = Get-Content -LiteralPath $file.FullName -Raw -Encoding UTF8 | ConvertFrom-Json
        }
        catch { continue }
        if ($null -eq $obj) { continue }
        $got = ''
        if ($null -ne $obj.PSObject.Properties[$field]) { $got = [string]$obj.$field }
        if ($got -eq $Token) { return $obj }
    }
    return $null
}

function Get-PublicationReleaseReplyMarkupJson {
    param([Parameter(Mandatory = $true)][string]$PublishToken, [Parameter(Mandatory = $true)][string]$DiscardToken)
    $markup = @{
        inline_keyboard = @(
            ,@(
                @{ text = 'Publish'; callback_data = ('yp:' + $PublishToken) },
                @{ text = 'Discard'; callback_data = ('yd:' + $DiscardToken) }
            )
        )
    }
    return ($markup | ConvertTo-Json -Compress -Depth 6)
}

function Send-PublicationReleaseOffer {
    <#
      DISPATCH-084: one live Publish/Discard offer for this parked job.
      A later call for the same job replaces the tokens. The park sentence is unchanged;
      this is the dedicated notice immediately after it.
    #>
    param([Parameter(Mandatory = $true)][string]$RepoRoot, [Parameter(Mandatory = $true)][string]$JobId)
    $root = (Resolve-Path -LiteralPath $RepoRoot).Path
    $ctx = Get-GitHubResidentDispatchParkedJobContext -RepoRoot $root -JobId $JobId
    if (-not [bool]$ctx.Ok) {
        return [pscustomobject]@{ Ok = $false; Reason = [string]$ctx.Reason; JobId = $JobId }
    }
    if ([string]::IsNullOrWhiteSpace([string]$ctx.RecordedFingerprint)) {
        return [pscustomobject]@{ Ok = $false; Reason = 'READY_FINGERPRINT_MISSING'; JobId = $JobId }
    }
    $publishToken = New-PublicationReleaseToken
    $discardToken = New-PublicationReleaseToken
    $rec = [ordered]@{
        job_id            = $JobId
        ready_fingerprint = ([string]$ctx.RecordedFingerprint).ToLowerInvariant()
        publish_token     = $publishToken
        discard_token     = $discardToken
        created_at        = (Get-GitHubResidentDispatchUtcNow).ToString('o')
    }
    $path = Get-PublicationReleaseOfferPath -RepoRoot $root -JobId $JobId
    Save-GitHubResidentDispatchJson -Path $path -Object $rec
    $markup = Get-PublicationReleaseReplyMarkupJson -PublishToken $publishToken -DiscardToken $discardToken
    $notice = Send-GitHubResidentDispatchLifecycleNotice -RepoRoot $root -Kind 'RELEASE_DECISION' -JobId $JobId `
        -Detail 'Publish or discard this parked job from here.' `
        -CaptureName ('publication-release-{0}.capture.json' -f $JobId) `
        -LogTag 'PUBLICATION_RELEASE_OFFER' -ReplyMarkupJson $markup -RecordSentCoordinates
    Write-GitHubResidentDispatchLog -RepoRoot $root -Message (
        'PUBLICATION_RELEASE_OFFER job={0} ready_fp={1} send={2}' -f $JobId, [string]$rec.ready_fingerprint, [string]$notice.Reason)
    return [pscustomobject]@{
        Ok = $true; Reason = 'OFFERED'; JobId = $JobId; Path = $path
        PublishToken = $publishToken; DiscardToken = $discardToken
    }
}

function Write-PublicationReleaseRefusal {
    param(
        [Parameter(Mandatory = $true)][string]$RepoRoot,
        [string]$JobId = '',
        [string]$Action = '',
        [Parameter(Mandatory = $true)][string]$Reason
    )
    if ([string]::IsNullOrWhiteSpace($RepoRoot)) { return }
    Write-GitHubResidentDispatchLog -RepoRoot $RepoRoot -Message (
        'PUBLICATION_RELEASE_NOT_HONORED job={0} action={1} reason={2}' -f $JobId, $Action, $Reason)
}

function Invoke-PublicationReleaseFromTelegram {
    <#
      DISPATCH-084: remote Publish/Discard. Fingerprint check and decision writing stay in
      Publish-GitHubResidentReadyJobDecision / Discard-GitHubResidentReadyJob.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$RepoRoot,
        [Parameter(Mandatory = $true)][string]$Action,
        [Parameter(Mandatory = $true)][string]$Token,
        [string]$SelectedJobId = ''
    )
    $root = (Resolve-Path -LiteralPath $RepoRoot).Path
    $refuse = {
        param([string]$Reason, [string]$Job)
        return [pscustomobject]@{ Ok = $false; Honored = $false; Reason = $Reason; JobId = $Job; Acted = $false }
    }
    if ($Action -ne 'publish' -and $Action -ne 'discard') {
        Write-PublicationReleaseRefusal -RepoRoot $root -JobId '' -Action $Action -Reason 'RELEASE_ACTION_INVALID'
        return (& $refuse 'RELEASE_ACTION_INVALID' '')
    }
    $offer = Find-PublicationReleaseOfferByToken -RepoRoot $root -Action $Action -Token $Token
    if ($null -eq $offer) {
        Write-PublicationReleaseRefusal -RepoRoot $root -JobId '' -Action $Action -Reason 'RELEASE_NOT_OFFERED'
        return (& $refuse 'RELEASE_NOT_OFFERED' '')
    }
    $jobId = [string]$offer.job_id
    if (-not [string]::IsNullOrWhiteSpace($SelectedJobId) -and $SelectedJobId -ne $jobId) {
        Write-PublicationReleaseRefusal -RepoRoot $root -JobId $jobId -Action $Action -Reason 'OTHER_JOB'
        return (& $refuse 'OTHER_JOB' $jobId)
    }
    $live = Read-PublicationReleaseOffer -RepoRoot $root -JobId $jobId
    $liveToken = ''
    if ($null -ne $live) {
        $field = if ($Action -eq 'publish') { 'publish_token' } else { 'discard_token' }
        if ($null -ne $live.PSObject.Properties[$field]) { $liveToken = [string]$live.$field }
    }
    if ($liveToken -ne $Token) {
        Write-PublicationReleaseRefusal -RepoRoot $root -JobId $jobId -Action $Action -Reason 'STALE_OFFER'
        return (& $refuse 'STALE_OFFER' $jobId)
    }
    $decided = $false
    if (Get-Command Test-PublicationDecisionDiscarded -ErrorAction SilentlyContinue) {
        if (Test-PublicationDecisionDiscarded -RepoRoot $root -JobId $jobId) { $decided = $true }
    }
    if (-not $decided -and (Get-Command Get-PublicationDecisionPath -ErrorAction SilentlyContinue)) {
        if (Test-Path -LiteralPath (Get-PublicationDecisionPath $root $jobId)) { $decided = $true }
    }
    if ($decided) {
        Write-GitHubResidentDispatchLog -RepoRoot $root -Message (
            'PUBLICATION_RELEASE_ALREADY_DECIDED job={0} action={1}' -f $jobId, $Action)
        Write-PublicationReleaseRefusal -RepoRoot $root -JobId $jobId -Action $Action -Reason 'ALREADY_DECIDED'
        return [pscustomobject]@{ Ok = $true; Honored = $false; Reason = 'ALREADY_DECIDED'; JobId = $jobId; Acted = $false }
    }
    $ctx = Get-GitHubResidentDispatchParkedJobContext -RepoRoot $root -JobId $jobId
    if (-not [bool]$ctx.Ok) {
        Write-PublicationReleaseRefusal -RepoRoot $root -JobId $jobId -Action $Action -Reason ([string]$ctx.Reason)
        return (& $refuse ([string]$ctx.Reason) $jobId)
    }
    $offeredFp = ''
    if ($null -ne $offer.PSObject.Properties['ready_fingerprint']) { $offeredFp = [string]$offer.ready_fingerprint }
    if ([string]::IsNullOrWhiteSpace($offeredFp) -or $offeredFp.ToLowerInvariant() -ne ([string]$ctx.RecordedFingerprint).ToLowerInvariant()) {
        Write-PublicationReleaseRefusal -RepoRoot $root -JobId $jobId -Action $Action -Reason 'OFFER_FINGERPRINT'
        return (& $refuse 'OFFER_FINGERPRINT' $jobId)
    }
    if ($Action -eq 'publish') {
        $published = Publish-GitHubResidentReadyJobDecision -RepoRoot $root -JobId $jobId -DecisionSource 'telegram'
        if (-not [bool]$published.Ok) {
            $why = [string]$published.Reason
            Write-PublicationReleaseRefusal -RepoRoot $root -JobId $jobId -Action $Action -Reason $why
            if ($why -match 'FINGERPRINT_MISMATCH') {
                [void](Send-GitHubResidentDispatchLifecycleNotice -RepoRoot $root -Kind 'BLOCKED' -JobId $jobId `
                        -Detail ('Publication refused: {0}' -f $why) `
                        -CaptureName ('publication-release-blocked-{0}.capture.json' -f $jobId) `
                        -LogTag 'PUBLICATION_RELEASE_BLOCKED')
            }
            return [pscustomobject]@{ Ok = $false; Honored = $true; Reason = $why; JobId = $jobId; Acted = $false }
        }
        return [pscustomobject]@{ Ok = $true; Honored = $true; Reason = [string]$published.Reason; JobId = $jobId; Acted = $true }
    }
    $discarded = Discard-GitHubResidentReadyJob -RepoRoot $root -JobId $jobId
    if (-not [bool]$discarded.Ok) {
        Write-PublicationReleaseRefusal -RepoRoot $root -JobId $jobId -Action $Action -Reason ([string]$discarded.Reason)
        return [pscustomobject]@{ Ok = $false; Honored = $true; Reason = [string]$discarded.Reason; JobId = $jobId; Acted = $false }
    }
    return [pscustomobject]@{ Ok = $true; Honored = $true; Reason = 'DISCARDED'; JobId = $jobId; Acted = $true }
}

function Test-GitHubResidentDispatchDiscardPathSafe {
    <# Repo-relative, no traversal, resolves inside RepoRoot, no reparse point on the way. #>
    param([Parameter(Mandatory = $true)][string]$RepoRoot, [Parameter(Mandatory = $true)][string]$RelPath)
    $chk = Test-GitHubResidentDispatchAllowTokenInterpretable -Token $RelPath
    if (-not $chk.Ok) { return $false }
    $rootFull = [System.IO.Path]::GetFullPath($RepoRoot).TrimEnd('\') + '\'
    $full = [System.IO.Path]::GetFullPath((Join-Path $RepoRoot (([string]$chk.Token) -replace '/', '\')))
    if (-not $full.StartsWith($rootFull, [System.StringComparison]::OrdinalIgnoreCase)) { return $false }
    $cur = $rootFull.TrimEnd('\')
    foreach ($seg in @(([string]$chk.Token) -split '/')) {
        if ([string]::IsNullOrWhiteSpace($seg)) { continue }
        $cur = Join-Path $cur $seg
        if (-not (Test-Path -LiteralPath $cur)) { break }
        $item = Get-Item -LiteralPath $cur -Force
        if (($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) { return $false }
    }
    return $true
}

function Discard-GitHubResidentReadyJob {
    <#
      Operator-only (DISPATCH-027): undo a parked Job. Restores tracked deliverables to HEAD,
      removes untracked deliverables + the READY report, writes the discard record, and
      reconciles intake / queue / runner to DISCARDED. Stop = unsafe restore (nothing mutated
      when detected before the discard record; otherwise publication stays blocked).
    #>
    param(
        [Parameter(Mandatory = $true)][string]$RepoRoot,
        [Parameter(Mandatory = $true)][string]$JobId
    )
    $root = (Resolve-Path -LiteralPath $RepoRoot).Path
    if (-not (Get-Command Write-PublicationDiscardRecord -ErrorAction SilentlyContinue)) {
        return [pscustomobject]@{ Ok = $false; Stop = $false; Reason = 'HELPER_MISSING'; Detail = '' }
    }
    if (-not (Test-PublicationDecisionJobIdSafe $JobId)) {
        return [pscustomobject]@{ Ok = $false; Stop = $false; Reason = 'JOB_ID_INVALID'; Detail = '' }
    }
    if (Test-PublicationDecisionDiscarded -RepoRoot $root -JobId $JobId) {
        return [pscustomobject]@{ Ok = $false; Stop = $false; Reason = 'ALREADY_DISCARDED'; Detail = '' }
    }
    if (Test-Path -LiteralPath (Get-PublicationDecisionPath $root $JobId)) {
        return [pscustomobject]@{ Ok = $false; Stop = $false; Reason = 'PUBLICATION_ALREADY_DECIDED'; Detail = '' }
    }
    $ctx = Get-GitHubResidentDispatchParkedJobContext -RepoRoot $root -JobId $JobId
    if (-not [bool]$ctx.Ok) {
        return [pscustomobject]@{ Ok = $false; Stop = $false; Reason = [string]$ctx.Reason; Detail = [string]$ctx.Detail }
    }
    $hash = [string]$ctx.LiveSha

    $state = Read-GitHubResidentDispatchState -RepoRoot $root
    if ([string](Get-GitHubResidentDispatchProp $state 'selected_job_id' '') -ceq $JobId) {
        $own = Test-GitHubResidentDispatchOwnedChild -RepoRoot $root -State $state
        if ([bool]$own.Alive -or [string]$own.Certainty -eq 'UNKNOWN') {
            return [pscustomobject]@{ Ok = $false; Stop = $false; Reason = 'CHILD_ALIVE'; Detail = [string]$own.Reason }
        }
    }
    $runnerJob = ''
    $runnerStatus = ''
    if ((Get-Command Get-ReadyRunnerStatePath -ErrorAction SilentlyContinue) -and
        (Get-Command Read-ReadyRunnerState -ErrorAction SilentlyContinue)) {
        $rs = Read-ReadyRunnerState -Path (Get-ReadyRunnerStatePath -Repo $root)
        $runnerJob = [string]$rs['job_id']
        $runnerStatus = [string]$rs['status']
    }
    if ($runnerJob -ceq $JobId) {
        if ($runnerStatus -in @('FINALIZED', 'ALREADY_FINALIZED')) {
            return [pscustomobject]@{ Ok = $false; Stop = $false; Reason = 'ALREADY_FINALIZED'; Detail = '' }
        }
        if ($runnerStatus -ne 'IDLE' -and -not $runnerStatus.StartsWith('BLOCKED')) {
            return [pscustomobject]@{ Ok = $false; Stop = $false; Reason = 'RUNNER_IN_FLIGHT'; Detail = $runnerStatus }
        }
    }
    if ((Get-Command Read-FinalizerState -ErrorAction SilentlyContinue) -and
        (Get-Command Get-FinalizerStatePath -ErrorAction SilentlyContinue)) {
        $fs = Read-FinalizerState -Path (Get-FinalizerStatePath -Repo $root)
        $fJob = ''
        $fStat = ''
        if ($fs -is [System.Collections.IDictionary]) {
            if ($fs.Contains('job_id')) { $fJob = [string]$fs['job_id'] }
            if ($fs.Contains('status')) { $fStat = [string]$fs['status'] }
        }
        if ($fJob -ceq $JobId -and $fStat -in @('FINALIZED', 'COMMITTED_LOCAL')) {
            return [pscustomobject]@{ Ok = $false; Stop = $false; Reason = 'ALREADY_FINALIZED'; Detail = 'finalizer_state' }
        }
    }

    $split = Get-GitHubResidentDispatchParkedDeliverables -RepoRoot $root -JobId $JobId -Context $ctx
    if (-not [bool]$split.Ok) {
        return [pscustomobject]@{ Ok = $false; Stop = $true; Reason = [string]$split.Reason; Detail = '' }
    }
    # Plan every path before mutating anything.
    $plan = New-Object System.Collections.Generic.List[object]
    foreach ($rel in @($split.Deliverables)) {
        if (-not (Test-GitHubResidentDispatchDiscardPathSafe -RepoRoot $root -RelPath $rel)) {
            return [pscustomobject]@{ Ok = $false; Stop = $true; Reason = 'UNSAFE_PATH'; Detail = $rel }
        }
        $inHead = Invoke-GitHubResidentDispatchGit -RepoRoot $root -GitArgs @('cat-file', '-e', ('HEAD:' + $rel))
        if ([int]$inHead.ExitCode -eq 0) {
            [void]$plan.Add([pscustomobject]@{ Rel = $rel; Action = 'restore' })
            continue
        }
        $inIndex = Invoke-GitHubResidentDispatchGit -RepoRoot $root -GitArgs @('ls-files', '--error-unmatch', '--', $rel)
        if ([int]$inIndex.ExitCode -eq 0) {
            return [pscustomobject]@{ Ok = $false; Stop = $true; Reason = 'INDEX_ONLY_PATH'; Detail = $rel }
        }
        $full = Join-Path $root ($rel -replace '/', '\')
        if (Test-Path -LiteralPath $full -PathType Container) {
            return [pscustomobject]@{ Ok = $false; Stop = $true; Reason = 'UNSAFE_PATH'; Detail = $rel }
        }
        [void]$plan.Add([pscustomobject]@{ Rel = $rel; Action = 'remove' })
    }

    $fpRec = [string]$ctx.RecordedFingerprint
    $restored = @($plan | Where-Object { $_.Action -eq 'restore' } | ForEach-Object { [string]$_.Rel })
    $removed = @($plan | Where-Object { $_.Action -eq 'remove' } | ForEach-Object { [string]$_.Rel })
    # Discard record first: from here on the Job can never be published, even if a step below stops.
    $recPath = Write-PublicationDiscardRecord -RepoRoot $root -JobId $JobId -JobSha256 $hash `
        -ReadyFingerprint $fpRec -ReportRel ([string]$ctx.ReportRel) -RestoredPaths $restored -RemovedPaths $removed

    foreach ($step in @($plan.ToArray())) {
        $rel = [string]$step.Rel
        if ([string]$step.Action -eq 'restore') {
            $co = Invoke-GitHubResidentDispatchGit -RepoRoot $root -GitArgs @('checkout', 'HEAD', '--', $rel)
            if ([int]$co.ExitCode -ne 0) {
                return [pscustomobject]@{ Ok = $false; Stop = $true; Reason = 'GIT_RESTORE_FAILED'; Detail = $rel; DiscardRecord = $recPath }
            }
        }
        else {
            try { Remove-Item -LiteralPath (Join-Path $root ($rel -replace '/', '\')) -Force -ErrorAction Stop }
            catch {
                return [pscustomobject]@{ Ok = $false; Stop = $true; Reason = 'REMOVE_FAILED'; Detail = $rel; DiscardRecord = $recPath }
            }
        }
    }
    $after = Get-GitHubResidentDispatchParkedDeliverables -RepoRoot $root -JobId $JobId -Context $ctx
    if (-not [bool]$after.Ok -or @($after.Deliverables).Count -gt 0) {
        return [pscustomobject]@{
            Ok = $false; Stop = $true; Reason = 'RESTORE_INCOMPLETE'
            Detail = (@($after.Deliverables) -join ','); DiscardRecord = $recPath
        }
    }

    $now = (Get-GitHubResidentDispatchUtcNow).ToString('o')
    $h = [ordered]@{}
    foreach ($p in $ctx.Rec.PSObject.Properties) { $h[$p.Name] = $p.Value }
    $h['lifecycle'] = 'DISCARDED'
    $h['discarded_at'] = $now
    $h['discard_reason'] = 'OPERATOR_DISCARD'
    Save-JobIntakeJobRecord -RepoRoot $root -JobId $JobId -Rec $h

    $queue = Read-GitHubResidentDispatchQueue -RepoRoot $root
    if ($null -ne (Find-GitHubResidentDispatchQueueItem -Queue $queue -JobId $JobId -ContentSha256 $hash)) {
        $queue = Update-GitHubResidentDispatchQueueItemFields -Queue $queue -JobId $JobId -ContentSha256 $hash -Set @{
            status             = 'terminal'
            terminal_lifecycle = 'DISCARDED'
            block_reason       = 'PUBLICATION_DISCARDED'
            discarded_at       = $now
        }
        Save-GitHubResidentDispatchQueue -RepoRoot $root -Queue $queue
    }
    $state = Read-GitHubResidentDispatchState -RepoRoot $root
    if ([string](Get-GitHubResidentDispatchProp $state 'selected_job_id' '') -ceq $JobId) {
        $cleared = Clear-GitHubResidentDispatchSelectionFields -State $state
        $ch = ConvertTo-GitHubResidentDispatchHashtable $cleared
        if ([string]$ch['status'] -ne 'SHUTDOWN') { $ch['status'] = 'ACTIVE' }
        $ch['reason'] = 'SELECTION_DISCARDED'
        Save-GitHubResidentDispatchState -RepoRoot $root -State $ch
    }
    if ($runnerJob -ceq $JobId -and (Get-Command New-EmptyReadyRunnerState -ErrorAction SilentlyContinue) -and
        (Get-Command Save-ReadyRunnerState -ErrorAction SilentlyContinue)) {
        Save-ReadyRunnerState -Path (Get-ReadyRunnerStatePath -Repo $root) -State (New-EmptyReadyRunnerState)
    }
    Write-GitHubResidentDispatchLog -RepoRoot $root -Message (
        'PUBLICATION_DISCARDED job={0} hash={1} restored={2} removed={3}' -f $JobId, $hash, $restored.Count, $removed.Count)
    return [pscustomobject]@{
        Ok = $true; Stop = $false; Reason = 'DISCARDED'; Detail = ''
        JobId = $JobId; RestoredPaths = $restored; RemovedPaths = $removed; DiscardRecord = $recPath
    }
}

function Clear-PublicationReleaseNoticeKeyboard {
    <#
      DISPATCH-088: best-effort editMessageReplyMarkup with an empty keyboard.
      Never throws. Missing coordinates and API errors are logged and ignored.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$RepoRoot,
        [Parameter(Mandatory = $true)][string]$JobId
    )
    $token = $null
    try {
        $capPath = Join-Path (Get-GitHubResidentDispatchDir -RepoRoot $RepoRoot) ('publication-release-' + $JobId + '.capture.json')
        if (-not (Test-Path -LiteralPath $capPath -PathType Leaf)) {
            Write-GitHubResidentDispatchLog -RepoRoot $RepoRoot -Message (
                'PUBLICATION_RELEASE_KEYBOARD job={0} result=SKIPPED reason=CAPTURE_MISSING' -f $JobId)
            return
        }
        $cap = Get-Content -LiteralPath $capPath -Raw -Encoding UTF8 | ConvertFrom-Json
        $chat = $null
        $mid = $null
        try {
            if ($null -ne $cap.PSObject.Properties['chat_id']) { $chat = $cap.chat_id }
            if ($null -ne $cap.PSObject.Properties['message_id']) { $mid = $cap.message_id }
        }
        catch { $chat = $null; $mid = $null }
        $chatText = ''
        $midText = ''
        if ($null -ne $chat) { $chatText = ([string]$chat).Trim() }
        if ($null -ne $mid) { $midText = ([string]$mid).Trim() }
        if ([string]::IsNullOrWhiteSpace($chatText) -or [string]::IsNullOrWhiteSpace($midText)) {
            Write-GitHubResidentDispatchLog -RepoRoot $RepoRoot -Message (
                'PUBLICATION_RELEASE_KEYBOARD job={0} result=SKIPPED reason=COORDINATES_MISSING' -f $JobId)
            return
        }
        $markup = '{"inline_keyboard":[]}'
        if ($null -ne $script:GitHubResidentDispatchReleaseKeyboardInvoker) {
            $inv = & $script:GitHubResidentDispatchReleaseKeyboardInvoker $RepoRoot $JobId $chatText $midText $markup
            $invOk = $false
            $invReason = ''
            if ($null -ne $inv) {
                try { $invOk = [bool]$inv.Ok } catch { $invOk = $false }
                try { $invReason = [string]$inv.Reason } catch { $invReason = '' }
            }
            if (-not $invOk) {
                if ([string]::IsNullOrWhiteSpace($invReason)) { $invReason = 'EDIT_FAILED' }
                Write-GitHubResidentDispatchLog -RepoRoot $RepoRoot -Message (
                    'PUBLICATION_RELEASE_KEYBOARD job={0} result=FAILED reason={1}' -f $JobId, $invReason)
                return
            }
            Write-GitHubResidentDispatchLog -RepoRoot $RepoRoot -Message (
                'PUBLICATION_RELEASE_KEYBOARD job={0} result=EDITED reason=' -f $JobId)
            return
        }
        $sink = [Environment]::GetEnvironmentVariable('RELEASE_KEYBOARD_EDIT_SINK')
        if (-not [string]::IsNullOrWhiteSpace($sink)) {
            $utf8Sink = New-Object System.Text.UTF8Encoding $false
            [System.IO.File]::AppendAllText($sink, ($JobId + "`t" + $chatText + "`t" + $midText + "`t" + $markup + "`n"), $utf8Sink)
            if ([Environment]::GetEnvironmentVariable('RELEASE_KEYBOARD_EDIT_FAIL') -eq '1') {
                Write-GitHubResidentDispatchLog -RepoRoot $RepoRoot -Message (
                    'PUBLICATION_RELEASE_KEYBOARD job={0} result=FAILED reason=API_ERROR' -f $JobId)
                return
            }
            Write-GitHubResidentDispatchLog -RepoRoot $RepoRoot -Message (
                'PUBLICATION_RELEASE_KEYBOARD job={0} result=EDITED reason=' -f $JobId)
            return
        }
        if ($chatText -notmatch '^-?\d+$' -or $midText -notmatch '^\d+$') {
            Write-GitHubResidentDispatchLog -RepoRoot $RepoRoot -Message (
                'PUBLICATION_RELEASE_KEYBOARD job={0} result=FAILED reason=COORDINATES_INVALID' -f $JobId)
            return
        }
        if (Get-Command Get-PipelineEnvValue -ErrorAction SilentlyContinue) {
            $token = [string](Get-PipelineEnvValue 'TELEGRAM_BOT_TOKEN')
        }
        if ([string]::IsNullOrWhiteSpace($token)) {
            Write-GitHubResidentDispatchLog -RepoRoot $RepoRoot -Message (
                'PUBLICATION_RELEASE_KEYBOARD job={0} result=FAILED reason=TELEGRAM_ENV_MISSING' -f $JobId)
            return
        }
        $body = '{"chat_id":' + $chatText + ',"message_id":' + $midText + ',"reply_markup":{"inline_keyboard":[]}}'
        $utf8 = New-Object System.Text.UTF8Encoding $false
        $bytes = $utf8.GetBytes($body)
        $uri = 'https://api.telegram.org/bot' + $token + '/editMessageReplyMarkup'
        $req = [System.Net.HttpWebRequest]::Create($uri)
        $req.Method = 'POST'
        $req.ContentType = 'application/json; charset=utf-8'
        $req.Timeout = 8000
        $req.ReadWriteTimeout = 8000
        $stream = $req.GetRequestStream()
        $stream.Write($bytes, 0, $bytes.Length)
        $stream.Close()
        $resp = $req.GetResponse()
        $reader = New-Object System.IO.StreamReader($resp.GetResponseStream(), [System.Text.Encoding]::UTF8)
        $respText = $reader.ReadToEnd()
        $reader.Close()
        $resp.Close()
        $parsed = $respText | ConvertFrom-Json
        $apiOk = $false
        try { $apiOk = ($parsed.ok -eq $true) } catch { $apiOk = $false }
        if ($apiOk) {
            Write-GitHubResidentDispatchLog -RepoRoot $RepoRoot -Message (
                'PUBLICATION_RELEASE_KEYBOARD job={0} result=EDITED reason=' -f $JobId)
            return
        }
        $why = 'TELEGRAM_API_NOT_OK'
        try {
            if (-not [string]::IsNullOrWhiteSpace([string]$parsed.description)) {
                $why = ([string]$parsed.description) -replace '[^A-Za-z0-9:_ .-]', ''
                $why = ($why -replace '\s+', '_')
            }
        }
        catch { $why = 'TELEGRAM_API_NOT_OK' }
        if ([string]::IsNullOrWhiteSpace($why)) { $why = 'TELEGRAM_API_NOT_OK' }
        if ($why.Length -gt 80) { $why = $why.Substring(0, 80) }
        Write-GitHubResidentDispatchLog -RepoRoot $RepoRoot -Message (
            'PUBLICATION_RELEASE_KEYBOARD job={0} result=FAILED reason={1}' -f $JobId, $why)
    }
    catch {
        $why = 'EDIT_REQUEST_FAILED'
        try {
            $web = $_.Exception
            if ($web -is [System.Net.WebException] -and $null -ne $web.Response) {
                $errReader = New-Object System.IO.StreamReader($web.Response.GetResponseStream(), [System.Text.Encoding]::UTF8)
                $errText = $errReader.ReadToEnd()
                $errReader.Close()
                $errObj = $errText | ConvertFrom-Json
                if (-not [string]::IsNullOrWhiteSpace([string]$errObj.description)) {
                    $why = ([string]$errObj.description) -replace '[^A-Za-z0-9:_ .-]', ''
                    $why = ($why -replace '\s+', '_')
                }
            }
        }
        catch { $why = 'EDIT_REQUEST_FAILED' }
        if ([string]::IsNullOrWhiteSpace($why)) { $why = 'EDIT_REQUEST_FAILED' }
        if ($why.Length -gt 80) { $why = $why.Substring(0, 80) }
        try {
            Write-GitHubResidentDispatchLog -RepoRoot $RepoRoot -Message (
                'PUBLICATION_RELEASE_KEYBOARD job={0} result=FAILED reason={1}' -f $JobId, $why)
        }
        catch { }
    }
    finally {
        $token = $null
    }
}

# DISPATCH-088: the decision bodies above are unchanged. These wrappers run only after
# this call creates the decision record, then ask for the keyboard to be removed.
# The original result is returned as-is. A refused call does not create a record, so it does not edit.
$script:Dispatch088PublishCore = ${function:Publish-GitHubResidentReadyJobDecision}
function Publish-GitHubResidentReadyJobDecision {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$RepoRoot,
        [Parameter(Mandatory = $true)][string]$JobId,
        [string]$ReadyFingerprint = '',
        [string]$DecisionSource = ''
    )
    $had = $false
    try {
        if (Get-Command Get-PublicationDecisionPath -ErrorAction SilentlyContinue) {
            $had = Test-Path -LiteralPath (Get-PublicationDecisionPath $RepoRoot $JobId)
        }
    }
    catch { $had = $false }
    $result = & $script:Dispatch088PublishCore -RepoRoot $RepoRoot -JobId $JobId -ReadyFingerprint $ReadyFingerprint -DecisionSource $DecisionSource
    $now = $false
    try {
        if (Get-Command Get-PublicationDecisionPath -ErrorAction SilentlyContinue) {
            $now = Test-Path -LiteralPath (Get-PublicationDecisionPath $RepoRoot $JobId)
        }
    }
    catch { $now = $false }
    if (-not $had -and $now) {
        try { Clear-PublicationReleaseNoticeKeyboard -RepoRoot $RepoRoot -JobId $JobId } catch { }
    }
    return $result
}

$script:Dispatch088DiscardCore = ${function:Discard-GitHubResidentReadyJob}
function Discard-GitHubResidentReadyJob {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$RepoRoot,
        [Parameter(Mandatory = $true)][string]$JobId
    )
    $had = $false
    try {
        if (Get-Command Test-PublicationDecisionDiscarded -ErrorAction SilentlyContinue) {
            $had = [bool](Test-PublicationDecisionDiscarded -RepoRoot $RepoRoot -JobId $JobId)
        }
    }
    catch { $had = $false }
    $result = & $script:Dispatch088DiscardCore -RepoRoot $RepoRoot -JobId $JobId
    $now = $false
    try {
        if (Get-Command Test-PublicationDecisionDiscarded -ErrorAction SilentlyContinue) {
            $now = [bool](Test-PublicationDecisionDiscarded -RepoRoot $RepoRoot -JobId $JobId)
        }
    }
    catch { $now = $false }
    if (-not $had -and $now) {
        try { Clear-PublicationReleaseNoticeKeyboard -RepoRoot $RepoRoot -JobId $JobId } catch { }
    }
    return $result
}
