<#
.SYNOPSIS
  DISPATCH-085/086: the resident cycle hears a release tap after the continuation has exited.
  DISPATCH-086: this process loads only the files Start-GitHubResidentDispatcher.ps1 loads.
  DISPATCH-087: (h1) and (h2) run the continuation selected receive in its own process.
  DISPATCH-088: (i)-(o) record release coordinates and remove the keyboard after a decision.
#>
[CmdletBinding()]
param([string]$RepoRoot = '')

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$here = Split-Path -Parent $PSCommandPath
# Resident dispatcher load set, in Start-GitHubResidentDispatcher.ps1 order.
# GitHubResidentDispatchCommon.ps1 also dot-sources PublicationDecisionCommon.ps1 when that file is present.
$script:Dispatch085HarnessLoadSet = @(
    'RepoBindingCommon.ps1',
    'ApprovalGateCommon.ps1',
    'PipelineFinalizerCommon.ps1',
    'PipelineControlPlaneHostCommon.ps1',
    'SingleJobExecutionScopeCommon.ps1',
    'JobIntakeCommon.ps1',
    'AgentAdapterCommon.ps1',
    'AgentTaskBridgeCommon.ps1',
    'GitHubResidentDispatchCommon.ps1'
)
foreach ($loadName in $script:Dispatch085HarnessLoadSet) {
    $loadPath = Join-Path $here $loadName
    if ($loadName -eq 'RepoBindingCommon.ps1' -and -not (Test-Path -LiteralPath $loadPath)) { continue }
    . $loadPath
}

$script:GitHubResidentDispatchSkipFetch = $true
$script:GitHubResidentDispatchTrustOverride = $true
$script:GitHubResidentDispatchLifecycleNotifyDryRun = $true
$script:GitHubResidentDispatchExecGateNotifyDryRun = $true
$env:RESIDENT_DISPATCH_LIFECYCLE_NOTIFY_DRY_RUN = '1'
$env:RESIDENT_DISPATCH_SKIP_FETCH = '1'
$script:ReleaseKeyboardCalls = New-Object System.Collections.Generic.List[object]
$script:ReleaseKeyboardFail = $false
$script:GitHubResidentDispatchReleaseKeyboardInvoker = {
    param($RepoRoot, $JobId, $ChatId, $MessageId, $Markup)
    $script:ReleaseKeyboardCalls.Add([pscustomobject]@{
            JobId = [string]$JobId
            ChatId = [string]$ChatId
            MessageId = [string]$MessageId
            Markup = [string]$Markup
        })
    if ($script:ReleaseKeyboardFail) {
        return [pscustomobject]@{ Ok = $false; Reason = 'API_ERROR' }
    }
    return [pscustomobject]@{ Ok = $true; Reason = '' }
}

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

function Initialize-085Fixture([string]$Root) {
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
    $null = Invoke-FixGit -Repo $work -GitArgs @('config', 'core.autocrlf', 'false')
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

function Copy-085Scripts([string]$MainRepo, [string]$Work) {
    $names = @(
        'RepoBindingCommon.ps1',
        'ApprovalGateCommon.ps1',
        'PipelineFinalizerCommon.ps1',
        'ReadyFinalizerRunnerCommon.ps1',
        'PublicationDecisionCommon.ps1',
        'JobIntakeCommon.ps1',
        'Invoke-PipelineFinalizer.ps1',
        'Invoke-ReadyFinalizerRunner.ps1'
    )
    foreach ($n in $names) {
        Copy-Item -LiteralPath (Join-Path $MainRepo ("scripts\" + $n)) `
            -Destination (Join-Path $Work ("scripts\" + $n)) -Force
    }
}

function Write-085Job([string]$Work, [string]$JobId) {
    $path = Join-Path $Work ("jobs\inbox\" + $JobId + '.md')
    $body = @(
        '---'
        ("job_id: {0}" -f $JobId)
        'created_at: 2026-12-18T00:00:00+09:00'
        'created_by: alpha'
        'target_agent: gamma'
        'type: implementation_poc'
        '---'
        ''
        '# Summary'
        ''
        'DISPATCH-085 validation job.'
        ''
    ) -join "`n"
    $utf8 = New-Object System.Text.UTF8Encoding $false
    [System.IO.File]::WriteAllText($path, $body, $utf8)
}

function Write-085Ready {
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

function Commit-085Base([string]$Work) {
    $null = Invoke-FixGit -Repo $Work -GitArgs @(
        '-c', 'user.name=Dispatch085Fixture', '-c', 'user.email=dispatch085@example.invalid',
        'add', '--', 'README.md', '.gitignore', 'scripts', 'jobs'
    )
    $null = Invoke-FixGit -Repo $Work -GitArgs @(
        '-c', 'user.name=Dispatch085Fixture', '-c', 'user.email=dispatch085@example.invalid',
        'commit', '-m', 'fixture base'
    )
    $head = Invoke-FixGit -Repo $Work -GitArgs @('rev-parse', 'HEAD')
    $null = Invoke-FixGit -Repo $Work -GitArgs @('push', '-u', 'origin', 'main')
    return $head
}

function New-085Parked {
    param([string]$Main, [string]$Root, [string]$JobId, [string]$DeliverableText)
    $fx = Initialize-085Fixture -Root $Root
    $w = $fx.Work
    Copy-085Scripts -MainRepo $Main -Work $w
    Write-085Job -Work $w -JobId $JobId
    $head = Commit-085Base -Work $w
    $reportRel = 'docs/reports/dispatch-085.md'
    $candRel = 'scripts/dispatch-085-cand.txt'
    $candPath = Join-Path $w ($candRel -replace '/', '\')
    $utf8 = New-Object System.Text.UTF8Encoding $false
    [System.IO.File]::WriteAllText($candPath, $DeliverableText, $utf8)
    $reportPath = Join-Path $w ($reportRel -replace '/', '\')
    Write-085Ready -Path $reportPath -JobId $JobId -Workspace (Get-FinalizerNormalizedPath $w) -BaseSha $head `
        -AllowPaths @($reportRel, $candRel) -CommitMessage ('Finalize {0}.' -f $JobId)
    $live = Get-LiveJobInboxSha256 -RepoRoot $w -JobId $JobId
    if (-not $live.Ok) { throw ('LIVE_JOB_FAIL ' + $live.Reason) }
    $blobSha = Get-GitHubResidentDispatchJobContentShaAtRef -RepoRoot $w -Ref $head -JobId $JobId
    if (-not $blobSha.Ok) { throw ('BLOB_JOB_FAIL ' + $blobSha.Reason) }
    if ($blobSha.Sha256 -ne ([string]$live.Sha256).ToLowerInvariant()) {
        throw ('BLOB_LIVE_SHA_MISMATCH blob=' + $blobSha.Sha256 + ' live=' + $live.Sha256)
    }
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
        job_id                                = $JobId
        content_sha256                        = ([string]$live.Sha256).ToLowerInvariant()
        lifecycle                             = 'AWAITING_PUBLICATION_DECISION'
        post_approval_report_rel              = $reportRel
        post_approval_ready_fingerprint       = $fp
        post_approval_deliverable_fingerprint = $deliv
        post_approval_parked_at               = (Get-Date).ToString('o')
    }
    $st = New-EmptyApprovalState
    Set-ApprovalJob -State $st -JobId $JobId -Fields @{
        status       = 'APPROVED'
        decision     = 'approve'
        used         = $true
        job_sha256   = ([string]$live.Sha256).ToLowerInvariant()
        path         = ('jobs/inbox/{0}.md' -f $JobId)
        target_agent = 'gamma'
        type         = 'implementation_poc'
    }
    Save-ApprovalState -Path (Get-ApprovalStatePath -Repo $w) -State $st
    return [pscustomobject]@{
        Work = $w; Root = $Root; JobId = $JobId; ReportPath = $reportPath; ReportRel = $reportRel
        CandPath = $candPath; CandRel = $candRel; Fingerprint = $fp; DeliverableFingerprint = $deliv
        Sha = ([string]$live.Sha256).ToLowerInvariant(); Base = $head
    }
}

function New-ReleaseUpdate([string]$Data, [int]$UpdateId) {
    $chat = [string](Get-PipelineEnvValue -Name 'TELEGRAM_CHAT_ID')
    $user = [string](Get-PipelineEnvValue -Name 'TELEGRAM_ALLOWED_USER_ID')
    if ([string]::IsNullOrWhiteSpace($user)) { $user = $chat }
    return [pscustomobject]@{
        update_id = $UpdateId
        callback_query = [pscustomobject]@{
            id = ('cq-' + $UpdateId)
            data = $Data
            from = [pscustomobject]@{ id = $user }
            message = [pscustomobject]@{ chat = [pscustomobject]@{ id = $chat }; message_id = $UpdateId; text = 'parked' }
        }
    }
}

function Set-ReleasePoll([object[]]$Updates) {
    $script:Dispatch085ReleaseUpdates = @($Updates)
    $script:GitHubResidentDispatchTelegramPollInvoker = {
        param($RepoRoot, $Offset)
        return [pscustomobject]@{ Ok = $true; Reason = 'FIXTURE_CHANNEL'; Updates = @($script:Dispatch085ReleaseUpdates) }
    }
}

function Set-ReleaseSendStub([int64]$ChatId, [int64]$MessageId) {
    $env:RELEASE_NOTICE_SEND_RESULT_JSON = ('{{"ok":true,"result":{{"message_id":{0},"chat":{{"id":{1}}}}}}}' -f $MessageId, $ChatId)
}

function Clear-ReleaseSendStub {
    Remove-Item Env:\RELEASE_NOTICE_SEND_RESULT_JSON -ErrorAction SilentlyContinue
}

function Get-ReleaseEdits([string]$JobId) {
    return @($script:ReleaseKeyboardCalls | Where-Object { [string]$_.JobId -eq $JobId })
}

function Assert-ContinuationExited([string]$Work, [string]$JobId, [string]$Sha) {
    # The host exits with SINGLE_JOB_STOP_DISPATCH when this gate says the parked job is terminal.
    # No continuation process is started. The tap is delivered only after this returns Ok.
    $set = Set-SingleJobExecutionScope -JobId $JobId -ExpectedLiveContentHash $Sha.ToUpperInvariant() -MaxRuntimeSec 14400
    if (-not [bool]$set.Ok) {
        return [pscustomobject]@{ Ok = $false; Line = ''; Detail = [string]$set.Reason }
    }
    $gate = Update-SingleJobExecutionScopeDispatchGate -RepoRoot $Work
    $line = ('SINGLE_JOB_STOP_DISPATCH=True reason={0}' -f [string]$gate.Reason)
    $state = Read-GitHubResidentDispatchState -RepoRoot $Work
    $childPid = 0
    try { $childPid = [int](Get-GitHubResidentDispatchProp $state 'selected_child_pid' 0) } catch { $childPid = 0 }
    $ok = [bool]$gate.Stop -and [string]$gate.Reason -eq 'TERMINAL_AWAITING_PUBLICATION_DECISION' -and $childPid -le 0
    return [pscustomobject]@{ Ok = $ok; Line = $line; ChildPid = $childPid; Detail = [string]$gate.Reason }
}

function Enable-085Dispatcher([string]$Work, [string]$JobId, [string]$Sha, [string]$OriginSha) {
    $act = Initialize-GitHubResidentDispatchActivation -RepoRoot $Work
    if (-not [bool]$act.Ok) { throw ('ACTIVATE_FAIL ' + $act.Reason) }
    $q = Read-GitHubResidentDispatchQueue -RepoRoot $Work
    $added = Add-GitHubResidentDispatchQueueItem -Queue $q -JobId $JobId -ContentSha256 $Sha `
        -OriginSha $OriginSha -EnqueueReason 'POST_BASELINE_INTERVAL'
    $q2 = Update-GitHubResidentDispatchQueueItemFields -Queue $added.Queue -JobId $JobId -ContentSha256 $Sha -Set @{
        status             = 'parked'
        observed_lifecycle = 'AWAITING_PUBLICATION_DECISION'
    }
    Save-GitHubResidentDispatchQueue -RepoRoot $Work -Queue $q2
}

function Write-FinalizeHost([string]$Root) {
    $path = Join-Path $Root 'finalize-host.ps1'
    $text = @'
param(
    [string]$Mode = "Watch",
    [string]$RepoRoot = "",
    [string]$SingleJobId = "",
    [string]$ExpectedLiveContentHash = "",
    [int]$SingleJobMaxRuntimeSec = 14400,
    [switch]$SingleJobApprovalWait
)
$ErrorActionPreference = "Stop"
. (Join-Path $RepoRoot "scripts\JobIntakeCommon.ps1")
$rec = Read-JobIntakeJobRecord -RepoRoot $RepoRoot -JobId $SingleJobId
$rel = [string](Get-JobIntakeRecProp $rec "post_approval_report_rel")
$report = Join-Path $RepoRoot ($rel -replace "/","\")
& powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $RepoRoot "scripts\Invoke-ReadyFinalizerRunner.ps1") -RepoRoot $RepoRoot -ReportPath $report -ExpectedJobId $SingleJobId -SkipTelegram
exit $LASTEXITCODE
'@
    $utf8 = New-Object System.Text.UTF8Encoding $true
    [System.IO.File]::WriteAllText($path, $text, $utf8)
    return $path
}

function Get-085RunnerStatePath([string]$Work) {
    return (Join-Path $Work '.pipeline-local\ready-finalizer-runner-state.json')
}

function Read-085RunnerState([string]$Path) {
    if (-not (Test-Path -LiteralPath $Path)) { return $null }
    $raw = Get-Content -LiteralPath $Path -Raw -Encoding UTF8
    if ([string]::IsNullOrWhiteSpace($raw)) { return $null }
    return ($raw | ConvertFrom-Json)
}

function Wait-RunnerFinalized([string]$Work, [string]$JobId, [int]$Seconds = 90) {
    $path = Get-085RunnerStatePath -Work $Work
    $deadline = (Get-Date).AddSeconds($Seconds)
    while ((Get-Date) -lt $deadline) {
        $st = Read-085RunnerState -Path $path
        if ($null -ne $st -and [string]$st.job_id -eq $JobId -and [string]$st.status -eq 'FINALIZED') { return $true }
        Start-Sleep -Seconds 2
    }
    return $false
}

function Write-085SelectedReceiveHost([string]$Root) {
    $path = Join-Path $Root 'selected-receive-host.ps1'
    $text = @'
param(
    [string]$RepoRoot = "",
    [string]$ScriptsDir = "",
    [string]$JobId = "",
    [string]$ExpectedHash = "",
    [string]$UpdatePath = ""
)
$ErrorActionPreference = "Stop"
$targetRepo = $RepoRoot
$targetJob = $JobId
$targetHash = $ExpectedHash
$targetUpdate = $UpdatePath
. (Join-Path $ScriptsDir "Receive-TelegramApprovals.ps1") -FunctionsOnly
$statePath = Get-ApprovalStatePath -Repo $targetRepo
$state = Read-ApprovalState -Path $statePath
$before = [int64]$state.telegram_offset
$update = Get-Content -LiteralPath $targetUpdate -Raw -Encoding UTF8 | ConvertFrom-Json
$uid = [int64]$update.update_id
$apply = Invoke-SelectedApprovalReceiveBatch -State $state -StatePath $statePath -RepoRoot $targetRepo `
    -SelectedJobId $targetJob -ExpectedHash $targetHash -Updates @($update) `
    -ExpectedChatId "" -AllowedUserId "" -Token "fixture" -DoAnswer:$false `
    -ResolveLiveSha { param($Id) return "" }
$afterState = Read-ApprovalState -Path $statePath
$after = [int64]$afterState.telegram_offset
Write-Output ("SELECTED_RECEIVE before={0} after={1} update={2} ok={3} saved={4} reason={5}" -f `
        $before, $after, $uid, [bool]$apply.Ok, [bool]$apply.Saved, [string]$apply.Reason)
exit 0
'@
    $utf8 = New-Object System.Text.UTF8Encoding $true
    [System.IO.File]::WriteAllText($path, $text, $utf8)
    return $path
}

function Invoke-085WindowReceive {
    param(
        [string]$Main, [string]$Root, [string]$Work, [string]$JobId,
        [string]$Sha, [string]$Data, [int]$UpdateId
    )
    $hostPath = Write-085SelectedReceiveHost -Root $Root
    $updatePath = Join-Path $Root 'release-update.json'
    $utf8 = New-Object System.Text.UTF8Encoding $false
    $update = New-ReleaseUpdate -Data $Data -UpdateId $UpdateId
    [System.IO.File]::WriteAllText($updatePath, ($update | ConvertTo-Json -Depth 6 -Compress), $utf8)
    $statePath = Get-ApprovalStatePath -Repo $Work
    $st = Read-ApprovalState -Path $statePath
    $st['telegram_offset'] = [int64]$UpdateId
    Save-ApprovalState -Path $statePath -State $st
    $scripts = Join-Path $Main 'scripts'
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    $out = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $hostPath `
        -RepoRoot $Work -ScriptsDir $scripts -JobId $JobId -ExpectedHash $Sha -UpdatePath $updatePath 2>&1
    $code = $LASTEXITCODE
    $ErrorActionPreference = $prev
    $text = (($out | ForEach-Object { $_.ToString() }) -join "`n")
    $after = [int64]((Read-ApprovalState -Path $statePath)['telegram_offset'])
    return [pscustomobject]@{
        ExitCode = [int]$code; Output = $text; OffsetAfter = $after; UpdateId = [int64]$UpdateId
    }
}

function Read-DispatchLog([string]$Work) {
    $p = Get-GitHubResidentDispatchLogPath -RepoRoot $Work
    if (-not (Test-Path -LiteralPath $p)) { return '' }
    return [System.IO.File]::ReadAllText($p)
}

function Assert-Case([string]$Name, [bool]$Ok, [string]$Detail) {
    if ($Ok) { Write-Val ("VAL_085_{0}=PASS" -f $Name); return 0 }
    $d = ($Detail -replace "`r?`n", ' | ')
    if ($d.Length -gt 800) { $d = $d.Substring(0, 800) }
    Write-Val ("VAL_085_{0}=FAIL detail={1}" -f $Name, $d)
    return 1
}

$roots = New-Object System.Collections.Generic.List[string]
$fail = 0
try {
    $main = Get-MainRepo -Hint $RepoRoot
    Write-Val 'DISPATCH_085_VALIDATION=START'
    Write-Val 'DISPATCH_085_POSTURE=tap is delivered only after SINGLE_JOB_STOP_DISPATCH, through the resident getUpdates consumer'
    foreach ($loadName in $script:Dispatch085HarnessLoadSet) {
        Write-Val ('DISPATCH_085_LOAD_FILE=' + $loadName)
    }
    Write-Val 'DISPATCH_085_LOAD_FILE=PublicationDecisionCommon.ps1'
    $parserReady = [bool](Get-Command Parse-PublicationReleaseCallback -ErrorAction SilentlyContinue)
    $receiverNotPreloaded = -not [bool](Get-Command Process-CallbackUpdate -ErrorAction SilentlyContinue)
    Write-Val ('DISPATCH_085_PARSER_IN_LOAD_SET=' + $parserReady)
    Write-Val ('DISPATCH_085_RECEIVER_NOT_PRELOADED=' + $receiverNotPreloaded)

    # (a) continuation exited, then Publish tap, resident cycle, FINALIZED
    $rootA = Join-Path $main ('.pipeline-local\fixtures\dispatch-085-a-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
    [void]$roots.Add($rootA)
    $jobA = 'JOB-DISPATCH-085-VAL-A'
    $parkA = New-085Parked -Main $main -Root $rootA -JobId $jobA -DeliverableText "dispatch-085-a`n"
    Enable-085Dispatcher -Work $parkA.Work -JobId $jobA -Sha $parkA.Sha -OriginSha $parkA.Base
    $postA = Assert-ContinuationExited -Work $parkA.Work -JobId $jobA -Sha $parkA.Sha
    $offerA = Send-PublicationReleaseOffer -RepoRoot $parkA.Work -JobId $jobA
    Set-ReleasePoll -Updates @((New-ReleaseUpdate -Data ('yp:' + [string]$offerA.PublishToken) -UpdateId 11))
    $script:GitHubResidentDispatchHostScriptOverride = Write-FinalizeHost -Root $rootA
    $cycleA = Invoke-GitHubResidentDispatchCycle -RepoRoot $parkA.Work
    $finA = Wait-RunnerFinalized -Work $parkA.Work -JobId $jobA
    $decA = $null
    $decPathA = Get-PublicationDecisionPath -RepoRoot $parkA.Work -JobId $jobA
    if (Test-Path -LiteralPath $decPathA) { $decA = Get-Content -LiteralPath $decPathA -Raw -Encoding UTF8 | ConvertFrom-Json }
    $srcA = ''; $decJobA = ''
    if ($null -ne $decA) { $srcA = [string]$decA.decision_source; $decJobA = [string]$decA.job_id }
    $logA = Read-DispatchLog -Work $parkA.Work
    $aOk = [bool]$postA.Ok -and [bool]$offerA.Ok -and $srcA -eq 'telegram' -and $decJobA -eq $jobA `
        -and $logA.Contains('PUBLICATION_RELAUNCH job=' + $jobA) -and $finA `
        -and $logA.Contains('PARKED_RELEASE_RECEIVE')
    $runnerSt = ''
    $runnerPathA = Get-085RunnerStatePath -Work $parkA.Work
    $rst = Read-085RunnerState -Path $runnerPathA
    if ($null -ne $rst) {
        $runnerSt = [string]$rst.status + '/' + [string]$rst.job_id
    }
    $selExtra = ''
    if ($null -ne $cycleA.PSObject.Properties['LiveSha']) { $selExtra = ' live=' + [string]$cycleA.LiveSha }
    if ($null -ne $cycleA.PSObject.Properties['Expected']) { $selExtra += ' expected=' + [string]$cycleA.Expected }
    if ($null -ne $cycleA.PSObject.Properties['GateReason']) { $selExtra += ' gate=' + [string]$cycleA.GateReason }
    $fail += Assert-Case 'A_PUBLISH_AFTER_EXIT' $aOk (
        'posture=' + $postA.Line + ' src=' + $srcA + ' fin=' + $finA + ' runner=' + $runnerSt + ' cycle=' + [string]$cycleA.Reason + $selExtra)

    # (e) second tap after a decision exists: the resident step does not write again
    $rootE = Join-Path $main ('.pipeline-local\fixtures\dispatch-085-e-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
    [void]$roots.Add($rootE)
    $jobE = 'JOB-DISPATCH-085-VAL-E'
    $parkE = New-085Parked -Main $main -Root $rootE -JobId $jobE -DeliverableText "dispatch-085-e`n"
    Enable-085Dispatcher -Work $parkE.Work -JobId $jobE -Sha $parkE.Sha -OriginSha $parkE.Base
    $offerE = Send-PublicationReleaseOffer -RepoRoot $parkE.Work -JobId $jobE
    Set-ReleasePoll -Updates @((New-ReleaseUpdate -Data ('yp:' + [string]$offerE.PublishToken) -UpdateId 51))
    $null = Invoke-GitHubResidentDispatchParkedReleaseReceive -RepoRoot $parkE.Work
    $decPathE = Get-PublicationDecisionPath -RepoRoot $parkE.Work -JobId $jobE
    $beforeE = [System.IO.File]::ReadAllBytes($decPathE)
    Set-ReleasePoll -Updates @((New-ReleaseUpdate -Data ('yp:' + [string]$offerE.PublishToken) -UpdateId 52))
    $recvE = Invoke-GitHubResidentDispatchParkedReleaseReceive -RepoRoot $parkE.Work
    $afterE = [System.IO.File]::ReadAllBytes($decPathE)
    $sameE = ($beforeE.Length -eq $afterE.Length)
    if ($sameE) { for ($i = 0; $i -lt $beforeE.Length; $i++) { if ($beforeE[$i] -ne $afterE[$i]) { $sameE = $false; break } } }
    $logE = Read-DispatchLog -Work $parkE.Work
    $eOk = $sameE -and $logE.Contains('PUBLICATION_RELEASE_ALREADY_DECIDED job=' + $jobE) -and [int]$recvE.Consumed -eq 1
    $fail += Assert-Case 'E_SECOND_TAP' $eOk ('same=' + $sameE + ' consumed=' + [string]$recvE.Consumed)

    # (b) Discard after exit, then local Publish refuses
    $rootB = Join-Path $main ('.pipeline-local\fixtures\dispatch-085-b-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
    [void]$roots.Add($rootB)
    $jobB = 'JOB-DISPATCH-085-VAL-B'
    $parkB = New-085Parked -Main $main -Root $rootB -JobId $jobB -DeliverableText "dispatch-085-b`n"
    Enable-085Dispatcher -Work $parkB.Work -JobId $jobB -Sha $parkB.Sha -OriginSha $parkB.Base
    $postB = Assert-ContinuationExited -Work $parkB.Work -JobId $jobB -Sha $parkB.Sha
    $offerB = Send-PublicationReleaseOffer -RepoRoot $parkB.Work -JobId $jobB
    Set-ReleasePoll -Updates @((New-ReleaseUpdate -Data ('yd:' + [string]$offerB.DiscardToken) -UpdateId 21))
    $script:GitHubResidentDispatchHostScriptOverride = ''
    $null = Invoke-GitHubResidentDispatchCycle -RepoRoot $parkB.Work
    $lifeB = [string](Get-JobIntakeRecProp (Read-JobIntakeJobRecord -RepoRoot $parkB.Work -JobId $jobB) 'lifecycle')
    $discardedB = Test-PublicationDecisionDiscarded -RepoRoot $parkB.Work -JobId $jobB
    $pubScript = Join-Path $main 'scripts\Publish-GitHubResidentReadyJob.ps1'
    $prevE = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    $pubOut = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $pubScript -RepoRoot $parkB.Work -JobId $jobB 2>&1
    $pubCode = $LASTEXITCODE
    $ErrorActionPreference = $prevE
    $pubText = (($pubOut | ForEach-Object { $_.ToString() }) -join "`n")
    $bOk = [bool]$postB.Ok -and $lifeB -eq 'DISCARDED' -and $discardedB -and $pubCode -eq 1 -and $pubText -match 'PUBLICATION_DISCARDED'
    $fail += Assert-Case 'B_DISCARD_AFTER_EXIT' $bOk ('posture=' + $postB.Line + ' life=' + $lifeB + ' pub=' + $pubText)

    # (c) tampered deliverable, tap after exit
    $rootC = Join-Path $main ('.pipeline-local\fixtures\dispatch-085-c-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
    [void]$roots.Add($rootC)
    $jobC = 'JOB-DISPATCH-085-VAL-C'
    $parkC = New-085Parked -Main $main -Root $rootC -JobId $jobC -DeliverableText "dispatch-085-c`n"
    $utf8c = New-Object System.Text.UTF8Encoding $false
    [System.IO.File]::WriteAllText($parkC.CandPath, "tampered`n", $utf8c)
    Enable-085Dispatcher -Work $parkC.Work -JobId $jobC -Sha $parkC.Sha -OriginSha $parkC.Base
    $postC = Assert-ContinuationExited -Work $parkC.Work -JobId $jobC -Sha $parkC.Sha
    $offerC = Send-PublicationReleaseOffer -RepoRoot $parkC.Work -JobId $jobC
    Set-ReleasePoll -Updates @((New-ReleaseUpdate -Data ('yp:' + [string]$offerC.PublishToken) -UpdateId 31))
    $null = Invoke-GitHubResidentDispatchCycle -RepoRoot $parkC.Work
    $decC = Test-Path -LiteralPath (Get-PublicationDecisionPath -RepoRoot $parkC.Work -JobId $jobC)
    $lifeC = [string](Get-JobIntakeRecProp (Read-JobIntakeJobRecord -RepoRoot $parkC.Work -JobId $jobC) 'lifecycle')
    $blockedCap = Join-Path (Get-GitHubResidentDispatchDir -RepoRoot $parkC.Work) ('publication-release-blocked-' + $jobC + '.capture.json')
    $logC = Read-DispatchLog -Work $parkC.Work
    $cOk = [bool]$postC.Ok -and -not $decC -and $lifeC -eq 'AWAITING_PUBLICATION_DECISION' `
        -and (Test-Path -LiteralPath $blockedCap) -and -not $logC.Contains('PUBLICATION_RELAUNCH job=' + $jobC)
    $fail += Assert-Case 'C_TAMPERED_AFTER_EXIT' $cOk ('posture=' + $postC.Line + ' life=' + $lifeC + ' dec=' + $decC)

    # (d) other job, superseded offer, unparked
    $rootD = Join-Path $main ('.pipeline-local\fixtures\dispatch-085-d-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
    [void]$roots.Add($rootD)
    $jobD = 'JOB-DISPATCH-085-VAL-D'
    $parkD = New-085Parked -Main $main -Root $rootD -JobId $jobD -DeliverableText "dispatch-085-d`n"
    Enable-085Dispatcher -Work $parkD.Work -JobId $jobD -Sha $parkD.Sha -OriginSha $parkD.Base
    $offerD1 = Send-PublicationReleaseOffer -RepoRoot $parkD.Work -JobId $jobD
    $oldTok = [string]$offerD1.PublishToken
    $offerD2 = Send-PublicationReleaseOffer -RepoRoot $parkD.Work -JobId $jobD
    $otherJob = 'JOB-DISPATCH-085-VAL-OTHER'
    $otherTok = New-PublicationReleaseToken
    $otherRec = [ordered]@{
        job_id = $otherJob; ready_fingerprint = $parkD.Fingerprint
        publish_token = $otherTok; discard_token = (New-PublicationReleaseToken)
        created_at = (Get-Date).ToUniversalTime().ToString('o')
    }
    Save-GitHubResidentDispatchJson -Path (Get-PublicationReleaseOfferPath -RepoRoot $parkD.Work -JobId $otherJob) -Object $otherRec
    Set-ReleasePoll -Updates @(
        (New-ReleaseUpdate -Data ('yp:' + $oldTok) -UpdateId 41),
        (New-ReleaseUpdate -Data ('yp:' + $otherTok) -UpdateId 42)
    )
    $recvD = Invoke-GitHubResidentDispatchParkedReleaseReceive -RepoRoot $parkD.Work
    $decD = Test-Path -LiteralPath (Get-PublicationDecisionPath -RepoRoot $parkD.Work -JobId $jobD)
    $logD = Read-DispatchLog -Work $parkD.Work
    # Unpark, then a live token must not be honored.
    $recD = Read-JobIntakeJobRecord -RepoRoot $parkD.Work -JobId $jobD
    $recDh = @{}
    foreach ($p in @($recD.PSObject.Properties)) { $recDh[$p.Name] = $p.Value }
    $recDh['lifecycle'] = 'COMPLETED'
    Save-JobIntakeJobRecord -RepoRoot $parkD.Work -JobId $jobD -Rec $recDh
    $qD = Read-GitHubResidentDispatchQueue -RepoRoot $parkD.Work
    $qD2 = Update-GitHubResidentDispatchQueueItemFields -Queue $qD -JobId $jobD -ContentSha256 $parkD.Sha -Set @{
        status = 'terminal'; terminal_lifecycle = 'COMPLETED'
    }
    Save-GitHubResidentDispatchQueue -RepoRoot $parkD.Work -Queue $qD2
    Set-ReleasePoll -Updates @((New-ReleaseUpdate -Data ('yp:' + [string]$offerD2.PublishToken) -UpdateId 43))
    $recvUn = Invoke-GitHubResidentDispatchParkedReleaseReceive -RepoRoot $parkD.Work
    $dOk = -not $decD -and [int]$recvD.Consumed -eq 2 -and $logD.Contains('PUBLICATION_RELEASE_NOT_HONORED job=' + $otherJob) `
        -and [string]$recvUn.Reason -eq 'NO_PARKED_JOB' -and [int]$recvUn.Consumed -eq 0
    $fail += Assert-Case 'D_NOT_HONORED' $dOk (
        'dec=' + $decD + ' consumed=' + [string]$recvD.Consumed + ' unparked=' + [string]$recvUn.Reason)

    # (f) no tap: two cycles change nothing, sync stays SYNC_OK
    $rootF = Join-Path $main ('.pipeline-local\fixtures\dispatch-085-f-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
    [void]$roots.Add($rootF)
    $jobF = 'JOB-DISPATCH-085-VAL-F'
    $parkF = New-085Parked -Main $main -Root $rootF -JobId $jobF -DeliverableText "dispatch-085-f`n"
    Enable-085Dispatcher -Work $parkF.Work -JobId $jobF -Sha $parkF.Sha -OriginSha $parkF.Base
    $null = Send-PublicationReleaseOffer -RepoRoot $parkF.Work -JobId $jobF
    Set-ReleasePoll -Updates @()
    $script:GitHubResidentDispatchHostScriptOverride = ''
    $c1 = Invoke-GitHubResidentDispatchCycle -RepoRoot $parkF.Work
    $c2 = Invoke-GitHubResidentDispatchCycle -RepoRoot $parkF.Work
    $decF = Test-Path -LiteralPath (Get-PublicationDecisionPath -RepoRoot $parkF.Work -JobId $jobF)
    $logF = Read-DispatchLog -Work $parkF.Work
    $sync1 = ''; $sync2 = ''
    if ($null -ne $c1.Sync) { $sync1 = [string]$c1.Sync.Reason }
    if ($null -ne $c2.Sync) { $sync2 = [string]$c2.Sync.Reason }
    $fOk = -not $decF -and -not $logF.Contains('PUBLICATION_RELAUNCH') -and $sync1 -eq 'SYNC_OK' -and $sync2 -eq 'SYNC_OK' `
        -and [int]$c1.Release.Consumed -eq 0 -and [int]$c2.Release.Consumed -eq 0
    $fail += Assert-Case 'F_NO_TAP' $fOk ('sync=' + $sync1 + '/' + $sync2 + ' dec=' + $decF + ' cycle=' + [string]$c1.Reason)

    # (g) same park posture as (a), under the resident load set only. The harness did not load Receive.
    $rootG = Join-Path $main ('.pipeline-local\fixtures\dispatch-085-g-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
    [void]$roots.Add($rootG)
    $jobG = 'JOB-DISPATCH-085-VAL-G'
    $parkG = New-085Parked -Main $main -Root $rootG -JobId $jobG -DeliverableText "dispatch-085-g`n"
    Enable-085Dispatcher -Work $parkG.Work -JobId $jobG -Sha $parkG.Sha -OriginSha $parkG.Base
    $postG = Assert-ContinuationExited -Work $parkG.Work -JobId $jobG -Sha $parkG.Sha
    $offerG = Send-PublicationReleaseOffer -RepoRoot $parkG.Work -JobId $jobG
    Set-ReleasePoll -Updates @((New-ReleaseUpdate -Data ('yp:' + [string]$offerG.PublishToken) -UpdateId 71))
    $script:GitHubResidentDispatchHostScriptOverride = Write-FinalizeHost -Root $rootG
    $cycleG = Invoke-GitHubResidentDispatchCycle -RepoRoot $parkG.Work
    $finG = Wait-RunnerFinalized -Work $parkG.Work -JobId $jobG
    $decG = $null
    $decPathG = Get-PublicationDecisionPath -RepoRoot $parkG.Work -JobId $jobG
    if (Test-Path -LiteralPath $decPathG) { $decG = Get-Content -LiteralPath $decPathG -Raw -Encoding UTF8 | ConvertFrom-Json }
    $srcG = ''
    if ($null -ne $decG) { $srcG = [string]$decG.decision_source }
    $logG = Read-DispatchLog -Work $parkG.Work
    $gOk = $parserReady -and $receiverNotPreloaded -and [bool]$postG.Ok -and [bool]$offerG.Ok `
        -and $srcG -eq 'telegram' -and $finG -and $logG.Contains('PUBLICATION_RELAUNCH job=' + $jobG) `
        -and $logG.Contains('PARKED_RELEASE_RECEIVE')
    $fail += Assert-Case 'G_LOAD_SET_CLOSURE' $gOk (
        'parser=' + $parserReady + ' receiver_not_preloaded=' + $receiverNotPreloaded + ' posture=' + $postG.Line + ' src=' + $srcG + ' fin=' + $finG + ' cycle=' + [string]$cycleG.Reason)

    # (h1) Publish tap is already queued while the continuation selected receive runs.
    $rootH1 = Join-Path $main ('.pipeline-local\fixtures\dispatch-085-h1-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
    [void]$roots.Add($rootH1)
    $jobH1 = 'JOB-DISPATCH-085-VAL-H1'
    $parkH1 = New-085Parked -Main $main -Root $rootH1 -JobId $jobH1 -DeliverableText "dispatch-085-h1`n"
    Enable-085Dispatcher -Work $parkH1.Work -JobId $jobH1 -Sha $parkH1.Sha -OriginSha $parkH1.Base
    $offerH1 = Send-PublicationReleaseOffer -RepoRoot $parkH1.Work -JobId $jobH1
    $winH1 = Invoke-085WindowReceive -Main $main -Root $rootH1 -Work $parkH1.Work -JobId $jobH1 -Sha $parkH1.Sha `
        -Data ('yp:' + [string]$offerH1.PublishToken) -UpdateId 81
    $decBeforeH1 = Test-Path -LiteralPath (Get-PublicationDecisionPath -RepoRoot $parkH1.Work -JobId $jobH1)
    $heldH1 = ($winH1.ExitCode -eq 0) -and ($winH1.OffsetAfter -eq [int64]81) `
        -and $winH1.Output.Contains('SELECTED_RECEIVE before=81 after=81 update=81') -and -not $decBeforeH1
    Write-Val ('DISPATCH_087_H1_WINDOW ' + ($winH1.Output -replace "`r?`n", ' | '))
    $postH1 = Assert-ContinuationExited -Work $parkH1.Work -JobId $jobH1 -Sha $parkH1.Sha
    Set-ReleasePoll -Updates @((New-ReleaseUpdate -Data ('yp:' + [string]$offerH1.PublishToken) -UpdateId 81))
    $script:GitHubResidentDispatchHostScriptOverride = Write-FinalizeHost -Root $rootH1
    $cycleH1 = Invoke-GitHubResidentDispatchCycle -RepoRoot $parkH1.Work
    $finH1 = Wait-RunnerFinalized -Work $parkH1.Work -JobId $jobH1
    $decH1 = $null
    $decPathH1 = Get-PublicationDecisionPath -RepoRoot $parkH1.Work -JobId $jobH1
    if (Test-Path -LiteralPath $decPathH1) { $decH1 = Get-Content -LiteralPath $decPathH1 -Raw -Encoding UTF8 | ConvertFrom-Json }
    $srcH1 = ''
    if ($null -ne $decH1) { $srcH1 = [string]$decH1.decision_source }
    $h1Ok = [bool]$offerH1.Ok -and $heldH1 -and [bool]$postH1.Ok -and $srcH1 -eq 'telegram' -and $finH1
    $fail += Assert-Case 'H1_PUBLISH_IN_WINDOW' $h1Ok (
        'held=' + $heldH1 + ' offset=' + [string]$winH1.OffsetAfter + ' posture=' + $postH1.Line + ' src=' + $srcH1 + ' fin=' + $finH1 + ' cycle=' + [string]$cycleH1.Reason + ' recv=' + $winH1.Output)

    # (h2) Discard tap in the same window.
    $rootH2 = Join-Path $main ('.pipeline-local\fixtures\dispatch-085-h2-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
    [void]$roots.Add($rootH2)
    $jobH2 = 'JOB-DISPATCH-085-VAL-H2'
    $parkH2 = New-085Parked -Main $main -Root $rootH2 -JobId $jobH2 -DeliverableText "dispatch-085-h2`n"
    Enable-085Dispatcher -Work $parkH2.Work -JobId $jobH2 -Sha $parkH2.Sha -OriginSha $parkH2.Base
    $offerH2 = Send-PublicationReleaseOffer -RepoRoot $parkH2.Work -JobId $jobH2
    $winH2 = Invoke-085WindowReceive -Main $main -Root $rootH2 -Work $parkH2.Work -JobId $jobH2 -Sha $parkH2.Sha `
        -Data ('yd:' + [string]$offerH2.DiscardToken) -UpdateId 82
    $discardedBeforeH2 = Test-PublicationDecisionDiscarded -RepoRoot $parkH2.Work -JobId $jobH2
    $heldH2 = ($winH2.ExitCode -eq 0) -and ($winH2.OffsetAfter -eq [int64]82) `
        -and $winH2.Output.Contains('SELECTED_RECEIVE before=82 after=82 update=82') -and -not $discardedBeforeH2
    Write-Val ('DISPATCH_087_H2_WINDOW ' + ($winH2.Output -replace "`r?`n", ' | '))
    $postH2 = Assert-ContinuationExited -Work $parkH2.Work -JobId $jobH2 -Sha $parkH2.Sha
    Set-ReleasePoll -Updates @((New-ReleaseUpdate -Data ('yd:' + [string]$offerH2.DiscardToken) -UpdateId 82))
    $script:GitHubResidentDispatchHostScriptOverride = ''
    $null = Invoke-GitHubResidentDispatchCycle -RepoRoot $parkH2.Work
    $lifeH2 = [string](Get-JobIntakeRecProp (Read-JobIntakeJobRecord -RepoRoot $parkH2.Work -JobId $jobH2) 'lifecycle')
    $discardedH2 = Test-PublicationDecisionDiscarded -RepoRoot $parkH2.Work -JobId $jobH2
    $h2Ok = [bool]$offerH2.Ok -and $heldH2 -and [bool]$postH2.Ok -and $lifeH2 -eq 'DISCARDED' -and $discardedH2
    $fail += Assert-Case 'H2_DISCARD_IN_WINDOW' $h2Ok (
        'held=' + $heldH2 + ' offset=' + [string]$winH2.OffsetAfter + ' posture=' + $postH2.Line + ' life=' + $lifeH2 + ' recv=' + $winH2.Output)

    # (h3) a release refusal writes job, kind, and reason to the dispatcher log.
    $rootH3 = Join-Path $main ('.pipeline-local\fixtures\dispatch-085-h3-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
    [void]$roots.Add($rootH3)
    $jobH3 = 'JOB-DISPATCH-085-VAL-H3'
    $parkH3 = New-085Parked -Main $main -Root $rootH3 -JobId $jobH3 -DeliverableText "dispatch-085-h3`n"
    Enable-085Dispatcher -Work $parkH3.Work -JobId $jobH3 -Sha $parkH3.Sha -OriginSha $parkH3.Base
    $offerH3 = Send-PublicationReleaseOffer -RepoRoot $parkH3.Work -JobId $jobH3
    $stateH3 = ConvertTo-GitHubResidentDispatchHashtable (Read-GitHubResidentDispatchState -RepoRoot $parkH3.Work)
    $stateH3['selected_job_id'] = $jobH3
    $stateH3['selected_child_pid'] = [int]$PID
    Save-GitHubResidentDispatchState -RepoRoot $parkH3.Work -State $stateH3
    $relH3 = Invoke-PublicationReleaseFromTelegram -RepoRoot $parkH3.Work -Action 'discard' `
        -Token ([string]$offerH3.DiscardToken) -SelectedJobId $jobH3
    $logH3 = Read-DispatchLog -Work $parkH3.Work
    $lineH3 = 'PUBLICATION_RELEASE_NOT_HONORED job=' + $jobH3 + ' action=discard reason=CHILD_ALIVE'
    $discardedH3 = Test-PublicationDecisionDiscarded -RepoRoot $parkH3.Work -JobId $jobH3
    $h3Ok = [bool]$offerH3.Ok -and -not [bool]$relH3.Ok -and [string]$relH3.Reason -eq 'CHILD_ALIVE' `
        -and $logH3.Contains($lineH3) -and -not $discardedH3
    $fail += Assert-Case 'H3_REFUSAL_LOG' $h3Ok (
        'reason=' + [string]$relH3.Reason + ' discarded=' + $discardedH3 + ' line=' + $logH3.Contains($lineH3))

    # (i) Publish honored via Telegram removes the captured keyboard.
    $rootI = Join-Path $main ('.pipeline-local\fixtures\dispatch-085-i-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
    [void]$roots.Add($rootI)
    $jobI = 'JOB-DISPATCH-085-VAL-I'
    $parkI = New-085Parked -Main $main -Root $rootI -JobId $jobI -DeliverableText "dispatch-085-i`n"
    Enable-085Dispatcher -Work $parkI.Work -JobId $jobI -Sha $parkI.Sha -OriginSha $parkI.Base
    $postI = Assert-ContinuationExited -Work $parkI.Work -JobId $jobI -Sha $parkI.Sha
    Set-ReleaseSendStub -ChatId 8812 -MessageId 8811
    $offerI = Send-PublicationReleaseOffer -RepoRoot $parkI.Work -JobId $jobI
    Clear-ReleaseSendStub
    Set-ReleasePoll -Updates @((New-ReleaseUpdate -Data ('yp:' + [string]$offerI.PublishToken) -UpdateId 91))
    $script:GitHubResidentDispatchHostScriptOverride = Write-FinalizeHost -Root $rootI
    $cycleI = Invoke-GitHubResidentDispatchCycle -RepoRoot $parkI.Work
    $finI = Wait-RunnerFinalized -Work $parkI.Work -JobId $jobI
    $decI = $null
    $decPathI = Get-PublicationDecisionPath -RepoRoot $parkI.Work -JobId $jobI
    if (Test-Path -LiteralPath $decPathI) { $decI = Get-Content -LiteralPath $decPathI -Raw -Encoding UTF8 | ConvertFrom-Json }
    $srcI = ''
    if ($null -ne $decI) { $srcI = [string]$decI.decision_source }
    $capPathI = Join-Path (Get-GitHubResidentDispatchDir -RepoRoot $parkI.Work) ('publication-release-' + $jobI + '.capture.json')
    $capI = Get-Content -LiteralPath $capPathI -Raw -Encoding UTF8 | ConvertFrom-Json
    $editsI = @(Get-ReleaseEdits $jobI)
    $editI = $null
    if ($editsI.Count -ge 1) { $editI = $editsI[0] }
    $logI = Read-DispatchLog -Work $parkI.Work
    $iOk = [bool]$postI.Ok -and [bool]$offerI.Ok -and $srcI -eq 'telegram' -and $finI -and $editsI.Count -eq 1 `
        -and $null -ne $editI -and [string]$editI.ChatId -eq [string]$capI.chat_id `
        -and [string]$editI.MessageId -eq [string]$capI.message_id `
        -and [string]$editI.Markup -eq '{"inline_keyboard":[]}' `
        -and $logI.Contains('PUBLICATION_RELEASE_KEYBOARD job=' + $jobI + ' result=EDITED')
    $fail += Assert-Case 'I_PUBLISH_REMOVES_KEYBOARD' $iOk (
        'src=' + $srcI + ' fin=' + $finI + ' edits=' + $editsI.Count + ' cycle=' + [string]$cycleI.Reason)

    # (j) Discard honored via Telegram removes the same keyboard.
    $rootJ = Join-Path $main ('.pipeline-local\fixtures\dispatch-085-j-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
    [void]$roots.Add($rootJ)
    $jobJ = 'JOB-DISPATCH-085-VAL-J'
    $parkJ = New-085Parked -Main $main -Root $rootJ -JobId $jobJ -DeliverableText "dispatch-085-j`n"
    Enable-085Dispatcher -Work $parkJ.Work -JobId $jobJ -Sha $parkJ.Sha -OriginSha $parkJ.Base
    $postJ = Assert-ContinuationExited -Work $parkJ.Work -JobId $jobJ -Sha $parkJ.Sha
    Set-ReleaseSendStub -ChatId 8822 -MessageId 8821
    $offerJ = Send-PublicationReleaseOffer -RepoRoot $parkJ.Work -JobId $jobJ
    Clear-ReleaseSendStub
    Set-ReleasePoll -Updates @((New-ReleaseUpdate -Data ('yd:' + [string]$offerJ.DiscardToken) -UpdateId 92))
    $script:GitHubResidentDispatchHostScriptOverride = ''
    $null = Invoke-GitHubResidentDispatchCycle -RepoRoot $parkJ.Work
    $lifeJ = [string](Get-JobIntakeRecProp (Read-JobIntakeJobRecord -RepoRoot $parkJ.Work -JobId $jobJ) 'lifecycle')
    $discardedJ = Test-PublicationDecisionDiscarded -RepoRoot $parkJ.Work -JobId $jobJ
    $capJ = Get-Content -LiteralPath (Join-Path (Get-GitHubResidentDispatchDir -RepoRoot $parkJ.Work) ('publication-release-' + $jobJ + '.capture.json')) -Raw -Encoding UTF8 | ConvertFrom-Json
    $editsJ = @(Get-ReleaseEdits $jobJ)
    $editJ = $null
    if ($editsJ.Count -ge 1) { $editJ = $editsJ[0] }
    $jOk = [bool]$postJ.Ok -and [bool]$offerJ.Ok -and $lifeJ -eq 'DISCARDED' -and $discardedJ -and $editsJ.Count -eq 1 `
        -and $null -ne $editJ -and [string]$editJ.ChatId -eq [string]$capJ.chat_id `
        -and [string]$editJ.MessageId -eq [string]$capJ.message_id `
        -and [string]$editJ.Markup -eq '{"inline_keyboard":[]}'
    $fail += Assert-Case 'J_DISCARD_REMOVES_KEYBOARD' $jOk (
        'life=' + $lifeJ + ' discarded=' + $discardedJ + ' edits=' + $editsJ.Count)

    # (k) A refused tap does not edit. Coordinates are present, so a missing edit is the refusal rule.
    $rootK = Join-Path $main ('.pipeline-local\fixtures\dispatch-085-k-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
    [void]$roots.Add($rootK)
    $jobK = 'JOB-DISPATCH-085-VAL-K'
    $parkK = New-085Parked -Main $main -Root $rootK -JobId $jobK -DeliverableText "dispatch-085-k`n"
    Enable-085Dispatcher -Work $parkK.Work -JobId $jobK -Sha $parkK.Sha -OriginSha $parkK.Base
    Set-ReleaseSendStub -ChatId 8832 -MessageId 8831
    $offerK = Send-PublicationReleaseOffer -RepoRoot $parkK.Work -JobId $jobK
    Clear-ReleaseSendStub
    $relK1 = Invoke-PublicationReleaseFromTelegram -RepoRoot $parkK.Work -Action 'publish' -Token '0123456789abcdef' -SelectedJobId $jobK
    $stateK = ConvertTo-GitHubResidentDispatchHashtable (Read-GitHubResidentDispatchState -RepoRoot $parkK.Work)
    $stateK['selected_job_id'] = $jobK
    $stateK['selected_child_pid'] = [int]$PID
    Save-GitHubResidentDispatchState -RepoRoot $parkK.Work -State $stateK
    $relK2 = Invoke-PublicationReleaseFromTelegram -RepoRoot $parkK.Work -Action 'discard' `
        -Token ([string]$offerK.DiscardToken) -SelectedJobId $jobK
    $capK = Get-Content -LiteralPath (Join-Path (Get-GitHubResidentDispatchDir -RepoRoot $parkK.Work) ('publication-release-' + $jobK + '.capture.json')) -Raw -Encoding UTF8 | ConvertFrom-Json
    $logK = Read-DispatchLog -Work $parkK.Work
    $editsK = @(Get-ReleaseEdits $jobK)
    $discardedK = Test-PublicationDecisionDiscarded -RepoRoot $parkK.Work -JobId $jobK
    $kOk = [bool]$offerK.Ok -and [string]$relK1.Reason -eq 'RELEASE_NOT_OFFERED' -and [string]$relK2.Reason -eq 'CHILD_ALIVE' `
        -and $editsK.Count -eq 0 -and -not $discardedK -and [bool]$capK.has_reply_markup `
        -and $logK.Contains('PUBLICATION_RELEASE_NOT_HONORED job= action=publish reason=RELEASE_NOT_OFFERED') `
        -and $logK.Contains('PUBLICATION_RELEASE_NOT_HONORED job=' + $jobK + ' action=discard reason=CHILD_ALIVE')
    $fail += Assert-Case 'K_REFUSED_TAP_KEEPS_KEYBOARD' $kOk (
        'not_offered=' + [string]$relK1.Reason + ' child=' + [string]$relK2.Reason + ' edits=' + $editsK.Count + ' markup=' + [bool]$capK.has_reply_markup)

    # (l) An API error is logged and the publish still finishes.
    $script:ReleaseKeyboardFail = $true
    try {
        $rootL = Join-Path $main ('.pipeline-local\fixtures\dispatch-085-l-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
        [void]$roots.Add($rootL)
        $jobL = 'JOB-DISPATCH-085-VAL-L'
        $parkL = New-085Parked -Main $main -Root $rootL -JobId $jobL -DeliverableText "dispatch-085-l`n"
        Enable-085Dispatcher -Work $parkL.Work -JobId $jobL -Sha $parkL.Sha -OriginSha $parkL.Base
        $postL = Assert-ContinuationExited -Work $parkL.Work -JobId $jobL -Sha $parkL.Sha
        Set-ReleaseSendStub -ChatId 8842 -MessageId 8841
        $offerL = Send-PublicationReleaseOffer -RepoRoot $parkL.Work -JobId $jobL
        Clear-ReleaseSendStub
        Set-ReleasePoll -Updates @((New-ReleaseUpdate -Data ('yp:' + [string]$offerL.PublishToken) -UpdateId 93))
        $script:GitHubResidentDispatchHostScriptOverride = Write-FinalizeHost -Root $rootL
        $cycleL = Invoke-GitHubResidentDispatchCycle -RepoRoot $parkL.Work
        $finL = Wait-RunnerFinalized -Work $parkL.Work -JobId $jobL
        $decPathL = Get-PublicationDecisionPath -RepoRoot $parkL.Work -JobId $jobL
        $decL = $null
        if (Test-Path -LiteralPath $decPathL) { $decL = Get-Content -LiteralPath $decPathL -Raw -Encoding UTF8 | ConvertFrom-Json }
        $srcL = ''
        if ($null -ne $decL) { $srcL = [string]$decL.decision_source }
        $logL = Read-DispatchLog -Work $parkL.Work
        $editsL = @(Get-ReleaseEdits $jobL)
        $lOk = [bool]$postL.Ok -and [bool]$offerL.Ok -and $srcL -eq 'telegram' -and $finL -and $editsL.Count -eq 1 `
            -and $logL.Contains('PUBLICATION_RELEASE_KEYBOARD job=' + $jobL + ' result=FAILED reason=API_ERROR')
        $fail += Assert-Case 'L_EDIT_ERROR_DECISION_STANDS' $lOk (
            'src=' + $srcL + ' fin=' + $finL + ' edits=' + $editsL.Count + ' cycle=' + [string]$cycleL.Reason)
    }
    finally { $script:ReleaseKeyboardFail = $false }

    # (m) The local Publish and Discard tools issue the same edit. The child has no in-process invoker.
    $rootM = Join-Path $main ('.pipeline-local\fixtures\dispatch-085-m-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
    [void]$roots.Add($rootM)
    $jobM = 'JOB-DISPATCH-085-VAL-M'
    $parkM = New-085Parked -Main $main -Root $rootM -JobId $jobM -DeliverableText "dispatch-085-m`n"
    Enable-085Dispatcher -Work $parkM.Work -JobId $jobM -Sha $parkM.Sha -OriginSha $parkM.Base
    $sinkM = Join-Path $rootM 'keyboard-edits.txt'
    $env:RELEASE_KEYBOARD_EDIT_SINK = $sinkM
    Set-ReleaseSendStub -ChatId 8852 -MessageId 8851
    $offerM = Send-PublicationReleaseOffer -RepoRoot $parkM.Work -JobId $jobM
    Clear-ReleaseSendStub
    $pubScriptM = Join-Path $main 'scripts\Publish-GitHubResidentReadyJob.ps1'
    $prevM = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    $pubOutM = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $pubScriptM -RepoRoot $parkM.Work -JobId $jobM 2>&1
    $pubCodeM = $LASTEXITCODE
    $ErrorActionPreference = $prevM
    $pubTextM = (($pubOutM | ForEach-Object { $_.ToString() }) -join "`n")
    $rootM2 = Join-Path $main ('.pipeline-local\fixtures\dispatch-085-m2-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
    [void]$roots.Add($rootM2)
    $jobM2 = 'JOB-DISPATCH-085-VAL-M2'
    $parkM2 = New-085Parked -Main $main -Root $rootM2 -JobId $jobM2 -DeliverableText "dispatch-085-m2`n"
    Enable-085Dispatcher -Work $parkM2.Work -JobId $jobM2 -Sha $parkM2.Sha -OriginSha $parkM2.Base
    Set-ReleaseSendStub -ChatId 8854 -MessageId 8853
    $offerM2 = Send-PublicationReleaseOffer -RepoRoot $parkM2.Work -JobId $jobM2
    Clear-ReleaseSendStub
    $disScriptM = Join-Path $main 'scripts\Discard-GitHubResidentReadyJob.ps1'
    $ErrorActionPreference = 'Continue'
    $disOutM = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $disScriptM -RepoRoot $parkM2.Work -JobId $jobM2 2>&1
    $disCodeM = $LASTEXITCODE
    $ErrorActionPreference = $prevM
    $disTextM = (($disOutM | ForEach-Object { $_.ToString() }) -join "`n")
    Remove-Item Env:\RELEASE_KEYBOARD_EDIT_SINK -ErrorAction SilentlyContinue
    $sinkText = ''
    if (Test-Path -LiteralPath $sinkM) { $sinkText = [System.IO.File]::ReadAllText($sinkM) }
    $decM = Test-Path -LiteralPath (Get-PublicationDecisionPath -RepoRoot $parkM.Work -JobId $jobM)
    $discardedM2 = Test-PublicationDecisionDiscarded -RepoRoot $parkM2.Work -JobId $jobM2
    $mOk = [bool]$offerM.Ok -and [bool]$offerM2.Ok -and $pubCodeM -eq 0 -and $pubTextM.Contains('PUBLISH_DECISION_OK') -and $decM `
        -and $disCodeM -eq 0 -and $disTextM.Contains('DISCARD_OK') -and $discardedM2 `
        -and $sinkText.Contains($jobM + "`t8852`t8851`t{`"inline_keyboard`":[]}") `
        -and $sinkText.Contains($jobM2 + "`t8854`t8853`t{`"inline_keyboard`":[]}") `
        -and (@(Get-ReleaseEdits $jobM).Count -eq 0)
    $fail += Assert-Case 'M_LOCAL_TOOL_REMOVES_KEYBOARD' $mOk (
        'pub=' + $pubCodeM + ' ' + $pubTextM + ' dis=' + $disCodeM + ' ' + $disTextM + ' sink=' + ($sinkText -replace "`r?`n", ' | '))

    # (n) A sent release notice keeps the old capture fields and adds the response coordinates.
    $rootN = Join-Path $main ('.pipeline-local\fixtures\dispatch-085-n-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
    [void]$roots.Add($rootN)
    $jobN = 'JOB-DISPATCH-085-VAL-N'
    $parkN = New-085Parked -Main $main -Root $rootN -JobId $jobN -DeliverableText "dispatch-085-n`n"
    Enable-085Dispatcher -Work $parkN.Work -JobId $jobN -Sha $parkN.Sha -OriginSha $parkN.Base
    Set-ReleaseSendStub -ChatId 8802 -MessageId 8801
    $offerN = Send-PublicationReleaseOffer -RepoRoot $parkN.Work -JobId $jobN
    $capPathN = Join-Path (Get-GitHubResidentDispatchDir -RepoRoot $parkN.Work) ('publication-release-' + $jobN + '.capture.json')
    $capN = Get-Content -LiteralPath $capPathN -Raw -Encoding UTF8 | ConvertFrom-Json
    $otherName = 'lifecycle-other-n.capture.json'
    $null = Send-GitHubResidentDispatchLifecycleNotice -RepoRoot $parkN.Work -Kind 'BLOCKED' -JobId $jobN `
        -Detail 'not a release notice' -CaptureName $otherName -LogTag 'LIFECYCLE_NOTIFY'
    Clear-ReleaseSendStub
    $otherPath = Join-Path (Get-GitHubResidentDispatchDir -RepoRoot $parkN.Work) $otherName
    $otherN = Get-Content -LiteralPath $otherPath -Raw -Encoding UTF8 | ConvertFrom-Json
    $otherHasCoord = ($null -ne $otherN.PSObject.Properties['chat_id']) -or ($null -ne $otherN.PSObject.Properties['message_id'])
    $keysN = @($capN.PSObject.Properties.Name)
    $nOk = [bool]$offerN.Ok -and [string]$capN.kind -eq 'RELEASE_DECISION' -and [string]$capN.job_id -eq $jobN `
        -and ([string]$capN.text).Contains($jobN) -and ([string]$capN.text).Contains('Publish or discard this parked job from here.') `
        -and [bool]$capN.has_reply_markup -and $null -ne $capN.keyboard `
        -and [string]$capN.chat_id -eq '8802' -and [string]$capN.message_id -eq '8801' `
        -and $keysN -contains 'kind' -and $keysN -contains 'job_id' -and $keysN -contains 'text' `
        -and $keysN -contains 'keyboard' -and $keysN -contains 'has_reply_markup' `
        -and -not $otherHasCoord -and -not [bool]$otherN.has_reply_markup
    $fail += Assert-Case 'N_RELEASE_CAPTURE_COORDINATES' $nOk (
        'kind=' + [string]$capN.kind + ' chat=' + [string]$capN.chat_id + ' mid=' + [string]$capN.message_id + ' other=' + $otherHasCoord)

    # (o) An offer captured before coordinates existed: skip the edit, keep the decision.
    $rootO = Join-Path $main ('.pipeline-local\fixtures\dispatch-085-o-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
    [void]$roots.Add($rootO)
    $jobO = 'JOB-DISPATCH-085-VAL-O'
    $parkO = New-085Parked -Main $main -Root $rootO -JobId $jobO -DeliverableText "dispatch-085-o`n"
    Enable-085Dispatcher -Work $parkO.Work -JobId $jobO -Sha $parkO.Sha -OriginSha $parkO.Base
    Clear-ReleaseSendStub
    $offerO = Send-PublicationReleaseOffer -RepoRoot $parkO.Work -JobId $jobO
    $capO = Get-Content -LiteralPath (Join-Path (Get-GitHubResidentDispatchDir -RepoRoot $parkO.Work) ('publication-release-' + $jobO + '.capture.json')) -Raw -Encoding UTF8 | ConvertFrom-Json
    $noCoordO = ($null -eq $capO.PSObject.Properties['chat_id']) -and ($null -eq $capO.PSObject.Properties['message_id'])
    $pubScriptO = Join-Path $main 'scripts\Publish-GitHubResidentReadyJob.ps1'
    $prevO = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    $pubOutO = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $pubScriptO -RepoRoot $parkO.Work -JobId $jobO 2>&1
    $pubCodeO = $LASTEXITCODE
    $ErrorActionPreference = $prevO
    $pubTextO = (($pubOutO | ForEach-Object { $_.ToString() }) -join "`n")
    $logO = Read-DispatchLog -Work $parkO.Work
    $decO = Test-Path -LiteralPath (Get-PublicationDecisionPath -RepoRoot $parkO.Work -JobId $jobO)
    $oOk = [bool]$offerO.Ok -and $noCoordO -and $pubCodeO -eq 0 -and $pubTextO.Contains('PUBLISH_DECISION_OK') -and $decO `
        -and (@(Get-ReleaseEdits $jobO).Count -eq 0) `
        -and $logO.Contains('PUBLICATION_RELEASE_KEYBOARD job=' + $jobO + ' result=SKIPPED reason=COORDINATES_MISSING')
    $fail += Assert-Case 'O_MISSING_COORDINATES_SKIPS' $oOk (
        'coord=' + (-not $noCoordO) + ' pub=' + $pubCodeO + ' ' + $pubTextO + ' dec=' + $decO)

    # DISPATCH-089 (p): hold park detail and release notice title.
    $rootP = Join-Path $main ('.pipeline-local\fixtures\dispatch-085-p-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
    [void]$roots.Add($rootP)
    $jobP = 'JOB-DISPATCH-089-VAL-P'
    $parkP = New-085Parked -Main $main -Root $rootP -JobId $jobP -DeliverableText "dispatch-089-p`n"
    $jobPathP = Join-Path $parkP.Work ('jobs\inbox\' + $jobP + '.md')
    $jobTextP = [System.IO.File]::ReadAllText($jobPathP)
    $jobTextP = $jobTextP.Replace("type: implementation_poc`n", "type: implementation_poc`npublication: hold`n")
    $utf8P = New-Object System.Text.UTF8Encoding $false
    [System.IO.File]::WriteAllText($jobPathP, $jobTextP, $utf8P)
    $liveP = Get-LiveJobInboxSha256 -RepoRoot $parkP.Work -JobId $jobP
    $recP = Read-JobIntakeJobRecord -RepoRoot $parkP.Work -JobId $jobP
    $hashP = @{}
    foreach ($propP in @($recP.PSObject.Properties)) { $hashP[$propP.Name] = $propP.Value }
    $hashP['content_sha256'] = ([string]$liveP.Sha256).ToLowerInvariant()
    Save-JobIntakeJobRecord -RepoRoot $parkP.Work -JobId $jobP -Rec $hashP
    $childP = Join-Path $rootP 'park-hold.ps1'
    $childBodyP = @(
        '$ErrorActionPreference = ''Stop'''
        ('. ''' + (Join-Path $main 'scripts\RepoBindingCommon.ps1') + '''')
        ('. ''' + (Join-Path $main 'scripts\ApprovalGateCommon.ps1') + '''')
        ('. ''' + (Join-Path $main 'scripts\PipelineFinalizerCommon.ps1') + '''')
        ('. ''' + (Join-Path $main 'scripts\JobIntakeCommon.ps1') + '''')
        ('. ''' + (Join-Path $main 'scripts\PublicationDecisionCommon.ps1') + '''')
        ('. ''' + (Join-Path $main 'scripts\GitHubResidentDispatchCommon.ps1') + '''')
        ('. ''' + (Join-Path $main 'scripts\JobPostApprovalContinuationCommon.ps1') + '''')
        '$script:GitHubResidentDispatchLifecycleNotifyDryRun = $true'
        '$env:RESIDENT_DISPATCH_LIFECYCLE_NOTIFY_DRY_RUN = ''1'''
        ('Send-FixedOperationParkNotice -RepoRoot ''' + $parkP.Work + ''' -JobId ''' + $jobP + ''' -PublicationReason ''PUBLICATION_NOT_DECIDED''')
    ) -join "`r`n"
    [System.IO.File]::WriteAllText($childP, $childBodyP, $utf8P)
    $prevP = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    $null = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $childP 2>&1
    $codeP = [int]$LASTEXITCODE
    $ErrorActionPreference = $prevP
    $parkCapP = Join-Path (Get-GitHubResidentDispatchDir -RepoRoot $parkP.Work) ('park-notice-' + $jobP + '.capture.json')
    $relCapP = Join-Path (Get-GitHubResidentDispatchDir -RepoRoot $parkP.Work) ('publication-release-' + $jobP + '.capture.json')
    $parkTextP = ''
    $relTextP = ''
    $relKindP = ''
    if (Test-Path -LiteralPath $parkCapP) { $parkTextP = [string]((Get-Content -LiteralPath $parkCapP -Raw -Encoding UTF8 | ConvertFrom-Json).text) }
    if (Test-Path -LiteralPath $relCapP) {
        $relObjP = Get-Content -LiteralPath $relCapP -Raw -Encoding UTF8 | ConvertFrom-Json
        $relTextP = [string]$relObjP.text
        $relKindP = [string]$relObjP.kind
    }
    $holdDetailP = 'Work finished; results parked by the paper (publication: hold).'
    $detailHasNextP = $false
    foreach ($parkLineP in @($parkTextP -split '\r?\n')) {
        if ($parkLineP.Contains($holdDetailP) -and $parkLineP.Contains('Next:')) { $detailHasNextP = $true }
    }
    $pOk = ($codeP -eq 0 -and $parkTextP.Contains($holdDetailP) -and -not $detailHasNextP -and $parkTextP.Contains('Next: No action needed.') -and $relKindP -eq 'RELEASE_DECISION' -and $relTextP.Contains('Release decision') -and $relTextP.Contains($jobP) -and -not $relTextP.Contains('Done'))
    $fail += Assert-Case 'P_HOLD_PARK_AND_RELEASE_TITLE' $pOk (
        'exit=' + $codeP + ' kind=' + $relKindP + ' park=' + $parkTextP + ' rel=' + $relTextP)

    if ($fail -eq 0) { Write-Val 'DISPATCH_085_VALIDATION=PASS' }
    else { Write-Val ("DISPATCH_085_VALIDATION=FAIL count={0}" -f $fail) }
    exit $fail
}
finally {
    $script:GitHubResidentDispatchTelegramPollInvoker = $null
    $script:GitHubResidentDispatchHostScriptOverride = ''
    $script:GitHubResidentDispatchReleaseKeyboardInvoker = $null
    $script:ReleaseKeyboardFail = $false
    Clear-ReleaseSendStub
    Remove-Item Env:\RELEASE_KEYBOARD_EDIT_SINK -ErrorAction SilentlyContinue
    Remove-Item Env:\RELEASE_KEYBOARD_EDIT_FAIL -ErrorAction SilentlyContinue
    foreach ($r in @($roots)) {
        if (Test-Path -LiteralPath $r) {
            try { Remove-Item -LiteralPath $r -Recurse -Force -ErrorAction SilentlyContinue } catch { }
        }
    }
}
