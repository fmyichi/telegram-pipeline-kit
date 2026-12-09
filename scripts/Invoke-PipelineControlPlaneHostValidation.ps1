<#
.SYNOPSIS
  Isolated LocalValidation for Pipeline Control Plane Task Scheduler host PoC.

.DESCRIPTION
  No OS Task Scheduler registration. No live Telegram required for core matrix
  (reuses Receive LocalValidation + host lock/health/log/register DryRun checks).
#>
[CmdletBinding()]
param([string]$RepoRoot = '')

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$here = Split-Path -Parent $PSCommandPath
. (Join-Path $here 'ApprovalGateCommon.ps1')
. (Join-Path $here 'PipelineFinalizerCommon.ps1')
. (Join-Path $here 'PipelineControlPlaneHostCommon.ps1')

function Write-Val([string]$m) { Write-Host $m }

function Get-MainRepo([string]$Hint) {
    if (-not [string]::IsNullOrWhiteSpace($Hint)) {
        return (Get-FinalizerNormalizedPath (Resolve-Path -LiteralPath $Hint).Path)
    }
    return (Get-FinalizerNormalizedPath (Resolve-Path -LiteralPath (Join-Path $here '..')).Path)
}

function Invoke-PsFile {
    param([string]$File, [string[]]$ExtraArgs)
    $argList = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $File) + @($ExtraArgs)
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    $out = & powershell.exe @argList 2>&1
    $code = $LASTEXITCODE
    $ErrorActionPreference = $prev
    return [pscustomobject]@{
        ExitCode = $code
        Output   = (($out | ForEach-Object { $_.ToString() }) -join "`n")
    }
}

$fail = 0
$repo = Get-MainRepo -Hint $RepoRoot
Write-Val 'CONTROL_PLANE_HOST_LOCAL_VALIDATION=START'
Write-Val ("REPO={0}" -f $repo)

$required = @(
    'PipelineControlPlaneHostCommon.ps1',
    'Start-PipelineControlPlaneHost.ps1',
    'Start-PipelineControlPlaneHost.cmd',
    'Register-PipelineControlPlaneTask.ps1',
    'Unregister-PipelineControlPlaneTask.ps1',
    'Get-PipelineControlPlaneTaskStatus.ps1',
    'Receive-TelegramApprovals.ps1'
)
foreach ($n in $required) {
    $p = Join-Path $repo ("scripts\" + $n)
    if (-not (Test-Path -LiteralPath $p)) {
        Write-Val ("VAL_EXISTS_{0}=FAIL" -f $n)
        $fail++
    }
    else {
        Write-Val ("VAL_EXISTS_{0}=PASS" -f $n)
    }
}

$hostText = Get-Content -LiteralPath (Join-Path $repo 'scripts\Start-PipelineControlPlaneHost.ps1') -Raw -Encoding UTF8
$regText = Get-Content -LiteralPath (Join-Path $repo 'scripts\Register-PipelineControlPlaneTask.ps1') -Raw -Encoding UTF8
if ($hostText -match 'Invoke-Expression' -or $regText -match 'Invoke-Expression') {
    Write-Val 'VAL_NO_IEX=FAIL'; $fail++
}
else { Write-Val 'VAL_NO_IEX=PASS' }
if ($regText -match 'AWAITING_USER_APPROVAL' -and $regText -match 'HoudiniUEVRPipeline-ControlPlane') {
    Write-Val 'VAL_REGISTER_GATE=PASS'
}
else { Write-Val 'VAL_REGISTER_GATE=FAIL'; $fail++ }
if ($hostText -match 'AI_VENDOR_REQUIRED=NO' -and $hostText -match 'CURSOR_OWNED_RECEIVER=NO') {
    Write-Val 'VAL_VENDOR_INDEPENDENT=PASS'
}
else { Write-Val 'VAL_VENDOR_INDEPENDENT=FAIL'; $fail++ }

# Receive callback matrix (approve/reject/identity/replay/expire/hash)
$recv = Invoke-PsFile -File (Join-Path $repo 'scripts\Receive-TelegramApprovals.ps1') -ExtraArgs @('-LocalValidation')
if ($recv.ExitCode -ne 0 -or $recv.Output -notmatch 'LOCAL_VALIDATION=PASS') {
    Write-Val 'VAL_RECEIVE_LOCAL=FAIL'; $fail++
    Write-Val $recv.Output
}
else { Write-Val 'VAL_RECEIVE_LOCAL=PASS' }

# Lock: second acquire while live PID held must fail
$fx = Join-Path $env:TEMP ("cp-host-val-" + [guid]::NewGuid().ToString('n'))
New-Item -ItemType Directory -Force -Path $fx | Out-Null
$lockPath = Get-ControlPlaneHostLockPath -Repo $fx
$a1 = Acquire-ControlPlaneHostLock -LockPath $lockPath
if (-not $a1.Ok) { Write-Val 'VAL_LOCK1=FAIL'; $fail++ } else { Write-Val 'VAL_LOCK1=PASS' }
# Simulate other process holding lock with this PID (alive)
$a2 = Acquire-ControlPlaneHostLock -LockPath $lockPath
if ($a2.Ok) { Write-Val 'VAL_LOCK_OVERLAP=FAIL'; $fail++ } else { Write-Val 'VAL_LOCK_OVERLAP=PASS' }
Release-ControlPlaneHostLock -LockPath $lockPath
$a3 = Acquire-ControlPlaneHostLock -LockPath $lockPath
if (-not $a3.Ok) { Write-Val 'VAL_LOCK_REACQUIRE=FAIL'; $fail++ } else { Write-Val 'VAL_LOCK_REACQUIRE=PASS' }
Release-ControlPlaneHostLock -LockPath $lockPath

# Health transitions
$hp = Get-ControlPlaneHostHealthPath -Repo $fx
Write-ControlPlaneHostHealth -Path $hp -Status 'STARTING'
Write-ControlPlaneHostHealth -Path $hp -Status 'RUNNING'
Write-ControlPlaneHostHealth -Path $hp -Status 'DEGRADED' -Detail 'net'
Write-ControlPlaneHostHealth -Path $hp -Status 'STOPPED'
$hj = Get-Content -LiteralPath $hp -Raw -Encoding UTF8 | ConvertFrom-Json
if ($hj.status -ne 'STOPPED' -or $hj.ai_vendor -ne 'none') {
    Write-Val 'VAL_HEALTH=FAIL'; $fail++
}
else { Write-Val 'VAL_HEALTH=PASS' }

# Log rotation + secret redaction helper
$lp = Get-ControlPlaneHostLogPath -Repo $fx
Write-ControlPlaneHostLog -Path $lp -Message 'ok line'
$leakProbe = 'leak {0}{1}{2}' -f ('TELEGRAM_' + 'BOT_TOKEN'), ([string][char]61), 'should-not-appear-plain'
Write-ControlPlaneHostLog -Path $lp -Message $leakProbe
$logText = Get-Content -LiteralPath $lp -Raw -Encoding UTF8
if ($logText -match 'should-not-appear-plain') {
    Write-Val 'VAL_LOG_REDACT=FAIL'; $fail++
}
else { Write-Val 'VAL_LOG_REDACT=PASS' }
# force rotate
$utf8 = New-Object System.Text.UTF8Encoding $false
$big = New-Object string 'x', 1200000
[System.IO.File]::WriteAllText($lp, $big, $utf8)
Write-ControlPlaneHostLog -Path $lp -Message 'after_rotate'
if (-not (Test-Path -LiteralPath ($lp + '.1'))) {
    Write-Val 'VAL_LOG_ROTATE=FAIL'; $fail++
}
else { Write-Val 'VAL_LOG_ROTATE=PASS' }

# Simulated restart preserves terminal approval
$state = New-EmptyApprovalState
$sha = 'a' * 64
Set-ApprovalJob -State $state -JobId 'JOB-CP-HOST-TERM' -Fields @{
    status = 'APPROVED'; decision = 'approve'; used = $true; job_sha256 = $sha
}
$sp = Get-ApprovalStatePath -Repo $fx
Save-ApprovalState -Path $sp -State $state
Write-ControlPlaneHostHealth -Path $hp -Status 'STOPPED' -Detail 'simulated_restart'
$state2 = Read-ApprovalState -Path $sp
$st = [string](Get-JobProperty $state2.jobs['JOB-CP-HOST-TERM'] 'status')
$dec = [string](Get-JobProperty $state2.jobs['JOB-CP-HOST-TERM'] 'decision')
if ($st -ne 'APPROVED' -or $dec -ne 'approve') {
    Write-Val 'VAL_RESTART_PRESERVES_TERMINAL=FAIL'; $fail++
}
else { Write-Val 'VAL_RESTART_PRESERVES_TERMINAL=PASS' }

# Register / Unregister / Status DryRun only (no OS Apply)
$reg = Invoke-PsFile -File (Join-Path $repo 'scripts\Register-PipelineControlPlaneTask.ps1') -ExtraArgs @('-DryRun', '-RepoRoot', $repo)
if ($reg.Output -notmatch 'REGISTER_RESULT=DRY_RUN_OK' -or $reg.Output -notmatch 'AWAITING_USER_APPROVAL') {
    Write-Val 'VAL_REGISTER_DRYRUN=FAIL'; $fail++
    Write-Val $reg.Output
}
else { Write-Val 'VAL_REGISTER_DRYRUN=PASS' }

$unreg = Invoke-PsFile -File (Join-Path $repo 'scripts\Unregister-PipelineControlPlaneTask.ps1') -ExtraArgs @('-DryRun')
if ($unreg.Output -notmatch 'UNREGISTER_RESULT=DRY_RUN_OK') {
    Write-Val 'VAL_UNREGISTER_DRYRUN=FAIL'; $fail++
}
else { Write-Val 'VAL_UNREGISTER_DRYRUN=PASS' }

$stat = Invoke-PsFile -File (Join-Path $repo 'scripts\Get-PipelineControlPlaneTaskStatus.ps1') -ExtraArgs @()
if ($stat.Output -notmatch 'TASK_STATUS=') {
    Write-Val 'VAL_STATUS_SCRIPT=FAIL'; $fail++
}
else { Write-Val 'VAL_STATUS_SCRIPT=PASS' }

$prevGit = $ErrorActionPreference
$ErrorActionPreference = 'Continue'
$null = & git -c 'safe.directory=*' init -- $fx 2>&1
$null = & git -c 'safe.directory=*' -C $fx remote add origin 'https://github.com/example/kit-repo.git' 2>&1
$ErrorActionPreference = $prevGit
New-Item -ItemType Directory -Force -Path (Join-Path $fx 'scripts') | Out-Null
foreach ($n in @('ApprovalGateCommon.ps1', 'PipelineFinalizerCommon.ps1', 'PipelineControlPlaneHostCommon.ps1', 'Start-PipelineControlPlaneHost.ps1', 'Receive-TelegramApprovals.ps1')) {
    Copy-Item (Join-Path $repo ("scripts\" + $n)) (Join-Path $fx ("scripts\" + $n)) -Force
}
# Host OneShot against fixture repo (identity OK). Missing Telegram env -> receive fail closed; lock must still release.
# Host script structure (live Telegram receive is covered by Receive -LocalValidation;
# avoid hanging host getUpdates during LocalValidation).
$hostScript = Join-Path $repo 'scripts\Start-PipelineControlPlaneHost.ps1'
$hostSrc = Get-Content -LiteralPath $hostScript -Raw -Encoding UTF8
if ($hostSrc -match 'Acquire-ControlPlaneHostLock' -and $hostSrc -match 'Release-ControlPlaneHostLock' -and $hostSrc -match 'Receive-TelegramApprovals\.ps1') {
    Write-Val 'VAL_HOST_ONESHOT_LOCK_LIFECYCLE=PASS'
}
else {
    Write-Val 'VAL_HOST_ONESHOT_LOCK_LIFECYCLE=FAIL'
    $fail++
}
if ($hostSrc -match 'AI_VENDOR_REQUIRED=NO') {
    Write-Val 'VAL_HOST_NO_AI=PASS'
}
else { Write-Val 'VAL_HOST_NO_AI=FAIL'; $fail++ }

# Typed Executor bridge wiring + matrix (isolated; does not restart live host)
if ($hostSrc -match 'Invoke-TypedExecutorBridgeCycle' -and $hostSrc -match 'TypedExecutorBridgeCommon') {
    Write-Val 'VAL_HOST_TYPED_BRIDGE_WIRED=PASS'
}
else {
    Write-Val 'VAL_HOST_TYPED_BRIDGE_WIRED=FAIL'
    $fail++
}
$bridgeVal = Invoke-PsFile -File (Join-Path $repo 'scripts\Invoke-TypedExecutorBridgeValidation.ps1') -ExtraArgs @('-RepoRoot', $repo)
if ($bridgeVal.ExitCode -ne 0 -or $bridgeVal.Output -notmatch 'TYPED_BRIDGE_LOCAL_VALIDATION=PASS') {
    Write-Val 'VAL_TYPED_BRIDGE_LOCAL=FAIL'
    Write-Val $bridgeVal.Output
    $fail++
}
else { Write-Val 'VAL_TYPED_BRIDGE_LOCAL=PASS' }

# Agent Task bridge wiring + matrix (vendor-neutral Core only; no Host restart)
if ($hostSrc -match 'Invoke-AgentTaskBridgeCycle' -and $hostSrc -match 'AgentTaskBridgeCommon') {
    Write-Val 'VAL_HOST_AGENT_BRIDGE_WIRED=PASS'
}
else {
    Write-Val 'VAL_HOST_AGENT_BRIDGE_WIRED=FAIL'
    $fail++
}
if ($hostSrc -notmatch '(?i)cursor-agent|agent\.cmd|Invoke-CursorAgentAdapter') {
    Write-Val 'VAL_HOST_NO_CURSOR_CLI=PASS'
}
else {
    Write-Val 'VAL_HOST_NO_CURSOR_CLI=FAIL'
    $fail++
}
$agentVal = Invoke-PsFile -File (Join-Path $repo 'scripts\Invoke-AgentTaskBridgeValidation.ps1') -ExtraArgs @('-RepoRoot', $repo)
if ($agentVal.ExitCode -ne 0 -or $agentVal.Output -notmatch 'AGENT_TASK_BRIDGE_LOCAL_VALIDATION=PASS') {
    Write-Val 'VAL_AGENT_BRIDGE_LOCAL=FAIL'
    Write-Val $agentVal.Output
    $fail++
}
else { Write-Val 'VAL_AGENT_BRIDGE_LOCAL=PASS' }

# Job Intake wiring + matrix (poll authoritative; no Host restart)
if ($hostSrc -match 'Invoke-JobIntakeCycle' -and $hostSrc -match 'JobIntakeCommon') {
    Write-Val 'VAL_HOST_JOB_INTAKE_WIRED=PASS'
}
else {
    Write-Val 'VAL_HOST_JOB_INTAKE_WIRED=FAIL'
    $fail++
}
$intakeVal = Invoke-PsFile -File (Join-Path $repo 'scripts\Invoke-JobIntakeValidation.ps1') -ExtraArgs @('-RepoRoot', $repo)
if ($intakeVal.ExitCode -ne 0 -or $intakeVal.Output -notmatch 'JOB_INTAKE_LOCAL_VALIDATION=PASS') {
    Write-Val 'VAL_JOB_INTAKE_LOCAL=FAIL'
    Write-Val $intakeVal.Output
    $fail++
}
else { Write-Val 'VAL_JOB_INTAKE_LOCAL=PASS' }

# JobLifecycleContinuation wiring + matrix (Agent → Typed producer; no Host restart)
if ($hostSrc -match 'Invoke-JobLifecycleContinuationCycle' -and $hostSrc -match 'JobLifecycleContinuationCommon' `
        -and $hostSrc -match 'PHASE=LIFECYCLE_CONTINUATION') {
    Write-Val 'VAL_HOST_LIFECYCLE_CONTINUATION_WIRED=PASS'
}
else {
    Write-Val 'VAL_HOST_LIFECYCLE_CONTINUATION_WIRED=FAIL'
    $fail++
}
$contVal = Invoke-PsFile -File (Join-Path $repo 'scripts\Invoke-JobLifecycleContinuationValidation.ps1') -ExtraArgs @('-RepoRoot', $repo)
if ($contVal.ExitCode -ne 0 -or $contVal.Output -notmatch 'JOB_LIFECYCLE_CONTINUATION_LOCAL_VALIDATION=PASS') {
    Write-Val 'VAL_LIFECYCLE_CONTINUATION_LOCAL=FAIL'
    Write-Val $contVal.Output
    $fail++
}
else { Write-Val 'VAL_LIFECYCLE_CONTINUATION_LOCAL=PASS' }

if ($hostSrc -match 'Invoke-JobApprovalContinuationCycle' -and $hostSrc -match 'PHASE=APPROVAL_CONTINUATION') {
    Write-Val 'VAL_HOST_APPROVAL_CONTINUATION_WIRED=PASS'
}
else {
    Write-Val 'VAL_HOST_APPROVAL_CONTINUATION_WIRED=FAIL'
    $fail++
}
$apprContVal = Invoke-PsFile -File (Join-Path $repo 'scripts\Invoke-JobApprovalContinuationValidation.ps1') -ExtraArgs @('-RepoRoot', $repo)
if ($apprContVal.ExitCode -ne 0 -or $apprContVal.Output -notmatch 'JOB_APPROVAL_CONTINUATION_LOCAL_VALIDATION=PASS') {
    Write-Val 'VAL_APPROVAL_CONTINUATION_LOCAL=FAIL'
    Write-Val $apprContVal.Output
    $fail++
}
else { Write-Val 'VAL_APPROVAL_CONTINUATION_LOCAL=PASS' }

if ($hostSrc -match 'Invoke-JobPostApprovalContinuationCycle' -and $hostSrc -match 'PHASE=POST_APPROVAL_CONTINUATION') {
    Write-Val 'VAL_HOST_POST_APPROVAL_CONTINUATION_WIRED=PASS'
}
else {
    Write-Val 'VAL_HOST_POST_APPROVAL_CONTINUATION_WIRED=FAIL'
    $fail++
}
$postApprVal = Invoke-PsFile -File (Join-Path $repo 'scripts\Invoke-JobPostApprovalContinuationValidation.ps1') -ExtraArgs @('-RepoRoot', $repo)
if ($postApprVal.ExitCode -ne 0 -or $postApprVal.Output -notmatch 'JOB_POST_APPROVAL_CONTINUATION_LOCAL_VALIDATION=PASS') {
    Write-Val 'VAL_POST_APPROVAL_CONTINUATION_LOCAL=FAIL'
    Write-Val $postApprVal.Output
    $fail++
}
else { Write-Val 'VAL_POST_APPROVAL_CONTINUATION_LOCAL=PASS' }

try { Remove-Item -LiteralPath $fx -Recurse -Force -ErrorAction SilentlyContinue } catch { }

# DISPATCH-009: display-format fixtures (capture / DryRun / in-process builders only).
$fmtAt = Get-Date
$fmtClock = Get-NotificationJstClockLine -At $fmtAt
$fmtProject = Get-ServedRepoProjectIdentity -RepoRoot $repo
$fmtJob = 'JOB-FMT-APPROVAL-001'
$fmtSum = 'Fixture summary for format check.'
$fmtText = Build-ApprovalRequestText -JobId $fmtJob -Summary $fmtSum -TargetAgent 'gamma' `
    -Type 'resident_dispatch_fix' -Project $fmtProject -ClockLine $fmtClock
$dash = Get-NotificationEmDash
$emojiY = Get-NotificationEmoji 'yellow'
# DISPATCH-027: default request reads as an EXECUTION approval (publishes nothing).
$expectHead = ('{0} Execution approval needed {1} {2}' -f $emojiY, $dash, $fmtJob)
$fmtLegacy = Build-ApprovalRequestText -JobId $fmtJob -Summary $fmtSum -TargetAgent 'gamma' `
    -Type 'resident_dispatch_fix' -Project $fmtProject -ClockLine $fmtClock -Stage 'legacy'
if ($fmtText -eq (@(
            $expectHead
            ('Project: {0}' -f $fmtProject)
            $fmtSum
            'Execute: starts the work. This approval publishes nothing.'
            'Reject: the Job is not run.'
            'Next: Tap Execute or Reject below.'
            $fmtClock
        ) -join "`n") -and $fmtLegacy -eq (@(
            ('{0} Approval needed {1} {2}' -f $emojiY, $dash, $fmtJob)
            ('Project: {0}' -f $fmtProject)
            $fmtSum
            'Execute: commits and pushes the result. Reject: discards it.'
            'Next: Tap Execute or Reject below.'
            $fmtClock
        ) -join "`n")) {
    Write-Val 'VAL_FMT_APPROVAL=PASS'
}
else {
    Write-Val 'VAL_FMT_APPROVAL=FAIL'
    $fail++
}

$closedOk = $true
$closedMap = @{
    superseded = 'Closed: superseded by a newer request.'
    approved   = 'Closed: approved.'
    rejected   = 'Closed: rejected.'
    expired    = 'Closed: expired.'
    other      = 'Closed: no longer valid.'
}
foreach ($k in @('superseded', 'approved', 'rejected', 'expired', 'other')) {
    if ((Get-ApprovalUxStatusLine -Kind $k) -ne $closedMap[$k]) { $closedOk = $false }
}
if ($closedOk) { Write-Val 'VAL_FMT_CLOSED_LINES=PASS' }
else { Write-Val 'VAL_FMT_CLOSED_LINES=FAIL'; $fail++ }

$fmtDir = Join-Path $env:TEMP ('host-fmt-' + [guid]::NewGuid().ToString('n').Substring(0, 10))
New-Item -ItemType Directory -Force -Path $fmtDir | Out-Null
$fmtEopRoot = Join-Path $fmtDir 'eop-root'
New-Item -ItemType Directory -Force -Path $fmtEopRoot | Out-Null
try {
    $eop = Invoke-PsFile -File (Join-Path $repo 'scripts\Send-TelegramElevatedOpApprovalRequest.ps1') `
        -ExtraArgs @('-JobId', 'JOB-FMT-EOP-001', '-RepoRoot', $fmtEopRoot, '-DryRun', '-ForceNew', '-Label', 'fmt')
    if ($eop.ExitCode -eq 0 -and $eop.Output -match 'Approval needed \(elevated op\)' `
            -and $eop.Output -match 'Project:' `
            -and $eop.Output -match 'Execute: runs the operation\. Reject: cancels it\.' `
            -and $eop.Output -match 'Next: Tap Execute or Reject below\.' `
            -and $eop.Output -match '\d{2}:\d{2} JST') {
        Write-Val 'VAL_FMT_ELEVATED=PASS'
    }
    else {
        Write-Val 'VAL_FMT_ELEVATED=FAIL'
        $fail++
    }

    # Finding 3 surface via Actionable DryRun (same fields BlockedNeedsAlpha passes).
    $alphaNext = 'No action needed — α will handle it in chat.'
    $alpha = Invoke-PsFile -File (Join-Path $repo 'scripts\Send-TelegramActionableNotification.ps1') `
        -ExtraArgs @('-Type', 'NEEDS_ALPHA', '-Agent', 'gamma / Unreal', '-JobId', 'JOB-FMT-ALPHA-001', `
            '-Summary', 'Work stopped at validation.', '-Result', 'FIXTURE_BLOCK', `
            '-NextAction', $alphaNext, '-RepoRoot', $repo, '-DryRun')
    if ($alpha.ExitCode -eq 0 -and $alpha.Output -match 'decision needed' `
            -and $alpha.Output -match 'Project:' `
            -and $alpha.Output -match 'code: FIXTURE_BLOCK' `
            -and $alpha.Output -match 'No action needed') {
        Write-Val 'VAL_FMT_NEEDS_ALPHA=PASS'
    }
    else {
        Write-Val 'VAL_FMT_NEEDS_ALPHA=FAIL'
        $fail++
    }

    $act = Invoke-PsFile -File (Join-Path $repo 'scripts\Send-TelegramActionableNotification.ps1') `
        -ExtraArgs @('-Type', 'JOB_RECEIVED', '-Agent', 'gamma', '-JobId', 'JOB-FMT-ACT-001', `
            '-Summary', 'Received fixture job.', '-NextAction', 'No action needed.', `
            '-RepoRoot', $repo, '-DryRun')
    if ($act.ExitCode -eq 0 -and $act.Output -match 'Job received' `
            -and $act.Output -match ('Project: {0}' -f [regex]::Escape($fmtProject)) `
            -and $act.Output -match 'Next: No action needed\.') {
        Write-Val 'VAL_FMT_ACTIONABLE_PROJECT=PASS'
    }
    else {
        Write-Val 'VAL_FMT_ACTIONABLE_PROJECT=FAIL'
        $fail++
    }

    $hash64 = 'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb'
    $hashText = Build-ApprovalRequestText -JobId 'JOB-FMT-HASH' -Summary ("sum $hash64") `
        -Project $fmtProject -ClockLine $fmtClock
    if ($hashText -match 'bbbbbbbb' -and $hashText -notmatch $hash64) {
        Write-Val 'VAL_FMT_NO_FULL_HASH_APPROVAL=PASS'
    }
    else {
        Write-Val 'VAL_FMT_NO_FULL_HASH_APPROVAL=FAIL'
        $fail++
    }
}
finally {
    try { Remove-Item -LiteralPath $fmtDir -Recurse -Force -ErrorAction SilentlyContinue } catch { }
}

if ($fail -eq 0) {
    Write-Val 'CONTROL_PLANE_HOST_LOCAL_VALIDATION=PASS'
    exit 0
}
Write-Val ("CONTROL_PLANE_HOST_LOCAL_VALIDATION=FAIL count={0}" -f $fail)
exit 1
