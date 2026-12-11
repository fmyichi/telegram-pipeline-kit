<#
.SYNOPSIS
  LocalValidation for vendor-neutral Agent Adapter Core (no vendor runtime).
#>
[CmdletBinding()]
param([string]$RepoRoot = '')

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$here = Split-Path -Parent $PSCommandPath
. (Join-Path $here 'ApprovalGateCommon.ps1')
. (Join-Path $here 'PipelineFinalizerCommon.ps1')
. (Join-Path $here 'AgentAdapterCommon.ps1')

function Write-Val([string]$m) { Write-Host $m }

function Get-MainRepo([string]$Hint) {
    if (-not [string]::IsNullOrWhiteSpace($Hint)) {
        return (Get-FinalizerNormalizedPath (Resolve-Path -LiteralPath $Hint).Path)
    }
    return (Get-FinalizerNormalizedPath (Resolve-Path -LiteralPath (Join-Path $here '..')).Path)
}

function New-StartReq {
    param(
        [string]$RepoRoot,
        [string]$JobId,
        [string]$Sha,
        [string]$RequestId = '',
        [string]$AttemptId = '',
        [string]$Cap = 'bounded_edit',
        [string[]]$Allow = @('docs/fixtures/typed-executor/agent-adapter-contract-scope.md'),
        [hashtable]$Extra = $null
    )
    if ([string]::IsNullOrWhiteSpace($RequestId)) { $RequestId = 'aa-req-' + [guid]::NewGuid().ToString('n').Substring(0, 16) }
    if ([string]::IsNullOrWhiteSpace($AttemptId)) { $AttemptId = 'aa-att-' + [guid]::NewGuid().ToString('n').Substring(0, 16) }
    $r = @{
        schema_version     = 1
        operation          = 'START_TASK'
        operation_version  = 1
        request_id         = $RequestId
        correlation_id     = [guid]::NewGuid().ToString('n')
        job_id             = $JobId
        attempt_id         = $AttemptId
        repo               = 'example/kit-repo'
        workspace_ref      = $RepoRoot
        job_source_rel     = ('jobs/inbox/' + $JobId + '.md')
        job_sha256         = $Sha
        capability_class   = $Cap
        edit_scope         = @{ allow_paths = $Allow }
        timeout_sec        = 120
        preferred_adapter_id = 'fixture_v1'
    }
    if ($null -ne $Extra) {
        foreach ($k in $Extra.Keys) { $r[$k] = $Extra[$k] }
    }
    return $r
}

$fail = 0
$main = Get-MainRepo -Hint $RepoRoot
Write-Val 'AGENT_ADAPTER_LOCAL_VALIDATION=START'
Write-Val ("REPO={0}" -f $main)

# Hygiene: no vendor runtime launch strings as required dependency in core entry
$coreSrc = Get-Content -LiteralPath (Join-Path $main 'scripts\Invoke-AgentAdapterCore.ps1') -Raw -Encoding UTF8
$commonSrc = Get-Content -LiteralPath (Join-Path $main 'scripts\AgentAdapterCommon.ps1') -Raw -Encoding UTF8
if ($commonSrc -match '(?i)agent\.exe|cursor_api_key\s*=' -and $commonSrc -match 'Start-Process.*agent') {
    Write-Val 'VAL_NO_VENDOR_LAUNCH=FAIL'; $fail++
} else { Write-Val 'VAL_NO_VENDOR_LAUNCH=PASS' }
if ($coreSrc -match 'Invoke-Expression\b' -or $commonSrc -match 'Invoke-Expression\b') {
    Write-Val 'VAL_NO_IEX=FAIL'; $fail++
} else { Write-Val 'VAL_NO_IEX=PASS' }

# Discover
$disc = Invoke-AgentAdapterCoreRequest -Request @{
    schema_version = 1; operation = 'DISCOVER_CAPABILITIES'; operation_version = 1
    request_id = 'aa-disc-' + [guid]::NewGuid().ToString('n').Substring(0, 12)
} -RepoRoot $main
if ($disc['status'] -ne 'SUCCEEDED') { Write-Val 'VAL_DISCOVER=FAIL'; $fail++ } else { Write-Val 'VAL_DISCOVER=PASS' }

# Unknown operation / schema / capability
$u = Invoke-AgentAdapterCoreRequest -Request @{
    schema_version = 1; operation = 'NOT_REAL'; operation_version = 1; request_id = 'aa-unk-' + [guid]::NewGuid().ToString('n').Substring(0, 12)
} -RepoRoot $main
if ($u['status'] -ne 'REJECTED' -or $u['reason'] -ne 'UNKNOWN_OPERATION') { Write-Val 'VAL_UNKNOWN_OP=FAIL'; $fail++ } else { Write-Val 'VAL_UNKNOWN_OP=PASS' }

$bs = Invoke-AgentAdapterCoreRequest -Request @{
    schema_version = 99; operation = 'DISCOVER_CAPABILITIES'; operation_version = 1; request_id = 'aa-sch-' + [guid]::NewGuid().ToString('n').Substring(0, 12)
} -RepoRoot $main
if ($bs['status'] -ne 'REJECTED' -or $bs['reason'] -ne 'BAD_SCHEMA_VERSION') { Write-Val 'VAL_BAD_SCHEMA=FAIL'; $fail++ } else { Write-Val 'VAL_BAD_SCHEMA=PASS' }

# Forbidden nested
$forb = Invoke-AgentAdapterCoreRequest -Request @{
    schema_version = 1; operation = 'DISCOVER_CAPABILITIES'; operation_version = 1
    request_id = 'aa-forb-' + [guid]::NewGuid().ToString('n').Substring(0, 12)
    params = @{ nested = @{ command = 'rm -rf /' } }
} -RepoRoot $main
if ($forb['status'] -ne 'REJECTED' -or $forb['reason'] -ne 'FORBIDDEN_FIELD') { Write-Val 'VAL_FORBIDDEN=FAIL'; $fail++ } else { Write-Val 'VAL_FORBIDDEN=PASS' }

# Use a real inbox job for hash binding
$jobId = 'JOB-AGENT-ADAPTER-CONTRACT-001'
$live = Get-LiveJobInboxSha256 -RepoRoot $main -JobId $jobId
if (-not $live.Ok) {
    # Job file may be present from earlier write
    Write-Val ("VAL_JOB_LIVE=FAIL reason={0}" -f $live.Reason); $fail++
}
else {
    Write-Val 'VAL_JOB_LIVE=PASS'
    $sha = $live.Sha256

    # Unknown capability
    $uc = New-StartReq -RepoRoot $main -JobId $jobId -Sha $sha -Cap 'cursor_magic'
    $r = Invoke-AgentAdapterCoreRequest -Request $uc -RepoRoot $main
    if ($r['status'] -ne 'REJECTED' -or $r['reason'] -ne 'UNKNOWN_CAPABILITY') {
        Write-Val ("VAL_UNKNOWN_CAP=FAIL reason={0}" -f $r['reason']); $fail++
    } else { Write-Val 'VAL_UNKNOWN_CAP=PASS' }

    # Unknown adapter preference
    $ua = New-StartReq -RepoRoot $main -JobId $jobId -Sha $sha -Extra @{ preferred_adapter_id = 'not_in_allowlist' }
    $r = Invoke-AgentAdapterCoreRequest -Request $ua -RepoRoot $main
    if ($r['status'] -ne 'REJECTED' -or $r['reason'] -ne 'ADAPTER_NOT_ALLOWED') {
        Write-Val ("VAL_UNKNOWN_ADAPTER=FAIL reason={0}" -f $r['reason']); $fail++
    } else { Write-Val 'VAL_UNKNOWN_ADAPTER=PASS' }

    # Workspace mismatch
    $wm = New-StartReq -RepoRoot $main -JobId $jobId -Sha $sha
    $wm['workspace_ref'] = 'C:\Windows'
    $r = Invoke-AgentAdapterCoreRequest -Request $wm -RepoRoot $main
    if ($r['status'] -ne 'REJECTED' -or $r['reason'] -ne 'WORKSPACE_MISMATCH') {
        Write-Val ("VAL_WORKSPACE=FAIL reason={0}" -f $r['reason']); $fail++
    } else { Write-Val 'VAL_WORKSPACE=PASS' }

    # Repo mismatch
    $rm = New-StartReq -RepoRoot $main -JobId $jobId -Sha $sha
    $rm['repo'] = 'evil/other'
    $r = Invoke-AgentAdapterCoreRequest -Request $rm -RepoRoot $main
    if ($r['status'] -ne 'REJECTED' -or $r['reason'] -ne 'REPO_IDENTITY_MISMATCH') {
        Write-Val ("VAL_REPO=FAIL reason={0}" -f $r['reason']); $fail++
    } else { Write-Val 'VAL_REPO=PASS' }

    # Hash mismatch
    $hm = New-StartReq -RepoRoot $main -JobId $jobId -Sha ('a' * 64)
    $r = Invoke-AgentAdapterCoreRequest -Request $hm -RepoRoot $main
    if ($r['status'] -ne 'REJECTED' -or $r['reason'] -ne 'JOB_HASH_MISMATCH') {
        Write-Val ("VAL_HASH=FAIL reason={0}" -f $r['reason']); $fail++
    } else { Write-Val 'VAL_HASH=PASS' }

    # Path traversal in allow_paths
    $pt = New-StartReq -RepoRoot $main -JobId $jobId -Sha $sha -Allow @('../secrets.txt')
    $r = Invoke-AgentAdapterCoreRequest -Request $pt -RepoRoot $main
    if ($r['status'] -ne 'REJECTED') {
        Write-Val ("VAL_PATH_TRAV=FAIL status={0} reason={1}" -f $r['status'], $r['reason']); $fail++
    } else { Write-Val 'VAL_PATH_TRAV=PASS' }

    # Direct finalize authority field
    $ff = New-StartReq -RepoRoot $main -JobId $jobId -Sha $sha -Extra @{ finalize_apply = $true }
    $r = Invoke-AgentAdapterCoreRequest -Request $ff -RepoRoot $main
    if ($r['status'] -ne 'REJECTED' -or $r['reason'] -ne 'FORBIDDEN_FIELD') {
        Write-Val 'VAL_NO_FINALIZE_AUTH=FAIL'; $fail++
    } else { Write-Val 'VAL_NO_FINALIZE_AUTH=PASS' }

    # Happy start (fixture)
    $rid = 'aa-happy-' + [guid]::NewGuid().ToString('n').Substring(0, 16)
    $att = 'aa-happy-att-' + [guid]::NewGuid().ToString('n').Substring(0, 12)
    $ok = New-StartReq -RepoRoot $main -JobId $jobId -Sha $sha -RequestId $rid -AttemptId $att
    $r1 = Invoke-AgentAdapterCoreRequest -Request $ok -RepoRoot $main
    if ($r1['status'] -ne 'SUCCEEDED') {
        Write-Val ("VAL_START_OK=FAIL status={0} reason={1}" -f $r1['status'], $r1['reason']); $fail++
    } else { Write-Val 'VAL_START_OK=PASS' }

    # Idempotent replay
    $r2 = Invoke-AgentAdapterCoreRequest -Request $ok -RepoRoot $main
    if ($r2['status'] -ne 'SUCCEEDED') {
        Write-Val 'VAL_IDEMPOTENT=FAIL'; $fail++
    } else { Write-Val 'VAL_IDEMPOTENT=PASS' }

    # Conflict fingerprint
    $bad = New-StartReq -RepoRoot $main -JobId $jobId -Sha $sha -RequestId $rid -AttemptId ($att + 'x')
    $bad['timeout_sec'] = 121
    $r3 = Invoke-AgentAdapterCoreRequest -Request $bad -RepoRoot $main
    if ($r3['status'] -ne 'REJECTED' -or $r3['reason'] -ne 'IDEMPOTENCY_CONFLICT') {
        Write-Val ("VAL_IDEM_CONFLICT=FAIL reason={0}" -f $r3['reason']); $fail++
    } else { Write-Val 'VAL_IDEM_CONFLICT=PASS' }

    # Status / result
    $st = Invoke-AgentAdapterCoreRequest -Request @{
        schema_version = 1; operation = 'GET_TASK_STATUS'; operation_version = 1
        request_id = 'aa-st-' + [guid]::NewGuid().ToString('n').Substring(0, 12)
        attempt_id = $att; repo = 'example/kit-repo'; workspace_ref = $main
    } -RepoRoot $main
    if ($st['status'] -ne 'SUCCEEDED') { Write-Val 'VAL_GET_STATUS=FAIL'; $fail++ } else { Write-Val 'VAL_GET_STATUS=PASS' }

    $gr = Invoke-AgentAdapterCoreRequest -Request @{
        schema_version = 1; operation = 'GET_TASK_RESULT'; operation_version = 1
        request_id = 'aa-gr-' + [guid]::NewGuid().ToString('n').Substring(0, 12)
        attempt_id = $att; repo = 'example/kit-repo'; workspace_ref = $main
    } -RepoRoot $main
    if ($gr['status'] -ne 'SUCCEEDED' -or -not $gr['result']['terminal']) {
        Write-Val 'VAL_GET_RESULT=FAIL'; $fail++
    } else { Write-Val 'VAL_GET_RESULT=PASS' }

    # Terminal immutable helper
    $imm = Test-AgentAdapterTerminalImmutable -RepoRoot $main -AttemptId $att -IncomingNonTerminal @{ status = 'RUNNING' }
    if ($imm.Ok) { Write-Val 'VAL_TERMINAL_IMMUTABLE=FAIL'; $fail++ } else { Write-Val 'VAL_TERMINAL_IMMUTABLE=PASS' }

    # DISPATCH-056: external-scope declaration at the conversion boundary.
    $prevDeclFx = $script:AgentAdapterFixtureLocalValidation
    try {
        function New-AaDeclCanned {
            param([string[]]$External = $null, [switch]$IncludeExternal)
            $h = @{
                status                   = 'SUCCEEDED'
                outcome                  = @{ kind = 'completed_edit' }
                summary                  = 'fixture_v1 completed without vendor runtime'
                changed_paths            = @()
                evidence_refs            = @()
                typed_operation_requests = @()
                diagnostics              = @{ adapter = 'fixture_v1' }
                selected_adapter_id      = 'fixture_v1'
            }
            if ($IncludeExternal) { $h['external_changed_paths'] = $External }
            return $h
        }
        function Get-AaDeclOuter($Core) {
            if ($Core -is [System.Collections.IDictionary] -and $Core.Contains('result')) { return $Core['result'] }
            return $null
        }
        function Get-AaDeclField($Node, [string]$Name) {
            if ($null -eq $Node) { return '' }
            if ($Node -is [System.Collections.IDictionary]) {
                if ($Node.Contains($Name)) { return [string]$Node[$Name] }
                return ''
            }
            $p = $Node.PSObject.Properties[$Name]
            if ($null -eq $p) { return '' }
            return [string]$p.Value
        }
        function Get-AaDeclHasKey($Node, [string]$Name) {
            if ($null -eq $Node) { return $false }
            if ($Node -is [System.Collections.IDictionary]) { return $Node.Contains($Name) }
            return ($null -ne $Node.PSObject.Properties[$Name])
        }
        function Get-AaDeclChild($Node, [string]$Name) {
            if ($null -eq $Node) { return $null }
            if ($Node -is [System.Collections.IDictionary] -and $Node.Contains($Name)) { return $Node[$Name] }
            if ($Node -isnot [System.Collections.IDictionary] -and $null -ne $Node.PSObject.Properties[$Name]) { return $Node.$Name }
            return $null
        }
        $extExtra = @{
            external_allow_paths = @('output/diagnostics')
            external_report_abs  = 'C:\fixture\external-report.md'
        }
        $script:AgentAdapterFixtureLocalValidation = @{ CannedAdapterResult = (New-AaDeclCanned) }
        $miss = Invoke-AgentAdapterCoreRequest -Request (New-StartReq -RepoRoot $main -JobId $jobId -Sha $sha -Extra $extExtra) -RepoRoot $main
        $missOuter = Get-AaDeclOuter $miss
        $missPayload = Get-AaDeclChild $missOuter 'result'
        $missDiag = ''
        $missDiagNode = Get-AaDeclChild $missPayload 'diagnostics'
        if ($missDiagNode -is [System.Collections.IDictionary] -and $missDiagNode.Contains('external_declared_changes_defect')) {
            $missDiag = [string]$missDiagNode['external_declared_changes_defect']
        }
        elseif ($null -ne $missDiagNode -and $null -ne $missDiagNode.PSObject.Properties['external_declared_changes_defect']) {
            $missDiag = [string]$missDiagNode.external_declared_changes_defect
        }
        $missTask = Get-AaDeclField $missOuter 'task_status'
        $missSummary = Get-AaDeclField $missPayload 'summary'
        if ($missTask -eq 'FAILED' -and $missSummary -eq 'EXTERNAL_DECLARED_CHANGES_MISSING' -and $missDiag -eq 'missing') {
            Write-Val 'VAL_EXT_DECL_MISSING_FAILS=PASS'
        }
        else {
            Write-Val ("VAL_EXT_DECL_MISSING_FAILS=FAIL task={0} summary={1} defect={2}" -f $missTask, $missSummary, $missDiag)
            $fail++
        }

        $script:AgentAdapterFixtureLocalValidation = @{ CannedAdapterResult = (New-AaDeclCanned -External @('output/diagnostics/note.txt') -IncludeExternal) }
        $present = Invoke-AgentAdapterCoreRequest -Request (New-StartReq -RepoRoot $main -JobId $jobId -Sha $sha -Extra $extExtra) -RepoRoot $main
        $presentOuter = Get-AaDeclOuter $present
        $presentPayload = Get-AaDeclChild $presentOuter 'result'
        $presentRaw = Get-AaDeclChild $presentPayload 'external_changed_paths'
        $presentPaths = New-Object System.Collections.Generic.List[string]
        if ($presentRaw -is [string]) { [void]$presentPaths.Add($presentRaw) }
        elseif ($null -ne $presentRaw) { foreach ($pp in @($presentRaw)) { if ($null -ne $pp) { [void]$presentPaths.Add([string]$pp) } } }
        $presentTask = Get-AaDeclField $presentOuter 'task_status'
        $presentSummary = Get-AaDeclField $presentPayload 'summary'
        if ($presentTask -eq 'SUCCEEDED' -and $presentSummary -eq 'fixture_v1 completed without vendor runtime' -and $presentPaths.Count -eq 1 -and $presentPaths[0] -eq 'output/diagnostics/note.txt') {
            Write-Val 'VAL_EXT_DECL_PRESENT_OK=PASS'
        }
        else {
            Write-Val ("VAL_EXT_DECL_PRESENT_OK=FAIL task={0} summary={1} paths={2}" -f $presentTask, $presentSummary, ($presentPaths -join ','))
            $fail++
        }

        $script:AgentAdapterFixtureLocalValidation = @{ CannedAdapterResult = (New-AaDeclCanned) }
        $plain = Invoke-AgentAdapterCoreRequest -Request (New-StartReq -RepoRoot $main -JobId $jobId -Sha $sha) -RepoRoot $main
        $plainOuter = Get-AaDeclOuter $plain
        $plainPayload = Get-AaDeclChild $plainOuter 'result'
        $plainTask = Get-AaDeclField $plainOuter 'task_status'
        $plainSummary = Get-AaDeclField $plainPayload 'summary'
        $plainHas = Get-AaDeclHasKey $plainPayload 'external_changed_paths'
        if ($plainTask -eq 'SUCCEEDED' -and $plainSummary -eq 'fixture_v1 completed without vendor runtime' -and -not $plainHas) {
            Write-Val 'VAL_EXT_DECL_NOT_REQUIRED=PASS'
        }
        else {
            Write-Val ("VAL_EXT_DECL_NOT_REQUIRED=FAIL task={0} summary={1} hasKey={2}" -f $plainTask, $plainSummary, $plainHas)
            $fail++
        }

        # DISPATCH-075: empty list is a declaration; missing and JSON null stay refused.
        function Get-AaDeclDiagValue($Payload, [string]$Name) {
            $node = Get-AaDeclChild $Payload 'diagnostics'
            if ($node -is [System.Collections.IDictionary] -and $node.Contains($Name)) { return [string]$node[$Name] }
            if ($null -ne $node -and $null -ne $node.PSObject.Properties[$Name]) { return [string]$node.$Name }
            return ''
        }
        function Get-AaDeclPathList($Payload) {
            $raw = Get-AaDeclChild $Payload 'external_changed_paths'
            $list = New-Object System.Collections.Generic.List[string]
            if ($null -eq $raw) { return $list }
            if ($raw -is [string]) { [void]$list.Add($raw); return $list }
            foreach ($item in @($raw)) {
                if ($null -ne $item) { [void]$list.Add([string]$item) }
            }
            return $list
        }
        $emptyCanned = New-AaDeclCanned
        $emptyCanned['external_changed_paths'] = @()
        $script:AgentAdapterFixtureLocalValidation = @{ CannedAdapterResult = $emptyCanned }
        $empty = Invoke-AgentAdapterCoreRequest -Request (New-StartReq -RepoRoot $main -JobId $jobId -Sha $sha -Extra $extExtra) -RepoRoot $main
        $emptyOuter = Get-AaDeclOuter $empty
        $emptyPayload = Get-AaDeclChild $emptyOuter 'result'
        # A function return of an empty list becomes null. Read the field here.
        $emptyRaw = $null
        if ($emptyPayload -is [System.Collections.IDictionary] -and $emptyPayload.Contains('external_changed_paths')) {
            $emptyRaw = $emptyPayload['external_changed_paths']
        }
        $emptyCount = 0
        $emptyIsList = ($null -ne $emptyRaw) -and ($emptyRaw -is [System.Collections.IEnumerable]) -and -not ($emptyRaw -is [string])
        if ($emptyIsList) { foreach ($one in $emptyRaw) { $emptyCount++ } }
        $emptyTask = Get-AaDeclField $emptyOuter 'task_status'
        $emptySummary = Get-AaDeclField $emptyPayload 'summary'
        if ($emptyTask -eq 'SUCCEEDED' -and $emptySummary -eq 'fixture_v1 completed without vendor runtime' -and (Get-AaDeclHasKey $emptyPayload 'external_changed_paths') -and $emptyIsList -and $emptyCount -eq 0) {
            Write-Val 'VAL_EXT_DECL_EMPTY_ACCEPTED=PASS'
        }
        else {
            Write-Val ("VAL_EXT_DECL_EMPTY_ACCEPTED=FAIL task={0} summary={1} list={2} count={3}" -f $emptyTask, $emptySummary, $emptyIsList, $emptyCount)
            $fail++
        }

        $script:AgentAdapterFixtureLocalValidation = @{ CannedAdapterResult = (New-AaDeclCanned) }
        $stillMiss = Invoke-AgentAdapterCoreRequest -Request (New-StartReq -RepoRoot $main -JobId $jobId -Sha $sha -Extra $extExtra) -RepoRoot $main
        $stillMissOuter = Get-AaDeclOuter $stillMiss
        $stillMissPayload = Get-AaDeclChild $stillMissOuter 'result'
        $stillMissTask = Get-AaDeclField $stillMissOuter 'task_status'
        $stillMissSummary = Get-AaDeclField $stillMissPayload 'summary'
        $stillMissDefect = Get-AaDeclDiagValue $stillMissPayload 'external_declared_changes_defect'
        if ($stillMissTask -eq 'FAILED' -and $stillMissSummary -eq 'EXTERNAL_DECLARED_CHANGES_MISSING' -and $stillMissDefect -eq 'missing') {
            Write-Val 'VAL_EXT_DECL_MISSING_STILL_MISSING=PASS'
        }
        else {
            Write-Val ("VAL_EXT_DECL_MISSING_STILL_MISSING=FAIL task={0} summary={1} defect={2}" -f $stillMissTask, $stillMissSummary, $stillMissDefect)
            $fail++
        }

        $nullCanned = New-AaDeclCanned
        $nullCanned['external_changed_paths'] = $null
        $script:AgentAdapterFixtureLocalValidation = @{ CannedAdapterResult = $nullCanned }
        $nullDecl = Invoke-AgentAdapterCoreRequest -Request (New-StartReq -RepoRoot $main -JobId $jobId -Sha $sha -Extra $extExtra) -RepoRoot $main
        $nullOuter = Get-AaDeclOuter $nullDecl
        $nullPayload = Get-AaDeclChild $nullOuter 'result'
        $nullTask = Get-AaDeclField $nullOuter 'task_status'
        $nullSummary = Get-AaDeclField $nullPayload 'summary'
        $nullDefect = Get-AaDeclDiagValue $nullPayload 'external_declared_changes_defect'
        $nullShape = Get-AaDeclDiagValue $nullPayload 'external_changed_paths_shape'
        if ($nullTask -eq 'FAILED' -and $nullSummary -eq 'EXTERNAL_DECLARED_CHANGES_MISSING' -and $nullDefect -eq 'invalid' -and $nullShape -eq 'null') {
            Write-Val 'VAL_EXT_DECL_NULL_INVALID=PASS'
        }
        else {
            Write-Val ("VAL_EXT_DECL_NULL_INVALID=FAIL task={0} summary={1} defect={2} shape={3}" -f $nullTask, $nullSummary, $nullDefect, $nullShape)
            $fail++
        }

        $script:AgentAdapterFixtureLocalValidation = @{ CannedAdapterResult = (New-AaDeclCanned -External @('output/diagnostics/a.txt', 'output/diagnostics/b.txt') -IncludeExternal) }
        $kept = Invoke-AgentAdapterCoreRequest -Request (New-StartReq -RepoRoot $main -JobId $jobId -Sha $sha -Extra $extExtra) -RepoRoot $main
        $keptOuter = Get-AaDeclOuter $kept
        $keptPayload = Get-AaDeclChild $keptOuter 'result'
        $keptPaths = Get-AaDeclPathList $keptPayload
        $keptTask = Get-AaDeclField $keptOuter 'task_status'
        $keptSummary = Get-AaDeclField $keptPayload 'summary'
        if ($keptTask -eq 'SUCCEEDED' -and $keptSummary -eq 'fixture_v1 completed without vendor runtime' -and $keptPaths.Count -eq 2 -and $keptPaths[0] -eq 'output/diagnostics/a.txt' -and $keptPaths[1] -eq 'output/diagnostics/b.txt') {
            Write-Val 'VAL_EXT_DECL_NONEMPTY_PRESERVED=PASS'
        }
        else {
            Write-Val ("VAL_EXT_DECL_NONEMPTY_PRESERVED=FAIL task={0} summary={1} paths={2}" -f $keptTask, $keptSummary, ($keptPaths -join ','))
            $fail++
        }
    }
    finally {
        $script:AgentAdapterFixtureLocalValidation = $prevDeclFx
    }

    # Concurrent claim on same pending file
    $att2 = 'aa-race-' + [guid]::NewGuid().ToString('n').Substring(0, 16)
    Initialize-AgentAdapterSpool $main
    $pend = Join-Path (Get-AgentAdapterTasksDir -RepoRoot $main -Leaf 'pending') ($att2 + '.json')
    Set-Content -LiteralPath $pend -Value '{"status":"PENDING"}' -Encoding UTF8
    $jobA = Start-Job -ScriptBlock {
        param($Repo, $Here, $Name)
        . (Join-Path $Here 'PipelineFinalizerCommon.ps1')
        . (Join-Path $Here 'AgentAdapterCommon.ps1')
        $src = Join-Path (Get-AgentAdapterTasksDir -RepoRoot $Repo -Leaf 'pending') $Name
        $dst = Join-Path (Get-AgentAdapterTasksDir -RepoRoot $Repo -Leaf 'processing') $Name
        return (Move-AgentAdapterAtomic -Source $src -Destination $dst)
    } -ArgumentList $main, $here, ($att2 + '.json')
    $jobB = Start-Job -ScriptBlock {
        param($Repo, $Here, $Name)
        . (Join-Path $Here 'PipelineFinalizerCommon.ps1')
        . (Join-Path $Here 'AgentAdapterCommon.ps1')
        $src = Join-Path (Get-AgentAdapterTasksDir -RepoRoot $Repo -Leaf 'pending') $Name
        $dst = Join-Path (Get-AgentAdapterTasksDir -RepoRoot $Repo -Leaf 'processing') $Name
        return (Move-AgentAdapterAtomic -Source $src -Destination $dst)
    } -ArgumentList $main, $here, ($att2 + '.json')
    $ra = Receive-Job -Job $jobA -Wait
    $rb = Receive-Job -Job $jobB -Wait
    Remove-Job -Job $jobA, $jobB -Force -ErrorAction SilentlyContinue
    $wins = @(@($ra) + @($rb) | Where-Object { $_ -and $_.Ok -eq $true })
    $losses = @(@($ra) + @($rb) | Where-Object { $_ -and $_.Ok -ne $true })
    if (@($wins).Count -ne 1 -or @($losses).Count -ne 1) {
        Write-Val ("VAL_CONCURRENT_CLAIM=FAIL w={0} l={1}" -f @($wins).Count, @($losses).Count); $fail++
    } else { Write-Val 'VAL_CONCURRENT_CLAIM=PASS' }
    Get-ChildItem (Get-AgentAdapterTasksDir -RepoRoot $main -Leaf 'processing') -Filter ($att2 + '*') -ErrorAction SilentlyContinue |
        Remove-Item -Force -ErrorAction SilentlyContinue

    # Stale recover
    $att3 = 'aa-stale-' + [guid]::NewGuid().ToString('n').Substring(0, 16)
    $stale = Join-Path (Get-AgentAdapterTasksDir -RepoRoot $main -Leaf 'processing') ($att3 + '.json')
    Set-Content -LiteralPath $stale -Value '{}' -Encoding UTF8
    (Get-Item $stale).LastWriteTime = (Get-Date).AddSeconds(-10000)
    $recN = Recover-AgentAdapterStaleProcessing -RepoRoot $main -StaleSec 60
    if ($recN -lt 1) { Write-Val 'VAL_STALE=FAIL'; $fail++ } else { Write-Val 'VAL_STALE=PASS' }

    # Typed op handoff reject unknown
    $th = Test-AgentAdapterTypedOpHandoff -Requests @(@{ operation = 'HACK_SHELL' })
    if ($th.Ok) { Write-Val 'VAL_TYPED_OP_REJECT=FAIL'; $fail++ } else { Write-Val 'VAL_TYPED_OP_REJECT=PASS' }

    $th2 = Test-AgentAdapterTypedOpHandoff -Requests @(@{ operation = 'REPO_STATUS'; operation_version = 1 })
    if (-not $th2.Ok) { Write-Val 'VAL_TYPED_OP_OK=FAIL'; $fail++ } else { Write-Val 'VAL_TYPED_OP_OK=PASS' }

    # Cancel already terminal
    $c = Invoke-AgentAdapterCoreRequest -Request @{
        schema_version = 1; operation = 'CANCEL_TASK'; operation_version = 1
        request_id = 'aa-can-' + [guid]::NewGuid().ToString('n').Substring(0, 12)
        attempt_id = $att
    } -RepoRoot $main
    if ($c['status'] -ne 'SUCCEEDED') { Write-Val 'VAL_CANCEL_TERMINAL=FAIL'; $fail++ } else { Write-Val 'VAL_CANCEL_TERMINAL=PASS' }

    # Secret redaction
    $red = Protect-AgentAdapterSecrets @{ note = ('TELEGRAM_' + 'BOT_TOKEN=abc'); approval_token = 'xyz' }
    if ($red['approval_token'] -ne '[REDACTED]') { Write-Val 'VAL_REDACT=FAIL'; $fail++ } else { Write-Val 'VAL_REDACT=PASS' }
}

# Scope violation on result paths
$sv = Test-AgentAdapterEditScopePath -Rel 'scripts/evil.ps1' -AllowPaths @('docs/fixtures/')
if ($sv) { Write-Val 'VAL_SCOPE_CHECK=FAIL'; $fail++ } else { Write-Val 'VAL_SCOPE_CHECK=PASS' }

# DISPATCH-021: ConvertTo unwraps ForEach/Where pipeline-wrapped path strings
$wrapP1 = 'docs/fixtures/typed-executor/agent-adapter-contract-scope.md'
$wrapP2 = 'docs/fixtures/typed-executor/agent-adapter-contract-other.md'
$wrappedCp = @(
    @($wrapP1, $wrapP2) |
        ForEach-Object { [string]$_ } |
        Where-Object { -not [string]::IsNullOrWhiteSpace($_) }
)
$wrapShapeOk = ($wrappedCp.Count -eq 2) -and ($wrappedCp[0] -is [pscustomobject]) -and ($wrappedCp[0] -is [string])
$convWrap = ConvertTo-AgentAdapterHashtable @{
    status         = 'SUCCEEDED'
    summary        = 'wrapped-string-convert'
    changed_paths  = $wrappedCp
}
$cpWrap = @($convWrap['changed_paths'])
if (-not $wrapShapeOk -or $cpWrap.Count -ne 2 -or
    -not ($cpWrap[0] -is [string]) -or -not ($cpWrap[1] -is [string]) -or
    ($cpWrap[0] -is [hashtable]) -or ($cpWrap[1] -is [hashtable]) -or
    [string]$cpWrap[0] -ne $wrapP1 -or [string]$cpWrap[1] -ne $wrapP2) {
    Write-Val ("VAL_CONVERT_WRAPPED_STRING=FAIL shape={0} c0={1} c1={2}" -f `
        $wrapShapeOk,
        $(if ($cpWrap.Count -gt 0) { $cpWrap[0].GetType().FullName + ':' + $cpWrap[0] } else { 'missing' }),
        $(if ($cpWrap.Count -gt 1) { $cpWrap[1].GetType().FullName + ':' + $cpWrap[1] } else { 'missing' }))
    $fail++
}
else { Write-Val 'VAL_CONVERT_WRAPPED_STRING=PASS' }

# DISPATCH-017: generic family still enforces SCOPE_VIOLATION with diagnostics
$script:AgentAdapterFixtureLocalValidation = $null
try {
    $jobScope = 'JOB-AGENT-ADAPTER-CONTRACT-001'
    $liveScope = Get-LiveJobInboxSha256 -RepoRoot $main -JobId $jobScope
    if (-not $liveScope.Ok) {
        Write-Val ("VAL_GENERIC_SCOPE_STILL_ENFORCED=FAIL live={0}" -f $liveScope.Reason); $fail++
    }
    else {
        $allowScope = @('docs/fixtures/typed-executor/agent-adapter-contract-scope.md')
        $evilScope = 'scripts/evil-out-of-scope.ps1'
        $script:AgentAdapterFixtureLocalValidation = @{
            CannedAdapterResult = @{
                status = 'SUCCEEDED'
                outcome = @{ kind = 'completed_edit' }
                summary = 'fixture-with-out-of-scope-path'
                changed_paths = @($allowScope[0], $evilScope)
                evidence_refs = @()
                typed_operation_requests = @()
                diagnostics = @{ adapter = 'fixture_v1' }
                selected_adapter_id = 'fixture_v1'
            }
        }
        $attScope = 'aa-scope-' + [guid]::NewGuid().ToString('n').Substring(0, 12)
        $ridScope = 'aa-scope-req-' + [guid]::NewGuid().ToString('n').Substring(0, 12)
        $reqScope = New-StartReq -RepoRoot $main -JobId $jobScope -Sha $liveScope.Sha256 `
            -RequestId $ridScope -AttemptId $attScope -Allow $allowScope
        $rScope = ConvertTo-AgentAdapterHashtable (Invoke-AgentAdapterCoreRequest -Request $reqScope -RepoRoot $main)
        $payloadScope = $null
        if ($null -ne $rScope -and $rScope.ContainsKey('result') -and $null -ne $rScope['result']) {
            $innerScope = ConvertTo-AgentAdapterHashtable $rScope['result']
            if ($null -ne $innerScope -and $innerScope.ContainsKey('result') -and $null -ne $innerScope['result']) {
                $payloadScope = ConvertTo-AgentAdapterHashtable $innerScope['result']
            }
        }
        $diagScope = @{}
        if ($null -ne $payloadScope -and $payloadScope.ContainsKey('diagnostics') -and $null -ne $payloadScope['diagnostics']) {
            $diagScope = ConvertTo-AgentAdapterHashtable $payloadScope['diagnostics']
            if ($null -eq $diagScope) { $diagScope = @{} }
        }
        $preWipeScope = @()
        if ($diagScope.ContainsKey('pre_rewrite_changed_paths')) {
            $preWipeScope = @($diagScope['pre_rewrite_changed_paths'] | ForEach-Object { [string]$_ })
        }
        $svPath = [string]$diagScope['scope_violation_path']
        if ([string]$rScope['status'] -ne 'SUCCEEDED' -or
            $null -eq $payloadScope -or [string]$payloadScope['status'] -ne 'FAILED' -or
            [string]$payloadScope['summary'] -ne 'SCOPE_VIOLATION' -or
            $svPath -ne $evilScope -or
            ($preWipeScope -notcontains $evilScope)) {
            Write-Val ("VAL_GENERIC_SCOPE_STILL_ENFORCED=FAIL core={0} task={1} sum={2} sv_path={3} pre={4}" -f `
                $rScope['status'], $(if ($payloadScope) { $payloadScope['status'] } else { 'null' }), `
                $(if ($payloadScope) { $payloadScope['summary'] } else { '' }), $svPath, ($preWipeScope -join '|'))
            $fail++
        }
        else { Write-Val 'VAL_GENERIC_SCOPE_STILL_ENFORCED=PASS' }
    }
}
finally {
    $script:AgentAdapterFixtureLocalValidation = $null
}


# --- DISPATCH-013 binding cases + literal guard ---
$bindFx = Join-Path $env:TEMP ('aa-bind-' + [guid]::NewGuid().ToString('n'))
New-Item -ItemType Directory -Force -Path $bindFx | Out-Null
try {
    . (Join-Path $here 'RepoBindingCommon.ps1')
    function New-AaBindWorktree([string]$Dir, [string]$RemoteUrl) {
        New-Item -ItemType Directory -Force -Path $Dir | Out-Null
        $prev = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
        $null = & git -C $Dir init 2>&1
        $null = & git -C $Dir config user.email 'aa@bind.invalid' 2>&1
        $null = & git -C $Dir config user.name 'aabind' 2>&1
        Set-Content -LiteralPath (Join-Path $Dir 'README.md') -Value "aa`n" -Encoding UTF8
        $null = & git -C $Dir add -- README.md 2>&1
        $null = & git -C $Dir commit -m 'aa' 2>&1
        $null = & git -C $Dir remote add origin $RemoteUrl 2>&1
        $ErrorActionPreference = $prev
        return (Get-FinalizerNormalizedPath (Resolve-Path -LiteralPath $Dir).Path)
    }
    $tgRoot = New-AaBindWorktree -Dir (Join-Path $bindFx 'tg') -RemoteUrl 'https://github.com/example/served-repo.git'
    $otherRoot = New-AaBindWorktree -Dir (Join-Path $bindFx 'other') -RemoteUrl 'https://github.com/synthowner/OtherRepo.git'
    $bindCfg = Join-Path $bindFx 'repo-binding.json'
    $utf8nb = New-Object System.Text.UTF8Encoding $false
    [System.IO.File]::WriteAllText($bindCfg, ((@{ repo = 'example/served-repo'; bound_at_utc = '2026-11-14T00:00:00Z'; bound_by = 'fixture' } | ConvertTo-Json -Compress) + "`n"), $utf8nb)
    $env:PIPELINE_REPO_BINDING_PATH = $bindCfg
    Clear-PipelineRepoBindingCache

    $matchReq = @{ repo = 'example/served-repo'; workspace_ref = $tgRoot }
    $m1 = Resolve-AgentAdapterWorkspace -Request $matchReq -DefaultRepoRoot $tgRoot
    if ($m1.Ok) { Write-Val 'VAL_ADAPTER_BIND_MATCH=PASS' } else { Write-Val ("VAL_ADAPTER_BIND_MATCH=FAIL reason={0}" -f $m1.Reason); $fail++ }

    $reqMis = @{ repo = 'example/kit-repo'; workspace_ref = $tgRoot }
    $m2 = Resolve-AgentAdapterWorkspace -Request $reqMis -DefaultRepoRoot $tgRoot
    if (-not $m2.Ok -and $m2.Reason -eq 'REPO_IDENTITY_MISMATCH') { Write-Val 'VAL_ADAPTER_BIND_REQ_MISMATCH=PASS' }
    else { Write-Val ("VAL_ADAPTER_BIND_REQ_MISMATCH=FAIL ok={0} reason={1}" -f $m2.Ok, $m2.Reason); $fail++ }

    $wsMis = @{ repo = 'example/served-repo'; workspace_ref = $otherRoot }
    $m3 = Resolve-AgentAdapterWorkspace -Request $wsMis -DefaultRepoRoot $otherRoot
    if (-not $m3.Ok -and $m3.Reason -eq 'REPO_IDENTITY_MISMATCH') { Write-Val 'VAL_ADAPTER_BIND_WS_MISMATCH=PASS' }
    else { Write-Val ("VAL_ADAPTER_BIND_WS_MISMATCH=FAIL ok={0} reason={1}" -f $m3.Ok, $m3.Reason); $fail++ }

    Remove-Item Env:PIPELINE_REPO_BINDING_PATH -ErrorAction SilentlyContinue
    Clear-PipelineRepoBindingCache
    $defReq = @{ repo = 'example/kit-repo'; workspace_ref = $main }
    $m4 = Resolve-AgentAdapterWorkspace -Request $defReq -DefaultRepoRoot $main
    if ($m4.Ok) { Write-Val 'VAL_ADAPTER_BIND_DEFAULT=PASS' } else { Write-Val ("VAL_ADAPTER_BIND_DEFAULT=FAIL reason={0}" -f $m4.Reason); $fail++ }
}
finally {
    Remove-Item Env:PIPELINE_REPO_BINDING_PATH -ErrorAction SilentlyContinue
    if (Get-Command Clear-PipelineRepoBindingCache -ErrorAction SilentlyContinue) { Clear-PipelineRepoBindingCache }
    try { Remove-Item -LiteralPath $bindFx -Recurse -Force -ErrorAction SilentlyContinue } catch { }
}

# Literal guard (DISPATCH-013 Rev2 allowlist)
$lit = 'example/kit-repo'
$guardFail = 0
$scriptsRoot = Join-Path $main 'scripts'
Get-ChildItem -LiteralPath $scriptsRoot -Recurse -Filter '*.ps1' -File | ForEach-Object {
    $name = $_.Name
    $rel = $_.FullName.Substring($scriptsRoot.Length).TrimStart('\','/') -replace '\\','/'
    $allowed = ($name -eq 'RepoBindingCommon.ps1') -or ($name -eq 'TelegramDevEntryCommon.ps1') -or ($name -match '^Invoke-.*Validation\.ps1$')
    if ($allowed) { return }
    foreach ($line in [System.IO.File]::ReadLines($_.FullName)) {
        if ($line.Contains($lit)) {
            Write-Val ("VAL_LITERAL_GUARD=FAIL file=scripts/{0}" -f $rel)
            $guardFail++
            break
        }
    }
}
if ($guardFail -eq 0) { Write-Val 'VAL_LITERAL_GUARD=PASS' } else { $fail += $guardFail }

Write-Val ("AGENT_ADAPTER_LOCAL_VALIDATION_FAILS={0}" -f $fail)
if ($fail -eq 0) {
    Write-Val 'AGENT_ADAPTER_LOCAL_VALIDATION=PASS'
    exit 0
}
Write-Val 'AGENT_ADAPTER_LOCAL_VALIDATION=FAIL'
exit 1
