<#
.SYNOPSIS
  Enqueue an Agent Adapter Core JSON request into the Host Agent Task bridge spool.

.DESCRIPTION
  Writes START_TASK (or other Core ops) into .pipeline-local/agent-tasks/pending/.
  Does NOT execute. Control Plane Host claims via AgentTaskBridgeCommon and invokes
  ONLY scripts/Invoke-AgentAdapterCore.ps1 (never Cursor CLI directly).

.EXAMPLE
  powershell -NoProfile -ExecutionPolicy Bypass -File .\scripts\Enqueue-AgentTaskRequest.ps1 `
    -RequestPath .\path\to\start-task.json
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
. (Join-Path $here 'AgentTaskBridgeCommon.ps1')

function Get-RepoRoot([string]$Hint) {
    if (-not [string]::IsNullOrWhiteSpace($Hint)) {
        return (Get-FinalizerNormalizedPath (Resolve-Path -LiteralPath $Hint).Path)
    }
    return (Get-FinalizerNormalizedPath (Resolve-Path -LiteralPath (Join-Path $here '..')).Path)
}

if ([string]::IsNullOrWhiteSpace($RequestPath) -and [string]::IsNullOrWhiteSpace($RequestJson)) {
    Write-Host 'AGENT_TASK_ENQUEUE=REJECTED'
    Write-Host 'REASON=REQUEST_REQUIRED'
    exit 2
}
if (-not [string]::IsNullOrWhiteSpace($RequestPath) -and -not [string]::IsNullOrWhiteSpace($RequestJson)) {
    Write-Host 'AGENT_TASK_ENQUEUE=REJECTED'
    Write-Host 'REASON=REQUEST_INPUT_CONFLICT'
    exit 2
}

$repo = Get-RepoRoot -Hint $RepoRoot
Initialize-AgentTaskBridgeSpool $repo

$raw = $RequestJson
if (-not [string]::IsNullOrWhiteSpace($RequestPath)) {
    if (-not (Test-Path -LiteralPath $RequestPath)) {
        Write-Host 'AGENT_TASK_ENQUEUE=REJECTED'
        Write-Host 'REASON=REQUEST_PATH_MISSING'
        exit 3
    }
    $raw = Get-Content -LiteralPath $RequestPath -Raw -Encoding UTF8
}

if ([System.Text.Encoding]::UTF8.GetByteCount($raw) -gt $script:AgentTaskBridgeMaxRequestBytes) {
    Write-Host 'AGENT_TASK_ENQUEUE=REJECTED'
    Write-Host 'REASON=REQUEST_TOO_LARGE'
    exit 4
}

try {
    $obj = $raw | ConvertFrom-Json
}
catch {
    Write-Host 'AGENT_TASK_ENQUEUE=REJECTED'
    Write-Host 'REASON=REQUEST_JSON_INVALID'
    exit 2
}

$rid = ''
if ($null -ne $obj.request_id) { $rid = [string]$obj.request_id }
$name = Get-AgentTaskBridgeSafeFileName $rid
if ([string]::IsNullOrWhiteSpace($name)) {
    Write-Host 'AGENT_TASK_ENQUEUE=REJECTED'
    Write-Host 'REASON=BAD_REQUEST_ID'
    exit 2
}

$op = ''
if ($null -ne $obj.operation) { $op = [string]$obj.operation }
if ($op -notin @('DISCOVER_CAPABILITIES', 'START_TASK', 'GET_TASK_STATUS', 'GET_TASK_RESULT', 'CANCEL_TASK')) {
    Write-Host 'AGENT_TASK_ENQUEUE=REJECTED'
    Write-Host 'REASON=UNKNOWN_OPERATION'
    exit 4
}

if ($raw -match '(?i)"(command|shell|argv|executable|executable_path|script_path|cwd_override|cursor_api_key)"\s*:') {
    Write-Host 'AGENT_TASK_ENQUEUE=REJECTED'
    Write-Host 'REASON=FORBIDDEN_FIELD'
    exit 4
}

$pending = Get-AgentTaskBridgeRequestsDir -RepoRoot $repo -Leaf 'pending'
$dest = Join-Path $pending $name
if (Test-Path -LiteralPath $dest) {
    Write-Host 'AGENT_TASK_ENQUEUE=REJECTED'
    Write-Host 'REASON=PENDING_EXISTS'
    Write-Host ("REQUEST_ID={0}" -f $rid)
    exit 5
}

$tmp = $dest + '.tmp'
$utf8 = New-Object System.Text.UTF8Encoding $false
[System.IO.File]::WriteAllText($tmp, $raw.TrimEnd() + "`n", $utf8)
Move-Item -LiteralPath $tmp -Destination $dest -Force

Write-Host 'AGENT_TASK_ENQUEUE=OK'
Write-Host ("REQUEST_ID={0}" -f $rid)
Write-Host ("PENDING_PATH={0}" -f $dest)
exit 0
