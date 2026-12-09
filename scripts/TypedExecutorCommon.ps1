<#
.SYNOPSIS
  Typed Executor MVP shared helpers (dot-source only).
.DESCRIPTION
  Validates typed requests, runs allowlisted operations, audits under
  .pipeline-local/typed-executor/. No arbitrary shell field is accepted.
#>

Set-StrictMode -Version Latest

$script:TypedExecutorId = 'typed-executor-local-v1'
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
    throw 'RepoBindingCommon must be available before TypedExecutorCommon'
}
$fixedOpDir = $PSScriptRoot
if ([string]::IsNullOrWhiteSpace($fixedOpDir) -and $MyInvocation.MyCommand.Path) {
    $fixedOpDir = Split-Path -Parent $MyInvocation.MyCommand.Path
}
if (-not [string]::IsNullOrWhiteSpace($fixedOpDir)) {
    $fixedOp = Join-Path $fixedOpDir 'RegisteredOperationCommon.ps1'
    if (Test-Path -LiteralPath $fixedOp) { . $fixedOp }
    $extScript = Join-Path $fixedOpDir 'ExternalWorkspaceCommon.ps1'
    if (Test-Path -LiteralPath $extScript) { . $extScript }
}
$script:TypedExecutorExpectedRepo = [string]$script:PipelineRepoBindingDefaultRepo
$script:TypedExecutorSchemaVersion = 1
$script:TypedExecutorDefaultTimeoutSec = 120

$script:TypedExecutorForbiddenKeys = @(
    'command', 'shell', 'powershell', 'bash', 'cmd', 'script', 'iex',
    'invoke_expression', 'argv', 'executable', 'cwd_override',
    'script_path', 'scriptpath', 'executable_path', 'exepath',
    'bot_token', 'api_token', 'password', 'secret', 'telegram_bot_token'
)

$script:TypedExecutorOps = @{
    'REPO_STATUS'     = 1
    'READ_JOB_STATE'  = 1
    'RUN_VALIDATION'  = 1
    'VERIFY_REMOTE'   = 1
    'FINALIZE_JOB'    = 1
    'SYNC_REPOSITORY' = 1
    'RUN_REGISTERED_OPERATION' = 1
    'RUN_EXTERNAL_SCRIPT' = 1
}

# suite -> fixed script + fixed argv (never caller-supplied)
$script:TypedExecutorSuites = @{
    'approval_gate_local' = @{
        RelScript = 'scripts/Receive-TelegramApprovals.ps1'
        Args      = @('-LocalValidation')
        RequiresJobAuth = $false
    }
    'finalizer_local' = @{
        RelScript = 'scripts/Invoke-PipelineFinalizerValidation.ps1'
        Args      = @()
        RequiresJobAuth = $false
    }
    'ready_runner_local' = @{
        RelScript = 'scripts/Invoke-ReadyFinalizerRunnerValidation.ps1'
        Args      = @()
        RequiresJobAuth = $false
    }
    'control_plane_host_local' = @{
        RelScript = 'scripts/Invoke-PipelineControlPlaneHostValidation.ps1'
        Args      = @()
        RequiresJobAuth = $false
    }
    # Pipeline-owned fixed suites for E2E-011 / E2E-012 (never caller-chosen path).
    'mobile_first_telegram_e2e_011' = @{
        RelScript = 'scripts/Invoke-MobileFirstProofValidation.ps1'
        Args      = @('-SuiteId', 'mobile_first_telegram_e2e_011')
        RequiresJobAuth = $false
    }
    'mobile_first_telegram_e2e_012' = @{
        RelScript = 'scripts/Invoke-MobileFirstProofValidation.ps1'
        Args      = @('-SuiteId', 'mobile_first_telegram_e2e_012')
        RequiresJobAuth = $false
    }
}

function Get-TypedExecutorAuditDir([string]$RepoRoot) {
    return (Join-Path $RepoRoot '.pipeline-local\typed-executor')
}

function Get-TypedExecutorIdempotencyPath([string]$RepoRoot) {
    return (Join-Path (Get-TypedExecutorAuditDir $RepoRoot) 'idempotency.json')
}

function ConvertTo-TypedHashtable($Obj) {
    if ($null -eq $Obj) { return $null }
    if ($Obj -is [hashtable]) {
        $out = @{}
        foreach ($k in $Obj.Keys) { $out[[string]$k] = ConvertTo-TypedHashtable $Obj[$k] }
        return $out
    }
    if ($Obj -is [System.Collections.IDictionary]) {
        $out = @{}
        foreach ($k in @($Obj.Keys)) { $out[[string]$k] = ConvertTo-TypedHashtable $Obj[$k] }
        return $out
    }
    if ($Obj -is [pscustomobject]) {
        $out = @{}
        foreach ($p in $Obj.PSObject.Properties) {
            $out[[string]$p.Name] = ConvertTo-TypedHashtable $p.Value
        }
        return $out
    }
    if ($Obj -is [System.Collections.IEnumerable] -and -not ($Obj -is [string])) {
        $list = New-Object System.Collections.Generic.List[object]
        foreach ($item in $Obj) { [void]$list.Add((ConvertTo-TypedHashtable $item)) }
        return @($list.ToArray())
    }
    return $Obj
}

function Test-TypedForbiddenFields {
    param($Node, [string]$Path = '')
    if ($null -eq $Node) {
        return [pscustomobject]@{ Ok = $true; Reason = ''; Path = '' }
    }
    if ($Node -is [hashtable] -or $Node -is [System.Collections.IDictionary]) {
        foreach ($k in @($Node.Keys)) {
            $key = [string]$k
            $childPath = if ($Path) { "$Path.$key" } else { $key }
            $kl = $key.ToLowerInvariant()
            foreach ($bad in $script:TypedExecutorForbiddenKeys) {
                if ($kl -eq $bad -or $kl -replace '_', '' -eq ($bad -replace '_', '')) {
                    return [pscustomobject]@{ Ok = $false; Reason = 'FORBIDDEN_FIELD'; Path = $childPath }
                }
            }
            if ($kl -match '(script.?path|executable|invoke.?expression)') {
                return [pscustomobject]@{ Ok = $false; Reason = 'FORBIDDEN_FIELD'; Path = $childPath }
            }
            $sub = Test-TypedForbiddenFields -Node $Node[$k] -Path $childPath
            if (-not $sub.Ok) { return $sub }
        }
        return [pscustomobject]@{ Ok = $true; Reason = ''; Path = '' }
    }
    if ($Node -is [System.Collections.IEnumerable] -and -not ($Node -is [string])) {
        $i = 0
        foreach ($item in $Node) {
            $sub = Test-TypedForbiddenFields -Node $item -Path ("{0}[{1}]" -f $Path, $i)
            if (-not $sub.Ok) { return $sub }
            $i++
        }
    }
    return [pscustomobject]@{ Ok = $true; Reason = ''; Path = '' }
}

function Get-TypedRequestFingerprint([hashtable]$Request) {
    # Stable fingerprint excluding nothing material; sort keys.
    $json = ConvertTo-TypedCanonicalJson $Request
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        $bytes = [System.Text.Encoding]::UTF8.GetBytes($json)
        $hash = $sha.ComputeHash($bytes)
        return ([BitConverter]::ToString($hash) -replace '-', '').ToLowerInvariant()
    }
    finally { $sha.Dispose() }
}

function ConvertTo-TypedCanonicalJson($Obj) {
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
            [void]$parts.Add(('"' + $k + '":' + (ConvertTo-TypedCanonicalJson $Obj[$k])))
        }
        return '{' + ($parts -join ',') + '}'
    }
    if ($Obj -is [System.Collections.IEnumerable]) {
        $parts = New-Object System.Collections.Generic.List[string]
        foreach ($item in $Obj) { [void]$parts.Add((ConvertTo-TypedCanonicalJson $item)) }
        return '[' + ($parts -join ',') + ']'
    }
    return ('"' + ([string]$Obj -replace '\\', '\\\\' -replace '"', '\"') + '"')
}

function Read-TypedIdempotencyStore([string]$Path) {
    if (-not (Test-Path -LiteralPath $Path)) { return @{} }
    try {
        $raw = Get-Content -LiteralPath $Path -Raw -Encoding UTF8
        if ([string]::IsNullOrWhiteSpace($raw)) { return @{} }
        $obj = $raw | ConvertFrom-Json
        return (ConvertTo-TypedHashtable $obj)
    }
    catch { return @{} }
}

function Save-TypedIdempotencyStore([string]$Path, [hashtable]$Store) {
    $dir = Split-Path -Parent $Path
    if (-not (Test-Path -LiteralPath $dir)) {
        New-Item -ItemType Directory -Force -Path $dir | Out-Null
    }
    $json = $Store | ConvertTo-Json -Depth 12 -Compress
    $tmp = $Path + '.tmp'
    Set-Content -LiteralPath $tmp -Value $json -Encoding UTF8
    Move-Item -LiteralPath $tmp -Destination $Path -Force
}

function Write-TypedAuditRecord {
    param([string]$RepoRoot, [hashtable]$Record)
    $dir = Get-TypedExecutorAuditDir $RepoRoot
    if (-not (Test-Path -LiteralPath $dir)) {
        New-Item -ItemType Directory -Force -Path $dir | Out-Null
    }
    $auditId = [guid]::NewGuid().ToString('n')
    $Record['audit_id'] = $auditId
    $path = Join-Path $dir ($auditId + '.json')
    $safe = Protect-TypedSecretsInObject $Record
    ($safe | ConvertTo-Json -Depth 12) | Set-Content -LiteralPath $path -Encoding UTF8
    $idx = Join-Path $dir 'audit.jsonl'
    $line = ($safe | ConvertTo-Json -Depth 8 -Compress)
    Add-Content -LiteralPath $idx -Value $line -Encoding UTF8
    return $auditId
}

function Protect-TypedSecretsInObject($Obj) {
    if ($null -eq $Obj) { return $null }
    if ($Obj -is [string]) {
        $s = [string]$Obj
        if ($s -match '(?i)(TELEGRAM_BOT_TOKEN|BOT_TOKEN|API_TOKEN|PASSWORD)\s*=') {
            return '[REDACTED]'
        }
        if ($s -match '(?i)\b[0-9]+:[A-Za-z0-9_-]{30,}\b') { return '[REDACTED_BOT_LIKE]' }
        if ($s -match '(?i)(approval_token|callback_data)\s*[:=]') { return '[REDACTED]' }
        return $s
    }
    if ($Obj -is [hashtable] -or $Obj -is [System.Collections.IDictionary]) {
        $out = @{}
        foreach ($k in @($Obj.Keys)) {
            $kl = ([string]$k).ToLowerInvariant()
            if ($kl -match 'token|secret|password|bot|chat_id|allowed_user') {
                $out[[string]$k] = '[REDACTED]'
            }
            else {
                $out[[string]$k] = Protect-TypedSecretsInObject $Obj[$k]
            }
        }
        return $out
    }
    if ($Obj -is [System.Collections.IEnumerable] -and -not ($Obj -is [string])) {
        $list = New-Object System.Collections.Generic.List[object]
        foreach ($item in $Obj) { [void]$list.Add((Protect-TypedSecretsInObject $item)) }
        return @($list.ToArray())
    }
    return $Obj
}

function New-TypedResult {
    param(
        [hashtable]$Request,
        [string]$Status,
        [string]$Reason = '',
        [hashtable]$Result = $null,
        [string]$AuditId = '',
        [datetime]$Started,
        [datetime]$Finished = $(Get-Date)
    )
    $r = [ordered]@{
        schema_version     = $script:TypedExecutorSchemaVersion
        operation          = [string]$Request['operation']
        operation_version  = [int]$Request['operation_version']
        request_id         = [string]$Request['request_id']
        correlation_id     = [string]$Request['correlation_id']
        job_id             = [string]$Request['job_id']
        executor_id        = $script:TypedExecutorId
        started_at         = $Started.ToString('o')
        finished_at        = $Finished.ToString('o')
        status             = $Status
        reason             = $Reason
        result             = $(if ($null -eq $Result) { @{} } else { Protect-TypedSecretsInObject $Result })
        audit_id           = $AuditId
    }
    return $r
}

function Test-TypedPathSafe([string]$Rel) {
    $t = Normalize-AllowPathToken $Rel
    if ([string]::IsNullOrWhiteSpace($t)) {
        return [pscustomobject]@{ Ok = $false; Reason = 'EMPTY_PATH'; Path = $t }
    }
    $chk = Test-AllowPathToken -Token $t
    return $chk
}


function Resolve-TypedExecutorExpectedRepo {
    param([Parameter(Mandatory = $true)][string]$RepoRoot)
    if (-not (Get-Command Get-PipelineRepoBinding -ErrorAction SilentlyContinue)) {
        return [pscustomobject]@{ Ok = $false; Repo = ''; Reason = 'BINDING_HELPER_MISSING' }
    }
    $bind = Get-PipelineRepoBinding -RepoRoot $RepoRoot
    if (-not $bind.Ok) {
        return [pscustomobject]@{ Ok = $false; Repo = ''; Reason = $bind.Reason }
    }
    $script:TypedExecutorExpectedRepo = [string]$bind.Repo
    return [pscustomobject]@{ Ok = $true; Repo = [string]$bind.Repo; Reason = ''; Source = [string]$bind.Source }
}
function Resolve-TypedWorkspace {
    param([hashtable]$Request, [string]$DefaultRepoRoot)
    $rb = Resolve-TypedExecutorExpectedRepo -RepoRoot $DefaultRepoRoot
    if (-not $rb.Ok) {
        return [pscustomobject]@{ Ok = $false; Reason = 'REPO_IDENTITY_MISMATCH'; RepoRoot = '' }
    }
    $expected = [string]$rb.Repo
    $ws = [string]$Request['workspace_root']
    $repo = [string]$Request['repo']
    if ($repo -ne $expected) {
        return [pscustomobject]@{ Ok = $false; Reason = 'REPO_IDENTITY_MISMATCH'; RepoRoot = '' }
    }
    $root = Get-FinalizerNormalizedPath $DefaultRepoRoot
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

function Invoke-TypedExecutorRequest {
    param(
        [hashtable]$Request,
        [string]$RepoRoot,
        [int]$TimeoutSec = 0
    )
    $started = Get-Date
    if ($TimeoutSec -le 0) { $TimeoutSec = $script:TypedExecutorDefaultTimeoutSec }

    $req = ConvertTo-TypedHashtable $Request
    if ($null -eq $req) {
        return (New-TypedResult -Request @{ operation = ''; operation_version = 0; request_id = ''; correlation_id = ''; job_id = '' } `
                -Status 'REJECTED' -Reason 'REQUEST_NULL' -Started $started)
    }

    $forbid = Test-TypedForbiddenFields -Node $req
    if (-not $forbid.Ok) {
        return (New-TypedResult -Request $req -Status 'REJECTED' -Reason 'FORBIDDEN_FIELD' `
                -Result @{ path = $forbid.Path } -Started $started)
    }

    # Required envelope fields
    foreach ($need in @('schema_version', 'operation', 'operation_version', 'request_id', 'repo')) {
        if (-not $req.ContainsKey($need) -or [string]::IsNullOrWhiteSpace([string]$req[$need])) {
            return (New-TypedResult -Request $req -Status 'REJECTED' -Reason 'MISSING_FIELD' `
                    -Result @{ field = $need } -Started $started)
        }
    }
    if ([string]$req['schema_version'] -ne '1' -and [int]([string]$req['schema_version']) -ne 1) {
        return (New-TypedResult -Request $req -Status 'REJECTED' -Reason 'BAD_SCHEMA_VERSION' -Started $started)
    }
    if (-not $req.ContainsKey('correlation_id')) { $req['correlation_id'] = '' }
    if (-not $req.ContainsKey('job_id')) { $req['job_id'] = '' }
    if (-not $req.ContainsKey('params') -or $null -eq $req['params']) { $req['params'] = @{} }
    elseif (-not ($req['params'] -is [hashtable])) {
        $req['params'] = ConvertTo-TypedHashtable $req['params']
        if (-not ($req['params'] -is [hashtable])) {
            return (New-TypedResult -Request $req -Status 'REJECTED' -Reason 'PARAMS_NOT_OBJECT' -Started $started)
        }
    }

    $op = [string]$req['operation']
    $opVer = 0
    [void][int]::TryParse([string]$req['operation_version'], [ref]$opVer)
    if (-not $script:TypedExecutorOps.ContainsKey($op)) {
        return (New-TypedResult -Request $req -Status 'REJECTED' -Reason 'UNKNOWN_OPERATION' -Started $started)
    }
    if ($opVer -ne [int]$script:TypedExecutorOps[$op]) {
        return (New-TypedResult -Request $req -Status 'REJECTED' -Reason 'UNKNOWN_OPERATION_VERSION' -Started $started)
    }

    $ws = Resolve-TypedWorkspace -Request $req -DefaultRepoRoot $RepoRoot
    if (-not $ws.Ok) {
        return (New-TypedResult -Request $req -Status 'REJECTED' -Reason $ws.Reason -Started $started)
    }
    $root = $ws.RepoRoot

    if (Get-Command Test-SingleJobExecutionScopeAllowsLiveJob -ErrorAction SilentlyContinue) {
        $scopeJob = [string]$req['job_id']
        if (Test-SingleJobExecutionScopeActive) {
            $scopeCheck = Test-SingleJobExecutionScopeAllowsLiveJob -RepoRoot $root -JobId $scopeJob
            if (-not $scopeCheck.Allowed) {
                return (New-TypedResult -Request $req -Status 'REJECTED' -Reason ([string]$scopeCheck.Code) -Started $started)
            }
        }
    }

    $fp = Get-TypedRequestFingerprint $req
    $idemPath = Get-TypedExecutorIdempotencyPath $root
    $store = Read-TypedIdempotencyStore $idemPath
    $rid = [string]$req['request_id']
    if ($store.ContainsKey($rid)) {
        $prev = $store[$rid]
        if ($prev -isnot [hashtable]) { $prev = ConvertTo-TypedHashtable $prev }
        $prevFp = [string]$prev['fingerprint']
        if ($prevFp -ne $fp) {
            return (New-TypedResult -Request $req -Status 'REJECTED' -Reason 'IDEMPOTENCY_CONFLICT' -Started $started)
        }
        $cached = $prev['result']
        if ($cached -is [hashtable] -or $cached -is [System.Collections.IDictionary]) {
            $outCached = [ordered]@{}
            foreach ($k in @($cached.Keys)) { $outCached[$k] = $cached[$k] }
            $outCached['status'] = 'SUCCEEDED'
            if ([string]$cached['status']) { $outCached['status'] = [string]$cached['status'] }
            # Preserve original terminal status but mark replay
            $origStatus = [string]$cached['status']
            if ([string]::IsNullOrWhiteSpace($origStatus)) { $origStatus = 'SUCCEEDED' }
            $replay = New-TypedResult -Request $req -Status $origStatus -Reason 'ALREADY_DONE' `
                -Result $(if ($cached['result']) { ConvertTo-TypedHashtable $cached['result'] } else { @{} }) `
                -AuditId ([string]$cached['audit_id']) -Started $started
            return $replay
        }
    }

    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    try {
        $opResult = $null
        switch ($op) {
            'REPO_STATUS' { $opResult = Invoke-TypedOpRepoStatus -RepoRoot $root -Params $req['params'] }
            'READ_JOB_STATE' { $opResult = Invoke-TypedOpReadJobState -RepoRoot $root -Request $req }
            'RUN_VALIDATION' { $opResult = Invoke-TypedOpRunValidation -RepoRoot $root -Request $req -TimeoutSec $TimeoutSec -Stopwatch $sw }
            'VERIFY_REMOTE' { $opResult = Invoke-TypedOpVerifyRemote -RepoRoot $root -Params $req['params'] }
            'FINALIZE_JOB' { $opResult = Invoke-TypedOpFinalizeJob -RepoRoot $root -Request $req -TimeoutSec $TimeoutSec -Stopwatch $sw }
            'SYNC_REPOSITORY' { $opResult = Invoke-TypedOpSyncRepository -RepoRoot $root -Request $req }
            'RUN_REGISTERED_OPERATION' {
                if (-not (Get-Command Invoke-FixedOperationRegistered -ErrorAction SilentlyContinue)) {
                    $opResult = [pscustomobject]@{ Status = 'REJECTED'; Reason = 'OP_CATALOG_HELPER_MISSING'; Result = @{} }
                }
                else {
                    $opResult = Invoke-FixedOperationRegistered -RepoRoot $root -Params $req['params'] -RequestId ([string]$req['request_id'])
                }
            }
            'RUN_EXTERNAL_SCRIPT' {
                if (-not (Get-Command Invoke-ExternalScriptTypedRun -ErrorAction SilentlyContinue)) {
                    $opResult = [pscustomobject]@{ Status = 'REJECTED'; Reason = 'EXTERNAL_SCRIPT_HELPER_MISSING'; Result = @{} }
                }
                else {
                    $opResult = Invoke-ExternalScriptTypedRun -RepoRoot $root -JobId ([string]$req['job_id'])
                }
            }
            default {
                $opResult = [pscustomobject]@{ Status = 'REJECTED'; Reason = 'UNKNOWN_OPERATION'; Result = @{} }
            }
        }
        if ($sw.Elapsed.TotalSeconds -gt $TimeoutSec -and $opResult.Status -eq 'SUCCEEDED') {
            $opResult = [pscustomobject]@{ Status = 'TIMEOUT'; Reason = 'TIMEOUT'; Result = @{} }
        }
    }
    catch {
        $opResult = [pscustomobject]@{
            Status = 'FAILED'
            Reason = 'EXCEPTION'
            Result = @{ message = (Protect-TypedSecretsInObject ([string]$_.Exception.Message)) }
        }
    }

    $finished = Get-Date
    $auditPayload = @{
        request_id    = $rid
        fingerprint   = $fp
        operation     = $op
        status        = [string]$opResult.Status
        reason        = [string]$opResult.Reason
        started_at    = $started.ToString('o')
        finished_at   = $finished.ToString('o')
        job_id        = [string]$req['job_id']
    }
    $auditId = Write-TypedAuditRecord -RepoRoot $root -Record $auditPayload
    $final = New-TypedResult -Request $req -Status ([string]$opResult.Status) -Reason ([string]$opResult.Reason) `
        -Result (ConvertTo-TypedHashtable $opResult.Result) -AuditId $auditId -Started $started -Finished $finished

    # Persist idempotency for terminal outcomes
    if ([string]$opResult.Status -in @('SUCCEEDED', 'FAILED', 'REJECTED', 'DENIED_APPROVAL', 'TIMEOUT', 'CANCELLED')) {
        $store[$rid] = @{
            fingerprint = $fp
            result      = (ConvertTo-TypedHashtable $final)
        }
        Save-TypedIdempotencyStore -Path $idemPath -Store $store
    }
    return $final
}

function Invoke-TypedOpRepoStatus {
    param([string]$RepoRoot, [hashtable]$Params)
    $includeDiff = $false
    if ($Params.ContainsKey('include_diff')) {
        $includeDiff = [bool]$Params['include_diff']
    }
    $branch = Get-FinalizerBranchName $RepoRoot
    $head = Get-FinalizerHeadSha $RepoRoot
    if ([string]::IsNullOrWhiteSpace($head)) {
        return [pscustomobject]@{ Status = 'FAILED'; Reason = 'GIT_UNAVAILABLE'; Result = @{} }
    }
    $origin = Get-FinalizerRefSha -RepoRoot $RepoRoot -Ref 'origin/main'
    $st = Invoke-FinalizerGit -RepoRoot $RepoRoot -GitArgs @('status', '--porcelain')
    $paths = @()
    if ($st.ExitCode -eq 0 -and -not [string]::IsNullOrWhiteSpace($st.Text)) {
        foreach ($line in ($st.Text -split "`n")) {
            $l = $line.TrimEnd()
            if ([string]::IsNullOrWhiteSpace($l)) { continue }
            $p = $l
            if ($l.Length -ge 4) { $p = $l.Substring(3).Trim() }
            $paths += $p
            if ($paths.Count -ge 50) { break }
        }
    }
    $result = @{
        branch          = $branch
        head_sha        = $head
        origin_main_sha = $origin
        dirty           = ($paths.Count -gt 0)
        porcelain_paths = $paths
    }
    if ($includeDiff) {
        $d = Invoke-FinalizerGit -RepoRoot $RepoRoot -GitArgs @('diff', '--stat')
        $summary = $d.Text
        if ($summary.Length -gt 1500) { $summary = $summary.Substring(0, 1500) }
        $result['diff_stat_truncated'] = $summary
    }
    return [pscustomobject]@{ Status = 'SUCCEEDED'; Reason = ''; Result = $result }
}

function Invoke-TypedOpReadJobState {
    param([string]$RepoRoot, [hashtable]$Request)
    $jobId = [string]$Request['job_id']
    if ([string]::IsNullOrWhiteSpace($jobId)) {
        return [pscustomobject]@{ Status = 'REJECTED'; Reason = 'JOB_ID_REQUIRED'; Result = @{} }
    }
    $params = $Request['params']
    $sections = @('approval')
    if ($params.ContainsKey('sections')) {
        $sections = @($params['sections'] | ForEach-Object { [string]$_ })
    }
    $allowed = @('approval', 'runner', 'finalizer', 'host_health')
    $out = @{}
    foreach ($sec in $sections) {
        if ($allowed -notcontains $sec) {
            return [pscustomobject]@{ Status = 'REJECTED'; Reason = 'SECTION_UNKNOWN'; Result = @{ section = $sec } }
        }
        switch ($sec) {
            'approval' {
                $ap = Read-ApprovalState -Path (Get-ApprovalStatePath -Repo $RepoRoot)
                if (-not $ap.jobs.ContainsKey($jobId)) {
                    $out['approval'] = @{ present = $false }
                }
                else {
                    $j = $ap.jobs[$jobId]
                    $out['approval'] = @{
                        present         = $true
                        status          = [string](Get-JobProperty $j 'status')
                        used            = [bool](Get-JobProperty $j 'used')
                        decision        = [string](Get-JobProperty $j 'decision')
                        job_sha256      = [string](Get-JobProperty $j 'job_sha256')
                        approval_source = [string](Get-JobProperty $j 'approval_source')
                        notified        = [bool](Get-JobProperty $j 'notified')
                        message_id      = [string](Get-JobProperty $j 'message_id')
                        # token intentionally omitted
                    }
                }
            }
            'runner' {
                $rp = Get-ReadyRunnerStatePath -Repo $RepoRoot
                $rs = Read-ReadyRunnerState -Path $rp
                $out['runner'] = @{
                    status            = [string]$rs['status']
                    job_id            = [string]$rs['job_id']
                    apply_result      = [string]$rs['apply_result']
                    finalizer_commit  = [string]$rs['finalizer_commit']
                    dry_run_ok        = [bool]$rs['dry_run_ok']
                }
            }
            'finalizer' {
                $fp = Get-FinalizerStatePath -Repo $RepoRoot
                $fs = Read-FinalizerState -Path $fp
                $out['finalizer'] = @{
                    status             = [string]$fs['status']
                    job_id             = [string]$fs['job_id']
                    created_commit_sha = [string]$fs['created_commit_sha']
                    base_sha           = [string]$fs['base_sha']
                    push_ok            = [bool]$fs['push_ok']
                    verify_ok          = [bool]$fs['verify_ok']
                }
            }
            'host_health' {
                $hp = Join-Path $RepoRoot '.pipeline-local\control-plane-host-health.json'
                if (-not (Test-Path -LiteralPath $hp)) {
                    $out['host_health'] = @{ present = $false }
                }
                else {
                    try {
                        $h = Get-Content -LiteralPath $hp -Raw -Encoding UTF8 | ConvertFrom-Json
                        $out['host_health'] = @{
                            present      = $true
                            status       = [string]$h.status
                            pid          = [int]$h.pid
                            console_mode = [string]$h.console_mode
                            ai_vendor    = [string]$h.ai_vendor
                            detail       = [string]$h.detail
                            updated_at   = [string]$h.updated_at
                        }
                    }
                    catch {
                        return [pscustomobject]@{ Status = 'FAILED'; Reason = 'STATE_UNREADABLE'; Result = @{ section = 'host_health' } }
                    }
                }
            }
        }
    }
    return [pscustomobject]@{ Status = 'SUCCEEDED'; Reason = ''; Result = $out }
}

function Invoke-TypedOpRunValidation {
    param(
        [string]$RepoRoot,
        [hashtable]$Request,
        [int]$TimeoutSec,
        [System.Diagnostics.Stopwatch]$Stopwatch
    )
    $params = $Request['params']
    # Reject injection attempts via extra keys
    foreach ($k in @($params.Keys)) {
        $kl = ([string]$k).ToLowerInvariant()
        if ($kl -ne 'suite') {
            return [pscustomobject]@{ Status = 'REJECTED'; Reason = 'VALIDATION_PARAM_INJECTION'; Result = @{ field = [string]$k } }
        }
    }
    if (-not $params.ContainsKey('suite')) {
        return [pscustomobject]@{ Status = 'REJECTED'; Reason = 'SUITE_REQUIRED'; Result = @{} }
    }
    $suite = [string]$params['suite']
    if (-not $script:TypedExecutorSuites.ContainsKey($suite)) {
        return [pscustomobject]@{ Status = 'REJECTED'; Reason = 'UNKNOWN_SUITE'; Result = @{ suite = $suite } }
    }
    $pol = $script:TypedExecutorSuites[$suite]
    if ([bool]$pol.RequiresJobAuth) {
        $jobId = [string]$Request['job_id']
        $live = Get-LiveJobInboxSha256 -RepoRoot $RepoRoot -JobId $jobId
        if (-not $live.Ok) {
            return [pscustomobject]@{ Status = 'DENIED_APPROVAL'; Reason = $live.Reason; Result = @{} }
        }
        $ap = Read-ApprovalState -Path (Get-ApprovalStatePath -Repo $RepoRoot)
        $auth = Test-JobTelegramAuthorization -ApprovalState $ap -JobId $jobId -LiveJobSha256 $live.Sha256
        if (-not $auth.Ok) {
            return [pscustomobject]@{ Status = 'DENIED_APPROVAL'; Reason = $auth.Reason; Result = @{} }
        }
    }
    $rel = [string]$pol.RelScript
    $chk = Test-TypedPathSafe $rel
    if (-not $chk.Ok) {
        return [pscustomobject]@{ Status = 'FAILED'; Reason = 'SUITE_POLICY_INVALID'; Result = @{} }
    }
    $scriptPath = Join-Path $RepoRoot (($rel -replace '/', '\'))
    if (-not (Test-Path -LiteralPath $scriptPath)) {
        return [pscustomobject]@{ Status = 'FAILED'; Reason = 'SUITE_SCRIPT_MISSING'; Result = @{} }
    }
    $argList = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $scriptPath) + @($pol.Args)
    # Fixed RepoRoot pass-through when script supports it — only if in fixed Args policy.
    # Do not append caller args.
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    $out = & powershell.exe @argList 2>&1
    $code = $LASTEXITCODE
    $ErrorActionPreference = $prev
    if ($Stopwatch.Elapsed.TotalSeconds -gt $TimeoutSec) {
        return [pscustomobject]@{ Status = 'TIMEOUT'; Reason = 'TIMEOUT'; Result = @{ suite = $suite } }
    }
    $lines = @()
    foreach ($line in @($out | ForEach-Object { $_.ToString() })) {
        $red = [string](Protect-TypedSecretsInObject $line)
        if ($red.Length -gt 400) { $red = $red.Substring(0, 400) }
        $lines += $red
        if ($lines.Count -ge 40) { break }
    }
    $passed = ($code -eq 0)
    $status = if ($passed) { 'SUCCEEDED' } else { 'FAILED' }
    $reason = if ($passed) { '' } else { 'SUITE_FAILED' }
    return [pscustomobject]@{
        Status = $status
        Reason = $reason
        Result = @{
            suite         = $suite
            exit_code     = $code
            passed        = $passed
            summary_lines = $lines
        }
    }
}

function Invoke-TypedOpVerifyRemote {
    param([string]$RepoRoot, [hashtable]$Params)
    foreach ($k in @($Params.Keys)) {
        if ([string]$k -ne 'expect_sha') {
            return [pscustomobject]@{ Status = 'REJECTED'; Reason = 'VERIFY_PARAM_INJECTION'; Result = @{ field = [string]$k } }
        }
    }
    $expect = ''
    if ($Params.ContainsKey('expect_sha')) {
        $expect = [string]$Params['expect_sha']
        if ($expect -notmatch '^[a-fA-F0-9]{40}$') {
            return [pscustomobject]@{ Status = 'REJECTED'; Reason = 'BAD_EXPECT_SHA'; Result = @{} }
        }
    }
    $rbVr = Resolve-TypedExecutorExpectedRepo -RepoRoot $RepoRoot
    if (-not $rbVr.Ok) {
        return [pscustomobject]@{ Status = 'REJECTED'; Reason = 'REPO_IDENTITY_MISMATCH'; Result = @{} }
    }
    $id = Get-FinalizerRepoIdentity -RepoRoot $RepoRoot
    if (-not $id.Ok -or $id.Identity -ne [string]$rbVr.Repo) {
        return [pscustomobject]@{ Status = 'REJECTED'; Reason = 'REPO_IDENTITY_MISMATCH'; Result = @{} }
    }
    $fetch = Invoke-FinalizerGit -RepoRoot $RepoRoot -GitArgs @('fetch', 'origin', 'main')
    if ($fetch.ExitCode -ne 0) {
        return [pscustomobject]@{ Status = 'FAILED'; Reason = 'FETCH_FAILED'; Result = @{} }
    }
    $local = Get-FinalizerHeadSha $RepoRoot
    $origin = Get-FinalizerRefSha -RepoRoot $RepoRoot -Ref 'origin/main'
    $match = ($local -eq $origin -and -not [string]::IsNullOrWhiteSpace($local))
    $expectOk = $true
    if (-not [string]::IsNullOrWhiteSpace($expect)) {
        $expectOk = ($local.ToLowerInvariant() -eq $expect.ToLowerInvariant())
    }
    $status = 'SUCCEEDED'
    $reason = ''
    if (-not $match) { $status = 'FAILED'; $reason = 'MISMATCH' }
    if (-not $expectOk) { $status = 'FAILED'; $reason = 'EXPECT_MISMATCH' }
    return [pscustomobject]@{
        Status = $status
        Reason = $reason
        Result = @{
            local_head  = $local
            origin_main = $origin
            match       = $match
            expect_ok   = $expectOk
        }
    }
}

function Invoke-TypedOpFinalizeJob {
    param(
        [string]$RepoRoot,
        [hashtable]$Request,
        [int]$TimeoutSec,
        [System.Diagnostics.Stopwatch]$Stopwatch
    )
    $jobId = [string]$Request['job_id']
    if ([string]::IsNullOrWhiteSpace($jobId)) {
        return [pscustomobject]@{ Status = 'REJECTED'; Reason = 'JOB_ID_REQUIRED'; Result = @{} }
    }
    $params = $Request['params']
    foreach ($k in @($params.Keys)) {
        $kl = ([string]$k).ToLowerInvariant()
        if ($kl -notin @('report_rel', 'mode')) {
            return [pscustomobject]@{ Status = 'REJECTED'; Reason = 'FINALIZE_PARAM_INJECTION'; Result = @{ field = [string]$k } }
        }
    }
    $reportRel = [string]$params['report_rel']
    $mode = [string]$params['mode']
    if ($mode -notin @('dry_run', 'apply')) {
        return [pscustomobject]@{ Status = 'REJECTED'; Reason = 'BAD_FINALIZE_MODE'; Result = @{} }
    }
    $pathChk = Test-TypedPathSafe $reportRel
    if (-not $pathChk.Ok) {
        return [pscustomobject]@{ Status = 'REJECTED'; Reason = $pathChk.Reason; Result = @{} }
    }
    $reportRel = $pathChk.Path
    if ($reportRel -notmatch '^docs/reports/') {
        return [pscustomobject]@{ Status = 'REJECTED'; Reason = 'REPORT_PATH_NOT_ALLOWED'; Result = @{} }
    }
    $reportFull = Join-Path $RepoRoot (($reportRel -replace '/', '\'))
    if (-not (Test-Path -LiteralPath $reportFull)) {
        return [pscustomobject]@{ Status = 'REJECTED'; Reason = 'REPORT_MISSING'; Result = @{} }
    }

    # Independent revalidation — READY text alone is not authority
    $live = Get-LiveJobInboxSha256 -RepoRoot $RepoRoot -JobId $jobId
    if (-not $live.Ok) {
        return [pscustomobject]@{ Status = 'DENIED_APPROVAL'; Reason = $live.Reason; Result = @{} }
    }
    $ap = Read-ApprovalState -Path (Get-ApprovalStatePath -Repo $RepoRoot)
    $auth = Test-JobTelegramAuthorization -ApprovalState $ap -JobId $jobId -LiveJobSha256 $live.Sha256
    if (-not $auth.Ok) {
        return [pscustomobject]@{ Status = 'DENIED_APPROVAL'; Reason = $auth.Reason; Result = @{ approval_status = $auth.Status } }
    }

    $raw = Get-Content -LiteralPath $reportFull -Raw -Encoding UTF8
    $rbFin = Resolve-TypedExecutorExpectedRepo -RepoRoot $RepoRoot
    if (-not $rbFin.Ok) {
        return [pscustomobject]@{ Status = 'REJECTED'; Reason = 'REPO_IDENTITY_MISMATCH'; Result = @{} }
    }
    $parsed = Parse-ReadyForFinalizeReport -ReportText $raw `
        -ExpectedJobId $jobId -ExpectedWorkspace $RepoRoot `
        -ExpectedRepo ([string]$rbFin.Repo)
    if (-not $parsed.Ok) {
        return [pscustomobject]@{ Status = 'REJECTED'; Reason = $parsed.Reason; Result = @{} }
    }

    # Fixed mapping to Ready Finalizer Runner only
    $runner = Join-Path $RepoRoot 'scripts\Invoke-ReadyFinalizerRunner.ps1'
    if (-not (Test-Path -LiteralPath $runner)) {
        return [pscustomobject]@{ Status = 'FAILED'; Reason = 'RUNNER_SCRIPT_MISSING'; Result = @{} }
    }
    $argList = @(
        '-NoProfile', '-ExecutionPolicy', 'Bypass',
        '-File', $runner,
        '-ReportPath', $reportFull,
        '-ExpectedJobId', $jobId,
        '-RepoRoot', $RepoRoot
    )
    if ($mode -eq 'dry_run') { $argList += '-StopAfterDryRun' }

    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    $out = & powershell.exe @argList 2>&1
    $code = $LASTEXITCODE
    $ErrorActionPreference = $prev
    if ($Stopwatch.Elapsed.TotalSeconds -gt $TimeoutSec) {
        return [pscustomobject]@{ Status = 'TIMEOUT'; Reason = 'TIMEOUT'; Result = @{} }
    }
    $text = (($out | ForEach-Object { $_.ToString() }) -join "`n")
    $runnerResult = ''
    if ($text -match '(?m)^RUNNER_RESULT=(.+)$') { $runnerResult = $Matches[1].Trim() }
    $finalizerResult = ''
    if ($text -match '(?m)^FINALIZER_RESULT=(.+)$') { $finalizerResult = $Matches[1].Trim() }
    elseif ($text -match '(?m)^FINALIZER_DRY_RESULT=(.+)$') { $finalizerResult = $Matches[1].Trim() }
    $commit = ''
    if ($text -match '(?m)^COMMIT=([a-fA-F0-9]{7,40})\s*$') { $commit = $Matches[1].Trim() }
    $reason = ''
    if ($text -match '(?m)^REASON=(.+)$') { $reason = $Matches[1].Trim() }

    $ok = ($code -eq 0 -and $runnerResult -in @('FINALIZED', 'ALREADY_FINALIZED', 'DRY_RUN_READY'))
    $status = if ($ok) { 'SUCCEEDED' } else { 'FAILED' }
    $rreason = if ($ok) { '' } else { $(if ($reason) { $reason } else { 'FINALIZE_FAILED' }) }
    return [pscustomobject]@{
        Status = $status
        Reason = $rreason
        Result = @{
            runner_result    = $runnerResult
            finalizer_result = $finalizerResult
            commit_sha       = $commit
            verify_ok        = ($runnerResult -in @('FINALIZED', 'ALREADY_FINALIZED'))
            mode             = $mode
            exit_code        = $code
        }
    }
}

function Invoke-TypedOpSyncRepository {
    param([string]$RepoRoot, [hashtable]$Request)
    $params = $Request['params']
    foreach ($k in @($params.Keys)) {
        if ([string]$k -ne 'mode') {
            return [pscustomobject]@{ Status = 'REJECTED'; Reason = 'SYNC_PARAM_INJECTION'; Result = @{ field = [string]$k } }
        }
    }
    $mode = [string]$params['mode']
    if ($mode -ne 'ff_only_main') {
        return [pscustomobject]@{ Status = 'REJECTED'; Reason = 'BAD_SYNC_MODE'; Result = @{} }
    }

    # Canonical rule: job_id + Telegram Job authorization required for SYNC
    $jobId = [string]$Request['job_id']
    if ([string]::IsNullOrWhiteSpace($jobId)) {
        return [pscustomobject]@{ Status = 'DENIED_APPROVAL'; Reason = 'JOB_ID_REQUIRED'; Result = @{} }
    }
    $live = Get-LiveJobInboxSha256 -RepoRoot $RepoRoot -JobId $jobId
    if (-not $live.Ok) {
        return [pscustomobject]@{ Status = 'DENIED_APPROVAL'; Reason = $live.Reason; Result = @{} }
    }
    $ap = Read-ApprovalState -Path (Get-ApprovalStatePath -Repo $RepoRoot)
    $auth = Test-JobTelegramAuthorization -ApprovalState $ap -JobId $jobId -LiveJobSha256 $live.Sha256
    if (-not $auth.Ok) {
        return [pscustomobject]@{ Status = 'DENIED_APPROVAL'; Reason = $auth.Reason; Result = @{} }
    }

    $st = Invoke-FinalizerGit -RepoRoot $RepoRoot -GitArgs @('status', '--porcelain')
    if ($st.ExitCode -ne 0) {
        return [pscustomobject]@{ Status = 'FAILED'; Reason = 'GIT_UNAVAILABLE'; Result = @{} }
    }
    if (-not [string]::IsNullOrWhiteSpace($st.Text)) {
        return [pscustomobject]@{ Status = 'REJECTED'; Reason = 'DIRTY_WORKTREE'; Result = @{} }
    }

    $before = Get-FinalizerHeadSha $RepoRoot
    $fetch = Invoke-FinalizerGit -RepoRoot $RepoRoot -GitArgs @('fetch', 'origin', 'main')
    if ($fetch.ExitCode -ne 0) {
        return [pscustomobject]@{ Status = 'FAILED'; Reason = 'FETCH_FAILED'; Result = @{} }
    }
    $origin = Get-FinalizerRefSha -RepoRoot $RepoRoot -Ref 'origin/main'
    if ([string]::IsNullOrWhiteSpace($origin)) {
        return [pscustomobject]@{ Status = 'FAILED'; Reason = 'ORIGIN_MISSING'; Result = @{} }
    }
    if ($before -eq $origin) {
        return [pscustomobject]@{
            Status = 'SUCCEEDED'
            Reason = ''
            Result = @{
                before_sha      = $before
                after_sha       = $before
                fetched         = $true
                fast_forwarded  = $false
            }
        }
    }
    # Ensure merge-base allows ff-only: HEAD ancestor of origin/main
    $mb = Invoke-FinalizerGit -RepoRoot $RepoRoot -GitArgs @('merge-base', '--is-ancestor', 'HEAD', 'origin/main')
    if ($mb.ExitCode -ne 0) {
        return [pscustomobject]@{ Status = 'FAILED'; Reason = 'NON_FF'; Result = @{ before_sha = $before; origin_main = $origin } }
    }
    $ff = Invoke-FinalizerGit -RepoRoot $RepoRoot -GitArgs @('merge', '--ff-only', 'origin/main')
    if ($ff.ExitCode -ne 0) {
        return [pscustomobject]@{ Status = 'FAILED'; Reason = 'NON_FF'; Result = @{ detail = 'ff_only_failed' } }
    }
    $after = Get-FinalizerHeadSha $RepoRoot
    return [pscustomobject]@{
        Status = 'SUCCEEDED'
        Reason = ''
        Result = @{
            before_sha     = $before
            after_sha      = $after
            fetched        = $true
            fast_forwarded = ($before -ne $after)
        }
    }
}
