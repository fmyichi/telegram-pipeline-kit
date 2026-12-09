<#
.SYNOPSIS
  Harmless fixture intended to surface Cursor native Run / Auto-review.

.DESCRIPTION
  Performs a single read-only Telegram getMe (identity ping). Does NOT call
  getUpdates, does NOT receive approvals, does NOT mutate approval state.
  Used only so a Cursor Agent Shell invocation predictably requests native Run
  when Auto-review gates external chat API access.
#>
[CmdletBinding()]
param()

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$here = Split-Path -Parent $PSCommandPath
. (Join-Path $here 'ApprovalGateCommon.ps1')

Write-Output 'CURSOR_RUN_PROMPT_FIXTURE=START'
Write-Output 'FIXTURE_KIND=TELEGRAM_GETME_READONLY'
Write-Output 'GETUPDATES=NO'
Write-Output 'APPROVAL_STATE_MUTATION=NO'

$token = Get-PipelineEnvValue -Name 'TELEGRAM_BOT_TOKEN'
if ([string]::IsNullOrWhiteSpace($token)) {
    Write-Output 'CURSOR_RUN_PROMPT_FIXTURE=FAILED'
    Write-Output 'REASON=TELEGRAM_ENV_MISSING'
    exit 2
}

try {
    $resp = Invoke-TelegramApiGet -Token $token -Method 'getMe' -Query @{} -TimeoutMs 15000
    if ($resp -and $resp.ok -eq $true) {
        Write-Output 'CURSOR_RUN_PROMPT_FIXTURE=OK'
        Write-Output 'SIDE_EFFECTS=NONE'
        exit 0
    }
    Write-Output 'CURSOR_RUN_PROMPT_FIXTURE=FAILED'
    Write-Output 'REASON=TELEGRAM_API_NOT_OK'
    exit 2
}
finally {
    $token = $null
}
