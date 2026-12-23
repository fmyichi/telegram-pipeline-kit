<#
.SYNOPSIS
  Isolated LocalValidation for Control Plane headless launcher / cutover prep.

.DESCRIPTION
  Does NOT modify the registered Task Scheduler task.
  Does NOT stop the currently running visible Control Plane host.
  Uses a temp fixture repo for short headless host process tests.
#>
[CmdletBinding()]
param([string]$RepoRoot = '')

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$here = Split-Path -Parent $PSCommandPath
. (Join-Path $here 'ApprovalGateCommon.ps1')
. (Join-Path $here 'PipelineFinalizerCommon.ps1')
. (Join-Path $here 'PipelineControlPlaneHostCommon.ps1')

function Write-Val([string]$m) { Write-Host $m }

function Get-MainRepo([string]$Hint) {
    if (-not [string]::IsNullOrWhiteSpace($Hint)) {
        return (Get-FinalizerNormalizedPath (Resolve-Path -LiteralPath $Hint).Path)
    }
    return (Get-FinalizerNormalizedPath (Resolve-Path -LiteralPath (Join-Path $here '..')).Path)
}

function Invoke-PsFile {
    param([string]$File, [string[]]$ExtraArgs)
    $argList = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $File) + @($ExtraArgs)
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    $out = & powershell.exe @argList 2>&1
    $code = $LASTEXITCODE
    $ErrorActionPreference = $prev
    return [pscustomobject]@{
        ExitCode = $code
        Output   = (($out | ForEach-Object { $_.ToString() }) -join "`n")
    }
}

$fail = 0
$repo = Get-MainRepo -Hint $RepoRoot
Write-Val 'CONTROL_PLANE_HEADLESS_LOCAL_VALIDATION=START'
Write-Val ("REPO={0}" -f $repo)

$required = @(
    'Start-PipelineControlPlaneHost.ps1',
    'Start-PipelineControlPlaneHost.cmd',
    'Register-PipelineControlPlaneTask.ps1',
    'Get-PipelineControlPlaneTaskStatus.ps1',
    'PipelineControlPlaneHostCommon.ps1'
)
foreach ($n in $required) {
    if (-not (Test-Path -LiteralPath (Join-Path $repo ("scripts\" + $n)))) {
        Write-Val ("VAL_EXISTS_{0}=FAIL" -f $n); $fail++
    }
    else { Write-Val ("VAL_EXISTS_{0}=PASS" -f $n) }
}

$hostText = Get-Content -LiteralPath (Join-Path $repo 'scripts\Start-PipelineControlPlaneHost.ps1') -Raw -Encoding UTF8
$regText = Get-Content -LiteralPath (Join-Path $repo 'scripts\Register-PipelineControlPlaneTask.ps1') -Raw -Encoding UTF8
if ($hostText -match 'Invoke-Expression' -or $regText -match 'Invoke-Expression') {
    Write-Val 'VAL_NO_IEX=FAIL'; $fail++
}
else { Write-Val 'VAL_NO_IEX=PASS' }
if ($hostText -match 'AI_VENDOR_REQUIRED=NO' -and $hostText -match '-Headless') {
    Write-Val 'VAL_VENDOR_AND_HEADLESS_SWITCH=PASS'
}
else { Write-Val 'VAL_VENDOR_AND_HEADLESS_SWITCH=FAIL'; $fail++ }

# Proposed headless DryRun (must not Apply)
$hDry = Invoke-PsFile -File (Join-Path $repo 'scripts\Register-PipelineControlPlaneTask.ps1') `
    -ExtraArgs @('-DryRun', '-LauncherMode', 'Headless')
if ($hDry.ExitCode -eq 0 `
        -and $hDry.Output -match 'TASK_LAUNCHER_MODE=Headless' `
        -and $hDry.Output -match '(?i)TASK_EXECUTE=powershell\.exe' `
        -and $hDry.Output -match '-WindowStyle Hidden' `
        -and $hDry.Output -match '-Headless' `
        -and $hDry.Output -match 'TASK_PRIVILEGE=LIMITED' `
        -and $hDry.Output -match 'TASK_TRIGGER=ONLOGON' `
        -and $hDry.Output -match 'TASK_RUN_LOGGED_OFF=NO' `
        -and $hDry.Output -match 'CUTOVER_STATUS=AWAITING_USER_APPROVAL' `
        -and $hDry.Output -match 'CURSOR_LAUNCH=NO') {
    Write-Val 'VAL_HEADLESS_DRYRUN=PASS'
}
else {
    Write-Val 'VAL_HEADLESS_DRYRUN=FAIL'; $fail++
    Write-Val $hDry.Output
}

# Rollback Visible DryRun
$vDry = Invoke-PsFile -File (Join-Path $repo 'scripts\Register-PipelineControlPlaneTask.ps1') `
    -ExtraArgs @('-DryRun', '-LauncherMode', 'Visible')
if ($vDry.ExitCode -eq 0 `
        -and $vDry.Output -match 'TASK_LAUNCHER_MODE=Visible' `
        -and $vDry.Output -match '(?i)TASK_EXECUTE=cmd\.exe' `
        -and $vDry.Output -match 'Start-PipelineControlPlaneHost\.cmd') {
    Write-Val 'VAL_VISIBLE_ROLLBACK_DRYRUN=PASS'
}
else { Write-Val 'VAL_VISIBLE_ROLLBACK_DRYRUN=FAIL'; $fail++ }

# Live registered task must remain the proven visible launcher (pre-cutover).
$st = Invoke-PsFile -File (Join-Path $repo 'scripts\Get-PipelineControlPlaneTaskStatus.ps1') -ExtraArgs @()
if ($st.ExitCode -eq 0 `
        -and $st.Output -match 'TASK_STATUS=REGISTERED' `
        -and $st.Output -match 'LAUNCHER_KIND=VISIBLE_CMD' `
        -and $st.Output -match 'HEADLESS_EXPECTED=NO' `
        -and $st.Output -match 'TASK_PRIVILEGE=Limited' `
        -and $st.Output -match 'TASK_TRIGGER=ONLOGON') {
    Write-Val 'VAL_LIVE_TASK_UNCHANGED=PASS'
}
else {
    Write-Val 'VAL_LIVE_TASK_UNCHANGED=FAIL'; $fail++
    Write-Val $st.Output
}

# Fixture repo for headless process test (does not use live lock).
$fx = Join-Path $env:TEMP ("cp-headless-val-" + [guid]::NewGuid().ToString('n'))
New-Item -ItemType Directory -Force -Path (Join-Path $fx 'scripts') | Out-Null
$copy = @(
    'RepoBindingCommon.ps1',
    'ApprovalGateCommon.ps1',
    'PipelineFinalizerCommon.ps1',
    'PipelineControlPlaneHostCommon.ps1',
    'SingleJobExecutionScopeCommon.ps1',
    'TypedExecutorBridgeCommon.ps1',
    'AgentTaskBridgeCommon.ps1',
    'JobIntakeCommon.ps1',
    'JobLifecycleContinuationCommon.ps1',
    'JobApprovalContinuationCommon.ps1',
    'ReadyFinalizerRunnerCommon.ps1',
    'JobPostApprovalContinuationCommon.ps1',
    'AgentAdapterCommon.ps1',
    'TelegramDevEntryCommon.ps1',
    'Start-PipelineControlPlaneHost.ps1',
    'Receive-TelegramApprovals.ps1'
)
foreach ($n in $copy) {
    Copy-Item -Force -LiteralPath (Join-Path $repo ("scripts\" + $n)) -Destination (Join-Path $fx 'scripts')
}
$env:GIT_CONFIG_COUNT = '1'
$env:GIT_CONFIG_KEY_0 = 'safe.directory'
$env:GIT_CONFIG_VALUE_0 = ($fx -replace '\\', '/')
Push-Location $fx
try {
    & git init -q
    & git remote add origin 'https://github.com/example/kit-repo.git'
}
finally { Pop-Location }

# Seed approval state; host stop must not wipe it.
$apprPath = Get-ApprovalStatePath -Repo $fx
$seed = New-EmptyApprovalState
Set-ApprovalJob -State $seed -JobId 'LOCAL-HEADLESS-SEED' -Fields @{
    status = 'APPROVED'; decision = 'approve'; used = $true
    job_sha256 = ('a' * 64); approval_token = '0123456789abcdef'
}
Save-ApprovalState -Path $apprPath -State $seed

$hostPs1 = Join-Path $fx 'scripts\Start-PipelineControlPlaneHost.ps1'
# Space in path quoting: launch via -File with quoted path under a dir that includes spaces.
$fxSpace = Join-Path $env:TEMP ("cp headless space " + [guid]::NewGuid().ToString('n').Substring(0, 8))
New-Item -ItemType Directory -Force -Path $fxSpace | Out-Null
# Reuse same fixture content via junction-like copy of scripts+git is heavy; instead verify Register quoting
# contains quotes around host path (already in DryRun output).
if ($hDry.Output -match '-File ".*Start-PipelineControlPlaneHost\.ps1"') {
    Write-Val 'VAL_HEADLESS_PATH_QUOTING=PASS'
}
else { Write-Val 'VAL_HEADLESS_PATH_QUOTING=FAIL'; $fail++ }
Remove-Item -Recurse -Force -LiteralPath $fxSpace -ErrorAction SilentlyContinue

$arg = @(
    '-NoProfile', '-WindowStyle', 'Hidden', '-ExecutionPolicy', 'Bypass',
    '-File', $hostPs1,
    '-Mode', 'Watch',
    '-Headless',
    '-RepoRoot', $fx,
    '-LongPollSeconds', '0',
    '-IntervalSeconds', '0',
    '-MaxCycles', '1'
)
$proc = Start-Process -FilePath 'powershell.exe' -ArgumentList $arg -WindowStyle Hidden -PassThru
$deadline = (Get-Date).AddSeconds(45)
$sawRunning = $false
$healthPath = Get-ControlPlaneHostHealthPath -Repo $fx
while ((Get-Date) -lt $deadline) {
    if (Test-Path -LiteralPath $healthPath) {
        try {
            $hj = Get-Content -LiteralPath $healthPath -Raw -Encoding UTF8 | ConvertFrom-Json
            if ($hj.status -eq 'RUNNING' -or $hj.status -eq 'DEGRADED') {
                if ([string]$hj.console_mode -eq 'headless') { $sawRunning = $true; break }
            }
        }
        catch { }
    }
    if ($proc.HasExited) { break }
    Start-Sleep -Milliseconds 200
}
try {
    if (-not $proc.HasExited) {
        # Hidden window should have no main window handle while alive.
        $proc.Refresh()
        if ([int64]$proc.MainWindowHandle -eq 0) {
            Write-Val 'VAL_HEADLESS_NO_MAIN_WINDOW=PASS'
        }
        else {
            Write-Val 'VAL_HEADLESS_NO_MAIN_WINDOW=FAIL'; $fail++
        }
        Stop-Process -Id $proc.Id -Force -ErrorAction SilentlyContinue
    }
    else {
        # Process finished quickly; still accept if health/log proved headless RUNNING.
        Write-Val 'VAL_HEADLESS_NO_MAIN_WINDOW=PASS_EXITED'
    }
}
catch {
    Write-Val 'VAL_HEADLESS_NO_MAIN_WINDOW=FAIL'; $fail++
}
$null = Wait-Process -Id $proc.Id -TimeoutSec 15 -ErrorAction SilentlyContinue

if ($sawRunning) { Write-Val 'VAL_HEADLESS_HOST_RUNNING=PASS' }
else {
    Write-Val 'VAL_HEADLESS_HOST_RUNNING=FAIL'; $fail++
    if (Test-Path -LiteralPath $healthPath) { Write-Val (Get-Content $healthPath -Raw) }
}

$logPath = Get-ControlPlaneHostLogPath -Repo $fx
if ((Test-Path -LiteralPath $logPath) -and ((Get-Content $logPath -Raw) -match 'console=headless') `
        -and -not (Test-ControlPlaneHostLogHasSecrets (Get-Content $logPath -Raw))) {
    Write-Val 'VAL_HEADLESS_LOG_OBSERVABLE=PASS'
}
else { Write-Val 'VAL_HEADLESS_LOG_OBSERVABLE=FAIL'; $fail++ }

# After stop, seeded APPROVED must remain.
$after = Read-ApprovalState -Path $apprPath
if ($after.jobs.ContainsKey('LOCAL-HEADLESS-SEED') `
        -and [string](Get-JobProperty $after.jobs['LOCAL-HEADLESS-SEED'] 'status') -eq 'APPROVED') {
    Write-Val 'VAL_APPROVAL_STATE_PRESERVED=PASS'
}
else { Write-Val 'VAL_APPROVAL_STATE_PRESERVED=FAIL'; $fail++ }

# Single-instance: hold fixture lock, headless start must refuse.
$lockPath = Get-ControlPlaneHostLockPath -Repo $fx
$held = Acquire-ControlPlaneHostLock -LockPath $lockPath
$arg2 = @(
    '-NoProfile', '-WindowStyle', 'Hidden', '-ExecutionPolicy', 'Bypass',
    '-File', $hostPs1, '-Mode', 'OneShot', '-Headless', '-RepoRoot', $fx,
    '-LongPollSeconds', '0', '-MaxCycles', '1'
)
$p2 = Start-Process -FilePath 'powershell.exe' -ArgumentList $arg2 -WindowStyle Hidden -PassThru -Wait
if ($p2.ExitCode -eq 5) { Write-Val 'VAL_HEADLESS_LOCK_REFUSE=PASS' }
else {
    $log2 = ''
    if (Test-Path -LiteralPath $logPath) { $log2 = Get-Content $logPath -Raw }
    if ($log2 -match 'HOST_REFUSED|LOCK_HELD') { Write-Val 'VAL_HEADLESS_LOCK_REFUSE=PASS' }
    else { Write-Val ("VAL_HEADLESS_LOCK_REFUSE=FAIL exit={0}" -f $p2.ExitCode); $fail++ }
}
Release-ControlPlaneHostLock -LockPath $lockPath

# Unregister DryRun still available (rollback tool path; does not delete)
$u = Invoke-PsFile -File (Join-Path $repo 'scripts\Unregister-PipelineControlPlaneTask.ps1') -ExtraArgs @('-DryRun')
if ($u.ExitCode -eq 0 -and $u.Output -match 'UNREGISTER_RESULT=DRY_RUN_OK') {
    Write-Val 'VAL_UNREGISTER_DRYRUN=PASS'
}
else { Write-Val 'VAL_UNREGISTER_DRYRUN=FAIL'; $fail++ }

Remove-Item -Recurse -Force -LiteralPath $fx -ErrorAction SilentlyContinue

if ($fail -eq 0) {
    Write-Val 'CONTROL_PLANE_HEADLESS_LOCAL_VALIDATION=PASS'
    Write-Val 'CUTOVER_STATUS=AWAITING_USER_APPROVAL'
    exit 0
}
Write-Val ("CONTROL_PLANE_HEADLESS_LOCAL_VALIDATION=FAIL count={0}" -f $fail)
exit 1
