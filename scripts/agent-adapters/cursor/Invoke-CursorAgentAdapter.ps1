<#
.SYNOPSIS
  Cursor Agent Adapter entry — vendor-specific; Core-facing normalized results only.

.EXAMPLE
  powershell -NoProfile -ExecutionPolicy Bypass -File .\scripts\agent-adapters\cursor\Invoke-CursorAgentAdapter.ps1 -Discover
#>
[CmdletBinding()]
param(
    [switch]$Discover,
    [string]$TaskPath = '',
    [string]$RepoRoot = '',
    [switch]$AllowLiveLaunch,
    [switch]$LocalValidation
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$here = Split-Path -Parent $PSCommandPath
$repoHint = if ($RepoRoot) { $RepoRoot } else { Join-Path $here '..\..\..' }
$repo = (Resolve-Path -LiteralPath $repoHint).Path

. (Join-Path $repo 'scripts\ApprovalGateCommon.ps1')
. (Join-Path $repo 'scripts\PipelineFinalizerCommon.ps1')
. (Join-Path $repo 'scripts\AgentAdapterCommon.ps1')
. (Join-Path $here 'CursorAgentAdapterCommon.ps1')

if ($LocalValidation) {
    $val = Join-Path $here 'Invoke-CursorAgentAdapterValidation.ps1'
    & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $val -RepoRoot $repo
    exit $LASTEXITCODE
}

if ($Discover) {
    $d = Get-CursorAdapterDiscovery
    Write-Host ("CURSOR_ADAPTER_DISCOVERY={0}" -f $d['discovery'])
    Write-Host ("REASON={0}" -f $d['reason'])
    Write-Host '-----JSON-----'
    ($d | ConvertTo-Json -Depth 8)
    Write-Host '-----END-----'
    exit 0
}

if ([string]::IsNullOrWhiteSpace($TaskPath) -or -not (Test-Path -LiteralPath $TaskPath)) {
    Write-Host 'CURSOR_ADAPTER_RESULT=FAILED'
    Write-Host 'REASON=TASK_PATH_REQUIRED'
    exit 2
}

$task = ConvertTo-AgentAdapterHashtable (Get-Content -LiteralPath $TaskPath -Raw -Encoding UTF8 | ConvertFrom-Json)
$result = Invoke-CursorAgentAdapterTask -Task $task -RepoRoot $repo -AllowLiveLaunch:$AllowLiveLaunch
Write-Host ("CURSOR_ADAPTER_RESULT={0}" -f $result['status'])
Write-Host '-----JSON-----'
($result | ConvertTo-Json -Depth 10)
Write-Host '-----END-----'
if ([string]$result['status'] -eq 'SUCCEEDED') { exit 0 }
if ([string]$result['status'] -eq 'BLOCKED') { exit 5 }
exit 6
