# DISPATCH-041 Change 1. Validates a clone, then upserts the per-PC registry.
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$RepoRoot,
    [string]$SwitchHome = ''
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'PipelineSwitchCommon.ps1')
$result = Register-PipelineSwitchInstallation -RepoRoot $RepoRoot -SwitchHome $SwitchHome
if ($result.Ok) {
    Write-Output ("REGISTER_OK clone={0} repo={1} installation_id={2}" -f $result.Clone, $result.Repo, $result.InstallationId)
    exit 0
}
Write-Output ("REGISTER_REFUSE reason={0}" -f $result.Reason)
exit 1