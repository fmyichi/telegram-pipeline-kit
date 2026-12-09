<#
.SYNOPSIS
  Show status / definition of Pipeline Control Plane Task Scheduler task + host health.
#>
[CmdletBinding()]
param(
    [string]$TaskName = 'HoudiniUEVRPipeline-ControlPlane',
    [string]$RepoRoot = ''
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$here = Split-Path -Parent $PSCommandPath
. (Join-Path $here 'PipelineFinalizerCommon.ps1')
. (Join-Path $here 'PipelineControlPlaneHostCommon.ps1')

function Get-RepoRoot([string]$Hint) {
    if (-not [string]::IsNullOrWhiteSpace($Hint)) {
        return (Get-FinalizerNormalizedPath (Resolve-Path -LiteralPath $Hint).Path)
    }
    return (Get-FinalizerNormalizedPath (Resolve-Path -LiteralPath (Join-Path $here '..')).Path)
}

try {
    Write-Host ("TASK_NAME={0}" -f $TaskName)
    $t = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
    if ($null -eq $t) {
        Write-Host 'TASK_STATUS=NOT_REGISTERED'
        Write-Host 'REGISTRATION_STATUS=NOT_REGISTERED'
        exit 0
    }
    $execute = [string]$t.Actions[0].Execute
    $arguments = [string]$t.Actions[0].Arguments
    Write-Host 'TASK_STATUS=REGISTERED'
    Write-Host 'REGISTRATION_STATUS=REGISTERED'
    Write-Host ("STATE={0}" -f $t.State)
    Write-Host ("TASK_ACCOUNT={0}" -f $t.Principal.UserId)
    Write-Host ("TASK_PRIVILEGE={0}" -f $t.Principal.RunLevel)
    Write-Host ("TASK_LOGON_TYPE={0}" -f $t.Principal.LogonType)
    Write-Host ("TASK_EXECUTE={0}" -f $execute)
    Write-Host ("TASK_ARGUMENTS={0}" -f $arguments)
    Write-Host ("TASK_WORKING_DIRECTORY={0}" -f $t.Actions[0].WorkingDirectory)
    Write-Host ("TASK_MULTI_INSTANCE={0}" -f $t.Settings.MultipleInstances)
    $trig = $t.Triggers[0]
    Write-Host ("TASK_TRIGGER_CLASS={0}" -f $trig.CimClass.CimClassName)
    if ($trig.CimClass.CimClassName -match 'Logon') {
        Write-Host 'TASK_TRIGGER=ONLOGON'
    }

    $headlessExpected = $false
    if ($execute -match '(?i)powershell(\.exe)?$' `
            -and $arguments -match '(?i)-WindowStyle\s+Hidden' `
            -and $arguments -match '(?i)-Headless') {
        $headlessExpected = $true
    }
    Write-Host ("HEADLESS_EXPECTED={0}" -f $(if ($headlessExpected) { 'YES' } else { 'NO' }))
    if ($execute -match '(?i)^cmd(\.exe)?$' -and $arguments -match '(?i)Start-PipelineControlPlaneHost\.cmd') {
        Write-Host 'LAUNCHER_KIND=VISIBLE_CMD'
    }
    elseif ($headlessExpected) {
        Write-Host 'LAUNCHER_KIND=HEADLESS_POWERSHELL'
    }
    else {
        Write-Host 'LAUNCHER_KIND=OTHER'
    }

    $info = Get-ScheduledTaskInfo -TaskName $TaskName
    Write-Host ("LAST_RUN_TIME={0}" -f $info.LastRunTime)
    Write-Host ("LAST_TASK_RESULT={0}" -f $info.LastTaskResult)
    Write-Host ("NEXT_RUN_TIME={0}" -f $info.NextRunTime)

    $repo = Get-RepoRoot -Hint $RepoRoot
    $healthPath = Get-ControlPlaneHostHealthPath -Repo $repo
    if (Test-Path -LiteralPath $healthPath) {
        $h = Get-Content -LiteralPath $healthPath -Raw -Encoding UTF8 | ConvertFrom-Json
        Write-Host ("HOST_HEALTH_STATUS={0}" -f $h.status)
        Write-Host ("HOST_PID={0}" -f $h.pid)
        Write-Host ("HOST_HEALTH_DETAIL={0}" -f $h.detail)
        Write-Host ("HOST_AI_VENDOR={0}" -f $h.ai_vendor)
        $cm = 'unknown'
        if ($null -ne $h.PSObject.Properties['console_mode']) { $cm = [string]$h.console_mode }
        Write-Host ("HOST_CONSOLE_MODE={0}" -f $cm)
        $alive = $false
        try {
            if ([int]$h.pid -gt 0) {
                $alive = $null -ne (Get-Process -Id ([int]$h.pid) -ErrorAction SilentlyContinue)
            }
        }
        catch { $alive = $false }
        Write-Host ("HOST_PID_ALIVE={0}" -f $(if ($alive) { 'YES' } else { 'NO' }))
    }
    else {
        Write-Host 'HOST_HEALTH_STATUS=MISSING'
    }
    exit 0
}
catch {
    Write-Host 'TASK_STATUS=ERROR'
    Write-Host ("DETAIL={0}" -f $_.Exception.Message)
    exit 1
}
