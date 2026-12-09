<#
.SYNOPSIS
  Operator-only discard of a parked GitHub resident Job (DISPATCH-027).
.DESCRIPTION
  For a Job parked at AWAITING_PUBLICATION_DECISION with no publish decision:
  restores this Job's tracked deliverables to HEAD, removes its untracked
  deliverables and READY report, writes the discard record
  (.pipeline-local\publication-decisions\<job_id>.discarded.json) and marks
  intake / resident queue DISCARDED so the Job is never published or relaunched.

  DISCARD_REFUSED (exit 1): preconditions not met, nothing changed.
  DISCARD_STOP (exit 2): unsafe or incomplete restore; inspect the workspace manually.
  Never starts processes; never runs git commit/push. Invoked by a human operator only.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$RepoRoot,
    [Parameter(Mandatory = $true)][string]$JobId
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$here = Split-Path -Parent $PSCommandPath
. (Join-Path $here 'ApprovalGateCommon.ps1')
. (Join-Path $here 'PipelineFinalizerCommon.ps1')
. (Join-Path $here 'JobIntakeCommon.ps1')
. (Join-Path $here 'ReadyFinalizerRunnerCommon.ps1')
. (Join-Path $here 'GitHubResidentDispatchCommon.ps1')
. (Join-Path $here 'PublicationDecisionCommon.ps1')

$root = (Resolve-Path -LiteralPath $RepoRoot).Path
$result = Discard-GitHubResidentReadyJob -RepoRoot $root -JobId $JobId
if (-not [bool]$result.Ok) {
    $tag = if ([bool]$result.Stop) { 'DISCARD_STOP' } else { 'DISCARD_REFUSED' }
    Write-Output ("{0} reason={1} job_id={2} detail={3}" -f $tag, [string]$result.Reason, $JobId, [string]$result.Detail)
    if ([bool]$result.Stop) { exit 2 }
    exit 1
}

Write-Output ("DISCARD_OK job_id={0} restored={1} removed={2}" -f `
        $JobId, (@($result.RestoredPaths) -join ','), (@($result.RemovedPaths) -join ','))
exit 0
