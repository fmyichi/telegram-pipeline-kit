<#
.SYNOPSIS
  Typed Executor MVP entry point — consume typed request JSON only.

.DESCRIPTION
  No arbitrary shell parameters. Invokes allowlisted operations from TypedExecutorCommon.
  Suitable for later Control Plane / Agent Adapter use.

.EXAMPLE
  powershell -NoProfile -ExecutionPolicy Bypass -File .\scripts\Invoke-TypedExecutor.ps1 `
    -RequestPath .\path\to\request.json

.EXAMPLE
  powershell -NoProfile -ExecutionPolicy Bypass -File .\scripts\Invoke-TypedExecutor.ps1 -LocalValidation
#>
[CmdletBinding()]
param(
    [string]$RequestPath = '',
    [string]$RequestJson = '',
    [string]$RepoRoot = '',
    [int]$TimeoutSec = 120,
    [switch]$LocalValidation,
    # Host/bridge-propagated deny-only scope (both required together when either is set).
    [string]$SingleJobId = '',
    [string]$ExpectedLiveContentHash = ''
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$here = Split-Path -Parent $PSCommandPath
. (Join-Path $here 'ApprovalGateCommon.ps1')
. (Join-Path $here 'PipelineFinalizerCommon.ps1')
. (Join-Path $here 'ReadyFinalizerRunnerCommon.ps1')
. (Join-Path $here 'SingleJobExecutionScopeCommon.ps1')
. (Join-Path $here 'TypedExecutorCommon.ps1')

function Get-RepoRoot([string]$Hint) {
    if (-not [string]::IsNullOrWhiteSpace($Hint)) {
        return (Get-FinalizerNormalizedPath (Resolve-Path -LiteralPath $Hint).Path)
    }
    return (Get-FinalizerNormalizedPath (Resolve-Path -LiteralPath (Join-Path $here '..')).Path)
}

if ($LocalValidation) {
    $val = Join-Path $here 'Invoke-TypedExecutorValidation.ps1'
    $argList = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $val)
    if (-not [string]::IsNullOrWhiteSpace($RepoRoot)) {
        $argList += @('-RepoRoot', $RepoRoot)
    }
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    & powershell.exe @argList
    $code = $LASTEXITCODE
    $ErrorActionPreference = $prev
    exit $code
}

$repo = Get-RepoRoot -Hint $RepoRoot
Write-Host ("TYPED_EXECUTOR_REPO={0}" -f $repo)

$scopeSet = Set-SingleJobExecutionScope -JobId $SingleJobId -ExpectedLiveContentHash $ExpectedLiveContentHash
if (-not $scopeSet.Ok) {
    Write-Host 'TYPED_EXECUTOR_RESULT=REJECTED'
    Write-Host ("REASON={0}" -f $scopeSet.Reason)
    exit 4
}
$scopeSnap = Get-SingleJobExecutionScopeSnapshot
Write-Host ("SINGLE_JOB_SCOPE_ACTIVE={0}" -f $scopeSnap.Active)
if ($scopeSnap.Active) {
    Write-Host ("SINGLE_JOB_SCOPE_JOB_ID={0}" -f $scopeSnap.JobId)
    Write-Host 'SINGLE_JOB_SCOPE_HASH_BOUND=True'
}

if ([string]::IsNullOrWhiteSpace($RequestPath) -and [string]::IsNullOrWhiteSpace($RequestJson)) {
    Write-Host 'TYPED_EXECUTOR_RESULT=REJECTED'
    Write-Host 'REASON=REQUEST_REQUIRED'
    exit 2
}
if (-not [string]::IsNullOrWhiteSpace($RequestPath) -and -not [string]::IsNullOrWhiteSpace($RequestJson)) {
    Write-Host 'TYPED_EXECUTOR_RESULT=REJECTED'
    Write-Host 'REASON=REQUEST_INPUT_CONFLICT'
    exit 2
}

$rawJson = $RequestJson
if (-not [string]::IsNullOrWhiteSpace($RequestPath)) {
    if (-not (Test-Path -LiteralPath $RequestPath)) {
        Write-Host 'TYPED_EXECUTOR_RESULT=REJECTED'
        Write-Host 'REASON=REQUEST_PATH_MISSING'
        exit 3
    }
    $rawJson = Get-Content -LiteralPath $RequestPath -Raw -Encoding UTF8
}

try {
    $obj = $rawJson | ConvertFrom-Json
}
catch {
    Write-Host 'TYPED_EXECUTOR_RESULT=REJECTED'
    Write-Host 'REASON=REQUEST_JSON_INVALID'
    exit 2
}

$req = ConvertTo-TypedHashtable $obj
$result = Invoke-TypedExecutorRequest -Request $req -RepoRoot $repo -TimeoutSec $TimeoutSec

Write-Host ("TYPED_EXECUTOR_RESULT={0}" -f $result['status'])
if (-not [string]::IsNullOrWhiteSpace([string]$result['reason'])) {
    Write-Host ("REASON={0}" -f $result['reason'])
}
Write-Host ("REQUEST_ID={0}" -f $result['request_id'])
Write-Host ("AUDIT_ID={0}" -f $result['audit_id'])
Write-Host '-----RESULT_JSON-----'
($result | ConvertTo-Json -Depth 10)
Write-Host '-----END-----'

if ([string]$result['status'] -eq 'SUCCEEDED') { exit 0 }
if ([string]$result['status'] -in @('REJECTED', 'DENIED_APPROVAL')) { exit 4 }
if ([string]$result['status'] -eq 'TIMEOUT') { exit 5 }
exit 6
