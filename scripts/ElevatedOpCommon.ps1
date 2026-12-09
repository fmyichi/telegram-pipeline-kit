<#
.SYNOPSIS
  Shared Elevated-Op Approval helpers (dot-source only).
.DESCRIPTION
  Separate from Job Approval Gate. Telegram free text is never shell/code.
  PoC schema: ECHO_FIXTURE only.
#>

Set-StrictMode -Version Latest

function Get-ElevatedOpStatePath([string]$Repo) {
    return (Join-Path $Repo '.pipeline-local\elevated-op-approvals.json')
}

function Get-ElevatedOpLockPath([string]$Repo) {
    return (Join-Path $Repo '.pipeline-local\elevated-op-approvals.lock')
}

function Get-ElevatedOpResultPath([string]$Repo) {
    return (Join-Path $Repo '.pipeline-local\elevated-op-echo-result.json')
}

function New-EmptyElevatedOpState {
    return @{
        version         = 1
        telegram_offset = [int64]0
        tokens          = @{}
        requests        = @{}
    }
}

function ConvertTo-StringHashtable($Obj) {
    $h = @{}
    if ($null -eq $Obj) { return $h }
    if ($Obj -is [hashtable]) {
        foreach ($k in $Obj.Keys) { $h[[string]$k] = $Obj[$k] }
        return $h
    }
    foreach ($p in $Obj.PSObject.Properties) { $h[[string]$p.Name] = $p.Value }
    return $h
}

function Read-ElevatedOpState([string]$Path) {
    if (-not (Test-Path -LiteralPath $Path)) { return (New-EmptyElevatedOpState) }
    $raw = Get-Content -LiteralPath $Path -Raw -Encoding UTF8
    if ([string]::IsNullOrWhiteSpace($raw)) { return (New-EmptyElevatedOpState) }
    $obj = $raw | ConvertFrom-Json
    $requests = @{}
    if ($null -ne $obj.requests) {
        foreach ($p in $obj.requests.PSObject.Properties) {
            $requests[$p.Name] = (ConvertTo-StringHashtable $p.Value)
        }
    }
    $tokens = @{}
    if ($null -ne $obj.tokens) {
        foreach ($p in $obj.tokens.PSObject.Properties) { $tokens[$p.Name] = [string]$p.Value }
    }
    $offset = [int64]0
    if ($null -ne $obj.telegram_offset) { $offset = [int64]$obj.telegram_offset }
    return @{
        version         = 1
        telegram_offset = $offset
        tokens          = $tokens
        requests        = $requests
    }
}

function Save-ElevatedOpState([string]$Path, [hashtable]$State) {
    $dir = Split-Path -Parent $Path
    if (-not (Test-Path -LiteralPath $dir)) {
        New-Item -ItemType Directory -Force -Path $dir | Out-Null
    }
    $reqOut = [ordered]@{}
    foreach ($k in ($State.requests.Keys | Sort-Object)) {
        $r = ConvertTo-StringHashtable $State.requests[$k]
        $ord = [ordered]@{}
        foreach ($rk in ($r.Keys | Sort-Object)) { $ord[$rk] = $r[$rk] }
        $reqOut[$k] = $ord
    }
    $tokOut = [ordered]@{}
    foreach ($k in ($State.tokens.Keys | Sort-Object)) { $tokOut[$k] = $State.tokens[$k] }
    $payload = [ordered]@{
        version         = 1
        telegram_offset = [int64]$State.telegram_offset
        tokens          = $tokOut
        requests        = $reqOut
    }
    $json = $payload | ConvertTo-Json -Depth 12
    $utf8 = New-Object System.Text.UTF8Encoding $true
    [System.IO.File]::WriteAllText($Path, $json + "`n", $utf8)
}

function Get-EopProperty($Obj, [string]$Name) {
    if ($null -eq $Obj) { return $null }
    if ($Obj -is [hashtable]) {
        if ($Obj.ContainsKey($Name)) { return $Obj[$Name] }
        return $null
    }
    $p = $Obj.PSObject.Properties[$Name]
    if ($null -eq $p) { return $null }
    return $p.Value
}

function Set-ElevatedOpRequest {
    param([hashtable]$State, [string]$RequestId, [hashtable]$Fields)
    $existing = @{}
    if ($State.requests.ContainsKey($RequestId)) {
        $existing = ConvertTo-StringHashtable $State.requests[$RequestId]
    }
    foreach ($k in $Fields.Keys) { $existing[$k] = $Fields[$k] }
    $existing['updated_at'] = (Get-Date).ToString('o')
    $State.requests[$RequestId] = $existing
}

function New-ElevatedOpToken {
    $bytes = New-Object byte[] 8
    $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
    try {
        $rng.GetBytes($bytes)
    }
    finally { $rng.Dispose() }
    $sb = New-Object System.Text.StringBuilder
    foreach ($b in $bytes) { [void]$sb.AppendFormat('{0:x2}', $b) }
    return $sb.ToString()
}

function New-ElevatedOpRequestId {
    return ('eop_' + (New-ElevatedOpToken))
}

function Get-SafeMachineLabel {
    $name = $env:COMPUTERNAME
    if ([string]::IsNullOrWhiteSpace($name)) { return 'SubPC' }
    if ($name.Length -le 24) { return $name }
    return $name.Substring(0, 24)
}

function Get-NormalizedPath([string]$Path) {
    if ([string]::IsNullOrWhiteSpace($Path)) { return '' }
    try {
        return ([System.IO.Path]::GetFullPath($Path)).TrimEnd('\')
    }
    catch {
        return $Path.Trim().TrimEnd('\')
    }
}

function Get-EchoFixtureFingerprint {
    param(
        [string]$JobId,
        [string]$RepoIdentity,
        [string]$WorkspaceRoot,
        [string]$Cwd,
        [string]$Label
    )
    $ws = Get-NormalizedPath $WorkspaceRoot
    $cd = Get-NormalizedPath $Cwd
    $lab = if ($null -eq $Label) { '' } else { [string]$Label }
    $material = @(
        'op_schema=ECHO_FIXTURE'
        ('job_id=' + $JobId)
        ('repo=' + $RepoIdentity)
        ('workspace=' + $ws.ToLowerInvariant())
        ('cwd=' + $cd.ToLowerInvariant())
        ('label=' + $lab)
    ) -join "`n"
    return (Get-Sha256HexFromText -Text $material)
}

function Test-IsElevatedTerminal([string]$Status) {
    $terminal = @('REJECTED', 'CONSUMED', 'EXPIRED', 'APPROVAL_INVALID')
    return ($terminal -contains $Status)
}

function Enter-ElevatedOpLock {
    param([string]$LockPath, [int]$TimeoutMs = 10000)
    $dir = Split-Path -Parent $LockPath
    if (-not (Test-Path -LiteralPath $dir)) {
        New-Item -ItemType Directory -Force -Path $dir | Out-Null
    }
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    while ($sw.ElapsedMilliseconds -lt $TimeoutMs) {
        try {
            $fs = [System.IO.File]::Open(
                $LockPath,
                [System.IO.FileMode]::OpenOrCreate,
                [System.IO.FileAccess]::ReadWrite,
                [System.IO.FileShare]::None
            )
            return $fs
        }
        catch {
            Start-Sleep -Milliseconds 50
        }
    }
    throw 'ELEVATED_OP_LOCK_TIMEOUT'
}

function Exit-ElevatedOpLock($FileStream) {
    if ($null -ne $FileStream) {
        try { $FileStream.Close() } catch { }
        try { $FileStream.Dispose() } catch { }
    }
}

function Parse-ElevatedCallbackData([string]$Data) {
    if ([string]::IsNullOrWhiteSpace($Data)) {
        return [pscustomobject]@{ Ok = $false; Action = ''; Token = ''; Reason = 'EMPTY' }
    }
    # Distinct from Job Gate a:/r: prefixes.
    if ($Data -notmatch '^(ea|er):([a-f0-9]{16})$') {
        return [pscustomobject]@{ Ok = $false; Action = ''; Token = ''; Reason = 'MALFORMED_OR_NOT_ELEVATED' }
    }
    $action = if ($Matches[1] -eq 'ea') { 'approve' } else { 'reject' }
    return [pscustomobject]@{ Ok = $true; Action = $action; Token = $Matches[2]; Reason = '' }
}

function Build-ElevatedOpRequestText {
    param(
        [string]$JobId,
        [string]$OpSchema,
        [string]$Machine,
        [string]$ExpiresAt,
        [string]$RequestId,
        [string]$Label
    )
    # Japanese via char->string casts (PS 5.1 safe). Avoid broken surrogate Concat for emoji.
    $emoji = [string]([char]0xD83D) + [string]([char]0xDFE0)
    $jpTitle = (
        [string]([char]0x8FFD) + [string]([char]0x52A0) + [string]([char]0x64CD) + [string]([char]0x4F5C) +
        [string]([char]0x306E) + [string]([char]0x627F) + [string]([char]0x8A8D)
    )
    $title = $emoji + ' ' + $jpTitle
    $q = (
        [string]([char]0x3053) + [string]([char]0x306E) + [string]([char]0x31) + [string]([char]0x56DE) +
        [string]([char]0x306E) + [string]([char]0x64CD) + [string]([char]0x4F5C) + [string]([char]0x3060) +
        [string]([char]0x3051) + [string]([char]0x3092) + [string]([char]0x8A31) + [string]([char]0x53EF) +
        [string]([char]0x3057) + [string]([char]0x307E) + [string]([char]0x3059) + [string]([char]0x304B) +
        [string]([char]0xFF1F)
    )
    $note = 'Not Job approval. Elevated-op PoC only. No shell from Telegram text.'
    $lines = New-Object System.Collections.Generic.List[string]
    [void]$lines.Add($title)
    [void]$lines.Add('')
    [void]$lines.Add(('Job: {0}' -f $JobId))
    [void]$lines.Add(('Operation: {0}' -f $OpSchema))
    [void]$lines.Add(('Request: {0}' -f $RequestId))
    [void]$lines.Add(('PC: {0}' -f $Machine))
    [void]$lines.Add(('Expires: {0}' -f $ExpiresAt))
    if (-not [string]::IsNullOrWhiteSpace($Label)) {
        [void]$lines.Add(('Label: {0}' -f $Label))
    }
    [void]$lines.Add('')
    [void]$lines.Add($q)
    [void]$lines.Add($note)
    return ($lines -join "`n")
}

function Get-ElevatedApproveLabel {
    # PS 5.1: prefer string casts over String.Concat(char...) overloads.
    return (
        [string]([char]0x5B9F) + [string]([char]0x884C) +
        [string]([char]0x3059) + [string]([char]0x308B)
    )
}

function Get-ElevatedRejectLabel {
    return (
        [string]([char]0x62D2) + [string]([char]0x5426) +
        [string]([char]0x3059) + [string]([char]0x308B)
    )
}

function Build-ElevatedOpFinalText {
    param(
        [ValidateSet('APPROVED', 'REJECTED', 'EXPIRED', 'CONSUMED', 'ALREADY_FINALIZED')]
        [string]$UxStatus,
        [string]$RequestId,
        [string]$OpSchema = 'ECHO_FIXTURE',
        [string]$JobId = ''
    )
    $check = [string]([char]0x2705)
    $cross = [string]([char]0x274C)
    $hour = [string]([char]0x23F0)
    $jpExtra = (
        [string]([char]0x8FFD) + [string]([char]0x52A0) + [string]([char]0x64CD) + [string]([char]0x4F5C)
    )
    $jpApproved = (
        [string]([char]0x627F) + [string]([char]0x8A8D) + [string]([char]0x6E08) + [string]([char]0x307F)
    )
    $jpRejected = (
        [string]([char]0x62D2) + [string]([char]0x5426) + [string]([char]0x6E08) + [string]([char]0x307F)
    )
    $jpExpired = (
        [string]([char]0x671F) + [string]([char]0x9650) + [string]([char]0x5207) + [string]([char]0x308C)
    )
    $jpDone = (
        [string]([char]0x5B9F) + [string]([char]0x884C) + [string]([char]0x6E08) + [string]([char]0x307F)
    )
    $jpState = (
        [string]([char]0x72B6) + [string]([char]0x614B)
    )
    $jpWaitExec = (
        [string]([char]0x627F) + [string]([char]0x8A8D) + [string]([char]0x6E08) + [string]([char]0x307F) +
        [string]([char]0x20) + [string]([char]0x2F) + [string]([char]0x20) +
        [string]([char]0x5B9F) + [string]([char]0x884C) + [string]([char]0x5F85) + [string]([char]0x3061)
    )
    $jpUsed = (
        [string]([char]0x3053) + [string]([char]0x306E) + [string]([char]0x627F) + [string]([char]0x8A8D) +
        [string]([char]0x306F) + [string]([char]0x4F7F) + [string]([char]0x7528) + [string]([char]0x6E08) +
        [string]([char]0x307F) + [string]([char]0x3067) + [string]([char]0x3059) + [string]([char]0x3002)
    )
    $jpFinal = (
        [string]([char]0x65E2) + [string]([char]0x306B) + [string]([char]0x78BA) + [string]([char]0x5B9A) +
        [string]([char]0x6E08) + [string]([char]0x307F) + [string]([char]0x3067) + [string]([char]0x3059) +
        [string]([char]0x3002)
    )

    $lines = New-Object System.Collections.Generic.List[string]
    switch ($UxStatus) {
        'APPROVED' {
            [void]$lines.Add(($check + ' ' + $jpExtra + ': ' + $jpApproved))
            [void]$lines.Add(('Request: {0}' -f $RequestId))
            [void]$lines.Add(('Operation: {0}' -f $OpSchema))
            if (-not [string]::IsNullOrWhiteSpace($JobId)) { [void]$lines.Add(('Job: {0}' -f $JobId)) }
            [void]$lines.Add(($jpState + ': ' + $jpWaitExec))
        }
        'REJECTED' {
            [void]$lines.Add(($cross + ' ' + $jpExtra + ': ' + $jpRejected))
            [void]$lines.Add(('Request: {0}' -f $RequestId))
            [void]$lines.Add(('Operation: {0}' -f $OpSchema))
            [void]$lines.Add(($jpState + ': REJECTED'))
        }
        'EXPIRED' {
            [void]$lines.Add(($hour + ' ' + $jpExtra + ': ' + $jpExpired))
            [void]$lines.Add(('Request: {0}' -f $RequestId))
            [void]$lines.Add(('Operation: {0}' -f $OpSchema))
            [void]$lines.Add(($jpState + ': EXPIRED'))
        }
        'CONSUMED' {
            [void]$lines.Add(($check + ' ' + $jpExtra + ': ' + $jpDone))
            [void]$lines.Add(('Request: {0}' -f $RequestId))
            [void]$lines.Add(('Operation: {0}' -f $OpSchema))
            [void]$lines.Add(($jpState + ': CONSUMED'))
            [void]$lines.Add($jpUsed)
        }
        default {
            [void]$lines.Add(($check + ' ' + $jpExtra + ': ' + $jpFinal))
            [void]$lines.Add(('Request: {0}' -f $RequestId))
            [void]$lines.Add(('Operation: {0}' -f $OpSchema))
            [void]$lines.Add(($jpState + ': FINALIZED'))
            [void]$lines.Add($jpUsed)
        }
    }
    return ($lines -join "`n")
}

function Update-ElevatedOpTelegramUx {
    param(
        [string]$BotToken,
        [string]$ChatId,
        [string]$MessageId,
        [string]$Text,
        [switch]$DryRun
    )
    if ([string]::IsNullOrWhiteSpace($ChatId) -or [string]::IsNullOrWhiteSpace($MessageId)) {
        return [pscustomobject]@{ Ok = $false; Reason = 'MISSING_CHAT_OR_MESSAGE_ID' }
    }
    if ($DryRun) {
        return [pscustomobject]@{ Ok = $true; Reason = 'DRY_RUN'; Text = $Text }
    }
    if ([string]::IsNullOrWhiteSpace($BotToken)) {
        return [pscustomobject]@{ Ok = $false; Reason = 'TOKEN_MISSING' }
    }
    # Empty inline_keyboard removes buttons (Telegram editMessageText / editMessageReplyMarkup).
    $payload = @{
        chat_id      = $ChatId
        message_id   = [int64]$MessageId
        text         = $Text
        reply_markup = @{ inline_keyboard = @() }
        disable_web_page_preview = $true
    }
    try {
        $resp = Invoke-TelegramApiJson -Token $BotToken -Method 'editMessageText' -Payload $payload
        if ($resp -and $resp.ok -eq $true) {
            return [pscustomobject]@{ Ok = $true; Reason = '' }
        }
        return [pscustomobject]@{ Ok = $false; Reason = 'TELEGRAM_API_NOT_OK' }
    }
    catch {
        # Fallback: strip keyboard only if text edit fails (e.g. unchanged content).
        try {
            $resp2 = Invoke-TelegramApiJson -Token $BotToken -Method 'editMessageReplyMarkup' -Payload @{
                chat_id      = $ChatId
                message_id   = [int64]$MessageId
                reply_markup = @{ inline_keyboard = @() }
            }
            if ($resp2 -and $resp2.ok -eq $true) {
                return [pscustomobject]@{ Ok = $true; Reason = 'MARKUP_CLEARED_ONLY' }
            }
        }
        catch { }
        return [pscustomobject]@{ Ok = $false; Reason = 'TELEGRAM_EDIT_FAILED' }
    }
}

function Resolve-ElevatedUxStatusFromDecision {
    param([string]$Status, [string]$Reason)
    if ($Status -eq 'APPROVED') { return 'APPROVED' }
    if ($Status -eq 'REJECTED') { return 'REJECTED' }
    if ($Status -eq 'EXPIRED') { return 'EXPIRED' }
    if ($Status -eq 'CONSUMED') { return 'CONSUMED' }
    if ($Reason -match 'BAD_STATUS_(APPROVED|REJECTED|EXPIRED|CONSUMED|APPROVAL_INVALID)') {
        return 'ALREADY_FINALIZED'
    }
    if ($Reason -eq 'REPLAY' -or $Reason -match 'BAD_STATUS_') { return 'ALREADY_FINALIZED' }
    return ''
}

function Process-ElevatedOpDecision {
    param(
        [hashtable]$State,
        [string]$Action,
        [string]$Token,
        [string]$ChatId,
        [string]$UserId,
        [string]$ExpectedChatId,
        [string]$AllowedUserId
    )

    $idCheck = Test-TelegramIdentity -CallbackChatId $ChatId -CallbackUserId $UserId `
        -ExpectedChatId $ExpectedChatId -AllowedUserId $AllowedUserId
    if (-not $idCheck.Ok) {
        return [pscustomobject]@{ Ok = $false; Status = 'REJECTED_IDENTITY'; Reason = $idCheck.Reason; RequestId = '' }
    }

    if (-not $State.tokens.ContainsKey($Token)) {
        return [pscustomobject]@{ Ok = $false; Status = 'APPROVAL_INVALID'; Reason = 'UNKNOWN_OR_STALE_TOKEN'; RequestId = '' }
    }
    $requestId = [string]$State.tokens[$Token]
    if (-not $State.requests.ContainsKey($requestId)) {
        return [pscustomobject]@{ Ok = $false; Status = 'APPROVAL_INVALID'; Reason = 'REQUEST_MISSING'; RequestId = $requestId }
    }

    $req = ConvertTo-StringHashtable $State.requests[$requestId]
    $status = [string](Get-EopProperty $req 'status')
    $storedToken = [string](Get-EopProperty $req 'telegram_callback_token')
    $expiresAt = [string](Get-EopProperty $req 'expires_at')
    $schema = [string](Get-EopProperty $req 'op_schema')

    if ($storedToken -ne $Token) {
        return [pscustomobject]@{ Ok = $false; Status = 'APPROVAL_INVALID'; Reason = 'TOKEN_MISMATCH'; RequestId = $requestId }
    }
    if ($schema -ne 'ECHO_FIXTURE') {
        Set-ElevatedOpRequest -State $State -RequestId $requestId -Fields @{
            status = 'APPROVAL_INVALID'; reason = 'UNSUPPORTED_SCHEMA'
        }
        return [pscustomobject]@{ Ok = $false; Status = 'APPROVAL_INVALID'; Reason = 'UNSUPPORTED_SCHEMA'; RequestId = $requestId }
    }
    if (Test-IsElevatedTerminal -Status $status) {
        return [pscustomobject]@{ Ok = $false; Status = 'APPROVAL_INVALID'; Reason = ('BAD_STATUS_' + $status); RequestId = $requestId }
    }
    if ($status -ne 'PENDING') {
        return [pscustomobject]@{ Ok = $false; Status = 'APPROVAL_INVALID'; Reason = ('BAD_STATUS_' + $status); RequestId = $requestId }
    }
    if (-not [string]::IsNullOrWhiteSpace($expiresAt)) {
        $exp = [datetime]::Parse($expiresAt, $null, [System.Globalization.DateTimeStyles]::RoundtripKind)
        if ((Get-Date).ToUniversalTime() -gt $exp.ToUniversalTime()) {
            Set-ElevatedOpRequest -State $State -RequestId $requestId -Fields @{
                status       = 'EXPIRED'
                reason       = 'EXPIRED'
                rejected_at  = ''
                approved_at  = ''
            }
            return [pscustomobject]@{ Ok = $false; Status = 'EXPIRED'; Reason = 'EXPIRED'; RequestId = $requestId }
        }
    }

    if ($Action -eq 'reject') {
        Set-ElevatedOpRequest -State $State -RequestId $requestId -Fields @{
            status      = 'REJECTED'
            decision    = 'reject'
            rejected_at = (Get-Date).ToString('o')
            approved_at = ''
        }
        return [pscustomobject]@{ Ok = $true; Status = 'REJECTED'; Reason = ''; RequestId = $requestId }
    }

    if ($Action -eq 'approve') {
        Set-ElevatedOpRequest -State $State -RequestId $requestId -Fields @{
            status      = 'APPROVED'
            decision    = 'approve'
            approved_at = (Get-Date).ToString('o')
            rejected_at = ''
        }
        return [pscustomobject]@{ Ok = $true; Status = 'APPROVED'; Reason = ''; RequestId = $requestId }
    }

    return [pscustomobject]@{ Ok = $false; Status = 'APPROVAL_INVALID'; Reason = 'UNKNOWN_ACTION'; RequestId = $requestId }
}

function Test-CanConsumeElevatedOp {
    param(
        [hashtable]$Req,
        [string]$ExpectedJobId,
        [string]$ExpectedRepoIdentity,
        [string]$ExpectedWorkspace,
        [string]$ExpectedCwd,
        [string]$ExpectedFingerprint
    )
    $status = [string](Get-EopProperty $Req 'status')
    if ($status -eq 'PENDING') {
        return [pscustomobject]@{ Ok = $false; Reason = 'STILL_PENDING' }
    }
    if ($status -eq 'REJECTED') {
        return [pscustomobject]@{ Ok = $false; Reason = 'REJECTED' }
    }
    if ($status -eq 'EXPIRED') {
        return [pscustomobject]@{ Ok = $false; Reason = 'EXPIRED' }
    }
    if ($status -eq 'CONSUMED') {
        return [pscustomobject]@{ Ok = $false; Reason = 'ALREADY_CONSUMED' }
    }
    if ($status -ne 'APPROVED') {
        return [pscustomobject]@{ Ok = $false; Reason = ('BAD_STATUS_' + $status) }
    }

    $expiresAt = [string](Get-EopProperty $Req 'expires_at')
    if (-not [string]::IsNullOrWhiteSpace($expiresAt)) {
        $exp = [datetime]::Parse($expiresAt, $null, [System.Globalization.DateTimeStyles]::RoundtripKind)
        if ((Get-Date).ToUniversalTime() -gt $exp.ToUniversalTime()) {
            return [pscustomobject]@{ Ok = $false; Reason = 'EXPIRED_AT_CONSUME' }
        }
    }

    $jobId = [string](Get-EopProperty $Req 'job_id')
    $repoId = [string](Get-EopProperty $Req 'repo')
    $ws = Get-NormalizedPath ([string](Get-EopProperty $Req 'workspace_root'))
    $cwd = Get-NormalizedPath ([string](Get-EopProperty $Req 'cwd'))
    $schema = [string](Get-EopProperty $Req 'op_schema')
    $fp = [string](Get-EopProperty $Req 'command_fingerprint')

    if ($schema -ne 'ECHO_FIXTURE') {
        return [pscustomobject]@{ Ok = $false; Reason = 'UNSUPPORTED_SCHEMA' }
    }
    if ($jobId -ne $ExpectedJobId) {
        return [pscustomobject]@{ Ok = $false; Reason = 'JOB_ID_MISMATCH' }
    }
    if ($repoId -ne $ExpectedRepoIdentity) {
        return [pscustomobject]@{ Ok = $false; Reason = 'REPO_MISMATCH' }
    }
    if ($ws.ToLowerInvariant() -ne (Get-NormalizedPath $ExpectedWorkspace).ToLowerInvariant()) {
        return [pscustomobject]@{ Ok = $false; Reason = 'WORKSPACE_MISMATCH' }
    }
    if ($cwd.ToLowerInvariant() -ne (Get-NormalizedPath $ExpectedCwd).ToLowerInvariant()) {
        return [pscustomobject]@{ Ok = $false; Reason = 'CWD_MISMATCH' }
    }
    if ($fp.ToLowerInvariant() -ne $ExpectedFingerprint.ToLowerInvariant()) {
        return [pscustomobject]@{ Ok = $false; Reason = 'FINGERPRINT_MISMATCH' }
    }

    # Recompute fingerprint from stored fields (tamper detection).
    $label = [string](Get-EopProperty $Req 'label')
    $recomputed = Get-EchoFixtureFingerprint -JobId $jobId -RepoIdentity $repoId `
        -WorkspaceRoot $ws -Cwd $cwd -Label $label
    if ($recomputed.ToLowerInvariant() -ne $fp.ToLowerInvariant()) {
        return [pscustomobject]@{ Ok = $false; Reason = 'FINGERPRINT_TAMPER' }
    }

    return [pscustomobject]@{ Ok = $true; Reason = '' }
}

function Invoke-EchoFixtureAction {
    param(
        [string]$Repo,
        [string]$RequestId,
        [string]$Label
    )
    $const = 'CURSOR_TELEGRAM_ELEVATED_OP_POC_OK'
    $path = Get-ElevatedOpResultPath -Repo $Repo
    $dir = Split-Path -Parent $path
    if (-not (Test-Path -LiteralPath $dir)) {
        New-Item -ItemType Directory -Force -Path $dir | Out-Null
    }
    $payload = [ordered]@{
        result     = $const
        request_id = $RequestId
        op_schema  = 'ECHO_FIXTURE'
        label      = $(if ($null -eq $Label) { '' } else { [string]$Label })
        at         = (Get-Date).ToString('o')
    }
    $json = $payload | ConvertTo-Json -Depth 5
    $utf8 = New-Object System.Text.UTF8Encoding $true
    [System.IO.File]::WriteAllText($path, $json + "`n", $utf8)
    return [pscustomobject]@{ Ok = $true; Result = $const; ResultPath = $path }
}
