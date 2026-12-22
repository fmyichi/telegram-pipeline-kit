<#
.SYNOPSIS
  DISPATCH-028 resilience validations: VAL_RES_LOGLOCK / ERRSTATE / CYCLEISO / WATCHDOG.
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

# DISPATCH-029 Change 8: captured transport only.
$env:RESIDENT_DISPATCH_RESILIENCE_NOTIFY_DRY_RUN = '1'
$env:RESIDENT_DISPATCH_LIFECYCLE_NOTIFY_DRY_RUN = '1'
$script:GitHubResidentDispatchResilienceNotifyDryRun = $true
$script:GitHubResidentDispatchLifecycleNotifyDryRun = $true

function Write-Val([string]$m) { Write-Host $m }

function Get-OutSnippet([string]$Text, [int]$Max = 180) {
    if ([string]::IsNullOrWhiteSpace($Text)) { return '' }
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

function New-ResFixture {
    param([string]$Main)
    $root = Join-Path $env:TEMP ('d028-res-' + [guid]::NewGuid().ToString('n').Substring(0, 10))
    New-Item -ItemType Directory -Force -Path $root | Out-Null
    function Invoke-FxGit([string]$Repo, [string[]]$GitArgs) {
        $prev = $ErrorActionPreference
        $ErrorActionPreference = 'Continue'
        $out = & git -C $Repo @GitArgs 2>&1
        $code = [int]$LASTEXITCODE
        $ErrorActionPreference = $prev
        return [pscustomobject]@{ ExitCode = $code; Text = (($out | ForEach-Object { "$_" }) -join "`n") }
    }
    [void](Invoke-FxGit $root @('init'))
    [void](Invoke-FxGit $root @('config', 'user.email', 'd028@example.com'))
    [void](Invoke-FxGit $root @('config', 'user.name', 'd028'))
    Set-Content -LiteralPath (Join-Path $root 'README.md') -Value "d028-res`n" -Encoding UTF8
    New-Item -ItemType Directory -Force -Path (Join-Path $root 'scripts') | Out-Null
    New-Item -ItemType Directory -Force -Path (Join-Path $root 'jobs\inbox') | Out-Null
    # Copy tip-blob scripts needed to run Start from fixture root.
    $need = @(
        'GitHubResidentDispatchCommon.ps1',
        'Start-GitHubResidentDispatcher.ps1',
        'Start-GitHubResidentDispatcherGuarded.ps1',
        'Stop-GitHubResidentDispatcherGuarded.ps1',
        'Get-GitHubResidentDispatcherStatus.ps1',
        'Invoke-GitHubResidentDispatcherWatchdog.ps1',
        'ApprovalGateCommon.ps1',
        'PipelineFinalizerCommon.ps1',
        'PipelineControlPlaneHostCommon.ps1',
        'SingleJobExecutionScopeCommon.ps1',
        'JobIntakeCommon.ps1',
        'AgentAdapterCommon.ps1',
        'AgentTaskBridgeCommon.ps1',
        'RepoBindingCommon.ps1',
        'Send-TelegramLifecycleNotification.ps1'
    )
    foreach ($n in $need) {
        $src = Join-Path $Main ('scripts\' + $n)
        if (Test-Path -LiteralPath $src) {
            Copy-Item -LiteralPath $src -Destination (Join-Path $root ('scripts\' + $n)) -Force
        }
    }
    [void](Invoke-FxGit $root @('add', '-A'))
    [void](Invoke-FxGit $root @('commit', '-m', 'seed'))
    [void](Invoke-FxGit $root @('branch', '-M', 'main'))
    [void](Invoke-FxGit $root @('remote', 'remove', 'origin'))
    [void](Invoke-FxGit $root @('remote', 'add', 'origin', 'https://github.com/example/served-repo.git'))
    # Binding to expected repo identity used by dispatch common.
    $bindDir = Join-Path $root '.pipeline-local'
    New-Item -ItemType Directory -Force -Path $bindDir | Out-Null
    $bind = [ordered]@{
        schema_version = 1
        repo           = 'example/served-repo'
        expected_repo  = 'example/served-repo'
        source         = 'fixture'
    }
    ($bind | ConvertTo-Json) | Set-Content -LiteralPath (Join-Path $bindDir 'repo-binding.json') -Encoding UTF8
    return $root
}

function Invoke-StartMaxCycles {
    param(
        [string]$Repo,
        [int]$MaxCycles = 3,
        [int]$IntervalSeconds = 0,
        [hashtable]$EnvExtra = @{}
    )
    $start = Join-Path $Repo 'scripts\Start-GitHubResidentDispatcher.ps1'
    $out = Join-Path $env:TEMP ('d028-start-' + [guid]::NewGuid().ToString('n').Substring(0, 8) + '.out.txt')
    $err = Join-Path $env:TEMP ('d028-start-' + [guid]::NewGuid().ToString('n').Substring(0, 8) + '.err.txt')
    $arg = '-NoProfile -ExecutionPolicy Bypass -File "' + $start + '" -Mode Watch -RepoRoot "' + $Repo +
        '" -ResumeFromShutdown -IntervalSeconds ' + $IntervalSeconds + ' -MaxCycles ' + $MaxCycles
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = 'C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe'
    $psi.Arguments = $arg
    $psi.WorkingDirectory = $Repo
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.CreateNoWindow = $true
    foreach ($k in @($EnvExtra.Keys)) {
        $psi.EnvironmentVariables[$k] = [string]$EnvExtra[$k]
    }
    # Trust override for fixture dirt / identity; tip from local main (no fetch).
    $psi.EnvironmentVariables['RESIDENT_DISPATCH_TRUST_OVERRIDE'] = '1'
    $psi.EnvironmentVariables['RESIDENT_DISPATCH_SKIP_FETCH'] = '1'
    $psi.EnvironmentVariables['RESIDENT_DISPATCH_ORIGIN_REF'] = 'main'
    $psi.EnvironmentVariables['RESIDENT_DISPATCH_RESILIENCE_NOTIFY_DRY_RUN'] = '1'
    $psi.EnvironmentVariables['PIPELINE_REPO_BINDING_PATH'] = (Join-Path $Repo '.pipeline-local\repo-binding.json')
    # Re-apply extras last so inject/force flags win.
    foreach ($k in @($EnvExtra.Keys)) {
        $psi.EnvironmentVariables[$k] = [string]$EnvExtra[$k]
    }
    $p = [System.Diagnostics.Process]::Start($psi)
    $stdout = $p.StandardOutput.ReadToEnd()
    $stderr = $p.StandardError.ReadToEnd()
    $p.WaitForExit(120000) | Out-Null
    if (-not $p.HasExited) {
        try { $p.Kill() } catch { }
    }
    [System.IO.File]::WriteAllText($out, $stdout)
    [System.IO.File]::WriteAllText($err, $stderr)
    return [pscustomobject]@{
        ExitCode = [int]$p.ExitCode
        Output   = $stdout
        Error    = $stderr
    }
}

$fail = 0
$main = Get-MainRepo -Hint $RepoRoot
Write-Val 'GITHUB_RESIDENT_DISPATCHER_RESILIENCE_VALIDATION=START'
Write-Val ("MAIN_REPO={0}" -f $main)

$needSrc = @(
    'scripts\GitHubResidentDispatchCommon.ps1',
    'scripts\Start-GitHubResidentDispatcher.ps1',
    'scripts\Invoke-GitHubResidentDispatcherWatchdog.ps1',
    'scripts\Register-GitHubResidentDispatcherWatchdogTask.ps1'
)
foreach ($rel in $needSrc) {
    if (Test-Path -LiteralPath (Join-Path $main $rel)) {
        Write-Val ("VAL_SOURCE_PRESENT_{0}=PASS" -f ($rel -replace '[\\/]', '_'))
    }
    else {
        Write-Val ("VAL_SOURCE_PRESENT_{0}=FAIL" -f ($rel -replace '[\\/]', '_'))
        $fail++
    }
}

# --- source shape checks ---
$commonTxt = Get-Content -LiteralPath (Join-Path $main 'scripts\GitHubResidentDispatchCommon.ps1') -Raw
$startTxt = Get-Content -LiteralPath (Join-Path $main 'scripts\Start-GitHubResidentDispatcher.ps1') -Raw
if ($commonTxt -match 'Write-GitHubResidentDispatchBestEffortLine' -and $commonTxt -match 'FileShare\]::ReadWrite') {
    Write-Val 'VAL_RES_LOG_WRITER_BEST_EFFORT=PASS'
}
else {
    Write-Val 'VAL_RES_LOG_WRITER_BEST_EFFORT=FAIL'
    $fail++
}
if (($commonTxt -match 'function Record-GitHubResidentDispatchErrorStop') -and
    ($commonTxt -match 'STOPPED')) {
    Write-Val 'VAL_RES_ERROR_STOP_HELPER=PASS'
}
else {
    Write-Val 'VAL_RES_ERROR_STOP_HELPER=FAIL'
    $fail++
}
if ($startTxt -match 'CYCLE_ERROR' -and $startTxt -match 'CYCLE_ERROR_LIMIT' -and
    $startTxt -match 'Record-GitHubResidentDispatchErrorStop' -and
    $startTxt -notmatch 'Stop-GitHubResidentDispatch -RepoRoot \$repo') {
    Write-Val 'VAL_RES_START_ISOLATION_SHAPE=PASS'
}
else {
    Write-Val 'VAL_RES_START_ISOLATION_SHAPE=FAIL'
    $fail++
}

$tmpRoots = New-Object System.Collections.Generic.List[string]
try {
    $script:GitHubResidentDispatchExpectedRepo = 'example/served-repo'
    $script:PipelineFinalizerExpectedRepo = 'example/served-repo'
    $script:GitHubResidentDispatchResilienceNotifyDryRun = $true
    $script:GitHubResidentDispatchSkipFetch = $true
    $script:GitHubResidentDispatchTrustOverride = $true

    # ========== VAL_RES_LOGLOCK ==========
    $fx1 = New-ResFixture -Main $main
    [void]$tmpRoots.Add($fx1)
    $env:PIPELINE_REPO_BINDING_PATH = Join-Path $fx1 '.pipeline-local\repo-binding.json'
    $env:RESIDENT_DISPATCH_TRUST_OVERRIDE = '1'
    $env:RESIDENT_DISPATCH_SKIP_FETCH = '1'
    $env:RESIDENT_DISPATCH_ORIGIN_REF = 'main'
    $env:RESIDENT_DISPATCH_RESILIENCE_NOTIFY_DRY_RUN = '1'
    $env:RESIDENT_VAL_COMMON_ROOT = $main

    # Activate via a short OneShot-ish MaxCycles=1 first without lock.
    $warm = Invoke-StartMaxCycles -Repo $fx1 -MaxCycles 1 -IntervalSeconds 0
    $logPath = Get-GitHubResidentDispatchLogPath -RepoRoot $fx1
    $holder = $null
    try {
        if (-not (Test-Path -LiteralPath $logPath)) {
            New-Item -ItemType File -Force -Path $logPath | Out-Null
        }
        # Deny other writers (reproduces lock contention).
        $holder = [System.IO.File]::Open(
            $logPath,
            [System.IO.FileMode]::OpenOrCreate,
            [System.IO.FileAccess]::ReadWrite,
            [System.IO.FileShare]::Read)
        $run = Invoke-StartMaxCycles -Repo $fx1 -MaxCycles 3 -IntervalSeconds 0
        $st1 = Read-GitHubResidentDispatchState -RepoRoot $fx1
        $shut1 = [bool](Get-GitHubResidentDispatchProp $st1 'shutdown' $false)
        $reason1 = [string](Get-GitHubResidentDispatchProp $st1 'reason' '')
        $status1 = [string](Get-GitHubResidentDispatchProp $st1 'status' '')
        $noFailSafe = ($run.Output -notmatch 'REASON=SCRIPT_ERROR') -and ($reason1 -ne 'SCRIPT_ERROR') -and (-not $shut1)
        $aliveOk = ($status1 -eq 'ACTIVE' -or $status1 -eq 'STOPPED' -or $reason1 -eq 'MAX_CYCLES' -or $run.Output -match 'MAX_CYCLES')
        # After MaxCycles clean exit, status may remain ACTIVE from sync; shutdown must be false.
        if ($noFailSafe -and -not $shut1 -and ($run.Output -match 'PHASE=CYCLE' -or $run.Output -match 'MAX_CYCLES')) {
            Write-Val 'VAL_RES_LOGLOCK=PASS'
        }
        else {
            Write-Val ("VAL_RES_LOGLOCK=FAIL exit={0} status={1} reason={2} shut={3} out={4}" -f `
                    $run.ExitCode, $status1, $reason1, $shut1, (Get-OutSnippet $run.Output))
            $fail++
        }
    }
    finally {
        if ($null -ne $holder) { try { $holder.Dispose() } catch { } }
    }

    # ========== VAL_RES_ERRSTATE ==========
    $fx2 = New-ResFixture -Main $main
    [void]$tmpRoots.Add($fx2)
    $env:PIPELINE_REPO_BINDING_PATH = Join-Path $fx2 '.pipeline-local\repo-binding.json'
    $run2 = Invoke-StartMaxCycles -Repo $fx2 -MaxCycles 2 -IntervalSeconds 0 -EnvExtra @{
        RESIDENT_DISPATCH_FORCE_SCRIPT_ERROR = '1'
    }
    $st2 = Read-GitHubResidentDispatchState -RepoRoot $fx2
    $shut2 = [bool](Get-GitHubResidentDispatchProp $st2 'shutdown' $false)
    $reason2 = [string](Get-GitHubResidentDispatchProp $st2 'reason' '')
    $status2 = [string](Get-GitHubResidentDispatchProp $st2 'status' '')
    $lastErr2 = [string](Get-GitHubResidentDispatchProp $st2 'last_error' '')
    if ($reason2 -eq 'SCRIPT_ERROR' -and $status2 -eq 'STOPPED' -and -not $shut2 -and $lastErr2 -match 'SCRIPT_ERROR|INJECTED') {
        # Plain Guarded Start (no Override) must be allowed: shutdown flag false.
        $flag = Get-GitHubResidentDispatcherShutdownFlag -RepoRoot $fx2
        if (-not $flag) {
            Write-Val 'VAL_RES_ERRSTATE=PASS'
        }
        else {
            Write-Val 'VAL_RES_ERRSTATE=FAIL shutdown_flag_true'
            $fail++
        }
    }
    else {
        Write-Val ("VAL_RES_ERRSTATE=FAIL status={0} reason={1} shut={2} last={3} exit={4}" -f `
                $status2, $reason2, $shut2, $lastErr2, $run2.ExitCode)
        $fail++
    }

    # ========== VAL_RES_CYCLEISO ==========
    $fx3 = New-ResFixture -Main $main
    [void]$tmpRoots.Add($fx3)
    $env:PIPELINE_REPO_BINDING_PATH = Join-Path $fx3 '.pipeline-local\repo-binding.json'
    $run3 = Invoke-StartMaxCycles -Repo $fx3 -MaxCycles 3 -IntervalSeconds 0 -EnvExtra @{
        RESIDENT_DISPATCH_INJECT_CYCLE_ERROR = 'once'
    }
    $log3 = ''
    $lp3 = Get-GitHubResidentDispatchLogPath -RepoRoot $fx3
    if (Test-Path -LiteralPath $lp3) { $log3 = Get-Content -LiteralPath $lp3 -Raw -ErrorAction SilentlyContinue }
    $st3 = Read-GitHubResidentDispatchState -RepoRoot $fx3
    $cerr3 = 0
    try { $cerr3 = [int](Get-GitHubResidentDispatchProp $st3 'consecutive_cycle_errors' 0) } catch { $cerr3 = -1 }
    $shut3 = [bool](Get-GitHubResidentDispatchProp $st3 'shutdown' $false)
    $onceOk = ($run3.Output -match 'CYCLE_ERROR' -or $log3 -match 'CYCLE_ERROR') `
        -and ($run3.Output -match 'MAX_CYCLES' -or $run3.ExitCode -eq 0) `
        -and ($cerr3 -eq 0) `
        -and (-not $shut3) `
        -and ($run3.Output -notmatch 'CYCLE_ERROR_LIMIT')
    if ($onceOk) {
        Write-Val 'VAL_RES_CYCLEISO_ONCE=PASS'
    }
    else {
        Write-Val ("VAL_RES_CYCLEISO_ONCE=FAIL cerr={0} shut={1} exit={2}" -f $cerr3, $shut3, $run3.ExitCode)
        $fail++
    }

    $fx3b = New-ResFixture -Main $main
    [void]$tmpRoots.Add($fx3b)
    $env:PIPELINE_REPO_BINDING_PATH = Join-Path $fx3b '.pipeline-local\repo-binding.json'
    $run3b = Invoke-StartMaxCycles -Repo $fx3b -MaxCycles 10 -IntervalSeconds 0 -EnvExtra @{
        RESIDENT_DISPATCH_INJECT_CYCLE_ERROR = 'always'
    }
    $st3b = Read-GitHubResidentDispatchState -RepoRoot $fx3b
    $shut3b = [bool](Get-GitHubResidentDispatchProp $st3b 'shutdown' $false)
    $reason3b = [string](Get-GitHubResidentDispatchProp $st3b 'reason' '')
    $status3b = [string](Get-GitHubResidentDispatchProp $st3b 'status' '')
    if ($reason3b -eq 'CYCLE_ERROR_LIMIT' -and $status3b -eq 'STOPPED' -and -not $shut3b) {
        Write-Val 'VAL_RES_CYCLEISO_LIMIT=PASS'
    }
    else {
        Write-Val ("VAL_RES_CYCLEISO_LIMIT=FAIL status={0} reason={1} shut={2} exit={3}" -f `
                $status3b, $reason3b, $shut3b, $run3b.ExitCode)
        $fail++
    }
    if ($onceOk -and $reason3b -eq 'CYCLE_ERROR_LIMIT') {
        Write-Val 'VAL_RES_CYCLEISO=PASS'
    }
    else {
        Write-Val 'VAL_RES_CYCLEISO=FAIL'
        # already counted component fails
    }

    # ========== VAL_RES_WATCHDOG ==========
    $fx4 = New-ResFixture -Main $main
    [void]$tmpRoots.Add($fx4)
    $env:PIPELINE_REPO_BINDING_PATH = Join-Path $fx4 '.pipeline-local\repo-binding.json'
    $env:RESIDENT_DISPATCH_RESILIENCE_NOTIFY_DRY_RUN = '1'
    # Activate state
    [void](Invoke-StartMaxCycles -Repo $fx4 -MaxCycles 1 -IntervalSeconds 0)

    $wd = Join-Path $fx4 'scripts\Invoke-GitHubResidentDispatcherWatchdog.ps1'
    function Invoke-Wd([string]$Repo) {
        $rp = Join-Path $env:TEMP ('d028-wd-' + [guid]::NewGuid().ToString('n').Substring(0, 8) + '.txt')
        [System.IO.File]::WriteAllText($rp, '')
        $arg = '-NoProfile -ExecutionPolicy Bypass -File "' + $wd + '" -RepoRoot "' + $Repo +
            '" -ObserveSeconds 20 -ResultPath "' + $rp + '"'
        $p = Start-Process -FilePath 'C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe' `
            -ArgumentList $arg -WorkingDirectory $Repo -PassThru -WindowStyle Hidden
        $deadline = [datetime]::UtcNow.AddSeconds(90)
        while (-not $p.HasExited -and [datetime]::UtcNow -lt $deadline) {
            Start-Sleep -Milliseconds 400
        }
        if (-not $p.HasExited) {
            try { $p.Kill() } catch { }
        }
        $txt = ''
        if (Test-Path -LiteralPath $rp) {
            $txt = Get-Content -LiteralPath $rp -Raw -ErrorAction SilentlyContinue
        }
        return [pscustomobject]@{ ExitCode = [int]$p.ExitCode; Output = $txt }
    }

    # dead + deliberate
    [void](Stop-GitHubResidentDispatch -RepoRoot $fx4)
    $w1 = Invoke-Wd -Repo $fx4
    if ($w1.Output -match 'WATCHDOG_RESULT=DELIBERATE_SHUTDOWN') {
        Write-Val 'VAL_RES_WATCHDOG_DELIBERATE=PASS'
    }
    else {
        Write-Val ("VAL_RES_WATCHDOG_DELIBERATE=FAIL out={0}" -f (Get-OutSnippet $w1.Output 160))
        $fail++
    }

    # dead + no flag (error stop) — may attempt restart; capture notice
    [void](Record-GitHubResidentDispatchErrorStop -RepoRoot $fx4 -Reason 'SCRIPT_ERROR' -Detail 'fixture')
    $w2 = Invoke-Wd -Repo $fx4
    $capRest = Join-Path (Get-GitHubResidentDispatchDir -RepoRoot $fx4) 'watchdog-restart.capture.json'
    $capDown = Join-Path (Get-GitHubResidentDispatchDir -RepoRoot $fx4) 'watchdog-down.capture.json'
    $acted = ($w2.Output -match 'WATCHDOG_ACTION=RESTART' -or $w2.Output -match 'WATCHDOG_RESULT=RESTARTED' -or $w2.Output -match 'WATCHDOG_RESULT=START_FAILED')
    $noticed = (Test-Path -LiteralPath $capRest) -or (Test-Path -LiteralPath $capDown) `
        -or ($w2.Output -match 'RESILIENCE|GUARD|WATCHDOG_RESULT=RESTARTED|WATCHDOG_RESULT=START_FAILED')
    if ($acted -and $noticed) {
        Write-Val 'VAL_RES_WATCHDOG_RESTART_PATH=PASS'
    }
    else {
        Write-Val ("VAL_RES_WATCHDOG_RESTART_PATH=FAIL acted={0} noticed={1} out={2}" -f $acted, $noticed, (Get-OutSnippet $w2.Output 400))
        $fail++
    }

    # alive: start briefly in background then watchdog (same fixture env as Invoke-StartMaxCycles)
    $fx5 = New-ResFixture -Main $main
    [void]$tmpRoots.Add($fx5)
    $env:PIPELINE_REPO_BINDING_PATH = Join-Path $fx5 '.pipeline-local\repo-binding.json'
    $start5 = Join-Path $fx5 'scripts\Start-GitHubResidentDispatcher.ps1'
    $arg5 = '-NoProfile -ExecutionPolicy Bypass -File "' + $start5 + '" -Mode Watch -RepoRoot "' + $fx5 +
        '" -ResumeFromShutdown -IntervalSeconds 2'
    $psi5 = New-Object System.Diagnostics.ProcessStartInfo
    $psi5.FileName = 'C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe'
    $psi5.Arguments = $arg5
    $psi5.WorkingDirectory = $fx5
    $psi5.UseShellExecute = $false
    $psi5.CreateNoWindow = $true
    $psi5.RedirectStandardOutput = $false
    $psi5.RedirectStandardError = $false
    $psi5.EnvironmentVariables['RESIDENT_DISPATCH_TRUST_OVERRIDE'] = '1'
    $psi5.EnvironmentVariables['RESIDENT_DISPATCH_SKIP_FETCH'] = '1'
    $psi5.EnvironmentVariables['RESIDENT_DISPATCH_ORIGIN_REF'] = 'main'
    $psi5.EnvironmentVariables['RESIDENT_DISPATCH_RESILIENCE_NOTIFY_DRY_RUN'] = '1'
    $psi5.EnvironmentVariables['PIPELINE_REPO_BINDING_PATH'] = (Join-Path $fx5 '.pipeline-local\repo-binding.json')
    $p5 = [System.Diagnostics.Process]::Start($psi5)
    Start-Sleep -Seconds 6
    $aliveCheck = @(Find-GitHubResidentDispatcherProcesses -RepoRoot $fx5)
    Write-Val ("VAL_RES_WATCHDOG_ALIVE_PROBE count={0}" -f $aliveCheck.Count)
    $w3 = Invoke-Wd -Repo $fx5
    try {
        if (-not $p5.HasExited) { $p5.Kill() }
    }
    catch { }
    Start-Sleep -Milliseconds 500
    if ($w3.Output -match 'WATCHDOG_RESULT=ALIVE') {
        Write-Val 'VAL_RES_WATCHDOG_ALIVE=PASS'
    }
    else {
        Write-Val ("VAL_RES_WATCHDOG_ALIVE=FAIL out={0}" -f (Get-OutSnippet $w3.Output 240))
        $fail++
    }

    # Register dry-run shape (canonical repo; clear fixture binding env)
    $reg = Join-Path $main 'scripts\Register-GitHubResidentDispatcherWatchdogTask.ps1'
    $prevBind = $env:PIPELINE_REPO_BINDING_PATH
    Remove-Item Env:PIPELINE_REPO_BINDING_PATH -ErrorAction SilentlyContinue
    $regOut = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $reg -DryRun -RepoRoot $main 2>&1 | Out-String
    if (-not [string]::IsNullOrWhiteSpace($prevBind)) { $env:PIPELINE_REPO_BINDING_PATH = $prevBind }
    if ($regOut -match 'TASK_OVERRIDE_SHUTDOWN=NO' -and $regOut -match 'EVERY_5_MIN' -and $regOut -match 'DRY_RUN_OK') {
        Write-Val 'VAL_RES_WATCHDOG_REGISTER_DRYRUN=PASS'
    }
    else {
        Write-Val ("VAL_RES_WATCHDOG_REGISTER_DRYRUN=FAIL out={0}" -f (Get-OutSnippet $regOut 240))
        $fail++
    }

    # DISPATCH-044: kind and headline locks. Detail text and capture names stay as they were.
    function Test-D044Capture {
        param(
            [string]$Path,
            [string]$Kind,
            [string]$Headline,
            [string]$EmojiName,
            [string]$NextLine,
            [string]$BodyNeed
        )
        if (-not (Test-Path -LiteralPath $Path)) { return 'missing-capture' }
        $obj = ([System.IO.File]::ReadAllText($Path) | ConvertFrom-Json)
        $lines = @([string]$obj.text -split "`r?`n")
        $dash = Get-NotificationEmDash
        $emoji = Get-NotificationEmoji $EmojiName
        $expectHead = '{0} {1} {2} {3}' -f $emoji, $Headline, $dash, [string]$obj.job_id
        if ([string]$obj.kind -ne $Kind) { return ('kind=' + [string]$obj.kind) }
        if ($lines.Count -lt 1 -or $lines[0] -ne $expectHead) { return ('head=' + $lines[0]) }
        $nextOk = $false
        $bodyOk = [string]::IsNullOrWhiteSpace($BodyNeed)
        foreach ($ln in $lines) {
            if ($ln -eq ('Next: ' + $NextLine)) { $nextOk = $true }
            if (-not $bodyOk -and $ln.Contains($BodyNeed)) { $bodyOk = $true }
        }
        if (-not $nextOk) { return 'next-missing' }
        if (-not $bodyOk) { return 'body-missing' }
        return ''
    }
    function Invoke-D044Watchdog([string]$Repo) {
        $wdScript = Join-Path $Repo 'scripts\Invoke-GitHubResidentDispatcherWatchdog.ps1'
        $rp = Join-Path $env:TEMP ('d044-wd-' + [guid]::NewGuid().ToString('n').Substring(0, 8) + '.txt')
        [System.IO.File]::WriteAllText($rp, '')
        $arg = '-NoProfile -ExecutionPolicy Bypass -File "' + $wdScript + '" -RepoRoot "' + $Repo +
            '" -ObserveSeconds 5 -ResultPath "' + $rp + '"'
        $p = Start-Process -FilePath 'C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe' `
            -ArgumentList $arg -WorkingDirectory $Repo -PassThru -WindowStyle Hidden
        $deadline = [datetime]::UtcNow.AddSeconds(40)
        while (-not $p.HasExited -and [datetime]::UtcNow -lt $deadline) {
            Start-Sleep -Milliseconds 300
        }
        if (-not $p.HasExited) {
            try { $p.Kill() } catch { }
        }
        $txt = ''
        if (Test-Path -LiteralPath $rp) {
            $txt = [System.IO.File]::ReadAllText($rp)
        }
        return [pscustomobject]@{ ExitCode = [int]$p.ExitCode; Output = $txt }
    }
    function Write-D044GuardStub([string]$Repo, [string]$Body) {
        $utf8 = New-Object System.Text.UTF8Encoding $false
        $guardPath = Join-Path $Repo 'scripts\Start-GitHubResidentDispatcherGuarded.ps1'
        [System.IO.File]::WriteAllText($guardPath, ($Body -replace "`n", "`r`n"), $utf8)
    }

    $sendLock = Join-Path $here 'Send-TelegramLifecycleNotification.ps1'
    $lockDir = Join-Path $env:TEMP ('d044-kind-' + [guid]::NewGuid().ToString('n').Substring(0, 8))
    New-Item -ItemType Directory -Force -Path $lockDir | Out-Null
    $dashNext = 'No action needed ' + (Get-NotificationEmDash) + ' alpha will handle it in chat.'
    $kindCases = @(
        @{ Kind = 'STARTED'; Headline = 'Job started'; Emoji = 'inbox'; Next = 'No action needed.'; Body = 'Job update.' },
        @{ Kind = 'COMPLETED'; Headline = 'Done'; Emoji = 'green'; Next = 'No action needed.'; Body = 'Job completed.' },
        @{ Kind = 'FAILED'; Headline = 'Failed'; Emoji = 'red'; Next = $dashNext; Body = 'Job failed.' },
        @{ Kind = 'BLOCKED'; Headline = 'Blocked'; Emoji = 'red'; Next = $dashNext; Body = 'Job blocked.' }
    )
    $kindFail = ''
    foreach ($kc in $kindCases) {
        $cap = Join-Path $lockDir ($kc.Kind + '.capture.json')
        & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $sendLock -Kind $kc.Kind -JobId 'lock-job' -Project 'fixture-project' -DryRun -CapturePath $cap | Out-Null
        $why = Test-D044Capture -Path $cap -Kind $kc.Kind -Headline $kc.Headline -EmojiName $kc.Emoji -NextLine $kc.Next -BodyNeed $kc.Body
        if (-not [string]::IsNullOrWhiteSpace($why)) { $kindFail = $kc.Kind + ':' + $why; break }
    }
    if ([string]::IsNullOrWhiteSpace($kindFail)) {
        Write-Val 'VAL_RES_KIND_EXISTING=PASS'
    }
    else {
        Write-Val ("VAL_RES_KIND_EXISTING=FAIL {0}" -f $kindFail)
        $fail++
    }

    $fxMiss = New-ResFixture -Main $main
    [void]$tmpRoots.Add($fxMiss)
    $env:PIPELINE_REPO_BINDING_PATH = Join-Path $fxMiss '.pipeline-local\repo-binding.json'
    [void](Record-GitHubResidentDispatchErrorStop -RepoRoot $fxMiss -Reason 'SCRIPT_ERROR')
    Remove-Item -LiteralPath (Join-Path $fxMiss 'scripts\Start-GitHubResidentDispatcherGuarded.ps1') -Force
    $wMiss = Invoke-D044Watchdog -Repo $fxMiss
    $whyMiss = Test-D044Capture -Path (Join-Path (Get-GitHubResidentDispatchDir -RepoRoot $fxMiss) 'watchdog-down.capture.json') `
        -Kind 'BLOCKED' -Headline 'Blocked' -EmojiName 'red' -NextLine $dashNext `
        -BodyNeed 'Dispatcher is DOWN and could not be restarted (guard script missing). Recorded death reason: SCRIPT_ERROR'
    if ([string]::IsNullOrWhiteSpace($whyMiss) -and $wMiss.Output -match 'WATCHDOG_RESULT=START_FAILED') {
        Write-Val 'VAL_RES_NOTICE_GUARD_MISSING=PASS'
    }
    else {
        Write-Val ("VAL_RES_NOTICE_GUARD_MISSING=FAIL why={0} out={1}" -f $whyMiss, (Get-OutSnippet $wMiss.Output 240))
        $fail++
    }

    $failStub = @(
        'param([string]$RepoRoot = '''', [int]$ObserveSeconds = 25, [string]$ResultPath = '''')',
        'if (-not [string]::IsNullOrWhiteSpace($ResultPath)) {',
        '    $utf8 = New-Object System.Text.UTF8Encoding $false',
        '    [System.IO.File]::WriteAllText($ResultPath, "GUARDED_START_RESULT=NOOP`r`n", $utf8)',
        '}',
        'exit 4'
    ) -join "`n"
    $fxFail = New-ResFixture -Main $main
    [void]$tmpRoots.Add($fxFail)
    $env:PIPELINE_REPO_BINDING_PATH = Join-Path $fxFail '.pipeline-local\repo-binding.json'
    [void](Record-GitHubResidentDispatchErrorStop -RepoRoot $fxFail -Reason 'SCRIPT_ERROR')
    Write-D044GuardStub -Repo $fxFail -Body $failStub
    $wFail = Invoke-D044Watchdog -Repo $fxFail
    $whyFail = Test-D044Capture -Path (Join-Path (Get-GitHubResidentDispatchDir -RepoRoot $fxFail) 'watchdog-down.capture.json') `
        -Kind 'BLOCKED' -Headline 'Blocked' -EmojiName 'red' -NextLine $dashNext `
        -BodyNeed 'Dispatcher is DOWN and could not be restarted. Recorded death reason: SCRIPT_ERROR. Guard exit=4 status=STOPPED.'
    if ([string]::IsNullOrWhiteSpace($whyFail) -and $wFail.Output -match 'WATCHDOG_RESULT=START_FAILED') {
        Write-Val 'VAL_RES_NOTICE_RESTART_FAILED=PASS'
    }
    else {
        Write-Val ("VAL_RES_NOTICE_RESTART_FAILED=FAIL why={0} out={1}" -f $whyFail, (Get-OutSnippet $wFail.Output 280))
        $fail++
    }

    $okStub = @(
        'param([string]$RepoRoot = '''', [int]$ObserveSeconds = 25, [string]$ResultPath = '''')',
        'if (-not [string]::IsNullOrWhiteSpace($ResultPath)) {',
        '    $utf8 = New-Object System.Text.UTF8Encoding $false',
        '    [System.IO.File]::WriteAllText($ResultPath, "GUARDED_START_RESULT=STARTED`r`n", $utf8)',
        '}',
        '$note = ''Start-GitHubResidentDispatcher.ps1 '' + $RepoRoot',
        '$arg = ''-NoProfile -Command "Start-Sleep -Seconds 40 # '' + $note + ''"''',
        '$child = Start-Process -FilePath ''C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe'' -ArgumentList $arg -WindowStyle Hidden -PassThru',
        '$dir = Join-Path $RepoRoot ''.pipeline-local\github-resident-dispatch''',
        'if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }',
        '$lock = "pid=$($child.Id)`r`nstarted_at=$([datetime]::UtcNow.ToString(''o''))`r`nhost=$($env:COMPUTERNAME)`r`ncomponent=github-resident-dispatch`r`n"',
        '[System.IO.File]::WriteAllText((Join-Path $dir ''resident.lock''), $lock)',
        '$stamp = [datetime]::UtcNow.ToString(''o'')',
        '$state = ''{"shutdown":false,"status":"ACTIVE","reason":"SYNC_OK","updated_at":"'' + $stamp + ''"}''',
        '[System.IO.File]::WriteAllText((Join-Path $dir ''state.json''), $state)',
        'exit 0'
    ) -join "`n"
    $fxOk = New-ResFixture -Main $main
    [void]$tmpRoots.Add($fxOk)
    $env:PIPELINE_REPO_BINDING_PATH = Join-Path $fxOk '.pipeline-local\repo-binding.json'
    [void](Record-GitHubResidentDispatchErrorStop -RepoRoot $fxOk -Reason 'SCRIPT_ERROR')
    Write-D044GuardStub -Repo $fxOk -Body $okStub
    $wOk = Invoke-D044Watchdog -Repo $fxOk
    $whyOk = Test-D044Capture -Path (Join-Path (Get-GitHubResidentDispatchDir -RepoRoot $fxOk) 'watchdog-restart.capture.json') `
        -Kind 'RECOVERED' -Headline 'Recovered' -EmojiName 'green' -NextLine 'No action needed.' `
        -BodyNeed 'Dispatcher had died (reason=SCRIPT_ERROR) and was restarted by watchdog.'
    if ([string]::IsNullOrWhiteSpace($whyOk) -and $wOk.Output -match 'WATCHDOG_RESULT=RESTARTED') {
        Write-Val 'VAL_RES_NOTICE_RESTART_OK=PASS'
    }
    else {
        Write-Val ("VAL_RES_NOTICE_RESTART_OK=FAIL why={0} out={1}" -f $whyOk, (Get-OutSnippet $wOk.Output 320))
        $fail++
    }

    $fxSeat = New-ResFixture -Main $main
    [void]$tmpRoots.Add($fxSeat)
    $env:PIPELINE_REPO_BINDING_PATH = Join-Path $fxSeat '.pipeline-local\repo-binding.json'
    [void](Invoke-GitHubResidentSeatLostSelfStop -RepoRoot $fxSeat -Holder 'other-pc')
    $whySeat = Test-D044Capture -Path (Join-Path (Get-GitHubResidentDispatchDir -RepoRoot $fxSeat) 'seat-lost.capture.json') `
        -Kind 'RECOVERED' -Headline 'Recovered' -EmojiName 'green' -NextLine 'No action needed.' `
        -BodyNeed 'Dispatcher stopped because the active seat moved (holder=other-pc).'
    if ([string]::IsNullOrWhiteSpace($whySeat)) {
        Write-Val 'VAL_RES_NOTICE_SEAT_LOST=PASS'
    }
    else {
        Write-Val ("VAL_RES_NOTICE_SEAT_LOST=FAIL why={0}" -f $whySeat)
        $fail++
    }
    if ($w1.Output -match 'DELIBERATE_SHUTDOWN' -and $acted -and $w3.Output -match 'WATCHDOG_RESULT=ALIVE') {
        Write-Val 'VAL_RES_WATCHDOG=PASS'
    }
    else {
        Write-Val 'VAL_RES_WATCHDOG=FAIL'
        $fail++
    }
}
finally {
    Remove-Item Env:RESIDENT_DISPATCH_FORCE_SCRIPT_ERROR -ErrorAction SilentlyContinue
    Remove-Item Env:RESIDENT_DISPATCH_INJECT_CYCLE_ERROR -ErrorAction SilentlyContinue
    Remove-Item Env:RESIDENT_DISPATCH_TRUST_OVERRIDE -ErrorAction SilentlyContinue
    Remove-Item Env:RESIDENT_DISPATCH_SKIP_FETCH -ErrorAction SilentlyContinue
    Remove-Item Env:RESIDENT_DISPATCH_ORIGIN_REF -ErrorAction SilentlyContinue
    Remove-Item Env:RESIDENT_DISPATCH_RESILIENCE_NOTIFY_DRY_RUN -ErrorAction SilentlyContinue
    Remove-Item Env:PIPELINE_REPO_BINDING_PATH -ErrorAction SilentlyContinue
    Remove-Item Env:RESIDENT_VAL_COMMON_ROOT -ErrorAction SilentlyContinue
    $script:GitHubResidentDispatchResilienceNotifyDryRun = $false
    $script:GitHubResidentDispatchSkipFetch = $false
    $script:GitHubResidentDispatchTrustOverride = $null
    foreach ($r in $tmpRoots) {
        try {
            Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" -EA SilentlyContinue |
                Where-Object { $_.CommandLine -and $_.CommandLine -like ("*" + $r + "*") } |
                ForEach-Object { try { Stop-Process -Id $_.ProcessId -Force -EA SilentlyContinue } catch { } }
            Remove-Item -LiteralPath $r -Recurse -Force -ErrorAction SilentlyContinue
        }
        catch { }
    }
}

Write-Val ("GITHUB_RESIDENT_DISPATCHER_RESILIENCE_VALIDATION_RESULT fail={0}" -f $fail)
if ($fail -gt 0) { exit 1 }
exit 0
