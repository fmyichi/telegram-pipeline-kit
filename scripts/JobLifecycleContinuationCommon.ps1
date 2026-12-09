<#
.SYNOPSIS
  Pipeline-owned Job lifecycle continuation (Agent terminal → Typed RUN_VALIDATION).

.DESCRIPTION
  Vendor-neutral producer that closes AGENT_DONE → VALIDATING without Cursor adapter
  or Job Intake embedding Typed Executor execution. Enqueues exactly one Pipeline-fixed
  harmless RUN_VALIDATION request into the existing Typed bridge pending spool, then
  observes the authoritative Typed terminal result on later Host cycles.
  Never issues Telegram ACTION REQUIRED. Never accepts Job/AI-chosen suites or shell.
#>

Set-StrictMode -Version Latest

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
    throw 'RepoBindingCommon must be available before JobLifecycleContinuationCommon'
}
$script:JobLifecycleContinuationExpectedRepo = [string]$script:PipelineRepoBindingDefaultRepo
# Pipeline-owned fixed suite — never chosen by Job body or AI worker.
$script:JobLifecycleContinuationValidationSuite = 'approval_gate_local'
$script:JobLifecycleContinuationRequestedBy = 'control_plane'

function Resolve-JobLifecycleContinuationExpectedRepo {
    param([Parameter(Mandatory = $true)][string]$RepoRoot)
    if (-not (Get-Command Get-PipelineRepoBinding -ErrorAction SilentlyContinue)) {
        return [pscustomobject]@{ Ok = $false; Repo = ''; Reason = 'BINDING_HELPER_MISSING' }
    }
    $bind = Get-PipelineRepoBinding -RepoRoot $RepoRoot
    if (-not $bind.Ok) {
        return [pscustomobject]@{ Ok = $false; Repo = ''; Reason = $bind.Reason }
    }
    $script:JobLifecycleContinuationExpectedRepo = [string]$bind.Repo
    return [pscustomobject]@{ Ok = $true; Repo = [string]$bind.Repo; Reason = ''; Source = [string]$bind.Source }
}

function Get-JobLifecycleContinuationProp($Obj, [string]$Name, $Default = $null) {
    if ($null -eq $Obj) { return $Default }
    if ($Obj -is [hashtable]) {
        if ($Obj.ContainsKey($Name)) { return $Obj[$Name] }
        return $Default
    }
    if ($null -ne $Obj.PSObject.Properties[$Name]) {
        return $Obj.$Name
    }
    return $Default
}

function Convert-JobLifecycleContinuationToHashtable($Obj) {
    if ($null -eq $Obj) { return $null }
    if ($Obj -is [hashtable]) {
        $out = @{}
        foreach ($k in $Obj.Keys) { $out[[string]$k] = Convert-JobLifecycleContinuationToHashtable $Obj[$k] }
        return $out
    }
    if ($Obj -is [System.Collections.IDictionary]) {
        $out = @{}
        foreach ($k in @($Obj.Keys)) { $out[[string]$k] = Convert-JobLifecycleContinuationToHashtable $Obj[$k] }
        return $out
    }
    if ($Obj -is [pscustomobject]) {
        $out = @{}
        foreach ($p in $Obj.PSObject.Properties) {
            $out[[string]$p.Name] = Convert-JobLifecycleContinuationToHashtable $p.Value
        }
        return $out
    }
    if ($Obj -is [System.Collections.IEnumerable] -and -not ($Obj -is [string])) {
        $arr = @()
        foreach ($i in @($Obj)) { $arr += , (Convert-JobLifecycleContinuationToHashtable $i) }
        return $arr
    }
    return $Obj
}

function Get-JobLifecycleContinuationTypedRequestId([string]$AgentRequestId) {
    $safe = ([string]$AgentRequestId) -replace '[^A-Za-z0-9._-]', ''
    if ([string]::IsNullOrWhiteSpace($safe)) { return '' }
    $id = 'cont-val-' + $safe
    if ($id.Length -gt 128) { $id = $id.Substring(0, 128) }
    if ($id -notmatch '^[A-Za-z0-9._-]{8,128}$') { return '' }
    return $id
}

function Test-JobLifecycleContinuationPathInAllow {
    param([string]$Rel, [string[]]$AllowPaths)
    $t = ($Rel -replace '\\', '/').Trim().TrimStart('/')
    if ([string]::IsNullOrWhiteSpace($t)) { return $false }
    if ($t -match '\.\.|^[a-zA-Z]:' -or $t.StartsWith('/')) { return $false }
    foreach ($a in @($AllowPaths)) {
        $ap = ([string]$a -replace '\\', '/').Trim().TrimStart('/')
        if ([string]::IsNullOrWhiteSpace($ap)) { continue }
        if ($t -eq $ap -or $t.StartsWith($ap.TrimEnd('/') + '/')) { return $true }
    }
    return $false
}

function Get-JobLifecycleContinuationChangedPaths($Node) {
    $list = New-Object System.Collections.Generic.List[string]
    if ($null -eq $Node) { return @() }
    if ($Node -is [string]) {
        $s = [string]$Node
        if (-not [string]::IsNullOrWhiteSpace($s)) { [void]$list.Add($s.Trim()) }
        return @($list.ToArray())
    }
    foreach ($item in @($Node)) {
        if ($null -eq $item) { continue }
        if ($item -is [string]) {
            $s = [string]$item
            if (-not [string]::IsNullOrWhiteSpace($s)) { [void]$list.Add($s.Trim()) }
        }
        else {
            $s = [string]$item
            if (-not [string]::IsNullOrWhiteSpace($s)) { [void]$list.Add($s.Trim()) }
        }
    }
    return @($list.ToArray())
}

function Read-JobLifecycleContinuationAgentTerminal {
    param(
        [string]$RepoRoot,
        [string]$AgentRequestId
    )
    $name = Get-AgentTaskBridgeSafeFileName $AgentRequestId
    if ([string]::IsNullOrWhiteSpace($name)) {
        return [pscustomobject]@{
            Ok = $false; Reason = 'BAD_AGENT_REQUEST_ID'; Status = ''; OutcomeKind = ''; ChangedPaths = @()
        }
    }
    $path = Join-Path (Get-AgentTaskBridgeRequestsDir -RepoRoot $RepoRoot -Leaf 'results') $name
    if (-not (Test-Path -LiteralPath $path)) {
        return [pscustomobject]@{
            Ok = $false; Reason = 'AGENT_RESULT_MISSING'; Status = ''; OutcomeKind = ''; ChangedPaths = @(); Path = $path
        }
    }
    try {
        $raw = Get-Content -LiteralPath $path -Raw -Encoding UTF8
        $obj = $raw | ConvertFrom-Json
    }
    catch {
        return [pscustomobject]@{
            Ok = $false; Reason = 'AGENT_RESULT_MALFORMED'; Status = ''; OutcomeKind = ''; ChangedPaths = @(); Path = $path
        }
    }

    $bridgeStatus = [string](Get-JobLifecycleContinuationProp $obj 'status' '')
    $h = Convert-JobLifecycleContinuationToHashtable $obj
    # Nested Core payload: bridge.result.result.result.{outcome,changed_paths,status}
    $inner = $null
    try {
        $r1 = $h['result']
        if ($r1 -is [hashtable]) {
            $r2 = $r1['result']
            if ($r2 -is [hashtable]) {
                $inner = $r2['result']
                if ($null -eq $inner -and $r2.ContainsKey('outcome')) { $inner = $r2 }
            }
            elseif ($r1.ContainsKey('outcome')) { $inner = $r1 }
        }
    }
    catch { $inner = $null }

    $taskStatus = $bridgeStatus
    $outcomeKind = ''
    $changed = @()
    $summary = ''
    $diagnostics = @{}
    if ($inner -is [hashtable]) {
        if ($inner.ContainsKey('status') -and -not [string]::IsNullOrWhiteSpace([string]$inner['status'])) {
            $taskStatus = [string]$inner['status']
        }
        $outcome = $inner['outcome']
        if ($outcome -is [hashtable] -and $outcome.ContainsKey('kind')) {
            $outcomeKind = [string]$outcome['kind']
        }
        elseif ($outcome -is [string]) {
            $outcomeKind = [string]$outcome
        }
        $changed = @(Get-JobLifecycleContinuationChangedPaths $inner['changed_paths'])
        if ($inner.ContainsKey('summary') -and $null -ne $inner['summary']) {
            $summary = [string]$inner['summary']
        }
        if ($inner.ContainsKey('diagnostics') -and $null -ne $inner['diagnostics']) {
            $diagnostics = Convert-JobLifecycleContinuationToHashtable $inner['diagnostics']
            if ($diagnostics -isnot [hashtable]) { $diagnostics = @{} }
        }
    }
    elseif ($bridgeStatus -eq 'SUCCEEDED') {
        # Bridge says SUCCEEDED but nested payload missing → fail-closed (no guessing).
        return [pscustomobject]@{
            Ok = $false; Reason = 'AGENT_RESULT_INCOMPLETE'; Status = $bridgeStatus
            OutcomeKind = ''; ChangedPaths = @(); Summary = ''; Diagnostics = @{}; Path = $path
        }
    }

    return [pscustomobject]@{
        Ok           = $true
        Reason       = ''
        Status       = $taskStatus
        BridgeStatus = $bridgeStatus
        OutcomeKind  = $outcomeKind
        ChangedPaths = @($changed)
        Summary      = $summary
        Diagnostics  = $diagnostics
        Path         = $path
    }
}

function Test-JobLifecycleContinuationAgentNonTerminalStatus {
    param([string]$Status)
    if ([string]::IsNullOrWhiteSpace($Status)) { return $false }
    return [bool]($Status -match '^(RUNNING|PENDING|STARTED|QUEUED|IN_PROGRESS|CLAIMED|ACCEPTED)$')
}

function Test-JobLifecycleContinuationEditorGateProvenNoop {
    <#
      DISPATCH-030: noop is a completed outcome only when the same agent/result
      record carries editor-gate verdict applied=true and reason=OK.
      Field names confirmed on the bridge/adapter result diagnostics:
        ue_editor_gate_applied, ue_editor_gate_reason
    #>
    param($Diagnostics)
    if ($null -eq $Diagnostics -or $Diagnostics -isnot [hashtable]) { return $false }
    $appliedRaw = $null
    if ($Diagnostics.ContainsKey('ue_editor_gate_applied')) {
        $appliedRaw = $Diagnostics['ue_editor_gate_applied']
    }
    $appliedOk = $false
    if ($appliedRaw -is [bool]) {
        $appliedOk = [bool]$appliedRaw
    }
    else {
        $s = [string]$appliedRaw
        if ($s -eq 'True' -or $s -eq 'true' -or $s -eq '1') { $appliedOk = $true }
    }
    $reason = ''
    if ($Diagnostics.ContainsKey('ue_editor_gate_reason')) {
        $reason = [string]$Diagnostics['ue_editor_gate_reason']
    }
    return [bool]($appliedOk -and ($reason -ceq 'OK'))
}

function Test-JobLifecycleContinuationOutcomeAcceptable {
    param(
        [string]$OutcomeKind,
        $Diagnostics
    )
    $kind = [string]$OutcomeKind
    if ($kind -eq 'completed_edit') { return $true }
    if ($kind -eq 'noop') {
        return (Test-JobLifecycleContinuationEditorGateProvenNoop -Diagnostics $Diagnostics)
    }
    return $false
}

function Get-JobLifecycleContinuationSafeAgentSummary {
    param([string]$Summary, [int]$MaxLen = 240)
    $s = [string]$Summary
    if ([string]::IsNullOrWhiteSpace($s)) { return '' }
    if ($s.Length -gt $MaxLen) { $s = $s.Substring(0, $MaxLen) }
    if (Get-Command Protect-JobIntakeSecrets -ErrorAction SilentlyContinue) {
        return (Protect-JobIntakeSecrets $s)
    }
    return $s
}

function Test-JobLifecycleContinuationTypedAlreadyPresent {
    param(
        [string]$RepoRoot,
        [string]$TypedRequestId
    )
    $name = Get-TypedBridgeSafeFileName $TypedRequestId
    if ([string]::IsNullOrWhiteSpace($name)) {
        return [pscustomobject]@{ Present = $false; Where = '' }
    }
    foreach ($leaf in @('pending', 'processing', 'done', 'rejected')) {
        $p = Join-Path (Get-TypedBridgeRequestsDir -RepoRoot $RepoRoot -Leaf $leaf) $name
        if (Test-Path -LiteralPath $p) {
            return [pscustomobject]@{ Present = $true; Where = $leaf }
        }
    }
    $rp = Join-Path (Get-TypedBridgeResultsDir $RepoRoot) $name
    if (Test-Path -LiteralPath $rp) {
        return [pscustomobject]@{ Present = $true; Where = 'results' }
    }
    return [pscustomobject]@{ Present = $false; Where = '' }
}

function Get-JobLifecycleContinuationSuiteForJob {
    param([string]$JobId)
    $default = $script:JobLifecycleContinuationValidationSuite
    if (Get-Command Get-SingleJobExecutionScopeValidationSuite -ErrorAction SilentlyContinue) {
        return (Get-SingleJobExecutionScopeValidationSuite -JobId $JobId -DefaultSuite $default)
    }
    return $default
}

function New-JobLifecycleContinuationValidationRequestJson {
    param(
        [string]$RepoRoot,
        [string]$JobId,
        [string]$TypedRequestId,
        [string]$CorrelationId
    )
    $suite = Get-JobLifecycleContinuationSuiteForJob -JobId $JobId
    $rbLife = Resolve-JobLifecycleContinuationExpectedRepo -RepoRoot $RepoRoot
    if (-not $rbLife.Ok) { throw ("LIFECYCLE_BINDING_FAILED reason={0}" -f $rbLife.Reason) }
    $obj = [ordered]@{
        schema_version    = 1
        operation         = 'RUN_VALIDATION'
        operation_version = 1
        request_id        = $TypedRequestId
        correlation_id    = $CorrelationId
        job_id            = $JobId
        repo              = [string]$rbLife.Repo
        workspace_root    = $RepoRoot
        requested_by      = $script:JobLifecycleContinuationRequestedBy
        params            = @{
            suite = $suite
        }
    }
    return ($obj | ConvertTo-Json -Depth 8)
}

function Enqueue-JobLifecycleContinuationTypedValidation {
    param(
        [string]$RepoRoot,
        [string]$JobId,
        [string]$TypedRequestId,
        [string]$CorrelationId
    )
    Initialize-TypedBridgeSpool $RepoRoot
    $name = Get-TypedBridgeSafeFileName $TypedRequestId
    if ([string]::IsNullOrWhiteSpace($name)) {
        return [pscustomobject]@{ Ok = $false; Reason = 'BAD_TYPED_REQUEST_ID'; Path = '' }
    }
    $existing = Test-JobLifecycleContinuationTypedAlreadyPresent -RepoRoot $RepoRoot -TypedRequestId $TypedRequestId
    if ($existing.Present) {
        return [pscustomobject]@{ Ok = $true; Reason = 'ALREADY_ENQUEUED'; Path = ''; Where = $existing.Where }
    }
    $json = New-JobLifecycleContinuationValidationRequestJson -RepoRoot $RepoRoot -JobId $JobId `
        -TypedRequestId $TypedRequestId -CorrelationId $CorrelationId
    if ($json -match '(?i)"(command|shell|argv|executable_path|script_path|cwd_override)"\s*:') {
        return [pscustomobject]@{ Ok = $false; Reason = 'FORBIDDEN_FIELD'; Path = '' }
    }
    $pending = Get-TypedBridgeRequestsDir -RepoRoot $RepoRoot -Leaf 'pending'
    $dest = Join-Path $pending $name
    if (Test-Path -LiteralPath $dest) {
        return [pscustomobject]@{ Ok = $true; Reason = 'ALREADY_ENQUEUED'; Path = $dest; Where = 'pending' }
    }
    $tmp = $dest + '.tmp'
    $utf8 = New-Object System.Text.UTF8Encoding $false
    [System.IO.File]::WriteAllText($tmp, $json.TrimEnd() + "`n", $utf8)
    if (Test-Path -LiteralPath $dest) {
        try { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue } catch { }
        return [pscustomobject]@{ Ok = $true; Reason = 'ALREADY_ENQUEUED'; Path = $dest; Where = 'pending' }
    }
    Move-Item -LiteralPath $tmp -Destination $dest -Force
    return [pscustomobject]@{ Ok = $true; Reason = 'ENQUEUED'; Path = $dest; Where = 'pending' }
}

function Read-JobLifecycleContinuationTypedTerminal {
    param(
        [string]$RepoRoot,
        [string]$TypedRequestId
    )
    $name = Get-TypedBridgeSafeFileName $TypedRequestId
    if ([string]::IsNullOrWhiteSpace($name)) {
        return [pscustomobject]@{ Ok = $false; Reason = 'BAD_TYPED_REQUEST_ID'; Status = ''; Passed = $false }
    }
    $path = Join-Path (Get-TypedBridgeResultsDir $RepoRoot) $name
    if (-not (Test-Path -LiteralPath $path)) {
        return [pscustomobject]@{ Ok = $false; Reason = 'TYPED_RESULT_PENDING'; Status = ''; Passed = $false; Path = $path }
    }
    try {
        $obj = Get-Content -LiteralPath $path -Raw -Encoding UTF8 | ConvertFrom-Json
    }
    catch {
        return [pscustomobject]@{ Ok = $false; Reason = 'TYPED_RESULT_MALFORMED'; Status = ''; Passed = $false; Path = $path }
    }
    $status = [string](Get-JobLifecycleContinuationProp $obj 'status' '')
    $passed = $false
    $h = Convert-JobLifecycleContinuationToHashtable $obj
    try {
        $exec = $h['result']
        if ($exec -is [hashtable]) {
            $inner = $exec['result']
            if ($inner -is [hashtable] -and $inner.ContainsKey('passed')) {
                $passed = ($inner['passed'] -eq $true) -or ([string]$inner['passed'] -eq 'True')
            }
            elseif ($exec.ContainsKey('passed')) {
                $passed = ($exec['passed'] -eq $true) -or ([string]$exec['passed'] -eq 'True')
            }
        }
    }
    catch { $passed = $false }
    return [pscustomobject]@{
        Ok     = $true
        Reason = ''
        Status = $status
        Passed = [bool]$passed
        Path   = $path
    }
}

function Save-JobLifecycleContinuationJobPatch {
    param(
        [string]$RepoRoot,
        [string]$JobId,
        $Rec,
        [hashtable]$Patch
    )
    $h = [ordered]@{}
    if ($Rec -is [hashtable]) {
        foreach ($k in @($Rec.Keys)) { $h[$k] = $Rec[$k] }
    }
    elseif ($null -ne $Rec) {
        foreach ($p in $Rec.PSObject.Properties) { $h[$p.Name] = $p.Value }
    }
    foreach ($k in @($Patch.Keys)) { $h[$k] = $Patch[$k] }
    Save-JobIntakeJobRecord -RepoRoot $RepoRoot -JobId $JobId -Rec $h
    return $h
}

function Invoke-JobLifecycleContinuationFailClosed {
    param(
        [string]$RepoRoot,
        [string]$JobId,
        $Rec,
        [string]$Reason,
        [ValidateSet('FAILED', 'BLOCKED')]
        [string]$Lifecycle = 'FAILED',
        [hashtable]$Evidence = $null,
        [string]$NotifyDetail = ''
    )
    $prevReady = Get-JobIntakeRecProp $Rec 'approval_ready' 'False'
    if ($prevReady -eq 'True' -or $prevReady -eq 'true') {
        # Never allow approval after fail-closed.
    }
    $patch = @{
        lifecycle           = $Lifecycle
        validation_status   = 'FAILED'
        approval_ready      = $false
        continuation_reason = $Reason
    }
    if ($null -ne $Evidence) {
        foreach ($k in @($Evidence.Keys)) { $patch[$k] = $Evidence[$k] }
    }
    [void](Save-JobLifecycleContinuationJobPatch -RepoRoot $RepoRoot -JobId $JobId -Rec $Rec -Patch $patch)
    $nKind = $(if ($Lifecycle -eq 'BLOCKED') { 'BLOCKED' } else { 'FAILED' })
    $detail = $(if (-not [string]::IsNullOrWhiteSpace($NotifyDetail)) { $NotifyDetail } else { $Reason })
    $notified = Get-JobIntakeRecProp (Read-JobIntakeJobRecord -RepoRoot $RepoRoot -JobId $JobId) 'failed_notified' 'False'
    if ($notified -ne 'True' -and $notified -ne 'true') {
        $n = Invoke-JobIntakeLifecycleNotify -RepoRoot $RepoRoot -JobId $JobId -Kind $nKind `
            -Stage 'lifecycle_continuation' -Detail $detail
        [void](Save-JobLifecycleContinuationJobPatch -RepoRoot $RepoRoot -JobId $JobId `
                -Rec (Read-JobIntakeJobRecord -RepoRoot $RepoRoot -JobId $JobId) -Patch @{
                failed_notified = [bool]$n.Ok
            })
    }
    return [pscustomobject]@{
        Status = $Lifecycle
        Reason = $Reason
        JobId  = $JobId
        Enqueued = $false
        ApprovalReady = $false
    }
}

function Invoke-JobLifecycleContinuationForJob {
    param(
        [string]$RepoRoot,
        [string]$JobId,
        $Rec
    )
    $life = Get-JobIntakeRecProp $Rec 'lifecycle'
    $agentRid = Get-JobIntakeRecProp $Rec 'request_id'

    # --- Phase: observe Typed terminal while VALIDATING ---
    if ($life -eq 'VALIDATING') {
        $typedRid = Get-JobIntakeRecProp $Rec 'validation_request_id'
        if ([string]::IsNullOrWhiteSpace($typedRid)) {
            return (Invoke-JobLifecycleContinuationFailClosed -RepoRoot $RepoRoot -JobId $JobId -Rec $Rec `
                    -Reason 'VALIDATION_REQUEST_ID_MISSING')
        }
        $term = Read-JobLifecycleContinuationTypedTerminal -RepoRoot $RepoRoot -TypedRequestId $typedRid
        if (-not $term.Ok) {
            if ($term.Reason -eq 'TYPED_RESULT_PENDING') {
                return [pscustomobject]@{
                    Status = 'WAITING_TYPED'
                    Reason = 'TYPED_RESULT_PENDING'
                    JobId  = $JobId
                    Enqueued = $false
                    ApprovalReady = $false
                    TypedRequestId = $typedRid
                }
            }
            return (Invoke-JobLifecycleContinuationFailClosed -RepoRoot $RepoRoot -JobId $JobId -Rec $Rec `
                    -Reason $term.Reason)
        }
        $st = [string]$term.Status
        if ($st -eq 'SUCCEEDED' -and [bool]$term.Passed) {
            [void](Save-JobLifecycleContinuationJobPatch -RepoRoot $RepoRoot -JobId $JobId -Rec $Rec -Patch @{
                    validation_status   = 'PASSED'
                    approval_ready      = $true
                    continuation_reason = 'VALIDATION_PASSED'
                    typed_status        = $st
                })
            return [pscustomobject]@{
                Status = 'APPROVAL_READY'
                Reason = 'VALIDATION_PASSED'
                JobId  = $JobId
                Enqueued = $false
                ApprovalReady = $true
                TypedRequestId = $typedRid
            }
        }
        # Fail-closed: FAILED / TIMEOUT / REJECTED / passed=false — never ACTION REQUIRED
        $failLife = 'FAILED'
        if ($st -in @('TIMEOUT', 'BLOCKED')) { $failLife = 'BLOCKED' }
        return (Invoke-JobLifecycleContinuationFailClosed -RepoRoot $RepoRoot -JobId $JobId -Rec $Rec `
                -Reason ('TYPED_' + $(if ([string]::IsNullOrWhiteSpace($st)) { 'FAILED' } else { $st })) `
                -Lifecycle $failLife)
    }

    # --- Phase: AGENT_DONE → enqueue Typed once ---
    if ($life -ne 'AGENT_DONE') {
        return [pscustomobject]@{
            Status = 'SKIP'
            Reason = 'LIFECYCLE_NOT_AGENT_DONE'
            JobId  = $JobId
            Enqueued = $false
            ApprovalReady = $false
        }
    }

    # Idempotency: already booked a validation request
    $prevTyped = Get-JobIntakeRecProp $Rec 'validation_request_id'
    if (-not [string]::IsNullOrWhiteSpace($prevTyped)) {
        $ex = Test-JobLifecycleContinuationTypedAlreadyPresent -RepoRoot $RepoRoot -TypedRequestId $prevTyped
        $vs = Get-JobIntakeRecProp $Rec 'validation_status'
        if ($ex.Present -or $vs -in @('ENQUEUED', 'PASSED', 'FAILED')) {
            # Ensure lifecycle is VALIDATING if still AGENT_DONE after crash mid-write
            if ($life -eq 'AGENT_DONE' -and $vs -eq 'ENQUEUED') {
                [void](Save-JobLifecycleContinuationJobPatch -RepoRoot $RepoRoot -JobId $JobId -Rec $Rec -Patch @{
                        lifecycle = 'VALIDATING'
                    })
            }
            return [pscustomobject]@{
                Status = 'ALREADY_ENQUEUED'
                Reason = 'ALREADY_ENQUEUED'
                JobId  = $JobId
                Enqueued = $false
                ApprovalReady = $false
                TypedRequestId = $prevTyped
            }
        }
    }

    if ([string]::IsNullOrWhiteSpace($agentRid)) {
        return (Invoke-JobLifecycleContinuationFailClosed -RepoRoot $RepoRoot -JobId $JobId -Rec $Rec `
                -Reason 'AGENT_REQUEST_ID_MISSING')
    }

    $agent = Read-JobLifecycleContinuationAgentTerminal -RepoRoot $RepoRoot -AgentRequestId $agentRid
    if (-not $agent.Ok) {
        return (Invoke-JobLifecycleContinuationFailClosed -RepoRoot $RepoRoot -JobId $JobId -Rec $Rec `
                -Reason $agent.Reason)
    }
    $agentStatus = [string]$agent.Status
    if ($agentStatus -ne 'SUCCEEDED') {
        # Non-terminal Agent → wait (do not invent Typed; do not perpetual-park as success).
        if (Test-JobLifecycleContinuationAgentNonTerminalStatus -Status $agentStatus) {
            return [pscustomobject]@{
                Status = 'SKIP'
                Reason = 'AGENT_NOT_TERMINAL'
                JobId  = $JobId
                Enqueued = $false
                ApprovalReady = $false
            }
        }
        # Authoritative nested terminal failure/block — fail-closed (never perpetual PARK).
        # Bridge outer SUCCEEDED alone is never treated as Agent success (nested Status wins).
        $failLife = 'FAILED'
        $failReason = 'AGENT_FAILED'
        if ($agentStatus -eq 'BLOCKED') {
            $failLife = 'BLOCKED'
            $failReason = 'AGENT_BLOCKED'
        }
        elseif ($agentStatus -notin @('FAILED', 'REJECTED', 'TIMED_OUT', 'TIMEOUT', 'BLOCKED')) {
            $failReason = 'AGENT_STATUS_UNEXPECTED'
        }
        $summary = Get-JobLifecycleContinuationSafeAgentSummary -Summary ([string]$agent.Summary)
        $notifyDetail = $failReason
        if (-not [string]::IsNullOrWhiteSpace($summary)) {
            $notifyDetail = ($failReason + ': ' + $summary)
        }
        $line = ''
        if ([string]$agent.Summary -ceq 'AGENT_AUTH_REQUIRED') {
            $failLife = 'FAILED'
            $failReason = 'AGENT_AUTH_REQUIRED'
            $notifyDetail = "AGENT_AUTH_REQUIRED. Run 'agent login' on this PC."
        }
        elseif ([string]$agent.Summary -ceq 'MODEL_UNAVAILABLE') {
            $failLife = 'FAILED'
            $failReason = 'MODEL_UNAVAILABLE'
            $line = ''
            if ($agent.Diagnostics -is [hashtable]) {
                if ($agent.Diagnostics.ContainsKey('refusal_line')) { $line = [string]$agent.Diagnostics['refusal_line'] }
                elseif ($agent.Diagnostics.ContainsKey('detail')) { $line = [string]$agent.Diagnostics['detail'] }
            }
            $line = $line.Trim()
            if ($line.Length -gt 400) { $line = $line.Substring(0, 400) }
            $notifyDetail = $(if ([string]::IsNullOrWhiteSpace($line)) { 'MODEL_UNAVAILABLE' } else { $line })
        }
        $evidence = @{
            agent_status           = $(if ([string]::IsNullOrWhiteSpace($agentStatus)) { 'FAILED' } else { $agentStatus })
            failure_stage          = 'agent'
            agent_failure_summary  = $summary
        }
        if ($failReason -eq 'MODEL_UNAVAILABLE' -and -not [string]::IsNullOrWhiteSpace($line)) {
            $evidence['failure_notice'] = $line
        }
        return (Invoke-JobLifecycleContinuationFailClosed -RepoRoot $RepoRoot -JobId $JobId -Rec $Rec `
                -Reason $failReason -Lifecycle $failLife -NotifyDetail $notifyDetail `
                -Evidence $evidence)
    }
    $outcomeKind = [string]$agent.OutcomeKind
    if (-not (Test-JobLifecycleContinuationOutcomeAcceptable -OutcomeKind $outcomeKind -Diagnostics $agent.Diagnostics)) {
        return (Invoke-JobLifecycleContinuationFailClosed -RepoRoot $RepoRoot -JobId $JobId -Rec $Rec `
                -Reason 'OUTCOME_NOT_COMPLETED_EDIT')
    }

    $allow = @()
    $apRaw = Get-JobLifecycleContinuationProp $Rec 'allow_paths' $null
    if ($null -ne $apRaw) {
        foreach ($p in @(Get-JobLifecycleContinuationChangedPaths $apRaw)) { $allow += $p }
    }
    if ($allow.Count -lt 1) {
        return (Invoke-JobLifecycleContinuationFailClosed -RepoRoot $RepoRoot -JobId $JobId -Rec $Rec `
                -Reason 'ALLOW_PATHS_MISSING')
    }
    $changed = @($agent.ChangedPaths)
    if ($changed.Count -lt 1) {
        return (Invoke-JobLifecycleContinuationFailClosed -RepoRoot $RepoRoot -JobId $JobId -Rec $Rec `
                -Reason 'CHANGED_PATHS_EMPTY')
    }
    foreach ($cp in $changed) {
        if (-not (Test-JobLifecycleContinuationPathInAllow -Rel $cp -AllowPaths $allow)) {
            return (Invoke-JobLifecycleContinuationFailClosed -RepoRoot $RepoRoot -JobId $JobId -Rec $Rec `
                    -Reason 'SCOPE_VIOLATION' -Lifecycle 'BLOCKED')
        }
    }

    $typedRid = Get-JobLifecycleContinuationTypedRequestId $agentRid
    if ([string]::IsNullOrWhiteSpace($typedRid)) {
        return (Invoke-JobLifecycleContinuationFailClosed -RepoRoot $RepoRoot -JobId $JobId -Rec $Rec `
                -Reason 'BAD_TYPED_REQUEST_ID')
    }
    $corr = 'corr-' + $agentRid
    if ($corr.Length -gt 64) { $corr = $corr.Substring(0, 64) }

    $enq = Enqueue-JobLifecycleContinuationTypedValidation -RepoRoot $RepoRoot -JobId $JobId `
        -TypedRequestId $typedRid -CorrelationId $corr
    if (-not $enq.Ok) {
        return (Invoke-JobLifecycleContinuationFailClosed -RepoRoot $RepoRoot -JobId $JobId -Rec $Rec `
                -Reason $enq.Reason)
    }

    [void](Save-JobLifecycleContinuationJobPatch -RepoRoot $RepoRoot -JobId $JobId -Rec $Rec -Patch @{
            lifecycle             = 'VALIDATING'
            validation_status     = 'ENQUEUED'
            validation_request_id = $typedRid
            validation_suite      = (Get-JobLifecycleContinuationSuiteForJob -JobId $JobId)
            approval_ready        = $false
            continuation_reason   = $enq.Reason
            agent_changed_paths   = @($changed)
            outcome_kind          = $outcomeKind
        })

    return [pscustomobject]@{
        Status         = $(if ($enq.Reason -eq 'ALREADY_ENQUEUED') { 'ALREADY_ENQUEUED' } else { 'ENQUEUED' })
        Reason         = $enq.Reason
        JobId          = $JobId
        Enqueued       = ($enq.Reason -eq 'ENQUEUED')
        ApprovalReady  = $false
        TypedRequestId = $typedRid
    }
}

function Test-JobLifecycleContinuationIsParked {
    param($Rec, [string]$Status = '')
    if ($Status -in @('APPROVAL_READY', 'WAITING_TYPED', 'ALREADY_ENQUEUED', 'SKIP', 'IDLE')) {
        return $true
    }
    $life = Get-JobIntakeRecProp $Rec 'lifecycle'
    $vs = Get-JobIntakeRecProp $Rec 'validation_status'
    $ready = Get-JobIntakeRecProp $Rec 'approval_ready'
    if ($ready -eq 'True' -or $ready -eq 'true') { return $true }
    if ($vs -eq 'PASSED' -and $life -eq 'VALIDATING') { return $true }
    return $false
}

function Get-JobLifecycleContinuationScanPriority {
    param($Rec)
    $life = Get-JobIntakeRecProp $Rec 'lifecycle'
    $vs = Get-JobIntakeRecProp $Rec 'validation_status'
    $ready = Get-JobIntakeRecProp $Rec 'approval_ready'
    $typedRid = Get-JobIntakeRecProp $Rec 'validation_request_id'
    if ($ready -eq 'True' -or $ready -eq 'true' -or $vs -eq 'PASSED') { return 90 }
    if ($life -eq 'AGENT_DONE' -and [string]::IsNullOrWhiteSpace($typedRid)) { return 0 }
    if ($life -eq 'AGENT_DONE') { return 10 }
    if ($life -eq 'VALIDATING' -and $vs -eq 'ENQUEUED') { return 20 }
    if ($life -eq 'VALIDATING') { return 30 }
    return 80
}

function Invoke-JobLifecycleContinuationCycle {
    param([string]$RepoRoot)

    Initialize-JobIntakeStore $RepoRoot | Out-Null
    Initialize-TypedBridgeSpool $RepoRoot
    $jobsDir = Join-Path (Get-JobIntakeRoot $RepoRoot) 'jobs'
    if (-not (Test-Path -LiteralPath $jobsDir)) {
        return [pscustomobject]@{
            Status = 'IDLE'
            Reason = 'NO_JOBS'
            JobId = ''
            RequestId = ''
            Claimed = $false
            Enqueued = $false
            ApprovalReady = $false
            Parked = 0
            ActionTaken = $false
        }
    }

    $candidates = @()
    foreach ($f in @(Get-ChildItem -LiteralPath $jobsDir -Filter '*.json' -File)) {
        $rec = Read-JobIntakeJsonFile $f.FullName
        if ($null -eq $rec) { continue }
        $jobId = Get-JobIntakeRecProp $rec 'job_id'
        $life = Get-JobIntakeRecProp $rec 'lifecycle'
        if ([string]::IsNullOrWhiteSpace($jobId)) { continue }
        if (Get-Command Test-SingleJobExecutionScopeAllowsJobId -ErrorAction SilentlyContinue) {
            $scopeId = Test-SingleJobExecutionScopeAllowsJobId -JobId $jobId
            if (-not $scopeId.Allowed) { continue }
        }
        if ($life -notin @('AGENT_DONE', 'VALIDATING')) { continue }
        $candidates += , [pscustomobject]@{
            JobId    = $jobId
            Rec      = $rec
            Priority = (Get-JobLifecycleContinuationScanPriority -Rec $rec)
            Name     = $f.Name
        }
    }
    $candidates = @($candidates | Sort-Object Priority, Name)

    $last = [pscustomobject]@{
        Status = 'IDLE'
        Reason = 'NO_CANDIDATE'
        JobId = ''
        RequestId = ''
        Claimed = $false
        Enqueued = $false
        ApprovalReady = $false
        Parked = 0
        ActionTaken = $false
    }
    $parked = 0

    foreach ($c in $candidates) {
        $rec = $c.Rec
        # Refresh record — prior iteration may have written sibling state.
        $fresh = Read-JobIntakeJobRecord -RepoRoot $RepoRoot -JobId $c.JobId
        if ($null -ne $fresh) { $rec = $fresh }

        # Skip parked terminal-for-this-stage without spending action budget.
        if (Test-JobLifecycleContinuationIsParked -Rec $rec) {
            $parked++
            continue
        }

        $r = Invoke-JobLifecycleContinuationForJob -RepoRoot $RepoRoot -JobId $c.JobId -Rec $rec
        $isParkedStatus = Test-JobLifecycleContinuationIsParked -Rec (Read-JobIntakeJobRecord -RepoRoot $RepoRoot -JobId $c.JobId) `
            -Status ([string]$r.Status)
        if ($isParkedStatus -or $r.Status -in @('SKIP', 'WAITING_TYPED', 'ALREADY_ENQUEUED', 'APPROVAL_READY')) {
            $parked++
            # Keep last parked observation only if no actionable result yet.
            if (-not [bool]$last.ActionTaken) {
                $last = [pscustomobject]@{
                    Status        = 'IDLE'
                    Reason        = 'PARKED_OR_WAITING'
                    JobId         = ''
                    RequestId     = ''
                    Claimed       = $false
                    Enqueued      = $false
                    ApprovalReady = $false
                    Parked        = $parked
                    ActionTaken   = $false
                }
            }
            continue
        }

        # Mutating / fail-closed action — spend one cycle budget.
        $last = [pscustomobject]@{
            Status        = [string]$r.Status
            Reason        = [string]$r.Reason
            JobId         = [string]$r.JobId
            RequestId     = $(if ($r.PSObject.Properties['TypedRequestId']) { [string]$r.TypedRequestId } else { '' })
            Claimed       = $true
            Enqueued      = [bool]$r.Enqueued
            ApprovalReady = [bool]$r.ApprovalReady
            Parked        = $parked
            ActionTaken   = $true
        }
        break
    }
    if (-not [bool]$last.ActionTaken) {
        $last = [pscustomobject]@{
            Status        = 'IDLE'
            Reason        = $(if ($parked -gt 0) { 'PARKED_ONLY' } else { 'NO_CANDIDATE' })
            JobId         = ''
            RequestId     = ''
            Claimed       = $false
            Enqueued      = $false
            ApprovalReady = $false
            Parked        = $parked
            ActionTaken   = $false
        }
    }
    return $last
}
