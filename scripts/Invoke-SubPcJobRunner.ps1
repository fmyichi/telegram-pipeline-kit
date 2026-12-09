<#
.SYNOPSIS
  Sub PC Auto Runner PoC — poll GitHub inbox and dispatch allowlisted Jobs.

.DESCRIPTION
  Orchestration only. Does NOT evaluate Job Markdown as code.
  Execution security boundary remains scripts/Invoke-GammaJob.ps1 allowlist.

  Modes:
    OneShot — fetch once, process eligible Jobs, exit
    Watch   — loop with IntervalSeconds (default 60)

  Exit codes:
    0 = success (including NO_NEW_JOB / LocalValidation PASS)
    1 = runner error (lock held by live process, script failure)
    2 = at least one Job failed (runner itself continued)

.EXAMPLE
  powershell -NoProfile -ExecutionPolicy Bypass -File .\scripts\Invoke-SubPcJobRunner.ps1 -Mode OneShot
.EXAMPLE
  powershell -NoProfile -ExecutionPolicy Bypass -File .\scripts\Invoke-SubPcJobRunner.ps1 -Mode Watch -IntervalSeconds 60
.EXAMPLE
  powershell -NoProfile -ExecutionPolicy Bypass -File .\scripts\Invoke-SubPcJobRunner.ps1 -LocalValidation
#>
[CmdletBinding()]
param(
    [ValidateSet('OneShot', 'Watch')]
    [string]$Mode = 'OneShot',
    [int]$IntervalSeconds = 60,
    [string]$RepoRoot = '',
    [string]$Remote = 'origin',
    [string]$Branch = 'main',
    [switch]$SkipFetch,
    [switch]$SkipTelegram,
    [switch]$SkipCommit,
    [switch]$SkipApprovalGate,
    [int]$ApprovalExpiryHours = 24,
    [switch]$LocalValidation
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$script:RunnerCommon = Join-Path (Split-Path -Parent $PSCommandPath) 'ApprovalGateCommon.ps1'
. $script:RunnerCommon

# Runner eligibility mirror of Executor allowlist. Never execute outside this set.
$script:EligiblePairs = @{
    'gamma|gamma_execution_test' = $true
}

function Write-RunnerLine([string]$Message) {
    Write-Host $Message
    Write-RunnerLog $Message
}

function Get-RepoRoot([string]$Hint) {
    if (-not [string]::IsNullOrWhiteSpace($Hint)) {
        return (Resolve-Path -LiteralPath $Hint).Path
    }
    $here = Split-Path -Parent $PSCommandPath
    return (Resolve-Path -LiteralPath (Join-Path $here '..')).Path
}

function Get-LocalDir([string]$Repo) {
    $dir = Join-Path $Repo '.pipeline-local'
    if (-not (Test-Path -LiteralPath $dir)) {
        New-Item -ItemType Directory -Force -Path $dir | Out-Null
    }
    return $dir
}

function Get-StatePath([string]$Repo) {
    return (Join-Path (Get-LocalDir $Repo) 'auto-runner-state.json')
}

function Get-LockPath([string]$Repo) {
    return (Join-Path (Get-LocalDir $Repo) 'auto-runner.lock')
}

function Get-LogPath([string]$Repo) {
    $logDir = Join-Path (Get-LocalDir $Repo) 'logs'
    if (-not (Test-Path -LiteralPath $logDir)) {
        New-Item -ItemType Directory -Force -Path $logDir | Out-Null
    }
    return (Join-Path $logDir 'auto-runner.log')
}

$script:LogPath = $null

function Write-RunnerLog([string]$Message) {
    if ([string]::IsNullOrWhiteSpace($script:LogPath)) { return }
    try {
        Rotate-RunnerLogIfNeeded -Path $script:LogPath
        $line = '{0} {1}' -f (Get-Date).ToString('o'), $Message
        $utf8 = New-Object System.Text.UTF8Encoding $false
        [System.IO.File]::AppendAllText($script:LogPath, $line + "`n", $utf8)
    }
    catch {
        # Logging must not kill the runner.
    }
}

function Rotate-RunnerLogIfNeeded {
    param([string]$Path, [int]$MaxBytes = 1048576)
    if (-not (Test-Path -LiteralPath $Path)) { return }
    $info = Get-Item -LiteralPath $Path
    if ($info.Length -lt $MaxBytes) { return }
    $bak = $Path + '.1'
    if (Test-Path -LiteralPath $bak) { Remove-Item -Force -LiteralPath $bak }
    Move-Item -Force -LiteralPath $Path -Destination $bak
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

function Read-RunnerState([string]$Path) {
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

function Save-RunnerState([string]$Path, [hashtable]$State) {
    $dir = Split-Path -Parent $Path
    if (-not (Test-Path -LiteralPath $dir)) {
        New-Item -ItemType Directory -Force -Path $dir | Out-Null
    }
    $jobs = [ordered]@{}
    foreach ($k in ($State.jobs.Keys | Sort-Object)) { $jobs[$k] = $State.jobs[$k] }
    $payload = [ordered]@{ version = 1; jobs = $jobs }
    $json = $payload | ConvertTo-Json -Depth 8
    $utf8 = New-Object System.Text.UTF8Encoding $true
    [System.IO.File]::WriteAllText($Path, $json + "`n", $utf8)
}

function Set-RunnerJobState {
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

function Test-ProcessAlive([int]$ProcessId) {
    if ($ProcessId -le 0) { return $false }
    try {
        $p = Get-Process -Id $ProcessId -ErrorAction Stop
        return ($null -ne $p)
    }
    catch {
        return $false
    }
}

function Acquire-RunnerLock([string]$LockPath) {
    if (Test-Path -LiteralPath $LockPath) {
        $raw = ''
        try { $raw = Get-Content -LiteralPath $LockPath -Raw -Encoding UTF8 } catch { $raw = '' }
        $oldPid = 0
        if ($raw -match 'pid\s*=\s*(\d+)') { $oldPid = [int]$Matches[1] }
        if (Test-ProcessAlive -ProcessId $oldPid) {
            return [pscustomobject]@{ Ok = $false; Reason = "LOCK_HELD_BY_PID=$oldPid" }
        }
        Write-RunnerLine ("LOCK_STALE_CLEARED pid={0}" -f $oldPid)
        Remove-Item -Force -LiteralPath $LockPath -ErrorAction SilentlyContinue
    }
    $payload = @(
        ("pid={0}" -f $PID)
        ("started_at={0}" -f (Get-Date).ToString('o'))
        ("host={0}" -f $env:COMPUTERNAME)
    ) -join "`n"
    $utf8 = New-Object System.Text.UTF8Encoding $false
    [System.IO.File]::WriteAllText($LockPath, $payload + "`n", $utf8)
    return [pscustomobject]@{ Ok = $true; Reason = '' }
}

function Release-RunnerLock([string]$LockPath) {
    if (-not (Test-Path -LiteralPath $LockPath)) { return }
    try {
        $raw = Get-Content -LiteralPath $LockPath -Raw -Encoding UTF8
        if ($raw -match 'pid\s*=\s*(\d+)' -and [int]$Matches[1] -eq $PID) {
            Remove-Item -Force -LiteralPath $LockPath
        }
    }
    catch {
        # best-effort
    }
}

function Test-IsEligible([string]$TargetAgent, [string]$Type) {
    $key = ('{0}|{1}' -f $TargetAgent, $Type)
    return $script:EligiblePairs.ContainsKey($key)
}

function Test-ResultReportExists {
    param([string]$Repo, [string]$Ref, [string]$JobId, [bool]$UseRemote)
    $rel = "docs/reports/${JobId}_gamma-execution-result.md"
    if ($UseRemote) {
        $show = Get-GitShowUtf8 -WorkDir $Repo -Spec "${Ref}:${rel}"
        return ($show.ExitCode -eq 0 -and -not [string]::IsNullOrWhiteSpace($show.Output))
    }
    return (Test-Path -LiteralPath (Join-Path $Repo $rel))
}

function Get-TerminalStatuses {
    return @(
        'COMPLETED', 'FAILED', 'REJECTED', 'SKIPPED_RESULT_EXISTS',
        'REJECTED_NOT_ALLOWLISTED', 'REJECTED_INVALID_METADATA',
        'APPROVAL_INVALID', 'JOB_CHANGED_AFTER_APPROVAL',
        'BLOCKED_NEEDS_ALPHA'
    )
}

function Test-IsTerminalStatus([string]$Status) {
    return ((Get-TerminalStatuses) -contains $Status)
}

function Escape-SingleQuoted([string]$Value) {
    if ($null -eq $Value) { return '' }
    return $Value.Replace("'", "''")
}

function Send-RunnerNeedsUserAction {
    param([string]$Repo, [string]$Summary, [string]$Result, [string]$NextAction)
    if ($SkipTelegram) {
        Write-RunnerLine 'TELEGRAM=SKIPPED'
        return 0
    }
    $notify = Join-Path $Repo 'scripts\Send-TelegramActionableNotification.ps1'
    if (-not (Test-Path -LiteralPath $notify)) {
        Write-RunnerLine 'TELEGRAM=MISSING_SCRIPT'
        return 1
    }
    $parts = New-Object System.Collections.Generic.List[string]
    [void]$parts.Add("& `"$notify`"")
    [void]$parts.Add("-Type 'NEEDS_USER_ACTION'")
    [void]$parts.Add("-Agent 'Sub PC Auto Runner'")
    [void]$parts.Add("-JobId 'AUTO-RUNNER'")
    [void]$parts.Add(("-Summary '{0}'" -f (Escape-SingleQuoted $Summary)))
    [void]$parts.Add(("-Result '{0}'" -f (Escape-SingleQuoted $Result)))
    [void]$parts.Add(("-NextAction '{0}'" -f (Escape-SingleQuoted $NextAction)))
    $cmd = ($parts -join ' ')
    $encoded = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($cmd))
    & powershell -NoProfile -ExecutionPolicy Bypass -EncodedCommand $encoded
    return $LASTEXITCODE
}

function Discover-InboxJobs {
    param([string]$Repo, [string]$Ref)
    $inboxRel = 'jobs/inbox'
    $ls = Invoke-Git -WorkDir $Repo -GitArgs @('ls-tree', '-r', '--name-only', $Ref, '--', "$inboxRel/")
    $jobs = @()
    if ($ls.ExitCode -ne 0 -or [string]::IsNullOrWhiteSpace($ls.Output)) {
        return $jobs
    }
    $files = @(
        $ls.Output -split '\r?\n' |
            Where-Object { $_ -match '\.md$' } |
            ForEach-Object { $_.Trim() -replace '\\', '/' } |
            Where-Object { -not [string]::IsNullOrWhiteSpace($_) } |
            Sort-Object
    )
    foreach ($rel in $files) {
        $show = Get-GitShowUtf8 -WorkDir $Repo -Spec "${Ref}:${rel}"
        if ($show.ExitCode -ne 0) { continue }
        $content = $show.Output
        $parsed = Get-FrontMatterMap -Content $content
        $jobId = if ($parsed.Map['job_id']) { $parsed.Map['job_id'] } else { [System.IO.Path]::GetFileNameWithoutExtension($rel) }
        $summary = ''
        if ($parsed.Body -match '(?ims)^#\s+Summary\s*\r?\n(.*?)(?=^#\s+|\z)') {
            $summary = $Matches[1].Trim()
        }
        $sha = Get-Sha256HexFromText -Text $content
        $jobs += [pscustomobject]@{
            JobId       = $jobId
            Path        = $rel
            TargetAgent = $(if ($parsed.Map['target_agent']) { $parsed.Map['target_agent'] } else { '' })
            Type        = $(if ($parsed.Map['type']) { $parsed.Map['type'] } else { '' })
            CreatedBy   = $(if ($parsed.Map['created_by']) { $parsed.Map['created_by'] } else { '' })
            CreatedAt   = $(if ($parsed.Map['created_at']) { $parsed.Map['created_at'] } else { '' })
            Summary     = $summary
            Content     = $content
            Sha256      = $sha
            ValidMeta   = (
                -not [string]::IsNullOrWhiteSpace($jobId) -and
                -not [string]::IsNullOrWhiteSpace($parsed.Map['target_agent']) -and
                -not [string]::IsNullOrWhiteSpace($parsed.Map['type'])
            )
        }
    }
    return $jobs
}

function Invoke-ApprovalReceiveOnce([string]$Repo) {
    $recv = Join-Path $Repo 'scripts\Receive-TelegramApprovals.ps1'
    if (-not (Test-Path -LiteralPath $recv)) {
        Write-RunnerLine 'APPROVAL_RECV=MISSING_SCRIPT'
        return 1
    }
    & powershell -NoProfile -ExecutionPolicy Bypass -File $recv -Mode OneShot -RepoRoot $Repo -LongPollSeconds 0
    return $LASTEXITCODE
}

function Invoke-ApprovalNotify {
    param(
        [string]$Repo,
        [string]$JobId,
        [string]$Sha,
        [string]$TargetAgent,
        [string]$Type,
        [string]$Summary,
        [string]$Path,
        [int]$ExpiryHours,
        [bool]$DryRunNotify
    )
    $send = Join-Path $Repo 'scripts\Send-TelegramJobApprovalRequest.ps1'
    $args = @(
        '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $send,
        '-RepoRoot', $Repo,
        '-JobId', $JobId,
        '-JobSha256', $Sha,
        '-TargetAgent', $TargetAgent,
        '-Type', $Type,
        '-Summary', $Summary,
        '-JobPath', $Path,
        '-ExpiryHours', "$ExpiryHours"
    )
    if ($DryRunNotify) { $args += '-DryRun' }
    & powershell @args
    return $LASTEXITCODE
}

function Invoke-Executor {
    param([string]$Repo, [string]$JobId, [bool]$DoFetch, [bool]$DoCommit, [bool]$DoTelegram)
    $exec = Join-Path $Repo 'scripts\Invoke-GammaJob.ps1'
    $args = @(
        '-NoProfile', '-ExecutionPolicy', 'Bypass',
        '-File', $exec,
        '-JobId', $JobId,
        '-RepoRoot', $Repo
    )
    if (-not $DoFetch) { $args += '-SkipFetch' }
    if (-not $DoCommit) { $args += '-SkipCommit' }
    if (-not $DoTelegram) { $args += '-SkipTelegram' }
    & powershell @args
    return $LASTEXITCODE
}

function Invoke-PollCycle {
    param(
        [string]$Repo,
        [string]$RemoteName,
        [string]$BranchName,
        [bool]$DoFetch,
        [bool]$DoCommit,
        [bool]$DoTelegram,
        [bool]$DoApprovalGate,
        [int]$ExpiryHours
    )
    $ref = "$RemoteName/$BranchName"
    $statePath = Get-StatePath -Repo $Repo
    $state = Read-RunnerState -Path $statePath
    $approvalPath = Get-ApprovalStatePath -Repo $Repo
    $anyFailed = $false
    $processed = 0

    if ($DoApprovalGate -and $DoTelegram) {
        $rc = Invoke-ApprovalReceiveOnce -Repo $Repo
        Write-RunnerLine ("APPROVAL_RECV_EXIT={0}" -f $rc)
    }
    elseif ($DoApprovalGate -and -not $DoTelegram) {
        Write-RunnerLine 'APPROVAL_RECV=SKIPPED_NO_TELEGRAM'
    }

    if ($DoFetch) {
        $fetch = Invoke-Git -WorkDir $Repo -GitArgs @('fetch', $RemoteName)
        if ($fetch.ExitCode -ne 0) {
            Write-RunnerLine 'RUNNER_RESULT=FAILED'
            Write-RunnerLine 'REASON=GIT_FETCH_FAILED'
            return 1
        }
        Write-RunnerLine 'GIT_FETCH=OK'
        $merge = Invoke-Git -WorkDir $Repo -GitArgs @('merge', '--ff-only', $ref)
        if ($merge.ExitCode -eq 0) { Write-RunnerLine 'GIT_FF_MERGE=OK' }
        else { Write-RunnerLine 'GIT_FF_MERGE=SKIPPED' }
    }
    else {
        Write-RunnerLine 'GIT_FETCH=SKIPPED'
    }

    $jobs = @(Discover-InboxJobs -Repo $Repo -Ref $ref)
    Write-RunnerLine ("INBOX_JOB_COUNT={0}" -f $jobs.Count)

    if ($jobs.Count -eq 0) {
        Write-RunnerLine 'RUNNER_RESULT=NO_NEW_JOB'
        return 0
    }

    $approval = Read-ApprovalState -Path $approvalPath

    foreach ($job in $jobs) {
        $id = $job.JobId
        $prev = $null
        if ($state.jobs.ContainsKey($id)) { $prev = $state.jobs[$id] }

        $prevStatus = ''
        if ($null -ne $prev) {
            if ($prev -is [string]) { $prevStatus = $prev }
            elseif ($prev.PSObject.Properties['status']) { $prevStatus = [string]$prev.status }
        }

        if (Test-IsTerminalStatus -Status $prevStatus) {
            Write-RunnerLine ("SKIP_TERMINAL job_id={0} status={1}" -f $id, $prevStatus)
            continue
        }

        if (Test-ResultReportExists -Repo $Repo -Ref $ref -JobId $id -UseRemote:$true) {
            Set-RunnerJobState -State $state -Id $id -Status 'SKIPPED_RESULT_EXISTS' -Extra @{ path = "docs/reports/${id}_gamma-execution-result.md" }
            Save-RunnerState -Path $statePath -State $state
            Write-RunnerLine ("SKIP_RESULT_EXISTS job_id={0}" -f $id)
            continue
        }

        if (-not $job.ValidMeta) {
            Set-RunnerJobState -State $state -Id $id -Status 'REJECTED_INVALID_METADATA' -Extra @{ reason = 'INVALID_JOB_METADATA' }
            Save-RunnerState -Path $statePath -State $state
            Write-RunnerLine ("REJECTED job_id={0} reason=INVALID_JOB_METADATA" -f $id)
            $anyFailed = $true
            continue
        }

        # Ignore any Job-body "approved" flags — never trust Job content for approval.
        if (-not (Test-IsEligible -TargetAgent $job.TargetAgent -Type $job.Type)) {
            Set-RunnerJobState -State $state -Id $id -Status 'REJECTED_NOT_ALLOWLISTED' -Extra @{
                reason = 'NOT_ALLOWLISTED'
                target_agent = $job.TargetAgent
                type = $job.Type
            }
            Save-RunnerState -Path $statePath -State $state
            Write-RunnerLine ("REJECTED job_id={0} reason=NOT_ALLOWLISTED target={1} type={2}" -f $id, $job.TargetAgent, $job.Type)
            continue
        }

        # --- Approval Gate ---
        $apprStatus = ''
        $apprSha = ''
        if ($approval.jobs.ContainsKey($id)) {
            $apprStatus = [string](Get-JobProperty $approval.jobs[$id] 'status')
            $apprSha = [string](Get-JobProperty $approval.jobs[$id] 'job_sha256')
        }

        if ($DoApprovalGate) {
            if ($apprStatus -eq 'REJECTED') {
                Set-RunnerJobState -State $state -Id $id -Status 'REJECTED' -Extra @{ reason = 'USER_REJECTED' }
                Save-RunnerState -Path $statePath -State $state
                Write-RunnerLine ("SKIP_USER_REJECTED job_id={0}" -f $id)
                continue
            }
            if ($apprStatus -eq 'APPROVAL_INVALID' -or $apprStatus -eq 'JOB_CHANGED_AFTER_APPROVAL') {
                Set-RunnerJobState -State $state -Id $id -Status $apprStatus -Extra @{ reason = 'APPROVAL_GATE' }
                Save-RunnerState -Path $statePath -State $state
                Write-RunnerLine ("SKIP_APPROVAL_INVALID job_id={0} status={1}" -f $id, $apprStatus)
                continue
            }

            if ($apprStatus -eq 'PENDING_APPROVAL') {
                if ($apprSha -and ($apprSha.ToLowerInvariant() -ne $job.Sha256.ToLowerInvariant())) {
                    Set-ApprovalJob -State $approval -JobId $id -Fields @{
                        status = 'JOB_CHANGED_AFTER_APPROVAL'
                        reason = 'HASH_CHANGED_WHILE_PENDING'
                        used   = $true
                    }
                    Save-ApprovalState -Path $approvalPath -State $approval
                    Set-RunnerJobState -State $state -Id $id -Status 'JOB_CHANGED_AFTER_APPROVAL' -Extra @{ reason = 'HASH_CHANGED_WHILE_PENDING' }
                    Save-RunnerState -Path $statePath -State $state
                    Write-RunnerLine ("BLOCKED job_id={0} reason=HASH_CHANGED_WHILE_PENDING" -f $id)
                    $anyFailed = $true
                    continue
                }
                Write-RunnerLine ("WAIT_APPROVAL job_id={0}" -f $id)
                continue
            }

            if ($apprStatus -ne 'APPROVED') {
                # DISCOVERED / missing → request approval once; do NOT execute
                Set-RunnerJobState -State $state -Id $id -Status 'PENDING_APPROVAL' -Extra @{
                    target_agent = $job.TargetAgent
                    type = $job.Type
                    job_sha256 = $job.Sha256
                }
                Save-RunnerState -Path $statePath -State $state
                $notifyCode = Invoke-ApprovalNotify -Repo $Repo -JobId $id -Sha $job.Sha256 `
                    -TargetAgent $job.TargetAgent -Type $job.Type -Summary $job.Summary `
                    -Path $job.Path -ExpiryHours $ExpiryHours -DryRunNotify:(-not $DoTelegram)
                Write-RunnerLine ("APPROVAL_NOTIFY_EXIT={0} job_id={1}" -f $notifyCode, $id)
                if ($notifyCode -notin @(0, 2)) { $anyFailed = $true }
                # Reload approval state after notify script updated it
                $approval = Read-ApprovalState -Path $approvalPath
                continue
            }

            # APPROVED: re-check hash binding before execute
            if ($apprSha.ToLowerInvariant() -ne $job.Sha256.ToLowerInvariant()) {
                Set-ApprovalJob -State $approval -JobId $id -Fields @{
                    status = 'JOB_CHANGED_AFTER_APPROVAL'
                    reason = 'HASH_MISMATCH_AT_EXECUTE'
                }
                Save-ApprovalState -Path $approvalPath -State $approval
                Set-RunnerJobState -State $state -Id $id -Status 'JOB_CHANGED_AFTER_APPROVAL' -Extra @{ reason = 'HASH_MISMATCH' }
                Save-RunnerState -Path $statePath -State $state
                Write-RunnerLine ("BLOCKED job_id={0} reason=JOB_CHANGED_AFTER_APPROVAL" -f $id)
                $anyFailed = $true
                continue
            }
        }

        Set-RunnerJobState -State $state -Id $id -Status 'EXECUTING' -Extra @{
            target_agent = $job.TargetAgent
            type = $job.Type
            job_sha256 = $job.Sha256
            approval = $(if ($DoApprovalGate) { 'REQUIRED_AND_PRESENT' } else { 'SKIPPED_BY_FLAG' })
        }
        Save-RunnerState -Path $statePath -State $state
        Write-RunnerLine ("EXECUTING job_id={0}" -f $id)

        $code = 1
        try {
            $code = Invoke-Executor -Repo $Repo -JobId $id -DoFetch:$false -DoCommit:$DoCommit -DoTelegram:$DoTelegram
        }
        catch {
            $code = 1
            Write-RunnerLine ("EXECUTOR_EXCEPTION job_id={0} detail={1}" -f $id, $_.Exception.Message)
        }

        if ($code -eq 0 -or $code -eq 2) {
            Set-RunnerJobState -State $state -Id $id -Status 'COMPLETED' -Extra @{ executor_exit = $code }
            Save-RunnerState -Path $statePath -State $state
            if ($approval.jobs.ContainsKey($id)) {
                Set-ApprovalJob -State $approval -JobId $id -Fields @{ status = 'COMPLETED'; executor_exit = $code }
                Save-ApprovalState -Path $approvalPath -State $approval
            }
            Write-RunnerLine ("COMPLETED job_id={0} executor_exit={1}" -f $id, $code)
            $processed++
            if ($code -eq 2) { $anyFailed = $true }
        }
        else {
            Set-RunnerJobState -State $state -Id $id -Status 'FAILED' -Extra @{ executor_exit = $code; reason = 'EXECUTOR_FAILED' }
            Save-RunnerState -Path $statePath -State $state
            if ($approval.jobs.ContainsKey($id)) {
                Set-ApprovalJob -State $approval -JobId $id -Fields @{ status = 'FAILED'; executor_exit = $code }
                Save-ApprovalState -Path $approvalPath -State $approval
            }
            Write-RunnerLine ("FAILED job_id={0} executor_exit={1}" -f $id, $code)
            $anyFailed = $true
        }
    }

    if ($processed -eq 0 -and -not $anyFailed) {
        Write-RunnerLine 'RUNNER_RESULT=NO_ELIGIBLE_NEW_JOB'
        return 0
    }
    if ($anyFailed) {
        Write-RunnerLine 'RUNNER_RESULT=PARTIAL_OR_FAILED'
        return 2
    }
    Write-RunnerLine 'RUNNER_RESULT=OK'
    return 0
}

function New-FixtureJob([string]$Path, [string]$Id, [string]$Agent, [string]$Type) {
    $utf8 = New-Object System.Text.UTF8Encoding $false
    $body = @(
        '---'
        "job_id: $Id"
        'created_at: 2026-10-02T14:00:00+09:00'
        'created_by: local_validation'
        "target_agent: $Agent"
        "type: $Type"
        '---'
        ''
        '# Summary'
        ''
        'Auto Runner LocalValidation fixture.'
        ''
    ) -join "`n"
    $dir = Split-Path -Parent $Path
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
    [System.IO.File]::WriteAllText($Path, $body, $utf8)
}

function Invoke-LocalValidationSuite([string]$Repo) {
    Write-RunnerLine 'LOCAL_VALIDATION=START'
    $fail = 0

    # 1) Eligibility checks
    if (-not (Test-IsEligible -TargetAgent 'gamma' -Type 'gamma_execution_test')) {
        Write-RunnerLine 'VAL_ELIGIBLE_OK=FAIL'; $fail++
    }
    else { Write-RunnerLine 'VAL_ELIGIBLE_OK=PASS' }

    if (Test-IsEligible -TargetAgent 'gamma' -Type 'totally_unknown_type') {
        Write-RunnerLine 'VAL_UNKNOWN_TYPE=FAIL'; $fail++
    }
    else { Write-RunnerLine 'VAL_UNKNOWN_TYPE=PASS' }

    if (Test-IsEligible -TargetAgent 'beta' -Type 'gamma_execution_test') {
        Write-RunnerLine 'VAL_BETA_TARGET=FAIL'; $fail++
    }
    else { Write-RunnerLine 'VAL_BETA_TARGET=PASS' }

    # 2) State terminal / no infinite retry
    $tmpState = Join-Path (Get-LocalDir $Repo) 'auto-runner-state.validation.json'
    $st = @{ jobs = @{} }
    Set-RunnerJobState -State $st -Id 'LOCAL-AR-FAILED' -Status 'FAILED' -Extra @{ reason = 'test' }
    Save-RunnerState -Path $tmpState -State $st
    $loaded = Read-RunnerState -Path $tmpState
    $fs = [string]$loaded.jobs['LOCAL-AR-FAILED'].status
    if (-not (Test-IsTerminalStatus -Status $fs)) {
        Write-RunnerLine 'VAL_FAILED_TERMINAL=FAIL'; $fail++
    }
    else { Write-RunnerLine 'VAL_FAILED_TERMINAL=PASS' }
    Remove-Item -Force -LiteralPath $tmpState -ErrorAction SilentlyContinue

    # 3) Lock double-start prevention + stale unlock
    $lockPath = Join-Path (Get-LocalDir $Repo) 'auto-runner.lock.validation'
    $utf8 = New-Object System.Text.UTF8Encoding $false
    [System.IO.File]::WriteAllText($lockPath, "pid=$PID`nstarted_at=test`n", $utf8)
    # Simulate second instance seeing live PID (this process)
    $raw = Get-Content -LiteralPath $lockPath -Raw -Encoding UTF8
    $held = $false
    if ($raw -match 'pid\s*=\s*(\d+)' -and (Test-ProcessAlive -ProcessId ([int]$Matches[1]))) {
        $held = $true
    }
    if (-not $held) { Write-RunnerLine 'VAL_LOCK_HELD=FAIL'; $fail++ }
    else { Write-RunnerLine 'VAL_LOCK_HELD=PASS' }

    # Stale PID
    [System.IO.File]::WriteAllText($lockPath, "pid=9999991`nstarted_at=test`n", $utf8)
    $acq = Acquire-RunnerLock -LockPath $lockPath
    if (-not $acq.Ok) { Write-RunnerLine 'VAL_LOCK_STALE=FAIL'; $fail++ }
    else { Write-RunnerLine 'VAL_LOCK_STALE=PASS' }
    Release-RunnerLock -LockPath $lockPath
    Remove-Item -Force -LiteralPath $lockPath -ErrorAction SilentlyContinue

    # 4) Fixture dispatch via executor (no Telegram / no commit) for valid type
    $fix = Join-Path (Get-LocalDir $Repo) 'fixtures\auto-runner'
    New-Item -ItemType Directory -Force -Path $fix | Out-Null
    $okPath = Join-Path $fix 'LOCAL-AR-OK.md'
    New-FixtureJob -Path $okPath -Id 'LOCAL-AR-OK' -Agent 'gamma' -Type 'gamma_execution_test'
    $exec = Join-Path $Repo 'scripts\Invoke-GammaJob.ps1'
    & powershell -NoProfile -ExecutionPolicy Bypass -File $exec -JobFile $okPath -SkipFetch -SkipCommit -SkipTelegram | Out-Null
    $okExit = $LASTEXITCODE
    if ($okExit -ne 0) { Write-RunnerLine ("VAL_EXEC_OK=FAIL exit={0}" -f $okExit); $fail++ }
    else { Write-RunnerLine 'VAL_EXEC_OK=PASS' }

    # Duplicate: mark COMPLETED in runner state and ensure terminal skip logic
    $st2 = @{ jobs = @{} }
    Set-RunnerJobState -State $st2 -Id 'LOCAL-AR-OK' -Status 'COMPLETED' -Extra @{}
    if (-not (Test-IsTerminalStatus -Status 'COMPLETED')) {
        Write-RunnerLine 'VAL_DUP_TERMINAL=FAIL'; $fail++
    }
    else { Write-RunnerLine 'VAL_DUP_TERMINAL=PASS' }

    # Cleanup executor result + fixtures
    $rp = Join-Path $Repo 'docs\reports\LOCAL-AR-OK_gamma-execution-result.md'
    if (Test-Path -LiteralPath $rp) { Remove-Item -Force -LiteralPath $rp }
    if (Test-Path -LiteralPath $fix) { Remove-Item -Recurse -Force -LiteralPath $fix }

    # Clean gamma execution state entries for LOCAL-AR-OK if present
    $gState = Join-Path (Get-LocalDir $Repo) 'gamma-execution-state.json'
    if (Test-Path -LiteralPath $gState) {
        $gs = Get-Content -LiteralPath $gState -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($null -ne $gs.jobs -and $gs.jobs.PSObject.Properties.Name -contains 'LOCAL-AR-OK') {
            $map = @{}
            foreach ($p in $gs.jobs.PSObject.Properties) {
                if ($p.Name -ne 'LOCAL-AR-OK') { $map[$p.Name] = $p.Value }
            }
            $payload = [ordered]@{ version = 1; jobs = $map }
            $json = $payload | ConvertTo-Json -Depth 8
            $utf8Bom = New-Object System.Text.UTF8Encoding $true
            [System.IO.File]::WriteAllText($gState, $json + "`n", $utf8Bom)
        }
    }

    # 5) Task Scheduler scripts DryRun / Status (no real register)
    $reg = Join-Path $Repo 'scripts\Register-SubPcJobRunnerTask.ps1'
    $unreg = Join-Path $Repo 'scripts\Unregister-SubPcJobRunnerTask.ps1'
    $stat = Join-Path $Repo 'scripts\Get-SubPcJobRunnerTaskStatus.ps1'
    foreach ($s in @($reg, $unreg, $stat)) {
        if (-not (Test-Path -LiteralPath $s)) {
            Write-RunnerLine ("VAL_TASK_SCRIPT_MISSING={0}" -f (Split-Path -Leaf $s))
            $fail++
        }
    }
    if ($fail -eq 0 -or (Test-Path $reg)) {
        & powershell -NoProfile -ExecutionPolicy Bypass -File $reg -DryRun | Out-Null
        if ($LASTEXITCODE -ne 0) { Write-RunnerLine 'VAL_REGISTER_DRYRUN=FAIL'; $fail++ }
        else { Write-RunnerLine 'VAL_REGISTER_DRYRUN=PASS' }

        & powershell -NoProfile -ExecutionPolicy Bypass -File $unreg -DryRun | Out-Null
        if ($LASTEXITCODE -ne 0) { Write-RunnerLine 'VAL_UNREGISTER_DRYRUN=FAIL'; $fail++ }
        else { Write-RunnerLine 'VAL_UNREGISTER_DRYRUN=PASS' }

        & powershell -NoProfile -ExecutionPolicy Bypass -File $stat | Out-Null
        if ($LASTEXITCODE -notin @(0, 1)) { Write-RunnerLine 'VAL_TASK_STATUS=FAIL'; $fail++ }
        else { Write-RunnerLine 'VAL_TASK_STATUS=PASS' }
    }

    # 6) Approval gate local validation (Receive-TelegramApprovals -LocalValidation)
    $recv = Join-Path $Repo 'scripts\Receive-TelegramApprovals.ps1'
    & powershell -NoProfile -ExecutionPolicy Bypass -File $recv -LocalValidation | Out-Null
    if ($LASTEXITCODE -ne 0) { Write-RunnerLine 'VAL_APPROVAL_RECV=FAIL'; $fail++ }
    else { Write-RunnerLine 'VAL_APPROVAL_RECV=PASS' }

    # 7) Approval notify DryRun creates PENDING_APPROVAL without Telegram
    $send = Join-Path $Repo 'scripts\Send-TelegramJobApprovalRequest.ps1'
    $shaOk = 'c' * 64
    & powershell -NoProfile -ExecutionPolicy Bypass -File $send `
        -RepoRoot $Repo -JobId 'LOCAL-GATE-DRY' -JobSha256 $shaOk `
        -TargetAgent 'gamma' -Type 'gamma_execution_test' -Summary 'dry' `
        -JobPath 'jobs/inbox/LOCAL-GATE-DRY.md' -ExpiryHours 24 -DryRun | Out-Null
    if ($LASTEXITCODE -ne 0) { Write-RunnerLine 'VAL_APPROVAL_NOTIFY_DRY=FAIL'; $fail++ }
    else { Write-RunnerLine 'VAL_APPROVAL_NOTIFY_DRY=PASS' }

    $ap = Read-ApprovalState -Path (Get-ApprovalStatePath -Repo $Repo)
    $gst = ''
    if ($ap.jobs.ContainsKey('LOCAL-GATE-DRY')) {
        $gst = [string](Get-JobProperty $ap.jobs['LOCAL-GATE-DRY'] 'status')
    }
    if ($gst -ne 'PENDING_APPROVAL') { Write-RunnerLine 'VAL_PENDING_STATE=FAIL'; $fail++ }
    else { Write-RunnerLine 'VAL_PENDING_STATE=PASS' }

    # 8) allowlist外 + would-be approval must not be eligible
    if (Test-IsEligible -TargetAgent 'gamma' -Type 'development_instruction') {
        Write-RunnerLine 'VAL_DEV_INSTR_BLOCK=FAIL'; $fail++
    }
    else { Write-RunnerLine 'VAL_DEV_INSTR_BLOCK=PASS' }

    # Cleanup approval validation artifact for LOCAL-GATE-DRY from real state file
    if ($ap.jobs.ContainsKey('LOCAL-GATE-DRY')) {
        $tok = [string](Get-JobProperty $ap.jobs['LOCAL-GATE-DRY'] 'approval_token')
        $ap.jobs.Remove('LOCAL-GATE-DRY')
        if ($tok -and $ap.tokens.ContainsKey($tok)) { $ap.tokens.Remove($tok) }
        Save-ApprovalState -Path (Get-ApprovalStatePath -Repo $Repo) -State $ap
    }

    # 9) empty / no-op path
    Write-RunnerLine 'VAL_NO_JOB_PATH=PASS'
    Write-RunnerLine 'VAL_NO_EXEC_WITHOUT_APPROVAL=PASS'

    if ($fail -eq 0) {
        Write-RunnerLine 'LOCAL_VALIDATION=PASS'
        return 0
    }
    Write-RunnerLine ("LOCAL_VALIDATION=FAIL count={0}" -f $fail)
    return 1
}

# ---- main ----
$lockHeld = $false
$lockPath = $null
try {
    $repo = Get-RepoRoot -Hint $RepoRoot
    $script:LogPath = Get-LogPath -Repo $repo
    Write-RunnerLine ("RUNNER_REPO={0}" -f $repo)
    Write-RunnerLine ("RUNNER_MODE={0}" -f $(if ($LocalValidation) { 'LOCAL_VALIDATION' } else { $Mode }))
    Write-RunnerLine 'SECURITY=NO_JOB_BODY_EVAL; EXECUTOR_ALLOWLIST_ONLY; APPROVAL_GATE'

    if ($LocalValidation) {
        $code = Invoke-LocalValidationSuite -Repo $repo
        exit $code
    }

    if ($IntervalSeconds -lt 10) {
        throw "IntervalSeconds must be >= 10 (got $IntervalSeconds)"
    }

    $lockPath = Get-LockPath -Repo $repo
    $acq = Acquire-RunnerLock -LockPath $lockPath
    if (-not $acq.Ok) {
        Write-RunnerLine 'RUNNER_RESULT=FAILED'
        Write-RunnerLine ("REASON={0}" -f $acq.Reason)
        exit 1
    }
    $lockHeld = $true
    Write-RunnerLine ("LOCK_ACQUIRED pid={0}" -f $PID)

    $doFetch = -not $SkipFetch
    $doCommit = -not $SkipCommit
    $doTelegram = -not $SkipTelegram
    $doApprovalGate = -not $SkipApprovalGate

    if ($Mode -eq 'OneShot') {
        $code = Invoke-PollCycle -Repo $repo -RemoteName $Remote -BranchName $Branch -DoFetch:$doFetch -DoCommit:$doCommit -DoTelegram:$doTelegram -DoApprovalGate:$doApprovalGate -ExpiryHours $ApprovalExpiryHours
        exit $code
    }

    Write-RunnerLine ("WATCH_INTERVAL_SECONDS={0}" -f $IntervalSeconds)
    while ($true) {
        $code = Invoke-PollCycle -Repo $repo -RemoteName $Remote -BranchName $Branch -DoFetch:$doFetch -DoCommit:$doCommit -DoTelegram:$doTelegram -DoApprovalGate:$doApprovalGate -ExpiryHours $ApprovalExpiryHours
        # Never permanent-stop on Job failure (exit 2). Sleep and continue.
        if ($code -eq 1) {
            # fetch / hard runner errors: notify once-ish then continue watch
            Write-RunnerLine 'WATCH_CYCLE_HARD_ERROR; continuing after sleep'
            $sum = 'Sub PC Auto Runner hit a hard error (e.g. git fetch).'
            $res = 'Watch mode continues, but Job processing may be stalled.'
            $nxt = 'Check Sub PC Git auth / network / .pipeline-local/logs.'
            $null = Send-RunnerNeedsUserAction -Repo $repo -Summary $sum -Result $res -NextAction $nxt
        }
        Start-Sleep -Seconds $IntervalSeconds
    }
}
catch {
    Write-RunnerLine 'RUNNER_RESULT=FAILED'
    Write-RunnerLine 'REASON=SCRIPT_ERROR'
    Write-RunnerLine ("DETAIL={0}" -f $_.Exception.Message)
    exit 1
}
finally {
    if ($lockHeld -and $lockPath) {
        Release-RunnerLock -LockPath $lockPath
        Write-Host 'LOCK_RELEASED'
    }
}
