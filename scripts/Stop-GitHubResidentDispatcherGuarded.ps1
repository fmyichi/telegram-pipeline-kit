<#
.SYNOPSIS
  Guarded Stop primitive for the GitHub resident dispatcher (DISPATCH-010).

.DESCRIPTION
  Records intentional shutdown through Stop-GitHubResidentDispatch (shutdown=true,
  status=SHUTDOWN, reason=OPERATOR_SHUTDOWN), stops the owned child if present,
  waits for the dispatcher process to exit, and force-stops it if needed.
#>
[CmdletBinding()]
param(
    [string]$RepoRoot = '',
    [int]$WaitSeconds = 20,
    [string]$ResultPath = '',
    # DISPATCH-038: release seat as handover to peer (refuses if non-terminal jobs).
    [string]$HandoverTo = ''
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
    # Dedicated log — avoid Add-Content on resident-dispatch.log (can block while Watch holds it).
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
    Write-Guard ("GUARDED_STOP_REPO={0}" -f $repo)

    $handoverId = ''
    if (-not [string]::IsNullOrWhiteSpace($HandoverTo)) {
        $handoverId = $HandoverTo.Trim()
    }
    $isHandover = -not [string]::IsNullOrWhiteSpace($handoverId)

    # DISPATCH-038 Change 2: handover refuses while non-terminal jobs exist (before stop).
    if ($isHandover -and (Test-GitHubResidentSeatBehaviorEnabled -RepoRoot $repo)) {
        $jobs = Get-GitHubResidentNonTerminalJobIds -RepoRoot $repo
        $jobIds = @()
        if ([bool]$jobs.Ok) { $jobIds = @($jobs.Ids) }
        if (-not [bool]$jobs.Ok -or $jobIds.Count -gt 0) {
            $idList = $(if (-not [bool]$jobs.Ok) { 'UNKNOWN' } else { ($jobIds -join ',') })
            Write-Guard ("GUARDED_STOP_RESULT=FAILED reason=HANDOVER_JOBS_ACTIVE jobs={0}" -f $idList)
            exit 4
        }
        Write-Guard ("GUARDED_STOP_HANDOVER to={0}" -f $handoverId)
    }

    $before = @(Find-GitHubResidentDispatcherProcesses -RepoRoot $repo)
    Write-Guard ("GUARDED_STOP_BEFORE count={0} pids={1}" -f $before.Count, (($before | ForEach-Object { $_.Pid }) -join ','))

    # DISPATCH-039 Change 2: handover stops do not set the intentional-shutdown flag.
    if ($isHandover) {
        $stop = Stop-GitHubResidentDispatch -RepoRoot $repo -StopOwnedChild -SkipIntentionalShutdown
        Write-Guard ("SHUTDOWN_RECORD ok={0} reason={1}" -f $stop.Ok, $stop.Reason)
        Write-Guard 'SHUTDOWN_FLAG_SKIPPED reason=HANDOVER'
    }
    else {
        $stop = Stop-GitHubResidentDispatch -RepoRoot $repo -StopOwnedChild
        Write-Guard ("SHUTDOWN_RECORD ok={0} reason={1}" -f $stop.Ok, $stop.Reason)
    }

    $deadline = [datetime]::UtcNow.AddSeconds([Math]::Max(2, $WaitSeconds))
    while ([datetime]::UtcNow -lt $deadline) {
        $alive = @(Find-GitHubResidentDispatcherProcesses -RepoRoot $repo)
        if ($alive.Count -eq 0) { break }
        Start-Sleep -Milliseconds 400
    }

    $left = @(Find-GitHubResidentDispatcherProcesses -RepoRoot $repo)
    if ($left.Count -gt 0) {
        foreach ($hit in $left) {
            try {
                Stop-Process -Id ([int]$hit.Pid) -Force -ErrorAction SilentlyContinue
                Write-Guard ("GUARDED_STOP_FORCE pid={0}" -f $hit.Pid)
            }
            catch { }
        }
        Start-Sleep -Milliseconds 500
    }

    $final = @(Find-GitHubResidentDispatcherProcesses -RepoRoot $repo)
    # Re-assert intentional shutdown after the Watch host exits (plain stop only):
    # a concurrent cycle can overwrite state.json and clear shutdown between the
    # first record and exit. Handover must NOT re-assert a sticky flag.
    if ($final.Count -eq 0 -and -not $isHandover) {
        [void](Stop-GitHubResidentDispatch -RepoRoot $repo -StopOwnedChild:$false)
    }
    $flag = Get-GitHubResidentDispatcherShutdownFlag -RepoRoot $repo
    $stopOk = ($final.Count -eq 0) -and (
        ($isHandover -and -not $flag) -or ((-not $isHandover) -and $flag)
    )
    if ($stopOk) {
        # DISPATCH-038 Change 2: release or handover the seat after a successful stop.
        if (Test-GitHubResidentSeatBehaviorEnabled -RepoRoot $repo) {
            if ($isHandover) {
                $rel = Invoke-GitHubResidentSeatRelease -RepoRoot $repo -HandoverTo $handoverId
            }
            else {
                $rel = Invoke-GitHubResidentSeatRelease -RepoRoot $repo
            }
            Write-Guard ("SEAT_RELEASE ok={0} reason={1}" -f [bool]$rel.Ok, [string]$rel.Reason)
            if ($isHandover -and [bool]$rel.Ok -and [string]$rel.Reason -eq 'RELEASED') {
                Write-Guard ("SEAT_RELEASED mode=HANDOVER to={0}" -f $handoverId)
            }
            elseif (-not $isHandover -and [bool]$rel.Ok -and [string]$rel.Reason -eq 'RELEASED') {
                Write-Guard 'SEAT_RELEASED mode=VACANT'
            }
            elseif ([bool]$rel.Ok -and [string]$rel.Reason -eq 'SEAT_NOT_HELD') {
                Write-Guard 'SEAT_NOT_HELD'
            }
        }
        Write-Guard 'GUARDED_STOP_RESULT=STOPPED'
        Write-Guard ("SHUTDOWN_STATE={0}" -f $(if ($flag) { 'True' } else { 'False' }))
        exit 0
    }

    Write-Guard 'GUARDED_STOP_RESULT=FAILED'
    Write-Guard ("REASON=alive={0};shutdown={1}" -f $final.Count, $flag)
    exit 4
}
catch {
    Write-Output 'GUARDED_STOP_RESULT=FAILED'
    Write-Output 'REASON=SCRIPT_ERROR'
    Write-Output ("DETAIL={0}" -f $_.Exception.Message)
    exit 1
}
