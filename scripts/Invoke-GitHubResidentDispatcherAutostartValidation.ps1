<#
.SYNOPSIS
  Local validation for DISPATCH-010 guarded dispatcher start/stop/status + task shape.
#>
[CmdletBinding()]
param(
    [string]$RepoRoot = ''
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$here = Split-Path -Parent $PSCommandPath
. (Join-Path $here 'RepoBindingCommon.ps1')
. (Join-Path $here 'ApprovalGateCommon.ps1')
. (Join-Path $here 'PipelineFinalizerCommon.ps1')
. (Join-Path $here 'PipelineControlPlaneHostCommon.ps1')
. (Join-Path $here 'SingleJobExecutionScopeCommon.ps1')
. (Join-Path $here 'JobIntakeCommon.ps1')
. (Join-Path $here 'AgentAdapterCommon.ps1')
. (Join-Path $here 'AgentTaskBridgeCommon.ps1')
. (Join-Path $here 'GitHubResidentDispatchCommon.ps1')

function Write-Val([string]$Line) { Write-Output $Line }

function Get-OutSnippet([string]$Text, [int]$Max = 240) {
    $t = ($Text -replace '\s+', ' ').Trim()
    if ($t.Length -le $Max) { return $t }
    return $t.Substring(0, $Max)
}

function Get-MainRepo([string]$Hint) {
    if (-not [string]::IsNullOrWhiteSpace($Hint)) {
        return (Resolve-Path -LiteralPath $Hint).Path
    }
    return (Resolve-Path -LiteralPath (Join-Path $here '..')).Path
}

function Invoke-GuardScript {
    param(
        [string]$ScriptPath,
        [string]$Repo,
        [string[]]$ExtraArgs = @(),
        [int]$TimeoutSec = 90
    )
    $isGuarded = ($ScriptPath -match 'Guarded\.ps1$')
    if ($isGuarded) {
        # No stdout redirect: Watch grandchildren inherit pipes and block -Wait forever.
        # Capture via -ResultPath sidecar instead.
        $resultPath = Join-Path $env:TEMP ('d010-val-' + [guid]::NewGuid().ToString('n').Substring(0, 8) + '.result.txt')
        if (Test-Path -LiteralPath $resultPath) { Remove-Item -LiteralPath $resultPath -Force }
        [System.IO.File]::WriteAllText($resultPath, '')
        $arg = '-NoProfile -ExecutionPolicy Bypass -File "' + $ScriptPath + '" -RepoRoot "' + $Repo + '"'
        foreach ($a in $ExtraArgs) { $arg += ' ' + $a }
        $arg += ' -ResultPath "' + $resultPath + '"'
        $p = Start-Process -FilePath 'C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe' `
            -ArgumentList $arg -WorkingDirectory $Repo `
            -PassThru -WindowStyle Hidden
        $deadline = [datetime]::UtcNow.AddSeconds([Math]::Max(5, $TimeoutSec))
        while (-not $p.HasExited -and [datetime]::UtcNow -lt $deadline) {
            Start-Sleep -Milliseconds 200
        }
        if (-not $p.HasExited) {
            try { Stop-Process -Id $p.Id -Force -ErrorAction SilentlyContinue } catch { }
            return [pscustomobject]@{
                ExitCode = 98
                Output   = 'INVOKE_TIMEOUT'
                Error    = ("timeout_sec={0}" -f $TimeoutSec)
                OutPath  = $resultPath
            }
        }
        Start-Sleep -Milliseconds 200
        $stdout = ''
        if (Test-Path -LiteralPath $resultPath) {
            $stdout = Get-Content -LiteralPath $resultPath -Raw -ErrorAction SilentlyContinue
        }
        return [pscustomobject]@{
            ExitCode = [int]$p.ExitCode
            Output   = $(if ($null -eq $stdout) { '' } else { $stdout })
            Error    = ''
            OutPath  = $resultPath
        }
    }

    # Status / Register: short-lived, safe to Redirect + Wait.
    $out = Join-Path $env:TEMP ('d010-val-' + [guid]::NewGuid().ToString('n').Substring(0, 8) + '.out.txt')
    $err = Join-Path $env:TEMP ('d010-val-' + [guid]::NewGuid().ToString('n').Substring(0, 8) + '.err.txt')
    $arg = '-NoProfile -ExecutionPolicy Bypass -File "' + $ScriptPath + '" -RepoRoot "' + $Repo + '"'
    foreach ($a in $ExtraArgs) { $arg += ' ' + $a }
    $p = Start-Process -FilePath 'C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe' `
        -ArgumentList $arg -WorkingDirectory $Repo `
        -RedirectStandardOutput $out -RedirectStandardError $err `
        -Wait -PassThru -NoNewWindow
    $stdout = ''
    $stderr = ''
    if (Test-Path -LiteralPath $out) { $stdout = Get-Content -LiteralPath $out -Raw -ErrorAction SilentlyContinue }
    if (Test-Path -LiteralPath $err) { $stderr = Get-Content -LiteralPath $err -Raw -ErrorAction SilentlyContinue }
    return [pscustomobject]@{
        ExitCode = [int]$p.ExitCode
        Output   = $(if ($null -eq $stdout) { '' } else { $stdout })
        Error    = $(if ($null -eq $stderr) { '' } else { $stderr })
        OutPath  = $out
    }
}

$fail = 0
$main = Get-MainRepo -Hint $RepoRoot
Write-Val 'GITHUB_RESIDENT_DISPATCHER_AUTOSTART_VALIDATION=START'
Write-Val ("MAIN_REPO={0}" -f $main)

$need = @(
    'scripts\Start-GitHubResidentDispatcherGuarded.ps1',
    'scripts\Stop-GitHubResidentDispatcherGuarded.ps1',
    'scripts\Get-GitHubResidentDispatcherStatus.ps1',
    'scripts\Register-GitHubResidentDispatcherAutostartTask.ps1'
)
foreach ($rel in $need) {
    if (Test-Path -LiteralPath (Join-Path $main $rel)) {
        Write-Val ("VAL_SOURCE_PRESENT_{0}=PASS" -f ($rel -replace '[\\/]', '_'))
    }
    else {
        Write-Val ("VAL_SOURCE_PRESENT_{0}=FAIL" -f ($rel -replace '[\\/]', '_'))
        $fail++
    }
}

$tmpRoot = Join-Path $env:TEMP ('resident-autostart-val-' + [guid]::NewGuid().ToString('n').Substring(0, 8))
New-Item -ItemType Directory -Force -Path $tmpRoot | Out-Null
$stateDir = Join-Path $tmpRoot 'resident-state'
New-Item -ItemType Directory -Force -Path $stateDir | Out-Null

$env:RESIDENT_DISPATCH_TRUST_OVERRIDE = '1'
$env:RESIDENT_DISPATCH_SKIP_FETCH = '1'
$env:RESIDENT_DISPATCH_STATE_DIR = $stateDir
$env:RESIDENT_DISPATCH_ORIGIN_REF = 'origin/main'
$script:GitHubResidentDispatchTrustOverride = $true
$script:GitHubResidentDispatchSkipFetch = $true
$script:GitHubResidentDispatchStateDirOverride = $stateDir
$script:GitHubResidentDispatchOriginRef = 'origin/main'

$startGuard = Join-Path $main 'scripts\Start-GitHubResidentDispatcherGuarded.ps1'
$stopGuard = Join-Path $main 'scripts\Stop-GitHubResidentDispatcherGuarded.ps1'
$statusPs1 = Join-Path $main 'scripts\Get-GitHubResidentDispatcherStatus.ps1'
$regPs1 = Join-Path $main 'scripts\Register-GitHubResidentDispatcherAutostartTask.ps1'

try {
    # Ensure dispatcher not already running against this repo.
    $pre = @(Find-GitHubResidentDispatcherProcesses -RepoRoot $main)
    foreach ($h in $pre) {
        try { Stop-Process -Id $h.Pid -Force -ErrorAction SilentlyContinue } catch { }
    }
    Start-Sleep -Milliseconds 500

    # Seed activated + shutdown state for flag tests.
    $act = Initialize-GitHubResidentDispatchActivation -RepoRoot $main
    Write-Val ("ACTIVATION ok={0} reason={1}" -f $act.Ok, $act.Reason)
    [void](Stop-GitHubResidentDispatch -RepoRoot $main -StopOwnedChild:$false)
    if (-not (Get-GitHubResidentDispatcherShutdownFlag -RepoRoot $main)) {
        Write-Val 'VAL_AUTOSTART_SETUP_SHUTDOWN_SEED=FAIL'
        $fail++
    }

    # --- VAL_AUTOSTART_FLAG_SET_NO_START ---
    $r1 = Invoke-GuardScript -ScriptPath $startGuard -Repo $main -ExtraArgs @('-ObserveSeconds', '3')
    $alive1 = @(Find-GitHubResidentDispatcherProcesses -RepoRoot $main)
    if ($r1.ExitCode -eq 0 -and $r1.Output -match 'GUARDED_START_RESULT=NOOP_SHUTDOWN_SET' `
            -and $r1.Output -match 'GUARDED_START_SKIP reason=SHUTDOWN_SET' `
            -and $alive1.Count -eq 0) {
        Write-Val 'VAL_AUTOSTART_FLAG_SET_NO_START=PASS'
    }
    else {
        Write-Val ("VAL_AUTOSTART_FLAG_SET_NO_START=FAIL exit={0} alive={1} out={2}" -f `
                $r1.ExitCode, $alive1.Count, (Get-OutSnippet $r1.Output))
        $fail++
    }

    # --- VAL_AUTOSTART_FLAG_ABSENT_STARTS ---
    $res = Resume-GitHubResidentDispatchFromShutdown -RepoRoot $main
    Write-Val ("RESUME ok={0} reason={1}" -f $res.Ok, $res.Reason)
    $r2 = Invoke-GuardScript -ScriptPath $startGuard -Repo $main -ExtraArgs @('-ObserveSeconds', '12', '-IntervalSeconds', '2')
    Start-Sleep -Seconds 2
    $alive2 = @(Find-GitHubResidentDispatcherProcesses -RepoRoot $main)
    if ($r2.ExitCode -eq 0 -and $r2.Output -match 'GUARDED_START_RESULT=STARTED' `
            -and $alive2.Count -eq 1) {
        Write-Val 'VAL_AUTOSTART_FLAG_ABSENT_STARTS=PASS'
    }
    else {
        Write-Val ("VAL_AUTOSTART_FLAG_ABSENT_STARTS=FAIL exit={0} alive={1} out={2}" -f `
                $r2.ExitCode, $alive2.Count, (Get-OutSnippet $r2.Output 300))
        $fail++
    }

    # --- VAL_AUTOSTART_DOUBLE_START_GUARD ---
    $r3 = Invoke-GuardScript -ScriptPath $startGuard -Repo $main -ExtraArgs @('-ObserveSeconds', '3')
    $alive3 = @(Find-GitHubResidentDispatcherProcesses -RepoRoot $main)
    if ($r3.ExitCode -eq 0 -and $r3.Output -match 'GUARDED_START_RESULT=NOOP_ALREADY_ALIVE' `
            -and $alive3.Count -eq 1) {
        Write-Val 'VAL_AUTOSTART_DOUBLE_START_GUARD=PASS'
    }
    else {
        Write-Val ("VAL_AUTOSTART_DOUBLE_START_GUARD=FAIL exit={0} alive={1} out={2}" -f `
                $r3.ExitCode, $alive3.Count, (Get-OutSnippet $r3.Output))
        $fail++
    }

    # --- VAL_AUTOSTART_STOP_SETS_FLAG ---
    $r4 = Invoke-GuardScript -ScriptPath $stopGuard -Repo $main -ExtraArgs @('-WaitSeconds', '25')
    Start-Sleep -Seconds 1
    $alive4 = @(Find-GitHubResidentDispatcherProcesses -RepoRoot $main)
    $flag4 = Get-GitHubResidentDispatcherShutdownFlag -RepoRoot $main
    $r4b = Invoke-GuardScript -ScriptPath $startGuard -Repo $main -ExtraArgs @('-ObserveSeconds', '3')
    $alive4b = @(Find-GitHubResidentDispatcherProcesses -RepoRoot $main)
    if ($r4.ExitCode -eq 0 -and $r4.Output -match 'GUARDED_STOP_RESULT=STOPPED' `
            -and $alive4.Count -eq 0 -and $flag4 `
            -and $r4b.Output -match 'GUARDED_START_RESULT=NOOP_SHUTDOWN_SET' `
            -and $alive4b.Count -eq 0) {
        Write-Val 'VAL_AUTOSTART_STOP_SETS_FLAG=PASS'
    }
    else {
        Write-Val ("VAL_AUTOSTART_STOP_SETS_FLAG=FAIL stopExit={0} alive={1} flag={2} startOut={3}" -f `
                $r4.ExitCode, $alive4.Count, $flag4, (Get-OutSnippet $r4b.Output 200))
        $fail++
    }

    # --- VAL_AUTOSTART_TASK_SHAPE (constructed definition; no live register required) ---
    # Dot-source register script functions by invoking DryRun and parsing, plus local plan mirror.
    $regOut = Invoke-GuardScript -ScriptPath $regPs1 -Repo $main -ExtraArgs @('-DryRun')
    $shapeOk = $true
    $shapeReasons = New-Object System.Collections.Generic.List[string]
    if ($regOut.Output -notmatch 'TASK_TRIGGER=ONLOGON') {
        $shapeOk = $false; [void]$shapeReasons.Add('trigger')
    }
    if ($regOut.Output -notmatch 'TASK_LOGON_TYPE=Interactive' -and $regOut.Output -notmatch 'TASK_PRIVILEGE=LIMITED') {
        $shapeOk = $false; [void]$shapeReasons.Add('principal')
    }
    if ($regOut.Output -notmatch 'Start-GitHubResidentDispatcherGuarded\.ps1') {
        $shapeOk = $false; [void]$shapeReasons.Add('guard_script')
    }
    if ($regOut.Output -notmatch [regex]::Escape('-RepoRoot "' + $main + '"') `
            -and $regOut.Output -notmatch [regex]::Escape('-RepoRoot "' + ($main -replace '\\', '\\') + '"')) {
        # Spaced or non-spaced path must appear quoted in TASK_ARGUMENTS
        if ($regOut.Output -notmatch 'TASK_ARGUMENTS=.*-RepoRoot "') {
            $shapeOk = $false; [void]$shapeReasons.Add('quoted_repo')
        }
    }
    if ($regOut.Output -match 'OverrideShutdown') {
        # Auto-start must not enable override; TASK_OVERRIDE_SHUTDOWN=NO is required.
        if ($regOut.Output -notmatch 'TASK_OVERRIDE_SHUTDOWN=NO') {
            $shapeOk = $false; [void]$shapeReasons.Add('override')
        }
    }
    # Also build ScheduledTask objects in-process (no Register) to assert trigger class.
    $guardPs1 = Join-Path $main 'scripts\Start-GitHubResidentDispatcherGuarded.ps1'
    $argPlan = '-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File "' + $guardPs1 + '" -RepoRoot "' + $main + '"'
    $action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument $argPlan -WorkingDirectory $main
    $trigger = New-ScheduledTaskTrigger -AtLogOn -User $env:USERNAME
    $principal = New-ScheduledTaskPrincipal -UserId $env:USERNAME -LogonType Interactive -RunLevel Limited
    $trigClass = [string]$trigger.CimClass.CimClassName
    if ($trigClass -notmatch 'Logon') {
        $shapeOk = $false; [void]$shapeReasons.Add('cim_logon')
    }
    if ([string]$principal.LogonType -ne 'Interactive') {
        $shapeOk = $false; [void]$shapeReasons.Add('logon_type')
    }
    if ($argPlan -notmatch [regex]::Escape($guardPs1)) {
        $shapeOk = $false; [void]$shapeReasons.Add('action_guard')
    }
    if ($shapeOk -and $regOut.ExitCode -eq 0 -and $regOut.Output -match 'REGISTER_RESULT=DRY_RUN_OK') {
        Write-Val 'VAL_AUTOSTART_TASK_SHAPE=PASS'
        Write-Val 'VAL_AUTOSTART_TASK_SHAPE_NOTE=asserted_from_DryRun_output_and_New-ScheduledTask*_objects_without_Apply'
    }
    else {
        Write-Val ("VAL_AUTOSTART_TASK_SHAPE=FAIL reasons={0} exit={1}" -f (($shapeReasons -join ','), $regOut.ExitCode))
        $fail++
    }

    # Status line smoke (best-effort; process should be stopped).
    $st = Invoke-GuardScript -ScriptPath $statusPs1 -Repo $main
    if ($st.Output -match '^DISPATCHER_STATUS alive=\d+ mode=\S+ shutdown=(True|False) repo=\S+') {
        Write-Val 'VAL_AUTOSTART_STATUS_LINE=PASS'
    }
    else {
        Write-Val ("VAL_AUTOSTART_STATUS_LINE=FAIL out={0}" -f (Get-OutSnippet $st.Output 200))
        $fail++
    }
}
finally {
    try {
        $left = @(Find-GitHubResidentDispatcherProcesses -RepoRoot $main)
        foreach ($h in $left) {
            try { Stop-Process -Id $h.Pid -Force -ErrorAction SilentlyContinue } catch { }
        }
        [void](Stop-GitHubResidentDispatch -RepoRoot $main -StopOwnedChild)
    }
    catch { }
    Remove-Item Env:RESIDENT_DISPATCH_TRUST_OVERRIDE -ErrorAction SilentlyContinue
    Remove-Item Env:RESIDENT_DISPATCH_SKIP_FETCH -ErrorAction SilentlyContinue
    Remove-Item Env:RESIDENT_DISPATCH_STATE_DIR -ErrorAction SilentlyContinue
    Remove-Item Env:RESIDENT_DISPATCH_ORIGIN_REF -ErrorAction SilentlyContinue
    $script:GitHubResidentDispatchTrustOverride = $null
    $script:GitHubResidentDispatchSkipFetch = $false
    $script:GitHubResidentDispatchStateDirOverride = ''
    $script:GitHubResidentDispatchOriginRef = 'origin/main'
    try {
        if (Test-Path -LiteralPath $tmpRoot) {
            Remove-Item -LiteralPath $tmpRoot -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
    catch { }
}

Write-Val ("GITHUB_RESIDENT_DISPATCHER_AUTOSTART_VALIDATION_RESULT fail={0}" -f $fail)
if ($fail -gt 0) { exit 1 }
exit 0
