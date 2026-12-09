<#
.SYNOPSIS
  Isolated LocalValidation for Pipeline Control Plane OneShot PoC.

.DESCRIPTION
  Does not register Task Scheduler/service. Does not require Cursor to own the receiver.
  Live Telegram getUpdates is avoided for terminal-state and timeout cases (state-first /
  LongPollSeconds=0). Receive-TelegramApprovals.ps1 -LocalValidation covers callback matrix.
#>
[CmdletBinding()]
param([string]$RepoRoot = '')

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$here = Split-Path -Parent $PSCommandPath
. (Join-Path $here 'ApprovalGateCommon.ps1')
. (Join-Path $here 'PipelineFinalizerCommon.ps1')

function Write-Val([string]$m) { Write-Host $m }

function Get-MainRepo([string]$Hint) {
    if (-not [string]::IsNullOrWhiteSpace($Hint)) {
        return (Get-FinalizerNormalizedPath (Resolve-Path -LiteralPath $Hint).Path)
    }
    return (Get-FinalizerNormalizedPath (Resolve-Path -LiteralPath (Join-Path $here '..')).Path)
}

function Invoke-CpCli {
    param(
        [string]$MainRepo,
        [string]$JobId,
        [int]$TimeoutSeconds = 8,
        [int]$LongPollSeconds = 0,
        [string]$RepoRootOverride = ''
    )
    $script = Join-Path $MainRepo 'scripts\Invoke-PipelineControlPlane.ps1'
    $argList = @(
        '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $script,
        '-Mode', 'OneShotApproval',
        '-JobId', $JobId,
        '-TimeoutSeconds', "$TimeoutSeconds",
        '-LongPollSeconds', "$LongPollSeconds"
    )
    if (-not [string]::IsNullOrWhiteSpace($RepoRootOverride)) {
        $argList += @('-RepoRoot', $RepoRootOverride)
    }
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    $out = & powershell.exe @argList 2>&1
    $code = $LASTEXITCODE
    $ErrorActionPreference = $prev
    return [pscustomobject]@{
        ExitCode = $code
        Output   = (($out | ForEach-Object { $_.ToString() }) -join "`n")
    }
}

function Assert-Match([string]$Name, [string]$Text, [string]$Pattern) {
    if ($Text -match $Pattern) {
        Write-Val ("VAL_{0}=PASS" -f $Name)
        return 0
    }
    Write-Val ("VAL_{0}=FAIL pattern={1}" -f $Name, $Pattern)
    Write-Val ("--- OUTPUT ---`n{0}`n--- END ---" -f $Text)
    return 1
}

$fail = 0
$repo = Get-MainRepo -Hint $RepoRoot
Write-Val 'CONTROL_PLANE_LOCAL_VALIDATION=START'
Write-Val ("REPO={0}" -f $repo)

$cpPath = Join-Path $repo 'scripts\Invoke-PipelineControlPlane.ps1'
$recvPath = Join-Path $repo 'scripts\Receive-TelegramApprovals.ps1'
$launcher = Join-Path $repo 'scripts\Start-PipelineControlPlaneOneShot.cmd'
if (-not (Test-Path -LiteralPath $cpPath)) { Write-Val 'VAL_SCRIPT_EXISTS=FAIL'; $fail++ } else { Write-Val 'VAL_SCRIPT_EXISTS=PASS' }
if (-not (Test-Path -LiteralPath $recvPath)) { Write-Val 'VAL_RECV_EXISTS=FAIL'; $fail++ } else { Write-Val 'VAL_RECV_EXISTS=PASS' }
if (-not (Test-Path -LiteralPath $launcher)) { Write-Val 'VAL_LAUNCHER_EXISTS=FAIL'; $fail++ } else { Write-Val 'VAL_LAUNCHER_EXISTS=PASS' }

$cpText = Get-Content -LiteralPath $cpPath -Raw -Encoding UTF8
# Reject powershell/pwsh -Command injection and Invoke-Expression. Do not treat
# Get-Command (DISPATCH-025 binding helper probe) as -Command.
if ($cpText -match 'Invoke-Expression' `
        -or $cpText -match '(?i)(?:powershell|pwsh)[^\r\n]*-\s*Command\b' `
        -or $cpText -match 'Start-Process\s+[^\r\n]*Receive-Telegram') {
    Write-Val 'VAL_NO_EVAL_ARBITRARY=FAIL'
    $fail++
}
else {
    Write-Val 'VAL_NO_EVAL_ARBITRARY=PASS'
}
if ($cpText -match 'Receive-TelegramApprovals\.ps1' -and $cpText -match 'OneShotApproval') {
    Write-Val 'VAL_WRAPS_RECEIVE=PASS'
}
else {
    Write-Val 'VAL_WRAPS_RECEIVE=FAIL'
    $fail++
}
if ($cpText -match 'CURSOR_OWNED_RECEIVER=NO') {
    Write-Val 'VAL_CURSOR_BOUNDARY_MARKER=PASS'
}
else {
    Write-Val 'VAL_CURSOR_BOUNDARY_MARKER=FAIL'
    $fail++
}

# Receiver callback matrix (no live Telegram)
$prev = $ErrorActionPreference
$ErrorActionPreference = 'Continue'
$recvOut = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $recvPath -LocalValidation 2>&1
$recvCode = $LASTEXITCODE
$ErrorActionPreference = $prev
$recvText = (($recvOut | ForEach-Object { $_.ToString() }) -join "`n")
if ($recvCode -ne 0 -or $recvText -notmatch 'LOCAL_VALIDATION=PASS') {
    Write-Val 'VAL_RECEIVE_LOCAL=FAIL'
    Write-Val $recvText
    $fail++
}
else {
    Write-Val 'VAL_RECEIVE_LOCAL=PASS'
}

# Isolated fixture worktree for state-first APPROVED / REJECTED / TIMEOUT
$fxRoot = Join-Path $env:TEMP ("cp-oneshot-val-" + [guid]::NewGuid().ToString('n'))
New-Item -ItemType Directory -Force -Path (Join-Path $fxRoot 'jobs\inbox') | Out-Null
New-Item -ItemType Directory -Force -Path (Join-Path $fxRoot 'scripts') | Out-Null
$prevGit = $ErrorActionPreference
$ErrorActionPreference = 'Continue'
$null = & git -c 'safe.directory=*' init -- $fxRoot 2>&1
$null = & git -c 'safe.directory=*' -C $fxRoot remote add origin 'https://github.com/example/kit-repo.git' 2>&1
$ErrorActionPreference = $prevGit

# Copy only what Control Plane needs; Receive is invoked but LongPoll=0 / state-first avoids live wait.
foreach ($n in @('ApprovalGateCommon.ps1', 'PipelineFinalizerCommon.ps1', 'Invoke-PipelineControlPlane.ps1', 'Receive-TelegramApprovals.ps1')) {
    Copy-Item -LiteralPath (Join-Path $repo ("scripts\" + $n)) -Destination (Join-Path $fxRoot ("scripts\" + $n)) -Force
}

$jobOk = 'JOB-CP-VAL-APPROVED'
$jobRej = 'JOB-CP-VAL-REJECTED'
$jobTo = 'JOB-CP-VAL-TIMEOUT'
$sha = 'a' * 64
foreach ($jid in @($jobOk, $jobRej, $jobTo)) {
    $p = Join-Path $fxRoot ("jobs\inbox\" + $jid + '.md')
    Set-Content -LiteralPath $p -Value ("# {0}`n" -f $jid) -Encoding UTF8
}

$state = New-EmptyApprovalState
Set-ApprovalJob -State $state -JobId $jobOk -Fields @{
    status     = 'APPROVED'
    job_sha256 = $sha
    decision   = 'approve'
    used       = $true
    path       = ("jobs/inbox/{0}.md" -f $jobOk)
}
Set-ApprovalJob -State $state -JobId $jobRej -Fields @{
    status     = 'REJECTED'
    job_sha256 = $sha
    decision   = 'reject'
    used       = $true
    path       = ("jobs/inbox/{0}.md" -f $jobRej)
}
Save-ApprovalState -Path (Get-ApprovalStatePath -Repo $fxRoot) -State $state

$runOk = Invoke-CpCli -MainRepo $repo -JobId $jobOk -TimeoutSeconds 5 -LongPollSeconds 0 -RepoRootOverride $fxRoot
$fail += Assert-Match -Name 'APPROVED_STATE_FIRST' -Text $runOk.Output -Pattern 'CONTROL_PLANE_RESULT=APPROVED'
if ($runOk.ExitCode -ne 0) { Write-Val 'VAL_APPROVED_EXIT=FAIL'; $fail++ } else { Write-Val 'VAL_APPROVED_EXIT=PASS' }

$runRej = Invoke-CpCli -MainRepo $repo -JobId $jobRej -TimeoutSeconds 5 -LongPollSeconds 0 -RepoRootOverride $fxRoot
$fail += Assert-Match -Name 'REJECTED_STATE_FIRST' -Text $runRej.Output -Pattern 'CONTROL_PLANE_RESULT=REJECTED'
if ($runRej.ExitCode -ne 0) { Write-Val 'VAL_REJECTED_EXIT=FAIL'; $fail++ } else { Write-Val 'VAL_REJECTED_EXIT=PASS' }

$runTo = Invoke-CpCli -MainRepo $repo -JobId $jobTo -TimeoutSeconds 6 -LongPollSeconds 0 -RepoRootOverride $fxRoot
$fail += Assert-Match -Name 'TIMEOUT_NO_CALLBACK' -Text $runTo.Output -Pattern 'CONTROL_PLANE_RESULT=TIMEOUT'
if ($runTo.ExitCode -ne 3) { Write-Val ("VAL_TIMEOUT_EXIT=FAIL code={0}" -f $runTo.ExitCode); $fail++ } else { Write-Val 'VAL_TIMEOUT_EXIT=PASS' }

$runBad = Invoke-CpCli -MainRepo $repo -JobId 'bad/job' -TimeoutSeconds 5 -LongPollSeconds 0 -RepoRootOverride $fxRoot
$fail += Assert-Match -Name 'BAD_JOB_ID' -Text $runBad.Output -Pattern 'CONTROL_PLANE_RESULT=FAILED_SAFE'
$fail += Assert-Match -Name 'BAD_JOB_REASON' -Text $runBad.Output -Pattern 'REASON=BAD_JOB_ID'

# Launcher must not embed Cursor Agent invocation
$launcherText = Get-Content -LiteralPath $launcher -Raw -Encoding UTF8
if ($launcherText -match 'cursor' -and $launcherText -notmatch 'CURSOR_OWNED_RECEIVER=NO') {
    Write-Val 'VAL_LAUNCHER_NO_CURSOR=FAIL'
    $fail++
}
else {
    Write-Val 'VAL_LAUNCHER_EXTERNAL=PASS'
}

# --- DISPATCH-025 control-plane entry binding init ---
function New-CpBindFixture {
    param([string]$Root, [string]$OriginUrl, [string]$BoundRepo = '')
    if (Test-Path -LiteralPath $Root) { Remove-Item -LiteralPath $Root -Recurse -Force }
    New-Item -ItemType Directory -Force -Path $Root | Out-Null
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    $null = & git -C $Root init 2>&1
    $null = & git -C $Root checkout -b main 2>&1
    Set-Content -LiteralPath (Join-Path $Root 'README.md') -Value "cp-bind`n" -Encoding UTF8
    $null = & git -C $Root add -- README.md 2>&1
    $null = & git -C $Root -c user.email='cp@bind.invalid' -c user.name='cpbind' commit -m 'cp' 2>&1
    $null = & git -C $Root remote add origin $OriginUrl 2>&1
    $ErrorActionPreference = $prev
    if (-not [string]::IsNullOrWhiteSpace($BoundRepo)) {
        $pl = Join-Path $Root '.pipeline-local'
        New-Item -ItemType Directory -Force -Path $pl | Out-Null
        $utf8nb = New-Object System.Text.UTF8Encoding $false
        $json = ((@{
                    repo         = $BoundRepo
                    bound_at_utc = '2026-11-16T00:00:00Z'
                    bound_by     = 'dispatch-025-fixture'
                } | ConvertTo-Json -Compress) + "`n")
        [System.IO.File]::WriteAllText((Join-Path $pl 'repo-binding.json'), $json, $utf8nb)
    }
    return $Root
}

if (Get-Command Clear-PipelineRepoBindingCache -ErrorAction SilentlyContinue) {
    Clear-PipelineRepoBindingCache
}
$cpBindRoot = Join-Path $env:TEMP ("cp-bind-025-" + [guid]::NewGuid().ToString('N'))
try {
    $cpMatch = New-CpBindFixture -Root (Join-Path $cpBindRoot 'match') `
        -OriginUrl 'https://github.com/example/served-repo.git' `
        -BoundRepo 'example/served-repo'
    $runCpMatch = Invoke-CpCli -MainRepo $repo -JobId 'JOB-CP-BIND-MATCH' -TimeoutSeconds 5 `
        -LongPollSeconds 0 -RepoRootOverride $cpMatch
    if ($runCpMatch.Output -match 'REASON=REPO_IDENTITY_MISMATCH') {
        Write-Val 'VAL_CP_ENTRY_BIND_MATCH=FAIL still_mismatch'
        $fail++
    }
    elseif ($runCpMatch.Output -match 'REPO_BINDING repo=example/served-repo') {
        Write-Val 'VAL_CP_ENTRY_BIND_MATCH=PASS'
    }
    else {
        $snip = ($runCpMatch.Output -replace '\s+', ' ')
        if ($snip.Length -gt 220) { $snip = $snip.Substring(0, 220) }
        Write-Val ("VAL_CP_ENTRY_BIND_MATCH=FAIL out={0}" -f $snip)
        $fail++
    }

    $cpMis = New-CpBindFixture -Root (Join-Path $cpBindRoot 'mismatch') `
        -OriginUrl 'https://github.com/example/SomeOtherRepo.git' `
        -BoundRepo 'example/served-repo'
    $runCpMis = Invoke-CpCli -MainRepo $repo -JobId 'JOB-CP-BIND-MIS' -TimeoutSeconds 5 `
        -LongPollSeconds 0 -RepoRootOverride $cpMis
    if ($runCpMis.Output -match 'REASON=REPO_IDENTITY_MISMATCH' `
            -and $runCpMis.Output -match 'OBSERVED=example/SomeOtherRepo') {
        Write-Val 'VAL_CP_ENTRY_BIND_MISMATCH_STILL=PASS'
    }
    else {
        $snip = ($runCpMis.Output -replace '\s+', ' ')
        if ($snip.Length -gt 220) { $snip = $snip.Substring(0, 220) }
        Write-Val ("VAL_CP_ENTRY_BIND_MISMATCH_STILL=FAIL out={0}" -f $snip)
        $fail++
    }

    $cpDefOk = New-CpBindFixture -Root (Join-Path $cpBindRoot 'def-ok') `
        -OriginUrl 'https://github.com/example/kit-repo.git'
    $runCpDefOk = Invoke-CpCli -MainRepo $repo -JobId 'JOB-CP-BIND-DEF-OK' -TimeoutSeconds 5 `
        -LongPollSeconds 0 -RepoRootOverride $cpDefOk
    $cpDefMis = New-CpBindFixture -Root (Join-Path $cpBindRoot 'def-mis') `
        -OriginUrl 'https://github.com/example/served-repo.git'
    $runCpDefMis = Invoke-CpCli -MainRepo $repo -JobId 'JOB-CP-BIND-DEF-MIS' -TimeoutSeconds 5 `
        -LongPollSeconds 0 -RepoRootOverride $cpDefMis
    if ($runCpDefOk.Output -notmatch 'REASON=REPO_IDENTITY_MISMATCH' `
            -and $runCpDefMis.Output -match 'REASON=REPO_IDENTITY_MISMATCH' `
            -and $runCpDefMis.Output -match 'OBSERVED=example/served-repo') {
        Write-Val 'VAL_CP_ENTRY_BIND_DEFAULT_UNCHANGED=PASS'
    }
    else {
        $okSnip = ($runCpDefOk.Output -replace '\s+', ' ')
        $misSnip = ($runCpDefMis.Output -replace '\s+', ' ')
        if ($okSnip.Length -gt 120) { $okSnip = $okSnip.Substring(0, 120) }
        if ($misSnip.Length -gt 120) { $misSnip = $misSnip.Substring(0, 120) }
        Write-Val ("VAL_CP_ENTRY_BIND_DEFAULT_UNCHANGED=FAIL ok={0} mis={1}" -f $okSnip, $misSnip)
        $fail++
    }
}
finally {
    if (Get-Command Clear-PipelineRepoBindingCache -ErrorAction SilentlyContinue) {
        Clear-PipelineRepoBindingCache
    }
    try { Remove-Item -LiteralPath $cpBindRoot -Recurse -Force -ErrorAction SilentlyContinue } catch { }
}

try { Remove-Item -LiteralPath $fxRoot -Recurse -Force -ErrorAction SilentlyContinue } catch { }

if ($fail -eq 0) {
    Write-Val 'CONTROL_PLANE_LOCAL_VALIDATION=PASS'
    exit 0
}
Write-Val ("CONTROL_PLANE_LOCAL_VALIDATION=FAIL count={0}" -f $fail)
exit 1
