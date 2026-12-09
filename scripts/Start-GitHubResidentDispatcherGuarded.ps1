<#
.SYNOPSIS
  Guarded Start primitive for the GitHub resident dispatcher (DISPATCH-010).

.DESCRIPTION
  Launches Start-GitHubResidentDispatcher.ps1 -Mode Watch with -ResumeFromShutdown
  for the bound installation clone. No-op when:
    (a) a dispatcher for the same clone is already alive, or
    (b) intentional shutdown state is set (unless -OverrideShutdown for manual use).
  Auto-start / Scheduled Task must NEVER pass -OverrideShutdown.

.EXAMPLE
  powershell -NoProfile -ExecutionPolicy Bypass -File .\scripts\Start-GitHubResidentDispatcherGuarded.ps1 -RepoRoot "C:\Users\Example\Documents\ExampleProject"
#>
[CmdletBinding()]
param(
    [string]$RepoRoot = '',
    # Manual operator bypass of intentional-shutdown no-op. Auto-start never sets this.
    [switch]$OverrideShutdown,
    # DISPATCH-038: force-claim the seat (displaces other holder) then start.
    [switch]$ForceClaimSeat,
    [int]$ObserveSeconds = 8,
    [int]$IntervalSeconds = 5,
    # Optional sidecar for callers that must avoid stdout-pipe inheritance.
    [string]$ResultPath = ''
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

function Write-Guard([string]$Line) {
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
    # Dedicated log (not resident-dispatch.log): Add-Content on the shared dispatch
    # log can block forever while the Watch host holds that file open.
    try {
        if ([string]::IsNullOrWhiteSpace($script:GuardRepoRoot)) { return }
        $logDir = Join-Path (Get-GitHubResidentDispatchDir -RepoRoot $script:GuardRepoRoot) 'logs'
        if (-not (Test-Path -LiteralPath $logDir)) {
            New-Item -ItemType Directory -Force -Path $logDir | Out-Null
        }
        $path = Join-Path $logDir 'guarded-autostart.log'
        $payload = '{0} {1}{2}' -f ([datetime]::UtcNow.ToString('o')), $Line, [Environment]::NewLine
        $bytes = [System.Text.Encoding]::UTF8.GetBytes($payload)
        $fs = [System.IO.File]::Open(
            $path,
            [System.IO.FileMode]::Append,
            [System.IO.FileAccess]::Write,
            [System.IO.FileShare]::ReadWrite)
        try { $fs.Write($bytes, 0, $bytes.Length) } finally { $fs.Dispose() }
    }
    catch { }
}

function Get-GuardRepoRoot([string]$Hint) {
    if (-not [string]::IsNullOrWhiteSpace($Hint)) {
        return (Resolve-Path -LiteralPath $Hint).Path
    }
    return (Resolve-Path -LiteralPath (Join-Path $here '..')).Path
}

try {
    $repo = Get-GuardRepoRoot -Hint $RepoRoot
    $script:GuardRepoRoot = $repo
    Write-Guard ("GUARDED_START_REPO={0}" -f $repo)

    if (Get-Command Initialize-PipelineRepoBindingForProcess -ErrorAction SilentlyContinue) {
        $bind = Initialize-PipelineRepoBindingForProcess -RepoRoot $repo
        if (-not $bind.Ok) {
            Write-Guard 'GUARDED_START_RESULT=FAILED'
            Write-Guard ("REASON=BINDING_{0}" -f [string]$bind.Reason)
            exit 4
        }
        Write-Guard ("REPO_BINDING repo={0} source={1}" -f $bind.Repo, $bind.Source)
    }

    $alive = @(Find-GitHubResidentDispatcherProcesses -RepoRoot $repo)
    if ($alive.Count -gt 0) {
        Write-Guard ("GUARDED_START_SKIP reason=ALREADY_ALIVE pid={0} count={1}" -f $alive[0].Pid, $alive.Count)
        Write-Guard 'GUARDED_START_RESULT=NOOP_ALREADY_ALIVE'
        exit 0
    }

    $shutdown = Get-GitHubResidentDispatcherShutdownFlag -RepoRoot $repo
    if ($shutdown -and -not $OverrideShutdown) {
        Write-Guard 'GUARDED_START_SKIP reason=SHUTDOWN_SET'
        Write-Guard 'GUARDED_START_RESULT=NOOP_SHUTDOWN_SET'
        exit 0
    }
    if ($shutdown -and $OverrideShutdown) {
        Write-Guard 'GUARDED_START_OVERRIDE_SHUTDOWN=True'
    }

    # DISPATCH-038 Change 1: seat claim / refuse (no-op when identity absent).
    if (Test-GitHubResidentSeatBehaviorEnabled -RepoRoot $repo) {
        $ident = Read-GitHubResidentInstallationIdentity -RepoRoot $repo
        $selfId = [string]$ident.InstallationId
        if ($ForceClaimSeat) {
            Write-Guard ("GUARDED_START_FORCE_CLAIM self={0}" -f $selfId)
            $claim = Invoke-GitHubResidentSeatClaim -RepoRoot $repo -Force
            if (-not $claim.Ok) {
                if ([string]$claim.Reason -eq 'SEAT_HELD') {
                    Write-Guard ("GUARDED_START_SKIP reason=SEAT_HELD holder={0}" -f [string]$claim.Holder)
                }
                elseif ([string]$claim.Reason -eq 'SEAT_RESERVED') {
                    Write-Guard ("GUARDED_START_SKIP reason=SEAT_RESERVED for={0}" -f [string]$claim.For)
                }
                else {
                    Write-Guard ("GUARDED_START_SKIP reason={0}" -f $(if ($claim.Reason) { $claim.Reason } else { 'SEAT_CLAIM_FAILED' }))
                }
                Write-Guard 'GUARDED_START_RESULT=NOOP_SEAT_CLAIM_FAILED'
                exit 0
            }
            Write-Guard ("GUARDED_START_SEAT reason={0}" -f [string]$claim.Reason)
        }
        else {
            $seat = Read-GitHubResidentSeatFromOrigin -RepoRoot $repo
            if (-not $seat.Ok) {
                Write-Guard ("GUARDED_START_SKIP reason={0}" -f $(if ($seat.Reason) { $seat.Reason } else { 'SEAT_UNREADABLE' }))
                Write-Guard 'GUARDED_START_RESULT=NOOP_SEAT_UNREADABLE'
                exit 0
            }
            $gate = Test-GitHubResidentSeatClaimable -Seat $seat -SelfId $selfId
            if (-not $gate.Claimable) {
                if ([string]$gate.Reason -eq 'SEAT_HELD') {
                    Write-Guard ("GUARDED_START_SKIP reason=SEAT_HELD holder={0}" -f [string]$gate.Holder)
                    Write-Guard 'GUARDED_START_RESULT=NOOP_SEAT_HELD'
                    exit 0
                }
                if ([string]$gate.Reason -eq 'SEAT_RESERVED') {
                    Write-Guard ("GUARDED_START_SKIP reason=SEAT_RESERVED for={0}" -f [string]$gate.For)
                    Write-Guard 'GUARDED_START_RESULT=NOOP_SEAT_RESERVED'
                    exit 0
                }
                Write-Guard ("GUARDED_START_SKIP reason={0}" -f [string]$gate.Reason)
                Write-Guard 'GUARDED_START_RESULT=NOOP_SEAT_REFUSED'
                exit 0
            }
            if ([string]$gate.Reason -eq 'ALREADY_SELF') {
                Clear-GitHubResidentSeatLostMarker -RepoRoot $repo | Out-Null
                Write-Guard ("GUARDED_START_SEAT reason=ALREADY_SELF holder={0}" -f $selfId)
            }
            else {
                $claim = Invoke-GitHubResidentSeatClaim -RepoRoot $repo
                if (-not $claim.Ok) {
                    if ([string]$claim.Reason -eq 'SEAT_HELD') {
                        Write-Guard ("GUARDED_START_SKIP reason=SEAT_HELD holder={0}" -f [string]$claim.Holder)
                        Write-Guard 'GUARDED_START_RESULT=NOOP_SEAT_HELD'
                        exit 0
                    }
                    if ([string]$claim.Reason -eq 'SEAT_RESERVED') {
                        Write-Guard ("GUARDED_START_SKIP reason=SEAT_RESERVED for={0}" -f [string]$claim.For)
                        Write-Guard 'GUARDED_START_RESULT=NOOP_SEAT_RESERVED'
                        exit 0
                    }
                    Write-Guard ("GUARDED_START_SKIP reason={0}" -f $(if ($claim.Reason) { $claim.Reason } else { 'SEAT_CLAIM_FAILED' }))
                    Write-Guard 'GUARDED_START_RESULT=NOOP_SEAT_CLAIM_FAILED'
                    exit 0
                }
                Write-Guard ("GUARDED_START_SEAT reason={0}" -f [string]$claim.Reason)
            }
        }
    }

    $startPs1 = Join-Path $here 'Start-GitHubResidentDispatcher.ps1'
    if (-not (Test-Path -LiteralPath $startPs1)) {
        Write-Guard 'GUARDED_START_RESULT=FAILED'
        Write-Guard 'REASON=START_SCRIPT_MISSING'
        exit 4
    }

    # Redirect Watch stdout/stderr to dedicated files (do not read while alive).
    # Watch is confirmed from the live process command line (-Mode Watch) via Find.
    # Callers that would capture this wrapper via & / Redirect must pass -ResultPath
    # and launch this wrapper with Start-Process (no stdout redirect) so Watch cannot
    # inherit a parent capture pipe.
    $logDir = Join-Path (Get-GitHubResidentDispatchDir -RepoRoot $repo) 'logs'
    if (-not (Test-Path -LiteralPath $logDir)) {
        New-Item -ItemType Directory -Force -Path $logDir | Out-Null
    }
    $stamp = (Get-Date).ToString('yyyyMMdd-HHmmss')
    $outLog = Join-Path $logDir ("guarded-start-{0}.stdout.log" -f $stamp)
    $errLog = Join-Path $logDir ("guarded-start-{0}.stderr.log" -f $stamp)
    $psExe = 'C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe'
    $arg = '-NoProfile -ExecutionPolicy Bypass -File "' + $startPs1 +
        '" -Mode Watch -RepoRoot "' + $repo + '" -ResumeFromShutdown -IntervalSeconds ' + [int]$IntervalSeconds
    Write-Guard ("GUARDED_START_LAUNCH arg={0}" -f $arg)
    $p = Start-Process -FilePath $psExe -ArgumentList $arg -WorkingDirectory $repo `
        -RedirectStandardOutput $outLog -RedirectStandardError $errLog `
        -PassThru -WindowStyle Hidden
    $childPid = [int]$p.Id

    $deadline = [datetime]::UtcNow.AddSeconds([Math]::Max(2, $ObserveSeconds))
    $watchSeen = $false
    while ([datetime]::UtcNow -lt $deadline) {
        Start-Sleep -Milliseconds 400
        try {
            $null = Get-Process -Id $childPid -ErrorAction Stop
        }
        catch { break }
        $found = @(Find-GitHubResidentDispatcherProcesses -RepoRoot $repo)
        foreach ($h in $found) {
            if ([int]$h.Pid -eq $childPid -and [string]$h.Mode -eq 'Watch') {
                $watchSeen = $true
                break
            }
        }
    }

    Start-Sleep -Milliseconds 500
    $still = @(Find-GitHubResidentDispatcherProcesses -RepoRoot $repo)
    $procAlive = $false
    try {
        $null = Get-Process -Id $childPid -ErrorAction Stop
        $procAlive = $true
    }
    catch { $procAlive = $false }

    $watchAlive = $false
    foreach ($h in $still) {
        if ([int]$h.Pid -eq $childPid -and [string]$h.Mode -eq 'Watch') {
            $watchAlive = $true
            break
        }
    }

    if ($procAlive -and $watchSeen -and $watchAlive) {
        Write-Guard ("GUARDED_START_RESULT=STARTED pid={0} mode=Watch" -f $childPid)
        exit 0
    }

    Write-Guard 'GUARDED_START_RESULT=NOT_STARTED'
    if (-not $procAlive) {
        Write-Guard 'REASON=PROCESS_EXITED'
    }
    elseif (-not $watchSeen -or -not $watchAlive) {
        Write-Guard 'REASON=WATCH_NOT_OBSERVED'
    }
    else {
        Write-Guard 'REASON=ALIVE_CHECK_FAILED'
    }
    exit 4
}
catch {
    Write-Output 'GUARDED_START_RESULT=FAILED'
    Write-Output 'REASON=SCRIPT_ERROR'
    Write-Output ("DETAIL={0}" -f $_.Exception.Message)
    exit 1
}
