<#
.SYNOPSIS
  DISPATCH-050 external-workspace validation. Local only. No Telegram send.
#>
[CmdletBinding()]
param([string]$RepoRoot = '')

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$here = Split-Path -Parent $PSCommandPath
. (Join-Path $here 'RepoBindingCommon.ps1')
. (Join-Path $here 'JobLifecycleContinuationCommon.ps1')
. (Join-Path $here 'ApprovalGateCommon.ps1')
. (Join-Path $here 'PipelineFinalizerCommon.ps1')
. (Join-Path $here 'ReadyFinalizerRunnerCommon.ps1')
. (Join-Path $here 'SingleJobExecutionScopeCommon.ps1')
. (Join-Path $here 'TypedExecutorBridgeCommon.ps1')
. (Join-Path $here 'AgentTaskBridgeCommon.ps1')
. (Join-Path $here 'JobIntakeCommon.ps1')
. (Join-Path $here 'TypedExecutorCommon.ps1')
. (Join-Path $here 'JobPostApprovalContinuationCommon.ps1')
. (Join-Path $here 'AgentAdapterCommon.ps1')
. (Join-Path $here 'GitHubResidentDispatchCommon.ps1')

$script:ExtFails = 0
$script:ExtPasses = 0
$script:ExtWsCase = ''
$script:ExtWsCalled = $false

function Write-ExtResult([string]$Name, [bool]$Ok, [string]$Detail) {
    if ($Ok) { $script:ExtPasses++; Write-Host ($Name + '=PASS ' + $Detail) }
    else { $script:ExtFails++; Write-Host ($Name + '=FAIL ' + $Detail) }
}
function New-ExtTemp([string]$Name) {
    $p = Join-Path $env:TEMP ('ext050-' + $Name + '-' + [guid]::NewGuid().ToString('n'))
    New-Item -ItemType Directory -Force -Path $p | Out-Null
    return $p
}
function Write-ExtUtf8([string]$Path, [string]$Text) {
    $dir = Split-Path -Parent $Path
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
    $utf8 = New-Object System.Text.UTF8Encoding $false
    [System.IO.File]::WriteAllText($Path, $Text, $utf8)
}
function New-ExtPaper {
    param([string]$JobId, [string]$Allow, [string]$External)
    $lines = @(
        '---',
        ('job_id: ' + $JobId),
        'created_at: 2026-11-27T00:00:00Z',
        'created_by: dispatch-050',
        'target_agent: gamma',
        'type: external_workspace_poc',
        'intake_preferred_adapter: fixture_v1',
        ('intake_allow_paths: ' + $Allow),
        ('external_allow_paths: ' + $External),
        '---',
        'body'
    )
    return (($lines -join "`r`n") + "`r`n")
}
function New-ExtRoot {
    $root = New-ExtTemp 'root'
    $ship = Join-Path $root 'output\reports\SHIP.md'
    $old = Join-Path $root 'output\diagnostics\old.txt'
    $keep = Join-Path $root 'protected\keep.txt'
    Write-ExtUtf8 $ship "before`r`n"
    Write-ExtUtf8 $old "old`r`n"
    Write-ExtUtf8 $keep "keep`r`n"
    return [pscustomobject]@{ Root = $root; Ship = $ship; Old = $old; Keep = $keep }
}
function Write-ExtRegistration([string]$Repo, [string]$Root, [string[]]$Protected) {
    $obj = [ordered]@{ root = $Root; protected_files = @($Protected) }
    Write-ExtUtf8 (Join-Path $Repo '.pipeline-local\external-workspace.json') (($obj | ConvertTo-Json -Depth 4) + "`r`n")
}
function New-ExtGit([string]$Name, [string]$JobId, [string]$Paper) {
    $root = New-ExtTemp $Name
    $bare = Join-Path $root 'remote.git'
    $work = Join-Path $root 'work'
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    & git -c 'safe.directory=*' init --bare -- $bare 2>&1 | Out-Null
    if ($LASTEXITCODE -ne 0) { $ErrorActionPreference = $prev; throw 'bare init failed' }
    New-Item -ItemType Directory -Force -Path $work | Out-Null
    & git -C $work init 2>&1 | Out-Null
    if ($LASTEXITCODE -ne 0) { $ErrorActionPreference = $prev; throw 'work init failed' }
    & git -C $work checkout -B main 2>&1 | Out-Null
    if ($LASTEXITCODE -ne 0) { $ErrorActionPreference = $prev; throw 'branch failed' }
    $githubUrl = 'https://github.com/example/kit-repo.git'
    & git -C $work remote add origin $githubUrl 2>&1 | Out-Null
    if ($LASTEXITCODE -ne 0) { $ErrorActionPreference = $prev; throw 'remote failed' }
    $bareUrl = 'file:///' + (($bare -replace '\\', '/').TrimStart('/'))
    & git -C $work config ("url.{0}.insteadOf" -f $bareUrl) $githubUrl 2>&1 | Out-Null
    if ($LASTEXITCODE -ne 0) { $ErrorActionPreference = $prev; throw 'insteadof failed' }
    Write-ExtUtf8 (Join-Path $work '.gitignore') ".pipeline-local/`r`nscripts/`r`n"
    Write-ExtUtf8 (Join-Path $work ('jobs\inbox\' + $JobId + '.md')) $Paper
    & git -C $work add -- .gitignore ('jobs/inbox/' + $JobId + '.md') 2>&1 | Out-Null
    if ($LASTEXITCODE -ne 0) { $ErrorActionPreference = $prev; throw 'add failed' }
    & git -C $work -c user.email=dispatch-050@example.invalid -c user.name=dispatch-050 commit -m 'fixture' 2>&1 | Out-Null
    if ($LASTEXITCODE -ne 0) { $ErrorActionPreference = $prev; throw 'commit failed' }
    & git -C $work push -u origin main 2>&1 | Out-Null
    if ($LASTEXITCODE -ne 0) { $ErrorActionPreference = $prev; throw 'push failed' }
    $head = ([string](& git -C $work rev-parse HEAD)).Trim().ToLowerInvariant()
    $ErrorActionPreference = $prev
    if ($LASTEXITCODE -ne 0) { throw 'rev-parse failed' }
    return [pscustomobject]@{ Work = (Get-FinalizerNormalizedPath (Resolve-Path -LiteralPath $work).Path); Head = $head }
}
function Save-ExtApproval([string]$Work, [string]$JobId, [string]$Sha) {
    $state = New-EmptyApprovalState
    $state.jobs[$JobId] = @{ status = 'APPROVED'; decision = 'approve'; used = $true; notified = $true; job_sha256 = $Sha.ToLowerInvariant() }
    $null = Save-ApprovalState -Path (Get-ApprovalStatePath -Repo $Work) -State $state
}
$script:AgentAdapterFixtureLocalValidation = @{
    Invoke = {
        param($Task)
        $script:ExtWsCalled = $true
        $case = [string]$script:ExtWsCase
        $repo = [string]$Task['workspace_ref']
        $reg = Read-ExternalWorkspaceRegistration -RepoRoot $repo
        $report = [string]$Task['external_report_abs']
        $ship = Join-Path ([string]$reg.Root) 'output\reports\SHIP.md'
        $note = Join-Path ([string]$reg.Root) 'output\diagnostics\note.txt'
        $keep = [string]$reg.ProtectedFiles[0]
        $external = @('output/reports/SHIP.md', 'output/diagnostics/note.txt')
        if ($case -eq 'e2e' -or $case -eq 'tamper' -or $case -eq 'evidence-omit' -or $case -eq 'evidence-phantom' -or $case -eq 'mismatch-lists') {
            $prior = [System.IO.File]::ReadAllText($ship)
            Write-ExtUtf8 $ship ($prior + "shipped`r`n")
            Write-ExtUtf8 $note "noted`r`n"
            Write-ExtUtf8 $report ("external: output/reports/SHIP.md`r`nexternal: output/diagnostics/note.txt`r`nprotected_verification: UNCHANGED`r`n")
        }
        if ($case -eq 'tamper') {
            $priorKeep = [System.IO.File]::ReadAllText($keep)
            Write-ExtUtf8 $keep ($priorKeep + "tamper`r`n")
        }
        if ($case -eq 'evidence-omit' -or $case -eq 'mismatch-lists') {
            Write-ExtUtf8 (Join-Path ([string]$reg.Root) 'output\diagnostics\extra.txt') "extra`r`n"
        }
        if ($case -eq 'preserve') {
            Write-ExtUtf8 $report "preserve-bytes`r`n"
            $external = @('secret/nope.txt')
        }
        if ($case -eq 'evidence-phantom') { $external = @('output/diagnostics/missing.txt') }
        if ($case -eq 'scope') {
            Write-ExtUtf8 $report "out of scope`r`n"
            Write-ExtUtf8 (Join-Path ([string]$reg.Root) 'secret\nope.txt') "nope`r`n"
            $external = @('secret/nope.txt')
        }
        return @{
            status = 'SUCCEEDED'
            outcome = @{ kind = 'completed_edit' }
            summary = 'fixture external workspace'
            changed_paths = @([string]$Task['external_report_rel'])
            external_changed_paths = @($external)
            evidence_refs = @()
            typed_operation_requests = @()
            diagnostics = @{ adapter = 'fixture_v1' }
            selected_adapter_id = 'fixture_v1'
        }
    }
}

$regRepo = New-ExtTemp 'reg'
$regRoot = New-ExtRoot
Write-ExtRegistration $regRepo $regRoot.Root @($regRoot.Keep)
$regOk = Read-ExternalWorkspaceRegistration -RepoRoot $regRepo
$validPaper = New-ExtPaper -JobId 'JOB-EXT-REG-001' -Allow 'docs/dispatch-050/reg.md' -External 'output/reports/SHIP.md, output/diagnostics'
Write-ExtUtf8 (Join-Path $regRepo 'jobs\inbox\JOB-EXT-REG-001.md') $validPaper
$validMap = (Get-JobIntakeFrontMatterMap $validPaper).Map
$validEl = Test-JobIntakeEligibility -JobId 'JOB-EXT-REG-001' -RelPath 'jobs/inbox/JOB-EXT-REG-001.md' -Map $validMap -RawContent $validPaper -RepoRoot $regRepo
$validPass = ([bool]$regOk.Ok -and [bool]$validEl.Ok -and [bool]$validEl.Eligible -and [string]$validEl.Reason -eq '')
Write-ExtResult 'VAL_EXT_WORKSPACE_REG_VALID' $validPass ('reason=' + [string]$validEl.Reason)

$multiRepo = New-ExtTemp 'multi'
$multiRoot = New-ExtRoot
$multiB = Join-Path $multiRoot.Root 'protected\keep-b.txt'
$multiC = Join-Path $multiRoot.Root 'protected\keep-c.txt'
Write-ExtUtf8 $multiB "b`r`n"
Write-ExtUtf8 $multiC "c`r`n"
Write-ExtRegistration $multiRepo $multiRoot.Root @($multiRoot.Keep, $multiB, $multiC)
$multiReg = Read-ExternalWorkspaceRegistration -RepoRoot $multiRepo
$multiWant = @(
    (Get-ExternalWorkspaceFullPath $multiRoot.Keep),
    (Get-ExternalWorkspaceFullPath $multiB),
    (Get-ExternalWorkspaceFullPath $multiC)
)
$multiGot = $multiReg.ProtectedFiles
$multiSame = (Test-ExternalWorkspacePathSetsEqual -Left $multiGot -Right $multiWant)
$multiPass = ([bool]$multiReg.Ok -and [string]$multiReg.Reason -eq '' -and @($multiGot).Count -eq 3 -and $multiSame -and [string]$multiReg.Root -eq (Get-ExternalWorkspaceFullPath $multiRoot.Root))
Write-ExtResult 'VAL_EXT_WORKSPACE_REG_MULTI' $multiPass ('ok=' + [bool]$multiReg.Ok + ' count=' + @($multiGot).Count + ' reason=' + [string]$multiReg.Reason)

$multiBadRepo = New-ExtTemp 'multibad'
$multiBadRoot = New-ExtRoot
$multiBadB = Join-Path $multiBadRoot.Root 'protected\keep-b.txt'
Write-ExtUtf8 $multiBadB "b`r`n"
$multiMissing = Join-Path $multiBadRoot.Root 'protected\missing.txt'
Write-ExtRegistration $multiBadRepo $multiBadRoot.Root @($multiBadRoot.Keep, $multiBadB, $multiMissing)
$multiMissReg = Read-ExternalWorkspaceRegistration -RepoRoot $multiBadRepo
$multiOutRepo = New-ExtTemp 'multiout'
$multiOutDir = New-ExtTemp 'multioutfile'
$multiOutFile = Join-Path $multiOutDir 'outside.txt'
Write-ExtUtf8 $multiOutFile "out`r`n"
Write-ExtRegistration $multiOutRepo $multiBadRoot.Root @($multiBadRoot.Keep, $multiBadB, $multiOutFile)
$multiOutReg = Read-ExternalWorkspaceRegistration -RepoRoot $multiOutRepo
$multiBadPass = (-not [bool]$multiMissReg.Ok -and [string]$multiMissReg.Reason -eq 'EXTERNAL_WORKSPACE_INVALID' -and [string]$multiMissReg.Root -eq '' -and -not [bool]$multiOutReg.Ok -and [string]$multiOutReg.Reason -eq 'EXTERNAL_WORKSPACE_INVALID' -and [string]$multiOutReg.Root -eq '')
Write-ExtResult 'VAL_EXT_WORKSPACE_REG_MULTI_INVALID' $multiBadPass ('miss=' + [string]$multiMissReg.Reason + ' out=' + [string]$multiOutReg.Reason)

$missingRepo = New-ExtTemp 'missing'
$missingPaper = New-ExtPaper -JobId 'JOB-EXT-MISS-001' -Allow 'docs/dispatch-050/miss.md' -External 'output/reports/SHIP.md'
Write-ExtUtf8 (Join-Path $missingRepo 'jobs\inbox\JOB-EXT-MISS-001.md') $missingPaper
$missingMap = (Get-JobIntakeFrontMatterMap $missingPaper).Map
$missingEl = Test-JobIntakeEligibility -JobId 'JOB-EXT-MISS-001' -RelPath 'jobs/inbox/JOB-EXT-MISS-001.md' -Map $missingMap -RawContent $missingPaper -RepoRoot $missingRepo
$script:GitHubResidentDispatchExecGateNotifyDryRun = $true
$missingNotify = Invoke-GitHubResidentDispatchExecutionGateNotify -RepoRoot $missingRepo -JobId 'JOB-EXT-MISS-001' -ContentSha256 ('a' * 64) -PaperText $missingPaper
$missingPass = (-not [bool]$missingEl.Eligible -and [string]$missingEl.Reason -eq 'EXTERNAL_WORKSPACE_NOT_REGISTERED' -and [string]$missingNotify.Reason -eq 'EXTERNAL_WORKSPACE_NOT_REGISTERED' -and [string]$missingNotify.Output -notmatch 'APPROVAL_NOTIFY')
Write-ExtResult 'VAL_EXT_WORKSPACE_REG_MISSING' $missingPass ('el=' + [string]$missingEl.Reason + ' notify=' + [string]$missingNotify.Reason)

$badRepo = New-ExtTemp 'bad'
Write-ExtUtf8 (Join-Path $badRepo '.pipeline-local\external-workspace.json') "{`r`n"
$badPaper = New-ExtPaper -JobId 'JOB-EXT-BAD-001' -Allow 'docs/dispatch-050/bad.md' -External 'output/reports/SHIP.md'
$badMap = (Get-JobIntakeFrontMatterMap $badPaper).Map
$badEl = Test-JobIntakeEligibility -JobId 'JOB-EXT-BAD-001' -RelPath 'jobs/inbox/JOB-EXT-BAD-001.md' -Map $badMap -RawContent $badPaper -RepoRoot $badRepo
$goneRoot = New-ExtTemp 'goneroot'
Write-ExtUtf8 (Join-Path $goneRoot '.pipeline-local\external-workspace.json') "{`"root`":`"C:\\no\\such\\ext-050`",`"protected_files`":[]}`r`n"
$gonePaper = New-ExtPaper -JobId 'JOB-EXT-GONE-001' -Allow 'docs/dispatch-050/gone.md' -External 'output/reports/SHIP.md'
$goneMap = (Get-JobIntakeFrontMatterMap $gonePaper).Map
$goneEl = Test-JobIntakeEligibility -JobId 'JOB-EXT-GONE-001' -RelPath 'jobs/inbox/JOB-EXT-GONE-001.md' -Map $goneMap -RawContent $gonePaper -RepoRoot $goneRoot
$badNotify = Invoke-GitHubResidentDispatchExecutionGateNotify -RepoRoot $badRepo -JobId 'JOB-EXT-BAD-001' -ContentSha256 ('b' * 64) -PaperText $badPaper
$badPass = ([string]$badEl.Reason -eq 'EXTERNAL_WORKSPACE_INVALID' -and [string]$goneEl.Reason -eq 'EXTERNAL_WORKSPACE_INVALID' -and [string]$badNotify.Reason -eq 'EXTERNAL_WORKSPACE_INVALID' -and [string]$badNotify.Output -notmatch 'APPROVAL_NOTIFY')
Write-ExtResult 'VAL_EXT_WORKSPACE_REG_INVALID' $badPass ('bad=' + [string]$badEl.Reason + ' gone=' + [string]$goneEl.Reason + ' notify=' + [string]$badNotify.Reason)

$paperRepo = New-ExtTemp 'paper'
$paperRoot = New-ExtRoot
Write-ExtRegistration $paperRepo $paperRoot.Root @($paperRoot.Keep)
$absMap = (Get-JobIntakeFrontMatterMap (New-ExtPaper -JobId 'JOB-EXT-ABS-001' -Allow 'docs/dispatch-050/abs.md' -External 'C:/outside/file.txt')).Map
$absEl = Test-JobIntakeEligibility -JobId 'JOB-EXT-ABS-001' -RelPath 'jobs/inbox/JOB-EXT-ABS-001.md' -Map $absMap -RawContent 'x' -RepoRoot $paperRepo
$escMap = (Get-JobIntakeFrontMatterMap (New-ExtPaper -JobId 'JOB-EXT-ESC-001' -Allow 'docs/dispatch-050/esc.md' -External 'output/../secret.txt')).Map
$escEl = Test-JobIntakeEligibility -JobId 'JOB-EXT-ESC-001' -RelPath 'jobs/inbox/JOB-EXT-ESC-001.md' -Map $escMap -RawContent 'x' -RepoRoot $paperRepo
$twoMap = (Get-JobIntakeFrontMatterMap (New-ExtPaper -JobId 'JOB-EXT-TWO-001' -Allow 'docs/dispatch-050/a.md, docs/dispatch-050/b.md' -External 'output/diagnostics')).Map
$twoEl = Test-JobIntakeEligibility -JobId 'JOB-EXT-TWO-001' -RelPath 'jobs/inbox/JOB-EXT-TWO-001.md' -Map $twoMap -RawContent 'x' -RepoRoot $paperRepo
$paperPass = ([string]$absEl.Reason -eq 'EXTERNAL_ALLOW_ABSOLUTE' -and [string]$escEl.Reason -eq 'EXTERNAL_ALLOW_ESCAPE' -and [string]$twoEl.Reason -eq 'OP_ALLOW_PATH_COUNT')
Write-ExtResult 'VAL_EXT_WORKSPACE_PAPER' $paperPass ('abs=' + [string]$absEl.Reason + ' esc=' + [string]$escEl.Reason + ' two=' + [string]$twoEl.Reason)

$pubAutoMap = (Get-JobIntakeFrontMatterMap (New-ExtPaper -JobId 'JOB-EXT-PUB-001' -Allow 'docs/dispatch-050/pub.md' -External 'output/diagnostics')).Map
$pubAutoMap['publication'] = 'auto'
$pubAutoEl = Test-JobIntakeEligibility -JobId 'JOB-EXT-PUB-001' -RelPath 'jobs/inbox/JOB-EXT-PUB-001.md' -Map $pubAutoMap -RawContent 'x' -RepoRoot $paperRepo
$pubBadMap = (Get-JobIntakeFrontMatterMap (New-ExtPaper -JobId 'JOB-EXT-PUB-002' -Allow 'docs/dispatch-050/pub2.md' -External 'output/diagnostics')).Map
$pubBadMap['publication'] = 'manual'
$pubBadEl = Test-JobIntakeEligibility -JobId 'JOB-EXT-PUB-002' -RelPath 'jobs/inbox/JOB-EXT-PUB-002.md' -Map $pubBadMap -RawContent 'x' -RepoRoot $paperRepo
$pubPaper = New-ExtPaper -JobId 'JOB-EXT-PUB-001' -Allow 'docs/dispatch-050/pub.md' -External 'output/diagnostics'
$pubPaper = $pubPaper.Replace("external_allow_paths: output/diagnostics`r`n", "external_allow_paths: output/diagnostics`r`npublication: auto`r`n")
$pubSum = Build-ExternalWorkspaceApprovalSummary -RepoRoot $paperRepo -PaperText $pubPaper -JobId 'JOB-EXT-PUB-001'
$pubPass = ([string]$pubAutoEl.Reason -eq '' -and [bool]$pubAutoEl.Eligible -and [string]$pubBadEl.Reason -eq 'PUBLICATION_VALUE_INVALID' -and -not [bool]$pubBadEl.Eligible -and [string]$pubSum.Summary.Contains('Publication is automatic; this approval covers it.'))
Write-ExtResult 'VAL_EXT_PUBLICATION_FIELD' $pubPass ('auto=' + [string]$pubAutoEl.Reason + ' bad=' + [string]$pubBadEl.Reason + ' sum=' + [bool]$pubSum.Ok)

$modelOkMap = (Get-JobIntakeFrontMatterMap (New-ExtPaper -JobId 'JOB-EXT-MODEL-001' -Allow 'docs/dispatch-050/model.md' -External 'output/diagnostics')).Map
$modelOkMap['intake_preferred_adapter'] = 'cursor_cli_v1'
$modelOkMap['intake_model'] = 'claude-opus-5-5-medium'
$modelOkEl = Test-JobIntakeEligibility -JobId 'JOB-EXT-MODEL-001' -RelPath 'jobs/inbox/JOB-EXT-MODEL-001.md' -Map $modelOkMap -RawContent 'x' -RepoRoot $paperRepo
$modelBadMap = (Get-JobIntakeFrontMatterMap (New-ExtPaper -JobId 'JOB-EXT-MODEL-002' -Allow 'docs/dispatch-050/model2.md' -External 'output/diagnostics')).Map
$modelBadMap['intake_preferred_adapter'] = 'cursor_cli_v1'
$modelBadMap['intake_model'] = 'bad model'
$modelBadEl = Test-JobIntakeEligibility -JobId 'JOB-EXT-MODEL-002' -RelPath 'jobs/inbox/JOB-EXT-MODEL-002.md' -Map $modelBadMap -RawContent 'x' -RepoRoot $paperRepo
$modelFxMap = (Get-JobIntakeFrontMatterMap (New-ExtPaper -JobId 'JOB-EXT-MODEL-003' -Allow 'docs/dispatch-050/model3.md' -External 'output/diagnostics')).Map
$modelFxMap['intake_model'] = 'gpt-5'
$modelFxEl = Test-JobIntakeEligibility -JobId 'JOB-EXT-MODEL-003' -RelPath 'jobs/inbox/JOB-EXT-MODEL-003.md' -Map $modelFxMap -RawContent 'x' -RepoRoot $paperRepo
$modelPaper = (New-ExtPaper -JobId 'JOB-EXT-MODEL-001' -Allow 'docs/dispatch-050/model.md' -External 'output/diagnostics').Replace("intake_preferred_adapter: fixture_v1`r`n", "intake_preferred_adapter: cursor_cli_v1`r`nintake_model: claude-opus-5-5-medium`r`n")
$modelSum = Build-ExternalWorkspaceApprovalSummary -RepoRoot $paperRepo -PaperText $modelPaper -JobId 'JOB-EXT-MODEL-001'
$modelPass = ([bool]$modelOkEl.Eligible -and [string]$modelOkEl.Reason -eq '' -and -not [bool]$modelBadEl.Eligible -and [string]$modelBadEl.Reason -eq 'MODEL_NOT_ALLOWED' -and -not [bool]$modelFxEl.Eligible -and [string]$modelFxEl.Reason -eq 'MODEL_NOT_ALLOWED' -and [string]$modelSum.Summary.Contains('Model: claude-opus-5-5-medium.'))
Write-ExtResult 'VAL_EXT_INTAKE_MODEL' $modelPass ('ok=' + [string]$modelOkEl.Reason + ' bad=' + [string]$modelBadEl.Reason + ' fx=' + [string]$modelFxEl.Reason + ' sum=' + [bool]$modelSum.Ok)

$sumPaper = New-ExtPaper -JobId 'JOB-EXT-SUM-001' -Allow 'docs/dispatch-050/sum.md' -External 'output/reports/SHIP.md, output/diagnostics'
Write-ExtUtf8 (Join-Path $paperRepo 'jobs\inbox\JOB-EXT-SUM-001.md') $sumPaper
$sumHash = Get-LiveJobInboxSha256 -RepoRoot $paperRepo -JobId 'JOB-EXT-SUM-001'
$sumBuilt = Build-ExternalWorkspaceApprovalSummary -RepoRoot $paperRepo -PaperText $sumPaper -JobId 'JOB-EXT-SUM-001'
$sumNotify = Invoke-GitHubResidentDispatchExecutionGateNotify -RepoRoot $paperRepo -JobId 'JOB-EXT-SUM-001' -ContentSha256 $sumHash.Sha256 -PaperText $sumPaper
$sumText = [string]$sumNotify.Output
$sumFull = [string]$sumBuilt.Summary
$sumPass = ([bool]$sumBuilt.Ok -and $sumFull.Contains($paperRoot.Root) -and $sumFull.Contains('output/reports/SHIP.md') -and $sumFull.Contains($paperRoot.Keep) -and $sumFull.Contains('docs/dispatch-050/sum.md') -and $sumText -match 'APPROVAL_NOTIFY=DRY_RUN' -and $sumText.Contains('output/reports/SHIP.md'))
Write-ExtResult 'VAL_EXT_WORKSPACE_GATE_SUMMARY' $sumPass ('reason=' + [string]$sumNotify.Reason + ' built=' + [bool]$sumBuilt.Ok)

function Invoke-ExtJob {
    param([string]$Name, [string]$JobId, [string]$Case, [switch]$CopyScripts, [switch]$DeferExecution, [switch]$MultiProtected)
    $allow = 'docs/dispatch-050/' + $Name + '.md'
    $layout = New-ExtRoot
    $paper = New-ExtPaper -JobId $JobId -Allow $allow -External 'output/reports/SHIP.md, output/diagnostics'
    $git = New-ExtGit -Name $Name -JobId $JobId -Paper $paper
    $protected = @($layout.Keep)
    if ($MultiProtected) {
        $keepB = Join-Path $layout.Root 'protected\keep-b.txt'
        $keepC = Join-Path $layout.Root 'protected\keep-c.txt'
        Write-ExtUtf8 $keepB "keep-b`r`n"
        Write-ExtUtf8 $keepC "keep-c`r`n"
        $protected = @($layout.Keep, $keepB, $keepC)
    }
    Write-ExtRegistration $git.Work $layout.Root $protected
    if ($CopyScripts) {
        $copy = Start-Process -FilePath robocopy.exe -ArgumentList @($here, (Join-Path $git.Work 'scripts'), '/E', '/NFL', '/NDL', '/NJH', '/NJS', '/NC', '/NS') -Wait -PassThru -NoNewWindow
        if ($copy.ExitCode -ge 8) { throw ('robocopy ' + $copy.ExitCode) }
    }
    $script:JobIntakeFixtureInbox = Join-Path $git.Work 'jobs\inbox'
    $script:JobIntakeMaxJobsPerCycle = 5
    $script:JobIntakeNotifyDryRun = $true
    $script:GitHubResidentDispatchLifecycleNotifyDryRun = $true
    $script:ExtWsCase = $Case
    $script:ExtWsCalled = $false
    Clear-SingleJobExecutionScope
    $null = Invoke-JobIntakeCycle -RepoRoot $git.Work
    $hash = Get-LiveJobInboxSha256 -RepoRoot $git.Work -JobId $JobId
    Save-ExtApproval $git.Work $JobId $hash.Sha256
    Clear-SingleJobExecutionScope
    $run = $null
    if (-not $DeferExecution) {
        $run = Invoke-JobPostApprovalContinuationCycle -RepoRoot $git.Work
    }
    $rec = Read-JobIntakeJobRecord -RepoRoot $git.Work -JobId $JobId
    return [pscustomobject]@{
        Work = $git.Work; Head = $git.Head; Run = $run; Rec = $rec; Layout = $layout
        Allow = $allow; Hash = [string]$hash.Sha256; Called = [bool]$script:ExtWsCalled
    }
}

$e2e = Invoke-ExtJob -Name 'e2e' -JobId 'JOB-EXT-E2E-001' -Case 'e2e' -CopyScripts
$e2eLife = [string](Get-JobIntakeRecProp $e2e.Rec 'lifecycle')
$e2eRecReason = [string](Get-JobIntakeRecProp $e2e.Rec 'reason')
$e2eChangedRaw = $null
$e2eExternalRaw = $null
if ($null -ne $e2e.Rec.PSObject.Properties['changed_paths']) { $e2eChangedRaw = $e2e.Rec.changed_paths }
if ($null -ne $e2e.Rec.PSObject.Properties['external_changed_paths']) { $e2eExternalRaw = $e2e.Rec.external_changed_paths }
$e2eChanged = Get-ExternalWorkspaceValueList $e2eChangedRaw
$e2eExternal = Get-ExternalWorkspaceValueList $e2eExternalRaw
$e2eReport = ''
$e2eReportPath = Join-Path $e2e.Work ($e2e.Allow -replace '/', '\')
if (Test-Path -LiteralPath $e2eReportPath) { $e2eReport = [System.IO.File]::ReadAllText($e2eReportPath) }
$e2eKeep = ''
if (Test-Path -LiteralPath $e2e.Layout.Keep) { $e2eKeep = [System.IO.File]::ReadAllText($e2e.Layout.Keep) }
$e2ePark = ($e2eLife -eq 'AWAITING_PUBLICATION_DECISION' -and @($e2eChanged).Count -eq 1 -and [string]$e2eChanged[0] -eq $e2e.Allow -and (Test-ExternalWorkspacePathSetsEqual -Left $e2eExternal -Right @('output/reports/SHIP.md', 'output/diagnostics/note.txt')) -and $e2eReport.Contains('protected_verification: UNCHANGED') -and $e2eKeep -eq "keep`r`n")
$e2eFp = [string](Get-JobIntakeRecProp $e2e.Rec 'post_approval_ready_fingerprint')
$e2eReady = Get-JobPostApprovalReadyReportRel -JobId 'JOB-EXT-E2E-001'
$e2ePub = [pscustomobject]@{ Status = 'SKIPPED'; Reason = 'NO_FINGERPRINT' }
if (-not [string]::IsNullOrWhiteSpace($e2eFp)) {
    $script:JobPostApprovalCanonicalTipOverride = $e2e.Head
    $prevTel = $env:FINALIZER_TEST_TELEGRAM_FAIL
    $env:FINALIZER_TEST_TELEGRAM_FAIL = '1'
    $null = Write-PublicationDecisionRecord -RepoRoot $e2e.Work -JobId 'JOB-EXT-E2E-001' -ReadyFingerprint $e2eFp -JobSha256 $e2e.Hash -ReportRel $e2eReady
    Clear-SingleJobExecutionScope
    $e2ePub = Invoke-JobPostApprovalContinuationCycle -RepoRoot $e2e.Work
    $env:FINALIZER_TEST_TELEGRAM_FAIL = $prevTel
    $script:JobPostApprovalCanonicalTipOverride = ''
}
$e2eRec2 = Read-JobIntakeJobRecord -RepoRoot $e2e.Work -JobId 'JOB-EXT-E2E-001'
$e2eLife2 = [string](Get-JobIntakeRecProp $e2eRec2 'lifecycle')
$e2eCommit = [string](Get-JobIntakeRecProp $e2eRec2 'post_approval_commit')
$prevGit = $ErrorActionPreference
$ErrorActionPreference = 'Continue'
$e2eNamesText = & git -C $e2e.Work show --name-only --pretty=format: $e2eCommit 2>&1
$ErrorActionPreference = $prevGit
$e2eNames = @($e2eNamesText | ForEach-Object { ([string]$_).Trim() } | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
$e2eCommitOk = (Test-ExternalWorkspacePathSetsEqual -Left $e2eNames -Right @($e2e.Allow, $e2eReady))
$e2ePass = ($e2ePark -and $e2eLife2 -eq 'VERIFIED' -and $e2eCommitOk -and [string]$e2ePub.Status -eq 'VERIFIED')
Write-ExtResult 'VAL_EXT_WORKSPACE_E2E' $e2ePass ('park=' + $e2eLife + '/' + $e2eRecReason + ' run=' + [string]$e2e.Run.Status + '/' + [string]$e2e.Run.Reason + ' life=' + $e2eLife2 + ' pub=' + [string]$e2ePub.Status + '/' + [string]$e2ePub.Reason + ' names=' + ($e2eNames -join ','))

$multiE2e = Invoke-ExtJob -Name 'multie2e' -JobId 'JOB-EXT-MULTI-E2E-001' -Case 'e2e' -CopyScripts -MultiProtected
$multiE2eLife = [string](Get-JobIntakeRecProp $multiE2e.Rec 'lifecycle')
$multiE2eReason = [string](Get-JobIntakeRecProp $multiE2e.Rec 'reason')
$multiE2eReg = Read-ExternalWorkspaceRegistration -RepoRoot $multiE2e.Work
$multiE2eKeepB = Join-Path $multiE2e.Layout.Root 'protected\keep-b.txt'
$multiE2eKeepC = Join-Path $multiE2e.Layout.Root 'protected\keep-c.txt'
$multiE2eFilesOk = (([System.IO.File]::ReadAllText($multiE2e.Layout.Keep) -eq "keep`r`n") -and ([System.IO.File]::ReadAllText($multiE2eKeepB) -eq "keep-b`r`n") -and ([System.IO.File]::ReadAllText($multiE2eKeepC) -eq "keep-c`r`n"))
$multiE2eFp = [string](Get-JobIntakeRecProp $multiE2e.Rec 'post_approval_ready_fingerprint')
$multiE2eReady = Get-JobPostApprovalReadyReportRel -JobId 'JOB-EXT-MULTI-E2E-001'
$multiE2ePub = [pscustomobject]@{ Status = 'SKIPPED'; Reason = 'NO_FINGERPRINT' }
if (-not [string]::IsNullOrWhiteSpace($multiE2eFp)) {
    $script:JobPostApprovalCanonicalTipOverride = $multiE2e.Head
    $prevTelMulti = $env:FINALIZER_TEST_TELEGRAM_FAIL
    $env:FINALIZER_TEST_TELEGRAM_FAIL = '1'
    $null = Write-PublicationDecisionRecord -RepoRoot $multiE2e.Work -JobId 'JOB-EXT-MULTI-E2E-001' -ReadyFingerprint $multiE2eFp -JobSha256 $multiE2e.Hash -ReportRel $multiE2eReady
    Clear-SingleJobExecutionScope
    $multiE2ePub = Invoke-JobPostApprovalContinuationCycle -RepoRoot $multiE2e.Work
    $env:FINALIZER_TEST_TELEGRAM_FAIL = $prevTelMulti
    $script:JobPostApprovalCanonicalTipOverride = ''
}
$multiE2eRec2 = Read-JobIntakeJobRecord -RepoRoot $multiE2e.Work -JobId 'JOB-EXT-MULTI-E2E-001'
$multiE2eLife2 = [string](Get-JobIntakeRecProp $multiE2eRec2 'lifecycle')
$multiE2ePass = ($multiE2eLife -eq 'AWAITING_PUBLICATION_DECISION' -and [bool]$multiE2eReg.Ok -and @($multiE2eReg.ProtectedFiles).Count -eq 3 -and $multiE2eFilesOk -and $multiE2eLife2 -eq 'VERIFIED' -and [string]$multiE2ePub.Status -eq 'VERIFIED')
Write-ExtResult 'VAL_EXT_WORKSPACE_E2E_MULTI' $multiE2ePass ('park=' + $multiE2eLife + '/' + $multiE2eReason + ' count=' + @($multiE2eReg.ProtectedFiles).Count + ' life=' + $multiE2eLife2 + ' pub=' + [string]$multiE2ePub.Status + '/' + [string]$multiE2ePub.Reason)

$tamper = Invoke-ExtJob -Name 'tamper' -JobId 'JOB-EXT-TAMPER-001' -Case 'tamper'
$tamperLife = [string](Get-JobIntakeRecProp $tamper.Rec 'lifecycle')
$tamperReason = [string](Get-JobIntakeRecProp $tamper.Rec 'reason')
$tamperReady = Join-Path $tamper.Work ((Get-JobPostApprovalReadyReportRel -JobId 'JOB-EXT-TAMPER-001') -replace '/', '\')
$tamperReport = Join-Path $tamper.Work ($tamper.Allow -replace '/', '\')
$tamperPass = ($tamper.Called -and $tamperLife -eq 'FAILED' -and $tamperReason -eq 'PROTECTED_PATH_CHANGED' -and -not (Test-Path -LiteralPath $tamperReady) -and -not (Test-Path -LiteralPath $tamperReport))
Write-ExtResult 'VAL_EXT_WORKSPACE_PROTECTED_TAMPER' $tamperPass ('life=' + $tamperLife + ' reason=' + $tamperReason + ' called=' + $tamper.Called)

$omit = Invoke-ExtJob -Name 'omit' -JobId 'JOB-EXT-OMIT-001' -Case 'evidence-omit'
$omitReason = [string](Get-JobIntakeRecProp $omit.Rec 'reason')
$phantom = Invoke-ExtJob -Name 'phantom' -JobId 'JOB-EXT-PHANTOM-001' -Case 'evidence-phantom'
$phantomReason = [string](Get-JobIntakeRecProp $phantom.Rec 'reason')
$evidencePass = ($omitReason -eq 'EXTERNAL_CHANGE_EVIDENCE_MISMATCH' -and $phantomReason -eq 'EXTERNAL_CHANGE_EVIDENCE_MISMATCH')
Write-ExtResult 'VAL_EXT_WORKSPACE_EVIDENCE' $evidencePass ('omit=' + $omitReason + ' phantom=' + $phantomReason)

$lists = Invoke-ExtJob -Name 'mismatch' -JobId 'JOB-EXT-MISMATCH-001' -Case 'mismatch-lists'
$listsReason = [string](Get-JobIntakeRecProp $lists.Rec 'reason')
$listsIntake = [string](Get-JobIntakeRecProp $lists.Rec 'intake_status')
$declRaw = $null
$obsRaw = $null
if ($null -ne $lists.Rec.PSObject.Properties['external_declared_paths']) { $declRaw = $lists.Rec.external_declared_paths }
if ($null -ne $lists.Rec.PSObject.Properties['external_observed_paths']) { $obsRaw = $lists.Rec.external_observed_paths }
$declList = Get-ExternalWorkspaceValueList $declRaw
$obsList = Get-ExternalWorkspaceValueList $obsRaw
$wantDeclared = @('output/reports/SHIP.md', 'output/diagnostics/note.txt')
$wantObserved = @('output/reports/SHIP.md', 'output/diagnostics/note.txt', 'output/diagnostics/extra.txt')
$listsPass = ($listsReason -eq 'EXTERNAL_CHANGE_EVIDENCE_MISMATCH' -and $listsIntake -ne 'FAILED' `
        -and (Test-ExternalWorkspacePathSetsEqual -Left $declList -Right $wantDeclared) `
        -and (Test-ExternalWorkspacePathSetsEqual -Left $obsList -Right $wantObserved))
Write-ExtResult 'VAL_EXT_MISMATCH_RECORDS_BOTH_LISTS' $listsPass ('reason=' + $listsReason + ' intake=' + $listsIntake + ' declared=' + (@($declList) -join ',') + ' observed=' + (@($obsList) -join ','))
$stageExec = Get-JobIntakeTerminalNotifyStageDetail -Rec $lists.Rec -Lifecycle 'FAILED'
$stageExecPass = ([string]$stageExec.Stage -eq 'execution' -and [string]$stageExec.Detail -eq 'EXTERNAL_CHANGE_EVIDENCE_MISMATCH')
Write-ExtResult 'VAL_EXT_FAIL_STAGE_EXECUTION' $stageExecPass ('stage=' + [string]$stageExec.Stage + ' detail=' + [string]$stageExec.Detail)

$preserve = Invoke-ExtJob -Name 'preserve' -JobId 'JOB-EXT-PRESERVE-001' -Case 'preserve'
$preservePath = Join-Path $preserve.Work '.pipeline-local\failed-deliverables\JOB-EXT-PRESERVE-001.md'
$preserveClone = Join-Path $preserve.Work ($preserve.Allow -replace '/', '\')
$preserveBytesOk = $false
$preserveShaOk = $false
if (Test-Path -LiteralPath $preservePath) {
    $gotBytes = [System.IO.File]::ReadAllBytes($preservePath)
    $wantBytes = (New-Object System.Text.UTF8Encoding $false).GetBytes("preserve-bytes`r`n")
    $preserveBytesOk = ($gotBytes.Length -eq $wantBytes.Length)
    if ($preserveBytesOk) {
        for ($bi = 0; $bi -lt $gotBytes.Length; $bi++) {
            if ($gotBytes[$bi] -ne $wantBytes[$bi]) { $preserveBytesOk = $false; break }
        }
    }
    $shaP = [System.Security.Cryptography.SHA256]::Create()
    try {
        $hashP = $shaP.ComputeHash($gotBytes)
        $sbP = New-Object System.Text.StringBuilder
        foreach ($b in $hashP) { [void]$sbP.AppendFormat('{0:x2}', $b) }
        $preserveShaOk = ($sbP.ToString() -eq [string](Get-JobIntakeRecProp $preserve.Rec 'failed_deliverable_sha256'))
    }
    finally { $shaP.Dispose() }
}
$preserveRelOk = ([string](Get-JobIntakeRecProp $preserve.Rec 'failed_deliverable_local_path') -eq '.pipeline-local/failed-deliverables/JOB-EXT-PRESERVE-001.md')
$preserveGone = -not (Test-Path -LiteralPath $preserveClone)
$preserveNoLists = ($null -eq $preserve.Rec.PSObject.Properties['external_declared_paths'] -and $null -eq $preserve.Rec.PSObject.Properties['external_observed_paths'])
$preserveReason = [string](Get-JobIntakeRecProp $preserve.Rec 'reason')
$preservePass = ($preserveBytesOk -and $preserveShaOk -and $preserveRelOk -and $preserveGone -and $preserveNoLists -and $preserveReason -eq 'SCOPE_VIOLATION')
Write-ExtResult 'VAL_EXT_FAIL_PRESERVES_DELIVERABLE' $preservePass ('reason=' + $preserveReason + ' bytes=' + $preserveBytesOk + ' sha=' + $preserveShaOk + ' rel=' + $preserveRelOk + ' gone=' + $preserveGone + ' nolists=' + $preserveNoLists)

$scope = Invoke-ExtJob -Name 'scope' -JobId 'JOB-EXT-SCOPE-001' -Case 'scope'
$scopeReason = [string](Get-JobIntakeRecProp $scope.Rec 'reason')
$scopeReady = Join-Path $scope.Work ((Get-JobPostApprovalReadyReportRel -JobId 'JOB-EXT-SCOPE-001') -replace '/', '\')
$scopePass = ($scopeReason -eq 'SCOPE_VIOLATION' -and [string](Get-JobIntakeRecProp $scope.Rec 'lifecycle') -eq 'FAILED' -and -not (Test-Path -LiteralPath $scopeReady))
Write-ExtResult 'VAL_EXT_WORKSPACE_SCOPE' $scopePass ('reason=' + $scopeReason)

$missingFile = Invoke-ExtJob -Name 'protmiss' -JobId 'JOB-EXT-PROTMISS-001' -Case 'e2e' -DeferExecution
Remove-Item -LiteralPath $missingFile.Layout.Keep -Force
Clear-SingleJobExecutionScope
$script:ExtWsCalled = $false
$protRun = Invoke-JobPostApprovalContinuationCycle -RepoRoot $missingFile.Work
$protRec = Read-JobIntakeJobRecord -RepoRoot $missingFile.Work -JobId 'JOB-EXT-PROTMISS-001'
$protPass = (-not $script:ExtWsCalled -and [string](Get-JobIntakeRecProp $protRec 'reason') -eq 'PROTECTED_FILE_MISSING')
Write-ExtResult 'VAL_EXT_WORKSPACE_PROTECTED_MISSING' $protPass ('reason=' + [string](Get-JobIntakeRecProp $protRec 'reason') + ' called=' + $script:ExtWsCalled + ' run=' + [string]$protRun.Reason)

function Invoke-Ext055Drift {
    param([string]$Name, [string]$JobId, [string]$AdvanceRel)
    $fx = Invoke-ExtJob -Name $Name -JobId $JobId -Case 'e2e' -CopyScripts
    $life = [string](Get-JobIntakeRecProp $fx.Rec 'lifecycle')
    $ge = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    $adv = Join-Path $fx.Work ($AdvanceRel -replace '/', '\')
    $dir = Split-Path -Parent $adv
    if (-not [string]::IsNullOrWhiteSpace($dir) -and -not (Test-Path -LiteralPath $dir)) {
        New-Item -ItemType Directory -Force -Path $dir | Out-Null
    }
    Write-ExtUtf8 $adv "surface`r`n"
    & git -C $fx.Work add -- $AdvanceRel 2>&1 | Out-Null
    $addCode = $LASTEXITCODE
    & git -C $fx.Work -c user.email=dispatch-055@example.invalid -c user.name=dispatch-055 commit -m 'advance tip' 2>&1 | Out-Null
    $commitCode = $LASTEXITCODE
    & git -C $fx.Work push origin main 2>&1 | Out-Null
    $pushCode = $LASTEXITCODE
    $tip = ''
    foreach ($line in @(& git -C $fx.Work rev-parse --verify HEAD 2>&1)) {
        $t = ([string]$line).Trim()
        if ($t -match '^[0-9a-fA-F]{40}$') { $tip = $t.ToLowerInvariant() }
    }
    $ErrorActionPreference = $ge
    $script:JobPostApprovalCanonicalTipOverride = $tip
    $pre = Test-ExternalWorkspacePublicationPreconditions -RepoRoot $fx.Work -JobId $JobId -Rec $fx.Rec
    $script:JobPostApprovalCanonicalTipOverride = ''
    return [pscustomobject]@{
        Life = $life; Base = [string]$fx.Head; Tip = $tip
        Add = $addCode; Commit = $commitCode; Push = $pushCode
        Ok = [bool]$pre.Ok; Reason = [string]$pre.Reason; Expected = [string]$pre.ExpectedBaseSha
    }
}
$ext055In = Invoke-Ext055Drift -Name 'driftin' -JobId 'JOB-EXT-DRIFT-INSTALL' -AdvanceRel 'PIPELINE_INSTALLATION.md'
$ext055InOk = ($ext055In.Life -eq 'AWAITING_PUBLICATION_DECISION' -and $ext055In.Tip -ne $ext055In.Base `
        -and $ext055In.Add -eq 0 -and $ext055In.Commit -eq 0 -and $ext055In.Push -eq 0 `
        -and $ext055In.Ok -and $ext055In.Expected -eq $ext055In.Base)
Write-ExtResult 'VAL_EXT_DRIFT_INSTALL_ACCEPTED' $ext055InOk ('life=' + $ext055In.Life + ' ok=' + $ext055In.Ok + ' reason=' + $ext055In.Reason + ' expected=' + $ext055In.Expected + ' base=' + $ext055In.Base + ' tip=' + $ext055In.Tip + ' git=' + $ext055In.Add + '/' + $ext055In.Commit + '/' + $ext055In.Push)
$ext055For = Invoke-Ext055Drift -Name 'driftfor' -JobId 'JOB-EXT-DRIFT-FOREIGN' -AdvanceRel 'docs/dispatch-055-foreign.md'
$ext055ForOk = ($ext055For.Life -eq 'AWAITING_PUBLICATION_DECISION' -and $ext055For.Tip -ne $ext055For.Base `
        -and $ext055For.Add -eq 0 -and $ext055For.Commit -eq 0 -and $ext055For.Push -eq 0 `
        -and -not $ext055For.Ok -and $ext055For.Reason -eq 'BASE_SHA_DRIFT')
Write-ExtResult 'VAL_EXT_DRIFT_FOREIGN_REFUSED' $ext055ForOk ('life=' + $ext055For.Life + ' ok=' + $ext055For.Ok + ' reason=' + $ext055For.Reason + ' git=' + $ext055For.Add + '/' + $ext055For.Commit + '/' + $ext055For.Push)
$script:JobPostApprovalCanonicalTipOverride = ''

$promptReg = [pscustomobject]@{ ProtectedFiles = @('C:\fixture\protected\keep.txt', 'C:\fixture\protected\keep-b.txt') }
$promptAllow = @('output/reports/SHIP.md', 'output/diagnostics')
$promptAbs = 'C:\fixture\repo\docs\dispatch-057\prompt.md'
$promptRel = 'docs/dispatch-057/prompt.md'
$prompt = New-ExternalWorkspaceAgentPrompt -Registration $promptReg -ReportAbsolute $promptAbs -ReportRel $promptRel -ExternalAllow $promptAllow
$promptKeys = @('status', 'outcome_kind', 'summary', 'changed_paths', 'external_changed_paths', 'evidence_refs')
$promptMissing = @($promptKeys | Where-Object { -not $prompt.Contains($_) })
$promptPass = ($prompt.Contains('Include in your final message a JSON object with keys:') `
        -and $promptMissing.Count -eq 0 `
        -and $prompt.Contains('array containing only ' + $promptRel) `
        -and $prompt.Contains('output/reports/SHIP.md') -and $prompt.Contains('output/diagnostics') `
        -and $prompt.Contains($promptAbs) `
        -and $prompt.Contains('C:\fixture\protected\keep.txt') -and $prompt.Contains('C:\fixture\protected\keep-b.txt') `
        -and $prompt.Contains('Do not commit, push, or publish.') `
        -and -not $prompt.Contains('Return changed_paths containing only') `
        -and -not $prompt.Contains('Return every external path'))
Write-ExtResult 'VAL_EXT_PROMPT_JSON_CONTRACT' $promptPass ('missing=' + ($promptMissing -join ',') + ' json=' + $prompt.Contains('Include in your final message a JSON object with keys:'))

Write-Host ('EXT_WORKSPACE_VALIDATION passes=' + $script:ExtPasses + ' fails=' + $script:ExtFails)
if ($script:ExtFails -gt 0) { exit 1 }
exit 0
