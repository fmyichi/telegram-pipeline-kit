<#
.SYNOPSIS
  Write a non-authoritative Job Intake wake-up hint (check origin).
#>
[CmdletBinding()]
param(
    [ValidateSet('check_origin', 'check_job')]
    [string]$Hint = 'check_origin',
    [string]$JobId = '',
    [string]$RepoRoot = ''
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$here = Split-Path -Parent $PSCommandPath
. (Join-Path $here 'PipelineFinalizerCommon.ps1')
. (Join-Path $here 'JobIntakeCommon.ps1')

function Get-RepoRoot([string]$HintPath) {
    if (-not [string]::IsNullOrWhiteSpace($HintPath)) {
        return (Get-FinalizerNormalizedPath (Resolve-Path -LiteralPath $HintPath).Path)
    }
    return (Get-FinalizerNormalizedPath (Resolve-Path -LiteralPath (Join-Path $here '..')).Path)
}

$repo = Get-RepoRoot -HintPath $RepoRoot
$r = Write-JobIntakeWakeHint -RepoRoot $repo -Hint $Hint -JobId $JobId
if (-not $r.Ok) {
    Write-Host 'WAKE_HINT=REJECTED'
    Write-Host ("REASON={0}" -f $r.Reason)
    exit 2
}
Write-Host 'WAKE_HINT=OK'
Write-Host ("HINT={0}" -f $Hint)
Write-Host 'NOTE=non-authoritative; poll remains sufficient'
exit 0
