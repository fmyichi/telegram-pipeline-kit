# DISPATCH-059: create .pipeline-local\installation.json when a clone has none.
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$RepoRoot,
    [string]$InstallationId = $env:COMPUTERNAME,
    [string]$PeerInstallationId = ''
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'GitHubResidentDispatchCommon.ps1')

function Write-IdentityLine([string]$Message) { Write-Output $Message }

function Stop-Identity([string]$Reason) {
    Write-IdentityLine ("PIPELINE_INSTALLATION_IDENTITY=REFUSED reason={0}" -f $Reason)
    exit 1
}

if ([string]::IsNullOrWhiteSpace($RepoRoot) -or -not (Test-Path -LiteralPath $RepoRoot -PathType Container)) {
    Stop-Identity 'REPO_MISSING'
}

$id = ([string]$InstallationId).ToUpperInvariant()
$peer = ([string]$PeerInstallationId).ToUpperInvariant()
if ([string]::IsNullOrWhiteSpace($id)) { Stop-Identity 'IDENTITY_ID_EMPTY' }
if ($id -notmatch '^[A-Z0-9_-]+$') { Stop-Identity 'IDENTITY_ID_BAD_CHARS' }
if (-not [string]::IsNullOrEmpty($peer) -and $peer -notmatch '^[A-Z0-9_-]+$') { Stop-Identity 'IDENTITY_PEER_BAD_CHARS' }
if ($peer -eq $id) { Stop-Identity 'IDENTITY_PEER_SAME' }

$path = Get-GitHubResidentInstallationIdentityPath -RepoRoot $RepoRoot
if (Test-Path -LiteralPath $path) { Stop-Identity 'IDENTITY_EXISTS' }

$dir = Split-Path -Parent $path
if (-not (Test-Path -LiteralPath $dir)) {
    New-Item -ItemType Directory -Force -Path $dir | Out-Null
}
$payload = [ordered]@{
    installation_id      = $id
    peer_installation_id = $peer
}
$utf8 = New-Object System.Text.UTF8Encoding $false
[System.IO.File]::WriteAllText($path, (($payload | ConvertTo-Json) + "`n"), $utf8)

$read = Read-GitHubResidentInstallationIdentity -RepoRoot $RepoRoot
if (-not [bool]$read.Enabled -or [string]$read.InstallationId -cne $id -or [string]$read.PeerInstallationId -cne $peer) {
    Stop-Identity 'IDENTITY_READBACK_MISMATCH'
}
Write-IdentityLine ("PIPELINE_INSTALLATION_IDENTITY=OK id={0} peer={1}" -f [string]$read.InstallationId, [string]$read.PeerInstallationId)
exit 0
