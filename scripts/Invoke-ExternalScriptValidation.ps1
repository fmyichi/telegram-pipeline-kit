<#
.SYNOPSIS
  DISPATCH-060 external script job validation. Local only. No Telegram send.
.DESCRIPTION
  The runner registered as script.runner is a fixture interpreter compiled into the temp
  directory. It reads the script as a list of steps (append, sleep, exit, result, say), so
  every case runs as one process with no execution-policy dependency.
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

$script:XsFails = 0
$script:XsPasses = 0
$script:XsRunnerName = 'xs060-hython'

function Write-XsResult([string]$Name, [bool]$Ok, [string]$Detail) {
    if ($Ok) { $script:XsPasses++; Write-Host ($Name + '=PASS ' + $Detail) }
    else { $script:XsFails++; Write-Host ($Name + '=FAIL ' + $Detail) }
}
function New-XsTemp([string]$Name) {
    $p = Join-Path $env:TEMP ('xs060-' + $Name + '-' + [guid]::NewGuid().ToString('n'))
    New-Item -ItemType Directory -Force -Path $p | Out-Null
    return $p
}
function Write-XsUtf8([string]$Path, [string]$Text) {
    $dir = Split-Path -Parent $Path
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
    $utf8 = New-Object System.Text.UTF8Encoding $false
    [System.IO.File]::WriteAllText($Path, $Text, $utf8)
}
function Read-XsText([string]$Path) {
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return '' }
    return [System.IO.File]::ReadAllText($Path)
}

$runnerSource = @'
using System;
using System.IO;
using System.Text;
using System.Threading;
public static class Xs060Hython {
    public static int Main(string[] args) {
        if (args.Length != 3) { Console.Error.WriteLine("argc=" + args.Length); return 64; }
        string argsText = File.ReadAllText(args[1]).Trim();
        UTF8Encoding enc = new UTF8Encoding(false);
        foreach (string raw in File.ReadAllLines(args[0])) {
            string line = raw.Trim();
            if (line.Length == 0 || line.StartsWith("#")) { continue; }
            int sp = line.IndexOf(' ');
            string op = sp < 0 ? line : line.Substring(0, sp);
            string rest = sp < 0 ? "" : line.Substring(sp + 1);
            if (op == "append") {
                int s2 = rest.IndexOf(' ');
                string full = Path.GetFullPath(rest.Substring(0, s2));
                Directory.CreateDirectory(Path.GetDirectoryName(full));
                File.AppendAllText(full, rest.Substring(s2 + 1) + "\r\n", enc);
            }
            else if (op == "sleep") { Thread.Sleep(int.Parse(rest)); }
            else if (op == "exit") { return int.Parse(rest); }
            else if (op == "result") { File.WriteAllText(args[2], rest.Replace("{args}", argsText), enc); }
            else if (op == "say") { Console.WriteLine(rest); }
            else if (op == "spawn") {
                int cut = rest.IndexOf(' ');
                int ms = int.Parse(cut < 0 ? rest : rest.Substring(0, cut));
                string pidFile = cut < 0 ? "" : rest.Substring(cut + 1).Trim();
                var psi = new System.Diagnostics.ProcessStartInfo();
                psi.FileName = "powershell.exe";
                psi.Arguments = "-NoProfile -Command \"Start-Sleep -Milliseconds " + ms + "\"";
                psi.UseShellExecute = false;
                psi.CreateNoWindow = true;
                var child = System.Diagnostics.Process.Start(psi);
                if (pidFile.Length > 0) { File.WriteAllText(pidFile, child.Id.ToString(), enc); }
                Console.WriteLine("spawned " + child.Id);
            }
        }
        return 0;
    }
}
'@
$binDir = New-XsTemp 'bin'
$script:XsRunner = Join-Path $binDir ($script:XsRunnerName + '.exe')
Add-Type -TypeDefinition $runnerSource -Language CSharp -OutputAssembly $script:XsRunner -OutputType ConsoleApplication

function Write-XsCatalog([string]$Repo, [object[]]$Operations) {
    $obj = [ordered]@{ version = '1'; operations = @($Operations) }
    Write-XsUtf8 (Join-Path $Repo '.pipeline-local\operations\catalog.json') (($obj | ConvertTo-Json -Depth 8) + "`r`n")
}
function New-XsRunnerEntry([string]$Exe) {
    return [ordered]@{ name = 'script.runner'; description = 'fixture hython'; argv = @($Exe) }
}
function New-XsFixedEntry {
    return [ordered]@{
        name = 'iges.intake'; description = 'fixture fixed operation'; timeout_sec = 30
        argv = @('C:\Windows\System32\cmd.exe', '{args_file}', '{result_file}')
        parameters = @([ordered]@{ name = 'part'; type = 'string'; required = $true })
        result_fields = @([ordered]@{ name = 'faces'; type = 'int' })
    }
}
function Write-XsRegistration([string]$Repo, [string]$Root, [string[]]$Protected) {
    $obj = [ordered]@{ root = $Root; protected_files = @($Protected) }
    Write-XsUtf8 (Join-Path $Repo '.pipeline-local\external-workspace.json') (($obj | ConvertTo-Json -Depth 4) + "`r`n")
}
function New-XsRoot([string]$ScriptName, [string]$ScriptText) {
    $root = New-XsTemp 'root'
    $ship = Join-Path $root 'output\reports\SHIP.md'
    $keep = Join-Path $root 'protected\keep.txt'
    $scriptFull = Join-Path $root ('tools\' + $ScriptName)
    Write-XsUtf8 $ship "before`r`n"
    Write-XsUtf8 (Join-Path $root 'output\diagnostics\old.txt') "old`r`n"
    Write-XsUtf8 $keep "keep`r`n"
    Write-XsUtf8 $scriptFull $ScriptText
    return [pscustomobject]@{ Root = $root; Ship = $ship; Keep = $keep; Script = $scriptFull }
}
function New-XsPaper {
    param([string]$JobId, [string]$Allow, [string]$ScriptRel, [string]$Sha, [string]$ArgsJson = '{"label":"alpha","count":3}',
        [string]$Timeout = '30', [string]$External = 'output/reports/SHIP.md, output/diagnostics', [string[]]$Extra = @())
    $lines = New-Object System.Collections.Generic.List[string]
    foreach ($l in @('---', ('job_id: ' + $JobId), 'created_at: 2026-12-04T00:00:00Z', 'created_by: dispatch-060',
            'target_agent: gamma', 'type: external_script_poc', ('intake_allow_paths: ' + $Allow),
            ('external_allow_paths: ' + $External), ('script_rel_path: ' + $ScriptRel), ('script_sha256: ' + $Sha),
            ('script_args: ' + $ArgsJson), ('script_timeout_sec: ' + $Timeout))) { [void]$lines.Add($l) }
    foreach ($l in @($Extra)) { [void]$lines.Add($l) }
    [void]$lines.Add('---')
    [void]$lines.Add('body')
    return (($lines.ToArray() -join "`r`n") + "`r`n")
}
function New-XsGit([string]$Name, [string]$JobId, [string]$Paper) {
    $root = New-XsTemp $Name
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
    Write-XsUtf8 (Join-Path $work '.gitignore') ".pipeline-local/`r`nscripts/`r`n"
    Write-XsUtf8 (Join-Path $work ('jobs\inbox\' + $JobId + '.md')) $Paper
    & git -C $work add -- .gitignore ('jobs/inbox/' + $JobId + '.md') 2>&1 | Out-Null
    if ($LASTEXITCODE -ne 0) { $ErrorActionPreference = $prev; throw 'add failed' }
    & git -C $work -c user.email=dispatch-060@example.invalid -c user.name=dispatch-060 commit -m 'fixture' 2>&1 | Out-Null
    if ($LASTEXITCODE -ne 0) { $ErrorActionPreference = $prev; throw 'commit failed' }
    & git -C $work push -u origin main 2>&1 | Out-Null
    if ($LASTEXITCODE -ne 0) { $ErrorActionPreference = $prev; throw 'push failed' }
    $head = ([string](& git -C $work rev-parse HEAD)).Trim().ToLowerInvariant()
    $ErrorActionPreference = $prev
    if ($LASTEXITCODE -ne 0) { throw 'rev-parse failed' }
    return [pscustomobject]@{ Work = (Get-FinalizerNormalizedPath (Resolve-Path -LiteralPath $work).Path); Head = $head }
}
function Save-XsApproval([string]$Work, [string]$JobId, [string]$Sha) {
    $state = New-EmptyApprovalState
    $state.jobs[$JobId] = @{ status = 'APPROVED'; decision = 'approve'; used = $true; notified = $true; job_sha256 = $Sha.ToLowerInvariant() }
    $null = Save-ApprovalState -Path (Get-ApprovalStatePath -Repo $Work) -State $state
}
function Invoke-XsJob {
    param([string]$Name, [string]$JobId, [string]$Script, [string]$Timeout = '30', [string]$ArgsJson = '{"label":"alpha","count":3}', [string[]]$Extra = @(), [switch]$DeferExecution)
    $allow = 'docs/dispatch-060/' + $Name + '.md'
    $scriptRel = 'tools/' + $Name + '.py'
    $layout = New-XsRoot -ScriptName ($Name + '.py') -ScriptText $Script
    $sha = Get-ExternalWorkspaceFileSha256 $layout.Script
    $paper = New-XsPaper -JobId $JobId -Allow $allow -ScriptRel $scriptRel -Sha $sha -Timeout $Timeout -ArgsJson $ArgsJson -Extra $Extra
    $git = New-XsGit -Name $Name -JobId $JobId -Paper $paper
    Write-XsRegistration $git.Work $layout.Root @($layout.Keep)
    Write-XsCatalog $git.Work @((New-XsFixedEntry), (New-XsRunnerEntry $script:XsRunner))
    $copy = Start-Process -FilePath robocopy.exe -ArgumentList @($here, (Join-Path $git.Work 'scripts'), '/E', '/NFL', '/NDL', '/NJH', '/NJS', '/NC', '/NS') -Wait -PassThru -NoNewWindow
    if ($copy.ExitCode -ge 8) { throw ('robocopy ' + $copy.ExitCode) }
    # The typed-executor child loads the copied scripts in a new process. Give that
    # copy the same empty fixture home the in-process cases pass as -SwitchHome.
    $copiedCommon = Join-Path $git.Work 'scripts\ExternalWorkspaceCommon.ps1'
    $homeLiteral = ([string]$script:XsLegacySwitchHome).Replace("'", "''")
    $childHome = @(
        '',
        '$script:XsCopiedReadRegistration = ${function:Read-ExternalWorkspaceRegistration}',
        'function Read-ExternalWorkspaceRegistration {',
        '    param(',
        '        [Parameter(Mandatory = $true)][string]$RepoRoot,',
        '        [switch]$AllowMissingProtected,',
        '        [hashtable]$Map = $null,',
        '        [string]$PaperText = '''',',
        '        [string]$SwitchHome = ''''',
        '    )',
        ('    if ([string]::IsNullOrWhiteSpace($SwitchHome)) { $SwitchHome = ''' + $homeLiteral + ''' }'),
        '    return (& $script:XsCopiedReadRegistration -RepoRoot $RepoRoot -AllowMissingProtected:$AllowMissingProtected -Map $Map -PaperText $PaperText -SwitchHome $SwitchHome)',
        '}',
        ''
    ) -join "`r`n"
    $utf8Copy = New-Object System.Text.UTF8Encoding $false
    [System.IO.File]::AppendAllText($copiedCommon, $childHome, $utf8Copy)
    $script:JobIntakeFixtureInbox = Join-Path $git.Work 'jobs\inbox'
    $script:JobIntakeMaxJobsPerCycle = 5
    $script:JobIntakeNotifyDryRun = $true
    $script:GitHubResidentDispatchLifecycleNotifyDryRun = $true
    Clear-SingleJobExecutionScope
    $null = Invoke-JobIntakeCycle -RepoRoot $git.Work
    $intakeRec = Read-JobIntakeJobRecord -RepoRoot $git.Work -JobId $JobId
    $hash = Get-LiveJobInboxSha256 -RepoRoot $git.Work -JobId $JobId
    Save-XsApproval $git.Work $JobId $hash.Sha256
    $fx = [pscustomobject]@{
        Work = $git.Work; Head = $git.Head; Layout = $layout; Allow = $allow; ScriptRel = $scriptRel; Sha = $sha
        Hash = [string]$hash.Sha256; JobId = $JobId; IntakeLife = [string](Get-JobIntakeRecProp $intakeRec 'lifecycle')
        Run = $null; Rec = $null; Seconds = 0.0
    }
    if (-not $DeferExecution) { Invoke-XsContinue $fx }
    return $fx
}
function Invoke-XsContinue($Fx) {
    Clear-SingleJobExecutionScope
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $Fx.Run = Invoke-JobPostApprovalContinuationCycle -RepoRoot $Fx.Work
    $sw.Stop()
    Clear-SingleJobExecutionScope
    $Fx.Seconds = $sw.Elapsed.TotalSeconds
    $Fx.Rec = Read-JobIntakeJobRecord -RepoRoot $Fx.Work -JobId $Fx.JobId
}
function Get-XsRecList($Rec, [string]$Name) {
    $raw = $null
    if ($null -ne $Rec -and $null -ne $Rec.PSObject.Properties[$Name]) { $raw = $Rec.$Name }
    return (Get-ExternalWorkspaceValueList $raw)
}
function Get-XsNoDeliverable($Fx) {
    $ready = Join-Path $Fx.Work ((Get-JobPostApprovalReadyReportRel -JobId $Fx.JobId) -replace '/', '\')
    $report = Join-Path $Fx.Work ($Fx.Allow -replace '/', '\')
    return (-not (Test-Path -LiteralPath $ready) -and -not (Test-Path -LiteralPath $report))
}
function Get-XsPaperCheck($Rec) {
    $none = [pscustomobject]@{ Checked = -1; Missing = [string[]]@() }
    if ($null -eq $Rec -or $null -eq $Rec.PSObject.Properties['paper_check'] -or $null -eq $Rec.paper_check) { return $none }
    $pc = $Rec.paper_check
    $raw = $null
    if ($null -ne $pc.PSObject.Properties['missing']) { $raw = $pc.missing }
    $items = New-Object System.Collections.Generic.List[string]
    if ($raw -is [string]) {
        if (-not [string]::IsNullOrWhiteSpace($raw)) { [void]$items.Add($raw) }
    }
    elseif ($null -ne $raw) {
        foreach ($one in @($raw)) {
            if ($one -is [string]) {
                if (-not [string]::IsNullOrWhiteSpace($one)) { [void]$items.Add($one) }
            }
            elseif ($null -ne $one) {
                foreach ($inner in @($one)) {
                    if ($inner -is [string] -and -not [string]::IsNullOrWhiteSpace($inner)) { [void]$items.Add($inner) }
                }
            }
        }
    }
    $checked = -1
    if ($null -ne $pc.PSObject.Properties['checked']) { $checked = [int]$pc.checked }
    return [pscustomobject]@{ Checked = $checked; Missing = [string[]]$items.ToArray() }
}
function Get-XsResultLine([string]$External, [string]$Extra = '') {
    return ('result {"status":"SUCCEEDED","outcome_kind":"completed_edit","summary":"toy script ok","changed_paths":[],"external_changed_paths":[' + $External + '],"evidence_refs":["output/diagnostics/note.txt"],"fields":{args}' + $Extra + '}')
}

# Reserved catalog entry: existing entries validate as before; script.runner is not a fixed operation.
$catRepo = New-XsTemp 'catalog'
Write-XsCatalog $catRepo @((New-XsFixedEntry), (New-XsRunnerEntry $script:XsRunner))
$catBoth = Read-FixedOperationCatalog -RepoRoot $catRepo
$catRunner = Get-FixedOperationScriptRunner -RepoRoot $catRepo
$fixedMap = @{ intake_preferred_adapter = 'fixture_v1'; operation = 'script.runner'; operation_args = '{}'; intake_allow_paths = 'docs/dispatch-060/fixed.md' }
$fixedAsRunner = Test-FixedOperationIntake -Map $fixedMap -RepoRoot $catRepo
$badShapes = @(
    [ordered]@{ name = 'script.runner'; description = 'two'; argv = @($script:XsRunner, '{args_file}') },
    [ordered]@{ name = 'script.runner'; description = 'placeholder'; argv = @('{args_file}') },
    [ordered]@{ name = 'script.runner'; description = 'relative'; argv = @('hython.exe') },
    [ordered]@{ name = 'script.runner'; description = 'params'; argv = @($script:XsRunner); parameters = @([ordered]@{ name = 'x'; type = 'int' }) },
    [ordered]@{ name = 'script.runner'; description = ''; argv = @($script:XsRunner) }
)
$badReasons = New-Object System.Collections.Generic.List[string]
foreach ($shape in $badShapes) {
    Write-XsCatalog $catRepo @((New-XsFixedEntry), $shape)
    [void]$badReasons.Add([string](Read-FixedOperationCatalog -RepoRoot $catRepo).Reason)
}
Write-XsCatalog $catRepo @((New-XsFixedEntry), (New-XsRunnerEntry $script:XsRunner), (New-XsRunnerEntry $script:XsRunner))
[void]$badReasons.Add([string](Read-FixedOperationCatalog -RepoRoot $catRepo).Reason)
Write-XsCatalog $catRepo @((New-XsFixedEntry))
$catFixedOnly = Read-FixedOperationCatalog -RepoRoot $catRepo
$runnerAbsent = Get-FixedOperationScriptRunner -RepoRoot $catRepo
$badAll = (@($badReasons | Where-Object { $_ -ne 'OP_CATALOG_INVALID' }).Count -eq 0)
$catPass = ([bool]$catBoth.Ok -and @($catBoth.Entries.Keys).Count -eq 1 -and $catBoth.Entries.ContainsKey('iges.intake') `
        -and [bool]$catRunner.Ok -and $catRunner.Executable -eq $script:XsRunner `
        -and -not [bool]$fixedAsRunner.Ok -and [string]$fixedAsRunner.Reason -eq 'OP_NOT_REGISTERED' `
        -and $badAll -and [bool]$catFixedOnly.Ok -and $null -eq $catFixedOnly.ScriptRunner `
        -and -not [bool]$runnerAbsent.Ok -and [string]$runnerAbsent.Reason -eq 'SCRIPT_RUNNER_NOT_REGISTERED')
Write-XsResult 'VAL_SCRIPT_CATALOG_RESERVED' $catPass ('entries=' + (@($catBoth.Entries.Keys) -join ',') + ' fixed_as_runner=' + [string]$fixedAsRunner.Reason + ' bad=' + ($badReasons -join ',') + ' absent=' + [string]$runnerAbsent.Reason)

# Pre-077 cases keep the expectations they had when the Switch home had no
# workspaces.json: an absent file selects the legacy registration. This empty
# fixture is that home. Intake, notify, and publication call registration
# without a home, so an empty argument resolves to the same fixture.
$script:XsLegacySwitchHome = New-XsTemp 'legacy-switch'
$script:XsReadRegistrationOriginal = ${function:Read-ExternalWorkspaceRegistration}
function Read-ExternalWorkspaceRegistration {
    param(
        [Parameter(Mandatory = $true)][string]$RepoRoot,
        [switch]$AllowMissingProtected,
        [hashtable]$Map = $null,
        [string]$PaperText = '',
        [string]$SwitchHome = ''
    )
    if ([string]::IsNullOrWhiteSpace($SwitchHome)) { $SwitchHome = $script:XsLegacySwitchHome }
    return (& $script:XsReadRegistrationOriginal -RepoRoot $RepoRoot -AllowMissingProtected:$AllowMissingProtected -Map $Map -PaperText $PaperText -SwitchHome $SwitchHome)
}

# Intake refusals that do not need a run.
$inRepo = New-XsTemp 'intake'
$inRoot = New-XsRoot -ScriptName 'in.py' -ScriptText "say in`r`n"
Write-XsRegistration $inRepo $inRoot.Root @($inRoot.Keep)
Write-XsCatalog $inRepo @((New-XsFixedEntry), (New-XsRunnerEntry $script:XsRunner))
$inSha = Get-ExternalWorkspaceFileSha256 $inRoot.Script
function Test-XsIntake([string]$JobId, [string]$Paper, [string]$Repo) {
    $map = (Get-JobIntakeFrontMatterMap $Paper).Map
    $el = Test-JobIntakeEligibility -JobId $JobId -RelPath ('jobs/inbox/' + $JobId + '.md') -Map $map -RawContent $Paper -RepoRoot $Repo
    return [string]$el.Reason
}
$escRel = Test-XsIntake 'JOB-XS-ESC-001' (New-XsPaper -JobId 'JOB-XS-ESC-001' -Allow 'docs/dispatch-060/esc.md' -ScriptRel '../outside.py' -Sha $inSha) $inRepo
$escAbs = Test-XsIntake 'JOB-XS-ESC-002' (New-XsPaper -JobId 'JOB-XS-ESC-002' -Allow 'docs/dispatch-060/esc2.md' -ScriptRel 'C:/Windows/outside.py' -Sha $inSha) $inRepo
$escMid = Test-XsIntake 'JOB-XS-ESC-003' (New-XsPaper -JobId 'JOB-XS-ESC-003' -Allow 'docs/dispatch-060/esc3.md' -ScriptRel 'tools/../../outside.py' -Sha $inSha) $inRepo
$escPaper = New-XsPaper -JobId 'JOB-XS-ESC-004' -Allow 'docs/dispatch-060/esc4.md' -ScriptRel '../outside.py' -Sha $inSha
$script:GitHubResidentDispatchExecGateNotifyDryRun = $true
$escNotify = Invoke-GitHubResidentDispatchExecutionGateNotify -RepoRoot $inRepo -JobId 'JOB-XS-ESC-004' -ContentSha256 ('c' * 64) -PaperText $escPaper
$escHold = Test-ExternalWorkspaceGateHold -RepoRoot $inRepo -PaperText $escPaper
$escPass = ($escRel -eq 'SCRIPT_PATH_ESCAPE' -and $escAbs -eq 'SCRIPT_PATH_ABSOLUTE' -and $escMid -eq 'SCRIPT_PATH_ESCAPE' `
        -and [string]$escNotify.Reason -eq 'SCRIPT_PATH_ESCAPE' -and [string]$escNotify.Output -notmatch 'APPROVAL_NOTIFY' `
        -and [bool]$escHold.Applies -and -not [bool]$escHold.Ok)
Write-XsResult 'VAL_SCRIPT_ESCAPE_REFUSED' $escPass ('rel=' + $escRel + ' abs=' + $escAbs + ' mid=' + $escMid + ' notify=' + [string]$escNotify.Reason + ' hold=' + [string]$escHold.Reason)

$fieldCases = [ordered]@{
    executable = @((New-XsPaper -JobId 'JOB-XS-F-001' -Allow 'docs/dispatch-060/f1.md' -ScriptRel 'tools/in.py' -Sha $inSha -Extra @('executable: C:/x/hython.exe')), 'FORBIDDEN_FIELD')
    adapter    = @((New-XsPaper -JobId 'JOB-XS-F-002' -Allow 'docs/dispatch-060/f2.md' -ScriptRel 'tools/in.py' -Sha $inSha -Extra @('intake_preferred_adapter: fixture_v1')), 'SCRIPT_FIELD_FORBIDDEN')
    interp     = @((New-XsPaper -JobId 'JOB-XS-F-003' -Allow 'docs/dispatch-060/f3.md' -ScriptRel 'tools/in.py' -Sha $inSha -Extra @('cmd: hython')), 'SCRIPT_FIELD_FORBIDDEN')
    sha        = @((New-XsPaper -JobId 'JOB-XS-F-004' -Allow 'docs/dispatch-060/f4.md' -ScriptRel 'tools/in.py' -Sha 'abc123'), 'SCRIPT_SHA256_INVALID')
    timeout    = @((New-XsPaper -JobId 'JOB-XS-F-005' -Allow 'docs/dispatch-060/f5.md' -ScriptRel 'tools/in.py' -Sha $inSha -Timeout '5'), 'SCRIPT_TIMEOUT_INVALID')
    argkey     = @((New-XsPaper -JobId 'JOB-XS-F-006' -Allow 'docs/dispatch-060/f6.md' -ScriptRel 'tools/in.py' -Sha $inSha -ArgsJson '{"script_path":"x.py"}'), 'OP_ARGS_FORBIDDEN_KEY')
    nested     = @((New-XsPaper -JobId 'JOB-XS-F-007' -Allow 'docs/dispatch-060/f7.md' -ScriptRel 'tools/in.py' -Sha $inSha -ArgsJson '{"a":{"b":1}}'), 'OP_WRONG_TYPE')
    array      = @((New-XsPaper -JobId 'JOB-XS-F-008' -Allow 'docs/dispatch-060/f8.md' -ScriptRel 'tools/in.py' -Sha $inSha -ArgsJson '[1,2]'), 'OP_ARGS_NOT_OBJECT')
    noroot     = @((New-XsPaper -JobId 'JOB-XS-F-009' -Allow 'docs/dispatch-060/f9.md' -ScriptRel 'tools/in.py' -Sha $inSha), 'EXTERNAL_WORKSPACE_NOT_REGISTERED')
    valid      = @((New-XsPaper -JobId 'JOB-XS-F-010' -Allow 'docs/dispatch-060/f10.md' -ScriptRel 'tools/in.py' -Sha $inSha), '')
    pubauto    = @((New-XsPaper -JobId 'JOB-XS-F-011' -Allow 'docs/dispatch-060/f11.md' -ScriptRel 'tools/in.py' -Sha $inSha -Extra @('publication: auto')), '')
    pubbad     = @((New-XsPaper -JobId 'JOB-XS-F-012' -Allow 'docs/dispatch-060/f12.md' -ScriptRel 'tools/in.py' -Sha $inSha -Extra @('publication: manual')), 'PUBLICATION_VALUE_INVALID')
    modelbad   = @((New-XsPaper -JobId 'JOB-XS-F-013' -Allow 'docs/dispatch-060/f13.md' -ScriptRel 'tools/in.py' -Sha $inSha -Extra @('intake_model: gpt-5')), 'MODEL_NOT_ALLOWED')
}
$fieldMiss = New-Object System.Collections.Generic.List[string]
$fieldGot = New-Object System.Collections.Generic.List[string]
$idx = 0
foreach ($key in @($fieldCases.Keys)) {
    $idx++
    $jid = ('JOB-XS-F-{0:000}' -f $idx)
    $repoForCase = $(if ($key -eq 'noroot') { New-XsTemp 'noroot' } else { $inRepo })
    $got = Test-XsIntake $jid ([string]$fieldCases[$key][0]) $repoForCase
    [void]$fieldGot.Add($key + '=' + $got)
    if ($got -ne [string]$fieldCases[$key][1]) { [void]$fieldMiss.Add($key) }
}
Write-XsResult 'VAL_SCRIPT_INTAKE_FIELDS' ($fieldMiss.Count -eq 0) (($fieldGot -join ' ') + ' miss=' + ($fieldMiss -join ','))

$sumPaper = New-XsPaper -JobId 'JOB-XS-SUM-001' -Allow 'docs/dispatch-060/sum.md' -ScriptRel 'tools/in.py' -Sha $inSha -Timeout '45'
Write-XsUtf8 (Join-Path $inRepo 'jobs\inbox\JOB-XS-SUM-001.md') $sumPaper
$sumHash = Get-LiveJobInboxSha256 -RepoRoot $inRepo -JobId 'JOB-XS-SUM-001'
$sumBuilt = Build-ExternalScriptApprovalSummary -RepoRoot $inRepo -PaperText $sumPaper -JobId 'JOB-XS-SUM-001' -SwitchHome $script:XsLegacySwitchHome
$sumNotify = Invoke-GitHubResidentDispatchExecutionGateNotify -RepoRoot $inRepo -JobId 'JOB-XS-SUM-001' -ContentSha256 $sumHash.Sha256 -PaperText $sumPaper
$sumFull = [string]$sumBuilt.Summary
$sumText = [string]$sumNotify.Output
$sumPass = ([bool]$sumBuilt.Ok -and $sumFull.Contains('Workspace: ') -and $sumFull.Contains('Key: ') `
        -and -not $sumFull.Contains('script: tools/in.py') -and -not $sumFull.Contains('timeout: 45s') `
        -and $sumText -match 'APPROVAL_NOTIFY=DRY_RUN' -and $sumText.Contains('Key: '))
Write-XsResult 'VAL_SCRIPT_GATE_SUMMARY' $sumPass ('built=' + [bool]$sumBuilt.Ok + ' reason=' + [string]$sumNotify.Reason)

$okScript = @(
    'append output/reports/SHIP.md shipped',
    'append output/diagnostics/note.txt noted',
    'say hello-from-xs060',
    (Get-XsResultLine '"output/reports/SHIP.md","output/diagnostics/note.txt"')
) -join "`r`n"
$ok = Invoke-XsJob -Name 'ok' -JobId 'JOB-XS-OK-001' -Script ($okScript + "`r`n")
$okLife = [string](Get-JobIntakeRecProp $ok.Rec 'lifecycle')
$okReason = [string](Get-JobIntakeRecProp $ok.Rec 'reason')
$okReport = Read-XsText (Join-Path $ok.Work ($ok.Allow -replace '/', '\'))
$okExternal = Get-XsRecList $ok.Rec 'external_changed_paths'
$okLog = Read-XsText (Join-Path (Get-ExternalScriptWorkDir -RepoRoot $ok.Work -JobId 'JOB-XS-OK-001') 'run.log')
$okArgs = Read-XsText (Join-Path (Get-ExternalScriptWorkDir -RepoRoot $ok.Work -JobId 'JOB-XS-OK-001') 'args.json')
$okReportOk = ($okReport.Contains('# External script report') -and $okReport.Contains('summary: toy script ok') `
        -and $okReport.Contains('script_rel_path: ' + $ok.ScriptRel) -and $okReport.Contains('script_sha256: ' + $ok.Sha) `
        -and $okReport.Contains('exit_code: 0') -and $okReport -match '(?m)^duration_ms: [0-9]+$' -and $okReport -match '(?m)^executed_at: \S+' `
        -and $okReport.Contains('field.label: alpha') -and $okReport.Contains('field.count: 3') `
        -and $okReport.Contains('external: output/reports/SHIP.md') -and $okReport.Contains('external: output/diagnostics/note.txt') `
        -and $okReport.Contains('protected_verification: UNCHANGED'))
$okDec = $null
$okDecPath = Get-PublicationDecisionPath -RepoRoot $ok.Work -JobId 'JOB-XS-OK-001'
if (Test-Path -LiteralPath $okDecPath) {
    try { $okDec = Get-Content -LiteralPath $okDecPath -Raw -Encoding UTF8 | ConvertFrom-Json } catch { $okDec = $null }
}
$okSource = ''
if ($null -ne $okDec -and $null -ne $okDec.PSObject.Properties['decision_source']) { $okSource = [string]$okDec.decision_source }
$okPark = ($ok.IntakeLife -eq 'EXTERNAL_SCRIPT_PENDING' -and $okLife -eq 'AWAITING_PUBLICATION_DECISION' -and $okReportOk `
        -and $okSource -eq 'auto' `
        -and (Test-ExternalWorkspacePathSetsEqual -Left $okExternal -Right @('output/reports/SHIP.md', 'output/diagnostics/note.txt')) `
        -and [string](Get-JobIntakeRecProp $ok.Rec 'script_exit_code') -eq '0' -and [string](Get-JobIntakeRecProp $ok.Rec 'script_sha256') -eq $ok.Sha `
        -and $okLog.Contains('hello-from-xs060') -and $okArgs -eq '{"label":"alpha","count":3}' `
        -and (Read-XsText $ok.Layout.Ship) -eq "before`r`nshipped`r`n" -and (Read-XsText $ok.Layout.Keep) -eq "keep`r`n")
$okFp = [string](Get-JobIntakeRecProp $ok.Rec 'post_approval_ready_fingerprint')
$okReady = Get-JobPostApprovalReadyReportRel -JobId 'JOB-XS-OK-001'
$okPub = [pscustomobject]@{ Status = 'SKIPPED'; Reason = 'NO_FINGERPRINT' }
if (-not [string]::IsNullOrWhiteSpace($okFp)) {
    $script:JobPostApprovalCanonicalTipOverride = $ok.Head
    $prevTel = $env:FINALIZER_TEST_TELEGRAM_FAIL
    $env:FINALIZER_TEST_TELEGRAM_FAIL = '1'
    $null = Write-PublicationDecisionRecord -RepoRoot $ok.Work -JobId 'JOB-XS-OK-001' -ReadyFingerprint $okFp -JobSha256 $ok.Hash -ReportRel $okReady
    Clear-SingleJobExecutionScope
    $okPub = Invoke-JobPostApprovalContinuationCycle -RepoRoot $ok.Work
    $env:FINALIZER_TEST_TELEGRAM_FAIL = $prevTel
    $script:JobPostApprovalCanonicalTipOverride = ''
}
$okRec2 = Read-JobIntakeJobRecord -RepoRoot $ok.Work -JobId 'JOB-XS-OK-001'
$okLife2 = [string](Get-JobIntakeRecProp $okRec2 'lifecycle')
$okCommit = [string](Get-JobIntakeRecProp $okRec2 'post_approval_commit')
$prevGit = $ErrorActionPreference
$ErrorActionPreference = 'Continue'
$okNamesText = & git -C $ok.Work show --name-only --pretty=format: $okCommit 2>&1
$ErrorActionPreference = $prevGit
$okNames = @($okNamesText | ForEach-Object { ([string]$_).Trim() } | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
$okCommitOk = (Test-ExternalWorkspacePathSetsEqual -Left $okNames -Right @($ok.Allow, $okReady))
$okPass = ($okPark -and $okLife2 -eq 'VERIFIED' -and $okCommitOk -and [string]$okPub.Status -eq 'VERIFIED')
Write-XsResult 'VAL_SCRIPT_OK' $okPass ('intake=' + $ok.IntakeLife + ' park=' + $okLife + '/' + $okReason + ' report=' + $okReportOk + ' run=' + [string]$ok.Run.Status + '/' + [string]$ok.Run.Reason + ' life=' + $okLife2 + ' pub=' + [string]$okPub.Status + '/' + [string]$okPub.Reason + ' names=' + ($okNames -join ','))

$autoScript = @(
    'append output/reports/SHIP.md shipped',
    'append output/diagnostics/note.txt noted',
    'say hello-from-xs062',
    (Get-XsResultLine '"output/reports/SHIP.md","output/diagnostics/note.txt"')
) -join "`r`n"
$xsAuto = Invoke-XsJob -Name 'pubauto' -JobId 'JOB-XS-AUTO-001' -Script ($autoScript + "`r`n") -Extra @('publication: auto')
$xsAutoLife = [string](Get-JobIntakeRecProp $xsAuto.Rec 'lifecycle')
$xsAutoFp = [string](Get-JobIntakeRecProp $xsAuto.Rec 'post_approval_ready_fingerprint')
$xsAutoDec = $null
$xsAutoDecPath = Get-PublicationDecisionPath -RepoRoot $xsAuto.Work -JobId 'JOB-XS-AUTO-001'
if (Test-Path -LiteralPath $xsAutoDecPath) {
    try { $xsAutoDec = Get-Content -LiteralPath $xsAutoDecPath -Raw -Encoding UTF8 | ConvertFrom-Json } catch { $xsAutoDec = $null }
}
$xsAutoSource = ''
if ($null -ne $xsAutoDec -and $null -ne $xsAutoDec.PSObject.Properties['decision_source']) { $xsAutoSource = [string]$xsAutoDec.decision_source }
$xsAutoAuth = Test-PublicationDecisionAuthorization -RepoRoot $xsAuto.Work -JobId 'JOB-XS-AUTO-001' -ReadyFingerprint $xsAutoFp -LiveJobSha256 $xsAuto.Hash
$script:JobPostApprovalCanonicalTipOverride = $xsAuto.Head
$prevTelAuto = $env:FINALIZER_TEST_TELEGRAM_FAIL
$env:FINALIZER_TEST_TELEGRAM_FAIL = '1'
Clear-SingleJobExecutionScope
$xsAutoRun = Invoke-JobPostApprovalContinuationCycle -RepoRoot $xsAuto.Work
$env:FINALIZER_TEST_TELEGRAM_FAIL = $prevTelAuto
$script:JobPostApprovalCanonicalTipOverride = ''
$xsAutoRec2 = Read-JobIntakeJobRecord -RepoRoot $xsAuto.Work -JobId 'JOB-XS-AUTO-001'
$xsAutoLife2 = [string](Get-JobIntakeRecProp $xsAutoRec2 'lifecycle')
$xsAutoOut = Write-GitHubResidentOutcomeRecordFile -RepoRoot $xsAuto.Work -JobId 'JOB-XS-AUTO-001' -JobSha256 $xsAuto.Hash -Outcome 'VERIFIED' -RecordedBy 'dispatch-062'
$xsAutoOutObj = $null
try { $xsAutoOutObj = Get-Content -LiteralPath $xsAutoOut -Raw -Encoding UTF8 | ConvertFrom-Json } catch { $xsAutoOutObj = $null }
$xsAutoOutSource = ''
if ($null -ne $xsAutoOutObj -and $null -ne $xsAutoOutObj.PSObject.Properties['decision_source']) { $xsAutoOutSource = [string]$xsAutoOutObj.decision_source }
$xsAutoSum = Build-ExternalScriptApprovalSummary -RepoRoot $xsAuto.Work -PaperText (New-XsPaper -JobId 'JOB-XS-AUTO-001' -Allow $xsAuto.Allow -ScriptRel $xsAuto.ScriptRel -Sha $xsAuto.Sha -Extra @('publication: auto')) -JobId 'JOB-XS-AUTO-001' -SwitchHome $script:XsLegacySwitchHome
$xsAutoPass = ($xsAutoLife -eq 'AWAITING_PUBLICATION_DECISION' -and $xsAutoSource -eq 'auto' -and [bool]$xsAutoAuth.Ok `
        -and [string]$xsAutoRun.Status -eq 'VERIFIED' -and $xsAutoLife2 -eq 'VERIFIED' -and $xsAutoOutSource -eq 'auto' `
        -and [string]$xsAutoSum.Summary.Contains('Publication is automatic; this approval covers it.'))
Write-XsResult 'VAL_SCRIPT_AUTO_PUBLICATION' $xsAutoPass ('park=' + $xsAutoLife + ' source=' + $xsAutoSource + ' auth=' + [bool]$xsAutoAuth.Ok + '/' + [string]$xsAutoAuth.Reason + ' run=' + [string]$xsAutoRun.Status + '/' + [string]$xsAutoRun.Reason + ' life=' + $xsAutoLife2 + ' out=' + $xsAutoOutSource)

$mm = Invoke-XsJob -Name 'mismatch' -JobId 'JOB-XS-HASH-001' -Script ($okScript + "`r`n") -DeferExecution
Write-XsUtf8 $mm.Layout.Script ($okScript + "`r`nappend output/diagnostics/tampered.txt x`r`n")
Invoke-XsContinue $mm
$mmReason = [string](Get-JobIntakeRecProp $mm.Rec 'reason')
$mmWork = Get-ExternalScriptWorkDir -RepoRoot $mm.Work -JobId 'JOB-XS-HASH-001'
$mmPending = @(Get-ChildItem -LiteralPath (Join-Path $mm.Work '.pipeline-local') -Recurse -File -ErrorAction SilentlyContinue | Where-Object { (Read-XsText $_.FullName).Contains('RUN_EXTERNAL_SCRIPT') })
$mmUntouched = ((Read-XsText $mm.Layout.Ship) -eq "before`r`n" -and -not (Test-Path -LiteralPath (Join-Path $mm.Layout.Root 'output\diagnostics\note.txt')) -and -not (Test-Path -LiteralPath (Join-Path $mm.Layout.Root 'output\diagnostics\tampered.txt')))
$mmPass = ([string](Get-JobIntakeRecProp $mm.Rec 'lifecycle') -eq 'FAILED' -and $mmReason -eq 'SCRIPT_HASH_MISMATCH' `
        -and -not (Test-Path -LiteralPath $mmWork) -and $mmUntouched -and $mmPending.Count -eq 0 -and (Get-XsNoDeliverable $mm))
Write-XsResult 'VAL_SCRIPT_HASH_MISMATCH' $mmPass ('reason=' + $mmReason + ' workdir=' + (Test-Path -LiteralPath $mmWork) + ' untouched=' + $mmUntouched + ' requests=' + $mmPending.Count)

$undScript = @(
    'append output/reports/SHIP.md shipped',
    'append output/diagnostics/note.txt noted',
    'append output/diagnostics/extra.txt undeclared',
    (Get-XsResultLine '"output/reports/SHIP.md","output/diagnostics/note.txt"')
) -join "`r`n"
$und = Invoke-XsJob -Name 'undeclared' -JobId 'JOB-XS-UNDECL-001' -Script ($undScript + "`r`n")
$undReason = [string](Get-JobIntakeRecProp $und.Rec 'reason')
$undDecl = Get-XsRecList $und.Rec 'external_declared_paths'
$undObs = Get-XsRecList $und.Rec 'external_observed_paths'
$undPass = ($undReason -eq 'EXTERNAL_CHANGE_EVIDENCE_MISMATCH' -and [string](Get-JobIntakeRecProp $und.Rec 'lifecycle') -eq 'FAILED' `
        -and (Test-ExternalWorkspacePathSetsEqual -Left $undDecl -Right @('output/reports/SHIP.md', 'output/diagnostics/note.txt')) `
        -and (Test-ExternalWorkspacePathSetsEqual -Left $undObs -Right @('output/reports/SHIP.md', 'output/diagnostics/note.txt', 'output/diagnostics/extra.txt')) `
        -and (Get-XsNoDeliverable $und))
Write-XsResult 'VAL_SCRIPT_UNDECLARED_CHANGE' $undPass ('reason=' + $undReason + ' declared=' + ($undDecl -join ',') + ' observed=' + ($undObs -join ','))

$protScript = @(
    'append output/reports/SHIP.md shipped',
    'append protected/keep.txt tamper',
    (Get-XsResultLine '"output/reports/SHIP.md"')
) -join "`r`n"
$prot = Invoke-XsJob -Name 'protected' -JobId 'JOB-XS-PROT-001' -Script ($protScript + "`r`n")
$protReason = [string](Get-JobIntakeRecProp $prot.Rec 'reason')
$protPass = ($protReason -eq 'PROTECTED_PATH_CHANGED' -and [string](Get-JobIntakeRecProp $prot.Rec 'lifecycle') -eq 'FAILED' -and (Get-XsNoDeliverable $prot))
Write-XsResult 'VAL_SCRIPT_PROTECTED_CHANGED' $protPass ('reason=' + $protReason)

$noResult = Invoke-XsJob -Name 'noresult' -JobId 'JOB-XS-BAD-001' -Script "append output/reports/SHIP.md shipped`r`nsay no result`r`n"
$noResultReason = [string](Get-JobIntakeRecProp $noResult.Rec 'reason')
$badDocLine = 'result {"status":"SUCCEEDED","outcome_kind":"completed_edit","summary":"missing evidence","changed_paths":[],"external_changed_paths":["output/reports/SHIP.md"]}'
$badDoc = Invoke-XsJob -Name 'baddoc' -JobId 'JOB-XS-BAD-002' -Script ("append output/reports/SHIP.md shipped`r`n" + $badDocLine + "`r`n")
$badDocReason = [string](Get-JobIntakeRecProp $badDoc.Rec 'reason')
$badJson = Invoke-XsJob -Name 'badjson' -JobId 'JOB-XS-BAD-003' -Script "result {not json`r`n"
$badJsonReason = [string](Get-JobIntakeRecProp $badJson.Rec 'reason')
$badPass = ($noResultReason -eq 'SCRIPT_RESULT_MISSING' -and [string](Get-JobIntakeRecProp $noResult.Rec 'script_exit_code') -eq '0' `
        -and $badDocReason -eq 'SCRIPT_RESULT_INVALID' -and $badJsonReason -eq 'SCRIPT_RESULT_INVALID' `
        -and (Get-XsNoDeliverable $noResult) -and (Get-XsNoDeliverable $badDoc) -and (Get-XsNoDeliverable $badJson))
Write-XsResult 'VAL_SCRIPT_BAD_RESULT' $badPass ('missing=' + $noResultReason + ' doc=' + $badDocReason + ' json=' + $badJsonReason)

$nonzero = Invoke-XsJob -Name 'nonzero' -JobId 'JOB-XS-EXIT-001' -Script ((Get-XsResultLine '') + "`r`nexit 3`r`n")
$nonzeroReason = [string](Get-JobIntakeRecProp $nonzero.Rec 'reason')
$nonzeroPass = ($nonzeroReason -eq 'SCRIPT_EXIT_NONZERO' -and [string](Get-JobIntakeRecProp $nonzero.Rec 'script_exit_code') -eq '3' -and (Get-XsNoDeliverable $nonzero))
Write-XsResult 'VAL_SCRIPT_EXIT_NONZERO' $nonzeroPass ('reason=' + $nonzeroReason + ' exit=' + [string](Get-JobIntakeRecProp $nonzero.Rec 'script_exit_code'))

$slow = Invoke-XsJob -Name 'timeout' -JobId 'JOB-XS-TIME-001' -Script ("sleep 120000`r`n" + (Get-XsResultLine '') + "`r`n") -Timeout '10'
$slowReason = [string](Get-JobIntakeRecProp $slow.Rec 'reason')
$slowAlive = @(Get-Process -Name $script:XsRunnerName -ErrorAction SilentlyContinue)
$slowResult = Join-Path (Get-ExternalScriptWorkDir -RepoRoot $slow.Work -JobId 'JOB-XS-TIME-001') 'result.json'
$slowPass = ($slowReason -eq 'SCRIPT_TIMEOUT' -and $slowAlive.Count -eq 0 -and -not (Test-Path -LiteralPath $slowResult) `
        -and $slow.Seconds -ge 9 -and $slow.Seconds -lt 60 -and (Get-XsNoDeliverable $slow))
Write-XsResult 'VAL_SCRIPT_TIMEOUT' $slowPass ('reason=' + $slowReason + ' alive=' + $slowAlive.Count + (' seconds={0:N1}' -f $slow.Seconds))

$capOk = Test-XsIntake 'JOB-XS-CAP-001' (New-XsPaper -JobId 'JOB-XS-CAP-001' -Allow 'docs/dispatch-061/cap-ok.md' -ScriptRel 'tools/in.py' -Sha $inSha -Timeout '10800') $inRepo
$capOver = Test-XsIntake 'JOB-XS-CAP-002' (New-XsPaper -JobId 'JOB-XS-CAP-002' -Allow 'docs/dispatch-061/cap-over.md' -ScriptRel 'tools/in.py' -Sha $inSha -Timeout '10801') $inRepo
$capPass = ($capOk -eq '' -and $capOver -eq 'SCRIPT_TIMEOUT_INVALID')
Write-XsResult 'VAL_SCRIPT_TIMEOUT_BOUND' $capPass ('ok=' + $capOk + ' over=' + $capOver)

$capCat = New-XsTemp 'capcat'
$entryOk = New-XsFixedEntry
$entryOk['timeout_sec'] = 10800
Write-XsCatalog $capCat @($entryOk, (New-XsRunnerEntry $script:XsRunner))
$cat10800 = Read-FixedOperationCatalog -RepoRoot $capCat
$entryOver = New-XsFixedEntry
$entryOver['timeout_sec'] = 10801
Write-XsCatalog $capCat @($entryOver, (New-XsRunnerEntry $script:XsRunner))
$cat10801 = Read-FixedOperationCatalog -RepoRoot $capCat
$keptTimeout = 0
if ([bool]$cat10800.Ok -and $cat10800.Entries.ContainsKey('iges.intake')) { $keptTimeout = [int]$cat10800.Entries['iges.intake']['timeout_sec'] }
$catBoundPass = ([bool]$cat10800.Ok -and $keptTimeout -eq 10800 -and -not [bool]$cat10801.Ok -and [string]$cat10801.Reason -eq 'OP_CATALOG_INVALID')
Write-XsResult 'VAL_OP_CATALOG_TIMEOUT_BOUND' $catBoundPass ('ok=' + [bool]$cat10800.Ok + ' timeout=' + $keptTimeout + ' over=' + [string]$cat10801.Reason)

$deadlineRoot = New-XsTemp 'deadline'
$deadlineStub = Join-Path $deadlineRoot 'stub-host.ps1'
$deadlineOut = Join-Path $deadlineRoot 'runtime.txt'
$stubBody = @'
param(
    [Parameter(Mandatory = $true)][string]$RepoRoot,
    [Parameter(Mandatory = $true)][string]$SingleJobId,
    [Parameter(Mandatory = $true)][string]$ExpectedLiveContentHash,
    [string]$Mode = 'Watch',
    [int]$SingleJobMaxRuntimeSec = 0,
    [switch]$SingleJobApprovalWait
)
$utf8 = New-Object System.Text.UTF8Encoding $false
[System.IO.File]::WriteAllText((Join-Path $RepoRoot 'runtime.txt'), ([string]$SingleJobMaxRuntimeSec), $utf8)
'@
$stubBody = $stubBody -replace "`r`n", "`n"
Write-XsUtf8 $deadlineStub $stubBody
$prevHost = $script:GitHubResidentDispatchHostScriptOverride
$deadlinePid = 0
$deadlineGot = ''
$deadlineReason = ''
try {
    $script:GitHubResidentDispatchHostScriptOverride = $deadlineStub
    $startedHost = Start-GitHubResidentDispatchSelectedHost -RepoRoot $deadlineRoot -JobId 'JOB-XS-DEADLINE-001' `
        -ExpectedLiveContentHash ('d' * 64)
    $deadlineReason = [string]$startedHost.Reason
    $deadlinePid = [int]$startedHost.Pid
    $waitUntil = [datetime]::UtcNow.AddSeconds(15)
    while (-not (Test-Path -LiteralPath $deadlineOut) -and [datetime]::UtcNow -lt $waitUntil) { Start-Sleep -Milliseconds 100 }
    if (Test-Path -LiteralPath $deadlineOut) { $deadlineGot = ([IO.File]::ReadAllText($deadlineOut)).Trim() }
}
finally {
    $script:GitHubResidentDispatchHostScriptOverride = $prevHost
    if ($deadlinePid -gt 0) {
        $aliveHost = Get-Process -Id $deadlinePid -ErrorAction SilentlyContinue
        if ($null -ne $aliveHost -and -not $aliveHost.HasExited) { Stop-Process -Id $deadlinePid -Force -ErrorAction SilentlyContinue }
    }
}
$deadlinePass = ($deadlineReason -eq 'STARTED' -and $deadlineGot -eq '14400')
Write-XsResult 'VAL_HOST_DEADLINE_EFFECTIVE' $deadlinePass ('reason=' + $deadlineReason + ' runtime=' + $deadlineGot + ' pid=' + $deadlinePid)

$doneScript = @(
    'append output/reports/SHIP.md shipped',
    'append output/diagnostics/note.txt noted',
    (Get-XsResultLine '"output/reports/SHIP.md","output/diagnostics/note.txt"'),
    'sleep 600000'
) -join "`r`n"
$done = Invoke-XsJob -Name 'result-done' -JobId 'JOB-XS-RESULT-001' -Script ($doneScript + "`r`n") -Timeout '400'
$doneReport = Read-XsText (Join-Path $done.Work ($done.Allow -replace '/', '\'))
$doneAlive = @(Get-Process -Name $script:XsRunnerName -ErrorAction SilentlyContinue)
$donePass = ([string](Get-JobIntakeRecProp $done.Rec 'lifecycle') -eq 'AWAITING_PUBLICATION_DECISION' `
        -and [string](Get-JobIntakeRecProp $done.Rec 'reason') -eq '' `
        -and $doneReport.Contains('status: SUCCEEDED') -and $doneReport.Contains('summary: toy script ok') `
        -and $doneReport.Contains('field.label: alpha')         -and $doneReport.Contains('process_killed_after_result=true') `
        -and $doneReport.Contains('process_killed_after_result_grace_sec: 120') `
        -and -not $doneReport.Contains('killed_process_ids') `
        -and ($null -eq $done.Rec.PSObject.Properties['killed_process_ids']) `
        -and [string](Get-JobIntakeRecProp $done.Rec 'process_killed_after_result') -eq 'True' `
        -and [string](Get-JobIntakeRecProp $done.Rec 'process_killed_after_result_grace_sec') -eq '120' `
        -and -not [string]::IsNullOrWhiteSpace([string](Get-JobIntakeRecProp $done.Rec 'script_exit_code')) `
        -and $doneAlive.Count -eq 0 -and $done.Seconds -ge 90 -and $done.Seconds -lt 160)
Write-XsResult 'VAL_RESULT_COMPLETION' $donePass ('life=' + [string](Get-JobIntakeRecProp $done.Rec 'lifecycle') + ' reason=' + [string](Get-JobIntakeRecProp $done.Rec 'reason') + ' killed=' + [string](Get-JobIntakeRecProp $done.Rec 'process_killed_after_result') + ' exit=' + [string](Get-JobIntakeRecProp $done.Rec 'script_exit_code') + ' alive=' + $doneAlive.Count + (' seconds={0:N1}' -f $done.Seconds))

$governLine = 'result {"status":"FAILED","outcome_kind":"failed","summary":"toy script failed","changed_paths":[],"external_changed_paths":[],"evidence_refs":[],"fields":{"label":"alpha"}}'
$govern = Invoke-XsJob -Name 'result-failed' -JobId 'JOB-XS-RESULT-002' -Script ($governLine + "`r`nsleep 600000`r`n") -Timeout '400'
$governAlive = @(Get-Process -Name $script:XsRunnerName -ErrorAction SilentlyContinue)
$governPass = ([string](Get-JobIntakeRecProp $govern.Rec 'lifecycle') -eq 'FAILED' `
        -and [string](Get-JobIntakeRecProp $govern.Rec 'reason') -eq 'SCRIPT_REPORTED_FAILED' `
        -and [string](Get-JobIntakeRecProp $govern.Rec 'script_summary') -eq 'toy script failed' `
        -and [string](Get-JobIntakeRecProp $govern.Rec 'process_killed_after_result') -eq 'True' `
        -and [string](Get-JobIntakeRecProp $govern.Rec 'process_killed_after_result_grace_sec') -eq '120' `
        -and $governAlive.Count -eq 0 -and $govern.Seconds -ge 90 -and $govern.Seconds -lt 160)
Write-XsResult 'VAL_RESULT_FAILED_GOVERNS' $governPass ('life=' + [string](Get-JobIntakeRecProp $govern.Rec 'lifecycle') + ' reason=' + [string](Get-JobIntakeRecProp $govern.Rec 'reason') + ' summary=' + [string](Get-JobIntakeRecProp $govern.Rec 'script_summary') + (' seconds={0:N1}' -f $govern.Seconds))

$noResTimeout = Invoke-XsJob -Name 'no-result-timeout' -JobId 'JOB-XS-NRT-001' -Script "sleep 120000`r`n" -Timeout '10'
$noResPath = Join-Path (Get-ExternalScriptWorkDir -RepoRoot $noResTimeout.Work -JobId 'JOB-XS-NRT-001') 'result.json'
$noResAlive = @(Get-Process -Name $script:XsRunnerName -ErrorAction SilentlyContinue)
$noResPass = ([string](Get-JobIntakeRecProp $noResTimeout.Rec 'reason') -eq 'SCRIPT_TIMEOUT' `
        -and -not (Test-Path -LiteralPath $noResPath) -and $noResAlive.Count -eq 0 `
        -and [string](Get-JobIntakeRecProp $noResTimeout.Rec 'process_killed_after_result') -eq '' `
        -and $noResTimeout.Seconds -ge 9 -and $noResTimeout.Seconds -lt 60)
Write-XsResult 'VAL_NO_RESULT_TIMEOUT' $noResPass ('reason=' + [string](Get-JobIntakeRecProp $noResTimeout.Rec 'reason') + ' alive=' + $noResAlive.Count + (' seconds={0:N1}' -f $noResTimeout.Seconds))

$exitNone = Invoke-XsJob -Name 'exit-none' -JobId 'JOB-XS-EXIT0-001' -Script "exit 4`r`n"
$exitNonePass = ([string](Get-JobIntakeRecProp $exitNone.Rec 'reason') -eq 'SCRIPT_EXIT_NONZERO' `
        -and [string](Get-JobIntakeRecProp $exitNone.Rec 'script_exit_code') -eq '4' `
        -and [string](Get-JobIntakeRecProp $exitNone.Rec 'process_killed_after_result') -eq '' `
        -and (Get-XsNoDeliverable $exitNone))
Write-XsResult 'VAL_EXIT_NONZERO_NO_RESULT' $exitNonePass ('reason=' + [string](Get-JobIntakeRecProp $exitNone.Rec 'reason') + ' exit=' + [string](Get-JobIntakeRecProp $exitNone.Rec 'script_exit_code'))

$graceScript = @(
    'append output/reports/SHIP.md shipped',
    'append output/diagnostics/note.txt noted',
    (Get-XsResultLine '"output/reports/SHIP.md","output/diagnostics/note.txt"'),
    'exit 0'
) -join "`r`n"
$grace = Invoke-XsJob -Name 'grace-exit' -JobId 'JOB-XS-GRACE-001' -Script ($graceScript + "`r`n")
$graceReport = Read-XsText (Join-Path $grace.Work ($grace.Allow -replace '/', '\'))
$gracePass = ([string](Get-JobIntakeRecProp $grace.Rec 'lifecycle') -eq 'AWAITING_PUBLICATION_DECISION' `
        -and [string](Get-JobIntakeRecProp $grace.Rec 'script_exit_code') -eq '0' `
        -and [string](Get-JobIntakeRecProp $grace.Rec 'process_killed_after_result') -eq '' `
        -and $graceReport.Contains('status: SUCCEEDED') -and $graceReport.Contains('summary: toy script ok') `
        -and -not $graceReport.Contains('process_killed_after_result') `
        -and $grace.Seconds -lt 30)
Write-XsResult 'VAL_GRACE_EXIT_NORMAL' $gracePass ('life=' + [string](Get-JobIntakeRecProp $grace.Rec 'lifecycle') + ' exit=' + [string](Get-JobIntakeRecProp $grace.Rec 'script_exit_code') + ' killed=' + [string](Get-JobIntakeRecProp $grace.Rec 'process_killed_after_result') + (' seconds={0:N1}' -f $grace.Seconds))

$surfScript = @(
    'result {"status":"FAILED","outcome_kind":"failed","summary":"iges path was not on disk","changed_paths":[],"external_changed_paths":[],"evidence_refs":[],"fields":{}}',
    'exit 1'
) -join "`r`n"
$surf = Invoke-XsJob -Name 'fail-surface' -JobId 'JOB-XS-FAIL-SURF-001' -Script ($surfScript + "`r`n")
$surfNotice = [string](Get-JobIntakeRecProp $surf.Rec 'failure_notice')
$surfStage = Get-JobIntakeTerminalNotifyStageDetail -Rec $surf.Rec -Lifecycle 'FAILED'
$surfDir = New-XsTemp 'fail-surface-note'
$surfCap = Join-Path $surfDir 'FAILED-JOB-XS-FAIL-SURF-001.json'
$null = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $here 'Send-TelegramLifecycleNotification.ps1') `
    -Kind FAILED -JobId 'JOB-XS-FAIL-SURF-001' -Stage ([string]$surfStage.Stage) -Detail ([string]$surfStage.Detail) `
    -DryRun -CapturePath $surfCap
$surfText = ''
if (Test-Path -LiteralPath $surfCap) { $surfText = [string](Get-Content -LiteralPath $surfCap -Raw -Encoding UTF8) }
$surfPass = ([string](Get-JobIntakeRecProp $surf.Rec 'reason') -eq 'SCRIPT_EXIT_NONZERO' `
        -and [string](Get-JobIntakeRecProp $surf.Rec 'script_exit_code') -eq '1' `
        -and $surfNotice.Contains('iges path was not on disk') -and $surfNotice.Contains('FAILED:') `
        -and [string]$surfStage.Detail.Contains('iges path was not on disk') `
        -and $surfText.Contains('iges path was not on disk') -and (Get-XsNoDeliverable $surf))
Write-XsResult 'VAL_FAIL_RESULT_SURFACED' $surfPass ('reason=' + [string](Get-JobIntakeRecProp $surf.Rec 'reason') + ' notice=' + $surfNotice)

$noneAttached = Invoke-XsJob -Name 'fail-none' -JobId 'JOB-XS-FAIL-NONE-001' -Script "exit 1`r`n"
$noneNotice = [string](Get-JobIntakeRecProp $noneAttached.Rec 'failure_notice')
$noneStage = Get-JobIntakeTerminalNotifyStageDetail -Rec $noneAttached.Rec -Lifecycle 'FAILED'
$nonePass = ([string](Get-JobIntakeRecProp $noneAttached.Rec 'reason') -eq 'SCRIPT_EXIT_NONZERO' `
        -and [string](Get-JobIntakeRecProp $noneAttached.Rec 'script_exit_code') -eq '1' `
        -and [string]::IsNullOrWhiteSpace($noneNotice) `
        -and [string]$noneStage.Detail -eq 'SCRIPT_EXIT_NONZERO' `
        -and (Get-XsNoDeliverable $noneAttached))
Write-XsResult 'VAL_FAIL_NO_RESULT' $nonePass ('reason=' + [string](Get-JobIntakeRecProp $noneAttached.Rec 'reason') + ' notice=' + $noneNotice + ' detail=' + [string]$noneStage.Detail)

$missingPath = 'C:\NoSuch\DISPATCH065\missing.igs'
$missingArgs = '{"file":"C:\\NoSuch\\DISPATCH065\\missing.igs"}'
$missingJob = Invoke-XsJob -Name 'fail-missing' -JobId 'JOB-XS-FAIL-MISS-001' -Script "exit 1`r`n" -ArgsJson $missingArgs
$missingPc = Get-XsPaperCheck $missingJob.Rec
$missingList = [string[]]$missingPc.Missing
$missingChecked = [int]$missingPc.Checked
$missingNotice = [string](Get-JobIntakeRecProp $missingJob.Rec 'failure_notice')
$missingStage = Get-JobIntakeTerminalNotifyStageDetail -Rec $missingJob.Rec -Lifecycle 'FAILED'
$missingLine = 'declared input not found: ' + $missingPath
$missingPass = ([string](Get-JobIntakeRecProp $missingJob.Rec 'reason') -eq 'SCRIPT_EXIT_NONZERO' `
        -and $missingChecked -ge 1 -and (@($missingList) -contains $missingPath) `
        -and $missingNotice.Contains($missingLine) -and [string]$missingStage.Detail.Contains($missingLine) `
        -and (Get-XsNoDeliverable $missingJob))
Write-XsResult 'VAL_FAIL_INPUT_MISSING' $missingPass ('reason=' + [string](Get-JobIntakeRecProp $missingJob.Rec 'reason') + ' checked=' + $missingChecked + ' missing=' + (@($missingList) -join ',') + ' notice=' + $missingNotice)

$presentScript = @(
    'result {"status":"FAILED","outcome_kind":"failed","summary":"internal cook failed","changed_paths":[],"external_changed_paths":[],"evidence_refs":[],"fields":{}}',
    'exit 1'
) -join "`r`n"
$present = Invoke-XsJob -Name 'fail-present' -JobId 'JOB-XS-FAIL-PRESENT-001' -Script ($presentScript + "`r`n")
$presentPc = Get-XsPaperCheck $present.Rec
$presentList = [string[]]$presentPc.Missing
$presentChecked = [int]$presentPc.Checked
$presentNotice = [string](Get-JobIntakeRecProp $present.Rec 'failure_notice')
$presentStage = Get-JobIntakeTerminalNotifyStageDetail -Rec $present.Rec -Lifecycle 'FAILED'
$presentPass = ([string](Get-JobIntakeRecProp $present.Rec 'reason') -eq 'SCRIPT_EXIT_NONZERO' `
        -and $presentChecked -ge 1 -and @($presentList).Count -eq 0 `
        -and $presentNotice.Contains('internal cook failed') `
        -and -not $presentNotice.Contains('declared input not found') `
        -and -not ([string]$presentStage.Detail).Contains('declared input not found'))
Write-XsResult 'VAL_FAIL_INPUTS_PRESENT' $presentPass ('reason=' + [string](Get-JobIntakeRecProp $present.Rec 'reason') + ' checked=' + $presentChecked + ' missing=' + @($presentList).Count + ' notice=' + $presentNotice)

function Get-XsKilledIds($Rec) {
    $raw = $null
    if ($Rec -is [System.Collections.IDictionary]) {
        if ($Rec.Contains('killed_process_ids')) { $raw = $Rec['killed_process_ids'] }
    }
    elseif ($null -ne $Rec -and $null -ne $Rec.PSObject.Properties['killed_process_ids']) { $raw = $Rec.killed_process_ids }
    $out = New-Object System.Collections.Generic.List[string]
    foreach ($one in @(ConvertTo-KilledProcessIdList $raw)) { [void]$out.Add([string][int]$one) }
    return [string[]]$out.ToArray()
}
function Test-XsProcessGone([int]$ProcessId) {
    if ($ProcessId -le 0) { return $false }
    $alive = Get-Process -Id $ProcessId -ErrorAction SilentlyContinue
    return ($null -eq $alive -or $alive.HasExited)
}

$treePidFile = Join-Path (New-XsTemp 'tree-pid') 'child.pid'
$treeBystander = Start-Process -FilePath powershell.exe -ArgumentList @('-NoProfile', '-Command', 'Start-Sleep -Seconds 180') -WindowStyle Hidden -PassThru
$treeTimeout = Invoke-XsJob -Name 'tree-timeout' -JobId 'JOB-XS-TREE-TIME-001' -Script ("spawn 180000 " + $treePidFile + "`r`nsleep 180000`r`n") -Timeout '10'
$treeChild = 0
if (Test-Path -LiteralPath $treePidFile) { [void][int]::TryParse(([IO.File]::ReadAllText($treePidFile)).Trim(), [ref]$treeChild) }
$treeIds = [string[]]@(Get-XsKilledIds $treeTimeout.Rec)
$treeAlive = @(Get-Process -Name $script:XsRunnerName -ErrorAction SilentlyContinue)
$treePass = ([string](Get-JobIntakeRecProp $treeTimeout.Rec 'reason') -eq 'SCRIPT_TIMEOUT' `
        -and $treeChild -gt 0 -and (@($treeIds) -contains ([string]$treeChild)) `
        -and (Test-XsProcessGone $treeChild) -and $treeAlive.Count -eq 0 `
        -and -not $treeBystander.HasExited -and -not (@($treeIds) -contains ([string]$treeBystander.Id)) `
        -and $treeTimeout.Seconds -ge 9 -and $treeTimeout.Seconds -lt 60)
Write-XsResult 'VAL_TREE_TIMEOUT' $treePass ('reason=' + [string](Get-JobIntakeRecProp $treeTimeout.Rec 'reason') + ' child=' + $treeChild + ' ids=' + (@($treeIds) -join ',') + ' alive=' + $treeAlive.Count + ' bystander=' + (-not $treeBystander.HasExited) + (' seconds={0:N1}' -f $treeTimeout.Seconds))
if (-not $treeBystander.HasExited) { Stop-Process -Id $treeBystander.Id -Force -ErrorAction SilentlyContinue }

$treeNone = Invoke-XsJob -Name 'tree-none' -JobId 'JOB-XS-TREE-NONE-001' -Script "sleep 180000`r`n" -Timeout '10'
$treeNoneAlive = @(Get-Process -Name $script:XsRunnerName -ErrorAction SilentlyContinue)
$treeNonePass = ([string](Get-JobIntakeRecProp $treeNone.Rec 'reason') -eq 'SCRIPT_TIMEOUT' `
        -and $treeNoneAlive.Count -eq 0 `
        -and ($null -eq $treeNone.Rec.PSObject.Properties['killed_process_ids']) `
        -and [string](Get-JobIntakeRecProp $treeNone.Rec 'process_killed_after_result') -eq '' `
        -and $treeNone.Seconds -ge 9 -and $treeNone.Seconds -lt 60)
Write-XsResult 'VAL_TREE_NO_CHILDREN' $treeNonePass ('reason=' + [string](Get-JobIntakeRecProp $treeNone.Rec 'reason') + ' alive=' + $treeNoneAlive.Count + (' seconds={0:N1}' -f $treeNone.Seconds))

$treeGracePid = Join-Path (New-XsTemp 'tree-grace') 'child.pid'
$treeGraceScript = @(
    ('spawn 180000 ' + $treeGracePid),
    'result {"status":"SUCCEEDED","outcome_kind":"noop","summary":"tree grace","changed_paths":[],"external_changed_paths":[],"evidence_refs":[],"fields":{}}',
    'sleep 600000'
) -join "`r`n"
$treeGrace = Invoke-XsJob -Name 'tree-grace' -JobId 'JOB-XS-TREE-GRACE-001' -Script ($treeGraceScript + "`r`n") -Timeout '400'
$treeGraceChild = 0
if (Test-Path -LiteralPath $treeGracePid) { [void][int]::TryParse(([IO.File]::ReadAllText($treeGracePid)).Trim(), [ref]$treeGraceChild) }
$treeGraceIds = [string[]]@(Get-XsKilledIds $treeGrace.Rec)
$treeGraceReport = Read-XsText (Join-Path $treeGrace.Work ($treeGrace.Allow -replace '/', '\'))
$treeGraceAlive = @(Get-Process -Name $script:XsRunnerName -ErrorAction SilentlyContinue)
$treeGracePass = ([string](Get-JobIntakeRecProp $treeGrace.Rec 'lifecycle') -eq 'AWAITING_PUBLICATION_DECISION' `
        -and [string](Get-JobIntakeRecProp $treeGrace.Rec 'process_killed_after_result') -eq 'True' `
        -and [string](Get-JobIntakeRecProp $treeGrace.Rec 'process_killed_after_result_grace_sec') -eq '120' `
        -and $treeGraceChild -gt 0 -and (@($treeGraceIds) -contains ([string]$treeGraceChild)) `
        -and $treeGraceReport.Contains('process_killed_after_result=true') `
        -and $treeGraceReport.Contains('killed_process_ids: ') -and $treeGraceReport.Contains([string]$treeGraceChild) `
        -and (Test-XsProcessGone $treeGraceChild) -and $treeGraceAlive.Count -eq 0 `
        -and $treeGrace.Seconds -ge 90 -and $treeGrace.Seconds -lt 180)
Write-XsResult 'VAL_TREE_GRACE_KILL' $treeGracePass ('life=' + [string](Get-JobIntakeRecProp $treeGrace.Rec 'lifecycle') + ' child=' + $treeGraceChild + ' ids=' + (@($treeGraceIds) -join ',') + ' alive=' + $treeGraceAlive.Count + (' seconds={0:N1}' -f $treeGrace.Seconds))
if ($treeGraceChild -gt 0) {
    $treeGraceLeft = Get-Process -Id $treeGraceChild -ErrorAction SilentlyContinue
    if ($null -ne $treeGraceLeft -and -not $treeGraceLeft.HasExited) { Stop-Process -Id $treeGraceChild -Force -ErrorAction SilentlyContinue }
}

$xs077 = New-XsTemp 'd077'
$xs077Home = Join-Path $xs077 'switch'
$xs077Root = Join-Path $xs077 'beta'
New-Item -ItemType Directory -Force -Path $xs077Home, (Join-Path $xs077Root 'tools'), (Join-Path $xs077Root 'output\reports'), (Join-Path $xs077Root 'output\diagnostics') | Out-Null
$xs077Script = Join-Path $xs077Root 'tools\in.py'
$xs077Keep = Join-Path $xs077Root 'keep.txt'
Write-XsUtf8 $xs077Script "print('beta')`r`n"
Write-XsUtf8 $xs077Keep "keep`r`n"
Write-XsUtf8 (Join-Path $xs077Root 'output\reports\SHIP.md') "before`r`n"
Write-XsUtf8 (Join-Path $xs077Root 'output\diagnostics\note.txt') "old`r`n"
$xs077Sha = Get-ExternalWorkspaceFileSha256 $xs077Script
$xs077Json = (@([ordered]@{ name = 'beta'; root = $xs077Root; protected_files = @($xs077Keep) }) | ConvertTo-Json -Depth 4)
if (-not $xs077Json.Trim().StartsWith('[')) { $xs077Json = '[' + $xs077Json.Trim() + ']' }
Write-XsUtf8 (Join-Path $xs077Home 'workspaces.json') ($xs077Json + "`r`n")
$xs077Bad = (New-XsPaper -JobId 'JOB-XS-077H' -Allow 'docs/dispatch-060/off.md' -ScriptRel 'tools/in.py' -Sha $xs077Sha -Extra @('external_workspace: beta'))
$xs077H = Test-ExternalScriptPaper -RepoRoot $inRepo -PaperText $xs077Bad -SwitchHome $xs077Home
$xs077OkPaper = New-XsPaper -JobId 'JOB-XS-077J' -Allow 'docs/reports/beta/note.md' -ScriptRel 'tools/in.py' -Sha $xs077Sha -Extra @('external_workspace: beta')
$xs077Paper = Test-ExternalScriptPaper -RepoRoot $inRepo -PaperText $xs077OkPaper -SwitchHome $xs077Home
$xs077Sum = Build-ExternalScriptApprovalSummary -RepoRoot $inRepo -PaperText $xs077OkPaper -JobId 'JOB-XS-077J' -SwitchHome $xs077Home
$xs077BadFile = Join-Path $xs077 'bad-switch'
New-Item -ItemType Directory -Force -Path $xs077BadFile | Out-Null
Write-XsUtf8 (Join-Path $xs077BadFile 'workspaces.json') "[{`"name`":`"bad`",`"root`":`"relative`",`"protected_files`":[]}]`r`n"
$xs077F = Test-ExternalScriptPaper -RepoRoot $inRepo -PaperText $xs077OkPaper -SwitchHome $xs077BadFile
Write-XsResult 'VAL_SCRIPT_077_INVALID' ((-not $xs077F.Ok) -and [string]$xs077F.Reason -eq 'EXTERNAL_WORKSPACE_INVALID') ([string]$xs077F.Reason)
Write-XsResult 'VAL_SCRIPT_077_REPORT_PREFIX' ((-not $xs077H.Ok) -and [string]$xs077H.Reason -eq 'OP_ALLOW_PATH_INVALID' -and $xs077Paper.Ok -and [string]$xs077Paper.ScriptFull.StartsWith([System.IO.Path]::GetFullPath($xs077Root).TrimEnd('\') + '\', [System.StringComparison]::OrdinalIgnoreCase)) ([string]$xs077H.Reason + ' paper=' + [string]$xs077Paper.Reason + ' script=' + [string]$xs077Paper.ScriptFull)
Write-XsResult 'VAL_SCRIPT_077_SUMMARY' ($xs077Sum.Ok -and [string]$xs077Sum.Summary.Contains('Workspace: beta (') -and [string]$xs077Sum.Summary.Contains([System.IO.Path]::GetFullPath($xs077Root).TrimEnd('\')) -and [string]$xs077Sum.Summary.Contains('Key: ')) ([string]$xs077Sum.Reason)

function Get-XsPaperFileKey([string]$Path) {
    $sha = [System.Security.Cryptography.SHA256]::Create()
    $fs = [System.IO.File]::OpenRead($Path)
    try {
        $hex = ([System.BitConverter]::ToString($sha.ComputeHash($fs))).Replace('-', '').ToLowerInvariant()
        return $hex.Substring(0, 8)
    }
    finally { $fs.Dispose(); $sha.Dispose() }
}
function Test-XsThreeLineSummary([string]$Summary, [string]$Line1, [string]$Key, [string]$Line3) {
    $want = $Line1 + "`n" + ('Key: ' + $Key) + "`n" + $Line3
    return ($Summary -ceq $want)
}

$xsNamedPath = Join-Path $inRepo 'jobs\inbox\JOB-XS-089A.md'
Write-XsUtf8 $xsNamedPath $xs077OkPaper
$xsNamed = Build-ExternalScriptApprovalSummary -RepoRoot $inRepo -PaperText $xs077OkPaper -JobId 'JOB-XS-077J' -SwitchHome $xs077Home
$xsNamedReg = Read-ExternalWorkspaceRegistration -RepoRoot $inRepo -PaperText $xs077OkPaper -SwitchHome $xs077Home
$xsNamedKey = Get-XsPaperFileKey $xsNamedPath
Write-XsResult 'VAL_SCRIPT_089_NAMED' ([bool]$xsNamed.Ok -and (Test-XsThreeLineSummary ([string]$xsNamed.Summary) ('Workspace: beta (' + [string]$xsNamedReg.Root + ')') $xsNamedKey 'Publication is automatic; this approval covers it.')) ([string]$xsNamed.Summary)

$xsUnnamedPaper = New-XsPaper -JobId 'JOB-XS-089B' -Allow 'docs/dispatch-060/sum.md' -ScriptRel 'tools/in.py' -Sha $inSha
$xsUnnamedPath = Join-Path $inRepo 'jobs\inbox\JOB-XS-089B.md'
Write-XsUtf8 $xsUnnamedPath $xsUnnamedPaper
$xsUnnamedReg = Read-ExternalWorkspaceRegistration -RepoRoot $inRepo -PaperText $xsUnnamedPaper -SwitchHome $script:XsLegacySwitchHome
$xsUnnamed = Build-ExternalScriptApprovalSummary -RepoRoot $inRepo -PaperText $xsUnnamedPaper -JobId 'JOB-XS-089B' -SwitchHome $script:XsLegacySwitchHome
$xsUnnamedKey = Get-XsPaperFileKey $xsUnnamedPath
Write-XsResult 'VAL_SCRIPT_089_UNNAMED' ([bool]$xsUnnamed.Ok -and (Test-XsThreeLineSummary ([string]$xsUnnamed.Summary) ('Workspace: ' + [string]$xsUnnamedReg.Root) $xsUnnamedKey 'Publication is automatic; this approval covers it.')) ([string]$xsUnnamed.Summary)

$xsHoldPaper = New-XsPaper -JobId 'JOB-XS-089C' -Allow 'docs/dispatch-060/sum.md' -ScriptRel 'tools/in.py' -Sha $inSha -Extra @('publication: hold')
$xsHoldPath = Join-Path $inRepo 'jobs\inbox\JOB-XS-089C.md'
Write-XsUtf8 $xsHoldPath $xsHoldPaper
$xsHold = Build-ExternalScriptApprovalSummary -RepoRoot $inRepo -PaperText $xsHoldPaper -JobId 'JOB-XS-089C' -SwitchHome $script:XsLegacySwitchHome
$xsHoldKey = Get-XsPaperFileKey $xsHoldPath
Write-XsResult 'VAL_SCRIPT_089_HOLD' ([bool]$xsHold.Ok -and (Test-XsThreeLineSummary ([string]$xsHold.Summary) ('Workspace: ' + [string]$xsUnnamedReg.Root) $xsHoldKey 'Results park for a local publish decision.')) ([string]$xsHold.Summary)

$xsKeyPaper = New-XsPaper -JobId 'JOB-XS-089D' -Allow 'docs/dispatch-060/sum.md' -ScriptRel 'tools/in.py' -Sha $inSha
$xsKeyPath = Join-Path $inRepo 'jobs\inbox\JOB-XS-089D.md'
Write-XsUtf8 $xsKeyPath $xsKeyPaper
$xsKeyBuilt = Build-ExternalScriptApprovalSummary -RepoRoot $inRepo -PaperText $xsKeyPaper -JobId 'JOB-XS-089D' -SwitchHome $script:XsLegacySwitchHome
$xsKeyFile = Get-XsPaperFileKey $xsKeyPath
Write-XsResult 'VAL_SCRIPT_089_KEY' ([bool]$xsKeyBuilt.Ok -and [string]$xsKeyBuilt.Summary.Contains('Key: ' + $xsKeyFile)) ('file=' + $xsKeyFile)

$xsShapeLines = @(([string]$xsUnnamed.Summary) -split "`n")
$xsWsPaper = ((@(
    '---',
    'job_id: JOB-XS-089E',
    'created_at: 2026-12-04T00:00:00Z',
    'created_by: dispatch-060',
    'target_agent: gamma',
    'type: external_workspace_poc',
    'intake_preferred_adapter: fixture_v1',
    'intake_allow_paths: docs/dispatch-060/sum.md',
    'external_allow_paths: output/diagnostics',
    '---',
    'body'
) -join "`r`n") + "`r`n")
$xsWsBuilt = Build-ExternalWorkspaceApprovalSummary -RepoRoot $inRepo -PaperText $xsWsPaper -JobId 'JOB-XS-089E' -SwitchHome $script:XsLegacySwitchHome
$xsWsLines = @(([string]$xsWsBuilt.Summary) -split "`n")
$xsShapeOk = ([bool]$xsWsBuilt.Ok -and $xsShapeLines.Count -eq 3 -and $xsWsLines.Count -eq 3 -and $xsShapeLines[0].StartsWith('Workspace: ') -and $xsWsLines[0].StartsWith('Workspace: ') -and $xsShapeLines[1].StartsWith('Key: ') -and $xsWsLines[1].StartsWith('Key: ') -and $xsShapeLines[2] -eq 'Publication is automatic; this approval covers it.' -and $xsWsLines[2] -eq $xsShapeLines[2])
Write-XsResult 'VAL_SCRIPT_089_SHAPE' $xsShapeOk ('script=' + $xsShapeLines.Count + ' workspace=' + [bool]$xsWsBuilt.Ok + '/' + [string]$xsWsBuilt.Reason)

Write-Host ('EXTERNAL_SCRIPT_VALIDATION passes=' + $script:XsPasses + ' fails=' + $script:XsFails)
if ($script:XsFails -gt 0) { exit 1 }
exit 0
