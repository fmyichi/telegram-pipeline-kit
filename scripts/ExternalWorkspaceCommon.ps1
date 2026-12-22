<#
.SYNOPSIS
  DISPATCH-050 external-workspace jobs. Dot-source only.

.DESCRIPTION
  The registered root and protected files come only from
  .pipeline-local/external-workspace.json. A job paper carries relative paths.
  Protected-file hashes are taken after execution-gate approval and before the
  worker, then again after the result and before park.
#>

Set-StrictMode -Version Latest
$script:ExternalWorkspaceScriptDir = $PSScriptRoot
if (-not (Get-Command Get-PipelineSwitchWorkspacesPath -ErrorAction SilentlyContinue)) {
    . (Join-Path $PSScriptRoot 'PipelineSwitchCommon.ps1')
}

function Get-ExternalWorkspaceRegistrationPath([string]$RepoRoot) {
    return (Join-Path $RepoRoot '.pipeline-local\external-workspace.json')
}

function Get-ExternalWorkspaceFullPath([string]$Path) {
    if ([string]::IsNullOrWhiteSpace($Path)) { return '' }
    try { return [System.IO.Path]::GetFullPath($Path) } catch { return '' }
}

function Test-ExternalWorkspacePathInside([string]$Parent, [string]$Child) {
    $parentFull = Get-ExternalWorkspaceFullPath $Parent
    $childFull = Get-ExternalWorkspaceFullPath $Child
    if ([string]::IsNullOrWhiteSpace($parentFull) -or [string]::IsNullOrWhiteSpace($childFull)) { return $false }
    $prefix = $parentFull.TrimEnd('\') + '\'
    return $childFull.StartsWith($prefix, [System.StringComparison]::OrdinalIgnoreCase)
}

function ConvertTo-ExternalWorkspaceHashtable($Obj) {
    if ($null -eq $Obj) { return $null }
    if ($Obj -is [hashtable]) { return $Obj }
    if ($Obj -is [System.Collections.IDictionary]) {
        $h = @{}
        foreach ($k in @($Obj.Keys)) { $h[[string]$k] = $Obj[$k] }
        return $h
    }
    if ($Obj -is [pscustomobject]) {
        $h = @{}
        foreach ($p in @($Obj.PSObject.Properties)) { $h[$p.Name] = $p.Value }
        return $h
    }
    return $null
}

function Get-ExternalWorkspaceValueList($Raw) {
    $list = New-Object System.Collections.Generic.List[string]
    if ($null -eq $Raw) { return ,([string[]]@()) }
    if ($Raw -is [string]) {
        $s = ([string]$Raw).Trim()
        if (-not [string]::IsNullOrWhiteSpace($s)) { [void]$list.Add($s) }
        return ,([string[]]$list.ToArray())
    }
    foreach ($item in @($Raw)) {
        if ($null -eq $item) { continue }
        $s = ([string]$item).Trim()
        if (-not [string]::IsNullOrWhiteSpace($s)) { [void]$list.Add($s) }
    }
    return ,([string[]]$list.ToArray())
}

function Read-ExternalWorkspaceLegacyRegistration {
    param(
        [Parameter(Mandatory = $true)][string]$RepoRoot,
        [switch]$AllowMissingProtected
    )
    $path = Get-ExternalWorkspaceRegistrationPath $RepoRoot
    if (-not (Test-Path -LiteralPath $path)) {
        return [pscustomobject]@{ Ok = $false; Reason = 'EXTERNAL_WORKSPACE_NOT_REGISTERED'; Root = ''; ProtectedFiles = @(); Path = $path }
    }
    $raw = ''
    try { $raw = [System.IO.File]::ReadAllText($path) } catch {
        return [pscustomobject]@{ Ok = $false; Reason = 'EXTERNAL_WORKSPACE_INVALID'; Root = ''; ProtectedFiles = @(); Path = $path }
    }
    $obj = $null
    try { $obj = $raw | ConvertFrom-Json } catch {
        return [pscustomobject]@{ Ok = $false; Reason = 'EXTERNAL_WORKSPACE_INVALID'; Root = ''; ProtectedFiles = @(); Path = $path }
    }
    $map = ConvertTo-ExternalWorkspaceHashtable $obj
    if ($map -isnot [hashtable] -or -not $map.ContainsKey('root')) {
        return [pscustomobject]@{ Ok = $false; Reason = 'EXTERNAL_WORKSPACE_INVALID'; Root = ''; ProtectedFiles = @(); Path = $path }
    }
    $rootText = [string]$map['root']
    if ([string]::IsNullOrWhiteSpace($rootText) -or -not [System.IO.Path]::IsPathRooted($rootText)) {
        return [pscustomobject]@{ Ok = $false; Reason = 'EXTERNAL_WORKSPACE_INVALID'; Root = ''; ProtectedFiles = @(); Path = $path }
    }
    $rootFull = Get-ExternalWorkspaceFullPath $rootText
    if ([string]::IsNullOrWhiteSpace($rootFull) -or -not (Test-Path -LiteralPath $rootFull -PathType Container)) {
        return [pscustomobject]@{ Ok = $false; Reason = 'EXTERNAL_WORKSPACE_INVALID'; Root = ''; ProtectedFiles = @(); Path = $path }
    }
    $repoFull = Get-ExternalWorkspaceFullPath $RepoRoot
    $same = $rootFull.TrimEnd('\').Equals($repoFull.TrimEnd('\'), [System.StringComparison]::OrdinalIgnoreCase)
    $rootInsideRepo = (Test-ExternalWorkspacePathInside -Parent $repoFull -Child $rootFull)
    $repoInsideRoot = (Test-ExternalWorkspacePathInside -Parent $rootFull -Child $repoFull)
    if ($same -or $rootInsideRepo -or $repoInsideRoot) {
        return [pscustomobject]@{ Ok = $false; Reason = 'EXTERNAL_WORKSPACE_INVALID'; Root = ''; ProtectedFiles = @(); Path = $path }
    }
    $protectedRaw = $null
    if ($map.ContainsKey('protected_files')) { $protectedRaw = $map['protected_files'] }
    $protected = New-Object System.Collections.Generic.List[string]
    $seen = @{}
    $protectedItems = Get-ExternalWorkspaceValueList $protectedRaw
    foreach ($item in $protectedItems) {
        if (-not [System.IO.Path]::IsPathRooted($item)) {
            return [pscustomobject]@{ Ok = $false; Reason = 'EXTERNAL_WORKSPACE_INVALID'; Root = ''; ProtectedFiles = @(); Path = $path }
        }
        $full = Get-ExternalWorkspaceFullPath $item
        if ([string]::IsNullOrWhiteSpace($full)) {
            return [pscustomobject]@{ Ok = $false; Reason = 'EXTERNAL_WORKSPACE_INVALID'; Root = ''; ProtectedFiles = @(); Path = $path }
        }
        $exists = Test-Path -LiteralPath $full -PathType Leaf
        if (-not $exists -and -not $AllowMissingProtected) {
            return [pscustomobject]@{ Ok = $false; Reason = 'EXTERNAL_WORKSPACE_INVALID'; Root = ''; ProtectedFiles = @(); Path = $path }
        }
        if (-not $exists -and (Test-Path -LiteralPath $full -PathType Container)) {
            return [pscustomobject]@{ Ok = $false; Reason = 'EXTERNAL_WORKSPACE_INVALID'; Root = ''; ProtectedFiles = @(); Path = $path }
        }
        if (-not (Test-ExternalWorkspacePathInside -Parent $rootFull -Child $full)) {
            return [pscustomobject]@{ Ok = $false; Reason = 'EXTERNAL_WORKSPACE_INVALID'; Root = ''; ProtectedFiles = @(); Path = $path }
        }
        $key = $full.ToLowerInvariant()
        if ($seen.ContainsKey($key)) { continue }
        $seen[$key] = $true
        [void]$protected.Add($full)
    }
    return [pscustomobject]@{
        Ok = $true; Reason = ''; Root = $rootFull
        ProtectedFiles = [string[]]@($protected.ToArray()); Path = $path; Name = ''
    }
}

function Initialize-ExternalWorkspaceSwitchApi {
    if (-not (Get-Command Get-PipelineSwitchWorkspacesPath -ErrorAction SilentlyContinue)) {
        throw 'PIPELINE_SWITCH_COMMON_NOT_LOADED'
    }
}

function Read-ExternalWorkspaceRegistration {
    param(
        [Parameter(Mandatory = $true)][string]$RepoRoot,
        [switch]$AllowMissingProtected,
        [hashtable]$Map = $null,
        [string]$PaperText = '',
        [string]$SwitchHome = ''
    )
    if ($null -eq $Map -and -not [string]::IsNullOrWhiteSpace($PaperText)) {
        $Map = Get-ExternalWorkspaceFrontMatter $PaperText
    }
    Initialize-ExternalWorkspaceSwitchApi
    $wsPath = Get-PipelineSwitchWorkspacesPath -SwitchHome $SwitchHome
    $entries = @()
    $namedSource = $false
    $sourcePath = $wsPath
    if (Test-Path -LiteralPath $wsPath) {
        $namedSource = $true
        $read = Read-PipelineSwitchWorkspaces -SwitchHome $SwitchHome -AllowMissingProtected:$AllowMissingProtected
        if (-not $read.Ok) {
            return [pscustomobject]@{ Ok = $false; Reason = 'EXTERNAL_WORKSPACE_INVALID'; Root = ''; ProtectedFiles = @(); Path = $wsPath; Name = '' }
        }
        $entries = @($read.Entries)
    }
    else {
        $legacy = Read-ExternalWorkspaceLegacyRegistration -RepoRoot $RepoRoot -AllowMissingProtected:$AllowMissingProtected
        if (-not $legacy.Ok) {
            return [pscustomobject]@{ Ok = $false; Reason = [string]$legacy.Reason; Root = ''; ProtectedFiles = @(); Path = [string]$legacy.Path; Name = '' }
        }
        $entries = @([pscustomobject]@{
                Name = ''; Root = [string]$legacy.Root; ProtectedFiles = [string[]]$legacy.ProtectedFiles; Path = [string]$legacy.Path
            })
        $sourcePath = [string]$legacy.Path
    }
    $wanted = ''
    $hasName = $false
    if ($null -ne $Map -and $Map.ContainsKey('external_workspace') -and -not [string]::IsNullOrWhiteSpace([string]$Map['external_workspace'])) {
        $hasName = $true
        $wanted = ([string]$Map['external_workspace']).Trim()
    }
    if ($hasName) {
        if (-not $namedSource) {
            return [pscustomobject]@{ Ok = $false; Reason = 'EXTERNAL_WORKSPACE_UNKNOWN'; Root = ''; ProtectedFiles = @(); Path = $sourcePath; Name = '' }
        }
        $hit = $null
        foreach ($row in @($entries)) {
            if ([string]$row.Name.ToLowerInvariant() -eq $wanted.ToLowerInvariant()) { $hit = $row; break }
        }
        if ($null -eq $hit) {
            return [pscustomobject]@{ Ok = $false; Reason = 'EXTERNAL_WORKSPACE_UNKNOWN'; Root = ''; ProtectedFiles = @(); Path = $sourcePath; Name = '' }
        }
        return [pscustomobject]@{
            Ok = $true; Reason = ''; Root = [string]$hit.Root; ProtectedFiles = [string[]]$hit.ProtectedFiles; Path = $sourcePath; Name = [string]$hit.Name
        }
    }
    if (@($entries).Count -eq 1) {
        $only = @($entries)[0]
        return [pscustomobject]@{
            Ok = $true; Reason = ''; Root = [string]$only.Root; ProtectedFiles = [string[]]$only.ProtectedFiles; Path = $sourcePath; Name = [string]$only.Name
        }
    }
    if (@($entries).Count -eq 0) {
        return [pscustomobject]@{ Ok = $false; Reason = 'EXTERNAL_WORKSPACE_NOT_REGISTERED'; Root = ''; ProtectedFiles = @(); Path = $sourcePath; Name = '' }
    }
    return [pscustomobject]@{ Ok = $false; Reason = 'EXTERNAL_WORKSPACE_AMBIGUOUS'; Root = ''; ProtectedFiles = @(); Path = $sourcePath; Name = '' }
}

function Get-ExternalWorkspaceFrontMatter([string]$Content) {
    if (Get-Command Get-JobIntakeFrontMatterMap -ErrorAction SilentlyContinue) {
        $fm = Get-JobIntakeFrontMatterMap $Content
        if ($null -ne $fm -and $null -ne $fm.Map) { return $fm.Map }
    }
    $map = @{}
    if ($Content -match '(?s)\A---\r?\n(.*?)\r?\n---\r?\n?(.*)\z') {
        foreach ($line in ($Matches[1] -split '\r?\n')) {
            if ($line -match '^\s*([A-Za-z0-9_]+)\s*:\s*(.*?)\s*$') {
                $map[$Matches[1]] = $Matches[2].Trim().Trim('"').Trim("'")
            }
        }
    }
    return $map
}

function Test-ExternalWorkspaceRelativeToken([string]$Token) {
    $t = ([string]$Token).Trim().Replace('\', '/')
    if ([string]::IsNullOrWhiteSpace($t)) {
        return [pscustomobject]@{ Ok = $false; Reason = 'EXTERNAL_ALLOW_EMPTY'; Rel = '' }
    }
    if ($t -match '^[A-Za-z]:' -or $t.StartsWith('/') -or $t.Contains(':')) {
        return [pscustomobject]@{ Ok = $false; Reason = 'EXTERNAL_ALLOW_ABSOLUTE'; Rel = '' }
    }
    foreach ($part in @($t -split '/')) {
        if ([string]::IsNullOrWhiteSpace($part) -or $part -eq '.' -or $part -eq '..') {
            return [pscustomobject]@{ Ok = $false; Reason = 'EXTERNAL_ALLOW_ESCAPE'; Rel = '' }
        }
    }
    return [pscustomobject]@{ Ok = $true; Reason = ''; Rel = $t }
}

function Test-ExternalWorkspaceReportToken {
    param([string]$RepoRoot, [string[]]$Paths, [switch]$AllowExisting)
    if (@($Paths).Count -ne 1) {
        return [pscustomobject]@{ Ok = $false; Reason = 'OP_ALLOW_PATH_COUNT'; Path = '' }
    }
    $rel = ([string]$Paths[0]).Trim().Replace('\', '/')
    if ($rel -notmatch '^docs/[A-Za-z0-9_./-]+\.md$' -or $rel.Contains('..')) {
        return [pscustomobject]@{ Ok = $false; Reason = 'OP_ALLOW_PATH_INVALID'; Path = '' }
    }
    if (-not $AllowExisting -and -not [string]::IsNullOrWhiteSpace($RepoRoot)) {
        $full = Join-Path $RepoRoot ($rel -replace '/', '\')
        if (Test-Path -LiteralPath $full) {
            return [pscustomobject]@{ Ok = $false; Reason = 'OP_REPORT_EXISTS'; Path = $rel }
        }
    }
    return [pscustomobject]@{ Ok = $true; Reason = ''; Path = $rel }
}

if (-not (Get-Command Test-DispatchPublicationField -ErrorAction SilentlyContinue)) {
    function Test-DispatchPublicationField {
        param([hashtable]$Map)
        $present = ($null -ne $Map -and $Map.ContainsKey('publication'))
        $value = ''
        if ($present) { $value = [string]$Map['publication'] }
        if (-not $present -or $value -ceq 'auto') {
            return [pscustomobject]@{ Ok = $true; Reason = ''; Auto = $true; State = 'auto' }
        }
        if ($value -ceq 'hold') {
            return [pscustomobject]@{ Ok = $true; Reason = ''; Auto = $false; State = 'hold' }
        }
        return [pscustomobject]@{ Ok = $false; Reason = 'PUBLICATION_VALUE_INVALID'; Auto = $false; State = 'invalid' }
    }
}

function Test-ExternalWorkspacePaper {
    param(
        [string]$RepoRoot,
        [hashtable]$Map = $null,
        [string]$PaperText = '',
        $Registration = $null,
        [switch]$AllowExistingReport,
        # DISPATCH-060: script jobs start no agent session, so they name no adapter.
        [switch]$ForScript,
        [string]$SwitchHome = ''
    )
    if ($null -eq $Map) { $Map = Get-ExternalWorkspaceFrontMatter $PaperText }
    if ($null -eq $Registration) {
        $Registration = Read-ExternalWorkspaceRegistration -RepoRoot $RepoRoot -Map $Map -PaperText $PaperText -SwitchHome $SwitchHome
    }
    if (-not [bool]$Registration.Ok) {
        return [pscustomobject]@{ Ok = $false; Reason = [string]$Registration.Reason; Eligible = $false }
    }
    $pubField = Test-DispatchPublicationField -Map $Map
    if (-not $pubField.Ok) {
        return [pscustomobject]@{ Ok = $false; Reason = [string]$pubField.Reason; Eligible = $false }
    }
    $pref = ''
    if (-not $ForScript) {
        if (-not $Map.ContainsKey('intake_preferred_adapter') -or [string]::IsNullOrWhiteSpace([string]$Map['intake_preferred_adapter'])) {
            return [pscustomobject]@{ Ok = $false; Reason = 'MISSING_PREFERRED_ADAPTER'; Eligible = $false }
        }
        $pref = [string]$Map['intake_preferred_adapter']
        if ($pref -notin @('fixture_v1', 'cursor_cli_v1')) {
            return [pscustomobject]@{ Ok = $false; Reason = 'BAD_PREFERRED_ADAPTER'; Eligible = $false }
        }
    }
    $intakeModel = ''
    if ($Map.ContainsKey('intake_model')) {
        if (-not (Get-Command Test-CursorAdapterPaperIntakeModel -ErrorAction SilentlyContinue)) {
            $cursorModel = Join-Path $PSScriptRoot 'agent-adapters\cursor\CursorAgentAdapterCommon.ps1'
            if (Test-Path -LiteralPath $cursorModel) { . $cursorModel }
        }
        if (-not (Get-Command Test-CursorAdapterPaperIntakeModel -ErrorAction SilentlyContinue)) {
            return [pscustomobject]@{ Ok = $false; Reason = 'MODEL_NOT_ALLOWED'; Eligible = $false }
        }
        $modelField = Test-CursorAdapterPaperIntakeModel -Map $Map -RunsCursorAdapter:((-not $ForScript) -and $pref -ceq 'cursor_cli_v1')
        if (-not $modelField.Ok) {
            return [pscustomobject]@{ Ok = $false; Reason = [string]$modelField.Reason; Eligible = $false }
        }
        $intakeModel = [string]$modelField.Model
    }
    $cloneRaw = ''
    if ($Map.ContainsKey('intake_allow_paths')) { $cloneRaw = [string]$Map['intake_allow_paths'] }
    $cloneParts = @()
    if (-not [string]::IsNullOrWhiteSpace($cloneRaw)) {
        $cloneParts = @($cloneRaw -split ',' | ForEach-Object { $_.Trim() } | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
    }
    $report = Test-ExternalWorkspaceReportToken -RepoRoot $RepoRoot -Paths $cloneParts -AllowExisting:$AllowExistingReport
    if (-not $report.Ok) {
        return [pscustomobject]@{ Ok = $false; Reason = [string]$report.Reason; Eligible = $false }
    }
    $wsName = ''
    if ($null -ne $Registration -and $null -ne $Registration.PSObject.Properties['Name']) { $wsName = ([string]$Registration.Name).Trim() }
    if (-not [string]::IsNullOrWhiteSpace($wsName)) {
        $prefix = 'docs/reports/' + $wsName + '/'
        if (-not ([string]$report.Path).StartsWith($prefix, [System.StringComparison]::OrdinalIgnoreCase)) {
            return [pscustomobject]@{ Ok = $false; Reason = 'OP_ALLOW_PATH_INVALID'; Eligible = $false }
        }
    }
    $extRaw = ''
    if ($Map.ContainsKey('external_allow_paths')) { $extRaw = [string]$Map['external_allow_paths'] }
    $extParts = @()
    if (-not [string]::IsNullOrWhiteSpace($extRaw)) {
        $extParts = @($extRaw -split ',' | ForEach-Object { $_.Trim() } | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
    }
    if (@($extParts).Count -lt 1) {
        return [pscustomobject]@{ Ok = $false; Reason = 'EXTERNAL_ALLOW_EMPTY'; Eligible = $false }
    }
    $entries = New-Object System.Collections.Generic.List[object]
    $rels = New-Object System.Collections.Generic.List[string]
    foreach ($token in @($extParts)) {
        $tok = Test-ExternalWorkspaceRelativeToken $token
        if (-not $tok.Ok) {
            return [pscustomobject]@{ Ok = $false; Reason = [string]$tok.Reason; Eligible = $false }
        }
        $full = Join-Path ([string]$Registration.Root) (($tok.Rel) -replace '/', '\')
        if (-not (Test-ExternalWorkspacePathInside -Parent ([string]$Registration.Root) -Child $full)) {
            return [pscustomobject]@{ Ok = $false; Reason = 'EXTERNAL_ALLOW_ESCAPE'; Eligible = $false }
        }
        $kind = ''
        if (Test-Path -LiteralPath $full -PathType Container) { $kind = 'directory' }
        elseif (Test-Path -LiteralPath $full -PathType Leaf) { $kind = 'file' }
        else {
            return [pscustomobject]@{ Ok = $false; Reason = 'EXTERNAL_ALLOW_MISSING'; Eligible = $false; Path = [string]$tok.Rel }
        }
        [void]$rels.Add([string]$tok.Rel)
        [void]$entries.Add([pscustomobject]@{ Rel = [string]$tok.Rel; Kind = $kind; Full = (Get-ExternalWorkspaceFullPath $full) })
    }
    return [pscustomobject]@{
        Ok = $true; Reason = ''; Eligible = $true
        PreferredAdapter = $pref
        AllowPaths = @([string]$report.Path)
        ExternalAllowPaths = [string[]]@($rels.ToArray())
        Entries = @($entries.ToArray())
        ReportRel = [string]$report.Path
        PublicationAuto = [bool]$pubField.Auto
        IntakeModel = $intakeModel
    }
}

function Test-ExternalWorkspaceIntake {
    param([hashtable]$Map, [string]$RepoRoot, [string]$RawContent = '')
    return (Test-ExternalWorkspacePaper -RepoRoot $RepoRoot -Map $Map -PaperText $RawContent)
}

function Test-ExternalWorkspaceGateHold {
    param([string]$RepoRoot, [string]$PaperText)
    $map = Get-ExternalWorkspaceFrontMatter $PaperText
    $type = ''
    if ($map.ContainsKey('type')) { $type = [string]$map['type'] }
    if ($type -eq 'external_script_poc') {
        $scriptPaper = Test-ExternalScriptPaper -RepoRoot $RepoRoot -Map $map
        return [pscustomobject]@{ Applies = $true; Ok = [bool]$scriptPaper.Ok; Reason = [string]$scriptPaper.Reason }
    }
    if ($type -ne 'external_workspace_poc') {
        return [pscustomobject]@{ Applies = $false; Ok = $true; Reason = '' }
    }
    $paper = Test-ExternalWorkspacePaper -RepoRoot $RepoRoot -Map $map -PaperText $PaperText
    return [pscustomobject]@{ Applies = $true; Ok = [bool]$paper.Ok; Reason = [string]$paper.Reason }
}

function Get-ExternalPaperKey([string]$PaperText) {
    # DISPATCH-089 Section C: first 8 lowercase hex characters of SHA-256 over the
    # paper text the builder received, encoded as UTF-8 without BOM.
    $enc = New-Object System.Text.UTF8Encoding $false
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        $hash = $sha.ComputeHash($enc.GetBytes([string]$PaperText))
        $hex = ([System.BitConverter]::ToString($hash)).Replace('-', '').ToLowerInvariant()
        return $hex.Substring(0, 8)
    }
    finally { $sha.Dispose() }
}

function Build-ExternalApprovalSummaryText {
    param($Registration, [bool]$PublicationAuto, [string]$PaperText)
    $root = [string]$Registration.Root
    $name = ''
    if ($null -ne $Registration.PSObject.Properties['Name']) { $name = [string]$Registration.Name }
    if ([string]::IsNullOrWhiteSpace($name)) { $line1 = ('Workspace: {0}' -f $root) }
    else { $line1 = ('Workspace: {0} ({1})' -f $name, $root) }
    $line2 = ('Key: {0}' -f (Get-ExternalPaperKey -PaperText $PaperText))
    if ($PublicationAuto) { $line3 = 'Publication is automatic; this approval covers it.' }
    else { $line3 = 'Results park for a local publish decision.' }
    return ($line1 + "`n" + $line2 + "`n" + $line3)
}

function Build-ExternalWorkspaceApprovalSummary {
    param([string]$RepoRoot, [string]$PaperText, [string]$JobId, [string]$SwitchHome = '')
    $map = Get-ExternalWorkspaceFrontMatter $PaperText
    $reg = Read-ExternalWorkspaceRegistration -RepoRoot $RepoRoot -Map $map -PaperText $PaperText -SwitchHome $SwitchHome
    if (-not $reg.Ok) { return [pscustomobject]@{ Ok = $false; Reason = [string]$reg.Reason; Summary = '' } }
    $paper = Test-ExternalWorkspacePaper -RepoRoot $RepoRoot -Map $map -Registration $reg
    if (-not $paper.Ok) { return [pscustomobject]@{ Ok = $false; Reason = [string]$paper.Reason; Summary = '' } }
    $summary = Build-ExternalApprovalSummaryText -Registration $reg -PublicationAuto:([bool]$paper.PublicationAuto) -PaperText $PaperText
    return [pscustomobject]@{ Ok = $true; Reason = ''; Summary = $summary }
}

function New-ExternalWorkspaceAgentPrompt {
    param($Registration, [string]$ReportAbsolute, [string]$ReportRel, [string[]]$ExternalAllow, [string]$PaperText = '')
    $allow = (@($ExternalAllow) -join ', ')
    $protected = (@($Registration.ProtectedFiles) -join ', ')
    if ([string]::IsNullOrWhiteSpace($protected)) { $protected = '(none)' }
    $wsName = ''
    $wsRoot = ''
    if ($null -ne $Registration.PSObject.Properties['Name']) { $wsName = [string]$Registration.Name }
    if ($null -ne $Registration.PSObject.Properties['Root']) { $wsRoot = [string]$Registration.Root }
    $who = 'unnamed'
    if (-not [string]::IsNullOrWhiteSpace($wsName)) { $who = $wsName }
    $at = ''
    if (-not [string]::IsNullOrWhiteSpace($wsRoot)) { $at = (' at {0}' -f $wsRoot) }
    $place = ('Selected workspace: {0}{1}.' -f $who, $at)
    $scaffold = ($place + "`n" + (@'
Work only in the registered external workspace, which is the process working directory.
Write only these paths relative to that root: {0}
An existing file may be appended or edited. New files may be created only under a listed directory.
Write the pipeline report only to this absolute path: {1}
The report must list every external file created or changed, and must state the protected-file verification outcome.
Do not modify these protected files: {2}
Include in your final message a JSON object with keys: status (SUCCEEDED|FAILED|BLOCKED), outcome_kind (completed_edit|noop|failed), summary (short), changed_paths (array containing only {3}), external_changed_paths (array of every external path created or changed, relative to the workspace root; an empty array when none), evidence_refs (array).
Do not commit, push, or publish.
'@ -f $allow, $ReportAbsolute, $protected, $ReportRel))
    $body = [string]$PaperText
    if ($body.Length -gt 8000) { $body = $body.Substring(0, 8000) }
    $intro = 'The job paper follows and is the task to carry out. The bounds above are hard limits; conflicts are reported, not followed. Where the paper asks for something outside those bounds, stay inside the bounds and report the conflict in the outcome JSON.'
    return ($scaffold + "`n" + $intro + "`n" + $body)
}

function Get-ExternalWorkspaceFileSha256([string]$Path) {
    $sha = [System.Security.Cryptography.SHA256]::Create()
    $stream = [System.IO.File]::Open($Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
    try {
        $hash = $sha.ComputeHash($stream)
        return (([System.BitConverter]::ToString($hash)).Replace('-', '').ToLowerInvariant())
    }
    finally {
        $stream.Dispose()
        $sha.Dispose()
    }
}

function Get-ExternalWorkspaceProtectedHashes {
    param([string[]]$Paths)
    $map = @{}
    $missing = ''
    foreach ($p in @($Paths)) {
        if ([string]::IsNullOrWhiteSpace($p) -or -not (Test-Path -LiteralPath $p -PathType Leaf)) {
            $missing = $p
            break
        }
        $map[$p.ToLowerInvariant()] = (Get-ExternalWorkspaceFileSha256 $p)
    }
    return [pscustomobject]@{ Ok = [string]::IsNullOrWhiteSpace($missing); Missing = $missing; Hashes = $map }
}

function Get-ExternalWorkspaceTreeNames {
    param([string]$Root, [string]$Rel)
    $full = Join-Path $Root ($Rel -replace '/', '\')
    $names = New-Object System.Collections.Generic.List[string]
    if (-not (Test-Path -LiteralPath $full -PathType Container)) { return ,([string[]]@()) }
    $rootFull = (Get-ExternalWorkspaceFullPath $Root).TrimEnd('\')
    foreach ($file in @(Get-ChildItem -LiteralPath $full -Recurse -File -ErrorAction SilentlyContinue)) {
        $child = $file.FullName
        if ($child.StartsWith($rootFull + '\', [System.StringComparison]::OrdinalIgnoreCase)) {
            $relFull = $child.Substring($rootFull.Length + 1).Replace('\', '/')
            [void]$names.Add($relFull)
        }
    }
    return ,([string[]]@($names.ToArray() | Sort-Object))
}

function Get-ExternalWorkspaceEvidenceSnapshot {
    param([string]$Root, $Entries)
    $files = @{}
    $dirs = @{}
    foreach ($entry in @($Entries)) {
        if ([string]$entry.Kind -eq 'file') {
            $files[[string]$entry.Rel] = (Get-ExternalWorkspaceFileSha256 ([string]$entry.Full))
        }
        else {
            $dirs[[string]$entry.Rel] = (Get-ExternalWorkspaceTreeNames -Root $Root -Rel ([string]$entry.Rel))
        }
    }
    return [pscustomobject]@{ Files = $files; Dirs = $dirs }
}

function Get-ExternalWorkspaceObservedChanges {
    param([string]$Root, $Entries, $Before)
    $list = New-Object System.Collections.Generic.List[string]
    foreach ($entry in @($Entries)) {
        $rel = [string]$entry.Rel
        if ([string]$entry.Kind -eq 'file') {
            $after = ''
            if (Test-Path -LiteralPath ([string]$entry.Full) -PathType Leaf) {
                $after = Get-ExternalWorkspaceFileSha256 ([string]$entry.Full)
            }
            $prior = ''
            if ($Before.Files.ContainsKey($rel)) { $prior = [string]$Before.Files[$rel] }
            if ($after -ne $prior) { [void]$list.Add($rel) }
        }
        else {
            $afterNames = Get-ExternalWorkspaceTreeNames -Root $Root -Rel $rel
            $priorNames = @{}
            if ($Before.Dirs.ContainsKey($rel)) {
                foreach ($n in $Before.Dirs[$rel]) { $priorNames[([string]$n).ToLowerInvariant()] = $true }
            }
            foreach ($name in $afterNames) {
                if (-not $priorNames.ContainsKey(([string]$name).ToLowerInvariant())) { [void]$list.Add([string]$name) }
            }
        }
    }
    return ,([string[]]@($list.ToArray()))
}

function Test-ExternalWorkspacePathSetsEqual {
    param([string[]]$Left, [string[]]$Right)
    $a = @{}
    $b = @{}
    foreach ($p in $Left) {
        $n = ([string]$p).Trim().Replace('\', '/').Trim('/')
        if (-not [string]::IsNullOrWhiteSpace($n)) { $a[$n.ToLowerInvariant()] = $true }
    }
    foreach ($p in $Right) {
        $n = ([string]$p).Trim().Replace('\', '/').Trim('/')
        if (-not [string]::IsNullOrWhiteSpace($n)) { $b[$n.ToLowerInvariant()] = $true }
    }
    if ($a.Count -ne $b.Count) { return $false }
    foreach ($k in @($a.Keys)) { if (-not $b.ContainsKey($k)) { return $false } }
    return $true
}

function Test-ExternalWorkspaceExternalScope {
    param([string]$Rel, $Entries)
    $t = ([string]$Rel).Trim().Replace('\', '/').Trim('/')
    if ([string]::IsNullOrWhiteSpace($t) -or $t.Contains('..') -or $t -match '^[A-Za-z]:' -or $t.StartsWith('/')) { return $false }
    foreach ($entry in @($Entries)) {
        $ap = ([string]$entry.Rel).Trim().Replace('\', '/').Trim('/')
        if ([string]$entry.Kind -eq 'file') {
            if ($t.Equals($ap, [System.StringComparison]::OrdinalIgnoreCase)) { return $true }
        }
        else {
            $prefix = $ap.TrimEnd('/') + '/'
            if ($t.StartsWith($prefix, [System.StringComparison]::OrdinalIgnoreCase)) { return $true }
        }
    }
    return $false
}

function Remove-ExternalWorkspaceCloneReport {
    param([string]$RepoRoot, [string]$Rel)
    if ([string]::IsNullOrWhiteSpace($Rel)) { return }
    $full = Join-Path $RepoRoot ($Rel -replace '/', '\')
    if (Test-Path -LiteralPath $full -PathType Leaf) { Remove-Item -LiteralPath $full -Force }
}

function Get-ExternalWorkspaceDictValue($Node, [string]$Name) {
    if ($null -eq $Node) { return $null }
    if ($Node -is [System.Collections.IDictionary]) {
        foreach ($k in @($Node.Keys)) { if ([string]$k -eq $Name) { return $Node[$k] } }
        return $null
    }
    $prop = $Node.PSObject.Properties[$Name]
    if ($null -ne $prop) { return $prop.Value }
    return $null
}

function Invoke-ExternalWorkspaceExecution {
    param([string]$RepoRoot, [string]$JobId, $Rec)
    $mismatchDeclared = $null
    $mismatchObserved = $null
    $fail = {
        param([string]$Reason, [string]$ReportRel, [string]$Notice = '')
        # DISPATCH-056: do not stamp intake_status. The marker is resolved as Stage execution.
        # A deliverable that exists is moved, not deleted. Path lists are mismatch-only.
        $patch = @{
            lifecycle                     = 'FAILED'
            reason                        = $Reason
            failed_notified               = $false
            post_approval_failure_stage   = 'execution'
        }
        if (-not [string]::IsNullOrWhiteSpace($Notice)) {
            $noticeLine = (($Notice -split '\r?\n', 2)[0]).Trim()
            if ($noticeLine.Length -gt 400) { $noticeLine = $noticeLine.Substring(0, 400) }
            $patch['failure_notice'] = $noticeLine
        }
        if (-not [string]::IsNullOrWhiteSpace($ReportRel)) {
            $full = Join-Path $RepoRoot ($ReportRel -replace '/', '\')
            if (Test-Path -LiteralPath $full -PathType Leaf) {
                $destDir = Join-Path $RepoRoot '.pipeline-local\failed-deliverables'
                if (-not (Test-Path -LiteralPath $destDir)) {
                    New-Item -ItemType Directory -Force -Path $destDir | Out-Null
                }
                $dest = Join-Path $destDir ($JobId + '.md')
                $sha = [System.Security.Cryptography.SHA256]::Create()
                try {
                    $bytes = [System.IO.File]::ReadAllBytes($full)
                    $hash = $sha.ComputeHash($bytes)
                    $sb = New-Object System.Text.StringBuilder
                    foreach ($b in $hash) { [void]$sb.AppendFormat('{0:x2}', $b) }
                    $patch['failed_deliverable_sha256'] = $sb.ToString()
                }
                finally { $sha.Dispose() }
                if (Test-Path -LiteralPath $dest) { Remove-Item -LiteralPath $dest -Force }
                Move-Item -LiteralPath $full -Destination $dest
                $patch['failed_deliverable_local_path'] = '.pipeline-local/failed-deliverables/' + $JobId + '.md'
            }
        }
        if ($Reason -eq 'EXTERNAL_CHANGE_EVIDENCE_MISMATCH' -and $null -ne $mismatchDeclared -and $null -ne $mismatchObserved) {
            $patch['external_declared_paths'] = $mismatchDeclared
            $patch['external_observed_paths'] = $mismatchObserved
        }
        [void](Save-JobPostApprovalContinuationPatch -RepoRoot $RepoRoot -JobId $JobId -Rec $Rec -Patch $patch)
        return [pscustomobject]@{
            Status = 'FAILED'; Reason = $Reason; JobId = $JobId
            Claimed = $true; ActionTaken = $true; RunnerStarted = $false
        }
    }
    if (-not (Get-Command Get-LiveJobInboxSha256 -ErrorAction SilentlyContinue)) { return (& $fail 'LIVE_HASH_HELPER_MISSING' '') }
    $live = Get-LiveJobInboxSha256 -RepoRoot $RepoRoot -JobId $JobId
    if (-not $live.Ok) { return (& $fail ([string]$live.Reason) '') }
    $full = Join-Path $RepoRoot (($live.Path -replace '/', '\'))
    $paperText = [System.IO.File]::ReadAllText($full)
    $map = Get-ExternalWorkspaceFrontMatter $paperText
    $reg = Read-ExternalWorkspaceRegistration -RepoRoot $RepoRoot -Map $map -PaperText $paperText -AllowMissingProtected
    if (-not $reg.Ok) { return (& $fail ([string]$reg.Reason) '') }
    $paper = Test-ExternalWorkspacePaper -RepoRoot $RepoRoot -Map $map -Registration $reg
    if (-not $paper.Ok) { return (& $fail ([string]$paper.Reason) '') }
    $reportRel = [string]$paper.ReportRel
    $approved = $false
    if (Get-Command Get-GitHubResidentDispatchExecutionGateDecision -ErrorAction SilentlyContinue) {
        $decision = Get-GitHubResidentDispatchExecutionGateDecision -RepoRoot $RepoRoot -JobId $JobId -ContentSha256 ([string]$live.Sha256)
        $approved = ([string]$decision.Kind -eq 'APPROVED')
    }
    elseif ((Get-Command Read-ApprovalState -ErrorAction SilentlyContinue) -and (Get-Command Get-ApprovalStatePath -ErrorAction SilentlyContinue)) {
        $st = Read-ApprovalState -Path (Get-ApprovalStatePath -Repo $RepoRoot)
        if ($null -ne $st -and $null -ne $st.jobs -and $st.jobs.ContainsKey($JobId)) {
            $row = $st.jobs[$JobId]
            $rowMap = ConvertTo-ExternalWorkspaceHashtable $row
            $status = [string]$rowMap['status']
            $decisionName = ([string]$rowMap['decision']).ToLowerInvariant()
            $used = ($rowMap['used'] -eq $true -or [string]$rowMap['used'] -in @('True', 'true', '1'))
            $bound = ([string]$rowMap['job_sha256']).Trim().ToLowerInvariant()
            $approved = ($used -and $decisionName -eq 'approve' -and $status -in @('APPROVED', 'COMPLETED') -and $bound -eq ([string]$live.Sha256).Trim().ToLowerInvariant())
        }
    }
    else {
        return [pscustomobject]@{
            Status = 'WAITING'; Reason = 'EXECUTION_GATE_HELPER_MISSING'; JobId = $JobId
            Claimed = $false; ActionTaken = $false; RunnerStarted = $false
        }
    }
    if (-not $approved) {
        return [pscustomobject]@{
            Status = 'WAITING'; Reason = 'EXECUTION_GATE_NOT_APPROVED'; JobId = $JobId
            Claimed = $false; ActionTaken = $false; RunnerStarted = $false
        }
    }
    $beforeHashes = Get-ExternalWorkspaceProtectedHashes -Paths ([string[]]$reg.ProtectedFiles)
    if (-not $beforeHashes.Ok) { return (& $fail 'PROTECTED_FILE_MISSING' '') }
    $beforeEvidence = Get-ExternalWorkspaceEvidenceSnapshot -Root ([string]$reg.Root) -Entries $paper.Entries
    if (Get-Command Set-SingleJobExecutionScope -ErrorAction SilentlyContinue) {
        $scope = Set-SingleJobExecutionScope -JobId $JobId -ExpectedLiveContentHash ([string]$live.Sha256)
        if (-not $scope.Ok) { return (& $fail ([string]$scope.Reason) '') }
    }
    if (-not (Get-Command Start-AgentAdapterTask -ErrorAction SilentlyContinue)) { return (& $fail 'AGENT_ADAPTER_MISSING' '') }
    if (Get-Command Initialize-AgentAdapterSpool -ErrorAction SilentlyContinue) { Initialize-AgentAdapterSpool $RepoRoot | Out-Null }
    $bind = Resolve-JobPostApprovalContinuationExpectedRepo -RepoRoot $RepoRoot
    if (-not $bind.Ok) { return (& $fail ([string]$bind.Reason) '') }
    $requestId = ('ext' + [guid]::NewGuid().ToString('n'))
    $attemptId = ('att-' + [guid]::NewGuid().ToString('n'))
    $reportAbs = Get-ExternalWorkspaceFullPath (Join-Path $RepoRoot ($reportRel -replace '/', '\'))
    $req = @{
        schema_version = 1
        operation = 'START_TASK'
        request_id = $requestId
        attempt_id = $attemptId
        job_id = $JobId
        repo = [string]$bind.Repo
        workspace_ref = $RepoRoot
        job_source_rel = ('jobs/inbox/' + $JobId + '.md')
        job_sha256 = [string]$live.Sha256
        capability_class = 'bounded_edit'
        edit_scope = @{ allow_paths = @($reportRel) }
        timeout_sec = 600
        preferred_adapter_id = [string]$paper.PreferredAdapter
        external_allow_paths = @($paper.ExternalAllowPaths)
        external_report_abs = $reportAbs
        external_report_rel = $reportRel
    }
    if (-not [string]::IsNullOrWhiteSpace([string]$paper.IntakeModel)) { $req['intake_model'] = [string]$paper.IntakeModel }
    $started = Start-AgentAdapterTask -Request $req -RepoRoot $RepoRoot
    $coreStatus = [string](Get-ExternalWorkspaceDictValue $started 'status')
    if ($coreStatus -ne 'SUCCEEDED') {
        $why = [string](Get-ExternalWorkspaceDictValue $started 'reason')
        if ([string]::IsNullOrWhiteSpace($why)) { $why = 'AGENT_START_FAILED' }
        return (& $fail $why $reportRel)
    }
    $mid = Get-ExternalWorkspaceDictValue $started 'result'
    $taskStatus = [string](Get-ExternalWorkspaceDictValue $mid 'task_status')
    $payload = Get-ExternalWorkspaceDictValue $mid 'result'
    if ($taskStatus -ne 'SUCCEEDED') {
        $why = [string](Get-ExternalWorkspaceDictValue $payload 'summary')
        if ([string]::IsNullOrWhiteSpace($why)) { $why = $taskStatus }
        $notice = ''
        if ($why -eq 'MODEL_UNAVAILABLE') {
            $diag = Get-ExternalWorkspaceDictValue $payload 'diagnostics'
            $notice = [string](Get-ExternalWorkspaceDictValue $diag 'refusal_line')
            if ([string]::IsNullOrWhiteSpace($notice)) {
                $notice = [string](Get-ExternalWorkspaceDictValue $diag 'detail')
            }
        }
        return (& $fail $why $reportRel $notice)
    }
    $afterHashes = Get-ExternalWorkspaceProtectedHashes -Paths ([string[]]$reg.ProtectedFiles)
    if (-not $afterHashes.Ok) { return (& $fail 'PROTECTED_PATH_CHANGED' $reportRel) }
    foreach ($key in @($beforeHashes.Hashes.Keys)) {
        $prior = [string]$beforeHashes.Hashes[$key]
        $after = ''
        if ($afterHashes.Hashes.ContainsKey($key)) { $after = [string]$afterHashes.Hashes[$key] }
        if ($prior -ne $after) { return (& $fail 'PROTECTED_PATH_CHANGED' $reportRel) }
    }
    $cloneChanged = Get-ExternalWorkspaceValueList (Get-ExternalWorkspaceDictValue $payload 'changed_paths')
    $externalRaw = Get-ExternalWorkspaceDictValue $payload 'external_changed_paths'
    $externalChanged = Get-ExternalWorkspaceValueList $externalRaw
    $reportNorm = $reportRel.ToLowerInvariant()
    if ($cloneChanged.Count -ne 1 -or ([string]$cloneChanged[0]).Trim().Replace('\', '/').ToLowerInvariant() -ne $reportNorm) {
        return (& $fail 'SCOPE_VIOLATION' $reportRel)
    }
    foreach ($extRel in $externalChanged) {
        if (-not (Test-ExternalWorkspaceExternalScope -Rel $extRel -Entries $paper.Entries)) {
            return (& $fail 'SCOPE_VIOLATION' $reportRel)
        }
    }
    $observed = Get-ExternalWorkspaceObservedChanges -Root ([string]$reg.Root) -Entries $paper.Entries -Before $beforeEvidence
    if (-not (Test-ExternalWorkspacePathSetsEqual -Left $observed -Right $externalChanged)) {
        $declaredFlat = New-Object System.Collections.Generic.List[string]
        $observedFlat = New-Object System.Collections.Generic.List[string]
        foreach ($declaredPath in $externalChanged) { [void]$declaredFlat.Add([string]$declaredPath) }
        foreach ($observedPath in $observed) { [void]$observedFlat.Add([string]$observedPath) }
        $mismatchDeclared = $declaredFlat.ToArray()
        $mismatchObserved = $observedFlat.ToArray()
        return (& $fail 'EXTERNAL_CHANGE_EVIDENCE_MISMATCH' $reportRel)
    }
    if (-not (Test-Path -LiteralPath $reportAbs -PathType Leaf)) { return (& $fail 'SCOPE_VIOLATION' '') }
    if (-not (Get-Command Get-FixedOperationPorcelainPaths -ErrorAction SilentlyContinue)) { return (& $fail 'PORCELAIN_HELPER_MISSING' $reportRel) }
    $porcelain = Get-FixedOperationPorcelainPaths $RepoRoot
    if ($null -eq $porcelain -or -not (Test-ExternalWorkspacePathSetsEqual -Left $porcelain -Right ([string[]]@($reportRel)))) {
        return (& $fail 'SCOPE_VIOLATION' $reportRel)
    }
    $handoff = Invoke-FixedOperationReadyHandoff -RepoRoot $RepoRoot -JobId $JobId -AllowPaths @($reportRel) -LiveSha ([string]$live.Sha256)
    if (-not $handoff.Ok) {
        if ([bool]$handoff.Created) { Remove-Item -LiteralPath ([string]$handoff.ReportPath) -Force -ErrorAction SilentlyContinue }
        return (& $fail ([string]$handoff.Reason) $reportRel)
    }
    $afterPark = Get-FixedOperationPorcelainPaths $RepoRoot
    $readyRel = [string]$handoff.ReportRel
    if ($null -eq $afterPark -or -not (Test-ExternalWorkspacePathSetsEqual -Left $afterPark -Right ([string[]]@($reportRel, $readyRel)))) {
        Remove-Item -LiteralPath ([string]$handoff.ReportPath) -Force -ErrorAction SilentlyContinue
        return (& $fail 'SCOPE_VIOLATION' $reportRel)
    }
    $parkedAt = (Get-Date).ToString('o')
    try {
        $delivFp = ''
        if (Get-Command Get-JobPostApprovalDeliverableFingerprint -ErrorAction SilentlyContinue) {
            $delivFp = Get-JobPostApprovalDeliverableFingerprint -RepoRoot $RepoRoot -Paths @($reportRel) -ReadyRel $readyRel
        }
        [void](Save-JobPostApprovalContinuationPatch -RepoRoot $RepoRoot -JobId $JobId -Rec $Rec -Patch @{
                lifecycle = 'AWAITING_PUBLICATION_DECISION'
                post_approval_report_rel = $readyRel
                post_approval_ready_fingerprint = [string]$handoff.Fingerprint
                post_approval_deliverable_fingerprint = $delivFp
                post_approval_publication_reason = [string]$handoff.PublicationReason
                post_approval_parked_at = $parkedAt
                changed_paths = @($reportRel)
                external_changed_paths = @($externalChanged)
                protected_verification = 'UNCHANGED'
                allow_paths = @($reportRel)
                reason = ''
            })
    }
    catch {
        Remove-Item -LiteralPath ([string]$handoff.ReportPath) -Force -ErrorAction SilentlyContinue
        return (& $fail 'PARK_RECORD_FAILED' $reportRel)
    }
    $autoDone = [pscustomobject]@{ Ok = $false }
    if (Get-Command Invoke-FixedOperationAutoPublication -ErrorAction SilentlyContinue) {
        $autoDone = Invoke-FixedOperationAutoPublication -RepoRoot $RepoRoot -JobId $JobId `
            -Fingerprint ([string]$handoff.Fingerprint) -LiveSha ([string]$live.Sha256) `
            -ReportRel $readyRel -Auto ([bool]$paper.PublicationAuto)
    }
    if (Get-Command Send-FixedOperationParkNotice -ErrorAction SilentlyContinue) {
        Send-FixedOperationParkNotice -RepoRoot $RepoRoot -JobId $JobId `
            -PublicationReason ([string]$handoff.PublicationReason) -Auto:([bool]$autoDone.Ok)
    }
    Write-Host ("POST_APPROVAL_PARKED job={0} reason={1} report={2}" -f $JobId, [string]$handoff.PublicationReason, $readyRel)
    return [pscustomobject]@{
        Status = 'PARKED'; Reason = [string]$handoff.PublicationReason; JobId = $JobId
        Claimed = $true; ActionTaken = $true; RunnerStarted = $false
        ReportRel = $readyRel
    }
}

function Test-ExternalWorkspacePublicationCandidate {
    param([string]$RepoRoot, [string]$JobId)
    if (-not (Get-Command Get-LiveJobInboxSha256 -ErrorAction SilentlyContinue)) { return $false }
    $live = Get-LiveJobInboxSha256 -RepoRoot $RepoRoot -JobId $JobId
    if (-not $live.Ok) { return $false }
    $full = Join-Path $RepoRoot (($live.Path -replace '/', '\'))
    if (-not (Test-Path -LiteralPath $full)) { return $false }
    $map = Get-ExternalWorkspaceFrontMatter ([System.IO.File]::ReadAllText($full))
    return ($map.ContainsKey('type') -and [string]$map['type'] -in @('external_workspace_poc', 'external_script_poc'))
}

function Test-ExternalWorkspacePublicationPreconditions {
    param([string]$RepoRoot, [string]$JobId, $Rec)
    $fail = {
        param([string]$Reason)
        return [pscustomobject]@{
            Ok = $false; Reason = $Reason; LiveSha = ''; AllowPaths = @(); ExpectedBaseSha = ''
            CanonicalTip = ''; ChangedPaths = @(); ApprovalUsed = $false; Lifecycle = ''
        }
    }
    if (-not (Test-ExternalWorkspacePublicationCandidate -RepoRoot $RepoRoot -JobId $JobId)) {
        return (& $fail 'EXTERNAL_WORKSPACE_NOT_CANDIDATE')
    }
    $live = Get-LiveJobInboxSha256 -RepoRoot $RepoRoot -JobId $JobId
    if (-not $live.Ok) { return (& $fail ([string]$live.Reason)) }
    $liveSha = [string]$live.Sha256
    $booked = [string](Get-JobIntakeRecProp $Rec 'content_sha256')
    if ($booked.Trim().ToLowerInvariant() -ne $liveSha.Trim().ToLowerInvariant()) { return (& $fail 'INTAKE_HASH_MISMATCH') }
    $auth = Test-JobPostApprovalTrustedApproved -RepoRoot $RepoRoot -JobId $JobId -LiveSha $liveSha
    if (-not $auth.Ok) { return (& $fail ([string]$auth.Reason)) }
    $recordedFp = [string](Get-JobIntakeRecProp $Rec 'post_approval_ready_fingerprint')
    if ([string]::IsNullOrWhiteSpace($recordedFp)) { return (& $fail 'READY_FINGERPRINT_MISSING') }
    $reportRel = [string](Get-JobIntakeRecProp $Rec 'post_approval_report_rel')
    $preferred = Get-JobPostApprovalReadyReportRel -JobId $JobId
    if ((Get-JobPostApprovalNormalizedRel $reportRel).ToLowerInvariant() -ne (Get-JobPostApprovalNormalizedRel $preferred).ToLowerInvariant()) {
        return (& $fail 'READY_FINGERPRINT_MISMATCH')
    }
    $reportFull = Join-Path $RepoRoot ($reportRel -replace '/', '\')
    $fpNow = Get-JobPostApprovalReadyFingerprint -RepoRoot $RepoRoot -JobId $JobId -ReportPath $reportFull
    if (-not $fpNow.Ok) { return (& $fail ([string]$fpNow.Reason)) }
    if ($fpNow.Fingerprint.Trim().ToLowerInvariant() -ne $recordedFp.Trim().ToLowerInvariant()) {
        return (& $fail 'READY_FINGERPRINT_MISMATCH')
    }
    $paperText = [System.IO.File]::ReadAllText((Join-Path $RepoRoot (($live.Path -replace '/', '\'))))
    $map = Get-ExternalWorkspaceFrontMatter $paperText
    $reg = Read-ExternalWorkspaceRegistration -RepoRoot $RepoRoot -Map $map -PaperText $paperText
    if (-not $reg.Ok) { return (& $fail ([string]$reg.Reason)) }
    $isScript = ($map.ContainsKey('type') -and [string]$map['type'] -eq 'external_script_poc')
    $paper = Test-ExternalWorkspacePaper -RepoRoot $RepoRoot -Map $map -Registration $reg -AllowExistingReport -ForScript:$isScript
    if (-not $paper.Ok) { return (& $fail ([string]$paper.Reason)) }
    $changedRaw = $null
    if ($Rec -is [System.Collections.IDictionary]) {
        foreach ($k in @($Rec.Keys)) { if ([string]$k -eq 'changed_paths') { $changedRaw = $Rec[$k] } }
    }
    elseif ($null -ne $Rec.PSObject.Properties['changed_paths']) { $changedRaw = $Rec.changed_paths }
    $changed = Get-ExternalWorkspaceValueList $changedRaw
    $reportPath = [string]$paper.ReportRel
    if (@($changed).Count -ne 1 -or ([string]$changed[0]).Trim().Replace('\', '/').ToLowerInvariant() -ne $reportPath.ToLowerInvariant()) {
        return (& $fail 'SCOPE_VIOLATION')
    }
    $allow = @($reportPath, $preferred)
    $expectedBind = Resolve-JobPostApprovalContinuationExpectedRepo -RepoRoot $RepoRoot
    if (-not $expectedBind.Ok) { return (& $fail ('BINDING_' + [string]$expectedBind.Reason)) }
    $readyText = [System.IO.File]::ReadAllText($reportFull)
    $parsed = Parse-ReadyForFinalizeReport -ReportText $readyText -ExpectedJobId $JobId `
        -ExpectedWorkspace $RepoRoot -ExpectedRepo ([string]$expectedBind.Repo)
    if (-not $parsed.Ok) { return (& $fail ('READY_' + [string]$parsed.Reason)) }
    $expectedBase = ''
    if ($null -ne $parsed.Data -and $null -ne $parsed.Data['expected_base_sha']) {
        $expectedBase = [string]$parsed.Data['expected_base_sha']
    }
    if ([string]::IsNullOrWhiteSpace($expectedBase)) { return (& $fail 'EXPECTED_BASE_MISSING') }
    $canon = Get-JobPostApprovalCanonicalPublicationTipSha -RepoRoot $RepoRoot
    if (-not $canon.Ok) { return (& $fail ([string]$canon.Reason)) }
    if ($canon.Sha.Trim().ToLowerInvariant() -ne $expectedBase.Trim().ToLowerInvariant()) {
        # DISPATCH-055: the finalizer's install-only rule is the early gate.
        # ExpectedBaseSha stays the READY value. A refusal stays BASE_SHA_DRIFT (wait).
        $drift = $null
        $baseSha = $expectedBase.Trim().ToLowerInvariant()
        $tipSha = $canon.Sha.Trim().ToLowerInvariant()
        if (Get-Command Test-FinalizerInstallOnlyBaseDrift -ErrorAction SilentlyContinue) {
            $drift = Test-FinalizerInstallOnlyBaseDrift -RepoRoot $RepoRoot `
                -ExpectedBaseSha $baseSha -TipSha $tipSha -CanonicalTipSha $tipSha
        }
        $accepted = ($null -ne $drift -and [bool]$drift.Ok -and [bool]$drift.Accepted)
        if (-not $accepted) {
            $paths = @()
            if ($null -ne $drift -and $null -ne $drift.PSObject.Properties['NonBenignPaths']) {
                $paths = @($drift.NonBenignPaths)
            }
            return [pscustomobject]@{
                Ok = $false; Reason = 'BASE_SHA_DRIFT'; LiveSha = ''; AllowPaths = @(); ExpectedBaseSha = ''
                CanonicalTip = ''; ChangedPaths = @(); ApprovalUsed = $false; Lifecycle = ''
                NonBenignPaths = @($paths)
            }
        }
    }
    $life = [string](Get-JobIntakeRecProp $Rec 'lifecycle')
    return [pscustomobject]@{
        Ok = $true; Reason = ''; LiveSha = $liveSha
        AllowPaths = @($allow)
        ExpectedBaseSha = $expectedBase.Trim().ToLowerInvariant()
        CanonicalTip = [string]$canon.Sha
        ChangedPaths = @($changed)
        ApprovalUsed = [bool]$auth.Used
        Lifecycle = $life
    }
}

# DISPATCH-060 external script jobs. The paper names one script under the registered root,
# pinned by SHA-256. The interpreter comes only from the reserved catalog entry script.runner.
$script:ExternalScriptResultMaxBytes = 16384
$script:ExternalScriptLogMaxChars = 32768
$script:ExternalScriptSummaryMaxChars = 500
$script:ExternalScriptListMax = 64
$script:ExternalScriptFieldMax = 32
$script:ExternalScriptPaperKeysRefused = @('operation', 'operation_args', 'intake_preferred_adapter')

function Get-ExternalScriptWorkDir([string]$RepoRoot, [string]$JobId) {
    $safe = ($JobId -replace '[^A-Za-z0-9._-]', '')
    return (Join-Path $RepoRoot ('.pipeline-local\external-scripts\' + $safe))
}

function Test-ExternalScriptArgs([string]$Raw) {
    $bad = { param([string]$Reason) return [pscustomobject]@{ Ok = $false; Reason = $Reason; Args = $null } }
    if ($Raw.Contains([string][char]10) -or $Raw.Contains([string][char]13)) { return (& $bad 'OP_ARGS_NOT_OBJECT') }
    if ([System.Text.Encoding]::UTF8.GetByteCount($Raw) -gt $script:FixedOperationArgsMaxBytes) { return (& $bad 'OP_ARGS_TOO_LARGE') }
    $obj = $null
    try { $obj = $Raw | ConvertFrom-Json } catch { return (& $bad 'OP_ARGS_NOT_OBJECT') }
    if ($null -eq $obj -or $obj -isnot [System.Management.Automation.PSCustomObject]) { return (& $bad 'OP_ARGS_NOT_OBJECT') }
    $map = @{}
    foreach ($p in @($obj.PSObject.Properties)) {
        $k = [string]$p.Name
        $v = $p.Value
        if (Test-FixedOperationForbiddenKey $k) { return (& $bad 'OP_ARGS_FORBIDDEN_KEY') }
        if ($k -cnotmatch $script:FixedOperationNamePattern) { return (& $bad 'SCRIPT_ARGS_BAD_KEY') }
        if ($null -eq $v) { return (& $bad 'OP_WRONG_TYPE') }
        $kind = Get-FixedOperationJsonNumberKind $v
        if ($kind -eq 'string') {
            $chk = Test-FixedOperationScalarValue -Value $v -Spec @{ type = 'string' } -Kind 'arg'
            if (-not $chk.Ok) { return (& $bad ([string]$chk.Reason)) }
        }
        elseif ($kind -notin @('int', 'number', 'bool')) { return (& $bad 'OP_WRONG_TYPE') }
        $map[$k] = $v
    }
    return [pscustomobject]@{ Ok = $true; Reason = ''; Args = $map }
}

function Test-ExternalScriptPaper {
    param(
        [string]$RepoRoot,
        [hashtable]$Map = $null,
        [string]$PaperText = '',
        $Registration = $null,
        [switch]$AllowExistingReport,
        [string]$SwitchHome = ''
    )
    $bad = { param([string]$Reason) return [pscustomobject]@{ Ok = $false; Reason = $Reason; Eligible = $false } }
    if (-not (Get-Command Test-FixedOperationForbiddenKey -ErrorAction SilentlyContinue) -or -not (Get-Command Get-FixedOperationScriptRunner -ErrorAction SilentlyContinue)) {
        return (& $bad 'OP_CATALOG_HELPER_MISSING')
    }
    if ($null -eq $Map) { $Map = Get-ExternalWorkspaceFrontMatter $PaperText }
    foreach ($k in @($Map.Keys)) {
        $name = [string]$k
        if ($name -in $script:ExternalScriptPaperKeysRefused -or (Test-FixedOperationForbiddenKey $name)) {
            return (& $bad 'SCRIPT_FIELD_FORBIDDEN')
        }
    }
    if ($null -eq $Registration) {
        $Registration = Read-ExternalWorkspaceRegistration -RepoRoot $RepoRoot -Map $Map -PaperText $PaperText -SwitchHome $SwitchHome
    }
    $base = Test-ExternalWorkspacePaper -RepoRoot $RepoRoot -Map $Map -Registration $Registration -AllowExistingReport:$AllowExistingReport -ForScript -SwitchHome $SwitchHome
    if (-not $base.Ok) { return $base }
    $relRaw = ''
    if ($Map.ContainsKey('script_rel_path')) { $relRaw = [string]$Map['script_rel_path'] }
    if ([string]::IsNullOrWhiteSpace($relRaw)) { return (& $bad 'SCRIPT_PATH_MISSING') }
    $tok = Test-ExternalWorkspaceRelativeToken $relRaw
    if (-not $tok.Ok) { return (& $bad ([string]$tok.Reason -replace '^EXTERNAL_ALLOW_', 'SCRIPT_PATH_')) }
    $rootFull = [string]$Registration.Root
    $scriptFull = Get-ExternalWorkspaceFullPath (Join-Path $rootFull (([string]$tok.Rel) -replace '/', '\'))
    if (-not (Test-ExternalWorkspacePathInside -Parent $rootFull -Child $scriptFull)) { return (& $bad 'SCRIPT_PATH_ESCAPE') }
    $sha = ''
    if ($Map.ContainsKey('script_sha256')) { $sha = ([string]$Map['script_sha256']).Trim() }
    if ($sha -notmatch '^[0-9A-Fa-f]{64}$') { return (& $bad 'SCRIPT_SHA256_INVALID') }
    if (-not $Map.ContainsKey('script_args')) { return (& $bad 'OP_ARGS_NOT_OBJECT') }
    $argsRaw = [string]$Map['script_args']
    $argChk = Test-ExternalScriptArgs $argsRaw
    if (-not $argChk.Ok) { return (& $bad ([string]$argChk.Reason)) }
    $timeoutRaw = ''
    if ($Map.ContainsKey('script_timeout_sec')) { $timeoutRaw = ([string]$Map['script_timeout_sec']).Trim() }
    $timeout = 0
    if ($timeoutRaw -notmatch '^[0-9]{1,5}$' -or -not [int]::TryParse($timeoutRaw, [ref]$timeout) -or $timeout -lt 10 -or $timeout -gt 10800) {
        return (& $bad 'SCRIPT_TIMEOUT_INVALID')
    }
    $runner = Get-FixedOperationScriptRunner -RepoRoot $RepoRoot
    if (-not $runner.Ok) { return (& $bad ([string]$runner.Reason)) }
    return [pscustomobject]@{
        Ok = $true; Reason = ''; Eligible = $true
        PreferredAdapter = ''
        AllowPaths = @($base.AllowPaths)
        ExternalAllowPaths = [string[]]@($base.ExternalAllowPaths)
        Entries = @($base.Entries)
        ReportRel = [string]$base.ReportRel
        ScriptRel = [string]$tok.Rel
        ScriptFull = $scriptFull
        ScriptSha256 = $sha.ToLowerInvariant()
        ArgsRaw = $argsRaw
        Args = $argChk.Args
        TimeoutSec = $timeout
        RunnerPath = [string]$runner.Executable
        PublicationAuto = [bool]$base.PublicationAuto
    }
}

function Test-ExternalScriptIntake {
    param([hashtable]$Map, [string]$RepoRoot, [string]$RawContent = '')
    return (Test-ExternalScriptPaper -RepoRoot $RepoRoot -Map $Map -PaperText $RawContent)
}

function Build-ExternalScriptApprovalSummary {
    param([string]$RepoRoot, [string]$PaperText, [string]$JobId, [string]$SwitchHome = '')
    $map = Get-ExternalWorkspaceFrontMatter $PaperText
    $reg = Read-ExternalWorkspaceRegistration -RepoRoot $RepoRoot -Map $map -PaperText $PaperText -SwitchHome $SwitchHome
    if (-not $reg.Ok) { return [pscustomobject]@{ Ok = $false; Reason = [string]$reg.Reason; Summary = '' } }
    $paper = Test-ExternalScriptPaper -RepoRoot $RepoRoot -Map $map -Registration $reg
    if (-not $paper.Ok) { return [pscustomobject]@{ Ok = $false; Reason = [string]$paper.Reason; Summary = '' } }
    $summary = Build-ExternalApprovalSummaryText -Registration $reg -PublicationAuto:([bool]$paper.PublicationAuto) -PaperText $PaperText
    return [pscustomobject]@{ Ok = $true; Reason = ''; Summary = $summary }
}

function Get-ExternalScriptStreamSha256([System.IO.Stream]$Stream) {
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try { return (([System.BitConverter]::ToString($sha.ComputeHash($Stream))).Replace('-', '').ToLowerInvariant()) }
    finally { $sha.Dispose() }
}

function Test-ExternalScriptFileHash {
    param([string]$Path, [string]$Expected)
    if ([string]::IsNullOrWhiteSpace($Path) -or -not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        return [pscustomobject]@{ Ok = $false; Reason = 'SCRIPT_MISSING'; Sha256 = '' }
    }
    $got = Get-ExternalWorkspaceFileSha256 $Path
    if ($got -ne $Expected.Trim().ToLowerInvariant()) {
        return [pscustomobject]@{ Ok = $false; Reason = 'SCRIPT_HASH_MISMATCH'; Sha256 = $got }
    }
    return [pscustomobject]@{ Ok = $true; Reason = ''; Sha256 = $got }
}

function Limit-ExternalScriptLogText([string]$Text) {
    if ($null -eq $Text) { return '' }
    if ($Text.Length -le $script:ExternalScriptLogMaxChars) { return $Text }
    return ($Text.Substring(0, $script:ExternalScriptLogMaxChars) + "`n[truncated]")
}

function Get-ExternalScriptTaskText($Task) {
    try {
        if ($null -ne $Task -and $Task.Wait(5000)) { return [string]$Task.Result }
    }
    catch { }
    return '[unavailable]'
}

function ConvertTo-KilledProcessIdList($Value) {
    # DISPATCH-066. Flatten a JSON id list without treating a one-element array as its type name.
    $ids = New-Object System.Collections.Generic.List[int]
    if ($null -eq $Value) { return [int[]]@() }
    $pending = New-Object System.Collections.Generic.Queue[object]
    $pending.Enqueue($Value)
    while ($pending.Count -gt 0) {
        $item = $pending.Dequeue()
        if ($null -eq $item) { continue }
        if ($item -is [string]) {
            foreach ($part in ([string]$item -split ',')) {
                $parsed = 0
                if ([int]::TryParse($part.Trim(), [ref]$parsed) -and $parsed -gt 0) { [void]$ids.Add($parsed) }
            }
            continue
        }
        if ($item -is [System.Collections.IEnumerable]) {
            foreach ($inner in @($item)) { $pending.Enqueue($inner) }
            continue
        }
        $parsed = 0
        if ([int]::TryParse([string]$item, [ref]$parsed) -and $parsed -gt 0) { [void]$ids.Add($parsed) }
    }
    return [int[]]$ids.ToArray()
}

function Test-StartedProcessIdentity([int]$ProcessId, [int]$ParentId, $Created) {
    # The pid was chosen by ancestry. Kill it only while that same process still has the snapshotted parent and creation time.
    if ($ProcessId -le 4 -or $null -eq $Created) { return $false }
    $row = $null
    try { $row = @(Get-CimInstance -ClassName Win32_Process -Filter ('ProcessId=' + $ProcessId) -ErrorAction Stop) } catch { return $false }
    if ($row.Count -ne 1) { return $false }
    $parentNow = 0
    try { $parentNow = [int]$row[0].ParentProcessId } catch { return $false }
    if ($parentNow -ne $ParentId) { return $false }
    if ($null -eq $row[0].CreationDate) { return $false }
    $delta = [Math]::Abs(([datetime]$row[0].CreationDate - [datetime]$Created).TotalSeconds)
    return ($delta -lt 2)
}

function Stop-StartedProcessTree([System.Diagnostics.Process]$Process) {
    # DISPATCH-066. One Win32_Process snapshot, walked by ParentProcessId from the started process. Then kill that set.
    $rootId = 0
    try { $rootId = [int]$Process.Id } catch { return [int[]]@() }
    $snapshot = @{}
    $descendants = [int[]]@()
    try {
        foreach ($row in @(Get-CimInstance -ClassName Win32_Process -ErrorAction Stop)) {
            $procId = 0
            $parentId = 0
            try { $procId = [int]$row.ProcessId } catch { continue }
            try { $parentId = [int]$row.ParentProcessId } catch { $parentId = 0 }
            $created = $null
            try { if ($null -ne $row.CreationDate) { $created = [datetime]$row.CreationDate } } catch { $created = $null }
            $snapshot[$procId] = @{ ParentId = $parentId; Created = $created }
        }
        $children = @{}
        foreach ($procId in @($snapshot.Keys)) {
            $parentId = [int]$snapshot[$procId].ParentId
            if (-not $children.ContainsKey($parentId)) { $children[$parentId] = New-Object System.Collections.Generic.List[int] }
            [void]$children[$parentId].Add([int]$procId)
        }
        $found = New-Object System.Collections.Generic.List[int]
        $seen = @{}
        $pending = New-Object System.Collections.Generic.Queue[int]
        $pending.Enqueue($rootId)
        $seen[$rootId] = $true
        while ($pending.Count -gt 0) {
            $current = [int]$pending.Dequeue()
            if (-not $children.ContainsKey($current)) { continue }
            foreach ($childId in @($children[$current])) {
                $child = [int]$childId
                if ($seen.ContainsKey($child) -or $child -le 4 -or $child -eq $PID) { continue }
                $seen[$child] = $true
                [void]$found.Add($child)
                $pending.Enqueue($child)
            }
        }
        $descendants = [int[]]$found.ToArray()
    }
    catch { $descendants = [int[]]@() }
    # Stop the started process first. A console host that Windows attached exits with it and is not a leftover.
    # Descendants snapshotted above that are still alive are the ones a later job must not inherit.
    try { $Process.Kill() } catch { }
    $killed = New-Object System.Collections.Generic.List[int]
    for ($i = @($descendants).Count - 1; $i -ge 0; $i--) {
        $child = [int]$descendants[$i]
        if (-not $snapshot.ContainsKey($child)) { continue }
        $parentId = [int]$snapshot[$child].ParentId
        if (-not (Test-StartedProcessIdentity $child $parentId $snapshot[$child].Created)) { continue }
        try {
            Stop-Process -Id $child -Force -ErrorAction Stop
            [void]$killed.Add($child)
        }
        catch { }
    }
    if ($killed.Count -eq 0) { return [int[]]@() }
    $ids = New-Object System.Collections.Generic.List[int]
    [void]$ids.Add($rootId)
    foreach ($child in @($descendants)) {
        if ($killed.Contains([int]$child)) { [void]$ids.Add([int]$child) }
    }
    return [int[]]$ids.ToArray()
}

function Invoke-ExternalScriptProcess {
    param(
        [string]$Runner,
        [string]$ScriptFull,
        [string]$ExpectedSha256,
        [string]$ArgsRaw,
        [string]$WorkDir,
        [string]$WorkingDirectory,
        [int]$TimeoutSec
    )
    $out = { param([string]$Status, [string]$Reason, [hashtable]$Extra)
        $o = [ordered]@{
            Status = $Status; Reason = $Reason; ExitCode = $null; DurationMs = 0; ExecutedAt = ''; ProcessGone = $true
            ProcessKilledAfterResult = $false; ResultGraceSec = 0
        }
        if ($null -ne $Extra) { foreach ($k in @($Extra.Keys)) { $o[$k] = $Extra[$k] } }
        return [pscustomobject]$o
    }
    if ([string]::IsNullOrWhiteSpace($Runner) -or -not [System.IO.Path]::IsPathRooted($Runner) -or -not (Test-Path -LiteralPath $Runner -PathType Leaf)) {
        return (& $out 'REJECTED' 'SCRIPT_RUNNER_MISSING' $null)
    }
    if (-not (Test-Path -LiteralPath $ScriptFull -PathType Leaf)) { return (& $out 'REJECTED' 'SCRIPT_MISSING' $null) }
    if (-not (Test-Path -LiteralPath $WorkDir)) { New-Item -ItemType Directory -Force -Path $WorkDir | Out-Null }
    $argsPath = Join-Path $WorkDir 'args.json'
    $resultPath = Join-Path $WorkDir 'result.json'
    $logPath = Join-Path $WorkDir 'run.log'
    foreach ($stale in @($argsPath, $resultPath, $logPath)) {
        if (Test-Path -LiteralPath $stale) { Remove-Item -LiteralPath $stale -Force }
    }
    $utf8 = New-Object System.Text.UTF8Encoding $false
    $lock = $null
    try {
        # The script stays open read-shared for the whole run: hashed bytes are the bytes that run.
        try {
            $lock = [System.IO.File]::Open($ScriptFull, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::Read)
        }
        catch { return (& $out 'REJECTED' 'SCRIPT_LOCK_FAILED' $null) }
        $got = Get-ExternalScriptStreamSha256 $lock
        if ($got -ne $ExpectedSha256.Trim().ToLowerInvariant()) { return (& $out 'REJECTED' 'SCRIPT_HASH_MISMATCH' $null) }
        [System.IO.File]::WriteAllText($argsPath, $ArgsRaw, $utf8)
        $argText = ''
        foreach ($one in @($ScriptFull, $argsPath, $resultPath)) {
            $q = [string]$one
            if ($q -match '[\s"]') { $q = '"' + ($q -replace '"', '\"') + '"' }
            if ($argText.Length -gt 0) { $argText += ' ' }
            $argText += $q
        }
        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = $Runner
        $psi.Arguments = $argText
        $psi.UseShellExecute = $false
        $psi.CreateNoWindow = $true
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError = $true
        $psi.WorkingDirectory = $WorkingDirectory
        $proc = New-Object System.Diagnostics.Process
        $proc.StartInfo = $psi
        $executedAt = [datetime]::UtcNow.ToString('o')
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        try { [void]$proc.Start() } catch { return (& $out 'REJECTED' 'SCRIPT_RUNNER_START_FAILED' $null) }
        $outTask = $proc.StandardOutput.ReadToEndAsync()
        $errTask = $proc.StandardError.ReadToEndAsync()
        # DISPATCH-064. Poll about every 5s. A valid result.json is the completion signal; the process then has 120s to exit.
        $pollMs = 5000
        $graceSec = 120
        $deadline = [datetime]::UtcNow.AddSeconds($TimeoutSec)
        $graceDeadline = $null
        $timedOut = $false
        $killedAfterResult = $false
        while ($true) {
            $exitedNow = $false
            try { $exitedNow = $proc.WaitForExit(0) } catch { $exitedNow = $false }
            if ($exitedNow) { break }
            $now = [datetime]::UtcNow
            if ($null -eq $graceDeadline) {
                $parsed = Test-ExternalScriptResultDocument -Path $resultPath
                if ($parsed.Ok) {
                    $graceDeadline = $now.AddSeconds($graceSec)
                    continue
                }
                if ($now -ge $deadline) { $timedOut = $true; break }
            }
            elseif ($now -ge $graceDeadline) {
                $killedAfterResult = $true
                break
            }
            $limit = $deadline
            if ($null -ne $graceDeadline) { $limit = $graceDeadline }
            $remainMs = [int][Math]::Floor(($limit - [datetime]::UtcNow).TotalMilliseconds)
            if ($remainMs -lt 1) { continue }
            try { [void]$proc.WaitForExit([Math]::Min($pollMs, $remainMs)) } catch { }
        }
        if ($timedOut -or $killedAfterResult) {
            # DISPATCH-066. The started process and the descendants snapshotted from it. No other process.
            $killedIds = @(Stop-StartedProcessTree -Process $proc)
            $gone = $false
            try { $gone = $proc.WaitForExit(5000) } catch { }
            $sw.Stop()
            $log = "stdout:`n" + (Limit-ExternalScriptLogText (Get-ExternalScriptTaskText $outTask)) + "`nstderr:`n" + (Limit-ExternalScriptLogText (Get-ExternalScriptTaskText $errTask)) + "`n"
            try { [System.IO.File]::WriteAllText($logPath, $log, $utf8) } catch { }
            if ($timedOut) {
                $timeoutExtra = @{ DurationMs = [long]$sw.ElapsedMilliseconds; ExecutedAt = $executedAt; ProcessGone = [bool]$gone }
                if ($killedIds.Count -gt 0) { $timeoutExtra['KilledProcessIds'] = [int[]]$killedIds }
                return (& $out 'FAILED' 'SCRIPT_TIMEOUT' $timeoutExtra)
            }
            $code = $null
            try { if ($proc.HasExited) { $code = [int]$proc.ExitCode } } catch { }
            try { $proc.Dispose() } catch { }
            # The kill's exit code is recorded. The result document, not that code, governs the job.
            $graceExtra = @{
                ExitCode = $code; DurationMs = [long]$sw.ElapsedMilliseconds; ExecutedAt = $executedAt; ProcessGone = [bool]$gone
                ProcessKilledAfterResult = $true; ResultGraceSec = $graceSec
            }
            if ($killedIds.Count -gt 0) { $graceExtra['KilledProcessIds'] = [int[]]$killedIds }
            return (& $out 'SUCCEEDED' '' $graceExtra)
        }
        $proc.WaitForExit()
        $sw.Stop()
        $code = [int]$proc.ExitCode
        $log = "stdout:`n" + (Limit-ExternalScriptLogText (Get-ExternalScriptTaskText $outTask)) + "`nstderr:`n" + (Limit-ExternalScriptLogText (Get-ExternalScriptTaskText $errTask)) + "`n"
        try { [System.IO.File]::WriteAllText($logPath, $log, $utf8) } catch { }
        try { $proc.Dispose() } catch { }
        $meta = @{ ExitCode = $code; DurationMs = [long]$sw.ElapsedMilliseconds; ExecutedAt = $executedAt }
        if ($code -ne 0) { return (& $out 'FAILED' 'SCRIPT_EXIT_NONZERO' $meta) }
        return (& $out 'SUCCEEDED' '' $meta)
    }
    finally {
        if ($null -ne $lock) { $lock.Dispose() }
    }
}

function Invoke-ExternalScriptTypedRun {
    param([string]$RepoRoot, [string]$JobId)
    $rej = { param([string]$Reason) return [pscustomobject]@{ Status = 'REJECTED'; Reason = $Reason; Result = @{} } }
    if ([string]::IsNullOrWhiteSpace($JobId)) { return (& $rej 'SCRIPT_JOB_ID_MISSING') }
    if (-not (Get-Command Get-LiveJobInboxSha256 -ErrorAction SilentlyContinue)) { return (& $rej 'LIVE_HASH_HELPER_MISSING') }
    $live = Get-LiveJobInboxSha256 -RepoRoot $RepoRoot -JobId $JobId
    if (-not $live.Ok) { return (& $rej ([string]$live.Reason)) }
    $paperText = [System.IO.File]::ReadAllText((Join-Path $RepoRoot (($live.Path -replace '/', '\'))))
    $map = Get-ExternalWorkspaceFrontMatter $paperText
    if (-not $map.ContainsKey('type') -or [string]$map['type'] -ne 'external_script_poc') { return (& $rej 'SCRIPT_JOB_TYPE_MISMATCH') }
    $reg = Read-ExternalWorkspaceRegistration -RepoRoot $RepoRoot -Map $map -PaperText $paperText -AllowMissingProtected
    if (-not $reg.Ok) { return (& $rej ([string]$reg.Reason)) }
    $paper = Test-ExternalScriptPaper -RepoRoot $RepoRoot -Map $map -Registration $reg
    if (-not $paper.Ok) { return (& $rej ([string]$paper.Reason)) }
    $run = Invoke-ExternalScriptProcess -Runner ([string]$paper.RunnerPath) -ScriptFull ([string]$paper.ScriptFull) `
        -ExpectedSha256 ([string]$paper.ScriptSha256) -ArgsRaw ([string]$paper.ArgsRaw) `
        -WorkDir (Get-ExternalScriptWorkDir -RepoRoot $RepoRoot -JobId $JobId) -WorkingDirectory ([string]$reg.Root) `
        -TimeoutSec ([int]$paper.TimeoutSec)
    $result = @{
        exit_code = $run.ExitCode
        duration_ms = [long]$run.DurationMs
        executed_at = [string]$run.ExecutedAt
        process_gone = [bool]$run.ProcessGone
        process_killed_after_result = [bool]$run.ProcessKilledAfterResult
        process_killed_after_result_grace_sec = [int]$run.ResultGraceSec
    }
    if ($null -ne $run.PSObject.Properties['KilledProcessIds']) {
        $killedIds = [int[]]@(ConvertTo-KilledProcessIdList $run.KilledProcessIds)
        if ($killedIds.Count -gt 0) { $result['killed_process_ids'] = $killedIds }
    }
    return [pscustomobject]@{ Status = [string]$run.Status; Reason = [string]$run.Reason; Result = $result }
}

function Get-ExternalScriptOneLine([string]$Text) {
    if ($null -eq $Text) { return '' }
    return (($Text -replace '[\r\n]+', ' ').Trim())
}

function Test-ExternalScriptResultDocument {
    param([string]$Path)
    $bad = { param([string]$Reason) return [pscustomobject]@{ Ok = $false; Reason = $Reason } }
    if ([string]::IsNullOrWhiteSpace($Path) -or -not (Test-Path -LiteralPath $Path -PathType Leaf)) { return (& $bad 'SCRIPT_RESULT_MISSING') }
    if ((Get-Item -LiteralPath $Path).Length -gt $script:ExternalScriptResultMaxBytes) { return (& $bad 'SCRIPT_RESULT_INVALID') }
    $obj = $null
    try { $obj = ([System.IO.File]::ReadAllText($Path)) | ConvertFrom-Json } catch { return (& $bad 'SCRIPT_RESULT_INVALID') }
    if ($null -eq $obj -or $obj -isnot [System.Management.Automation.PSCustomObject]) { return (& $bad 'SCRIPT_RESULT_INVALID') }
    $props = New-Object 'System.Collections.Generic.Dictionary[string,object]'
    foreach ($p in @($obj.PSObject.Properties)) { $props[[string]$p.Name] = $p.Value }
    foreach ($need in @('status', 'outcome_kind', 'summary', 'changed_paths', 'external_changed_paths', 'evidence_refs')) {
        if (-not $props.ContainsKey($need)) { return (& $bad 'SCRIPT_RESULT_INVALID') }
    }
    $status = $props['status']
    if ($status -isnot [string] -or $status -cnotin @('SUCCEEDED', 'FAILED', 'BLOCKED')) { return (& $bad 'SCRIPT_RESULT_INVALID') }
    $kind = $props['outcome_kind']
    if ($kind -isnot [string] -or $kind -cnotin @('completed_edit', 'noop', 'failed')) { return (& $bad 'SCRIPT_RESULT_INVALID') }
    if ($status -ceq 'SUCCEEDED' -and $kind -ceq 'failed') { return (& $bad 'SCRIPT_RESULT_INVALID') }
    $summary = $props['summary']
    if ($summary -isnot [string] -or $summary.Length -gt $script:ExternalScriptSummaryMaxChars) { return (& $bad 'SCRIPT_RESULT_INVALID') }
    $lists = @{}
    foreach ($listName in @('changed_paths', 'external_changed_paths', 'evidence_refs')) {
        $value = $props[$listName]
        if ($null -eq $value -or $value -isnot [System.Array] -or $value.Count -gt $script:ExternalScriptListMax) { return (& $bad 'SCRIPT_RESULT_INVALID') }
        $items = New-Object System.Collections.Generic.List[string]
        foreach ($item in $value) {
            if ($item -isnot [string] -or [string]::IsNullOrWhiteSpace($item) -or $item.Length -gt 512) { return (& $bad 'SCRIPT_RESULT_INVALID') }
            [void]$items.Add((Get-ExternalScriptOneLine $item))
        }
        $lists[$listName] = [string[]]$items.ToArray()
    }
    $fields = New-Object System.Collections.Generic.List[object]
    if ($props.ContainsKey('fields') -and $null -ne $props['fields']) {
        $fieldObj = $props['fields']
        if ($fieldObj -isnot [System.Management.Automation.PSCustomObject]) { return (& $bad 'SCRIPT_RESULT_INVALID') }
        foreach ($fp in @($fieldObj.PSObject.Properties)) {
            $fn = [string]$fp.Name
            $fv = $fp.Value
            if ($fn -cnotmatch $script:FixedOperationNamePattern -or $null -eq $fv) { return (& $bad 'SCRIPT_RESULT_INVALID') }
            $fk = Get-FixedOperationJsonNumberKind $fv
            if ($fk -eq 'string') {
                if ($fv.Length -gt 512) { return (& $bad 'SCRIPT_RESULT_INVALID') }
                $fv = Get-ExternalScriptOneLine $fv
            }
            elseif ($fk -notin @('int', 'number', 'bool')) { return (& $bad 'SCRIPT_RESULT_INVALID') }
            [void]$fields.Add([pscustomobject]@{ Name = $fn; Value = $fv })
        }
        if ($fields.Count -gt $script:ExternalScriptFieldMax) { return (& $bad 'SCRIPT_RESULT_INVALID') }
    }
    return [pscustomobject]@{
        Ok = $true; Reason = ''
        Status = [string]$status; OutcomeKind = [string]$kind; Summary = (Get-ExternalScriptOneLine $summary)
        ChangedPaths = $lists['changed_paths']
        ExternalChangedPaths = $lists['external_changed_paths']
        EvidenceRefs = $lists['evidence_refs']
        Fields = @($fields.ToArray())
    }
}

function New-ExternalScriptReportText {
    param([string]$JobId, $Paper, $Run, $Doc)
    $lines = New-Object System.Collections.Generic.List[string]
    [void]$lines.Add('# External script report')
    [void]$lines.Add('job_id: ' + $JobId)
    [void]$lines.Add('script_rel_path: ' + [string]$Paper.ScriptRel)
    [void]$lines.Add('script_sha256: ' + [string]$Paper.ScriptSha256)
    [void]$lines.Add('script_args: ' + [string]$Paper.ArgsRaw)
    [void]$lines.Add('script_timeout_sec: ' + [string]$Paper.TimeoutSec)
    [void]$lines.Add('executed_at: ' + [string]$Run.ExecutedAt)
    [void]$lines.Add('exit_code: ' + [string]$Run.ExitCode)
    [void]$lines.Add('duration_ms: ' + [string]$Run.DurationMs)
    [void]$lines.Add('status: ' + [string]$Doc.Status)
    [void]$lines.Add('outcome_kind: ' + [string]$Doc.OutcomeKind)
    [void]$lines.Add('summary: ' + [string]$Doc.Summary)
    foreach ($p in @($Doc.ExternalChangedPaths)) { [void]$lines.Add('external: ' + [string]$p) }
    foreach ($r in @($Doc.EvidenceRefs)) { [void]$lines.Add('evidence_ref: ' + [string]$r) }
    foreach ($f in @($Doc.Fields)) { [void]$lines.Add(('field.{0}: {1}' -f [string]$f.Name, (Format-FixedOperationScalar $f.Value))) }
    [void]$lines.Add('protected_verification: UNCHANGED')
    if ($null -ne $Run.PSObject.Properties['ProcessKilledAfterResult'] -and ($Run.ProcessKilledAfterResult -eq $true)) {
        [void]$lines.Add('process_killed_after_result=true')
        [void]$lines.Add('process_killed_after_result_grace_sec: ' + [string]$Run.ResultGraceSec)
    }
    $killedIds = [int[]]@()
    if ($null -ne $Run.PSObject.Properties['KilledProcessIds']) { $killedIds = [int[]]@(ConvertTo-KilledProcessIdList $Run.KilledProcessIds) }
    if ($killedIds.Count -gt 0) {
        $rendered = New-Object System.Collections.Generic.List[string]
        foreach ($one in @($killedIds)) { [void]$rendered.Add([string][int]$one) }
        [void]$lines.Add('killed_process_ids: ' + ($rendered.ToArray() -join ','))
    }
    [void]$lines.Add('measurement_source=external_script')
    return (($lines -join "`n") + "`n")
}

function Test-DeclaredWindowsAbsolutePath([string]$Text) {
    if ([string]::IsNullOrWhiteSpace($Text)) { return $false }
    $t = $Text.Trim()
    if ($t -match '^[A-Za-z]:[\\/]') { return $true }
    if ($t.StartsWith('\\') -and $t.Length -gt 2 -and $t[2] -ne '\') { return $true }
    return $false
}

function Add-DeclaredAbsolutePathStrings($Node, $Sink, [int]$Depth) {
    if ($null -eq $Node -or $Depth -gt 4 -or $Sink.Count -ge 32) { return }
    if ($Node -is [string]) {
        if (Test-DeclaredWindowsAbsolutePath $Node) { [void]$Sink.Add([string]$Node) }
        return
    }
    if ($Node -is [System.Collections.IDictionary]) {
        foreach ($k in @($Node.Keys)) { Add-DeclaredAbsolutePathStrings $Node[$k] $Sink ($Depth + 1) }
        return
    }
    if ($Node -is [pscustomobject]) {
        foreach ($p in @($Node.PSObject.Properties)) { Add-DeclaredAbsolutePathStrings $p.Value $Sink ($Depth + 1) }
        return
    }
    if ($Node -is [System.Array]) {
        foreach ($item in @($Node)) { Add-DeclaredAbsolutePathStrings $item $Sink ($Depth + 1) }
    }
}

function Get-DeclaredInputPaperCheck {
    param([string]$RepoRoot, [string]$JobId)
    # DISPATCH-065. Diagnostics after execution. A failed check leaves the job reason alone.
    $empty = [pscustomobject]@{ Checked = 0; Missing = [string[]]@() }
    try {
        if (-not (Get-Command Get-LiveJobInboxSha256 -ErrorAction SilentlyContinue)) { return $empty }
        $live = Get-LiveJobInboxSha256 -RepoRoot $RepoRoot -JobId $JobId
        if (-not $live.Ok) { return $empty }
        $full = Join-Path $RepoRoot (($live.Path -replace '/', '\'))
        if (-not (Test-Path -LiteralPath $full -PathType Leaf)) { return $empty }
        $map = Get-ExternalWorkspaceFrontMatter ([System.IO.File]::ReadAllText($full))
        if ($null -eq $map) { return $empty }
        $checked = 0
        $missing = New-Object System.Collections.Generic.List[string]
        $reg = $null
        try { $reg = Read-ExternalWorkspaceRegistration -RepoRoot $RepoRoot -Map $map -AllowMissingProtected } catch { $reg = $null }
        if ($null -ne $reg -and [bool]$reg.Ok -and $map.ContainsKey('external_allow_paths')) {
            $raw = [string]$map['external_allow_paths']
            $parts = @()
            if (-not [string]::IsNullOrWhiteSpace($raw)) {
                $parts = @($raw -split ',' | ForEach-Object { $_.Trim() } | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
            }
            foreach ($token in @($parts)) {
                if ($checked -ge 32) { break }
                $checked++
                $exists = $false
                try {
                    $tok = Test-ExternalWorkspaceRelativeToken ([string]$token)
                    if ($tok.Ok) {
                        $path = Join-Path ([string]$reg.Root) (([string]$tok.Rel) -replace '/', '\')
                        if ((Test-ExternalWorkspacePathInside -Parent ([string]$reg.Root) -Child $path) -and (Test-Path -LiteralPath $path)) {
                            $exists = $true
                        }
                    }
                }
                catch { $exists = $false }
                if (-not $exists) { [void]$missing.Add([string]$token) }
            }
        }
        foreach ($key in @('script_args', 'operation_args')) {
            if (-not $map.ContainsKey($key)) { continue }
            $argsObj = $null
            try { $argsObj = ([string]$map[$key]) | ConvertFrom-Json } catch { continue }
            $found = New-Object System.Collections.Generic.List[string]
            Add-DeclaredAbsolutePathStrings $argsObj $found 0
            foreach ($pathText in @($found)) {
                if ($checked -ge 32) { break }
                $checked++
                $exists = $false
                try { $exists = [bool](Test-Path -LiteralPath ([string]$pathText)) } catch { $exists = $false }
                if (-not $exists) { [void]$missing.Add([string]$pathText) }
            }
        }
        return [pscustomobject]@{ Checked = $checked; Missing = [string[]]@($missing.ToArray()) }
    }
    catch { return $empty }
}

function Get-ExternalScriptFailureNotice {
    param([string]$RepoRoot, [string]$JobId, [string[]]$Missing = @())
    # DISPATCH-065. A valid result document is attached evidence. It does not choose the reason.
    $parts = New-Object System.Collections.Generic.List[string]
    try {
        $resultPath = Join-Path (Get-ExternalScriptWorkDir -RepoRoot $RepoRoot -JobId $JobId) 'result.json'
        $doc = Test-ExternalScriptResultDocument -Path $resultPath
        if ($doc.Ok) {
            $line = ([string]$doc.Summary).Trim()
            if ($line.Length -gt 400) { $line = $line.Substring(0, 400) }
            [void]$parts.Add(([string]$doc.Status + ': ' + $line))
        }
    }
    catch { }
    foreach ($item in @($Missing)) {
        $text = [string]$item
        if (-not [string]::IsNullOrWhiteSpace($text)) {
            [void]$parts.Add('declared input not found: ' + $text)
            break
        }
    }
    return ($parts -join ' ')
}

function Invoke-ExternalScriptExecution {
    param([string]$RepoRoot, [string]$JobId, $Rec)
    $mismatchDeclared = $null
    $mismatchObserved = $null
    $runMeta = @{}
    $executionFinished = $false
    $fail = {
        param([string]$Reason, [string]$ReportRel)
        $patch = @{
            lifecycle                     = 'FAILED'
            reason                        = $Reason
            failed_notified               = $false
            post_approval_failure_stage   = 'execution'
        }
        foreach ($mk in @($runMeta.Keys)) { $patch[$mk] = $runMeta[$mk] }
        if ($executionFinished) {
            try {
                $check = Get-DeclaredInputPaperCheck -RepoRoot $RepoRoot -JobId $JobId
                $patch['paper_check'] = @{ checked = [int]$check.Checked; missing = [string[]]@($check.Missing) }
                $notice = Get-ExternalScriptFailureNotice -RepoRoot $RepoRoot -JobId $JobId -Missing ([string[]]@($check.Missing))
                if (-not [string]::IsNullOrWhiteSpace($notice)) { $patch['failure_notice'] = $notice }
            }
            catch { }
        }
        if (-not [string]::IsNullOrWhiteSpace($ReportRel)) {
            $full = Join-Path $RepoRoot ($ReportRel -replace '/', '\')
            if (Test-Path -LiteralPath $full -PathType Leaf) {
                $destDir = Join-Path $RepoRoot '.pipeline-local\failed-deliverables'
                if (-not (Test-Path -LiteralPath $destDir)) { New-Item -ItemType Directory -Force -Path $destDir | Out-Null }
                $dest = Join-Path $destDir ($JobId + '.md')
                $patch['failed_deliverable_sha256'] = Get-ExternalWorkspaceFileSha256 $full
                if (Test-Path -LiteralPath $dest) { Remove-Item -LiteralPath $dest -Force }
                Move-Item -LiteralPath $full -Destination $dest
                $patch['failed_deliverable_local_path'] = '.pipeline-local/failed-deliverables/' + $JobId + '.md'
            }
        }
        if ($Reason -eq 'EXTERNAL_CHANGE_EVIDENCE_MISMATCH' -and $null -ne $mismatchDeclared -and $null -ne $mismatchObserved) {
            $patch['external_declared_paths'] = $mismatchDeclared
            $patch['external_observed_paths'] = $mismatchObserved
        }
        [void](Save-JobPostApprovalContinuationPatch -RepoRoot $RepoRoot -JobId $JobId -Rec $Rec -Patch $patch)
        return [pscustomobject]@{
            Status = 'FAILED'; Reason = $Reason; JobId = $JobId
            Claimed = $true; ActionTaken = $true; RunnerStarted = $false
        }
    }
    if (-not (Get-Command Get-LiveJobInboxSha256 -ErrorAction SilentlyContinue)) { return (& $fail 'LIVE_HASH_HELPER_MISSING' '') }
    $live = Get-LiveJobInboxSha256 -RepoRoot $RepoRoot -JobId $JobId
    if (-not $live.Ok) { return (& $fail ([string]$live.Reason) '') }
    $paperText = [System.IO.File]::ReadAllText((Join-Path $RepoRoot (($live.Path -replace '/', '\'))))
    $map = Get-ExternalWorkspaceFrontMatter $paperText
    $reg = Read-ExternalWorkspaceRegistration -RepoRoot $RepoRoot -Map $map -PaperText $paperText -AllowMissingProtected
    if (-not $reg.Ok) { return (& $fail ([string]$reg.Reason) '') }
    $paper = Test-ExternalScriptPaper -RepoRoot $RepoRoot -Map $map -Registration $reg
    if (-not $paper.Ok) { return (& $fail ([string]$paper.Reason) '') }
    $reportRel = [string]$paper.ReportRel
    $approved = $false
    if (Get-Command Get-GitHubResidentDispatchExecutionGateDecision -ErrorAction SilentlyContinue) {
        $decision = Get-GitHubResidentDispatchExecutionGateDecision -RepoRoot $RepoRoot -JobId $JobId -ContentSha256 ([string]$live.Sha256)
        $approved = ([string]$decision.Kind -eq 'APPROVED')
    }
    elseif ((Get-Command Read-ApprovalState -ErrorAction SilentlyContinue) -and (Get-Command Get-ApprovalStatePath -ErrorAction SilentlyContinue)) {
        $st = Read-ApprovalState -Path (Get-ApprovalStatePath -Repo $RepoRoot)
        if ($null -ne $st -and $null -ne $st.jobs -and $st.jobs.ContainsKey($JobId)) {
            $rowMap = ConvertTo-ExternalWorkspaceHashtable $st.jobs[$JobId]
            $status = [string]$rowMap['status']
            $decisionName = ([string]$rowMap['decision']).ToLowerInvariant()
            $used = ($rowMap['used'] -eq $true -or [string]$rowMap['used'] -in @('True', 'true', '1'))
            $bound = ([string]$rowMap['job_sha256']).Trim().ToLowerInvariant()
            $approved = ($used -and $decisionName -eq 'approve' -and $status -in @('APPROVED', 'COMPLETED') -and $bound -eq ([string]$live.Sha256).Trim().ToLowerInvariant())
        }
    }
    else {
        return [pscustomobject]@{
            Status = 'WAITING'; Reason = 'EXECUTION_GATE_HELPER_MISSING'; JobId = $JobId
            Claimed = $false; ActionTaken = $false; RunnerStarted = $false
        }
    }
    if (-not $approved) {
        return [pscustomobject]@{
            Status = 'WAITING'; Reason = 'EXECUTION_GATE_NOT_APPROVED'; JobId = $JobId
            Claimed = $false; ActionTaken = $false; RunnerStarted = $false
        }
    }
    $runMeta['script_rel_path'] = [string]$paper.ScriptRel
    $runMeta['script_sha256'] = [string]$paper.ScriptSha256
    $hash = Test-ExternalScriptFileHash -Path ([string]$paper.ScriptFull) -Expected ([string]$paper.ScriptSha256)
    if (-not $hash.Ok) { return (& $fail ([string]$hash.Reason) '') }
    $beforeHashes = Get-ExternalWorkspaceProtectedHashes -Paths ([string[]]$reg.ProtectedFiles)
    if (-not $beforeHashes.Ok) { return (& $fail 'PROTECTED_FILE_MISSING' '') }
    $beforeEvidence = Get-ExternalWorkspaceEvidenceSnapshot -Root ([string]$reg.Root) -Entries $paper.Entries
    if (Get-Command Set-SingleJobExecutionScope -ErrorAction SilentlyContinue) {
        $scope = Set-SingleJobExecutionScope -JobId $JobId -ExpectedLiveContentHash ([string]$live.Sha256) -MaxRuntimeSec ([int]$paper.TimeoutSec + 120)
        if (-not $scope.Ok) { return (& $fail ([string]$scope.Reason) '') }
    }
    if (-not (Get-Command Submit-TypedBridgePendingRequest -ErrorAction SilentlyContinue)) { return (& $fail 'TYPED_BRIDGE_MISSING' '') }
    $bind = Resolve-JobPostApprovalContinuationExpectedRepo -RepoRoot $RepoRoot
    if (-not $bind.Ok) { return (& $fail ([string]$bind.Reason) '') }
    $rootNorm = $RepoRoot
    if (Get-Command Get-FinalizerNormalizedPath -ErrorAction SilentlyContinue) { $rootNorm = Get-FinalizerNormalizedPath $RepoRoot }
    $req = [ordered]@{
        schema_version = 1
        operation = 'RUN_EXTERNAL_SCRIPT'
        operation_version = 1
        request_id = ('xs' + [guid]::NewGuid().ToString('n'))
        correlation_id = [guid]::NewGuid().ToString('n')
        job_id = $JobId
        repo = [string]$bind.Repo
        workspace_root = $rootNorm
        params = [ordered]@{}
    }
    $submitted = Submit-TypedBridgePendingRequest -RepoRoot $RepoRoot -Request $req
    if (-not $submitted.Ok) { return (& $fail ([string]$submitted.Reason) '') }
    $claim = Claim-TypedBridgeSpecificRequest -RepoRoot $RepoRoot -PendingPath ([string]$submitted.Path)
    if (-not $claim.Ok) { return (& $fail ([string]$claim.Reason) '') }
    # The wrapper stays up through the 120s result grace. The script timeout itself is unchanged.
    $exec = Invoke-TypedBridgeClaimedRequest -RepoRoot $RepoRoot -RequestPath ([string]$claim.RequestPath) -TimeoutSec ([int]$paper.TimeoutSec + 120)
    $executionFinished = $true
    Complete-TypedBridgeRequest -RepoRoot $RepoRoot -RequestPath ([string]$claim.RequestPath) -Status ([string]$exec.Status)
    $run = [pscustomobject]@{ ExitCode = $null; DurationMs = 0; ExecutedAt = ''; ProcessKilledAfterResult = $false; ResultGraceSec = 0; KilledProcessIds = [int[]]@() }
    try {
        $art = Get-Content -LiteralPath ([string]$exec.ResultPath) -Raw -Encoding UTF8 | ConvertFrom-Json
        $inner = $null
        if ($null -ne $art.result -and $null -ne $art.result.result) { $inner = $art.result.result }
        if ($null -ne $inner) {
            if ($null -ne $inner.PSObject.Properties['exit_code']) { $run.ExitCode = $inner.exit_code }
            if ($null -ne $inner.PSObject.Properties['duration_ms']) { $run.DurationMs = [long]$inner.duration_ms }
            if ($null -ne $inner.PSObject.Properties['executed_at']) { $run.ExecutedAt = [string]$inner.executed_at }
            if ($null -ne $inner.PSObject.Properties['process_killed_after_result']) { $run.ProcessKilledAfterResult = ($inner.process_killed_after_result -eq $true) }
            if ($null -ne $inner.PSObject.Properties['process_killed_after_result_grace_sec']) { $run.ResultGraceSec = [int]$inner.process_killed_after_result_grace_sec }
            if ($null -ne $inner.PSObject.Properties['killed_process_ids']) { $run.KilledProcessIds = [int[]]@(ConvertTo-KilledProcessIdList $inner.killed_process_ids) }
        }
    }
    catch { }
    if ($null -ne $run.ExitCode) { $runMeta['script_exit_code'] = [int]$run.ExitCode }
    $runMeta['script_duration_ms'] = [long]$run.DurationMs
    if ($run.ProcessKilledAfterResult) {
        $runMeta['process_killed_after_result'] = $true
        $runMeta['process_killed_after_result_grace_sec'] = [int]$run.ResultGraceSec
    }
    if (@($run.KilledProcessIds).Count -gt 0) { $runMeta['killed_process_ids'] = [int[]]@($run.KilledProcessIds) }
    if ([string]$exec.Status -ne 'SUCCEEDED') {
        $why = [string]$exec.Reason
        if ([string]::IsNullOrWhiteSpace($why)) { $why = 'SCRIPT_RUN_FAILED' }
        return (& $fail $why '')
    }
    $doc = Test-ExternalScriptResultDocument -Path (Join-Path (Get-ExternalScriptWorkDir -RepoRoot $RepoRoot -JobId $JobId) 'result.json')
    if (-not $doc.Ok) { return (& $fail ([string]$doc.Reason) '') }
    $runMeta['script_summary'] = [string]$doc.Summary
    if ([string]$doc.Status -ne 'SUCCEEDED') { return (& $fail ('SCRIPT_REPORTED_' + [string]$doc.Status) '') }
    foreach ($claimed in @($doc.ChangedPaths)) {
        if (([string]$claimed).Trim().Replace('\', '/').ToLowerInvariant() -ne $reportRel.ToLowerInvariant()) {
            return (& $fail 'SCOPE_VIOLATION' '')
        }
    }
    $afterHashes = Get-ExternalWorkspaceProtectedHashes -Paths ([string[]]$reg.ProtectedFiles)
    if (-not $afterHashes.Ok) { return (& $fail 'PROTECTED_PATH_CHANGED' '') }
    foreach ($key in @($beforeHashes.Hashes.Keys)) {
        $after = ''
        if ($afterHashes.Hashes.ContainsKey($key)) { $after = [string]$afterHashes.Hashes[$key] }
        if ([string]$beforeHashes.Hashes[$key] -ne $after) { return (& $fail 'PROTECTED_PATH_CHANGED' '') }
    }
    $externalChanged = [string[]]@($doc.ExternalChangedPaths)
    foreach ($extRel in $externalChanged) {
        if (-not (Test-ExternalWorkspaceExternalScope -Rel $extRel -Entries $paper.Entries)) { return (& $fail 'SCOPE_VIOLATION' '') }
    }
    $observed = Get-ExternalWorkspaceObservedChanges -Root ([string]$reg.Root) -Entries $paper.Entries -Before $beforeEvidence
    if (-not (Test-ExternalWorkspacePathSetsEqual -Left $observed -Right $externalChanged)) {
        $declaredFlat = New-Object System.Collections.Generic.List[string]
        $observedFlat = New-Object System.Collections.Generic.List[string]
        foreach ($declaredPath in $externalChanged) { [void]$declaredFlat.Add([string]$declaredPath) }
        foreach ($observedPath in $observed) { [void]$observedFlat.Add([string]$observedPath) }
        $mismatchDeclared = $declaredFlat.ToArray()
        $mismatchObserved = $observedFlat.ToArray()
        return (& $fail 'EXTERNAL_CHANGE_EVIDENCE_MISMATCH' '')
    }
    if (-not (Get-Command Get-FixedOperationPorcelainPaths -ErrorAction SilentlyContinue)) { return (& $fail 'PORCELAIN_HELPER_MISSING' '') }
    $clean = Get-FixedOperationPorcelainPaths $RepoRoot
    if ($null -eq $clean -or @($clean).Count -ne 0) { return (& $fail 'SCOPE_VIOLATION' '') }
    $reportText = New-ExternalScriptReportText -JobId $JobId -Paper $paper -Run $run -Doc $doc
    $reportFull = Join-Path $RepoRoot ($reportRel -replace '/', '\')
    $reportDir = Split-Path -Parent $reportFull
    if (-not (Test-Path -LiteralPath $reportDir)) { New-Item -ItemType Directory -Force -Path $reportDir | Out-Null }
    $utf8 = New-Object System.Text.UTF8Encoding $false
    try { [System.IO.File]::WriteAllText($reportFull, $reportText, $utf8) }
    catch { return (& $fail 'SCRIPT_REPORT_MISMATCH' $reportRel) }
    if ([System.IO.File]::ReadAllText($reportFull) -ne $reportText) { return (& $fail 'SCRIPT_REPORT_MISMATCH' $reportRel) }
    $porcelain = Get-FixedOperationPorcelainPaths $RepoRoot
    if ($null -eq $porcelain -or -not (Test-ExternalWorkspacePathSetsEqual -Left $porcelain -Right ([string[]]@($reportRel)))) {
        return (& $fail 'SCOPE_VIOLATION' $reportRel)
    }
    $handoff = Invoke-FixedOperationReadyHandoff -RepoRoot $RepoRoot -JobId $JobId -AllowPaths @($reportRel) -LiveSha ([string]$live.Sha256)
    if (-not $handoff.Ok) {
        if ([bool]$handoff.Created) { Remove-Item -LiteralPath ([string]$handoff.ReportPath) -Force -ErrorAction SilentlyContinue }
        return (& $fail ([string]$handoff.Reason) $reportRel)
    }
    $afterPark = Get-FixedOperationPorcelainPaths $RepoRoot
    $readyRel = [string]$handoff.ReportRel
    if ($null -eq $afterPark -or -not (Test-ExternalWorkspacePathSetsEqual -Left $afterPark -Right ([string[]]@($reportRel, $readyRel)))) {
        Remove-Item -LiteralPath ([string]$handoff.ReportPath) -Force -ErrorAction SilentlyContinue
        return (& $fail 'SCOPE_VIOLATION' $reportRel)
    }
    $delivFp = ''
    if (Get-Command Get-JobPostApprovalDeliverableFingerprint -ErrorAction SilentlyContinue) {
        $delivFp = Get-JobPostApprovalDeliverableFingerprint -RepoRoot $RepoRoot -Paths @($reportRel) -ReadyRel $readyRel
    }
    $patch = @{
        lifecycle = 'AWAITING_PUBLICATION_DECISION'
        post_approval_report_rel = $readyRel
        post_approval_ready_fingerprint = [string]$handoff.Fingerprint
        post_approval_deliverable_fingerprint = $delivFp
        post_approval_publication_reason = [string]$handoff.PublicationReason
        post_approval_parked_at = (Get-Date).ToString('o')
        changed_paths = @($reportRel)
        external_changed_paths = @($externalChanged)
        protected_verification = 'UNCHANGED'
        allow_paths = @($reportRel)
        reason = ''
    }
    foreach ($mk in @($runMeta.Keys)) { $patch[$mk] = $runMeta[$mk] }
    try { [void](Save-JobPostApprovalContinuationPatch -RepoRoot $RepoRoot -JobId $JobId -Rec $Rec -Patch $patch) }
    catch {
        Remove-Item -LiteralPath ([string]$handoff.ReportPath) -Force -ErrorAction SilentlyContinue
        return (& $fail 'PARK_RECORD_FAILED' $reportRel)
    }
    $autoDone = [pscustomobject]@{ Ok = $false }
    if (Get-Command Invoke-FixedOperationAutoPublication -ErrorAction SilentlyContinue) {
        $autoDone = Invoke-FixedOperationAutoPublication -RepoRoot $RepoRoot -JobId $JobId `
            -Fingerprint ([string]$handoff.Fingerprint) -LiveSha ([string]$live.Sha256) `
            -ReportRel $readyRel -Auto ([bool]$paper.PublicationAuto)
    }
    if (Get-Command Send-FixedOperationParkNotice -ErrorAction SilentlyContinue) {
        Send-FixedOperationParkNotice -RepoRoot $RepoRoot -JobId $JobId `
            -PublicationReason ([string]$handoff.PublicationReason) -Auto:([bool]$autoDone.Ok)
    }
    Write-Host ("POST_APPROVAL_PARKED job={0} reason={1} report={2}" -f $JobId, [string]$handoff.PublicationReason, $readyRel)
    return [pscustomobject]@{
        Status = 'PARKED'; Reason = [string]$handoff.PublicationReason; JobId = $JobId
        Claimed = $true; ActionTaken = $true; RunnerStarted = $false
        ReportRel = $readyRel
    }
}
