<#
.SYNOPSIS
  Operator-only reset of a predecessor ReadyFinalizer runner state after alpha disposition.
.DESCRIPTION
  Archives the current runner-state bytes, then writes the empty IDLE state via the
  existing helpers. Never called by pipeline components. Does not modify intake, queue,
  dispatcher state, or tracked files, and never starts/stops dispatcher or Host.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$RepoRoot,
    [Parameter(Mandatory = $true)][string]$StaleJobId
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$here = Split-Path -Parent $PSCommandPath
. (Join-Path $here 'ReadyFinalizerRunnerCommon.ps1')
. (Join-Path $here 'GitHubResidentDispatchCommon.ps1')
. (Join-Path $here 'JobIntakeCommon.ps1')

function Write-ResetRefuse([string]$Reason) {
    Write-Output ("RESET_REFUSED reason={0} stale_job_id={1}" -f $Reason, $StaleJobId)
    exit 1
}

function Test-DispatcherJobTerminal {
    param([string]$Root, [string]$JobId)
    $terminalLife = @('COMPLETED', 'FAILED', 'BLOCKED', 'REJECTED', 'SKIPPED', 'DISCARDED')
    $queue = Read-GitHubResidentDispatchQueue -RepoRoot $Root
    $item = $null
    foreach ($x in @($queue.items)) {
        if ([string](Get-GitHubResidentDispatchProp $x 'job_id' '') -eq $JobId) { $item = $x; break }
    }
    if ($null -ne $item) {
        $qStatus = [string](Get-GitHubResidentDispatchProp $item 'status' '')
        if ($qStatus -eq 'terminal') { return $true }
        $tl = [string](Get-GitHubResidentDispatchProp $item 'terminal_lifecycle' '')
        if ($tl -in $terminalLife) { return $true }
    }
    $rec = Read-JobIntakeJobRecord -RepoRoot $Root -JobId $JobId
    if ($null -ne $rec) {
        $life = [string](Get-JobIntakeRecProp $rec 'lifecycle')
        if ($life -in $terminalLife) { return $true }
    }
    return $false
}

$root = (Resolve-Path -LiteralPath $RepoRoot).Path
$staleId = [string]$StaleJobId
if ([string]::IsNullOrWhiteSpace($staleId)) { Write-ResetRefuse 'STATE_JOB_MISMATCH' }

$statePath = Get-ReadyRunnerStatePath -Repo $root
$priorBytes = $null
if (Test-Path -LiteralPath $statePath) {
    $priorBytes = [System.IO.File]::ReadAllBytes($statePath)
}
$st = Read-ReadyRunnerState -Path $statePath
$sj = [string]$st['job_id']
$ss = [string]$st['status']

if ([string]::IsNullOrWhiteSpace($sj) -or $ss -eq 'IDLE') {
    Write-ResetRefuse 'NOTHING_TO_RESET'
}
if ($sj -ne $staleId) {
    Write-ResetRefuse 'STATE_JOB_MISMATCH'
}

$dispState = Read-GitHubResidentDispatchState -RepoRoot $root
$selected = [string](Get-GitHubResidentDispatchProp $dispState 'selected_job_id' '')
if ($selected -eq $staleId) {
    Write-ResetRefuse 'JOB_CURRENTLY_SELECTED'
}

if (-not (Test-DispatcherJobTerminal -Root $root -JobId $staleId)) {
    Write-ResetRefuse 'JOB_NOT_TERMINAL'
}

$priorStatus = $ss
$archiveDir = Join-Path $root '.pipeline-local\runner-state-archive'
if (-not (Test-Path -LiteralPath $archiveDir)) {
    New-Item -ItemType Directory -Force -Path $archiveDir | Out-Null
}
$stamp = (Get-Date).ToString('yyyyMMdd-HHmmss')
$archivePath = Join-Path $archiveDir ('{0}-{1}.json' -f $stamp, $staleId)
if ($null -eq $priorBytes) { $priorBytes = [byte[]]@() }
[System.IO.File]::WriteAllBytes($archivePath, $priorBytes)
$sha = [System.BitConverter]::ToString(
    [System.Security.Cryptography.SHA256]::Create().ComputeHash($priorBytes)
).Replace('-', '').ToLowerInvariant()

$idle = New-EmptyReadyRunnerState
Save-ReadyRunnerState -Path $statePath -State $idle
$after = Read-ReadyRunnerState -Path $statePath
$afterJob = [string]$after['job_id']
$afterStatus = [string]$after['status']
if (-not ([string]::IsNullOrWhiteSpace($afterJob)) -or $afterStatus -ne 'IDLE') {
    Write-Output ("RESET_REFUSED reason=IDLE_VERIFY_FAILED stale_job_id={0}" -f $staleId)
    exit 1
}

Write-Output ("RESET_OK stale_job_id={0} prior_status={1} archive_path={2} archive_sha256={3}" -f `
        $staleId, $priorStatus, $archivePath, $sha)
exit 0