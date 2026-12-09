<#
.SYNOPSIS
  Switchable served-repository binding (dot-source only).

.DESCRIPTION
  Installation model (DISPATCH-008 Rev1): each served worktree is an installation
  that carries scripts/ and local binding state under .pipeline-local/.
  Default identity remains example/kit-repo when no config exists.
#>

Set-StrictMode -Version Latest

# Documented compiled default (only remaining literal of the former four constants).
$script:PipelineRepoBindingDefaultRepo = 'example/kit-repo'
$script:PipelineRepoBindingCacheKey = ''
$script:PipelineRepoBindingCache = $null

function Get-PipelineRepoBindingDefaultPath {
    param([Parameter(Mandatory = $true)][string]$RepoRoot)
    $root = $RepoRoot.TrimEnd('\', '/')
    return (Join-Path $root '.pipeline-local\repo-binding.json')
}

function Get-PipelineRepoBindingResolvedPath {
    param([Parameter(Mandatory = $true)][string]$RepoRoot)
    $envPath = [string]$env:PIPELINE_REPO_BINDING_PATH
    if (-not [string]::IsNullOrWhiteSpace($envPath)) {
        return $envPath.Trim()
    }
    return (Get-PipelineRepoBindingDefaultPath -RepoRoot $RepoRoot)
}

function Get-PipelineRepoBindingSha256Hex([byte[]]$Bytes) {
    if ($null -eq $Bytes) { $Bytes = [byte[]]@() }
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        return ([BitConverter]::ToString($sha.ComputeHash($Bytes))).Replace('-', '').ToLowerInvariant()
    }
    finally { $sha.Dispose() }
}

function Test-PipelineRepoBindingRepoFormat([string]$Repo) {
    if ([string]::IsNullOrWhiteSpace($Repo)) { return $false }
    return ($Repo -match '^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$')
}

function Get-PipelineRepoBinding {
    <#
      Effective binding for RepoRoot.
      Returns: Ok, Repo, Source ('config'|'default'|'env'), Reason, Path
      Missing config -> Ok + default. Present but malformed/unreadable -> Ok=$false (no fallback).
    #>
    param([Parameter(Mandatory = $true)][string]$RepoRoot)

    if ([string]::IsNullOrWhiteSpace($RepoRoot)) {
        return [pscustomobject]@{
            Ok = $false; Repo = ''; Source = ''; Reason = 'REPO_ROOT_MISSING'; Path = ''
        }
    }
    try {
        $root = ([System.IO.Path]::GetFullPath($RepoRoot)).TrimEnd('\', '/')
    }
    catch {
        return [pscustomobject]@{
            Ok = $false; Repo = ''; Source = ''; Reason = 'REPO_ROOT_INVALID'; Path = ''
        }
    }

    $path = Get-PipelineRepoBindingResolvedPath -RepoRoot $root
    $envSet = -not [string]::IsNullOrWhiteSpace([string]$env:PIPELINE_REPO_BINDING_PATH)
    $cacheKey = ($root + '|' + $path + '|' + $(if ($envSet) { '1' } else { '0' }))
    if ($script:PipelineRepoBindingCacheKey -eq $cacheKey -and $null -ne $script:PipelineRepoBindingCache) {
        return $script:PipelineRepoBindingCache
    }

    if (-not (Test-Path -LiteralPath $path)) {
        $result = [pscustomobject]@{
            Ok     = $true
            Repo   = $script:PipelineRepoBindingDefaultRepo
            Source = 'default'
            Reason = ''
            Path   = $path
        }
        $script:PipelineRepoBindingCacheKey = $cacheKey
        $script:PipelineRepoBindingCache = $result
        return $result
    }

    $raw = ''
    try {
        $raw = Get-Content -LiteralPath $path -Raw -Encoding UTF8
    }
    catch {
        return [pscustomobject]@{
            Ok = $false; Repo = ''; Source = ''; Reason = 'CONFIG_UNREADABLE'; Path = $path
        }
    }
    if ([string]::IsNullOrWhiteSpace($raw)) {
        return [pscustomobject]@{
            Ok = $false; Repo = ''; Source = ''; Reason = 'CONFIG_EMPTY'; Path = $path
        }
    }
    $obj = $null
    try {
        $obj = $raw | ConvertFrom-Json
    }
    catch {
        return [pscustomobject]@{
            Ok = $false; Repo = ''; Source = ''; Reason = 'CONFIG_MALFORMED'; Path = $path
        }
    }
    if ($null -eq $obj -or $null -eq $obj.PSObject.Properties['repo']) {
        return [pscustomobject]@{
            Ok = $false; Repo = ''; Source = ''; Reason = 'CONFIG_MISSING_REPO'; Path = $path
        }
    }
    $repo = [string]$obj.repo
    if (-not (Test-PipelineRepoBindingRepoFormat $repo)) {
        return [pscustomobject]@{
            Ok = $false; Repo = ''; Source = ''; Reason = 'CONFIG_BAD_REPO'; Path = $path
        }
    }

    # Source is config|default only (env overrides path, not the source label).
    $result = [pscustomobject]@{
        Ok     = $true
        Repo   = $repo
        Source = 'config'
        Reason = ''
        Path   = $path
    }
    $script:PipelineRepoBindingCacheKey = $cacheKey
    $script:PipelineRepoBindingCache = $result
    return $result
}

function Clear-PipelineRepoBindingCache {
    $script:PipelineRepoBindingCacheKey = ''
    $script:PipelineRepoBindingCache = $null
}

function Initialize-PipelineRepoBindingForProcess {
    <#
      Resolve once and stamp module ExpectedRepo script variables in this process scope.
    #>
    param([Parameter(Mandatory = $true)][string]$RepoRoot)
    Clear-PipelineRepoBindingCache
    $b = Get-PipelineRepoBinding -RepoRoot $RepoRoot
    if (-not $b.Ok) {
        return $b
    }
    # Stamp any ExpectedRepo variables that exist in this script scope.
    if (Get-Variable -Name 'GitHubResidentDispatchExpectedRepo' -Scope Script -ErrorAction SilentlyContinue) {
        $script:GitHubResidentDispatchExpectedRepo = [string]$b.Repo
    }
    if (Get-Variable -Name 'JobIntakeExpectedRepo' -Scope Script -ErrorAction SilentlyContinue) {
        $script:JobIntakeExpectedRepo = [string]$b.Repo
    }
    if (Get-Variable -Name 'JobPostApprovalContinuationExpectedRepo' -Scope Script -ErrorAction SilentlyContinue) {
        $script:JobPostApprovalContinuationExpectedRepo = [string]$b.Repo
    }
    if (Get-Variable -Name 'PipelineFinalizerExpectedRepo' -Scope Script -ErrorAction SilentlyContinue) {
        $script:PipelineFinalizerExpectedRepo = [string]$b.Repo
    }
    if (Get-Variable -Name 'AgentAdapterExpectedRepo' -Scope Script -ErrorAction SilentlyContinue) {
        $script:AgentAdapterExpectedRepo = [string]$b.Repo
    }
    if (Get-Variable -Name 'TypedExecutorExpectedRepo' -Scope Script -ErrorAction SilentlyContinue) {
        $script:TypedExecutorExpectedRepo = [string]$b.Repo
    }
    if (Get-Variable -Name 'JobApprovalContinuationExpectedRepo' -Scope Script -ErrorAction SilentlyContinue) {
        $script:JobApprovalContinuationExpectedRepo = [string]$b.Repo
    }
    if (Get-Variable -Name 'JobLifecycleContinuationExpectedRepo' -Scope Script -ErrorAction SilentlyContinue) {
        $script:JobLifecycleContinuationExpectedRepo = [string]$b.Repo
    }
    return $b
}
