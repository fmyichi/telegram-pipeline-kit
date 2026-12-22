<#
.SYNOPSIS
  Isolated LocalValidation for Ready Finalizer Runner PoC.
#>
[CmdletBinding()]
param([string]$RepoRoot = '')

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$here = Split-Path -Parent $PSCommandPath
. (Join-Path $here 'ApprovalGateCommon.ps1')
. (Join-Path $here 'PipelineFinalizerCommon.ps1')
. (Join-Path $here 'ReadyFinalizerRunnerCommon.ps1')
. (Join-Path $here 'PublicationDecisionCommon.ps1')
. (Join-Path $here 'JobIntakeCommon.ps1')

function Write-Val([string]$m) { Write-Host $m }

function Get-MainRepo([string]$Hint) {
    if (-not [string]::IsNullOrWhiteSpace($Hint)) {
        return (Get-FinalizerNormalizedPath (Resolve-Path -LiteralPath $Hint).Path)
    }
    return (Get-FinalizerNormalizedPath (Resolve-Path -LiteralPath (Join-Path $here '..')).Path)
}

function Invoke-FixGit([string]$Repo, [string[]]$GitArgs) {
    $r = Invoke-FinalizerGit -RepoRoot $Repo -GitArgs $GitArgs
    if ($r.ExitCode -ne 0) {
        throw ("FIXTURE_GIT_FAIL exit={0} args={1} out={2}" -f $r.ExitCode, ($GitArgs -join ' '), $r.Text)
    }
    return $r.Text
}

function Initialize-RunnerFixture([string]$Root) {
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
    New-Item -ItemType Directory -Force -Path (Join-Path $work 'jobs\inbox') | Out-Null
    $null = Invoke-FixGit -Repo $work -GitArgs @('init')
    try { $null = Invoke-FixGit -Repo $work -GitArgs @('switch', '-c', 'main') }
    catch { $null = Invoke-FixGit -Repo $work -GitArgs @('checkout', '-b', 'main') }
    $githubUrl = 'https://github.com/example/kit-repo.git'
    $null = Invoke-FixGit -Repo $work -GitArgs @('remote', 'add', 'origin', $githubUrl)
    $bareUrl = 'file:///' + (($bare -replace '\\', '/').TrimStart('/'))
    $null = Invoke-FixGit -Repo $work -GitArgs @('config', ("url.{0}.insteadOf" -f $bareUrl), $githubUrl)
    Set-Content -LiteralPath (Join-Path $work 'README.md') -Value "# fixture`n" -Encoding UTF8
    Set-Content -LiteralPath (Join-Path $work '.gitignore') -Value ".pipeline-local/`n" -Encoding UTF8
    # Minimal Finalizer scripts: copy from main repo so Runner can invoke real Finalizer.
    return [pscustomobject]@{ Work = $work; Bare = $bare; Root = $Root }
}

function Copy-FinalizerScripts([string]$MainRepo, [string]$Work) {
    $names = @(
        'RepoBindingCommon.ps1',
        'ApprovalGateCommon.ps1',
        'PipelineFinalizerCommon.ps1',
        'ReadyFinalizerRunnerCommon.ps1',
        'PublicationDecisionCommon.ps1',
        'Invoke-PipelineFinalizer.ps1',
        'Invoke-ReadyFinalizerRunner.ps1'
    )
    foreach ($n in $names) {
        Copy-Item -LiteralPath (Join-Path $MainRepo ("scripts\" + $n)) `
            -Destination (Join-Path $Work ("scripts\" + $n)) -Force
    }
}

function New-BindIdentityFixture {
    param(
        [string]$Root,
        [string]$OriginUrl,
        [string]$BoundRepo = ''
    )
    if (Test-Path -LiteralPath $Root) { Remove-Item -LiteralPath $Root -Recurse -Force }
    New-Item -ItemType Directory -Force -Path $Root | Out-Null
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    $null = & git -C $Root init 2>&1
    $null = & git -C $Root checkout -b main 2>&1
    Set-Content -LiteralPath (Join-Path $Root 'README.md') -Value "bind-id`n" -Encoding UTF8
    $null = & git -C $Root add -- README.md 2>&1
    $null = & git -C $Root -c user.email='bind@id.invalid' -c user.name='bindid' commit -m 'bind' 2>&1
    $null = & git -C $Root remote add origin $OriginUrl 2>&1
    $ErrorActionPreference = $prev
    if (-not [string]::IsNullOrWhiteSpace($BoundRepo)) {
        $pl = Join-Path $Root '.pipeline-local'
        New-Item -ItemType Directory -Force -Path $pl | Out-Null
        $utf8nb = New-Object System.Text.UTF8Encoding $false
        $json = ((@{
                    repo          = $BoundRepo
                    bound_at_utc  = '2026-11-16T00:00:00Z'
                    bound_by      = 'dispatch-023-fixture'
                } | ConvertTo-Json -Compress) + "`n")
        [System.IO.File]::WriteAllText((Join-Path $pl 'repo-binding.json'), $json, $utf8nb)
    }
    return $Root
}

function Write-JobFile([string]$Work, [string]$JobId, [string]$Type = 'implementation_poc') {
    $path = Join-Path $Work ("jobs\inbox\" + $JobId + '.md')
    $body = @(
        '---'
        ("job_id: {0}" -f $JobId)
        'created_at: 2026-10-05T00:00:00+09:00'
        'created_by: alpha'
        'target_agent: gamma'
        ("type: {0}" -f $Type)
        '---'
        ''
        '# Summary'
        ''
        'Fixture job for Ready Finalizer Runner validation.'
        ''
    ) -join "`n"
    $utf8 = New-Object System.Text.UTF8Encoding $true
    [System.IO.File]::WriteAllText($path, $body, $utf8)
    return (Get-Sha256HexFromText -Text $body)
}

function Write-ReadyReport {
    param(
        [string]$Path,
        [string]$JobId,
        [string]$Workspace,
        [string[]]$AllowPaths,
        [string]$BaseSha,
        [string]$CommitMessage = 'Finalize fixture.',
        [string]$Branch = 'main',
        [string]$RepoIdentity = 'example/kit-repo',
        [switch]$Duplicate,
        [switch]$Omit
    )
    $dir = Split-Path -Parent $Path
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
    $utf8 = New-Object System.Text.UTF8Encoding $true
    if ($Omit) {
        [System.IO.File]::WriteAllText($Path, "# No ready`n", $utf8)
        return
    }
    $ws = ($Workspace -replace '\\', '/')
    $lines = New-Object System.Collections.Generic.List[string]
    [void]$lines.Add('schema_version: 1')
    [void]$lines.Add('status: READY_FOR_FINALIZE')
    [void]$lines.Add(('job_id: {0}' -f $JobId))
    [void]$lines.Add(('repo: {0}' -f $RepoIdentity))
    [void]$lines.Add(('workspace_root: "{0}"' -f $ws))
    [void]$lines.Add(('expected_branch: {0}' -f $Branch))
    [void]$lines.Add(('commit_message: "{0}"' -f $CommitMessage))
    [void]$lines.Add(('expected_base_sha: {0}' -f $BaseSha))
    [void]$lines.Add('allow_paths:')
    foreach ($a in $AllowPaths) { [void]$lines.Add(('  - {0}' -f $a)) }
    $fence = '```yaml' + "`n" + ($lines -join "`n") + "`n" + '```'
    $doc = '# Fixture Report' + "`n`n" + '## READY_FOR_FINALIZE' + "`n`n" + $fence + "`n"
    if ($Duplicate) { $doc = $doc + "`n" + '## READY_FOR_FINALIZE' + "`n`n" + $fence + "`n" }
    [System.IO.File]::WriteAllText($Path, $doc, $utf8)
}

function Write-Approval([string]$Work, [string]$JobId, [string]$Sha, [string]$Status = 'APPROVED', [string]$Decision = 'approve', [bool]$Used = $true, [string]$Path = '') {
    $state = New-EmptyApprovalState
    if ([string]::IsNullOrWhiteSpace($Path)) { $Path = ('jobs/inbox/{0}.md' -f $JobId) }
    Set-ApprovalJob -State $state -JobId $JobId -Fields @{
        status          = $Status
        job_sha256      = $Sha.ToLowerInvariant()
        target_agent    = 'gamma'
        type            = 'implementation_poc'
        path            = $Path
        decision        = $Decision
        used            = $Used
        approval_source = 'telegram'
        approved_at     = (Get-Date).ToString('o')
    }
    Save-ApprovalState -Path (Get-ApprovalStatePath -Repo $Work) -State $state
}

function Get-FixtureReadyFingerprint([string]$Work, [string]$JobId, [string]$ReportPath) {
    $raw = Get-Content -LiteralPath $ReportPath -Raw -Encoding UTF8
    $p = Parse-ReadyForFinalizeReport -ReportText $raw -ExpectedJobId $JobId `
        -ExpectedWorkspace (Get-FinalizerNormalizedPath $Work) -RepoRootForBinding $Work
    if (-not $p.Ok) { throw ("FIXTURE_READY_PARSE_FAIL reason={0}" -f $p.Reason) }
    $ready = @{}
    foreach ($k in $p.Data.Keys) { $ready[$k] = $p.Data[$k] }
    return (Get-ReadyFingerprint -Ready $ready)
}

function Write-PublishDecision([string]$Work, [string]$JobId, [string]$ReportPath, [string]$Sha, [string]$Fingerprint = '') {
    if ([string]::IsNullOrWhiteSpace($Fingerprint)) {
        $Fingerprint = Get-FixtureReadyFingerprint -Work $Work -JobId $JobId -ReportPath $ReportPath
    }
    $null = Write-PublicationDecisionRecord -RepoRoot $Work -JobId $JobId -ReadyFingerprint $Fingerprint `
        -JobSha256 $Sha -ReportRel ''
}

function Write-ParkedIntake([string]$Work, [string]$JobId, [string]$Sha, [string]$ReportRel, [string]$ReportPath) {
    $fp = Get-FixtureReadyFingerprint -Work $Work -JobId $JobId -ReportPath $ReportPath
    Save-JobIntakeJobRecord -RepoRoot $Work -JobId $JobId -Rec @{
        job_id                          = $JobId
        content_sha256                  = $Sha.ToLowerInvariant()
        lifecycle                       = 'AWAITING_PUBLICATION_DECISION'
        post_approval_report_rel        = $ReportRel
        post_approval_ready_fingerprint = $fp
        post_approval_parked_at         = (Get-Date).ToString('o')
    }
    return $fp
}

function Invoke-OperatorTool([string]$MainRepo, [string]$Name, [string]$FixtureRepo, [string]$JobId) {
    $script = Join-Path $MainRepo ("scripts\" + $Name)
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    $out = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $script -RepoRoot $FixtureRepo -JobId $JobId 2>&1
    $code = $LASTEXITCODE
    $ErrorActionPreference = $prev
    return [pscustomobject]@{
        ExitCode = $code
        Output   = (($out | ForEach-Object { $_.ToString() }) -join "`n")
    }
}

function Write-ValDetail([string]$Name, [bool]$Ok, [string]$Detail) {
    if ($Ok) { Write-Val ("VAL_{0}=PASS" -f $Name); return 0 }
    $d = ($Detail -replace "`r?`n", ' | ')
    if ($d.Length -gt 600) { $d = $d.Substring(0, 600) }
    Write-Val ("VAL_{0}=FAIL detail={1}" -f $Name, $d)
    return 1
}

function Commit-Base([string]$Work) {
    $null = Invoke-FixGit -Repo $Work -GitArgs @(
        '-c', 'user.name=RunnerFixture', '-c', 'user.email=runner-fixture@example.invalid',
        'add', '--', 'README.md', '.gitignore', 'scripts', 'jobs'
    )
    $null = Invoke-FixGit -Repo $Work -GitArgs @(
        '-c', 'user.name=RunnerFixture', '-c', 'user.email=runner-fixture@example.invalid',
        'commit', '-m', 'fixture base'
    )
    $head = Invoke-FixGit -Repo $Work -GitArgs @('rev-parse', 'HEAD')
    $null = Invoke-FixGit -Repo $Work -GitArgs @('push', '-u', 'origin', 'main')
    return $head
}

function Invoke-RunnerCli {
    param(
        [string]$MainRepo,
        [string]$FixtureRepo,
        [string]$ReportPath = '',
        [string]$ExpectedJobId = '',
        [switch]$Discover,
        [switch]$SkipTelegram,
        [switch]$StopAfterDryRun
    )
    $script = Join-Path $MainRepo 'scripts\Invoke-ReadyFinalizerRunner.ps1'
    $argList = @(
        '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $script,
        '-RepoRoot', $FixtureRepo
    )
    if ($Discover) { $argList += '-DiscoverReports' }
    elseif (-not [string]::IsNullOrWhiteSpace($ReportPath)) {
        $argList += @('-ReportPath', $ReportPath)
        if (-not [string]::IsNullOrWhiteSpace($ExpectedJobId)) {
            $argList += @('-ExpectedJobId', $ExpectedJobId)
        }
    }
    elseif (-not [string]::IsNullOrWhiteSpace($ExpectedJobId)) {
        $argList += @('-ExpectedJobId', $ExpectedJobId)
    }
    if ($SkipTelegram) { $argList += '-SkipTelegram' }
    if ($StopAfterDryRun) { $argList += '-StopAfterDryRun' }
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

function Assert-Result([string]$Name, $Run, [string]$ExpectResult, [string]$ExpectReason = '') {
    $ok = $true
    if ($Run.Output -notmatch ("RUNNER_RESULT={0}" -f [regex]::Escape($ExpectResult))) { $ok = $false }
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

$fixtureRoot = $null
try {
    $main = Get-MainRepo -Hint $RepoRoot
    Write-Val 'READY_RUNNER_LOCAL_VALIDATION=START'
    $fail = 0
    $job = 'JOB-READY-FINALIZER-RUNNER-POC-001'
    $fixtureRoot = Join-Path $main ('.pipeline-local\fixtures\ready-runner-' + [guid]::NewGuid().ToString('N').Substring(0, 8))

    # --- unit: authorization helper ---
    $st = New-EmptyApprovalState
    Set-ApprovalJob -State $st -JobId $job -Fields @{
        status = 'APPROVED'; decision = 'approve'; used = $true
        job_sha256 = ('a' * 64)
    }
    $a1 = Test-JobTelegramAuthorization -ApprovalState $st -JobId $job -LiveJobSha256 ('a' * 64)
    if ($a1.Ok) { Write-Val 'VAL_AUTH_HELPER_OK=PASS' } else { Write-Val 'VAL_AUTH_HELPER_OK=FAIL'; $fail++ }
    $a2 = Test-JobTelegramAuthorization -ApprovalState $st -JobId $job -LiveJobSha256 ('b' * 64)
    if (-not $a2.Ok -and $a2.Reason -eq 'JOB_HASH_MISMATCH') { Write-Val 'VAL_AUTH_HASH_MISMATCH=PASS' }
    else { Write-Val 'VAL_AUTH_HASH_MISMATCH=FAIL'; $fail++ }
    $a3 = Test-JobTelegramAuthorization -ApprovalState $st -JobId 'JOB-OTHER' -LiveJobSha256 ('a' * 64)
    if (-not $a3.Ok -and $a3.Reason -eq 'JOB_NOT_IN_APPROVAL_STATE') { Write-Val 'VAL_AUTH_OTHER_JOB=PASS' }
    else { Write-Val 'VAL_AUTH_OTHER_JOB=FAIL'; $fail++ }

    # --- happy path Apply ---
    $fx = Initialize-RunnerFixture -Root (Join-Path $fixtureRoot 'happy')
    $w = $fx.Work
    Copy-FinalizerScripts -MainRepo $main -Work $w
    $sha = Write-JobFile -Work $w -JobId $job
    $head = Commit-Base -Work $w
    $reportRel = 'docs/reports/fixture-runner.md'
    $candRel = 'scripts/runner-cand.txt'
    Set-Content -LiteralPath (Join-Path $w ($candRel -replace '/', '\')) -Value "runner cand`n" -Encoding UTF8
    $reportPath = Join-Path $w ($reportRel -replace '/', '\')
    Write-ReadyReport -Path $reportPath -JobId $job -Workspace $w -BaseSha $head `
        -AllowPaths @($reportRel, $candRel) -CommitMessage 'Finalize JOB-READY-FINALIZER-RUNNER-POC-001.'
    Write-Approval -Work $w -JobId $job -Sha $sha -Status 'APPROVED'
    Write-PublishDecision -Work $w -JobId $job -ReportPath $reportPath -Sha $sha
    $run = Invoke-RunnerCli -MainRepo $main -FixtureRepo $w -ReportPath $reportPath -ExpectedJobId $job -SkipTelegram
    $fail += Assert-Result -Name 'AUTHORIZED_APPLY' -Run $run -ExpectResult 'FINALIZED'
    $newHead = Invoke-FixGit -Repo $w -GitArgs @('rev-parse', 'HEAD')
    $remote = Invoke-FixGit -Repo $w -GitArgs @('rev-parse', 'origin/main')
    if ($newHead -eq $remote -and $newHead -ne $head) { Write-Val 'VAL_APPLY_REMOTE=PASS' }
    else { Write-Val 'VAL_APPLY_REMOTE=FAIL'; $fail++ }

    # second runner -> ALREADY_FINALIZED
    $run = Invoke-RunnerCli -MainRepo $main -FixtureRepo $w -ReportPath $reportPath -ExpectedJobId $job -SkipTelegram
    $fail += Assert-Result -Name 'SECOND_RUNNER_IDEMPOTENT' -Run $run -ExpectResult 'ALREADY_FINALIZED'
    $h2 = Invoke-FixGit -Repo $w -GitArgs @('rev-parse', 'HEAD')
    if ($h2 -eq $newHead) { Write-Val 'VAL_NO_DUP_COMMIT=PASS' } else { Write-Val 'VAL_NO_DUP_COMMIT=FAIL'; $fail++ }

    # Finalizer ALREADY_FINALIZED path (clear runner state, keep finalizer state)
    Remove-Item -LiteralPath (Get-ReadyRunnerStatePath -Repo $w) -Force -ErrorAction SilentlyContinue
    $run = Invoke-RunnerCli -MainRepo $main -FixtureRepo $w -ReportPath $reportPath -ExpectedJobId $job -SkipTelegram
    $fail += Assert-Result -Name 'FINALIZER_ALREADY' -Run $run -ExpectResult 'ALREADY_FINALIZED'

    # --- unauthorized READY ---
    $fx2 = Initialize-RunnerFixture -Root (Join-Path $fixtureRoot 'unauth')
    $w2 = $fx2.Work
    Copy-FinalizerScripts -MainRepo $main -Work $w2
    $sha2 = Write-JobFile -Work $w2 -JobId $job
    $h2b = Commit-Base -Work $w2
    $rp2 = Join-Path $w2 'docs\reports\fixture-runner.md'
    Set-Content -LiteralPath (Join-Path $w2 'scripts\runner-cand.txt') -Value "x`n" -Encoding UTF8
    Write-ReadyReport -Path $rp2 -JobId $job -Workspace $w2 -BaseSha $h2b `
        -AllowPaths @('docs/reports/fixture-runner.md', 'scripts/runner-cand.txt')
    # no approval state, no publication decision
    $run = Invoke-RunnerCli -MainRepo $main -FixtureRepo $w2 -ReportPath $rp2 -ExpectedJobId $job -SkipTelegram
    $fail += Assert-Result -Name 'UNAUTHORIZED_BLOCK' -Run $run -ExpectResult 'BLOCKED_NEEDS_ALPHA' -ExpectReason 'PUBLICATION_NOT_DECIDED'
    $h2c = Invoke-FixGit -Repo $w2 -GitArgs @('rev-parse', 'HEAD')
    if ($h2c -eq $h2b) { Write-Val 'VAL_UNAUTH_NO_APPLY=PASS' } else { Write-Val 'VAL_UNAUTH_NO_APPLY=FAIL'; $fail++ }

    # DISPATCH-027: consumed Telegram approval alone (execution) never publishes.
    Write-Approval -Work $w2 -JobId $job -Sha $sha2 -Status 'APPROVED'
    $run = Invoke-RunnerCli -MainRepo $main -FixtureRepo $w2 -ReportPath $rp2 -ExpectedJobId $job -SkipTelegram
    $h2p = Invoke-FixGit -Repo $w2 -GitArgs @('rev-parse', 'HEAD')
    $fail += Write-ValDetail -Name 'PUBSEP_PARK' -Ok ($run.Output -match 'RUNNER_RESULT=BLOCKED_NEEDS_ALPHA' `
            -and $run.Output -match 'REASON=PUBLICATION_NOT_DECIDED' -and $run.Output -notmatch 'PHASE=FINALIZER_' `
            -and $h2p -eq $h2b) -Detail $run.Output

    # decision for other job
    Write-PublishDecision -Work $w2 -JobId 'JOB-OTHER' -ReportPath $rp2 -Sha $sha2 -Fingerprint ('d' * 64)
    $run = Invoke-RunnerCli -MainRepo $main -FixtureRepo $w2 -ReportPath $rp2 -ExpectedJobId $job -SkipTelegram
    $fail += Assert-Result -Name 'AUTH_OTHER_JOB_BLOCK' -Run $run -ExpectResult 'BLOCKED_NEEDS_ALPHA' -ExpectReason 'PUBLICATION_NOT_DECIDED'

    # decision bound to a different READY fingerprint
    Write-PublishDecision -Work $w2 -JobId $job -ReportPath $rp2 -Sha $sha2 -Fingerprint ('e' * 64)
    $run = Invoke-RunnerCli -MainRepo $main -FixtureRepo $w2 -ReportPath $rp2 -ExpectedJobId $job -SkipTelegram
    $fail += Assert-Result -Name 'PENDING_BLOCK' -Run $run -ExpectResult 'BLOCKED_NEEDS_ALPHA' -ExpectReason 'PUBLICATION_DECISION_FINGERPRINT_MISMATCH'

    # wrong hash
    Write-PublishDecision -Work $w2 -JobId $job -ReportPath $rp2 -Sha ('c' * 64)
    $run = Invoke-RunnerCli -MainRepo $main -FixtureRepo $w2 -ReportPath $rp2 -ExpectedJobId $job -SkipTelegram
    $fail += Assert-Result -Name 'HASH_MISMATCH_BLOCK' -Run $run -ExpectResult 'BLOCKED_NEEDS_ALPHA' -ExpectReason 'PUBLICATION_DECISION_JOB_HASH_MISMATCH'

    # malformed / duplicate READY
    Write-PublishDecision -Work $w2 -JobId $job -ReportPath $rp2 -Sha $sha2
    Write-ReadyReport -Path $rp2 -JobId $job -Workspace $w2 -BaseSha $h2b `
        -AllowPaths @('docs/reports/fixture-runner.md') -Duplicate
    $run = Invoke-RunnerCli -MainRepo $main -FixtureRepo $w2 -ReportPath $rp2 -ExpectedJobId $job -SkipTelegram
    $fail += Assert-Result -Name 'DUP_READY_BLOCK' -Run $run -ExpectResult 'BLOCKED_NEEDS_ALPHA' -ExpectReason 'DUPLICATE_READY_BLOCK'

    Write-ReadyReport -Path $rp2 -JobId $job -Workspace $w2 -BaseSha $h2b `
        -AllowPaths @('docs/reports/fixture-runner.md') -Omit
    $run = Invoke-RunnerCli -MainRepo $main -FixtureRepo $w2 -ReportPath $rp2 -ExpectedJobId $job -SkipTelegram
    $fail += Assert-Result -Name 'MISSING_READY_BLOCK' -Run $run -ExpectResult 'BLOCKED_NEEDS_ALPHA' -ExpectReason 'MISSING_READY_BLOCK'

    # wrong workspace in READY
    Write-ReadyReport -Path $rp2 -JobId $job -Workspace 'C:\Other\Path' -BaseSha $h2b `
        -AllowPaths @('docs/reports/fixture-runner.md', 'scripts/runner-cand.txt')
    $run = Invoke-RunnerCli -MainRepo $main -FixtureRepo $w2 -ReportPath $rp2 -ExpectedJobId $job -SkipTelegram
    $fail += Assert-Result -Name 'WRONG_WORKSPACE' -Run $run -ExpectResult 'BLOCKED_NEEDS_ALPHA' -ExpectReason 'WORKSPACE_MISMATCH'

    # DryRun blocked -> Apply never (unrelated file)
    $fx3 = Initialize-RunnerFixture -Root (Join-Path $fixtureRoot 'dryblock')
    $w3 = $fx3.Work
    Copy-FinalizerScripts -MainRepo $main -Work $w3
    $sha3 = Write-JobFile -Work $w3 -JobId $job
    $h3 = Commit-Base -Work $w3
    Set-Content -LiteralPath (Join-Path $w3 'scripts\runner-cand.txt') -Value "c`n" -Encoding UTF8
    Set-Content -LiteralPath (Join-Path $w3 'README.md') -Value "tamper`n" -Encoding UTF8
    $rp3 = Join-Path $w3 'docs\reports\fixture-runner.md'
    Write-ReadyReport -Path $rp3 -JobId $job -Workspace $w3 -BaseSha $h3 `
        -AllowPaths @('docs/reports/fixture-runner.md', 'scripts/runner-cand.txt')
    Write-Approval -Work $w3 -JobId $job -Sha $sha3 -Status 'APPROVED'
    Write-PublishDecision -Work $w3 -JobId $job -ReportPath $rp3 -Sha $sha3
    $run = Invoke-RunnerCli -MainRepo $main -FixtureRepo $w3 -ReportPath $rp3 -ExpectedJobId $job -SkipTelegram
    $fail += Assert-Result -Name 'DRYRUN_BLOCK_NO_APPLY' -Run $run -ExpectResult 'BLOCKED_NEEDS_ALPHA' -ExpectReason 'DRY_RUN_NOT_READY'
    if ($run.Output -notmatch 'PHASE=FINALIZER_APPLY') { Write-Val 'VAL_APPLY_NOT_INVOKED=PASS' }
    else { Write-Val 'VAL_APPLY_NOT_INVOKED=FAIL'; $fail++ }
    $h3b = Invoke-FixGit -Repo $w3 -GitArgs @('rev-parse', 'HEAD')
    if ($h3b -eq $h3) { Write-Val 'VAL_DRYBLOCK_HEAD=PASS' } else { Write-Val 'VAL_DRYBLOCK_HEAD=FAIL'; $fail++ }

    # crash after DryRun -> retry Apply
    $fx4 = Initialize-RunnerFixture -Root (Join-Path $fixtureRoot 'crash')
    $w4 = $fx4.Work
    Copy-FinalizerScripts -MainRepo $main -Work $w4
    $sha4 = Write-JobFile -Work $w4 -JobId $job
    $h4 = Commit-Base -Work $w4
    Set-Content -LiteralPath (Join-Path $w4 'scripts\runner-cand.txt') -Value "crash`n" -Encoding UTF8
    $rp4 = Join-Path $w4 'docs\reports\fixture-runner.md'
    Write-ReadyReport -Path $rp4 -JobId $job -Workspace $w4 -BaseSha $h4 `
        -AllowPaths @('docs/reports/fixture-runner.md', 'scripts/runner-cand.txt') `
        -CommitMessage 'Finalize JOB-READY-FINALIZER-RUNNER-POC-001.'
    Write-Approval -Work $w4 -JobId $job -Sha $sha4 -Status 'APPROVED'
    Write-PublishDecision -Work $w4 -JobId $job -ReportPath $rp4 -Sha $sha4
    $run = Invoke-RunnerCli -MainRepo $main -FixtureRepo $w4 -ReportPath $rp4 -ExpectedJobId $job -SkipTelegram -StopAfterDryRun
    $fail += Assert-Result -Name 'CRASH_AFTER_DRYRUN' -Run $run -ExpectResult 'DRY_RUN_READY'
    $h4mid = Invoke-FixGit -Repo $w4 -GitArgs @('rev-parse', 'HEAD')
    if ($h4mid -eq $h4) { Write-Val 'VAL_CRASH_NO_MUTATION=PASS' } else { Write-Val 'VAL_CRASH_NO_MUTATION=FAIL'; $fail++ }
    $run = Invoke-RunnerCli -MainRepo $main -FixtureRepo $w4 -ReportPath $rp4 -ExpectedJobId $job -SkipTelegram
    $fail += Assert-Result -Name 'CRASH_RETRY_APPLY' -Run $run -ExpectResult 'FINALIZED'

    # discovery multiple eligible -> block
    $fx5 = Initialize-RunnerFixture -Root (Join-Path $fixtureRoot 'multi')
    $w5 = $fx5.Work
    Copy-FinalizerScripts -MainRepo $main -Work $w5
    $sha5 = Write-JobFile -Work $w5 -JobId $job
    $jobB = 'JOB-OTHER-READY-001'
    $sha5b = Write-JobFile -Work $w5 -JobId $jobB
    $h5 = Commit-Base -Work $w5
    Set-Content -LiteralPath (Join-Path $w5 'scripts\a.txt') -Value "a`n" -Encoding UTF8
    Set-Content -LiteralPath (Join-Path $w5 'scripts\b.txt') -Value "b`n" -Encoding UTF8
    Write-ReadyReport -Path (Join-Path $w5 'docs\reports\a.md') -JobId $job -Workspace $w5 -BaseSha $h5 `
        -AllowPaths @('docs/reports/a.md', 'scripts/a.txt')
    Write-ReadyReport -Path (Join-Path $w5 'docs\reports\b.md') -JobId $jobB -Workspace $w5 -BaseSha $h5 `
        -AllowPaths @('docs/reports/b.md', 'scripts/b.txt')
    $st5 = New-EmptyApprovalState
    Set-ApprovalJob -State $st5 -JobId $job -Fields @{
        status = 'APPROVED'; decision = 'approve'; used = $true
        job_sha256 = $sha5; target_agent = 'gamma'; path = ("jobs/inbox/{0}.md" -f $job)
    }
    Set-ApprovalJob -State $st5 -JobId $jobB -Fields @{
        status = 'APPROVED'; decision = 'approve'; used = $true
        job_sha256 = $sha5b; target_agent = 'gamma'; path = ("jobs/inbox/{0}.md" -f $jobB)
    }
    Save-ApprovalState -Path (Get-ApprovalStatePath -Repo $w5) -State $st5
    Write-PublishDecision -Work $w5 -JobId $job -ReportPath (Join-Path $w5 'docs\reports\a.md') -Sha $sha5
    Write-PublishDecision -Work $w5 -JobId $jobB -ReportPath (Join-Path $w5 'docs\reports\b.md') -Sha $sha5b
    $run = Invoke-RunnerCli -MainRepo $main -FixtureRepo $w5 -Discover -SkipTelegram
    $fail += Assert-Result -Name 'MULTI_DISCOVERY_BLOCK' -Run $run -ExpectResult 'BLOCKED_NEEDS_ALPHA' -ExpectReason 'MULTIPLE_ELIGIBLE_READY'

    # lock contention
    $fx6 = Initialize-RunnerFixture -Root (Join-Path $fixtureRoot 'lock')
    $w6 = $fx6.Work
    Copy-FinalizerScripts -MainRepo $main -Work $w6
    $sha6 = Write-JobFile -Work $w6 -JobId $job
    $h6 = Commit-Base -Work $w6
    Set-Content -LiteralPath (Join-Path $w6 'scripts\runner-cand.txt') -Value "l`n" -Encoding UTF8
    $rp6 = Join-Path $w6 'docs\reports\fixture-runner.md'
    Write-ReadyReport -Path $rp6 -JobId $job -Workspace $w6 -BaseSha $h6 `
        -AllowPaths @('docs/reports/fixture-runner.md', 'scripts/runner-cand.txt')
    Write-Approval -Work $w6 -JobId $job -Sha $sha6 -Status 'APPROVED'
    Write-PublishDecision -Work $w6 -JobId $job -ReportPath $rp6 -Sha $sha6
    $lk = Enter-ReadyRunnerLock -LockPath (Get-ReadyRunnerLockPath -Repo $w6) -TimeoutMs 1000
    try {
        $run = Invoke-RunnerCli -MainRepo $main -FixtureRepo $w6 -ReportPath $rp6 -ExpectedJobId $job -SkipTelegram
        $fail += Assert-Result -Name 'LOCK_BUSY' -Run $run -ExpectResult 'BLOCKED_NEEDS_ALPHA' -ExpectReason 'LOCK_BUSY'
    }
    finally { Exit-ReadyRunnerLock $lk }

    # no command injection surface: Resolve-KnownFinalizerScript rejects outside path conceptually
    $bad = Resolve-KnownFinalizerScript -RepoRoot $w6
    if ($bad.Ok -and $bad.Path -match 'Invoke-PipelineFinalizer\.ps1$') { Write-Val 'VAL_FIXED_FINALIZER_PATH=PASS' }
    else { Write-Val 'VAL_FIXED_FINALIZER_PATH=FAIL'; $fail++ }

    # COMPLETED status eligible
    $fx7 = Initialize-RunnerFixture -Root (Join-Path $fixtureRoot 'completed')
    $w7 = $fx7.Work
    Copy-FinalizerScripts -MainRepo $main -Work $w7
    $sha7 = Write-JobFile -Work $w7 -JobId $job
    $h7 = Commit-Base -Work $w7
    Set-Content -LiteralPath (Join-Path $w7 'scripts\runner-cand.txt') -Value "done`n" -Encoding UTF8
    $rp7 = Join-Path $w7 'docs\reports\fixture-runner.md'
    Write-ReadyReport -Path $rp7 -JobId $job -Workspace $w7 -BaseSha $h7 `
        -AllowPaths @('docs/reports/fixture-runner.md', 'scripts/runner-cand.txt') `
        -CommitMessage 'Finalize JOB-READY-FINALIZER-RUNNER-POC-001.'
    Write-Approval -Work $w7 -JobId $job -Sha $sha7 -Status 'COMPLETED' -Decision 'approve' -Used $true
    Write-PublishDecision -Work $w7 -JobId $job -ReportPath $rp7 -Sha $sha7
    $run = Invoke-RunnerCli -MainRepo $main -FixtureRepo $w7 -ReportPath $rp7 -ExpectedJobId $job -SkipTelegram
    $fail += Assert-Result -Name 'COMPLETED_STATUS_OK' -Run $run -ExpectResult 'FINALIZED'

    # --- DISPATCH-027: operator Publish tool -> real Runner publishes ---
    $fx8 = Initialize-RunnerFixture -Root (Join-Path $fixtureRoot 'pubsep-publish')
    $w8 = $fx8.Work
    Copy-FinalizerScripts -MainRepo $main -Work $w8
    $sha8 = Write-JobFile -Work $w8 -JobId $job
    $h8 = Commit-Base -Work $w8
    Set-Content -LiteralPath (Join-Path $w8 'scripts\runner-cand.txt') -Value "pub`n" -Encoding UTF8
    $rel8 = 'docs/reports/fixture-runner.md'
    $rp8 = Join-Path $w8 'docs\reports\fixture-runner.md'
    Write-ReadyReport -Path $rp8 -JobId $job -Workspace $w8 -BaseSha $h8 `
        -AllowPaths @($rel8, 'scripts/runner-cand.txt') -CommitMessage 'Finalize JOB-READY-FINALIZER-RUNNER-POC-001.'
    Write-Approval -Work $w8 -JobId $job -Sha $sha8 -Status 'APPROVED'
    $null = Write-ParkedIntake -Work $w8 -JobId $job -Sha $sha8 -ReportRel $rel8 -ReportPath $rp8
    $runPre = Invoke-RunnerCli -MainRepo $main -FixtureRepo $w8 -ReportPath $rp8 -ExpectedJobId $job -SkipTelegram
    Set-Content -LiteralPath (Join-Path $w8 'README.md') -Value "foreign`n" -Encoding UTF8
    $pubForeign = Invoke-OperatorTool -MainRepo $main -Name 'Publish-GitHubResidentReadyJob.ps1' -FixtureRepo $w8 -JobId $job
    $null = Invoke-FixGit -Repo $w8 -GitArgs @('checkout', 'HEAD', '--', 'README.md')
    $pub = Invoke-OperatorTool -MainRepo $main -Name 'Publish-GitHubResidentReadyJob.ps1' -FixtureRepo $w8 -JobId $job
    $run = Invoke-RunnerCli -MainRepo $main -FixtureRepo $w8 -ReportPath $rp8 -ExpectedJobId $job -SkipTelegram
    $h8b = Invoke-FixGit -Repo $w8 -GitArgs @('rev-parse', 'HEAD')
    $pubOk = ($runPre.Output -match 'REASON=PUBLICATION_NOT_DECIDED') `
        -and ($pubForeign.ExitCode -eq 1 -and $pubForeign.Output -match 'PUBLISH_DECISION_REFUSED reason=FOREIGN_DIRT') `
        -and ($pub.ExitCode -eq 0 -and $pub.Output -match 'PUBLISH_DECISION_OK') `
        -and ($run.Output -match 'RUNNER_RESULT=FINALIZED' -and $run.Output -match 'source=publication_decision') `
        -and ($h8b -ne $h8)
    $runResult = ([regex]::Match($run.Output, 'RUNNER_RESULT=\S+')).Value
    $fail += Write-ValDetail -Name 'PUBSEP_PUBLISH' -Ok $pubOk -Detail (
        'pre=' + ([regex]::Match($runPre.Output, 'REASON=\S+')).Value + ' foreign=' + $pubForeign.Output `
            + ' pub=' + $pub.Output + ' run=' + $runResult)

    # --- DISPATCH-027: operator Discard tool restores/removes and blocks publication ---
    $fx9 = Initialize-RunnerFixture -Root (Join-Path $fixtureRoot 'pubsep-discard')
    $w9 = $fx9.Work
    Copy-FinalizerScripts -MainRepo $main -Work $w9
    Set-Content -LiteralPath (Join-Path $w9 'scripts\tracked.txt') -Value "base`n" -Encoding UTF8
    $sha9 = Write-JobFile -Work $w9 -JobId $job
    $h9 = Commit-Base -Work $w9
    $trackedBase = [System.IO.File]::ReadAllText((Join-Path $w9 'scripts\tracked.txt'))
    Set-Content -LiteralPath (Join-Path $w9 'scripts\tracked.txt') -Value "changed by job`n" -Encoding UTF8
    Set-Content -LiteralPath (Join-Path $w9 'scripts\new-file.txt') -Value "new`n" -Encoding UTF8
    $rel9 = 'docs/reports/fixture-runner.md'
    $rp9 = Join-Path $w9 'docs\reports\fixture-runner.md'
    Write-ReadyReport -Path $rp9 -JobId $job -Workspace $w9 -BaseSha $h9 `
        -AllowPaths @($rel9, 'scripts/tracked.txt', 'scripts/new-file.txt')
    Write-Approval -Work $w9 -JobId $job -Sha $sha9 -Status 'APPROVED'
    $fp9 = Write-ParkedIntake -Work $w9 -JobId $job -Sha $sha9 -ReportRel $rel9 -ReportPath $rp9
    $dis = Invoke-OperatorTool -MainRepo $main -Name 'Discard-GitHubResidentReadyJob.ps1' -FixtureRepo $w9 -JobId $job
    $porc = Invoke-FixGit -Repo $w9 -GitArgs @('status', '--porcelain', '-uall')
    $trackedNow = [System.IO.File]::ReadAllText((Join-Path $w9 'scripts\tracked.txt'))
    $rec9 = Read-JobIntakeJobRecord -RepoRoot $w9 -JobId $job
    $life9 = if ($null -ne $rec9) { [string]$rec9.lifecycle } else { '' }
    # A stale publish decision (e.g. written by hand) must never override the discard.
    Write-ReadyReport -Path $rp9 -JobId $job -Workspace $w9 -BaseSha $h9 `
        -AllowPaths @($rel9, 'scripts/tracked.txt', 'scripts/new-file.txt')
    Write-PublishDecision -Work $w9 -JobId $job -ReportPath $rp9 -Sha $sha9 -Fingerprint $fp9
    $run = Invoke-RunnerCli -MainRepo $main -FixtureRepo $w9 -ReportPath $rp9 -ExpectedJobId $job -SkipTelegram
    $pub9 = Invoke-OperatorTool -MainRepo $main -Name 'Publish-GitHubResidentReadyJob.ps1' -FixtureRepo $w9 -JobId $job
    $dis2 = Invoke-OperatorTool -MainRepo $main -Name 'Discard-GitHubResidentReadyJob.ps1' -FixtureRepo $w9 -JobId $job
    $h9b = Invoke-FixGit -Repo $w9 -GitArgs @('rev-parse', 'HEAD')
    $disOk = ($dis.ExitCode -eq 0 -and $dis.Output -match 'DISCARD_OK') `
        -and ([string]::IsNullOrWhiteSpace($porc)) `
        -and (($trackedNow -replace "`r", '') -eq ($trackedBase -replace "`r", '')) `
        -and (-not (Test-Path -LiteralPath (Join-Path $w9 'scripts\new-file.txt'))) `
        -and ($life9 -eq 'DISCARDED') `
        -and (Test-PublicationDecisionDiscarded -RepoRoot $w9 -JobId $job) `
        -and ($run.Output -match 'REASON=PUBLICATION_DISCARDED') `
        -and ($pub9.ExitCode -eq 1 -and $pub9.Output -match 'PUBLISH_DECISION_REFUSED reason=PUBLICATION_DISCARDED') `
        -and ($dis2.ExitCode -eq 1 -and $dis2.Output -match 'DISCARD_REFUSED') `
        -and ($h9b -eq $h9)
    $runReason = ([regex]::Match($run.Output, 'REASON=\S+')).Value
    $fail += Write-ValDetail -Name 'PUBSEP_DISCARD' -Ok $disOk -Detail (
        'dis=' + $dis.Output + ' porc=' + $porc + ' tracked=' + ($trackedNow -replace "`r?`n", '\n') + ' life=' + $life9 + ' run=' + $runReason + ' pub=' + $pub9.Output + ' dis2=' + $dis2.Output)

    # --- DISPATCH-023 binding init before identity (no ReportPath → INPUT_REQUIRED after identity) ---
    if (Get-Command Clear-PipelineRepoBindingCache -ErrorAction SilentlyContinue) {
        Clear-PipelineRepoBindingCache
    }
    $bindMatch = New-BindIdentityFixture -Root (Join-Path $fixtureRoot 'bind-match') `
        -OriginUrl 'https://github.com/example/served-repo.git' `
        -BoundRepo 'example/served-repo'
    $runBm = Invoke-RunnerCli -MainRepo $main -FixtureRepo $bindMatch -SkipTelegram
    if ($runBm.Output -match 'REASON=REPO_IDENTITY_MISMATCH') {
        Write-Val 'VAL_FINALIZER_BIND_MATCH=FAIL still_mismatch'
        $fail++
    }
    elseif ($runBm.Output -match 'RUNNER_RESULT=BLOCKED_NEEDS_ALPHA' -and $runBm.Output -match 'REASON=INPUT_REQUIRED') {
        Write-Val 'VAL_FINALIZER_BIND_MATCH=PASS'
    }
    else {
        Write-Val ("VAL_FINALIZER_BIND_MATCH=FAIL out={0}" -f (($runBm.Output -replace '\s+', ' ').Substring(0, [Math]::Min(220, ($runBm.Output -replace '\s+', ' ').Length))))
        $fail++
    }

    $bindMis = New-BindIdentityFixture -Root (Join-Path $fixtureRoot 'bind-mismatch') `
        -OriginUrl 'https://github.com/example/SomeOtherRepo.git' `
        -BoundRepo 'example/served-repo'
    $runBmis = Invoke-RunnerCli -MainRepo $main -FixtureRepo $bindMis -SkipTelegram
    if ($runBmis.Output -match 'REASON=REPO_IDENTITY_MISMATCH' -and $runBmis.Output -match 'OBSERVED=example/SomeOtherRepo') {
        Write-Val 'VAL_FINALIZER_BIND_MISMATCH_STILL=PASS'
    }
    else {
        Write-Val ("VAL_FINALIZER_BIND_MISMATCH_STILL=FAIL out={0}" -f (($runBmis.Output -replace '\s+', ' ').Substring(0, [Math]::Min(220, ($runBmis.Output -replace '\s+', ' ').Length))))
        $fail++
    }

    $bindDefOk = New-BindIdentityFixture -Root (Join-Path $fixtureRoot 'bind-def-ok') `
        -OriginUrl 'https://github.com/example/kit-repo.git'
    $runDefOk = Invoke-RunnerCli -MainRepo $main -FixtureRepo $bindDefOk -SkipTelegram
    $bindDefMis = New-BindIdentityFixture -Root (Join-Path $fixtureRoot 'bind-def-mis') `
        -OriginUrl 'https://github.com/example/served-repo.git'
    $runDefMis = Invoke-RunnerCli -MainRepo $main -FixtureRepo $bindDefMis -SkipTelegram
    if ($runDefOk.Output -match 'REASON=INPUT_REQUIRED' `
            -and $runDefMis.Output -match 'REASON=REPO_IDENTITY_MISMATCH' `
            -and $runDefMis.Output -match 'OBSERVED=example/served-repo') {
        Write-Val 'VAL_FINALIZER_BIND_DEFAULT_UNCHANGED=PASS'
    }
    else {
        $okSnip = ($runDefOk.Output -replace '\s+', ' ')
        $misSnip = ($runDefMis.Output -replace '\s+', ' ')
        if ($okSnip.Length -gt 120) { $okSnip = $okSnip.Substring(0, 120) }
        if ($misSnip.Length -gt 120) { $misSnip = $misSnip.Substring(0, 120) }
        Write-Val ("VAL_FINALIZER_BIND_DEFAULT_UNCHANGED=FAIL ok={0} mis={1}" -f $okSnip, $misSnip)
        $fail++
    }
    if (Get-Command Clear-PipelineRepoBindingCache -ErrorAction SilentlyContinue) {
        Clear-PipelineRepoBindingCache
    }

    # DISPATCH-083 (a)(b): runner Apply judges origin while local HEAD stays at the READY base.
    function Push-RunnerOriginFile {
        param([string]$Bare, [string]$Rel, [string]$Body, [string]$Message)
        $other = Join-Path (Split-Path -Parent $Bare) ('other-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
        if (Test-Path -LiteralPath $other) { Remove-Item -LiteralPath $other -Recurse -Force }
        $prev = $ErrorActionPreference
        $ErrorActionPreference = 'Continue'
        $null = & git -c 'safe.directory=*' clone --branch main -- $Bare $other 2>&1
        if ($LASTEXITCODE -ne 0) { $ErrorActionPreference = $prev; throw 'RUNNER_CLONE_OTHER_FAILED' }
        $ErrorActionPreference = $prev
        $full = Join-Path $other ($Rel -replace '/', '\')
        $dir = Split-Path -Parent $full
        if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
        Set-Content -LiteralPath $full -Value $Body -Encoding UTF8
        $null = Invoke-FixGit -Repo $other -GitArgs @(
            '-c', 'user.name=Other', '-c', 'user.email=o@e.invalid', 'add', '--', $Rel
        )
        $null = Invoke-FixGit -Repo $other -GitArgs @(
            '-c', 'user.name=Other', '-c', 'user.email=o@e.invalid', 'commit', '-m', $Message
        )
        $sha = Invoke-FixGit -Repo $other -GitArgs @('rev-parse', 'HEAD')
        $null = Invoke-FixGit -Repo $other -GitArgs @('push', 'origin', 'HEAD:main')
        return $sha.Trim().ToLowerInvariant()
    }
    $fxO = Initialize-RunnerFixture -Root (Join-Path $fixtureRoot 'origin-083')
    $wO = $fxO.Work
    Copy-FinalizerScripts -MainRepo $main -Work $wO
    $shaO = Write-JobFile -Work $wO -JobId $job
    $hO = Commit-Base -Work $wO
    Set-Content -LiteralPath (Join-Path $wO 'scripts\runner-cand.txt') -Value "origin`n" -Encoding UTF8
    $relO = 'docs/reports/fixture-runner.md'
    $rpO = Join-Path $wO 'docs\reports\fixture-runner.md'
    Write-ReadyReport -Path $rpO -JobId $job -Workspace $wO -BaseSha $hO `
        -AllowPaths @($relO, 'scripts/runner-cand.txt') `
        -CommitMessage 'Finalize JOB-READY-FINALIZER-RUNNER-POC-001.'
    Write-Approval -Work $wO -JobId $job -Sha $shaO -Status 'APPROVED'
    Write-PublishDecision -Work $wO -JobId $job -ReportPath $rpO -Sha $shaO
    $probeO = Push-RunnerOriginFile -Bare $fxO.Bare -Rel 'jobs/inbox/JOB-DISPATCH-083-RUNNER-PROBE.md' `
        -Body "probe`n" -Message 'inbox paper'
    $heldO = Invoke-FixGit -Repo $wO -GitArgs @('rev-parse', 'HEAD')
    $runO = Invoke-RunnerCli -MainRepo $main -FixtureRepo $wO -ReportPath $rpO -ExpectedJobId $job -SkipTelegram
    $finO = Invoke-FixGit -Repo $wO -GitArgs @('rev-parse', 'HEAD')
    $parentO = Invoke-FixGit -Repo $wO -GitArgs @('rev-parse', 'HEAD^')
    $fail += Write-ValDetail -Name '083_RUNNER_ORIGIN_INBOX' -Ok (
        ($heldO.Trim().ToLowerInvariant() -eq $hO.Trim().ToLowerInvariant()) `
            -and ($runO.Output -match 'RUNNER_RESULT=FINALIZED') `
            -and ($parentO.Trim().ToLowerInvariant() -eq $probeO)) `
        -Detail ("held={0} parent={1} probe={2} head={3}" -f $heldO, $parentO, $probeO, $finO)

    $fxB = Initialize-RunnerFixture -Root (Join-Path $fixtureRoot 'origin-083-bad')
    $wB = $fxB.Work
    Copy-FinalizerScripts -MainRepo $main -Work $wB
    $shaB = Write-JobFile -Work $wB -JobId $job
    $hB = Commit-Base -Work $wB
    Set-Content -LiteralPath (Join-Path $wB 'scripts\runner-cand.txt') -Value "bad`n" -Encoding UTF8
    $relB = 'docs/reports/fixture-runner.md'
    $rpB = Join-Path $wB 'docs\reports\fixture-runner.md'
    Write-ReadyReport -Path $rpB -JobId $job -Workspace $wB -BaseSha $hB `
        -AllowPaths @($relB, 'scripts/runner-cand.txt') `
        -CommitMessage 'Finalize JOB-READY-FINALIZER-RUNNER-POC-001.'
    Write-Approval -Work $wB -JobId $job -Sha $shaB -Status 'APPROVED'
    Write-PublishDecision -Work $wB -JobId $job -ReportPath $rpB -Sha $shaB
    $null = Push-RunnerOriginFile -Bare $fxB.Bare -Rel 'docs/dispatch-083-foreign.md' `
        -Body "foreign`n" -Message 'foreign paper'
    $runB = Invoke-RunnerCli -MainRepo $main -FixtureRepo $wB -ReportPath $rpB -ExpectedJobId $job -SkipTelegram
    $heldB = Invoke-FixGit -Repo $wB -GitArgs @('rev-parse', 'HEAD')
    $fail += Write-ValDetail -Name '083_RUNNER_ORIGIN_NONBENIGN' -Ok (
        ($runB.Output -match 'REASON=BASE_SHA_DRIFT') `
            -and ($runB.Output -match 'NONBENIGN_PATHS=.*docs/dispatch-083-foreign\.md') `
            -and ($runB.Output -notmatch 'RUNNER_RESULT=FINALIZED') `
            -and ($heldB.Trim().ToLowerInvariant() -eq $hB.Trim().ToLowerInvariant())) `
        -Detail ("head={0} base={1} out={2}" -f $heldB, $hB, (($runB.Output -replace '\s+', ' ').Substring(0, [Math]::Min(220, ($runB.Output -replace '\s+', ' ').Length))))

    if ($fail -eq 0) {
        Write-Val 'READY_RUNNER_LOCAL_VALIDATION=PASS'
        exit 0
    }
    Write-Val ("READY_RUNNER_LOCAL_VALIDATION=FAIL count={0}" -f $fail)
    exit 1
}
catch {
    Write-Val 'READY_RUNNER_LOCAL_VALIDATION=FAIL'
    Write-Val ("REASON=SCRIPT_ERROR DETAIL={0}" -f $_.Exception.Message)
    exit 1
}
finally {
    try {
        if (-not [string]::IsNullOrWhiteSpace($fixtureRoot) -and (Test-Path -LiteralPath $fixtureRoot)) {
            Start-Sleep -Milliseconds 200
            Remove-Item -LiteralPath $fixtureRoot -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
    catch { }
}
