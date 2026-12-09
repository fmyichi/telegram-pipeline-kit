<#
.SYNOPSIS
  Persistent Pipeline Control Plane host (Telegram + Job Intake + Typed + Agent + Continuation).

.DESCRIPTION
  Cursor-independent Watch host for approval callbacks, Job Intake (poll + wake hint),
  typed request spool, vendor-neutral Agent Adapter Core task spool, and Pipeline-owned
  JobLifecycleContinuation (Agent terminal → Typed RUN_VALIDATION enqueue/observe).
  JobApprovalContinuation (validation success → Telegram ACTION REQUIRED).
  JobPostApprovalContinuation (trusted APPROVED → Ready Runner/Finalizer; COMPLETED via JobIntake).
  Does NOT launch Cursor, execute Jobs via arbitrary shell, or map Telegram text to shell.
  Job Intake → enqueue Agent Task START_TASK only (never Cursor CLI).
  Typed requests → scripts/Invoke-TypedExecutor.ps1 only.
  Agent tasks → scripts/Invoke-AgentAdapterCore.ps1 only (never Cursor CLI).
  Lifecycle Continuation → Typed pending enqueue only (never invokes Typed Executor directly).
  PostApproval Continuation → existing Ready Runner only (never direct git commit/push).

  Visible Task Scheduler action (current proven):
    cmd.exe /c "<repo>\scripts\Start-PipelineControlPlaneHost.cmd"

  Proposed headless Task Scheduler action (cutover only after user approval):
    powershell.exe -NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass
      -File "<repo>\scripts\Start-PipelineControlPlaneHost.ps1" -Mode Watch -Headless

.NOTES
  Single-instance via .pipeline-local/control-plane-host.lock
  Health: .pipeline-local/control-plane-host-health.json
  Logs: .pipeline-local/logs/control-plane-host.log (rotated ~1 MiB)
#>
[CmdletBinding()]
param(
    [ValidateSet('Watch', 'OneShot')]
    [string]$Mode = 'Watch',
    [string]$RepoRoot = '',
    [int]$LongPollSeconds = 25,
    [int]$IntervalSeconds = 2,
    [int]$MaxCycles = 0,
    [switch]$Headless,
    [switch]$LocalValidation,
    # Optional deny-only single-Job narrowing (both required together; grants no approval).
    [string]$SingleJobId = '',
    [string]$ExpectedLiveContentHash = '',
    # Finite wall-clock budget when scope is active (seconds). <=0 rejected while scoped.
    [int]$SingleJobMaxRuntimeSec = 3600,
    # Opt-in: after selected Job is AWAITING_APPROVAL (Agent/Typed done, approval notified),
    # keep Receive+PAC past development deadline until existing approval expires_at.
    # Requires active single-Job scope. Does not extend/reset the development deadline.
    [switch]$SingleJobApprovalWait
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$here = Split-Path -Parent $PSCommandPath
$rbCommon = Join-Path $here 'RepoBindingCommon.ps1'
if (Test-Path -LiteralPath $rbCommon) { . $rbCommon }
. (Join-Path $here 'ApprovalGateCommon.ps1')
. (Join-Path $here 'PipelineFinalizerCommon.ps1')
. (Join-Path $here 'PipelineControlPlaneHostCommon.ps1')
. (Join-Path $here 'SingleJobExecutionScopeCommon.ps1')
. (Join-Path $here 'TypedExecutorBridgeCommon.ps1')
. (Join-Path $here 'AgentTaskBridgeCommon.ps1')
. (Join-Path $here 'JobIntakeCommon.ps1')
. (Join-Path $here 'JobLifecycleContinuationCommon.ps1')
. (Join-Path $here 'JobApprovalContinuationCommon.ps1')
. (Join-Path $here 'ReadyFinalizerRunnerCommon.ps1')
. (Join-Path $here 'JobPostApprovalContinuationCommon.ps1')
. (Join-Path $here 'AgentAdapterCommon.ps1')
. (Join-Path $here 'TelegramDevEntryCommon.ps1')

function Write-HostLine([string]$m) { Write-Host $m }

function Get-RepoRoot([string]$Hint) {
    if (-not [string]::IsNullOrWhiteSpace($Hint)) {
        return (Get-FinalizerNormalizedPath (Resolve-Path -LiteralPath $Hint).Path)
    }
    return (Get-FinalizerNormalizedPath (Resolve-Path -LiteralPath (Join-Path $here '..')).Path)
}

# Build receiver child argv from current scope snapshot (deny-only; never invents approval).
# Scope inactive => historical OneShot args only. Active => both -SingleJobId and -ExpectedLiveContentHash.
# Incomplete active snapshot => Ok=false and empty ArgList (caller must not start the child).
function Build-ControlPlaneHostReceiverArgumentList {
    param(
        [Parameter(Mandatory = $true)][string]$ReceiverScriptPath,
        [Parameter(Mandatory = $true)][string]$RepoRoot,
        [Parameter(Mandatory = $true)][string]$LongPollSeconds
    )
    $argList = @(
        '-NoProfile', '-ExecutionPolicy', 'Bypass',
        '-File', $ReceiverScriptPath,
        '-Mode', 'OneShot',
        '-RepoRoot', $RepoRoot,
        '-LongPollSeconds', "$LongPollSeconds"
    )
    if (-not (Get-Command Get-SingleJobExecutionScopeSnapshot -ErrorAction SilentlyContinue)) {
        # Opt-in only when not in selected-job callback-only mode.
        $devEntryEnv = [string]$env:TELEGRAM_DEV_ENTRY_ENABLED
        if ($devEntryEnv -eq '1' -or $devEntryEnv -eq 'true' -or $devEntryEnv -eq 'TRUE') {
            $argList += '-EnableDevEntry'
        }
        return [pscustomobject]@{ Ok = $true; Reason = ''; ArgList = $argList }
    }
    $snap = Get-SingleJobExecutionScopeSnapshot
    if (-not [bool]$snap.Active) {
        $devEntryEnv = [string]$env:TELEGRAM_DEV_ENTRY_ENABLED
        if ($devEntryEnv -eq '1' -or $devEntryEnv -eq 'true' -or $devEntryEnv -eq 'TRUE') {
            $argList += '-EnableDevEntry'
        }
        return [pscustomobject]@{ Ok = $true; Reason = ''; ArgList = $argList }
    }
    $jobId = [string]$snap.JobId
    $hash = [string]$snap.ExpectedLiveContentHash
    if ([string]::IsNullOrWhiteSpace($jobId) -or [string]::IsNullOrWhiteSpace($hash)) {
        return [pscustomobject]@{
            Ok      = $false
            Reason  = 'SINGLE_JOB_SCOPE_INCOMPLETE'
            ArgList = @()
        }
    }
    # Selected mode: keep callback-only fail-closed; never combine with EnableDevEntry.
    $argList += @('-SingleJobId', $jobId)
    $argList += @('-ExpectedLiveContentHash', $hash)
    return [pscustomobject]@{ Ok = $true; Reason = ''; ArgList = $argList }
}

function Invoke-ControlPlaneHostOwnedPowerShellWait {
    <#
      Start powershell.exe with ArgList and wait at most WaitSec (ownership = Process handle).
      On wait expiry, Kill the handle we started and require exit confirmation.
      Does not use taskkill /T. Descendants are not claimed.
    #>
    param(
        [Parameter(Mandatory = $true)][string[]]$ArgList,
        [Parameter(Mandatory = $true)][string]$WorkingDirectory,
        [Parameter(Mandatory = $true)][int]$WaitSec
    )
    if ($WaitSec -lt 0) { $WaitSec = 0 }
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = 'powershell.exe'
    $psi.Arguments = (($ArgList | ForEach-Object {
                if ($_ -match '\s') { '"{0}"' -f ($_ -replace '"', '\"') } else { $_ }
            }) -join ' ')
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.CreateNoWindow = $true
    $psi.WorkingDirectory = $WorkingDirectory
    $proc = New-Object System.Diagnostics.Process
    $proc.StartInfo = $psi
    [void]$proc.Start()
    $stdoutTask = $proc.StandardOutput.ReadToEndAsync()
    $stderrTask = $proc.StandardError.ReadToEndAsync()
    $waitMs = [Math]::Max(1, $WaitSec) * 1000
    $exited = $proc.WaitForExit($waitMs)
    $code = -1
    $text = ''
    $stopUnconfirmed = $false
    if (-not $exited) {
        try { $proc.Kill() } catch { }
        $confirmed = $proc.WaitForExit(2000)
        if (-not $confirmed) { $stopUnconfirmed = $true }
        $code = 124
    }
    else {
        try { $code = [int]$proc.ExitCode } catch { $code = 1 }
    }
    $outPart = ''
    $errPart = ''
    try { $outPart = [string]$stdoutTask.Result } catch { }
    try { $errPart = [string]$stderrTask.Result } catch { }
    $text = (($outPart, $errPart | ForEach-Object { $_ }) -join "`n")
    try { $proc.Dispose() } catch { }
    return [pscustomobject]@{
        ExitCode         = $code
        Output           = $text
        TimedOut         = (-not $exited)
        StopUnconfirmed  = $stopUnconfirmed
        Ok               = (-not $stopUnconfirmed)
    }
}

if ($LocalValidation) {
    $val = Join-Path $here 'Invoke-PipelineControlPlaneHostValidation.ps1'
    & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $val
    exit $LASTEXITCODE
}

$lockHeld = $false
$lockPath = $null
$healthPath = $null
$logPath = $null
$repo = $null

try {
    if ($LongPollSeconds -lt 0) { throw 'LongPollSeconds must be >= 0' }
    if ($IntervalSeconds -lt 0) { throw 'IntervalSeconds must be >= 0' }
    if ($MaxCycles -lt 0) { throw 'MaxCycles must be >= 0' }

    $repo = Get-RepoRoot -Hint $RepoRoot
    $consoleMode = $(if ($Headless) { 'headless' } else { 'visible' })
    Write-HostLine ("CONTROL_PLANE_HOST_REPO={0}" -f $repo)
    Write-HostLine ("CONTROL_PLANE_HOST_MODE={0}" -f $Mode)
    Write-HostLine ("CONTROL_PLANE_HOST_CONSOLE={0}" -f $consoleMode)
    Write-HostLine 'CURSOR_OWNED_RECEIVER=NO'
    Write-HostLine 'AI_VENDOR_REQUIRED=NO'
    Write-HostLine 'PROCESS_BOUNDARY=INDEPENDENT_CONTROL_PLANE_HOST'

    $scopeRuntime = $SingleJobMaxRuntimeSec
    $scopeSet = Set-SingleJobExecutionScope -JobId $SingleJobId -ExpectedLiveContentHash $ExpectedLiveContentHash `
        -MaxRuntimeSec $scopeRuntime
    if (-not $scopeSet.Ok) {
        Write-HostLine 'CONTROL_PLANE_HOST_RESULT=FAILED_SAFE'
        Write-HostLine ("REASON={0}" -f $scopeSet.Reason)
        exit 4
    }
    $scopeSnap = Get-SingleJobExecutionScopeSnapshot
    Write-HostLine ("SINGLE_JOB_SCOPE_ACTIVE={0}" -f $scopeSnap.Active)
    if ($scopeSnap.Active) {
        Write-HostLine ("SINGLE_JOB_SCOPE_JOB_ID={0}" -f $scopeSnap.JobId)
        Write-HostLine 'SINGLE_JOB_SCOPE_HASH_BOUND=True'
        Write-HostLine ("SINGLE_JOB_MAX_RUNTIME_SEC={0}" -f $scopeSnap.MaxRuntimeSec)
        Write-HostLine ("SINGLE_JOB_DEADLINE_UTC={0}" -f $scopeSnap.DeadlineUtc)
    }
    if ($SingleJobApprovalWait) {
        $opt = Set-SingleJobExecutionScopeApprovalWaitOptIn -Enabled $true
        if (-not [bool]$opt.Ok) {
            Write-HostLine 'CONTROL_PLANE_HOST_RESULT=FAILED_SAFE'
            Write-HostLine ("REASON={0}" -f $opt.Reason)
            exit 4
        }
        Write-HostLine 'SINGLE_JOB_APPROVAL_WAIT_OPT_IN=True'
    }
    else {
        Write-HostLine 'SINGLE_JOB_APPROVAL_WAIT_OPT_IN=False'
    }

    if (Get-Command Initialize-PipelineRepoBindingForProcess -ErrorAction SilentlyContinue) {
        $bind = Initialize-PipelineRepoBindingForProcess -RepoRoot $repo
        if (-not $bind.Ok) {
            Write-HostLine 'CONTROL_PLANE_HOST_RESULT=FAILED_SAFE'
            Write-HostLine ("REASON=BINDING_{0}" -f $bind.Reason)
            exit 4
        }
        Write-HostLine ("REPO_BINDING repo={0} source={1}" -f $bind.Repo, $bind.Source)
    }

    $id = Get-FinalizerRepoIdentity -RepoRoot $repo
    if (-not $id.Ok -or $id.Identity -ne $script:PipelineFinalizerExpectedRepo) {
        Write-HostLine 'CONTROL_PLANE_HOST_RESULT=FAILED_SAFE'
        Write-HostLine 'REASON=REPO_IDENTITY_MISMATCH'
        exit 4
    }

    $foreign = Test-SingleJobExecutionScopeForeignActiveWorker -RepoRoot $repo
    if ([bool]$foreign.Blocked) {
        Write-HostLine 'CONTROL_PLANE_HOST_RESULT=FAILED_SAFE'
        Write-HostLine 'REASON=FOREIGN_ACTIVE_WORKER'
        exit 5
    }

    # Scoped Host: read-only pre-cycle intake eligibility (canonical tip + adapter/paths/hash).
    # Fail closed without waiting out the development deadline. No fetch / place / enqueue here.
    if ($scopeSnap.Active) {
        if (-not (Get-Command Test-SingleJobExecutionScopePreLaunchIntakeEligibility -ErrorAction SilentlyContinue)) {
            Write-HostLine 'CONTROL_PLANE_HOST_RESULT=FAILED_SAFE'
            Write-HostLine 'REASON=SINGLE_JOB_PRELAUNCH_HELPER_MISSING'
            exit 4
        }
        $preLaunch = Test-SingleJobExecutionScopePreLaunchIntakeEligibility -RepoRoot $repo
        Write-HostLine ("SINGLE_JOB_PRELAUNCH_OK={0} reason={1}" -f [bool]$preLaunch.Ok, [string]$preLaunch.Reason)
        if (-not [bool]$preLaunch.Ok -or -not [bool]$preLaunch.Dispatch) {
            $why = [string]$preLaunch.Reason
            if ([string]::IsNullOrWhiteSpace($why)) { $why = 'PRELAUNCH_NOT_ELIGIBLE' }
            Write-HostLine 'CONTROL_PLANE_HOST_RESULT=FAILED_SAFE'
            Write-HostLine ("REASON=SINGLE_JOB_PRELAUNCH_{0}" -f $why)
            exit 4
        }
    }

    $lockPath = Get-ControlPlaneHostLockPath -Repo $repo
    $healthPath = Get-ControlPlaneHostHealthPath -Repo $repo
    $logPath = Get-ControlPlaneHostLogPath -Repo $repo

    Write-ControlPlaneHostHealth -Path $healthPath -Status 'STARTING' -Detail 'acquiring_lock' -ConsoleMode $consoleMode
    Write-ControlPlaneHostLog -Path $logPath -Message ("HOST_STARTING console={0}" -f $consoleMode)

    $acq = Acquire-ControlPlaneHostLock -LockPath $lockPath
    if (-not $acq.Ok) {
        Write-HostLine 'CONTROL_PLANE_HOST_RESULT=FAILED_SAFE'
        Write-HostLine ("REASON={0}" -f $acq.Reason)
        Write-ControlPlaneHostHealth -Path $healthPath -Status 'STOPPED' -Detail $acq.Reason -ConsoleMode $consoleMode
        Write-ControlPlaneHostLog -Path $logPath -Message ("HOST_REFUSED {0}" -f $acq.Reason)
        exit 5
    }
    $lockHeld = $true
    Write-HostLine 'LOCK=ACQUIRED'
    Write-ControlPlaneHostLog -Path $logPath -Message ("LOCK_ACQUIRED pid={0}" -f $PID)

    $recv = Join-Path $repo 'scripts\Receive-TelegramApprovals.ps1'
    $normRepo = Get-FinalizerNormalizedPath $repo
    $normRecv = Get-FinalizerNormalizedPath (Resolve-Path -LiteralPath $recv).Path
    $prefix = $normRepo + [System.IO.Path]::DirectorySeparatorChar
    if (-not $normRecv.StartsWith($prefix, [System.StringComparison]::OrdinalIgnoreCase)) {
        throw 'RECEIVER_OUTSIDE_REPO'
    }

    Write-ControlPlaneHostHealth -Path $healthPath -Status 'RUNNING' -Detail 'receive_loop' -ConsoleMode $consoleMode
    Write-ControlPlaneHostLog -Path $logPath -Message ("HOST_RUNNING mode={0} console={1} long_poll={2} interval={3}" -f $Mode, $consoleMode, $LongPollSeconds, $IntervalSeconds)

    $cycle = 0
    $loop = ($Mode -eq 'Watch')
    do {
        $cycle++
        Write-HostLine ("PHASE=RECEIVE cycle={0}" -f $cycle)
        $recvWaitSec = $LongPollSeconds
        $skipRecv = $false
        if (Get-Command Get-SingleJobExecutionScopeCappedWaitSec -ErrorAction SilentlyContinue) {
            if (Test-SingleJobExecutionScopeActive) {
                $recvCap = Get-SingleJobExecutionScopeCappedWaitSec -RequestedSec ([Math]::Max(0, $LongPollSeconds))
                if (-not [bool]$recvCap.Ok) {
                    Write-HostLine ("RECV=SKIPPED_SCOPE_DEADLINE reason={0}" -f $recvCap.Reason)
                    Write-ControlPlaneHostLog -Path $logPath -Message ("RECV_SKIPPED {0}" -f $recvCap.Reason)
                    $skipRecv = $true
                    $recvWaitSec = 0
                }
                else {
                    $recvWaitSec = [int]$recvCap.WaitSec
                }
            }
        }
        $code = 0
        $text = ''
        if (-not $skipRecv) {
            $built = Build-ControlPlaneHostReceiverArgumentList `
                -ReceiverScriptPath $recv -RepoRoot $repo -LongPollSeconds "$recvWaitSec"
            if (-not [bool]$built.Ok) {
                Write-HostLine 'RECV=SKIPPED_SCOPE_INCOMPLETE'
                Write-HostLine ("REASON={0}" -f $built.Reason)
                Write-ControlPlaneHostLog -Path $logPath -Message ("RECV_SKIPPED {0}" -f $built.Reason)
                Write-HostLine 'CONTROL_PLANE_HOST_RESULT=FAILED_SAFE'
                Write-ControlPlaneHostHealth -Path $healthPath -Status 'STOPPED' -Detail $built.Reason -ConsoleMode $consoleMode
                exit 4
            }
            $argList = @($built.ArgList)
            # Scope active: bound wait to remaining deadline. Inactive: historical unbounded & wait.
            if (Test-SingleJobExecutionScopeActive) {
                # Host-side grace: LongPollSec + 5s, still capped by remaining budget already applied to recvWaitSec.
                $hostWait = $recvWaitSec + 5
                $cap2 = Get-SingleJobExecutionScopeCappedWaitSec -RequestedSec $hostWait
                if ([bool]$cap2.Ok) { $hostWait = [int]$cap2.WaitSec }
                else { $hostWait = [Math]::Max(1, $recvWaitSec) }
                $recvRun = Invoke-ControlPlaneHostOwnedPowerShellWait -ArgList $argList `
                    -WorkingDirectory $repo -WaitSec $hostWait
                $code = [int]$recvRun.ExitCode
                $text = [string]$recvRun.Output
                if ([bool]$recvRun.StopUnconfirmed) {
                    Write-HostLine 'RECV=STOP_UNCONFIRMED'
                    Write-ControlPlaneHostLog -Path $logPath -Message 'RECV_STOP_UNCONFIRMED'
                    Write-HostLine 'CONTROL_PLANE_HOST_RESULT=FAILED_SAFE'
                    Write-ControlPlaneHostHealth -Path $healthPath -Status 'STOPPED' -Detail 'RECV_STOP_UNCONFIRMED' -ConsoleMode $consoleMode
                    exit 6
                }
            }
            else {
                $prev = $ErrorActionPreference
                $ErrorActionPreference = 'Continue'
                $out = & powershell.exe @argList 2>&1
                $code = $LASTEXITCODE
                $ErrorActionPreference = $prev
                $text = (($out | ForEach-Object { $_.ToString() }) -join "`n")
            }
            foreach ($line in @($text -split "`r?`n")) {
                if ($line -match '^(APPROVAL_RECV_|CALLBACK|UPDATES_PROCESSED=|ANSWER_CALLBACK=|EDIT_MESSAGE|APPROVAL_RECV_SELECTED)') {
                    Write-HostLine ("RECV: {0}" -f $line)
                    Write-ControlPlaneHostLog -Path $logPath -Message ("RECV {0}" -f $line)
                }
            }
        }

        # Opt-in transition: AWAITING_APPROVAL + Agent/Typed success + notified + idle spools.
        if ((Test-SingleJobExecutionScopeApprovalWaitOptIn) -and -not (Test-SingleJobExecutionScopeApprovalWaitActive)) {
            $enter = Enter-SingleJobExecutionScopeApprovalWait -RepoRoot $repo
            if ([bool]$enter.Ok -and [bool]$enter.Entered) {
                Write-HostLine ("SINGLE_JOB_APPROVAL_WAIT=ENTERED expires_utc={0}" -f $enter.ExpiresUtc)
                Write-ControlPlaneHostLog -Path $logPath -Message ("SINGLE_JOB_APPROVAL_WAIT_ENTERED expires_utc={0}" -f $enter.ExpiresUtc)
            }
        }

        $scopeStop = $false
        $scopeStopReason = ''
        if (Get-Command Update-SingleJobExecutionScopeDispatchGate -ErrorAction SilentlyContinue) {
            $gate = Update-SingleJobExecutionScopeDispatchGate -RepoRoot $repo
            if ([bool]$gate.Stop) {
                $scopeStop = $true
                $scopeStopReason = [string]$gate.Reason
                Write-HostLine ("SINGLE_JOB_STOP_DISPATCH=True reason={0}" -f $scopeStopReason)
                Write-ControlPlaneHostLog -Path $logPath -Message ("SINGLE_JOB_STOP_DISPATCH {0}" -f $scopeStopReason)
            }
            else {
                $foreign = Test-SingleJobExecutionScopeForeignActiveWorker -RepoRoot $repo
                if ([bool]$foreign.Blocked) {
                    $scopeStop = $true
                    $scopeStopReason = [string]$foreign.Reason
                    Set-SingleJobExecutionScopeStopDispatch -Reason $scopeStopReason
                    Write-HostLine ("SINGLE_JOB_STOP_DISPATCH=True reason={0}" -f $scopeStopReason)
                    Write-ControlPlaneHostLog -Path $logPath -Message ("SINGLE_JOB_STOP_DISPATCH {0}" -f $scopeStopReason)
                }
            }
        }
        $waitPlan = Get-SingleJobExecutionScopeApprovalWaitCyclePlan
        if ([string]$waitPlan.Mode -eq 'APPROVAL_WAIT') {
            Write-HostLine 'SINGLE_JOB_APPROVAL_WAIT_PHASE=True'
        }
        if ($scopeStop -and ($scopeStopReason -match '^(DEADLINE_|TERMINAL_|APPROVAL_WAIT_|APPROVAL_REJECTED|APPROVAL_MISSING|APPROVAL_HASH_MISMATCH)')) {
            if (Get-Command Stop-AgentTaskBridgeOwnedActiveWorker -ErrorAction SilentlyContinue) {
                $ownedStop = Stop-AgentTaskBridgeOwnedActiveWorker -RepoRoot $repo -Reason $scopeStopReason
                Write-HostLine ("OWNED_CHILD_STOP ok={0} status={1} reason={2} exited={3}" -f `
                        $ownedStop.Ok, $ownedStop.Status, $ownedStop.Reason, $ownedStop.Exited)
                Write-ControlPlaneHostLog -Path $logPath -Message ("OWNED_CHILD_STOP ok={0} status={1} reason={2} exited={3}" -f `
                        $ownedStop.Ok, $ownedStop.Status, $ownedStop.Reason, $ownedStop.Exited)
                $skipReasons = @('NO_ACTIVE', 'OWNERSHIP_EVIDENCE_INCOMPLETE', 'FOREIGN_ACTIVE',
                    'PROCESS_START_TIME_MISMATCH', 'PROCESS_ENTRY_MISMATCH', 'PROCESS_REQUEST_MISMATCH',
                    'PROCESS_CMDLINE_UNAVAILABLE', 'PROCESS_START_TIME_UNAVAILABLE', 'OWNERSHIP_START_TIME_UNPARSEABLE')
                if (-not [bool]$ownedStop.Ok -and [string]$ownedStop.Status -eq 'STOP_UNCONFIRMED') {
                    Write-HostLine 'CONTROL_PLANE_HOST_RESULT=FAILED_SAFE'
                    Write-HostLine 'REASON=OWNED_CHILD_STOP_UNCONFIRMED'
                    Write-ControlPlaneHostHealth -Path $healthPath -Status 'STOPPED' -Detail 'OWNED_CHILD_STOP_UNCONFIRMED' -ConsoleMode $consoleMode
                    exit 6
                }
                if (-not [bool]$ownedStop.Ok -and [string]$ownedStop.Status -eq 'STOP_FAILED') {
                    Write-HostLine 'CONTROL_PLANE_HOST_RESULT=FAILED_SAFE'
                    Write-HostLine 'REASON=OWNED_CHILD_STOP_FAILED'
                    Write-ControlPlaneHostHealth -Path $healthPath -Status 'STOPPED' -Detail 'OWNED_CHILD_STOP_FAILED' -ConsoleMode $consoleMode
                    exit 6
                }
                if (-not [bool]$ownedStop.Ok -and ($skipReasons -notcontains [string]$ownedStop.Reason) -and
                    [string]$ownedStop.Status -ne 'SKIPPED') {
                    Write-HostLine 'CONTROL_PLANE_HOST_RESULT=FAILED_SAFE'
                    Write-HostLine ("REASON=OWNED_CHILD_STOP_{0}" -f $ownedStop.Status)
                    Write-ControlPlaneHostHealth -Path $healthPath -Status 'STOPPED' -Detail ([string]$ownedStop.Reason) -ConsoleMode $consoleMode
                    exit 6
                }
            }
        }

        # Job Intake: authoritative poll (+ optional wake hint). Fail-closed; never blocks receive.
        # Approval-wait phase: do not enqueue / re-intake (Receive+PAC only).
        $intakeInfo = $null
        try {
            Write-HostLine ("PHASE=JOB_INTAKE cycle={0}" -f $cycle)
            if ($scopeStop -or -not [bool]$waitPlan.RunJobIntake) {
                $skipReason = $(if ($scopeStop) { $scopeStopReason } else { 'APPROVAL_WAIT_SKIP' })
                $intake = [pscustomobject]@{
                    Status = 'IDLE'; Reason = $skipReason; JobId = ''; RequestId = ''
                    OriginSha = ''; WakeConsumed = $false; Enqueued = $false
                }
            }
            else {
            $intake = Invoke-JobIntakeCycle -RepoRoot $repo
            }
            $intakeInfo = @{
                last_job_id     = [string]$intake.JobId
                last_request_id = [string]$intake.RequestId
                last_status     = [string]$intake.Status
                last_reason     = [string]$intake.Reason
                origin_sha      = [string]$intake.OriginSha
                wake_consumed   = [bool]$intake.WakeConsumed
                enqueued        = [bool]$intake.Enqueued
            }
            if ($intake.Enqueued -or $intake.Status -notin @('IDLE', 'REPLAY')) {
                Write-HostLine ("JOB_INTAKE status={0} reason={1} job_id={2} request_id={3}" -f `
                        $intake.Status, $intake.Reason, $intake.JobId, $intake.RequestId)
                Write-ControlPlaneHostLog -Path $logPath -Message ("JOB_INTAKE status={0} reason={1} job_id={2} request_id={3}" -f `
                        $intake.Status, $intake.Reason, $intake.JobId, $intake.RequestId)
            }
            else {
                Write-HostLine 'JOB_INTAKE=IDLE'
            }
        }
        catch {
            Write-HostLine 'JOB_INTAKE=FAILED_SAFE'
            Write-HostLine ("JOB_INTAKE_DETAIL={0}" -f $_.Exception.Message)
            Write-ControlPlaneHostLog -Path $logPath -Message ("JOB_INTAKE_FAILED_SAFE {0}" -f $_.Exception.Message)
            $intakeInfo = @{
                last_job_id     = ''
                last_request_id = ''
                last_status     = 'FAILED'
                last_reason     = 'INTAKE_CYCLE_EXCEPTION'
                origin_sha      = ''
                wake_consumed   = $false
                enqueued        = $false
            }
        }

        $bridgeInfo = $null
        try {
            Write-HostLine ("PHASE=TYPED_BRIDGE cycle={0}" -f $cycle)
            if (-not [bool]$waitPlan.RunTypedBridge) {
                $bridge = [pscustomobject]@{
                    RequestId = ''; Status = 'IDLE'; Reason = 'APPROVAL_WAIT_SKIP'; Claimed = $false; Recovered = 0
                }
            }
            else {
                $bridge = Invoke-TypedExecutorBridgeCycle -RepoRoot $repo -TimeoutSec 120
            }
            $bridgeInfo = @{
                last_request_id = [string]$bridge.RequestId
                last_status     = [string]$bridge.Status
                last_reason     = [string]$bridge.Reason
                claimed         = [bool]$bridge.Claimed
                recovered       = [int]$bridge.Recovered
            }
            if ($bridge.Claimed) {
                Write-HostLine ("TYPED_BRIDGE status={0} reason={1} request_id={2}" -f $bridge.Status, $bridge.Reason, $bridge.RequestId)
                Write-ControlPlaneHostLog -Path $logPath -Message ("TYPED_BRIDGE status={0} reason={1} request_id={2}" -f $bridge.Status, $bridge.Reason, $bridge.RequestId)
            }
            else {
                Write-HostLine 'TYPED_BRIDGE=IDLE'
            }
        }
        catch {
            # Typed bridge failure must not kill approval receive loop.
            Write-HostLine 'TYPED_BRIDGE=FAILED_SAFE'
            Write-HostLine ("TYPED_BRIDGE_DETAIL={0}" -f $_.Exception.Message)
            Write-ControlPlaneHostLog -Path $logPath -Message ("TYPED_BRIDGE_FAILED_SAFE {0}" -f $_.Exception.Message)
            $bridgeInfo = @{
                last_request_id = ''
                last_status     = 'FAILED'
                last_reason     = 'BRIDGE_CYCLE_EXCEPTION'
                claimed         = $false
                recovered       = 0
            }
        }

        # Agent Task bridge: nonblocking child + poll so Telegram/Typed keep cycling.
        $agentInfo = $null
        try {
            Write-HostLine ("PHASE=AGENT_BRIDGE cycle={0}" -f $cycle)
            if (-not [bool]$waitPlan.RunAgentBridge) {
                $agent = [pscustomobject]@{
                    RequestId = ''; Status = 'IDLE'; Reason = 'APPROVAL_WAIT_SKIP'
                    Claimed = $false; InFlight = $false; Recovered = 0
                }
            }
            else {
                $agent = Invoke-AgentTaskBridgeCycle -RepoRoot $repo -TimeoutSec 600
            }
            $agentInfo = @{
                last_request_id = [string]$agent.RequestId
                last_status     = [string]$agent.Status
                last_reason     = [string]$agent.Reason
                claimed         = [bool]$agent.Claimed
                in_flight       = [bool]$agent.InFlight
                recovered       = [int]$agent.Recovered
            }
            if ($agent.Claimed) {
                Write-HostLine ("AGENT_BRIDGE status={0} reason={1} request_id={2} in_flight={3}" -f `
                        $agent.Status, $agent.Reason, $agent.RequestId, $agent.InFlight)
                Write-ControlPlaneHostLog -Path $logPath -Message ("AGENT_BRIDGE status={0} reason={1} request_id={2} in_flight={3}" -f `
                        $agent.Status, $agent.Reason, $agent.RequestId, $agent.InFlight)
            }
            else {
                Write-HostLine 'AGENT_BRIDGE=IDLE'
            }
        }
        catch {
            Write-HostLine 'AGENT_BRIDGE=FAILED_SAFE'
            Write-HostLine ("AGENT_BRIDGE_DETAIL={0}" -f $_.Exception.Message)
            Write-ControlPlaneHostLog -Path $logPath -Message ("AGENT_BRIDGE_FAILED_SAFE {0}" -f $_.Exception.Message)
            $agentInfo = @{
                last_request_id = ''
                last_status     = 'FAILED'
                last_reason     = 'BRIDGE_CYCLE_EXCEPTION'
                claimed         = $false
                in_flight       = $false
                recovered       = 0
            }
        }

        # Telegram Dev Entry: observe Agent terminal → verify/notify (Host-owned; not helper-only).
        try {
            Write-HostLine ("PHASE=TELEGRAM_DEV_ENTRY_OBSERVE cycle={0}" -f $cycle)
            $tdevBot = ''
            try { $tdevBot = [string]$env:TELEGRAM_BOT_TOKEN } catch { $tdevBot = '' }
            $tdevObs = Invoke-TelegramDevEntryHostObserveCycle -RepoRoot $repo -BotToken $tdevBot
            if ([int]$tdevObs.Observed -gt 0 -or [int]$tdevObs.Resumed -gt 0 -or [int]$tdevObs.Failed -gt 0) {
                Write-HostLine ("TELEGRAM_DEV_ENTRY_OBSERVE observed={0} resumed={1} failed={2}" -f `
                        $tdevObs.Observed, $tdevObs.Resumed, $tdevObs.Failed)
                Write-ControlPlaneHostLog -Path $logPath -Message ("TELEGRAM_DEV_ENTRY_OBSERVE observed={0} resumed={1} failed={2}" -f `
                        $tdevObs.Observed, $tdevObs.Resumed, $tdevObs.Failed)
            }
            else {
                Write-HostLine 'TELEGRAM_DEV_ENTRY_OBSERVE=IDLE'
            }
        }
        catch {
            Write-HostLine 'TELEGRAM_DEV_ENTRY_OBSERVE=FAILED_SAFE'
            Write-HostLine ("TELEGRAM_DEV_ENTRY_OBSERVE_DETAIL={0}" -f $_.Exception.Message)
            Write-ControlPlaneHostLog -Path $logPath -Message ("TELEGRAM_DEV_ENTRY_OBSERVE_FAILED_SAFE {0}" -f $_.Exception.Message)
        }

        # Advance Agent terminal → AGENT_DONE before continuation producer.
        if ([bool]$waitPlan.RunAdvanceLifecycle -and [bool]$waitPlan.RunLifecycleCont) {
            try {
                [void](Advance-JobIntakeLifecycle -RepoRoot $repo)
            }
            catch {
                Write-ControlPlaneHostLog -Path $logPath -Message ("JOB_INTAKE_ADVANCE_FAILED_SAFE {0}" -f $_.Exception.Message)
            }
        }

        # Pipeline-owned Agent→Typed continuation (enqueue RUN_VALIDATION / observe Typed).
        $contInfo = $null
        try {
            Write-HostLine ("PHASE=LIFECYCLE_CONTINUATION cycle={0}" -f $cycle)
            if (-not [bool]$waitPlan.RunLifecycleCont) {
                $cont = [pscustomobject]@{
                    JobId = ''; RequestId = ''; Status = 'IDLE'; Reason = 'APPROVAL_WAIT_SKIP'
                    Claimed = $false; Enqueued = $false; ApprovalReady = $false; Parked = 0; ActionTaken = $false
                }
            }
            else {
                $cont = Invoke-JobLifecycleContinuationCycle -RepoRoot $repo
            }
            $parkedN = 0
            try { $parkedN = [int]$cont.Parked } catch { $parkedN = 0 }
            $contInfo = @{
                last_job_id     = [string]$cont.JobId
                last_request_id = [string]$cont.RequestId
                last_status     = [string]$cont.Status
                last_reason     = [string]$cont.Reason
                claimed         = [bool]$cont.Claimed
                enqueued        = [bool]$cont.Enqueued
                approval_ready  = [bool]$cont.ApprovalReady
                parked          = $parkedN
                action_taken    = [bool]$cont.ActionTaken
            }
            # Observability: only surface mutating actions; parked APPROVAL_READY must not look "in progress".
            if ([bool]$cont.ActionTaken -or [bool]$cont.Claimed) {
                Write-HostLine ("LIFECYCLE_CONTINUATION status={0} reason={1} job_id={2} request_id={3}" -f `
                        $cont.Status, $cont.Reason, $cont.JobId, $cont.RequestId)
                Write-ControlPlaneHostLog -Path $logPath -Message ("LIFECYCLE_CONTINUATION status={0} reason={1} job_id={2} request_id={3}" -f `
                        $cont.Status, $cont.Reason, $cont.JobId, $cont.RequestId)
            }
            elseif ($parkedN -gt 0) {
                Write-HostLine ("LIFECYCLE_CONTINUATION=IDLE parked={0}" -f $parkedN)
            }
            else {
                Write-HostLine 'LIFECYCLE_CONTINUATION=IDLE'
            }
        }
        catch {
            Write-HostLine 'LIFECYCLE_CONTINUATION=FAILED_SAFE'
            Write-HostLine ("LIFECYCLE_CONTINUATION_DETAIL={0}" -f $_.Exception.Message)
            Write-ControlPlaneHostLog -Path $logPath -Message ("LIFECYCLE_CONTINUATION_FAILED_SAFE {0}" -f $_.Exception.Message)
            $contInfo = @{
                last_job_id     = ''
                last_request_id = ''
                last_status     = 'FAILED'
                last_reason     = 'CONTINUATION_CYCLE_EXCEPTION'
                claimed         = $false
                enqueued        = $false
                approval_ready  = $false
                parked          = 0
                action_taken    = $false
            }
        }

        # Pipeline-owned Validation → Telegram ACTION REQUIRED (exactly once per Job/hash).
        $apprContInfo = $null
        try {
            Write-HostLine ("PHASE=APPROVAL_CONTINUATION cycle={0}" -f $cycle)
            if (-not [bool]$waitPlan.RunApprovalCont) {
                $apc = [pscustomobject]@{
                    JobId = ''; Status = 'IDLE'; Reason = 'APPROVAL_WAIT_SKIP'; Claimed = $false; Notified = $false
                }
            }
            else {
                $apc = Invoke-JobApprovalContinuationCycle -RepoRoot $repo
            }
            $apprContInfo = @{
                last_job_id    = [string]$apc.JobId
                last_status    = [string]$apc.Status
                last_reason    = [string]$apc.Reason
                claimed        = [bool]$apc.Claimed
                notified       = [bool]$apc.Notified
            }
            if ([bool]$apc.Claimed -or [bool]$apc.Notified -or $apc.Status -in @('ACTION_REQUIRED_SENT', 'FAILED', 'BLOCKED')) {
                Write-HostLine ("APPROVAL_CONTINUATION status={0} reason={1} job_id={2}" -f `
                        $apc.Status, $apc.Reason, $apc.JobId)
                Write-ControlPlaneHostLog -Path $logPath -Message ("APPROVAL_CONTINUATION status={0} reason={1} job_id={2}" -f `
                        $apc.Status, $apc.Reason, $apc.JobId)
            }
            else {
                Write-HostLine 'APPROVAL_CONTINUATION=IDLE'
            }
            # Advance: VALIDATING + approval_ready + PENDING_APPROVAL → AWAITING_APPROVAL
            if ([bool]$waitPlan.RunApprovalCont) {
                [void](Advance-JobIntakeLifecycle -RepoRoot $repo)
            }
        }
        catch {
            Write-HostLine 'APPROVAL_CONTINUATION=FAILED_SAFE'
            Write-HostLine ("APPROVAL_CONTINUATION_DETAIL={0}" -f $_.Exception.Message)
            Write-ControlPlaneHostLog -Path $logPath -Message ("APPROVAL_CONTINUATION_FAILED_SAFE {0}" -f $_.Exception.Message)
            $apprContInfo = @{
                last_job_id = ''
                last_status = 'FAILED'
                last_reason = 'APPROVAL_CONTINUATION_EXCEPTION'
                claimed     = $false
                notified    = $false
            }
        }

        # Pipeline-owned post-approval → Ready Runner/Finalizer (exactly once; no COMPLETED send).
        $postApprInfo = $null
        try {
            Write-HostLine ("PHASE=POST_APPROVAL_CONTINUATION cycle={0}" -f $cycle)
            if (-not [bool]$waitPlan.RunPostApprovalCont) {
                $pac = [pscustomobject]@{
                    JobId = ''; Status = 'IDLE'; Reason = 'APPROVAL_WAIT_SKIP'
                    Claimed = $false; ActionTaken = $false; RunnerStarted = $false; Parked = 0
                }
            }
            else {
                $pac = Invoke-JobPostApprovalContinuationCycle -RepoRoot $repo
            }
            $parkedPac = 0
            try { $parkedPac = [int]$pac.Parked } catch { $parkedPac = 0 }
            $postApprInfo = @{
                last_job_id    = [string]$pac.JobId
                last_status    = [string]$pac.Status
                last_reason    = [string]$pac.Reason
                claimed        = [bool]$pac.Claimed
                action_taken   = [bool]$pac.ActionTaken
                runner_started = [bool]$pac.RunnerStarted
                parked         = $parkedPac
            }
            if ([bool]$pac.ActionTaken -or [bool]$pac.Claimed -or [bool]$pac.RunnerStarted `
                    -or $pac.Status -in @('VERIFIED', 'BLOCKED', 'FINALIZING', 'FAILED')) {
                Write-HostLine ("POST_APPROVAL_CONTINUATION status={0} reason={1} job_id={2}" -f `
                        $pac.Status, $pac.Reason, $pac.JobId)
                Write-ControlPlaneHostLog -Path $logPath -Message ("POST_APPROVAL_CONTINUATION status={0} reason={1} job_id={2}" -f `
                        $pac.Status, $pac.Reason, $pac.JobId)
            }
            elseif ($parkedPac -gt 0) {
                Write-HostLine ("POST_APPROVAL_CONTINUATION=IDLE parked={0}" -f $parkedPac)
            }
            else {
                Write-HostLine 'POST_APPROVAL_CONTINUATION=IDLE'
            }
            # Advance: VERIFIED + Finalizer FINALIZED/verify → COMPLETED (+ COMPLETED notify via JobIntake)
            if ([bool]$waitPlan.RunAdvanceLifecycle) {
                [void](Advance-JobIntakeLifecycle -RepoRoot $repo)
            }
        }
        catch {
            Write-HostLine 'POST_APPROVAL_CONTINUATION=FAILED_SAFE'
            Write-HostLine ("POST_APPROVAL_CONTINUATION_DETAIL={0}" -f $_.Exception.Message)
            Write-ControlPlaneHostLog -Path $logPath -Message ("POST_APPROVAL_CONTINUATION_FAILED_SAFE {0}" -f $_.Exception.Message)
            $postApprInfo = @{
                last_job_id    = ''
                last_status    = 'FAILED'
                last_reason    = 'POST_APPROVAL_CONTINUATION_EXCEPTION'
                claimed        = $false
                action_taken   = $false
                runner_started = $false
                parked         = 0
            }
        }

        # Telegram Dev Entry: formal publish after a:/r: (COMPLETED only when formal record exists).
        try {
            Write-HostLine ("PHASE=TELEGRAM_DEV_ENTRY_FORMAL_PUBLISH cycle={0}" -f $cycle)
            $tdevBot2 = ''
            try { $tdevBot2 = [string]$env:TELEGRAM_BOT_TOKEN } catch { $tdevBot2 = '' }
            $tdevPub = Invoke-TelegramDevEntryFormalPublishCycle -RepoRoot $repo -BotToken $tdevBot2
            if ([int]$tdevPub.Completed -gt 0) {
                Write-HostLine ("TELEGRAM_DEV_ENTRY_FORMAL_PUBLISH completed={0}" -f $tdevPub.Completed)
                Write-ControlPlaneHostLog -Path $logPath -Message ("TELEGRAM_DEV_ENTRY_FORMAL_PUBLISH completed={0}" -f $tdevPub.Completed)
            }
            else {
                Write-HostLine 'TELEGRAM_DEV_ENTRY_FORMAL_PUBLISH=IDLE'
            }
        }
        catch {
            Write-HostLine 'TELEGRAM_DEV_ENTRY_FORMAL_PUBLISH=FAILED_SAFE'
            Write-HostLine ("TELEGRAM_DEV_ENTRY_FORMAL_PUBLISH_DETAIL={0}" -f $_.Exception.Message)
            Write-ControlPlaneHostLog -Path $logPath -Message ("TELEGRAM_DEV_ENTRY_FORMAL_PUBLISH_FAILED_SAFE {0}" -f $_.Exception.Message)
        }

        if ($code -eq 0) {
            Write-ControlPlaneHostHealth -Path $healthPath -Status 'RUNNING' -Detail ("cycle={0} ok" -f $cycle) `
                -ConsoleMode $consoleMode -TypedBridge $bridgeInfo -AgentBridge $agentInfo -JobIntake $intakeInfo `
                -LifecycleContinuation $contInfo -ApprovalContinuation $apprContInfo `
                -PostApprovalContinuation $postApprInfo
        }
        else {
            Write-HostLine ("RECEIVE_EXIT={0}" -f $code)
            Write-ControlPlaneHostHealth -Path $healthPath -Status 'DEGRADED' -Detail ("receive_exit={0}" -f $code) `
                -ConsoleMode $consoleMode -TypedBridge $bridgeInfo -AgentBridge $agentInfo -JobIntake $intakeInfo `
                -LifecycleContinuation $contInfo -ApprovalContinuation $apprContInfo `
                -PostApprovalContinuation $postApprInfo
            Write-ControlPlaneHostLog -Path $logPath -Message ("RECEIVE_DEGRADED exit={0}" -f $code)
            if ($IntervalSeconds -gt 0) {
                $sleepSec = $IntervalSeconds
                if (Get-Command Get-SingleJobExecutionScopeCappedWaitSec -ErrorAction SilentlyContinue) {
                    $sleepCap = Get-SingleJobExecutionScopeCappedWaitSec -RequestedSec $IntervalSeconds
                    if (-not [bool]$sleepCap.Ok) { $sleepSec = 0 }
                    else { $sleepSec = [int]$sleepCap.WaitSec }
                }
                if ($sleepSec -gt 0) { Start-Sleep -Seconds $sleepSec }
            }
        }

        if ($scopeStop -and ($scopeStopReason -match '^DEADLINE_')) {
            # Approval-wait must not stop solely for development deadline (gate suppresses it).
            if (Test-SingleJobExecutionScopeApprovalWaitActive) {
                Write-HostLine ("SINGLE_JOB_APPROVAL_WAIT_IGNORE_DEV_DEADLINE=True reason={0}" -f $scopeStopReason)
            }
            else {
                Write-HostLine 'CONTROL_PLANE_HOST_RESULT=SINGLE_JOB_DEADLINE'
                break
            }
        }
        if ($scopeStop -and ($scopeStopReason -match '^TERMINAL_')) {
            Write-HostLine 'CONTROL_PLANE_HOST_RESULT=SINGLE_JOB_TERMINAL'
            break
        }
        if ($scopeStop -and ($scopeStopReason -match '^(APPROVAL_WAIT_|APPROVAL_REJECTED|APPROVAL_MISSING|APPROVAL_HASH_MISMATCH)')) {
            Write-HostLine 'CONTROL_PLANE_HOST_RESULT=SINGLE_JOB_APPROVAL_WAIT_STOP'
            Write-HostLine ("REASON={0}" -f $scopeStopReason)
            break
        }

        if ($MaxCycles -gt 0 -and $cycle -ge $MaxCycles) {
            Write-HostLine 'CONTROL_PLANE_HOST_RESULT=MAX_CYCLES'
            break
        }
        if (-not $loop) {
            Write-HostLine 'CONTROL_PLANE_HOST_RESULT=ONESHOT_DONE'
            break
        }
    } while ($true)

    Write-ControlPlaneHostHealth -Path $healthPath -Status 'STOPPED' -Detail 'clean_exit' -ConsoleMode $consoleMode
    Write-ControlPlaneHostLog -Path $logPath -Message 'HOST_STOPPED'
    exit 0
}
catch {
    Write-HostLine 'CONTROL_PLANE_HOST_RESULT=FAILED_SAFE'
    Write-HostLine 'REASON=SCRIPT_ERROR'
    Write-HostLine ("DETAIL={0}" -f $_.Exception.Message)
    if ($healthPath) {
        $cm = 'unknown'
        try { if ($Headless) { $cm = 'headless' } else { $cm = 'visible' } } catch { }
        try { Write-ControlPlaneHostHealth -Path $healthPath -Status 'STOPPED' -Detail 'script_error' -ConsoleMode $cm } catch { }
    }
    if ($logPath) {
        Write-ControlPlaneHostLog -Path $logPath -Message ("HOST_ERROR {0}" -f $_.Exception.Message)
    }
    exit 1
}
finally {
    if ($lockHeld -and $lockPath) {
        Release-ControlPlaneHostLock -LockPath $lockPath
        Write-HostLine 'LOCK_RELEASED'
    }
}
