<#
.SYNOPSIS
  Opt-in resident GitHub Job dispatcher host (Watch / OneShot).

.DESCRIPTION
  Activates durable baseline + queue against origin/main Jobs and launches the
  existing SingleJob Control Plane Host for one selected Job at a time.
  Does not enable Telegram Dev Entry and does not Apply to main.
  DISPATCH-085: while a job is parked, each cycle polls the same getUpdates
  callback channel for that job's release tap only. Execution-approval
  receiving stays in the continuation. Operator must use an explicitly trusted workspace.

  DISPATCH-028: per-cycle fault isolation; error exits are non-sticky (not
  OPERATOR_SHUTDOWN). Logging never throws into the Watch loop.

.EXAMPLE
  powershell -NoProfile -ExecutionPolicy Bypass -File .\scripts\Start-GitHubResidentDispatcher.ps1 -Mode Watch -RepoRoot C:\path\to\trusted\clone
#>
[CmdletBinding()]
param(
    [ValidateSet('Watch', 'OneShot')]
    [string]$Mode = 'Watch',
    [string]$RepoRoot = '',
    [int]$IntervalSeconds = 5,
    [int]$MaxCycles = 0,
    [switch]$StopOwnedChildOnShutdown,
    # Clear shutdown flag only; does not reset baseline/queue/selection/attempts.
    [switch]$ResumeFromShutdown,
    # Seconds to wait after terminal lifecycle for notify flags before BLOCKED (default 900).
    [int]$NotifyWaitTimeoutSec = 900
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
. (Join-Path $here 'JobIntakeCommon.ps1')
. (Join-Path $here 'AgentAdapterCommon.ps1')
. (Join-Path $here 'AgentTaskBridgeCommon.ps1')
. (Join-Path $here 'GitHubResidentDispatchCommon.ps1')

# DISPATCH-029 Change 1: this process owns the resilience-notify dry-run flag.
$script:GitHubResidentDispatchResilienceNotifyDryRun = $false
if ([string]$env:RESIDENT_DISPATCH_RESILIENCE_NOTIFY_DRY_RUN -eq '1') {
    $script:GitHubResidentDispatchResilienceNotifyDryRun = $true
}

function Write-ResidentLine([string]$m) { Write-Host $m }

function Get-ResidentRepoRoot([string]$Hint) {
    if (-not [string]::IsNullOrWhiteSpace($Hint)) {
        return (Get-FinalizerNormalizedPath (Resolve-Path -LiteralPath $Hint).Path)
    }
    return (Get-FinalizerNormalizedPath (Resolve-Path -LiteralPath (Join-Path $here '..')).Path)
}

$lockPath = $null
$lockHeld = $false
$repo = $null
# DISPATCH-028: finally records error stops without stamping OPERATOR_SHUTDOWN.
$script:ResidentExitKind = 'Clean'
$script:ResidentExitReason = ''
$script:ResidentExitDetail = ''

try {
    if ($IntervalSeconds -lt 0) { throw 'IntervalSeconds must be >= 0' }
    if ($MaxCycles -lt 0) { throw 'MaxCycles must be >= 0' }
    if ($NotifyWaitTimeoutSec -le 0) { throw 'NotifyWaitTimeoutSec must be > 0' }

    # Hard deny Dev Entry on this path.
    Remove-Item Env:TELEGRAM_DEV_ENTRY_ENABLED -ErrorAction SilentlyContinue
    Remove-Item Env:TELEGRAM_PILOT_ENABLE_DEV_ENTRY -ErrorAction SilentlyContinue

    $script:GitHubResidentDispatchNotifyWaitTimeoutSec = $NotifyWaitTimeoutSec

    $repo = Get-ResidentRepoRoot -Hint $RepoRoot
    Write-ResidentLine ("GITHUB_RESIDENT_DISPATCH_REPO={0}" -f $repo)
    Write-ResidentLine ("GITHUB_RESIDENT_DISPATCH_MODE={0}" -f $Mode)
    Write-ResidentLine ("NOTIFY_WAIT_TIMEOUT_SEC={0}" -f $NotifyWaitTimeoutSec)
    Write-ResidentLine 'TELEGRAM_GETUPDATES_OWNER=CHILD_SINGLE_JOB_HOST_ONLY'
    Write-ResidentLine 'DEV_ENTRY=DISABLED'

    if (Get-Command Initialize-PipelineRepoBindingForProcess -ErrorAction SilentlyContinue) {
        $bind = Initialize-PipelineRepoBindingForProcess -RepoRoot $repo
        if (-not $bind.Ok) {
            Write-ResidentLine 'GITHUB_RESIDENT_DISPATCH_RESULT=FAILED_SAFE'
            Write-ResidentLine ("REASON=BINDING_{0}" -f $bind.Reason)
            $script:ResidentExitKind = 'Error'
            $script:ResidentExitReason = ('BINDING_' + [string]$bind.Reason)
            exit 4
        }
        Write-ResidentLine ("REPO_BINDING repo={0} source={1}" -f $bind.Repo, $bind.Source)
    }

    $id = Test-GitHubResidentDispatchRepoIdentity -RepoRoot $repo
    if (-not $id.Ok) {
        Write-ResidentLine 'GITHUB_RESIDENT_DISPATCH_RESULT=FAILED_SAFE'
        Write-ResidentLine ("REASON={0}" -f $id.Reason)
        $script:ResidentExitKind = 'Error'
        $script:ResidentExitReason = [string]$id.Reason
        exit 4
    }

    $acq = Acquire-GitHubResidentDispatchLock -RepoRoot $repo
    if (-not $acq.Ok) {
        Write-ResidentLine 'GITHUB_RESIDENT_DISPATCH_RESULT=FAILED_SAFE'
        Write-ResidentLine ("REASON={0}" -f $acq.Reason)
        $script:ResidentExitKind = 'Error'
        $script:ResidentExitReason = [string]$acq.Reason
        exit 5
    }
    $lockPath = [string]$acq.LockPath
    $lockHeld = $true
    Write-ResidentLine 'RESIDENT_LOCK=ACQUIRED'

    $act = Initialize-GitHubResidentDispatchActivation -RepoRoot $repo
    Write-ResidentLine ("ACTIVATION ok={0} reason={1} baseline_jobs={2}" -f $act.Ok, $act.Reason, $act.BaselineCount)
    if (-not $act.Ok) {
        Write-ResidentLine 'GITHUB_RESIDENT_DISPATCH_RESULT=FAILED_SAFE'
        Write-ResidentLine ("REASON={0}" -f $act.Reason)
        $script:ResidentExitKind = 'Error'
        $script:ResidentExitReason = [string]$act.Reason
        exit 4
    }

    if ($ResumeFromShutdown) {
        $res = Resume-GitHubResidentDispatchFromShutdown -RepoRoot $repo
        Write-ResidentLine ("RESUME_FROM_SHUTDOWN ok={0} reason={1}" -f $res.Ok, $res.Reason)
        if (-not $res.Ok) {
            Write-ResidentLine 'GITHUB_RESIDENT_DISPATCH_RESULT=FAILED_SAFE'
            Write-ResidentLine ("REASON={0}" -f $res.Reason)
            $script:ResidentExitKind = 'Error'
            $script:ResidentExitReason = [string]$res.Reason
            exit 4
        }
    }

    $trust = Test-GitHubResidentDispatchWorkspaceTrust -RepoRoot $repo
    Write-ResidentLine ("WORKSPACE_TRUST ok={0} reason={1}" -f $trust.Ok, $trust.Reason)
    if (-not $trust.Ok) {
        Write-ResidentLine 'GITHUB_RESIDENT_DISPATCH_RESULT=BLOCKED'
        Write-ResidentLine ("REASON={0}" -f $trust.Reason)
        $script:ResidentExitKind = 'Error'
        $script:ResidentExitReason = [string]$trust.Reason
        exit 6
    }

    # Fixture hook: force outer SCRIPT_ERROR after startup (VAL_RES_ERRSTATE).
    if ([string]$env:RESIDENT_DISPATCH_FORCE_SCRIPT_ERROR -eq '1') {
        throw 'INJECTED_SCRIPT_ERROR'
    }

    $loop = ($Mode -eq 'Watch')
    $cycle = 0
    $cycleErrorLimit = 5
    do {
        $cycle++
        Write-ResidentLine ("PHASE=CYCLE n={0}" -f $cycle)
        try {
            # Fixture hooks for VAL_RES_CYCLEISO.
            $inj = [string]$env:RESIDENT_DISPATCH_INJECT_CYCLE_ERROR
            if ($inj -eq 'always') {
                throw 'INJECTED_CYCLE_ERROR'
            }
            if ($inj -eq 'once') {
                $env:RESIDENT_DISPATCH_INJECT_CYCLE_ERROR = ''
                throw 'INJECTED_CYCLE_ERROR'
            }

            $r = Invoke-GitHubResidentDispatchCycle -RepoRoot $repo
            Write-ResidentLine ("CYCLE ok={0} reason={1} phase={2}" -f $r.Ok, $r.Reason, $r.Phase)
            if ($null -ne $r.Select) {
                $selSelected = $false
                $selReason = ''
                $selJob = ''
                if ($null -ne $r.Select.PSObject.Properties['Selected']) { $selSelected = [bool]$r.Select.Selected }
                if ($null -ne $r.Select.PSObject.Properties['Reason']) { $selReason = [string]$r.Select.Reason }
                if ($null -ne $r.Select.PSObject.Properties['JobId']) { $selJob = [string]$r.Select.JobId }
                Write-ResidentLine ("SELECT selected={0} reason={1} job={2}" -f $selSelected, $selReason, $selJob)
            }
            if ($null -ne $r.Observe) {
                $obsTerminal = $false
                $obsLife = ''
                $obsJob = ''
                if ($null -ne $r.Observe.PSObject.Properties['Terminal']) { $obsTerminal = [bool]$r.Observe.Terminal }
                if ($null -ne $r.Observe.PSObject.Properties['Lifecycle']) { $obsLife = [string]$r.Observe.Lifecycle }
                if ($null -ne $r.Observe.PSObject.Properties['JobId']) { $obsJob = [string]$r.Observe.JobId }
                if ($obsTerminal) {
                    Write-ResidentLine ("OBSERVE terminal=True lifecycle={0} job={1}" -f $obsLife, $obsJob)
                }
            }

            # Successful cycle body (even when select is empty) resets consecutive errors.
            # DISPATCH-038: SEAT_LOST is an orderly self-stop (marker already set); do not
            # treat it as a successful cycle and do not set intentional shutdown.
            if (-not $r.Ok -and [string]$r.Reason -eq 'SEAT_LOST') {
                Write-ResidentLine 'GITHUB_RESIDENT_DISPATCH_RESULT=SEAT_LOST'
                Write-ResidentLine 'REASON=SEAT_LOST'
                $script:ResidentExitKind = 'SeatLost'
                $script:ResidentExitReason = 'SEAT_LOST'
                break
            }
            [void](Set-GitHubResidentDispatchCycleErrorCount -RepoRoot $repo -Count 0)

            if (-not $r.Ok -and (Test-GitHubResidentDispatchImmediateCycleStopReason -Reason ([string]$r.Reason))) {
                Write-ResidentLine 'GITHUB_RESIDENT_DISPATCH_RESULT=BLOCKED'
                Write-ResidentLine ("REASON={0}" -f $r.Reason)
                $script:ResidentExitKind = 'Error'
                $script:ResidentExitReason = [string]$r.Reason
                exit 6
            }
        }
        catch {
            $msg = [string]$_.Exception.Message
            Write-ResidentLine ("CYCLE_ERROR message={0}" -f $msg)
            Write-GitHubResidentDispatchLog -RepoRoot $repo -Message ("CYCLE_ERROR message={0}" -f $msg)
            $stErr = Read-GitHubResidentDispatchState -RepoRoot $repo
            $prev = 0
            try { $prev = [int](Get-GitHubResidentDispatchProp $stErr 'consecutive_cycle_errors' 0) } catch { $prev = 0 }
            $next = $prev + 1
            [void](Set-GitHubResidentDispatchCycleErrorCount -RepoRoot $repo -Count $next)
            if ($next -ge $cycleErrorLimit) {
                Write-ResidentLine 'GITHUB_RESIDENT_DISPATCH_RESULT=FAILED_SAFE'
                Write-ResidentLine 'REASON=CYCLE_ERROR_LIMIT'
                try {
                    [void](Send-GitHubResidentDispatchResilienceNotice -RepoRoot $repo `
                            -Detail ('Dispatcher exiting: consecutive cycle errors reached {0}. Last: {1}' -f $next, $msg) `
                            -CaptureName 'cycle-error-limit.capture.json')
                }
                catch { }
                $script:ResidentExitKind = 'Error'
                $script:ResidentExitReason = 'CYCLE_ERROR_LIMIT'
                $script:ResidentExitDetail = $msg
                exit 1
            }
            # Continue Watch after isolated cycle fault.
        }

        $st = Read-GitHubResidentDispatchState -RepoRoot $repo
        if ([bool](Get-GitHubResidentDispatchProp $st 'shutdown' $false)) {
            Write-ResidentLine 'GITHUB_RESIDENT_DISPATCH_RESULT=SHUTDOWN'
            $script:ResidentExitKind = 'OperatorShutdown'
            break
        }

        if ($MaxCycles -gt 0 -and $cycle -ge $MaxCycles) {
            Write-ResidentLine 'GITHUB_RESIDENT_DISPATCH_RESULT=MAX_CYCLES'
            $script:ResidentExitKind = 'Clean'
            $script:ResidentExitReason = 'MAX_CYCLES'
            break
        }
        if (-not $loop) {
            Write-ResidentLine 'GITHUB_RESIDENT_DISPATCH_RESULT=ONESHOT_DONE'
            $script:ResidentExitKind = 'Clean'
            $script:ResidentExitReason = 'ONESHOT_DONE'
            break
        }
        if ($IntervalSeconds -gt 0) {
            Start-Sleep -Seconds $IntervalSeconds
        }
    } while ($true)

    exit 0
}
catch {
    Write-ResidentLine 'GITHUB_RESIDENT_DISPATCH_RESULT=FAILED_SAFE'
    Write-ResidentLine 'REASON=SCRIPT_ERROR'
    Write-ResidentLine ("DETAIL={0}" -f $_.Exception.Message)
    $script:ResidentExitKind = 'Error'
    $script:ResidentExitReason = 'SCRIPT_ERROR'
    $script:ResidentExitDetail = [string]$_.Exception.Message
    exit 1
}
finally {
    if ($lockHeld -and $lockPath -and $repo) {
        try {
            if ($script:ResidentExitKind -eq 'Error') {
                $why = $(if ([string]::IsNullOrWhiteSpace($script:ResidentExitReason)) { 'SCRIPT_ERROR' } else { $script:ResidentExitReason })
                [void](Record-GitHubResidentDispatchErrorStop -RepoRoot $repo -Reason $why `
                        -Detail $script:ResidentExitDetail -StopOwnedChild:$StopOwnedChildOnShutdown)
            }
            elseif ($script:ResidentExitKind -eq 'SeatLost') {
                # DISPATCH-038: non-sticky stop (shutdown=false); seat-lost marker already set.
                [void](Record-GitHubResidentDispatchErrorStop -RepoRoot $repo -Reason 'SEAT_LOST' `
                        -Detail 'active seat moved' -StopOwnedChild:$StopOwnedChildOnShutdown)
            }
            elseif ($script:ResidentExitKind -eq 'OperatorShutdown') {
                # Guarded Stop already stamped OPERATOR_SHUTDOWN; optionally stop owned child.
                if ($StopOwnedChildOnShutdown) {
                    $stFin = Read-GitHubResidentDispatchState -RepoRoot $repo
                    $own = Test-GitHubResidentDispatchOwnedChild -RepoRoot $repo -State $stFin
                    if ([bool]$own.Ok -and [bool]$own.Alive) {
                        try { Stop-Process -Id ([int]$own.Pid) -Force -ErrorAction SilentlyContinue } catch { }
                    }
                }
            }
            else {
                # Clean MAX_CYCLES / ONESHOT: do not stamp OPERATOR_SHUTDOWN.
                if ($StopOwnedChildOnShutdown) {
                    $stFin = Read-GitHubResidentDispatchState -RepoRoot $repo
                    $own = Test-GitHubResidentDispatchOwnedChild -RepoRoot $repo -State $stFin
                    if ([bool]$own.Ok -and [bool]$own.Alive) {
                        try { Stop-Process -Id ([int]$own.Pid) -Force -ErrorAction SilentlyContinue } catch { }
                    }
                }
            }
        }
        catch { }
        Release-GitHubResidentDispatchLock -LockPath $lockPath
        Write-ResidentLine 'RESIDENT_LOCK=RELEASED'
    }
}
