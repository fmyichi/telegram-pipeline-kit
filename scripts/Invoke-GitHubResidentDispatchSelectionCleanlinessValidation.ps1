<#
.SYNOPSIS
  Fixture validation for DISPATCH-011 selection-time workspace-cleanliness gate.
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

function New-JobMarkdown {
    param(
        [string]$JobId,
        [string]$Allow = 'docs/fixtures/resident/clean.md',
        [string]$BodyExtra = ''
    )
    $fm = @(
        '---'
        "job_id: $JobId"
        'created_at: 2026-11-17'
        'created_by: alpha'
        'target_agent: gamma'
        'type: full_e2e_validation'
        "intake_allow_paths: $Allow"
        'intake_preferred_adapter: cursor_cli_v1'
        '---'
        ''
        "# $JobId"
        $BodyExtra
    ) -join "`n"
    return $fm
}

function New-CleanFixtureRepo {
    param([string]$Parent)
    $root = Join-Path $Parent 'fx-repo'
    New-Item -ItemType Directory -Force -Path (Join-Path $root 'jobs\inbox') | Out-Null
    New-Item -ItemType Directory -Force -Path (Join-Path $root 'docs\fixtures\resident') | Out-Null
    [void](Invoke-FxGit $root @('init'))
    [void](Invoke-FxGit $root @('config', 'user.email', 'resident-val@example.invalid'))
    [void](Invoke-FxGit $root @('config', 'user.name', 'Resident Val'))
    [void](Invoke-FxGit $root @('config', 'core.autocrlf', 'false'))
    Set-Content -LiteralPath (Join-Path $root 'README.md') -Value "resident-clean-fx`n" -Encoding UTF8
    $hist = New-JobMarkdown -JobId 'JOB-RESIDENT-CLEAN-HIST' -Allow 'docs/fixtures/resident/hist.md'
    if (-not $hist.EndsWith("`n")) { $hist += "`n" }
    $utf8 = New-Object System.Text.UTF8Encoding $false
    [IO.File]::WriteAllBytes((Join-Path $root 'jobs\inbox\JOB-RESIDENT-CLEAN-HIST.md'), $utf8.GetBytes($hist))
    [void](Invoke-FxGit $root @('add', '--', 'README.md', 'jobs/inbox/JOB-RESIDENT-CLEAN-HIST.md'))
    [void](Invoke-FxGit $root @('commit', '-m', 'baseline'))
    [void](Invoke-FxGit $root @('branch', '-M', 'main'))
    $c0 = (Invoke-FxGit $root @('rev-parse', 'HEAD')).Text.Trim()
    return [pscustomobject]@{ Root = $root; BaselineCommit = $c0 }
}

function Add-FxJobCommit {
    param([string]$Root, [string]$JobId, [string]$Allow, [string]$Msg)
    $md = New-JobMarkdown -JobId $JobId -Allow $Allow -BodyExtra ("marker=$JobId")
    if (-not $md.EndsWith("`n")) { $md += "`n" }
    $path = Join-Path $Root ('jobs\inbox\' + $JobId + '.md')
    $utf8 = New-Object System.Text.UTF8Encoding $false
    [IO.File]::WriteAllBytes($path, $utf8.GetBytes($md))
    [void](Invoke-FxGit $Root @('add', '--', ('jobs/inbox/' + $JobId + '.md')))
    [void](Invoke-FxGit $Root @('commit', '-m', $Msg))
    return (Invoke-FxGit $Root @('rev-parse', 'HEAD')).Text.Trim()
}

function New-StubHostScript {
    param([string]$Path)
    $body = @'
param(
  [string]$RepoRoot = "",
  [string]$SingleJobId = "",
  [string]$ExpectedLiveContentHash = ""
)
Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"
$intakeDir = Join-Path $RepoRoot ".pipeline-local\job-intake\jobs"
New-Item -ItemType Directory -Force -Path $intakeDir | Out-Null
$recPath = Join-Path $intakeDir ($SingleJobId + ".json")
$rec = [ordered]@{
  schema_version = 1
  job_id = $SingleJobId
  content_sha256 = $ExpectedLiveContentHash.ToLowerInvariant()
  lifecycle = "COMPLETED"
  intake_status = "ENQUEUED"
  request_id = ("intake-stub-" + [guid]::NewGuid().ToString("n").Substring(0,8))
  attempt_id = ("att-stub-" + [guid]::NewGuid().ToString("n").Substring(0,8))
  started_notified = $true
  failed_notified = $false
  completed_notified = $true
  agent_status = "SUCCEEDED"
  validation_status = "PASSED"
}
$utf8 = New-Object System.Text.UTF8Encoding $false
[IO.File]::WriteAllText($recPath, (($rec | ConvertTo-Json -Depth 6) + "`n"), $utf8)
Start-Sleep -Milliseconds 200
exit 0
'@
    if (-not $body.EndsWith("`n")) { $body += "`n" }
    $utf8 = New-Object System.Text.UTF8Encoding $false
    [IO.File]::WriteAllBytes($Path, $utf8.GetBytes($body))
}

function Get-QueuedHash([string]$Root, [string]$JobId) {
    $q = Read-GitHubResidentDispatchQueue -RepoRoot $Root
    foreach ($it in @($q.items)) {
        if ([string]$it.job_id -eq $JobId -and [string]$it.status -eq 'queued') {
            return [string]$it.content_sha256
        }
    }
    return ''
}

$fail = 0
$main = Get-MainRepo -Hint $RepoRoot
Write-Val 'GITHUB_RESIDENT_DISPATCH_SELECTION_CLEANLINESS_VALIDATION=START'
Write-Val ("MAIN_REPO={0}" -f $main)

$tmpRoot = Join-Path $env:TEMP ('resident-select-clean-val-' + [guid]::NewGuid().ToString('n').Substring(0, 8))
New-Item -ItemType Directory -Force -Path $tmpRoot | Out-Null

try {
    $fx = New-CleanFixtureRepo -Parent $tmpRoot
    $fxRoot = $fx.Root
    [void](Invoke-FxGit $fxRoot @('remote', 'add', 'origin', 'https://github.com/example/kit-repo.git'))
    [void](Invoke-FxGit $fxRoot @('update-ref', 'refs/remotes/origin/main', $fx.BaselineCommit))

    $stub = Join-Path $tmpRoot 'Stub-SingleJobHost.ps1'
    New-StubHostScript -Path $stub

    $script:GitHubResidentDispatchSkipFetch = $true
    $script:GitHubResidentDispatchOriginRef = 'origin/main'
    $script:GitHubResidentDispatchHostScriptOverride = $stub
    $script:GitHubResidentDispatchTrustOverride = $true
    $script:GitHubResidentDispatchStateDirOverride = (Join-Path $tmpRoot 'resident-state')
    $script:GitHubResidentDispatchSelectionNotifyDryRun = $true
    $env:RESIDENT_DISPATCH_SELECTION_NOTIFY_DRY_RUN = '1'
    $script:GitHubResidentDispatchExecGateAutoApprove = $true
    $script:GitHubResidentDispatchExecGateReceiveDisabled = $true
    $script:GitHubResidentDispatchExecGateNotifyDryRun = $true

    $act = Initialize-GitHubResidentDispatchActivation -RepoRoot $fxRoot
    Write-Val ("ACTIVATION ok={0} reason={1}" -f $act.Ok, $act.Reason)

    # --- VAL_SELECT_CLEAN_PASSES ---
    $c1 = Add-FxJobCommit -Root $fxRoot -JobId 'JOB-RESIDENT-CLEAN-001' -Allow 'docs/fixtures/resident/clean.md' -Msg 'add clean'
    [void](Invoke-FxGit $fxRoot @('update-ref', 'refs/remotes/origin/main', $c1))
    [void](Sync-GitHubResidentDispatchQueue -RepoRoot $fxRoot)
    $sel1 = Select-GitHubResidentDispatchNextJob -RepoRoot $fxRoot
    if ([bool]$sel1.Ok -and [bool]$sel1.Selected -and [string]$sel1.Reason -eq 'SELECTED') {
        Write-Val 'VAL_SELECT_CLEAN_PASSES=PASS'
    }
    else {
        Write-Val ("VAL_SELECT_CLEAN_PASSES=FAIL ok={0} selected={1} reason={2}" -f $sel1.Ok, $sel1.Selected, $sel1.Reason)
        $fail++
    }
    # Finish selection so queue is free for later cases.
    $deadline = [datetime]::UtcNow.AddSeconds(15)
    while ([datetime]::UtcNow -lt $deadline) {
        $obs = Observe-GitHubResidentDispatchSelected -RepoRoot $fxRoot
        if ([bool]$obs.Terminal) { break }
        Start-Sleep -Milliseconds 200
    }
    $stClear = ConvertTo-GitHubResidentDispatchHashtable (Read-GitHubResidentDispatchState -RepoRoot $fxRoot)
    $stClear = ConvertTo-GitHubResidentDispatchHashtable (
        Clear-GitHubResidentDispatchSelectionFields -State $stClear)
    $stClear['status'] = 'IDLE'
    Save-GitHubResidentDispatchState -RepoRoot $fxRoot -State $stClear

    # --- VAL_SELECT_OWN_PAPER_ALLOWED ---
    $c2 = Add-FxJobCommit -Root $fxRoot -JobId 'JOB-RESIDENT-PAPER-001' -Allow 'docs/fixtures/resident/paper.md' -Msg 'add paper'
    [void](Invoke-FxGit $fxRoot @('update-ref', 'refs/remotes/origin/main', $c2))
    [void](Sync-GitHubResidentDispatchQueue -RepoRoot $fxRoot)
    # Own paper dirty without content drift: remove from index, keep identical worktree bytes.
    [void](Invoke-FxGit $fxRoot @('rm', '--cached', '--', 'jobs/inbox/JOB-RESIDENT-PAPER-001.md'))
    $sel2 = Select-GitHubResidentDispatchNextJob -RepoRoot $fxRoot
    if ([bool]$sel2.Ok -and [bool]$sel2.Selected) {
        Write-Val 'VAL_SELECT_OWN_PAPER_ALLOWED=PASS'
    }
    else {
        Write-Val ("VAL_SELECT_OWN_PAPER_ALLOWED=FAIL ok={0} selected={1} reason={2}" -f $sel2.Ok, $sel2.Selected, $sel2.Reason)
        $fail++
    }
    [void](Invoke-FxGit $fxRoot @('checkout', 'HEAD', '--', 'jobs/inbox/JOB-RESIDENT-PAPER-001.md'))
    $deadline = [datetime]::UtcNow.AddSeconds(15)
    while ([datetime]::UtcNow -lt $deadline) {
        $obs = Observe-GitHubResidentDispatchSelected -RepoRoot $fxRoot
        if ([bool]$obs.Terminal) { break }
        Start-Sleep -Milliseconds 200
    }
    $stClear = ConvertTo-GitHubResidentDispatchHashtable (Read-GitHubResidentDispatchState -RepoRoot $fxRoot)
    $stClear = ConvertTo-GitHubResidentDispatchHashtable (
        Clear-GitHubResidentDispatchSelectionFields -State $stClear)
    $stClear['status'] = 'IDLE'
    Save-GitHubResidentDispatchState -RepoRoot $fxRoot -State $stClear
    # --- VAL_SELECT_OWN_DELIVERABLES_ALLOWED ---
    $c3 = Add-FxJobCommit -Root $fxRoot -JobId 'JOB-RESIDENT-DELIV-001' -Allow 'docs/fixtures/resident/deliv.md' -Msg 'add deliv'
    [void](Invoke-FxGit $fxRoot @('update-ref', 'refs/remotes/origin/main', $c3))
    [void](Sync-GitHubResidentDispatchQueue -RepoRoot $fxRoot)
    New-Item -ItemType Directory -Force -Path (Join-Path $fxRoot 'docs\fixtures\resident') | Out-Null
    Set-Content -LiteralPath (Join-Path $fxRoot 'docs\fixtures\resident\deliv.md') -Value "own deliverable dirt`n" -Encoding UTF8
    $sel3 = Select-GitHubResidentDispatchNextJob -RepoRoot $fxRoot
    if ([bool]$sel3.Ok -and [bool]$sel3.Selected) {
        Write-Val 'VAL_SELECT_OWN_DELIVERABLES_ALLOWED=PASS'
    }
    else {
        Write-Val ("VAL_SELECT_OWN_DELIVERABLES_ALLOWED=FAIL ok={0} selected={1} reason={2}" -f $sel3.Ok, $sel3.Selected, $sel3.Reason)
        $fail++
    }
    Remove-Item -LiteralPath (Join-Path $fxRoot 'docs\fixtures\resident\deliv.md') -Force -ErrorAction SilentlyContinue
    $deadline = [datetime]::UtcNow.AddSeconds(15)
    while ([datetime]::UtcNow -lt $deadline) {
        $obs = Observe-GitHubResidentDispatchSelected -RepoRoot $fxRoot
        if ([bool]$obs.Terminal) { break }
        Start-Sleep -Milliseconds 200
    }
    $stClear = ConvertTo-GitHubResidentDispatchHashtable (Read-GitHubResidentDispatchState -RepoRoot $fxRoot)
    $stClear = ConvertTo-GitHubResidentDispatchHashtable (
        Clear-GitHubResidentDispatchSelectionFields -State $stClear)
    $stClear['status'] = 'IDLE'
    Save-GitHubResidentDispatchState -RepoRoot $fxRoot -State $stClear

    # --- VAL_SELECT_PIPELINE_LOCAL_ALLOWED ---
    $c4 = Add-FxJobCommit -Root $fxRoot -JobId 'JOB-RESIDENT-PL-001' -Allow 'docs/fixtures/resident/pl.md' -Msg 'add pl'
    [void](Invoke-FxGit $fxRoot @('update-ref', 'refs/remotes/origin/main', $c4))
    [void](Sync-GitHubResidentDispatchQueue -RepoRoot $fxRoot)
    $plExtra = Join-Path $fxRoot '.pipeline-local\selection-clean-extra.txt'
    New-Item -ItemType Directory -Force -Path (Split-Path -Parent $plExtra) | Out-Null
    Set-Content -LiteralPath $plExtra -Value "pipeline-local dirt`n" -Encoding UTF8
    $sel4 = Select-GitHubResidentDispatchNextJob -RepoRoot $fxRoot
    if ([bool]$sel4.Ok -and [bool]$sel4.Selected) {
        Write-Val 'VAL_SELECT_PIPELINE_LOCAL_ALLOWED=PASS'
    }
    else {
        Write-Val ("VAL_SELECT_PIPELINE_LOCAL_ALLOWED=FAIL ok={0} selected={1} reason={2}" -f $sel4.Ok, $sel4.Selected, $sel4.Reason)
        $fail++
    }
    $deadline = [datetime]::UtcNow.AddSeconds(15)
    while ([datetime]::UtcNow -lt $deadline) {
        $obs = Observe-GitHubResidentDispatchSelected -RepoRoot $fxRoot
        if ([bool]$obs.Terminal) { break }
        Start-Sleep -Milliseconds 200
    }
    $stClear = ConvertTo-GitHubResidentDispatchHashtable (Read-GitHubResidentDispatchState -RepoRoot $fxRoot)
    $stClear = ConvertTo-GitHubResidentDispatchHashtable (
        Clear-GitHubResidentDispatchSelectionFields -State $stClear)
    $stClear['status'] = 'IDLE'
    Save-GitHubResidentDispatchState -RepoRoot $fxRoot -State $stClear

    # --- VAL_SELECT_FOREIGN_DIRT_BLOCKS ---
    $c5 = Add-FxJobCommit -Root $fxRoot -JobId 'JOB-RESIDENT-FOREIGN-001' -Allow 'docs/fixtures/resident/foreign-ok.md' -Msg 'add foreign'
    [void](Invoke-FxGit $fxRoot @('update-ref', 'refs/remotes/origin/main', $c5))
    [void](Sync-GitHubResidentDispatchQueue -RepoRoot $fxRoot)
    $foreignRel = 'docs/reports/foreign-leftover.md'
    $foreignFull = Join-Path $fxRoot ($foreignRel -replace '/', '\')
    New-Item -ItemType Directory -Force -Path (Split-Path -Parent $foreignFull) | Out-Null
    Set-Content -LiteralPath $foreignFull -Value "foreign dirt`n" -Encoding UTF8
    $qBefore = Get-QueuedHash -Root $fxRoot -JobId 'JOB-RESIDENT-FOREIGN-001'
    $sel5 = Select-GitHubResidentDispatchNextJob -RepoRoot $fxRoot
    $blockPath = Get-GitHubResidentDispatchSelectionCleanlinessBlockPath -RepoRoot $fxRoot
    $blockOk = $false
    $noticeOk = $false
    if (Test-Path -LiteralPath $blockPath) {
        $block = Get-Content -LiteralPath $blockPath -Raw -Encoding UTF8 | ConvertFrom-Json
        $blockOk = ([string]$block.reason -eq 'WORKSPACE_FOREIGN_DIRT' `
                -and ([string]$block.job_id -eq 'JOB-RESIDENT-FOREIGN-001') `
                -and (@($block.foreign_paths) -join ';') -match 'docs/reports/foreign-leftover\.md')
    }
    $capPath = Join-Path (Get-GitHubResidentDispatchDir -RepoRoot $fxRoot) 'selection-cleanliness-notice.capture.json'
    if (Test-Path -LiteralPath $capPath) {
        $cap = Get-Content -LiteralPath $capPath -Raw -Encoding UTF8 | ConvertFrom-Json
        $noticeOk = ([string]$cap.kind -eq 'BLOCKED' `
                -and [string]$cap.text -match 'JOB-RESIDENT-FOREIGN-001' `
                -and [string]$cap.text -match 'foreign-leftover' `
                -and [string]$cap.text -match '(?m)^Project:')
    }
    $stillQueued = (Get-QueuedHash -Root $fxRoot -JobId 'JOB-RESIDENT-FOREIGN-001') -eq $qBefore -and $qBefore -ne ''
    if ([bool]$sel5.Ok -and -not [bool]$sel5.Selected `
            -and [string]$sel5.Reason -eq 'WORKSPACE_FOREIGN_DIRT' `
            -and $blockOk -and $noticeOk -and $stillQueued) {
        Write-Val 'VAL_SELECT_FOREIGN_DIRT_BLOCKS=PASS'
    }
    else {
        Write-Val ("VAL_SELECT_FOREIGN_DIRT_BLOCKS=FAIL ok={0} sel={1} reason={2} block={3} notice={4} queued={5}" -f `
                $sel5.Ok, $sel5.Selected, $sel5.Reason, $blockOk, $noticeOk, $stillQueued)
        $fail++
    }

    # Second select while still dirty: still blocked, notify fingerprint skip (same fingerprint).
    $sel5b = Select-GitHubResidentDispatchNextJob -RepoRoot $fxRoot
    $notifyPath = Get-GitHubResidentDispatchSelectionCleanlinessNotifyPath -RepoRoot $fxRoot
    $skipSame = $false
    if (Test-Path -LiteralPath $notifyPath) {
        # re-read send_reason from last notify file — fingerprint unchanged after second call
        $n1 = Get-Content -LiteralPath $notifyPath -Raw -Encoding UTF8
        [void]$sel5b
        $skipSame = ([string]$sel5b.Reason -eq 'WORKSPACE_FOREIGN_DIRT' -and -not [bool]$sel5b.Selected)
    }

    # --- VAL_SELECT_DIRT_CLEARS ---
    Remove-Item -LiteralPath $foreignFull -Force -ErrorAction SilentlyContinue
    $sel6 = Select-GitHubResidentDispatchNextJob -RepoRoot $fxRoot
    $blockGone = -not (Test-Path -LiteralPath $blockPath)
    if ([bool]$sel6.Ok -and [bool]$sel6.Selected -and [string]$sel6.Reason -eq 'SELECTED' -and $blockGone) {
        Write-Val 'VAL_SELECT_DIRT_CLEARS=PASS'
    }
    else {
        Write-Val ("VAL_SELECT_DIRT_CLEARS=FAIL ok={0} sel={1} reason={2} blockGone={3} skipProbe={4}" -f `
                $sel6.Ok, $sel6.Selected, $sel6.Reason, $blockGone, $skipSame)
        $fail++
    }

    # --- DISPATCH-090 Section 3: parked deliverables block selection without a Blocked notice ---
    $fxP = New-CleanFixtureRepo -Parent (Join-Path $tmpRoot 'park')
    $parkRoot = $fxP.Root
    [void](Invoke-FxGit $parkRoot @('remote', 'add', 'origin', 'https://github.com/example/kit-repo.git'))
    [void](Invoke-FxGit $parkRoot @('update-ref', 'refs/remotes/origin/main', $fxP.BaselineCommit))
    $script:GitHubResidentDispatchStateDirOverride = (Join-Path $tmpRoot 'resident-state-park')
    [void](Initialize-GitHubResidentDispatchActivation -RepoRoot $parkRoot)
    $jobA = 'JOB-RESIDENT-PARK-A'
    $allowA = 'docs/fixtures/resident/park-a.md'
    $cA = Add-FxJobCommit -Root $parkRoot -JobId $jobA -Allow $allowA -Msg 'add park a'
    [void](Invoke-FxGit $parkRoot @('update-ref', 'refs/remotes/origin/main', $cA))
    [void](Sync-GitHubResidentDispatchQueue -RepoRoot $parkRoot)
    $shaA = ''
    $qA = Read-GitHubResidentDispatchQueue -RepoRoot $parkRoot
    foreach ($itA in @($qA.items)) {
        if ([string]$itA.job_id -eq $jobA) { $shaA = [string]$itA.content_sha256 }
    }
    $reportA = 'docs/reports/pipeline-ready-job-resident-park-a.md'
    $reportFullA = Join-Path $parkRoot ($reportA -replace '/', '\')
    New-Item -ItemType Directory -Force -Path (Split-Path -Parent $reportFullA) | Out-Null
    $readyBodyA = @(
        'status: READY'
        'allow_paths:'
        ('  - ' + $allowA)
        ''
    ) -join "`n"
    [System.IO.File]::WriteAllText($reportFullA, $readyBodyA)
    $allowFullA = Join-Path $parkRoot ($allowA -replace '/', '\')
    New-Item -ItemType Directory -Force -Path (Split-Path -Parent $allowFullA) | Out-Null
    [System.IO.File]::WriteAllText($allowFullA, "parked deliverable`n")
    Save-JobIntakeJobRecord -RepoRoot $parkRoot -JobId $jobA -Rec @{
        schema_version = 1
        job_id = $jobA
        content_sha256 = $shaA
        lifecycle = 'AWAITING_PUBLICATION_DECISION'
        post_approval_report_rel = $reportA
    }
    $qA = Update-GitHubResidentDispatchQueueItemFields -Queue $qA -JobId $jobA -ContentSha256 $shaA -Set @{ status = 'parked' }
    Save-GitHubResidentDispatchQueue -RepoRoot $parkRoot -Queue $qA
    $jobB = 'JOB-RESIDENT-PARK-B'
    $cB = Add-FxJobCommit -Root $parkRoot -JobId $jobB -Allow 'docs/fixtures/resident/park-b.md' -Msg 'add park b'
    [void](Invoke-FxGit $parkRoot @('update-ref', 'refs/remotes/origin/main', $cB))
    [void](Sync-GitHubResidentDispatchQueue -RepoRoot $parkRoot)
    $selP = Select-GitHubResidentDispatchNextJob -RepoRoot $parkRoot
    $logP = ''
    $logPPath = Get-GitHubResidentDispatchLogPath -RepoRoot $parkRoot
    if (Test-Path -LiteralPath $logPPath) { $logP = [string](Get-Content -LiteralPath $logPPath -Raw) }
    $capP = Join-Path (Get-GitHubResidentDispatchDir -RepoRoot $parkRoot) 'selection-cleanliness-notice.capture.json'
    $parkBlockOk = ([bool]$selP.Ok -and -not [bool]$selP.Selected -and [string]$selP.Reason -eq 'WORKSPACE_FOREIGN_DIRT' `
            -and $logP.Contains('SELECTION_CLEANLINESS_BLOCK job=' + $jobB) `
            -and -not (Test-Path -LiteralPath $capP))
    if ($parkBlockOk) { Write-Val 'VAL_SELECT_PARKED_DELIVERABLES_NO_NOTICE=PASS' }
    else {
        Write-Val ("VAL_SELECT_PARKED_DELIVERABLES_NO_NOTICE=FAIL ok={0} sel={1} reason={2} cap={3}" -f `
                $selP.Ok, $selP.Selected, $selP.Reason, (Test-Path -LiteralPath $capP))
        $fail++
    }
    $extraRel = 'docs/reports/unrelated-dirt.md'
    $extraFull = Join-Path $parkRoot ($extraRel -replace '/', '\')
    New-Item -ItemType Directory -Force -Path (Split-Path -Parent $extraFull) | Out-Null
    [System.IO.File]::WriteAllText($extraFull, "unrelated`n")
    $selP2 = Select-GitHubResidentDispatchNextJob -RepoRoot $parkRoot
    $noticeP2 = $false
    if (Test-Path -LiteralPath $capP) {
        $capObjP = Get-Content -LiteralPath $capP -Raw -Encoding UTF8 | ConvertFrom-Json
        $noticeP2 = ([string]$capObjP.kind -eq 'BLOCKED' -and [string]$capObjP.text -match 'unrelated-dirt')
    }
    if ([bool]$selP2.Ok -and -not [bool]$selP2.Selected -and [string]$selP2.Reason -eq 'WORKSPACE_FOREIGN_DIRT' -and $noticeP2) {
        Write-Val 'VAL_SELECT_PARKED_PLUS_FOREIGN_NOTIFIES=PASS'
    }
    else {
        Write-Val ("VAL_SELECT_PARKED_PLUS_FOREIGN_NOTIFIES=FAIL ok={0} sel={1} reason={2} notice={3}" -f `
                $selP2.Ok, $selP2.Selected, $selP2.Reason, $noticeP2)
        $fail++
    }
}
finally {
    $script:GitHubResidentDispatchSkipFetch = $false
    $script:GitHubResidentDispatchHostScriptOverride = ''
    $script:GitHubResidentDispatchTrustOverride = $null
    $script:GitHubResidentDispatchStateDirOverride = ''
    $script:GitHubResidentDispatchSelectionNotifyDryRun = $false
    Remove-Item Env:RESIDENT_DISPATCH_SELECTION_NOTIFY_DRY_RUN -ErrorAction SilentlyContinue
    try {
        if (Test-Path -LiteralPath $tmpRoot) {
            Remove-Item -LiteralPath $tmpRoot -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
    catch { }
}

Write-Val ("GITHUB_RESIDENT_DISPATCH_SELECTION_CLEANLINESS_VALIDATION_RESULT fail={0}" -f $fail)
if ($fail -gt 0) { exit 1 }
exit 0
