<#
.SYNOPSIS
  Harmless Phase-A/B fixture for Cursor native Run prompt observation.

.DESCRIPTION
  Read-only / echo-only. No network, no Git mutation, no Telegram.
  Intended to be invoked via Cursor Agent Shell so a native Run prompt appears.
#>
[CmdletBinding()]
param()
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
Write-Output 'CURSOR_RUN_RESUME_FIXTURE=OK'
Write-Output ('UTC={0}' -f (Get-Date).ToUniversalTime().ToString('o'))
Write-Output 'SIDE_EFFECTS=NONE'
exit 0
