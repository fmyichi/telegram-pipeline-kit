<#
.SYNOPSIS
  Unregister Pipeline Control Plane Task Scheduler task.

.DESCRIPTION
  Default is DryRun. Real deletion requires -Apply.
#>
[CmdletBinding()]
param(
    [string]$TaskName = 'HoudiniUEVRPipeline-ControlPlane',
    [switch]$DryRun,
    [switch]$Apply
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

try {
    if (-not $Apply) { $DryRun = $true }
    if ($Apply -and $DryRun) {
        throw 'Specify only one of -DryRun or -Apply.'
    }

    Write-Host ("TASK_NAME={0}" -f $TaskName)

    if ($DryRun) {
        Write-Host 'MODE=DRY_RUN'
        Write-Host ("PLANNED=Unregister-ScheduledTask -TaskName {0} -Confirm:`$false" -f $TaskName)
        Write-Host 'UNREGISTER_RESULT=DRY_RUN_OK'
        exit 0
    }

    Write-Host 'MODE=APPLY'
    $existing = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
    if ($null -eq $existing) {
        Write-Host 'UNREGISTER_RESULT=OK_ALREADY_ABSENT'
        exit 0
    }
    Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false
    Write-Host 'UNREGISTER_RESULT=OK'
    exit 0
}
catch {
    Write-Host 'UNREGISTER_RESULT=FAILED'
    Write-Host ("DETAIL={0}" -f $_.Exception.Message)
    exit 1
}
