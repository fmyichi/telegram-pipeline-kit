<#
.SYNOPSIS
  Show status of Sub PC Auto Runner Task Scheduler task.

.EXAMPLE
  powershell -NoProfile -ExecutionPolicy Bypass -File .\scripts\Get-SubPcJobRunnerTaskStatus.ps1
#>
[CmdletBinding()]
param(
    [string]$TaskName = 'HoudiniUEPipeline-JobRunner'
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

try {
    Write-Host ("TASK_NAME={0}" -f $TaskName)
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    $out = & schtasks.exe /Query /TN $TaskName /V /FO LIST 2>&1
    $code = $LASTEXITCODE
    $ErrorActionPreference = $prev
    $text = ($out | ForEach-Object { "$_" }) -join "`n"
    if ($code -ne 0) {
        Write-Host 'TASK_STATUS=NOT_REGISTERED'
        Write-Host 'NOTE=Safe. Real registration requires Register-SubPcJobRunnerTask.ps1 -Apply after user/alpha approval.'
        exit 0
    }
    Write-Host 'TASK_STATUS=REGISTERED'
    Write-Host $text
    exit 0
}
catch {
    Write-Host 'TASK_STATUS=ERROR'
    Write-Host ("DETAIL={0}" -f $_.Exception.Message)
    exit 1
}
