<#
.SYNOPSIS
  Pipeline Job Intake / wake-up helpers (dot-source only).

.DESCRIPTION
  Authoritative poll: fetch/detect eligible jobs/inbox Jobs → enqueue Agent Task START_TASK.
  Wake-up hint: non-authoritative 'check origin' only; never executable authority.
  Does NOT invoke Cursor CLI, Typed finalize, or Telegram approval keyboards.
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
    throw 'RepoBindingCommon must be available before JobIntakeCommon'
}
$fixedOpDir = $PSScriptRoot
if ([string]::IsNullOrWhiteSpace($fixedOpDir) -and $MyInvocation.MyCommand.Path) {
    $fixedOpDir = Split-Path -Parent $MyInvocation.MyCommand.Path
}
if (-not [string]::IsNullOrWhiteSpace($fixedOpDir)) {
    $fixedOp = Join-Path $fixedOpDir 'RegisteredOperationCommon.ps1'
    if (Test-Path -LiteralPath $fixedOp) { . $fixedOp }
    $extWs = Join-Path $fixedOpDir 'ExternalWorkspaceCommon.ps1'
    if (Test-Path -LiteralPath $extWs) { . $extWs }
}
$script:JobIntakeExpectedRepo = [string]$script:PipelineRepoBindingDefaultRepo
$script:JobIntakeEligibleTypes = @('implementation_poc', 'agent_task_poc', 'full_e2e_validation', 'fixed_operation_poc', 'external_workspace_poc', 'external_script_poc')
$script:JobIntakeEligibleAgents = @('gamma')
$script:JobIntakeStateOverride = ''
$script:JobIntakeFixtureInbox = ''
$script:JobIntakeSkipNetworkGit = $false
$script:JobIntakeNotifyDryRun = $false
# DISPATCH-034 fixtures: optional scriptblock (RepoRoot, JobId, Kind, Stage, Detail) → { Ok; Reason }.
$script:JobIntakeLifecycleNotifyInvoker = $null
# DISPATCH-029: fixtures / captured transport (never touch real Telegram by default in suites).
if ([string]$env:RESIDENT_DISPATCH_LIFECYCLE_NOTIFY_DRY_RUN -eq '1' `
        -or [string]$env:JOB_INTAKE_NOTIFY_DRY_RUN -eq '1') {
    $script:JobIntakeNotifyDryRun = $true
}
# LocalValidation only: inject Finalizer observe map (hashtable/OrderedDictionary) instead of live Read-FinalizerState.
$script:JobIntakeFinalizerStateOverride = $null

function Test-JobIntakeMapHasKey($Map, [string]$Key) {
    if ($null -eq $Map) { return $false }
    foreach ($k in @($Map.Keys)) {
        if ([string]$k -eq $Key) { return $true }
    }
    return $false
}

function Get-JobIntakeFinalizerObserveFields($Fstate) {
    # Accept hashtable and OrderedDictionary (Read-FinalizerState returns OrderedDictionary).
    # Fail-closed for null / non-dictionary shapes.
    $empty = [pscustomobject]@{
        Ok = $false; JobId = ''; Status = ''; Verify = $false; Commit = ''
    }
    if ($null -eq $Fstate) { return $empty }
    if ($Fstate -isnot [System.Collections.IDictionary]) { return $empty }

    $fsJob = ''
    $fsStatus = ''
    $fsVerify = $false
    $fsCommit = ''
    if (Test-JobIntakeMapHasKey -Map $Fstate -Key 'job_id') { $fsJob = [string]$Fstate['job_id'] }
    if (Test-JobIntakeMapHasKey -Map $Fstate -Key 'status') { $fsStatus = [string]$Fstate['status'] }
    if (Test-JobIntakeMapHasKey -Map $Fstate -Key 'verify_ok') {
        $fsVerify = ($Fstate['verify_ok'] -eq $true) -or ([string]$Fstate['verify_ok'] -eq 'True')
    }
    if (Test-JobIntakeMapHasKey -Map $Fstate -Key 'created_commit_sha') {
        $fsCommit = [string]$Fstate['created_commit_sha']
    }

    return [pscustomobject]@{
        Ok = $true; JobId = $fsJob; Status = $fsStatus; Verify = $fsVerify; Commit = $fsCommit
    }
}
$script:JobIntakeNotifyCaptureDir = ''
$script:JobIntakeMaxJobsPerCycle = 1
$script:JobIntakeSelfProofJobId = 'JOB-INTAKE-WAKEUP-001'

function Get-JobIntakeRoot([string]$RepoRoot) {
    if (-not [string]::IsNullOrWhiteSpace($script:JobIntakeStateOverride)) {
        return $script:JobIntakeStateOverride
    }
    $envO = [string]$env:JOB_INTAKE_STATE_OVERRIDE
    if (-not [string]::IsNullOrWhiteSpace($envO)) { return $envO }
    return (Join-Path $RepoRoot '.pipeline-local\job-intake')
}

function Initialize-JobIntakeStore([string]$RepoRoot) {
    $root = Get-JobIntakeRoot $RepoRoot
    foreach ($leaf in @('', 'jobs')) {
        $d = if ($leaf -eq '') { $root } else { Join-Path $root $leaf }
        if (-not (Test-Path -LiteralPath $d)) {
            New-Item -ItemType Directory -Force -Path $d | Out-Null
        }
    }
    return $root
}

function Get-JobIntakeStatePath([string]$RepoRoot) {
    return (Join-Path (Get-JobIntakeRoot $RepoRoot) 'state.json')
}

function Get-JobIntakeJobStatePath([string]$RepoRoot, [string]$JobId) {
    $safe = ($JobId -replace '[^A-Za-z0-9._-]', '_')
    return (Join-Path (Get-JobIntakeRoot $RepoRoot) ('jobs\' + $safe + '.json'))
}

function Get-JobIntakeWakeHintPath([string]$RepoRoot) {
    return (Join-Path (Get-JobIntakeRoot $RepoRoot) 'wake-hint.json')
}

function Protect-JobIntakeSecrets([string]$Text) {
    if ($null -eq $Text) { return '' }
    $botEnv = 'TELEGRAM_' + 'BOT_TOKEN'
    $chatEnv = 'TELEGRAM_' + 'CHAT_ID'
    $eq = [string][char]61
    $s = [string]$Text
    $s = $s -replace '(?i)bot\d{6,}:[A-Za-z0-9_-]{20,}', '[REDACTED_BOT_TOKEN]'
    $s = $s -replace ('(?i)' + [regex]::Escape($botEnv) + '\s*=\s*\S+'), ($botEnv + $eq + '[REDACTED]')
    $s = $s -replace ('(?i)' + [regex]::Escape($chatEnv) + '\s*=\s*\S+'), ($chatEnv + $eq + '[REDACTED]')
    $s = $s -replace '(?i)(CURSOR_API_KEY|OPENAI_API_KEY|GH_TOKEN|GITHUB_TOKEN)\s*=\s*\S+', '[REDACTED_ENV]'
    return $s
}

function Read-JobIntakeJsonFile([string]$Path) {
    if (-not (Test-Path -LiteralPath $Path)) { return $null }
    try {
        return (Get-Content -LiteralPath $Path -Raw -Encoding UTF8 | ConvertFrom-Json)
    }
    catch { return $null }
}

function Save-JobIntakeJsonFile([string]$Path, [hashtable]$Payload) {
    $dir = Split-Path -Parent $Path
    if (-not (Test-Path -LiteralPath $dir)) {
        New-Item -ItemType Directory -Force -Path $dir | Out-Null
    }
    $json = Protect-JobIntakeSecrets (($Payload | ConvertTo-Json -Depth 10))
    $tmp = $Path + '.tmp'
    $utf8 = New-Object System.Text.UTF8Encoding $false
    [System.IO.File]::WriteAllText($tmp, $json + "`n", $utf8)
    Move-Item -LiteralPath $tmp -Destination $Path -Force
}

function Read-JobIntakeGlobalState([string]$RepoRoot) {
    Initialize-JobIntakeStore $RepoRoot | Out-Null
    $obj = Read-JobIntakeJsonFile (Get-JobIntakeStatePath $RepoRoot)
    if ($null -eq $obj) {
        return [ordered]@{
            schema_version     = 1
            last_origin_sha    = ''
            last_cycle_at      = ''
            last_status        = 'IDLE'
            last_reason        = ''
            last_job_id        = ''
            last_request_id    = ''
            wake_hints_consumed = 0
        }
    }
    $h = [ordered]@{}
    foreach ($p in $obj.PSObject.Properties) { $h[$p.Name] = $p.Value }
    return $h
}

function Save-JobIntakeGlobalState([string]$RepoRoot, [hashtable]$State) {
    $State['updated_at'] = (Get-Date).ToString('o')
    Save-JobIntakeJsonFile -Path (Get-JobIntakeStatePath $RepoRoot) -Payload $State
}

function Read-JobIntakeJobRecord([string]$RepoRoot, [string]$JobId) {
    return (Read-JobIntakeJsonFile (Get-JobIntakeJobStatePath -RepoRoot $RepoRoot -JobId $JobId))
}

function Save-JobIntakeJobRecord([string]$RepoRoot, [string]$JobId, [hashtable]$Rec) {
    $Rec['updated_at'] = (Get-Date).ToString('o')
    Save-JobIntakeJsonFile -Path (Get-JobIntakeJobStatePath -RepoRoot $RepoRoot -JobId $JobId) -Payload $Rec
}

function Get-JobIntakeFrontMatterMap([string]$Content) {
    $map = @{}
    $body = $Content
    if ($Content -match '(?s)\A---\r?\n(.*?)\r?\n---\r?\n?(.*)\z') {
        $fm = $Matches[1]
        $body = $Matches[2]
        foreach ($line in ($fm -split '\r?\n')) {
            if ($line -match '^\s*([A-Za-z0-9_]+)\s*:\s*(.*?)\s*$') {
                $map[$Matches[1]] = $Matches[2].Trim().Trim('"').Trim("'")
            }
        }
    }
    return [pscustomobject]@{ Map = $map; Body = $body; HasFrontMatter = ($map.Count -gt 0) }
}

function Test-JobIntakeForbiddenBinding([hashtable]$Map, [string]$Raw) {
    foreach ($k in @($Map.Keys)) {
        if ($k -match '(?i)^(command|shell|argv|executable|executable_path|script_path|cwd_override|cursor_api_key|finalize_apply|git_push)$') {
            return [pscustomobject]@{ Ok = $false; Reason = 'FORBIDDEN_FIELD' }
        }
        $v = [string]$Map[$k]
        $iexName = 'Invoke' + '-' + 'Expression'
        if ($v -match ('(?i)\b(cmd\.exe|powershell\.exe|/c\s+|' + [regex]::Escape($iexName) + ')\b')) {
            return [pscustomobject]@{ Ok = $false; Reason = 'FORBIDDEN_FIELD' }
        }
    }
    if ($Raw -match '(?i)(?m)^\s*(command|shell|argv|executable)\s*:') {
        return [pscustomobject]@{ Ok = $false; Reason = 'FORBIDDEN_FIELD' }
    }
    return [pscustomobject]@{ Ok = $true; Reason = '' }
}

function Test-DispatchPublicationField {
    <# DISPATCH-076. Absent and 'auto' publish. 'hold' parks. Anything else is invalid. #>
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

function Test-DispatchIntakeModel {
    <# DISPATCH-063. intake_model is optional. A cursor_cli_v1 paper may name any well-formed value. The CLI decides availability. #>
    param([hashtable]$Map, [string]$PreferredAdapter)
    if ($null -eq $Map -or -not $Map.ContainsKey('intake_model')) {
        return [pscustomobject]@{ Ok = $true; Reason = ''; Model = '' }
    }
    if (-not (Get-Command Test-CursorAdapterPaperIntakeModel -ErrorAction SilentlyContinue)) {
        $cursor = Join-Path $PSScriptRoot 'agent-adapters\cursor\CursorAgentAdapterCommon.ps1'
        if (Test-Path -LiteralPath $cursor) { . $cursor }
    }
    if (-not (Get-Command Test-CursorAdapterPaperIntakeModel -ErrorAction SilentlyContinue)) {
        return [pscustomobject]@{ Ok = $false; Reason = 'MODEL_NOT_ALLOWED'; Model = '' }
    }
    return (Test-CursorAdapterPaperIntakeModel -Map $Map -RunsCursorAdapter:($PreferredAdapter -ceq 'cursor_cli_v1'))
}

function Parse-JobIntakeAllowPaths([string]$Raw) {
    <#
      Canonical form only: single-line comma-separated tokens.
      Example: intake_allow_paths: docs/a.md, docs/b.md
      YAML list / empty / bracket forms are rejected upstream (BAD_INTAKE_ALLOW_PATHS_FORM).
    #>
    if ([string]::IsNullOrWhiteSpace($Raw)) { return @() }
    if ($Raw -match '[\r\n]' -or $Raw -match '^\s*-\s+' -or $Raw -match '^\s*\[') {
        return @()
    }
    $parts = @($Raw -split ',' | ForEach-Object { $_.Trim() } | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
    return $parts
}

function Test-JobIntakeAllowPathsForm([string]$RawContent, [hashtable]$Map) {
    # Non-canonical YAML list block: "intake_allow_paths:" alone then "- path" lines.
    if ($RawContent -match '(?m)^\s*intake_allow_paths\s*:\s*\r?\n\s*-\s+') {
        return [pscustomobject]@{ Ok = $false; Reason = 'BAD_INTAKE_ALLOW_PATHS_FORM' }
    }
    if ($RawContent -match '(?m)^\s*intake_allow_paths\s*:\s*$') {
        return [pscustomobject]@{ Ok = $false; Reason = 'BAD_INTAKE_ALLOW_PATHS_FORM' }
    }
    if ($Map.ContainsKey('intake_allow_paths')) {
        $raw = [string]$Map['intake_allow_paths']
        if ($raw -match '[\|;]' -or $raw -match '^\s*\[' -or $raw -match '^\s*-') {
            return [pscustomobject]@{ Ok = $false; Reason = 'BAD_INTAKE_ALLOW_PATHS_FORM' }
        }
    }
    return [pscustomobject]@{ Ok = $true; Reason = '' }
}

function Get-JobIntakeSelfProofPath([string]$RepoRoot) {
    return (Join-Path (Get-JobIntakeRoot $RepoRoot) 'self-proof.json')
}

function Read-JobIntakeSelfProof([string]$RepoRoot) {
    return (Read-JobIntakeJsonFile (Get-JobIntakeSelfProofPath $RepoRoot))
}

function Test-JobIntakeSelfProofGate {
    param(
        [string]$RepoRoot,
        [string]$JobId,
        [string]$ContentSha256
    )
    <#
      Sub-PC operator gate only (under .pipeline-local, not git). Not remote/Telegram authority.
      Lets JOB-INTAKE-WAKEUP-001's canonical origin content be intaked for live proof without
      Cursor-side git push. New remote Jobs still require Finalizer/Alpha on origin/main.
    #>
    $sp = Read-JobIntakeSelfProof $RepoRoot
    if ($null -eq $sp) {
        return [pscustomobject]@{ Ok = $false; Reason = 'SELF_PROOF_ABSENT' }
    }
    $enabled = $false
    if ($null -ne $sp.PSObject.Properties['enabled']) {
        $enabled = ($sp.enabled -eq $true) -or ([string]$sp.enabled -eq 'True')
    }
    if (-not $enabled) {
        return [pscustomobject]@{ Ok = $false; Reason = 'SELF_PROOF_DISABLED' }
    }
    $spJob = ''
    if ($null -ne $sp.PSObject.Properties['job_id']) { $spJob = [string]$sp.job_id }
    if ($spJob -ne $JobId -or $JobId -ne $script:JobIntakeSelfProofJobId) {
        return [pscustomobject]@{ Ok = $false; Reason = 'SELF_PROOF_JOB_MISMATCH' }
    }
    $bound = ''
    if ($null -ne $sp.PSObject.Properties['bound_content_sha256']) { $bound = [string]$sp.bound_content_sha256 }
    if ([string]::IsNullOrWhiteSpace($bound) -or $bound.ToLowerInvariant() -ne $ContentSha256.ToLowerInvariant()) {
        return [pscustomobject]@{ Ok = $false; Reason = 'SELF_PROOF_HASH_MISMATCH' }
    }
    $paths = @()
    if ($null -ne $sp.PSObject.Properties['allow_paths']) {
        $paths = @($sp.allow_paths | ForEach-Object { [string]$_ })
    }
    if (@($paths).Count -lt 1) { $paths = @('docs/fixtures/job-intake/smoke.md') }
    foreach ($p in $paths) {
        $tok = Test-AllowPathToken -Token (Normalize-AllowPathToken $p)
        if (-not $tok.Ok) {
            return [pscustomobject]@{ Ok = $false; Reason = 'SELF_PROOF_BAD_PATH' }
        }
    }
    $pref = 'fixture_v1'
    if ($null -ne $sp.PSObject.Properties['preferred_adapter'] -and -not [string]::IsNullOrWhiteSpace([string]$sp.preferred_adapter)) {
        $pref = [string]$sp.preferred_adapter
    }
    if ($pref -notin @('fixture_v1', 'cursor_cli_v1')) {
        return [pscustomobject]@{ Ok = $false; Reason = 'SELF_PROOF_BAD_ADAPTER' }
    }
    return [pscustomobject]@{
        Ok = $true
        Reason = 'SELF_PROOF'
        AllowPaths = $paths
        PreferredAdapter = $pref
    }
}

function Test-JobIntakeEligibility {
    param(
        [string]$JobId,
        [string]$RelPath,
        [hashtable]$Map,
        [string]$RawContent,
        [string]$RepoRoot = '',
        [string]$ContentSha256 = ''
    )
    $stem = [System.IO.Path]::GetFileNameWithoutExtension($RelPath)
    if ($JobId -ne $stem) {
        return [pscustomobject]@{ Ok = $false; Reason = 'JOB_ID_FILENAME_MISMATCH'; Eligible = $false }
    }
    foreach ($req in @('job_id', 'created_at', 'created_by', 'target_agent', 'type')) {
        if (-not $Map.ContainsKey($req) -or [string]::IsNullOrWhiteSpace([string]$Map[$req])) {
            return [pscustomobject]@{ Ok = $false; Reason = 'MALFORMED_FRONT_MATTER'; Eligible = $false }
        }
    }
    if ([string]$Map['job_id'] -ne $JobId) {
        return [pscustomobject]@{ Ok = $false; Reason = 'JOB_ID_MISMATCH'; Eligible = $false }
    }
    $forbid = Test-JobIntakeForbiddenBinding -Map $Map -Raw $RawContent
    if (-not $forbid.Ok) {
        return [pscustomobject]@{ Ok = $false; Reason = $forbid.Reason; Eligible = $false }
    }
    $form = Test-JobIntakeAllowPathsForm -RawContent $RawContent -Map $Map
    if (-not $form.Ok) {
        return [pscustomobject]@{ Ok = $false; Reason = $form.Reason; Eligible = $false }
    }
    $agent = [string]$Map['target_agent']
    $type = [string]$Map['type']
    if ($script:JobIntakeEligibleAgents -notcontains $agent) {
        return [pscustomobject]@{ Ok = $true; Reason = 'UNSUPPORTED_TARGET_AGENT'; Eligible = $false }
    }
    if ($script:JobIntakeEligibleTypes -notcontains $type) {
        return [pscustomobject]@{ Ok = $true; Reason = 'UNSUPPORTED_JOB_TYPE'; Eligible = $false }
    }
    if ($type -ne 'external_workspace_poc' -and $type -ne 'external_script_poc' -and $null -ne $Map -and $Map.ContainsKey('external_workspace') -and -not [string]::IsNullOrWhiteSpace([string]$Map['external_workspace'])) {
        return [pscustomobject]@{ Ok = $false; Reason = 'EXTERNAL_WORKSPACE_FIELD_NOT_APPLICABLE'; Eligible = $false }
    }
    if ($type -eq 'fixed_operation_poc') {
        if (-not (Get-Command Test-FixedOperationIntake -ErrorAction SilentlyContinue)) {
            return [pscustomobject]@{ Ok = $false; Reason = 'OP_CATALOG_HELPER_MISSING'; Eligible = $false }
        }
        $fixed = Test-FixedOperationIntake -Map $Map -RepoRoot $RepoRoot
        if (-not $fixed.Ok) {
            return [pscustomobject]@{ Ok = $false; Reason = [string]$fixed.Reason; Eligible = $false }
        }
        return [pscustomobject]@{
            Ok = $true; Reason = ''; Eligible = $true
            AllowPaths = [string[]](Get-FixedOperationList $fixed.AllowPaths)
            TargetAgent = $agent
            Type = $type
            PreferredAdapter = [string]$fixed.PreferredAdapter
            SelfProof = $false
            Operation = [string]$fixed.Operation
            OperationArgsRaw = [string]$fixed.OperationArgsRaw
        }
    }
    if ($type -eq 'external_workspace_poc') {
        if (-not (Get-Command Test-ExternalWorkspaceIntake -ErrorAction SilentlyContinue)) {
            return [pscustomobject]@{ Ok = $false; Reason = 'EXTERNAL_WORKSPACE_HELPER_MISSING'; Eligible = $false }
        }
        $ext = Test-ExternalWorkspaceIntake -Map $Map -RepoRoot $RepoRoot -RawContent $RawContent
        if (-not $ext.Ok) {
            return [pscustomobject]@{ Ok = $false; Reason = [string]$ext.Reason; Eligible = $false }
        }
        return [pscustomobject]@{
            Ok = $true; Reason = ''; Eligible = $true
            AllowPaths = [string[]]@($ext.AllowPaths)
            ExternalAllowPaths = [string[]]@($ext.ExternalAllowPaths)
            TargetAgent = $agent
            Type = $type
            PreferredAdapter = [string]$ext.PreferredAdapter
            SelfProof = $false
        }
    }
    if ($type -eq 'external_script_poc') {
        if (-not (Get-Command Test-ExternalScriptIntake -ErrorAction SilentlyContinue)) {
            return [pscustomobject]@{ Ok = $false; Reason = 'EXTERNAL_WORKSPACE_HELPER_MISSING'; Eligible = $false }
        }
        $xs = Test-ExternalScriptIntake -Map $Map -RepoRoot $RepoRoot -RawContent $RawContent
        if (-not $xs.Ok) {
            return [pscustomobject]@{ Ok = $false; Reason = [string]$xs.Reason; Eligible = $false }
        }
        return [pscustomobject]@{
            Ok = $true; Reason = ''; Eligible = $true
            AllowPaths = [string[]]@($xs.AllowPaths)
            ExternalAllowPaths = [string[]]@($xs.ExternalAllowPaths)
            TargetAgent = $agent
            Type = $type
            PreferredAdapter = ''
            SelfProof = $false
            ScriptRelPath = [string]$xs.ScriptRel
            ScriptSha256 = [string]$xs.ScriptSha256
        }
    }
    if ($type -eq 'agent_task_poc') {
        $pubAgent = Test-DispatchPublicationField -Map $Map
        if (-not $pubAgent.Ok) {
            return [pscustomobject]@{ Ok = $false; Reason = [string]$pubAgent.Reason; Eligible = $false }
        }
    }
    $paths = Parse-JobIntakeAllowPaths ([string]$Map['intake_allow_paths'])
    $pref = ''
    if ($Map.ContainsKey('intake_preferred_adapter')) {
        $pref = [string]$Map['intake_preferred_adapter']
        if (-not [string]::IsNullOrWhiteSpace($pref) -and $pref -notin @('fixture_v1', 'cursor_cli_v1')) {
            return [pscustomobject]@{ Ok = $false; Reason = 'BAD_PREFERRED_ADAPTER'; Eligible = $false }
        }
    }
    $modelChk = Test-DispatchIntakeModel -Map $Map -PreferredAdapter $pref
    if (-not $modelChk.Ok) {
        return [pscustomobject]@{ Ok = $false; Reason = [string]$modelChk.Reason; Eligible = $false }
    }
    if (@($paths).Count -lt 1) {
        # full_e2e_validation: intake_allow_paths is mandatory; never infer paths from body/self-proof.
        if ($type -eq 'full_e2e_validation') {
            return [pscustomobject]@{ Ok = $false; Reason = 'MISSING_INTAKE_ALLOW_PATHS'; Eligible = $false }
        }
        if (-not [string]::IsNullOrWhiteSpace($RepoRoot) -and -not [string]::IsNullOrWhiteSpace($ContentSha256)) {
            $gate = Test-JobIntakeSelfProofGate -RepoRoot $RepoRoot -JobId $JobId -ContentSha256 $ContentSha256
            if ($gate.Ok) {
                if (-not [string]::IsNullOrWhiteSpace([string]$modelChk.Model) -and [string]$gate.PreferredAdapter -cne 'cursor_cli_v1') {
                    return [pscustomobject]@{ Ok = $false; Reason = 'MODEL_NOT_ALLOWED'; Eligible = $false }
                }
                return [pscustomobject]@{
                    Ok       = $true
                    Reason   = 'SELF_PROOF'
                    Eligible = $true
                    AllowPaths = @($gate.AllowPaths)
                    TargetAgent = $agent
                    Type = $type
                    PreferredAdapter = [string]$gate.PreferredAdapter
                    SelfProof = $true
                    IntakeModel = [string]$modelChk.Model
                }
            }
        }
        return [pscustomobject]@{ Ok = $false; Reason = 'MISSING_INTAKE_ALLOW_PATHS'; Eligible = $false }
    }
    foreach ($p in $paths) {
        $tok = Test-AllowPathToken -Token (Normalize-AllowPathToken $p)
        if (-not $tok.Ok) {
            return [pscustomobject]@{ Ok = $false; Reason = 'BAD_INTAKE_ALLOW_PATH'; Eligible = $false }
        }
    }
    return [pscustomobject]@{
        Ok       = $true
        Reason   = ''
        Eligible = $true
        AllowPaths = $paths
        TargetAgent = $agent
        Type = $type
        PreferredAdapter = $pref
        SelfProof = $false
        IntakeModel = [string]$modelChk.Model
    }
}

function Resolve-JobIntakeExpectedRepo {
    param([Parameter(Mandatory = $true)][string]$RepoRoot)
    if (-not (Get-Command Get-PipelineRepoBinding -ErrorAction SilentlyContinue)) {
        return [pscustomobject]@{ Ok = $false; Repo = ''; Reason = 'BINDING_HELPER_MISSING' }
    }
    $bind = Get-PipelineRepoBinding -RepoRoot $RepoRoot
    if (-not $bind.Ok) {
        return [pscustomobject]@{ Ok = $false; Repo = ''; Reason = $bind.Reason }
    }
    $script:JobIntakeExpectedRepo = [string]$bind.Repo
    return [pscustomobject]@{ Ok = $true; Repo = [string]$bind.Repo; Reason = ''; Source = [string]$bind.Source }
}

function Test-JobIntakeRepoIdentity {
    param([Parameter(Mandatory = $true)][string]$RepoRoot)
    $bind = Resolve-JobIntakeExpectedRepo -RepoRoot $RepoRoot
    if (-not $bind.Ok) {
        return [pscustomobject]@{ Ok = $false; Reason = ('BINDING_' + $bind.Reason) }
    }
    if (-not (Get-Command Get-FinalizerRepoIdentity -ErrorAction SilentlyContinue)) {
        return [pscustomobject]@{ Ok = $false; Reason = 'IDENTITY_HELPER_MISSING' }
    }
    $id = Get-FinalizerRepoIdentity -RepoRoot $RepoRoot
    if (-not $id.Ok -or [string]$id.Identity -ne [string]$bind.Repo) {
        return [pscustomobject]@{ Ok = $false; Reason = 'REPO_IDENTITY_MISMATCH' }
    }
    return [pscustomobject]@{ Ok = $true; Reason = ''; Identity = [string]$id.Identity }
}

function Write-JobIntakeWakeHint {
    param(
        [string]$RepoRoot,
        [string]$Hint = 'check_origin',
        [string]$JobId = ''
    )
    Initialize-JobIntakeStore $RepoRoot | Out-Null
    if ($Hint -notin @('check_origin', 'check_job')) {
        return [pscustomobject]@{ Ok = $false; Reason = 'BAD_HINT' }
    }
    $bind = Resolve-JobIntakeExpectedRepo -RepoRoot $RepoRoot
    if (-not $bind.Ok) {
        return [pscustomobject]@{ Ok = $false; Reason = ('BINDING_' + $bind.Reason) }
    }
    $payload = [ordered]@{
        schema_version = 1
        hint           = $Hint
        job_id         = $JobId
        repo           = [string]$bind.Repo
        created_at     = (Get-Date).ToString('o')
    }
    Save-JobIntakeJsonFile -Path (Get-JobIntakeWakeHintPath $RepoRoot) -Payload $payload
    return [pscustomobject]@{ Ok = $true; Reason = '' }
}

function Consume-JobIntakeWakeHint([string]$RepoRoot) {
    $path = Get-JobIntakeWakeHintPath $RepoRoot
    if (-not (Test-Path -LiteralPath $path)) {
        return [pscustomobject]@{ Present = $false; ForcePoll = $false; JobId = ''; Reason = 'NONE' }
    }
    $obj = Read-JobIntakeJsonFile $path
    try { Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue } catch { }
    if ($null -eq $obj) {
        return [pscustomobject]@{ Present = $true; ForcePoll = $true; JobId = ''; Reason = 'MALFORMED_HINT_CONSUMED' }
    }
    $hint = [string]$obj.hint
    $jid = ''
    if ($null -ne $obj.PSObject.Properties['job_id']) { $jid = [string]$obj.job_id }
    # Spoofed/stale/unknown hints still force a poll — never execute payload.
    $force = $true
    if ($hint -notin @('check_origin', 'check_job', '')) { $force = $true }
    return [pscustomobject]@{ Present = $true; ForcePoll = $force; JobId = $jid; Reason = 'CONSUMED' }
}

function Sync-JobIntakeOrigin {
    param([string]$RepoRoot)
    if ($script:JobIntakeSkipNetworkGit -or -not [string]::IsNullOrWhiteSpace($script:JobIntakeFixtureInbox)) {
        return [pscustomobject]@{
            Ok = $true; Reason = 'FIXTURE_MODE'; OriginSha = 'fixture'; FfMerged = $false; Dirty = $false
        }
    }
    $fetch = Invoke-FinalizerGit -RepoRoot $RepoRoot -GitArgs @('fetch', 'origin', 'main')
    if ($fetch.ExitCode -ne 0) {
        return [pscustomobject]@{ Ok = $false; Reason = 'FETCH_FAILED'; OriginSha = ''; FfMerged = $false; Dirty = $false }
    }
    $origin = Invoke-FinalizerGit -RepoRoot $RepoRoot -GitArgs @('rev-parse', 'origin/main')
    if ($origin.ExitCode -ne 0 -or [string]::IsNullOrWhiteSpace($origin.Text)) {
        return [pscustomobject]@{ Ok = $false; Reason = 'ORIGIN_SHA_MISSING'; OriginSha = ''; FfMerged = $false; Dirty = $false }
    }
    $originSha = $origin.Text.Trim()
    $st = Invoke-FinalizerGit -RepoRoot $RepoRoot -GitArgs @('status', '--porcelain', '-uall')
    $dirty = ($st.ExitCode -eq 0 -and -not [string]::IsNullOrWhiteSpace($st.Text))
    $head = Invoke-FinalizerGit -RepoRoot $RepoRoot -GitArgs @('rev-parse', 'HEAD')
    $headSha = $head.Text.Trim()
    if ($headSha -eq $originSha) {
        # Even if dirty, tip scan + disk SHA match gate still apply at enqueue.
        return [pscustomobject]@{
            Ok = $true; Reason = $(if ($dirty) { 'DIRTY_TIP_MATCH' } else { '' })
            OriginSha = $originSha; FfMerged = $false; Dirty = $dirty
        }
    }
    if ($dirty) {
        # Do not merge/reset when dirty. Poll may still intake Jobs whose on-disk
        # content already matches origin/main tip (authoritative content hash gate).
        return [pscustomobject]@{
            Ok = $true; Reason = 'DIRTY_SKIP_FF'; OriginSha = $originSha; FfMerged = $false; Dirty = $true
        }
    }
    $anc = Invoke-FinalizerGit -RepoRoot $RepoRoot -GitArgs @('merge-base', '--is-ancestor', 'HEAD', 'origin/main')
    if ($anc.ExitCode -ne 0) {
        return [pscustomobject]@{ Ok = $false; Reason = 'NON_FF'; OriginSha = $originSha; FfMerged = $false; Dirty = $false }
    }
    $merge = Invoke-FinalizerGit -RepoRoot $RepoRoot -GitArgs @('merge', '--ff-only', 'origin/main')
    if ($merge.ExitCode -ne 0) {
        return [pscustomobject]@{ Ok = $false; Reason = 'FF_MERGE_FAILED'; OriginSha = $originSha; FfMerged = $false; Dirty = $false }
    }
    return [pscustomobject]@{ Ok = $true; Reason = ''; OriginSha = $originSha; FfMerged = $true; Dirty = $false }
}

function Get-JobIntakeCanonicalJobTexts {
    param([string]$RepoRoot)
    $list = @()
    if (-not [string]::IsNullOrWhiteSpace($script:JobIntakeFixtureInbox)) {
        $dir = $script:JobIntakeFixtureInbox
        if (-not (Test-Path -LiteralPath $dir)) { return @() }
        foreach ($f in @(Get-ChildItem -LiteralPath $dir -Filter '*.md' -File)) {
            $rel = ('jobs/inbox/' + $f.Name)
            $raw = Get-Content -LiteralPath $f.FullName -Raw -Encoding UTF8
            $list += , [pscustomobject]@{ RelPath = $rel; Content = $raw; JobId = [IO.Path]::GetFileNameWithoutExtension($f.Name) }
        }
        return $list
    }
    $ls = Invoke-FinalizerGit -RepoRoot $RepoRoot -GitArgs @('ls-tree', '-r', '--name-only', 'origin/main', '--', 'jobs/inbox/')
    if ($ls.ExitCode -ne 0 -or [string]::IsNullOrWhiteSpace($ls.Text)) { return @() }
    foreach ($rel in @($ls.Text -split '\r?\n' | Where-Object { $_ -match '\.md$' })) {
        $relUnix = ($rel -replace '\\', '/')
        $jid = [IO.Path]::GetFileNameWithoutExtension($relUnix)
        $diskPath = Join-Path $RepoRoot ($relUnix -replace '/', [IO.Path]::DirectorySeparatorChar.ToString())
        $content = $null
        # Prefer on-disk bytes when git blob matches origin tip so job_sha256 == Get-LiveJobInboxSha256.
        if (Test-Path -LiteralPath $diskPath) {
            $oBlob = Invoke-FinalizerGit -RepoRoot $RepoRoot -GitArgs @('rev-parse', ('origin/main:' + $relUnix))
            $wBlob = Invoke-FinalizerGit -RepoRoot $RepoRoot -GitArgs @('hash-object', $diskPath)
            if ($oBlob.ExitCode -eq 0 -and $wBlob.ExitCode -eq 0 `
                    -and $oBlob.Text.Trim() -eq $wBlob.Text.Trim()) {
                $content = Get-Content -LiteralPath $diskPath -Raw -Encoding UTF8
            }
        }
        if ($null -eq $content) {
            $show = Invoke-FinalizerGit -RepoRoot $RepoRoot -GitArgs @('show', ('origin/main:' + $relUnix))
            if ($show.ExitCode -ne 0) { continue }
            $content = $show.Text
        }
        $list += , [pscustomobject]@{ RelPath = $relUnix; Content = $content; JobId = $jid }
    }
    return $list
}

function New-JobIntakeStartTaskJson {
    param(
        [string]$RepoRoot,
        [string]$JobId,
        [string]$JobSha,
        [string]$RequestId,
        [string]$AttemptId,
        [string[]]$AllowPaths,
        [int]$TimeoutSec = 600,
        [string]$PreferredAdapter = '',
        [string]$IntakeModel = ''
    )
    $obj = [ordered]@{
        schema_version    = 1
        operation         = 'START_TASK'
        operation_version = 1
        request_id        = $RequestId
        correlation_id    = [guid]::NewGuid().ToString('n')
        job_id            = $JobId
        attempt_id        = $AttemptId
        repo              = $script:JobIntakeExpectedRepo
        workspace_ref     = $RepoRoot
        job_source_rel    = ('jobs/inbox/' + $JobId + '.md')
        job_sha256        = $JobSha
        capability_class  = 'bounded_edit'
        edit_scope        = @{ allow_paths = @($AllowPaths) }
        timeout_sec       = $TimeoutSec
    }
    $rb = Resolve-JobIntakeExpectedRepo -RepoRoot $RepoRoot
    if ($rb.Ok) { $obj['repo'] = [string]$rb.Repo }
    if (-not [string]::IsNullOrWhiteSpace($PreferredAdapter)) {
        if ($PreferredAdapter -notin @('fixture_v1', 'cursor_cli_v1')) {
            # caller must pre-validate; omit invalid
        }
        else {
            $obj['preferred_adapter_id'] = $PreferredAdapter
        }
    }
    if (-not [string]::IsNullOrWhiteSpace($IntakeModel)) { $obj['intake_model'] = $IntakeModel }
    return ($obj | ConvertTo-Json -Depth 8)
}

function Enqueue-JobIntakeAgentTask {
    param(
        [string]$RepoRoot,
        [string]$RequestJson
    )
    Initialize-AgentTaskBridgeSpool $RepoRoot
    try { $obj = $RequestJson | ConvertFrom-Json }
    catch {
        return [pscustomobject]@{ Ok = $false; Reason = 'REQUEST_JSON_INVALID'; RequestId = ''; Path = '' }
    }
    $rid = [string]$obj.request_id
    $name = Get-AgentTaskBridgeSafeFileName $rid
    if ([string]::IsNullOrWhiteSpace($name)) {
        return [pscustomobject]@{ Ok = $false; Reason = 'BAD_REQUEST_ID'; RequestId = $rid; Path = '' }
    }
    if ([string]$obj.operation -ne 'START_TASK') {
        return [pscustomobject]@{ Ok = $false; Reason = 'UNKNOWN_OPERATION'; RequestId = $rid; Path = '' }
    }
    if ($RequestJson -match '(?i)"(command|shell|argv|executable|executable_path|script_path|cwd_override|cursor_api_key)"\s*:') {
        return [pscustomobject]@{ Ok = $false; Reason = 'FORBIDDEN_FIELD'; RequestId = $rid; Path = '' }
    }
    $pending = Get-AgentTaskBridgeRequestsDir -RepoRoot $RepoRoot -Leaf 'pending'
    $dest = Join-Path $pending $name
    if (Test-Path -LiteralPath $dest) {
        return [pscustomobject]@{ Ok = $false; Reason = 'PENDING_EXISTS'; RequestId = $rid; Path = $dest }
    }
    $tmp = $dest + '.tmp'
    $utf8 = New-Object System.Text.UTF8Encoding $false
    [System.IO.File]::WriteAllText($tmp, $RequestJson.TrimEnd() + "`n", $utf8)
    Move-Item -LiteralPath $tmp -Destination $dest -Force
    return [pscustomobject]@{ Ok = $true; Reason = ''; RequestId = $rid; Path = $dest }
}

function Test-JobIntakeExecutionGateApprovedAcked {
    <#
      DISPATCH-031 Change 2 + DISPATCH-035 Change 2: prove gate approve-ack via queue flag
      OR dedicated exec-gate-ack-<job_id>.json (same job+hash, APPROVED_ACKED).
      Returns @{ Acked = bool; Source = 'queue'|'record'|'none' }.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$RepoRoot,
        [Parameter(Mandatory = $true)][string]$JobId,
        [Parameter(Mandatory = $true)][string]$ContentSha256
    )
    $none = [pscustomobject]@{ Acked = $false; Source = 'none' }
    $jid = [string]$JobId
    $sha = ([string]$ContentSha256).ToLowerInvariant()
    if ([string]::IsNullOrWhiteSpace($jid) -or [string]::IsNullOrWhiteSpace($sha)) { return $none }

    $queueAcked = $false
    if ((Get-Command Read-GitHubResidentDispatchQueue -ErrorAction SilentlyContinue) `
            -and (Get-Command Find-GitHubResidentDispatchQueueItem -ErrorAction SilentlyContinue)) {
        try {
            $queue = Read-GitHubResidentDispatchQueue -RepoRoot $RepoRoot
            $item = Find-GitHubResidentDispatchQueueItem -Queue $queue -JobId $jid -ContentSha256 $sha
            if ($null -ne $item) {
                $ack = ''
                if ((Get-Command Get-GitHubResidentDispatchProp -ErrorAction SilentlyContinue)) {
                    $ack = [string](Get-GitHubResidentDispatchProp $item 'exec_gate_ack' '')
                }
                elseif ($null -ne $item.PSObject.Properties['exec_gate_ack']) {
                    $ack = [string]$item.exec_gate_ack
                }
                elseif ($item -is [System.Collections.IDictionary] -and $item.Contains('exec_gate_ack')) {
                    $ack = [string]$item['exec_gate_ack']
                }
                if ($ack -eq 'APPROVED_ACKED') { $queueAcked = $true }
            }
        }
        catch { }
    }
    else {
        $queuePath = Join-Path $RepoRoot '.pipeline-local\github-resident-dispatch\queue.json'
        if (Test-Path -LiteralPath $queuePath) {
            try {
                $raw = Get-Content -LiteralPath $queuePath -Raw -Encoding UTF8
                if (-not [string]::IsNullOrWhiteSpace($raw)) {
                    $obj = $raw | ConvertFrom-Json
                    foreach ($it in @($obj.items)) {
                        $itJid = [string]$it.job_id
                        $itSha = ([string]$it.content_sha256).ToLowerInvariant()
                        if ($itJid -ceq $jid -and $itSha -eq $sha `
                                -and [string]$it.exec_gate_ack -eq 'APPROVED_ACKED') {
                            $queueAcked = $true
                            break
                        }
                    }
                }
            }
            catch { }
        }
    }
    if ($queueAcked) {
        return [pscustomobject]@{ Acked = $true; Source = 'queue' }
    }

    # DISPATCH-035: dedicated record (survives queue clobber).
    $recPath = ''
    if ((Get-Command Get-GitHubResidentDispatchExecGateAckRecordPath -ErrorAction SilentlyContinue)) {
        try {
            $recPath = Get-GitHubResidentDispatchExecGateAckRecordPath -RepoRoot $RepoRoot -JobId $jid
        }
        catch { $recPath = '' }
    }
    if ([string]::IsNullOrWhiteSpace($recPath)) {
        $recPath = Join-Path $RepoRoot ('.pipeline-local\github-resident-dispatch\exec-gate-ack-{0}.json' -f $jid)
    }
    if (Test-Path -LiteralPath $recPath) {
        try {
            $recRaw = Get-Content -LiteralPath $recPath -Raw -Encoding UTF8
            if (-not [string]::IsNullOrWhiteSpace($recRaw)) {
                $rec = $recRaw | ConvertFrom-Json
                $recJid = [string]$rec.job_id
                $recSha = ([string]$rec.content_sha256).ToLowerInvariant()
                $recAck = [string]$rec.exec_gate_ack
                if ($recJid -ceq $jid -and $recSha -eq $sha -and $recAck -eq 'APPROVED_ACKED') {
                    return [pscustomobject]@{ Acked = $true; Source = 'record' }
                }
            }
        }
        catch { }
    }
    return $none
}

function Invoke-JobIntakeLifecycleNotify {
    param(
        [string]$RepoRoot,
        [string]$JobId,
        [ValidateSet('STARTED', 'COMPLETED', 'FAILED', 'BLOCKED')]
        [string]$Kind,
        [string]$Stage = '',
        [string]$Detail = ''
    )
    if (Get-Variable -Name JobIntakeLifecycleNotifyInvoker -Scope Script -ErrorAction SilentlyContinue) {
        if ($null -ne $script:JobIntakeLifecycleNotifyInvoker) {
            return (& $script:JobIntakeLifecycleNotifyInvoker $RepoRoot $JobId $Kind $Stage $Detail)
        }
    }
    $scriptPath = Join-Path $RepoRoot 'scripts\Send-TelegramLifecycleNotification.ps1'
    if (-not (Test-Path -LiteralPath $scriptPath)) {
        # Served-clone fixtures may use a temp RepoRoot without scripts/; fall back to this module's dir.
        $hereCommon = $PSScriptRoot
        if ([string]::IsNullOrWhiteSpace($hereCommon) -and $MyInvocation.MyCommand.Path) {
            $hereCommon = Split-Path -Parent $MyInvocation.MyCommand.Path
        }
        if (-not [string]::IsNullOrWhiteSpace($hereCommon)) {
            $scriptPath = Join-Path $hereCommon 'Send-TelegramLifecycleNotification.ps1'
        }
    }
    if (-not (Test-Path -LiteralPath $scriptPath)) {
        return [pscustomobject]@{ Ok = $false; Reason = 'NOTIFY_SCRIPT_MISSING' }
    }
    $args = @(
        '-NoProfile', '-ExecutionPolicy', 'Bypass',
        '-File', $scriptPath,
        '-Kind', $Kind,
        '-JobId', $JobId,
        '-Stage', $Stage,
        '-Detail', (Protect-JobIntakeSecrets $Detail)
    )
    if ($script:JobIntakeNotifyDryRun) { $args += '-DryRun' }
    if (-not [string]::IsNullOrWhiteSpace($script:JobIntakeNotifyCaptureDir)) {
        $cap = Join-Path $script:JobIntakeNotifyCaptureDir ($Kind + '-' + $JobId + '.json')
        $args += @('-CapturePath', $cap)
    }
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    $out = & powershell.exe @args 2>&1
    $code = $LASTEXITCODE
    $ErrorActionPreference = $prev
    if ($code -eq 0) {
        return [pscustomobject]@{ Ok = $true; Reason = ''; Output = (($out | ForEach-Object { "$_" }) -join "`n") }
    }
    return [pscustomobject]@{ Ok = $false; Reason = 'NOTIFY_FAILED'; Output = (($out | ForEach-Object { "$_" }) -join "`n") }
}

function Get-JobIntakeRecProp($Rec, [string]$Name, [string]$Default = '') {
    if ($null -eq $Rec) { return $Default }
    # hashtable and OrderedDictionary (Advance-JobIntakeLifecycle builds [ordered])
    if ($Rec -is [System.Collections.IDictionary]) {
        if ($Rec.Contains($Name)) { return [string]$Rec[$Name] }
        return $Default
    }
    if ($null -ne $Rec.PSObject.Properties[$Name]) {
        return [string]$Rec.$Name
    }
    return $Default
}

function Test-JobIntakeNotifiedFlag($Value) {
    # Get-JobIntakeRecProp stringifies bools; [bool]"False" is True — parse explicitly.
    return ($Value -eq $true -or [string]$Value -eq 'True' -or [string]$Value -eq 'true' -or [string]$Value -eq '1')
}

function Get-JobIntakeTerminalNotifyStageDetail($Rec, [string]$Lifecycle) {
    $agentStatus = [string](Get-JobIntakeRecProp $Rec 'agent_status')
    $agentReason = [string](Get-JobIntakeRecProp $Rec 'agent_reason')
    $intakeStatus = [string](Get-JobIntakeRecProp $Rec 'intake_status')
    $reason = [string](Get-JobIntakeRecProp $Rec 'reason')
    $apprReason = [string](Get-JobIntakeRecProp $Rec 'approval_action_reason')
    $failStage = [string](Get-JobIntakeRecProp $Rec 'post_approval_failure_stage')
    $stage = 'lifecycle'
    $detail = $reason
    if (-not [string]::IsNullOrWhiteSpace($agentStatus)) {
        $stage = 'agent'
        if (-not [string]::IsNullOrWhiteSpace($agentReason)) { $detail = $agentReason }
    }
    elseif ($failStage -eq 'execution') {
        # DISPATCH-056: post-approval execution failure, ahead of the intake_status branch.
        $stage = 'execution'
        if (-not [string]::IsNullOrWhiteSpace($reason)) { $detail = $reason }
    }
    elseif (-not [string]::IsNullOrWhiteSpace($intakeStatus) -and $intakeStatus -match 'FAIL|BLOCK|REJECT') {
        $stage = 'intake'
        if (-not [string]::IsNullOrWhiteSpace($reason)) { $detail = $reason }
    }
    elseif (-not [string]::IsNullOrWhiteSpace($apprReason)) {
        $stage = 'approval'
        $detail = $apprReason
    }
    if ([string]::IsNullOrWhiteSpace($detail)) {
        $detail = ('lifecycle=' + $Lifecycle)
    }
    $noticeIsDetail = $false
    if ($detail -eq 'AGENT_AUTH_REQUIRED' -or $reason -eq 'AGENT_AUTH_REQUIRED') {
        $detail = "AGENT_AUTH_REQUIRED. Run 'agent login' on this PC."
        $noticeIsDetail = $true
    }
    elseif ($detail -eq 'MODEL_UNAVAILABLE' -or $reason -eq 'MODEL_UNAVAILABLE') {
        $notice = [string](Get-JobIntakeRecProp $Rec 'failure_notice')
        if (-not [string]::IsNullOrWhiteSpace($notice)) {
            $detail = $notice.Trim()
            $noticeIsDetail = $true
        }
    }
    if (-not $noticeIsDetail) {
        $attached = [string](Get-JobIntakeRecProp $Rec 'failure_notice')
        if (-not [string]::IsNullOrWhiteSpace($attached)) {
            $extra = $attached.Trim()
            if (-not $detail.Equals($extra)) { $detail = ($detail.Trim() + ' ' + $extra) }
        }
    }
    return [pscustomobject]@{ Stage = $stage; Detail = $detail }
}

function Advance-JobIntakeLifecycle {
    param([string]$RepoRoot)
    $jobsDir = Join-Path (Get-JobIntakeRoot $RepoRoot) 'jobs'
    if (-not (Test-Path -LiteralPath $jobsDir)) { return @() }
    $advanced = @()
    foreach ($f in @(Get-ChildItem -LiteralPath $jobsDir -Filter '*.json' -File)) {
        $rec = Read-JobIntakeJsonFile $f.FullName
        if ($null -eq $rec) { continue }
        $jobId = Get-JobIntakeRecProp $rec 'job_id'
        $life = Get-JobIntakeRecProp $rec 'lifecycle'
        $rid = Get-JobIntakeRecProp $rec 'request_id'
        if ([string]::IsNullOrWhiteSpace($jobId)) { continue }
        if (Get-Command Test-SingleJobExecutionScopeAllowsJobId -ErrorAction SilentlyContinue) {
            $scopeId = Test-SingleJobExecutionScopeAllowsJobId -JobId $jobId
            if (-not $scopeId.Allowed) { continue }
        }

        # DISPATCH-034 Change 1a: FAILED/BLOCKED with failed_notified=false → retry notice (state, not transition).
        if ($life -in @('FAILED', 'BLOCKED')) {
            $fnRaw = Get-JobIntakeRecProp $rec 'failed_notified' 'false'
            if (-not (Test-JobIntakeNotifiedFlag $fnRaw)) {
                $kind = $(if ($life -eq 'BLOCKED') { 'BLOCKED' } else { 'FAILED' })
                $sd = Get-JobIntakeTerminalNotifyStageDetail -Rec $rec -Lifecycle $life
                $n = Invoke-JobIntakeLifecycleNotify -RepoRoot $RepoRoot -JobId $jobId `
                    -Kind $kind -Stage ([string]$sd.Stage) -Detail ([string]$sd.Detail)
                $hRetry = [ordered]@{}
                foreach ($p in $rec.PSObject.Properties) { $hRetry[$p.Name] = $p.Value }
                $hRetry['failed_notified'] = [bool]$n.Ok
                if (-not [bool]$n.Ok) {
                    Write-Host ("INTAKE_NOTIFY_RETRY_FAILED job={0} kind={1} reason={2}" -f `
                            $jobId, $kind, [string]$n.Reason)
                }
                Save-JobIntakeJobRecord -RepoRoot $RepoRoot -JobId $jobId -Rec $hRetry
                if ([bool]$n.Ok) { $advanced += , "$jobId`:NOTIFY_RETRY_$kind" }
                $rec = Read-JobIntakeJobRecord -RepoRoot $RepoRoot -JobId $jobId
                if ($null -eq $rec) { continue }
                $life = Get-JobIntakeRecProp $rec 'lifecycle'
            }
        }

        # Agent terminal → AGENT_DONE
        if ($life -in @('INTAKED', 'AGENT_RUNNING') -and -not [string]::IsNullOrWhiteSpace($rid)) {
            $resPath = Join-Path (Get-AgentTaskBridgeRequestsDir -RepoRoot $RepoRoot -Leaf 'results') `
                (Get-AgentTaskBridgeSafeFileName $rid)
            if (Test-Path -LiteralPath $resPath) {
                try {
                    $res = Get-Content -LiteralPath $resPath -Raw -Encoding UTF8 | ConvertFrom-Json
                    $st = [string]$res.status
                    $h = [ordered]@{}
                    foreach ($p in $rec.PSObject.Properties) { $h[$p.Name] = $p.Value }
                    if ($st -eq 'SUCCEEDED') {
                        $h['lifecycle'] = 'AGENT_DONE'
                        $h['agent_status'] = $st
                        Save-JobIntakeJobRecord -RepoRoot $RepoRoot -JobId $jobId -Rec $h
                        $advanced += , "$jobId`:AGENT_DONE"
                        $life = 'AGENT_DONE'
                    }
                    elseif ($st -match '^(FAILED|REJECTED|BLOCKED|TIMED_OUT)$') {
                        $h['lifecycle'] = $(if ($st -eq 'BLOCKED') { 'BLOCKED' } else { 'FAILED' })
                        $h['agent_status'] = $st
                        $h['agent_reason'] = Protect-JobIntakeSecrets (Get-JobIntakeRecProp $res 'reason')
                        if (-not (Test-JobIntakeNotifiedFlag (Get-JobIntakeRecProp $h 'failed_notified' 'false'))) {
                            $n = Invoke-JobIntakeLifecycleNotify -RepoRoot $RepoRoot -JobId $jobId `
                                -Kind $(if ($h['lifecycle'] -eq 'BLOCKED') { 'BLOCKED' } else { 'FAILED' }) `
                                -Stage 'agent' -Detail ([string]$h['agent_reason'])
                            $h['failed_notified'] = [bool]$n.Ok
                            if (-not [bool]$n.Ok) {
                                Write-Host ("INTAKE_NOTIFY_RETRY_FAILED job={0} kind={1} reason={2}" -f `
                                        $jobId, $h['lifecycle'], [string]$n.Reason)
                            }
                        }
                        Save-JobIntakeJobRecord -RepoRoot $RepoRoot -JobId $jobId -Rec $h
                        $advanced += , "$jobId`:$($h['lifecycle'])"
                        continue
                    }
                }
                catch { }
            }
            else {
                $pend = Join-Path (Get-AgentTaskBridgeRequestsDir -RepoRoot $RepoRoot -Leaf 'pending') (Get-AgentTaskBridgeSafeFileName $rid)
                $proc = Join-Path (Get-AgentTaskBridgeRequestsDir -RepoRoot $RepoRoot -Leaf 'processing') (Get-AgentTaskBridgeSafeFileName $rid)
                if ((Test-Path -LiteralPath $pend) -or (Test-Path -LiteralPath $proc)) {
                    if ($life -eq 'INTAKED') {
                        $h = [ordered]@{}
                        foreach ($p in $rec.PSObject.Properties) { $h[$p.Name] = $p.Value }
                        $h['lifecycle'] = 'AGENT_RUNNING'
                        Save-JobIntakeJobRecord -RepoRoot $RepoRoot -JobId $jobId -Rec $h
                        $advanced += , "$jobId`:AGENT_RUNNING"
                    }
                }
            }
        }

        $rec = Read-JobIntakeJobRecord -RepoRoot $RepoRoot -JobId $jobId
        if ($null -eq $rec) { continue }
        $life = Get-JobIntakeRecProp $rec 'lifecycle'

        # Approval observation only after Typed validation passed (approval_ready).
        # Do NOT skip AGENT_DONE → AWAITING_APPROVAL (JobLifecycleContinuation owns VALIDATING).
        if ($life -eq 'VALIDATING') {
            $apprReady = Get-JobIntakeRecProp $rec 'approval_ready'
            $valStatus = Get-JobIntakeRecProp $rec 'validation_status'
            $ready = ($apprReady -eq 'True' -or $apprReady -eq 'true' -or $valStatus -eq 'PASSED')
            if ($ready) {
                $apprPath = Get-ApprovalStatePath -Repo $RepoRoot
                $appr = Read-ApprovalState -Path $apprPath
                if ($null -ne $appr -and $null -ne $appr.jobs -and $appr.jobs.ContainsKey($jobId)) {
                    $stA = [string](Get-JobProperty $appr.jobs[$jobId] 'status')
                    $h = [ordered]@{}
                    foreach ($p in $rec.PSObject.Properties) { $h[$p.Name] = $p.Value }
                    if ($stA -eq 'PENDING_APPROVAL') {
                        $h['lifecycle'] = 'AWAITING_APPROVAL'
                        Save-JobIntakeJobRecord -RepoRoot $RepoRoot -JobId $jobId -Rec $h
                        $advanced += , "$jobId`:AWAITING_APPROVAL"
                    }
                    elseif ($stA -in @('APPROVED', 'COMPLETED') -and
                        [string](Get-JobIntakeRecProp $rec 'approval_action_notified') -in @('True', 'true')) {
                        # Pre-launch execution approval (DISPATCH-027) is APPROVED before validation;
                        # wait until JobApprovalContinuation has bound the finalize fields.
                        $h['lifecycle'] = 'APPROVED'
                        Save-JobIntakeJobRecord -RepoRoot $RepoRoot -JobId $jobId -Rec $h
                        $advanced += , "$jobId`:APPROVED"
                    }
                }
            }
        }

        $rec = Read-JobIntakeJobRecord -RepoRoot $RepoRoot -JobId $jobId
        if ($null -eq $rec) { continue }
        $life = Get-JobIntakeRecProp $rec 'lifecycle'

        if ($life -in @('APPROVED', 'FINALIZING', 'VERIFIED')) {
            $fstate = $script:JobIntakeFinalizerStateOverride
            if ($null -eq $fstate) {
                $fstate = Read-FinalizerState -Path (Get-FinalizerStatePath -Repo $RepoRoot)
            }
            $obs = Get-JobIntakeFinalizerObserveFields -Fstate $fstate
            $fsJob = [string]$obs.JobId
            $fsStatus = [string]$obs.Status
            $fsVerify = [bool]$obs.Verify
            $fsCommit = [string]$obs.Commit
            if ($obs.Ok -and $fsJob -eq $jobId -and $fsStatus -eq 'FINALIZED' -and $fsVerify) {
                $h = [ordered]@{}
                foreach ($p in $rec.PSObject.Properties) { $h[$p.Name] = $p.Value }
                $h['lifecycle'] = 'COMPLETED'
                $h['final_commit'] = $fsCommit
                $already = Get-JobIntakeRecProp $h 'completed_notified' $false
                $alreadySent = ($already -eq $true) -or ([string]$already -eq 'True') -or ([string]$already -eq 'true')
                # DISPATCH-029 Change 3: resident Jobs that parked skip post-publication COMPLETED
                # (park notice already covered operator visibility).
                $parkedAt = [string](Get-JobIntakeRecProp $h 'post_approval_parked_at' '')
                $isResidentParked = -not [string]::IsNullOrWhiteSpace($parkedAt)
                if (-not $alreadySent -and -not $isResidentParked) {
                    $abbr = $fsCommit
                    if ($abbr.Length -gt 12) { $abbr = $abbr.Substring(0, 12) }
                    $n = Invoke-JobIntakeLifecycleNotify -RepoRoot $RepoRoot -JobId $jobId -Kind 'COMPLETED' `
                        -Stage 'finalized' -Detail ('commit=' + $abbr)
                    $h['completed_notified'] = [bool]$n.Ok
                }
                elseif ($isResidentParked) {
                    $h['completed_notified'] = $true
                    $h['completed_notify_skipped'] = 'RESIDENT_PARK_NOTICE_REPLACES'
                }
                Save-JobIntakeJobRecord -RepoRoot $RepoRoot -JobId $jobId -Rec $h
                $advanced += , "$jobId`:COMPLETED"
            }
            elseif ($obs.Ok -and $fsJob -eq $jobId -and $fsStatus -match 'APPLYING|AUTHORIZED') {
                $h = [ordered]@{}
                foreach ($p in $rec.PSObject.Properties) { $h[$p.Name] = $p.Value }
                $h['lifecycle'] = 'FINALIZING'
                Save-JobIntakeJobRecord -RepoRoot $RepoRoot -JobId $jobId -Rec $h
            }
        }
    }
    return $advanced
}

function Invoke-JobIntakeCycle {
    param(
        [string]$RepoRoot,
        [switch]$SkipWakeConsume
    )
    if (Get-Command Update-SingleJobExecutionScopeDispatchGate -ErrorAction SilentlyContinue) {
        $gate = Update-SingleJobExecutionScopeDispatchGate -RepoRoot $RepoRoot
        if ([bool]$gate.Stop) {
            return [pscustomobject]@{
                Ok = $true
                Status = 'IDLE'
                Reason = [string]$gate.Reason
                JobId = ''
                RequestId = ''
                WakeConsumed = $false
                Advanced = @()
                OriginSha = ''
                Enqueued = $false
            }
        }
    }
    Initialize-JobIntakeStore $RepoRoot | Out-Null
    $g = Read-JobIntakeGlobalState $RepoRoot
    $wake = [pscustomobject]@{ Present = $false; ForcePoll = $false; JobId = ''; Reason = 'SKIPPED' }
    if (-not $SkipWakeConsume) {
        $wake = Consume-JobIntakeWakeHint $RepoRoot
        if ($wake.Present) {
            try { $g['wake_hints_consumed'] = [int]$g['wake_hints_consumed'] + 1 } catch { $g['wake_hints_consumed'] = 1 }
        }
    }

    $idCheck = Test-JobIntakeRepoIdentity -RepoRoot $RepoRoot
    if (-not $idCheck.Ok) {
        $g['last_status'] = 'BLOCKED'
        $g['last_reason'] = $idCheck.Reason
        $g['last_cycle_at'] = (Get-Date).ToString('o')
        Save-JobIntakeGlobalState -RepoRoot $RepoRoot -State $g
        return [pscustomobject]@{
            Ok = $false
            Status = 'BLOCKED'
            Reason = $idCheck.Reason
            JobId = ''
            RequestId = ''
            WakeConsumed = [bool]$wake.Present
            Advanced = @()
            OriginSha = ''
            Enqueued = $false
        }
    }

    $sync = Sync-JobIntakeOrigin -RepoRoot $RepoRoot
    $g['last_origin_sha'] = [string]$sync.OriginSha
    $g['last_cycle_at'] = (Get-Date).ToString('o')

    if (-not $sync.Ok) {
        $g['last_status'] = 'BLOCKED'
        $g['last_reason'] = $sync.Reason
        Save-JobIntakeGlobalState -RepoRoot $RepoRoot -State $g
        $adv = Advance-JobIntakeLifecycle -RepoRoot $RepoRoot
        return [pscustomobject]@{
            Ok = $false
            Status = 'BLOCKED'
            Reason = $sync.Reason
            JobId = ''
            RequestId = ''
            WakeConsumed = [bool]$wake.Present
            Advanced = $adv
            OriginSha = [string]$sync.OriginSha
        }
    }

    $jobs = @(Get-JobIntakeCanonicalJobTexts -RepoRoot $RepoRoot)
    # Prefer self-proof Job when local gate is enabled (bounded live proof without remote push).
    $spGate = Read-JobIntakeSelfProof $RepoRoot
    if ($null -ne $spGate -and (($spGate.enabled -eq $true) -or ([string]$spGate.enabled -eq 'True'))) {
        $jobs = @(
            $jobs | Sort-Object -Property @{
                Expression = {
                    if ([string]$_.JobId -eq $script:JobIntakeSelfProofJobId) { 0 } else { 1 }
                }
            }
        )
    }
    # Prioritize NO_RECORD / non-terminal ahead of historical REJECTED/SKIPPED bookkeeping
    # so new eligible Jobs are not starved by MaxJobsPerCycle=1 terminal rewrites.
    $jobs = @(
        $jobs | Sort-Object -Property @{
            Expression = {
                $prev = Read-JobIntakeJobRecord -RepoRoot $RepoRoot -JobId ([string]$_.JobId)
                if ($null -eq $prev) { return 0 }
                $life = Get-JobIntakeRecProp $prev 'lifecycle'
                if ($life -in @('REJECTED', 'SKIPPED')) { return 2 }
                return 1
            }
        }, @{ Expression = 'JobId'; Ascending = $true }
    )
    $processed = 0
    $lastJob = ''
    $lastRid = ''
    $lastStatus = 'IDLE'
    $lastReason = 'NO_ELIGIBLE'
    $enqueued = $false

    foreach ($j in $jobs) {
        if ($processed -ge $script:JobIntakeMaxJobsPerCycle) { break }
        $raw = [string]$j.Content
        $jobId = [string]$j.JobId
        $rel = [string]$j.RelPath
        if (Get-Command Test-SingleJobExecutionScopeAllowsJobId -ErrorAction SilentlyContinue) {
            $scopeId = Test-SingleJobExecutionScopeAllowsJobId -JobId $jobId
            if (-not $scopeId.Allowed) {
                # Deny-only: leave nonselected records/spools untouched.
                continue
            }
        }
        if (Get-Command Test-SingleJobExecutionScopeAllowsLiveJob -ErrorAction SilentlyContinue) {
            $scopeLive = Test-SingleJobExecutionScopeAllowsLiveJob -RepoRoot $RepoRoot -JobId $jobId `
                -KnownLiveSha256 (Get-Sha256HexFromText $raw)
            if (-not $scopeLive.Allowed) {
                $lastJob = $jobId
                $lastStatus = 'REJECTED'
                $lastReason = [string]$scopeLive.Code
                # Do not fabricate intake REJECTED records for scope mismatch; report only.
                continue
            }
        }
        $fm = Get-JobIntakeFrontMatterMap $raw
        $map = @{}
        foreach ($k in @($fm.Map.Keys)) { $map[$k] = $fm.Map[$k] }
        $canonSha = Get-Sha256HexFromText $raw
        $el = Test-JobIntakeEligibility -JobId $jobId -RelPath $rel -Map $map -RawContent $raw `
            -RepoRoot $RepoRoot -ContentSha256 $canonSha

        if (-not $el.Ok -and -not $el.Eligible) {
            # Persist reject for malformed/forbidden. Historical REJECTED/SKIPPED bookkeeping
            # must NOT consume MaxJobsPerCycle (avoids starving NEW eligible Jobs).
            $prev = Read-JobIntakeJobRecord -RepoRoot $RepoRoot -JobId $jobId
            $prevLife = Get-JobIntakeRecProp $prev 'lifecycle'
            $prevRid = Get-JobIntakeRecProp $prev 'request_id'
            $prevSha = Get-JobIntakeRecProp $prev 'content_sha256'
            $prevReason = Get-JobIntakeRecProp $prev 'reason'
            $advanced = $prevLife -in @('INTAKED', 'AGENT_RUNNING', 'AGENT_DONE', 'VALIDATING', 'AWAITING_APPROVAL', 'APPROVED', 'FINALIZING', 'VERIFIED', 'COMPLETED', 'BLOCKED', 'FAILED')
            if (-not [string]::IsNullOrWhiteSpace($prevRid) -or $advanced) {
                $lastJob = $jobId
                $lastStatus = 'REPLAY'
                $lastReason = 'ALREADY_INTAKED'
                continue
            }
            if ($prevLife -in @('REJECTED', 'SKIPPED')) {
                # Historical terminal: silent tip/reason refresh only; no budget.
                if ($prevSha -ne $canonSha -or $prevReason -ne $el.Reason -or $prevLife -ne 'REJECTED') {
                    Save-JobIntakeJobRecord -RepoRoot $RepoRoot -JobId $jobId -Rec ([ordered]@{
                            schema_version = 1
                            job_id         = $jobId
                            content_sha256 = $canonSha
                            lifecycle      = 'REJECTED'
                            intake_status  = 'REJECTED'
                            reason         = $el.Reason
                            started_notified = $false
                            failed_notified  = $false
                            completed_notified = $false
                        })
                }
                continue
            }
            if ($null -eq $prev -or $prevSha -ne $canonSha) {
                Save-JobIntakeJobRecord -RepoRoot $RepoRoot -JobId $jobId -Rec ([ordered]@{
                        schema_version = 1
                        job_id         = $jobId
                        content_sha256 = $canonSha
                        lifecycle      = 'REJECTED'
                        intake_status  = 'REJECTED'
                        reason         = $el.Reason
                        started_notified = $false
                        failed_notified  = $false
                        completed_notified = $false
                    })
                $lastJob = $jobId
                $lastStatus = 'REJECTED'
                $lastReason = $el.Reason
                $processed++
            }
            continue
        }
        if (-not $el.Eligible) {
            # unsupported — record skip; historical SKIPPED/REJECTED bookkeeping consumes no budget
            $prev = Read-JobIntakeJobRecord -RepoRoot $RepoRoot -JobId $jobId
            $prevLife = Get-JobIntakeRecProp $prev 'lifecycle'
            $prevSha = Get-JobIntakeRecProp $prev 'content_sha256'
            $prevReason = Get-JobIntakeRecProp $prev 'reason'
            if ($prevLife -in @('REJECTED', 'SKIPPED')) {
                if ($prevSha -ne $canonSha -or $prevReason -ne $el.Reason -or [string](Get-JobIntakeRecProp $prev 'intake_status') -ne 'SKIPPED_UNSUPPORTED') {
                    Save-JobIntakeJobRecord -RepoRoot $RepoRoot -JobId $jobId -Rec ([ordered]@{
                            schema_version = 1
                            job_id         = $jobId
                            content_sha256 = $canonSha
                            lifecycle      = 'SKIPPED'
                            intake_status  = 'SKIPPED_UNSUPPORTED'
                            reason         = $el.Reason
                            started_notified = $false
                            failed_notified  = $false
                            completed_notified = $false
                        })
                }
                continue
            }
            if ($null -eq $prev -or $prevSha -ne $canonSha) {
                Save-JobIntakeJobRecord -RepoRoot $RepoRoot -JobId $jobId -Rec ([ordered]@{
                        schema_version = 1
                        job_id         = $jobId
                        content_sha256 = $canonSha
                        lifecycle      = 'SKIPPED'
                        intake_status  = 'SKIPPED_UNSUPPORTED'
                        reason         = $el.Reason
                        started_notified = $false
                        failed_notified  = $false
                        completed_notified = $false
                    })
                $lastJob = $jobId
                $lastStatus = 'SKIPPED_UNSUPPORTED'
                $lastReason = $el.Reason
                $processed++
            }
            continue
        }

        $prev = Read-JobIntakeJobRecord -RepoRoot $RepoRoot -JobId $jobId
        if ($null -ne $prev) {
            $prevSha = Get-JobIntakeRecProp $prev 'content_sha256'
            $prevLife = Get-JobIntakeRecProp $prev 'lifecycle'
            $prevRid = Get-JobIntakeRecProp $prev 'request_id'
            $prevStatus = Get-JobIntakeRecProp $prev 'intake_status'
            # Replay only when content hash matches. Tip vs disk UTF-8 false conflicts are
            # avoided by preferring on-disk text when the origin blob matches (see Get-JobIntakeCanonicalJobTexts).
            # True content change after intake must become JOB_HASH_CONFLICT (no second enqueue).
            if ($prevSha -eq $canonSha -and ((-not [string]::IsNullOrWhiteSpace($prevRid) -or $prevStatus -eq 'ENQUEUED' `
                        -or $prevLife -in @('INTAKED', 'AGENT_RUNNING', 'AGENT_DONE', 'VALIDATING', 'AWAITING_APPROVAL', 'APPROVED', 'FINALIZING', 'VERIFIED', 'COMPLETED')) `
                    -and $prevLife -notin @('REJECTED', 'SKIPPED'))) {
                $lastJob = $jobId
                $lastStatus = 'REPLAY'
                $lastReason = 'ALREADY_INTAKED'
                $lastRid = $prevRid
                continue
            }
            # AWAITING_EXECUTION_APPROVAL is the dispatcher's pre-launch placeholder (DISPATCH-027):
            # the approved launch must still enqueue.
            if ($prevSha -eq $canonSha -and $prevLife -notin @('REJECTED', 'SKIPPED', '', 'AWAITING_EXECUTION_APPROVAL')) {
                $lastJob = $jobId
                $lastStatus = 'REPLAY'
                $lastReason = 'ALREADY_INTAKED'
                $lastRid = $prevRid
                continue
            }
            if ($prevSha -ne $canonSha -and $prevLife -notin @('REJECTED', 'SKIPPED', 'FAILED', 'BLOCKED', 'COMPLETED', 'DISCARDED', 'AWAITING_EXECUTION_APPROVAL', '')) {
                Save-JobIntakeJobRecord -RepoRoot $RepoRoot -JobId $jobId -Rec ([ordered]@{
                        schema_version = 1
                        job_id         = $jobId
                        content_sha256 = $canonSha
                        prior_sha256   = $prevSha
                        lifecycle      = 'BLOCKED'
                        intake_status  = 'HASH_CONFLICT'
                        reason         = 'JOB_HASH_CONFLICT'
                        request_id     = $prevRid
                        attempt_id     = (Get-JobIntakeRecProp $prev 'attempt_id')
                        started_notified = [bool](Get-JobIntakeRecProp $prev 'started_notified' 'False')
                        failed_notified  = $false
                        completed_notified = $false
                    })
                $n = Invoke-JobIntakeLifecycleNotify -RepoRoot $RepoRoot -JobId $jobId -Kind 'BLOCKED' `
                    -Stage 'intake' -Detail 'JOB_HASH_CONFLICT'
                $lastJob = $jobId
                $lastStatus = 'BLOCKED'
                $lastReason = 'JOB_HASH_CONFLICT'
                $processed++
                continue
            }
        }

        # Disk SHA must match canonical for Core binding
        $live = Get-LiveJobInboxSha256 -RepoRoot $RepoRoot -JobId $jobId
        if (-not $live.Ok) {
            # Fixture inbox may not be under jobs/inbox of main — write fixture into workspace if needed is caller's job.
            # When fixture mode uses separate inbox, copy hash from canonical text.
            if (-not [string]::IsNullOrWhiteSpace($script:JobIntakeFixtureInbox)) {
                $jobSha = $canonSha
            }
            else {
                $lastJob = $jobId
                $lastStatus = 'BLOCKED'
                $lastReason = $live.Reason
                continue
            }
        }
        else {
            $jobSha = $live.Sha256
            if ($jobSha.ToLowerInvariant() -ne $canonSha.ToLowerInvariant()) {
                # Worktree lag after failed sync path
                $lastJob = $jobId
                $lastStatus = 'BLOCKED'
                $lastReason = 'DISK_ORIGIN_HASH_MISMATCH'
                continue
            }
        }

        # Operator/Ready-Runner finalize without prior Intake: do not re-enqueue Agent or send STARTED/FAILED.
        # Wrong job / verify=false / non-FINALIZED / malformed → fall through to normal candidate enqueue.
        $fstateSkip = $script:JobIntakeFinalizerStateOverride
        if ($null -eq $fstateSkip) {
            $fstateSkip = Read-FinalizerState -Path (Get-FinalizerStatePath -Repo $RepoRoot)
        }
        $fObsSkip = Get-JobIntakeFinalizerObserveFields -Fstate $fstateSkip
        if ($fObsSkip.Ok -and [string]$fObsSkip.JobId -eq $jobId `
                -and [string]$fObsSkip.Status -eq 'FINALIZED' -and [bool]$fObsSkip.Verify) {
            if ($null -eq $prev) {
                Save-JobIntakeJobRecord -RepoRoot $RepoRoot -JobId $jobId -Rec ([ordered]@{
                        schema_version       = 1
                        job_id               = $jobId
                        content_sha256       = $canonSha
                        lifecycle            = 'COMPLETED'
                        intake_status        = 'SKIPPED_ALREADY_FINALIZED'
                        reason               = 'ALREADY_FINALIZED'
                        final_commit         = [string]$fObsSkip.Commit
                        started_notified     = $false
                        failed_notified      = $false
                        completed_notified   = $false
                    })
            }
            $lastJob = $jobId
            $lastRid = ''
            $lastStatus = 'REPLAY'
            $lastReason = 'ALREADY_FINALIZED'
            # No MaxJobsPerCycle budget (terminal bookkeeping); no STARTED/FAILED notify.
            continue
        }

        if ([string]$el.Type -eq 'fixed_operation_poc') {
            Save-JobIntakeJobRecord -RepoRoot $RepoRoot -JobId $jobId -Rec ([ordered]@{
                    schema_version = 1
                    job_id         = $jobId
                    content_sha256 = $canonSha
                    lifecycle      = 'FIXED_OPERATION_PENDING'
                    intake_status  = 'FIXED_OPERATION_PENDING'
                    reason         = ''
                    operation      = [string]$el.Operation
                    operation_args = [string]$el.OperationArgsRaw
                    allow_paths    = [string[]](Get-FixedOperationList $el.AllowPaths)
                    started_notified = $false
                    failed_notified  = $false
                    completed_notified = $false
                })
            $lastJob = $jobId
            $lastRid = ''
            $lastStatus = 'RECORDED'
            $lastReason = 'FIXED_OPERATION_PENDING'
            $processed++
            continue
        }

        if ([string]$el.Type -eq 'external_workspace_poc') {
            $extAllow = @()
            if ($el.PSObject.Properties['ExternalAllowPaths']) { $extAllow = @($el.ExternalAllowPaths) }
            Save-JobIntakeJobRecord -RepoRoot $RepoRoot -JobId $jobId -Rec ([ordered]@{
                    schema_version = 1
                    job_id         = $jobId
                    content_sha256 = $canonSha
                    lifecycle      = 'EXTERNAL_WORKSPACE_PENDING'
                    intake_status  = 'EXTERNAL_WORKSPACE_PENDING'
                    reason         = ''
                    allow_paths    = [string[]]@($el.AllowPaths)
                    external_allow_paths = [string[]]$extAllow
                    preferred_adapter = $(if ($el.PSObject.Properties['PreferredAdapter']) { [string]$el.PreferredAdapter } else { '' })
                    started_notified = $false
                    failed_notified  = $false
                    completed_notified = $false
                })
            $lastJob = $jobId
            $lastRid = ''
            $lastStatus = 'RECORDED'
            $lastReason = 'EXTERNAL_WORKSPACE_PENDING'
            $processed++
            continue
        }

        if ([string]$el.Type -eq 'external_script_poc') {
            Save-JobIntakeJobRecord -RepoRoot $RepoRoot -JobId $jobId -Rec ([ordered]@{
                    schema_version = 1
                    job_id         = $jobId
                    content_sha256 = $canonSha
                    lifecycle      = 'EXTERNAL_SCRIPT_PENDING'
                    intake_status  = 'EXTERNAL_SCRIPT_PENDING'
                    reason         = ''
                    allow_paths    = [string[]]@($el.AllowPaths)
                    external_allow_paths = [string[]]@($el.ExternalAllowPaths)
                    script_rel_path = [string]$el.ScriptRelPath
                    script_sha256  = [string]$el.ScriptSha256
                    started_notified = $false
                    failed_notified  = $false
                    completed_notified = $false
                })
            $lastJob = $jobId
            $lastRid = ''
            $lastStatus = 'RECORDED'
            $lastReason = 'EXTERNAL_SCRIPT_PENDING'
            $processed++
            continue
        }

        $requestId = 'intake-' + [guid]::NewGuid().ToString('n').Substring(0, 12)
        $attemptId = 'att-' + [guid]::NewGuid().ToString('n').Substring(0, 12)
        $json = New-JobIntakeStartTaskJson -RepoRoot $RepoRoot -JobId $jobId -JobSha $jobSha `
            -RequestId $requestId -AttemptId $attemptId -AllowPaths @($el.AllowPaths) `
            -PreferredAdapter $(if ($el.PSObject.Properties['PreferredAdapter']) { [string]$el.PreferredAdapter } else { '' }) `
            -IntakeModel $(if ($el.PSObject.Properties['IntakeModel']) { [string]$el.IntakeModel } else { '' })
        $enq = Enqueue-JobIntakeAgentTask -RepoRoot $RepoRoot -RequestJson $json
        if (-not $enq.Ok) {
            $lastJob = $jobId
            $lastStatus = 'FAILED'
            $lastReason = $enq.Reason
            Save-JobIntakeJobRecord -RepoRoot $RepoRoot -JobId $jobId -Rec ([ordered]@{
                    schema_version = 1
                    job_id         = $jobId
                    content_sha256 = $canonSha
                    lifecycle      = 'FAILED'
                    intake_status  = 'ENQUEUE_FAILED'
                    reason         = $enq.Reason
                    started_notified = $false
                    failed_notified  = $false
                    completed_notified = $false
                })
            $n = Invoke-JobIntakeLifecycleNotify -RepoRoot $RepoRoot -JobId $jobId -Kind 'FAILED' `
                -Stage 'enqueue' -Detail $enq.Reason
            $processed++
            continue
        }

        # DISPATCH-031/035: gate approve-ack already notified "starting work" — skip duplicate STARTED.
        # Record started_notified=true either way so re-send / preserve paths keyed on that flag stay quiet.
        $startedOk = $false
        $gateAck = Test-JobIntakeExecutionGateApprovedAcked -RepoRoot $RepoRoot -JobId $jobId -ContentSha256 $canonSha
        $gateAcked = $false
        $ackSource = 'none'
        if ($null -ne $gateAck) {
            if ($gateAck -is [bool]) { $gateAcked = [bool]$gateAck }
            elseif ($null -ne $gateAck.PSObject.Properties['Acked']) {
                $gateAcked = [bool]$gateAck.Acked
                if ($null -ne $gateAck.PSObject.Properties['Source']) {
                    $ackSource = [string]$gateAck.Source
                }
            }
            else { $gateAcked = [bool]$gateAck }
        }
        if ($gateAcked) {
            $skipLine = ("STARTED_NOTIFY_SKIPPED reason=GATE_ACK_ALREADY_SENT job={0} ack_source={1}" -f `
                    $jobId, $ackSource)
            Write-Host $skipLine
            $script:JobIntakeLastStartedNotifyLog = $skipLine
            $startedOk = $true
        }
        else {
            $sentLine = ("STARTED_NOTIFY_SENT reason=NO_GATE_ACK_RECORD job={0}" -f $jobId)
            Write-Host $sentLine
            $script:JobIntakeLastStartedNotifyLog = $sentLine
            $n = Invoke-JobIntakeLifecycleNotify -RepoRoot $RepoRoot -JobId $jobId -Kind 'STARTED' `
                -Stage 'agent_task_enqueued' -Detail ('request_id=' + $requestId)
            $startedOk = [bool]$n.Ok
        }

        Save-JobIntakeJobRecord -RepoRoot $RepoRoot -JobId $jobId -Rec ([ordered]@{
                schema_version     = 1
                job_id             = $jobId
                content_sha256     = $canonSha
                lifecycle          = 'INTAKED'
                intake_status      = 'ENQUEUED'
                reason             = ''
                request_id         = $requestId
                attempt_id         = $attemptId
                origin_sha         = [string]$sync.OriginSha
                started_notified   = $startedOk
                failed_notified    = $false
                completed_notified = $false
                allow_paths        = @($el.AllowPaths)
            })

        $lastJob = $jobId
        $lastRid = $requestId
        $lastStatus = 'ENQUEUED'
        $lastReason = ''
        $enqueued = $true
        $processed++
    }

    $g['last_job_id'] = $lastJob
    $g['last_request_id'] = $lastRid
    $g['last_status'] = $lastStatus
    $g['last_reason'] = $lastReason
    Save-JobIntakeGlobalState -RepoRoot $RepoRoot -State $g

    $adv = Advance-JobIntakeLifecycle -RepoRoot $RepoRoot
    return [pscustomobject]@{
        Ok           = $true
        Status       = $lastStatus
        Reason       = $lastReason
        JobId        = $lastJob
        RequestId    = $lastRid
        Enqueued     = $enqueued
        WakeConsumed = [bool]$wake.Present
        Advanced     = $adv
        OriginSha    = [string]$sync.OriginSha
    }
}
