# DISPATCH-041 fixture suite. Scheduler is DryRun only. Never -Apply.
[CmdletBinding()]
param()
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$script:FailCount = 0
. (Join-Path $PSScriptRoot 'PipelineSwitchCommon.ps1')
$script:PipelineSwitchWatchdogDryRun = $true
Initialize-PipelineSwitchTrustProbe
$script:GitHubResidentDispatchTrustOverride = $true

function Write-Case([string]$Name, [bool]$Ok, [string]$Detail) {
    if ($Ok) { Write-Output ($Name + '=PASS') }
    else { $script:FailCount++; Write-Output ($Name + '=FAIL ' + $Detail) }
}

function Invoke-FixGit {
    param([string]$Dir, [string[]]$GitArgs)
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    $out = & git -c safe.directory=* -C $Dir @GitArgs 2>&1
    $code = $LASTEXITCODE
    $ErrorActionPreference = $prev
    if ($code -ne 0) { throw ("git {0} failed: {1}" -f ($GitArgs -join ' '), ((@($out) | ForEach-Object { "$_" }) -join "`n")) }
}

function Write-Utf8File([string]$Path, [string]$Text) {
    $parent = Split-Path -Parent $Path
    if (-not (Test-Path -LiteralPath $parent)) { New-Item -ItemType Directory -Force -Path $parent | Out-Null }
    $normalized = ($Text -replace "`r`n", "`n") -replace "`n", "`r`n"
    $utf8 = New-Object System.Text.UTF8Encoding $false
    [System.IO.File]::WriteAllText($Path, $normalized, $utf8)
}

function New-SwitchFixture {
    param(
        [Parameter(Mandatory = $true)][string]$Name,
        [Parameter(Mandatory = $true)][string]$Repo,
        [Parameter(Mandatory = $true)][string]$Id,
        [string]$Peer = 'peer',
        [string]$Holder = '',
        [string]$Workspace = ''
    )
    $base = Join-Path $script:FixRoot $Name
    $origin = Join-Path $base 'origin.git'
    $work = Join-Path $base 'work'
    New-Item -ItemType Directory -Force -Path $base | Out-Null
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    & git init --bare $origin 2>&1 | Out-Null
    & git -C $origin symbolic-ref HEAD refs/heads/main 2>&1 | Out-Null
    & git clone $origin $work 2>&1 | Out-Null
    $ErrorActionPreference = $prev
    if (-not (Test-Path -LiteralPath (Join-Path $work '.git'))) { throw "clone failed $Name" }
    Invoke-FixGit -Dir $work -GitArgs @('config', 'user.email', 'fixture@example.com')
    Invoke-FixGit -Dir $work -GitArgs @('config', 'user.name', 'fixture')
    Invoke-FixGit -Dir $work -GitArgs @('config', 'core.autocrlf', 'false')
    Invoke-FixGit -Dir $work -GitArgs @('checkout', '-B', 'main')
    Write-Utf8File (Join-Path $work '.gitignore') ".pipeline-local/`n"
    Write-Utf8File (Join-Path $work 'PIPELINE_INSTALLATION.md') "- **Canonical commit:** ``186227505b35ed46a41fe8ba8b5a30c64c202a7f```n"
    foreach ($rel in @('scripts\Start-GitHubResidentDispatcherGuarded.ps1', 'scripts\Stop-GitHubResidentDispatcherGuarded.ps1', 'scripts\GitHubResidentDispatchCommon.ps1')) {
        Write-Utf8File (Join-Path $work $rel) "# fixture mechanism presence`n"
    }
    $stubLines = @(
        'param([string]$RepoRoot, [switch]$DryRun, [switch]$Apply, [switch]$Unregister)'
        'Write-Output ''TASK_EXECUTE=C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe'''
        'Write-Output (''TASK_ARGUMENTS=-File "{0}\scripts\Invoke-GitHubResidentDispatcherWatchdog.ps1" -RepoRoot "{0}"'' -f $RepoRoot)'
        'Write-Output (''TASK_WORKING_DIRECTORY={0}'' -f $RepoRoot)'
        'exit 0'
    )
    Write-Utf8File (Join-Path $work 'scripts\Register-GitHubResidentDispatcherWatchdogTask.ps1') (($stubLines -join "`n") + "`n")
    $holderJson = 'null'
    if (-not [string]::IsNullOrWhiteSpace($Holder)) { $holderJson = ('"' + $Holder + '"') }
    Write-Utf8File (Join-Path $work 'control\active-installation.json') ('{"holder": ' + $holderJson + ', "handover_to": null}' + "`n")
    Invoke-FixGit -Dir $work -GitArgs @('add', '-A')
    Invoke-FixGit -Dir $work -GitArgs @('commit', '-m', 'fixture')
    Invoke-FixGit -Dir $work -GitArgs @('push', '-u', 'origin', 'main')
    $clone = Get-PipelineSwitchNormalizedPath $work
    $ws = $clone
    if (-not [string]::IsNullOrWhiteSpace($Workspace)) { $ws = $Workspace }
    $wsJson = $ws.Replace('\', '\\')
    Write-Utf8File (Join-Path $work '.pipeline-local\repo-binding.json') ('{"repo":"' + $Repo + '","workspace":"' + $wsJson + '"}' + "`n")
    Write-Utf8File (Join-Path $work '.pipeline-local\installation.json') ('{"installation_id":"' + $Id + '","peer_installation_id":"' + $Peer + '"}' + "`n")
    return [pscustomobject]@{ Clone = $clone; Repo = $Repo; Id = $Id; Peer = $Peer }
}

function Reset-SwitchSeams {
    $script:PipelineSwitchTrace = New-Object System.Collections.Generic.List[string]
    $script:PipelineSwitchLiveOverride = @{}
    $script:PipelineSwitchGuardedHandler = $null
    $script:PipelineSwitchStatusHandler = $null
    $script:PipelineSwitchFixtureTask = $null
    $script:PipelineSwitchWatchdogDryRun = $true
    $script:WatchClone = ''
    $script:Calls = 0
}
$script:FixRoot = Join-Path $env:TEMP ('p041-switch-' + [guid]::NewGuid().ToString('n').Substring(0, 8))
New-Item -ItemType Directory -Force -Path $script:FixRoot | Out-Null
Write-Output ("FIXROOT=" + $script:FixRoot)

$home1 = Join-Path $script:FixRoot 'home-round'
$fx = New-SwitchFixture -Name 'round' -Repo 'example/Round' -Id 'inst-round' -Peer 'inst-peer'
$regScript = Join-Path $PSScriptRoot 'Register-PipelineInstallation.ps1'
$reg1 = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $regScript -RepoRoot $fx.Clone -SwitchHome $home1
$book = Read-PipelineSwitchRegistry -SwitchHome $home1
$reg1Text = (@($reg1) | ForEach-Object { "$_" }) -join "`n"
$one = @($book.Entries).Count -eq 1 -and (@($book.Entries)[0].repo -eq 'example/Round') -and (@($book.Entries)[0].installation_id -eq 'inst-round') -and ($reg1Text -match 'REGISTER_OK')
Write-Case 'VAL_SWITCH_REGISTRY_ROUNDTRIP_WRITE' ([bool]$one) $reg1Text
Write-Utf8File (Join-Path $fx.Clone '.pipeline-local\installation.json') "{`"installation_id`":`"inst-round`",`"peer_installation_id`":`"inst-peer-2`"}`n"
$reg2 = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $regScript -RepoRoot $fx.Clone -SwitchHome $home1
$book2 = Read-PipelineSwitchRegistry -SwitchHome $home1
$upsert = @($book2.Entries).Count -eq 1 -and (@($book2.Entries)[0].peer_installation_id -eq 'inst-peer-2')
Write-Case 'VAL_SWITCH_REGISTRY_ROUNDTRIP_UPSERT' ([bool]$upsert) ("count=" + @($book2.Entries).Count)
$bad = New-SwitchFixture -Name 'badbind' -Repo 'example/Bad' -Id 'inst-bad'
Remove-Item -LiteralPath (Join-Path $bad.Clone '.pipeline-local\repo-binding.json') -Force
$homeBad = Join-Path $script:FixRoot 'home-bad'
$regBad = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $regScript -RepoRoot $bad.Clone -SwitchHome $homeBad
$regBadText = (@($regBad) | ForEach-Object { "$_" }) -join "`n"
$refused = ($regBadText -match 'REGISTER_REFUSE reason=BINDING_MISSING') -and -not (Test-Path -LiteralPath (Join-Path $homeBad 'installations.json'))
Write-Case 'VAL_SWITCH_REGISTRY_ROUNDTRIP' ([bool]($one -and $upsert -and $refused)) $regBadText

$readyFx = New-SwitchFixture -Name 'ready' -Repo 'example/Ready' -Id 'inst-ready' -Peer 'inst-other'
$before = (& git -c safe.directory=* -C $readyFx.Clone status --porcelain 2>&1 | Out-String).Trim()
$ready = Test-PipelineSwitchReadiness -ClonePath $readyFx.Clone -RegistryRepo $readyFx.Repo
$after = (& git -c safe.directory=* -C $readyFx.Clone status --porcelain 2>&1 | Out-String).Trim()
Write-Case 'VAL_SWITCH_READINESS_OK' ([bool]($ready.Ready -and $ready.Reason -eq 'READY' -and $before -eq $after)) ("reason=" + $ready.Reason + " detail=" + $ready.Detail + " porcelain_changed=" + ($before -ne $after))
if ($before -ne $after) { Write-Output 'STOP readiness mutated the work tree'; exit 2 }

Invoke-FixGit -Dir $readyFx.Clone -GitArgs @('checkout', '-b', 'side')
$wrong = Test-PipelineSwitchReadiness -ClonePath $readyFx.Clone -RegistryRepo $readyFx.Repo
Write-Case 'VAL_SWITCH_READINESS_WRONG_BRANCH' ([bool](-not $wrong.Ready -and $wrong.Reason -eq 'WRONG_BRANCH' -and $wrong.Detail -match 'branch=side')) ("reason=" + $wrong.Reason + " detail=" + $wrong.Detail)
Invoke-FixGit -Dir $readyFx.Clone -GitArgs @('checkout', 'main')

Write-Utf8File (Join-Path $readyFx.Clone 'dirt.txt') "dirt`n"
$dirty = Test-PipelineSwitchReadiness -ClonePath $readyFx.Clone -RegistryRepo $readyFx.Repo
Write-Case 'VAL_SWITCH_READINESS_DIRTY' ([bool](-not $dirty.Ready -and $dirty.Reason -eq 'TREE_DIRTY')) ("reason=" + $dirty.Reason)
Remove-Item -LiteralPath (Join-Path $readyFx.Clone 'dirt.txt') -Force

$bindPath = Join-Path $readyFx.Clone '.pipeline-local\repo-binding.json'
$bindSaved = [System.IO.File]::ReadAllText($bindPath)
Write-Utf8File $bindPath "{`"repo`":`"example/Other`"}`n"
$mis = Test-PipelineSwitchReadiness -ClonePath $readyFx.Clone -RegistryRepo $readyFx.Repo
Write-Case 'VAL_SWITCH_READINESS_BINDING_MISMATCH' ([bool](-not $mis.Ready -and $mis.Reason -eq 'BINDING_REPO_MISMATCH')) ("reason=" + $mis.Reason)
[System.IO.File]::WriteAllText($bindPath, $bindSaved)

$script:GitHubResidentDispatchTrustOverride = $false
$noTrust = Test-PipelineSwitchReadiness -ClonePath $readyFx.Clone -RegistryRepo $readyFx.Repo
$script:GitHubResidentDispatchTrustOverride = $true
Write-Case 'VAL_SWITCH_READINESS_NO_TRUST' ([bool](-not $noTrust.Ready -and $noTrust.Reason -eq 'WORKSPACE_NOT_TRUSTED')) ("reason=" + $noTrust.Reason)

$idPath = Join-Path $readyFx.Clone '.pipeline-local\installation.json'
$idSaved = [System.IO.File]::ReadAllText($idPath)
Remove-Item -LiteralPath $idPath -Force
$noId = Test-PipelineSwitchReadiness -ClonePath $readyFx.Clone -RegistryRepo $readyFx.Repo
Write-Utf8File $idPath $idSaved
Write-Case 'VAL_SWITCH_READINESS_NO_IDENTITY' ([bool](-not $noId.Ready -and $noId.Reason -eq 'NO_IDENTITY')) ("reason=" + $noId.Reason)

$a = New-SwitchFixture -Name 'blocked-a' -Repo 'example/BlockA' -Id 'inst-a' -Peer 'inst-b'
$b = New-SwitchFixture -Name 'blocked-b' -Repo 'example/BlockB' -Id 'inst-b' -Peer 'inst-a' -Holder 'other-holder'
$homeB = Join-Path $script:FixRoot 'home-blocked'
Register-PipelineSwitchInstallation -RepoRoot $a.Clone -SwitchHome $homeB | Out-Null
Register-PipelineSwitchInstallation -RepoRoot $b.Clone -SwitchHome $homeB | Out-Null
Reset-SwitchSeams
$script:PipelineSwitchLiveOverride[(Get-PipelineSwitchNormalizedPath $a.Clone).ToLowerInvariant()] = $true
$script:PipelineSwitchLiveOverride[(Get-PipelineSwitchNormalizedPath $b.Clone).ToLowerInvariant()] = $false
$script:StopCalls = 0
$script:PipelineSwitchGuardedHandler = { param($Action, $Clone, $Override, $Force, $Handover) $script:StopCalls++; return [pscustomobject]@{ ExitCode = 0; Text = 'should-not-run'; Stopped = $true; ShutdownSet = $false; TimedOut = $false } }
$blocked = Invoke-PipelineSwitchMakeLive -SwitchHome $homeB -TargetClonePath $a.Clone
$blockedOk = ($blocked.Reason -eq 'SWITCH_BLOCKED_SEAT_HELD' -and $blocked.Detail -match 'repo=example/BlockB' -and $blocked.Detail -match 'holder=other-holder' -and $script:StopCalls -eq 0 -and (@($blocked.Trace) -notcontains 'stop'))
Write-Case 'VAL_SWITCH_BLOCKED_OTHER_SEAT' ([bool]$blockedOk) ("reason=" + $blocked.Reason + " detail=" + $blocked.Detail + " stops=" + $script:StopCalls)

$liveA = New-SwitchFixture -Name 'order-a' -Repo 'example/OrderA' -Id 'inst-oa' -Peer 'inst-ob'
$liveB = New-SwitchFixture -Name 'order-b' -Repo 'example/OrderB' -Id 'inst-ob' -Peer 'inst-oa'
$homeO = Join-Path $script:FixRoot 'home-order'
Register-PipelineSwitchInstallation -RepoRoot $liveA.Clone -SwitchHome $homeO | Out-Null
Register-PipelineSwitchInstallation -RepoRoot $liveB.Clone -SwitchHome $homeO | Out-Null
Reset-SwitchSeams
$script:PipelineSwitchLiveOverride[(Get-PipelineSwitchNormalizedPath $liveA.Clone).ToLowerInvariant()] = $true
$script:PipelineSwitchLiveOverride[(Get-PipelineSwitchNormalizedPath $liveB.Clone).ToLowerInvariant()] = $false
$script:PipelineSwitchGuardedHandler = {
    param($Action, $Clone, $Override, $Force, $Handover)
    if ($Action -eq 'stop') { return [pscustomobject]@{ ExitCode = 0; Text = 'GUARDED_STOP_RESULT=STOPPED'; Stopped = $true; ShutdownSet = $false; TimedOut = $false } }
    $seatPath = Join-Path $Clone 'control\active-installation.json'
    Write-Utf8File $seatPath "{`"holder`":`"inst-ob`",`"handover_to`":null}`n"
    Invoke-FixGit -Dir $Clone -GitArgs @('add', 'control/active-installation.json')
    Invoke-FixGit -Dir $Clone -GitArgs @('commit', '-m', 'seat')
    Invoke-FixGit -Dir $Clone -GitArgs @('push', 'origin', 'main')
    $script:WatchClone = $Clone
    return [pscustomobject]@{ ExitCode = 0; Text = 'GUARDED_START_RESULT=STARTED'; Stopped = $false; ShutdownSet = $false; TimedOut = $false }
}
$script:PipelineSwitchStatusHandler = {
    param($Clone)
    $watch = (Test-PipelineSwitchSamePath $Clone $script:WatchClone)
    $mode = $(if ($watch) { 'Watch' } else { 'none' })
    $alive = $(if ($watch) { 1 } else { 0 })
    return [pscustomobject]@{ ExitCode = 0; Line = ("DISPATCHER_STATUS alive={0} mode={1}" -f $alive, $mode); Alive = $alive; Mode = $mode; Watch = $watch }
}
$ordered = Invoke-PipelineSwitchMakeLive -SwitchHome $homeO -TargetClonePath $liveB.Clone
$names = @($ordered.Trace)
function Get-TraceIndex([string]$Step) { for ($i = 0; $i -lt $names.Count; $i++) { if ($names[$i] -eq $Step) { return $i } }; return -1 }
$iStop = Get-TraceIndex 'stop'; $iRe = Get-TraceIndex 'seat-reread'; $iWd = Get-TraceIndex 'watchdog'; $iStart = Get-TraceIndex 'start'
$orderOk = ($ordered.Reason -eq 'SWITCH_OK' -and $iStop -ge 0 -and $iRe -gt $iStop -and $iWd -gt $iRe -and $iStart -gt $iWd)
Write-Case 'VAL_SWITCH_ORDER' ([bool]$orderOk) ("reason=" + $ordered.Reason + " detail=" + $ordered.Detail + " trace=" + ($names -join ','))

$failA = New-SwitchFixture -Name 'stopfail-a' -Repo 'example/StopA' -Id 'inst-sa' -Peer 'inst-sb'
$failB = New-SwitchFixture -Name 'stopfail-b' -Repo 'example/StopB' -Id 'inst-sb' -Peer 'inst-sa'
$homeS = Join-Path $script:FixRoot 'home-stop'
Register-PipelineSwitchInstallation -RepoRoot $failA.Clone -SwitchHome $homeS | Out-Null
Register-PipelineSwitchInstallation -RepoRoot $failB.Clone -SwitchHome $homeS | Out-Null
Reset-SwitchSeams
$script:PipelineSwitchLiveOverride[(Get-PipelineSwitchNormalizedPath $failA.Clone).ToLowerInvariant()] = $true
$script:PipelineSwitchLiveOverride[(Get-PipelineSwitchNormalizedPath $failB.Clone).ToLowerInvariant()] = $false
$script:PipelineSwitchGuardedHandler = { param($Action, $Clone, $Override, $Force, $Handover) return [pscustomobject]@{ ExitCode = 1; Text = 'jobs still running'; Stopped = $false; ShutdownSet = $false; TimedOut = $false } }
$aborted = Invoke-PipelineSwitchMakeLive -SwitchHome $homeS -TargetClonePath $failB.Clone
$abortOk = ($aborted.Reason -eq 'SWITCH_ABORTED_STOP' -and (@($aborted.Trace) -contains 'stop') -and (@($aborted.Trace) -notcontains 'watchdog'))
Write-Case 'VAL_SWITCH_ORDER_STOP_FAILS' ([bool]$abortOk) ("reason=" + $aborted.Reason + " trace=" + ((@($aborted.Trace)) -join ','))

$already = New-SwitchFixture -Name 'already' -Repo 'example/Already' -Id 'inst-al' -Peer 'inst-x'
$homeA = Join-Path $script:FixRoot 'home-already'
Register-PipelineSwitchInstallation -RepoRoot $already.Clone -SwitchHome $homeA | Out-Null
Reset-SwitchSeams
$script:PipelineSwitchLiveOverride[(Get-PipelineSwitchNormalizedPath $already.Clone).ToLowerInvariant()] = $true
$script:PipelineSwitchGuardedHandler = { param($Action, $Clone, $Override, $Force, $Handover) $script:Calls++; return [pscustomobject]@{ ExitCode = 0; Text = 'ran'; Stopped = $true; ShutdownSet = $false; TimedOut = $false } }
$al = Invoke-PipelineSwitchMakeLive -SwitchHome $homeA -TargetClonePath $already.Clone
Write-Case 'VAL_SWITCH_ALREADY_LIVE' ([bool]($al.Reason -eq 'ALREADY_LIVE' -and $script:Calls -eq 0 -and (@($script:PipelineSwitchTrace) -notcontains 'stop') -and (@($script:PipelineSwitchTrace) -notcontains 'watchdog') -and (@($script:PipelineSwitchTrace) -notcontains 'start'))) ("reason=" + $al.Reason + " calls=" + $script:Calls + " trace=" + ((@($script:PipelineSwitchTrace)) -join ','))

$same1 = New-SwitchFixture -Name 'same-1' -Repo 'example/Same' -Id 'inst-s1' -Peer 'inst-s2'
$same2 = New-SwitchFixture -Name 'same-2' -Repo 'example/Same' -Id 'inst-s2' -Peer 'inst-s1'
$homeSame = Join-Path $script:FixRoot 'home-same'
Register-PipelineSwitchInstallation -RepoRoot $same1.Clone -SwitchHome $homeSame | Out-Null
Register-PipelineSwitchInstallation -RepoRoot $same2.Clone -SwitchHome $homeSame | Out-Null
Reset-SwitchSeams
$script:PipelineSwitchLiveOverride[(Get-PipelineSwitchNormalizedPath $same1.Clone).ToLowerInvariant()] = $false
$script:PipelineSwitchLiveOverride[(Get-PipelineSwitchNormalizedPath $same2.Clone).ToLowerInvariant()] = $false
$script:PipelineSwitchGuardedHandler = { param($Action, $Clone, $Override, $Force, $Handover) $script:Calls++; return [pscustomobject]@{ ExitCode = 0; Text = 'ran'; Stopped = $true; ShutdownSet = $false; TimedOut = $false } }
$same = Invoke-PipelineSwitchMakeLive -SwitchHome $homeSame -TargetClonePath $same2.Clone
Write-Case 'VAL_SWITCH_SAME_REPO' ([bool]($same.Reason -eq 'SWITCH_SAME_REPO' -and $same.Detail -match 'repo=example/Same' -and $script:Calls -eq 0)) ("reason=" + $same.Reason + " detail=" + $same.Detail + " calls=" + $script:Calls)

function Get-StateStamp([string]$Path) {
    $files = @(Get-ChildItem -LiteralPath $Path -Recurse -File -Force | Sort-Object FullName)
    $parts = New-Object System.Collections.Generic.List[string]
    foreach ($f in $files) {
        $hash = (Get-FileHash -LiteralPath $f.FullName -Algorithm SHA256).Hash
        [void]$parts.Add($f.FullName + '=' + $hash + ':' + $f.Length)
    }
    return ($parts -join '|')
}

function New-StateDir([string]$Name, [string]$Id, [string]$Holder, [bool]$Vacant) {
    $dir = Join-Path $script:FixRoot $Name
    New-Item -ItemType Directory -Force -Path $dir | Out-Null
    Write-Utf8File (Join-Path $dir '.pipeline-local\installation.json') ('{"installation_id":"' + $Id + '","peer_installation_id":"peer"}' + "`n")
    $holderJson = 'null'
    if (-not $Vacant) { $holderJson = ('"' + $Holder + '"') }
    Write-Utf8File (Join-Path $dir 'control\active-installation.json') ('{"holder": ' + $holderJson + ', "handover_to": null}' + "`n")
    return (Get-PipelineSwitchNormalizedPath $dir)
}

function Set-StateFacts([string]$Clone, [bool]$Watch, [bool]$WatchdogHere) {
    $script:PipelineSwitchWatchdogDryRun = $true
    $script:StateWatch = $Watch
    $script:PipelineSwitchStatusHandler = {
        param($ClonePath)
        $isWatch = [bool]$script:StateWatch
        $alive = $(if ($isWatch) { 1 } else { 0 })
        $mode = $(if ($isWatch) { 'Watch' } else { 'none' })
        return [pscustomobject]@{ ExitCode = 0; Line = ("DISPATCHER_STATUS alive={0} mode={1}" -f $alive, $mode); Alive = $alive; Mode = $mode; Watch = $isWatch }
    }
    if ($WatchdogHere) {
        $script:PipelineSwitchFixtureTask = [pscustomobject]@{ Present = $true; Execute = 'C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe'; Arguments = ('-RepoRoot "{0}"' -f $Clone); WorkingDirectory = $Clone }
    }
    else {
        $script:PipelineSwitchFixtureTask = [pscustomobject]@{ Present = $true; Execute = 'C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe'; Arguments = '-RepoRoot "C:\not-this-clone"'; WorkingDirectory = 'C:\not-this-clone' }
    }
}

$activeDir = New-StateDir -Name 'state-active' -Id 'inst-a' -Holder 'inst-a' -Vacant:$false
Set-StateFacts -Clone $activeDir -Watch $true -WatchdogHere $true
$before = Get-StateStamp $activeDir
$activeState = Get-PipelineSwitchRowState -ClonePath $activeDir
$after = Get-StateStamp $activeDir
Write-Case 'VAL_SWITCH_STATE_ACTIVE' ([bool]($activeState.State -eq 'ACTIVE' -and $before -eq $after)) ("state=" + $activeState.State + " dirty=" + ($before -ne $after))

$standbyDir = New-StateDir -Name 'state-standby' -Id 'inst-b' -Holder '' -Vacant:$true
Set-StateFacts -Clone $standbyDir -Watch $false -WatchdogHere $true
$before = Get-StateStamp $standbyDir
$standbyState = Get-PipelineSwitchRowState -ClonePath $standbyDir
$after = Get-StateStamp $standbyDir
Write-Case 'VAL_SWITCH_STATE_STANDBY' ([bool]($standbyState.State -eq 'STANDBY' -and $before -eq $after)) ("state=" + $standbyState.State + " dirty=" + ($before -ne $after))

$stoppedDir = New-StateDir -Name 'state-stopped' -Id 'inst-c' -Holder '' -Vacant:$true
Set-StateFacts -Clone $stoppedDir -Watch $false -WatchdogHere $false
$before = Get-StateStamp $stoppedDir
$stoppedState = Get-PipelineSwitchRowState -ClonePath $stoppedDir
$after = Get-StateStamp $stoppedDir
Write-Case 'VAL_SWITCH_STATE_STOPPED' ([bool]($stoppedState.State -eq 'STOPPED' -and $before -eq $after)) ("state=" + $stoppedState.State + " dirty=" + ($before -ne $after))

$attentionDir = New-StateDir -Name 'state-attention' -Id 'inst-d' -Holder 'inst-d' -Vacant:$false
Set-StateFacts -Clone $attentionDir -Watch $true -WatchdogHere $false
$before = Get-StateStamp $attentionDir
$attentionState = Get-PipelineSwitchRowState -ClonePath $attentionDir
$after = Get-StateStamp $attentionDir
$attentionOk = ($attentionState.State -eq 'ATTENTION' -and $attentionState.Detail -match 'watch=True' -and $attentionState.Detail -match 'watchdog=False' -and $before -eq $after)
Write-Case 'VAL_SWITCH_STATE_ATTENTION' ([bool]$attentionOk) ("state=" + $attentionState.State + " detail=" + $attentionState.Detail + " dirty=" + ($before -ne $after))

$wsBase = Join-Path $script:FixRoot 'workspaces'
$wsHome = Join-Path $wsBase 'switch'
$wsA = Join-Path $wsBase 'root-a'
$wsB = Join-Path $wsBase 'root-b'
$wsNest = Join-Path $wsA 'nested'
New-Item -ItemType Directory -Force -Path $wsHome, $wsA, $wsB, $wsNest | Out-Null
$wsKeep = Join-Path $wsA 'keep.txt'
Write-Utf8File $wsKeep "keep`r`n"
$wsTool = Join-Path $PSScriptRoot 'Register-PipelineWorkspace.ps1'
function Invoke-WsTool {
    param([string[]]$ToolArgs)
    $prevEa = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    $text = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $wsTool @ToolArgs 2>&1
    $code = $LASTEXITCODE
    $ErrorActionPreference = $prevEa
    return [pscustomobject]@{ Code = $code; Text = ((@($text) | ForEach-Object { "$_" }) -join "`n") }
}
$addA = Invoke-WsTool -ToolArgs @('-Name', 'houdini', '-Root', $wsA, '-ProtectedFiles', $wsKeep, '-SwitchHome', $wsHome)
$addB = Invoke-WsTool -ToolArgs @('-Name', 'scratch', '-Root', $wsB, '-SwitchHome', $wsHome)
$back = Read-PipelineSwitchWorkspaces -SwitchHome $wsHome
$names = New-Object System.Collections.Generic.List[string]
$rootAHit = $null
foreach ($row in $back.Entries) {
    [void]$names.Add([string]$row.Name)
    if ([string]$row.Name -eq 'houdini') { $rootAHit = $row }
}
$filesOk = $false
$fileShown = ''
if ($null -ne $rootAHit -and $null -ne $rootAHit.PSObject.Properties['ProtectedFiles']) {
    $keepFull = [System.IO.Path]::GetFullPath($wsKeep)
    $rawFiles = $rootAHit.ProtectedFiles
    $fileList = New-Object System.Collections.Generic.List[string]
    if ($rawFiles -is [string]) { [void]$fileList.Add($rawFiles) }
    elseif ($null -ne $rawFiles) { foreach ($file in $rawFiles) { [void]$fileList.Add([string]$file) } }
    $fileShown = ($fileList.ToArray() -join '|')
    foreach ($file in $fileList) {
        if ([System.IO.Path]::GetFullPath($file).Equals($keepFull, [System.StringComparison]::OrdinalIgnoreCase)) { $filesOk = $true }
    }
}
$roundOk = ($addA.Code -eq 0 -and $addA.Text -match 'WORKSPACE_REGISTER_OK name=houdini' -and $addB.Code -eq 0 -and $addB.Text -match 'WORKSPACE_REGISTER_OK name=scratch' -and $back.Ok -and (@($names) -contains 'houdini') -and (@($names) -contains 'scratch') -and $filesOk)
$drop = Invoke-WsTool -ToolArgs @('-Name', 'scratch', '-Remove', '-SwitchHome', $wsHome)
$afterDrop = Read-PipelineSwitchWorkspaces -SwitchHome $wsHome
$left = @(@($afterDrop.Entries) | ForEach-Object { [string]$_.Name })
$roundOk = $roundOk -and ($drop.Code -eq 0) -and ($drop.Text -match 'WORKSPACE_REMOVE_OK') -and $afterDrop.Ok -and (@($left) -contains 'houdini') -and -not (@($left) -contains 'scratch')
Write-Case 'VAL_SWITCH_WORKSPACE_ROUNDTRIP' ([bool]$roundOk) ($addA.Text + ' | ' + $addB.Text + ' | ' + $drop.Text + ' left=' + ($left -join ',') + ' files=' + $fileShown + ' filesOk=' + $filesOk)
$overlap = Invoke-WsTool -ToolArgs @('-Name', 'nested', '-Root', $wsNest, '-SwitchHome', $wsHome)
$overlapJson = (@(
        [ordered]@{ name = 'houdini'; root = $wsA; protected_files = @() },
        [ordered]@{ name = 'nested'; root = $wsNest; protected_files = @() }
    ) | ConvertTo-Json -Depth 4)
Write-Utf8File (Join-Path $wsHome 'workspaces.json') ($overlapJson + "`n")
$overlapRead = Read-PipelineSwitchWorkspaces -SwitchHome $wsHome
$overlapOk = ($overlap.Code -eq 1 -and $overlap.Text -match 'WORKSPACE_REGISTER_REFUSE reason=EXTERNAL_WORKSPACE_INVALID' -and -not $overlapRead.Ok -and [string]$overlapRead.Reason -eq 'EXTERNAL_WORKSPACE_INVALID')
Write-Case 'VAL_SWITCH_WORKSPACE_OVERLAP' ([bool]$overlapOk) ($overlap.Text + ' read=' + [string]$overlapRead.Reason)
$cloneHome = Join-Path $wsBase 'clone-switch'
New-Item -ItemType Directory -Force -Path $cloneHome | Out-Null
$cloneJson = (@(
        [ordered]@{ clone_path = $wsB; repo = 'fixture/one'; installation_id = 'a'; peer_installation_id = 'b' }
    ) | ConvertTo-Json -Depth 4)
if (-not $cloneJson.Trim().StartsWith('[')) { $cloneJson = '[' + $cloneJson.Trim() + ']' }
Write-Utf8File (Join-Path $cloneHome 'installations.json') ($cloneJson + "`n")
$cloneAdd = Invoke-WsTool -ToolArgs @('-Name', 'scratch', '-Root', $wsB, '-SwitchHome', $cloneHome)
$cloneOk = ($cloneAdd.Code -eq 1 -and $cloneAdd.Text -match 'WORKSPACE_REGISTER_REFUSE reason=EXTERNAL_WORKSPACE_INVALID')
Write-Case 'VAL_SWITCH_WORKSPACE_CLONE_OVERLAP' ([bool]$cloneOk) $cloneAdd.Text

$faceScript = Join-Path $PSScriptRoot 'Show-PipelineSwitch.ps1'
$faceOut = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $faceScript -SelfTest
$faceText = (@($faceOut) | ForEach-Object { "$_" }) -join "`n"
Write-Output $faceText
$faceNames = @('VAL_SWITCH_FACE_ONE=PASS', 'VAL_SWITCH_FACE_REMOVED=PASS', 'VAL_SWITCH_FACE_DETAILS=PASS', 'VAL_SWITCH_FACE_SIZE=PASS', 'VAL_SWITCH_FACE_REFRESH=PASS', 'VAL_SWITCH_FACE_TWO=PASS')
$faceNamed = $true
foreach ($faceName in $faceNames) {
    if ($faceText -notmatch [regex]::Escape($faceName)) { $faceNamed = $false }
}
$compact = $faceText -match 'simple=430x'
$dot = $faceText -match 'dot=SeaGreen'
$result = $faceText -match 'PIPELINE_SWITCH_FACE_SELFTEST_RESULT fail=0'
Write-Case 'VAL_SWITCH_FACE_SELFTEST' ([bool]($result -and $faceNamed -and $compact -and $dot)) $faceText

Write-Output ("VAL_SWITCH_RESULT fail=" + $script:FailCount)
if ($script:FailCount -ne 0) { exit 1 }
exit 0