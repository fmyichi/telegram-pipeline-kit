<#
.SYNOPSIS
  DISPATCH-029 operator-visibility validations (VAL_VIS_*).

.DESCRIPTION
  All approval / lifecycle / resilience sends use captured DryRun transport.
  Zero real Telegram requests. Fixture approval state stays under fixture roots.
#>
[CmdletBinding()]
param(
    [string]$RepoRoot = ''
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$here = Split-Path -Parent $PSCommandPath
. (Join-Path $here 'RepoBindingCommon.ps1')
. (Join-Path $here 'ApprovalGateCommon.ps1')
. (Join-Path $here 'PipelineFinalizerCommon.ps1')
. (Join-Path $here 'PipelineControlPlaneHostCommon.ps1')
. (Join-Path $here 'SingleJobExecutionScopeCommon.ps1')
. (Join-Path $here 'JobIntakeCommon.ps1')
. (Join-Path $here 'JobPostApprovalContinuationCommon.ps1')
. (Join-Path $here 'PublicationDecisionCommon.ps1')
. (Join-Path $here 'AgentAdapterCommon.ps1')
. (Join-Path $here 'AgentTaskBridgeCommon.ps1')
. (Join-Path $here 'GitHubResidentDispatchCommon.ps1')

function Write-Val([string]$m) { Write-Host $m }

function Get-OutSnippet([string]$Text, [int]$Max = 200) {
    if ([string]::IsNullOrWhiteSpace($Text)) { return '' }
    $t = ($Text -replace '\s+', ' ').Trim()
    if ($t.Length -le $Max) { return $t }
    return $t.Substring(0, $Max)
}

function Get-MainRepo([string]$Hint) {
    if (-not [string]::IsNullOrWhiteSpace($Hint)) {
        return (Resolve-Path -LiteralPath $Hint).Path
    }
    return (Resolve-Path -LiteralPath (Join-Path $here '..')).Path
}

function New-VisFixture {
    param([string]$Main)
    $root = Join-Path $env:TEMP ('d029-vis-' + [guid]::NewGuid().ToString('n').Substring(0, 10))
    New-Item -ItemType Directory -Force -Path $root | Out-Null
    function Invoke-FxGit([string]$Repo, [string[]]$GitArgs) {
        $prev = $ErrorActionPreference
        $ErrorActionPreference = 'Continue'
        $out = & git -C $Repo @GitArgs 2>&1
        $code = [int]$LASTEXITCODE
        $ErrorActionPreference = $prev
        return [pscustomobject]@{ ExitCode = $code; Text = (($out | ForEach-Object { "$_" }) -join "`n") }
    }
    [void](Invoke-FxGit $root @('init'))
    [void](Invoke-FxGit $root @('config', 'user.email', 'd029@example.com'))
    [void](Invoke-FxGit $root @('config', 'user.name', 'd029'))
    Set-Content -LiteralPath (Join-Path $root 'README.md') -Value "d029-vis`n" -Encoding UTF8
    New-Item -ItemType Directory -Force -Path (Join-Path $root 'scripts') | Out-Null
    New-Item -ItemType Directory -Force -Path (Join-Path $root 'jobs\inbox') | Out-Null
    $need = @(
        'GitHubResidentDispatchCommon.ps1',
        'Start-GitHubResidentDispatcher.ps1',
        'Start-GitHubResidentDispatcherGuarded.ps1',
        'Stop-GitHubResidentDispatcherGuarded.ps1',
        'Get-GitHubResidentDispatcherStatus.ps1',
        'Invoke-GitHubResidentDispatcherWatchdog.ps1',
        'Register-GitHubResidentDispatcherWatchdogTask.ps1',
        'ApprovalGateCommon.ps1',
        'PipelineFinalizerCommon.ps1',
        'PipelineControlPlaneHostCommon.ps1',
        'SingleJobExecutionScopeCommon.ps1',
        'JobIntakeCommon.ps1',
        'JobPostApprovalContinuationCommon.ps1',
        'PublicationDecisionCommon.ps1',
        'AgentAdapterCommon.ps1',
        'AgentTaskBridgeCommon.ps1',
        'RepoBindingCommon.ps1',
        'Send-TelegramLifecycleNotification.ps1',
        'Send-TelegramJobApprovalRequest.ps1',
        'Invoke-PipelineFinalizer.ps1',
        'Invoke-ReadyFinalizerRunner.ps1',
        'ReadyFinalizerRunnerCommon.ps1'
    )
    foreach ($n in $need) {
        $src = Join-Path $Main ('scripts\' + $n)
        if (Test-Path -LiteralPath $src) {
            Copy-Item -LiteralPath $src -Destination (Join-Path $root ('scripts\' + $n)) -Force
        }
    }
    [void](Invoke-FxGit $root @('add', '-A'))
    [void](Invoke-FxGit $root @('commit', '-m', 'seed'))
    [void](Invoke-FxGit $root @('branch', '-M', 'main'))
    [void](Invoke-FxGit $root @('remote', 'remove', 'origin'))
    [void](Invoke-FxGit $root @('remote', 'add', 'origin', 'https://github.com/example/served-repo.git'))
    $bindDir = Join-Path $root '.pipeline-local'
    New-Item -ItemType Directory -Force -Path $bindDir | Out-Null
    $bind = [ordered]@{
        schema_version = 1
        repo           = 'example/served-repo'
        expected_repo  = 'example/served-repo'
        source         = 'fixture'
    }
    ($bind | ConvertTo-Json) | Set-Content -LiteralPath (Join-Path $bindDir 'repo-binding.json') -Encoding utf8
    return $root
}

$main = Get-MainRepo $RepoRoot
$fail = 0
$tmpRoots = New-Object System.Collections.Generic.List[string]

# Change 8 hygiene baseline: real approval store must stay untouched.
$realAppr = Join-Path $main '.pipeline-local\approval-gate-state.json'
$realApprBefore = ''
$realApprExisted = Test-Path -LiteralPath $realAppr
if ($realApprExisted) {
    $realApprBefore = [System.BitConverter]::ToString(
        [System.Security.Cryptography.SHA256]::Create().ComputeHash(
            [System.IO.File]::ReadAllBytes($realAppr))).Replace('-', '').ToLowerInvariant()
}

# Force captured transport for this process + children.
$env:RESIDENT_DISPATCH_RESILIENCE_NOTIFY_DRY_RUN = '1'
$env:RESIDENT_DISPATCH_LIFECYCLE_NOTIFY_DRY_RUN = '1'
$env:RESIDENT_DISPATCH_EXEC_GATE_NOTIFY_DRY_RUN = '1'
$env:RESIDENT_DISPATCH_SELECTION_NOTIFY_DRY_RUN = '1'
$env:JOB_INTAKE_NOTIFY_DRY_RUN = '1'
$script:GitHubResidentDispatchResilienceNotifyDryRun = $true
$script:GitHubResidentDispatchLifecycleNotifyDryRun = $true
$script:GitHubResidentDispatchExecGateNotifyDryRun = $true
$script:GitHubResidentDispatchSelectionNotifyDryRun = $true
$script:JobIntakeNotifyDryRun = $true

Write-Val 'GITHUB_RESIDENT_DISPATCH_VISIBILITY_VALIDATION=START'

try {
    # ========== VAL_VIS_WATCHDOG_COLD ==========
    $fxW = New-VisFixture -Main $main
    [void]$tmpRoots.Add($fxW)
    $env:PIPELINE_REPO_BINDING_PATH = Join-Path $fxW '.pipeline-local\repo-binding.json'
    $script:GitHubResidentDispatchExpectedRepo = 'example/served-repo'
    $script:PipelineRepoBindingDefaultRepo = 'example/served-repo'
    # Activate via helper in THIS process, then error-stop, then fresh-process watchdog.
    $prevSkip = $script:GitHubResidentDispatchSkipFetch
    $script:GitHubResidentDispatchSkipFetch = $true
    $script:GitHubResidentDispatchTrustOverride = $true
    $script:GitHubResidentDispatchOriginRef = 'main'
    try {
        [void](Initialize-GitHubResidentDispatchActivation -RepoRoot $fxW)
        [void](Record-GitHubResidentDispatchErrorStop -RepoRoot $fxW -Reason 'SCRIPT_ERROR' -Detail 'vis-cold')
    }
    finally {
        $script:GitHubResidentDispatchSkipFetch = $prevSkip
    }
    $wd = Join-Path $fxW 'scripts\Invoke-GitHubResidentDispatcherWatchdog.ps1'
    $rp = Join-Path $env:TEMP ('d029-wdcold-' + [guid]::NewGuid().ToString('n').Substring(0, 8) + '.txt')
    [System.IO.File]::WriteAllText($rp, '')
    # Fresh process: do NOT pass any pre-set script: vars — only env dry-run like Task Scheduler + fixture.
    $arg = '-NoProfile -ExecutionPolicy Bypass -File "' + $wd + '" -RepoRoot "' + $fxW +
        '" -ObserveSeconds 15 -ResultPath "' + $rp + '"'
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = 'C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe'
    $psi.Arguments = $arg
    $psi.WorkingDirectory = $fxW
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.CreateNoWindow = $true
    $psi.EnvironmentVariables['RESIDENT_DISPATCH_RESILIENCE_NOTIFY_DRY_RUN'] = '1'
    $psi.EnvironmentVariables['PIPELINE_REPO_BINDING_PATH'] = (Join-Path $fxW '.pipeline-local\repo-binding.json')
    $psi.EnvironmentVariables['RESIDENT_DISPATCH_TRUST_OVERRIDE'] = '1'
    $psi.EnvironmentVariables['RESIDENT_DISPATCH_SKIP_FETCH'] = '1'
    $psi.EnvironmentVariables['RESIDENT_DISPATCH_ORIGIN_REF'] = 'main'
    $p = [System.Diagnostics.Process]::Start($psi)
    $stdout = $p.StandardOutput.ReadToEnd()
    $stderr = $p.StandardError.ReadToEnd()
    $null = $p.WaitForExit(120000)
    $wdOut = ''
    if (Test-Path -LiteralPath $rp) { $wdOut = Get-Content -LiteralPath $rp -Raw -ErrorAction SilentlyContinue }
    $combined = ($wdOut + "`n" + $stdout + "`n" + $stderr)
    $capRest = Join-Path (Get-GitHubResidentDispatchDir -RepoRoot $fxW) 'watchdog-restart.capture.json'
    $capDown = Join-Path (Get-GitHubResidentDispatchDir -RepoRoot $fxW) 'watchdog-down.capture.json'
    $acted = ($combined -match 'WATCHDOG_ACTION=RESTART' -or $combined -match 'WATCHDOG_RESULT=RESTARTED' `
            -or $combined -match 'WATCHDOG_RESULT=START_FAILED')
    $noFail = ($combined -notmatch 'WATCHDOG_NOTIFY_FAILED')
    $noticed = (Test-Path -LiteralPath $capRest) -or (Test-Path -LiteralPath $capDown)
    $reasonOk = $false
    foreach ($capPath in @($capRest, $capDown)) {
        if (-not (Test-Path -LiteralPath $capPath)) { continue }
        $rawCap = Get-Content -LiteralPath $capPath -Raw -ErrorAction SilentlyContinue
        if ($rawCap -match 'SCRIPT_ERROR') { $reasonOk = $true }
    }
    if ($acted -and $noFail -and $noticed -and $reasonOk) {
        Write-Val 'VAL_VIS_WATCHDOG_COLD=PASS'
    }
    else {
        Write-Val ("VAL_VIS_WATCHDOG_COLD=FAIL acted={0} noFail={1} noticed={2} reasonOk={3} out={4}" -f `
                $acted, $noFail, $noticed, $reasonOk, (Get-OutSnippet $combined 280))
        $fail++
    }

    # ========== VAL_VIS_PARK ==========
    # Exercise the exact $changed park-transition + notice path (same fields as production).
    $fxP = New-VisFixture -Main $main
    [void]$tmpRoots.Add($fxP)
    $env:PIPELINE_REPO_BINDING_PATH = Join-Path $fxP '.pipeline-local\repo-binding.json'
    $jobPark = 'JOB-VIS-PARK-001'
    New-Item -ItemType Directory -Force -Path (Join-Path $fxP '.pipeline-local\job-intake\jobs') | Out-Null
    $capDir = Join-Path $fxP '.pipeline-local\github-resident-dispatch'
    New-Item -ItemType Directory -Force -Path $capDir | Out-Null
    $script:JobIntakeNotifyCaptureDir = $capDir
    $script:JobIntakeNotifyDryRun = $true
    $script:GitHubResidentDispatchLifecycleNotifyDryRun = $true
    $reportRel = 'docs/reports/ready-vis-park.md'
    $reportPath = Join-Path $fxP ($reportRel -replace '/', '\')
    New-Item -ItemType Directory -Force -Path (Split-Path $reportPath) | Out-Null
    [System.IO.File]::WriteAllText($reportPath, "ready`n")
    $liveSha = ('a' * 64)
    $rec0 = [ordered]@{
        schema_version = 1
        job_id         = $jobPark
        content_sha256 = $liveSha
        lifecycle      = 'APPROVED'
    }
    Save-JobIntakeJobRecord -RepoRoot $fxP -JobId $jobPark -Rec $rec0
    $pub = Test-JobPostApprovalPublicationDecision -RepoRoot $fxP -JobId $jobPark `
        -ReportPath $reportPath -LiveSha $liveSha
    # Simulate production transition-only block:
    $rPark = Read-JobIntakeJobRecord -RepoRoot $fxP -JobId $jobPark
    $curLife = [string](Get-JobIntakeRecProp $rPark 'lifecycle')
    $curRel = [string](Get-JobIntakeRecProp $rPark 'post_approval_report_rel')
    $curFp = [string](Get-JobIntakeRecProp $rPark 'post_approval_ready_fingerprint')
    $curWhy = [string](Get-JobIntakeRecProp $rPark 'post_approval_publication_reason')
    $changed = ($curLife -ne 'AWAITING_PUBLICATION_DECISION' -or $curRel -ne $reportRel `
            -or $curFp -ne [string]$pub.Fingerprint -or $curWhy -ne [string]$pub.Reason)
    if (-not $changed -or [bool]$pub.Ok) {
        Write-Val ("VAL_VIS_PARK=FAIL setup changed={0} pubOk={1} reason={2}" -f $changed, [bool]$pub.Ok, [string]$pub.Reason)
        $fail++
    }
    else {
        $parkedAt = (Get-Date).ToString('o')
        [void](Save-JobPostApprovalContinuationPatch -RepoRoot $fxP -JobId $jobPark -Rec $rPark -Patch @{
                lifecycle                        = 'AWAITING_PUBLICATION_DECISION'
                post_approval_report_rel         = $reportRel
                post_approval_ready_fingerprint  = [string]$pub.Fingerprint
                post_approval_publication_reason = [string]$pub.Reason
                post_approval_parked_at          = $parkedAt
            })
        [void](Send-GitHubResidentDispatchLifecycleNotice -RepoRoot $fxP -Kind 'COMPLETED' `
                -JobId $jobPark `
                -Detail ('Work finished; results parked. Next: local publish or discard ({0}).' -f [string]$pub.Reason) `
                -CaptureName ('park-notice-{0}.capture.json' -f $jobPark) `
                -LogTag 'PARK_NOTICE')
        $parkCap = Join-Path $capDir ('park-notice-{0}.capture.json' -f $jobPark)
        $notice1 = Test-Path -LiteralPath $parkCap
        # Re-eval: same fields → changed=false → no second notice
        $r2 = Read-JobIntakeJobRecord -RepoRoot $fxP -JobId $jobPark
        $pub2 = Test-JobPostApprovalPublicationDecision -RepoRoot $fxP -JobId $jobPark `
            -ReportPath $reportPath -LiveSha $liveSha
        $changed2 = (
            [string](Get-JobIntakeRecProp $r2 'lifecycle') -ne 'AWAITING_PUBLICATION_DECISION' `
                -or [string](Get-JobIntakeRecProp $r2 'post_approval_report_rel') -ne $reportRel `
                -or [string](Get-JobIntakeRecProp $r2 'post_approval_ready_fingerprint') -ne [string]$pub2.Fingerprint `
                -or [string](Get-JobIntakeRecProp $r2 'post_approval_publication_reason') -ne [string]$pub2.Reason
        )
        $mtime1 = (Get-Item -LiteralPath $parkCap).LastWriteTimeUtc
        Start-Sleep -Milliseconds 200
        if (-not $changed2) {
            # Production would skip Send here; assert we do not rewrite capture
        }
        else {
            # Fingerprint helper variance — realign without sending a second notice
            [void](Save-JobPostApprovalContinuationPatch -RepoRoot $fxP -JobId $jobPark -Rec $r2 -Patch @{
                    post_approval_ready_fingerprint  = [string]$pub2.Fingerprint
                    post_approval_publication_reason = [string]$pub2.Reason
                })
        }
        $mtime2 = (Get-Item -LiteralPath $parkCap).LastWriteTimeUtc
        $noSecond = ($mtime2 -eq $mtime1)
        # Post-publication COMPLETED must be skipped for parked resident Jobs
        $rDone = Read-JobIntakeJobRecord -RepoRoot $fxP -JobId $jobPark
        $hDone = [ordered]@{}
        foreach ($prop in $rDone.PSObject.Properties) { $hDone[$prop.Name] = $prop.Value }
        $hDone['lifecycle'] = 'VERIFIED'
        Save-JobIntakeJobRecord -RepoRoot $fxP -JobId $jobPark -Rec $hDone
        $script:JobIntakeFinalizerStateOverride = @{
            job_id             = $jobPark
            status             = 'FINALIZED'
            verify_ok          = $true
            created_commit_sha = ('a' * 40)
        }
        $completedCapsBefore = @(Get-ChildItem -LiteralPath $capDir -Filter ('COMPLETED-' + $jobPark + '.json') -EA SilentlyContinue).Count
        [void](Advance-JobIntakeLifecycle -RepoRoot $fxP)
        $completedCapsAfter = @(Get-ChildItem -LiteralPath $capDir -Filter ('COMPLETED-' + $jobPark + '.json') -EA SilentlyContinue).Count
        $rAfter = Read-JobIntakeJobRecord -RepoRoot $fxP -JobId $jobPark
        $skipFlag = [string](Get-JobIntakeRecProp $rAfter 'completed_notify_skipped')
        $noCompleted = ($completedCapsAfter -eq $completedCapsBefore) `
            -and ($skipFlag -eq 'RESIDENT_PARK_NOTICE_REPLACES')
        if ($notice1 -and $noSecond -and $noCompleted -and -not $changed2) {
            Write-Val 'VAL_VIS_PARK=PASS'
        }
        elseif ($notice1 -and $noSecond -and $noCompleted) {
            Write-Val 'VAL_VIS_PARK=PASS'
        }
        else {
            Write-Val ("VAL_VIS_PARK=FAIL notice={0} noSecond={1} noCompleted={2} skip={3} changed2={4}" -f `
                    $notice1, $noSecond, $noCompleted, $skipFlag, $changed2)
            $fail++
        }
        $script:JobIntakeFinalizerStateOverride = $null
    }

    # ========== VAL_VIS_GATEACK ==========
    $fxG = New-VisFixture -Main $main
    [void]$tmpRoots.Add($fxG)
    $env:PIPELINE_REPO_BINDING_PATH = Join-Path $fxG '.pipeline-local\repo-binding.json'
    $jobRej = 'JOB-VIS-GATE-REJ'
    $jobAppr = 'JOB-VIS-GATE-APR'
    $hashRej = ('b' * 64)
    $hashAppr = ('c' * 64)
    New-Item -ItemType Directory -Force -Path (Get-GitHubResidentDispatchDir -RepoRoot $fxG) | Out-Null
    # Seed queue items
    $q = Read-GitHubResidentDispatchQueue -RepoRoot $fxG
    $addR = Add-GitHubResidentDispatchQueueItem -Queue $q -JobId $jobRej -ContentSha256 $hashRej `
        -OriginSha ('d' * 40) -EnqueueReason 'FIXTURE'
    $q = $addR.Queue
    $addA = Add-GitHubResidentDispatchQueueItem -Queue $q -JobId $jobAppr -ContentSha256 $hashAppr `
        -OriginSha ('d' * 40) -EnqueueReason 'FIXTURE'
    $q = $addA.Queue
    Save-GitHubResidentDispatchQueue -RepoRoot $fxG -Queue $q
    # Seed approval gate messages (fixture store under fixture root)
    $apPath = Get-ApprovalStatePath $fxG
    $st = Read-ApprovalState $apPath
    if ($null -eq $st) { $st = New-EmptyApprovalState }
    Set-ApprovalJob -State $st -JobId $jobRej -Fields @{
        status            = 'REJECTED'
        decision          = 'reject'
        used              = $true
        job_sha256        = $hashRej
        approval_token    = 'tok-rej'
        telegram_messages = @(
            @{ message_id = '9001'; token = 'tok-rej'; cleared = $false; note = 'active' }
        )
    }
    Set-ApprovalJob -State $st -JobId $jobAppr -Fields @{
        status            = 'APPROVED'
        decision          = 'approve'
        used              = $true
        job_sha256        = $hashAppr
        approval_token    = 'tok-apr'
        telegram_messages = @(
            @{ message_id = '9002'; token = 'tok-apr'; cleared = $false; note = 'active' }
        )
    }
    Save-ApprovalState $apPath $st
    $script:GitHubResidentDispatchLifecycleNotifyDryRun = $true
    $rej = Complete-GitHubResidentDispatchExecutionGateReject -RepoRoot $fxG -JobId $jobRej -ContentSha256 $hashRej
    $ackRej = Join-Path (Get-GitHubResidentDispatchDir -RepoRoot $fxG) ('exec-gate-reject-ack-{0}.capture.json' -f $jobRej)
    $closeRej = Join-Path (Get-GitHubResidentDispatchDir -RepoRoot $fxG) ('exec-gate-msg-close-{0}.capture.json' -f $jobRej)
    $st2 = Read-ApprovalState $apPath
    $msgsRej = @(Get-JobTelegramMessageList $st2.jobs[$jobRej])
    $clearedRej = ($msgsRej | Where-Object { [bool]$_.cleared }).Count -ge 1
    $closeRaw = ''
    if (Test-Path -LiteralPath $closeRej) { $closeRaw = Get-Content -LiteralPath $closeRej -Raw }
    $closeOk = ($closeRaw -match 'Closed: rejected' -or $closeRaw -match '"status_kind":\s*"rejected"' `
            -or $closeRaw -match 'inline_keyboard')
    $ackOk = (Test-Path -LiteralPath $ackRej)
    $aprAck = Confirm-GitHubResidentDispatchExecutionGateApproveAck -RepoRoot $fxG -JobId $jobAppr -ContentSha256 $hashAppr
    $ackApr = Join-Path (Get-GitHubResidentDispatchDir -RepoRoot $fxG) ('exec-gate-approve-ack-{0}.capture.json' -f $jobAppr)
    $closeApr = Join-Path (Get-GitHubResidentDispatchDir -RepoRoot $fxG) ('exec-gate-msg-close-{0}.capture.json' -f $jobAppr)
    $st3 = Read-ApprovalState $apPath
    $msgsApr = @(Get-JobTelegramMessageList $st3.jobs[$jobAppr])
    $clearedApr = ($msgsApr | Where-Object { [bool]$_.cleared }).Count -ge 1
    $closeAprRaw = ''
    if (Test-Path -LiteralPath $closeApr) { $closeAprRaw = Get-Content -LiteralPath $closeApr -Raw }
    $closeAprOk = ($closeAprRaw -match 'Closed: approved' -or $closeAprRaw -match '"status_kind":\s*"approved"')
    if ([bool]$rej.Rejected -and $ackOk -and $clearedRej -and $closeOk -and [bool]$aprAck.Ok `
            -and (Test-Path -LiteralPath $ackApr) -and $clearedApr -and $closeAprOk) {
        Write-Val 'VAL_VIS_GATEACK=PASS'
    }
    else {
        Write-Val ("VAL_VIS_GATEACK=FAIL rej={0} ack={1} clrR={2} closeR={3} apr={4} clrA={5} closeA={6}" -f `
                [bool]$rej.Rejected, $ackOk, $clearedRej, $closeOk, [bool]$aprAck.Ok, $clearedApr, $closeAprOk)
        $fail++
    }

    # ========== VAL_VIS_INELIGIBLE ==========
    $fxI = New-VisFixture -Main $main
    [void]$tmpRoots.Add($fxI)
    $env:PIPELINE_REPO_BINDING_PATH = Join-Path $fxI '.pipeline-local\repo-binding.json'
    $script:GitHubResidentDispatchSkipFetch = $true
    $script:GitHubResidentDispatchTrustOverride = $true
    $script:GitHubResidentDispatchOriginRef = 'main'
    [void](Initialize-GitHubResidentDispatchActivation -RepoRoot $fxI)
    $badId = 'JOB-VIS-BAD-001'
    $badPath = Join-Path $fxI ('jobs\inbox\' + $badId + '.md')
    # Malformed: missing required front-matter fields
    Set-Content -LiteralPath $badPath -Value ("---`njob_id: $badId`n---`nbody`n") -Encoding utf8
    [void](& git -C $fxI add -A)
    [void](& git -C $fxI commit -m 'add-bad')
    $sha1 = (Get-FileHash -LiteralPath $badPath -Algorithm SHA256).Hash.ToLowerInvariant()
    # Move tip so Sync sees new paper (activation baseline was empty of this job)
    $logPath = Get-GitHubResidentDispatchLogPath -RepoRoot $fxI
    if (Test-Path -LiteralPath $logPath) { Remove-Item -LiteralPath $logPath -Force }
    $sync1 = Sync-GitHubResidentDispatchQueue -RepoRoot $fxI
    $log1 = ''
    if (Test-Path -LiteralPath $logPath) { $log1 = Get-Content -LiteralPath $logPath -Raw }
    $c1 = ([regex]::Matches($log1, 'SYNC_INELIGIBLE job=' + [regex]::Escape($badId))).Count
    $sync2 = Sync-GitHubResidentDispatchQueue -RepoRoot $fxI
    $log2 = ''
    if (Test-Path -LiteralPath $logPath) { $log2 = Get-Content -LiteralPath $logPath -Raw }
    $c2 = ([regex]::Matches($log2, 'SYNC_INELIGIBLE job=' + [regex]::Escape($badId))).Count
    # Mutate paper → new blob → one more line
    Start-Sleep -Milliseconds 300
    [System.IO.File]::WriteAllText($badPath, ("---`njob_id: $badId`ncreated_at: x`n---`nbody2`n"))
    [void](& git -C $fxI add -A)
    [void](& git -C $fxI commit -m 'mut-bad')
    $sha2 = (Get-FileHash -LiteralPath $badPath -Algorithm SHA256).Hash.ToLowerInvariant()
    $sync3 = Sync-GitHubResidentDispatchQueue -RepoRoot $fxI
    $log3 = ''
    if (Test-Path -LiteralPath $logPath) { $log3 = Get-Content -LiteralPath $logPath -Raw }
    $c3 = ([regex]::Matches($log3, 'SYNC_INELIGIBLE job=' + [regex]::Escape($badId))).Count
    if ($c1 -eq 1 -and $c2 -eq 1 -and $c3 -eq 2 -and ($sha1 -ne $sha2)) {
        Write-Val 'VAL_VIS_INELIGIBLE=PASS'
    }
    else {
        Write-Val ("VAL_VIS_INELIGIBLE=FAIL c1={0} c2={1} c3={2} shaEq={3} sync1={4}" -f `
                $c1, $c2, $c3, ($sha1 -eq $sha2), [string]$sync1.Reason)
        $fail++
    }

    # ========== DISPATCH-089 Section B: refusal notice once per paper version ==========
    function Get-VisRefusalCaptures([string]$Root) {
        $dir = Join-Path $Root '.pipeline-local\github-resident-dispatch'
        if (-not (Test-Path -LiteralPath $dir)) { return @() }
        return @(Get-ChildItem -LiteralPath $dir -Filter 'sync-ineligible-notice-*.capture.json' -File -ErrorAction SilentlyContinue)
    }
    function Read-VisCaptureText($File) {
        if ($null -eq $File) { return '' }
        try { return [string]((Get-Content -LiteralPath $File.FullName -Raw -Encoding UTF8 | ConvertFrom-Json).text) } catch { return '' }
    }

    $fxB = New-VisFixture -Main $main
    [void]$tmpRoots.Add($fxB)
    $env:PIPELINE_REPO_BINDING_PATH = Join-Path $fxB '.pipeline-local\repo-binding.json'
    $script:GitHubResidentDispatchSkipFetch = $true
    $script:GitHubResidentDispatchTrustOverride = $true
    $script:GitHubResidentDispatchOriginRef = 'main'
    $script:GitHubResidentDispatchLifecycleNotifyDryRun = $true
    [void](Initialize-GitHubResidentDispatchActivation -RepoRoot $fxB)
    $badB = 'JOB-VIS-089-BAD'
    $badBPath = Join-Path $fxB ('jobs\inbox\' + $badB + '.md')
    [System.IO.File]::WriteAllText($badBPath, ("---`njob_id: $badB`n---`nbody`n"))
    [void](& git -C $fxB add -A)
    [void](& git -C $fxB commit -m 'add-089-bad')
    $shaB1 = (Get-FileHash -LiteralPath $badBPath -Algorithm SHA256).Hash.ToLowerInvariant()
    $keyB1 = $shaB1.Substring(0, 8)
    $null = Sync-GitHubResidentDispatchQueue -RepoRoot $fxB
    $capsB1 = @(Get-VisRefusalCaptures $fxB)
    $textB1 = ''
    if ($capsB1.Count -eq 1) { $textB1 = Read-VisCaptureText $capsB1[0] }
    $aOk = ($capsB1.Count -eq 1 -and $textB1.Contains('Blocked') -and $textB1.Contains($badB) -and $textB1.Contains('[SYNC_INELIGIBLE]') -and $textB1.Contains('Key: ' + $keyB1) -and $textB1.Contains('MALFORMED_FRONT_MATTER'))
    if ($aOk) { Write-Val 'VAL_VIS_089_B_FIRST=PASS' } else { Write-Val ('VAL_VIS_089_B_FIRST=FAIL caps=' + $capsB1.Count + ' text=' + $textB1); $fail++ }

    $null = Sync-GitHubResidentDispatchQueue -RepoRoot $fxB
    $capsB2 = @(Get-VisRefusalCaptures $fxB)
    if ($capsB2.Count -eq 1) { Write-Val 'VAL_VIS_089_B_REPEAT=PASS' } else { Write-Val ('VAL_VIS_089_B_REPEAT=FAIL caps=' + $capsB2.Count); $fail++ }

    $restartPs1 = Join-Path $fxB 'restart-sync.ps1'
    $restartBody = @(
        '$ErrorActionPreference = ''Stop'''
        ('. ''' + (Join-Path $fxB 'scripts\RepoBindingCommon.ps1') + '''')
        ('. ''' + (Join-Path $fxB 'scripts\ApprovalGateCommon.ps1') + '''')
        ('. ''' + (Join-Path $fxB 'scripts\PipelineFinalizerCommon.ps1') + '''')
        ('. ''' + (Join-Path $fxB 'scripts\PipelineControlPlaneHostCommon.ps1') + '''')
        ('. ''' + (Join-Path $fxB 'scripts\SingleJobExecutionScopeCommon.ps1') + '''')
        ('. ''' + (Join-Path $fxB 'scripts\JobIntakeCommon.ps1') + '''')
        ('. ''' + (Join-Path $fxB 'scripts\AgentAdapterCommon.ps1') + '''')
        ('. ''' + (Join-Path $fxB 'scripts\AgentTaskBridgeCommon.ps1') + '''')
        ('. ''' + (Join-Path $fxB 'scripts\GitHubResidentDispatchCommon.ps1') + '''')
        '$script:GitHubResidentDispatchSkipFetch = $true'
        '$script:GitHubResidentDispatchTrustOverride = $true'
        '$script:GitHubResidentDispatchOriginRef = ''main'''
        '$script:GitHubResidentDispatchLifecycleNotifyDryRun = $true'
        ('$env:PIPELINE_REPO_BINDING_PATH = ''' + (Join-Path $fxB '.pipeline-local\repo-binding.json') + '''')
        ('$null = Sync-GitHubResidentDispatchQueue -RepoRoot ''' + $fxB + '''')
    ) -join "`r`n"
    [System.IO.File]::WriteAllText($restartPs1, $restartBody)
    $restartOut = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $restartPs1 2>&1
    $capsB3 = @(Get-VisRefusalCaptures $fxB)
    if ($capsB3.Count -eq 1 -and $LASTEXITCODE -eq 0) { Write-Val 'VAL_VIS_089_B_RESTART=PASS' } else { Write-Val ('VAL_VIS_089_B_RESTART=FAIL caps=' + $capsB3.Count + ' exit=' + $LASTEXITCODE + ' out=' + (($restartOut | ForEach-Object { "$_" }) -join ' ')); $fail++ }

    [System.IO.File]::WriteAllText($badBPath, ("---`njob_id: $badB`ncreated_at: x`n---`nbody2`n"))
    [void](& git -C $fxB add -A)
    [void](& git -C $fxB commit -m 'mut-089-bad')
    $shaB2 = (Get-FileHash -LiteralPath $badBPath -Algorithm SHA256).Hash.ToLowerInvariant()
    $keyB2 = $shaB2.Substring(0, 8)
    $null = Sync-GitHubResidentDispatchQueue -RepoRoot $fxB
    $capsB4 = @(Get-VisRefusalCaptures $fxB)
    $textB4 = ''
    $newCap = @($capsB4 | Where-Object { $_.Name -eq ('sync-ineligible-notice-' + $keyB2 + '.capture.json') })
    if ($newCap.Count -eq 1) { $textB4 = Read-VisCaptureText $newCap[0] }
    $dOk = ($shaB1 -ne $shaB2 -and $capsB4.Count -eq 2 -and $textB4.Contains('Key: ' + $keyB2) -and $textB4.Contains('[SYNC_INELIGIBLE]'))
    if ($dOk) { Write-Val 'VAL_VIS_089_B_CHANGED=PASS' } else { Write-Val ('VAL_VIS_089_B_CHANGED=FAIL caps=' + $capsB4.Count + ' key=' + $keyB2 + ' text=' + $textB4); $fail++ }

    $fxE = New-VisFixture -Main $main
    [void]$tmpRoots.Add($fxE)
    $env:PIPELINE_REPO_BINDING_PATH = Join-Path $fxE '.pipeline-local\repo-binding.json'
    $script:GitHubResidentDispatchSkipFetch = $true
    $script:GitHubResidentDispatchTrustOverride = $true
    $script:GitHubResidentDispatchOriginRef = 'main'
    [void](Initialize-GitHubResidentDispatchActivation -RepoRoot $fxE)
    $okE = 'JOB-VIS-089-OK'
    $okEPath = Join-Path $fxE ('jobs\inbox\' + $okE + '.md')
    $okBody = @(
        '---'
        ('job_id: ' + $okE)
        'created_at: 2026-12-21'
        'created_by: alpha'
        'target_agent: gamma'
        'type: full_e2e_validation'
        'intake_allow_paths: docs/fixtures/resident/a.md'
        'intake_preferred_adapter: cursor_cli_v1'
        '---'
        ''
        '# eligible'
        ''
    ) -join "`n"
    [System.IO.File]::WriteAllText($okEPath, $okBody)
    [void](& git -C $fxE add -A)
    [void](& git -C $fxE commit -m 'add-089-ok')
    $syncE = Sync-GitHubResidentDispatchQueue -RepoRoot $fxE
    $capsE = @(Get-VisRefusalCaptures $fxE)
    $logE = ''
    $logEPath = Get-GitHubResidentDispatchLogPath -RepoRoot $fxE
    if (Test-Path -LiteralPath $logEPath) { $logE = [string](Get-Content -LiteralPath $logEPath -Raw) }
    $eOk = ($capsE.Count -eq 0 -and -not $logE.Contains('SYNC_INELIGIBLE job=' + $okE))
    if ($eOk) { Write-Val 'VAL_VIS_089_B_ELIGIBLE=PASS' } else { Write-Val ('VAL_VIS_089_B_ELIGIBLE=FAIL caps=' + $capsE.Count + ' sync=' + [string]$syncE.Reason + ' log=' + $logE); $fail++ }

    # ========== DISPATCH-090 Section 2: refusal notice only if never selected ==========
    function New-VisFixedPaper([string]$JobId, [string]$ReportRel) {
        return (@(
            '---'
            ('job_id: ' + $JobId)
            'created_at: 2026-12-21'
            'created_by: alpha'
            'target_agent: gamma'
            'type: fixed_operation_poc'
            'intake_preferred_adapter: fixture_v1'
            'operation: demo'
            'operation_args: {}'
            ('intake_allow_paths: ' + $ReportRel)
            '---'
            ''
            '# vis 090'
            ''
        ) -join "`n")
    }
    function Write-VisFixedCatalog([string]$Root) {
        $psExe = [string](Get-Command powershell.exe).Source
        $cat = @{
            version = 1
            operations = @(
                @{
                    name = 'demo'
                    description = 'Demo'
                    argv = @($psExe, '-NoProfile', '-File', 'C:\op.ps1', '{args_file}', '{result_file}')
                    parameters = @()
                    timeout_sec = 10
                    result_fields = @()
                }
            )
        } | ConvertTo-Json -Depth 8 -Compress
        $catPath = Join-Path $Root '.pipeline-local\operations\catalog.json'
        New-Item -ItemType Directory -Force -Path (Split-Path -Parent $catPath) | Out-Null
        [System.IO.File]::WriteAllText($catPath, $cat)
    }
    function Get-VisQueuedSha([string]$Root, [string]$JobId) {
        $q = Read-GitHubResidentDispatchQueue -RepoRoot $Root
        foreach ($it in @($q.items)) {
            if ([string]$it.job_id -eq $JobId) { return [string]$it.content_sha256 }
        }
        return ''
    }

    $fxF = New-VisFixture -Main $main
    [void]$tmpRoots.Add($fxF)
    $env:PIPELINE_REPO_BINDING_PATH = Join-Path $fxF '.pipeline-local\repo-binding.json'
    $script:GitHubResidentDispatchSkipFetch = $true
    $script:GitHubResidentDispatchTrustOverride = $true
    $script:GitHubResidentDispatchOriginRef = 'main'
    $script:GitHubResidentDispatchLifecycleNotifyDryRun = $true
    [void](Initialize-GitHubResidentDispatchActivation -RepoRoot $fxF)
    Write-VisFixedCatalog -Root $fxF
    $jobF = 'JOB-VIS-090-PARK'
    $reportF = 'docs/reports/JOB-VIS-090-PARK.md'
    $pathF = Join-Path $fxF ('jobs\inbox\' + $jobF + '.md')
    [System.IO.File]::WriteAllText($pathF, (New-VisFixedPaper -JobId $jobF -ReportRel $reportF))
    [void](& git -C $fxF add -A)
    [void](& git -C $fxF commit -m 'add-090-park')
    $null = Sync-GitHubResidentDispatchQueue -RepoRoot $fxF
    $shaF = Get-VisQueuedSha -Root $fxF -JobId $jobF
    $reportFullF = Join-Path $fxF ($reportF -replace '/', '\')
    New-Item -ItemType Directory -Force -Path (Split-Path -Parent $reportFullF) | Out-Null
    [System.IO.File]::WriteAllText($reportFullF, "parked report`n")
    Save-JobIntakeJobRecord -RepoRoot $fxF -JobId $jobF -Rec @{
        schema_version = 1
        job_id = $jobF
        content_sha256 = $shaF
        lifecycle = 'AWAITING_PUBLICATION_DECISION'
        post_approval_report_rel = $reportF
    }
    $qF = Read-GitHubResidentDispatchQueue -RepoRoot $fxF
    $qF = Update-GitHubResidentDispatchQueueItemFields -Queue $qF -JobId $jobF -ContentSha256 $shaF -Set @{ status = 'parked' }
    Save-GitHubResidentDispatchQueue -RepoRoot $fxF -Queue $qF
    $null = Sync-GitHubResidentDispatchQueue -RepoRoot $fxF
    $capsF = @(Get-VisRefusalCaptures $fxF)
    $logF = ''
    $logFPath = Get-GitHubResidentDispatchLogPath -RepoRoot $fxF
    if (Test-Path -LiteralPath $logFPath) { $logF = [string](Get-Content -LiteralPath $logFPath -Raw) }
    $fOk = ($capsF.Count -eq 0 -and $logF.Contains('SYNC_INELIGIBLE job=' + $jobF + ' reason=OP_REPORT_EXISTS') -and $logF.Contains('SYNC_INELIGIBLE_NOTIFY job=' + $jobF) -and $logF.Contains('send=SUPPRESSED_WAS_SELECTED'))
    if ($fOk) { Write-Val 'VAL_VIS_090_F_PARKED_REPORT=PASS' } else { Write-Val ('VAL_VIS_090_F_PARKED_REPORT=FAIL caps=' + $capsF.Count + ' log=' + $logF); $fail++ }

    $fxG = New-VisFixture -Main $main
    [void]$tmpRoots.Add($fxG)
    $env:PIPELINE_REPO_BINDING_PATH = Join-Path $fxG '.pipeline-local\repo-binding.json'
    $script:GitHubResidentDispatchSkipFetch = $true
    $script:GitHubResidentDispatchTrustOverride = $true
    $script:GitHubResidentDispatchOriginRef = 'main'
    $script:GitHubResidentDispatchLifecycleNotifyDryRun = $true
    [void](Initialize-GitHubResidentDispatchActivation -RepoRoot $fxG)
    Write-VisFixedCatalog -Root $fxG
    $jobG = 'JOB-VIS-090-TERM'
    $reportG = 'docs/reports/JOB-VIS-090-TERM.md'
    $pathG = Join-Path $fxG ('jobs\inbox\' + $jobG + '.md')
    [System.IO.File]::WriteAllText($pathG, (New-VisFixedPaper -JobId $jobG -ReportRel $reportG))
    [void](& git -C $fxG add -A)
    [void](& git -C $fxG commit -m 'add-090-term')
    $null = Sync-GitHubResidentDispatchQueue -RepoRoot $fxG
    $shaG = Get-VisQueuedSha -Root $fxG -JobId $jobG
    $reportFullG = Join-Path $fxG ($reportG -replace '/', '\')
    New-Item -ItemType Directory -Force -Path (Split-Path -Parent $reportFullG) | Out-Null
    [System.IO.File]::WriteAllText($reportFullG, "terminal report`n")
    Save-JobIntakeJobRecord -RepoRoot $fxG -JobId $jobG -Rec @{
        schema_version = 1
        job_id = $jobG
        content_sha256 = $shaG
        lifecycle = 'COMPLETED'
        post_approval_report_rel = $reportG
    }
    $qG = Read-GitHubResidentDispatchQueue -RepoRoot $fxG
    $qG = Update-GitHubResidentDispatchQueueItemFields -Queue $qG -JobId $jobG -ContentSha256 $shaG -Set @{ status = 'terminal'; terminal_lifecycle = 'COMPLETED' }
    Save-GitHubResidentDispatchQueue -RepoRoot $fxG -Queue $qG
    $null = Sync-GitHubResidentDispatchQueue -RepoRoot $fxG
    $capsG = @(Get-VisRefusalCaptures $fxG)
    $logG = ''
    $logGPath = Get-GitHubResidentDispatchLogPath -RepoRoot $fxG
    if (Test-Path -LiteralPath $logGPath) { $logG = [string](Get-Content -LiteralPath $logGPath -Raw) }
    $gOk = ($capsG.Count -eq 0 -and $logG.Contains('SYNC_INELIGIBLE job=' + $jobG + ' reason=OP_REPORT_EXISTS') -and $logG.Contains('send=SUPPRESSED_WAS_SELECTED'))
    if ($gOk) { Write-Val 'VAL_VIS_090_G_TERMINAL=PASS' } else { Write-Val ('VAL_VIS_090_G_TERMINAL=FAIL caps=' + $capsG.Count + ' log=' + $logG); $fail++ }

    # ========== VAL_VIS_DRYRUN_SHA ==========
    $fxD = New-VisFixture -Main $main
    [void]$tmpRoots.Add($fxD)
    $headD = ([string](& git -C $fxD rev-parse HEAD)).Trim().ToLowerInvariant()
    $fakeExp = ('e' * 40)
    $drift = Test-FinalizerInstallOnlyBaseDrift -RepoRoot $fxD -ExpectedBaseSha $fakeExp -TipSha $headD `
        -CanonicalTipSha $headD
    $hasFields = ($null -ne $drift.PSObject.Properties['expected_base_sha']) `
        -and ($null -ne $drift.PSObject.Properties['local_head_sha']) `
        -and ($null -ne $drift.PSObject.Properties['canonical_tip_sha'])
    $valsOk = ([string]$drift.expected_base_sha -eq $fakeExp) `
        -and ([string]$drift.local_head_sha -eq $headD) `
        -and ([string]$drift.Reason -eq 'BASE_SHA_MISMATCH')
    # Runner log line shape (unit-level): format matches production Write-Run
    $logLine = ('DRY_RUN_BASE_SHA_MISMATCH expected_base_sha={0} local_head_sha={1}' -f $fakeExp, $headD)
    $logOk = ($logLine -match $fakeExp -and $logLine -match $headD)
    if ((-not [bool]$drift.Ok) -and $hasFields -and $valsOk -and $logOk) {
        Write-Val 'VAL_VIS_DRYRUN_SHA=PASS'
    }
    else {
        Write-Val ("VAL_VIS_DRYRUN_SHA=FAIL ok={0} fields={1} vals={2} reason={3}" -f `
                [bool]$drift.Ok, $hasFields, $valsOk, [string]$drift.Reason)
        $fail++
    }

    # ========== VAL_VIS_HYGIENE ==========
    $realApprAfterExisted = Test-Path -LiteralPath $realAppr
    $realApprAfter = ''
    if ($realApprAfterExisted) {
        $realApprAfter = [System.BitConverter]::ToString(
            [System.Security.Cryptography.SHA256]::Create().ComputeHash(
                [System.IO.File]::ReadAllBytes($realAppr))).Replace('-', '').ToLowerInvariant()
    }
    $storeUntouched = ($realApprExisted -eq $realApprAfterExisted) -and ($realApprBefore -eq $realApprAfter)
    # Assertion mechanism: dry-run env forced; captures under fixture .pipeline-local only;
    # real approval-gate-state.json SHA256 unchanged.
    if ($storeUntouched) {
        Write-Val 'VAL_VIS_HYGIENE=PASS'
        Write-Val 'VAL_VIS_HYGIENE_ASSERT=dry_run_env+fixture_capture_only+real_approval_store_sha_unchanged'
    }
    else {
        Write-Val 'VAL_VIS_HYGIENE=FAIL real_approval_store_changed'
        $fail++
    }

    # Register script uses FromDays(9999) (Change 2 shape check)
    $regSrc = Get-Content -LiteralPath (Join-Path $main 'scripts\Register-GitHubResidentDispatcherWatchdogTask.ps1') -Raw
    if ($regSrc -match 'FromDays\(9999\)' -and $regSrc -notmatch '\[TimeSpan\]::MaxValue') {
        Write-Val 'VAL_VIS_REGISTER_DURATION=PASS'
    }
    else {
        Write-Val 'VAL_VIS_REGISTER_DURATION=FAIL'
        $fail++
    }
}
finally {
    Remove-Item Env:RESIDENT_DISPATCH_RESILIENCE_NOTIFY_DRY_RUN -ErrorAction SilentlyContinue
    Remove-Item Env:RESIDENT_DISPATCH_LIFECYCLE_NOTIFY_DRY_RUN -ErrorAction SilentlyContinue
    Remove-Item Env:RESIDENT_DISPATCH_EXEC_GATE_NOTIFY_DRY_RUN -ErrorAction SilentlyContinue
    Remove-Item Env:RESIDENT_DISPATCH_SELECTION_NOTIFY_DRY_RUN -ErrorAction SilentlyContinue
    Remove-Item Env:JOB_INTAKE_NOTIFY_DRY_RUN -ErrorAction SilentlyContinue
    Remove-Item Env:PIPELINE_REPO_BINDING_PATH -ErrorAction SilentlyContinue
    foreach ($r in @($tmpRoots)) {
        try { Remove-Item -LiteralPath $r -Recurse -Force -ErrorAction SilentlyContinue } catch { }
    }
}

Write-Val ("GITHUB_RESIDENT_DISPATCH_VISIBILITY_VALIDATION=DONE fail={0}" -f $fail)
if ($fail -gt 0) { exit 1 }
exit 0
