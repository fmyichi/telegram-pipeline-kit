<#
.SYNOPSIS
  Register / unregister the DISPATCH-028 dispatcher watchdog Scheduled Task.

.DESCRIPTION
  Interactive user session, every 5 minutes (mirrors DISPATCH-010 autostart
  conventions: not SYSTEM, not AtStartup). Never embeds -OverrideShutdown.
  Default is DryRun; -Apply registers; -Unregister removes.
#>
[CmdletBinding()]
param(
    [string]$RepoRoot = '',
    [string]$TaskName = 'HoudiniUEVRPipeline-GitHubResidentDispatcherWatchdog',
    [switch]$DryRun,
    [switch]$Apply,
    [switch]$Unregister
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$here = Split-Path -Parent $PSCommandPath
$rbCommon = Join-Path $here 'RepoBindingCommon.ps1'
if (Test-Path -LiteralPath $rbCommon) { . $rbCommon }
. (Join-Path $here 'PipelineFinalizerCommon.ps1')

function Get-RepoRoot([string]$Hint) {
    if (-not [string]::IsNullOrWhiteSpace($Hint)) {
        return (Get-FinalizerNormalizedPath (Resolve-Path -LiteralPath $Hint).Path)
    }
    return (Get-FinalizerNormalizedPath (Resolve-Path -LiteralPath (Join-Path $here '..')).Path)
}

function Get-GitHubResidentDispatcherWatchdogPowerShellExe {
    <#
      DISPATCH-039 Change 3: absolute path to powershell.exe for Task Scheduler.
      Prefer the registering host's $PSHOME; fall back to SystemRoot WindowsPowerShell.
    #>
    $fromHome = ''
    if (-not [string]::IsNullOrWhiteSpace($PSHOME)) {
        $cand = Join-Path $PSHOME 'powershell.exe'
        if (Test-Path -LiteralPath $cand) { $fromHome = (Resolve-Path -LiteralPath $cand).Path }
    }
    if (-not [string]::IsNullOrWhiteSpace($fromHome)) { return $fromHome }
    $sys = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    if (Test-Path -LiteralPath $sys) {
        return (Resolve-Path -LiteralPath $sys).Path
    }
    return 'C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe'
}

function New-GitHubResidentDispatcherWatchdogTaskPlan {
    param(
        [Parameter(Mandatory = $true)][string]$Repo,
        [Parameter(Mandatory = $true)][string]$TaskName,
        [Parameter(Mandatory = $true)][string]$User
    )
    $wdPs1 = Join-Path $Repo 'scripts\Invoke-GitHubResidentDispatcherWatchdog.ps1'
    # DISPATCH-039: full path — bare "powershell.exe" fails when Task Scheduler PATH
    # does not include WindowsPowerShell\v1.0 (0x80070002 on Main PC).
    $execute = Get-GitHubResidentDispatcherWatchdogPowerShellExe
    $arg = '-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File "' + $wdPs1 + '" -RepoRoot "' + $Repo + '"'
    return [pscustomobject]@{
        TaskName          = $TaskName
        User              = $User
        Execute           = $execute
        Arguments         = $arg
        WorkingDirectory  = $Repo
        WatchdogScript    = $wdPs1
        Trigger           = 'OnceThenRepetition5Min'
        LogonType         = 'Interactive'
        RunLevel          = 'Limited'
        MultipleInstances = 'IgnoreNew'
    }
}

try {
    $modeCount = 0
    if ($DryRun) { $modeCount++ }
    if ($Apply) { $modeCount++ }
    if ($Unregister) { $modeCount++ }
    if ($modeCount -eq 0) { $DryRun = $true; $modeCount = 1 }
    if ($modeCount -gt 1) { throw 'Specify only one of -DryRun, -Apply, or -Unregister.' }

    $repo = Get-RepoRoot -Hint $RepoRoot
    $user = $env:USERNAME

    if ($Unregister) {
        Write-Host ("TASK_NAME={0}" -f $TaskName)
        $existing = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
        if ($null -eq $existing) {
            Write-Host 'UNREGISTER_RESULT=OK'
            Write-Host 'REGISTRATION_STATUS=NOT_REGISTERED'
            exit 0
        }
        Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false
        Write-Host 'UNREGISTER_RESULT=OK'
        Write-Host 'REGISTRATION_STATUS=UNREGISTERED'
        exit 0
    }

    if (Get-Command Initialize-PipelineRepoBindingForProcess -ErrorAction SilentlyContinue) {
        $bind = Initialize-PipelineRepoBindingForProcess -RepoRoot $repo
        if (-not $bind.Ok) {
            Write-Host 'REGISTER_RESULT=FAILED'
            Write-Host ('REASON=BINDING_{0}' -f [string]$bind.Reason)
            exit 4
        }
        Write-Host ("REPO_BINDING repo={0} source={1}" -f $bind.Repo, $bind.Source)
    }

    $id = Get-FinalizerRepoIdentity -RepoRoot $repo
    if (-not $id.Ok) {
        Write-Host 'REGISTER_RESULT=FAILED'
        Write-Host 'REASON=REPO_IDENTITY_FAILED'
        exit 4
    }
    if ($null -ne $script:PipelineFinalizerExpectedRepo `
            -and $id.Identity -ne $script:PipelineFinalizerExpectedRepo) {
        Write-Host 'REGISTER_RESULT=FAILED'
        Write-Host 'REASON=REPO_IDENTITY_MISMATCH'
        exit 4
    }

    $plan = New-GitHubResidentDispatcherWatchdogTaskPlan -Repo $repo -TaskName $TaskName -User $user
    if (-not (Test-Path -LiteralPath $plan.WatchdogScript)) {
        throw ("Missing watchdog script: {0}" -f $plan.WatchdogScript)
    }

    Write-Host ("TASK_NAME={0}" -f $plan.TaskName)
    Write-Host 'TASK_TRIGGER=EVERY_5_MIN'
    Write-Host ("TASK_ACCOUNT={0}" -f $plan.User)
    Write-Host 'TASK_PRIVILEGE=LIMITED'
    Write-Host 'TASK_RUN_LOGGED_OFF=NO'
    Write-Host ("TASK_LOGON_TYPE={0}" -f $plan.LogonType)
    Write-Host ("TASK_REPO={0}" -f $repo)
    Write-Host ("TASK_EXECUTE={0}" -f $plan.Execute)
    Write-Host ("TASK_ARGUMENTS={0}" -f $plan.Arguments)
    Write-Host ("TASK_WORKING_DIRECTORY={0}" -f $plan.WorkingDirectory)
    Write-Host ("TASK_WATCHDOG_SCRIPT={0}" -f $plan.WatchdogScript)
    Write-Host 'TASK_MULTI_INSTANCE=IgnoreNew'
    Write-Host 'TASK_API=Register-ScheduledTask'
    Write-Host 'TASK_OVERRIDE_SHUTDOWN=NO'

    if ($DryRun) {
        Write-Host 'MODE=DRY_RUN'
        Write-Host 'REGISTER_RESULT=DRY_RUN_OK'
        Write-Host 'REGISTRATION_STATUS=AWAITING_USER_APPROVAL'
        exit 0
    }

    Write-Host 'MODE=APPLY'
    Write-Host 'REGISTRATION_STATUS=APPLYING'

    $action = New-ScheduledTaskAction -Execute $plan.Execute -Argument $plan.Arguments -WorkingDirectory $plan.WorkingDirectory
    # Repetition every 5 minutes indefinitely; start once near registration time.
    # DISPATCH-029: Task Scheduler rejects TimeSpan.MaxValue XML; 9999d is the proven live value.
    $trigger = New-ScheduledTaskTrigger -Once -At ((Get-Date).AddMinutes(1)) `
        -RepetitionInterval (New-TimeSpan -Minutes 5) `
        -RepetitionDuration ([TimeSpan]::FromDays(9999))
    $principal = New-ScheduledTaskPrincipal -UserId $plan.User -LogonType Interactive -RunLevel Limited
    $settings = New-ScheduledTaskSettingsSet `
        -AllowStartIfOnBatteries `
        -DontStopIfGoingOnBatteries `
        -StartWhenAvailable `
        -MultipleInstances IgnoreNew `
        -ExecutionTimeLimit (New-TimeSpan -Minutes 10)

    $null = Register-ScheduledTask -TaskName $plan.TaskName -Action $action -Trigger $trigger `
        -Principal $principal -Settings $settings -Force

    Write-Host 'REGISTER_RESULT=OK'
    Write-Host 'REGISTRATION_STATUS=REGISTERED'
    exit 0
}
catch {
    Write-Host 'REGISTER_RESULT=FAILED'
    Write-Host 'REGISTRATION_STATUS=FAILED'
    Write-Host ("DETAIL={0}" -f $_.Exception.Message)
    exit 1
}
