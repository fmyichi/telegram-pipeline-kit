<#
.SYNOPSIS
  Send a Telegram Job approval request with Job-specific Inline Keyboard.

.DESCRIPTION
  Does NOT execute Jobs. Creates/updates PENDING_APPROVAL local state bound to job_sha256.
  callback_data uses short opaque tokens (Telegram 64-byte limit).

.EXAMPLE
  powershell -NoProfile -ExecutionPolicy Bypass -File .\scripts\Send-TelegramJobApprovalRequest.ps1 `
    -JobId JOB-X -JobSha256 <hex> -TargetAgent gamma -Type gamma_execution_test -Summary "..."
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$JobId,
    [Parameter(Mandatory = $true)][string]$JobSha256,
    [Parameter(Mandatory = $true)][string]$TargetAgent,
    [Parameter(Mandatory = $true)][string]$Type,
    [string]$Summary = '',
    [string]$RepoRoot = '',
    [string]$JobPath = '',
    [int]$ExpiryHours = 24,
    [switch]$DryRun,
    [switch]$ForceResend,
    # DISPATCH-027 wording: execution (resident pre-launch gate), result (post-validation), legacy (operator senders).
    [ValidateSet('execution', 'result', 'legacy')][string]$Stage = 'legacy'
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$here = Split-Path -Parent $PSCommandPath
. (Join-Path $here 'ApprovalGateCommon.ps1')

function Get-RepoRoot([string]$Hint) {
    if (-not [string]::IsNullOrWhiteSpace($Hint)) {
        return (Resolve-Path -LiteralPath $Hint).Path
    }
    return (Resolve-Path -LiteralPath (Join-Path $here '..')).Path
}

try {
    if ($ExpiryHours -lt 1) { throw 'ExpiryHours must be >= 1' }
    if ($JobSha256 -notmatch '^[a-fA-F0-9]{64}$') { throw 'JobSha256 must be 64 hex chars' }

    $repo = Get-RepoRoot -Hint $RepoRoot
    $statePath = Get-ApprovalStatePath -Repo $repo
    $state = Read-ApprovalState -Path $statePath

    $resumeNotify = $false
    if ($state.jobs.ContainsKey($JobId)) {
        $st = [string](Get-JobProperty $state.jobs[$JobId] 'status')
        $notified = [bool](Get-JobProperty $state.jobs[$JobId] 'notified')
        if ((Test-IsApprovalTerminal -Status $st) -and -not $ForceResend) {
            Write-Host ("APPROVAL_NOTIFY=SKIPPED reason=TERMINAL status={0}" -f $st)
            exit 0
        }
        if ($st -eq 'PENDING_APPROVAL' -and $notified -and -not $ForceResend) {
            Write-Host 'APPROVAL_NOTIFY=SKIPPED reason=ALREADY_NOTIFIED'
            exit 0
        }
        # State saved, sendMessage failed: retry notify on formal path without ForceResend /
        # without minting a new token or rewriting expiry / job_sha256.
        if ($st -eq 'PENDING_APPROVAL' -and -not $notified -and -not $ForceResend) {
            $boundSha = [string](Get-JobProperty $state.jobs[$JobId] 'job_sha256')
            if ($boundSha.ToLowerInvariant() -ne $JobSha256.ToLowerInvariant()) {
                throw ("Cannot resume notify: job_sha256 mismatch bound={0} arg={1}" -f $boundSha, $JobSha256.ToLowerInvariant())
            }
            $resumeNotify = $true
            Write-Host 'APPROVAL_NOTIFY=RESUME_PENDING_UNNOTIFIED'
        }
    }

    $liveCheck = Get-LiveJobInboxSha256 -RepoRoot $repo -JobId $JobId
    if (-not $liveCheck.Ok) {
        throw ("Live inbox Job SHA unavailable: {0}" -f $liveCheck.Reason)
    }
    if ($liveCheck.Sha256.ToLowerInvariant() -ne $JobSha256.ToLowerInvariant()) {
        throw ("JobSha256 must match live inbox SHA: live={0} arg={1}" -f $liveCheck.Sha256, $JobSha256.ToLowerInvariant())
    }

    # Canonical inbox path for Receive live-SHA resolution (same file Send binds).
    $canonPath = Get-CanonicalJobInboxRelPath -JobId $JobId
    $bindPath = $canonPath
    if (-not [string]::IsNullOrWhiteSpace($JobPath)) {
        $normJob = (($JobPath -replace '\\', '/').Trim().TrimStart('/')).ToLowerInvariant()
        $normCanon = (($canonPath -replace '\\', '/').Trim().TrimStart('/')).ToLowerInvariant()
        if ($normJob -ne $normCanon) {
            throw ("JobPath must be canonical inbox path: expected={0} observed={1}" -f $canonPath, $JobPath)
        }
        $bindPath = $canonPath
    }

    $token = ''
    $expires = ''
    $msgList = New-Object System.Collections.Generic.List[object]
    $prevJob = $null
    if ($state.jobs.ContainsKey($JobId)) { $prevJob = $state.jobs[$JobId] }

    if ($resumeNotify) {
        $token = [string](Get-JobProperty $prevJob 'approval_token')
        $expires = [string](Get-JobProperty $prevJob 'expires_at')
        if ([string]::IsNullOrWhiteSpace($token) -or $token.Length -lt 8) {
            throw 'Cannot resume notify: approval_token missing'
        }
        if ([string]::IsNullOrWhiteSpace($expires)) {
            throw 'Cannot resume notify: expires_at missing'
        }
        foreach ($m in @(Get-JobTelegramMessageList $prevJob)) { [void]$msgList.Add($m) }
        $boundPath = [string](Get-JobProperty $prevJob 'path')
        if (-not [string]::IsNullOrWhiteSpace($boundPath)) { $bindPath = $boundPath }
        # Keep PENDING + notified=false; do not rotate token/expiry/sha.
        Set-ApprovalJob -State $state -JobId $JobId -Fields @{
            status     = 'PENDING_APPROVAL'
            job_sha256 = $JobSha256.ToLowerInvariant()
            notified   = $false
            path       = $bindPath
        }
        $state.tokens[$token] = $JobId
        Save-ApprovalState -Path $statePath -State $state
    }
    else {
        $token = New-ApprovalToken
        $expires = (Get-Date).AddHours($ExpiryHours).ToString('o')
        # Preserve tracked Telegram message metadata; supersede prior actionable message on resend.
        foreach ($m in @(Get-JobTelegramMessageList $prevJob)) { [void]$msgList.Add($m) }
        $prevMsgId = ''
        $prevTok = ''
        if ($null -ne $prevJob) {
            $prevMsgId = [string](Get-JobProperty $prevJob 'message_id')
            $prevTok = [string](Get-JobProperty $prevJob 'approval_token')
            if (-not [string]::IsNullOrWhiteSpace($prevMsgId) -and $prevMsgId -match '^\d+$') {
                $already = $false
                foreach ($m in $msgList) {
                    if ([string]$m.message_id -eq $prevMsgId) { $already = $true; break }
                }
                if (-not $already) {
                    [void]$msgList.Add(@{
                            message_id = $prevMsgId
                            token      = $prevTok
                            cleared    = $false
                            note       = 'prior_active'
                        })
                }
            }
        }

        if (-not $DryRun -and ($ForceResend -or ($null -ne $prevJob))) {
            $botForUx = Get-PipelineEnvValue -Name 'TELEGRAM_BOT_TOKEN'
            $chatForUx = Get-PipelineEnvValue -Name 'TELEGRAM_CHAT_ID'
            for ($i = 0; $i -lt $msgList.Count; $i++) {
                $m = $msgList[$i]
                if ([bool]$m.cleared) { continue }
                if ([string]$m.token -eq $token) { continue }
                $ux = Disable-TelegramApprovalMessageKeyboard -BotToken $botForUx -ChatId $chatForUx `
                    -MessageId ([string]$m.message_id) -JobId $JobId -StatusKind 'superseded'
                if ($ux.Ok) {
                    $m.cleared = $true
                    $m.note = 'superseded'
                    Write-Host ("UX_SUPERSEDE=OK message_id={0}" -f $m.message_id)
                }
                else {
                    Write-Host ("UX_SUPERSEDE=FAILED message_id={0} reason={1}" -f $m.message_id, $ux.Reason)
                    Write-Host 'UX_SUPERSEDE_NOTE=trusted_state_not_reverted'
                }
                $msgList[$i] = $m
            }
            $botForUx = $null
            $chatForUx = $null
        }

        Set-ApprovalJob -State $state -JobId $JobId -Fields @{
            status             = 'PENDING_APPROVAL'
            job_sha256         = $JobSha256.ToLowerInvariant()
            target_agent       = $TargetAgent
            type               = $Type
            path               = $bindPath
            approval_token     = $token
            approval_source    = 'telegram'
            created_at         = (Get-Date).ToString('o')
            expires_at         = $expires
            notified           = $false
            used               = $false
            used_at            = ''
            decision           = ''
            reason             = ''
            message_id         = ''
            telegram_messages  = @($msgList.ToArray())
        }
        $state.tokens[$token] = $JobId
        Save-ApprovalState -Path $statePath -State $state
    }

    $project = Get-ServedRepoProjectIdentity -RepoRoot $repo
    $clock = Get-NotificationJstClockLine
    $text = Build-ApprovalRequestText -JobId $JobId -Summary $Summary -TargetAgent $TargetAgent -Type $Type `
        -Project $project -ClockLine $clock -Stage $Stage
    $approveLabel = 'Execute this Job'
    $rejectLabel = 'Reject'
    # PS 5.1 unwraps nested @(@(...)) — force a one-row keyboard array for Telegram.
    $row = @(
        @{ text = $approveLabel; callback_data = ('a:' + $token) },
        @{ text = $rejectLabel; callback_data = ('r:' + $token) }
    )
    $keyboard = @{
        inline_keyboard = @(, $row)
    }

    # Isolation / fault injection: after durable PENDING save, fail before notify success marker.
    if ([string]$env:TELEGRAM_APPROVAL_INJECT_SEND_FAIL -eq '1') {
        Write-Host 'APPROVAL_NOTIFY=FAILED'
        Write-Host 'REASON=INJECTED_SEND_FAIL'
        Write-Host ("JOB_ID={0}" -f $JobId)
        Write-Host ("TOKEN_LEN={0}" -f $token.Length)
        exit 2
    }

    if ($DryRun) {
        Write-Host 'APPROVAL_NOTIFY=DRY_RUN'
        Write-Host ("JOB_ID={0}" -f $JobId)
        Write-Host ("TOKEN_LEN={0}" -f $token.Length)
        Write-Host ("EXPIRES_AT={0}" -f $expires)
        if ($resumeNotify) { Write-Host 'APPROVAL_NOTIFY_RESUME=OK' }
        Write-Host '-----MESSAGE-----'
        Write-Host $text
        Write-Host '-----END-----'
        Set-ApprovalJob -State $state -JobId $JobId -Fields @{ notified = $true; notify_mode = 'dry_run' }
        Save-ApprovalState -Path $statePath -State $state
        exit 0
    }

    $tokenEnv = Get-PipelineEnvValue -Name 'TELEGRAM_BOT_TOKEN'
    $chatId = Get-PipelineEnvValue -Name 'TELEGRAM_CHAT_ID'
    if ([string]::IsNullOrWhiteSpace($tokenEnv) -or [string]::IsNullOrWhiteSpace($chatId)) {
        Write-Host 'APPROVAL_NOTIFY=FAILED'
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
        $resp = Invoke-TelegramApiJson -Token $tokenEnv -Method 'sendMessage' -Payload $payload
    }
    finally {
        $tokenEnv = $null
        $chatId = $null
        $payload = $null
    }

    if ($resp -and $resp.ok -eq $true) {
        $newMsgId = ''
        if ($resp.result.message_id) { $newMsgId = [string]$resp.result.message_id }
        $msgs = New-Object System.Collections.Generic.List[object]
        foreach ($m in @(Get-JobTelegramMessageList $state.jobs[$JobId])) { [void]$msgs.Add($m) }
        if (-not [string]::IsNullOrWhiteSpace($newMsgId) -and $newMsgId -match '^\d+$') {
            [void]$msgs.Add(@{
                    message_id = $newMsgId
                    token      = $token
                    cleared    = $false
                    note       = 'active'
                })
        }
        Set-ApprovalJob -State $state -JobId $JobId -Fields @{
            notified          = $true
            notify_mode       = 'telegram'
            message_id        = $newMsgId
            telegram_messages = @($msgs.ToArray())
        }
        Save-ApprovalState -Path $statePath -State $state
        Write-Host 'APPROVAL_NOTIFY=OK'
        Write-Host ("JOB_ID={0}" -f $JobId)
        exit 0
    }

    Write-Host 'APPROVAL_NOTIFY=FAILED'
    Write-Host 'REASON=TELEGRAM_API_NOT_OK'
    exit 2
}
catch {
    Write-Host 'APPROVAL_NOTIFY=FAILED'
    Write-Host 'REASON=SCRIPT_ERROR'
    Write-Host ("DETAIL={0}" -f $_.Exception.Message)
    exit 1
}
