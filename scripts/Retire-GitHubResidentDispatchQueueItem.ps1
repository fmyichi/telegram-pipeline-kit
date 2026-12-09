<#
.SYNOPSIS
  Operator-only retirement of a stale GitHub resident dispatch queue item.
.DESCRIPTION
  Marks a queue entry terminal (OPERATOR_RETIRED) when the dispatcher is shut
  down, no owned child is alive, id+hash match exactly, and terminal evidence
  exists (consumed gate, intake terminal divergence, or finalizer terminal).
  Never starts processes; never mutates intake, gate, PAC, or finalizer records.
  Invoked by a human operator only; no pipeline component may call it.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$RepoRoot,
    [Parameter(Mandatory = $true)][string]$JobId,
    [Parameter(Mandatory = $true)][string]$ContentSha256
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$here = Split-Path -Parent $PSCommandPath
. (Join-Path $here 'ApprovalGateCommon.ps1')
. (Join-Path $here 'PipelineFinalizerCommon.ps1')
. (Join-Path $here 'JobIntakeCommon.ps1')
. (Join-Path $here 'ReadyFinalizerRunnerCommon.ps1')
. (Join-Path $here 'GitHubResidentDispatchCommon.ps1')

$root = (Resolve-Path -LiteralPath $RepoRoot).Path
$result = Retire-GitHubResidentDispatchQueueItem -RepoRoot $root -JobId $JobId -ContentSha256 $ContentSha256
if (-not [bool]$result.Ok) {
    Write-Output ("RETIRE_REFUSED reason={0} job_id={1} content_sha256={2}" -f `
            [string]$result.Reason, $JobId, $ContentSha256.ToLowerInvariant())
    exit 1
}

Write-Output ("RETIRE_OK reason={0} job_id={1} content_sha256={2} evidence={3}" -f `
        [string]$result.Reason, $JobId, $ContentSha256.ToLowerInvariant(), `
        $(if ($null -ne $result.PSObject.Properties['Evidence']) { [string]$result.Evidence } else { '' }))
exit 0
