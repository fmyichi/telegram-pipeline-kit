<#
.SYNOPSIS
  Cursor-independent Pipeline Control Plane (OneShot approval receiver).

.DESCRIPTION
  Owns Telegram approval reception and trusted approval-state updates outside the
  Cursor Agent execution loop. Does NOT execute Jobs, Cursor, shell text, or Git.

  Launch from an external PowerShell/terminal (not Cursor Agent Run):

    powershell -NoProfile -ExecutionPolicy Bypass -File .\scripts\Invoke-PipelineControlPlane.ps1 `
      -Mode OneShotApproval -JobId JOB-... -TimeoutSeconds 180

.NOTES
  Reuses Receive-TelegramApprovals.ps1 primitives. No Task Scheduler / service.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [ValidateSet('OneShotApproval')]
    [string]$Mode,

    [Parameter(Mandatory = $true)]
    [string]$JobId,

    [int]$TimeoutSeconds = 180,
    [int]$LongPollSeconds = 25,
    [string]$RepoRoot = '',
    [string]$CurrentJobSha256 = '',
    [switch]$LocalValidation
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$here = Split-Path -Parent $PSCommandPath
. (Join-Path $here 'ApprovalGateCommon.ps1')
. (Join-Path $here 'PipelineFinalizerCommon.ps1')

function Write-Cp([string]$m) { Write-Host $m }

function Get-RepoRoot([string]$Hint) {
    if (-not [string]::IsNullOrWhiteSpace($Hint)) {
        return (Get-FinalizerNormalizedPath (Resolve-Path -LiteralPath $Hint).Path)
    }
    return (Get-FinalizerNormalizedPath (Resolve-Path -LiteralPath (Join-Path $here '..')).Path)
}

function Emit-CpResult {
    param([string]$Result, [string]$Reason = '', [hashtable]$Extra = $null)
    Write-Cp ("CONTROL_PLANE_RESULT={0}" -f $Result)
    if (-not [string]::IsNullOrWhiteSpace($Reason)) {
        Write-Cp ("REASON={0}" -f $Reason)
    }
    if ($null -ne $Extra) {
        foreach ($k in ($Extra.Keys | Sort-Object)) {
            Write-Cp ("{0}={1}" -f $k, $Extra[$k])
        }
    }
}

function Invoke-ApprovalReceiveOnce {
    param(
        [string]$Repo,
        [int]$LongPoll,
        [string]$JobSha
    )
    $recv = Join-Path $Repo 'scripts\Receive-TelegramApprovals.ps1'
    $normRepo = Get-FinalizerNormalizedPath $Repo
    $normRecv = Get-FinalizerNormalizedPath (Resolve-Path -LiteralPath $recv).Path
    $prefix = $normRepo + [System.IO.Path]::DirectorySeparatorChar
    if (-not $normRecv.StartsWith($prefix, [System.StringComparison]::OrdinalIgnoreCase)) {
        throw 'RECEIVER_OUTSIDE_REPO'
    }
    $argList = @(
        '-NoProfile', '-ExecutionPolicy', 'Bypass',
        '-File', $recv,
        '-Mode', 'OneShot',
        '-RepoRoot', $Repo,
        '-LongPollSeconds', "$LongPoll"
    )
    if (-not [string]::IsNullOrWhiteSpace($JobSha)) {
        $argList += @('-CurrentJobSha256', $JobSha)
    }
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

if ($LocalValidation) {
    Write-Cp 'CONTROL_PLANE_MODE=LOCAL_VALIDATION'
    $val = Join-Path $here 'Invoke-PipelineControlPlaneValidation.ps1'
    & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $val
    exit $LASTEXITCODE
}

try {
    if ($JobId -match '[\\/]' -or [string]::IsNullOrWhiteSpace($JobId)) {
        Emit-CpResult -Result 'FAILED_SAFE' -Reason 'BAD_JOB_ID'
        exit 2
    }
    if ($TimeoutSeconds -lt 5) { throw 'TimeoutSeconds must be >= 5' }
    if ($LongPollSeconds -lt 0) { throw 'LongPollSeconds must be >= 0' }
    if ($LongPollSeconds -gt $TimeoutSeconds) { $LongPollSeconds = $TimeoutSeconds }

    $repo = Get-RepoRoot -Hint $RepoRoot
    Write-Cp ("CONTROL_PLANE_REPO={0}" -f $repo)
    Write-Cp ("CONTROL_PLANE_MODE={0}" -f $Mode)
    Write-Cp ("JOB_ID={0}" -f $JobId)
    Write-Cp ("TIMEOUT_SECONDS={0}" -f $TimeoutSeconds)
    Write-Cp 'CURSOR_OWNED_RECEIVER=NO'
    Write-Cp 'PROCESS_BOUNDARY=INDEPENDENT_CONTROL_PLANE'

    # Stamp ExpectedRepo from the installation binding before identity compare
    # (DISPATCH-025). Fail closed when binding cannot resolve.
    if (-not (Get-Command Initialize-PipelineRepoBindingForProcess -ErrorAction SilentlyContinue)) {
        Emit-CpResult -Result 'FAILED_SAFE' -Reason 'BINDING_HELPER_MISSING'
        exit 4
    }
    $bind = Initialize-PipelineRepoBindingForProcess -RepoRoot $repo
    if (-not $bind.Ok) {
        Emit-CpResult -Result 'FAILED_SAFE' -Reason ('BINDING_' + [string]$bind.Reason)
        exit 4
    }
    Write-Cp ("REPO_BINDING repo={0} source={1}" -f $bind.Repo, $bind.Source)

    $id = Get-FinalizerRepoIdentity -RepoRoot $repo
    if (-not $id.Ok -or $id.Identity -ne $script:PipelineFinalizerExpectedRepo) {
        Emit-CpResult -Result 'FAILED_SAFE' -Reason 'REPO_IDENTITY_MISMATCH' -Extra @{ OBSERVED = $id.Identity }
        exit 4
    }

    $live = Get-LiveJobInboxSha256 -RepoRoot $repo -JobId $JobId
    $jobSha = $CurrentJobSha256
    if ([string]::IsNullOrWhiteSpace($jobSha) -and $live.Ok) { $jobSha = $live.Sha256 }
    if (-not [string]::IsNullOrWhiteSpace($jobSha)) {
        Write-Cp ("JOB_SHA256={0}" -f $jobSha)
    }

    $statePath = Get-ApprovalStatePath -Repo $repo
    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    $poll = 0

    function Test-CpTerminalState {
        param([string]$Id)
        $state = Read-ApprovalState -Path $statePath
        if (-not $state.jobs.ContainsKey($Id)) {
            return [pscustomobject]@{ Kind = 'MISSING'; Status = ''; Decision = ''; Used = $false }
        }
        $rec = $state.jobs[$Id]
        $status = [string](Get-JobProperty $rec 'status')
        $decision = [string](Get-JobProperty $rec 'decision')
        $used = (Get-JobProperty $rec 'used')
        $usedBool = ($used -eq $true) -or ([string]$used -eq 'True')
        Write-Cp ("STATE status={0} decision={1} used={2}" -f $status, $decision, $usedBool)
        if ($status -eq 'APPROVED' -and $decision -eq 'approve' -and $usedBool) {
            return [pscustomobject]@{ Kind = 'APPROVED'; Status = $status; Decision = $decision; Used = $usedBool }
        }
        if ($status -eq 'REJECTED' -and $decision -eq 'reject' -and $usedBool) {
            return [pscustomobject]@{ Kind = 'REJECTED'; Status = $status; Decision = $decision; Used = $usedBool }
        }
        if ($status -eq 'APPROVAL_INVALID' -or $status -eq 'JOB_CHANGED_AFTER_APPROVAL') {
            return [pscustomobject]@{ Kind = 'FAILED_SAFE'; Status = $status; Decision = $decision; Used = $usedBool }
        }
        return [pscustomobject]@{ Kind = 'PENDING'; Status = $status; Decision = $decision; Used = $usedBool }
    }

    # State-first: already-terminal jobs exit without requiring Telegram (idempotent re-entry).
    $pre = Test-CpTerminalState -Id $JobId
    if ($pre.Kind -eq 'APPROVED' -or $pre.Kind -eq 'REJECTED') {
        Emit-CpResult -Result $pre.Kind -Reason 'ALREADY_TERMINAL' -Extra @{
            JOB_ID   = $JobId
            STATUS   = $pre.Status
            DECISION = $pre.Decision
        }
        exit 0
    }
    if ($pre.Kind -eq 'FAILED_SAFE') {
        Emit-CpResult -Result 'FAILED_SAFE' -Reason $pre.Status -Extra @{ JOB_ID = $JobId }
        exit 4
    }

    while ((Get-Date) -lt $deadline) {
        $poll++
        $remaining = [int][Math]::Max(1, ($deadline - (Get-Date)).TotalSeconds)
        $lp = [Math]::Min($LongPollSeconds, $remaining)
        Write-Cp ("PHASE=RECEIVE_ONESHOT poll={0} long_poll={1}" -f $poll, $lp)

        $recv = Invoke-ApprovalReceiveOnce -Repo $repo -LongPoll $lp -JobSha $jobSha
        Write-Cp ("RECEIVE_EXIT={0}" -f $recv.ExitCode)
        foreach ($line in @($recv.Output -split "`r?`n")) {
            if ($line -match '^(APPROVAL_RECV_|CALLBACK |CALLBACK_|UPDATES_PROCESSED=|ANSWER_CALLBACK=|EDIT_MESSAGE)') {
                Write-Cp ("RECV: {0}" -f $line)
            }
        }

        $cur = Test-CpTerminalState -Id $JobId
        if ($cur.Kind -eq 'MISSING') {
            Write-Cp 'STATE_NOTE=JOB_NOT_YET_IN_APPROVAL_STATE'
            continue
        }
        if ($cur.Kind -eq 'APPROVED' -or $cur.Kind -eq 'REJECTED') {
            Emit-CpResult -Result $cur.Kind -Reason '' -Extra @{
                JOB_ID   = $JobId
                STATUS   = $cur.Status
                DECISION = $cur.Decision
            }
            exit 0
        }
        if ($cur.Kind -eq 'FAILED_SAFE') {
            Emit-CpResult -Result 'FAILED_SAFE' -Reason $cur.Status -Extra @{ JOB_ID = $JobId }
            exit 4
        }
    }

    Emit-CpResult -Result 'TIMEOUT' -Reason 'NO_CALLBACK_WITHIN_TIMEOUT' -Extra @{
        JOB_ID = $JobId
        POLLS  = $poll
    }
    exit 3
}
catch {
    Emit-CpResult -Result 'FAILED_SAFE' -Reason 'SCRIPT_ERROR' -Extra @{ DETAIL = $_.Exception.Message }
    exit 1
}
