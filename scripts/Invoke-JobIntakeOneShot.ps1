<#
.SYNOPSIS
  One-shot Job Intake cycle using current on-disk scripts (poll authoritative).

.DESCRIPTION
  Used for bounded live proof when the long-running Host process has not been
  restarted to pick up script changes. Same Invoke-JobIntakeCycle as Host.
  Does not git commit/push. Does not call Enqueue-AgentTaskRequest.ps1 directly.
#>
[CmdletBinding()]
param(
    [string]$RepoRoot = '',
    [int]$MaxJobsPerCycle = 1,
    [switch]$SkipWakeConsume
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$here = Split-Path -Parent $PSCommandPath
. (Join-Path $here 'ApprovalGateCommon.ps1')
. (Join-Path $here 'PipelineFinalizerCommon.ps1')
. (Join-Path $here 'AgentTaskBridgeCommon.ps1')
. (Join-Path $here 'JobIntakeCommon.ps1')

function Get-RepoRoot([string]$Hint) {
    if (-not [string]::IsNullOrWhiteSpace($Hint)) {
        return (Get-FinalizerNormalizedPath (Resolve-Path -LiteralPath $Hint).Path)
    }
    return (Get-FinalizerNormalizedPath (Resolve-Path -LiteralPath (Join-Path $here '..')).Path)
}

$repo = Get-RepoRoot -Hint $RepoRoot
if ($MaxJobsPerCycle -gt 0) { $script:JobIntakeMaxJobsPerCycle = $MaxJobsPerCycle }

Write-Host ("JOB_INTAKE_ONESHOT_REPO={0}" -f $repo)
$r = Invoke-JobIntakeCycle -RepoRoot $repo -SkipWakeConsume:$SkipWakeConsume
Write-Host ("JOB_INTAKE_ONESHOT_STATUS={0}" -f $r.Status)
Write-Host ("JOB_INTAKE_ONESHOT_REASON={0}" -f $r.Reason)
Write-Host ("JOB_INTAKE_ONESHOT_JOB={0}" -f $r.JobId)
Write-Host ("JOB_INTAKE_ONESHOT_REQUEST_ID={0}" -f $r.RequestId)
Write-Host ("JOB_INTAKE_ONESHOT_ENQUEUED={0}" -f $r.Enqueued)
Write-Host ("JOB_INTAKE_ONESHOT_WAKE={0}" -f $r.WakeConsumed)
Write-Host ("JOB_INTAKE_ONESHOT_ORIGIN={0}" -f $r.OriginSha)
if ($r.Enqueued) { exit 0 }
if ($r.Status -eq 'REPLAY') { exit 0 }
exit 3
