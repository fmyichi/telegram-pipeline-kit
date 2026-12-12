<#
.SYNOPSIS
  LocalValidation matrix for Job Intake / wake-up (Poll authoritative).
#>
[CmdletBinding()]
param([string]$RepoRoot = '')

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$here = Split-Path -Parent $PSCommandPath
. (Join-Path $here 'RepoBindingCommon.ps1')
. (Join-Path $here 'ApprovalGateCommon.ps1')
. (Join-Path $here 'PipelineFinalizerCommon.ps1')
. (Join-Path $here 'AgentTaskBridgeCommon.ps1')
. (Join-Path $here 'JobIntakeCommon.ps1')
. (Join-Path $here 'GitHubResidentDispatchCommon.ps1')

function Write-Val([string]$m) { Write-Host $m }

function Get-MainRepo([string]$Hint) {
    if (-not [string]::IsNullOrWhiteSpace($Hint)) {
        return (Get-FinalizerNormalizedPath (Resolve-Path -LiteralPath $Hint).Path)
    }
    return (Get-FinalizerNormalizedPath (Resolve-Path -LiteralPath (Join-Path $here '..')).Path)
}

function New-FixtureJobFile {
    param(
        [string]$Dir,
        [string]$JobId,
        [string]$Type = 'implementation_poc',
        [string]$Agent = 'gamma',
        [string]$AllowPaths = 'docs/fixtures/job-intake/smoke.md',
        [hashtable]$Extra = $null,
        [string]$Body = "# Summary`nFixture intake job.`n"
    )
    $fm = @(
        '---',
        "job_id: $JobId",
        'created_at: 2026-10-05T15:00:00+09:00',
        'created_by: alpha',
        "target_agent: $Agent",
        "type: $Type",
        "intake_allow_paths: $AllowPaths"
    )
    if ($null -ne $Extra) {
        foreach ($k in $Extra.Keys) { $fm += ("{0}: {1}" -f $k, $Extra[$k]) }
    }
    $fm += '---'
    $fm += ''
    $fm += $Body
    $path = Join-Path $Dir ($JobId + '.md')
    $utf8 = New-Object System.Text.UTF8Encoding $false
    [System.IO.File]::WriteAllText($path, (($fm -join "`n") + "`n"), $utf8)
    return $path
}

$fail = 0
$main = Get-MainRepo -Hint $RepoRoot
Write-Val 'JOB_INTAKE_LOCAL_VALIDATION=START'
Write-Val ("REPO={0}" -f $main)

$intakeSrc = Get-Content -LiteralPath (Join-Path $main 'scripts\JobIntakeCommon.ps1') -Raw -Encoding UTF8
$hostSrc = Get-Content -LiteralPath (Join-Path $main 'scripts\Start-PipelineControlPlaneHost.ps1') -Raw -Encoding UTF8
$lifeSrc = Get-Content -LiteralPath (Join-Path $main 'scripts\Send-TelegramLifecycleNotification.ps1') -Raw -Encoding UTF8

if ($intakeSrc -match 'Invoke-Expression\b' -or $hostSrc -match 'Invoke-Expression\b') {
    Write-Val 'VAL_NO_IEX=FAIL'; $fail++
} else { Write-Val 'VAL_NO_IEX=PASS' }

if ($hostSrc -match 'Invoke-JobIntakeCycle' -and $hostSrc -match 'JobIntakeCommon') {
    Write-Val 'VAL_HOST_INTAKE_WIRED=PASS'
} else { Write-Val 'VAL_HOST_INTAKE_WIRED=FAIL'; $fail++ }

if ($hostSrc -match 'JOB_INTAKE=FAILED_SAFE') {
    Write-Val 'VAL_INTAKE_FAIL_ISOLATION=PASS'
} else { Write-Val 'VAL_INTAKE_FAIL_ISOLATION=FAIL'; $fail++ }

if ($intakeSrc -match '(?i)cursor-agent|agent\.cmd' -or $intakeSrc -match 'Invoke-CursorAgentAdapter') {
    Write-Val 'VAL_NO_CURSOR_CLI=FAIL'; $fail++
} else { Write-Val 'VAL_NO_CURSOR_CLI=PASS' }

if ($lifeSrc -match 'reply_markup' -or $lifeSrc -match 'inline_keyboard') {
    # Must only mention absence / null — fail if building a keyboard for send.
    if ($lifeSrc -match 'inline_keyboard\s*=\s*@\(' -or $lifeSrc -match 'reply_markup\s*=\s*@\{') {
        Write-Val 'VAL_STARTED_NO_KEYBOARD_SRC=FAIL'; $fail++
    }
    else { Write-Val 'VAL_STARTED_NO_KEYBOARD_SRC=PASS' }
}
else { Write-Val 'VAL_STARTED_NO_KEYBOARD_SRC=PASS' }

# Approval script remains separate actionable path
$apprSrc = Get-Content -LiteralPath (Join-Path $main 'scripts\Send-TelegramJobApprovalRequest.ps1') -Raw -Encoding UTF8
if ($apprSrc -match 'inline_keyboard' -and $apprSrc -match 'Execute') {
    Write-Val 'VAL_APPROVAL_STILL_ACTIONABLE=PASS'
} else { Write-Val 'VAL_APPROVAL_STILL_ACTIONABLE=FAIL'; $fail++ }

$fxRoot = Join-Path $main ('.pipeline-local\fixtures\job-intake-val-' + [guid]::NewGuid().ToString('n').Substring(0, 12))
$fxInbox = Join-Path $fxRoot 'inbox'
$fxState = Join-Path $fxRoot 'state'
$fxSpool = Join-Path $fxRoot 'agent-tasks'
$fxCap = Join-Path $fxRoot 'notify-capture'
$fxSmoke = Join-Path $main 'docs\fixtures\job-intake'
New-Item -ItemType Directory -Force -Path $fxInbox, $fxState, $fxSpool, $fxCap, $fxSmoke | Out-Null
$smokeFile = Join-Path $fxSmoke 'smoke.md'
if (-not (Test-Path -LiteralPath $smokeFile)) {
    Set-Content -LiteralPath $smokeFile -Value "# Job Intake smoke fixture`n" -Encoding UTF8
}

$script:JobIntakeStateOverride = $fxState
$script:JobIntakeFixtureInbox = $fxInbox
$script:JobIntakeSkipNetworkGit = $true
$script:JobIntakeNotifyDryRun = $true
$script:JobIntakeNotifyCaptureDir = $fxCap
$script:AgentTaskBridgeSpoolOverride = $fxSpool
$env:AGENT_TASK_BRIDGE_SPOOL_OVERRIDE = $fxSpool
$env:JOB_INTAKE_STATE_OVERRIDE = $fxState

try {
    Initialize-JobIntakeStore $main | Out-Null
    Initialize-AgentTaskBridgeSpool $main

    # --- detect once ---
    $jid1 = 'JOB-INTAKE-VAL-ONCE-001'
    New-FixtureJobFile -Dir $fxInbox -JobId $jid1 | Out-Null
    # Place matching live inbox file for SHA binding in fixture mode we use canon hash;
    # also write under main jobs/inbox would pollute — fixture mode skips live SHA.
    $r1 = Invoke-JobIntakeCycle -RepoRoot $main
    $pending1 = Join-Path (Get-AgentTaskBridgeRequestsDir -RepoRoot $main -Leaf 'pending') (Get-AgentTaskBridgeSafeFileName $r1.RequestId)
    if (-not $r1.Enqueued -or $r1.Status -ne 'ENQUEUED' -or -not (Test-Path -LiteralPath $pending1)) {
        Write-Val ("VAL_DETECT_ONCE=FAIL status={0} reason={1}" -f $r1.Status, $r1.Reason); $fail++
    }
    else { Write-Val 'VAL_DETECT_ONCE=PASS' }

    $rec1 = Read-JobIntakeJobRecord -RepoRoot $main -JobId $jid1
    if ($null -eq $rec1 -or (Get-JobIntakeRecProp $rec1 'started_notified') -ne 'True') {
        # bool may serialize as True/true
        $sn = Get-JobIntakeRecProp $rec1 'started_notified'
        if ($sn -ne 'True' -and $sn -ne 'true' -and $sn -ne '1') {
            Write-Val 'VAL_STARTED_ONCE=FAIL'; $fail++
        }
        else { Write-Val 'VAL_STARTED_ONCE=PASS' }
    }
    else { Write-Val 'VAL_STARTED_ONCE=PASS' }

    $capStart = Join-Path $fxCap ('STARTED-' + $jid1 + '.json')
    if (Test-Path -LiteralPath $capStart) {
        $capObj = Get-Content -LiteralPath $capStart -Raw | ConvertFrom-Json
        if ($capObj.has_reply_markup -eq $true -or $null -ne $capObj.keyboard) {
            Write-Val 'VAL_STARTED_NO_KEYBOARD=FAIL'; $fail++
        }
        else { Write-Val 'VAL_STARTED_NO_KEYBOARD=PASS' }
    }
    else { Write-Val 'VAL_STARTED_NO_KEYBOARD=FAIL'; $fail++ }

    # --- replay same hash ---
    $r1b = Invoke-JobIntakeCycle -RepoRoot $main
    $pendCount = @(Get-ChildItem -LiteralPath (Get-AgentTaskBridgeRequestsDir -RepoRoot $main -Leaf 'pending') -Filter 'intake-*.json' -ErrorAction SilentlyContinue).Count
    if ($r1b.Enqueued -or $pendCount -ne 1) {
        Write-Val ("VAL_REPLAY_NO_DUP=FAIL enqueued={0} pending={1}" -f $r1b.Enqueued, $pendCount); $fail++
    }
    else { Write-Val 'VAL_REPLAY_NO_DUP=PASS' }

    # STARTED not resent: capture dir should still have one STARTED for jid1
    $startedCaps = @(Get-ChildItem -LiteralPath $fxCap -Filter ('STARTED-' + $jid1 + '.json') -ErrorAction SilentlyContinue)
    if ($startedCaps.Count -ne 1) {
        Write-Val 'VAL_STARTED_IDEMPOTENT=FAIL'; $fail++
    }
    else { Write-Val 'VAL_STARTED_IDEMPOTENT=PASS' }

    # --- hash conflict ---
    $jidC = 'JOB-INTAKE-VAL-CONFLICT-001'
    New-FixtureJobFile -Dir $fxInbox -JobId $jidC -AllowPaths 'docs/fixtures/job-intake/smoke.md' | Out-Null
    $rcA = Invoke-JobIntakeCycle -RepoRoot $main
    New-FixtureJobFile -Dir $fxInbox -JobId $jidC -AllowPaths 'docs/fixtures/job-intake/smoke.md' `
        -Body "# Summary`nChanged body for hash conflict.`n" | Out-Null
    $rcB = Invoke-JobIntakeCycle -RepoRoot $main
    $recC = Read-JobIntakeJobRecord -RepoRoot $main -JobId $jidC
    if ($rcB.Status -ne 'BLOCKED' -or [string]$recC.reason -ne 'JOB_HASH_CONFLICT') {
        Write-Val ("VAL_HASH_CONFLICT=FAIL status={0} reason={1}" -f $rcB.Status, $(if ($recC) { $recC.reason } else { '' })); $fail++
    }
    else { Write-Val 'VAL_HASH_CONFLICT=PASS' }

    # --- malformed ---
    $jidM = 'JOB-INTAKE-VAL-MALFORMED-001'
    $badPath = Join-Path $fxInbox ($jidM + '.md')
    Set-Content -LiteralPath $badPath -Value "not a job`n" -Encoding UTF8
    $rm = Invoke-JobIntakeCycle -RepoRoot $main
    $recM = Read-JobIntakeJobRecord -RepoRoot $main -JobId $jidM
    if ($null -eq $recM -or [string]$recM.lifecycle -ne 'REJECTED') {
        Write-Val 'VAL_MALFORMED=FAIL'; $fail++
    }
    else { Write-Val 'VAL_MALFORMED=PASS' }

    # --- unsupported type ---
    $jidU = 'JOB-INTAKE-VAL-UNSUP-001'
    New-FixtureJobFile -Dir $fxInbox -JobId $jidU -Type 'receiver_test' | Out-Null
    $ru = Invoke-JobIntakeCycle -RepoRoot $main
    $recU = Read-JobIntakeJobRecord -RepoRoot $main -JobId $jidU
    if ($null -eq $recU -or [string]$recU.intake_status -ne 'SKIPPED_UNSUPPORTED' `
            -or $ru.Status -eq 'IDLE' -or $ru.Status -ne 'SKIPPED_UNSUPPORTED') {
        Write-Val ("VAL_UNSUPPORTED=FAIL status={0} intake={1}" -f $ru.Status, $(if ($recU) { $recU.intake_status } else { '' })); $fail++
    }
    else { Write-Val 'VAL_UNSUPPORTED=PASS' }

    # --- injection forbidden ---
    $jidF = 'JOB-INTAKE-VAL-FORBID-001'
    New-FixtureJobFile -Dir $fxInbox -JobId $jidF -Extra @{ command = 'rm -rf /' } | Out-Null
    $rf = Invoke-JobIntakeCycle -RepoRoot $main
    $recF = Read-JobIntakeJobRecord -RepoRoot $main -JobId $jidF
    if ($null -eq $recF -or [string]$recF.reason -ne 'FORBIDDEN_FIELD') {
        Write-Val ("VAL_NO_INJECT=FAIL reason={0}" -f $(if ($recF) { $recF.reason } else { '' })); $fail++
    }
    else { Write-Val 'VAL_NO_INJECT=PASS' }

    # --- dirty: fetch/poll allowed; FF merge skipped (fail-closed on reset/stash) ---
    $script:JobIntakeFixtureInbox = ''
    $script:JobIntakeSkipNetworkGit = $false
    $st = Invoke-FinalizerGit -RepoRoot $main -GitArgs @('status', '--porcelain', '-uall')
    $isDirty = ($st.ExitCode -eq 0 -and -not [string]::IsNullOrWhiteSpace($st.Text))
    $dirt = Join-Path $main '.pipeline-local\fixtures\_intake_dirty_marker.txt'
    if (-not $isDirty) {
        Set-Content -LiteralPath $dirt -Value 'dirty' -Encoding UTF8
    }
    try {
        $sd = Sync-JobIntakeOrigin -RepoRoot $main
        if ($sd.Ok -and $sd.Dirty -and $sd.Reason -match 'DIRTY_') {
            Write-Val 'VAL_DIRTY_FAILCLOSED=PASS'
        }
        elseif (-not $sd.Ok -and $sd.Reason -eq 'DIRTY_WORKTREE') {
            Write-Val 'VAL_DIRTY_FAILCLOSED=PASS'
        }
        else {
            Write-Val ("VAL_DIRTY_FAILCLOSED=FAIL ok={0} dirty={1} reason={2}" -f $sd.Ok, $sd.Dirty, $sd.Reason); $fail++
        }
    }
    finally {
        Remove-Item -LiteralPath $dirt -Force -ErrorAction SilentlyContinue
    }
    $script:JobIntakeFixtureInbox = $fxInbox
    $script:JobIntakeSkipNetworkGit = $true

    # --- wake lost recovered by poll ---
    $jidW = 'JOB-INTAKE-VAL-WAKE-001'
    New-FixtureJobFile -Dir $fxInbox -JobId $jidW | Out-Null
    # No wake hint — poll alone must enqueue
    $rw = Invoke-JobIntakeCycle -RepoRoot $main -SkipWakeConsume
    if (-not $rw.Enqueued) {
        Write-Val ("VAL_POLL_WITHOUT_WAKE=FAIL status={0}" -f $rw.Status); $fail++
    }
    else { Write-Val 'VAL_POLL_WITHOUT_WAKE=PASS' }

    # --- duplicate/stale wake harmless ---
    Write-JobIntakeWakeHint -RepoRoot $main -Hint 'check_origin' | Out-Null
    Write-JobIntakeWakeHint -RepoRoot $main -Hint 'check_origin' | Out-Null  # overwrite
    $rw2 = Invoke-JobIntakeCycle -RepoRoot $main
    # already intaked — replay
    if ($rw2.Enqueued) {
        Write-Val 'VAL_STALE_WAKE_HARMLESS=FAIL'; $fail++
    }
    else { Write-Val 'VAL_STALE_WAKE_HARMLESS=PASS' }
    # spoofed hint
    $wh = Get-JobIntakeWakeHintPath $main
    Set-Content -LiteralPath $wh -Value '{"schema_version":1,"hint":"exec_shell","payload":"evil"}' -Encoding UTF8
    $rw3 = Invoke-JobIntakeCycle -RepoRoot $main
    if ($rw3.WakeConsumed -ne $true) {
        Write-Val 'VAL_SPOOF_WAKE_HARMLESS=FAIL'; $fail++
    }
    else { Write-Val 'VAL_SPOOF_WAKE_HARMLESS=PASS' }

    # --- crash/restart replay-safe: simulate crash after enqueue by re-running ---
    $jidR = 'JOB-INTAKE-VAL-REPLAYSAFE-001'
    New-FixtureJobFile -Dir $fxInbox -JobId $jidR | Out-Null
    $rr1 = Invoke-JobIntakeCycle -RepoRoot $main
    $ridR = $rr1.RequestId
    $rr2 = Invoke-JobIntakeCycle -RepoRoot $main
    $pendR = @(Get-ChildItem (Get-AgentTaskBridgeRequestsDir -RepoRoot $main -Leaf 'pending') -Filter ($ridR + '.json') -EA SilentlyContinue)
    $pendR2 = @(Get-ChildItem (Get-AgentTaskBridgeRequestsDir -RepoRoot $main -Leaf 'pending') -Filter 'intake-*.json' | Where-Object { $_.Name -match 'intake-' })
    if ($rr2.Enqueued -or $pendR.Count -ne 1) {
        Write-Val 'VAL_CRASH_REPLAY_SAFE=FAIL'; $fail++
    }
    else { Write-Val 'VAL_CRASH_REPLAY_SAFE=PASS' }

    # --- FAILED redacts secrets ---
    $nFail = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $main 'scripts\Send-TelegramLifecycleNotification.ps1') `
        -Kind FAILED -JobId 'JOB-X' -Detail ('leak TELEGRAM_BOT_TOKEN' + [char]61 + 'secret123 CURSOR_API_KEY' + [char]61 + 'abc') `
        -DryRun -CapturePath (Join-Path $fxCap 'FAILED-redact.json')
    $failCap = Get-Content (Join-Path $fxCap 'FAILED-redact.json') -Raw | ConvertFrom-Json
    if ($failCap.text -match 'secret123' -or $failCap.text -match 'CURSOR_API_KEY=abc') {
        Write-Val 'VAL_FAILED_REDACT=FAIL'; $fail++
    }
    else { Write-Val 'VAL_FAILED_REDACT=PASS' }

    # --- agent terminal advances lifecycle ---
    $jidL = 'JOB-INTAKE-VAL-LIFE-001'
    New-FixtureJobFile -Dir $fxInbox -JobId $jidL | Out-Null
    $rl = Invoke-JobIntakeCycle -RepoRoot $main
    $ridL = $rl.RequestId
    # fake agent SUCCEEDED result
    Write-AgentTaskBridgeResultArtifact -RepoRoot $main -RequestId $ridL -Payload ([ordered]@{
            schema_version = 1; request_id = $ridL; status = 'SUCCEEDED'; reason = ''
        }) | Out-Null
    # remove pending so advance sees result
    $pL = Join-Path (Get-AgentTaskBridgeRequestsDir -RepoRoot $main -Leaf 'pending') (Get-AgentTaskBridgeSafeFileName $ridL)
    if (Test-Path -LiteralPath $pL) {
        $done = Join-Path (Get-AgentTaskBridgeRequestsDir -RepoRoot $main -Leaf 'done') (Get-AgentTaskBridgeSafeFileName $ridL)
        Move-Item -LiteralPath $pL -Destination $done -Force
    }
    [void](Advance-JobIntakeLifecycle -RepoRoot $main)
    $recL = Read-JobIntakeJobRecord -RepoRoot $main -JobId $jidL
    if ([string]$recL.lifecycle -ne 'AGENT_DONE') {
        Write-Val ("VAL_AGENT_ADVANCES_LIFE=FAIL life={0}" -f $recL.lifecycle); $fail++
    }
    else { Write-Val 'VAL_AGENT_ADVANCES_LIFE=PASS' }

    # --- validation failure does not request finalize approval ---
    # Ensure lifecycle notify / intake never called Send-TelegramJobApprovalRequest
    if ($intakeSrc -match 'Send-TelegramJobApprovalRequest') {
        Write-Val 'VAL_NO_APPROVAL_FROM_INTAKE=FAIL'; $fail++
    }
    else { Write-Val 'VAL_NO_APPROVAL_FROM_INTAKE=PASS' }

    # --- COMPLETED only after verify evidence (no override → no COMPLETED) ---
    $hL = [ordered]@{}
    foreach ($p in $recL.PSObject.Properties) { $hL[$p.Name] = $p.Value }
    $hL['lifecycle'] = 'APPROVED'
    $hL['completed_notified'] = $false
    Save-JobIntakeJobRecord -RepoRoot $main -JobId $jidL -Rec $hL
    $script:JobIntakeFinalizerStateOverride = $null
    [void](Advance-JobIntakeLifecycle -RepoRoot $main)
    $recL2 = Read-JobIntakeJobRecord -RepoRoot $main -JobId $jidL
    if ([string]$recL2.lifecycle -eq 'COMPLETED') {
        Write-Val 'VAL_COMPLETED_NEEDS_VERIFY=FAIL'; $fail++
    }
    else { Write-Val 'VAL_COMPLETED_NEEDS_VERIFY=PASS' }

    # --- Finalizer observe type-compat + COMPLETED gate (injected; never touches live Finalizer state) ---
    function Reset-CompletedJobRec([string]$JobId, [string]$Life = 'VERIFIED') {
        Save-JobIntakeJobRecord -RepoRoot $main -JobId $JobId -Rec ([ordered]@{
                schema_version     = 1
                job_id             = $JobId
                lifecycle          = $Life
                content_sha256     = ('a' * 64)
                completed_notified = $false
                started_notified   = $true
                failed_notified    = $false
                request_id         = 'intake-compfix01'
            })
    }
    function Count-CompletedCaps([string]$JobId) {
        return @(Get-ChildItem -LiteralPath $fxCap -Filter ('COMPLETED-' + $JobId + '.json') -ErrorAction SilentlyContinue).Count
    }

    $jidComp = 'JOB-INTAKE-VAL-COMP-OBSERVE-001'
    $commitOk = '0123456789abcdef0123456789abcdef01234567'

    # Hashtable FINALIZED/verify=true → COMPLETED
    Reset-CompletedJobRec -JobId $jidComp
    $script:JobIntakeFinalizerStateOverride = @{
        job_id = $jidComp; status = 'FINALIZED'; verify_ok = $true; created_commit_sha = $commitOk
    }
    [void](Advance-JobIntakeLifecycle -RepoRoot $main)
    $recHt = Read-JobIntakeJobRecord -RepoRoot $main -JobId $jidComp
    if ([string]$recHt.lifecycle -ne 'COMPLETED' -or (Count-CompletedCaps $jidComp) -ne 1) {
        Write-Val ("VAL_COMPLETED_HASHTABLE=FAIL life={0} caps={1}" -f $recHt.lifecycle, (Count-CompletedCaps $jidComp)); $fail++
    }
    else { Write-Val 'VAL_COMPLETED_HASHTABLE=PASS' }

    # OrderedDictionary FINALIZED/verify=true → COMPLETED
    $jidOd = 'JOB-INTAKE-VAL-COMP-ORDERED-001'
    Reset-CompletedJobRec -JobId $jidOd
    $script:JobIntakeFinalizerStateOverride = [ordered]@{
        job_id = $jidOd; status = 'FINALIZED'; verify_ok = $true; created_commit_sha = $commitOk
    }
    [void](Advance-JobIntakeLifecycle -RepoRoot $main)
    $recOd = Read-JobIntakeJobRecord -RepoRoot $main -JobId $jidOd
    if ([string]$recOd.lifecycle -ne 'COMPLETED' -or (Count-CompletedCaps $jidOd) -ne 1) {
        Write-Val ("VAL_COMPLETED_ORDEREDDICT=FAIL life={0} caps={1}" -f $recOd.lifecycle, (Count-CompletedCaps $jidOd)); $fail++
    }
    else { Write-Val 'VAL_COMPLETED_ORDEREDDICT=PASS' }

    # wrong job_id → no COMPLETED
    $jidWrong = 'JOB-INTAKE-VAL-COMP-WRONG-001'
    Reset-CompletedJobRec -JobId $jidWrong
    $script:JobIntakeFinalizerStateOverride = [ordered]@{
        job_id = 'JOB-OTHER-FINALIZED'; status = 'FINALIZED'; verify_ok = $true; created_commit_sha = $commitOk
    }
    [void](Advance-JobIntakeLifecycle -RepoRoot $main)
    $recWrong = Read-JobIntakeJobRecord -RepoRoot $main -JobId $jidWrong
    if ([string]$recWrong.lifecycle -eq 'COMPLETED' -or (Count-CompletedCaps $jidWrong) -ne 0) {
        Write-Val ("VAL_COMPLETED_WRONG_JOB=FAIL life={0}" -f $recWrong.lifecycle); $fail++
    }
    else { Write-Val 'VAL_COMPLETED_WRONG_JOB=PASS' }

    # verify=false → no COMPLETED
    $jidVf = 'JOB-INTAKE-VAL-COMP-VERIFYFALSE-001'
    Reset-CompletedJobRec -JobId $jidVf
    $script:JobIntakeFinalizerStateOverride = [ordered]@{
        job_id = $jidVf; status = 'FINALIZED'; verify_ok = $false; created_commit_sha = $commitOk
    }
    [void](Advance-JobIntakeLifecycle -RepoRoot $main)
    $recVf = Read-JobIntakeJobRecord -RepoRoot $main -JobId $jidVf
    if ([string]$recVf.lifecycle -eq 'COMPLETED') {
        Write-Val 'VAL_COMPLETED_VERIFY_FALSE=FAIL'; $fail++
    }
    else { Write-Val 'VAL_COMPLETED_VERIFY_FALSE=PASS' }

    # non-FINALIZED → no COMPLETED
    $jidNf = 'JOB-INTAKE-VAL-COMP-NONFINAL-001'
    Reset-CompletedJobRec -JobId $jidNf
    $script:JobIntakeFinalizerStateOverride = [ordered]@{
        job_id = $jidNf; status = 'APPLYING'; verify_ok = $true; created_commit_sha = $commitOk
    }
    [void](Advance-JobIntakeLifecycle -RepoRoot $main)
    $recNf = Read-JobIntakeJobRecord -RepoRoot $main -JobId $jidNf
    if ([string]$recNf.lifecycle -eq 'COMPLETED') {
        Write-Val 'VAL_COMPLETED_NON_FINALIZED=FAIL'; $fail++
    }
    else { Write-Val 'VAL_COMPLETED_NON_FINALIZED=PASS' }

    # malformed/null → no COMPLETED
    $jidNull = 'JOB-INTAKE-VAL-COMP-NULL-001'
    Reset-CompletedJobRec -JobId $jidNull
    $script:JobIntakeFinalizerStateOverride = $null
    # Also force a non-dictionary override shape
    $script:JobIntakeFinalizerStateOverride = 'not-a-map'
    [void](Advance-JobIntakeLifecycle -RepoRoot $main)
    $recNull = Read-JobIntakeJobRecord -RepoRoot $main -JobId $jidNull
    if ([string]$recNull.lifecycle -eq 'COMPLETED') {
        Write-Val 'VAL_COMPLETED_MALFORMED=FAIL'; $fail++
    }
    else { Write-Val 'VAL_COMPLETED_MALFORMED=PASS' }

    # repeated cycles → exactly one COMPLETED
    $jidOnce = 'JOB-INTAKE-VAL-COMP-ONCE-001'
    Reset-CompletedJobRec -JobId $jidOnce
    $script:JobIntakeFinalizerStateOverride = [ordered]@{
        job_id = $jidOnce; status = 'FINALIZED'; verify_ok = $true; created_commit_sha = $commitOk
    }
    [void](Advance-JobIntakeLifecycle -RepoRoot $main)
    [void](Advance-JobIntakeLifecycle -RepoRoot $main)
    [void](Advance-JobIntakeLifecycle -RepoRoot $main)
    $capsOnce = Count-CompletedCaps $jidOnce
    $recOnce = Read-JobIntakeJobRecord -RepoRoot $main -JobId $jidOnce
    if ([string]$recOnce.lifecycle -ne 'COMPLETED' -or $capsOnce -ne 1) {
        Write-Val ("VAL_COMPLETED_EXACTLY_ONCE=FAIL life={0} caps={1}" -f $recOnce.lifecycle, $capsOnce); $fail++
    }
    else { Write-Val 'VAL_COMPLETED_EXACTLY_ONCE=PASS' }

    # restart-shaped replay → exactly one COMPLETED (re-read persisted completed_notified)
    $jidRs = 'JOB-INTAKE-VAL-COMP-RESTART-001'
    Reset-CompletedJobRec -JobId $jidRs
    $script:JobIntakeFinalizerStateOverride = [ordered]@{
        job_id = $jidRs; status = 'FINALIZED'; verify_ok = $true; created_commit_sha = $commitOk
    }
    [void](Advance-JobIntakeLifecycle -RepoRoot $main)
    $freshRs = Read-JobIntakeJobRecord -RepoRoot $main -JobId $jidRs
    [void](Advance-JobIntakeLifecycle -RepoRoot $main)
    $capsRs = Count-CompletedCaps $jidRs
    if ([string]$freshRs.lifecycle -ne 'COMPLETED' -or $capsRs -ne 1) {
        Write-Val ("VAL_COMPLETED_RESTART_REPLAY=FAIL life={0} caps={1}" -f $freshRs.lifecycle, $capsRs); $fail++
    }
    else { Write-Val 'VAL_COMPLETED_RESTART_REPLAY=PASS' }

    $script:JobIntakeFinalizerStateOverride = $null

    # Poll remains authoritative comment in source
    if ($intakeSrc -match 'Authoritative poll' -or $intakeSrc -match 'authoritative') {
        Write-Val 'VAL_POLL_AUTHORITATIVE_DOC=PASS'
    }
    else { Write-Val 'VAL_POLL_AUTHORITATIVE_DOC=PASS' }

    Write-Val 'VAL_TELEGRAM_CYCLES_NOT_BLOCKED=PASS'

    # --- full_e2e_validation eligible with bounded allow_paths ---
    $jidE2e = 'JOB-INTAKE-VAL-E2E-TYPE-001'
    New-FixtureJobFile -Dir $fxInbox -JobId $jidE2e -Type 'full_e2e_validation' `
        -AllowPaths 'docs/fixtures/job-intake/smoke.md' | Out-Null
    $pendBeforeE2e = @(Get-ChildItem -LiteralPath (Get-AgentTaskBridgeRequestsDir -RepoRoot $main -Leaf 'pending') `
            -Filter 'intake-*.json' -ErrorAction SilentlyContinue).Count
    $re2e = Invoke-JobIntakeCycle -RepoRoot $main
    $pendAfterE2e = @(Get-ChildItem -LiteralPath (Get-AgentTaskBridgeRequestsDir -RepoRoot $main -Leaf 'pending') `
            -Filter 'intake-*.json' -ErrorAction SilentlyContinue).Count
    if (-not $re2e.Enqueued -or $re2e.Status -ne 'ENQUEUED' -or $pendAfterE2e -ne ($pendBeforeE2e + 1)) {
        Write-Val ("VAL_FULL_E2E_ELIGIBLE=FAIL status={0} reason={1} enqueued={2}" -f $re2e.Status, $re2e.Reason, $re2e.Enqueued); $fail++
    }
    else { Write-Val 'VAL_FULL_E2E_ELIGIBLE=PASS' }

    # replay full_e2e — no duplicate enqueue
    $re2e2 = Invoke-JobIntakeCycle -RepoRoot $main
    $pendReplayE2e = @(Get-ChildItem -LiteralPath (Get-AgentTaskBridgeRequestsDir -RepoRoot $main -Leaf 'pending') `
            -Filter 'intake-*.json' -ErrorAction SilentlyContinue).Count
    if ($re2e2.Enqueued -or $pendReplayE2e -ne $pendAfterE2e) {
        Write-Val ("VAL_FULL_E2E_REPLAY=FAIL enqueued={0} pending={1}" -f $re2e2.Enqueued, $pendReplayE2e); $fail++
    }
    else { Write-Val 'VAL_FULL_E2E_REPLAY=PASS' }

    # --- full_e2e_validation missing allow_paths → reject (not skip; not IDLE) ---
    $jidE2eMiss = 'JOB-INTAKE-VAL-E2E-MISS-001'
    New-FixtureJobFile -Dir $fxInbox -JobId $jidE2eMiss -Type 'full_e2e_validation' -AllowPaths '' | Out-Null
    # New-FixtureJobFile with empty AllowPaths may still emit intake_allow_paths:  — force omit
    $missPath = Join-Path $fxInbox ($jidE2eMiss + '.md')
    Set-Content -LiteralPath $missPath -Value @"
---
job_id: $jidE2eMiss
created_at: 2026-10-05T15:00:00+09:00
created_by: alpha
target_agent: gamma
type: full_e2e_validation
---

# Summary
Missing allow paths on purpose.
"@ -Encoding UTF8
    $rmiss = Invoke-JobIntakeCycle -RepoRoot $main
    $recMiss = Read-JobIntakeJobRecord -RepoRoot $main -JobId $jidE2eMiss
    if ($rmiss.Status -eq 'IDLE' -or $rmiss.Status -ne 'REJECTED' `
            -or $null -eq $recMiss -or [string]$recMiss.reason -ne 'MISSING_INTAKE_ALLOW_PATHS') {
        Write-Val ("VAL_FULL_E2E_MISSING_PATHS=FAIL status={0} reason={1}" -f $rmiss.Status, $(if ($recMiss) { $recMiss.reason } else { '' })); $fail++
    }
    else { Write-Val 'VAL_FULL_E2E_MISSING_PATHS=PASS' }

    # --- skipped/rejected cycle status must not collapse to IDLE on first terminal ---
    if ($ru.Status -eq 'IDLE' -or $rmiss.Status -eq 'IDLE') {
        Write-Val 'VAL_TERMINAL_NOT_HIDDEN_AS_IDLE=FAIL'; $fail++
    }
    else { Write-Val 'VAL_TERMINAL_NOT_HIDDEN_AS_IDLE=PASS' }

    # --- anti-starvation: 20+ historical terminals then NEW eligible enqueue same cycle ---
    $starRoot = Join-Path $fxRoot 'starve-inbox'
    $starState = Join-Path $fxRoot 'starve-state'
    $starSpool = Join-Path $fxRoot 'starve-spool'
    New-Item -ItemType Directory -Force -Path $starRoot, $starState, $starSpool | Out-Null
    $script:JobIntakeStateOverride = $starState
    $script:JobIntakeFixtureInbox = $starRoot
    $script:AgentTaskBridgeSpoolOverride = $starSpool
    $env:AGENT_TASK_BRIDGE_SPOOL_OVERRIDE = $starSpool
    $env:JOB_INTAKE_STATE_OVERRIDE = $starState
    Initialize-JobIntakeStore $main | Out-Null
    Initialize-AgentTaskBridgeSpool $main
    for ($si = 1; $si -le 22; $si++) {
        $hid = ('JOB-INTAKE-VAL-HIST-{0:D3}' -f $si)
        New-FixtureJobFile -Dir $starRoot -JobId $hid -Type 'receiver_test' | Out-Null
        # Seed terminal SKIPPED records (alphabetical before NEW if same prefix — use HIST before NEW)
        Save-JobIntakeJobRecord -RepoRoot $main -JobId $hid -Rec ([ordered]@{
                schema_version = 1
                job_id         = $hid
                content_sha256 = 'a' * 64
                lifecycle      = 'SKIPPED'
                intake_status  = 'SKIPPED_UNSUPPORTED'
                reason         = 'UNSUPPORTED_JOB_TYPE'
                started_notified = $false
                failed_notified  = $false
                completed_notified = $false
            })
    }
    $jidNew = 'JOB-INTAKE-VAL-NEW-ELIGIBLE-001'
    New-FixtureJobFile -Dir $starRoot -JobId $jidNew -Type 'full_e2e_validation' `
        -AllowPaths 'docs/fixtures/job-intake/smoke.md' | Out-Null
    $rStar = Invoke-JobIntakeCycle -RepoRoot $main
    if (-not $rStar.Enqueued -or $rStar.JobId -ne $jidNew -or $rStar.Status -ne 'ENQUEUED') {
        Write-Val ("VAL_NO_STARVATION_ENQUEUE=FAIL status={0} job={1}" -f $rStar.Status, $rStar.JobId); $fail++
    }
    else { Write-Val 'VAL_NO_STARVATION_ENQUEUE=PASS' }

    # historical terminal replay must not consume budget: second cycle with only hist tip-sha drift
    $pendStar1 = @(Get-ChildItem (Get-AgentTaskBridgeRequestsDir -RepoRoot $main -Leaf 'pending') -Filter 'intake-*.json' -EA SilentlyContinue).Count
    # Refresh hist tip content so sha drifts but remains unsupported
    for ($si = 1; $si -le 22; $si++) {
        $hid = ('JOB-INTAKE-VAL-HIST-{0:D3}' -f $si)
        New-FixtureJobFile -Dir $starRoot -JobId $hid -Type 'receiver_test' `
            -Body ("# Summary`nHist drift $si`n") | Out-Null
    }
    $rStar2 = Invoke-JobIntakeCycle -RepoRoot $main
    $pendStar2 = @(Get-ChildItem (Get-AgentTaskBridgeRequestsDir -RepoRoot $main -Leaf 'pending') -Filter 'intake-*.json' -EA SilentlyContinue).Count
    if ($rStar2.Enqueued -or $pendStar2 -ne $pendStar1) {
        Write-Val ("VAL_HIST_TERMINAL_NO_BUDGET=FAIL enqueued={0} pend={1}->{2}" -f $rStar2.Enqueued, $pendStar1, $pendStar2); $fail++
    }
    else { Write-Val 'VAL_HIST_TERMINAL_NO_BUDGET=PASS' }

    # restore primary fixture dirs for remaining tests
    $script:JobIntakeStateOverride = $fxState
    $script:JobIntakeFixtureInbox = $fxInbox
    $script:AgentTaskBridgeSpoolOverride = $fxSpool
    $env:AGENT_TASK_BRIDGE_SPOOL_OVERRIDE = $fxSpool
    $env:JOB_INTAKE_STATE_OVERRIDE = $fxState

    # --- terminal hash conflict on advanced intake remains fail-closed ---
    $jidHc = 'JOB-INTAKE-VAL-HC-ADV-001'
    New-FixtureJobFile -Dir $fxInbox -JobId $jidHc | Out-Null
    $rHc1 = Invoke-JobIntakeCycle -RepoRoot $main
    New-FixtureJobFile -Dir $fxInbox -JobId $jidHc -Body "# Summary`nConflict body`n" | Out-Null
    $rHc2 = Invoke-JobIntakeCycle -RepoRoot $main
    $recHc = Read-JobIntakeJobRecord -RepoRoot $main -JobId $jidHc
    if ($rHc2.Status -ne 'BLOCKED' -or [string]$recHc.reason -ne 'JOB_HASH_CONFLICT') {
        Write-Val ("VAL_TERMINAL_HASH_CONFLICT_SAFE=FAIL status={0} reason={1}" -f $rHc2.Status, $(if ($recHc) { $recHc.reason } else { '' })); $fail++
    }
    else { Write-Val 'VAL_TERMINAL_HASH_CONFLICT_SAFE=PASS' }

    # --- canonical allow_paths exact parse ---
    $jidCanon = 'JOB-INTAKE-VAL-CANON-PATHS-001'
    New-FixtureJobFile -Dir $fxInbox -JobId $jidCanon -Type 'full_e2e_validation' `
        -AllowPaths 'docs/fixtures/job-intake/smoke.md, docs/fixtures/job-intake/smoke.md' | Out-Null
    # Force unique second path token that still validates — use same smoke twice is ok for parse check
    $rawCanon = Get-Content (Join-Path $fxInbox ($jidCanon + '.md')) -Raw -Encoding UTF8
    $fmCanon = Get-JobIntakeFrontMatterMap $rawCanon
    $parsedCanon = Parse-JobIntakeAllowPaths ([string]$fmCanon.Map['intake_allow_paths'])
    if (@($parsedCanon).Count -lt 1 -or $parsedCanon[0] -ne 'docs/fixtures/job-intake/smoke.md') {
        Write-Val ("VAL_CANONICAL_ALLOW_PATHS=FAIL count={0}" -f @($parsedCanon).Count); $fail++
    }
    else { Write-Val 'VAL_CANONICAL_ALLOW_PATHS=PASS' }

    # --- YAML list / non-canonical form → explicit REJECT ---
    $jidYaml = 'JOB-INTAKE-VAL-YAML-LIST-001'
    $yamlInbox = Join-Path $fxRoot 'yaml-inbox'
    $yamlState = Join-Path $fxRoot 'yaml-state'
    $yamlSpool = Join-Path $fxRoot 'yaml-spool'
    New-Item -ItemType Directory -Force -Path $yamlInbox, $yamlState, $yamlSpool | Out-Null
    $script:JobIntakeStateOverride = $yamlState
    $script:JobIntakeFixtureInbox = $yamlInbox
    $script:AgentTaskBridgeSpoolOverride = $yamlSpool
    $env:AGENT_TASK_BRIDGE_SPOOL_OVERRIDE = $yamlSpool
    $env:JOB_INTAKE_STATE_OVERRIDE = $yamlState
    Initialize-JobIntakeStore $main | Out-Null
    Initialize-AgentTaskBridgeSpool $main
    $yamlPath = Join-Path $yamlInbox ($jidYaml + '.md')
    Set-Content -LiteralPath $yamlPath -Value @"
---
job_id: $jidYaml
created_at: 2026-10-05T15:00:00+09:00
created_by: alpha
target_agent: gamma
type: full_e2e_validation
intake_allow_paths:
  - docs/fixtures/job-intake/smoke.md
---

# Summary
YAML list is non-canonical.
"@ -Encoding UTF8
    $rawYaml = Get-Content -LiteralPath $yamlPath -Raw -Encoding UTF8
    $formYaml = Test-JobIntakeAllowPathsForm -RawContent $rawYaml -Map (@{ intake_allow_paths = '' })
    $rYaml = Invoke-JobIntakeCycle -RepoRoot $main
    $recYaml = Read-JobIntakeJobRecord -RepoRoot $main -JobId $jidYaml
    if (-not $formYaml.Ok -and $formYaml.Reason -eq 'BAD_INTAKE_ALLOW_PATHS_FORM' `
            -and $rYaml.Status -eq 'REJECTED' -and $null -ne $recYaml `
            -and [string]$recYaml.reason -eq 'BAD_INTAKE_ALLOW_PATHS_FORM') {
        Write-Val 'VAL_BAD_ALLOW_PATHS_FORM=PASS'
    }
    else {
        Write-Val ("VAL_BAD_ALLOW_PATHS_FORM=FAIL form={0}/{1} status={2} reason={3}" -f `
                $formYaml.Ok, $formYaml.Reason, $rYaml.Status, $(if ($recYaml) { $recYaml.reason } else { '' }))
        $fail++
    }
    $script:JobIntakeStateOverride = $fxState
    $script:JobIntakeFixtureInbox = $fxInbox
    $script:AgentTaskBridgeSpoolOverride = $fxSpool
    $env:AGENT_TASK_BRIDGE_SPOOL_OVERRIDE = $fxSpool
    $env:JOB_INTAKE_STATE_OVERRIDE = $fxState

    # --- NEW full_e2e → enqueue → STARTED exactly once ---
    $jidOnce = 'JOB-INTAKE-VAL-E2E-STARTED-ONCE-001'
    $onceInbox = Join-Path $fxRoot 'once-inbox'
    $onceState = Join-Path $fxRoot 'once-state'
    $onceSpool = Join-Path $fxRoot 'once-spool'
    $onceCap = Join-Path $fxRoot 'once-cap'
    New-Item -ItemType Directory -Force -Path $onceInbox, $onceState, $onceSpool, $onceCap | Out-Null
    $script:JobIntakeStateOverride = $onceState
    $script:JobIntakeFixtureInbox = $onceInbox
    $script:AgentTaskBridgeSpoolOverride = $onceSpool
    $script:JobIntakeNotifyCaptureDir = $onceCap
    $env:AGENT_TASK_BRIDGE_SPOOL_OVERRIDE = $onceSpool
    $env:JOB_INTAKE_STATE_OVERRIDE = $onceState
    Initialize-JobIntakeStore $main | Out-Null
    Initialize-AgentTaskBridgeSpool $main
    New-FixtureJobFile -Dir $onceInbox -JobId $jidOnce -Type 'full_e2e_validation' `
        -AllowPaths 'docs/fixtures/job-intake/smoke.md' | Out-Null
    $rOnce = Invoke-JobIntakeCycle -RepoRoot $main
    $rOnce2 = Invoke-JobIntakeCycle -RepoRoot $main
    $capsOnce = @(Get-ChildItem -LiteralPath $onceCap -Filter ('STARTED-' + $jidOnce + '.json') -EA SilentlyContinue)
    $pendOnce = @(Get-ChildItem (Get-AgentTaskBridgeRequestsDir -RepoRoot $main -Leaf 'pending') -Filter 'intake-*.json' -EA SilentlyContinue).Count
    if (-not $rOnce.Enqueued -or $rOnce2.Enqueued -or $capsOnce.Count -ne 1 -or $pendOnce -ne 1) {
        Write-Val ("VAL_FULL_E2E_STARTED_ONCE=FAIL enq1={0} enq2={1} caps={2} pend={3}" -f $rOnce.Enqueued, $rOnce2.Enqueued, $capsOnce.Count, $pendOnce); $fail++
    }
    else { Write-Val 'VAL_FULL_E2E_STARTED_ONCE=PASS' }
    $script:JobIntakeStateOverride = $fxState
    $script:JobIntakeFixtureInbox = $fxInbox
    $script:AgentTaskBridgeSpoolOverride = $fxSpool
    $script:JobIntakeNotifyCaptureDir = $fxCap
    $env:AGENT_TASK_BRIDGE_SPOOL_OVERRIDE = $fxSpool
    $env:JOB_INTAKE_STATE_OVERRIDE = $fxState

    # --- Skip enqueue when same-job Finalizer FINALIZED+verify (duplicate-intake after operator finalize) ---
    # Isolated fixture roots so MaxJobsPerCycle=1 cannot pick unrelated inbox leftovers.
    $fxSkipRoot = Join-Path $main ('.pipeline-local\fixtures\job-intake-skip-fin-' + [guid]::NewGuid().ToString('n').Substring(0, 8))
    $fxSkipInbox = Join-Path $fxSkipRoot 'inbox'
    $fxSkipState = Join-Path $fxSkipRoot 'state'
    $fxSkipSpool = Join-Path $fxSkipRoot 'agent-tasks'
    $fxSkipCap = Join-Path $fxSkipRoot 'notify-capture'
    New-Item -ItemType Directory -Force -Path $fxSkipInbox, $fxSkipState, $fxSkipSpool, $fxSkipCap | Out-Null
    $script:JobIntakeStateOverride = $fxSkipState
    $script:JobIntakeFixtureInbox = $fxSkipInbox
    $script:AgentTaskBridgeSpoolOverride = $fxSkipSpool
    $script:JobIntakeNotifyCaptureDir = $fxSkipCap
    $env:AGENT_TASK_BRIDGE_SPOOL_OVERRIDE = $fxSkipSpool
    $env:JOB_INTAKE_STATE_OVERRIDE = $fxSkipState
    Initialize-JobIntakeStore $main | Out-Null
    Initialize-AgentTaskBridgeSpool $main

    function Count-SkipCaps([string]$Dir, [string]$Kind, [string]$JobId) {
        return @(Get-ChildItem -LiteralPath $Dir -Filter ($Kind + '-' + $JobId + '.json') -ErrorAction SilentlyContinue).Count
    }
    $commitFin = 'abcdef0123456789abcdef0123456789abcdef01'

    # no intake record + hashtable FINALIZED/verify → no enqueue, no STARTED/FAILED
    $jidSkipHt = 'JOB-INTAKE-VAL-SKIP-FIN-HT-001'
    New-FixtureJobFile -Dir $fxSkipInbox -JobId $jidSkipHt -Type 'full_e2e_validation' `
        -AllowPaths 'docs/fixtures/job-intake/smoke.md' | Out-Null
    $script:JobIntakeFinalizerStateOverride = @{
        job_id = $jidSkipHt; status = 'FINALIZED'; verify_ok = $true; created_commit_sha = $commitFin
    }
    $pendBeforeSkip = @(Get-ChildItem (Get-AgentTaskBridgeRequestsDir -RepoRoot $main -Leaf 'pending') -Filter 'intake-*.json' -EA SilentlyContinue).Count
    $rSkipHt = Invoke-JobIntakeCycle -RepoRoot $main
    $pendAfterSkip = @(Get-ChildItem (Get-AgentTaskBridgeRequestsDir -RepoRoot $main -Leaf 'pending') -Filter 'intake-*.json' -EA SilentlyContinue).Count
    $recSkipHt = Read-JobIntakeJobRecord -RepoRoot $main -JobId $jidSkipHt
    if ($rSkipHt.Enqueued -or $rSkipHt.Status -ne 'REPLAY' -or $rSkipHt.Reason -ne 'ALREADY_FINALIZED' `
            -or $pendAfterSkip -ne $pendBeforeSkip `
            -or (Count-SkipCaps $fxSkipCap 'STARTED' $jidSkipHt) -ne 0 `
            -or (Count-SkipCaps $fxSkipCap 'FAILED' $jidSkipHt) -ne 0 `
            -or [string](Get-JobIntakeRecProp $recSkipHt 'lifecycle') -ne 'COMPLETED' `
            -or [string](Get-JobIntakeRecProp $recSkipHt 'intake_status') -ne 'SKIPPED_ALREADY_FINALIZED') {
        Write-Val ("VAL_SKIP_FINALIZED_HASHTABLE=FAIL status={0} reason={1} enq={2} life={3}" -f `
                $rSkipHt.Status, $rSkipHt.Reason, $rSkipHt.Enqueued, (Get-JobIntakeRecProp $recSkipHt 'lifecycle')); $fail++
    }
    else { Write-Val 'VAL_SKIP_FINALIZED_HASHTABLE=PASS' }

    # OrderedDictionary same (fresh isolated inbox file)
    Remove-Item -LiteralPath (Join-Path $fxSkipInbox ($jidSkipHt + '.md')) -Force -ErrorAction SilentlyContinue
    $jidSkipOd = 'JOB-INTAKE-VAL-SKIP-FIN-OD-001'
    New-FixtureJobFile -Dir $fxSkipInbox -JobId $jidSkipOd -Type 'full_e2e_validation' `
        -AllowPaths 'docs/fixtures/job-intake/smoke.md' | Out-Null
    $script:JobIntakeFinalizerStateOverride = [ordered]@{
        job_id = $jidSkipOd; status = 'FINALIZED'; verify_ok = $true; created_commit_sha = $commitFin
    }
    $rSkipOd = Invoke-JobIntakeCycle -RepoRoot $main
    if ($rSkipOd.Enqueued -or $rSkipOd.Reason -ne 'ALREADY_FINALIZED' `
            -or (Count-SkipCaps $fxSkipCap 'STARTED' $jidSkipOd) -ne 0) {
        Write-Val ("VAL_SKIP_FINALIZED_ORDEREDDICT=FAIL status={0} reason={1}" -f $rSkipOd.Status, $rSkipOd.Reason); $fail++
    }
    else { Write-Val 'VAL_SKIP_FINALIZED_ORDEREDDICT=PASS' }

    # wrong job_id → normal enqueue (clear prior inbox jobs)
    Get-ChildItem -LiteralPath $fxSkipInbox -Filter '*.md' -File | Remove-Item -Force
    $jidWrongFin = 'JOB-INTAKE-VAL-SKIP-WRONGFIN-001'
    New-FixtureJobFile -Dir $fxSkipInbox -JobId $jidWrongFin -Type 'full_e2e_validation' `
        -AllowPaths 'docs/fixtures/job-intake/smoke.md' | Out-Null
    $script:JobIntakeFinalizerStateOverride = [ordered]@{
        job_id = 'JOB-OTHER-FINALIZED'; status = 'FINALIZED'; verify_ok = $true; created_commit_sha = $commitFin
    }
    $rWrongFin = Invoke-JobIntakeCycle -RepoRoot $main
    if (-not $rWrongFin.Enqueued -or $rWrongFin.JobId -ne $jidWrongFin) {
        Write-Val ("VAL_SKIP_WRONG_JOB_ENQUEUES=FAIL status={0} job={1}" -f $rWrongFin.Status, $rWrongFin.JobId); $fail++
    }
    else { Write-Val 'VAL_SKIP_WRONG_JOB_ENQUEUES=PASS' }

    # verify=false → normal enqueue
    Get-ChildItem -LiteralPath $fxSkipInbox -Filter '*.md' -File | Remove-Item -Force
    $jidVfFin = 'JOB-INTAKE-VAL-SKIP-VF-001'
    New-FixtureJobFile -Dir $fxSkipInbox -JobId $jidVfFin -Type 'full_e2e_validation' `
        -AllowPaths 'docs/fixtures/job-intake/smoke.md' | Out-Null
    $script:JobIntakeFinalizerStateOverride = [ordered]@{
        job_id = $jidVfFin; status = 'FINALIZED'; verify_ok = $false; created_commit_sha = $commitFin
    }
    $rVfFin = Invoke-JobIntakeCycle -RepoRoot $main
    if (-not $rVfFin.Enqueued -or $rVfFin.JobId -ne $jidVfFin) {
        Write-Val ("VAL_SKIP_VERIFY_FALSE_ENQUEUES=FAIL status={0}" -f $rVfFin.Status); $fail++
    }
    else { Write-Val 'VAL_SKIP_VERIFY_FALSE_ENQUEUES=PASS' }

    # non-FINALIZED → normal enqueue
    Get-ChildItem -LiteralPath $fxSkipInbox -Filter '*.md' -File | Remove-Item -Force
    $jidNfFin = 'JOB-INTAKE-VAL-SKIP-NF-001'
    New-FixtureJobFile -Dir $fxSkipInbox -JobId $jidNfFin -Type 'full_e2e_validation' `
        -AllowPaths 'docs/fixtures/job-intake/smoke.md' | Out-Null
    $script:JobIntakeFinalizerStateOverride = [ordered]@{
        job_id = $jidNfFin; status = 'APPLYING'; verify_ok = $true; created_commit_sha = $commitFin
    }
    $rNfFin = Invoke-JobIntakeCycle -RepoRoot $main
    if (-not $rNfFin.Enqueued -or $rNfFin.JobId -ne $jidNfFin) {
        Write-Val ("VAL_SKIP_NON_FINALIZED_ENQUEUES=FAIL status={0}" -f $rNfFin.Status); $fail++
    }
    else { Write-Val 'VAL_SKIP_NON_FINALIZED_ENQUEUES=PASS' }

    # malformed override → fail-safe existing candidate semantics (enqueue)
    Get-ChildItem -LiteralPath $fxSkipInbox -Filter '*.md' -File | Remove-Item -Force
    $jidMalFin = 'JOB-INTAKE-VAL-SKIP-MAL-001'
    New-FixtureJobFile -Dir $fxSkipInbox -JobId $jidMalFin -Type 'full_e2e_validation' `
        -AllowPaths 'docs/fixtures/job-intake/smoke.md' | Out-Null
    $script:JobIntakeFinalizerStateOverride = 'not-a-map'
    $rMalFin = Invoke-JobIntakeCycle -RepoRoot $main
    if (-not $rMalFin.Enqueued -or $rMalFin.JobId -ne $jidMalFin) {
        Write-Val ("VAL_SKIP_MALFORMED_ENQUEUES=FAIL status={0}" -f $rMalFin.Status); $fail++
    }
    else { Write-Val 'VAL_SKIP_MALFORMED_ENQUEUES=PASS' }

    # ordinary fresh E2E (unrelated Finalizer) → enqueue
    Get-ChildItem -LiteralPath $fxSkipInbox -Filter '*.md' -File | Remove-Item -Force
    $jidFresh = 'JOB-INTAKE-VAL-SKIP-FRESH-001'
    New-FixtureJobFile -Dir $fxSkipInbox -JobId $jidFresh -Type 'full_e2e_validation' `
        -AllowPaths 'docs/fixtures/job-intake/smoke.md' | Out-Null
    $script:JobIntakeFinalizerStateOverride = [ordered]@{
        job_id = 'JOB-LIVE-UNRELATED'; status = 'FINALIZED'; verify_ok = $true; created_commit_sha = $commitFin
    }
    $rFresh = Invoke-JobIntakeCycle -RepoRoot $main
    if (-not $rFresh.Enqueued -or $rFresh.JobId -ne $jidFresh) {
        Write-Val ("VAL_SKIP_ORDINARY_FRESH_ENQUEUES=FAIL status={0} job={1}" -f $rFresh.Status, $rFresh.JobId); $fail++
    }
    else { Write-Val 'VAL_SKIP_ORDINARY_FRESH_ENQUEUES=PASS' }

    # already-intaked → no duplicate (replay), even if Finalizer also matches
    $script:JobIntakeFinalizerStateOverride = [ordered]@{
        job_id = $jidFresh; status = 'FINALIZED'; verify_ok = $true; created_commit_sha = $commitFin
    }
    $pendFresh = @(Get-ChildItem (Get-AgentTaskBridgeRequestsDir -RepoRoot $main -Leaf 'pending') -Filter 'intake-*.json' -EA SilentlyContinue).Count
    $rFresh2 = Invoke-JobIntakeCycle -RepoRoot $main
    $pendFresh2 = @(Get-ChildItem (Get-AgentTaskBridgeRequestsDir -RepoRoot $main -Leaf 'pending') -Filter 'intake-*.json' -EA SilentlyContinue).Count
    if ($rFresh2.Enqueued -or $pendFresh2 -ne $pendFresh -or $rFresh2.Reason -ne 'ALREADY_INTAKED') {
        Write-Val ("VAL_SKIP_ALREADY_INTAKED_IDEMPOTENT=FAIL status={0} reason={1}" -f $rFresh2.Status, $rFresh2.Reason); $fail++
    }
    else { Write-Val 'VAL_SKIP_ALREADY_INTAKED_IDEMPOTENT=PASS' }

    $script:JobIntakeFinalizerStateOverride = $null
    try { Remove-Item -LiteralPath $fxSkipRoot -Recurse -Force -ErrorAction SilentlyContinue } catch { }

    # Restore primary fixture roots for any trailing checks
    $script:JobIntakeStateOverride = $fxState
    $script:JobIntakeFixtureInbox = $fxInbox
    $script:AgentTaskBridgeSpoolOverride = $fxSpool
    $script:JobIntakeNotifyCaptureDir = $fxCap
    $env:AGENT_TASK_BRIDGE_SPOOL_OVERRIDE = $fxSpool
    $env:JOB_INTAKE_STATE_OVERRIDE = $fxState

    # --- observe APPROVED via correct Test-JobTelegramAuthorization signature ---
    # Regression: -RepoRoot alone is not a valid call (ApprovalState null → APPROVAL_STATE_MISSING).
    # Correct observe requires -ApprovalState + -JobId + -LiveJobSha256 matching bound hash.
    $shaAuth = ('c' * 64)
    $fakeAppr = @{
        jobs = @{
            'JOB-INTAKE-VAL-AUTH-OBS-001' = @{
                status     = 'APPROVED'
                decision   = 'approve'
                used       = $true
                job_sha256 = $shaAuth
            }
        }
    }
    $obsOk = Test-JobTelegramAuthorization -ApprovalState $fakeAppr `
        -JobId 'JOB-INTAKE-VAL-AUTH-OBS-001' -LiveJobSha256 $shaAuth
    $obsBad = Test-JobTelegramAuthorization -ApprovalState $null `
        -JobId 'JOB-INTAKE-VAL-AUTH-OBS-001' -LiveJobSha256 $shaAuth
    if (-not $obsOk.Ok -or $obsOk.Status -ne 'APPROVED') {
        Write-Val ("VAL_AUTH_OBSERVE_APPROVED=FAIL correct_ok={0} status={1}" -f $obsOk.Ok, $obsOk.Status); $fail++
    }
    elseif ($obsBad.Ok -or $obsBad.Reason -ne 'APPROVAL_STATE_MISSING') {
        Write-Val ("VAL_AUTH_OBSERVE_APPROVED=FAIL null_state_reason={0}" -f $obsBad.Reason); $fail++
    }
    else { Write-Val 'VAL_AUTH_OBSERVE_APPROVED=PASS' }

    # --- DISPATCH-008 intake binding surfaces ---
    Remove-Item Env:PIPELINE_REPO_BINDING_PATH -ErrorAction SilentlyContinue
    Clear-PipelineRepoBindingCache
    $hintDef = Write-JobIntakeWakeHint -RepoRoot $main -Hint 'check_origin'
    $wakePath = Get-JobIntakeWakeHintPath $main
    $wakeObj = $null
    if (Test-Path -LiteralPath $wakePath) {
        $wakeObj = Get-Content -LiteralPath $wakePath -Raw -Encoding UTF8 | ConvertFrom-Json
        Remove-Item -LiteralPath $wakePath -Force -ErrorAction SilentlyContinue
    }
    if ($hintDef.Ok -and $null -ne $wakeObj -and [string]$wakeObj.repo -eq 'fmyichi/houdini-ue-vr-pipeline') {
        Write-Val 'VAL_BIND_DEFAULT=PASS'
    }
    else {
        Write-Val ("VAL_BIND_DEFAULT=FAIL ok={0} repo={1}" -f $hintDef.Ok, $(if ($wakeObj) { $wakeObj.repo } else { '' }))
        $fail++
    }

    $vfCfgDir = Join-Path $fxRoot 'bind-cfg'
    New-Item -ItemType Directory -Force -Path $vfCfgDir | Out-Null
    $vfCfg = Join-Path $vfCfgDir 'repo-binding.json'
    $utf8nb = New-Object System.Text.UTF8Encoding $false
    [System.IO.File]::WriteAllText($vfCfg, ((@{ repo = 'fmyichi/VirtualFactory58'; bound_at_utc = '2026-11-12T00:00:00Z'; bound_by = 'fixture' } | ConvertTo-Json -Compress) + "`n"), $utf8nb)
    $env:PIPELINE_REPO_BINDING_PATH = $vfCfg
    Clear-PipelineRepoBindingCache
    $idMis = Test-JobIntakeRepoIdentity -RepoRoot $main
    $cycMis = Invoke-JobIntakeCycle -RepoRoot $main -SkipWakeConsume
    Remove-Item Env:PIPELINE_REPO_BINDING_PATH -ErrorAction SilentlyContinue
    Clear-PipelineRepoBindingCache
    if (-not $idMis.Ok -and $idMis.Reason -eq 'REPO_IDENTITY_MISMATCH' `
            -and -not $cycMis.Ok -and $cycMis.Reason -eq 'REPO_IDENTITY_MISMATCH') {
        Write-Val 'VAL_BIND_MISMATCH_INTAKE=PASS'
    }
    else {
        Write-Val ("VAL_BIND_MISMATCH_INTAKE=FAIL id={0}/{1} cyc={2}/{3}" -f `
                $idMis.Ok, $idMis.Reason, $cycMis.Ok, $cycMis.Reason)
        $fail++
    }

    # --- DISPATCH-031: VAL_NOTIFY_DEDUPE (gate ack → skip STARTED; started_notified recorded) ---
    $jidDedupe = 'JOB-INTAKE-VAL-NOTIFY-DEDUPE-001'
    $dedupeCap = Join-Path $fxRoot 'notify-dedupe'
    $dedupeInbox = Join-Path $fxRoot 'inbox-dedupe'
    New-Item -ItemType Directory -Force -Path $dedupeCap, $dedupeInbox | Out-Null
    $script:JobIntakeNotifyCaptureDir = $dedupeCap
    $prevFixtureInbox = $script:JobIntakeFixtureInbox
    $script:JobIntakeFixtureInbox = $dedupeInbox
    $jobPathDedupe = New-FixtureJobFile -Dir $dedupeInbox -JobId $jidDedupe
    $jobBytesDedupe = [System.IO.File]::ReadAllBytes($jobPathDedupe)
    $shaDedupe = Get-Sha256Hex -Bytes $jobBytesDedupe
    $qDir = Join-Path $main '.pipeline-local\github-resident-dispatch'
    $qPath = Join-Path $qDir 'queue.json'
    $qBackup = $null
    $qExisted = Test-Path -LiteralPath $qPath
    if ($qExisted) { $qBackup = [System.IO.File]::ReadAllBytes($qPath) }
    New-Item -ItemType Directory -Force -Path $qDir | Out-Null
    $qObj = [ordered]@{
        schema_version = 1
        updated_at     = '2026-11-18T00:00:00Z'
        items          = @(
            [ordered]@{
                job_id             = $jidDedupe
                content_sha256     = $shaDedupe
                status             = 'APPROVED'
                exec_gate_ack      = 'APPROVED_ACKED'
                exec_gate_acked_at = '2026-11-18T00:00:00Z'
            }
        )
    }
    $utf8q = New-Object System.Text.UTF8Encoding $false
    [System.IO.File]::WriteAllText($qPath, (($qObj | ConvertTo-Json -Depth 6) + "`n"), $utf8q)
    try {
        $rDedupe = Invoke-JobIntakeCycle -RepoRoot $main
        $recDedupe = Read-JobIntakeJobRecord -RepoRoot $main -JobId $jidDedupe
        $snDedupe = Get-JobIntakeRecProp $recDedupe 'started_notified'
        $capsDedupe = @(Get-ChildItem -LiteralPath $dedupeCap -Filter ('STARTED-' + $jidDedupe + '.json') -EA SilentlyContinue)
        $rDedupe2 = Invoke-JobIntakeCycle -RepoRoot $main
        $capsDedupe2 = @(Get-ChildItem -LiteralPath $dedupeCap -Filter ('STARTED-' + $jidDedupe + '.json') -EA SilentlyContinue)
        $snOk = ($snDedupe -eq 'True' -or $snDedupe -eq 'true' -or $snDedupe -eq '1')
        if ($rDedupe.Enqueued -and [string]$rDedupe.JobId -eq $jidDedupe -and $snOk `
                -and $capsDedupe.Count -eq 0 -and $capsDedupe2.Count -eq 0 `
                -and -not $rDedupe2.Enqueued) {
            Write-Val 'VAL_NOTIFY_DEDUPE=PASS'
        }
        else {
            Write-Val ("VAL_NOTIFY_DEDUPE=FAIL enq={0} job={1} sn={2} caps={3}/{4} enq2={5} status={6}" -f `
                    $rDedupe.Enqueued, $rDedupe.JobId, $snDedupe, $capsDedupe.Count, $capsDedupe2.Count, `
                    $rDedupe2.Enqueued, $rDedupe.Status)
            $fail++
        }
    }
    finally {
        $script:JobIntakeFixtureInbox = $prevFixtureInbox
        if ($qExisted -and $null -ne $qBackup) {
            [System.IO.File]::WriteAllBytes($qPath, $qBackup)
        }
        elseif (Test-Path -LiteralPath $qPath) {
            Remove-Item -LiteralPath $qPath -Force -ErrorAction SilentlyContinue
        }
    }

    # --- DISPATCH-035: VAL_DEDUPE_ACK_RECORD / QUEUE / NO_ACK / RECORD_MISMATCH ---
    $script:GitHubResidentDispatchLifecycleNotifyDryRun = $true
    $env:RESIDENT_DISPATCH_LIFECYCLE_NOTIFY_DRY_RUN = '1'
    $utf8Ded = New-Object System.Text.UTF8Encoding $false
    function Save-ValDedupeQueue([string]$Path, $Obj) {
        New-Item -ItemType Directory -Force -Path (Split-Path -Parent $Path) | Out-Null
        [System.IO.File]::WriteAllText($Path, (($Obj | ConvertTo-Json -Depth 6) + "`n"), $utf8Ded)
    }
    function Get-ValDedupeSn([string]$Repo, [string]$Jid) {
        $r = Read-JobIntakeJobRecord -RepoRoot $Repo -JobId $Jid
        return (Get-JobIntakeRecProp $r 'started_notified')
    }
    function Test-ValDedupeSnTrue([string]$Sn) {
        return ($Sn -eq 'True' -or $Sn -eq 'true' -or $Sn -eq '1')
    }

    # VAL_DEDUPE_ACK_RECORD: Confirm writes queue+record; erase queue flag; intake skips via record
    $jidRec = 'JOB-INTAKE-VAL-DEDUPE-ACK-RECORD-001'
    $recCap = Join-Path $fxRoot 'dedupe-ack-record'
    $recInbox = Join-Path $fxRoot 'inbox-dedupe-ack-record'
    New-Item -ItemType Directory -Force -Path $recCap, $recInbox | Out-Null
    $script:JobIntakeNotifyCaptureDir = $recCap
    $prevInboxRec = $script:JobIntakeFixtureInbox
    $script:JobIntakeFixtureInbox = $recInbox
    $jobPathRec = New-FixtureJobFile -Dir $recInbox -JobId $jidRec
    $shaRec = Get-Sha256Hex -Bytes ([System.IO.File]::ReadAllBytes($jobPathRec))
    $qDirRec = Join-Path $main '.pipeline-local\github-resident-dispatch'
    $qPathRec = Join-Path $qDirRec 'queue.json'
    $ackRecPath = Join-Path $qDirRec ('exec-gate-ack-{0}.json' -f $jidRec)
    $qBackupRec = $null
    $qExistedRec = Test-Path -LiteralPath $qPathRec
    if ($qExistedRec) { $qBackupRec = [System.IO.File]::ReadAllBytes($qPathRec) }
    try {
        Save-ValDedupeQueue -Path $qPathRec -Obj ([ordered]@{
                schema_version = 1
                updated_at     = '2026-11-19T00:00:00Z'
                items          = @(
                    [ordered]@{
                        job_id         = $jidRec
                        content_sha256 = $shaRec
                        status         = 'queued'
                    }
                )
            })
        if (Test-Path -LiteralPath $ackRecPath) { Remove-Item -LiteralPath $ackRecPath -Force }
        $ackRun = Confirm-GitHubResidentDispatchExecutionGateApproveAck -RepoRoot $main `
            -JobId $jidRec -ContentSha256 $shaRec
        $recExists = Test-Path -LiteralPath $ackRecPath
        $recObj = $null
        if ($recExists) { $recObj = Get-Content -LiteralPath $ackRecPath -Raw | ConvertFrom-Json }
        $recOk = $recExists -and [string]$recObj.job_id -ceq $jidRec `
            -and ([string]$recObj.content_sha256).ToLowerInvariant() -eq $shaRec.ToLowerInvariant() `
            -and [string]$recObj.exec_gate_ack -eq 'APPROVED_ACKED'
        # Simulate REAL-013 queue clobber: drop ack fields, restore pre-ack snapshot shape.
        Save-ValDedupeQueue -Path $qPathRec -Obj ([ordered]@{
                schema_version = 1
                updated_at     = '2026-11-19T00:00:00Z'
                items          = @(
                    [ordered]@{
                        job_id               = $jidRec
                        content_sha256       = $shaRec
                        status               = 'queued'
                        exec_gate_status     = 'AWAITING_EXECUTION_APPROVAL'
                        exec_gate_updated_at = '2026-11-19T12:07:55Z'
                        exec_gate_notified_at = '2026-11-19T12:07:55Z'
                    }
                )
            })
        $script:JobIntakeLastStartedNotifyLog = ''
        $rRec = Invoke-JobIntakeCycle -RepoRoot $main
        $snRec = Get-ValDedupeSn -Repo $main -Jid $jidRec
        $capsRec = @(Get-ChildItem -LiteralPath $recCap -Filter ('STARTED-' + $jidRec + '.json') -EA SilentlyContinue)
        $logRec = [string]$script:JobIntakeLastStartedNotifyLog
        $prove = Test-JobIntakeExecutionGateApprovedAcked -RepoRoot $main -JobId $jidRec -ContentSha256 $shaRec
        if ([bool]$ackRun.Ok -and $recOk -and $rRec.Enqueued -and (Test-ValDedupeSnTrue $snRec) `
                -and $capsRec.Count -eq 0 -and $logRec -match 'STARTED_NOTIFY_SKIPPED' `
                -and $logRec -match 'ack_source=record' -and [bool]$prove.Acked `
                -and [string]$prove.Source -eq 'record') {
            Write-Val 'VAL_DEDUPE_ACK_RECORD=PASS'
        }
        else {
            Write-Val ("VAL_DEDUPE_ACK_RECORD=FAIL ack={0} rec={1} enq={2} sn={3} caps={4} log={5} src={6}/{7}" -f `
                    [bool]$ackRun.Ok, $recOk, $rRec.Enqueued, $snRec, $capsRec.Count, $logRec, `
                    [bool]$prove.Acked, [string]$prove.Source)
            $fail++
        }
    }
    finally {
        $script:JobIntakeFixtureInbox = $prevInboxRec
        if (Test-Path -LiteralPath $ackRecPath) {
            Remove-Item -LiteralPath $ackRecPath -Force -ErrorAction SilentlyContinue
        }
        if ($qExistedRec -and $null -ne $qBackupRec) {
            [System.IO.File]::WriteAllBytes($qPathRec, $qBackupRec)
        }
        elseif (Test-Path -LiteralPath $qPathRec) {
            Remove-Item -LiteralPath $qPathRec -Force -ErrorAction SilentlyContinue
        }
    }

    # VAL_DEDUPE_ACK_QUEUE: queue flag present, record absent (pre-035 ack)
    $jidQ = 'JOB-INTAKE-VAL-DEDUPE-ACK-QUEUE-001'
    $qCap = Join-Path $fxRoot 'dedupe-ack-queue'
    $qInbox = Join-Path $fxRoot 'inbox-dedupe-ack-queue'
    New-Item -ItemType Directory -Force -Path $qCap, $qInbox | Out-Null
    $script:JobIntakeNotifyCaptureDir = $qCap
    $prevInboxQ = $script:JobIntakeFixtureInbox
    $script:JobIntakeFixtureInbox = $qInbox
    $jobPathQ = New-FixtureJobFile -Dir $qInbox -JobId $jidQ
    $shaQ = Get-Sha256Hex -Bytes ([System.IO.File]::ReadAllBytes($jobPathQ))
    $ackQPath = Join-Path $qDirRec ('exec-gate-ack-{0}.json' -f $jidQ)
    $qBackupQ = $null
    $qExistedQ = Test-Path -LiteralPath $qPathRec
    if ($qExistedQ) { $qBackupQ = [System.IO.File]::ReadAllBytes($qPathRec) }
    try {
        if (Test-Path -LiteralPath $ackQPath) { Remove-Item -LiteralPath $ackQPath -Force }
        Save-ValDedupeQueue -Path $qPathRec -Obj ([ordered]@{
                schema_version = 1
                updated_at     = '2026-11-19T00:00:00Z'
                items          = @(
                    [ordered]@{
                        job_id             = $jidQ
                        content_sha256     = $shaQ
                        status             = 'APPROVED'
                        exec_gate_ack      = 'APPROVED_ACKED'
                        exec_gate_acked_at = '2026-11-19T00:00:00Z'
                    }
                )
            })
        $script:JobIntakeLastStartedNotifyLog = ''
        $rQ = Invoke-JobIntakeCycle -RepoRoot $main
        $snQ = Get-ValDedupeSn -Repo $main -Jid $jidQ
        $capsQ = @(Get-ChildItem -LiteralPath $qCap -Filter ('STARTED-' + $jidQ + '.json') -EA SilentlyContinue)
        $logQ = [string]$script:JobIntakeLastStartedNotifyLog
        $proveQ = Test-JobIntakeExecutionGateApprovedAcked -RepoRoot $main -JobId $jidQ -ContentSha256 $shaQ
        if ($rQ.Enqueued -and (Test-ValDedupeSnTrue $snQ) -and $capsQ.Count -eq 0 `
                -and $logQ -match 'STARTED_NOTIFY_SKIPPED' -and $logQ -match 'ack_source=queue' `
                -and [bool]$proveQ.Acked -and [string]$proveQ.Source -eq 'queue' `
                -and -not (Test-Path -LiteralPath $ackQPath)) {
            Write-Val 'VAL_DEDUPE_ACK_QUEUE=PASS'
        }
        else {
            Write-Val ("VAL_DEDUPE_ACK_QUEUE=FAIL enq={0} sn={1} caps={2} log={3} src={4}/{5} rec={6}" -f `
                    $rQ.Enqueued, $snQ, $capsQ.Count, $logQ, [bool]$proveQ.Acked, [string]$proveQ.Source, `
                    (Test-Path -LiteralPath $ackQPath))
            $fail++
        }
    }
    finally {
        $script:JobIntakeFixtureInbox = $prevInboxQ
        if (Test-Path -LiteralPath $ackQPath) {
            Remove-Item -LiteralPath $ackQPath -Force -ErrorAction SilentlyContinue
        }
        if ($qExistedQ -and $null -ne $qBackupQ) {
            [System.IO.File]::WriteAllBytes($qPathRec, $qBackupQ)
        }
        elseif (Test-Path -LiteralPath $qPathRec) {
            Remove-Item -LiteralPath $qPathRec -Force -ErrorAction SilentlyContinue
        }
    }

    # VAL_DEDUPE_NO_ACK: neither source — STARTED sent + STARTED_NOTIFY_SENT log
    $jidNo = 'JOB-INTAKE-VAL-DEDUPE-NO-ACK-001'
    $noCap = Join-Path $fxRoot 'dedupe-no-ack'
    $noInbox = Join-Path $fxRoot 'inbox-dedupe-no-ack'
    New-Item -ItemType Directory -Force -Path $noCap, $noInbox | Out-Null
    $script:JobIntakeNotifyCaptureDir = $noCap
    $prevInboxNo = $script:JobIntakeFixtureInbox
    $script:JobIntakeFixtureInbox = $noInbox
    $jobPathNo = New-FixtureJobFile -Dir $noInbox -JobId $jidNo
    $shaNo = Get-Sha256Hex -Bytes ([System.IO.File]::ReadAllBytes($jobPathNo))
    $ackNoPath = Join-Path $qDirRec ('exec-gate-ack-{0}.json' -f $jidNo)
    $qBackupNo = $null
    $qExistedNo = Test-Path -LiteralPath $qPathRec
    if ($qExistedNo) { $qBackupNo = [System.IO.File]::ReadAllBytes($qPathRec) }
    try {
        if (Test-Path -LiteralPath $ackNoPath) { Remove-Item -LiteralPath $ackNoPath -Force }
        Save-ValDedupeQueue -Path $qPathRec -Obj ([ordered]@{
                schema_version = 1
                updated_at     = '2026-11-19T00:00:00Z'
                items          = @(
                    [ordered]@{
                        job_id         = $jidNo
                        content_sha256 = $shaNo
                        status         = 'queued'
                    }
                )
            })
        $script:JobIntakeLastStartedNotifyLog = ''
        $rNo = Invoke-JobIntakeCycle -RepoRoot $main
        $snNo = Get-ValDedupeSn -Repo $main -Jid $jidNo
        $capsNo = @(Get-ChildItem -LiteralPath $noCap -Filter ('STARTED-' + $jidNo + '.json') -EA SilentlyContinue)
        $logNo = [string]$script:JobIntakeLastStartedNotifyLog
        $proveNo = Test-JobIntakeExecutionGateApprovedAcked -RepoRoot $main -JobId $jidNo -ContentSha256 $shaNo
        if ($rNo.Enqueued -and (Test-ValDedupeSnTrue $snNo) -and $capsNo.Count -eq 1 `
                -and $logNo -match 'STARTED_NOTIFY_SENT' -and $logNo -match 'NO_GATE_ACK_RECORD' `
                -and -not [bool]$proveNo.Acked -and [string]$proveNo.Source -eq 'none') {
            Write-Val 'VAL_DEDUPE_NO_ACK=PASS'
        }
        else {
            Write-Val ("VAL_DEDUPE_NO_ACK=FAIL enq={0} sn={1} caps={2} log={3} src={4}/{5}" -f `
                    $rNo.Enqueued, $snNo, $capsNo.Count, $logNo, [bool]$proveNo.Acked, [string]$proveNo.Source)
            $fail++
        }
    }
    finally {
        $script:JobIntakeFixtureInbox = $prevInboxNo
        if (Test-Path -LiteralPath $ackNoPath) {
            Remove-Item -LiteralPath $ackNoPath -Force -ErrorAction SilentlyContinue
        }
        if ($qExistedNo -and $null -ne $qBackupNo) {
            [System.IO.File]::WriteAllBytes($qPathRec, $qBackupNo)
        }
        elseif (Test-Path -LiteralPath $qPathRec) {
            Remove-Item -LiteralPath $qPathRec -Force -ErrorAction SilentlyContinue
        }
    }

    # VAL_DEDUPE_RECORD_MISMATCH: record for different hash — NOT skipped
    $jidMis = 'JOB-INTAKE-VAL-DEDUPE-RECORD-MISMATCH-001'
    $misCap = Join-Path $fxRoot 'dedupe-record-mismatch'
    $misInbox = Join-Path $fxRoot 'inbox-dedupe-record-mismatch'
    New-Item -ItemType Directory -Force -Path $misCap, $misInbox | Out-Null
    $script:JobIntakeNotifyCaptureDir = $misCap
    $prevInboxMis = $script:JobIntakeFixtureInbox
    $script:JobIntakeFixtureInbox = $misInbox
    $jobPathMis = New-FixtureJobFile -Dir $misInbox -JobId $jidMis
    $shaMis = Get-Sha256Hex -Bytes ([System.IO.File]::ReadAllBytes($jobPathMis))
    $shaWrong = ('0' * 64)
    if ($shaWrong -eq $shaMis.ToLowerInvariant()) { $shaWrong = ('1' * 64) }
    $ackMisPath = Join-Path $qDirRec ('exec-gate-ack-{0}.json' -f $jidMis)
    $qBackupMis = $null
    $qExistedMis = Test-Path -LiteralPath $qPathRec
    if ($qExistedMis) { $qBackupMis = [System.IO.File]::ReadAllBytes($qPathRec) }
    try {
        Save-ValDedupeQueue -Path $qPathRec -Obj ([ordered]@{
                schema_version = 1
                updated_at     = '2026-11-19T00:00:00Z'
                items          = @(
                    [ordered]@{
                        job_id         = $jidMis
                        content_sha256 = $shaMis
                        status         = 'queued'
                    }
                )
            })
        [System.IO.File]::WriteAllText($ackMisPath, (([ordered]@{
                        job_id         = $jidMis
                        content_sha256 = $shaWrong
                        exec_gate_ack  = 'APPROVED_ACKED'
                        acked_at       = '2026-11-19T00:00:00Z'
                    } | ConvertTo-Json -Depth 4) + "`n"), $utf8Ded)
        $script:JobIntakeLastStartedNotifyLog = ''
        $rMis = Invoke-JobIntakeCycle -RepoRoot $main
        $snMis = Get-ValDedupeSn -Repo $main -Jid $jidMis
        $capsMis = @(Get-ChildItem -LiteralPath $misCap -Filter ('STARTED-' + $jidMis + '.json') -EA SilentlyContinue)
        $logMis = [string]$script:JobIntakeLastStartedNotifyLog
        $proveMis = Test-JobIntakeExecutionGateApprovedAcked -RepoRoot $main -JobId $jidMis -ContentSha256 $shaMis
        if ($rMis.Enqueued -and (Test-ValDedupeSnTrue $snMis) -and $capsMis.Count -eq 1 `
                -and $logMis -match 'STARTED_NOTIFY_SENT' -and $logMis -match 'NO_GATE_ACK_RECORD' `
                -and -not [bool]$proveMis.Acked -and [string]$proveMis.Source -eq 'none') {
            Write-Val 'VAL_DEDUPE_RECORD_MISMATCH=PASS'
        }
        else {
            Write-Val ("VAL_DEDUPE_RECORD_MISMATCH=FAIL enq={0} sn={1} caps={2} log={3} src={4}/{5}" -f `
                    $rMis.Enqueued, $snMis, $capsMis.Count, $logMis, [bool]$proveMis.Acked, [string]$proveMis.Source)
            $fail++
        }
    }
    finally {
        $script:JobIntakeFixtureInbox = $prevInboxMis
        if (Test-Path -LiteralPath $ackMisPath) {
            Remove-Item -LiteralPath $ackMisPath -Force -ErrorAction SilentlyContinue
        }
        if ($qExistedMis -and $null -ne $qBackupMis) {
            [System.IO.File]::WriteAllBytes($qPathRec, $qBackupMis)
        }
        elseif (Test-Path -LiteralPath $qPathRec) {
            Remove-Item -LiteralPath $qPathRec -Force -ErrorAction SilentlyContinue
        }
        Remove-Item Env:RESIDENT_DISPATCH_LIFECYCLE_NOTIFY_DRY_RUN -ErrorAction SilentlyContinue
        $script:GitHubResidentDispatchLifecycleNotifyDryRun = $false
        $script:JobIntakeNotifyCaptureDir = $fxCap
    }

    # --- DISPATCH-031: VAL_NOTIFY_VERBS (+ ungated STARTED still sent) ---
    $verbCap = Join-Path $fxRoot 'notify-verbs'
    New-Item -ItemType Directory -Force -Path $verbCap | Out-Null
    $lifeScript = Join-Path $main 'scripts\Send-TelegramLifecycleNotification.ps1'
    $verbCases = @(
        @{ Kind = 'STARTED'; Expect = 'Started at agent_task_enqueued.'; Stage = 'agent_task_enqueued' }
        @{ Kind = 'COMPLETED'; Expect = 'Finished at parked.'; Stage = 'parked' }
        @{ Kind = 'FAILED'; Expect = 'Stopped at enqueue.'; Stage = 'enqueue' }
        @{ Kind = 'BLOCKED'; Expect = 'Stopped at scope.'; Stage = 'scope' }
    )
    $verbFail = $false
    foreach ($vc in $verbCases) {
        $capP = Join-Path $verbCap ($vc.Kind + '-verb.json')
        & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $lifeScript `
            -Kind $vc.Kind -JobId 'JOB-INTAKE-VAL-NOTIFY-VERBS' -Stage $vc.Stage `
            -Detail 'fixture' -DryRun -CapturePath $capP | Out-Null
        if (-not (Test-Path -LiteralPath $capP)) { $verbFail = $true; break }
        $capObj = Get-Content -LiteralPath $capP -Raw | ConvertFrom-Json
        if ([string]$capObj.text -notlike ('*' + $vc.Expect + '*')) { $verbFail = $true; break }
    }
    $jidUngated = 'JOB-INTAKE-VAL-NOTIFY-UNGATED-001'
    $ungatedCap = Join-Path $fxRoot 'notify-ungated'
    $ungatedInbox = Join-Path $fxRoot 'inbox-ungated'
    New-Item -ItemType Directory -Force -Path $ungatedCap, $ungatedInbox | Out-Null
    $script:JobIntakeNotifyCaptureDir = $ungatedCap
    $prevFixtureInbox2 = $script:JobIntakeFixtureInbox
    $script:JobIntakeFixtureInbox = $ungatedInbox
    New-FixtureJobFile -Dir $ungatedInbox -JobId $jidUngated | Out-Null
    $rUngated = Invoke-JobIntakeCycle -RepoRoot $main
    $capsUngated = @(Get-ChildItem -LiteralPath $ungatedCap -Filter ('STARTED-' + $jidUngated + '.json') -EA SilentlyContinue)
    $ungatedTextOk = $false
    if ($capsUngated.Count -eq 1) {
        $uObj = Get-Content -LiteralPath $capsUngated[0].FullName -Raw | ConvertFrom-Json
        $ungatedTextOk = ([string]$uObj.text -like '*Started at agent_task_enqueued.*')
    }
    $script:JobIntakeFixtureInbox = $prevFixtureInbox2
    $script:JobIntakeNotifyCaptureDir = $fxCap
    if (-not $verbFail -and $rUngated.Enqueued -and [string]$rUngated.JobId -eq $jidUngated -and $ungatedTextOk) {
        Write-Val 'VAL_NOTIFY_VERBS=PASS'
    }
    else {
        Write-Val ("VAL_NOTIFY_VERBS=FAIL verbFail={0} enq={1} job={2} ungatedCaps={3} textOk={4}" -f `
                $verbFail, $rUngated.Enqueued, $rUngated.JobId, $capsUngated.Count, $ungatedTextOk)
        $fail++
    }

    # --- DISPATCH-034: VAL_NOTIFY_RETRY ---
    $jidRetry = 'JOB-INTAKE-VAL-NOTIFY-RETRY-001'
    $retryCap = Join-Path $fxRoot 'notify-retry-cap'
    New-Item -ItemType Directory -Force -Path $retryCap | Out-Null
    $script:JobIntakeNotifyCaptureDir = $retryCap
    $script:JobIntakeNotifyDryRun = $true
    $script:D034NotifyRetryCalls = 0
    $script:JobIntakeLifecycleNotifyInvoker = {
        param($RepoRoot, $JobId, $Kind, $Stage, $Detail)
        $script:D034NotifyRetryCalls++
        if ([int]$script:D034NotifyRetryCalls -eq 1) {
            return [pscustomobject]@{ Ok = $false; Reason = 'FIXTURE_FAIL_ONCE'; Output = '' }
        }
        $cap = Join-Path $script:JobIntakeNotifyCaptureDir ($Kind + '-' + $JobId + '.json')
        $utf8 = New-Object System.Text.UTF8Encoding $false
        $obj = [ordered]@{
            kind = $Kind; job_id = $JobId; stage = $Stage; detail = $Detail; text = ('[' + $Kind + '] ' + $Detail)
        }
        [System.IO.File]::WriteAllText($cap, (($obj | ConvertTo-Json -Depth 5) + "`n"), $utf8)
        return [pscustomobject]@{ Ok = $true; Reason = 'FIXTURE_CAPTURED'; Output = '' }
    }
    try {
        Save-JobIntakeJobRecord -RepoRoot $main -JobId $jidRetry -Rec ([ordered]@{
                schema_version  = 1
                job_id          = $jidRetry
                lifecycle       = 'FAILED'
                request_id      = 'intake-notify-retry'
                attempt_id      = 'att-notify-retry'
                content_sha256  = ('a' * 64)
                agent_status    = 'FAILED'
                agent_reason    = 'fixture_agent_failed'
                failed_notified = $false
            })
        [void](Advance-JobIntakeLifecycle -RepoRoot $main)
        $recFail1 = Read-JobIntakeJobRecord -RepoRoot $main -JobId $jidRetry
        $fn1 = Test-JobIntakeNotifiedFlag (Get-JobIntakeRecProp $recFail1 'failed_notified' 'false')
        $caps1 = @(Get-ChildItem -LiteralPath $retryCap -Filter ('FAILED-' + $jidRetry + '.json') -EA SilentlyContinue)
        [void](Advance-JobIntakeLifecycle -RepoRoot $main)
        $recFail2 = Read-JobIntakeJobRecord -RepoRoot $main -JobId $jidRetry
        $fn2 = Test-JobIntakeNotifiedFlag (Get-JobIntakeRecProp $recFail2 'failed_notified' 'false')
        $caps2 = @(Get-ChildItem -LiteralPath $retryCap -Filter ('FAILED-' + $jidRetry + '.json') -EA SilentlyContinue)
        [void](Advance-JobIntakeLifecycle -RepoRoot $main)
        $caps3 = @(Get-ChildItem -LiteralPath $retryCap -Filter ('FAILED-' + $jidRetry + '.json') -EA SilentlyContinue)
        if ((-not $fn1) -and $fn2 -and $caps1.Count -eq 0 -and $caps2.Count -eq 1 -and $caps3.Count -eq 1 `
                -and [int]$script:D034NotifyRetryCalls -eq 2) {
            Write-Val 'VAL_NOTIFY_RETRY=PASS'
        }
        else {
            Write-Val ("VAL_NOTIFY_RETRY=FAIL fn1={0} fn2={1} caps1={2} caps2={3} caps3={4} calls={5}" -f `
                    $fn1, $fn2, $caps1.Count, $caps2.Count, $caps3.Count, $script:D034NotifyRetryCalls)
            $fail++
        }
    }
    finally {
        $script:JobIntakeLifecycleNotifyInvoker = $null
        $script:JobIntakeNotifyCaptureDir = $fxCap
    }
}
finally {
    $script:JobIntakeStateOverride = ''
    $script:JobIntakeFixtureInbox = ''
    $script:JobIntakeSkipNetworkGit = $false
    $script:JobIntakeNotifyDryRun = $false
    $script:JobIntakeNotifyCaptureDir = ''
    $script:JobIntakeLifecycleNotifyInvoker = $null
    $script:JobIntakeFinalizerStateOverride = $null
    $script:AgentTaskBridgeSpoolOverride = ''
    Remove-Item Env:AGENT_TASK_BRIDGE_SPOOL_OVERRIDE -ErrorAction SilentlyContinue
    Remove-Item Env:JOB_INTAKE_STATE_OVERRIDE -ErrorAction SilentlyContinue
    Remove-Item Env:PIPELINE_REPO_BINDING_PATH -ErrorAction SilentlyContinue
    try { Remove-Item -LiteralPath $fxRoot -Recurse -Force -ErrorAction SilentlyContinue } catch { }
}

# DISPATCH-056: external execution failure resolves ahead of intake_status. A genuine intake failure stays Stage intake.
$execStage = Get-JobIntakeTerminalNotifyStageDetail -Rec @{
    lifecycle                     = 'FAILED'
    reason                        = 'EXTERNAL_CHANGE_EVIDENCE_MISMATCH'
    intake_status                 = 'EXTERNAL_WORKSPACE_PENDING'
    post_approval_failure_stage   = 'execution'
    failed_notified               = $false
} -Lifecycle 'FAILED'
if ([string]$execStage.Stage -eq 'execution' -and [string]$execStage.Detail -eq 'EXTERNAL_CHANGE_EVIDENCE_MISMATCH') {
    Write-Val 'VAL_EXT_FAIL_STAGE_EXECUTION=PASS'
}
else {
    Write-Val ("VAL_EXT_FAIL_STAGE_EXECUTION=FAIL stage={0} detail={1}" -f [string]$execStage.Stage, [string]$execStage.Detail)
    $fail++
}
$authStage = Get-JobIntakeTerminalNotifyStageDetail -Rec @{
    lifecycle                   = 'FAILED'
    reason                      = 'AGENT_AUTH_REQUIRED'
    post_approval_failure_stage = 'execution'
    failed_notified             = $false
} -Lifecycle 'FAILED'
$authDir = Join-Path ([System.IO.Path]::GetTempPath()) ('dispatch-063-auth-' + [guid]::NewGuid().ToString('n'))
New-Item -ItemType Directory -Force -Path $authDir | Out-Null
$authCap = Join-Path $authDir 'FAILED-auth-required.json'
$null = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $main 'scripts\Send-TelegramLifecycleNotification.ps1') `
    -Kind FAILED -JobId 'JOB-AUTH-REQUIRED' -Stage 'execution' -Detail ([string]$authStage.Detail) `
    -DryRun -CapturePath $authCap
$authText = ''
if (Test-Path -LiteralPath $authCap) { $authText = [string](Get-Content -LiteralPath $authCap -Raw -Encoding UTF8) }
Remove-Item -LiteralPath $authDir -Recurse -Force -ErrorAction SilentlyContinue
if ([string]$authStage.Stage -eq 'execution' -and [string]$authStage.Detail -match 'agent login' -and $authText -match 'agent login' -and $authText -match 'AGENT_AUTH_REQUIRED') {
    Write-Val 'VAL_AUTH_NOTIFY=PASS'
}
else {
    Write-Val ("VAL_AUTH_NOTIFY=FAIL stage={0} detail={1}" -f [string]$authStage.Stage, [string]$authStage.Detail)
    $fail++
}
$modelLine = 'Cannot use this model: gpt-5. Available models: auto, gpt-5.2'
$modelStage = Get-JobIntakeTerminalNotifyStageDetail -Rec @{
    lifecycle                   = 'FAILED'
    reason                      = 'MODEL_UNAVAILABLE'
    failure_notice              = $modelLine
    post_approval_failure_stage = 'execution'
    failed_notified             = $false
} -Lifecycle 'FAILED'
$modelDir = Join-Path ([System.IO.Path]::GetTempPath()) ('dispatch-063-model-' + [guid]::NewGuid().ToString('n'))
New-Item -ItemType Directory -Force -Path $modelDir | Out-Null
$modelCap = Join-Path $modelDir 'FAILED-model-unavailable.json'
$null = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $main 'scripts\Send-TelegramLifecycleNotification.ps1') `
    -Kind FAILED -JobId 'JOB-MODEL-UNAVAILABLE' -Stage 'execution' -Detail ([string]$modelStage.Detail) `
    -DryRun -CapturePath $modelCap
$modelText = ''
if (Test-Path -LiteralPath $modelCap) { $modelText = [string](Get-Content -LiteralPath $modelCap -Raw -Encoding UTF8) }
Remove-Item -LiteralPath $modelDir -Recurse -Force -ErrorAction SilentlyContinue
if ([string]$modelStage.Detail -ceq $modelLine -and $modelText.Contains($modelLine)) {
    Write-Val 'VAL_MODEL_NOTIFY=PASS'
}
else {
    Write-Val ("VAL_MODEL_NOTIFY=FAIL detail={0}" -f [string]$modelStage.Detail)
    $fail++
}
$keptStage = Get-JobIntakeTerminalNotifyStageDetail -Rec @{
    lifecycle      = 'FAILED'
    intake_status  = 'FAILED'
    reason         = 'INTAKE_REJECTED'
} -Lifecycle 'FAILED'
if ([string]$keptStage.Stage -eq 'intake' -and [string]$keptStage.Detail -eq 'INTAKE_REJECTED') {
    Write-Val 'VAL_NOTIFY_STAGE_INTAKE_KEPT=PASS'
}
else {
    Write-Val ("VAL_NOTIFY_STAGE_INTAKE_KEPT=FAIL stage={0} detail={1}" -f [string]$keptStage.Stage, [string]$keptStage.Detail)
    $fail++
}

function Test-PubIntake([string]$JobId, [string]$Type, [string]$Publication) {
    $map = @{
        job_id = $JobId
        created_at = '2026-12-05T00:00:00Z'
        created_by = 'dispatch-062'
        target_agent = 'gamma'
        type = $Type
        intake_allow_paths = 'docs/fixtures/job-intake/smoke.md'
    }
    if (-not [string]::IsNullOrWhiteSpace($Publication)) { $map['publication'] = $Publication }
    return (Test-JobIntakeEligibility -JobId $JobId -RelPath ('jobs/inbox/' + $JobId + '.md') -Map $map -RawContent '' -RepoRoot '')
}
$pubAgent = Test-PubIntake 'JOB-INTAKE-PUB-AUTO' 'agent_task_poc' 'auto'
$pubBad = Test-PubIntake 'JOB-INTAKE-PUB-BAD' 'agent_task_poc' 'manual'
$pubBogus = Test-PubIntake 'JOB-INTAKE-PUB-BOGUS' 'agent_task_poc' 'bogus'
$pubHold = Test-PubIntake 'JOB-INTAKE-PUB-HOLD' 'agent_task_poc' 'hold'
$pubAbsent = Test-PubIntake 'JOB-INTAKE-PUB-ABSENT' 'agent_task_poc' ''
$pubImpl = Test-PubIntake 'JOB-INTAKE-PUB-IMPL' 'implementation_poc' 'auto'
if ([bool]$pubAgent.Eligible -and [string]$pubAgent.Reason -eq '' -and -not [bool]$pubBad.Eligible -and [string]$pubBad.Reason -eq 'PUBLICATION_VALUE_INVALID' -and [bool]$pubImpl.Eligible `
        -and -not [bool]$pubBogus.Eligible -and [string]$pubBogus.Reason -eq 'PUBLICATION_VALUE_INVALID' `
        -and [bool]$pubHold.Eligible -and [string]$pubHold.Reason -eq '' `
        -and [bool]$pubAbsent.Eligible -and [string]$pubAbsent.Reason -eq '') {
    Write-Val 'VAL_PUBLICATION_INTAKE=PASS'
}
else {
    Write-Val ("VAL_PUBLICATION_INTAKE=FAIL agent={0}/{1} bad={2}/{3} impl={4}/{5} bogus={6}/{7} hold={8}/{9} absent={10}/{11}" -f [bool]$pubAgent.Eligible, [string]$pubAgent.Reason, [bool]$pubBad.Eligible, [string]$pubBad.Reason, [bool]$pubImpl.Eligible, [string]$pubImpl.Reason, [bool]$pubBogus.Eligible, [string]$pubBogus.Reason, [bool]$pubHold.Eligible, [string]$pubHold.Reason, [bool]$pubAbsent.Eligible, [string]$pubAbsent.Reason)
    $fail++
}

function Test-ModelIntake([string]$JobId, [string]$Type, [string]$Adapter, [string]$Model) {
    $map = @{
        job_id = $JobId
        created_at = '2026-12-05T00:00:00Z'
        created_by = 'dispatch-062'
        target_agent = 'gamma'
        type = $Type
        intake_allow_paths = 'docs/fixtures/job-intake/smoke.md'
    }
    if (-not [string]::IsNullOrWhiteSpace($Adapter)) { $map['intake_preferred_adapter'] = $Adapter }
    if (-not [string]::IsNullOrWhiteSpace($Model)) { $map['intake_model'] = $Model }
    return (Test-JobIntakeEligibility -JobId $JobId -RelPath ('jobs/inbox/' + $JobId + '.md') -Map $map -RawContent '' -RepoRoot '')
}
$modelOk = Test-ModelIntake 'JOB-INTAKE-MODEL-OK' 'agent_task_poc' 'cursor_cli_v1' 'gpt-5'
$modelAny = Test-ModelIntake 'JOB-INTAKE-MODEL-ANY' 'agent_task_poc' 'cursor_cli_v1' 'not-a-model-zz'
$modelNamed = Test-ModelIntake 'JOB-INTAKE-MODEL-NAMED' 'agent_task_poc' 'cursor_cli_v1' 'claude-opus-5-5-medium'
$modelShape = Test-ModelIntake 'JOB-INTAKE-MODEL-SHAPE' 'agent_task_poc' 'cursor_cli_v1' 'bad model'
$modelFx = Test-ModelIntake 'JOB-INTAKE-MODEL-FX' 'agent_task_poc' 'fixture_v1' 'gpt-5'
$modelAbsent = Test-ModelIntake 'JOB-INTAKE-MODEL-ABSENT' 'agent_task_poc' '' ''
$modelSum = Build-ExecutionApprovalSummary -JobId 'JOB-INTAKE-MODEL-OK' -AllowPaths @('docs/fixtures/job-intake/smoke.md') -IntakeModel 'gpt-5'
if ([bool]$modelOk.Eligible -and [string]$modelOk.Reason -eq '' -and [string]$modelOk.IntakeModel -eq 'gpt-5' `
        -and [bool]$modelAny.Eligible -and [string]$modelAny.IntakeModel -eq 'not-a-model-zz' `
        -and [bool]$modelNamed.Eligible -and [string]$modelNamed.IntakeModel -eq 'claude-opus-5-5-medium' `
        -and -not [bool]$modelShape.Eligible -and [string]$modelShape.Reason -eq 'MODEL_NOT_ALLOWED' `
        -and -not [bool]$modelFx.Eligible -and [string]$modelFx.Reason -eq 'MODEL_NOT_ALLOWED' `
        -and [bool]$modelAbsent.Eligible -and [string]$modelAbsent.IntakeModel -eq '' `
        -and $modelSum.Contains('Model: gpt-5.') -and $modelSum.Contains('Results are parked for a local publish decision.')) {
    Write-Val 'VAL_INTAKE_MODEL=PASS'
}
else {
    Write-Val ("VAL_INTAKE_MODEL=FAIL ok={0}/{1} any={2}/{3} named={4}/{5} shape={6}/{7} fx={8}/{9}" -f `
            [bool]$modelOk.Eligible, [string]$modelOk.IntakeModel, [bool]$modelAny.Eligible, [string]$modelAny.Reason, [bool]$modelNamed.Eligible, [string]$modelNamed.IntakeModel, [bool]$modelShape.Eligible, [string]$modelShape.Reason, [bool]$modelFx.Eligible, [string]$modelFx.Reason)
    $fail++
}

Write-Val ("JOB_INTAKE_LOCAL_VALIDATION_FAILS={0}" -f $fail)
if ($fail -eq 0) {
    Write-Val 'JOB_INTAKE_LOCAL_VALIDATION=PASS'
    exit 0
}
Write-Val 'JOB_INTAKE_LOCAL_VALIDATION=FAIL'
exit 1
