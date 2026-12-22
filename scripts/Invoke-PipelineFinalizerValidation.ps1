<#
.SYNOPSIS
  LocalValidation for Pipeline Finalizer DryRun + Apply PoC.
.DESCRIPTION
  Isolated git fixtures + bare remotes. Never touches production finalization of the main repo.
#>
[CmdletBinding()]
param(
    [string]$RepoRoot = ''
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$here = Split-Path -Parent $PSCommandPath
. (Join-Path $here 'RepoBindingCommon.ps1')
. (Join-Path $here 'PipelineFinalizerCommon.ps1')

function Write-Val([string]$m) { Write-Host $m }

function Get-MainRepo([string]$Hint) {
    if (-not [string]::IsNullOrWhiteSpace($Hint)) {
        return (Get-FinalizerNormalizedPath (Resolve-Path -LiteralPath $Hint).Path)
    }
    return (Get-FinalizerNormalizedPath (Resolve-Path -LiteralPath (Join-Path $here '..')).Path)
}

function Invoke-FixGit {
    param([string]$Repo, [string[]]$GitArgs)
    $safe = ($Repo -replace '\\', '/')
    $all = @('-c', ("safe.directory={0}" -f $safe), '-C', $Repo) + $GitArgs
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    $out = & git @all 2>&1
    $code = $LASTEXITCODE
    $ErrorActionPreference = $prev
    $lines = @($out | ForEach-Object { "$_".Trim() } | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
    if ($code -ne 0) {
        throw ("FIXTURE_GIT_FAIL exit={0} args={1} out={2}" -f $code, ($GitArgs -join ' '), ($lines -join '; '))
    }
    for ($i = $lines.Length - 1; $i -ge 0; $i--) {
        if ($lines[$i] -match '^[0-9a-f]{40}$') { return $lines[$i] }
    }
    return (($lines) -join "`n").Trim()
}

function New-ReadyReport {
    param(
        [string]$Path,
        [string]$JobId,
        [string]$RepoIdentity,
        [string]$Workspace,
        [string]$Branch,
        [string[]]$AllowPaths,
        [string]$CommitMessage,
        [string]$BaseSha = '',
        [switch]$DuplicateBlock,
        [switch]$Malformed,
        [switch]$OmitBlock
    )
    $dir = Split-Path -Parent $Path
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
    $utf8 = New-Object System.Text.UTF8Encoding $true
    if ($OmitBlock) {
        [System.IO.File]::WriteAllText($Path, "# Fixture Report`n`nNo ready block.`n", $utf8)
        return
    }
    if ($Malformed) {
        $bad = "# Fixture Report`n`n## READY_FOR_FINALIZE`n`n" + '```yaml' + "`nstatus: READY_FOR_FINALIZE`nthis is not: valid: yaml :::`n" + '```' + "`n"
        [System.IO.File]::WriteAllText($Path, $bad, $utf8)
        return
    }
    $wsYaml = ($Workspace -replace '\\', '/')
    $bodyLines = New-Object System.Collections.Generic.List[string]
    [void]$bodyLines.Add('schema_version: 1')
    [void]$bodyLines.Add('status: READY_FOR_FINALIZE')
    [void]$bodyLines.Add(('job_id: {0}' -f $JobId))
    [void]$bodyLines.Add(('repo: {0}' -f $RepoIdentity))
    [void]$bodyLines.Add(('workspace_root: "{0}"' -f $wsYaml))
    [void]$bodyLines.Add(('expected_branch: {0}' -f $Branch))
    [void]$bodyLines.Add(('commit_message: "{0}"' -f ($CommitMessage -replace '"', '''')))
    if (-not [string]::IsNullOrWhiteSpace($BaseSha)) {
        [void]$bodyLines.Add(('expected_base_sha: {0}' -f $BaseSha.Trim()))
    }
    [void]$bodyLines.Add('allow_paths:')
    foreach ($a in @($AllowPaths)) { [void]$bodyLines.Add(('  - {0}' -f $a)) }
    $fenceOpen = '```yaml'
    $fenceClose = '```'
    $fence = $fenceOpen + "`n" + ($bodyLines -join "`n") + "`n" + $fenceClose
    $doc = '# Fixture Report' + "`n`n" + '## READY_FOR_FINALIZE' + "`n`n" + $fence + "`n"
    if ($DuplicateBlock) { $doc = $doc + "`n" + '## READY_FOR_FINALIZE' + "`n`n" + $fence + "`n" }
    [System.IO.File]::WriteAllText($Path, $doc, $utf8)
}

function Invoke-FinalizerCli {
    param(
        [string]$MainRepo,
        [string]$FixtureRepo,
        [string]$ReportPath,
        [string]$ExpectedJobId = '',
        [switch]$DryRun,
        [switch]$Apply,
        [switch]$SkipTelegram,
        [switch]$InjectTelegramFail,
        [hashtable]$ExtraEnv = $null
    )
    $scriptPath = Join-Path $MainRepo 'scripts\Invoke-PipelineFinalizer.ps1'
    $argList = @(
        '-NoProfile', '-ExecutionPolicy', 'Bypass',
        '-File', $scriptPath,
        '-ReportPath', $ReportPath,
        '-RepoRoot', $FixtureRepo
    )
    if ($DryRun) { $argList += '-DryRun' }
    if ($Apply) { $argList += '-Apply' }
    if ($SkipTelegram) { $argList += '-SkipTelegram' }
    if ($InjectTelegramFail) { $argList += '-InjectTelegramFail' }
    if (-not [string]::IsNullOrWhiteSpace($ExpectedJobId)) {
        $argList += @('-ExpectedJobId', $ExpectedJobId)
    }
    $tmpOut = Join-Path $env:TEMP ("finalizer-val-{0}.txt" -f [guid]::NewGuid().ToString('N'))
    $tmpErr = Join-Path $env:TEMP ("finalizer-val-{0}.err.txt" -f [guid]::NewGuid().ToString('N'))
    try {
        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = 'powershell'
        $psi.Arguments = ($argList | ForEach-Object {
            if ($_ -match '\s') { '"{0}"' -f $_ } else { $_ }
        }) -join ' '
        $psi.UseShellExecute = $false
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError = $true
        $psi.CreateNoWindow = $true
        if ($null -ne $ExtraEnv) {
            foreach ($k in $ExtraEnv.Keys) { $psi.EnvironmentVariables[$k] = [string]$ExtraEnv[$k] }
        }
        $p = New-Object System.Diagnostics.Process
        $p.StartInfo = $psi
        [void]$p.Start()
        $out = $p.StandardOutput.ReadToEnd()
        $err = $p.StandardError.ReadToEnd()
        $p.WaitForExit()
        return [pscustomobject]@{ ExitCode = $p.ExitCode; Output = $out; Err = $err }
    }
    finally {
        Remove-Item -LiteralPath $tmpOut -Force -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath $tmpErr -Force -ErrorAction SilentlyContinue
    }
}

function Assert-Result {
    param(
        [string]$Name,
        [object]$Run,
        [string]$ExpectResult,
        [string]$ExpectReason = ''
    )
    $ok = $true
    if ($Run.Output -notmatch ("FINALIZER_RESULT={0}" -f [regex]::Escape($ExpectResult))) { $ok = $false }
    if ($ExpectResult -eq 'DRY_RUN_READY') {
        if ($Run.Output -notmatch 'MUTATIONS_EXECUTED=NONE') { $ok = $false }
    }
    if (-not [string]::IsNullOrWhiteSpace($ExpectReason)) {
        if ($Run.Output -notmatch ("REASON={0}" -f [regex]::Escape($ExpectReason))) { $ok = $false }
    }
    if ($ok) { Write-Val ("VAL_{0}=PASS" -f $Name); return 0 }
    Write-Val ("VAL_{0}=FAIL" -f $Name)
    Write-Val ("DETAIL_EXIT={0}" -f $Run.ExitCode)
    $snip = $Run.Output
    if ($snip.Length -gt 700) { $snip = $snip.Substring(0, 700) }
    Write-Val ("DETAIL_OUT={0}" -f ($snip -replace "`r?`n", ' | '))
    return 1
}

function Initialize-ApplyFixture([string]$Root) {
    if (Test-Path -LiteralPath $Root) { Remove-Item -LiteralPath $Root -Recurse -Force }
    New-Item -ItemType Directory -Force -Path $Root | Out-Null
    $bare = Join-Path $Root 'remote.git'
    $work = Join-Path $Root 'work'
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    $null = & git -c 'safe.directory=*' init --bare -- $bare 2>&1
    if ($LASTEXITCODE -ne 0) { $ErrorActionPreference = $prev; throw 'BARE_INIT_FAILED' }
    $ErrorActionPreference = $prev
    New-Item -ItemType Directory -Force -Path (Join-Path $work 'docs\reports') | Out-Null
    New-Item -ItemType Directory -Force -Path (Join-Path $work 'scripts') | Out-Null
    $null = Invoke-FixGit -Repo $work -GitArgs @('init')
    try { $null = Invoke-FixGit -Repo $work -GitArgs @('switch', '-c', 'main') }
    catch { $null = Invoke-FixGit -Repo $work -GitArgs @('checkout', '-b', 'main') }
    # Identity must parse as example/kit-repo; redirect fetch/push to local bare.
    $githubUrl = 'https://github.com/example/kit-repo.git'
    $null = Invoke-FixGit -Repo $work -GitArgs @('remote', 'add', 'origin', $githubUrl)
    $bareUrl = 'file:///' + (($bare -replace '\\', '/').TrimStart('/'))
    $null = Invoke-FixGit -Repo $work -GitArgs @('config', ("url.{0}.insteadOf" -f $bareUrl), $githubUrl)
    Set-Content -LiteralPath (Join-Path $work 'README.md') -Value "# fixture`n" -Encoding UTF8
    Set-Content -LiteralPath (Join-Path $work '.gitignore') -Value ".pipeline-local/`n" -Encoding UTF8
    Set-Content -LiteralPath (Join-Path $work 'scripts\keep.txt') -Value "keep`n" -Encoding UTF8
    $null = Invoke-FixGit -Repo $work -GitArgs @(
        '-c', 'user.name=FinalizerFixture', '-c', 'user.email=finalizer-fixture@example.invalid',
        'add', '--', 'README.md', '.gitignore', 'scripts/keep.txt'
    )
    $null = Invoke-FixGit -Repo $work -GitArgs @(
        '-c', 'user.name=FinalizerFixture', '-c', 'user.email=finalizer-fixture@example.invalid',
        'commit', '-m', 'fixture base'
    )
    $head = Invoke-FixGit -Repo $work -GitArgs @('rev-parse', 'HEAD')
    $null = Invoke-FixGit -Repo $work -GitArgs @('push', '-u', 'origin', 'main')
    return [pscustomobject]@{ Work = $work; Bare = $bare; Head = $head }
}

$fixtureRoot = $null
$applyRoot = $null
try {
    $main = Get-MainRepo -Hint $RepoRoot
    Write-Val 'FINALIZER_LOCAL_VALIDATION=START'
    $fail = 0
    $job = 'JOB-PIPELINE-FINALIZER-APPLY-POC-001'
    $repoId = 'example/kit-repo'

    # ========== DryRun matrix (preserve) ==========
    $fixtureRoot = Join-Path $main ('.pipeline-local\fixtures\finalizer-dryrun-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
    New-Item -ItemType Directory -Force -Path $fixtureRoot | Out-Null
    # reuse apply-style fixture without bare for dryrun-only cases
    $dry = Initialize-ApplyFixture -Root (Join-Path $fixtureRoot 'dry')
    $ws = $dry.Work
    $head = $dry.Head
    $reportRel = 'docs/reports/fixture-finalizer.md'
    $reportPath = Join-Path $ws ($reportRel -replace '/', '\')
    $scriptRel = 'scripts/finalizer-cand.txt'
    $scriptPath = Join-Path $ws ($scriptRel -replace '/', '\')

    Set-Content -LiteralPath $scriptPath -Value "candidate ok`n" -Encoding UTF8
    New-ReadyReport -Path $reportPath -JobId $job -RepoIdentity $repoId -Workspace $ws `
        -Branch 'main' -AllowPaths @($reportRel, $scriptRel) `
        -CommitMessage 'Finalize JOB-PIPELINE-FINALIZER-APPLY-POC-001.' -BaseSha $head
    $run = Invoke-FinalizerCli -MainRepo $main -FixtureRepo $ws -ReportPath $reportPath -ExpectedJobId $job -DryRun
    $fail += Assert-Result -Name 'DRYRUN_NONMUTATING' -Run $run -ExpectResult 'DRY_RUN_READY'
    $headAfter = Invoke-FixGit -Repo $ws -GitArgs @('rev-parse', 'HEAD')
    if ($headAfter -ne $head) { Write-Val 'VAL_DRYRUN_HEAD_UNCHANGED=FAIL'; $fail++ } else { Write-Val 'VAL_DRYRUN_HEAD_UNCHANGED=PASS' }

    # mode required
    $run = Invoke-FinalizerCli -MainRepo $main -FixtureRepo $ws -ReportPath $reportPath
    $fail += Assert-Result -Name 'MODE_REQUIRED' -Run $run -ExpectResult 'BLOCKED_NEEDS_ALPHA' -ExpectReason 'MODE_REQUIRED'

    # missing / duplicate / wrong bindings (DryRun)
    New-ReadyReport -Path $reportPath -JobId $job -RepoIdentity $repoId -Workspace $ws -Branch 'main' `
        -AllowPaths @($reportRel) -CommitMessage 'x' -OmitBlock
    $run = Invoke-FinalizerCli -MainRepo $main -FixtureRepo $ws -ReportPath $reportPath -DryRun
    $fail += Assert-Result -Name 'MISSING_READY' -Run $run -ExpectResult 'BLOCKED_NEEDS_ALPHA' -ExpectReason 'MISSING_READY_BLOCK'

    New-ReadyReport -Path $reportPath -JobId $job -RepoIdentity $repoId -Workspace $ws -Branch 'main' `
        -AllowPaths @($reportRel, $scriptRel) -CommitMessage 'x' -DuplicateBlock
    $run = Invoke-FinalizerCli -MainRepo $main -FixtureRepo $ws -ReportPath $reportPath -DryRun
    $fail += Assert-Result -Name 'DUPLICATE_READY' -Run $run -ExpectResult 'BLOCKED_NEEDS_ALPHA' -ExpectReason 'DUPLICATE_READY_BLOCK'

    New-ReadyReport -Path $reportPath -JobId 'JOB-OTHER' -RepoIdentity $repoId -Workspace $ws -Branch 'main' `
        -AllowPaths @($reportRel, $scriptRel) -CommitMessage 'x'
    $run = Invoke-FinalizerCli -MainRepo $main -FixtureRepo $ws -ReportPath $reportPath -ExpectedJobId $job -DryRun
    $fail += Assert-Result -Name 'WRONG_JOB' -Run $run -ExpectResult 'BLOCKED_NEEDS_ALPHA' -ExpectReason 'JOB_ID_MISMATCH'

    New-ReadyReport -Path $reportPath -JobId $job -RepoIdentity 'other/repo' -Workspace $ws -Branch 'main' `
        -AllowPaths @($reportRel, $scriptRel) -CommitMessage 'x'
    $run = Invoke-FinalizerCli -MainRepo $main -FixtureRepo $ws -ReportPath $reportPath -DryRun
    $fail += Assert-Result -Name 'WRONG_REPO' -Run $run -ExpectResult 'BLOCKED_NEEDS_ALPHA' -ExpectReason 'REPO_MISMATCH'

    New-ReadyReport -Path $reportPath -JobId $job -RepoIdentity $repoId -Workspace 'C:\Not\This\Workspace' -Branch 'main' `
        -AllowPaths @($reportRel, $scriptRel) -CommitMessage 'x'
    $run = Invoke-FinalizerCli -MainRepo $main -FixtureRepo $ws -ReportPath $reportPath -DryRun
    $fail += Assert-Result -Name 'WRONG_WORKSPACE' -Run $run -ExpectResult 'BLOCKED_NEEDS_ALPHA' -ExpectReason 'WORKSPACE_MISMATCH'

    New-ReadyReport -Path $reportPath -JobId $job -RepoIdentity $repoId -Workspace $ws -Branch 'develop' `
        -AllowPaths @($reportRel, $scriptRel) -CommitMessage 'x'
    $run = Invoke-FinalizerCli -MainRepo $main -FixtureRepo $ws -ReportPath $reportPath -DryRun
    $fail += Assert-Result -Name 'WRONG_BRANCH' -Run $run -ExpectResult 'BLOCKED_NEEDS_ALPHA' -ExpectReason 'BRANCH_MISMATCH'

    # unrelated / secret (DryRun)
    Set-Content -LiteralPath $scriptPath -Value "candidate ok`n" -Encoding UTF8
    New-ReadyReport -Path $reportPath -JobId $job -RepoIdentity $repoId -Workspace $ws -Branch 'main' `
        -AllowPaths @($reportRel, $scriptRel) -CommitMessage 'x' -BaseSha $head
    Set-Content -LiteralPath (Join-Path $ws 'README.md') -Value "modified unrelated`n" -Encoding UTF8
    $run = Invoke-FinalizerCli -MainRepo $main -FixtureRepo $ws -ReportPath $reportPath -DryRun
    $fail += Assert-Result -Name 'UNRELATED_MODIFIED' -Run $run -ExpectResult 'BLOCKED_NEEDS_ALPHA' -ExpectReason 'UNRELATED_WORKTREE_CHANGE'
    $null = Invoke-FixGit -Repo $ws -GitArgs @('checkout', '--', 'README.md')

    Set-Content -LiteralPath (Join-Path $ws 'unrelated-untracked.txt') -Value "x`n" -Encoding UTF8
    $run = Invoke-FinalizerCli -MainRepo $main -FixtureRepo $ws -ReportPath $reportPath -DryRun
    $fail += Assert-Result -Name 'UNRELATED_UNTRACKED' -Run $run -ExpectResult 'BLOCKED_NEEDS_ALPHA' -ExpectReason 'UNRELATED_UNTRACKED'
    Remove-Item -LiteralPath (Join-Path $ws 'unrelated-untracked.txt') -Force

    Set-Content -LiteralPath (Join-Path $ws 'unrelated-staged.txt') -Value "staged`n" -Encoding UTF8
    $null = Invoke-FixGit -Repo $ws -GitArgs @('add', '--', 'unrelated-staged.txt')
    $run = Invoke-FinalizerCli -MainRepo $main -FixtureRepo $ws -ReportPath $reportPath -DryRun
    $fail += Assert-Result -Name 'UNRELATED_STAGED' -Run $run -ExpectResult 'BLOCKED_NEEDS_ALPHA' -ExpectReason 'UNRELATED_STAGED'
    $null = Invoke-FixGit -Repo $ws -GitArgs @('rm', '-f', '--cached', 'unrelated-staged.txt')
    Remove-Item -LiteralPath (Join-Path $ws 'unrelated-staged.txt') -Force -ErrorAction SilentlyContinue

    $fakeTok = '1234567890' + ':' + ('AAH' + ('x' * 28) + 'DUMMY')
    Set-Content -LiteralPath $scriptPath -Value ("token={0}`n" -f $fakeTok) -Encoding UTF8
    New-ReadyReport -Path $reportPath -JobId $job -RepoIdentity $repoId -Workspace $ws -Branch 'main' `
        -AllowPaths @($reportRel, $scriptRel) -CommitMessage 'x' -BaseSha $head
    $run = Invoke-FinalizerCli -MainRepo $main -FixtureRepo $ws -ReportPath $reportPath -DryRun
    $fail += Assert-Result -Name 'SECRET_LIKE' -Run $run -ExpectResult 'BLOCKED_NEEDS_ALPHA' -ExpectReason 'SECRET_SCAN_FAILED'
    Set-Content -LiteralPath $scriptPath -Value "candidate ok`n" -Encoding UTF8

    # ========== Apply happy path ==========
    $applyRoot = Join-Path $main ('.pipeline-local\fixtures\finalizer-apply-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
    $fx = Initialize-ApplyFixture -Root $applyRoot
    $aws = $fx.Work
    $ahead = $fx.Head
    $areportRel = 'docs/reports/fixture-finalizer.md'
    $areport = Join-Path $aws ($areportRel -replace '/', '\')
    $ascriptRel = 'scripts/finalizer-cand.txt'
    $ascript = Join-Path $aws ($ascriptRel -replace '/', '\')
    Set-Content -LiteralPath $ascript -Value "apply candidate`n" -Encoding UTF8
    New-ReadyReport -Path $areport -JobId $job -RepoIdentity $repoId -Workspace $aws -Branch 'main' `
        -AllowPaths @($areportRel, $ascriptRel) `
        -CommitMessage 'Finalize JOB-PIPELINE-FINALIZER-APPLY-POC-001.' -BaseSha $ahead
    $run = Invoke-FinalizerCli -MainRepo $main -FixtureRepo $aws -ReportPath $areport -ExpectedJobId $job -Apply -SkipTelegram
    $fail += Assert-Result -Name 'APPLY_VALID' -Run $run -ExpectResult 'FINALIZED'
    $newHead = Invoke-FixGit -Repo $aws -GitArgs @('rev-parse', 'HEAD')
    $remoteHead = Invoke-FixGit -Repo $aws -GitArgs @('rev-parse', 'origin/main')
    if ($newHead -ne $remoteHead -or $newHead -eq $ahead) {
        Write-Val 'VAL_APPLY_REMOTE_VERIFY=FAIL'; $fail++
    }
    else { Write-Val 'VAL_APPLY_REMOTE_VERIFY=PASS' }

    # second Apply -> ALREADY_FINALIZED
    $run = Invoke-FinalizerCli -MainRepo $main -FixtureRepo $aws -ReportPath $areport -ExpectedJobId $job -Apply -SkipTelegram
    $fail += Assert-Result -Name 'APPLY_IDEMPOTENT' -Run $run -ExpectResult 'ALREADY_FINALIZED'
    $head2 = Invoke-FixGit -Repo $aws -GitArgs @('rev-parse', 'HEAD')
    if ($head2 -ne $newHead) { Write-Val 'VAL_APPLY_NO_DUP_COMMIT=FAIL'; $fail++ } else { Write-Val 'VAL_APPLY_NO_DUP_COMMIT=PASS' }

    # ========== Apply negative: unrelated before stage ==========
    $fx2 = Initialize-ApplyFixture -Root (Join-Path $applyRoot 'neg')
    $w2 = $fx2.Work; $h2 = $fx2.Head
    $r2 = Join-Path $w2 'docs\reports\fixture-finalizer.md'
    $s2 = Join-Path $w2 'scripts\finalizer-cand.txt'
    Set-Content -LiteralPath $s2 -Value "c`n" -Encoding UTF8
    New-ReadyReport -Path $r2 -JobId $job -RepoIdentity $repoId -Workspace $w2 -Branch 'main' `
        -AllowPaths @('docs/reports/fixture-finalizer.md', 'scripts/finalizer-cand.txt') -CommitMessage 'x' -BaseSha $h2
    Set-Content -LiteralPath (Join-Path $w2 'README.md') -Value "bad`n" -Encoding UTF8
    $run = Invoke-FinalizerCli -MainRepo $main -FixtureRepo $w2 -ReportPath $r2 -Apply -SkipTelegram
    $fail += Assert-Result -Name 'APPLY_BLOCK_UNRELATED_MOD' -Run $run -ExpectResult 'BLOCKED_NEEDS_ALPHA' -ExpectReason 'UNRELATED_WORKTREE_CHANGE'
    $h2b = Invoke-FixGit -Repo $w2 -GitArgs @('rev-parse', 'HEAD')
    if ($h2b -ne $h2) { Write-Val 'VAL_APPLY_NO_STAGE_ON_BLOCK=FAIL'; $fail++ } else { Write-Val 'VAL_APPLY_NO_STAGE_ON_BLOCK=PASS' }

    # remote advanced before preflight
    $fx3 = Initialize-ApplyFixture -Root (Join-Path $applyRoot 'remoteadv')
    $w3 = $fx3.Work; $h3 = $fx3.Head
    $r3 = Join-Path $w3 'docs\reports\fixture-finalizer.md'
    $s3 = Join-Path $w3 'scripts\finalizer-cand.txt'
    Set-Content -LiteralPath $s3 -Value "c`n" -Encoding UTF8
    New-ReadyReport -Path $r3 -JobId $job -RepoIdentity $repoId -Workspace $w3 -Branch 'main' `
        -AllowPaths @('docs/reports/fixture-finalizer.md', 'scripts/finalizer-cand.txt') -CommitMessage 'x' -BaseSha $h3
    # advance bare remote with another clone
    $other = Join-Path $applyRoot 'remoteadv-other'
    if (Test-Path -LiteralPath $other) { Remove-Item -LiteralPath $other -Recurse -Force }
    $prevEA = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    $null = & git -c 'safe.directory=*' clone --branch main -- $fx3.Bare $other 2>&1
    if ($LASTEXITCODE -ne 0) { $ErrorActionPreference = $prevEA; throw 'CLONE_OTHER_FAILED' }
    $ErrorActionPreference = $prevEA
    Set-Content -LiteralPath (Join-Path $other 'extra.txt') -Value "remote move`n" -Encoding UTF8
    $null = Invoke-FixGit -Repo $other -GitArgs @(
        '-c', 'user.name=Other', '-c', 'user.email=o@e.invalid', 'add', '--', 'extra.txt'
    )
    $null = Invoke-FixGit -Repo $other -GitArgs @(
        '-c', 'user.name=Other', '-c', 'user.email=o@e.invalid', 'commit', '-m', 'remote advance'
    )
    $null = Invoke-FixGit -Repo $other -GitArgs @('push', 'origin', 'HEAD:main')
    $run = Invoke-FinalizerCli -MainRepo $main -FixtureRepo $w3 -ReportPath $r3 -Apply -SkipTelegram
    $fail += Assert-Result -Name 'REMOTE_ADVANCED' -Run $run -ExpectResult 'BLOCKED_NEEDS_ALPHA' -ExpectReason 'BASE_SHA_DRIFT'
    $h3Held = Invoke-FixGit -Repo $w3 -GitArgs @('rev-parse', 'HEAD')
    if ($h3Held -eq $h3 -and $run.Output -match 'NONBENIGN_PATHS=.*extra\.txt' -and $run.Output -notmatch 'CREATED_COMMIT=') {
        Write-Val 'VAL_083_ORIGIN_NONBENIGN=PASS'
    }
    else {
        Write-Val ("VAL_083_ORIGIN_NONBENIGN=FAIL head={0} base={1}" -f $h3Held, $h3)
        $fail++
    }

    # DISPATCH-083 (a): local HEAD held at the READY base, origin advanced by an inbox paper only.
    $fxIn = Initialize-ApplyFixture -Root (Join-Path $applyRoot 'origin-inbox')
    $wIn = $fxIn.Work
    $hIn = $fxIn.Head
    $rIn = Join-Path $wIn 'docs\reports\fixture-finalizer.md'
    Set-Content -LiteralPath (Join-Path $wIn 'scripts\finalizer-cand.txt') -Value "inbox cand`n" -Encoding UTF8
    New-ReadyReport -Path $rIn -JobId $job -RepoIdentity $repoId -Workspace $wIn -Branch 'main' `
        -AllowPaths @('docs/reports/fixture-finalizer.md', 'scripts/finalizer-cand.txt') `
        -CommitMessage 'Finalize origin inbox drift.' -BaseSha $hIn
    $otherIn = Join-Path $applyRoot 'origin-inbox-other'
    if (Test-Path -LiteralPath $otherIn) { Remove-Item -LiteralPath $otherIn -Recurse -Force }
    $prevIn = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    $null = & git -c 'safe.directory=*' clone --branch main -- $fxIn.Bare $otherIn 2>&1
    if ($LASTEXITCODE -ne 0) { $ErrorActionPreference = $prevIn; throw 'CLONE_INBOX_OTHER_FAILED' }
    $ErrorActionPreference = $prevIn
    $inboxRel = 'jobs/inbox/JOB-DISPATCH-083-ACCEPT-SHAPE.md'
    $inboxFull = Join-Path $otherIn ($inboxRel -replace '/', '\')
    New-Item -ItemType Directory -Force -Path (Split-Path -Parent $inboxFull) | Out-Null
    Set-Content -LiteralPath $inboxFull -Value "probe paper`n" -Encoding UTF8
    $null = Invoke-FixGit -Repo $otherIn -GitArgs @(
        '-c', 'user.name=Other', '-c', 'user.email=o@e.invalid', 'add', '--', $inboxRel
    )
    $null = Invoke-FixGit -Repo $otherIn -GitArgs @(
        '-c', 'user.name=Other', '-c', 'user.email=o@e.invalid', 'commit', '-m', 'inbox paper'
    )
    $probeIn = Invoke-FixGit -Repo $otherIn -GitArgs @('rev-parse', 'HEAD')
    $null = Invoke-FixGit -Repo $otherIn -GitArgs @('push', 'origin', 'HEAD:main')
    $heldIn = Invoke-FixGit -Repo $wIn -GitArgs @('rev-parse', 'HEAD')
    $runIn = Invoke-FinalizerCli -MainRepo $main -FixtureRepo $wIn -ReportPath $rIn -ExpectedJobId $job -Apply -SkipTelegram
    $finIn = Invoke-FixGit -Repo $wIn -GitArgs @('rev-parse', 'HEAD')
    $parentIn = Invoke-FixGit -Repo $wIn -GitArgs @('rev-parse', 'HEAD^')
    $originIn = Invoke-FixGit -Repo $wIn -GitArgs @('rev-parse', 'origin/main')
    $inboxOk = ($heldIn -eq $hIn) `
        -and ($runIn.Output -match 'FINALIZER_RESULT=FINALIZED') `
        -and ($runIn.Output -match 'FINALIZER_ORIGIN_DRIFT_BENIGN') `
        -and ($parentIn.Trim().ToLowerInvariant() -eq $probeIn.Trim().ToLowerInvariant()) `
        -and ($originIn.Trim().ToLowerInvariant() -eq $finIn.Trim().ToLowerInvariant())
    if ($inboxOk) { Write-Val 'VAL_083_ORIGIN_INBOX_FINALIZES=PASS' }
    else {
        $snipIn = ($runIn.Output -replace '\s+', ' ')
        if ($snipIn.Length -gt 240) { $snipIn = $snipIn.Substring(0, 240) }
        Write-Val ("VAL_083_ORIGIN_INBOX_FINALIZES=FAIL held={0} parent={1} probe={2} head={3} origin={4} out={5}" -f `
                $heldIn, $parentIn, $probeIn, $finIn, $originIn, $snipIn)
        $fail++
    }

    # DISPATCH-083 (c): origin still at the READY base. Finalizes as before.
    $fxSame = Initialize-ApplyFixture -Root (Join-Path $applyRoot 'origin-same')
    $wSame = $fxSame.Work
    $hSame = $fxSame.Head
    $rSame = Join-Path $wSame 'docs\reports\fixture-finalizer.md'
    Set-Content -LiteralPath (Join-Path $wSame 'scripts\finalizer-cand.txt') -Value "same cand`n" -Encoding UTF8
    New-ReadyReport -Path $rSame -JobId $job -RepoIdentity $repoId -Workspace $wSame -Branch 'main' `
        -AllowPaths @('docs/reports/fixture-finalizer.md', 'scripts/finalizer-cand.txt') `
        -CommitMessage 'Finalize origin unchanged.' -BaseSha $hSame
    $runSame = Invoke-FinalizerCli -MainRepo $main -FixtureRepo $wSame -ReportPath $rSame -ExpectedJobId $job -Apply -SkipTelegram
    $parentSame = Invoke-FixGit -Repo $wSame -GitArgs @('rev-parse', 'HEAD^')
    if ($runSame.Output -match 'FINALIZER_RESULT=FINALIZED' `
            -and $runSame.Output -notmatch 'FINALIZER_ORIGIN_DRIFT_BENIGN' `
            -and ($parentSame.Trim().ToLowerInvariant() -eq $hSame.Trim().ToLowerInvariant())) {
        Write-Val 'VAL_083_ORIGIN_NOT_ADVANCED=PASS'
    }
    else {
        Write-Val 'VAL_083_ORIGIN_NOT_ADVANCED=FAIL'
        $fail++
    }

    # commit success + simulated push failure -> retry same commit
    $fx4 = Initialize-ApplyFixture -Root (Join-Path $applyRoot 'pushfail')
    $w4 = $fx4.Work; $h4 = $fx4.Head
    $r4 = Join-Path $w4 'docs\reports\fixture-finalizer.md'
    $s4 = Join-Path $w4 'scripts\finalizer-cand.txt'
    Set-Content -LiteralPath $s4 -Value "pushfail cand`n" -Encoding UTF8
    New-ReadyReport -Path $r4 -JobId $job -RepoIdentity $repoId -Workspace $w4 -Branch 'main' `
        -AllowPaths @('docs/reports/fixture-finalizer.md', 'scripts/finalizer-cand.txt') `
        -CommitMessage 'Finalize JOB-PIPELINE-FINALIZER-APPLY-POC-001.' -BaseSha $h4
    # Break push by renaming remote URL to invalid, after we'll restore — instead: deny push by making bare non-writable briefly
    # Simulate: run Apply with origin pointing to missing path for push, after manual commit state injection is hard.
    # Approach: first Apply against good remote; then reset remote to old tip and mark state COMMITTED_LOCAL to test push retry.
    $run = Invoke-FinalizerCli -MainRepo $main -FixtureRepo $w4 -ReportPath $r4 -ExpectedJobId $job -Apply -SkipTelegram
    $fail += Assert-Result -Name 'PUSHFAIL_SETUP_APPLY' -Run $run -ExpectResult 'FINALIZED'
    $c4 = Invoke-FixGit -Repo $w4 -GitArgs @('rev-parse', 'HEAD')
    # Rewind bare to base and set local state to COMMITTED_LOCAL with created commit still at HEAD
    $null = Invoke-FixGit -Repo $fx4.Bare -GitArgs @('update-ref', 'refs/heads/main', $h4)
    $null = Invoke-FixGit -Repo $w4 -GitArgs @('fetch', 'origin', 'main')
    $stPath = Get-FinalizerStatePath -Repo $w4
    $st = Read-FinalizerState -Path $stPath
    $st['status'] = 'COMMITTED_LOCAL'
    $st['push_ok'] = $false
    $st['verify_ok'] = $false
    $st['created_commit_sha'] = $c4
    $st['base_sha'] = $h4
    Save-FinalizerState -Path $stPath -State $st
    # Working tree clean at finalize commit; candidates fingerprint must still match files at HEAD
    $run = Invoke-FinalizerCli -MainRepo $main -FixtureRepo $w4 -ReportPath $r4 -ExpectedJobId $job -Apply -SkipTelegram
    if ($run.Output -match 'FINALIZER_RESULT=(FINALIZED|ALREADY_FINALIZED)') {
        Write-Val 'VAL_PUSH_RETRY=PASS'
    }
    else {
        Write-Val 'VAL_PUSH_RETRY=FAIL'
        Write-Val ("DETAIL_OUT={0}" -f (($run.Output -replace "`r?`n", ' | ').Substring(0, [Math]::Min(500, $run.Output.Length))))
        $fail++
    }
    $remote4 = Invoke-FixGit -Repo $w4 -GitArgs @('rev-parse', 'origin/main')
    if ($remote4 -ne $c4) { Write-Val 'VAL_PUSH_RETRY_REMOTE=FAIL'; $fail++ } else { Write-Val 'VAL_PUSH_RETRY_REMOTE=PASS' }

    # Telegram fail after finalize -> second Apply no new commit
    $fx5 = Initialize-ApplyFixture -Root (Join-Path $applyRoot 'tgfail')
    $w5 = $fx5.Work; $h5 = $fx5.Head
    $r5 = Join-Path $w5 'docs\reports\fixture-finalizer.md'
    $s5 = Join-Path $w5 'scripts\finalizer-cand.txt'
    Set-Content -LiteralPath $s5 -Value "tg`n" -Encoding UTF8
    New-ReadyReport -Path $r5 -JobId $job -RepoIdentity $repoId -Workspace $w5 -Branch 'main' `
        -AllowPaths @('docs/reports/fixture-finalizer.md', 'scripts/finalizer-cand.txt') `
        -CommitMessage 'Finalize JOB-PIPELINE-FINALIZER-APPLY-POC-001.' -BaseSha $h5
    $run = Invoke-FinalizerCli -MainRepo $main -FixtureRepo $w5 -ReportPath $r5 -ExpectedJobId $job -Apply -InjectTelegramFail
    $fail += Assert-Result -Name 'TG_FAIL_STILL_FINALIZED' -Run $run -ExpectResult 'FINALIZED'
    $c5 = Invoke-FixGit -Repo $w5 -GitArgs @('rev-parse', 'HEAD')
    $run = Invoke-FinalizerCli -MainRepo $main -FixtureRepo $w5 -ReportPath $r5 -ExpectedJobId $job -Apply -InjectTelegramFail
    $fail += Assert-Result -Name 'TG_FAIL_SECOND_APPLY' -Run $run -ExpectResult 'ALREADY_FINALIZED'
    $c5b = Invoke-FixGit -Repo $w5 -GitArgs @('rev-parse', 'HEAD')
    if ($c5b -ne $c5) { Write-Val 'VAL_TG_FAIL_NO_REGIT=FAIL'; $fail++ } else { Write-Val 'VAL_TG_FAIL_NO_REGIT=PASS' }

    # lock contention
    $lockPath = Get-FinalizerLockPath -Repo $w5
    $lockFs = Enter-FinalizerLock -LockPath $lockPath -TimeoutMs 1000
    try {
        $run = Invoke-FinalizerCli -MainRepo $main -FixtureRepo $w5 -ReportPath $r5 -ExpectedJobId $job -Apply -SkipTelegram
        $fail += Assert-Result -Name 'LOCK_BUSY' -Run $run -ExpectResult 'BLOCKED_NEEDS_ALPHA' -ExpectReason 'LOCK_BUSY'
    }
    finally { Exit-FinalizerLock $lockFs }

    # force path absent: ensure script text has no --force push
    $applySrc = Get-Content -LiteralPath (Join-Path $main 'scripts\Invoke-PipelineFinalizer.ps1') -Raw
    if ($applySrc -match 'push.*--force|--force-with-lease') {
        Write-Val 'VAL_NO_FORCE_PUSH=FAIL'; $fail++
    }
    else { Write-Val 'VAL_NO_FORCE_PUSH=PASS' }

    # --- DISPATCH-008 finalizer binding mismatch ---
    $vfCfgDir = Join-Path $fixtureRoot 'bind-cfg'
    New-Item -ItemType Directory -Force -Path $vfCfgDir | Out-Null
    $vfCfg = Join-Path $vfCfgDir 'repo-binding.json'
    $utf8nb = New-Object System.Text.UTF8Encoding $false
    [System.IO.File]::WriteAllText($vfCfg, ((@{ repo = 'example/VirtualFactory58'; bound_at_utc = '2026-11-12T00:00:00Z'; bound_by = 'fixture' } | ConvertTo-Json -Compress) + "`n"), $utf8nb)
    $env:PIPELINE_REPO_BINDING_PATH = $vfCfg
    Clear-PipelineRepoBindingCache
    $rbFin = Resolve-PipelineFinalizerExpectedRepo -RepoRoot $main
    $readyMis = @(
        '# READY'
        ''
        '## READY_FOR_FINALIZE'
        ''
        '```yaml'
        'schema_version: 1'
        'status: READY_FOR_FINALIZE'
        ('job_id: {0}' -f $job)
        'repo: example/kit-repo'
        ('workspace_root: "{0}"' -f (($ws -replace '\\', '/')))
        'expected_branch: main'
        'commit_message: "x"'
        'expected_base_sha: deadbeef'
        'allow_paths:'
        '  - docs/reports/fixture-finalizer.md'
        '```'
    ) -join "`n"
    $parsedFin = Parse-ReadyForFinalizeReport -ReportText $readyMis -ExpectedJobId $job -ExpectedWorkspace $ws `
        -ExpectedRepo ([string]$rbFin.Repo)
    Remove-Item Env:PIPELINE_REPO_BINDING_PATH -ErrorAction SilentlyContinue
    Clear-PipelineRepoBindingCache
    if ($rbFin.Ok -and $rbFin.Repo -eq 'example/VirtualFactory58' `
            -and -not $parsedFin.Ok -and $parsedFin.Reason -eq 'REPO_MISMATCH') {
        Write-Val 'VAL_BIND_MISMATCH_FINALIZER=PASS'
    }
    else {
        Write-Val ("VAL_BIND_MISMATCH_FINALIZER=FAIL rb={0}/{1} parsed={2}/{3}" -f `
                $rbFin.Ok, $rbFin.Repo, $parsedFin.Ok, $parsedFin.Reason)
        $fail++
    }

    # --- DISPATCH-012 Get-FinalizerRepoIdentity URL parse (TrimEnd char-set bug) ---
    $idParseRoot = Join-Path $fixtureRoot 'identity-parse'
    New-Item -ItemType Directory -Force -Path $idParseRoot | Out-Null
    function New-IdentityParseRepo([string]$DirName, [string]$RemoteUrl) {
        $d = Join-Path $idParseRoot $DirName
        New-Item -ItemType Directory -Force -Path $d | Out-Null
        $prev = $ErrorActionPreference
        $ErrorActionPreference = 'Continue'
        $null = & git -C $d init 2>&1
        $null = & git -C $d config user.email 'id@parse.invalid' 2>&1
        $null = & git -C $d config user.name 'idparse' 2>&1
        Set-Content -LiteralPath (Join-Path $d 'README.md') -Value "id`n" -Encoding UTF8
        $null = & git -C $d add -- README.md 2>&1
        $null = & git -C $d commit -m 'id' 2>&1
        $null = & git -C $d remote add origin $RemoteUrl 2>&1
        $ErrorActionPreference = $prev
        return $d
    }
    $idCases = @(
        @{ Name = 'HTTPS_GIT'; Url = 'https://github.com/example/served-repo.git'; Expect = 'example/served-repo' }
        @{ Name = 'HTTPS_NOGIT'; Url = 'https://github.com/example/served-repo'; Expect = 'example/served-repo' }
        @{ Name = 'SSH_GIT'; Url = 'git@github.com:example/served-repo.git'; Expect = 'example/served-repo' }
        @{ Name = 'ENDS_G_GIT'; Url = 'https://github.com/synthowner/RepoEndingG.git'; Expect = 'synthowner/RepoEndingG' }
        @{ Name = 'ENDS_G_NOGIT'; Url = 'https://github.com/synthowner/RepoEndingG'; Expect = 'synthowner/RepoEndingG' }
        @{ Name = 'ENDS_I_GIT'; Url = 'https://github.com/synthowner/RepoEndingI.git'; Expect = 'synthowner/RepoEndingI' }
        @{ Name = 'ENDS_I_NOGIT'; Url = 'https://github.com/synthowner/RepoEndingI'; Expect = 'synthowner/RepoEndingI' }
        @{ Name = 'REGRESSION_PIPELINE'; Url = 'https://github.com/example/kit-repo.git'; Expect = 'example/kit-repo' }
    )
    foreach ($c in $idCases) {
        $repoDir = New-IdentityParseRepo -DirName $c.Name -RemoteUrl $c.Url
        $got = Get-FinalizerRepoIdentity -RepoRoot $repoDir
        if ([bool]$got.Ok -and [string]$got.Identity -eq [string]$c.Expect) {
            Write-Val ("VAL_IDENT_PARSE_{0}=PASS" -f $c.Name)
        }
        else {
            Write-Val ("VAL_IDENT_PARSE_{0}=FAIL ok={1} id={2} expect={3}" -f $c.Name, $got.Ok, $got.Identity, $c.Expect)
            $fail++
        }
    }

    # --- DISPATCH-026 installation-only base drift ---
    function Add-FixtureCommit {
        param([string]$Work, [string[]]$RelPaths, [hashtable]$Contents, [string]$Message)
        foreach ($rel in $RelPaths) {
            $full = Join-Path $Work ($rel -replace '/', '\')
            $dir = Split-Path -Parent $full
            if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
            $body = if ($Contents.ContainsKey($rel)) { [string]$Contents[$rel] } else { ("x`n") }
            Set-Content -LiteralPath $full -Value $body -Encoding UTF8
        }
        $null = Invoke-FixGit -Repo $Work -GitArgs (@(
                '-c', 'user.name=FinalizerFixture', '-c', 'user.email=finalizer-fixture@example.invalid',
                'add', '--') + $RelPaths)
        $null = Invoke-FixGit -Repo $Work -GitArgs @(
            '-c', 'user.name=FinalizerFixture', '-c', 'user.email=finalizer-fixture@example.invalid',
            'commit', '-m', $Message)
        return (Invoke-FixGit -Repo $Work -GitArgs @('rev-parse', 'HEAD'))
    }

    $driftJob = 'JOB-PIPELINE-FINALIZER-BASE-DRIFT-001'
    $driftRoot = Join-Path $fixtureRoot 'base-drift'
    $driftOkFx = Initialize-ApplyFixture -Root (Join-Path $driftRoot 'install-ok')
    $driftOkBase = [string]$driftOkFx.Head
    $null = Add-FixtureCommit -Work $driftOkFx.Work `
        -RelPaths @('scripts/install-only.txt', 'PIPELINE_INSTALLATION.md') `
        -Contents @{
            'scripts/install-only.txt'   = "install`n"
            'PIPELINE_INSTALLATION.md'   = "# install`n"
        } -Message 'install surface only'
    $null = Invoke-FixGit -Repo $driftOkFx.Work -GitArgs @('push', 'origin', 'main')
    $driftOkTip = Invoke-FixGit -Repo $driftOkFx.Work -GitArgs @('rev-parse', 'HEAD')
    Set-Content -LiteralPath (Join-Path $driftOkFx.Work 'scripts\finalizer-cand.txt') -Value "cand`n" -Encoding UTF8
    $driftOkReport = Join-Path $driftOkFx.Work 'docs\reports\fixture-finalizer.md'
    New-ReadyReport -Path $driftOkReport -JobId $driftJob -RepoIdentity $repoId `
        -Workspace $driftOkFx.Work -Branch 'main' `
        -AllowPaths @('docs/reports/fixture-finalizer.md', 'scripts/finalizer-cand.txt') `
        -CommitMessage 'Finalize base-drift install-ok.' -BaseSha $driftOkBase
    $runDriftOk = Invoke-FinalizerCli -MainRepo $main -FixtureRepo $driftOkFx.Work `
        -ReportPath $driftOkReport -ExpectedJobId $driftJob -DryRun -SkipTelegram
    if ($runDriftOk.Output -match 'FINALIZER_RESULT=DRY_RUN_READY' `
            -and $runDriftOk.Output -match 'FINALIZER_BASE_DRIFT_INSTALL_ONLY' `
            -and $runDriftOk.Output -match ('from=' + $driftOkBase.ToLowerInvariant()) `
            -and $runDriftOk.Output -match ('to=' + $driftOkTip.ToLowerInvariant())) {
        Write-Val 'VAL_FINALIZER_BASE_INSTALL_DRIFT_OK=PASS'
    }
    else {
        $snip = ($runDriftOk.Output -replace '\s+', ' ')
        if ($snip.Length -gt 240) { $snip = $snip.Substring(0, 240) }
        Write-Val ("VAL_FINALIZER_BASE_INSTALL_DRIFT_OK=FAIL out={0}" -f $snip)
        $fail++
    }
    # DISPATCH-083 (d): local HEAD already differs from the READY base. Apply still accepts install-only drift.
    $runDriftApply = Invoke-FinalizerCli -MainRepo $main -FixtureRepo $driftOkFx.Work `
        -ReportPath $driftOkReport -ExpectedJobId $driftJob -Apply -SkipTelegram
    $driftApplyHead = Invoke-FixGit -Repo $driftOkFx.Work -GitArgs @('rev-parse', 'HEAD')
    $driftApplyParent = Invoke-FixGit -Repo $driftOkFx.Work -GitArgs @('rev-parse', 'HEAD^')
    if ($runDriftApply.Output -match 'FINALIZER_RESULT=FINALIZED' `
            -and $runDriftApply.Output -match 'FINALIZER_BASE_DRIFT_INSTALL_ONLY' `
            -and ($driftApplyParent.Trim().ToLowerInvariant() -eq $driftOkTip.Trim().ToLowerInvariant()) `
            -and ($driftApplyHead.Trim().ToLowerInvariant() -ne $driftOkBase.Trim().ToLowerInvariant())) {
        Write-Val 'VAL_083_LOCAL_DRIFT_UNCHANGED=PASS'
    }
    else {
        $snipApply = ($runDriftApply.Output -replace '\s+', ' ')
        if ($snipApply.Length -gt 240) { $snipApply = $snipApply.Substring(0, 240) }
        Write-Val ("VAL_083_LOCAL_DRIFT_UNCHANGED=FAIL parent={0} tip={1} out={2}" -f $driftApplyParent, $driftOkTip, $snipApply)
        $fail++
    }

    $driftForeignFx = Initialize-ApplyFixture -Root (Join-Path $driftRoot 'foreign')
    $driftForeignBase = [string]$driftForeignFx.Head
    $null = Add-FixtureCommit -Work $driftForeignFx.Work `
        -RelPaths @('Content/CollaborativeViewer/Maps/LoginLevel.umap') `
        -Contents @{ 'Content/CollaborativeViewer/Maps/LoginLevel.umap' = "umap`n" } `
        -Message 'foreign deliverable path'
    $null = Invoke-FixGit -Repo $driftForeignFx.Work -GitArgs @('push', 'origin', 'main')
    Set-Content -LiteralPath (Join-Path $driftForeignFx.Work 'scripts\finalizer-cand.txt') -Value "cand`n" -Encoding UTF8
    $driftForeignReport = Join-Path $driftForeignFx.Work 'docs\reports\fixture-finalizer.md'
    New-ReadyReport -Path $driftForeignReport -JobId $driftJob -RepoIdentity $repoId `
        -Workspace $driftForeignFx.Work -Branch 'main' `
        -AllowPaths @('docs/reports/fixture-finalizer.md', 'scripts/finalizer-cand.txt') `
        -CommitMessage 'Finalize base-drift foreign.' -BaseSha $driftForeignBase
    $runDriftForeign = Invoke-FinalizerCli -MainRepo $main -FixtureRepo $driftForeignFx.Work `
        -ReportPath $driftForeignReport -ExpectedJobId $driftJob -DryRun -SkipTelegram
    $fail += Assert-Result -Name 'FINALIZER_BASE_FOREIGN_DRIFT' -Run $runDriftForeign `
        -ExpectResult 'BLOCKED_NEEDS_ALPHA' -ExpectReason 'BASE_SHA_MISMATCH'

    $driftNonFx = Initialize-ApplyFixture -Root (Join-Path $driftRoot 'nonancestor')
    Set-Content -LiteralPath (Join-Path $driftNonFx.Work 'scripts\finalizer-cand.txt') -Value "cand`n" -Encoding UTF8
    $driftNonReport = Join-Path $driftNonFx.Work 'docs\reports\fixture-finalizer.md'
    $fakeBase = 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa'
    New-ReadyReport -Path $driftNonReport -JobId $driftJob -RepoIdentity $repoId `
        -Workspace $driftNonFx.Work -Branch 'main' `
        -AllowPaths @('docs/reports/fixture-finalizer.md', 'scripts/finalizer-cand.txt') `
        -CommitMessage 'Finalize base-drift nonancestor.' -BaseSha $fakeBase
    $runDriftNon = Invoke-FinalizerCli -MainRepo $main -FixtureRepo $driftNonFx.Work `
        -ReportPath $driftNonReport -ExpectedJobId $driftJob -DryRun -SkipTelegram
    $fail += Assert-Result -Name 'FINALIZER_BASE_NONANCESTOR' -Run $runDriftNon `
        -ExpectResult 'BLOCKED_NEEDS_ALPHA' -ExpectReason 'BASE_SHA_MISMATCH'

    $driftSameFx = Initialize-ApplyFixture -Root (Join-Path $driftRoot 'nodrift')
    Set-Content -LiteralPath (Join-Path $driftSameFx.Work 'scripts\finalizer-cand.txt') -Value "cand`n" -Encoding UTF8
    $driftSameReport = Join-Path $driftSameFx.Work 'docs\reports\fixture-finalizer.md'
    New-ReadyReport -Path $driftSameReport -JobId $driftJob -RepoIdentity $repoId `
        -Workspace $driftSameFx.Work -Branch 'main' `
        -AllowPaths @('docs/reports/fixture-finalizer.md', 'scripts/finalizer-cand.txt') `
        -CommitMessage 'Finalize base-drift no-drift.' -BaseSha ([string]$driftSameFx.Head)
    $runDriftSame = Invoke-FinalizerCli -MainRepo $main -FixtureRepo $driftSameFx.Work `
        -ReportPath $driftSameReport -ExpectedJobId $driftJob -DryRun -SkipTelegram
    if ($runDriftSame.Output -match 'FINALIZER_RESULT=DRY_RUN_READY' `
            -and $runDriftSame.Output -notmatch 'FINALIZER_BASE_DRIFT_INSTALL_ONLY') {
        Write-Val 'VAL_FINALIZER_BASE_NO_DRIFT_UNCHANGED=PASS'
    }
    else {
        $snip = ($runDriftSame.Output -replace '\s+', ' ')
        if ($snip.Length -gt 240) { $snip = $snip.Substring(0, 240) }
        Write-Val ("VAL_FINALIZER_BASE_NO_DRIFT_UNCHANGED=FAIL out={0}" -f $snip)
        $fail++
    }

    # --- DISPATCH-025 finalizer entry binding init (Parse ExpectedRepo + identity) ---
    function New-EntryBindFixture {
        param([string]$Root, [string]$OriginUrl, [string]$BoundRepo = '')
        if (Test-Path -LiteralPath $Root) { Remove-Item -LiteralPath $Root -Recurse -Force }
        New-Item -ItemType Directory -Force -Path $Root | Out-Null
        $prev = $ErrorActionPreference
        $ErrorActionPreference = 'Continue'
        $null = & git -C $Root init 2>&1
        $null = & git -C $Root checkout -b main 2>&1
        Set-Content -LiteralPath (Join-Path $Root 'README.md') -Value "entry-bind`n" -Encoding UTF8
        $null = & git -C $Root add -- README.md 2>&1
        $null = & git -C $Root -c user.email='entry@bind.invalid' -c user.name='entrybind' commit -m 'entry' 2>&1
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

    $entryJob = 'JOB-FINALIZER-ENTRY-BIND-001'
    $entryMatch = New-EntryBindFixture -Root (Join-Path $fixtureRoot 'entry-bind-match') `
        -OriginUrl 'https://github.com/example/served-repo.git' `
        -BoundRepo 'example/served-repo'
    New-Item -ItemType Directory -Force -Path (Join-Path $entryMatch 'docs\reports') | Out-Null
    New-Item -ItemType Directory -Force -Path (Join-Path $entryMatch 'jobs\inbox') | Out-Null
    $entryRp = Join-Path $entryMatch 'docs\reports\entry-bind.md'
    New-ReadyReport -Path $entryRp -JobId $entryJob -RepoIdentity 'example/served-repo' `
        -Workspace $entryMatch -Branch 'main' -AllowPaths @('docs/reports/entry-bind.md') `
        -CommitMessage 'entry bind match' -BaseSha 'deadbeefdeadbeefdeadbeefdeadbeefdeadbeef'
    $runEntryMatch = Invoke-FinalizerCli -MainRepo $main -FixtureRepo $entryMatch -ReportPath $entryRp `
        -ExpectedJobId $entryJob -DryRun -SkipTelegram
    if ($runEntryMatch.Output -match 'REASON=REPO_MISMATCH') {
        Write-Val 'VAL_FINALIZER_ENTRY_BIND_MATCH=FAIL still_repo_mismatch'
        $fail++
    }
    elseif ($runEntryMatch.Output -match 'READY_BLOCK=OK' `
            -and $runEntryMatch.Output -match 'REPO_BINDING repo=example/served-repo') {
        Write-Val 'VAL_FINALIZER_ENTRY_BIND_MATCH=PASS'
    }
    else {
        $snip = ($runEntryMatch.Output -replace '\s+', ' ')
        if ($snip.Length -gt 220) { $snip = $snip.Substring(0, 220) }
        Write-Val ("VAL_FINALIZER_ENTRY_BIND_MATCH=FAIL out={0}" -f $snip)
        $fail++
    }

    $entryMis = New-EntryBindFixture -Root (Join-Path $fixtureRoot 'entry-bind-mismatch') `
        -OriginUrl 'https://github.com/example/served-repo.git' `
        -BoundRepo 'example/served-repo'
    New-Item -ItemType Directory -Force -Path (Join-Path $entryMis 'docs\reports') | Out-Null
    $entryRpMis = Join-Path $entryMis 'docs\reports\entry-bind.md'
    New-ReadyReport -Path $entryRpMis -JobId $entryJob -RepoIdentity 'example/SomeThirdRepo' `
        -Workspace $entryMis -Branch 'main' -AllowPaths @('docs/reports/entry-bind.md') `
        -CommitMessage 'entry bind mismatch' -BaseSha 'deadbeefdeadbeefdeadbeefdeadbeefdeadbeef'
    $runEntryMis = Invoke-FinalizerCli -MainRepo $main -FixtureRepo $entryMis -ReportPath $entryRpMis `
        -ExpectedJobId $entryJob -DryRun -SkipTelegram
    if ($runEntryMis.Output -match 'REASON=REPO_MISMATCH') {
        Write-Val 'VAL_FINALIZER_ENTRY_BIND_MISMATCH_STILL=PASS'
    }
    else {
        $snip = ($runEntryMis.Output -replace '\s+', ' ')
        if ($snip.Length -gt 220) { $snip = $snip.Substring(0, 220) }
        Write-Val ("VAL_FINALIZER_ENTRY_BIND_MISMATCH_STILL=FAIL out={0}" -f $snip)
        $fail++
    }

    $entryDefOk = New-EntryBindFixture -Root (Join-Path $fixtureRoot 'entry-bind-def-ok') `
        -OriginUrl 'https://github.com/example/kit-repo.git'
    New-Item -ItemType Directory -Force -Path (Join-Path $entryDefOk 'docs\reports') | Out-Null
    $entryRpDefOk = Join-Path $entryDefOk 'docs\reports\entry-bind.md'
    New-ReadyReport -Path $entryRpDefOk -JobId $entryJob -RepoIdentity 'example/kit-repo' `
        -Workspace $entryDefOk -Branch 'main' -AllowPaths @('docs/reports/entry-bind.md') `
        -CommitMessage 'entry bind default ok' -BaseSha 'deadbeefdeadbeefdeadbeefdeadbeefdeadbeef'
    $runEntryDefOk = Invoke-FinalizerCli -MainRepo $main -FixtureRepo $entryDefOk -ReportPath $entryRpDefOk `
        -ExpectedJobId $entryJob -DryRun -SkipTelegram

    $entryDefMis = New-EntryBindFixture -Root (Join-Path $fixtureRoot 'entry-bind-def-mis') `
        -OriginUrl 'https://github.com/example/served-repo.git'
    New-Item -ItemType Directory -Force -Path (Join-Path $entryDefMis 'docs\reports') | Out-Null
    $entryRpDefMis = Join-Path $entryDefMis 'docs\reports\entry-bind.md'
    New-ReadyReport -Path $entryRpDefMis -JobId $entryJob -RepoIdentity 'example/served-repo' `
        -Workspace $entryDefMis -Branch 'main' -AllowPaths @('docs/reports/entry-bind.md') `
        -CommitMessage 'entry bind default mis' -BaseSha 'deadbeefdeadbeefdeadbeefdeadbeefdeadbeef'
    $runEntryDefMis = Invoke-FinalizerCli -MainRepo $main -FixtureRepo $entryDefMis -ReportPath $entryRpDefMis `
        -ExpectedJobId $entryJob -DryRun -SkipTelegram
    if ($runEntryDefOk.Output -match 'READY_BLOCK=OK' `
            -and $runEntryDefMis.Output -match 'REASON=REPO_MISMATCH') {
        Write-Val 'VAL_FINALIZER_ENTRY_BIND_DEFAULT_UNCHANGED=PASS'
    }
    else {
        $okSnip = ($runEntryDefOk.Output -replace '\s+', ' ')
        $misSnip = ($runEntryDefMis.Output -replace '\s+', ' ')
        if ($okSnip.Length -gt 120) { $okSnip = $okSnip.Substring(0, 120) }
        if ($misSnip.Length -gt 120) { $misSnip = $misSnip.Substring(0, 120) }
        Write-Val ("VAL_FINALIZER_ENTRY_BIND_DEFAULT_UNCHANGED=FAIL ok={0} mis={1}" -f $okSnip, $misSnip)
        $fail++
    }
    if (Get-Command Clear-PipelineRepoBindingCache -ErrorAction SilentlyContinue) {
        Clear-PipelineRepoBindingCache
    }

    if ($fail -eq 0) {
        Write-Val 'FINALIZER_LOCAL_VALIDATION=PASS'
        exit 0
    }
    Write-Val ("FINALIZER_LOCAL_VALIDATION=FAIL count={0}" -f $fail)
    exit 1
}
catch {
    Write-Val 'FINALIZER_LOCAL_VALIDATION=FAIL'
    Write-Val ("REASON=SCRIPT_ERROR DETAIL={0}" -f $_.Exception.Message)
    exit 1
}
finally {
    Remove-Item Env:PIPELINE_REPO_BINDING_PATH -ErrorAction SilentlyContinue
    foreach ($p in @($fixtureRoot, $applyRoot)) {
        if (-not [string]::IsNullOrWhiteSpace($p) -and (Test-Path -LiteralPath $p)) {
            try { Remove-Item -LiteralPath $p -Recurse -Force -ErrorAction SilentlyContinue } catch { }
        }
    }
}
