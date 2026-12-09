<#
.SYNOPSIS
  LocalValidation matrix for Control Plane Agent Task bridge (vendor-neutral).
#>
[CmdletBinding()]
param([string]$RepoRoot = '')

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$here = Split-Path -Parent $PSCommandPath
. (Join-Path $here 'ApprovalGateCommon.ps1')
. (Join-Path $here 'PipelineFinalizerCommon.ps1')
. (Join-Path $here 'PipelineControlPlaneHostCommon.ps1')
. (Join-Path $here 'AgentTaskBridgeCommon.ps1')
. (Join-Path $here 'TypedExecutorBridgeCommon.ps1')
. (Join-Path $here 'AgentAdapterCommon.ps1')

function Write-Val([string]$m) { Write-Host $m }

function Get-MainRepo([string]$Hint) {
    if (-not [string]::IsNullOrWhiteSpace($Hint)) {
        return (Get-FinalizerNormalizedPath (Resolve-Path -LiteralPath $Hint).Path)
    }
    return (Get-FinalizerNormalizedPath (Resolve-Path -LiteralPath (Join-Path $here '..')).Path)
}

function New-AgentTaskRequestJson {
    param(
        [string]$Op,
        [string]$RequestId,
        [string]$Workspace,
        [string]$JobId = '',
        [string]$JobSha = '',
        [string]$AttemptId = '',
        [string[]]$AllowPaths = @(),
        [string]$PreferredAdapter = '',
        [hashtable]$Extra = $null
    )
    $obj = [ordered]@{
        schema_version     = 1
        operation          = $Op
        operation_version  = 1
        request_id         = $RequestId
        correlation_id     = [guid]::NewGuid().ToString('n')
    }
    if ($Op -eq 'DISCOVER_CAPABILITIES') {
        # minimal
    }
    elseif ($Op -eq 'START_TASK') {
        if ([string]::IsNullOrWhiteSpace($AttemptId)) { $AttemptId = ('att-' + [guid]::NewGuid().ToString('n').Substring(0, 12)) }
        $obj['job_id'] = $JobId
        $obj['attempt_id'] = $AttemptId
        $obj['repo'] = 'example/kit-repo'
        $obj['workspace_ref'] = $Workspace
        $obj['job_source_rel'] = ('jobs/inbox/' + $JobId + '.md')
        $obj['job_sha256'] = $JobSha
        $obj['capability_class'] = 'bounded_edit'
        $obj['edit_scope'] = @{ allow_paths = @($AllowPaths) }
        $obj['timeout_sec'] = 120
        if (-not [string]::IsNullOrWhiteSpace($PreferredAdapter)) {
            $obj['preferred_adapter_id'] = $PreferredAdapter
        }
    }
    if ($null -ne $Extra) {
        foreach ($k in $Extra.Keys) { $obj[$k] = $Extra[$k] }
    }
    return ($obj | ConvertTo-Json -Depth 8)
}

function Write-AgentPending {
    param([string]$RepoRoot, [string]$RequestId, [string]$Json)
    Initialize-AgentTaskBridgeSpool $RepoRoot
    $name = Get-AgentTaskBridgeSafeFileName $RequestId
    $dest = Join-Path (Get-AgentTaskBridgeRequestsDir -RepoRoot $RepoRoot -Leaf 'pending') $name
    $utf8 = New-Object System.Text.UTF8Encoding $false
    [System.IO.File]::WriteAllText($dest, $Json.TrimEnd() + "`n", $utf8)
    return $dest
}

function Wait-AgentBridgeTerminal {
    param(
        [string]$RepoRoot,
        [string]$RequestId = '',
        [int]$MaxSec = 90
    )
    $deadline = (Get-Date).AddSeconds($MaxSec)
    $auditPath = Join-Path (Get-AgentTaskBridgeAuditDir $RepoRoot) 'audit.jsonl'
    $auditOffset = 0L
    if (Test-Path -LiteralPath $auditPath) {
        $auditOffset = [int64](Get-Item -LiteralPath $auditPath).Length
    }
    $resPath = ''
    $priorMtimeUtc = $null
    $priorLen = -1L
    if (-not [string]::IsNullOrWhiteSpace($RequestId)) {
        $resPath = Join-Path (Get-AgentTaskBridgeRequestsDir -RepoRoot $RepoRoot -Leaf 'results') `
            (Get-AgentTaskBridgeSafeFileName $RequestId)
        if (Test-Path -LiteralPath $resPath) {
            $fi0 = Get-Item -LiteralPath $resPath
            $priorMtimeUtc = $fi0.LastWriteTimeUtc
            $priorLen = [int64]$fi0.Length
        }
    }
    $last = $null
    while ((Get-Date) -lt $deadline) {
        if (-not [string]::IsNullOrWhiteSpace($RequestId)) {
            if (Test-Path -LiteralPath $resPath) {
                $fi = Get-Item -LiteralPath $resPath
                $fresh = $false
                if ($null -eq $priorMtimeUtc) { $fresh = $true }
                elseif ($fi.LastWriteTimeUtc -gt $priorMtimeUtc -or [int64]$fi.Length -ne $priorLen) { $fresh = $true }
                if ($fresh) {
                    try {
                        $obj = Get-Content -LiteralPath $resPath -Raw -Encoding UTF8 | ConvertFrom-Json
                        $st = [string]$obj.status
                        if ($st -match '^(SUCCEEDED|FAILED|REJECTED|BLOCKED|TIMED_OUT)$') {
                            return [pscustomobject]@{
                                Claimed    = $true
                                InFlight   = $false
                                Status     = $st
                                Reason     = $(if ($null -ne $obj.PSObject.Properties['reason']) { [string]$obj.reason } else { '' })
                                RequestId  = $RequestId
                                ResultPath = $resPath
                            }
                        }
                    }
                    catch { }
                }
            }
            # Host may finish a conflict/replay without rewriting a terminal result artifact.
            if (Test-Path -LiteralPath $auditPath) {
                try {
                    $fs = [System.IO.File]::Open($auditPath, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
                    try {
                        [void]$fs.Seek($auditOffset, [System.IO.SeekOrigin]::Begin)
                        $sr = New-Object System.IO.StreamReader($fs, [System.Text.Encoding]::UTF8, $true, 4096, $true)
                        while ($null -ne ($line = $sr.ReadLine())) {
                            if ([string]::IsNullOrWhiteSpace($line)) { continue }
                            try {
                                $a = $line | ConvertFrom-Json
                                if ([string]$a.event -eq 'worker_finished' -and [string]$a.request_id -eq $RequestId) {
                                    $stA = [string]$a.status
                                    $rp = ''
                                    if (Test-Path -LiteralPath $resPath) { $rp = $resPath }
                                    return [pscustomobject]@{
                                        Claimed    = $true
                                        InFlight   = $false
                                        Status     = $stA
                                        Reason     = $(if ($null -ne $a.PSObject.Properties['reason']) { [string]$a.reason } else { '' })
                                        RequestId  = $RequestId
                                        ResultPath = $rp
                                    }
                                }
                            }
                            catch { }
                        }
                        $auditOffset = [int64]$fs.Position
                    }
                    finally { $fs.Dispose() }
                }
                catch { }
            }
        }
        $last = Invoke-AgentTaskBridgeCycle -RepoRoot $RepoRoot -TimeoutSec 120 -SkipRecover
        $inFlight = $false
        if ($null -ne $last -and $null -ne $last.PSObject.Properties['InFlight']) { $inFlight = [bool]$last.InFlight }
        $lastRid = ''
        if ($null -ne $last -and $null -ne $last.PSObject.Properties['RequestId']) { $lastRid = [string]$last.RequestId }
        if (-not $inFlight) {
            if ([string]::IsNullOrWhiteSpace($RequestId)) { return $last }
            if (-not [string]::IsNullOrWhiteSpace($lastRid) -and $lastRid -eq $RequestId) { return $last }
            # Unrelated terminal or Host-claimed idle: keep waiting for our RequestId.
            Start-Sleep -Milliseconds 400
            continue
        }
        Start-Sleep -Milliseconds 400
    }
    return $last
}

$fail = 0
$main = Get-MainRepo -Hint $RepoRoot
Write-Val 'AGENT_TASK_BRIDGE_LOCAL_VALIDATION=START'
Write-Val ("REPO={0}" -f $main)

$bridgeSrc = Get-Content -LiteralPath (Join-Path $main 'scripts\AgentTaskBridgeCommon.ps1') -Raw -Encoding UTF8
$hostSrc = Get-Content -LiteralPath (Join-Path $main 'scripts\Start-PipelineControlPlaneHost.ps1') -Raw -Encoding UTF8
$enqSrc = Get-Content -LiteralPath (Join-Path $main 'scripts\Enqueue-AgentTaskRequest.ps1') -Raw -Encoding UTF8

if ($bridgeSrc -match 'Invoke-Expression\b' -or $hostSrc -match 'Invoke-Expression\b') {
    Write-Val 'VAL_NO_IEX=FAIL'; $fail++
} else { Write-Val 'VAL_NO_IEX=PASS' }

if ($hostSrc -match 'Invoke-AgentTaskBridgeCycle' -and $hostSrc -match 'AgentTaskBridgeCommon') {
    Write-Val 'VAL_HOST_WIRED=PASS'
} else { Write-Val 'VAL_HOST_WIRED=FAIL'; $fail++ }

if ($hostSrc -match 'AGENT_BRIDGE=FAILED_SAFE') {
    Write-Val 'VAL_BRIDGE_FAIL_ISOLATION=PASS'
} else { Write-Val 'VAL_BRIDGE_FAIL_ISOLATION=FAIL'; $fail++ }

# Bridge must invoke Core only — never cursor-agent / agent.cmd
if ($bridgeSrc -match '(?i)cursor-agent|agent\.cmd|agent\.exe' -or $enqSrc -match '(?i)cursor-agent|agent\.cmd') {
    Write-Val 'VAL_NO_VENDOR_RUNTIME=FAIL'; $fail++
} else { Write-Val 'VAL_NO_VENDOR_RUNTIME=PASS' }

if ($bridgeSrc -match 'Invoke-AgentAdapterCore\.ps1' -and $bridgeSrc -notmatch 'Invoke-CursorAgentAdapter') {
    Write-Val 'VAL_FIXED_CORE_ENTRY=PASS'
} else { Write-Val 'VAL_FIXED_CORE_ENTRY=FAIL'; $fail++ }

$entry = Get-AgentTaskBridgeFixedEntryPath $main
if (-not $entry.Ok) { Write-Val 'VAL_ENTRY_RESOLVE=FAIL'; $fail++ } else { Write-Val 'VAL_ENTRY_RESOLVE=PASS' }

$spoolRoot = $main
$jobId = 'JOB-HEADLESS-AGENT-CONTINUATION-WIRING-001'
$live = Get-LiveJobInboxSha256 -RepoRoot $main -JobId $jobId
if (-not $live.Ok) {
    Write-Val ("VAL_JOB_INBOX=FAIL reason={0}" -f $live.Reason); $fail++
    Write-Val 'AGENT_TASK_BRIDGE_LOCAL_VALIDATION=FAIL'
    exit 1
}
$jobSha = $live.Sha256
$allow = @('docs/fixtures/agent-adapter/headless-continuation-smoke.md')
# Isolate Agent Task spool from live Host (pid keeps consuming .pipeline-local/agent-tasks).
$fxSpool = Join-Path $main ('.pipeline-local\fixtures\agent-bridge-val-' + [guid]::NewGuid().ToString('n').Substring(0, 12))
$script:AgentTaskBridgeSpoolOverride = $fxSpool
$env:AGENT_TASK_BRIDGE_SPOOL_OVERRIDE = $fxSpool

try {
    Initialize-AgentTaskBridgeSpool $spoolRoot
    Save-AgentTaskBridgeActive -RepoRoot $spoolRoot -State $null

    # --- DISCOVER via bridge (fixture path; Core only) ---
    $ridD = 'agent-bridge-disc-' + [guid]::NewGuid().ToString('n').Substring(0, 10)
    $jD = New-AgentTaskRequestJson -Op 'DISCOVER_CAPABILITIES' -RequestId $ridD -Workspace $main
    Write-AgentPending -RepoRoot $spoolRoot -RequestId $ridD -Json $jD | Out-Null
    $cD = Wait-AgentBridgeTerminal -RepoRoot $spoolRoot -RequestId $ridD -MaxSec 60
    if ($cD.Status -ne 'SUCCEEDED') {
        Write-Val ("VAL_DISCOVER=FAIL status={0} reason={1}" -f $cD.Status, $cD.Reason); $fail++
    } else { Write-Val 'VAL_DISCOVER=PASS' }

    # --- START_TASK fixture_v1 happy ---
    $rid1 = 'agent-bridge-start-' + [guid]::NewGuid().ToString('n').Substring(0, 10)
    $att1 = 'att-' + [guid]::NewGuid().ToString('n').Substring(0, 12)
    $j1 = New-AgentTaskRequestJson -Op 'START_TASK' -RequestId $rid1 -Workspace $main `
        -JobId $jobId -JobSha $jobSha -AttemptId $att1 -AllowPaths $allow -PreferredAdapter 'fixture_v1'
    Write-AgentPending -RepoRoot $spoolRoot -RequestId $rid1 -Json $j1 | Out-Null
    $c1 = Wait-AgentBridgeTerminal -RepoRoot $spoolRoot -RequestId $rid1 -MaxSec 90
    if ($c1.Status -ne 'SUCCEEDED' -or -not (Test-Path -LiteralPath $c1.ResultPath)) {
        Write-Val ("VAL_START_FIXTURE=FAIL status={0} reason={1}" -f $c1.Status, $c1.Reason); $fail++
    } else { Write-Val 'VAL_START_FIXTURE=PASS' }

    # --- same identity same fingerprint replay ---
    Write-AgentPending -RepoRoot $spoolRoot -RequestId $rid1 -Json $j1 | Out-Null
    $c1b = Wait-AgentBridgeTerminal -RepoRoot $spoolRoot -RequestId $rid1 -MaxSec 90
    if ($c1b.Status -ne 'SUCCEEDED') {
        Write-Val ("VAL_IDEM_REPLAY=FAIL status={0} reason={1}" -f $c1b.Status, $c1b.Reason); $fail++
    } else { Write-Val 'VAL_IDEM_REPLAY=PASS' }

    # --- same identity different fingerprint conflict ---
    $rid2 = 'agent-bridge-conflict-' + [guid]::NewGuid().ToString('n').Substring(0, 10)
    $att2 = 'att-' + [guid]::NewGuid().ToString('n').Substring(0, 12)
    $j2a = New-AgentTaskRequestJson -Op 'START_TASK' -RequestId $rid2 -Workspace $main `
        -JobId $jobId -JobSha $jobSha -AttemptId $att2 -AllowPaths $allow -PreferredAdapter 'fixture_v1'
    Write-AgentPending -RepoRoot $spoolRoot -RequestId $rid2 -Json $j2a | Out-Null
    $c2a = Wait-AgentBridgeTerminal -RepoRoot $spoolRoot -RequestId $rid2 -MaxSec 90
    $att2b = 'att-' + [guid]::NewGuid().ToString('n').Substring(0, 12)
    $j2b = New-AgentTaskRequestJson -Op 'START_TASK' -RequestId $rid2 -Workspace $main `
        -JobId $jobId -JobSha $jobSha -AttemptId $att2b -AllowPaths $allow -PreferredAdapter 'fixture_v1'
    Write-AgentPending -RepoRoot $spoolRoot -RequestId $rid2 -Json $j2b | Out-Null
    $c2b = Wait-AgentBridgeTerminal -RepoRoot $spoolRoot -RequestId $rid2 -MaxSec 90
    if ($c2a.Status -ne 'SUCCEEDED' -or $c2b.Status -ne 'REJECTED' -or $c2b.Reason -ne 'IDEMPOTENCY_CONFLICT') {
        Write-Val ("VAL_IDEM_CONFLICT=FAIL a={0} b={1}/{2}" -f $c2a.Status, $c2b.Status, $c2b.Reason); $fail++
    } else { Write-Val 'VAL_IDEM_CONFLICT=PASS' }

    # --- malformed ---
    Initialize-AgentTaskBridgeSpool $spoolRoot
    $badName = 'agent-bridge-malformed-xxxx.json'
    $badPath = Join-Path (Get-AgentTaskBridgeRequestsDir -RepoRoot $spoolRoot -Leaf 'pending') $badName
    Set-Content -LiteralPath $badPath -Value '{not-json' -Encoding UTF8
    $cm = Wait-AgentBridgeTerminal -RepoRoot $spoolRoot -RequestId 'agent-bridge-malformed-xxxx' -MaxSec 30
    if ($cm.Status -ne 'REJECTED' -or $cm.Reason -ne 'REQUEST_JSON_INVALID') {
        Write-Val ("VAL_MALFORMED=FAIL status={0} reason={1}" -f $cm.Status, $cm.Reason); $fail++
    } else { Write-Val 'VAL_MALFORMED=PASS' }

    # --- unknown adapter preference (still allowlist walk may pick fixture if preferred missing from allowlist)
    # Prefer explicit unknown capability
    $ridU = 'agent-bridge-badcap-' + [guid]::NewGuid().ToString('n').Substring(0, 10)
    $attU = 'att-' + [guid]::NewGuid().ToString('n').Substring(0, 12)
    $jU = New-AgentTaskRequestJson -Op 'START_TASK' -RequestId $ridU -Workspace $main `
        -JobId $jobId -JobSha $jobSha -AttemptId $attU -AllowPaths $allow -PreferredAdapter 'fixture_v1'
    $juObj = $jU | ConvertFrom-Json
    $juObj.capability_class = 'not_a_real_capability'
    $jU2 = ($juObj | ConvertTo-Json -Depth 8)
    Write-AgentPending -RepoRoot $spoolRoot -RequestId $ridU -Json $jU2 | Out-Null
    $cU = Wait-AgentBridgeTerminal -RepoRoot $spoolRoot -RequestId $ridU -MaxSec 60
    if ($cU.Status -ne 'REJECTED' -or $cU.Reason -ne 'UNKNOWN_CAPABILITY') {
        Write-Val ("VAL_UNKNOWN_CAPABILITY=FAIL status={0} reason={1}" -f $cU.Status, $cU.Reason); $fail++
    } else { Write-Val 'VAL_UNKNOWN_CAPABILITY=PASS' }

    # --- injection forbidden ---
    $ridF = 'agent-bridge-forbid-' + [guid]::NewGuid().ToString('n').Substring(0, 10)
    $jF = New-AgentTaskRequestJson -Op 'DISCOVER_CAPABILITIES' -RequestId $ridF -Workspace $main `
        -Extra @{ nested = @{ executable = 'C:\evil\agent.exe' } }
    Write-AgentPending -RepoRoot $spoolRoot -RequestId $ridF -Json $jF | Out-Null
    $cF = Wait-AgentBridgeTerminal -RepoRoot $spoolRoot -RequestId $ridF -MaxSec 30
    if ($cF.Status -ne 'REJECTED' -or $cF.Reason -ne 'FORBIDDEN_FIELD') {
        Write-Val ("VAL_FORBIDDEN_INJECT=FAIL status={0} reason={1}" -f $cF.Status, $cF.Reason); $fail++
    } else { Write-Val 'VAL_FORBIDDEN_INJECT=PASS' }

    # --- commit/push/finalize authority keys ---
    $ridP = 'agent-bridge-push-' + [guid]::NewGuid().ToString('n').Substring(0, 10)
    $jP = New-AgentTaskRequestJson -Op 'DISCOVER_CAPABILITIES' -RequestId $ridP -Workspace $main `
        -Extra @{ finalize_apply = $true }
    Write-AgentPending -RepoRoot $spoolRoot -RequestId $ridP -Json $jP | Out-Null
    $cP = Wait-AgentBridgeTerminal -RepoRoot $spoolRoot -RequestId $ridP -MaxSec 30
    if ($cP.Status -ne 'REJECTED' -or $cP.Reason -ne 'FORBIDDEN_FIELD') {
        Write-Val ("VAL_NO_FINALIZE_AUTH=FAIL status={0} reason={1}" -f $cP.Status, $cP.Reason); $fail++
    } else { Write-Val 'VAL_NO_FINALIZE_AUTH=PASS' }

    # --- concurrent claim ---
    $ridR = 'agent-bridge-race-' + [guid]::NewGuid().ToString('n').Substring(0, 10)
    $jR = New-AgentTaskRequestJson -Op 'DISCOVER_CAPABILITIES' -RequestId $ridR -Workspace $main
    Write-AgentPending -RepoRoot $spoolRoot -RequestId $ridR -Json $jR | Out-Null
    $jobA = Start-Job -ScriptBlock {
        param($Repo, $Here, $Spool)
        Set-Location $Repo
        $env:AGENT_TASK_BRIDGE_SPOOL_OVERRIDE = $Spool
        . (Join-Path $Here 'PipelineFinalizerCommon.ps1')
        . (Join-Path $Here 'AgentTaskBridgeCommon.ps1')
        return (Claim-AgentTaskBridgeNextRequest -RepoRoot $Repo)
    } -ArgumentList $spoolRoot, $here, $fxSpool
    $jobB = Start-Job -ScriptBlock {
        param($Repo, $Here, $Spool)
        Set-Location $Repo
        $env:AGENT_TASK_BRIDGE_SPOOL_OVERRIDE = $Spool
        . (Join-Path $Here 'PipelineFinalizerCommon.ps1')
        . (Join-Path $Here 'AgentTaskBridgeCommon.ps1')
        return (Claim-AgentTaskBridgeNextRequest -RepoRoot $Repo)
    } -ArgumentList $spoolRoot, $here, $fxSpool
    $ra = Receive-Job -Job $jobA -Wait
    $rb = Receive-Job -Job $jobB -Wait
    Remove-Job -Job $jobA, $jobB -Force -ErrorAction SilentlyContinue
    $wins = @(@($ra) + @($rb) | Where-Object { $_ -and $_.Ok -eq $true })
    $losses = @(@($ra) + @($rb) | Where-Object { $_ -and $_.Ok -ne $true })
    if (@($wins).Count -ne 1 -or @($losses).Count -ne 1) {
        Write-Val ("VAL_CONCURRENT_CLAIM=FAIL wins={0} losses={1}" -f @($wins).Count, @($losses).Count); $fail++
    } else { Write-Val 'VAL_CONCURRENT_CLAIM=PASS' }
    $procDir = Get-AgentTaskBridgeRequestsDir -RepoRoot $spoolRoot -Leaf 'processing'
    Get-ChildItem -LiteralPath $procDir -Filter ($ridR + '*') -ErrorAction SilentlyContinue | Remove-Item -Force -ErrorAction SilentlyContinue

    # --- stale processing recovery ---
    $ridS = 'agent-bridge-stale-' + [guid]::NewGuid().ToString('n').Substring(0, 10)
    Initialize-AgentTaskBridgeSpool $spoolRoot
    $stalePath = Join-Path (Get-AgentTaskBridgeRequestsDir -RepoRoot $spoolRoot -Leaf 'processing') ($ridS + '.json')
    Set-Content -LiteralPath $stalePath -Value '{}' -Encoding UTF8
    (Get-Item -LiteralPath $stalePath).LastWriteTime = (Get-Date).AddSeconds(-10000)
    $rec = Recover-AgentTaskBridgeStaleProcessing -RepoRoot $spoolRoot -StaleSec 60
    $rejPath = Join-Path (Get-AgentTaskBridgeRequestsDir -RepoRoot $spoolRoot -Leaf 'rejected') ($ridS + '.json')
    if ($rec -lt 1 -or -not (Test-Path -LiteralPath $rejPath)) {
        Write-Val 'VAL_STALE_RECOVER=FAIL'; $fail++
    } else { Write-Val 'VAL_STALE_RECOVER=PASS' }

    # --- terminal overwrite rejected ---
    $ridO = 'agent-bridge-overw-' + [guid]::NewGuid().ToString('n').Substring(0, 10)
    $w1 = Write-AgentTaskBridgeResultArtifact -RepoRoot $spoolRoot -RequestId $ridO -Payload @{ status = 'SUCCEEDED'; request_id = $ridO }
    $w2 = Write-AgentTaskBridgeResultArtifact -RepoRoot $spoolRoot -RequestId $ridO -Payload @{ status = 'FAILED'; request_id = $ridO }
    if (-not $w1.Ok -or $w2.Ok -or $w2.Reason -ne 'TERMINAL_OVERWRITE_REJECTED') {
        Write-Val ("VAL_TERMINAL_OVERWRITE=FAIL w1={0} w2={1}/{2}" -f $w1.Ok, $w2.Ok, $w2.Reason); $fail++
    } else { Write-Val 'VAL_TERMINAL_OVERWRITE=PASS' }

    # --- redaction ---
    # Sample secret-like text built without an env-assignment literal in source.
    $red = Protect-AgentTaskBridgeSecrets ('CURSOR_API_KEY' + [char]61 + 'abc TELEGRAM_BOT_TOKEN' + [char]61 + 'xyz')
    if ($red -match 'abc|xyz') { Write-Val 'VAL_REDACT=FAIL'; $fail++ } else { Write-Val 'VAL_REDACT=PASS' }

    # Dedicated ownership-faithful worker fixture (same conditions as live Start-AgentTaskBridgeWorker).
    function New-AgentBridgeOwnedSleepFixture {
        param(
            [string]$SpoolRoot,
            [string]$RequestId,
            [string]$JobId,
            [int]$SleepSec,
            [int]$TimeoutSec,
            [string]$ExitCodeExpr = ''
        )
        $entryRel = 'scripts/Invoke-AgentAdapterCore.ps1'
        $procPath = Join-Path (Get-AgentTaskBridgeRequestsDir -RepoRoot $SpoolRoot -Leaf 'processing') ($RequestId + '.json')
        $reqObj = @{
            request_id = $RequestId
            job_id     = $JobId
            operation  = 'DISCOVER_CAPABILITIES'
        }
        Set-Content -LiteralPath $procPath -Value ($reqObj | ConvertTo-Json) -Encoding UTF8
        $outP = Join-Path (Get-AgentTaskBridgeAuditDir $SpoolRoot) ($RequestId + '.stdout.txt')
        $errP = Join-Path (Get-AgentTaskBridgeAuditDir $SpoolRoot) ($RequestId + '.stderr.txt')
        Set-Content -LiteralPath $outP -Value '' -Encoding UTF8
        Set-Content -LiteralPath $errP -Value '' -Encoding UTF8
        # Cmdline must contain entry leaf + request id/path so ownership proof can kill/timeout.
        $cmdBody = if ([string]::IsNullOrWhiteSpace($ExitCodeExpr)) {
            ('Start-Sleep -Seconds {0}; # {1} {2} {3}' -f $SleepSec, $entryRel, $RequestId, $procPath)
        }
        else {
            ('{0}; # {1} {2} {3}' -f $ExitCodeExpr, $entryRel, $RequestId, $procPath)
        }
        $proc = Start-Process -FilePath 'powershell.exe' -ArgumentList @('-NoProfile', '-Command', $cmdBody) `
            -PassThru -WindowStyle Hidden
        Start-Sleep -Milliseconds 200
        $startUtc = ''
        try { $startUtc = $proc.StartTime.ToUniversalTime().ToString('o') } catch { $startUtc = (Get-Date).ToUniversalTime().ToString('o') }
        Save-AgentTaskBridgeActive -RepoRoot $SpoolRoot -State ([ordered]@{
                schema_version         = 1
                request_id             = $RequestId
                request_path           = $procPath
                job_id                 = $JobId
                pid                    = $proc.Id
                started_at             = (Get-Date).AddSeconds( - [Math]::Max(1, ($TimeoutSec + 1))).ToString('o')
                process_start_time_utc = $startUtc
                timeout_sec            = $TimeoutSec
                stdout_path            = $outP
                stderr_path            = $errP
                entry                  = $entryRel
            })
        return [pscustomobject]@{ Proc = $proc; RequestPath = $procPath; JobId = $JobId }
    }

    # --- worker timeout -> TIMED_OUT; Host cycle survives ---
    Initialize-AgentTaskBridgeSpool $spoolRoot
    $ridT = 'agent-bridge-timeout-' + [guid]::NewGuid().ToString('n').Substring(0, 10)
    $jobT = 'JOB-AGENT-BRIDGE-TIMEOUT-FIX'
    $fxT = New-AgentBridgeOwnedSleepFixture -SpoolRoot $spoolRoot -RequestId $ridT -JobId $jobT -SleepSec 60 -TimeoutSec 1
    $cT = Invoke-AgentTaskBridgeCycle -RepoRoot $spoolRoot -TimeoutSec 1 -SkipRecover
    if ($cT.Status -ne 'TIMED_OUT') {
        Write-Val ("VAL_WORKER_TIMEOUT=FAIL status={0} reason={1}" -f $cT.Status, $cT.Reason); $fail++
    } else { Write-Val 'VAL_WORKER_TIMEOUT=PASS' }
    try { Stop-Process -Id $fxT.Proc.Id -Force -ErrorAction SilentlyContinue } catch { }

    # --- worker crash / nonzero ---
    Initialize-AgentTaskBridgeSpool $spoolRoot
    $ridC = 'agent-bridge-crash-' + [guid]::NewGuid().ToString('n').Substring(0, 10)
    $jobC = 'JOB-AGENT-BRIDGE-CRASH-FIX'
    $fxC = New-AgentBridgeOwnedSleepFixture -SpoolRoot $spoolRoot -RequestId $ridC -JobId $jobC `
        -SleepSec 1 -TimeoutSec 120 -ExitCodeExpr 'exit 99'
    # Ensure process exited
    try { Wait-Process -Id $fxC.Proc.Id -TimeoutSec 5 -ErrorAction SilentlyContinue } catch { }
    $cC = Invoke-AgentTaskBridgeCycle -RepoRoot $spoolRoot -TimeoutSec 120 -SkipRecover
    if ($cC.Status -ne 'FAILED') {
        Write-Val ("VAL_WORKER_CRASH=FAIL status={0} reason={1}" -f $cC.Status, $cC.Reason); $fail++
    } else { Write-Val 'VAL_WORKER_CRASH=PASS' }

    # --- Typed bridge still works while Agent in-flight ---
    Initialize-AgentTaskBridgeSpool $spoolRoot
    $ridH = 'agent-bridge-hold-' + [guid]::NewGuid().ToString('n').Substring(0, 10)
    $jobH = 'JOB-AGENT-BRIDGE-HOLD-FIX'
    $fxH = New-AgentBridgeOwnedSleepFixture -SpoolRoot $spoolRoot -RequestId $ridH -JobId $jobH -SleepSec 20 -TimeoutSec 600
    # Fix started_at to "now" so hold is not immediately timed out (fixture helper ages started_at for timeout cases).
    $holdActive = Read-AgentTaskBridgeActive $spoolRoot
    if ($null -ne $holdActive) {
        $holdMap = [ordered]@{}
        foreach ($p in $holdActive.PSObject.Properties) { $holdMap[$p.Name] = $p.Value }
        $holdMap['started_at'] = (Get-Date).ToString('o')
        $holdMap['timeout_sec'] = 600
        Save-AgentTaskBridgeActive -RepoRoot $spoolRoot -State $holdMap
    }
    $hold = $fxH.Proc
    $holdPath = $fxH.RequestPath
    $typedRid = 'agent-bridge-typed-' + [guid]::NewGuid().ToString('n').Substring(0, 10)
    $typedJson = (@{
            schema_version = 1; operation = 'REPO_STATUS'; operation_version = 1
            request_id = $typedRid; correlation_id = [guid]::NewGuid().ToString('n')
            job_id = ''; repo = 'example/kit-repo'; workspace_root = $main
            requested_by = 'human_tool'; params = @{}
        } | ConvertTo-Json -Depth 6)
    Initialize-TypedBridgeSpool $spoolRoot
    $tp = Join-Path (Get-TypedBridgeRequestsDir -RepoRoot $spoolRoot -Leaf 'pending') ($typedRid + '.json')
    Set-Content -LiteralPath $tp -Value $typedJson -Encoding UTF8
    $typed = Invoke-TypedExecutorBridgeCycle -RepoRoot $spoolRoot -TimeoutSec 90 -SkipRecover
    $agentHold = Invoke-AgentTaskBridgeCycle -RepoRoot $spoolRoot -TimeoutSec 600 -SkipRecover
    if ($typed.Status -ne 'SUCCEEDED' -or $agentHold.Status -ne 'RUNNING') {
        Write-Val ("VAL_TYPED_WHILE_AGENT=FAIL typed={0} agent={1}" -f $typed.Status, $agentHold.Status); $fail++
    } else { Write-Val 'VAL_TYPED_WHILE_AGENT=PASS' }
    try { Stop-Process -Id $hold.Id -Force -ErrorAction SilentlyContinue } catch { }
    Save-AgentTaskBridgeActive -RepoRoot $spoolRoot -State $null
    if (Test-Path -LiteralPath $holdPath) {
        $rejH = Join-Path (Get-AgentTaskBridgeRequestsDir -RepoRoot $spoolRoot -Leaf 'rejected') ($ridH + '.json')
        Move-Item -LiteralPath $holdPath -Destination $rejH -Force -ErrorAction SilentlyContinue
    }

    # --- Host source does not call Cursor CLI ---
    if ($hostSrc -match '(?i)cursor-agent|agent\.cmd|Invoke-CursorAgentAdapter') {
        Write-Val 'VAL_HOST_NO_CURSOR_CLI=FAIL'; $fail++
    } else { Write-Val 'VAL_HOST_NO_CURSOR_CLI=PASS' }
}
finally {
    try { Save-AgentTaskBridgeActive -RepoRoot $spoolRoot -State $null } catch { }
    $script:AgentTaskBridgeSpoolOverride = ''
    Remove-Item Env:AGENT_TASK_BRIDGE_SPOOL_OVERRIDE -ErrorAction SilentlyContinue
    try { Remove-Item -LiteralPath $fxSpool -Recurse -Force -ErrorAction SilentlyContinue } catch { }
}

Write-Val ("AGENT_TASK_BRIDGE_LOCAL_VALIDATION_FAILS={0}" -f $fail)
if ($fail -eq 0) {
    Write-Val 'AGENT_TASK_BRIDGE_LOCAL_VALIDATION=PASS'
    exit 0
}
Write-Val 'AGENT_TASK_BRIDGE_LOCAL_VALIDATION=FAIL'
exit 1
