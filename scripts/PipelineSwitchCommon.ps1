# DISPATCH-041 per-PC switch core. Dot-source only. Readiness checks do not write.
Set-StrictMode -Version Latest

$script:PipelineSwitchTaskName = 'HoudiniUEVRPipeline-GitHubResidentDispatcherWatchdog'
$script:PipelineSwitchWatchdogDryRun = $false
$script:PipelineSwitchTrace = $null
$script:PipelineSwitchLiveOverride = $null
$script:PipelineSwitchGuardedHandler = $null
$script:PipelineSwitchStatusHandler = $null
$script:PipelineSwitchFixtureTask = $null
$script:PipelineSwitchSkipSeatFetch = $false
if (-not (Get-Command Test-GitHubResidentDispatchWorkspaceTrust -ErrorAction SilentlyContinue)) {
    . (Join-Path $PSScriptRoot 'GitHubResidentDispatchCommon.ps1')
}

function Get-PipelineSwitchNormalizedPath {
    param([Parameter(Mandatory = $true)][string]$Path)
    try { return ([System.IO.Path]::GetFullPath($Path)).TrimEnd('\', '/') }
    catch { return $Path.Trim().TrimEnd('\', '/') }
}

function Test-PipelineSwitchSamePath {
    param([string]$Left, [string]$Right)
    if ([string]::IsNullOrWhiteSpace($Left) -or [string]::IsNullOrWhiteSpace($Right)) { return $false }
    return ((Get-PipelineSwitchNormalizedPath $Left) -ieq (Get-PipelineSwitchNormalizedPath $Right))
}

function Get-PipelineSwitchHome {
    param([string]$SwitchHome = '')
    if (-not [string]::IsNullOrWhiteSpace($SwitchHome)) { return (Get-PipelineSwitchNormalizedPath $SwitchHome) }
    return (Get-PipelineSwitchNormalizedPath (Join-Path ([Environment]::GetFolderPath('MyDocuments')) 'PipelineSwitch'))
}

function Get-PipelineSwitchRegistryPath {
    param([string]$SwitchHome = '')
    return (Join-Path (Get-PipelineSwitchHome -SwitchHome $SwitchHome) 'installations.json')
}

function Read-PipelineSwitchRegistry {
    param([string]$SwitchHome = '')
    $path = Get-PipelineSwitchRegistryPath -SwitchHome $SwitchHome
    if (-not (Test-Path -LiteralPath $path)) {
        return [pscustomobject]@{ Ok = $true; Path = $path; Entries = @() }
    }
    try {
        $raw = [System.IO.File]::ReadAllText($path)
        if ([string]::IsNullOrWhiteSpace($raw)) {
            return [pscustomobject]@{ Ok = $true; Path = $path; Entries = @() }
        }
        $obj = $raw | ConvertFrom-Json
        $items = @()
        if ($null -ne $obj) { $items = @($obj) }
        return [pscustomobject]@{ Ok = $true; Path = $path; Entries = $items }
    }
    catch {
        return [pscustomobject]@{ Ok = $false; Path = $path; Entries = @(); Reason = 'REGISTRY_UNREADABLE' }
    }
}

function Save-PipelineSwitchRegistry {
    param([string]$SwitchHome = '', [Parameter(Mandatory = $true)]$Entries)
    $switchDir = Get-PipelineSwitchHome -SwitchHome $SwitchHome
    if (-not (Test-Path -LiteralPath $switchDir)) { New-Item -ItemType Directory -Force -Path $switchDir | Out-Null }
    $path = Join-Path $switchDir 'installations.json'
    $list = @($Entries)
    $json = ($list | ConvertTo-Json -Depth 6)
    if ([string]::IsNullOrWhiteSpace($json)) { $json = '[]' }
    if ($list.Count -le 1) { $json = '[' + $json.Trim() + ']' }
    $utf8 = New-Object System.Text.UTF8Encoding $false
    [System.IO.File]::WriteAllText($path, ($json + "`n"), $utf8)
    return $path
}

function Get-PipelineSwitchWorkspacesPath {
    param([string]$SwitchHome = '')
    return (Join-Path (Get-PipelineSwitchHome -SwitchHome $SwitchHome) 'workspaces.json')
}

function Test-PipelineSwitchPathContains {
    param([string]$Parent, [string]$Child)
    if ([string]::IsNullOrWhiteSpace($Parent) -or [string]::IsNullOrWhiteSpace($Child)) { return $false }
    $parentFull = Get-PipelineSwitchNormalizedPath $Parent
    $childFull = Get-PipelineSwitchNormalizedPath $Child
    if ([string]::IsNullOrWhiteSpace($parentFull) -or [string]::IsNullOrWhiteSpace($childFull)) { return $false }
    $prefix = $parentFull.TrimEnd('\') + '\'
    return $childFull.StartsWith($prefix, [System.StringComparison]::OrdinalIgnoreCase)
}

function Test-PipelineSwitchPathsOverlap {
    param([string]$Left, [string]$Right)
    if ([string]::IsNullOrWhiteSpace($Left) -or [string]::IsNullOrWhiteSpace($Right)) { return $false }
    $a = (Get-PipelineSwitchNormalizedPath $Left).TrimEnd('\')
    $b = (Get-PipelineSwitchNormalizedPath $Right).TrimEnd('\')
    if ([string]::IsNullOrWhiteSpace($a) -or [string]::IsNullOrWhiteSpace($b)) { return $false }
    if ($a.Equals($b, [System.StringComparison]::OrdinalIgnoreCase)) { return $true }
    return ((Test-PipelineSwitchPathContains -Parent $a -Child $b) -or (Test-PipelineSwitchPathContains -Parent $b -Child $a))
}

function Get-PipelineSwitchWorkspaceValueList($Raw) {
    $list = New-Object System.Collections.Generic.List[string]
    if ($null -eq $Raw) { return @() }
    if ($Raw -is [string]) {
        $s = ([string]$Raw).Trim()
        if (-not [string]::IsNullOrWhiteSpace($s)) { [void]$list.Add($s) }
        return @($list.ToArray())
    }
    foreach ($item in @($Raw)) {
        if ($null -eq $item) { continue }
        $s = ([string]$item).Trim()
        if (-not [string]::IsNullOrWhiteSpace($s)) { [void]$list.Add($s) }
    }
    return @($list.ToArray())
}

function Test-PipelineSwitchWorkspaceEntries {
    <# DISPATCH-077. Any failure invalidates the whole registry. #>
    param($Entries, [string]$SwitchHome = '', [switch]$AllowMissingProtected)
    $normalized = New-Object System.Collections.Generic.List[object]
    $names = @{}
    $roots = New-Object System.Collections.Generic.List[string]
    $rowList = New-Object System.Collections.Generic.List[object]
    if ($null -eq $Entries) { }
    elseif (($Entries -is [System.Collections.IList]) -and -not ($Entries -is [string])) {
        foreach ($row in $Entries) { if ($null -ne $row) { [void]$rowList.Add($row) } }
    }
    else { [void]$rowList.Add($Entries) }
    foreach ($row in $rowList) {
        $rawMap = @{}
        if ($row -is [hashtable]) {
            foreach ($k in @($row.Keys)) { $rawMap[[string]$k] = $row[$k] }
        }
        elseif ($null -ne $row) {
            foreach ($p in @($row.PSObject.Properties)) { $rawMap[$p.Name] = $p.Value }
        }
        $map = @{}
        foreach ($k in @($rawMap.Keys)) { $map[[string]$k.ToLowerInvariant()] = $rawMap[$k] }
        if (-not $map.ContainsKey('protected_files') -and $map.ContainsKey('protectedfiles')) {
            $map['protected_files'] = $map['protectedfiles']
        }
        if ($null -eq $map -or -not $map.ContainsKey('name') -or -not $map.ContainsKey('root')) {
            return [pscustomobject]@{ Ok = $false; Reason = 'EXTERNAL_WORKSPACE_INVALID'; Entries = @() }
        }
        $name = ([string]$map['name']).Trim()
        if ($name -notmatch '^[a-z0-9][a-z0-9-]*$') {
            return [pscustomobject]@{ Ok = $false; Reason = 'EXTERNAL_WORKSPACE_INVALID'; Entries = @() }
        }
        $nameKey = $name.ToLowerInvariant()
        if ($names.ContainsKey($nameKey)) {
            return [pscustomobject]@{ Ok = $false; Reason = 'EXTERNAL_WORKSPACE_INVALID'; Entries = @() }
        }
        $names[$nameKey] = $true
        $rootText = [string]$map['root']
        if ([string]::IsNullOrWhiteSpace($rootText) -or -not [System.IO.Path]::IsPathRooted($rootText)) {
            return [pscustomobject]@{ Ok = $false; Reason = 'EXTERNAL_WORKSPACE_INVALID'; Entries = @() }
        }
        $rootFull = ''
        try { $rootFull = Get-PipelineSwitchNormalizedPath $rootText } catch { $rootFull = '' }
        if ([string]::IsNullOrWhiteSpace($rootFull) -or -not (Test-Path -LiteralPath $rootFull -PathType Container)) {
            return [pscustomobject]@{ Ok = $false; Reason = 'EXTERNAL_WORKSPACE_INVALID'; Entries = @() }
        }
        foreach ($prior in @($roots)) {
            if (Test-PipelineSwitchPathsOverlap -Left $prior -Right $rootFull) {
                return [pscustomobject]@{ Ok = $false; Reason = 'EXTERNAL_WORKSPACE_INVALID'; Entries = @() }
            }
        }
        $protectedRaw = $null
        if ($map.ContainsKey('protected_files')) { $protectedRaw = $map['protected_files'] }
        $protected = New-Object System.Collections.Generic.List[string]
        $seen = @{}
        foreach ($item in @(Get-PipelineSwitchWorkspaceValueList $protectedRaw)) {
            if (-not [System.IO.Path]::IsPathRooted($item)) {
                return [pscustomobject]@{ Ok = $false; Reason = 'EXTERNAL_WORKSPACE_INVALID'; Entries = @() }
            }
            $full = ''
            try { $full = [System.IO.Path]::GetFullPath($item) } catch { $full = '' }
            if ([string]::IsNullOrWhiteSpace($full)) {
                return [pscustomobject]@{ Ok = $false; Reason = 'EXTERNAL_WORKSPACE_INVALID'; Entries = @() }
            }
            $exists = Test-Path -LiteralPath $full -PathType Leaf
            if (-not $exists -and -not $AllowMissingProtected) {
                return [pscustomobject]@{ Ok = $false; Reason = 'EXTERNAL_WORKSPACE_INVALID'; Entries = @() }
            }
            if (-not $exists -and (Test-Path -LiteralPath $full -PathType Container)) {
                return [pscustomobject]@{ Ok = $false; Reason = 'EXTERNAL_WORKSPACE_INVALID'; Entries = @() }
            }
            if (-not (Test-PipelineSwitchPathContains -Parent $rootFull -Child $full)) {
                return [pscustomobject]@{ Ok = $false; Reason = 'EXTERNAL_WORKSPACE_INVALID'; Entries = @() }
            }
            $key = $full.ToLowerInvariant()
            if ($seen.ContainsKey($key)) { continue }
            $seen[$key] = $true
            [void]$protected.Add($full)
        }
        [void]$roots.Add($rootFull)
        [void]$normalized.Add([pscustomobject]@{
                Name = $name; Root = $rootFull; ProtectedFiles = [string[]]@($protected.ToArray())
            })
    }
    $reg = Read-PipelineSwitchRegistry -SwitchHome $SwitchHome
    if (-not $reg.Ok) {
        return [pscustomobject]@{ Ok = $false; Reason = 'EXTERNAL_WORKSPACE_INVALID'; Entries = @() }
    }
    foreach ($row in @($reg.Entries)) {
        $clone = ''
        if ($null -ne $row -and $null -ne $row.PSObject.Properties['clone_path']) { $clone = [string]$row.clone_path }
        if ([string]::IsNullOrWhiteSpace($clone)) { continue }
        foreach ($rootFull in @($roots)) {
            if (Test-PipelineSwitchPathsOverlap -Left $clone -Right $rootFull) {
                return [pscustomobject]@{ Ok = $false; Reason = 'EXTERNAL_WORKSPACE_INVALID'; Entries = @() }
            }
        }
    }
    return [pscustomobject]@{ Ok = $true; Reason = ''; Entries = @($normalized.ToArray()) }
}

function Read-PipelineSwitchWorkspaces {
    param([string]$SwitchHome = '', [switch]$AllowMissingProtected)
    $path = Get-PipelineSwitchWorkspacesPath -SwitchHome $SwitchHome
    if (-not (Test-Path -LiteralPath $path)) {
        return [pscustomobject]@{ Ok = $true; Reason = ''; Entries = @(); Path = $path; Absent = $true }
    }
    $raw = ''
    try { $raw = [System.IO.File]::ReadAllText($path) } catch {
        return [pscustomobject]@{ Ok = $false; Reason = 'EXTERNAL_WORKSPACE_INVALID'; Entries = @(); Path = $path; Absent = $false }
    }
    if ([string]::IsNullOrWhiteSpace($raw)) {
        return [pscustomobject]@{ Ok = $false; Reason = 'EXTERNAL_WORKSPACE_INVALID'; Entries = @(); Path = $path; Absent = $false }
    }
    $obj = $null
    try { $obj = $raw | ConvertFrom-Json } catch {
        return [pscustomobject]@{ Ok = $false; Reason = 'EXTERNAL_WORKSPACE_INVALID'; Entries = @(); Path = $path; Absent = $false }
    }
    if ($null -ne $obj -and $obj -isnot [System.Array]) {
        return [pscustomobject]@{ Ok = $false; Reason = 'EXTERNAL_WORKSPACE_INVALID'; Entries = @(); Path = $path; Absent = $false }
    }
    $rows = @()
    if ($null -ne $obj) { $rows = @($obj) }
    $checked = Test-PipelineSwitchWorkspaceEntries -Entries $rows -SwitchHome $SwitchHome -AllowMissingProtected:$AllowMissingProtected
    return [pscustomobject]@{
        Ok = [bool]$checked.Ok; Reason = [string]$checked.Reason; Entries = @($checked.Entries)
        Path = $path; Absent = $false
    }
}

function Save-PipelineSwitchWorkspaces {
    param([string]$SwitchHome = '', [Parameter(Mandatory = $true)]$Entries)
    $switchDir = Get-PipelineSwitchHome -SwitchHome $SwitchHome
    if (-not (Test-Path -LiteralPath $switchDir)) { New-Item -ItemType Directory -Force -Path $switchDir | Out-Null }
    $path = Get-PipelineSwitchWorkspacesPath -SwitchHome $SwitchHome
    $list = New-Object System.Collections.Generic.List[object]
    foreach ($row in @($Entries)) {
        [void]$list.Add([ordered]@{
                name = [string]$row.Name
                root = [string]$row.Root
                protected_files = @($row.ProtectedFiles)
            })
    }
    if ($list.Count -eq 0) {
        $json = '[]'
    }
    else {
        $json = ($list.ToArray() | ConvertTo-Json -Depth 6)
        if ([string]::IsNullOrWhiteSpace($json) -or $json.Trim() -eq 'null') { $json = '[]' }
        if ($list.Count -eq 1) { $json = '[' + $json.Trim() + ']' }
    }
    $utf8 = New-Object System.Text.UTF8Encoding $false
    [System.IO.File]::WriteAllText($path, ($json + "`n"), $utf8)
    return $path
}

function Read-PipelineSwitchBinding {
    param([Parameter(Mandatory = $true)][string]$ClonePath)
    $path = Join-Path $ClonePath '.pipeline-local\repo-binding.json'
    if (-not (Test-Path -LiteralPath $path)) {
        return [pscustomobject]@{ Ok = $false; Reason = 'BINDING_MISSING'; Repo = ''; Path = $path }
    }
    try { $obj = [System.IO.File]::ReadAllText($path) | ConvertFrom-Json }
    catch { return [pscustomobject]@{ Ok = $false; Reason = 'BINDING_UNREADABLE'; Repo = ''; Path = $path } }
    $repo = ''
    if ($null -ne $obj.PSObject.Properties['repo']) { $repo = [string]$obj.repo }
    if ([string]::IsNullOrWhiteSpace($repo)) {
        return [pscustomobject]@{ Ok = $false; Reason = 'BINDING_REPO_EMPTY'; Repo = ''; Path = $path }
    }
    return [pscustomobject]@{ Ok = $true; Reason = ''; Repo = $repo.Trim(); Path = $path }
}

function Read-PipelineSwitchIdentity {
    param([Parameter(Mandatory = $true)][string]$ClonePath)
    $path = Join-Path $ClonePath '.pipeline-local\installation.json'
    if (-not (Test-Path -LiteralPath $path)) {
        return [pscustomobject]@{ Ok = $false; Reason = 'NO_IDENTITY'; InstallationId = ''; PeerInstallationId = ''; Path = $path }
    }
    try { $obj = [System.IO.File]::ReadAllText($path) | ConvertFrom-Json }
    catch { return [pscustomobject]@{ Ok = $false; Reason = 'NO_IDENTITY'; InstallationId = ''; PeerInstallationId = ''; Path = $path } }
    $id = ''; $peer = ''
    if ($null -ne $obj.PSObject.Properties['installation_id']) { $id = [string]$obj.installation_id }
    if ($null -ne $obj.PSObject.Properties['peer_installation_id']) { $peer = [string]$obj.peer_installation_id }
    if ([string]::IsNullOrWhiteSpace($id)) {
        return [pscustomobject]@{ Ok = $false; Reason = 'NO_IDENTITY'; InstallationId = ''; PeerInstallationId = $peer; Path = $path }
    }
    $peerOut = ''
    if (-not [string]::IsNullOrWhiteSpace($peer)) { $peerOut = $peer.Trim() }
    return [pscustomobject]@{ Ok = $true; Reason = ''; InstallationId = $id.Trim(); PeerInstallationId = $peerOut; Path = $path }
}

function Test-PipelineSwitchMechanismPresent {
    param([Parameter(Mandatory = $true)][string]$ClonePath)
    foreach ($rel in @(
            'scripts\Start-GitHubResidentDispatcherGuarded.ps1',
            'scripts\Stop-GitHubResidentDispatcherGuarded.ps1',
            'scripts\GitHubResidentDispatchCommon.ps1')) {
        if (-not (Test-Path -LiteralPath (Join-Path $ClonePath $rel))) {
            return [pscustomobject]@{ Ok = $false; Reason = 'MECHANISM_MISSING'; Missing = $rel }
        }
    }
    return [pscustomobject]@{ Ok = $true; Reason = ''; Missing = '' }
}

function Register-PipelineSwitchInstallation {
    param([Parameter(Mandatory = $true)][string]$RepoRoot, [string]$SwitchHome = '')
    if (-not (Test-Path -LiteralPath $RepoRoot)) { return [pscustomobject]@{ Ok = $false; Reason = 'CLONE_MISSING' } }
    $clone = Get-PipelineSwitchNormalizedPath $RepoRoot
    $bind = Read-PipelineSwitchBinding -ClonePath $clone
    if (-not $bind.Ok) { return [pscustomobject]@{ Ok = $false; Reason = [string]$bind.Reason } }
    $ident = Read-PipelineSwitchIdentity -ClonePath $clone
    if (-not $ident.Ok) { return [pscustomobject]@{ Ok = $false; Reason = [string]$ident.Reason } }
    $mech = Test-PipelineSwitchMechanismPresent -ClonePath $clone
    if (-not $mech.Ok) { return [pscustomobject]@{ Ok = $false; Reason = [string]$mech.Reason } }
    $reg = Read-PipelineSwitchRegistry -SwitchHome $SwitchHome
    if (-not $reg.Ok) { return [pscustomobject]@{ Ok = $false; Reason = [string]$reg.Reason } }
    $entry = [pscustomobject]@{
        clone_path           = $clone
        repo                 = [string]$bind.Repo
        installation_id      = [string]$ident.InstallationId
        peer_installation_id = [string]$ident.PeerInstallationId
        registered_at        = (Get-Date).ToUniversalTime().ToString('o')
    }
    $kept = New-Object System.Collections.Generic.List[object]
    $replaced = $false
    foreach ($row in @($reg.Entries)) {
        $rowPath = ''
        if ($null -ne $row -and $null -ne $row.PSObject.Properties['clone_path']) { $rowPath = [string]$row.clone_path }
        if (Test-PipelineSwitchSamePath $rowPath $clone) {
            if (-not $replaced) { [void]$kept.Add($entry); $replaced = $true }
        }
        else { [void]$kept.Add($row) }
    }
    if (-not $replaced) { [void]$kept.Add($entry) }
    [void](Save-PipelineSwitchRegistry -SwitchHome $SwitchHome -Entries @($kept.ToArray()))
    return [pscustomobject]@{ Ok = $true; Reason = 'REGISTER_OK'; Clone = $clone; Repo = [string]$bind.Repo; InstallationId = [string]$ident.InstallationId }
}
function Get-PipelineSwitchCanonicalRef {
    param([Parameter(Mandatory = $true)][string]$ClonePath)
    $path = Join-Path $ClonePath 'PIPELINE_INSTALLATION.md'
    if (-not (Test-Path -LiteralPath $path)) { return '' }
    try {
        $raw = [System.IO.File]::ReadAllText($path)
        if ($raw -match '(?m)^\s*-\s*\*\*Canonical commit:\*\*\s*`?([0-9a-fA-F]{40})`?\s*$') {
            return ([string]$Matches[1]).ToLowerInvariant()
        }
    }
    catch { }
    return ''
}

function Initialize-PipelineSwitchTrustProbe {
    if (Get-Command Test-GitHubResidentDispatchWorkspaceTrust -ErrorAction SilentlyContinue) { return }
    throw 'TRUST_PROBE_MISSING'
}

function Test-PipelineSwitchAgentReachable {
    $candidates = @(
        (Join-Path $env:LOCALAPPDATA 'cursor-agent\agent.cmd'),
        (Join-Path $env:LOCALAPPDATA 'cursor-agent\agent.ps1'),
        (Join-Path $env:LOCALAPPDATA 'cursor-agent\agent.exe'),
        (Join-Path $env:USERPROFILE '.local\bin\agent.exe'),
        (Join-Path $env:USERPROFILE '.local\bin\agent.cmd')
    )
    foreach ($p in $candidates) {
        if (-not [string]::IsNullOrWhiteSpace($p) -and (Test-Path -LiteralPath $p)) {
            return [pscustomobject]@{ Ok = $true; Path = $p }
        }
    }
    $cmd = Get-Command 'agent' -ErrorAction SilentlyContinue
    if ($cmd -and -not [string]::IsNullOrWhiteSpace([string]$cmd.Source) -and (Test-Path -LiteralPath ([string]$cmd.Source))) {
        return [pscustomobject]@{ Ok = $true; Path = [string]$cmd.Source }
    }
    return [pscustomobject]@{ Ok = $false; Path = '' }
}

function Test-PipelineSwitchReadiness {
    param([Parameter(Mandatory = $true)][string]$ClonePath, [string]$RegistryRepo = '')
    if (-not (Test-Path -LiteralPath $ClonePath)) {
        return [pscustomobject]@{ Ready = $false; Reason = 'CLONE_MISSING'; Detail = '' }
    }
    $clone = Get-PipelineSwitchNormalizedPath $ClonePath
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    $branchOut = & git -c safe.directory=* -C $clone rev-parse --abbrev-ref HEAD 2>&1
    $branchCode = $LASTEXITCODE
    $ErrorActionPreference = $prev
    $branch = ((@($branchOut) | ForEach-Object { "$_" }) -join "`n").Trim()
    if ($branchCode -ne 0 -or [string]::IsNullOrWhiteSpace($branch) -or $branch -cne 'main') {
        return [pscustomobject]@{ Ready = $false; Reason = 'WRONG_BRANCH'; Detail = ("branch={0}" -f $branch) }
    }
    $ErrorActionPreference = 'Continue'
    $porOut = & git -c safe.directory=* -C $clone status --porcelain 2>&1
    $porCode = $LASTEXITCODE
    $ErrorActionPreference = $prev
    $por = ((@($porOut) | ForEach-Object { "$_" }) -join "`n").Trim()
    if ($porCode -ne 0 -or -not [string]::IsNullOrWhiteSpace($por)) {
        return [pscustomobject]@{ Ready = $false; Reason = 'TREE_DIRTY'; Detail = $por }
    }
    $bind = Read-PipelineSwitchBinding -ClonePath $clone
    if (-not $bind.Ok) {
        $reason = [string]$bind.Reason
        if ($reason -eq 'BINDING_REPO_EMPTY') { $reason = 'BINDING_REPO_MISMATCH' }
        return [pscustomobject]@{ Ready = $false; Reason = $reason; Detail = '' }
    }
    if (-not [string]::IsNullOrWhiteSpace($RegistryRepo) -and ([string]$bind.Repo -cne [string]$RegistryRepo)) {
        return [pscustomobject]@{ Ready = $false; Reason = 'BINDING_REPO_MISMATCH'; Detail = ("binding={0} registry={1}" -f $bind.Repo, $RegistryRepo) }
    }
    $mech = Test-PipelineSwitchMechanismPresent -ClonePath $clone
    if (-not $mech.Ok) { return [pscustomobject]@{ Ready = $false; Reason = 'MECHANISM_MISSING'; Detail = [string]$mech.Missing } }
    if ([string]::IsNullOrWhiteSpace((Get-PipelineSwitchCanonicalRef -ClonePath $clone))) {
        return [pscustomobject]@{ Ready = $false; Reason = 'INSTALL_RECORD_UNREADABLE'; Detail = '' }
    }
    Initialize-PipelineSwitchTrustProbe
    $trust = Test-GitHubResidentDispatchWorkspaceTrust -RepoRoot $clone
    if (-not [bool]$trust.Ok) {
        return [pscustomobject]@{ Ready = $false; Reason = 'WORKSPACE_NOT_TRUSTED'; Detail = [string]$trust.Reason }
    }
    $ident = Read-PipelineSwitchIdentity -ClonePath $clone
    if (-not $ident.Ok) { return [pscustomobject]@{ Ready = $false; Reason = 'NO_IDENTITY'; Detail = '' } }
    $agent = Test-PipelineSwitchAgentReachable
    if (-not $agent.Ok) { return [pscustomobject]@{ Ready = $false; Reason = 'AGENT_UNREACHABLE'; Detail = '' } }
    return [pscustomobject]@{ Ready = $true; Reason = 'READY'; Detail = '' }
}

function Add-PipelineSwitchTrace([string]$Step) {
    if ($null -eq $script:PipelineSwitchTrace) { return }
    [void]$script:PipelineSwitchTrace.Add($Step)
}

function Read-PipelineSwitchSeatFromOrigin {
    param([Parameter(Mandatory = $true)][string]$ClonePath)
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    if (-not $script:PipelineSwitchSkipSeatFetch) {
        $null = & git -c safe.directory=* -C $ClonePath fetch origin --prune 2>&1
        if ($LASTEXITCODE -ne 0) {
            $ErrorActionPreference = $prev
            return [pscustomobject]@{ Ok = $false; Reason = 'SEAT_FETCH_FAILED'; Holder = $null; HandoverTo = $null }
        }
    }
    $show = & git -c safe.directory=* -C $ClonePath show 'origin/main:control/active-installation.json' 2>&1
    $code = $LASTEXITCODE
    $ErrorActionPreference = $prev
    $text = ((@($show) | ForEach-Object { "$_" }) -join "`n").Trim()
    if ($code -ne 0) { return [pscustomobject]@{ Ok = $false; Reason = 'SEAT_SHOW_FAILED'; Holder = $null; HandoverTo = $null; Raw = $text } }
    try { $obj = $text | ConvertFrom-Json }
    catch { return [pscustomobject]@{ Ok = $false; Reason = 'SEAT_MALFORMED'; Holder = $null; HandoverTo = $null; Raw = $text } }
    $holder = $null; $handover = $null
    if ($null -ne $obj.PSObject.Properties['holder'] -and $null -ne $obj.holder -and -not [string]::IsNullOrWhiteSpace([string]$obj.holder)) { $holder = [string]$obj.holder }
    if ($null -ne $obj.PSObject.Properties['handover_to'] -and $null -ne $obj.handover_to -and -not [string]::IsNullOrWhiteSpace([string]$obj.handover_to)) { $handover = [string]$obj.handover_to }
    return [pscustomobject]@{ Ok = $true; Reason = ''; Holder = $holder; HandoverTo = $handover; Raw = $text }
}

function Get-PipelineSwitchEntryRepo($Entry) {
    if ($null -eq $Entry -or $null -eq $Entry.PSObject.Properties['repo']) { return '' }
    return [string]$Entry.repo
}
function Get-PipelineSwitchEntryClone($Entry) {
    if ($null -eq $Entry -or $null -eq $Entry.PSObject.Properties['clone_path']) { return '' }
    return [string]$Entry.clone_path
}
function Get-PipelineSwitchEntryId($Entry) {
    if ($null -eq $Entry -or $null -eq $Entry.PSObject.Properties['installation_id']) { return '' }
    return [string]$Entry.installation_id
}

function Invoke-PipelineSwitchStatus {
    param([Parameter(Mandatory = $true)][string]$ClonePath)
    if ($null -ne $script:PipelineSwitchStatusHandler) { return (& $script:PipelineSwitchStatusHandler $ClonePath) }
    $ps1 = Join-Path $ClonePath 'scripts\Get-GitHubResidentDispatcherStatus.ps1'
    $outFile = Join-Path $env:TEMP ('p041-status-' + [guid]::NewGuid().ToString('n').Substring(0, 8) + '.txt')
    $errFile = $outFile + '.err'
    $arg = '-NoProfile -ExecutionPolicy Bypass -File "{0}" -RepoRoot "{1}"' -f $ps1, $ClonePath
    $p = Start-Process -FilePath 'C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe' -ArgumentList $arg -WorkingDirectory $ClonePath -WindowStyle Hidden -PassThru -Wait -RedirectStandardOutput $outFile -RedirectStandardError $errFile
    $lines = @()
    if (Test-Path -LiteralPath $outFile) { $lines += @(Get-Content -LiteralPath $outFile -ErrorAction SilentlyContinue) }
    Remove-Item -LiteralPath $outFile, $errFile -Force -ErrorAction SilentlyContinue
    $status = ''
    foreach ($ln in $lines) { if ([string]$ln -match '^DISPATCHER_STATUS ') { $status = [string]$ln; break } }
    $alive = 0; $mode = 'none'
    if ($status -match 'alive=(\d+)') { $alive = [int]$Matches[1] }
    if ($status -match 'mode=(\S+)') { $mode = [string]$Matches[1] }
    return [pscustomobject]@{ ExitCode = [int]$p.ExitCode; Line = $status; Alive = $alive; Mode = $mode; Watch = ($alive -gt 0 -and $mode -eq 'Watch') }
}

function Get-PipelineSwitchWatchdogView {
    param([string]$ClonePath = '')
    if ($script:PipelineSwitchWatchdogDryRun -and $null -ne $script:PipelineSwitchFixtureTask) { return $script:PipelineSwitchFixtureTask }
    $task = Get-ScheduledTask -TaskName $script:PipelineSwitchTaskName -ErrorAction SilentlyContinue
    if ($null -eq $task) { return [pscustomobject]@{ Present = $false; Execute = ''; Arguments = ''; WorkingDirectory = '' } }
    $act = @($task.Actions)[0]
    return [pscustomobject]@{ Present = $true; Execute = [string]$act.Execute; Arguments = [string]$act.Arguments; WorkingDirectory = [string]$act.WorkingDirectory }
}

function Test-PipelineSwitchWatchdogNamesClone {
    param($View, [Parameter(Mandatory = $true)][string]$ClonePath)
    if ($null -eq $View -or -not [bool]$View.Present) { return $false }
    $clone = Get-PipelineSwitchNormalizedPath $ClonePath
    if ([string]::IsNullOrWhiteSpace([string]$View.Execute)) { return $false }
    if (-not (Test-PipelineSwitchSamePath ([string]$View.WorkingDirectory) $clone)) { return $false }
    if (([string]$View.Arguments).ToLowerInvariant().IndexOf($clone.ToLowerInvariant()) -lt 0) { return $false }
    return $true
}

function Get-PipelineSwitchLiveMark {
    param([Parameter(Mandatory = $true)][string]$ClonePath)
    if ($null -ne $script:PipelineSwitchLiveOverride) {
        $key = (Get-PipelineSwitchNormalizedPath $ClonePath).ToLowerInvariant()
        if ($script:PipelineSwitchLiveOverride.ContainsKey($key)) {
            if ([bool]$script:PipelineSwitchLiveOverride[$key]) { return [pscustomobject]@{ Mark = 'LIVE'; Watch = $true; Watchdog = $true; Detail = 'override' } }
            return [pscustomobject]@{ Mark = 'OFF'; Watch = $false; Watchdog = $false; Detail = 'override' }
        }
    }
    $st = Invoke-PipelineSwitchStatus -ClonePath $ClonePath
    $wd = Get-PipelineSwitchWatchdogView -ClonePath $ClonePath
    $watch = [bool]$st.Watch
    $taskOk = Test-PipelineSwitchWatchdogNamesClone -View $wd -ClonePath $ClonePath
    if ($watch -and $taskOk) { return [pscustomobject]@{ Mark = 'LIVE'; Watch = $true; Watchdog = $true; Detail = [string]$st.Line } }
    if ($watch -or $taskOk) {
        return [pscustomobject]@{ Mark = 'LIVE_MISMATCH'; Watch = $watch; Watchdog = $taskOk; Detail = ("watch={0} watchdog={1} status={2}" -f $watch, $taskOk, [string]$st.Line) }
    }
    return [pscustomobject]@{ Mark = 'OFF'; Watch = $false; Watchdog = $false; Detail = [string]$st.Line }
}

function Read-PipelineSwitchLocalSeat {
    param([Parameter(Mandatory = $true)][string]$ClonePath)
    $path = Join-Path $ClonePath 'control\active-installation.json'
    if (-not (Test-Path -LiteralPath $path)) {
        return [pscustomobject]@{ Ok = $false; Holder = $null; Reason = 'SEAT_FILE_MISSING' }
    }
    try { $obj = [System.IO.File]::ReadAllText($path) | ConvertFrom-Json }
    catch { return [pscustomobject]@{ Ok = $false; Holder = $null; Reason = 'SEAT_MALFORMED' } }
    $holder = $null
    if ($null -ne $obj.PSObject.Properties['holder'] -and $null -ne $obj.holder -and -not [string]::IsNullOrWhiteSpace([string]$obj.holder)) {
        $holder = [string]$obj.holder
    }
    return [pscustomobject]@{ Ok = $true; Holder = $holder; Reason = '' }
}

function Get-PipelineSwitchRowState {
    param([Parameter(Mandatory = $true)][string]$ClonePath)
    $status = Invoke-PipelineSwitchStatus -ClonePath $ClonePath
    $watchdogView = Get-PipelineSwitchWatchdogView -ClonePath $ClonePath
    $watch = [bool]$status.Watch
    $watchdogHere = Test-PipelineSwitchWatchdogNamesClone -View $watchdogView -ClonePath $ClonePath
    $ident = Read-PipelineSwitchIdentity -ClonePath $ClonePath
    $seatEnabled = [bool]$ident.Ok
    $installationId = ''
    if ($seatEnabled) { $installationId = [string]$ident.InstallationId }
    $holder = $null
    $seatOk = $true
    if ($seatEnabled) {
        $seat = Read-PipelineSwitchLocalSeat -ClonePath $ClonePath
        $seatOk = [bool]$seat.Ok
        if ($seatOk) { $holder = $seat.Holder }
    }
    $holderIsSelf = ($seatEnabled -and $seatOk -and $null -ne $holder -and ([string]$holder -eq $installationId))
    $detail = ("watch={0} watchdog={1}" -f $watch, $watchdogHere)
    if ($seatEnabled) {
        $holderText = 'vacant'
        if (-not $seatOk) { $holderText = 'unreadable' }
        elseif ($null -ne $holder) { $holderText = [string]$holder }
        $detail = ("{0} holder={1}" -f $detail, $holderText)
    }
    $state = 'STOPPED'
    if ($watch -and $watchdogHere -and ((-not $seatEnabled) -or $holderIsSelf)) { $state = 'ACTIVE' }
    elseif ($watch) { $state = 'ATTENTION' }
    elseif ($watchdogHere) { $state = 'STANDBY' }
    return [pscustomobject]@{
        State          = $state
        Detail         = $detail
        Watch          = $watch
        Watchdog       = $watchdogHere
        SeatEnabled    = $seatEnabled
        Holder         = $holder
        HolderIsSelf   = [bool]$holderIsSelf
        InstallationId = $installationId
    }
}

function Invoke-PipelineSwitchGuarded {
    param(
        [Parameter(Mandatory = $true)][string]$ClonePath,
        [Parameter(Mandatory = $true)][ValidateSet('start', 'stop')][string]$Action,
        [switch]$OverrideShutdown,
        [switch]$ForceClaimSeat,
        [string]$HandoverTo = ''
    )
    Add-PipelineSwitchTrace $Action
    if ($null -ne $script:PipelineSwitchGuardedHandler) {
        return (& $script:PipelineSwitchGuardedHandler $Action $ClonePath $OverrideShutdown.IsPresent $ForceClaimSeat.IsPresent $HandoverTo)
    }
    $leaf = $(if ($Action -eq 'start') { 'Start-GitHubResidentDispatcherGuarded.ps1' } else { 'Stop-GitHubResidentDispatcherGuarded.ps1' })
    $ps1 = Join-Path $ClonePath ('scripts\' + $leaf)
    $rp = Join-Path $env:TEMP ('p041-guard-' + [guid]::NewGuid().ToString('n').Substring(0, 8) + '.txt')
    [System.IO.File]::WriteAllText($rp, '')
    $arg = '-NoProfile -ExecutionPolicy Bypass -File "{0}" -RepoRoot "{1}" -ResultPath "{2}"' -f $ps1, $ClonePath, $rp
    if ($Action -eq 'start') {
        if ($OverrideShutdown) { $arg += ' -OverrideShutdown' }
        if ($ForceClaimSeat) { $arg += ' -ForceClaimSeat' }
    }
    elseif (-not [string]::IsNullOrWhiteSpace($HandoverTo)) { $arg += (' -HandoverTo "{0}"' -f $HandoverTo) }
    $proc = Start-Process -FilePath 'C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe' -ArgumentList $arg -WorkingDirectory $ClonePath -WindowStyle Hidden -PassThru
    $exited = $proc.WaitForExit(120000)
    if (-not $exited) { try { Stop-Process -Id $proc.Id -Force -ErrorAction SilentlyContinue } catch { } }
    $lines = @()
    if (Test-Path -LiteralPath $rp) { $lines = @(Get-Content -LiteralPath $rp -ErrorAction SilentlyContinue) }
    Remove-Item -LiteralPath $rp -Force -ErrorAction SilentlyContinue
    $text = ($lines -join "`n")
    return [pscustomobject]@{
        ExitCode = $(if ($exited) { [int]$proc.ExitCode } else { -1 })
        Lines = $lines; Text = $text
        Stopped = [bool]($text -match 'GUARDED_STOP_RESULT=STOPPED')
        ShutdownSet = [bool]($text -match 'GUARDED_START_RESULT=NOOP_SHUTDOWN_SET')
        TimedOut = (-not $exited)
    }
}

function Invoke-PipelineSwitchWatchdogRetarget {
    param([Parameter(Mandatory = $true)][string]$ClonePath)
    Add-PipelineSwitchTrace 'watchdog'
    $ps1 = Join-Path $ClonePath 'scripts\Register-GitHubResidentDispatcherWatchdogTask.ps1'
    $mode = $(if ($script:PipelineSwitchWatchdogDryRun) { '-DryRun' } else { '-Apply' })
    $arg = '-NoProfile -ExecutionPolicy Bypass -File "{0}" -RepoRoot "{1}" {2}' -f $ps1, $ClonePath, $mode
    $outFile = Join-Path $env:TEMP ('p041-wd-' + [guid]::NewGuid().ToString('n').Substring(0, 8) + '.txt')
    $errFile = $outFile + '.err'
    $proc = Start-Process -FilePath 'C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe' -ArgumentList $arg -WorkingDirectory $ClonePath -WindowStyle Hidden -PassThru -Wait -RedirectStandardOutput $outFile -RedirectStandardError $errFile
    $text = ''; $err = ''
    if (Test-Path -LiteralPath $outFile) { $text = [System.IO.File]::ReadAllText($outFile) }
    if (Test-Path -LiteralPath $errFile) { $err = [System.IO.File]::ReadAllText($errFile) }
    Remove-Item -LiteralPath $outFile, $errFile -Force -ErrorAction SilentlyContinue
    $joined = ($text + "`n" + $err).Trim()
    if ($script:PipelineSwitchWatchdogDryRun) {
        $exe = ''; $arguments = ''; $wd = ''
        foreach ($ln in ($joined -split "`r?`n")) {
            if ($ln -match '^TASK_EXECUTE=(.*)$') { $exe = $Matches[1].Trim() }
            if ($ln -match '^TASK_ARGUMENTS=(.*)$') { $arguments = $Matches[1].Trim() }
            if ($ln -match '^TASK_WORKING_DIRECTORY=(.*)$') { $wd = $Matches[1].Trim() }
        }
        $view = [pscustomobject]@{ Present = (-not [string]::IsNullOrWhiteSpace($exe)); Execute = $exe; Arguments = $arguments; WorkingDirectory = $wd }
        $script:PipelineSwitchFixtureTask = $view
        return [pscustomobject]@{ Ok = ($proc.ExitCode -eq 0 -and $view.Present); ExitCode = [int]$proc.ExitCode; Text = $joined; View = $view }
    }
    $view = Get-PipelineSwitchWatchdogView -ClonePath $ClonePath
    $ok = ($proc.ExitCode -eq 0 -and (Test-PipelineSwitchWatchdogNamesClone -View $view -ClonePath $ClonePath))
    return [pscustomobject]@{ Ok = [bool]$ok; ExitCode = [int]$proc.ExitCode; Text = $joined; View = $view }
}

function Invoke-PipelineSwitchMakeLive {
    param(
        [string]$SwitchHome = '',
        [Parameter(Mandatory = $true)][string]$TargetClonePath,
        [switch]$AllowShutdownOverride,
        $ResolveShutdownOverride = $null
    )
    $reg = Read-PipelineSwitchRegistry -SwitchHome $SwitchHome
    if (-not $reg.Ok) { return [pscustomobject]@{ Ok = $false; Reason = 'REGISTRY_UNREADABLE'; Detail = ''; Trace = @() } }
    $target = $null
    foreach ($row in @($reg.Entries)) {
        if (Test-PipelineSwitchSamePath (Get-PipelineSwitchEntryClone $row) $TargetClonePath) { $target = $row; break }
    }
    if ($null -eq $target) { return [pscustomobject]@{ Ok = $false; Reason = 'TARGET_NOT_REGISTERED'; Detail = ''; Trace = @() } }
    $targetRepo = Get-PipelineSwitchEntryRepo $target
    $targetId = Get-PipelineSwitchEntryId $target
    $targetClone = Get-PipelineSwitchEntryClone $target
    $liveRow = $null
    foreach ($row in @($reg.Entries)) {
        $mark = Get-PipelineSwitchLiveMark -ClonePath (Get-PipelineSwitchEntryClone $row)
        if ($mark.Mark -eq 'LIVE' -and $null -eq $liveRow) { $liveRow = $row }
    }
    Add-PipelineSwitchTrace 'seat-read'
    foreach ($row in @($reg.Entries)) {
        $seat = Read-PipelineSwitchSeatFromOrigin -ClonePath (Get-PipelineSwitchEntryClone $row)
        if (-not [bool]$seat.Ok) {
            return [pscustomobject]@{ Ok = $false; Reason = 'SWITCH_SEAT_UNREADABLE'; Detail = ("repo={0}" -f (Get-PipelineSwitchEntryRepo $row)); Trace = @($script:PipelineSwitchTrace) }
        }
        if ($null -ne $seat.Holder -and [string]$seat.Holder -ne $targetId) {
            return [pscustomobject]@{ Ok = $false; Reason = 'SWITCH_BLOCKED_SEAT_HELD'; Detail = ("repo={0} holder={1}" -f (Get-PipelineSwitchEntryRepo $row), [string]$seat.Holder); Trace = @($script:PipelineSwitchTrace) }
        }
    }
    if ($null -ne $liveRow -and (Test-PipelineSwitchSamePath (Get-PipelineSwitchEntryClone $liveRow) $targetClone)) {
        return [pscustomobject]@{ Ok = $false; Reason = 'ALREADY_LIVE'; Detail = 'invoked nothing'; Trace = @($script:PipelineSwitchTrace) }
    }
    foreach ($row in @($reg.Entries)) {
        if (Test-PipelineSwitchSamePath (Get-PipelineSwitchEntryClone $row) $targetClone) { continue }
        $otherRepo = Get-PipelineSwitchEntryRepo $row
        if ($otherRepo -eq $targetRepo -and -not [string]::IsNullOrWhiteSpace($targetRepo)) {
            return [pscustomobject]@{ Ok = $false; Reason = 'SWITCH_SAME_REPO'; Detail = ("repo={0}" -f $targetRepo); Trace = @($script:PipelineSwitchTrace) }
        }
    }
    if ($null -ne $liveRow) {
        $stop = Invoke-PipelineSwitchGuarded -ClonePath (Get-PipelineSwitchEntryClone $liveRow) -Action stop
        if (-not [bool]$stop.Stopped) {
            return [pscustomobject]@{ Ok = $false; Reason = 'SWITCH_ABORTED_STOP'; Detail = [string]$stop.Text; Trace = @($script:PipelineSwitchTrace) }
        }
    }
    Add-PipelineSwitchTrace 'seat-reread'
    foreach ($row in @($reg.Entries)) {
        $seat2 = Read-PipelineSwitchSeatFromOrigin -ClonePath (Get-PipelineSwitchEntryClone $row)
        if (-not [bool]$seat2.Ok) {
            return [pscustomobject]@{ Ok = $false; Reason = 'SWITCH_SEAT_UNREADABLE'; Detail = ("repo={0}" -f (Get-PipelineSwitchEntryRepo $row)); Trace = @($script:PipelineSwitchTrace) }
        }
        if ($null -ne $seat2.Holder -and [string]$seat2.Holder -ne $targetId) {
            return [pscustomobject]@{ Ok = $false; Reason = 'SWITCH_BLOCKED_SEAT_HELD'; Detail = ("repo={0} holder={1}" -f (Get-PipelineSwitchEntryRepo $row), [string]$seat2.Holder); Trace = @($script:PipelineSwitchTrace) }
        }
    }
    $wd = Invoke-PipelineSwitchWatchdogRetarget -ClonePath $targetClone
    if (-not $wd.Ok -or -not (Test-PipelineSwitchWatchdogNamesClone -View $wd.View -ClonePath $targetClone)) {
        return [pscustomobject]@{ Ok = $false; Reason = 'SWITCH_ABORTED_WATCHDOG'; Detail = ("No dispatcher is running now. watchdog verify failed.`n{0}" -f [string]$wd.Text); Trace = @($script:PipelineSwitchTrace) }
    }
    $start = Invoke-PipelineSwitchGuarded -ClonePath $targetClone -Action start
    if ([bool]$start.ShutdownSet -and -not $AllowShutdownOverride) {
        $allow = $false
        if ($null -ne $ResolveShutdownOverride) { $allow = [bool](& $ResolveShutdownOverride) }
        if (-not $allow) {
            return [pscustomobject]@{ Ok = $false; Reason = 'NOOP_SHUTDOWN_SET'; Detail = [string]$start.Text; Trace = @($script:PipelineSwitchTrace) }
        }
        $start = Invoke-PipelineSwitchGuarded -ClonePath $targetClone -Action start -OverrideShutdown
    }
    $status = Invoke-PipelineSwitchStatus -ClonePath $targetClone
    $wdNow = $(if ($script:PipelineSwitchWatchdogDryRun) { $script:PipelineSwitchFixtureTask } else { Get-PipelineSwitchWatchdogView -ClonePath $targetClone })
    $watchOk = [bool]$status.Watch
    $taskOk = Test-PipelineSwitchWatchdogNamesClone -View $wdNow -ClonePath $targetClone
    $seatOk = $true; $seatDetail = ''
    $ident = Read-PipelineSwitchIdentity -ClonePath $targetClone
    if ($ident.Ok) {
        $seatF = Read-PipelineSwitchSeatFromOrigin -ClonePath $targetClone
        if (-not $seatF.Ok -or [string]$seatF.Holder -ne [string]$ident.InstallationId) {
            $seatOk = $false
            $seatDetail = ("holder={0}" -f $(if ($seatF.Holder) { [string]$seatF.Holder } else { 'none' }))
        }
    }
    if ($watchOk -and $taskOk -and $seatOk) {
        return [pscustomobject]@{ Ok = $true; Reason = 'SWITCH_OK'; Detail = ''; Trace = @($script:PipelineSwitchTrace) }
    }
    $running = 'no dispatcher is running'
    if ($watchOk) { $running = 'target Watch is running' }
    return [pscustomobject]@{
        Ok = $false; Reason = 'SWITCH_VERIFY_FAILED'
        Detail = ("watch={0} watchdog={1} seat={2} {3}. {4}. The previous installation can be started back from its row." -f $watchOk, $taskOk, $seatOk, $seatDetail, $running)
        Trace = @($script:PipelineSwitchTrace)
    }
}
