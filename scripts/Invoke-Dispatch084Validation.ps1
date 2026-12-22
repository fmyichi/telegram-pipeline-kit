<#
.SYNOPSIS
  DISPATCH-084 local validation for remote publication release, stale runner archive, and watchdog liveness.
#>
[CmdletBinding()]
param([string]$RepoRoot = '')

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$here = Split-Path -Parent $PSCommandPath
. (Join-Path $here 'RepoBindingCommon.ps1')
. (Join-Path $here 'ApprovalGateCommon.ps1')
. (Join-Path $here 'PipelineFinalizerCommon.ps1')
. (Join-Path $here 'ReadyFinalizerRunnerCommon.ps1')
. (Join-Path $here 'PublicationDecisionCommon.ps1')
. (Join-Path $here 'JobIntakeCommon.ps1')
. (Join-Path $here 'JobPostApprovalContinuationCommon.ps1')
. (Join-Path $here 'GitHubResidentDispatchCommon.ps1')
. (Join-Path $here 'Receive-TelegramApprovals.ps1') -FunctionsOnly

$script:JobPostApprovalSkipCanonicalFetch = $true
$env:RESIDENT_DISPATCH_LIFECYCLE_NOTIFY_DRY_RUN = '1'
$script:GitHubResidentDispatchLifecycleNotifyDryRun = $true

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

function Initialize-084Fixture([string]$Root) {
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
    return [pscustomobject]@{ Work = $work; Bare = $bare; Root = $Root }
}

function Copy-084Scripts([string]$MainRepo, [string]$Work) {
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

function Write-084Job([string]$Work, [string]$JobId) {
    $path = Join-Path $Work ("jobs\inbox\" + $JobId + '.md')
    $body = @(
        '---'
        ("job_id: {0}" -f $JobId)
        'created_at: 2026-12-17T00:00:00+09:00'
        'created_by: alpha'
        'target_agent: gamma'
        'type: implementation_poc'
        '---'
        ''
        '# Summary'
        ''
        'DISPATCH-084 validation job.'
        ''
    ) -join "`n"
    $utf8 = New-Object System.Text.UTF8Encoding $true
    [System.IO.File]::WriteAllText($path, $body, $utf8)
}

function Write-084Ready {
    param([string]$Path, [string]$JobId, [string]$Workspace, [string]$BaseSha, [string[]]$AllowPaths, [string]$CommitMessage)
    $dir = Split-Path -Parent $Path
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
    $ws = ($Workspace -replace '\\', '/')
    $lines = New-Object System.Collections.Generic.List[string]
    [void]$lines.Add('schema_version: 1')
    [void]$lines.Add('status: READY_FOR_FINALIZE')
    [void]$lines.Add(('job_id: {0}' -f $JobId))
    [void]$lines.Add('repo: example/kit-repo')
    [void]$lines.Add(('workspace_root: "{0}"' -f $ws))
    [void]$lines.Add('expected_branch: main')
    [void]$lines.Add(('commit_message: "{0}"' -f $CommitMessage))
    [void]$lines.Add(('expected_base_sha: {0}' -f $BaseSha))
    [void]$lines.Add('allow_paths:')
    foreach ($a in $AllowPaths) { [void]$lines.Add(('  - {0}' -f $a)) }
    $fence = '```yaml' + "`n" + ($lines -join "`n") + "`n" + '```'
    $doc = '# Fixture Report' + "`n`n" + '## READY_FOR_FINALIZE' + "`n`n" + $fence + "`n"
    $utf8 = New-Object System.Text.UTF8Encoding $true
    [System.IO.File]::WriteAllText($Path, $doc, $utf8)
}

function Commit-084Base([string]$Work) {
    $null = Invoke-FixGit -Repo $Work -GitArgs @(
        '-c', 'user.name=Dispatch084Fixture', '-c', 'user.email=dispatch084@example.invalid',
        'add', '--', 'README.md', '.gitignore', 'scripts', 'jobs'
    )
    $null = Invoke-FixGit -Repo $Work -GitArgs @(
        '-c', 'user.name=Dispatch084Fixture', '-c', 'user.email=dispatch084@example.invalid',
        'commit', '-m', 'fixture base'
    )
    $head = Invoke-FixGit -Repo $Work -GitArgs @('rev-parse', 'HEAD')
    $null = Invoke-FixGit -Repo $Work -GitArgs @('push', '-u', 'origin', 'main')
    return $head
}

function New-084Parked {
    param([string]$Main, [string]$Root, [string]$JobId, [string]$DeliverableText)
    $fx = Initialize-084Fixture -Root $Root
    $w = $fx.Work
    Copy-084Scripts -MainRepo $Main -Work $w
    Write-084Job -Work $w -JobId $JobId
    $head = Commit-084Base -Work $w
    $reportRel = 'docs/reports/dispatch-084.md'
    $candRel = 'scripts/dispatch-084-cand.txt'
    $candPath = Join-Path $w ($candRel -replace '/', '\')
    $utf8 = New-Object System.Text.UTF8Encoding $false
    [System.IO.File]::WriteAllText($candPath, $DeliverableText, $utf8)
    $reportPath = Join-Path $w ($reportRel -replace '/', '\')
    Write-084Ready -Path $reportPath -JobId $JobId -Workspace (Get-FinalizerNormalizedPath $w) -BaseSha $head `
        -AllowPaths @($reportRel, $candRel) -CommitMessage ('Finalize {0}.' -f $JobId)
    $live = Get-LiveJobInboxSha256 -RepoRoot $w -JobId $JobId
    if (-not $live.Ok) { throw ('LIVE_JOB_FAIL ' + $live.Reason) }
    $raw = Get-Content -LiteralPath $reportPath -Raw -Encoding UTF8
    $parsed = Parse-ReadyForFinalizeReport -ReportText $raw -ExpectedJobId $JobId `
        -ExpectedWorkspace (Get-FinalizerNormalizedPath $w) -RepoRootForBinding $w
    if (-not $parsed.Ok) { throw ('READY_PARSE_FAIL ' + $parsed.Reason) }
    $ready = @{}
    foreach ($k in $parsed.Data.Keys) { $ready[$k] = $parsed.Data[$k] }
    $fp = (Get-ReadyFingerprint -Ready $ready).ToLowerInvariant()
    $deliv = ([string](Get-FinalizerDeliverableFingerprint -RepoRoot $w -Paths @($reportRel, $candRel) -ExcludeRel $reportRel)).ToLowerInvariant()
    Initialize-JobIntakeStore $w | Out-Null
    Save-JobIntakeJobRecord -RepoRoot $w -JobId $JobId -Rec @{
        job_id                               = $JobId
        content_sha256                       = ([string]$live.Sha256).ToLowerInvariant()
        lifecycle                            = 'AWAITING_PUBLICATION_DECISION'
        post_approval_report_rel             = $reportRel
        post_approval_ready_fingerprint      = $fp
        post_approval_deliverable_fingerprint = $deliv
        post_approval_parked_at              = (Get-Date).ToString('o')
    }
    $st = New-EmptyApprovalState
    Set-ApprovalJob -State $st -JobId $JobId -Fields @{
        status     = 'APPROVED'
        decision   = 'approve'
        used       = $true
        job_sha256 = ([string]$live.Sha256).ToLowerInvariant()
        path       = ('jobs/inbox/{0}.md' -f $JobId)
        target_agent = 'gamma'
        type       = 'implementation_poc'
    }
    Save-ApprovalState -Path (Get-ApprovalStatePath -Repo $w) -State $st
    return [pscustomobject]@{
        Work = $w; JobId = $JobId; ReportPath = $reportPath; ReportRel = $reportRel
        CandPath = $candPath; CandRel = $candRel; Fingerprint = $fp; DeliverableFingerprint = $deliv
        Sha = ([string]$live.Sha256).ToLowerInvariant(); Base = $head
    }
}

function New-ReleaseUpdate([string]$Data, [int]$UpdateId) {
    return [pscustomobject]@{
        update_id = $UpdateId
        callback_query = [pscustomobject]@{
            id = ('cq-' + $UpdateId)
            data = $Data
            from = [pscustomobject]@{ id = '111' }
            message = [pscustomobject]@{ chat = [pscustomobject]@{ id = '111' }; message_id = $UpdateId; text = 'parked' }
        }
    }
}

function Invoke-ReleaseTap {
    param([string]$Work, [string]$Data, [string]$SelectedJobId = '', [int]$UpdateId = 1)
    $state = New-EmptyApprovalState
    $upd = New-ReleaseUpdate -Data $Data -UpdateId $UpdateId
    $handled = Process-CallbackUpdate -State $state -Update $upd -ExpectedChatId '111' -AllowedUserId '' `
        -Token '' -DoAnswer:$false -ResolveLiveSha { param($JobId) return '' } -RepoRoot $Work -SelectedJobId $SelectedJobId
    return $handled
}

function Invoke-084Runner([string]$Main, [string]$Work, [string]$ReportPath, [string]$JobId) {
    $scriptPath = Join-Path $Main 'scripts\Invoke-ReadyFinalizerRunner.ps1'
    $argList = @(
        '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $scriptPath,
        '-RepoRoot', $Work, '-ReportPath', $ReportPath, '-ExpectedJobId', $JobId, '-SkipTelegram'
    )
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    $out = & powershell.exe @argList 2>&1
    $code = $LASTEXITCODE
    $ErrorActionPreference = $prev
    return [pscustomobject]@{ ExitCode = $code; Output = (($out | ForEach-Object { $_.ToString() }) -join "`n") }
}

function Read-Decision([string]$Work, [string]$JobId) {
    $path = Get-PublicationDecisionPath -RepoRoot $Work -JobId $JobId
    if (-not (Test-Path -LiteralPath $path)) { return $null }
    return (Get-Content -LiteralPath $path -Raw -Encoding UTF8 | ConvertFrom-Json)
}

function Assert-Case([string]$Name, [bool]$Ok, [string]$Detail) {
    if ($Ok) { Write-Val ("VAL_084_{0}=PASS" -f $Name); return 0 }
    $d = ($Detail -replace "`r?`n", ' | ')
    if ($d.Length -gt 700) { $d = $d.Substring(0, 700) }
    Write-Val ("VAL_084_{0}=FAIL detail={1}" -f $Name, $d)
    return 1
}

$roots = New-Object System.Collections.Generic.List[string]
$fail = 0
try {
    $main = Get-MainRepo -Hint $RepoRoot
    Write-Val 'DISPATCH_084_VALIDATION=START'
    $bound = Get-GitHubResidentDispatcherStateFreshnessBoundSeconds
    Write-Val ("DISPATCH_084_FRESHNESS_BOUND_SECONDS={0}" -f $bound)

    $rootA = Join-Path $main ('.pipeline-local\fixtures\dispatch-084-a-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
    [void]$roots.Add($rootA)
    $jobA = 'JOB-DISPATCH-084-VAL-A'
    $parkA = New-084Parked -Main $main -Root $rootA -JobId $jobA -DeliverableText "dispatch-084-a`n"
    $offerA = Send-PublicationReleaseOffer -RepoRoot $parkA.Work -JobId $jobA
    $tapA = Invoke-ReleaseTap -Work $parkA.Work -Data ('yp:' + [string]$offerA.PublishToken) -UpdateId 11
    $decA = Read-Decision -Work $parkA.Work -JobId $jobA
    $keys = @()
    if ($null -ne $decA) { $keys = @($decA.PSObject.Properties.Name) }
    $localKeys = @('schema_version', 'job_id', 'ready_fingerprint', 'job_sha256', 'report_rel', 'decided_at', 'decision')
    $shapeOk = $true
    foreach ($k in $localKeys) { if ($keys -notcontains $k) { $shapeOk = $false } }
    if ($keys -notcontains 'decision_source') { $shapeOk = $false }
    $extra = @($keys | Where-Object { $_ -ne 'decision_source' -and ($localKeys -notcontains $_) })
    $runA = Invoke-084Runner -Main $main -Work $parkA.Work -ReportPath $parkA.ReportPath -JobId $jobA
    $headA = Invoke-FixGit -Repo $parkA.Work -GitArgs @('rev-parse', 'HEAD')
    $decDecision = ''
    $decSource = ''
    $decJob = ''
    $decFp = ''
    if ($null -ne $decA) {
        $decDecision = [string]$decA.decision
        $decSource = [string]$decA.decision_source
        $decJob = [string]$decA.job_id
        $decFp = [string]$decA.ready_fingerprint
    }
    $aOk = [bool]$tapA -and [bool]$offerA.Ok -and $shapeOk -and $extra.Count -eq 0 `
        -and $decDecision -eq 'publish' -and $decSource -eq 'telegram' `
        -and $decJob -eq $jobA -and $decFp -eq $parkA.Fingerprint `
        -and $runA.Output -match 'RUNNER_RESULT=FINALIZED' -and $headA -ne $parkA.Base
    $runSnip = $runA.Output
    if ($runSnip.Length -gt 400) { $runSnip = $runSnip.Substring(0, 400) }
    $fail += Assert-Case 'A_REMOTE_PUBLISH' $aOk (
        'offer=' + [string]$offerA.Reason + ' shape=' + $shapeOk + ' src=' + $decSource + ' run=' + $runSnip)

    $decPathA = Get-PublicationDecisionPath -RepoRoot $parkA.Work -JobId $jobA
    $beforeD = [System.IO.File]::ReadAllBytes($decPathA)
    $tapD = Invoke-ReleaseTap -Work $parkA.Work -Data ('yp:' + [string]$offerA.PublishToken) -UpdateId 12
    $afterD = [System.IO.File]::ReadAllBytes($decPathA)
    $sameD = ($beforeD.Length -eq $afterD.Length)
    if ($sameD) { for ($i = 0; $i -lt $beforeD.Length; $i++) { if ($beforeD[$i] -ne $afterD[$i]) { $sameD = $false; break } } }
    $logA = ''
    $logPathA = Get-GitHubResidentDispatchLogPath -RepoRoot $parkA.Work
    if (Test-Path -LiteralPath $logPathA) { $logA = [System.IO.File]::ReadAllText($logPathA) }
    $dOk = [bool]$tapD -and $sameD -and $logA.Contains('PUBLICATION_RELEASE_ALREADY_DECIDED job=' + $jobA)
    $fail += Assert-Case 'D_SECOND_TAP' $dOk ('same=' + $sameD + ' tap=' + $tapD)

    $rootB = Join-Path $main ('.pipeline-local\fixtures\dispatch-084-b-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
    [void]$roots.Add($rootB)
    $jobB = 'JOB-DISPATCH-084-VAL-B'
    $parkB = New-084Parked -Main $main -Root $rootB -JobId $jobB -DeliverableText "dispatch-084-b`n"
    $utf8b = New-Object System.Text.UTF8Encoding $false
    [System.IO.File]::WriteAllText($parkB.CandPath, "tampered`n", $utf8b)
    $offerB = Send-PublicationReleaseOffer -RepoRoot $parkB.Work -JobId $jobB
    $tapB = Invoke-ReleaseTap -Work $parkB.Work -Data ('yp:' + [string]$offerB.PublishToken) -UpdateId 21
    $decB = Test-Path -LiteralPath (Get-PublicationDecisionPath -RepoRoot $parkB.Work -JobId $jobB)
    $lifeB = [string](Get-JobIntakeRecProp (Read-JobIntakeJobRecord -RepoRoot $parkB.Work -JobId $jobB) 'lifecycle')
    $blockedCap = Join-Path (Get-GitHubResidentDispatchDir -RepoRoot $parkB.Work) ('publication-release-blocked-' + $jobB + '.capture.json')
    $blockedCount = 0
    if (Test-Path -LiteralPath $blockedCap) { $blockedCount = 1 }
    $bOk = [bool]$tapB -and -not $decB -and $lifeB -eq 'AWAITING_PUBLICATION_DECISION' -and $blockedCount -eq 1
    $fail += Assert-Case 'B_TAMPERED_DELIVERABLE' $bOk ('life=' + $lifeB + ' dec=' + $decB + ' blocked=' + $blockedCount)

    $rootC = Join-Path $main ('.pipeline-local\fixtures\dispatch-084-c-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
    [void]$roots.Add($rootC)
    $jobC = 'JOB-DISPATCH-084-VAL-C'
    $parkC = New-084Parked -Main $main -Root $rootC -JobId $jobC -DeliverableText "dispatch-084-c`n"
    $offerC = Send-PublicationReleaseOffer -RepoRoot $parkC.Work -JobId $jobC
    $tapC = Invoke-ReleaseTap -Work $parkC.Work -Data ('yd:' + [string]$offerC.DiscardToken) -UpdateId 31
    $lifeC = ''
    $recC = Read-JobIntakeJobRecord -RepoRoot $parkC.Work -JobId $jobC
    if ($null -ne $recC) { $lifeC = [string](Get-JobIntakeRecProp $recC 'lifecycle') }
    $discarded = Test-PublicationDecisionDiscarded -RepoRoot $parkC.Work -JobId $jobC
    $pubScript = Join-Path $main 'scripts\Publish-GitHubResidentReadyJob.ps1'
    $prevE = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    $pubOut = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $pubScript -RepoRoot $parkC.Work -JobId $jobC 2>&1
    $pubCode = $LASTEXITCODE
    $ErrorActionPreference = $prevE
    $pubText = (($pubOut | ForEach-Object { $_.ToString() }) -join "`n")
    $cOk = [bool]$tapC -and $discarded -and $lifeC -eq 'DISCARDED' -and $pubCode -eq 1 -and $pubText -match 'PUBLICATION_DISCARDED'
    $fail += Assert-Case 'C_REMOTE_DISCARD' $cOk ('life=' + $lifeC + ' discarded=' + $discarded + ' pub=' + $pubText)

    $rootE = Join-Path $main ('.pipeline-local\fixtures\dispatch-084-e-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
    [void]$roots.Add($rootE)
    $jobE = 'JOB-DISPATCH-084-VAL-E'
    $parkE = New-084Parked -Main $main -Root $rootE -JobId $jobE -DeliverableText "dispatch-084-e`n"
    $null = Publish-GitHubResidentReadyJobDecision -RepoRoot $parkE.Work -JobId $jobE
    $staleId = 'JOB-DISPATCH-084-STALE'
    $qDir = Get-GitHubResidentDispatchDir -RepoRoot $parkE.Work
    $queue = @{
        schema_version = 1
        items = @(@{ job_id = $staleId; status = 'terminal'; terminal_lifecycle = 'BLOCKED' })
        updated_at = (Get-Date).ToUniversalTime().ToString('o')
    }
    ($queue | ConvertTo-Json -Depth 6) | Set-Content -LiteralPath (Join-Path $qDir 'queue.json') -Encoding UTF8
    Save-ReadyRunnerState -Path (Get-ReadyRunnerStatePath -Repo $parkE.Work) -State ([ordered]@{
            version = 1; job_id = $staleId; status = 'FAILED_SAFE'; dry_run_ok = $false
            apply_result = ''; finalizer_commit = ''; report_rel = 'docs/reports/old.md'
            ready_fingerprint = 'stale'; job_sha256 = ('a' * 64); notify_ok = $false; notify_error = ''
            updated_at = ''
        })
    $runE = Invoke-084Runner -Main $main -Work $parkE.Work -ReportPath $parkE.ReportPath -JobId $jobE
    $archDir = Join-Path $parkE.Work '.pipeline-local\runner-state-archive'
    $arch = @()
    if (Test-Path -LiteralPath $archDir) {
        $arch = @(Get-ChildItem -LiteralPath $archDir -Filter ('*-' + $staleId + '.json') -File)
    }
    $nameOk = $false
    $archPath = ''
    if ($arch.Count -ge 1) {
        $archPath = $arch[0].Name
        $nameOk = $arch[0].Name -match ('^\d{8}-\d{6}-' + [regex]::Escape($staleId) + '\.json$')
    }
    $logE = ''
    $logPathE = Get-GitHubResidentDispatchLogPath -RepoRoot $parkE.Work
    if (Test-Path -LiteralPath $logPathE) { $logE = [System.IO.File]::ReadAllText($logPathE) }
    $logOk = $logE.Contains('STALE_RUNNER_STATE_ARCHIVED job=' + $staleId + ' archive=')
    $eOk = $nameOk -and $logOk -and $runE.Output -match 'RUNNER_RESULT=FINALIZED'
    $fail += Assert-Case 'E_STALE_ARCHIVED' $eOk ('name=' + $archPath + ' log=' + $logOk + ' out=' + $(if ($runE.Output.Length -gt 300) { $runE.Output.Substring(0, 300) } else { $runE.Output }))

    $rootF = Join-Path $env:TEMP ('d084-f-' + [guid]::NewGuid().ToString('n').Substring(0, 8))
    [void]$roots.Add($rootF)
    New-Item -ItemType Directory -Force -Path $rootF | Out-Null
    $jobF = 'JOB-DISPATCH-084-VAL-F'
    $otherF = 'JOB-DISPATCH-084-OTHER'
    Save-ReadyRunnerState -Path (Get-ReadyRunnerStatePath -Repo $rootF) -State ([ordered]@{
            version = 1; job_id = $otherF; status = 'APPLYING'; dry_run_ok = $true
            apply_result = ''; finalizer_commit = ''; report_rel = 'docs/reports/o.md'
            ready_fingerprint = 'x'; job_sha256 = ('b' * 64); notify_ok = $false; notify_error = ''
            updated_at = ''
        })
    $gateF = Test-JobPostApprovalRunnerGate -RepoRoot $rootF -JobId $jobF
    $rsF = Read-ReadyRunnerState -Path (Get-ReadyRunnerStatePath -Repo $rootF)
    $nonTermOk = (-not $gateF.Ok) -and [string]$gateF.Reason -eq 'STALE_RUNNER_STATE_OTHER_JOB_NON_TERMINAL' `
        -and [string]$rsF['job_id'] -eq $otherF -and [string]$rsF['status'] -eq 'APPLYING'
    Initialize-JobIntakeStore $rootF | Out-Null
    Save-JobIntakeJobRecord -RepoRoot $rootF -JobId $otherF -Rec @{ job_id = $otherF; lifecycle = 'COMPLETED' }
    $dispDirF = Join-Path $rootF '.pipeline-local\github-resident-dispatch'
    New-Item -ItemType Directory -Force -Path $dispDirF | Out-Null
    (@{ selected_job_id = $otherF } | ConvertTo-Json) | Set-Content -LiteralPath (Join-Path $dispDirF 'state.json') -Encoding UTF8
    $gateSel = Test-JobPostApprovalRunnerGate -RepoRoot $rootF -JobId $jobF
    $rsSel = Read-ReadyRunnerState -Path (Get-ReadyRunnerStatePath -Repo $rootF)
    $selOk = (-not $gateSel.Ok) -and [string]$gateSel.Reason -eq 'STALE_RUNNER_STATE_OTHER_JOB_NON_TERMINAL' `
        -and [string]$rsSel['job_id'] -eq $otherF
    $fOk = $nonTermOk -and $selOk
    $fail += Assert-Case 'F_NON_TERMINAL_BLOCKS' $fOk ('non=' + $nonTermOk + '/' + [string]$gateF.Reason + ' sel=' + $selOk + '/' + [string]$gateSel.Reason)

    $rootH = Join-Path $main ('.pipeline-local\fixtures\dispatch-084-h-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
    [void]$roots.Add($rootH)
    $jobH = 'JOB-DISPATCH-084-VAL-H'
    $parkH = New-084Parked -Main $main -Root $rootH -JobId $jobH -DeliverableText "dispatch-084-h`n"
    $offerH1 = Send-PublicationReleaseOffer -RepoRoot $parkH.Work -JobId $jobH
    $offerDir = Get-PublicationReleaseOfferDir -RepoRoot $parkH.Work
    $offerFiles1 = @(Get-ChildItem -LiteralPath $offerDir -Filter '*.json' -File)
    $capH = Join-Path (Get-GitHubResidentDispatchDir -RepoRoot $parkH.Work) ('publication-release-' + $jobH + '.capture.json')
    $capText = ''
    $capMarkup = $false
    if (Test-Path -LiteralPath $capH) {
        $capObj = Get-Content -LiteralPath $capH -Raw -Encoding UTF8 | ConvertFrom-Json
        $capText = [string]$capObj.text
        $capMarkup = [bool]$capObj.has_reply_markup
    }
    $oneOk = $offerFiles1.Count -eq 1 -and $capText.Contains($jobH) -and $capMarkup `
        -and $capText.Contains('Publish or discard this parked job from here.')
    $oldTok = [string]$offerH1.PublishToken
    $offerH2 = Send-PublicationReleaseOffer -RepoRoot $parkH.Work -JobId $jobH
    $offerFiles2 = @(Get-ChildItem -LiteralPath $offerDir -Filter '*.json' -File)
    $tapOld = Invoke-PublicationReleaseFromTelegram -RepoRoot $parkH.Work -Action 'publish' -Token $oldTok
    $decH = Test-Path -LiteralPath (Get-PublicationDecisionPath -RepoRoot $parkH.Work -JobId $jobH)
    $otherJob = 'JOB-DISPATCH-084-VAL-H2'
    $otherTok = New-PublicationReleaseToken
    $otherRec = [ordered]@{
        job_id = $otherJob; ready_fingerprint = 'f' * 64
        publish_token = $otherTok; discard_token = (New-PublicationReleaseToken)
        created_at = (Get-Date).ToUniversalTime().ToString('o')
    }
    Save-GitHubResidentDispatchJson -Path (Get-PublicationReleaseOfferPath -RepoRoot $parkH.Work -JobId $otherJob) -Object $otherRec
    $tapOther = Invoke-PublicationReleaseFromTelegram -RepoRoot $parkH.Work -Action 'publish' -Token $otherTok -SelectedJobId $jobH
    $decOther = Test-Path -LiteralPath (Get-PublicationDecisionPath -RepoRoot $parkH.Work -JobId $otherJob)
    $recH = Read-JobIntakeJobRecord -RepoRoot $parkH.Work -JobId $jobH
    $recH.lifecycle = 'COMPLETED'
    Save-JobIntakeJobRecord -RepoRoot $parkH.Work -JobId $jobH -Rec (ConvertTo-GitHubResidentDispatchHashtable $recH)
    $tapUnparked = Invoke-PublicationReleaseFromTelegram -RepoRoot $parkH.Work -Action 'publish' -Token ([string]$offerH2.PublishToken)
    $hOk = $oneOk -and $offerFiles2.Count -eq 1 -and -not [bool]$tapOld.Honored -and [string]$tapOld.Reason -eq 'RELEASE_NOT_OFFERED' `
        -and -not $decH -and -not [bool]$tapOther.Honored -and [string]$tapOther.Reason -eq 'OTHER_JOB' -and -not $decOther `
        -and -not [bool]$tapUnparked.Honored -and -not (Test-Path -LiteralPath (Get-PublicationDecisionPath -RepoRoot $parkH.Work -JobId $jobH))
    $fail += Assert-Case 'H_OFFER_BINDING' $hOk (
        'one=' + $oneOk + ' files2=' + $offerFiles2.Count + ' old=' + [string]$tapOld.Reason +
        ' other=' + [string]$tapOther.Reason + ' unparked=' + [string]$tapUnparked.Reason)

    # (g) watchdog liveness. Command line is not an input: this process is not a dispatcher.
    $env:RESIDENT_DISPATCH_SKIP_FETCH = '1'
    $env:RESIDENT_DISPATCH_RESILIENCE_NOTIFY_DRY_RUN = '1'
    function New-WdRepo([string]$Name) {
        $p = Join-Path $env:TEMP ('d084-g-' + $Name + '-' + [guid]::NewGuid().ToString('n').Substring(0, 8))
        New-Item -ItemType Directory -Force -Path $p | Out-Null
        [void]$roots.Add($p)
        return $p
    }
    function Write-WdLock([string]$Repo, [int]$ProcessId) {
        $dir = Get-GitHubResidentDispatchDir -RepoRoot $Repo
        $body = @(
            ('pid={0}' -f $ProcessId)
            ('started_at={0}' -f [datetime]::UtcNow.ToString('o'))
            ('host={0}' -f $env:COMPUTERNAME)
            'component=github-resident-dispatch'
        ) -join "`n"
        [System.IO.File]::WriteAllText((Get-GitHubResidentDispatchLockPath -RepoRoot $Repo), $body + "`n")
        return $dir
    }
    function Write-WdState([string]$Repo, [string]$UpdatedAt, [bool]$Shutdown) {
        $dir = Get-GitHubResidentDispatchDir -RepoRoot $Repo
        $st = @{
            shutdown = $Shutdown
            status = 'ACTIVE'
            reason = 'SYNC_OK'
            updated_at = $UpdatedAt
            selected_job_id = ''
        }
        Save-GitHubResidentDispatchJson -Path (Join-Path $dir 'state.json') -Object $st
    }
    function Invoke-084Watchdog([string]$Repo, [int]$Observe) {
        $wd = Join-Path $main 'scripts\Invoke-GitHubResidentDispatcherWatchdog.ps1'
        $rp = Join-Path $env:TEMP ('d084-wd-' + [guid]::NewGuid().ToString('n').Substring(0, 8) + '.txt')
        [System.IO.File]::WriteAllText($rp, '')
        $arg = '-NoProfile -ExecutionPolicy Bypass -File "' + $wd + '" -RepoRoot "' + $Repo +
            '" -ObserveSeconds ' + $Observe + ' -ResultPath "' + $rp + '"'
        $p = Start-Process -FilePath 'C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe' `
            -ArgumentList $arg -WorkingDirectory $Repo -PassThru -WindowStyle Hidden
        $deadline = [datetime]::UtcNow.AddSeconds(80)
        while (-not $p.HasExited -and [datetime]::UtcNow -lt $deadline) { Start-Sleep -Milliseconds 300 }
        if (-not $p.HasExited) { try { Stop-Process -Id $p.Id -Force } catch { } }
        $txt = ''
        if (Test-Path -LiteralPath $rp) { $txt = [System.IO.File]::ReadAllText($rp) }
        return $txt
    }
    $findSelf = @(Find-GitHubResidentDispatcherProcesses -RepoRoot $main | Where-Object { $_.Pid -eq $PID })

    $gAliveRepo = New-WdRepo 'alive'
    Write-WdLock -Repo $gAliveRepo -ProcessId $PID | Out-Null
    Write-WdState -Repo $gAliveRepo -UpdatedAt ([datetimeoffset]::UtcNow.ToString('o')) -Shutdown $false
    $outAlive = Invoke-084Watchdog -Repo $gAliveRepo -Observe 5
    $downAlive = Test-Path -LiteralPath (Join-Path (Get-GitHubResidentDispatchDir -RepoRoot $gAliveRepo) 'watchdog-down.capture.json')
    $aliveOk = $findSelf.Count -eq 0 -and $outAlive -match 'WATCHDOG_RESULT=ALIVE' `
        -and $outAlive -notmatch 'WATCHDOG_ACTION=RESTART' -and -not $downAlive

    $gHungRepo = New-WdRepo 'hung'
    Write-WdLock -Repo $gHungRepo -ProcessId $PID | Out-Null
    Write-WdState -Repo $gHungRepo -UpdatedAt ([datetimeoffset]::UtcNow.AddHours(-2).ToString('o')) -Shutdown $false
    $outHung = Invoke-084Watchdog -Repo $gHungRepo -Observe 6
    $hungOk = $outHung -match 'WATCHDOG_HUNG' -and $outHung -match 'WATCHDOG_ACTION=RESTART'

    $gDeadOff = New-WdRepo 'deadoff'
    Write-WdLock -Repo $gDeadOff -ProcessId 1 | Out-Null
    Write-WdState -Repo $gDeadOff -UpdatedAt ([datetimeoffset]::UtcNow.ToString('o')) -Shutdown $true
    $outOff = Invoke-084Watchdog -Repo $gDeadOff -Observe 5
    $offOk = $outOff -match 'WATCHDOG_RESULT=DELIBERATE_SHUTDOWN' -and $outOff -notmatch 'WATCHDOG_ACTION=RESTART'

    $gDeadOn = New-WdRepo 'deadon'
    Write-WdLock -Repo $gDeadOn -ProcessId 1 | Out-Null
    Write-WdState -Repo $gDeadOn -UpdatedAt ([datetimeoffset]::UtcNow.ToString('o')) -Shutdown $false
    $outOn = Invoke-084Watchdog -Repo $gDeadOn -Observe 8
    $onOk = $outOn -match 'WATCHDOG_ACTION=RESTART' -and $outOn -notmatch 'WATCHDOG_RESULT=DELIBERATE_SHUTDOWN'

    $gOk = $aliveOk -and $hungOk -and $offOk -and $onOk
    $fail += Assert-Case 'G_WATCHDOG_LIVENESS' $gOk (
        'alive=' + $aliveOk + ' hung=' + $hungOk + ' shut=' + $offOk + ' restart=' + $onOk +
        ' aliveOut=' + ($(if ($outAlive.Length -gt 180) { $outAlive.Substring(0, 180) } else { $outAlive }) -replace "`r?`n", ' | ') +
        ' hungOut=' + ($(if ($outHung.Length -gt 180) { $outHung.Substring(0, 180) } else { $outHung }) -replace "`r?`n", ' | '))

    if ($fail -eq 0) { Write-Val 'DISPATCH_084_VALIDATION=PASS' }
    else { Write-Val ("DISPATCH_084_VALIDATION=FAIL count={0}" -f $fail) }
    exit $fail
}
finally {
    Remove-Item Env:RESIDENT_DISPATCH_SKIP_FETCH -ErrorAction SilentlyContinue
    foreach ($r in @($roots)) {
        if ([string]::IsNullOrWhiteSpace($r)) { continue }
        try { Remove-Item -LiteralPath $r -Recurse -Force -ErrorAction SilentlyContinue } catch { }
    }
}
