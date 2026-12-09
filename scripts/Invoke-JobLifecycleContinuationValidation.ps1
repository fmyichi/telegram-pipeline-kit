<#
.SYNOPSIS
  LocalValidation matrix for JobLifecycleContinuation (Agent → Typed producer).
#>
[CmdletBinding()]
param([string]$RepoRoot = '')

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$here = Split-Path -Parent $PSCommandPath
. (Join-Path $here 'ApprovalGateCommon.ps1')
. (Join-Path $here 'PipelineFinalizerCommon.ps1')
. (Join-Path $here 'TypedExecutorBridgeCommon.ps1')
. (Join-Path $here 'AgentTaskBridgeCommon.ps1')
. (Join-Path $here 'JobIntakeCommon.ps1')
. (Join-Path $here 'JobLifecycleContinuationCommon.ps1')

function Write-Val([string]$m) { Write-Host $m }

function Get-MainRepo([string]$Hint) {
    if (-not [string]::IsNullOrWhiteSpace($Hint)) {
        return (Get-FinalizerNormalizedPath (Resolve-Path -LiteralPath $Hint).Path)
    }
    return (Get-FinalizerNormalizedPath (Resolve-Path -LiteralPath (Join-Path $here '..')).Path)
}

function New-AgentBridgeResultFixture {
    param(
        [string]$RepoRoot,
        [string]$RequestId,
        [string]$JobId,
        [string]$Status = 'SUCCEEDED',
        [string]$OutcomeKind = 'completed_edit',
        [object]$ChangedPaths = @('docs/fixtures/job-intake/smoke.md'),
        [string]$BridgeStatus = '',
        [string]$Summary = 'fixture',
        [hashtable]$Diagnostics = $null,
        [switch]$OmitInner
    )
    Initialize-AgentTaskBridgeSpool $RepoRoot
    $bridge = $(if ([string]::IsNullOrWhiteSpace($BridgeStatus)) { $Status } else { $BridgeStatus })
    $inner = $null
    if (-not $OmitInner) {
        $inner = [ordered]@{
            schema_version = 1
            request_id     = $RequestId
            attempt_id     = ('att-' + $RequestId)
            job_id         = $JobId
            status         = $Status
            outcome        = @{ kind = $OutcomeKind }
            summary        = $Summary
            changed_paths  = $ChangedPaths
            evidence_refs  = @()
            typed_operation_requests = $null
            selected_adapter_id = 'fixture_v1'
        }
        if ($null -ne $Diagnostics) {
            $inner['diagnostics'] = $Diagnostics
        }
    }
    $payload = [ordered]@{
        schema_version = 1
        component      = 'agent-task-bridge'
        request_id     = $RequestId
        status         = $bridge
        reason         = ''
        exit_code      = $(if ($bridge -eq 'SUCCEEDED') { 0 } else { 1 })
        core_entry     = 'scripts/Invoke-AgentAdapterCore.ps1'
        result         = $(if ($OmitInner) { $null } else {
                [ordered]@{
                    schema_version = 1
                    operation      = 'START_TASK'
                    status         = $bridge
                    reason         = ''
                    request_id     = $RequestId
                    result         = [ordered]@{
                        attempt_id  = ('att-' + $RequestId)
                        task_status = $Status
                        result      = $inner
                    }
                }
            })
    }
    return (Write-AgentTaskBridgeResultArtifact -RepoRoot $RepoRoot -RequestId $RequestId -Payload $payload)
}

function New-TypedBridgeResultFixture {
    param(
        [string]$RepoRoot,
        [string]$RequestId,
        [string]$Status = 'SUCCEEDED',
        [bool]$Passed = $true
    )
    Initialize-TypedBridgeSpool $RepoRoot
    $payload = [ordered]@{
        schema_version = 1
        component      = 'typed-executor-bridge'
        request_id     = $RequestId
        status         = $Status
        reason         = $(if ($Status -eq 'SUCCEEDED' -and $Passed) { '' } else { 'SUITE_FAILED' })
        exit_code      = $(if ($Passed) { 0 } else { 1 })
        executor_entry = 'scripts/Invoke-TypedExecutor.ps1'
        result         = [ordered]@{
            schema_version = 1
            operation      = 'RUN_VALIDATION'
            status         = $Status
            request_id     = $RequestId
            result         = @{
                suite     = 'approval_gate_local'
                exit_code = $(if ($Passed) { 0 } else { 1 })
                passed    = $Passed
            }
        }
    }
    return (Write-TypedBridgeResultArtifact -RepoRoot $RepoRoot -RequestId $RequestId -Payload $payload)
}

function New-IntakeRec {
    param(
        [string]$JobId,
        [string]$RequestId,
        [string]$Lifecycle = 'AGENT_DONE',
        [string[]]$AllowPaths = @('docs/fixtures/job-intake/smoke.md'),
        [string]$AgentStatus = 'SUCCEEDED'
    )
    return [ordered]@{
        schema_version     = 1
        job_id             = $JobId
        content_sha256     = ('a' * 64)
        lifecycle          = $Lifecycle
        intake_status      = 'ENQUEUED'
        request_id         = $RequestId
        attempt_id         = ('att-' + $RequestId)
        allow_paths        = @($AllowPaths)
        agent_status       = $AgentStatus
        started_notified   = $true
        failed_notified    = $false
        completed_notified = $false
        approval_ready     = $false
    }
}

function Count-TypedPendingMatching([string]$RepoRoot, [string]$TypedRequestId) {
    $name = Get-TypedBridgeSafeFileName $TypedRequestId
    $n = 0
    foreach ($leaf in @('pending', 'processing', 'done', 'rejected')) {
        $p = Join-Path (Get-TypedBridgeRequestsDir -RepoRoot $RepoRoot -Leaf $leaf) $name
        if (Test-Path -LiteralPath $p) { $n++ }
    }
    $rp = Join-Path (Get-TypedBridgeResultsDir $RepoRoot) $name
    if (Test-Path -LiteralPath $rp) { $n++ }
    return $n
}

$fail = 0
$main = Get-MainRepo -Hint $RepoRoot
Write-Val 'JOB_LIFECYCLE_CONTINUATION_LOCAL_VALIDATION=START'
Write-Val ("REPO={0}" -f $main)

$contSrc = Get-Content -LiteralPath (Join-Path $main 'scripts\JobLifecycleContinuationCommon.ps1') -Raw -Encoding UTF8
$hostSrc = Get-Content -LiteralPath (Join-Path $main 'scripts\Start-PipelineControlPlaneHost.ps1') -Raw -Encoding UTF8
$intakeSrc = Get-Content -LiteralPath (Join-Path $main 'scripts\JobIntakeCommon.ps1') -Raw -Encoding UTF8
$cursorSrc = ''
$cursorPath = Join-Path $main 'scripts\agent-adapters\cursor\CursorAgentAdapterCommon.ps1'
if (Test-Path -LiteralPath $cursorPath) {
    $cursorSrc = Get-Content -LiteralPath $cursorPath -Raw -Encoding UTF8
}

if ($contSrc -match 'Invoke-Expression\b' -or $hostSrc -match 'Invoke-Expression\b') {
    Write-Val 'VAL_NO_IEX=FAIL'; $fail++
} else { Write-Val 'VAL_NO_IEX=PASS' }

if ($hostSrc -match 'Invoke-JobLifecycleContinuationCycle' -and $hostSrc -match 'JobLifecycleContinuationCommon' `
        -and $hostSrc -match 'PHASE=LIFECYCLE_CONTINUATION') {
    Write-Val 'VAL_HOST_CONTINUATION_WIRED=PASS'
} else { Write-Val 'VAL_HOST_CONTINUATION_WIRED=FAIL'; $fail++ }

if ($hostSrc -match 'LIFECYCLE_CONTINUATION=FAILED_SAFE') {
    Write-Val 'VAL_CONTINUATION_FAIL_ISOLATION=PASS'
} else { Write-Val 'VAL_CONTINUATION_FAIL_ISOLATION=FAIL'; $fail++ }

if ($contSrc -match 'Send-TelegramJobApprovalRequest' -or $intakeSrc -match 'Invoke-TypedExecutor\.ps1') {
    Write-Val 'VAL_NO_APPROVAL_OR_TYPED_EXEC_IN_WRONG_PLACE=FAIL'; $fail++
} else { Write-Val 'VAL_NO_APPROVAL_OR_TYPED_EXEC_IN_WRONG_PLACE=PASS' }

if ($contSrc -match '(?i)cursor-agent|agent\.cmd' -or $contSrc -match 'Invoke-CursorAgentAdapter') {
    Write-Val 'VAL_NO_CURSOR_CLI=FAIL'; $fail++
} else { Write-Val 'VAL_NO_CURSOR_CLI=PASS' }

if ($cursorSrc -match 'Enqueue-JobLifecycleContinuation' -or $cursorSrc -match 'Invoke-TypedExecutor') {
    Write-Val 'VAL_CURSOR_ADAPTER_NO_TYPED_CALL=FAIL'; $fail++
} else { Write-Val 'VAL_CURSOR_ADAPTER_NO_TYPED_CALL=PASS' }

if ($contSrc -match "JobLifecycleContinuationValidationSuite\s*=\s*'approval_gate_local'" `
        -and $contSrc -notmatch 'params\.suite\s*=\s*\$') {
    Write-Val 'VAL_FIXED_SUITE=PASS'
} else { Write-Val 'VAL_FIXED_SUITE=FAIL'; $fail++ }

# Advance must not skip VALIDATING from AGENT_DONE
if ($intakeSrc -match "life -eq 'AGENT_DONE'" -and $intakeSrc -match 'AWAITING_APPROVAL' `
        -and $intakeSrc -notmatch "VALIDATING") {
    Write-Val 'VAL_ADVANCE_NO_SKIP_VALIDATING=FAIL'; $fail++
}
elseif ($intakeSrc -match "life -eq 'VALIDATING'" -and $intakeSrc -match 'approval_ready') {
    Write-Val 'VAL_ADVANCE_NO_SKIP_VALIDATING=PASS'
}
else { Write-Val 'VAL_ADVANCE_NO_SKIP_VALIDATING=FAIL'; $fail++ }

$fxRoot = Join-Path $main ('.pipeline-local\fixtures\lifecycle-cont-val-' + [guid]::NewGuid().ToString('n').Substring(0, 12))
$fxIntake = Join-Path $fxRoot 'job-intake'
$fxAgent = Join-Path $fxRoot 'agent-tasks'
$fxTyped = Join-Path $fxRoot 'typed-executor'
$fxCap = Join-Path $fxRoot 'notify-capture'
New-Item -ItemType Directory -Force -Path $fxIntake, $fxAgent, $fxTyped, $fxCap | Out-Null

$script:JobIntakeStateOverride = $fxIntake
$script:JobIntakeNotifyDryRun = $true
$script:JobIntakeNotifyCaptureDir = $fxCap
$script:AgentTaskBridgeSpoolOverride = $fxAgent
$script:TypedBridgeSpoolOverride = $fxTyped
$env:JOB_INTAKE_STATE_OVERRIDE = $fxIntake
$env:AGENT_TASK_BRIDGE_SPOOL_OVERRIDE = $fxAgent
$env:TYPED_BRIDGE_SPOOL_OVERRIDE = $fxTyped

try {
    Initialize-JobIntakeStore $main | Out-Null
    Initialize-AgentTaskBridgeSpool $main
    Initialize-TypedBridgeSpool $main

    # --- 1) AGENT_DONE + valid completed_edit → Typed exactly once ---
    $job1 = 'JOB-CONT-VAL-HAPPY-001'
    $rid1 = 'intake-contval0001'
    Save-JobIntakeJobRecord -RepoRoot $main -JobId $job1 -Rec (New-IntakeRec -JobId $job1 -RequestId $rid1)
    [void](New-AgentBridgeResultFixture -RepoRoot $main -RequestId $rid1 -JobId $job1)
    $c1 = Invoke-JobLifecycleContinuationCycle -RepoRoot $main
    $typed1 = Get-JobLifecycleContinuationTypedRequestId $rid1
    $pending1 = Join-Path (Get-TypedBridgeRequestsDir -RepoRoot $main -Leaf 'pending') (Get-TypedBridgeSafeFileName $typed1)
    $rec1 = Read-JobIntakeJobRecord -RepoRoot $main -JobId $job1
    $life1 = Get-JobIntakeRecProp $rec1 'lifecycle'
    if ($c1.Enqueued -and $c1.Status -eq 'ENQUEUED' -and (Test-Path -LiteralPath $pending1) `
            -and $life1 -eq 'VALIDATING' -and (Get-JobIntakeRecProp $rec1 'validation_request_id') -eq $typed1 `
            -and (Count-TypedPendingMatching -RepoRoot $main -TypedRequestId $typed1) -eq 1) {
        Write-Val 'VAL_ENQUEUE_ONCE=PASS'
    }
    else {
        Write-Val ("VAL_ENQUEUE_ONCE=FAIL status={0} life={1}" -f $c1.Status, $life1)
        $fail++
    }

    # --- 2) replay → ALREADY_ENQUEUED, no duplicate ---
    # Re-enter enqueue path with same Agent result identity (AGENT_DONE + booked request id).
    $rec1b = Read-JobIntakeJobRecord -RepoRoot $main -JobId $job1
    $h1b = [ordered]@{}
    foreach ($p in $rec1b.PSObject.Properties) { $h1b[$p.Name] = $p.Value }
    $h1b['lifecycle'] = 'AGENT_DONE'
    Save-JobIntakeJobRecord -RepoRoot $main -JobId $job1 -Rec $h1b
    $c2 = Invoke-JobLifecycleContinuationForJob -RepoRoot $main -JobId $job1 `
        -Rec (Read-JobIntakeJobRecord -RepoRoot $main -JobId $job1)
    $c2b = Invoke-JobLifecycleContinuationForJob -RepoRoot $main -JobId $job1 `
        -Rec (Read-JobIntakeJobRecord -RepoRoot $main -JobId $job1)
    $cnt2 = Count-TypedPendingMatching -RepoRoot $main -TypedRequestId $typed1
    # First replay: ALREADY_ENQUEUED (may heal lifecycle to VALIDATING). Second: ALREADY_ENQUEUED or WAITING_TYPED.
    if ($c2.Status -eq 'ALREADY_ENQUEUED' -and $c2b.Status -in @('ALREADY_ENQUEUED', 'WAITING_TYPED') `
            -and $cnt2 -eq 1 -and -not [bool]$c2.Enqueued -and -not [bool]$c2b.Enqueued) {
        Write-Val 'VAL_REPLAY_ALREADY_ENQUEUED=PASS'
    }
    else {
        Write-Val ("VAL_REPLAY_ALREADY_ENQUEUED=FAIL status={0}/{1} count={2}" -f $c2.Status, $c2b.Status, $cnt2)
        $fail++
    }
    # Ensure VALIDATING so later cycle scans do not re-enqueue
    $rec1c = Read-JobIntakeJobRecord -RepoRoot $main -JobId $job1
    $h1c = [ordered]@{}
    foreach ($p in $rec1c.PSObject.Properties) { $h1c[$p.Name] = $p.Value }
    $h1c['lifecycle'] = 'VALIDATING'
    Save-JobIntakeJobRecord -RepoRoot $main -JobId $job1 -Rec $h1c

    # --- 3) changed path outside allow_paths → fail-closed ---
    $job3 = 'JOB-CONT-VAL-SCOPE-001'
    $rid3 = 'intake-contval0003'
    Save-JobIntakeJobRecord -RepoRoot $main -JobId $job3 -Rec (New-IntakeRec -JobId $job3 -RequestId $rid3 `
            -AllowPaths @('docs/fixtures/job-intake/smoke.md'))
    [void](New-AgentBridgeResultFixture -RepoRoot $main -RequestId $rid3 -JobId $job3 `
            -ChangedPaths @('docs/reports/evil.md'))
    $c3 = Invoke-JobLifecycleContinuationCycle -RepoRoot $main
    $typed3 = Get-JobLifecycleContinuationTypedRequestId $rid3
    $cnt3 = Count-TypedPendingMatching -RepoRoot $main -TypedRequestId $typed3
    $rec3 = Read-JobIntakeJobRecord -RepoRoot $main -JobId $job3
    $life3 = Get-JobIntakeRecProp $rec3 'lifecycle'
    $ready3 = Get-JobIntakeRecProp $rec3 'approval_ready'
    if ($c3.Status -in @('FAILED', 'BLOCKED') -and $cnt3 -eq 0 -and $life3 -in @('FAILED', 'BLOCKED') `
            -and $ready3 -ne 'True' -and $ready3 -ne 'true') {
        Write-Val 'VAL_SCOPE_FAIL_CLOSED=PASS'
    }
    else {
        Write-Val ("VAL_SCOPE_FAIL_CLOSED=FAIL status={0} life={1} count={2}" -f $c3.Status, $life3, $cnt3)
        $fail++
    }

    # --- 4) Agent FAILED → no Typed; lifecycle FAILED + FAILED notify exactly once ---
    $job4 = 'JOB-CONT-VAL-AGENTFAIL-001'
    $rid4 = 'intake-contval0004'
    Save-JobIntakeJobRecord -RepoRoot $main -JobId $job4 -Rec (New-IntakeRec -JobId $job4 -RequestId $rid4 `
            -AgentStatus 'FAILED')
    # Keep lifecycle AGENT_DONE but agent terminal FAILED (should not invent Typed)
    [void](New-AgentBridgeResultFixture -RepoRoot $main -RequestId $rid4 -JobId $job4 -Status 'FAILED' `
            -OutcomeKind 'failed' -ChangedPaths @() -Summary 'agent failed fixture')
    $c4 = Invoke-JobLifecycleContinuationCycle -RepoRoot $main
    $typed4 = Get-JobLifecycleContinuationTypedRequestId $rid4
    $cnt4 = Count-TypedPendingMatching -RepoRoot $main -TypedRequestId $typed4
    $rec4 = Read-JobIntakeJobRecord -RepoRoot $main -JobId $job4
    $cap4 = Join-Path $fxCap ('FAILED-' + $job4 + '.json')
    if ($cnt4 -eq 0 -and -not [bool]$c4.Enqueued -and $c4.Status -eq 'FAILED' `
            -and (Get-JobIntakeRecProp $rec4 'lifecycle') -eq 'FAILED' `
            -and (Get-JobIntakeRecProp $rec4 'continuation_reason') -eq 'AGENT_FAILED' `
            -and (Get-JobIntakeRecProp $rec4 'failure_stage') -eq 'agent' `
            -and (Get-JobIntakeRecProp $rec4 'agent_status') -eq 'FAILED' `
            -and (Get-JobIntakeRecProp $rec4 'failed_notified') -in @('True', 'true') `
            -and (Test-Path -LiteralPath $cap4)) {
        Write-Val 'VAL_AGENT_FAILED_NO_TYPED=PASS'
        Write-Val 'VAL_AGENT_FAILED_LIFECYCLE_FAILED=PASS'
        Write-Val 'VAL_AGENT_FAILED_NOTIFY_ONCE=PASS'
    }
    else {
        Write-Val ("VAL_AGENT_FAILED_NO_TYPED=FAIL status={0} count={1} life={2}" -f `
                $c4.Status, $cnt4, (Get-JobIntakeRecProp $rec4 'lifecycle'))
        $fail++
    }
    $cap4Info = Get-Item -LiteralPath $cap4
    $cap4Text = Get-Content -LiteralPath $cap4 -Raw -Encoding UTF8
    $cap4Ticks = $cap4Info.LastWriteTimeUtc.Ticks
    # repeated cycles must not re-notify / recreate Typed
    $c4r = Invoke-JobLifecycleContinuationCycle -RepoRoot $main
    $c4r2 = Invoke-JobLifecycleContinuationCycle -RepoRoot $main
    $cap4After = Get-Item -LiteralPath $cap4
    if ((Get-JobIntakeRecProp (Read-JobIntakeJobRecord -RepoRoot $main -JobId $job4) 'lifecycle') -eq 'FAILED' `
            -and (Count-TypedPendingMatching -RepoRoot $main -TypedRequestId $typed4) -eq 0 `
            -and $cap4After.LastWriteTimeUtc.Ticks -eq $cap4Ticks `
            -and $cap4Text -match 'Failed' `
            -and $cap4Text -match 'Project:' `
            -and -not [bool]$c4r.Enqueued -and -not [bool]$c4r2.Enqueued) {
        Write-Val 'VAL_AGENT_FAILED_CYCLE_NO_DUP=PASS'
    }
    else {
        Write-Val 'VAL_AGENT_FAILED_CYCLE_NO_DUP=FAIL'
        $fail++
    }

    # bridge SUCCEEDED + nested FAILED (RELIABILITY-003 shape) → lifecycle FAILED, not Typed
    $job4c = 'JOB-CONT-VAL-NESTFAIL-001'
    $rid4c = 'intake-contval004c'
    Save-JobIntakeJobRecord -RepoRoot $main -JobId $job4c -Rec (New-IntakeRec -JobId $job4c -RequestId $rid4c `
            -AgentStatus 'SUCCEEDED')
    [void](New-AgentBridgeResultFixture -RepoRoot $main -RequestId $rid4c -JobId $job4c `
            -Status 'FAILED' -BridgeStatus 'SUCCEEDED' -OutcomeKind 'failed' -ChangedPaths @() `
            -Summary 'Target path scripts is a directory; fixture')
    $c4c = Invoke-JobLifecycleContinuationCycle -RepoRoot $main
    $typed4c = Get-JobLifecycleContinuationTypedRequestId $rid4c
    $rec4c = Read-JobIntakeJobRecord -RepoRoot $main -JobId $job4c
    $cap4c = Join-Path $fxCap ('FAILED-' + $job4c + '.json')
    if ($c4c.Status -eq 'FAILED' -and (Count-TypedPendingMatching -RepoRoot $main -TypedRequestId $typed4c) -eq 0 `
            -and (Get-JobIntakeRecProp $rec4c 'lifecycle') -eq 'FAILED' `
            -and (Get-JobIntakeRecProp $rec4c 'continuation_reason') -eq 'AGENT_FAILED' `
            -and (Get-JobIntakeRecProp $rec4c 'agent_status') -eq 'FAILED' `
            -and (Get-JobIntakeRecProp $rec4c 'failed_notified') -in @('True', 'true') `
            -and (Test-Path -LiteralPath $cap4c) `
            -and ((Get-Content -LiteralPath $cap4c -Raw -Encoding UTF8) -match 'AGENT_FAILED')) {
        Write-Val 'VAL_BRIDGE_OK_NESTED_FAILED=PASS'
    }
    else {
        Write-Val ("VAL_BRIDGE_OK_NESTED_FAILED=FAIL status={0} life={1}" -f `
                $c4c.Status, (Get-JobIntakeRecProp $rec4c 'lifecycle'))
        $fail++
    }
    # restart-shaped replay: AGENT_DONE again with failed_notified already true → no duplicate notify
    $cap4cTicks = (Get-Item -LiteralPath $cap4c).LastWriteTimeUtc.Ticks
    $replayStatuses = @()
    foreach ($unused in @(1, 2)) {
        $h4c = [ordered]@{}
        foreach ($p in (Read-JobIntakeJobRecord -RepoRoot $main -JobId $job4c).PSObject.Properties) {
            $h4c[$p.Name] = $p.Value
        }
        $h4c['lifecycle'] = 'AGENT_DONE'
        $h4c['failed_notified'] = $true
        Save-JobIntakeJobRecord -RepoRoot $main -JobId $job4c -Rec $h4c
        $replayStatuses += , [string](Invoke-JobLifecycleContinuationForJob -RepoRoot $main -JobId $job4c `
                -Rec (Read-JobIntakeJobRecord -RepoRoot $main -JobId $job4c)).Status
    }
    $cap4cAfter = Get-Item -LiteralPath $cap4c
    if ($replayStatuses[0] -eq 'FAILED' -and $replayStatuses[1] -eq 'FAILED' `
            -and (Get-JobIntakeRecProp (Read-JobIntakeJobRecord -RepoRoot $main -JobId $job4c) 'lifecycle') -eq 'FAILED' `
            -and $cap4cAfter.LastWriteTimeUtc.Ticks -eq $cap4cTicks `
            -and (Count-TypedPendingMatching -RepoRoot $main -TypedRequestId $typed4c) -eq 0) {
        Write-Val 'VAL_AGENT_FAILED_RESTART_NO_DUP=PASS'
    }
    else {
        Write-Val ("VAL_AGENT_FAILED_RESTART_NO_DUP=FAIL a={0} b={1}" -f $replayStatuses[0], $replayStatuses[1])
        $fail++
    }

    # nested RUNNING/PENDING → do not terminal-fail; do not Typed
    $job4d = 'JOB-CONT-VAL-RUNNING-001'
    $rid4d = 'intake-contval004d'
    Save-JobIntakeJobRecord -RepoRoot $main -JobId $job4d -Rec (New-IntakeRec -JobId $job4d -RequestId $rid4d)
    [void](New-AgentBridgeResultFixture -RepoRoot $main -RequestId $rid4d -JobId $job4d `
            -Status 'RUNNING' -BridgeStatus 'SUCCEEDED' -OutcomeKind 'running' -ChangedPaths @())
    $c4d = Invoke-JobLifecycleContinuationForJob -RepoRoot $main -JobId $job4d `
        -Rec (Read-JobIntakeJobRecord -RepoRoot $main -JobId $job4d)
    $rec4d = Read-JobIntakeJobRecord -RepoRoot $main -JobId $job4d
    $job4e = 'JOB-CONT-VAL-PENDING-001'
    $rid4e = 'intake-contval004e'
    Save-JobIntakeJobRecord -RepoRoot $main -JobId $job4e -Rec (New-IntakeRec -JobId $job4e -RequestId $rid4e)
    [void](New-AgentBridgeResultFixture -RepoRoot $main -RequestId $rid4e -JobId $job4e `
            -Status 'PENDING' -BridgeStatus 'SUCCEEDED' -OutcomeKind 'pending' -ChangedPaths @())
    $c4e = Invoke-JobLifecycleContinuationForJob -RepoRoot $main -JobId $job4e `
        -Rec (Read-JobIntakeJobRecord -RepoRoot $main -JobId $job4e)
    $rec4e = Read-JobIntakeJobRecord -RepoRoot $main -JobId $job4e
    if ($c4d.Status -eq 'SKIP' -and $c4d.Reason -eq 'AGENT_NOT_TERMINAL' `
            -and (Get-JobIntakeRecProp $rec4d 'lifecycle') -eq 'AGENT_DONE' `
            -and (Count-TypedPendingMatching -RepoRoot $main -TypedRequestId (Get-JobLifecycleContinuationTypedRequestId $rid4d)) -eq 0 `
            -and $c4e.Status -eq 'SKIP' -and $c4e.Reason -eq 'AGENT_NOT_TERMINAL' `
            -and (Get-JobIntakeRecProp $rec4e 'lifecycle') -eq 'AGENT_DONE' `
            -and (Count-TypedPendingMatching -RepoRoot $main -TypedRequestId (Get-JobLifecycleContinuationTypedRequestId $rid4e)) -eq 0) {
        Write-Val 'VAL_AGENT_NONTERMINAL_NO_FAILCLOSE=PASS'
    }
    else {
        Write-Val ("VAL_AGENT_NONTERMINAL_NO_FAILCLOSE=FAIL d={0}/{1} e={2}/{3}" -f `
                $c4d.Status, (Get-JobIntakeRecProp $rec4d 'lifecycle'), $c4e.Status, (Get-JobIntakeRecProp $rec4e 'lifecycle'))
        $fail++
    }
    # Park RUNNING/PENDING jobs so later cycles are not starved by perpetual SKIP budget...
    # (SKIP does not spend action budget; leave as AGENT_DONE SKIP — OK for anti-starve.)

    # Agent BLOCKED → BLOCKED terminal, no Typed
    $job4b = 'JOB-CONT-VAL-AGENTBLOCK-001'
    $rid4b = 'intake-contval004b'
    Save-JobIntakeJobRecord -RepoRoot $main -JobId $job4b -Rec (New-IntakeRec -JobId $job4b -RequestId $rid4b)
    [void](New-AgentBridgeResultFixture -RepoRoot $main -RequestId $rid4b -JobId $job4b -Status 'BLOCKED' `
            -OutcomeKind 'blocked_human_prerequisite' -ChangedPaths @())
    $c4b = Invoke-JobLifecycleContinuationCycle -RepoRoot $main
    $cnt4b = Count-TypedPendingMatching -RepoRoot $main -TypedRequestId (Get-JobLifecycleContinuationTypedRequestId $rid4b)
    $rec4b = Read-JobIntakeJobRecord -RepoRoot $main -JobId $job4b
    if ($cnt4b -eq 0 -and -not [bool]$c4b.Enqueued -and $c4b.Status -eq 'BLOCKED' `
            -and (Get-JobIntakeRecProp $rec4b 'lifecycle') -eq 'BLOCKED' `
            -and (Get-JobIntakeRecProp $rec4b 'continuation_reason') -eq 'AGENT_BLOCKED') {
        Write-Val 'VAL_AGENT_BLOCKED_NO_TYPED=PASS'
    }
    else {
        Write-Val ("VAL_AGENT_BLOCKED_NO_TYPED=FAIL status={0} count={1} life={2}" -f `
                $c4b.Status, $cnt4b, (Get-JobIntakeRecProp $rec4b 'lifecycle'))
        $fail++
    }

    # --- 5) malformed / missing Agent result → no Typed ---
    $job5 = 'JOB-CONT-VAL-MISSING-001'
    $rid5 = 'intake-contval0005'
    Save-JobIntakeJobRecord -RepoRoot $main -JobId $job5 -Rec (New-IntakeRec -JobId $job5 -RequestId $rid5)
    $c5 = Invoke-JobLifecycleContinuationCycle -RepoRoot $main
    $cnt5 = Count-TypedPendingMatching -RepoRoot $main -TypedRequestId (Get-JobLifecycleContinuationTypedRequestId $rid5)
    $rec5 = Read-JobIntakeJobRecord -RepoRoot $main -JobId $job5
    if ($cnt5 -eq 0 -and (Get-JobIntakeRecProp $rec5 'lifecycle') -eq 'FAILED' `
            -and (Get-JobIntakeRecProp $rec5 'approval_ready') -ne 'True') {
        Write-Val 'VAL_MISSING_AGENT_RESULT=PASS'
    }
    else {
        Write-Val ("VAL_MISSING_AGENT_RESULT=FAIL status={0} count={1}" -f $c5.Status, $cnt5)
        $fail++
    }

    $job5b = 'JOB-CONT-VAL-MALFORM-001'
    $rid5b = 'intake-contval005b'
    Save-JobIntakeJobRecord -RepoRoot $main -JobId $job5b -Rec (New-IntakeRec -JobId $job5b -RequestId $rid5b)
    $badPath = Join-Path (Get-AgentTaskBridgeRequestsDir -RepoRoot $main -Leaf 'results') `
        (Get-AgentTaskBridgeSafeFileName $rid5b)
    New-Item -ItemType Directory -Force -Path (Split-Path -Parent $badPath) | Out-Null
    Set-Content -LiteralPath $badPath -Value '{not-json' -Encoding UTF8
    $c5b = Invoke-JobLifecycleContinuationCycle -RepoRoot $main
    $cnt5b = Count-TypedPendingMatching -RepoRoot $main -TypedRequestId (Get-JobLifecycleContinuationTypedRequestId $rid5b)
    if ($cnt5b -eq 0 -and -not [bool]$c5b.Enqueued) {
        Write-Val 'VAL_MALFORMED_AGENT_RESULT=PASS'
    }
    else {
        Write-Val ("VAL_MALFORMED_AGENT_RESULT=FAIL status={0} count={1}" -f $c5b.Status, $cnt5b)
        $fail++
    }

    # --- 6) Typed SUCCEEDED/passed=true → approval-ready ---
    $job6 = 'JOB-CONT-VAL-TYPEDOK-001'
    $rid6 = 'intake-contval0006'
    $typed6 = Get-JobLifecycleContinuationTypedRequestId $rid6
    Save-JobIntakeJobRecord -RepoRoot $main -JobId $job6 -Rec ([ordered]@{
            schema_version         = 1
            job_id                 = $job6
            content_sha256         = ('b' * 64)
            lifecycle              = 'VALIDATING'
            intake_status          = 'ENQUEUED'
            request_id             = $rid6
            allow_paths            = @('docs/fixtures/job-intake/smoke.md')
            validation_request_id  = $typed6
            validation_status      = 'ENQUEUED'
            approval_ready         = $false
            started_notified       = $true
            failed_notified        = $false
            completed_notified     = $false
        })
    [void](New-TypedBridgeResultFixture -RepoRoot $main -RequestId $typed6 -Status 'SUCCEEDED' -Passed $true)
    $c6 = Invoke-JobLifecycleContinuationForJob -RepoRoot $main -JobId $job6 `
        -Rec (Read-JobIntakeJobRecord -RepoRoot $main -JobId $job6)
    $rec6 = Read-JobIntakeJobRecord -RepoRoot $main -JobId $job6
    if ($c6.Status -eq 'APPROVAL_READY' -and [bool]$c6.ApprovalReady `
            -and (Get-JobIntakeRecProp $rec6 'approval_ready') -in @('True', 'true') `
            -and (Get-JobIntakeRecProp $rec6 'validation_status') -eq 'PASSED' `
            -and (Get-JobIntakeRecProp $rec6 'lifecycle') -eq 'VALIDATING') {
        Write-Val 'VAL_TYPED_PASS_APPROVAL_READY=PASS'
    }
    else {
        Write-Val ("VAL_TYPED_PASS_APPROVAL_READY=FAIL status={0} ready={1}" -f $c6.Status, $c6.ApprovalReady)
        $fail++
    }

    # --- 7) Typed FAILED / passed=false / TIMEOUT → approval forbidden ---
    $job7 = 'JOB-CONT-VAL-TYPEDFAIL-001'
    $rid7 = 'intake-contval0007'
    $typed7 = Get-JobLifecycleContinuationTypedRequestId $rid7
    Save-JobIntakeJobRecord -RepoRoot $main -JobId $job7 -Rec ([ordered]@{
            schema_version         = 1
            job_id                 = $job7
            content_sha256         = ('c' * 64)
            lifecycle              = 'VALIDATING'
            request_id             = $rid7
            allow_paths            = @('docs/fixtures/job-intake/smoke.md')
            validation_request_id  = $typed7
            validation_status      = 'ENQUEUED'
            approval_ready         = $false
            started_notified       = $true
            failed_notified        = $false
            completed_notified     = $false
        })
    [void](New-TypedBridgeResultFixture -RepoRoot $main -RequestId $typed7 -Status 'FAILED' -Passed $false)
    $c7 = Invoke-JobLifecycleContinuationForJob -RepoRoot $main -JobId $job7 `
        -Rec (Read-JobIntakeJobRecord -RepoRoot $main -JobId $job7)
    $rec7 = Read-JobIntakeJobRecord -RepoRoot $main -JobId $job7
    if ((Get-JobIntakeRecProp $rec7 'approval_ready') -notin @('True', 'true') `
            -and (Get-JobIntakeRecProp $rec7 'lifecycle') -in @('FAILED', 'BLOCKED') `
            -and (Get-JobIntakeRecProp $rec7 'validation_status') -eq 'FAILED') {
        Write-Val 'VAL_TYPED_FAIL_NO_APPROVAL=PASS'
    }
    else {
        Write-Val ("VAL_TYPED_FAIL_NO_APPROVAL=FAIL life={0}" -f (Get-JobIntakeRecProp $rec7 'lifecycle'))
        $fail++
    }

    $job7b = 'JOB-CONT-VAL-TYPEDTO-001'
    $rid7b = 'intake-contval007b'
    $typed7b = Get-JobLifecycleContinuationTypedRequestId $rid7b
    Save-JobIntakeJobRecord -RepoRoot $main -JobId $job7b -Rec ([ordered]@{
            schema_version         = 1
            job_id                 = $job7b
            content_sha256         = ('d' * 64)
            lifecycle              = 'VALIDATING'
            request_id             = $rid7b
            allow_paths            = @('docs/fixtures/job-intake/smoke.md')
            validation_request_id  = $typed7b
            validation_status      = 'ENQUEUED'
            approval_ready         = $false
            started_notified       = $true
            failed_notified        = $false
            completed_notified     = $false
        })
    [void](New-TypedBridgeResultFixture -RepoRoot $main -RequestId $typed7b -Status 'TIMEOUT' -Passed $false)
    $c7b = Invoke-JobLifecycleContinuationForJob -RepoRoot $main -JobId $job7b `
        -Rec (Read-JobIntakeJobRecord -RepoRoot $main -JobId $job7b)
    $rec7b = Read-JobIntakeJobRecord -RepoRoot $main -JobId $job7b
    if ((Get-JobIntakeRecProp $rec7b 'approval_ready') -notin @('True', 'true') `
            -and (Get-JobIntakeRecProp $rec7b 'lifecycle') -in @('FAILED', 'BLOCKED')) {
        Write-Val 'VAL_TYPED_TIMEOUT_NO_APPROVAL=PASS'
    }
    else {
        Write-Val ("VAL_TYPED_TIMEOUT_NO_APPROVAL=FAIL life={0}" -f (Get-JobIntakeRecProp $rec7b 'lifecycle'))
        $fail++
    }

    $job7c = 'JOB-CONT-VAL-TYPEDFALSE-001'
    $rid7c = 'intake-contval007c'
    $typed7c = Get-JobLifecycleContinuationTypedRequestId $rid7c
    Save-JobIntakeJobRecord -RepoRoot $main -JobId $job7c -Rec ([ordered]@{
            schema_version         = 1
            job_id                 = $job7c
            content_sha256         = ('e' * 64)
            lifecycle              = 'VALIDATING'
            request_id             = $rid7c
            allow_paths            = @('docs/fixtures/job-intake/smoke.md')
            validation_request_id  = $typed7c
            validation_status      = 'ENQUEUED'
            approval_ready         = $false
            started_notified       = $true
            failed_notified        = $false
            completed_notified     = $false
        })
    # Status SUCCEEDED but passed=false → fail-closed
    [void](New-TypedBridgeResultFixture -RepoRoot $main -RequestId $typed7c -Status 'SUCCEEDED' -Passed $false)
    $c7c = Invoke-JobLifecycleContinuationForJob -RepoRoot $main -JobId $job7c `
        -Rec (Read-JobIntakeJobRecord -RepoRoot $main -JobId $job7c)
    $rec7c = Read-JobIntakeJobRecord -RepoRoot $main -JobId $job7c
    if ((Get-JobIntakeRecProp $rec7c 'approval_ready') -notin @('True', 'true') `
            -and (Get-JobIntakeRecProp $rec7c 'lifecycle') -in @('FAILED', 'BLOCKED')) {
        Write-Val 'VAL_TYPED_PASSED_FALSE_NO_APPROVAL=PASS'
    }
    else {
        Write-Val 'VAL_TYPED_PASSED_FALSE_NO_APPROVAL=FAIL'; $fail++
    }

    # --- 8) Host restart/replay equivalent → no duplicate ---
    $job8 = 'JOB-CONT-VAL-RESTART-001'
    $rid8 = 'intake-contval0008'
    $typed8 = Get-JobLifecycleContinuationTypedRequestId $rid8
    Save-JobIntakeJobRecord -RepoRoot $main -JobId $job8 -Rec (New-IntakeRec -JobId $job8 -RequestId $rid8)
    [void](New-AgentBridgeResultFixture -RepoRoot $main -RequestId $rid8 -JobId $job8)
    $c8a = Invoke-JobLifecycleContinuationForJob -RepoRoot $main -JobId $job8 `
        -Rec (Read-JobIntakeJobRecord -RepoRoot $main -JobId $job8)
    # Force lifecycle back to AGENT_DONE while keeping validation_request_id (crash mid-cycle)
    $rec8 = Read-JobIntakeJobRecord -RepoRoot $main -JobId $job8
    $h8 = [ordered]@{}
    foreach ($p in $rec8.PSObject.Properties) { $h8[$p.Name] = $p.Value }
    $h8['lifecycle'] = 'AGENT_DONE'
    Save-JobIntakeJobRecord -RepoRoot $main -JobId $job8 -Rec $h8
    $c8b = Invoke-JobLifecycleContinuationForJob -RepoRoot $main -JobId $job8 `
        -Rec (Read-JobIntakeJobRecord -RepoRoot $main -JobId $job8)
    $c8c = Invoke-JobLifecycleContinuationForJob -RepoRoot $main -JobId $job8 `
        -Rec (Read-JobIntakeJobRecord -RepoRoot $main -JobId $job8)
    $cnt8 = Count-TypedPendingMatching -RepoRoot $main -TypedRequestId $typed8
    if (($c8a.Status -eq 'ENQUEUED' -or [bool]$c8a.Enqueued) -and $cnt8 -eq 1 `
            -and $c8b.Status -eq 'ALREADY_ENQUEUED' `
            -and $c8c.Status -in @('ALREADY_ENQUEUED', 'WAITING_TYPED') `
            -and -not [bool]$c8b.Enqueued -and -not [bool]$c8c.Enqueued) {
        Write-Val 'VAL_HOST_RESTART_NO_DUPLICATE=PASS'
    }
    else {
        Write-Val ("VAL_HOST_RESTART_NO_DUPLICATE=FAIL a={0} b={1} c={2} count={3}" -f $c8a.Status, $c8b.Status, $c8c.Status, $cnt8)
        $fail++
    }

    # Ensure happy-path pending request has fixed suite only
    if (Test-Path -LiteralPath $pending1) {
        $pj = Get-Content -LiteralPath $pending1 -Raw -Encoding UTF8 | ConvertFrom-Json
        if ([string]$pj.operation -eq 'RUN_VALIDATION' -and [string]$pj.params.suite -eq 'approval_gate_local' `
                -and [string]$pj.requested_by -eq 'control_plane') {
            Write-Val 'VAL_REQUEST_CONTRACT=PASS'
        }
        else {
            Write-Val 'VAL_REQUEST_CONTRACT=FAIL'; $fail++
        }
    }
    else {
        Write-Val 'VAL_REQUEST_CONTRACT=FAIL'; $fail++
    }

    # --- Anti-starvation: prior APPROVAL_READY must not block later AGENT_DONE ---
    $jobPark = 'JOB-CONT-VAL-PARKED-AAA'
    $ridPark = 'intake-contvalpark'
    $typedPark = Get-JobLifecycleContinuationTypedRequestId $ridPark
    Save-JobIntakeJobRecord -RepoRoot $main -JobId $jobPark -Rec ([ordered]@{
            schema_version         = 1
            job_id                 = $jobPark
            content_sha256         = ('f' * 64)
            lifecycle              = 'VALIDATING'
            request_id             = $ridPark
            allow_paths            = @('docs/fixtures/job-intake/smoke.md')
            validation_request_id  = $typedPark
            validation_status      = 'PASSED'
            approval_ready         = $true
            started_notified       = $true
            failed_notified        = $false
            completed_notified     = $false
        })
    $jobNew = 'JOB-CONT-VAL-STARVE-ZZZ'
    $ridNew = 'intake-contvalnew1'
    Save-JobIntakeJobRecord -RepoRoot $main -JobId $jobNew -Rec (New-IntakeRec -JobId $jobNew -RequestId $ridNew)
    [void](New-AgentBridgeResultFixture -RepoRoot $main -RequestId $ridNew -JobId $jobNew)
    $cStarved = Invoke-JobLifecycleContinuationCycle -RepoRoot $main
    $typedNew = Get-JobLifecycleContinuationTypedRequestId $ridNew
    $cntNew = Count-TypedPendingMatching -RepoRoot $main -TypedRequestId $typedNew
    $recNew = Read-JobIntakeJobRecord -RepoRoot $main -JobId $jobNew
    if ($cStarved.Enqueued -and $cStarved.JobId -eq $jobNew -and $cntNew -eq 1 `
            -and (Get-JobIntakeRecProp $recNew 'lifecycle') -eq 'VALIDATING' `
            -and [bool]$cStarved.ActionTaken) {
        Write-Val 'VAL_ANTISTARVE_APPROVAL_READY=PASS'
    }
    else {
        Write-Val ("VAL_ANTISTARVE_APPROVAL_READY=FAIL status={0} job={1} count={2}" -f `
                $cStarved.Status, $cStarved.JobId, $cntNew)
        $fail++
    }

    # Multiple WAITING + parked + one actionable
    $jobWait = 'JOB-CONT-VAL-WAIT-BBB'
    $ridWait = 'intake-contvalwait'
    $typedWait = Get-JobLifecycleContinuationTypedRequestId $ridWait
    Save-JobIntakeJobRecord -RepoRoot $main -JobId $jobWait -Rec ([ordered]@{
            schema_version         = 1
            job_id                 = $jobWait
            content_sha256         = ('1' * 64)
            lifecycle              = 'VALIDATING'
            request_id             = $ridWait
            allow_paths            = @('docs/fixtures/job-intake/smoke.md')
            validation_request_id  = $typedWait
            validation_status      = 'ENQUEUED'
            approval_ready         = $false
            started_notified       = $true
            failed_notified        = $false
            completed_notified     = $false
        })
    # No typed result → WAITING_TYPED when observed; must still allow another AGENT_DONE
    $jobNew2 = 'JOB-CONT-VAL-STARVE2-YYY'
    $ridNew2 = 'intake-contvalnew2'
    Save-JobIntakeJobRecord -RepoRoot $main -JobId $jobNew2 -Rec (New-IntakeRec -JobId $jobNew2 -RequestId $ridNew2)
    [void](New-AgentBridgeResultFixture -RepoRoot $main -RequestId $ridNew2 -JobId $jobNew2)
    $cStarved2 = Invoke-JobLifecycleContinuationCycle -RepoRoot $main
    $typedNew2 = Get-JobLifecycleContinuationTypedRequestId $ridNew2
    $cntNew2 = Count-TypedPendingMatching -RepoRoot $main -TypedRequestId $typedNew2
    if ($cStarved2.Enqueued -and $cStarved2.JobId -eq $jobNew2 -and $cntNew2 -eq 1) {
        Write-Val 'VAL_ANTISTARVE_WAITING_TYPED=PASS'
    }
    else {
        Write-Val ("VAL_ANTISTARVE_WAITING_TYPED=FAIL status={0} job={1} count={2}" -f `
                $cStarved2.Status, $cStarved2.JobId, $cntNew2)
        $fail++
    }

    # Parked-only cycle returns IDLE (not false "in progress")
    $cIdle = Invoke-JobLifecycleContinuationCycle -RepoRoot $main
    # Force all remaining AGENT_DONE to parked by marking new jobs validating... cycle may still find work.
    # Explicit: only parked jobs
    foreach ($jid in @($jobNew, $jobNew2)) {
        $rr = Read-JobIntakeJobRecord -RepoRoot $main -JobId $jid
        if ($null -eq $rr) { continue }
        $hh = [ordered]@{}
        foreach ($p in $rr.PSObject.Properties) { $hh[$p.Name] = $p.Value }
        $hh['approval_ready'] = $true
        $hh['validation_status'] = 'PASSED'
        $hh['lifecycle'] = 'VALIDATING'
        Save-JobIntakeJobRecord -RepoRoot $main -JobId $jid -Rec $hh
    }
    $cParkOnly = Invoke-JobLifecycleContinuationCycle -RepoRoot $main
    if ($cParkOnly.Status -eq 'IDLE' -and -not [bool]$cParkOnly.Claimed -and -not [bool]$cParkOnly.ActionTaken `
            -and [int]$cParkOnly.Parked -ge 1) {
        Write-Val 'VAL_PARKED_IDLE_OBSERVABILITY=PASS'
    }
    else {
        Write-Val ("VAL_PARKED_IDLE_OBSERVABILITY=FAIL status={0} claimed={1} parked={2}" -f `
                $cParkOnly.Status, $cParkOnly.Claimed, $cParkOnly.Parked)
        $fail++
    }

    # --- DISPATCH-030: gate-proven noop accepted; unproven noop fail-closed ---
    $reportRel = 'docs/telegram-pilot/work/telegramtest-real-noop-fixture.md'
    $umapRel = 'Content/ConceptCar/SampleScene/SampleLevel.umap'
    $noopAllow = @($umapRel, $reportRel)

    # VAL_NOOP_GATE_OK: noop + gate applied/OK + report-only changed → enqueue (not OUTCOME_NOT_COMPLETED_EDIT)
    $jobNoopOk = 'JOB-CONT-VAL-NOOP-GATE-OK-001'
    $ridNoopOk = 'intake-contvalnoopok'
    Save-JobIntakeJobRecord -RepoRoot $main -JobId $jobNoopOk -Rec (New-IntakeRec -JobId $jobNoopOk -RequestId $ridNoopOk `
            -AllowPaths $noopAllow)
    [void](New-AgentBridgeResultFixture -RepoRoot $main -RequestId $ridNoopOk -JobId $jobNoopOk `
            -OutcomeKind 'noop' -ChangedPaths @($reportRel) -Summary 'noop gate ok fixture' `
            -Diagnostics @{
                ue_editor_gate_applied = $true
                ue_editor_gate_reason  = 'OK'
                ue_editor_pre_gate_kind = 'noop'
            })
    $cNoopOk = Invoke-JobLifecycleContinuationForJob -RepoRoot $main -JobId $jobNoopOk `
        -Rec (Read-JobIntakeJobRecord -RepoRoot $main -JobId $jobNoopOk)
    $recNoopOk = Read-JobIntakeJobRecord -RepoRoot $main -JobId $jobNoopOk
    $lifeNoopOk = Get-JobIntakeRecProp $recNoopOk 'lifecycle'
    $kindNoopOk = Get-JobIntakeRecProp $recNoopOk 'outcome_kind'
    $reasonNoopOk = Get-JobIntakeRecProp $recNoopOk 'continuation_reason'
    $typedNoopOk = Get-JobLifecycleContinuationTypedRequestId $ridNoopOk
    $cntNoopOk = Count-TypedPendingMatching -RepoRoot $main -TypedRequestId $typedNoopOk
    if ($cNoopOk.Status -eq 'ENQUEUED' -and $cNoopOk.Enqueued `
            -and $lifeNoopOk -eq 'VALIDATING' -and $kindNoopOk -eq 'noop' `
            -and $reasonNoopOk -ne 'OUTCOME_NOT_COMPLETED_EDIT' -and $cntNoopOk -eq 1) {
        Write-Val 'VAL_NOOP_GATE_OK=PASS'
    }
    else {
        Write-Val ("VAL_NOOP_GATE_OK=FAIL status={0} life={1} kind={2} reason={3} count={4}" -f `
                $cNoopOk.Status, $lifeNoopOk, $kindNoopOk, $reasonNoopOk, $cntNoopOk)
        $fail++
    }

    # VAL_NOOP_NO_GATE: noop without gate verdict → OUTCOME_NOT_COMPLETED_EDIT
    $jobNoopNg = 'JOB-CONT-VAL-NOOP-NO-GATE-001'
    $ridNoopNg = 'intake-contvalnoopng'
    Save-JobIntakeJobRecord -RepoRoot $main -JobId $jobNoopNg -Rec (New-IntakeRec -JobId $jobNoopNg -RequestId $ridNoopNg `
            -AllowPaths $noopAllow)
    [void](New-AgentBridgeResultFixture -RepoRoot $main -RequestId $ridNoopNg -JobId $jobNoopNg `
            -OutcomeKind 'noop' -ChangedPaths @($reportRel) -Summary 'noop no gate fixture')
    $cNoopNg = Invoke-JobLifecycleContinuationForJob -RepoRoot $main -JobId $jobNoopNg `
        -Rec (Read-JobIntakeJobRecord -RepoRoot $main -JobId $jobNoopNg)
    $recNoopNg = Read-JobIntakeJobRecord -RepoRoot $main -JobId $jobNoopNg
    $lifeNoopNg = Get-JobIntakeRecProp $recNoopNg 'lifecycle'
    $reasonNoopNg = Get-JobIntakeRecProp $recNoopNg 'continuation_reason'
    $typedNoopNg = Get-JobLifecycleContinuationTypedRequestId $ridNoopNg
    $cntNoopNg = Count-TypedPendingMatching -RepoRoot $main -TypedRequestId $typedNoopNg
    if ($cNoopNg.Status -eq 'FAILED' -and $lifeNoopNg -eq 'FAILED' `
            -and $reasonNoopNg -eq 'OUTCOME_NOT_COMPLETED_EDIT' -and $cntNoopNg -eq 0 `
            -and -not [bool]$cNoopNg.Enqueued) {
        Write-Val 'VAL_NOOP_NO_GATE=PASS'
    }
    else {
        Write-Val ("VAL_NOOP_NO_GATE=FAIL status={0} life={1} reason={2} count={3}" -f `
                $cNoopNg.Status, $lifeNoopNg, $reasonNoopNg, $cntNoopNg)
        $fail++
    }

    # VAL_NOOP_NO_GATE variant: noop with non-OK gate reason → same fail-closed
    $jobNoopBad = 'JOB-CONT-VAL-NOOP-GATE-BAD-001'
    $ridNoopBad = 'intake-contvalnoopbad'
    Save-JobIntakeJobRecord -RepoRoot $main -JobId $jobNoopBad -Rec (New-IntakeRec -JobId $jobNoopBad -RequestId $ridNoopBad `
            -AllowPaths $noopAllow)
    [void](New-AgentBridgeResultFixture -RepoRoot $main -RequestId $ridNoopBad -JobId $jobNoopBad `
            -OutcomeKind 'noop' -ChangedPaths @($reportRel) -Summary 'noop bad gate fixture' `
            -Diagnostics @{
                ue_editor_gate_applied = $true
                ue_editor_gate_reason  = 'STATUS_NOT_SUCCEEDED:BLOCKED'
            })
    $cNoopBad = Invoke-JobLifecycleContinuationForJob -RepoRoot $main -JobId $jobNoopBad `
        -Rec (Read-JobIntakeJobRecord -RepoRoot $main -JobId $jobNoopBad)
    $recNoopBad = Read-JobIntakeJobRecord -RepoRoot $main -JobId $jobNoopBad
    $reasonNoopBad = Get-JobIntakeRecProp $recNoopBad 'continuation_reason'
    $cntNoopBad = Count-TypedPendingMatching -RepoRoot $main `
        -TypedRequestId (Get-JobLifecycleContinuationTypedRequestId $ridNoopBad)
    if ($cNoopBad.Status -eq 'FAILED' -and $reasonNoopBad -eq 'OUTCOME_NOT_COMPLETED_EDIT' -and $cntNoopBad -eq 0) {
        Write-Val 'VAL_NOOP_GATE_NON_OK=PASS'
    }
    else {
        Write-Val ("VAL_NOOP_GATE_NON_OK=FAIL status={0} reason={1} count={2}" -f `
                $cNoopBad.Status, $reasonNoopBad, $cntNoopBad)
        $fail++
    }

    # completed_edit regression: still enqueues (same as happy path; named for DISPATCH-030)
    $jobCe = 'JOB-CONT-VAL-COMPLETED-EDIT-REG-001'
    $ridCe = 'intake-contvalcedit'
    Save-JobIntakeJobRecord -RepoRoot $main -JobId $jobCe -Rec (New-IntakeRec -JobId $jobCe -RequestId $ridCe)
    [void](New-AgentBridgeResultFixture -RepoRoot $main -RequestId $ridCe -JobId $jobCe `
            -OutcomeKind 'completed_edit' -ChangedPaths @('docs/fixtures/job-intake/smoke.md'))
    $cCe = Invoke-JobLifecycleContinuationForJob -RepoRoot $main -JobId $jobCe `
        -Rec (Read-JobIntakeJobRecord -RepoRoot $main -JobId $jobCe)
    $recCe = Read-JobIntakeJobRecord -RepoRoot $main -JobId $jobCe
    $kindCe = Get-JobIntakeRecProp $recCe 'outcome_kind'
    $typedCe = Get-JobLifecycleContinuationTypedRequestId $ridCe
    $cntCe = Count-TypedPendingMatching -RepoRoot $main -TypedRequestId $typedCe
    if ($cCe.Status -eq 'ENQUEUED' -and $cCe.Enqueued -and $kindCe -eq 'completed_edit' -and $cntCe -eq 1 `
            -and (Get-JobIntakeRecProp $recCe 'continuation_reason') -ne 'OUTCOME_NOT_COMPLETED_EDIT') {
        Write-Val 'VAL_COMPLETED_EDIT_REGRESSION=PASS'
    }
    else {
        Write-Val ("VAL_COMPLETED_EDIT_REGRESSION=FAIL status={0} kind={1} count={2}" -f `
                $cCe.Status, $kindCe, $cntCe)
        $fail++
    }
}
finally {
    $script:JobIntakeStateOverride = ''
    $script:AgentTaskBridgeSpoolOverride = ''
    $script:TypedBridgeSpoolOverride = ''
    $script:JobIntakeNotifyDryRun = $false
    $script:JobIntakeNotifyCaptureDir = ''
    Remove-Item Env:JOB_INTAKE_STATE_OVERRIDE -ErrorAction SilentlyContinue
    Remove-Item Env:AGENT_TASK_BRIDGE_SPOOL_OVERRIDE -ErrorAction SilentlyContinue
    Remove-Item Env:TYPED_BRIDGE_SPOOL_OVERRIDE -ErrorAction SilentlyContinue
    try { Remove-Item -LiteralPath $fxRoot -Recurse -Force -ErrorAction SilentlyContinue } catch { }
}

# DISPATCH-009: lifecycle display-format captures (DryRun / CapturePath only).
$fmtCap = Join-Path $env:TEMP ('life-fmt-' + [guid]::NewGuid().ToString('n').Substring(0, 10))
New-Item -ItemType Directory -Force -Path $fmtCap | Out-Null
try {
    $lifePs1 = Join-Path $main 'scripts\Send-TelegramLifecycleNotification.ps1'
    $capDone = Join-Path $fmtCap 'done.json'
    $capBlock = Join-Path $fmtCap 'blocked.json'
    $capHash = Join-Path $fmtCap 'hash.json'
    $null = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $lifePs1 `
        -Kind COMPLETED -JobId 'JOB-FMT-DONE' -Stage 'finalizer' -Detail 'ok' `
        -RepoRoot $main -DryRun -CapturePath $capDone
    $doneText = ''
    if (Test-Path -LiteralPath $capDone) {
        $doneText = [string]((Get-Content -LiteralPath $capDone -Raw -Encoding UTF8 | ConvertFrom-Json).text)
    }
    if ($doneText -match 'Done' -and $doneText -match 'Finished at finalizer' `
            -and $doneText -match 'Project:' `
            -and $doneText -match 'Next: No action needed\.' `
            -and $doneText -match '\d{2}:\d{2} JST' `
            -and $doneText -notmatch 'Note: non-actionable' `
            -and $doneText -notmatch '\[LIFECYCLE\]') {
        Write-Val 'VAL_FMT_LIFECYCLE_DONE=PASS'
    }
    else {
        Write-Val 'VAL_FMT_LIFECYCLE_DONE=FAIL'
        $fail++
    }

    $null = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $lifePs1 `
        -Kind BLOCKED -JobId 'JOB-FMT-BLOCK' -Stage 'gate' -Detail 'AGENT_FAILED' `
        -RepoRoot $main -DryRun -CapturePath $capBlock
    $blockText = ''
    if (Test-Path -LiteralPath $capBlock) {
        $blockText = [string]((Get-Content -LiteralPath $capBlock -Raw -Encoding UTF8 | ConvertFrom-Json).text)
    }
    if ($blockText -match 'Blocked' -and $blockText -match 'Stopped at gate' `
            -and $blockText -match 'code: AGENT_FAILED' `
            -and $blockText -match 'Project:' `
            -and $blockText -notmatch 'Detail: AGENT_FAILED' `
            -and $blockText -notmatch 'Note: non-actionable') {
        Write-Val 'VAL_FMT_LIFECYCLE_BLOCKED=PASS'
    }
    else {
        Write-Val 'VAL_FMT_LIFECYCLE_BLOCKED=FAIL'
        $fail++
    }

    $hash64 = 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa'
    $null = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $lifePs1 `
        -Kind FAILED -JobId 'JOB-FMT-HASH' -Detail ("leak $hash64") `
        -RepoRoot $main -DryRun -CapturePath $capHash
    $hashText = ''
    if (Test-Path -LiteralPath $capHash) {
        $hashText = [string]((Get-Content -LiteralPath $capHash -Raw -Encoding UTF8 | ConvertFrom-Json).text)
    }
    if ($hashText -match 'aaaaaaaa' -and $hashText -notmatch $hash64) {
        Write-Val 'VAL_FMT_NO_FULL_HASH=PASS'
    }
    else {
        Write-Val 'VAL_FMT_NO_FULL_HASH=FAIL'
        $fail++
    }
}
finally {
    try { Remove-Item -LiteralPath $fmtCap -Recurse -Force -ErrorAction SilentlyContinue } catch { }
}

Write-Val ("JOB_LIFECYCLE_CONTINUATION_LOCAL_VALIDATION_FAILS={0}" -f $fail)
if ($fail -eq 0) {
    Write-Val 'JOB_LIFECYCLE_CONTINUATION_LOCAL_VALIDATION=PASS'
    exit 0
}
Write-Val 'JOB_LIFECYCLE_CONTINUATION_LOCAL_VALIDATION=FAIL'
exit 1
