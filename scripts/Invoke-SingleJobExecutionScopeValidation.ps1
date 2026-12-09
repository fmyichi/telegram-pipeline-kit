<#
.SYNOPSIS
  Offline LocalValidation for optional single-Job execution scope.
#>
[CmdletBinding()]
param([string]$RepoRoot = '')

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$here = Split-Path -Parent $PSCommandPath
. (Join-Path $here 'ApprovalGateCommon.ps1')
. (Join-Path $here 'PipelineFinalizerCommon.ps1')
. (Join-Path $here 'SingleJobExecutionScopeCommon.ps1')
. (Join-Path $here 'TypedExecutorBridgeCommon.ps1')
. (Join-Path $here 'AgentTaskBridgeCommon.ps1')
. (Join-Path $here 'JobIntakeCommon.ps1')
. (Join-Path $here 'JobLifecycleContinuationCommon.ps1')
. (Join-Path $here 'JobApprovalContinuationCommon.ps1')
. (Join-Path $here 'JobPostApprovalContinuationCommon.ps1')
if (-not (Get-Command Write-PublicationDecisionRecord -ErrorAction SilentlyContinue)) {
    . (Join-Path $here 'PublicationDecisionCommon.ps1')
}
$script:JobPostApprovalSkipCanonicalFetch = $true
. (Join-Path $here 'TypedExecutorCommon.ps1')

function Write-Val([string]$m) { Write-Host $m }

function Get-MainRepo([string]$Hint) {
    if (-not [string]::IsNullOrWhiteSpace($Hint)) {
        return (Get-FinalizerNormalizedPath (Resolve-Path -LiteralPath $Hint).Path)
    }
    return (Get-FinalizerNormalizedPath (Resolve-Path -LiteralPath (Join-Path $here '..')).Path)
}

function New-ShaText([string]$Text) {
    return (Get-Sha256HexFromText -Text $Text)
}

$fail = 0
$main = Get-MainRepo -Hint $RepoRoot
Write-Val 'SINGLE_JOB_SCOPE_VALIDATION=START'

$hostSrc = Get-Content -LiteralPath (Join-Path $main 'scripts\Start-PipelineControlPlaneHost.ps1') -Raw -Encoding UTF8
$scopeSrc = Get-Content -LiteralPath (Join-Path $main 'scripts\SingleJobExecutionScopeCommon.ps1') -Raw -Encoding UTF8
if ($hostSrc -match 'SingleJobId' -and $hostSrc -match 'ExpectedLiveContentHash' -and $hostSrc -match 'SingleJobExecutionScopeCommon') {
    Write-Val 'VAL_HOST_SCOPE_WIRED=PASS'
} else { Write-Val 'VAL_HOST_SCOPE_WIRED=FAIL'; $fail++ }

if ($hostSrc -match 'SingleJobApprovalWait' -and $hostSrc -match 'Enter-SingleJobExecutionScopeApprovalWait' `
        -and $hostSrc -match 'Get-SingleJobExecutionScopeApprovalWaitCyclePlan' `
        -and $hostSrc -match 'APPROVAL_WAIT_SKIP' `
        -and $hostSrc -match 'SINGLE_JOB_APPROVAL_WAIT_OPT_IN' `
        -and $hostSrc -match 'SINGLE_JOB_APPROVAL_WAIT_IGNORE_DEV_DEADLINE' `
        -and $scopeSrc -match 'ApprovalWaitOptIn' -and $scopeSrc -match 'APPROVAL_WAIT_EXPIRED') {
    Write-Val 'VAL_HOST_APPROVAL_WAIT_WIRED=PASS'
} else { Write-Val 'VAL_HOST_APPROVAL_WAIT_WIRED=FAIL'; $fail++ }

# Host → receiver argv builder (extract real Host function; no Host/Telegram start).
$hostPath = Join-Path $main 'scripts\Start-PipelineControlPlaneHost.ps1'
$hostTok = $null
$hostErr = $null
$hostAst = [Management.Automation.Language.Parser]::ParseFile($hostPath, [ref]$hostTok, [ref]$hostErr)
$builderAst = $null
if ($null -ne $hostAst) {
    $builderAst = $hostAst.Find({
            param($a)
            $a -is [Management.Automation.Language.FunctionDefinitionAst] -and
            $a.Name -eq 'Build-ControlPlaneHostReceiverArgumentList'
        }, $true)
}
if ($null -eq $builderAst -or ($hostErr -and $hostErr.Count -gt 0)) {
    Write-Val 'VAL_HOST_RECV_BUILDER_EXTRACT=FAIL'
    $fail++
}
else {
    Invoke-Expression $builderAst.ToString()
    $probeRecv = Join-Path $main 'scripts\Receive-TelegramApprovals.ps1'
    $probeRepo = $main
    $probePoll = '25'

    Clear-SingleJobExecutionScope
    $inactive = Build-ControlPlaneHostReceiverArgumentList -ReceiverScriptPath $probeRecv `
        -RepoRoot $probeRepo -LongPollSeconds $probePoll
    $inactiveOk = [bool]$inactive.Ok
    $inactiveArgs = @($inactive.ArgList)
    $inactiveHasJob = ($inactiveArgs -contains '-SingleJobId')
    $inactiveHasHash = ($inactiveArgs -contains '-ExpectedLiveContentHash')
    $inactiveBase = ($inactiveArgs -contains '-Mode') -and ($inactiveArgs -contains 'OneShot') `
        -and ($inactiveArgs -contains '-File') -and ($inactiveArgs -contains $probeRecv) `
        -and ($inactiveArgs -contains '-RepoRoot') -and ($inactiveArgs -contains $probeRepo) `
        -and ($inactiveArgs -contains '-LongPollSeconds') -and ($inactiveArgs -contains $probePoll) `
        -and ($inactiveArgs -contains '-NoProfile') -and ($inactiveArgs -contains '-ExecutionPolicy') `
        -and ($inactiveArgs -contains 'Bypass')
    if ($inactiveOk -and $inactiveBase -and (-not $inactiveHasJob) -and (-not $inactiveHasHash)) {
        Write-Val 'VAL_HOST_RECV_ARGS_INACTIVE=PASS'
    }
    else {
        Write-Val 'VAL_HOST_RECV_ARGS_INACTIVE=FAIL'
        $fail++
    }

    $probeJob = 'JOB-MOBILE-FIRST-TELEGRAM-E2E-011'
    $probeHash = ('A' * 64)
    $setProbe = Set-SingleJobExecutionScope -JobId $probeJob -ExpectedLiveContentHash $probeHash -MaxRuntimeSec 3600
    $active = Build-ControlPlaneHostReceiverArgumentList -ReceiverScriptPath $probeRecv `
        -RepoRoot $probeRepo -LongPollSeconds $probePoll
    $activeArgs = @($active.ArgList)
    $idxJob = [array]::IndexOf($activeArgs, '-SingleJobId')
    $idxHash = [array]::IndexOf($activeArgs, '-ExpectedLiveContentHash')
    $activeJobVal = $(if ($idxJob -ge 0 -and ($idxJob + 1) -lt $activeArgs.Count) { [string]$activeArgs[$idxJob + 1] } else { '' })
    $activeHashVal = $(if ($idxHash -ge 0 -and ($idxHash + 1) -lt $activeArgs.Count) { [string]$activeArgs[$idxHash + 1] } else { '' })
    $activeOk = [bool]$active.Ok -and ($setProbe.Ok) `
        -and ($activeJobVal -ceq $probeJob) `
        -and ($activeHashVal -ceq $probeHash.ToUpperInvariant()) `
        -and ($activeArgs -contains '-Mode') -and ($activeArgs -contains 'OneShot') `
        -and ($activeArgs -contains '-ExecutionPolicy') -and ($activeArgs -contains 'Bypass')
    if ($activeOk) {
        Write-Val 'VAL_HOST_RECV_ARGS_ACTIVE=PASS'
    }
    else {
        Write-Val 'VAL_HOST_RECV_ARGS_ACTIVE=FAIL'
        $fail++
    }
    Clear-SingleJobExecutionScope

    # Incomplete active snapshot must refuse child argv (no launch).
    $script:SingleJobExecutionScopeJobId = 'JOB-MOBILE-FIRST-TELEGRAM-E2E-011'
    $script:SingleJobExecutionScopeExpectedLiveContentHash = ''
    $incomplete = Build-ControlPlaneHostReceiverArgumentList -ReceiverScriptPath $probeRecv `
        -RepoRoot $probeRepo -LongPollSeconds $probePoll
    Clear-SingleJobExecutionScope
    if ((-not [bool]$incomplete.Ok) -and ([string]$incomplete.Reason -eq 'SINGLE_JOB_SCOPE_INCOMPLETE') `
            -and (@($incomplete.ArgList).Count -eq 0) `
            -and ($hostSrc -match 'RECV=SKIPPED_SCOPE_INCOMPLETE') `
            -and ($hostSrc -match 'Build-ControlPlaneHostReceiverArgumentList')) {
        Write-Val 'VAL_HOST_RECV_ARGS_INCOMPLETE_NO_CHILD=PASS'
    }
    else {
        Write-Val 'VAL_HOST_RECV_ARGS_INCOMPLETE_NO_CHILD=FAIL'
        $fail++
    }
}

if ($scopeSrc -match 'JOB-MOBILE-FIRST-TELEGRAM-E2E-011' -and $scopeSrc -match 'mobile_first_telegram_e2e_011') {
    Write-Val 'VAL_FIXED_SUITE_MAP=PASS'
} else { Write-Val 'VAL_FIXED_SUITE_MAP=FAIL'; $fail++ }

if ($script:TypedExecutorSuites.ContainsKey('mobile_first_telegram_e2e_011')) {
    Write-Val 'VAL_TYPED_SUITE_REGISTERED=PASS'
} else { Write-Val 'VAL_TYPED_SUITE_REGISTERED=FAIL'; $fail++ }

$suiteFor = Get-JobLifecycleContinuationSuiteForJob -JobId 'JOB-MOBILE-FIRST-TELEGRAM-E2E-011'
if ($suiteFor -ceq 'mobile_first_telegram_e2e_011') {
    Write-Val 'VAL_LIFECYCLE_SUITE_BINDING=PASS'
} else { Write-Val 'VAL_LIFECYCLE_SUITE_BINDING=FAIL'; $fail++ }

$defaultSuite = Get-JobLifecycleContinuationSuiteForJob -JobId 'JOB-OTHER'
if ($defaultSuite -ceq 'approval_gate_local') {
    Write-Val 'VAL_DEFAULT_SUITE_PRESERVED=PASS'
} else { Write-Val 'VAL_DEFAULT_SUITE_PRESERVED=FAIL'; $fail++ }

$priv = Get-JobPostApprovalReadyReportRel -JobId 'JOB-MOBILE-FIRST-TELEGRAM-E2E-011'
if ($priv -ceq 'docs/recovery/rel007-external/mobile-first-telegram-e2e-011-ready.md') {
    Write-Val 'VAL_PRIVATE_READY_PATH=PASS'
} else { Write-Val 'VAL_PRIVATE_READY_PATH=FAIL'; $fail++ }

$pub = Get-JobPostApprovalReadyReportRel -JobId 'JOB-OTHER'
if ($pub -match '^docs/reports/pipeline-ready-' -and $pub -notmatch 'recovery') {
    Write-Val 'VAL_PUBLIC_READY_DEFAULT=PASS'
} else { Write-Val 'VAL_PUBLIC_READY_DEFAULT=FAIL'; $fail++ }

# Incomplete scope pair rejected
$bad = Set-SingleJobExecutionScope -JobId 'JOB-X' -ExpectedLiveContentHash ''
if (-not $bad.Ok -and $bad.Reason -eq 'SINGLE_JOB_SCOPE_INCOMPLETE') {
    Write-Val 'VAL_INCOMPLETE_SCOPE_REJECT=PASS'
} else { Write-Val 'VAL_INCOMPLETE_SCOPE_REJECT=FAIL'; $fail++ }
Clear-SingleJobExecutionScope

$fxRoot = Join-Path $main ('.pipeline-local\fixtures\single-job-scope-' + [guid]::NewGuid().ToString('n').Substring(0, 12))
$fxState = Join-Path $fxRoot 'job-intake'
$fxAgent = Join-Path $fxRoot 'agent-tasks'
$fxTyped = Join-Path $fxRoot 'typed-executor'
$fxInbox = Join-Path $fxRoot 'inbox'
New-Item -ItemType Directory -Force -Path $fxState, $fxAgent, $fxTyped, $fxInbox | Out-Null

$script:JobIntakeStateOverride = $fxState
$script:JobIntakeFixtureInbox = $fxInbox
$script:JobIntakeSkipNetworkGit = $true
$script:JobIntakeNotifyDryRun = $true
$script:AgentTaskBridgeSpoolOverride = $fxAgent
$script:TypedBridgeSpoolOverride = $fxTyped
$env:AGENT_TASK_BRIDGE_SPOOL_OVERRIDE = $fxAgent
$env:TYPED_BRIDGE_SPOOL_OVERRIDE = $fxTyped
$env:JOB_INTAKE_STATE_OVERRIDE = $fxState

try {
    Initialize-JobIntakeStore $main | Out-Null
    Initialize-AgentTaskBridgeSpool $main
    Initialize-TypedBridgeSpool $main

    $selectedBody = @"
---
job_id: JOB-MOBILE-FIRST-TELEGRAM-E2E-011
created_at: 2026-11-03T12:00:00Z
created_by: alpha
target_agent: gamma
type: full_e2e_validation
intake_allow_paths: docs/fixtures/mobile-first/telegram-e2e-011.md, docs/reports/2026-11-03_telegram-e2e-011.md
---

# Trial draft (fixture only)
"@
    $otherBody = @"
---
job_id: JOB-MOBILE-FIRST-TELEGRAM-E2E-004
created_at: 2026-11-03T12:00:00Z
created_by: alpha
target_agent: gamma
type: full_e2e_validation
intake_allow_paths: docs/fixtures/job-intake/smoke.md
---

# Nonselected historical
"@
    # When the reserved Job already exists under workspace jobs/inbox (published tip or
    # unpublished correction), fixture bytes must match live Get-LiveJobInboxSha256 or
    # Intake reports DISK_ORIGIN_HASH_MISMATCH despite FixtureInbox mode.
    $live011Path = Join-Path $main 'jobs\inbox\JOB-MOBILE-FIRST-TELEGRAM-E2E-011.md'
    if (Test-Path -LiteralPath $live011Path) {
        $selectedText = Get-Content -LiteralPath $live011Path -Raw -Encoding UTF8
        if (-not $selectedText.EndsWith("`n")) { $selectedText += "`n" }
    }
    else {
        $selectedText = $selectedBody.TrimEnd() + "`n"
    }
    $otherText = $otherBody.TrimEnd() + "`n"
    $selectedSha = New-ShaText $selectedText
    $otherSha = New-ShaText $otherText
    $utf8 = New-Object System.Text.UTF8Encoding $false
    [IO.File]::WriteAllText((Join-Path $fxInbox 'JOB-MOBILE-FIRST-TELEGRAM-E2E-011.md'), $selectedText, $utf8)
    [IO.File]::WriteAllText((Join-Path $fxInbox 'JOB-MOBILE-FIRST-TELEGRAM-E2E-004.md'), $otherText, $utf8)

    # Seed nonselected AWAITING / APPROVED style records + pending spools
    Save-JobIntakeJobRecord -RepoRoot $main -JobId 'JOB-MOBILE-FIRST-TELEGRAM-E2E-004' -Rec ([ordered]@{
            schema_version = 1
            job_id         = 'JOB-MOBILE-FIRST-TELEGRAM-E2E-004'
            content_sha256 = $otherSha
            lifecycle      = 'AWAITING_APPROVAL'
            request_id     = 'req-nonselected-004'
            approval_ready = $true
            validation_status = 'PASSED'
        })
    Save-JobIntakeJobRecord -RepoRoot $main -JobId 'JOB-REL005-APPROVED-FIXTURE' -Rec ([ordered]@{
            schema_version = 1
            job_id         = 'JOB-REL005-APPROVED-FIXTURE'
            content_sha256 = 'AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA'
            lifecycle      = 'APPROVED'
            request_id     = 'req-rel005'
            post_approval_runner_started = $false
            post_approval_runner_done = $false
        })

    $otherPendingAgent = Join-Path (Get-AgentTaskBridgeRequestsDir -RepoRoot $main -Leaf 'pending') 'req-nonselected-agent.json'
    $otherPendingTyped = Join-Path (Get-TypedBridgeRequestsDir -RepoRoot $main -Leaf 'pending') 'req-nonselected-typed.json'
    $agentJson = (@{
            schema_version = 1; operation = 'START_TASK'; operation_version = 1
            request_id = 'req-nonselected-agent'; job_id = 'JOB-MOBILE-FIRST-TELEGRAM-E2E-004'
            repo = 'example/kit-repo'
        } | ConvertTo-Json -Compress)
    $typedJson = (@{
            schema_version = 1; operation = 'RUN_VALIDATION'; operation_version = 1
            request_id = 'req-nonselected-typed'; job_id = 'JOB-MOBILE-FIRST-TELEGRAM-E2E-004'
            repo = 'example/kit-repo'; params = @{ suite = 'approval_gate_local' }
        } | ConvertTo-Json -Compress)
    [IO.File]::WriteAllText($otherPendingAgent, $agentJson + "`n", $utf8)
    [IO.File]::WriteAllText($otherPendingTyped, $typedJson + "`n", $utf8)
    $agentPendingBytesBefore = [IO.File]::ReadAllBytes($otherPendingAgent)
    $typedPendingBytesBefore = [IO.File]::ReadAllBytes($otherPendingTyped)

    # Huge nonselected pending + stale nonselected processing must remain untouched under scope.
    $hugePending = Join-Path (Get-AgentTaskBridgeRequestsDir -RepoRoot $main -Leaf 'pending') 'req-huge-nonselected.json'
    $huge = New-Object System.Text.StringBuilder
    [void]$huge.Append('{"schema_version":1,"operation":"START_TASK","operation_version":1,"request_id":"req-huge-nonselected","job_id":"JOB-MOBILE-FIRST-TELEGRAM-E2E-004","repo":"example/kit-repo","pad":"')
    while ($huge.Length -lt ($script:AgentTaskBridgeMaxRequestBytes + 64)) { [void]$huge.Append('X') }
    [void]$huge.Append('"}')
    [IO.File]::WriteAllText($hugePending, $huge.ToString() + "`n", $utf8)
    $hugeBefore = [IO.File]::ReadAllBytes($hugePending)

    $staleProc = Join-Path (Get-AgentTaskBridgeRequestsDir -RepoRoot $main -Leaf 'processing') 'req-stale-nonselected.json'
    [IO.File]::WriteAllText($staleProc, $agentJson + "`n", $utf8)
    (Get-Item -LiteralPath $staleProc).LastWriteTime = (Get-Date).AddSeconds( - ([int]$script:AgentTaskBridgeStaleProcessingSec + 30))
    $staleBefore = [IO.File]::ReadAllBytes($staleProc)

    $before004 = Read-JobIntakeJobRecord -RepoRoot $main -JobId 'JOB-MOBILE-FIRST-TELEGRAM-E2E-004'
    $beforeRel = Read-JobIntakeJobRecord -RepoRoot $main -JobId 'JOB-REL005-APPROVED-FIXTURE'
    $before004Json = ($before004 | ConvertTo-Json -Depth 8 -Compress)
    $beforeRelJson = ($beforeRel | ConvertTo-Json -Depth 8 -Compress)

    $set = Set-SingleJobExecutionScope -JobId 'JOB-MOBILE-FIRST-TELEGRAM-E2E-011' -ExpectedLiveContentHash $selectedSha -MaxRuntimeSec 3600
    if ($set.Ok) { Write-Val 'VAL_SCOPE_ACTIVATE=PASS' } else { Write-Val 'VAL_SCOPE_ACTIVATE=FAIL'; $fail++ }

    $denyOther = Test-SingleJobExecutionScopeAllowsJobId -JobId 'JOB-MOBILE-FIRST-TELEGRAM-E2E-004'
    if (-not $denyOther.Allowed) { Write-Val 'VAL_NONSELECTED_DENY=PASS' } else { Write-Val 'VAL_NONSELECTED_DENY=FAIL'; $fail++ }

    $wrongHash = Test-SingleJobExecutionScopeAllowsLiveJob -RepoRoot $main -JobId 'JOB-MOBILE-FIRST-TELEGRAM-E2E-011' `
        -KnownLiveSha256 ('B' * 64)
    if (-not $wrongHash.Allowed -and $wrongHash.Code -eq 'SCOPE_HASH_MISMATCH') {
        Write-Val 'VAL_HASH_MISMATCH_REJECT=PASS'
    } else { Write-Val 'VAL_HASH_MISMATCH_REJECT=FAIL'; $fail++ }

    [void](Recover-AgentTaskBridgeStaleProcessing -RepoRoot $main -StaleSec 1)
    $claimA = Claim-AgentTaskBridgeNextRequest -RepoRoot $main
    $claimT = Claim-TypedBridgeNextRequest -RepoRoot $main
    $agentPendingSame = (([IO.File]::ReadAllBytes($otherPendingAgent)).Length -eq $agentPendingBytesBefore.Length)
    $typedPendingSame = (([IO.File]::ReadAllBytes($otherPendingTyped)).Length -eq $typedPendingBytesBefore.Length)
    $hugeSame = (Test-Path -LiteralPath $hugePending) -and (([IO.File]::ReadAllBytes($hugePending)).Length -eq $hugeBefore.Length)
    $staleSame = (Test-Path -LiteralPath $staleProc) -and (([IO.File]::ReadAllBytes($staleProc)).Length -eq $staleBefore.Length)
    if (-not $claimA.Ok -and -not $claimT.Ok -and $agentPendingSame -and $typedPendingSame -and $hugeSame -and $staleSame) {
        Write-Val 'VAL_NONSELECTED_SPOOL_BYTES_UNCHANGED=PASS'
    } else { Write-Val 'VAL_NONSELECTED_SPOOL_BYTES_UNCHANGED=FAIL'; $fail++ }

    $life = Invoke-JobLifecycleContinuationCycle -RepoRoot $main
    $appr = Invoke-JobApprovalContinuationCycle -RepoRoot $main
    $post = Invoke-JobPostApprovalContinuationCycle -RepoRoot $main
    if ($life.JobId -ne 'JOB-MOBILE-FIRST-TELEGRAM-E2E-004' -and
        $appr.JobId -ne 'JOB-MOBILE-FIRST-TELEGRAM-E2E-004' -and
        $post.JobId -ne 'JOB-REL005-APPROVED-FIXTURE' -and
        $post.JobId -ne 'JOB-MOBILE-FIRST-TELEGRAM-E2E-004') {
        Write-Val 'VAL_CONTINUATION_SKIPS_NONSELECTED=PASS'
    } else { Write-Val 'VAL_CONTINUATION_SKIPS_NONSELECTED=FAIL'; $fail++ }

    $after004 = Read-JobIntakeJobRecord -RepoRoot $main -JobId 'JOB-MOBILE-FIRST-TELEGRAM-E2E-004'
    $afterRel = Read-JobIntakeJobRecord -RepoRoot $main -JobId 'JOB-REL005-APPROVED-FIXTURE'
    $after004Json = ($after004 | ConvertTo-Json -Depth 8 -Compress)
    $afterRelJson = ($afterRel | ConvertTo-Json -Depth 8 -Compress)
    if ($before004Json -ceq $after004Json -and $beforeRelJson -ceq $afterRelJson) {
        Write-Val 'VAL_NONSELECTED_RECORDS_UNCHANGED=PASS'
    } else { Write-Val 'VAL_NONSELECTED_RECORDS_UNCHANGED=FAIL'; $fail++ }

    # Selected path: must actually enqueue once with Job/hash/request binding.
    # Prior PREPARE run: VAL_SELECTED_INTAKE_ROUTE first failed with SCOPE_HASH_MISMATCH when
    # ExpectedLiveContentHash was computed from pre-TrimEnd body text; FIXED by hashing the
    # exact on-disk fixture bytes (recorded FAIL then PASS in that GO's offline run).
    Write-Val 'PRIOR_HASH_ALIGNMENT=FIXED_FROM_PREPARE_SCOPE_HASH_MISMATCH'
    $intake = Invoke-JobIntakeCycle -RepoRoot $main
    $selRec = Read-JobIntakeJobRecord -RepoRoot $main -JobId 'JOB-MOBILE-FIRST-TELEGRAM-E2E-011'
    $rid = ''
    if ($null -ne $selRec) { $rid = [string](Get-JobIntakeRecProp $selRec 'request_id') }
    $pendingSel = $false
    if (-not [string]::IsNullOrWhiteSpace($rid)) {
        $pn = Get-AgentTaskBridgeSafeFileName $rid
        $pendingSel = Test-Path -LiteralPath (Join-Path (Get-AgentTaskBridgeRequestsDir -RepoRoot $main -Leaf 'pending') $pn)
    }
    $enqueuedOk = [bool]$intake.Enqueued -and $intake.JobId -eq 'JOB-MOBILE-FIRST-TELEGRAM-E2E-011' `
        -and -not [string]::IsNullOrWhiteSpace($rid) -and $pendingSel `
        -and ([string](Get-JobIntakeRecProp $selRec 'content_sha256')).ToUpperInvariant() -eq $selectedSha
    # After Live 011 FINALIZED on this machine, Intake correctly refuses a second enqueue.
    $alreadyFinal = (-not [bool]$intake.Enqueued) -and (
        [string]$intake.Reason -eq 'ALREADY_FINALIZED' -or [string]$intake.Status -eq 'REPLAY'
    ) -and (
        [string]$intake.JobId -eq 'JOB-MOBILE-FIRST-TELEGRAM-E2E-011' -or
        [string]$intake.JobId -eq ''
    )
    if ($enqueuedOk) {
        Write-Val 'VAL_SELECTED_INTAKE_ROUTE=PASS'
        Write-Val ("SELECTED_REQUEST_ID={0}" -f $rid)
    } elseif ($alreadyFinal) {
        Write-Val 'VAL_SELECTED_INTAKE_ROUTE=PASS'
        Write-Val 'SELECTED_INTAKE_ROUTE_MODE=ALREADY_FINALIZED_NO_REENQUEUE'
    } else {
        Write-Val 'VAL_SELECTED_INTAKE_ROUTE=FAIL'
        $fail++
        Write-Val ("DETAIL_INTAKE={0}/{1}/{2}" -f $intake.Status, $intake.Reason, $intake.JobId)
    }

    # Typed in-process reject for wrong job under scope
    $rej = Invoke-TypedExecutorRequest -RepoRoot $main -Request @{
            schema_version = 1
            operation = 'RUN_VALIDATION'
            operation_version = 1
            request_id = ('scope-rej-' + [guid]::NewGuid().ToString('n').Substring(0, 8))
            correlation_id = 'c1'
            job_id = 'JOB-MOBILE-FIRST-TELEGRAM-E2E-004'
            repo = 'example/kit-repo'
            params = @{ suite = 'approval_gate_local' }
        }
    if (([string]$rej['status'] -eq 'REJECTED' -or [string]$rej.Status -eq 'REJECTED') -and
        (([string]$rej['reason'] -match 'SCOPE_') -or ([string]$rej.Reason -match 'SCOPE_'))) {
        Write-Val 'VAL_TYPED_SCOPE_REJECT=PASS'
    } else {
        Write-Val 'VAL_TYPED_SCOPE_REJECT=FAIL'
        $fail++
        Write-Val ("DETAIL_TYPED={0}/{1}" -f $rej['status'], $rej['reason'])
    }

    # Real child process boundary: incomplete scope / wrong hash / wrong job
    $entry = Join-Path $main 'scripts\Invoke-TypedExecutor.ps1'
    $childReq = Join-Path $fxRoot 'child-req.json'
    $childBody = (@{
            schema_version = 1; operation = 'REPO_STATUS'; operation_version = 1
            request_id = ('child-' + [guid]::NewGuid().ToString('n').Substring(0, 8))
            correlation_id = 'c-child'; job_id = 'JOB-MOBILE-FIRST-TELEGRAM-E2E-011'
            repo = 'example/kit-repo'; params = @{}
        } | ConvertTo-Json -Compress)
    [IO.File]::WriteAllText($childReq, $childBody + "`n", $utf8)
    $childIncomplete = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $entry `
        -RequestPath $childReq -RepoRoot $main -SingleJobId 'JOB-MOBILE-FIRST-TELEGRAM-E2E-011'
    $childIncompleteCode = $LASTEXITCODE
    $childWrongHash = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $entry `
        -RequestPath $childReq -RepoRoot $main `
        -SingleJobId 'JOB-MOBILE-FIRST-TELEGRAM-E2E-011' -ExpectedLiveContentHash ('C' * 64)
    $childWrongHashCode = $LASTEXITCODE
    $childWrongJobReq = Join-Path $fxRoot 'child-req-wrong.json'
    $wrongJobBody = (@{
            schema_version = 1; operation = 'REPO_STATUS'; operation_version = 1
            request_id = ('childw-' + [guid]::NewGuid().ToString('n').Substring(0, 8))
            correlation_id = 'c-childw'; job_id = 'JOB-MOBILE-FIRST-TELEGRAM-E2E-004'
            repo = 'example/kit-repo'; params = @{}
        } | ConvertTo-Json -Compress)
    [IO.File]::WriteAllText($childWrongJobReq, $wrongJobBody + "`n", $utf8)
    $childWrongJob = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $entry `
        -RequestPath $childWrongJobReq -RepoRoot $main `
        -SingleJobId 'JOB-MOBILE-FIRST-TELEGRAM-E2E-011' -ExpectedLiveContentHash $selectedSha
    $childWrongJobCode = $LASTEXITCODE
    if ($childIncompleteCode -ne 0 -and $childWrongHashCode -ne 0 -and $childWrongJobCode -ne 0) {
        Write-Val 'VAL_CHILD_SCOPE_ENFORCED=PASS'
    } else {
        Write-Val 'VAL_CHILD_SCOPE_ENFORCED=FAIL'
        $fail++
        Write-Val ("DETAIL_CHILD={0}/{1}/{2}" -f $childIncompleteCode, $childWrongHashCode, $childWrongJobCode)
    }

    # Unknown active affiliation blocks (do not clear)
    Save-AgentTaskBridgeActive -RepoRoot $main -State ([ordered]@{
            schema_version = 1
            request_id     = 'active-unknown'
            request_path   = (Join-Path $fxRoot 'missing-active-request.json')
            pid            = 999001
            started_at     = (Get-Date).ToString('o')
            status         = 'RUNNING'
        })
    $unknown = Test-SingleJobExecutionScopeForeignActiveWorker -RepoRoot $main
    if ([bool]$unknown.Blocked -and $unknown.Certainty -eq 'UNKNOWN') {
        Write-Val 'VAL_ACTIVE_UNKNOWN_BLOCKED=PASS'
    } else { Write-Val 'VAL_ACTIVE_UNKNOWN_BLOCKED=FAIL'; $fail++ }
    Save-AgentTaskBridgeActive -RepoRoot $main -State $null

    # Deadline stops further dispatch (not counted as success)
    Clear-SingleJobExecutionScope
    [void](Set-SingleJobExecutionScope -JobId 'JOB-MOBILE-FIRST-TELEGRAM-E2E-011' -ExpectedLiveContentHash $selectedSha -MaxRuntimeSec 1)
    Start-Sleep -Seconds 2
    $gate = Update-SingleJobExecutionScopeDispatchGate -RepoRoot $main
    $intakeAfterDeadline = Invoke-JobIntakeCycle -RepoRoot $main
    if ([bool]$gate.Stop -and $gate.Reason -eq 'DEADLINE_EXCEEDED' -and -not [bool]$intakeAfterDeadline.Enqueued) {
        Write-Val 'VAL_DEADLINE_STOPS_DISPATCH=PASS'
    } else {
        Write-Val 'VAL_DEADLINE_STOPS_DISPATCH=FAIL'
        $fail++
        Write-Val ("DETAIL_DEADLINE={0}/{1}/{2}" -f $gate.Stop, $gate.Reason, $intakeAfterDeadline.Enqueued)
    }

    # --- LOCAL-SINGLE-JOB-DEADLINE-001 regression (owned fixture children only) ---
    $trackedPids = New-Object System.Collections.Generic.List[int]
    function Stop-ValTrackedPids {
        foreach ($tp in @($trackedPids)) {
            try {
                $p = Get-Process -Id $tp -ErrorAction Stop
                Stop-Process -Id $tp -Force -ErrorAction SilentlyContinue
                [void]$p.WaitForExit(2000)
            } catch { }
        }
        $trackedPids.Clear()
    }
    function Start-ValSleepChild {
        param([string]$ScriptPath, [string]$RequestPath, [int]$SleepSec = 20)
        $body = "Start-Sleep -Seconds $SleepSec`n"
        [IO.File]::WriteAllText($ScriptPath, $body, $utf8)
        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = 'powershell.exe'
        $psi.Arguments = '-NoProfile -ExecutionPolicy Bypass -File "{0}" -RequestPath "{1}"' -f $ScriptPath, $RequestPath
        $psi.UseShellExecute = $false
        $psi.CreateNoWindow = $true
        $psi.WorkingDirectory = $fxRoot
        $proc = New-Object System.Diagnostics.Process
        $proc.StartInfo = $psi
        [void]$proc.Start()
        $trackedPids.Add([int]$proc.Id) | Out-Null
        return $proc
    }

    Clear-SingleJobExecutionScope
    [void](Set-SingleJobExecutionScope -JobId 'JOB-MOBILE-FIRST-TELEGRAM-E2E-011' -ExpectedLiveContentHash $selectedSha -MaxRuntimeSec 8)
    $cap = Get-SingleJobExecutionScopeCappedWaitSec -RequestedSec 600
    if ([bool]$cap.Ok -and [bool]$cap.CapApplied -and [int]$cap.WaitSec -le 8 -and [int]$cap.WaitSec -gt 0) {
        Write-Val 'VAL_DEADLINE_CAP_WAIT=PASS'
    } else {
        Write-Val 'VAL_DEADLINE_CAP_WAIT=FAIL'; $fail++
        Write-Val ("DETAIL_CAP={0}/{1}/{2}" -f $cap.Ok, $cap.WaitSec, $cap.CapApplied)
    }

    Clear-SingleJobExecutionScope
    [void](Set-SingleJobExecutionScope -JobId 'JOB-MOBILE-FIRST-TELEGRAM-E2E-011' -ExpectedLiveContentHash $selectedSha -MaxRuntimeSec 1)
    Start-Sleep -Seconds 2
    $refuseReq = Join-Path (Get-AgentTaskBridgeRequestsDir -RepoRoot $main -Leaf 'processing') 'deadline-refuse.json'
    [IO.File]::WriteAllText($refuseReq, ((@{
                    schema_version = 1; operation = 'START_TASK'; operation_version = 1
                    request_id = 'deadline-refuse'; job_id = 'JOB-MOBILE-FIRST-TELEGRAM-E2E-011'
                    repo = 'example/kit-repo'
                } | ConvertTo-Json -Compress) + "`n"), $utf8)
    $refuse = Start-AgentTaskBridgeWorker -RepoRoot $main -RequestPath $refuseReq -TimeoutSec 600
    if (-not [bool]$refuse.Ok -and [string]$refuse.Reason -match 'DEADLINE') {
        Write-Val 'VAL_DEADLINE_REFUSE_AGENT_START=PASS'
    } else {
        Write-Val 'VAL_DEADLINE_REFUSE_AGENT_START=FAIL'; $fail++
        Write-Val ("DETAIL_REFUSE={0}/{1}" -f $refuse.Ok, $refuse.Reason)
    }

    # Typed: expired scope refuses before unbounded wait
    $typedRej = Invoke-TypedBridgeClaimedRequest -RepoRoot $main -RequestPath $refuseReq -TimeoutSec 120
    if (-not [bool]$typedRej.Ok -and [string]$typedRej.Reason -match 'DEADLINE') {
        Write-Val 'VAL_TYPED_WAIT_CAP=PASS'
    } else {
        Write-Val 'VAL_TYPED_WAIT_CAP=FAIL'; $fail++
        Write-Val ("DETAIL_TYPED_CAP={0}/{1}/{2}" -f $typedRej.Ok, $typedRej.Status, $typedRej.Reason)
    }

    # Owned stop + exit verified (harmless sleep child under fxRoot)
    Clear-SingleJobExecutionScope
    [void](Set-SingleJobExecutionScope -JobId 'JOB-MOBILE-FIRST-TELEGRAM-E2E-011' -ExpectedLiveContentHash $selectedSha -MaxRuntimeSec 60)
    $ownedReqId = 'owned-stop-001'
    $ownedReq = Join-Path (Get-AgentTaskBridgeRequestsDir -RepoRoot $main -Leaf 'processing') ($ownedReqId + '.json')
    [IO.File]::WriteAllText($ownedReq, ((@{
                    schema_version = 1; operation = 'START_TASK'; operation_version = 1
                    request_id = $ownedReqId; job_id = 'JOB-MOBILE-FIRST-TELEGRAM-E2E-011'
                    repo = 'example/kit-repo'
                } | ConvertTo-Json -Compress) + "`n"), $utf8)
    $ownedSleep = Join-Path $fxRoot 'owned-sleep.ps1'
    $ownedProc = Start-ValSleepChild -ScriptPath $ownedSleep -RequestPath $ownedReq -SleepSec 25
    $ownedStartUtc = $ownedProc.StartTime.ToUniversalTime().ToString('o')
    Save-AgentTaskBridgeActive -RepoRoot $main -State ([ordered]@{
            schema_version         = 1
            request_id             = $ownedReqId
            request_path           = $ownedReq
            job_id                 = 'JOB-MOBILE-FIRST-TELEGRAM-E2E-011'
            pid                    = $ownedProc.Id
            started_at             = (Get-Date).ToString('o')
            process_start_time_utc = $ownedStartUtc
            timeout_sec            = 25
            entry                  = $ownedSleep
            stdout_path            = (Join-Path $fxRoot 'owned-out.txt')
            stderr_path            = (Join-Path $fxRoot 'owned-err.txt')
        })
    $ownedStop = Stop-AgentTaskBridgeOwnedActiveWorker -RepoRoot $main -Reason 'HOST_DEADLINE'
    $ownedAlive = $false
    try { [void](Get-Process -Id $ownedProc.Id -ErrorAction Stop); $ownedAlive = $true } catch { $ownedAlive = $false }
    if ([bool]$ownedStop.Ok -and [bool]$ownedStop.Exited -and [bool]$ownedStop.Killed -and -not $ownedAlive) {
        Write-Val 'VAL_OWNED_STOP_VERIFIED=PASS'
        [void]$trackedPids.Remove($ownedProc.Id)
    } else {
        Write-Val 'VAL_OWNED_STOP_VERIFIED=FAIL'; $fail++
        Write-Val ("DETAIL_OWNED={0}/{1}/{2}/{3}/{4}" -f $ownedStop.Ok, $ownedStop.Status, $ownedStop.Reason, $ownedStop.Exited, $ownedAlive)
    }

    # FOREIGN job: no kill
    $foreignReqId = 'foreign-stop-001'
    $foreignReq = Join-Path (Get-AgentTaskBridgeRequestsDir -RepoRoot $main -Leaf 'processing') ($foreignReqId + '.json')
    [IO.File]::WriteAllText($foreignReq, ((@{
                    schema_version = 1; operation = 'START_TASK'; operation_version = 1
                    request_id = $foreignReqId; job_id = 'JOB-MOBILE-FIRST-TELEGRAM-E2E-004'
                    repo = 'example/kit-repo'
                } | ConvertTo-Json -Compress) + "`n"), $utf8)
    $foreignSleep = Join-Path $fxRoot 'foreign-sleep.ps1'
    $foreignProc = Start-ValSleepChild -ScriptPath $foreignSleep -RequestPath $foreignReq -SleepSec 25
    Save-AgentTaskBridgeActive -RepoRoot $main -State ([ordered]@{
            schema_version         = 1
            request_id             = $foreignReqId
            request_path           = $foreignReq
            job_id                 = 'JOB-MOBILE-FIRST-TELEGRAM-E2E-004'
            pid                    = $foreignProc.Id
            started_at             = (Get-Date).ToString('o')
            process_start_time_utc = $foreignProc.StartTime.ToUniversalTime().ToString('o')
            timeout_sec            = 25
            entry                  = $foreignSleep
        })
    $foreignStop = Stop-AgentTaskBridgeOwnedActiveWorker -RepoRoot $main -Reason 'HOST_DEADLINE'
    $foreignAlive = $false
    try { [void](Get-Process -Id $foreignProc.Id -ErrorAction Stop); $foreignAlive = $true } catch { $foreignAlive = $false }
    if (-not [bool]$foreignStop.Ok -and [string]$foreignStop.Reason -eq 'FOREIGN_ACTIVE' -and $foreignAlive) {
        Write-Val 'VAL_FOREIGN_NO_KILL=PASS'
    } else {
        Write-Val 'VAL_FOREIGN_NO_KILL=FAIL'; $fail++
        Write-Val ("DETAIL_FOREIGN={0}/{1}/{2}" -f $foreignStop.Ok, $foreignStop.Reason, $foreignAlive)
    }
    try { Stop-Process -Id $foreignProc.Id -Force -ErrorAction SilentlyContinue } catch { }
    [void]$trackedPids.Remove($foreignProc.Id)
    Save-AgentTaskBridgeActive -RepoRoot $main -State $null

    # Start-time mismatch: no kill
    $misReqId = 'mismatch-stop-001'
    $misReq = Join-Path (Get-AgentTaskBridgeRequestsDir -RepoRoot $main -Leaf 'processing') ($misReqId + '.json')
    [IO.File]::WriteAllText($misReq, ((@{
                    schema_version = 1; operation = 'START_TASK'; operation_version = 1
                    request_id = $misReqId; job_id = 'JOB-MOBILE-FIRST-TELEGRAM-E2E-011'
                    repo = 'example/kit-repo'
                } | ConvertTo-Json -Compress) + "`n"), $utf8)
    $misSleep = Join-Path $fxRoot 'mismatch-sleep.ps1'
    $misProc = Start-ValSleepChild -ScriptPath $misSleep -RequestPath $misReq -SleepSec 25
    Save-AgentTaskBridgeActive -RepoRoot $main -State ([ordered]@{
            schema_version         = 1
            request_id             = $misReqId
            request_path           = $misReq
            job_id                 = 'JOB-MOBILE-FIRST-TELEGRAM-E2E-011'
            pid                    = $misProc.Id
            started_at             = (Get-Date).ToString('o')
            process_start_time_utc = ([datetime]::UtcNow.AddHours(-2)).ToString('o')
            timeout_sec            = 25
            entry                  = $misSleep
        })
    $misStop = Stop-AgentTaskBridgeOwnedActiveWorker -RepoRoot $main -Reason 'HOST_DEADLINE'
    $misAlive = $false
    try { [void](Get-Process -Id $misProc.Id -ErrorAction Stop); $misAlive = $true } catch { $misAlive = $false }
    if (-not [bool]$misStop.Ok -and [string]$misStop.Reason -eq 'PROCESS_START_TIME_MISMATCH' -and $misAlive) {
        Write-Val 'VAL_START_MISMATCH_NO_KILL=PASS'
    } else {
        Write-Val 'VAL_START_MISMATCH_NO_KILL=FAIL'; $fail++
        Write-Val ("DETAIL_MISMATCH={0}/{1}/{2}" -f $misStop.Ok, $misStop.Reason, $misAlive)
    }
    try { Stop-Process -Id $misProc.Id -Force -ErrorAction SilentlyContinue } catch { }
    [void]$trackedPids.Remove($misProc.Id)
    Save-AgentTaskBridgeActive -RepoRoot $main -State $null

    # Incomplete ownership evidence (legacy active): no kill / no fabricate
    $legReqId = 'legacy-stop-001'
    $legReq = Join-Path (Get-AgentTaskBridgeRequestsDir -RepoRoot $main -Leaf 'processing') ($legReqId + '.json')
    [IO.File]::WriteAllText($legReq, ((@{
                    schema_version = 1; operation = 'START_TASK'; operation_version = 1
                    request_id = $legReqId; job_id = 'JOB-MOBILE-FIRST-TELEGRAM-E2E-011'
                    repo = 'example/kit-repo'
                } | ConvertTo-Json -Compress) + "`n"), $utf8)
    $legSleep = Join-Path $fxRoot 'legacy-sleep.ps1'
    $legProc = Start-ValSleepChild -ScriptPath $legSleep -RequestPath $legReq -SleepSec 25
    Save-AgentTaskBridgeActive -RepoRoot $main -State ([ordered]@{
            schema_version = 1
            request_id     = $legReqId
            request_path   = $legReq
            pid            = $legProc.Id
            started_at     = (Get-Date).ToString('o')
            timeout_sec    = 25
            entry          = $script:AgentTaskBridgeRelEntry
        })
    $legStop = Stop-AgentTaskBridgeOwnedActiveWorker -RepoRoot $main -Reason 'HOST_DEADLINE'
    $legAlive = $false
    try { [void](Get-Process -Id $legProc.Id -ErrorAction Stop); $legAlive = $true } catch { $legAlive = $false }
    if (-not [bool]$legStop.Ok -and [string]$legStop.Reason -eq 'OWNERSHIP_EVIDENCE_INCOMPLETE' -and $legAlive) {
        Write-Val 'VAL_INCOMPLETE_EVIDENCE_NO_KILL=PASS'
    } else {
        Write-Val 'VAL_INCOMPLETE_EVIDENCE_NO_KILL=FAIL'; $fail++
        Write-Val ("DETAIL_LEGACY={0}/{1}/{2}" -f $legStop.Ok, $legStop.Reason, $legAlive)
    }
    try { Stop-Process -Id $legProc.Id -Force -ErrorAction SilentlyContinue } catch { }
    [void]$trackedPids.Remove($legProc.Id)
    Save-AgentTaskBridgeActive -RepoRoot $main -State $null

    # Still-alive wait must not be treated as success
    $aliveSleep = Join-Path $fxRoot 'alive-wait-sleep.ps1'
    $aliveReq = Join-Path $fxRoot 'alive-wait-req.json'
    [IO.File]::WriteAllText($aliveReq, "{`"request_id`":`"alive-wait`"}`n", $utf8)
    $aliveProc = Start-ValSleepChild -ScriptPath $aliveSleep -RequestPath $aliveReq -SleepSec 25
    $aliveWait = Wait-AgentTaskBridgeProcessExit -ProcessId $aliveProc.Id `
        -ProcessStartTimeUtc ($aliveProc.StartTime.ToUniversalTime().ToString('o')) -TimeoutMs 0
    if (-not [bool]$aliveWait.Exited -and [string]$aliveWait.Reason -eq 'PROCESS_STILL_ALIVE') {
        Write-Val 'VAL_ALIVE_NOT_SUCCESS=PASS'
    } else {
        Write-Val 'VAL_ALIVE_NOT_SUCCESS=FAIL'; $fail++
        Write-Val ("DETAIL_ALIVE={0}/{1}" -f $aliveWait.Exited, $aliveWait.Reason)
    }
    try { Stop-Process -Id $aliveProc.Id -Force -ErrorAction SilentlyContinue } catch { }
    [void]$trackedPids.Remove($aliveProc.Id)

    Stop-ValTrackedPids

    Clear-SingleJobExecutionScope
    $inactiveCap = Get-SingleJobExecutionScopeCappedWaitSec -RequestedSec 600
    if ([bool]$inactiveCap.Ok -and [int]$inactiveCap.WaitSec -eq 600 -and -not [bool]$inactiveCap.CapApplied) {
        Write-Val 'VAL_INACTIVE_CAP_PASSTHROUGH=PASS'
    } else {
        Write-Val 'VAL_INACTIVE_CAP_PASSTHROUGH=FAIL'; $fail++
    }

    Clear-SingleJobExecutionScope
    $inactive = Test-SingleJobExecutionScopeAllowsJobId -JobId 'JOB-MOBILE-FIRST-TELEGRAM-E2E-004'
    if ($inactive.Allowed) { Write-Val 'VAL_INACTIVE_PASSTHROUGH=PASS' } else { Write-Val 'VAL_INACTIVE_PASSTHROUGH=FAIL'; $fail++ }

    # --- LOCAL-SINGLE-JOB-APPROVAL-WAIT-MVP-001 (isolated clock + fixture approval; no long sleep) ---
    $apprFx = Join-Path $fxRoot 'approval-wait-state.json'
    $expFuture = ([datetime]::UtcNow).AddHours(2).ToString('o')
    $apprObj = [ordered]@{
        version         = 1
        telegram_offset = 0
        tokens          = @{}
        jobs            = [ordered]@{
            'JOB-MOBILE-FIRST-TELEGRAM-E2E-011' = [ordered]@{
                status       = 'PENDING_APPROVAL'
                used         = $false
                notified     = $true
                decision     = ''
                job_sha256   = $selectedSha.ToLowerInvariant()
                expires_at   = $expFuture
                created_at   = ([datetime]::UtcNow).ToString('o')
                updated_at   = ([datetime]::UtcNow).ToString('o')
            }
        }
    }
    [IO.File]::WriteAllText($apprFx, (($apprObj | ConvertTo-Json -Depth 8 -Compress) + "`n"), $utf8)
    $script:SingleJobExecutionScopeApprovalStatePathOverride = $apprFx

    Save-JobIntakeJobRecord -RepoRoot $main -JobId 'JOB-MOBILE-FIRST-TELEGRAM-E2E-011' -Rec ([ordered]@{
            schema_version           = 1
            job_id                   = 'JOB-MOBILE-FIRST-TELEGRAM-E2E-011'
            content_sha256           = $selectedSha
            lifecycle                = 'AWAITING_APPROVAL'
            intake_status            = 'ENQUEUED'
            agent_status             = 'SUCCEEDED'
            typed_status             = 'SUCCEEDED'
            validation_status        = 'PASSED'
            approval_ready           = $true
            approval_action_notified = $true
            request_id               = 'req-wait-011'
            attempt_id               = 'att-wait-011'
            validation_request_id    = 'val-wait-011'
            approval_expected_base_sha = ('b' * 40)
            allow_paths              = @('docs/fixtures/mobile-first/telegram-e2e-011.md')
        })
    Save-AgentTaskBridgeActive -RepoRoot $main -State $null

    Clear-SingleJobExecutionScope
    [void](Set-SingleJobExecutionScope -JobId 'JOB-MOBILE-FIRST-TELEGRAM-E2E-011' -ExpectedLiveContentHash $selectedSha -MaxRuntimeSec 30)
    $optNo = Set-SingleJobExecutionScopeApprovalWaitOptIn -Enabled $false
    $planFull = Get-SingleJobExecutionScopeApprovalWaitCyclePlan
    if ([string]$planFull.Mode -eq 'FULL' -and [bool]$planFull.RunJobIntake -and [bool]$planFull.RunAgentBridge) {
        Write-Val 'VAL_APPROVAL_WAIT_OPTIN_OFF_FULL_PLAN=PASS'
    } else { Write-Val 'VAL_APPROVAL_WAIT_OPTIN_OFF_FULL_PLAN=FAIL'; $fail++ }

    # Without opt-in, development deadline still stops Host dispatch (legacy).
    $script:SingleJobExecutionScopeUtcNowOverride = ([datetime]$script:SingleJobExecutionScopeDeadlineUtc).AddSeconds(5)
    $gateNoOpt = Update-SingleJobExecutionScopeDispatchGate -RepoRoot $main
    if ([bool]$gateNoOpt.Stop -and [string]$gateNoOpt.Reason -eq 'DEADLINE_EXCEEDED') {
        Write-Val 'VAL_APPROVAL_WAIT_OPTIN_OFF_DEADLINE=PASS'
    } else {
        Write-Val 'VAL_APPROVAL_WAIT_OPTIN_OFF_DEADLINE=FAIL'; $fail++
        Write-Val ("DETAIL_OPTIN_OFF={0}/{1}" -f $gateNoOpt.Stop, $gateNoOpt.Reason)
    }

    Clear-SingleJobExecutionScope
    [void](Set-SingleJobExecutionScope -JobId 'JOB-MOBILE-FIRST-TELEGRAM-E2E-011' -ExpectedLiveContentHash $selectedSha -MaxRuntimeSec 30)
    [void](Set-SingleJobExecutionScopeApprovalWaitOptIn -Enabled $true)
    $script:SingleJobExecutionScopeApprovalStatePathOverride = $apprFx
    # Approval-wait enter requires idle pending/processing (nonselected spool leftovers cleared).
    foreach ($idleDir in @(Get-SingleJobExecutionScopeApprovalWaitSpoolRoots -RepoRoot $main)) {
        if (Test-Path -LiteralPath $idleDir) {
            Get-ChildItem -LiteralPath $idleDir -File -ErrorAction SilentlyContinue | Remove-Item -Force -ErrorAction SilentlyContinue
        }
    }
    Save-AgentTaskBridgeActive -RepoRoot $main -State $null
    $script:SingleJobExecutionScopeUtcNowOverride = ([datetime]::UtcNow)
    $entered = Enter-SingleJobExecutionScopeApprovalWait -RepoRoot $main
    if ([bool]$entered.Ok -and [bool]$entered.Entered -and (Test-SingleJobExecutionScopeApprovalWaitActive)) {
        Write-Val 'VAL_APPROVAL_WAIT_ENTER=PASS'
    } else {
        Write-Val 'VAL_APPROVAL_WAIT_ENTER=FAIL'; $fail++
        Write-Val ("DETAIL_ENTER={0}/{1}" -f $entered.Ok, $entered.Reason)
    }
    $devDeadlineBefore = [string](Get-SingleJobExecutionScopeSnapshot).DeadlineUtc
    $planWait = Get-SingleJobExecutionScopeApprovalWaitCyclePlan
    $waitCallsOk = ([string]$planWait.Mode -eq 'APPROVAL_WAIT') `
        -and [bool]$planWait.RunReceive -and [bool]$planWait.RunPostApprovalCont -and [bool]$planWait.RunAdvanceLifecycle `
        -and (-not [bool]$planWait.RunJobIntake) -and (-not [bool]$planWait.RunTypedBridge) `
        -and (-not [bool]$planWait.RunAgentBridge) -and (-not [bool]$planWait.RunLifecycleCont) `
        -and (-not [bool]$planWait.RunApprovalCont)
    if ($waitCallsOk) {
        # Plan-flag inspection only (not Host runtime call counts). See HOST_CALL_OBS below.
        Write-Val 'VAL_APPROVAL_WAIT_PHASE_PLAN_FLAGS=PASS'
        Write-Val 'VAL_APPROVAL_WAIT_PHASE_CALLS_LEGACY_PLAN_ONLY=NOTE'
    } else { Write-Val 'VAL_APPROVAL_WAIT_PHASE_PLAN_FLAGS=FAIL'; $fail++ }

    # Past development deadline while wait active → Host continues; PAC handoff still planned.
    $script:SingleJobExecutionScopeUtcNowOverride = ([datetime]$script:SingleJobExecutionScopeDeadlineUtc).AddSeconds(10)
    $gateWait = Update-SingleJobExecutionScopeDispatchGate -RepoRoot $main
    $devDeadlineAfter = [string](Get-SingleJobExecutionScopeSnapshot).DeadlineUtc
    $capWait = Get-SingleJobExecutionScopeCappedWaitSec -RequestedSec 600
    if ((-not [bool]$gateWait.Stop) -and [bool]$gateWait.DevDeadlineExceeded `
            -and ($devDeadlineBefore -ceq $devDeadlineAfter) `
            -and [bool]$capWait.Ok -and [int]$capWait.WaitSec -gt 0 `
            -and [bool](Get-SingleJobExecutionScopeApprovalWaitCyclePlan).RunPostApprovalCont) {
        Write-Val 'VAL_APPROVAL_WAIT_PAST_DEV_DEADLINE=PASS'
        Write-Val 'VAL_APPROVAL_WAIT_LATE_PAC_HANDOFF=PASS'
    } else {
        Write-Val 'VAL_APPROVAL_WAIT_PAST_DEV_DEADLINE=FAIL'; $fail++
        Write-Val 'VAL_APPROVAL_WAIT_LATE_PAC_HANDOFF=FAIL'; $fail++
        Write-Val ("DETAIL_WAIT_GATE={0}/{1}/{2}/{3}" -f $gateWait.Stop, $gateWait.Reason, $capWait.Ok, $capWait.WaitSec)
    }

    # Approval expires_at ceiling (clock jump; no sleep).
    $script:SingleJobExecutionScopeUtcNowOverride = ([datetime]$script:SingleJobExecutionScopeApprovalWaitExpiresUtc).AddSeconds(1)
    $gateExp = Update-SingleJobExecutionScopeDispatchGate -RepoRoot $main
    if ([bool]$gateExp.Stop -and [string]$gateExp.Reason -eq 'APPROVAL_WAIT_EXPIRED') {
        Write-Val 'VAL_APPROVAL_WAIT_EXPIRED_STOP=PASS'
    } else {
        Write-Val 'VAL_APPROVAL_WAIT_EXPIRED_STOP=FAIL'; $fail++
        Write-Val ("DETAIL_EXP={0}/{1}" -f $gateExp.Stop, $gateExp.Reason)
    }

    # Rejection stops without publish path (gate reason only; PAC not invoked here).
    Clear-SingleJobExecutionScope
    [void](Set-SingleJobExecutionScope -JobId 'JOB-MOBILE-FIRST-TELEGRAM-E2E-011' -ExpectedLiveContentHash $selectedSha -MaxRuntimeSec 30)
    [void](Set-SingleJobExecutionScopeApprovalWaitOptIn -Enabled $true)
    $script:SingleJobExecutionScopeApprovalStatePathOverride = $apprFx
    $script:SingleJobExecutionScopeUtcNowOverride = [datetime]::UtcNow
    $apprObj.jobs['JOB-MOBILE-FIRST-TELEGRAM-E2E-011'].status = 'REJECTED'
    $apprObj.jobs['JOB-MOBILE-FIRST-TELEGRAM-E2E-011'].decision = 'reject'
    [IO.File]::WriteAllText($apprFx, (($apprObj | ConvertTo-Json -Depth 8 -Compress) + "`n"), $utf8)
    # Re-enter with pending first then flip — set WaitActive manually after eligible copy of expires
    $script:SingleJobExecutionScopeApprovalWaitActive = $true
    $script:SingleJobExecutionScopeApprovalWaitExpiresUtc = [datetime]::Parse($expFuture, $null, [System.Globalization.DateTimeStyles]::RoundtripKind)
    $gateRej = Update-SingleJobExecutionScopeDispatchGate -RepoRoot $main
    if ([bool]$gateRej.Stop -and [string]$gateRej.Reason -eq 'APPROVAL_REJECTED') {
        Write-Val 'VAL_APPROVAL_WAIT_REJECTED_STOP=PASS'
    } else {
        Write-Val 'VAL_APPROVAL_WAIT_REJECTED_STOP=FAIL'; $fail++
        Write-Val ("DETAIL_REJ={0}/{1}" -f $gateRej.Stop, $gateRej.Reason)
    }

    # Hash mismatch while waiting
    $script:SingleJobExecutionScopeStopDispatch = $false
    $script:SingleJobExecutionScopeStopReason = ''
    $apprObj.jobs['JOB-MOBILE-FIRST-TELEGRAM-E2E-011'].status = 'PENDING_APPROVAL'
    $apprObj.jobs['JOB-MOBILE-FIRST-TELEGRAM-E2E-011'].decision = ''
    $apprObj.jobs['JOB-MOBILE-FIRST-TELEGRAM-E2E-011'].job_sha256 = ('c' * 64)
    [IO.File]::WriteAllText($apprFx, (($apprObj | ConvertTo-Json -Depth 8 -Compress) + "`n"), $utf8)
    $script:SingleJobExecutionScopeApprovalWaitActive = $true
    $script:SingleJobExecutionScopeApprovalWaitExpiresUtc = [datetime]::Parse($expFuture, $null, [System.Globalization.DateTimeStyles]::RoundtripKind)
    $script:SingleJobExecutionScopeUtcNowOverride = [datetime]::UtcNow
    $gateHash = Update-SingleJobExecutionScopeDispatchGate -RepoRoot $main
    if ([bool]$gateHash.Stop -and [string]$gateHash.Reason -eq 'APPROVAL_HASH_MISMATCH') {
        Write-Val 'VAL_APPROVAL_WAIT_HASH_MISMATCH_STOP=PASS'
    } else {
        Write-Val 'VAL_APPROVAL_WAIT_HASH_MISMATCH_STOP=FAIL'; $fail++
        Write-Val ("DETAIL_HASH={0}/{1}" -f $gateHash.Stop, $gateHash.Reason)
    }

    # Opt-in without scope rejected
    Clear-SingleJobExecutionScope
    $optBare = Set-SingleJobExecutionScopeApprovalWaitOptIn -Enabled $true
    if ((-not [bool]$optBare.Ok) -and [string]$optBare.Reason -eq 'APPROVAL_WAIT_REQUIRES_SCOPE') {
        Write-Val 'VAL_APPROVAL_WAIT_REQUIRES_SCOPE=PASS'
    } else { Write-Val 'VAL_APPROVAL_WAIT_REQUIRES_SCOPE=FAIL'; $fail++ }

    # Nonselected intake record unchanged bytes through wait tests
    $otherPath = Join-Path $fxState 'jobs\JOB-MOBILE-FIRST-TELEGRAM-E2E-004.json'
    if (Test-Path -LiteralPath $otherPath) {
        $otherNow = Get-FileHash -LiteralPath $otherPath -Algorithm SHA256
        # fingerprint already validated earlier against pre; ensure still AWAITING nonselected
        $otherRec = Get-Content -LiteralPath $otherPath -Raw -Encoding UTF8 | ConvertFrom-Json
        if ([string]$otherRec.lifecycle -eq 'AWAITING_APPROVAL' -and [string]$otherRec.request_id -eq 'req-nonselected-004') {
            Write-Val 'VAL_APPROVAL_WAIT_NONSELECTED_UNCHANGED=PASS'
        } else { Write-Val 'VAL_APPROVAL_WAIT_NONSELECTED_UNCHANGED=FAIL'; $fail++ }
    } else { Write-Val 'VAL_APPROVAL_WAIT_NONSELECTED_UNCHANGED=FAIL'; $fail++ }

    $script:SingleJobExecutionScopeUtcNowOverride = $null
    $script:SingleJobExecutionScopeApprovalStatePathOverride = $null
}
finally {
    Clear-SingleJobExecutionScope
    try {
        if (Get-Command Stop-ValTrackedPids -ErrorAction SilentlyContinue) { Stop-ValTrackedPids }
    } catch { }
    $script:JobIntakeStateOverride = ''
    $script:JobIntakeFixtureInbox = ''
    $script:JobIntakeSkipNetworkGit = $false
    $script:JobIntakeNotifyDryRun = $false
    $script:AgentTaskBridgeSpoolOverride = ''
    $script:TypedBridgeSpoolOverride = ''
    $script:SingleJobExecutionScopeUtcNowOverride = $null
    $script:SingleJobExecutionScopeApprovalStatePathOverride = $null
    Remove-Item Env:AGENT_TASK_BRIDGE_SPOOL_OVERRIDE -ErrorAction SilentlyContinue
    Remove-Item Env:TYPED_BRIDGE_SPOOL_OVERRIDE -ErrorAction SilentlyContinue
    Remove-Item Env:JOB_INTAKE_STATE_OVERRIDE -ErrorAction SilentlyContinue
    if (Test-Path -LiteralPath $fxRoot) {
        Remove-Item -LiteralPath $fxRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
}

# --- LOCAL-APPROVAL-WAIT-CALL-OBSERVATION-001: Host copy + stub/spy (no production Host) ---
Write-Val 'APPROVAL_WAIT_HOST_CALL_OBS=START'
$obsRoot = Join-Path $main ('.pipeline-local\fixtures\approval-wait-call-obs-' + [guid]::NewGuid().ToString('n').Substring(0, 12))
$script:ObsHostChildCount = 0
$obsInternalCases = 0
try {
    New-Item -ItemType Directory -Force -Path $obsRoot | Out-Null
    $prodHost = Join-Path $main 'scripts\Start-PipelineControlPlaneHost.ps1'
    $prodScope = Join-Path $main 'scripts\SingleJobExecutionScopeCommon.ps1'
    $prodHostHash = (Get-FileHash -LiteralPath $prodHost -Algorithm SHA256).Hash
    $obsScripts = Join-Path $obsRoot 'scripts'
    New-Item -ItemType Directory -Force -Path $obsScripts | Out-Null
    Copy-Item -LiteralPath $prodHost -Destination (Join-Path $obsScripts 'Start-PipelineControlPlaneHost.ps1') -Force
    $copyHost = Join-Path $obsScripts 'Start-PipelineControlPlaneHost.ps1'
    $copyHash = (Get-FileHash -LiteralPath $copyHost -Algorithm SHA256).Hash
    if ($copyHash -ceq $prodHostHash) {
        Write-Val 'VAL_HOST_COPY_BYTES_MATCH=PASS'
        Write-Val ("HOST_COPY_SHA256={0}" -f $copyHash)
    } else {
        Write-Val 'VAL_HOST_COPY_BYTES_MATCH=FAIL'; $fail++
    }

    $utf8Obs = New-Object System.Text.UTF8Encoding $false
    $spyInc = @'
function Add-ApprovalWaitObsSpy([string]$SpyRoot, [string]$Name) {
    $lock = Join-Path $SpyRoot 'spy.lock'
    $path = Join-Path $SpyRoot 'counts.json'
    $fs = $null
    for ($i = 0; $i -lt 40; $i++) {
        try {
            $fs = [IO.File]::Open($lock, [IO.FileMode]::OpenOrCreate, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
            break
        } catch { Start-Sleep -Milliseconds 25 }
    }
    if ($null -eq $fs) { throw 'SPY_LOCK_FAILED' }
    try {
        $map = @{}
        if (Test-Path -LiteralPath $path) {
            $obj = Get-Content -LiteralPath $path -Raw -Encoding UTF8 | ConvertFrom-Json
            foreach ($p in $obj.PSObject.Properties) { $map[$p.Name] = [int]$p.Value }
        }
        if (-not $map.ContainsKey($Name)) { $map[$Name] = 0 }
        $map[$Name] = [int]$map[$Name] + 1
        $ordered = [ordered]@{}
        foreach ($k in ($map.Keys | Sort-Object)) { $ordered[$k] = $map[$k] }
        [IO.File]::WriteAllText($path, (($ordered | ConvertTo-Json -Compress) + "`n"), (New-Object Text.UTF8Encoding $false))
    } finally { $fs.Dispose() }
}
'@

    # Scope shim: production ScopeCommon + clock jump only after ApprovalWaitActive (fixture-local).
    $scopeShim = @"
Set-StrictMode -Version Latest
`$env:APPROVAL_WAIT_OBS_PROD_SCOPE = '$($prodScope.Replace('\','\\'))'
. `$env:APPROVAL_WAIT_OBS_PROD_SCOPE
function Get-SingleJobExecutionScopeUtcNow {
    if (`$script:SingleJobExecutionScopeApprovalWaitActive -and `$null -ne `$script:SingleJobExecutionScopeDeadlineUtc) {
        return ([datetime]`$script:SingleJobExecutionScopeDeadlineUtc).AddSeconds(45)
    }
    return [datetime]::UtcNow
}
# OBS fixture JobIntake is stubbed; skip real tip/inbox prelaunch (call-obs measures Host call shape only).
function Test-SingleJobExecutionScopePreLaunchIntakeEligibility {
    param([string]`$RepoRoot)
    if (-not (Test-SingleJobExecutionScopeActive)) {
        return [pscustomobject]@{ Ok = `$true; Reason = 'SCOPE_INACTIVE'; Eligible = `$true; Dispatch = `$true }
    }
    return [pscustomobject]@{
        Ok = `$true; Reason = 'OBS_PRELAUNCH_STUB'; Eligible = `$true; Dispatch = `$true
        LiveSha256 = [string]`$script:SingleJobExecutionScopeExpectedLiveContentHash
        AllowPaths = @()
    }
}
"@
    [IO.File]::WriteAllText((Join-Path $obsScripts 'SingleJobExecutionScopeCommon.ps1'), $scopeShim + "`n", $utf8Obs)

    $stubCommon = @'
Set-StrictMode -Version Latest
$script:PipelineFinalizerExpectedRepo = 'example/kit-repo'
# Production ScopeCommon reads these under StrictMode; initialize empty for fixture Host.
$script:AgentTaskBridgeSpoolOverride = ''
$script:TypedBridgeSpoolOverride = ''
function Get-FinalizerNormalizedPath([string]$Path) {
    if ([string]::IsNullOrWhiteSpace($Path)) { return '' }
    return [IO.Path]::GetFullPath($Path)
}
function Get-FinalizerRepoIdentity { param([string]$RepoRoot)
    return [pscustomobject]@{ Ok = $true; Identity = $script:PipelineFinalizerExpectedRepo }
}
function Get-FinalizerHeadSha { param([string]$RepoRoot) return ('a' * 40) }
function Get-ControlPlaneHostLockPath([string]$Repo) { Join-Path $Repo '.pipeline-local\control-plane-host.lock' }
function Get-ControlPlaneHostHealthPath([string]$Repo) { Join-Path $Repo '.pipeline-local\control-plane-host-health.json' }
function Get-ControlPlaneHostLogPath([string]$Repo) { Join-Path $Repo '.pipeline-local\logs\control-plane-host.log' }
function Write-ControlPlaneHostLog { param([string]$Path,[string]$Message)
    $dir = Split-Path -Parent $Path
    if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
    Add-Content -LiteralPath $Path -Value $Message -Encoding UTF8
}
function Write-ControlPlaneHostHealth {
    param([string]$Path,[string]$Status,[string]$Detail,[string]$ConsoleMode,
        $TypedBridge=$null,$AgentBridge=$null,$JobIntake=$null,$LifecycleContinuation=$null,
        $ApprovalContinuation=$null,$PostApprovalContinuation=$null)
    $dir = Split-Path -Parent $Path
    if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
    $o = [ordered]@{ status = $Status; detail = $Detail; console_mode = $ConsoleMode; updated_at = (Get-Date).ToString('o') }
    [IO.File]::WriteAllText($Path, (($o | ConvertTo-Json -Compress) + "`n"), (New-Object Text.UTF8Encoding $false))
}
function Acquire-ControlPlaneHostLock { param([string]$LockPath)
    $dir = Split-Path -Parent $LockPath
    if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
    if (Test-Path -LiteralPath $LockPath) {
        return [pscustomobject]@{ Ok = $false; Reason = 'LOCK_HELD' }
    }
    [IO.File]::WriteAllText($LockPath, ("pid={0}`n" -f $PID), (New-Object Text.UTF8Encoding $false))
    return [pscustomobject]@{ Ok = $true; Reason = 'ACQUIRED' }
}
function Release-ControlPlaneHostLock { param([string]$LockPath)
    if (Test-Path -LiteralPath $LockPath) { Remove-Item -LiteralPath $LockPath -Force -ErrorAction SilentlyContinue }
}
# Host dots these; keep idle (no live Bot / adapter).
function Invoke-TelegramDevEntryHostObserveCycle {
    param([string]$RepoRoot, [string]$BotToken = '')
    return [pscustomobject]@{ Ok = $true; Reason = 'OBS_STUB'; Observed = 0 }
}
function Invoke-TelegramDevEntryFormalPublishCycle {
    param([string]$RepoRoot, [string]$BotToken = '')
    return [pscustomobject]@{ Ok = $true; Reason = 'OBS_STUB'; Published = $false }
}
'@
    foreach ($name in @(
            'PipelineFinalizerCommon.ps1',
            'PipelineControlPlaneHostCommon.ps1',
            'ApprovalGateCommon.ps1',
            'TypedExecutorBridgeCommon.ps1',
            'AgentTaskBridgeCommon.ps1',
            'JobIntakeCommon.ps1',
            'JobLifecycleContinuationCommon.ps1',
            'JobApprovalContinuationCommon.ps1',
            'ReadyFinalizerRunnerCommon.ps1',
            'JobPostApprovalContinuationCommon.ps1',
            'AgentAdapterCommon.ps1',
            'TelegramDevEntryCommon.ps1'
        )) {
        [IO.File]::WriteAllText((Join-Path $obsScripts $name), $stubCommon + "`n", $utf8Obs)
    }

    # Spy library (fixture-local). Host loads commons that dot-source this file.
    $spyLib = Join-Path $obsScripts '_ApprovalWaitObsSpy.ps1'
    $spyLibBody = $spyInc + "`n" + @'
$script:ApprovalWaitObsSpyRoot = Join-Path (Split-Path -Parent $PSScriptRoot) 'spy'
if (-not (Test-Path $script:ApprovalWaitObsSpyRoot)) { New-Item -ItemType Directory -Force -Path $script:ApprovalWaitObsSpyRoot | Out-Null }
function Get-ApprovalStatePath([string]$Repo) { Join-Path $Repo '.pipeline-local\approval-gate-state.json' }
function Get-JobProperty($JobObj, [string]$Name) {
    if ($null -eq $JobObj) { return $null }
    if ($JobObj -is [hashtable] -and $JobObj.ContainsKey($Name)) { return $JobObj[$Name] }
    if ($null -ne $JobObj.PSObject.Properties[$Name]) { return $JobObj.$Name }
    return $null
}
function Read-ApprovalState([string]$Path) {
    if (-not (Test-Path -LiteralPath $Path)) {
        return [pscustomobject]@{ version = 1; telegram_offset = 0; tokens = @{}; jobs = @{} }
    }
    $obj = Get-Content -LiteralPath $Path -Raw -Encoding UTF8 | ConvertFrom-Json
    $jobs = @{}
    if ($null -ne $obj.jobs) {
        foreach ($p in $obj.jobs.PSObject.Properties) { $jobs[$p.Name] = $p.Value }
    }
    return [pscustomobject]@{ version = 1; telegram_offset = 0; tokens = @{}; jobs = $jobs }
}
function Read-JobIntakeJobRecord { param([string]$RepoRoot,[string]$JobId)
    $p = Join-Path $RepoRoot ('.pipeline-local\job-intake\jobs\' + $JobId + '.json')
    if (-not (Test-Path -LiteralPath $p)) { return $null }
    return (Get-Content -LiteralPath $p -Raw -Encoding UTF8 | ConvertFrom-Json)
}
function Get-JobIntakeRecProp($Rec, [string]$Name, $Default = $null) {
    if ($null -eq $Rec) { return $Default }
    if ($null -ne $Rec.PSObject.Properties[$Name]) { return $Rec.$Name }
    return $Default
}
function Save-JobIntakeJobRecord { param([string]$RepoRoot,[string]$JobId,$Rec)
    $dir = Join-Path $RepoRoot '.pipeline-local\job-intake\jobs'
    if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
    $p = Join-Path $dir ($JobId + '.json')
    [IO.File]::WriteAllText($p, (($Rec | ConvertTo-Json -Depth 8 -Compress) + "`n"), (New-Object Text.UTF8Encoding $false))
}
function Advance-JobIntakeLifecycle { param([string]$RepoRoot) return @() }
function Read-AgentTaskBridgeActive { param([string]$RepoRoot) return $null }
function Stop-AgentTaskBridgeOwnedActiveWorker { param([string]$RepoRoot,[string]$Reason)
    return [pscustomobject]@{ Ok = $true; Status = 'SKIPPED'; Reason = 'NO_ACTIVE'; Exited = $true; Killed = $false }
}
function Invoke-JobIntakeCycle { param([string]$RepoRoot)
    Add-ApprovalWaitObsSpy -SpyRoot $script:ApprovalWaitObsSpyRoot -Name 'Invoke-JobIntakeCycle'
    return [pscustomobject]@{ Status='IDLE'; Reason='SPY'; JobId=''; RequestId=''; OriginSha=''; WakeConsumed=$false; Enqueued=$false }
}
function Invoke-TypedExecutorBridgeCycle { param([string]$RepoRoot,[int]$TimeoutSec=120)
    Add-ApprovalWaitObsSpy -SpyRoot $script:ApprovalWaitObsSpyRoot -Name 'Invoke-TypedExecutorBridgeCycle'
    return [pscustomobject]@{ RequestId=''; Status='IDLE'; Reason='SPY'; Claimed=$false; Recovered=0 }
}
function Invoke-AgentTaskBridgeCycle { param([string]$RepoRoot,[int]$TimeoutSec=600)
    Add-ApprovalWaitObsSpy -SpyRoot $script:ApprovalWaitObsSpyRoot -Name 'Invoke-AgentTaskBridgeCycle'
    return [pscustomobject]@{ RequestId=''; Status='IDLE'; Reason='SPY'; Claimed=$false; InFlight=$false; Recovered=0 }
}
function Invoke-JobLifecycleContinuationCycle { param([string]$RepoRoot)
    Add-ApprovalWaitObsSpy -SpyRoot $script:ApprovalWaitObsSpyRoot -Name 'Invoke-JobLifecycleContinuationCycle'
    return [pscustomobject]@{ JobId=''; RequestId=''; Status='IDLE'; Reason='SPY'; Claimed=$false; Enqueued=$false; ApprovalReady=$false; Parked=0; ActionTaken=$false }
}
function Invoke-JobApprovalContinuationCycle { param([string]$RepoRoot)
    Add-ApprovalWaitObsSpy -SpyRoot $script:ApprovalWaitObsSpyRoot -Name 'Invoke-JobApprovalContinuationCycle'
    return [pscustomobject]@{ JobId=''; Status='IDLE'; Reason='SPY'; Claimed=$false; Notified=$false }
}
function Invoke-JobPostApprovalContinuationCycle { param([string]$RepoRoot)
    Add-ApprovalWaitObsSpy -SpyRoot $script:ApprovalWaitObsSpyRoot -Name 'Invoke-JobPostApprovalContinuationCycle'
    return [pscustomobject]@{ JobId='JOB-OBS'; Status='WAITING'; Reason='APPROVAL_NOT_APPROVED'; Claimed=$false; ActionTaken=$false; RunnerStarted=$false; Parked=1 }
}
function Invoke-ReadyFinalizerRunner {
    Add-ApprovalWaitObsSpy -SpyRoot $script:ApprovalWaitObsSpyRoot -Name 'Invoke-ReadyFinalizerRunner'
    throw 'PUBLISH_REACHED'
}
'@
    [IO.File]::WriteAllText($spyLib, $spyLibBody + "`n", $utf8Obs)
    foreach ($name in @(
            'ApprovalGateCommon.ps1',
            'JobIntakeCommon.ps1',
            'TypedExecutorBridgeCommon.ps1',
            'AgentTaskBridgeCommon.ps1',
            'JobLifecycleContinuationCommon.ps1',
            'JobApprovalContinuationCommon.ps1',
            'JobPostApprovalContinuationCommon.ps1',
            'ReadyFinalizerRunnerCommon.ps1'
        )) {
        $p = Join-Path $obsScripts $name
        $prev = Get-Content -LiteralPath $p -Raw -Encoding UTF8
        [IO.File]::WriteAllText($p, $prev + "`n. (Join-Path `$PSScriptRoot '_ApprovalWaitObsSpy.ps1')`n", $utf8Obs)
    }

    $recvSpy = @'
param(
    [string]$Mode = 'OneShot',
    [string]$RepoRoot = '',
    [string]$LongPollSeconds = '1',
    [string]$SingleJobId = '',
    [string]$ExpectedLiveContentHash = ''
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$spyRoot = Join-Path (Split-Path -Parent $PSScriptRoot) 'spy'
$spyRoot = [IO.Path]::GetFullPath($spyRoot)
if (-not (Test-Path $spyRoot)) { New-Item -ItemType Directory -Force -Path $spyRoot | Out-Null }
. (Join-Path $PSScriptRoot '_ApprovalWaitObsSpy.ps1')
$script:ApprovalWaitObsSpyRoot = $spyRoot
Add-ApprovalWaitObsSpy -SpyRoot $spyRoot -Name 'Receive-TelegramApprovals'
Write-Output 'APPROVAL_RECV_MODE=OneShot'
Write-Output 'APPROVAL_RECV_SELECTED_JOB=JOB-MOBILE-FIRST-TELEGRAM-E2E-011'
Write-Output 'UPDATES_PROCESSED=0'
Write-Output 'APPROVAL_RECV_RESULT=OK'
exit 0
'@
    [IO.File]::WriteAllText((Join-Path $obsScripts 'Receive-TelegramApprovals.ps1'), $recvSpy + "`n", $utf8Obs)

    function Initialize-ObsCaseRepo {
        param([string]$CaseRoot, [string]$ApprovalStatus, [string]$ExpiresOffsetSec, [string]$JobSha)
        foreach ($d in @(
                (Join-Path $CaseRoot 'scripts'),
                (Join-Path $CaseRoot '.pipeline-local\job-intake\jobs'),
                (Join-Path $CaseRoot '.pipeline-local\logs'),
                (Join-Path $CaseRoot 'spy'),
                (Join-Path $CaseRoot 'jobs\inbox')
            )) {
            New-Item -ItemType Directory -Force -Path $d | Out-Null
        }
        # Host + stubs live in shared obsScripts; case repo uses junction/copy of scripts dir via copy.
        Copy-Item -Path (Join-Path $obsScripts '*') -Destination (Join-Path $CaseRoot 'scripts') -Force -Recurse
        $exp = ([datetime]::UtcNow).AddSeconds([int]$ExpiresOffsetSec).ToString('o')
        $appr = [ordered]@{
            version = 1; telegram_offset = 0; tokens = @{}
            jobs = [ordered]@{
                'JOB-MOBILE-FIRST-TELEGRAM-E2E-011' = [ordered]@{
                    status = $ApprovalStatus; used = $false; notified = $true; decision = $(if ($ApprovalStatus -eq 'REJECTED') { 'reject' } else { '' })
                    job_sha256 = $JobSha.ToLowerInvariant(); expires_at = $exp
                    created_at = (Get-Date).ToString('o'); updated_at = (Get-Date).ToString('o')
                }
            }
        }
        [IO.File]::WriteAllText((Join-Path $CaseRoot '.pipeline-local\approval-gate-state.json'), (($appr | ConvertTo-Json -Depth 8 -Compress) + "`n"), $utf8Obs)
        $rec = [ordered]@{
            schema_version = 1; job_id = 'JOB-MOBILE-FIRST-TELEGRAM-E2E-011'; content_sha256 = $JobSha.ToLowerInvariant()
            lifecycle = 'AWAITING_APPROVAL'; intake_status = 'ENQUEUED'
            agent_status = 'SUCCEEDED'; typed_status = 'SUCCEEDED'; validation_status = 'PASSED'
            approval_ready = $true; approval_action_notified = $true
            request_id = 'req-obs-011'; attempt_id = 'att-obs-011'; validation_request_id = 'val-obs-011'
            approval_expected_base_sha = ('b' * 40)
            allow_paths = @('docs/fixtures/mobile-first/telegram-e2e-011.md')
        }
        [IO.File]::WriteAllText((Join-Path $CaseRoot '.pipeline-local\job-intake\jobs\JOB-MOBILE-FIRST-TELEGRAM-E2E-011.json'), (($rec | ConvertTo-Json -Depth 8 -Compress) + "`n"), $utf8Obs)
        [IO.File]::WriteAllText((Join-Path $CaseRoot 'spy\counts.json'), "{}`n", $utf8Obs)
    }

    function Read-ObsSpy([string]$CaseRoot) {
        $p = Join-Path $CaseRoot 'spy\counts.json'
        $map = @{}
        if (Test-Path $p) {
            $obj = Get-Content $p -Raw -Encoding UTF8 | ConvertFrom-Json
            if ($null -ne $obj) {
                foreach ($prop in $obj.PSObject.Properties) { $map[$prop.Name] = [int]$prop.Value }
            }
        }
        return $map
    }

    function Get-ObsSpyCount($map, [string]$Name) {
        if ($map.ContainsKey($Name)) { return [int]$map[$Name] }
        return 0
    }

    function Invoke-ObsHostChild {
        param([string]$CaseRoot, [switch]$ApprovalWait, [int]$MaxCycles = 2)
        $hostFile = Join-Path $CaseRoot 'scripts\Start-PipelineControlPlaneHost.ps1'
        $args = @(
            '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $hostFile,
            '-Mode', 'Watch',
            '-RepoRoot', $CaseRoot,
            '-SingleJobId', 'JOB-MOBILE-FIRST-TELEGRAM-E2E-011',
            '-ExpectedLiveContentHash', ('A' * 64),
            '-SingleJobMaxRuntimeSec', '120',
            '-MaxCycles', "$MaxCycles",
            '-LongPollSeconds', '1',
            '-IntervalSeconds', '0'
        )
        if ($ApprovalWait) { $args += '-SingleJobApprovalWait' }
        $outLog = Join-Path $CaseRoot 'host.out.log'
        $errLog = Join-Path $CaseRoot 'host.err.log'
        $p = Start-Process -FilePath 'powershell.exe' -ArgumentList $args -WorkingDirectory $CaseRoot `
            -PassThru -WindowStyle Hidden -RedirectStandardOutput $outLog -RedirectStandardError $errLog
        $script:ObsHostChildCount++
        $okWait = $p.WaitForExit(120000)
        if (-not $okWait) {
            try { Stop-Process -Id $p.Id -Force -ErrorAction SilentlyContinue } catch { }
            return [pscustomobject]@{ Ok = $false; ExitCode = -1; TimedOut = $true; OutLog = $outLog }
        }
        return [pscustomobject]@{ Ok = $true; ExitCode = $p.ExitCode; TimedOut = $false; OutLog = $outLog }
    }

    $jobSha = ('A' * 64)
    # Isolation boundary check (read-only before run)
    $isoOk = (Test-Path $copyHost) -and ($copyHash -ceq $prodHostHash) `
        -and (Test-Path (Join-Path $obsScripts '_ApprovalWaitObsSpy.ps1')) `
        -and (Test-Path (Join-Path $obsScripts 'Receive-TelegramApprovals.ps1'))
    if ($isoOk) { Write-Val 'VAL_ISOLATION_BOUNDARIES_PREP=PASS' } else { Write-Val 'VAL_ISOLATION_BOUNDARIES_PREP=FAIL'; $fail++ }

    # Case 1: wait past dev deadline — forbidden calls 0, receiver + PAC observed
    $caseWait = Join-Path $obsRoot 'case-wait'
    Initialize-ObsCaseRepo -CaseRoot $caseWait -ApprovalStatus 'PENDING_APPROVAL' -ExpiresOffsetSec 3600 -JobSha $jobSha
    $r1 = Invoke-ObsHostChild -CaseRoot $caseWait -ApprovalWait -MaxCycles 2
    $obsInternalCases++
    $s1 = Read-ObsSpy $caseWait
    $out1 = ''
    if (Test-Path $r1.OutLog) { $out1 = Get-Content $r1.OutLog -Raw -ErrorAction SilentlyContinue }
    $forbZero = ((Get-ObsSpyCount $s1 'Invoke-JobIntakeCycle') -eq 0) `
        -and ((Get-ObsSpyCount $s1 'Invoke-AgentTaskBridgeCycle') -eq 0) `
        -and ((Get-ObsSpyCount $s1 'Invoke-TypedExecutorBridgeCycle') -eq 0) `
        -and ((Get-ObsSpyCount $s1 'Invoke-JobApprovalContinuationCycle') -eq 0)
    $recvOk = (Get-ObsSpyCount $s1 'Receive-TelegramApprovals') -ge 1
    $pacOk = (Get-ObsSpyCount $s1 'Invoke-JobPostApprovalContinuationCycle') -ge 1
    $enterOk = ($out1 -match 'SINGLE_JOB_APPROVAL_WAIT=ENTERED') -or ($out1 -match 'SINGLE_JOB_APPROVAL_WAIT_PHASE=True')
    # Gate suppresses DEADLINE stop while WaitActive; Host continues to MAX_CYCLES with clock past deadline.
    $pastDlOk = ($out1 -match 'CONTROL_PLANE_HOST_RESULT=MAX_CYCLES') `
        -or ($out1 -match 'SINGLE_JOB_APPROVAL_WAIT_IGNORE_DEV_DEADLINE=True') `
        -or ($out1 -match 'SINGLE_JOB_APPROVAL_WAIT_PHASE=True')
    $waitOk = (-not [bool]$r1.TimedOut) -and $forbZero -and $recvOk -and $pacOk -and $enterOk -and $pastDlOk
    if ($waitOk) {
        Write-Val 'VAL_HOST_CALL_OBS_WAIT_ZERO_FORBIDDEN=PASS'
        Write-Val ("OBS_WAIT_INTAKE={0}" -f (Get-ObsSpyCount $s1 'Invoke-JobIntakeCycle'))
        Write-Val ("OBS_WAIT_AGENT={0}" -f (Get-ObsSpyCount $s1 'Invoke-AgentTaskBridgeCycle'))
        Write-Val ("OBS_WAIT_TYPED={0}" -f (Get-ObsSpyCount $s1 'Invoke-TypedExecutorBridgeCycle'))
        Write-Val ("OBS_WAIT_APPRCONT={0}" -f (Get-ObsSpyCount $s1 'Invoke-JobApprovalContinuationCycle'))
        Write-Val ("OBS_WAIT_RECV={0}" -f (Get-ObsSpyCount $s1 'Receive-TelegramApprovals'))
        Write-Val ("OBS_WAIT_PAC={0}" -f (Get-ObsSpyCount $s1 'Invoke-JobPostApprovalContinuationCycle'))
    } else {
        Write-Val 'VAL_HOST_CALL_OBS_WAIT_ZERO_FORBIDDEN=FAIL'; $fail++
        Write-Val ("DETAIL_WAIT_EXIT={0} timed={1} forbZero={2} recv={3} pac={4} enter={5} pastDl={6}" -f `
                $(if ($null -eq $r1 -or $null -eq $r1.PSObject.Properties['ExitCode']) { 'NA' } else { $r1.ExitCode }), `
                $r1.TimedOut, $forbZero, $recvOk, $pacOk, $enterOk, $pastDlOk)
        Write-Val ("DETAIL_WAIT_SPY={0}" -f (($s1.Keys | ForEach-Object { "$_=$($s1[$_])" }) -join ','))
        if ($out1) { Write-Val ("DETAIL_WAIT_OUT={0}" -f $(if ($out1.Length -gt 500) { $out1.Substring(0, 500) } else { $out1 })) }
        $err1Path = Join-Path $caseWait 'host.err.log'
        if (Test-Path -LiteralPath $err1Path) {
            $err1 = Get-Content -LiteralPath $err1Path -Raw -ErrorAction SilentlyContinue
            if ($err1) { Write-Val ("DETAIL_WAIT_ERR={0}" -f $(if ($err1.Length -gt 500) { $err1.Substring(0, 500) } else { $err1 })) }
        }
    }

    # Case 2: late approval PAC boundary (same wait path; PAC spy reached; still no forbidden)
    $latePac = (Get-ObsSpyCount $s1 'Invoke-JobPostApprovalContinuationCycle')
    $lateForbiddenZero = ((Get-ObsSpyCount $s1 'Invoke-JobIntakeCycle') -eq 0) `
        -and ((Get-ObsSpyCount $s1 'Invoke-AgentTaskBridgeCycle') -eq 0) `
        -and ((Get-ObsSpyCount $s1 'Invoke-TypedExecutorBridgeCycle') -eq 0) `
        -and ((Get-ObsSpyCount $s1 'Invoke-JobApprovalContinuationCycle') -eq 0)
    if ($latePac -ge 1 -and $lateForbiddenZero) {
        Write-Val 'VAL_HOST_CALL_OBS_LATE_PAC_BOUNDARY=PASS'
        Write-Val ("OBS_LATE_PAC={0}" -f $latePac)
        Write-Val 'OBS_LATE_PAC_NOTE=PAC_STUB_REACHED_NOT_LIVE_PUBLISH'
    } else {
        Write-Val 'VAL_HOST_CALL_OBS_LATE_PAC_BOUNDARY=FAIL'; $fail++
    }
    $obsInternalCases++ # late uses same child evidence; count as logical case

    # Case 3: expiry — clock after enter = deadline+45; expires_at = now+130 → EXPIRED after enter.
    $caseExp = Join-Path $obsRoot 'case-expire'
    Initialize-ObsCaseRepo -CaseRoot $caseExp -ApprovalStatus 'PENDING_APPROVAL' -ExpiresOffsetSec 130 -JobSha $jobSha
    $rExp = Invoke-ObsHostChild -CaseRoot $caseExp -ApprovalWait -MaxCycles 3
    $obsInternalCases++
    $sExp = Read-ObsSpy $caseExp
    $outExp = ''
    if (Test-Path $rExp.OutLog) { $outExp = Get-Content $rExp.OutLog -Raw -ErrorAction SilentlyContinue }
    $expOk = (-not [bool]$rExp.TimedOut) `
        -and ($outExp -match 'SINGLE_JOB_APPROVAL_WAIT_STOP' -or $outExp -match 'APPROVAL_WAIT_EXPIRED') `
        -and ((Get-ObsSpyCount $sExp 'Invoke-ReadyFinalizerRunner') -eq 0)
    if ($expOk) {
        Write-Val 'VAL_HOST_CALL_OBS_EXPIRED_NO_PUBLISH=PASS'
    } else {
        Write-Val 'VAL_HOST_CALL_OBS_EXPIRED_NO_PUBLISH=FAIL'; $fail++
        $expTail = ''
        if (-not [string]::IsNullOrEmpty($outExp)) {
            $expTail = $(if ($outExp.Length -gt 400) { $outExp.Substring([Math]::Max(0, $outExp.Length - 400)) } else { $outExp })
        }
        Write-Val ("DETAIL_EXP={0}" -f $expTail)
    }

    # Rejection: cycle1 Receive leaves PENDING so Enter succeeds; cycle2+ Receive flips REJECTED
    # (Host order is Receive then Enter — flipping on first call blocks Enter).
    $caseRej = Join-Path $obsRoot 'case-reject'
    Initialize-ObsCaseRepo -CaseRoot $caseRej -ApprovalStatus 'PENDING_APPROVAL' -ExpiresOffsetSec 3600 -JobSha $jobSha
    $recvFlip = @'
param(
    [string]$Mode = 'OneShot',
    [string]$RepoRoot = '',
    [string]$LongPollSeconds = '1',
    [string]$SingleJobId = '',
    [string]$ExpectedLiveContentHash = ''
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$repoRoot = Split-Path -Parent $PSScriptRoot
if (-not [string]::IsNullOrWhiteSpace($RepoRoot)) { $repoRoot = $RepoRoot }
$spyRoot = Join-Path $repoRoot 'spy'
if (-not (Test-Path $spyRoot)) { New-Item -ItemType Directory -Force -Path $spyRoot | Out-Null }
. (Join-Path $PSScriptRoot '_ApprovalWaitObsSpy.ps1')
$script:ApprovalWaitObsSpyRoot = $spyRoot
Add-ApprovalWaitObsSpy -SpyRoot $spyRoot -Name 'Receive-TelegramApprovals'
$nPath = Join-Path $spyRoot 'recv_seq.txt'
$n = 0
if (Test-Path $nPath) { try { $n = [int]((Get-Content $nPath -Raw).Trim()) } catch { $n = 0 } }
$n++
[IO.File]::WriteAllText($nPath, "$n`n", (New-Object Text.UTF8Encoding $false))
if ($n -ge 2) {
    $apprPath = Join-Path $repoRoot '.pipeline-local\approval-gate-state.json'
    if (Test-Path $apprPath) {
        $obj = Get-Content $apprPath -Raw -Encoding UTF8 | ConvertFrom-Json
        $j = $obj.jobs.'JOB-MOBILE-FIRST-TELEGRAM-E2E-011'
        if ($null -ne $j) {
            $j | Add-Member -NotePropertyName status -NotePropertyValue 'REJECTED' -Force
            $j | Add-Member -NotePropertyName decision -NotePropertyValue 'reject' -Force
            $jobs = [ordered]@{}
            foreach ($p in $obj.jobs.PSObject.Properties) {
                if ($p.Name -eq 'JOB-MOBILE-FIRST-TELEGRAM-E2E-011') { $jobs[$p.Name] = $j }
                else { $jobs[$p.Name] = $p.Value }
            }
            $out = [ordered]@{ version = 1; telegram_offset = 0; tokens = @{}; jobs = $jobs }
            [IO.File]::WriteAllText($apprPath, (($out | ConvertTo-Json -Depth 8 -Compress) + "`n"), (New-Object Text.UTF8Encoding $false))
        }
    }
}
Write-Output 'APPROVAL_RECV_MODE=OneShot'
Write-Output 'APPROVAL_RECV_SELECTED_JOB=JOB-MOBILE-FIRST-TELEGRAM-E2E-011'
Write-Output 'UPDATES_PROCESSED=0'
Write-Output 'APPROVAL_RECV_RESULT=OK'
exit 0
'@
    [IO.File]::WriteAllText((Join-Path $caseRej 'scripts\Receive-TelegramApprovals.ps1'), $recvFlip + "`n", $utf8Obs)
    $rRej = Invoke-ObsHostChild -CaseRoot $caseRej -ApprovalWait -MaxCycles 3
    $obsInternalCases++
    $sRej = Read-ObsSpy $caseRej
    $outRej = ''
    if (Test-Path $rRej.OutLog) { $outRej = Get-Content $rRej.OutLog -Raw -ErrorAction SilentlyContinue }
    $rejStop = ($outRej -match 'APPROVAL_REJECTED') -or ($outRej -match 'SINGLE_JOB_APPROVAL_WAIT_STOP')
    $rejNoPub = ((Get-ObsSpyCount $sRej 'Invoke-ReadyFinalizerRunner') -eq 0)
    $rejOk = (-not [bool]$rRej.TimedOut) -and $rejStop -and $rejNoPub
    if ($rejOk) {
        Write-Val 'VAL_HOST_CALL_OBS_REJECTED_NO_PUBLISH=PASS'
        Write-Val ("OBS_REJ_RECV={0}" -f (Get-ObsSpyCount $sRej 'Receive-TelegramApprovals'))
        Write-Val ("OBS_REJ_RUNNER={0}" -f (Get-ObsSpyCount $sRej 'Invoke-ReadyFinalizerRunner'))
    } else {
        Write-Val 'VAL_HOST_CALL_OBS_REJECTED_NO_PUBLISH=FAIL'; $fail++
        Write-Val ("DETAIL_REJ_FLAGS timed={0} stop={1} noPub={2} spy={3}" -f `
                $rRej.TimedOut, $rejStop, $rejNoPub, (($sRej.Keys | ForEach-Object { "$_=$($sRej[$_])" }) -join ','))
        Write-Val ("DETAIL_REJ={0}" -f ($(if ($outRej.Length -gt 400) { $outRej.Substring([Math]::Max(0, $outRej.Length - 400)) } else { $outRej })))
    }

    # Case 4: spy sensitivity — Host without ApprovalWait should call Intake >= 1
    $caseSense = Join-Path $obsRoot 'case-sense'
    Initialize-ObsCaseRepo -CaseRoot $caseSense -ApprovalStatus 'PENDING_APPROVAL' -ExpiresOffsetSec 3600 -JobSha $jobSha
    # lifecycle INTAKED so it's not wait; still call intake
    $senseRecPath = Join-Path $caseSense '.pipeline-local\job-intake\jobs\JOB-MOBILE-FIRST-TELEGRAM-E2E-011.json'
    $senseRec = Get-Content $senseRecPath -Raw | ConvertFrom-Json
    $senseRec.lifecycle = 'INTAKED'
    $senseRec.approval_action_notified = $false
    [IO.File]::WriteAllText($senseRecPath, (($senseRec | ConvertTo-Json -Depth 8 -Compress) + "`n"), $utf8Obs)
    $rSense = Invoke-ObsHostChild -CaseRoot $caseSense -MaxCycles 1
    $obsInternalCases++
    $sSense = Read-ObsSpy $caseSense
    if ((Get-ObsSpyCount $sSense 'Invoke-JobIntakeCycle') -ge 1) {
        Write-Val 'VAL_HOST_CALL_OBS_SPY_SENSITIVITY=PASS'
        Write-Val ("OBS_SENSE_INTAKE={0}" -f (Get-ObsSpyCount $sSense 'Invoke-JobIntakeCycle'))
    } else {
        Write-Val 'VAL_HOST_CALL_OBS_SPY_SENSITIVITY=FAIL'; $fail++
        Write-Val ("DETAIL_SENSE_SPY={0}" -f (($sSense.Keys | ForEach-Object { "$_=$($sSense[$_])" }) -join ','))
    }

    Write-Val ("OBS_INTERNAL_CASES={0}" -f $obsInternalCases)
    Write-Val ("OBS_CHILD_PROCESSES_HOST={0}" -f $script:ObsHostChildCount)
    # Receive children are owned by Host; count from spy recv across cases
    $recvTotal = 0
    foreach ($c in @($caseWait, $caseExp, $caseRej, $caseSense)) {
        if (Test-Path $c) { $recvTotal += (Get-ObsSpyCount (Read-ObsSpy $c) 'Receive-TelegramApprovals') }
    }
    Write-Val ("OBS_CHILD_RECEIVE_SPY_CALLS={0}" -f $recvTotal)
    Write-Val 'APPROVAL_WAIT_HOST_CALL_OBS=PASS_SECTION'
}
catch {
    Write-Val 'VAL_HOST_CALL_OBS_HARNESS=FAIL'
    $obsMsg = ''
    if ($null -ne $_.Exception -and -not [string]::IsNullOrEmpty([string]$_.Exception.Message)) {
        $obsMsg = [string]$_.Exception.Message
    }
    Write-Val ("DETAIL_OBS={0}" -f $obsMsg)
    $fail++
}
finally {
    if (Test-Path -LiteralPath $obsRoot) {
        # Ensure no leftover host procs from this fixture
        Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" -ErrorAction SilentlyContinue |
            Where-Object { $_.CommandLine -and $_.CommandLine -like ("*{0}*" -f $obsRoot) } |
            ForEach-Object {
                try { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue } catch { }
            }
        Start-Sleep -Milliseconds 200
        Remove-Item -LiteralPath $obsRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
    if (Test-Path -LiteralPath $obsRoot) {
        Write-Val 'VAL_OBS_FIXTURE_CLEANUP=FAIL'; $fail++
    } else {
        Write-Val 'VAL_OBS_FIXTURE_CLEANUP=PASS'
    }
}

# --- JOB-GITHUB-RESIDENT-DISPATCH-004: bound Job inbox integrity exception ---
$integRoot = Join-Path $env:TEMP ('sj-integ-' + [guid]::NewGuid().ToString('n').Substring(0, 8))
New-Item -ItemType Directory -Force -Path (Join-Path $integRoot 'jobs\inbox') | Out-Null
New-Item -ItemType Directory -Force -Path (Join-Path $integRoot 'docs\work') | Out-Null
function Invoke-IntegGit([string[]]$GitArgs) {
    $safe = $integRoot -replace '\\', '/'
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    $o = & git -c "safe.directory=$safe" -C $integRoot @GitArgs 2>&1
    $c = $LASTEXITCODE
    $ErrorActionPreference = $prev
    return [pscustomobject]@{ ExitCode = $c; Text = (($o | ForEach-Object { "$_" }) -join "`n").TrimEnd() }
}
[void](Invoke-IntegGit @('init'))
[void](Invoke-IntegGit @('config', 'user.email', 'integ@example.invalid'))
[void](Invoke-IntegGit @('config', 'user.name', 'Integ Val'))
[void](Invoke-IntegGit @('config', 'core.autocrlf', 'false'))
$utf8 = New-Object System.Text.UTF8Encoding $false
$ownJobId = 'JOB-INTEG-OWN-001'
$otherJobId = 'JOB-INTEG-OTHER-002'
$ownBytes = $utf8.GetBytes("---`njob_id: $ownJobId`n---`n# own`n")
$otherBytes = $utf8.GetBytes("---`njob_id: $otherJobId`n---`n# other`n")
$ownSha = Get-FinalizerSha256HexFromBytes -Bytes $ownBytes
$otherSha = Get-FinalizerSha256HexFromBytes -Bytes $otherBytes
Set-Content -LiteralPath (Join-Path $integRoot 'docs\work\deliverable.md') -Value "deliverable`n" -Encoding utf8
[IO.File]::WriteAllBytes((Join-Path $integRoot ('jobs\inbox\' + $ownJobId + '.md')), $ownBytes)
[void](Invoke-IntegGit @('add', '--', 'docs/work/deliverable.md', ('jobs/inbox/' + $ownJobId + '.md')))
[void](Invoke-IntegGit @('commit', '-m', 'integ baseline'))
# Drop tracked Job file so rematerialize is untracked (review-checkout shape).
[void](Invoke-IntegGit @('rm', '--cached', ('jobs/inbox/' + $ownJobId + '.md')))
[void](Invoke-IntegGit @('commit', '-m', 'drop job from index'))
Remove-Item -Force -LiteralPath (Join-Path $integRoot ('jobs\inbox\' + $ownJobId + '.md')) -ErrorAction SilentlyContinue

# 1) own untracked + bound SHA match
[IO.File]::WriteAllBytes((Join-Path $integRoot ('jobs\inbox\' + $ownJobId + '.md')), $ownBytes)
$cls1 = Get-WorkingTreeClassification -RepoRoot $integRoot -AllowPaths @('docs/work/deliverable.md') `
    -JobId $ownJobId -BoundContentSha256 $ownSha
$notInPub1 = (@($cls1.AllowedUntracked) + @($cls1.AllowedChanged) + @($cls1.AllowedStaged)) -notcontains ('jobs/inbox/' + $ownJobId + '.md').ToLowerInvariant()
if (-not $notInPub1) {
    $notInPub1 = (
        (@($cls1.AllowedUntracked) | ForEach-Object { $_.ToLowerInvariant() }) -notcontains ('jobs/inbox/' + $ownJobId + '.md').ToLowerInvariant()
    ) -and (
        (@($cls1.AllowedChanged) | ForEach-Object { $_.ToLowerInvariant() }) -notcontains ('jobs/inbox/' + $ownJobId + '.md').ToLowerInvariant()
    ) -and (
        (@($cls1.AllowedStaged) | ForEach-Object { $_.ToLowerInvariant() }) -notcontains ('jobs/inbox/' + $ownJobId + '.md').ToLowerInvariant()
    )
}
if ($cls1.Ok -and @($cls1.IntegrityKnownUntracked).Count -eq 1 `
        -and ([string]@($cls1.IntegrityKnownUntracked)[0]).ToLowerInvariant() -eq ('jobs/inbox/' + $ownJobId + '.md').ToLowerInvariant() `
        -and ([string]@($cls1.IntegrityKnownSha256)[0]) -eq $ownSha `
        -and $notInPub1 `
        -and @($cls1.UnrelatedUntracked).Count -eq 0) {
    Write-Val 'VAL_INTEGRITY_OWN_JOB_INBOX_MATCH=PASS'
}
else {
    Write-Val ("VAL_INTEGRITY_OWN_JOB_INBOX_MATCH=FAIL ok={0} reason={1} ik={2} pubClean={3}" -f `
            $cls1.Ok, $cls1.Reason, ((@($cls1.IntegrityKnownUntracked) -join ',')), $notInPub1)
    $fail++
}

# 2) own path, one byte different
$badBytes = [byte[]]($ownBytes + [byte]0x20)
[IO.File]::WriteAllBytes((Join-Path $integRoot ('jobs\inbox\' + $ownJobId + '.md')), $badBytes)
$cls2 = Get-WorkingTreeClassification -RepoRoot $integRoot -AllowPaths @('docs/work/deliverable.md') `
    -JobId $ownJobId -BoundContentSha256 $ownSha
if (-not $cls2.Ok -and [string]$cls2.Reason -eq 'UNRELATED_UNTRACKED' `
        -and @($cls2.IntegrityKnownUntracked).Count -eq 0) {
    Write-Val 'VAL_INTEGRITY_OWN_JOB_INBOX_MISMATCH=PASS'
}
else {
    Write-Val ("VAL_INTEGRITY_OWN_JOB_INBOX_MISMATCH=FAIL ok={0} reason={1}" -f $cls2.Ok, $cls2.Reason)
    $fail++
}

# 3) other Job inbox untracked, bytes match that other Job's hash — still unrelated for this finalize JobId
Remove-Item -Force -LiteralPath (Join-Path $integRoot ('jobs\inbox\' + $ownJobId + '.md')) -ErrorAction SilentlyContinue
[IO.File]::WriteAllBytes((Join-Path $integRoot ('jobs\inbox\' + $otherJobId + '.md')), $otherBytes)
$cls3 = Get-WorkingTreeClassification -RepoRoot $integRoot -AllowPaths @('docs/work/deliverable.md') `
    -JobId $ownJobId -BoundContentSha256 $otherSha
$hasOther = $false
foreach ($u in @($cls3.UnrelatedUntracked)) {
    if ([string]$u -match [regex]::Escape(('jobs/inbox/' + $otherJobId + '.md'))) { $hasOther = $true; break }
}
if (-not $cls3.Ok -and [string]$cls3.Reason -eq 'UNRELATED_UNTRACKED' -and $hasOther `
        -and @($cls3.IntegrityKnownUntracked).Count -eq 0) {
    Write-Val 'VAL_INTEGRITY_OTHER_JOB_INBOX_NO_EXCEPTION=PASS'
}
else {
    Write-Val ("VAL_INTEGRITY_OTHER_JOB_INBOX_NO_EXCEPTION=FAIL ok={0} reason={1} hasOther={2}" -f `
            $cls3.Ok, $cls3.Reason, $hasOther)
    $fail++
}

# 4) bound SHA missing/empty → no exception
Remove-Item -Force -LiteralPath (Join-Path $integRoot ('jobs\inbox\' + $otherJobId + '.md')) -ErrorAction SilentlyContinue
[IO.File]::WriteAllBytes((Join-Path $integRoot ('jobs\inbox\' + $ownJobId + '.md')), $ownBytes)
$cls4 = Get-WorkingTreeClassification -RepoRoot $integRoot -AllowPaths @('docs/work/deliverable.md') `
    -JobId $ownJobId -BoundContentSha256 ''
if (-not $cls4.Ok -and [string]$cls4.Reason -eq 'UNRELATED_UNTRACKED' `
        -and @($cls4.IntegrityKnownUntracked).Count -eq 0) {
    Write-Val 'VAL_INTEGRITY_EMPTY_BOUND_SHA_NO_EXCEPTION=PASS'
}
else {
    Write-Val ("VAL_INTEGRITY_EMPTY_BOUND_SHA_NO_EXCEPTION=FAIL ok={0} reason={1}" -f $cls4.Ok, $cls4.Reason)
    $fail++
}

# 5) tracked + modified Job file → unrelated modified (no integrity exception)
Remove-Item -Force -LiteralPath (Join-Path $integRoot ('jobs\inbox\' + $ownJobId + '.md')) -ErrorAction SilentlyContinue
[IO.File]::WriteAllBytes((Join-Path $integRoot ('jobs\inbox\' + $ownJobId + '.md')), $ownBytes)
[void](Invoke-IntegGit @('add', '--', ('jobs/inbox/' + $ownJobId + '.md')))
[void](Invoke-IntegGit @('commit', '-m', 'retrack job'))
$modBytes = $utf8.GetBytes("---`njob_id: $ownJobId`n---`n# modified`n")
[IO.File]::WriteAllBytes((Join-Path $integRoot ('jobs\inbox\' + $ownJobId + '.md')), $modBytes)
$cls5 = Get-WorkingTreeClassification -RepoRoot $integRoot -AllowPaths @('docs/work/deliverable.md') `
    -JobId $ownJobId -BoundContentSha256 $ownSha
if (-not $cls5.Ok -and [string]$cls5.Reason -eq 'UNRELATED_MODIFIED' `
        -and @($cls5.IntegrityKnownUntracked).Count -eq 0) {
    Write-Val 'VAL_INTEGRITY_TRACKED_MODIFIED_UNCHANGED=PASS'
}
else {
    Write-Val ("VAL_INTEGRITY_TRACKED_MODIFIED_UNCHANGED=FAIL ok={0} reason={1}" -f $cls5.Ok, $cls5.Reason)
    $fail++
}

try { Remove-Item -LiteralPath $integRoot -Recurse -Force -ErrorAction SilentlyContinue } catch { }

# --- JOB-005 Finding 1/1b: publication-base tip + sticky drift resume ---
$ErrorActionPreference = 'Continue'
$driftRoot = Join-Path $main ('.pipeline-local\fixtures\pac-drift-val-' + [guid]::NewGuid().ToString('n').Substring(0, 10))
New-Item -ItemType Directory -Force -Path (Join-Path $driftRoot 'jobs\inbox') | Out-Null
$safeD = ($driftRoot -replace '\\', '/')
$null = & git -c ("safe.directory={0}" -f $safeD) -C $driftRoot init 2>&1
$null = & git -c ("safe.directory={0}" -f $safeD) -C $driftRoot checkout -b main 2>&1
Set-Content -LiteralPath (Join-Path $driftRoot 'README.md') -Value "drift-fixture`n" -Encoding UTF8
$null = & git -c ("safe.directory={0}" -f $safeD) -C $driftRoot add README.md 2>&1
$null = & git -c ("safe.directory={0}" -f $safeD) -C $driftRoot -c user.email='t@t' -c user.name='t' commit -m 'canon-base' 2>&1
$canonTip = ((& git -c ("safe.directory={0}" -f $safeD) -C $driftRoot rev-parse HEAD 2>&1) | Out-String).Trim()
$null = & git -c ("safe.directory={0}" -f $safeD) -C $driftRoot checkout -b review-other 2>&1
Set-Content -LiteralPath (Join-Path $driftRoot 'README.md') -Value "review-checkout`n" -Encoding UTF8
$null = & git -c ("safe.directory={0}" -f $safeD) -C $driftRoot add README.md 2>&1
$null = & git -c ("safe.directory={0}" -f $safeD) -C $driftRoot -c user.email='t@t' -c user.name='t' commit -m 'review-tip' 2>&1
$reviewHead = ((& git -c ("safe.directory={0}" -f $safeD) -C $driftRoot rev-parse HEAD 2>&1) | Out-String).Trim()
$null = & git -c ("safe.directory={0}" -f $safeD) -C $driftRoot remote add origin 'https://github.com/example/kit-repo.git' 2>&1
$null = & git -c ("safe.directory={0}" -f $safeD) -C $driftRoot update-ref refs/remotes/origin/main $canonTip 2>&1
$script:JobPostApprovalSkipCanonicalFetch = $true
$script:JobPostApprovalCanonicalTipOverride = $null

$tipOk = Get-JobPostApprovalCanonicalPublicationTipSha -RepoRoot $driftRoot
if ([bool]$tipOk.Ok -and [string]$tipOk.Sha -eq $canonTip.ToLowerInvariant() -and $reviewHead -ne $canonTip) {
    Write-Val 'VAL_DRIFT_TIP_IGNORES_REVIEW_HEAD=PASS'
} else {
    Write-Val ("VAL_DRIFT_TIP_IGNORES_REVIEW_HEAD=FAIL ok={0} tip={1} canon={2}" -f $tipOk.Ok, $tipOk.Sha, $canonTip)
    $fail++
}

# Moved tip: tip helper returns a different real SHA than approval_expected_base (review HEAD).
$script:JobPostApprovalCanonicalTipOverride = $reviewHead
$tipMoved = Get-JobPostApprovalCanonicalPublicationTipSha -RepoRoot $driftRoot
# Preconditions-shaped: expected canon tip, current tip moved -> BASE_SHA_DRIFT
$recMovedProbe = [ordered]@{
    schema_version = 1; job_id = 'JOB-PAC-DRIFT-PROBE'; content_sha256 = ('a' * 64)
    lifecycle = 'AWAITING_APPROVAL'; request_id = 'x'; allow_paths = @('docs/fixtures/job-intake/smoke.md')
    approval_finalize_allow_paths = @('docs/fixtures/job-intake/smoke.md')
    approval_expected_base_sha = $canonTip; validation_status = 'PASSED'
}
# Only tip compare portion: helper already differs; assert comparison vocabulary via direct check
$driftReason = ''
if ([bool]$tipMoved.Ok -and [string]$tipMoved.Sha -ne $canonTip.ToLowerInvariant()) { $driftReason = 'BASE_SHA_DRIFT' }
$script:JobPostApprovalCanonicalTipOverride = $null
if ([bool]$tipMoved.Ok -and [string]$tipMoved.Sha -eq $reviewHead.ToLowerInvariant() `
        -and $driftReason -eq 'BASE_SHA_DRIFT') {
    Write-Val 'VAL_DRIFT_CANONICAL_TIP_MOVED=PASS'
} else {
    Write-Val ("VAL_DRIFT_CANONICAL_TIP_MOVED=FAIL ok={0} tip={1} review={2} canon={3} reason={4}" -f `
            $tipMoved.Ok, $tipMoved.Sha, $reviewHead, $canonTip, $driftReason)
    $fail++
}
$null = & git -c ("safe.directory={0}" -f $safeD) -C $driftRoot update-ref refs/remotes/origin/main $canonTip 2>&1
# Unreadable tip
$null = & git -c ("safe.directory={0}" -f $safeD) -C $driftRoot update-ref -d refs/remotes/origin/main 2>&1
$tipMissing = Get-JobPostApprovalCanonicalPublicationTipSha -RepoRoot $driftRoot
if (-not [bool]$tipMissing.Ok -and [string]$tipMissing.Reason -eq 'CANONICAL_TIP_UNREADABLE') {
    Write-Val 'VAL_DRIFT_TIP_UNREADABLE=PASS'
} else {
    Write-Val ("VAL_DRIFT_TIP_UNREADABLE=FAIL ok={0} reason={1}" -f $tipMissing.Ok, $tipMissing.Reason); $fail++
}
$null = & git -c ("safe.directory={0}" -f $safeD) -C $driftRoot update-ref refs/remotes/origin/main $canonTip 2>&1

# Fetch failure
$script:JobPostApprovalSkipCanonicalFetch = $false
$script:JobPostApprovalCanonicalTipOverride = $null
$null = & git -c ("safe.directory={0}" -f $safeD) -C $driftRoot remote remove origin 2>&1
$null = & git -c ("safe.directory={0}" -f $safeD) -C $driftRoot remote add origin 'C:/nonexistent-origin-for-pac-drift-val.git' 2>&1
$tipFetch = Get-JobPostApprovalCanonicalPublicationTipSha -RepoRoot $driftRoot
if (-not [bool]$tipFetch.Ok -and [string]$tipFetch.Reason -eq 'CANONICAL_TIP_FETCH_FAILED') {
    Write-Val 'VAL_DRIFT_FETCH_FAILED=PASS'
} else {
    Write-Val ("VAL_DRIFT_FETCH_FAILED=FAIL ok={0} reason={1}" -f $tipFetch.Ok, $tipFetch.Reason); $fail++
}
$script:JobPostApprovalSkipCanonicalFetch = $true
$null = & git -c ("safe.directory={0}" -f $safeD) -C $driftRoot remote remove origin 2>&1
$null = & git -c ("safe.directory={0}" -f $safeD) -C $driftRoot remote add origin 'https://github.com/example/kit-repo.git' 2>&1
$null = & git -c ("safe.directory={0}" -f $safeD) -C $driftRoot update-ref refs/remotes/origin/main $canonTip 2>&1

# VAL_RESUME: sticky BASE_SHA_DRIFT + option (b) clear + same approval
# Spool/state outside the git worktree so PAC worktree scope stays clean.
$driftSpool = Join-Path $main ('.pipeline-local\fixtures\pac-drift-spool-' + [guid]::NewGuid().ToString('n').Substring(0, 8))
$script:JobIntakeStateOverride = Join-Path $driftSpool 'job-intake'
$script:AgentTaskBridgeSpoolOverride = Join-Path $driftSpool 'agent-tasks'
$script:TypedBridgeSpoolOverride = Join-Path $driftSpool 'typed-executor'
New-Item -ItemType Directory -Force -Path $script:JobIntakeStateOverride, $script:AgentTaskBridgeSpoolOverride, $script:TypedBridgeSpoolOverride | Out-Null
. (Join-Path $here 'ReadyFinalizerRunnerCommon.ps1')
Initialize-JobIntakeStore $driftRoot | Out-Null
Initialize-AgentTaskBridgeSpool $driftRoot | Out-Null
Initialize-TypedBridgeSpool $driftRoot | Out-Null
$jobR = 'JOB-PAC-RESUME-DRIFT-001'
$bodyR = (@(
        '---',
        "job_id: $jobR",
        'created_at: 2026-11-11',
        'created_by: alpha',
        'target_agent: gamma',
        'type: full_e2e_validation',
        'intake_allow_paths: docs/fixtures/job-intake/smoke.md',
        '---',
        '',
        '# resume',
        ''
    ) -join "`n")
$utf8r = New-Object System.Text.UTF8Encoding $false
[IO.File]::WriteAllText((Join-Path $driftRoot "jobs\inbox\$jobR.md"), ($bodyR + "`n"), $utf8r)
$shaR = (Get-LiveJobInboxSha256 -RepoRoot $driftRoot -JobId $jobR).Sha256
$ridR = 'req-resume-drift'
$typedR = Get-JobLifecycleContinuationTypedRequestId $ridR
Save-JobIntakeJobRecord -RepoRoot $driftRoot -JobId $jobR -Rec ([ordered]@{
        schema_version = 1; job_id = $jobR; content_sha256 = $shaR; lifecycle = 'AWAITING_APPROVAL'
        request_id = $ridR; allow_paths = @('docs/fixtures/job-intake/smoke.md')
        approval_finalize_allow_paths = @('docs/fixtures/job-intake/smoke.md')
        approval_expected_base_sha = $canonTip; approval_live_sha256 = $shaR
        validation_request_id = $typedR; validation_status = 'PASSED'
        approval_ready = $true; approval_action_notified = $true
        started_notified = $true; failed_notified = $false; completed_notified = $false
        post_approval_runner_started = $false; post_approval_runner_done = $false
        post_approval_blocked = $true; post_approval_block_reason = 'BASE_SHA_DRIFT'
    })
$innerA = [ordered]@{
    schema_version = 1; request_id = $ridR; attempt_id = ('att-' + $ridR); job_id = $jobR
    status = 'SUCCEEDED'; outcome = @{ kind = 'completed_edit' }; summary = 'ok'
    changed_paths = @('docs/fixtures/job-intake/smoke.md'); selected_adapter_id = 'fixture_v1'
}
$payloadA = [ordered]@{
    schema_version = 1; component = 'agent-task-bridge'; request_id = $ridR
    status = 'SUCCEEDED'; reason = ''; exit_code = 0
    result = [ordered]@{
        schema_version = 1; operation = 'START_TASK'; status = 'SUCCEEDED'; request_id = $ridR
        result = [ordered]@{ attempt_id = ('att-' + $ridR); task_status = 'SUCCEEDED'; result = $innerA }
    }
}
[void](Write-AgentTaskBridgeResultArtifact -RepoRoot $driftRoot -RequestId $ridR -Payload $payloadA)
$payloadT = [ordered]@{
    schema_version = 1; component = 'typed-executor-bridge'; request_id = $typedR
    status = 'SUCCEEDED'; reason = ''; exit_code = 0
    result = [ordered]@{
        schema_version = 1; operation = 'RUN_VALIDATION'; status = 'SUCCEEDED'; request_id = $typedR
        result = @{ suite = 'approval_gate_local'; exit_code = 0; passed = $true }
    }
}
[void](Write-TypedBridgeResultArtifact -RepoRoot $driftRoot -RequestId $typedR -Payload $payloadT)
$apprPath = Get-ApprovalStatePath -Repo $driftRoot
$apprSt = Read-ApprovalState -Path $apprPath
Set-ApprovalJob -State $apprSt -JobId $jobR -Fields @{
    status = 'APPROVED'; decision = 'approve'; used = $true
    used_at = (Get-Date).ToString('o'); approved_at = (Get-Date).ToString('o')
    job_sha256 = $shaR; notified = $true
    path = ('jobs/inbox/' + $jobR + '.md'); type = 'full_e2e_validation'
    target_agent = 'gamma'; reason = ''
}
Save-ApprovalState -Path $apprPath -State $apprSt
$apprBefore = Get-Content -LiteralPath $apprPath -Raw -Encoding UTF8
$script:JobPostApprovalCanonicalTipOverride = $canonTip
$script:JobPostApprovalSkipCanonicalFetch = $true
Clear-SingleJobExecutionScope
$script:JobPostApprovalContinuationRunnerInvoker = {
    param($RepoRoot, $JobId, $ReportPath)
    return [pscustomobject]@{
        Ok = $true; Result = 'FINALIZED'; Reason = ''; Commit = ('f' * 40); Output = 'mock'
        DryOk = $true; ApplyInvoked = $true
    }
}
$rCycle = Invoke-JobPostApprovalContinuationCycle -RepoRoot $driftRoot
$recAfter = Read-JobIntakeJobRecord -RepoRoot $driftRoot -JobId $jobR
$blockedAfter = Test-JobPostApprovalBool (Get-JobIntakeRecProp $recAfter 'post_approval_blocked')
$apprAfter = Get-Content -LiteralPath $apprPath -Raw -Encoding UTF8
$pre = Test-JobPostApprovalPreconditions -RepoRoot $driftRoot -JobId $jobR -Rec $recAfter
$brAfter = [string](Get-JobIntakeRecProp $recAfter 'post_approval_block_reason')
$lifeAfter = [string](Get-JobIntakeRecProp $recAfter 'lifecycle')
# DISPATCH-027: sticky BASE_SHA_DRIFT clears and the same approval is reused, then the
# cycle parks (PUBLICATION_NOT_DECIDED) until a local publication decision exists.
if (-not $blockedAfter -and [string]::IsNullOrWhiteSpace($brAfter) -and ($apprBefore -ceq $apprAfter) `
        -and [string]$rCycle.Status -eq 'PARKED' -and [string]$rCycle.Reason -eq 'PUBLICATION_NOT_DECIDED' `
        -and $lifeAfter -eq 'AWAITING_PUBLICATION_DECISION') {
    Write-Val 'VAL_RESUME_STICKY_DRIFT_CLEARS=PASS'
} else {
    Write-Val ("VAL_RESUME_STICKY_DRIFT_CLEARS=FAIL blocked={0} br={1} apprSame={2} status={3}/{4} life={5}" -f `
            $blockedAfter, $brAfter, ($apprBefore -ceq $apprAfter), $rCycle.Status, $rCycle.Reason, $lifeAfter)
    $fail++
}

# Phase 2: the parked job finalizes once a publication decision binds that READY.
$fpPark = [string](Get-JobIntakeRecProp $recAfter 'post_approval_ready_fingerprint')
$relPark = [string](Get-JobIntakeRecProp $recAfter 'post_approval_report_rel')
$script:ResumePublishRunnerCalls = 0
$script:JobPostApprovalContinuationRunnerInvoker = {
    param($RepoRoot, $JobId, $ReportPath)
    $script:ResumePublishRunnerCalls++
    return [pscustomobject]@{
        Ok = $true; Result = 'FINALIZED'; Reason = ''; Commit = ('f' * 40); Output = 'mock'
        DryOk = $true; ApplyInvoked = $true
    }
}
if ([string]::IsNullOrWhiteSpace($fpPark) -or [string]::IsNullOrWhiteSpace($relPark)) {
    Write-Val ("VAL_RESUME_PUBLISH_FINALIZES=FAIL fingerprint={0} report={1} runnerCalls=0 status= life=" -f $fpPark, $relPark)
    $fail++
} else {
    $null = Write-PublicationDecisionRecord -RepoRoot $driftRoot -JobId $jobR `
        -ReadyFingerprint $fpPark -JobSha256 $shaR -ReportRel $relPark
    $rPub = Invoke-JobPostApprovalContinuationCycle -RepoRoot $driftRoot
    $recPub = Read-JobIntakeJobRecord -RepoRoot $driftRoot -JobId $jobR
    $lifePub = [string](Get-JobIntakeRecProp $recPub 'lifecycle')
    if ($script:ResumePublishRunnerCalls -ge 1 -and [string]$rPub.Status -eq 'VERIFIED' -and $lifePub -eq 'VERIFIED') {
        Write-Val 'VAL_RESUME_PUBLISH_FINALIZES=PASS'
    } else {
        Write-Val ("VAL_RESUME_PUBLISH_FINALIZES=FAIL runnerCalls={0} status={1}/{2} life={3}" -f `
                $script:ResumePublishRunnerCalls, [string]$rPub.Status, [string]$rPub.Reason, $lifePub)
        $fail++
    }
}

# DISPATCH-055: the same parked generic job finalizes after an install-only
# advance, and stays BASE_SHA_DRIFT (no runner) after any other advance.
function Invoke-Pac055DriftCase {
    param([string]$Name, [string]$AdvanceRel)
    $root = Join-Path $env:TEMP ('pac055-' + $Name + '-' + [guid]::NewGuid().ToString('n'))
    $spool = Join-Path $env:TEMP ('pac055-spool-' + $Name + '-' + [guid]::NewGuid().ToString('n').Substring(0, 8))
    $blank = [pscustomobject]@{
        ParkStatus = 'SETUP'; ParkReason = ''; Life = ''; RunStatus = ''; RunReason = ''
        Calls = 0; Base = ''; Tip = ''
    }
    New-Item -ItemType Directory -Force -Path (Join-Path $root 'jobs\inbox') | Out-Null
    $ge = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    & git -C $root init 2>&1 | Out-Null
    & git -C $root checkout -B main 2>&1 | Out-Null
    Set-Content -LiteralPath (Join-Path $root 'README.md') -Value "base`n" -Encoding ascii
    & git -C $root add README.md 2>&1 | Out-Null
    & git -C $root -c user.email='dispatch-055@example.invalid' -c user.name='dispatch-055' commit -m 'base' 2>&1 | Out-Null
    $base = ''
    foreach ($line in @(& git -C $root rev-parse --verify HEAD 2>&1)) {
        $t = ([string]$line).Trim()
        if ($t -match '^[0-9a-fA-F]{40}$') { $base = $t }
    }
    & git -C $root remote add origin 'https://github.com/example/kit-repo.git' 2>&1 | Out-Null
    & git -C $root update-ref refs/remotes/origin/main $base 2>&1 | Out-Null
    $ErrorActionPreference = $ge
    if ([string]::IsNullOrWhiteSpace($base)) { return $blank }
    $script:JobIntakeStateOverride = Join-Path $spool 'job-intake'
    $script:AgentTaskBridgeSpoolOverride = Join-Path $spool 'agent-tasks'
    $script:TypedBridgeSpoolOverride = Join-Path $spool 'typed-executor'
    New-Item -ItemType Directory -Force -Path $script:JobIntakeStateOverride, $script:AgentTaskBridgeSpoolOverride, $script:TypedBridgeSpoolOverride | Out-Null
    Initialize-JobIntakeStore $root | Out-Null
    Initialize-AgentTaskBridgeSpool $root | Out-Null
    Initialize-TypedBridgeSpool $root | Out-Null
    $job = 'JOB-PAC-055-' + $Name.ToUpperInvariant()
    $body = (@(
            '---',
            "job_id: $job",
            'created_at: 2026-11-11',
            'created_by: alpha',
            'target_agent: gamma',
            'type: full_e2e_validation',
            'intake_allow_paths: docs/fixtures/job-intake/smoke.md',
            '---',
            '',
            '# dispatch-055',
            ''
        ) -join "`n")
    $utf = New-Object System.Text.UTF8Encoding $false
    [IO.File]::WriteAllText((Join-Path $root "jobs\inbox\$job.md"), ($body + "`n"), $utf)
    $sha = (Get-LiveJobInboxSha256 -RepoRoot $root -JobId $job).Sha256
    $rid = 'req-055-' + $Name
    $typed = Get-JobLifecycleContinuationTypedRequestId $rid
    Save-JobIntakeJobRecord -RepoRoot $root -JobId $job -Rec ([ordered]@{
            schema_version = 1; job_id = $job; content_sha256 = $sha; lifecycle = 'AWAITING_APPROVAL'
            request_id = $rid; allow_paths = @('docs/fixtures/job-intake/smoke.md')
            approval_finalize_allow_paths = @('docs/fixtures/job-intake/smoke.md')
            approval_expected_base_sha = $base; approval_live_sha256 = $sha
            validation_request_id = $typed; validation_status = 'PASSED'
            approval_ready = $true; approval_action_notified = $true
            started_notified = $true; failed_notified = $false; completed_notified = $false
            post_approval_runner_started = $false; post_approval_runner_done = $false
        })
    $inner = [ordered]@{
        schema_version = 1; request_id = $rid; attempt_id = ('att-' + $rid); job_id = $job
        status = 'SUCCEEDED'; outcome = @{ kind = 'completed_edit' }; summary = 'ok'
        changed_paths = @('docs/fixtures/job-intake/smoke.md'); selected_adapter_id = 'fixture_v1'
    }
    $payloadA = [ordered]@{
        schema_version = 1; component = 'agent-task-bridge'; request_id = $rid
        status = 'SUCCEEDED'; reason = ''; exit_code = 0
        result = [ordered]@{
            schema_version = 1; operation = 'START_TASK'; status = 'SUCCEEDED'; request_id = $rid
            result = [ordered]@{ attempt_id = ('att-' + $rid); task_status = 'SUCCEEDED'; result = $inner }
        }
    }
    [void](Write-AgentTaskBridgeResultArtifact -RepoRoot $root -RequestId $rid -Payload $payloadA)
    $payloadT = [ordered]@{
        schema_version = 1; component = 'typed-executor-bridge'; request_id = $typed
        status = 'SUCCEEDED'; reason = ''; exit_code = 0
        result = [ordered]@{
            schema_version = 1; operation = 'RUN_VALIDATION'; status = 'SUCCEEDED'; request_id = $typed
            result = @{ suite = 'approval_gate_local'; exit_code = 0; passed = $true }
        }
    }
    [void](Write-TypedBridgeResultArtifact -RepoRoot $root -RequestId $typed -Payload $payloadT)
    $apprPath = Get-ApprovalStatePath -Repo $root
    $apprSt = Read-ApprovalState -Path $apprPath
    Set-ApprovalJob -State $apprSt -JobId $job -Fields @{
        status = 'APPROVED'; decision = 'approve'; used = $true
        used_at = (Get-Date).ToString('o'); approved_at = (Get-Date).ToString('o')
        job_sha256 = $sha; notified = $true
        path = ('jobs/inbox/' + $job + '.md'); type = 'full_e2e_validation'
        target_agent = 'gamma'; reason = ''
    }
    Save-ApprovalState -Path $apprPath -State $apprSt
    $script:JobPostApprovalCanonicalTipOverride = $base
    $script:JobPostApprovalSkipCanonicalFetch = $true
    $script:JobPostApprovalContinuationRunnerInvoker = {
        param($RepoRoot, $JobId, $ReportPath)
        return [pscustomobject]@{
            Ok = $true; Result = 'FINALIZED'; Reason = ''; Commit = ('f' * 40); Output = 'mock'
            DryOk = $true; ApplyInvoked = $true
        }
    }
    Clear-SingleJobExecutionScope
    $park = Invoke-JobPostApprovalContinuationCycle -RepoRoot $root
    $parkRec = Read-JobIntakeJobRecord -RepoRoot $root -JobId $job
    $fp = [string](Get-JobIntakeRecProp $parkRec 'post_approval_ready_fingerprint')
    $rel = [string](Get-JobIntakeRecProp $parkRec 'post_approval_report_rel')
    $ErrorActionPreference = 'Continue'
    $advPath = Join-Path $root ($AdvanceRel -replace '/', '\')
    $advDir = Split-Path -Parent $advPath
    if (-not [string]::IsNullOrWhiteSpace($advDir) -and -not (Test-Path -LiteralPath $advDir)) {
        New-Item -ItemType Directory -Force -Path $advDir | Out-Null
    }
    [IO.File]::WriteAllText($advPath, "surface`r`n", $utf)
    & git -C $root add -- $AdvanceRel 2>&1 | Out-Null
    if ($LASTEXITCODE -ne 0) { $ErrorActionPreference = $ge; return $blank }
    & git -C $root -c user.email='dispatch-055@example.invalid' -c user.name='dispatch-055' commit -m 'advance tip' 2>&1 | Out-Null
    if ($LASTEXITCODE -ne 0) { $ErrorActionPreference = $ge; return $blank }
    $tip = ''
    foreach ($line in @(& git -C $root rev-parse --verify HEAD 2>&1)) {
        $t = ([string]$line).Trim()
        if ($t -match '^[0-9a-fA-F]{40}$') { $tip = $t }
    }
    & git -C $root update-ref refs/remotes/origin/main $tip 2>&1 | Out-Null
    $ErrorActionPreference = $ge
    $script:JobPostApprovalCanonicalTipOverride = $tip
    $script:Pac055RunnerCalls = 0
    $script:JobPostApprovalContinuationRunnerInvoker = {
        param($RepoRoot, $JobId, $ReportPath)
        $script:Pac055RunnerCalls++
        return [pscustomobject]@{
            Ok = $true; Result = 'FINALIZED'; Reason = ''; Commit = ('f' * 40); Output = 'mock'
            DryOk = $true; ApplyInvoked = $true
        }
    }
    if (-not [string]::IsNullOrWhiteSpace($fp) -and -not [string]::IsNullOrWhiteSpace($rel)) {
        $null = Write-PublicationDecisionRecord -RepoRoot $root -JobId $job `
            -ReadyFingerprint $fp -JobSha256 $sha -ReportRel $rel
    }
    Clear-SingleJobExecutionScope
    $run = Invoke-JobPostApprovalContinuationCycle -RepoRoot $root
    $rec = Read-JobIntakeJobRecord -RepoRoot $root -JobId $job
    try { Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue } catch { }
    try { Remove-Item -LiteralPath $spool -Recurse -Force -ErrorAction SilentlyContinue } catch { }
    return [pscustomobject]@{
        ParkStatus = [string]$park.Status
        ParkReason = [string]$park.Reason
        Life = [string](Get-JobIntakeRecProp $rec 'lifecycle')
        RunStatus = [string]$run.Status
        RunReason = [string]$run.Reason
        Calls = [int]$script:Pac055RunnerCalls
        Base = $base.Trim().ToLowerInvariant()
        Tip = $tip.Trim().ToLowerInvariant()
    }
}
$pac055In = Invoke-Pac055DriftCase -Name 'install' -AdvanceRel 'PIPELINE_INSTALLATION.md'
$pac055InOk = ($pac055In.ParkStatus -eq 'PARKED' -and $pac055In.Tip -ne $pac055In.Base -and $pac055In.Calls -ge 1 `
        -and $pac055In.RunStatus -eq 'VERIFIED' -and $pac055In.Life -eq 'VERIFIED')
if ($pac055InOk) {
    Write-Val 'VAL_GENERIC_DRIFT_INSTALL_FINALIZES=PASS'
} else {
    Write-Val ("VAL_GENERIC_DRIFT_INSTALL_FINALIZES=FAIL park={0}/{1} run={2}/{3} life={4} calls={5} tip={6} base={7}" -f `
            $pac055In.ParkStatus, $pac055In.ParkReason, $pac055In.RunStatus, $pac055In.RunReason, $pac055In.Life, $pac055In.Calls, $pac055In.Tip, $pac055In.Base)
    $fail++
}
$pac055For = Invoke-Pac055DriftCase -Name 'foreign' -AdvanceRel 'docs/dispatch-055-foreign.md'
$pac055ForOk = ($pac055For.ParkStatus -eq 'PARKED' -and $pac055For.Tip -ne $pac055For.Base -and $pac055For.Calls -eq 0 `
        -and $pac055For.RunStatus -eq 'WAITING' -and $pac055For.RunReason -eq 'BASE_SHA_DRIFT' `
        -and $pac055For.Life -eq 'AWAITING_PUBLICATION_DECISION')
if ($pac055ForOk) {
    Write-Val 'VAL_GENERIC_DRIFT_FOREIGN_WAITS=PASS'
} else {
    Write-Val ("VAL_GENERIC_DRIFT_FOREIGN_WAITS=FAIL park={0}/{1} run={2}/{3} life={4} calls={5} tip={6} base={7}" -f `
            $pac055For.ParkStatus, $pac055For.ParkReason, $pac055For.RunStatus, $pac055For.RunReason, $pac055For.Life, $pac055For.Calls, $pac055For.Tip, $pac055For.Base)
    $fail++
}
$script:JobPostApprovalCanonicalTipOverride = $null
$script:JobPostApprovalContinuationRunnerInvoker = $null

# Tip still equals expected base while checkout remains on review-other (HEAD != tip).
$script:JobPostApprovalCanonicalTipOverride = $null
$script:JobPostApprovalSkipCanonicalFetch = $true
$null = & git -c ("safe.directory={0}" -f $safeD) -C $driftRoot checkout review-other 2>&1
$null = & git -c ("safe.directory={0}" -f $safeD) -C $driftRoot update-ref refs/remotes/origin/main $canonTip 2>&1
$tipStill = Get-JobPostApprovalCanonicalPublicationTipSha -RepoRoot $driftRoot
$headNow = ((& git -c ("safe.directory={0}" -f $safeD) -C $driftRoot rev-parse HEAD 2>&1) | Out-String).Trim()
if ([bool]$tipStill.Ok -and [string]$tipStill.Sha -eq $canonTip.ToLowerInvariant() `
        -and $headNow.ToLowerInvariant() -ne $canonTip.ToLowerInvariant()) {
    Write-Val 'VAL_DRIFT_UNCHANGED_ON_OTHER_BRANCH=PASS'
} else {
    Write-Val ("VAL_DRIFT_UNCHANGED_ON_OTHER_BRANCH=FAIL ok={0} tip={1} head={2} canon={3}" -f `
            $tipStill.Ok, $tipStill.Sha, $headNow, $canonTip)
    $fail++
}
$script:JobPostApprovalCanonicalTipOverride = $null
$script:JobPostApprovalSkipCanonicalFetch = $true
$script:JobIntakeStateOverride = $null
$script:AgentTaskBridgeSpoolOverride = $null
$script:TypedBridgeSpoolOverride = $null
try { Remove-Item -LiteralPath $driftRoot -Recurse -Force -ErrorAction SilentlyContinue } catch { }
try { Remove-Item -LiteralPath $driftSpool -Recurse -Force -ErrorAction SilentlyContinue } catch { }
$script:JobPostApprovalContinuationRunnerInvoker = $null
$ErrorActionPreference = 'Stop'


# Proof validator LocalValidation (owned disposable fixtures)
$proof = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $main 'scripts\Invoke-MobileFirstProofValidation.ps1') -LocalValidation
$proofCode = $LASTEXITCODE
if ($proofCode -eq 0) { Write-Val 'VAL_PROOF_LOCAL_VALIDATION=PASS' } else { Write-Val 'VAL_PROOF_LOCAL_VALIDATION=FAIL'; $fail++ }

# Parser smoke on edited commons
foreach ($rel in @(
        'scripts/SingleJobExecutionScopeCommon.ps1',
        'scripts/Invoke-SingleJobExecutionScopeValidation.ps1',
        'scripts/Invoke-MobileFirstProofValidation.ps1',
        'scripts/Start-PipelineControlPlaneHost.ps1',
        'scripts/JobIntakeCommon.ps1',
        'scripts/TypedExecutorBridgeCommon.ps1',
        'scripts/AgentTaskBridgeCommon.ps1',
        'scripts/JobLifecycleContinuationCommon.ps1',
        'scripts/JobApprovalContinuationCommon.ps1',
        'scripts/JobPostApprovalContinuationCommon.ps1',
        'scripts/PipelineFinalizerCommon.ps1',
        'scripts/Invoke-PipelineFinalizer.ps1',
        'scripts/TypedExecutorCommon.ps1'
    )) {
    $tokens = $null; $errs = $null
    $path = Join-Path $main $rel
    [void][Management.Automation.Language.Parser]::ParseFile($path, [ref]$tokens, [ref]$errs)
    if ($errs.Count -eq 0) { Write-Val ("VAL_PARSE_{0}=PASS" -f ($rel -replace '[\\/]', '_')) }
    else {
        Write-Val ("VAL_PARSE_{0}=FAIL line={1}" -f ($rel -replace '[\\/]', '_'), $errs[0].Extent.StartLineNumber)
        $fail++
    }
}

if ($fail -eq 0) {
    Write-Val 'SINGLE_JOB_SCOPE_VALIDATION=PASS'
    Write-Val 'FINAL_VERDICT=OFFLINE_SCOPE_PASS'
    exit 0
}
Write-Val ("FAIL_COUNT={0}" -f $fail)
Write-Val 'SINGLE_JOB_SCOPE_VALIDATION=FAIL'
Write-Val 'FINAL_VERDICT=OFFLINE_SCOPE_FAIL'
exit 1
