<#
.SYNOPSIS
  Shared Telegram Approval Gate helpers (dot-source only).
.DESCRIPTION
  Job existence is NOT execution approval.
  Approvals are local trust objects bound to job_id + job_sha256.
  Never treat Job front-matter approved/execute_immediately flags as approval.
#>

Set-StrictMode -Version Latest

if (-not (Get-Variable -Name PipelineRepoBindingDefaultRepo -Scope Script -ErrorAction SilentlyContinue)) {
    $rbDir = $PSScriptRoot
    if ([string]::IsNullOrWhiteSpace($rbDir) -and $MyInvocation.MyCommand.Path) {
        $rbDir = Split-Path -Parent $MyInvocation.MyCommand.Path
    }
    if (-not [string]::IsNullOrWhiteSpace($rbDir)) {
        . (Join-Path $rbDir 'RepoBindingCommon.ps1')
    }
}
if (-not (Get-Variable -Name PipelineRepoBindingDefaultRepo -Scope Script -ErrorAction SilentlyContinue)) {
    throw 'RepoBindingCommon must be available before ApprovalGateCommon'
}

function Get-ApprovalStatePath([string]$Repo) {
    return (Join-Path $Repo '.pipeline-local\approval-gate-state.json')
}

function New-EmptyApprovalState {
    return @{
        version         = 1
        jobs            = @{}
        tokens          = @{}
        telegram_offset = 0
    }
}

function Read-ApprovalState([string]$Path) {
    if (-not (Test-Path -LiteralPath $Path)) { return (New-EmptyApprovalState) }
    $raw = Get-Content -LiteralPath $Path -Raw -Encoding UTF8
    if ([string]::IsNullOrWhiteSpace($raw)) { return (New-EmptyApprovalState) }
    $obj = $raw | ConvertFrom-Json
    $jobs = @{}
    if ($null -ne $obj.jobs) {
        foreach ($p in $obj.jobs.PSObject.Properties) { $jobs[$p.Name] = $p.Value }
    }
    $tokens = @{}
    if ($null -ne $obj.tokens) {
        foreach ($p in $obj.tokens.PSObject.Properties) { $tokens[$p.Name] = [string]$p.Value }
    }
    $offset = 0
    if ($null -ne $obj.telegram_offset) { $offset = [int64]$obj.telegram_offset }
    return @{
        version         = 1
        jobs            = $jobs
        tokens          = $tokens
        telegram_offset = $offset
    }
}

function ConvertTo-ApprovalJobOrdered($JobObj) {
    $ord = [ordered]@{}
    if ($JobObj -is [hashtable]) {
        foreach ($jk in ($JobObj.Keys | Sort-Object)) { $ord[$jk] = $JobObj[$jk] }
    }
    elseif ($null -ne $JobObj) {
        foreach ($prop in $JobObj.PSObject.Properties) { $ord[$prop.Name] = $prop.Value }
    }
    return $ord
}

function Test-IsApprovalDecisionSettled([string]$Status) {
    # Settled trust outcomes that must not be reverted by a stale in-memory save.
    # ForceResend may still replace them when it issues a new approval_token.
    if ($Status -eq 'APPROVED' -or $Status -eq 'REJECTED') { return $true }
    return (Test-IsApprovalTerminal -Status $Status)
}

function Merge-ApprovalStateForSave {
    param([hashtable]$Incoming, [hashtable]$OnDisk)
    # Preserve jobs/tokens that exist only on disk (Send↔Receive race).
    # Incoming wins for keys it carries, with these fail-closed exceptions:
    # 1) stale non-settled must not overwrite settled disk with the same approval_token
    # 2) stale settled/terminal must not overwrite disk PENDING ForceResend (different token)
    # telegram_offset takes the max.
    $merged = @{
        version         = 1
        jobs            = @{}
        tokens          = @{}
        telegram_offset = [int64]$Incoming.telegram_offset
    }
    if ($null -ne $OnDisk) {
        foreach ($k in $OnDisk.jobs.Keys) { $merged.jobs[$k] = $OnDisk.jobs[$k] }
        foreach ($k in $OnDisk.tokens.Keys) { $merged.tokens[$k] = $OnDisk.tokens[$k] }
        $diskOff = [int64]$OnDisk.telegram_offset
        if ($diskOff -gt $merged.telegram_offset) { $merged.telegram_offset = $diskOff }
    }
    foreach ($k in $Incoming.jobs.Keys) {
        $incomingJob = $Incoming.jobs[$k]
        if ($merged.jobs.ContainsKey($k)) {
            $diskJob = $merged.jobs[$k]
            $diskStatus = [string](Get-JobProperty $diskJob 'status')
            $inStatus = [string](Get-JobProperty $incomingJob 'status')
            $diskTok = [string](Get-JobProperty $diskJob 'approval_token')
            $inTok = [string](Get-JobProperty $incomingJob 'approval_token')
            if ((Test-IsApprovalDecisionSettled -Status $diskStatus) -and -not (Test-IsApprovalDecisionSettled -Status $inStatus)) {
                if (-not [string]::IsNullOrWhiteSpace($diskTok) -and $diskTok -eq $inTok) {
                    continue
                }
            }
            # ForceResend on disk (PENDING + new token) must not be clobbered by a
            # Receive cycle that still holds a prior settled job with an older token.
            if ($diskStatus -eq 'PENDING_APPROVAL' `
                    -and (Test-IsApprovalDecisionSettled -Status $inStatus) `
                    -and -not [string]::IsNullOrWhiteSpace($diskTok) `
                    -and -not [string]::IsNullOrWhiteSpace($inTok) `
                    -and $diskTok -ne $inTok) {
                continue
            }
        }
        $merged.jobs[$k] = $incomingJob
    }
    foreach ($k in $Incoming.tokens.Keys) { $merged.tokens[$k] = $Incoming.tokens[$k] }
    return $merged
}

function Save-ApprovalState([string]$Path, [hashtable]$State) {
    $dir = Split-Path -Parent $Path
    if (-not (Test-Path -LiteralPath $dir)) {
        New-Item -ItemType Directory -Force -Path $dir | Out-Null
    }
    $lockPath = $Path + '.lock'
    $lockHeld = $false
    $deadline = (Get-Date).AddSeconds(8)
    while ((Get-Date) -lt $deadline) {
        try {
            $fs = [System.IO.File]::Open($lockPath, [System.IO.FileMode]::CreateNew, [System.IO.FileAccess]::Write, [System.IO.FileShare]::None)
            $fs.Close()
            $lockHeld = $true
            break
        }
        catch {
            Start-Sleep -Milliseconds 50
        }
    }
    if (-not $lockHeld) {
        throw 'APPROVAL_STATE_LOCK_TIMEOUT'
    }
    try {
        $onDisk = Read-ApprovalState -Path $Path
        $merged = Merge-ApprovalStateForSave -Incoming $State -OnDisk $onDisk
        $jobsOut = [ordered]@{}
        foreach ($k in ($merged.jobs.Keys | Sort-Object)) {
            $jobsOut[$k] = ConvertTo-ApprovalJobOrdered $merged.jobs[$k]
        }
        $tokOut = [ordered]@{}
        foreach ($k in ($merged.tokens.Keys | Sort-Object)) { $tokOut[$k] = $merged.tokens[$k] }
        $payload = [ordered]@{
            version         = 1
            telegram_offset = [int64]$merged.telegram_offset
            tokens          = $tokOut
            jobs            = $jobsOut
        }
        $json = $payload | ConvertTo-Json -Depth 10
        $utf8 = New-Object System.Text.UTF8Encoding $true
        $tmp = $Path + '.tmp'
        [System.IO.File]::WriteAllText($tmp, $json + "`n", $utf8)
        Move-Item -Force -LiteralPath $tmp -Destination $Path
    }
    finally {
        Remove-Item -Force -LiteralPath $lockPath -ErrorAction SilentlyContinue
    }
}

function Get-JobProperty($JobObj, [string]$Name) {
    if ($null -eq $JobObj) { return $null }
    if ($JobObj -is [hashtable]) {
        if ($JobObj.ContainsKey($Name)) { return $JobObj[$Name] }
        return $null
    }
    $p = $JobObj.PSObject.Properties[$Name]
    if ($null -eq $p) { return $null }
    return $p.Value
}

function Set-ApprovalJob {
    param([hashtable]$State, [string]$JobId, [hashtable]$Fields)
    $existing = @{}
    if ($State.jobs.ContainsKey($JobId)) {
        $cur = $State.jobs[$JobId]
        if ($cur -is [hashtable]) {
            foreach ($k in $cur.Keys) { $existing[$k] = $cur[$k] }
        }
        else {
            foreach ($p in $cur.PSObject.Properties) { $existing[$p.Name] = $p.Value }
        }
    }
    foreach ($k in $Fields.Keys) { $existing[$k] = $Fields[$k] }
    $existing['updated_at'] = (Get-Date).ToString('o')
    $State.jobs[$JobId] = $existing
}

function New-ApprovalToken {
    return ([guid]::NewGuid().ToString('N').Substring(0, 16))
}

function Get-Sha256Hex([byte[]]$Bytes) {
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        $hash = $sha.ComputeHash($Bytes)
        $sb = New-Object System.Text.StringBuilder
        foreach ($b in $hash) { [void]$sb.AppendFormat('{0:x2}', $b) }
        return $sb.ToString()
    }
    finally { $sha.Dispose() }
}

function Get-Sha256HexFromText([string]$Text) {
    $enc = New-Object System.Text.UTF8Encoding $false
    return (Get-Sha256Hex -Bytes ($enc.GetBytes($Text)))
}

function Get-PipelineEnvValue([string]$Name) {
    $user = [Environment]::GetEnvironmentVariable($Name, 'User')
    if (-not [string]::IsNullOrWhiteSpace($user)) { return $user }
    $proc = [Environment]::GetEnvironmentVariable($Name, 'Process')
    if (-not [string]::IsNullOrWhiteSpace($proc)) { return $proc }
    return $null
}

function Test-TelegramIdentity {
    param(
        [string]$CallbackChatId,
        [string]$CallbackUserId,
        [string]$ExpectedChatId,
        [string]$AllowedUserId
    )
    if ([string]::IsNullOrWhiteSpace($ExpectedChatId)) {
        return [pscustomobject]@{ Ok = $false; Reason = 'EXPECTED_CHAT_MISSING' }
    }
    if ([string]$CallbackChatId -ne [string]$ExpectedChatId) {
        return [pscustomobject]@{ Ok = $false; Reason = 'CHAT_ID_MISMATCH' }
    }
    # Optional stricter user binding (recommended for group chats).
    if (-not [string]::IsNullOrWhiteSpace($AllowedUserId)) {
        if ([string]$CallbackUserId -ne [string]$AllowedUserId) {
            return [pscustomobject]@{ Ok = $false; Reason = 'USER_ID_MISMATCH' }
        }
    }
    return [pscustomobject]@{ Ok = $true; Reason = '' }
}

function Test-IsApprovalTerminal([string]$Status) {
    $terminal = @(
        'REJECTED',
        'COMPLETED',
        'FAILED',
        'APPROVAL_INVALID',
        'JOB_CHANGED_AFTER_APPROVAL',
        'SKIPPED_RESULT_EXISTS',
        'REJECTED_NOT_ALLOWLISTED',
        'REJECTED_INVALID_METADATA'
    )
    return ($terminal -contains $Status)
}

function Get-CanonicalJobInboxRelPath([string]$JobId) {
    if ([string]::IsNullOrWhiteSpace($JobId)) { return '' }
    if ($JobId -match '[\\/]') { return '' }
    return ('jobs/inbox/{0}.md' -f $JobId.Trim())
}

function Get-LiveJobInboxSha256 {
    param([string]$RepoRoot, [string]$JobId)
    $rel = Get-CanonicalJobInboxRelPath -JobId $JobId
    if ([string]::IsNullOrWhiteSpace($rel)) {
        return [pscustomobject]@{ Ok = $false; Sha256 = ''; Path = ''; Reason = 'BAD_JOB_ID' }
    }
    $full = Join-Path $RepoRoot ($rel -replace '/', '\')
    if (-not (Test-Path -LiteralPath $full)) {
        return [pscustomobject]@{ Ok = $false; Sha256 = ''; Path = $rel; Reason = 'JOB_FILE_MISSING' }
    }
    $text = Get-Content -LiteralPath $full -Raw -Encoding UTF8
    $sha = Get-Sha256HexFromText -Text $text
    return [pscustomobject]@{ Ok = $true; Sha256 = $sha; Path = $rel; Reason = '' }
}

function Test-JobTelegramAuthorization {
    <#
      Prove Job was authorized via the Telegram Approval Gate trust object.
      Does NOT treat READY text, inbox presence alone, or front-matter flags as approval.
      Finalize-eligible statuses: APPROVED (awaiting/during work) or COMPLETED (gamma finished; finalize remaining).
    #>
    param(
        [hashtable]$ApprovalState,
        [string]$JobId,
        [string]$LiveJobSha256,
        [string[]]$AllowedStatuses = @('APPROVED', 'COMPLETED')
    )
    if ($null -eq $ApprovalState -or $null -eq $ApprovalState.jobs) {
        return [pscustomobject]@{ Ok = $false; Reason = 'APPROVAL_STATE_MISSING'; Status = ''; Decision = '' }
    }
    if ([string]::IsNullOrWhiteSpace($JobId)) {
        return [pscustomobject]@{ Ok = $false; Reason = 'JOB_ID_EMPTY'; Status = ''; Decision = '' }
    }
    if (-not $ApprovalState.jobs.ContainsKey($JobId)) {
        return [pscustomobject]@{ Ok = $false; Reason = 'JOB_NOT_IN_APPROVAL_STATE'; Status = ''; Decision = '' }
    }
    $rec = $ApprovalState.jobs[$JobId]
    $status = [string](Get-JobProperty $rec 'status')
    $decision = [string](Get-JobProperty $rec 'decision')
    $usedRaw = Get-JobProperty $rec 'used'
    $used = ($usedRaw -eq $true) -or ([string]$usedRaw -eq 'True')
    $boundSha = [string](Get-JobProperty $rec 'job_sha256')

    if ($AllowedStatuses -notcontains $status) {
        return [pscustomobject]@{ Ok = $false; Reason = 'APPROVAL_STATUS_NOT_ELIGIBLE'; Status = $status; Decision = $decision }
    }
    if ($decision -ne 'approve') {
        return [pscustomobject]@{ Ok = $false; Reason = 'APPROVAL_DECISION_NOT_APPROVE'; Status = $status; Decision = $decision }
    }
    if (-not $used) {
        return [pscustomobject]@{ Ok = $false; Reason = 'APPROVAL_NOT_CONSUMED'; Status = $status; Decision = $decision }
    }
    if ([string]::IsNullOrWhiteSpace($boundSha) -or $boundSha -notmatch '^[a-fA-F0-9]{64}$') {
        return [pscustomobject]@{ Ok = $false; Reason = 'APPROVAL_HASH_MISSING'; Status = $status; Decision = $decision }
    }
    if ([string]::IsNullOrWhiteSpace($LiveJobSha256) -or $LiveJobSha256 -notmatch '^[a-fA-F0-9]{64}$') {
        return [pscustomobject]@{ Ok = $false; Reason = 'LIVE_JOB_HASH_MISSING'; Status = $status; Decision = $decision }
    }
    if ($boundSha.ToLowerInvariant() -ne $LiveJobSha256.ToLowerInvariant()) {
        return [pscustomobject]@{ Ok = $false; Reason = 'JOB_HASH_MISMATCH'; Status = $status; Decision = $decision }
    }
    return [pscustomobject]@{
        Ok       = $true
        Reason   = ''
        Status   = $status
        Decision = $decision
        JobSha256 = $boundSha.ToLowerInvariant()
    }
}

function Invoke-TelegramApiJson {
    param(
        [string]$Token,
        [string]$Method,
        [hashtable]$Payload,
        [int]$TimeoutMs = 35000
    )
    $uri = "https://api.telegram.org/bot$Token/$Method"
    $json = $Payload | ConvertTo-Json -Depth 8 -Compress
    $utf8 = New-Object System.Text.UTF8Encoding $false
    $bytes = $utf8.GetBytes($json)
    try {
        $req = [System.Net.HttpWebRequest]::Create($uri)
        $req.Method = 'POST'
        $req.ContentType = 'application/json; charset=utf-8'
        $req.Timeout = $TimeoutMs
        $req.ReadWriteTimeout = $TimeoutMs
        $stream = $req.GetRequestStream()
        $stream.Write($bytes, 0, $bytes.Length)
        $stream.Close()
        $resp = $req.GetResponse()
        $reader = New-Object System.IO.StreamReader($resp.GetResponseStream(), [System.Text.Encoding]::UTF8)
        $respText = $reader.ReadToEnd()
        $reader.Close()
        $resp.Close()
        return ($respText | ConvertFrom-Json)
    }
    finally {
        $uri = $null
        $Token = $null
        $json = $null
        $bytes = $null
    }
}

function Invoke-TelegramApiGet {
    param(
        [string]$Token,
        [string]$Method,
        [hashtable]$Query,
        [int]$TimeoutMs = 35000
    )
    $pairs = New-Object System.Collections.Generic.List[string]
    foreach ($k in $Query.Keys) {
        $v = [uri]::EscapeDataString([string]$Query[$k])
        [void]$pairs.Add("$k=$v")
    }
    $qs = ($pairs -join '&')
    $uri = "https://api.telegram.org/bot$Token/${Method}?$qs"
    try {
        $req = [System.Net.HttpWebRequest]::Create($uri)
        $req.Method = 'GET'
        $req.Timeout = $TimeoutMs
        $req.ReadWriteTimeout = $TimeoutMs
        $resp = $req.GetResponse()
        $reader = New-Object System.IO.StreamReader($resp.GetResponseStream(), [System.Text.Encoding]::UTF8)
        $respText = $reader.ReadToEnd()
        $reader.Close()
        $resp.Close()
        return ($respText | ConvertFrom-Json)
    }
    finally {
        $uri = $null
        $Token = $null
    }
}

function Get-NotificationEmoji([string]$Name) {
    # Surrogate-pair safe for Windows PowerShell 5.1.
    switch ($Name) {
        'yellow' { return [string]([char]0xD83D) + [string]([char]0xDFE1) }   # 🟡
        'green' { return [string]([char]0xD83D) + [string]([char]0xDFE2) }    # 🟢
        'red' { return [string]([char]0xD83D) + [string]([char]0xDD34) }      # 🔴
        'think' { return [string]([char]0xD83E) + [string]([char]0xDD14) }    # 🤔
        'inbox' { return [string]([char]0xD83D) + [string]([char]0xDCE5) }    # 📥
        'goggles' { return [string]([char]0xD83E) + [string]([char]0xDD7D) }  # 🥽
        default { return '' }
    }
}

function Get-NotificationEmDash { return [string]([char]0x2014) }

function Get-NotificationAlphaChar { return [string]([char]0x03B1) }

function Get-NotificationMiddleDot { return [string]([char]0x00B7) }

function Protect-NotificationHashRuns([string]$Text) {
    # Rule 5: shorten any 64-hex run in free text to its first 8 characters.
    if ($null -eq $Text) { return '' }
    $s = [string]$Text
    $matches = [regex]::Matches($s, '[a-fA-F0-9]{64}')
    for ($i = $matches.Count - 1; $i -ge 0; $i--) {
        $one = $matches[$i]
        $s = $s.Remove($one.Index, $one.Length).Insert($one.Index, $one.Value.Substring(0, 8))
    }
    return $s
}

function Test-NotificationInternalCode([string]$Text) {
    if ([string]::IsNullOrWhiteSpace($Text)) { return $false }
    return ($Text.Trim() -match '^[A-Z][A-Z0-9_]{1,63}$')
}

function Get-NotificationJstClockLine {
    param(
        [datetime]$At = $(Get-Date),
        [string]$Code = ''
    )
    $tz = [TimeZoneInfo]::FindSystemTimeZoneById('Tokyo Standard Time')
    $jst = [TimeZoneInfo]::ConvertTime($At, $tz)
    $line = $jst.ToString('HH:mm') + ' JST'
    if (-not [string]::IsNullOrWhiteSpace($Code)) {
        $line = $line + ' ' + (Get-NotificationMiddleDot) + ' code: ' + $Code.Trim()
    }
    return $line
}

function Get-ServedRepoProjectIdentity {
    param([string]$RepoRoot = '')
    $fallback = [string]$script:PipelineRepoBindingDefaultRepo
    if (-not [string]::IsNullOrWhiteSpace($RepoRoot) -and (Get-Command Get-PipelineRepoBinding -ErrorAction SilentlyContinue)) {
        $bind = Get-PipelineRepoBinding -RepoRoot $RepoRoot
        if ($bind.Ok -and -not [string]::IsNullOrWhiteSpace([string]$bind.Repo)) {
            $fallback = [string]$bind.Repo
        }
    }
    if ([string]::IsNullOrWhiteSpace($RepoRoot)) { return $fallback }
    try {
        $safe = ([System.IO.Path]::GetFullPath($RepoRoot)).TrimEnd('\', '/')
        $prev = $ErrorActionPreference
        $ErrorActionPreference = 'Continue'
        $out = & git -C $safe config --get remote.origin.url 2>&1
        $code = $LASTEXITCODE
        $ErrorActionPreference = $prev
        $url = (($out | ForEach-Object { "$_" }) -join "`n").Trim()
        if ($code -eq 0 -and $url -match '(?i)github\.com[:/]+([^/]+)/([^/]+?)(?:\.git)?\s*$') {
            return ($Matches[1] + '/' + $Matches[2])
        }
    }
    catch { }
    return $fallback
}

function Build-ApprovalRequestText {
    param(
        [string]$JobId,
        [string]$Summary,
        [string]$TargetAgent = '',
        [string]$Type = '',
        [string]$Project = '',
        [string]$ClockLine = '',
        [ValidateSet('execution', 'result', 'legacy')][string]$Stage = 'execution'
    )
    # TargetAgent/Type retained for call-site compatibility; omitted from display (no repeated fields).
    # DISPATCH-027: 'execution' = resident pre-launch request (publishes nothing);
    # 'result' = post-validation request (publication still needs the local decision);
    # 'legacy' = operator-driven senders that keep their pre-027 wording.
    $sum = Protect-NotificationHashRuns $Summary
    if ($null -eq $sum) { $sum = '' }
    if ([string]::IsNullOrWhiteSpace($sum)) { $sum = 'Job received.' }
    if ($sum.Length -gt 240) { $sum = $sum.Substring(0, 240) + '...' }
    $proj = $Project
    if ([string]::IsNullOrWhiteSpace($proj)) { $proj = Get-ServedRepoProjectIdentity }
    $clock = $ClockLine
    if ([string]::IsNullOrWhiteSpace($clock)) { $clock = Get-NotificationJstClockLine }
    $emoji = Get-NotificationEmoji 'yellow'
    $dash = Get-NotificationEmDash
    if ($Stage -eq 'legacy') {
        $lines = @(
            ("{0} Approval needed {1} {2}" -f $emoji, $dash, $JobId)
            ("Project: {0}" -f $proj)
            $sum
            'Execute: commits and pushes the result. Reject: discards it.'
            'Next: Tap Execute or Reject below.'
            $clock
        )
        return ($lines -join "`n")
    }
    if ($Stage -eq 'result') {
        $lines = @(
            ("{0} Result approval needed {1} {2}" -f $emoji, $dash, $JobId)
            ("Project: {0}" -f $proj)
            $sum
            'Execute: accepts the validated result. Publishing still needs a local decision on the PC.'
            'Reject: discards it.'
            'Next: Tap Execute or Reject below.'
            $clock
        )
        return ($lines -join "`n")
    }
    $lines = @(
        ("{0} Execution approval needed {1} {2}" -f $emoji, $dash, $JobId)
        ("Project: {0}" -f $proj)
        $sum
        'Execute: starts the work. This approval publishes nothing.'
        'Reject: the Job is not run.'
        'Next: Tap Execute or Reject below.'
        $clock
    )
    return ($lines -join "`n")
}

function Build-ExecutionApprovalSummary {
    <# DISPATCH-027 selection-time summary: what will run, and that nothing is published by it.
       DISPATCH-062: publication: auto states that this approval covers publication.
       When the paper names an allowlisted model, the summary shows that model. #>
    param([string]$JobId, [string[]]$AllowPaths = @(), [switch]$PublicationAuto, [string]$IntakeModel = '')
    $paths = @($AllowPaths | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) } | ForEach-Object { ([string]$_).Trim() })
    $scope = if ($paths.Count -gt 0) { ($paths -join ', ') } else { '(no allow paths declared)' }
    $tail = 'Results are parked for a local publish decision.'
    if ($PublicationAuto) { $tail = 'Publication is automatic; this approval covers it.' }
    $line = ('Run {0} now? Planned changes: {1}. {2}' -f $JobId, $scope, $tail)
    if (-not [string]::IsNullOrWhiteSpace($IntakeModel)) { $line = $line + (' Model: {0}.' -f $IntakeModel) }
    return $line
}

function Get-ApprovalUxStatusLine([string]$Kind) {
    # English closed lines (DISPATCH-009). Never log secrets here.
    switch ($Kind) {
        'superseded' { return 'Closed: superseded by a newer request.' }
        'approved' { return 'Closed: approved.' }
        'rejected' { return 'Closed: rejected.' }
        'expired' { return 'Closed: expired.' }
        default { return 'Closed: no longer valid.' }
    }
}

function Get-JobTelegramMessageList($JobObj) {
    $raw = Get-JobProperty $JobObj 'telegram_messages'
    $list = New-Object System.Collections.Generic.List[object]
    if ($null -eq $raw) { return @($list.ToArray()) }
    foreach ($item in @($raw)) {
        if ($null -eq $item) { continue }
        $mid = [string](Get-JobProperty $item 'message_id')
        if ([string]::IsNullOrWhiteSpace($mid)) { continue }
        [void]$list.Add(@{
                message_id = $mid
                token      = [string](Get-JobProperty $item 'token')
                cleared    = [bool](Get-JobProperty $item 'cleared')
                note       = [string](Get-JobProperty $item 'note')
            })
    }
    return @($list.ToArray())
}

function Test-ApprovalTokenActionable {
    param([hashtable]$State, [string]$Token)
    if ([string]::IsNullOrWhiteSpace($Token)) { return $false }
    if (-not $State.tokens.ContainsKey($Token)) { return $false }
    $jobId = [string]$State.tokens[$Token]
    if (-not $State.jobs.ContainsKey($jobId)) { return $false }
    $job = $State.jobs[$jobId]
    $status = [string](Get-JobProperty $job 'status')
    $stored = [string](Get-JobProperty $job 'approval_token')
    $used = [bool](Get-JobProperty $job 'used')
    return ($status -eq 'PENDING_APPROVAL' -and -not $used -and $stored -eq $Token)
}

function Build-ApprovalMessageUxText {
    param([string]$OldText, [string]$JobId, [string]$StatusLine)
    $newText = $OldText
    if ([string]::IsNullOrWhiteSpace($newText)) {
        $newText = ("Job: {0}`n{1}" -f $JobId, $StatusLine)
    }
    else {
        $newText = $newText + "`n`n" + $StatusLine
    }
    if ($newText.Length -gt 3500) { $newText = $newText.Substring(0, 3500) }
    return $newText
}

function Disable-TelegramApprovalMessageKeyboard {
    <#
      Best-effort UX: clear inline keyboard + append status line.
      Failures must NOT affect trusted approval validation (caller logs and continues).
      Requires known message_id; never invents IDs. Chat comes from env/caller (not stored secret).
    #>
    param(
        [string]$BotToken,
        [string]$ChatId,
        [string]$MessageId,
        [string]$JobId,
        [string]$StatusKind,
        [string]$OldText = '',
        [scriptblock]$ApiInvoke = $null
    )
    if ([string]::IsNullOrWhiteSpace($BotToken) -or [string]::IsNullOrWhiteSpace($ChatId)) {
        return [pscustomobject]@{ Ok = $false; Reason = 'TELEGRAM_ENV_MISSING' }
    }
    if ([string]::IsNullOrWhiteSpace($MessageId) -or $MessageId -notmatch '^\d+$') {
        return [pscustomobject]@{ Ok = $false; Reason = 'NO_MESSAGE_METADATA' }
    }
    $statusLine = Get-ApprovalUxStatusLine -Kind $StatusKind
    $newText = Build-ApprovalMessageUxText -OldText $OldText -JobId $JobId -StatusLine $statusLine
    $payload = @{
        chat_id      = $ChatId
        message_id   = [int64]$MessageId
        text         = $newText
        reply_markup = @{ inline_keyboard = @() }
    }
    try {
        if ($null -ne $ApiInvoke) {
            $null = & $ApiInvoke $payload
        }
        else {
            $null = Invoke-TelegramApiJson -Token $BotToken -Method 'editMessageText' -Payload $payload
        }
        return [pscustomobject]@{ Ok = $true; Reason = '' }
    }
    catch {
        return [pscustomobject]@{ Ok = $false; Reason = 'EDIT_MESSAGE_FAILED' }
    }
}
