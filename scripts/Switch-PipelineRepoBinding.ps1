<#
.SYNOPSIS
  Operator-only installation handover: bind the TARGET clone to -TargetRepo.
.DESCRIPTION
  Runs from the CURRENT installation (this script's repo). Hands over to a TARGET
  installation after fail-closed checks. Never starts dispatcher or Host.
  Modeled on Reset-ReadyFinalizerRunnerState.ps1.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$TargetRepo,
    [Parameter(Mandatory = $true)][string]$TargetWorkspace
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$here = Split-Path -Parent $PSCommandPath
. (Join-Path $here 'RepoBindingCommon.ps1')
. (Join-Path $here 'PipelineFinalizerCommon.ps1')
. (Join-Path $here 'GitHubResidentDispatchCommon.ps1')
. (Join-Path $here 'JobIntakeCommon.ps1')
. (Join-Path $here 'ReadyFinalizerRunnerCommon.ps1')

function Write-BindRefuse {
    param([string]$Reason, [string]$Detail = '')
    if ([string]::IsNullOrWhiteSpace($Detail)) {
        Write-Output ("BIND_REFUSED reason={0}" -f $Reason)
    }
    else {
        Write-Output ("BIND_REFUSED reason={0} detail={1}" -f $Reason, $Detail)
    }
    exit 1
}

function Get-Sha256FileHex([string]$Path) {
    $bytes = [System.IO.File]::ReadAllBytes($Path)
    return (Get-PipelineRepoBindingSha256Hex $bytes)
}

function Test-CurrentDispatcherRunning([string]$Root) {
    $lockPath = Get-GitHubResidentDispatchLockPath -RepoRoot $Root
    if (-not (Test-Path -LiteralPath $lockPath)) { return $false }
    $raw = ''
    try { $raw = Get-Content -LiteralPath $lockPath -Raw -Encoding UTF8 } catch { $raw = '' }
    $oldPid = 0
    if ($raw -match 'pid\s*=\s*(\d+)') { $oldPid = [int]$Matches[1] }
    if ($oldPid -le 0) { return $false }
    return [bool](Test-GitHubResidentDispatchProcessAlive -ProcessId $oldPid)
}

function Test-CurrentQueueHasNonTerminal([string]$Root) {
    # A 'parked' item (AWAITING_PUBLICATION_DECISION) is not terminal and still blocks the switch.
    $terminalLife = @('COMPLETED', 'FAILED', 'BLOCKED', 'REJECTED', 'SKIPPED', 'DISCARDED')
    $queue = Read-GitHubResidentDispatchQueue -RepoRoot $Root
    foreach ($x in @($queue.items)) {
        $qStatus = [string](Get-GitHubResidentDispatchProp $x 'status' '')
        if ($qStatus -eq 'terminal') { continue }
        $tl = [string](Get-GitHubResidentDispatchProp $x 'terminal_lifecycle' '')
        if ($tl -in $terminalLife) { continue }
        return $true
    }
    return $false
}

function Test-CurrentRunnerIdle([string]$Root) {
    $path = Get-ReadyRunnerStatePath -Repo $Root
    if (-not (Test-Path -LiteralPath $path)) { return $true }
    $st = Read-ReadyRunnerState -Path $path
    $ss = [string]$st['status']
    if ([string]::IsNullOrWhiteSpace($ss)) { return $true }
    return ($ss -eq 'IDLE')
}

if (-not (Test-PipelineRepoBindingRepoFormat $TargetRepo)) {
    Write-BindRefuse 'TARGET_REPO_BAD_FORMAT'
}

try {
    $currentRoot = (Resolve-Path -LiteralPath (Join-Path $here '..')).Path
}
catch {
    Write-BindRefuse 'CURRENT_INSTALL_UNRESOLVED'
}
$currentRoot = $currentRoot.TrimEnd('\', '/')

try {
    $targetRoot = (Resolve-Path -LiteralPath $TargetWorkspace).Path
}
catch {
    Write-BindRefuse 'TARGET_WORKSPACE_MISSING'
}
$targetRoot = $targetRoot.TrimEnd('\', '/')

# 1) Current installation busy checks
if (Test-CurrentDispatcherRunning -Root $currentRoot) {
    Write-BindRefuse 'DISPATCHER_RUNNING'
}
if (Test-CurrentQueueHasNonTerminal -Root $currentRoot) {
    Write-BindRefuse 'QUEUE_NOT_TERMINAL'
}
if (-not (Test-CurrentRunnerIdle -Root $currentRoot)) {
    Write-BindRefuse 'RUNNER_NOT_IDLE'
}

# 2) Target identity + trust
$id = Get-FinalizerRepoIdentity -RepoRoot $targetRoot
if (-not $id.Ok -or [string]$id.Identity -ne $TargetRepo) {
    Write-BindRefuse 'IDENTITY_MISMATCH'
}
$trust = Test-GitHubResidentDispatchWorkspaceTrust -RepoRoot $targetRoot
if (-not $trust.Ok) {
    Write-BindRefuse 'WORKSPACE_NOT_TRUSTED'
}

# 3) scripts/*.ps1 parity (current -> target)
$curScriptsDir = Join-Path $currentRoot 'scripts'
$tgtScriptsDir = Join-Path $targetRoot 'scripts'
if (-not (Test-Path -LiteralPath $curScriptsDir)) {
    Write-BindRefuse 'CURRENT_SCRIPTS_MISSING'
}
if (-not (Test-Path -LiteralPath $tgtScriptsDir)) {
    Write-BindRefuse 'INSTALLATION_NOT_READY' -Detail 'scripts_dir_missing'
}

$missing = New-Object System.Collections.Generic.List[string]
$drift = New-Object System.Collections.Generic.List[string]
foreach ($f in @(Get-ChildItem -LiteralPath $curScriptsDir -Filter '*.ps1' -File | Sort-Object Name)) {
    $rel = $f.Name
    $tPath = Join-Path $tgtScriptsDir $rel
    if (-not (Test-Path -LiteralPath $tPath)) {
        [void]$missing.Add($rel)
        continue
    }
    $h1 = Get-Sha256FileHex -Path $f.FullName
    $h2 = Get-Sha256FileHex -Path $tPath
    if ($h1 -ne $h2) {
        [void]$drift.Add($rel)
    }
}
if ($missing.Count -gt 0 -and $drift.Count -gt 0) {
    Write-BindRefuse 'INSTALLATION_NOT_READY' -Detail (
        ('missing={0};drift={1}' -f ($missing -join ','), ($drift -join ','))
    )
}
if ($missing.Count -gt 0) {
    Write-BindRefuse 'INSTALLATION_NOT_READY' -Detail (($missing -join ','))
}
if ($drift.Count -gt 0) {
    Write-BindRefuse 'CODE_DRIFT' -Detail (($drift -join ','))
}

# 4) Success: archive + write binding on TARGET only
Clear-PipelineRepoBindingCache
$bindPath = Get-PipelineRepoBindingDefaultPath -RepoRoot $targetRoot
$plDir = Split-Path -Parent $bindPath
if (-not (Test-Path -LiteralPath $plDir)) {
    New-Item -ItemType Directory -Force -Path $plDir | Out-Null
}

$oldRepo = ''
$priorBytes = $null
$archiveSha = 'NONE'
if (Test-Path -LiteralPath $bindPath) {
    $priorBytes = [System.IO.File]::ReadAllBytes($bindPath)
    try {
        $priorObj = (Get-Content -LiteralPath $bindPath -Raw -Encoding UTF8) | ConvertFrom-Json
        if ($null -ne $priorObj -and $null -ne $priorObj.PSObject.Properties['repo']) {
            $oldRepo = [string]$priorObj.repo
        }
    }
    catch { $oldRepo = '' }
    $archiveDir = Join-Path $plDir 'binding-archive'
    if (-not (Test-Path -LiteralPath $archiveDir)) {
        New-Item -ItemType Directory -Force -Path $archiveDir | Out-Null
    }
    $stamp = (Get-Date).ToString('yyyyMMdd-HHmmss')
    $archivePath = Join-Path $archiveDir ($stamp + '.json')
    [System.IO.File]::WriteAllBytes($archivePath, $priorBytes)
    $archiveSha = Get-PipelineRepoBindingSha256Hex $priorBytes
}

$utc = (Get-Date).ToUniversalTime().ToString('o')
$payload = [ordered]@{
    repo         = $TargetRepo
    bound_at_utc = $utc
    bound_by     = 'operator'
}
$utf8 = New-Object System.Text.UTF8Encoding $false
$json = ($payload | ConvertTo-Json -Compress) + "`n"
[System.IO.File]::WriteAllText($bindPath, $json, $utf8)

$histPath = Join-Path $plDir 'binding-history.log'
$histLine = ("old_repo={0} new_repo={1} utc={2} workspace={3} checks=dispatcher_queue_runner_identity_trust_scripts" -f `
        $(if ([string]::IsNullOrWhiteSpace($oldRepo)) { 'NONE' } else { $oldRepo }),
        $TargetRepo, $utc, $targetRoot)
Add-Content -LiteralPath $histPath -Value $histLine -Encoding UTF8

Clear-PipelineRepoBindingCache
$verify = Get-PipelineRepoBinding -RepoRoot $targetRoot
if (-not $verify.Ok -or $verify.Repo -ne $TargetRepo -or $verify.Source -ne 'config') {
    Write-BindRefuse 'BIND_VERIFY_FAILED'
}

Write-Output ("BIND_OK repo={0} workspace={1} archive_sha256={2}" -f $TargetRepo, $targetRoot, $archiveSha)
exit 0
