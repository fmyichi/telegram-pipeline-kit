<#
.SYNOPSIS
  Receive Telegram elevated-op Approve/Reject callbacks (ea:/er:).

.DESCRIPTION
  Separate from Job Approval Gate. Outbound getUpdates only.
  During live PoC, run this receiver alone (do not concurrently poll Job Gate).
#>
[CmdletBinding()]
param(
    [ValidateSet('OneShot', 'Watch')]
    [string]$Mode = 'OneShot',
    [string]$RepoRoot = '',
    [int]$LongPollSeconds = 25,
    [int]$IntervalSeconds = 2,
    [string]$WaitRequestId = '',
    [int]$MaxWaitSeconds = 300,
    [string]$InjectCallbackJson = '',
    [switch]$SkipAnswerCallback,
    [switch]$LocalValidation
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$here = Split-Path -Parent $PSCommandPath
. (Join-Path $here 'ApprovalGateCommon.ps1')
. (Join-Path $here 'ElevatedOpCommon.ps1')

function Write-EopLine([string]$Message) { Write-Host $Message }

function Get-RepoRoot([string]$Hint) {
    if (-not [string]::IsNullOrWhiteSpace($Hint)) {
        return (Resolve-Path -LiteralPath $Hint).Path
    }
    return (Resolve-Path -LiteralPath (Join-Path $here '..')).Path
}

function Process-ElevatedCallbackUpdate {
    param(
        [hashtable]$State,
        $Update,
        [string]$ExpectedChatId,
        [string]$AllowedUserId,
        [string]$BotToken,
        [bool]$DoAnswer
    )
    if ($null -eq $Update.callback_query) { return $false }
    $cq = $Update.callback_query
    $data = [string]$cq.data
    $parsed = Parse-ElevatedCallbackData -Data $data
    if (-not $parsed.Ok) {
        # Not an elevated-op callback (e.g. Job Gate a:/r:). Leave unhandled but caller may advance offset.
        Write-EopLine ("CALLBACK_SKIP reason={0}" -f $parsed.Reason)
        return $false
    }

    $chatId = ''
    if ($cq.message -and $cq.message.chat) { $chatId = [string]$cq.message.chat.id }
    $msgId = ''
    if ($cq.message -and $cq.message.message_id) { $msgId = [string]$cq.message.message_id }
    $userId = ''
    if ($cq.from) { $userId = [string]$cq.from.id }

    $result = Process-ElevatedOpDecision -State $State -Action $parsed.Action -Token $parsed.Token `
        -ChatId $chatId -UserId $userId -ExpectedChatId $ExpectedChatId -AllowedUserId $AllowedUserId
    Write-EopLine ("CALLBACK request_id={0} status={1} reason={2}" -f $result.RequestId, $result.Status, $result.Reason)

    # Persist chat/message ids when available for later CONSUMED UX update.
    if (-not [string]::IsNullOrWhiteSpace($result.RequestId) -and $State.requests.ContainsKey($result.RequestId)) {
        $fields = @{}
        if (-not [string]::IsNullOrWhiteSpace($chatId)) { $fields['telegram_chat_id'] = $chatId }
        if (-not [string]::IsNullOrWhiteSpace($msgId)) { $fields['message_id'] = $msgId }
        if ($fields.Count -gt 0) {
            Set-ElevatedOpRequest -State $State -RequestId $result.RequestId -Fields $fields
        }
    }

    $uxStatus = Resolve-ElevatedUxStatusFromDecision -Status ([string]$result.Status) -Reason ([string]$result.Reason)
    if (-not [string]::IsNullOrWhiteSpace($uxStatus) -and -not [string]::IsNullOrWhiteSpace($result.RequestId)) {
        $req = $null
        if ($State.requests.ContainsKey($result.RequestId)) {
            $req = ConvertTo-StringHashtable $State.requests[$result.RequestId]
        }
        $schema = 'ECHO_FIXTURE'
        $jobId = ''
        if ($null -ne $req) {
            if (-not [string]::IsNullOrWhiteSpace([string](Get-EopProperty $req 'op_schema'))) {
                $schema = [string](Get-EopProperty $req 'op_schema')
            }
            $jobId = [string](Get-EopProperty $req 'job_id')
            if ([string]::IsNullOrWhiteSpace($msgId)) { $msgId = [string](Get-EopProperty $req 'message_id') }
            if ([string]::IsNullOrWhiteSpace($chatId)) { $chatId = [string](Get-EopProperty $req 'telegram_chat_id') }
        }
        $finalText = Build-ElevatedOpFinalText -UxStatus $uxStatus -RequestId $result.RequestId `
            -OpSchema $schema -JobId $jobId
        $ux = Update-ElevatedOpTelegramUx -BotToken $BotToken -ChatId $chatId -MessageId $msgId -Text $finalText
        Write-EopLine ("UX_EDIT ok={0} reason={1} ux_status={2}" -f $ux.Ok, $ux.Reason, $uxStatus)
    }

    if ($DoAnswer -and $cq.id -and -not [string]::IsNullOrWhiteSpace($BotToken)) {
        $ansText = if ($result.Ok) {
            if ($result.Status -eq 'APPROVED') { 'Approved. Buttons cleared.' }
            elseif ($result.Status -eq 'REJECTED') { 'Rejected. Buttons cleared.' }
            else { 'Recorded.' }
        }
        elseif ($uxStatus -eq 'ALREADY_FINALIZED' -or $uxStatus -eq 'CONSUMED' -or $uxStatus -eq 'EXPIRED') {
            'Already finalized / used. No change.'
        }
        else { ('Denied: ' + $result.Reason) }
        if ($ansText.Length -gt 180) { $ansText = $ansText.Substring(0, 180) }
        try {
            $null = Invoke-TelegramApiJson -Token $BotToken -Method 'answerCallbackQuery' -Payload @{
                callback_query_id = [string]$cq.id
                text              = $ansText
                show_alert        = $(-not $result.Ok)
            }
        }
        catch { Write-EopLine 'ANSWER_CALLBACK=FAILED' }
    }
    return $true
}

function Invoke-ElevatedRecvLocalValidation([string]$Repo) {
    Write-EopLine 'EOP_RECV_LOCAL_VALIDATION=START'
    $fail = 0
    $path = Join-Path $Repo '.pipeline-local\elevated-op-approvals.validation-recv.json'
    if (Test-Path $path) { Remove-Item -Force $path }

    $state = New-EmptyElevatedOpState
    $token = '0123456789abcdef'
    $rid = 'eop_validationapprove'
    Set-ElevatedOpRequest -State $state -RequestId $rid -Fields @{
        request_id = $rid; status = 'PENDING'; op_schema = 'ECHO_FIXTURE'
        telegram_callback_token = $token
        expires_at = (Get-Date).AddMinutes(5).ToString('o')
        job_id = 'JOB-CURSOR-TELEGRAM-ELEVATED-OP-POC-001'
    }
    $state.tokens[$token] = $rid

    $r = Process-ElevatedOpDecision -State $state -Action 'approve' -Token $token `
        -ChatId '111' -UserId '111' -ExpectedChatId '111' -AllowedUserId ''
    if (-not $r.Ok -or $r.Status -ne 'APPROVED') { Write-EopLine 'VAL_EOP_APPROVE=FAIL'; $fail++ } else { Write-EopLine 'VAL_EOP_APPROVE=PASS' }

    $r2 = Process-ElevatedOpDecision -State $state -Action 'approve' -Token $token `
        -ChatId '111' -UserId '111' -ExpectedChatId '111' -AllowedUserId ''
    if ($r2.Ok -or $r2.Reason -notmatch 'BAD_STATUS') { Write-EopLine 'VAL_EOP_REPLAY=FAIL'; $fail++ } else { Write-EopLine 'VAL_EOP_REPLAY=PASS' }

    $m = Parse-ElevatedCallbackData 'a:0123456789abcdef'
    if ($m.Ok) { Write-EopLine 'VAL_EOP_NOT_JOB_PREFIX=FAIL'; $fail++ } else { Write-EopLine 'VAL_EOP_NOT_JOB_PREFIX=PASS' }

    $m2 = Parse-ElevatedCallbackData 'ea:0123456789abcdef'
    if (-not $m2.Ok -or $m2.Action -ne 'approve') { Write-EopLine 'VAL_EOP_PARSE=FAIL'; $fail++ } else { Write-EopLine 'VAL_EOP_PARSE=PASS' }

    $state3 = New-EmptyElevatedOpState
    $t3 = 'aaaaaaaaaaaaaaaa'
    Set-ElevatedOpRequest -State $state3 -RequestId 'eop_exp' -Fields @{
        request_id = 'eop_exp'; status = 'PENDING'; op_schema = 'ECHO_FIXTURE'
        telegram_callback_token = $t3
        expires_at = (Get-Date).AddMinutes(-1).ToString('o')
    }
    $state3.tokens[$t3] = 'eop_exp'
    $r4 = Process-ElevatedOpDecision -State $state3 -Action 'approve' -Token $t3 `
        -ChatId '111' -UserId '111' -ExpectedChatId '111' -AllowedUserId ''
    if ($r4.Ok -or $r4.Status -ne 'EXPIRED') { Write-EopLine 'VAL_EOP_EXPIRED=FAIL'; $fail++ } else { Write-EopLine 'VAL_EOP_EXPIRED=PASS' }

    $state4 = New-EmptyElevatedOpState
    $t4 = 'bbbbbbbbbbbbbbbb'
    Set-ElevatedOpRequest -State $state4 -RequestId 'eop_chat' -Fields @{
        request_id = 'eop_chat'; status = 'PENDING'; op_schema = 'ECHO_FIXTURE'
        telegram_callback_token = $t4
        expires_at = (Get-Date).AddMinutes(5).ToString('o')
    }
    $state4.tokens[$t4] = 'eop_chat'
    $r5 = Process-ElevatedOpDecision -State $state4 -Action 'approve' -Token $t4 `
        -ChatId '999' -UserId '999' -ExpectedChatId '111' -AllowedUserId ''
    if ($r5.Ok -or $r5.Reason -ne 'CHAT_ID_MISMATCH') { Write-EopLine 'VAL_EOP_CHAT=FAIL'; $fail++ } else { Write-EopLine 'VAL_EOP_CHAT=PASS' }

    # UX final-text / status mapping (no Telegram network)
    $uxApproved = Build-ElevatedOpFinalText -UxStatus 'APPROVED' -RequestId 'eop_ux1' -OpSchema 'ECHO_FIXTURE'
    if ($uxApproved -notmatch 'ECHO_FIXTURE' -or $uxApproved -notmatch 'eop_ux1') {
        Write-EopLine 'VAL_EOP_UX_APPROVED_TEXT=FAIL'; $fail++
    }
    else { Write-EopLine 'VAL_EOP_UX_APPROVED_TEXT=PASS' }

    $uxConsumed = Build-ElevatedOpFinalText -UxStatus 'CONSUMED' -RequestId 'eop_ux2' -OpSchema 'ECHO_FIXTURE'
    if ($uxConsumed -notmatch 'CONSUMED') { Write-EopLine 'VAL_EOP_UX_CONSUMED_TEXT=FAIL'; $fail++ }
    else { Write-EopLine 'VAL_EOP_UX_CONSUMED_TEXT=PASS' }

    $map1 = Resolve-ElevatedUxStatusFromDecision -Status 'APPROVED' -Reason ''
    $map2 = Resolve-ElevatedUxStatusFromDecision -Status 'APPROVAL_INVALID' -Reason 'BAD_STATUS_CONSUMED'
    $map3 = Resolve-ElevatedUxStatusFromDecision -Status 'EXPIRED' -Reason 'EXPIRED'
    if ($map1 -ne 'APPROVED' -or $map2 -ne 'ALREADY_FINALIZED' -or $map3 -ne 'EXPIRED') {
        Write-EopLine 'VAL_EOP_UX_STATUS_MAP=FAIL'; $fail++
    }
    else { Write-EopLine 'VAL_EOP_UX_STATUS_MAP=PASS' }

    $uxDry = Update-ElevatedOpTelegramUx -BotToken '' -ChatId '1' -MessageId '2' -Text 't' -DryRun
    if (-not $uxDry.Ok -or $uxDry.Reason -ne 'DRY_RUN') { Write-EopLine 'VAL_EOP_UX_DRYRUN=FAIL'; $fail++ }
    else { Write-EopLine 'VAL_EOP_UX_DRYRUN=PASS' }

    $uxMiss = Update-ElevatedOpTelegramUx -BotToken 'x' -ChatId '' -MessageId '2' -Text 't'
    if ($uxMiss.Ok -or $uxMiss.Reason -ne 'MISSING_CHAT_OR_MESSAGE_ID') {
        Write-EopLine 'VAL_EOP_UX_MISSING_IDS=FAIL'; $fail++
    }
    else { Write-EopLine 'VAL_EOP_UX_MISSING_IDS=PASS' }

    if (Test-Path $path) { Remove-Item -Force $path }
    if ($fail -eq 0) { Write-EopLine 'EOP_RECV_LOCAL_VALIDATION=PASS'; return 0 }
    Write-EopLine ("EOP_RECV_LOCAL_VALIDATION=FAIL count={0}" -f $fail)
    return 1
}

try {
    $repo = Get-RepoRoot -Hint $RepoRoot
    Write-EopLine ("EOP_RECV_REPO={0}" -f $repo)
    if ($LocalValidation) { exit (Invoke-ElevatedRecvLocalValidation -Repo $repo) }

    $statePath = Get-ElevatedOpStatePath -Repo $repo

    if (-not [string]::IsNullOrWhiteSpace($InjectCallbackJson)) {
        $state = Read-ElevatedOpState -Path $statePath
        $raw = Get-Content -LiteralPath $InjectCallbackJson -Raw -Encoding UTF8
        $update = $raw | ConvertFrom-Json
        $handled = Process-ElevatedCallbackUpdate -State $state -Update $update `
            -ExpectedChatId '111' -AllowedUserId '' -BotToken '' -DoAnswer:$false
        Save-ElevatedOpState -Path $statePath -State $state
        Write-EopLine ("INJECT_HANDLED={0}" -f $handled)
        exit 0
    }

    $botToken = Get-PipelineEnvValue -Name 'TELEGRAM_BOT_TOKEN'
    $expectedChat = Get-PipelineEnvValue -Name 'TELEGRAM_CHAT_ID'
    $allowedUser = Get-PipelineEnvValue -Name 'TELEGRAM_ALLOWED_USER_ID'
    if ([string]::IsNullOrWhiteSpace($botToken) -or [string]::IsNullOrWhiteSpace($expectedChat)) {
        Write-EopLine 'EOP_RECV_RESULT=FAILED'
        Write-EopLine 'REASON=TELEGRAM_ENV_MISSING'
        exit 2
    }

    $deadline = $null
    if (-not [string]::IsNullOrWhiteSpace($WaitRequestId)) {
        $deadline = (Get-Date).AddSeconds($MaxWaitSeconds)
        $Mode = 'Watch'
    }

    $loop = ($Mode -eq 'Watch')
    do {
        $state = Read-ElevatedOpState -Path $statePath
        if ($null -ne $deadline -and -not [string]::IsNullOrWhiteSpace($WaitRequestId)) {
            if ($state.requests.ContainsKey($WaitRequestId)) {
                $st = [string](Get-EopProperty $state.requests[$WaitRequestId] 'status')
                if ($st -ne 'PENDING') {
                    Write-EopLine ("WAIT_DONE request_id={0} status={1}" -f $WaitRequestId, $st)
                    Write-EopLine 'EOP_RECV_RESULT=OK'
                    exit 0
                }
            }
            if ((Get-Date) -gt $deadline) {
                Write-EopLine 'EOP_RECV_RESULT=TIMEOUT'
                Write-EopLine ("WAIT_REQUEST_ID={0}" -f $WaitRequestId)
                exit 3
            }
        }

        $offset = [int64]$state.telegram_offset
        $query = @{
            timeout         = [string]$LongPollSeconds
            limit           = '50'
            allowed_updates = '["callback_query"]'
        }
        if ($offset -gt 0) { $query['offset'] = [string]$offset }

        $resp = $null
        try {
            $timeoutMs = 10000 + ([Math]::Max(0, $LongPollSeconds) * 1000)
            $resp = Invoke-TelegramApiGet -Token $botToken -Method 'getUpdates' -Query $query -TimeoutMs $timeoutMs
        }
        catch {
            Write-EopLine 'EOP_RECV_RESULT=FAILED'
            Write-EopLine 'REASON=TELEGRAM_HTTP_ERROR'
            if (-not $loop) { exit 2 }
            Start-Sleep -Seconds $IntervalSeconds
            continue
        }

        if (-not $resp -or $resp.ok -ne $true) {
            Write-EopLine 'EOP_RECV_RESULT=FAILED'
            Write-EopLine 'REASON=TELEGRAM_API_NOT_OK'
            if (-not $loop) { exit 2 }
            Start-Sleep -Seconds $IntervalSeconds
            continue
        }

        $count = 0
        $elevatedHits = 0
        foreach ($u in @($resp.result)) {
            $count++
            $uid = [int64]$u.update_id
            if ($uid + 1 -gt $state.telegram_offset) { $state.telegram_offset = $uid + 1 }
            $hit = Process-ElevatedCallbackUpdate -State $state -Update $u `
                -ExpectedChatId $expectedChat -AllowedUserId $allowedUser -BotToken $botToken `
                -DoAnswer:(-not $SkipAnswerCallback)
            if ($hit) { $elevatedHits++ }
        }
        Save-ElevatedOpState -Path $statePath -State $state
        Write-EopLine ("UPDATES_PROCESSED={0} elevated_hits={1}" -f $count, $elevatedHits)
        Write-EopLine 'EOP_RECV_RESULT=OK'

        if ($loop) { Start-Sleep -Seconds $IntervalSeconds }
    } while ($loop)

    exit 0
}
catch {
    Write-EopLine 'EOP_RECV_RESULT=FAILED'
    Write-EopLine 'REASON=SCRIPT_ERROR'
    Write-EopLine ("DETAIL={0}" -f $_.Exception.Message)
    exit 1
}
finally {
    $botToken = $null
}
