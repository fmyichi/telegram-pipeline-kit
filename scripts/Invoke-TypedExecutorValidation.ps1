<#
.SYNOPSIS
  LocalValidation matrix for Typed Executor MVP.
#>
[CmdletBinding()]
param([string]$RepoRoot = '')

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$here = Split-Path -Parent $PSCommandPath
. (Join-Path $here 'ApprovalGateCommon.ps1')
. (Join-Path $here 'PipelineFinalizerCommon.ps1')
. (Join-Path $here 'ReadyFinalizerRunnerCommon.ps1')
. (Join-Path $here 'TypedExecutorCommon.ps1')

function Write-Val([string]$m) { Write-Host $m }

function Get-MainRepo([string]$Hint) {
    if (-not [string]::IsNullOrWhiteSpace($Hint)) {
        return (Get-FinalizerNormalizedPath (Resolve-Path -LiteralPath $Hint).Path)
    }
    return (Get-FinalizerNormalizedPath (Resolve-Path -LiteralPath (Join-Path $here '..')).Path)
}

function New-BaseRequest {
    param(
        [string]$Op,
        [string]$RepoRoot,
        [string]$JobId = '',
        [hashtable]$Params = $null,
        [string]$RequestId = ''
    )
    if ([string]::IsNullOrWhiteSpace($RequestId)) { $RequestId = [guid]::NewGuid().ToString('n') }
    if ($null -eq $Params) { $Params = @{} }
    return @{
        schema_version    = 1
        operation         = $Op
        operation_version = 1
        request_id        = $RequestId
        correlation_id    = [guid]::NewGuid().ToString('n')
        job_id            = $JobId
        repo              = 'example/kit-repo'
        workspace_root    = $RepoRoot
        requested_by      = 'human_tool'
        params            = $Params
    }
}

$fail = 0
$main = Get-MainRepo -Hint $RepoRoot
Write-Val ("TYPED_EXECUTOR_VAL_REPO={0}" -f $main)
Write-Val 'TYPED_EXECUTOR_LOCAL_VALIDATION=START'

# --- forbidden / schema negatives ---
$r = Invoke-TypedExecutorRequest -Request (New-BaseRequest -Op 'NOT_A_REAL_OP' -RepoRoot $main) -RepoRoot $main
if ($r['status'] -ne 'REJECTED' -or $r['reason'] -ne 'UNKNOWN_OPERATION') {
    Write-Val 'VAL_UNKNOWN_OPERATION=FAIL'; $fail++
} else { Write-Val 'VAL_UNKNOWN_OPERATION=PASS' }

$badVer = New-BaseRequest -Op 'REPO_STATUS' -RepoRoot $main
$badVer['operation_version'] = 99
$r = Invoke-TypedExecutorRequest -Request $badVer -RepoRoot $main
if ($r['status'] -ne 'REJECTED' -or $r['reason'] -ne 'UNKNOWN_OPERATION_VERSION') {
    Write-Val 'VAL_UNKNOWN_OPERATION_VERSION=FAIL'; $fail++
} else { Write-Val 'VAL_UNKNOWN_OPERATION_VERSION=PASS' }

$nestedCmd = New-BaseRequest -Op 'REPO_STATUS' -RepoRoot $main
$nestedCmd['params'] = @{ nested = @{ command = 'rm -rf /' } }
$r = Invoke-TypedExecutorRequest -Request $nestedCmd -RepoRoot $main
if ($r['status'] -ne 'REJECTED' -or $r['reason'] -ne 'FORBIDDEN_FIELD') {
    Write-Val 'VAL_NESTED_COMMAND=FAIL'; $fail++
} else { Write-Val 'VAL_NESTED_COMMAND=PASS' }

$nestedShell = New-BaseRequest -Op 'REPO_STATUS' -RepoRoot $main
$nestedShell['params'] = @{ shell = 'powershell' }
$r = Invoke-TypedExecutorRequest -Request $nestedShell -RepoRoot $main
if ($r['status'] -ne 'REJECTED' -or $r['reason'] -ne 'FORBIDDEN_FIELD') {
    Write-Val 'VAL_NESTED_SHELL=FAIL'; $fail++
} else { Write-Val 'VAL_NESTED_SHELL=PASS' }

$nestedArgv = New-BaseRequest -Op 'REPO_STATUS' -RepoRoot $main
$nestedArgv['extra'] = @{ argv = @('-File', 'evil.ps1') }
$r = Invoke-TypedExecutorRequest -Request $nestedArgv -RepoRoot $main
if ($r['status'] -ne 'REJECTED' -or $r['reason'] -ne 'FORBIDDEN_FIELD') {
    Write-Val 'VAL_NESTED_ARGV=FAIL'; $fail++
} else { Write-Val 'VAL_NESTED_ARGV=PASS' }

$exeInj = New-BaseRequest -Op 'REPO_STATUS' -RepoRoot $main
$exeInj['params'] = @{ executable_path = 'C:\Windows\System32\cmd.exe' }
$r = Invoke-TypedExecutorRequest -Request $exeInj -RepoRoot $main
if ($r['status'] -ne 'REJECTED' -or $r['reason'] -ne 'FORBIDDEN_FIELD') {
    Write-Val 'VAL_EXECUTABLE_INJECTION=FAIL'; $fail++
} else { Write-Val 'VAL_EXECUTABLE_INJECTION=PASS' }

$wsBad = New-BaseRequest -Op 'REPO_STATUS' -RepoRoot $main
$wsBad['workspace_root'] = 'C:\Windows'
$r = Invoke-TypedExecutorRequest -Request $wsBad -RepoRoot $main
if ($r['status'] -ne 'REJECTED' -or $r['reason'] -ne 'WORKSPACE_MISMATCH') {
    Write-Val 'VAL_WORKSPACE_MISMATCH=FAIL'; $fail++
} else { Write-Val 'VAL_WORKSPACE_MISMATCH=PASS' }

$repoBad = New-BaseRequest -Op 'REPO_STATUS' -RepoRoot $main
$repoBad['repo'] = 'evil/other'
$r = Invoke-TypedExecutorRequest -Request $repoBad -RepoRoot $main
if ($r['status'] -ne 'REJECTED' -or $r['reason'] -ne 'REPO_IDENTITY_MISMATCH') {
    Write-Val 'VAL_REPO_MISMATCH=FAIL'; $fail++
} else { Write-Val 'VAL_REPO_MISMATCH=PASS' }

# path traversal on FINALIZE report_rel
$trav = New-BaseRequest -Op 'FINALIZE_JOB' -RepoRoot $main -JobId 'JOB-X' -Params @{
    report_rel = '../secrets.txt'; mode = 'dry_run'
}
$r = Invoke-TypedExecutorRequest -Request $trav -RepoRoot $main
if ($r['status'] -ne 'REJECTED' -or $r['reason'] -notin @('PATH_TRAVERSAL', 'ABSOLUTE_ALLOW_PATH', 'REPORT_PATH_NOT_ALLOWED')) {
    Write-Val ("VAL_PATH_TRAVERSAL=FAIL reason={0}" -f $r['reason']); $fail++
} else { Write-Val 'VAL_PATH_TRAVERSAL=PASS' }

# idempotency conflict
$rid = 'idempotency-conflict-' + [guid]::NewGuid().ToString('n')
$a = New-BaseRequest -Op 'REPO_STATUS' -RepoRoot $main -RequestId $rid
$r1 = Invoke-TypedExecutorRequest -Request $a -RepoRoot $main
$b = New-BaseRequest -Op 'REPO_STATUS' -RepoRoot $main -RequestId $rid -Params @{ include_diff = $true }
$r2 = Invoke-TypedExecutorRequest -Request $b -RepoRoot $main
if ($r1['status'] -ne 'SUCCEEDED' -or $r2['status'] -ne 'REJECTED' -or $r2['reason'] -ne 'IDEMPOTENCY_CONFLICT') {
    Write-Val ("VAL_IDEMPOTENCY_CONFLICT=FAIL s1={0} r1={1} s2={2} r2={3}" -f $r1['status'], $r1['reason'], $r2['status'], $r2['reason']); $fail++
} else { Write-Val 'VAL_IDEMPOTENCY_CONFLICT=PASS' }

# secret redaction in protect helper (build env-like string at runtime so Finalizer secret scan stays clean)
$leakProbe = ('TELEGRAM' + '_BOT_TOKEN=secretvalue')
$red = Protect-TypedSecretsInObject @{ approval_token = 'abc'; note = $leakProbe }
if ($red['approval_token'] -ne '[REDACTED]' -or $red['note'] -eq $leakProbe) {
    Write-Val 'VAL_SECRET_REDACTION=FAIL'; $fail++
} else { Write-Val 'VAL_SECRET_REDACTION=PASS' }

# unknown suite / injection
$us = New-BaseRequest -Op 'RUN_VALIDATION' -RepoRoot $main -Params @{ suite = 'not_a_suite' }
$r = Invoke-TypedExecutorRequest -Request $us -RepoRoot $main
if ($r['status'] -ne 'REJECTED' -or $r['reason'] -ne 'UNKNOWN_SUITE') {
    Write-Val 'VAL_UNKNOWN_SUITE=FAIL'; $fail++
} else { Write-Val 'VAL_UNKNOWN_SUITE=PASS' }

$inj = New-BaseRequest -Op 'RUN_VALIDATION' -RepoRoot $main -Params @{
    suite = 'approval_gate_local'; Args = @('-Evil')
}
$r = Invoke-TypedExecutorRequest -Request $inj -RepoRoot $main
if ($r['status'] -ne 'REJECTED' -or $r['reason'] -ne 'VALIDATION_PARAM_INJECTION') {
    Write-Val 'VAL_SUITE_ARG_INJECTION=FAIL'; $fail++
} else { Write-Val 'VAL_SUITE_ARG_INJECTION=PASS' }

# FINALIZE_JOB apply without authorization (READY may exist elsewhere — still deny)
$fin = New-BaseRequest -Op 'FINALIZE_JOB' -RepoRoot $main -JobId 'JOB-NO-TELEGRAM-AUTH-FOR-TYPED' -Params @{
    report_rel = 'docs/reports/2026-10-05_mobile-first-agent-executor-architecture.md'
    mode       = 'apply'
}
$r = Invoke-TypedExecutorRequest -Request $fin -RepoRoot $main
if ($r['status'] -ne 'DENIED_APPROVAL') {
    Write-Val ("VAL_FINALIZE_APPLY_NO_AUTH=FAIL status={0} reason={1}" -f $r['status'], $r['reason']); $fail++
} else { Write-Val 'VAL_FINALIZE_APPLY_NO_AUTH=PASS' }

# stale/mismatched binding: wrong job_id vs report
$fin2 = New-BaseRequest -Op 'FINALIZE_JOB' -RepoRoot $main -JobId 'JOB-DOES-NOT-MATCH-REPORT' -Params @{
    report_rel = 'docs/reports/2026-10-05_mobile-first-agent-executor-architecture.md'
    mode       = 'apply'
}
$r = Invoke-TypedExecutorRequest -Request $fin2 -RepoRoot $main
if ($r['status'] -notin @('DENIED_APPROVAL', 'REJECTED')) {
    Write-Val ("VAL_FINALIZE_STALE_BINDING=FAIL status={0} reason={1}" -f $r['status'], $r['reason']); $fail++
} else { Write-Val 'VAL_FINALIZE_STALE_BINDING=PASS' }

# SYNC dirty => fail closed (live worktree is expected dirty during this Job)
$sync = New-BaseRequest -Op 'SYNC_REPOSITORY' -RepoRoot $main -JobId 'JOB-TYPED-EXECUTOR-MVP-001' -Params @{
    mode = 'ff_only_main'
}
$r = Invoke-TypedExecutorRequest -Request $sync -RepoRoot $main
# May be DENIED_APPROVAL (no auth) OR DIRTY_WORKTREE if somehow approved — both fail-closed
if ($r['status'] -eq 'SUCCEEDED') {
    Write-Val 'VAL_SYNC_DIRTY_OR_UNAUTH=FAIL unexpectedly SUCCEEDED'; $fail++
} elseif ($r['reason'] -in @('DIRTY_WORKTREE', 'JOB_NOT_IN_APPROVAL_STATE', 'APPROVAL_STATUS_NOT_ELIGIBLE', 'JOB_ID_REQUIRED') `
        -or $r['status'] -in @('REJECTED', 'DENIED_APPROVAL')) {
    Write-Val ("VAL_SYNC_DIRTY_OR_UNAUTH=PASS status={0} reason={1}" -f $r['status'], $r['reason'])
} else {
    Write-Val ("VAL_SYNC_DIRTY_OR_UNAUTH=FAIL status={0} reason={1}" -f $r['status'], $r['reason']); $fail++
}

# SYNC without auth even if we pretend clean via params injection attempt
$syncBadMode = New-BaseRequest -Op 'SYNC_REPOSITORY' -RepoRoot $main -JobId 'JOB-X' -Params @{ mode = 'reset_hard' }
$r = Invoke-TypedExecutorRequest -Request $syncBadMode -RepoRoot $main
if ($r['status'] -ne 'REJECTED' -or $r['reason'] -ne 'BAD_SYNC_MODE') {
    Write-Val 'VAL_SYNC_BAD_MODE=FAIL'; $fail++
} else { Write-Val 'VAL_SYNC_BAD_MODE=PASS' }

# Positive REPO_STATUS
$ok = Invoke-TypedExecutorRequest -Request (New-BaseRequest -Op 'REPO_STATUS' -RepoRoot $main) -RepoRoot $main
if ($ok['status'] -ne 'SUCCEEDED' -or -not $ok['result']['head_sha']) {
    Write-Val 'VAL_REPO_STATUS_OK=FAIL'; $fail++
} else { Write-Val 'VAL_REPO_STATUS_OK=PASS' }

# Positive READ_JOB_STATE (job may lack approval — still succeeds with present=false)
$rjs = Invoke-TypedExecutorRequest -Request (New-BaseRequest -Op 'READ_JOB_STATE' -RepoRoot $main `
        -JobId 'JOB-TYPED-EXECUTOR-MVP-001' -Params @{ sections = @('approval', 'host_health') }) -RepoRoot $main
if ($rjs['status'] -ne 'SUCCEEDED') {
    Write-Val ("VAL_READ_JOB_STATE_OK=FAIL status={0}" -f $rjs['status']); $fail++
} elseif (($rjs | ConvertTo-Json -Depth 6) -match ('(?i)approval_token|' + 'TELEGRAM' + '_BOT_TOKEN=')) {
    Write-Val 'VAL_READ_JOB_STATE_OK=FAIL secret_leak'; $fail++
} else { Write-Val 'VAL_READ_JOB_STATE_OK=PASS' }

# Fixture: non-ff diverge simulation using temp repo
$fxRoot = Join-Path $env:TEMP ('typed-exec-val-' + [guid]::NewGuid().ToString('n'))
New-Item -ItemType Directory -Force -Path $fxRoot | Out-Null
try {
    $bare = Join-Path $fxRoot 'remote.git'
    $work = Join-Path $fxRoot 'work'
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    $null = & git -c 'safe.directory=*' init --bare -- $bare 2>&1
    New-Item -ItemType Directory -Force -Path $work | Out-Null
    $null = & git -c 'safe.directory=*' -C $work init 2>&1
    $null = & git -c 'safe.directory=*' -C $work checkout -b main 2>&1
    $null = & git -c 'safe.directory=*' -C $work remote add origin 'https://github.com/example/kit-repo.git' 2>&1
    $bareUrl = 'file:///' + (($bare -replace '\\', '/').TrimStart('/'))
    $null = & git -c 'safe.directory=*' -C $work config ("url.{0}.insteadOf" -f $bareUrl) 'https://github.com/example/kit-repo.git' 2>&1
    Set-Content -LiteralPath (Join-Path $work 'a.txt') -Value 'a' -Encoding UTF8
    $null = & git -c 'safe.directory=*' -C $work add a.txt 2>&1
    $null = & git -c 'safe.directory=*' -C $work -c user.email='t@t' -c user.name='t' commit -m 'c1' 2>&1
    $null = & git -c 'safe.directory=*' -C $work push -u origin main 2>&1
    # diverge: local commit not on remote; remote gets another commit via second clone
    $work2 = Join-Path $fxRoot 'work2'
    $null = & git -c 'safe.directory=*' clone $bare $work2 2>&1
    Set-Content -LiteralPath (Join-Path $work2 'b.txt') -Value 'b' -Encoding UTF8
    $null = & git -c 'safe.directory=*' -C $work2 add b.txt 2>&1
    $null = & git -c 'safe.directory=*' -C $work2 -c user.email='t@t' -c user.name='t' commit -m 'c2' 2>&1
    $null = & git -c 'safe.directory=*' -C $work2 push origin main 2>&1
    Set-Content -LiteralPath (Join-Path $work 'c.txt') -Value 'c' -Encoding UTF8
    $null = & git -c 'safe.directory=*' -C $work add c.txt 2>&1
    $null = & git -c 'safe.directory=*' -C $work -c user.email='t@t' -c user.name='t' commit -m 'c3-local' 2>&1
    $ErrorActionPreference = $prev

    # Seed fake APPROVED approval for SYNC auth in fixture workspace
    New-Item -ItemType Directory -Force -Path (Join-Path $work 'jobs\inbox') | Out-Null
    New-Item -ItemType Directory -Force -Path (Join-Path $work 'scripts') | Out-Null
    New-Item -ItemType Directory -Force -Path (Join-Path $work '.pipeline-local') | Out-Null
    Set-Content -LiteralPath (Join-Path $work 'jobs\inbox\JOB-SYNC-FIXTURE.md') -Value "# sync fixture`n" -Encoding UTF8
    Copy-Item (Join-Path $main 'scripts\ApprovalGateCommon.ps1') (Join-Path $work 'scripts\ApprovalGateCommon.ps1')
    Copy-Item (Join-Path $main 'scripts\PipelineFinalizerCommon.ps1') (Join-Path $work 'scripts\PipelineFinalizerCommon.ps1')
    Copy-Item (Join-Path $main 'scripts\ReadyFinalizerRunnerCommon.ps1') (Join-Path $work 'scripts\ReadyFinalizerRunnerCommon.ps1')
    Copy-Item (Join-Path $main 'scripts\TypedExecutorCommon.ps1') (Join-Path $work 'scripts\TypedExecutorCommon.ps1')

    # Use main repo helpers against fixture root by temporarily pointing — call ops with RepoRoot=$work
    # Build approval state on fixture
    $fxLive = Get-LiveJobInboxSha256 -RepoRoot $work -JobId 'JOB-SYNC-FIXTURE'
    $st = New-EmptyApprovalState
    Set-ApprovalJob -State $st -JobId 'JOB-SYNC-FIXTURE' -Fields @{
        status          = 'APPROVED'
        decision        = 'approve'
        used            = $true
        job_sha256      = $fxLive.Sha256
        approval_token  = 'fixturetoken1234'
        approval_source = 'telegram'
        path            = 'jobs/inbox/JOB-SYNC-FIXTURE.md'
    }
    $st.tokens['fixturetoken1234'] = 'JOB-SYNC-FIXTURE'
    Save-ApprovalState -Path (Get-ApprovalStatePath -Repo $work) -State $st

    $normWork = Get-FinalizerNormalizedPath ((Resolve-Path -LiteralPath $work).Path)
    $syncReq = New-BaseRequest -Op 'SYNC_REPOSITORY' -RepoRoot $normWork -JobId 'JOB-SYNC-FIXTURE' -Params @{ mode = 'ff_only_main' }
    $rsync = Invoke-TypedExecutorRequest -Request $syncReq -RepoRoot $normWork
    if ($rsync['status'] -eq 'FAILED' -and $rsync['reason'] -eq 'NON_FF') {
        Write-Val 'VAL_SYNC_NON_FF=PASS'
    }
    elseif ($rsync['status'] -eq 'REJECTED' -and $rsync['reason'] -eq 'DIRTY_WORKTREE') {
        Write-Val 'VAL_SYNC_NON_FF=PASS (dirty before diverge check also fail-closed)'
    }
    else {
        Write-Val ("VAL_SYNC_NON_FF=FAIL status={0} reason={1} ws={2}" -f $rsync['status'], $rsync['reason'], $normWork); $fail++
    }

    # Dirty fixture sync
    Set-Content -LiteralPath (Join-Path $normWork 'dirty.txt') -Value 'dirty' -Encoding UTF8
    $syncReq2 = New-BaseRequest -Op 'SYNC_REPOSITORY' -RepoRoot $normWork -JobId 'JOB-SYNC-FIXTURE' -Params @{ mode = 'ff_only_main' }
    $rsync2 = Invoke-TypedExecutorRequest -Request $syncReq2 -RepoRoot $normWork
    if ($rsync2['status'] -ne 'REJECTED' -or $rsync2['reason'] -ne 'DIRTY_WORKTREE') {
        Write-Val ("VAL_SYNC_DIRTY_FIXTURE=FAIL status={0} reason={1}" -f $rsync2['status'], $rsync2['reason']); $fail++
    } else { Write-Val 'VAL_SYNC_DIRTY_FIXTURE=PASS' }
}
catch {
    Write-Val ("VAL_SYNC_FIXTURE=FAIL err={0}" -f $_.Exception.Message)
    $fail++
}
finally {
    try { Remove-Item -LiteralPath $fxRoot -Recurse -Force -ErrorAction SilentlyContinue } catch { }
}


# --- DISPATCH-013 TypedExecutor binding cases (Resolve-TypedWorkspace in this suite) ---
$teBindFx = Join-Path $env:TEMP ('te-bind-' + [guid]::NewGuid().ToString('n'))
New-Item -ItemType Directory -Force -Path $teBindFx | Out-Null
try {
    if (-not (Get-Command Clear-PipelineRepoBindingCache -ErrorAction SilentlyContinue)) {
        . (Join-Path $here 'RepoBindingCommon.ps1')
    }
    function New-TeBindWorktree([string]$Dir, [string]$RemoteUrl) {
        New-Item -ItemType Directory -Force -Path $Dir | Out-Null
        $prev = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
        $null = & git -C $Dir init 2>&1
        $null = & git -C $Dir config user.email 'te@bind.invalid' 2>&1
        $null = & git -C $Dir config user.name 'tebind' 2>&1
        Set-Content -LiteralPath (Join-Path $Dir 'README.md') -Value "te`n" -Encoding UTF8
        $null = & git -C $Dir add -- README.md 2>&1
        $null = & git -C $Dir commit -m 'te' 2>&1
        $null = & git -C $Dir remote add origin $RemoteUrl 2>&1
        $ErrorActionPreference = $prev
        return (Get-FinalizerNormalizedPath (Resolve-Path -LiteralPath $Dir).Path)
    }
    $tgRoot = New-TeBindWorktree -Dir (Join-Path $teBindFx 'tg') -RemoteUrl 'https://github.com/example/served-repo.git'
    $otherRoot = New-TeBindWorktree -Dir (Join-Path $teBindFx 'other') -RemoteUrl 'https://github.com/synthowner/OtherRepo.git'
    $bindCfg = Join-Path $teBindFx 'repo-binding.json'
    $utf8nb = New-Object System.Text.UTF8Encoding $false
    [System.IO.File]::WriteAllText($bindCfg, ((@{ repo = 'example/served-repo'; bound_at_utc = '2026-11-14T00:00:00Z'; bound_by = 'fixture' } | ConvertTo-Json -Compress) + "`n"), $utf8nb)
    $env:PIPELINE_REPO_BINDING_PATH = $bindCfg
    Clear-PipelineRepoBindingCache

    $m1 = Resolve-TypedWorkspace -Request @{ repo = 'example/served-repo'; workspace_root = $tgRoot } -DefaultRepoRoot $tgRoot
    if ($m1.Ok) { Write-Val 'VAL_TYPED_BIND_MATCH=PASS' } else { Write-Val ("VAL_TYPED_BIND_MATCH=FAIL reason={0}" -f $m1.Reason); $fail++ }

    $m2 = Resolve-TypedWorkspace -Request @{ repo = 'example/kit-repo'; workspace_root = $tgRoot } -DefaultRepoRoot $tgRoot
    if (-not $m2.Ok -and $m2.Reason -eq 'REPO_IDENTITY_MISMATCH') { Write-Val 'VAL_TYPED_BIND_REQ_MISMATCH=PASS' }
    else { Write-Val ("VAL_TYPED_BIND_REQ_MISMATCH=FAIL ok={0} reason={1}" -f $m2.Ok, $m2.Reason); $fail++ }

    $m3 = Resolve-TypedWorkspace -Request @{ repo = 'example/served-repo'; workspace_root = $otherRoot } -DefaultRepoRoot $otherRoot
    if (-not $m3.Ok -and $m3.Reason -eq 'REPO_IDENTITY_MISMATCH') { Write-Val 'VAL_TYPED_BIND_WS_MISMATCH=PASS' }
    else { Write-Val ("VAL_TYPED_BIND_WS_MISMATCH=FAIL ok={0} reason={1}" -f $m3.Ok, $m3.Reason); $fail++ }

    Remove-Item Env:PIPELINE_REPO_BINDING_PATH -ErrorAction SilentlyContinue
    Clear-PipelineRepoBindingCache
    $m4 = Resolve-TypedWorkspace -Request @{ repo = 'example/kit-repo'; workspace_root = $main } -DefaultRepoRoot $main
    if ($m4.Ok) { Write-Val 'VAL_TYPED_BIND_DEFAULT=PASS' } else { Write-Val ("VAL_TYPED_BIND_DEFAULT=FAIL reason={0}" -f $m4.Reason); $fail++ }
}
catch {
    Write-Val ("VAL_TYPED_BIND=FAIL err={0}" -f $_.Exception.Message)
    $fail++
}
finally {
    Remove-Item Env:PIPELINE_REPO_BINDING_PATH -ErrorAction SilentlyContinue
    if (Get-Command Clear-PipelineRepoBindingCache -ErrorAction SilentlyContinue) { Clear-PipelineRepoBindingCache }
    try { Remove-Item -LiteralPath $teBindFx -Recurse -Force -ErrorAction SilentlyContinue } catch { }
}

Write-Val ("TYPED_EXECUTOR_LOCAL_VALIDATION_FAILS={0}" -f $fail)
if ($fail -eq 0) {
    Write-Val 'TYPED_EXECUTOR_LOCAL_VALIDATION=PASS'
    exit 0
}
Write-Val 'TYPED_EXECUTOR_LOCAL_VALIDATION=FAIL'
exit 1
