<#
.SYNOPSIS
  Control Plane ↔ Agent Adapter Core bridge helpers (dot-source only).

.DESCRIPTION
  Host-facing Agent Task spool claim/execute/result. Invokes ONLY
  scripts/Invoke-AgentAdapterCore.ps1 — never Cursor/Codex/Dots executables.
  Fairness model: bounded child process + polled lifecycle so Telegram receive
  and Typed Executor cycles continue while a long agent worker runs.
#>

Set-StrictMode -Version Latest

$script:AgentTaskBridgeStaleProcessingSec = 900
$script:AgentTaskBridgeDefaultTimeoutSec = 600
$script:AgentTaskBridgeMaxRequestBytes = 262144
$script:AgentTaskBridgeRelEntry = 'scripts/Invoke-AgentAdapterCore.ps1'
# Optional LocalValidation isolation (live Host uses default spool under RepoRoot).
$script:AgentTaskBridgeSpoolOverride = ''

function Get-AgentTaskBridgeRoot([string]$RepoRoot) {
    if (-not [string]::IsNullOrWhiteSpace($script:AgentTaskBridgeSpoolOverride)) {
        return $script:AgentTaskBridgeSpoolOverride
    }
    $envOverride = [string]$env:AGENT_TASK_BRIDGE_SPOOL_OVERRIDE
    if (-not [string]::IsNullOrWhiteSpace($envOverride)) {
        return $envOverride
    }
    return (Join-Path $RepoRoot '.pipeline-local\agent-tasks')
}

function Get-AgentTaskBridgeRequestsDir([string]$RepoRoot, [string]$Leaf) {
    return (Join-Path (Get-AgentTaskBridgeRoot $RepoRoot) $Leaf)
}

function Get-AgentTaskBridgeResultsDir([string]$RepoRoot) {
    return (Join-Path (Get-AgentTaskBridgeRoot $RepoRoot) 'results')
}

function Get-AgentTaskBridgeAuditDir([string]$RepoRoot) {
    return (Join-Path (Get-AgentTaskBridgeRoot $RepoRoot) 'audit')
}

function Get-AgentTaskBridgeActivePath([string]$RepoRoot) {
    return (Join-Path (Get-AgentTaskBridgeRoot $RepoRoot) 'active.json')
}

function Initialize-AgentTaskBridgeSpool([string]$RepoRoot) {
    foreach ($leaf in @('pending', 'processing', 'done', 'rejected', 'results', 'audit')) {
        $d = Get-AgentTaskBridgeRequestsDir -RepoRoot $RepoRoot -Leaf $leaf
        if (-not (Test-Path -LiteralPath $d)) {
            New-Item -ItemType Directory -Force -Path $d | Out-Null
        }
    }
}

function Get-AgentTaskBridgeSafeFileName([string]$RequestId) {
    $id = [string]$RequestId
    if ([string]::IsNullOrWhiteSpace($id)) { return '' }
    if ($id -notmatch '^[A-Za-z0-9._-]{8,128}$') { return '' }
    return ($id + '.json')
}

function Protect-AgentTaskBridgeSecrets([string]$Text) {
    if ([string]::IsNullOrWhiteSpace($Text)) { return $Text }
    $botEnv = 'TELEGRAM_' + 'BOT_TOKEN'
    $s = $Text
    $s = $s -replace '(?i)bot\d{6,}:[A-Za-z0-9_-]{20,}', '[REDACTED_BOT_TOKEN]'
    $s = $s -replace ('(?i)' + [regex]::Escape($botEnv) + '\s*=\s*\S+'), ($botEnv + '=[REDACTED]')
    $s = $s -replace '(?i)(CURSOR_API_KEY|API_TOKEN|PASSWORD)\s*=\s*\S+', '$1=[REDACTED]'
    $s = $s -replace '(?i)approval_token\s*[:=]\s*\S+', 'approval_token=[REDACTED]'
    return $s
}

function Move-AgentTaskBridgeAtomic {
    param([string]$Source, [string]$Destination)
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

function Write-AgentTaskBridgeResultArtifact {
    param(
        [string]$RepoRoot,
        [string]$RequestId,
        [hashtable]$Payload,
        [switch]$AllowOverwrite
    )
    $dir = Get-AgentTaskBridgeResultsDir $RepoRoot
    if (-not (Test-Path -LiteralPath $dir)) {
        New-Item -ItemType Directory -Force -Path $dir | Out-Null
    }
    $name = Get-AgentTaskBridgeSafeFileName $RequestId
    if ([string]::IsNullOrWhiteSpace($name)) {
        $name = ('anon-' + [guid]::NewGuid().ToString('n') + '.json')
    }
    $path = Join-Path $dir $name
    if ((Test-Path -LiteralPath $path) -and -not $AllowOverwrite) {
        return [pscustomobject]@{ Ok = $false; Reason = 'TERMINAL_OVERWRITE_REJECTED'; Path = $path }
    }
    $json = Protect-AgentTaskBridgeSecrets (($Payload | ConvertTo-Json -Depth 12))
    $tmp = $path + '.tmp'
    $utf8 = New-Object System.Text.UTF8Encoding $false
    [System.IO.File]::WriteAllText($tmp, $json + "`n", $utf8)
    Move-Item -LiteralPath $tmp -Destination $path -Force
    return [pscustomobject]@{ Ok = $true; Reason = ''; Path = $path }
}

function Write-AgentTaskBridgeAuditLine {
    param([string]$RepoRoot, [hashtable]$Record)
    $dir = Get-AgentTaskBridgeAuditDir $RepoRoot
    if (-not (Test-Path -LiteralPath $dir)) {
        New-Item -ItemType Directory -Force -Path $dir | Out-Null
    }
    $path = Join-Path $dir 'audit.jsonl'
    $safe = Protect-AgentTaskBridgeSecrets (($Record | ConvertTo-Json -Compress -Depth 8))
    Add-Content -LiteralPath $path -Value $safe -Encoding UTF8
}

function Read-AgentTaskBridgeActive([string]$RepoRoot) {
    $path = Get-AgentTaskBridgeActivePath $RepoRoot
    if (-not (Test-Path -LiteralPath $path)) { return $null }
    try {
        return (Get-Content -LiteralPath $path -Raw -Encoding UTF8 | ConvertFrom-Json)
    }
    catch { return $null }
}

function Save-AgentTaskBridgeActive {
    param([string]$RepoRoot, $State)
    $path = Get-AgentTaskBridgeActivePath $RepoRoot
    $utf8 = New-Object System.Text.UTF8Encoding $false
    if ($null -eq $State) {
        if (Test-Path -LiteralPath $path) { Remove-Item -Force -LiteralPath $path -ErrorAction SilentlyContinue }
        return
    }
    $tmp = $path + '.tmp'
    [System.IO.File]::WriteAllText($tmp, (($State | ConvertTo-Json -Depth 8) + "`n"), $utf8)
    Move-Item -LiteralPath $tmp -Destination $path -Force
}

function Get-AgentTaskBridgeProcessCommandLine([int]$ProcessId) {
    if ($ProcessId -le 0) { return '' }
    try {
        $row = Get-CimInstance -ClassName Win32_Process -Filter ("ProcessId={0}" -f $ProcessId) -ErrorAction Stop
        if ($null -eq $row) { return '' }
        return [string]$row.CommandLine
    }
    catch { return '' }
}

function Test-AgentTaskBridgeOwnedActiveIdentity {
    <#
      Prove the live process is the same child this bridge started.
      Requires job_id + request_id + entry + process_start_time_utc (+ pid).
      PID alone is never sufficient. Missing evidence => not owned (do not kill).
    #>
    param(
        $Active,
        [string]$ExpectedJobId = ''
    )
    if ($null -eq $Active) {
        return [pscustomobject]@{ Owned = $false; Reason = 'NO_ACTIVE'; Certainty = 'ABSENT'; Pid = 0 }
    }
    $pidVal = 0
    try { $pidVal = [int]$Active.pid } catch { $pidVal = 0 }
    $jobId = ''
    if ($null -ne $Active.PSObject.Properties['job_id']) { $jobId = [string]$Active.job_id }
    $requestId = ''
    if ($null -ne $Active.PSObject.Properties['request_id']) { $requestId = [string]$Active.request_id }
    $entry = ''
    if ($null -ne $Active.PSObject.Properties['entry']) { $entry = [string]$Active.entry }
    $startUtc = ''
    if ($null -ne $Active.PSObject.Properties['process_start_time_utc']) { $startUtc = [string]$Active.process_start_time_utc }
    if ($pidVal -le 0 -or [string]::IsNullOrWhiteSpace($jobId) -or [string]::IsNullOrWhiteSpace($requestId) -or
        [string]::IsNullOrWhiteSpace($entry) -or [string]::IsNullOrWhiteSpace($startUtc)) {
        return [pscustomobject]@{
            Owned = $false; Reason = 'OWNERSHIP_EVIDENCE_INCOMPLETE'; Certainty = 'UNKNOWN'; Pid = $pidVal
        }
    }
    $expectJob = if ($null -eq $ExpectedJobId) { '' } else { $ExpectedJobId.Trim() }
    if (-not [string]::IsNullOrWhiteSpace($expectJob) -and ($jobId.Trim() -cne $expectJob)) {
        return [pscustomobject]@{
            Owned = $false; Reason = 'FOREIGN_ACTIVE'; Certainty = 'CONFIRMED_FOREIGN'; Pid = $pidVal; JobId = $jobId
        }
    }
    $recordedStart = $null
    try { $recordedStart = [datetime]::Parse($startUtc, $null, [System.Globalization.DateTimeStyles]::RoundtripKind).ToUniversalTime() }
    catch {
        return [pscustomobject]@{
            Owned = $false; Reason = 'OWNERSHIP_START_TIME_UNPARSEABLE'; Certainty = 'UNKNOWN'; Pid = $pidVal
        }
    }
    $proc = $null
    try { $proc = Get-Process -Id $pidVal -ErrorAction Stop } catch { $proc = $null }
    if ($null -eq $proc) {
        return [pscustomobject]@{
            Owned = $false; Reason = 'PROCESS_NOT_RUNNING'; Certainty = 'CONFIRMED_ABSENT'; Pid = $pidVal; JobId = $jobId
        }
    }
    $liveStart = $null
    try { $liveStart = $proc.StartTime.ToUniversalTime() } catch {
        return [pscustomobject]@{
            Owned = $false; Reason = 'PROCESS_START_TIME_UNAVAILABLE'; Certainty = 'UNKNOWN'; Pid = $pidVal
        }
    }
    $skewSec = [Math]::Abs(($liveStart - $recordedStart).TotalSeconds)
    if ($skewSec -gt 1.5) {
        return [pscustomobject]@{
            Owned = $false; Reason = 'PROCESS_START_TIME_MISMATCH'; Certainty = 'CONFIRMED_MISMATCH'; Pid = $pidVal
        }
    }
    $cmd = Get-AgentTaskBridgeProcessCommandLine -ProcessId $pidVal
    if ([string]::IsNullOrWhiteSpace($cmd)) {
        return [pscustomobject]@{
            Owned = $false; Reason = 'PROCESS_CMDLINE_UNAVAILABLE'; Certainty = 'UNKNOWN'; Pid = $pidVal
        }
    }
    $entryLeaf = [System.IO.Path]::GetFileName(($entry -replace '/', '\'))
    $entryNorm = ($entry -replace '/', '\').Trim()
    $cmdNorm = $cmd
    $entryHit = $false
    if (-not [string]::IsNullOrWhiteSpace($entryLeaf) -and $cmdNorm.IndexOf($entryLeaf, [StringComparison]::OrdinalIgnoreCase) -ge 0) {
        $entryHit = $true
    }
    if (-not $entryHit -and -not [string]::IsNullOrWhiteSpace($entryNorm) -and
        $cmdNorm.IndexOf($entryNorm, [StringComparison]::OrdinalIgnoreCase) -ge 0) {
        $entryHit = $true
    }
    if (-not $entryHit) {
        return [pscustomobject]@{
            Owned = $false; Reason = 'PROCESS_ENTRY_MISMATCH'; Certainty = 'CONFIRMED_MISMATCH'; Pid = $pidVal
        }
    }
    if ($cmdNorm.IndexOf($requestId, [StringComparison]::OrdinalIgnoreCase) -lt 0) {
        $reqPath = ''
        if ($null -ne $Active.PSObject.Properties['request_path']) { $reqPath = [string]$Active.request_path }
        if ([string]::IsNullOrWhiteSpace($reqPath) -or
            $cmdNorm.IndexOf($reqPath, [StringComparison]::OrdinalIgnoreCase) -lt 0) {
            # RequestPath may be shortened in cmdline; require at least leaf.
            $reqLeaf = ''
            if (-not [string]::IsNullOrWhiteSpace($reqPath)) {
                $reqLeaf = [System.IO.Path]::GetFileName($reqPath)
            }
            if ([string]::IsNullOrWhiteSpace($reqLeaf) -or
                $cmdNorm.IndexOf($reqLeaf, [StringComparison]::OrdinalIgnoreCase) -lt 0) {
                return [pscustomobject]@{
                    Owned = $false; Reason = 'PROCESS_REQUEST_MISMATCH'; Certainty = 'CONFIRMED_MISMATCH'; Pid = $pidVal
                }
            }
        }
    }
    return [pscustomobject]@{
        Owned = $true; Reason = 'OWNED'; Certainty = 'CONFIRMED_OWNED'; Pid = $pidVal; JobId = $jobId; RequestId = $requestId
    }
}

function Wait-AgentTaskBridgeProcessExit {
    param([int]$ProcessId, [string]$ProcessStartTimeUtc = '', [int]$TimeoutMs = 2000)
    if ($ProcessId -le 0) { return [pscustomobject]@{ Exited = $true; Reason = 'NO_PID' } }
    $deadline = [datetime]::UtcNow.AddMilliseconds([Math]::Max(0, $TimeoutMs))
    do {
        $alive = $false
        $proc = $null
        try { $proc = Get-Process -Id $ProcessId -ErrorAction Stop; $alive = $true } catch { $alive = $false }
        if (-not $alive) {
            return [pscustomobject]@{ Exited = $true; Reason = 'PROCESS_GONE' }
        }
        if (-not [string]::IsNullOrWhiteSpace($ProcessStartTimeUtc)) {
            try {
                $recorded = [datetime]::Parse($ProcessStartTimeUtc, $null, [System.Globalization.DateTimeStyles]::RoundtripKind).ToUniversalTime()
                $live = $proc.StartTime.ToUniversalTime()
                if ([Math]::Abs(($live - $recorded).TotalSeconds) -gt 1.5) {
                    # PID recycled — original child is gone.
                    return [pscustomobject]@{ Exited = $true; Reason = 'PID_RECYCLED_ORIGINAL_GONE' }
                }
            }
            catch { }
        }
        if ([datetime]::UtcNow -ge $deadline) { break }
        Start-Sleep -Milliseconds 50
    } while ($true)
    return [pscustomobject]@{ Exited = $false; Reason = 'PROCESS_STILL_ALIVE' }
}

function Stop-AgentTaskBridgeOwnedActiveWorker {
    <#
      Stop only when ownership is proven. Never kill FOREIGN/UNKNOWN/incomplete records.
      Success requires confirmed exit of the owned PID identity. Descendants are not claimed.
    #>
    param(
        [string]$RepoRoot,
        [string]$Reason = 'HOST_DEADLINE'
    )
    $active = Read-AgentTaskBridgeActive $RepoRoot
    if ($null -eq $active) {
        return [pscustomobject]@{
            Ok = $true; Status = 'IDLE'; Reason = 'NO_ACTIVE'; Killed = $false; Exited = $true; Owned = $false
        }
    }
    $expectJob = ''
    if (Get-Command Test-SingleJobExecutionScopeActive -ErrorAction SilentlyContinue) {
        if (Test-SingleJobExecutionScopeActive) {
            $snap = Get-SingleJobExecutionScopeSnapshot
            $expectJob = [string]$snap.JobId
        }
    }
    $id = Test-AgentTaskBridgeOwnedActiveIdentity -Active $active -ExpectedJobId $expectJob
    if (-not [bool]$id.Owned) {
        if ([string]$id.Reason -eq 'PROCESS_NOT_RUNNING') {
            # Owned record but process already gone — complete as deadline/timeout without kill.
            $out = ''
            $err = ''
            if ($active.PSObject.Properties['stdout_path'] -and (Test-Path -LiteralPath ([string]$active.stdout_path))) {
                $out = Get-Content -LiteralPath ([string]$active.stdout_path) -Raw -Encoding UTF8 -ErrorAction SilentlyContinue
            }
            if ($active.PSObject.Properties['stderr_path'] -and (Test-Path -LiteralPath ([string]$active.stderr_path))) {
                $err = Get-Content -LiteralPath ([string]$active.stderr_path) -Raw -Encoding UTF8 -ErrorAction SilentlyContinue
            }
            $done = Complete-AgentTaskBridgeActiveWorker -RepoRoot $RepoRoot -Status 'TIMED_OUT' `
                -Reason $Reason -ExitCode 124 -Output ((([string]$out) + "`n" + ([string]$err)))
            return [pscustomobject]@{
                Ok = $true; Status = [string]$done.Status; Reason = $Reason
                Killed = $false; Exited = $true; Owned = $true; RequestId = [string]$done.RequestId
            }
        }
        Write-AgentTaskBridgeAuditLine -RepoRoot $RepoRoot -Record @{
            event = 'owned_stop_skipped'; reason = [string]$id.Reason; certainty = [string]$id.Certainty
        }
        return [pscustomobject]@{
            Ok = $false; Status = 'SKIPPED'; Reason = [string]$id.Reason
            Killed = $false; Exited = $false; Owned = $false; Certainty = [string]$id.Certainty
        }
    }
    $pidVal = [int]$id.Pid
    $startUtc = [string]$active.process_start_time_utc
    try { Stop-Process -Id $pidVal -Force -ErrorAction Stop } catch {
        Write-AgentTaskBridgeAuditLine -RepoRoot $RepoRoot -Record @{
            event = 'owned_stop_failed'; reason = 'STOP_PROCESS_THROW'; pid = $pidVal
        }
        return [pscustomobject]@{
            Ok = $false; Status = 'STOP_FAILED'; Reason = 'STOP_PROCESS_THROW'
            Killed = $false; Exited = $false; Owned = $true; Pid = $pidVal
        }
    }
    $wait = Wait-AgentTaskBridgeProcessExit -ProcessId $pidVal -ProcessStartTimeUtc $startUtc -TimeoutMs 2000
    if (-not [bool]$wait.Exited) {
        Write-AgentTaskBridgeAuditLine -RepoRoot $RepoRoot -Record @{
            event = 'owned_stop_unconfirmed'; reason = [string]$wait.Reason; pid = $pidVal
        }
        return [pscustomobject]@{
            Ok = $false; Status = 'STOP_UNCONFIRMED'; Reason = [string]$wait.Reason
            Killed = $true; Exited = $false; Owned = $true; Pid = $pidVal
        }
    }
    $out = ''
    $err = ''
    if ($active.PSObject.Properties['stdout_path'] -and (Test-Path -LiteralPath ([string]$active.stdout_path))) {
        $out = Get-Content -LiteralPath ([string]$active.stdout_path) -Raw -Encoding UTF8 -ErrorAction SilentlyContinue
    }
    if ($active.PSObject.Properties['stderr_path'] -and (Test-Path -LiteralPath ([string]$active.stderr_path))) {
        $err = Get-Content -LiteralPath ([string]$active.stderr_path) -Raw -Encoding UTF8 -ErrorAction SilentlyContinue
    }
    $done = Complete-AgentTaskBridgeActiveWorker -RepoRoot $RepoRoot -Status 'TIMED_OUT' `
        -Reason $Reason -ExitCode 124 -Output ((([string]$out) + "`n" + ([string]$err)))
    Write-AgentTaskBridgeAuditLine -RepoRoot $RepoRoot -Record @{
        event = 'owned_stop_verified'; reason = $Reason; pid = $pidVal; exit_check = [string]$wait.Reason
    }
    return [pscustomobject]@{
        Ok = $true; Status = [string]$done.Status; Reason = $Reason
        Killed = $true; Exited = $true; Owned = $true; RequestId = [string]$done.RequestId; Pid = $pidVal
    }
}

function Get-AgentTaskBridgeFixedEntryPath([string]$RepoRoot) {
    $rel = $script:AgentTaskBridgeRelEntry -replace '/', '\'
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
    if (-not $norm.EndsWith('\scripts\Invoke-AgentAdapterCore.ps1', [System.StringComparison]::OrdinalIgnoreCase)) {
        return [pscustomobject]@{ Ok = $false; Reason = 'ENTRY_NOT_FIXED'; Path = '' }
    }
    return [pscustomobject]@{ Ok = $true; Reason = ''; Path = $norm }
}

function Recover-AgentTaskBridgeStaleProcessing {
    param(
        [string]$RepoRoot,
        [int]$StaleSec = 0
    )
    if ($StaleSec -le 0) { $StaleSec = $script:AgentTaskBridgeStaleProcessingSec }
    Initialize-AgentTaskBridgeSpool $RepoRoot
    $active = Read-AgentTaskBridgeActive $RepoRoot
    $activePath = ''
    if ($null -ne $active -and $null -ne $active.PSObject.Properties['request_path']) {
        $activePath = [string]$active.request_path
    }
    $proc = Get-AgentTaskBridgeRequestsDir -RepoRoot $RepoRoot -Leaf 'processing'
    $rej = Get-AgentTaskBridgeRequestsDir -RepoRoot $RepoRoot -Leaf 'rejected'
    $now = Get-Date
    $recovered = 0
    foreach ($f in @(Get-ChildItem -LiteralPath $proc -Filter '*.json' -File -ErrorAction SilentlyContinue)) {
        # Skip the currently owned in-flight request (polled separately)
        if (-not [string]::IsNullOrWhiteSpace($activePath)) {
            $ap = Get-FinalizerNormalizedPath $activePath
            $fp = Get-FinalizerNormalizedPath $f.FullName
            if ($ap -eq $fp) { continue }
        }
        $age = ($now - $f.LastWriteTime).TotalSeconds
        if ($age -lt $StaleSec) { continue }
        # Scope first: never move/write results for nonselected or unreadable affiliation.
        if (Get-Command Test-SingleJobExecutionScopeSpoolFile -ErrorAction SilentlyContinue) {
            $scopeSpool = Test-SingleJobExecutionScopeSpoolFile -RepoRoot $RepoRoot -Path $f.FullName
            if (-not [bool]$scopeSpool.Mutate) { continue }
        }
        $dest = Join-Path $rej $f.Name
        if (Test-Path -LiteralPath $dest) {
            $dest = Join-Path $rej ($f.BaseName + '-stale-' + [guid]::NewGuid().ToString('n').Substring(0, 8) + '.json')
        }
        $mv = Move-AgentTaskBridgeAtomic -Source $f.FullName -Destination $dest
        if ($mv.Ok) {
            $recovered++
            $meta = Join-Path $rej ($f.BaseName + '.stale.json')
            $payload = Protect-AgentTaskBridgeSecrets ((@{
                        reason     = 'STALE_PROCESSING'
                        request_id = $f.BaseName
                        age_sec    = [int]$age
                        moved_at   = $now.ToString('o')
                    } | ConvertTo-Json -Compress))
            Set-Content -LiteralPath $meta -Value $payload -Encoding UTF8
            Write-AgentTaskBridgeAuditLine -RepoRoot $RepoRoot -Record @{
                event = 'stale_recover'; request_id = $f.BaseName; age_sec = [int]$age
            }
        }
    }
    return $recovered
}

function Claim-AgentTaskBridgeNextRequest {
    param([string]$RepoRoot)
    Initialize-AgentTaskBridgeSpool $RepoRoot
    $pending = Get-AgentTaskBridgeRequestsDir -RepoRoot $RepoRoot -Leaf 'pending'
    $proc = Get-AgentTaskBridgeRequestsDir -RepoRoot $RepoRoot -Leaf 'processing'
    $files = @(Get-ChildItem -LiteralPath $pending -Filter '*.json' -File -ErrorAction SilentlyContinue |
        Sort-Object Name)
    foreach ($f in $files) {
        # Scope before size reject / claim so nonselected pending stays byte-identical.
        if (Get-Command Test-SingleJobExecutionScopeSpoolFile -ErrorAction SilentlyContinue) {
            $scopeSpool = Test-SingleJobExecutionScopeSpoolFile -RepoRoot $RepoRoot -Path $f.FullName -RequireLiveHash
            if (-not [bool]$scopeSpool.Mutate) { continue }
        }
        if ($f.Length -gt $script:AgentTaskBridgeMaxRequestBytes) {
            $rej = Join-Path (Get-AgentTaskBridgeRequestsDir -RepoRoot $RepoRoot -Leaf 'rejected') $f.Name
            if (-not (Test-Path -LiteralPath $rej)) {
                [void](Move-AgentTaskBridgeAtomic -Source $f.FullName -Destination $rej)
                Write-AgentTaskBridgeResultArtifact -RepoRoot $RepoRoot -RequestId $f.BaseName -Payload @{
                    schema_version = 1
                    component      = 'agent-task-bridge'
                    request_id     = $f.BaseName
                    status         = 'REJECTED'
                    reason         = 'REQUEST_TOO_LARGE'
                    finished_at    = (Get-Date).ToString('o')
                } | Out-Null
            }
            continue
        }
        $dest = Join-Path $proc $f.Name
        $mv = Move-AgentTaskBridgeAtomic -Source $f.FullName -Destination $dest
        if ($mv.Ok) {
            return [pscustomobject]@{
                Ok          = $true
                Reason      = ''
                RequestPath = $dest
                RequestFile = $f.Name
            }
        }
    }
    return [pscustomobject]@{ Ok = $false; Reason = 'NO_PENDING'; RequestPath = ''; RequestFile = '' }
}

function Complete-AgentTaskBridgeRequest {
    param(
        [string]$RepoRoot,
        [string]$RequestPath,
        [string]$Status
    )
    if (-not (Test-Path -LiteralPath $RequestPath)) { return }
    $name = Split-Path -Leaf $RequestPath
    $leaf = 'rejected'
    if ($Status -eq 'SUCCEEDED') { $leaf = 'done' }
    $destDir = Get-AgentTaskBridgeRequestsDir -RepoRoot $RepoRoot -Leaf $leaf
    $dest = Join-Path $destDir $name
    if (Test-Path -LiteralPath $dest) {
        $dest = Join-Path $destDir (([System.IO.Path]::GetFileNameWithoutExtension($name)) + '-' + [guid]::NewGuid().ToString('n').Substring(0, 8) + '.json')
    }
    [void](Move-AgentTaskBridgeAtomic -Source $RequestPath -Destination $dest)
}

function Start-AgentTaskBridgeWorker {
    param(
        [string]$RepoRoot,
        [string]$RequestPath,
        [int]$TimeoutSec = 0
    )
    if ($TimeoutSec -le 0) { $TimeoutSec = $script:AgentTaskBridgeDefaultTimeoutSec }
    if (Get-Command Get-SingleJobExecutionScopeCappedWaitSec -ErrorAction SilentlyContinue) {
        $cap = Get-SingleJobExecutionScopeCappedWaitSec -RequestedSec $TimeoutSec
        if (-not [bool]$cap.Ok -or [int]$cap.WaitSec -le 0) {
            $reason = [string]$cap.Reason
            if ([string]::IsNullOrWhiteSpace($reason)) { $reason = 'DEADLINE_EXCEEDED' }
            return [pscustomobject]@{ Ok = $false; Reason = $reason; Pid = 0; RequestId = '' }
        }
        $TimeoutSec = [int]$cap.WaitSec
    }
    if (Get-Command Update-SingleJobExecutionScopeDispatchGate -ErrorAction SilentlyContinue) {
        $gate = Update-SingleJobExecutionScopeDispatchGate -RepoRoot $RepoRoot
        if ([bool]$gate.Stop) {
            return [pscustomobject]@{ Ok = $false; Reason = [string]$gate.Reason; Pid = 0; RequestId = '' }
        }
    }
    if (Get-Command Test-SingleJobExecutionScopeForeignActiveWorker -ErrorAction SilentlyContinue) {
        $foreign = Test-SingleJobExecutionScopeForeignActiveWorker -RepoRoot $RepoRoot
        if ([bool]$foreign.Blocked) {
            return [pscustomobject]@{ Ok = $false; Reason = [string]$foreign.Reason; Pid = 0; RequestId = '' }
        }
    }
    $entry = Get-AgentTaskBridgeFixedEntryPath $RepoRoot
    if (-not $entry.Ok) {
        return [pscustomobject]@{ Ok = $false; Reason = $entry.Reason; Pid = 0 }
    }

    $requestId = ''
    $jobId = ''
    try {
        $raw = Get-Content -LiteralPath $RequestPath -Raw -Encoding UTF8
        $obj = $raw | ConvertFrom-Json
        # StrictMode: optional fields (e.g. DISCOVER without job_id) must use PSObject.Properties.
        if ($null -ne $obj.PSObject.Properties['request_id']) { $requestId = [string]$obj.request_id }
        if ($null -ne $obj.PSObject.Properties['job_id']) { $jobId = [string]$obj.job_id }
        # Fail-closed: must be Agent Adapter Core ops only (contract shape)
        $op = ''
        if ($null -ne $obj.PSObject.Properties['operation']) { $op = [string]$obj.operation }
        if ($op -notin @('DISCOVER_CAPABILITIES', 'START_TASK', 'GET_TASK_STATUS', 'GET_TASK_RESULT', 'CANCEL_TASK')) {
            return [pscustomobject]@{ Ok = $false; Reason = 'UNKNOWN_OPERATION'; Pid = 0; RequestId = $requestId }
        }
        if ($raw -match '(?i)"(command|shell|argv|executable|executable_path|script_path|cwd_override|cursor_api_key)"\s*:') {
            return [pscustomobject]@{ Ok = $false; Reason = 'FORBIDDEN_FIELD'; Pid = 0; RequestId = $requestId }
        }
    }
    catch {
        return [pscustomobject]@{ Ok = $false; Reason = 'REQUEST_JSON_INVALID'; Pid = 0; RequestId = '' }
    }
    if ([string]::IsNullOrWhiteSpace($requestId)) {
        $requestId = [System.IO.Path]::GetFileNameWithoutExtension($RequestPath)
    }
    if (Get-Command Test-SingleJobExecutionScopeAllowsLiveJob -ErrorAction SilentlyContinue) {
        if (Test-SingleJobExecutionScopeActive) {
            $scopeLive = Test-SingleJobExecutionScopeAllowsLiveJob -RepoRoot $RepoRoot -JobId $jobId
            if (-not $scopeLive.Allowed) {
                return [pscustomobject]@{ Ok = $false; Reason = [string]$scopeLive.Code; Pid = 0; RequestId = $requestId }
            }
        }
    }

    $audit = Get-AgentTaskBridgeAuditDir $RepoRoot
    $outPath = Join-Path $audit ($requestId + '.stdout.txt')
    $errPath = Join-Path $audit ($requestId + '.stderr.txt')

    # Windows PowerShell 5.1: use Arguments string (ArgumentList is .NET 5+)
    $arg = '-NoProfile -ExecutionPolicy Bypass -File "{0}" -RequestPath "{1}" -RepoRoot "{2}"' -f `
        $entry.Path, $RequestPath, $RepoRoot
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = 'powershell.exe'
    $psi.Arguments = $arg
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.CreateNoWindow = $true
    $psi.WorkingDirectory = $RepoRoot

    $proc = New-Object System.Diagnostics.Process
    $proc.StartInfo = $psi
    [void]$proc.Start()

    # Async drain to files so Host cycle is non-blocking
    $stdoutTask = $proc.StandardOutput.ReadToEndAsync()
    $stderrTask = $proc.StandardError.ReadToEndAsync()

    $procStartUtc = ''
    try { $procStartUtc = $proc.StartTime.ToUniversalTime().ToString('o') } catch { $procStartUtc = '' }
    if ([string]::IsNullOrWhiteSpace($procStartUtc)) {
        try { $proc.Kill() } catch { }
        return [pscustomobject]@{ Ok = $false; Reason = 'PROCESS_START_TIME_UNAVAILABLE'; Pid = 0; RequestId = $requestId }
    }

    $state = [ordered]@{
        schema_version          = 1
        request_id              = $requestId
        request_path            = $RequestPath
        job_id                  = $jobId
        pid                     = $proc.Id
        started_at              = (Get-Date).ToString('o')
        process_start_time_utc  = $procStartUtc
        timeout_sec             = $TimeoutSec
        stdout_path             = $outPath
        stderr_path             = $errPath
        entry                   = $script:AgentTaskBridgeRelEntry
        # Poll re-attaches by ownership proof (pid + start time + entry + request), not PID alone.
    }
    Save-AgentTaskBridgeActive -RepoRoot $RepoRoot -State $state

    # Persist async reader completions on a background runspace so Host can return immediately.
    $runspace = [runspacefactory]::CreateRunspace()
    $runspace.Open()
    $ps = [powershell]::Create()
    $ps.Runspace = $runspace
    [void]$ps.AddScript({
            param($StdoutTask, $StderrTask, $OutPath, $ErrPath, $Proc)
            try {
                $out = [string]$StdoutTask.Result
                $err = [string]$StderrTask.Result
                $utf8 = New-Object System.Text.UTF8Encoding $false
                [System.IO.File]::WriteAllText($OutPath, $out, $utf8)
                [System.IO.File]::WriteAllText($ErrPath, $err, $utf8)
                if (-not $Proc.HasExited) { [void]$Proc.WaitForExit(10) }
            }
            catch { }
        }).AddArgument($stdoutTask).AddArgument($stderrTask).AddArgument($outPath).AddArgument($errPath).AddArgument($proc)
    [void]$ps.BeginInvoke()

    Write-AgentTaskBridgeAuditLine -RepoRoot $RepoRoot -Record @{
        event = 'worker_started'; request_id = $requestId; pid = $proc.Id; timeout_sec = $TimeoutSec
    }

    return [pscustomobject]@{
        Ok        = $true
        Reason    = ''
        Pid       = $proc.Id
        RequestId = $requestId
    }
}

function Complete-AgentTaskBridgeActiveWorker {
    param(
        [string]$RepoRoot,
        [string]$Status,
        [string]$Reason,
        [int]$ExitCode,
        [string]$Output
    )
    $active = Read-AgentTaskBridgeActive $RepoRoot
    if ($null -eq $active) {
        return [pscustomobject]@{ Ok = $false; Status = $Status; Reason = 'NO_ACTIVE'; RequestId = ''; ResultPath = '' }
    }
    $requestId = [string]$active.request_id
    $requestPath = [string]$active.request_path
    $text = Protect-AgentTaskBridgeSecrets $Output

    $coreStatus = $Status
    $coreReason = $Reason
    if ($text -match '(?m)^AGENT_ADAPTER_RESULT=(.+)$') {
        $coreStatus = $Matches[1].Trim()
    }
    if ($text -match '(?m)^REASON=(.+)$') {
        $coreReason = $Matches[1].Trim()
    }
    $resultObj = $null
    if ($text -match '(?s)-----RESULT_JSON-----\r?\n(.+?)\r?\n-----END-----') {
        try { $resultObj = ($Matches[1] | ConvertFrom-Json) } catch { $resultObj = $null }
    }

    $payload = [ordered]@{
        schema_version = 1
        component      = 'agent-task-bridge'
        request_id     = $requestId
        status         = $coreStatus
        reason         = $coreReason
        exit_code      = $ExitCode
        started_at     = [string]$active.started_at
        finished_at    = (Get-Date).ToString('o')
        core_entry     = $script:AgentTaskBridgeRelEntry
        result         = $resultObj
    }
    $wr = Write-AgentTaskBridgeResultArtifact -RepoRoot $RepoRoot -RequestId $requestId -Payload $payload
    Complete-AgentTaskBridgeRequest -RepoRoot $RepoRoot -RequestPath $requestPath -Status $coreStatus
    Save-AgentTaskBridgeActive -RepoRoot $RepoRoot -State $null
    Write-AgentTaskBridgeAuditLine -RepoRoot $RepoRoot -Record @{
        event = 'worker_finished'; request_id = $requestId; status = $coreStatus; reason = $coreReason
    }
    return [pscustomobject]@{
        Ok         = $true
        Status     = $coreStatus
        Reason     = $coreReason
        RequestId  = $requestId
        ResultPath = $(if ($wr.Ok) { $wr.Path } else { '' })
        ExitCode   = $ExitCode
    }
}

function Poll-AgentTaskBridgeActive {
    param([string]$RepoRoot)
    $active = Read-AgentTaskBridgeActive $RepoRoot
    if ($null -eq $active) {
        return [pscustomobject]@{ Active = $false; Status = 'IDLE'; Reason = 'NO_ACTIVE' }
    }
    $workerPid = 0
    try { $workerPid = [int]$active.pid } catch { $workerPid = 0 }
    $timeoutSec = $script:AgentTaskBridgeDefaultTimeoutSec
    try { $timeoutSec = [int]$active.timeout_sec } catch { }
    if ($timeoutSec -le 0) { $timeoutSec = $script:AgentTaskBridgeDefaultTimeoutSec }
    # Same absolute scope deadline may shrink the remaining worker budget (no per-child restart).
    if (Get-Command Get-SingleJobExecutionScopeCappedWaitSec -ErrorAction SilentlyContinue) {
        if (Get-Command Test-SingleJobExecutionScopeActive -ErrorAction SilentlyContinue) {
            if (Test-SingleJobExecutionScopeActive) {
                $cap = Get-SingleJobExecutionScopeCappedWaitSec -RequestedSec $timeoutSec
                if (-not [bool]$cap.Ok) {
                    $stop = Stop-AgentTaskBridgeOwnedActiveWorker -RepoRoot $RepoRoot -Reason ([string]$cap.Reason)
                    if ([bool]$stop.Ok -and [bool]$stop.Exited) {
                        return [pscustomobject]@{
                            Active = $false; Status = [string]$stop.Status; Reason = [string]$stop.Reason
                            RequestId = $(if ($stop.PSObject.Properties['RequestId']) { [string]$stop.RequestId } else { '' })
                        }
                    }
                    return [pscustomobject]@{
                        Active = $true; Status = 'RUNNING'; Reason = [string]$stop.Reason
                        RequestId = [string]$active.request_id; Pid = $workerPid
                        StopAttempt = [string]$stop.Status
                    }
                }
                if ([int]$cap.WaitSec -lt $timeoutSec) { $timeoutSec = [int]$cap.WaitSec }
            }
        }
    }
    $started = Get-Date
    try { $started = [datetime]::Parse([string]$active.started_at) } catch { }

    $alive = $false
    if ($workerPid -gt 0) {
        try {
            [void](Get-Process -Id $workerPid -ErrorAction Stop)
            $alive = $true
        }
        catch { $alive = $false }
    }

    $age = ((Get-Date) - $started).TotalSeconds
    if ($alive -and $age -ge $timeoutSec) {
        $stop = Stop-AgentTaskBridgeOwnedActiveWorker -RepoRoot $RepoRoot -Reason 'WORKER_TIMEOUT'
        if ([bool]$stop.Ok -and [bool]$stop.Exited) {
            return [pscustomobject]@{
                Active = $false; Status = [string]$stop.Status; Reason = [string]$stop.Reason
                RequestId = $(if ($stop.PSObject.Properties['RequestId']) { [string]$stop.RequestId } else { '' })
            }
        }
        return [pscustomobject]@{
            Active = $true; Status = 'RUNNING'; Reason = $(if ([string]::IsNullOrWhiteSpace([string]$stop.Reason)) { 'OWNED_STOP_UNCONFIRMED' } else { [string]$stop.Reason })
            RequestId = [string]$active.request_id; Pid = $workerPid
            StopAttempt = [string]$stop.Status
        }
    }

    if ($alive) {
        return [pscustomobject]@{
            Active    = $true
            Status    = 'RUNNING'
            Reason    = ''
            RequestId = [string]$active.request_id
            Pid       = $workerPid
            AgeSec    = [int]$age
        }
    }

    # Process exited — collect output
    $out = ''
    $err = ''
    # Brief wait for async drain to finish writing files
    for ($i = 0; $i -lt 20; $i++) {
        $sp = [string]$active.stdout_path
        if (-not [string]::IsNullOrWhiteSpace($sp) -and (Test-Path -LiteralPath $sp)) { break }
        Start-Sleep -Milliseconds 50
    }
    if ($active.PSObject.Properties['stdout_path'] -and (Test-Path -LiteralPath ([string]$active.stdout_path))) {
        $out = Get-Content -LiteralPath ([string]$active.stdout_path) -Raw -Encoding UTF8 -ErrorAction SilentlyContinue
    }
    if ($active.PSObject.Properties['stderr_path'] -and (Test-Path -LiteralPath ([string]$active.stderr_path))) {
        $err = Get-Content -LiteralPath ([string]$active.stderr_path) -Raw -Encoding UTF8 -ErrorAction SilentlyContinue
    }
    $combined = (([string]$out) + "`n" + ([string]$err))
    $exitCode = 1
    # Prefer parsing Core markers; nonzero without markers => FAILED
    $status = 'FAILED'
    $reason = 'WORKER_NONZERO_OR_CRASH'
    if ($combined -match '(?m)^AGENT_ADAPTER_RESULT=(.+)$') {
        $status = $Matches[1].Trim()
        $reason = ''
        $exitCode = 0
        if ($status -notin @('SUCCEEDED')) { $exitCode = 6 }
        if ($status -eq 'REJECTED') { $exitCode = 4 }
    }
    return (Complete-AgentTaskBridgeActiveWorker -RepoRoot $RepoRoot -Status $status `
            -Reason $reason -ExitCode $exitCode -Output $combined)
}

function Invoke-AgentTaskBridgeCycle {
    param(
        [string]$RepoRoot,
        [int]$TimeoutSec = 0,
        [int]$StaleSec = 0,
        [switch]$SkipRecover
    )
    Initialize-AgentTaskBridgeSpool $RepoRoot
    $recovered = 0
    if (-not $SkipRecover) {
        $recovered = Recover-AgentTaskBridgeStaleProcessing -RepoRoot $RepoRoot -StaleSec $StaleSec
    }

    # Poll in-flight worker first (nonblocking)
    $poll = Poll-AgentTaskBridgeActive -RepoRoot $RepoRoot
    $pollActive = $false
    $pollStatus = ''
    if ($null -ne $poll.PSObject.Properties['Active']) { $pollActive = [bool]$poll.Active }
    if ($null -ne $poll.PSObject.Properties['Status']) { $pollStatus = [string]$poll.Status }

    if ($pollActive -and $pollStatus -eq 'RUNNING') {
        if (Get-Command Test-SingleJobExecutionScopeForeignActiveWorker -ErrorAction SilentlyContinue) {
            $foreign = Test-SingleJobExecutionScopeForeignActiveWorker -RepoRoot $RepoRoot
            if ([bool]$foreign.Blocked) {
                # Do not kill/clear/recover foreign or unknown workers; block further claim.
                return [pscustomobject]@{
                    Claimed    = $false
                    InFlight   = $true
                    Recovered  = $recovered
                    Status     = 'BLOCKED'
                    Reason     = [string]$foreign.Reason
                    RequestId  = [string]$poll.RequestId
                    ResultPath = ''
                    Pid        = $(if ($null -ne $poll.PSObject.Properties['Pid']) { [int]$poll.Pid } else { 0 })
                }
            }
        }
        return [pscustomobject]@{
            Claimed    = $true
            InFlight   = $true
            Recovered  = $recovered
            Status     = 'RUNNING'
            Reason     = ''
            RequestId  = [string]$poll.RequestId
            ResultPath = ''
            Pid        = $(if ($null -ne $poll.PSObject.Properties['Pid']) { [int]$poll.Pid } else { 0 })
        }
    }
    if (-not $pollActive -and $pollStatus -ne 'IDLE' -and -not [string]::IsNullOrWhiteSpace($pollStatus)) {
        # Just completed via poll (Complete-AgentTaskBridgeActiveWorker shape)
        return [pscustomobject]@{
            Claimed    = $true
            InFlight   = $false
            Recovered  = $recovered
            Status     = $pollStatus
            Reason     = $(if ($null -ne $poll.PSObject.Properties['Reason']) { [string]$poll.Reason } else { '' })
            RequestId  = $(if ($null -ne $poll.PSObject.Properties['RequestId']) { [string]$poll.RequestId } else { '' })
            ResultPath = $(if ($null -ne $poll.PSObject.Properties['ResultPath']) { [string]$poll.ResultPath } else { '' })
            ExitCode   = $(if ($null -ne $poll.PSObject.Properties['ExitCode']) { [int]$poll.ExitCode } else { 0 })
        }
    }

    # No active worker — claim next
    $claim = Claim-AgentTaskBridgeNextRequest -RepoRoot $RepoRoot
    if (-not $claim.Ok) {
        return [pscustomobject]@{
            Claimed    = $false
            InFlight   = $false
            Recovered  = $recovered
            Status     = 'IDLE'
            Reason     = $claim.Reason
            RequestId  = ''
            ResultPath = ''
        }
    }

    $start = Start-AgentTaskBridgeWorker -RepoRoot $RepoRoot -RequestPath $claim.RequestPath -TimeoutSec $TimeoutSec
    if (-not $start.Ok) {
        $rid = [string]$start.RequestId
        if ([string]::IsNullOrWhiteSpace($rid)) {
            $rid = [System.IO.Path]::GetFileNameWithoutExtension($claim.RequestFile)
        }
        $payload = [ordered]@{
            schema_version = 1
            component      = 'agent-task-bridge'
            request_id     = $rid
            status         = 'REJECTED'
            reason         = [string]$start.Reason
            finished_at    = (Get-Date).ToString('o')
            core_entry     = $script:AgentTaskBridgeRelEntry
        }
        $wr = Write-AgentTaskBridgeResultArtifact -RepoRoot $RepoRoot -RequestId $rid -Payload $payload
        Complete-AgentTaskBridgeRequest -RepoRoot $RepoRoot -RequestPath $claim.RequestPath -Status 'REJECTED'
        return [pscustomobject]@{
            Claimed    = $true
            InFlight   = $false
            Recovered  = $recovered
            Status     = 'REJECTED'
            Reason     = [string]$start.Reason
            RequestId  = $rid
            ResultPath = $(if ($wr.Ok) { $wr.Path } else { '' })
            ExitCode   = 4
        }
    }

    return [pscustomobject]@{
        Claimed    = $true
        InFlight   = $true
        Recovered  = $recovered
        Status     = 'STARTED'
        Reason     = ''
        RequestId  = [string]$start.RequestId
        ResultPath = ''
        Pid        = [int]$start.Pid
    }
}
