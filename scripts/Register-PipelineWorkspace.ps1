# DISPATCH-077. Upsert or remove one named workspace in the Switch home.
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$Name,
    [string]$Root = '',
    [string[]]$ProtectedFiles = @(),
    [string]$SwitchHome = '',
    [switch]$Remove
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'PipelineSwitchCommon.ps1')

function Write-WorkspaceRefuse([string]$Reason) {
    Write-Output ("WORKSPACE_REGISTER_REFUSE reason={0}" -f $Reason)
    exit 1
}

$current = Read-PipelineSwitchWorkspaces -SwitchHome $SwitchHome
if ((Test-Path -LiteralPath (Get-PipelineSwitchWorkspacesPath -SwitchHome $SwitchHome)) -and -not $current.Ok) {
    Write-WorkspaceRefuse ([string]$current.Reason)
}
$entries = New-Object System.Collections.Generic.List[object]
if ($null -ne $current.Entries) {
    foreach ($row in $current.Entries) { if ($null -ne $row) { [void]$entries.Add($row) } }
}

if ($Remove) {
    $kept = New-Object System.Collections.Generic.List[object]
    $found = $false
    foreach ($row in $entries) {
        if ([string]$row.Name -eq $Name.Trim()) { $found = $true }
        else { [void]$kept.Add($row) }
    }
    if (-not $found) { Write-WorkspaceRefuse 'EXTERNAL_WORKSPACE_UNKNOWN' }
    [void](Save-PipelineSwitchWorkspaces -SwitchHome $SwitchHome -Entries $kept.ToArray())
    $back = Read-PipelineSwitchWorkspaces -SwitchHome $SwitchHome
    if (-not $back.Ok) { Write-WorkspaceRefuse ([string]$back.Reason) }
    foreach ($row in @($back.Entries)) {
        if ([string]$row.Name -eq $Name.Trim()) { Write-WorkspaceRefuse 'EXTERNAL_WORKSPACE_INVALID' }
    }
    Write-Output 'WORKSPACE_REMOVE_OK'
    exit 0
}

if ([string]::IsNullOrWhiteSpace($Root)) { Write-WorkspaceRefuse 'EXTERNAL_WORKSPACE_INVALID' }
$next = New-Object System.Collections.Generic.List[object]
$replaced = $false
$wanted = $Name.Trim()
foreach ($row in $entries) {
    if ([string]$row.Name -eq $wanted) {
        if (-not $replaced) {
            [void]$next.Add([pscustomobject]@{ Name = $wanted; Root = $Root; ProtectedFiles = [string[]]$ProtectedFiles })
            $replaced = $true
        }
    }
    else { [void]$next.Add($row) }
}
if (-not $replaced) {
    [void]$next.Add([pscustomobject]@{ Name = $wanted; Root = $Root; ProtectedFiles = [string[]]$ProtectedFiles })
}
$checked = Test-PipelineSwitchWorkspaceEntries -Entries $next.ToArray() -SwitchHome $SwitchHome
if (-not $checked.Ok) { Write-WorkspaceRefuse ([string]$checked.Reason) }
[void](Save-PipelineSwitchWorkspaces -SwitchHome $SwitchHome -Entries $checked.Entries)
$back = Read-PipelineSwitchWorkspaces -SwitchHome $SwitchHome
if (-not $back.Ok) { Write-WorkspaceRefuse ([string]$back.Reason) }
$hit = $null
foreach ($row in @($back.Entries)) {
    if ([string]$row.Name -eq $wanted) { $hit = $row; break }
}
if ($null -eq $hit) { Write-WorkspaceRefuse 'EXTERNAL_WORKSPACE_INVALID' }
$expect = $null
foreach ($row in @($checked.Entries)) {
    if ([string]$row.Name -eq $wanted) { $expect = $row; break }
}
if ([string]$hit.Root -ne [string]$expect.Root) { Write-WorkspaceRefuse 'EXTERNAL_WORKSPACE_INVALID' }
$gotFiles = New-Object System.Collections.Generic.List[string]
$wantFiles = New-Object System.Collections.Generic.List[string]
if ($null -ne $hit.ProtectedFiles) { foreach ($file in $hit.ProtectedFiles) { [void]$gotFiles.Add([string]$file) } }
if ($null -ne $expect.ProtectedFiles) { foreach ($file in $expect.ProtectedFiles) { [void]$wantFiles.Add([string]$file) } }
if ($gotFiles.Count -ne $wantFiles.Count) { Write-WorkspaceRefuse 'EXTERNAL_WORKSPACE_INVALID' }
for ($i = 0; $i -lt $wantFiles.Count; $i++) {
    if ([string]$gotFiles[$i] -ne [string]$wantFiles[$i]) { Write-WorkspaceRefuse 'EXTERNAL_WORKSPACE_INVALID' }
}
Write-Output ("WORKSPACE_REGISTER_OK name={0}" -f $wanted)
exit 0
