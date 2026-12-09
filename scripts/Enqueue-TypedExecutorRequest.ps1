<#
.SYNOPSIS
  Enqueue a Typed Executor JSON request into the Control Plane bridge spool.

.DESCRIPTION
  Writes/copies a typed request into .pipeline-local/typed-executor/requests/pending/.
  Does NOT execute the request. Not a shell/command runner.
  Preferred measured producer for no-Run E2E: write the JSON file via non-shell
  tools into pending/ (same layout). This helper is for local/manual setup
  outside measured Cursor Agent Shell stages.

.EXAMPLE
  powershell -NoProfile -ExecutionPolicy Bypass -File .\scripts\Enqueue-TypedExecutorRequest.ps1 `
    -RequestPath .\path\to\request.json
#>
[CmdletBinding()]
param(
    [string]$RequestPath = '',
    [string]$RequestJson = '',
    [string]$RepoRoot = ''
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$here = Split-Path -Parent $PSCommandPath
. (Join-Path $here 'PipelineFinalizerCommon.ps1')
. (Join-Path $here 'TypedExecutorBridgeCommon.ps1')

function Get-RepoRoot([string]$Hint) {
    if (-not [string]::IsNullOrWhiteSpace($Hint)) {
        return (Get-FinalizerNormalizedPath (Resolve-Path -LiteralPath $Hint).Path)
    }
    return (Get-FinalizerNormalizedPath (Resolve-Path -LiteralPath (Join-Path $here '..')).Path)
}

if ([string]::IsNullOrWhiteSpace($RequestPath) -and [string]::IsNullOrWhiteSpace($RequestJson)) {
    Write-Host 'TYPED_BRIDGE_ENQUEUE=REJECTED'
    Write-Host 'REASON=REQUEST_REQUIRED'
    exit 2
}
if (-not [string]::IsNullOrWhiteSpace($RequestPath) -and -not [string]::IsNullOrWhiteSpace($RequestJson)) {
    Write-Host 'TYPED_BRIDGE_ENQUEUE=REJECTED'
    Write-Host 'REASON=REQUEST_INPUT_CONFLICT'
    exit 2
}

$repo = Get-RepoRoot -Hint $RepoRoot
Initialize-TypedBridgeSpool $repo

$raw = $RequestJson
if (-not [string]::IsNullOrWhiteSpace($RequestPath)) {
    if (-not (Test-Path -LiteralPath $RequestPath)) {
        Write-Host 'TYPED_BRIDGE_ENQUEUE=REJECTED'
        Write-Host 'REASON=REQUEST_PATH_MISSING'
        exit 3
    }
    $raw = Get-Content -LiteralPath $RequestPath -Raw -Encoding UTF8
}

try {
    $obj = $raw | ConvertFrom-Json
}
catch {
    Write-Host 'TYPED_BRIDGE_ENQUEUE=REJECTED'
    Write-Host 'REASON=REQUEST_JSON_INVALID'
    exit 2
}

$rid = ''
if ($null -ne $obj.request_id) { $rid = [string]$obj.request_id }
$name = Get-TypedBridgeSafeFileName $rid
if ([string]::IsNullOrWhiteSpace($name)) {
    Write-Host 'TYPED_BRIDGE_ENQUEUE=REJECTED'
    Write-Host 'REASON=BAD_REQUEST_ID'
    exit 2
}

# Reject obvious injection keys at enqueue (defense in depth; Executor still rechecks)
$blob = $raw
if ($blob -match '(?i)"(command|shell|argv|executable_path|script_path)"\s*:') {
    Write-Host 'TYPED_BRIDGE_ENQUEUE=REJECTED'
    Write-Host 'REASON=FORBIDDEN_FIELD'
    exit 4
}

$pending = Get-TypedBridgeRequestsDir -RepoRoot $repo -Leaf 'pending'
$dest = Join-Path $pending $name
if (Test-Path -LiteralPath $dest) {
    Write-Host 'TYPED_BRIDGE_ENQUEUE=REJECTED'
    Write-Host 'REASON=PENDING_EXISTS'
    Write-Host ("REQUEST_ID={0}" -f $rid)
    exit 5
}

$tmp = $dest + '.tmp'
$utf8 = New-Object System.Text.UTF8Encoding $false
[System.IO.File]::WriteAllText($tmp, $raw.TrimEnd() + "`n", $utf8)
Move-Item -LiteralPath $tmp -Destination $dest -Force

Write-Host 'TYPED_BRIDGE_ENQUEUE=OK'
Write-Host ("REQUEST_ID={0}" -f $rid)
Write-Host ("PENDING_PATH={0}" -f $dest)
exit 0
