<#
.SYNOPSIS
  DISPATCH-045 fixed-operation validation (VAL_OP_*). Local only. No Telegram.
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
. (Join-Path $here 'GitHubResidentDispatchCommon.ps1')

$script:OpFails = 0
$script:OpPasses = 0
function Write-OpResult([string]$Name, [bool]$Ok, [string]$Detail) {
    if ($Ok) { $script:OpPasses++; Write-Host ($Name + '=PASS ' + $Detail) }
    else { $script:OpFails++; Write-Host ($Name + '=FAIL ' + $Detail) }
}
function New-OpTempDir([string]$Name) {
    $p = Join-Path $env:TEMP ('op045-' + $Name + '-' + [guid]::NewGuid().ToString('n'))
    New-Item -ItemType Directory -Force -Path $p | Out-Null
    return $p
}
function New-OpGitRepo([string]$Name) {
    $p = New-OpTempDir $Name
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    & git -C $p init | Out-Null
    if ($LASTEXITCODE -ne 0) { throw 'git init failed' }
    & git -C $p remote add origin 'https://github.com/example/kit-repo.git'
    if ($LASTEXITCODE -ne 0) { throw 'git remote failed' }
    $ErrorActionPreference = $prev
    return (Get-FinalizerNormalizedPath (Resolve-Path -LiteralPath $p).Path)
}
function Write-OpUtf8([string]$Path, [string]$Text) {
    $dir = Split-Path -Parent $Path
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
    $utf8 = New-Object System.Text.UTF8Encoding $false
    [System.IO.File]::WriteAllText($Path, $Text, $utf8)
}
function Write-OpCatalog([string]$Root, [string]$Json) {
    Write-OpUtf8 (Join-Path $Root '.pipeline-local\operations\catalog.json') $Json
}
function New-OpPaper {
    param([string]$JobId, [hashtable]$Over)
    $m = @{
        job_id = $JobId
        created_at = '2026-11-24T00:00:00Z'
        created_by = 'dispatch-045'
        target_agent = 'gamma'
        type = 'fixed_operation_poc'
        intake_preferred_adapter = 'fixture_v1'
        operation = 'demo'
        operation_args = '{}'
        intake_allow_paths = 'docs/dispatch-045/report.md'
    }
    foreach ($k in @($Over.Keys)) {
        if ($null -eq $Over[$k]) { [void]$m.Remove($k) } else { $m[$k] = [string]$Over[$k] }
    }
    $lines = New-Object System.Collections.Generic.List[string]
    [void]$lines.Add('---')
    foreach ($k in @($m.Keys)) { [void]$lines.Add($k + ': ' + [string]$m[$k]) }
    [void]$lines.Add('---')
    [void]$lines.Add('body')
    $raw = ($lines -join "`r`n") + "`r`n"
    return [pscustomobject]@{ Map = $m; Raw = $raw; JobId = $JobId }
}
function Test-OpEligibility([string]$Root, $Paper) {
    return (Test-JobIntakeEligibility -JobId $Paper.JobId -RelPath ('jobs/inbox/' + $Paper.JobId + '.md') -Map $Paper.Map -RawContent $Paper.Raw -RepoRoot $Root -ContentSha256 '00')
}
function Get-OpPowerShell { return [string](Get-Command powershell.exe).Source }
$shapeRoot = New-OpTempDir 'shape'
$shapeCases = @(
    @{ Name = 'missing_operation'; Over = @{ operation = $null }; Code = 'OP_MISSING_OPERATION' },
    @{ Name = 'bad_name'; Over = @{ operation = 'Bad' }; Code = 'OP_BAD_OPERATION_NAME' },
    @{ Name = 'args_not_object'; Over = @{ operation_args = '[]' }; Code = 'OP_ARGS_NOT_OBJECT' },
    @{ Name = 'args_too_large'; Over = @{ operation_args = ('{"n":"' + ('a' * 2100) + '"}') }; Code = 'OP_ARGS_TOO_LARGE' },
    @{ Name = 'forbidden_key'; Over = @{ operation_args = '{"command":"x"}' }; Code = 'OP_ARGS_FORBIDDEN_KEY' },
    @{ Name = 'allow_count'; Over = @{ intake_allow_paths = 'docs/a.md, docs/b.md' }; Code = 'OP_ALLOW_PATH_COUNT' }
)
$shapeOk = $true
$shapeDetail = ''
foreach ($c in $shapeCases) {
    $paper = New-OpPaper -JobId 'JOB-OP-SHAPE-001' -Over $c.Over
    $el = Test-OpEligibility $shapeRoot $paper
    if ([string]$el.Reason -ne $c.Code -or [bool]$el.Eligible) {
        $shapeOk = $false
        $shapeDetail += ($c.Name + ' got ' + [string]$el.Reason + '; ')
    }
}
Write-OpResult 'VAL_OP_INTAKE_SHAPE' $shapeOk $shapeDetail

$catRoot = New-OpGitRepo 'catalog'
$psExe = Get-OpPowerShell
function New-OpCatalogJson($Operations) {
    return (@{ version = 1; operations = @($Operations) } | ConvertTo-Json -Depth 8 -Compress)
}
$psExe = Get-OpPowerShell
$argvOk = @($psExe, '-NoProfile', '-File', 'C:\op.ps1', '{args_file}', '{result_file}')
$one = @{ name = 'demo'; description = 'Demo'; argv = $argvOk; parameters = @(); timeout_sec = 10; result_fields = @() }
$argvBad = @($psExe, '{args_file}')
$badArgv = @{ name = 'demo'; description = 'Demo'; argv = $argvBad; parameters = @(); timeout_sec = 10; result_fields = @() }
$badParam = @{ name = 'demo'; description = 'Demo'; argv = $argvOk; parameters = @(@{ name = 'command'; type = 'string'; required = $false }); timeout_sec = 10; result_fields = @() }
$catCases = @(
    @{ Name = 'malformed'; Json = '{'; Code = 'OP_CATALOG_INVALID' },
    @{ Name = 'duplicate'; Json = (New-OpCatalogJson @($one, $one)); Code = 'OP_CATALOG_INVALID' },
    @{ Name = 'argv'; Json = (New-OpCatalogJson @($badArgv)); Code = 'OP_CATALOG_INVALID' },
    @{ Name = 'forbidden_param'; Json = (New-OpCatalogJson @($badParam)); Code = 'OP_CATALOG_INVALID' }
)
$catOk = $true
$catDetail = ''
foreach ($c in $catCases) {
    Write-OpCatalog $catRoot $c.Json
    $paper = New-OpPaper -JobId 'JOB-OP-CAT-001' -Over @{}
    $el = Test-OpEligibility $catRoot $paper
    if ([string]$el.Reason -ne $c.Code) {
        $catOk = $false
        $catDetail += ($c.Name + ' got ' + [string]$el.Reason + '; ')
    }
}
Write-OpResult 'VAL_OP_CATALOG_INVALID' $catOk $catDetail

$unregRoot = New-OpGitRepo 'unreg'
$paperU = New-OpPaper -JobId 'JOB-OP-UNREG-001' -Over @{ operation = 'missing-op' }
if (Test-Path -LiteralPath (Get-FixedOperationCatalogPath $unregRoot)) { Remove-Item -LiteralPath (Get-FixedOperationCatalogPath $unregRoot) -Force }
$elMissing = Test-OpEligibility $unregRoot $paperU
Write-OpCatalog $unregRoot (New-OpCatalogJson @($one))
$elNamed = Test-OpEligibility $unregRoot $paperU
$script:GitHubResidentDispatchExecGateNotifyDryRun = $true
$notify = Invoke-GitHubResidentDispatchExecutionGateNotify -RepoRoot $unregRoot -JobId $paperU.JobId -ContentSha256 ('ab' * 32) -PaperText $paperU.Raw
$unregOk = ([string]$elMissing.Reason -eq 'OP_NOT_REGISTERED' -and -not [bool]$elMissing.Eligible -and [string]$elNamed.Reason -eq 'OP_NOT_REGISTERED' -and -not [bool]$elNamed.Eligible -and [string]$notify.Reason -eq 'OP_NOT_REGISTERED' -and [string]$notify.Output -notmatch 'APPROVAL_NOTIFY')
Write-OpResult 'VAL_OP_INTAKE_UNREGISTERED' $unregOk ('missing=' + [string]$elMissing.Reason + ' named=' + [string]$elNamed.Reason + ' notify=' + [string]$notify.Reason)

$flagRoot = New-OpGitRepo 'flag'
Write-OpCatalog $flagRoot (New-OpCatalogJson @($one))
$flagPaper = New-OpPaper -JobId 'JOB-OP-FLAG-001' -Over @{ publication = 'manual' }
$flagEl = Test-OpEligibility $flagRoot $flagPaper
$script:GitHubResidentDispatchExecGateNotifyDryRun = $true
$flagNotify = Invoke-GitHubResidentDispatchExecutionGateNotify -RepoRoot $flagRoot -JobId $flagPaper.JobId -ContentSha256 ('cd' * 32) -PaperText $flagPaper.Raw
$flagOk = (-not [bool]$flagEl.Eligible -and [string]$flagEl.Reason -eq 'PUBLICATION_FLAG_INVALID' -and [string]$flagNotify.Reason -eq 'PUBLICATION_FLAG_INVALID' -and [string]$flagNotify.Output -notmatch 'APPROVAL_NOTIFY')
Write-OpResult 'VAL_OP_AUTO_PUBLICATION_FLAG_INVALID' $flagOk ('el=' + [string]$flagEl.Reason + ' notify=' + [string]$flagNotify.Reason + ' out=' + [string]$flagNotify.Output)
$holdPaper = New-OpPaper -JobId 'JOB-OP-HOLD-001' -Over @{ publication = 'hold' }
$holdEl = Test-OpEligibility $flagRoot $holdPaper
$holdFields = Test-FixedOperationPaperFields -Map $holdPaper.Map -RepoRoot $flagRoot
$absentPaper = New-OpPaper -JobId 'JOB-OP-ABSENT-001' -Over @{}
$absentFields = Test-FixedOperationPaperFields -Map $absentPaper.Map -RepoRoot $flagRoot
$holdOk = ([bool]$holdEl.Eligible -and [string]$holdEl.Reason -eq '' -and [bool]$holdFields.Ok -and -not [bool]$holdFields.PublicationAuto -and [bool]$absentFields.Ok -and [bool]$absentFields.PublicationAuto)
Write-OpResult 'VAL_OP_PUBLICATION_HOLD_AND_ABSENT' $holdOk ('hold=' + [string]$holdEl.Reason + '/' + [bool]$holdFields.PublicationAuto + ' absent=' + [bool]$absentFields.PublicationAuto)

$modelRoot = New-OpGitRepo 'model'
Write-OpCatalog $modelRoot (New-OpCatalogJson @($one))
$modelPaper = New-OpPaper -JobId 'JOB-OP-MODEL-001' -Over @{ intake_model = 'gpt-5' }
$modelEl = Test-OpEligibility $modelRoot $modelPaper
$script:GitHubResidentDispatchExecGateNotifyDryRun = $true
$modelNotify = Invoke-GitHubResidentDispatchExecutionGateNotify -RepoRoot $modelRoot -JobId $modelPaper.JobId -ContentSha256 ('ef' * 32) -PaperText $modelPaper.Raw
$modelOk = (-not [bool]$modelEl.Eligible -and [string]$modelEl.Reason -eq 'MODEL_NOT_ALLOWED' -and [string]$modelNotify.Reason -eq 'MODEL_NOT_ALLOWED' -and [string]$modelNotify.Output -notmatch 'APPROVAL_NOTIFY')
Write-OpResult 'VAL_OP_INTAKE_MODEL_REFUSED' $modelOk ('el=' + [string]$modelEl.Reason + ' notify=' + [string]$modelNotify.Reason)

function Invoke-OpRequest([string]$Root, [string]$Name, $OpArgs, [int]$TimeoutSec = 60) {
    Clear-SingleJobExecutionScope
    $req = @{
        schema_version = 1
        operation = 'RUN_REGISTERED_OPERATION'
        operation_version = 1
        request_id = ('op' + [guid]::NewGuid().ToString('n'))
        correlation_id = [guid]::NewGuid().ToString('n')
        job_id = 'JOB-OP-EXEC-001'
        repo = 'example/kit-repo'
        workspace_root = (Get-FinalizerNormalizedPath $Root)
        params = @{ operation_name = $Name; args = $OpArgs }
    }
    return (Invoke-TypedExecutorRequest -Request $req -RepoRoot $Root -TimeoutSec $TimeoutSec)
}
function Get-OpReason($Result) {
    if ($Result -is [hashtable] -or $Result -is [System.Collections.Specialized.OrderedDictionary]) { return [string]$Result['reason'] }
    return [string]$Result.reason
}
function Get-OpStatus($Result) {
    if ($Result -is [hashtable] -or $Result -is [System.Collections.Specialized.OrderedDictionary]) { return [string]$Result['status'] }
    return [string]$Result.status
}
$execRoot = New-OpGitRepo 'exec'
$execScript = Join-Path $here 'fixtures\Invoke-FixedOperationFixture.ps1'
$execWitness = Join-Path $env:TEMP ('op045-witness-' + [guid]::NewGuid().ToString('n') + '.txt')
$execArgv = @($psExe, '-NoProfile', '-File', $execScript, $execWitness, '{args_file}', '{result_file}')
$execArgv = @($psExe, '-NoProfile', '-File', $execScript, $execWitness, '{args_file}', '{result_file}')
$execCat = @{
    version = 1
    operations = @(
        @{ name = 'demo'; description = 'Demo'; argv = $execArgv; timeout_sec = 30; result_fields = @(@{ name = 'note'; type = 'string' }); parameters = @(
            @{ name = 'note'; type = 'string'; required = $true; max_length = 64 },
            @{ name = 'count'; type = 'int'; required = $false; min = 0; max = 10 },
            @{ name = 'mode'; type = 'enum'; required = $false; values = @('a','b') }
        ) }
    )
}
Write-OpCatalog $execRoot ($execCat | ConvertTo-Json -Depth 8)
$argCases = @(
    @{ Name = 'unknown'; Args = @{ note = 'n'; extra = 'x' }; Code = 'OP_UNKNOWN_PARAMETER' },
    @{ Name = 'missing'; Args = @{}; Code = 'OP_MISSING_REQUIRED' },
    @{ Name = 'enum'; Args = @{ note = 'n'; mode = 'c' }; Code = 'OP_ENUM_VIOLATION' },
    @{ Name = 'long'; Args = @{ note = ('n' * 65) }; Code = 'OP_STRING_TOO_LONG' },
    @{ Name = 'range'; Args = @{ note = 'n'; count = 11 }; Code = 'OP_NUMBER_OUT_OF_RANGE' },
    @{ Name = 'type'; Args = @{ note = 'n'; count = 'nope' }; Code = 'OP_WRONG_TYPE' }
)
$argOk = $true
$argDetail = ''
$env:OP045_CASE = 'ok'
foreach ($c in $argCases) {
    $r = Invoke-OpRequest $execRoot 'demo' $c.Args
    $got = Get-OpReason $r
    if ((Get-OpStatus $r) -ne 'REJECTED' -or $got -ne $c.Code) {
        $argOk = $false
        $argDetail += ($c.Name + '=' + (Get-OpStatus $r) + '/' + $got + '; ')
    }
}
Write-OpResult 'VAL_OP_EXEC_ARGS' $argOk $argDetail
$needle = 'NEEDLE-045-XYZ'
$env:OP045_CASE = 'ok'
$okRun = Invoke-OpRequest $execRoot 'demo' @{ note = $needle }
$cmdLine = ''
if (Test-Path -LiteralPath $execWitness) { $cmdLine = [System.IO.File]::ReadAllText($execWitness) }
$argsHit = $false
$work = Get-FixedOperationWorkDir $execRoot
if (Test-Path -LiteralPath $work) {
    foreach ($f in @(Get-ChildItem -LiteralPath $work -Filter '*.args.json' -File)) {
        if (([System.IO.File]::ReadAllText($f.FullName)).Contains($needle)) { $argsHit = $true }
    }
}
$okPass = ((Get-OpStatus $okRun) -eq 'SUCCEEDED' -and $argsHit -and -not $cmdLine.Contains($needle))
Write-OpResult 'VAL_OP_EXEC_OK' $okPass ('status=' + (Get-OpStatus $okRun) + ' reason=' + (Get-OpReason $okRun) + ' argsFile=' + $argsHit + ' argvHasNeedle=' + $cmdLine.Contains($needle))
$resOk = $true
$resDetail = ''
$resMap = @{
    missing = 'OP_RESULT_INVALID'
    badjson = 'OP_RESULT_INVALID'
    undeclared = 'OP_RESULT_INVALID'
    wrongtype = 'OP_RESULT_INVALID'
    longmsg = 'OP_RESULT_INVALID'
    big = 'OP_RESULT_TOO_LARGE'
}
foreach ($name in @($resMap.Keys)) {
    $env:OP045_CASE = $name
    $rr = Invoke-OpRequest $execRoot 'demo' @{ note = 'n' }
    if ((Get-OpStatus $rr) -eq 'SUCCEEDED' -or (Get-OpReason $rr) -ne $resMap[$name]) {
        $resOk = $false
        $resDetail += ($name + '=' + (Get-OpStatus $rr) + '/' + (Get-OpReason $rr) + '; ')
    }
}
Write-OpResult 'VAL_OP_EXEC_RESULT' $resOk $resDetail
$sleepCat = @{
    version = 1
    operations = @(@{ name = 'sleepy'; description = 'Sleep'; argv = $execArgv; timeout_sec = 10; result_fields = @(); parameters = @(@{ name = 'unused'; type = 'string'; required = $false }) })
}
Write-OpCatalog $execRoot ($sleepCat | ConvertTo-Json -Depth 8)
$env:OP045_CASE = 'sleep'
Write-Host 'VAL_OP_EXEC_TIMEOUT=START'
$t0 = Get-Date
$tr = Invoke-OpRequest $execRoot 'sleepy' @{} 60
$elapsed = ((Get-Date) - $t0).TotalSeconds
$gone = $false
$resObj = $null
if ($tr -is [hashtable] -or $tr -is [System.Collections.Specialized.OrderedDictionary]) { $resObj = $tr['result'] } else { $resObj = $tr.result }
if ($resObj -is [hashtable] -and $resObj.ContainsKey('process_gone')) { $gone = [bool]$resObj['process_gone'] }
$timeoutPass = ((Get-OpReason $tr) -eq 'OP_TIMEOUT' -and $gone -and $elapsed -lt 25)
Write-OpResult 'VAL_OP_EXEC_TIMEOUT' $timeoutPass ('reason=' + (Get-OpReason $tr) + ' gone=' + $gone + ' sec=' + [int]$elapsed)
$gateRoot = New-OpGitRepo 'gate'
$gateOp = @{
    name = 'demo-ok'
    description = 'Ok operation for the approval summary'
    argv = @($psExe, '-NoProfile', '-File', $execScript, $execWitness, '{args_file}', '{result_file}')
    parameters = @(@{ name = 'note'; type = 'string'; required = $true; max_length = 64 })
    timeout_sec = 30
    result_fields = @(@{ name = 'note'; type = 'string' })
}
Write-OpCatalog $gateRoot (@{ version = 1; operations = @($gateOp) } | ConvertTo-Json -Depth 8)
$gateArgs = '{"note":"NEEDLE-045-XYZ"}'
$gatePaper = New-OpPaper -JobId 'JOB-OP-GATE-001' -Over @{ operation = 'demo-ok'; operation_args = $gateArgs; intake_allow_paths = 'docs/dispatch-045/ok.md' }
Write-OpUtf8 (Join-Path $gateRoot 'jobs\inbox\JOB-OP-GATE-001.md') $gatePaper.Raw
$gateHash = Get-LiveJobInboxSha256 -RepoRoot $gateRoot -JobId 'JOB-OP-GATE-001'
$script:GitHubResidentDispatchExecGateNotifyDryRun = $true
$gateNotify = Invoke-GitHubResidentDispatchExecutionGateNotify -RepoRoot $gateRoot -JobId $gatePaper.JobId -ContentSha256 $gateHash.Sha256 -PaperText $gatePaper.Raw
$gateText = [string]$gateNotify.Output
$gateOk = ($gateText -match 'APPROVAL_NOTIFY=DRY_RUN' -and $gateText.Contains('demo-ok') -and $gateText.Contains('Ok operation for the approval summary') -and $gateText.Contains($gateArgs) -and $gateText.Contains('docs/dispatch-045/ok.md'))
Write-OpResult 'VAL_OP_GATE_SUMMARY' $gateOk ('reason=' + [string]$gateNotify.Reason + ' text=' + ($gateText.Substring(0, [Math]::Min(400, $gateText.Length)) -replace "|
", ' | '))

$e2e = New-OpGitRepo 'e2e'
Write-OpUtf8 (Join-Path $e2e '.gitignore') ".pipeline-local/`r`nscripts/`r`n"
$failPaper = New-OpPaper -JobId 'JOB-OP-E2E-FAIL' -Over @{ operation = 'demo-fail'; operation_args = '{"note":"fail"}'; intake_allow_paths = 'docs/dispatch-045/fail.md' }
$okPaper = New-OpPaper -JobId 'JOB-OP-E2E-OK' -Over @{ operation = 'demo-ok'; operation_args = $gateArgs; intake_allow_paths = 'docs/dispatch-045/ok.md' }
Write-OpUtf8 (Join-Path $e2e 'jobs\inbox\JOB-OP-E2E-FAIL.md') $failPaper.Raw
Write-OpUtf8 (Join-Path $e2e 'jobs\inbox\JOB-OP-E2E-OK.md') $okPaper.Raw
$prev = $ErrorActionPreference
$ErrorActionPreference = 'Continue'
& git -C $e2e add -- .gitignore jobs/inbox/JOB-OP-E2E-FAIL.md jobs/inbox/JOB-OP-E2E-OK.md
if ($LASTEXITCODE -ne 0) { throw 'e2e add failed' }
& git -C $e2e -c user.email=dispatch-045@example.invalid -c user.name=dispatch-045 commit -m 'fixture'
if ($LASTEXITCODE -ne 0) { throw 'e2e commit failed' }
$ErrorActionPreference = $prev
$copy = Start-Process -FilePath robocopy.exe -ArgumentList @($here, (Join-Path $e2e 'scripts'), '/E', '/NFL', '/NDL', '/NJH', '/NJS', '/NC', '/NS') -Wait -PassThru -NoNewWindow
if ($copy.ExitCode -ge 8) { throw ('robocopy ' + $copy.ExitCode) }
$failOp = @{ name = 'demo-fail'; description = 'Fail operation'; argv = $gateOp.argv; parameters = $gateOp.parameters; timeout_sec = 30; result_fields = $gateOp.result_fields }
$okOp = @{ name = 'demo-ok'; description = 'Ok operation for the approval summary'; argv = $gateOp.argv; parameters = $gateOp.parameters; timeout_sec = 30; result_fields = $gateOp.result_fields }
Write-OpCatalog $e2e (@{ version = 1; operations = @($failOp, $okOp) } | ConvertTo-Json -Depth 8)
Clear-SingleJobExecutionScope
$script:JobIntakeFixtureInbox = Join-Path $e2e 'jobs\inbox'
$script:JobIntakeMaxJobsPerCycle = 5
$script:JobIntakeNotifyDryRun = $true
$cycle1 = Invoke-JobIntakeCycle -RepoRoot $e2e
$recFail = Read-JobIntakeJobRecord -RepoRoot $e2e -JobId 'JOB-OP-E2E-FAIL'
$recOk = Read-JobIntakeJobRecord -RepoRoot $e2e -JobId 'JOB-OP-E2E-OK'
$cycle2 = Invoke-JobIntakeCycle -RepoRoot $e2e
$recFail2 = Read-JobIntakeJobRecord -RepoRoot $e2e -JobId 'JOB-OP-E2E-FAIL'
$ridFail = [string](Get-JobIntakeRecProp $recFail2 'request_id')
$lifeFail = [string](Get-JobIntakeRecProp $recFail 'lifecycle')
$lifeOk = [string](Get-JobIntakeRecProp $recOk 'lifecycle')
$intakeOk = ($lifeFail -eq 'FIXED_OPERATION_PENDING' -and $lifeOk -eq 'FIXED_OPERATION_PENDING' -and [string]$cycle2.Status -eq 'REPLAY' -and [string]::IsNullOrWhiteSpace($ridFail))
if (-not $intakeOk) { Write-Host ('E2E_INTAKE lifeFail=' + $lifeFail + ' lifeOk=' + $lifeOk + ' cycle2=' + [string]$cycle2.Status + '/' + [string]$cycle2.Reason) }
$okHash = Get-LiveJobInboxSha256 -RepoRoot $e2e -JobId 'JOB-OP-E2E-OK'
$failHash = Get-LiveJobInboxSha256 -RepoRoot $e2e -JobId 'JOB-OP-E2E-FAIL'
$script:GitHubResidentDispatchExecGateNotifyDryRun = $true
$e2eNotify = Invoke-GitHubResidentDispatchExecutionGateNotify -RepoRoot $e2e -JobId 'JOB-OP-E2E-OK' -ContentSha256 $okHash.Sha256 -PaperText $okPaper.Raw
$state = New-EmptyApprovalState
$state.jobs['JOB-OP-E2E-FAIL'] = @{ status = 'APPROVED'; decision = 'approve'; used = $true; notified = $true; job_sha256 = $failHash.Sha256.ToLowerInvariant() }
$state.jobs['JOB-OP-E2E-OK'] = @{ status = 'APPROVED'; decision = 'approve'; used = $true; notified = $true; job_sha256 = $okHash.Sha256.ToLowerInvariant() }
Save-ApprovalState -Path (Get-ApprovalStatePath -Repo $e2e) -State $state
Initialize-TypedBridgeSpool $e2e | Out-Null
$decoy = Join-Path (Get-TypedBridgeRequestsDir -RepoRoot $e2e -Leaf 'pending') 'otherreq01.json'
Write-OpUtf8 $decoy '{"schema_version":1,"request_id":"otherreq01","job_id":"JOB-OTHER-001","operation":"REPO_STATUS","operation_version":1,"repo":"example/kit-repo"}'
$script:GitHubResidentDispatchLifecycleNotifyDryRun = $true
$env:OP045_CASE = 'failed'
Clear-SingleJobExecutionScope
$runFail = Invoke-JobPostApprovalContinuationCycle -RepoRoot $e2e
$recFail3 = Read-JobIntakeJobRecord -RepoRoot $e2e -JobId 'JOB-OP-E2E-FAIL'
$failLife = [string](Get-JobIntakeRecProp $recFail3 'lifecycle')
$failReason = [string](Get-JobIntakeRecProp $recFail3 'reason')
$failReport = Join-Path $e2e 'docs\dispatch-045\fail.md'
$env:OP045_CASE = 'ok'
Clear-SingleJobExecutionScope
$runOk = Invoke-JobPostApprovalContinuationCycle -RepoRoot $e2e
$recOk3 = Read-JobIntakeJobRecord -RepoRoot $e2e -JobId 'JOB-OP-E2E-OK'
$okLife = [string](Get-JobIntakeRecProp $recOk3 'lifecycle')
$reportRel = 'docs/dispatch-045/ok.md'
$reportFull = Join-Path $e2e 'docs\dispatch-045\ok.md'
$reportText = ''
if (Test-Path -LiteralPath $reportFull) { $reportText = [System.IO.File]::ReadAllText($reportFull) }
$executedAt = [string](Get-JobIntakeRecProp $recOk3 'executed_at')
$catNow = Read-FixedOperationCatalog -RepoRoot $e2e
$entry = $null
if ($catNow.Ok) { $entry = $catNow.Entries['demo-ok'] }
$expected = ''
if ($null -ne $entry) {
    $expected = New-FixedOperationReportText -JobId 'JOB-OP-E2E-OK' -Operation 'demo-ok' -ArgsRaw $gateArgs -ExecutedAt $executedAt -Status 'ok' -Entry $entry -Fields @{ note = 'seen' } -Message 'done'
}
$again = ''
if ($null -ne $entry) {
    $again = New-FixedOperationReportText -JobId 'JOB-OP-E2E-OK' -Operation 'demo-ok' -ArgsRaw $gateArgs -ExecutedAt $executedAt -Status 'ok' -Entry $entry -Fields @{ note = 'seen' } -Message 'done'
}
$porcelain = Get-FixedOperationPorcelainPaths $e2e
$readyRel = Get-JobPostApprovalReadyReportRel -JobId 'JOB-OP-E2E-OK'
$readyFull = Join-Path $e2e ($readyRel -replace '/', '\')
$pathOk = (Test-FixedOperationPorcelainSet -RepoRoot $e2e -Expected @($reportRel, $readyRel))
$readyText = ''
if (Test-Path -LiteralPath $readyFull) { $readyText = [System.IO.File]::ReadAllText($readyFull) }
$parsedReady = Parse-ReadyForFinalizeReport -ReportText $readyText -ExpectedJobId 'JOB-OP-E2E-OK' -ExpectedWorkspace $e2e -ExpectedRepo 'example/kit-repo'
$allowCover = $false
if ($parsedReady.Ok -and $null -ne $parsedReady.Data -and $parsedReady.Data.Contains('allow_paths')) {
    $hitDeliverable = $false
    $hitReady = $false
    foreach ($a in @($parsedReady.Data['allow_paths'])) {
        $one = [string]$a
        if ($one -eq $reportRel) { $hitDeliverable = $true }
        if ($one -eq $readyRel) { $hitReady = $true }
    }
    $allowCover = ($hitDeliverable -and $hitReady)
}
$fp = Get-JobPostApprovalReadyFingerprint -RepoRoot $e2e -JobId 'JOB-OP-E2E-OK' -ReportPath $readyFull
$recFp = [string](Get-JobIntakeRecProp $recOk3 'post_approval_ready_fingerprint')
$recWhy = [string](Get-JobIntakeRecProp $recOk3 'post_approval_publication_reason')
$recRel = [string](Get-JobIntakeRecProp $recOk3 'post_approval_report_rel')
$fpOk = ([bool]$fp.Ok -and -not [string]::IsNullOrWhiteSpace($recFp) -and $recFp -ceq [string]$fp.Fingerprint -and -not [string]::IsNullOrWhiteSpace($recWhy) -and $recRel -eq $readyRel)
$failReadyRel = Get-JobPostApprovalReadyReportRel -JobId 'JOB-OP-E2E-FAIL'
$failReady = Join-Path $e2e ($failReadyRel -replace '/', '\')
$capDir = Join-Path $e2e '.pipeline-local\github-resident-dispatch'
$okCaps = @()
$failCaps = @()
if (Test-Path -LiteralPath $capDir) {
    $okCaps = @(Get-ChildItem -LiteralPath $capDir -Filter 'park-notice-JOB-OP-E2E-OK.capture.json' -File -ErrorAction SilentlyContinue)
    $failCaps = @(Get-ChildItem -LiteralPath $capDir -Filter 'park-notice-JOB-OP-E2E-FAIL.capture.json' -File -ErrorAction SilentlyContinue)
}
$noticeText = ''
$noticeKind = ''
if ($okCaps.Count -eq 1) {
    try {
        $capObj = Get-Content -LiteralPath $okCaps[0].FullName -Raw -Encoding UTF8 | ConvertFrom-Json
        $noticeKind = [string]$capObj.kind
        $noticeText = [string]$capObj.text
    }
    catch { $noticeKind = ''; $noticeText = '' }
}
$noticeOk = ($okCaps.Count -eq 1 -and $noticeKind -eq 'COMPLETED' -and $noticeText.Contains('Work finished; publishing automatically.') -and $failCaps.Count -eq 0 -and -not (Test-Path -LiteralPath $failReady))
$decoyRemains = Test-Path -LiteralPath $decoy
$e2eOk = ($intakeOk -and $failLife -eq 'FAILED' -and $failReason -eq 'fixture failed' -and -not (Test-Path -LiteralPath $failReport) -and $okLife -eq 'AWAITING_PUBLICATION_DECISION' -and $reportText -eq $expected -and $again -eq $expected -and $pathOk -and $decoyRemains -and $e2eNotify.Output -match 'demo-ok' -and $parsedReady.Ok -and $allowCover -and $fpOk -and $noticeOk)
$e2eDetail = 'failLife=' + $failLife + ' failReason=' + $failReason + ' failRun=' + [string]$runFail.Status + '/' + [string]$runFail.Reason + ' okLife=' + $okLife + ' okRun=' + [string]$runOk.Status + '/' + [string]$runOk.Reason + ' paths=' + ($(if ($null -eq $porcelain) { 'null' } else { ($porcelain -join ',') })) + ' ready=' + $readyRel + ' rel=' + $recRel + ' why=' + $recWhy + ' parse=' + [string]$parsedReady.Reason + ' cover=' + $allowCover + ' fp=' + $fpOk + ' notice=' + $noticeKind + '/' + $okCaps.Count + ' decoy=' + $decoyRemains + ' reportMatch=' + ($reportText -eq $expected)
Write-OpResult 'VAL_OP_E2E' $e2eOk $e2eDetail

$parkRoot = New-OpGitRepo 'park'
Write-OpUtf8 (Join-Path $parkRoot '.gitignore') ".pipeline-local/`r`nscripts/`r`n"
$parkRel = 'docs/dispatch-045/park.md'
$parkJob = 'JOB-OP-PARK-001'
$parkPaper = New-OpPaper -JobId $parkJob -Over @{ operation = 'demo-ok'; operation_args = $gateArgs; intake_allow_paths = $parkRel }
Write-OpUtf8 (Join-Path $parkRoot ('jobs\inbox\' + $parkJob + '.md')) $parkPaper.Raw
$prev = $ErrorActionPreference
$ErrorActionPreference = 'Continue'
& git -C $parkRoot add -- .gitignore jobs/inbox/JOB-OP-PARK-001.md
if ($LASTEXITCODE -ne 0) { throw 'park add failed' }
& git -C $parkRoot -c user.email=dispatch-046@example.invalid -c user.name=dispatch-046 commit -m 'fixture'
if ($LASTEXITCODE -ne 0) { throw 'park commit failed' }
$ErrorActionPreference = $prev
Write-OpCatalog $parkRoot (@{ version = 1; operations = @($okOp) } | ConvertTo-Json -Depth 8)
$parkedAt = '2026-11-25T01:02:03.0000000+09:00'
$parkBody = "# Fixed operation report`njob_id: $parkJob`nstatus: ok`n"
Write-OpUtf8 (Join-Path $parkRoot ($parkRel -replace '/', '\')) $parkBody
Initialize-JobIntakeStore $parkRoot | Out-Null
Save-JobIntakeJobRecord -RepoRoot $parkRoot -JobId $parkJob -Rec @{
    job_id = $parkJob
    lifecycle = 'AWAITING_PUBLICATION_DECISION'
    post_approval_report_rel = $parkRel
    post_approval_parked_at = $parkedAt
    post_approval_ready_fingerprint = ''
    changed_paths = @($parkRel)
    operation_status = 'ok'
    executed_at = '2026-11-25T00:00:00.0000000Z'
    reason = ''
}
$script:GitHubResidentDispatchLifecycleNotifyDryRun = $true
Clear-SingleJobExecutionScope
$park1 = Invoke-JobPostApprovalContinuationCycle -RepoRoot $parkRoot
$parkRec1 = Read-JobIntakeJobRecord -RepoRoot $parkRoot -JobId $parkJob
$parkReadyRel = Get-JobPostApprovalReadyReportRel -JobId $parkJob
$parkReadyFull = Join-Path $parkRoot ($parkReadyRel -replace '/', '\')
$parkFp = Get-JobPostApprovalReadyFingerprint -RepoRoot $parkRoot -JobId $parkJob -ReportPath $parkReadyFull
$parkRecFp = [string](Get-JobIntakeRecProp $parkRec1 'post_approval_ready_fingerprint')
$parkRecAt = [string](Get-JobIntakeRecProp $parkRec1 'post_approval_parked_at')
$parkRecRel = [string](Get-JobIntakeRecProp $parkRec1 'post_approval_report_rel')
$parkLife = [string](Get-JobIntakeRecProp $parkRec1 'lifecycle')
$parkCap = Join-Path $parkRoot ('.pipeline-local\github-resident-dispatch\park-notice-' + $parkJob + '.capture.json')
$parkNotice1 = 0
$parkKind = ''
if (Test-Path -LiteralPath $parkCap) {
    $parkNotice1 = 1
    try { $parkKind = [string]((Get-Content -LiteralPath $parkCap -Raw -Encoding UTF8 | ConvertFrom-Json).kind) } catch { $parkKind = '' }
}
$parkBytes1 = [IO.File]::ReadAllBytes((Get-JobIntakeJobStatePath -RepoRoot $parkRoot -JobId $parkJob))
$parkReadyBytes1 = [IO.File]::ReadAllBytes($parkReadyFull)
$parkCapBytes1 = [IO.File]::ReadAllBytes($parkCap)
$deliverableBytes1 = [IO.File]::ReadAllBytes((Join-Path $parkRoot ($parkRel -replace '/', '\')))
Clear-SingleJobExecutionScope
$park2 = Invoke-JobPostApprovalContinuationCycle -RepoRoot $parkRoot
$parkBytes2 = [IO.File]::ReadAllBytes((Get-JobIntakeJobStatePath -RepoRoot $parkRoot -JobId $parkJob))
$parkReadyBytes2 = [IO.File]::ReadAllBytes($parkReadyFull)
$parkCapBytes2 = [IO.File]::ReadAllBytes($parkCap)
$deliverableBytes2 = [IO.File]::ReadAllBytes((Join-Path $parkRoot ($parkRel -replace '/', '\')))
$sameBytes = (($parkBytes1.Length -eq $parkBytes2.Length) -and ($parkReadyBytes1.Length -eq $parkReadyBytes2.Length) -and ($parkCapBytes1.Length -eq $parkCapBytes2.Length) -and ($deliverableBytes1.Length -eq $deliverableBytes2.Length))
if ($sameBytes) {
    for ($i = 0; $i -lt $parkBytes1.Length; $i++) { if ($parkBytes1[$i] -ne $parkBytes2[$i]) { $sameBytes = $false; break } }
}
if ($sameBytes) {
    for ($i = 0; $i -lt $parkReadyBytes1.Length; $i++) { if ($parkReadyBytes1[$i] -ne $parkReadyBytes2[$i]) { $sameBytes = $false; break } }
}
if ($sameBytes) {
    for ($i = 0; $i -lt $parkCapBytes1.Length; $i++) { if ($parkCapBytes1[$i] -ne $parkCapBytes2[$i]) { $sameBytes = $false; break } }
}
if ($sameBytes) {
    for ($i = 0; $i -lt $deliverableBytes1.Length; $i++) { if ($deliverableBytes1[$i] -ne $deliverableBytes2[$i]) { $sameBytes = $false; break } }
}
$parkNotice2 = @(Get-ChildItem -LiteralPath (Join-Path $parkRoot '.pipeline-local\github-resident-dispatch') -Filter 'park-notice-*.capture.json' -File).Count
$missRoot = New-OpGitRepo 'park-miss'
Write-OpUtf8 (Join-Path $missRoot '.gitignore') ".pipeline-local/`r`nscripts/`r`n"
$missRel = 'docs/dispatch-045/missing.md'
$missJob = 'JOB-OP-PARK-MISS'
$missPaper = New-OpPaper -JobId $missJob -Over @{ operation = 'demo-ok'; operation_args = $gateArgs; intake_allow_paths = $missRel }
Write-OpUtf8 (Join-Path $missRoot ('jobs\inbox\' + $missJob + '.md')) $missPaper.Raw
$prev = $ErrorActionPreference
$ErrorActionPreference = 'Continue'
& git -C $missRoot add -- .gitignore jobs/inbox/JOB-OP-PARK-MISS.md
if ($LASTEXITCODE -ne 0) { throw 'park-miss add failed' }
& git -C $missRoot -c user.email=dispatch-046@example.invalid -c user.name=dispatch-046 commit -m 'fixture'
if ($LASTEXITCODE -ne 0) { throw 'park-miss commit failed' }
$ErrorActionPreference = $prev
Write-OpCatalog $missRoot (@{ version = 1; operations = @($okOp) } | ConvertTo-Json -Depth 8)
Initialize-JobIntakeStore $missRoot | Out-Null
Save-JobIntakeJobRecord -RepoRoot $missRoot -JobId $missJob -Rec @{
    job_id = $missJob
    lifecycle = 'AWAITING_PUBLICATION_DECISION'
    post_approval_report_rel = $missRel
    post_approval_parked_at = $parkedAt
    post_approval_ready_fingerprint = ''
    changed_paths = @($missRel)
    operation_status = 'ok'
    executed_at = '2026-11-25T00:00:00.0000000Z'
    reason = ''
}
$missBefore = [IO.File]::ReadAllBytes((Get-JobIntakeJobStatePath -RepoRoot $missRoot -JobId $missJob))
Clear-SingleJobExecutionScope
$missRun = Invoke-JobPostApprovalContinuationCycle -RepoRoot $missRoot
$missAfter = [IO.File]::ReadAllBytes((Get-JobIntakeJobStatePath -RepoRoot $missRoot -JobId $missJob))
$missSame = ($missBefore.Length -eq $missAfter.Length)
if ($missSame) {
    for ($i = 0; $i -lt $missBefore.Length; $i++) { if ($missBefore[$i] -ne $missAfter[$i]) { $missSame = $false; break } }
}
$missReady = Join-Path $missRoot ((Get-JobPostApprovalReadyReportRel -JobId $missJob) -replace '/', '\')
$missCap = Join-Path $missRoot ('.pipeline-local\github-resident-dispatch\park-notice-' + $missJob + '.capture.json')
$missLog = ''
$missLogPath = Get-GitHubResidentDispatchLogPath -RepoRoot $missRoot
if (Test-Path -LiteralPath $missLogPath) { $missLog = [IO.File]::ReadAllText($missLogPath) }
$missLife = [string](Get-JobIntakeRecProp (Read-JobIntakeJobRecord -RepoRoot $missRoot -JobId $missJob) 'lifecycle')
$parkOk = ($parkLife -eq 'AWAITING_PUBLICATION_DECISION' -and (Test-Path -LiteralPath $parkReadyFull) -and [bool]$parkFp.Ok -and $parkRecFp -ceq [string]$parkFp.Fingerprint -and $parkRecAt -eq $parkedAt -and $parkRecRel -eq $parkReadyRel -and $parkNotice1 -eq 1 -and $parkKind -eq 'COMPLETED' -and $sameBytes -and $parkNotice2 -eq 1 -and $missSame -and $missLife -eq 'AWAITING_PUBLICATION_DECISION' -and -not (Test-Path -LiteralPath $missReady) -and -not (Test-Path -LiteralPath $missCap) -and $missLog.Contains('PARK_COMPLETION_SKIPPED job=' + $missJob + ' detail=DELIVERABLE_MISSING'))
$parkDetail = 'life=' + $parkLife + ' at=' + $parkRecAt + ' rel=' + $parkRecRel + ' notice=' + $parkKind + '/' + $parkNotice1 + ' same=' + $sameBytes + ' secondNotices=' + $parkNotice2 + ' run1=' + [string]$park1.Status + ' run2=' + [string]$park2.Status + ' missSame=' + $missSame + ' missLife=' + $missLife + ' missRun=' + [string]$missRun.Status + '/' + [string]$missRun.Reason
Write-OpResult 'VAL_OP_PARK_COMPLETION_RECOVERY' $parkOk $parkDetail
$preRoot = New-OpTempDir 'prelaunch'
$preInbox = Join-Path $preRoot 'jobs\inbox'
New-Item -ItemType Directory -Force -Path $preInbox | Out-Null
$preOp = @{ name = 'demo'; description = 'Demo'; argv = @($psExe, '-NoProfile', '-File', 'C:\op.ps1', '{args_file}', '{result_file}'); parameters = @(); timeout_sec = 10; result_fields = @() }
Write-OpCatalog $preRoot (@{ version = 1; operations = @($preOp) } | ConvertTo-Json -Depth 8)
Initialize-JobIntakeStore $preRoot | Out-Null
$parkPre = 'JOB-OP-PRE-PARK'
$freshPre = 'JOB-OP-PRE-FRESH'
$genPre = 'JOB-OP-PRE-GENERIC'
$badPre = 'JOB-OP-PRE-BAD'
$parkAllow = 'docs/dispatch-045/pre-park.md'
$freshAllow = 'docs/dispatch-045/pre-fresh.md'
$parkPaper = New-OpPaper -JobId $parkPre -Over @{ operation = 'demo'; operation_args = '{}'; intake_allow_paths = $parkAllow }
$freshPaper = New-OpPaper -JobId $freshPre -Over @{ operation = 'demo'; operation_args = '{}'; intake_allow_paths = $freshAllow }
Write-OpUtf8 (Join-Path $preInbox ($parkPre + '.md')) $parkPaper.Raw
Write-OpUtf8 (Join-Path $preInbox ($freshPre + '.md')) $freshPaper.Raw
Write-OpUtf8 (Join-Path $preRoot ($parkAllow -replace '/', '\')) "parked`r`n"
Write-OpUtf8 (Join-Path $preRoot ($freshAllow -replace '/', '\')) "fresh`r`n"
$genRaw = "---`r`njob_id: $genPre`r`ncreated_at: 2026-11-24T00:00:00Z`r`ncreated_by: dispatch-047`r`ntarget_agent: gamma`r`ntype: implementation_poc`r`nintake_allow_paths: docs/dispatch-045/generic.md`r`n---`r`nbody`r`n"
$badRaw = "---`r`njob_id: $badPre`r`ncreated_at: 2026-11-24T00:00:00Z`r`ncreated_by: dispatch-047`r`ntarget_agent: gamma`r`n---`r`nbody`r`n"
Write-OpUtf8 (Join-Path $preInbox ($genPre + '.md')) $genRaw
Write-OpUtf8 (Join-Path $preInbox ($badPre + '.md')) $badRaw
function Get-OpInboxHash([string]$Path) {
    $raw = Get-Content -LiteralPath $Path -Raw -Encoding UTF8
    return ([string](Get-Sha256HexFromText -Text $raw)).Trim().ToUpperInvariant()
}
$script:JobIntakeFixtureInbox = $preInbox
$parkPreHash = Get-OpInboxHash (Join-Path $preInbox ($parkPre + '.md'))
$freshPreHash = Get-OpInboxHash (Join-Path $preInbox ($freshPre + '.md'))
$genPreHash = Get-OpInboxHash (Join-Path $preInbox ($genPre + '.md'))
$badPreHash = Get-OpInboxHash (Join-Path $preInbox ($badPre + '.md'))
$preFp = ('ab' * 32)
Save-JobIntakeJobRecord -RepoRoot $preRoot -JobId $parkPre -Rec @{
    job_id = $parkPre
    lifecycle = 'AWAITING_PUBLICATION_DECISION'
    post_approval_ready_fingerprint = $preFp
    content_sha256 = $parkPreHash.ToLowerInvariant()
    operation_status = 'ok'
}
Set-SingleJobExecutionScope -JobId $parkPre -ExpectedLiveContentHash $parkPreHash | Out-Null
$noDec = Test-SingleJobExecutionScopePreLaunchIntakeEligibility -RepoRoot $preRoot
Set-SingleJobExecutionScope -JobId $freshPre -ExpectedLiveContentHash $freshPreHash | Out-Null
$freshEl = Test-SingleJobExecutionScopePreLaunchIntakeEligibility -RepoRoot $preRoot
Set-SingleJobExecutionScope -JobId $genPre -ExpectedLiveContentHash $genPreHash | Out-Null
$genEl = Test-SingleJobExecutionScopePreLaunchIntakeEligibility -RepoRoot $preRoot
Set-SingleJobExecutionScope -JobId $badPre -ExpectedLiveContentHash $badPreHash | Out-Null
$badEl = Test-SingleJobExecutionScopePreLaunchIntakeEligibility -RepoRoot $preRoot
$null = Write-PublicationDecisionRecord -RepoRoot $preRoot -JobId $parkPre -ReadyFingerprint $preFp -JobSha256 $parkPreHash.ToLowerInvariant() -ReportRel 'docs/reports/pipeline-ready-job-op-pre-park.md'
Set-SingleJobExecutionScope -JobId $parkPre -ExpectedLiveContentHash $parkPreHash | Out-Null
$yesDec = Test-SingleJobExecutionScopePreLaunchIntakeEligibility -RepoRoot $preRoot
Clear-SingleJobExecutionScope
$preOk = ((-not $noDec.Eligible) -and [string]$noDec.Reason -eq 'OP_REPORT_EXISTS' -and (-not $freshEl.Eligible) -and [string]$freshEl.Reason -eq 'OP_REPORT_EXISTS' -and $genEl.Ok -and $genEl.Eligible -and [string]$genEl.Reason -eq '' -and (-not $badEl.Eligible) -and [string]$badEl.Reason -eq 'MALFORMED_FRONT_MATTER' -and $yesDec.Ok -and $yesDec.Eligible -and $yesDec.Dispatch -and [string]$yesDec.Reason -eq 'PUBLICATION_RELAUNCH_TOLERANCE')
$preDetail = 'noDec=' + [string]$noDec.Reason + ' fresh=' + [string]$freshEl.Reason + ' gen=' + [string]$genEl.Reason + '/' + [bool]$genEl.Eligible + ' bad=' + [string]$badEl.Reason + ' yes=' + [string]$yesDec.Reason
Write-OpResult 'VAL_OP_PRELAUNCH' $preOk $preDetail

function New-OpPublishWork {
    param([string]$Name, [string]$JobId, [string]$PaperRaw)
    $root = New-OpTempDir $Name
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
    Write-OpUtf8 (Join-Path $work '.gitignore') ".pipeline-local/`r`nscripts/`r`n"
    Write-OpUtf8 (Join-Path $work ('jobs\inbox\' + $JobId + '.md')) $PaperRaw
    & git -C $work add -- .gitignore ('jobs/inbox/' + $JobId + '.md') 2>&1 | Out-Null
    if ($LASTEXITCODE -ne 0) { $ErrorActionPreference = $prev; throw 'publish add failed' }
    & git -C $work -c user.email=dispatch-047@example.invalid -c user.name=dispatch-047 commit -m 'fixture' 2>&1 | Out-Null
    if ($LASTEXITCODE -ne 0) { $ErrorActionPreference = $prev; throw 'publish commit failed' }
    & git -C $work push -u origin main 2>&1 | Out-Null
    if ($LASTEXITCODE -ne 0) { $ErrorActionPreference = $prev; throw 'publish push failed' }
    $headText = & git -C $work rev-parse HEAD 2>&1
    $ErrorActionPreference = $prev
    if ($LASTEXITCODE -ne 0) { throw 'rev-parse failed' }
    $head = ([string]$headText).Trim().ToLowerInvariant()
    return [pscustomobject]@{ Work = (Get-FinalizerNormalizedPath (Resolve-Path -LiteralPath $work).Path); Head = $head }
}
function Save-OpPublishApproval([string]$Work, [string]$JobId, [string]$Sha) {
    $state = New-EmptyApprovalState
    $state.jobs[$JobId] = @{ status = 'APPROVED'; decision = 'approve'; used = $true; notified = $true; job_sha256 = $Sha.ToLowerInvariant() }
    $null = Save-ApprovalState -Path (Get-ApprovalStatePath -Repo $Work) -State $state
}

$pubJob = 'JOB-OP-PUB-001'
$pubAllow = 'docs/dispatch-045/pub.md'
$pubPaper = New-OpPaper -JobId $pubJob -Over @{ operation = 'demo-ok'; operation_args = $gateArgs; intake_allow_paths = $pubAllow }
$pubFx = New-OpPublishWork -Name 'pub' -JobId $pubJob -PaperRaw $pubPaper.Raw
$pubWork = $pubFx.Work
$copyPub = Start-Process -FilePath robocopy.exe -ArgumentList @($here, (Join-Path $pubWork 'scripts'), '/E', '/NFL', '/NDL', '/NJH', '/NJS', '/NC', '/NS') -Wait -PassThru -NoNewWindow
if ($copyPub.ExitCode -ge 8) { throw ('pub robocopy ' + $copyPub.ExitCode) }
Write-OpCatalog $pubWork (@{ version = 1; operations = @($okOp) } | ConvertTo-Json -Depth 8)
$script:JobIntakeFixtureInbox = Join-Path $pubWork 'jobs\inbox'
$script:JobIntakeMaxJobsPerCycle = 5
$script:JobIntakeNotifyDryRun = $true
$script:GitHubResidentDispatchLifecycleNotifyDryRun = $true
$env:OP045_CASE = 'ok'
Clear-SingleJobExecutionScope
$pubIntake = Invoke-JobIntakeCycle -RepoRoot $pubWork
$pubHash = Get-LiveJobInboxSha256 -RepoRoot $pubWork -JobId $pubJob
Save-OpPublishApproval $pubWork $pubJob $pubHash.Sha256
Initialize-TypedBridgeSpool $pubWork | Out-Null
Clear-SingleJobExecutionScope
$pubPark = Invoke-JobPostApprovalContinuationCycle -RepoRoot $pubWork
$pubRecPark = Read-JobIntakeJobRecord -RepoRoot $pubWork -JobId $pubJob
$pubParkLife = [string](Get-JobIntakeRecProp $pubRecPark 'lifecycle')
$pubParkFp = [string](Get-JobIntakeRecProp $pubRecPark 'post_approval_ready_fingerprint')
$prevGit = $ErrorActionPreference
$ErrorActionPreference = 'Continue'
$pubHeadPark = ([string](& git -C $pubWork rev-parse HEAD)).Trim().ToLowerInvariant()
$ErrorActionPreference = $prevGit
$pubAbsent = ($pubParkLife -eq 'AWAITING_PUBLICATION_DECISION' -and -not [string]::IsNullOrWhiteSpace($pubParkFp) -and $pubHeadPark -eq $pubFx.Head)
$pubDecPath = Get-PublicationDecisionPath -RepoRoot $pubWork -JobId $pubJob
$pubDecObj = $null
if (Test-Path -LiteralPath $pubDecPath) {
    try { $pubDecObj = Get-Content -LiteralPath $pubDecPath -Raw -Encoding UTF8 | ConvertFrom-Json } catch { $pubDecObj = $null }
}
$pubSource = ''
if ($null -ne $pubDecObj -and $null -ne $pubDecObj.PSObject.Properties['decision_source']) { $pubSource = [string]$pubDecObj.decision_source }
$pubCapPath = Join-Path $pubWork ('.pipeline-local\github-resident-dispatch\park-notice-' + $pubJob + '.capture.json')
$pubNotice = ''
if (Test-Path -LiteralPath $pubCapPath) {
    try { $pubNotice = [string]((Get-Content -LiteralPath $pubCapPath -Raw -Encoding UTF8 | ConvertFrom-Json).text) } catch { $pubNotice = '' }
}
$pubAutoNotice = $pubNotice.Contains('Work finished; publishing automatically.')
$pubReadyRel = Get-JobPostApprovalReadyReportRel -JobId $pubJob
$script:JobPostApprovalCanonicalTipOverride = $pubFx.Head
$prevTel = $env:FINALIZER_TEST_TELEGRAM_FAIL
$env:FINALIZER_TEST_TELEGRAM_FAIL = '1'
$null = Write-PublicationDecisionRecord -RepoRoot $pubWork -JobId $pubJob -ReadyFingerprint $pubParkFp -JobSha256 $pubHash.Sha256 -ReportRel $pubReadyRel
Clear-SingleJobExecutionScope
$pubRun = Invoke-JobPostApprovalContinuationCycle -RepoRoot $pubWork
$env:FINALIZER_TEST_TELEGRAM_FAIL = $prevTel
$script:JobPostApprovalCanonicalTipOverride = ''
$pubRec = Read-JobIntakeJobRecord -RepoRoot $pubWork -JobId $pubJob
$pubLife = [string](Get-JobIntakeRecProp $pubRec 'lifecycle')
$pubCommit = [string](Get-JobIntakeRecProp $pubRec 'post_approval_commit')
$ErrorActionPreference = 'Continue'
$pubNamesText = & git -C $pubWork show --name-only --pretty=format: $pubCommit 2>&1
$pubHeadNow = ([string](& git -C $pubWork rev-parse HEAD)).Trim().ToLowerInvariant()
$ErrorActionPreference = $prevGit
$pubNames = @($pubNamesText | ForEach-Object { ([string]$_).Trim() } | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
$pubWant = @($pubAllow, $pubReadyRel)
$pubSet = $true
if (@($pubNames).Count -ne 2) { $pubSet = $false }
foreach ($w in $pubWant) {
    $hit = $false
    foreach ($n in @($pubNames)) { if ($n -eq $w) { $hit = $true } }
    if (-not $hit) { $pubSet = $false }
}
$pubOk = ($pubAbsent -and $pubSource -eq 'auto' -and $pubAutoNotice -and $pubLife -eq 'VERIFIED' -and $pubCommit.Trim().ToLowerInvariant() -eq $pubHeadNow -and $pubHeadNow -ne $pubFx.Head -and $pubSet)
$pubDetail = 'absent=' + $pubAbsent + ' parkLife=' + $pubParkLife + ' park=' + [string]$pubPark.Status + '/' + [string]$pubPark.Reason + ' run=' + [string]$pubRun.Status + '/' + [string]$pubRun.Reason + ' life=' + $pubLife + ' commit=' + $pubCommit + ' names=' + ($pubNames -join ',')
Write-OpResult 'VAL_OP_PUBLICATION_E2E' $pubOk $pubDetail

function Invoke-OpPublicationRefusal {
    param([string]$Name, [string]$OpStatus, [string]$FingerprintMode)
    $job = 'JOB-OP-PUB-' + $Name.ToUpperInvariant()
    $allow = 'docs/dispatch-045/pub-' + $Name + '.md'
    $paper = New-OpPaper -JobId $job -Over @{ operation = 'demo'; operation_args = '{}'; intake_allow_paths = $allow }
    $fx = New-OpPublishWork -Name ('pub-' + $Name) -JobId $job -PaperRaw $paper.Raw
    $work = $fx.Work
    Write-OpUtf8 (Join-Path $work ($allow -replace '/', '\')) "body`r`n"
    Write-OpCatalog $work (@{ version = 1; operations = @($preOp) } | ConvertTo-Json -Depth 8)
    $hash = Get-LiveJobInboxSha256 -RepoRoot $work -JobId $job
    Save-OpPublishApproval $work $job $hash.Sha256
    $ready = Ensure-JobPostApprovalReadyReport -RepoRoot $work -JobId $job -AllowPaths @($allow) -ExpectedBaseSha $fx.Head
    $fpNow = Get-JobPostApprovalReadyFingerprint -RepoRoot $work -JobId $job -ReportPath $ready.ReportPath
    $storedFp = [string]$fpNow.Fingerprint
    if ($FingerprintMode -eq 'tamper') { $storedFp = ('cd' * 32) }
    Initialize-JobIntakeStore $work | Out-Null
    $null = Save-JobIntakeJobRecord -RepoRoot $work -JobId $job -Rec @{
        job_id = $job
        lifecycle = 'AWAITING_PUBLICATION_DECISION'
        content_sha256 = $hash.Sha256.ToLowerInvariant()
        operation_status = $OpStatus
        post_approval_report_rel = [string]$ready.ReportRel
        post_approval_ready_fingerprint = $storedFp
        post_approval_parked_at = '2026-11-26T00:00:00.0000000Z'
        changed_paths = @($allow)
        executed_at = '2026-11-26T00:00:00.0000000Z'
        reason = ''
    }
    $null = Write-PublicationDecisionRecord -RepoRoot $work -JobId $job -ReadyFingerprint $fpNow.Fingerprint -JobSha256 $hash.Sha256 -ReportRel $ready.ReportRel
    $script:JobPostApprovalCanonicalTipOverride = $fx.Head
    Clear-SingleJobExecutionScope
    $run = Invoke-JobPostApprovalContinuationCycle -RepoRoot $work
    $script:JobPostApprovalCanonicalTipOverride = ''
    $rec = Read-JobIntakeJobRecord -RepoRoot $work -JobId $job
    $blocked = Test-JobPostApprovalBool (Get-JobIntakeRecProp $rec 'post_approval_blocked')
    $why = [string](Get-JobIntakeRecProp $rec 'post_approval_block_reason')
    $ge = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    $headNow = ([string](& git -C $work rev-parse HEAD)).Trim().ToLowerInvariant()
    $ErrorActionPreference = $ge
    return [pscustomobject]@{
        Run = $run; Blocked = $blocked; Reason = $why; HeadSame = ($headNow -eq $fx.Head); Life = [string](Get-JobIntakeRecProp $rec 'lifecycle')
    }
}
$statRef = Invoke-OpPublicationRefusal -Name 'stat' -OpStatus 'failed' -FingerprintMode 'keep'
$statOk = ($statRef.Blocked -and $statRef.Reason -eq 'OPERATION_STATUS_NOT_OK:failed' -and $statRef.HeadSame -and [string]$statRef.Run.Status -eq 'BLOCKED')
Write-OpResult 'VAL_OP_PUBLICATION_STATUS' $statOk ('reason=' + $statRef.Reason + ' blocked=' + $statRef.Blocked + ' head=' + $statRef.HeadSame + ' run=' + [string]$statRef.Run.Status + '/' + [string]$statRef.Run.Reason + ' life=' + $statRef.Life)
$fpRef = Invoke-OpPublicationRefusal -Name 'fpr' -OpStatus 'ok' -FingerprintMode 'tamper'
$fpOk = ($fpRef.Blocked -and $fpRef.Reason -eq 'READY_FINGERPRINT_MISMATCH' -and $fpRef.HeadSame -and [string]$fpRef.Run.Status -eq 'BLOCKED')
Write-OpResult 'VAL_OP_PUBLICATION_FINGERPRINT' $fpOk ('reason=' + $fpRef.Reason + ' blocked=' + $fpRef.Blocked + ' head=' + $fpRef.HeadSame + ' run=' + [string]$fpRef.Run.Status + '/' + [string]$fpRef.Run.Reason + ' life=' + $fpRef.Life)
$script:JobPostApprovalCanonicalTipOverride = ''
Clear-SingleJobExecutionScope

function Invoke-OpDriftPublication {
    param([string]$Name, [string]$AdvanceRel, [switch]$ForceAdd, [int]$WaitCycles = 1)
    $job = 'JOB-OP-DRIFT-' + $Name.ToUpperInvariant()
    $allow = 'docs/dispatch-045/drift-' + $Name + '.md'
    $paper = New-OpPaper -JobId $job -Over @{ operation = 'demo-ok'; operation_args = $gateArgs; intake_allow_paths = $allow }
    $fx = New-OpPublishWork -Name ('drift-' + $Name) -JobId $job -PaperRaw $paper.Raw
    $work = $fx.Work
    $copy = Start-Process -FilePath robocopy.exe -ArgumentList @($here, (Join-Path $work 'scripts'), '/E', '/NFL', '/NDL', '/NJH', '/NJS', '/NC', '/NS') -Wait -PassThru -NoNewWindow
    if ($copy.ExitCode -ge 8) { throw ('drift robocopy ' + $copy.ExitCode) }
    Write-OpCatalog $work (@{ version = 1; operations = @($okOp) } | ConvertTo-Json -Depth 8)
    $script:JobIntakeFixtureInbox = Join-Path $work 'jobs\inbox'
    $script:JobIntakeMaxJobsPerCycle = 5
    $script:JobIntakeNotifyDryRun = $true
    $script:GitHubResidentDispatchLifecycleNotifyDryRun = $true
    $env:OP045_CASE = 'ok'
    Clear-SingleJobExecutionScope
    $null = Invoke-JobIntakeCycle -RepoRoot $work
    $hash = Get-LiveJobInboxSha256 -RepoRoot $work -JobId $job
    Save-OpPublishApproval $work $job $hash.Sha256
    Initialize-TypedBridgeSpool $work | Out-Null
    Clear-SingleJobExecutionScope
    $park = Invoke-JobPostApprovalContinuationCycle -RepoRoot $work
    $parkRec = Read-JobIntakeJobRecord -RepoRoot $work -JobId $job
    $parkLife = [string](Get-JobIntakeRecProp $parkRec 'lifecycle')
    $parkFp = [string](Get-JobIntakeRecProp $parkRec 'post_approval_ready_fingerprint')
    Write-OpUtf8 (Join-Path $work ($AdvanceRel -replace '/', '\')) "surface`r`n"
    $ge = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    $addArgs = @('add')
    if ($ForceAdd) { $addArgs += '-f' }
    $addArgs += @('--', $AdvanceRel)
    & git -C $work @addArgs 2>&1 | Out-Null
    if ($LASTEXITCODE -ne 0) { $ErrorActionPreference = $ge; throw ('drift add ' + $Name) }
    & git -C $work -c user.email=dispatch-048@example.invalid -c user.name=dispatch-048 commit -m 'advance tip' 2>&1 | Out-Null
    if ($LASTEXITCODE -ne 0) { $ErrorActionPreference = $ge; throw ('drift commit ' + $Name) }
    & git -C $work push origin main 2>&1 | Out-Null
    if ($LASTEXITCODE -ne 0) { $ErrorActionPreference = $ge; throw ('drift push ' + $Name) }
    $tip = ([string](& git -C $work rev-parse HEAD)).Trim().ToLowerInvariant()
    $ErrorActionPreference = $ge
    $readyRel = Get-JobPostApprovalReadyReportRel -JobId $job
    $script:JobPostApprovalCanonicalTipOverride = $tip
    $prevTel = $env:FINALIZER_TEST_TELEGRAM_FAIL
    $env:FINALIZER_TEST_TELEGRAM_FAIL = '1'
    $null = Write-PublicationDecisionRecord -RepoRoot $work -JobId $job -ReadyFingerprint $parkFp -JobSha256 $hash.Sha256 -ReportRel $readyRel
    Clear-SingleJobExecutionScope
    if ($WaitCycles -lt 1) { $WaitCycles = 1 }
    $run = $null
    $statusList = New-Object System.Collections.Generic.List[string]
    $noticeFpAtBound = ''
    $noticeMtimeAtBound = [datetime]::MinValue
    $noticeFpAfter = ''
    $noticeMtimeAfter = [datetime]::MinValue
    $safeJob = ($job -replace '[^A-Za-z0-9._-]', '_')
    $noticePath = Join-Path $work ('.pipeline-local\github-resident-dispatch\finalization-wait-notify-' + $safeJob + '.json')
    $capturePath = Join-Path $work ('.pipeline-local\github-resident-dispatch\BLOCKED-' + $job + '.json')
    for ($waitI = 0; $waitI -lt $WaitCycles; $waitI++) {
        $run = Invoke-JobPostApprovalContinuationCycle -RepoRoot $work
        [void]$statusList.Add([string]$run.Status)
        if ($waitI -eq 4 -and (Test-Path -LiteralPath $noticePath)) {
            try { $noticeFpAtBound = [string]((Get-Content -LiteralPath $noticePath -Raw -Encoding UTF8 | ConvertFrom-Json).fingerprint) } catch { $noticeFpAtBound = '' }
            if (Test-Path -LiteralPath $capturePath) { $noticeMtimeAtBound = (Get-Item -LiteralPath $capturePath).LastWriteTimeUtc }
        }
    }
    if (Test-Path -LiteralPath $noticePath) {
        try { $noticeFpAfter = [string]((Get-Content -LiteralPath $noticePath -Raw -Encoding UTF8 | ConvertFrom-Json).fingerprint) } catch { $noticeFpAfter = '' }
    }
    if (Test-Path -LiteralPath $capturePath) { $noticeMtimeAfter = (Get-Item -LiteralPath $capturePath).LastWriteTimeUtc }
    $env:FINALIZER_TEST_TELEGRAM_FAIL = $prevTel
    $script:JobPostApprovalCanonicalTipOverride = ''
    $rec = Read-JobIntakeJobRecord -RepoRoot $work -JobId $job
    $ErrorActionPreference = 'Continue'
    $headNow = ([string](& git -C $work rev-parse HEAD)).Trim().ToLowerInvariant()
    $commit = [string](Get-JobIntakeRecProp $rec 'post_approval_commit')
    $namesText = @()
    if (-not [string]::IsNullOrWhiteSpace($commit)) {
        $namesText = & git -C $work show --name-only --pretty=format: $commit 2>&1
    }
    $ErrorActionPreference = $ge
    $names = @($namesText | ForEach-Object { ([string]$_).Trim() } | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
    return [pscustomobject]@{
        ParkLife = $parkLife
        ParkFp = $parkFp
        ParkStatus = [string]$park.Status
        ParkReason = [string]$park.Reason
        Base = $fx.Head
        Tip = $tip
        Run = $run
        Life = [string](Get-JobIntakeRecProp $rec 'lifecycle')
        Blocked = (Test-JobPostApprovalBool (Get-JobIntakeRecProp $rec 'post_approval_blocked'))
        BlockReason = [string](Get-JobIntakeRecProp $rec 'post_approval_block_reason')
        Commit = $commit
        Head = $headNow
        Names = @($names)
        Allow = $allow
        ReadyRel = $readyRel
        Work = $work
        Job = $job
        Statuses = @($statusList.ToArray())
        NoticeFpAtBound = $noticeFpAtBound
        NoticeFpAfter = $noticeFpAfter
        NoticeMtimeSame = ($noticeMtimeAtBound -ne [datetime]::MinValue -and $noticeMtimeAtBound -eq $noticeMtimeAfter)
        NoticePath = $noticePath
        CapturePath = $capturePath
    }
}
$driftIn = Invoke-OpDriftPublication -Name 'install' -AdvanceRel 'scripts/dispatch-048-surface.txt' -ForceAdd
$driftInSet = (@($driftIn.Names).Count -eq 2)
foreach ($w in @($driftIn.Allow, $driftIn.ReadyRel)) {
    $hit = $false
    foreach ($n in @($driftIn.Names)) { if ($n -eq $w) { $hit = $true } }
    if (-not $hit) { $driftInSet = $false }
}
$driftInOk = ($driftIn.ParkLife -eq 'AWAITING_PUBLICATION_DECISION' -and -not [string]::IsNullOrWhiteSpace($driftIn.ParkFp) -and $driftIn.Tip -ne $driftIn.Base -and $driftIn.Life -eq 'VERIFIED' -and $driftIn.Commit.Trim().ToLowerInvariant() -eq $driftIn.Head -and $driftIn.Head -ne $driftIn.Tip -and $driftInSet)
$driftInDetail = 'park=' + $driftIn.ParkLife + '/' + $driftIn.ParkStatus + '/' + $driftIn.ParkReason + ' run=' + [string]$driftIn.Run.Status + '/' + [string]$driftIn.Run.Reason + ' life=' + $driftIn.Life + ' commit=' + $driftIn.Commit + ' names=' + ($driftIn.Names -join ',')
Write-OpResult 'VAL_OP_PUBLICATION_DRIFT_INSTALL' $driftInOk $driftInDetail
$driftFor = Invoke-OpDriftPublication -Name 'foreign' -AdvanceRel 'docs/dispatch-048-foreign.md'
$driftForOk = ($driftFor.ParkLife -eq 'AWAITING_PUBLICATION_DECISION' -and $driftFor.Tip -ne $driftFor.Base -and [string]$driftFor.Run.Status -eq 'WAITING' -and [string]$driftFor.Run.Reason -eq 'BASE_SHA_DRIFT' -and $driftFor.Life -eq 'AWAITING_PUBLICATION_DECISION' -and -not $driftFor.Blocked -and $driftFor.Head -eq $driftFor.Tip -and [string]::IsNullOrWhiteSpace($driftFor.Commit))
$driftForDetail = 'park=' + $driftFor.ParkLife + ' run=' + [string]$driftFor.Run.Status + '/' + [string]$driftFor.Run.Reason + ' life=' + $driftFor.Life + ' blocked=' + $driftFor.Blocked + ' reason=' + $driftFor.BlockReason + ' head=' + $driftFor.Head + ' tip=' + $driftFor.Tip
Write-OpResult 'VAL_OP_PUBLICATION_DRIFT_FOREIGN' $driftForOk $driftForDetail
$driftInbox = Invoke-OpDriftPublication -Name 'inbox' -AdvanceRel 'jobs/inbox/JOB-OP-DRIFT-INBOX-NOTE.md'
$driftInboxSet = (@($driftInbox.Names).Count -eq 2)
foreach ($w in @($driftInbox.Allow, $driftInbox.ReadyRel)) {
    $hit = $false
    foreach ($n in @($driftInbox.Names)) { if ($n -eq $w) { $hit = $true } }
    if (-not $hit) { $driftInboxSet = $false }
}
$driftInboxOk = ($driftInbox.ParkLife -eq 'AWAITING_PUBLICATION_DECISION' -and -not [string]::IsNullOrWhiteSpace($driftInbox.ParkFp) -and $driftInbox.Tip -ne $driftInbox.Base -and $driftInbox.Life -eq 'VERIFIED' -and $driftInbox.Commit.Trim().ToLowerInvariant() -eq $driftInbox.Head -and $driftInbox.Head -ne $driftInbox.Tip -and $driftInboxSet)
$driftInboxDetail = 'park=' + $driftInbox.ParkLife + ' run=' + [string]$driftInbox.Run.Status + '/' + [string]$driftInbox.Run.Reason + ' life=' + $driftInbox.Life + ' names=' + ($driftInbox.Names -join ',')
Write-OpResult 'VAL_OP_PUBLICATION_DRIFT_INBOX' $driftInboxOk $driftInboxDetail
$driftBound = Invoke-OpDriftPublication -Name 'bound' -AdvanceRel 'docs/dispatch-082-bound.md' -WaitCycles 6
$boundEarly = $true
for ($bi = 0; $bi -lt 4; $bi++) {
    if ([string]$driftBound.Statuses[$bi] -ne 'WAITING') { $boundEarly = $false }
}
$boundNoticeText = ''
if (Test-Path -LiteralPath ([string]$driftBound.CapturePath)) {
    try { $boundNoticeText = [System.IO.File]::ReadAllText([string]$driftBound.CapturePath) } catch { $boundNoticeText = '' }
}
$boundOk = ($boundEarly -and [string]$driftBound.Statuses[4] -eq 'BLOCKED' -and [string]$driftBound.Statuses[5] -eq 'IDLE' `
        -and $driftBound.Blocked -and $driftBound.BlockReason -eq 'BASE_SHA_DRIFT' `
        -and $driftBound.Life -eq 'AWAITING_PUBLICATION_DECISION' `
        -and -not [string]::IsNullOrWhiteSpace([string]$driftBound.NoticeFpAtBound) `
        -and [string]$driftBound.NoticeFpAtBound -eq [string]$driftBound.NoticeFpAfter `
        -and [bool]$driftBound.NoticeMtimeSame `
        -and $boundNoticeText.Contains('docs/dispatch-082-bound.md') `
        -and $boundNoticeText.Contains('Blocked'))
$boundDetail = 'statuses=' + ($driftBound.Statuses -join ',') + ' blocked=' + $driftBound.Blocked + ' reason=' + $driftBound.BlockReason + ' fpSame=' + ([string]$driftBound.NoticeFpAtBound -eq [string]$driftBound.NoticeFpAfter) + ' mtime=' + $driftBound.NoticeMtimeSame
Write-OpResult 'VAL_OP_PUBLICATION_DRIFT_BOUND' $boundOk $boundDetail
$script:GitHubResidentDispatchSkipFetch = $true
$script:JobPostApprovalCanonicalTipOverride = [string]$driftBound.Tip
$prevTelBound = $env:FINALIZER_TEST_TELEGRAM_FAIL
$env:FINALIZER_TEST_TELEGRAM_FAIL = '1'
$tamperTarget = Join-Path ([string]$driftBound.Work) (([string]$driftBound.Allow) -replace '/', '\')
$tamperBefore = ''
if (Test-Path -LiteralPath $tamperTarget) { $tamperBefore = [System.IO.File]::ReadAllText($tamperTarget) }
[System.IO.File]::WriteAllText($tamperTarget, ($tamperBefore + "tampered`r`n"))
$tamperPub = Publish-GitHubResidentReadyJobDecision -RepoRoot ([string]$driftBound.Work) -JobId ([string]$driftBound.Job) -ReadyFingerprint ([string]$driftBound.ParkFp)
$tamperOk = (-not [bool]$tamperPub.Ok -and [string]$tamperPub.Reason -eq 'DELIVERABLE_FINGERPRINT_MISMATCH')
Write-OpResult 'VAL_OP_PUBLICATION_DRIFT_REBASE_TAMPER' $tamperOk ('reason=' + [string]$tamperPub.Reason + ' detail=' + [string]$tamperPub.Detail)
[System.IO.File]::WriteAllText($tamperTarget, $tamperBefore)
$rebasePub = Publish-GitHubResidentReadyJobDecision -RepoRoot ([string]$driftBound.Work) -JobId ([string]$driftBound.Job) -ReadyFingerprint ([string]$driftBound.ParkFp)
$rebaseRec = Read-JobIntakeJobRecord -RepoRoot ([string]$driftBound.Work) -JobId ([string]$driftBound.Job)
$rebaseLife = [string](Get-JobIntakeRecProp $rebaseRec 'lifecycle')
$rebaseCommit = [string](Get-JobIntakeRecProp $rebaseRec 'post_approval_commit')
$geRebase = $ErrorActionPreference
$ErrorActionPreference = 'Continue'
$rebaseHead = ([string](& git -C ([string]$driftBound.Work) rev-parse HEAD)).Trim().ToLowerInvariant()
$ErrorActionPreference = $geRebase
$rebaseParent = ''
if (-not [string]::IsNullOrWhiteSpace($rebaseCommit)) {
    $ErrorActionPreference = 'Continue'
    $rebaseParent = ([string](& git -C ([string]$driftBound.Work) rev-parse ($rebaseCommit + '^'))).Trim().ToLowerInvariant()
    $ErrorActionPreference = $geRebase
}
$rebaseOk = ([bool]$rebasePub.Ok -and [string]$rebasePub.Reason -eq 'PUBLISH_REBASE_FINALIZED' -and $rebaseLife -eq 'VERIFIED' `
        -and $rebaseCommit.Trim().ToLowerInvariant() -eq $rebaseHead -and $rebaseParent -eq ([string]$driftBound.Tip).Trim().ToLowerInvariant())
Write-OpResult 'VAL_OP_PUBLICATION_DRIFT_REBASE' $rebaseOk ('pub=' + [string]$rebasePub.Reason + '/' + [string]$rebasePub.Detail + ' life=' + $rebaseLife + ' head=' + $rebaseHead + ' parent=' + $rebaseParent + ' tip=' + $driftBound.Tip)
$env:FINALIZER_TEST_TELEGRAM_FAIL = $prevTelBound
$script:JobPostApprovalCanonicalTipOverride = ''
$script:GitHubResidentDispatchSkipFetch = $false
Clear-SingleJobExecutionScope

$autoJob = 'JOB-OP-AUTO-001'
$autoAllow = 'docs/dispatch-045/auto.md'
$autoPaper = New-OpPaper -JobId $autoJob -Over @{ operation = 'demo-ok'; operation_args = $gateArgs; intake_allow_paths = $autoAllow; publication = 'auto' }
$autoFx = New-OpPublishWork -Name 'auto' -JobId $autoJob -PaperRaw $autoPaper.Raw
$autoWork = $autoFx.Work
$copyAuto = Start-Process -FilePath robocopy.exe -ArgumentList @($here, (Join-Path $autoWork 'scripts'), '/E', '/NFL', '/NDL', '/NJH', '/NJS', '/NC', '/NS') -Wait -PassThru -NoNewWindow
if ($copyAuto.ExitCode -ge 8) { throw ('auto robocopy ' + $copyAuto.ExitCode) }
Write-OpCatalog $autoWork (@{ version = 1; operations = @($okOp) } | ConvertTo-Json -Depth 8)
$script:JobIntakeFixtureInbox = Join-Path $autoWork 'jobs\inbox'
$script:JobIntakeMaxJobsPerCycle = 5
$script:JobIntakeNotifyDryRun = $true
$script:GitHubResidentDispatchLifecycleNotifyDryRun = $true
$env:OP045_CASE = 'ok'
Clear-SingleJobExecutionScope
$null = Invoke-JobIntakeCycle -RepoRoot $autoWork
$autoHash = Get-LiveJobInboxSha256 -RepoRoot $autoWork -JobId $autoJob
Save-OpPublishApproval $autoWork $autoJob $autoHash.Sha256
Initialize-TypedBridgeSpool $autoWork | Out-Null
Clear-SingleJobExecutionScope
$autoPark = Invoke-JobPostApprovalContinuationCycle -RepoRoot $autoWork
$autoRecPark = Read-JobIntakeJobRecord -RepoRoot $autoWork -JobId $autoJob
$autoParkLife = [string](Get-JobIntakeRecProp $autoRecPark 'lifecycle')
$autoParkFp = [string](Get-JobIntakeRecProp $autoRecPark 'post_approval_ready_fingerprint')
$autoReadyRel = Get-JobPostApprovalReadyReportRel -JobId $autoJob
$autoDecPath = Get-PublicationDecisionPath -RepoRoot $autoWork -JobId $autoJob
$autoDec = $null
if (Test-Path -LiteralPath $autoDecPath) {
    try { $autoDec = Get-Content -LiteralPath $autoDecPath -Raw -Encoding UTF8 | ConvertFrom-Json } catch { $autoDec = $null }
}
$autoSource = ''
$autoDecJob = ''
$autoDecFp = ''
$autoDecDecision = ''
if ($null -ne $autoDec) {
    if ($null -ne $autoDec.PSObject.Properties['decision_source']) { $autoSource = [string]$autoDec.decision_source }
    if ($null -ne $autoDec.PSObject.Properties['job_id']) { $autoDecJob = [string]$autoDec.job_id }
    if ($null -ne $autoDec.PSObject.Properties['ready_fingerprint']) { $autoDecFp = [string]$autoDec.ready_fingerprint }
    if ($null -ne $autoDec.PSObject.Properties['decision']) { $autoDecDecision = [string]$autoDec.decision }
}
$autoAuth = Test-PublicationDecisionAuthorization -RepoRoot $autoWork -JobId $autoJob -ReadyFingerprint $autoParkFp -LiveJobSha256 $autoHash.Sha256
$autoCapPath = Join-Path $autoWork ('.pipeline-local\github-resident-dispatch\park-notice-' + $autoJob + '.capture.json')
$autoNotice = ''
$autoKind = ''
if (Test-Path -LiteralPath $autoCapPath) {
    try {
        $autoCap = Get-Content -LiteralPath $autoCapPath -Raw -Encoding UTF8 | ConvertFrom-Json
        $autoNotice = [string]$autoCap.text
        $autoKind = [string]$autoCap.kind
    }
    catch { $autoNotice = ''; $autoKind = '' }
}
$script:JobPostApprovalCanonicalTipOverride = $autoFx.Head
$prevTelAuto = $env:FINALIZER_TEST_TELEGRAM_FAIL
$env:FINALIZER_TEST_TELEGRAM_FAIL = '1'
Clear-SingleJobExecutionScope
$autoRun = Invoke-JobPostApprovalContinuationCycle -RepoRoot $autoWork
$env:FINALIZER_TEST_TELEGRAM_FAIL = $prevTelAuto
$script:JobPostApprovalCanonicalTipOverride = ''
$autoRec = Read-JobIntakeJobRecord -RepoRoot $autoWork -JobId $autoJob
$autoLife = [string](Get-JobIntakeRecProp $autoRec 'lifecycle')
$autoCommit = [string](Get-JobIntakeRecProp $autoRec 'post_approval_commit')
$ErrorActionPreference = 'Continue'
$autoNamesText = & git -C $autoWork show --name-only --pretty=format: $autoCommit 2>&1
$autoHeadNow = ([string](& git -C $autoWork rev-parse HEAD)).Trim().ToLowerInvariant()
$ErrorActionPreference = 'Stop'
$autoNames = @($autoNamesText | ForEach-Object { ([string]$_).Trim() } | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
$autoWant = @($autoAllow, $autoReadyRel)
$autoSet = (@($autoNames).Count -eq 2)
foreach ($w in $autoWant) {
    $hit = $false
    foreach ($n in @($autoNames)) { if ($n -eq $w) { $hit = $true } }
    if (-not $hit) { $autoSet = $false }
}
$autoOk = ($autoParkLife -eq 'AWAITING_PUBLICATION_DECISION' -and $autoSource -eq 'auto' -and $autoDecJob -eq $autoJob -and $autoDecFp -eq $autoParkFp.Trim().ToLowerInvariant() -and $autoDecDecision -eq 'publish' -and [bool]$autoAuth.Ok -and $autoKind -eq 'COMPLETED' -and $autoNotice.Contains('Work finished; publishing automatically.') -and $autoLife -eq 'VERIFIED' -and $autoCommit.Trim().ToLowerInvariant() -eq $autoHeadNow -and $autoSet)
Write-OpResult 'VAL_OP_AUTO_PUBLICATION' $autoOk ('park=' + $autoParkLife + '/' + [string]$autoPark.Status + '/' + [string]$autoPark.Reason + ' source=' + $autoSource + ' auth=' + [bool]$autoAuth.Ok + '/' + [string]$autoAuth.Reason + ' notice=' + $autoKind + '/' + $autoNotice + ' run=' + [string]$autoRun.Status + '/' + [string]$autoRun.Reason + ' life=' + $autoLife + ' names=' + ($autoNames -join ','))

$skipJob = 'JOB-OP-AUTO-SKIP-001'
$skipAllow = 'docs/dispatch-045/auto-skip.md'
$skipPaper = New-OpPaper -JobId $skipJob -Over @{ operation = 'demo-ok'; operation_args = $gateArgs; intake_allow_paths = $skipAllow; publication = 'auto' }
$skipFx = New-OpPublishWork -Name 'autoskip' -JobId $skipJob -PaperRaw $skipPaper.Raw
$skipWork = $skipFx.Work
$copySkip = Start-Process -FilePath robocopy.exe -ArgumentList @($here, (Join-Path $skipWork 'scripts'), '/E', '/NFL', '/NDL', '/NJH', '/NJS', '/NC', '/NS') -Wait -PassThru -NoNewWindow
if ($copySkip.ExitCode -ge 8) { throw ('autoskip robocopy ' + $copySkip.ExitCode) }
Write-OpCatalog $skipWork (@{ version = 1; operations = @($okOp) } | ConvertTo-Json -Depth 8)
$script:JobIntakeFixtureInbox = Join-Path $skipWork 'jobs\inbox'
$script:JobIntakeNotifyDryRun = $true
$script:GitHubResidentDispatchLifecycleNotifyDryRun = $true
$env:OP045_CASE = 'ok'
Clear-SingleJobExecutionScope
$null = Invoke-JobIntakeCycle -RepoRoot $skipWork
$skipHash = Get-LiveJobInboxSha256 -RepoRoot $skipWork -JobId $skipJob
Save-OpPublishApproval $skipWork $skipJob $skipHash.Sha256
Initialize-TypedBridgeSpool $skipWork | Out-Null
Write-OpUtf8 (Join-Path $skipWork '.pipeline-local\publication-decisions') "not-a-directory`r`n"
Clear-SingleJobExecutionScope
$skipPark = Invoke-JobPostApprovalContinuationCycle -RepoRoot $skipWork
$skipRec = Read-JobIntakeJobRecord -RepoRoot $skipWork -JobId $skipJob
$skipLife = [string](Get-JobIntakeRecProp $skipRec 'lifecycle')
$skipWhy = [string](Get-JobIntakeRecProp $skipRec 'post_approval_publication_reason')
$skipDec = Test-Path -LiteralPath (Get-PublicationDecisionPath -RepoRoot $skipWork -JobId $skipJob)
$skipCapPath = Join-Path $skipWork ('.pipeline-local\github-resident-dispatch\park-notice-' + $skipJob + '.capture.json')
$skipNotice = ''
if (Test-Path -LiteralPath $skipCapPath) {
    try { $skipNotice = [string]((Get-Content -LiteralPath $skipCapPath -Raw -Encoding UTF8 | ConvertFrom-Json).text) } catch { $skipNotice = '' }
}
$skipLog = ''
$skipLogPath = Get-GitHubResidentDispatchLogPath -RepoRoot $skipWork
if (Test-Path -LiteralPath $skipLogPath) { $skipLog = [IO.File]::ReadAllText($skipLogPath) }
$skipManual = $skipNotice.Contains('Work finished; results parked. Next: local publish or discard (')
$skipOk = ($skipLife -eq 'AWAITING_PUBLICATION_DECISION' -and $skipWhy -eq 'PUBLICATION_NOT_DECIDED' -and -not $skipDec -and $skipManual -and $skipNotice -ne 'Work finished; publishing automatically.' -and $skipLog.Contains('AUTO_PUBLICATION_SKIPPED job=' + $skipJob + ' reason=WRITE_FAILED') -and [string]$skipPark.Status -eq 'PARKED')
Write-OpResult 'VAL_OP_AUTO_PUBLICATION_SKIP' $skipOk ('life=' + $skipLife + ' why=' + $skipWhy + ' dec=' + $skipDec + ' status=' + [string]$skipPark.Status + '/' + [string]$skipPark.Reason + ' log=' + $skipLog.Contains('AUTO_PUBLICATION_SKIPPED'))

function Invoke-OpListShape {
    param([string]$Name, [string]$PaperAllow, $RecordAllow, $Changed)
    $job = 'JOB-OP-SHAPE-' + $Name.ToUpperInvariant()
    $paper = New-OpPaper -JobId $job -Over @{ operation = 'demo'; operation_args = '{}'; intake_allow_paths = $PaperAllow }
    $fx = New-OpPublishWork -Name ('shape-' + $Name) -JobId $job -PaperRaw $paper.Raw
    $work = $fx.Work
    Write-OpUtf8 (Join-Path $work ($PaperAllow -replace '/', '\')) "body`r`n"
    Write-OpCatalog $work (@{ version = 1; operations = @($preOp) } | ConvertTo-Json -Depth 8)
    $hash = Get-LiveJobInboxSha256 -RepoRoot $work -JobId $job
    Save-OpPublishApproval $work $job $hash.Sha256
    $ready = Ensure-JobPostApprovalReadyReport -RepoRoot $work -JobId $job -AllowPaths @($PaperAllow) -ExpectedBaseSha $fx.Head
    $fpNow = Get-JobPostApprovalReadyFingerprint -RepoRoot $work -JobId $job -ReportPath $ready.ReportPath
    Initialize-JobIntakeStore $work | Out-Null
    $rec = @{
        job_id = $job
        lifecycle = 'AWAITING_PUBLICATION_DECISION'
        content_sha256 = $hash.Sha256.ToLowerInvariant()
        operation_status = 'ok'
        post_approval_report_rel = [string]$ready.ReportRel
        post_approval_ready_fingerprint = [string]$fpNow.Fingerprint
        post_approval_parked_at = '2026-11-26T00:00:00.0000000Z'
        executed_at = '2026-11-26T00:00:00.0000000Z'
        reason = ''
    }
    if ($null -ne $RecordAllow) { $rec['approval_finalize_allow_paths'] = @($RecordAllow) }
    $changedList = @()
    if ($null -ne $Changed) { $changedList = @($Changed) }
    $rec['changed_paths'] = $changedList
    $null = Save-JobIntakeJobRecord -RepoRoot $work -JobId $job -Rec $rec
    $loaded = Read-JobIntakeJobRecord -RepoRoot $work -JobId $job
    $script:JobPostApprovalCanonicalTipOverride = $fx.Head
    try {
        return (Test-FixedOperationPublicationPreconditions -RepoRoot $work -JobId $job -Rec $loaded)
    }
    finally {
        $script:JobPostApprovalCanonicalTipOverride = ''
    }
}
function Test-OpShapeHasPath($Paths, [string]$Want) {
    foreach ($p in @($Paths)) { if ([string]$p -eq $Want) { return $true } }
    return $false
}
$shapeFbAllow = 'docs/dispatch-045/shape-fb.md'
$shapeFb = Invoke-OpListShape -Name 'fb' -PaperAllow $shapeFbAllow -RecordAllow $null -Changed @($shapeFbAllow)
$shapeFbOk = ([bool]$shapeFb.Ok -and [string]$shapeFb.Reason -ne 'SCOPE_VIOLATION' -and (Test-OpShapeHasPath $shapeFb.AllowPaths $shapeFbAllow))
Write-OpResult 'VAL_OP_SHAPE_FALLBACK' $shapeFbOk ('ok=' + [bool]$shapeFb.Ok + ' reason=' + [string]$shapeFb.Reason + ' allow=' + (@($shapeFb.AllowPaths) -join ','))

$shapeZeroAllow = 'docs/dispatch-045/shape-zero.md'
$shapeZero = Invoke-OpListShape -Name 'zero' -PaperAllow $shapeZeroAllow -RecordAllow @($shapeZeroAllow) -Changed @()
$shapeZeroCount = @($shapeZero.ChangedPaths).Count
$shapeZeroOk = ([bool]$shapeZero.Ok -and [string]$shapeZero.Reason -ne 'SCOPE_VIOLATION' -and $shapeZeroCount -eq 0)
Write-OpResult 'VAL_OP_SHAPE_CHANGED_ZERO' $shapeZeroOk ('ok=' + [bool]$shapeZero.Ok + ' reason=' + [string]$shapeZero.Reason + ' changed=' + $shapeZeroCount)

$shapeOneAllow = 'docs/dispatch-045/shape-one.md'
$shapeOne = Invoke-OpListShape -Name 'one' -PaperAllow $shapeOneAllow -RecordAllow @($shapeOneAllow) -Changed @($shapeOneAllow)
$shapeOnePaths = @($shapeOne.ChangedPaths)
$shapeOneOk = ([bool]$shapeOne.Ok -and $shapeOnePaths.Count -eq 1 -and [string]$shapeOnePaths[0] -eq $shapeOneAllow)
Write-OpResult 'VAL_OP_SHAPE_CHANGED_ONE' $shapeOneOk ('ok=' + [bool]$shapeOne.Ok + ' reason=' + [string]$shapeOne.Reason + ' changed=' + ($shapeOnePaths -join ','))

$shapeTwoA = 'docs/dispatch-045/shape-two-a.md'
$shapeTwoB = 'docs/dispatch-045/shape-two-b.md'
$shapeTwo = Invoke-OpListShape -Name 'two' -PaperAllow $shapeTwoA -RecordAllow @($shapeTwoA, $shapeTwoB) -Changed @($shapeTwoA, $shapeTwoB)
$shapeTwoPaths = @($shapeTwo.ChangedPaths)
$shapeTwoOk = ([bool]$shapeTwo.Ok -and [string]$shapeTwo.Reason -ne 'SCOPE_VIOLATION' -and $shapeTwoPaths.Count -eq 2 -and [string]$shapeTwoPaths[0] -eq $shapeTwoA -and [string]$shapeTwoPaths[1] -eq $shapeTwoB)
Write-OpResult 'VAL_OP_SHAPE_CHANGED_TWO' $shapeTwoOk ('ok=' + [bool]$shapeTwo.Ok + ' reason=' + [string]$shapeTwo.Reason + ' changed=' + ($shapeTwoPaths -join ','))

$shapePark = New-OpGitRepo 'shape-park'
Write-OpUtf8 (Join-Path $shapePark '.gitignore') ".pipeline-local/`r`nscripts/`r`n"
$shapeParkFirst = 'docs/dispatch-045/shape-park-a.md'
$shapeParkSecond = 'docs/dispatch-045/shape-park-b.md'
$shapeParkJob = 'JOB-OP-SHAPE-PARK'
$shapeParkPaper = New-OpPaper -JobId $shapeParkJob -Over @{ operation = 'demo-ok'; operation_args = $gateArgs; intake_allow_paths = $shapeParkFirst }
Write-OpUtf8 (Join-Path $shapePark ('jobs\inbox\' + $shapeParkJob + '.md')) $shapeParkPaper.Raw
$prev = $ErrorActionPreference
$ErrorActionPreference = 'Continue'
& git -C $shapePark add -- .gitignore ('jobs/inbox/' + $shapeParkJob + '.md')
if ($LASTEXITCODE -ne 0) { throw 'shape-park add failed' }
& git -C $shapePark -c user.email=dispatch-054@example.invalid -c user.name=dispatch-054 commit -m 'fixture'
if ($LASTEXITCODE -ne 0) { throw 'shape-park commit failed' }
$ErrorActionPreference = $prev
Write-OpCatalog $shapePark (@{ version = 1; operations = @($okOp) } | ConvertTo-Json -Depth 8)
Write-OpUtf8 (Join-Path $shapePark ($shapeParkFirst -replace '/', '\')) "first`r`n"
Initialize-JobIntakeStore $shapePark | Out-Null
$null = Save-JobIntakeJobRecord -RepoRoot $shapePark -JobId $shapeParkJob -Rec @{
    job_id = $shapeParkJob
    lifecycle = 'AWAITING_PUBLICATION_DECISION'
    post_approval_report_rel = ''
    post_approval_parked_at = '2026-11-25T01:02:03.0000000+09:00'
    post_approval_ready_fingerprint = ''
    changed_paths = @($shapeParkFirst, $shapeParkSecond)
    operation_status = 'ok'
    executed_at = '2026-11-25T00:00:00.0000000Z'
    reason = ''
}
$shapeParkLoaded = Read-JobIntakeJobRecord -RepoRoot $shapePark -JobId $shapeParkJob
$script:GitHubResidentDispatchLifecycleNotifyDryRun = $true
$shapeParkAfter = Invoke-FixedOperationParkCompletion -RepoRoot $shapePark -JobId $shapeParkJob -Rec $shapeParkLoaded
$shapeParkFp = [string](Get-JobIntakeRecProp $shapeParkAfter 'post_approval_ready_fingerprint')
$shapeParkReadyRel = Get-JobPostApprovalReadyReportRel -JobId $shapeParkJob
$shapeParkReadyFull = Join-Path $shapePark ($shapeParkReadyRel -replace '/', '\')
$shapeParkReadyText = ''
if (Test-Path -LiteralPath $shapeParkReadyFull) { $shapeParkReadyText = [IO.File]::ReadAllText($shapeParkReadyFull) }
$shapeParkJoined = $shapeParkFirst + ' ' + $shapeParkSecond
$shapeParkJoinedFull = Join-Path $shapePark ($shapeParkJoined -replace '/', '\')
$shapeParkOk = (-not [string]::IsNullOrWhiteSpace($shapeParkFp) -and (Test-Path -LiteralPath (Join-Path $shapePark ($shapeParkFirst -replace '/', '\'))) -and -not (Test-Path -LiteralPath $shapeParkJoinedFull) -and $shapeParkReadyText.Contains('  - ' + $shapeParkFirst) -and $shapeParkReadyText.Contains('  - ' + $shapeParkSecond) -and -not $shapeParkReadyText.Contains($shapeParkJoined))
Write-OpResult 'VAL_OP_SHAPE_PARK_TWO' $shapeParkOk ('fp=' + (-not [string]::IsNullOrWhiteSpace($shapeParkFp)) + ' ready=' + (Test-Path -LiteralPath $shapeParkReadyFull) + ' joined=' + $shapeParkReadyText.Contains($shapeParkJoined))

$opMissRoot = New-OpGitRepo 'paper-check'
Write-OpUtf8 (Join-Path $opMissRoot '.gitignore') ".pipeline-local/`r`nscripts/`r`n"
$opMissPath = 'C:\NoSuch\DISPATCH065\missing.igs'
$opMissArgs = '{"note":"C:\\NoSuch\\DISPATCH065\\missing.igs"}'
$opMissJob = 'JOB-OP-FAIL-MISS-001'
$opMissPaper = New-OpPaper -JobId $opMissJob -Over @{ operation = 'demo-fail'; operation_args = $opMissArgs; intake_allow_paths = 'docs/dispatch-045/fail-missing.md' }
Write-OpUtf8 (Join-Path $opMissRoot ('jobs\inbox\' + $opMissJob + '.md')) $opMissPaper.Raw
$prev = $ErrorActionPreference
$ErrorActionPreference = 'Continue'
& git -C $opMissRoot add -- .gitignore ('jobs/inbox/' + $opMissJob + '.md')
if ($LASTEXITCODE -ne 0) { throw 'op-miss add failed' }
& git -C $opMissRoot -c user.email=dispatch-065@example.invalid -c user.name=dispatch-065 commit -m 'fixture'
if ($LASTEXITCODE -ne 0) { throw 'op-miss commit failed' }
$ErrorActionPreference = $prev
$opMissCopy = Start-Process -FilePath robocopy.exe -ArgumentList @($here, (Join-Path $opMissRoot 'scripts'), '/E', '/NFL', '/NDL', '/NJH', '/NJS', '/NC', '/NS') -Wait -PassThru -NoNewWindow
if ($opMissCopy.ExitCode -ge 8) { throw ('robocopy ' + $opMissCopy.ExitCode) }
$opMissCat = @{ name = 'demo-fail'; description = 'Fail operation'; argv = $gateOp.argv; parameters = $gateOp.parameters; timeout_sec = 30; result_fields = $gateOp.result_fields }
Write-OpCatalog $opMissRoot (@{ version = 1; operations = @($opMissCat) } | ConvertTo-Json -Depth 8)
Clear-SingleJobExecutionScope
$script:JobIntakeFixtureInbox = Join-Path $opMissRoot 'jobs\inbox'
$script:JobIntakeMaxJobsPerCycle = 5
$script:JobIntakeNotifyDryRun = $true
$script:GitHubResidentDispatchLifecycleNotifyDryRun = $true
$null = Invoke-JobIntakeCycle -RepoRoot $opMissRoot
$opMissHash = Get-LiveJobInboxSha256 -RepoRoot $opMissRoot -JobId $opMissJob
$opMissState = New-EmptyApprovalState
$opMissState.jobs[$opMissJob] = @{ status = 'APPROVED'; decision = 'approve'; used = $true; notified = $true; job_sha256 = $opMissHash.Sha256.ToLowerInvariant() }
Save-ApprovalState -Path (Get-ApprovalStatePath -Repo $opMissRoot) -State $opMissState
$env:OP045_CASE = 'failed'
Clear-SingleJobExecutionScope
$opMissRun = Invoke-JobPostApprovalContinuationCycle -RepoRoot $opMissRoot
$opMissRec = Read-JobIntakeJobRecord -RepoRoot $opMissRoot -JobId $opMissJob
$opMissRaw = $null
if ($null -ne $opMissRec -and $null -ne $opMissRec.PSObject.Properties['paper_check']) { $opMissRaw = $opMissRec.paper_check }
$opMissItems = New-Object System.Collections.Generic.List[string]
$opMissChecked = -1
if ($null -ne $opMissRaw) {
    if ($null -ne $opMissRaw.PSObject.Properties['checked']) { $opMissChecked = [int]$opMissRaw.checked }
    $opMissValue = $null
    if ($null -ne $opMissRaw.PSObject.Properties['missing']) { $opMissValue = $opMissRaw.missing }
    if ($opMissValue -is [string]) {
        if (-not [string]::IsNullOrWhiteSpace($opMissValue)) { [void]$opMissItems.Add($opMissValue) }
    }
    elseif ($null -ne $opMissValue) {
        foreach ($one in @($opMissValue)) {
            if ($one -is [string]) {
                if (-not [string]::IsNullOrWhiteSpace($one)) { [void]$opMissItems.Add($one) }
            }
            elseif ($null -ne $one) {
                foreach ($inner in @($one)) {
                    if ($inner -is [string] -and -not [string]::IsNullOrWhiteSpace($inner)) { [void]$opMissItems.Add($inner) }
                }
            }
        }
    }
}
$opMissList = [string[]]$opMissItems.ToArray()
$opMissNotice = [string](Get-JobIntakeRecProp $opMissRec 'failure_notice')
$opMissStage = Get-JobIntakeTerminalNotifyStageDetail -Rec $opMissRec -Lifecycle 'FAILED'
$opMissLine = 'declared input not found: ' + $opMissPath
$opMissPass = ([string](Get-JobIntakeRecProp $opMissRec 'lifecycle') -eq 'FAILED' `
        -and [string](Get-JobIntakeRecProp $opMissRec 'reason') -eq 'fixture failed' `
        -and $opMissChecked -ge 1 -and (@($opMissList) -contains $opMissPath) `
        -and $opMissNotice -eq $opMissLine -and [string]$opMissStage.Detail.Contains($opMissLine))
Write-OpResult 'VAL_OP_FAIL_INPUT_MISSING' $opMissPass ('life=' + [string](Get-JobIntakeRecProp $opMissRec 'lifecycle') + ' reason=' + [string](Get-JobIntakeRecProp $opMissRec 'reason') + ' run=' + [string]$opMissRun.Status + '/' + [string]$opMissRun.Reason + ' checked=' + $opMissChecked + ' missing=' + (@($opMissList) -join ',') + ' notice=' + $opMissNotice + ' detail=' + [string]$opMissStage.Detail)

function Get-OpKilledIds($Result) {
    $resObj = $null
    if ($Result -is [System.Collections.IDictionary]) {
        if ($Result.Contains('result')) { $resObj = $Result['result'] }
    }
    elseif ($null -ne $Result -and $null -ne $Result.PSObject.Properties['result']) { $resObj = $Result.result }
    $raw = $null
    if ($resObj -is [System.Collections.IDictionary]) {
        if ($resObj.Contains('killed_process_ids')) { $raw = $resObj['killed_process_ids'] }
    }
    elseif ($null -ne $resObj -and $null -ne $resObj.PSObject.Properties['killed_process_ids']) { $raw = $resObj.killed_process_ids }
    $out = New-Object System.Collections.Generic.List[string]
    foreach ($one in @(ConvertTo-KilledProcessIdList $raw)) { [void]$out.Add([string][int]$one) }
    return [string[]]$out.ToArray()
}
function Test-OpProcessGone([int]$ProcessId) {
    if ($ProcessId -le 0) { return $false }
    $alive = Get-Process -Id $ProcessId -ErrorAction SilentlyContinue
    return ($null -eq $alive -or $alive.HasExited)
}
$treeNoneCat = @{
    version = 1
    operations = @(@{ name = 'tree-none'; description = 'Sleep'; argv = $execArgv; timeout_sec = 10; result_fields = @(); parameters = @(@{ name = 'unused'; type = 'string'; required = $false }) })
}
Write-OpCatalog $execRoot ($treeNoneCat | ConvertTo-Json -Depth 8)
$env:OP045_CASE = 'sleep'
$treeNoneRun = Invoke-OpRequest $execRoot 'tree-none' @{} 60
$treeNoneObj = $null
if ($treeNoneRun -is [System.Collections.IDictionary]) { $treeNoneObj = $treeNoneRun['result'] } else { $treeNoneObj = $treeNoneRun.result }
$treeNoneHasIds = $false
if ($treeNoneObj -is [System.Collections.IDictionary]) { $treeNoneHasIds = $treeNoneObj.Contains('killed_process_ids') }
elseif ($null -ne $treeNoneObj) { $treeNoneHasIds = ($null -ne $treeNoneObj.PSObject.Properties['killed_process_ids']) }
$treeNonePass = ((Get-OpReason $treeNoneRun) -eq 'OP_TIMEOUT' -and -not $treeNoneHasIds)
Write-OpResult 'VAL_OP_TREE_NO_CHILDREN' $treeNonePass ('reason=' + (Get-OpReason $treeNoneRun) + ' ids=' + $treeNoneHasIds)

$treePid = Join-Path (New-OpTempDir 'tree-pid') 'child.pid'
$env:OP066_CHILD_PID = $treePid
$treeCat = @{
    version = 1
    operations = @(@{ name = 'tree-sleep'; description = 'Tree'; argv = $execArgv; timeout_sec = 10; result_fields = @(); parameters = @(@{ name = 'unused'; type = 'string'; required = $false }) })
}
Write-OpCatalog $execRoot ($treeCat | ConvertTo-Json -Depth 8)
$env:OP045_CASE = 'tree-sleep'
$treeBystander = Start-Process -FilePath powershell.exe -ArgumentList @('-NoProfile', '-Command', 'Start-Sleep -Seconds 180') -WindowStyle Hidden -PassThru
$treeRun = Invoke-OpRequest $execRoot 'tree-sleep' @{} 60
$treeChild = 0
if (Test-Path -LiteralPath $treePid) { [void][int]::TryParse(([IO.File]::ReadAllText($treePid)).Trim(), [ref]$treeChild) }
$treeIds = [string[]]@(Get-OpKilledIds $treeRun)
$treePass = ((Get-OpReason $treeRun) -eq 'OP_TIMEOUT' -and $treeChild -gt 0 -and (@($treeIds) -contains ([string]$treeChild)) `
        -and (Test-OpProcessGone $treeChild) -and -not $treeBystander.HasExited -and -not (@($treeIds) -contains ([string]$treeBystander.Id)))
Write-OpResult 'VAL_OP_TREE_TIMEOUT' $treePass ('reason=' + (Get-OpReason $treeRun) + ' child=' + $treeChild + ' ids=' + (@($treeIds) -join ',') + ' bystander=' + (-not $treeBystander.HasExited))
if (-not $treeBystander.HasExited) { Stop-Process -Id $treeBystander.Id -Force -ErrorAction SilentlyContinue }
if ($treeChild -gt 0) {
    $treeLeft = Get-Process -Id $treeChild -ErrorAction SilentlyContinue
    if ($null -ne $treeLeft -and -not $treeLeft.HasExited) { Stop-Process -Id $treeChild -Force -ErrorAction SilentlyContinue }
}

$graceRoot = New-OpGitRepo 'tree-grace'
Write-OpUtf8 (Join-Path $graceRoot '.gitignore') ".pipeline-local/`r`nscripts/`r`n"
$graceJob = 'JOB-OP-TREE-GRACE-001'
$graceAllow = 'docs/dispatch-066/tree-grace.md'
$graceArgs = '{"note":"tree"}'
$gracePaper = New-OpPaper -JobId $graceJob -Over @{ operation = 'tree-grace'; operation_args = $graceArgs; intake_allow_paths = $graceAllow }
Write-OpUtf8 (Join-Path $graceRoot ('jobs\inbox\' + $graceJob + '.md')) $gracePaper.Raw
$prev = $ErrorActionPreference
$ErrorActionPreference = 'Continue'
& git -C $graceRoot add -- .gitignore ('jobs/inbox/' + $graceJob + '.md')
if ($LASTEXITCODE -ne 0) { throw 'tree-grace add failed' }
& git -C $graceRoot -c user.email=dispatch-066@example.invalid -c user.name=dispatch-066 commit -m 'fixture'
if ($LASTEXITCODE -ne 0) { throw 'tree-grace commit failed' }
$ErrorActionPreference = $prev
$graceCopy = Start-Process -FilePath robocopy.exe -ArgumentList @($here, (Join-Path $graceRoot 'scripts'), '/E', '/NFL', '/NDL', '/NJH', '/NJS', '/NC', '/NS') -Wait -PassThru -NoNewWindow
if ($graceCopy.ExitCode -ge 8) { throw ('robocopy ' + $graceCopy.ExitCode) }
$graceOp = @{ name = 'tree-grace'; description = 'Tree grace'; argv = $execArgv; parameters = @(@{ name = 'note'; type = 'string'; required = $true; max_length = 64 }); timeout_sec = 60; result_fields = @(@{ name = 'note'; type = 'string' }) }
Write-OpCatalog $graceRoot (@{ version = 1; operations = @($graceOp) } | ConvertTo-Json -Depth 8)
$gracePid = Join-Path (New-OpTempDir 'tree-grace-pid') 'child.pid'
$env:OP066_CHILD_PID = $gracePid
$env:OP045_CASE = 'tree-grace'
Clear-SingleJobExecutionScope
$script:JobIntakeFixtureInbox = Join-Path $graceRoot 'jobs\inbox'
$script:JobIntakeMaxJobsPerCycle = 5
$script:JobIntakeNotifyDryRun = $true
$script:GitHubResidentDispatchLifecycleNotifyDryRun = $true
$null = Invoke-JobIntakeCycle -RepoRoot $graceRoot
$graceHash = Get-LiveJobInboxSha256 -RepoRoot $graceRoot -JobId $graceJob
$graceState = New-EmptyApprovalState
$graceState.jobs[$graceJob] = @{ status = 'APPROVED'; decision = 'approve'; used = $true; notified = $true; job_sha256 = $graceHash.Sha256.ToLowerInvariant() }
Save-ApprovalState -Path (Get-ApprovalStatePath -Repo $graceRoot) -State $graceState
Clear-SingleJobExecutionScope
$graceSw = [System.Diagnostics.Stopwatch]::StartNew()
$graceRun = Invoke-JobPostApprovalContinuationCycle -RepoRoot $graceRoot
$graceSw.Stop()
$graceRec = Read-JobIntakeJobRecord -RepoRoot $graceRoot -JobId $graceJob
$graceChild = 0
if (Test-Path -LiteralPath $gracePid) { [void][int]::TryParse(([IO.File]::ReadAllText($gracePid)).Trim(), [ref]$graceChild) }
$graceRaw = $null
if ($null -ne $graceRec -and $null -ne $graceRec.PSObject.Properties['killed_process_ids']) { $graceRaw = $graceRec.killed_process_ids }
$graceIds = New-Object System.Collections.Generic.List[string]
foreach ($one in @(ConvertTo-KilledProcessIdList $graceRaw)) { [void]$graceIds.Add([string][int]$one) }
$graceReport = ''
$graceReportFull = Join-Path $graceRoot ($graceAllow -replace '/', '\')
if (Test-Path -LiteralPath $graceReportFull) { $graceReport = [IO.File]::ReadAllText($graceReportFull) }
$gracePass = ([string](Get-JobIntakeRecProp $graceRec 'lifecycle') -eq 'AWAITING_PUBLICATION_DECISION' `
        -and [string](Get-JobIntakeRecProp $graceRec 'process_killed_after_result') -eq 'True' `
        -and $graceChild -gt 0 -and (@($graceIds) -contains ([string]$graceChild)) `
        -and $graceReport.Contains('process_killed_after_result=true') `
        -and $graceReport.Contains('killed_process_ids: ') -and $graceReport.Contains([string]$graceChild) `
        -and (Test-OpProcessGone $graceChild) -and $graceSw.Elapsed.TotalSeconds -ge 90 -and $graceSw.Elapsed.TotalSeconds -lt 180)
Write-OpResult 'VAL_OP_TREE_GRACE_KILL' $gracePass ('life=' + [string](Get-JobIntakeRecProp $graceRec 'lifecycle') + ' run=' + [string]$graceRun.Status + '/' + [string]$graceRun.Reason + ' child=' + $graceChild + ' ids=' + (@($graceIds) -join ',') + (' seconds={0:N1}' -f $graceSw.Elapsed.TotalSeconds))
if ($graceChild -gt 0) {
    $graceLeft = Get-Process -Id $graceChild -ErrorAction SilentlyContinue
    if ($null -ne $graceLeft -and -not $graceLeft.HasExited) { Stop-Process -Id $graceChild -Force -ErrorAction SilentlyContinue }
}
Remove-Item Env:OP066_CHILD_PID -ErrorAction SilentlyContinue

Write-Host ('VAL_OP_SUMMARY pass=' + $script:OpPasses + ' fail=' + $script:OpFails)
if ($script:OpFails -gt 0) { exit 1 }
exit 0