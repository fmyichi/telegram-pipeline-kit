<#
.SYNOPSIS
  Create PENDING elevated-op request and send Telegram Approve/Reject keyboard.

.DESCRIPTION
  PoC schema: ECHO_FIXTURE only. Does not execute the operation.
  Distinct from Job Approval Gate (separate state + ea:/er: callbacks).
#>
[CmdletBinding()]
param(
    [string]$JobId = 'JOB-CURSOR-TELEGRAM-ELEVATED-OP-POC-001',
    [string]$Label = '',
    [string]$RepoRoot = '',
    [int]$ExpiryMinutes = 5,
    [switch]$DryRun,
    [switch]$ForceNew
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$here = Split-Path -Parent $PSCommandPath
. (Join-Path $here 'RepoBindingCommon.ps1')
. (Join-Path $here 'ApprovalGateCommon.ps1')
. (Join-Path $here 'ElevatedOpCommon.ps1')

function Get-RepoRoot([string]$Hint) {
    if (-not [string]::IsNullOrWhiteSpace($Hint)) {
        return (Resolve-Path -LiteralPath $Hint).Path
    }
    return (Resolve-Path -LiteralPath (Join-Path $here '..')).Path
}

try {
    if ($ExpiryMinutes -lt 1 -or $ExpiryMinutes -gt 60) { throw 'ExpiryMinutes must be 1..60 for PoC' }
    if ($Label.Length -gt 80) { throw 'Label too long (max 80; data only)' }
    if ($Label -match '[\r\n`]') { throw 'Label must not contain newlines or backticks' }

    $repo = Get-RepoRoot -Hint $RepoRoot
    $bind = Get-PipelineRepoBinding -RepoRoot $repo
    if (-not $bind.Ok -or [string]::IsNullOrWhiteSpace([string]$bind.Repo)) {
        Write-Host 'EOP_NOTIFY=FAILED'
        Write-Host ("REASON=BINDING_{0}" -f $(if ($bind.Reason) { $bind.Reason } else { 'UNRESOLVED' }))
        exit 1
    }
    $repoIdentity = [string]$bind.Repo
    $workspace = Get-NormalizedPath $repo
    $cwd = $workspace
    $statePath = Get-ElevatedOpStatePath -Repo $repo
    $state = Read-ElevatedOpState -Path $statePath

    if (-not $ForceNew) {
        foreach ($rid in @($state.requests.Keys)) {
            $r = $state.requests[$rid]
            $st = [string](Get-EopProperty $r 'status')
            $schema = [string](Get-EopProperty $r 'op_schema')
            $jid = [string](Get-EopProperty $r 'job_id')
            if ($schema -eq 'ECHO_FIXTURE' -and $jid -eq $JobId -and $st -eq 'PENDING') {
                Write-Host 'EOP_NOTIFY=SKIPPED'
                Write-Host 'REASON=PENDING_EXISTS'
                Write-Host ("REQUEST_ID={0}" -f $rid)
                exit 0
            }
        }
    }

    $requestId = New-ElevatedOpRequestId
    $token = New-ElevatedOpToken
    $nonce = New-ElevatedOpToken
    $machine = Get-SafeMachineLabel
    $created = (Get-Date).ToString('o')
    $expires = (Get-Date).AddMinutes($ExpiryMinutes).ToString('o')
    $fp = Get-EchoFixtureFingerprint -JobId $JobId -RepoIdentity $repoIdentity `
        -WorkspaceRoot $workspace -Cwd $cwd -Label $Label

    Set-ElevatedOpRequest -State $state -RequestId $requestId -Fields @{
        request_id              = $requestId
        job_id                  = $JobId
        machine                 = $machine
        agent_role              = 'gamma'
        repo                    = $repoIdentity
        workspace_root          = $workspace
        cwd                     = $cwd
        op_schema               = 'ECHO_FIXTURE'
        label                   = $Label
        command_fingerprint     = $fp
        nonce                   = $nonce
        created_at              = $created
        expires_at              = $expires
        status                  = 'PENDING'
        telegram_callback_token = $token
        approved_at             = ''
        rejected_at             = ''
        consumed_at             = ''
        consumer                = ''
        decision                = ''
        reason                  = ''
    }
    $state.tokens[$token] = $requestId
    Save-ElevatedOpState -Path $statePath -State $state

    # Finding 4: assemble display text here (do not modify ElevatedOpCommon.ps1).
    $dash = Get-NotificationEmDash
    $emoji = Get-NotificationEmoji 'yellow'
    $clock = Get-NotificationJstClockLine
    $body = ('Elevated operation ECHO_FIXTURE on {0} requires approval.' -f $machine)
    if (-not [string]::IsNullOrWhiteSpace($Label)) {
        $body = ('Elevated operation ECHO_FIXTURE ({0}) on {1} requires approval.' -f `
                (Protect-NotificationHashRuns $Label), $machine)
    }
    $text = @(
        ('{0} Approval needed (elevated op) {1} {2}' -f $emoji, $dash, $JobId)
        ('Project: {0}' -f $repoIdentity)
        $body
        'Execute: runs the operation. Reject: cancels it.'
        'Next: Tap Execute or Reject below.'
        $clock
    ) -join "`n"
    # PS 5.1 flattens @(@(...)); leading comma preserves row array for Telegram.
    $keyboard = @{
        inline_keyboard = @(
            ,(
                @{ text = (Get-ElevatedApproveLabel); callback_data = ('ea:' + $token) },
                @{ text = (Get-ElevatedRejectLabel); callback_data = ('er:' + $token) }
            )
        )
    }

    if ($DryRun) {
        Write-Host 'EOP_NOTIFY=DRY_RUN'
        Write-Host ("REQUEST_ID={0}" -f $requestId)
        Write-Host ("TOKEN_LEN={0}" -f $token.Length)
        Write-Host ("FINGERPRINT={0}" -f $fp)
        Write-Host ("EXPIRES_AT={0}" -f $expires)
        Write-Host '-----MESSAGE-----'
        Write-Host $text
        Write-Host '-----END-----'
        exit 0
    }

    $bot = Get-PipelineEnvValue -Name 'TELEGRAM_BOT_TOKEN'
    $chatId = Get-PipelineEnvValue -Name 'TELEGRAM_CHAT_ID'
    if ([string]::IsNullOrWhiteSpace($bot) -or [string]::IsNullOrWhiteSpace($chatId)) {
        Write-Host 'EOP_NOTIFY=FAILED'
        Write-Host 'REASON=TELEGRAM_ENV_MISSING'
        exit 2
    }

    $payload = @{
        chat_id                  = $chatId
        text                     = $text
        disable_web_page_preview = $true
        reply_markup             = $keyboard
    }
    $resp = $null
    try {
        $resp = Invoke-TelegramApiJson -Token $bot -Method 'sendMessage' -Payload $payload
    }
    catch {
        # Do not leak token/chat. Surface only HTTP class of failure.
        $msg = [string]$_.Exception.Message
        if ($msg -match '\(400\)') {
            Write-Host 'EOP_NOTIFY=FAILED'
            Write-Host 'REASON=TELEGRAM_HTTP_400'
            Write-Host ("REQUEST_ID={0}" -f $requestId)
            exit 2
        }
        if ($msg -match '\(40\d\)') {
            Write-Host 'EOP_NOTIFY=FAILED'
            Write-Host 'REASON=TELEGRAM_HTTP_CLIENT_ERROR'
            Write-Host ("REQUEST_ID={0}" -f $requestId)
            exit 2
        }
        throw
    }
    finally {
        $bot = $null
        $chatId = $null
        $payload = $null
    }

    if ($resp -and $resp.ok -eq $true) {
        $savedChat = Get-PipelineEnvValue -Name 'TELEGRAM_CHAT_ID'
        Set-ElevatedOpRequest -State $state -RequestId $requestId -Fields @{
            notified          = $true
            message_id        = $(if ($resp.result.message_id) { [string]$resp.result.message_id } else { '' })
            telegram_chat_id  = $(if ($null -ne $savedChat) { [string]$savedChat } else { '' })
        }
        Save-ElevatedOpState -Path $statePath -State $state
        Write-Host 'EOP_NOTIFY=OK'
        Write-Host ("REQUEST_ID={0}" -f $requestId)
        exit 0
    }

    Write-Host 'EOP_NOTIFY=FAILED'
    Write-Host 'REASON=TELEGRAM_API_NOT_OK'
    Write-Host ("REQUEST_ID={0}" -f $requestId)
    exit 2
}
catch {
    Write-Host 'EOP_NOTIFY=FAILED'
    Write-Host 'REASON=SCRIPT_ERROR'
    Write-Host ("DETAIL={0}" -f $_.Exception.Message)
    exit 1
}
