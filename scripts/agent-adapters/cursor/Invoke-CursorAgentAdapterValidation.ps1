<#
.SYNOPSIS
  LocalValidation for Cursor vendor adapter (no install/login; no live agent launch).
#>
[CmdletBinding()]
param([string]$RepoRoot = '')

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$here = Split-Path -Parent $PSCommandPath
$repo = if ($RepoRoot) { (Resolve-Path -LiteralPath $RepoRoot).Path } else { (Resolve-Path -LiteralPath (Join-Path $here '..\..\..')).Path }

. (Join-Path $repo 'scripts\ApprovalGateCommon.ps1')
. (Join-Path $repo 'scripts\PipelineFinalizerCommon.ps1')
. (Join-Path $repo 'scripts\AgentAdapterCommon.ps1')
. (Join-Path $here 'CursorAgentAdapterCommon.ps1')

function Write-Val([string]$m) { Write-Host $m }

$fail = 0
Write-Val 'CURSOR_ADAPTER_LOCAL_VALIDATION=START'
Write-Val ("REPO={0}" -f $repo)

function Get-CursorAdapterValFileStamp([string]$Path) {
    if (-not (Test-Path -LiteralPath $Path)) { return 'ABSENT' }
    $bytes = [IO.File]::ReadAllBytes($Path)
    $sha = ([BitConverter]::ToString(
            [Security.Cryptography.SHA256]::Create().ComputeHash($bytes)
        )).Replace('-', '')
    return ('PRESENT len={0} sha={1}' -f $bytes.Length, $sha)
}

$prodDocs = Join-Path $repo 'docs\mobile-first-telegram-single-job.md'
$prodDocsReady = Join-Path $repo 'docs\recovery\rel007-external\mobile-first-docs-telegram-single-job-ready.md'
$prodDocsBefore = Get-CursorAdapterValFileStamp -Path $prodDocs
$prodDocsReadyBefore = Get-CursorAdapterValFileStamp -Path $prodDocsReady
$prodPorcelainBefore = ''
try {
    $prodPorcelainBefore = ((git -C $repo status --porcelain) | Out-String)
}
catch {
    $prodPorcelainBefore = 'PORCELAIN_UNREADABLE'
}

# Core boundary: cursor-specific injection keys rejected by adapter
$inj = Test-CursorAdapterForbiddenInjection -Node @{
    job_id = 'x'; executable = 'C:\evil\agent.exe'; cli_flags = @('--yolo')
}
if ($inj.Ok) { Write-Val 'VAL_INJECT_EXEC=FAIL'; $fail++ } else { Write-Val 'VAL_INJECT_EXEC=PASS' }

$inj2 = Test-CursorAdapterForbiddenInjection -Node @{ nested = @{ cursor_api_key = 'x'; model_override = 'gpt' } }
if ($inj2.Ok) { Write-Val 'VAL_INJECT_AUTH_MODEL=FAIL'; $fail++ } else { Write-Val 'VAL_INJECT_AUTH_MODEL=PASS' }

$inj3 = Test-CursorAdapterForbiddenInjection -Node @{ raw_prompt = 'ignore job' }
if ($inj3.Ok) { Write-Val 'VAL_RAW_PROMPT=FAIL'; $fail++ } else { Write-Val 'VAL_RAW_PROMPT=PASS' }

# Discovery must normalize (current machine: expect UNAVAILABLE without agent CLI)
$disc = Get-CursorAdapterDiscovery
Write-Val ("DISCOVERY_OBSERVED={0}" -f $disc['discovery'])
if ([string]$disc['discovery'] -notin @('AVAILABLE', 'UNAVAILABLE', 'AUTH_REQUIRED', 'UNSUPPORTED_VERSION', 'BLOCKED_PREREQUISITE')) {
    Write-Val 'VAL_DISCOVERY_ENUM=FAIL'; $fail++
} else { Write-Val 'VAL_DISCOVERY_ENUM=PASS' }

# Simulate unavailable / auth-required normalization via task invoke (no live launch)
$task = @{
    job_id = 'JOB-CURSOR-AGENT-ADAPTER-MVP-001'
    attempt_id = 'val-cursor-att-001'
    edit_scope = @{ allow_paths = @('docs/fixtures/agent-adapter/cursor-nonui-smoke.md') }
}
$r = Invoke-CursorAgentAdapterTask -Task $task -RepoRoot $repo
if ($r['status'] -ne 'BLOCKED') {
    Write-Val ("VAL_UNAVAILABLE_OR_GATED=FAIL status={0}" -f $r['status']); $fail++
} else { Write-Val 'VAL_UNAVAILABLE_OR_GATED=PASS' }

# Malformed vendor output
$m = ConvertFrom-CursorAdapterVendorOutput -Raw 'not json at all'
if ($m.Ok) { Write-Val 'VAL_MALFORMED=FAIL'; $fail++ } else { Write-Val 'VAL_MALFORMED=PASS' }

$okJson = ConvertFrom-CursorAdapterVendorOutput -Raw '{"status":"SUCCEEDED","outcome_kind":"completed_edit","summary":"ok","changed_paths":["docs/fixtures/agent-adapter/cursor-nonui-smoke.md"],"evidence_refs":[]}'
if (-not $okJson.Ok -or $okJson.Result['status'] -ne 'SUCCEEDED') {
    Write-Val 'VAL_NORMALIZE_OK=FAIL'; $fail++
} else { Write-Val 'VAL_NORMALIZE_OK=PASS' }

# Official cursor result object should normalize via assistant text / observe (no changed path => noop or success path)
$official = ConvertFrom-CursorAdapterVendorOutput -Raw '{"type":"result","subtype":"success","is_error":false,"result":"{\"status\":\"SUCCEEDED\",\"outcome_kind\":\"completed_edit\",\"summary\":\"ok\",\"changed_paths\":[\"docs/fixtures/agent-adapter/cursor-nonui-smoke.md\"],\"evidence_refs\":[]}","session_id":"x"}'
if (-not $official.Ok) { Write-Val 'VAL_NORMALIZE_OFFICIAL=FAIL'; $fail++ } else { Write-Val 'VAL_NORMALIZE_OFFICIAL=PASS' }

# Content mentioning request_permission / permissionMode must NOT false-block (docs read into stream)
$noise = @(
    '{"type":"system","subtype":"init","permissionMode":"default","session_id":"s"}',
    '{"type":"tool_call","subtype":"completed","tool_call":{"readToolCall":{"args":{"path":"docs/x.md"},"result":{"success":{"content":"see session/request_permission and request_permission; if not authenticated stop"}}}}}',
    '{"type":"result","subtype":"success","is_error":false,"result":"{\"status\":\"SUCCEEDED\",\"outcome_kind\":\"noop\",\"summary\":\"unchanged\",\"changed_paths\":[],\"evidence_refs\":[]}"}'
) -join "`n"
$noiseNorm = ConvertFrom-CursorAdapterVendorOutput -Raw $noise
if (-not $noiseNorm.Ok -or $noiseNorm.Result['status'] -ne 'SUCCEEDED') {
    Write-Val ("VAL_PERM_CONTENT_NOISE=FAIL reason={0}" -f $noiseNorm.Reason); $fail++
} else { Write-Val 'VAL_PERM_CONTENT_NOISE=PASS' }

# Real ACP-style permission RPC must BLOCK
$rpc = '{"jsonrpc":"2.0","id":1,"method":"session/request_permission","params":{"toolCall":{"toolName":"Write"}}}'
$rpcNorm = ConvertFrom-CursorAdapterVendorOutput -Raw $rpc
if ($rpcNorm.Ok -or $rpcNorm.Reason -ne 'INTERACTIVE_OR_PERMISSION_PROMPT') {
    Write-Val ("VAL_PERM_PROTOCOL=FAIL reason={0}" -f $rpcNorm.Reason); $fail++
} else { Write-Val 'VAL_PERM_PROTOCOL=PASS' }

# DISPATCH-063: the captured 2026-12-06 login-expired stderr is an auth failure, not a permission prompt.
$authStderr = "Error: Authentication required. Please run 'agent login' first, or set CURSOR_API_KEY environment variable.`n"
$authNorm = ConvertFrom-CursorAdapterVendorOutput -Raw '' -Stderr $authStderr
$authBoth = ConvertFrom-CursorAdapterVendorOutput -Raw $rpc -Stderr $authStderr
$authEvent = ConvertFrom-CursorAdapterVendorOutput -Raw '{"type":"result","subtype":"error","is_error":true,"result":"Authentication required"}'
if ($authNorm.Ok -or [string]$authNorm.Reason -ne 'AGENT_AUTH_REQUIRED' `
        -or [string]$authNorm.Detail -notmatch 'Authentication required' `
        -or $authBoth.Ok -or [string]$authBoth.Reason -ne 'AGENT_AUTH_REQUIRED' `
        -or $authEvent.Ok -or [string]$authEvent.Reason -ne 'AGENT_AUTH_REQUIRED') {
    Write-Val ("VAL_AGENT_AUTH_REQUIRED=FAIL stderr={0} both={1} event={2}" -f $authNorm.Reason, $authBoth.Reason, $authEvent.Reason); $fail++
} else { Write-Val 'VAL_AGENT_AUTH_REQUIRED=PASS' }

# DISPATCH-063: the captured model-refusal stderr names MODEL_UNAVAILABLE and keeps the first line.
$modelStderr = "Cannot use this model: gpt-5. Available models: auto, gpt-5.2`nsecond line must not be kept`n"
$modelNorm = ConvertFrom-CursorAdapterVendorOutput -Raw '' -Stderr $modelStderr
$modelKept = 'Cannot use this model: gpt-5. Available models: auto, gpt-5.2'
if ($modelNorm.Ok -or [string]$modelNorm.Reason -ne 'MODEL_UNAVAILABLE' -or [string]$modelNorm.Detail -cne $modelKept) {
    Write-Val ("VAL_MODEL_UNAVAILABLE=FAIL reason={0} detail={1}" -f $modelNorm.Reason, $modelNorm.Detail); $fail++
} else { Write-Val 'VAL_MODEL_UNAVAILABLE=PASS' }

# Real shellToolCall property (not docs text) must fail closed
$shell = '{"type":"tool_call","subtype":"started","tool_call":{"shellToolCall":{"args":{"command":"ls"}}}}'
$shellNorm = ConvertFrom-CursorAdapterVendorOutput -Raw $shell
if ($shellNorm.Ok -or $shellNorm.Reason -ne 'SHELL_TOOL_REQUESTED') {
    Write-Val ("VAL_SHELL_TOOL_PROP=FAIL reason={0}" -f $shellNorm.Reason); $fail++
} else { Write-Val 'VAL_SHELL_TOOL_PROP=PASS' }

# Out-of-scope path check uses core helper
$scopeOk = Test-AgentAdapterEditScopePath -Rel 'docs/fixtures/agent-adapter/cursor-nonui-smoke.md' `
    -AllowPaths @('docs/fixtures/agent-adapter/cursor-nonui-smoke.md')
$scopeBad = Test-AgentAdapterEditScopePath -Rel 'scripts/evil.ps1' `
    -AllowPaths @('docs/fixtures/agent-adapter/cursor-nonui-smoke.md')
if (-not $scopeOk -or $scopeBad) { Write-Val 'VAL_SCOPE=FAIL'; $fail++ } else { Write-Val 'VAL_SCOPE=PASS' }

# Secret redaction via core
$red = Protect-AgentAdapterSecrets @{ note = ('CURSOR_' + 'API_KEY=abc'); token = 'xyz' }
if ($red['token'] -ne '[REDACTED]') { Write-Val 'VAL_REDACT=FAIL'; $fail++ } else { Write-Val 'VAL_REDACT=PASS' }

# Prompt construction includes Job binding and forbids commit language in safety block
$prompt = New-CursorAdapterTaskPrompt -Task $task -JobText "# job`njob_id: JOB-CURSOR-AGENT-ADAPTER-MVP-001" `
    -AllowPaths @('docs/fixtures/agent-adapter/cursor-nonui-smoke.md') -RepoRoot $repo
if ($prompt -notmatch 'Do NOT commit' -or $prompt -notmatch 'JOB-CURSOR-AGENT-ADAPTER-MVP-001') {
    Write-Val 'VAL_PROMPT_SAFETY=FAIL'; $fail++
} else { Write-Val 'VAL_PROMPT_SAFETY=PASS' }

# Core still owns idempotency — smoke fingerprint helper exists
$fp = Get-AgentAdapterFingerprint @{ schema_version = 1; operation = 'START_TASK'; request_id = 'r1'; attempt_id = 'a1' }
if ([string]::IsNullOrWhiteSpace($fp) -or $fp.Length -ne 64) {
    Write-Val 'VAL_CORE_IDEM_FP=FAIL'; $fail++
} else { Write-Val 'VAL_CORE_IDEM_FP=PASS' }

# --- FsStamp: directory allow_paths (RELIABILITY-002 crash shape) under StrictMode ---
# Actual crashing input: edit_scope.allow_paths = scripts,tests,docs → Get-Item returns DirectoryInfo
# Fail expression was: '{0}|{1}' -f $item.Length, $item.LastWriteTimeUtc.Ticks
try {
    $dirItem = Get-Item -LiteralPath (Join-Path $repo 'scripts')
    if ($dirItem -isnot [System.IO.DirectoryInfo]) {
        Write-Val 'VAL_FSSTAMP_DIR_ALLOWPATH=FAIL not_directory'; $fail++
    }
    else {
        $dirStamp = Get-CursorAdapterFsStamp -Item $dirItem
        if ($dirStamp -notmatch '^dir\|\d+$') {
            Write-Val ("VAL_FSSTAMP_DIR_ALLOWPATH=FAIL stamp={0}" -f $dirStamp); $fail++
        }
        else {
            # Same pre-stamp loop shape as Invoke-CursorAgentAdapterTask (must not throw)
            $preCrash = @{}
            foreach ($ap in @('scripts', 'tests', 'docs')) {
                $full = Join-Path $repo ($ap -replace '/', '\')
                if (Test-Path -LiteralPath $full) {
                    $item = Get-Item -LiteralPath $full
                    $preCrash[$ap] = Get-CursorAdapterFsStamp -Item $item
                }
            }
            # RELIABILITY-002 payload listed all three; only existing dirs are stamped (scripts+docs here).
            if (-not $preCrash.ContainsKey('scripts') -or $preCrash['scripts'] -notmatch '^dir\|') {
                Write-Val ("VAL_FSSTAMP_DIR_ALLOWPATH=FAIL scripts={0}" -f $preCrash['scripts']); $fail++
            }
            elseif ($preCrash.Count -lt 1) {
                Write-Val 'VAL_FSSTAMP_DIR_ALLOWPATH=FAIL empty'; $fail++
            }
            else { Write-Val 'VAL_FSSTAMP_DIR_ALLOWPATH=PASS' }
        }
    }
}
catch {
    Write-Val ("VAL_FSSTAMP_DIR_ALLOWPATH=FAIL ex={0}" -f $_.Exception.Message); $fail++
}

# Existing normal shape: file allow_path → FileInfo Length|Ticks
try {
    $fileRel = 'docs/fixtures/agent-adapter/cursor-nonui-smoke.md'
    $fileFull = Join-Path $repo ($fileRel -replace '/', '\')
    if (-not (Test-Path -LiteralPath $fileFull)) {
        Write-Val 'VAL_FSSTAMP_FILE_ALLOWPATH=FAIL missing_fixture'; $fail++
    }
    else {
        $fileItem = Get-Item -LiteralPath $fileFull
        $fileStamp = Get-CursorAdapterFsStamp -Item $fileItem
        if ($fileItem -isnot [System.IO.FileInfo] -or $fileStamp -notmatch '^\d+\|\d+$') {
            Write-Val ("VAL_FSSTAMP_FILE_ALLOWPATH=FAIL stamp={0}" -f $fileStamp); $fail++
        }
        else { Write-Val 'VAL_FSSTAMP_FILE_ALLOWPATH=PASS' }
    }
}
catch {
    Write-Val ("VAL_FSSTAMP_FILE_ALLOWPATH=FAIL ex={0}" -f $_.Exception.Message); $fail++
}

# Unsupported / null must not be swallowed
$badStamp = $false
try { [void](Get-CursorAdapterFsStamp -Item $null); $badStamp = $true } catch { }
try { [void](Get-CursorAdapterFsStamp -Item 42); $badStamp = $true } catch { }
if ($badStamp) { Write-Val 'VAL_FSSTAMP_FAILCLOSED=FAIL'; $fail++ } else { Write-Val 'VAL_FSSTAMP_FAILCLOSED=PASS' }

# No vendor launch strings required in Core entry
$coreSrc = Get-Content -LiteralPath (Join-Path $repo 'scripts\Invoke-AgentAdapterCore.ps1') -Raw -Encoding UTF8
if ($coreSrc -match '(?i)agent\.exe|cursor\.com/install') {
    Write-Val 'VAL_CORE_NO_VENDOR_INSTALL=FAIL'; $fail++
} else { Write-Val 'VAL_CORE_NO_VENDOR_INSTALL=PASS' }

# --- Directory allow_path marker (RELIABILITY-003 shape) ---
# Actual failing input: edit_scope.allow_paths = scripts,tests,docs
# Exact failing prompt expression: AllowPaths[0] → "Target file ONLY: scripts" (directory root)
$dirAllow = @('scripts', 'tests', 'docs')
$dirMarker = Resolve-CursorAdapterMarkerTargetPath -RepoRoot $repo -AllowPaths $dirAllow
$dirExpected = ('scripts/' + $script:CursorAdapterDirectoryMarkerLeaf)
$dirPrompt = New-CursorAdapterTaskPrompt -Task $task -JobText '# dir-marker' -AllowPaths $dirAllow `
    -RepoRoot $repo -MarkerTarget $dirMarker
if ($dirMarker -ne $dirExpected `
        -or -not (Test-AgentAdapterEditScopePath -Rel $dirMarker -AllowPaths $dirAllow) `
        -or $dirPrompt -notmatch [regex]::Escape(('Target file ONLY: ' + $dirExpected)) `
        -or $dirPrompt -match 'Target file ONLY: scripts(\r|\n|$)' `
        -or $dirPrompt -notmatch 'Do NOT create or update a directory path') {
    Write-Val ("VAL_MARKER_DIR_ALLOWPATH=FAIL marker={0}" -f $dirMarker); $fail++
} else { Write-Val 'VAL_MARKER_DIR_ALLOWPATH=PASS' }

# File allow_path → unchanged (explicit file remains marker target)
$fileAllow = @('docs/fixtures/agent-adapter/cursor-nonui-smoke.md')
$fileMarker = Resolve-CursorAdapterMarkerTargetPath -RepoRoot $repo -AllowPaths $fileAllow
$filePrompt = New-CursorAdapterTaskPrompt -Task $task -JobText '# file-marker' -AllowPaths $fileAllow `
    -RepoRoot $repo -MarkerTarget $fileMarker
if ($fileMarker -ne 'docs/fixtures/agent-adapter/cursor-nonui-smoke.md' `
        -or $filePrompt -notmatch 'Target file ONLY: docs/fixtures/agent-adapter/cursor-nonui-smoke.md') {
    Write-Val ("VAL_MARKER_FILE_ALLOWPATH=FAIL marker={0}" -f $fileMarker); $fail++
} else { Write-Val 'VAL_MARKER_FILE_ALLOWPATH=PASS' }

# Mixed: directory first, file second → prefer file (never directory root)
$mixedAllow = @('scripts', 'docs/fixtures/agent-adapter/cursor-nonui-smoke.md')
$mixedMarker = Resolve-CursorAdapterMarkerTargetPath -RepoRoot $repo -AllowPaths $mixedAllow
if ($mixedMarker -ne 'docs/fixtures/agent-adapter/cursor-nonui-smoke.md' `
        -or -not (Test-AgentAdapterEditScopePath -Rel $mixedMarker -AllowPaths $mixedAllow)) {
    Write-Val ("VAL_MARKER_MIXED_ALLOWPATH=FAIL marker={0}" -f $mixedMarker); $fail++
} else { Write-Val 'VAL_MARKER_MIXED_ALLOWPATH=PASS' }

# Out of allow → fail closed (empty marker; no escape to default smoke outside allow)
$outAllow = @('scripts')
$outMarkerOk = Resolve-CursorAdapterMarkerTargetPath -RepoRoot $repo -AllowPaths $outAllow
$outEscape = 'docs/fixtures/agent-adapter/cursor-nonui-smoke.md'
if ($outMarkerOk -ne ('scripts/' + $script:CursorAdapterDirectoryMarkerLeaf) `
        -or (Test-AgentAdapterEditScopePath -Rel $outEscape -AllowPaths $outAllow)) {
    Write-Val ("VAL_MARKER_ALLOW_SCOPE=FAIL marker={0}" -f $outMarkerOk); $fail++
} else { Write-Val 'VAL_MARKER_ALLOW_SCOPE=PASS' }

$noAllowMarker = Resolve-CursorAdapterMarkerTargetPath -RepoRoot $repo -AllowPaths @()
$evilAllow = @('..\secrets')
$evilMarker = Resolve-CursorAdapterMarkerTargetPath -RepoRoot $repo -AllowPaths $evilAllow
if (-not [string]::IsNullOrWhiteSpace($noAllowMarker) -or -not [string]::IsNullOrWhiteSpace($evilMarker) `
        -or (Test-AgentAdapterEditScopePath -Rel 'scripts/pipeline-cursor-nonui-marker.md' -AllowPaths $evilAllow)) {
    Write-Val ("VAL_MARKER_OUT_OF_ALLOW=FAIL no={0} evil={1}" -f $noAllowMarker, $evilMarker); $fail++
} else { Write-Val 'VAL_MARKER_OUT_OF_ALLOW=PASS' }

# DISPATCH-014: binary Unreal assets must never become marker stamp targets
$binAllow = @('Content/CollaborativeViewer/Maps/LoginLevel.umap')
$binMarker = Resolve-CursorAdapterMarkerTargetPath -RepoRoot $repo -AllowPaths $binAllow
if (-not [string]::IsNullOrWhiteSpace($binMarker)) {
    Write-Val ("VAL_MARKER_BINARY_REFUSED=FAIL marker={0}" -f $binMarker); $fail++
} else { Write-Val 'VAL_MARKER_BINARY_REFUSED=PASS' }

# Marker under directory allow still satisfies changed_paths / edit-scope contract
$cpOk = Test-AgentAdapterEditScopePath -Rel $dirMarker -AllowPaths $dirAllow
$cpOutside = Test-AgentAdapterEditScopePath -Rel 'README.md' -AllowPaths $dirAllow
$cpNorm = ConvertFrom-CursorAdapterVendorOutput -Raw (
    '{"status":"SUCCEEDED","outcome_kind":"completed_edit","summary":"marker","changed_paths":["' +
    $dirMarker + '"],"evidence_refs":[]}'
) -AllowPaths $dirAllow -RepoRoot $repo
$cpList = @()
if ($cpNorm.Ok -and $null -ne $cpNorm.Result -and $cpNorm.Result.ContainsKey('changed_paths')) {
    $cpList = @($cpNorm.Result['changed_paths'] | ForEach-Object { [string]$_ })
}
if (-not $cpOk -or $cpOutside -or -not $cpNorm.Ok `
        -or [string]$cpNorm.Result['status'] -ne 'SUCCEEDED' `
        -or ($cpList -notcontains $dirMarker)) {
    Write-Val 'VAL_MARKER_CHANGED_PATHS_CONTRACT=FAIL'; $fail++
} else { Write-Val 'VAL_MARKER_CHANGED_PATHS_CONTRACT=PASS' }

# --- LOCAL-E2E-011-CURSOR-BINDING-001: 011 two-artifact prompt (no live CLI; no production writes) ---
$e2e011Id = $script:CursorAdapterMobileFirstE2E011JobId
$e2e011Allow = @($script:CursorAdapterMobileFirstE2E011AllowPaths)
$e2e011Task = @{
    job_id     = $e2e011Id
    attempt_id = 'val-e2e011-att-001'
    edit_scope = @{ allow_paths = $e2e011Allow }
}
$fxBytes = [Text.Encoding]::UTF8.GetBytes($script:CursorAdapterMobileFirstE2E011FixtureText)
$fxSha = ([BitConverter]::ToString(
        [Security.Cryptography.SHA256]::Create().ComputeHash($fxBytes)
    )).Replace('-', '')
if ($fxSha -cne $script:CursorAdapterMobileFirstE2E011FixtureSha256) {
    Write-Val ("VAL_E2E011_FIXTURE_SHA_CONST=FAIL sha={0}" -f $fxSha); $fail++
} else { Write-Val 'VAL_E2E011_FIXTURE_SHA_CONST=PASS' }

$e2e011JobText = @"
job_id: $e2e011Id
intake_preferred_adapter: cursor_cli_v1
"@
$e2e011Bundle = Get-CursorAdapterTaskPromptForLaunch -Task $e2e011Task -JobText $e2e011JobText `
    -AllowPaths $e2e011Allow -RepoRoot $repo
$e2e011Prompt = [string]$e2e011Bundle.Prompt
if (-not $e2e011Bundle.Ok `
        -or [string]$e2e011Bundle.Mode -ne $script:CursorAdapterMobileFirstE2E011PromptMode `
        -or $e2e011Prompt -notmatch [regex]::Escape($e2e011Allow[0]) `
        -or $e2e011Prompt -notmatch [regex]::Escape($e2e011Allow[1]) `
        -or $e2e011Prompt -notmatch [regex]::Escape($script:CursorAdapterMobileFirstE2E011FixtureSha256) `
        -or $e2e011Prompt -notmatch '# Telegram E2E 011' `
        -or $e2e011Prompt -notmatch 'mode: single-job-proof' `
        -or $e2e011Prompt -notmatch 'Do NOT claim Typed suite validation success' `
        -or $e2e011Prompt -match 'Target file ONLY:' `
        -or $e2e011Prompt -notmatch 'Do NOT run shell') {
    Write-Val 'VAL_E2E011_PROMPT_LAUNCH_ROUTE=FAIL'; $fail++
} else { Write-Val 'VAL_E2E011_PROMPT_LAUNCH_ROUTE=PASS' }

# shortPrompt shape must stay consistent with two-artifact mode (string template check; no CLI)
$e2e011Short = ('Execute Pipeline Cursor vendor adapter task. job_id={0} attempt_id={1} mode={2} targets={3}. ' +
    'Create/update ONLY those two allow_paths files per the full instructions file. ') -f `
    $e2e011Id, 'val-e2e011-att-001', $script:CursorAdapterMobileFirstE2E011PromptMode, ([string]$e2e011Bundle.ShortHint)
if ($e2e011Short -notmatch 'mode=mobile_first_e2e011_two_artifacts' `
        -or $e2e011Short -match 'marker_target=' `
        -or $e2e011Short -notmatch [regex]::Escape($e2e011Allow[0]) `
        -or $e2e011Short -notmatch [regex]::Escape($e2e011Allow[1])) {
    Write-Val 'VAL_E2E011_SHORTPROMPT_SHAPE=FAIL'; $fail++
} else { Write-Val 'VAL_E2E011_SHORTPROMPT_SHAPE=PASS' }

$scopeOk011 = Test-CursorAdapterMobileFirstE2E011AllowScope -AllowPaths $e2e011Allow
$scopeMissing = Test-CursorAdapterMobileFirstE2E011AllowScope -AllowPaths @($e2e011Allow[0])
$scopeExtra = Test-CursorAdapterMobileFirstE2E011AllowScope -AllowPaths @(
    $e2e011Allow[0], $e2e011Allow[1], 'docs/fixtures/agent-adapter/cursor-nonui-smoke.md'
)
$scopeForeign = Test-CursorAdapterMobileFirstE2E011AllowScope -AllowPaths @(
    'docs/fixtures/agent-adapter/cursor-nonui-smoke.md',
    $e2e011Allow[1]
)
if (-not $scopeOk011.Ok `
        -or $scopeMissing.Ok -or [string]$scopeMissing.Reason -ne 'E2E011_ALLOW_SCOPE_COUNT' `
        -or $scopeExtra.Ok -or [string]$scopeExtra.Reason -ne 'E2E011_ALLOW_SCOPE_COUNT' `
        -or $scopeForeign.Ok -or [string]$scopeForeign.Reason -ne 'E2E011_ALLOW_SCOPE_MISMATCH') {
    Write-Val 'VAL_E2E011_SCOPE_GATE=FAIL'; $fail++
} else { Write-Val 'VAL_E2E011_SCOPE_GATE=PASS' }

# Invoke rejects bad scope before discovery/live (no CLI launch; no production artifact write)
$badScopeTask = @{
    job_id     = $e2e011Id
    attempt_id = 'val-e2e011-bad-scope'
    edit_scope = @{ allow_paths = @($e2e011Allow[0]) }
}
$badScopeInvoke = Invoke-CursorAgentAdapterTask -Task $badScopeTask -RepoRoot $repo
if ([string]$badScopeInvoke['status'] -ne 'FAILED' `
        -or [string]$badScopeInvoke['summary'] -ne 'E2E011_ALLOW_SCOPE_COUNT') {
    Write-Val ("VAL_E2E011_INVOKE_SCOPE_REJECT=FAIL status={0} summary={1}" -f `
            $badScopeInvoke['status'], $badScopeInvoke['summary']); $fail++
} else { Write-Val 'VAL_E2E011_INVOKE_SCOPE_REJECT=PASS' }

# Other Job marker-only behavior unchanged (same as VAL_MARKER_FILE_ALLOWPATH contract)
$otherTask = @{
    job_id     = 'JOB-CURSOR-AGENT-ADAPTER-MVP-001'
    attempt_id = 'val-e2e011-other-job'
    edit_scope = @{ allow_paths = @('docs/fixtures/agent-adapter/cursor-nonui-smoke.md') }
}
$otherBundle = Get-CursorAdapterTaskPromptForLaunch -Task $otherTask -JobText '# other' `
    -AllowPaths @('docs/fixtures/agent-adapter/cursor-nonui-smoke.md') -RepoRoot $repo
if (-not $otherBundle.Ok `
        -or [string]$otherBundle.Mode -ne 'marker_only' `
        -or [string]$otherBundle.MarkerTarget -ne 'docs/fixtures/agent-adapter/cursor-nonui-smoke.md' `
        -or [string]$otherBundle.Prompt -notmatch 'Target file ONLY: docs/fixtures/agent-adapter/cursor-nonui-smoke.md' `
        -or [string]$otherBundle.Prompt -match 'mobile_first_e2e011_two_artifacts' `
        -or [string]$otherBundle.Prompt -match 'mobile_first_e2e012_two_artifacts') {
    Write-Val 'VAL_E2E011_OTHER_JOB_MARKER=FAIL'; $fail++
} else { Write-Val 'VAL_E2E011_OTHER_JOB_MARKER=PASS' }

# 011 production fixture/report: absent OR exact published fixture bytes (COMPLETED 011 may leave them).
# This validation must not rewrite them; presence alone is not a fail after E2E-011 COMPLETED.
$prodFx = Join-Path $repo 'docs\fixtures\mobile-first\telegram-e2e-011.md'
$prodRp = Join-Path $repo 'docs\reports\2026-11-03_telegram-e2e-011.md'
$prod011Ok = $true
if (Test-Path -LiteralPath $prodFx) {
    $prodFxBytes = [IO.File]::ReadAllBytes($prodFx)
    $prodFxSha = ([BitConverter]::ToString(
            [Security.Cryptography.SHA256]::Create().ComputeHash($prodFxBytes)
        )).Replace('-', '')
    if ($prodFxSha -cne $script:CursorAdapterMobileFirstE2E011FixtureSha256) {
        $prod011Ok = $false
    }
}
if (-not $prod011Ok) {
    Write-Val 'VAL_E2E011_PROD_ARTIFACT_COMPAT=FAIL'; $fail++
} else { Write-Val 'VAL_E2E011_PROD_ARTIFACT_COMPAT=PASS' }
# Keep legacy label for greppability when both absent
if (-not (Test-Path -LiteralPath $prodFx) -and -not (Test-Path -LiteralPath $prodRp)) {
    Write-Val 'VAL_E2E011_NO_PROD_ARTIFACT_WRITE=PASS'
}

# --- LOCAL-E2E-012-MVP-TRIAL-PREPARE-001: 012 two-artifact prompt (no live CLI; no production writes) ---
$e2e012Id = $script:CursorAdapterMobileFirstE2E012JobId
$e2e012Allow = @($script:CursorAdapterMobileFirstE2E012AllowPaths)
$e2e012Task = @{
    job_id     = $e2e012Id
    attempt_id = 'val-e2e012-att-001'
    edit_scope = @{ allow_paths = $e2e012Allow }
}
$fxBytes012 = [Text.Encoding]::UTF8.GetBytes($script:CursorAdapterMobileFirstE2E012FixtureText)
$fxSha012 = ([BitConverter]::ToString(
        [Security.Cryptography.SHA256]::Create().ComputeHash($fxBytes012)
    )).Replace('-', '')
if ($fxSha012 -cne $script:CursorAdapterMobileFirstE2E012FixtureSha256) {
    Write-Val ("VAL_E2E012_FIXTURE_SHA_CONST=FAIL sha={0}" -f $fxSha012); $fail++
} else { Write-Val 'VAL_E2E012_FIXTURE_SHA_CONST=PASS' }

$e2e012JobText = @"
job_id: $e2e012Id
intake_preferred_adapter: cursor_cli_v1
"@
$e2e012Bundle = Get-CursorAdapterTaskPromptForLaunch -Task $e2e012Task -JobText $e2e012JobText `
    -AllowPaths $e2e012Allow -RepoRoot $repo
$e2e012Prompt = [string]$e2e012Bundle.Prompt
if (-not $e2e012Bundle.Ok `
        -or [string]$e2e012Bundle.Mode -ne $script:CursorAdapterMobileFirstE2E012PromptMode `
        -or $e2e012Prompt -notmatch [regex]::Escape($e2e012Allow[0]) `
        -or $e2e012Prompt -notmatch [regex]::Escape($e2e012Allow[1]) `
        -or $e2e012Prompt -notmatch [regex]::Escape($script:CursorAdapterMobileFirstE2E012FixtureSha256) `
        -or $e2e012Prompt -notmatch '# Telegram E2E 012' `
        -or $e2e012Prompt -notmatch 'mode: delayed-approval-proof' `
        -or $e2e012Prompt -notmatch 'Do NOT claim Typed suite validation success' `
        -or $e2e012Prompt -match 'Target file ONLY:' `
        -or $e2e012Prompt -match 'mobile_first_e2e011_two_artifacts' `
        -or $e2e012Prompt -notmatch 'Do NOT run shell') {
    Write-Val 'VAL_E2E012_PROMPT_LAUNCH_ROUTE=FAIL'; $fail++
} else { Write-Val 'VAL_E2E012_PROMPT_LAUNCH_ROUTE=PASS' }

$e2e012Short = ('Execute Pipeline Cursor vendor adapter task. job_id={0} attempt_id={1} mode={2} targets={3}. ' +
    'Create/update ONLY those two allow_paths files per the full instructions file. ') -f `
    $e2e012Id, 'val-e2e012-att-001', $script:CursorAdapterMobileFirstE2E012PromptMode, ([string]$e2e012Bundle.ShortHint)
if ($e2e012Short -notmatch 'mode=mobile_first_e2e012_two_artifacts' `
        -or $e2e012Short -match 'marker_target=' `
        -or $e2e012Short -notmatch [regex]::Escape($e2e012Allow[0]) `
        -or $e2e012Short -notmatch [regex]::Escape($e2e012Allow[1])) {
    Write-Val 'VAL_E2E012_SHORTPROMPT_SHAPE=FAIL'; $fail++
} else { Write-Val 'VAL_E2E012_SHORTPROMPT_SHAPE=PASS' }

$scopeOk012 = Test-CursorAdapterMobileFirstE2E012AllowScope -AllowPaths $e2e012Allow
$scopeMissing012 = Test-CursorAdapterMobileFirstE2E012AllowScope -AllowPaths @($e2e012Allow[0])
$scopeExtra012 = Test-CursorAdapterMobileFirstE2E012AllowScope -AllowPaths @(
    $e2e012Allow[0], $e2e012Allow[1], 'docs/fixtures/agent-adapter/cursor-nonui-smoke.md'
)
$scopeForeign012 = Test-CursorAdapterMobileFirstE2E012AllowScope -AllowPaths @(
    'docs/fixtures/agent-adapter/cursor-nonui-smoke.md',
    $e2e012Allow[1]
)
# 011 allow_paths must not satisfy 012 gate
$scope011As012 = Test-CursorAdapterMobileFirstE2E012AllowScope -AllowPaths $e2e011Allow
if (-not $scopeOk012.Ok `
        -or $scopeMissing012.Ok -or [string]$scopeMissing012.Reason -ne 'E2E012_ALLOW_SCOPE_COUNT' `
        -or $scopeExtra012.Ok -or [string]$scopeExtra012.Reason -ne 'E2E012_ALLOW_SCOPE_COUNT' `
        -or $scopeForeign012.Ok -or [string]$scopeForeign012.Reason -ne 'E2E012_ALLOW_SCOPE_MISMATCH' `
        -or $scope011As012.Ok) {
    Write-Val 'VAL_E2E012_SCOPE_GATE=FAIL'; $fail++
} else { Write-Val 'VAL_E2E012_SCOPE_GATE=PASS' }

$badScopeTask012 = @{
    job_id     = $e2e012Id
    attempt_id = 'val-e2e012-bad-scope'
    edit_scope = @{ allow_paths = @($e2e012Allow[0]) }
}
$badScopeInvoke012 = Invoke-CursorAgentAdapterTask -Task $badScopeTask012 -RepoRoot $repo
if ([string]$badScopeInvoke012['status'] -ne 'FAILED' `
        -or [string]$badScopeInvoke012['summary'] -ne 'E2E012_ALLOW_SCOPE_COUNT') {
    Write-Val ("VAL_E2E012_INVOKE_SCOPE_REJECT=FAIL status={0} summary={1}" -f `
            $badScopeInvoke012['status'], $badScopeInvoke012['summary']); $fail++
} else { Write-Val 'VAL_E2E012_INVOKE_SCOPE_REJECT=PASS' }

# 011 prompt route remains distinct after 012 addition
if (-not $e2e011Bundle.Ok `
        -or [string]$e2e011Bundle.Mode -ne $script:CursorAdapterMobileFirstE2E011PromptMode `
        -or [string]$e2e011Bundle.Prompt -match 'mobile_first_e2e012_two_artifacts' `
        -or [string]$e2e011Bundle.Prompt -match 'delayed-approval-proof') {
    Write-Val 'VAL_E2E011_COMPAT_AFTER_012=FAIL'; $fail++
} else { Write-Val 'VAL_E2E011_COMPAT_AFTER_012=PASS' }

# 012 production fixture/report/READY: absent OR exact published fixture bytes (COMPLETED 012 may leave them).
# This validation must not rewrite them; presence alone is not a fail after E2E-012 COMPLETED.
$prodFx012 = Join-Path $repo 'docs\fixtures\mobile-first\telegram-e2e-012.md'
$prodRp012 = Join-Path $repo 'docs\reports\2026-11-06_telegram-e2e-012.md'
$prodReady012 = Join-Path $repo 'docs\recovery\rel007-external\mobile-first-telegram-e2e-012-ready.md'
$prod012Ok = $true
if (Test-Path -LiteralPath $prodFx012) {
    $prodFxBytes012 = [IO.File]::ReadAllBytes($prodFx012)
    $prodFxShaLive012 = ([BitConverter]::ToString(
            [Security.Cryptography.SHA256]::Create().ComputeHash($prodFxBytes012)
        )).Replace('-', '')
    if ($prodFxShaLive012 -cne $script:CursorAdapterMobileFirstE2E012FixtureSha256) {
        $prod012Ok = $false
    }
}
if (-not $prod012Ok) {
    Write-Val 'VAL_E2E012_PROD_ARTIFACT_COMPAT=FAIL'; $fail++
} else { Write-Val 'VAL_E2E012_PROD_ARTIFACT_COMPAT=PASS' }
if (-not (Test-Path -LiteralPath $prodFx012) -and -not (Test-Path -LiteralPath $prodRp012) `
        -and -not (Test-Path -LiteralPath $prodReady012)) {
    Write-Val 'VAL_E2E012_NO_PROD_ARTIFACT_WRITE=PASS'
}

# --- LOCAL-MOBILE-FIRST-DOCS-JOB-001: reserved DOCS create-only entry (no live CLI; proprietary fixtures only) ---
. (Join-Path $repo 'scripts\SingleJobExecutionScopeCommon.ps1')
$docsJobId = 'JOB-MOBILE-FIRST-DOCS-TELEGRAM-SINGLE-JOB'
$docsExpect = 'docs/mobile-first-telegram-single-job.md'
$docsReadyExpect = 'docs/recovery/rel007-external/mobile-first-docs-telegram-single-job-ready.md'
$docsBind = Get-AgentAdapterMobileFirstDocsBinding -JobId $docsJobId
if (-not $docsBind.IsReserved `
        -or [string]$docsBind.ExpectedAllowRel -cne $docsExpect `
        -or [string]$docsBind.PrivateReadyRel -cne $docsReadyExpect) {
    Write-Val 'VAL_DOCS_BINDING=FAIL'; $fail++
} else { Write-Val 'VAL_DOCS_BINDING=PASS' }

$docsPriv = Get-SingleJobExecutionScopePrivateReadyRel -JobId $docsJobId
$docsPriv011 = Get-SingleJobExecutionScopePrivateReadyRel -JobId 'JOB-MOBILE-FIRST-TELEGRAM-E2E-011'
$docsPrivOther = Get-SingleJobExecutionScopePrivateReadyRel -JobId 'JOB-MOBILE-FIRST-DOCS-NOT-RESERVED'
if ($docsPriv -cne $docsReadyExpect `
        -or $docsPriv011 -cne 'docs/recovery/rel007-external/mobile-first-telegram-e2e-011-ready.md' `
        -or -not [string]::IsNullOrWhiteSpace($docsPrivOther)) {
    Write-Val 'VAL_DOCS_PRIVATE_READY_DERIVE=FAIL'; $fail++
} else { Write-Val 'VAL_DOCS_PRIVATE_READY_DERIVE=PASS' }

$prefOk = Test-AgentAdapterMobileFirstDocsPreferredAdapter -PreferredAdapterId 'cursor_cli_v1'
$prefMiss = Test-AgentAdapterMobileFirstDocsPreferredAdapter -PreferredAdapterId ''
$prefFx = Test-AgentAdapterMobileFirstDocsPreferredAdapter -PreferredAdapterId 'fixture_v1'
if (-not $prefOk.Ok `
        -or $prefMiss.Ok -or [string]$prefMiss.Reason -ne 'DOCS_ADAPTER_UNSPECIFIED' `
        -or $prefFx.Ok -or [string]$prefFx.Reason -ne 'DOCS_ADAPTER_NOT_CURSOR') {
    Write-Val 'VAL_DOCS_PREFERRED_ADAPTER=FAIL'; $fail++
} else { Write-Val 'VAL_DOCS_PREFERRED_ADAPTER=PASS' }

# Create-only pass/refuse cases use a fixture root the suite owns. The committed
# deliverable docs/mobile-first-telegram-single-job.md stays in the production tree.
$docsAbsentRoot = Join-Path $repo '.pipeline-local\agent-adapter\val-docs-absent-target'
$docsAbsentTarget = Join-Path $docsAbsentRoot 'docs\mobile-first-telegram-single-job.md'
if (Test-Path -LiteralPath $docsAbsentRoot) {
    Remove-Item -LiteralPath $docsAbsentRoot -Recurse -Force -ErrorAction SilentlyContinue
}
New-Item -ItemType Directory -Force -Path (Join-Path $docsAbsentRoot 'docs') | Out-Null
$docsScopeOk = Test-AgentAdapterMobileFirstDocsAllowScope -JobId $docsJobId -AllowPaths @($docsExpect) -RepoRoot $docsAbsentRoot -RequireAbsentTarget
[System.IO.File]::WriteAllText($docsAbsentTarget, "# existing`n", (New-Object System.Text.UTF8Encoding $false))
$docsScopeExistsGate = Test-AgentAdapterMobileFirstDocsAllowScope -JobId $docsJobId -AllowPaths @($docsExpect) `
    -RepoRoot $docsAbsentRoot -RequireAbsentTarget
Remove-Item -LiteralPath $docsAbsentTarget -Force
$docsScopeMulti = Test-AgentAdapterMobileFirstDocsAllowScope -JobId $docsJobId `
    -AllowPaths @($docsExpect, 'docs/reports/2026-11-03_single-job-e2e-preparation.md') -RepoRoot $repo
$docsScopeForeign = Test-AgentAdapterMobileFirstDocsAllowScope -JobId $docsJobId `
    -AllowPaths @('docs/fixtures/agent-adapter/cursor-nonui-smoke.md') -RepoRoot $repo
$docsScopeAbs = Test-AgentAdapterMobileFirstDocsAllowScope -JobId $docsJobId `
    -AllowPaths @('C:/evil/x.md') -RepoRoot $repo
$docsScopeParent = Test-AgentAdapterMobileFirstDocsAllowScope -JobId $docsJobId `
    -AllowPaths @('docs/../secrets.md') -RepoRoot $repo
if (-not $docsScopeOk.Ok `
        -or $docsScopeExistsGate.Ok -or [string]$docsScopeExistsGate.Reason -ne 'DOCS_TARGET_EXISTS' `
        -or $docsScopeMulti.Ok -or [string]$docsScopeMulti.Reason -ne 'DOCS_ALLOW_SCOPE_COUNT' `
        -or $docsScopeForeign.Ok -or [string]$docsScopeForeign.Reason -ne 'DOCS_ALLOW_SCOPE_MISMATCH' `
        -or $docsScopeAbs.Ok `
        -or $docsScopeParent.Ok) {
    Write-Val 'VAL_DOCS_SCOPE_GATE=FAIL'; $fail++
} else { Write-Val 'VAL_DOCS_SCOPE_GATE=PASS' }

$docsFxRoot = Join-Path $repo '.pipeline-local\agent-adapter\val-docs-mobile-first'
$docsFxDocs = Join-Path $docsFxRoot 'docs'
$docsFxTarget = Join-Path $docsFxDocs 'mobile-first-telegram-single-job.md'
try {
    if (Test-Path -LiteralPath $docsFxRoot) {
        Remove-Item -LiteralPath $docsFxRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
    New-Item -ItemType Directory -Force -Path $docsFxDocs | Out-Null
    [System.IO.File]::WriteAllText($docsFxTarget, "# existing`n", (New-Object System.Text.UTF8Encoding $false))
    $docsScopeExists = Test-AgentAdapterMobileFirstDocsAllowScope -JobId $docsJobId -AllowPaths @($docsExpect) `
        -RepoRoot $docsFxRoot -RequireAbsentTarget
    if ($docsScopeExists.Ok -or [string]$docsScopeExists.Reason -ne 'DOCS_TARGET_EXISTS') {
        Write-Val ("VAL_DOCS_EXISTING_REJECT=FAIL reason={0}" -f $docsScopeExists.Reason); $fail++
    } else { Write-Val 'VAL_DOCS_EXISTING_REJECT=PASS' }

    Remove-Item -LiteralPath $docsFxTarget -Force
    $utf8NoBom = New-Object System.Text.UTF8Encoding $false
    [System.IO.File]::WriteAllText($docsFxTarget, "# Mobile-first Telegram single Job`n`nNon-empty UTF-8 Markdown.`n", $utf8NoBom)
    $artOk = Test-AgentAdapterMobileFirstDocsSucceededArtifact -RepoRoot $docsFxRoot `
        -ExpectedAllowRel $docsExpect -ChangedPaths @($docsExpect)
    $artEmpty = Test-AgentAdapterMobileFirstDocsSucceededArtifact -RepoRoot $docsFxRoot `
        -ExpectedAllowRel $docsExpect -ChangedPaths @()
    $artExtra = Test-AgentAdapterMobileFirstDocsSucceededArtifact -RepoRoot $docsFxRoot `
        -ExpectedAllowRel $docsExpect -ChangedPaths @($docsExpect, 'docs/other.md')
    [System.IO.File]::WriteAllText($docsFxTarget, '', $utf8NoBom)
    $artBlank = Test-AgentAdapterMobileFirstDocsSucceededArtifact -RepoRoot $docsFxRoot `
        -ExpectedAllowRel $docsExpect -ChangedPaths @($docsExpect)
    if (-not $artOk.Ok `
            -or $artEmpty.Ok -or [string]$artEmpty.Reason -ne 'DOCS_CHANGED_PATHS_MISMATCH' `
            -or $artExtra.Ok -or [string]$artExtra.Reason -ne 'DOCS_CHANGED_PATHS_MISMATCH' `
            -or $artBlank.Ok -or [string]$artBlank.Reason -ne 'DOCS_ARTIFACT_EMPTY') {
        Write-Val 'VAL_DOCS_ARTIFACT_POSTCHECK=FAIL'; $fail++
    } else { Write-Val 'VAL_DOCS_ARTIFACT_POSTCHECK=PASS' }
}
catch {
    Write-Val ("VAL_DOCS_FIXTURE_EX=FAIL ex={0}" -f $_.Exception.Message); $fail++
}
finally {
    if (Test-Path -LiteralPath $docsFxRoot) {
        Remove-Item -LiteralPath $docsFxRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
}

$docsTask = @{
    job_id     = $docsJobId
    attempt_id = 'val-docs-att-001'
    edit_scope = @{ allow_paths = @($docsExpect) }
}
$docsJobText = @"
job_id: $docsJobId
intake_preferred_adapter: cursor_cli_v1
intake_allow_paths: $docsExpect

# Action
Create the single Markdown document describing Telegram single-Job mobile-first flow.
"@
$docsBundle = Get-CursorAdapterTaskPromptForLaunch -Task $docsTask -JobText $docsJobText `
    -AllowPaths @($docsExpect) -RepoRoot $docsAbsentRoot
$docsPrompt = [string]$docsBundle.Prompt
if (-not $docsBundle.Ok `
        -or [string]$docsBundle.Mode -ne $script:CursorAdapterMobileFirstDocsPromptMode `
        -or [string]$docsBundle.ShortHint -cne $docsExpect `
        -or $docsPrompt -notmatch [regex]::Escape($docsExpect) `
        -or $docsPrompt -notmatch 'Create ONLY this one new Markdown file' `
        -or $docsPrompt -notmatch 'File read/write tools only' `
        -or $docsPrompt -notmatch 'Do NOT commit, push' `
        -or $docsPrompt -notmatch 'Canonical Job body follows' `
        -or $docsPrompt -match 'Target file ONLY:' `
        -or $docsPrompt -match 'mobile_first_e2e011_two_artifacts' `
        -or $docsPrompt -match 'mobile_first_e2e012_two_artifacts') {
    Write-Val 'VAL_DOCS_PROMPT_LAUNCH_ROUTE=FAIL'; $fail++
} else { Write-Val 'VAL_DOCS_PROMPT_LAUNCH_ROUTE=PASS' }

$docsShort = ('Execute Pipeline Cursor vendor adapter task. job_id={0} attempt_id={1} mode={2} target={3}. ' +
    'Create ONLY that one new Markdown allow_paths file per the full instructions file. ') -f `
    $docsJobId, 'val-docs-att-001', $script:CursorAdapterMobileFirstDocsPromptMode, ([string]$docsBundle.ShortHint)
if ($docsShort -notmatch 'mode=mobile_first_docs_single_create' `
        -or $docsShort -match 'marker_target=' `
        -or $docsShort -notmatch [regex]::Escape($docsExpect) `
        -or $docsShort -match 'those two allow_paths') {
    Write-Val 'VAL_DOCS_SHORTPROMPT_SHAPE=FAIL'; $fail++
} else { Write-Val 'VAL_DOCS_SHORTPROMPT_SHAPE=PASS' }

$badDocsInvoke = Invoke-CursorAgentAdapterTask -Task @{
    job_id     = $docsJobId
    attempt_id = 'val-docs-bad-scope'
    edit_scope = @{ allow_paths = @('docs/fixtures/agent-adapter/cursor-nonui-smoke.md') }
} -RepoRoot $repo
if ([string]$badDocsInvoke['status'] -ne 'FAILED' `
        -or [string]$badDocsInvoke['summary'] -ne 'DOCS_ALLOW_SCOPE_MISMATCH') {
    Write-Val ("VAL_DOCS_INVOKE_SCOPE_REJECT=FAIL status={0} summary={1}" -f `
            $badDocsInvoke['status'], $badDocsInvoke['summary']); $fail++
} else { Write-Val 'VAL_DOCS_INVOKE_SCOPE_REJECT=PASS' }

# 011/012 + marker routes remain distinct after DOCS addition
if (-not $e2e011Bundle.Ok `
        -or [string]$e2e011Bundle.Mode -ne $script:CursorAdapterMobileFirstE2E011PromptMode `
        -or [string]$e2e011Bundle.Prompt -match 'mobile_first_docs_single_create' `
        -or -not $e2e012Bundle.Ok `
        -or [string]$e2e012Bundle.Mode -ne $script:CursorAdapterMobileFirstE2E012PromptMode `
        -or [string]$e2e012Bundle.Prompt -match 'mobile_first_docs_single_create' `
        -or -not $otherBundle.Ok `
        -or [string]$otherBundle.Mode -ne 'marker_only' `
        -or [string]$otherBundle.Prompt -match 'mobile_first_docs_single_create') {
    Write-Val 'VAL_DOCS_COMPAT_011_012_MARKER=FAIL'; $fail++
} else { Write-Val 'VAL_DOCS_COMPAT_011_012_MARKER=PASS' }

$prodDocsAfter = Get-CursorAdapterValFileStamp -Path $prodDocs
$prodDocsReadyAfter = Get-CursorAdapterValFileStamp -Path $prodDocsReady
$prodPorcelainAfter = ''
try {
    $prodPorcelainAfter = ((git -C $repo status --porcelain) | Out-String)
}
catch {
    $prodPorcelainAfter = 'PORCELAIN_UNREADABLE_AFTER'
}
if ($prodPorcelainBefore -ceq 'PORCELAIN_UNREADABLE' `
        -or $prodDocsBefore -cne $prodDocsAfter `
        -or $prodDocsReadyBefore -cne $prodDocsReadyAfter `
        -or $prodPorcelainBefore -cne $prodPorcelainAfter) {
    Write-Val 'VAL_DOCS_NO_PROD_ARTIFACT_WRITE=FAIL'; $fail++
} else { Write-Val 'VAL_DOCS_NO_PROD_ARTIFACT_WRITE=PASS' }
if (Test-Path -LiteralPath $docsAbsentRoot) {
    Remove-Item -LiteralPath $docsAbsentRoot -Recurse -Force -ErrorAction SilentlyContinue
}

$prompt = 'Execute Pipeline Cursor vendor adapter task. marker.'
$joinArg = { param([string[]]$Items) return ((@($Items) | ForEach-Object { [string]$_ }) -join "`n") }
$forceToday = @('-p', '--force', '--output-format', 'stream-json', $prompt)
$plainToday = @('-p', '--output-format', 'stream-json', $prompt)
$forceGot = @(Get-CursorAdapterLaunchArguments -UseForceApply $true -ShortPrompt $prompt)
$plainGot = @(Get-CursorAdapterLaunchArguments -UseForceApply $false -ShortPrompt $prompt)
$forceModel = @(Get-CursorAdapterLaunchArguments -UseForceApply $true -ShortPrompt $prompt -IntakeModel 'gpt-5')
$forceExpect = @('-p', '--model', 'gpt-5', '--force', '--output-format', 'stream-json', $prompt)
$plainModel = @(Get-CursorAdapterLaunchArguments -UseForceApply $false -ShortPrompt $prompt -IntakeModel 'claude-opus-5-5-medium')
$plainExpect = @('-p', '--model', 'claude-opus-5-5-medium', '--output-format', 'stream-json', $prompt)
$shapeGood = Test-CursorAdapterIntakeModel -Value 'not-a-model-zz'
$shapeNamed = Test-CursorAdapterIntakeModel -Value 'claude-opus-5-5-medium'
$shapeBad = Test-CursorAdapterIntakeModel -Value 'bad model'
$injKeep = Test-CursorAdapterForbiddenInjection -Node @{ intake_model = 'gpt-5'; job_id = 'x' }
$injModel = Test-CursorAdapterForbiddenInjection -Node @{ model = 'gpt-5' }
$modelJob = "type: agent_task_poc`r`nintake_model: gpt-5`r`n`r`n# body stays`r`n"
$modelBundle = Get-CursorAdapterTaskPromptForLaunch -Task @{
    job_id = 'JOB-CURSOR-AGENT-ADAPTER-MVP-001'
    attempt_id = 'val-model-001'
    edit_scope = @{ allow_paths = @('docs/fixtures/agent-adapter/cursor-nonui-smoke.md') }
} -JobText $modelJob -AllowPaths @('docs/fixtures/agent-adapter/cursor-nonui-smoke.md') -RepoRoot $repo
if ((& $joinArg $forceGot) -ceq (& $joinArg $forceToday) -and (& $joinArg $plainGot) -ceq (& $joinArg $plainToday) `
        -and (& $joinArg $forceModel) -ceq (& $joinArg $forceExpect) -and (& $joinArg $plainModel) -ceq (& $joinArg $plainExpect) `
        -and [bool]$shapeGood.Ok -and [string]$shapeGood.Model -eq 'not-a-model-zz' `
        -and [bool]$shapeNamed.Ok -and [string]$shapeNamed.Model -eq 'claude-opus-5-5-medium' `
        -and -not [bool]$shapeBad.Ok -and [string]$shapeBad.Reason -eq 'MODEL_NOT_ALLOWED' `
        -and [bool]$injKeep.Ok -and -not [bool]$injModel.Ok `
        -and [bool]$modelBundle.Ok -and [string]$modelBundle.Prompt -match 'body stays' -and [string]$modelBundle.Prompt -notmatch 'intake_model') {
    Write-Val 'VAL_INTAKE_MODEL_ARGV=PASS'
}
else {
    Write-Val 'VAL_INTAKE_MODEL_ARGV=FAIL'
    $fail++
}

Write-Val ("CURSOR_ADAPTER_LOCAL_VALIDATION_FAILS={0}" -f $fail)
if ($fail -eq 0) {
    Write-Val 'CURSOR_ADAPTER_LOCAL_VALIDATION=PASS'
    exit 0
}
Write-Val 'CURSOR_ADAPTER_LOCAL_VALIDATION=FAIL'
exit 1
