<#
.SYNOPSIS
  Operator switch window for the GitHub resident dispatcher (DISPATCH-036/037).

.DESCRIPTION
  Stateless WinForms surface: every render re-runs Get-GitHubResidentDispatcherStatus.ps1.
  Start/Stop go only through the Guarded scripts with -ResultPath (no redirected-stdio wait).
  One Start button: override confirmation appears from Start when NOOP_SHUTDOWN_SET.

  -SelfTest runs headless assertions (VAL_SWITCH_*) without showing UI and without
  starting or stopping a real dispatcher.
#>
[CmdletBinding()]
param(
    [string]$RepoRoot = '',
    [switch]$SelfTest
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$script:SwitchScriptDir = Split-Path -Parent $PSCommandPath
$script:SwitchWindowScriptName = 'Show-GitHubResidentDispatcherSwitch.ps1'
$script:SwitchLauncherCmdName = 'Start-DispatcherSwitch.cmd'
$script:StatusScriptName = 'Get-GitHubResidentDispatcherStatus.ps1'
$script:GuardedStartScriptName = 'Start-GitHubResidentDispatcherGuarded.ps1'
$script:GuardedStopScriptName = 'Stop-GitHubResidentDispatcherGuarded.ps1'

function Get-SwitchRepoRoot {
    param([string]$Hint)
    if (-not [string]::IsNullOrWhiteSpace($Hint)) {
        return (Resolve-Path -LiteralPath $Hint).Path
    }
    return (Resolve-Path -LiteralPath (Join-Path $script:SwitchScriptDir '..')).Path
}

function Parse-DispatcherStatusLine {
    <#
      Maps one DISPATCHER_STATUS line to lamp + fields.
      Lamp: running | stopped | stopped_with_intent
    #>
    param([Parameter(Mandatory = $true)][string]$Line)
    $alive = 0
    $mode = 'none'
    $shutdown = $false
    $repo = 'unknown'
    if ($Line -match 'alive=(\d+)') { $alive = [int]$Matches[1] }
    if ($Line -match 'mode=(\S+)') { $mode = [string]$Matches[1] }
    if ($Line -match 'shutdown=(True|False)') { $shutdown = ($Matches[1] -eq 'True') }
    if ($Line -match 'repo=(\S+)') { $repo = [string]$Matches[1] }

    $lamp = 'stopped'
    if ($alive -gt 0 -and $mode -eq 'Watch') {
        $lamp = 'running'
    }
    elseif ($alive -eq 0 -and $shutdown) {
        $lamp = 'stopped_with_intent'
    }
    elseif ($alive -eq 0) {
        $lamp = 'stopped'
    }
    elseif ($alive -gt 0) {
        $lamp = 'running'
    }

    return [pscustomobject]@{
        Line     = $Line
        Alive    = $alive
        Mode     = $mode
        Shutdown = $shutdown
        Repo     = $repo
        Lamp     = $lamp
    }
}

function Get-SwitchInFlightJobIds {
    <#
      Display-only. Returns @{ Ok = bool; Ids = string[] }.
      Ok=$false => genuine read failure (caller shows "in-flight: unknown").
      Ok=$true with empty Ids => idle (caller shows "in-flight: none").

      DISPATCH-037 Change 3: empty-array bare `return @()` was unrolled to $null by
      PowerShell, which the UI treated as failure. Always return a structured object.
      Read with FileShare.ReadWrite so a dispatcher lock does not fail the display.
    #>
    param([Parameter(Mandatory = $true)][string]$RepoRoot)
    $empty = [string[]]@()
    try {
        $qPath = Join-Path $RepoRoot '.pipeline-local\github-resident-dispatch\queue.json'
        if (-not (Test-Path -LiteralPath $qPath)) {
            return [pscustomobject]@{ Ok = $true; Ids = $empty }
        }
        $raw = ''
        $fs = $null
        $sr = $null
        try {
            $fs = [System.IO.File]::Open(
                $qPath,
                [System.IO.FileMode]::Open,
                [System.IO.FileAccess]::Read,
                [System.IO.FileShare]::ReadWrite)
            $sr = New-Object System.IO.StreamReader($fs, [System.Text.Encoding]::UTF8, $true)
            $raw = $sr.ReadToEnd()
        }
        finally {
            if ($null -ne $sr) { $sr.Dispose() }
            if ($null -ne $fs) { $fs.Dispose() }
        }
        if ([string]::IsNullOrWhiteSpace($raw)) {
            return [pscustomobject]@{ Ok = $true; Ids = $empty }
        }
        $obj = $raw | ConvertFrom-Json
        $ids = New-Object System.Collections.Generic.List[string]
        foreach ($it in @($obj.items)) {
            if ($null -eq $it) { continue }
            $st = ''
            $jid = ''
            if ($null -ne $it.PSObject.Properties['status']) { $st = [string]$it.status }
            if ($null -ne $it.PSObject.Properties['job_id']) { $jid = [string]$it.job_id }
            if ($st -ne 'terminal' -and -not [string]::IsNullOrWhiteSpace($jid)) {
                [void]$ids.Add($jid)
            }
        }
        return [pscustomobject]@{ Ok = $true; Ids = [string[]]@($ids.ToArray()) }
    }
    catch {
        return [pscustomobject]@{ Ok = $false; Ids = $empty }
    }
}

function Format-SwitchInFlightLine {
    param([Parameter(Mandatory = $true)]$InFlight)
    if ($null -eq $InFlight -or -not [bool]$InFlight.Ok) {
        return 'in-flight: unknown'
    }
    $ids = @($InFlight.Ids)
    if ($ids.Count -eq 0) {
        return 'in-flight: none'
    }
    return ('in-flight: {0}' -f ($ids -join ', '))
}

function Get-SwitchGuardedStartCommandLine {
    <#
      Builds the powershell.exe argument string for Guarded Start.
      -OverrideShutdown / -ForceClaimSeat only when requested. -ResultPath always.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$ScriptsDir,
        [Parameter(Mandatory = $true)][string]$RepoRoot,
        [Parameter(Mandatory = $true)][string]$ResultPath,
        [switch]$OverrideShutdown,
        [switch]$ForceClaimSeat
    )
    $ps1 = Join-Path $ScriptsDir $script:GuardedStartScriptName
    $parts = New-Object System.Collections.Generic.List[string]
    [void]$parts.Add('-NoProfile')
    [void]$parts.Add('-ExecutionPolicy')
    [void]$parts.Add('Bypass')
    [void]$parts.Add('-File')
    [void]$parts.Add(('"{0}"' -f $ps1))
    [void]$parts.Add('-RepoRoot')
    [void]$parts.Add(('"{0}"' -f $RepoRoot))
    [void]$parts.Add('-ResultPath')
    [void]$parts.Add(('"{0}"' -f $ResultPath))
    if ($OverrideShutdown) {
        [void]$parts.Add('-OverrideShutdown')
    }
    if ($ForceClaimSeat) {
        [void]$parts.Add('-ForceClaimSeat')
    }
    return ($parts -join ' ')
}

function Get-SwitchGuardedStopCommandLine {
    param(
        [Parameter(Mandatory = $true)][string]$ScriptsDir,
        [Parameter(Mandatory = $true)][string]$RepoRoot,
        [Parameter(Mandatory = $true)][string]$ResultPath,
        [string]$HandoverTo = ''
    )
    $ps1 = Join-Path $ScriptsDir $script:GuardedStopScriptName
    $cl = '-NoProfile -ExecutionPolicy Bypass -File "{0}" -RepoRoot "{1}" -ResultPath "{2}"' -f `
        $ps1, $RepoRoot, $ResultPath
    if (-not [string]::IsNullOrWhiteSpace($HandoverTo)) {
        $cl = $cl + (' -HandoverTo "{0}"' -f $HandoverTo)
    }
    return $cl
}

function Format-SwitchSeatLine {
    <#
      DISPATCH-038: display seat from local clone file (holder / handover_to).
    #>
    param($Seat, $Identity)
    if ($null -eq $Identity -or -not [bool]$Identity.Enabled) {
        return 'seat: (disabled — no installation identity)'
    }
    if ($null -eq $Seat -or -not [bool]$Seat.Ok) {
        $why = 'unreadable'
        if ($null -ne $Seat -and -not [string]::IsNullOrWhiteSpace([string]$Seat.Reason)) {
            $why = [string]$Seat.Reason
        }
        return ('seat: unreadable ({0})' -f $why)
    }
    $holder = 'vacant'
    if ($null -ne $Seat.Holder -and -not [string]::IsNullOrWhiteSpace([string]$Seat.Holder)) {
        $holder = [string]$Seat.Holder
    }
    $ho = 'none'
    if ($null -ne $Seat.HandoverTo -and -not [string]::IsNullOrWhiteSpace([string]$Seat.HandoverTo)) {
        $ho = [string]$Seat.HandoverTo
    }
    return ('seat: holder={0}  handover_to={1}  self={2}' -f $holder, $ho, [string]$Identity.InstallationId)
}

function Test-SwitchHandoverVisible {
    param($Identity, $Seat, $Parsed)
    if ($null -eq $Identity -or -not [bool]$Identity.Enabled) { return $false }
    if ([string]::IsNullOrWhiteSpace([string]$Identity.PeerInstallationId)) { return $false }
    if ($null -eq $Seat -or -not [bool]$Seat.Ok) { return $false }
    if ($null -eq $Seat.Holder -or [string]$Seat.Holder -ne [string]$Identity.InstallationId) { return $false }
    if ($null -eq $Parsed -or [int]$Parsed.Alive -le 0) { return $false }
    return $true
}

function Test-SwitchGuardedOnlyCommandLine {
    param([Parameter(Mandatory = $true)][string]$CommandLine)
    $hasStart = $CommandLine -match [regex]::Escape($script:GuardedStartScriptName)
    $hasStop = $CommandLine -match [regex]::Escape($script:GuardedStopScriptName)
    $hasDirect = ($CommandLine -match 'Start-GitHubResidentDispatcher\.ps1\b') `
        -or ($CommandLine -match 'Stop-Process') `
        -or ($CommandLine -match 'taskkill')
    if ($hasStart -and $hasStop) { return $false }
    if (-not ($hasStart -or $hasStop)) { return $false }
    if ($hasDirect) { return $false }
    return $true
}

function Invoke-SwitchGuardedScript {
    <#
      DISPATCH-037 Change 1: wait only for the guarded script process exit.
      No RedirectStandardOutput/Error — long-lived grandchildren must not hold pipes.
      Result lines come from -ResultPath sidecar.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$ArgumentList,
        [Parameter(Mandatory = $true)][string]$ResultPath,
        [int]$TimeoutSec = 120
    )
    $psExe = 'C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe'
    if (Test-Path -LiteralPath $ResultPath) {
        Remove-Item -LiteralPath $ResultPath -Force -ErrorAction SilentlyContinue
    }
    $p = Start-Process -FilePath $psExe -ArgumentList $ArgumentList `
        -PassThru -WindowStyle Hidden
    $exited = $p.WaitForExit([Math]::Max(1000, $TimeoutSec * 1000))
    if (-not $exited) {
        try { Stop-Process -Id $p.Id -Force -ErrorAction SilentlyContinue } catch { }
        return [pscustomobject]@{
            ExitCode = -1
            Lines    = @('SWITCH_INVOKE_TIMEOUT')
            TimedOut = $true
        }
    }
    $lines = @()
    if (Test-Path -LiteralPath $ResultPath) {
        $lines = @(Get-Content -LiteralPath $ResultPath -ErrorAction SilentlyContinue)
    }
    return [pscustomobject]@{
        ExitCode = [int]$p.ExitCode
        Lines    = $lines
        TimedOut = $false
    }
}

function Invoke-SwitchStatusScript {
    <#
      Status spawns nothing long-lived; redirected capture is fine (out of Change 1 scope).
    #>
    param(
        [Parameter(Mandatory = $true)][string]$ScriptsDir,
        [Parameter(Mandatory = $true)][string]$RepoRoot
    )
    $psExe = 'C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe'
    $statusPs1 = Join-Path $ScriptsDir $script:StatusScriptName
    $arg = '-NoProfile -ExecutionPolicy Bypass -File "{0}" -RepoRoot "{1}"' -f $statusPs1, $RepoRoot
    $tmpOut = Join-Path $env:TEMP ('d037-status-' + [guid]::NewGuid().ToString('n').Substring(0, 10) + '.out.txt')
    $tmpErr = $tmpOut + '.err'
    try {
        $p = Start-Process -FilePath $psExe -ArgumentList $arg `
            -Wait -PassThru -NoNewWindow `
            -RedirectStandardOutput $tmpOut -RedirectStandardError $tmpErr
        $lines = @()
        if (Test-Path -LiteralPath $tmpOut) {
            $lines += @(Get-Content -LiteralPath $tmpOut -ErrorAction SilentlyContinue)
        }
        if (Test-Path -LiteralPath $tmpErr) {
            $errLines = @(Get-Content -LiteralPath $tmpErr -ErrorAction SilentlyContinue)
            if ($errLines.Count -gt 0) { $lines += $errLines }
        }
        return [pscustomobject]@{ ExitCode = [int]$p.ExitCode; Lines = $lines }
    }
    finally {
        Remove-Item -LiteralPath $tmpOut, $tmpErr -Force -ErrorAction SilentlyContinue
    }
}

function New-SwitchResultPath {
    return (Join-Path $env:TEMP ('d037-switch-' + [guid]::NewGuid().ToString('n').Substring(0, 12) + '.result.txt'))
}

function Invoke-SwitchSelfTest {
    $fail = 0
    function Write-Val([string]$m) { Write-Output $m }

    # --- VAL_SWITCH_STATUS_PARSE ---
    $pWatch = Parse-DispatcherStatusLine 'DISPATCHER_STATUS alive=13880 mode=Watch shutdown=False repo=example/served-repo'
    $pStop = Parse-DispatcherStatusLine 'DISPATCHER_STATUS alive=0 mode=none shutdown=False repo=example/served-repo'
    $pIntent = Parse-DispatcherStatusLine 'DISPATCHER_STATUS alive=0 mode=none shutdown=True repo=example/served-repo'
    if ($pWatch.Lamp -eq 'running' -and $pWatch.Alive -eq 13880 -and $pWatch.Mode -eq 'Watch' `
            -and $pWatch.Repo -eq 'example/served-repo' -and -not $pWatch.Shutdown `
            -and $pStop.Lamp -eq 'stopped' -and $pStop.Alive -eq 0 -and -not $pStop.Shutdown `
            -and $pIntent.Lamp -eq 'stopped_with_intent' -and $pIntent.Shutdown `
            -and $pIntent.Alive -eq 0) {
        Write-Val 'VAL_SWITCH_STATUS_PARSE=PASS'
    }
    else {
        Write-Val ("VAL_SWITCH_STATUS_PARSE=FAIL w={0}/{1}/{2} s={3}/{4} i={5}/{6}" -f `
                $pWatch.Lamp, $pWatch.Alive, $pWatch.Mode, $pStop.Lamp, $pStop.Alive, `
                $pIntent.Lamp, $pIntent.Shutdown)
        $fail++
    }

    # --- VAL_SWITCH_NO_OVERRIDE_DEFAULT / VAL_SWITCH_MERGED_OVERRIDE ---
    $scriptsDir = $script:SwitchScriptDir
    $repo = 'C:\Users\Example\Documents\ExampleProject'
    $rpMain = New-SwitchResultPath
    $rpOv = New-SwitchResultPath
    $mainStart = Get-SwitchGuardedStartCommandLine -ScriptsDir $scriptsDir -RepoRoot $repo -ResultPath $rpMain
    $ovStart = Get-SwitchGuardedStartCommandLine -ScriptsDir $scriptsDir -RepoRoot $repo -ResultPath $rpOv -OverrideShutdown
    if ($mainStart -notmatch 'OverrideShutdown' -and $ovStart -match 'OverrideShutdown' `
            -and $mainStart -match 'ResultPath' -and $ovStart -match 'ResultPath' `
            -and $ovStart -match [regex]::Escape($script:GuardedStartScriptName)) {
        Write-Val 'VAL_SWITCH_NO_OVERRIDE_DEFAULT=PASS'
        Write-Val 'VAL_SWITCH_MERGED_OVERRIDE=PASS'
    }
    else {
        Write-Val ("VAL_SWITCH_NO_OVERRIDE_DEFAULT=FAIL mainHasOv={0} ovHasOv={1}" -f `
                ($mainStart -match 'OverrideShutdown'), ($ovStart -match 'OverrideShutdown'))
        Write-Val 'VAL_SWITCH_MERGED_OVERRIDE=FAIL'
        $fail += 2
    }

    # --- VAL_SWITCH_GUARDED_ONLY ---
    $rpStop = New-SwitchResultPath
    $stopCl = Get-SwitchGuardedStopCommandLine -ScriptsDir $scriptsDir -RepoRoot $repo -ResultPath $rpStop
    $gMain = Test-SwitchGuardedOnlyCommandLine -CommandLine $mainStart
    $gOv = Test-SwitchGuardedOnlyCommandLine -CommandLine $ovStart
    $gStop = Test-SwitchGuardedOnlyCommandLine -CommandLine $stopCl
    $badDirect = '-NoProfile -File "C:\x\scripts\Start-GitHubResidentDispatcher.ps1" -Mode Watch'
    $gBad = Test-SwitchGuardedOnlyCommandLine -CommandLine $badDirect
    if ($gMain -and $gOv -and $gStop -and -not $gBad `
            -and $mainStart -match [regex]::Escape($script:GuardedStartScriptName) `
            -and $stopCl -match [regex]::Escape($script:GuardedStopScriptName)) {
        Write-Val 'VAL_SWITCH_GUARDED_ONLY=PASS'
    }
    else {
        Write-Val ("VAL_SWITCH_GUARDED_ONLY=FAIL main={0} ov={1} stop={2} bad={3}" -f `
                $gMain, $gOv, $gStop, $gBad)
        $fail++
    }

    # --- VAL_SWITCH_LAUNCHER ---
    $cmdPath = Join-Path $scriptsDir $script:SwitchLauncherCmdName
    $cmdOk = $false
    if (Test-Path -LiteralPath $cmdPath) {
        $cmdText = Get-Content -LiteralPath $cmdPath -Raw -Encoding UTF8
        $cmdOk = ($cmdText -match [regex]::Escape($script:SwitchWindowScriptName)) `
            -and ($cmdText -match 'REPO' -or $cmdText -match 'RepoRoot' -or $cmdText -match '%~dp0') `
            -and ($cmdText -match 'powershell')
    }
    if ($cmdOk) {
        Write-Val 'VAL_SWITCH_LAUNCHER=PASS'
    }
    else {
        Write-Val ("VAL_SWITCH_LAUNCHER=FAIL pathExists={0}" -f (Test-Path -LiteralPath $cmdPath))
        $fail++
    }

    # --- VAL_SWITCH_INFLIGHT_NONE / UNKNOWN (+ parked id) ---
    $fxRoot = Join-Path $env:TEMP ('d037-inflight-' + [guid]::NewGuid().ToString('n').Substring(0, 10))
    $qDir = Join-Path $fxRoot '.pipeline-local\github-resident-dispatch'
    New-Item -ItemType Directory -Force -Path $qDir | Out-Null
    $utf8 = New-Object System.Text.UTF8Encoding $false
    $qNone = Join-Path $qDir 'queue.json'
    [System.IO.File]::WriteAllText($qNone, (([ordered]@{
                    schema_version = 1
                    items          = @(
                        [ordered]@{ job_id = 'JOB-TERMINAL-001'; status = 'terminal' }
                    )
                } | ConvertTo-Json -Depth 5) + "`n"), $utf8)
    $rNone = Get-SwitchInFlightJobIds -RepoRoot $fxRoot
    $lineNone = Format-SwitchInFlightLine -InFlight $rNone
    if ([bool]$rNone.Ok -and @($rNone.Ids).Count -eq 0 -and $lineNone -eq 'in-flight: none') {
        Write-Val 'VAL_SWITCH_INFLIGHT_NONE=PASS'
    }
    else {
        Write-Val ("VAL_SWITCH_INFLIGHT_NONE=FAIL ok={0} ids={1} line={2}" -f `
                [bool]$rNone.Ok, (@($rNone.Ids) -join ','), $lineNone)
        $fail++
    }

    $fxBad = Join-Path $env:TEMP ('d037-inflight-bad-' + [guid]::NewGuid().ToString('n').Substring(0, 10))
    $qBadDir = Join-Path $fxBad '.pipeline-local\github-resident-dispatch'
    New-Item -ItemType Directory -Force -Path $qBadDir | Out-Null
    [System.IO.File]::WriteAllText((Join-Path $qBadDir 'queue.json'), "{ not-json `n", $utf8)
    $rBad = Get-SwitchInFlightJobIds -RepoRoot $fxBad
    $lineBad = Format-SwitchInFlightLine -InFlight $rBad
    if (-not [bool]$rBad.Ok -and $lineBad -eq 'in-flight: unknown') {
        Write-Val 'VAL_SWITCH_INFLIGHT_UNKNOWN=PASS'
    }
    else {
        Write-Val ("VAL_SWITCH_INFLIGHT_UNKNOWN=FAIL ok={0} line={1}" -f [bool]$rBad.Ok, $lineBad)
        $fail++
    }

    $fxPark = Join-Path $env:TEMP ('d037-inflight-park-' + [guid]::NewGuid().ToString('n').Substring(0, 10))
    $qParkDir = Join-Path $fxPark '.pipeline-local\github-resident-dispatch'
    New-Item -ItemType Directory -Force -Path $qParkDir | Out-Null
    [System.IO.File]::WriteAllText((Join-Path $qParkDir 'queue.json'), (([ordered]@{
                    schema_version = 1
                    items          = @(
                        [ordered]@{ job_id = 'JOB-PARKED-001'; status = 'parked' }
                    )
                } | ConvertTo-Json -Depth 5) + "`n"), $utf8)
    $rPark = Get-SwitchInFlightJobIds -RepoRoot $fxPark
    $linePark = Format-SwitchInFlightLine -InFlight $rPark
    if ([bool]$rPark.Ok -and ($rPark.Ids -contains 'JOB-PARKED-001') -and $linePark -match 'JOB-PARKED-001') {
        Write-Val 'VAL_SWITCH_INFLIGHT_PARKED=PASS'
    }
    else {
        Write-Val ("VAL_SWITCH_INFLIGHT_PARKED=FAIL ok={0} line={1}" -f [bool]$rPark.Ok, $linePark)
        $fail++
    }
    Remove-Item -LiteralPath $fxRoot, $fxBad, $fxPark -Recurse -Force -ErrorAction SilentlyContinue

    # --- VAL_SWITCH_START_NO_HANG ---
    # Stand-in guarded script: write ResultPath, spawn long-lived child that inherits
    # stdio, then exit. Invoke path must return quickly with result lines.
    $standPs1 = Join-Path $scriptsDir 'fixtures\dispatch-037\StandIn-GuardedStart.ps1'
    $childMarker = Join-Path $scriptsDir 'fixtures\dispatch-037\child.alive'
    if (Test-Path -LiteralPath $childMarker) {
        Remove-Item -LiteralPath $childMarker -Force -ErrorAction SilentlyContinue
    }
    $rpHang = New-SwitchResultPath
    $hangArg = ('-NoProfile -ExecutionPolicy Bypass -File "{0}" -RepoRoot "{1}" -ResultPath "{2}"' -f `
        $standPs1, $repo, $rpHang)
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $hangResult = Invoke-SwitchGuardedScript -ArgumentList $hangArg -ResultPath $rpHang -TimeoutSec 30
    $sw.Stop()
    $elapsedMs = [int]$sw.ElapsedMilliseconds
    $gotStarted = $false
    $lineJoin = ''
    foreach ($ln in @($hangResult.Lines)) {
        if ([string]$ln -match 'GUARDED_START_RESULT=STARTED') { $gotStarted = $true }
        if ($lineJoin.Length -gt 0) { $lineJoin += '|' }
        $lineJoin += [string]$ln
    }
    if (Test-Path -LiteralPath $childMarker) {
        $cid = 0
        [void][int]::TryParse((Get-Content -LiteralPath $childMarker -Raw).Trim(), [ref]$cid)
        if ($cid -gt 0) {
            try { Stop-Process -Id $cid -Force -ErrorAction SilentlyContinue } catch { }
        }
        Remove-Item -LiteralPath $childMarker -Force -ErrorAction SilentlyContinue
    }
    Remove-Item -LiteralPath $rpHang -Force -ErrorAction SilentlyContinue
    if (-not [bool]$hangResult.TimedOut -and $elapsedMs -lt 15000 -and $gotStarted) {
        Write-Val ("VAL_SWITCH_START_NO_HANG=PASS elapsedMs={0}" -f $elapsedMs)
    }
    else {
        Write-Val ("VAL_SWITCH_START_NO_HANG=FAIL timedOut={0} elapsedMs={1} gotStarted={2} lines={3}" -f `
                [bool]$hangResult.TimedOut, $elapsedMs, $gotStarted, $lineJoin)
        $fail++
    }

    # --- DISPATCH-038: VAL_SWITCH_SEAT_DISPLAY / HANDOVER_CL / FORCE_CLAIM_CL ---
    $fakeIdent = [pscustomobject]@{
        Enabled = $true; InstallationId = 'sub-pc'; PeerInstallationId = 'main-pc'
    }
    $fakeSeat = [pscustomobject]@{
        Ok = $true; Present = $true; Holder = 'sub-pc'; HandoverTo = $null; Reason = ''
    }
    $seatLine = Format-SwitchSeatLine -Seat $fakeSeat -Identity $fakeIdent
    $disabledLine = Format-SwitchSeatLine -Seat $fakeSeat -Identity ([pscustomobject]@{ Enabled = $false })
    if ($seatLine -match 'holder=sub-pc' -and $seatLine -match 'self=sub-pc' `
            -and $disabledLine -match 'disabled') {
        Write-Val 'VAL_SWITCH_SEAT_DISPLAY=PASS'
    }
    else {
        Write-Val ("VAL_SWITCH_SEAT_DISPLAY=FAIL line={0} disabled={1}" -f $seatLine, $disabledLine)
        $fail++
    }

    $rpHo = New-SwitchResultPath
    $hoCl = Get-SwitchGuardedStopCommandLine -ScriptsDir $scriptsDir -RepoRoot $repo `
        -ResultPath $rpHo -HandoverTo 'main-pc'
    $parsedRun = Parse-DispatcherStatusLine 'DISPATCHER_STATUS alive=1 mode=Watch shutdown=False repo=x'
    $vis = Test-SwitchHandoverVisible -Identity $fakeIdent -Seat $fakeSeat -Parsed $parsedRun
    $visNoPeer = Test-SwitchHandoverVisible -Identity ([pscustomobject]@{
            Enabled = $true; InstallationId = 'sub-pc'; PeerInstallationId = ''
        }) -Seat $fakeSeat -Parsed $parsedRun
    if ($hoCl -match 'HandoverTo' -and $hoCl -match 'main-pc' `
            -and $hoCl -match [regex]::Escape($script:GuardedStopScriptName) `
            -and $vis -and -not $visNoPeer) {
        Write-Val 'VAL_SWITCH_HANDOVER_CL=PASS'
    }
    else {
        Write-Val ("VAL_SWITCH_HANDOVER_CL=FAIL cl={0} vis={1} visNoPeer={2}" -f $hoCl, $vis, $visNoPeer)
        $fail++
    }

    $rpFc = New-SwitchResultPath
    $fcCl = Get-SwitchGuardedStartCommandLine -ScriptsDir $scriptsDir -RepoRoot $repo `
        -ResultPath $rpFc -ForceClaimSeat
    $fcDefault = Get-SwitchGuardedStartCommandLine -ScriptsDir $scriptsDir -RepoRoot $repo `
        -ResultPath $rpFc
    if ($fcCl -match 'ForceClaimSeat' -and $fcDefault -notmatch 'ForceClaimSeat' `
            -and (Test-SwitchGuardedOnlyCommandLine -CommandLine $fcCl)) {
        Write-Val 'VAL_SWITCH_FORCE_CLAIM_CL=PASS'
    }
    else {
        Write-Val ("VAL_SWITCH_FORCE_CLAIM_CL=FAIL fc={0} defHas={1}" -f `
                ($fcCl -match 'ForceClaimSeat'), ($fcDefault -match 'ForceClaimSeat'))
        $fail++
    }

    Write-Val ("DISPATCHER_SWITCH_SELFTEST_RESULT fail={0}" -f $fail)
    if ($fail -gt 0) { exit 1 }
    exit 0
}

if ($SelfTest) {
    Invoke-SwitchSelfTest
}

# ----- WinForms operator surface -----
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

$repoRoot = Get-SwitchRepoRoot -Hint $RepoRoot
$scriptsDir = $script:SwitchScriptDir

# DISPATCH-038: seat helpers (identity / local seat file).
$rbCommon = Join-Path $scriptsDir 'RepoBindingCommon.ps1'
if (Test-Path -LiteralPath $rbCommon) { . $rbCommon }
. (Join-Path $scriptsDir 'ApprovalGateCommon.ps1')
. (Join-Path $scriptsDir 'PipelineFinalizerCommon.ps1')
. (Join-Path $scriptsDir 'PipelineControlPlaneHostCommon.ps1')
. (Join-Path $scriptsDir 'SingleJobExecutionScopeCommon.ps1')
. (Join-Path $scriptsDir 'JobIntakeCommon.ps1')
. (Join-Path $scriptsDir 'AgentAdapterCommon.ps1')
. (Join-Path $scriptsDir 'AgentTaskBridgeCommon.ps1')
. (Join-Path $scriptsDir 'GitHubResidentDispatchCommon.ps1')

$form = New-Object System.Windows.Forms.Form
$form.Text = 'Dispatcher Switch'
$form.Size = New-Object System.Drawing.Size(560, 500)
$form.StartPosition = 'CenterScreen'
$form.FormBorderStyle = 'FixedDialog'
$form.MaximizeBox = $false

$lblLamp = New-Object System.Windows.Forms.Label
$lblLamp.Location = New-Object System.Drawing.Point(16, 16)
$lblLamp.Size = New-Object System.Drawing.Size(520, 28)
$lblLamp.Font = New-Object System.Drawing.Font('Segoe UI', 12, [System.Drawing.FontStyle]::Bold)

$lblRepo = New-Object System.Windows.Forms.Label
$lblRepo.Location = New-Object System.Drawing.Point(16, 52)
$lblRepo.Size = New-Object System.Drawing.Size(520, 22)

$lblPidMode = New-Object System.Windows.Forms.Label
$lblPidMode.Location = New-Object System.Drawing.Point(16, 76)
$lblPidMode.Size = New-Object System.Drawing.Size(520, 22)

$lblSeat = New-Object System.Windows.Forms.Label
$lblSeat.Location = New-Object System.Drawing.Point(16, 100)
$lblSeat.Size = New-Object System.Drawing.Size(520, 22)

$lblInFlight = New-Object System.Windows.Forms.Label
$lblInFlight.Location = New-Object System.Drawing.Point(16, 126)
$lblInFlight.Size = New-Object System.Drawing.Size(520, 40)

$txtLog = New-Object System.Windows.Forms.TextBox
$txtLog.Location = New-Object System.Drawing.Point(16, 172)
$txtLog.Size = New-Object System.Drawing.Size(512, 140)
$txtLog.Multiline = $true
$txtLog.ScrollBars = 'Vertical'
$txtLog.ReadOnly = $true
$txtLog.Font = New-Object System.Drawing.Font('Consolas', 9)

$btnRefresh = New-Object System.Windows.Forms.Button
$btnRefresh.Text = 'Refresh'
$btnRefresh.Location = New-Object System.Drawing.Point(16, 328)
$btnRefresh.Size = New-Object System.Drawing.Size(100, 32)

$btnStart = New-Object System.Windows.Forms.Button
$btnStart.Text = 'Start'
$btnStart.Location = New-Object System.Drawing.Point(128, 328)
$btnStart.Size = New-Object System.Drawing.Size(100, 32)

$btnStop = New-Object System.Windows.Forms.Button
$btnStop.Text = 'Stop'
$btnStop.Location = New-Object System.Drawing.Point(240, 328)
$btnStop.Size = New-Object System.Drawing.Size(100, 32)

$btnHandover = New-Object System.Windows.Forms.Button
$btnHandover.Text = 'Hand over'
$btnHandover.Location = New-Object System.Drawing.Point(352, 328)
$btnHandover.Size = New-Object System.Drawing.Size(120, 32)
$btnHandover.Visible = $false

$btnForceClaim = New-Object System.Windows.Forms.Button
$btnForceClaim.Text = 'Force-claim seat'
$btnForceClaim.Location = New-Object System.Drawing.Point(16, 368)
$btnForceClaim.Size = New-Object System.Drawing.Size(140, 32)
$btnForceClaim.Visible = $false

$form.Controls.AddRange(@(
        $lblLamp, $lblRepo, $lblPidMode, $lblSeat, $lblInFlight, $txtLog,
        $btnRefresh, $btnStart, $btnStop, $btnHandover, $btnForceClaim
    ))

$script:SwitchLastInFlight = @()
$script:SwitchLastIdentity = $null
$script:SwitchLastSeat = $null
$script:SwitchLastParsed = $null
$script:SwitchOfferForceClaim = $false
$script:SwitchLastSeatHolder = ''

function Append-SwitchLog([string]$Line) {
    if ([string]::IsNullOrWhiteSpace($Line)) { return }
    $txtLog.AppendText($Line + [Environment]::NewLine)
}

function Show-SwitchOverrideConfirmDialog {
    $confirmForm = New-Object System.Windows.Forms.Form
    $confirmForm.Text = 'Clear intentional shutdown'
    $confirmForm.Size = New-Object System.Drawing.Size(420, 180)
    $confirmForm.StartPosition = 'CenterParent'
    $confirmForm.FormBorderStyle = 'FixedDialog'
    $confirmForm.MaximizeBox = $false
    $confirmForm.MinimizeBox = $false

    $lbl = New-Object System.Windows.Forms.Label
    $lbl.Location = New-Object System.Drawing.Point(12, 12)
    $lbl.Size = New-Object System.Drawing.Size(380, 48)
    $lbl.Text = 'An intentional-shutdown flag is set. Clearing it and starting requires confirmation (Guarded Start -OverrideShutdown).'

    $chk = New-Object System.Windows.Forms.CheckBox
    $chk.Location = New-Object System.Drawing.Point(12, 68)
    $chk.Size = New-Object System.Drawing.Size(380, 24)
    $chk.Text = 'I understand — clear the intent and start'

    $ok = New-Object System.Windows.Forms.Button
    $ok.Text = 'Start with override'
    $ok.Location = New-Object System.Drawing.Point(200, 104)
    $ok.Size = New-Object System.Drawing.Size(100, 28)
    $ok.Enabled = $false
    $ok.DialogResult = [System.Windows.Forms.DialogResult]::OK

    $cancel = New-Object System.Windows.Forms.Button
    $cancel.Text = 'Cancel'
    $cancel.Location = New-Object System.Drawing.Point(310, 104)
    $cancel.Size = New-Object System.Drawing.Size(80, 28)
    $cancel.DialogResult = [System.Windows.Forms.DialogResult]::Cancel

    $chk.Add_CheckedChanged({ $ok.Enabled = $chk.Checked })
    $confirmForm.Controls.AddRange(@($lbl, $chk, $ok, $cancel))
    $confirmForm.AcceptButton = $ok
    $confirmForm.CancelButton = $cancel

    $dr = $confirmForm.ShowDialog($form)
    $confirmed = [bool]$chk.Checked
    $confirmForm.Dispose()
    return ($dr -eq [System.Windows.Forms.DialogResult]::OK -and $confirmed)
}

function Show-SwitchForceClaimConfirmDialog {
    param([string]$Holder)
    $confirmForm = New-Object System.Windows.Forms.Form
    $confirmForm.Text = 'Force-claim the seat'
    $confirmForm.Size = New-Object System.Drawing.Size(440, 200)
    $confirmForm.StartPosition = 'CenterParent'
    $confirmForm.FormBorderStyle = 'FixedDialog'
    $confirmForm.MaximizeBox = $false
    $confirmForm.MinimizeBox = $false

    $lbl = New-Object System.Windows.Forms.Label
    $lbl.Location = New-Object System.Drawing.Point(12, 12)
    $lbl.Size = New-Object System.Drawing.Size(400, 60)
    $lbl.Text = ("The seat is held by '{0}'. Force-claiming displaces that holder and starts this installation. Use only when the holder died without releasing." -f $Holder)

    $chk = New-Object System.Windows.Forms.CheckBox
    $chk.Location = New-Object System.Drawing.Point(12, 80)
    $chk.Size = New-Object System.Drawing.Size(400, 24)
    $chk.Text = 'I understand — take the seat and start'

    $ok = New-Object System.Windows.Forms.Button
    $ok.Text = 'Force-claim'
    $ok.Location = New-Object System.Drawing.Point(220, 120)
    $ok.Size = New-Object System.Drawing.Size(100, 28)
    $ok.Enabled = $false
    $ok.DialogResult = [System.Windows.Forms.DialogResult]::OK

    $cancel = New-Object System.Windows.Forms.Button
    $cancel.Text = 'Cancel'
    $cancel.Location = New-Object System.Drawing.Point(330, 120)
    $cancel.Size = New-Object System.Drawing.Size(80, 28)
    $cancel.DialogResult = [System.Windows.Forms.DialogResult]::Cancel

    $chk.Add_CheckedChanged({ $ok.Enabled = $chk.Checked })
    $confirmForm.Controls.AddRange(@($lbl, $chk, $ok, $cancel))
    $confirmForm.AcceptButton = $ok
    $confirmForm.CancelButton = $cancel

    $dr = $confirmForm.ShowDialog($form)
    $confirmed = [bool]$chk.Checked
    $confirmForm.Dispose()
    return ($dr -eq [System.Windows.Forms.DialogResult]::OK -and $confirmed)
}

function Update-SwitchDisplay {
    $r = Invoke-SwitchStatusScript -ScriptsDir $scriptsDir -RepoRoot $repoRoot
    $statusLine = ''
    foreach ($ln in @($r.Lines)) {
        if ([string]$ln -match '^DISPATCHER_STATUS ') {
            $statusLine = [string]$ln
            break
        }
    }
    if ([string]::IsNullOrWhiteSpace($statusLine)) {
        $statusLine = 'DISPATCHER_STATUS alive=0 mode=none shutdown=False repo=unknown'
        Append-SwitchLog 'STATUS_PARSE_FALLBACK (no DISPATCHER_STATUS line)'
    }
    $parsed = Parse-DispatcherStatusLine -Line $statusLine
    $script:SwitchLastParsed = $parsed

    switch ($parsed.Lamp) {
        'running' {
            $lblLamp.Text = 'State: RUNNING (Watch)'
            $lblLamp.ForeColor = [System.Drawing.Color]::ForestGreen
        }
        'stopped_with_intent' {
            $lblLamp.Text = 'State: STOPPED (intentional shutdown)'
            $lblLamp.ForeColor = [System.Drawing.Color]::DarkOrange
        }
        default {
            $lblLamp.Text = 'State: STOPPED'
            $lblLamp.ForeColor = [System.Drawing.Color]::Firebrick
        }
    }
    $lblRepo.Text = ('Repo: {0}' -f $parsed.Repo)
    if ($parsed.Alive -gt 0) {
        $lblPidMode.Text = ('pid={0}  mode={1}  shutdown={2}' -f $parsed.Alive, $parsed.Mode, $parsed.Shutdown)
    }
    else {
        $lblPidMode.Text = ('pid=0  mode={0}  shutdown={1}' -f $parsed.Mode, $parsed.Shutdown)
    }

    $ident = Read-GitHubResidentInstallationIdentity -RepoRoot $repoRoot
    $seat = Read-GitHubResidentSeatLocal -RepoRoot $repoRoot
    $script:SwitchLastIdentity = $ident
    $script:SwitchLastSeat = $seat
    $lblSeat.Text = Format-SwitchSeatLine -Seat $seat -Identity $ident

    $inflight = Get-SwitchInFlightJobIds -RepoRoot $repoRoot
    $lblInFlight.Text = Format-SwitchInFlightLine -InFlight $inflight
    if ([bool]$inflight.Ok) {
        $script:SwitchLastInFlight = @($inflight.Ids)
    }
    else {
        $script:SwitchLastInFlight = @()
    }

    $peer = ''
    if ([bool]$ident.Enabled) { $peer = [string]$ident.PeerInstallationId }
    if (-not [string]::IsNullOrWhiteSpace($peer)) {
        $btnHandover.Text = ('Hand over to {0}' -f $peer)
    }
    else {
        $btnHandover.Text = 'Hand over'
    }
    $btnHandover.Visible = [bool](Test-SwitchHandoverVisible -Identity $ident -Seat $seat -Parsed $parsed)
    $btnForceClaim.Visible = [bool]$script:SwitchOfferForceClaim

    return $parsed
}

$btnRefresh.Add_Click({
        try {
            Append-SwitchLog '--- Refresh ---'
            [void](Update-SwitchDisplay)
        }
        catch {
            Append-SwitchLog ('REFRESH_ERROR: ' + $_.Exception.Message)
        }
    })

$btnStart.Add_Click({
        try {
            $script:SwitchOfferForceClaim = $false
            Append-SwitchLog '--- Start (Guarded, no override) ---'
            $rp = New-SwitchResultPath
            $cl = Get-SwitchGuardedStartCommandLine -ScriptsDir $scriptsDir -RepoRoot $repoRoot -ResultPath $rp
            $r = Invoke-SwitchGuardedScript -ArgumentList $cl -ResultPath $rp
            $sawNoopShutdown = $false
            $sawSeatHeld = $false
            $sawSeatReserved = $false
            $seatHolder = ''
            $seatFor = ''
            foreach ($ln in @($r.Lines)) {
                Append-SwitchLog $ln
                if ([string]$ln -match 'GUARDED_START_RESULT=NOOP_SHUTDOWN_SET' `
                        -or [string]$ln -match 'GUARDED_START_SKIP reason=SHUTDOWN_SET') {
                    $sawNoopShutdown = $true
                }
                if ([string]$ln -match 'GUARDED_START_SKIP reason=SEAT_HELD holder=(\S+)' `
                        -or [string]$ln -match 'GUARDED_START_RESULT=NOOP_SEAT_HELD') {
                    $sawSeatHeld = $true
                    if ($Matches.Count -gt 1 -and -not [string]::IsNullOrWhiteSpace($Matches[1])) {
                        $seatHolder = [string]$Matches[1]
                    }
                }
                if ([string]$ln -match 'GUARDED_START_SKIP reason=SEAT_RESERVED for=(\S+)' `
                        -or [string]$ln -match 'GUARDED_START_RESULT=NOOP_SEAT_RESERVED') {
                    $sawSeatReserved = $true
                    if ($Matches.Count -gt 1 -and -not [string]::IsNullOrWhiteSpace($Matches[1])) {
                        $seatFor = [string]$Matches[1]
                    }
                }
            }
            Remove-Item -LiteralPath $rp -Force -ErrorAction SilentlyContinue

            if ($sawSeatHeld) {
                if ([string]::IsNullOrWhiteSpace($seatHolder)) { $seatHolder = 'another installation' }
                Append-SwitchLog ("Start refused: seat is held by {0}." -f $seatHolder)
                $script:SwitchOfferForceClaim = $true
                $script:SwitchLastSeatHolder = $seatHolder
            }
            elseif ($sawSeatReserved) {
                if ([string]::IsNullOrWhiteSpace($seatFor)) { $seatFor = 'another installation' }
                Append-SwitchLog ("Start refused: seat is reserved for {0}." -f $seatFor)
            }

            if ($sawNoopShutdown) {
                Append-SwitchLog 'Intentional shutdown flag is set. Confirmation required to clear intent and start.'
                if (Show-SwitchOverrideConfirmDialog) {
                    Append-SwitchLog '--- Start with override (Guarded -OverrideShutdown) ---'
                    $rp2 = New-SwitchResultPath
                    $cl2 = Get-SwitchGuardedStartCommandLine -ScriptsDir $scriptsDir -RepoRoot $repoRoot `
                        -ResultPath $rp2 -OverrideShutdown
                    $r2 = Invoke-SwitchGuardedScript -ArgumentList $cl2 -ResultPath $rp2
                    foreach ($ln in @($r2.Lines)) { Append-SwitchLog $ln }
                    Remove-Item -LiteralPath $rp2 -Force -ErrorAction SilentlyContinue
                }
                else {
                    Append-SwitchLog 'Override start cancelled.'
                }
            }
            [void](Update-SwitchDisplay)
        }
        catch {
            Append-SwitchLog ('START_ERROR: ' + $_.Exception.Message)
        }
    })

$btnForceClaim.Add_Click({
        try {
            $holder = [string]$script:SwitchLastSeatHolder
            if ([string]::IsNullOrWhiteSpace($holder)) { $holder = 'the current holder' }
            if (-not (Show-SwitchForceClaimConfirmDialog -Holder $holder)) {
                Append-SwitchLog 'Force-claim cancelled.'
                return
            }
            Append-SwitchLog '--- Force-claim seat + Start (Guarded -ForceClaimSeat) ---'
            $rp = New-SwitchResultPath
            $cl = Get-SwitchGuardedStartCommandLine -ScriptsDir $scriptsDir -RepoRoot $repoRoot `
                -ResultPath $rp -ForceClaimSeat
            $r = Invoke-SwitchGuardedScript -ArgumentList $cl -ResultPath $rp
            foreach ($ln in @($r.Lines)) { Append-SwitchLog $ln }
            Remove-Item -LiteralPath $rp -Force -ErrorAction SilentlyContinue
            $script:SwitchOfferForceClaim = $false
            [void](Update-SwitchDisplay)
        }
        catch {
            Append-SwitchLog ('FORCE_CLAIM_ERROR: ' + $_.Exception.Message)
        }
    })

$btnStop.Add_Click({
        try {
            $names = @($script:SwitchLastInFlight)
            $msg = 'Stop the dispatcher now?'
            if ($names.Count -gt 0) {
                $msg = ("Stop the dispatcher now?`n`nIn-flight / non-terminal jobs:`n- {0}" -f ($names -join "`n- "))
            }
            $ans = [System.Windows.Forms.MessageBox]::Show(
                $msg, 'Confirm Stop',
                [System.Windows.Forms.MessageBoxButtons]::OKCancel,
                [System.Windows.Forms.MessageBoxIcon]::Warning)
            if ($ans -ne [System.Windows.Forms.DialogResult]::OK) {
                Append-SwitchLog 'Stop cancelled.'
                return
            }
            Append-SwitchLog '--- Stop (Guarded) ---'
            $rp = New-SwitchResultPath
            $cl = Get-SwitchGuardedStopCommandLine -ScriptsDir $scriptsDir -RepoRoot $repoRoot -ResultPath $rp
            $r = Invoke-SwitchGuardedScript -ArgumentList $cl -ResultPath $rp
            foreach ($ln in @($r.Lines)) { Append-SwitchLog $ln }
            Remove-Item -LiteralPath $rp -Force -ErrorAction SilentlyContinue
            [void](Update-SwitchDisplay)
        }
        catch {
            Append-SwitchLog ('STOP_ERROR: ' + $_.Exception.Message)
        }
    })

$btnHandover.Add_Click({
        try {
            $ident = $script:SwitchLastIdentity
            if ($null -eq $ident -or -not [bool]$ident.Enabled `
                    -or [string]::IsNullOrWhiteSpace([string]$ident.PeerInstallationId)) {
                Append-SwitchLog 'Handover unavailable: peer not configured.'
                return
            }
            $peer = [string]$ident.PeerInstallationId
            $msg = ("Hand over the seat to '{0}'?`n`nThe peer side's watchdog will claim and start.`nActive (non-terminal) jobs block the handover." -f $peer)
            $ans = [System.Windows.Forms.MessageBox]::Show(
                $msg, 'Confirm handover',
                [System.Windows.Forms.MessageBoxButtons]::OKCancel,
                [System.Windows.Forms.MessageBoxIcon]::Warning)
            if ($ans -ne [System.Windows.Forms.DialogResult]::OK) {
                Append-SwitchLog 'Handover cancelled.'
                return
            }
            Append-SwitchLog ("--- Hand over to {0} (Guarded Stop -HandoverTo) ---" -f $peer)
            $rp = New-SwitchResultPath
            $cl = Get-SwitchGuardedStopCommandLine -ScriptsDir $scriptsDir -RepoRoot $repoRoot `
                -ResultPath $rp -HandoverTo $peer
            $r = Invoke-SwitchGuardedScript -ArgumentList $cl -ResultPath $rp
            foreach ($ln in @($r.Lines)) { Append-SwitchLog $ln }
            Remove-Item -LiteralPath $rp -Force -ErrorAction SilentlyContinue
            [void](Update-SwitchDisplay)
        }
        catch {
            Append-SwitchLog ('HANDOVER_ERROR: ' + $_.Exception.Message)
        }
    })

Append-SwitchLog ('RepoRoot={0}' -f $repoRoot)
[void](Update-SwitchDisplay)
[void]$form.ShowDialog()
exit 0
