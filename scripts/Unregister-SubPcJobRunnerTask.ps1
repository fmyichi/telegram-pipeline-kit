<#
.SYNOPSIS
  Unregister Sub PC Auto Runner Task Scheduler task.

.DESCRIPTION
  Default is DryRun. Real deletion requires -Apply.

.EXAMPLE
  powershell -NoProfile -ExecutionPolicy Bypass -File .\scripts\Unregister-SubPcJobRunnerTask.ps1 -DryRun
.EXAMPLE
  powershell -NoProfile -ExecutionPolicy Bypass -File .\scripts\Unregister-SubPcJobRunnerTask.ps1 -Apply
#>
[CmdletBinding()]
param(
    [string]$TaskName = 'HoudiniUEPipeline-JobRunner',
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

    $deleteArgs = @('/Delete', '/F', '/TN', $TaskName)
    Write-Host ("TASK_NAME={0}" -f $TaskName)

    if ($DryRun) {
        Write-Host 'MODE=DRY_RUN'
        Write-Host ('SCHTASKS ' + ($deleteArgs -join ' '))
        Write-Host 'UNREGISTER_RESULT=DRY_RUN_OK'
        exit 0
    }

    Write-Host 'MODE=APPLY'
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    $out = & schtasks.exe @deleteArgs 2>&1
    $code = $LASTEXITCODE
    $ErrorActionPreference = $prev
    Write-Host ($out | ForEach-Object { "$_" })
    # schtasks returns non-zero when task does not exist; treat as OK for uninstall intent
    if ($code -ne 0) {
        $text = ($out | ForEach-Object { "$_" }) -join ' '
        if ($text -match 'cannot find|見つかりません|ERROR: The system cannot find') {
            Write-Host 'UNREGISTER_RESULT=OK_ALREADY_ABSENT'
            exit 0
        }
        Write-Host 'UNREGISTER_RESULT=FAILED'
        exit 1
    }
    Write-Host 'UNREGISTER_RESULT=OK'
    exit 0
}
catch {
    Write-Host 'UNREGISTER_RESULT=FAILED'
    Write-Host ("DETAIL={0}" -f $_.Exception.Message)
    exit 1
}
