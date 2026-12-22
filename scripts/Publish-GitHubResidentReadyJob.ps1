<#
.SYNOPSIS
  Operator-only local publication decision for a parked GitHub resident Job (DISPATCH-027).
.DESCRIPTION
  A resident Job whose READY passed the scope check parks at
  AWAITING_PUBLICATION_DECISION. Telegram approval authorized execution only;
  this tool records the local publish decision bound to the exact job_id +
  READY fingerprint + live Job hash:

    .pipeline-local\publication-decisions\<job_id>.json

  The resident dispatcher then relaunches the Job and the Ready Finalizer Runner
  publishes it through the unchanged Finalizer. Refuses when the Job is not parked,
  was discarded, the READY changed, or the workspace holds foreign dirt.
  DISPATCH-082: a job Blocked on drift is finalized against current main when the
  recorded deliverable fingerprint still matches the files on disk. A mismatch is refused.
  Invoked by a human operator only.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$RepoRoot,
    [Parameter(Mandatory = $true)][string]$JobId,
    [string]$ReadyFingerprint = ''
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
$result = Publish-GitHubResidentReadyJobDecision -RepoRoot $root -JobId $JobId -ReadyFingerprint $ReadyFingerprint
if (-not [bool]$result.Ok) {
    Write-Output ("PUBLISH_DECISION_REFUSED reason={0} job_id={1} detail={2}" -f `
            [string]$result.Reason, $JobId, [string]$result.Detail)
    exit 1
}

Write-Output ("PUBLISH_DECISION_OK job_id={0} ready_fingerprint={1} deliverables={2} decision={3}" -f `
        $JobId, [string]$result.ReadyFingerprint, @($result.Deliverables).Count, [string]$result.DecisionPath)
exit 0
