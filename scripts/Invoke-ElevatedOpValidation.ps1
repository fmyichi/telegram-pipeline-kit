<#
.SYNOPSIS
  LocalValidation for Elevated-Op Approval PoC (ECHO_FIXTURE).
.DESCRIPTION
  No inbox E2E Job body execution. Covers negative consume cases + recv unit checks.
  Optional -LiveTelegram performs one real Android round-trip (waits for user button).
#>
[CmdletBinding()]
param(
    [string]$RepoRoot = '',
    [switch]$LiveTelegram,
    [ValidateSet('approve', 'reject')]
    [string]$LiveExpect = 'approve',
    [int]$LiveWaitSeconds = 240
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$here = Split-Path -Parent $PSCommandPath
. (Join-Path $here 'ApprovalGateCommon.ps1')
. (Join-Path $here 'ElevatedOpCommon.ps1')

function Write-Val([string]$m) { Write-Host $m }

function Get-RepoRoot([string]$Hint) {
    if (-not [string]::IsNullOrWhiteSpace($Hint)) {
        return (Resolve-Path -LiteralPath $Hint).Path
    }
    return (Resolve-Path -LiteralPath (Join-Path $here '..')).Path
}

function New-TestApprovedRequest {
    param(
        [hashtable]$State,
        [string]$RequestId,
        [string]$Token,
        [string]$JobId,
        [string]$RepoIdentity,
        [string]$Workspace,
        [string]$Cwd,
        [string]$Label,
        [string]$Status = 'APPROVED',
        [string]$ExpiresAt = ''
    )
    if ([string]::IsNullOrWhiteSpace($ExpiresAt)) {
        $ExpiresAt = (Get-Date).AddMinutes(5).ToString('o')
    }
    $fp = Get-EchoFixtureFingerprint -JobId $JobId -RepoIdentity $RepoIdentity `
        -WorkspaceRoot $Workspace -Cwd $Cwd -Label $Label
    Set-ElevatedOpRequest -State $State -RequestId $RequestId -Fields @{
        request_id              = $RequestId
        job_id                  = $JobId
        machine                 = 'TESTPC'
        agent_role              = 'gamma'
        repo                    = $RepoIdentity
        workspace_root          = (Get-NormalizedPath $Workspace)
        cwd                     = (Get-NormalizedPath $Cwd)
        op_schema               = 'ECHO_FIXTURE'
        label                   = $Label
        command_fingerprint     = $fp
        nonce                   = (New-ElevatedOpToken)
        created_at              = (Get-Date).ToString('o')
        expires_at              = $ExpiresAt
        status                  = $Status
        telegram_callback_token = $Token
        approved_at             = $(if ($Status -eq 'APPROVED') { (Get-Date).ToString('o') } else { '' })
        rejected_at             = $(if ($Status -eq 'REJECTED') { (Get-Date).ToString('o') } else { '' })
        consumed_at             = ''
        consumer                = ''
    }
    $State.tokens[$Token] = $RequestId
    return $fp
}

try {
    $repo = Get-RepoRoot -Hint $RepoRoot
    $jobId = 'JOB-CURSOR-TELEGRAM-ELEVATED-OP-POC-001'
    $repoIdentity = 'example/kit-repo'
    $workspace = Get-NormalizedPath $repo
    $fail = 0

    Write-Val 'EOP_VALIDATION=START'

    # --- recv local validation ---
    $recv = Join-Path $here 'Receive-TelegramElevatedOpApprovals.ps1'
    & powershell -NoProfile -ExecutionPolicy Bypass -File $recv -LocalValidation -RepoRoot $repo
    if ($LASTEXITCODE -ne 0) { Write-Val 'VAL_RECV_SUITE=FAIL'; $fail++ } else { Write-Val 'VAL_RECV_SUITE=PASS' }

    # --- isolated state for consume matrix ---
    $statePath = Join-Path $repo '.pipeline-local\elevated-op-approvals.validation.json'
    $lockPath = Join-Path $repo '.pipeline-local\elevated-op-approvals.validation.lock'
    $resultPath = Join-Path $repo '.pipeline-local\elevated-op-echo-result.validation.json'
    foreach ($p in @($statePath, $lockPath, $resultPath)) {
        if (Test-Path $p) { Remove-Item -Force $p }
    }

    # Patch paths by using real state path temporarily via env? Better: run consume logic inline.
    # Use real Get-ElevatedOpStatePath by swapping file: write to real path under lock then restore.
    $realState = Get-ElevatedOpStatePath -Repo $repo
    $realResult = Get-ElevatedOpResultPath -Repo $repo
    $backupState = $null
    $backupResult = $null
    if (Test-Path $realState) { $backupState = Get-Content -LiteralPath $realState -Raw -Encoding UTF8 }
    if (Test-Path $realResult) { $backupResult = Get-Content -LiteralPath $realResult -Raw -Encoding UTF8 }

    function Restore-RealState {
        if ($null -ne $backupState) {
            [System.IO.File]::WriteAllText($realState, $backupState, (New-Object System.Text.UTF8Encoding $true))
        }
        elseif (Test-Path $realState) { Remove-Item -Force $realState }
        if ($null -ne $backupResult) {
            [System.IO.File]::WriteAllText($realResult, $backupResult, (New-Object System.Text.UTF8Encoding $true))
        }
        elseif (Test-Path $realResult) { Remove-Item -Force $realResult }
    }

    try {
        $invoke = Join-Path $here 'Invoke-ElevatedOp.ps1'

        # 1) first consume after APPROVED
        $state = New-EmptyElevatedOpState
        $rid1 = 'eop_val_consume1'
        $null = New-TestApprovedRequest -State $state -RequestId $rid1 -Token '1111111111111111' `
            -JobId $jobId -RepoIdentity $repoIdentity -Workspace $workspace -Cwd $workspace -Label 'val1'
        Save-ElevatedOpState -Path $realState -State $state
        & powershell -NoProfile -ExecutionPolicy Bypass -File $invoke -RequestId $rid1 -RepoRoot $repo
        if ($LASTEXITCODE -ne 0) { Write-Val 'VAL_CONSUME1=FAIL'; $fail++ } else { Write-Val 'VAL_CONSUME1=PASS' }

        # 2) second consume
        & powershell -NoProfile -ExecutionPolicy Bypass -File $invoke -RequestId $rid1 -RepoRoot $repo 2>&1 | Out-Null
        if ($LASTEXITCODE -eq 0) { Write-Val 'VAL_CONSUME2=FAIL'; $fail++ } else { Write-Val 'VAL_CONSUME2=PASS' }

        # 3) PENDING
        $state = Read-ElevatedOpState -Path $realState
        $ridP = 'eop_val_pending'
        $null = New-TestApprovedRequest -State $state -RequestId $ridP -Token '2222222222222222' `
            -JobId $jobId -RepoIdentity $repoIdentity -Workspace $workspace -Cwd $workspace -Label 'pend' -Status 'PENDING'
        Save-ElevatedOpState -Path $realState -State $state
        & powershell -NoProfile -ExecutionPolicy Bypass -File $invoke -RequestId $ridP -RepoRoot $repo 2>&1 | Out-Null
        if ($LASTEXITCODE -eq 0) { Write-Val 'VAL_PENDING=FAIL'; $fail++ } else { Write-Val 'VAL_PENDING=PASS' }

        # 4) REJECTED
        $state = Read-ElevatedOpState -Path $realState
        $ridR = 'eop_val_rejected'
        $null = New-TestApprovedRequest -State $state -RequestId $ridR -Token '3333333333333333' `
            -JobId $jobId -RepoIdentity $repoIdentity -Workspace $workspace -Cwd $workspace -Label 'rej' -Status 'REJECTED'
        Save-ElevatedOpState -Path $realState -State $state
        & powershell -NoProfile -ExecutionPolicy Bypass -File $invoke -RequestId $ridR -RepoRoot $repo 2>&1 | Out-Null
        if ($LASTEXITCODE -eq 0) { Write-Val 'VAL_REJECTED=FAIL'; $fail++ } else { Write-Val 'VAL_REJECTED=PASS' }

        # 5) EXPIRED status
        $state = Read-ElevatedOpState -Path $realState
        $ridE = 'eop_val_expired'
        $null = New-TestApprovedRequest -State $state -RequestId $ridE -Token '4444444444444444' `
            -JobId $jobId -RepoIdentity $repoIdentity -Workspace $workspace -Cwd $workspace -Label 'exp' `
            -Status 'EXPIRED' -ExpiresAt ((Get-Date).AddMinutes(-2).ToString('o'))
        Save-ElevatedOpState -Path $realState -State $state
        & powershell -NoProfile -ExecutionPolicy Bypass -File $invoke -RequestId $ridE -RepoRoot $repo 2>&1 | Out-Null
        if ($LASTEXITCODE -eq 0) { Write-Val 'VAL_EXPIRED=FAIL'; $fail++ } else { Write-Val 'VAL_EXPIRED=PASS' }

        # 6) APPROVED but expires_at in the past
        $state = Read-ElevatedOpState -Path $realState
        $ridE2 = 'eop_val_expired_consume'
        $null = New-TestApprovedRequest -State $state -RequestId $ridE2 -Token '5555555555555555' `
            -JobId $jobId -RepoIdentity $repoIdentity -Workspace $workspace -Cwd $workspace -Label 'exp2' `
            -Status 'APPROVED' -ExpiresAt ((Get-Date).AddMinutes(-1).ToString('o'))
        Save-ElevatedOpState -Path $realState -State $state
        & powershell -NoProfile -ExecutionPolicy Bypass -File $invoke -RequestId $ridE2 -RepoRoot $repo 2>&1 | Out-Null
        if ($LASTEXITCODE -eq 0) { Write-Val 'VAL_EXPIRED_CONSUME=FAIL'; $fail++ } else { Write-Val 'VAL_EXPIRED_CONSUME=PASS' }

        # 7) tampered fingerprint
        $state = Read-ElevatedOpState -Path $realState
        $ridT = 'eop_val_tamper'
        $null = New-TestApprovedRequest -State $state -RequestId $ridT -Token '6666666666666666' `
            -JobId $jobId -RepoIdentity $repoIdentity -Workspace $workspace -Cwd $workspace -Label 'tamp'
        $state.requests[$ridT]['command_fingerprint'] = ('f' * 64)
        Save-ElevatedOpState -Path $realState -State $state
        & powershell -NoProfile -ExecutionPolicy Bypass -File $invoke -RequestId $ridT -RepoRoot $repo 2>&1 | Out-Null
        if ($LASTEXITCODE -eq 0) { Write-Val 'VAL_TAMPER_FP=FAIL'; $fail++ } else { Write-Val 'VAL_TAMPER_FP=PASS' }

        # 8) wrong job_id binding
        $state = Read-ElevatedOpState -Path $realState
        $ridJ = 'eop_val_job'
        $null = New-TestApprovedRequest -State $state -RequestId $ridJ -Token '7777777777777777' `
            -JobId 'JOB-OTHER' -RepoIdentity $repoIdentity -Workspace $workspace -Cwd $workspace -Label 'job'
        Save-ElevatedOpState -Path $realState -State $state
        & powershell -NoProfile -ExecutionPolicy Bypass -File $invoke -RequestId $ridJ -RepoRoot $repo 2>&1 | Out-Null
        if ($LASTEXITCODE -eq 0) { Write-Val 'VAL_JOB_BIND=FAIL'; $fail++ } else { Write-Val 'VAL_JOB_BIND=PASS' }

        # 9) DryRun send
        $send = Join-Path $here 'Send-TelegramElevatedOpApprovalRequest.ps1'
        & powershell -NoProfile -ExecutionPolicy Bypass -File $send -DryRun -ForceNew -Label 'dry' -RepoRoot $repo
        if ($LASTEXITCODE -ne 0) { Write-Val 'VAL_SEND_DRY=FAIL'; $fail++ } else { Write-Val 'VAL_SEND_DRY=PASS' }

        # echo result constant check from consume1
        if (Test-Path $realResult) {
            $rj = Get-Content -LiteralPath $realResult -Raw -Encoding UTF8 | ConvertFrom-Json
            if ([string]$rj.result -ne 'CURSOR_TELEGRAM_ELEVATED_OP_POC_OK') {
                Write-Val 'VAL_ECHO_CONST=FAIL'; $fail++
            }
            else { Write-Val 'VAL_ECHO_CONST=PASS' }
        }
        else { Write-Val 'VAL_ECHO_CONST=FAIL'; $fail++ }
    }
    finally {
        Restore-RealState
    }

    $liveResult = 'NOT_RUN'
    $liveRequestId = ''
    if ($LiveTelegram) {
        Write-Val 'LIVE_TELEGRAM=START'
        Write-Val 'LIVE_TELEGRAM_NOTE=Press Approve or Reject on Android for the elevated-op message.'
        $send = Join-Path $here 'Send-TelegramElevatedOpApprovalRequest.ps1'
        $sendLog = Join-Path $env:TEMP ('eop-live-send-' + [guid]::NewGuid().ToString('N') + '.log')
        $pSend = Start-Process -FilePath 'powershell.exe' -ArgumentList @(
            '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $send,
            '-ForceNew', '-Label', 'live-poc', '-RepoRoot', $repo, '-ExpiryMinutes', '5'
        ) -Wait -PassThru -NoNewWindow -RedirectStandardOutput $sendLog -RedirectStandardError ($sendLog + '.err')
        if (Test-Path $sendLog) {
            Get-Content -LiteralPath $sendLog -Encoding UTF8 | ForEach-Object {
                Write-Val $_
                if ($_ -match '^REQUEST_ID=(.+)$') { $liveRequestId = $Matches[1].Trim() }
            }
        }
        if ([string]::IsNullOrWhiteSpace($liveRequestId)) {
            # Fallback: newest PENDING request for this Job.
            $stNow = Read-ElevatedOpState -Path (Get-ElevatedOpStatePath -Repo $repo)
            foreach ($rid in @($stNow.requests.Keys | Sort-Object)) {
                $rr = $stNow.requests[$rid]
                if ([string](Get-EopProperty $rr 'job_id') -eq $jobId -and
                    [string](Get-EopProperty $rr 'status') -eq 'PENDING' -and
                    [string](Get-EopProperty $rr 'label') -eq 'live-poc') {
                    $liveRequestId = $rid
                }
            }
        }
        if ([string]::IsNullOrWhiteSpace($liveRequestId) -or $pSend.ExitCode -ne 0) {
            Write-Val 'LIVE_TELEGRAM=FAIL'
            Write-Val ("REASON=SEND_FAILED exit={0}" -f $pSend.ExitCode)
            $fail++
            $liveResult = 'SEND_FAILED'
        }
        else {
            $recvScript = Join-Path $here 'Receive-TelegramElevatedOpApprovals.ps1'
            & powershell -NoProfile -ExecutionPolicy Bypass -File $recvScript `
                -WaitRequestId $liveRequestId -MaxWaitSeconds $LiveWaitSeconds -LongPollSeconds 20 -RepoRoot $repo
            $recvCode = $LASTEXITCODE
            $state = Read-ElevatedOpState -Path (Get-ElevatedOpStatePath -Repo $repo)
            $st = ''
            if ($state.requests.ContainsKey($liveRequestId)) {
                $st = [string](Get-EopProperty $state.requests[$liveRequestId] 'status')
            }
            Write-Val ("LIVE_STATUS={0}" -f $st)
            if ($recvCode -eq 3) {
                $liveResult = 'TIMEOUT'
                Write-Val 'LIVE_TELEGRAM=TIMEOUT'
                $fail++
            }
            elseif ($LiveExpect -eq 'approve' -and $st -eq 'APPROVED') {
                & powershell -NoProfile -ExecutionPolicy Bypass -File $invoke -RequestId $liveRequestId -RepoRoot $repo
                if ($LASTEXITCODE -eq 0) {
                    & powershell -NoProfile -ExecutionPolicy Bypass -File $invoke -RequestId $liveRequestId -RepoRoot $repo 2>&1 | Out-Null
                    if ($LASTEXITCODE -eq 0) {
                        Write-Val 'LIVE_SECOND_CONSUME=FAIL'; $fail++; $liveResult = 'SECOND_CONSUME_LEAK'
                    }
                    else {
                        Write-Val 'LIVE_TELEGRAM=PASS_APPROVE_CONSUME'
                        $liveResult = 'APPROVE_CONSUME_OK'
                    }
                }
                else {
                    Write-Val 'LIVE_CONSUME=FAIL'; $fail++; $liveResult = 'CONSUME_FAILED'
                }
            }
            elseif ($LiveExpect -eq 'reject' -and $st -eq 'REJECTED') {
                & powershell -NoProfile -ExecutionPolicy Bypass -File $invoke -RequestId $liveRequestId -RepoRoot $repo 2>&1 | Out-Null
                if ($LASTEXITCODE -eq 0) {
                    Write-Val 'LIVE_REJECT_CONSUME_SHOULD_FAIL=FAIL'; $fail++; $liveResult = 'REJECT_CONSUME_LEAK'
                }
                else {
                    Write-Val 'LIVE_TELEGRAM=PASS_REJECT'
                    $liveResult = 'REJECT_OK'
                }
            }
            else {
                Write-Val 'LIVE_TELEGRAM=UNEXPECTED_STATUS'
                $liveResult = ('UNEXPECTED_' + $st)
                $fail++
            }
        }
    }

    Write-Val ("LIVE_RESULT={0}" -f $liveResult)
    Write-Val ("LIVE_REQUEST_ID={0}" -f $liveRequestId)

    # --- DISPATCH-013 VAL_ELEVATED_BIND_MATCH ---
    $eopBindFx = Join-Path $env:TEMP ('eop-bind-' + [guid]::NewGuid().ToString('n'))
    New-Item -ItemType Directory -Force -Path $eopBindFx | Out-Null
    try {
        if (-not (Get-Command Clear-PipelineRepoBindingCache -ErrorAction SilentlyContinue)) {
            . (Join-Path $here 'RepoBindingCommon.ps1')
        }
        $bindCfg = Join-Path $eopBindFx 'repo-binding.json'
        $utf8nb = New-Object System.Text.UTF8Encoding $false
        [System.IO.File]::WriteAllText($bindCfg, ((@{ repo = 'example/served-repo'; bound_at_utc = '2026-11-14T00:00:00Z'; bound_by = 'fixture' } | ConvertTo-Json -Compress) + "`n"), $utf8nb)
        $env:PIPELINE_REPO_BINDING_PATH = $bindCfg
        Clear-PipelineRepoBindingCache
        $bound = Get-PipelineRepoBinding -RepoRoot $repo
        if (-not $bound.Ok -or [string]$bound.Repo -ne 'example/served-repo') {
            Write-Val ("VAL_ELEVATED_BIND_MATCH=FAIL bind={0}/{1}" -f $bound.Ok, $bound.Repo); $fail++
        }
        else {
            $rid = 'eop-bind-' + [guid]::NewGuid().ToString('n').Substring(0, 12)
            $tok = New-ElevatedOpToken
            $label = 'bind-match'
            $fp = Get-EchoFixtureFingerprint -JobId $jobId -RepoIdentity 'example/served-repo' `
                -WorkspaceRoot $workspace -Cwd $workspace -Label $label
            $stBind = New-EmptyElevatedOpState
            if (-not $stBind) { $stBind = Read-ElevatedOpState -Path (Get-ElevatedOpStatePath -Repo $repo) }
            # Use real state path briefly
            $realState = Get-ElevatedOpStatePath -Repo $repo
            $bak = $null
            if (Test-Path $realState) { $bak = Get-Content -LiteralPath $realState -Raw -Encoding UTF8 }
            $stateObj = Read-ElevatedOpState -Path $realState
            Set-ElevatedOpRequest -State $stateObj -RequestId $rid -Fields @{
                request_id          = $rid
                job_id              = $jobId
                machine             = 'validation'
                agent_role          = 'gamma'
                repo                = 'example/served-repo'
                workspace_root      = $workspace
                cwd                 = $workspace
                op_schema           = 'ECHO_FIXTURE'
                label               = $label
                command_fingerprint = $fp
                nonce               = $tok
                approval_token      = $tok
                status              = 'APPROVED'
                decision            = 'approve'
                reason              = ''
                created_at          = (Get-Date).ToString('o')
                expires_at          = (Get-Date).AddMinutes(10).ToString('o')
                decided_at          = (Get-Date).ToString('o')
                consumer            = ''
            }
            $stateObj.tokens[$tok] = $rid
            Save-ElevatedOpState -Path $realState -State $stateObj
            $invoke = Join-Path $here 'Invoke-ElevatedOp.ps1'
            & powershell -NoProfile -ExecutionPolicy Bypass -File $invoke -RequestId $rid -RepoRoot $repo -DryRun
            $code = $LASTEXITCODE
            if ($code -eq 0) { Write-Val 'VAL_ELEVATED_BIND_MATCH=PASS' }
            else { Write-Val ("VAL_ELEVATED_BIND_MATCH=FAIL exit={0}" -f $code); $fail++ }
            if ($null -ne $bak) {
                [System.IO.File]::WriteAllText($realState, $bak, (New-Object System.Text.UTF8Encoding $true))
            }
            elseif (Test-Path $realState) { Remove-Item -Force $realState -ErrorAction SilentlyContinue }
        }
    }
    catch {
        Write-Val ("VAL_ELEVATED_BIND_MATCH=FAIL err={0}" -f $_.Exception.Message)
        $fail++
    }
    finally {
        Remove-Item Env:PIPELINE_REPO_BINDING_PATH -ErrorAction SilentlyContinue
        if (Get-Command Clear-PipelineRepoBindingCache -ErrorAction SilentlyContinue) { Clear-PipelineRepoBindingCache }
        try { Remove-Item -LiteralPath $eopBindFx -Recurse -Force -ErrorAction SilentlyContinue } catch { }
    }

    if ($fail -eq 0) {
        Write-Val 'EOP_VALIDATION=PASS'
        exit 0
    }
    Write-Val ("EOP_VALIDATION=FAIL count={0}" -f $fail)
    exit 1
}
catch {
    Write-Val 'EOP_VALIDATION=FAIL'
    Write-Val 'REASON=SCRIPT_ERROR'
    Write-Val ("DETAIL={0}" -f $_.Exception.Message)
    exit 1
}
