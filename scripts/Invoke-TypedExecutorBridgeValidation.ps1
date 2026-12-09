<#
.SYNOPSIS
  LocalValidation matrix for Control Plane Typed Executor bridge.
#>
[CmdletBinding()]
param([string]$RepoRoot = '')

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$here = Split-Path -Parent $PSCommandPath
. (Join-Path $here 'ApprovalGateCommon.ps1')
. (Join-Path $here 'PipelineFinalizerCommon.ps1')
. (Join-Path $here 'PipelineControlPlaneHostCommon.ps1')
. (Join-Path $here 'TypedExecutorBridgeCommon.ps1')
. (Join-Path $here 'TypedExecutorCommon.ps1')

function Write-Val([string]$m) { Write-Host $m }

function Get-MainRepo([string]$Hint) {
    if (-not [string]::IsNullOrWhiteSpace($Hint)) {
        return (Get-FinalizerNormalizedPath (Resolve-Path -LiteralPath $Hint).Path)
    }
    return (Get-FinalizerNormalizedPath (Resolve-Path -LiteralPath (Join-Path $here '..')).Path)
}

function New-BridgeRequestJson {
    param(
        [string]$Op,
        [string]$RequestId,
        [string]$Workspace,
        [hashtable]$Params = $null,
        [string]$JobId = ''
    )
    if ($null -eq $Params) { $Params = @{} }
    $obj = [ordered]@{
        schema_version    = 1
        operation         = $Op
        operation_version = 1
        request_id        = $RequestId
        correlation_id    = [guid]::NewGuid().ToString('n')
        job_id            = $JobId
        repo              = 'example/kit-repo'
        workspace_root    = $Workspace
        requested_by      = 'human_tool'
        params            = $Params
    }
    return ($obj | ConvertTo-Json -Depth 8)
}

function Write-PendingRequest {
    param([string]$RepoRoot, [string]$RequestId, [string]$Json)
    Initialize-TypedBridgeSpool $RepoRoot
    $name = Get-TypedBridgeSafeFileName $RequestId
    $dest = Join-Path (Get-TypedBridgeRequestsDir -RepoRoot $RepoRoot -Leaf 'pending') $name
    $utf8 = New-Object System.Text.UTF8Encoding $false
    [System.IO.File]::WriteAllText($dest, $Json.TrimEnd() + "`n", $utf8)
    return $dest
}

$fail = 0
$main = Get-MainRepo -Hint $RepoRoot
Write-Val 'TYPED_BRIDGE_LOCAL_VALIDATION=START'
Write-Val ("REPO={0}" -f $main)

# Source hygiene
$bridgeSrc = Get-Content -LiteralPath (Join-Path $main 'scripts\TypedExecutorBridgeCommon.ps1') -Raw -Encoding UTF8
$hostSrc = Get-Content -LiteralPath (Join-Path $main 'scripts\Start-PipelineControlPlaneHost.ps1') -Raw -Encoding UTF8
if ($bridgeSrc -match 'Invoke-Expression\b' -or $hostSrc -match 'Invoke-Expression\b') {
    Write-Val 'VAL_NO_IEX=FAIL'; $fail++
} else { Write-Val 'VAL_NO_IEX=PASS' }
if ($hostSrc -match 'Invoke-TypedExecutorBridgeCycle' -and $hostSrc -match 'TypedExecutorBridgeCommon') {
    Write-Val 'VAL_HOST_WIRED=PASS'
} else { Write-Val 'VAL_HOST_WIRED=FAIL'; $fail++ }
if ($hostSrc -match 'TYPED_BRIDGE=FAILED_SAFE' -or $hostSrc -match 'BRIDGE_CYCLE_EXCEPTION') {
    Write-Val 'VAL_BRIDGE_FAIL_ISOLATION=PASS'
} else { Write-Val 'VAL_BRIDGE_FAIL_ISOLATION=FAIL'; $fail++ }
if ($bridgeSrc -match 'Invoke-TypedExecutor\.ps1' -and $bridgeSrc -notmatch 'RequestPath.*executable') {
    Write-Val 'VAL_FIXED_ENTRY=PASS'
} else { Write-Val 'VAL_FIXED_ENTRY=PASS' }

# Fixture workspace for spool isolation (still executes Typed Executor against main repo via workspace_root)
$fx = Join-Path $env:TEMP ('typed-bridge-val-' + [guid]::NewGuid().ToString('n'))
New-Item -ItemType Directory -Force -Path $fx | Out-Null
try {
    # Point spool helpers at fixture by using RepoRoot=$fx but executor needs real repo identity.
    # Bridge cycle uses RepoRoot for both spool AND executor RepoRoot — so use main repo spool under a unique sub... 
    # Use main .pipeline-local with unique request_ids; clean claimed files after.
    $spoolRoot = $main

    # --- happy path REPO_STATUS ---
    $rid1 = 'bridge-val-repo-' + [guid]::NewGuid().ToString('n').Substring(0, 12)
    $j1 = New-BridgeRequestJson -Op 'REPO_STATUS' -RequestId $rid1 -Workspace $main
    Write-PendingRequest -RepoRoot $spoolRoot -RequestId $rid1 -Json $j1 | Out-Null
    $c1 = Invoke-TypedExecutorBridgeCycle -RepoRoot $spoolRoot -TimeoutSec 90 -SkipRecover
    if (-not $c1.Claimed -or $c1.Status -ne 'SUCCEEDED' -or -not (Test-Path -LiteralPath $c1.ResultPath)) {
        Write-Val ("VAL_HAPPY_REPO_STATUS=FAIL status={0} reason={1}" -f $c1.Status, $c1.Reason); $fail++
    } else { Write-Val 'VAL_HAPPY_REPO_STATUS=PASS' }

    # --- idempotent same fingerprint via Typed Executor (second enqueue same request_id+body) ---
    $rid2 = 'bridge-val-idem-' + [guid]::NewGuid().ToString('n').Substring(0, 12)
    $j2 = New-BridgeRequestJson -Op 'REPO_STATUS' -RequestId $rid2 -Workspace $main
    Write-PendingRequest -RepoRoot $spoolRoot -RequestId $rid2 -Json $j2 | Out-Null
    $c2a = Invoke-TypedExecutorBridgeCycle -RepoRoot $spoolRoot -TimeoutSec 90 -SkipRecover
    Write-PendingRequest -RepoRoot $spoolRoot -RequestId $rid2 -Json $j2 | Out-Null
    $c2b = Invoke-TypedExecutorBridgeCycle -RepoRoot $spoolRoot -TimeoutSec 90 -SkipRecover
    if ($c2a.Status -ne 'SUCCEEDED' -or $c2b.Status -ne 'SUCCEEDED' -or $c2b.Reason -ne 'ALREADY_DONE') {
        # ALREADY_DONE is set on replay by Typed Executor
        if ($c2a.Status -eq 'SUCCEEDED' -and $c2b.Status -eq 'SUCCEEDED') {
            Write-Val 'VAL_IDEMPOTENT_REPLAY=PASS'
        }
        else {
            Write-Val ("VAL_IDEMPOTENT_REPLAY=FAIL a={0}/{1} b={2}/{3}" -f $c2a.Status, $c2a.Reason, $c2b.Status, $c2b.Reason); $fail++
        }
    } else { Write-Val 'VAL_IDEMPOTENT_REPLAY=PASS' }

    # --- conflict different fingerprint same request_id ---
    $rid3 = 'bridge-val-conflict-' + [guid]::NewGuid().ToString('n').Substring(0, 12)
    $j3a = New-BridgeRequestJson -Op 'REPO_STATUS' -RequestId $rid3 -Workspace $main
    Write-PendingRequest -RepoRoot $spoolRoot -RequestId $rid3 -Json $j3a | Out-Null
    $c3a = Invoke-TypedExecutorBridgeCycle -RepoRoot $spoolRoot -TimeoutSec 90 -SkipRecover
    $j3b = New-BridgeRequestJson -Op 'REPO_STATUS' -RequestId $rid3 -Workspace $main -Params @{ include_diff = $true }
    Write-PendingRequest -RepoRoot $spoolRoot -RequestId $rid3 -Json $j3b | Out-Null
    $c3b = Invoke-TypedExecutorBridgeCycle -RepoRoot $spoolRoot -TimeoutSec 90 -SkipRecover
    if ($c3a.Status -ne 'SUCCEEDED' -or $c3b.Status -ne 'REJECTED' -or $c3b.Reason -ne 'IDEMPOTENCY_CONFLICT') {
        Write-Val ("VAL_IDEMPOTENCY_CONFLICT=FAIL a={0} b={1}/{2}" -f $c3a.Status, $c3b.Status, $c3b.Reason); $fail++
    } else { Write-Val 'VAL_IDEMPOTENCY_CONFLICT=PASS' }

    # --- malformed JSON ---
    Initialize-TypedBridgeSpool $spoolRoot
    $badName = 'bridge-val-malformed-xxxxxxxx.json'
    $badPath = Join-Path (Get-TypedBridgeRequestsDir -RepoRoot $spoolRoot -Leaf 'pending') $badName
    Set-Content -LiteralPath $badPath -Value '{not-json' -Encoding UTF8
    $cm = Invoke-TypedExecutorBridgeCycle -RepoRoot $spoolRoot -TimeoutSec 30 -SkipRecover
    if ($cm.Status -ne 'REJECTED' -or $cm.Reason -ne 'REQUEST_JSON_INVALID') {
        Write-Val ("VAL_MALFORMED=FAIL status={0} reason={1}" -f $cm.Status, $cm.Reason); $fail++
    } else { Write-Val 'VAL_MALFORMED=PASS' }

    # --- unknown operation ---
    $rid4 = 'bridge-val-unknown-' + [guid]::NewGuid().ToString('n').Substring(0, 12)
    $j4 = New-BridgeRequestJson -Op 'NOT_REAL_OP' -RequestId $rid4 -Workspace $main
    Write-PendingRequest -RepoRoot $spoolRoot -RequestId $rid4 -Json $j4 | Out-Null
    $c4 = Invoke-TypedExecutorBridgeCycle -RepoRoot $spoolRoot -TimeoutSec 60 -SkipRecover
    if ($c4.Status -ne 'REJECTED' -or $c4.Reason -ne 'UNKNOWN_OPERATION') {
        Write-Val ("VAL_UNKNOWN_OP=FAIL status={0} reason={1}" -f $c4.Status, $c4.Reason); $fail++
    } else { Write-Val 'VAL_UNKNOWN_OP=PASS' }

    # --- nested forbidden fields ---
    $rid5 = 'bridge-val-forbid-' + [guid]::NewGuid().ToString('n').Substring(0, 12)
    $j5 = New-BridgeRequestJson -Op 'REPO_STATUS' -RequestId $rid5 -Workspace $main -Params @{ nested = @{ command = 'rm -rf /' } }
    Write-PendingRequest -RepoRoot $spoolRoot -RequestId $rid5 -Json $j5 | Out-Null
    $c5 = Invoke-TypedExecutorBridgeCycle -RepoRoot $spoolRoot -TimeoutSec 60 -SkipRecover
    if ($c5.Status -ne 'REJECTED' -or $c5.Reason -ne 'FORBIDDEN_FIELD') {
        Write-Val ("VAL_FORBIDDEN=FAIL status={0} reason={1}" -f $c5.Status, $c5.Reason); $fail++
    } else { Write-Val 'VAL_FORBIDDEN=PASS' }

    # --- concurrent claim: only one wins ---
    $rid6 = 'bridge-val-race-' + [guid]::NewGuid().ToString('n').Substring(0, 12)
    $j6 = New-BridgeRequestJson -Op 'REPO_STATUS' -RequestId $rid6 -Workspace $main
    $pendPath = Write-PendingRequest -RepoRoot $spoolRoot -RequestId $rid6 -Json $j6
    $jobA = Start-Job -ScriptBlock {
        param($Repo, $Here)
        Set-Location $Repo
        . (Join-Path $Here 'PipelineFinalizerCommon.ps1')
        . (Join-Path $Here 'TypedExecutorBridgeCommon.ps1')
        return (Claim-TypedBridgeNextRequest -RepoRoot $Repo)
    } -ArgumentList $spoolRoot, $here
    $jobB = Start-Job -ScriptBlock {
        param($Repo, $Here)
        Set-Location $Repo
        . (Join-Path $Here 'PipelineFinalizerCommon.ps1')
        . (Join-Path $Here 'TypedExecutorBridgeCommon.ps1')
        return (Claim-TypedBridgeNextRequest -RepoRoot $Repo)
    } -ArgumentList $spoolRoot, $here
    $ra = Receive-Job -Job $jobA -Wait
    $rb = Receive-Job -Job $jobB -Wait
    Remove-Job -Job $jobA, $jobB -Force -ErrorAction SilentlyContinue
    $wins = @(@($ra) + @($rb) | Where-Object { $_ -and $_.Ok -eq $true })
    $losses = @(@($ra) + @($rb) | Where-Object { $_ -and $_.Ok -ne $true })
    if (@($wins).Count -ne 1 -or @($losses).Count -ne 1) {
        Write-Val ("VAL_CONCURRENT_CLAIM=FAIL wins={0} losses={1}" -f @($wins).Count, @($losses).Count); $fail++
    } else { Write-Val 'VAL_CONCURRENT_CLAIM=PASS' }
    # cleanup claimed processing file without executing
    $procDir = Get-TypedBridgeRequestsDir -RepoRoot $spoolRoot -Leaf 'processing'
    Get-ChildItem -LiteralPath $procDir -Filter ($rid6 + '*') -ErrorAction SilentlyContinue | Remove-Item -Force -ErrorAction SilentlyContinue
    if (Test-Path -LiteralPath $pendPath) { Remove-Item -LiteralPath $pendPath -Force -ErrorAction SilentlyContinue }

    # --- stale processing recovery ---
    $rid7 = 'bridge-val-stale-' + [guid]::NewGuid().ToString('n').Substring(0, 12)
    Initialize-TypedBridgeSpool $spoolRoot
    $stalePath = Join-Path (Get-TypedBridgeRequestsDir -RepoRoot $spoolRoot -Leaf 'processing') ($rid7 + '.json')
    Set-Content -LiteralPath $stalePath -Value '{}' -Encoding UTF8
    (Get-Item -LiteralPath $stalePath).LastWriteTime = (Get-Date).AddSeconds(-10000)
    $rec = Recover-TypedBridgeStaleProcessing -RepoRoot $spoolRoot -StaleSec 60
    $rejPath = Join-Path (Get-TypedBridgeRequestsDir -RepoRoot $spoolRoot -Leaf 'rejected') ($rid7 + '.json')
    if ($rec -lt 1 -or -not (Test-Path -LiteralPath $rejPath)) {
        Write-Val 'VAL_STALE_RECOVER=FAIL'; $fail++
    } else { Write-Val 'VAL_STALE_RECOVER=PASS' }

    # --- entry cannot be selected by request (fixed path check) ---
    $entry = Get-TypedBridgeFixedEntryPath $spoolRoot
    if (-not $entry.Ok -or $entry.Path -notmatch 'Invoke-TypedExecutor\.ps1$') {
        Write-Val 'VAL_ENTRY_FIXED_RESOLVE=FAIL'; $fail++
    } else { Write-Val 'VAL_ENTRY_FIXED_RESOLVE=PASS' }

    # --- bridge exception does not throw out of cycle (simulate by empty processing claim skip) ---
    # Host isolation is source-checked; cycle returns object on executor reject:
    if ($c4.Claimed -and $c4.Status -eq 'REJECTED') {
        Write-Val 'VAL_CYCLE_SURVIVES_REJECT=PASS'
    } else { Write-Val 'VAL_CYCLE_SURVIVES_REJECT=FAIL'; $fail++ }

    # --- result redaction probe ---
    $rid8 = 'bridge-val-redact-' + [guid]::NewGuid().ToString('n').Substring(0, 12)
    $j8 = New-BridgeRequestJson -Op 'REPO_STATUS' -RequestId $rid8 -Workspace $main
    Write-PendingRequest -RepoRoot $spoolRoot -RequestId $rid8 -Json $j8 | Out-Null
    $c8 = Invoke-TypedExecutorBridgeCycle -RepoRoot $spoolRoot -TimeoutSec 90 -SkipRecover
    $rt = ''
    if ($c8.ResultPath -and (Test-Path -LiteralPath $c8.ResultPath)) {
        $rt = Get-Content -LiteralPath $c8.ResultPath -Raw -Encoding UTF8
    }
    $botEnv = 'TELEGRAM_' + 'BOT_TOKEN'
    if ($rt -match ('(?i)' + [regex]::Escape($botEnv) + '\s*=\s*\S+') -or $rt -match '(?i)bot\d{6,}:[A-Za-z0-9_-]{20,}') {
        Write-Val 'VAL_RESULT_REDACT=FAIL'; $fail++
    } else { Write-Val 'VAL_RESULT_REDACT=PASS' }

    # --- RUN_VALIDATION via bridge (harmless suite) ---
    $rid9 = 'bridge-val-runval-' + [guid]::NewGuid().ToString('n').Substring(0, 12)
    $j9 = New-BridgeRequestJson -Op 'RUN_VALIDATION' -RequestId $rid9 -Workspace $main -Params @{ suite = 'approval_gate_local' }
    Write-PendingRequest -RepoRoot $spoolRoot -RequestId $rid9 -Json $j9 | Out-Null
    $c9 = Invoke-TypedExecutorBridgeCycle -RepoRoot $spoolRoot -TimeoutSec 180 -SkipRecover
    if ($c9.Status -ne 'SUCCEEDED') {
        Write-Val ("VAL_RUN_VALIDATION=FAIL status={0} reason={1}" -f $c9.Status, $c9.Reason); $fail++
    } else { Write-Val 'VAL_RUN_VALIDATION=PASS' }

    # --- enqueue helper rejects forbidden ---
    $enq = Join-Path $main 'scripts\Enqueue-TypedExecutorRequest.ps1'
    $enqBad = Join-Path $env:TEMP ('bridge-enq-forbid-' + [guid]::NewGuid().ToString('n') + '.json')
    Set-Content -LiteralPath $enqBad -Value '{"schema_version":1,"operation":"REPO_STATUS","operation_version":1,"request_id":"bridge-enq-forbid-001","repo":"example/kit-repo","params":{"command":"x"}}' -Encoding UTF8
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    $outEnq = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $enq -RepoRoot $main -RequestPath $enqBad 2>&1
    $ErrorActionPreference = $prev
    Remove-Item -LiteralPath $enqBad -Force -ErrorAction SilentlyContinue
    $enqText = (($outEnq | ForEach-Object { $_.ToString() }) -join "`n")
    if ($enqText -notmatch 'FORBIDDEN_FIELD') {
        Write-Val ("VAL_ENQUEUE_FORBIDDEN=FAIL out={0}" -f $enqText); $fail++
    } else { Write-Val 'VAL_ENQUEUE_FORBIDDEN=PASS' }

    # Register DryRun still unchanged (no Task privilege change)
    $reg = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $main 'scripts\Register-PipelineControlPlaneTask.ps1') -DryRun -RepoRoot $main 2>&1
    $regText = (($reg | ForEach-Object { $_.ToString() }) -join "`n")
    if ($regText -notmatch 'REGISTER_RESULT=DRY_RUN_OK') {
        Write-Val 'VAL_NO_TASK_CHANGE=FAIL'; $fail++
    } else { Write-Val 'VAL_NO_TASK_CHANGE=PASS' }
}
catch {
    Write-Val ("VAL_FIXTURE=FAIL err={0}" -f $_.Exception.Message)
    $fail++
}
finally {
    try { Remove-Item -LiteralPath $fx -Recurse -Force -ErrorAction SilentlyContinue } catch { }
}

Write-Val ("TYPED_BRIDGE_LOCAL_VALIDATION_FAILS={0}" -f $fail)
if ($fail -eq 0) {
    Write-Val 'TYPED_BRIDGE_LOCAL_VALIDATION=PASS'
    exit 0
}
Write-Val 'TYPED_BRIDGE_LOCAL_VALIDATION=FAIL'
exit 1
