<#
.SYNOPSIS
  DISPATCH-052 validation: shared terminal-outcome records (writer + sync suppression).

.DESCRIPTION
  One bare origin and three clones: A (installation install-a, seat holder and
  writer), B (a second installation that reads), and an author clone that issues
  papers and seat changes. No real Telegram messages.
#>
[CmdletBinding()]
param([string]$RepoRoot = '')

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$here = Split-Path -Parent $PSCommandPath
. (Join-Path $here 'RepoBindingCommon.ps1')
. (Join-Path $here 'ApprovalGateCommon.ps1')
. (Join-Path $here 'PipelineFinalizerCommon.ps1')
. (Join-Path $here 'PipelineControlPlaneHostCommon.ps1')
. (Join-Path $here 'SingleJobExecutionScopeCommon.ps1')
. (Join-Path $here 'JobIntakeCommon.ps1')
. (Join-Path $here 'AgentAdapterCommon.ps1')
. (Join-Path $here 'AgentTaskBridgeCommon.ps1')
. (Join-Path $here 'GitHubResidentDispatchCommon.ps1')

$env:RESIDENT_DISPATCH_RESILIENCE_NOTIFY_DRY_RUN = '1'
$env:RESIDENT_DISPATCH_LIFECYCLE_NOTIFY_DRY_RUN = '1'
$env:RESIDENT_DISPATCH_EXEC_GATE_NOTIFY_DRY_RUN = '1'
$env:RESIDENT_DISPATCH_SELECTION_NOTIFY_DRY_RUN = '1'
$env:RESIDENT_DISPATCH_SYNC_FF_NOTIFY_DRY_RUN = '1'
$env:JOB_INTAKE_NOTIFY_DRY_RUN = '1'
$script:GitHubResidentDispatchResilienceNotifyDryRun = $true
$script:GitHubResidentDispatchLifecycleNotifyDryRun = $true
$script:GitHubResidentDispatchExecGateNotifyDryRun = $true
$script:GitHubResidentDispatchSelectionNotifyDryRun = $true
$script:GitHubResidentDispatchSyncFfNotifyDryRun = $true
$script:GitHubResidentDispatchExecGateReceiveDisabled = $true
$script:GitHubResidentDispatchTrustOverride = $true
$script:GitHubResidentDispatchSkipFetch = $false
$script:GitHubResidentDispatchStateDirOverride = ''
if (Get-Variable -Name JobIntakeNotifyDryRun -Scope Script -ErrorAction SilentlyContinue) {
    $script:JobIntakeNotifyDryRun = $true
}

$script:OutcomeFails = 0
function Write-OutcomeResult([string]$Name, [bool]$Ok, [string]$Detail = '') {
    $tag = $(if ($Ok) { 'PASS' } else { 'FAIL' })
    if (-not $Ok) { $script:OutcomeFails++ }
    Write-Host ('VAL_OUTCOME_{0}={1} {2}' -f $Name, $tag, $Detail)
}

function Invoke-FxGit {
    param([string]$Repo, [string[]]$GitArgs)
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    $out = & git -c ('safe.directory=' + ($Repo -replace '\\', '/')) -C $Repo @GitArgs 2>&1
    $code = [int]$LASTEXITCODE
    $ErrorActionPreference = $prev
    return [pscustomobject]@{ ExitCode = $code; Text = (($out | ForEach-Object { "$_" }) -join "`n").TrimEnd() }
}

function Get-FxSha256([byte[]]$Bytes) {
    $h = [System.Security.Cryptography.SHA256]::Create()
    return (([BitConverter]::ToString($h.ComputeHash($Bytes))) -replace '-', '').ToLowerInvariant()
}

function New-FxRandomSha {
    return (Get-FxSha256 ([System.Text.Encoding]::UTF8.GetBytes([guid]::NewGuid().ToString())))
}

function Get-FxPaperBytes([string]$JobId) {
    $text = (@(
            '---'
            "job_id: $JobId"
            'created_at: 2026-11-30'
            'created_by: alpha'
            'target_agent: gamma'
            'type: full_e2e_validation'
            'intake_allow_paths: docs/fixtures/outcome/a.md'
            'intake_preferred_adapter: cursor_cli_v1'
            '---'
            ''
            "# $JobId"
            ''
        ) -join "`n")
    return (New-Object System.Text.UTF8Encoding $false).GetBytes($text)
}

function Get-FxSeatBytes([string]$Holder) {
    $obj = [ordered]@{
        holder      = $Holder
        handover_to = $null
        updated_at  = (Get-Date).ToUniversalTime().ToString('o')
        updated_by  = $Holder
    }
    return (New-Object System.Text.UTF8Encoding $false).GetBytes((($obj | ConvertTo-Json).TrimEnd()) + "`n")
}

$script:FxGithubUrl = 'https://github.com/example/kit-repo.git'

function Set-FxRemote([string]$Repo, [string]$Bare) {
    $bareUrl = 'file:///' + (($Bare -replace '\\', '/').TrimStart('/'))
    [void](Invoke-FxGit $Repo @('remote', 'set-url', 'origin', $script:FxGithubUrl))
    [void](Invoke-FxGit $Repo @('config', ('url.{0}.insteadOf' -f $bareUrl), $script:FxGithubUrl))
}

function New-FxClone([string]$Bare, [string]$Path, [string]$Name) {
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    $null = & git -c 'safe.directory=*' -c 'core.autocrlf=false' clone --branch main -- $Bare $Path 2>&1
    $code = [int]$LASTEXITCODE
    $ErrorActionPreference = $prev
    if ($code -ne 0) { throw ('CLONE_FAILED ' + $Name) }
    [void](Invoke-FxGit $Path @('config', 'core.autocrlf', 'false'))
    [void](Invoke-FxGit $Path @('config', 'user.email', ($Name + '@example.invalid')))
    [void](Invoke-FxGit $Path @('config', 'user.name', $Name))
    Set-FxRemote -Repo $Path -Bare $Bare
}

function New-OutcomeFixture {
    $root = Join-Path $env:TEMP ('d052-outcome-' + [guid]::NewGuid().ToString('n').Substring(0, 10))
    New-Item -ItemType Directory -Force -Path $root | Out-Null
    $bare = Join-Path $root 'origin.git'
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    $null = & git -c 'safe.directory=*' init --bare -- $bare 2>&1
    $code = [int]$LASTEXITCODE
    $ErrorActionPreference = $prev
    if ($code -ne 0) { throw 'BARE_INIT_FAILED' }

    $author = Join-Path $root 'author'
    New-Item -ItemType Directory -Force -Path (Join-Path $author 'jobs\inbox') | Out-Null
    New-Item -ItemType Directory -Force -Path (Join-Path $author 'control') | Out-Null
    [void](Invoke-FxGit $author @('init'))
    [void](Invoke-FxGit $author @('config', 'core.autocrlf', 'false'))
    [void](Invoke-FxGit $author @('config', 'user.email', 'author@example.invalid'))
    [void](Invoke-FxGit $author @('config', 'user.name', 'author'))
    [void](Invoke-FxGit $author @('checkout', '-b', 'main'))
    $utf8 = New-Object System.Text.UTF8Encoding $false
    [IO.File]::WriteAllText((Join-Path $author 'README.md'), "d052-outcome`n", $utf8)
    [IO.File]::WriteAllText((Join-Path $author '.gitignore'), ".pipeline-local/`n", $utf8)
    [IO.File]::WriteAllText((Join-Path $author 'jobs\inbox\.gitkeep'), '', $utf8)
    [IO.File]::WriteAllBytes((Join-Path $author 'control\active-installation.json'), (Get-FxSeatBytes 'install-a'))
    [void](Invoke-FxGit $author @('remote', 'add', 'origin', $bare))
    [void](Invoke-FxGit $author @('add', '-A'))
    [void](Invoke-FxGit $author @('commit', '-m', 'seed'))
    $push = Invoke-FxGit $author @('push', '-u', 'origin', 'main')
    if ($push.ExitCode -ne 0) { throw ('SEED_PUSH_FAILED ' + $push.Text) }
    Set-FxRemote -Repo $author -Bare $bare

    $a = Join-Path $root 'install-a'
    $b = Join-Path $root 'install-b'
    New-FxClone -Bare $bare -Path $a -Name 'install-a'
    New-FxClone -Bare $bare -Path $b -Name 'install-b'
    return [pscustomobject]@{ Root = $root; Bare = $bare; Author = $author; A = $a; B = $b }
}

function Publish-FxFiles {
    <#
      Author clone: sync to origin, write files (rel -> bytes), one commit, push.
    #>
    param([string]$Author, [hashtable]$Files, [string]$Message)
    [void](Invoke-FxGit $Author @('fetch', 'origin'))
    [void](Invoke-FxGit $Author @('reset', '--hard', 'origin/main'))
    $rels = New-Object System.Collections.Generic.List[string]
    foreach ($rel in @($Files.Keys | Sort-Object)) {
        $full = Join-Path $Author ($rel -replace '/', '\')
        $dir = Split-Path -Parent $full
        if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
        [IO.File]::WriteAllBytes($full, [byte[]]$Files[$rel])
        [void]$rels.Add($rel)
    }
    [void](Invoke-FxGit $Author (@('add', '--') + @($rels.ToArray())))
    [void](Invoke-FxGit $Author @('commit', '-m', $Message))
    $push = Invoke-FxGit $Author @('push', 'origin', 'main')
    if ($push.ExitCode -ne 0) { throw ('AUTHOR_PUSH_FAILED ' + $push.Text) }
    return (Invoke-FxGit $Author @('rev-parse', 'HEAD')).Text.Trim()
}

function Write-FxIdentity([string]$Repo, [string]$Id, [string]$Peer) {
    $dir = Join-Path $Repo '.pipeline-local'
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
    $obj = [ordered]@{ installation_id = $Id; peer_installation_id = $Peer }
    [IO.File]::WriteAllText((Join-Path $dir 'installation.json'), (($obj | ConvertTo-Json) + "`n"), (New-Object System.Text.UTF8Encoding $false))
}

function Write-FxIntakeRecord([string]$Repo, [string]$JobId, [string]$Lifecycle, [string]$Sha) {
    $dir = Join-Path $Repo '.pipeline-local\job-intake\jobs'
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
    $rec = [ordered]@{
        schema_version = 1
        job_id         = $JobId
        content_sha256 = $Sha
        lifecycle      = $Lifecycle
        intake_status  = 'ENQUEUED'
    }
    [IO.File]::WriteAllText((Join-Path $dir ($JobId + '.json')), (($rec | ConvertTo-Json) + "`n"), (New-Object System.Text.UTF8Encoding $false))
}

function Get-FxBareCount([string]$Bare) {
    return [int]((Invoke-FxGit $Bare @('rev-list', '--count', 'main')).Text.Trim())
}

function Get-FxBareFile([string]$Bare, [string]$Rel) {
    $r = Invoke-FxGit $Bare @('show', ('main:' + $Rel))
    if ($r.ExitCode -ne 0) { return $null }
    return $r.Text
}

function Get-FxBareBlobId([string]$Bare, [string]$Rel) {
    $r = Invoke-FxGit $Bare @('rev-parse', ('main:' + $Rel))
    if ($r.ExitCode -ne 0) { return '' }
    return $r.Text.Trim()
}

function Get-FxLog([string]$Repo) {
    $p = Get-GitHubResidentDispatchLogPath -RepoRoot $Repo
    if (-not (Test-Path -LiteralPath $p)) { return '' }
    return [string](Get-Content -LiteralPath $p -Raw -Encoding UTF8)
}

function Get-FxMatchCount([string]$Text, [string]$Literal) {
    if ([string]::IsNullOrEmpty($Text)) { return 0 }
    return ([regex]::Matches($Text, [regex]::Escape($Literal))).Count
}

function Get-FxQueueIds([string]$Repo) {
    $q = Read-GitHubResidentDispatchQueue -RepoRoot $Repo
    $ids = New-Object System.Collections.Generic.List[string]
    foreach ($it in @($q.items)) {
        if ($null -eq $it) { continue }
        [void]$ids.Add([string](Get-GitHubResidentDispatchProp $it 'job_id' ''))
    }
    return ,$ids.ToArray()
}

function Get-OutcomeRel([string]$JobId) { return ('control/job-outcomes/' + $JobId + '.json') }

Write-Host 'GITHUB_RESIDENT_OUTCOME_VALIDATION=START'
$fx = $null
try {
    $fx = New-OutcomeFixture
    Write-FxIdentity -Repo $fx.A -Id 'install-a' -Peer 'install-b'

    # B activates before any paper exists, so later papers have no baseline coverage.
    $actB = Initialize-GitHubResidentDispatchActivation -RepoRoot $fx.B
    Write-Host ('FIXTURE root={0} actB={1}/{2}' -f $fx.Root, [bool]$actB.Ok, [string]$actB.Reason)

    # ========== WRITER_TERMINAL_SET ==========
    $terminal = @{
        'JOB-OUT-COMPLETED' = 'COMPLETED'; 'JOB-OUT-VERIFIED' = 'VERIFIED'; 'JOB-OUT-FAILED' = 'FAILED'
        'JOB-OUT-REJECTED' = 'REJECTED'; 'JOB-OUT-DISCARDED' = 'DISCARDED'; 'JOB-OUT-SKIPPED' = 'SKIPPED'
    }
    $nonTerminal = @{
        'JOB-OUT-AWAIT-APPROVAL' = 'AWAITING_APPROVAL'; 'JOB-OUT-AWAIT-PUB' = 'AWAITING_PUBLICATION_DECISION'
        'JOB-OUT-BLOCKED' = 'BLOCKED'; 'JOB-OUT-AGENT-RUNNING' = 'AGENT_RUNNING'
    }
    $shaOf = @{}
    foreach ($k in @($terminal.Keys) + @($nonTerminal.Keys)) {
        $shaOf[$k] = New-FxRandomSha
        $life = $(if ($terminal.ContainsKey($k)) { $terminal[$k] } else { $nonTerminal[$k] })
        Write-FxIntakeRecord -Repo $fx.A -JobId $k -Lifecycle $life -Sha $shaOf[$k]
    }
    $count0 = Get-FxBareCount $fx.Bare
    $m1 = Invoke-GitHubResidentOutcomeMaintenance -RepoRoot $fx.A
    $count1 = Get-FxBareCount $fx.Bare
    $termOk = $true
    $missing = New-Object System.Collections.Generic.List[string]
    foreach ($k in @($terminal.Keys)) {
        if ($null -eq (Get-FxBareFile $fx.Bare (Get-OutcomeRel $k))) { $termOk = $false; [void]$missing.Add($k) }
    }
    $extra = New-Object System.Collections.Generic.List[string]
    foreach ($k in @($nonTerminal.Keys)) {
        if ($null -ne (Get-FxBareFile $fx.Bare (Get-OutcomeRel $k))) { $termOk = $false; [void]$extra.Add($k) }
    }
    $termOk = ($termOk -and [bool]$m1.Ok -and @($m1.Written).Count -eq 6 -and ($count1 - $count0) -eq 6)
    Write-OutcomeResult 'WRITER_TERMINAL_SET' $termOk ('reason={0} written={1} commits={2} missing={3} extra={4}' -f `
            [string]$m1.Reason, @($m1.Written).Count, ($count1 - $count0), ($missing -join ','), ($extra -join ','))

    # ========== WRITER_FIELDS ==========
    $fRel = Get-OutcomeRel 'JOB-OUT-FAILED'
    $fText = Get-FxBareFile $fx.Bare $fRel
    $fObj = $null
    try { $fObj = $fText | ConvertFrom-Json } catch { $fObj = $null }
    $fNames = @()
    if ($null -ne $fObj) { $fNames = @($fObj.PSObject.Properties | ForEach-Object { $_.Name } | Sort-Object) }
    $wantNames = @('job_id', 'job_sha256', 'outcome', 'recorded_at', 'recorded_by', 'schema_version')
    $namesOk = (($fNames -join ',') -ceq ($wantNames -join ','))
    $author = (Invoke-FxGit $fx.Bare @('log', '-1', '--format=%an', 'main', '--', $fRel)).Text.Trim()
    $subject = (Invoke-FxGit $fx.Bare @('log', '-1', '--format=%s', 'main', '--', $fRel)).Text.Trim()
    $atOk = $false
    if ($null -ne $fObj) {
        $atRaw = [string]$fObj.recorded_at
        $atParsed = [DateTimeOffset]::MinValue
        $atOk = ($atRaw -match '[+-]\d{2}:\d{2}$' -and [DateTimeOffset]::TryParse($atRaw, [ref]$atParsed))
    }
    $fieldsOk = ($null -ne $fObj -and $namesOk -and [int]$fObj.schema_version -eq 1 `
            -and [string]$fObj.job_id -ceq 'JOB-OUT-FAILED' `
            -and [string]$fObj.job_sha256 -ceq $shaOf['JOB-OUT-FAILED'] `
            -and [string]$fObj.outcome -ceq 'FAILED' -and [string]$fObj.recorded_by -ceq 'install-a' `
            -and $atOk -and $author -ceq 'PipelineOutcome' -and $subject -ceq 'outcome: FAILED JOB-OUT-FAILED')
    Write-OutcomeResult 'WRITER_FIELDS' $fieldsOk ('names={0} author={1} subject={2} at={3}' -f ($fNames -join ','), $author, $subject, $atOk)

    # ========== WRITER_IDEMPOTENT ==========
    $count2a = Get-FxBareCount $fx.Bare
    $m2 = Invoke-GitHubResidentOutcomeMaintenance -RepoRoot $fx.A
    $count2b = Get-FxBareCount $fx.Bare
    $idemOk = ([bool]$m2.Ok -and [string]$m2.Reason -eq 'NOTHING_TO_WRITE' -and $count2a -eq $count2b -and @($m2.Written).Count -eq 0)
    Write-OutcomeResult 'WRITER_IDEMPOTENT' $idemOk ('reason={0} commits={1}' -f [string]$m2.Reason, ($count2b - $count2a))

    # ========== WRITER_PUSH_FAILURE (through the dispatcher cycle) ==========
    $pfJob = 'JOB-OUT-PUSHFAIL'
    $pfSha = New-FxRandomSha
    Write-FxIntakeRecord -Repo $fx.A -JobId $pfJob -Lifecycle 'COMPLETED' -Sha $pfSha
    $badPush = Join-Path $fx.Root 'no-such-remote.git'
    [void](Invoke-FxGit $fx.A @('remote', 'set-url', '--push', 'origin', $badPush))
    $countPf0 = Get-FxBareCount $fx.Bare
    $cyc1 = Invoke-GitHubResidentDispatchCycle -RepoRoot $fx.A
    $countPf1 = Get-FxBareCount $fx.Bare
    $logPf = Get-FxLog $fx.A
    $failLogged = ($logPf -match ('OUTCOME_WRITE_FAILED job=' + [regex]::Escape($pfJob) + ' reason=OUTCOME_PUSH_FAILED'))
    $fileGone = -not (Test-Path -LiteralPath (Join-Path $fx.A ((Get-OutcomeRel $pfJob) -replace '/', '\')))
    $headA = (Invoke-FxGit $fx.A @('rev-parse', 'HEAD')).Text.Trim()
    $originA = (Invoke-FxGit $fx.A @('rev-parse', 'origin/main')).Text.Trim()
    $porcA = (Invoke-FxGit $fx.A @('status', '--porcelain')).Text.Trim()
    [void](Invoke-FxGit $fx.A @('config', '--unset', 'remote.origin.pushurl'))
    $cyc2 = Invoke-GitHubResidentDispatchCycle -RepoRoot $fx.A
    $countPf2 = Get-FxBareCount $fx.Bare
    $pfRecord = Get-FxBareFile $fx.Bare (Get-OutcomeRel $pfJob)
    $cyc1Written = 0
    if ($null -ne $cyc1.PSObject.Properties['Outcome'] -and $null -ne $cyc1.Outcome) { $cyc1Written = @($cyc1.Outcome.Written).Count }
    $pfOk = ($failLogged -and $fileGone -and $countPf1 -eq $countPf0 -and $headA -eq $originA -and [string]::IsNullOrEmpty($porcA) `
            -and $cyc1Written -eq 0 `
            -and [bool]$cyc1.Ok -eq [bool]$cyc2.Ok -and [string]$cyc1.Reason -eq [string]$cyc2.Reason `
            -and [string]$cyc1.Phase -eq 'CYCLE' -and $countPf2 -eq ($countPf0 + 1) -and $null -ne $pfRecord)
    Write-OutcomeResult 'WRITER_PUSH_FAILURE' $pfOk ('logged={0} gone={1} rolledBack={2} clean={3} cycle1={4}/{5}/{6} cycle2={7}/{8} later={9}' -f `
            $failLogged, $fileGone, ($headA -eq $originA), [string]::IsNullOrEmpty($porcA), [bool]$cyc1.Ok, [string]$cyc1.Reason, [string]$cyc1.Phase, `
            [bool]$cyc2.Ok, [string]$cyc2.Reason, ($null -ne $pfRecord))

    # ========== WRITER_SEAT_GUARD ==========
    [void](Publish-FxFiles -Author $fx.Author -Files @{ 'control/active-installation.json' = (Get-FxSeatBytes 'install-b') } -Message 'seat: claim install-b')
    $sgJob = 'JOB-OUT-SEATGUARD'
    Write-FxIntakeRecord -Repo $fx.A -JobId $sgJob -Lifecycle 'REJECTED' -Sha (New-FxRandomSha)
    [void](Invoke-FxGit $fx.A @('fetch', 'origin', '--prune'))
    $headSg0 = (Invoke-FxGit $fx.A @('rev-parse', 'HEAD')).Text.Trim()
    $countSg0 = Get-FxBareCount $fx.Bare
    $sg = Invoke-GitHubResidentOutcomeMaintenance -RepoRoot $fx.A
    $countSg1 = Get-FxBareCount $fx.Bare
    $headSg1 = (Invoke-FxGit $fx.A @('rev-parse', 'HEAD')).Text.Trim()
    $sgNoFile = -not (Test-Path -LiteralPath (Join-Path $fx.A ((Get-OutcomeRel $sgJob) -replace '/', '\')))
    $sgOk = ([string]$sg.Reason -eq 'SEAT_NOT_HELD' -and $countSg1 -eq $countSg0 -and $headSg1 -eq $headSg0 -and $sgNoFile `
            -and $null -eq (Get-FxBareFile $fx.Bare (Get-OutcomeRel $sgJob)))
    [void](Publish-FxFiles -Author $fx.Author -Files @{ 'control/active-installation.json' = (Get-FxSeatBytes 'install-a') } -Message 'seat: claim install-a')
    [void](Invoke-FxGit $fx.A @('fetch', 'origin', '--prune'))
    $sgLater = Invoke-GitHubResidentOutcomeMaintenance -RepoRoot $fx.A
    $sgLaterOk = (@($sgLater.Written) -contains $sgJob)
    Write-OutcomeResult 'WRITER_SEAT_GUARD' ($sgOk -and $sgLaterOk) ('reason={0} commits={1} headMoved={2} file={3} afterSeatBack={4}' -f `
            [string]$sg.Reason, ($countSg1 - $countSg0), ($headSg1 -ne $headSg0), (-not $sgNoFile), [string]$sgLater.Reason)

    # ========== WRITER_NO_OVERWRITE ==========
    $noJob = 'JOB-OUT-MISMATCH'
    $foreignSha = New-FxRandomSha
    $foreign = [ordered]@{
        schema_version = 1; job_id = $noJob; job_sha256 = $foreignSha; outcome = 'FAILED'
        recorded_at = '2026-11-30T10:00:00.0000000+09:00'; recorded_by = 'install-b'
    }
    $foreignBytes = (New-Object System.Text.UTF8Encoding $false).GetBytes((($foreign | ConvertTo-Json).TrimEnd()) + "`n")
    [void](Publish-FxFiles -Author $fx.Author -Files @{ (Get-OutcomeRel $noJob) = $foreignBytes } -Message 'outcome: FAILED JOB-OUT-MISMATCH (foreign)')
    $blob0 = Get-FxBareBlobId $fx.Bare (Get-OutcomeRel $noJob)
    $localSha = New-FxRandomSha
    Write-FxIntakeRecord -Repo $fx.A -JobId $noJob -Lifecycle 'COMPLETED' -Sha $localSha
    [void](Invoke-FxGit $fx.A @('fetch', 'origin', '--prune'))
    $countNo0 = Get-FxBareCount $fx.Bare
    $no1 = Invoke-GitHubResidentOutcomeMaintenance -RepoRoot $fx.A
    $no2 = Invoke-GitHubResidentOutcomeMaintenance -RepoRoot $fx.A
    $countNo1 = Get-FxBareCount $fx.Bare
    $blob1 = Get-FxBareBlobId $fx.Bare (Get-OutcomeRel $noJob)
    $localFile = Join-Path $fx.A ((Get-OutcomeRel $noJob) -replace '/', '\')
    $localBytesSame = $false
    if (Test-Path -LiteralPath $localFile) {
        $localBytesSame = ((Get-FxSha256 ([IO.File]::ReadAllBytes($localFile))) -eq (Get-FxSha256 $foreignBytes))
    }
    $logNo = Get-FxLog $fx.A
    $mmCount = Get-FxMatchCount $logNo ('OUTCOME_RECORD_HASH_MISMATCH job=' + $noJob + ' ')
    $noOk = ($blob0 -ne '' -and $blob0 -eq $blob1 -and $localBytesSame -and $countNo1 -eq $countNo0 -and $mmCount -eq 1 `
            -and -not (@($no1.Written) -contains $noJob) -and -not (@($no2.Written) -contains $noJob))
    Write-OutcomeResult 'WRITER_NO_OVERWRITE' $noOk ('blobSame={0} localSame={1} commits={2} mismatchLines={3}' -f `
            ($blob0 -eq $blob1), $localBytesSame, ($countNo1 - $countNo0), $mmCount)

    # ========== SUPPRESS_MATCH / SUPPRESS_MISMATCH / SUPPRESS_CORRUPT (installation B) ==========
    $pMatch = Get-FxPaperBytes 'JOB-OUT-SUP-MATCH'
    $pMis = Get-FxPaperBytes 'JOB-OUT-SUP-MISMATCH'
    $pBad = Get-FxPaperBytes 'JOB-OUT-SUP-CORRUPT'
    $shaMatch = Get-FxSha256 $pMatch
    $recMatch = [ordered]@{
        schema_version = 1; job_id = 'JOB-OUT-SUP-MATCH'; job_sha256 = $shaMatch; outcome = 'REJECTED'
        recorded_at = '2026-11-30T10:00:00.0000000+09:00'; recorded_by = 'install-a'
    }
    $recMis = [ordered]@{
        schema_version = 1; job_id = 'JOB-OUT-SUP-MISMATCH'; job_sha256 = (New-FxRandomSha); outcome = 'FAILED'
        recorded_at = '2026-11-30T10:00:00.0000000+09:00'; recorded_by = 'install-a'
    }
    $u8 = New-Object System.Text.UTF8Encoding $false
    [void](Publish-FxFiles -Author $fx.Author -Message 'papers + outcome records for suppression' -Files @{
            'jobs/inbox/JOB-OUT-SUP-MATCH.md'        = $pMatch
            'jobs/inbox/JOB-OUT-SUP-MISMATCH.md'     = $pMis
            'jobs/inbox/JOB-OUT-SUP-CORRUPT.md'      = $pBad
            (Get-OutcomeRel 'JOB-OUT-SUP-MATCH')     = $u8.GetBytes((($recMatch | ConvertTo-Json).TrimEnd()) + "`n")
            (Get-OutcomeRel 'JOB-OUT-SUP-MISMATCH')  = $u8.GetBytes((($recMis | ConvertTo-Json).TrimEnd()) + "`n")
            (Get-OutcomeRel 'JOB-OUT-SUP-CORRUPT')   = $u8.GetBytes("{ not json`n")
        })
    $syncB1 = Sync-GitHubResidentDispatchQueue -RepoRoot $fx.B
    $idsB1 = Get-FxQueueIds $fx.B
    $logB1 = Get-FxLog $fx.B
    $syncB2 = Sync-GitHubResidentDispatchQueue -RepoRoot $fx.B
    $idsB2 = Get-FxQueueIds $fx.B
    $logB2 = Get-FxLog $fx.B
    $traceLine = 'SYNC_INELIGIBLE job=JOB-OUT-SUP-MATCH reason=OUTCOME_RECORDED'
    $stampMatch = Get-GitHubResidentDispatchSyncIneligibleStampPath -RepoRoot $fx.B -ContentSha256 $shaMatch
    $stampText = ''
    if (Test-Path -LiteralPath $stampMatch) { $stampText = [string](Get-Content -LiteralPath $stampMatch -Raw) }
    $noFabB = -not (Test-Path -LiteralPath (Join-Path $fx.B '.pipeline-local\job-intake\jobs\JOB-OUT-SUP-MATCH.json'))
    $matchOk = ([bool]$syncB1.Ok -and [bool]$syncB2.Ok -and ($idsB1 -notcontains 'JOB-OUT-SUP-MATCH') -and ($idsB2 -notcontains 'JOB-OUT-SUP-MATCH') `
            -and (Get-FxMatchCount $logB1 $traceLine) -eq 1 -and (Get-FxMatchCount $logB2 $traceLine) -eq 1 `
            -and $stampText -match 'reason=OUTCOME_RECORDED' -and $noFabB)
    Write-OutcomeResult 'SUPPRESS_MATCH' $matchOk ('sync={0}/{1} queued={2} traces={3}->{4} stamp={5} noIntake={6}' -f `
            [string]$syncB1.Reason, [string]$syncB2.Reason, ($idsB2 -contains 'JOB-OUT-SUP-MATCH'), `
            (Get-FxMatchCount $logB1 $traceLine), (Get-FxMatchCount $logB2 $traceLine), ($stampText -match 'OUTCOME_RECORDED'), $noFabB)
    $misOk = ([bool]$syncB1.Ok -and ($idsB1 -contains 'JOB-OUT-SUP-MISMATCH') `
            -and (Get-FxMatchCount $logB2 'job=JOB-OUT-SUP-MISMATCH reason=OUTCOME_RECORDED') -eq 0)
    Write-OutcomeResult 'SUPPRESS_MISMATCH' $misOk ('queued={0}' -f ($idsB1 -contains 'JOB-OUT-SUP-MISMATCH'))
    $badOk = ([bool]$syncB1.Ok -and [string]$syncB1.Reason -eq 'SYNC_OK' -and ($idsB1 -contains 'JOB-OUT-SUP-CORRUPT') `
            -and (Get-FxMatchCount $logB2 'job=JOB-OUT-SUP-CORRUPT reason=OUTCOME_RECORDED') -eq 0)
    Write-OutcomeResult 'SUPPRESS_CORRUPT' $badOk ('sync={0} queued={1}' -f [string]$syncB1.Reason, ($idsB1 -contains 'JOB-OUT-SUP-CORRUPT'))

    # ========== NO_SWALLOW_E2E ==========
    # B leaves the earlier queued papers aside: give it a fresh local queue for the E2E.
    Save-GitHubResidentDispatchQueue -RepoRoot $fx.B -Queue (New-GitHubResidentDispatchEmptyQueue)
    $e2eJob = 'JOB-OUT-E2E-FAILED'
    $e2ePaper = Get-FxPaperBytes $e2eJob
    $e2eSha = Get-FxSha256 $e2ePaper
    [void](Publish-FxFiles -Author $fx.Author -Files @{ ('jobs/inbox/' + $e2eJob + '.md') = $e2ePaper } -Message 'issue E2E paper')
    # Installation A ends the job FAILED (local intake record), then its dispatcher cycle writes the record.
    Write-FxIntakeRecord -Repo $fx.A -JobId $e2eJob -Lifecycle 'FAILED' -Sha $e2eSha
    $cycA = Invoke-GitHubResidentDispatchCycle -RepoRoot $fx.A
    $cycAWritten = @()
    if ($null -ne $cycA.PSObject.Properties['Outcome'] -and $null -ne $cycA.Outcome) { $cycAWritten = @($cycA.Outcome.Written) }
    $e2eRecText = Get-FxBareFile $fx.Bare (Get-OutcomeRel $e2eJob)
    $e2eRec = ConvertFrom-GitHubResidentOutcomeText -Text ([string]$e2eRecText)
    $idsA = Get-FxQueueIds $fx.A
    # Seat moves to B; B syncs and must not offer the finished paper.
    [void](Publish-FxFiles -Author $fx.Author -Files @{ 'control/active-installation.json' = (Get-FxSeatBytes 'install-b') } -Message 'seat: claim install-b')
    Write-FxIdentity -Repo $fx.B -Id 'install-b' -Peer 'install-a'
    $syncE1 = Sync-GitHubResidentDispatchQueue -RepoRoot $fx.B
    $idsE1 = Get-FxQueueIds $fx.B
    $logE1 = Get-FxLog $fx.B
    $e2eTrace = (Get-FxMatchCount $logE1 ('SYNC_INELIGIBLE job=' + $e2eJob + ' reason=OUTCOME_RECORDED')) -eq 1
    $apprB = Join-Path $fx.B '.pipeline-local\approval-gate-state.json'
    $apprHas = $false
    if (Test-Path -LiteralPath $apprB) { $apprHas = ([string](Get-Content -LiteralPath $apprB -Raw) -match [regex]::Escape($e2eJob)) }
    $intakeB = Test-Path -LiteralPath (Join-Path $fx.B ('.pipeline-local\job-intake\jobs\' + $e2eJob + '.json'))
    # A brand-new paper issued afterwards is offered on B.
    $freshJob = 'JOB-OUT-E2E-FRESH'
    [void](Publish-FxFiles -Author $fx.Author -Files @{ ('jobs/inbox/' + $freshJob + '.md') = (Get-FxPaperBytes $freshJob) } -Message 'issue fresh paper')
    $syncE2 = Sync-GitHubResidentDispatchQueue -RepoRoot $fx.B
    $idsE2 = Get-FxQueueIds $fx.B
    $e2eOk = (($cycAWritten -contains $e2eJob) -and [bool]$e2eRec.Ok -and [string]$e2eRec.JobSha256 -eq $e2eSha `
            -and ($idsA -notcontains $e2eJob) `
            -and [bool]$syncE1.Ok -and ($idsE1 -notcontains $e2eJob) -and $e2eTrace -and -not $apprHas -and -not $intakeB `
            -and [bool]$syncE2.Ok -and ($idsE2 -contains $freshJob) -and ($idsE2 -notcontains $e2eJob))
    Write-OutcomeResult 'NO_SWALLOW_E2E' $e2eOk ('aCycle={0}/{1} recorded={2} bSync={3}/{4} offeredFinished={5} trace={6} fabricated={7} freshOffered={8}' -f `
            [string]$cycA.Phase, ($cycAWritten -join ','), [bool]$e2eRec.Ok, [string]$syncE1.Reason, [string]$syncE2.Reason, `
            (($idsE1 -contains $e2eJob) -or ($idsE2 -contains $e2eJob)), $e2eTrace, ($apprHas -or $intakeB), ($idsE2 -contains $freshJob))
}
catch {
    Write-Host ('VAL_OUTCOME_EXCEPTION=FAIL ' + $_.Exception.Message + ' at ' + $_.InvocationInfo.PositionMessage)
    $script:OutcomeFails++
}
finally {
    if ($null -ne $fx) {
        try { Remove-Item -LiteralPath $fx.Root -Recurse -Force -ErrorAction SilentlyContinue } catch { }
    }
}

Write-Host ('GITHUB_RESIDENT_OUTCOME_VALIDATION_RESULT fail={0}' -f $script:OutcomeFails)
if ($script:OutcomeFails -gt 0) { exit 1 }
exit 0
