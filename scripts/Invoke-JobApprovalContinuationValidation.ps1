<#
.SYNOPSIS
  LocalValidation for JobApprovalContinuation (Validation → ACTION REQUIRED).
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
. (Join-Path $here 'AgentAdapterCommon.ps1')
. (Join-Path $here 'JobApprovalContinuationCommon.ps1')

function Write-Val([string]$m) { Write-Host $m }

function Get-MainRepo([string]$Hint) {
    if (-not [string]::IsNullOrWhiteSpace($Hint)) {
        return (Get-FinalizerNormalizedPath (Resolve-Path -LiteralPath $Hint).Path)
    }
    return (Get-FinalizerNormalizedPath (Resolve-Path -LiteralPath (Join-Path $here '..')).Path)
}

function New-FxJobMd {
    param([string]$InboxDir, [string]$JobId, [string]$Allow = 'docs/fixtures/job-intake/smoke.md')
    $body = @(
        '---',
        "job_id: $JobId",
        'created_at: 2026-10-05T22:00:00+09:00',
        'created_by: alpha',
        'target_agent: gamma',
        'type: full_e2e_validation',
        "intake_allow_paths: $Allow",
        '---',
        '',
        '# Fixture approval continuation job',
        ''
    ) -join "`n"
    $path = Join-Path $InboxDir ($JobId + '.md')
    $utf8 = New-Object System.Text.UTF8Encoding $false
    $text = $body + "`n"
    [System.IO.File]::WriteAllText($path, $text, $utf8)
    return (Get-Sha256HexFromText $text)
}

function Write-AgentOk {
    param(
        [string]$RepoRoot, [string]$Rid, [string]$JobId, [object]$Paths,
        [string]$OutcomeKind = 'completed_edit', [hashtable]$Diagnostics = $null
    )
    Initialize-AgentTaskBridgeSpool $RepoRoot
    $inner = [ordered]@{
        schema_version = 1; request_id = $Rid; attempt_id = ('att-' + $Rid); job_id = $JobId
        status = 'SUCCEEDED'; outcome = @{ kind = $OutcomeKind }; summary = 'ok'
        changed_paths = $Paths; selected_adapter_id = 'fixture_v1'
    }
    if ($null -ne $Diagnostics) {
        $inner['diagnostics'] = $Diagnostics
    }
    $payload = [ordered]@{
        schema_version = 1; component = 'agent-task-bridge'; request_id = $Rid
        status = 'SUCCEEDED'; reason = ''; exit_code = 0
        result = [ordered]@{
            schema_version = 1; operation = 'START_TASK'; status = 'SUCCEEDED'; request_id = $Rid
            result = [ordered]@{ attempt_id = ('att-' + $Rid); task_status = 'SUCCEEDED'; result = $inner }
        }
    }
    [void](Write-AgentTaskBridgeResultArtifact -RepoRoot $RepoRoot -RequestId $Rid -Payload $payload)
}

function Write-TypedOk {
    param([string]$RepoRoot, [string]$Rid, [string]$Status = 'SUCCEEDED', [bool]$Passed = $true)
    Initialize-TypedBridgeSpool $RepoRoot
    $payload = [ordered]@{
        schema_version = 1; component = 'typed-executor-bridge'; request_id = $Rid
        status = $Status; reason = ''; exit_code = $(if ($Passed) { 0 } else { 1 })
        result = [ordered]@{
            schema_version = 1; operation = 'RUN_VALIDATION'; status = $Status; request_id = $Rid
            result = @{ suite = 'approval_gate_local'; exit_code = $(if ($Passed) { 0 } else { 1 }); passed = $Passed }
        }
    }
    [void](Write-TypedBridgeResultArtifact -RepoRoot $RepoRoot -RequestId $Rid -Payload $payload)
}

function New-ReadyRec {
    param(
        [string]$JobId, [string]$Rid, [string]$TypedRid, [string]$Sha,
        [string[]]$Allow = @('docs/fixtures/job-intake/smoke.md'),
        [bool]$Ready = $true, [string]$ValStatus = 'PASSED'
    )
    return [ordered]@{
        schema_version            = 1
        job_id                    = $JobId
        content_sha256            = $Sha
        lifecycle                 = 'VALIDATING'
        request_id                = $Rid
        allow_paths               = @($Allow)
        validation_request_id     = $TypedRid
        validation_status         = $ValStatus
        approval_ready            = $Ready
        approval_action_notified  = $false
        started_notified          = $true
        failed_notified           = $false
        completed_notified        = $false
    }
}

function Write-FxInstallDoc {
    param([string]$RepoRoot, [string]$CanonicalSha)
    $tick = [char]96
    $nl = [char]10
    $body = '# Pipeline installation' + $nl + $nl +
        '- **Canonical repo:** ' + $tick + 'example/kit-repo' + $tick + $nl +
        '- **Canonical commit:** ' + $tick + $CanonicalSha + $tick + $nl +
        '- **Installed on:** 2026-11-18' + $nl
    $utf8 = New-Object System.Text.UTF8Encoding $false
    [System.IO.File]::WriteAllText((Join-Path $RepoRoot 'PIPELINE_INSTALLATION.md'), $body, $utf8)
}

function New-BlockedRec {
    param(
        [string]$JobId, [string]$Rid, [string]$TypedRid, [string]$Sha,
        [string[]]$Allow = @('docs/fixtures/job-intake/smoke.md'),
        [string]$BlockReason = 'AGENT_NOT_COMPLETED_EDIT',
        [string]$BlockedInstallSha = ''
    )
    $rec = [ordered]@{
        schema_version           = 1
        job_id                   = $JobId
        content_sha256           = $Sha
        lifecycle                = 'VALIDATING'
        request_id               = $Rid
        allow_paths              = @($Allow)
        validation_request_id    = $TypedRid
        validation_status        = 'PASSED'
        approval_ready           = $false
        approval_blocked         = $true
        approval_block_notified  = $true
        approval_action_reason   = $BlockReason
        approval_action_notified = $false
        started_notified         = $true
        failed_notified          = $false
        completed_notified       = $false
        outcome_kind             = 'noop'
    }
    if (-not [string]::IsNullOrWhiteSpace($BlockedInstallSha)) {
        $rec['approval_blocked_install_sha'] = $BlockedInstallSha
    }
    return $rec
}

$fail = 0
$main = Get-MainRepo -Hint $RepoRoot
Write-Val 'JOB_APPROVAL_CONTINUATION_LOCAL_VALIDATION=START'
Write-Val ("REPO={0}" -f $main)

$apprSrc = Get-Content -LiteralPath (Join-Path $main 'scripts\JobApprovalContinuationCommon.ps1') -Raw -Encoding UTF8
$hostSrc = Get-Content -LiteralPath (Join-Path $main 'scripts\Start-PipelineControlPlaneHost.ps1') -Raw -Encoding UTF8
$cursorPath = Join-Path $main 'scripts\agent-adapters\cursor\CursorAgentAdapterCommon.ps1'
$cursorSrc = ''
if (Test-Path -LiteralPath $cursorPath) { $cursorSrc = Get-Content -LiteralPath $cursorPath -Raw -Encoding UTF8 }

if ($hostSrc -match 'Invoke-JobApprovalContinuationCycle' -and $hostSrc -match 'PHASE=APPROVAL_CONTINUATION') {
    Write-Val 'VAL_HOST_APPROVAL_CONTINUATION_WIRED=PASS'
} else { Write-Val 'VAL_HOST_APPROVAL_CONTINUATION_WIRED=FAIL'; $fail++ }

if ($hostSrc -match 'APPROVAL_CONTINUATION=FAILED_SAFE') {
    Write-Val 'VAL_APPROVAL_CONT_FAIL_ISOLATION=PASS'
} else { Write-Val 'VAL_APPROVAL_CONT_FAIL_ISOLATION=FAIL'; $fail++ }

if ($apprSrc -match 'Send-TelegramJobApprovalRequest' -and $apprSrc -notmatch 'Invoke-TypedExecutor\.ps1') {
    Write-Val 'VAL_USES_EXISTING_APPROVAL_GATE=PASS'
} else { Write-Val 'VAL_USES_EXISTING_APPROVAL_GATE=FAIL'; $fail++ }

if ($cursorSrc -match 'Invoke-JobApprovalContinuation' -or $cursorSrc -match 'Send-TelegramJobApprovalRequest') {
    Write-Val 'VAL_CURSOR_NO_APPROVAL_CONT=FAIL'; $fail++
} else { Write-Val 'VAL_CURSOR_NO_APPROVAL_CONT=PASS' }

$fx = Join-Path $main ('.pipeline-local\fixtures\appr-cont-val-' + [guid]::NewGuid().ToString('n').Substring(0, 12))
$fxInbox = Join-Path $fx 'jobs\inbox'
$fxIntake = Join-Path $fx 'job-intake'
$fxAgent = Join-Path $fx 'agent-tasks'
$fxTyped = Join-Path $fx 'typed-executor'
New-Item -ItemType Directory -Force -Path $fxInbox, $fxIntake, $fxAgent, $fxTyped, (Join-Path $fx '.pipeline-local') | Out-Null

$script:JobIntakeStateOverride = $fxIntake
$script:AgentTaskBridgeSpoolOverride = $fxAgent
$script:TypedBridgeSpoolOverride = $fxTyped
$script:JobApprovalContinuationDryRun = $true
$script:JobIntakeNotifyDryRun = $true
$apprNotifyCap = Join-Path $env:TEMP ('d034-appr-notify-cap-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Force -Path $apprNotifyCap | Out-Null
$script:JobIntakeNotifyCaptureDir = $apprNotifyCap
$env:JOB_INTAKE_STATE_OVERRIDE = $fxIntake
$env:AGENT_TASK_BRIDGE_SPOOL_OVERRIDE = $fxAgent
$env:TYPED_BRIDGE_SPOOL_OVERRIDE = $fxTyped

try {
    Initialize-JobIntakeStore $fx | Out-Null

    # --- validation PASS → ACTION REQUIRED exactly once ---
    $job1 = 'JOB-APPR-CONT-VAL-HAPPY-001'
    $rid1 = 'intake-apprhappy01'
    $typed1 = Get-JobLifecycleContinuationTypedRequestId $rid1
    $sha1 = New-FxJobMd -InboxDir $fxInbox -JobId $job1
    Save-JobIntakeJobRecord -RepoRoot $fx -JobId $job1 -Rec (New-ReadyRec -JobId $job1 -Rid $rid1 -TypedRid $typed1 -Sha $sha1)
    Write-AgentOk -RepoRoot $fx -Rid $rid1 -JobId $job1 -Paths @('docs/fixtures/job-intake/smoke.md')
    Write-TypedOk -RepoRoot $fx -Rid $typed1
    $a1 = Invoke-JobApprovalContinuationCycle -RepoRoot $fx
    $rec1 = Read-JobIntakeJobRecord -RepoRoot $fx -JobId $job1
    $ap1 = Read-ApprovalState -Path (Get-ApprovalStatePath -Repo $fx)
    $st1 = ''
    if ($ap1.jobs.ContainsKey($job1)) { $st1 = [string](Get-JobProperty $ap1.jobs[$job1] 'status') }
    if ($a1.Status -eq 'ACTION_REQUIRED_SENT' -and [bool]$a1.Notified `
            -and (Get-JobIntakeRecProp $rec1 'approval_action_notified') -in @('True', 'true') `
            -and $st1 -eq 'PENDING_APPROVAL') {
        Write-Val 'VAL_ACTION_REQUIRED_ONCE=PASS'
    }
    else {
        Write-Val ("VAL_ACTION_REQUIRED_ONCE=FAIL status={0} appr={1}" -f $a1.Status, $st1)
        $fail++
    }

    # replay / restart → no duplicate
    $a1b = Invoke-JobApprovalContinuationCycle -RepoRoot $fx
    $a1c = Invoke-JobApprovalContinuationForJob -RepoRoot $fx -JobId $job1 `
        -Rec (Read-JobIntakeJobRecord -RepoRoot $fx -JobId $job1)
    $tokCount = 0
    if ($ap1.jobs.ContainsKey($job1)) {
        # reload
        $ap1b = Read-ApprovalState -Path (Get-ApprovalStatePath -Repo $fx)
        $tok = [string](Get-JobProperty $ap1b.jobs[$job1] 'approval_token')
        $tok2 = [string](Get-JobProperty (Read-ApprovalState -Path (Get-ApprovalStatePath -Repo $fx)).jobs[$job1] 'approval_token')
        if ($tok -eq $tok2) { $tokCount = 1 }
    }
    if ($a1b.Status -in @('IDLE', 'ALREADY_NOTIFIED', 'SKIP') -and -not [bool]$a1b.Notified `
            -and $a1c.Status -eq 'ALREADY_NOTIFIED' -and -not [bool]$a1c.Notified) {
        Write-Val 'VAL_ACTION_REQUIRED_REPLAY=PASS'
    }
    else {
        Write-Val ("VAL_ACTION_REQUIRED_REPLAY=FAIL b={0} c={1}" -f $a1b.Status, $a1c.Status)
        $fail++
    }

    # --- validation fail / malformed → no ACTION REQUIRED ---
    $job2 = 'JOB-APPR-CONT-VAL-FAIL-001'
    $rid2 = 'intake-apprfail001'
    $typed2 = Get-JobLifecycleContinuationTypedRequestId $rid2
    $sha2 = New-FxJobMd -InboxDir $fxInbox -JobId $job2
    Save-JobIntakeJobRecord -RepoRoot $fx -JobId $job2 -Rec (New-ReadyRec -JobId $job2 -Rid $rid2 -TypedRid $typed2 -Sha $sha2)
    Write-AgentOk -RepoRoot $fx -Rid $rid2 -JobId $job2 -Paths @('docs/fixtures/job-intake/smoke.md')
    Write-TypedOk -RepoRoot $fx -Rid $typed2 -Status 'FAILED' -Passed $false
    # Force approval_ready true incorrectly — precheck must refuse via TYPED_NOT_PASSED
    $a2 = Invoke-JobApprovalContinuationForJob -RepoRoot $fx -JobId $job2 `
        -Rec (Read-JobIntakeJobRecord -RepoRoot $fx -JobId $job2)
    $ap2 = Read-ApprovalState -Path (Get-ApprovalStatePath -Repo $fx)
    if ($a2.Status -eq 'BLOCKED' -and -not $ap2.jobs.ContainsKey($job2) `
            -and (Get-JobIntakeRecProp (Read-JobIntakeJobRecord -RepoRoot $fx -JobId $job2) 'approval_ready') -notin @('True', 'true')) {
        Write-Val 'VAL_TYPED_FAIL_NO_ACTION_REQUIRED=PASS'
    }
    else {
        Write-Val ("VAL_TYPED_FAIL_NO_ACTION_REQUIRED=FAIL status={0}" -f $a2.Status)
        $fail++
    }

    $job2b = 'JOB-APPR-CONT-VAL-MISS-001'
    $rid2b = 'intake-apprmiss001'
    $typed2b = Get-JobLifecycleContinuationTypedRequestId $rid2b
    $sha2b = New-FxJobMd -InboxDir $fxInbox -JobId $job2b
    Save-JobIntakeJobRecord -RepoRoot $fx -JobId $job2b -Rec (New-ReadyRec -JobId $job2b -Rid $rid2b -TypedRid $typed2b -Sha $sha2b)
    Write-AgentOk -RepoRoot $fx -Rid $rid2b -JobId $job2b -Paths @('docs/fixtures/job-intake/smoke.md')
    # no typed result
    $a2b = Invoke-JobApprovalContinuationForJob -RepoRoot $fx -JobId $job2b `
        -Rec (Read-JobIntakeJobRecord -RepoRoot $fx -JobId $job2b)
    $ap2b = Read-ApprovalState -Path (Get-ApprovalStatePath -Repo $fx)
    if ($a2b.Status -eq 'BLOCKED' -and -not $ap2b.jobs.ContainsKey($job2b)) {
        Write-Val 'VAL_TYPED_MISSING_NO_ACTION_REQUIRED=PASS'
    }
    else {
        Write-Val ("VAL_TYPED_MISSING_NO_ACTION_REQUIRED=FAIL status={0}" -f $a2b.Status)
        $fail++
    }

    # --- Job hash mismatch → approval forbidden ---
    $job3 = 'JOB-APPR-CONT-VAL-HASH-001'
    $rid3 = 'intake-apprhash001'
    $typed3 = Get-JobLifecycleContinuationTypedRequestId $rid3
    $sha3 = New-FxJobMd -InboxDir $fxInbox -JobId $job3
    Save-JobIntakeJobRecord -RepoRoot $fx -JobId $job3 -Rec (New-ReadyRec -JobId $job3 -Rid $rid3 -TypedRid $typed3 -Sha ('0' * 64))
    Write-AgentOk -RepoRoot $fx -Rid $rid3 -JobId $job3 -Paths @('docs/fixtures/job-intake/smoke.md')
    Write-TypedOk -RepoRoot $fx -Rid $typed3
    $a3 = Invoke-JobApprovalContinuationForJob -RepoRoot $fx -JobId $job3 `
        -Rec (Read-JobIntakeJobRecord -RepoRoot $fx -JobId $job3)
    $ap3 = Read-ApprovalState -Path (Get-ApprovalStatePath -Repo $fx)
    if ($a3.Status -eq 'BLOCKED' -and $a3.Reason -eq 'JOB_HASH_MISMATCH' -and -not $ap3.jobs.ContainsKey($job3)) {
        Write-Val 'VAL_HASH_MISMATCH_NO_APPROVAL=PASS'
    }
    else {
        Write-Val ("VAL_HASH_MISMATCH_NO_APPROVAL=FAIL status={0} reason={1}" -f $a3.Status, $a3.Reason)
        $fail++
    }

    # --- changed-path scope violation ---
    $job4 = 'JOB-APPR-CONT-VAL-SCOPE-001'
    $rid4 = 'intake-apprscope01'
    $typed4 = Get-JobLifecycleContinuationTypedRequestId $rid4
    $sha4 = New-FxJobMd -InboxDir $fxInbox -JobId $job4
    Save-JobIntakeJobRecord -RepoRoot $fx -JobId $job4 -Rec (New-ReadyRec -JobId $job4 -Rid $rid4 -TypedRid $typed4 -Sha $sha4)
    Write-AgentOk -RepoRoot $fx -Rid $rid4 -JobId $job4 -Paths @('docs/reports/evil.md')
    Write-TypedOk -RepoRoot $fx -Rid $typed4
    $a4 = Invoke-JobApprovalContinuationForJob -RepoRoot $fx -JobId $job4 `
        -Rec (Read-JobIntakeJobRecord -RepoRoot $fx -JobId $job4)
    $ap4 = Read-ApprovalState -Path (Get-ApprovalStatePath -Repo $fx)
    if ($a4.Status -eq 'BLOCKED' -and $a4.Reason -eq 'SCOPE_VIOLATION' -and -not $ap4.jobs.ContainsKey($job4)) {
        Write-Val 'VAL_SCOPE_NO_APPROVAL=PASS'
    }
    else {
        Write-Val ("VAL_SCOPE_NO_APPROVAL=FAIL status={0} reason={1}" -f $a4.Status, $a4.Reason)
        $fail++
    }

    # --- other Job approval state must not be reused ---
    $job5 = 'JOB-APPR-CONT-VAL-OTHER-001'
    $rid5 = 'intake-approther01'
    $typed5 = Get-JobLifecycleContinuationTypedRequestId $rid5
    $sha5 = New-FxJobMd -InboxDir $fxInbox -JobId $job5
    Save-JobIntakeJobRecord -RepoRoot $fx -JobId $job5 -Rec (New-ReadyRec -JobId $job5 -Rid $rid5 -TypedRid $typed5 -Sha $sha5)
    Write-AgentOk -RepoRoot $fx -Rid $rid5 -JobId $job5 -Paths @('docs/fixtures/job-intake/smoke.md')
    Write-TypedOk -RepoRoot $fx -Rid $typed5
    $apath = Get-ApprovalStatePath -Repo $fx
    $stOther = Read-ApprovalState -Path $apath
    Set-ApprovalJob -State $stOther -JobId 'JOB-SOME-OTHER-JOB' -Fields @{
        status = 'APPROVED'; job_sha256 = ('a' * 64); notified = $true; used = $true; decision = 'approve'
    }
    Save-ApprovalState -Path $apath -State $stOther
    $a5 = Invoke-JobApprovalContinuationCycle -RepoRoot $fx
    $ap5 = Read-ApprovalState -Path $apath
    $otherStill = ($ap5.jobs.ContainsKey('JOB-SOME-OTHER-JOB') -and
        [string](Get-JobProperty $ap5.jobs['JOB-SOME-OTHER-JOB'] 'status') -eq 'APPROVED')
    $selfPending = ($ap5.jobs.ContainsKey($job5) -and
        [string](Get-JobProperty $ap5.jobs[$job5] 'status') -eq 'PENDING_APPROVAL')
    $selfSha = ''
    if ($ap5.jobs.ContainsKey($job5)) { $selfSha = [string](Get-JobProperty $ap5.jobs[$job5] 'job_sha256') }
    if ($a5.Status -eq 'ACTION_REQUIRED_SENT' -and $otherStill -and $selfPending -and $selfSha -eq $sha5) {
        Write-Val 'VAL_NO_OTHER_JOB_APPROVAL_REUSE=PASS'
    }
    else {
        Write-Val ("VAL_NO_OTHER_JOB_APPROVAL_REUSE=FAIL status={0} other={1} self={2}" -f `
                $a5.Status, $otherStill, $selfPending)
        $fail++
    }

    # --- DISPATCH-027: consumed execution approval (same hash) -> no second ACTION REQUIRED ---
    $job6 = 'JOB-APPR-CONT-VAL-EXECGATE-001'
    $rid6 = 'intake-apprexec01'
    $typed6 = Get-JobLifecycleContinuationTypedRequestId $rid6
    $sha6 = New-FxJobMd -InboxDir $fxInbox -JobId $job6
    Save-JobIntakeJobRecord -RepoRoot $fx -JobId $job6 -Rec (New-ReadyRec -JobId $job6 -Rid $rid6 -TypedRid $typed6 -Sha $sha6)
    Write-AgentOk -RepoRoot $fx -Rid $rid6 -JobId $job6 -Paths @('docs/fixtures/job-intake/smoke.md')
    Write-TypedOk -RepoRoot $fx -Rid $typed6
    $st6 = Read-ApprovalState -Path $apath
    Set-ApprovalJob -State $st6 -JobId $job6 -Fields @{
        status = 'APPROVED'; job_sha256 = $sha6; notified = $true; used = $true; decision = 'approve'
        approval_token = 'exec-token-fixture'
    }
    Save-ApprovalState -Path $apath -State $st6
    $a6 = Invoke-JobApprovalContinuationForJob -RepoRoot $fx -JobId $job6 `
        -Rec (Read-JobIntakeJobRecord -RepoRoot $fx -JobId $job6)
    $rec6 = Read-JobIntakeJobRecord -RepoRoot $fx -JobId $job6
    $ap6 = Read-ApprovalState -Path $apath
    $row6 = $ap6.jobs[$job6]
    if ($a6.Status -eq 'ALREADY_NOTIFIED' -and $a6.Reason -eq 'EXECUTION_APPROVAL_CONSUMED' -and -not [bool]$a6.Notified `
            -and [string](Get-JobProperty $row6 'status') -eq 'APPROVED' `
            -and [string](Get-JobProperty $row6 'approval_token') -eq 'exec-token-fixture' `
            -and (Get-JobIntakeRecProp $rec6 'approval_action_notified') -in @('True', 'true') `
            -and -not [string]::IsNullOrWhiteSpace([string](Get-JobIntakeRecProp $rec6 'approval_expected_base_sha')) `
            -and [string](Get-JobIntakeRecProp $rec6 'approval_live_sha256') -eq $sha6) {
        Write-Val 'VAL_EXECGATE_CONSUMED_NO_RESULT_REQUEST=PASS'
    }
    else {
        Write-Val ("VAL_EXECGATE_CONSUMED_NO_RESULT_REQUEST=FAIL status={0} reason={1} notified={2} row={3}" -f `
                $a6.Status, $a6.Reason, $a6.Notified, [string](Get-JobProperty $row6 'status'))
        $fail++
    }

    # --- DISPATCH-031: VAL_CONT_NOOP_* (approval continuation) ---
    $reportRelAp = 'docs/telegram-pilot/work/telegramtest-real-noop-fixture.md'
    $gateDiagOk = @{
        ue_editor_gate_applied  = $true
        ue_editor_gate_reason   = 'OK'
        ue_editor_pre_gate_kind = 'noop'
    }

    $jobNoopOk = 'JOB-APPR-CONT-VAL-NOOP-GATE-OK-001'
    $ridNoopOk = 'intake-apprnoopok01'
    $typedNoopOk = Get-JobLifecycleContinuationTypedRequestId $ridNoopOk
    $shaNoopOk = New-FxJobMd -InboxDir $fxInbox -JobId $jobNoopOk -Allow $reportRelAp
    Save-JobIntakeJobRecord -RepoRoot $fx -JobId $jobNoopOk -Rec (New-ReadyRec -JobId $jobNoopOk -Rid $ridNoopOk `
            -TypedRid $typedNoopOk -Sha $shaNoopOk -Allow @($reportRelAp))
    Write-AgentOk -RepoRoot $fx -Rid $ridNoopOk -JobId $jobNoopOk -Paths @($reportRelAp) `
        -OutcomeKind 'noop' -Diagnostics $gateDiagOk
    Write-TypedOk -RepoRoot $fx -Rid $typedNoopOk
    $aNoopOk = Invoke-JobApprovalContinuationForJob -RepoRoot $fx -JobId $jobNoopOk `
        -Rec (Read-JobIntakeJobRecord -RepoRoot $fx -JobId $jobNoopOk)
    if ($aNoopOk.Status -eq 'ACTION_REQUIRED_SENT' -and [bool]$aNoopOk.Notified `
            -and [string]$aNoopOk.Reason -ne 'AGENT_NOT_COMPLETED_EDIT') {
        Write-Val 'VAL_CONT_NOOP_GATE_OK=PASS'
    }
    else {
        Write-Val ("VAL_CONT_NOOP_GATE_OK=FAIL status={0} reason={1} notified={2}" -f `
                $aNoopOk.Status, $aNoopOk.Reason, $aNoopOk.Notified)
        $fail++
    }

    $jobNoopNg = 'JOB-APPR-CONT-VAL-NOOP-NO-GATE-001'
    $ridNoopNg = 'intake-apprnoopng01'
    $typedNoopNg = Get-JobLifecycleContinuationTypedRequestId $ridNoopNg
    $shaNoopNg = New-FxJobMd -InboxDir $fxInbox -JobId $jobNoopNg -Allow $reportRelAp
    Save-JobIntakeJobRecord -RepoRoot $fx -JobId $jobNoopNg -Rec (New-ReadyRec -JobId $jobNoopNg -Rid $ridNoopNg `
            -TypedRid $typedNoopNg -Sha $shaNoopNg -Allow @($reportRelAp))
    Write-AgentOk -RepoRoot $fx -Rid $ridNoopNg -JobId $jobNoopNg -Paths @($reportRelAp) -OutcomeKind 'noop'
    Write-TypedOk -RepoRoot $fx -Rid $typedNoopNg
    $aNoopNg = Invoke-JobApprovalContinuationForJob -RepoRoot $fx -JobId $jobNoopNg `
        -Rec (Read-JobIntakeJobRecord -RepoRoot $fx -JobId $jobNoopNg)
    if ($aNoopNg.Status -eq 'BLOCKED' -and [string]$aNoopNg.Reason -eq 'AGENT_NOT_COMPLETED_EDIT') {
        Write-Val 'VAL_CONT_NOOP_NO_GATE=PASS'
    }
    else {
        Write-Val ("VAL_CONT_NOOP_NO_GATE=FAIL status={0} reason={1}" -f $aNoopNg.Status, $aNoopNg.Reason)
        $fail++
    }

    $jobNoopBad = 'JOB-APPR-CONT-VAL-NOOP-GATE-BAD-001'
    $ridNoopBad = 'intake-apprnoopbad01'
    $typedNoopBad = Get-JobLifecycleContinuationTypedRequestId $ridNoopBad
    $shaNoopBad = New-FxJobMd -InboxDir $fxInbox -JobId $jobNoopBad -Allow $reportRelAp
    Save-JobIntakeJobRecord -RepoRoot $fx -JobId $jobNoopBad -Rec (New-ReadyRec -JobId $jobNoopBad -Rid $ridNoopBad `
            -TypedRid $typedNoopBad -Sha $shaNoopBad -Allow @($reportRelAp))
    Write-AgentOk -RepoRoot $fx -Rid $ridNoopBad -JobId $jobNoopBad -Paths @($reportRelAp) `
        -OutcomeKind 'noop' -Diagnostics @{
            ue_editor_gate_applied = $true
            ue_editor_gate_reason  = 'STATUS_NOT_SUCCEEDED:BLOCKED'
        }
    Write-TypedOk -RepoRoot $fx -Rid $typedNoopBad
    $aNoopBad = Invoke-JobApprovalContinuationForJob -RepoRoot $fx -JobId $jobNoopBad `
        -Rec (Read-JobIntakeJobRecord -RepoRoot $fx -JobId $jobNoopBad)
    if ($aNoopBad.Status -eq 'BLOCKED' -and [string]$aNoopBad.Reason -eq 'AGENT_NOT_COMPLETED_EDIT') {
        Write-Val 'VAL_CONT_NOOP_GATE_NON_OK=PASS'
    }
    else {
        Write-Val ("VAL_CONT_NOOP_GATE_NON_OK=FAIL status={0} reason={1}" -f $aNoopBad.Status, $aNoopBad.Reason)
        $fail++
    }

    # --- DISPATCH-032: VAL_APPR_REEVAL_* (isolated fixture root; no cross-talk with prior jobs) ---
    $fxRe = Join-Path $main ('.pipeline-local\fixtures\appr-cont-reeval-' + [guid]::NewGuid().ToString('n').Substring(0, 12))
    $fxReInbox = Join-Path $fxRe 'jobs\inbox'
    $fxReIntake = Join-Path $fxRe 'job-intake'
    $fxReAgent = Join-Path $fxRe 'agent-tasks'
    $fxReTyped = Join-Path $fxRe 'typed-executor'
    New-Item -ItemType Directory -Force -Path $fxReInbox, $fxReIntake, $fxReAgent, $fxReTyped, (Join-Path $fxRe '.pipeline-local') | Out-Null
    $prevIntake = $script:JobIntakeStateOverride
    $prevAgent = $script:AgentTaskBridgeSpoolOverride
    $prevTyped = $script:TypedBridgeSpoolOverride
    $script:JobIntakeStateOverride = $fxReIntake
    $script:AgentTaskBridgeSpoolOverride = $fxReAgent
    $script:TypedBridgeSpoolOverride = $fxReTyped
    $env:JOB_INTAKE_STATE_OVERRIDE = $fxReIntake
    $env:AGENT_TASK_BRIDGE_SPOOL_OVERRIDE = $fxReAgent
    $env:TYPED_BRIDGE_SPOOL_OVERRIDE = $fxReTyped
    try {
        Initialize-JobIntakeStore $fxRe | Out-Null
        $curInstall = ('c' + ('0' * 39)).Substring(0, 40)
        $oldInstall = ('a' + ('0' * 39)).Substring(0, 40)
        $reportRelRe = 'docs/telegram-pilot/work/telegramtest-real-noop-fixture.md'
        $gateDiagRe = @{
            ue_editor_gate_applied  = $true
            ue_editor_gate_reason   = 'OK'
            ue_editor_pre_gate_kind = 'noop'
        }
        Write-FxInstallDoc -RepoRoot $fxRe -CanonicalSha $curInstall

        # VAL_APPR_REEVAL_STALE_STAMP
        $jobStale = 'JOB-APPR-CONT-VAL-REEVAL-STALE-001'
        $ridStale = 'intake-apprreevalstale'
        $typedStale = Get-JobLifecycleContinuationTypedRequestId $ridStale
        $shaStale = New-FxJobMd -InboxDir $fxReInbox -JobId $jobStale -Allow $reportRelRe
        Save-JobIntakeJobRecord -RepoRoot $fxRe -JobId $jobStale -Rec (New-BlockedRec -JobId $jobStale -Rid $ridStale `
                -TypedRid $typedStale -Sha $shaStale -Allow @($reportRelRe) -BlockedInstallSha $oldInstall)
        Write-AgentOk -RepoRoot $fxRe -Rid $ridStale -JobId $jobStale -Paths @($reportRelRe) `
            -OutcomeKind 'noop' -Diagnostics $gateDiagRe
        Write-TypedOk -RepoRoot $fxRe -Rid $typedStale
        $aStale = Invoke-JobApprovalContinuationCycle -RepoRoot $fxRe
        $recStale = Read-JobIntakeJobRecord -RepoRoot $fxRe -JobId $jobStale
        $blockedStale = Get-JobIntakeRecProp $recStale 'approval_blocked'
        $reevalSha = Get-JobIntakeRecProp $recStale 'approval_reevaluated_install_sha'
        if ($aStale.Status -eq 'ACTION_REQUIRED_SENT' -and [bool]$aStale.Notified `
                -and $aStale.JobId -eq $jobStale `
                -and -not (Test-JobApprovalContinuationTruthy $blockedStale) `
                -and $reevalSha -eq $curInstall) {
            Write-Val 'VAL_APPR_REEVAL_STALE_STAMP=PASS'
        }
        else {
            Write-Val ("VAL_APPR_REEVAL_STALE_STAMP=FAIL status={0} job={1} blocked={2} reeval={3}" -f `
                    $aStale.Status, $aStale.JobId, $blockedStale, $reevalSha)
            $fail++
        }

        # VAL_APPR_REEVAL_NO_STAMP (REAL-010 shape)
        $jobNoStamp = 'JOB-APPR-CONT-VAL-REEVAL-NOSTAMP-001'
        $ridNoStamp = 'intake-apprreevalnostamp'
        $typedNoStamp = Get-JobLifecycleContinuationTypedRequestId $ridNoStamp
        $shaNoStamp = New-FxJobMd -InboxDir $fxReInbox -JobId $jobNoStamp -Allow $reportRelRe
        Save-JobIntakeJobRecord -RepoRoot $fxRe -JobId $jobNoStamp -Rec (New-BlockedRec -JobId $jobNoStamp -Rid $ridNoStamp `
                -TypedRid $typedNoStamp -Sha $shaNoStamp -Allow @($reportRelRe))
        Write-AgentOk -RepoRoot $fxRe -Rid $ridNoStamp -JobId $jobNoStamp -Paths @($reportRelRe) `
            -OutcomeKind 'noop' -Diagnostics $gateDiagRe
        Write-TypedOk -RepoRoot $fxRe -Rid $typedNoStamp
        $aNoStamp = Invoke-JobApprovalContinuationCycle -RepoRoot $fxRe
        $recNoStamp = Read-JobIntakeJobRecord -RepoRoot $fxRe -JobId $jobNoStamp
        if ($aNoStamp.Status -eq 'ACTION_REQUIRED_SENT' -and $aNoStamp.JobId -eq $jobNoStamp `
                -and -not (Test-JobApprovalContinuationTruthy (Get-JobIntakeRecProp $recNoStamp 'approval_blocked')) `
                -and (Get-JobIntakeRecProp $recNoStamp 'approval_reevaluated_install_sha') -eq $curInstall) {
            Write-Val 'VAL_APPR_REEVAL_NO_STAMP=PASS'
        }
        else {
            Write-Val ("VAL_APPR_REEVAL_NO_STAMP=FAIL status={0} job={1} blocked={2}" -f `
                    $aNoStamp.Status, $aNoStamp.JobId, (Get-JobIntakeRecProp $recNoStamp 'approval_blocked'))
            $fail++
        }

        # VAL_APPR_REEVAL_CURRENT_STAMP — only this blocked job remains selectable
        # (prior reeval jobs are notified). Stamp == current → no write.
        $jobCur = 'JOB-APPR-CONT-VAL-REEVAL-CURRENT-001'
        $ridCur = 'intake-apprreevalcur'
        $typedCur = Get-JobLifecycleContinuationTypedRequestId $ridCur
        $shaCur = New-FxJobMd -InboxDir $fxReInbox -JobId $jobCur -Allow $reportRelRe
        Save-JobIntakeJobRecord -RepoRoot $fxRe -JobId $jobCur -Rec (New-BlockedRec -JobId $jobCur -Rid $ridCur `
                -TypedRid $typedCur -Sha $shaCur -Allow @($reportRelRe) -BlockedInstallSha $curInstall)
        Write-AgentOk -RepoRoot $fxRe -Rid $ridCur -JobId $jobCur -Paths @($reportRelRe) `
            -OutcomeKind 'noop' -Diagnostics $gateDiagRe
        Write-TypedOk -RepoRoot $fxRe -Rid $typedCur
        $beforeCurPath = Join-Path (Get-JobIntakeRoot $fxRe) ('jobs\' + $jobCur + '.json')
        $beforeCurBytes = [System.IO.File]::ReadAllBytes($beforeCurPath)
        $aCur = Invoke-JobApprovalContinuationCycle -RepoRoot $fxRe
        $afterCurBytes = [System.IO.File]::ReadAllBytes($beforeCurPath)
        $recCur = Read-JobIntakeJobRecord -RepoRoot $fxRe -JobId $jobCur
        $unchanged = ($beforeCurBytes.Length -eq $afterCurBytes.Length)
        if ($unchanged) {
            for ($i = 0; $i -lt $beforeCurBytes.Length; $i++) {
                if ($beforeCurBytes[$i] -ne $afterCurBytes[$i]) { $unchanged = $false; break }
            }
        }
        if ($aCur.JobId -ne $jobCur `
                -and (Test-JobApprovalContinuationTruthy (Get-JobIntakeRecProp $recCur 'approval_blocked')) `
                -and (Get-JobIntakeRecProp $recCur 'approval_blocked_install_sha') -eq $curInstall `
                -and $unchanged) {
            Write-Val 'VAL_APPR_REEVAL_CURRENT_STAMP=PASS'
        }
        else {
            Write-Val ("VAL_APPR_REEVAL_CURRENT_STAMP=FAIL status={0} job={1} blocked={2} unchanged={3}" -f `
                    $aCur.Status, $aCur.JobId, (Get-JobIntakeRecProp $recCur 'approval_blocked'), $unchanged)
            $fail++
        }

        # VAL_APPR_REEVAL_REBLOCKS
        $jobReb = 'JOB-APPR-CONT-VAL-REEVAL-REBLOCK-001'
        $ridReb = 'intake-apprreevalreb'
        $typedReb = Get-JobLifecycleContinuationTypedRequestId $ridReb
        $shaReb = New-FxJobMd -InboxDir $fxReInbox -JobId $jobReb -Allow $reportRelRe
        Save-JobIntakeJobRecord -RepoRoot $fxRe -JobId $jobReb -Rec (New-BlockedRec -JobId $jobReb -Rid $ridReb `
                -TypedRid $typedReb -Sha $shaReb -Allow @($reportRelRe) -BlockedInstallSha $oldInstall)
        Write-AgentOk -RepoRoot $fxRe -Rid $ridReb -JobId $jobReb -Paths @($reportRelRe) -OutcomeKind 'noop'
        Write-TypedOk -RepoRoot $fxRe -Rid $typedReb
        $aReb1 = Invoke-JobApprovalContinuationCycle -RepoRoot $fxRe
        $recReb1 = Read-JobIntakeJobRecord -RepoRoot $fxRe -JobId $jobReb
        $stampReb1 = Get-JobIntakeRecProp $recReb1 'approval_blocked_install_sha'
        $beforeReb2 = [System.IO.File]::ReadAllBytes((Join-Path (Get-JobIntakeRoot $fxRe) ('jobs\' + $jobReb + '.json')))
        $aReb2 = Invoke-JobApprovalContinuationCycle -RepoRoot $fxRe
        $afterReb2 = [System.IO.File]::ReadAllBytes((Join-Path (Get-JobIntakeRoot $fxRe) ('jobs\' + $jobReb + '.json')))
        $rebUnchanged = ($beforeReb2.Length -eq $afterReb2.Length)
        if ($rebUnchanged) {
            for ($i = 0; $i -lt $beforeReb2.Length; $i++) {
                if ($beforeReb2[$i] -ne $afterReb2[$i]) { $rebUnchanged = $false; break }
            }
        }
        $recReb2 = Read-JobIntakeJobRecord -RepoRoot $fxRe -JobId $jobReb
        if ($aReb1.Status -eq 'BLOCKED' -and $aReb1.Reason -eq 'AGENT_NOT_COMPLETED_EDIT' -and $aReb1.JobId -eq $jobReb `
                -and $stampReb1 -eq $curInstall `
                -and (Test-JobApprovalContinuationTruthy (Get-JobIntakeRecProp $recReb1 'approval_blocked')) `
                -and $aReb2.JobId -ne $jobReb -and $rebUnchanged `
                -and (Get-JobIntakeRecProp $recReb2 'approval_blocked_install_sha') -eq $curInstall) {
            Write-Val 'VAL_APPR_REEVAL_REBLOCKS=PASS'
        }
        else {
            Write-Val ("VAL_APPR_REEVAL_REBLOCKS=FAIL s1={0}/{1} stamp={2} s2job={3} unchanged={4}" -f `
                    $aReb1.Status, $aReb1.Reason, $stampReb1, $aReb2.JobId, $rebUnchanged)
            $fail++
        }

        # --- DISPATCH-034: VAL_APPR_BLOCK_NOTIFY ---
        $jobBn = 'JOB-APPR-CONT-VAL-BLOCK-NOTIFY-001'
        $ridBn = 'intake-apprblocknotify'
        $typedBn = Get-JobLifecycleContinuationTypedRequestId $ridBn
        $shaBn = New-FxJobMd -InboxDir $fxReInbox -JobId $jobBn -Allow $reportRelRe
        # Agent result missing → hard block (AGENT_RESULT_MISSING)
        Save-JobIntakeJobRecord -RepoRoot $fxRe -JobId $jobBn -Rec (New-ReadyRec -JobId $jobBn -Rid $ridBn `
                -TypedRid $typedBn -Sha $shaBn -Allow @($reportRelRe))
        Write-TypedOk -RepoRoot $fxRe -Rid $typedBn
        # no agent result → block
        $script:JobIntakeNotifyCaptureDir = (Join-Path $fxRe 'appr-block-cap')
        New-Item -ItemType Directory -Force -Path $script:JobIntakeNotifyCaptureDir | Out-Null
        $script:JobIntakeNotifyDryRun = $true
        $aBn1 = Invoke-JobApprovalContinuationForJob -RepoRoot $fxRe -JobId $jobBn `
            -Rec (Read-JobIntakeJobRecord -RepoRoot $fxRe -JobId $jobBn)
        $recBn1 = Read-JobIntakeJobRecord -RepoRoot $fxRe -JobId $jobBn
        $capsBn1 = @(Get-ChildItem -LiteralPath $script:JobIntakeNotifyCaptureDir -Filter ('BLOCKED-' + $jobBn + '.json') -EA SilentlyContinue)
        $aBn2 = Invoke-JobApprovalContinuationCycle -RepoRoot $fxRe
        $capsBn2 = @(Get-ChildItem -LiteralPath $script:JobIntakeNotifyCaptureDir -Filter ('BLOCKED-' + $jobBn + '.json') -EA SilentlyContinue)
        # Re-arm (simulate DISPATCH-032) then re-block — move prior capture so overwrite is visible as a new send.
        $capBnPath = Join-Path $script:JobIntakeNotifyCaptureDir ('BLOCKED-' + $jobBn + '.json')
        $capBnArch = Join-Path $script:JobIntakeNotifyCaptureDir ('BLOCKED-' + $jobBn + '.first.json')
        if (Test-Path -LiteralPath $capBnPath) { Move-Item -LiteralPath $capBnPath -Destination $capBnArch -Force }
        [void](Save-JobApprovalContinuationPatch -RepoRoot $fxRe -JobId $jobBn `
                -Rec (Read-JobIntakeJobRecord -RepoRoot $fxRe -JobId $jobBn) -Patch @{
                approval_ready          = $true
                approval_blocked        = $false
                approval_block_notified = $false
            })
        $aBn3 = Invoke-JobApprovalContinuationForJob -RepoRoot $fxRe -JobId $jobBn `
            -Rec (Read-JobIntakeJobRecord -RepoRoot $fxRe -JobId $jobBn)
        $recBn3 = Read-JobIntakeJobRecord -RepoRoot $fxRe -JobId $jobBn
        $capsBn3 = @(Get-ChildItem -LiteralPath $script:JobIntakeNotifyCaptureDir -Filter ('BLOCKED-' + $jobBn + '.json') -EA SilentlyContinue)
        $bnOk = ($aBn1.Status -eq 'BLOCKED') `
            -and (Test-JobApprovalContinuationTruthy (Get-JobIntakeRecProp $recBn1 'approval_block_notified')) `
            -and ($capsBn1.Count -eq 1) `
            -and ($capsBn2.Count -eq 1) `
            -and ($aBn3.Status -eq 'BLOCKED') `
            -and ($capsBn3.Count -eq 1) `
            -and (Test-Path -LiteralPath $capBnArch) `
            -and (Test-JobApprovalContinuationTruthy (Get-JobIntakeRecProp $recBn3 'approval_block_notified'))
        if ($bnOk) {
            Write-Val 'VAL_APPR_BLOCK_NOTIFY=PASS'
        }
        else {
            Write-Val ("VAL_APPR_BLOCK_NOTIFY=FAIL s1={0} notified={1} c1={2} c2={3} s3={4} c3={5} arch={6} n3={7}" -f `
                    $aBn1.Status, (Get-JobIntakeRecProp $recBn1 'approval_block_notified'), `
                    $capsBn1.Count, $capsBn2.Count, $aBn3.Status, $capsBn3.Count, `
                    (Test-Path -LiteralPath $capBnArch), (Get-JobIntakeRecProp $recBn3 'approval_block_notified'))
            $fail++
        }
        $script:JobIntakeNotifyCaptureDir = ''
        $script:JobIntakeNotifyDryRun = $true

        # VAL_APPR_REEVAL_NO_INSTALL_RECORD
        $instPath = Join-Path $fxRe 'PIPELINE_INSTALLATION.md'
        if (Test-Path -LiteralPath $instPath) { Remove-Item -LiteralPath $instPath -Force }
        $jobNoInst = 'JOB-APPR-CONT-VAL-REEVAL-NOINST-001'
        $ridNoInst = 'intake-apprreevalnoinst'
        $typedNoInst = Get-JobLifecycleContinuationTypedRequestId $ridNoInst
        $shaNoInst = New-FxJobMd -InboxDir $fxReInbox -JobId $jobNoInst -Allow $reportRelRe
        Save-JobIntakeJobRecord -RepoRoot $fxRe -JobId $jobNoInst -Rec (New-BlockedRec -JobId $jobNoInst -Rid $ridNoInst `
                -TypedRid $typedNoInst -Sha $shaNoInst -Allow @($reportRelRe) -BlockedInstallSha $oldInstall)
        Write-AgentOk -RepoRoot $fxRe -Rid $ridNoInst -JobId $jobNoInst -Paths @($reportRelRe) `
            -OutcomeKind 'noop' -Diagnostics $gateDiagRe
        Write-TypedOk -RepoRoot $fxRe -Rid $typedNoInst
        $beforeNoInst = [System.IO.File]::ReadAllBytes((Join-Path (Get-JobIntakeRoot $fxRe) ('jobs\' + $jobNoInst + '.json')))
        $aNoInst = Invoke-JobApprovalContinuationCycle -RepoRoot $fxRe
        $afterNoInst = [System.IO.File]::ReadAllBytes((Join-Path (Get-JobIntakeRoot $fxRe) ('jobs\' + $jobNoInst + '.json')))
        $noInstUnchanged = ($beforeNoInst.Length -eq $afterNoInst.Length)
        if ($noInstUnchanged) {
            for ($i = 0; $i -lt $beforeNoInst.Length; $i++) {
                if ($beforeNoInst[$i] -ne $afterNoInst[$i]) { $noInstUnchanged = $false; break }
            }
        }
        $recNoInst = Read-JobIntakeJobRecord -RepoRoot $fxRe -JobId $jobNoInst
        if ($aNoInst.JobId -ne $jobNoInst -and $noInstUnchanged `
                -and (Test-JobApprovalContinuationTruthy (Get-JobIntakeRecProp $recNoInst 'approval_blocked')) `
                -and [string]::IsNullOrWhiteSpace((Get-JobIntakeRecProp $recNoInst 'approval_reevaluated_install_sha'))) {
            Write-Val 'VAL_APPR_REEVAL_NO_INSTALL_RECORD=PASS'
        }
        else {
            Write-Val ("VAL_APPR_REEVAL_NO_INSTALL_RECORD=FAIL status={0} job={1} unchanged={2}" -f `
                    $aNoInst.Status, $aNoInst.JobId, $noInstUnchanged)
            $fail++
        }
    }
    finally {
        $script:JobIntakeStateOverride = $prevIntake
        $script:AgentTaskBridgeSpoolOverride = $prevAgent
        $script:TypedBridgeSpoolOverride = $prevTyped
        $env:JOB_INTAKE_STATE_OVERRIDE = $prevIntake
        $env:AGENT_TASK_BRIDGE_SPOOL_OVERRIDE = $prevAgent
        $env:TYPED_BRIDGE_SPOOL_OVERRIDE = $prevTyped
        try { Remove-Item -LiteralPath $fxRe -Recurse -Force -ErrorAction SilentlyContinue } catch { }
    }
}
finally {
    $script:JobIntakeStateOverride = ''
    $script:AgentTaskBridgeSpoolOverride = ''
    $script:TypedBridgeSpoolOverride = ''
    $script:JobApprovalContinuationDryRun = $false
    Remove-Item Env:JOB_INTAKE_STATE_OVERRIDE -ErrorAction SilentlyContinue
    Remove-Item Env:AGENT_TASK_BRIDGE_SPOOL_OVERRIDE -ErrorAction SilentlyContinue
    Remove-Item Env:TYPED_BRIDGE_SPOOL_OVERRIDE -ErrorAction SilentlyContinue
    try { Remove-Item -LiteralPath $fx -Recurse -Force -ErrorAction SilentlyContinue } catch { }
}

Write-Val ("JOB_APPROVAL_CONTINUATION_LOCAL_VALIDATION_FAILS={0}" -f $fail)
if ($fail -eq 0) {
    Write-Val 'JOB_APPROVAL_CONTINUATION_LOCAL_VALIDATION=PASS'
    exit 0
}
Write-Val 'JOB_APPROVAL_CONTINUATION_LOCAL_VALIDATION=FAIL'
exit 1
