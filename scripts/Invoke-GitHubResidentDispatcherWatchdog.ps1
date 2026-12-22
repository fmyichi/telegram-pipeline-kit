<#
.SYNOPSIS
  DISPATCH-028 watchdog: restart a dead non-deliberate dispatcher and notify.

.DESCRIPTION
  Single-instance safe. Never passes -OverrideShutdown. Never edits dispatcher
  state directly. Relies on Guarded Start ALREADY_ALIVE / SHUTDOWN_SET semantics.
#>
[CmdletBinding()]
param(
    [string]$RepoRoot = '',
    [string]$ResultPath = '',
    [int]$ObserveSeconds = 25
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$here = Split-Path -Parent $PSCommandPath
$rbCommon = Join-Path $here 'RepoBindingCommon.ps1'
if (Test-Path -LiteralPath $rbCommon) { . $rbCommon }
. (Join-Path $here 'ApprovalGateCommon.ps1')
. (Join-Path $here 'PipelineFinalizerCommon.ps1')
. (Join-Path $here 'PipelineControlPlaneHostCommon.ps1')
. (Join-Path $here 'SingleJobExecutionScopeCommon.ps1')
. (Join-Path $here 'JobIntakeCommon.ps1')
. (Join-Path $here 'AgentAdapterCommon.ps1')
. (Join-Path $here 'AgentTaskBridgeCommon.ps1')
. (Join-Path $here 'GitHubResidentDispatchCommon.ps1')

# DISPATCH-029 Change 1: initialize in THIS process (Task Scheduler cold start).
# Production default: send for real. Env RESIDENT_DISPATCH_RESILIENCE_NOTIFY_DRY_RUN=1 → capture only.
$script:GitHubResidentDispatchResilienceNotifyDryRun = $false
if ([string]$env:RESIDENT_DISPATCH_RESILIENCE_NOTIFY_DRY_RUN -eq '1') {
    $script:GitHubResidentDispatchResilienceNotifyDryRun = $true
}

function Write-Wd([string]$Line) {
    Write-Output $Line
    try {
        if (-not [string]::IsNullOrWhiteSpace($ResultPath)) {
            $payload = $Line + [Environment]::NewLine
            $bytes = [System.Text.Encoding]::UTF8.GetBytes($payload)
            $fs = [System.IO.File]::Open(
                $ResultPath,
                [System.IO.FileMode]::Append,
                [System.IO.FileAccess]::Write,
                [System.IO.FileShare]::ReadWrite)
            try { $fs.Write($bytes, 0, $bytes.Length) } finally { $fs.Dispose() }
        }
    }
    catch { }
    try {
        if ([string]::IsNullOrWhiteSpace($script:WdRepoRoot)) { return }
        $logDir = Join-Path (Get-GitHubResidentDispatchDir -RepoRoot $script:WdRepoRoot) 'logs'
        if (-not (Test-Path -LiteralPath $logDir)) {
            New-Item -ItemType Directory -Force -Path $logDir | Out-Null
        }
        $path = Join-Path $logDir 'dispatcher-watchdog.log'
        $payload = '{0} {1}' -f [datetime]::UtcNow.ToString('o'), $Line
        Write-GitHubResidentDispatchBestEffortLine -Path $path -Line $payload
    }
    catch { }
}

function Get-WdRepoRoot([string]$Hint) {
    if (-not [string]::IsNullOrWhiteSpace($Hint)) {
        return (Get-FinalizerNormalizedPath (Resolve-Path -LiteralPath $Hint).Path)
    }
    return (Get-FinalizerNormalizedPath (Resolve-Path -LiteralPath (Join-Path $here '..')).Path)
}

$lockFs = $null
try {
    $repo = Get-WdRepoRoot -Hint $RepoRoot
    $script:WdRepoRoot = $repo
    Write-Wd ("WATCHDOG_REPO={0}" -f $repo)

    $lockPath = Join-Path (Get-GitHubResidentDispatchDir -RepoRoot $repo) 'watchdog.lock'
    $lockDir = Split-Path -Parent $lockPath
    if (-not (Test-Path -LiteralPath $lockDir)) {
        New-Item -ItemType Directory -Force -Path $lockDir | Out-Null
    }
    try {
        $lockFs = [System.IO.File]::Open(
            $lockPath,
            [System.IO.FileMode]::OpenOrCreate,
            [System.IO.FileAccess]::ReadWrite,
            [System.IO.FileShare]::None)
    }
    catch {
        Write-Wd 'WATCHDOG_RESULT=SKIP_OVERLAP'
        exit 0
    }

    if (Get-Command Initialize-PipelineRepoBindingForProcess -ErrorAction SilentlyContinue) {
        $bind = Initialize-PipelineRepoBindingForProcess -RepoRoot $repo
        if (-not $bind.Ok) {
            Write-Wd ("WATCHDOG_RESULT=NO_BINDING reason={0}" -f $bind.Reason)
            exit 0
        }
        Write-Wd ("REPO_BINDING repo={0} source={1}" -f $bind.Repo, $bind.Source)
    }
    else {
        Write-Wd 'WATCHDOG_RESULT=NO_BINDING reason=BINDING_CMD_MISSING'
        exit 0
    }

    # DISPATCH-084: lock pid + state.json updated_at. Command line is not a liveness input.
    $live = Get-GitHubResidentDispatcherLiveness -RepoRoot $repo
    if ($live.Kind -eq 'ALIVE') {
        Write-Wd ("WATCHDOG_RESULT=ALIVE pid={0}" -f $live.Pid)
        exit 0
    }
    if ($live.Kind -eq 'HUNG') {
        Write-Wd ("WATCHDOG_HUNG pid={0} bound_sec={1}" -f $live.Pid, $live.BoundSeconds)
    }
    else {
        $shutdown = Get-GitHubResidentDispatcherShutdownFlag -RepoRoot $repo
        if ($shutdown) {
            Write-Wd 'WATCHDOG_RESULT=DELIBERATE_SHUTDOWN'
            exit 0
        }
    }

    # DISPATCH-038 Change 4: seat-lost marker is respected like intentional shutdown.
    $seatMarker = Get-GitHubResidentSeatLostMarker -RepoRoot $repo
    if ([bool]$seatMarker.Present) {
        Write-Wd 'WATCHDOG_RESULT=SEAT_LOST_MARKER'
        exit 0
    }

    # DISPATCH-038: when seat behavior is enabled, only restart if the seat allows it.
    if (Test-GitHubResidentSeatBehaviorEnabled -RepoRoot $repo) {
        $seatGate = Test-GitHubResidentWatchdogSeatAllowsStart -RepoRoot $repo
        if (-not [bool]$seatGate.Allow) {
            Write-Wd ("WATCHDOG_SKIP_SEAT reason={0} holder={1} handover_to={2}" -f `
                    [string]$seatGate.Reason,
                    $(if ($null -ne $seatGate.PSObject.Properties['Holder'] -and $null -ne $seatGate.Holder) { $seatGate.Holder } else { 'none' }),
                    $(if ($null -ne $seatGate.PSObject.Properties['HandoverTo'] -and $null -ne $seatGate.HandoverTo) { $seatGate.HandoverTo } else { 'none' }))
            Write-Wd 'WATCHDOG_RESULT=SKIP_SEAT'
            exit 0
        }
        Write-Wd ("WATCHDOG_SEAT_ALLOW reason={0}" -f [string]$seatGate.Reason)
    }

    $st = Read-GitHubResidentDispatchState -RepoRoot $repo
    $deathReason = [string](Get-GitHubResidentDispatchProp $st 'reason' '')
    if ([string]::IsNullOrWhiteSpace($deathReason)) { $deathReason = 'UNKNOWN' }
    $lastErr = [string](Get-GitHubResidentDispatchProp $st 'last_error' '')
    Write-Wd ("WATCHDOG_ACTION=RESTART death_reason={0}" -f $deathReason)

    $guard = Join-Path $here 'Start-GitHubResidentDispatcherGuarded.ps1'
    if (-not (Test-Path -LiteralPath $guard)) {
        Write-Wd 'WATCHDOG_RESULT=START_FAILED reason=GUARD_MISSING'
        [void](Send-GitHubResidentDispatchResilienceNotice -RepoRoot $repo `
                -Detail ('Dispatcher is DOWN and could not be restarted (guard script missing). Recorded death reason: {0}' -f $deathReason) `
                -CaptureName 'watchdog-down.capture.json')
        exit 4
    }

    # NEVER -OverrideShutdown.
    # Note: must not name this $resultPath — it aliases -ResultPath under PowerShell.
    $guardResultPath = Join-Path $env:TEMP ('wd-guard-' + [guid]::NewGuid().ToString('n').Substring(0, 8) + '.txt')
    [System.IO.File]::WriteAllText($guardResultPath, '')
    $arg = '-NoProfile -ExecutionPolicy Bypass -File "' + $guard + '" -RepoRoot "' + $repo +
        '" -ObserveSeconds ' + [int]$ObserveSeconds + ' -ResultPath "' + $guardResultPath + '"'
    $p = Start-Process -FilePath 'C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe' `
        -ArgumentList $arg -WorkingDirectory $repo -PassThru -WindowStyle Hidden
    $deadline = [datetime]::UtcNow.AddSeconds([Math]::Max(10, $ObserveSeconds + 15))
    while (-not $p.HasExited -and [datetime]::UtcNow -lt $deadline) {
        Start-Sleep -Milliseconds 300
    }
    if (-not $p.HasExited) {
        try { Stop-Process -Id $p.Id -Force -ErrorAction SilentlyContinue } catch { }
    }
    $guardOut = ''
    if (Test-Path -LiteralPath $guardResultPath) {
        $guardOut = Get-Content -LiteralPath $guardResultPath -Raw -ErrorAction SilentlyContinue
    }
    Write-Wd ("WATCHDOG_GUARD_EXIT={0}" -f [int]$p.ExitCode)
    if (-not [string]::IsNullOrWhiteSpace($guardOut)) {
        foreach ($ln in ($guardOut -split "`r?`n")) {
            if (-not [string]::IsNullOrWhiteSpace($ln)) { Write-Wd ('GUARD: ' + $ln) }
        }
    }

    Start-Sleep -Seconds 2
    $live2 = Get-GitHubResidentDispatcherLiveness -RepoRoot $repo
    $st2 = Read-GitHubResidentDispatchState -RepoRoot $repo
    $shut2 = [bool](Get-GitHubResidentDispatchProp $st2 'shutdown' $false)
    $status2 = [string](Get-GitHubResidentDispatchProp $st2 'status' '')
    $watchOk = ($live2.Kind -eq 'ALIVE' -and -not $shut2 -and ($status2 -eq 'ACTIVE' -or $guardOut -match 'GUARDED_START_RESULT=STARTED'))

    if ($watchOk) {
        $detail = 'Dispatcher had died (reason={0}) and was restarted by watchdog.' -f $deathReason
        if (-not [string]::IsNullOrWhiteSpace($lastErr)) {
            $detail = $detail + (' Last error: {0}' -f $lastErr)
        }
        try {
            [void](Send-GitHubResidentDispatchResilienceNotice -RepoRoot $repo -Kind 'RECOVERED' -Detail $detail `
                    -CaptureName 'watchdog-restart.capture.json')
        }
        catch {
            Write-Wd ("WATCHDOG_NOTIFY_FAILED detail={0}" -f $_.Exception.Message)
        }
        Write-Wd 'WATCHDOG_RESULT=RESTARTED'
        exit 0
    }

    $failDetail = 'Dispatcher is DOWN and could not be restarted. Recorded death reason: {0}. Guard exit={1} status={2}.' -f `
        $deathReason, [int]$p.ExitCode, $status2
    try {
        [void](Send-GitHubResidentDispatchResilienceNotice -RepoRoot $repo -Detail $failDetail `
                -CaptureName 'watchdog-down.capture.json')
    }
    catch {
        Write-Wd ("WATCHDOG_NOTIFY_FAILED detail={0}" -f $_.Exception.Message)
    }
    Write-Wd 'WATCHDOG_RESULT=START_FAILED'
    exit 4
}
catch {
    Write-Wd ("WATCHDOG_RESULT=FAILED detail={0}" -f $_.Exception.Message)
    exit 1
}
finally {
    if ($null -ne $lockFs) {
        try { $lockFs.Dispose() } catch { }
    }
}
