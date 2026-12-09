<#
.SYNOPSIS
  Non-actionable Telegram lifecycle notifications (STARTED / COMPLETED / FAILED / BLOCKED / RECOVERED).

.DESCRIPTION
  No inline keyboard. Does not create approval trust. Secrets redacted.
  Existing ACTION REQUIRED approval remains Send-TelegramJobApprovalRequest.ps1 only.
  Display format: telegram notification format v1 (DISPATCH-009).
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [ValidateSet('STARTED', 'COMPLETED', 'FAILED', 'BLOCKED', 'RECOVERED')]
    [string]$Kind,

    [Parameter(Mandatory = $true)]
    [string]$JobId,

    [string]$Stage = '',
    [string]$Detail = '',
    [string]$CapturePath = '',
    [string]$RepoRoot = '',
    [string]$Project = '',
    [switch]$DryRun
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$here = Split-Path -Parent $PSCommandPath
. (Join-Path $here 'ApprovalGateCommon.ps1')

function Protect-LifecycleText([string]$Text) {
    if ($null -eq $Text) { return '' }
    $botEnv = 'TELEGRAM_' + 'BOT_TOKEN'
    $chatEnv = 'TELEGRAM_' + 'CHAT_ID'
    $eq = [string][char]61
    $s = [string]$Text
    $s = $s -replace '(?i)bot\d{6,}:[A-Za-z0-9_-]{20,}', '[REDACTED_BOT_TOKEN]'
    $s = $s -replace ('(?i)' + [regex]::Escape($botEnv) + '\s*=\s*\S+'), ($botEnv + $eq + '[REDACTED]')
    $s = $s -replace ('(?i)' + [regex]::Escape($chatEnv) + '\s*=\s*\S+'), ($chatEnv + $eq + '[REDACTED]')
    $s = $s -replace '(?i)(CURSOR_API_KEY|OPENAI_API_KEY|GH_TOKEN|GITHUB_TOKEN)\s*=\s*\S+', '[REDACTED_ENV]'
    $s = Protect-NotificationHashRuns $s
    if ($s.Length -gt 500) { $s = $s.Substring(0, 500) + '…' }
    return $s
}

function Get-PipelineEnv([string]$Name) {
    $user = [Environment]::GetEnvironmentVariable($Name, 'User')
    if (-not [string]::IsNullOrWhiteSpace($user)) { return $user }
    $proc = [Environment]::GetEnvironmentVariable($Name, 'Process')
    if (-not [string]::IsNullOrWhiteSpace($proc)) { return $proc }
    return $null
}

function Get-LifecycleRepoRoot([string]$Hint) {
    if (-not [string]::IsNullOrWhiteSpace($Hint)) {
        return (Resolve-Path -LiteralPath $Hint).Path
    }
    return (Resolve-Path -LiteralPath (Join-Path $here '..')).Path
}

$detailSafe = Protect-LifecycleText $Detail
$stageSafe = Protect-LifecycleText $Stage
$jobSafe = Protect-LifecycleText $JobId

$proj = $Project
if ([string]::IsNullOrWhiteSpace($proj)) {
    $repo = Get-LifecycleRepoRoot -Hint $RepoRoot
    $proj = Get-ServedRepoProjectIdentity -RepoRoot $repo
}

$dash = Get-NotificationEmDash
$headline = ''
$emoji = ''
$nextLine = 'No action needed.'
switch ($Kind) {
    'COMPLETED' {
        $emoji = Get-NotificationEmoji 'green'
        $headline = 'Done'
        $nextLine = 'No action needed.'
    }
    'FAILED' {
        $emoji = Get-NotificationEmoji 'red'
        $headline = 'Failed'
        $nextLine = 'No action needed ' + $dash + ' alpha will handle it in chat.'
    }
    'BLOCKED' {
        $emoji = Get-NotificationEmoji 'red'
        $headline = 'Blocked'
        $nextLine = 'No action needed ' + $dash + ' alpha will handle it in chat.'
    }
    'RECOVERED' {
        $emoji = Get-NotificationEmoji 'green'
        $headline = 'Recovered'
        $nextLine = 'No action needed.'
    }
    'STARTED' {
        # FYI only; callers that still emit STARTED keep working without scope widen.
        $emoji = Get-NotificationEmoji 'inbox'
        $headline = 'Job started'
        $nextLine = 'No action needed.'
    }
}

$bodyLines = New-Object System.Collections.Generic.List[string]
$code = ''
if (-not [string]::IsNullOrWhiteSpace($stageSafe)) {
    # DISPATCH-031: verb matches kind (STARTED is not "Stopped at").
    $stageVerb = 'Stopped at'
    switch ($Kind) {
        'STARTED' { $stageVerb = 'Started at' }
        'COMPLETED' { $stageVerb = 'Finished at' }
        default { $stageVerb = 'Stopped at' }
    }
    [void]$bodyLines.Add(('{0} {1}.' -f $stageVerb, $stageSafe))
}
if (-not [string]::IsNullOrWhiteSpace($detailSafe)) {
    if (Test-NotificationInternalCode $detailSafe) {
        $code = $detailSafe.Trim()
    }
    else {
        [void]$bodyLines.Add($detailSafe)
    }
}
if ($bodyLines.Count -eq 0) {
    switch ($Kind) {
        'COMPLETED' { [void]$bodyLines.Add('Job completed.') }
        'FAILED' { [void]$bodyLines.Add('Job failed.') }
        'BLOCKED' { [void]$bodyLines.Add('Job blocked.') }
        'RECOVERED' { [void]$bodyLines.Add('Job recovered.') }
        default { [void]$bodyLines.Add('Job update.') }
    }
}
# Cap body to 4 lines per skeleton.
while ($bodyLines.Count -gt 4) { $bodyLines.RemoveAt($bodyLines.Count - 1) }

$clock = Get-NotificationJstClockLine -Code $code
$lines = New-Object System.Collections.Generic.List[string]
[void]$lines.Add(('{0} {1} {2} {3}' -f $emoji, $headline, $dash, $jobSafe))
[void]$lines.Add(('Project: {0}' -f $proj))
foreach ($b in $bodyLines) { [void]$lines.Add($b) }
[void]$lines.Add(('Next: {0}' -f $nextLine))
[void]$lines.Add($clock)
$text = ($lines -join "`n")

# Explicitly no reply_markup / inline_keyboard.
$payload = [ordered]@{
    chat_id                  = ''
    text                     = $text
    disable_web_page_preview = $true
}

Write-Host ("LIFECYCLE_KIND={0}" -f $Kind)
Write-Host ("LIFECYCLE_JOB={0}" -f $jobSafe)
Write-Host 'LIFECYCLE_KEYBOARD=NONE'

if (-not [string]::IsNullOrWhiteSpace($CapturePath)) {
    $capDir = Split-Path -Parent $CapturePath
    if (-not (Test-Path -LiteralPath $capDir)) {
        New-Item -ItemType Directory -Force -Path $capDir | Out-Null
    }
    $capObj = [ordered]@{
        kind             = $Kind
        job_id           = $jobSafe
        text             = $text
        keyboard         = $null
        has_reply_markup = $false
    }
    $utf8 = New-Object System.Text.UTF8Encoding $false
    [System.IO.File]::WriteAllText($CapturePath, (($capObj | ConvertTo-Json -Depth 5) + "`n"), $utf8)
    Write-Host ("LIFECYCLE_CAPTURE={0}" -f $CapturePath)
}

if ($DryRun) {
    Write-Host 'LIFECYCLE_NOTIFY=DRY_RUN'
    exit 0
}

$token = Get-PipelineEnv 'TELEGRAM_BOT_TOKEN'
$chat = Get-PipelineEnv 'TELEGRAM_CHAT_ID'
if ([string]::IsNullOrWhiteSpace($token) -or [string]::IsNullOrWhiteSpace($chat)) {
    Write-Host 'LIFECYCLE_NOTIFY=FAILED'
    Write-Host 'REASON=MISSING_TELEGRAM_ENV'
    exit 2
}
$payload['chat_id'] = $chat

try {
    $r = Invoke-TelegramApiJson -Token $token -Method 'sendMessage' -Payload $payload
    if (-not $r.Ok) {
        Write-Host 'LIFECYCLE_NOTIFY=FAILED'
        Write-Host ("REASON={0}" -f (Protect-LifecycleText $r.Reason))
        exit 2
    }
    Write-Host 'LIFECYCLE_NOTIFY=OK'
    exit 0
}
catch {
    Write-Host 'LIFECYCLE_NOTIFY=FAILED'
    Write-Host ("REASON={0}" -f (Protect-LifecycleText $_.Exception.Message))
    exit 2
}
