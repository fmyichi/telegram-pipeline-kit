<#
.SYNOPSIS
  Receive Telegram Approval callbacks via getUpdates (outbound-only; no webhook).

.DESCRIPTION
  Processes callback_query updates for Job-specific approve/reject buttons.
  Optional -EnableDevEntry also accepts message /dev|/status and d:s:/d:c: callbacks
  in the SAME getUpdates poll (no second poller). Selected-Job mode stays callback-only.
  Verifies TELEGRAM_CHAT_ID (and optional TELEGRAM_ALLOWED_USER_ID).
  Binds decision to stored job_sha256. One-time use. Expiry enforced.
  Never executes Jobs. Never Invoke-Expression.

.EXAMPLE
  powershell -NoProfile -ExecutionPolicy Bypass -File .\scripts\Receive-TelegramApprovals.ps1 -Mode OneShot
.EXAMPLE
  powershell -NoProfile -ExecutionPolicy Bypass -File .\scripts\Receive-TelegramApprovals.ps1 -LocalValidation
#>
[CmdletBinding()]
param(
    [ValidateSet('OneShot', 'Watch')]
    [string]$Mode = 'OneShot',
    [string]$RepoRoot = '',
    [int]$LongPollSeconds = 0,
    [int]$IntervalSeconds = 5,
    [string]$CurrentJobSha256 = '',
    [string]$InjectCallbackJson = '',
    [string]$SingleJobId = '',
    [string]$ExpectedLiveContentHash = '',
    [switch]$SkipAnswerCallback,
    [switch]$EnableDevEntry,
    [switch]$LocalValidation,
    [switch]$FunctionsOnly
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$here = Split-Path -Parent $PSCommandPath
. (Join-Path $here 'ApprovalGateCommon.ps1')
. (Join-Path $here 'TelegramDevEntryCommon.ps1')
. (Join-Path $here 'JobIntakeCommon.ps1')
. (Join-Path $here 'AgentTaskBridgeCommon.ps1')

function Write-ApprLine([string]$Message) { Write-Host $Message }

function Get-RepoRoot([string]$Hint) {
    if (-not [string]::IsNullOrWhiteSpace($Hint)) {
        return (Resolve-Path -LiteralPath $Hint).Path
    }
    return (Resolve-Path -LiteralPath (Join-Path $here '..')).Path
}

function Parse-CallbackData([string]$Data) {
    if ([string]::IsNullOrWhiteSpace($Data)) {
        return [pscustomobject]@{ Ok = $false; Action = ''; Token = ''; Reason = 'EMPTY' }
    }
    if ($Data -notmatch '^(a|r):([a-f0-9]{16})$') {
        return [pscustomobject]@{ Ok = $false; Action = ''; Token = ''; Reason = 'MALFORMED' }
    }
    $action = if ($Matches[1] -eq 'a') { 'approve' } else { 'reject' }
    return [pscustomobject]@{ Ok = $true; Action = $action; Token = $Matches[2]; Reason = '' }
}

function Import-ResidentPublicationReleaseParser {
    # DISPATCH-086: the one definition lives in the resident common file.
    if (Get-Command Parse-PublicationReleaseCallback -ErrorAction SilentlyContinue) { return }
    $common = Join-Path $here 'GitHubResidentDispatchCommon.ps1'
    if (Test-Path -LiteralPath $common) { . $common }
}

function Write-ResidentReleaseRefusal {
    param([string]$RepoRoot, [string]$JobId, [string]$Action, [string]$Reason)
    if ([string]::IsNullOrWhiteSpace($RepoRoot)) { return }
    if (-not (Get-Command Write-PublicationReleaseRefusal -ErrorAction SilentlyContinue)) {
        $common = Join-Path $here 'GitHubResidentDispatchCommon.ps1'
        if (Test-Path -LiteralPath $common) { . $common }
    }
    if (Get-Command Write-PublicationReleaseRefusal -ErrorAction SilentlyContinue) {
        Write-PublicationReleaseRefusal -RepoRoot $RepoRoot -JobId $JobId -Action $Action -Reason $Reason
    }
}

function Process-ApprovalDecision {
    param(
        [hashtable]$State,
        [string]$Action,
        [string]$Token,
        [string]$ChatId,
        [string]$UserId,
        [string]$ExpectedChatId,
        [string]$AllowedUserId,
        [string]$LiveJobSha256
    )

    $idCheck = Test-TelegramIdentity -CallbackChatId $ChatId -CallbackUserId $UserId `
        -ExpectedChatId $ExpectedChatId -AllowedUserId $AllowedUserId
    if (-not $idCheck.Ok) {
        return [pscustomobject]@{ Ok = $false; Status = 'REJECTED_IDENTITY'; Reason = $idCheck.Reason; JobId = '' }
    }

    if (-not $State.tokens.ContainsKey($Token)) {
        return [pscustomobject]@{ Ok = $false; Status = 'APPROVAL_INVALID'; Reason = 'UNKNOWN_OR_STALE_TOKEN'; JobId = '' }
    }
    $jobId = [string]$State.tokens[$Token]
    if (-not $State.jobs.ContainsKey($jobId)) {
        return [pscustomobject]@{ Ok = $false; Status = 'APPROVAL_INVALID'; Reason = 'JOB_MISSING'; JobId = $jobId }
    }

    $job = $State.jobs[$jobId]
    $status = [string](Get-JobProperty $job 'status')
    $storedToken = [string](Get-JobProperty $job 'approval_token')
    $used = [bool](Get-JobProperty $job 'used')
    $expiresAt = [string](Get-JobProperty $job 'expires_at')
    $boundSha = [string](Get-JobProperty $job 'job_sha256')

    if ($storedToken -ne $Token) {
        return [pscustomobject]@{ Ok = $false; Status = 'APPROVAL_INVALID'; Reason = 'TOKEN_MISMATCH'; JobId = $jobId }
    }
    if ($used) {
        return [pscustomobject]@{ Ok = $false; Status = 'APPROVAL_INVALID'; Reason = 'REPLAY'; JobId = $jobId }
    }
    if ($status -ne 'PENDING_APPROVAL') {
        return [pscustomobject]@{ Ok = $false; Status = 'APPROVAL_INVALID'; Reason = ('BAD_STATUS_' + $status); JobId = $jobId }
    }
    if (-not [string]::IsNullOrWhiteSpace($expiresAt)) {
        $exp = [datetime]::Parse($expiresAt, $null, [System.Globalization.DateTimeStyles]::RoundtripKind)
        if ((Get-Date).ToUniversalTime() -gt $exp.ToUniversalTime()) {
            Set-ApprovalJob -State $State -JobId $jobId -Fields @{
                status = 'APPROVAL_INVALID'
                used   = $true
                used_at = (Get-Date).ToString('o')
                decision = 'expired'
                reason = 'EXPIRED'
            }
            return [pscustomobject]@{ Ok = $false; Status = 'APPROVAL_INVALID'; Reason = 'EXPIRED'; JobId = $jobId }
        }
    }
    # Fail-closed: bound approvals always require a resolvable live inbox SHA.
    # Empty live SHA must not skip the check (historical hole).
    if ([string]::IsNullOrWhiteSpace($LiveJobSha256) -or $LiveJobSha256 -notmatch '^[a-fA-F0-9]{64}$') {
        return [pscustomobject]@{
            Ok     = $false
            Status = 'APPROVAL_INVALID'
            Reason = 'LIVE_JOB_HASH_MISSING'
            JobId  = $jobId
        }
    }
    if ($LiveJobSha256.ToLowerInvariant() -ne $boundSha.ToLowerInvariant()) {
        Set-ApprovalJob -State $State -JobId $jobId -Fields @{
            status   = 'JOB_CHANGED_AFTER_APPROVAL'
            used     = $true
            used_at  = (Get-Date).ToString('o')
            decision = $Action
            reason   = 'HASH_MISMATCH'
        }
        return [pscustomobject]@{ Ok = $false; Status = 'JOB_CHANGED_AFTER_APPROVAL'; Reason = 'HASH_MISMATCH'; JobId = $jobId }
    }

    if ($Action -eq 'reject') {
        Set-ApprovalJob -State $State -JobId $jobId -Fields @{
            status     = 'REJECTED'
            used       = $true
            used_at    = (Get-Date).ToString('o')
            decision   = 'reject'
            approved_at = ''
        }
        return [pscustomobject]@{ Ok = $true; Status = 'REJECTED'; Reason = ''; JobId = $jobId }
    }

    if ($Action -eq 'approve') {
        Set-ApprovalJob -State $State -JobId $jobId -Fields @{
            status      = 'APPROVED'
            used        = $true
            used_at     = (Get-Date).ToString('o')
            decision    = 'approve'
            approved_at = (Get-Date).ToString('o')
            approval_source = 'telegram'
        }
        return [pscustomobject]@{ Ok = $true; Status = 'APPROVED'; Reason = ''; JobId = $jobId }
    }

    return [pscustomobject]@{ Ok = $false; Status = 'APPROVAL_INVALID'; Reason = 'UNKNOWN_ACTION'; JobId = $jobId }
}

function Resolve-ApprovalReceiveSelection {
    param(
        [string]$SingleJobId,
        [string]$ExpectedLiveContentHash,
        [string]$Mode,
        [string]$CurrentJobSha256,
        [string]$InjectCallbackJson
    )
    $hasJob = -not [string]::IsNullOrWhiteSpace($SingleJobId)
    $hasHash = -not [string]::IsNullOrWhiteSpace($ExpectedLiveContentHash)
    if (-not $hasJob -and -not $hasHash) {
        return [pscustomobject]@{
            Ok           = $true
            Selected     = $false
            Reason       = ''
            JobId        = ''
            ExpectedHash = ''
        }
    }
    if ($hasJob -xor $hasHash) {
        return [pscustomobject]@{
            Ok           = $false
            Selected     = $false
            Reason       = 'SCOPE_INCOMPLETE'
            JobId        = ''
            ExpectedHash = ''
        }
    }
    $jobId = $SingleJobId.Trim()
    $hash = $ExpectedLiveContentHash.Trim()
    if ([string]::IsNullOrWhiteSpace((Get-CanonicalJobInboxRelPath -JobId $jobId))) {
        return [pscustomobject]@{
            Ok           = $false
            Selected     = $false
            Reason       = 'SCOPE_BAD_JOB_ID'
            JobId        = ''
            ExpectedHash = ''
        }
    }
    if ($hash -notmatch '^[a-fA-F0-9]{64}$') {
        return [pscustomobject]@{
            Ok           = $false
            Selected     = $false
            Reason       = 'SCOPE_BAD_HASH'
            JobId        = ''
            ExpectedHash = ''
        }
    }
    if ($Mode -ne 'OneShot') {
        return [pscustomobject]@{
            Ok           = $false
            Selected     = $false
            Reason       = 'SCOPE_WATCH_FORBIDDEN'
            JobId        = ''
            ExpectedHash = ''
        }
    }
    if (-not [string]::IsNullOrWhiteSpace($CurrentJobSha256)) {
        return [pscustomobject]@{
            Ok           = $false
            Selected     = $false
            Reason       = 'SCOPE_OVERRIDE_FORBIDDEN'
            JobId        = ''
            ExpectedHash = ''
        }
    }
    if (-not [string]::IsNullOrWhiteSpace($InjectCallbackJson)) {
        return [pscustomobject]@{
            Ok           = $false
            Selected     = $false
            Reason       = 'SCOPE_INJECT_FORBIDDEN'
            JobId        = ''
            ExpectedHash = ''
        }
    }
    return [pscustomobject]@{
        Ok           = $true
        Selected     = $true
        Reason       = ''
        JobId        = $jobId
        ExpectedHash = $hash.ToLowerInvariant()
    }
}

function Test-SelectedLiveJobHashMatch {
    param(
        [string]$RepoRoot,
        [string]$JobId,
        [string]$ExpectedHash
    )
    $live = Get-LiveJobInboxSha256 -RepoRoot $RepoRoot -JobId $JobId
    if (-not $live.Ok -or [string]::IsNullOrWhiteSpace($live.Sha256) -or $live.Sha256 -notmatch '^[a-fA-F0-9]{64}$') {
        return [pscustomobject]@{ Ok = $false; Reason = 'LIVE_JOB_HASH_UNAVAILABLE'; LiveSha = '' }
    }
    if ($live.Sha256.ToLowerInvariant() -ne $ExpectedHash.ToLowerInvariant()) {
        return [pscustomobject]@{ Ok = $false; Reason = 'LIVE_JOB_HASH_MISMATCH'; LiveSha = $live.Sha256 }
    }
    return [pscustomobject]@{ Ok = $true; Reason = ''; LiveSha = $live.Sha256.ToLowerInvariant() }
}

function Get-ApprovalStateSnapshot([hashtable]$State) {
    $jobs = [ordered]@{}
    foreach ($k in ($State.jobs.Keys | Sort-Object)) {
        $jobs[$k] = ConvertTo-ApprovalJobOrdered $State.jobs[$k]
    }
    $tokens = [ordered]@{}
    foreach ($k in ($State.tokens.Keys | Sort-Object)) {
        $tokens[$k] = [string]$State.tokens[$k]
    }
    return (@{
            version         = 1
            telegram_offset = [int64]$State.telegram_offset
            jobs            = $jobs
            tokens          = $tokens
        } | ConvertTo-Json -Compress -Depth 8)
}

function New-CallbackUpdateObject {
    param(
        [int64]$UpdateId,
        [string]$Data,
        [string]$ChatId = '111',
        [string]$UserId = '111',
        [string]$CallbackId = 'cb1',
        [string]$MessageId = '1'
    )
    return [pscustomobject]@{
        update_id      = $UpdateId
        callback_query = [pscustomobject]@{
            id      = $CallbackId
            data    = $Data
            from    = [pscustomobject]@{ id = $UserId }
            message = [pscustomobject]@{
                message_id = $MessageId
                chat       = [pscustomobject]@{ id = $ChatId }
                text       = 'approval'
            }
        }
    }
}

function Test-SelectedApprovalReceiveBatch {
    param(
        [hashtable]$State,
        $Updates,
        [string]$SelectedJobId,
        [int64]$SavedOffset
    )
    Import-ResidentPublicationReleaseParser
    $list = @($Updates)
    if ($list.Count -eq 0) {
        return [pscustomobject]@{ Ok = $true; Reason = ''; Items = @(); SkippedNonCallback = 0; ReleaseStopUpdateId = [int64]-1 }
    }
    $items = New-Object System.Collections.Generic.List[object]
    $skippedNonCallback = 0
    $prevUid = [int64]($SavedOffset - 1)
    for ($i = 0; $i -lt $list.Count; $i++) {
        $u = $list[$i]
        if ($null -eq $u) {
            return [pscustomobject]@{ Ok = $false; Reason = 'BATCH_NULL_UPDATE'; Items = @() }
        }
        if ($null -eq $u.update_id) {
            return [pscustomobject]@{ Ok = $false; Reason = 'BATCH_MISSING_UPDATE_ID'; Items = @() }
        }
        $uid = [int64]$u.update_id
        if ($uid -lt [int64]$SavedOffset) {
            return [pscustomobject]@{ Ok = $false; Reason = 'BATCH_UPDATE_ID_BELOW_OFFSET'; Items = @() }
        }
        if ($i -gt 0 -and $uid -le $prevUid) {
            return [pscustomobject]@{ Ok = $false; Reason = 'BATCH_UPDATE_ID_ORDER'; Items = @() }
        }
        $prevUid = $uid
        $cqProp = $u.PSObject.Properties['callback_query']
        if ($null -eq $cqProp -or $null -eq $cqProp.Value) {
            $skippedNonCallback++
            continue
        }
        $releaseParsed = Parse-PublicationReleaseCallback -Data ([string]$cqProp.Value.data)
        if ($releaseParsed.Ok) {
            # DISPATCH-087: do not take a release callback into this batch.
            # Offset stops at this update id. Execution-approval items already
            # collected stay in front of it and keep their current handling.
            return [pscustomobject]@{
                Ok                  = $true
                Reason              = ''
                Items               = @($items.ToArray())
                SkippedNonCallback  = $skippedNonCallback
                ReleaseStopUpdateId = $uid
            }
        }
        $parsed = Parse-CallbackData -Data ([string]$cqProp.Value.data)
        if (-not $parsed.Ok) {
            return [pscustomobject]@{ Ok = $false; Reason = 'BATCH_MALFORMED_CALLBACK'; Items = @() }
        }
        if (-not $State.tokens.ContainsKey($parsed.Token)) {
            return [pscustomobject]@{ Ok = $false; Reason = 'BATCH_UNKNOWN_TOKEN'; Items = @() }
        }
        $boundJob = [string]$State.tokens[$parsed.Token]
        if ($boundJob -cne $SelectedJobId) {
            return [pscustomobject]@{ Ok = $false; Reason = 'BATCH_OTHER_JOB'; Items = @() }
        }
        if (-not $State.jobs.ContainsKey($SelectedJobId)) {
            return [pscustomobject]@{ Ok = $false; Reason = 'BATCH_JOB_MISSING'; Items = @() }
        }
        [void]$items.Add([pscustomobject]@{
                Update   = $u
                UpdateId = $uid
                Action   = $parsed.Action
                Token    = $parsed.Token
            })
    }
    return [pscustomobject]@{ Ok = $true; Reason = ''; Items = @($items.ToArray()); SkippedNonCallback = $skippedNonCallback; ReleaseStopUpdateId = [int64]-1 }
}

function Invoke-SelectedApprovalReceiveBatch {
    <#
      Selected-mode apply: pre-validate entire batch, re-read trusted state + live hash,
      then process. On any failure: no offset advance, no Save, no API side effects.
    #>
    param(
        [hashtable]$State,
        [string]$StatePath,
        [string]$RepoRoot,
        [string]$SelectedJobId,
        [string]$ExpectedHash,
        $Updates,
        [string]$ExpectedChatId,
        [string]$AllowedUserId,
        [string]$Token,
        [bool]$DoAnswer,
        [scriptblock]$ResolveLiveSha
    )
    $apiCalls = 0
    $savedOffset = [int64]$State.telegram_offset
    $beforeSnap = Get-ApprovalStateSnapshot -State $State

    $live1 = Test-SelectedLiveJobHashMatch -RepoRoot $RepoRoot -JobId $SelectedJobId -ExpectedHash $ExpectedHash
    if (-not $live1.Ok) {
        return [pscustomobject]@{
            Ok = $false; Reason = $live1.Reason; ApiCalls = 0; Offset = $savedOffset; Saved = $false
        }
    }
    $batch1 = Test-SelectedApprovalReceiveBatch -State $State -Updates $Updates `
        -SelectedJobId $SelectedJobId -SavedOffset $savedOffset
    if (-not $batch1.Ok) {
        return [pscustomobject]@{
            Ok = $false; Reason = $batch1.Reason; ApiCalls = 0; Offset = $savedOffset; Saved = $false
        }
    }

    # Re-detect state / live Job / token binding before mutate.
    $fresh = Read-ApprovalState -Path $StatePath
    $live2 = Test-SelectedLiveJobHashMatch -RepoRoot $RepoRoot -JobId $SelectedJobId -ExpectedHash $ExpectedHash
    if (-not $live2.Ok) {
        return [pscustomobject]@{
            Ok = $false; Reason = $live2.Reason; ApiCalls = 0; Offset = $savedOffset; Saved = $false
        }
    }
    $batch2 = Test-SelectedApprovalReceiveBatch -State $fresh -Updates $Updates `
        -SelectedJobId $SelectedJobId -SavedOffset ([int64]$fresh.telegram_offset)
    if (-not $batch2.Ok) {
        return [pscustomobject]@{
            Ok = $false; Reason = $batch2.Reason; ApiCalls = 0; Offset = $savedOffset; Saved = $false
        }
    }

    $work = $fresh
    foreach ($item in @($batch2.Items)) {
        $handled = Process-CallbackUpdate -State $work -Update $item.Update `
            -ExpectedChatId $ExpectedChatId -AllowedUserId $AllowedUserId -Token $Token `
            -DoAnswer:$DoAnswer -ResolveLiveSha $ResolveLiveSha `
            -RepoRoot $RepoRoot -SelectedJobId $SelectedJobId
        if ($DoAnswer) { $apiCalls++ }
        if (-not $handled) {
            return [pscustomobject]@{
                Ok = $false; Reason = 'BATCH_PROCESS_SKIPPED'; ApiCalls = $apiCalls; Offset = $savedOffset; Saved = $false
            }
        }
    }
    $stopId = [int64]$batch2.ReleaseStopUpdateId
    if ($stopId -ge 0) {
        # The release update stays queued. Do not move past it.
        $work.telegram_offset = $stopId
    }
    else {
        foreach ($u in @($Updates)) {
            if ($null -eq $u -or $null -eq $u.update_id) { continue }
            $uid = [int64]$u.update_id
            if ($uid + 1 -gt [int64]$work.telegram_offset) {
                $work.telegram_offset = $uid + 1
            }
        }
    }
    Save-ApprovalState -Path $StatePath -State $work
    return [pscustomobject]@{
        Ok                  = $true
        Reason              = ''
        ApiCalls            = $apiCalls
        Offset              = [int64]$work.telegram_offset
        Saved               = $true
        State               = $work
        Before              = $beforeSnap
        SkippedNonCallback  = [int]$batch2.SkippedNonCallback
    }
}

function Invoke-LocalValidationSuite([string]$Repo) {
    Write-ApprLine 'LOCAL_VALIDATION=START'
    $fail = 0
    $statePath = Join-Path $Repo '.pipeline-local\approval-gate-state.validation.json'
    if (Test-Path $statePath) { Remove-Item -Force $statePath }

    $state = New-EmptyApprovalState
    $token = '0123456789abcdef'
    $sha = 'a' * 64
    $jobId = 'LOCAL-APPROVAL-OK'
    Set-ApprovalJob -State $state -JobId $jobId -Fields @{
        status = 'PENDING_APPROVAL'
        job_sha256 = $sha
        approval_token = $token
        expires_at = (Get-Date).AddHours(1).ToString('o')
        used = $false
        notified = $true
        target_agent = 'gamma'
        type = 'gamma_execution_test'
    }
    $state.tokens[$token] = $jobId

    # valid approve
    $r = Process-ApprovalDecision -State $state -Action 'approve' -Token $token `
        -ChatId '111' -UserId '111' -ExpectedChatId '111' -AllowedUserId '' -LiveJobSha256 $sha
    if (-not $r.Ok -or $r.Status -ne 'APPROVED') { Write-ApprLine 'VAL_APPROVE=FAIL'; $fail++ } else { Write-ApprLine 'VAL_APPROVE=PASS' }

    # replay
    $r2 = Process-ApprovalDecision -State $state -Action 'approve' -Token $token `
        -ChatId '111' -UserId '111' -ExpectedChatId '111' -AllowedUserId '' -LiveJobSha256 $sha
    if ($r2.Ok -or $r2.Reason -ne 'REPLAY') { Write-ApprLine 'VAL_REPLAY=FAIL'; $fail++ } else { Write-ApprLine 'VAL_REPLAY=PASS' }

    # wrong chat
    $state2 = New-EmptyApprovalState
    $t2 = 'fedcba9876543210'
    Set-ApprovalJob -State $state2 -JobId 'LOCAL-APPROVAL-CHAT' -Fields @{
        status = 'PENDING_APPROVAL'; job_sha256 = $sha; approval_token = $t2
        expires_at = (Get-Date).AddHours(1).ToString('o'); used = $false
    }
    $state2.tokens[$t2] = 'LOCAL-APPROVAL-CHAT'
    $r3 = Process-ApprovalDecision -State $state2 -Action 'approve' -Token $t2 `
        -ChatId '999' -UserId '999' -ExpectedChatId '111' -AllowedUserId '' -LiveJobSha256 $sha
    if ($r3.Ok -or $r3.Reason -ne 'CHAT_ID_MISMATCH') { Write-ApprLine 'VAL_WRONG_CHAT=FAIL'; $fail++ } else { Write-ApprLine 'VAL_WRONG_CHAT=PASS' }

    # malformed callback parse
    $m = Parse-CallbackData 'execute_all'
    if ($m.Ok) { Write-ApprLine 'VAL_MALFORMED=FAIL'; $fail++ } else { Write-ApprLine 'VAL_MALFORMED=PASS' }

    # expired
    $state3 = New-EmptyApprovalState
    $t3 = 'aaaaaaaaaaaaaaaa'
    Set-ApprovalJob -State $state3 -JobId 'LOCAL-APPROVAL-EXP' -Fields @{
        status = 'PENDING_APPROVAL'; job_sha256 = $sha; approval_token = $t3
        expires_at = (Get-Date).AddHours(-1).ToString('o'); used = $false
    }
    $state3.tokens[$t3] = 'LOCAL-APPROVAL-EXP'
    $r4 = Process-ApprovalDecision -State $state3 -Action 'approve' -Token $t3 `
        -ChatId '111' -UserId '111' -ExpectedChatId '111' -AllowedUserId '' -LiveJobSha256 $sha
    if ($r4.Ok -or $r4.Reason -ne 'EXPIRED') { Write-ApprLine 'VAL_EXPIRED=FAIL'; $fail++ } else { Write-ApprLine 'VAL_EXPIRED=PASS' }

    # hash mismatch
    $state4 = New-EmptyApprovalState
    $t4 = 'bbbbbbbbbbbbbbbb'
    Set-ApprovalJob -State $state4 -JobId 'LOCAL-APPROVAL-HASH' -Fields @{
        status = 'PENDING_APPROVAL'; job_sha256 = $sha; approval_token = $t4
        expires_at = (Get-Date).AddHours(1).ToString('o'); used = $false
    }
    $state4.tokens[$t4] = 'LOCAL-APPROVAL-HASH'
    $r5 = Process-ApprovalDecision -State $state4 -Action 'approve' -Token $t4 `
        -ChatId '111' -UserId '111' -ExpectedChatId '111' -AllowedUserId '' -LiveJobSha256 ('b' * 64)
    if ($r5.Ok -or $r5.Status -ne 'JOB_CHANGED_AFTER_APPROVAL') { Write-ApprLine 'VAL_HASH=FAIL'; $fail++ } else { Write-ApprLine 'VAL_HASH=PASS' }

    # empty live SHA must fail closed (not skip hash check)
    $state4b = New-EmptyApprovalState
    $t4b = 'b1b1b1b1b1b1b1b1'
    Set-ApprovalJob -State $state4b -JobId 'LOCAL-APPROVAL-NOLIVE' -Fields @{
        status = 'PENDING_APPROVAL'; job_sha256 = $sha; approval_token = $t4b
        expires_at = (Get-Date).AddHours(1).ToString('o'); used = $false
    }
    $state4b.tokens[$t4b] = 'LOCAL-APPROVAL-NOLIVE'
    $r5b = Process-ApprovalDecision -State $state4b -Action 'approve' -Token $t4b `
        -ChatId '111' -UserId '111' -ExpectedChatId '111' -AllowedUserId '' -LiveJobSha256 ''
    if ($r5b.Ok -or $r5b.Reason -ne 'LIVE_JOB_HASH_MISSING') {
        Write-ApprLine 'VAL_LIVE_HASH_REQUIRED=FAIL'; $fail++
    }
    else { Write-ApprLine 'VAL_LIVE_HASH_REQUIRED=PASS' }

    # reject
    $state5 = New-EmptyApprovalState
    $t5 = 'cccccccccccccccc'
    Set-ApprovalJob -State $state5 -JobId 'LOCAL-APPROVAL-REJ' -Fields @{
        status = 'PENDING_APPROVAL'; job_sha256 = $sha; approval_token = $t5
        expires_at = (Get-Date).AddHours(1).ToString('o'); used = $false
    }
    $state5.tokens[$t5] = 'LOCAL-APPROVAL-REJ'
    $r6 = Process-ApprovalDecision -State $state5 -Action 'reject' -Token $t5 `
        -ChatId '111' -UserId '111' -ExpectedChatId '111' -AllowedUserId '' -LiveJobSha256 $sha
    if (-not $r6.Ok -or $r6.Status -ne 'REJECTED') { Write-ApprLine 'VAL_REJECT=FAIL'; $fail++ } else { Write-ApprLine 'VAL_REJECT=PASS' }

    # optional user id mismatch
    $state6 = New-EmptyApprovalState
    $t6 = 'dddddddddddddddd'
    Set-ApprovalJob -State $state6 -JobId 'LOCAL-APPROVAL-USER' -Fields @{
        status = 'PENDING_APPROVAL'; job_sha256 = $sha; approval_token = $t6
        expires_at = (Get-Date).AddHours(1).ToString('o'); used = $false
    }
    $state6.tokens[$t6] = 'LOCAL-APPROVAL-USER'
    $r7 = Process-ApprovalDecision -State $state6 -Action 'approve' -Token $t6 `
        -ChatId '111' -UserId '222' -ExpectedChatId '111' -AllowedUserId '111' -LiveJobSha256 $sha
    if ($r7.Ok -or $r7.Reason -ne 'USER_ID_MISMATCH') { Write-ApprLine 'VAL_USER=FAIL'; $fail++ } else { Write-ApprLine 'VAL_USER=PASS' }

    if (Test-Path $statePath) { Remove-Item -Force $statePath }

    # UX status strings must decode to 承認済み / 拒否済み (not 手認済み)
    $uxApprove = [System.Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('5om/6KqN5riI44G/'))
    $uxReject = [System.Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('5ouS5ZCm5riI44G/'))
    $uxApproveHex = ([System.Text.Encoding]::UTF8.GetBytes($uxApprove) | ForEach-Object { $_.ToString('x2') }) -join ''
    $uxRejectHex = ([System.Text.Encoding]::UTF8.GetBytes($uxReject) | ForEach-Object { $_.ToString('x2') }) -join ''
    if ($uxApproveHex -ne 'e689bfe8aa8de6b888e381bf' -or $uxRejectHex -ne 'e68b92e590a6e6b888e381bf') {
        Write-ApprLine 'VAL_UX_JP=FAIL'
        $fail++
    }
    else {
        Write-ApprLine 'VAL_UX_JP=PASS'
    }

    # Send↔Receive save race: disk-only PENDING job/token must survive stale Receive save.
    $racePath = Join-Path $Repo '.pipeline-local\approval-gate-state.race-validation.json'
    if (Test-Path $racePath) { Remove-Item -Force $racePath }
    $recvStale = New-EmptyApprovalState
    $recvStale.telegram_offset = 10
    Save-ApprovalState -Path $racePath -State $recvStale
    $sendSide = Read-ApprovalState -Path $racePath
    $raceTok = 'eeeeeeeeeeeeeeee'
    Set-ApprovalJob -State $sendSide -JobId 'LOCAL-RACE-SEND' -Fields @{
        status = 'PENDING_APPROVAL'; job_sha256 = $sha; approval_token = $raceTok
        expires_at = (Get-Date).AddHours(1).ToString('o'); used = $false; notified = $true
    }
    $sendSide.tokens[$raceTok] = 'LOCAL-RACE-SEND'
    $sendSide.telegram_offset = 10
    Save-ApprovalState -Path $racePath -State $sendSide
    $recvStale.telegram_offset = 12
    Save-ApprovalState -Path $racePath -State $recvStale
    $afterRace = Read-ApprovalState -Path $racePath
    if (-not $afterRace.jobs.ContainsKey('LOCAL-RACE-SEND') -or -not $afterRace.tokens.ContainsKey($raceTok) `
            -or [int64]$afterRace.telegram_offset -ne 12) {
        Write-ApprLine 'VAL_RACE_PRESERVE_SEND=FAIL'
        $fail++
    }
    else {
        Write-ApprLine 'VAL_RACE_PRESERVE_SEND=PASS'
    }

    # Settled APPROVED must not be reverted by stale same-token PENDING save.
    $termPath = Join-Path $Repo '.pipeline-local\approval-gate-state.terminal-validation.json'
    if (Test-Path $termPath) { Remove-Item -Force $termPath }
    $termTok = 'ffffffffffffffff'
    $settled = New-EmptyApprovalState
    Set-ApprovalJob -State $settled -JobId 'LOCAL-RACE-TERM' -Fields @{
        status = 'APPROVED'; job_sha256 = $sha; approval_token = $termTok
        expires_at = (Get-Date).AddHours(1).ToString('o'); used = $true; decision = 'approve'
    }
    $settled.tokens[$termTok] = 'LOCAL-RACE-TERM'
    Save-ApprovalState -Path $termPath -State $settled
    $stalePending = New-EmptyApprovalState
    Set-ApprovalJob -State $stalePending -JobId 'LOCAL-RACE-TERM' -Fields @{
        status = 'PENDING_APPROVAL'; job_sha256 = $sha; approval_token = $termTok
        expires_at = (Get-Date).AddHours(1).ToString('o'); used = $false
    }
    $stalePending.tokens[$termTok] = 'LOCAL-RACE-TERM'
    Save-ApprovalState -Path $termPath -State $stalePending
    $afterTerm = Read-ApprovalState -Path $termPath
    $termStatus = [string](Get-JobProperty $afterTerm.jobs['LOCAL-RACE-TERM'] 'status')
    $termUsed = [bool](Get-JobProperty $afterTerm.jobs['LOCAL-RACE-TERM'] 'used')
    if ($termStatus -ne 'APPROVED' -or -not $termUsed) {
        Write-ApprLine 'VAL_RACE_TERMINAL_HOLD=FAIL'
        $fail++
    }
    else {
        Write-ApprLine 'VAL_RACE_TERMINAL_HOLD=PASS'
    }

    # ForceResend (new token) may replace settled job intentionally.
    $freshTok = '1212121212121212'
    $force = New-EmptyApprovalState
    Set-ApprovalJob -State $force -JobId 'LOCAL-RACE-TERM' -Fields @{
        status = 'PENDING_APPROVAL'; job_sha256 = $sha; approval_token = $freshTok
        expires_at = (Get-Date).AddHours(1).ToString('o'); used = $false; notified = $false
    }
    $force.tokens[$freshTok] = 'LOCAL-RACE-TERM'
    $force.tokens[$termTok] = 'LOCAL-RACE-TERM'
    Save-ApprovalState -Path $termPath -State $force
    $afterForce = Read-ApprovalState -Path $termPath
    $forceStatus = [string](Get-JobProperty $afterForce.jobs['LOCAL-RACE-TERM'] 'status')
    $forceTok = [string](Get-JobProperty $afterForce.jobs['LOCAL-RACE-TERM'] 'approval_token')
    if ($forceStatus -ne 'PENDING_APPROVAL' -or $forceTok -ne $freshTok) {
        Write-ApprLine 'VAL_RACE_FORCERESEND=FAIL'
        $fail++
    }
    else {
        Write-ApprLine 'VAL_RACE_FORCERESEND=PASS'
    }

    # Old token after ForceResend must fail closed (TOKEN_MISMATCH), not approve.
    $rOld = Process-ApprovalDecision -State $afterForce -Action 'approve' -Token $termTok `
        -ChatId '111' -UserId '111' -ExpectedChatId '111' -AllowedUserId '' -LiveJobSha256 $sha
    if ($rOld.Ok -or $rOld.Reason -ne 'TOKEN_MISMATCH') {
        Write-ApprLine 'VAL_OLD_TOKEN_FAILCLOSED=FAIL'
        $fail++
    }
    else {
        Write-ApprLine 'VAL_OLD_TOKEN_FAILCLOSED=PASS'
    }

    # Stale settled Receive save must not clobber disk ForceResend (new PENDING token).
    # Regression for live TOKEN_MISMATCH after HASH_MISMATCH + ForceResend.
    $frPath = Join-Path $Repo '.pipeline-local\approval-gate-state.forceresend-race-validation.json'
    if (Test-Path $frPath) { Remove-Item -Force $frPath }
    $oldTok = 'aaaaaaaaaaaaaaaa'
    $newTok = 'bbbbbbbbbbbbbbbb'
    $settledStale = New-EmptyApprovalState
    Set-ApprovalJob -State $settledStale -JobId 'LOCAL-FR-RACE' -Fields @{
        status = 'JOB_CHANGED_AFTER_APPROVAL'; job_sha256 = $sha; approval_token = $oldTok
        expires_at = (Get-Date).AddHours(1).ToString('o'); used = $true
        decision = 'approve'; reason = 'HASH_MISMATCH'
    }
    $settledStale.tokens[$oldTok] = 'LOCAL-FR-RACE'
    Save-ApprovalState -Path $frPath -State $settledStale
    $forcePending = New-EmptyApprovalState
    Set-ApprovalJob -State $forcePending -JobId 'LOCAL-FR-RACE' -Fields @{
        status = 'PENDING_APPROVAL'; job_sha256 = $sha; approval_token = $newTok
        expires_at = (Get-Date).AddHours(1).ToString('o'); used = $false; notified = $true
    }
    $forcePending.tokens[$newTok] = 'LOCAL-FR-RACE'
    $forcePending.tokens[$oldTok] = 'LOCAL-FR-RACE'
    Save-ApprovalState -Path $frPath -State $forcePending
    # Stale Receive still holding settled job saves again:
    Save-ApprovalState -Path $frPath -State $settledStale
    $afterFr = Read-ApprovalState -Path $frPath
    $frStatus = [string](Get-JobProperty $afterFr.jobs['LOCAL-FR-RACE'] 'status')
    $frTok = [string](Get-JobProperty $afterFr.jobs['LOCAL-FR-RACE'] 'approval_token')
    if ($frStatus -ne 'PENDING_APPROVAL' -or $frTok -ne $newTok) {
        Write-ApprLine 'VAL_RACE_STALE_SETTLED_VS_FORCERESEND=FAIL'
        $fail++
    }
    else {
        Write-ApprLine 'VAL_RACE_STALE_SETTLED_VS_FORCERESEND=PASS'
    }
    # Old button first (while still PENDING): TOKEN_MISMATCH. Then new token approves.
    $rStaleBtn = Process-ApprovalDecision -State $afterFr -Action 'approve' -Token $oldTok `
        -ChatId '111' -UserId '111' -ExpectedChatId '111' -AllowedUserId '' -LiveJobSha256 $sha
    $rNew = Process-ApprovalDecision -State $afterFr -Action 'approve' -Token $newTok `
        -ChatId '111' -UserId '111' -ExpectedChatId '111' -AllowedUserId '' -LiveJobSha256 $sha
    if ($rStaleBtn.Ok -or $rStaleBtn.Reason -ne 'TOKEN_MISMATCH' `
            -or -not $rNew.Ok -or $rNew.Status -ne 'APPROVED') {
        Write-ApprLine 'VAL_FORCERESEND_TOKEN_BINDING=FAIL'
        $fail++
    }
    else {
        Write-ApprLine 'VAL_FORCERESEND_TOKEN_BINDING=PASS'
    }
    Remove-Item -Force $frPath -ErrorAction SilentlyContinue

    # Message UX lifecycle: ForceResend supersedes prior message; only latest PENDING actionable.
    $uxPath = Join-Path $Repo '.pipeline-local\approval-gate-state.msg-ux-validation.json'
    if (Test-Path $uxPath) { Remove-Item -Force $uxPath }
    $uxOldTok = 'cccccccccccccccc'
    $uxNewTok = 'dddddddddddddddd'
    $uxState = New-EmptyApprovalState
    Set-ApprovalJob -State $uxState -JobId 'LOCAL-UX-MSG' -Fields @{
        status = 'PENDING_APPROVAL'; job_sha256 = $sha; approval_token = $uxOldTok
        expires_at = (Get-Date).AddHours(1).ToString('o'); used = $false; notified = $true
        message_id = '101'
        telegram_messages = @(
            @{ message_id = '101'; token = $uxOldTok; cleared = $false; note = 'active' }
        )
    }
    $uxState.tokens[$uxOldTok] = 'LOCAL-UX-MSG'
    Save-ApprovalState -Path $uxPath -State $uxState
    if (-not (Test-ApprovalTokenActionable -State $uxState -Token $uxOldTok)) {
        Write-ApprLine 'VAL_UX_OLD_PENDING_ACTIONABLE=FAIL'; $fail++
    }
    else { Write-ApprLine 'VAL_UX_OLD_PENDING_ACTIONABLE=PASS' }

    # Simulate ForceResend: supersede old message via injectable API, then bind new token/message.
    $uxEditBag = @{ ids = New-Object System.Collections.Generic.List[string] }
    $apiMock = {
        param($payload)
        if ($null -eq $payload.reply_markup -or $null -eq $payload.reply_markup.inline_keyboard `
                -or @($payload.reply_markup.inline_keyboard).Count -ne 0) {
            throw 'KEYBOARD_NOT_CLEARED'
        }
        [void]$uxEditBag.ids.Add([string]$payload.message_id)
        return @{ ok = $true }
    }.GetNewClosure()
    $sup = Disable-TelegramApprovalMessageKeyboard -BotToken '1:x' -ChatId '111' `
        -MessageId '101' -JobId 'LOCAL-UX-MSG' -StatusKind 'superseded' `
        -OldText 'old approval' -ApiInvoke $apiMock
    if (-not $sup.Ok -or $uxEditBag.ids.Count -ne 1 -or $uxEditBag.ids[0] -ne '101') {
        Write-ApprLine 'VAL_UX_SUPERSEDE_CLEARS_KEYBOARD=FAIL'; $fail++
    }
    else { Write-ApprLine 'VAL_UX_SUPERSEDE_CLEARS_KEYBOARD=PASS' }

    Set-ApprovalJob -State $uxState -JobId 'LOCAL-UX-MSG' -Fields @{
        status = 'PENDING_APPROVAL'; job_sha256 = $sha; approval_token = $uxNewTok
        expires_at = (Get-Date).AddHours(1).ToString('o'); used = $false; notified = $true
        message_id = '202'
        telegram_messages = @(
            @{ message_id = '101'; token = $uxOldTok; cleared = $true; note = 'superseded' },
            @{ message_id = '202'; token = $uxNewTok; cleared = $false; note = 'active' }
        )
    }
    $uxState.tokens[$uxNewTok] = 'LOCAL-UX-MSG'
    $uxState.tokens[$uxOldTok] = 'LOCAL-UX-MSG'
    Save-ApprovalState -Path $uxPath -State $uxState
    if ((Test-ApprovalTokenActionable -State $uxState -Token $uxOldTok) `
            -or -not (Test-ApprovalTokenActionable -State $uxState -Token $uxNewTok)) {
        Write-ApprLine 'VAL_UX_ONLY_LATEST_PENDING_ACTIONABLE=FAIL'; $fail++
    }
    else { Write-ApprLine 'VAL_UX_ONLY_LATEST_PENDING_ACTIONABLE=PASS' }

    # Terminal APPROVED: no token actionable; keyboard clear payload empty.
    $termEditBag = @{ payloads = New-Object System.Collections.Generic.List[object] }
    $apiTerm = {
        param($payload)
        [void]$termEditBag.payloads.Add($payload)
        return @{ ok = $true }
    }.GetNewClosure()
    $rUx = Process-ApprovalDecision -State $uxState -Action 'approve' -Token $uxNewTok `
        -ChatId '111' -UserId '111' -ExpectedChatId '111' -AllowedUserId '' -LiveJobSha256 $sha
    if (-not $rUx.Ok -or $rUx.Status -ne 'APPROVED') {
        Write-ApprLine 'VAL_UX_TERMINAL_APPROVE=FAIL'; $fail++
    }
    else { Write-ApprLine 'VAL_UX_TERMINAL_APPROVE=PASS' }
    $disTerm = Disable-TelegramApprovalMessageKeyboard -BotToken '1:x' -ChatId '111' `
        -MessageId '202' -JobId 'LOCAL-UX-MSG' -StatusKind 'approved' -ApiInvoke $apiTerm
    if (-not $disTerm.Ok -or $termEditBag.payloads.Count -ne 1 `
            -or @($termEditBag.payloads[0].reply_markup.inline_keyboard).Count -ne 0 `
            -or (Test-ApprovalTokenActionable -State $uxState -Token $uxNewTok) `
            -or (Test-ApprovalTokenActionable -State $uxState -Token $uxOldTok)) {
        Write-ApprLine 'VAL_UX_TERMINAL_NO_BUTTONS_NO_ACTIONABLE=FAIL'; $fail++
    }
    else { Write-ApprLine 'VAL_UX_TERMINAL_NO_BUTTONS_NO_ACTIONABLE=PASS' }

    # Missing message_id must not invent IDs (fail soft for UX only).
    $noMeta = Disable-TelegramApprovalMessageKeyboard -BotToken '1:x' -ChatId '111' `
        -MessageId '' -JobId 'LOCAL-UX-MSG' -StatusKind 'superseded'
    if ($noMeta.Ok -or $noMeta.Reason -ne 'NO_MESSAGE_METADATA') {
        Write-ApprLine 'VAL_UX_NO_GUESS_MESSAGE_ID=FAIL'; $fail++
    }
    else { Write-ApprLine 'VAL_UX_NO_GUESS_MESSAGE_ID=PASS' }

    $uxJp = Get-ApprovalUxStatusLine -Kind 'superseded'
    $uxJpHex = ([System.Text.Encoding]::UTF8.GetBytes($uxJp) | ForEach-Object { $_.ToString('x2') }) -join ''
    # DISPATCH-009: English closed line (was JP 置き換え済み). Carve-out: expected text only.
    if ($uxJpHex -ne '436c6f7365643a20737570657273656465642062792061206e6577657220726571756573742e') {
        Write-ApprLine 'VAL_UX_SUPERSEDED_JP=FAIL'; $fail++
    }
    else { Write-ApprLine 'VAL_UX_SUPERSEDED_JP=PASS' }

    Remove-Item -Force $uxPath -ErrorAction SilentlyContinue
    Remove-Item -Force $racePath -ErrorAction SilentlyContinue
    Remove-Item -Force $termPath -ErrorAction SilentlyContinue
    if (Test-Path $statePath) { Remove-Item -Force $statePath }

    # --- Selected-mode deny-only scope + mixed-batch isolation ---
    $selJob = 'LOCAL-SCOPED-RECV'
    $selOther = 'LOCAL-SCOPED-OTHER'
    $inboxDir = Join-Path $Repo 'jobs\inbox'
    if (-not (Test-Path -LiteralPath $inboxDir)) {
        New-Item -ItemType Directory -Path $inboxDir -Force | Out-Null
    }
    $selPath = Join-Path $inboxDir ($selJob + '.md')
    $otherPath = Join-Path $inboxDir ($selOther + '.md')
    $selBody = @"
---
job_id: $selJob
---
scoped-receiver-validation
"@
    $otherBody = @"
---
job_id: $selOther
---
other-job-validation
"@
    [System.IO.File]::WriteAllText($selPath, $selBody, (New-Object System.Text.UTF8Encoding $false))
    [System.IO.File]::WriteAllText($otherPath, $otherBody, (New-Object System.Text.UTF8Encoding $false))
    $selLive = Get-LiveJobInboxSha256 -RepoRoot $Repo -JobId $selJob
    $otherLive = Get-LiveJobInboxSha256 -RepoRoot $Repo -JobId $selOther
    if (-not $selLive.Ok -or -not $otherLive.Ok) {
        Write-ApprLine 'VAL_SCOPE_FIXTURE_HASH=FAIL'
        $fail++
    }
    else {
        Write-ApprLine 'VAL_SCOPE_FIXTURE_HASH=PASS'
    }
    $selSha = [string]$selLive.Sha256
    $otherSha = [string]$otherLive.Sha256
    $selTok = 'abcdef0123456789'
    $otherTok = '9876543210fedcba'

    $rScopeOk = Resolve-ApprovalReceiveSelection -SingleJobId $selJob -ExpectedLiveContentHash $selSha `
        -Mode 'OneShot' -CurrentJobSha256 '' -InjectCallbackJson ''
    if (-not $rScopeOk.Ok -or -not $rScopeOk.Selected) {
        Write-ApprLine 'VAL_SCOPE_BOTH_OK=FAIL'; $fail++
    }
    else { Write-ApprLine 'VAL_SCOPE_BOTH_OK=PASS' }

    $rScopeNone = Resolve-ApprovalReceiveSelection -SingleJobId '' -ExpectedLiveContentHash '' `
        -Mode 'OneShot' -CurrentJobSha256 '' -InjectCallbackJson ''
    if (-not $rScopeNone.Ok -or $rScopeNone.Selected) {
        Write-ApprLine 'VAL_SCOPE_UNSPECIFIED=FAIL'; $fail++
    }
    else { Write-ApprLine 'VAL_SCOPE_UNSPECIFIED=PASS' }

    $rScopeJobOnly = Resolve-ApprovalReceiveSelection -SingleJobId $selJob -ExpectedLiveContentHash '' `
        -Mode 'OneShot' -CurrentJobSha256 '' -InjectCallbackJson ''
    if ($rScopeJobOnly.Ok -or $rScopeJobOnly.Reason -ne 'SCOPE_INCOMPLETE') {
        Write-ApprLine 'VAL_SCOPE_JOB_ONLY=FAIL'; $fail++
    }
    else { Write-ApprLine 'VAL_SCOPE_JOB_ONLY=PASS' }

    $rScopeHashOnly = Resolve-ApprovalReceiveSelection -SingleJobId '' -ExpectedLiveContentHash $selSha `
        -Mode 'OneShot' -CurrentJobSha256 '' -InjectCallbackJson ''
    if ($rScopeHashOnly.Ok -or $rScopeHashOnly.Reason -ne 'SCOPE_INCOMPLETE') {
        Write-ApprLine 'VAL_SCOPE_HASH_ONLY=FAIL'; $fail++
    }
    else { Write-ApprLine 'VAL_SCOPE_HASH_ONLY=PASS' }

    $rScopeBadHash = Resolve-ApprovalReceiveSelection -SingleJobId $selJob -ExpectedLiveContentHash 'not-a-hash' `
        -Mode 'OneShot' -CurrentJobSha256 '' -InjectCallbackJson ''
    if ($rScopeBadHash.Ok -or $rScopeBadHash.Reason -ne 'SCOPE_BAD_HASH') {
        Write-ApprLine 'VAL_SCOPE_BAD_HASH=FAIL'; $fail++
    }
    else { Write-ApprLine 'VAL_SCOPE_BAD_HASH=PASS' }

    $rScopeWatch = Resolve-ApprovalReceiveSelection -SingleJobId $selJob -ExpectedLiveContentHash $selSha `
        -Mode 'Watch' -CurrentJobSha256 '' -InjectCallbackJson ''
    if ($rScopeWatch.Ok -or $rScopeWatch.Reason -ne 'SCOPE_WATCH_FORBIDDEN') {
        Write-ApprLine 'VAL_SCOPE_WATCH=FAIL'; $fail++
    }
    else { Write-ApprLine 'VAL_SCOPE_WATCH=PASS' }

    $rScopeOverride = Resolve-ApprovalReceiveSelection -SingleJobId $selJob -ExpectedLiveContentHash $selSha `
        -Mode 'OneShot' -CurrentJobSha256 $selSha -InjectCallbackJson ''
    if ($rScopeOverride.Ok -or $rScopeOverride.Reason -ne 'SCOPE_OVERRIDE_FORBIDDEN') {
        Write-ApprLine 'VAL_SCOPE_OVERRIDE=FAIL'; $fail++
    }
    else { Write-ApprLine 'VAL_SCOPE_OVERRIDE=PASS' }

    $rScopeInject = Resolve-ApprovalReceiveSelection -SingleJobId $selJob -ExpectedLiveContentHash $selSha `
        -Mode 'OneShot' -CurrentJobSha256 '' -InjectCallbackJson 'C:\no-such-inject.json'
    if ($rScopeInject.Ok -or $rScopeInject.Reason -ne 'SCOPE_INJECT_FORBIDDEN') {
        Write-ApprLine 'VAL_SCOPE_INJECT=FAIL'; $fail++
    }
    else { Write-ApprLine 'VAL_SCOPE_INJECT=PASS' }

    $wrongExpect = Test-SelectedLiveJobHashMatch -RepoRoot $Repo -JobId $selJob -ExpectedHash $otherSha
    if ($wrongExpect.Ok -or $wrongExpect.Reason -ne 'LIVE_JOB_HASH_MISMATCH') {
        Write-ApprLine 'VAL_SCOPE_WRONG_LIVE_HASH=FAIL'; $fail++
    }
    else { Write-ApprLine 'VAL_SCOPE_WRONG_LIVE_HASH=PASS' }

    $missingExpect = Test-SelectedLiveJobHashMatch -RepoRoot $Repo -JobId $selJob -ExpectedHash ('c' * 64)
    if ($missingExpect.Ok -or $missingExpect.Reason -ne 'LIVE_JOB_HASH_MISMATCH') {
        Write-ApprLine 'VAL_SCOPE_MISSING_MATCH=FAIL'; $fail++
    }
    else { Write-ApprLine 'VAL_SCOPE_MISSING_MATCH=PASS' }

    $scopeStatePath = Join-Path $Repo '.pipeline-local\approval-gate-state.scoped-validation.json'
    if (Test-Path $scopeStatePath) { Remove-Item -Force $scopeStatePath }

    function Reset-ScopedStateFile {
        if (Test-Path -LiteralPath $scopeStatePath) {
            Remove-Item -Force -LiteralPath $scopeStatePath
        }
    }

    # LocalValidation-only deep compare (not used by production selected-mode path).
    # Ignores object property order only; keys/types/values/null/array order are significant.
    function ConvertTo-LvCanonicalNode($Value) {
        if ($null -eq $Value) { return $null }
        if ($Value -is [string]) {
            return @{ __t = 'System.String'; __v = $Value }
        }
        if ($Value -is [bool]) {
            return @{ __t = 'System.Boolean'; __v = [bool]$Value }
        }
        if ($Value -is [byte] -or $Value -is [int16] -or $Value -is [int32] -or $Value -is [int64] `
                -or $Value -is [uint16] -or $Value -is [uint32] -or $Value -is [uint64] `
                -or $Value -is [decimal] -or $Value -is [double] -or $Value -is [single]) {
            return @{ __t = $Value.GetType().FullName; __v = $Value }
        }
        if ($Value -is [System.Collections.IDictionary]) {
            $ord = [ordered]@{}
            foreach ($k in @($Value.Keys | ForEach-Object { [string]$_ } | Sort-Object)) {
                $ord[$k] = ConvertTo-LvCanonicalNode -Value $Value[$k]
            }
            return $ord
        }
        if ($Value -is [System.Collections.IList] -or ($Value -is [System.Array])) {
            $list = New-Object System.Collections.ArrayList
            foreach ($item in @($Value)) {
                [void]$list.Add((ConvertTo-LvCanonicalNode -Value $item))
            }
            return @($list.ToArray())
        }
        if ($Value -is [System.Management.Automation.PSObject]) {
            $ord = [ordered]@{}
            $names = @($Value.PSObject.Properties | ForEach-Object { [string]$_.Name } | Sort-Object)
            foreach ($n in $names) {
                $ord[$n] = ConvertTo-LvCanonicalNode -Value ($Value.PSObject.Properties[$n].Value)
            }
            return $ord
        }
        return @{ __t = $Value.GetType().FullName; __v = [string]$Value }
    }

    function Get-LvApprovalStateCanonical([hashtable]$State) {
        $root = [ordered]@{
            version         = $State.version
            telegram_offset = [int64]$State.telegram_offset
            jobs            = $State.jobs
            tokens          = $State.tokens
        }
        return ((ConvertTo-LvCanonicalNode -Value $root) | ConvertTo-Json -Compress -Depth 40)
    }

    function Test-LvApprovalStateCanonicalEqual {
        param([hashtable]$Before, [hashtable]$After)
        $a = Get-LvApprovalStateCanonical -State $Before
        $b = Get-LvApprovalStateCanonical -State $After
        return ($a -ceq $b)
    }

    function Get-LvFileSha256([string]$Path) {
        if (-not (Test-Path -LiteralPath $Path)) { return 'MISSING' }
        $bytes = [IO.File]::ReadAllBytes($Path)
        return [BitConverter]::ToString(
            [Security.Cryptography.SHA256]::Create().ComputeHash($bytes)
        ).Replace('-', '')
    }

    function New-ScopedPendingState {
        param([string]$JobId, [string]$Token, [string]$JobSha, [int64]$Offset = 10, [string]$MessageId = '')
        $st = New-EmptyApprovalState
        $st.telegram_offset = $Offset
        $fields = @{
            status         = 'PENDING_APPROVAL'
            job_sha256     = $JobSha
            approval_token = $Token
            expires_at     = (Get-Date).AddHours(1).ToString('o')
            used           = $false
            notified       = $true
        }
        if (-not [string]::IsNullOrWhiteSpace($MessageId)) {
            $fields['message_id'] = $MessageId
            $fields['telegram_messages'] = @(
                @{ message_id = $MessageId; token = $Token; cleared = $false; note = 'active' }
            )
        }
        Set-ApprovalJob -State $st -JobId $JobId -Fields $fields
        $st.tokens[$Token] = $JobId
        return $st
    }

    $resolveLive = {
        param([string]$JobId)
        $live = Get-LiveJobInboxSha256 -RepoRoot $Repo -JobId $JobId
        if ($live.Ok) { return $live.Sha256 }
        return ''
    }.GetNewClosure()

    # Selected approve success; other job record untouched.
    $stApprove = New-ScopedPendingState -JobId $selJob -Token $selTok -JobSha $selSha -Offset 10
    Set-ApprovalJob -State $stApprove -JobId $selOther -Fields @{
        status         = 'PENDING_APPROVAL'
        job_sha256     = $otherSha
        approval_token = $otherTok
        expires_at     = (Get-Date).AddHours(1).ToString('o')
        used           = $false
        notified       = $true
    }
    $stApprove.tokens[$otherTok] = $selOther
    Reset-ScopedStateFile
    Save-ApprovalState -Path $scopeStatePath -State $stApprove
    $updApprove = @(New-CallbackUpdateObject -UpdateId 10 -Data ('a:' + $selTok) -CallbackId 'cba')
    $applyApprove = Invoke-SelectedApprovalReceiveBatch -State $stApprove -StatePath $scopeStatePath `
        -RepoRoot $Repo -SelectedJobId $selJob -ExpectedHash $selSha -Updates $updApprove `
        -ExpectedChatId '111' -AllowedUserId '' -Token 'dummy' -DoAnswer:$false -ResolveLiveSha $resolveLive
    $afterApprove = Read-ApprovalState -Path $scopeStatePath
    $apprStatus = [string](Get-JobProperty $afterApprove.jobs[$selJob] 'status')
    $otherStatus = [string](Get-JobProperty $afterApprove.jobs[$selOther] 'status')
    $otherUsed = [bool](Get-JobProperty $afterApprove.jobs[$selOther] 'used')
    if (-not $applyApprove.Ok -or $applyApprove.ApiCalls -ne 0 -or $apprStatus -ne 'APPROVED' `
            -or $otherStatus -ne 'PENDING_APPROVAL' -or $otherUsed `
            -or [int64]$afterApprove.telegram_offset -ne 11) {
        Write-ApprLine 'VAL_SCOPE_APPROVE=FAIL'; $fail++
    }
    else { Write-ApprLine 'VAL_SCOPE_APPROVE=PASS' }

    # Selected reject success
    $stReject = New-ScopedPendingState -JobId $selJob -Token $selTok -JobSha $selSha -Offset 20
    Reset-ScopedStateFile
    Save-ApprovalState -Path $scopeStatePath -State $stReject
    $updReject = @(New-CallbackUpdateObject -UpdateId 20 -Data ('r:' + $selTok) -CallbackId 'cbr')
    $applyReject = Invoke-SelectedApprovalReceiveBatch -State $stReject -StatePath $scopeStatePath `
        -RepoRoot $Repo -SelectedJobId $selJob -ExpectedHash $selSha -Updates $updReject `
        -ExpectedChatId '111' -AllowedUserId '' -Token 'dummy' -DoAnswer:$false -ResolveLiveSha $resolveLive
    $afterReject = Read-ApprovalState -Path $scopeStatePath
    $rejStatus = [string](Get-JobProperty $afterReject.jobs[$selJob] 'status')
    if (-not $applyReject.Ok -or $rejStatus -ne 'REJECTED' -or [int64]$afterReject.telegram_offset -ne 21) {
        Write-ApprLine 'VAL_SCOPE_REJECT=FAIL'; $fail++
    }
    else { Write-ApprLine 'VAL_SCOPE_REJECT=PASS' }

    # LocalValidation-only boundary spies (session Function: table). Always restored in finally.
    $script:LvBoundarySpy = @{
        SaveCount    = 0
        ApiJsonCount = 0
        ApiGetCount  = 0
        FixtureRoot  = $Repo
        OrigSave     = ${function:Save-ApprovalState}
        OrigApiJson  = ${function:Invoke-TelegramApiJson}
        OrigApiGet   = ${function:Invoke-TelegramApiGet}
        Installed    = $false
    }
    try {
        # NOTE: do not use GetNewClosure() here — in Windows PowerShell 5.1 it breaks
        # named -Path/-State binding on Set-Item Function: replacements, leaving $Path
        # empty and causing [IO.Path]::GetFullPath to throw (invalid path form).
        # $script:LvBoundarySpy is already script-scoped; closure capture is unnecessary.
        Set-Item -Path 'Function:Save-ApprovalState' -Value {
            param([string]$Path, [hashtable]$State)
            $rootFull = [IO.Path]::GetFullPath([string]$script:LvBoundarySpy.FixtureRoot)
            $pathFull = [IO.Path]::GetFullPath($Path)
            if (-not $pathFull.StartsWith($rootFull, [StringComparison]::OrdinalIgnoreCase)) {
                throw 'LV_SAVE_SPY_PATH_OUTSIDE_FIXTURE'
            }
            $script:LvBoundarySpy.SaveCount++
            & $script:LvBoundarySpy.OrigSave -Path $Path -State $State
        }
        Set-Item -Path 'Function:Invoke-TelegramApiJson' -Value {
            param(
                [string]$Token,
                [string]$Method,
                [hashtable]$Payload,
                [int]$TimeoutMs = 35000
            )
            $script:LvBoundarySpy.ApiJsonCount++
            return @{ ok = $true; result = @{}; __lv_mock = $true; method = $Method }
        }
        Set-Item -Path 'Function:Invoke-TelegramApiGet' -Value {
            param(
                [string]$Token,
                [string]$Method,
                [hashtable]$Query,
                [int]$TimeoutMs = 35000
            )
            $script:LvBoundarySpy.ApiGetCount++
            return @{ ok = $true; result = @(); __lv_mock = $true; method = $Method }
        }
        $script:LvBoundarySpy.Installed = $true

    function Assert-MixedBatchBlocked {
        param(
            [string]$Label,
            [hashtable]$State,
            $Updates,
            [string]$Reason
        )
        $off = [int64]$State.telegram_offset
        Reset-ScopedStateFile
        Save-ApprovalState -Path $scopeStatePath -State $State
        # Freeze before snapshot from disk — do not reuse mutable refs after processing.
        $before = Read-ApprovalState -Path $scopeStatePath
        $beforeCanon = Get-LvApprovalStateCanonical -State $before
        $mem = Read-ApprovalState -Path $scopeStatePath
        $batch = Test-SelectedApprovalReceiveBatch -State $mem -Updates $Updates `
            -SelectedJobId $selJob -SavedOffset $off
        # Zero spies after fixture setup Save; measure only the blocked apply path.
        $script:LvBoundarySpy.SaveCount = 0
        $script:LvBoundarySpy.ApiJsonCount = 0
        $script:LvBoundarySpy.ApiGetCount = 0
        $apply = Invoke-SelectedApprovalReceiveBatch -State $mem -StatePath $scopeStatePath `
            -RepoRoot $Repo -SelectedJobId $selJob -ExpectedHash $selSha -Updates $Updates `
            -ExpectedChatId '111' -AllowedUserId '' -Token 'dummy' -DoAnswer:$false -ResolveLiveSha $resolveLive
        $after = Read-ApprovalState -Path $scopeStatePath
        $afterCanon = Get-LvApprovalStateCanonical -State $after
        $fullEqual = ($beforeCanon -ceq $afterCanon)
        $saveCalls = [int]$script:LvBoundarySpy.SaveCount
        $apiJsonCalls = [int]$script:LvBoundarySpy.ApiJsonCount
        $apiGetCalls = [int]$script:LvBoundarySpy.ApiGetCount
        if ($batch.Ok -or $batch.Reason -ne $Reason -or $apply.Ok `
                -or -not $fullEqual `
                -or [int64]$after.telegram_offset -ne $off `
                -or $saveCalls -ne 0 -or $apiJsonCalls -ne 0 -or $apiGetCalls -ne 0) {
            Write-ApprLine ("{0}=FAIL" -f $Label)
            return 1
        }
        Write-ApprLine ("{0}=PASS" -f $Label)
        return 0
    }

    $stMix = New-ScopedPendingState -JobId $selJob -Token $selTok -JobSha $selSha -Offset 30 -MessageId '301'
    Set-ApprovalJob -State $stMix -JobId $selOther -Fields @{
        status             = 'PENDING_APPROVAL'
        job_sha256         = $otherSha
        approval_token     = $otherTok
        expires_at         = (Get-Date).AddHours(1).ToString('o')
        used               = $false
        message_id         = '302'
        telegram_messages  = @(
            @{ message_id = '302'; token = $otherTok; cleared = $false; note = 'active' }
        )
    }
    $stMix.tokens[$otherTok] = $selOther
    $mixTargetFirst = @(
        (New-CallbackUpdateObject -UpdateId 30 -Data ('a:' + $selTok) -CallbackId 'm1'),
        (New-CallbackUpdateObject -UpdateId 31 -Data ('a:' + $otherTok) -CallbackId 'm2')
    )
    $fail += Assert-MixedBatchBlocked -Label 'VAL_SCOPE_MIXED_TARGET_FIRST' -State $stMix `
        -Updates $mixTargetFirst -Reason 'BATCH_OTHER_JOB'

    $stMix2 = New-ScopedPendingState -JobId $selJob -Token $selTok -JobSha $selSha -Offset 40 -MessageId '401'
    Set-ApprovalJob -State $stMix2 -JobId $selOther -Fields @{
        status             = 'PENDING_APPROVAL'
        job_sha256         = $otherSha
        approval_token     = $otherTok
        expires_at         = (Get-Date).AddHours(1).ToString('o')
        used               = $false
        message_id         = '402'
        telegram_messages  = @(
            @{ message_id = '402'; token = $otherTok; cleared = $false; note = 'active' }
        )
    }
    $stMix2.tokens[$otherTok] = $selOther
    $mixTargetLast = @(
        (New-CallbackUpdateObject -UpdateId 40 -Data ('a:' + $otherTok) -CallbackId 'm3'),
        (New-CallbackUpdateObject -UpdateId 41 -Data ('a:' + $selTok) -CallbackId 'm4')
    )
    $fail += Assert-MixedBatchBlocked -Label 'VAL_SCOPE_MIXED_TARGET_LAST' -State $stMix2 `
        -Updates $mixTargetLast -Reason 'BATCH_OTHER_JOB'

    $stUnk = New-ScopedPendingState -JobId $selJob -Token $selTok -JobSha $selSha -Offset 50
    $unkBatch = @(
        (New-CallbackUpdateObject -UpdateId 50 -Data 'a:0000000000000000' -CallbackId 'u1')
    )
    $fail += Assert-MixedBatchBlocked -Label 'VAL_SCOPE_UNKNOWN_TOKEN' -State $stUnk `
        -Updates $unkBatch -Reason 'BATCH_UNKNOWN_TOKEN'

    $stMal = New-ScopedPendingState -JobId $selJob -Token $selTok -JobSha $selSha -Offset 60
    $malBatch = @(
        (New-CallbackUpdateObject -UpdateId 60 -Data 'execute_all' -CallbackId 'mal1')
    )
    $fail += Assert-MixedBatchBlocked -Label 'VAL_SCOPE_MALFORMED' -State $stMal `
        -Updates $malBatch -Reason 'BATCH_MALFORMED_CALLBACK'

    $stOrder = New-ScopedPendingState -JobId $selJob -Token $selTok -JobSha $selSha -Offset 70
    $orderBatch = @(
        (New-CallbackUpdateObject -UpdateId 71 -Data ('a:' + $selTok) -CallbackId 'o1'),
        (New-CallbackUpdateObject -UpdateId 70 -Data ('a:' + $selTok) -CallbackId 'o2')
    )
    $fail += Assert-MixedBatchBlocked -Label 'VAL_SCOPE_UPDATE_ORDER' -State $stOrder `
        -Updates $orderBatch -Reason 'BATCH_UPDATE_ID_ORDER'

    $stBelow = New-ScopedPendingState -JobId $selJob -Token $selTok -JobSha $selSha -Offset 80
    $belowBatch = @(
        (New-CallbackUpdateObject -UpdateId 79 -Data ('a:' + $selTok) -CallbackId 'b1')
    )
    $fail += Assert-MixedBatchBlocked -Label 'VAL_SCOPE_UPDATE_BELOW' -State $stBelow `
        -Updates $belowBatch -Reason 'BATCH_UPDATE_ID_BELOW_OFFSET'

    $stNonCb = New-ScopedPendingState -JobId $selJob -Token $selTok -JobSha $selSha -Offset 90
    $nonCb = @([pscustomobject]@{ update_id = 90; message = [pscustomobject]@{ text = 'hi' } })
    Reset-ScopedStateFile
    Save-ApprovalState -Path $scopeStatePath -State $stNonCb
    $applyNonCb = Invoke-SelectedApprovalReceiveBatch -State $stNonCb -StatePath $scopeStatePath `
        -RepoRoot $Repo -SelectedJobId $selJob -ExpectedHash $selSha -Updates $nonCb `
        -ExpectedChatId '111' -AllowedUserId '' -Token 'dummy' -DoAnswer:$false -ResolveLiveSha $resolveLive
    $afterNonCb = Read-ApprovalState -Path $scopeStatePath
    $nonCbStatus = [string](Get-JobProperty $afterNonCb.jobs[$selJob] 'status')
    if (-not $applyNonCb.Ok -or -not $applyNonCb.Saved -or [int]$applyNonCb.SkippedNonCallback -ne 1 `
            -or $applyNonCb.ApiCalls -ne 0 -or $nonCbStatus -ne 'PENDING_APPROVAL' `
            -or [int64]$afterNonCb.telegram_offset -ne 91) {
        Write-ApprLine 'VAL_SCOPE_NON_CALLBACK=FAIL'; $fail++
    }
    else { Write-ApprLine 'VAL_SCOPE_NON_CALLBACK=PASS' }

    $stMsgThen = New-ScopedPendingState -JobId $selJob -Token $selTok -JobSha $selSha -Offset 200
    $msgThen = @(
        [pscustomobject]@{ update_id = 200; message = [pscustomobject]@{ text = 'hello' } },
        (New-CallbackUpdateObject -UpdateId 201 -Data ('a:' + $selTok) -CallbackId 'msgthen')
    )
    Reset-ScopedStateFile
    Save-ApprovalState -Path $scopeStatePath -State $stMsgThen
    $applyMsgThen = Invoke-SelectedApprovalReceiveBatch -State $stMsgThen -StatePath $scopeStatePath `
        -RepoRoot $Repo -SelectedJobId $selJob -ExpectedHash $selSha -Updates $msgThen `
        -ExpectedChatId '111' -AllowedUserId '' -Token 'dummy' -DoAnswer:$false -ResolveLiveSha $resolveLive
    $afterMsgThen = Read-ApprovalState -Path $scopeStatePath
    $msgThenStatus = [string](Get-JobProperty $afterMsgThen.jobs[$selJob] 'status')
    if (-not $applyMsgThen.Ok -or -not $applyMsgThen.Saved -or [int]$applyMsgThen.SkippedNonCallback -ne 1 `
            -or $applyMsgThen.ApiCalls -ne 0 -or $msgThenStatus -ne 'APPROVED' `
            -or [int64]$afterMsgThen.telegram_offset -ne 202) {
        Write-ApprLine 'VAL_SCOPE_MESSAGE_THEN_APPROVE=FAIL'; $fail++
    }
    else { Write-ApprLine 'VAL_SCOPE_MESSAGE_THEN_APPROVE=PASS' }

    # Existing identity / expiry / replay gates still apply after scope pass.
    $stId = New-ScopedPendingState -JobId $selJob -Token $selTok -JobSha $selSha -Offset 100
    Reset-ScopedStateFile
    Save-ApprovalState -Path $scopeStatePath -State $stId
    $updId = @(New-CallbackUpdateObject -UpdateId 100 -Data ('a:' + $selTok) -ChatId '999' -CallbackId 'id1')
    $applyId = Invoke-SelectedApprovalReceiveBatch -State $stId -StatePath $scopeStatePath `
        -RepoRoot $Repo -SelectedJobId $selJob -ExpectedHash $selSha -Updates $updId `
        -ExpectedChatId '111' -AllowedUserId '' -Token 'dummy' -DoAnswer:$false -ResolveLiveSha $resolveLive
    $afterId = Read-ApprovalState -Path $scopeStatePath
    # Batch is selected-valid; Process-ApprovalDecision rejects identity without approving.
    if (-not $applyId.Ok `
            -or [string](Get-JobProperty $afterId.jobs[$selJob] 'status') -eq 'APPROVED' `
            -or [bool](Get-JobProperty $afterId.jobs[$selJob] 'used')) {
        Write-ApprLine 'VAL_SCOPE_IDENTITY_GATE=FAIL'; $fail++
    }
    else { Write-ApprLine 'VAL_SCOPE_IDENTITY_GATE=PASS' }

    $stExp = New-ScopedPendingState -JobId $selJob -Token $selTok -JobSha $selSha -Offset 110
    Set-ApprovalJob -State $stExp -JobId $selJob -Fields @{
        status         = 'PENDING_APPROVAL'
        job_sha256     = $selSha
        approval_token = $selTok
        expires_at     = (Get-Date).AddHours(-1).ToString('o')
        used           = $false
    }
    Reset-ScopedStateFile
    Save-ApprovalState -Path $scopeStatePath -State $stExp
    $updExp = @(New-CallbackUpdateObject -UpdateId 110 -Data ('a:' + $selTok) -CallbackId 'exp1')
    $applyExp = Invoke-SelectedApprovalReceiveBatch -State $stExp -StatePath $scopeStatePath `
        -RepoRoot $Repo -SelectedJobId $selJob -ExpectedHash $selSha -Updates $updExp `
        -ExpectedChatId '111' -AllowedUserId '' -Token 'dummy' -DoAnswer:$false -ResolveLiveSha $resolveLive
    $afterExp = Read-ApprovalState -Path $scopeStatePath
    if (-not $applyExp.Ok -or [string](Get-JobProperty $afterExp.jobs[$selJob] 'reason') -ne 'EXPIRED') {
        Write-ApprLine 'VAL_SCOPE_EXPIRED_GATE=FAIL'; $fail++
    }
    else { Write-ApprLine 'VAL_SCOPE_EXPIRED_GATE=PASS' }

    $stReplay = New-ScopedPendingState -JobId $selJob -Token $selTok -JobSha $selSha -Offset 120
    Reset-ScopedStateFile
    Save-ApprovalState -Path $scopeStatePath -State $stReplay
    $updReplay = @(New-CallbackUpdateObject -UpdateId 120 -Data ('a:' + $selTok) -CallbackId 'rp1')
    $null = Invoke-SelectedApprovalReceiveBatch -State $stReplay -StatePath $scopeStatePath `
        -RepoRoot $Repo -SelectedJobId $selJob -ExpectedHash $selSha -Updates $updReplay `
        -ExpectedChatId '111' -AllowedUserId '' -Token 'dummy' -DoAnswer:$false -ResolveLiveSha $resolveLive
    $stReplay2 = Read-ApprovalState -Path $scopeStatePath
    $updReplay2 = @(New-CallbackUpdateObject -UpdateId 121 -Data ('a:' + $selTok) -CallbackId 'rp2')
    $applyReplay = Invoke-SelectedApprovalReceiveBatch -State $stReplay2 -StatePath $scopeStatePath `
        -RepoRoot $Repo -SelectedJobId $selJob -ExpectedHash $selSha -Updates $updReplay2 `
        -ExpectedChatId '111' -AllowedUserId '' -Token 'dummy' -DoAnswer:$false -ResolveLiveSha $resolveLive
    $afterReplay = Read-ApprovalState -Path $scopeStatePath
    if (-not $applyReplay.Ok -or [string](Get-JobProperty $afterReplay.jobs[$selJob] 'status') -ne 'APPROVED') {
        Write-ApprLine 'VAL_SCOPE_REPLAY_GATE=FAIL'; $fail++
    }
    else { Write-ApprLine 'VAL_SCOPE_REPLAY_GATE=PASS' }

    # Token reissue on disk between pre-check memory and apply re-read → no approve / no offset if batch2 fails.
    $stTok = New-ScopedPendingState -JobId $selJob -Token $selTok -JobSha $selSha -Offset 130
    Reset-ScopedStateFile
    Save-ApprovalState -Path $scopeStatePath -State $stTok
    $memTok = Read-ApprovalState -Path $scopeStatePath
    $freshTok = '1111222233334444'
    $diskTok = New-ScopedPendingState -JobId $selJob -Token $freshTok -JobSha $selSha -Offset 130
    # ForceResend-style replace: delete then write so merge cannot keep the old token binding only.
    Reset-ScopedStateFile
    Save-ApprovalState -Path $scopeStatePath -State $diskTok
    $updTok = @(New-CallbackUpdateObject -UpdateId 130 -Data ('a:' + $selTok) -CallbackId 'tok1')
    $applyTok = Invoke-SelectedApprovalReceiveBatch -State $memTok -StatePath $scopeStatePath `
        -RepoRoot $Repo -SelectedJobId $selJob -ExpectedHash $selSha -Updates $updTok `
        -ExpectedChatId '111' -AllowedUserId '' -Token 'dummy' -DoAnswer:$false -ResolveLiveSha $resolveLive
    $afterTok = Read-ApprovalState -Path $scopeStatePath
    if ($applyTok.Ok -or $applyTok.Reason -ne 'BATCH_UNKNOWN_TOKEN' -or $applyTok.Saved `
            -or [int64]$afterTok.telegram_offset -ne 130 `
            -or [string](Get-JobProperty $afterTok.jobs[$selJob] 'approval_token') -ne $freshTok `
            -or [string](Get-JobProperty $afterTok.jobs[$selJob] 'status') -ne 'PENDING_APPROVAL') {
        Write-ApprLine 'VAL_SCOPE_TOKEN_REISSUE=FAIL'; $fail++
    }
    else { Write-ApprLine 'VAL_SCOPE_TOKEN_REISSUE=PASS' }

    # Live Job bytes change before apply → block, no state/offset mutation.
    $stLiveCh = New-ScopedPendingState -JobId $selJob -Token $selTok -JobSha $selSha -Offset 140
    Reset-ScopedStateFile
    Save-ApprovalState -Path $scopeStatePath -State $stLiveCh
    [System.IO.File]::WriteAllText($selPath, ($selBody + "`nchanged"), (New-Object System.Text.UTF8Encoding $false))
    $updLiveCh = @(New-CallbackUpdateObject -UpdateId 140 -Data ('a:' + $selTok) -CallbackId 'lc1')
    $applyLiveCh = Invoke-SelectedApprovalReceiveBatch -State $stLiveCh -StatePath $scopeStatePath `
        -RepoRoot $Repo -SelectedJobId $selJob -ExpectedHash $selSha -Updates $updLiveCh `
        -ExpectedChatId '111' -AllowedUserId '' -Token 'dummy' -DoAnswer:$false -ResolveLiveSha $resolveLive
    $afterLiveCh = Read-ApprovalState -Path $scopeStatePath
    if ($applyLiveCh.Ok -or $applyLiveCh.Reason -ne 'LIVE_JOB_HASH_MISMATCH' -or $applyLiveCh.Saved `
            -or [int64]$afterLiveCh.telegram_offset -ne 140 `
            -or [string](Get-JobProperty $afterLiveCh.jobs[$selJob] 'status') -ne 'PENDING_APPROVAL') {
        Write-ApprLine 'VAL_SCOPE_LIVE_JOB_CHANGED=FAIL'; $fail++
    }
    else { Write-ApprLine 'VAL_SCOPE_LIVE_JOB_CHANGED=PASS' }
    # Restore fixture body for cleanliness
    [System.IO.File]::WriteAllText($selPath, $selBody, (New-Object System.Text.UTF8Encoding $false))

    # Comparator sensitivity (explicit expected false/true — not swallowed failures).
    $sensBase = New-ScopedPendingState -JobId $selJob -Token $selTok -JobSha $selSha -Offset 150 -MessageId '501'
    Set-ApprovalJob -State $sensBase -JobId $selOther -Fields @{
        status            = 'PENDING_APPROVAL'
        job_sha256        = $otherSha
        approval_token    = $otherTok
        expires_at        = (Get-Date).AddHours(1).ToString('o')
        used              = $false
        message_id        = '502'
        telegram_messages = @(
            @{ message_id = '502'; token = $otherTok; cleared = $false; note = 'active' },
            @{ message_id = '503'; token = $otherTok; cleared = $true; note = 'old' }
        )
    }
    $sensBase.tokens[$otherTok] = $selOther
    Reset-ScopedStateFile
    Save-ApprovalState -Path $scopeStatePath -State $sensBase
    $sensA = Read-ApprovalState -Path $scopeStatePath
    $sensB = Read-ApprovalState -Path $scopeStatePath
    if (-not (Test-LvApprovalStateCanonicalEqual -Before $sensA -After $sensB)) {
        Write-ApprLine 'VAL_SCOPE_CMP_IDENTICAL=FAIL'; $fail++
    }
    else { Write-ApprLine 'VAL_SCOPE_CMP_IDENTICAL=PASS' }

    # Property-order-only difference on tokens/jobs must still compare equal.
    $sensOrder = New-EmptyApprovalState
    $sensOrder.telegram_offset = [int64]$sensA.telegram_offset
    $sensOrder.version = $sensA.version
    foreach ($jk in @($sensA.jobs.Keys | Sort-Object -Descending)) {
        $sensOrder.jobs[$jk] = $sensA.jobs[$jk]
    }
    foreach ($tk in @($sensA.tokens.Keys | Sort-Object -Descending)) {
        $sensOrder.tokens[$tk] = $sensA.tokens[$tk]
    }
    if (-not (Test-LvApprovalStateCanonicalEqual -Before $sensA -After $sensOrder)) {
        Write-ApprLine 'VAL_SCOPE_CMP_PROP_ORDER=FAIL'; $fail++
    }
    else { Write-ApprLine 'VAL_SCOPE_CMP_PROP_ORDER=PASS' }

    $sensOtherJob = Read-ApprovalState -Path $scopeStatePath
    Set-ApprovalJob -State $sensOtherJob -JobId $selOther -Fields @{
        status = 'APPROVED'
    }
    if (Test-LvApprovalStateCanonicalEqual -Before $sensA -After $sensOtherJob) {
        Write-ApprLine 'VAL_SCOPE_CMP_OTHER_JOB=FAIL'; $fail++
    }
    else { Write-ApprLine 'VAL_SCOPE_CMP_OTHER_JOB=PASS' }

    $sensTok = Read-ApprovalState -Path $scopeStatePath
    $sensTok.tokens[$otherTok] = 'TAMPERED-JOB'
    if (Test-LvApprovalStateCanonicalEqual -Before $sensA -After $sensTok) {
        Write-ApprLine 'VAL_SCOPE_CMP_TOKEN_MAP=FAIL'; $fail++
    }
    else { Write-ApprLine 'VAL_SCOPE_CMP_TOKEN_MAP=PASS' }

    $sensMsg = Read-ApprovalState -Path $scopeStatePath
    Set-ApprovalJob -State $sensMsg -JobId $selOther -Fields @{
        telegram_messages = @(
            @{ message_id = '503'; token = $otherTok; cleared = $true; note = 'old' },
            @{ message_id = '502'; token = $otherTok; cleared = $false; note = 'active' }
        )
    }
    if (Test-LvApprovalStateCanonicalEqual -Before $sensA -After $sensMsg) {
        Write-ApprLine 'VAL_SCOPE_CMP_MSG_ORDER=FAIL'; $fail++
    }
    else { Write-ApprLine 'VAL_SCOPE_CMP_MSG_ORDER=PASS' }

    $sensOff = Read-ApprovalState -Path $scopeStatePath
    $sensOff.telegram_offset = 999
    if (Test-LvApprovalStateCanonicalEqual -Before $sensA -After $sensOff) {
        Write-ApprLine 'VAL_SCOPE_CMP_OFFSET=FAIL'; $fail++
    }
    else { Write-ApprLine 'VAL_SCOPE_CMP_OFFSET=PASS' }

    $sensCase = Read-ApprovalState -Path $scopeStatePath
    Set-ApprovalJob -State $sensCase -JobId $selOther -Fields @{
        approval_token = $otherTok.ToUpperInvariant()
    }
    if (Test-LvApprovalStateCanonicalEqual -Before $sensA -After $sensCase) {
        Write-ApprLine 'VAL_SCOPE_CMP_CASE=FAIL'; $fail++
    }
    else { Write-ApprLine 'VAL_SCOPE_CMP_CASE=PASS' }

    $sensNull = Read-ApprovalState -Path $scopeStatePath
    Set-ApprovalJob -State $sensNull -JobId $selOther -Fields @{
        message_id = $null
    }
    if (Test-LvApprovalStateCanonicalEqual -Before $sensA -After $sensNull) {
        Write-ApprLine 'VAL_SCOPE_CMP_NULL=FAIL'; $fail++
    }
    else { Write-ApprLine 'VAL_SCOPE_CMP_NULL=PASS' }

    $sensDel = Read-ApprovalState -Path $scopeStatePath
    $null = $sensDel.tokens.Remove($otherTok)
    if (Test-LvApprovalStateCanonicalEqual -Before $sensA -After $sensDel) {
        Write-ApprLine 'VAL_SCOPE_CMP_KEY_DELETE=FAIL'; $fail++
    }
    else { Write-ApprLine 'VAL_SCOPE_CMP_KEY_DELETE=PASS' }

    # Spy sensitivity: real boundary calls must increment counters (not a hardcoded assignment).
    $script:LvBoundarySpy.SaveCount = 0
    $script:LvBoundarySpy.ApiJsonCount = 0
    $script:LvBoundarySpy.ApiGetCount = 0
    $spyProbePath = Join-Path $Repo '.pipeline-local\approval-gate-state.spy-probe.json'
    if (Test-Path -LiteralPath $spyProbePath) { Remove-Item -Force -LiteralPath $spyProbePath }
    Save-ApprovalState -Path $spyProbePath -State (New-EmptyApprovalState)
    if ([int]$script:LvBoundarySpy.SaveCount -ne 1) {
        Write-ApprLine 'VAL_SCOPE_SPY_SAVE_SENSITIVITY=FAIL'; $fail++
    }
    else { Write-ApprLine 'VAL_SCOPE_SPY_SAVE_SENSITIVITY=PASS' }
    Remove-Item -Force -LiteralPath $spyProbePath -ErrorAction SilentlyContinue

    $null = Invoke-TelegramApiJson -Token '0:lv' -Method 'answerCallbackQuery' -Payload @{
        callback_query_id = 'lv-spy'
        text              = 'probe'
    }
    if ([int]$script:LvBoundarySpy.ApiJsonCount -ne 1) {
        Write-ApprLine 'VAL_SCOPE_SPY_APIJSON_SENSITIVITY=FAIL'; $fail++
    }
    else { Write-ApprLine 'VAL_SCOPE_SPY_APIJSON_SENSITIVITY=PASS' }

    $null = Invoke-TelegramApiGet -Token '0:lv' -Method 'getUpdates' -Query @{ limit = '1' }
    if ([int]$script:LvBoundarySpy.ApiGetCount -ne 1) {
        Write-ApprLine 'VAL_SCOPE_SPY_APIGET_SENSITIVITY=FAIL'; $fail++
    }
    else { Write-ApprLine 'VAL_SCOPE_SPY_APIGET_SENSITIVITY=PASS' }

    } # end try (boundary spies)
    finally {
        if ($null -ne $script:LvBoundarySpy -and [bool]$script:LvBoundarySpy.Installed) {
            if ($null -ne $script:LvBoundarySpy.OrigSave) {
                Set-Item -Path 'Function:Save-ApprovalState' -Value $script:LvBoundarySpy.OrigSave
            }
            if ($null -ne $script:LvBoundarySpy.OrigApiJson) {
                Set-Item -Path 'Function:Invoke-TelegramApiJson' -Value $script:LvBoundarySpy.OrigApiJson
            }
            if ($null -ne $script:LvBoundarySpy.OrigApiGet) {
                Set-Item -Path 'Function:Invoke-TelegramApiGet' -Value $script:LvBoundarySpy.OrigApiGet
            }
            $script:LvBoundarySpy.Installed = $false
            Write-ApprLine 'VAL_SCOPE_SPY_RESTORED=PASS'
        }
    }

    Remove-Item -Force $scopeStatePath -ErrorAction SilentlyContinue
    Remove-Item -Force $selPath -ErrorAction SilentlyContinue
    Remove-Item -Force $otherPath -ErrorAction SilentlyContinue

    if ($fail -eq 0) {
        Write-ApprLine 'LOCAL_VALIDATION=PASS'
        return 0
    }
    Write-ApprLine ("LOCAL_VALIDATION=FAIL count={0}" -f $fail)
    return 1
}

function Process-CallbackUpdate {
    param(
        [hashtable]$State,
        $Update,
        [string]$ExpectedChatId,
        [string]$AllowedUserId,
        [string]$Token,
        [bool]$DoAnswer,
        [scriptblock]$ResolveLiveSha,
        [string]$RepoRoot = '',
        [string]$SelectedJobId = '',
        [switch]$BridgeDevEntryPublish
    )
    Import-ResidentPublicationReleaseParser
    if ($null -eq $Update.callback_query) { return $false }
    $cq = $Update.callback_query
    $data = [string]$cq.data
    $release = Parse-PublicationReleaseCallback -Data $data
    if ($release.Ok) {
        $chatIdRel = ''
        if ($cq.message -and $cq.message.chat) { $chatIdRel = [string]$cq.message.chat.id }
        $userIdRel = ''
        if ($cq.from) { $userIdRel = [string]$cq.from.id }
        $idRel = Test-TelegramIdentity -CallbackChatId $chatIdRel -CallbackUserId $userIdRel `
            -ExpectedChatId $ExpectedChatId -AllowedUserId $AllowedUserId
        if (-not $idRel.Ok) {
            if (-not [string]::IsNullOrWhiteSpace($RepoRoot) -and
                -not (Get-Command Find-PublicationReleaseOfferByToken -ErrorAction SilentlyContinue)) {
                $commonRel = Join-Path $here 'GitHubResidentDispatchCommon.ps1'
                if (Test-Path -LiteralPath $commonRel) { . $commonRel }
            }
            $jobRel = ''
            if (-not [string]::IsNullOrWhiteSpace($RepoRoot) -and
                (Get-Command Find-PublicationReleaseOfferByToken -ErrorAction SilentlyContinue)) {
                $offerRel = Find-PublicationReleaseOfferByToken -RepoRoot $RepoRoot -Action $release.Action -Token $release.Token
                if ($null -ne $offerRel) { $jobRel = [string]$offerRel.job_id }
            }
            Write-ResidentReleaseRefusal -RepoRoot $RepoRoot -JobId $jobRel -Action $release.Action -Reason $idRel.Reason
            Write-ApprLine ("RELEASE_NOT_HONORED reason={0}" -f $idRel.Reason)
            return $true
        }
        if ([string]::IsNullOrWhiteSpace($RepoRoot)) {
            Write-ApprLine 'RELEASE_NOT_HONORED reason=REPO_MISSING'
            return $true
        }
        if (-not (Get-Command Invoke-PublicationReleaseFromTelegram -ErrorAction SilentlyContinue)) {
            $finRel = Join-Path $here 'PipelineFinalizerCommon.ps1'
            $pubRel = Join-Path $here 'PublicationDecisionCommon.ps1'
            $dispRel = Join-Path $here 'GitHubResidentDispatchCommon.ps1'
            if (Test-Path -LiteralPath $finRel) { . $finRel }
            if (Test-Path -LiteralPath $pubRel) { . $pubRel }
            if (Test-Path -LiteralPath $dispRel) { . $dispRel }
        }
        if (-not (Get-Command Invoke-PublicationReleaseFromTelegram -ErrorAction SilentlyContinue)) {
            Write-ResidentReleaseRefusal -RepoRoot $RepoRoot -JobId '' -Action $release.Action -Reason 'HELPER_MISSING'
            Write-ApprLine 'RELEASE_NOT_HONORED reason=HELPER_MISSING'
            return $true
        }
        $relResult = Invoke-PublicationReleaseFromTelegram -RepoRoot $RepoRoot -Action $release.Action `
            -Token $release.Token -SelectedJobId $SelectedJobId
        Write-ApprLine ("RELEASE action={0} honored={1} reason={2} job_id={3}" -f `
                $release.Action, [bool]$relResult.Honored, [string]$relResult.Reason, [string]$relResult.JobId)
        return $true
    }
    $parsed = Parse-CallbackData -Data $data
    $chatId = ''
    if ($cq.message -and $cq.message.chat) { $chatId = [string]$cq.message.chat.id }
    $userId = ''
    if ($cq.from) { $userId = [string]$cq.from.id }

    $liveSha = ''
    $jobIdHint = ''
    if ($parsed.Ok -and $State.tokens.ContainsKey($parsed.Token)) {
        $jobIdHint = [string]$State.tokens[$parsed.Token]
        if ($ResolveLiveSha) {
            $liveSha = & $ResolveLiveSha $jobIdHint
        }
    }

    $result = $null
    if (-not $parsed.Ok) {
        $result = [pscustomobject]@{ Ok = $false; Status = 'APPROVAL_INVALID'; Reason = 'MALFORMED'; JobId = '' }
        Write-ApprLine ("CALLBACK_REJECT reason=MALFORMED")
    }
    else {
        $result = Process-ApprovalDecision -State $State -Action $parsed.Action -Token $parsed.Token `
            -ChatId $chatId -UserId $userId -ExpectedChatId $ExpectedChatId -AllowedUserId $AllowedUserId `
            -LiveJobSha256 $liveSha
        Write-ApprLine ("CALLBACK job_id={0} status={1} reason={2}" -f $result.JobId, $result.Status, $result.Reason)
    }

    if ($DoAnswer -and $cq.id) {
        $ansText = if ($result.Ok) {
            if ($result.Status -eq 'APPROVED') { 'Approved.' }
            elseif ($result.Status -eq 'REJECTED') { 'Rejected.' }
            else { 'Recorded.' }
        }
        else { ('Denied: ' + $result.Reason) }
        if ($ansText.Length -gt 180) { $ansText = $ansText.Substring(0, 180) }
        try {
            $null = Invoke-TelegramApiJson -Token $Token -Method 'answerCallbackQuery' -Payload @{
                callback_query_id = [string]$cq.id
                text              = $ansText
                show_alert        = $(-not $result.Ok)
            }
            Write-ApprLine 'ANSWER_CALLBACK=OK'
        }
        catch {
            Write-ApprLine 'ANSWER_CALLBACK=FAILED'
        }

        # Clear inline keyboard on terminal / settled callback outcomes when message is known.
        # UI edit failure must not revert approval state or weaken validation.
        $uxKind = ''
        if ($result.Status -eq 'APPROVED') { $uxKind = 'approved' }
        elseif ($result.Status -eq 'REJECTED') { $uxKind = 'rejected' }
        elseif ($result.Reason -eq 'EXPIRED') { $uxKind = 'expired' }
        elseif ($result.Reason -eq 'TOKEN_MISMATCH') { $uxKind = 'superseded' }
        elseif ($result.Status -eq 'JOB_CHANGED_AFTER_APPROVAL') { $uxKind = 'invalid' }
        elseif (-not $result.Ok -and $result.Reason -in @(
                'REPLAY', 'UNKNOWN_OR_STALE_TOKEN',
                'BAD_STATUS_APPROVED', 'BAD_STATUS_REJECTED',
                'BAD_STATUS_JOB_CHANGED_AFTER_APPROVAL', 'BAD_STATUS_APPROVAL_INVALID'
            )) {
            $uxKind = 'invalid'
        }

        if (-not [string]::IsNullOrWhiteSpace($uxKind) `
                -and $cq.message -and $cq.message.message_id -and -not [string]::IsNullOrWhiteSpace($chatId)) {
            $oldText = ''
            if ($cq.message.text) { $oldText = [string]$cq.message.text }
            $ux = Disable-TelegramApprovalMessageKeyboard -BotToken $Token -ChatId $chatId `
                -MessageId ([string]$cq.message.message_id) -JobId $result.JobId `
                -StatusKind $uxKind -OldText $oldText
            if ($ux.Ok) { Write-ApprLine 'EDIT_MESSAGE=OK' }
            else {
                Write-ApprLine ("EDIT_MESSAGE=FAILED reason={0}" -f $ux.Reason)
                Write-ApprLine 'EDIT_MESSAGE_NOTE=trusted_state_not_reverted'
            }
        }
    }

    # Connect Host-owned a:/r: to Telegram Dev Entry formal-publish bridge (never COMPLETED here).
    if ($BridgeDevEntryPublish -and $result.Ok -and -not [string]::IsNullOrWhiteSpace($RepoRoot) `
            -and (Get-Command Complete-TelegramDevEntryPublishApproval -ErrorAction SilentlyContinue) `
            -and (Get-Command Test-TelegramDevEntryJobId -ErrorAction SilentlyContinue) `
            -and (Test-TelegramDevEntryJobId ([string]$result.JobId))) {
        $devDecision = ''
        if ($result.Status -eq 'APPROVED') { $devDecision = 'APPROVE' }
        elseif ($result.Status -eq 'REJECTED') { $devDecision = 'REJECT' }
        if (-not [string]::IsNullOrWhiteSpace($devDecision)) {
            $bridged = Complete-TelegramDevEntryPublishApproval -RepoRoot $RepoRoot -JobId ([string]$result.JobId) `
                -Decision $devDecision -BotToken $Token
            Write-ApprLine ("DEV_ENTRY_PUBLISH_BRIDGE ok={0} status={1} reason={2}" -f `
                    [bool]$bridged.Ok, [string]$bridged.Status, [string]$bridged.Reason)
        }
    }
    return $true
}

# DISPATCH-086: do not `return` here. A return in a dot-sourced script leaves the
# caller's function, so the definitions above would not survive Import.
if (-not $FunctionsOnly) {
try {
    $repo = Get-RepoRoot -Hint $RepoRoot
    Write-ApprLine ("APPROVAL_RECV_REPO={0}" -f $repo)
    Write-ApprLine ("APPROVAL_RECV_MODE={0}" -f $(if ($LocalValidation) { 'LOCAL_VALIDATION' } else { $Mode }))

    if ($LocalValidation) {
        exit (Invoke-LocalValidationSuite -Repo $repo)
    }

    $selection = Resolve-ApprovalReceiveSelection -SingleJobId $SingleJobId `
        -ExpectedLiveContentHash $ExpectedLiveContentHash -Mode $Mode `
        -CurrentJobSha256 $CurrentJobSha256 -InjectCallbackJson $InjectCallbackJson
    if (-not $selection.Ok) {
        Write-ApprLine 'APPROVAL_RECV_RESULT=BLOCKED'
        Write-ApprLine ("REASON={0}" -f $selection.Reason)
        exit 3
    }
    if ($selection.Selected) {
        Write-ApprLine ("APPROVAL_RECV_SELECTED_JOB={0}" -f $selection.JobId)
        $preLive = Test-SelectedLiveJobHashMatch -RepoRoot $repo -JobId $selection.JobId `
            -ExpectedHash $selection.ExpectedHash
        if (-not $preLive.Ok) {
            Write-ApprLine 'APPROVAL_RECV_RESULT=BLOCKED'
            Write-ApprLine ("REASON={0}" -f $preLive.Reason)
            exit 3
        }
    }

    $statePath = Get-ApprovalStatePath -Repo $repo
    $state = Read-ApprovalState -Path $statePath

    $resolveSha = {
        param([string]$JobId)
        if (-not [string]::IsNullOrWhiteSpace($CurrentJobSha256)) { return $CurrentJobSha256 }
        # Must match Send / Test-JobTelegramAuthorization: working-tree inbox file SHA
        # (NOT git show origin/main: — CRLF/autocrlf and remote tip diverge from bind source).
        $live = Get-LiveJobInboxSha256 -RepoRoot $repo -JobId $JobId
        if ($live.Ok -and $live.Sha256 -match '^[a-fA-F0-9]{64}$') {
            return $live.Sha256
        }
        return ''
    }

    if (-not [string]::IsNullOrWhiteSpace($InjectCallbackJson)) {
        # Selected mode already rejected Inject via Resolve-ApprovalReceiveSelection.
        $raw = Get-Content -LiteralPath $InjectCallbackJson -Raw -Encoding UTF8
        $update = $raw | ConvertFrom-Json
        $expectedChat = '111'
        $allowedUser = ''
        $handled = Process-CallbackUpdate -State $state -Update $update `
            -ExpectedChatId $expectedChat -AllowedUserId $allowedUser -Token 'dummy' `
            -DoAnswer:$false -ResolveLiveSha $resolveSha
        Save-ApprovalState -Path $statePath -State $state
        Write-ApprLine ("INJECT_HANDLED={0}" -f $handled)
        exit 0
    }

    $botToken = Get-PipelineEnvValue -Name 'TELEGRAM_BOT_TOKEN'
    $expectedChat = Get-PipelineEnvValue -Name 'TELEGRAM_CHAT_ID'
    $allowedUser = Get-PipelineEnvValue -Name 'TELEGRAM_ALLOWED_USER_ID'
    if ([string]::IsNullOrWhiteSpace($botToken) -or [string]::IsNullOrWhiteSpace($expectedChat)) {
        Write-ApprLine 'APPROVAL_RECV_RESULT=FAILED'
        Write-ApprLine 'REASON=TELEGRAM_ENV_MISSING'
        exit 2
    }

    if ($EnableDevEntry -and [string]::IsNullOrWhiteSpace($allowedUser)) {
        Write-ApprLine 'APPROVAL_RECV_RESULT=FAILED'
        Write-ApprLine 'REASON=DEV_ENTRY_ALLOWED_USER_REQUIRED'
        exit 2
    }

    if ($EnableDevEntry -and $selection.Selected) {
        Write-ApprLine 'APPROVAL_RECV_RESULT=FAILED'
        Write-ApprLine 'REASON=DEV_ENTRY_INCOMPATIBLE_WITH_SELECTED_MODE'
        exit 2
    }

    $loop = ($Mode -eq 'Watch')
    do {
        $offset = [int64]$state.telegram_offset
        $allowedUpdates = if ($EnableDevEntry) { '["callback_query","message"]' } else { '["callback_query"]' }
        $query = @{
            timeout         = [string]$LongPollSeconds
            limit           = '50'
            allowed_updates = $allowedUpdates
        }
        if ($offset -gt 0) { $query['offset'] = [string]$offset }

        $resp = $null
        try {
            $timeoutMs = 10000 + ([Math]::Max(0, $LongPollSeconds) * 1000)
            $resp = Invoke-TelegramApiGet -Token $botToken -Method 'getUpdates' -Query $query -TimeoutMs $timeoutMs
        }
        catch {
            Write-ApprLine 'APPROVAL_RECV_RESULT=FAILED'
            Write-ApprLine 'REASON=TELEGRAM_HTTP_ERROR'
            if (-not $loop) { exit 2 }
            Start-Sleep -Seconds $IntervalSeconds
            continue
        }

        if (-not $resp -or $resp.ok -ne $true) {
            Write-ApprLine 'APPROVAL_RECV_RESULT=FAILED'
            Write-ApprLine 'REASON=TELEGRAM_API_NOT_OK'
            if (-not $loop) { exit 2 }
            Start-Sleep -Seconds $IntervalSeconds
            continue
        }

        # Re-read trusted state after long-poll returns so ForceResend during the
        # wait is visible before callback processing / save (merge still fail-closed).
        $polledOffset = [int64]$state.telegram_offset
        $state = Read-ApprovalState -Path $statePath

        if ($selection.Selected) {
            # Selected mode uses disk offset only — never bump offset before batch validation,
            # and never ack a rejected mixed/foreign batch. Callback-only fail-closed unchanged.
            $apply = Invoke-SelectedApprovalReceiveBatch -State $state -StatePath $statePath `
                -RepoRoot $repo -SelectedJobId $selection.JobId -ExpectedHash $selection.ExpectedHash `
                -Updates @($resp.result) -ExpectedChatId $expectedChat -AllowedUserId $allowedUser `
                -Token $botToken -DoAnswer:(-not $SkipAnswerCallback) -ResolveLiveSha $resolveSha
            if (-not $apply.Ok) {
                Write-ApprLine 'APPROVAL_RECV_RESULT=BLOCKED'
                Write-ApprLine ("REASON={0}" -f $apply.Reason)
                Write-ApprLine 'APPROVAL_RECV_SKIPPED_NON_CALLBACK=0'
                Write-ApprLine 'SELECTED_BATCH_NOTE=mixed_or_invalid_batch_stops_without_offset_or_state_mutation'
                exit 3
            }
            $state = Read-ApprovalState -Path $statePath
            Write-ApprLine ("UPDATES_PROCESSED={0}" -f @($resp.result).Count)
            Write-ApprLine ("APPROVAL_RECV_SKIPPED_NON_CALLBACK={0}" -f [int]$apply.SkippedNonCallback)
            Write-ApprLine 'APPROVAL_RECV_RESULT=OK'
        }
        else {
            if ($polledOffset -gt [int64]$state.telegram_offset) {
                $state.telegram_offset = $polledOffset
            }
            $count = 0
            $baseCommit = ''
            try {
                $baseCommit = ((& git @('-C', $repo, 'rev-parse', 'HEAD') 2>$null) | Out-String).Trim()
            }
            catch { $baseCommit = '' }
            foreach ($u in @($resp.result)) {
                $count++
                $uid = [int64]$u.update_id
                $routedDev = $false
                if ($EnableDevEntry) {
                    $route = Invoke-TelegramDevEntryRouteUpdate -RepoRoot $repo -Update $u `
                        -ExpectedChatId $expectedChat -AllowedUserId $allowedUser -BotToken $botToken `
                        -BaseCommit $baseCommit
                    if ([bool]$route.IsDev) {
                        $routedDev = $true
                        if ([bool]$route.Advanced) {
                            if ($uid + 1 -gt $state.telegram_offset) { $state.telegram_offset = $uid + 1 }
                        }
                        # IsDev + not Advanced should not happen for durable path; do not advance.
                    }
                }
                if (-not $routedDev) {
                    if ($uid + 1 -gt $state.telegram_offset) { $state.telegram_offset = $uid + 1 }
                    $null = Process-CallbackUpdate -State $state -Update $u `
                        -ExpectedChatId $expectedChat -AllowedUserId $allowedUser -Token $botToken `
                        -DoAnswer:(-not $SkipAnswerCallback) -ResolveLiveSha $resolveSha `
                        -RepoRoot $repo -BridgeDevEntryPublish:$EnableDevEntry
                }
            }
            Save-ApprovalState -Path $statePath -State $state
            Write-ApprLine ("UPDATES_PROCESSED={0}" -f $count)
            Write-ApprLine ("DEV_ENTRY_ENABLED={0}" -f [bool]$EnableDevEntry)
            Write-ApprLine 'APPROVAL_RECV_RESULT=OK'
        }

        if ($loop) { Start-Sleep -Seconds $IntervalSeconds }
    } while ($loop)

    exit 0
}
catch {
    Write-ApprLine 'APPROVAL_RECV_RESULT=FAILED'
    Write-ApprLine 'REASON=SCRIPT_ERROR'
    Write-ApprLine ("DETAIL={0}" -f $_.Exception.Message)
    exit 1
}
finally {
    $botToken = $null
}
}
