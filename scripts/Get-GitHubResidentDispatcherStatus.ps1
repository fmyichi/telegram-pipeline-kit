<#
.SYNOPSIS
  Machine-readable status for the GitHub resident dispatcher (DISPATCH-010).

.DESCRIPTION
  Prints one line:
    DISPATCHER_STATUS alive=<pid|0> mode=<Watch|OneShot|none> shutdown=<True|False> repo=<owner/name|unknown>
#>
[CmdletBinding()]
param(
    [string]$RepoRoot = ''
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

function Get-GuardRepoRoot([string]$Hint) {
    if (-not [string]::IsNullOrWhiteSpace($Hint)) {
        return (Resolve-Path -LiteralPath $Hint).Path
    }
    return (Resolve-Path -LiteralPath (Join-Path $here '..')).Path
}

try {
    $repo = Get-GuardRepoRoot -Hint $RepoRoot
    $aliveList = @(Find-GitHubResidentDispatcherProcesses -RepoRoot $repo)
    $pidOut = 0
    $mode = 'none'
    if ($aliveList.Count -gt 0) {
        $pidOut = [int]$aliveList[0].Pid
        $mode = [string]$aliveList[0].Mode
    }
    $shutdown = Get-GitHubResidentDispatcherShutdownFlag -RepoRoot $repo
    $repoId = 'unknown'
    try {
        if (Get-Command Initialize-PipelineRepoBindingForProcess -ErrorAction SilentlyContinue) {
            [void](Initialize-PipelineRepoBindingForProcess -RepoRoot $repo)
        }
        if (Get-Command Get-FinalizerRepoIdentity -ErrorAction SilentlyContinue) {
            $id = Get-FinalizerRepoIdentity -RepoRoot $repo
            if ([bool]$id.Ok -and -not [string]::IsNullOrWhiteSpace([string]$id.Identity)) {
                $repoId = [string]$id.Identity
            }
        }
    }
    catch { }

    Write-Output ("DISPATCHER_STATUS alive={0} mode={1} shutdown={2} repo={3}" -f `
            $pidOut, $mode, $(if ($shutdown) { 'True' } else { 'False' }), $repoId)
    exit 0
}
catch {
    Write-Output 'DISPATCHER_STATUS alive=0 mode=none shutdown=False repo=unknown'
    Write-Output ("DETAIL={0}" -f $_.Exception.Message)
    exit 1
}
