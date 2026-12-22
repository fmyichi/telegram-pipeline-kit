<#
.SYNOPSIS
  Shared helpers for Pipeline Finalizer DryRun/Apply PoC (dot-source only).
.DESCRIPTION
  Parse READY_FOR_FINALIZE from Report, path/allowlist checks, secret heuristics,
  git inspection, idempotency state. Apply mutations live only in Invoke-PipelineFinalizer -Apply.
#>

Set-StrictMode -Version Latest

# Effective expected repo comes from Get-PipelineRepoBinding (default documented in RepoBindingCommon).
if (-not (Get-Variable -Name PipelineRepoBindingDefaultRepo -Scope Script -ErrorAction SilentlyContinue)) {
    $rbDir = $PSScriptRoot
    if ([string]::IsNullOrWhiteSpace($rbDir) -and $MyInvocation.MyCommand.Path) {
        $rbDir = Split-Path -Parent $MyInvocation.MyCommand.Path
    }
    if (-not [string]::IsNullOrWhiteSpace($rbDir)) {
        . (Join-Path $rbDir 'RepoBindingCommon.ps1')
    }
}
if (-not (Get-Variable -Name PipelineRepoBindingDefaultRepo -Scope Script -ErrorAction SilentlyContinue)) {
    throw 'RepoBindingCommon must be available before PipelineFinalizerCommon'
}
$script:PipelineFinalizerExpectedRepo = [string]$script:PipelineRepoBindingDefaultRepo
$script:PipelineFinalizerSchemaVersion = 1

function Resolve-PipelineFinalizerExpectedRepo {
    param([Parameter(Mandatory = $true)][string]$RepoRoot)
    if (-not (Get-Command Get-PipelineRepoBinding -ErrorAction SilentlyContinue)) {
        return [pscustomobject]@{ Ok = $false; Repo = ''; Reason = 'BINDING_HELPER_MISSING' }
    }
    $bind = Get-PipelineRepoBinding -RepoRoot $RepoRoot
    if (-not $bind.Ok) {
        return [pscustomobject]@{ Ok = $false; Repo = ''; Reason = $bind.Reason }
    }
    $script:PipelineFinalizerExpectedRepo = [string]$bind.Repo
    return [pscustomobject]@{ Ok = $true; Repo = [string]$bind.Repo; Reason = ''; Source = [string]$bind.Source }
}

function Get-FinalizerNormalizedPath([string]$Path) {
    if ([string]::IsNullOrWhiteSpace($Path)) { return '' }
    try {
        return ([System.IO.Path]::GetFullPath($Path)).TrimEnd('\', '/')
    }
    catch {
        return ($Path.Trim().TrimEnd('\', '/'))
    }
}

function ConvertTo-RepoRelativePath {
    param([string]$RepoRoot, [string]$Path)
    $root = Get-FinalizerNormalizedPath $RepoRoot
    $full = Get-FinalizerNormalizedPath $Path
    if ([string]::IsNullOrWhiteSpace($root) -or [string]::IsNullOrWhiteSpace($full)) { return $null }
    $rootPrefix = $root + [System.IO.Path]::DirectorySeparatorChar
    if ($full.Equals($root, [System.StringComparison]::OrdinalIgnoreCase)) { return '' }
    if (-not $full.StartsWith($rootPrefix, [System.StringComparison]::OrdinalIgnoreCase)) { return $null }
    $rel = $full.Substring($rootPrefix.Length)
    return (($rel -replace '\\', '/').TrimStart('/'))
}

function Normalize-AllowPathToken([string]$Raw) {
    if ($null -eq $Raw) { return '' }
    $p = [string]$Raw
    $p = $p.Trim().Trim('"').Trim("'")
    $p = $p -replace '\\', '/'
    while ($p.Contains('//')) { $p = $p -replace '//', '/' }
    # Only strip leading "./" segments. Do NOT TrimStart('./') — that removes
    # every leading '.' and breaks ".pipeline-local" / ".git" detection.
    while ($p.StartsWith('./')) { $p = $p.Substring(2) }
    return $p
}

function Test-AllowPathToken {
    param([string]$Token)
    $t = Normalize-AllowPathToken $Token
    if ([string]::IsNullOrWhiteSpace($t)) {
        return [pscustomobject]@{ Ok = $false; Reason = 'EMPTY_ALLOW_PATH'; Path = $t }
    }
    if ($t.Contains(':') -or $t.StartsWith('/')) {
        return [pscustomobject]@{ Ok = $false; Reason = 'ABSOLUTE_ALLOW_PATH'; Path = $t }
    }
    if ($t -match '(^|/)\.\.(/|$)') {
        return [pscustomobject]@{ Ok = $false; Reason = 'PATH_TRAVERSAL'; Path = $t }
    }
    if ($t -eq '.git' -or $t.StartsWith('.git/')) {
        return [pscustomobject]@{ Ok = $false; Reason = 'FORBIDDEN_GIT_PATH'; Path = $t }
    }
    if ($t -eq '.pipeline-local' -or $t.StartsWith('.pipeline-local/')) {
        return [pscustomobject]@{ Ok = $false; Reason = 'FORBIDDEN_PIPELINE_LOCAL'; Path = $t }
    }
    if ($t.EndsWith('/')) {
        return [pscustomobject]@{ Ok = $false; Reason = 'DIRECTORY_ALLOW_UNSUPPORTED'; Path = $t }
    }
    return [pscustomobject]@{ Ok = $true; Reason = ''; Path = $t }
}

function Get-FinalizerLockPath([string]$Repo) {
    return (Join-Path $Repo '.pipeline-local\pipeline-finalizer.lock')
}

function Enter-FinalizerLock {
    param([string]$LockPath, [int]$TimeoutMs = 5000)
    $dir = Split-Path -Parent $LockPath
    if (-not (Test-Path -LiteralPath $dir)) {
        New-Item -ItemType Directory -Force -Path $dir | Out-Null
    }
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    while ($true) {
        try {
            $fs = [System.IO.File]::Open(
                $LockPath,
                [System.IO.FileMode]::OpenOrCreate,
                [System.IO.FileAccess]::ReadWrite,
                [System.IO.FileShare]::None
            )
            return $fs
        }
        catch {
            if ($sw.ElapsedMilliseconds -ge $TimeoutMs) {
                throw "FINALIZER_LOCK_TIMEOUT"
            }
            Start-Sleep -Milliseconds 50
        }
    }
}

function Exit-FinalizerLock($LockStream) {
    if ($null -eq $LockStream) { return }
    try { $LockStream.Close() } catch { }
    try { $LockStream.Dispose() } catch { }
}

function Invoke-FinalizerGit {
    param(
        [string]$RepoRoot,
        [Parameter(ValueFromRemainingArguments = $true)]
        [string[]]$GitArgs
    )
    $safe = Get-FinalizerNormalizedPath $RepoRoot
    $all = @('-C', $safe) + $GitArgs
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    $out = & git @all 2>&1
    $code = $LASTEXITCODE
    $ErrorActionPreference = $prev
    $text = (($out | ForEach-Object { $_.ToString() }) -join "`n").Trim()
    return [pscustomobject]@{ ExitCode = $code; Text = $text; Lines = @($out | ForEach-Object { $_.ToString() }) }
}

function Get-FinalizerRepoIdentity([string]$RepoRoot) {
    # Prefer configured remote.origin.url (not insteadOf-rewritten transport URL).
    $r = Invoke-FinalizerGit -RepoRoot $RepoRoot -GitArgs @('config', '--get', 'remote.origin.url')
    if ($r.ExitCode -ne 0 -or [string]::IsNullOrWhiteSpace($r.Text)) {
        $r = Invoke-FinalizerGit -RepoRoot $RepoRoot -GitArgs @('remote', 'get-url', 'origin')
    }
    if ($r.ExitCode -ne 0 -or [string]::IsNullOrWhiteSpace($r.Text)) {
        return [pscustomobject]@{ Ok = $false; Identity = ''; Reason = 'ORIGIN_MISSING' }
    }
    $url = $r.Text.Trim()
    if ($url -match '(?i)github\.com[:/]+([^/]+)/([^/]+?)(?:\.git)?\s*$') {
        $id = $Matches[1] + '/' + $Matches[2]
        return [pscustomobject]@{ Ok = $true; Identity = $id; Reason = '' }
    }
    return [pscustomobject]@{ Ok = $false; Identity = ''; Reason = 'ORIGIN_UNPARSEABLE' }
}

function Get-FinalizerBranchName([string]$RepoRoot) {
    $r = Invoke-FinalizerGit -RepoRoot $RepoRoot -GitArgs @('rev-parse', '--abbrev-ref', 'HEAD')
    if ($r.ExitCode -ne 0) { return '' }
    return $r.Text.Trim()
}

function Get-FinalizerHeadSha([string]$RepoRoot) {
    $r = Invoke-FinalizerGit -RepoRoot $RepoRoot -GitArgs @('rev-parse', 'HEAD')
    if ($r.ExitCode -ne 0) { return '' }
    return $r.Text.Trim()
}

function Get-FinalizerRefSha {
    param([string]$RepoRoot, [string]$Ref)
    $r = Invoke-FinalizerGit -RepoRoot $RepoRoot -GitArgs @('rev-parse', '--verify', $Ref)
    if ($r.ExitCode -ne 0) { return '' }
    return $r.Text.Trim()
}

function ConvertFrom-FinalizerSimpleYaml {
    param([string]$YamlText)
    # Restricted subset: scalars + one-level string lists. No eval.
    $map = @{}
    $lines = $YamlText -split "`r?`n"
    $i = 0
    while ($i -lt $lines.Count) {
        $line = $lines[$i]
        $i++
        if ([string]::IsNullOrWhiteSpace($line)) { continue }
        if ($line -match '^\s*#') { continue }
        if ($line -notmatch '^(?<indent>\s*)(?<key>[A-Za-z0-9_]+)\s*:\s*(?<rest>.*)$') {
            throw "YAML_PARSE_ERROR"
        }
        $indent = $Matches['indent']
        if ($indent.Length -gt 0) { throw "YAML_NESTING_UNSUPPORTED" }
        $key = $Matches['key']
        $rest = $Matches['rest'].Trim()
        if ($rest -eq '|' -or $rest -eq '>') { throw "YAML_BLOCK_SCALAR_UNSUPPORTED" }
        if ($rest -eq '') {
            $list = New-Object System.Collections.Generic.List[string]
            while ($i -lt $lines.Count) {
                $peek = $lines[$i]
                if ($peek -match '^\s*$') { $i++; continue }
                if ($peek -match '^\s*#') { $i++; continue }
                if ($peek -match '^[A-Za-z0-9_]+\s*:') { break }
                if ($peek -match '^\s*-\s+(?<item>.+)$') {
                    $item = $Matches['item'].Trim().Trim('"').Trim("'")
                    [void]$list.Add($item)
                    $i++
                    continue
                }
                throw "YAML_LIST_PARSE_ERROR"
            }
            $map[$key] = @($list.ToArray())
        }
        else {
            $val = $rest.Trim('"').Trim("'")
            $map[$key] = $val
        }
    }
    return $map
}

function Extract-ReadyForFinalizeBlocks([string]$ReportText) {
    $blocks = New-Object System.Collections.Generic.List[string]
    # Require explicit yaml/yml fence language. Bare ``` closers must not reopen a capture
    # that spans into a later READY block (common when Reports also contain ```powershell).
    $rx = [regex]::new('(?ms)^```ya?ml\s*\r?\n(.*?)^```\s*$')
    foreach ($m in $rx.Matches($ReportText)) {
        $body = [string]$m.Groups[1].Value
        if ($body -match '(?m)^\s*status\s*:\s*READY_FOR_FINALIZE\s*$') {
            [void]$blocks.Add($body.Trim())
        }
    }
    # Wrap so PowerShell does not enumerate/unwrap List/string[] on return.
    return [pscustomobject]@{ Blocks = $blocks }
}

function Parse-ReadyForFinalizeReport {
    param(
        [string]$ReportText,
        [string]$ExpectedJobId = '',
        [string]$ExpectedWorkspace = '',
        [string]$ExpectedRepo = '',
        [string]$RepoRootForBinding = ''
    )
    if ([string]::IsNullOrWhiteSpace($ExpectedRepo)) {
        if (-not [string]::IsNullOrWhiteSpace($RepoRootForBinding) `
                -and (Get-Command Resolve-PipelineFinalizerExpectedRepo -ErrorAction SilentlyContinue)) {
            $rb = Resolve-PipelineFinalizerExpectedRepo -RepoRoot $RepoRootForBinding
            if ($rb.Ok) { $ExpectedRepo = [string]$rb.Repo }
        }
        if ([string]::IsNullOrWhiteSpace($ExpectedRepo)) {
            $ExpectedRepo = $script:PipelineFinalizerExpectedRepo
        }
    }
    $extracted = Extract-ReadyForFinalizeBlocks -ReportText $ReportText
    $blockList = $extracted.Blocks
    $blockCount = 0
    if ($null -ne $blockList) { $blockCount = [int]$blockList.Count }
    if ($blockCount -eq 0) {
        return [pscustomobject]@{ Ok = $false; Reason = 'MISSING_READY_BLOCK'; Data = $null }
    }
    if ($blockCount -gt 1) {
        return [pscustomobject]@{ Ok = $false; Reason = 'DUPLICATE_READY_BLOCK'; Data = $null }
    }
    try {
        $map = ConvertFrom-FinalizerSimpleYaml -YamlText ([string]$blockList[0])
    }
    catch {
        $msg = $_.Exception.Message
        if ($msg -match '^(YAML_[A-Z_]+)$') {
            return [pscustomobject]@{ Ok = $false; Reason = 'MALFORMED_READY_BLOCK'; Data = $null; Detail = $msg }
        }
        return [pscustomobject]@{ Ok = $false; Reason = 'MALFORMED_READY_BLOCK'; Data = $null; Detail = 'YAML_PARSE_ERROR' }
    }

    $required = @('status', 'job_id', 'repo', 'workspace_root', 'expected_branch', 'allow_paths')
    foreach ($k in $required) {
        if (-not $map.ContainsKey($k)) {
            return [pscustomobject]@{ Ok = $false; Reason = ('MISSING_FIELD_' + $k); Data = $null }
        }
    }
    if ([string]$map['status'] -ne 'READY_FOR_FINALIZE') {
        return [pscustomobject]@{ Ok = $false; Reason = 'BAD_STATUS'; Data = $null }
    }
    if ($map.ContainsKey('schema_version')) {
        $sv = 0
        if (-not [int]::TryParse([string]$map['schema_version'], [ref]$sv)) {
            return [pscustomobject]@{ Ok = $false; Reason = 'BAD_SCHEMA_VERSION'; Data = $null }
        }
        if ($sv -ne $script:PipelineFinalizerSchemaVersion) {
            return [pscustomobject]@{ Ok = $false; Reason = 'UNSUPPORTED_SCHEMA_VERSION'; Data = $null }
        }
    }

    $allowRaw = @($map['allow_paths'])
    if ($allowRaw.Length -eq 1 -and ($allowRaw[0] -is [string]) -and [string]::IsNullOrWhiteSpace([string]$allowRaw[0])) {
        return [pscustomobject]@{ Ok = $false; Reason = 'EMPTY_ALLOW_PATHS'; Data = $null }
    }
    if ($allowRaw.Length -eq 0) {
        return [pscustomobject]@{ Ok = $false; Reason = 'EMPTY_ALLOW_PATHS'; Data = $null }
    }
    $allow = New-Object System.Collections.Generic.List[string]
    foreach ($a in $allowRaw) {
        $chk = Test-AllowPathToken -Token ([string]$a)
        if (-not $chk.Ok) {
            return [pscustomobject]@{ Ok = $false; Reason = $chk.Reason; Data = $null; Path = $chk.Path }
        }
        [void]$allow.Add($chk.Path)
    }

    $jobId = [string]$map['job_id']
    $repo = [string]$map['repo']
    $ws = Get-FinalizerNormalizedPath ([string]$map['workspace_root'])
    $branch = [string]$map['expected_branch']
    if ([string]::IsNullOrWhiteSpace($jobId) -or [string]::IsNullOrWhiteSpace($repo) -or
        [string]::IsNullOrWhiteSpace($ws) -or [string]::IsNullOrWhiteSpace($branch)) {
        return [pscustomobject]@{ Ok = $false; Reason = 'EMPTY_REQUIRED_SCALAR'; Data = $null }
    }
    if ($repo -ne $ExpectedRepo) {
        return [pscustomobject]@{ Ok = $false; Reason = 'REPO_MISMATCH'; Data = $null }
    }
    if (-not [string]::IsNullOrWhiteSpace($ExpectedJobId) -and $jobId -ne $ExpectedJobId) {
        return [pscustomobject]@{ Ok = $false; Reason = 'JOB_ID_MISMATCH'; Data = $null }
    }
    if (-not [string]::IsNullOrWhiteSpace($ExpectedWorkspace)) {
        $expWs = Get-FinalizerNormalizedPath $ExpectedWorkspace
        if (-not $ws.Equals($expWs, [System.StringComparison]::OrdinalIgnoreCase)) {
            return [pscustomobject]@{ Ok = $false; Reason = 'WORKSPACE_MISMATCH'; Data = $null }
        }
    }

    $commitMessage = ''
    if ($map.ContainsKey('commit_message') -and -not [string]::IsNullOrWhiteSpace([string]$map['commit_message'])) {
        $commitMessage = [string]$map['commit_message']
    }
    else {
        $commitMessage = ('Finalize {0}.' -f $jobId)
    }
    $baseSha = ''
    if ($map.ContainsKey('expected_base_sha')) { $baseSha = [string]$map['expected_base_sha'] }

    $data = [ordered]@{
        schema_version    = $script:PipelineFinalizerSchemaVersion
        status            = 'READY_FOR_FINALIZE'
        job_id            = $jobId
        repo              = $repo
        workspace_root    = $ws
        expected_branch   = $branch
        allow_paths       = @($allow.ToArray())
        commit_message    = $commitMessage
        expected_base_sha = $baseSha
    }
    return [pscustomobject]@{ Ok = $true; Reason = ''; Data = $data }
}

function Resolve-CanonicalAllowPath {
    param([string]$RelPath, [string[]]$AllowPaths)
    $want = (Normalize-AllowPathToken $RelPath).ToLowerInvariant()
    if ([string]::IsNullOrWhiteSpace($want)) { return '' }
    foreach ($a in @($AllowPaths)) {
        $n = Normalize-AllowPathToken $a
        if ($n.ToLowerInvariant() -eq $want) { return $n }
    }
    return (Normalize-AllowPathToken $RelPath)
}

function Test-FinalizerBoundJobInboxIntegrityMatch {
    <#
      Untracked jobs/inbox/<JobId>.md is a known pipeline input iff raw on-disk SHA256
      equals the caller-supplied bound canonical hash (never derived from the file as expected).
    #>
    param(
        [string]$RepoRoot,
        [string]$RelNormalized,
        [string]$JobId,
        [string]$BoundContentSha256
    )
    if ([string]::IsNullOrWhiteSpace($JobId)) { return $null }
    $bound = if ($null -eq $BoundContentSha256) { '' } else { $BoundContentSha256.Trim().ToLowerInvariant() }
    if ($bound -notmatch '^[a-f0-9]{64}$') { return $null }
    $expectRel = (Normalize-AllowPathToken ('jobs/inbox/' + $JobId + '.md')).ToLowerInvariant()
    if ([string]::IsNullOrWhiteSpace($expectRel) -or $RelNormalized -ne $expectRel) { return $null }
    $full = Join-Path $RepoRoot ($expectRel -replace '/', '\')
    if (-not (Test-Path -LiteralPath $full -PathType Leaf)) { return $null }
    try {
        $bytes = [IO.File]::ReadAllBytes($full)
        $diskSha = Get-FinalizerSha256HexFromBytes -Bytes $bytes
        if ($diskSha -ne $bound) { return $null }
        return [pscustomobject]@{ Path = $expectRel; Sha256 = $diskSha }
    }
    catch {
        return $null
    }
}

function Get-WorkingTreeClassification {
    param(
        [string]$RepoRoot,
        [string[]]$AllowPaths,
        [string]$JobId = '',
        [string]$BoundContentSha256 = ''
    )
    $allowSet = @{}
    foreach ($a in @($AllowPaths)) {
        $n = (Normalize-AllowPathToken $a).ToLowerInvariant()
        if (-not [string]::IsNullOrWhiteSpace($n)) { $allowSet[$n] = $true }
    }
    $st = Invoke-FinalizerGit -RepoRoot $RepoRoot -GitArgs @('status', '--porcelain', '-uall')
    if ($st.ExitCode -ne 0) {
        return [pscustomobject]@{
            Ok = $false; Reason = 'GIT_STATUS_FAILED'
            AllowedChanged = @(); UnrelatedChanged = @()
            AllowedUntracked = @(); UnrelatedUntracked = @()
            UnrelatedStaged = @(); AllowedStaged = @()
            IntegrityKnownUntracked = @(); IntegrityKnownSha256 = @()
        }
    }
    $allowedChanged = New-Object System.Collections.Generic.List[string]
    $unrelatedChanged = New-Object System.Collections.Generic.List[string]
    $allowedUntracked = New-Object System.Collections.Generic.List[string]
    $unrelatedUntracked = New-Object System.Collections.Generic.List[string]
    $unrelatedStaged = New-Object System.Collections.Generic.List[string]
    $allowedStaged = New-Object System.Collections.Generic.List[string]
    $integrityKnown = New-Object System.Collections.Generic.List[string]
    $integritySha = New-Object System.Collections.Generic.List[string]

    foreach ($line in @($st.Lines)) {
        if ($null -eq $line) { continue }
        $line = [string]$line
        if ([string]::IsNullOrWhiteSpace($line)) { continue }
        if ($line.Length -lt 4) { continue }
        $x = $line.Substring(0, 1)
        $y = $line.Substring(1, 1)
        $pathPart = $line.Substring(3)
        # rename: "old -> new"
        if ($pathPart -match ' -> ') {
            $pathPart = ($pathPart -split ' -> ', 2)[1]
        }
        $pathPart = $pathPart.Trim('"')
        $rel = (Normalize-AllowPathToken $pathPart).ToLowerInvariant()
        # Trust/lock store is never a finalize candidate; ignore if a fixture lacks .gitignore.
        if ($rel -eq '.pipeline-local' -or $rel.StartsWith('.pipeline-local/')) { continue }
        $isAllowed = $allowSet.ContainsKey($rel)
        $canon = if ($isAllowed) { Resolve-CanonicalAllowPath -RelPath $rel -AllowPaths $AllowPaths } else { $rel }
        $isUntracked = ($x -eq '?' -and $y -eq '?')
        $isStaged = ($x -ne ' ' -and $x -ne '?')
        $isUnstagedWork = ($y -ne ' ' -and $y -ne '?')

        if ($isUntracked) {
            if ($isAllowed) {
                [void]$allowedUntracked.Add($canon)
            }
            else {
                $hit = Test-FinalizerBoundJobInboxIntegrityMatch -RepoRoot $RepoRoot -RelNormalized $rel `
                    -JobId $JobId -BoundContentSha256 $BoundContentSha256
                if ($null -ne $hit) {
                    [void]$integrityKnown.Add([string]$hit.Path)
                    [void]$integritySha.Add([string]$hit.Sha256)
                }
                else {
                    [void]$unrelatedUntracked.Add($rel)
                }
            }
            continue
        }
        if ($isStaged) {
            if ($isAllowed) { [void]$allowedStaged.Add($canon) }
            else { [void]$unrelatedStaged.Add($rel) }
        }
        if ($isUnstagedWork -or $isStaged) {
            if ($isAllowed) {
                if (-not $allowedChanged.Contains($canon)) { [void]$allowedChanged.Add($canon) }
            }
            else {
                if (-not $unrelatedChanged.Contains($rel)) { [void]$unrelatedChanged.Add($rel) }
            }
        }
    }

    $blocked = ($unrelatedChanged.Count -gt 0 -or $unrelatedUntracked.Count -gt 0 -or $unrelatedStaged.Count -gt 0)
    $reason = ''
    if ($unrelatedStaged.Count -gt 0) { $reason = 'UNRELATED_STAGED' }
    elseif ($unrelatedChanged.Count -gt 0) { $reason = 'UNRELATED_MODIFIED' }
    elseif ($unrelatedUntracked.Count -gt 0) { $reason = 'UNRELATED_UNTRACKED' }

    return [pscustomobject]@{
        Ok                      = (-not $blocked)
        Reason                  = $reason
        AllowedChanged          = @($allowedChanged.ToArray())
        UnrelatedChanged        = @($unrelatedChanged.ToArray())
        AllowedUntracked        = @($allowedUntracked.ToArray())
        UnrelatedUntracked      = @($unrelatedUntracked.ToArray())
        UnrelatedStaged         = @($unrelatedStaged.ToArray())
        AllowedStaged           = @($allowedStaged.ToArray())
        IntegrityKnownUntracked = @($integrityKnown.ToArray())
        IntegrityKnownSha256    = @($integritySha.ToArray())
    }
}

function Test-FinalizerSecretContent {
    param([string]$Text, [string]$PathLabel)
    $patterns = @(
        @{ Name = 'BOT_TOKEN'; Rx = '(?i)\b\d{8,12}:[A-Za-z0-9_-]{20,}\b' },
        @{ Name = 'GITHUB_PAT'; Rx = '(?i)\bghp_[A-Za-z0-9]{20,}\b' },
        @{ Name = 'GITHUB_FINE_PAT'; Rx = '(?i)\bgithub_pat_[A-Za-z0-9_]{20,}\b' },
        @{ Name = 'TELEGRAM_ENV_ASSIGN'; Rx = '(?i)TELEGRAM_BOT_TOKEN\s*=\s*\S+' },
        @{ Name = 'PRIVATE_KEY_BLOCK'; Rx = '(?i)-----BEGIN (?:RSA |OPENSSH )?PRIVATE KEY-----' }
    )
    foreach ($p in $patterns) {
        if ($Text -match $p.Rx) {
            return [pscustomobject]@{
                Ok     = $false
                Reason = ('SECRET_LIKE_' + $p.Name)
                Path   = $PathLabel
                Detail = 'REDACTED'
            }
        }
    }
    return [pscustomobject]@{ Ok = $true; Reason = ''; Path = $PathLabel; Detail = '' }
}

function Invoke-FinalizerSecretScan {
    param(
        [string]$RepoRoot,
        [string[]]$CandidatePaths
    )
    $hits = New-Object System.Collections.Generic.List[object]
    foreach ($rel in @($CandidatePaths)) {
        $full = Join-Path $RepoRoot ($rel -replace '/', '\')
        if (-not (Test-Path -LiteralPath $full)) { continue }
        if ((Get-Item -LiteralPath $full).PSIsContainer) { continue }
        try {
            $raw = Get-Content -LiteralPath $full -Raw -Encoding UTF8 -ErrorAction Stop
        }
        catch {
            [void]$hits.Add([pscustomobject]@{ Ok = $false; Reason = 'READ_FAILED'; Path = $rel; Detail = 'REDACTED' })
            continue
        }
        $r = Test-FinalizerSecretContent -Text $raw -PathLabel $rel
        if (-not $r.Ok) { [void]$hits.Add($r) }
    }
    if ($hits.Count -gt 0) {
        return [pscustomobject]@{ Ok = $false; Reason = 'SECRET_SCAN_FAIL'; Hits = @($hits.ToArray()) }
    }
    return [pscustomobject]@{ Ok = $true; Reason = 'PASS'; Hits = @() }
}

function Test-CleanupExpectations {
    param(
        [string]$RepoRoot,
        [string[]]$CandidatePaths
    )
    # PoC: forbid obvious LocalValidation fixture leftovers in candidates.
    foreach ($rel in @($CandidatePaths)) {
        $n = Normalize-AllowPathToken $rel
        if ($n -match '(?i)(^|/)\.pipeline-local/') {
            return [pscustomobject]@{ Ok = $false; Reason = 'CLEANUP_PIPELINE_LOCAL_IN_CANDIDATES' }
        }
        if ($n -match '(?i)(^|/)LOCAL-(AR|GAMMA|FINALIZER)-') {
            return [pscustomobject]@{ Ok = $false; Reason = 'CLEANUP_LOCAL_FIXTURE_NAME' }
        }
    }
    return [pscustomobject]@{ Ok = $true; Reason = '' }
}

function Build-FinalizerDryRunPlan {
    param(
        [hashtable]$Ready,
        [object]$Tree,
        [object]$Secret,
        [string]$HeadSha,
        [string]$OriginMainSha,
        [string]$Branch,
        [string]$RepoIdentity
    )
    $candidates = New-Object System.Collections.Generic.List[string]
    foreach ($p in @($Tree.AllowedChanged + $Tree.AllowedUntracked + $Tree.AllowedStaged)) {
        if (-not $candidates.Contains($p)) { [void]$candidates.Add($p) }
    }
    $plan = [ordered]@{
        result              = 'DRY_RUN_READY'
        job_id              = [string]$Ready['job_id']
        repo                = $RepoIdentity
        workspace_root      = [string]$Ready['workspace_root']
        branch              = $Branch
        candidate_files     = @($candidates.ToArray())
        secret_scan         = 'PASS'
        commit_message      = [string]$Ready['commit_message']
        local_head_sha      = $HeadSha
        origin_main_sha     = $OriginMainSha
        planned_operations  = @(
            'stage (NOT EXECUTED)',
            'commit (NOT EXECUTED)',
            'push (NOT EXECUTED)',
            'verify (NOT EXECUTED)'
        )
        mutations_executed  = @()
    }
    return $plan
}

function Get-FinalizerSha256HexFromText([string]$Text) {
    $enc = New-Object System.Text.UTF8Encoding $false
    return (Get-FinalizerSha256HexFromBytes -Bytes $enc.GetBytes($Text))
}

function Get-FinalizerSha256HexFromBytes {
    param([Parameter(Mandatory = $true)][byte[]]$Bytes)
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        $hash = $sha.ComputeHash($Bytes)
        $sb = New-Object System.Text.StringBuilder
        foreach ($b in $hash) { [void]$sb.AppendFormat('{0:x2}', $b) }
        return $sb.ToString()
    }
    finally { $sha.Dispose() }
}

function Resolve-FinalizerBoundJobContentSha256 {
    <#
      Bound canonical Job content SHA from the intake Job record (never from worktree bytes).
      Prefers content_sha256 (intake/approval binding); accepts bound_content_sha256 alias.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$RepoRoot,
        [Parameter(Mandatory = $true)][string]$JobId
    )
    if ([string]::IsNullOrWhiteSpace($JobId)) { return '' }
    $path = ''
    if (Get-Command Get-JobIntakeJobStatePath -ErrorAction SilentlyContinue) {
        $path = Get-JobIntakeJobStatePath -RepoRoot $RepoRoot -JobId $JobId
    }
    else {
        $safe = ($JobId -replace '[^A-Za-z0-9._-]', '_')
        $path = Join-Path $RepoRoot ('.pipeline-local\job-intake\jobs\' + $safe + '.json')
    }
    if ([string]::IsNullOrWhiteSpace($path) -or -not (Test-Path -LiteralPath $path)) { return '' }
    try {
        $raw = Get-Content -LiteralPath $path -Raw -Encoding UTF8
        if ([string]::IsNullOrWhiteSpace($raw)) { return '' }
        $obj = $raw | ConvertFrom-Json
        $bound = ''
        if ($null -ne $obj.PSObject.Properties['content_sha256']) {
            $bound = [string]$obj.content_sha256
        }
        if ([string]::IsNullOrWhiteSpace($bound) -and
            $null -ne $obj.PSObject.Properties['bound_content_sha256']) {
            $bound = [string]$obj.bound_content_sha256
        }
        $bound = $bound.Trim().ToLowerInvariant()
        if ($bound -notmatch '^[a-f0-9]{64}$') { return '' }
        return $bound
    }
    catch {
        return ''
    }
}

function Get-FinalizerStatePath([string]$Repo) {
    return (Join-Path $Repo '.pipeline-local\pipeline-finalizer-state.json')
}

function New-EmptyFinalizerState {
    return [ordered]@{
        version               = 1
        job_id                = ''
        report_rel            = ''
        ready_fingerprint     = ''
        candidate_fingerprint = ''
        base_sha              = ''
        commit_message        = ''
        created_commit_sha    = ''
        status                = 'IDLE'
        push_ok               = $false
        verify_ok             = $false
        notify_ok             = $false
        notify_error          = ''
        updated_at            = ''
    }
}

function Read-FinalizerState([string]$Path) {
    $empty = New-EmptyFinalizerState
    if (-not (Test-Path -LiteralPath $Path)) { return $empty }
    $raw = Get-Content -LiteralPath $Path -Raw -Encoding UTF8
    if ([string]::IsNullOrWhiteSpace($raw)) { return $empty }
    $obj = $raw | ConvertFrom-Json
    $st = New-EmptyFinalizerState
    foreach ($k in @($st.Keys)) {
        if ($null -ne $obj.PSObject.Properties[$k]) {
            $st[$k] = $obj.$k
        }
    }
    return $st
}

function Save-FinalizerState {
    param([string]$Path, [hashtable]$State)
    $dir = Split-Path -Parent $Path
    if (-not (Test-Path -LiteralPath $dir)) {
        New-Item -ItemType Directory -Force -Path $dir | Out-Null
    }
    $State['updated_at'] = (Get-Date).ToString('o')
    $tmp = $Path + '.tmp'
    $json = ($State | ConvertTo-Json -Depth 8)
    $utf8 = New-Object System.Text.UTF8Encoding $true
    [System.IO.File]::WriteAllText($tmp, $json + "`n", $utf8)
    if (Test-Path -LiteralPath $Path) { Remove-Item -LiteralPath $Path -Force }
    Move-Item -LiteralPath $tmp -Destination $Path -Force
}

function Get-ReadyFingerprint([hashtable]$Ready) {
    $paths = @($Ready['allow_paths'] | ForEach-Object { (Normalize-AllowPathToken $_).ToLowerInvariant() } | Sort-Object)
    $material = @(
        'v1',
        [string]$Ready['job_id'],
        [string]$Ready['repo'],
        (Get-FinalizerNormalizedPath ([string]$Ready['workspace_root'])).ToLowerInvariant(),
        [string]$Ready['expected_branch'],
        [string]$Ready['commit_message'],
        [string]$Ready['expected_base_sha'],
        ($paths -join '|')
    ) -join "`n"
    return (Get-FinalizerSha256HexFromText $material)
}

function Get-CandidateFingerprint {
    param([string]$RepoRoot, [string[]]$CandidatePaths)
    $parts = New-Object System.Collections.Generic.List[string]
    foreach ($rel in (@($CandidatePaths) | Sort-Object)) {
        $n = (Normalize-AllowPathToken $rel).ToLowerInvariant()
        $full = Join-Path $RepoRoot ($n -replace '/', '\')
        if (Test-Path -LiteralPath $full) {
            $bytes = [System.IO.File]::ReadAllBytes($full)
            $sha = [System.Security.Cryptography.SHA256]::Create()
            try {
                $h = ($sha.ComputeHash($bytes) | ForEach-Object { $_.ToString('x2') }) -join ''
            }
            finally { $sha.Dispose() }
            [void]$parts.Add(('{0}:{1}' -f $n, $h))
        }
        else {
            [void]$parts.Add(('{0}:MISSING' -f $n))
        }
    }
    return (Get-FinalizerSha256HexFromText ($parts -join "`n"))
}

function Get-FinalizerDeliverableFingerprint {
    <#
      DISPATCH-082: byte fingerprint of a job's deliverables, excluding the READY
      report itself. Used to detect a tampered deliverable before a drift rebase.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$RepoRoot,
        [string[]]$Paths = @(),
        [string]$ExcludeRel = ''
    )
    $ex = ''
    if (-not [string]::IsNullOrWhiteSpace($ExcludeRel)) {
        $ex = (Normalize-AllowPathToken $ExcludeRel).ToLowerInvariant()
    }
    $keep = New-Object System.Collections.Generic.List[string]
    $seen = @{}
    foreach ($p in @($Paths)) {
        $n = Normalize-AllowPathToken ([string]$p)
        if ([string]::IsNullOrWhiteSpace($n)) { continue }
        $k = $n.ToLowerInvariant()
        if (-not [string]::IsNullOrWhiteSpace($ex) -and $k -eq $ex) { continue }
        if ($seen.ContainsKey($k)) { continue }
        $seen[$k] = $true
        [void]$keep.Add($n)
    }
    return (Get-CandidateFingerprint -RepoRoot $RepoRoot -CandidatePaths @($keep.ToArray()))
}

function Test-FinalizerInstallSurfacePath {
    <#
      DISPATCH-026: installation-surface paths only — any path under scripts/, or
      exactly PIPELINE_INSTALLATION.md.
    #>
    param([string]$RelPath)
    $p = ([string]$RelPath -replace '\\', '/').Trim()
    if ([string]::IsNullOrWhiteSpace($p)) { return $false }
    if ($p -eq 'PIPELINE_INSTALLATION.md') { return $true }
    if ($p.StartsWith('scripts/', [System.StringComparison]::OrdinalIgnoreCase)) { return $true }
    if ($p.Equals('scripts', [System.StringComparison]::OrdinalIgnoreCase)) { return $true }
    return $false
}

function Test-FinalizerInboxPaperPath {
    <#
      DISPATCH-082: a job-paper arrival under jobs/inbox/ is benign drift.
      The installation-surface rule is unchanged.
    #>
    param([string]$RelPath)
    $p = ([string]$RelPath -replace '\\', '/').Trim()
    if ([string]::IsNullOrWhiteSpace($p)) { return $false }
    if ($p.Equals('jobs/inbox', [System.StringComparison]::OrdinalIgnoreCase)) { return $true }
    if ($p.StartsWith('jobs/inbox/', [System.StringComparison]::OrdinalIgnoreCase)) { return $true }
    return $false
}

function Test-FinalizerBenignDriftPath {
    param([string]$RelPath)
    if (Test-FinalizerInstallSurfacePath -RelPath $RelPath) { return $true }
    if (Test-FinalizerInboxPaperPath -RelPath $RelPath) { return $true }
    return $false
}

function Test-FinalizerInstallOnlyBaseDrift {
    <#
      DISPATCH-026: when expected_base_sha differs from tip, accept tip as publication
      base iff expected is an ancestor AND every commit in expected..tip touches ONLY
      installation-surface paths (per-commit name list, not aggregate diff).
      DISPATCH-082: a path is also benign when it is a job-paper arrival under jobs/inbox/.
      Any other path refuses. NonBenignPaths names those paths.
      DISPATCH-029: BASE_SHA_MISMATCH results carry expected_base_sha, local_head_sha,
      and canonical_tip_sha (when provided / fetched) for diagnostics only.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$RepoRoot,
        [Parameter(Mandatory = $true)][string]$ExpectedBaseSha,
        [Parameter(Mandatory = $true)][string]$TipSha,
        [string]$CanonicalTipSha = ''
    )
    $exp = ([string]$ExpectedBaseSha).Trim().ToLowerInvariant()
    $tip = ([string]$TipSha).Trim().ToLowerInvariant()
    $canon = ([string]$CanonicalTipSha).Trim().ToLowerInvariant()
    if ([string]::IsNullOrWhiteSpace($canon)) {
        # Best-effort: use origin/main tip when available (diagnostics only).
        try {
            $om = Invoke-FinalizerGit -RepoRoot $RepoRoot -GitArgs @('rev-parse', 'origin/main')
            if ($om.ExitCode -eq 0) {
                $canon = ([string]$om.Text).Trim().ToLowerInvariant()
            }
        } catch { $canon = '' }
    }
    $mismatch = {
        param([int]$Count = 0, [string[]]$BadPaths = @())
        return [pscustomobject]@{
            Ok                 = $false
            Accepted           = $false
            Reason             = 'BASE_SHA_MISMATCH'
            CommitCount        = $Count
            NonBenignPaths     = @($BadPaths)
            expected_base_sha  = $exp
            local_head_sha     = $tip
            canonical_tip_sha  = $canon
        }
    }
    if ([string]::IsNullOrWhiteSpace($exp) -or [string]::IsNullOrWhiteSpace($tip)) {
        return (& $mismatch 0)
    }
    if ($exp -eq $tip) {
        return [pscustomobject]@{
            Ok = $true; Accepted = $false; Reason = ''; CommitCount = 0
            expected_base_sha = $exp; local_head_sha = $tip; canonical_tip_sha = $canon
        }
    }
    $anc = Invoke-FinalizerGit -RepoRoot $RepoRoot -GitArgs @('merge-base', '--is-ancestor', $exp, $tip)
    if ($anc.ExitCode -ne 0) {
        return (& $mismatch 0)
    }
    $rev = Invoke-FinalizerGit -RepoRoot $RepoRoot -GitArgs @('rev-list', '--reverse', ($exp + '..' + $tip))
    if ($rev.ExitCode -ne 0) {
        return (& $mismatch 0)
    }
    $commits = @()
    foreach ($line in @($rev.Text -split '\r?\n')) {
        $c = ([string]$line).Trim().ToLowerInvariant()
        if ($c -match '^[0-9a-f]{40}$') { $commits += $c }
    }
    if ($commits.Count -eq 0) {
        return (& $mismatch 0 @())
    }
    $bad = New-Object System.Collections.Generic.List[string]
    $seenBad = @{}
    foreach ($csha in $commits) {
        $dt = Invoke-FinalizerGit -RepoRoot $RepoRoot -GitArgs @(
            'diff-tree', '--no-commit-id', '--name-only', '-r', $csha
        )
        if ($dt.ExitCode -ne 0) {
            return (& $mismatch 0 @())
        }
        foreach ($line in @($dt.Text -split '\r?\n')) {
            $path = ([string]$line).Trim()
            if ([string]::IsNullOrWhiteSpace($path)) { continue }
            if (Test-FinalizerBenignDriftPath -RelPath $path) { continue }
            $key = ($path -replace '\\', '/').ToLowerInvariant()
            if ($seenBad.ContainsKey($key)) { continue }
            $seenBad[$key] = $true
            [void]$bad.Add(($path -replace '\\', '/'))
        }
    }
    if ($bad.Count -gt 0) {
        return (& $mismatch $commits.Count @($bad.ToArray()))
    }
    return [pscustomobject]@{
        Ok = $true; Accepted = $true; Reason = ''; CommitCount = $commits.Count
        NonBenignPaths = @()
        expected_base_sha = $exp; local_head_sha = $tip; canonical_tip_sha = $canon
    }
}

function Get-RemoteBaseRelation {
    param([string]$RepoRoot, [string]$HeadSha, [string]$OriginMainSha)
    if ([string]::IsNullOrWhiteSpace($HeadSha) -or [string]::IsNullOrWhiteSpace($OriginMainSha)) {
        return [pscustomobject]@{ Relation = 'UNKNOWN'; Reason = 'SHA_MISSING' }
    }
    if ($HeadSha.ToLowerInvariant() -eq $OriginMainSha.ToLowerInvariant()) {
        return [pscustomobject]@{ Relation = 'EQUAL'; Reason = '' }
    }
    $a = Invoke-FinalizerGit -RepoRoot $RepoRoot -GitArgs @('merge-base', '--is-ancestor', $OriginMainSha, $HeadSha)
    if ($a.ExitCode -eq 0) {
        return [pscustomobject]@{ Relation = 'LOCAL_AHEAD'; Reason = '' }
    }
    $b = Invoke-FinalizerGit -RepoRoot $RepoRoot -GitArgs @('merge-base', '--is-ancestor', $HeadSha, $OriginMainSha)
    if ($b.ExitCode -eq 0) {
        return [pscustomobject]@{ Relation = 'REMOTE_AHEAD'; Reason = 'REMOTE_ADVANCED' }
    }
    return [pscustomobject]@{ Relation = 'DIVERGED'; Reason = 'DIVERGED' }
}

function Get-CommitParentSha {
    param([string]$RepoRoot, [string]$CommitSha)
    $r = Invoke-FinalizerGit -RepoRoot $RepoRoot -GitArgs @('rev-parse', ($CommitSha + '^'))
    if ($r.ExitCode -ne 0) { return '' }
    return $r.Text.Trim()
}

function Get-StagedPaths([string]$RepoRoot) {
    $r = Invoke-FinalizerGit -RepoRoot $RepoRoot -GitArgs @('diff', '--cached', '--name-only', '-z')
    if ($r.ExitCode -ne 0) { return @() }
    if ([string]::IsNullOrWhiteSpace($r.Text)) { return @() }
    # Fallback without -z null splitting issues on PS: use non-z
    $r2 = Invoke-FinalizerGit -RepoRoot $RepoRoot -GitArgs @('diff', '--cached', '--name-only')
    $paths = @()
    foreach ($line in @($r2.Lines)) {
        $p = (Normalize-AllowPathToken ([string]$line)).ToLowerInvariant()
        if (-not [string]::IsNullOrWhiteSpace($p)) { $paths += $p }
    }
    return $paths
}

function Test-IndexMatchesAllowPaths {
    param([string]$RepoRoot, [string[]]$AllowPaths, [string[]]$ExpectedCandidates)
    $allow = @{}
    foreach ($a in @($AllowPaths)) {
        $n = (Normalize-AllowPathToken $a).ToLowerInvariant()
        if (-not [string]::IsNullOrWhiteSpace($n)) { $allow[$n] = $true }
    }
    $staged = @(Get-StagedPaths -RepoRoot $RepoRoot)
    if ($staged.Length -eq 0) {
        return [pscustomobject]@{ Ok = $false; Reason = 'EMPTY_INDEX_AFTER_STAGE' }
    }
    foreach ($s in $staged) {
        if (-not $allow.ContainsKey($s)) {
            return [pscustomobject]@{ Ok = $false; Reason = 'UNRELATED_STAGED_FILE'; Path = $s }
        }
    }
    foreach ($c in @($ExpectedCandidates)) {
        $canon = Resolve-CanonicalAllowPath -RelPath $c -AllowPaths $AllowPaths
        $n = $canon.ToLowerInvariant()
        if ([string]::IsNullOrWhiteSpace($n)) { continue }
        if (-not ($staged -contains $n)) {
            # Candidate might already match HEAD content; require presence only if still dirty vs HEAD.
            # Always probe with allow_paths-canonical casing (lowercase pathspecs can miss on Windows).
            $chk = Invoke-FinalizerGit -RepoRoot $RepoRoot -GitArgs @('status', '--porcelain', '--', $canon)
            if (-not [string]::IsNullOrWhiteSpace($chk.Text)) {
                return [pscustomobject]@{ Ok = $false; Reason = 'CANDIDATE_NOT_STAGED'; Path = $canon }
            }
        }
    }
    return [pscustomobject]@{ Ok = $true; Reason = ''; Staged = $staged }
}

function Send-FinalizerCompletionNotification {
    param(
        [string]$JobId,
        [string]$Branch,
        [string]$CommitSha,
        [switch]$ForceFail
    )
    if ($ForceFail) {
        return [pscustomobject]@{ Ok = $false; Reason = 'INJECTED_TELEGRAM_FAIL' }
    }
    if ($env:FINALIZER_TEST_TELEGRAM_FAIL -eq '1') {
        return [pscustomobject]@{ Ok = $false; Reason = 'INJECTED_TELEGRAM_FAIL' }
    }
    $bot = $null
    $chat = $null
    try {
        if (Get-Command Get-PipelineEnvValue -ErrorAction SilentlyContinue) {
            $bot = Get-PipelineEnvValue -Name 'TELEGRAM_BOT_TOKEN'
            $chat = Get-PipelineEnvValue -Name 'TELEGRAM_CHAT_ID'
        }
        else {
            $bot = [Environment]::GetEnvironmentVariable('TELEGRAM_BOT_TOKEN', 'User')
            if ([string]::IsNullOrWhiteSpace($bot)) { $bot = [Environment]::GetEnvironmentVariable('TELEGRAM_BOT_TOKEN', 'Process') }
            $chat = [Environment]::GetEnvironmentVariable('TELEGRAM_CHAT_ID', 'User')
            if ([string]::IsNullOrWhiteSpace($chat)) { $chat = [Environment]::GetEnvironmentVariable('TELEGRAM_CHAT_ID', 'Process') }
        }
        if ([string]::IsNullOrWhiteSpace($bot) -or [string]::IsNullOrWhiteSpace($chat)) {
            return [pscustomobject]@{ Ok = $false; Reason = 'TELEGRAM_ENV_MISSING' }
        }
        if (-not (Get-Command Invoke-TelegramApiJson -ErrorAction SilentlyContinue)) {
            return [pscustomobject]@{ Ok = $false; Reason = 'TELEGRAM_HELPER_MISSING' }
        }
        $check = [string]([char]0x2705)
        $short = $CommitSha
        if ($short.Length -gt 12) { $short = $short.Substring(0, 12) }
        $text = @(
            ($check + ' Job finalized'),
            ('Job: {0}' -f $JobId),
            ('Branch: {0}' -f $Branch),
            ('Commit: {0}' -f $short),
            'State: FINALIZED'
        ) -join "`n"
        $resp = Invoke-TelegramApiJson -Token $bot -Method 'sendMessage' -Payload @{
            chat_id                  = $chat
            text                     = $text
            disable_web_page_preview = $true
        }
        if ($resp -and $resp.ok -eq $true) {
            return [pscustomobject]@{ Ok = $true; Reason = '' }
        }
        return [pscustomobject]@{ Ok = $false; Reason = 'TELEGRAM_API_NOT_OK' }
    }
    catch {
        return [pscustomobject]@{ Ok = $false; Reason = 'TELEGRAM_SEND_EXCEPTION' }
    }
    finally {
        $bot = $null
        $chat = $null
    }
}

function Build-CandidateList {
    param([object]$Tree, [string[]]$AllowPaths, [string]$ReportRel)
    $candidates = @()
    foreach ($p in @($Tree.AllowedChanged + $Tree.AllowedUntracked + $Tree.AllowedStaged)) {
        $canon = Resolve-CanonicalAllowPath -RelPath $p -AllowPaths $AllowPaths
        if ($candidates -notcontains $canon) { $candidates += $canon }
    }
    $reportCanon = Resolve-CanonicalAllowPath -RelPath $ReportRel -AllowPaths $AllowPaths
    $reportLower = $reportCanon.ToLowerInvariant()
    $allowNorm = @($AllowPaths | ForEach-Object { (Normalize-AllowPathToken $_).ToLowerInvariant() })
    if ($allowNorm -contains $reportLower) {
        $already = $false
        foreach ($c in $candidates) {
            if ((Normalize-AllowPathToken $c).ToLowerInvariant() -eq $reportLower) { $already = $true; break }
        }
        if (-not $already -and -not [string]::IsNullOrWhiteSpace($reportCanon)) {
            $candidates += $reportCanon
        }
    }
    return $candidates
}

