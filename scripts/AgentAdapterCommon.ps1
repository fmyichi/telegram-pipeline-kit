<#
.SYNOPSIS
  Vendor-neutral Agent Adapter Core helpers (dot-source only).

.DESCRIPTION
  Task spool, schema validation, routing policy stubs, fixture adapter.
  Does NOT launch Cursor/Codex/Dots or any vendor runtime.
#>

Set-StrictMode -Version Latest

$script:AgentAdapterSchemaVersion = 1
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
    throw 'RepoBindingCommon must be available before AgentAdapterCommon'
}
$script:AgentAdapterExpectedRepo = [string]$script:PipelineRepoBindingDefaultRepo
$script:AgentAdapterStaleSec = 900
$script:AgentAdapterDefaultTimeoutSec = 600
$script:AgentAdapterMaxTimeoutSec = 3600

$script:AgentAdapterForbiddenKeys = @(
    'command', 'shell', 'powershell', 'bash', 'cmd', 'script', 'iex',
    'invoke_expression', 'argv', 'executable', 'cwd_override',
    'script_path', 'scriptpath', 'executable_path', 'exepath',
    'bot_token', 'api_token', 'password', 'secret', 'telegram_bot_token',
    'commit', 'push', 'force_push', 'finalize_apply', 'cursor_api_key'
)

$script:AgentAdapterCapabilityClasses = @{
    'repo_read'            = 1
    'bounded_edit'         = 1
    'structured_result'    = 1
    'noninteractive_exec'  = 1
    'declares_shell_need'  = 1
    'typed_op_handoff'     = 1
    'continuation_resume'  = 1
}

$script:AgentAdapterTypedOps = @{
    'REPO_STATUS'     = 1
    'READ_JOB_STATE'  = 1
    'RUN_VALIDATION'  = 1
    'VERIFY_REMOTE'   = 1
    'FINALIZE_JOB'    = 1
    'SYNC_REPOSITORY' = 1
}

$script:AgentAdapterTerminal = @(
    'SUCCEEDED', 'FAILED', 'BLOCKED', 'CANCELLED', 'TIMED_OUT'
)

# Configured allowlist — opaque adapter ids only (no executable paths in Core).
$script:AgentAdapterRouting = @{
    allowlist                       = @('fixture_v1', 'cursor_cli_v1')
    fallback_on_unavailable         = $false
    fallback_on_capability_mismatch = $false
}

# Reserved mobile-first docs Jobs: JOB-MOBILE-FIRST-DOCS-<IDENTIFIER> only.
# create-only single Markdown under docs/mobile-first-<identifier-lower>.md; cursor_cli_v1 required.
$script:AgentAdapterMobileFirstDocsJobPrefix = 'JOB-MOBILE-FIRST-DOCS-'
$script:AgentAdapterMobileFirstDocsReservedIds = @{
    'TELEGRAM-SINGLE-JOB' = $true
}
$script:AgentAdapterMobileFirstDocsPromptMode = 'mobile_first_docs_single_create'

# Reserved Telegram development-entry pilot Jobs: JOB-TELEGRAM-DEV-ENTRY-* only.
# create/update single Markdown under docs/telegram-pilot/work/<id>.md; cursor_cli_v1 required.
$script:AgentAdapterTelegramDevEntryJobPrefix = 'JOB-TELEGRAM-DEV-ENTRY-'
$script:AgentAdapterTelegramDevEntryAllowRoot = 'docs/telegram-pilot/work'
$script:AgentAdapterTelegramDevEntryPromptMode = 'telegram_dev_entry_pilot'

# LocalValidation only for generic fixture_v1 canned results (DISPATCH-017).
$script:AgentAdapterFixtureLocalValidation = $null

function Get-AgentAdapterRoot([string]$RepoRoot) {
    return (Join-Path $RepoRoot '.pipeline-local\agent-adapter')
}

function Get-AgentAdapterTasksDir([string]$RepoRoot, [string]$Leaf) {
    return (Join-Path (Get-AgentAdapterRoot $RepoRoot) ("tasks\" + $Leaf))
}

function Get-AgentAdapterResultsDir([string]$RepoRoot) {
    return (Join-Path (Get-AgentAdapterRoot $RepoRoot) 'results')
}

function Get-AgentAdapterIdempotencyPath([string]$RepoRoot) {
    return (Join-Path (Get-AgentAdapterRoot $RepoRoot) 'idempotency.json')
}

function Initialize-AgentAdapterSpool([string]$RepoRoot) {
    foreach ($leaf in @('pending', 'processing', 'done', 'rejected')) {
        $d = Get-AgentAdapterTasksDir -RepoRoot $RepoRoot -Leaf $leaf
        if (-not (Test-Path -LiteralPath $d)) {
            New-Item -ItemType Directory -Force -Path $d | Out-Null
        }
    }
    $rd = Get-AgentAdapterResultsDir $RepoRoot
    if (-not (Test-Path -LiteralPath $rd)) {
        New-Item -ItemType Directory -Force -Path $rd | Out-Null
    }
}

function Test-AgentAdapterEmptyEnumerable($Value) {
    if ($null -eq $Value) { return $false }
    if ($Value -is [string]) { return $false }
    if ($Value -isnot [System.Collections.IEnumerable]) { return $false }
    foreach ($one in $Value) { return $false }
    return $true
}

function Set-AgentAdapterConvertedField($Out, [string]$Key, $Original, $Converted) {
    # DISPATCH-075: only an explicit empty external_changed_paths stays a list.
    # Every other empty list still returns nothing and arrives as null.
    if ($Key -eq 'external_changed_paths' -and $null -eq $Converted -and (Test-AgentAdapterEmptyEnumerable $Original)) {
        $Out[$Key] = @()
        return
    }
    $Out[$Key] = $Converted
}

function ConvertTo-AgentAdapterHashtable($Obj) {
    <#
      DISPATCH-021 unwrap rule: before the pscustomobject property walk, if
      PSObject.BaseObject is a scalar (string or ValueType) that is not an
      IDictionary and not a non-string IEnumerable, return BaseObject unchanged.
      This keeps ForEach/Where pipeline-wrapped strings as path text instead of
      converting ETS props into @{ Length = <int> }. Genuine PSCustomObjects,
      IDictionary, IEnumerable, and plain scalars stay on the previous paths.
    #>
    if ($null -eq $Obj) { return $null }
    if ($Obj -is [hashtable]) {
        $out = @{}
        foreach ($k in $Obj.Keys) {
            Set-AgentAdapterConvertedField $out ([string]$k) $Obj[$k] (ConvertTo-AgentAdapterHashtable $Obj[$k])
        }
        return $out
    }
    if ($Obj -is [System.Collections.IDictionary]) {
        $out = @{}
        foreach ($k in @($Obj.Keys)) {
            Set-AgentAdapterConvertedField $out ([string]$k) $Obj[$k] (ConvertTo-AgentAdapterHashtable $Obj[$k])
        }
        return $out
    }
    # DISPATCH-021: unwrap PSObject-wrapped scalars (e.g. Where-Object ETS strings).
    if ($null -ne $Obj.PSObject -and $null -ne $Obj.PSObject.BaseObject) {
        $base = $Obj.PSObject.BaseObject
        $baseIsDict = ($base -is [hashtable]) -or ($base -is [System.Collections.IDictionary])
        $baseIsEnum = ($base -is [System.Collections.IEnumerable]) -and -not ($base -is [string])
        $baseIsScalar = ($base -is [string]) -or ($base -is [ValueType])
        if ($baseIsScalar -and -not $baseIsDict -and -not $baseIsEnum) {
            return $base
        }
    }
    if ($Obj -is [pscustomobject]) {
        $out = @{}
        foreach ($p in $Obj.PSObject.Properties) {
            Set-AgentAdapterConvertedField $out ([string]$p.Name) $p.Value (ConvertTo-AgentAdapterHashtable $p.Value)
        }
        return $out
    }
    if ($Obj -is [System.Collections.IEnumerable] -and -not ($Obj -is [string])) {
        $list = New-Object System.Collections.Generic.List[object]
        foreach ($item in $Obj) { [void]$list.Add((ConvertTo-AgentAdapterHashtable $item)) }
        return @($list.ToArray())
    }
    return $Obj
}

function Test-AgentAdapterForbiddenFields {
    param($Node, [string]$Path = '')
    if ($null -eq $Node) {
        return [pscustomobject]@{ Ok = $true; Reason = ''; Path = '' }
    }
    if ($Node -is [hashtable] -or $Node -is [System.Collections.IDictionary]) {
        foreach ($k in @($Node.Keys)) {
            $key = [string]$k
            $childPath = if ($Path) { "$Path.$key" } else { $key }
            $kl = $key.ToLowerInvariant()
            foreach ($bad in $script:AgentAdapterForbiddenKeys) {
                if ($kl -eq $bad -or $kl -replace '_', '' -eq ($bad -replace '_', '')) {
                    return [pscustomobject]@{ Ok = $false; Reason = 'FORBIDDEN_FIELD'; Path = $childPath }
                }
            }
            if ($kl -match '(script.?path|executable|invoke.?expression|api.?key)') {
                return [pscustomobject]@{ Ok = $false; Reason = 'FORBIDDEN_FIELD'; Path = $childPath }
            }
            $sub = Test-AgentAdapterForbiddenFields -Node $Node[$k] -Path $childPath
            if (-not $sub.Ok) { return $sub }
        }
        return [pscustomobject]@{ Ok = $true; Reason = ''; Path = '' }
    }
    if ($Node -is [System.Collections.IEnumerable] -and -not ($Node -is [string])) {
        $i = 0
        foreach ($item in $Node) {
            $sub = Test-AgentAdapterForbiddenFields -Node $item -Path ("{0}[{1}]" -f $Path, $i)
            if (-not $sub.Ok) { return $sub }
            $i++
        }
    }
    return [pscustomobject]@{ Ok = $true; Reason = ''; Path = '' }
}

function ConvertTo-AgentAdapterCanonicalJson($Obj) {
    if ($null -eq $Obj) { return 'null' }
    if ($Obj -is [bool]) { if ($Obj) { return 'true' } else { return 'false' } }
    if ($Obj -is [int] -or $Obj -is [long] -or $Obj -is [double] -or $Obj -is [decimal]) {
        return ([string]$Obj)
    }
    if ($Obj -is [string]) {
        return ('"' + ($Obj -replace '\\', '\\\\' -replace '"', '\"') + '"')
    }
    if ($Obj -is [hashtable] -or $Obj -is [System.Collections.IDictionary]) {
        $parts = New-Object System.Collections.Generic.List[string]
        foreach ($k in ($Obj.Keys | ForEach-Object { [string]$_ } | Sort-Object)) {
            [void]$parts.Add(('"' + $k + '":' + (ConvertTo-AgentAdapterCanonicalJson $Obj[$k])))
        }
        return '{' + ($parts -join ',') + '}'
    }
    if ($Obj -is [System.Collections.IEnumerable]) {
        $parts = New-Object System.Collections.Generic.List[string]
        foreach ($item in $Obj) { [void]$parts.Add((ConvertTo-AgentAdapterCanonicalJson $item)) }
        return '[' + ($parts -join ',') + ']'
    }
    return ('"' + ([string]$Obj -replace '\\', '\\\\' -replace '"', '\"') + '"')
}

function Get-AgentAdapterFingerprint([hashtable]$Request) {
    $json = ConvertTo-AgentAdapterCanonicalJson $Request
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        $bytes = [System.Text.Encoding]::UTF8.GetBytes($json)
        $hash = $sha.ComputeHash($bytes)
        return ([BitConverter]::ToString($hash) -replace '-', '').ToLowerInvariant()
    }
    finally { $sha.Dispose() }
}

function Protect-AgentAdapterSecrets($Obj) {
    if ($null -eq $Obj) { return $null }
    if ($Obj -is [string]) {
        $s = [string]$Obj
        if ($s -match '(?i)(TELEGRAM_BOT_TOKEN|BOT_TOKEN|API_TOKEN|PASSWORD|CURSOR_API_KEY)\s*=') {
            return '[REDACTED]'
        }
        if ($s -match '(?i)\b[0-9]+:[A-Za-z0-9_-]{30,}\b') { return '[REDACTED_BOT_LIKE]' }
        return $s
    }
    if ($Obj -is [hashtable] -or $Obj -is [System.Collections.IDictionary]) {
        $out = @{}
        foreach ($k in @($Obj.Keys)) {
            $kl = ([string]$k).ToLowerInvariant()
            if ($kl -match 'token|secret|password|bot|api_key|auth') {
                $out[[string]$k] = '[REDACTED]'
            }
            else {
                Set-AgentAdapterConvertedField $out ([string]$k) $Obj[$k] (Protect-AgentAdapterSecrets $Obj[$k])
            }
        }
        return $out
    }
    if ($Obj -is [System.Collections.IEnumerable] -and -not ($Obj -is [string])) {
        $list = New-Object System.Collections.Generic.List[object]
        foreach ($item in $Obj) { [void]$list.Add((Protect-AgentAdapterSecrets $item)) }
        return @($list.ToArray())
    }
    return $Obj
}

function Read-AgentAdapterIdempotencyStore([string]$Path) {
    if (-not (Test-Path -LiteralPath $Path)) { return @{} }
    try {
        $raw = Get-Content -LiteralPath $Path -Raw -Encoding UTF8
        if ([string]::IsNullOrWhiteSpace($raw)) { return @{} }
        return (ConvertTo-AgentAdapterHashtable ($raw | ConvertFrom-Json))
    }
    catch { return @{} }
}

function Save-AgentAdapterIdempotencyStore([string]$Path, [hashtable]$Store) {
    $dir = Split-Path -Parent $Path
    if (-not (Test-Path -LiteralPath $dir)) {
        New-Item -ItemType Directory -Force -Path $dir | Out-Null
    }
    $json = $Store | ConvertTo-Json -Depth 12 -Compress
    $tmp = $Path + '.tmp'
    Set-Content -LiteralPath $tmp -Value $json -Encoding UTF8
    Move-Item -LiteralPath $tmp -Destination $Path -Force
}

function Write-AgentAdapterAudit {
    param([string]$RepoRoot, [hashtable]$Record)
    Initialize-AgentAdapterSpool $RepoRoot
    $dir = Get-AgentAdapterRoot $RepoRoot
    $auditId = [guid]::NewGuid().ToString('n')
    $Record['audit_id'] = $auditId
    $safe = Protect-AgentAdapterSecrets $Record
    $path = Join-Path $dir ($auditId + '.json')
    ($safe | ConvertTo-Json -Depth 12) | Set-Content -LiteralPath $path -Encoding UTF8
    $idx = Join-Path $dir 'audit.jsonl'
    Add-Content -LiteralPath $idx -Value (($safe | ConvertTo-Json -Depth 8 -Compress)) -Encoding UTF8
    return $auditId
}

function Move-AgentAdapterAtomic([string]$Source, [string]$Destination) {
    if (-not (Test-Path -LiteralPath $Source)) {
        return [pscustomobject]@{ Ok = $false; Reason = 'SOURCE_MISSING' }
    }
    $destDir = Split-Path -Parent $Destination
    if (-not (Test-Path -LiteralPath $destDir)) {
        New-Item -ItemType Directory -Force -Path $destDir | Out-Null
    }
    if (Test-Path -LiteralPath $Destination) {
        return [pscustomobject]@{ Ok = $false; Reason = 'DEST_EXISTS' }
    }
    try {
        [System.IO.File]::Move($Source, $Destination)
        return [pscustomobject]@{ Ok = $true; Reason = '' }
    }
    catch {
        return [pscustomobject]@{ Ok = $false; Reason = 'MOVE_FAILED' }
    }
}

function Get-AgentAdapterSafeFileName([string]$Id) {
    if ([string]::IsNullOrWhiteSpace($Id)) { return '' }
    if ($Id -notmatch '^[A-Za-z0-9._-]{8,128}$') { return '' }
    return ($Id + '.json')
}

function Test-AgentAdapterEditScopePath {
    param([string]$Rel, [string[]]$AllowPaths)
    $t = $Rel -replace '\\', '/'
    $t = $t.Trim().TrimStart('/')
    if ([string]::IsNullOrWhiteSpace($t)) { return $false }
    if ($t -match '\.\.|^[a-zA-Z]:' -or $t.StartsWith('/')) { return $false }
    foreach ($a in @($AllowPaths)) {
        $ap = ($a -replace '\\', '/').Trim().TrimStart('/')
        if ($t -eq $ap -or $t.StartsWith($ap.TrimEnd('/') + '/')) { return $true }
    }
    return $false
}

function Test-AgentAdapterContiguousIntKeyMap {
    param($Dict)
    if ($null -eq $Dict) { return $false }
    if (-not ($Dict -is [hashtable] -or $Dict -is [System.Collections.IDictionary])) { return $false }
    $keys = @($Dict.Keys)
    $n = $keys.Count
    $seen = New-Object 'System.Collections.Generic.HashSet[int]'
    foreach ($k in $keys) {
        $asInt = 0
        if (-not [int]::TryParse([string]$k, [ref]$asInt)) { return $false }
        if ($asInt -lt 0 -or $asInt -ge $n) { return $false }
        if (-not $seen.Add($asInt)) { return $false }
    }
    return ($seen.Count -eq $n)
}

function Get-AgentAdapterMapValueByIntIndex {
    param($Dict, [int]$Index)
    if ($Dict.ContainsKey($Index)) { return $Dict[$Index] }
    if ($Dict.ContainsKey([string]$Index)) { return $Dict[[string]$Index] }
    foreach ($k in @($Dict.Keys)) {
        $asInt = 0
        if ([int]::TryParse([string]$k, [ref]$asInt) -and $asInt -eq $Index) { return $Dict[$k] }
    }
    return $null
}

function Get-AgentAdapterChangedPathElementString {
    <#
      DISPATCH-021: recover a path string from one changed_paths element.
      Allowed: string (incl. BaseObject unwrap); DictionaryEntry with string Value;
      IDictionary with string entry 'Value'. Anything else (e.g. @{Length=48}) fails.
    #>
    param($Item)
    if ($null -eq $Item) {
        return [pscustomobject]@{ Ok = $false; Path = ''; Shape = 'null' }
    }
    if ($Item -is [string]) {
        return [pscustomobject]@{ Ok = $true; Path = [string]$Item; Shape = 'string' }
    }
    # Wrapped string that no longer -is [string] but still exposes BaseObject text.
    if ($Item -is [pscustomobject] -and $null -ne $Item.PSObject -and
        $null -ne $Item.PSObject.BaseObject -and ($Item.PSObject.BaseObject -is [string])) {
        return [pscustomobject]@{ Ok = $true; Path = [string]$Item.PSObject.BaseObject; Shape = 'string' }
    }
    if ($Item -is [System.Collections.DictionaryEntry]) {
        if ($Item.Value -is [string]) {
            return [pscustomobject]@{ Ok = $true; Path = [string]$Item.Value; Shape = 'dictionary_entry' }
        }
        $shapeDe = if ($null -eq $Item.Value) { 'DictionaryEntry:null' } else { $Item.Value.GetType().FullName }
        return [pscustomobject]@{ Ok = $false; Path = ''; Shape = $shapeDe }
    }
    if ($Item -is [hashtable] -or $Item -is [System.Collections.IDictionary]) {
        $hasValue = $false
        $v = $null
        if ($Item -is [hashtable]) {
            if ($Item.ContainsKey('Value')) { $hasValue = $true; $v = $Item['Value'] }
        }
        elseif ($Item.Contains('Value')) {
            $hasValue = $true
            $v = $Item['Value']
        }
        if ($hasValue -and ($v -is [string])) {
            return [pscustomobject]@{ Ok = $true; Path = [string]$v; Shape = 'dict_value' }
        }
        return [pscustomobject]@{ Ok = $false; Path = ''; Shape = $Item.GetType().FullName }
    }
    if ($Item -is [pscustomobject]) {
        return [pscustomobject]@{ Ok = $false; Path = ''; Shape = $Item.GetType().FullName }
    }
    return [pscustomobject]@{ Ok = $false; Path = ''; Shape = $Item.GetType().FullName }
}

function Normalize-AgentAdapterChangedPaths {
    <#
      DISPATCH-017: flatten changed_paths to string[] at the conversion boundary.
      Map row (IDictionary keys exactly 0..n-1) recovers values in key order.
      DISPATCH-021: IDictionary/PSCustomObject elements fail closed unless they
      expose a string path via DictionaryEntry.Value or IDictionary['Value'].
      Never emit a stringified type name as a path.
    #>
    param($Raw)
    if ($null -eq $Raw) {
        return [pscustomobject]@{
            Ok = $true; Paths = @(); Reason = ''; Shape = 'null'
            RecoveredFromMap = $false
        }
    }
    if ($Raw -is [string]) {
        return [pscustomobject]@{
            Ok = $true; Paths = @([string]$Raw); Reason = ''; Shape = 'string'
            RecoveredFromMap = $false
        }
    }
    if ($Raw -is [hashtable] -or $Raw -is [System.Collections.IDictionary]) {
        if (Test-AgentAdapterContiguousIntKeyMap -Dict $Raw) {
            $n = @($Raw.Keys).Count
            $paths = New-Object System.Collections.Generic.List[string]
            for ($i = 0; $i -lt $n; $i++) {
                $v = Get-AgentAdapterMapValueByIntIndex -Dict $Raw -Index $i
                $el = Get-AgentAdapterChangedPathElementString -Item $v
                if (-not $el.Ok) {
                    return [pscustomobject]@{
                        Ok = $false; Paths = @(); Reason = 'CHANGED_PATHS_SHAPE_INVALID'
                        Shape = [string]$el.Shape; RecoveredFromMap = $false
                    }
                }
                [void]$paths.Add([string]$el.Path)
            }
            return [pscustomobject]@{
                Ok = $true; Paths = @($paths.ToArray()); Reason = ''; Shape = 'map'
                RecoveredFromMap = $true
            }
        }
        $shape = $Raw.GetType().FullName
        return [pscustomobject]@{
            Ok = $false; Paths = @(); Reason = 'CHANGED_PATHS_SHAPE_INVALID'; Shape = $shape
            RecoveredFromMap = $false
        }
    }
    if ($Raw -is [System.Collections.IEnumerable]) {
        $paths = New-Object System.Collections.Generic.List[string]
        foreach ($item in $Raw) {
            $el = Get-AgentAdapterChangedPathElementString -Item $item
            if (-not $el.Ok) {
                return [pscustomobject]@{
                    Ok = $false; Paths = @(); Reason = 'CHANGED_PATHS_SHAPE_INVALID'
                    Shape = [string]$el.Shape; RecoveredFromMap = $false
                }
            }
            [void]$paths.Add([string]$el.Path)
        }
        return [pscustomobject]@{
            Ok = $true; Paths = @($paths.ToArray()); Reason = ''; Shape = 'array'
            RecoveredFromMap = $false
        }
    }
    $shapeOther = $Raw.GetType().FullName
    return [pscustomobject]@{
        Ok = $false; Paths = @(); Reason = 'CHANGED_PATHS_SHAPE_INVALID'; Shape = $shapeOther
        RecoveredFromMap = $false
    }
}

function Get-AgentAdapterMutableDiagnostics {
    param([hashtable]$AdapterResult)
    $diag = @{}
    if ($null -ne $AdapterResult['diagnostics'] -and $AdapterResult['diagnostics'] -is [hashtable]) {
        $diag = $AdapterResult['diagnostics']
    }
    elseif ($null -ne $AdapterResult['diagnostics']) {
        $diag = ConvertTo-AgentAdapterHashtable $AdapterResult['diagnostics']
        if ($null -eq $diag) { $diag = @{} }
    }
    $AdapterResult['diagnostics'] = $diag
    return $diag
}

function Set-AgentAdapterPreRewriteChangedPaths {
    param([hashtable]$Diagnostics, $Paths)
    if ($null -eq $Diagnostics) { return }
    if ($Diagnostics.ContainsKey('pre_rewrite_changed_paths')) { return }
    $Diagnostics['pre_rewrite_changed_paths'] = @(
        @($Paths) | ForEach-Object { [string]$_ }
    )
}


function Resolve-AgentAdapterExpectedRepo {
    param([Parameter(Mandatory = $true)][string]$RepoRoot)
    if (-not (Get-Command Get-PipelineRepoBinding -ErrorAction SilentlyContinue)) {
        return [pscustomobject]@{ Ok = $false; Repo = ''; Reason = 'BINDING_HELPER_MISSING' }
    }
    $bind = Get-PipelineRepoBinding -RepoRoot $RepoRoot
    if (-not $bind.Ok) {
        return [pscustomobject]@{ Ok = $false; Repo = ''; Reason = $bind.Reason }
    }
    $script:AgentAdapterExpectedRepo = [string]$bind.Repo
    return [pscustomobject]@{ Ok = $true; Repo = [string]$bind.Repo; Reason = ''; Source = [string]$bind.Source }
}
function Resolve-AgentAdapterWorkspace {
    param([hashtable]$Request, [string]$DefaultRepoRoot)
    $rb = Resolve-AgentAdapterExpectedRepo -RepoRoot $DefaultRepoRoot
    if (-not $rb.Ok) {
        return [pscustomobject]@{ Ok = $false; Reason = 'REPO_IDENTITY_MISMATCH'; RepoRoot = '' }
    }
    $expected = [string]$rb.Repo
    $repo = [string]$Request['repo']
    if ($repo -ne $expected) {
        return [pscustomobject]@{ Ok = $false; Reason = 'REPO_IDENTITY_MISMATCH'; RepoRoot = '' }
    }
    $root = Get-FinalizerNormalizedPath $DefaultRepoRoot
    $ws = [string]$Request['workspace_ref']
    if (-not [string]::IsNullOrWhiteSpace($ws)) {
        $wsNorm = Get-FinalizerNormalizedPath $ws
        if ([string]::IsNullOrWhiteSpace($wsNorm) -or
            -not $wsNorm.Equals($root, [System.StringComparison]::OrdinalIgnoreCase)) {
            return [pscustomobject]@{ Ok = $false; Reason = 'WORKSPACE_MISMATCH'; RepoRoot = '' }
        }
        $root = $wsNorm
    }
    $id = Get-FinalizerRepoIdentity -RepoRoot $root
    if (-not $id.Ok -or $id.Identity -ne $expected) {
        return [pscustomobject]@{ Ok = $false; Reason = 'REPO_IDENTITY_MISMATCH'; RepoRoot = '' }
    }
    return [pscustomobject]@{ Ok = $true; Reason = ''; RepoRoot = $root }
}

function Select-AgentAdapterId {
    param([hashtable]$Request, [string[]]$RequiredCaps)
    $preferred = ''
    if ($Request.ContainsKey('preferred_adapter_id')) {
        $preferred = [string]$Request['preferred_adapter_id']
    }
    $allow = @($script:AgentAdapterRouting.allowlist)
    if (-not [string]::IsNullOrWhiteSpace($preferred)) {
        if ($allow -notcontains $preferred) {
            return [pscustomobject]@{ Ok = $false; Reason = 'ADAPTER_NOT_ALLOWED'; AdapterId = '' }
        }
        # fixture_v1 is always "available" in this Job
        return [pscustomobject]@{ Ok = $true; Reason = 'PREFERRED'; AdapterId = $preferred }
    }
    if ($allow.Count -lt 1) {
        return [pscustomobject]@{ Ok = $false; Reason = 'NO_ADAPTER_CONFIGURED'; AdapterId = '' }
    }
    return [pscustomobject]@{ Ok = $true; Reason = 'ALLOWLIST_FIRST'; AdapterId = [string]$allow[0] }
}

function Get-AgentAdapterTelegramDevEntryBinding {
    param([string]$JobId)
    $jid = if ($null -eq $JobId) { '' } else { $JobId.Trim() }
    if ([string]::IsNullOrWhiteSpace($jid) -or
        -not $jid.StartsWith($script:AgentAdapterTelegramDevEntryJobPrefix, [System.StringComparison]::Ordinal)) {
        return [pscustomobject]@{
            IsReserved = $false; Identifier = ''; AllowRoot = ''; Reason = 'NOT_TELEGRAM_DEV_ENTRY_JOB'
        }
    }
    $suffix = $jid.Substring($script:AgentAdapterTelegramDevEntryJobPrefix.Length)
    if ($suffix -notmatch '^[A-Za-z0-9._-]{8,80}$') {
        return [pscustomobject]@{
            IsReserved = $false; Identifier = $suffix; AllowRoot = ''; Reason = 'TELEGRAM_DEV_ENTRY_JOB_ID_FORM'
        }
    }
    return [pscustomobject]@{
        IsReserved = $true
        Identifier = $suffix
        AllowRoot  = $script:AgentAdapterTelegramDevEntryAllowRoot
        Reason     = ''
    }
}

function Test-AgentAdapterTelegramDevEntryAllowScope {
    param(
        [string]$JobId,
        [string[]]$AllowPaths
    )
    $bind = Get-AgentAdapterTelegramDevEntryBinding -JobId $JobId
    if (-not $bind.IsReserved) {
        return [pscustomobject]@{
            Ok = $false
            Reason = $(if ([string]::IsNullOrWhiteSpace($bind.Reason)) { 'TELEGRAM_DEV_ENTRY_NOT_RESERVED' } else { [string]$bind.Reason })
            ExpectedAllowRel = ''
        }
    }
    $paths = @($AllowPaths | ForEach-Object { [string]$_ } | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
    if ($paths.Count -ne 1) {
        return [pscustomobject]@{ Ok = $false; Reason = 'TELEGRAM_DEV_ENTRY_ALLOW_COUNT'; ExpectedAllowRel = '' }
    }
    $rel = ($paths[0] -replace '\\', '/').Trim().TrimStart('/')
    $prefix = $script:AgentAdapterTelegramDevEntryAllowRoot.TrimEnd('/') + '/'
    if (-not $rel.StartsWith($prefix, [System.StringComparison]::OrdinalIgnoreCase)) {
        return [pscustomobject]@{ Ok = $false; Reason = 'TELEGRAM_DEV_ENTRY_ALLOW_ROOT'; ExpectedAllowRel = '' }
    }
    if ($rel -notmatch '^[A-Za-z0-9._/-]+\.md$') {
        return [pscustomobject]@{ Ok = $false; Reason = 'TELEGRAM_DEV_ENTRY_ALLOW_EXT'; ExpectedAllowRel = '' }
    }
    if ($rel.Contains('..')) {
        return [pscustomobject]@{ Ok = $false; Reason = 'TELEGRAM_DEV_ENTRY_ALLOW_ESCAPE'; ExpectedAllowRel = '' }
    }
    return [pscustomobject]@{ Ok = $true; Reason = ''; ExpectedAllowRel = $rel }
}

function Get-AgentAdapterMobileFirstDocsBinding {
    param([string]$JobId)
    $jid = if ($null -eq $JobId) { '' } else { $JobId.Trim() }
    if ([string]::IsNullOrWhiteSpace($jid) -or
        -not $jid.StartsWith($script:AgentAdapterMobileFirstDocsJobPrefix, [System.StringComparison]::Ordinal)) {
        return [pscustomobject]@{
            IsReserved = $false; Identifier = ''; ExpectedAllowRel = ''; PrivateReadyRel = ''; Reason = 'NOT_DOCS_JOB'
        }
    }
    if ($jid -notmatch '^JOB-MOBILE-FIRST-DOCS-([A-Z0-9]+(?:-[A-Z0-9]+)*)$') {
        return [pscustomobject]@{
            IsReserved = $false; Identifier = ''; ExpectedAllowRel = ''; PrivateReadyRel = ''; Reason = 'DOCS_JOB_ID_FORM'
        }
    }
    $ident = [string]$Matches[1]
    if (-not $script:AgentAdapterMobileFirstDocsReservedIds.ContainsKey($ident)) {
        return [pscustomobject]@{
            IsReserved = $false; Identifier = $ident; ExpectedAllowRel = ''; PrivateReadyRel = ''; Reason = 'DOCS_JOB_NOT_RESERVED'
        }
    }
    $lower = $ident.ToLowerInvariant()
    return [pscustomobject]@{
        IsReserved       = $true
        Identifier       = $ident
        ExpectedAllowRel = ('docs/mobile-first-' + $lower + '.md')
        PrivateReadyRel  = ('docs/recovery/rel007-external/mobile-first-docs-' + $lower + '-ready.md')
        Reason           = ''
    }
}

function Test-AgentAdapterMobileFirstDocsPreferredAdapter {
    param([string]$PreferredAdapterId)
    $pref = if ($null -eq $PreferredAdapterId) { '' } else { [string]$PreferredAdapterId }
    if ([string]::IsNullOrWhiteSpace($pref)) {
        return [pscustomobject]@{ Ok = $false; Reason = 'DOCS_ADAPTER_UNSPECIFIED' }
    }
    if ($pref -cne 'cursor_cli_v1') {
        return [pscustomobject]@{ Ok = $false; Reason = 'DOCS_ADAPTER_NOT_CURSOR' }
    }
    return [pscustomobject]@{ Ok = $true; Reason = '' }
}

function Test-AgentAdapterMobileFirstDocsPathChainNoReparse {
    param([string]$RepoRoot, [string]$Rel)
    if ([string]::IsNullOrWhiteSpace($RepoRoot) -or [string]::IsNullOrWhiteSpace($Rel)) {
        return [pscustomobject]@{ Ok = $false; Reason = 'DOCS_PATH_ROOT_REQUIRED' }
    }
    $rootFull = [System.IO.Path]::GetFullPath($RepoRoot)
    $full = [System.IO.Path]::GetFullPath((Join-Path $RepoRoot ($Rel -replace '/', '\')))
    $prefix = $rootFull.TrimEnd('\') + '\'
    if (-not ($full.Equals($rootFull, [System.StringComparison]::OrdinalIgnoreCase) -or
            $full.StartsWith($prefix, [System.StringComparison]::OrdinalIgnoreCase))) {
        return [pscustomobject]@{ Ok = $false; Reason = 'DOCS_PATH_ESCAPE' }
    }
    $current = $full
    while ($current.Length -ge $rootFull.Length) {
        if (Test-Path -LiteralPath $current) {
            try {
                $item = Get-Item -LiteralPath $current -Force
                if (($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
                    return [pscustomobject]@{ Ok = $false; Reason = 'DOCS_REPARSE_REJECTED' }
                }
            }
            catch {
                return [pscustomobject]@{ Ok = $false; Reason = 'DOCS_PATH_PROBE_FAILED' }
            }
        }
        $parent = [System.IO.Path]::GetDirectoryName($current)
        if ([string]::IsNullOrWhiteSpace($parent) -or $parent -eq $current) { break }
        if (-not $parent.StartsWith($rootFull, [System.StringComparison]::OrdinalIgnoreCase)) { break }
        $current = $parent
    }
    return [pscustomobject]@{ Ok = $true; Reason = '' }
}

function Test-AgentAdapterMobileFirstDocsAllowScope {
    param(
        [string]$JobId,
        [string[]]$AllowPaths,
        [string]$RepoRoot = '',
        [switch]$RequireAbsentTarget
    )
    $bind = Get-AgentAdapterMobileFirstDocsBinding -JobId $JobId
    if (-not $bind.IsReserved) {
        return [pscustomobject]@{
            Ok = $false; Reason = $(if ([string]::IsNullOrWhiteSpace($bind.Reason)) { 'DOCS_JOB_NOT_RESERVED' } else { [string]$bind.Reason })
            ExpectedAllowRel = ''; Binding = $bind
        }
    }
    $paths = @($AllowPaths | ForEach-Object { [string]$_ } | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
    if ($paths.Count -ne 1) {
        return [pscustomobject]@{
            Ok = $false; Reason = 'DOCS_ALLOW_SCOPE_COUNT'; ExpectedAllowRel = [string]$bind.ExpectedAllowRel; Binding = $bind
        }
    }
    $tok = Test-AllowPathToken -Token (Normalize-AllowPathToken $paths[0])
    if (-not $tok.Ok) {
        return [pscustomobject]@{
            Ok = $false; Reason = ('DOCS_' + [string]$tok.Reason); ExpectedAllowRel = [string]$bind.ExpectedAllowRel; Binding = $bind
        }
    }
    if ([string]$tok.Path -cne [string]$bind.ExpectedAllowRel) {
        return [pscustomobject]@{
            Ok = $false; Reason = 'DOCS_ALLOW_SCOPE_MISMATCH'; ExpectedAllowRel = [string]$bind.ExpectedAllowRel; Binding = $bind
        }
    }
    if (-not [string]::IsNullOrWhiteSpace($RepoRoot)) {
        $chain = Test-AgentAdapterMobileFirstDocsPathChainNoReparse -RepoRoot $RepoRoot -Rel ([string]$bind.ExpectedAllowRel)
        if (-not $chain.Ok) {
            return [pscustomobject]@{
                Ok = $false; Reason = [string]$chain.Reason; ExpectedAllowRel = [string]$bind.ExpectedAllowRel; Binding = $bind
            }
        }
        if ($RequireAbsentTarget) {
            $full = Join-Path $RepoRoot (([string]$bind.ExpectedAllowRel) -replace '/', '\')
            if (Test-Path -LiteralPath $full) {
                return [pscustomobject]@{
                    Ok = $false; Reason = 'DOCS_TARGET_EXISTS'; ExpectedAllowRel = [string]$bind.ExpectedAllowRel; Binding = $bind
                }
            }
        }
    }
    return [pscustomobject]@{
        Ok = $true; Reason = ''; ExpectedAllowRel = [string]$bind.ExpectedAllowRel; Binding = $bind
    }
}

function Test-AgentAdapterMobileFirstDocsSucceededArtifact {
    <#
      Post-edit observation only — not an OS write-block. Fail closed when changed set or bytes are wrong.
    #>
    param(
        [string]$RepoRoot,
        [string]$ExpectedAllowRel,
        [string[]]$ChangedPaths
    )
    $expect = Normalize-AllowPathToken $ExpectedAllowRel
    $changed = @(
        $ChangedPaths |
            ForEach-Object { Normalize-AllowPathToken ([string]$_) } |
            Where-Object { -not [string]::IsNullOrWhiteSpace($_) }
    )
    if ($changed.Count -ne 1 -or $changed[0] -cne $expect) {
        return [pscustomobject]@{ Ok = $false; Reason = 'DOCS_CHANGED_PATHS_MISMATCH' }
    }
    if ([string]::IsNullOrWhiteSpace($RepoRoot)) {
        return [pscustomobject]@{ Ok = $false; Reason = 'DOCS_ARTIFACT_ROOT_REQUIRED' }
    }
    $full = Join-Path $RepoRoot ($expect -replace '/', '\')
    if (-not (Test-Path -LiteralPath $full)) {
        return [pscustomobject]@{ Ok = $false; Reason = 'DOCS_ARTIFACT_MISSING' }
    }
    try {
        $item = Get-Item -LiteralPath $full -Force
        if ($item.PSIsContainer) {
            return [pscustomobject]@{ Ok = $false; Reason = 'DOCS_ARTIFACT_NOT_FILE' }
        }
        if (($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
            return [pscustomobject]@{ Ok = $false; Reason = 'DOCS_REPARSE_REJECTED' }
        }
        $bytes = [System.IO.File]::ReadAllBytes($full)
        if ($null -eq $bytes -or $bytes.Length -lt 1) {
            return [pscustomobject]@{ Ok = $false; Reason = 'DOCS_ARTIFACT_EMPTY' }
        }
        $utf8 = New-Object System.Text.UTF8Encoding $false, $true
        try {
            $text = $utf8.GetString($bytes)
        }
        catch {
            return [pscustomobject]@{ Ok = $false; Reason = 'DOCS_ARTIFACT_NOT_UTF8' }
        }
        if ([string]::IsNullOrWhiteSpace($text)) {
            return [pscustomobject]@{ Ok = $false; Reason = 'DOCS_ARTIFACT_EMPTY' }
        }
        if (-not $expect.EndsWith('.md', [System.StringComparison]::OrdinalIgnoreCase)) {
            return [pscustomobject]@{ Ok = $false; Reason = 'DOCS_ARTIFACT_NOT_MARKDOWN' }
        }
        return [pscustomobject]@{ Ok = $true; Reason = '' }
    }
    catch {
        return [pscustomobject]@{ Ok = $false; Reason = 'DOCS_ARTIFACT_PROBE_FAILED' }
    }
}

function Test-AgentAdapterTypedOpHandoff {
    param($Requests)
    if ($null -eq $Requests) { return [pscustomobject]@{ Ok = $true; Reason = '' } }
    $list = @($Requests)
    foreach ($r in $list) {
        $h = ConvertTo-AgentAdapterHashtable $r
        if ($h -isnot [hashtable]) {
            return [pscustomobject]@{ Ok = $false; Reason = 'TYPED_OP_NOT_OBJECT' }
        }
        $forbid = Test-AgentAdapterForbiddenFields -Node $h
        if (-not $forbid.Ok) {
            return [pscustomobject]@{ Ok = $false; Reason = 'TYPED_OP_FORBIDDEN_FIELD' }
        }
        $op = [string]$h['operation']
        if (-not $script:AgentAdapterTypedOps.ContainsKey($op)) {
            return [pscustomobject]@{ Ok = $false; Reason = 'TYPED_OP_UNKNOWN' }
        }
    }
    return [pscustomobject]@{ Ok = $true; Reason = '' }
}

function Invoke-AgentAdapterFixtureV1 {
    param([hashtable]$Task)
    # DISPATCH-050 validation seam: the fixture performs the simulated external writes.
    $fxLv = $script:AgentAdapterFixtureLocalValidation
    if ($null -ne $fxLv -and $fxLv -is [hashtable] -and $fxLv.ContainsKey('Invoke') -and $fxLv['Invoke'] -is [scriptblock]) {
        $invoked = & $fxLv['Invoke'] $Task
        if ($invoked -is [System.Collections.IDictionary]) { return $invoked }
        return (ConvertTo-AgentAdapterHashtable $invoked)
    }
    # DISPATCH-017 LocalValidation seam (generic-family canned result; no vendor runtime).
    $fxLv = $script:AgentAdapterFixtureLocalValidation
    if ($null -ne $fxLv -and $fxLv -is [hashtable] -and
        $fxLv.ContainsKey('CannedAdapterResult') -and $null -ne $fxLv['CannedAdapterResult']) {
        return (ConvertTo-AgentAdapterHashtable $fxLv['CannedAdapterResult'])
    }
    # In-process fixture: no vendor runtime. Performs no file edits unless edit_scope empty (noop).
    $scope = @()
    if ($Task.ContainsKey('edit_scope') -and $Task['edit_scope'] -is [hashtable] -and $Task['edit_scope'].ContainsKey('allow_paths')) {
        $scope = @($Task['edit_scope']['allow_paths'] | ForEach-Object { [string]$_ })
    }
    $outcomeKind = 'noop'
    $changed = @()
    if ($scope.Count -gt 0) {
        $outcomeKind = 'completed_edit'
        # Fixture does not mutate disk; declares intent path only if explicitly smoke-named
        $changed = @()
    }
    return @{
        status                 = 'SUCCEEDED'
        outcome                = @{ kind = $outcomeKind }
        summary                = 'fixture_v1 completed without vendor runtime'
        changed_paths          = $changed
        evidence_refs          = @()
        typed_operation_requests = @()
        diagnostics            = @{ adapter = 'fixture_v1' }
        selected_adapter_id    = 'fixture_v1'
    }
}

function Find-AgentAdapterActiveJobAttempt {
    param([string]$RepoRoot, [string]$JobId)
    Initialize-AgentAdapterSpool $RepoRoot
    foreach ($leaf in @('processing', 'pending')) {
        $dir = Get-AgentAdapterTasksDir -RepoRoot $RepoRoot -Leaf $leaf
        foreach ($f in @(Get-ChildItem -LiteralPath $dir -Filter '*.json' -File -ErrorAction SilentlyContinue)) {
            try {
                $o = Get-Content -LiteralPath $f.FullName -Raw -Encoding UTF8 | ConvertFrom-Json
                if ([string]$o.job_id -eq $JobId) {
                    $st = [string]$o.status
                    if ($st -notin $script:AgentAdapterTerminal) {
                        return [pscustomobject]@{ Found = $true; Path = $f.FullName; Status = $st }
                    }
                }
            }
            catch { }
        }
    }
    return [pscustomobject]@{ Found = $false; Path = ''; Status = '' }
}

function New-AgentAdapterCoreResult {
    param(
        [string]$Operation,
        [string]$Status,
        [string]$Reason = '',
        [hashtable]$Result = $null,
        [string]$RequestId = '',
        [string]$AuditId = ''
    )
    return [ordered]@{
        schema_version = $script:AgentAdapterSchemaVersion
        operation      = $Operation
        status         = $Status
        reason         = $Reason
        request_id     = $RequestId
        audit_id       = $AuditId
        result         = $(if ($null -eq $Result) { @{} } else { Protect-AgentAdapterSecrets $Result })
    }
}

function Invoke-AgentAdapterCoreRequest {
    param(
        [hashtable]$Request,
        [string]$RepoRoot
    )
    $req = ConvertTo-AgentAdapterHashtable $Request
    if ($null -eq $req) {
        return (New-AgentAdapterCoreResult -Operation '' -Status 'REJECTED' -Reason 'REQUEST_NULL')
    }

    $forbid = Test-AgentAdapterForbiddenFields -Node $req
    if (-not $forbid.Ok) {
        return (New-AgentAdapterCoreResult -Operation ([string]$req['operation']) -Status 'REJECTED' `
                -Reason 'FORBIDDEN_FIELD' -Result @{ path = $forbid.Path } -RequestId ([string]$req['request_id']))
    }

    foreach ($need in @('schema_version', 'operation', 'operation_version', 'request_id')) {
        if (-not $req.ContainsKey($need) -or [string]::IsNullOrWhiteSpace([string]$req[$need])) {
            return (New-AgentAdapterCoreResult -Operation ([string]$req['operation']) -Status 'REJECTED' `
                    -Reason 'MISSING_FIELD' -Result @{ field = $need } -RequestId ([string]$req['request_id']))
        }
    }
    if ([string]$req['schema_version'] -ne '1' -and [int]([string]$req['schema_version']) -ne 1) {
        return (New-AgentAdapterCoreResult -Operation ([string]$req['operation']) -Status 'REJECTED' `
                -Reason 'BAD_SCHEMA_VERSION' -RequestId ([string]$req['request_id']))
    }

    $op = [string]$req['operation']
    $rid = [string]$req['request_id']

    switch ($op) {
        'DISCOVER_CAPABILITIES' {
            $cursorDisc = $null
            $cursorPath = Join-Path $RepoRoot 'scripts\agent-adapters\cursor\CursorAgentAdapterCommon.ps1'
            if (Test-Path -LiteralPath $cursorPath) {
                . $cursorPath
                $cursorDisc = Get-CursorAdapterDiscovery
            }
            $adapters = @(
                @{
                    adapter_id = 'fixture_v1'
                    available  = $true
                    auth_ok    = $true
                    capabilities = @('repo_read', 'bounded_edit', 'structured_result', 'noninteractive_exec', 'typed_op_handoff')
                }
            )
            if ($null -ne $cursorDisc) {
                $adapters += @{
                    adapter_id   = 'cursor_cli_v1'
                    available    = [bool]$cursorDisc['available']
                    auth_ok      = [bool]$cursorDisc['auth_ok']
                    discovery    = [string]$cursorDisc['discovery']
                    capabilities = @($cursorDisc['capabilities'])
                }
            }
            $caps = @{
                adapters = $adapters
                routing  = $script:AgentAdapterRouting
            }
            $audit = Write-AgentAdapterAudit -RepoRoot $RepoRoot -Record @{ operation = $op; request_id = $rid; status = 'SUCCEEDED' }
            return (New-AgentAdapterCoreResult -Operation $op -Status 'SUCCEEDED' -RequestId $rid -AuditId $audit -Result $caps)
        }
        'START_TASK' { return (Start-AgentAdapterTask -Request $req -RepoRoot $RepoRoot) }
        'GET_TASK_STATUS' { return (Get-AgentAdapterTaskStatusOp -Request $req -RepoRoot $RepoRoot) }
        'GET_TASK_RESULT' { return (Get-AgentAdapterTaskResultOp -Request $req -RepoRoot $RepoRoot) }
        'CANCEL_TASK' { return (Stop-AgentAdapterTaskOp -Request $req -RepoRoot $RepoRoot) }
        default {
            return (New-AgentAdapterCoreResult -Operation $op -Status 'REJECTED' -Reason 'UNKNOWN_OPERATION' -RequestId $rid)
        }
    }
}

function Start-AgentAdapterTask {
    param([hashtable]$Request, [string]$RepoRoot)
    $rid = [string]$Request['request_id']
    $op = 'START_TASK'

    foreach ($need in @('job_id', 'attempt_id', 'repo', 'workspace_ref', 'job_source_rel', 'job_sha256', 'capability_class', 'timeout_sec')) {
        if (-not $Request.ContainsKey($need) -or [string]::IsNullOrWhiteSpace([string]$Request[$need])) {
            return (New-AgentAdapterCoreResult -Operation $op -Status 'REJECTED' -Reason 'MISSING_FIELD' `
                    -Result @{ field = $need } -RequestId $rid)
        }
    }

    $cap = [string]$Request['capability_class']
    if (-not $script:AgentAdapterCapabilityClasses.ContainsKey($cap)) {
        return (New-AgentAdapterCoreResult -Operation $op -Status 'REJECTED' -Reason 'UNKNOWN_CAPABILITY' `
                -Result @{ capability_class = $cap } -RequestId $rid)
    }

    $ws = Resolve-AgentAdapterWorkspace -Request $Request -DefaultRepoRoot $RepoRoot
    if (-not $ws.Ok) {
        return (New-AgentAdapterCoreResult -Operation $op -Status 'REJECTED' -Reason $ws.Reason -RequestId $rid)
    }
    $root = $ws.RepoRoot

    $jobId = [string]$Request['job_id']
    $src = [string]$Request['job_source_rel'] -replace '\\', '/'
    $expectSrc = ('jobs/inbox/' + $jobId + '.md')
    if ($src.ToLowerInvariant() -ne $expectSrc.ToLowerInvariant()) {
        return (New-AgentAdapterCoreResult -Operation $op -Status 'REJECTED' -Reason 'JOB_SOURCE_MISMATCH' -RequestId $rid)
    }
    $live = Get-LiveJobInboxSha256 -RepoRoot $root -JobId $jobId
    if (-not $live.Ok) {
        return (New-AgentAdapterCoreResult -Operation $op -Status 'REJECTED' -Reason $live.Reason -RequestId $rid)
    }
    if ($live.Sha256.ToLowerInvariant() -ne ([string]$Request['job_sha256']).ToLowerInvariant()) {
        return (New-AgentAdapterCoreResult -Operation $op -Status 'REJECTED' -Reason 'JOB_HASH_MISMATCH' -RequestId $rid)
    }

    if (-not $Request.ContainsKey('edit_scope') -or $null -eq $Request['edit_scope']) {
        return (New-AgentAdapterCoreResult -Operation $op -Status 'REJECTED' -Reason 'EDIT_SCOPE_REQUIRED' -RequestId $rid)
    }
    $scope = ConvertTo-AgentAdapterHashtable $Request['edit_scope']
    if ($scope -isnot [hashtable] -or -not $scope.ContainsKey('allow_paths')) {
        return (New-AgentAdapterCoreResult -Operation $op -Status 'REJECTED' -Reason 'EDIT_SCOPE_INVALID' -RequestId $rid)
    }
    $allowPaths = @($scope['allow_paths'] | ForEach-Object { [string]$_ })
    foreach ($p in $allowPaths) {
        if (-not (Test-AgentAdapterEditScopePath -Rel $p -AllowPaths $allowPaths)) {
            # self-check path form
        }
        $chk = Normalize-AllowPathToken $p
        $tok = Test-AllowPathToken -Token $chk
        if (-not $tok.Ok) {
            return (New-AgentAdapterCoreResult -Operation $op -Status 'REJECTED' -Reason $tok.Reason `
                    -Result @{ path = $p } -RequestId $rid)
        }
    }

    $docsBind = Get-AgentAdapterMobileFirstDocsBinding -JobId $jobId
    if ($docsBind.IsReserved) {
        $prefIn = ''
        if ($Request.ContainsKey('preferred_adapter_id')) {
            $prefIn = [string]$Request['preferred_adapter_id']
        }
        $prefGate = Test-AgentAdapterMobileFirstDocsPreferredAdapter -PreferredAdapterId $prefIn
        if (-not $prefGate.Ok) {
            return (New-AgentAdapterCoreResult -Operation $op -Status 'REJECTED' -Reason $prefGate.Reason -RequestId $rid)
        }
        $docsScope = Test-AgentAdapterMobileFirstDocsAllowScope -JobId $jobId -AllowPaths $allowPaths `
            -RepoRoot $root -RequireAbsentTarget
        if (-not $docsScope.Ok) {
            return (New-AgentAdapterCoreResult -Operation $op -Status 'REJECTED' -Reason $docsScope.Reason `
                    -Result @{ expected_allow_rel = [string]$docsScope.ExpectedAllowRel } -RequestId $rid)
        }
    }

    $timeout = 0
    [void][int]::TryParse([string]$Request['timeout_sec'], [ref]$timeout)
    if ($timeout -lt 1 -or $timeout -gt $script:AgentAdapterMaxTimeoutSec) {
        return (New-AgentAdapterCoreResult -Operation $op -Status 'REJECTED' -Reason 'BAD_TIMEOUT' -RequestId $rid)
    }

    $fp = Get-AgentAdapterFingerprint $Request
    Initialize-AgentAdapterSpool $root
    $idemPath = Get-AgentAdapterIdempotencyPath $root
    $store = Read-AgentAdapterIdempotencyStore $idemPath
    if ($store.ContainsKey($rid)) {
        $prev = ConvertTo-AgentAdapterHashtable $store[$rid]
        if ([string]$prev['fingerprint'] -ne $fp) {
            return (New-AgentAdapterCoreResult -Operation $op -Status 'REJECTED' -Reason 'IDEMPOTENCY_CONFLICT' -RequestId $rid)
        }
        $cached = ConvertTo-AgentAdapterHashtable $prev['result']
        return $cached
    }

    $active = Find-AgentAdapterActiveJobAttempt -RepoRoot $root -JobId $jobId
    if ($active.Found) {
        return (New-AgentAdapterCoreResult -Operation $op -Status 'REJECTED' -Reason 'JOB_ATTEMPT_ACTIVE' `
                -Result @{ status = $active.Status } -RequestId $rid)
    }

    $sel = Select-AgentAdapterId -Request $Request -RequiredCaps @($cap)
    if (-not $sel.Ok) {
        return (New-AgentAdapterCoreResult -Operation $op -Status 'REJECTED' -Reason $sel.Reason -RequestId $rid)
    }
    if ($docsBind.IsReserved -and [string]$sel.AdapterId -cne 'cursor_cli_v1') {
        # Never fall back to fixture_v1 for reserved docs Jobs.
        return (New-AgentAdapterCoreResult -Operation $op -Status 'REJECTED' -Reason 'DOCS_ADAPTER_NOT_CURSOR' `
                -Result @{ selected_adapter_id = [string]$sel.AdapterId } -RequestId $rid)
    }

    $intakeModelForTask = ''
    if ($Request.ContainsKey('intake_model')) {
        if (-not (Get-Command Test-CursorAdapterIntakeModel -ErrorAction SilentlyContinue)) {
            $cursorModelCommon = Join-Path $root 'scripts\agent-adapters\cursor\CursorAgentAdapterCommon.ps1'
            if (Test-Path -LiteralPath $cursorModelCommon) { . $cursorModelCommon }
        }
        $runsCursor = ([string]$sel.AdapterId -ceq 'cursor_cli_v1')
        if (-not $runsCursor -or -not (Get-Command Test-CursorAdapterIntakeModel -ErrorAction SilentlyContinue)) {
            return (New-AgentAdapterCoreResult -Operation $op -Status 'REJECTED' -Reason 'MODEL_NOT_ALLOWED' -RequestId $rid)
        }
        $modelChk = Test-CursorAdapterIntakeModel -Value ([string]$Request['intake_model'])
        if (-not $modelChk.Ok) {
            return (New-AgentAdapterCoreResult -Operation $op -Status 'REJECTED' -Reason 'MODEL_NOT_ALLOWED' -RequestId $rid)
        }
        $intakeModelForTask = [string]$modelChk.Model
    }

    $attemptId = [string]$Request['attempt_id']
    $taskName = Get-AgentAdapterSafeFileName $attemptId
    if ([string]::IsNullOrWhiteSpace($taskName)) {
        return (New-AgentAdapterCoreResult -Operation $op -Status 'REJECTED' -Reason 'BAD_ATTEMPT_ID' -RequestId $rid)
    }

    $taskObj = [ordered]@{
        schema_version     = 1
        request_id         = $rid
        attempt_id         = $attemptId
        job_id             = $jobId
        job_sha256         = $live.Sha256
        job_source_rel     = $src
        repo               = $script:AgentAdapterExpectedRepo
        workspace_ref      = $root
        capability_class   = $cap
        edit_scope         = @{ allow_paths = $allowPaths }
        timeout_sec        = $timeout
        status             = 'PENDING'
        selected_adapter_id = $sel.AdapterId
        routing_reason     = $sel.Reason
        fingerprint        = $fp
        created_at         = (Get-Date).ToString('o')
    }
    if (-not [string]::IsNullOrWhiteSpace($intakeModelForTask)) {
        $taskObj['intake_model'] = $intakeModelForTask
    }
    if ($Request.ContainsKey('external_allow_paths')) {
        $taskObj['external_allow_paths'] = @($Request['external_allow_paths'])
    }
    if ($Request.ContainsKey('external_report_abs')) {
        $taskObj['external_report_abs'] = [string]$Request['external_report_abs']
    }
    if ($Request.ContainsKey('external_report_rel')) {
        $taskObj['external_report_rel'] = [string]$Request['external_report_rel']
    }

    $pendingPath = Join-Path (Get-AgentAdapterTasksDir -RepoRoot $root -Leaf 'pending') $taskName
    if (Test-Path -LiteralPath $pendingPath) {
        return (New-AgentAdapterCoreResult -Operation $op -Status 'REJECTED' -Reason 'ATTEMPT_EXISTS' -RequestId $rid)
    }
    $utf8 = New-Object System.Text.UTF8Encoding $false
    $tmp = $pendingPath + '.tmp'
    [System.IO.File]::WriteAllText($tmp, (($taskObj | ConvertTo-Json -Depth 10) + "`n"), $utf8)
    Move-Item -LiteralPath $tmp -Destination $pendingPath -Force

    # Atomic claim
    $procPath = Join-Path (Get-AgentAdapterTasksDir -RepoRoot $root -Leaf 'processing') $taskName
    $mv = Move-AgentAdapterAtomic -Source $pendingPath -Destination $procPath
    if (-not $mv.Ok) {
        return (New-AgentAdapterCoreResult -Operation $op -Status 'REJECTED' -Reason 'CLAIM_FAILED' -RequestId $rid)
    }

    $taskObj['status'] = 'CLAIMED'
    [System.IO.File]::WriteAllText($procPath, (($taskObj | ConvertTo-Json -Depth 10) + "`n"), $utf8)
    $taskObj['status'] = 'RUNNING'
    [System.IO.File]::WriteAllText($procPath, (($taskObj | ConvertTo-Json -Depth 10) + "`n"), $utf8)

    # Dispatch by opaque adapter_id. Vendor executables stay inside vendor adapter scripts.
    $adapterResult = $null
    if ($sel.AdapterId -eq 'fixture_v1') {
        $adapterResult = Invoke-AgentAdapterFixtureV1 -Task (ConvertTo-AgentAdapterHashtable $taskObj)
    }
    elseif ($sel.AdapterId -eq 'cursor_cli_v1') {
        $cursorCommon = Join-Path $root 'scripts\agent-adapters\cursor\CursorAgentAdapterCommon.ps1'
        if (-not (Test-Path -LiteralPath $cursorCommon)) {
            $adapterResult = @{
                status = 'FAILED'
                outcome = @{ kind = 'failed' }
                summary = 'CURSOR_ADAPTER_MISSING'
                changed_paths = @(); evidence_refs = @(); typed_operation_requests = @()
                diagnostics = @{}; selected_adapter_id = $sel.AdapterId
            }
        }
        else {
            . $cursorCommon
            # Phase C+: live launch when Core selects cursor_cli_v1 (discovery still fail-closes AUTH/UNAVAILABLE).
            $adapterResult = Invoke-CursorAgentAdapterTask -Task (ConvertTo-AgentAdapterHashtable $taskObj) `
                -RepoRoot $root -AllowLiveLaunch
        }
    }
    else {
        $adapterResult = @{
            status = 'FAILED'
            outcome = @{ kind = 'failed' }
            summary = 'unknown adapter'
            changed_paths = @()
            evidence_refs = @()
            typed_operation_requests = @()
            diagnostics = @{}
            selected_adapter_id = $sel.AdapterId
        }
    }

    $ar = ConvertTo-AgentAdapterHashtable $adapterResult

    # DISPATCH-017: normalize changed_paths shape at the conversion boundary.
    $diagNorm = Get-AgentAdapterMutableDiagnostics -AdapterResult $ar
    $normCp = Normalize-AgentAdapterChangedPaths -Raw $ar['changed_paths']
    if (-not $normCp.Ok) {
        $ar['status'] = 'FAILED'
        $ar['outcome'] = @{ kind = 'failed' }
        $ar['summary'] = 'CHANGED_PATHS_SHAPE_INVALID'
        $diagNorm['changed_paths_shape'] = [string]$normCp.Shape
        $ar['changed_paths'] = @()
        $ar['diagnostics'] = $diagNorm
    }
    else {
        $ar['changed_paths'] = @($normCp.Paths)
        if ($normCp.RecoveredFromMap) {
            $diagNorm['changed_paths_recovered_from_map'] = $true
        }
        $ar['diagnostics'] = $diagNorm
    }

    # DISPATCH-056: external-scope success must leave this boundary with a declaration.
    # A missing key is not an empty list. An empty list is a declaration.
    $externalScope = $false
    if ($Request.ContainsKey('external_report_abs') -and -not [string]::IsNullOrWhiteSpace([string]$Request['external_report_abs'])) {
        $externalScope = $true
    }
    if ($Request.ContainsKey('external_allow_paths')) {
        foreach ($ep in @($Request['external_allow_paths'])) {
            if (-not [string]::IsNullOrWhiteSpace([string]$ep)) { $externalScope = $true }
        }
    }
    if ($externalScope -and [string]$ar['status'] -eq 'SUCCEEDED') {
        $diagDecl = Get-AgentAdapterMutableDiagnostics -AdapterResult $ar
        $missingDecl = -not $ar.ContainsKey('external_changed_paths')
        $declOk = $false
        $declShape = ''
        $declList = New-Object System.Collections.Generic.List[string]
        if ($missingDecl) {
            $declShape = 'missing'
        }
        elseif ($null -eq $ar['external_changed_paths']) {
            $declShape = 'null'
        }
        elseif ($ar['external_changed_paths'] -is [pscustomobject] -and $ar['external_changed_paths'] -isnot [System.Collections.IDictionary]) {
            $declShape = 'object'
        }
        else {
            $normDecl = Normalize-AgentAdapterChangedPaths -Raw $ar['external_changed_paths']
            $declShape = [string]$normDecl.Shape
            if ($normDecl.Ok) {
                $declOk = $true
                $rawPaths = $normDecl.Paths
                if ($rawPaths -is [string]) {
                    [void]$declList.Add([string]$rawPaths)
                }
                else {
                    foreach ($epath in @($rawPaths)) {
                        if ($null -eq $epath) { continue }
                        [void]$declList.Add([string]$epath)
                    }
                }
                foreach ($epath in $declList) {
                    $relP = $epath.Trim().Replace('\', '/')
                    if ([string]::IsNullOrWhiteSpace($relP) -or $relP.Contains('..') -or $relP.StartsWith('/') -or $relP -match '^[A-Za-z]:') {
                        $declOk = $false
                        $declShape = 'not_relative'
                        break
                    }
                }
            }
        }
        if ($missingDecl -or -not $declOk) {
            $ar['status'] = 'FAILED'
            $ar['outcome'] = @{ kind = 'failed' }
            $ar['summary'] = 'EXTERNAL_DECLARED_CHANGES_MISSING'
            if ($missingDecl) { $diagDecl['external_declared_changes_defect'] = 'missing' }
            else { $diagDecl['external_declared_changes_defect'] = 'invalid' }
            if (-not [string]::IsNullOrWhiteSpace($declShape)) {
                $diagDecl['external_changed_paths_shape'] = $declShape
            }
            $ar['external_changed_paths'] = @()
            $ar['diagnostics'] = $diagDecl
        }
        else {
            $ar['external_changed_paths'] = $declList.ToArray()
            $ar['diagnostics'] = $diagDecl
        }
    }

    $hand = Test-AgentAdapterTypedOpHandoff -Requests $ar['typed_operation_requests']
    if (-not $hand.Ok) {
        $diagHand = Get-AgentAdapterMutableDiagnostics -AdapterResult $ar
        Set-AgentAdapterPreRewriteChangedPaths -Diagnostics $diagHand -Paths $ar['changed_paths']
        $ar['status'] = 'FAILED'
        $ar['outcome'] = @{ kind = 'failed' }
        $ar['summary'] = $hand.Reason
        $ar['changed_paths'] = @()
        $ar['diagnostics'] = $diagHand
    }

    foreach ($cp in @($ar['changed_paths'])) {
        if (-not [string]::IsNullOrWhiteSpace([string]$cp)) {
            if (-not (Test-AgentAdapterEditScopePath -Rel ([string]$cp) -AllowPaths $allowPaths)) {
                $diagScope = Get-AgentAdapterMutableDiagnostics -AdapterResult $ar
                Set-AgentAdapterPreRewriteChangedPaths -Diagnostics $diagScope -Paths $ar['changed_paths']
                $diagScope['scope_violation_path'] = [string]$cp
                $ar['status'] = 'FAILED'
                $ar['outcome'] = @{ kind = 'failed' }
                $ar['summary'] = 'SCOPE_VIOLATION'
                $ar['changed_paths'] = @()
                $ar['diagnostics'] = $diagScope
                break
            }
        }
    }

    if ($docsBind.IsReserved -and [string]$ar['status'] -eq 'SUCCEEDED') {
        $art = Test-AgentAdapterMobileFirstDocsSucceededArtifact -RepoRoot $root `
            -ExpectedAllowRel ([string]$docsBind.ExpectedAllowRel) `
            -ChangedPaths @($ar['changed_paths'])
        if (-not $art.Ok) {
            $diagDocs = Get-AgentAdapterMutableDiagnostics -AdapterResult $ar
            Set-AgentAdapterPreRewriteChangedPaths -Diagnostics $diagDocs -Paths $ar['changed_paths']
            $ar['status'] = 'FAILED'
            $ar['outcome'] = @{ kind = 'failed' }
            $ar['summary'] = [string]$art.Reason
            $ar['changed_paths'] = @()
            $ar['diagnostics'] = $diagDocs
        }
    }

    $term = [string]$ar['status']
    if ($term -notin $script:AgentAdapterTerminal) { $term = 'FAILED' }

    $resultPayload = [ordered]@{
        schema_version           = 1
        request_id               = $rid
        attempt_id               = $attemptId
        job_id                   = $jobId
        status                   = $term
        outcome                  = $ar['outcome']
        summary                  = [string]$ar['summary']
        changed_paths            = @($ar['changed_paths'])
        evidence_refs            = @($ar['evidence_refs'])
        typed_operation_requests = @($ar['typed_operation_requests'])
        diagnostics              = $ar['diagnostics']
        selected_adapter_id      = [string]$ar['selected_adapter_id']
        routing_reason           = $sel.Reason
    }
    if ($ar.ContainsKey('external_changed_paths')) {
        $resultPayload['external_changed_paths'] = @($ar['external_changed_paths'])
    }
    $resultPayload = Protect-AgentAdapterSecrets $resultPayload

    $resName = Get-AgentAdapterSafeFileName $attemptId
    $resPath = Join-Path (Get-AgentAdapterResultsDir $root) $resName
    [System.IO.File]::WriteAllText($resPath, (($resultPayload | ConvertTo-Json -Depth 12) + "`n"), $utf8)

    $taskObj['status'] = $term
    $taskObj['finished_at'] = (Get-Date).ToString('o')
    $leaf = if ($term -eq 'SUCCEEDED') { 'done' } else { 'rejected' }
    $donePath = Join-Path (Get-AgentAdapterTasksDir -RepoRoot $root -Leaf $leaf) $taskName
    [System.IO.File]::WriteAllText($procPath, (($taskObj | ConvertTo-Json -Depth 10) + "`n"), $utf8)
    [void](Move-AgentAdapterAtomic -Source $procPath -Destination $donePath)

    $coreOut = New-AgentAdapterCoreResult -Operation $op -Status 'SUCCEEDED' -RequestId $rid `
        -Result @{ task_status = $term; attempt_id = $attemptId; result = $resultPayload }
    $audit = Write-AgentAdapterAudit -RepoRoot $root -Record @{
        operation = $op; request_id = $rid; attempt_id = $attemptId; status = $term; adapter = $sel.AdapterId
    }
    $coreOut['audit_id'] = $audit

    $store[$rid] = @{ fingerprint = $fp; result = (ConvertTo-AgentAdapterHashtable $coreOut) }
    Save-AgentAdapterIdempotencyStore -Path $idemPath -Store $store
    return $coreOut
}

function Get-AgentAdapterTaskRecord {
    param([string]$RepoRoot, [string]$AttemptId)
    $name = Get-AgentAdapterSafeFileName $AttemptId
    if ([string]::IsNullOrWhiteSpace($name)) { return $null }
    foreach ($leaf in @('processing', 'pending', 'done', 'rejected')) {
        $p = Join-Path (Get-AgentAdapterTasksDir -RepoRoot $RepoRoot -Leaf $leaf) $name
        if (Test-Path -LiteralPath $p) {
            try {
                $o = ConvertTo-AgentAdapterHashtable (Get-Content -LiteralPath $p -Raw -Encoding UTF8 | ConvertFrom-Json)
                $o['_path'] = $p
                $o['_leaf'] = $leaf
                return $o
            }
            catch { return $null }
        }
    }
    return $null
}

function Get-AgentAdapterTaskStatusOp {
    param([hashtable]$Request, [string]$RepoRoot)
    $rid = [string]$Request['request_id']
    $attemptId = [string]$Request['attempt_id']
    if ([string]::IsNullOrWhiteSpace($attemptId)) {
        return (New-AgentAdapterCoreResult -Operation 'GET_TASK_STATUS' -Status 'REJECTED' -Reason 'ATTEMPT_ID_REQUIRED' -RequestId $rid)
    }
    # Allow missing workspace_ref: use RepoRoot
    $root = $RepoRoot
    if ($Request.ContainsKey('workspace_ref') -and -not [string]::IsNullOrWhiteSpace([string]$Request['workspace_ref'])) {
        $ws2 = Resolve-AgentAdapterWorkspace -Request $Request -DefaultRepoRoot $RepoRoot
        if (-not $ws2.Ok) {
            return (New-AgentAdapterCoreResult -Operation 'GET_TASK_STATUS' -Status 'REJECTED' -Reason $ws2.Reason -RequestId $rid)
        }
        $root = $ws2.RepoRoot
    }
    Initialize-AgentAdapterSpool $root
    $rec = Get-AgentAdapterTaskRecord -RepoRoot $root -AttemptId $attemptId
    if ($null -eq $rec) {
        return (New-AgentAdapterCoreResult -Operation 'GET_TASK_STATUS' -Status 'REJECTED' -Reason 'ATTEMPT_NOT_FOUND' -RequestId $rid)
    }
    return (New-AgentAdapterCoreResult -Operation 'GET_TASK_STATUS' -Status 'SUCCEEDED' -RequestId $rid -Result @{
            attempt_id = $attemptId
            job_id     = [string]$rec['job_id']
            status     = [string]$rec['status']
            adapter_id = [string]$rec['selected_adapter_id']
        })
}

function Get-AgentAdapterTaskResultOp {
    param([hashtable]$Request, [string]$RepoRoot)
    $rid = [string]$Request['request_id']
    $attemptId = [string]$Request['attempt_id']
    if ([string]::IsNullOrWhiteSpace($attemptId)) {
        return (New-AgentAdapterCoreResult -Operation 'GET_TASK_RESULT' -Status 'REJECTED' -Reason 'ATTEMPT_ID_REQUIRED' -RequestId $rid)
    }
    $root = $RepoRoot
    if ($Request.ContainsKey('workspace_ref') -and -not [string]::IsNullOrWhiteSpace([string]$Request['workspace_ref'])) {
        $ws2 = Resolve-AgentAdapterWorkspace -Request $Request -DefaultRepoRoot $RepoRoot
        if (-not $ws2.Ok) {
            return (New-AgentAdapterCoreResult -Operation 'GET_TASK_RESULT' -Status 'REJECTED' -Reason $ws2.Reason -RequestId $rid)
        }
        $root = $ws2.RepoRoot
    }
    Initialize-AgentAdapterSpool $root
    $resPath = Join-Path (Get-AgentAdapterResultsDir $root) (Get-AgentAdapterSafeFileName $attemptId)
    if (-not (Test-Path -LiteralPath $resPath)) {
        $rec = Get-AgentAdapterTaskRecord -RepoRoot $root -AttemptId $attemptId
        if ($null -eq $rec) {
            return (New-AgentAdapterCoreResult -Operation 'GET_TASK_RESULT' -Status 'REJECTED' -Reason 'ATTEMPT_NOT_FOUND' -RequestId $rid)
        }
        if ([string]$rec['status'] -notin $script:AgentAdapterTerminal) {
            return (New-AgentAdapterCoreResult -Operation 'GET_TASK_RESULT' -Status 'SUCCEEDED' -RequestId $rid -Result @{
                    terminal = $false; status = [string]$rec['status']
                })
        }
        return (New-AgentAdapterCoreResult -Operation 'GET_TASK_RESULT' -Status 'REJECTED' -Reason 'RESULT_MISSING' -RequestId $rid)
    }
    $payload = ConvertTo-AgentAdapterHashtable (Get-Content -LiteralPath $resPath -Raw -Encoding UTF8 | ConvertFrom-Json)
    return (New-AgentAdapterCoreResult -Operation 'GET_TASK_RESULT' -Status 'SUCCEEDED' -RequestId $rid -Result @{
            terminal = $true; result = (Protect-AgentAdapterSecrets $payload)
        })
}

function Stop-AgentAdapterTaskOp {
    param([hashtable]$Request, [string]$RepoRoot)
    $rid = [string]$Request['request_id']
    $attemptId = [string]$Request['attempt_id']
    if ([string]::IsNullOrWhiteSpace($attemptId)) {
        return (New-AgentAdapterCoreResult -Operation 'CANCEL_TASK' -Status 'REJECTED' -Reason 'ATTEMPT_ID_REQUIRED' -RequestId $rid)
    }
    $root = $RepoRoot
    Initialize-AgentAdapterSpool $root
    $rec = Get-AgentAdapterTaskRecord -RepoRoot $root -AttemptId $attemptId
    if ($null -eq $rec) {
        return (New-AgentAdapterCoreResult -Operation 'CANCEL_TASK' -Status 'REJECTED' -Reason 'ATTEMPT_NOT_FOUND' -RequestId $rid)
    }
    $st = [string]$rec['status']
    if ($st -in $script:AgentAdapterTerminal) {
        return (New-AgentAdapterCoreResult -Operation 'CANCEL_TASK' -Status 'SUCCEEDED' -RequestId $rid -Result @{
                already_terminal = $true; status = $st
            })
    }
    # Only pending/processing cancelable in scaffolding; fixture completes synchronously so rare.
    $path = [string]$rec['_path']
    $rec['status'] = 'CANCELLED'
    $rec['finished_at'] = (Get-Date).ToString('o')
    $rec.Remove('_path')
    $rec.Remove('_leaf')
    $utf8 = New-Object System.Text.UTF8Encoding $false
    $name = Get-AgentAdapterSafeFileName $attemptId
    $dest = Join-Path (Get-AgentAdapterTasksDir -RepoRoot $root -Leaf 'rejected') $name
    [System.IO.File]::WriteAllText($path, (($rec | ConvertTo-Json -Depth 10) + "`n"), $utf8)
    if ($path -ne $dest) {
        [void](Move-AgentAdapterAtomic -Source $path -Destination $dest)
    }
    return (New-AgentAdapterCoreResult -Operation 'CANCEL_TASK' -Status 'SUCCEEDED' -RequestId $rid -Result @{
            status = 'CANCELLED'
        })
}

function Recover-AgentAdapterStaleProcessing {
    param([string]$RepoRoot, [int]$StaleSec = 0)
    if ($StaleSec -le 0) { $StaleSec = $script:AgentAdapterStaleSec }
    Initialize-AgentAdapterSpool $RepoRoot
    $proc = Get-AgentAdapterTasksDir -RepoRoot $RepoRoot -Leaf 'processing'
    $rej = Get-AgentAdapterTasksDir -RepoRoot $RepoRoot -Leaf 'rejected'
    $now = Get-Date
    $n = 0
    foreach ($f in @(Get-ChildItem -LiteralPath $proc -Filter '*.json' -File -ErrorAction SilentlyContinue)) {
        $age = ($now - $f.LastWriteTime).TotalSeconds
        if ($age -lt $StaleSec) { continue }
        $dest = Join-Path $rej $f.Name
        if (Test-Path -LiteralPath $dest) {
            $dest = Join-Path $rej ($f.BaseName + '-stale-' + [guid]::NewGuid().ToString('n').Substring(0, 8) + '.json')
        }
        $mv = Move-AgentAdapterAtomic -Source $f.FullName -Destination $dest
        if ($mv.Ok) { $n++ }
    }
    return $n
}

function Test-AgentAdapterTerminalImmutable {
    param([string]$RepoRoot, [string]$AttemptId, [hashtable]$IncomingNonTerminal)
    $rec = Get-AgentAdapterTaskRecord -RepoRoot $RepoRoot -AttemptId $AttemptId
    if ($null -eq $rec) { return [pscustomobject]@{ Ok = $true; Reason = '' } }
    if ([string]$rec['status'] -in $script:AgentAdapterTerminal) {
        return [pscustomobject]@{ Ok = $false; Reason = 'TERMINAL_IMMUTABLE' }
    }
    return [pscustomobject]@{ Ok = $true; Reason = '' }
}
