<#
.SYNOPSIS
  Control Plane ↔ Typed Executor bridge helpers (dot-source only).

.DESCRIPTION
  Spool claim/execute/result for typed JSON requests. Fixed mapping to
  scripts/Invoke-TypedExecutor.ps1 only. No request-controlled executable,
  shell, argv, or PowerShell expression-invoke primitives.
#>

Set-StrictMode -Version Latest

$script:TypedBridgeStaleProcessingSec = 900
$script:TypedBridgeDefaultTimeoutSec = 120
$script:TypedBridgeRelEntry = 'scripts/Invoke-TypedExecutor.ps1'
# Optional LocalValidation isolation (live Host uses default spool under RepoRoot).
$script:TypedBridgeSpoolOverride = ''

function Get-TypedBridgeRoot([string]$RepoRoot) {
    if (-not [string]::IsNullOrWhiteSpace($script:TypedBridgeSpoolOverride)) {
        return $script:TypedBridgeSpoolOverride
    }
    $envOverride = [string]$env:TYPED_BRIDGE_SPOOL_OVERRIDE
    if (-not [string]::IsNullOrWhiteSpace($envOverride)) {
        return $envOverride
    }
    return (Join-Path $RepoRoot '.pipeline-local\typed-executor')
}

function Get-TypedBridgeRequestsDir([string]$RepoRoot, [string]$Leaf) {
    return (Join-Path (Get-TypedBridgeRoot $RepoRoot) ("requests\" + $Leaf))
}

function Get-TypedBridgeResultsDir([string]$RepoRoot) {
    return (Join-Path (Get-TypedBridgeRoot $RepoRoot) 'results')
}

function Initialize-TypedBridgeSpool([string]$RepoRoot) {
    foreach ($leaf in @('pending', 'processing', 'done', 'rejected')) {
        $d = Get-TypedBridgeRequestsDir -RepoRoot $RepoRoot -Leaf $leaf
        if (-not (Test-Path -LiteralPath $d)) {
            New-Item -ItemType Directory -Force -Path $d | Out-Null
        }
    }
    $rd = Get-TypedBridgeResultsDir $RepoRoot
    if (-not (Test-Path -LiteralPath $rd)) {
        New-Item -ItemType Directory -Force -Path $rd | Out-Null
    }
}

function Get-TypedBridgeSafeFileName([string]$RequestId) {
    $id = [string]$RequestId
    if ([string]::IsNullOrWhiteSpace($id)) { return '' }
    if ($id -notmatch '^[A-Za-z0-9._-]{8,128}$') { return '' }
    return ($id + '.json')
}

function Protect-TypedBridgeSecrets([string]$Text) {
    if ([string]::IsNullOrWhiteSpace($Text)) { return $Text }
    $botEnv = 'TELEGRAM_' + 'BOT_TOKEN'
    $s = $Text
    $s = $s -replace '(?i)bot\d{6,}:[A-Za-z0-9_-]{20,}', '[REDACTED_BOT_TOKEN]'
    $s = $s -replace ('(?i)' + [regex]::Escape($botEnv) + '\s*=\s*\S+'), ($botEnv + '=[REDACTED]')
    $s = $s -replace '(?i)approval_token\s*[:=]\s*\S+', 'approval_token=[REDACTED]'
    return $s
}

function Write-TypedBridgeResultArtifact {
    param(
        [string]$RepoRoot,
        [string]$RequestId,
        [hashtable]$Payload
    )
    $dir = Get-TypedBridgeResultsDir $RepoRoot
    if (-not (Test-Path -LiteralPath $dir)) {
        New-Item -ItemType Directory -Force -Path $dir | Out-Null
    }
    $name = Get-TypedBridgeSafeFileName $RequestId
    if ([string]::IsNullOrWhiteSpace($name)) {
        $name = ('anon-' + [guid]::NewGuid().ToString('n') + '.json')
    }
    $path = Join-Path $dir $name
    $safe = $Payload
    # Prefer ConvertTo-Json then redact text; Typed Executor already redacts result fields.
    $json = ($safe | ConvertTo-Json -Depth 12)
    $json = Protect-TypedBridgeSecrets $json
    $tmp = $path + '.tmp'
    $utf8 = New-Object System.Text.UTF8Encoding $false
    [System.IO.File]::WriteAllText($tmp, $json + "`n", $utf8)
    Move-Item -LiteralPath $tmp -Destination $path -Force
    return $path
}

function Move-TypedBridgeAtomic {
    param(
        [string]$Source,
        [string]$Destination
    )
    if (-not (Test-Path -LiteralPath $Source)) {
        return [pscustomobject]@{ Ok = $false; Reason = 'SOURCE_MISSING' }
    }
    $destDir = Split-Path -Parent $Destination
    if (-not (Test-Path -LiteralPath $destDir)) {
        New-Item -ItemType Directory -Force -Path $destDir | Out-Null
    }
    if (Test-Path -LiteralPath $Destination) {
        return [pscustomobject]@{ Ok = $false; Reason = 'DEST_EXISTS' }
    }
    try {
        [System.IO.File]::Move($Source, $Destination)
        return [pscustomobject]@{ Ok = $true; Reason = '' }
    }
    catch {
        return [pscustomobject]@{ Ok = $false; Reason = 'MOVE_FAILED' }
    }
}

function Recover-TypedBridgeStaleProcessing {
    param(
        [string]$RepoRoot,
        [int]$StaleSec = 0
    )
    if ($StaleSec -le 0) { $StaleSec = $script:TypedBridgeStaleProcessingSec }
    Initialize-TypedBridgeSpool $RepoRoot
    $proc = Get-TypedBridgeRequestsDir -RepoRoot $RepoRoot -Leaf 'processing'
    $rej = Get-TypedBridgeRequestsDir -RepoRoot $RepoRoot -Leaf 'rejected'
    $now = Get-Date
    $recovered = 0
    foreach ($f in @(Get-ChildItem -LiteralPath $proc -Filter '*.json' -File -ErrorAction SilentlyContinue)) {
        $age = ($now - $f.LastWriteTime).TotalSeconds
        if ($age -lt $StaleSec) { continue }
        if (Get-Command Test-SingleJobExecutionScopeSpoolFile -ErrorAction SilentlyContinue) {
            $scopeSpool = Test-SingleJobExecutionScopeSpoolFile -RepoRoot $RepoRoot -Path $f.FullName
            if (-not [bool]$scopeSpool.Mutate) { continue }
        }
        $dest = Join-Path $rej $f.Name
        if (Test-Path -LiteralPath $dest) {
            $dest = Join-Path $rej ($f.BaseName + '-stale-' + [guid]::NewGuid().ToString('n').Substring(0, 8) + '.json')
        }
        $mv = Move-TypedBridgeAtomic -Source $f.FullName -Destination $dest
        if ($mv.Ok) {
            $recovered++
            $meta = Join-Path $rej ($f.BaseName + '.stale.json')
            $payload = @{
                reason     = 'STALE_PROCESSING'
                request_id = $f.BaseName
                age_sec    = [int]$age
                moved_at   = $now.ToString('o')
            } | ConvertTo-Json -Compress
            Set-Content -LiteralPath $meta -Value (Protect-TypedBridgeSecrets $payload) -Encoding UTF8
        }
    }
    return $recovered
}

function Claim-TypedBridgeNextRequest {
    param([string]$RepoRoot)
    Initialize-TypedBridgeSpool $RepoRoot
    $pending = Get-TypedBridgeRequestsDir -RepoRoot $RepoRoot -Leaf 'pending'
    $proc = Get-TypedBridgeRequestsDir -RepoRoot $RepoRoot -Leaf 'processing'
    $files = @(Get-ChildItem -LiteralPath $pending -Filter '*.json' -File -ErrorAction SilentlyContinue |
        Sort-Object Name)
    foreach ($f in $files) {
        if (Get-Command Test-SingleJobExecutionScopeSpoolFile -ErrorAction SilentlyContinue) {
            $scopeSpool = Test-SingleJobExecutionScopeSpoolFile -RepoRoot $RepoRoot -Path $f.FullName -RequireLiveHash
            if (-not [bool]$scopeSpool.Mutate) { continue }
        }
        $dest = Join-Path $proc $f.Name
        $mv = Move-TypedBridgeAtomic -Source $f.FullName -Destination $dest
        if ($mv.Ok) {
            return [pscustomobject]@{
                Ok           = $true
                Reason       = ''
                RequestPath  = $dest
                RequestFile  = $f.Name
            }
        }
    }
    return [pscustomobject]@{ Ok = $false; Reason = 'NO_PENDING'; RequestPath = ''; RequestFile = '' }
}

function Get-TypedBridgeFixedEntryPath([string]$RepoRoot) {
    $rel = $script:TypedBridgeRelEntry -replace '/', '\'
    $full = Join-Path $RepoRoot $rel
    $normRepo = Get-FinalizerNormalizedPath $RepoRoot
    if (-not (Test-Path -LiteralPath $full)) {
        return [pscustomobject]@{ Ok = $false; Reason = 'ENTRY_MISSING'; Path = '' }
    }
    $norm = Get-FinalizerNormalizedPath (Resolve-Path -LiteralPath $full).Path
    $prefix = $normRepo + [System.IO.Path]::DirectorySeparatorChar
    if (-not $norm.StartsWith($prefix, [System.StringComparison]::OrdinalIgnoreCase)) {
        return [pscustomobject]@{ Ok = $false; Reason = 'ENTRY_OUTSIDE_REPO'; Path = '' }
    }
    # Hard deny any request-influenced path: only exact relative entry
    if (-not $norm.EndsWith('\scripts\Invoke-TypedExecutor.ps1', [System.StringComparison]::OrdinalIgnoreCase)) {
        return [pscustomobject]@{ Ok = $false; Reason = 'ENTRY_NOT_FIXED'; Path = '' }
    }
    return [pscustomobject]@{ Ok = $true; Reason = ''; Path = $norm }
}

function Invoke-TypedBridgeClaimedRequest {
    param(
        [string]$RepoRoot,
        [string]$RequestPath,
        [int]$TimeoutSec = 0
    )
    if ($TimeoutSec -le 0) { $TimeoutSec = $script:TypedBridgeDefaultTimeoutSec }
    $started = Get-Date
    $entry = Get-TypedBridgeFixedEntryPath $RepoRoot
    if (-not $entry.Ok) {
        return [pscustomobject]@{
            Ok = $false; Status = 'FAILED'; Reason = $entry.Reason
            RequestId = ''; ResultPath = ''; ExitCode = 2; Output = ''
        }
    }

    $raw = ''
    $requestId = ''
    try {
        $raw = Get-Content -LiteralPath $RequestPath -Raw -Encoding UTF8
        $obj = $raw | ConvertFrom-Json
        if ($null -ne $obj.request_id) { $requestId = [string]$obj.request_id }
    }
    catch {
        return [pscustomobject]@{
            Ok = $false; Status = 'REJECTED'; Reason = 'REQUEST_JSON_INVALID'
            RequestId = ''; ResultPath = ''; ExitCode = 2; Output = ''
        }
    }
    if ([string]::IsNullOrWhiteSpace($requestId)) {
        $bn = [System.IO.Path]::GetFileNameWithoutExtension($RequestPath)
        $requestId = $bn
    }

    if (Get-Command Update-SingleJobExecutionScopeDispatchGate -ErrorAction SilentlyContinue) {
        $gate = Update-SingleJobExecutionScopeDispatchGate -RepoRoot $RepoRoot
        if ([bool]$gate.Stop) {
            return [pscustomobject]@{
                Ok = $false; Status = 'REJECTED'; Reason = [string]$gate.Reason
                RequestId = $requestId; ResultPath = ''; ExitCode = 4; Output = ''
            }
        }
    }
    # Cap synchronous wait against the same absolute scope deadline (no per-child budget restart).
    if (Get-Command Get-SingleJobExecutionScopeCappedWaitSec -ErrorAction SilentlyContinue) {
        $cap = Get-SingleJobExecutionScopeCappedWaitSec -RequestedSec $TimeoutSec
        if (-not [bool]$cap.Ok -or [int]$cap.WaitSec -le 0) {
            $reason = [string]$cap.Reason
            if ([string]::IsNullOrWhiteSpace($reason)) { $reason = 'DEADLINE_EXCEEDED' }
            return [pscustomobject]@{
                Ok = $false; Status = 'REJECTED'; Reason = $reason
                RequestId = $requestId; ResultPath = ''; ExitCode = 4; Output = ''
            }
        }
        $TimeoutSec = [int]$cap.WaitSec
    }
    $argList = @(
        '-NoProfile', '-ExecutionPolicy', 'Bypass',
        '-File', $entry.Path,
        '-RequestPath', $RequestPath,
        '-RepoRoot', $RepoRoot,
        '-TimeoutSec', "$TimeoutSec"
    )
    # Propagate Host-selected scope as typed params (never from Job body).
    if (Get-Command Get-SingleJobExecutionScopeSnapshot -ErrorAction SilentlyContinue) {
        $snap = Get-SingleJobExecutionScopeSnapshot
        if ([bool]$snap.Active) {
            if ([string]::IsNullOrWhiteSpace([string]$snap.JobId) -or
                [string]::IsNullOrWhiteSpace([string]$snap.ExpectedLiveContentHash)) {
                return [pscustomobject]@{
                    Ok = $false; Status = 'REJECTED'; Reason = 'SINGLE_JOB_SCOPE_INCOMPLETE'
                    RequestId = $requestId; ResultPath = ''; ExitCode = 4; Output = ''
                }
            }
            $argList += @('-SingleJobId', [string]$snap.JobId)
            $argList += @('-ExpectedLiveContentHash', [string]$snap.ExpectedLiveContentHash)
        }
    }
    # Bounded wait via Process handle we started (ownership = in-process handle). No taskkill /T.
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = 'powershell.exe'
    $psi.Arguments = (($argList | ForEach-Object {
                if ($_ -match '\s') { '"{0}"' -f ($_ -replace '"', '\"') } else { $_ }
            }) -join ' ')
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.CreateNoWindow = $true
    $psi.WorkingDirectory = $RepoRoot
    $proc = New-Object System.Diagnostics.Process
    $proc.StartInfo = $psi
    [void]$proc.Start()
    $stdoutTask = $proc.StandardOutput.ReadToEndAsync()
    $stderrTask = $proc.StandardError.ReadToEndAsync()
    $waitMs = [Math]::Max(1, $TimeoutSec) * 1000
    $exited = $proc.WaitForExit($waitMs)
    $code = -1
    $text = ''
    if (-not $exited) {
        try { $proc.Kill() } catch { }
        $confirmed = $proc.WaitForExit(2000)
        $outPart = ''
        $errPart = ''
        try { $outPart = [string]$stdoutTask.Result } catch { }
        try { $errPart = [string]$stderrTask.Result } catch { }
        $text = Protect-TypedBridgeSecrets (($outPart + "`n" + $errPart))
        if (-not $confirmed) {
            $payloadFail = [ordered]@{
                schema_version = 1
                component      = 'typed-executor-bridge'
                request_id     = $requestId
                status         = 'TIMEOUT'
                reason         = 'TYPED_CHILD_STOP_UNCONFIRMED'
                exit_code      = 124
                started_at     = $started.ToString('o')
                finished_at    = (Get-Date).ToString('o')
                executor_entry = $script:TypedBridgeRelEntry
            }
            $rpFail = Write-TypedBridgeResultArtifact -RepoRoot $RepoRoot -RequestId $requestId -Payload $payloadFail
            return [pscustomobject]@{
                Ok = $false; Status = 'TIMEOUT'; Reason = 'TYPED_CHILD_STOP_UNCONFIRMED'
                RequestId = $requestId; ResultPath = $rpFail; ExitCode = 124; Output = $text
            }
        }
        $code = 124
        if ([string]::IsNullOrWhiteSpace($text) -or $text -notmatch '(?m)^TYPED_EXECUTOR_RESULT=') {
            $text = "TYPED_EXECUTOR_RESULT=TIMEOUT`nREASON=TYPED_WAIT_DEADLINE`n" + $text
        }
    }
    else {
        try { $code = [int]$proc.ExitCode } catch { $code = 1 }
        $outPart = ''
        $errPart = ''
        try { $outPart = [string]$stdoutTask.Result } catch { }
        try { $errPart = [string]$stderrTask.Result } catch { }
        $text = Protect-TypedBridgeSecrets (($outPart + "`n" + $errPart))
    }
    try { $proc.Dispose() } catch { }

    $status = 'FAILED'
    $reason = ''
    if ($text -match '(?m)^TYPED_EXECUTOR_RESULT=(.+)$') {
        $status = $Matches[1].Trim()
    }
    if ($text -match '(?m)^REASON=(.+)$') {
        $reason = $Matches[1].Trim()
    }
    $resultObj = $null
    if ($text -match '(?s)-----RESULT_JSON-----\r?\n(.+?)\r?\n-----END-----') {
        try {
            $resultObj = ($Matches[1] | ConvertFrom-Json)
        }
        catch { $resultObj = $null }
    }

    $payload = [ordered]@{
        schema_version = 1
        component      = 'typed-executor-bridge'
        request_id     = $requestId
        status         = $status
        reason         = $reason
        exit_code      = $code
        started_at     = $started.ToString('o')
        finished_at    = (Get-Date).ToString('o')
        executor_entry = $script:TypedBridgeRelEntry
        result         = $resultObj
    }
    $resultPath = Write-TypedBridgeResultArtifact -RepoRoot $RepoRoot -RequestId $requestId -Payload $payload

    $terminalOk = ($status -in @('SUCCEEDED', 'REJECTED', 'DENIED_APPROVAL', 'FAILED', 'TIMEOUT', 'CANCELLED'))
    return [pscustomobject]@{
        Ok         = $terminalOk
        Status     = $status
        Reason     = $reason
        RequestId  = $requestId
        ResultPath = $resultPath
        ExitCode   = $code
        Output     = $text
    }
}

function Complete-TypedBridgeRequest {
    param(
        [string]$RepoRoot,
        [string]$RequestPath,
        [string]$Status
    )
    if (-not (Test-Path -LiteralPath $RequestPath)) { return }
    $name = Split-Path -Leaf $RequestPath
    $leaf = 'done'
    if ($Status -notin @('SUCCEEDED')) { $leaf = 'rejected' }
    # Soft failures still archive under done when executor returned a terminal typed status
    if ($Status -in @('SUCCEEDED', 'REJECTED', 'DENIED_APPROVAL', 'FAILED', 'TIMEOUT', 'CANCELLED')) {
        if ($Status -eq 'SUCCEEDED') { $leaf = 'done' } else { $leaf = 'rejected' }
    }
    $destDir = Get-TypedBridgeRequestsDir -RepoRoot $RepoRoot -Leaf $leaf
    $dest = Join-Path $destDir $name
    if (Test-Path -LiteralPath $dest) {
        $dest = Join-Path $destDir (([System.IO.Path]::GetFileNameWithoutExtension($name)) + '-' + [guid]::NewGuid().ToString('n').Substring(0, 8) + '.json')
    }
    [void](Move-TypedBridgeAtomic -Source $RequestPath -Destination $dest)
}

function Invoke-TypedExecutorBridgeCycle {
    param(
        [string]$RepoRoot,
        [int]$TimeoutSec = 0,
        [int]$StaleSec = 0,
        [switch]$SkipRecover
    )
    Initialize-TypedBridgeSpool $RepoRoot
    $recovered = 0
    if (-not $SkipRecover) {
        $recovered = Recover-TypedBridgeStaleProcessing -RepoRoot $RepoRoot -StaleSec $StaleSec
    }
    $claim = Claim-TypedBridgeNextRequest -RepoRoot $RepoRoot
    if (-not $claim.Ok) {
        return [pscustomobject]@{
            Claimed    = $false
            Recovered  = $recovered
            Status     = 'IDLE'
            Reason     = $claim.Reason
            RequestId  = ''
            ResultPath = ''
        }
    }
    $exec = $null
    try {
        $exec = Invoke-TypedBridgeClaimedRequest -RepoRoot $RepoRoot -RequestPath $claim.RequestPath -TimeoutSec $TimeoutSec
    }
    catch {
        $exec = [pscustomobject]@{
            Ok = $false; Status = 'FAILED'; Reason = 'BRIDGE_EXCEPTION'
            RequestId = [System.IO.Path]::GetFileNameWithoutExtension($claim.RequestFile)
            ResultPath = ''; ExitCode = 1; Output = Protect-TypedBridgeSecrets ([string]$_.Exception.Message)
        }
        try {
            $payload = [ordered]@{
                schema_version = 1
                component      = 'typed-executor-bridge'
                request_id     = $exec.RequestId
                status         = 'FAILED'
                reason         = 'BRIDGE_EXCEPTION'
                detail         = Protect-TypedBridgeSecrets ([string]$_.Exception.Message)
                finished_at    = (Get-Date).ToString('o')
            }
            $exec = [pscustomobject]@{
                Ok = $false; Status = 'FAILED'; Reason = 'BRIDGE_EXCEPTION'
                RequestId = $exec.RequestId
                ResultPath = (Write-TypedBridgeResultArtifact -RepoRoot $RepoRoot -RequestId $exec.RequestId -Payload $payload)
                ExitCode = 1; Output = ''
            }
        }
        catch { }
    }
    Complete-TypedBridgeRequest -RepoRoot $RepoRoot -RequestPath $claim.RequestPath -Status ([string]$exec.Status)
    return [pscustomobject]@{
        Claimed    = $true
        Recovered  = $recovered
        Status     = [string]$exec.Status
        Reason     = [string]$exec.Reason
        RequestId  = [string]$exec.RequestId
        ResultPath = [string]$exec.ResultPath
        ExitCode   = [int]$exec.ExitCode
    }
}

function Submit-TypedBridgePendingRequest {
    param([string]$RepoRoot, [hashtable]$Request)
    Initialize-TypedBridgeSpool $RepoRoot
    $name = Get-TypedBridgeSafeFileName ([string]$Request['request_id'])
    if ([string]::IsNullOrWhiteSpace($name)) {
        return [pscustomobject]@{ Ok = $false; Reason = 'REQUEST_ID_UNSAFE'; Path = '' }
    }
    $path = Join-Path (Get-TypedBridgeRequestsDir -RepoRoot $RepoRoot -Leaf 'pending') $name
    if (Test-Path -LiteralPath $path) {
        return [pscustomobject]@{ Ok = $false; Reason = 'REQUEST_ID_EXISTS'; Path = $path }
    }
    $json = ($Request | ConvertTo-Json -Depth 12)
    $utf8 = New-Object System.Text.UTF8Encoding $false
    [System.IO.File]::WriteAllText($path, $json + "`n", $utf8)
    return [pscustomobject]@{ Ok = $true; Reason = ''; Path = $path; FileName = $name }
}

function Claim-TypedBridgeSpecificRequest {
    param([string]$RepoRoot, [string]$PendingPath)
    if (-not (Test-Path -LiteralPath $PendingPath)) {
        return [pscustomobject]@{ Ok = $false; Reason = 'PENDING_MISSING'; RequestPath = '' }
    }
    if (Get-Command Test-SingleJobExecutionScopeSpoolFile -ErrorAction SilentlyContinue) {
        $scopeSpool = Test-SingleJobExecutionScopeSpoolFile -RepoRoot $RepoRoot -Path $PendingPath -RequireLiveHash
        if (-not [bool]$scopeSpool.Mutate) {
            return [pscustomobject]@{ Ok = $false; Reason = [string]$scopeSpool.Code; RequestPath = '' }
        }
    }
    $name = Split-Path -Leaf $PendingPath
    $dest = Join-Path (Get-TypedBridgeRequestsDir -RepoRoot $RepoRoot -Leaf 'processing') $name
    $mv = Move-TypedBridgeAtomic -Source $PendingPath -Destination $dest
    if (-not $mv.Ok) {
        return [pscustomobject]@{ Ok = $false; Reason = 'CLAIM_MOVE_FAILED'; RequestPath = '' }
    }
    return [pscustomobject]@{ Ok = $true; Reason = ''; RequestPath = $dest; RequestFile = $name }
}

function Get-TypedBridgeOtherPendingCount {
    param([string]$RepoRoot, [string]$ExceptPath)
    $pending = Get-TypedBridgeRequestsDir -RepoRoot $RepoRoot -Leaf 'pending'
    $n = 0
    $names = New-Object System.Collections.Generic.List[string]
    foreach ($f in @(Get-ChildItem -LiteralPath $pending -Filter '*.json' -File -ErrorAction SilentlyContinue)) {
        if ($f.FullName -eq $ExceptPath) { continue }
        $n++
        [void]$names.Add($f.Name)
    }
    return [pscustomobject]@{ Count = $n; Names = $names }
}