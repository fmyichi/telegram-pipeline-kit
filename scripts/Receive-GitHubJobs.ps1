<#
.SYNOPSIS
  One-shot GitHub Job Receiver PoC for houdini-ue-vr-pipeline.

.DESCRIPTION
  Fetches latest origin state, scans jobs/inbox/*.md, notifies Telegram for
  unseen Jobs, records local seen-state. Does NOT execute UE/Houdini/Agent work.

  Auth: git + Git Credential Manager (gh not required).
  Seen state: .pipeline-local/receiver-seen-jobs.json (gitignored).

  Exit codes:
    0 = success (NO_NEW_JOB or notified)
    1 = receiver / git / parse error
    2 = at least one Telegram delivery failed (Jobs not marked seen)

.EXAMPLE
  powershell -NoProfile -ExecutionPolicy Bypass -File .\scripts\Receive-GitHubJobs.ps1
#>
[CmdletBinding()]
param(
    [string]$RepoRoot = '',
    [string]$Remote = 'origin',
    [string]$Branch = 'main',
    [switch]$SkipFetch,
    [switch]$DryRunNotify
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function Write-ReceiverLine {
    param([string]$Message)
    Write-Output $Message
}

function Get-RepoRoot {
    param([string]$Hint)
    if (-not [string]::IsNullOrWhiteSpace($Hint)) {
        return (Resolve-Path -LiteralPath $Hint).Path
    }
    $here = Split-Path -Parent $PSCommandPath
    return (Resolve-Path -LiteralPath (Join-Path $here '..')).Path
}

function Invoke-Git {
    param(
        [Parameter(Mandatory = $true)][string]$WorkDir,
        [Parameter(Mandatory = $true)][string[]]$GitArgs
    )
    $safe = $WorkDir -replace '\\', '/'
    $all = @('-c', "safe.directory=$safe", '-C', $WorkDir) + $GitArgs
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    $output = & git @all 2>&1
    $code = $LASTEXITCODE
    $ErrorActionPreference = $prev
    $text = ($output | ForEach-Object { "$_" }) -join "`n"
    return [pscustomobject]@{
        ExitCode = $code
        Output   = $text.TrimEnd()
    }
}

function Get-GitShowUtf8 {
    <#
      Read `git show <spec>` as UTF-8 bytes.
      PowerShell 5.1's `& git` stdout capture re-decodes UTF-8 with the system ANSI/OEM
      code page and corrupts Japanese. ProcessStartInfo.StandardOutputEncoding avoids that.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$WorkDir,
        [Parameter(Mandatory = $true)][string]$Spec
    )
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
    return [pscustomobject]@{
        ExitCode = $proc.ExitCode
        Output   = $stdout.TrimEnd()
        Error    = $stderr.TrimEnd()
    }
}

function Read-SeenState {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) {
        return @{ seen = @{} }
    }
    $raw = Get-Content -LiteralPath $Path -Raw -Encoding UTF8
    if ([string]::IsNullOrWhiteSpace($raw)) {
        return @{ seen = @{} }
    }
    $obj = $raw | ConvertFrom-Json
    $map = @{}
    if ($null -ne $obj.seen) {
        foreach ($p in $obj.seen.PSObject.Properties) {
            $map[$p.Name] = $p.Value
        }
    }
    return @{ seen = $map }
}

function Save-SeenState {
    param(
        [string]$Path,
        [hashtable]$State
    )
    $dir = Split-Path -Parent $Path
    if (-not (Test-Path -LiteralPath $dir)) {
        New-Item -ItemType Directory -Force -Path $dir | Out-Null
    }
    $seenObj = [ordered]@{}
    foreach ($key in ($State.seen.Keys | Sort-Object)) {
        $seenObj[$key] = $State.seen[$key]
    }
    $payload = [ordered]@{
        version = 1
        seen    = $seenObj
    }
    $json = $payload | ConvertTo-Json -Depth 6
    $utf8Bom = New-Object System.Text.UTF8Encoding $true
    [System.IO.File]::WriteAllText($Path, $json + "`n", $utf8Bom)
}

function Get-FrontMatterMap {
    param([string]$Content)
    $map = @{}
    if ($Content -notmatch '(?s)\A---\r?\n(.*?)\r?\n---\r?\n?(.*)\z') {
        return [pscustomobject]@{ Map = $map; Body = $Content }
    }
    $fm = $Matches[1]
    $body = $Matches[2]
    foreach ($line in ($fm -split '\r?\n')) {
        if ($line -match '^\s*([A-Za-z0-9_]+)\s*:\s*(.*?)\s*$') {
            $map[$Matches[1]] = $Matches[2].Trim().Trim('"').Trim("'")
        }
    }
    return [pscustomobject]@{ Map = $map; Body = $body }
}

function Get-MarkdownSection {
    param(
        [string]$Body,
        [string]$Heading
    )
    if ([string]::IsNullOrWhiteSpace($Body)) { return '' }
    $pattern = '(?ims)^#\s+' + [regex]::Escape($Heading) + '\s*\r?\n(.*?)(?=^#\s+|\z)'
    $m = [regex]::Match($Body, $pattern)
    if (-not $m.Success) { return '' }
    return $m.Groups[1].Value.Trim()
}

function Escape-SingleQuoted {
    param([string]$Value)
    if ($null -eq $Value) { return '' }
    return $Value.Replace("'", "''")
}

try {
    $repo = Get-RepoRoot -Hint $RepoRoot
    $inboxRel = 'jobs/inbox'
    $inboxPath = Join-Path $repo $inboxRel
    $statePath = Join-Path $repo '.pipeline-local\receiver-seen-jobs.json'
    $notifyScript = Join-Path $repo 'scripts\Send-TelegramActionableNotification.ps1'

    Write-ReceiverLine ("RECEIVER_REPO={0}" -f $repo)
    Write-ReceiverLine ("RECEIVER_MODE=ONE_SHOT")

    if (-not (Test-Path -LiteralPath $notifyScript)) {
        throw "Missing Telegram script: scripts/Send-TelegramActionableNotification.ps1"
    }

    $ref = "$Remote/$Branch"

    if (-not $SkipFetch) {
        $fetch = Invoke-Git -WorkDir $repo -GitArgs @('fetch', $Remote)
        if ($fetch.ExitCode -ne 0) {
            Write-ReceiverLine 'RECEIVER_RESULT=FAILED'
            Write-ReceiverLine 'REASON=GIT_FETCH_FAILED'
            exit 1
        }
        Write-ReceiverLine 'GIT_FETCH=OK'

        # Best-effort local fast-forward. Dirty worktree must not block Job detection:
        # inbox content is always read from the fetched remote tip below.
        $merge = Invoke-Git -WorkDir $repo -GitArgs @('merge', '--ff-only', $ref)
        if ($merge.ExitCode -eq 0) {
            Write-ReceiverLine 'GIT_FF_MERGE=OK'
        }
        else {
            Write-ReceiverLine 'GIT_FF_MERGE=SKIPPED'
            Write-ReceiverLine 'DETAIL=LOCAL_DIRTY_OR_NOT_FF; using fetched remote tip for inbox scan'
        }
    }
    else {
        Write-ReceiverLine 'GIT_FETCH=SKIPPED'
    }

    $state = Read-SeenState -Path $statePath
    $newJobs = @()

    # Read inbox from GitHub tip (fetched ref), not only local worktree.
    $ls = Invoke-Git -WorkDir $repo -GitArgs @('ls-tree', '-r', '--name-only', $ref, '--', "$inboxRel/")
    if ($ls.ExitCode -ne 0) {
        # Missing path on tip usually means empty inbox.
        Write-ReceiverLine 'RECEIVER_RESULT=NO_NEW_JOB'
        Write-ReceiverLine 'DETAIL=INBOX_MISSING_OR_EMPTY'
        exit 0
    }

    $remoteFiles = @()
    if (-not [string]::IsNullOrWhiteSpace($ls.Output)) {
        $remoteFiles = @(
            $ls.Output -split '\r?\n' |
                Where-Object { $_ -match '\.md$' } |
                Sort-Object
        )
    }

    if ($remoteFiles.Count -eq 0) {
        Write-ReceiverLine 'RECEIVER_RESULT=NO_NEW_JOB'
        Write-ReceiverLine 'DETAIL=INBOX_EMPTY'
        exit 0
    }

    foreach ($relPath in $remoteFiles) {
        $relPath = $relPath.Trim() -replace '\\', '/'
        if ([string]::IsNullOrWhiteSpace($relPath)) { continue }

        $show = Get-GitShowUtf8 -WorkDir $repo -Spec "${ref}:${relPath}"
        if ($show.ExitCode -ne 0) {
            Write-ReceiverLine ("WARN_SKIP_UNREADABLE={0}" -f $relPath)
            continue
        }

        $content = $show.Output
        $parsed = Get-FrontMatterMap -Content $content
        $jobId = $parsed.Map['job_id']
        if ([string]::IsNullOrWhiteSpace($jobId)) {
            $jobId = [System.IO.Path]::GetFileNameWithoutExtension($relPath)
        }

        if ($state.seen.ContainsKey($jobId)) {
            continue
        }

        $summary = Get-MarkdownSection -Body $parsed.Body -Heading 'Summary'
        $action = Get-MarkdownSection -Body $parsed.Body -Heading 'Action'
        if ([string]::IsNullOrWhiteSpace($summary)) {
            $summary = 'GitHub inbox に新しい Job を検知しました。'
        }

        $newJobs += [pscustomobject]@{
            JobId        = $jobId
            Path         = $relPath
            CreatedBy    = $(if ($parsed.Map.ContainsKey('created_by')) { $parsed.Map['created_by'] } else { '' })
            TargetAgent  = $(if ($parsed.Map.ContainsKey('target_agent')) { $parsed.Map['target_agent'] } else { '' })
            Type         = $(if ($parsed.Map.ContainsKey('type')) { $parsed.Map['type'] } else { '' })
            CreatedAt    = $(if ($parsed.Map.ContainsKey('created_at')) { $parsed.Map['created_at'] } else { '' })
            Summary      = $summary
            Action       = $action
        }
    }

    if ($newJobs.Count -eq 0) {
        Write-ReceiverLine 'RECEIVER_RESULT=NO_NEW_JOB'
        Write-ReceiverLine 'DETAIL=ALL_SEEN'
        exit 0
    }

    Write-ReceiverLine ("NEW_JOB_COUNT={0}" -f $newJobs.Count)

    $deliveryFailed = $false
    $notified = New-Object System.Collections.Generic.List[string]

    foreach ($job in $newJobs) {
        $whatLines = New-Object System.Collections.Generic.List[string]
        [void]$whatLines.Add('ChatGPT α から Sub PC へ')
        [void]$whatLines.Add('GitHub 経由で Job が到達しました。')
        if (-not [string]::IsNullOrWhiteSpace($job.Summary)) {
            [void]$whatLines.Add('')
            [void]$whatLines.Add($job.Summary)
        }
        $summaryText = ($whatLines -join "`n")

        $resultText = "今回は Receiver PoC のため、`nUE / Houdini の作業は実行していません。"
        if (-not [string]::IsNullOrWhiteSpace($job.Type)) {
            $resultText = ("type: {0}`n{1}" -f $job.Type, $resultText)
        }

        $nextAction = @"
この通知がスマホに届けば、
α → GitHub → Sub PC の Job 配送テスト成功です。
"@

        $agentLabel = 'Pipeline Receiver'
        if (-not [string]::IsNullOrWhiteSpace($job.TargetAgent)) {
            $agentLabel = "Pipeline Receiver / target=$($job.TargetAgent)"
        }

        Write-ReceiverLine ("NOTIFY_JOB={0}" -f $job.JobId)

        # Spawn notifier via -EncodedCommand (UTF-16LE Base64) so Japanese survives.
        # Do NOT pass Japanese as raw CLI args (ANSI mojibake).
        # Do NOT call the notifier in-process: it uses `exit` and would kill this receiver.
        $cmdParts = New-Object System.Collections.Generic.List[string]
        [void]$cmdParts.Add("& `"$notifyScript`"")
        [void]$cmdParts.Add("-Type 'JOB_RECEIVED'")
        [void]$cmdParts.Add(("-Agent '{0}'" -f (Escape-SingleQuoted $agentLabel)))
        [void]$cmdParts.Add(("-JobId '{0}'" -f (Escape-SingleQuoted $job.JobId)))
        [void]$cmdParts.Add(("-Summary '{0}'" -f (Escape-SingleQuoted $summaryText)))
        [void]$cmdParts.Add(("-Result '{0}'" -f (Escape-SingleQuoted $resultText)))
        [void]$cmdParts.Add(("-NextAction '{0}'" -f (Escape-SingleQuoted $nextAction)))
        if ($DryRunNotify) {
            [void]$cmdParts.Add('-DryRun')
        }
        $cmd = ($cmdParts -join ' ')
        $encoded = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($cmd))
        & powershell -NoProfile -ExecutionPolicy Bypass -EncodedCommand $encoded
        $notifyCode = $LASTEXITCODE
        if ($notifyCode -ne 0) {
            Write-ReceiverLine ("NOTIFICATION_DELIVERY=FAILED JOB_ID={0} EXIT={1}" -f $job.JobId, $notifyCode)
            $deliveryFailed = $true
            continue
        }

        if (-not $DryRunNotify) {
            $state.seen[$job.JobId] = [ordered]@{
                path         = $job.Path
                detected_at  = (Get-Date).ToString('o')
                created_by   = $job.CreatedBy
                target_agent = $job.TargetAgent
                type         = $job.Type
            }
            Save-SeenState -Path $statePath -State $state
        }

        [void]$notified.Add($job.JobId)
        Write-ReceiverLine ("NOTIFICATION_DELIVERY=OK JOB_ID={0}" -f $job.JobId)
    }

    if ($deliveryFailed) {
        Write-ReceiverLine 'RECEIVER_RESULT=NOTIFY_FAILED'
        Write-ReceiverLine 'DETAIL=UNSEEN_JOBS_REMAIN_FOR_RETRY'
        exit 2
    }

    Write-ReceiverLine 'RECEIVER_RESULT=JOB_RECEIVED'
    Write-ReceiverLine ("NOTIFIED_JOBS={0}" -f ($notified -join ','))
    exit 0
}
catch {
    Write-ReceiverLine 'RECEIVER_RESULT=FAILED'
    Write-ReceiverLine 'REASON=SCRIPT_ERROR'
    Write-ReceiverLine ("DETAIL={0}" -f $_.Exception.Message)
    exit 1
}