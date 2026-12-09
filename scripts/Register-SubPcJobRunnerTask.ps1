<#
.SYNOPSIS
  Register Sub PC Auto Runner as a Windows Task Scheduler task (user logon).

.DESCRIPTION
  Default is DryRun (prints planned schtasks command; does NOT register).
  Real registration requires -Apply. Cursor PoC must NOT pass -Apply.

  Task name: HoudiniUEPipeline-JobRunner
  Trigger: At logon (current user)
  Action: powershell Watch mode of Invoke-SubPcJobRunner.ps1

.EXAMPLE
  powershell -NoProfile -ExecutionPolicy Bypass -File .\scripts\Register-SubPcJobRunnerTask.ps1 -DryRun
.EXAMPLE
  powershell -NoProfile -ExecutionPolicy Bypass -File .\scripts\Register-SubPcJobRunnerTask.ps1 -Apply
#>
[CmdletBinding()]
param(
    [string]$RepoRoot = '',
    [string]$TaskName = 'HoudiniUEPipeline-JobRunner',
    [int]$IntervalSeconds = 60,
    [switch]$DryRun,
    [switch]$Apply
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function Get-RepoRoot([string]$Hint) {
    if (-not [string]::IsNullOrWhiteSpace($Hint)) {
        return (Resolve-Path -LiteralPath $Hint).Path
    }
    $here = Split-Path -Parent $PSCommandPath
    return (Resolve-Path -LiteralPath (Join-Path $here '..')).Path
}

try {
    # Safety: DryRun is the default when neither switch is set.
    if (-not $Apply) { $DryRun = $true }
    if ($Apply -and $DryRun) {
        throw 'Specify only one of -DryRun or -Apply.'
    }

    $repo = Get-RepoRoot -Hint $RepoRoot
    $runner = Join-Path $repo 'scripts\Invoke-SubPcJobRunner.ps1'
    if (-not (Test-Path -LiteralPath $runner)) {
        throw "Missing runner script: $runner"
    }
    if ($IntervalSeconds -lt 10) {
        throw "IntervalSeconds must be >= 10"
    }

    $tr = 'ONLOGON'
    # /RL LIMITED = standard user token (no elevation required for user tasks)
    $psArgs = "-NoProfile -ExecutionPolicy Bypass -File `"$runner`" -Mode Watch -IntervalSeconds $IntervalSeconds"
    $createArgs = @(
        '/Create'
        '/F'
        '/TN', $TaskName
        '/SC', $tr
        '/RL', 'LIMITED'
        '/RU', $env:USERNAME
        '/TR', ("powershell.exe $psArgs")
    )

    Write-Host ("TASK_NAME={0}" -f $TaskName)
    Write-Host ("TASK_TRIGGER={0}" -f $tr)
    Write-Host ("TASK_REPO={0}" -f $repo)
    Write-Host ("TASK_TR={0}" -f ("powershell.exe $psArgs"))

    if ($DryRun) {
        Write-Host 'MODE=DRY_RUN'
        Write-Host ('SCHTASKS ' + ($createArgs -join ' '))
        Write-Host 'REGISTER_RESULT=DRY_RUN_OK'
        Write-Host 'NOTE=Pass -Apply only after alpha/user approval. Cursor PoC must not -Apply.'
        exit 0
    }

    Write-Host 'MODE=APPLY'
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    $out = & schtasks.exe @createArgs 2>&1
    $code = $LASTEXITCODE
    $ErrorActionPreference = $prev
    Write-Host ($out | ForEach-Object { "$_" })
    if ($code -ne 0) {
        Write-Host 'REGISTER_RESULT=FAILED'
        exit 1
    }
    Write-Host 'REGISTER_RESULT=OK'
    exit 0
}
catch {
    Write-Host 'REGISTER_RESULT=FAILED'
    Write-Host ("DETAIL={0}" -f $_.Exception.Message)
    exit 1
}
