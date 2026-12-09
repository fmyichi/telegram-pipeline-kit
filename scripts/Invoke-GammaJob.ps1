<#
.SYNOPSIS
  One-shot gamma Job execution adapter (allowlist only).

.DESCRIPTION
  Executes ONLY allowlisted Job types for target_agent=gamma.
  Never evaluates Job body as code. Never Invoke-Expression.
  Does not modify the owner's projects.

  Exit codes:
    0 = COMPLETED (or LocalValidation OK)
    1 = rejected / failed / script error
    2 = execution COMPLETED but Telegram delivery failed

.EXAMPLE
  powershell -NoProfile -ExecutionPolicy Bypass -File .\scripts\Invoke-GammaJob.ps1 -JobId JOB-GAMMA-TEST-001
#>
[CmdletBinding()]
param(
    [string]$RepoRoot = '',
    [string]$Remote = 'origin',
    [string]$Branch = 'main',
    [string]$JobId = '',
    [string]$JobFile = '',
    [switch]$SkipFetch,
    [switch]$SkipCommit,
    [switch]$SkipTelegram,
    [switch]$LocalValidation
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# Allowlist security boundary. Handlers are fixed names; never loaded from Job text.
$script:AllowedHandlers = @{
    'gamma|gamma_execution_test' = 'Invoke-GammaExecutionTest'
}

function Write-ExecLine([string]$Message) { Write-Host $Message }

function Get-RepoRoot([string]$Hint) {
    if (-not [string]::IsNullOrWhiteSpace($Hint)) {
        return (Resolve-Path -LiteralPath $Hint).Path
    }
    $here = Split-Path -Parent $PSCommandPath
    return (Resolve-Path -LiteralPath (Join-Path $here '..')).Path
}

function Escape-SingleQuoted([string]$Value) {
    if ($null -eq $Value) { return '' }
    return $Value.Replace("'", "''")
}

function Invoke-Git {
    param([string]$WorkDir, [string[]]$GitArgs)
    $safe = $WorkDir -replace '\\', '/'
    $all = @('-c', "safe.directory=$safe", '-C', $WorkDir) + $GitArgs
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    $output = & git @all 2>&1
    $code = $LASTEXITCODE
    $ErrorActionPreference = $prev
    $text = ($output | ForEach-Object { "$_" }) -join "`n"
    return [pscustomobject]@{ ExitCode = $code; Output = $text.TrimEnd() }
}

function Get-GitShowUtf8 {
    param([string]$WorkDir, [string]$Spec)
    $safe = $WorkDir -replace '\\', '/'
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = 'git'
    $psi.Arguments = "-c safe.directory=`"$safe`" -C `"$WorkDir`" show `"$Spec`""
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.CreateNoWindow = $true
    $psi.StandardOutputEncoding = [System.Text.Encoding]::UTF8
    $psi.StandardErrorEncoding = [System.Text.Encoding]::UTF8
    $proc = New-Object System.Diagnostics.Process
    $proc.StartInfo = $psi
    [void]$proc.Start()
    $stdout = $proc.StandardOutput.ReadToEnd()
    $stderr = $proc.StandardError.ReadToEnd()
    $proc.WaitForExit()
    return [pscustomobject]@{ ExitCode = $proc.ExitCode; Output = $stdout.TrimEnd(); Error = $stderr.TrimEnd() }
}

function Get-FrontMatterMap([string]$Content) {
    $map = @{}
    if ($Content -notmatch '(?s)\A---\r?\n(.*?)\r?\n---\r?\n?(.*)\z') {
        return [pscustomobject]@{ Map = $map; Body = $Content }
    }
    foreach ($line in ($Matches[1] -split '\r?\n')) {
        if ($line -match '^\s*([A-Za-z0-9_]+)\s*:\s*(.*?)\s*$') {
            $map[$Matches[1]] = $Matches[2].Trim().Trim('"').Trim("'")
        }
    }
    return [pscustomobject]@{ Map = $map; Body = $Matches[2] }
}

function Read-Utf8File([string]$Path) {
    $bytes = [System.IO.File]::ReadAllBytes($Path)
    if ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF) {
        return [System.Text.Encoding]::UTF8.GetString($bytes, 3, $bytes.Length - 3)
    }
    return [System.Text.Encoding]::UTF8.GetString($bytes)
}

function Get-ExecutionStatePath([string]$Repo) {
    return (Join-Path $Repo '.pipeline-local\gamma-execution-state.json')
}

function Read-ExecutionState([string]$Path) {
    if (-not (Test-Path -LiteralPath $Path)) { return @{ jobs = @{} } }
    $raw = Get-Content -LiteralPath $Path -Raw -Encoding UTF8
    if ([string]::IsNullOrWhiteSpace($raw)) { return @{ jobs = @{} } }
    $obj = $raw | ConvertFrom-Json
    $map = @{}
    if ($null -ne $obj.jobs) {
        foreach ($p in $obj.jobs.PSObject.Properties) { $map[$p.Name] = $p.Value }
    }
    return @{ jobs = $map }
}

function Save-ExecutionState([string]$Path, [hashtable]$State) {
    $dir = Split-Path -Parent $Path
    if (-not (Test-Path -LiteralPath $dir)) {
        New-Item -ItemType Directory -Force -Path $dir | Out-Null
    }
    $jobs = [ordered]@{}
    foreach ($k in ($State.jobs.Keys | Sort-Object)) { $jobs[$k] = $State.jobs[$k] }
    $payload = [ordered]@{ version = 1; jobs = $jobs }
    $json = $payload | ConvertTo-Json -Depth 8
    $utf8Bom = New-Object System.Text.UTF8Encoding $true
    [System.IO.File]::WriteAllText($Path, $json + "`n", $utf8Bom)
}

function Set-JobState {
    param([hashtable]$State, [string]$Id, [string]$Status, [hashtable]$Extra)
    $entry = [ordered]@{
        status     = $Status
        updated_at = (Get-Date).ToString('o')
    }
    if ($Extra) {
        foreach ($k in $Extra.Keys) { $entry[$k] = $Extra[$k] }
    }
    $State.jobs[$Id] = $entry
}

function Send-TelegramEncoded {
    param(
        [string]$NotifyScript,
        [string]$Type,
        [string]$Agent,
        [string]$JobIdValue,
        [string]$Summary,
        [string]$Result,
        [string]$NextAction
    )
    $parts = New-Object System.Collections.Generic.List[string]
    [void]$parts.Add("& `"$NotifyScript`"")
    [void]$parts.Add(("-Type '{0}'" -f (Escape-SingleQuoted $Type)))
    [void]$parts.Add(("-Agent '{0}'" -f (Escape-SingleQuoted $Agent)))
    [void]$parts.Add(("-JobId '{0}'" -f (Escape-SingleQuoted $JobIdValue)))
    [void]$parts.Add(("-Summary '{0}'" -f (Escape-SingleQuoted $Summary)))
    [void]$parts.Add(("-Result '{0}'" -f (Escape-SingleQuoted $Result)))
    [void]$parts.Add(("-NextAction '{0}'" -f (Escape-SingleQuoted $NextAction)))
    $cmd = ($parts -join ' ')
    $encoded = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($cmd))
    & powershell -NoProfile -ExecutionPolicy Bypass -EncodedCommand $encoded
    return $LASTEXITCODE
}

function Invoke-GammaExecutionTest {
    param([string]$Repo, [hashtable]$Meta)
    $checks = @()

    $rev = Invoke-Git -WorkDir $Repo -GitArgs @('rev-parse', 'HEAD')
    $revOk = ($rev.ExitCode -eq 0 -and -not [string]::IsNullOrWhiteSpace($rev.Output))
    $revDetail = if ($revOk) { [string]$rev.Output.Trim() } else { 'rev-parse failed' }
    $checks += [pscustomobject]@{ name = 'git_revision'; ok = [bool]$revOk; detail = $revDetail }

    $pathChecks = @(
        @{ name = 'repo_root_exists'; path = $Repo; detail = $Repo }
        @{ name = 'AGENT_RULES.md'; path = (Join-Path $Repo 'AGENT_RULES.md'); detail = 'present' }
        @{ name = 'agents/gamma-unreal.md'; path = (Join-Path $Repo 'agents\gamma-unreal.md'); detail = 'present' }
        @{ name = 'scripts/Receive-GitHubJobs.ps1'; path = (Join-Path $Repo 'scripts\Receive-GitHubJobs.ps1'); detail = 'present' }
        @{ name = 'scripts/Send-TelegramActionableNotification.ps1'; path = (Join-Path $Repo 'scripts\Send-TelegramActionableNotification.ps1'); detail = 'present' }
        @{ name = 'contracts/job-inbox-minimal.md'; path = (Join-Path $Repo 'contracts\job-inbox-minimal.md'); detail = 'present' }
        @{ name = 'contracts/gamma-execution-allowlist.md'; path = (Join-Path $Repo 'contracts\gamma-execution-allowlist.md'); detail = 'present' }
    )
    foreach ($pc in $pathChecks) {
        $exists = Test-Path -LiteralPath $pc.path
        $checks += [pscustomobject]@{ name = [string]$pc.name; ok = [bool]$exists; detail = [string]$pc.detail }
    }

    $checks += [pscustomobject]@{ name = 'no_job_body_eval'; ok = $true; detail = 'Job Markdown body was not executed as code' }

    $failed = @($checks | Where-Object { -not $_.ok })
    $allOk = ($failed.Count -eq 0)

    $result = New-Object PSObject
    Add-Member -InputObject $result -MemberType NoteProperty -Name 'Ok' -Value $allOk
    Add-Member -InputObject $result -MemberType NoteProperty -Name 'Checks' -Value $checks
    Add-Member -InputObject $result -MemberType NoteProperty -Name 'GitRevision' -Value $(if ($revOk) { $revDetail } else { '' })
    Add-Member -InputObject $result -MemberType NoteProperty -Name 'Performed' -Value @(
        'Read Job metadata (front matter only)'
        'Accept Job under allowlist gamma|gamma_execution_test'
        'Verify Pipeline Repository presence / git revision / agent docs / scripts'
    )
    return $result
}

function Write-ResultReport {
    param(
        [string]$Repo,
        [hashtable]$Meta,
        [string]$Status,
        [datetime]$Started,
        [datetime]$Completed,
        [object]$ExecResult,
        [string]$RejectReason
    )
    $id = $Meta.job_id
    $rel = "docs/reports/${id}_gamma-execution-result.md"
    $path = Join-Path $Repo $rel
    $dir = Split-Path -Parent $path
    if (-not (Test-Path -LiteralPath $dir)) {
        New-Item -ItemType Directory -Force -Path $dir | Out-Null
    }

    $sb = New-Object System.Text.StringBuilder
    [void]$sb.AppendLine("# Gamma Execution Result: $id")
    [void]$sb.AppendLine('')
    [void]$sb.AppendLine('``` yaml')
    [void]$sb.AppendLine("job_id: $id")
    [void]$sb.AppendLine(("target_agent: {0}" -f $Meta.target_agent))
    [void]$sb.AppendLine(("type: {0}" -f $Meta.type))
    [void]$sb.AppendLine("status: $Status")
    [void]$sb.AppendLine(("started_at: {0}" -f $Started.ToString('o')))
    [void]$sb.AppendLine(("completed_at: {0}" -f $Completed.ToString('o')))
    [void]$sb.AppendLine(("created_by: {0}" -f $Meta.created_by))
    [void]$sb.AppendLine('ue_changed: NO')
    [void]$sb.AppendLine('houdini_changed: NO')
    [void]$sb.AppendLine('```')
    [void]$sb.AppendLine('')
    [void]$sb.AppendLine('## Executed steps')
    [void]$sb.AppendLine('')
    if ($ExecResult -and $ExecResult.Performed) {
        foreach ($p in $ExecResult.Performed) { [void]$sb.AppendLine("- $p") }
    } else {
        [void]$sb.AppendLine('- (execution not started / rejected)')
    }
    if (-not [string]::IsNullOrWhiteSpace($RejectReason)) {
        [void]$sb.AppendLine('')
        [void]$sb.AppendLine("Reject/Failure reason: $RejectReason")
    }
    [void]$sb.AppendLine('')
    [void]$sb.AppendLine('## Validation results')
    [void]$sb.AppendLine('')
    if ($ExecResult -and $ExecResult.Checks) {
        [void]$sb.AppendLine('| Check | OK | Detail |')
        [void]$sb.AppendLine('|-------|----|--------|')
        foreach ($c in $ExecResult.Checks) {
            $ok = if ($c.ok) { 'YES' } else { 'NO' }
            $detail = [string]$c.detail
            $detail = $detail.Replace('|', '/')
            [void]$sb.AppendLine(('| `' + $c.name + '` | ' + $ok + ' | ' + $detail + ' |'))
        }
        if ($ExecResult.GitRevision) {
            [void]$sb.AppendLine('')
            [void]$sb.AppendLine(('Git revision at execution: `' + $ExecResult.GitRevision + '`'))
        }
    } else {
        [void]$sb.AppendLine('_No validation checks executed._')
    }
    [void]$sb.AppendLine('')
    [void]$sb.AppendLine('## Changed files')
    [void]$sb.AppendLine('')
    [void]$sb.AppendLine(('- ' + '`' + $rel + '`' + ' (this result Report)'))
    [void]$sb.AppendLine('')
    [void]$sb.AppendLine('## Risks')
    [void]$sb.AppendLine('')
    [void]$sb.AppendLine('- PoC allowlist is intentionally tiny (gamma_execution_test only).')
    [void]$sb.AppendLine('- This adapter does not start Cursor/Codex/UE Editor.')
    [void]$sb.AppendLine('')
    [void]$sb.AppendLine('## Next action')
    [void]$sb.AppendLine('')
    if ($Status -eq 'COMPLETED') {
        $nextOk = [string]::Concat([char]0x0043,[char]0x0068,[char]0x0061,[char]0x0074,[char]0x0047,[char]0x0050,[char]0x0054,[char]0x0020,[char]0x03B1,[char]0x3067,[char]0x672C,[char]0x0020,[char]0x0052,[char]0x0065,[char]0x0073,[char]0x0075,[char]0x006C,[char]0x0074,[char]0x0020,[char]0x0052,[char]0x0065,[char]0x0070,[char]0x006F,[char]0x0072,[char]0x0074,[char]0x0020,[char]0x3092,[char]0x78BA,[char]0x8A8D,[char]0x3057,[char]0x3001,[char]0x6B21,[char]0x0020,[char]0x004A,[char]0x006F,[char]0x0062,[char]0x0020,[char]0x3092,[char]0x5224,[char]0x65AD,[char]0x3057,[char]0x3066,[char]0x304F,[char]0x3060,[char]0x3055,[char]0x3044,[char]0x3002)
        [void]$sb.AppendLine($nextOk)
    } else {
        $nextFail = 'Alpha should review the failure reason, fix Job/allowlist, then re-issue. No automatic dangerous retry.'
        [void]$sb.AppendLine($nextFail)
    }
    [void]$sb.AppendLine('')

    $utf8 = New-Object System.Text.UTF8Encoding $false
    [System.IO.File]::WriteAllText($path, $sb.ToString(), $utf8)
    return $rel
}

function Resolve-JobContent {
    param([string]$Repo, [string]$RemoteName, [string]$BranchName, [string]$Id, [string]$FilePath, [bool]$DoFetch)
    if (-not [string]::IsNullOrWhiteSpace($FilePath)) {
        if (-not (Test-Path -LiteralPath $FilePath)) { throw "JobFile not found: $FilePath" }
        return (Read-Utf8File -Path $FilePath)
    }
    if ([string]::IsNullOrWhiteSpace($Id)) { throw 'JobId or JobFile is required.' }
    $ref = "$RemoteName/$BranchName"
    if ($DoFetch) {
        $fetch = Invoke-Git -WorkDir $Repo -GitArgs @('fetch', $RemoteName)
        if ($fetch.ExitCode -ne 0) { throw 'git fetch failed' }
        $merge = Invoke-Git -WorkDir $Repo -GitArgs @('merge', '--ff-only', $ref)
        if ($merge.ExitCode -eq 0) { Write-ExecLine 'GIT_FF_MERGE=OK' }
        else { Write-ExecLine 'GIT_FF_MERGE=SKIPPED' }
    }
    $spec = "${ref}:jobs/inbox/${Id}.md"
    $show = Get-GitShowUtf8 -WorkDir $Repo -Spec $spec
    if ($show.ExitCode -ne 0 -or [string]::IsNullOrWhiteSpace($show.Output)) {
        throw "Job not found on remote tip: jobs/inbox/$Id.md"
    }
    return $show.Output
}

function Test-Allowlist([hashtable]$Meta) {
    $key = ('{0}|{1}' -f $Meta.target_agent, $Meta.type)
    if (-not $script:AllowedHandlers.ContainsKey($key)) {
        return [pscustomobject]@{
            Ok = $false
            Reason = "REJECTED_NOT_ALLOWLISTED target_agent=$($Meta.target_agent) type=$($Meta.type)"
            Handler = $null
        }
    }
    return [pscustomobject]@{ Ok = $true; Reason = ''; Handler = $script:AllowedHandlers[$key] }
}

function Invoke-OneJob {
    param(
        [string]$Repo,
        [string]$Content,
        [bool]$DoCommit,
        [bool]$DoTelegram
    )
    $started = Get-Date
    $parsed = Get-FrontMatterMap -Content $Content
    $meta = @{
        job_id       = $(if ($parsed.Map['job_id']) { $parsed.Map['job_id'] } else { '' })
        created_at   = $(if ($parsed.Map['created_at']) { $parsed.Map['created_at'] } else { '' })
        created_by   = $(if ($parsed.Map['created_by']) { $parsed.Map['created_by'] } else { '' })
        target_agent = $(if ($parsed.Map['target_agent']) { $parsed.Map['target_agent'] } else { '' })
        type         = $(if ($parsed.Map['type']) { $parsed.Map['type'] } else { '' })
    }

    if ([string]::IsNullOrWhiteSpace($meta.job_id) -or
        [string]::IsNullOrWhiteSpace($meta.target_agent) -or
        [string]::IsNullOrWhiteSpace($meta.type)) {
        Write-ExecLine 'EXEC_RESULT=FAILED'
        Write-ExecLine 'REASON=INVALID_JOB_METADATA'
        return 1
    }

    $statePath = Get-ExecutionStatePath -Repo $Repo
    $state = Read-ExecutionState -Path $statePath
    Set-JobState -State $state -Id $meta.job_id -Status 'RECEIVED' -Extra @{ source = 'Invoke-GammaJob' }
    Save-ExecutionState -Path $statePath -State $state
    Write-ExecLine ("JOB_ID={0}" -f $meta.job_id)
    Write-ExecLine 'JOB_STATE=RECEIVED'

    $allow = Test-Allowlist -Meta $meta
    if (-not $allow.Ok) {
        Set-JobState -State $state -Id $meta.job_id -Status 'FAILED' -Extra @{ reason = $allow.Reason }
        Save-ExecutionState -Path $statePath -State $state
        $completed = Get-Date
        $rel = Write-ResultReport -Repo $Repo -Meta $meta -Status 'FAILED' -Started $started -Completed $completed -ExecResult $null -RejectReason $allow.Reason
        Write-ExecLine ("RESULT_REPORT={0}" -f $rel)
        Write-ExecLine 'EXEC_RESULT=FAILED'
        Write-ExecLine ("REASON={0}" -f $allow.Reason)
        if ($DoCommit) {
            $null = Invoke-Git -WorkDir $Repo -GitArgs @('add', '--', $rel)
            $msg = "Record failed gamma execution result for $($meta.job_id)."
            $null = Invoke-Git -WorkDir $Repo -GitArgs @('commit', '-m', $msg)
            $push = Invoke-Git -WorkDir $Repo -GitArgs @('push', 'origin', 'main')
            if ($push.ExitCode -ne 0) { Write-ExecLine 'GIT_PUSH=FAILED' } else { Write-ExecLine 'GIT_PUSH=OK' }
        }
        return 1
    }

    Set-JobState -State $state -Id $meta.job_id -Status 'EXECUTING' -Extra @{ handler = $allow.Handler }
    Save-ExecutionState -Path $statePath -State $state
    Write-ExecLine 'JOB_STATE=EXECUTING'

    $execResult = $null
    $status = 'FAILED'
    $failReason = ''
    try {
        if ($allow.Handler -eq 'Invoke-GammaExecutionTest') {
            $execResult = Invoke-GammaExecutionTest -Repo $Repo -Meta $meta
            if ($execResult.Ok) { $status = 'COMPLETED' }
            else {
                $status = 'FAILED'
                $failReason = 'VALIDATION_CHECKS_FAILED'
            }
        } else {
            $status = 'FAILED'
            $failReason = 'INTERNAL_HANDLER_NOT_MAPPED'
        }
    }
    catch {
        $status = 'FAILED'
        $failReason = ('HANDLER_EXCEPTION: ' + $_.Exception.Message)
    }

    $completed = Get-Date
    Set-JobState -State $state -Id $meta.job_id -Status $status -Extra @{ reason = $failReason }
    Save-ExecutionState -Path $statePath -State $state
    Write-ExecLine ("JOB_STATE={0}" -f $status)

    $rel = Write-ResultReport -Repo $Repo -Meta $meta -Status $status -Started $started -Completed $completed -ExecResult $execResult -RejectReason $failReason
    Write-ExecLine ("RESULT_REPORT={0}" -f $rel)

    if ($DoCommit) {
        $null = Invoke-Git -WorkDir $Repo -GitArgs @('add', '--', $rel)
        $msg = if ($status -eq 'COMPLETED') {
            "Record gamma execution result for $($meta.job_id)."
        } else {
            "Record failed gamma execution result for $($meta.job_id)."
        }
        $c = Invoke-Git -WorkDir $Repo -GitArgs @('commit', '-m', $msg)
        if ($c.ExitCode -ne 0) {
            Write-ExecLine 'GIT_COMMIT=FAILED'
            Write-ExecLine 'EXEC_RESULT=FAILED'
            return 1
        }
        Write-ExecLine 'GIT_COMMIT=OK'
        $push = Invoke-Git -WorkDir $Repo -GitArgs @('push', 'origin', 'main')
        if ($push.ExitCode -ne 0) {
            Write-ExecLine 'GIT_PUSH=FAILED'
            Write-ExecLine 'EXEC_RESULT=FAILED'
            return 1
        }
        Write-ExecLine 'GIT_PUSH=OK'
    }

    $notifyFailed = $false
    if ($DoTelegram -and $status -eq 'COMPLETED') {
        $notifyScript = Join-Path $Repo 'scripts\Send-TelegramActionableNotification.ps1'
        $summary = [string]::Concat(
            [char]0x03B3, ' execution test ',
            [char]0x304C, [char]0x5B8C, [char]0x4E86, [char]0x3057, [char]0x307E, [char]0x3057, [char]0x305F, [char]0x3002,
            "`n",
            'Report ',
            [char]0x3092, ' GitHub ',
            [char]0x3078, [char]0x4FDD, [char]0x5B58, [char]0x3057, [char]0x307E, [char]0x3057, [char]0x305F, [char]0x3002
        )
        $result = [string]::Concat(
            'status: COMPLETED', "`n",
            'report: ', $rel, "`n",
            [char]0x3053, [char]0x308C, [char]0x306F, [char]0x30C6, [char]0x30B9, [char]0x30C8, [char]0x3067, [char]0x3042, [char]0x308A, [char]0x3001, "`n",
            [char]0x0074, [char]0x0068, [char]0x0065, [char]0x0020, [char]0x006F, [char]0x0077, [char]0x006E, [char]0x0065, [char]0x0072, [char]0x0027, [char]0x0073, [char]0x0020, [char]0x0070, [char]0x0072, [char]0x006F, [char]0x006A, [char]0x0065, [char]0x0063, [char]0x0074, [char]0x0073, [char]0x0020,
            [char]0x306F, [char]0x5909, [char]0x66F4, [char]0x3057, [char]0x3066, [char]0x3044, [char]0x307E, [char]0x305B, [char]0x3093, [char]0x3002
        )
        $next = [string]::Concat(
            'ChatGPT ', [char]0x03B1, ' ',
            [char]0x3067, [char]0x7D50, [char]0x679C, [char]0x3092, [char]0x78BA, [char]0x8A8D, [char]0x3057, [char]0x3066, [char]0x304F, [char]0x3060, [char]0x3055, [char]0x3044, [char]0x3002
        )
        $code = Send-TelegramEncoded -NotifyScript $notifyScript -Type 'NEEDS_ALPHA' -Agent 'γ / Pipeline' -JobIdValue $meta.job_id -Summary $summary -Result $result -NextAction $next
        if ($code -ne 0) {
            Write-ExecLine 'NOTIFICATION_DELIVERY=FAILED'
            $notifyFailed = $true
        } else {
            Write-ExecLine 'NOTIFICATION_DELIVERY=OK'
        }
    }

    if ($status -ne 'COMPLETED') {
        Write-ExecLine 'EXEC_RESULT=FAILED'
        return 1
    }
    Write-ExecLine 'EXEC_RESULT=COMPLETED'
    if ($notifyFailed) { return 2 }
    return 0
}

function New-FixtureJob([string]$Path, [string]$Id, [string]$Agent, [string]$Type, [string]$Summary) {
    $utf8 = New-Object System.Text.UTF8Encoding $false
    $body = @(
        '---'
        "job_id: $Id"
        'created_at: 2026-10-02T13:00:00+09:00'
        'created_by: local_validation'
        "target_agent: $Agent"
        "type: $Type"
        '---'
        ''
        '# Summary'
        ''
        $Summary
        ''
        '# Action'
        ''
        'Do not execute UE work.'
        ''
    ) -join "`n"
    [System.IO.File]::WriteAllText($Path, $body, $utf8)
}

function Invoke-LocalValidationSuite([string]$Repo) {
    Write-ExecLine 'LOCAL_VALIDATION=START'
    $fix = Join-Path $Repo '.pipeline-local\fixtures'
    if (-not (Test-Path -LiteralPath $fix)) { New-Item -ItemType Directory -Force -Path $fix | Out-Null }

    $okJob = Join-Path $fix 'LOCAL-GAMMA-OK.md'
    $badType = Join-Path $fix 'LOCAL-GAMMA-BADTYPE.md'
    $badAgent = Join-Path $fix 'LOCAL-GAMMA-BADAGENT.md'
    New-FixtureJob -Path $okJob -Id 'LOCAL-GAMMA-OK' -Agent 'gamma' -Type 'gamma_execution_test' -Summary 'Local allowlist validation fixture.'
    New-FixtureJob -Path $badType -Id 'LOCAL-GAMMA-BADTYPE' -Agent 'gamma' -Type 'totally_unknown_type' -Summary 'Must be rejected.'
    New-FixtureJob -Path $badAgent -Id 'LOCAL-GAMMA-BADAGENT' -Agent 'beta' -Type 'gamma_execution_test' -Summary 'Must be rejected.'

    $codeOk = Invoke-OneJob -Repo $Repo -Content (Read-Utf8File $okJob) -DoCommit:$false -DoTelegram:$false
    $codeBadType = Invoke-OneJob -Repo $Repo -Content (Read-Utf8File $badType) -DoCommit:$false -DoTelegram:$false
    $codeBadAgent = Invoke-OneJob -Repo $Repo -Content (Read-Utf8File $badAgent) -DoCommit:$false -DoTelegram:$false

    $pass = ($codeOk -eq 0 -and $codeBadType -eq 1 -and $codeBadAgent -eq 1)
    Write-ExecLine ("VALIDATION_OK_JOB_EXIT={0}" -f $codeOk)
    Write-ExecLine ("VALIDATION_BADTYPE_EXIT={0}" -f $codeBadType)
    Write-ExecLine ("VALIDATION_BADAGENT_EXIT={0}" -f $codeBadAgent)

    foreach ($id in @('LOCAL-GAMMA-OK','LOCAL-GAMMA-BADTYPE','LOCAL-GAMMA-BADAGENT')) {
        $rp = Join-Path $Repo ("docs\reports\${id}_gamma-execution-result.md")
        if (Test-Path -LiteralPath $rp) { Remove-Item -Force -LiteralPath $rp }
    }
    if (Test-Path -LiteralPath $fix) { Remove-Item -Recurse -Force -LiteralPath $fix }
    $statePath = Get-ExecutionStatePath -Repo $Repo
    if (Test-Path -LiteralPath $statePath) {
        $st = Read-ExecutionState -Path $statePath
        foreach ($id in @('LOCAL-GAMMA-OK','LOCAL-GAMMA-BADTYPE','LOCAL-GAMMA-BADAGENT')) {
            if ($st.jobs.ContainsKey($id)) { $st.jobs.Remove($id) }
        }
        Save-ExecutionState -Path $statePath -State $st
    }

    if ($pass) {
        Write-ExecLine 'LOCAL_VALIDATION=PASS'
        return 0
    }
    Write-ExecLine 'LOCAL_VALIDATION=FAIL'
    return 1
}

try {
    $repo = Get-RepoRoot -Hint $RepoRoot
    Write-ExecLine ("EXEC_REPO={0}" -f $repo)
    Write-ExecLine 'EXEC_MODE=ONE_SHOT_ALLOWLIST'
    Write-ExecLine 'SECURITY=NO_JOB_BODY_EVAL'

    if ($LocalValidation) {
        $code = Invoke-LocalValidationSuite -Repo $repo
        exit $code
    }

    $doFetch = (-not $SkipFetch) -and [string]::IsNullOrWhiteSpace($JobFile)
    $content = Resolve-JobContent -Repo $repo -RemoteName $Remote -BranchName $Branch -Id $JobId -FilePath $JobFile -DoFetch:$doFetch
    $code = Invoke-OneJob -Repo $repo -Content $content -DoCommit:(-not $SkipCommit) -DoTelegram:(-not $SkipTelegram)
    exit $code
}
catch {
    Write-ExecLine 'EXEC_RESULT=FAILED'
    Write-ExecLine 'REASON=SCRIPT_ERROR'
    Write-ExecLine ("DETAIL={0}" -f $_.Exception.Message)
    exit 1
}
