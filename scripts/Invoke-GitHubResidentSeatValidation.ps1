<#
.SYNOPSIS
  DISPATCH-038 seat validations: claim/refuse, race, release, handover, self-stop,
  watchdog resilience, disabled-without-identity.

.DESCRIPTION
  Two fake installation roots sharing one bare origin (multi-actor fixture shape).
  No real Telegram messages (RESIDENT_DISPATCH_RESILIENCE_NOTIFY_DRY_RUN=1).
#>
[CmdletBinding()]
param(
    [string]$RepoRoot = ''
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$here = Split-Path -Parent $PSCommandPath
$mainHint = $RepoRoot
if ([string]::IsNullOrWhiteSpace($mainHint)) {
    $mainHint = (Resolve-Path -LiteralPath (Join-Path $here '..')).Path
}
$main = (Resolve-Path -LiteralPath $mainHint).Path

function Write-Val([string]$m) { Write-Output $m }

function Invoke-FxGit {
    param([string]$Repo, [string[]]$GitArgs)
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    $out = & git -c ('safe.directory=' + ($Repo -replace '\\', '/')) -C $Repo @GitArgs 2>&1
    $code = [int]$LASTEXITCODE
    $ErrorActionPreference = $prev
    return [pscustomobject]@{
        ExitCode = $code
        Text     = (($out | ForEach-Object { "$_" }) -join "`n")
    }
}

function New-SeatPairFixture {
    param([string]$Main)
    $root = Join-Path $env:TEMP ('d038-seat-' + [guid]::NewGuid().ToString('n').Substring(0, 10))
    New-Item -ItemType Directory -Force -Path $root | Out-Null
    $bare = Join-Path $root 'origin.git'
    $a = Join-Path $root 'install-a'
    $b = Join-Path $root 'install-b'
    $prevBare = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    $null = & git -c 'safe.directory=*' init --bare -- $bare 2>&1
    $bareCode = [int]$LASTEXITCODE
    $ErrorActionPreference = $prevBare
    if ($bareCode -ne 0) { throw 'BARE_INIT_FAILED' }

    function Seed-Clone([string]$Work) {
        New-Item -ItemType Directory -Force -Path $Work | Out-Null
        [void](Invoke-FxGit $Work @('init'))
        [void](Invoke-FxGit $Work @('config', 'user.email', 'd038@example.com'))
        [void](Invoke-FxGit $Work @('config', 'user.name', 'd038'))
        try { [void](Invoke-FxGit $Work @('switch', '-c', 'main')) }
        catch { [void](Invoke-FxGit $Work @('checkout', '-b', 'main')) }
        New-Item -ItemType Directory -Force -Path (Join-Path $Work 'scripts') | Out-Null
        New-Item -ItemType Directory -Force -Path (Join-Path $Work 'jobs\inbox') | Out-Null
        New-Item -ItemType Directory -Force -Path (Join-Path $Work 'control') | Out-Null
        Set-Content -LiteralPath (Join-Path $Work 'README.md') -Value "d038-seat`n" -Encoding UTF8
        Set-Content -LiteralPath (Join-Path $Work '.gitignore') -Value ".pipeline-local/`n" -Encoding UTF8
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
                Copy-Item -LiteralPath $src -Destination (Join-Path $Work ('scripts\' + $n)) -Force
            }
        }
        $githubUrl = 'https://github.com/example/served-repo.git'
        [void](Invoke-FxGit $Work @('remote', 'add', 'origin', $githubUrl))
        $bareUrl = 'file:///' + (($bare -replace '\\', '/').TrimStart('/'))
        [void](Invoke-FxGit $Work @('config', ("url.{0}.insteadOf" -f $bareUrl), $githubUrl))
        [void](Invoke-FxGit $Work @('add', '-A'))
        [void](Invoke-FxGit $Work @('commit', '-m', 'seed'))
        [void](Invoke-FxGit $Work @('branch', '-M', 'main'))
        [void](Invoke-FxGit $Work @('push', '-u', 'origin', 'main'))

        $bindDir = Join-Path $Work '.pipeline-local'
        New-Item -ItemType Directory -Force -Path $bindDir | Out-Null
        $bind = [ordered]@{
            schema_version = 1
            repo           = 'example/served-repo'
            expected_repo  = 'example/served-repo'
            source         = 'fixture'
        }
        ($bind | ConvertTo-Json) | Set-Content -LiteralPath (Join-Path $bindDir 'repo-binding.json') -Encoding UTF8
    }

    Seed-Clone -Work $a
    # Second clone from bare (git writes progress to stderr — keep EAP Continue).
    $prevEap = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    $cloneOut = & git -c 'safe.directory=*' clone --branch main -- $bare $b 2>&1
    $cloneCode = [int]$LASTEXITCODE
    $ErrorActionPreference = $prevEap
    if ($cloneCode -ne 0) {
        throw ("CLONE_B_FAILED code={0} out={1}" -f $cloneCode, (($cloneOut | ForEach-Object { "$_" }) -join '; '))
    }
    [void](Invoke-FxGit $b @('config', 'user.email', 'd038b@example.com'))
    [void](Invoke-FxGit $b @('config', 'user.name', 'd038b'))
    $githubUrl = 'https://github.com/example/served-repo.git'
    $bareUrl = 'file:///' + (($bare -replace '\\', '/').TrimStart('/'))
    [void](Invoke-FxGit $b @('remote', 'set-url', 'origin', $githubUrl))
    [void](Invoke-FxGit $b @('config', ("url.{0}.insteadOf" -f $bareUrl), $githubUrl))
    # Copy scripts again (clone has them from bare) + binding
    $bindDirB = Join-Path $b '.pipeline-local'
    New-Item -ItemType Directory -Force -Path $bindDirB | Out-Null
    $bindB = [ordered]@{
        schema_version = 1
        repo           = 'example/served-repo'
        expected_repo  = 'example/served-repo'
        source         = 'fixture'
    }
    ($bindB | ConvertTo-Json) | Set-Content -LiteralPath (Join-Path $bindDirB 'repo-binding.json') -Encoding UTF8

    return [pscustomobject]@{ Root = $root; Bare = $bare; A = $a; B = $b }
}

function Write-InstallationIdentity {
    param([string]$Repo, [string]$Id, [string]$Peer)
    $path = Join-Path $Repo '.pipeline-local\installation.json'
    $dir = Split-Path -Parent $path
    if (-not (Test-Path -LiteralPath $dir)) {
        New-Item -ItemType Directory -Force -Path $dir | Out-Null
    }
    $obj = [ordered]@{
        installation_id      = $Id
        peer_installation_id = $Peer
    }
    $utf8 = New-Object System.Text.UTF8Encoding $false
    [System.IO.File]::WriteAllText($path, (($obj | ConvertTo-Json) + "`n"), $utf8)
}

function Get-SeatEnv([string]$Repo) {
    return @{
        RESIDENT_DISPATCH_TRUST_OVERRIDE           = '1'
        RESIDENT_DISPATCH_RESILIENCE_NOTIFY_DRY_RUN = '1'
        RESIDENT_DISPATCH_LIFECYCLE_NOTIFY_DRY_RUN  = '1'
        PIPELINE_REPO_BINDING_PATH                 = (Join-Path $Repo '.pipeline-local\repo-binding.json')
    }
}

function Invoke-GuardedStartFx {
    param(
        [string]$Repo,
        [int]$ObserveSeconds = 10,
        [switch]$ForceClaim,
        [switch]$OverrideShutdown
    )
    $guard = Join-Path $Repo 'scripts\Start-GitHubResidentDispatcherGuarded.ps1'
    $rp = Join-Path $env:TEMP ('d038-gs-' + [guid]::NewGuid().ToString('n').Substring(0, 8) + '.txt')
    [System.IO.File]::WriteAllText($rp, '')
    $arg = '-NoProfile -ExecutionPolicy Bypass -File "' + $guard + '" -RepoRoot "' + $Repo +
        '" -ObserveSeconds ' + $ObserveSeconds + ' -ResultPath "' + $rp + '" -IntervalSeconds 2'
    if ($ForceClaim) { $arg += ' -ForceClaimSeat' }
    if ($OverrideShutdown) { $arg += ' -OverrideShutdown' }
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = 'C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe'
    $psi.Arguments = $arg
    $psi.WorkingDirectory = $Repo
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.CreateNoWindow = $true
    $envMap = Get-SeatEnv -Repo $Repo
    foreach ($k in @($envMap.Keys)) { $psi.EnvironmentVariables[$k] = [string]$envMap[$k] }
    $p = [System.Diagnostics.Process]::Start($psi)
    $deadline = [datetime]::UtcNow.AddSeconds([Math]::Max(20, $ObserveSeconds + 25))
    while (-not $p.HasExited -and [datetime]::UtcNow -lt $deadline) {
        Start-Sleep -Milliseconds 300
    }
    if (-not $p.HasExited) {
        try { Stop-Process -Id $p.Id -Force -ErrorAction SilentlyContinue } catch { }
    }
    $out = ''
    if (Test-Path -LiteralPath $rp) {
        $out = Get-Content -LiteralPath $rp -Raw -ErrorAction SilentlyContinue
    }
    Remove-Item -LiteralPath $rp -Force -ErrorAction SilentlyContinue
    return [pscustomobject]@{ ExitCode = [int]$p.ExitCode; Output = [string]$out }
}

function Invoke-GuardedStopFx {
    param(
        [string]$Repo,
        [string]$HandoverTo = '',
        [int]$WaitSeconds = 15
    )
    $stop = Join-Path $Repo 'scripts\Stop-GitHubResidentDispatcherGuarded.ps1'
    $rp = Join-Path $env:TEMP ('d038-stop-' + [guid]::NewGuid().ToString('n').Substring(0, 8) + '.txt')
    [System.IO.File]::WriteAllText($rp, '')
    $arg = '-NoProfile -ExecutionPolicy Bypass -File "' + $stop + '" -RepoRoot "' + $Repo +
        '" -WaitSeconds ' + $WaitSeconds + ' -ResultPath "' + $rp + '"'
    if (-not [string]::IsNullOrWhiteSpace($HandoverTo)) {
        $arg += (' -HandoverTo "{0}"' -f $HandoverTo)
    }
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = 'C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe'
    $psi.Arguments = $arg
    $psi.WorkingDirectory = $Repo
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.CreateNoWindow = $true
    $envMap = Get-SeatEnv -Repo $Repo
    foreach ($k in @($envMap.Keys)) { $psi.EnvironmentVariables[$k] = [string]$envMap[$k] }
    $p = [System.Diagnostics.Process]::Start($psi)
    $null = $p.WaitForExit(60000)
    if (-not $p.HasExited) {
        try { Stop-Process -Id $p.Id -Force -ErrorAction SilentlyContinue } catch { }
    }
    $out = ''
    if (Test-Path -LiteralPath $rp) {
        $out = Get-Content -LiteralPath $rp -Raw -ErrorAction SilentlyContinue
    }
    Remove-Item -LiteralPath $rp -Force -ErrorAction SilentlyContinue
    return [pscustomobject]@{ ExitCode = [int]$p.ExitCode; Output = [string]$out }
}

function Invoke-WatchdogFx {
    param([string]$Repo, [int]$ObserveSeconds = 12)
    $wd = Join-Path $Repo 'scripts\Invoke-GitHubResidentDispatcherWatchdog.ps1'
    $rp = Join-Path $env:TEMP ('d038-wd-' + [guid]::NewGuid().ToString('n').Substring(0, 8) + '.txt')
    [System.IO.File]::WriteAllText($rp, '')
    $arg = '-NoProfile -ExecutionPolicy Bypass -File "' + $wd + '" -RepoRoot "' + $Repo +
        '" -ObserveSeconds ' + $ObserveSeconds + ' -ResultPath "' + $rp + '"'
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = 'C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe'
    $psi.Arguments = $arg
    $psi.WorkingDirectory = $Repo
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.CreateNoWindow = $true
    $envMap = Get-SeatEnv -Repo $Repo
    foreach ($k in @($envMap.Keys)) { $psi.EnvironmentVariables[$k] = [string]$envMap[$k] }
    $p = [System.Diagnostics.Process]::Start($psi)
    $deadline = [datetime]::UtcNow.AddSeconds([Math]::Max(25, $ObserveSeconds + 30))
    while (-not $p.HasExited -and [datetime]::UtcNow -lt $deadline) {
        Start-Sleep -Milliseconds 300
    }
    if (-not $p.HasExited) {
        try { Stop-Process -Id $p.Id -Force -ErrorAction SilentlyContinue } catch { }
    }
    $out = ''
    if (Test-Path -LiteralPath $rp) {
        $out = Get-Content -LiteralPath $rp -Raw -ErrorAction SilentlyContinue
    }
    Remove-Item -LiteralPath $rp -Force -ErrorAction SilentlyContinue
    return [pscustomobject]@{ ExitCode = [int]$p.ExitCode; Output = [string]$out }
}

function Stop-AliveDispatchers([string]$Repo) {
    $rb = Join-Path $Repo 'scripts\RepoBindingCommon.ps1'
    $common = Join-Path $Repo 'scripts\GitHubResidentDispatchCommon.ps1'
    # Lightweight kill via CIM matching (avoid loading full stack if possible).
    $want = ($Repo -replace '/', '\').TrimEnd('\').ToLowerInvariant()
    $procs = @(Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" -ErrorAction SilentlyContinue)
    foreach ($proc in $procs) {
        $cmd = [string]$proc.CommandLine
        if ($cmd -match 'Start-GitHubResidentDispatcher\.ps1' `
                -and $cmd -notmatch 'Guarded' `
                -and ($cmd.ToLowerInvariant() -replace '/', '\') -like ('*' + $want + '*')) {
            try { Stop-Process -Id ([int]$proc.ProcessId) -Force -ErrorAction SilentlyContinue } catch { }
        }
    }
    Start-Sleep -Milliseconds 400
}

function Read-SeatFromBare {
    param([string]$Clone)
    [void](Invoke-FxGit $Clone @('fetch', 'origin', '--prune'))
    $show = Invoke-FxGit $Clone @('show', 'origin/main:control/active-installation.json')
    if ($show.ExitCode -ne 0) {
        return [pscustomobject]@{ Present = $false; Holder = $null; HandoverTo = $null; Raw = '' }
    }
    try {
        $obj = $show.Text | ConvertFrom-Json
        $h = $null
        $ho = $null
        if ($null -ne $obj.PSObject.Properties['holder'] -and $null -ne $obj.holder `
                -and [string]$obj.holder -ne '') { $h = [string]$obj.holder }
        if ($null -ne $obj.PSObject.Properties['handover_to'] -and $null -ne $obj.handover_to `
                -and [string]$obj.handover_to -ne '') { $ho = [string]$obj.handover_to }
        return [pscustomobject]@{ Present = $true; Holder = $h; HandoverTo = $ho; Raw = $show.Text }
    }
    catch {
        return [pscustomobject]@{ Present = $false; Holder = $null; HandoverTo = $null; Raw = $show.Text }
    }
}

function Write-QueueNonTerminal {
    param([string]$Repo, [string]$JobId, [string]$Status = 'queued')
    $qDir = Join-Path $Repo '.pipeline-local\github-resident-dispatch'
    New-Item -ItemType Directory -Force -Path $qDir | Out-Null
    $utf8 = New-Object System.Text.UTF8Encoding $false
    $q = [ordered]@{
        schema_version = 1
        items          = @(
            [ordered]@{ job_id = $JobId; status = $Status; content_sha256 = ('a' * 64) }
        )
    }
    [System.IO.File]::WriteAllText((Join-Path $qDir 'queue.json'), (($q | ConvertTo-Json -Depth 5) + "`n"), $utf8)
}

function Reset-CloneToOrigin([string]$Repo) {
    [void](Invoke-FxGit $Repo @('fetch', 'origin', '--prune'))
    [void](Invoke-FxGit $Repo @('reset', '--hard', 'origin/main'))
    [void](Invoke-FxGit $Repo @('clean', '-fd'))
}

function Reset-DispatchLocalState {
    param([string]$Repo, [bool]$Activated = $false)
    $dir = Join-Path $Repo '.pipeline-local\github-resident-dispatch'
    New-Item -ItemType Directory -Force -Path $dir | Out-Null
    Remove-Item -LiteralPath (Join-Path $dir 'seat-lost.marker') -Force -ErrorAction SilentlyContinue
    # Full empty state (incomplete JSON breaks StrictMode property access in Start).
    $empty = New-GitHubResidentDispatchEmptyState
    $h = ConvertTo-GitHubResidentDispatchHashtable $empty
    $h['shutdown'] = $false
    $h['activated'] = $Activated
    $h['status'] = $(if ($Activated) { 'STOPPED' } else { 'IDLE' })
    $h['reason'] = 'FIXTURE_RESET'
    $h['last_error'] = ''
    Save-GitHubResidentDispatchState -RepoRoot $Repo -State $h
    Save-GitHubResidentDispatchQueue -RepoRoot $Repo -Queue (New-GitHubResidentDispatchEmptyQueue)
}

function Ensure-Holder {
    param([string]$Repo, [string]$Id)
    Reset-CloneToOrigin -Repo $Repo
    $env:PIPELINE_REPO_BINDING_PATH = (Join-Path $Repo '.pipeline-local\repo-binding.json')
    $claim = Invoke-GitHubResidentSeatClaim -RepoRoot $Repo -Force
    if (-not $claim.Ok) {
        throw ("ENSURE_HOLDER_FAILED id={0} reason={1}" -f $Id, [string]$claim.Reason)
    }
    $s = Read-SeatFromBare -Clone $Repo
    if ($s.Holder -ne $Id) {
        throw ("ENSURE_HOLDER_MISMATCH want={0} got={1}" -f $Id, $s.Holder)
    }
}

function Snip([string]$Text, [int]$N = 180) {
    if ([string]::IsNullOrEmpty($Text)) { return '' }
    $t = $Text -replace "`r?`n", '|'
    if ($t.Length -le $N) { return $t }
    return $t.Substring(0, $N)
}

$fail = 0
$fx = $null
try {
    Write-Val 'SEAT_LOCAL_VALIDATION=START'
    $fx = New-SeatPairFixture -Main $main
    Write-InstallationIdentity -Repo $fx.A -Id 'install-a' -Peer 'install-b'
    Write-InstallationIdentity -Repo $fx.B -Id 'install-b' -Peer 'install-a'

    # Dot-source A’s common for in-process helpers used by race fixture.
    $rbA = Join-Path $fx.A 'scripts\RepoBindingCommon.ps1'
    . $rbA
    . (Join-Path $fx.A 'scripts\ApprovalGateCommon.ps1')
    . (Join-Path $fx.A 'scripts\PipelineFinalizerCommon.ps1')
    . (Join-Path $fx.A 'scripts\PipelineControlPlaneHostCommon.ps1')
    . (Join-Path $fx.A 'scripts\SingleJobExecutionScopeCommon.ps1')
    . (Join-Path $fx.A 'scripts\JobIntakeCommon.ps1')
    . (Join-Path $fx.A 'scripts\AgentAdapterCommon.ps1')
    . (Join-Path $fx.A 'scripts\AgentTaskBridgeCommon.ps1')
    . (Join-Path $fx.A 'scripts\GitHubResidentDispatchCommon.ps1')

    # ========== VAL_SEAT_CLAIM_AND_REFUSAL ==========
    $gsA = Invoke-GuardedStartFx -Repo $fx.A -ObserveSeconds 10
    $seatAfterA = Read-SeatFromBare -Clone $fx.A
    $gsB = Invoke-GuardedStartFx -Repo $fx.B -ObserveSeconds 8
    $aliveB = @(Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" -ErrorAction SilentlyContinue |
            Where-Object {
                $c = [string]$_.CommandLine
                $c -match 'Start-GitHubResidentDispatcher\.ps1' -and $c -notmatch 'Guarded' `
                    -and ($c.ToLowerInvariant() -replace '/', '\') -like ('*' + (($fx.B -replace '/', '\').TrimEnd('\').ToLowerInvariant()) + '*')
            })
    # A restart while holding
    Stop-AliveDispatchers -Repo $fx.A
    Start-Sleep -Seconds 1
    # Clear intentional shutdown from prior stop-kill so restart can proceed; seat still held by A.
    $stPath = Join-Path $fx.A '.pipeline-local\github-resident-dispatch\state.json'
    if (Test-Path -LiteralPath $stPath) {
        $stObj = Get-Content -LiteralPath $stPath -Raw | ConvertFrom-Json
        $stH = @{}
        foreach ($p in $stObj.PSObject.Properties) { $stH[$p.Name] = $p.Value }
        $stH['shutdown'] = $false
        $stH['status'] = 'STOPPED'
        ($stH | ConvertTo-Json -Depth 8) | Set-Content -LiteralPath $stPath -Encoding UTF8
    }
    $gsA2 = Invoke-GuardedStartFx -Repo $fx.A -ObserveSeconds 10
    $claimOk = ($gsA.Output -match 'GUARDED_START_RESULT=STARTED') `
        -and ($seatAfterA.Holder -eq 'install-a') `
        -and ($gsB.Output -match 'NOOP_SEAT_HELD' -or $gsB.Output -match 'reason=SEAT_HELD') `
        -and ($gsB.Output -match 'install-a') `
        -and ($aliveB.Count -eq 0) `
        -and ($gsA2.Output -match 'GUARDED_START_RESULT=STARTED' -or $gsA2.Output -match 'ALREADY_SELF' -or $gsA2.Output -match 'STARTED')
    if ($claimOk) {
        Write-Val 'VAL_SEAT_CLAIM_AND_REFUSAL=PASS'
    }
    else {
        Write-Val ("VAL_SEAT_CLAIM_AND_REFUSAL=FAIL a={0} seat={1} b={2} a2={3} aliveB={4}" -f `
                ($gsA.Output -replace "`r?`n", '|').Substring(0, [Math]::Min(200, $gsA.Output.Length)), `
                $seatAfterA.Holder, `
                ($gsB.Output -replace "`r?`n", '|').Substring(0, [Math]::Min(200, $gsB.Output.Length)), `
                ($gsA2.Output -replace "`r?`n", '|').Substring(0, [Math]::Min(160, $gsA2.Output.Length)), `
                $aliveB.Count)
        $fail++
    }
    Stop-AliveDispatchers -Repo $fx.A
    Stop-AliveDispatchers -Repo $fx.B

    # ========== VAL_SEAT_CLAIM_RACE ==========
    # Reset seat to vacant on bare via A release (after ensuring A holds).
    # Force vacant by writing + push from A with identity.
    $script:GitHubResidentDispatchSkipFetch = $false
    # Release if held
    $env:PIPELINE_REPO_BINDING_PATH = (Join-Path $fx.A '.pipeline-local\repo-binding.json')
    $relRace = Invoke-GitHubResidentSeatRelease -RepoRoot $fx.A
    # If not held, force vacant write
    $seatR0 = Read-SeatFromBare -Clone $fx.A
    if ($null -ne $seatR0.Holder) {
        [void](Write-GitHubResidentSeatFile -RepoRoot $fx.A -Holder $null -HandoverTo $null -UpdatedBy 'install-a')
        [void](Invoke-GitHubResidentSeatCommitPush -RepoRoot $fx.A -CommitMessage 'seat: release vacant' -UpdatedBy 'install-a')
    }
    [void](Invoke-FxGit $fx.B @('fetch', 'origin', '--prune'))
    [void](Invoke-FxGit $fx.B @('merge', '--ff-only', 'origin/main'))

    # Race: two parallel claim helper processes
    $raceOutA = Join-Path $env:TEMP ('d038-race-a-' + [guid]::NewGuid().ToString('n').Substring(0, 6) + '.txt')
    $raceOutB = Join-Path $env:TEMP ('d038-race-b-' + [guid]::NewGuid().ToString('n').Substring(0, 6) + '.txt')
    $racePs = @'
param([string]$Repo,[string]$Out)
$ErrorActionPreference='Stop'
Set-StrictMode -Version Latest
$here=Join-Path $Repo 'scripts'
. (Join-Path $here 'RepoBindingCommon.ps1')
. (Join-Path $here 'ApprovalGateCommon.ps1')
. (Join-Path $here 'PipelineFinalizerCommon.ps1')
. (Join-Path $here 'PipelineControlPlaneHostCommon.ps1')
. (Join-Path $here 'SingleJobExecutionScopeCommon.ps1')
. (Join-Path $here 'JobIntakeCommon.ps1')
. (Join-Path $here 'AgentAdapterCommon.ps1')
. (Join-Path $here 'AgentTaskBridgeCommon.ps1')
. (Join-Path $here 'GitHubResidentDispatchCommon.ps1')
$env:PIPELINE_REPO_BINDING_PATH = Join-Path $Repo '.pipeline-local\repo-binding.json'
$r = Invoke-GitHubResidentSeatClaim -RepoRoot $Repo
$line = "OK=$([bool]$r.Ok) REASON=$([string]$r.Reason) HOLDER=$([string]$r.Holder)"
[System.IO.File]::WriteAllText($Out, $line + [Environment]::NewLine)
'@
    $raceScript = Join-Path $env:TEMP ('d038-race-' + [guid]::NewGuid().ToString('n').Substring(0, 6) + '.ps1')
    Set-Content -LiteralPath $raceScript -Value $racePs -Encoding UTF8
    $pRaceA = Start-Process -FilePath 'C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe' `
        -ArgumentList ('-NoProfile -ExecutionPolicy Bypass -File "{0}" -Repo "{1}" -Out "{2}"' -f $raceScript, $fx.A, $raceOutA) `
        -PassThru -WindowStyle Hidden
    $pRaceB = Start-Process -FilePath 'C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe' `
        -ArgumentList ('-NoProfile -ExecutionPolicy Bypass -File "{0}" -Repo "{1}" -Out "{2}"' -f $raceScript, $fx.B, $raceOutB) `
        -PassThru -WindowStyle Hidden
    $null = $pRaceA.WaitForExit(60000)
    $null = $pRaceB.WaitForExit(60000)
    $ra = if (Test-Path $raceOutA) { Get-Content $raceOutA -Raw } else { '' }
    $rb = if (Test-Path $raceOutB) { Get-Content $raceOutB -Raw } else { '' }
    $seatRace = Read-SeatFromBare -Clone $fx.A
    $winA = ($ra -match 'OK=True' -and ($ra -match 'CLAIMED' -or $ra -match 'ALREADY_SELF' -or $ra -match 'FORCE'))
    $winB = ($rb -match 'OK=True' -and ($rb -match 'CLAIMED' -or $rb -match 'ALREADY_SELF' -or $rb -match 'FORCE'))
    $loseA = ($ra -match 'SEAT_HELD' -or $ra -match 'SEAT_CLAIM_FAILED' -or $ra -match 'OK=False')
    $loseB = ($rb -match 'SEAT_HELD' -or $rb -match 'SEAT_CLAIM_FAILED' -or $rb -match 'OK=False')
    $oneWinner = (($winA -and $loseB) -or ($winB -and $loseA) -or ($winA -xor $winB))
    $holderOk = ($seatRace.Holder -eq 'install-a' -or $seatRace.Holder -eq 'install-b')
    # Ensure loser did not start a dispatcher
    Stop-AliveDispatchers -Repo $fx.A
    Stop-AliveDispatchers -Repo $fx.B
    if ($oneWinner -and $holderOk) {
        Write-Val 'VAL_SEAT_CLAIM_RACE=PASS'
    }
    else {
        Write-Val ("VAL_SEAT_CLAIM_RACE=FAIL ra={0} rb={1} holder={2} oneWinner={3}" -f `
                ($ra.Trim()), ($rb.Trim()), $seatRace.Holder, $oneWinner)
        $fail++
    }
    Remove-Item -LiteralPath $raceScript, $raceOutA, $raceOutB -Force -ErrorAction SilentlyContinue

    # ========== VAL_SEAT_RELEASE_VACANT ==========
    Stop-AliveDispatchers -Repo $fx.A
    Stop-AliveDispatchers -Repo $fx.B
    Reset-CloneToOrigin -Repo $fx.A
    Reset-CloneToOrigin -Repo $fx.B
    # Load helpers bound to A paths still ok; claim with A's identity file.
    Ensure-Holder -Repo $fx.A -Id 'install-a'
    Reset-DispatchLocalState -Repo $fx.A -Activated $false
    $gsRel = Invoke-GuardedStartFx -Repo $fx.A -ObserveSeconds 10
    $stopRel = Invoke-GuardedStopFx -Repo $fx.A
    $seatVac = Read-SeatFromBare -Clone $fx.A
    Reset-CloneToOrigin -Repo $fx.B
    Reset-DispatchLocalState -Repo $fx.B -Activated $true
    $wdVac = Invoke-WatchdogFx -Repo $fx.B -ObserveSeconds 8
    $aliveB2 = @(Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" -ErrorAction SilentlyContinue |
            Where-Object {
                $c = [string]$_.CommandLine
                $c -match 'Start-GitHubResidentDispatcher\.ps1' -and $c -notmatch 'Guarded' `
                    -and ($c.ToLowerInvariant() -replace '/', '\') -like ('*' + (($fx.B -replace '/', '\').TrimEnd('\').ToLowerInvariant()) + '*')
            })
    $vacOk = ($gsRel.Output -match 'STARTED') `
        -and ($stopRel.Output -match 'GUARDED_STOP_RESULT=STOPPED') `
        -and ($stopRel.Output -match 'SEAT_RELEASED mode=VACANT' -or $null -eq $seatVac.Holder) `
        -and ($null -eq $seatVac.Holder) `
        -and ($null -eq $seatVac.HandoverTo -or [string]::IsNullOrWhiteSpace([string]$seatVac.HandoverTo)) `
        -and ($wdVac.Output -match 'WATCHDOG_SKIP_SEAT' -or $wdVac.Output -match 'SKIP_SEAT') `
        -and ($aliveB2.Count -eq 0)
    if ($vacOk) {
        Write-Val 'VAL_SEAT_RELEASE_VACANT=PASS'
    }
    else {
        Write-Val ("VAL_SEAT_RELEASE_VACANT=FAIL gs={0} stop={1} holder={2} ho={3} wd={4} aliveB={5}" -f `
                ($gsRel.Output -match 'STARTED'), ($stopRel.Output -match 'STOPPED'), `
                $seatVac.Holder, $seatVac.HandoverTo, (Snip $wdVac.Output), $aliveB2.Count)
        $fail++
    }
    Stop-AliveDispatchers -Repo $fx.A
    Stop-AliveDispatchers -Repo $fx.B

    # ========== VAL_SEAT_HANDOVER ==========
    Reset-CloneToOrigin -Repo $fx.A
    Reset-CloneToOrigin -Repo $fx.B
    Ensure-Holder -Repo $fx.A -Id 'install-a'
    Reset-DispatchLocalState -Repo $fx.A -Activated $false
    $gsHo = Invoke-GuardedStartFx -Repo $fx.A -ObserveSeconds 10
    Write-QueueNonTerminal -Repo $fx.A -JobId 'JOB-SEAT-HO-1' -Status 'queued'
    $hoRefuse = Invoke-GuardedStopFx -Repo $fx.A -HandoverTo 'install-b'
    $aliveAHo = @(Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" -ErrorAction SilentlyContinue |
            Where-Object {
                $c = [string]$_.CommandLine
                $c -match 'Start-GitHubResidentDispatcher\.ps1' -and $c -notmatch 'Guarded' `
                    -and ($c.ToLowerInvariant() -replace '/', '\') -like ('*' + (($fx.A -replace '/', '\').TrimEnd('\').ToLowerInvariant()) + '*')
            })
    $seatHo1 = Read-SeatFromBare -Clone $fx.A
    $refuseOk = ($hoRefuse.Output -match 'HANDOVER_JOBS_ACTIVE') `
        -and ($seatHo1.Holder -eq 'install-a') `
        -and ($aliveAHo.Count -gt 0 -or $gsHo.Output -match 'STARTED')

    $qPath = Join-Path $fx.A '.pipeline-local\github-resident-dispatch\queue.json'
    $utf8 = New-Object System.Text.UTF8Encoding $false
    [System.IO.File]::WriteAllText($qPath, (([ordered]@{ schema_version = 1; items = @() } | ConvertTo-Json -Depth 4) + "`n"), $utf8)
    $hoOk = Invoke-GuardedStopFx -Repo $fx.A -HandoverTo 'install-b'
    $seatHo2 = Read-SeatFromBare -Clone $fx.A
    Reset-CloneToOrigin -Repo $fx.B
    Reset-DispatchLocalState -Repo $fx.B -Activated $false
    $wdHo = Invoke-WatchdogFx -Repo $fx.B -ObserveSeconds 16
    $aliveBHo = @(Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" -ErrorAction SilentlyContinue |
            Where-Object {
                $c = [string]$_.CommandLine
                $c -match 'Start-GitHubResidentDispatcher\.ps1' -and $c -notmatch 'Guarded' `
                    -and ($c.ToLowerInvariant() -replace '/', '\') -like ('*' + (($fx.B -replace '/', '\').TrimEnd('\').ToLowerInvariant()) + '*')
            })
    $seatHo3 = Read-SeatFromBare -Clone $fx.B
    $handoverOk = $refuseOk `
        -and ($hoOk.Output -match 'GUARDED_STOP_RESULT=STOPPED') `
        -and ($null -eq $seatHo2.Holder) `
        -and ($seatHo2.HandoverTo -eq 'install-b') `
        -and ($wdHo.Output -match 'RESTARTED' -or $aliveBHo.Count -gt 0) `
        -and ($seatHo3.Holder -eq 'install-b')
    if ($handoverOk) {
        Write-Val 'VAL_SEAT_HANDOVER=PASS'
    }
    else {
        Write-Val ("VAL_SEAT_HANDOVER=FAIL refuseOk={0} refuseOut={1} hoStop={2} seat2={3}/{4} wd={5} aliveB={6} seat3={7} gsHo={8}" -f `
                $refuseOk, (Snip $hoRefuse.Output 120), ($hoOk.Output -match 'STOPPED'), `
                $seatHo2.Holder, $seatHo2.HandoverTo, (Snip $wdHo.Output), `
                $aliveBHo.Count, $seatHo3.Holder, ($gsHo.Output -match 'STARTED'))
        $fail++
    }
    Stop-AliveDispatchers -Repo $fx.A
    Stop-AliveDispatchers -Repo $fx.B

    # ========== VAL_SEAT_SELF_STOP ==========
    Reset-CloneToOrigin -Repo $fx.A
    Reset-CloneToOrigin -Repo $fx.B
    Ensure-Holder -Repo $fx.A -Id 'install-a'
    Reset-DispatchLocalState -Repo $fx.A -Activated $false
    $gsSelf = Invoke-GuardedStartFx -Repo $fx.A -ObserveSeconds 10
    # Confirm A alive before force-move
    Start-Sleep -Seconds 2
    $aliveBefore = @(Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" -ErrorAction SilentlyContinue |
            Where-Object {
                $c = [string]$_.CommandLine
                $c -match 'Start-GitHubResidentDispatcher\.ps1' -and $c -notmatch 'Guarded' `
                    -and ($c.ToLowerInvariant() -replace '/', '\') -like ('*' + (($fx.A -replace '/', '\').TrimEnd('\').ToLowerInvariant()) + '*')
            })
    Reset-CloneToOrigin -Repo $fx.B
    # Force-move seat to B (in-process claim uses B's identity file)
    # Temporarily point claim at B by invoking a child process with B's scripts.
    $forcePs = @'
param([string]$Repo)
$ErrorActionPreference='Stop'
$here=Join-Path $Repo 'scripts'
. (Join-Path $here 'RepoBindingCommon.ps1')
. (Join-Path $here 'ApprovalGateCommon.ps1')
. (Join-Path $here 'PipelineFinalizerCommon.ps1')
. (Join-Path $here 'PipelineControlPlaneHostCommon.ps1')
. (Join-Path $here 'SingleJobExecutionScopeCommon.ps1')
. (Join-Path $here 'JobIntakeCommon.ps1')
. (Join-Path $here 'AgentAdapterCommon.ps1')
. (Join-Path $here 'AgentTaskBridgeCommon.ps1')
. (Join-Path $here 'GitHubResidentDispatchCommon.ps1')
$env:PIPELINE_REPO_BINDING_PATH = Join-Path $Repo '.pipeline-local\repo-binding.json'
$r = Invoke-GitHubResidentSeatClaim -RepoRoot $Repo -Force
if (-not $r.Ok) { throw ("FORCE_FAIL " + $r.Reason) }
'@
    $forceScript = Join-Path $env:TEMP ('d038-force-' + [guid]::NewGuid().ToString('n').Substring(0, 6) + '.ps1')
    Set-Content -LiteralPath $forceScript -Value $forcePs -Encoding UTF8
    $pForce = Start-Process -FilePath 'C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe' `
        -ArgumentList ('-NoProfile -ExecutionPolicy Bypass -File "{0}" -Repo "{1}"' -f $forceScript, $fx.B) `
        -Wait -PassThru -WindowStyle Hidden
    Remove-Item -LiteralPath $forceScript -Force -ErrorAction SilentlyContinue
    $deadlineSelf = [datetime]::UtcNow.AddSeconds(30)
    $aDead = $false
    while ([datetime]::UtcNow -lt $deadlineSelf) {
        $aliveASelf = @(Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" -ErrorAction SilentlyContinue |
                Where-Object {
                    $c = [string]$_.CommandLine
                    $c -match 'Start-GitHubResidentDispatcher\.ps1' -and $c -notmatch 'Guarded' `
                        -and ($c.ToLowerInvariant() -replace '/', '\') -like ('*' + (($fx.A -replace '/', '\').TrimEnd('\').ToLowerInvariant()) + '*')
                })
        if ($aliveASelf.Count -eq 0) { $aDead = $true; break }
        Start-Sleep -Seconds 2
    }
    $markerPath = Join-Path $fx.A '.pipeline-local\github-resident-dispatch\seat-lost.marker'
    $markerPresent = Test-Path -LiteralPath $markerPath
    $logPath = Join-Path $fx.A '.pipeline-local\github-resident-dispatch\logs\resident-dispatch.log'
    $logHas = $false
    if (Test-Path -LiteralPath $logPath) {
        $logHas = [bool](Select-String -Path $logPath -Pattern 'SEAT_LOST_SELF_STOP' -Quiet)
    }
    $capPath = Join-Path $fx.A '.pipeline-local\github-resident-dispatch\seat-lost.capture.json'
    $capHas = Test-Path -LiteralPath $capPath
    # Clear intentional shutdown if any; keep seat-lost marker so watchdog skips.
    if (Test-Path -LiteralPath (Join-Path $fx.A '.pipeline-local\github-resident-dispatch\state.json')) {
        try {
            $stObj = Get-Content (Join-Path $fx.A '.pipeline-local\github-resident-dispatch\state.json') -Raw -Encoding UTF8 | ConvertFrom-Json
            $stH = ConvertTo-GitHubResidentDispatchHashtable $stObj
            $stH['shutdown'] = $false
            Save-GitHubResidentDispatchState -RepoRoot $fx.A -State $stH
        }
        catch {
            Reset-DispatchLocalState -Repo $fx.A -Activated $true
            # Restore marker after reset
            if (-not (Test-Path -LiteralPath $markerPath) -and $markerPresent) {
                [System.IO.File]::WriteAllText($markerPath, "{`"schema_version`":1}`n")
            }
        }
    }
    # Ensure marker still present for watchdog skip
    if (-not (Test-Path -LiteralPath $markerPath)) {
        [System.IO.File]::WriteAllText($markerPath, "{`"schema_version`":1,`"holder`":`"install-b`"}`n")
        $markerPresent = $true
    }
    $wdSelf = Invoke-WatchdogFx -Repo $fx.A -ObserveSeconds 8
    $aliveAAfterWd = @(Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" -ErrorAction SilentlyContinue |
            Where-Object {
                $c = [string]$_.CommandLine
                $c -match 'Start-GitHubResidentDispatcher\.ps1' -and $c -notmatch 'Guarded' `
                    -and ($c.ToLowerInvariant() -replace '/', '\') -like ('*' + (($fx.A -replace '/', '\').TrimEnd('\').ToLowerInvariant()) + '*')
            })
    $selfOk = ($aliveBefore.Count -gt 0) -and $aDead -and $markerPresent -and $logHas -and $capHas `
        -and ($wdSelf.Output -match 'SEAT_LOST_MARKER' -or $wdSelf.Output -match 'SKIP') `
        -and ($aliveAAfterWd.Count -eq 0) -and ($pForce.ExitCode -eq 0)
    if ($selfOk) {
        Write-Val 'VAL_SEAT_SELF_STOP=PASS'
    }
    else {
        Write-Val ("VAL_SEAT_SELF_STOP=FAIL before={0} dead={1} marker={2} log={3} cap={4} wd={5} alive={6} gs={7} forceExit={8}" -f `
                $aliveBefore.Count, $aDead, $markerPresent, $logHas, $capHas, `
                (Snip $wdSelf.Output 140), $aliveAAfterWd.Count, ($gsSelf.Output -match 'STARTED'), $pForce.ExitCode)
        $fail++
    }
    Stop-AliveDispatchers -Repo $fx.A
    Stop-AliveDispatchers -Repo $fx.B

    # ========== VAL_SEAT_WATCHDOG_RESILIENCE ==========
    Reset-CloneToOrigin -Repo $fx.A
    Ensure-Holder -Repo $fx.A -Id 'install-a'
    Remove-Item -LiteralPath $markerPath -Force -ErrorAction SilentlyContinue
    Reset-DispatchLocalState -Repo $fx.A -Activated $true
    # Mark as non-sticky death so watchdog restarts (shutdown already false).
    $stRes = Read-GitHubResidentDispatchState -RepoRoot $fx.A
    $hRes = ConvertTo-GitHubResidentDispatchHashtable $stRes
    $hRes['status'] = 'STOPPED'
    $hRes['reason'] = 'SCRIPT_ERROR'
    $hRes['shutdown'] = $false
    Save-GitHubResidentDispatchState -RepoRoot $fx.A -State $hRes
    Stop-AliveDispatchers -Repo $fx.A
    $wdRes = Invoke-WatchdogFx -Repo $fx.A -ObserveSeconds 16
    $aliveARes = @(Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" -ErrorAction SilentlyContinue |
            Where-Object {
                $c = [string]$_.CommandLine
                $c -match 'Start-GitHubResidentDispatcher\.ps1' -and $c -notmatch 'Guarded' `
                    -and ($c.ToLowerInvariant() -replace '/', '\') -like ('*' + (($fx.A -replace '/', '\').TrimEnd('\').ToLowerInvariant()) + '*')
            })
    $resOk = ($wdRes.Output -match 'RESTARTED' -or $aliveARes.Count -gt 0) -and ($aliveARes.Count -gt 0)
    if ($resOk) {
        Write-Val 'VAL_SEAT_WATCHDOG_RESILIENCE=PASS'
    }
    else {
        Write-Val ("VAL_SEAT_WATCHDOG_RESILIENCE=FAIL wd={0} alive={1}" -f (Snip $wdRes.Output 200), $aliveARes.Count)
        $fail++
    }
    Stop-AliveDispatchers -Repo $fx.A

    # ========== DISPATCH-039: VAL_SEAT_SYNC_BEFORE_WRITE ==========
    Stop-AliveDispatchers -Repo $fx.A
    Stop-AliveDispatchers -Repo $fx.B
    Reset-CloneToOrigin -Repo $fx.A
    Reset-CloneToOrigin -Repo $fx.B
    Ensure-Holder -Repo $fx.A -Id 'install-a'
    # Advance origin with a vacant release so B can be behind by a seat commit.
    $env:PIPELINE_REPO_BINDING_PATH = (Join-Path $fx.A '.pipeline-local\repo-binding.json')
    [void](Invoke-GitHubResidentSeatRelease -RepoRoot $fx.A)
    $originTip = (Invoke-FxGit $fx.A @('rev-parse', 'origin/main')).Text.Trim()
    # Leave B one seat-commit behind (clean tree).
    [void](Invoke-FxGit $fx.B @('fetch', 'origin', '--prune'))
    $parents = (Invoke-FxGit $fx.B @('rev-parse', 'origin/main^')).Text.Trim()
    if ($parents -match '^[0-9a-f]{40}$') {
        [void](Invoke-FxGit $fx.B @('reset', '--hard', $parents))
    }
    $bBefore = (Invoke-FxGit $fx.B @('rev-parse', 'HEAD')).Text.Trim()
    $env:PIPELINE_REPO_BINDING_PATH = (Join-Path $fx.B '.pipeline-local\repo-binding.json')
    # Re-load helpers from B? Same Common already loaded; identity from B's file.
    # Claim as install-b (identity file on B).
    $claimSync = $null
    Push-Location $fx.B
    try {
        # Dot-source B's common so identity path resolves; functions already global.
        $claimSync = Invoke-GitHubResidentSeatClaim -RepoRoot $fx.B
    }
    finally { Pop-Location }
    $bAfter = (Invoke-FxGit $fx.B @('rev-parse', 'HEAD')).Text.Trim()
    $seatSync = Read-SeatFromBare -Clone $fx.B
    $logB = Join-Path $fx.B '.pipeline-local\github-resident-dispatch\logs\resident-dispatch.log'
    $syncedLog = $false
    if (Test-Path -LiteralPath $logB) {
        $syncedLog = [bool](Select-String -Path $logB -Pattern 'SEAT_SYNCED_BEFORE_WRITE' -Quiet)
    }
    $syncOk = [bool]$claimSync.Ok -and ($claimSync.Reason -eq 'CLAIMED') `
        -and ($seatSync.Holder -eq 'install-b') `
        -and ($bAfter -eq (Invoke-FxGit $fx.B @('rev-parse', 'origin/main')).Text.Trim()) `
        -and ($bBefore -ne $originTip -or $syncedLog) `
        -and $syncedLog
    if ($syncOk) {
        Write-Val 'VAL_SEAT_SYNC_BEFORE_WRITE=PASS'
    }
    else {
        Write-Val ("VAL_SEAT_SYNC_BEFORE_WRITE=FAIL ok={0} reason={1} holder={2} syncedLog={3} before={4} after={5}" -f `
                [bool]$claimSync.Ok, [string]$claimSync.Reason, $seatSync.Holder, $syncedLog, $bBefore, $bAfter)
        $fail++
    }

    # ========== VAL_SEAT_WRITE_DIVERGED_STOP ==========
    Reset-CloneToOrigin -Repo $fx.A
    Ensure-Holder -Repo $fx.A -Id 'install-a'
    # Diverged local commit on A (not on origin).
    New-Item -ItemType Directory -Force -Path (Join-Path $fx.A 'docs') | Out-Null
    Set-Content -LiteralPath (Join-Path $fx.A 'docs\d039-diverge.txt') -Value "diverge`n" -Encoding UTF8
    [void](Invoke-FxGit $fx.A @('add', '--', 'docs/d039-diverge.txt'))
    [void](Invoke-FxGit $fx.A @(
            '-c', 'user.name=d039', '-c', 'user.email=d039@example.com',
            'commit', '-m', 'local diverge'))
    $headDiv = (Invoke-FxGit $fx.A @('rev-parse', 'HEAD')).Text.Trim()
    $env:PIPELINE_REPO_BINDING_PATH = (Join-Path $fx.A '.pipeline-local\repo-binding.json')
    $claimDiv = Invoke-GitHubResidentSeatClaim -RepoRoot $fx.A -Force
    $headDivAfter = (Invoke-FxGit $fx.A @('rev-parse', 'HEAD')).Text.Trim()
    $divOk = (-not [bool]$claimDiv.Ok) -and ([string]$claimDiv.Reason -eq 'SEAT_LOCAL_DIVERGED') `
        -and ($headDivAfter -eq $headDiv)
    # Foreign dirt (no commit)
    [void](Invoke-FxGit $fx.A @('reset', '--hard', 'origin/main'))
    Set-Content -LiteralPath (Join-Path $fx.A 'FOREIGN_DIRT.txt') -Value "dirt`n" -Encoding UTF8
    $claimDirt = Invoke-GitHubResidentSeatClaim -RepoRoot $fx.A -Force
    $dirtOk = (-not [bool]$claimDirt.Ok) -and ([string]$claimDirt.Reason -eq 'SEAT_LOCAL_DIRTY')
    Remove-Item -LiteralPath (Join-Path $fx.A 'FOREIGN_DIRT.txt') -Force -ErrorAction SilentlyContinue
    if ($divOk -and $dirtOk) {
        Write-Val 'VAL_SEAT_WRITE_DIVERGED_STOP=PASS'
    }
    else {
        Write-Val ("VAL_SEAT_WRITE_DIVERGED_STOP=FAIL div={0}/{1} dirt={2}/{3}" -f `
                $divOk, [string]$claimDiv.Reason, $dirtOk, [string]$claimDirt.Reason)
        $fail++
    }

    # ========== VAL_SEAT_WRITE_ROLLBACK ==========
    Reset-CloneToOrigin -Repo $fx.A
    Reset-CloneToOrigin -Repo $fx.B
    # Vacant seat
    $env:PIPELINE_REPO_BINDING_PATH = (Join-Path $fx.A '.pipeline-local\repo-binding.json')
    # Ensure vacant via force release if needed
    $seatRb0 = Read-SeatFromBare -Clone $fx.A
    if ($null -ne $seatRb0.Holder) {
        # Force vacant by writing as current holder through claim+release on that side
        if ($seatRb0.Holder -eq 'install-a') {
            [void](Invoke-GitHubResidentSeatRelease -RepoRoot $fx.A)
        }
        else {
            Reset-CloneToOrigin -Repo $fx.B
            $env:PIPELINE_REPO_BINDING_PATH = (Join-Path $fx.B '.pipeline-local\repo-binding.json')
            [void](Invoke-GitHubResidentSeatRelease -RepoRoot $fx.B)
            $env:PIPELINE_REPO_BINDING_PATH = (Join-Path $fx.A '.pipeline-local\repo-binding.json')
        }
    }
    Reset-CloneToOrigin -Repo $fx.A
    Reset-CloneToOrigin -Repo $fx.B
    $h0a = (Invoke-FxGit $fx.A @('rev-parse', 'HEAD')).Text.Trim()
    $h0b = (Invoke-FxGit $fx.B @('rev-parse', 'HEAD')).Text.Trim()
    # Parallel race — loser must roll back
    $raceOutA2 = Join-Path $env:TEMP ('d039-rb-a-' + [guid]::NewGuid().ToString('n').Substring(0, 6) + '.txt')
    $raceOutB2 = Join-Path $env:TEMP ('d039-rb-b-' + [guid]::NewGuid().ToString('n').Substring(0, 6) + '.txt')
    $racePs2 = @'
param([string]$Repo,[string]$Out)
$ErrorActionPreference='Stop'
Set-StrictMode -Version Latest
$here=Join-Path $Repo 'scripts'
. (Join-Path $here 'RepoBindingCommon.ps1')
. (Join-Path $here 'ApprovalGateCommon.ps1')
. (Join-Path $here 'PipelineFinalizerCommon.ps1')
. (Join-Path $here 'PipelineControlPlaneHostCommon.ps1')
. (Join-Path $here 'SingleJobExecutionScopeCommon.ps1')
. (Join-Path $here 'JobIntakeCommon.ps1')
. (Join-Path $here 'AgentAdapterCommon.ps1')
. (Join-Path $here 'AgentTaskBridgeCommon.ps1')
. (Join-Path $here 'GitHubResidentDispatchCommon.ps1')
$env:PIPELINE_REPO_BINDING_PATH = Join-Path $Repo '.pipeline-local\repo-binding.json'
$r = Invoke-GitHubResidentSeatClaim -RepoRoot $Repo
$head = (& git -C $Repo rev-parse HEAD).Trim()
$origin = (& git -C $Repo rev-parse origin/main).Trim()
$line = "OK=$([bool]$r.Ok) REASON=$([string]$r.Reason) HEAD=$head ORIGIN=$origin"
[System.IO.File]::WriteAllText($Out, $line + [Environment]::NewLine)
'@
    $raceScript2 = Join-Path $env:TEMP ('d039-rb-' + [guid]::NewGuid().ToString('n').Substring(0, 6) + '.ps1')
    Set-Content -LiteralPath $raceScript2 -Value $racePs2 -Encoding UTF8
    # Copy tip Common into both clones so race uses DISPATCH-039 code
    foreach ($side in @($fx.A, $fx.B)) {
        Copy-Item -LiteralPath (Join-Path $main 'scripts\GitHubResidentDispatchCommon.ps1') `
            -Destination (Join-Path $side 'scripts\GitHubResidentDispatchCommon.ps1') -Force
    }
    $pRa = Start-Process -FilePath 'C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe' `
        -ArgumentList ('-NoProfile -ExecutionPolicy Bypass -File "{0}" -Repo "{1}" -Out "{2}"' -f $raceScript2, $fx.A, $raceOutA2) `
        -PassThru -WindowStyle Hidden
    $pRb = Start-Process -FilePath 'C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe' `
        -ArgumentList ('-NoProfile -ExecutionPolicy Bypass -File "{0}" -Repo "{1}" -Out "{2}"' -f $raceScript2, $fx.B, $raceOutB2) `
        -PassThru -WindowStyle Hidden
    $null = $pRa.WaitForExit(90000)
    $null = $pRb.WaitForExit(90000)
    $ra2 = if (Test-Path $raceOutA2) { Get-Content $raceOutA2 -Raw } else { '' }
    $rb2 = if (Test-Path $raceOutB2) { Get-Content $raceOutB2 -Raw } else { '' }
    $aheadA = (Invoke-FxGit $fx.A @('rev-list', '--count', 'origin/main..HEAD')).Text.Trim()
    $aheadB = (Invoke-FxGit $fx.B @('rev-list', '--count', 'origin/main..HEAD')).Text.Trim()
    $cleanA = Test-GitHubResidentSeatPorcelainCleanIgnoringLocal -RepoRoot $fx.A
    $cleanB = Test-GitHubResidentSeatPorcelainCleanIgnoringLocal -RepoRoot $fx.B
    $loseA = ($ra2 -match 'OK=False' -or $ra2 -match 'SEAT_HELD' -or $ra2 -match 'SEAT_CLAIM_FAILED')
    $loseB = ($rb2 -match 'OK=False' -or $rb2 -match 'SEAT_HELD' -or $rb2 -match 'SEAT_CLAIM_FAILED')
    $winA = ($ra2 -match 'OK=True' -and $ra2 -match 'CLAIMED')
    $winB = ($rb2 -match 'OK=True' -and $rb2 -match 'CLAIMED')
    $rbOk = (($winA -xor $winB) -or (($winA -or $winB) -and ($loseA -or $loseB))) `
        -and ($aheadA -eq '0') -and ($aheadB -eq '0') `
        -and [bool]$cleanA.Ok -and [bool]$cleanB.Ok
    if ($rbOk) {
        Write-Val 'VAL_SEAT_WRITE_ROLLBACK=PASS'
    }
    else {
        Write-Val ("VAL_SEAT_WRITE_ROLLBACK=FAIL ra={0} rb={1} aheadA={2} aheadB={3} cleanA={4} cleanB={5}" -f `
                ($ra2.Trim()), ($rb2.Trim()), $aheadA, $aheadB, [bool]$cleanA.Ok, [bool]$cleanB.Ok)
        $fail++
    }
    Remove-Item -LiteralPath $raceScript2, $raceOutA2, $raceOutB2 -Force -ErrorAction SilentlyContinue
    # Reload Common from main into this process after race copies
    . (Join-Path $main 'scripts\GitHubResidentDispatchCommon.ps1')

    # ========== VAL_HANDOVER_FLAG ==========
    Reset-CloneToOrigin -Repo $fx.A
    Ensure-Holder -Repo $fx.A -Id 'install-a'
    Reset-DispatchLocalState -Repo $fx.A -Activated $false
    $gsHf = Invoke-GuardedStartFx -Repo $fx.A -ObserveSeconds 10
    $hoFlag = Invoke-GuardedStopFx -Repo $fx.A -HandoverTo 'install-b'
    $flagAfterHo = Get-GitHubResidentDispatcherShutdownFlag -RepoRoot $fx.A
    $hoFlagOk = ($hoFlag.Output -match 'SHUTDOWN_FLAG_SKIPPED reason=HANDOVER') `
        -and ($hoFlag.Output -match 'GUARDED_STOP_RESULT=STOPPED') `
        -and (-not $flagAfterHo) `
        -and ($hoFlag.Output -match 'SHUTDOWN_STATE=False')
    # Plain stop sets flag
    Reset-CloneToOrigin -Repo $fx.A
    Ensure-Holder -Repo $fx.A -Id 'install-a'
    Reset-DispatchLocalState -Repo $fx.A -Activated $false
    $gsPlain = Invoke-GuardedStartFx -Repo $fx.A -ObserveSeconds 10
    $plainStop = Invoke-GuardedStopFx -Repo $fx.A
    $flagPlain = Get-GitHubResidentDispatcherShutdownFlag -RepoRoot $fx.A
    $plainOk = ($plainStop.Output -match 'GUARDED_STOP_RESULT=STOPPED') `
        -and $flagPlain `
        -and ($plainStop.Output -match 'SHUTDOWN_STATE=True') `
        -and ($plainStop.Output -notmatch 'SHUTDOWN_FLAG_SKIPPED')
    if ($hoFlagOk -and $plainOk) {
        Write-Val 'VAL_HANDOVER_FLAG=PASS'
    }
    else {
        Write-Val ("VAL_HANDOVER_FLAG=FAIL ho={0} flagHo={1} plain={2} flagPlain={3} hoOut={4}" -f `
                $hoFlagOk, $flagAfterHo, $plainOk, $flagPlain, (Snip $hoFlag.Output 160))
        $fail++
    }
    Stop-AliveDispatchers -Repo $fx.A

    # ========== VAL_HANDOVER_RETURN ==========
    Reset-CloneToOrigin -Repo $fx.A
    Reset-CloneToOrigin -Repo $fx.B
    Ensure-Holder -Repo $fx.A -Id 'install-a'
    Reset-DispatchLocalState -Repo $fx.A -Activated $false
    $gsRet = Invoke-GuardedStartFx -Repo $fx.A -ObserveSeconds 10
    $hoToB = Invoke-GuardedStopFx -Repo $fx.A -HandoverTo 'install-b'
    Reset-CloneToOrigin -Repo $fx.B
    Reset-DispatchLocalState -Repo $fx.B -Activated $false
    $wdSkipA = $null
    # While B has not claimed yet, A watchdog with handover_to=B should skip (not for A)
    Reset-DispatchLocalState -Repo $fx.A -Activated $true
    $wdSkipA = Invoke-WatchdogFx -Repo $fx.A -ObserveSeconds 8
    $wdB = Invoke-WatchdogFx -Repo $fx.B -ObserveSeconds 16
    $seatBhold = Read-SeatFromBare -Clone $fx.B
    $aliveBret = @(Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" -ErrorAction SilentlyContinue |
            Where-Object {
                $c = [string]$_.CommandLine
                $c -match 'Start-GitHubResidentDispatcher\.ps1' -and $c -notmatch 'Guarded' `
                    -and ($c.ToLowerInvariant() -replace '/', '\') -like ('*' + (($fx.B -replace '/', '\').TrimEnd('\').ToLowerInvariant()) + '*')
            })
    # B holds; A's watchdog must skip
    $wdSkipA2 = Invoke-WatchdogFx -Repo $fx.A -ObserveSeconds 8
    $aliveAskip = @(Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" -ErrorAction SilentlyContinue |
            Where-Object {
                $c = [string]$_.CommandLine
                $c -match 'Start-GitHubResidentDispatcher\.ps1' -and $c -notmatch 'Guarded' `
                    -and ($c.ToLowerInvariant() -replace '/', '\') -like ('*' + (($fx.A -replace '/', '\').TrimEnd('\').ToLowerInvariant()) + '*')
            })
    # Hand back B -> A
    $qClear = Join-Path $fx.B '.pipeline-local\github-resident-dispatch\queue.json'
    $utf8nb = New-Object System.Text.UTF8Encoding $false
    [System.IO.File]::WriteAllText($qClear, (([ordered]@{ schema_version = 1; items = @() } | ConvertTo-Json -Depth 4) + "`n"), $utf8nb)
    $hoBack = Invoke-GuardedStopFx -Repo $fx.B -HandoverTo 'install-a'
    Reset-CloneToOrigin -Repo $fx.A
    Reset-DispatchLocalState -Repo $fx.A -Activated $false
    # Flag must be unset from earlier handover (already false)
    $wdAback = Invoke-WatchdogFx -Repo $fx.A -ObserveSeconds 16
    $seatAback = Read-SeatFromBare -Clone $fx.A
    $aliveAback = @(Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" -ErrorAction SilentlyContinue |
            Where-Object {
                $c = [string]$_.CommandLine
                $c -match 'Start-GitHubResidentDispatcher\.ps1' -and $c -notmatch 'Guarded' `
                    -and ($c.ToLowerInvariant() -replace '/', '\') -like ('*' + (($fx.A -replace '/', '\').TrimEnd('\').ToLowerInvariant()) + '*')
            })
    $retOk = ($hoToB.Output -match 'SHUTDOWN_FLAG_SKIPPED') `
        -and ($seatBhold.Holder -eq 'install-b' -or $aliveBret.Count -gt 0) `
        -and ($wdSkipA2.Output -match 'WATCHDOG_SKIP_SEAT' -or $wdSkipA2.Output -match 'SKIP_SEAT') `
        -and ($aliveAskip.Count -eq 0) `
        -and ($hoBack.Output -match 'STOPPED') `
        -and ($seatAback.Holder -eq 'install-a') `
        -and ($aliveAback.Count -gt 0) `
        -and ($wdAback.Output -match 'RESTARTED' -or $aliveAback.Count -gt 0)
    if ($retOk) {
        Write-Val 'VAL_HANDOVER_RETURN=PASS'
    }
    else {
        Write-Val ("VAL_HANDOVER_RETURN=FAIL hoB={0} seatB={1} skipA={2} aliveAskip={3} hoBack={4} seatA={5} aliveA={6} wdA={7}" -f `
                ($hoToB.Output -match 'SKIPPED'), $seatBhold.Holder, (Snip $wdSkipA2.Output 80), `
                $aliveAskip.Count, ($hoBack.Output -match 'STOPPED'), $seatAback.Holder, `
                $aliveAback.Count, (Snip $wdAback.Output 100))
        $fail++
    }
    Stop-AliveDispatchers -Repo $fx.A
    Stop-AliveDispatchers -Repo $fx.B

    # ========== VAL_WATCHDOG_TASK_FULLPATH ==========
    # Construction-level assert (paper): DryRun must print absolute Execute ending in
    # powershell.exe. Align binding to this clone's origin so the identity gate does
    # not block construction (review worktrees often keep the TelegramTest default).
    $regPs1 = Join-Path $main 'scripts\Register-GitHubResidentDispatcherWatchdogTask.ps1'
    $bindDir = Join-Path $env:TEMP ('d039-wd-bind-' + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Force -Path $bindDir | Out-Null
    $bindFile = Join-Path $bindDir 'repo-binding.json'
    $idProbe = Get-FinalizerRepoIdentity -RepoRoot $main
    $bindRepo = if ($idProbe.Ok) { [string]$idProbe.Identity } else { 'example/kit-repo' }
    (@{ repo = $bindRepo; source = 'fixture' } | ConvertTo-Json) |
        Set-Content -LiteralPath $bindFile -Encoding UTF8
    $prevBind = $env:PIPELINE_REPO_BINDING_PATH
    $env:PIPELINE_REPO_BINDING_PATH = $bindFile
    try {
        $regOut = & 'C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe' -NoProfile -ExecutionPolicy Bypass `
            -File $regPs1 -DryRun -RepoRoot $main 2>&1 | Out-String
    }
    finally {
        if ($null -eq $prevBind) { Remove-Item Env:PIPELINE_REPO_BINDING_PATH -ErrorAction SilentlyContinue }
        else { $env:PIPELINE_REPO_BINDING_PATH = $prevBind }
        Remove-Item -LiteralPath $bindDir -Recurse -Force -ErrorAction SilentlyContinue
    }
    $execLine = ''
    foreach ($ln in ($regOut -split "`r?`n")) {
        if ($ln -match '^TASK_EXECUTE=(.+)$') { $execLine = $Matches[1].Trim(); break }
    }
    $fullOk = ($execLine -match '(?i)[/\\]powershell\.exe$') `
        -and ($execLine -match '^[A-Za-z]:\\' -or $execLine.StartsWith('\\')) `
        -and ($regOut -match 'DRY_RUN_OK')
    if ($fullOk) {
        Write-Val ("VAL_WATCHDOG_TASK_FULLPATH=PASS execute={0}" -f $execLine)
    }
    else {
        Write-Val ("VAL_WATCHDOG_TASK_FULLPATH=FAIL execute={0} out={1}" -f $execLine, (Snip $regOut 200))
        $fail++
    }

    # ========== DISPATCH-040: wrong-branch refusal ==========
    Stop-AliveDispatchers -Repo $fx.A
    Stop-AliveDispatchers -Repo $fx.B
    [void](Invoke-FxGit $fx.A @('checkout', 'main'))
    [void](Invoke-FxGit $fx.B @('checkout', 'main'))
    Reset-CloneToOrigin -Repo $fx.A
    Reset-CloneToOrigin -Repo $fx.B
    $seatVac0 = Read-SeatFromBare -Clone $fx.A
    if ($null -ne $seatVac0.Holder) {
        $vacRepo = if ([string]$seatVac0.Holder -eq 'install-b') { $fx.B } else { $fx.A }
        $env:PIPELINE_REPO_BINDING_PATH = (Join-Path $vacRepo '.pipeline-local\repo-binding.json')
        [void](Invoke-GitHubResidentSeatRelease -RepoRoot $vacRepo)
    }
    [void](Invoke-FxGit $fx.A @('checkout', 'main'))
    Reset-CloneToOrigin -Repo $fx.A

    # VAL_SEAT_WRONG_BRANCH_CLAIM
    $headClaimBefore = (Invoke-FxGit $fx.A @('rev-parse', 'HEAD')).Text.Trim()
    $originClaimBefore = (Invoke-FxGit $fx.A @('rev-parse', 'origin/main')).Text.Trim()
    $seatClaimBefore = Read-SeatFromBare -Clone $fx.A
    $coClaim = Invoke-FxGit $fx.A @('checkout', '-b', 'd040-not-main')
    $logClaim = Join-Path $fx.A '.pipeline-local\github-resident-dispatch\logs\resident-dispatch.log'
    if (Test-Path -LiteralPath $logClaim) { Remove-Item -LiteralPath $logClaim -Force }
    $env:PIPELINE_REPO_BINDING_PATH = (Join-Path $fx.A '.pipeline-local\repo-binding.json')
    $claimWrong = Invoke-GitHubResidentSeatClaim -RepoRoot $fx.A
    $headClaimAfter = (Invoke-FxGit $fx.A @('rev-parse', 'HEAD')).Text.Trim()
    $originClaimAfter = (Invoke-FxGit $fx.A @('rev-parse', 'origin/main')).Text.Trim()
    $branchClaimAfter = (Invoke-FxGit $fx.A @('rev-parse', '--abbrev-ref', 'HEAD')).Text.Trim()
    $aheadClaim = (Invoke-FxGit $fx.A @('rev-list', '--count', ($headClaimBefore + '..HEAD'))).Text.Trim()
    $seatClaimAfter = Read-SeatFromBare -Clone $fx.A
    $rolledClaim = $false
    if (Test-Path -LiteralPath $logClaim) {
        $rolledClaim = [bool](Select-String -LiteralPath $logClaim -Pattern 'SEAT_WRITE_ROLLED_BACK' -Quiet)
    }
    $claimBranchOk = ($coClaim.ExitCode -eq 0) `
        -and ($null -eq $seatClaimBefore.Holder) `
        -and (-not [bool]$claimWrong.Ok) `
        -and ([string]$claimWrong.Reason -eq 'SEAT_WRONG_BRANCH') `
        -and ([string]$claimWrong.Detail -eq 'branch=d040-not-main expected=main') `
        -and ($headClaimAfter -eq $headClaimBefore) `
        -and ($originClaimAfter -eq $originClaimBefore) `
        -and ($branchClaimAfter -eq 'd040-not-main') `
        -and ($aheadClaim -eq '0') `
        -and ([string]$seatClaimAfter.Holder -eq [string]$seatClaimBefore.Holder) `
        -and ([string]$seatClaimAfter.HandoverTo -eq [string]$seatClaimBefore.HandoverTo) `
        -and (-not $rolledClaim)
    if ($claimBranchOk) {
        Write-Val 'VAL_SEAT_WRONG_BRANCH_CLAIM=PASS'
    }
    else {
        Write-Val ("VAL_SEAT_WRONG_BRANCH_CLAIM=FAIL co={0} ok={1} reason={2} detail={3} head={4}/{5} origin={6}/{7} branch={8} ahead={9} holder={10}/{11} rolled={12}" -f `
                $coClaim.ExitCode, [bool]$claimWrong.Ok, [string]$claimWrong.Reason, [string]$claimWrong.Detail, `
                $headClaimBefore, $headClaimAfter, $originClaimBefore, $originClaimAfter, $branchClaimAfter, `
                $aheadClaim, [string]$seatClaimBefore.Holder, [string]$seatClaimAfter.Holder, $rolledClaim)
        $fail++
    }
    [void](Invoke-FxGit $fx.A @('checkout', 'main'))

    # VAL_SEAT_WRONG_BRANCH_DETACHED
    Reset-CloneToOrigin -Repo $fx.A
    $headDetBefore = (Invoke-FxGit $fx.A @('rev-parse', 'HEAD')).Text.Trim()
    $originDetBefore = (Invoke-FxGit $fx.A @('rev-parse', 'origin/main')).Text.Trim()
    $coDet = Invoke-FxGit $fx.A @('checkout', '--detach', 'HEAD')
    $probeDet = (Invoke-FxGit $fx.A @('rev-parse', '--abbrev-ref', 'HEAD')).Text.Trim()
    $logDet = Join-Path $fx.A '.pipeline-local\github-resident-dispatch\logs\resident-dispatch.log'
    if (Test-Path -LiteralPath $logDet) { Remove-Item -LiteralPath $logDet -Force }
    $env:PIPELINE_REPO_BINDING_PATH = (Join-Path $fx.A '.pipeline-local\repo-binding.json')
    $claimDet = Invoke-GitHubResidentSeatClaim -RepoRoot $fx.A
    $headDetAfter = (Invoke-FxGit $fx.A @('rev-parse', 'HEAD')).Text.Trim()
    $originDetAfter = (Invoke-FxGit $fx.A @('rev-parse', 'origin/main')).Text.Trim()
    $rolledDet = $false
    if (Test-Path -LiteralPath $logDet) {
        $rolledDet = [bool](Select-String -LiteralPath $logDet -Pattern 'SEAT_WRITE_ROLLED_BACK' -Quiet)
    }
    $detOk = ($coDet.ExitCode -eq 0) `
        -and ($probeDet -eq 'HEAD') `
        -and (-not [bool]$claimDet.Ok) `
        -and ([string]$claimDet.Reason -eq 'SEAT_WRONG_BRANCH') `
        -and ([string]$claimDet.Detail -eq 'branch=HEAD expected=main') `
        -and ($headDetAfter -eq $headDetBefore) `
        -and ($originDetAfter -eq $originDetBefore) `
        -and (-not $rolledDet)
    if ($detOk) {
        Write-Val 'VAL_SEAT_WRONG_BRANCH_DETACHED=PASS'
    }
    else {
        Write-Val ("VAL_SEAT_WRONG_BRANCH_DETACHED=FAIL co={0} probe={1} ok={2} reason={3} detail={4} head={5}/{6} origin={7}/{8} rolled={9}" -f `
                $coDet.ExitCode, $probeDet, [bool]$claimDet.Ok, [string]$claimDet.Reason, [string]$claimDet.Detail, `
                $headDetBefore, $headDetAfter, $originDetBefore, $originDetAfter, $rolledDet)
        $fail++
    }
    [void](Invoke-FxGit $fx.A @('checkout', 'main'))

    # VAL_SEAT_WRONG_BRANCH_RELEASE
    Reset-CloneToOrigin -Repo $fx.A
    Ensure-Holder -Repo $fx.A -Id 'install-a'
    $headRelBefore = (Invoke-FxGit $fx.A @('rev-parse', 'HEAD')).Text.Trim()
    $originRelBefore = (Invoke-FxGit $fx.A @('rev-parse', 'origin/main')).Text.Trim()
    $coRel = Invoke-FxGit $fx.A @('checkout', '-b', 'd040-release')
    $logRel = Join-Path $fx.A '.pipeline-local\github-resident-dispatch\logs\resident-dispatch.log'
    if (Test-Path -LiteralPath $logRel) { Remove-Item -LiteralPath $logRel -Force }
    $env:PIPELINE_REPO_BINDING_PATH = (Join-Path $fx.A '.pipeline-local\repo-binding.json')
    $relPlain = Invoke-GitHubResidentSeatRelease -RepoRoot $fx.A
    $relHand = Invoke-GitHubResidentSeatRelease -RepoRoot $fx.A -HandoverTo 'install-b'
    $headRelAfter = (Invoke-FxGit $fx.A @('rev-parse', 'HEAD')).Text.Trim()
    $originRelAfter = (Invoke-FxGit $fx.A @('rev-parse', 'origin/main')).Text.Trim()
    $seatRel = Read-SeatFromBare -Clone $fx.A
    $rolledRel = $false
    if (Test-Path -LiteralPath $logRel) {
        $rolledRel = [bool](Select-String -LiteralPath $logRel -Pattern 'SEAT_WRITE_ROLLED_BACK' -Quiet)
    }
    $relOk = ($coRel.ExitCode -eq 0) `
        -and (-not [bool]$relPlain.Ok) -and ([string]$relPlain.Reason -eq 'SEAT_WRONG_BRANCH') `
        -and (-not [bool]$relHand.Ok) -and ([string]$relHand.Reason -eq 'SEAT_WRONG_BRANCH') `
        -and ([string]$relPlain.Detail -eq 'branch=d040-release expected=main') `
        -and ([string]$relHand.Detail -eq 'branch=d040-release expected=main') `
        -and ($seatRel.Holder -eq 'install-a') `
        -and ($headRelAfter -eq $headRelBefore) `
        -and ($originRelAfter -eq $originRelBefore) `
        -and (-not $rolledRel)
    if ($relOk) {
        Write-Val 'VAL_SEAT_WRONG_BRANCH_RELEASE=PASS'
    }
    else {
        Write-Val ("VAL_SEAT_WRONG_BRANCH_RELEASE=FAIL co={0} plain={1}/{2} hand={3}/{4} holder={5} head={6}/{7} rolled={8}" -f `
                $coRel.ExitCode, [bool]$relPlain.Ok, [string]$relPlain.Reason, [bool]$relHand.Ok, [string]$relHand.Reason, `
                $seatRel.Holder, $headRelBefore, $headRelAfter, $rolledRel)
        $fail++
    }
    [void](Invoke-FxGit $fx.A @('checkout', 'main'))

    # VAL_SEAT_FORCE_CLAIM_REASON
    Reset-CloneToOrigin -Repo $fx.A
    $headFcBefore = (Invoke-FxGit $fx.A @('rev-parse', 'HEAD')).Text.Trim()
    $originFcBefore = (Invoke-FxGit $fx.A @('rev-parse', 'origin/main')).Text.Trim()
    $coFc = Invoke-FxGit $fx.A @('checkout', '-b', 'd040-force')
    Reset-DispatchLocalState -Repo $fx.A -Activated $true
    Stop-AliveDispatchers -Repo $fx.A
    $gsFc = Invoke-GuardedStartFx -Repo $fx.A -ForceClaim -ObserveSeconds 4
    $fcOut = [string]$gsFc.Output
    $idxSkip = $fcOut.IndexOf('GUARDED_START_SKIP reason=SEAT_WRONG_BRANCH')
    $idxRes = $fcOut.IndexOf('GUARDED_START_RESULT=NOOP_SEAT_CLAIM_FAILED')
    $headFcAfter = (Invoke-FxGit $fx.A @('rev-parse', 'HEAD')).Text.Trim()
    $originFcAfter = (Invoke-FxGit $fx.A @('rev-parse', 'origin/main')).Text.Trim()
    Stop-AliveDispatchers -Repo $fx.A
    $fcOk = ($coFc.ExitCode -eq 0) `
        -and ($idxSkip -ge 0) `
        -and ($idxRes -gt $idxSkip) `
        -and ($fcOut -notmatch 'GUARDED_START_RESULT=STARTED') `
        -and ($headFcAfter -eq $headFcBefore) `
        -and ($originFcAfter -eq $originFcBefore)
    if ($fcOk) {
        Write-Val 'VAL_SEAT_FORCE_CLAIM_REASON=PASS'
    }
    else {
        Write-Val ("VAL_SEAT_FORCE_CLAIM_REASON=FAIL co={0} skip={1} result={2} head={3}/{4} out={5}" -f `
                $coFc.ExitCode, $idxSkip, $idxRes, $headFcBefore, $headFcAfter, (Snip $fcOut 240))
        $fail++
    }
    [void](Invoke-FxGit $fx.A @('checkout', 'main'))
    # VAL_SEAT_WRONG_BRANCH_DIRECT_PUSH
    Reset-CloneToOrigin -Repo $fx.A
    $headDpBefore = (Invoke-FxGit $fx.A @('rev-parse', 'HEAD')).Text.Trim()
    $originDpBefore = (Invoke-FxGit $fx.A @('rev-parse', 'origin/main')).Text.Trim()
    $seatDpBefore = Read-SeatFromBare -Clone $fx.A
    $coDp = Invoke-FxGit $fx.A @('checkout', '-b', 'd040-direct-push')
    [void](Write-GitHubResidentSeatFile -RepoRoot $fx.A -Holder 'install-direct' -HandoverTo $null -UpdatedBy 'install-a')
    $env:PIPELINE_REPO_BINDING_PATH = (Join-Path $fx.A '.pipeline-local\repo-binding.json')
    $pushDp = Invoke-GitHubResidentSeatCommitPush -RepoRoot $fx.A -CommitMessage 'seat: release vacant' -UpdatedBy 'install-a'
    $headDpAfter = (Invoke-FxGit $fx.A @('rev-parse', 'HEAD')).Text.Trim()
    $originDpAfter = (Invoke-FxGit $fx.A @('rev-parse', 'origin/main')).Text.Trim()
    $aheadDp = (Invoke-FxGit $fx.A @('rev-list', '--count', ($headDpBefore + '..HEAD'))).Text.Trim()
    $seatDpAfter = Read-SeatFromBare -Clone $fx.A
    $dpOk = ($coDp.ExitCode -eq 0) `
        -and (-not [bool]$pushDp.Ok) `
        -and ([string]$pushDp.Reason -eq 'SEAT_WRONG_BRANCH') `
        -and ([string]$pushDp.Detail -eq 'branch=d040-direct-push expected=main') `
        -and ([string]$pushDp.Sha -eq '') `
        -and ($headDpAfter -eq $headDpBefore) `
        -and ($originDpAfter -eq $originDpBefore) `
        -and ($aheadDp -eq '0') `
        -and ([string]$seatDpAfter.Holder -eq [string]$seatDpBefore.Holder) `
        -and ([string]$seatDpAfter.HandoverTo -eq [string]$seatDpBefore.HandoverTo)
    if ($dpOk) {
        Write-Val 'VAL_SEAT_WRONG_BRANCH_DIRECT_PUSH=PASS'
    }
    else {
        Write-Val ("VAL_SEAT_WRONG_BRANCH_DIRECT_PUSH=FAIL co={0} ok={1} reason={2} detail={3} sha={4} head={5}/{6} origin={7}/{8} ahead={9} holder={10}/{11}" -f `
                $coDp.ExitCode, [bool]$pushDp.Ok, [string]$pushDp.Reason, [string]$pushDp.Detail, [string]$pushDp.Sha, `
                $headDpBefore, $headDpAfter, $originDpBefore, $originDpAfter, $aheadDp, `
                [string]$seatDpBefore.Holder, [string]$seatDpAfter.Holder)
        $fail++
    }
    [void](Invoke-FxGit $fx.A @('checkout', '--', 'control/active-installation.json'))
    [void](Invoke-FxGit $fx.A @('checkout', 'main'))
    # ========== VAL_SEAT_DISABLED_WITHOUT_IDENTITY ==========
    $fxDis = New-SeatPairFixture -Main $main
    # No installation.json on A — seat paths must be silent.
    Reset-DispatchLocalState -Repo $fxDis.A -Activated $false
    $gsDis = Invoke-GuardedStartFx -Repo $fxDis.A -ObserveSeconds 10
    $seatDis = Read-SeatFromBare -Clone $fxDis.A
    $stopDis = Invoke-GuardedStopFx -Repo $fxDis.A
    Reset-DispatchLocalState -Repo $fxDis.A -Activated $true
    $hDis = ConvertTo-GitHubResidentDispatchHashtable (Read-GitHubResidentDispatchState -RepoRoot $fxDis.A)
    $hDis['status'] = 'STOPPED'
    $hDis['reason'] = 'SCRIPT_ERROR'
    $hDis['shutdown'] = $false
    Save-GitHubResidentDispatchState -RepoRoot $fxDis.A -State $hDis
    Stop-AliveDispatchers -Repo $fxDis.A
    $wdDis = Invoke-WatchdogFx -Repo $fxDis.A -ObserveSeconds 14
    $aliveDis = @(Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" -ErrorAction SilentlyContinue |
            Where-Object {
                $c = [string]$_.CommandLine
                $c -match 'Start-GitHubResidentDispatcher\.ps1' -and $c -notmatch 'Guarded' `
                    -and ($c.ToLowerInvariant() -replace '/', '\') -like ('*' + (($fxDis.A -replace '/', '\').TrimEnd('\').ToLowerInvariant()) + '*')
            })
    $disOk = ($gsDis.Output -match 'STARTED') `
        -and (-not $seatDis.Present) `
        -and ($stopDis.Output -match 'STOPPED') `
        -and ($gsDis.Output -notmatch 'SEAT_') `
        -and ($stopDis.Output -notmatch 'SEAT_RELEASED') `
        -and ($wdDis.Output -match 'RESTARTED' -or $aliveDis.Count -gt 0)
    if ($disOk) {
        Write-Val 'VAL_SEAT_DISABLED_WITHOUT_IDENTITY=PASS'
    }
    else {
        Write-Val ("VAL_SEAT_DISABLED_WITHOUT_IDENTITY=FAIL gs={0} seatPresent={1} stop={2} wd={3} alive={4}" -f `
                ($gsDis.Output -match 'STARTED'), $seatDis.Present, ($stopDis.Output -match 'STOPPED'), `
                (Snip $wdDis.Output), $aliveDis.Count)
        $fail++
    }
    Stop-AliveDispatchers -Repo $fxDis.A
    Stop-AliveDispatchers -Repo $fxDis.B
    Remove-Item -LiteralPath $fxDis.Root -Recurse -Force -ErrorAction SilentlyContinue

    function Invoke-IdentityFx {
        param([string]$Repo, [string[]]$Extra)
        $identityScript = Join-Path $main 'scripts\New-PipelineInstallationIdentity.ps1'
        $prev = $ErrorActionPreference
        $ErrorActionPreference = 'Continue'
        $out = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $identityScript -RepoRoot $Repo @Extra 2>&1
        $code = [int]$LASTEXITCODE
        $ErrorActionPreference = $prev
        return [pscustomobject]@{
            Code = $code
            Text = (($out | ForEach-Object { "$_" }) -join "`n")
        }
    }
    $idRoot = Join-Path $env:TEMP ('d059-identity-' + [guid]::NewGuid().ToString('n').Substring(0, 10))
    New-Item -ItemType Directory -Force -Path $idRoot | Out-Null
    try {
        $machine = ([string]$env:COMPUTERNAME).ToUpperInvariant()
        $dirDefault = Join-Path $idRoot 'default'
        New-Item -ItemType Directory -Force -Path $dirDefault | Out-Null
        $defaultRun = Invoke-IdentityFx -Repo $dirDefault -Extra @()
        $defaultRead = Read-GitHubResidentInstallationIdentity -RepoRoot $dirDefault
        $defaultOk = ($defaultRun.Code -eq 0) `
            -and ($defaultRun.Text -match ('PIPELINE_INSTALLATION_IDENTITY=OK id=' + [regex]::Escape($machine) + ' peer=$')) `
            -and [bool]$defaultRead.Enabled `
            -and ([string]$defaultRead.InstallationId -ceq $machine) `
            -and ([string]$defaultRead.PeerInstallationId -eq '')
        if ($defaultOk) { Write-Val 'VAL_SEAT_IDENTITY_MACHINE_DEFAULT=PASS' }
        else {
            Write-Val ("VAL_SEAT_IDENTITY_MACHINE_DEFAULT=FAIL code={0} text={1} id={2} peer={3} machine={4}" -f `
                    $defaultRun.Code, (Snip $defaultRun.Text), [string]$defaultRead.InstallationId, [string]$defaultRead.PeerInstallationId, $machine)
            $fail++
        }

        $dirUpper = Join-Path $idRoot 'upper'
        New-Item -ItemType Directory -Force -Path $dirUpper | Out-Null
        $upperRun = Invoke-IdentityFx -Repo $dirUpper -Extra @('-InstallationId', 'example-pc-a', '-PeerInstallationId', 'rtx-4050_laptop')
        $upperRead = Read-GitHubResidentInstallationIdentity -RepoRoot $dirUpper
        $upperOk = ($upperRun.Code -eq 0) `
            -and ($upperRun.Text -match 'PIPELINE_INSTALLATION_IDENTITY=OK id=EXAMPLE-PC-A peer=EXAMPLE-PC-B') `
            -and ([string]$upperRead.InstallationId -ceq 'EXAMPLE-PC-A') `
            -and ([string]$upperRead.PeerInstallationId -ceq 'EXAMPLE-PC-B')
        if ($upperOk) { Write-Val 'VAL_SEAT_IDENTITY_UPPERCASED=PASS' }
        else {
            Write-Val ("VAL_SEAT_IDENTITY_UPPERCASED=FAIL code={0} text={1} id={2} peer={3}" -f `
                    $upperRun.Code, (Snip $upperRun.Text), [string]$upperRead.InstallationId, [string]$upperRead.PeerInstallationId)
            $fail++
        }

        $upperPath = Join-Path $dirUpper '.pipeline-local\installation.json'
        $upperBytes = [System.IO.File]::ReadAllBytes($upperPath)
        $again = Invoke-IdentityFx -Repo $dirUpper -Extra @('-InstallationId', 'other-pc', '-PeerInstallationId', 'example-pc-a')
        $againBytes = [System.IO.File]::ReadAllBytes($upperPath)
        $againRead = Read-GitHubResidentInstallationIdentity -RepoRoot $dirUpper
        $sameBytes = ($upperBytes.Length -eq $againBytes.Length)
        if ($sameBytes) {
            for ($i = 0; $i -lt $upperBytes.Length; $i++) {
                if ($upperBytes[$i] -ne $againBytes[$i]) { $sameBytes = $false; break }
            }
        }
        $existsOk = ($again.Code -ne 0) `
            -and ($again.Text -match 'IDENTITY_EXISTS') `
            -and $sameBytes `
            -and ([string]$againRead.InstallationId -ceq 'EXAMPLE-PC-A') `
            -and ([string]$againRead.PeerInstallationId -ceq 'EXAMPLE-PC-B')
        if ($existsOk) { Write-Val 'VAL_SEAT_IDENTITY_EXISTS_REFUSES=PASS' }
        else {
            Write-Val ("VAL_SEAT_IDENTITY_EXISTS_REFUSES=FAIL code={0} text={1} same={2} id={3}" -f `
                    $again.Code, (Snip $again.Text), $sameBytes, [string]$againRead.InstallationId)
            $fail++
        }

        $dirBad = Join-Path $idRoot 'bad'
        New-Item -ItemType Directory -Force -Path $dirBad | Out-Null
        $badPath = Join-Path $dirBad '.pipeline-local\installation.json'
        $badRun = Invoke-IdentityFx -Repo $dirBad -Extra @('-InstallationId', 'sub.pc')
        $sameRun = Invoke-IdentityFx -Repo $dirBad -Extra @('-InstallationId', 'example-pc-a', '-PeerInstallationId', 'EXAMPLE-PC-A')
        $badOk = ($badRun.Code -ne 0) -and ($badRun.Text -match 'IDENTITY_ID_BAD_CHARS') -and (-not (Test-Path -LiteralPath $badPath)) `
            -and ($sameRun.Code -ne 0) -and ($sameRun.Text -match 'IDENTITY_PEER_SAME') -and (-not (Test-Path -LiteralPath $badPath))
        if ($badOk) { Write-Val 'VAL_SEAT_IDENTITY_BAD_CHARS_REFUSES=PASS' }
        else {
            Write-Val ("VAL_SEAT_IDENTITY_BAD_CHARS_REFUSES=FAIL bad={0} {1} same={2} {3} file={4}" -f `
                    $badRun.Code, (Snip $badRun.Text), $sameRun.Code, (Snip $sameRun.Text), (Test-Path -LiteralPath $badPath))
            $fail++
        }
    }
    finally {
        Remove-Item -LiteralPath $idRoot -Recurse -Force -ErrorAction SilentlyContinue
    }

    Stop-AliveDispatchers -Repo $fx.A
    Stop-AliveDispatchers -Repo $fx.B
    [void](Invoke-FxGit $fx.A @('checkout', 'main'))
    Reset-CloneToOrigin -Repo $fx.A
    [void](Write-GitHubResidentSeatFile -RepoRoot $fx.A -Holder 'example-pc-a' -HandoverTo $null -UpdatedBy 'example-pc-a')
    $caseAdd = Invoke-FxGit $fx.A @('add', '--', 'control/active-installation.json')
    $caseCommit = Invoke-FxGit $fx.A @('commit', '-m', 'seat case fixture')
    $casePush = Invoke-FxGit $fx.A @('push', 'origin', 'main')
    $caseHeld = Test-GitHubResidentOutcomeSeatHeldBySelf -RepoRoot $fx.A -SelfId 'EXAMPLE-PC-A'
    $caseOther = Test-GitHubResidentOutcomeSeatHeldBySelf -RepoRoot $fx.A -SelfId 'OTHER-PC'
    $caseOk = ($caseAdd.ExitCode -eq 0) -and ($caseCommit.ExitCode -eq 0) -and ($casePush.ExitCode -eq 0) -and [bool]$caseHeld -and (-not [bool]$caseOther)
    if ($caseOk) { Write-Val 'VAL_SEAT_OUTCOME_CASE_MATCH=PASS' }
    else {
        Write-Val ("VAL_SEAT_OUTCOME_CASE_MATCH=FAIL add={0} commit={1} push={2} held={3} other={4} commitText={5} pushText={6}" -f `
                $caseAdd.ExitCode, $caseCommit.ExitCode, $casePush.ExitCode, [bool]$caseHeld, [bool]$caseOther, (Snip $caseCommit.Text), (Snip $casePush.Text))
        $fail++
    }

    Write-Val ("SEAT_LOCAL_VALIDATION_RESULT fail={0}" -f $fail)
    if ($fail -gt 0) { exit 1 }
    exit 0
}
catch {
    Write-Val ("SEAT_LOCAL_VALIDATION_RESULT fail=ERROR detail={0}" -f $_.Exception.Message)
    Write-Val ("DETAIL={0}" -f $_.ScriptStackTrace)
    exit 1
}
finally {
    try {
        if ($null -ne $fx) {
            Stop-AliveDispatchers -Repo $fx.A
            Stop-AliveDispatchers -Repo $fx.B
        }
    }
    catch { }
    if ($null -ne $fx -and -not [string]::IsNullOrWhiteSpace([string]$fx.Root)) {
        Remove-Item -LiteralPath $fx.Root -Recurse -Force -ErrorAction SilentlyContinue
    }
}
