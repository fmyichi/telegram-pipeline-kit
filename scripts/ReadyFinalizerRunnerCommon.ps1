<#
.SYNOPSIS
  Shared helpers for Ready Finalizer Runner PoC (dot-source only).
.DESCRIPTION
  Runner state/lock, Finalizer invocation (fixed entrypoint only), blocked notify.
  Does not perform git stage/commit/push — Finalizer owns that.
#>

Set-StrictMode -Version Latest

$script:ReadyRunnerPublicationDecisionCommon = Join-Path $PSScriptRoot 'PublicationDecisionCommon.ps1'
if (Test-Path -LiteralPath $script:ReadyRunnerPublicationDecisionCommon) {
    . $script:ReadyRunnerPublicationDecisionCommon
}

function Get-ReadyRunnerStatePath([string]$Repo) {
    return (Join-Path $Repo '.pipeline-local\ready-finalizer-runner-state.json')
}

function Get-ReadyRunnerLockPath([string]$Repo) {
    return (Join-Path $Repo '.pipeline-local\ready-finalizer-runner.lock')
}

function New-EmptyReadyRunnerState {
    return [ordered]@{
        version           = 1
        job_id            = ''
        report_rel        = ''
        ready_fingerprint = ''
        job_sha256        = ''
        status            = 'IDLE'
        dry_run_ok        = $false
        apply_result      = ''
        finalizer_commit  = ''
        notify_ok         = $false
        notify_error      = ''
        updated_at        = ''
    }
}

function Read-ReadyRunnerState([string]$Path) {
    $empty = New-EmptyReadyRunnerState
    if (-not (Test-Path -LiteralPath $Path)) { return $empty }
    $raw = Get-Content -LiteralPath $Path -Raw -Encoding UTF8
    if ([string]::IsNullOrWhiteSpace($raw)) { return $empty }
    $obj = $raw | ConvertFrom-Json
    $st = New-EmptyReadyRunnerState
    foreach ($k in @($st.Keys)) {
        if ($null -ne $obj.PSObject.Properties[$k]) { $st[$k] = $obj.$k }
    }
    return $st
}

function Save-ReadyRunnerState {
    param([string]$Path, [hashtable]$State)
    $dir = Split-Path -Parent $Path
    if (-not (Test-Path -LiteralPath $dir)) {
        New-Item -ItemType Directory -Force -Path $dir | Out-Null
    }
    $State['updated_at'] = (Get-Date).ToString('o')
    $tmp = $Path + '.tmp'
    $json = ($State | ConvertTo-Json -Depth 8)
    $utf8 = New-Object System.Text.UTF8Encoding $true
    [System.IO.File]::WriteAllText($tmp, $json + "`n", $utf8)
    if (Test-Path -LiteralPath $Path) { Remove-Item -LiteralPath $Path -Force }
    Move-Item -LiteralPath $tmp -Destination $Path -Force
}

function Enter-ReadyRunnerLock {
    param([string]$LockPath, [int]$TimeoutMs = 8000)
    $dir = Split-Path -Parent $LockPath
    if (-not (Test-Path -LiteralPath $dir)) {
        New-Item -ItemType Directory -Force -Path $dir | Out-Null
    }
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    while ($true) {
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
            if ($sw.ElapsedMilliseconds -ge $TimeoutMs) { throw 'LOCK_BUSY' }
            Start-Sleep -Milliseconds 100
        }
    }
}

function Exit-ReadyRunnerLock($LockStream) {
    if ($null -eq $LockStream) { return }
    try { $LockStream.Close() } catch { }
    try { $LockStream.Dispose() } catch { }
}

function Resolve-KnownFinalizerScript([string]$RepoRoot) {
    $rel = 'scripts/Invoke-PipelineFinalizer.ps1'
    $full = Join-Path $RepoRoot ($rel -replace '/', '\')
    if (-not (Test-Path -LiteralPath $full)) {
        return [pscustomobject]@{ Ok = $false; Path = ''; Reason = 'FINALIZER_SCRIPT_MISSING' }
    }
    $resolved = (Resolve-Path -LiteralPath $full).Path
    $normRepo = Get-FinalizerNormalizedPath $RepoRoot
    $normScript = Get-FinalizerNormalizedPath $resolved
    $prefix = $normRepo + [System.IO.Path]::DirectorySeparatorChar
    if (-not $normScript.StartsWith($prefix, [System.StringComparison]::OrdinalIgnoreCase)) {
        return [pscustomobject]@{ Ok = $false; Path = ''; Reason = 'FINALIZER_SCRIPT_OUTSIDE_REPO' }
    }
    return [pscustomobject]@{ Ok = $true; Path = $resolved; Reason = '' }
}

function Invoke-KnownPipelineFinalizer {
    param(
        [string]$RepoRoot,
        [string]$ReportPath,
        [string]$ExpectedJobId,
        [ValidateSet('DryRun', 'Apply')][string]$Mode,
        [switch]$SkipTelegram,
        [switch]$InjectTelegramFail
    )
    $script = Resolve-KnownFinalizerScript -RepoRoot $RepoRoot
    if (-not $script.Ok) {
        return [pscustomobject]@{
            Ok = $false; ExitCode = 99; Output = ''; Result = ''; Reason = $script.Reason
        }
    }
    $argList = @(
        '-NoProfile', '-ExecutionPolicy', 'Bypass',
        '-File', $script.Path,
        '-ReportPath', $ReportPath,
        '-RepoRoot', $RepoRoot,
        '-ExpectedJobId', $ExpectedJobId
    )
    if ($Mode -eq 'DryRun') { $argList += '-DryRun' }
    else { $argList += '-Apply' }
    if ($SkipTelegram) { $argList += '-SkipTelegram' }
    if ($InjectTelegramFail) { $argList += '-InjectTelegramFail' }

    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    $out = & powershell.exe @argList 2>&1
    $code = $LASTEXITCODE
    $ErrorActionPreference = $prev
    $text = (($out | ForEach-Object { $_.ToString() }) -join "`n")
    $result = ''
    if ($text -match '(?m)^FINALIZER_RESULT=(.+)$') { $result = $Matches[1].Trim() }
    $reason = ''
    if ($text -match '(?m)^REASON=(.+)$') { $reason = $Matches[1].Trim() }
    $commit = ''
    if ($text -match '(?m)^COMMIT=([a-fA-F0-9]{7,40})\s*$') { $commit = $Matches[1].Trim() }
    return [pscustomobject]@{
        Ok       = ($code -eq 0)
        ExitCode = $code
        Output   = $text
        Result   = $result
        Reason   = $reason
        Commit   = $commit
    }
}

function Find-EligibleReadyReports {
    param(
        [string]$RepoRoot,
        [hashtable]$ApprovalState
    )
    $reportsDir = Join-Path $RepoRoot 'docs\reports'
    $eligible = New-Object System.Collections.Generic.List[object]
    if (-not (Test-Path -LiteralPath $reportsDir)) {
        return [pscustomobject]@{ Ok = $false; Reason = 'REPORTS_DIR_MISSING'; Candidates = @() }
    }
    $files = @(Get-ChildItem -LiteralPath $reportsDir -Filter '*.md' -File | Sort-Object FullName)
    foreach ($f in $files) {
        $raw = Get-Content -LiteralPath $f.FullName -Raw -Encoding UTF8
        $parsed = Parse-ReadyForFinalizeReport -ReportText $raw `
            -ExpectedWorkspace $RepoRoot -ExpectedRepo $script:PipelineFinalizerExpectedRepo
        if (-not $parsed.Ok) { continue }
        $jobId = [string]$parsed.Data['job_id']
        $live = Get-LiveJobInboxSha256 -RepoRoot $RepoRoot -JobId $jobId
        if (-not $live.Ok) { continue }
        # DISPATCH-027: publication is authorized by the local decision record, not Telegram.
        if (-not (Get-Command Test-PublicationDecisionAuthorization -ErrorAction SilentlyContinue)) { continue }
        $fp = Get-ReadyFingerprint -Ready $parsed.Data
        $auth = Test-PublicationDecisionAuthorization -RepoRoot $RepoRoot -JobId $jobId `
            -ReadyFingerprint $fp -LiveJobSha256 $live.Sha256
        if (-not $auth.Ok) { continue }
        [void]$eligible.Add([pscustomobject]@{
                ReportPath = $f.FullName
                JobId      = $jobId
                ReadyFp    = $fp
            })
    }
    if ($eligible.Count -eq 0) {
        return [pscustomobject]@{ Ok = $false; Reason = 'NO_ELIGIBLE_READY'; Candidates = @() }
    }
    if ($eligible.Count -gt 1) {
        return [pscustomobject]@{ Ok = $false; Reason = 'MULTIPLE_ELIGIBLE_READY'; Candidates = @($eligible.ToArray()) }
    }
    return [pscustomobject]@{ Ok = $true; Reason = ''; Candidates = @($eligible.ToArray()) }
}

function Send-RunnerBlockedNotification {
    param(
        [string]$JobId,
        [string]$Reason,
        [switch]$ForceFail
    )
    if ($ForceFail) {
        return [pscustomobject]@{ Ok = $false; Reason = 'INJECTED_TELEGRAM_FAIL' }
    }
    try {
        $bot = Get-PipelineEnvValue 'TELEGRAM_BOT_TOKEN'
        $chat = Get-PipelineEnvValue 'TELEGRAM_CHAT_ID'
        if ([string]::IsNullOrWhiteSpace($bot) -or [string]::IsNullOrWhiteSpace($chat)) {
            return [pscustomobject]@{ Ok = $false; Reason = 'TELEGRAM_ENV_MISSING' }
        }
        $mark = [string]([char]0x1F534)
        $safeReason = $Reason
        if ([string]::IsNullOrWhiteSpace($safeReason)) { $safeReason = 'UNKNOWN' }
        if ($safeReason.Length -gt 80) { $safeReason = $safeReason.Substring(0, 80) }
        # UTF-8 via Base64 keeps this script ASCII-parseable on Windows PowerShell 5.1.
        $alphaLine = [System.Text.Encoding]::UTF8.GetString(
            [Convert]::FromBase64String('QWxwaGHjgafnirbms4HjgpLnorroqo3jgZfjgabjgY/jgaDjgZXjgYTjgII=')
        )
        $text = @(
            ($mark + ' Job finalization blocked'),
            ('Job: {0}' -f $JobId),
            ('Reason: {0}' -f $safeReason),
            $alphaLine
        ) -join "`n"
        $resp = Invoke-TelegramApiJson -Token $bot -Method 'sendMessage' -Payload @{
            chat_id                  = $chat
            text                     = $text
            disable_web_page_preview = $true
        }
        if ($resp -and $resp.ok -eq $true) {
            return [pscustomobject]@{ Ok = $true; Reason = '' }
        }
        return [pscustomobject]@{ Ok = $false; Reason = 'TELEGRAM_API_NOT_OK' }
    }
    catch {
        return [pscustomobject]@{ Ok = $false; Reason = 'TELEGRAM_SEND_EXCEPTION' }
    }
    finally {
        $bot = $null
        $chat = $null
    }
}

function Test-SameRunnerAttempt {
    param([hashtable]$State, [string]$JobId, [string]$ReportRel, [string]$ReadyFp, [string]$JobSha)
    if ([string]$State['job_id'] -ne $JobId) { return $false }
    if ([string]$State['report_rel'] -ne $ReportRel) { return $false }
    if ([string]$State['ready_fingerprint'] -ne $ReadyFp) { return $false }
    if ([string]$State['job_sha256'] -ne $JobSha) { return $false }
    return $true
}
