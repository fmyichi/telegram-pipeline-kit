<#
.SYNOPSIS
  Send an actionable Telegram notification for the houdini-ue-vr-pipeline.

.DESCRIPTION
  Separates internal Job status from user-facing Actionable Notifications.
  Secrets are read only from environment variables (User preferred, then Process):
    TELEGRAM_BOT_TOKEN
    TELEGRAM_CHAT_ID

  Never logs token, chat id, or URLs that embed the token.

  Exit codes:
    0 = notification delivered (HTTP success from Telegram API)
    2 = notification delivery failed (missing env, network, API error)
    1 = invalid arguments / usage

  Delivery failure must NOT be treated as failure of the calling UE/Houdini Job.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [ValidateSet('VR_READY', 'NEEDS_ALPHA', 'NEEDS_USER_ACTION', 'JOB_RECEIVED')]
    [string]$Type,

    [Parameter(Mandatory = $true)]
    [string]$Agent,

    [Parameter(Mandatory = $true)]
    [string]$JobId,

    [Parameter(Mandatory = $true)]
    [string]$Summary,

    [Parameter(Mandatory = $true)]
    [string]$NextAction,

    [string]$Project = '',

    [string]$Result = '',

    [string]$RepoRoot = '',

    [switch]$DryRun
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$here = Split-Path -Parent $PSCommandPath
. (Join-Path $here 'ApprovalGateCommon.ps1')

function Get-PipelineEnv {
    param([Parameter(Mandatory = $true)][string]$Name)
    $user = [Environment]::GetEnvironmentVariable($Name, 'User')
    if (-not [string]::IsNullOrWhiteSpace($user)) { return $user }
    $proc = [Environment]::GetEnvironmentVariable($Name, 'Process')
    if (-not [string]::IsNullOrWhiteSpace($proc)) { return $proc }
    return $null
}

function Get-TitleBlock {
    param([string]$NotificationType)
    $alpha = Get-NotificationAlphaChar
    switch ($NotificationType) {
        'VR_READY' {
            return @{
                Emoji    = Get-NotificationEmoji 'goggles'
                Headline = 'VR is ready'
            }
        }
        'NEEDS_ALPHA' {
            return @{
                Emoji    = Get-NotificationEmoji 'think'
                Headline = ($alpha + ' decision needed')
            }
        }
        'NEEDS_USER_ACTION' {
            return @{
                Emoji    = Get-NotificationEmoji 'yellow'
                Headline = 'Your action is needed'
            }
        }
        'JOB_RECEIVED' {
            return @{
                Emoji    = Get-NotificationEmoji 'inbox'
                Headline = 'Job received'
            }
        }
        default { throw "Unsupported notification type: $NotificationType" }
    }
}

function Build-NotificationText {
    param(
        [string]$NotificationType,
        [string]$AgentName,
        [string]$Job,
        [string]$What,
        [string]$Next,
        [string]$ProjectName,
        [string]$ResultText,
        [string]$ClockLine = ''
    )

    $title = Get-TitleBlock -NotificationType $NotificationType
    $dash = Get-NotificationEmDash
    $whatSafe = Protect-NotificationHashRuns $What
    $nextSafe = Protect-NotificationHashRuns $Next
    $resultSafe = Protect-NotificationHashRuns $ResultText
    $proj = $ProjectName
    if ([string]::IsNullOrWhiteSpace($proj)) { $proj = Get-ServedRepoProjectIdentity }

    $code = ''
    $resultBody = ''
    if (-not [string]::IsNullOrWhiteSpace($resultSafe)) {
        if (Test-NotificationInternalCode $resultSafe) {
            $code = $resultSafe.Trim()
        }
        else {
            $resultBody = $resultSafe
        }
    }

    $clock = $ClockLine
    if ([string]::IsNullOrWhiteSpace($clock)) {
        $clock = Get-NotificationJstClockLine -Code $code
    }
    elseif (-not [string]::IsNullOrWhiteSpace($code) -and $clock -notmatch 'code:') {
        $clock = $clock + ' ' + (Get-NotificationMiddleDot) + ' code: ' + $code
    }

    $lines = New-Object System.Collections.Generic.List[string]
    [void]$lines.Add(("$($title.Emoji) $($title.Headline) $dash $Job"))
    [void]$lines.Add("Project: $proj")
    if (-not [string]::IsNullOrWhiteSpace($AgentName)) {
        [void]$lines.Add($AgentName)
    }
    [void]$lines.Add($whatSafe)
    if (-not [string]::IsNullOrWhiteSpace($resultBody)) {
        [void]$lines.Add($resultBody)
    }
    [void]$lines.Add("Next: $nextSafe")
    [void]$lines.Add($clock)
    return ($lines -join "`n")
}

try {
    if ([string]::IsNullOrWhiteSpace($Agent)) { throw 'Agent is required.' }
    if ([string]::IsNullOrWhiteSpace($JobId)) { throw 'JobId is required.' }
    if ([string]::IsNullOrWhiteSpace($Summary)) { throw 'Summary is required.' }
    if ([string]::IsNullOrWhiteSpace($NextAction)) { throw 'NextAction is required.' }

    $projResolved = $Project
    if ([string]::IsNullOrWhiteSpace($projResolved)) {
        $rootHint = $RepoRoot
        if ([string]::IsNullOrWhiteSpace($rootHint)) {
            $rootHint = (Resolve-Path -LiteralPath (Join-Path $here '..')).Path
        }
        $projResolved = Get-ServedRepoProjectIdentity -RepoRoot $rootHint
    }

    $text = Build-NotificationText `
        -NotificationType $Type `
        -AgentName $Agent `
        -Job $JobId `
        -What $Summary `
        -Next $NextAction `
        -ProjectName $projResolved `
        -ResultText $Result

    if ($DryRun) {
        Write-Output 'NOTIFICATION_DELIVERY=DRY_RUN'
        Write-Output '-----MESSAGE-----'
        Write-Output $text
        Write-Output '-----END-----'
        exit 0
    }

    $token = Get-PipelineEnv -Name 'TELEGRAM_BOT_TOKEN'
    $chatId = Get-PipelineEnv -Name 'TELEGRAM_CHAT_ID'

    if ([string]::IsNullOrWhiteSpace($token)) {
        Write-Output 'NOTIFICATION_DELIVERY=FAILED'
        Write-Output 'REASON=TELEGRAM_BOT_TOKEN_MISSING'
        exit 2
    }
    if ([string]::IsNullOrWhiteSpace($chatId)) {
        Write-Output 'NOTIFICATION_DELIVERY=FAILED'
        Write-Output 'REASON=TELEGRAM_CHAT_ID_MISSING'
        exit 2
    }

    $uri = "https://api.telegram.org/bot$token/sendMessage"
    $payload = @{
        chat_id                  = $chatId
        text                     = $text
        disable_web_page_preview = $true
    }
    $json = $payload | ConvertTo-Json -Compress
    # Explicit UTF-8 (no BOM) body. ConvertTo-Json may emit \uXXXX escapes (ASCII-safe)
    # or literal Unicode depending on PS version; either is valid JSON for Telegram.
    $utf8 = New-Object System.Text.UTF8Encoding $false
    $bytes = $utf8.GetBytes($json)

    try {
        # Use WebRequest to avoid Invoke-RestMethod string re-encoding quirks on Windows PowerShell 5.1.
        $req = [System.Net.HttpWebRequest]::Create($uri)
        $req.Method = 'POST'
        $req.ContentType = 'application/json; charset=utf-8'
        $req.Timeout = 30000
        $req.ReadWriteTimeout = 30000
        $stream = $req.GetRequestStream()
        $stream.Write($bytes, 0, $bytes.Length)
        $stream.Close()
        $resp = $req.GetResponse()
        $reader = New-Object System.IO.StreamReader($resp.GetResponseStream(), [System.Text.Encoding]::UTF8)
        $respText = $reader.ReadToEnd()
        $reader.Close()
        $resp.Close()
        $response = $respText | ConvertFrom-Json
    }
    catch {
        Write-Output 'NOTIFICATION_DELIVERY=FAILED'
        Write-Output 'REASON=TELEGRAM_HTTP_ERROR'
        Write-Output 'DETAIL=HTTP_OR_NETWORK_FAILURE'
        exit 2
    }
    finally {
        $uri = $null
        $token = $null
        $chatId = $null
        $payload = $null
        $json = $null
        $bytes = $null
    }

    if ($response -and $response.ok -eq $true) {
        Write-Output 'NOTIFICATION_DELIVERY=OK'
        Write-Output ("NOTIFICATION_TYPE={0}" -f $Type)
        Write-Output ("JOB_ID={0}" -f $JobId)
        exit 0
    }

    Write-Output 'NOTIFICATION_DELIVERY=FAILED'
    Write-Output 'REASON=TELEGRAM_API_NOT_OK'
    exit 2
}
catch {
    Write-Output 'NOTIFICATION_DELIVERY=FAILED'
    Write-Output 'REASON=SCRIPT_ERROR'
    Write-Output ("DETAIL={0}" -f $_.Exception.Message)
    exit 1
}
