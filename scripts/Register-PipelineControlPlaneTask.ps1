<#
.SYNOPSIS
  Register / update Pipeline Control Plane host as a Windows Task Scheduler task.

.DESCRIPTION
  Default is DryRun (prints planned definition; does NOT register).
  Real registration/update requires explicit -Apply AFTER user approval.

  LauncherMode:
    Visible  — proven cmd.exe console launcher (rollback target)
    Headless — powershell.exe -WindowStyle Hidden + -Headless (proposed cutover)

  Unchanged across modes (unless separately approved):
    Task name: HoudiniUEVRPipeline-ControlPlane
    Trigger: ONLOGON / current user
    Privilege: LIMITED / Interactive (not when logged off)
    Multi-instance: IgnoreNew (+ host file lock)

.EXAMPLE
  powershell -NoProfile -ExecutionPolicy Bypass -File .\scripts\Register-PipelineControlPlaneTask.ps1 -DryRun -LauncherMode Headless
.EXAMPLE
  powershell -NoProfile -ExecutionPolicy Bypass -File .\scripts\Register-PipelineControlPlaneTask.ps1 -Apply -LauncherMode Headless
#>
[CmdletBinding()]
param(
    [string]$RepoRoot = '',
    [string]$TaskName = 'HoudiniUEVRPipeline-ControlPlane',
    [ValidateSet('Visible', 'Headless')]
    [string]$LauncherMode = 'Visible',
    [switch]$DryRun,
    [switch]$Apply
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$here = Split-Path -Parent $PSCommandPath
. (Join-Path $here 'PipelineFinalizerCommon.ps1')

function Get-RepoRoot([string]$Hint) {
    if (-not [string]::IsNullOrWhiteSpace($Hint)) {
        return (Get-FinalizerNormalizedPath (Resolve-Path -LiteralPath $Hint).Path)
    }
    return (Get-FinalizerNormalizedPath (Resolve-Path -LiteralPath (Join-Path $here '..')).Path)
}

try {
    if (-not $Apply) { $DryRun = $true }
    if ($Apply -and $DryRun) {
        throw 'Specify only one of -DryRun or -Apply.'
    }

    $repo = Get-RepoRoot -Hint $RepoRoot

    # Stamp ExpectedRepo from the installation binding before identity compare
    # (DISPATCH-025). Registration-time init so the task only registers when the
    # clone origin matches the bound repo. ExpectedRepo is consumed solely by the
    # identity gate below (Get-FinalizerRepoIdentity vs PipelineFinalizerExpectedRepo);
    # the scheduled action argv does not embed ExpectedRepo (host re-inits on start).
    if (-not (Get-Command Initialize-PipelineRepoBindingForProcess -ErrorAction SilentlyContinue)) {
        Write-Host 'REGISTER_RESULT=FAILED'
        Write-Host 'REASON=BINDING_HELPER_MISSING'
        exit 4
    }
    $bind = Initialize-PipelineRepoBindingForProcess -RepoRoot $repo
    if (-not $bind.Ok) {
        Write-Host 'REGISTER_RESULT=FAILED'
        Write-Host ('REASON=BINDING_{0}' -f [string]$bind.Reason)
        exit 4
    }
    Write-Host ("REPO_BINDING repo={0} source={1}" -f $bind.Repo, $bind.Source)

    $id = Get-FinalizerRepoIdentity -RepoRoot $repo
    if (-not $id.Ok -or $id.Identity -ne $script:PipelineFinalizerExpectedRepo) {
        Write-Host 'REGISTER_RESULT=FAILED'
        Write-Host 'REASON=REPO_IDENTITY_MISMATCH'
        exit 4
    }

    $hostPs1 = Join-Path $repo 'scripts\Start-PipelineControlPlaneHost.ps1'
    $launcherCmd = Join-Path $repo 'scripts\Start-PipelineControlPlaneHost.cmd'
    if (-not (Test-Path -LiteralPath $hostPs1)) {
        throw ("Missing host script: {0}" -f $hostPs1)
    }
    if (-not (Test-Path -LiteralPath $launcherCmd)) {
        throw ("Missing visible launcher: {0}" -f $launcherCmd)
    }

    $user = $env:USERNAME
    if ($LauncherMode -eq 'Headless') {
        $execute = 'powershell.exe'
        # Fixed argv only — no Telegram-provided arguments.
        $arg = '-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File "' + $hostPs1 + '" -Mode Watch -Headless'
        $launcherLabel = $hostPs1
    }
    else {
        $execute = 'cmd.exe'
        $arg = '/c "' + $launcherCmd + '"'
        $launcherLabel = $launcherCmd
    }

    Write-Host ("TASK_NAME={0}" -f $TaskName)
    Write-Host 'TASK_TRIGGER=ONLOGON'
    Write-Host ("TASK_ACCOUNT={0}" -f $user)
    Write-Host 'TASK_PRIVILEGE=LIMITED'
    Write-Host 'TASK_RUN_LOGGED_OFF=NO'
    Write-Host ("TASK_REPO={0}" -f $repo)
    Write-Host ("TASK_LAUNCHER_MODE={0}" -f $LauncherMode)
    Write-Host ("TASK_LAUNCHER={0}" -f $launcherLabel)
    Write-Host ("TASK_EXECUTE={0}" -f $execute)
    Write-Host ("TASK_ARGUMENTS={0}" -f $arg)
    Write-Host ("TASK_WORKING_DIRECTORY={0}" -f $repo)
    Write-Host 'TASK_RESTART_POLICY=HOST_INTERNAL_BACKOFF_ON_NETWORK_FAIL; OS_RESTART_AT_NEXT_LOGON'
    Write-Host 'TASK_MULTI_INSTANCE=IgnoreNew+HOST_FILE_LOCK'
    Write-Host 'TASK_API=Register-ScheduledTask'
    Write-Host 'AI_VENDOR_REQUIRED=NO'
    Write-Host 'CURSOR_LAUNCH=NO'

    if ($DryRun) {
        Write-Host 'MODE=DRY_RUN'
        Write-Host 'REGISTER_RESULT=DRY_RUN_OK'
        if ($LauncherMode -eq 'Headless') {
            Write-Host 'CUTOVER_STATUS=AWAITING_USER_APPROVAL'
            Write-Host 'REGISTRATION_STATUS=AWAITING_USER_APPROVAL'
            Write-Host 'NOTE=Pass -Apply -LauncherMode Headless only after explicit cutover approval. Do not stop the current visible host until then.'
        }
        else {
            Write-Host 'REGISTRATION_STATUS=AWAITING_USER_APPROVAL'
            Write-Host 'NOTE=Pass -Apply -LauncherMode Visible only after explicit approval (rollback / initial visible register).'
        }
        exit 0
    }

    Write-Host 'MODE=APPLY'
    Write-Host 'REGISTRATION_STATUS=APPLYING'

    $action = New-ScheduledTaskAction -Execute $execute -Argument $arg -WorkingDirectory $repo
    $trigger = New-ScheduledTaskTrigger -AtLogOn -User $user
    $principal = New-ScheduledTaskPrincipal -UserId $user -LogonType Interactive -RunLevel Limited
    $settings = New-ScheduledTaskSettingsSet `
        -AllowStartIfOnBatteries `
        -DontStopIfGoingOnBatteries `
        -StartWhenAvailable `
        -MultipleInstances IgnoreNew `
        -ExecutionTimeLimit ([TimeSpan]::Zero)

    $null = Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger $trigger `
        -Principal $principal -Settings $settings -Force

    Write-Host 'REGISTER_RESULT=OK'
    Write-Host 'REGISTRATION_STATUS=REGISTERED'
    Write-Host ("TASK_LAUNCHER_MODE_APPLIED={0}" -f $LauncherMode)
    exit 0
}
catch {
    Write-Host 'REGISTER_RESULT=FAILED'
    Write-Host 'REGISTRATION_STATUS=FAILED'
    Write-Host ("DETAIL={0}" -f $_.Exception.Message)
    exit 1
}
