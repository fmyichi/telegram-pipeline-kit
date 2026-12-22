<#
.SYNOPSIS
  Offline isolation validation for opt-in GitHub resident dispatcher.

.DESCRIPTION
  Exercises real selection/dispatch/control flow with replaced GitHub fetch,
  Host child, and trust boundaries. Does not start live Bot, Apply, or UE.
#>
[CmdletBinding()]
param([string]$RepoRoot = '')

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$here = Split-Path -Parent $PSCommandPath
. (Join-Path $here 'RepoBindingCommon.ps1')
. (Join-Path $here 'ApprovalGateCommon.ps1')
. (Join-Path $here 'PipelineFinalizerCommon.ps1')
. (Join-Path $here 'PipelineControlPlaneHostCommon.ps1')
. (Join-Path $here 'SingleJobExecutionScopeCommon.ps1')
. (Join-Path $here 'JobIntakeCommon.ps1')
. (Join-Path $here 'AgentAdapterCommon.ps1')
. (Join-Path $here 'AgentTaskBridgeCommon.ps1')
. (Join-Path $here 'GitHubResidentDispatchCommon.ps1')

function Write-Val([string]$m) { Write-Host $m }

function Get-MainRepo([string]$Hint) {
    if (-not [string]::IsNullOrWhiteSpace($Hint)) {
        return (Get-FinalizerNormalizedPath (Resolve-Path -LiteralPath $Hint).Path)
    }
    return (Get-FinalizerNormalizedPath (Resolve-Path -LiteralPath (Join-Path $here '..')).Path)
}

function New-JobMarkdown {
    param(
        [string]$JobId,
        [string]$Type = 'full_e2e_validation',
        [string]$Allow = 'docs/fixtures/resident/a.md',
        [string]$BodyExtra = ''
    )
    $fm = @(
        '---'
        "job_id: $JobId"
        'created_at: 2026-11-10'
        'created_by: alpha'
        'target_agent: gamma'
        "type: $Type"
        "intake_allow_paths: $Allow"
        'intake_preferred_adapter: cursor_cli_v1'
        '---'
        ''
        "# $JobId"
        $BodyExtra
    ) -join "`n"
    return $fm
}

function Invoke-FxGit {
    param([string]$Root, [string[]]$GitArgs)
    $safe = $Root -replace '\\', '/'
    $all = @('-c', "safe.directory=$safe", '-C', $Root) + $GitArgs
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    $o = & git @all 2>&1
    $c = $LASTEXITCODE
    $ErrorActionPreference = $prev
    return [pscustomobject]@{ ExitCode = $c; Text = (($o | ForEach-Object { "$_" }) -join "`n").TrimEnd() }
}

function New-ResidentFixtureRepo {
    param([string]$Parent)
    $root = Join-Path $Parent 'fx-repo'
    New-Item -ItemType Directory -Force -Path (Join-Path $root 'jobs\inbox') | Out-Null
    New-Item -ItemType Directory -Force -Path (Join-Path $root 'scripts') | Out-Null
    New-Item -ItemType Directory -Force -Path (Join-Path $root 'docs\fixtures\resident') | Out-Null
    [void](Invoke-FxGit $root @('init'))
    [void](Invoke-FxGit $root @('config', 'user.email', 'resident-val@example.invalid'))
    [void](Invoke-FxGit $root @('config', 'user.name', 'Resident Val'))
    [void](Invoke-FxGit $root @('config', 'core.autocrlf', 'false'))

    # Minimal identity marker files so Finalizer identity can be stubbed.
    Set-Content -LiteralPath (Join-Path $root 'README.md') -Value "resident-fixture`n" -Encoding UTF8

    $hist1 = New-JobMarkdown -JobId 'JOB-RESIDENT-HIST-001' -Allow 'docs/fixtures/resident/hist.md'
    if (-not $hist1.EndsWith("`n")) { $hist1 = $hist1 + "`n" }
    $utf8Hist = New-Object System.Text.UTF8Encoding $false
    [IO.File]::WriteAllBytes((Join-Path $root 'jobs\inbox\JOB-RESIDENT-HIST-001.md'), $utf8Hist.GetBytes($hist1))
    [void](Invoke-FxGit $root @('add', '--', 'README.md', 'jobs/inbox/JOB-RESIDENT-HIST-001.md'))
    [void](Invoke-FxGit $root @('commit', '-m', 'baseline hist job'))
    $c0 = (Invoke-FxGit $root @('rev-parse', 'HEAD')).Text.Trim()

    # Simulate origin/main as local main; fetch skipped in validation.
    [void](Invoke-FxGit $root @('branch', '-M', 'main'))
    return [pscustomobject]@{ Root = $root; BaselineCommit = $c0 }
}

function Add-FxJobCommit {
    param([string]$Root, [string]$JobId, [string]$Allow, [string]$Msg)
    $md = New-JobMarkdown -JobId $JobId -Allow $Allow -BodyExtra ("marker=$JobId")
    if (-not $md.EndsWith("`n")) { $md = $md + "`n" }
    $path = Join-Path $Root ('jobs\inbox\' + $JobId + '.md')
    # UTF-8 no BOM so canonical blob bytes SHA matches Get-LiveJobInboxSha256 (no Trim rewrite).
    $utf8 = New-Object System.Text.UTF8Encoding $false
    [IO.File]::WriteAllBytes($path, $utf8.GetBytes($md))
    [void](Invoke-FxGit $Root @('add', '--', ('jobs/inbox/' + $JobId + '.md')))
    [void](Invoke-FxGit $Root @('commit', '-m', $Msg))
    return (Invoke-FxGit $Root @('rev-parse', 'HEAD')).Text.Trim()
}

function New-StubHostScript {
    param([string]$Path, [string]$Mode)
    $body = @'
param(
  [string]$Mode = "Watch",
  [string]$RepoRoot = "",
  [string]$SingleJobId = "",
  [string]$ExpectedLiveContentHash = "",
  [int]$SingleJobMaxRuntimeSec = 3600,
  [switch]$SingleJobApprovalWait
)
Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"
$behavior = [string]$env:RESIDENT_STUB_HOST_BEHAVIOR
if ([string]::IsNullOrWhiteSpace($behavior)) { $behavior = "success" }

$intakeDir = Join-Path $RepoRoot ".pipeline-local\job-intake\jobs"
New-Item -ItemType Directory -Force -Path $intakeDir | Out-Null
$recPath = Join-Path $intakeDir ($SingleJobId + ".json")
$rid = "intake-stub-" + [guid]::NewGuid().ToString("n").Substring(0,8)
$aid = "att-stub-" + [guid]::NewGuid().ToString("n").Substring(0,8)

function Save-Rec {
  param(
    [string]$life,
    [bool]$CompletedNotified = $false,
    [bool]$FailedNotified = $false
  )
  $rec = [ordered]@{
    schema_version = 1
    job_id = $SingleJobId
    content_sha256 = $ExpectedLiveContentHash.ToLowerInvariant()
    lifecycle = $life
    intake_status = "ENQUEUED"
    request_id = $rid
    attempt_id = $aid
    started_notified = $true
    failed_notified = $FailedNotified
    completed_notified = $CompletedNotified
    agent_status = $(if ($life -eq "FAILED") { "FAILED" } else { "SUCCEEDED" })
    validation_status = $(if ($life -eq "FAILED") { "FAILED" } else { "PASSED" })
  }
  $utf8 = New-Object System.Text.UTF8Encoding $false
  [IO.File]::WriteAllText($recPath, (($rec | ConvertTo-Json -Depth 6) + "`n"), $utf8)
}

$lockDir = Join-Path $RepoRoot ".pipeline-local"
New-Item -ItemType Directory -Force -Path $lockDir | Out-Null
$lock = Join-Path $lockDir "control-plane-host.lock"
$payload = @("pid=$PID", ("started_at=" + (Get-Date).ToString("o")), "component=stub-host") -join "`n"
[IO.File]::WriteAllText($lock, $payload + "`n")

try {
  if ($behavior -eq "fail") {
    Save-Rec -life "FAILED" -FailedNotified $true
    Start-Sleep -Milliseconds 400
    exit 0
  }
  if ($behavior -eq "reject") {
    Save-Rec -life "REJECTED" -FailedNotified $true
    Start-Sleep -Milliseconds 400
    exit 0
  }
  if ($behavior -eq "hang") {
    Save-Rec -life "AWAITING_APPROVAL"
    Start-Sleep -Seconds 3600
    exit 0
  }
  if ($behavior -eq "notify-delay") {
    # Long terminal+alive window then notify-before-exit so Observe must wait.
    Save-Rec -life "COMPLETED" -CompletedNotified $false
    Start-Sleep -Milliseconds 2500
    Save-Rec -life "COMPLETED" -CompletedNotified $true
    Start-Sleep -Milliseconds 800
    exit 0
  }
  if ($behavior -eq "notify-never") {
    # Terminal lifecycle without notify flags; exit so observe enters WAITING_NOTIFY.
    Save-Rec -life "COMPLETED" -CompletedNotified $false
    Start-Sleep -Milliseconds 400
    exit 0
  }
  # default success: terminal then brief post-processing window before exit
  Save-Rec -life "AWAITING_APPROVAL"
  Start-Sleep -Milliseconds 200
  Save-Rec -life "COMPLETED" -CompletedNotified $true
  Start-Sleep -Milliseconds 500
  exit 0
}
finally {
  if (Test-Path -LiteralPath $lock) {
    try {
      $raw = Get-Content -LiteralPath $lock -Raw
      if ($raw -match "pid\s*=\s*(\d+)" -and [int]$Matches[1] -eq $PID) {
        Remove-Item -Force -LiteralPath $lock -ErrorAction SilentlyContinue
      }
    } catch {}
  }
}
'@
    $utf8 = New-Object System.Text.UTF8Encoding $false
    [IO.File]::WriteAllText($Path, $body + "`n", $utf8)
}

# --- begin ---
$fail = 0
$main = Get-MainRepo -Hint $RepoRoot
# DISPATCH-029 Change 8: standard battery never touches real Telegram.
$env:RESIDENT_DISPATCH_RESILIENCE_NOTIFY_DRY_RUN = '1'
$env:RESIDENT_DISPATCH_LIFECYCLE_NOTIFY_DRY_RUN = '1'
$env:RESIDENT_DISPATCH_EXEC_GATE_NOTIFY_DRY_RUN = '1'
$env:RESIDENT_DISPATCH_SELECTION_NOTIFY_DRY_RUN = '1'
$env:JOB_INTAKE_NOTIFY_DRY_RUN = '1'
$script:GitHubResidentDispatchResilienceNotifyDryRun = $true
$script:GitHubResidentDispatchLifecycleNotifyDryRun = $true
$script:GitHubResidentDispatchExecGateNotifyDryRun = $true
$script:GitHubResidentDispatchSelectionNotifyDryRun = $true
if (Get-Variable -Name JobIntakeNotifyDryRun -Scope Script -ErrorAction SilentlyContinue) {
    $script:JobIntakeNotifyDryRun = $true
}

Write-Val 'GITHUB_RESIDENT_DISPATCH_VALIDATION=START'
Write-Val ("MAIN_REPO={0}" -f $main)

# Source presence
$need = @(
    'scripts\GitHubResidentDispatchCommon.ps1',
    'scripts\Start-GitHubResidentDispatcher.ps1',
    'scripts\Invoke-GitHubResidentDispatchValidation.ps1'
)
foreach ($rel in $need) {
    if (Test-Path -LiteralPath (Join-Path $main $rel)) {
        Write-Val ("VAL_SOURCE_PRESENT_{0}=PASS" -f ($rel -replace '[\\/]', '_'))
    }
    else {
        Write-Val ("VAL_SOURCE_PRESENT_{0}=FAIL" -f ($rel -replace '[\\/]', '_'))
        $fail++
    }
}

$startSrc = Get-Content -LiteralPath (Join-Path $main 'scripts\Start-GitHubResidentDispatcher.ps1') -Raw -Encoding UTF8
$commonSrc = Get-Content -LiteralPath (Join-Path $main 'scripts\GitHubResidentDispatchCommon.ps1') -Raw -Encoding UTF8
if ($startSrc -match 'DEV_ENTRY=DISABLED' -and $startSrc -match 'CHILD_SINGLE_JOB_HOST_ONLY' `
        -and $startSrc -notmatch 'EnableDevEntry' `
        -and $commonSrc -match '-SingleJobId' -and $commonSrc -match '-ExpectedLiveContentHash' `
        -and $commonSrc -match '-SingleJobApprovalWait') {
    Write-Val 'VAL_START_WIRES_SINGLE_JOB_NO_DEV_ENTRY=PASS'
}
else {
    Write-Val 'VAL_START_WIRES_SINGLE_JOB_NO_DEV_ENTRY=FAIL'
    $fail++
}

if ($commonSrc -match 'activation_baseline' -and $commonSrc -match 'REF_REWIND_OR_DIVERGENCE' `
        -and $commonSrc -match 'HASH_DRIFT' -and $commonSrc -match 'TRUST_MARKER' `
        -and $commonSrc -match 'FOREIGN_HOST_LOCK' -and $commonSrc -match 'rev-list') {
    Write-Val 'VAL_COMMON_HAS_REQUIRED_GATES=PASS'
}
else {
    Write-Val 'VAL_COMMON_HAS_REQUIRED_GATES=FAIL'
    $fail++
}

$tmpRoot = Join-Path $env:TEMP ('resident-dispatch-val-' + [guid]::NewGuid().ToString('n').Substring(0, 8))
New-Item -ItemType Directory -Force -Path $tmpRoot | Out-Null
$env:RESIDENT_VAL_COMMON_ROOT = $main

try {
    $fx = New-ResidentFixtureRepo -Parent $tmpRoot
    $fxRoot = $fx.Root
    # Identity-parseable origin URL + local tip ref (fetch skipped in validation).
    $rAdd = Invoke-FxGit $fxRoot @('remote', 'add', 'origin', 'https://github.com/example/kit-repo.git')
    if ($rAdd.ExitCode -ne 0) { throw ("FIXTURE_REMOTE_ADD_FAILED: " + $rAdd.Text) }
    $rRef = Invoke-FxGit $fxRoot @('update-ref', 'refs/remotes/origin/main', $fx.BaselineCommit)
    if ($rRef.ExitCode -ne 0) { throw ("FIXTURE_ORIGIN_MAIN_REF_FAILED: " + $rRef.Text) }
    $rTip = Invoke-FxGit $fxRoot @('rev-parse', 'origin/main')
    if ($rTip.ExitCode -ne 0 -or [string]::IsNullOrWhiteSpace($rTip.Text)) {
        throw ("FIXTURE_ORIGIN_MAIN_MISSING: " + $rTip.Text)
    }
    Write-Val ("FIXTURE_OK root={0} origin_main={1}" -f $fxRoot, $rTip.Text.Trim())

    $stub = Join-Path $tmpRoot 'Stub-SingleJobHost.ps1'
    New-StubHostScript -Path $stub -Mode 'success'

    # Isolation overrides
    $script:GitHubResidentDispatchSkipFetch = $true
    $script:GitHubResidentDispatchOriginRef = 'origin/main'
    $script:GitHubResidentDispatchHostScriptOverride = $stub
    $script:GitHubResidentDispatchTrustOverride = $true
    $script:GitHubResidentDispatchStateDirOverride = (Join-Path $tmpRoot 'resident-state')
    # Existing Select cases assume launch after cleanliness; VAL_EXECGATE_* clears this.
    $script:GitHubResidentDispatchExecGateAutoApprove = $true
    $script:GitHubResidentDispatchExecGateReceiveDisabled = $true
    $script:GitHubResidentDispatchExecGateNotifyDryRun = $true

    # --- 1) Activation baseline does not queue historical job ---
    $idProbe = Test-GitHubResidentDispatchRepoIdentity -RepoRoot $fxRoot
    $tipProbe = Get-GitHubResidentDispatchOriginTipSha -RepoRoot $fxRoot
    Write-Val ("PRE_ACT id_ok={0} id_reason={1} tip_ok={2} tip_reason={3} tip={4}" -f `
            $idProbe.Ok, $idProbe.Reason, $tipProbe.Ok, $tipProbe.Reason, $tipProbe.Sha)
    $act = Initialize-GitHubResidentDispatchActivation -RepoRoot $fxRoot
    $actSha = ''
    if ($null -ne $act.PSObject.Properties['OriginSha']) { $actSha = [string]$act.OriginSha }
    Write-Val ("ACTIVATION_DETAIL ok={0} reason={1} count={2} sha={3}" -f $act.Ok, $act.Reason, $act.BaselineCount, $actSha)
    $q0 = Read-GitHubResidentDispatchQueue -RepoRoot $fxRoot
    $base = Read-GitHubResidentDispatchBaseline -RepoRoot $fxRoot
    $histQueued = $false
    if ($null -ne $q0 -and $null -ne $q0.PSObject.Properties['items'] -and $null -ne $q0.items) {
        foreach ($it in @($q0.items)) {
            if ([string]$it.job_id -eq 'JOB-RESIDENT-HIST-001') { $histQueued = $true }
        }
    }
    $baseHasHist = $false
    if ($null -ne $base -and $null -ne $base.PSObject.Properties['jobs'] -and $null -ne $base.jobs) {
        foreach ($p in @($base.jobs.PSObject.Properties)) {
            if ($p.Name -eq 'JOB-RESIDENT-HIST-001') { $baseHasHist = $true }
        }
    }
    # Approval state file untouched (none created)
    $apprPath = Join-Path $fxRoot '.pipeline-local\approval-gate-state.json'
    $apprAbsent = -not (Test-Path -LiteralPath $apprPath)
    if ($act.Ok -and $baseHasHist -and (-not $histQueued) -and $apprAbsent -and [int]$act.BaselineCount -ge 1) {
        Write-Val 'VAL_BASELINE_HISTORICAL_UNEXECUTED=PASS'
    }
    else {
        Write-Val ("VAL_BASELINE_HISTORICAL_UNEXECUTED=FAIL act={0} reason={1} baseHist={2} queued={3} apprAbsent={4} count={5}" -f `
                $act.Ok, $act.Reason, $baseHasHist, $histQueued, $apprAbsent, $act.BaselineCount)
        $fail++
    }

    # Seed a fake pending approval for another job; must remain unchanged through cycles.
    New-Item -ItemType Directory -Force -Path (Join-Path $fxRoot '.pipeline-local') | Out-Null
    $seedAppr = @{
        version = 1
        telegram_offset = 100
        tokens = @{ 'deadbeefdeadbeef' = 'JOB-OTHER-PENDING-001' }
        jobs = @{
            'JOB-OTHER-PENDING-001' = @{
                status = 'PENDING_APPROVAL'
                job_sha256 = ('a' * 64)
                notified = $true
            }
        }
    }
    $seedAppr | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $apprPath -Encoding UTF8
    $apprBefore = Get-Content -LiteralPath $apprPath -Raw -Encoding UTF8

    # --- 2) Multi-commit gap: two new jobs across commits while "offline" ---
    $c1 = Add-FxJobCommit -Root $fxRoot -JobId 'JOB-RESIDENT-NEW-A' -Allow 'docs/fixtures/resident/a.md' -Msg 'add A'
    $c2 = Add-FxJobCommit -Root $fxRoot -JobId 'JOB-RESIDENT-NEW-B' -Allow 'docs/fixtures/resident/b.md' -Msg 'add B'
    [void](Invoke-FxGit $fxRoot @('update-ref', 'refs/remotes/origin/main', $c2))

    $sync = Sync-GitHubResidentDispatchQueue -RepoRoot $fxRoot
    $q1 = Read-GitHubResidentDispatchQueue -RepoRoot $fxRoot
    $ids = @($q1.items | ForEach-Object { [string]$_.job_id })
    if ($sync.Ok -and ($ids -contains 'JOB-RESIDENT-NEW-A') -and ($ids -contains 'JOB-RESIDENT-NEW-B') `
            -and ($ids -notcontains 'JOB-RESIDENT-HIST-001')) {
        Write-Val 'VAL_MULTI_COMMIT_GAP_RETAINED=PASS'
    }
    else {
        Write-Val ("VAL_MULTI_COMMIT_GAP_RETAINED=FAIL sync={0} ids={1}" -f $sync.Ok, ($ids -join ','))
        $fail++
    }

    $apprAfterSync = Get-Content -LiteralPath $apprPath -Raw -Encoding UTF8
    if ($apprAfterSync -eq $apprBefore) {
        Write-Val 'VAL_EXISTING_APPROVAL_STATE_UNCHANGED=PASS'
    }
    else {
        Write-Val 'VAL_EXISTING_APPROVAL_STATE_UNCHANGED=FAIL'
        $fail++
    }

    # --- 3) Success then second job without manual restart ---
    $env:RESIDENT_STUB_HOST_BEHAVIOR = 'success'
    $selA = Select-GitHubResidentDispatchNextJob -RepoRoot $fxRoot
    if (-not $selA.Ok -or -not $selA.Selected) {
        Write-Val ("VAL_SELECT_A=FAIL reason={0}" -f $selA.Reason)
        $fail++
    }
    else {
        Write-Val 'VAL_SELECT_A=PASS'
        $deadline = [datetime]::UtcNow.AddSeconds(20)
        $termA = $false
        while ([datetime]::UtcNow -lt $deadline) {
            $obs = Observe-GitHubResidentDispatchSelected -RepoRoot $fxRoot
            if ([bool]$obs.Terminal) { $termA = $true; break }
            Start-Sleep -Milliseconds 300
        }
        if (-not $termA) {
            Write-Val 'VAL_SUCCESS_TERMINAL_A=FAIL'
            $fail++
        }
        else {
            Write-Val ("VAL_SUCCESS_TERMINAL_A=PASS life={0}" -f $obs.Lifecycle)
        }
        $selB = Select-GitHubResidentDispatchNextJob -RepoRoot $fxRoot
        $selBJob = ''
        if ($null -ne $selB -and $null -ne $selB.PSObject.Properties['JobId']) { $selBJob = [string]$selB.JobId }
        if ($selB.Ok -and [bool]$selB.Selected -and $selBJob -eq 'JOB-RESIDENT-NEW-B') {
            Write-Val 'VAL_SUCCESSOR_WITHOUT_RESTART=PASS'
        }
        else {
            Write-Val ("VAL_SUCCESSOR_WITHOUT_RESTART=FAIL reason={0} job={1}" -f $selB.Reason, $selBJob)
            $fail++
        }
        # Finish B
        $deadline = [datetime]::UtcNow.AddSeconds(20)
        while ([datetime]::UtcNow -lt $deadline) {
            $obs = Observe-GitHubResidentDispatchSelected -RepoRoot $fxRoot
            if ([bool]$obs.Terminal) { break }
            Start-Sleep -Milliseconds 300
        }
    }

    # --- 4) Failure leaves dispatcher ready for successor ---
    $c3 = Add-FxJobCommit -Root $fxRoot -JobId 'JOB-RESIDENT-FAIL-1' -Allow 'docs/fixtures/resident/f1.md' -Msg 'add fail1'
    $c4 = Add-FxJobCommit -Root $fxRoot -JobId 'JOB-RESIDENT-OK-2' -Allow 'docs/fixtures/resident/ok2.md' -Msg 'add ok2'
    [void](Invoke-FxGit $fxRoot @('update-ref', 'refs/remotes/origin/main', $c4))
    [void](Sync-GitHubResidentDispatchQueue -RepoRoot $fxRoot)
    $env:RESIDENT_STUB_HOST_BEHAVIOR = 'fail'
    $selF = Select-GitHubResidentDispatchNextJob -RepoRoot $fxRoot
    $deadline = [datetime]::UtcNow.AddSeconds(20)
    $lifeF = ''
    while ([datetime]::UtcNow -lt $deadline) {
        $obs = Observe-GitHubResidentDispatchSelected -RepoRoot $fxRoot
        if ([bool]$obs.Terminal) { $lifeF = [string]$obs.Lifecycle; break }
        Start-Sleep -Milliseconds 300
    }
    $env:RESIDENT_STUB_HOST_BEHAVIOR = 'success'
    $selOk = Select-GitHubResidentDispatchNextJob -RepoRoot $fxRoot
    if ($lifeF -eq 'FAILED' -and $selOk.Ok -and $selOk.Selected) {
        Write-Val 'VAL_FAIL_THEN_SUCCESSOR_READY=PASS'
    }
    else {
        Write-Val ("VAL_FAIL_THEN_SUCCESSOR_READY=FAIL lifeF={0} sel={1}/{2}" -f $lifeF, $selOk.Ok, $selOk.JobId)
        $fail++
    }
    # drain ok successor
    $deadline = [datetime]::UtcNow.AddSeconds(20)
    while ([datetime]::UtcNow -lt $deadline) {
        $obs = Observe-GitHubResidentDispatchSelected -RepoRoot $fxRoot
        if ([bool]$obs.Terminal -or [string]::IsNullOrWhiteSpace((Read-GitHubResidentDispatchState -RepoRoot $fxRoot).selected_job_id)) { break }
        Start-Sleep -Milliseconds 300
    }

    # Preserve fail evidence record
    $failRec = Join-Path $fxRoot '.pipeline-local\job-intake\jobs\JOB-RESIDENT-FAIL-1.json'
    if ((Test-Path -LiteralPath $failRec) -and ((Get-Content $failRec -Raw) -match '"FAILED"')) {
        Write-Val 'VAL_FAILED_EVIDENCE_RETAINED=PASS'
    }
    else {
        Write-Val 'VAL_FAILED_EVIDENCE_RETAINED=FAIL'
        $fail++
    }

    # --- 5) Restart reconcile: no duplicate while owned child alive ---
    $c5 = Add-FxJobCommit -Root $fxRoot -JobId 'JOB-RESIDENT-HANG-1' -Allow 'docs/fixtures/resident/hang.md' -Msg 'add hang'
    [void](Invoke-FxGit $fxRoot @('update-ref', 'refs/remotes/origin/main', $c5))
    [void](Sync-GitHubResidentDispatchQueue -RepoRoot $fxRoot)
    $env:RESIDENT_STUB_HOST_BEHAVIOR = 'hang'
    $selH = Select-GitHubResidentDispatchNextJob -RepoRoot $fxRoot
    Start-Sleep -Milliseconds 600
    $stH = Read-GitHubResidentDispatchState -RepoRoot $fxRoot
    $pid1 = 0
    try { $pid1 = [int]$stH.selected_child_pid } catch { $pid1 = 0 }
    $ownH = Test-GitHubResidentDispatchOwnedChild -RepoRoot $fxRoot -State $stH
    $rep = Repair-GitHubResidentDispatchRestart -RepoRoot $fxRoot
    $pid2 = 0
    try { $pid2 = [int](Read-GitHubResidentDispatchState -RepoRoot $fxRoot).selected_child_pid } catch { $pid2 = 0 }
    if ($selH.Selected -and $rep.Ok -and $rep.Reason -eq 'OWNED_CHILD_ALIVE' -and $pid1 -eq $pid2 -and $pid1 -gt 0) {
        Write-Val 'VAL_RESTART_NO_DUPLICATE_CHILD=PASS'
    }
    else {
        Write-Val ("VAL_RESTART_NO_DUPLICATE_CHILD=FAIL rep={0}/{1} pid1={2} pid2={3} own={4}/{5}/{6}" -f `
                $rep.Ok, $rep.Reason, $pid1, $pid2, $ownH.Ok, $ownH.Reason, $ownH.Certainty)
        $fail++
    }
    # stop owned hang child
    if ($pid2 -gt 0) {
        try { Stop-Process -Id $pid2 -Force -ErrorAction SilentlyContinue } catch { }
        Start-Sleep -Milliseconds 300
    }
    # Observe should BLOCKED (child exit without terminal COMPLETED) or capture AWAITING then blocked
    [void](Observe-GitHubResidentDispatchSelected -RepoRoot $fxRoot)

    # --- 6) Hash drift blocks ---
    $c6 = Add-FxJobCommit -Root $fxRoot -JobId 'JOB-RESIDENT-DRIFT-1' -Allow 'docs/fixtures/resident/drift.md' -Msg 'add drift'
    [void](Invoke-FxGit $fxRoot @('update-ref', 'refs/remotes/origin/main', $c6))
    [void](Sync-GitHubResidentDispatchQueue -RepoRoot $fxRoot)
    $qDrift = Read-GitHubResidentDispatchQueue -RepoRoot $fxRoot
    $driftItem = $null
    foreach ($it in @($qDrift.items)) {
        if ([string]$it.job_id -eq 'JOB-RESIDENT-DRIFT-1' -and [string]$it.status -eq 'queued') { $driftItem = $it; break }
    }
    if ($null -ne $driftItem) {
        # Corrupt queued expected hash to force drift vs tip
        $qDrift = Update-GitHubResidentDispatchQueueItemFields -Queue $qDrift `
            -JobId 'JOB-RESIDENT-DRIFT-1' -ContentSha256 ([string]$driftItem.content_sha256) -Set @{
            content_sha256 = ('b' * 64)
            status         = 'queued'
        }
        # Also need a queued item with wrong hash — re-add manually
        $qh = ConvertTo-GitHubResidentDispatchHashtable $qDrift
        $items = New-Object System.Collections.Generic.List[object]
        foreach ($it in @($qh['items'])) {
            if ([string]$it.job_id -eq 'JOB-RESIDENT-DRIFT-1') {
                $h = ConvertTo-GitHubResidentDispatchHashtable $it
                $h['content_sha256'] = ('b' * 64)
                $h['status'] = 'queued'
                [void]$items.Add([pscustomobject]$h)
            }
            else { [void]$items.Add($it) }
        }
        $qh['items'] = @($items.ToArray())
        Save-GitHubResidentDispatchQueue -RepoRoot $fxRoot -Queue $qh
        $env:RESIDENT_STUB_HOST_BEHAVIOR = 'success'
        $selD = Select-GitHubResidentDispatchNextJob -RepoRoot $fxRoot
        if (-not $selD.Ok -and [string]$selD.Reason -eq 'HASH_DRIFT') {
            Write-Val 'VAL_HASH_DRIFT_BLOCKS=PASS'
        }
        else {
            Write-Val ("VAL_HASH_DRIFT_BLOCKS=FAIL ok={0} reason={1}" -f $selD.Ok, $selD.Reason)
            $fail++
        }
        # Retire drift queue item so later selects are not starved by HASH_DRIFT.
        $qDrift2 = Read-GitHubResidentDispatchQueue -RepoRoot $fxRoot
        $qDrift2 = Update-GitHubResidentDispatchQueueItemFields -Queue $qDrift2 `
            -JobId 'JOB-RESIDENT-DRIFT-1' -ContentSha256 ('b' * 64) -Set @{
            status             = 'terminal'
            terminal_lifecycle = 'BLOCKED'
        }
        Save-GitHubResidentDispatchQueue -RepoRoot $fxRoot -Queue $qDrift2
    }
    else {
        Write-Val 'VAL_HASH_DRIFT_BLOCKS=FAIL missing_queue_item'
        $fail++
    }

    # --- 7) Competing host lock blocks ---
    $st = Read-GitHubResidentDispatchState -RepoRoot $fxRoot
    $st.selected_job_id = ''
    $st.selected_content_sha256 = ''
    $st.selected_child_pid = 0
    $st.status = 'ACTIVE'
    $st.reason = ''
    Save-GitHubResidentDispatchState -RepoRoot $fxRoot -State $st

    $c7 = Add-FxJobCommit -Root $fxRoot -JobId 'JOB-RESIDENT-COMP-1' -Allow 'docs/fixtures/resident/comp.md' -Msg 'add comp'
    [void](Invoke-FxGit $fxRoot @('update-ref', 'refs/remotes/origin/main', $c7))
    [void](Sync-GitHubResidentDispatchQueue -RepoRoot $fxRoot)
    $foreignLock = Join-Path $fxRoot '.pipeline-local\control-plane-host.lock'
    New-Item -ItemType Directory -Force -Path (Split-Path $foreignLock) | Out-Null
    # Use current PID as foreign alive lock holder (resident itself isn't the host child)
    $fp = @("pid=$PID", "started_at=$((Get-Date).ToString('o'))", 'component=foreign-host') -join "`n"
    [IO.File]::WriteAllText($foreignLock, $fp + "`n")
    $selC = Select-GitHubResidentDispatchNextJob -RepoRoot $fxRoot
    if (-not $selC.Ok -and [string]$selC.Reason -eq 'FOREIGN_HOST_LOCK') {
        Write-Val 'VAL_COMPETING_HOST_BLOCKS=PASS'
    }
    else {
        Write-Val ("VAL_COMPETING_HOST_BLOCKS=FAIL ok={0} reason={1}" -f $selC.Ok, $selC.Reason)
        $fail++
    }
    Remove-Item -Force -LiteralPath $foreignLock -ErrorAction SilentlyContinue

    # --- 8) Trust required BLOCKED ---
    $script:GitHubResidentDispatchTrustOverride = $false
    $st = Read-GitHubResidentDispatchState -RepoRoot $fxRoot
    $st.status = 'ACTIVE'
    $st.reason = ''
    Save-GitHubResidentDispatchState -RepoRoot $fxRoot -State $st
    $selT = Select-GitHubResidentDispatchNextJob -RepoRoot $fxRoot
    if (-not $selT.Ok -and [string]$selT.Reason -match 'TRUST_') {
        Write-Val 'VAL_TRUST_REQUIRED_BLOCKS=PASS'
    }
    else {
        Write-Val ("VAL_TRUST_REQUIRED_BLOCKS=FAIL ok={0} reason={1}" -f $selT.Ok, $selT.Reason)
        $fail++
    }
    $script:GitHubResidentDispatchTrustOverride = $true

    # --- 9) Ref rewind blocks ---
    $st = Read-GitHubResidentDispatchState -RepoRoot $fxRoot
    $st.last_seen_origin_sha = $c7
    $st.status = 'ACTIVE'
    Save-GitHubResidentDispatchState -RepoRoot $fxRoot -State $st
    [void](Invoke-FxGit $fxRoot @('update-ref', 'refs/remotes/origin/main', $fx.BaselineCommit))
    $syncR = Sync-GitHubResidentDispatchQueue -RepoRoot $fxRoot
    if (-not $syncR.Ok -and [string]$syncR.Reason -eq 'REF_REWIND_OR_DIVERGENCE') {
        Write-Val 'VAL_REF_REWIND_BLOCKS=PASS'
    }
    else {
        Write-Val ("VAL_REF_REWIND_BLOCKS=FAIL ok={0} reason={1}" -f $syncR.Ok, $syncR.Reason)
        $fail++
    }

    # Approval state still unchanged
    $apprFinal = Get-Content -LiteralPath $apprPath -Raw -Encoding UTF8
    if ($apprFinal -eq $apprBefore) {
        Write-Val 'VAL_APPROVAL_OFFSET_NOT_REWOUND=PASS'
    }
    else {
        Write-Val 'VAL_APPROVAL_OFFSET_NOT_REWOUND=FAIL'
        $fail++
    }

    # --- 10) Canonical blob bytes SHA (LF trailing / CRLF / non-ASCII) == live SHA ---
    function Add-FxRawJobCommit {
        param([string]$Root, [string]$JobId, [byte[]]$RawBytes, [string]$Msg)
        $path = Join-Path $Root ('jobs\inbox\' + $JobId + '.md')
        [IO.File]::WriteAllBytes($path, $RawBytes)
        [void](Invoke-FxGit $Root @('add', '--', ('jobs/inbox/' + $JobId + '.md')))
        [void](Invoke-FxGit $Root @('commit', '-m', $Msg))
        return (Invoke-FxGit $Root @('rev-parse', 'HEAD')).Text.Trim()
    }
    $utf8 = New-Object System.Text.UTF8Encoding $false
    $cases = @(
        @{ Id = 'JOB-RESIDENT-BLOB-LF'; Bytes = $utf8.GetBytes((New-JobMarkdown -JobId 'JOB-RESIDENT-BLOB-LF' -Allow 'docs/fixtures/resident/lf.md') + "`n"); Label = 'LF_TRAILING' },
        @{ Id = 'JOB-RESIDENT-BLOB-CRLF'; Bytes = $utf8.GetBytes(((New-JobMarkdown -JobId 'JOB-RESIDENT-BLOB-CRLF' -Allow 'docs/fixtures/resident/crlf.md') -replace "`n", "`r`n") + "`r`n"); Label = 'CRLF' },
        @{ Id = 'JOB-RESIDENT-BLOB-JP'; Bytes = $utf8.GetBytes((New-JobMarkdown -JobId 'JOB-RESIDENT-BLOB-JP' -Allow 'docs/fixtures/resident/jp.md' -BodyExtra '日本語マーカー') + "`n"); Label = 'NON_ASCII' }
    )
    $blobPass = 0
    $lastBlobTip = ''
    foreach ($c in $cases) {
        $lastBlobTip = Add-FxRawJobCommit -Root $fxRoot -JobId $c.Id -RawBytes $c.Bytes -Msg ('blob ' + $c.Label)
        [void](Invoke-FxGit $fxRoot @('update-ref', 'refs/remotes/origin/main', $lastBlobTip))
        $blob = Get-GitHubResidentDispatchJobContentShaAtRef -RepoRoot $fxRoot -Ref $lastBlobTip -JobId $c.Id
        $rawSha = Get-GitHubResidentDispatchSha256HexFromBytes -Bytes $c.Bytes
        $parity = Test-GitHubResidentDispatchLiveShaParity -RepoRoot $fxRoot -JobId $c.Id -TipSha $lastBlobTip
        if ($blob.Ok -and $blob.Sha256 -eq $rawSha -and $parity.Ok -and $parity.LiveSha -eq $rawSha) {
            $blobPass++
            Write-Val ("VAL_BLOB_LIVE_SHA_{0}=PASS sha={1}" -f $c.Label, $rawSha.Substring(0, 12))
        }
        else {
            Write-Val ("VAL_BLOB_LIVE_SHA_{0}=FAIL blobOk={1} rawEq={2} parity={3}/{4}" -f `
                    $c.Label, $blob.Ok, ($blob.Sha256 -eq $rawSha), $parity.Ok, $parity.Reason)
            $fail++
        }
    }
    if ($blobPass -eq 3) { Write-Val 'VAL_BLOB_LIVE_SHA_MATRIX=PASS' }
    else { Write-Val ("VAL_BLOB_LIVE_SHA_MATRIX=FAIL pass={0}" -f $blobPass); $fail++ }

    # Restore active tip after rewind test side-effects
    if (-not [string]::IsNullOrWhiteSpace($lastBlobTip)) {
        [void](Invoke-FxGit $fxRoot @('update-ref', 'refs/remotes/origin/main', $lastBlobTip))
        $stFix = ConvertTo-GitHubResidentDispatchHashtable (Read-GitHubResidentDispatchState -RepoRoot $fxRoot)
        $stFix['last_seen_origin_sha'] = $lastBlobTip
        $stFix['tip_origin_sha'] = $lastBlobTip
        $stFix['status'] = 'ACTIVE'
        $stFix['reason'] = ''
        $stFix['shutdown'] = $false
        Save-GitHubResidentDispatchState -RepoRoot $fxRoot -State $stFix
    }

    # --- 11) Atomic resident lock / concurrent acquire ---
    $lockPath = Get-GitHubResidentDispatchLockPath -RepoRoot $fxRoot
    if (Test-Path -LiteralPath $lockPath) { Remove-Item -Force -LiteralPath $lockPath -ErrorAction SilentlyContinue }
    $acq1 = Acquire-GitHubResidentDispatchLock -RepoRoot $fxRoot
    $acq2 = Acquire-GitHubResidentDispatchLock -RepoRoot $fxRoot
    if ($acq1.Ok -and (-not $acq2.Ok) -and [string]$acq2.Reason -match 'LOCK_HELD') {
        Write-Val 'VAL_ATOMIC_LOCK_CONCURRENT=PASS'
    }
    else {
        Write-Val ("VAL_ATOMIC_LOCK_CONCURRENT=FAIL a1={0} a2={1}/{2}" -f $acq1.Ok, $acq2.Ok, $acq2.Reason)
        $fail++
    }
    Release-GitHubResidentDispatchLock -LockPath $acq1.LockPath

    # --- 12) Start intent crash: STARTING with no PID must not double-start ---
    $cIntent = Add-FxJobCommit -Root $fxRoot -JobId 'JOB-RESIDENT-INTENT-1' -Allow 'docs/fixtures/resident/intent.md' -Msg 'add intent'
    [void](Invoke-FxGit $fxRoot @('update-ref', 'refs/remotes/origin/main', $cIntent))
    [void](Sync-GitHubResidentDispatchQueue -RepoRoot $fxRoot)
    $env:RESIDENT_STUB_HOST_BEHAVIOR = 'success'
    # Peek hash from queue
    $qI = Read-GitHubResidentDispatchQueue -RepoRoot $fxRoot
    $intentItem = $null
    foreach ($it in @($qI.items)) {
        if ([string]$it.job_id -eq 'JOB-RESIDENT-INTENT-1' -and [string]$it.status -eq 'queued') { $intentItem = $it; break }
    }
    $hostPs1 = Get-GitHubResidentDispatchHostScriptPath -RepoRoot $fxRoot
    $stI = ConvertTo-GitHubResidentDispatchHashtable (Read-GitHubResidentDispatchState -RepoRoot $fxRoot)
    $stI['selected_job_id'] = 'JOB-RESIDENT-INTENT-1'
    $stI['selected_content_sha256'] = [string]$intentItem.content_sha256
    $stI['selected_child_host_script'] = $hostPs1
    $stI['selected_child_args_fp'] = 'deadbeef'
    $stI['selected_start_intent_phase'] = 'STARTING'
    $stI['selected_start_intent_at'] = (Get-Date).ToUniversalTime().ToString('o')
    $stI['selected_child_pid'] = 0
    $stI['status'] = 'STARTING'
    $stI['reason'] = 'CHILD_START_INTENT'
    Save-GitHubResidentDispatchState -RepoRoot $fxRoot -State $stI
    $repI = Repair-GitHubResidentDispatchRestart -RepoRoot $fxRoot
    $stAfter = Read-GitHubResidentDispatchState -RepoRoot $fxRoot
    $pidAfter = 0
    try { $pidAfter = [int]$stAfter.selected_child_pid } catch { $pidAfter = 0 }
    if ($repI.Ok -and $pidAfter -gt 0 -and [string]$stAfter.selected_start_intent_phase -in @('STARTED', 'ADOPTED')) {
        Write-Val ("VAL_START_INTENT_CRASH_RECOVER=PASS pid={0} phase={1}" -f $pidAfter, $stAfter.selected_start_intent_phase)
    }
    else {
        Write-Val ("VAL_START_INTENT_CRASH_RECOVER=FAIL rep={0}/{1} pid={2} phase={3}" -f `
                $repI.Ok, $repI.Reason, $pidAfter, $stAfter.selected_start_intent_phase)
        $fail++
    }
    $deadline = [datetime]::UtcNow.AddSeconds(25)
    while ([datetime]::UtcNow -lt $deadline) {
        $obs = Observe-GitHubResidentDispatchSelected -RepoRoot $fxRoot
        if ([bool]$obs.Terminal) { break }
        Start-Sleep -Milliseconds 300
    }

    # --- 13) Notify-delay: wait notify/post-process; do not clear on terminal alone ---
    $cN = Add-FxJobCommit -Root $fxRoot -JobId 'JOB-RESIDENT-NOTIFY-1' -Allow 'docs/fixtures/resident/notify.md' -Msg 'add notify'
    [void](Invoke-FxGit $fxRoot @('update-ref', 'refs/remotes/origin/main', $cN))
    [void](Sync-GitHubResidentDispatchQueue -RepoRoot $fxRoot)
    $env:RESIDENT_STUB_HOST_BEHAVIOR = 'notify-delay'
    $selN = Select-GitHubResidentDispatchNextJob -RepoRoot $fxRoot
    $sawWaitNotify = $false
    $sawWaitExit = $false
    $termN = $false
    $lastObsReason = ''
    $deadline = [datetime]::UtcNow.AddSeconds(45)
    while ([datetime]::UtcNow -lt $deadline) {
        $obs = Observe-GitHubResidentDispatchSelected -RepoRoot $fxRoot
        $lastObsReason = [string]$obs.Reason
        if ($lastObsReason -eq 'WAITING_NOTIFY_AFTER_TERMINAL') { $sawWaitNotify = $true }
        if ($lastObsReason -eq 'WAITING_CHILD_EXIT_AFTER_TERMINAL') { $sawWaitExit = $true }
        if ([bool]$obs.Terminal) { $termN = $true; break }
        Start-Sleep -Milliseconds 100
    }
    if ($selN.Selected -and ($sawWaitNotify -or $sawWaitExit) -and $termN) {
        Write-Val ("VAL_TERMINAL_WAITS_NOTIFY_EXIT=PASS waitExit={0} waitNotify={1}" -f $sawWaitExit, $sawWaitNotify)
    }
    else {
        Write-Val ("VAL_TERMINAL_WAITS_NOTIFY_EXIT=FAIL sel={0} waitExit={1} waitNotify={2} term={3} last={4}" -f `
                $selN.Selected, $sawWaitExit, $sawWaitNotify, $termN, $lastObsReason)
        $fail++
    }

    # --- 14) Ownership unknown => BLOCKED, no next Job, no kill ---
    $cO = Add-FxJobCommit -Root $fxRoot -JobId 'JOB-RESIDENT-OWN-1' -Allow 'docs/fixtures/resident/own.md' -Msg 'add own'
    [void](Invoke-FxGit $fxRoot @('update-ref', 'refs/remotes/origin/main', $cO))
    [void](Sync-GitHubResidentDispatchQueue -RepoRoot $fxRoot)
    $qO = Read-GitHubResidentDispatchQueue -RepoRoot $fxRoot
    $ownItem = $null
    foreach ($it in @($qO.items)) {
        if ([string]$it.job_id -eq 'JOB-RESIDENT-OWN-1' -and [string]$it.status -eq 'queued') { $ownItem = $it; break }
    }
    $stO = ConvertTo-GitHubResidentDispatchHashtable (Read-GitHubResidentDispatchState -RepoRoot $fxRoot)
    $stO['selected_job_id'] = 'JOB-RESIDENT-OWN-1'
    $stO['selected_content_sha256'] = [string]$ownItem.content_sha256
    $stO['selected_child_pid'] = $PID
    $stO['selected_child_host_script'] = $hostPs1
    $stO['selected_child_args_fp'] = 'x'
    $stO['selected_child_exe'] = 'powershell.exe'
    $stO['selected_child_start_time_utc'] = (Get-Date).ToUniversalTime().AddHours(-5).ToString('o')
    $stO['selected_start_intent_phase'] = 'STARTED'
    $stO['status'] = 'SELECTED'
    $stO['reason'] = 'TEST_FAKE_OWNER'
    Save-GitHubResidentDispatchState -RepoRoot $fxRoot -State $stO
    $obsO = Observe-GitHubResidentDispatchSelected -RepoRoot $fxRoot
    $selNext = Select-GitHubResidentDispatchNextJob -RepoRoot $fxRoot
    $stillSelected = [string](Read-GitHubResidentDispatchState -RepoRoot $fxRoot).selected_job_id -eq 'JOB-RESIDENT-OWN-1'
    $aliveStill = Test-GitHubResidentDispatchProcessAlive -ProcessId $PID
    if (-not $obsO.Ok -and [string]$obsO.Reason -eq 'CHILD_OWNERSHIP_UNKNOWN' `
            -and -not [bool]$selNext.Selected -and $stillSelected -and $aliveStill) {
        Write-Val 'VAL_OWNERSHIP_UNKNOWN_BLOCKS_NO_KILL=PASS'
    }
    else {
        Write-Val ("VAL_OWNERSHIP_UNKNOWN_BLOCKS_NO_KILL=FAIL obs={0}/{1} sel={2} keep={3}" -f `
                $obsO.Ok, $obsO.Reason, $selNext.Selected, $stillSelected)
        $fail++
    }
    # Clear poisoned selection for subsequent Start-entry test
    $stClear = Clear-GitHubResidentDispatchSelectionFields -State (Read-GitHubResidentDispatchState -RepoRoot $fxRoot)
    $hc = ConvertTo-GitHubResidentDispatchHashtable $stClear
    $hc['status'] = 'ACTIVE'
    $hc['reason'] = ''
    Save-GitHubResidentDispatchState -RepoRoot $fxRoot -State $hc
    $qO2 = Update-GitHubResidentDispatchQueueItemFields -Queue (Read-GitHubResidentDispatchQueue -RepoRoot $fxRoot) `
        -JobId 'JOB-RESIDENT-OWN-1' -ContentSha256 ([string]$ownItem.content_sha256) -Set @{
        status             = 'terminal'
        terminal_lifecycle = 'BLOCKED'
    }
    Save-GitHubResidentDispatchQueue -RepoRoot $fxRoot -Queue $qO2

    # --- 15) Real Start-GitHubResidentDispatcher.ps1: MaxCycles (non-sticky) then
    #     deliberate Stop-GitHubResidentDispatch → ResumeFromShutdown ---
    $cS = Add-FxJobCommit -Root $fxRoot -JobId 'JOB-RESIDENT-START-1' -Allow 'docs/fixtures/resident/start.md' -Msg 'add start1'
    $cS2 = Add-FxJobCommit -Root $fxRoot -JobId 'JOB-RESIDENT-START-2' -Allow 'docs/fixtures/resident/start2.md' -Msg 'add start2'
    [void](Invoke-FxGit $fxRoot @('update-ref', 'refs/remotes/origin/main', $cS2))
    $baseJobsBefore = (Read-GitHubResidentDispatchBaseline -RepoRoot $fxRoot).jobs
    $baseCountBefore = @($baseJobsBefore.PSObject.Properties).Count
    $queueBefore = @( (Read-GitHubResidentDispatchQueue -RepoRoot $fxRoot).items ).Count
    $env:RESIDENT_STUB_HOST_BEHAVIOR = 'success'
    $stateDir = [string]$script:GitHubResidentDispatchStateDirOverride
    $env:RESIDENT_DISPATCH_SKIP_FETCH = '1'
    $env:RESIDENT_DISPATCH_HOST_SCRIPT = $stub
    $env:RESIDENT_DISPATCH_TRUST_OVERRIDE = '1'
    $env:RESIDENT_DISPATCH_STATE_DIR = $stateDir
    $env:RESIDENT_DISPATCH_ORIGIN_REF = 'origin/main'
    $startPs1 = Join-Path $main 'scripts\Start-GitHubResidentDispatcher.ps1'
    # First run: MaxCycles clean exit must NOT stamp OPERATOR_SHUTDOWN (DISPATCH-028).
    $p1Args = Format-GitHubResidentDispatchProcessArguments -ArgList @(
        '-NoProfile', '-ExecutionPolicy', 'Bypass',
        '-File', $startPs1,
        '-Mode', 'Watch',
        '-RepoRoot', $fxRoot,
        '-IntervalSeconds', '1',
        '-MaxCycles', '10'
    )
    $p1 = Start-Process -FilePath 'powershell.exe' -ArgumentList $p1Args -PassThru -WindowStyle Minimized `
        -RedirectStandardOutput (Join-Path $tmpRoot 'start1.out.log') `
        -RedirectStandardError (Join-Path $tmpRoot 'start1.err.log')
    $deadline = [datetime]::UtcNow.AddSeconds(120)
    while (-not $p1.HasExited -and [datetime]::UtcNow -lt $deadline) { Start-Sleep -Milliseconds 500 }
    if (-not $p1.HasExited) {
        try { Stop-Process -Id $p1.Id -Force -ErrorAction SilentlyContinue } catch { }
        Write-Val 'VAL_START_ENTRY_STOP_RESUME=FAIL first_start_hang'
        $fail++
    }
    else {
        $out1 = Get-Content (Join-Path $tmpRoot 'start1.out.log') -Raw -ErrorAction SilentlyContinue
        $err1 = Get-Content (Join-Path $tmpRoot 'start1.err.log') -Raw -ErrorAction SilentlyContinue
        $stClean = Read-GitHubResidentDispatchState -RepoRoot $fxRoot
        $shutAfterMax = [bool](Get-GitHubResidentDispatchProp $stClean 'shutdown' $false)
        # Deliberate operator stop stamps sticky shutdown=true.
        [void](Stop-GitHubResidentDispatch -RepoRoot $fxRoot)
        $stDown = Read-GitHubResidentDispatchState -RepoRoot $fxRoot
        $shut = [bool](Get-GitHubResidentDispatchProp $stDown 'shutdown' $false)
        $reasonDown = [string](Get-GitHubResidentDispatchProp $stDown 'reason' '')
        $baseCountAfter = @((Read-GitHubResidentDispatchBaseline -RepoRoot $fxRoot).jobs.PSObject.Properties).Count
        $queueAfterStop = @( (Read-GitHubResidentDispatchQueue -RepoRoot $fxRoot).items ).Count
        # Resume without wiping baseline/queue
        $p2Args = Format-GitHubResidentDispatchProcessArguments -ArgList @(
            '-NoProfile', '-ExecutionPolicy', 'Bypass',
            '-File', $startPs1,
            '-Mode', 'Watch',
            '-RepoRoot', $fxRoot,
            '-IntervalSeconds', '1',
            '-MaxCycles', '8',
            '-ResumeFromShutdown'
        )
        $p2 = Start-Process -FilePath 'powershell.exe' -ArgumentList $p2Args -PassThru -WindowStyle Minimized `
            -RedirectStandardOutput (Join-Path $tmpRoot 'start2.out.log') `
            -RedirectStandardError (Join-Path $tmpRoot 'start2.err.log')
        $deadline = [datetime]::UtcNow.AddSeconds(120)
        while (-not $p2.HasExited -and [datetime]::UtcNow -lt $deadline) { Start-Sleep -Milliseconds 500 }
        if (-not $p2.HasExited) {
            try { Stop-Process -Id $p2.Id -Force -ErrorAction SilentlyContinue } catch { }
            Write-Val 'VAL_START_ENTRY_STOP_RESUME=FAIL resume_hang'
            $fail++
        }
        else {
            $out2 = Get-Content (Join-Path $tmpRoot 'start2.out.log') -Raw -ErrorAction SilentlyContinue
            $baseCountResume = @((Read-GitHubResidentDispatchBaseline -RepoRoot $fxRoot).jobs.PSObject.Properties).Count
            $preserved = ($baseCountBefore -eq $baseCountAfter) -and ($baseCountAfter -eq $baseCountResume) `
                -and ($queueAfterStop -ge $queueBefore)
            $realEntry = ($out1 -match 'RESIDENT_LOCK=ACQUIRED') -and ($out2 -match 'RESUME_FROM_SHUTDOWN ok=True') `
                -and ($out2 -match 'RESIDENT_LOCK=ACQUIRED')
            $maxCyclesHonest = (-not $shutAfterMax) -and ($out1 -match 'MAX_CYCLES')
            $deliberateStop = $shut -and ($reasonDown -eq 'OPERATOR_SHUTDOWN')
            if ($maxCyclesHonest -and $deliberateStop -and $preserved -and $realEntry) {
                Write-Val 'VAL_START_ENTRY_STOP_RESUME=PASS'
            }
            else {
                Write-Val ("VAL_START_ENTRY_STOP_RESUME=FAIL shutAfterMax={0} shut={1} reason={2} preserved={3} realEntry={4} base={5}/{6}/{7} out1={8} err1={9}" -f `
                        $shutAfterMax, $shut, $reasonDown, $preserved, $realEntry, $baseCountBefore, $baseCountAfter, $baseCountResume, `
                        ($(if ($out1) { $out1.Substring(0, [Math]::Min(200, $out1.Length)) } else { '' })), `
                        ($(if ($err1) { $err1.Substring(0, [Math]::Min(200, $err1.Length)) } else { '' })))
                $fail++
            }
        }
    }
    Remove-Item Env:RESIDENT_DISPATCH_SKIP_FETCH -ErrorAction SilentlyContinue
    Remove-Item Env:RESIDENT_DISPATCH_HOST_SCRIPT -ErrorAction SilentlyContinue
    Remove-Item Env:RESIDENT_DISPATCH_TRUST_OVERRIDE -ErrorAction SilentlyContinue
    Remove-Item Env:RESIDENT_DISPATCH_STATE_DIR -ErrorAction SilentlyContinue
    Remove-Item Env:RESIDENT_DISPATCH_ORIGIN_REF -ErrorAction SilentlyContinue

    # Crash-safe JSON: tmp replace leaves readable state
    $stJs = Read-GitHubResidentDispatchState -RepoRoot $fxRoot
    Save-GitHubResidentDispatchState -RepoRoot $fxRoot -State $stJs
    $tmpLeft = Test-Path -LiteralPath ((Get-GitHubResidentDispatchStatePath -RepoRoot $fxRoot) + '.tmp')
    $reRead = Read-GitHubResidentDispatchState -RepoRoot $fxRoot
    if (-not $tmpLeft -and $null -ne $reRead -and [bool]$reRead.activated) {
        Write-Val 'VAL_CRASH_SAFE_JSON_SAVE=PASS'
    }
    else {
        Write-Val 'VAL_CRASH_SAFE_JSON_SAVE=FAIL'
        $fail++
    }

    # --- 16) Finding1: notify never → NOTIFY_TIMEOUT_AFTER_TERMINAL; child not killed; next Job proceeds ---
    # Drain prior queued leftovers so ordered select assertions are stable.
    $qPre16 = Read-GitHubResidentDispatchQueue -RepoRoot $fxRoot
    $listPre16 = New-Object System.Collections.Generic.List[object]
    foreach ($it in @($qPre16.items)) {
        $h = ConvertTo-GitHubResidentDispatchHashtable $it
        if ([string]$h['status'] -eq 'queued') {
            $h['status'] = 'terminal'
            $h['terminal_lifecycle'] = 'SKIPPED'
            $h['block_reason'] = 'VAL_DRAIN'
        }
        [void]$listPre16.Add([pscustomobject]$h)
    }
    $qp16 = ConvertTo-GitHubResidentDispatchHashtable $qPre16
    $qp16['items'] = @($listPre16.ToArray())
    Save-GitHubResidentDispatchQueue -RepoRoot $fxRoot -Queue $qp16
    $stPre16 = Clear-GitHubResidentDispatchSelectionFields -State (Read-GitHubResidentDispatchState -RepoRoot $fxRoot)
    $hp16 = ConvertTo-GitHubResidentDispatchHashtable $stPre16
    $hp16['status'] = 'ACTIVE'
    $hp16['reason'] = ''
    $hp16['shutdown'] = $false
    Save-GitHubResidentDispatchState -RepoRoot $fxRoot -State $hp16

    $script:GitHubResidentDispatchNotifyWaitTimeoutSec = 2
    $cNt = Add-FxJobCommit -Root $fxRoot -JobId 'JOB-RESIDENT-NOTIFY-TO-1' -Allow 'docs/fixtures/resident/nto1.md' -Msg 'add nto1'
    $cNt2 = Add-FxJobCommit -Root $fxRoot -JobId 'JOB-RESIDENT-NOTIFY-TO-NEXT' -Allow 'docs/fixtures/resident/nton.md' -Msg 'add nton'
    [void](Invoke-FxGit $fxRoot @('update-ref', 'refs/remotes/origin/main', $cNt2))
    [void](Sync-GitHubResidentDispatchQueue -RepoRoot $fxRoot)
    $env:RESIDENT_STUB_HOST_BEHAVIOR = 'notify-never'
    $selNt = Select-GitHubResidentDispatchNextJob -RepoRoot $fxRoot
    $deadline = [datetime]::UtcNow.AddSeconds(20)
    $sawWaitN = $false
    $termAtSaved = ''
    while ([datetime]::UtcNow -lt $deadline) {
        $obs = Observe-GitHubResidentDispatchSelected -RepoRoot $fxRoot -NotifyWaitTimeoutSec 2
        if ([string]$obs.Reason -eq 'WAITING_NOTIFY_AFTER_TERMINAL') {
            $sawWaitN = $true
            $termAtSaved = [string](Read-GitHubResidentDispatchState -RepoRoot $fxRoot).selected_terminal_observed_at
            break
        }
        if ([bool]$obs.Terminal) { break }
        Start-Sleep -Milliseconds 150
    }
    # Advance durable clock past timeout without killing; restart Observe uses persisted terminal_at.
    if (-not [string]::IsNullOrWhiteSpace($termAtSaved)) {
        $baseDt = [datetime]::Parse($termAtSaved, $null, [Globalization.DateTimeStyles]::RoundtripKind).ToUniversalTime()
        $script:GitHubResidentDispatchUtcNowOverride = $baseDt.AddSeconds(5)
    }
    else {
        $script:GitHubResidentDispatchUtcNowOverride = [datetime]::UtcNow.AddSeconds(30)
    }
    $obsTo = Observe-GitHubResidentDispatchSelected -RepoRoot $fxRoot -NotifyWaitTimeoutSec 2
    $script:GitHubResidentDispatchUtcNowOverride = $null
    $qNt = Read-GitHubResidentDispatchQueue -RepoRoot $fxRoot
    $ntoItem = $null
    foreach ($it in @($qNt.items)) {
        if ([string]$it.job_id -eq 'JOB-RESIDENT-NOTIFY-TO-1') { $ntoItem = $it; break }
    }
    $brN = ''
    $obsLife = ''
    if ($null -ne $ntoItem) {
        if ($null -ne $ntoItem.PSObject.Properties['block_reason']) { $brN = [string]$ntoItem.block_reason }
        if ($null -ne $ntoItem.PSObject.Properties['observed_lifecycle']) { $obsLife = [string]$ntoItem.observed_lifecycle }
    }
    # Fabricated notify check: intake record must still have completed_notified false
    $intakeNt = Join-Path $fxRoot '.pipeline-local\job-intake\jobs\JOB-RESIDENT-NOTIFY-TO-1.json'
    $notifyFabricated = $false
    if (Test-Path -LiteralPath $intakeNt) {
        $rawNt = Get-Content -LiteralPath $intakeNt -Raw -Encoding UTF8
        if ($rawNt -match '"completed_notified"\s*:\s*true') { $notifyFabricated = $true }
    }
    $env:RESIDENT_STUB_HOST_BEHAVIOR = 'success'
    $selNextNt = Select-GitHubResidentDispatchNextJob -RepoRoot $fxRoot
    $nextNtJob = ''
    if ($null -ne $selNextNt -and $null -ne $selNextNt.PSObject.Properties['JobId']) { $nextNtJob = [string]$selNextNt.JobId }
    if ($selNt.Selected -and $sawWaitN -and [string]$obsTo.Reason -eq 'NOTIFY_TIMEOUT_AFTER_TERMINAL' `
            -and $brN -eq 'NOTIFY_TIMEOUT_AFTER_TERMINAL' -and $obsLife -eq 'COMPLETED' `
            -and (-not $notifyFabricated) -and $nextNtJob -eq 'JOB-RESIDENT-NOTIFY-TO-NEXT') {
        Write-Val 'VAL_NOTIFY_TIMEOUT_BLOCKS_AND_CONTINUES=PASS'
    }
    else {
        Write-Val ("VAL_NOTIFY_TIMEOUT_BLOCKS_AND_CONTINUES=FAIL wait={0} obs={1} br={2} life={3} fab={4} next={5}" -f `
                $sawWaitN, $obsTo.Reason, $brN, $obsLife, $notifyFabricated, $nextNtJob)
        $fail++
    }
    # Drain next
    $deadline = [datetime]::UtcNow.AddSeconds(20)
    while ([datetime]::UtcNow -lt $deadline) {
        $obs = Observe-GitHubResidentDispatchSelected -RepoRoot $fxRoot
        if ([bool]$obs.Terminal -or [string]$obs.Reason -eq 'NO_SELECTION') { break }
        Start-Sleep -Milliseconds 200
    }

    # --- 17) Finding1: notify before timeout → normal TERMINAL ---
    $script:GitHubResidentDispatchNotifyWaitTimeoutSec = 900
    $cOk = Add-FxJobCommit -Root $fxRoot -JobId 'JOB-RESIDENT-NOTIFY-OK-1' -Allow 'docs/fixtures/resident/nok.md' -Msg 'add nok'
    [void](Invoke-FxGit $fxRoot @('update-ref', 'refs/remotes/origin/main', $cOk))
    [void](Sync-GitHubResidentDispatchQueue -RepoRoot $fxRoot)
    $env:RESIDENT_STUB_HOST_BEHAVIOR = 'notify-delay'
    $selOkN = Select-GitHubResidentDispatchNextJob -RepoRoot $fxRoot
    $termOk = $false
    $blockedOk = $false
    $deadline = [datetime]::UtcNow.AddSeconds(45)
    while ([datetime]::UtcNow -lt $deadline) {
        $obs = Observe-GitHubResidentDispatchSelected -RepoRoot $fxRoot -NotifyWaitTimeoutSec 900
        if ([string]$obs.Reason -eq 'NOTIFY_TIMEOUT_AFTER_TERMINAL') { $blockedOk = $true; break }
        if ([bool]$obs.Terminal -and [string]$obs.Reason -eq 'TERMINAL') { $termOk = $true; break }
        Start-Sleep -Milliseconds 100
    }
    if ($selOkN.Selected -and $termOk -and (-not $blockedOk)) {
        Write-Val 'VAL_NOTIFY_BEFORE_TIMEOUT_COMPLETES=PASS'
    }
    else {
        Write-Val ("VAL_NOTIFY_BEFORE_TIMEOUT_COMPLETES=FAIL sel={0} term={1} blocked={2}" -f $selOkN.Selected, $termOk, $blockedOk)
        $fail++
    }

    # --- 18) Finding1: restart during notify wait — timestamp survives; timeout from first observe ---
    $cRs = Add-FxJobCommit -Root $fxRoot -JobId 'JOB-RESIDENT-NOTIFY-RS-1' -Allow 'docs/fixtures/resident/nrs.md' -Msg 'add nrs'
    [void](Invoke-FxGit $fxRoot @('update-ref', 'refs/remotes/origin/main', $cRs))
    [void](Sync-GitHubResidentDispatchQueue -RepoRoot $fxRoot)
    $env:RESIDENT_STUB_HOST_BEHAVIOR = 'notify-never'
    [void](Select-GitHubResidentDispatchNextJob -RepoRoot $fxRoot)
    $deadline = [datetime]::UtcNow.AddSeconds(20)
    $firstAt = ''
    while ([datetime]::UtcNow -lt $deadline) {
        $obs = Observe-GitHubResidentDispatchSelected -RepoRoot $fxRoot -NotifyWaitTimeoutSec 10
        if ([string]$obs.Reason -eq 'WAITING_NOTIFY_AFTER_TERMINAL') {
            $firstAt = [string](Read-GitHubResidentDispatchState -RepoRoot $fxRoot).selected_terminal_observed_at
            break
        }
        Start-Sleep -Milliseconds 150
    }
    # Simulate restart: re-read state (durable), do not clear terminal_observed_at
    $stRs = Read-GitHubResidentDispatchState -RepoRoot $fxRoot
    $atAfterRestart = [string](Get-GitHubResidentDispatchProp $stRs 'selected_terminal_observed_at' '')
    $script:GitHubResidentDispatchUtcNowOverride = ([datetime]::Parse($firstAt, $null, [Globalization.DateTimeStyles]::RoundtripKind).ToUniversalTime()).AddSeconds(12)
    $obsRs = Observe-GitHubResidentDispatchSelected -RepoRoot $fxRoot -NotifyWaitTimeoutSec 10
    $script:GitHubResidentDispatchUtcNowOverride = $null
    if ((-not [string]::IsNullOrWhiteSpace($firstAt)) -and ($firstAt -eq $atAfterRestart) `
            -and [string]$obsRs.Reason -eq 'NOTIFY_TIMEOUT_AFTER_TERMINAL') {
        Write-Val 'VAL_NOTIFY_TIMEOUT_SURVIVES_RESTART=PASS'
    }
    else {
        Write-Val ("VAL_NOTIFY_TIMEOUT_SURVIVES_RESTART=FAIL first={0} after={1} obs={2}" -f $firstAt, $atAfterRestart, $obsRs.Reason)
        $fail++
    }

    # --- 19) Finding2: same Job ID hash change after terminal / while queued / baseline ---
    # Retire leftover queued items so fresh-ID dispatch assertions are not starved by earlier cases.
    $qDrain = Read-GitHubResidentDispatchQueue -RepoRoot $fxRoot
    $listDrain = New-Object System.Collections.Generic.List[object]
    foreach ($it in @($qDrain.items)) {
        $h = ConvertTo-GitHubResidentDispatchHashtable $it
        if ([string]$h['status'] -eq 'queued') {
            $h['status'] = 'terminal'
            $h['terminal_lifecycle'] = 'SKIPPED'
            $h['block_reason'] = 'VAL_DRAIN'
        }
        [void]$listDrain.Add([pscustomobject]$h)
    }
    $qd = ConvertTo-GitHubResidentDispatchHashtable $qDrain
    $qd['items'] = @($listDrain.ToArray())
    Save-GitHubResidentDispatchQueue -RepoRoot $fxRoot -Queue $qd
    $stDrain = Clear-GitHubResidentDispatchSelectionFields -State (Read-GitHubResidentDispatchState -RepoRoot $fxRoot)
    $hd = ConvertTo-GitHubResidentDispatchHashtable $stDrain
    $hd['status'] = 'ACTIVE'
    $hd['reason'] = ''
    $hd['shutdown'] = $false
    Save-GitHubResidentDispatchState -RepoRoot $fxRoot -State $hd

    function Get-QueueBlockReason([string]$Root, [string]$JobId) {
        $q = Read-GitHubResidentDispatchQueue -RepoRoot $Root
        foreach ($it in @($q.items)) {
            if ([string]$it.job_id -eq $JobId) {
                $br = ''
                if ($null -ne $it.PSObject.Properties['block_reason']) { $br = [string]$it.block_reason }
                $rej = ''
                if ($null -ne $it.PSObject.Properties['observed_hash_rejected']) { $rej = [string]$it.observed_hash_rejected }
                $sha = [string]$it.content_sha256
                return [pscustomobject]@{ BlockReason = $br; Rejected = $rej; KnownSha = $sha; Status = [string]$it.status }
            }
        }
        return $null
    }
    function Assert-NotQueuedNewHash([string]$Root, [string]$JobId, [string]$NewSha) {
        $q = Read-GitHubResidentDispatchQueue -RepoRoot $Root
        foreach ($it in @($q.items)) {
            if ([string]$it.job_id -eq $JobId -and ([string]$it.content_sha256).ToLowerInvariant() -eq $NewSha.ToLowerInvariant() `
                    -and [string]$it.status -eq 'queued') { return $false }
        }
        return $true
    }

    # 19a) after terminal outcome
    $cH1 = Add-FxJobCommit -Root $fxRoot -JobId 'JOB-RESIDENT-HASH-TERM' -Allow 'docs/fixtures/resident/ht.md' -Msg 'hash term v1'
    $shaH1 = (Get-GitHubResidentDispatchJobContentShaAtRef -RepoRoot $fxRoot -Ref $cH1 -JobId 'JOB-RESIDENT-HASH-TERM').Sha256
    [void](Invoke-FxGit $fxRoot @('update-ref', 'refs/remotes/origin/main', $cH1))
    [void](Sync-GitHubResidentDispatchQueue -RepoRoot $fxRoot)
    $env:RESIDENT_STUB_HOST_BEHAVIOR = 'success'
    [void](Select-GitHubResidentDispatchNextJob -RepoRoot $fxRoot)
    $deadline = [datetime]::UtcNow.AddSeconds(20)
    while ([datetime]::UtcNow -lt $deadline) {
        $obs = Observe-GitHubResidentDispatchSelected -RepoRoot $fxRoot
        if ([bool]$obs.Terminal) { break }
        Start-Sleep -Milliseconds 200
    }
    $cH1b = Add-FxJobCommit -Root $fxRoot -JobId 'JOB-RESIDENT-HASH-TERM' -Allow 'docs/fixtures/resident/ht2.md' -Msg 'hash term v2'
    $shaH1b = (Get-GitHubResidentDispatchJobContentShaAtRef -RepoRoot $fxRoot -Ref $cH1b -JobId 'JOB-RESIDENT-HASH-TERM').Sha256
    $cFresh1 = Add-FxJobCommit -Root $fxRoot -JobId 'JOB-RESIDENT-FRESH-AFTER-TERM' -Allow 'docs/fixtures/resident/fat.md' -Msg 'fresh after term'
    [void](Invoke-FxGit $fxRoot @('update-ref', 'refs/remotes/origin/main', $cFresh1))
    [void](Sync-GitHubResidentDispatchQueue -RepoRoot $fxRoot)
    $evTerm = Get-QueueBlockReason -Root $fxRoot -JobId 'JOB-RESIDENT-HASH-TERM'
    $noNewTerm = Assert-NotQueuedNewHash -Root $fxRoot -JobId 'JOB-RESIDENT-HASH-TERM' -NewSha $shaH1b
    $selFresh1 = Select-GitHubResidentDispatchNextJob -RepoRoot $fxRoot
    $fresh1 = ''
    if ($null -ne $selFresh1.PSObject.Properties['JobId']) { $fresh1 = [string]$selFresh1.JobId }
    if ($evTerm -and $evTerm.BlockReason -eq 'JOB_ID_HASH_CHANGED' -and $evTerm.KnownSha -eq $shaH1 `
            -and $evTerm.Rejected -eq $shaH1b -and $noNewTerm -and $fresh1 -eq 'JOB-RESIDENT-FRESH-AFTER-TERM') {
        Write-Val 'VAL_HASH_CHANGE_AFTER_TERMINAL=PASS'
    }
    else {
        Write-Val ("VAL_HASH_CHANGE_AFTER_TERMINAL=FAIL br={0} known={1} rej={2} noNew={3} fresh={4}" -f `
                $(if ($evTerm) { $evTerm.BlockReason } else { 'null' }), `
                $(if ($evTerm) { $evTerm.KnownSha } else { '' }), `
                $(if ($evTerm) { $evTerm.Rejected } else { '' }), $noNewTerm, $fresh1)
        $fail++
    }
    $deadline = [datetime]::UtcNow.AddSeconds(20)
    while ([datetime]::UtcNow -lt $deadline) {
        $obs = Observe-GitHubResidentDispatchSelected -RepoRoot $fxRoot
        if ([bool]$obs.Terminal -or [string]$obs.Reason -eq 'NO_SELECTION') { break }
        Start-Sleep -Milliseconds 200
    }

    # 19b) while still queued
    $cQ1 = Add-FxJobCommit -Root $fxRoot -JobId 'JOB-RESIDENT-HASH-QUEUED' -Allow 'docs/fixtures/resident/hq.md' -Msg 'hash queued v1'
    $shaQ1 = (Get-GitHubResidentDispatchJobContentShaAtRef -RepoRoot $fxRoot -Ref $cQ1 -JobId 'JOB-RESIDENT-HASH-QUEUED').Sha256
    [void](Invoke-FxGit $fxRoot @('update-ref', 'refs/remotes/origin/main', $cQ1))
    [void](Sync-GitHubResidentDispatchQueue -RepoRoot $fxRoot)
    $cQ1b = Add-FxJobCommit -Root $fxRoot -JobId 'JOB-RESIDENT-HASH-QUEUED' -Allow 'docs/fixtures/resident/hq2.md' -Msg 'hash queued v2'
    $shaQ1b = (Get-GitHubResidentDispatchJobContentShaAtRef -RepoRoot $fxRoot -Ref $cQ1b -JobId 'JOB-RESIDENT-HASH-QUEUED').Sha256
    $cFresh2 = Add-FxJobCommit -Root $fxRoot -JobId 'JOB-RESIDENT-FRESH-AFTER-QUEUE' -Allow 'docs/fixtures/resident/faq.md' -Msg 'fresh after queue'
    [void](Invoke-FxGit $fxRoot @('update-ref', 'refs/remotes/origin/main', $cFresh2))
    [void](Sync-GitHubResidentDispatchQueue -RepoRoot $fxRoot)
    $evQ = Get-QueueBlockReason -Root $fxRoot -JobId 'JOB-RESIDENT-HASH-QUEUED'
    $noNewQ = Assert-NotQueuedNewHash -Root $fxRoot -JobId 'JOB-RESIDENT-HASH-QUEUED' -NewSha $shaQ1b
    $selFresh2 = Select-GitHubResidentDispatchNextJob -RepoRoot $fxRoot
    $fresh2 = ''
    if ($null -ne $selFresh2.PSObject.Properties['JobId']) { $fresh2 = [string]$selFresh2.JobId }
    if ($evQ -and $evQ.BlockReason -eq 'JOB_ID_HASH_CHANGED' -and $evQ.KnownSha -eq $shaQ1 `
            -and $evQ.Rejected -eq $shaQ1b -and $noNewQ -and $fresh2 -eq 'JOB-RESIDENT-FRESH-AFTER-QUEUE') {
        Write-Val 'VAL_HASH_CHANGE_WHILE_QUEUED=PASS'
    }
    else {
        Write-Val ("VAL_HASH_CHANGE_WHILE_QUEUED=FAIL br={0} knownEq={1} noNew={2} fresh={3}" -f `
                $(if ($evQ) { $evQ.BlockReason } else { 'null' }), `
                ($(if ($evQ) { $evQ.KnownSha -eq $shaQ1 } else { $false })), $noNewQ, $fresh2)
        $fail++
    }
    # Clear selection if any from fresh2 without running full host if needed
    if ($fresh2 -eq 'JOB-RESIDENT-FRESH-AFTER-QUEUE') {
        $deadline = [datetime]::UtcNow.AddSeconds(20)
        $env:RESIDENT_STUB_HOST_BEHAVIOR = 'success'
        while ([datetime]::UtcNow -lt $deadline) {
            $obs = Observe-GitHubResidentDispatchSelected -RepoRoot $fxRoot
            if ([bool]$obs.Terminal -or [string]$obs.Reason -eq 'NO_SELECTION') { break }
            Start-Sleep -Milliseconds 200
        }
    }

    # 19c) activation-baseline Job ID with changed hash
    $baseHistSha = ''
    $baseObj = Read-GitHubResidentDispatchBaseline -RepoRoot $fxRoot
    foreach ($p in @($baseObj.jobs.PSObject.Properties)) {
        if ($p.Name -eq 'JOB-RESIDENT-HIST-001') { $baseHistSha = ([string]$p.Value).ToLowerInvariant() }
    }
    $cHist2 = Add-FxJobCommit -Root $fxRoot -JobId 'JOB-RESIDENT-HIST-001' -Allow 'docs/fixtures/resident/hist2.md' -Msg 'rewrite hist'
    $shaHist2 = (Get-GitHubResidentDispatchJobContentShaAtRef -RepoRoot $fxRoot -Ref $cHist2 -JobId 'JOB-RESIDENT-HIST-001').Sha256
    $cFresh3 = Add-FxJobCommit -Root $fxRoot -JobId 'JOB-RESIDENT-FRESH-AFTER-BASE' -Allow 'docs/fixtures/resident/fab.md' -Msg 'fresh after base'
    [void](Invoke-FxGit $fxRoot @('update-ref', 'refs/remotes/origin/main', $cFresh3))
    [void](Sync-GitHubResidentDispatchQueue -RepoRoot $fxRoot)
    $evB = Get-QueueBlockReason -Root $fxRoot -JobId 'JOB-RESIDENT-HIST-001'
    $noNewB = Assert-NotQueuedNewHash -Root $fxRoot -JobId 'JOB-RESIDENT-HIST-001' -NewSha $shaHist2
    $baseUnchanged = $false
    $baseObj2 = Read-GitHubResidentDispatchBaseline -RepoRoot $fxRoot
    foreach ($p in @($baseObj2.jobs.PSObject.Properties)) {
        if ($p.Name -eq 'JOB-RESIDENT-HIST-001') {
            $baseUnchanged = (([string]$p.Value).ToLowerInvariant() -eq $baseHistSha)
        }
    }
    $selFresh3 = Select-GitHubResidentDispatchNextJob -RepoRoot $fxRoot
    $fresh3 = ''
    if ($null -ne $selFresh3.PSObject.Properties['JobId']) { $fresh3 = [string]$selFresh3.JobId }
    if ($evB -and $evB.BlockReason -eq 'JOB_ID_HASH_CHANGED' -and $evB.KnownSha -eq $baseHistSha `
            -and $evB.Rejected -eq $shaHist2 -and $noNewB -and $baseUnchanged `
            -and $fresh3 -eq 'JOB-RESIDENT-FRESH-AFTER-BASE') {
        Write-Val 'VAL_HASH_CHANGE_BASELINE_ID=PASS'
    }
    else {
        Write-Val ("VAL_HASH_CHANGE_BASELINE_ID=FAIL br={0} baseKeep={1} noNew={2} fresh={3}" -f `
                $(if ($evB) { $evB.BlockReason } else { 'null' }), $baseUnchanged, $noNewB, $fresh3)
        $fail++
    }

    # Drain after hash-change selects so materialize cases are deterministic.
    $deadline = [datetime]::UtcNow.AddSeconds(25)
    $env:RESIDENT_STUB_HOST_BEHAVIOR = 'success'
    while ([datetime]::UtcNow -lt $deadline) {
        $obs = Observe-GitHubResidentDispatchSelected -RepoRoot $fxRoot
        if ([bool]$obs.Terminal -or [string]$obs.Reason -eq 'NO_SELECTION') { break }
        Start-Sleep -Milliseconds 200
    }
    $qPre20 = Read-GitHubResidentDispatchQueue -RepoRoot $fxRoot
    $listPre20 = New-Object System.Collections.Generic.List[object]
    foreach ($it in @($qPre20.items)) {
        $h = ConvertTo-GitHubResidentDispatchHashtable $it
        if ([string]$h['status'] -eq 'queued') {
            $h['status'] = 'terminal'
            $h['terminal_lifecycle'] = 'SKIPPED'
            $h['block_reason'] = 'VAL_DRAIN'
        }
        [void]$listPre20.Add([pscustomobject]$h)
    }
    $qp20 = ConvertTo-GitHubResidentDispatchHashtable $qPre20
    $qp20['items'] = @($listPre20.ToArray())
    Save-GitHubResidentDispatchQueue -RepoRoot $fxRoot -Queue $qp20
    $stPre20 = Clear-GitHubResidentDispatchSelectionFields -State (Read-GitHubResidentDispatchState -RepoRoot $fxRoot)
    $hp20 = ConvertTo-GitHubResidentDispatchHashtable $stPre20
    $hp20['status'] = 'ACTIVE'
    $hp20['reason'] = ''
    $hp20['shutdown'] = $false
    Save-GitHubResidentDispatchState -RepoRoot $fxRoot -State $hp20

    # --- 20) Finding JOB-003: materialize missing Job file before live SHA parity ---
    $cMat = Add-FxJobCommit -Root $fxRoot -JobId 'JOB-RESIDENT-MAT-1' -Allow 'docs/fixtures/resident/mat1.md' -Msg 'add mat1'
    $shaMat = (Get-GitHubResidentDispatchJobContentShaAtRef -RepoRoot $fxRoot -Ref $cMat -JobId 'JOB-RESIDENT-MAT-1').Sha256
    [void](Invoke-FxGit $fxRoot @('update-ref', 'refs/remotes/origin/main', $cMat))
    [void](Sync-GitHubResidentDispatchQueue -RepoRoot $fxRoot)
    $matPath = Join-Path $fxRoot 'jobs\inbox\JOB-RESIDENT-MAT-1.md'
    if (Test-Path -LiteralPath $matPath) { Remove-Item -Force -LiteralPath $matPath }
    $env:RESIDENT_STUB_HOST_BEHAVIOR = 'success'
    $selMat = Select-GitHubResidentDispatchNextJob -RepoRoot $fxRoot
    $stMat = Read-GitHubResidentDispatchState -RepoRoot $fxRoot
    $diskSha = ''
    if (Test-Path -LiteralPath $matPath) {
        $diskSha = Get-GitHubResidentDispatchSha256HexFromBytes -Bytes ([IO.File]::ReadAllBytes($matPath))
    }
    $matEv = ([string]$stMat.last_materialized_job_id -eq 'JOB-RESIDENT-MAT-1') `
        -and ([string]$stMat.last_materialized_content_sha256 -eq $shaMat) `
        -and (-not [string]::IsNullOrWhiteSpace([string]$stMat.last_materialized_at))
    if ($selMat.Selected -and $selMat.Ok -and $diskSha -eq $shaMat -and $matEv `
            -and [int]$stMat.selected_child_pid -gt 0) {
        Write-Val 'VAL_MATERIALIZE_MISSING_JOB_FILE=PASS'
    }
    else {
        Write-Val ("VAL_MATERIALIZE_MISSING_JOB_FILE=FAIL sel={0}/{1} diskEq={2} ev={3} pid={4}" -f `
                $selMat.Selected, $selMat.Reason, ($diskSha -eq $shaMat), $matEv, $stMat.selected_child_pid)
        $fail++
    }
    $deadline = [datetime]::UtcNow.AddSeconds(20)
    while ([datetime]::UtcNow -lt $deadline) {
        $obs = Observe-GitHubResidentDispatchSelected -RepoRoot $fxRoot
        if ([bool]$obs.Terminal -or [string]$obs.Reason -eq 'NO_SELECTION') { break }
        Start-Sleep -Milliseconds 200
    }

    # Finalizer gate probe (while tree is otherwise clean): untracked jobs/inbox → UNRELATED_UNTRACKED
    # when not in allow_paths. Informational for manifest; do not weaken Finalizer.
    if (Get-Command Get-WorkingTreeClassification -ErrorAction SilentlyContinue) {
        $probeJob = 'JOB-RESIDENT-MAT-PROBE'
        $probePath = Join-Path $fxRoot ('jobs\inbox\' + $probeJob + '.md')
        $utf8p = New-Object System.Text.UTF8Encoding $false
        [IO.File]::WriteAllBytes($probePath, $utf8p.GetBytes("# probe`n"))
        $cls = Get-WorkingTreeClassification -RepoRoot $fxRoot -AllowPaths @('docs/fixtures/resident/a.md')
        $hasUnrel = $false
        foreach ($u in @($cls.UnrelatedUntracked)) {
            if ([string]$u -match 'jobs/inbox/') { $hasUnrel = $true; break }
        }
        if (-not $cls.Ok -and [string]$cls.Reason -eq 'UNRELATED_UNTRACKED' -and $hasUnrel) {
            Write-Val 'VAL_FINALIZER_UNTRACKED_INBOX_GATE=PASS reason=UNRELATED_UNTRACKED'
        }
        else {
            Write-Val ("VAL_FINALIZER_UNTRACKED_INBOX_GATE=FAIL ok={0} reason={1} hasInbox={2}" -f `
                    $cls.Ok, $cls.Reason, $hasUnrel)
            $fail++
        }
        Remove-Item -Force -LiteralPath $probePath -ErrorAction SilentlyContinue
    }
    else {
        Write-Val 'VAL_FINALIZER_UNTRACKED_INBOX_GATE=NOT_RUN missing_Get-WorkingTreeClassification'
    }

    # 20b) existing on-disk mismatch: no overwrite
    $cEx = Add-FxJobCommit -Root $fxRoot -JobId 'JOB-RESIDENT-MAT-EXIST' -Allow 'docs/fixtures/resident/mate.md' -Msg 'add mate'
    $shaEx = (Get-GitHubResidentDispatchJobContentShaAtRef -RepoRoot $fxRoot -Ref $cEx -JobId 'JOB-RESIDENT-MAT-EXIST').Sha256
    [void](Invoke-FxGit $fxRoot @('update-ref', 'refs/remotes/origin/main', $cEx))
    [void](Sync-GitHubResidentDispatchQueue -RepoRoot $fxRoot)
    $exPath = Join-Path $fxRoot 'jobs\inbox\JOB-RESIDENT-MAT-EXIST.md'
    $poison = New-Object System.Text.UTF8Encoding $false
    $poisonBytes = $poison.GetBytes("poison-not-tip-bytes`n")
    [IO.File]::WriteAllBytes($exPath, $poisonBytes)
    $beforeEx = Get-GitHubResidentDispatchSha256HexFromBytes -Bytes ([IO.File]::ReadAllBytes($exPath))
    $selEx = Select-GitHubResidentDispatchNextJob -RepoRoot $fxRoot
    $afterEx = Get-GitHubResidentDispatchSha256HexFromBytes -Bytes ([IO.File]::ReadAllBytes($exPath))
    if (-not $selEx.Ok -and [string]$selEx.Reason -eq 'BLOB_LIVE_SHA_MISMATCH' `
            -and $beforeEx -eq $afterEx -and $afterEx -ne $shaEx) {
        Write-Val 'VAL_MATERIALIZE_NO_OVERWRITE_MISMATCH=PASS'
    }
    else {
        Write-Val ("VAL_MATERIALIZE_NO_OVERWRITE_MISMATCH=FAIL ok={0} reason={1} preserved={2}" -f `
                $selEx.Ok, $selEx.Reason, ($beforeEx -eq $afterEx))
        $fail++
    }
    # restore tip bytes so later git ops stay consistent; retire queue item
    $blobEx = Get-GitHubResidentDispatchJobContentShaAtRef -RepoRoot $fxRoot -Ref $cEx -JobId 'JOB-RESIDENT-MAT-EXIST'
    [IO.File]::WriteAllBytes($exPath, [byte[]]$blobEx.Bytes)
    $qEx = Update-GitHubResidentDispatchQueueItemFields -Queue (Read-GitHubResidentDispatchQueue -RepoRoot $fxRoot) `
        -JobId 'JOB-RESIDENT-MAT-EXIST' -ContentSha256 $shaEx -Set @{
        status             = 'terminal'
        terminal_lifecycle = 'BLOCKED'
        block_reason       = 'VAL_DRAIN'
    }
    Save-GitHubResidentDispatchQueue -RepoRoot $fxRoot -Queue $qEx
    $stClr = Clear-GitHubResidentDispatchSelectionFields -State (Read-GitHubResidentDispatchState -RepoRoot $fxRoot)
    $hc = ConvertTo-GitHubResidentDispatchHashtable $stClr
    $hc['status'] = 'ACTIVE'
    $hc['reason'] = ''
    Save-GitHubResidentDispatchState -RepoRoot $fxRoot -State $hc

    # 20c) tip blob SHA != queued hash → HASH_DRIFT, no materialize of missing file
    $cDr = Add-FxJobCommit -Root $fxRoot -JobId 'JOB-RESIDENT-MAT-DRIFT' -Allow 'docs/fixtures/resident/matd.md' -Msg 'add matd'
    $shaDr = (Get-GitHubResidentDispatchJobContentShaAtRef -RepoRoot $fxRoot -Ref $cDr -JobId 'JOB-RESIDENT-MAT-DRIFT').Sha256
    [void](Invoke-FxGit $fxRoot @('update-ref', 'refs/remotes/origin/main', $cDr))
    [void](Sync-GitHubResidentDispatchQueue -RepoRoot $fxRoot)
    $drPath = Join-Path $fxRoot 'jobs\inbox\JOB-RESIDENT-MAT-DRIFT.md'
    if (Test-Path -LiteralPath $drPath) { Remove-Item -Force -LiteralPath $drPath }
    $qDr = Read-GitHubResidentDispatchQueue -RepoRoot $fxRoot
    $qDr = Update-GitHubResidentDispatchQueueItemFields -Queue $qDr -JobId 'JOB-RESIDENT-MAT-DRIFT' -ContentSha256 $shaDr -Set @{
        content_sha256 = ('c' * 64)
        status         = 'queued'
    }
    # force wrong hash on queued item
    $qhDr = ConvertTo-GitHubResidentDispatchHashtable $qDr
    $itemsDr = New-Object System.Collections.Generic.List[object]
    foreach ($it in @($qhDr['items'])) {
        if ([string]$it.job_id -eq 'JOB-RESIDENT-MAT-DRIFT') {
            $h = ConvertTo-GitHubResidentDispatchHashtable $it
            $h['content_sha256'] = ('c' * 64)
            $h['status'] = 'queued'
            [void]$itemsDr.Add([pscustomobject]$h)
        }
        else { [void]$itemsDr.Add($it) }
    }
    $qhDr['items'] = @($itemsDr.ToArray())
    Save-GitHubResidentDispatchQueue -RepoRoot $fxRoot -Queue $qhDr
    $selDr = Select-GitHubResidentDispatchNextJob -RepoRoot $fxRoot
    $drCreated = Test-Path -LiteralPath $drPath
    if (-not $selDr.Ok -and [string]$selDr.Reason -eq 'HASH_DRIFT' -and (-not $drCreated)) {
        Write-Val 'VAL_MATERIALIZE_SKIP_ON_HASH_DRIFT=PASS'
    }
    else {
        Write-Val ("VAL_MATERIALIZE_SKIP_ON_HASH_DRIFT=FAIL ok={0} reason={1} created={2}" -f `
                $selDr.Ok, $selDr.Reason, $drCreated)
        $fail++
    }
    # Restore tip bytes so later Finalizer/git status probes stay clean.
    $blobDr = Get-GitHubResidentDispatchJobContentShaAtRef -RepoRoot $fxRoot -Ref $cDr -JobId 'JOB-RESIDENT-MAT-DRIFT'
    if ([bool]$blobDr.Ok) { [IO.File]::WriteAllBytes($drPath, [byte[]]$blobDr.Bytes) }
    $qDr2 = Update-GitHubResidentDispatchQueueItemFields -Queue (Read-GitHubResidentDispatchQueue -RepoRoot $fxRoot) `
        -JobId 'JOB-RESIDENT-MAT-DRIFT' -ContentSha256 ('c' * 64) -Set @{
        status             = 'terminal'
        terminal_lifecycle = 'BLOCKED'
        block_reason       = 'VAL_DRAIN'
    }
    Save-GitHubResidentDispatchQueue -RepoRoot $fxRoot -Queue $qDr2
    $stClr2 = Clear-GitHubResidentDispatchSelectionFields -State (Read-GitHubResidentDispatchState -RepoRoot $fxRoot)
    $hc2 = ConvertTo-GitHubResidentDispatchHashtable $stClr2
    $hc2['status'] = 'ACTIVE'
    $hc2['reason'] = ''
    $hc2['shutdown'] = $false
    Save-GitHubResidentDispatchState -RepoRoot $fxRoot -State $hc2

    # 20d) materialize write failure → distinct reason; queue survives queued
    # DISPATCH-011: do not invent foreign porcelain (inbox-as-file) to force write fail;
    # that dirt is now caught by the selection cleanliness gate first. Use a test hook.
    $cWf = Add-FxJobCommit -Root $fxRoot -JobId 'JOB-RESIDENT-MAT-FAIL' -Allow 'docs/fixtures/resident/matf.md' -Msg 'add matf'
    $shaWf = (Get-GitHubResidentDispatchJobContentShaAtRef -RepoRoot $fxRoot -Ref $cWf -JobId 'JOB-RESIDENT-MAT-FAIL').Sha256
    [void](Invoke-FxGit $fxRoot @('update-ref', 'refs/remotes/origin/main', $cWf))
    [void](Sync-GitHubResidentDispatchQueue -RepoRoot $fxRoot)
    $wfPath = Join-Path $fxRoot 'jobs\inbox\JOB-RESIDENT-MAT-FAIL.md'
    if (Test-Path -LiteralPath $wfPath) { Remove-Item -Force -LiteralPath $wfPath -Recurse -ErrorAction SilentlyContinue }
    $script:GitHubResidentDispatchMaterializeForceWriteFail = $true
    try {
        $selWf = Select-GitHubResidentDispatchNextJob -RepoRoot $fxRoot
    }
    finally {
        $script:GitHubResidentDispatchMaterializeForceWriteFail = $false
    }
    $qWfItem = $null
    foreach ($it in @((Read-GitHubResidentDispatchQueue -RepoRoot $fxRoot).items)) {
        if ([string]$it.job_id -eq 'JOB-RESIDENT-MAT-FAIL' -and ([string]$it.content_sha256 -eq $shaWf)) { $qWfItem = $it; break }
    }
    $stillQueued = ($null -ne $qWfItem -and [string]$qWfItem.status -eq 'queued')
    if (-not $selWf.Ok -and [string]$selWf.Reason -eq 'MATERIALIZE_WRITE_FAILED' -and $stillQueued `
            -and [string]::IsNullOrWhiteSpace([string](Read-GitHubResidentDispatchState -RepoRoot $fxRoot).selected_job_id)) {
        Write-Val 'VAL_MATERIALIZE_WRITE_FAIL_KEEPS_QUEUED=PASS'
    }
    else {
        Write-Val ("VAL_MATERIALIZE_WRITE_FAIL_KEEPS_QUEUED=FAIL ok={0} reason={1} queued={2}" -f `
                $selWf.Ok, $selWf.Reason, $stillQueued)
        $fail++
    }
    # Restore tip paper bytes so later selects are not blocked by missing/deleted inbox dirt.
    $blobWf = Get-GitHubResidentDispatchJobContentShaAtRef -RepoRoot $fxRoot -Ref $cWf -JobId 'JOB-RESIDENT-MAT-FAIL'
    if ([bool]$blobWf.Ok) {
        New-Item -ItemType Directory -Force -Path (Split-Path -Parent $wfPath) | Out-Null
        [IO.File]::WriteAllBytes($wfPath, [byte[]]$blobWf.Bytes)
    }
    $qWf2 = Update-GitHubResidentDispatchQueueItemFields -Queue (Read-GitHubResidentDispatchQueue -RepoRoot $fxRoot) `
        -JobId 'JOB-RESIDENT-MAT-FAIL' -ContentSha256 $shaWf -Set @{
        status             = 'terminal'
        terminal_lifecycle = 'BLOCKED'
        block_reason       = 'VAL_DRAIN'
    }
    Save-GitHubResidentDispatchQueue -RepoRoot $fxRoot -Queue $qWf2
    $stClr3 = Clear-GitHubResidentDispatchSelectionFields -State (Read-GitHubResidentDispatchState -RepoRoot $fxRoot)
    $hc3 = ConvertTo-GitHubResidentDispatchHashtable $stClr3
    $hc3['status'] = 'ACTIVE'
    $hc3['reason'] = ''
    $hc3['shutdown'] = $false
    Save-GitHubResidentDispatchState -RepoRoot $fxRoot -State $hc3

    # --- 21) Finding JOB-005: materialized paper cleanup + sweep ---
    # Drain selection so cleanup cases start with free selector.
    $qDrain = Read-GitHubResidentDispatchQueue -RepoRoot $fxRoot
    $listDrain = New-Object System.Collections.Generic.List[object]
    foreach ($it in @($qDrain.items)) {
        $h = ConvertTo-GitHubResidentDispatchHashtable $it
        if ([string]$h['status'] -eq 'queued' -or [string]$h['status'] -eq 'selected') {
            $h['status'] = 'terminal'
            $h['terminal_lifecycle'] = 'SKIPPED'
            $h['block_reason'] = 'VAL_DRAIN'
        }
        [void]$listDrain.Add([pscustomobject]$h)
    }
    $qd = ConvertTo-GitHubResidentDispatchHashtable $qDrain
    $qd['items'] = @($listDrain.ToArray())
    Save-GitHubResidentDispatchQueue -RepoRoot $fxRoot -Queue $qd
    $stDrain = Clear-GitHubResidentDispatchSelectionFields -State (Read-GitHubResidentDispatchState -RepoRoot $fxRoot)
    $hd = ConvertTo-GitHubResidentDispatchHashtable $stDrain
    $hd['status'] = 'ACTIVE'; $hd['reason'] = ''; $hd['shutdown'] = $false
    Save-GitHubResidentDispatchState -RepoRoot $fxRoot -State $hd

    # 21a) terminal cleanup removes matching untracked paper with evidence
    # DISPATCH-011: clear any prior cleanliness block/notify left by foreign-dirt probes.
    Clear-GitHubResidentDispatchSelectionCleanlinessBlock -RepoRoot $fxRoot
    $npClr = Get-GitHubResidentDispatchSelectionCleanlinessNotifyPath -RepoRoot $fxRoot
    if (Test-Path -LiteralPath $npClr) { Remove-Item -LiteralPath $npClr -Force -ErrorAction SilentlyContinue }
    $cCu = Add-FxJobCommit -Root $fxRoot -JobId 'JOB-RESIDENT-CLEAN-1' -Allow 'docs/fixtures/resident/clean1.md' -Msg 'add clean1'
    $shaCu = (Get-GitHubResidentDispatchJobContentShaAtRef -RepoRoot $fxRoot -Ref $cCu -JobId 'JOB-RESIDENT-CLEAN-1').Sha256
    [void](Invoke-FxGit $fxRoot @('update-ref', 'refs/remotes/origin/main', $cCu))
    # Review-checkout shape: tip blob exists on origin/main, but path is not in this checkout index.
    [void](Invoke-FxGit $fxRoot @('rm', '--cached', '-f', '--', 'jobs/inbox/JOB-RESIDENT-CLEAN-1.md'))
    [void](Invoke-FxGit $fxRoot @('commit', '-m', 'val drop clean1 from index'))
    [void](Sync-GitHubResidentDispatchQueue -RepoRoot $fxRoot)
    $cuPath = Join-Path $fxRoot 'jobs\inbox\JOB-RESIDENT-CLEAN-1.md'
    if (Test-Path -LiteralPath $cuPath) { Remove-Item -Force -LiteralPath $cuPath }
    $env:RESIDENT_STUB_HOST_BEHAVIOR = 'success'
    $selCu = Select-GitHubResidentDispatchNextJob -RepoRoot $fxRoot
    $deadline = [datetime]::UtcNow.AddSeconds(25)
    $termCu = $null
    while ([datetime]::UtcNow -lt $deadline) {
        $termCu = Observe-GitHubResidentDispatchSelected -RepoRoot $fxRoot
        if ([bool]$termCu.Terminal -or [string]$termCu.Reason -eq 'NO_SELECTION') { break }
        Start-Sleep -Milliseconds 200
    }
    $stCu = Read-GitHubResidentDispatchState -RepoRoot $fxRoot
    $goneCu = -not (Test-Path -LiteralPath $cuPath)
    $evCu = ([string]$stCu.last_materialized_cleanup_job_id -eq 'JOB-RESIDENT-CLEAN-1') `
        -and ([string]$stCu.last_materialized_cleanup_outcome -eq 'removed') `
        -and ([string]$stCu.last_materialized_cleanup_reason -eq 'terminal_cleanup') `
        -and ([string]$stCu.last_materialized_cleanup_expected_sha256 -eq $shaCu)
    if ([bool]$selCu.Selected -and [bool]$termCu.Terminal -and $goneCu -and $evCu) {
        Write-Val 'VAL_CLEANUP_TERMINAL_HASH_MATCH=PASS'
    } else {
        Write-Val ("VAL_CLEANUP_TERMINAL_HASH_MATCH=FAIL sel={0} term={1}/{2} gone={3} ev={4} outcome={5}" -f `
                $selCu.Selected, $termCu.Terminal, $termCu.Reason, $goneCu, $evCu, $stCu.last_materialized_cleanup_outcome)
        $fail++
    }

    # 21b) altered bytes -> refuse delete + anomaly evidence
    $cCu2 = Add-FxJobCommit -Root $fxRoot -JobId 'JOB-RESIDENT-CLEAN-2' -Allow 'docs/fixtures/resident/clean2.md' -Msg 'add clean2'
    $shaCu2 = (Get-GitHubResidentDispatchJobContentShaAtRef -RepoRoot $fxRoot -Ref $cCu2 -JobId 'JOB-RESIDENT-CLEAN-2').Sha256
    [void](Invoke-FxGit $fxRoot @('update-ref', 'refs/remotes/origin/main', $cCu2))
    [void](Invoke-FxGit $fxRoot @('rm', '--cached', '-f', '--', 'jobs/inbox/JOB-RESIDENT-CLEAN-2.md'))
    [void](Invoke-FxGit $fxRoot @('commit', '-m', 'val drop clean2 from index'))
    $cu2Path = Join-Path $fxRoot 'jobs\inbox\JOB-RESIDENT-CLEAN-2.md'
    if (Test-Path -LiteralPath $cu2Path) { Remove-Item -Force -LiteralPath $cu2Path }
    $poisonCu = New-Object System.Text.UTF8Encoding $false
    [IO.File]::WriteAllBytes($cu2Path, $poisonCu.GetBytes("altered-clean2`n"))
    $beforeCu2 = Get-GitHubResidentDispatchSha256HexFromBytes -Bytes ([IO.File]::ReadAllBytes($cu2Path))
    $qCu2 = Update-GitHubResidentDispatchQueueItemFields -Queue (Read-GitHubResidentDispatchQueue -RepoRoot $fxRoot) `
        -JobId 'JOB-RESIDENT-CLEAN-2' -ContentSha256 $shaCu2 -Set @{
        status = 'terminal'; terminal_lifecycle = 'FAILED'
    }
    # Ensure item exists even if sync did not see tip yet
    if ($null -eq (Find-GitHubResidentDispatchQueueItem -Queue $qCu2 -JobId 'JOB-RESIDENT-CLEAN-2' -ContentSha256 $shaCu2)) {
        $addCu2 = Add-GitHubResidentDispatchQueueItem -Queue $qCu2 -JobId 'JOB-RESIDENT-CLEAN-2' `
            -ContentSha256 $shaCu2 -OriginSha $cCu2 -EnqueueReason 'VAL_CLEANUP'
        $qCu2 = $addCu2.Queue
        $qCu2 = Update-GitHubResidentDispatchQueueItemFields -Queue $qCu2 -JobId 'JOB-RESIDENT-CLEAN-2' `
            -ContentSha256 $shaCu2 -Set @{ status = 'terminal'; terminal_lifecycle = 'FAILED' }
    }
    Save-GitHubResidentDispatchQueue -RepoRoot $fxRoot -Queue $qCu2
    $refCu2 = Remove-GitHubResidentDispatchMaterializedJobPaper -RepoRoot $fxRoot -JobId 'JOB-RESIDENT-CLEAN-2' `
        -ExpectedSha256 $shaCu2 -Reason 'terminal_cleanup' -ContentSha256 $shaCu2
    $afterCu2 = Get-GitHubResidentDispatchSha256HexFromBytes -Bytes ([IO.File]::ReadAllBytes($cu2Path))
    $stCu2 = Read-GitHubResidentDispatchState -RepoRoot $fxRoot
    if ((-not [bool]$refCu2.Removed) -and [string]$refCu2.Outcome -eq 'refused_hash_mismatch' `
            -and $beforeCu2 -eq $afterCu2 -and [string]$stCu2.last_materialized_cleanup_outcome -eq 'refused_hash_mismatch' `
            -and [string]$stCu2.last_materialized_cleanup_expected_sha256 -eq $shaCu2 `
            -and [string]$stCu2.last_materialized_cleanup_actual_sha256 -eq $beforeCu2) {
        Write-Val 'VAL_CLEANUP_REFUSE_HASH_MISMATCH=PASS'
    } else {
        Write-Val ("VAL_CLEANUP_REFUSE_HASH_MISMATCH=FAIL removed={0} outcome={1} preserved={2}" -f `
                $refCu2.Removed, $refCu2.Outcome, ($beforeCu2 -eq $afterCu2))
        $fail++
    }
    Remove-Item -Force -LiteralPath $cu2Path -ErrorAction SilentlyContinue

    # 21c) startup sweep clears prior terminal leftover before next selection/Finalize window
    $cSw = Add-FxJobCommit -Root $fxRoot -JobId 'JOB-RESIDENT-SWEEP-A' -Allow 'docs/fixtures/resident/sweepa.md' -Msg 'add sweepa'
    $shaSw = (Get-GitHubResidentDispatchJobContentShaAtRef -RepoRoot $fxRoot -Ref $cSw -JobId 'JOB-RESIDENT-SWEEP-A').Sha256
    [void](Invoke-FxGit $fxRoot @('update-ref', 'refs/remotes/origin/main', $cSw))
    [void](Invoke-FxGit $fxRoot @('rm', '--cached', '-f', '--', 'jobs/inbox/JOB-RESIDENT-SWEEP-A.md'))
    [void](Invoke-FxGit $fxRoot @('commit', '-m', 'val drop sweepa from index'))
    $swPath = Join-Path $fxRoot 'jobs\inbox\JOB-RESIDENT-SWEEP-A.md'
    if (Test-Path -LiteralPath $swPath) { Remove-Item -Force -LiteralPath $swPath }
    $blobSw = Get-GitHubResidentDispatchJobContentShaAtRef -RepoRoot $fxRoot -Ref $cSw -JobId 'JOB-RESIDENT-SWEEP-A'
    [IO.File]::WriteAllBytes($swPath, [byte[]]$blobSw.Bytes)
    $qSw = Read-GitHubResidentDispatchQueue -RepoRoot $fxRoot
    if ($null -eq (Find-GitHubResidentDispatchQueueItem -Queue $qSw -JobId 'JOB-RESIDENT-SWEEP-A' -ContentSha256 $shaSw)) {
        $addSw = Add-GitHubResidentDispatchQueueItem -Queue $qSw -JobId 'JOB-RESIDENT-SWEEP-A' `
            -ContentSha256 $shaSw -OriginSha $cSw -EnqueueReason 'VAL_SWEEP'
        $qSw = $addSw.Queue
    }
    $qSw = Update-GitHubResidentDispatchQueueItemFields -Queue $qSw -JobId 'JOB-RESIDENT-SWEEP-A' `
        -ContentSha256 $shaSw -Set @{ status = 'terminal'; terminal_lifecycle = 'FAILED' }
    Save-GitHubResidentDispatchQueue -RepoRoot $fxRoot -Queue $qSw
    # Simulate mid-run next Job selected: sweep must still clear A's leftover (skip only selected id)
    $cSwB = Add-FxJobCommit -Root $fxRoot -JobId 'JOB-RESIDENT-SWEEP-B' -Allow 'docs/fixtures/resident/sweepb.md' -Msg 'add sweepb'
    $shaSwB = (Get-GitHubResidentDispatchJobContentShaAtRef -RepoRoot $fxRoot -Ref $cSwB -JobId 'JOB-RESIDENT-SWEEP-B').Sha256
    [void](Invoke-FxGit $fxRoot @('update-ref', 'refs/remotes/origin/main', $cSwB))
    [void](Invoke-FxGit $fxRoot @('rm', '--cached', '-f', '--', 'jobs/inbox/JOB-RESIDENT-SWEEP-B.md'))
    [void](Invoke-FxGit $fxRoot @('commit', '-m', 'val drop sweepb from index'))
    $swBPath = Join-Path $fxRoot 'jobs\inbox\JOB-RESIDENT-SWEEP-B.md'
    if (Test-Path -LiteralPath $swBPath) { Remove-Item -Force -LiteralPath $swBPath }
    $blobSwB = Get-GitHubResidentDispatchJobContentShaAtRef -RepoRoot $fxRoot -Ref $cSwB -JobId 'JOB-RESIDENT-SWEEP-B'
    [IO.File]::WriteAllBytes($swBPath, [byte[]]$blobSwB.Bytes)
    $stSw = Read-GitHubResidentDispatchState -RepoRoot $fxRoot
    $hs = ConvertTo-GitHubResidentDispatchHashtable $stSw
    $hs['selected_job_id'] = 'JOB-RESIDENT-SWEEP-B'
    $hs['selected_content_sha256'] = $shaSwB
    $hs['status'] = 'ACTIVE'
    Save-GitHubResidentDispatchState -RepoRoot $fxRoot -State $hs
    $sweep = Invoke-GitHubResidentDispatchMaterializedInboxSweep -RepoRoot $fxRoot -Reason 'startup_sweep'
    $stSw2 = Read-GitHubResidentDispatchState -RepoRoot $fxRoot
    $aGone = -not (Test-Path -LiteralPath $swPath)
    $bKept = Test-Path -LiteralPath $swBPath
    if ($aGone -and $bKept -and [string]$stSw2.last_materialized_cleanup_job_id -eq 'JOB-RESIDENT-SWEEP-A' `
            -and [string]$stSw2.last_materialized_cleanup_reason -eq 'startup_sweep' `
            -and [string]$stSw2.last_materialized_cleanup_outcome -eq 'removed') {
        Write-Val 'VAL_CLEANUP_STARTUP_SWEEP_BEFORE_NEXT=PASS'
    } else {
        Write-Val ("VAL_CLEANUP_STARTUP_SWEEP_BEFORE_NEXT=FAIL aGone={0} bKept={1} job={2} reason={3} outcome={4}" -f `
                $aGone, $bKept, $stSw2.last_materialized_cleanup_job_id, $stSw2.last_materialized_cleanup_reason, $stSw2.last_materialized_cleanup_outcome)
        $fail++
    }
    # 21d) executing Job's own paper not removed mid-run (selected skip)
    if ($bKept) {
        Write-Val 'VAL_CLEANUP_SKIP_SELECTED_MIDRUN=PASS'
    } else {
        Write-Val 'VAL_CLEANUP_SKIP_SELECTED_MIDRUN=FAIL'; $fail++
    }
    Remove-Item -Force -LiteralPath $swBPath -ErrorAction SilentlyContinue
    $stClrSw = Clear-GitHubResidentDispatchSelectionFields -State (Read-GitHubResidentDispatchState -RepoRoot $fxRoot)
    $hclr = ConvertTo-GitHubResidentDispatchHashtable $stClrSw
    $hclr['status'] = 'ACTIVE'; $hclr['reason'] = ''; $hclr['shutdown'] = $false
    Save-GitHubResidentDispatchState -RepoRoot $fxRoot -State $hclr
    # Drain queue + fold current origin tip Jobs into baseline so OneShot Sync stays empty.
    $tipEnd = Get-GitHubResidentDispatchOriginTipSha -RepoRoot $fxRoot
    $tipJobsEnd = $null
    if ([bool]$tipEnd.Ok) {
        $tipJobsEnd = Get-GitHubResidentDispatchTipJobMap -RepoRoot $fxRoot -TipSha $tipEnd.Sha
    }
    $qEnd = Read-GitHubResidentDispatchQueue -RepoRoot $fxRoot
    $listEnd = New-Object System.Collections.Generic.List[object]
    foreach ($it in @($qEnd.items)) {
        $h = ConvertTo-GitHubResidentDispatchHashtable $it
        if ([string]$h['status'] -ne 'terminal') {
            $h['status'] = 'terminal'
            $h['terminal_lifecycle'] = 'SKIPPED'
            $h['block_reason'] = 'VAL_DRAIN'
        }
        [void]$listEnd.Add([pscustomobject]$h)
    }
    $qe = ConvertTo-GitHubResidentDispatchHashtable $qEnd
    $qe['items'] = @($listEnd.ToArray())
    Save-GitHubResidentDispatchQueue -RepoRoot $fxRoot -Queue $qe
    $baseJobs = [ordered]@{}
    if ($null -ne $tipJobsEnd) {
        foreach ($jid in @($tipJobsEnd.Keys | Sort-Object)) {
            $baseJobs[$jid] = [string]$tipJobsEnd[$jid].Sha256
        }
    }
    $baseEnd = Read-GitHubResidentDispatchBaseline -RepoRoot $fxRoot
    $bh = if ($null -ne $baseEnd) { ConvertTo-GitHubResidentDispatchHashtable $baseEnd } else { [ordered]@{} }
    $bh['schema_version'] = 1
    $bh['kind'] = 'activation_baseline'
    $bh['jobs'] = $baseJobs
    if ([bool]$tipEnd.Ok) { $bh['origin_sha'] = $tipEnd.Sha }
    Save-GitHubResidentDispatchJson -Path (Get-GitHubResidentDispatchBaselinePath -RepoRoot $fxRoot) -Object $bh
    $stEnd = Read-GitHubResidentDispatchState -RepoRoot $fxRoot
    $he = ConvertTo-GitHubResidentDispatchHashtable $stEnd
    if ([bool]$tipEnd.Ok) {
        $he['last_seen_origin_sha'] = $tipEnd.Sha
        $he['tip_origin_sha'] = $tipEnd.Sha
    }
    $he['status'] = 'ACTIVE'; $he['reason'] = ''; $he['shutdown'] = $false
    Save-GitHubResidentDispatchState -RepoRoot $fxRoot -State $he

    # 20e) real Start script empty-queue cycle: no SCRIPT_ERROR under StrictMode
    $startPs1 = Join-Path $main 'scripts\Start-GitHubResidentDispatcher.ps1'
    $env:RESIDENT_DISPATCH_SKIP_FETCH = '1'
    $env:RESIDENT_DISPATCH_HOST_SCRIPT = $stub
    $env:RESIDENT_DISPATCH_TRUST_OVERRIDE = '1'
    $env:RESIDENT_DISPATCH_STATE_DIR = [string]$script:GitHubResidentDispatchStateDirOverride
    $env:RESIDENT_DISPATCH_ORIGIN_REF = 'origin/main'
    $pStartArgs = Format-GitHubResidentDispatchProcessArguments -ArgList @(
        '-NoProfile', '-ExecutionPolicy', 'Bypass',
        '-File', $startPs1,
        '-Mode', 'OneShot',
        '-RepoRoot', $fxRoot,
        '-IntervalSeconds', '0',
        '-MaxCycles', '1',
        '-ResumeFromShutdown'
    )
    $pStart = Start-Process -FilePath 'powershell.exe' -ArgumentList $pStartArgs -PassThru -WindowStyle Minimized `
        -RedirectStandardOutput (Join-Path $tmpRoot 'start-empty.out.log') `
        -RedirectStandardError (Join-Path $tmpRoot 'start-empty.err.log')
    $deadline = [datetime]::UtcNow.AddSeconds(60)
    while (-not $pStart.HasExited -and [datetime]::UtcNow -lt $deadline) { Start-Sleep -Milliseconds 300 }
    if (-not $pStart.HasExited) {
        try { Stop-Process -Id $pStart.Id -Force -ErrorAction SilentlyContinue } catch { }
        Write-Val 'VAL_START_EMPTY_QUEUE_NO_SCRIPT_ERROR=FAIL hang'
        $fail++
    }
    else {
        $outS = Get-Content (Join-Path $tmpRoot 'start-empty.out.log') -Raw -ErrorAction SilentlyContinue
        if (($outS -match 'CYCLE ok=True') -and ($outS -match 'reason=QUEUE_EMPTY') `
                -and ($outS -notmatch 'REASON=SCRIPT_ERROR') -and ($outS -match 'SELECT selected=False')) {
            Write-Val 'VAL_START_EMPTY_QUEUE_NO_SCRIPT_ERROR=PASS'
        }
        else {
            Write-Val ("VAL_START_EMPTY_QUEUE_NO_SCRIPT_ERROR=FAIL out={0}" -f `
                    ($(if ($outS) { $outS.Substring(0, [Math]::Min(400, $outS.Length)) } else { '' })))
            $fail++
        }
    }
    # --- DISPATCH-008 binding / switch surfaces ---
    Remove-Item Env:PIPELINE_REPO_BINDING_PATH -ErrorAction SilentlyContinue
    Clear-PipelineRepoBindingCache
    $bDef = Get-PipelineRepoBinding -RepoRoot $fxRoot
    $idDef = Test-GitHubResidentDispatchRepoIdentity -RepoRoot $fxRoot
    if ($bDef.Ok -and $bDef.Repo -eq 'example/kit-repo' -and $bDef.Source -eq 'default' `
            -and $idDef.Ok) {
        Write-Val 'VAL_BIND_DEFAULT=PASS'
    }
    else {
        Write-Val ("VAL_BIND_DEFAULT=FAIL bind={0}/{1}/{2} id={3}/{4}" -f `
                $bDef.Ok, $bDef.Repo, $bDef.Source, $idDef.Ok, $idDef.Reason)
        $fail++
    }

    $vfBindDir = Join-Path $tmpRoot 'bind-cfg'
    New-Item -ItemType Directory -Force -Path $vfBindDir | Out-Null
    $vfBindPath = Join-Path $vfBindDir 'repo-binding.json'
    $utf8nb = New-Object System.Text.UTF8Encoding $false
    [System.IO.File]::WriteAllText($vfBindPath, ((@{ repo = 'example/VirtualFactory58'; bound_at_utc = '2026-11-12T00:00:00Z'; bound_by = 'fixture' } | ConvertTo-Json -Compress) + "`n"), $utf8nb)

    $fxVf = New-ResidentFixtureRepo -Parent (Join-Path $tmpRoot 'vf-match')
    [void](Invoke-FxGit $fxVf.Root @('remote', 'add', 'origin', 'https://github.com/example/VirtualFactory58.git'))
    [void](Invoke-FxGit $fxVf.Root @('update-ref', 'refs/remotes/origin/main', $fxVf.BaselineCommit))
    $env:PIPELINE_REPO_BINDING_PATH = $vfBindPath
    Clear-PipelineRepoBindingCache
    $script:GitHubResidentDispatchStateDirOverride = (Join-Path $tmpRoot 'resident-state-vf')
    $idVf = Test-GitHubResidentDispatchRepoIdentity -RepoRoot $fxVf.Root
    $actVf = Initialize-GitHubResidentDispatchActivation -RepoRoot $fxVf.Root
    if ($idVf.Ok -and $actVf.Ok) {
        Write-Val 'VAL_BIND_MATCH=PASS'
    }
    else {
        Write-Val ("VAL_BIND_MATCH=FAIL id={0}/{1} act={2}/{3}" -f $idVf.Ok, $idVf.Reason, $actVf.Ok, $actVf.Reason)
        $fail++
    }

    Clear-PipelineRepoBindingCache
    $idMis = Test-GitHubResidentDispatchRepoIdentity -RepoRoot $fxRoot
    if (-not $idMis.Ok -and $idMis.Reason -eq 'REPO_IDENTITY_MISMATCH') {
        Write-Val 'VAL_BIND_MISMATCH_DISPATCH=PASS'
    }
    else {
        Write-Val ("VAL_BIND_MISMATCH_DISPATCH=FAIL ok={0} reason={1}" -f $idMis.Ok, $idMis.Reason)
        $fail++
    }

    # Precedence: env path beats installation file; installation beats default
    $instBind = Join-Path $fxRoot '.pipeline-local\repo-binding.json'
    New-Item -ItemType Directory -Force -Path (Split-Path $instBind) | Out-Null
    [System.IO.File]::WriteAllText($instBind, ((@{ repo = 'example/kit-repo'; bound_at_utc = '2026-11-12T00:00:00Z'; bound_by = 'fixture' } | ConvertTo-Json -Compress) + "`n"), $utf8nb)
    $env:PIPELINE_REPO_BINDING_PATH = $vfBindPath
    Clear-PipelineRepoBindingCache
    $pEnv = Get-PipelineRepoBinding -RepoRoot $fxRoot
    Remove-Item Env:PIPELINE_REPO_BINDING_PATH -ErrorAction SilentlyContinue
    Clear-PipelineRepoBindingCache
    $pFile = Get-PipelineRepoBinding -RepoRoot $fxRoot
    Remove-Item -LiteralPath $instBind -Force -ErrorAction SilentlyContinue
    Clear-PipelineRepoBindingCache
    $pDef2 = Get-PipelineRepoBinding -RepoRoot $fxRoot
    if ($pEnv.Ok -and $pEnv.Repo -eq 'example/VirtualFactory58' -and $pEnv.Source -eq 'config' `
            -and $pFile.Ok -and $pFile.Repo -eq 'example/kit-repo' -and $pFile.Source -eq 'config' `
            -and $pDef2.Ok -and $pDef2.Repo -eq 'example/kit-repo' -and $pDef2.Source -eq 'default') {
        Write-Val 'VAL_BIND_PRECEDENCE=PASS'
    }
    else {
        Write-Val ("VAL_BIND_PRECEDENCE=FAIL env={0}/{1}/{2} file={3}/{4}/{5} def={6}/{7}/{8}" -f `
                $pEnv.Ok, $pEnv.Repo, $pEnv.Source, $pFile.Ok, $pFile.Repo, $pFile.Source, $pDef2.Ok, $pDef2.Repo, $pDef2.Source)
        $fail++
    }

    $badBind = Join-Path $vfBindDir 'bad-binding.json'
    [System.IO.File]::WriteAllText($badBind, "{not-json`n", $utf8nb)
    $env:PIPELINE_REPO_BINDING_PATH = $badBind
    Clear-PipelineRepoBindingCache
    $pBad = Get-PipelineRepoBinding -RepoRoot $fxRoot
    Remove-Item Env:PIPELINE_REPO_BINDING_PATH -ErrorAction SilentlyContinue
    Clear-PipelineRepoBindingCache
    if (-not $pBad.Ok -and $pBad.Reason -eq 'CONFIG_MALFORMED') {
        Write-Val 'VAL_BIND_CONFIG_MALFORMED=PASS'
    }
    else {
        Write-Val ("VAL_BIND_CONFIG_MALFORMED=FAIL ok={0} reason={1}" -f $pBad.Ok, $pBad.Reason)
        $fail++
    }

    # Switch helpers: build current+target installations under tmp
    # Child Switch process inherits env; clear state-dir overrides so lock/queue paths match.
    $script:GitHubResidentDispatchStateDirOverride = ''
    Remove-Item Env:RESIDENT_DISPATCH_STATE_DIR -ErrorAction SilentlyContinue
    Remove-Item Env:RESIDENT_DISPATCH_SKIP_FETCH -ErrorAction SilentlyContinue
    Remove-Item Env:RESIDENT_DISPATCH_HOST_SCRIPT -ErrorAction SilentlyContinue
    Remove-Item Env:RESIDENT_DISPATCH_ORIGIN_REF -ErrorAction SilentlyContinue
    . (Join-Path $main 'scripts\ReadyFinalizerRunnerCommon.ps1')
    function New-SwitchInstall {
        param([string]$Parent, [string]$Name, [string]$RemoteUrl)
        $root = Join-Path $Parent $Name
        New-Item -ItemType Directory -Force -Path (Join-Path $root 'scripts') | Out-Null
        New-Item -ItemType Directory -Force -Path (Join-Path $root '.pipeline-local') | Out-Null
        Copy-Item -Path (Join-Path $main 'scripts\*.ps1') -Destination (Join-Path $root 'scripts') -Force
        if (-not (Test-Path -LiteralPath (Join-Path $root 'scripts\Switch-PipelineRepoBinding.ps1'))) {
            throw 'SWITCH_INSTALL_COPY_FAILED'
        }
        [void](Invoke-FxGit $root @('init'))
        [void](Invoke-FxGit $root @('config', 'user.email', 'switch-val@example.invalid'))
        [void](Invoke-FxGit $root @('config', 'user.name', 'Switch Val'))
        [void](Invoke-FxGit $root @('config', 'core.autocrlf', 'false'))
        Set-Content -LiteralPath (Join-Path $root 'README.md') -Value "switch-fixture`n" -Encoding UTF8
        [void](Invoke-FxGit $root @('add', '--', 'README.md'))
        [void](Invoke-FxGit $root @('commit', '-m', 'switch baseline'))
        [void](Invoke-FxGit $root @('branch', '-M', 'main'))
        [void](Invoke-FxGit $root @('remote', 'add', 'origin', $RemoteUrl))
        return $root
    }
    function Invoke-SwitchBinding {
        param([string]$CurrentRoot, [string]$TargetRepo, [string]$TargetRoot)
        $scriptPath = Join-Path $CurrentRoot 'scripts\Switch-PipelineRepoBinding.ps1'
        $prev = $ErrorActionPreference
        $ErrorActionPreference = 'Continue'
        $out = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $scriptPath `
            -TargetRepo $TargetRepo -TargetWorkspace $TargetRoot 2>&1
        $code = $LASTEXITCODE
        $ErrorActionPreference = $prev
        $text = (($out | ForEach-Object { "$_" }) -join "`n").Trim()
        return [pscustomobject]@{ ExitCode = $code; Text = $text }
    }
    function Get-FileBytesOrEmpty([string]$Path) {
        if (-not (Test-Path -LiteralPath $Path)) { return [byte[]]@() }
        return [System.IO.File]::ReadAllBytes($Path)
    }

    $swParent = Join-Path $tmpRoot 'switch'
    $curInst = New-SwitchInstall -Parent $swParent -Name 'current' -RemoteUrl 'https://github.com/example/kit-repo.git'
    $tgtInst = New-SwitchInstall -Parent $swParent -Name 'target' -RemoteUrl 'https://github.com/example/VirtualFactory58.git'
    $env:RESIDENT_DISPATCH_TRUST_OVERRIDE = '1'

    # REFUSES_DRIFT: alter one file + remove one
    $driftTgt = New-SwitchInstall -Parent $swParent -Name 'target-drift' -RemoteUrl 'https://github.com/example/VirtualFactory58.git'
    $alterPath = Join-Path $driftTgt 'scripts\RepoBindingCommon.ps1'
    Add-Content -LiteralPath $alterPath -Value "`n# drift-marker`n" -Encoding UTF8
    $missingSwitch = Join-Path $driftTgt 'scripts\Switch-PipelineRepoBinding.ps1'
    if (Test-Path -LiteralPath $missingSwitch) {
        Remove-Item -LiteralPath $missingSwitch -Force
    }
    $bindBeforeDrift = Join-Path $driftTgt '.pipeline-local\repo-binding.json'
    [System.IO.File]::WriteAllText($bindBeforeDrift, ((@{ repo = 'keep-me'; bound_at_utc = '2026-11-12T00:00:00Z'; bound_by = 'fixture' } | ConvertTo-Json -Compress) + "`n"), $utf8nb)
    $bytesBeforeDrift = Get-FileBytesOrEmpty $bindBeforeDrift
    $rDrift = Invoke-SwitchBinding -CurrentRoot $curInst -TargetRepo 'example/VirtualFactory58' -TargetRoot $driftTgt
    $bytesAfterDrift = Get-FileBytesOrEmpty $bindBeforeDrift
    $driftSame = ($bytesBeforeDrift.Length -eq $bytesAfterDrift.Length)
    if ($driftSame -and $bytesBeforeDrift.Length -gt 0) {
        for ($i = 0; $i -lt $bytesBeforeDrift.Length; $i++) {
            if ($bytesBeforeDrift[$i] -ne $bytesAfterDrift[$i]) { $driftSame = $false; break }
        }
    }
    if ($rDrift.ExitCode -ne 0 -and $rDrift.Text -match 'INSTALLATION_NOT_READY' `
            -and $rDrift.Text -match 'RepoBindingCommon\.ps1' -and $rDrift.Text -match 'Switch-PipelineRepoBinding\.ps1' `
            -and $driftSame) {
        Write-Val 'VAL_SWITCH_REFUSES_DRIFT=PASS'
    }
    else {
        Write-Val ("VAL_SWITCH_REFUSES_DRIFT=FAIL code={0} same={1} text={2}" -f $rDrift.ExitCode, $driftSame, `
                ($(if ($rDrift.Text.Length -gt 300) { $rDrift.Text.Substring(0, 300) } else { $rDrift.Text })))
        $fail++
    }

    # REFUSES_RUNNING
    $lockPathCur = Get-GitHubResidentDispatchLockPath -RepoRoot $curInst
    New-Item -ItemType Directory -Force -Path (Split-Path $lockPathCur) | Out-Null
    $utf8lock = New-Object System.Text.UTF8Encoding $false
    [System.IO.File]::WriteAllText($lockPathCur, ("pid={0}`nstarted_at=2026-11-12T00:00:00Z`nhost=val`ncomponent=github-resident-dispatch`n" -f $PID), $utf8lock)
    $bindRun = Join-Path $tgtInst '.pipeline-local\repo-binding.json'
    [System.IO.File]::WriteAllText($bindRun, ((@{ repo = 'pre'; bound_at_utc = '2026-11-12T00:00:00Z'; bound_by = 'fixture' } | ConvertTo-Json -Compress) + "`n"), $utf8nb)
    $bytesRunBefore = Get-FileBytesOrEmpty $bindRun
    $rRun = Invoke-SwitchBinding -CurrentRoot $curInst -TargetRepo 'example/VirtualFactory58' -TargetRoot $tgtInst
    $bytesRunAfter = Get-FileBytesOrEmpty $bindRun
    $runSame = ($bytesRunBefore.Length -eq $bytesRunAfter.Length)
    if ($runSame) { for ($i = 0; $i -lt $bytesRunBefore.Length; $i++) { if ($bytesRunBefore[$i] -ne $bytesRunAfter[$i]) { $runSame = $false; break } } }
    Remove-Item -LiteralPath $lockPathCur -Force -ErrorAction SilentlyContinue
    if ($rRun.ExitCode -ne 0 -and $rRun.Text -match 'DISPATCHER_RUNNING' -and $runSame) {
        Write-Val 'VAL_SWITCH_REFUSES_RUNNING=PASS'
    }
    else {
        Write-Val ("VAL_SWITCH_REFUSES_RUNNING=FAIL code={0} same={1} text={2}" -f $rRun.ExitCode, $runSame, $rRun.Text)
        $fail++
    }

    # REFUSES_QUEUE
    [System.IO.File]::WriteAllText($bindRun, ((@{ repo = 'pre'; bound_at_utc = '2026-11-12T00:00:00Z'; bound_by = 'fixture' } | ConvertTo-Json -Compress) + "`n"), $utf8nb)
    $bytesRunBefore = Get-FileBytesOrEmpty $bindRun
    $qPath = Get-GitHubResidentDispatchQueuePath -RepoRoot $curInst
    New-Item -ItemType Directory -Force -Path (Split-Path $qPath) | Out-Null
    Save-GitHubResidentDispatchQueue -RepoRoot $curInst -Queue ([pscustomobject]@{
            schema_version = 1; updated_at = ''; items = @(
                [pscustomobject]@{ job_id = 'JOB-SW-Q'; content_sha256 = 'abc'; status = 'queued'; terminal_lifecycle = '' }
            )
        })
    $rQ = Invoke-SwitchBinding -CurrentRoot $curInst -TargetRepo 'example/VirtualFactory58' -TargetRoot $tgtInst
    $bytesQAfter = Get-FileBytesOrEmpty $bindRun
    $qSame = ($bytesRunBefore.Length -eq $bytesQAfter.Length)
    if ($qSame) { for ($i = 0; $i -lt $bytesRunBefore.Length; $i++) { if ($bytesRunBefore[$i] -ne $bytesQAfter[$i]) { $qSame = $false; break } } }
    Save-GitHubResidentDispatchQueue -RepoRoot $curInst -Queue (New-GitHubResidentDispatchEmptyQueue)
    if ($rQ.ExitCode -ne 0 -and $rQ.Text -match 'QUEUE_NOT_TERMINAL' -and $qSame) {
        Write-Val 'VAL_SWITCH_REFUSES_QUEUE=PASS'
    }
    else {
        Write-Val ("VAL_SWITCH_REFUSES_QUEUE=FAIL code={0} same={1} text={2}" -f $rQ.ExitCode, $qSame, $rQ.Text)
        $fail++
    }

    # REFUSES_RUNNER
    [System.IO.File]::WriteAllText($bindRun, ((@{ repo = 'pre'; bound_at_utc = '2026-11-12T00:00:00Z'; bound_by = 'fixture' } | ConvertTo-Json -Compress) + "`n"), $utf8nb)
    $bytesRunBefore = Get-FileBytesOrEmpty $bindRun
    $runnerPath = Get-ReadyRunnerStatePath -Repo $curInst
    New-Item -ItemType Directory -Force -Path (Split-Path $runnerPath) | Out-Null
    $busy = New-EmptyReadyRunnerState
    $busy['status'] = 'RUNNING'
    $busy['job_id'] = 'JOB-SW-R'
    Save-ReadyRunnerState -Path $runnerPath -State $busy
    $rR = Invoke-SwitchBinding -CurrentRoot $curInst -TargetRepo 'example/VirtualFactory58' -TargetRoot $tgtInst
    $bytesRAfter = Get-FileBytesOrEmpty $bindRun
    $rSame = ($bytesRunBefore.Length -eq $bytesRAfter.Length)
    if ($rSame) { for ($i = 0; $i -lt $bytesRunBefore.Length; $i++) { if ($bytesRunBefore[$i] -ne $bytesRAfter[$i]) { $rSame = $false; break } } }
    Save-ReadyRunnerState -Path $runnerPath -State (New-EmptyReadyRunnerState)
    if ($rR.ExitCode -ne 0 -and $rR.Text -match 'RUNNER_NOT_IDLE' -and $rSame) {
        Write-Val 'VAL_SWITCH_REFUSES_RUNNER=PASS'
    }
    else {
        Write-Val ("VAL_SWITCH_REFUSES_RUNNER=FAIL code={0} same={1} text={2}" -f $rR.ExitCode, $rSame, $rR.Text)
        $fail++
    }

    # REFUSES_IDENTITY
    $badId = New-SwitchInstall -Parent $swParent -Name 'target-badid' -RemoteUrl 'https://github.com/example/kit-repo.git'
    $bindBad = Join-Path $badId '.pipeline-local\repo-binding.json'
    [System.IO.File]::WriteAllText($bindBad, ((@{ repo = 'pre'; bound_at_utc = '2026-11-12T00:00:00Z'; bound_by = 'fixture' } | ConvertTo-Json -Compress) + "`n"), $utf8nb)
    $bytesBadBefore = Get-FileBytesOrEmpty $bindBad
    $rId = Invoke-SwitchBinding -CurrentRoot $curInst -TargetRepo 'example/VirtualFactory58' -TargetRoot $badId
    $bytesBadAfter = Get-FileBytesOrEmpty $bindBad
    $idSame = ($bytesBadBefore.Length -eq $bytesBadAfter.Length)
    if ($idSame) { for ($i = 0; $i -lt $bytesBadBefore.Length; $i++) { if ($bytesBadBefore[$i] -ne $bytesBadAfter[$i]) { $idSame = $false; break } } }
    if ($rId.ExitCode -ne 0 -and $rId.Text -match 'IDENTITY_MISMATCH' -and $idSame) {
        Write-Val 'VAL_SWITCH_REFUSES_IDENTITY=PASS'
    }
    else {
        Write-Val ("VAL_SWITCH_REFUSES_IDENTITY=FAIL code={0} same={1} text={2}" -f $rId.ExitCode, $idSame, $rId.Text)
        $fail++
    }

    # SWITCH_OK
    $okTgt = New-SwitchInstall -Parent $swParent -Name 'target-ok' -RemoteUrl 'https://github.com/example/VirtualFactory58.git'
    $bindOkPath = Join-Path $okTgt '.pipeline-local\repo-binding.json'
    $priorOkJson = ((@{ repo = 'old/repo'; bound_at_utc = '2026-11-11T00:00:00Z'; bound_by = 'fixture' } | ConvertTo-Json -Compress) + "`n")
    [System.IO.File]::WriteAllText($bindOkPath, $priorOkJson, $utf8nb)
    $priorOkBytes = [System.IO.File]::ReadAllBytes($bindOkPath)
    $priorOkSha = Get-PipelineRepoBindingSha256Hex $priorOkBytes
    $rOk = Invoke-SwitchBinding -CurrentRoot $curInst -TargetRepo 'example/VirtualFactory58' -TargetRoot $okTgt
    Remove-Item Env:PIPELINE_REPO_BINDING_PATH -ErrorAction SilentlyContinue
    Clear-PipelineRepoBindingCache
    $afterBind = Get-PipelineRepoBinding -RepoRoot $okTgt
    $histOk = Join-Path $okTgt '.pipeline-local\binding-history.log'
    $archDir = Join-Path $okTgt '.pipeline-local\binding-archive'
    $archFiles = @()
    if (Test-Path -LiteralPath $archDir) { $archFiles = @(Get-ChildItem -LiteralPath $archDir -Filter '*.json' -File) }
    $archShaOk = $false
    if ($archFiles.Count -eq 1) {
        $archBytes = [System.IO.File]::ReadAllBytes($archFiles[0].FullName)
        $archShaOk = ((Get-PipelineRepoBindingSha256Hex $archBytes) -eq $priorOkSha)
    }
    if ($rOk.ExitCode -eq 0 -and $rOk.Text -match 'BIND_OK' -and $rOk.Text -match [regex]::Escape($priorOkSha) `
            -and $afterBind.Ok -and $afterBind.Repo -eq 'example/VirtualFactory58' -and $afterBind.Source -eq 'config' `
            -and (Test-Path -LiteralPath $histOk) -and $archShaOk) {
        Write-Val 'VAL_SWITCH_OK=PASS'
    }
    else {
        Write-Val ("VAL_SWITCH_OK=FAIL code={0} after={1}/{2}/{3} arch={4} text={5}" -f `
                $rOk.ExitCode, $afterBind.Ok, $afterBind.Repo, $afterBind.Source, $archShaOk, `
                ($(if ($rOk.Text.Length -gt 300) { $rOk.Text.Substring(0, 300) } else { $rOk.Text })))
        $fail++
    }

    # --- DISPATCH-016: spaced-path launch quoting ---
    $spaceParent = Join-Path $tmpRoot 'Unreal Projects'
    $spaceRoot = Join-Path $spaceParent 'launch-quote-fixture'
    New-Item -ItemType Directory -Force -Path $spaceRoot | Out-Null
    $probePs1 = Join-Path $spaceRoot 'probe-child-host.ps1'
    $probeOut = Join-Path $spaceRoot 'probe-out.txt'
    $nl = [char]10
    $probeBody = 'param(' + $nl +
        '    [Parameter(Mandatory = $true)][string]$RepoRoot,' + $nl +
        '    [Parameter(Mandatory = $true)][string]$SingleJobId,' + $nl +
        '    [Parameter(Mandatory = $true)][string]$ExpectedLiveContentHash,' + $nl +
        '    [string]$Mode = ''Watch'',' + $nl +
        '    [int]$SingleJobMaxRuntimeSec = 7200,' + $nl +
        '    [switch]$SingleJobApprovalWait' + $nl +
        ')' + $nl +
        '$utf8 = New-Object System.Text.UTF8Encoding $false' + $nl +
        '$payload = @(' + $nl +
        '    (''PSCommandPath={0}'' -f $MyInvocation.MyCommand.Path),' + $nl +
        '    (''RepoRoot={0}'' -f $RepoRoot),' + $nl +
        '    (''SingleJobId={0}'' -f $SingleJobId),' + $nl +
        '    (''ExpectedLiveContentHash={0}'' -f $ExpectedLiveContentHash),' + $nl +
        '    (''Mode={0}'' -f $Mode)' + $nl +
        ') -join [char]10' + $nl +
        '[System.IO.File]::WriteAllText((Join-Path $RepoRoot ''probe-out.txt''), ($payload + [char]10), $utf8)' + $nl +
        'Start-Sleep -Seconds 8' + $nl
    [System.IO.File]::WriteAllText($probePs1, $probeBody, (New-Object System.Text.UTF8Encoding $false))

    $jobIdSp = 'JOB-LAUNCH-QUOTE-SPACED'
    $hashSp = 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa'
    $childArgList = @(
        '-NoProfile', '-ExecutionPolicy', 'Bypass',
        '-File', $probePs1,
        '-Mode', 'Watch',
        '-RepoRoot', $spaceRoot,
        '-SingleJobId', $jobIdSp,
        '-ExpectedLiveContentHash', $hashSp,
        '-SingleJobMaxRuntimeSec', '7200',
        '-SingleJobApprovalWait'
    )
    $fpSp = Get-GitHubResidentDispatchArgsFingerprint -ArgList $childArgList
    $argStringSp = Format-GitHubResidentDispatchProcessArguments -ArgList $childArgList
    if ($argStringSp -notmatch [regex]::Escape('"' + $probePs1 + '"') `
            -or $argStringSp -notmatch [regex]::Escape('"' + $spaceRoot + '"')) {
        Write-Val ("VAL_LAUNCH_QUOTE_SPACED=FAIL composed={0}" -f $argStringSp)
        $fail++
    }
    else {
        $outLogSp = Join-Path $spaceRoot 'child-out.log'
        $errLogSp = Join-Path $spaceRoot 'child-err.log'
        $exeSp = (Get-Command powershell.exe -ErrorAction SilentlyContinue).Source
        if ([string]::IsNullOrWhiteSpace($exeSp)) { $exeSp = 'powershell.exe' }
        $pSp = $null
        try {
            $pSp = Start-Process -FilePath $exeSp -ArgumentList $argStringSp -WorkingDirectory $spaceRoot `
                -PassThru -WindowStyle Minimized `
                -RedirectStandardOutput $outLogSp -RedirectStandardError $errLogSp
            $deadlineSp = [datetime]::UtcNow.AddSeconds(20)
            while (-not (Test-Path -LiteralPath $probeOut) -and [datetime]::UtcNow -lt $deadlineSp) {
                Start-Sleep -Milliseconds 200
            }
            $probeText = ''
            if (Test-Path -LiteralPath $probeOut) {
                $probeText = Get-Content -LiteralPath $probeOut -Raw -ErrorAction SilentlyContinue
            }
            # Compare with resolved full paths (Windows may normalize casing/separator).
            $probePathNorm = ''
            $rootNorm = (Resolve-Path -LiteralPath $spaceRoot).Path
            if ($probeText -match '(?m)^PSCommandPath=(.+)$') { $probePathNorm = $Matches[1].Trim() }
            $fileOk = ($probePathNorm -and ((Resolve-Path -LiteralPath $probePathNorm).Path -ieq (Resolve-Path -LiteralPath $probePs1).Path))
            $rootOk = ($probeText -match [regex]::Escape('RepoRoot=' + $rootNorm)) -or ($probeText -match [regex]::Escape('RepoRoot=' + $spaceRoot))
            $jobOk = ($probeText -match [regex]::Escape('SingleJobId=' + $jobIdSp))
            if ($fileOk -and $rootOk -and $jobOk) {
                Write-Val 'VAL_LAUNCH_QUOTE_SPACED=PASS'
            }
            else {
                Write-Val ("VAL_LAUNCH_QUOTE_SPACED=FAIL file={0} root={1} job={2} text={3}" -f `
                        $fileOk, $rootOk, $jobOk, `
                        ($(if ($probeText) { $probeText.Substring(0, [Math]::Min(300, $probeText.Length)) } else { 'EMPTY' })))
                $fail++
            }

            # Adoption while child still alive (probe sleeps 8s)
            if ($null -ne $pSp -and -not $pSp.HasExited) {
                $foundSp = Find-GitHubResidentDispatchMatchingChildProcess -RepoRoot $spaceRoot `
                    -JobId $jobIdSp -ContentSha256 $hashSp -HostScript $probePs1
                $fpAgain = Get-GitHubResidentDispatchArgsFingerprint -ArgList $childArgList
                if ([bool]$foundSp.Ok -and [int]$foundSp.Pid -eq [int]$pSp.Id -and $fpAgain -eq $fpSp) {
                    Write-Val 'VAL_LAUNCH_ADOPT_SPACED=PASS'
                }
                else {
                    Write-Val ("VAL_LAUNCH_ADOPT_SPACED=FAIL found={0}/{1} expectPid={2} fpMatch={3}" -f `
                            $foundSp.Ok, $foundSp.Pid, $pSp.Id, ($fpAgain -eq $fpSp))
                    $fail++
                }
            }
            else {
                Write-Val 'VAL_LAUNCH_ADOPT_SPACED=FAIL child_exited_early'
                $fail++
            }
        }
        finally {
            if ($null -ne $pSp -and -not $pSp.HasExited) {
                try { Stop-Process -Id $pSp.Id -Force -ErrorAction SilentlyContinue } catch { }
            }
        }
    }

    # Sweep completeness: confirmed production BROKEN site must use the formatter;
    # Cursor CLI / scheduled-task / ProcessStartInfo sites already quote or call-operator.
    $commonSrc016 = Get-Content -LiteralPath (Join-Path $main 'scripts\GitHubResidentDispatchCommon.ps1') -Raw
    $cursorSrc016 = Get-Content -LiteralPath (Join-Path $main 'scripts\agent-adapters\cursor\CursorAgentAdapterCommon.ps1') -Raw
    $hostSrc016 = Get-Content -LiteralPath (Join-Path $main 'scripts\Start-PipelineControlPlaneHost.ps1') -Raw
    $bridgeSrc016 = Get-Content -LiteralPath (Join-Path $main 'scripts\AgentTaskBridgeCommon.ps1') -Raw
    $typedSrc016 = Get-Content -LiteralPath (Join-Path $main 'scripts\TypedExecutorBridgeCommon.ps1') -Raw
    $regCpSrc016 = Get-Content -LiteralPath (Join-Path $main 'scripts\Register-PipelineControlPlaneTask.ps1') -Raw
    $regSubSrc016 = Get-Content -LiteralPath (Join-Path $main 'scripts\Register-SubPcJobRunnerTask.ps1') -Raw
    $sweepOk = $true
    $sweepDetail = New-Object System.Collections.Generic.List[string]
    if ($commonSrc016 -notlike '*function Format-GitHubResidentDispatchProcessArguments*') {
        $sweepOk = $false; [void]$sweepDetail.Add('missing_Format_helper')
    }
    if ($commonSrc016 -notlike '*Format-GitHubResidentDispatchProcessArguments -ArgList $argList*') {
        $sweepOk = $false; [void]$sweepDetail.Add('SelectedHost_unfixed')
    }
    if ($commonSrc016 -match 'Start-Process[^\r\n]*-ArgumentList \$argList\b') {
        $sweepOk = $false; [void]$sweepDetail.Add('SelectedHost_still_array')
    }
    if ($cursorSrc016 -notlike '*Resolve-CursorAdapterLaunchTarget*' -or $cursorSrc016 -notlike '*$s -match*') {
        $sweepOk = $false; [void]$sweepDetail.Add('CursorResolve_quote_missing')
    }
    if ($hostSrc016 -notlike '*Invoke-ControlPlaneHostOwnedPowerShellWait*' -or $hostSrc016 -notlike '*$_ -match*') {
        $sweepOk = $false; [void]$sweepDetail.Add('ControlPlaneHost_quote_missing')
    }
    if ($typedSrc016 -notlike '*$_ -match*') {
        $sweepOk = $false; [void]$sweepDetail.Add('TypedExecutor_quote_missing')
    }
    if ($bridgeSrc016 -notlike '*-File "{0}" -RequestPath "{1}" -RepoRoot "{2}"*') {
        $sweepOk = $false; [void]$sweepDetail.Add('AgentTaskBridge_quote_missing')
    }
    if ($regCpSrc016 -notlike '*-File "'' + $hostPs1 + ''"*') {
        $sweepOk = $false; [void]$sweepDetail.Add('RegisterControlPlane_quote_missing')
    }
    $regSubNeedle = '-File `' + [char]34 + '$runner' + '`' + [char]34
    if ($regSubSrc016.IndexOf($regSubNeedle) -lt 0) {
        $sweepOk = $false; [void]$sweepDetail.Add('RegisterSubPc_quote_missing')
    }
    if ($sweepOk) {
        Write-Val 'VAL_LAUNCH_SWEEP=PASS'
    }
    else {
        Write-Val ("VAL_LAUNCH_SWEEP=FAIL {0}" -f ($sweepDetail -join ','))
        $fail++
    }

    # --- DISPATCH-018: guarded queue retirement ---
    . (Join-Path $main 'scripts\ApprovalGateCommon.ps1')
    . (Join-Path $main 'scripts\JobIntakeCommon.ps1')
    . (Join-Path $main 'scripts\ReadyFinalizerRunnerCommon.ps1')
    $retireJob = 'JOB-RESIDENT-RETIRE-001'
    $retireHash = ('a' * 64)
    $utf8nbRet = New-Object System.Text.UTF8Encoding $false

    function Set-RetireFixtureShutdownState {
        param([string]$Root, [bool]$Shutdown, [string]$SelectedJob = '', [string]$SelectedHash = '', [int]$ChildPid = 0)
        $st = Read-GitHubResidentDispatchState -RepoRoot $Root
        $h = ConvertTo-GitHubResidentDispatchHashtable $st
        $h['shutdown'] = $Shutdown
        $h['status'] = $(if ($Shutdown) { 'SHUTDOWN' } else { 'ACTIVE' })
        $h['reason'] = $(if ($Shutdown) { 'OPERATOR_SHUTDOWN' } else { 'SYNC_OK' })
        $h['selected_job_id'] = $SelectedJob
        $h['selected_content_sha256'] = $SelectedHash
        $h['selected_child_pid'] = $ChildPid
        $h['selected_child_start_time_utc'] = ''
        $h['selected_child_exe'] = ''
        $h['selected_child_host_script'] = ''
        $h['selected_child_args_fp'] = ''
        $h['selected_start_intent_phase'] = ''
        Save-GitHubResidentDispatchState -RepoRoot $Root -State $h
    }

    function Set-RetireFixtureQueueItem {
        param([string]$Root, [string]$JobId, [string]$Hash, [string]$Status = 'queued')
        $q = Read-GitHubResidentDispatchQueue -RepoRoot $Root
        $list = New-Object System.Collections.Generic.List[object]
        foreach ($it in @($q.items)) {
            if ([string]$it.job_id -ceq $JobId -and ([string]$it.content_sha256).ToLowerInvariant() -eq $Hash.ToLowerInvariant()) {
                continue
            }
            [void]$list.Add($it)
        }
        [void]$list.Add([pscustomobject]@{
                job_id             = $JobId
                content_sha256     = $Hash.ToLowerInvariant()
                enqueued_at_origin = 'deadbeef'
                enqueued_at        = '2026-11-15T00:00:00Z'
                status             = $Status
                enqueue_reason     = 'VAL_RETIRE'
                terminal_lifecycle = ''
                observed_lifecycle = ''
                block_reason       = ''
                request_id         = ''
                attempt_id         = ''
            })
        $qh = ConvertTo-GitHubResidentDispatchHashtable $q
        $qh['items'] = @($list.ToArray())
        Save-GitHubResidentDispatchQueue -RepoRoot $Root -Queue $qh
    }

    # VAL_RETIRE_QUEUED_WITH_TERMINAL_INTAKE
    Set-RetireFixtureShutdownState -Root $fxRoot -Shutdown $true
    Set-RetireFixtureQueueItem -Root $fxRoot -JobId $retireJob -Hash $retireHash -Status 'queued'
    $intakeDir = Join-Path $fxRoot '.pipeline-local\job-intake\jobs'
    New-Item -ItemType Directory -Force -Path $intakeDir | Out-Null
    $intakePath = Join-Path $intakeDir ($retireJob + '.json')
    $intakeObj = [ordered]@{
        schema_version = 1
        job_id         = $retireJob
        content_sha256 = $retireHash
        lifecycle      = 'FAILED'
        updated_at     = '2026-11-15T00:00:00Z'
    }
    [System.IO.File]::WriteAllText($intakePath, (($intakeObj | ConvertTo-Json -Depth 6) + "`n"), $utf8nbRet)
    $r1 = Retire-GitHubResidentDispatchQueueItem -RepoRoot $fxRoot -JobId $retireJob -ContentSha256 $retireHash
    $item1 = Find-GitHubResidentDispatchQueueItem -Queue (Read-GitHubResidentDispatchQueue -RepoRoot $fxRoot) `
        -JobId $retireJob -ContentSha256 $retireHash
    $log1 = Get-Content (Get-GitHubResidentDispatchLogPath -RepoRoot $fxRoot) -Raw -ErrorAction SilentlyContinue
    if ([bool]$r1.Ok -and [string]$r1.Reason -eq 'RETIRED' `
            -and [string]$item1.status -eq 'terminal' `
            -and [string]$item1.block_reason -eq 'OPERATOR_RETIRED' `
            -and [string]$item1.terminal_lifecycle -eq 'BLOCKED' `
            -and [string]$item1.retired_evidence -eq 'intake_terminal_divergence' `
            -and ($log1 -match 'OPERATOR_RETIRED job=JOB-RESIDENT-RETIRE-001')) {
        Write-Val 'VAL_RETIRE_QUEUED_WITH_TERMINAL_INTAKE=PASS'
    }
    else {
        Write-Val ("VAL_RETIRE_QUEUED_WITH_TERMINAL_INTAKE=FAIL ok={0} reason={1} status={2} br={3} ev={4}" -f `
                $r1.Ok, $r1.Reason, $item1.status, $item1.block_reason, $item1.retired_evidence)
        $fail++
    }

    # VAL_RETIRE_SELECTED_CLEARS_SELECTION (consumed gate)
    $retireJob2 = 'JOB-RESIDENT-RETIRE-002'
    $retireHash2 = ('b' * 64)
    Set-RetireFixtureShutdownState -Root $fxRoot -Shutdown $true -SelectedJob $retireJob2 -SelectedHash $retireHash2
    Set-RetireFixtureQueueItem -Root $fxRoot -JobId $retireJob2 -Hash $retireHash2 -Status 'selected'
    $gatePath = Join-Path $fxRoot '.pipeline-local\approval-gate-state.json'
    $gateObj = @{
        version         = 1
        telegram_offset = 0
        tokens          = @{}
        jobs            = @{
            $retireJob2 = @{
                decision   = 'reject'
                used       = $true
                status     = 'REJECTED'
                job_sha256 = $retireHash2
                path       = ('jobs/inbox/' + $retireJob2 + '.md')
            }
        }
    }
    [System.IO.File]::WriteAllText($gatePath, (($gateObj | ConvertTo-Json -Depth 8) + "`n"), $utf8nbRet)
    Remove-Item -LiteralPath (Join-Path $intakeDir ($retireJob2 + '.json')) -Force -ErrorAction SilentlyContinue
    $r2 = Retire-GitHubResidentDispatchQueueItem -RepoRoot $fxRoot -JobId $retireJob2 -ContentSha256 $retireHash2
    $st2 = Read-GitHubResidentDispatchState -RepoRoot $fxRoot
    $item2 = Find-GitHubResidentDispatchQueueItem -Queue (Read-GitHubResidentDispatchQueue -RepoRoot $fxRoot) `
        -JobId $retireJob2 -ContentSha256 $retireHash2
    if ([bool]$r2.Ok -and [string]$r2.Reason -eq 'RETIRED' `
            -and [string]$item2.status -eq 'terminal' `
            -and [string]$item2.retired_evidence -eq 'consumed_gate' `
            -and [string](Get-GitHubResidentDispatchProp $st2 'selected_job_id' '') -eq '' `
            -and [string](Get-GitHubResidentDispatchProp $st2 'reason' '') -eq 'SELECTION_RETIRED' `
            -and [bool](Get-GitHubResidentDispatchProp $st2 'shutdown' $false)) {
        Write-Val 'VAL_RETIRE_SELECTED_CLEARS_SELECTION=PASS'
    }
    else {
        Write-Val ("VAL_RETIRE_SELECTED_CLEARS_SELECTION=FAIL ok={0} reason={1} sel={2} stReason={3} ev={4}" -f `
                $r2.Ok, $r2.Reason, $st2.selected_job_id, $st2.reason, $item2.retired_evidence)
        $fail++
    }

    # VAL_RETIRE_NO_EVIDENCE_REFUSED
    $retireJob3 = 'JOB-RESIDENT-RETIRE-003'
    $retireHash3 = ('c' * 64)
    Set-RetireFixtureShutdownState -Root $fxRoot -Shutdown $true
    Set-RetireFixtureQueueItem -Root $fxRoot -JobId $retireJob3 -Hash $retireHash3 -Status 'queued'
    Remove-Item -LiteralPath (Join-Path $intakeDir ($retireJob3 + '.json')) -Force -ErrorAction SilentlyContinue
    # Gate without consumed decision for this job
    $gateObj3 = @{
        version = 1; telegram_offset = 0; tokens = @{}; jobs = @{
            $retireJob3 = @{ decision = ''; used = $false; status = 'PENDING'; job_sha256 = $retireHash3 }
        }
    }
    [System.IO.File]::WriteAllText($gatePath, (($gateObj3 | ConvertTo-Json -Depth 8) + "`n"), $utf8nbRet)
    function Test-RetireBytesEqual([byte[]]$A, [byte[]]$B) {
        if ($null -eq $A -and $null -eq $B) { return $true }
        if ($null -eq $A -or $null -eq $B) { return $false }
        if ($A.Length -ne $B.Length) { return $false }
        for ($i = 0; $i -lt $A.Length; $i++) { if ($A[$i] -ne $B[$i]) { return $false } }
        return $true
    }
    $qBytesBefore = [IO.File]::ReadAllBytes((Get-GitHubResidentDispatchQueuePath -RepoRoot $fxRoot))
    $stBytesBefore = [IO.File]::ReadAllBytes((Get-GitHubResidentDispatchStatePath -RepoRoot $fxRoot))
    $r3 = Retire-GitHubResidentDispatchQueueItem -RepoRoot $fxRoot -JobId $retireJob3 -ContentSha256 $retireHash3
    $qBytesAfter = [IO.File]::ReadAllBytes((Get-GitHubResidentDispatchQueuePath -RepoRoot $fxRoot))
    $stBytesAfter = [IO.File]::ReadAllBytes((Get-GitHubResidentDispatchStatePath -RepoRoot $fxRoot))
    $qSame = Test-RetireBytesEqual -A $qBytesBefore -B $qBytesAfter
    $stSame = Test-RetireBytesEqual -A $stBytesBefore -B $stBytesAfter
    if (-not [bool]$r3.Ok -and [string]$r3.Reason -eq 'RETIRE_REFUSED:NO_TERMINAL_EVIDENCE' -and $qSame -and $stSame) {
        Write-Val 'VAL_RETIRE_NO_EVIDENCE_REFUSED=PASS'
    }
    else {
        Write-Val ("VAL_RETIRE_NO_EVIDENCE_REFUSED=FAIL ok={0} reason={1} qSame={2} stSame={3}" -f `
                $r3.Ok, $r3.Reason, $qSame, $stSame)
        $fail++
    }

    # VAL_RETIRE_RUNNING_REFUSED (shutdown=false)
    Set-RetireFixtureShutdownState -Root $fxRoot -Shutdown $false
    Set-RetireFixtureQueueItem -Root $fxRoot -JobId $retireJob3 -Hash $retireHash3 -Status 'queued'
    $r4 = Retire-GitHubResidentDispatchQueueItem -RepoRoot $fxRoot -JobId $retireJob3 -ContentSha256 $retireHash3
    if (-not [bool]$r4.Ok -and [string]$r4.Reason -eq 'RETIRE_REFUSED:NOT_SHUTDOWN') {
        Write-Val 'VAL_RETIRE_RUNNING_REFUSED=PASS'
    }
    else {
        Write-Val ("VAL_RETIRE_RUNNING_REFUSED=FAIL ok={0} reason={1}" -f $r4.Ok, $r4.Reason)
        $fail++
    }

    # VAL_RETIRE_IDEMPOTENT (second retire -> ALREADY_TERMINAL)
    Set-RetireFixtureShutdownState -Root $fxRoot -Shutdown $true
    # item1 already terminal from first retire; call again
    $r5 = Retire-GitHubResidentDispatchQueueItem -RepoRoot $fxRoot -JobId $retireJob -ContentSha256 $retireHash
    if ([bool]$r5.Ok -and [string]$r5.Reason -eq 'ALREADY_TERMINAL') {
        Write-Val 'VAL_RETIRE_IDEMPOTENT=PASS'
    }
    else {
        Write-Val ("VAL_RETIRE_IDEMPOTENT=FAIL ok={0} reason={1}" -f $r5.Ok, $r5.Reason)
        $fail++
    }

    # --- DISPATCH-020: dispatch_log_terminal evidence ---
    function Set-RetireFixtureDispatchLog {
        param([string]$Root, [string[]]$BodyLines)
        $lp = Get-GitHubResidentDispatchLogPath -RepoRoot $Root
        $t0 = [datetime]::Parse('2026-11-14T08:09:19Z').ToUniversalTime()
        $sb = New-Object System.Text.StringBuilder
        for ($i = 0; $i -lt $BodyLines.Count; $i++) {
            $ts = $t0.AddSeconds($i).ToString('o')
            [void]$sb.Append($ts)
            [void]$sb.Append(' ')
            [void]$sb.Append($BodyLines[$i])
            [void]$sb.Append("`n")
        }
        [System.IO.File]::WriteAllText($lp, $sb.ToString(), $utf8nbRet)
    }
    function Clear-RetireFixtureJobSideRecords {
        param([string]$Root, [string]$JobId)
        Remove-Item -LiteralPath (Join-Path $Root ('.pipeline-local\job-intake\jobs\' + $JobId + '.json')) `
            -Force -ErrorAction SilentlyContinue
        $gp = Join-Path $Root '.pipeline-local\approval-gate-state.json'
        if (Test-Path -LiteralPath $gp) {
            $emptyGate = @{ version = 1; telegram_offset = 0; tokens = @{}; jobs = @{} }
            [System.IO.File]::WriteAllText($gp, (($emptyGate | ConvertTo-Json -Depth 6) + "`n"), $utf8nbRet)
        }
        Remove-Item -LiteralPath (Join-Path $Root '.pipeline-local\ready-finalizer-runner-state.json') `
            -Force -ErrorAction SilentlyContinue
    }

    # VAL_RETIRE_LOG_TERMINAL_EVIDENCE
    $logJob = 'JOB-RESIDENT-RETIRE-LOG-001'
    $logHash = ('d' * 64)
    Set-RetireFixtureShutdownState -Root $fxRoot -Shutdown $true
    Set-RetireFixtureQueueItem -Root $fxRoot -JobId $logJob -Hash $logHash -Status 'queued'
    Clear-RetireFixtureJobSideRecords -Root $fxRoot -JobId $logJob
    Set-RetireFixtureDispatchLog -Root $fxRoot -BodyLines @(
        ("JOB_MATERIALIZED job={0} tip=deadbeef sha={1} path=jobs/inbox/{0}.md" -f $logJob, $logHash),
        ("CHILD_HOST_START job={0} pid=11111 hash={1}" -f $logJob, $logHash),
        ("CHILD_EXIT_BLOCKED job={0} life=" -f $logJob),
        ("MATERIALIZED_CLEANUP job={0} path=jobs/inbox/{0}.md outcome=removed reason=terminal_cleanup expected={1} actual={1}" -f $logJob, $logHash)
    )
    $rLog1 = Retire-GitHubResidentDispatchQueueItem -RepoRoot $fxRoot -JobId $logJob -ContentSha256 $logHash
    $itemLog1 = Find-GitHubResidentDispatchQueueItem -Queue (Read-GitHubResidentDispatchQueue -RepoRoot $fxRoot) `
        -JobId $logJob -ContentSha256 $logHash
    if ([bool]$rLog1.Ok -and [string]$rLog1.Reason -eq 'RETIRED' `
            -and [string]$rLog1.Evidence -eq 'dispatch_log_terminal' `
            -and [string]$itemLog1.status -eq 'terminal' `
            -and [string]$itemLog1.block_reason -eq 'OPERATOR_RETIRED' `
            -and [string]$itemLog1.retired_evidence -eq 'dispatch_log_terminal') {
        Write-Val 'VAL_RETIRE_LOG_TERMINAL_EVIDENCE=PASS'
    }
    else {
        Write-Val ("VAL_RETIRE_LOG_TERMINAL_EVIDENCE=FAIL ok={0} reason={1} ev={2} status={3} br={4} itemEv={5}" -f `
                $rLog1.Ok, $rLog1.Reason, $rLog1.Evidence, $itemLog1.status, $itemLog1.block_reason, `
                $itemLog1.retired_evidence)
        $fail++
    }

    # VAL_RETIRE_LOG_START_WITHOUT_TERMINAL_REFUSED
    $logJob2 = 'JOB-RESIDENT-RETIRE-LOG-002'
    $logHash2 = ('e' * 64)
    Set-RetireFixtureShutdownState -Root $fxRoot -Shutdown $true
    Set-RetireFixtureQueueItem -Root $fxRoot -JobId $logJob2 -Hash $logHash2 -Status 'queued'
    Clear-RetireFixtureJobSideRecords -Root $fxRoot -JobId $logJob2
    Set-RetireFixtureDispatchLog -Root $fxRoot -BodyLines @(
        ("CHILD_HOST_START job={0} pid=22222 hash={1}" -f $logJob2, $logHash2)
    )
    $qLog2Before = [IO.File]::ReadAllBytes((Get-GitHubResidentDispatchQueuePath -RepoRoot $fxRoot))
    $stLog2Before = [IO.File]::ReadAllBytes((Get-GitHubResidentDispatchStatePath -RepoRoot $fxRoot))
    $rLog2 = Retire-GitHubResidentDispatchQueueItem -RepoRoot $fxRoot -JobId $logJob2 -ContentSha256 $logHash2
    $qLog2After = [IO.File]::ReadAllBytes((Get-GitHubResidentDispatchQueuePath -RepoRoot $fxRoot))
    $stLog2After = [IO.File]::ReadAllBytes((Get-GitHubResidentDispatchStatePath -RepoRoot $fxRoot))
    $qLog2Same = Test-RetireBytesEqual -A $qLog2Before -B $qLog2After
    $stLog2Same = Test-RetireBytesEqual -A $stLog2Before -B $stLog2After
    if (-not [bool]$rLog2.Ok -and [string]$rLog2.Reason -eq 'RETIRE_REFUSED:NO_TERMINAL_EVIDENCE' `
            -and $qLog2Same -and $stLog2Same) {
        Write-Val 'VAL_RETIRE_LOG_START_WITHOUT_TERMINAL_REFUSED=PASS'
    }
    else {
        Write-Val ("VAL_RETIRE_LOG_START_WITHOUT_TERMINAL_REFUSED=FAIL ok={0} reason={1} qSame={2} stSame={3}" -f `
                $rLog2.Ok, $rLog2.Reason, $qLog2Same, $stLog2Same)
        $fail++
    }

    # VAL_RETIRE_LOG_HASH_MISMATCH_REFUSED
    $logJob3 = 'JOB-RESIDENT-RETIRE-LOG-003'
    $logHash3 = ('f' * 64)
    $otherHash = ('1' * 64)
    Set-RetireFixtureShutdownState -Root $fxRoot -Shutdown $true
    Set-RetireFixtureQueueItem -Root $fxRoot -JobId $logJob3 -Hash $logHash3 -Status 'queued'
    Clear-RetireFixtureJobSideRecords -Root $fxRoot -JobId $logJob3
    Set-RetireFixtureDispatchLog -Root $fxRoot -BodyLines @(
        ("CHILD_HOST_START job={0} pid=33333 hash={1}" -f $logJob3, $logHash3),
        ("CHILD_EXIT_BLOCKED job={0} life=" -f $logJob3),
        ("MATERIALIZED_CLEANUP job={0} path=jobs/inbox/{0}.md outcome=removed reason=terminal_cleanup expected={1} actual={1}" -f $logJob3, $otherHash)
    )
    $rLog3 = Retire-GitHubResidentDispatchQueueItem -RepoRoot $fxRoot -JobId $logJob3 -ContentSha256 $logHash3
    if (-not [bool]$rLog3.Ok -and [string]$rLog3.Reason -eq 'RETIRE_REFUSED:NO_TERMINAL_EVIDENCE') {
        Write-Val 'VAL_RETIRE_LOG_HASH_MISMATCH_REFUSED=PASS'
    }
    else {
        Write-Val ("VAL_RETIRE_LOG_HASH_MISMATCH_REFUSED=FAIL ok={0} reason={1}" -f $rLog3.Ok, $rLog3.Reason)
        $fail++
    }

    # VAL_RETIRE_LOG_RESTARTED_AFTER_TERMINAL_REFUSED
    $logJob4 = 'JOB-RESIDENT-RETIRE-LOG-004'
    $logHash4 = ('2' * 64)
    Set-RetireFixtureShutdownState -Root $fxRoot -Shutdown $true
    Set-RetireFixtureQueueItem -Root $fxRoot -JobId $logJob4 -Hash $logHash4 -Status 'queued'
    Clear-RetireFixtureJobSideRecords -Root $fxRoot -JobId $logJob4
    Set-RetireFixtureDispatchLog -Root $fxRoot -BodyLines @(
        ("CHILD_HOST_START job={0} pid=44441 hash={1}" -f $logJob4, $logHash4),
        ("CHILD_EXIT_BLOCKED job={0} life=" -f $logJob4),
        ("MATERIALIZED_CLEANUP job={0} path=jobs/inbox/{0}.md outcome=removed reason=terminal_cleanup expected={1} actual={1}" -f $logJob4, $logHash4),
        ("CHILD_HOST_START job={0} pid=44442 hash={1}" -f $logJob4, $logHash4)
    )
    $rLog4 = Retire-GitHubResidentDispatchQueueItem -RepoRoot $fxRoot -JobId $logJob4 -ContentSha256 $logHash4
    if (-not [bool]$rLog4.Ok -and [string]$rLog4.Reason -eq 'RETIRE_REFUSED:NO_TERMINAL_EVIDENCE') {
        Write-Val 'VAL_RETIRE_LOG_RESTARTED_AFTER_TERMINAL_REFUSED=PASS'
    }
    else {
        Write-Val ("VAL_RETIRE_LOG_RESTARTED_AFTER_TERMINAL_REFUSED=FAIL ok={0} reason={1}" -f $rLog4.Ok, $rLog4.Reason)
        $fail++
    }

    # --- DISPATCH-019: Sync honors consumed gate rejection ---
    # Restore primary fixture state dir (binding/VF cases switch this override).
    $script:GitHubResidentDispatchStateDirOverride = (Join-Path $tmpRoot 'resident-state')
    $utf8nbGate = New-Object System.Text.UTF8Encoding $false
    function Set-SyncGateActiveState {
        param([string]$Root, [string]$LastSeenSha = '')
        $st = Read-GitHubResidentDispatchState -RepoRoot $Root
        $h = ConvertTo-GitHubResidentDispatchHashtable $st
        $h['shutdown'] = $false
        $h['status'] = 'ACTIVE'
        $h['reason'] = 'SYNC_OK'
        $h['activated'] = $true
        $h['selected_job_id'] = ''
        $h['selected_content_sha256'] = ''
        $h['selected_child_pid'] = 0
        if (-not [string]::IsNullOrWhiteSpace($LastSeenSha)) {
            $h['last_seen_origin_sha'] = $LastSeenSha
            $h['tip_origin_sha'] = $LastSeenSha
        }
        Save-GitHubResidentDispatchState -RepoRoot $Root -State $h
    }
    function Write-SyncGateApprovalState {
        param([string]$Root, [hashtable]$Jobs)
        $gp = Join-Path $Root '.pipeline-local\approval-gate-state.json'
        New-Item -ItemType Directory -Force -Path (Split-Path $gp) | Out-Null
        $obj = @{
            version         = 1
            telegram_offset = 0
            tokens          = @{}
            jobs            = $Jobs
        }
        [System.IO.File]::WriteAllText($gp, (($obj | ConvertTo-Json -Depth 8) + "`n"), $utf8nbGate)
    }
    function Write-SyncGateIntakeAwaiting {
        param([string]$Root, [string]$JobId, [string]$Hash, [string]$Life = 'AWAITING_APPROVAL')
        $dir = Join-Path $Root '.pipeline-local\job-intake\jobs'
        New-Item -ItemType Directory -Force -Path $dir | Out-Null
        $path = Join-Path $dir ($JobId + '.json')
        $obj = [ordered]@{
            schema_version = 1
            job_id         = $JobId
            content_sha256 = $Hash.ToLowerInvariant()
            lifecycle      = $Life
            updated_at     = '2026-11-16T00:00:00Z'
        }
        [System.IO.File]::WriteAllText($path, (($obj | ConvertTo-Json -Depth 6) + "`n"), $utf8nbGate)
    }
    function Clear-SyncGateQueueJob {
        param([string]$Root, [string]$JobId)
        $q = Read-GitHubResidentDispatchQueue -RepoRoot $Root
        $kept = @()
        foreach ($it in @($q.items)) {
            if ([string]$it.job_id -ceq $JobId) { continue }
            $kept += , $it
        }
        $qh = ConvertTo-GitHubResidentDispatchHashtable $q
        $qh['items'] = @($kept)
        Save-GitHubResidentDispatchQueue -RepoRoot $Root -Queue $qh
    }
    function Get-SyncGateTipJobHash {
        param([string]$Root, [string]$JobId)
        $tip = Get-GitHubResidentDispatchOriginTipSha -RepoRoot $Root
        $blob = Get-GitHubResidentDispatchJobContentShaAtRef -RepoRoot $Root -Ref $tip.Sha -JobId $JobId
        if (-not [bool]$blob.Ok) { throw ("TIP_HASH_FAIL job={0} reason={1}" -f $JobId, $blob.Reason) }
        return ([string]$blob.Sha256).ToLowerInvariant()
    }

    # VAL_SYNC_GATE_REJECTED_NO_REQUEUE
    $sgJob1 = 'JOB-RESIDENT-SYNC-GATE-REJECT-001'
    $tipBeforeSg1 = (Get-GitHubResidentDispatchOriginTipSha -RepoRoot $fxRoot).Sha
    Set-SyncGateActiveState -Root $fxRoot -LastSeenSha $tipBeforeSg1
    $cSg1 = Add-FxJobCommit -Root $fxRoot -JobId $sgJob1 -Allow 'docs/fixtures/resident/sync-gate-reject.md' -Msg 'sync-gate reject'
    [void](Invoke-FxGit $fxRoot @('update-ref', 'refs/remotes/origin/main', $cSg1))
    Clear-SyncGateQueueJob -Root $fxRoot -JobId $sgJob1
    $sgHash1 = Get-SyncGateTipJobHash -Root $fxRoot -JobId $sgJob1
    Write-SyncGateIntakeAwaiting -Root $fxRoot -JobId $sgJob1 -Hash $sgHash1
    Write-SyncGateApprovalState -Root $fxRoot -Jobs @{
        $sgJob1 = @{
            decision   = 'reject'
            used       = $true
            status     = 'REJECTED'
            job_sha256 = $sgHash1
            path       = ('jobs/inbox/' + $sgJob1 + '.md')
        }
    }
    $logPathSg = Get-GitHubResidentDispatchLogPath -RepoRoot $fxRoot
    $syncSg1 = Sync-GitHubResidentDispatchQueue -RepoRoot $fxRoot
    $hitSg1 = Find-GitHubResidentDispatchQueueItem -Queue (Read-GitHubResidentDispatchQueue -RepoRoot $fxRoot) `
        -JobId $sgJob1 -ContentSha256 $sgHash1
    $lifeSg1 = ''
    $recSg1 = Read-JobIntakeJobRecord -RepoRoot $fxRoot -JobId $sgJob1
    if ($null -ne $recSg1) { $lifeSg1 = [string](Get-JobIntakeRecProp $recSg1 'lifecycle') }
    $logSg1 = ''
    if (Test-Path -LiteralPath $logPathSg) { $logSg1 = Get-Content -LiteralPath $logPathSg -Raw -ErrorAction SilentlyContinue }
    $logHasSg1 = ($logSg1 -match ('SYNC_GATE_REJECTED_RECONCILED job=' + [regex]::Escape($sgJob1))) `
        -and ($logSg1 -match ('hash=' + [regex]::Escape($sgHash1)))
    if ([bool]$syncSg1.Ok -and $null -eq $hitSg1 -and $lifeSg1 -eq 'REJECTED' -and $logHasSg1) {
        Write-Val 'VAL_SYNC_GATE_REJECTED_NO_REQUEUE=PASS'
    }
    else {
        Write-Val ("VAL_SYNC_GATE_REJECTED_NO_REQUEUE=FAIL sync={0} reason={1} hit={2} life={3} log={4}" -f `
                $syncSg1.Ok, $syncSg1.Reason, ($null -ne $hitSg1), $lifeSg1, $logHasSg1)
        $fail++
    }

    # VAL_SYNC_GATE_APPROVED_STILL_ENQUEUES
    $sgJob2 = 'JOB-RESIDENT-SYNC-GATE-APPROVE-001'
    $tipBeforeSg2 = (Get-GitHubResidentDispatchOriginTipSha -RepoRoot $fxRoot).Sha
    Set-SyncGateActiveState -Root $fxRoot -LastSeenSha $tipBeforeSg2
    $cSg2 = Add-FxJobCommit -Root $fxRoot -JobId $sgJob2 -Allow 'docs/fixtures/resident/sync-gate-approve.md' -Msg 'sync-gate approve'
    [void](Invoke-FxGit $fxRoot @('update-ref', 'refs/remotes/origin/main', $cSg2))
    Clear-SyncGateQueueJob -Root $fxRoot -JobId $sgJob2
    $sgHash2 = Get-SyncGateTipJobHash -Root $fxRoot -JobId $sgJob2
    Write-SyncGateIntakeAwaiting -Root $fxRoot -JobId $sgJob2 -Hash $sgHash2
    Write-SyncGateApprovalState -Root $fxRoot -Jobs @{
        $sgJob2 = @{
            decision   = 'approve'
            used       = $true
            status     = 'APPROVED'
            job_sha256 = $sgHash2
            path       = ('jobs/inbox/' + $sgJob2 + '.md')
        }
    }
    $syncSg2 = Sync-GitHubResidentDispatchQueue -RepoRoot $fxRoot
    $hitSg2 = Find-GitHubResidentDispatchQueueItem -Queue (Read-GitHubResidentDispatchQueue -RepoRoot $fxRoot) `
        -JobId $sgJob2 -ContentSha256 $sgHash2
    $lifeSg2 = ''
    $recSg2 = Read-JobIntakeJobRecord -RepoRoot $fxRoot -JobId $sgJob2
    if ($null -ne $recSg2) { $lifeSg2 = [string](Get-JobIntakeRecProp $recSg2 'lifecycle') }
    if ([bool]$syncSg2.Ok -and $null -ne $hitSg2 -and [string]$hitSg2.status -ne 'terminal' `
            -and $lifeSg2 -eq 'AWAITING_APPROVAL') {
        Write-Val 'VAL_SYNC_GATE_APPROVED_STILL_ENQUEUES=PASS'
    }
    else {
        Write-Val ("VAL_SYNC_GATE_APPROVED_STILL_ENQUEUES=FAIL sync={0} reason={1} hit={2} status={3} life={4}" -f `
                $syncSg2.Ok, $syncSg2.Reason, ($null -ne $hitSg2), $(if ($hitSg2) { $hitSg2.status } else { '' }), $lifeSg2)
        $fail++
    }

    # VAL_SYNC_GATE_REJECTED_HASH_MISMATCH
    $sgJob3 = 'JOB-RESIDENT-SYNC-GATE-MISMATCH-001'
    $tipBeforeSg3 = (Get-GitHubResidentDispatchOriginTipSha -RepoRoot $fxRoot).Sha
    Set-SyncGateActiveState -Root $fxRoot -LastSeenSha $tipBeforeSg3
    $cSg3 = Add-FxJobCommit -Root $fxRoot -JobId $sgJob3 -Allow 'docs/fixtures/resident/sync-gate-mismatch.md' -Msg 'sync-gate mismatch'
    [void](Invoke-FxGit $fxRoot @('update-ref', 'refs/remotes/origin/main', $cSg3))
    Clear-SyncGateQueueJob -Root $fxRoot -JobId $sgJob3
    $sgHash3 = Get-SyncGateTipJobHash -Root $fxRoot -JobId $sgJob3
    $sgOtherHash = ('9' * 64)
    Write-SyncGateIntakeAwaiting -Root $fxRoot -JobId $sgJob3 -Hash $sgHash3
    Write-SyncGateApprovalState -Root $fxRoot -Jobs @{
        $sgJob3 = @{
            decision   = 'reject'
            used       = $true
            status     = 'REJECTED'
            job_sha256 = $sgOtherHash
            path       = ('jobs/inbox/' + $sgJob3 + '.md')
        }
    }
    $syncSg3 = Sync-GitHubResidentDispatchQueue -RepoRoot $fxRoot
    $hitSg3 = Find-GitHubResidentDispatchQueueItem -Queue (Read-GitHubResidentDispatchQueue -RepoRoot $fxRoot) `
        -JobId $sgJob3 -ContentSha256 $sgHash3
    $lifeSg3 = ''
    $recSg3 = Read-JobIntakeJobRecord -RepoRoot $fxRoot -JobId $sgJob3
    if ($null -ne $recSg3) { $lifeSg3 = [string](Get-JobIntakeRecProp $recSg3 'lifecycle') }
    if ([bool]$syncSg3.Ok -and $null -ne $hitSg3 -and $lifeSg3 -eq 'AWAITING_APPROVAL') {
        Write-Val 'VAL_SYNC_GATE_REJECTED_HASH_MISMATCH=PASS'
    }
    else {
        Write-Val ("VAL_SYNC_GATE_REJECTED_HASH_MISMATCH=FAIL sync={0} reason={1} hit={2} life={3}" -f `
                $syncSg3.Ok, $syncSg3.Reason, ($null -ne $hitSg3), $lifeSg3)
        $fail++
    }

    # VAL_SYNC_GATE_ABSENT_UNCHANGED
    $sgJob4 = 'JOB-RESIDENT-SYNC-GATE-ABSENT-001'
    $tipBeforeSg4 = (Get-GitHubResidentDispatchOriginTipSha -RepoRoot $fxRoot).Sha
    Set-SyncGateActiveState -Root $fxRoot -LastSeenSha $tipBeforeSg4
    $cSg4 = Add-FxJobCommit -Root $fxRoot -JobId $sgJob4 -Allow 'docs/fixtures/resident/sync-gate-absent.md' -Msg 'sync-gate absent'
    [void](Invoke-FxGit $fxRoot @('update-ref', 'refs/remotes/origin/main', $cSg4))
    Clear-SyncGateQueueJob -Root $fxRoot -JobId $sgJob4
    $sgHash4 = Get-SyncGateTipJobHash -Root $fxRoot -JobId $sgJob4
    Write-SyncGateIntakeAwaiting -Root $fxRoot -JobId $sgJob4 -Hash $sgHash4
    Write-SyncGateApprovalState -Root $fxRoot -Jobs @{}
    $syncSg4 = Sync-GitHubResidentDispatchQueue -RepoRoot $fxRoot
    $hitSg4 = Find-GitHubResidentDispatchQueueItem -Queue (Read-GitHubResidentDispatchQueue -RepoRoot $fxRoot) `
        -JobId $sgJob4 -ContentSha256 $sgHash4
    $lifeSg4 = ''
    $recSg4 = Read-JobIntakeJobRecord -RepoRoot $fxRoot -JobId $sgJob4
    if ($null -ne $recSg4) { $lifeSg4 = [string](Get-JobIntakeRecProp $recSg4 'lifecycle') }
    if ([bool]$syncSg4.Ok -and $null -ne $hitSg4 -and $lifeSg4 -eq 'AWAITING_APPROVAL') {
        Write-Val 'VAL_SYNC_GATE_ABSENT_UNCHANGED=PASS'
    }
    else {
        Write-Val ("VAL_SYNC_GATE_ABSENT_UNCHANGED=FAIL sync={0} reason={1} hit={2} life={3}" -f `
                $syncSg4.Ok, $syncSg4.Reason, ($null -ne $hitSg4), $lifeSg4)
        $fail++
    }

    # --- DISPATCH-027: VAL_EXECGATE_* (real gate; AutoApprove off) ---
    $script:GitHubResidentDispatchExecGateAutoApprove = $false
    $script:GitHubResidentDispatchExecGateReceiveDisabled = $true
    $script:GitHubResidentDispatchExecGateNotifyInvoker = {
        param($RepoRoot, $JobId, $ContentSha256, $PaperText)
        return [pscustomobject]@{
            Ok = $true; Reason = 'APPROVAL_NOTIFY_DRY_RUN'; Output = 'APPROVAL_NOTIFY=DRY_RUN'
        }
    }
    function Clear-FxExecGateSelection {
        param([string]$Root)
        $st = ConvertTo-GitHubResidentDispatchHashtable (Read-GitHubResidentDispatchState -RepoRoot $Root)
        $st = ConvertTo-GitHubResidentDispatchHashtable (Clear-GitHubResidentDispatchSelectionFields -State $st)
        $st['status'] = 'ACTIVE'
        $st['reason'] = ''
        $st['shutdown'] = $false
        $st['activated'] = $true
        Save-GitHubResidentDispatchState -RepoRoot $Root -State $st
        # Prior suite cases leave queued/parked items; drain so the next tip Job is head.
        $q = Read-GitHubResidentDispatchQueue -RepoRoot $Root
        $list = New-Object System.Collections.Generic.List[object]
        foreach ($it in @($q.items)) {
            $h = ConvertTo-GitHubResidentDispatchHashtable $it
            if ([string]$h['status'] -ne 'terminal') {
                $h['status'] = 'terminal'
                $h['terminal_lifecycle'] = 'SKIPPED'
                $h['block_reason'] = 'EXECGATE_FIXTURE_DRAIN'
            }
            [void]$list.Add([pscustomobject]$h)
        }
        $qh = ConvertTo-GitHubResidentDispatchHashtable $q
        $qh['items'] = @($list.ToArray())
        Save-GitHubResidentDispatchQueue -RepoRoot $Root -Queue $qh
    }
    function Write-FxExecGateApproval {
        param(
            [string]$Root,
            [string]$JobId,
            [string]$Sha,
            [string]$Status = 'APPROVED',
            [string]$Decision = 'approve',
            [bool]$Used = $true,
            [bool]$Notified = $true
        )
        $path = Get-ApprovalStatePath -Repo $Root
        $st = $null
        try { $st = Read-ApprovalState -Path $path } catch { $st = $null }
        if ($null -eq $st) { $st = New-EmptyApprovalState }
        Set-ApprovalJob -State $st -JobId $JobId -Fields @{
            status          = $Status
            decision        = $Decision
            used            = $Used
            notified        = $Notified
            job_sha256      = $Sha.ToLowerInvariant()
            target_agent    = 'gamma'
            type            = 'full_e2e_validation'
            path            = ('jobs/inbox/{0}.md' -f $JobId)
            approval_source = 'telegram'
        }
        Save-ApprovalState -Path $path -State $st
    }
    function Queue-OnlyFxJob {
        param([string]$Root, [string]$JobId, [string]$Allow, [string]$Msg)
        $tipBefore = (Get-GitHubResidentDispatchOriginTipSha -RepoRoot $Root).Sha
        $c = Add-FxJobCommit -Root $Root -JobId $JobId -Allow $Allow -Msg $Msg
        [void](Invoke-FxGit $Root @('update-ref', 'refs/remotes/origin/main', $c))
        # Keep baseline/last_seen so Sync enqueues only this tip job.
        $st = ConvertTo-GitHubResidentDispatchHashtable (Read-GitHubResidentDispatchState -RepoRoot $Root)
        if (-not [string]::IsNullOrWhiteSpace($tipBefore)) { $st['last_seen_origin_sha'] = $tipBefore }
        Save-GitHubResidentDispatchState -RepoRoot $Root -State $st
        [void](Sync-GitHubResidentDispatchQueue -RepoRoot $Root)
        $live = Get-LiveJobInboxSha256 -RepoRoot $Root -JobId $JobId
        return [pscustomobject]@{ Tip = $c; Sha = [string]$live.Sha256 }
    }

    Clear-FxExecGateSelection -Root $fxRoot
    $eg1 = Queue-OnlyFxJob -Root $fxRoot -JobId 'JOB-RESIDENT-EXECGATE-NONE-001' `
        -Allow 'docs/fixtures/resident/execgate-none.md' -Msg 'execgate none'
    $env:RESIDENT_STUB_HOST_BEHAVIOR = 'success'
    $selEg1 = Select-GitHubResidentDispatchNextJob -RepoRoot $fxRoot
    $lifeEg1 = ''
    $recEg1 = Read-JobIntakeJobRecord -RepoRoot $fxRoot -JobId 'JOB-RESIDENT-EXECGATE-NONE-001'
    if ($null -ne $recEg1) { $lifeEg1 = [string](Get-JobIntakeRecProp $recEg1 'lifecycle') }
    $hitEg1 = Find-GitHubResidentDispatchQueueItem -Queue (Read-GitHubResidentDispatchQueue -RepoRoot $fxRoot) `
        -JobId 'JOB-RESIDENT-EXECGATE-NONE-001' -ContentSha256 $eg1.Sha
    if ([bool]$selEg1.Ok -and -not [bool]$selEg1.Selected `
            -and [string]$selEg1.Reason -eq 'AWAITING_EXECUTION_APPROVAL' `
            -and $lifeEg1 -eq 'AWAITING_EXECUTION_APPROVAL' `
            -and $null -ne $hitEg1 -and [string]$hitEg1.status -eq 'queued') {
        Write-Val 'VAL_EXECGATE_NO_LAUNCH_BEFORE_APPROVAL=PASS'
    }
    else {
        Write-Val ("VAL_EXECGATE_NO_LAUNCH_BEFORE_APPROVAL=FAIL ok={0} sel={1} reason={2} life={3} q={4}" -f `
                $selEg1.Ok, $selEg1.Selected, $selEg1.Reason, $lifeEg1, $(if ($null -ne $hitEg1) { $hitEg1.status } else { 'missing' }))
        $fail++
    }

    Clear-FxExecGateSelection -Root $fxRoot
    $eg2 = Queue-OnlyFxJob -Root $fxRoot -JobId 'JOB-RESIDENT-EXECGATE-REJECT-001' `
        -Allow 'docs/fixtures/resident/execgate-reject.md' -Msg 'execgate reject'
    Write-FxExecGateApproval -Root $fxRoot -JobId 'JOB-RESIDENT-EXECGATE-REJECT-001' -Sha $eg2.Sha `
        -Status 'REJECTED' -Decision 'reject' -Used $true
    function Get-FxNonPipelineLocalPorcelain([string]$Root) {
        $raw = (Invoke-FxGit $Root @('status', '--porcelain', '-uall')).Text
        if ([string]::IsNullOrWhiteSpace($raw)) { return '' }
        $kept = New-Object System.Collections.Generic.List[string]
        foreach ($line in ($raw -split '\r?\n')) {
            if ([string]::IsNullOrWhiteSpace($line)) { continue }
            # Paper: reject must not touch the worktree deliverable surface. Pipeline-local
            # intake/queue/log/gate bookkeeping under .pipeline-local is expected.
            if ($line -match '(^.. |\?\? )\.pipeline-local(/|\\)') { continue }
            [void]$kept.Add($line)
        }
        return (($kept.ToArray()) -join "`n")
    }
    $paperBeforeEg2 = Get-LiveJobInboxSha256 -RepoRoot $fxRoot -JobId 'JOB-RESIDENT-EXECGATE-REJECT-001'
    $porcBeforeEg2 = Get-FxNonPipelineLocalPorcelain -Root $fxRoot
    $selEg2 = Select-GitHubResidentDispatchNextJob -RepoRoot $fxRoot
    $porcAfterEg2 = Get-FxNonPipelineLocalPorcelain -Root $fxRoot
    $paperAfterEg2 = Get-LiveJobInboxSha256 -RepoRoot $fxRoot -JobId 'JOB-RESIDENT-EXECGATE-REJECT-001'
    $lifeEg2 = ''
    $recEg2 = Read-JobIntakeJobRecord -RepoRoot $fxRoot -JobId 'JOB-RESIDENT-EXECGATE-REJECT-001'
    if ($null -ne $recEg2) { $lifeEg2 = [string](Get-JobIntakeRecProp $recEg2 'lifecycle') }
    $hitEg2 = Find-GitHubResidentDispatchQueueItem -Queue (Read-GitHubResidentDispatchQueue -RepoRoot $fxRoot) `
        -JobId 'JOB-RESIDENT-EXECGATE-REJECT-001' -ContentSha256 $eg2.Sha
    $logEg2 = Get-Content (Get-GitHubResidentDispatchLogPath -RepoRoot $fxRoot) -Raw -ErrorAction SilentlyContinue
    $noWorktreeTouch = ($porcAfterEg2 -eq $porcBeforeEg2) `
        -and [bool]$paperBeforeEg2.Ok -and [bool]$paperAfterEg2.Ok `
        -and ([string]$paperBeforeEg2.Sha256 -eq [string]$paperAfterEg2.Sha256)
    if ([bool]$selEg2.Ok -and -not [bool]$selEg2.Selected `
            -and [string]$selEg2.Reason -eq 'EXECUTION_GATE_REJECTED' `
            -and $lifeEg2 -eq 'REJECTED' `
            -and $null -ne $hitEg2 -and [string]$hitEg2.status -eq 'terminal' `
            -and ($logEg2 -match 'EXECUTION_GATE_REJECTED job=JOB-RESIDENT-EXECGATE-REJECT-001') `
            -and $noWorktreeTouch) {
        Write-Val 'VAL_EXECGATE_REJECT=PASS'
    }
    else {
        Write-Val ("VAL_EXECGATE_REJECT=FAIL ok={0} sel={1} reason={2} life={3} q={4} dirt={5} porc={6}" -f `
                $selEg2.Ok, $selEg2.Selected, $selEg2.Reason, $lifeEg2, `
                $(if ($null -ne $hitEg2) { $hitEg2.status } else { 'missing' }), (-not $noWorktreeTouch), $porcAfterEg2)
        $fail++
    }

    Clear-FxExecGateSelection -Root $fxRoot
    $eg3 = Queue-OnlyFxJob -Root $fxRoot -JobId 'JOB-RESIDENT-EXECGATE-APPROVE-001' `
        -Allow 'docs/fixtures/resident/execgate-approve.md' -Msg 'execgate approve'
    Write-FxExecGateApproval -Root $fxRoot -JobId 'JOB-RESIDENT-EXECGATE-APPROVE-001' -Sha ('f' * 64) `
        -Status 'APPROVED' -Decision 'approve' -Used $true
    $selEg3Bad = Select-GitHubResidentDispatchNextJob -RepoRoot $fxRoot
    $lifeEg3Bad = ''
    $recEg3Bad = Read-JobIntakeJobRecord -RepoRoot $fxRoot -JobId 'JOB-RESIDENT-EXECGATE-APPROVE-001'
    if ($null -ne $recEg3Bad) { $lifeEg3Bad = [string](Get-JobIntakeRecProp $recEg3Bad 'lifecycle') }
    Write-FxExecGateApproval -Root $fxRoot -JobId 'JOB-RESIDENT-EXECGATE-APPROVE-001' -Sha $eg3.Sha `
        -Status 'APPROVED' -Decision 'approve' -Used $true
    $env:RESIDENT_STUB_HOST_BEHAVIOR = 'success'
    $selEg3Ok = Select-GitHubResidentDispatchNextJob -RepoRoot $fxRoot
    $termEg3 = $false
    if ([bool]$selEg3Ok.Selected) {
        $deadlineEg3 = [datetime]::UtcNow.AddSeconds(20)
        while ([datetime]::UtcNow -lt $deadlineEg3) {
            $obsEg3 = Observe-GitHubResidentDispatchSelected -RepoRoot $fxRoot
            if ([bool]$obsEg3.Terminal) { $termEg3 = $true; break }
            Start-Sleep -Milliseconds 200
        }
    }
    if ([bool]$selEg3Bad.Ok -and -not [bool]$selEg3Bad.Selected `
            -and [string]$selEg3Bad.Reason -eq 'AWAITING_EXECUTION_APPROVAL' `
            -and [bool]$selEg3Ok.Ok -and [bool]$selEg3Ok.Selected -and [string]$selEg3Ok.Reason -eq 'SELECTED' `
            -and $termEg3) {
        Write-Val 'VAL_EXECGATE_APPROVE=PASS'
    }
    else {
        Write-Val ("VAL_EXECGATE_APPROVE=FAIL badSel={0}/{1} badReason={2} okSel={3}/{4} okReason={5} term={6} lifeBad={7}" -f `
                $selEg3Bad.Ok, $selEg3Bad.Selected, $selEg3Bad.Reason, `
                $selEg3Ok.Ok, $selEg3Ok.Selected, $selEg3Ok.Reason, $termEg3, $lifeEg3Bad)
        $fail++
    }
    $script:GitHubResidentDispatchExecGateNotifyInvoker = $null
    $script:GitHubResidentDispatchExecGateAutoApprove = $true

    # --- DISPATCH-033: VAL_DEADLINE_* (host deadline must not orphan a live job) ---
    $utf8nbDl = New-Object System.Text.UTF8Encoding $false
    function Clear-FxDeadlineSelection {
        param([string]$Root)
        $st = ConvertTo-GitHubResidentDispatchHashtable (Read-GitHubResidentDispatchState -RepoRoot $Root)
        $st = ConvertTo-GitHubResidentDispatchHashtable (Clear-GitHubResidentDispatchSelectionFields -State $st)
        $st['status'] = 'ACTIVE'
        $st['reason'] = ''
        $st['shutdown'] = $false
        $st['activated'] = $true
        Save-GitHubResidentDispatchState -RepoRoot $Root -State $st
    }
    function Drain-FxDeadlineQueue {
        param([string]$Root)
        $q = Read-GitHubResidentDispatchQueue -RepoRoot $Root
        $list = New-Object System.Collections.Generic.List[object]
        foreach ($it in @($q.items)) {
            $h = ConvertTo-GitHubResidentDispatchHashtable $it
            if ([string]$h['status'] -ne 'terminal') {
                $h['status'] = 'terminal'
                $h['terminal_lifecycle'] = 'SKIPPED'
                $h['block_reason'] = 'DEADLINE_FIXTURE_DRAIN'
            }
            [void]$list.Add([pscustomobject]$h)
        }
        $qh = ConvertTo-GitHubResidentDispatchHashtable $q
        $qh['items'] = @($list.ToArray())
        Save-GitHubResidentDispatchQueue -RepoRoot $Root -Queue $qh
    }
    function Write-FxDeadlineIntake {
        param(
            [string]$Root,
            [string]$JobId,
            [string]$Hash,
            [string]$Life = 'VALIDATING',
            [bool]$CompletedNotified = $false,
            [bool]$FailedNotified = $false
        )
        $dir = Join-Path $Root '.pipeline-local\job-intake\jobs'
        New-Item -ItemType Directory -Force -Path $dir | Out-Null
        $path = Join-Path $dir ($JobId + '.json')
        $obj = [ordered]@{
            schema_version      = 1
            job_id              = $JobId
            content_sha256      = $Hash.ToLowerInvariant()
            lifecycle           = $Life
            intake_status       = 'ENQUEUED'
            request_id          = ('rid-dl-' + $JobId)
            attempt_id          = ('aid-dl-' + $JobId)
            started_notified    = $true
            completed_notified  = $CompletedNotified
            failed_notified     = $FailedNotified
            updated_at          = '2026-11-18T00:00:00Z'
        }
        [System.IO.File]::WriteAllText($path, (($obj | ConvertTo-Json -Depth 6) + "`n"), $utf8nbDl)
    }
    function Write-FxDeadlineStdoutLog {
        param(
            [string]$Root,
            [string]$JobId,
            [string]$HostResult = 'SINGLE_JOB_DEADLINE',
            [datetime]$WriteTimeUtc = [datetime]::MinValue
        )
        $dir = Get-GitHubResidentDispatchDir -RepoRoot $Root
        New-Item -ItemType Directory -Force -Path $dir | Out-Null
        $path = Join-Path $dir ('child-host-{0}.stdout.log' -f $JobId)
        $body = @(
            'SINGLE_JOB_DEADLINE_UTC=2026-11-18T09:48:56.0000000Z'
            ('SINGLE_JOB_STOP_DISPATCH=True reason={0}' -f $(if ($HostResult -eq 'SINGLE_JOB_DEADLINE') { 'DEADLINE_EXCEEDED' } else { 'OTHER' }))
            ('CONTROL_PLANE_HOST_RESULT={0}' -f $HostResult)
            'LOCK_RELEASED'
        ) -join "`n"
        [System.IO.File]::WriteAllText($path, ($body + "`n"), $utf8nbDl)
        if ($WriteTimeUtc -ne [datetime]::MinValue) {
            $fi = Get-Item -LiteralPath $path
            $fi.LastWriteTimeUtc = $WriteTimeUtc
        }
        return $path
    }
    function Plant-FxDeadlineSelectedDeadChild {
        param(
            [string]$Root,
            [string]$JobId,
            [string]$Hash,
            [string]$StartUtc,
            [int]$ChildPid = 999999001
        )
        $hostPs1 = Get-GitHubResidentDispatchHostScriptPath -RepoRoot $Root
        $q = Update-GitHubResidentDispatchQueueItemFields `
            -Queue (Read-GitHubResidentDispatchQueue -RepoRoot $Root) `
            -JobId $JobId -ContentSha256 $Hash -Set @{
            status = 'selected'
        }
        Save-GitHubResidentDispatchQueue -RepoRoot $Root -Queue $q
        $st = ConvertTo-GitHubResidentDispatchHashtable (Read-GitHubResidentDispatchState -RepoRoot $Root)
        $st['selected_job_id'] = $JobId
        $st['selected_content_sha256'] = $Hash.ToLowerInvariant()
        $st['selected_child_pid'] = $ChildPid
        $st['selected_child_host_script'] = $hostPs1
        $st['selected_child_args_fp'] = 'deadline-fixture'
        $st['selected_child_exe'] = 'powershell.exe'
        $st['selected_child_start_time_utc'] = $StartUtc
        $st['selected_start_intent_phase'] = 'STARTED'
        $st['selected_started_at'] = $StartUtc
        $st['status'] = 'SELECTED'
        $st['reason'] = 'DEADLINE_FIXTURE'
        $st['activated'] = $true
        $st['shutdown'] = $false
        Save-GitHubResidentDispatchState -RepoRoot $Root -State $st
    }

    Drain-FxDeadlineQueue -Root $fxRoot
    Clear-FxDeadlineSelection -Root $fxRoot

    # VAL_DEADLINE_RESPAWN
    $dl1 = Queue-OnlyFxJob -Root $fxRoot -JobId 'JOB-RESIDENT-DEADLINE-RESPAWN-001' `
        -Allow 'docs/fixtures/resident/deadline-respawn.md' -Msg 'deadline respawn'
    Write-FxDeadlineIntake -Root $fxRoot -JobId 'JOB-RESIDENT-DEADLINE-RESPAWN-001' -Hash $dl1.Sha -Life 'VALIDATING'
    $startDl1 = (Get-Date).ToUniversalTime().AddMinutes(-30).ToString('o')
    Plant-FxDeadlineSelectedDeadChild -Root $fxRoot -JobId 'JOB-RESIDENT-DEADLINE-RESPAWN-001' `
        -Hash $dl1.Sha -StartUtc $startDl1
    $paperDl1 = Join-Path $fxRoot 'jobs\inbox\JOB-RESIDENT-DEADLINE-RESPAWN-001.md'
    $paperExistedDl1 = Test-Path -LiteralPath $paperDl1
    [void](Write-FxDeadlineStdoutLog -Root $fxRoot -JobId 'JOB-RESIDENT-DEADLINE-RESPAWN-001' `
            -HostResult 'SINGLE_JOB_DEADLINE' -WriteTimeUtc (Get-Date).ToUniversalTime())
    $logBeforeDl1 = Get-Content (Get-GitHubResidentDispatchLogPath -RepoRoot $fxRoot) -Raw -ErrorAction SilentlyContinue
    if ($null -eq $logBeforeDl1) { $logBeforeDl1 = '' }
    $obsDl1 = Observe-GitHubResidentDispatchSelected -RepoRoot $fxRoot
    $hitDl1 = Find-GitHubResidentDispatchQueueItem -Queue (Read-GitHubResidentDispatchQueue -RepoRoot $fxRoot) `
        -JobId 'JOB-RESIDENT-DEADLINE-RESPAWN-001' -ContentSha256 $dl1.Sha
    $stDl1 = Read-GitHubResidentDispatchState -RepoRoot $fxRoot
    $logAfterDl1 = Get-Content (Get-GitHubResidentDispatchLogPath -RepoRoot $fxRoot) -Raw -ErrorAction SilentlyContinue
    $respawnLogged = ($logAfterDl1 -match 'CHILD_HOST_DEADLINE_RESPAWN job=JOB-RESIDENT-DEADLINE-RESPAWN-001')
    $noTermCleanup = ($logAfterDl1.Substring($logBeforeDl1.Length) -notmatch 'MATERIALIZED_CLEANUP.*JOB-RESIDENT-DEADLINE-RESPAWN-001.*terminal_cleanup')
    $paperStillDl1 = (-not $paperExistedDl1) -or (Test-Path -LiteralPath $paperDl1)
    $termFieldsEmpty = ($null -ne $hitDl1) `
        -and [string]::IsNullOrWhiteSpace([string](Get-GitHubResidentDispatchProp $hitDl1 'terminal_lifecycle' '')) `
        -and ([string](Get-GitHubResidentDispatchProp $hitDl1 'block_reason' '') -ne 'NOTIFY_TIMEOUT_AFTER_TERMINAL')
    # block_reason may be empty or prior; must not be terminalized this Observe
    $exitsDl1 = 0
    try { $exitsDl1 = [int](Get-GitHubResidentDispatchProp $hitDl1 'child_deadline_exits' 0) } catch { $exitsDl1 = -1 }
    if ([bool]$obsDl1.Ok -and -not [bool]$obsDl1.Terminal `
            -and [string]$obsDl1.Reason -eq 'CHILD_DEADLINE_RESPAWN' `
            -and $null -ne $hitDl1 -and [string]$hitDl1.status -eq 'queued' `
            -and $exitsDl1 -eq 1 `
            -and -not [string]::IsNullOrWhiteSpace([string](Get-GitHubResidentDispatchProp $hitDl1 'last_child_deadline_at' '')) `
            -and [string]::IsNullOrWhiteSpace([string]$stDl1.selected_job_id) `
            -and [string]$stDl1.reason -eq 'CHILD_DEADLINE_RESPAWN' `
            -and [string]$stDl1.status -eq 'ACTIVE' `
            -and $respawnLogged -and $noTermCleanup -and $paperStillDl1 `
            -and [string]$hitDl1.status -ne 'terminal') {
        Write-Val 'VAL_DEADLINE_RESPAWN=PASS'
    }
    else {
        Write-Val ("VAL_DEADLINE_RESPAWN=FAIL ok={0} term={1} reason={2} q={3} exits={4} sel={5} stReason={6} log={7} paper={8}" -f `
                $obsDl1.Ok, $obsDl1.Terminal, $obsDl1.Reason, `
                $(if ($null -ne $hitDl1) { $hitDl1.status } else { 'missing' }), $exitsDl1, `
                $stDl1.selected_job_id, $stDl1.reason, $respawnLogged, $paperStillDl1)
        $fail++
    }

    # VAL_DEADLINE_STALE_EVIDENCE
    Clear-FxDeadlineSelection -Root $fxRoot
    Drain-FxDeadlineQueue -Root $fxRoot
    $dl2 = Queue-OnlyFxJob -Root $fxRoot -JobId 'JOB-RESIDENT-DEADLINE-STALE-001' `
        -Allow 'docs/fixtures/resident/deadline-stale.md' -Msg 'deadline stale'
    Write-FxDeadlineIntake -Root $fxRoot -JobId 'JOB-RESIDENT-DEADLINE-STALE-001' -Hash $dl2.Sha -Life 'VALIDATING'
    $startDl2 = (Get-Date).ToUniversalTime().ToString('o')
    Plant-FxDeadlineSelectedDeadChild -Root $fxRoot -JobId 'JOB-RESIDENT-DEADLINE-STALE-001' `
        -Hash $dl2.Sha -StartUtc $startDl2
    [void](Write-FxDeadlineStdoutLog -Root $fxRoot -JobId 'JOB-RESIDENT-DEADLINE-STALE-001' `
            -HostResult 'SINGLE_JOB_DEADLINE' `
            -WriteTimeUtc (Get-Date).ToUniversalTime().AddHours(-2))
    $obsDl2 = Observe-GitHubResidentDispatchSelected -RepoRoot $fxRoot
    $hitDl2 = Find-GitHubResidentDispatchQueueItem -Queue (Read-GitHubResidentDispatchQueue -RepoRoot $fxRoot) `
        -JobId 'JOB-RESIDENT-DEADLINE-STALE-001' -ContentSha256 $dl2.Sha
    if ([bool]$obsDl2.Ok -and [bool]$obsDl2.Terminal `
            -and [string]$obsDl2.Reason -eq 'CHILD_EXIT_WITHOUT_TERMINAL' `
            -and $null -ne $hitDl2 -and [string]$hitDl2.status -eq 'terminal' `
            -and [string]$hitDl2.terminal_lifecycle -eq 'BLOCKED') {
        Write-Val 'VAL_DEADLINE_STALE_EVIDENCE=PASS'
    }
    else {
        Write-Val ("VAL_DEADLINE_STALE_EVIDENCE=FAIL ok={0} term={1} reason={2} q={3}/{4}" -f `
                $obsDl2.Ok, $obsDl2.Terminal, $obsDl2.Reason, `
                $(if ($null -ne $hitDl2) { $hitDl2.status } else { 'missing' }), `
                $(if ($null -ne $hitDl2) { $hitDl2.terminal_lifecycle } else { '' }))
        $fail++
    }

    # VAL_DEADLINE_OWNERSHIP_UNKNOWN (alive PID + mismatched ownership; deadline log present)
    Clear-FxDeadlineSelection -Root $fxRoot
    Drain-FxDeadlineQueue -Root $fxRoot
    $dl3 = Queue-OnlyFxJob -Root $fxRoot -JobId 'JOB-RESIDENT-DEADLINE-OWN-001' `
        -Allow 'docs/fixtures/resident/deadline-own.md' -Msg 'deadline own'
    Write-FxDeadlineIntake -Root $fxRoot -JobId 'JOB-RESIDENT-DEADLINE-OWN-001' -Hash $dl3.Sha -Life 'VALIDATING'
    $hostPs1Dl = Get-GitHubResidentDispatchHostScriptPath -RepoRoot $fxRoot
    $qDl3 = Update-GitHubResidentDispatchQueueItemFields `
        -Queue (Read-GitHubResidentDispatchQueue -RepoRoot $fxRoot) `
        -JobId 'JOB-RESIDENT-DEADLINE-OWN-001' -ContentSha256 $dl3.Sha -Set @{ status = 'selected' }
    Save-GitHubResidentDispatchQueue -RepoRoot $fxRoot -Queue $qDl3
    $stDl3 = ConvertTo-GitHubResidentDispatchHashtable (Read-GitHubResidentDispatchState -RepoRoot $fxRoot)
    $stDl3['selected_job_id'] = 'JOB-RESIDENT-DEADLINE-OWN-001'
    $stDl3['selected_content_sha256'] = $dl3.Sha.ToLowerInvariant()
    $stDl3['selected_child_pid'] = $PID
    $stDl3['selected_child_host_script'] = $hostPs1Dl
    $stDl3['selected_child_args_fp'] = 'x'
    $stDl3['selected_child_exe'] = 'powershell.exe'
    $stDl3['selected_child_start_time_utc'] = (Get-Date).ToUniversalTime().AddHours(-5).ToString('o')
    $stDl3['selected_start_intent_phase'] = 'STARTED'
    $stDl3['status'] = 'SELECTED'
    $stDl3['reason'] = 'TEST_FAKE_OWNER_DEADLINE'
    $stDl3['activated'] = $true
    $stDl3['shutdown'] = $false
    Save-GitHubResidentDispatchState -RepoRoot $fxRoot -State $stDl3
    [void](Write-FxDeadlineStdoutLog -Root $fxRoot -JobId 'JOB-RESIDENT-DEADLINE-OWN-001' `
            -HostResult 'SINGLE_JOB_DEADLINE' -WriteTimeUtc (Get-Date).ToUniversalTime())
    $obsDl3 = Observe-GitHubResidentDispatchSelected -RepoRoot $fxRoot
    $hitDl3 = Find-GitHubResidentDispatchQueueItem -Queue (Read-GitHubResidentDispatchQueue -RepoRoot $fxRoot) `
        -JobId 'JOB-RESIDENT-DEADLINE-OWN-001' -ContentSha256 $dl3.Sha
    $stillSelDl3 = [string](Read-GitHubResidentDispatchState -RepoRoot $fxRoot).selected_job_id `
        -eq 'JOB-RESIDENT-DEADLINE-OWN-001'
    $exitsDl3 = 0
    try { $exitsDl3 = [int](Get-GitHubResidentDispatchProp $hitDl3 'child_deadline_exits' 0) } catch { $exitsDl3 = 0 }
    if (-not [bool]$obsDl3.Ok -and [string]$obsDl3.Reason -eq 'CHILD_OWNERSHIP_UNKNOWN' `
            -and -not [bool]$obsDl3.Terminal -and $stillSelDl3 `
            -and $null -ne $hitDl3 -and [string]$hitDl3.status -eq 'selected' `
            -and $exitsDl3 -eq 0) {
        Write-Val 'VAL_DEADLINE_OWNERSHIP_UNKNOWN=PASS'
    }
    else {
        Write-Val ("VAL_DEADLINE_OWNERSHIP_UNKNOWN=FAIL ok={0} reason={1} term={2} keep={3} q={4} exits={5}" -f `
                $obsDl3.Ok, $obsDl3.Reason, $obsDl3.Terminal, $stillSelDl3, `
                $(if ($null -ne $hitDl3) { $hitDl3.status } else { 'missing' }), $exitsDl3)
        $fail++
    }
    Clear-FxDeadlineSelection -Root $fxRoot
    $qDl3Term = Update-GitHubResidentDispatchQueueItemFields `
        -Queue (Read-GitHubResidentDispatchQueue -RepoRoot $fxRoot) `
        -JobId 'JOB-RESIDENT-DEADLINE-OWN-001' -ContentSha256 $dl3.Sha -Set @{
        status             = 'terminal'
        terminal_lifecycle = 'BLOCKED'
        block_reason       = 'DEADLINE_OWN_FIXTURE_DONE'
    }
    Save-GitHubResidentDispatchQueue -RepoRoot $fxRoot -Queue $qDl3Term

    # VAL_DEADLINE_TERMINAL_LIFE (intake already terminal + deadline stdout => SELECTED_TERMINAL path)
    Drain-FxDeadlineQueue -Root $fxRoot
    $dl4 = Queue-OnlyFxJob -Root $fxRoot -JobId 'JOB-RESIDENT-DEADLINE-TERM-001' `
        -Allow 'docs/fixtures/resident/deadline-term.md' -Msg 'deadline term'
    Write-FxDeadlineIntake -Root $fxRoot -JobId 'JOB-RESIDENT-DEADLINE-TERM-001' -Hash $dl4.Sha `
        -Life 'COMPLETED' -CompletedNotified $true
    $startDl4 = (Get-Date).ToUniversalTime().AddMinutes(-10).ToString('o')
    Plant-FxDeadlineSelectedDeadChild -Root $fxRoot -JobId 'JOB-RESIDENT-DEADLINE-TERM-001' `
        -Hash $dl4.Sha -StartUtc $startDl4
    [void](Write-FxDeadlineStdoutLog -Root $fxRoot -JobId 'JOB-RESIDENT-DEADLINE-TERM-001' `
            -HostResult 'SINGLE_JOB_DEADLINE' -WriteTimeUtc (Get-Date).ToUniversalTime())
    $obsDl4 = Observe-GitHubResidentDispatchSelected -RepoRoot $fxRoot
    $hitDl4 = Find-GitHubResidentDispatchQueueItem -Queue (Read-GitHubResidentDispatchQueue -RepoRoot $fxRoot) `
        -JobId 'JOB-RESIDENT-DEADLINE-TERM-001' -ContentSha256 $dl4.Sha
    if ([bool]$obsDl4.Ok -and [bool]$obsDl4.Terminal `
            -and [string]$obsDl4.Reason -eq 'TERMINAL' `
            -and [string]$obsDl4.Lifecycle -eq 'COMPLETED' `
            -and $null -ne $hitDl4 -and [string]$hitDl4.status -eq 'terminal' `
            -and [string]$hitDl4.terminal_lifecycle -eq 'COMPLETED') {
        Write-Val 'VAL_DEADLINE_TERMINAL_LIFE=PASS'
    }
    else {
        Write-Val ("VAL_DEADLINE_TERMINAL_LIFE=FAIL ok={0} term={1} reason={2} life={3} q={4}/{5}" -f `
                $obsDl4.Ok, $obsDl4.Terminal, $obsDl4.Reason, $obsDl4.Lifecycle, `
                $(if ($null -ne $hitDl4) { $hitDl4.status } else { 'missing' }), `
                $(if ($null -ne $hitDl4) { $hitDl4.terminal_lifecycle } else { '' }))
        $fail++
    }
    Clear-FxDeadlineSelection -Root $fxRoot

    # --- DISPATCH-007: VAL_FF_* (sync-time clone auto-advance) ---
    $script:GitHubResidentDispatchSyncFfNotifyDryRun = $true
    $script:GitHubResidentDispatchSelectionNotifyDryRun = $true
    $utf8nbFf = New-Object System.Text.UTF8Encoding $false
    function Clear-FxFfIdleState {
        param([string]$Root)
        $st = ConvertTo-GitHubResidentDispatchHashtable (Read-GitHubResidentDispatchState -RepoRoot $Root)
        $st = ConvertTo-GitHubResidentDispatchHashtable (Clear-GitHubResidentDispatchSelectionFields -State $st)
        $st['status'] = 'ACTIVE'
        $st['reason'] = ''
        $st['shutdown'] = $false
        $st['activated'] = $true
        Save-GitHubResidentDispatchState -RepoRoot $Root -State $st
        $q = Read-GitHubResidentDispatchQueue -RepoRoot $Root
        $list = New-Object System.Collections.Generic.List[object]
        foreach ($it in @($q.items)) {
            $h = ConvertTo-GitHubResidentDispatchHashtable $it
            if ([string]$h['status'] -in @('selected', 'parked', 'queued')) {
                $h['status'] = 'terminal'
                $h['terminal_lifecycle'] = 'SKIPPED'
                $h['block_reason'] = 'FF_FIXTURE_DRAIN'
            }
            [void]$list.Add([pscustomobject]$h)
        }
        $qh = ConvertTo-GitHubResidentDispatchHashtable $q
        $qh['items'] = @($list.ToArray())
        Save-GitHubResidentDispatchQueue -RepoRoot $Root -Queue $qh
        Clear-GitHubResidentDispatchSyncFfBlockageState -RepoRoot $Root
        $cap = Join-Path (Get-GitHubResidentDispatchDir -RepoRoot $Root) 'sync-ff-notice.capture.json'
        if (Test-Path -LiteralPath $cap) { Remove-Item -LiteralPath $cap -Force -ErrorAction SilentlyContinue }
        # Fixture hygiene: drop leftover untracked paths from prior cases (never touches .pipeline-local).
        [void](Invoke-FxGit $Root @('checkout', '--', '.'))
        [void](Invoke-FxGit $Root @('clean', '-fd', '--exclude', '.pipeline-local'))
    }
    function Set-FxOriginAheadOfHead {
        param([string]$Root, [string]$JobId, [string]$Allow, [string]$Msg)
        $behind = (Invoke-FxGit $Root @('rev-parse', 'HEAD')).Text.Trim()
        $tip = Add-FxJobCommit -Root $Root -JobId $JobId -Allow $Allow -Msg $Msg
        [void](Invoke-FxGit $Root @('update-ref', 'refs/remotes/origin/main', $tip))
        $rh = Invoke-FxGit $Root @('reset', '--hard', $behind)
        if ($rh.ExitCode -ne 0) { throw ("FF_FIXTURE_RESET_FAILED: " + $rh.Text) }
        # Keep last_seen so Sync does not fight the fixture; tip moves via origin/main.
        $st = ConvertTo-GitHubResidentDispatchHashtable (Read-GitHubResidentDispatchState -RepoRoot $Root)
        $st['last_seen_origin_sha'] = $tip
        $st['tip_origin_sha'] = $tip
        Save-GitHubResidentDispatchState -RepoRoot $Root -State $st
        return [pscustomobject]@{ Behind = $behind; Tip = $tip }
    }
    function Get-FxLogHas([string]$Root, [string]$Needle) {
        $lp = Get-GitHubResidentDispatchLogPath -RepoRoot $Root
        if (-not (Test-Path -LiteralPath $lp)) { return $false }
        $raw = Get-Content -LiteralPath $lp -Raw -ErrorAction SilentlyContinue
        return ($raw -match [regex]::Escape($Needle))
    }

    Clear-FxFfIdleState -Root $fxRoot

    # VAL_FF_CLEAN
    $ffClean = Set-FxOriginAheadOfHead -Root $fxRoot -JobId 'JOB-RESIDENT-FF-CLEAN-001' `
        -Allow 'docs/fixtures/resident/ff-clean.md' -Msg 'ff clean tip'
    $headBefore = (Invoke-FxGit $fxRoot @('rev-parse', 'HEAD')).Text.Trim()
    $ff1 = Invoke-GitHubResidentDispatchSyncFastForward -RepoRoot $fxRoot
    $headAfter = (Invoke-FxGit $fxRoot @('rev-parse', 'HEAD')).Text.Trim()
    $cap1 = Join-Path (Get-GitHubResidentDispatchDir -RepoRoot $fxRoot) 'sync-ff-notice.capture.json'
    if ([bool]$ff1.Ok -and [bool]$ff1.Advanced -and [string]$ff1.Reason -eq 'ADVANCED' `
            -and $headBefore -eq $ffClean.Behind -and $headAfter -eq $ffClean.Tip `
            -and (Get-FxLogHas -Root $fxRoot -Needle ('SYNC_FF_ADVANCED from=' + $ffClean.Behind)) `
            -and -not (Test-Path -LiteralPath $cap1)) {
        Write-Val 'VAL_FF_CLEAN=PASS'
    }
    else {
        Write-Val ("VAL_FF_CLEAN=FAIL ok={0} adv={1} reason={2} head={3}/{4} tip={5} cap={6}" -f `
                $ff1.Ok, $ff1.Advanced, $ff1.Reason, $headBefore, $headAfter, $ffClean.Tip, (Test-Path $cap1))
        $fail++
    }

    # VAL_FF_MATERIALIZED_PAPER
    Clear-FxFfIdleState -Root $fxRoot
    $ffMat = Set-FxOriginAheadOfHead -Root $fxRoot -JobId 'JOB-RESIDENT-FF-MAT-001' `
        -Allow 'docs/fixtures/resident/ff-mat.md' -Msg 'ff mat tip'
    $relMat = 'jobs/inbox/JOB-RESIDENT-FF-MAT-001.md'
    $blobMat = Get-GitHubResidentDispatchGitBlobBytes -RepoRoot $fxRoot -Spec ($ffMat.Tip + ':' + $relMat)
    $fullMat = Join-Path $fxRoot ($relMat -replace '/', '\')
    New-Item -ItemType Directory -Force -Path (Split-Path $fullMat) | Out-Null
    [IO.File]::WriteAllBytes($fullMat, [byte[]]$blobMat.Bytes)
    $porcMatBefore = (Invoke-FxGit $fxRoot @('status', '--porcelain', '-uall', '--', $relMat)).Text
    $ff2 = Invoke-GitHubResidentDispatchSyncFastForward -RepoRoot $fxRoot
    $headMat = (Invoke-FxGit $fxRoot @('rev-parse', 'HEAD')).Text.Trim()
    $trackedMat = (Invoke-FxGit $fxRoot @('ls-files', '--', $relMat)).Text.Trim()
    $fileMatExists = Test-Path -LiteralPath $fullMat
    if ([bool]$ff2.Ok -and [bool]$ff2.Advanced -and $headMat -eq $ffMat.Tip `
            -and $fileMatExists -and $trackedMat -eq $relMat `
            -and ($porcMatBefore -match '\?\?')) {
        Write-Val 'VAL_FF_MATERIALIZED_PAPER=PASS'
    }
    else {
        Write-Val ("VAL_FF_MATERIALIZED_PAPER=FAIL ok={0} adv={1} head={2} tracked={3} exists={4} porc={5}" -f `
                $ff2.Ok, $ff2.Advanced, $headMat, $trackedMat, $fileMatExists, $porcMatBefore)
        $fail++
    }

    # VAL_FF_PAPER_MISMATCH
    Clear-FxFfIdleState -Root $fxRoot
    $ffMis = Set-FxOriginAheadOfHead -Root $fxRoot -JobId 'JOB-RESIDENT-FF-MIS-001' `
        -Allow 'docs/fixtures/resident/ff-mis.md' -Msg 'ff mis tip'
    $relMis = 'jobs/inbox/JOB-RESIDENT-FF-MIS-001.md'
    $fullMis = Join-Path $fxRoot ($relMis -replace '/', '\')
    New-Item -ItemType Directory -Force -Path (Split-Path $fullMis) | Out-Null
    [IO.File]::WriteAllBytes($fullMis, $utf8nbFf.GetBytes("NOT-THE-TIP-BLOB`n"))
    $bytesBeforeMis = [IO.File]::ReadAllBytes($fullMis)
    $ff3 = Invoke-GitHubResidentDispatchSyncFastForward -RepoRoot $fxRoot
    $headMis = (Invoke-FxGit $fxRoot @('rev-parse', 'HEAD')).Text.Trim()
    $bytesAfterMis = [IO.File]::ReadAllBytes($fullMis)
    $cap3 = Join-Path (Get-GitHubResidentDispatchDir -RepoRoot $fxRoot) 'sync-ff-notice.capture.json'
    $notify3 = Get-GitHubResidentDispatchSyncFfNotifyPath -RepoRoot $fxRoot
    $sameMis = ((Get-GitHubResidentDispatchSha256HexFromBytes $bytesBeforeMis) -eq `
            (Get-GitHubResidentDispatchSha256HexFromBytes $bytesAfterMis))
    if ([bool]$ff3.Ok -and -not [bool]$ff3.Advanced -and $headMis -eq $ffMis.Behind `
            -and $sameMis -and (Test-Path -LiteralPath $cap3) -and (Test-Path -LiteralPath $notify3)) {
        Write-Val 'VAL_FF_PAPER_MISMATCH=PASS'
    }
    else {
        Write-Val ("VAL_FF_PAPER_MISMATCH=FAIL ok={0} adv={1} reason={2} head={3} same={4} cap={5}" -f `
                $ff3.Ok, $ff3.Advanced, $ff3.Reason, $headMis, $sameMis, (Test-Path $cap3))
        $fail++
    }

    # VAL_FF_FOREIGN_DIRT (+ same-state skip + changed-state re-notify)
    Clear-FxFfIdleState -Root $fxRoot
    $ffDirt = Set-FxOriginAheadOfHead -Root $fxRoot -JobId 'JOB-RESIDENT-FF-DIRT-001' `
        -Allow 'docs/fixtures/resident/ff-dirt.md' -Msg 'ff dirt tip'
    $repRel = 'docs/telegram-pilot/work/ff-foreign-report.md'
    $repFull = Join-Path $fxRoot ($repRel -replace '/', '\')
    New-Item -ItemType Directory -Force -Path (Split-Path $repFull) | Out-Null
    [IO.File]::WriteAllText($repFull, "foreign work report`n", $utf8nbFf)
    $ff4a = Invoke-GitHubResidentDispatchSyncFastForward -RepoRoot $fxRoot
    $cap4 = Join-Path (Get-GitHubResidentDispatchDir -RepoRoot $fxRoot) 'sync-ff-notice.capture.json'
    $notify4 = Get-GitHubResidentDispatchSyncFfNotifyPath -RepoRoot $fxRoot
    $fp4a = ''
    if (Test-Path $notify4) {
        $fp4a = [string]((Get-Content $notify4 -Raw | ConvertFrom-Json).fingerprint)
    }
    $mtime4a = if (Test-Path $cap4) { (Get-Item $cap4).LastWriteTimeUtc } else { [datetime]::MinValue }
    Start-Sleep -Milliseconds 200
    $ff4b = Invoke-GitHubResidentDispatchSyncFastForward -RepoRoot $fxRoot
    $mtime4b = if (Test-Path $cap4) { (Get-Item $cap4).LastWriteTimeUtc } else { [datetime]::MinValue }
    # Change blockage state: add another foreign file
    $rep2 = Join-Path $fxRoot 'docs\telegram-pilot\work\ff-foreign-report-2.md'
    [IO.File]::WriteAllText($rep2, "second foreign`n", $utf8nbFf)
    $ff4c = Invoke-GitHubResidentDispatchSyncFastForward -RepoRoot $fxRoot
    $fp4c = ''
    if (Test-Path $notify4) {
        $fp4c = [string]((Get-Content $notify4 -Raw | ConvertFrom-Json).fingerprint)
    }
    $mtime4c = if (Test-Path $cap4) { (Get-Item $cap4).LastWriteTimeUtc } else { [datetime]::MinValue }
    $repStill = Test-Path -LiteralPath $repFull
    $headDirt = (Invoke-FxGit $fxRoot @('rev-parse', 'HEAD')).Text.Trim()
    if ([bool]$ff4a.Ok -and -not [bool]$ff4a.Advanced -and [string]$ff4a.Reason -eq 'FOREIGN_DIRT' `
            -and [string]$ff4b.Notify.Reason -eq 'NOTIFY_SKIPPED_SAME_FINGERPRINT' `
            -and $mtime4b -eq $mtime4a `
            -and $fp4c -ne $fp4a -and $mtime4c -gt $mtime4a `
            -and $repStill -and $headDirt -eq $ffDirt.Behind) {
        Write-Val 'VAL_FF_FOREIGN_DIRT=PASS'
    }
    else {
        Write-Val ("VAL_FF_FOREIGN_DIRT=FAIL a={0}/{1} bSkip={2} fp={3}/{4} mtimeEq={5} re={6} head={7}" -f `
                $ff4a.Advanced, $ff4a.Reason, $ff4b.Notify.Reason, $fp4a, $fp4c, ($mtime4b -eq $mtime4a), `
                ($mtime4c -gt $mtime4a), $headDirt)
        $fail++
    }

    # VAL_FF_OWNED_READY (DISPATCH-082): a live READY's deliverables are not FOREIGN_DIRT
    Clear-FxFfIdleState -Root $fxRoot
    $ffOwn = Set-FxOriginAheadOfHead -Root $fxRoot -JobId 'JOB-RESIDENT-FF-OWN-001' `
        -Allow 'docs/fixtures/resident/ff-own-tip.md' -Msg 'ff owned tip'
    $ownDeliv = 'docs/fixtures/resident/ff-owned-deliverable.md'
    $ownReady = 'docs/reports/ff-owned-ready.md'
    $ownDelivFull = Join-Path $fxRoot ($ownDeliv -replace '/', '\')
    $ownReadyFull = Join-Path $fxRoot ($ownReady -replace '/', '\')
    New-Item -ItemType Directory -Force -Path (Split-Path $ownDelivFull) | Out-Null
    New-Item -ItemType Directory -Force -Path (Split-Path $ownReadyFull) | Out-Null
    $ownBody = [byte[]][char[]]"owned-deliverable`n"
    [IO.File]::WriteAllBytes($ownDelivFull, $ownBody)
    [IO.File]::WriteAllBytes($ownReadyFull, ([byte[]][char[]]"owned-ready`n"))
    $ownBefore = [IO.File]::ReadAllBytes($ownDelivFull)
    $ownReadyBefore = [IO.File]::ReadAllBytes($ownReadyFull)
    Initialize-JobIntakeStore $fxRoot | Out-Null
    Save-JobIntakeJobRecord -RepoRoot $fxRoot -JobId 'JOB-RESIDENT-FF-OWNED' -Rec @{
        job_id = 'JOB-RESIDENT-FF-OWNED'
        lifecycle = 'AWAITING_PUBLICATION_DECISION'
        post_approval_report_rel = $ownReady
        post_approval_runner_done = $false
        changed_paths = @($ownDeliv, $ownReady)
        allow_paths = @($ownDeliv, $ownReady)
    }
    $ffOwnRun = Invoke-GitHubResidentDispatchSyncFastForward -RepoRoot $fxRoot
    $ownAfter = [IO.File]::ReadAllBytes($ownDelivFull)
    $ownReadyAfter = [IO.File]::ReadAllBytes($ownReadyFull)
    $ownSame = ($ownBefore.Length -eq $ownAfter.Length)
    if ($ownSame) {
        for ($oi = 0; $oi -lt $ownBefore.Length; $oi++) {
            if ($ownBefore[$oi] -ne $ownAfter[$oi]) { $ownSame = $false; break }
        }
    }
    $ownReadySame = ($ownReadyBefore.Length -eq $ownReadyAfter.Length)
    if ($ownReadySame) {
        for ($oi = 0; $oi -lt $ownReadyBefore.Length; $oi++) {
            if ($ownReadyBefore[$oi] -ne $ownReadyAfter[$oi]) { $ownReadySame = $false; break }
        }
    }
    $ownHead = (Invoke-FxGit $fxRoot @('rev-parse', 'HEAD')).Text.Trim()
    $ownRemoved = @($ffOwnRun.RemovedMaterialized) -contains $ownDeliv
    if ([bool]$ffOwnRun.Ok -and [bool]$ffOwnRun.Advanced -and [string]$ffOwnRun.Reason -eq 'ADVANCED' `
            -and $ownHead -eq $ffOwn.Tip -and $ownSame -and $ownReadySame -and -not $ownRemoved `
            -and [string]$ffOwnRun.Reason -ne 'FOREIGN_DIRT') {
        Write-Val 'VAL_FF_OWNED_READY=PASS'
    }
    else {
        Write-Val ("VAL_FF_OWNED_READY=FAIL ok={0} adv={1} reason={2} head={3} tip={4} same={5}/{6} removed={7}" -f `
                $ffOwnRun.Ok, $ffOwnRun.Advanced, $ffOwnRun.Reason, $ownHead, $ffOwn.Tip, $ownSame, $ownReadySame, $ownRemoved)
        $fail++
    }

    # VAL_FF_DIVERGED
    Clear-FxFfIdleState -Root $fxRoot
    $baseDiv = (Invoke-FxGit $fxRoot @('rev-parse', 'HEAD')).Text.Trim()
    $cDivA = Add-FxJobCommit -Root $fxRoot -JobId 'JOB-RESIDENT-FF-DIV-A' `
        -Allow 'docs/fixtures/resident/ff-div-a.md' -Msg 'ff div A'
    [void](Invoke-FxGit $fxRoot @('reset', '--hard', $baseDiv))
    $cDivB = Add-FxJobCommit -Root $fxRoot -JobId 'JOB-RESIDENT-FF-DIV-B' `
        -Allow 'docs/fixtures/resident/ff-div-b.md' -Msg 'ff div B'
    # HEAD at B; origin/main at A (diverged siblings)
    [void](Invoke-FxGit $fxRoot @('update-ref', 'refs/remotes/origin/main', $cDivA))
    $stDiv = ConvertTo-GitHubResidentDispatchHashtable (Read-GitHubResidentDispatchState -RepoRoot $fxRoot)
    $stDiv['last_seen_origin_sha'] = $cDivA
    $stDiv['tip_origin_sha'] = $cDivA
    Save-GitHubResidentDispatchState -RepoRoot $fxRoot -State $stDiv
    Clear-GitHubResidentDispatchSyncFfBlockageState -RepoRoot $fxRoot
    $capDiv = Join-Path (Get-GitHubResidentDispatchDir -RepoRoot $fxRoot) 'sync-ff-notice.capture.json'
    if (Test-Path $capDiv) { Remove-Item $capDiv -Force }
    $headDivBefore = (Invoke-FxGit $fxRoot @('rev-parse', 'HEAD')).Text.Trim()
    $ff5 = Invoke-GitHubResidentDispatchSyncFastForward -RepoRoot $fxRoot
    $headDivAfter = (Invoke-FxGit $fxRoot @('rev-parse', 'HEAD')).Text.Trim()
    if ([bool]$ff5.Ok -and -not [bool]$ff5.Advanced -and [string]$ff5.Reason -eq 'DIVERGED' `
            -and $headDivAfter -eq $headDivBefore -and (Test-Path -LiteralPath $capDiv)) {
        Write-Val 'VAL_FF_DIVERGED=PASS'
    }
    else {
        Write-Val ("VAL_FF_DIVERGED=FAIL ok={0} adv={1} reason={2} head={3}/{4} cap={5}" -f `
                $ff5.Ok, $ff5.Advanced, $ff5.Reason, $headDivBefore, $headDivAfter, (Test-Path $capDiv))
        $fail++
    }

    # VAL_FF_PARKED
    Clear-FxFfIdleState -Root $fxRoot
    $ffPark = Set-FxOriginAheadOfHead -Root $fxRoot -JobId 'JOB-RESIDENT-FF-PARK-001' `
        -Allow 'docs/fixtures/resident/ff-park.md' -Msg 'ff park tip'
    # Job file absent after reset --hard; plant parked queue row with tip blob hash.
    $qhPark = ConvertTo-GitHubResidentDispatchHashtable (Read-GitHubResidentDispatchQueue -RepoRoot $fxRoot)
    $itemsPark = New-Object System.Collections.Generic.List[object]
    foreach ($it in @($qhPark['items'])) { [void]$itemsPark.Add($it) }
    $parkHash = ''
    $blobPark = Get-GitHubResidentDispatchGitBlobBytes -RepoRoot $fxRoot `
        -Spec ($ffPark.Tip + ':jobs/inbox/JOB-RESIDENT-FF-PARK-001.md')
    if ([bool]$blobPark.Ok) {
        $parkHash = Get-GitHubResidentDispatchSha256HexFromBytes -Bytes ([byte[]]$blobPark.Bytes)
    }
    [void]$itemsPark.Add([pscustomobject]@{
            job_id             = 'JOB-RESIDENT-FF-PARK-001'
            content_sha256     = $parkHash
            status             = 'parked'
            enqueued_at        = (Get-Date).ToUniversalTime().ToString('o')
        })
    $qhPark['items'] = @($itemsPark.ToArray())
    Save-GitHubResidentDispatchQueue -RepoRoot $fxRoot -Queue $qhPark
    Clear-GitHubResidentDispatchSyncFfBlockageState -RepoRoot $fxRoot
    $capPark = Join-Path (Get-GitHubResidentDispatchDir -RepoRoot $fxRoot) 'sync-ff-notice.capture.json'
    if (Test-Path $capPark) { Remove-Item $capPark -Force }
    $ff6 = Invoke-GitHubResidentDispatchSyncFastForward -RepoRoot $fxRoot
    $headPark = (Invoke-FxGit $fxRoot @('rev-parse', 'HEAD')).Text.Trim()
    if ([bool]$ff6.Ok -and -not [bool]$ff6.Advanced -and [string]$ff6.Reason -eq 'PARKED_OR_IN_FLIGHT' `
            -and $headPark -eq $ffPark.Behind -and -not (Test-Path -LiteralPath $capPark)) {
        Write-Val 'VAL_FF_PARKED=PASS'
    }
    else {
        Write-Val ("VAL_FF_PARKED=FAIL ok={0} adv={1} reason={2} head={3} cap={4}" -f `
                $ff6.Ok, $ff6.Advanced, $ff6.Reason, $headPark, (Test-Path $capPark))
        $fail++
    }

    # VAL_FF_ALREADY_CURRENT
    Clear-FxFfIdleState -Root $fxRoot
    $curTip = (Invoke-FxGit $fxRoot @('rev-parse', 'HEAD')).Text.Trim()
    [void](Invoke-FxGit $fxRoot @('update-ref', 'refs/remotes/origin/main', $curTip))
    $stCur = ConvertTo-GitHubResidentDispatchHashtable (Read-GitHubResidentDispatchState -RepoRoot $fxRoot)
    $stCur['last_seen_origin_sha'] = $curTip
    $stCur['tip_origin_sha'] = $curTip
    Save-GitHubResidentDispatchState -RepoRoot $fxRoot -State $stCur
    $ff7 = Invoke-GitHubResidentDispatchSyncFastForward -RepoRoot $fxRoot
    $headCur = (Invoke-FxGit $fxRoot @('rev-parse', 'HEAD')).Text.Trim()
    if ([bool]$ff7.Ok -and -not [bool]$ff7.Advanced -and [string]$ff7.Reason -eq 'ALREADY_CURRENT' `
            -and $headCur -eq $curTip) {
        Write-Val 'VAL_FF_ALREADY_CURRENT=PASS'
    }
    else {
        Write-Val ("VAL_FF_ALREADY_CURRENT=FAIL ok={0} adv={1} reason={2} head={3}" -f `
                $ff7.Ok, $ff7.Advanced, $ff7.Reason, $headCur)
        $fail++
    }

    $script:GitHubResidentDispatchSyncFfNotifyDryRun = $false

    # --- DISPATCH-034: VAL_NOTIFY_TIMEOUT_FALLBACK ---
    $script:GitHubResidentDispatchLifecycleNotifyDryRun = $true
    Clear-FxExecGateSelection -Root $fxRoot
    $cFb = Add-FxJobCommit -Root $fxRoot -JobId 'JOB-RESIDENT-NOTIFY-FB-001' `
        -Allow 'docs/fixtures/resident/notify-fb.md' -Msg 'notify fallback'
    [void](Invoke-FxGit $fxRoot @('update-ref', 'refs/remotes/origin/main', $cFb))
    [void](Sync-GitHubResidentDispatchQueue -RepoRoot $fxRoot)
    $shaFb = [string](Get-LiveJobInboxSha256 -RepoRoot $fxRoot -JobId 'JOB-RESIDENT-NOTIFY-FB-001').Sha256
    $qFb = Read-GitHubResidentDispatchQueue -RepoRoot $fxRoot
    $qFb = Update-GitHubResidentDispatchQueueItemFields -Queue $qFb -JobId 'JOB-RESIDENT-NOTIFY-FB-001' `
        -ContentSha256 $shaFb -Set @{ status = 'selected' }
    Save-GitHubResidentDispatchQueue -RepoRoot $fxRoot -Queue $qFb
    $stFb = ConvertTo-GitHubResidentDispatchHashtable (Read-GitHubResidentDispatchState -RepoRoot $fxRoot)
    $stFb['selected_job_id'] = 'JOB-RESIDENT-NOTIFY-FB-001'
    $stFb['selected_content_sha256'] = $shaFb
    $stFb['selected_child_pid'] = 0
    $stFb['selected_terminal_observed_at'] = (Get-GitHubResidentDispatchUtcNow).AddSeconds(-30).ToString('o')
    $stFb['selected_terminal_lifecycle'] = 'FAILED'
    $stFb['status'] = 'SELECTED'
    Save-GitHubResidentDispatchState -RepoRoot $fxRoot -State $stFb
    Save-JobIntakeJobRecord -RepoRoot $fxRoot -JobId 'JOB-RESIDENT-NOTIFY-FB-001' -Rec ([ordered]@{
            schema_version     = 1
            job_id             = 'JOB-RESIDENT-NOTIFY-FB-001'
            content_sha256     = $shaFb
            lifecycle          = 'FAILED'
            request_id         = 'intake-notify-fb'
            attempt_id         = 'att-notify-fb'
            failed_notified    = $false
            completed_notified = $false
            agent_reason       = 'fixture_failed'
        })
    $obsFb = Observe-GitHubResidentDispatchSelected -RepoRoot $fxRoot -NotifyWaitTimeoutSec 2
    $capFb = Join-Path (Get-GitHubResidentDispatchDir -RepoRoot $fxRoot) `
        'notify-timeout-fallback-JOB-RESIDENT-NOTIFY-FB-001.capture.json'
    $qFb2 = Find-GitHubResidentDispatchQueueItem -Queue (Read-GitHubResidentDispatchQueue -RepoRoot $fxRoot) `
        -JobId 'JOB-RESIDENT-NOTIFY-FB-001' -ContentSha256 $shaFb
    $brFb = ''
    if ($null -ne $qFb2 -and $null -ne $qFb2.PSObject.Properties['block_reason']) {
        $brFb = [string]$qFb2.block_reason
    }
    if ([string]$obsFb.Reason -eq 'NOTIFY_TIMEOUT_AFTER_TERMINAL' `
            -and $brFb -eq 'NOTIFY_TIMEOUT_AFTER_TERMINAL' `
            -and (Test-Path -LiteralPath $capFb)) {
        Write-Val 'VAL_NOTIFY_TIMEOUT_FALLBACK=PASS'
    }
    else {
        Write-Val ("VAL_NOTIFY_TIMEOUT_FALLBACK=FAIL obs={0} br={1} cap={2}" -f `
                $obsFb.Reason, $brFb, (Test-Path -LiteralPath $capFb))
        $fail++
    }

    # --- DISPATCH-034: VAL_GATE_EDITOR_WAIT / NONEDITOR / UNCONFIGURED ---
    $script:GitHubResidentDispatchExecGateAutoApprove = $false
    $script:GitHubResidentDispatchExecGateReceiveDisabled = $true
    $script:GitHubResidentDispatchLifecycleNotifyDryRun = $true
    $notifyCountEditor = 0
    $script:GitHubResidentDispatchExecGateNotifyInvoker = {
        param($RepoRoot, $JobId, $ContentSha256, $PaperText)
        $script:D034EditorGateNotifyCount++
        return [pscustomobject]@{
            Ok = $true; Reason = 'APPROVAL_NOTIFY_DRY_RUN'; Output = 'APPROVAL_NOTIFY=DRY_RUN'
        }
    }
    $script:D034EditorGateNotifyCount = 0
    $paperEditor = @"
---
job_id: JOB-UE-EDITOR-GATE-WAIT-001
target_agent: gamma
type: full_e2e_validation
allow_paths:
  - docs/fixtures/resident/editor-wait.md
---
# editor wait fixture
"@
    $shaEditor = ('b' * 64)
    # Wait: probe down
    $script:GitHubResidentDispatchEditorProbeInvoker = {
        param($RepoRoot)
        return [pscustomobject]@{ Ok = $false; Unconfigured = $false; Reason = 'PROBE_DOWN'; StatusCode = 0; Url = 'http://127.0.0.1:9/mcp' }
    }
    Clear-GitHubResidentDispatchEditorWaitState -RepoRoot $fxRoot
    $gWait1 = Invoke-GitHubResidentDispatchExecutionGate -RepoRoot $fxRoot `
        -JobId 'JOB-UE-EDITOR-GATE-WAIT-001' -ContentSha256 $shaEditor -PaperText $paperEditor
    $capWait = Join-Path (Get-GitHubResidentDispatchDir -RepoRoot $fxRoot) `
        'exec-gate-editor-wait-JOB-UE-EDITOR-GATE-WAIT-001.capture.json'
    $waitNotify1 = [int]$script:D034EditorGateNotifyCount
    # Second call same episode: still hold, no duplicate notice fingerprint skip is OK; approval still not sent
    $gWait2 = Invoke-GitHubResidentDispatchExecutionGate -RepoRoot $fxRoot `
        -JobId 'JOB-UE-EDITOR-GATE-WAIT-001' -ContentSha256 $shaEditor -PaperText $paperEditor
    $waitNotify2 = [int]$script:D034EditorGateNotifyCount
    # Probe up → request sent, wait cleared
    $script:GitHubResidentDispatchEditorProbeInvoker = {
        param($RepoRoot)
        return [pscustomobject]@{ Ok = $true; Unconfigured = $false; Reason = 'HTTP_200'; StatusCode = 200; Url = 'http://127.0.0.1:9/mcp' }
    }
    $gWait3 = Invoke-GitHubResidentDispatchExecutionGate -RepoRoot $fxRoot `
        -JobId 'JOB-UE-EDITOR-GATE-WAIT-001' -ContentSha256 $shaEditor -PaperText $paperEditor
    $waitNotify3 = [int]$script:D034EditorGateNotifyCount
    $waitCleared = -not (Test-Path -LiteralPath (Get-GitHubResidentDispatchEditorWaitPath -RepoRoot $fxRoot))
    if ([string]$gWait1.Reason -eq 'EXEC_GATE_WAITING_EDITOR' -and -not [bool]$gWait1.Launch `
            -and $waitNotify1 -eq 0 -and (Test-Path -LiteralPath $capWait) `
            -and [string]$gWait2.Reason -eq 'EXEC_GATE_WAITING_EDITOR' -and $waitNotify2 -eq 0 `
            -and $waitNotify3 -eq 1 -and $waitCleared `
            -and (-not [bool]$gWait3.Launch -or [string]$gWait3.Reason -match 'AWAITING|NOTIFIED|APPROVAL')) {
        # After notify, gate awaits approval (Launch false) — that is "request sent as today"
        Write-Val 'VAL_GATE_EDITOR_WAIT=PASS'
    }
    else {
        Write-Val ("VAL_GATE_EDITOR_WAIT=FAIL r1={0} n1={1} cap={2} r2={3} n2={4} n3={5} cleared={6} r3={7}" -f `
                $gWait1.Reason, $waitNotify1, (Test-Path -LiteralPath $capWait), `
                $gWait2.Reason, $waitNotify2, $waitNotify3, $waitCleared, $gWait3.Reason)
        $fail++
    }

    # NONEDITOR: probe would fail but non-editor proceeds
    $script:D034EditorGateNotifyCount = 0
    $script:GitHubResidentDispatchEditorProbeInvoker = {
        param($RepoRoot)
        return [pscustomobject]@{ Ok = $false; Unconfigured = $false; Reason = 'PROBE_DOWN'; StatusCode = 0; Url = '' }
    }
    $paperNon = $paperEditor -replace 'JOB-UE-EDITOR-GATE-WAIT-001', 'JOB-RESIDENT-GATE-NONEDIT-001'
    $gNon = Invoke-GitHubResidentDispatchExecutionGate -RepoRoot $fxRoot `
        -JobId 'JOB-RESIDENT-GATE-NONEDIT-001' -ContentSha256 ('c' * 64) -PaperText $paperNon
    if ([int]$script:D034EditorGateNotifyCount -eq 1 -and [string]$gNon.Reason -ne 'EXEC_GATE_WAITING_EDITOR') {
        Write-Val 'VAL_GATE_EDITOR_NONEDITOR=PASS'
    }
    else {
        Write-Val ("VAL_GATE_EDITOR_NONEDITOR=FAIL n={0} reason={1}" -f `
                $script:D034EditorGateNotifyCount, $gNon.Reason)
        $fail++
    }

    # UNCONFIGURED: mcp.json missing → proceed + log line
    $script:GitHubResidentDispatchEditorProbeInvoker = $null
    $script:GitHubResidentDispatchEditorProbeUrlOverride = ''
    $cursorDir = Join-Path $fxRoot '.cursor'
    $mcpPath = Join-Path $cursorDir 'mcp.json'
    $mcpBak = $null
    if (Test-Path -LiteralPath $mcpPath) {
        $mcpBak = Join-Path $fxRoot 'mcp.json.d034bak'
        Copy-Item -LiteralPath $mcpPath -Destination $mcpBak -Force
        Remove-Item -LiteralPath $mcpPath -Force
    }
    $script:D034EditorGateNotifyCount = 0
    $logBefore = Join-Path (Get-GitHubResidentDispatchDir -RepoRoot $fxRoot) 'logs\resident-dispatch.log'
    $logLenBefore = 0
    if (Test-Path -LiteralPath $logBefore) { $logLenBefore = (Get-Item -LiteralPath $logBefore).Length }
    $gUnc = Invoke-GitHubResidentDispatchExecutionGate -RepoRoot $fxRoot `
        -JobId 'JOB-UE-EDITOR-GATE-UNC-001' -ContentSha256 ('d' * 64) `
        -PaperText ($paperEditor -replace 'JOB-UE-EDITOR-GATE-WAIT-001', 'JOB-UE-EDITOR-GATE-UNC-001')
    $uncLog = ''
    if (Test-Path -LiteralPath $logBefore) {
        $uncLog = Get-Content -LiteralPath $logBefore -Raw -Encoding UTF8
        if ($uncLog.Length -gt $logLenBefore) { $uncLog = $uncLog.Substring($logLenBefore) }
    }
    if ([int]$script:D034EditorGateNotifyCount -eq 1 `
            -and [string]$gUnc.Reason -ne 'EXEC_GATE_WAITING_EDITOR' `
            -and $uncLog -match 'EXEC_GATE_EDITOR_PROBE_UNCONFIGURED') {
        Write-Val 'VAL_GATE_EDITOR_UNCONFIGURED=PASS'
    }
    else {
        Write-Val ("VAL_GATE_EDITOR_UNCONFIGURED=FAIL n={0} reason={1} logMatch={2}" -f `
                $script:D034EditorGateNotifyCount, $gUnc.Reason, ($uncLog -match 'EXEC_GATE_EDITOR_PROBE_UNCONFIGURED'))
        $fail++
    }
    if ($null -ne $mcpBak -and (Test-Path -LiteralPath $mcpBak)) {
        New-Item -ItemType Directory -Force -Path $cursorDir | Out-Null
        Copy-Item -LiteralPath $mcpBak -Destination $mcpPath -Force
        Remove-Item -LiteralPath $mcpBak -Force -ErrorAction SilentlyContinue
    }
    $script:GitHubResidentDispatchEditorProbeInvoker = $null
    $script:GitHubResidentDispatchExecGateNotifyInvoker = $null

    # --- DISPATCH-034: VAL_CHILD_LOG_ROTATION ---
    $rotJob = 'JOB-RESIDENT-LOG-ROT-001'
    $dispatchDir = Get-GitHubResidentDispatchDir -RepoRoot $fxRoot
    $curOut = Join-Path $dispatchDir ('child-host-{0}.stdout.log' -f $rotJob)
    $curErr = Join-Path $dispatchDir ('child-host-{0}.stderr.log' -f $rotJob)
    Set-Content -LiteralPath $curOut -Value 'gen0-stdout' -Encoding UTF8
    Set-Content -LiteralPath $curErr -Value 'gen0-stderr' -Encoding UTF8
    # Seed 5 older archives per stream so rotation keeps newest 5 (including the new one = drop oldest)
    for ($i = 1; $i -le 5; $i++) {
        $oldStamp = ('2020010{0}-000000' -f $i)
        Set-Content -LiteralPath (Join-Path $dispatchDir ('child-host-{0}.{1}.stdout.log' -f $rotJob, $oldStamp)) `
            -Value ('old-out-' + $i) -Encoding UTF8
        Set-Content -LiteralPath (Join-Path $dispatchDir ('child-host-{0}.{1}.stderr.log' -f $rotJob, $oldStamp)) `
            -Value ('old-err-' + $i) -Encoding UTF8
    }
    $rOut = Invoke-GitHubResidentDispatchRotateChildHostLog -RepoRoot $fxRoot -JobId $rotJob `
        -Stream 'stdout' -CurrentPath $curOut
    $rErr = Invoke-GitHubResidentDispatchRotateChildHostLog -RepoRoot $fxRoot -JobId $rotJob `
        -Stream 'stderr' -CurrentPath $curErr
    # Fresh current generation (as Start-Process would create)
    Set-Content -LiteralPath $curOut -Value 'gen1-stdout' -Encoding UTF8
    Set-Content -LiteralPath $curErr -Value 'gen1-stderr' -Encoding UTF8
    $archOut = @(Get-ChildItem -LiteralPath $dispatchDir -Filter ('child-host-{0}.*.stdout.log' -f $rotJob) -File |
            Where-Object { $_.Name -ne ('child-host-{0}.stdout.log' -f $rotJob) })
    $archErr = @(Get-ChildItem -LiteralPath $dispatchDir -Filter ('child-host-{0}.*.stderr.log' -f $rotJob) -File |
            Where-Object { $_.Name -ne ('child-host-{0}.stderr.log' -f $rotJob) })
    $curOutText = Get-Content -LiteralPath $curOut -Raw
    $archivedHasGen0 = $false
    if ([bool]$rOut.Archived -and -not [string]::IsNullOrWhiteSpace([string]$rOut.ArchivePath) `
            -and (Test-Path -LiteralPath ([string]$rOut.ArchivePath))) {
        $archText = Get-Content -LiteralPath ([string]$rOut.ArchivePath) -Raw
        if ($archText -match 'gen0-stdout') { $archivedHasGen0 = $true }
    }
    if (-not $archivedHasGen0) {
        foreach ($a in $archOut) {
            if ((Get-Content -LiteralPath $a.FullName -Raw) -match 'gen0-stdout') { $archivedHasGen0 = $true; break }
        }
    }
    if ([bool]$rOut.Archived -and [bool]$rErr.Archived -and $archivedHasGen0 `
            -and $curOutText -match 'gen1-stdout' `
            -and $archOut.Count -le 5 -and $archErr.Count -le 5 `
            -and $archOut.Count -ge 5 -and $archErr.Count -ge 5) {
        Write-Val 'VAL_CHILD_LOG_ROTATION=PASS'
    }
    else {
        Write-Val ("VAL_CHILD_LOG_ROTATION=FAIL outA={0} errA={1} archOut={2} archErr={3} gen0={4} cur={5} ap={6}" -f `
                $rOut.Archived, $rErr.Archived, $archOut.Count, $archErr.Count, $archivedHasGen0, `
                $curOutText.Trim(), [string]$rOut.ArchivePath)
        $fail++
    }

    # --- DISPATCH-035: Confirm writes dedicated ack record (and converges on ALREADY_ACKED) ---
    $script:GitHubResidentDispatchLifecycleNotifyDryRun = $true
    $env:RESIDENT_DISPATCH_LIFECYCLE_NOTIFY_DRY_RUN = '1'
    $jidAckFile = 'JOB-DISPATCH-VAL-DEDUPE-ACK-FILE-001'
    $shaAckFile = ('a' * 64)
    $qPathAck = Get-GitHubResidentDispatchQueuePath -RepoRoot $tmpRoot
    $ackFilePath = Get-GitHubResidentDispatchExecGateAckRecordPath -RepoRoot $tmpRoot -JobId $jidAckFile
    $utf8Ack = New-Object System.Text.UTF8Encoding $false
    [System.IO.File]::WriteAllText($qPathAck, (([ordered]@{
                    schema_version = 1
                    updated_at     = '2026-11-19T00:00:00Z'
                    items          = @(
                        [ordered]@{
                            job_id         = $jidAckFile
                            content_sha256 = $shaAckFile
                            status         = 'queued'
                        }
                    )
                } | ConvertTo-Json -Depth 6) + "`n"), $utf8Ack)
    if (Test-Path -LiteralPath $ackFilePath) { Remove-Item -LiteralPath $ackFilePath -Force }
    $ack1 = Confirm-GitHubResidentDispatchExecutionGateApproveAck -RepoRoot $tmpRoot `
        -JobId $jidAckFile -ContentSha256 $shaAckFile
    $rec1Ok = $false
    if (Test-Path -LiteralPath $ackFilePath) {
        $rec1 = Get-Content -LiteralPath $ackFilePath -Raw | ConvertFrom-Json
        $rec1Ok = ([string]$rec1.job_id -ceq $jidAckFile `
                -and ([string]$rec1.content_sha256).ToLowerInvariant() -eq $shaAckFile `
                -and [string]$rec1.exec_gate_ack -eq 'APPROVED_ACKED')
    }
    # Wipe record; queue still APPROVED_ACKED → ALREADY_ACKED path must rewrite record.
    if (Test-Path -LiteralPath $ackFilePath) { Remove-Item -LiteralPath $ackFilePath -Force }
    $ack2 = Confirm-GitHubResidentDispatchExecutionGateApproveAck -RepoRoot $tmpRoot `
        -JobId $jidAckFile -ContentSha256 $shaAckFile
    $rec2Ok = Test-Path -LiteralPath $ackFilePath
    if ([bool]$ack1.Ok -and [string]$ack1.Reason -eq 'ACKED' -and $rec1Ok `
            -and [bool]$ack2.Ok -and [string]$ack2.Reason -eq 'ALREADY_ACKED' -and $rec2Ok) {
        Write-Val 'VAL_DEDUPE_ACK_FILE=PASS'
    }
    else {
        Write-Val ("VAL_DEDUPE_ACK_FILE=FAIL a1={0}/{1} rec1={2} a2={3}/{4} rec2={5}" -f `
                [bool]$ack1.Ok, [string]$ack1.Reason, $rec1Ok, [bool]$ack2.Ok, [string]$ack2.Reason, $rec2Ok)
        $fail++
    }
    Remove-Item Env:RESIDENT_DISPATCH_LIFECYCLE_NOTIFY_DRY_RUN -ErrorAction SilentlyContinue
    $script:GitHubResidentDispatchLifecycleNotifyDryRun = $false

    # DISPATCH-072: still-running heartbeat due decision. Pure function of
    # (execution start, last heartbeat attempt, now, job state).
    $hbNow = [datetime]::Parse('2026-12-10T12:00:00.0000000Z', $null, [Globalization.DateTimeStyles]::AdjustToUniversal)
    $start29 = $hbNow.AddMinutes(-29).ToString('o')
    $start30 = $hbNow.AddMinutes(-30).ToString('o')
    $startLong = $hbNow.AddMinutes(-90).ToString('o')
    $last29 = $hbNow.AddMinutes(-29).ToString('o')

    $dueA = Test-GitHubResidentDispatchStillRunningHeartbeatDue -ExecutionStartedAt $start29 `
        -LastHeartbeatAttemptAt '' -NowUtc $hbNow -JobState 'executing'
    if (-not [bool]$dueA.Due) {
        Write-Val 'VAL_STILL_RUNNING_NOT_DUE_29=PASS'
    }
    else {
        Write-Val 'VAL_STILL_RUNNING_NOT_DUE_29=FAIL'
        $fail++
    }

    $dueB = Test-GitHubResidentDispatchStillRunningHeartbeatDue -ExecutionStartedAt $start30 `
        -LastHeartbeatAttemptAt '' -NowUtc $hbNow -JobState 'executing'
    if ([bool]$dueB.Due -and [string]$dueB.ElapsedText -eq '30m') {
        Write-Val 'VAL_STILL_RUNNING_DUE_30=PASS'
    }
    else {
        Write-Val ("VAL_STILL_RUNNING_DUE_30=FAIL due={0} elapsed={1}" -f [bool]$dueB.Due, [string]$dueB.ElapsedText)
        $fail++
    }

    $dueC = Test-GitHubResidentDispatchStillRunningHeartbeatDue -ExecutionStartedAt $startLong `
        -LastHeartbeatAttemptAt $last29 -NowUtc $hbNow -JobState 'executing'
    if (-not [bool]$dueC.Due) {
        Write-Val 'VAL_STILL_RUNNING_HEARTBEAT_29=PASS'
    }
    else {
        Write-Val 'VAL_STILL_RUNNING_HEARTBEAT_29=FAIL'
        $fail++
    }

    $dueTerm = Test-GitHubResidentDispatchStillRunningHeartbeatDue -ExecutionStartedAt $start30 `
        -LastHeartbeatAttemptAt '' -NowUtc $hbNow -JobState 'terminal'
    $dueQueued = Test-GitHubResidentDispatchStillRunningHeartbeatDue -ExecutionStartedAt $start30 `
        -LastHeartbeatAttemptAt '' -NowUtc $hbNow -JobState 'queued'
    if (-not [bool]$dueTerm.Due -and -not [bool]$dueQueued.Due) {
        Write-Val 'VAL_STILL_RUNNING_TERMINAL_NOT_DUE=PASS'
    }
    else {
        Write-Val 'VAL_STILL_RUNNING_TERMINAL_NOT_DUE=FAIL'
        $fail++
    }

    $hbDir = Join-Path $tmpRoot 'still-running-reread'
    $prevStateDir = [string]$script:GitHubResidentDispatchStateDirOverride
    $script:GitHubResidentDispatchStateDirOverride = $hbDir
    $shaE = ('e' * 64)
    $qE = [pscustomobject]@{
        schema_version = 1
        items          = @([pscustomobject]@{
                job_id                             = 'job-still-running-e'
                content_sha256                     = $shaE
                status                             = 'selected'
                execution_attempt_started_at       = $start30
                still_running_heartbeat_attempt_at = ''
            })
    }
    Save-GitHubResidentDispatchQueue -RepoRoot $tmpRoot -Queue $qE
    $qBack = Read-GitHubResidentDispatchQueue -RepoRoot $tmpRoot
    $itemE = Find-GitHubResidentDispatchQueueItem -Queue $qBack -JobId 'job-still-running-e' -ContentSha256 $shaE
    $startedE = [string](Get-GitHubResidentDispatchProp $itemE 'execution_attempt_started_at' '')
    $lastE = [string](Get-GitHubResidentDispatchProp $itemE 'still_running_heartbeat_attempt_at' '')
    $dueE = Test-GitHubResidentDispatchStillRunningHeartbeatDue -ExecutionStartedAt $startedE `
        -LastHeartbeatAttemptAt $lastE -NowUtc $hbNow -JobState 'executing'
    $dueDirect = Test-GitHubResidentDispatchStillRunningHeartbeatDue -ExecutionStartedAt $start30 `
        -LastHeartbeatAttemptAt '' -NowUtc $hbNow -JobState 'executing'
    if ([bool]$dueE.Due -and [bool]$dueDirect.Due -and [string]$dueE.Reason -eq [string]$dueDirect.Reason) {
        Write-Val 'VAL_STILL_RUNNING_RESTART_REREAD=PASS'
    }
    else {
        Write-Val ("VAL_STILL_RUNNING_RESTART_REREAD=FAIL due={0} direct={1} reason={2}" -f [bool]$dueE.Due, [bool]$dueDirect.Due, [string]$dueE.Reason)
        $fail++
    }
    $script:GitHubResidentDispatchStateDirOverride = $prevStateDir

    # DISPATCH-073 (f)(g): a stale selection snapshot must not discard the ack clock,
    # and the preserved start is due at 30 minutes while the job is executing.
    $hbDirF = Join-Path $tmpRoot 'still-running-selection-save'
    $prevStateDirF = [string]$script:GitHubResidentDispatchStateDirOverride
    $script:GitHubResidentDispatchStateDirOverride = $hbDirF
    $shaF = ('f' * 64)
    $jobF = 'job-still-running-f'
    $ackedAtF = '2026-12-10T11:30:00.0000000Z'
    $staleF = [pscustomobject]@{
        schema_version = 1
        items          = @([pscustomobject]@{
                job_id         = $jobF
                content_sha256 = $shaF
                status         = 'queued'
            })
    }
    Save-GitHubResidentDispatchQueue -RepoRoot $tmpRoot -Queue $staleF
    $qAckF = Update-GitHubResidentDispatchQueueItemFields -Queue (Read-GitHubResidentDispatchQueue -RepoRoot $tmpRoot) `
        -JobId $jobF -ContentSha256 $shaF -Set @{
        exec_gate_ack                      = 'APPROVED_ACKED'
        exec_gate_status                   = 'EXECUTION_APPROVED'
        exec_gate_acked_at                 = $ackedAtF
        execution_attempt_started_at       = $ackedAtF
        still_running_heartbeat_attempt_at = ''
    }
    Save-GitHubResidentDispatchQueue -RepoRoot $tmpRoot -Queue $qAckF
    [void](Save-GitHubResidentDispatchSelectedQueueStatus -RepoRoot $tmpRoot -JobId $jobF -ContentSha256 $shaF)
    $itemF = Find-GitHubResidentDispatchQueueItem -Queue (Read-GitHubResidentDispatchQueue -RepoRoot $tmpRoot) `
        -JobId $jobF -ContentSha256 $shaF
    $startedF = [string](Get-GitHubResidentDispatchProp $itemF 'execution_attempt_started_at' '')
    $lastF = [string](Get-GitHubResidentDispatchProp $itemF 'still_running_heartbeat_attempt_at' '')
    $ackF = [string](Get-GitHubResidentDispatchProp $itemF 'exec_gate_ack' '')
    $ackStatusF = [string](Get-GitHubResidentDispatchProp $itemF 'exec_gate_status' '')
    $ackAtF = [string](Get-GitHubResidentDispatchProp $itemF 'exec_gate_acked_at' '')
    $statusF = [string](Get-GitHubResidentDispatchProp $itemF 'status' '')
    if ($startedF -eq $ackedAtF -and $lastF -eq '' -and $statusF -eq 'selected' `
            -and $ackF -eq 'APPROVED_ACKED' -and $ackStatusF -eq 'EXECUTION_APPROVED' -and $ackAtF -eq $ackedAtF) {
        Write-Val 'VAL_STILL_RUNNING_SELECTION_SAVE_KEEPS_CLOCK=PASS'
    }
    else {
        Write-Val ("VAL_STILL_RUNNING_SELECTION_SAVE_KEEPS_CLOCK=FAIL started={0} last={1} status={2} ack={3}" -f $startedF, $lastF, $statusF, $ackF)
        $fail++
    }
    $nowF = [datetime]::Parse($ackedAtF, $null, [Globalization.DateTimeStyles]::AdjustToUniversal).AddMinutes(30)
    $dueF = Test-GitHubResidentDispatchStillRunningHeartbeatDue -ExecutionStartedAt $startedF `
        -LastHeartbeatAttemptAt $lastF -NowUtc $nowF -JobState 'executing'
    if ([bool]$dueF.Due -and [string]$dueF.Reason -eq 'DUE') {
        Write-Val 'VAL_STILL_RUNNING_PRESERVED_START_DUE_30=PASS'
    }
    else {
        Write-Val ("VAL_STILL_RUNNING_PRESERVED_START_DUE_30=FAIL due={0} reason={1}" -f [bool]$dueF.Due, [string]$dueF.Reason)
        $fail++
    }
    $script:GitHubResidentDispatchStateDirOverride = $prevStateDirF

    Remove-Item Env:RESIDENT_DISPATCH_TRUST_OVERRIDE -ErrorAction SilentlyContinue
    Remove-Item Env:PIPELINE_REPO_BINDING_PATH -ErrorAction SilentlyContinue
    Clear-PipelineRepoBindingCache

    Remove-Item Env:RESIDENT_DISPATCH_SKIP_FETCH -ErrorAction SilentlyContinue
    Remove-Item Env:RESIDENT_DISPATCH_HOST_SCRIPT -ErrorAction SilentlyContinue
    Remove-Item Env:RESIDENT_DISPATCH_TRUST_OVERRIDE -ErrorAction SilentlyContinue
    Remove-Item Env:RESIDENT_DISPATCH_STATE_DIR -ErrorAction SilentlyContinue
    Remove-Item Env:RESIDENT_DISPATCH_ORIGIN_REF -ErrorAction SilentlyContinue

    $script:GitHubResidentDispatchNotifyWaitTimeoutSec = 900
    $script:GitHubResidentDispatchExecGateAutoApprove = $false
    $script:GitHubResidentDispatchEditorProbeInvoker = $null
    $script:GitHubResidentDispatchEditorProbeUrlOverride = ''
}
finally {
    $script:GitHubResidentDispatchSkipFetch = $false
    $script:GitHubResidentDispatchHostScriptOverride = ''
    $script:GitHubResidentDispatchTrustOverride = $null
    $script:GitHubResidentDispatchStateDirOverride = ''
    Remove-Item Env:RESIDENT_STUB_HOST_BEHAVIOR -ErrorAction SilentlyContinue
    Remove-Item Env:RESIDENT_VAL_COMMON_ROOT -ErrorAction SilentlyContinue
    try {
        if (Test-Path -LiteralPath $tmpRoot) {
            # Best-effort cleanup; hang children should be gone.
            Remove-Item -LiteralPath $tmpRoot -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
    catch { }
}

Write-Val ("GITHUB_RESIDENT_DISPATCH_VALIDATION_RESULT fail={0}" -f $fail)
if ($fail -gt 0) { exit 1 }
exit 0
