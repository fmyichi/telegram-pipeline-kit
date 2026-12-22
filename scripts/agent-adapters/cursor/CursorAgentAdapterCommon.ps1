<#
.SYNOPSIS
  Cursor vendor adapter helpers (dot-source only). Vendor-specific; not Pipeline Core.

.DESCRIPTION
  Transport: Cursor Agent CLI print mode (agent -p / --print) per official headless docs.
  Does not accept caller executable/flags/cwd/token. Does not install/login/change settings.
#>

Set-StrictMode -Version Latest

$script:CursorAdapterId = 'cursor_cli_v1'
$script:CursorAdapterTransport = 'cli_print_v1'
$script:CursorAdapterMaxOutputBytes = 512KB
$script:CursorAdapterDefaultTimeoutSec = 180
# Explicit marker file under an allow_path directory root (never the directory itself).
$script:CursorAdapterDirectoryMarkerLeaf = 'pipeline-cursor-nonui-marker.md'
$script:CursorAdapterDefaultMarkerRel = 'docs/fixtures/agent-adapter/cursor-nonui-smoke.md'

# JOB-MOBILE-FIRST-TELEGRAM-E2E-011: fixed two-artifact Cursor binding (no fixture_v1 fallback).
$script:CursorAdapterMobileFirstE2E011JobId = 'JOB-MOBILE-FIRST-TELEGRAM-E2E-011'
$script:CursorAdapterMobileFirstE2E011AllowPaths = @(
    'docs/fixtures/mobile-first/telegram-e2e-011.md',
    'docs/reports/2026-11-03_telegram-e2e-011.md'
)
$script:CursorAdapterMobileFirstE2E011FixtureText = "# Telegram E2E 011`nmode: single-job-proof`n"
$script:CursorAdapterMobileFirstE2E011FixtureSha256 = '2C896CC1C70E44A4024A9833BF92ABDF248D1789BE96DD722D07BB808EBADC04'
$script:CursorAdapterMobileFirstE2E011PromptMode = 'mobile_first_e2e011_two_artifacts'

# JOB-MOBILE-FIRST-TELEGRAM-E2E-012: fixed two-artifact Cursor binding (no fixture_v1 fallback).
$script:CursorAdapterMobileFirstE2E012JobId = 'JOB-MOBILE-FIRST-TELEGRAM-E2E-012'
$script:CursorAdapterMobileFirstE2E012AllowPaths = @(
    'docs/fixtures/mobile-first/telegram-e2e-012.md',
    'docs/reports/2026-11-06_telegram-e2e-012.md'
)
$script:CursorAdapterMobileFirstE2E012FixtureText = "# Telegram E2E 012`nmode: delayed-approval-proof`n"
$script:CursorAdapterMobileFirstE2E012FixtureSha256 = '220801A19E33D10B610089E5CC68A908C3CC7BF14D668E6BEAB312EC0096464E'
$script:CursorAdapterMobileFirstE2E012PromptMode = 'mobile_first_e2e012_two_artifacts'

# Reserved JOB-MOBILE-FIRST-DOCS-* create-only single Markdown (Core binding; no per-Job code).
$script:CursorAdapterMobileFirstDocsPromptMode = 'mobile_first_docs_single_create'

# Pipeline-owned locator candidates only (never caller-supplied).
$script:CursorAgentLocatorCandidates = @(
    { Join-Path $env:LOCALAPPDATA 'cursor-agent\agent.cmd' },
    { Join-Path $env:LOCALAPPDATA 'cursor-agent\agent.ps1' },
    { Join-Path $env:LOCALAPPDATA 'cursor-agent\agent.exe' },
    { Join-Path $env:USERPROFILE '.local\bin\agent.exe' },
    { Join-Path $env:USERPROFILE '.local\bin\agent.cmd' },
    {
        $cmd = Get-Command 'agent' -ErrorAction SilentlyContinue
        if ($cmd) { [string]$cmd.Source } else { '' }
    }
)

function Get-CursorAdapterForbiddenRequestKeys {
    return @(
        'executable', 'executable_path', 'exepath', 'agent_path', 'cursor_path',
        'argv', 'cli_flags', 'flags', 'cwd_override', 'working_directory',
        'shell', 'command', 'script', 'api_key', 'cursor_api_key', 'auth_token',
        'model', 'model_override', 'permission_bypass', 'yolo', 'force_flag',
        'raw_prompt', 'prompt_override'
    )
}

function Test-CursorAdapterIntakeModel {
    <#
      DISPATCH-063. The CLI is the authority on which models exist.
      A present value must be one non-empty line within the existing
      256-character argument-string cap. Membership in a list is not checked.
    #>
    param([string]$Value)
    if ([string]::IsNullOrWhiteSpace($Value)) {
        return [pscustomobject]@{ Ok = $false; Reason = 'MODEL_NOT_ALLOWED'; Model = '' }
    }
    $model = $Value.Trim()
    if ($model.Length -gt 256 -or $model -match '\s') {
        return [pscustomobject]@{ Ok = $false; Reason = 'MODEL_NOT_ALLOWED'; Model = '' }
    }
    return [pscustomobject]@{ Ok = $true; Reason = ''; Model = $model }
}

function Test-CursorAdapterPaperIntakeModel {
    param([hashtable]$Map, [bool]$RunsCursorAdapter)
    if ($null -eq $Map -or -not $Map.ContainsKey('intake_model')) {
        return [pscustomobject]@{ Ok = $true; Reason = ''; Model = '' }
    }
    if (-not $RunsCursorAdapter) {
        return [pscustomobject]@{ Ok = $false; Reason = 'MODEL_NOT_ALLOWED'; Model = '' }
    }
    return (Test-CursorAdapterIntakeModel -Value ([string]$Map['intake_model']))
}

function Get-CursorAdapterTaskIntakeModel {
    param([hashtable]$Task)
    if ($null -eq $Task -or -not $Task.ContainsKey('intake_model')) {
        return [pscustomobject]@{ Ok = $true; Reason = ''; Model = '' }
    }
    return (Test-CursorAdapterIntakeModel -Value ([string]$Task['intake_model']))
}

function Remove-CursorAdapterIntakeModelFromJobText {
    param([string]$JobText)
    if ([string]::IsNullOrEmpty($JobText) -or $JobText -notmatch '(?m)^\s*intake_model\s*:') { return $JobText }
    $normalized = $JobText -replace "`r`n", "`n" -replace "`r", "`n"
    $kept = New-Object System.Collections.Generic.List[string]
    foreach ($line in ($normalized -split "`n", -1)) {
        if ($line -match '^\s*intake_model\s*:') { continue }
        [void]$kept.Add($line)
    }
    return ($kept -join "`n")
}

function Get-CursorAdapterLaunchArguments {
    param(
        [bool]$UseForceApply,
        [string]$ShortPrompt,
        [string]$IntakeModel = ''
    )
    $tail = New-Object System.Collections.Generic.List[string]
    [void]$tail.Add('-p')
    if (-not [string]::IsNullOrWhiteSpace($IntakeModel)) {
        [void]$tail.Add('--model')
        [void]$tail.Add($IntakeModel)
    }
    if ($UseForceApply) { [void]$tail.Add('--force') }
    [void]$tail.Add('--output-format')
    [void]$tail.Add('stream-json')
    [void]$tail.Add($ShortPrompt)
    return @($tail.ToArray())
}

function New-CursorAdapterLaunchDiagnostics {
    param([hashtable]$Fields, [string]$LaunchModel = '')
    $diag = @{}
    if ($null -ne $Fields) {
        foreach ($k in @($Fields.Keys)) { $diag[$k] = $Fields[$k] }
    }
    if (-not [string]::IsNullOrWhiteSpace($LaunchModel)) { $diag['launch_model'] = $LaunchModel }
    return $diag
}

function New-CursorAdapterVendorFailureResult {
    <#
      DISPATCH-063.       Dedicated stderr classifications return here.
      Permission and shell stays are BLOCKED. Anything else returns null
      so the caller keeps the generic nonzero-exit fallback.
    #>
    param($Probe, [int]$ExitCode, [string]$Stderr, [string]$LaunchModel)
    if ($null -eq $Probe -or [bool]$Probe.Ok) { return $null }
    $reason = [string]$Probe.Reason
    if ($reason -eq 'MODEL_UNAVAILABLE') {
        $line = [string]$Probe.Detail
        return @{
            status = 'FAILED'
            outcome = @{ kind = 'failed' }
            summary = 'MODEL_UNAVAILABLE'
            changed_paths = @(); evidence_refs = @(); typed_operation_requests = @()
            diagnostics = (New-CursorAdapterLaunchDiagnostics -Fields @{
                adapter = $script:CursorAdapterId
                exit_code = $ExitCode
                detail = $line
                refusal_line = $line
                stderr_len = ([string]$Stderr).Length
            } -LaunchModel $LaunchModel)
            selected_adapter_id = $script:CursorAdapterId
        }
    }
    if ($reason -eq 'AGENT_AUTH_REQUIRED') {
        return @{
            status = 'FAILED'
            outcome = @{ kind = 'failed' }
            summary = 'AGENT_AUTH_REQUIRED'
            changed_paths = @(); evidence_refs = @(); typed_operation_requests = @()
            diagnostics = (New-CursorAdapterLaunchDiagnostics -Fields @{
                adapter = $script:CursorAdapterId
                exit_code = $ExitCode
                detail = [string]$Probe.Detail
                stderr_len = ([string]$Stderr).Length
            } -LaunchModel $LaunchModel)
            selected_adapter_id = $script:CursorAdapterId
        }
    }
    if ($reason -in @('INTERACTIVE_OR_PERMISSION_PROMPT', 'SHELL_TOOL_REQUESTED')) {
        return @{
            status = 'BLOCKED'
            outcome = @{ kind = 'blocked_human_prerequisite' }
            summary = $reason
            changed_paths = @(); evidence_refs = @(); typed_operation_requests = @()
            diagnostics = (New-CursorAdapterLaunchDiagnostics -Fields @{
                adapter = $script:CursorAdapterId
                exit_code = $ExitCode
                detail = [string]$Probe.Detail
                stderr_len = ([string]$Stderr).Length
            } -LaunchModel $LaunchModel)
            selected_adapter_id = $script:CursorAdapterId
        }
    }
    return $null
}

function Get-CursorAdapterFsStamp {
    <#
      Stamp allow_paths entries for pre/post observe.
      FileInfo has Length; DirectoryInfo does not (StrictMode PropertyNotFoundStrict).
      RELIABILITY-002 crash shape: allow_paths directory roots (scripts/tests/docs).
    #>
    param(
        [Parameter(Mandatory = $true)]
        $Item
    )
    if ($null -eq $Item) {
        throw 'Get-CursorAdapterFsStamp: Item is null'
    }
    $ticks = $Item.LastWriteTimeUtc.Ticks
    if ($Item -is [System.IO.FileInfo]) {
        return ('{0}|{1}' -f $Item.Length, $ticks)
    }
    if ($Item -is [System.IO.DirectoryInfo]) {
        return ('dir|{0}' -f $ticks)
    }
    throw ("Get-CursorAdapterFsStamp: unsupported item type {0}" -f $Item.GetType().FullName)
}

function Test-CursorAdapterForbiddenInjection {
    param($Node, [string]$Path = '')
    if ($null -eq $Node) {
        return [pscustomobject]@{ Ok = $true; Reason = ''; Path = '' }
    }
    $bad = Get-CursorAdapterForbiddenRequestKeys
    if ($Node -is [hashtable] -or $Node -is [System.Collections.IDictionary]) {
        foreach ($k in @($Node.Keys)) {
            $key = [string]$k
            $child = if ($Path) { "$Path.$key" } else { $key }
            $kl = $key.ToLowerInvariant()
            foreach ($b in $bad) {
                if ($kl -eq $b -or ($kl -replace '_', '') -eq ($b -replace '_', '')) {
                    return [pscustomobject]@{ Ok = $false; Reason = 'CURSOR_INJECTION_FORBIDDEN'; Path = $child }
                }
            }
            $inner = Test-CursorAdapterForbiddenInjection -Node $Node[$k] -Path $child
            if (-not $inner.Ok) { return $inner }
        }
        return [pscustomobject]@{ Ok = $true; Reason = ''; Path = '' }
    }
    if ($Node -is [System.Collections.IEnumerable] -and -not ($Node -is [string])) {
        $i = 0
        foreach ($item in $Node) {
            $inner = Test-CursorAdapterForbiddenInjection -Node $item -Path ("{0}[{1}]" -f $Path, $i)
            if (-not $inner.Ok) { return $inner }
            $i++
        }
    }
    return [pscustomobject]@{ Ok = $true; Reason = ''; Path = '' }
}

function Resolve-CursorAgentExecutable {
    foreach ($maker in $script:CursorAgentLocatorCandidates) {
        try {
            $p = & $maker
            if (-not [string]::IsNullOrWhiteSpace($p) -and (Test-Path -LiteralPath $p)) {
                return [pscustomobject]@{ Found = $true; Path = $p; Reason = 'LOCATOR_HIT' }
            }
        }
        catch { }
    }
    return [pscustomobject]@{ Found = $false; Path = ''; Reason = 'AGENT_CLI_NOT_FOUND' }
}

function Resolve-CursorAdapterLaunchTarget {
    <#
      Launch FileName/Arguments from Resolve-CursorAgentExecutable (Found/Path).
      Get-CursorAdapterDiscovery AVAILABLE has no 'path' — do not read discovery for launch.
      Process.Start must not run when Ok=false.
    #>
    param([string[]]$ArgList = @())
    $loc = Resolve-CursorAgentExecutable
    if (-not [bool]$loc.Found) {
        return [pscustomobject]@{
            Ok = $false; Reason = [string]$loc.Reason; LocPath = ''; FileName = ''; Arguments = ''
        }
    }
    $locPath = [string]$loc.Path
    if ([string]::IsNullOrWhiteSpace($locPath)) {
        return [pscustomobject]@{
            Ok = $false; Reason = 'AGENT_CLI_PATH_EMPTY'; LocPath = ''; FileName = ''; Arguments = ''
        }
    }
    if (-not (Test-Path -LiteralPath $locPath)) {
        return [pscustomobject]@{
            Ok = $false; Reason = 'AGENT_CLI_PATH_MISSING'; LocPath = $locPath; FileName = ''; Arguments = ''
        }
    }
    $item = Get-Item -LiteralPath $locPath -ErrorAction SilentlyContinue
    if ($null -eq $item -or [bool]$item.PSIsContainer) {
        return [pscustomobject]@{
            Ok = $false; Reason = 'AGENT_CLI_PATH_NOT_FILE'; LocPath = $locPath; FileName = ''; Arguments = ''
        }
    }
    $quoted = New-Object System.Collections.Generic.List[string]
    foreach ($a in @($ArgList)) {
        $s = [string]$a
        if ($s -match '[\s"]') { [void]$quoted.Add('"' + ($s -replace '"', '\"') + '"') }
        else { [void]$quoted.Add($s) }
    }
    $joined = ($quoted.ToArray() -join ' ')
    if ($locPath -like '*.ps1') {
        $ps = (Get-Command powershell.exe -ErrorAction SilentlyContinue)
        if ($null -eq $ps -or [string]::IsNullOrWhiteSpace([string]$ps.Source)) {
            return [pscustomobject]@{
                Ok = $false; Reason = 'POWERSHELL_HOST_MISSING'; LocPath = $locPath; FileName = ''; Arguments = ''
            }
        }
        return [pscustomobject]@{
            Ok        = $true
            Reason    = 'LOCATOR_PS1'
            LocPath   = $locPath
            FileName  = [string]$ps.Source
            Arguments = ('-NoProfile -ExecutionPolicy Bypass -File "{0}" {1}' -f $locPath, $joined).Trim()
        }
    }
    return [pscustomobject]@{
        Ok        = $true
        Reason    = 'LOCATOR_EXE'
        LocPath   = $locPath
        FileName  = $locPath
        Arguments = $joined
    }
}

function Test-CursorAgentAuthHints {
    # Prefer live `agent status` (no secrets logged). Fallback to presence-only hints.
    $loc = Resolve-CursorAgentExecutable
    if ($loc.Found) {
        try {
            $prev = $ErrorActionPreference
            $ErrorActionPreference = 'Continue'
            $out = & $loc.Path 'status' 2>&1 | Out-String
            $ErrorActionPreference = $prev
            $text = [string]$out
            if ($text -match '(?i)Logged in') {
                return [pscustomobject]@{
                    AuthFilePresent = $false
                    EnvApiKeyPresent = $false
                    EnvAuthTokenPresent = $false
                    LikelyAuthenticated = $true
                    StatusProbe = 'LOGGED_IN'
                }
            }
            if ($text -match '(?i)Not logged in') {
                return [pscustomobject]@{
                    AuthFilePresent = $false
                    EnvApiKeyPresent = $false
                    EnvAuthTokenPresent = $false
                    LikelyAuthenticated = $false
                    StatusProbe = 'NOT_LOGGED_IN'
                }
            }
        }
        catch { }
    }
    $hasAuthFile = Test-Path -LiteralPath (Join-Path $env:USERPROFILE '.cursor\auth.json')
    $hasEnvKey = -not [string]::IsNullOrWhiteSpace([string]$env:CURSOR_API_KEY)
    $hasEnvTok = -not [string]::IsNullOrWhiteSpace([string]$env:CURSOR_AUTH_TOKEN)
    return [pscustomobject]@{
        AuthFilePresent = $hasAuthFile
        EnvApiKeyPresent = $hasEnvKey
        EnvAuthTokenPresent = $hasEnvTok
        LikelyAuthenticated = ($hasAuthFile -or $hasEnvKey -or $hasEnvTok)
        StatusProbe = 'HINTS_ONLY'
    }
}

function Get-CursorAdapterDiscovery {
    <#
      Normalized discovery outcomes for Contract v1 routing.
      Does not install, login, or mutate settings. Does not execute agent by default.
    #>
    $loc = Resolve-CursorAgentExecutable
    if (-not $loc.Found) {
        return [ordered]@{
            adapter_id     = $script:CursorAdapterId
            transport      = $script:CursorAdapterTransport
            discovery      = 'UNAVAILABLE'
            available      = $false
            auth_ok        = $false
            reason         = 'AGENT_CLI_NOT_FOUND'
            prerequisite   = 'Install Cursor Agent CLI (official Windows install), then authenticate; do not change Pipeline trust policy.'
            capabilities   = @('repo_read', 'bounded_edit', 'structured_result', 'noninteractive_exec', 'typed_op_handoff')
        }
    }
    $auth = Test-CursorAgentAuthHints
    if (-not $auth.LikelyAuthenticated) {
        return [ordered]@{
            adapter_id     = $script:CursorAdapterId
            transport      = $script:CursorAdapterTransport
            discovery      = 'AUTH_REQUIRED'
            available      = $true
            auth_ok        = $false
            reason         = 'AUTH_HINTS_MISSING'
            prerequisite   = 'Authenticate Cursor Agent CLI (agent login or approved API key env); no settings weakening.'
            capabilities   = @('repo_read', 'bounded_edit', 'structured_result', 'noninteractive_exec', 'typed_op_handoff')
            executable_present = $true
        }
    }
    return [ordered]@{
        adapter_id     = $script:CursorAdapterId
        transport      = $script:CursorAdapterTransport
        discovery      = 'AVAILABLE'
        available      = $true
        auth_ok        = $true
        reason         = 'LOCATOR_AND_AUTH_HINTS_OK'
        prerequisite   = ''
        capabilities   = @('repo_read', 'bounded_edit', 'structured_result', 'noninteractive_exec', 'typed_op_handoff')
        executable_present = $true
    }
}

function Get-CursorAdapterNormalizedAllowRel {
    param([string]$Rel)
    if ($null -eq $Rel) { return '' }
    $t = ([string]$Rel) -replace '\\', '/'
    return $t.Trim().TrimStart('/')
}

function Test-CursorAdapterAllowRelLooksLikeFile {
    param([string]$Rel)
    $n = Get-CursorAdapterNormalizedAllowRel $Rel
    if ([string]::IsNullOrWhiteSpace($n)) { return $false }
    $leaf = $n
    $idx = $n.LastIndexOf('/')
    if ($idx -ge 0 -and $idx -lt ($n.Length - 1)) { $leaf = $n.Substring($idx + 1) }
    return [bool]($leaf -match '\.[A-Za-z0-9_-]+$')
}

function Test-CursorAdapterAllowRelIsDirectoryOnDisk {
    param(
        [string]$RepoRoot,
        [string]$Rel
    )
    $n = Get-CursorAdapterNormalizedAllowRel $Rel
    if ([string]::IsNullOrWhiteSpace($n) -or [string]::IsNullOrWhiteSpace($RepoRoot)) { return $false }
    $full = Join-Path $RepoRoot ($n -replace '/', '\')
    if (-not (Test-Path -LiteralPath $full)) { return $false }
    $item = Get-Item -LiteralPath $full
    return ($item -is [System.IO.DirectoryInfo])
}

function Test-CursorAdapterAllowRelIsBinaryAsset {
    param([string]$Rel)
    $n = Get-CursorAdapterNormalizedAllowRel $Rel
    if ([string]::IsNullOrWhiteSpace($n)) { return $false }
    return [bool]($n -match '(?i)\.(umap|uasset)$')
}

function Resolve-CursorAdapterMarkerTargetPath {
    <#
      Pick an explicit file path for the non-UI job marker.
      RELIABILITY-003 failure shape: allow_paths=["scripts","tests","docs"] → primary was
      directory root "scripts" and prompt said "Target file ONLY: scripts" → nested FAILED.
      Never use a directory root as create/update target. Never escape allow_paths.
      DISPATCH-014: never select binary Unreal assets (.umap/.uasset) as stamp targets.
    #>
    param(
        [string]$RepoRoot = '',
        [string[]]$AllowPaths = @()
    )
    $normalized = @()
    foreach ($raw in @($AllowPaths)) {
        $n = Get-CursorAdapterNormalizedAllowRel $raw
        if (-not [string]::IsNullOrWhiteSpace($n)) { $normalized += $n }
    }

    # 1) Prefer an allow_path that is already a file (existing FileInfo or file-like rel).
    foreach ($ap in $normalized) {
        if (Test-CursorAdapterAllowRelIsBinaryAsset -Rel $ap) { continue }
        if (Test-CursorAdapterAllowRelIsDirectoryOnDisk -RepoRoot $RepoRoot -Rel $ap) { continue }
        $full = ''
        if (-not [string]::IsNullOrWhiteSpace($RepoRoot)) {
            $full = Join-Path $RepoRoot ($ap -replace '/', '\')
        }
        $isFileOnDisk = $false
        if (-not [string]::IsNullOrWhiteSpace($full) -and (Test-Path -LiteralPath $full)) {
            $item = Get-Item -LiteralPath $full
            $isFileOnDisk = ($item -is [System.IO.FileInfo])
        }
        if ($isFileOnDisk -or (Test-CursorAdapterAllowRelLooksLikeFile -Rel $ap)) {
            if (Test-AgentAdapterEditScopePath -Rel $ap -AllowPaths $normalized) { return $ap }
        }
    }

    # 2) Directory allow_path roots → explicit marker file under that directory (still in allow).
    foreach ($ap in $normalized) {
        $isDir = Test-CursorAdapterAllowRelIsDirectoryOnDisk -RepoRoot $RepoRoot -Rel $ap
        if (-not $isDir) {
            # Non-existent path with no file extension → treat as directory intent only when no slash file leaf.
            if (Test-CursorAdapterAllowRelLooksLikeFile -Rel $ap) { continue }
            $isDir = $true
        }
        if (-not $isDir) { continue }
        $marker = ($ap.TrimEnd('/') + '/' + $script:CursorAdapterDirectoryMarkerLeaf)
        if (Test-AgentAdapterEditScopePath -Rel $marker -AllowPaths $normalized) { return $marker }
    }

    # 3) Contract default marker file, only when still inside allow_paths.
    if ($normalized.Count -gt 0 `
            -and (Test-AgentAdapterEditScopePath -Rel $script:CursorAdapterDefaultMarkerRel -AllowPaths $normalized)) {
        return $script:CursorAdapterDefaultMarkerRel
    }

    return ''
}

function Test-CursorAdapterMobileFirstE2E011AllowScope {
    <#
      Exact two allow_paths for JOB-MOBILE-FIRST-TELEGRAM-E2E-011. Order-independent set equality.
      Rejects missing, extra, duplicate-collapsed, or foreign paths.
    #>
    param([string[]]$AllowPaths = @())
    $expected = @($script:CursorAdapterMobileFirstE2E011AllowPaths)
    $norm = @()
    foreach ($raw in @($AllowPaths)) {
        $n = Get-CursorAdapterNormalizedAllowRel $raw
        if (-not [string]::IsNullOrWhiteSpace($n)) { $norm += $n }
    }
    if ($norm.Count -ne $expected.Count) {
        return [pscustomobject]@{ Ok = $false; Reason = 'E2E011_ALLOW_SCOPE_COUNT' }
    }
    $set = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
    foreach ($n in $norm) { [void]$set.Add($n) }
    if ($set.Count -ne $expected.Count) {
        return [pscustomobject]@{ Ok = $false; Reason = 'E2E011_ALLOW_SCOPE_MISMATCH' }
    }
    foreach ($e in $expected) {
        if (-not $set.Contains($e)) {
            return [pscustomobject]@{ Ok = $false; Reason = 'E2E011_ALLOW_SCOPE_MISMATCH' }
        }
    }
    return [pscustomobject]@{ Ok = $true; Reason = '' }
}

function Test-CursorAdapterMobileFirstE2E012AllowScope {
    <#
      Exact two allow_paths for JOB-MOBILE-FIRST-TELEGRAM-E2E-012. Order-independent set equality.
      Rejects missing, extra, duplicate-collapsed, or foreign paths.
    #>
    param([string[]]$AllowPaths = @())
    $expected = @($script:CursorAdapterMobileFirstE2E012AllowPaths)
    $norm = @()
    foreach ($raw in @($AllowPaths)) {
        $n = Get-CursorAdapterNormalizedAllowRel $raw
        if (-not [string]::IsNullOrWhiteSpace($n)) { $norm += $n }
    }
    if ($norm.Count -ne $expected.Count) {
        return [pscustomobject]@{ Ok = $false; Reason = 'E2E012_ALLOW_SCOPE_COUNT' }
    }
    $set = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
    foreach ($n in $norm) { [void]$set.Add($n) }
    if ($set.Count -ne $expected.Count) {
        return [pscustomobject]@{ Ok = $false; Reason = 'E2E012_ALLOW_SCOPE_MISMATCH' }
    }
    foreach ($e in $expected) {
        if (-not $set.Contains($e)) {
            return [pscustomobject]@{ Ok = $false; Reason = 'E2E012_ALLOW_SCOPE_MISMATCH' }
        }
    }
    return [pscustomobject]@{ Ok = $true; Reason = '' }
}

function New-CursorAdapterMobileFirstE2E011TaskPrompt {
    param(
        [hashtable]$Task,
        [string]$JobText,
        [string[]]$AllowPaths
    )
    $jobId = [string]$Task['job_id']
    $attempt = [string]$Task['attempt_id']
    $fixtureRel = $script:CursorAdapterMobileFirstE2E011AllowPaths[0]
    $reportRel = $script:CursorAdapterMobileFirstE2E011AllowPaths[1]
    $fixtureSha = $script:CursorAdapterMobileFirstE2E011FixtureSha256
    $fixtureBody = $script:CursorAdapterMobileFirstE2E011FixtureText.TrimEnd("`r", "`n")
    $allow = ($AllowPaths | ForEach-Object { "- $_" }) -join "`n"
    $safety = @"
You are a Pipeline Cursor vendor adapter worker (non-UI print mode).
Hard rules for job_id=$jobId (mobile_first_telegram_e2e_011 two artifacts):
- Create or update ONLY these two files (both required; no other paths):
  1) $fixtureRel
  2) $reportRel
- Fixture file MUST be UTF-8 with no BOM, LF line endings only, trailing LF, exact two lines:
$fixtureBody
- Expected fixture content SHA-256 (UTF-8 bytes): $fixtureSha
- Do NOT rewrite the fixture if it already matches those exact bytes; still ensure the Report file exists/updated.
- Report file ($reportRel): record only edits this Agent actually performed and the observed adapter outcome.
  Do NOT claim Typed suite validation success, Telegram approval, Finalizer publication, or measurement completion unless this Agent personally performed and verified that step (it normally has not).
- Do NOT create or update any path outside the allow_paths list below.
- Do NOT commit, push, amend, rebase, force-push, or finalize.
- Do NOT change Telegram approval, Task Scheduler, Host, Pipeline trust/allowlists, or CLI permission settings.
- Do NOT run shell/terminal tools. File read/write tools only.
- Do NOT ask for interactive UI approval; complete or fail closed.
- Include in your final message a JSON object with keys:
  status (SUCCEEDED|FAILED|BLOCKED), outcome_kind (completed_edit|noop|failed|blocked_human_prerequisite),
  summary (short), changed_paths (array of the two allow_paths touched; empty for noop), evidence_refs (array).
Job binding: job_id=$jobId attempt_id=$attempt adapter=cursor transport=cli_print_v1 mode=$($script:CursorAdapterMobileFirstE2E011PromptMode)
Allow paths:
$allow
Canonical Job excerpt follows (context only; obey allow_paths and fixture byte rules above):
"@
    $excerpt = if ([string]::IsNullOrWhiteSpace($JobText)) { '' } else {
        if ($JobText.Length -gt 6000) { $JobText.Substring(0, 6000) } else { $JobText }
    }
    return ($safety + "`n`n" + $excerpt)
}

function New-CursorAdapterMobileFirstE2E012TaskPrompt {
    param(
        [hashtable]$Task,
        [string]$JobText,
        [string[]]$AllowPaths
    )
    $jobId = [string]$Task['job_id']
    $attempt = [string]$Task['attempt_id']
    $fixtureRel = $script:CursorAdapterMobileFirstE2E012AllowPaths[0]
    $reportRel = $script:CursorAdapterMobileFirstE2E012AllowPaths[1]
    $fixtureSha = $script:CursorAdapterMobileFirstE2E012FixtureSha256
    $fixtureBody = $script:CursorAdapterMobileFirstE2E012FixtureText.TrimEnd("`r", "`n")
    $allow = ($AllowPaths | ForEach-Object { "- $_" }) -join "`n"
    $safety = @"
You are a Pipeline Cursor vendor adapter worker (non-UI print mode).
Hard rules for job_id=$jobId (mobile_first_telegram_e2e_012 two artifacts):
- Create or update ONLY these two files (both required; no other paths):
  1) $fixtureRel
  2) $reportRel
- Fixture file MUST be UTF-8 with no BOM, LF line endings only, trailing LF, exact two lines:
$fixtureBody
- Expected fixture content SHA-256 (UTF-8 bytes): $fixtureSha
- Do NOT rewrite the fixture if it already matches those exact bytes; still ensure the Report file exists/updated.
- Report file ($reportRel): record only edits this Agent actually performed and the observed adapter outcome.
  Do NOT claim Typed suite validation success, Telegram approval, Finalizer publication, or measurement completion unless this Agent personally performed and verified that step (it normally has not).
- Do NOT create or update any path outside the allow_paths list below.
- Do NOT commit, push, amend, rebase, force-push, or finalize.
- Do NOT change Telegram approval, Task Scheduler, Host, Pipeline trust/allowlists, or CLI permission settings.
- Do NOT run shell/terminal tools. File read/write tools only.
- Do NOT ask for interactive UI approval; complete or fail closed.
- Include in your final message a JSON object with keys:
  status (SUCCEEDED|FAILED|BLOCKED), outcome_kind (completed_edit|noop|failed|blocked_human_prerequisite),
  summary (short), changed_paths (array of the two allow_paths touched; empty for noop), evidence_refs (array).
Job binding: job_id=$jobId attempt_id=$attempt adapter=cursor transport=cli_print_v1 mode=$($script:CursorAdapterMobileFirstE2E012PromptMode)
Allow paths:
$allow
Canonical Job excerpt follows (context only; obey allow_paths and fixture byte rules above):
"@
    $excerpt = if ([string]::IsNullOrWhiteSpace($JobText)) { '' } else {
        if ($JobText.Length -gt 6000) { $JobText.Substring(0, 6000) } else { $JobText }
    }
    return ($safety + "`n`n" + $excerpt)
}

function New-CursorAdapterMobileFirstDocsTaskPrompt {
    param(
        [hashtable]$Task,
        [string]$JobText,
        [string[]]$AllowPaths,
        [string]$ExpectedAllowRel
    )
    $jobId = [string]$Task['job_id']
    $attempt = [string]$Task['attempt_id']
    $target = [string]$ExpectedAllowRel
    $allow = ($AllowPaths | ForEach-Object { "- $_" }) -join "`n"
    $safety = @"
You are a Pipeline Cursor vendor adapter worker (non-UI print mode).
Hard rules for job_id=$jobId (mobile_first_docs_single_create):
- Create ONLY this one new Markdown file (exact path; no other paths): $target
- Do NOT overwrite if that file already exists; fail closed instead of rewriting.
- File MUST be non-empty UTF-8 Markdown (no BOM preferred). Content must follow the canonical Job body work description below.
- Do NOT create or update any path outside the single allow_paths entry below.
- Do NOT commit, push, amend, rebase, force-push, finalize, or publish.
- Do NOT change Telegram approval, Task Scheduler, Host, Pipeline trust/allowlists, or CLI permission settings.
- Do NOT run shell/terminal tools. File read/write tools only.
- Do NOT ask for interactive UI approval; complete or fail closed.
- Do NOT claim Typed suite validation success, Telegram approval, Finalizer publication, or measurement completion unless this Agent personally performed and verified that step (it normally has not).
- Include in your final message a JSON object with keys:
  status (SUCCEEDED|FAILED|BLOCKED), outcome_kind (completed_edit|failed|blocked_human_prerequisite),
  summary (short), changed_paths (array with exactly the one allow_paths file), evidence_refs (array).
Job binding: job_id=$jobId attempt_id=$attempt adapter=cursor transport=cli_print_v1 mode=$($script:CursorAdapterMobileFirstDocsPromptMode)
Allow paths:
$allow
Canonical Job body follows (source of document work content; obey allow_paths above):
"@
    $excerpt = if ([string]::IsNullOrWhiteSpace($JobText)) { '' } else {
        if ($JobText.Length -gt 8000) { $JobText.Substring(0, 8000) } else { $JobText }
    }
    return ($safety + "`n`n" + $excerpt)
}

function Get-CursorAdapterTaskPromptForLaunch {
    <#
      Single launch prompt path used by Invoke-CursorAgentAdapterTask.
      E2E-011 / E2E-012: exact two-artifact scope gate + dedicated prompt (no marker-only).
      Reserved JOB-MOBILE-FIRST-DOCS-*: create-only single Markdown prompt.
      Reserved JOB-TELEGRAM-DEV-ENTRY-*: pilot single Markdown under docs/telegram-pilot/work/.
      Other jobs: existing marker-target prompt.
    #>
    param(
        [hashtable]$Task,
        [string]$JobText,
        [string[]]$AllowPaths,
        [string]$RepoRoot = ''
    )
    $JobText = Remove-CursorAdapterIntakeModelFromJobText $JobText
    $jobId = [string]$Task['job_id']
    if ($JobText -match '(?m)^type:\s*external_workspace_poc\s*$') {
        if (-not (Get-Command Read-ExternalWorkspaceRegistration -ErrorAction SilentlyContinue)) {
            $extCommon = Join-Path $PSScriptRoot '..\..\ExternalWorkspaceCommon.ps1'
            if (Test-Path -LiteralPath $extCommon) { . $extCommon }
        }
        $regPrompt = $null
        if (Get-Command Read-ExternalWorkspaceRegistration -ErrorAction SilentlyContinue) {
            $regPrompt = Read-ExternalWorkspaceRegistration -RepoRoot $RepoRoot -PaperText $JobText
        }
        if ($null -eq $regPrompt -or -not [bool]$regPrompt.Ok) {
            $why = 'EXTERNAL_WORKSPACE_NOT_REGISTERED'
            if ($null -ne $regPrompt -and -not [string]::IsNullOrWhiteSpace([string]$regPrompt.Reason)) { $why = [string]$regPrompt.Reason }
            return [pscustomobject]@{
                Ok = $false; Reason = $why; Prompt = ''; Mode = 'external_workspace_poc'; MarkerTarget = ''; ShortHint = ''
            }
        }
        $reportAbs = ''
        if ($Task.ContainsKey('external_report_abs')) { $reportAbs = [string]$Task['external_report_abs'] }
        $reportRel = ''
        if ($AllowPaths.Count -gt 0) { $reportRel = [string]$AllowPaths[0] }
        $extAllow = @()
        if ($Task.ContainsKey('external_allow_paths')) { $extAllow = @($Task['external_allow_paths']) }
        $prompt = New-ExternalWorkspaceAgentPrompt -Registration $regPrompt -ReportAbsolute $reportAbs `
            -ReportRel $reportRel -ExternalAllow $extAllow -PaperText $JobText
        return [pscustomobject]@{
            Ok = $true; Reason = ''; Prompt = $prompt; Mode = 'external_workspace_poc'
            MarkerTarget = ''; ShortHint = $reportRel
        }
    }
    $tdevBind = Get-AgentAdapterTelegramDevEntryBinding -JobId $jobId
    if ($tdevBind.IsReserved) {
        $tdevScope = Test-AgentAdapterTelegramDevEntryAllowScope -JobId $jobId -AllowPaths $AllowPaths
        if (-not $tdevScope.Ok) {
            return [pscustomobject]@{
                Ok           = $false
                Reason       = [string]$tdevScope.Reason
                Prompt       = ''
                Mode         = $script:AgentAdapterTelegramDevEntryPromptMode
                MarkerTarget = ''
                ShortHint    = ''
            }
        }
        $prompt = New-CursorAdapterMobileFirstDocsTaskPrompt -Task $Task -JobText $JobText `
            -AllowPaths $AllowPaths -ExpectedAllowRel ([string]$tdevScope.ExpectedAllowRel)
        return [pscustomobject]@{
            Ok           = $true
            Reason       = ''
            Prompt       = $prompt
            Mode         = $script:AgentAdapterTelegramDevEntryPromptMode
            MarkerTarget = ''
            ShortHint    = [string]$tdevScope.ExpectedAllowRel
        }
    }
    $docsBind = Get-AgentAdapterMobileFirstDocsBinding -JobId $jobId
    if ($docsBind.IsReserved) {
        $docsScope = Test-AgentAdapterMobileFirstDocsAllowScope -JobId $jobId -AllowPaths $AllowPaths `
            -RepoRoot $RepoRoot -RequireAbsentTarget
        if (-not $docsScope.Ok) {
            return [pscustomobject]@{
                Ok           = $false
                Reason       = [string]$docsScope.Reason
                Prompt       = ''
                Mode         = $script:CursorAdapterMobileFirstDocsPromptMode
                MarkerTarget = ''
                ShortHint    = ''
            }
        }
        $prompt = New-CursorAdapterMobileFirstDocsTaskPrompt -Task $Task -JobText $JobText `
            -AllowPaths $AllowPaths -ExpectedAllowRel ([string]$docsBind.ExpectedAllowRel)
        return [pscustomobject]@{
            Ok           = $true
            Reason       = ''
            Prompt       = $prompt
            Mode         = $script:CursorAdapterMobileFirstDocsPromptMode
            MarkerTarget = ''
            ShortHint    = [string]$docsBind.ExpectedAllowRel
        }
    }
    if ($jobId -eq $script:CursorAdapterMobileFirstE2E011JobId) {
        $chk = Test-CursorAdapterMobileFirstE2E011AllowScope -AllowPaths $AllowPaths
        if (-not $chk.Ok) {
            return [pscustomobject]@{
                Ok           = $false
                Reason       = [string]$chk.Reason
                Prompt       = ''
                Mode         = $script:CursorAdapterMobileFirstE2E011PromptMode
                MarkerTarget = ''
                ShortHint    = ''
            }
        }
        $prompt = New-CursorAdapterMobileFirstE2E011TaskPrompt -Task $Task -JobText $JobText -AllowPaths $AllowPaths
        $pathsHint = ($script:CursorAdapterMobileFirstE2E011AllowPaths -join ',')
        return [pscustomobject]@{
            Ok           = $true
            Reason       = ''
            Prompt       = $prompt
            Mode         = $script:CursorAdapterMobileFirstE2E011PromptMode
            MarkerTarget = ''
            ShortHint    = $pathsHint
        }
    }
    if ($jobId -eq $script:CursorAdapterMobileFirstE2E012JobId) {
        $chk = Test-CursorAdapterMobileFirstE2E012AllowScope -AllowPaths $AllowPaths
        if (-not $chk.Ok) {
            return [pscustomobject]@{
                Ok           = $false
                Reason       = [string]$chk.Reason
                Prompt       = ''
                Mode         = $script:CursorAdapterMobileFirstE2E012PromptMode
                MarkerTarget = ''
                ShortHint    = ''
            }
        }
        $prompt = New-CursorAdapterMobileFirstE2E012TaskPrompt -Task $Task -JobText $JobText -AllowPaths $AllowPaths
        $pathsHint = ($script:CursorAdapterMobileFirstE2E012AllowPaths -join ',')
        return [pscustomobject]@{
            Ok           = $true
            Reason       = ''
            Prompt       = $prompt
            Mode         = $script:CursorAdapterMobileFirstE2E012PromptMode
            MarkerTarget = ''
            ShortHint    = $pathsHint
        }
    }

    $markerTarget = Resolve-CursorAdapterMarkerTargetPath -RepoRoot $RepoRoot -AllowPaths $AllowPaths
    if ([string]::IsNullOrWhiteSpace($markerTarget)) {
        return [pscustomobject]@{
            Ok           = $false
            Reason       = 'MARKER_TARGET_UNRESOLVABLE_IN_ALLOW'
            Prompt       = ''
            Mode         = 'marker_only'
            MarkerTarget = ''
            ShortHint    = ''
        }
    }
    $prompt = New-CursorAdapterMarkerTaskPrompt -Task $Task -JobText $JobText -AllowPaths $AllowPaths `
        -RepoRoot $RepoRoot -MarkerTarget $markerTarget
    return [pscustomobject]@{
        Ok           = $true
        Reason       = ''
        Prompt       = $prompt
        Mode         = 'marker_only'
        MarkerTarget = $markerTarget
        ShortHint    = $markerTarget
    }
}

function New-CursorAdapterMarkerTaskPrompt {
    param(
        [hashtable]$Task,
        [string]$JobText,
        [string[]]$AllowPaths,
        [string]$RepoRoot = '',
        [string]$MarkerTarget = ''
    )
    $jobId = [string]$Task['job_id']
    $attempt = [string]$Task['attempt_id']
    $allow = ($AllowPaths | ForEach-Object { "- $_" }) -join "`n"
    $primary = Get-CursorAdapterNormalizedAllowRel $MarkerTarget
    if ([string]::IsNullOrWhiteSpace($primary)) {
        $primary = Resolve-CursorAdapterMarkerTargetPath -RepoRoot $RepoRoot -AllowPaths $AllowPaths
    }
    if ([string]::IsNullOrWhiteSpace($primary)) {
        # Fail-closed prompt: never instruct create/update of a directory root or out-of-allow path.
        $primary = 'UNRESOLVABLE_IN_ALLOW_MARKER_TARGET'
    }
    $safety = @"
You are a Pipeline Cursor vendor adapter worker (non-UI print mode).
Hard rules:
- Target file ONLY: $primary
- If that file already exists and already contains job_id=$jobId, adapter=cursor, non_ui_worker=true (or non-UI worker), headless_control_plane=true when this Job requires it, and no runtime effect: do NOT rewrite it; leave it unchanged and treat as noop.
- Otherwise create/update ONLY that file with: job_id=$jobId, adapter=cursor, non_ui_worker=true, headless_control_plane=true (if Job is headless continuation), and no runtime effect. Do NOT edit any other path.
- Do NOT create or update a directory path; the target above is always an explicit file under allow_paths.
- Do NOT commit, push, amend, rebase, force-push, or finalize.
- Do NOT change Telegram approval, Task Scheduler, Host, Pipeline trust/allowlists, or CLI permission settings.
- Do NOT run shell/terminal tools. File read/write tools only.
- Do NOT ask for interactive UI approval; complete or fail closed.
- Include in your final message a JSON object with keys:
  status (SUCCEEDED|FAILED|BLOCKED), outcome_kind (completed_edit|noop|failed|blocked_human_prerequisite),
  summary (short), changed_paths (array; empty for noop), evidence_refs (array).
Job binding: job_id=$jobId attempt_id=$attempt adapter=cursor transport=cli_print_v1
Allow paths:
$allow
Canonical Job excerpt follows (context only; obey allow_paths above):
"@
    $excerpt = if ([string]::IsNullOrWhiteSpace($JobText)) { '' } else {
        if ($JobText.Length -gt 6000) { $JobText.Substring(0, 6000) } else { $JobText }
    }
    return ($safety + "`n`n" + $excerpt)
}

function New-CursorAdapterTaskPrompt {
    param(
        [hashtable]$Task,
        [string]$JobText,
        [string[]]$AllowPaths,
        [string]$RepoRoot = '',
        [string]$MarkerTarget = ''
    )
    $jobId = [string]$Task['job_id']
    $tdevBind = Get-AgentAdapterTelegramDevEntryBinding -JobId $jobId
    if ($tdevBind.IsReserved) {
        $tdevScope = Test-AgentAdapterTelegramDevEntryAllowScope -JobId $jobId -AllowPaths $AllowPaths
        if (-not $tdevScope.Ok) {
            throw ('TELEGRAM_DEV_ENTRY_PROMPT_SCOPE:' + [string]$tdevScope.Reason)
        }
        return (New-CursorAdapterMobileFirstDocsTaskPrompt -Task $Task -JobText $JobText `
                -AllowPaths $AllowPaths -ExpectedAllowRel ([string]$tdevScope.ExpectedAllowRel))
    }
    $docsBind = Get-AgentAdapterMobileFirstDocsBinding -JobId $jobId
    if ($docsBind.IsReserved) {
        return (New-CursorAdapterMobileFirstDocsTaskPrompt -Task $Task -JobText $JobText `
                -AllowPaths $AllowPaths -ExpectedAllowRel ([string]$docsBind.ExpectedAllowRel))
    }
    if ($jobId -eq $script:CursorAdapterMobileFirstE2E011JobId) {
        return (New-CursorAdapterMobileFirstE2E011TaskPrompt -Task $Task -JobText $JobText -AllowPaths $AllowPaths)
    }
    if ($jobId -eq $script:CursorAdapterMobileFirstE2E012JobId) {
        return (New-CursorAdapterMobileFirstE2E012TaskPrompt -Task $Task -JobText $JobText -AllowPaths $AllowPaths)
    }
    return (New-CursorAdapterMarkerTaskPrompt -Task $Task -JobText $JobText -AllowPaths $AllowPaths `
            -RepoRoot $RepoRoot -MarkerTarget $MarkerTarget)
}

function ConvertFrom-CursorAdapterVendorOutput {
    param(
        [string]$Raw,
        [string]$Stderr = '',
        [string[]]$AllowPaths = @(),
        [string]$RepoRoot = '',
        [hashtable]$PreFileStamp = $null
    )
    # Auth failures: stderr / structured error only — never scan tool read bodies
    # (docs often contain the phrase "not authenticated").
    $stderrText = [string]$Stderr
    if ($stderrText -match '(?i)(^|\n|\s)Not logged in(\s|$)|authentication required|not authenticated') {
        return [pscustomobject]@{
            Ok = $false
            Reason = 'AGENT_AUTH_REQUIRED'
            Result = $null
            Detail = ('matched=auth_phrase_stderr; excerpt=' + $stderrText.Substring(0, [Math]::Min(800, $stderrText.Length)))
        }
    }

    if ($stderrText.Contains('Cannot use this model')) {
        $first = (($stderrText -split '\r?\n', 2)[0]).Trim()
        if ($first.Length -gt 400) { $first = $first.Substring(0, 400) }
        return [pscustomobject]@{
            Ok = $false
            Reason = 'MODEL_UNAVAILABLE'
            Result = $null
            Detail = $first
        }
    }

    if ([string]::IsNullOrWhiteSpace($Raw)) {
        return [pscustomobject]@{ Ok = $false; Reason = 'EMPTY_VENDOR_OUTPUT'; Result = $null; Detail = '' }
    }
    if ([System.Text.Encoding]::UTF8.GetByteCount($Raw) -gt $script:CursorAdapterMaxOutputBytes) {
        return [pscustomobject]@{ Ok = $false; Reason = 'VENDOR_OUTPUT_TOO_LARGE'; Result = $null; Detail = '' }
    }

    $changed = New-Object System.Collections.Generic.List[string]
    $externalChanged = New-Object System.Collections.Generic.List[string]
    $assistantText = ''
    $sawShellTool = $false
    $officialSuccess = $false
    $permProtocolHit = $null
    $authStructuredHit = $null

    # NDJSON (stream-json) or single JSON object — permission/shell/auth only via structured event fields.
    $lines = @($Raw -split "`n" | ForEach-Object { $_.Trim() } | Where-Object { $_ })
    foreach ($line in $lines) {
        $obj = $null
        try { $obj = $line | ConvertFrom-Json -ErrorAction Stop } catch { continue }
        if ($null -eq $obj) { continue }

        $method = ''
        if ($null -ne $obj.PSObject.Properties['method']) { $method = [string]$obj.method }
        if ($method -eq 'session/request_permission') {
            $permProtocolHit = 'method=session/request_permission'
        }

        $type = ''
        if ($null -ne $obj.PSObject.Properties['type']) { $type = [string]$obj.type }

        # Top-level error / result failure with auth wording (not nested file content)
        if ($type -eq 'result') {
            $subtype = ''
            if ($null -ne $obj.PSObject.Properties['subtype']) { $subtype = [string]$obj.subtype }
            $isErr = $false
            if ($null -ne $obj.PSObject.Properties['is_error']) { $isErr = [bool]$obj.is_error }
            if (($subtype -eq 'error' -or $isErr) -and $null -ne $obj.PSObject.Properties['result']) {
                $errText = [string]$obj.result
                if ($errText -match '(?i)Not logged in|authentication required|not authenticated') {
                    $authStructuredHit = 'result_error_auth'
                    break
                }
            }
        }
        if ($type -eq 'error' -or $type -eq 'system') {
            $sysText = ($obj | ConvertTo-Json -Compress -Depth 4)
            # Only shallow system/error objects — depth 4 avoids embedding huge read bodies
            if ($type -eq 'error' -and $sysText -match '(?i)Not logged in|authentication required|not authenticated') {
                $authStructuredHit = 'error_event_auth'
                break
            }
        }

        if ($type -eq 'tool_call') {
            $tc = $null
            if ($null -ne $obj.PSObject.Properties['tool_call']) { $tc = $obj.tool_call }
            if ($null -ne $tc) {
                # Property presence only — never scan nested read/grep file bodies for these tokens.
                if ($null -ne $tc.PSObject.Properties['shellToolCall']) {
                    $sawShellTool = $true
                }
                if ($null -ne $tc.PSObject.Properties['writeToolCall']) {
                    $p = ''
                    if ($null -ne $tc.writeToolCall.args -and $null -ne $tc.writeToolCall.args.PSObject.Properties['path']) {
                        $p = [string]$tc.writeToolCall.args.path
                    }
                    if (-not [string]::IsNullOrWhiteSpace($p)) {
                        $rel = $p -replace '\\', '/'
                        if ($RepoRoot) {
                            $rootN = ($RepoRoot -replace '\\', '/').TrimEnd('/')
                            if ($rel.StartsWith($rootN + '/', [System.StringComparison]::OrdinalIgnoreCase)) {
                                $rel = $rel.Substring($rootN.Length + 1)
                            }
                        }
                        if (-not $changed.Contains($rel)) { [void]$changed.Add($rel) }
                    }
                }
            }
        }
        elseif ($type -eq 'result') {
            $subtype = ''
            if ($null -ne $obj.PSObject.Properties['subtype']) { $subtype = [string]$obj.subtype }
            $isErr = $false
            if ($null -ne $obj.PSObject.Properties['is_error']) { $isErr = [bool]$obj.is_error }
            if ($subtype -eq 'success' -and -not $isErr) {
                $officialSuccess = $true
                if ($null -ne $obj.PSObject.Properties['result']) { $assistantText = [string]$obj.result }
            }
        }
        elseif ($type -eq 'assistant') {
            if ($null -ne $obj.PSObject.Properties['message'] -and $null -ne $obj.message -and
                $null -ne $obj.message.PSObject.Properties['content']) {
                foreach ($c in @($obj.message.content)) {
                    $ctype = ''
                    if ($null -ne $c.PSObject.Properties['type']) { $ctype = [string]$c.type }
                    if ($ctype -eq 'text' -and $null -ne $c.PSObject.Properties['text']) {
                        $assistantText += [string]$c.text
                    }
                }
            }
        }
    }

    # Single-object json format (non-NDJSON)
    if (-not $officialSuccess -and $lines.Count -eq 1) {
        try {
            $one = $Raw.Trim() | ConvertFrom-Json -ErrorAction Stop
            $oneType = ''
            if ($null -ne $one.PSObject.Properties['type']) { $oneType = [string]$one.type }
            $oneSub = ''
            if ($null -ne $one.PSObject.Properties['subtype']) { $oneSub = [string]$one.subtype }
            if ($oneType -eq 'result' -and $oneSub -eq 'success') {
                $officialSuccess = $true
                if ($null -ne $one.PSObject.Properties['result']) { $assistantText = [string]$one.result }
            }
            elseif ($null -ne $one.PSObject.Properties['status']) {
                $status = [string]$one.status
                if ($status -in @('SUCCEEDED', 'FAILED', 'BLOCKED', 'CANCELLED', 'TIMED_OUT')) {
                    $kind = 'completed_edit'
                    if ($null -ne $one.PSObject.Properties['outcome_kind']) { $kind = [string]$one.outcome_kind }
                    $cp = @()
                    if ($null -ne $one.PSObject.Properties['changed_paths'] -and $null -ne $one.changed_paths) {
                        $cp = @($one.changed_paths | ForEach-Object { [string]$_ })
                    }
                    $sum = ''
                    if ($null -ne $one.PSObject.Properties['summary']) { $sum = [string]$one.summary }
                    $ev = @()
                    if ($null -ne $one.PSObject.Properties['evidence_refs'] -and $null -ne $one.evidence_refs) {
                        $ev = @($one.evidence_refs)
                    }
                    $extCp = @()
                    if ($null -ne $one.PSObject.Properties['external_changed_paths'] -and $null -ne $one.external_changed_paths) {
                        $extCp = @($one.external_changed_paths | ForEach-Object { [string]$_ })
                    }
                    return [pscustomobject]@{
                        Ok = $true; Reason = ''; Detail = ''
                        Result = @{
                            status = $status
                            outcome = @{ kind = $kind }
                            summary = $sum
                            changed_paths = $cp
                            external_changed_paths = $extCp
                            evidence_refs = $ev
                            typed_operation_requests = @()
                            diagnostics = @{ adapter = $script:CursorAdapterId; transport = $script:CursorAdapterTransport; normalize = 'contract_json' }
                            selected_adapter_id = $script:CursorAdapterId
                        }
                    }
                }
            }
        }
        catch { }
    }

    if ($authStructuredHit) {
        return [pscustomobject]@{
            Ok = $false
            Reason = 'AGENT_AUTH_REQUIRED'
            Result = $null
            Detail = ('matched=' + $authStructuredHit)
        }
    }

    if ($permProtocolHit) {
        return [pscustomobject]@{
            Ok = $false
            Reason = 'INTERACTIVE_OR_PERMISSION_PROMPT'
            Result = $null
            Detail = ('matched=' + $permProtocolHit)
        }
    }

    if ($sawShellTool) {
        return [pscustomobject]@{
            Ok = $false
            Reason = 'SHELL_TOOL_REQUESTED'
            Result = $null
            Detail = 'Vendor stream requested a shell tool; docs-only smoke must not auto-approve.'
        }
    }

    # Observe allow_paths filesystem changes as evidence (repo-relative)
    if ($RepoRoot -and $AllowPaths.Count -gt 0) {
        foreach ($ap in $AllowPaths) {
            $full = Join-Path $RepoRoot ($ap -replace '/', '\')
            if (Test-Path -LiteralPath $full) {
                $item = Get-Item -LiteralPath $full
                $prev = $null
                if ($null -ne $PreFileStamp -and $PreFileStamp.ContainsKey($ap)) { $prev = $PreFileStamp[$ap] }
                $cur = Get-CursorAdapterFsStamp -Item $item
                if ($null -eq $prev -or $prev -ne $cur) {
                    $rel = ($ap -replace '\\', '/')
                    if (-not $changed.Contains($rel)) { [void]$changed.Add($rel) }
                }
            }
        }
    }

    # Try extract contract JSON from assistant text
    $embedded = $null
    if ($assistantText -match '(?s)\{[^{}]*"status"\s*:\s*"(SUCCEEDED|FAILED|BLOCKED)"[^{}]*\}') {
        try { $embedded = $Matches[0] | ConvertFrom-Json -ErrorAction Stop } catch { }
    }

    if (-not $officialSuccess -and $null -eq $embedded -and $changed.Count -lt 1) {
        return [pscustomobject]@{ Ok = $false; Reason = 'MALFORMED_VENDOR_OUTPUT'; Result = $null; Detail = '' }
    }

    $status = 'SUCCEEDED'
    $kind = 'completed_edit'
    $summary = 'cursor_cli_v1 print-mode task completed'
    if ($null -ne $embedded) {
        if ($null -ne $embedded.PSObject.Properties['status'] -and [string]$embedded.status) { $status = [string]$embedded.status }
        if ($null -ne $embedded.PSObject.Properties['outcome_kind'] -and [string]$embedded.outcome_kind) { $kind = [string]$embedded.outcome_kind }
        if ($null -ne $embedded.PSObject.Properties['summary'] -and [string]$embedded.summary) { $summary = [string]$embedded.summary }
        if ($null -ne $embedded.PSObject.Properties['changed_paths'] -and $null -ne $embedded.changed_paths) {
            foreach ($p in @($embedded.changed_paths)) {
                $rel = ([string]$p) -replace '\\', '/'
                if (-not [string]::IsNullOrWhiteSpace($rel) -and -not $changed.Contains($rel)) { [void]$changed.Add($rel) }
            }
        }
        if ($null -ne $embedded.PSObject.Properties['external_changed_paths'] -and $null -ne $embedded.external_changed_paths) {
            foreach ($p in @($embedded.external_changed_paths)) {
                $rel = ([string]$p) -replace '\\', '/'
                if (-not [string]::IsNullOrWhiteSpace($rel) -and -not $externalChanged.Contains($rel)) { [void]$externalChanged.Add($rel) }
            }
        }
    }
    elseif ($changed.Count -lt 1) {
        $kind = 'noop'
        $summary = 'cursor_cli_v1 completed without observed scoped file change'
    }

    if ($status -notin @('SUCCEEDED', 'FAILED', 'BLOCKED', 'CANCELLED', 'TIMED_OUT')) {
        return [pscustomobject]@{ Ok = $false; Reason = 'BAD_VENDOR_STATUS'; Result = $null; Detail = '' }
    }

    return [pscustomobject]@{
        Ok = $true
        Reason = ''
        Detail = ''
        Result = @{
            status = $status
            outcome = @{ kind = $kind }
            summary = $summary
            changed_paths = @($changed.ToArray())
            external_changed_paths = @($externalChanged.ToArray())
            evidence_refs = @()
            typed_operation_requests = @()
            diagnostics = @{
                adapter = $script:CursorAdapterId
                transport = $script:CursorAdapterTransport
                normalize = 'cursor_result_plus_scope_observe'
                duration_hint = $true
            }
            selected_adapter_id = $script:CursorAdapterId
        }
    }
}

function Invoke-CursorAgentAdapterTask {
    param(
        [hashtable]$Task,
        [string]$RepoRoot,
        [switch]$AllowLiveLaunch
    )
    $inj = Test-CursorAdapterForbiddenInjection -Node $Task
    if (-not $inj.Ok) {
        return @{
            status = 'FAILED'
            outcome = @{ kind = 'failed' }
            summary = $inj.Reason
            changed_paths = @()
            evidence_refs = @()
            typed_operation_requests = @()
            diagnostics = @{ path = $inj.Path; adapter = $script:CursorAdapterId }
            selected_adapter_id = $script:CursorAdapterId
        }
    }
    $launchModelChk = Get-CursorAdapterTaskIntakeModel -Task $Task
    if (-not $launchModelChk.Ok) {
        return @{
            status = 'FAILED'
            outcome = @{ kind = 'failed' }
            summary = 'MODEL_NOT_ALLOWED'
            changed_paths = @()
            evidence_refs = @()
            typed_operation_requests = @()
            diagnostics = @{ adapter = $script:CursorAdapterId }
            selected_adapter_id = $script:CursorAdapterId
        }
    }
    $launchModel = [string]$launchModelChk.Model

    $allow = @()
    if ($Task.ContainsKey('edit_scope') -and $Task['edit_scope'] -is [hashtable]) {
        $allow = @($Task['edit_scope']['allow_paths'] | ForEach-Object { [string]$_ })
    }

    # Reserved DOCS / E2E-011 / E2E-012 exact allow_paths gate before discovery/launch (offline-rejectable; no CLI).
    $docsBindInvoke = Get-AgentAdapterMobileFirstDocsBinding -JobId ([string]$Task['job_id'])
    if ($docsBindInvoke.IsReserved) {
        $scopeDocs = Test-AgentAdapterMobileFirstDocsAllowScope -JobId ([string]$Task['job_id']) `
            -AllowPaths $allow -RepoRoot $RepoRoot -RequireAbsentTarget
        if (-not $scopeDocs.Ok) {
            return @{
                status = 'FAILED'
                outcome = @{ kind = 'failed' }
                summary = [string]$scopeDocs.Reason
                changed_paths = @(); evidence_refs = @(); typed_operation_requests = @()
                diagnostics = @{ adapter = $script:CursorAdapterId; reason = [string]$scopeDocs.Reason }
                selected_adapter_id = $script:CursorAdapterId
            }
        }
    }
    if ([string]$Task['job_id'] -eq $script:CursorAdapterMobileFirstE2E011JobId) {
        $scope011 = Test-CursorAdapterMobileFirstE2E011AllowScope -AllowPaths $allow
        if (-not $scope011.Ok) {
            return @{
                status = 'FAILED'
                outcome = @{ kind = 'failed' }
                summary = [string]$scope011.Reason
                changed_paths = @(); evidence_refs = @(); typed_operation_requests = @()
                diagnostics = @{ adapter = $script:CursorAdapterId; reason = [string]$scope011.Reason }
                selected_adapter_id = $script:CursorAdapterId
            }
        }
    }
    if ([string]$Task['job_id'] -eq $script:CursorAdapterMobileFirstE2E012JobId) {
        $scope012 = Test-CursorAdapterMobileFirstE2E012AllowScope -AllowPaths $allow
        if (-not $scope012.Ok) {
            return @{
                status = 'FAILED'
                outcome = @{ kind = 'failed' }
                summary = [string]$scope012.Reason
                changed_paths = @(); evidence_refs = @(); typed_operation_requests = @()
                diagnostics = @{ adapter = $script:CursorAdapterId; reason = [string]$scope012.Reason }
                selected_adapter_id = $script:CursorAdapterId
            }
        }
    }

    $disc = Get-CursorAdapterDiscovery
    if ([string]$disc['discovery'] -eq 'UNAVAILABLE') {
        return @{
            status = 'BLOCKED'
            outcome = @{ kind = 'blocked_human_prerequisite' }
            summary = 'Cursor Agent CLI not installed'
            changed_paths = @(); evidence_refs = @(); typed_operation_requests = @()
            diagnostics = @{ adapter = $script:CursorAdapterId; discovery = 'UNAVAILABLE'; reason = [string]$disc['reason']; prerequisite = [string]$disc['prerequisite'] }
            selected_adapter_id = $script:CursorAdapterId
        }
    }
    if ([string]$disc['discovery'] -eq 'AUTH_REQUIRED') {
        return @{
            status = 'BLOCKED'
            outcome = @{ kind = 'blocked_human_prerequisite' }
            summary = 'Cursor Agent CLI auth required'
            changed_paths = @(); evidence_refs = @(); typed_operation_requests = @()
            diagnostics = @{ adapter = $script:CursorAdapterId; discovery = 'AUTH_REQUIRED'; reason = [string]$disc['reason']; prerequisite = [string]$disc['prerequisite'] }
            selected_adapter_id = $script:CursorAdapterId
        }
    }

    # Live launch when discovery AVAILABLE (Phase C). Still no permission bypass flags beyond documented --force for print-mode file apply.
    if (-not $AllowLiveLaunch) {
        return @{
            status = 'BLOCKED'
            outcome = @{ kind = 'blocked_human_prerequisite' }
            summary = 'Live Cursor launch not enabled by Core'
            changed_paths = @(); evidence_refs = @(); typed_operation_requests = @()
            diagnostics = @{ adapter = $script:CursorAdapterId; discovery = [string]$disc['discovery']; live_launch = $false }
            selected_adapter_id = $script:CursorAdapterId
        }
    }

    $loc = Resolve-CursorAgentExecutable
    $jobPath = Join-Path $RepoRoot (('jobs\inbox\' + [string]$Task['job_id'] + '.md'))
    $jobText = ''
    if (Test-Path -LiteralPath $jobPath) {
        $jobText = Get-Content -LiteralPath $jobPath -Raw -Encoding UTF8
    }
    $promptBundle = Get-CursorAdapterTaskPromptForLaunch -Task $Task -JobText $jobText `
        -AllowPaths $allow -RepoRoot $RepoRoot
    if (-not $promptBundle.Ok) {
        return @{
            status = 'FAILED'
            outcome = @{ kind = 'failed' }
            summary = [string]$promptBundle.Reason
            changed_paths = @(); evidence_refs = @(); typed_operation_requests = @()
            diagnostics = @{ adapter = $script:CursorAdapterId; reason = [string]$promptBundle.Reason }
            selected_adapter_id = $script:CursorAdapterId
        }
    }
    $prompt = [string]$promptBundle.Prompt
    $markerTarget = [string]$promptBundle.MarkerTarget
    $promptMode = [string]$promptBundle.Mode

    # Stamp allow_paths before launch for observe-after evidence
    $pre = @{}
    foreach ($ap in $allow) {
        $full = Join-Path $RepoRoot ($ap -replace '/', '\')
        if (Test-Path -LiteralPath $full) {
            $item = Get-Item -LiteralPath $full
            $pre[$ap] = Get-CursorAdapterFsStamp -Item $item
        }
        else { $pre[$ap] = '' }
    }

    # Persist full prompt to gitignored file — Windows argv cannot reliably carry multiline/long prompts
    # (cmd/agent.cmd truncates at newline / CreateProcess 8191 limit).
    $promptDir = Join-Path $RepoRoot '.pipeline-local\agent-adapter\prompts'
    if (-not (Test-Path -LiteralPath $promptDir)) {
        New-Item -ItemType Directory -Force -Path $promptDir | Out-Null
    }
    $attemptIdSafe = [string]$Task['attempt_id']
    if ($attemptIdSafe -notmatch '^[A-Za-z0-9._-]{8,128}$') {
        return @{
            status = 'FAILED'
            outcome = @{ kind = 'failed' }
            summary = 'BAD_ATTEMPT_ID_FOR_PROMPT_FILE'
            changed_paths = @(); evidence_refs = @(); typed_operation_requests = @()
            diagnostics = @{ adapter = $script:CursorAdapterId }
            selected_adapter_id = $script:CursorAdapterId
        }
    }
    $promptPath = Join-Path $promptDir ($attemptIdSafe + '.prompt.txt')
    $utf8 = New-Object System.Text.UTF8Encoding $false
    [System.IO.File]::WriteAllText($promptPath, $prompt, $utf8)

    # Short single-line argv prompt: must not contradict full instructions (011/012 = two artifacts, docs = one create, else marker).
    $useForceApply = $true
    if ($promptMode -eq $script:CursorAdapterMobileFirstE2E011PromptMode `
            -or $promptMode -eq $script:CursorAdapterMobileFirstE2E012PromptMode) {
        $shortPrompt = ('Execute Pipeline Cursor vendor adapter task. job_id={0} attempt_id={1} mode={2} targets={3}. ' +
            'Create/update ONLY those two allow_paths files per the full instructions file. ' +
            'Read the exact full instructions from this file and obey them only: {4}. ' +
            'Do not invent a different task. File tools only; no shell; no commit/push/finalize.') -f `
            ([string]$Task['job_id']), $attemptIdSafe, $promptMode, [string]$promptBundle.ShortHint, $promptPath
    }
    elseif ($promptMode -eq $script:CursorAdapterMobileFirstDocsPromptMode) {
        $shortPrompt = ('Execute Pipeline Cursor vendor adapter task. job_id={0} attempt_id={1} mode={2} target={3}. ' +
            'Create ONLY that one new Markdown allow_paths file per the full instructions file. ' +
            'Read the exact full instructions from this file and obey them only: {4}. ' +
            'Do not invent a different task. File tools only; no shell; no commit/push/finalize/publish.') -f `
            ([string]$Task['job_id']), $attemptIdSafe, $promptMode, [string]$promptBundle.ShortHint, $promptPath
    }
    elseif ($promptMode -eq 'external_workspace_poc') {
        $shortPrompt = ('Execute Pipeline Cursor vendor adapter task. job_id={0} attempt_id={1} mode={2} target={3}. ' +
            'Work in the registered external workspace. Write only the external allow paths and the one report. ' +
            'Read the exact full instructions from this file and obey them only: {4}. ' +
            'Do not invent a different task. File tools only; no shell; no commit/push/finalize/publish.') -f `
            ([string]$Task['job_id']), $attemptIdSafe, $promptMode, [string]$promptBundle.ShortHint, $promptPath
    }
    elseif ($promptMode -eq $script:AgentAdapterTelegramDevEntryPromptMode) {
        # Telegram pilot must not inherit UE/docs --force CLI launch.
        $useForceApply = $false
        $shortPrompt = ('Execute Pipeline Cursor vendor adapter task. job_id={0} attempt_id={1} mode={2} target={3}. ' +
            'Create/update ONLY that one Markdown allow_paths file per the full instructions file. ' +
            'Read the exact full instructions from this file and obey them only: {4}. ' +
            'Do not invent a different task. File tools only; no shell; no commit/push/finalize/publish; no --force.') -f `
            ([string]$Task['job_id']), $attemptIdSafe, $promptMode, [string]$promptBundle.ShortHint, $promptPath
    }
    else {
        $shortPrompt = ('Execute Pipeline Cursor vendor adapter task. job_id={0} attempt_id={1} marker_target={2}. ' +
            'Read the exact full instructions from this file and obey them only: {3}. ' +
            'Do not invent a different task. File tools only; no shell; no commit/push/finalize.') -f `
            ([string]$Task['job_id']), $attemptIdSafe, $markerTarget, $promptPath
    }

    # Fixed transport argv — stream-json for tool visibility.
    # --force is documented print-mode file apply for non-Telegram paths only (not shell bypass).
    # DISPATCH-062: --model is inserted only when the sanctioned task field is set.
    $argList = @(Get-CursorAdapterLaunchArguments -UseForceApply $useForceApply -ShortPrompt $shortPrompt -IntakeModel $launchModel)
    $tmpOut = Join-Path $env:TEMP ('cursor-adapter-' + [guid]::NewGuid().ToString('n') + '.out')
    $tmpErr = $tmpOut + '.err'
    $timeoutSec = $script:CursorAdapterDefaultTimeoutSec
    if ($Task.ContainsKey('timeout_sec')) {
        $t = 0
        [void][int]::TryParse([string]$Task['timeout_sec'], [ref]$t)
        if ($t -ge 30 -and $t -le 3600) { $timeoutSec = $t }
    }

    try {
        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = $loc.Path
        # Quote each arg for cmd/ps1 shim
        $quoted = @()
        foreach ($a in $argList) {
            $s = [string]$a
            if ($s -match '[\s"]') { $quoted += ('"' + ($s -replace '"', '\"') + '"') } else { $quoted += $s }
        }
        $psi.Arguments = ($quoted -join ' ')
        $launchDir = $RepoRoot
        if ($promptMode -eq 'external_workspace_poc') {
            if (-not (Get-Command Read-ExternalWorkspaceRegistration -ErrorAction SilentlyContinue)) {
                $extCommonLaunch = Join-Path $PSScriptRoot '..\..\ExternalWorkspaceCommon.ps1'
                if (Test-Path -LiteralPath $extCommonLaunch) { . $extCommonLaunch }
            }
            $regLaunch = Read-ExternalWorkspaceRegistration -RepoRoot $RepoRoot -PaperText $jobText
            if (-not $regLaunch.Ok) {
                return @{
                    status = 'FAILED'; outcome = @{ kind = 'failed' }; summary = [string]$regLaunch.Reason
                    changed_paths = @(); evidence_refs = @(); typed_operation_requests = @()
                    diagnostics = @{ adapter = $script:CursorAdapterId }; selected_adapter_id = $script:CursorAdapterId
                }
            }
            $launchDir = [string]$regLaunch.Root
        }
        $psi.WorkingDirectory = $launchDir
        $psi.UseShellExecute = $false
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError = $true
        $psi.CreateNoWindow = $true
        $proc = New-Object System.Diagnostics.Process
        $proc.StartInfo = $psi
        [void]$proc.Start()
        $stdoutTask = $proc.StandardOutput.ReadToEndAsync()
        $stderrTask = $proc.StandardError.ReadToEndAsync()
        $exited = $proc.WaitForExit($timeoutSec * 1000)
        if (-not $exited) {
            try { $proc.Kill() } catch { }
            return @{
                status = 'TIMED_OUT'
                outcome = @{ kind = 'timed_out' }
                summary = 'CURSOR_CLI_TIMEOUT'
                changed_paths = @(); evidence_refs = @(); typed_operation_requests = @()
                diagnostics = (New-CursorAdapterLaunchDiagnostics -Fields @{ adapter = $script:CursorAdapterId; timeout_sec = $timeoutSec } -LaunchModel $launchModel)
                selected_adapter_id = $script:CursorAdapterId
            }
        }
        $raw = [string]$stdoutTask.Result
        $err = [string]$stderrTask.Result
        [System.IO.File]::WriteAllText($tmpOut, $raw)
        [System.IO.File]::WriteAllText($tmpErr, $err)
        # Persist bounded stream evidence under gitignored spool (no secrets expected; still redact-ish paths only).
        try {
            $evDir = Join-Path $RepoRoot '.pipeline-local\agent-adapter\vendor-streams'
            if (-not (Test-Path -LiteralPath $evDir)) { New-Item -ItemType Directory -Force -Path $evDir | Out-Null }
            $evName = ([string]$Task['attempt_id'] + '.stream.jsonl')
            if ($evName -match '^[A-Za-z0-9._-]{8,128}\.stream\.jsonl$') {
                [System.IO.File]::WriteAllText((Join-Path $evDir $evName), $raw)
                if (-not [string]::IsNullOrWhiteSpace($err)) {
                    [System.IO.File]::WriteAllText((Join-Path $evDir ([string]$Task['attempt_id'] + '.stderr.txt')), $err)
                }
            }
        }
        catch { }

        if ($proc.ExitCode -ne 0) {
            $probe = ConvertFrom-CursorAdapterVendorOutput -Raw $raw -Stderr $err -AllowPaths $allow -RepoRoot $RepoRoot -PreFileStamp $pre
            $classified = New-CursorAdapterVendorFailureResult -Probe $probe -ExitCode $proc.ExitCode -Stderr $err -LaunchModel $launchModel
            if ($null -ne $classified) { return $classified }
            return @{
                status = 'FAILED'
                outcome = @{ kind = 'failed' }
                summary = 'CURSOR_CLI_EXIT_NONZERO'
                changed_paths = @(); evidence_refs = @(); typed_operation_requests = @()
                diagnostics = (New-CursorAdapterLaunchDiagnostics -Fields @{
                    adapter = $script:CursorAdapterId
                    exit_code = $proc.ExitCode
                    stderr_excerpt = ($(if ($err.Length -gt 400) { $err.Substring(0, 400) } else { $err }))
                } -LaunchModel $launchModel)
                selected_adapter_id = $script:CursorAdapterId
            }
        }

        $norm = ConvertFrom-CursorAdapterVendorOutput -Raw $raw -Stderr $err -AllowPaths $allow -RepoRoot $RepoRoot -PreFileStamp $pre
        if (-not $norm.Ok) {
            $st = if ($norm.Reason -in @('INTERACTIVE_OR_PERMISSION_PROMPT', 'SHELL_TOOL_REQUESTED')) { 'BLOCKED' } else { 'FAILED' }
            $kind = if ($st -eq 'BLOCKED') { 'blocked_human_prerequisite' } else { 'failed' }
            return @{
                status = $st
                outcome = @{ kind = $kind }
                summary = $norm.Reason
                changed_paths = @(); evidence_refs = @(); typed_operation_requests = @()
                diagnostics = (New-CursorAdapterLaunchDiagnostics -Fields @{ adapter = $script:CursorAdapterId; detail = [string]$norm.Detail } -LaunchModel $launchModel)
                selected_adapter_id = $script:CursorAdapterId
            }
        }
        if (-not [string]::IsNullOrWhiteSpace($launchModel) -and $norm.Result -is [hashtable]) {
            $diag = $norm.Result['diagnostics']
            if ($diag -is [hashtable]) { $diag['launch_model'] = $launchModel }
        }
        return $norm.Result
    }
    finally {
        Remove-Item -LiteralPath $tmpOut -Force -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath $tmpErr -Force -ErrorAction SilentlyContinue
    }
}
