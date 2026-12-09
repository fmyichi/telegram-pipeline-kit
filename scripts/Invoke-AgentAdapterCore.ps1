<#
.SYNOPSIS
  Vendor-neutral Agent Adapter Core entry — JSON request only; no vendor runtime.

.EXAMPLE
  powershell -NoProfile -ExecutionPolicy Bypass -File .\scripts\Invoke-AgentAdapterCore.ps1 `
    -RequestPath .\req.json

.EXAMPLE
  powershell -NoProfile -ExecutionPolicy Bypass -File .\scripts\Invoke-AgentAdapterCore.ps1 -LocalValidation
#>
[CmdletBinding()]
param(
    [string]$RequestPath = '',
    [string]$RequestJson = '',
    [string]$RepoRoot = '',
    [switch]$LocalValidation
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$here = Split-Path -Parent $PSCommandPath
. (Join-Path $here 'ApprovalGateCommon.ps1')
. (Join-Path $here 'PipelineFinalizerCommon.ps1')
. (Join-Path $here 'AgentAdapterCommon.ps1')

function Get-RepoRoot([string]$Hint) {
    if (-not [string]::IsNullOrWhiteSpace($Hint)) {
        return (Get-FinalizerNormalizedPath (Resolve-Path -LiteralPath $Hint).Path)
    }
    return (Get-FinalizerNormalizedPath (Resolve-Path -LiteralPath (Join-Path $here '..')).Path)
}

if ($LocalValidation) {
    $val = Join-Path $here 'Invoke-AgentAdapterValidation.ps1'
    $argList = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $val)
    if (-not [string]::IsNullOrWhiteSpace($RepoRoot)) { $argList += @('-RepoRoot', $RepoRoot) }
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    & powershell.exe @argList
    $code = $LASTEXITCODE
    $ErrorActionPreference = $prev
    exit $code
}

$repo = Get-RepoRoot -Hint $RepoRoot
Write-Host ("AGENT_ADAPTER_CORE_REPO={0}" -f $repo)

if ([string]::IsNullOrWhiteSpace($RequestPath) -and [string]::IsNullOrWhiteSpace($RequestJson)) {
    Write-Host 'AGENT_ADAPTER_RESULT=REJECTED'
    Write-Host 'REASON=REQUEST_REQUIRED'
    exit 2
}
if (-not [string]::IsNullOrWhiteSpace($RequestPath) -and -not [string]::IsNullOrWhiteSpace($RequestJson)) {
    Write-Host 'AGENT_ADAPTER_RESULT=REJECTED'
    Write-Host 'REASON=REQUEST_INPUT_CONFLICT'
    exit 2
}

$rawJson = $RequestJson
if (-not [string]::IsNullOrWhiteSpace($RequestPath)) {
    if (-not (Test-Path -LiteralPath $RequestPath)) {
        Write-Host 'AGENT_ADAPTER_RESULT=REJECTED'
        Write-Host 'REASON=REQUEST_PATH_MISSING'
        exit 3
    }
    $rawJson = Get-Content -LiteralPath $RequestPath -Raw -Encoding UTF8
}

try {
    $obj = $rawJson | ConvertFrom-Json
}
catch {
    Write-Host 'AGENT_ADAPTER_RESULT=REJECTED'
    Write-Host 'REASON=REQUEST_JSON_INVALID'
    exit 2
}

$req = ConvertTo-AgentAdapterHashtable $obj
$result = Invoke-AgentAdapterCoreRequest -Request $req -RepoRoot $repo

Write-Host ("AGENT_ADAPTER_RESULT={0}" -f $result['status'])
if (-not [string]::IsNullOrWhiteSpace([string]$result['reason'])) {
    Write-Host ("REASON={0}" -f $result['reason'])
}
Write-Host ("REQUEST_ID={0}" -f $result['request_id'])
Write-Host ("AUDIT_ID={0}" -f $result['audit_id'])
Write-Host '-----RESULT_JSON-----'
($result | ConvertTo-Json -Depth 12)
Write-Host '-----END-----'

if ([string]$result['status'] -eq 'SUCCEEDED') { exit 0 }
if ([string]$result['status'] -eq 'REJECTED') { exit 4 }
exit 6
