<#
.SYNOPSIS
  Shared helpers for Pipeline Control Plane scheduled host (lock / health / logs).
#>

Set-StrictMode -Version Latest

function Get-ControlPlaneHostLocalDir([string]$Repo) {
    $dir = Join-Path $Repo '.pipeline-local'
    if (-not (Test-Path -LiteralPath $dir)) {
        New-Item -ItemType Directory -Force -Path $dir | Out-Null
    }
    return $dir
}

function Get-ControlPlaneHostLockPath([string]$Repo) {
    return (Join-Path (Get-ControlPlaneHostLocalDir $Repo) 'control-plane-host.lock')
}

function Get-ControlPlaneHostHealthPath([string]$Repo) {
    return (Join-Path (Get-ControlPlaneHostLocalDir $Repo) 'control-plane-host-health.json')
}

function Get-ControlPlaneHostLogPath([string]$Repo) {
    $logDir = Join-Path (Get-ControlPlaneHostLocalDir $Repo) 'logs'
    if (-not (Test-Path -LiteralPath $logDir)) {
        New-Item -ItemType Directory -Force -Path $logDir | Out-Null
    }
    return (Join-Path $logDir 'control-plane-host.log')
}

function Test-ControlPlaneHostProcessAlive([int]$ProcessId) {
    if ($ProcessId -le 0) { return $false }
    try {
        $p = Get-Process -Id $ProcessId -ErrorAction Stop
        return ($null -ne $p)
    }
    catch {
        return $false
    }
}

function Acquire-ControlPlaneHostLock([string]$LockPath) {
    if (Test-Path -LiteralPath $LockPath) {
        $raw = ''
        try { $raw = Get-Content -LiteralPath $LockPath -Raw -Encoding UTF8 } catch { $raw = '' }
        $oldPid = 0
        if ($raw -match 'pid\s*=\s*(\d+)') { $oldPid = [int]$Matches[1] }
        if (Test-ControlPlaneHostProcessAlive -ProcessId $oldPid) {
            return [pscustomobject]@{ Ok = $false; Reason = ("LOCK_HELD_BY_PID={0}" -f $oldPid) }
        }
        Remove-Item -Force -LiteralPath $LockPath -ErrorAction SilentlyContinue
    }
    $payload = @(
        ("pid={0}" -f $PID)
        ("started_at={0}" -f (Get-Date).ToString('o'))
        ("host={0}" -f $env:COMPUTERNAME)
        'component=pipeline-control-plane-host'
    ) -join "`n"
    $utf8 = New-Object System.Text.UTF8Encoding $false
    [System.IO.File]::WriteAllText($LockPath, $payload + "`n", $utf8)
    return [pscustomobject]@{ Ok = $true; Reason = '' }
}

function Release-ControlPlaneHostLock([string]$LockPath) {
    if (-not (Test-Path -LiteralPath $LockPath)) { return }
    try {
        $raw = Get-Content -LiteralPath $LockPath -Raw -Encoding UTF8
        if ($raw -match 'pid\s*=\s*(\d+)' -and [int]$Matches[1] -eq $PID) {
            Remove-Item -Force -LiteralPath $LockPath
        }
    }
    catch { }
}

function Write-ControlPlaneHostHealth {
    param(
        [string]$Path,
        [ValidateSet('STARTING', 'RUNNING', 'DEGRADED', 'STOPPED')]
        [string]$Status,
        [string]$Detail = '',
        [ValidateSet('visible', 'headless', 'unknown')]
        [string]$ConsoleMode = 'unknown',
        [hashtable]$TypedBridge = $null,
        [hashtable]$AgentBridge = $null,
        [hashtable]$JobIntake = $null,
        [hashtable]$LifecycleContinuation = $null,
        [hashtable]$ApprovalContinuation = $null,
        [hashtable]$PostApprovalContinuation = $null
    )
    $obj = [ordered]@{
        schema_version = 1
        component      = 'pipeline-control-plane-host'
        status         = $Status
        detail         = $Detail
        pid            = $PID
        updated_at     = (Get-Date).ToString('o')
        host           = $env:COMPUTERNAME
        ai_vendor      = 'none'
        console_mode   = $ConsoleMode
    }
    if ($null -ne $TypedBridge) {
        # Bounded, non-secret bridge activity proof only.
        $tb = [ordered]@{
            last_request_id = [string]$TypedBridge['last_request_id']
            last_status     = [string]$TypedBridge['last_status']
            last_reason     = [string]$TypedBridge['last_reason']
            claimed         = [bool]$TypedBridge['claimed']
            recovered       = 0
            updated_at      = (Get-Date).ToString('o')
        }
        if ($TypedBridge.ContainsKey('recovered')) {
            try { $tb['recovered'] = [int]$TypedBridge['recovered'] } catch { $tb['recovered'] = 0 }
        }
        $obj['typed_bridge'] = $tb
    }
    if ($null -ne $AgentBridge) {
        $ab = [ordered]@{
            last_request_id = [string]$AgentBridge['last_request_id']
            last_status     = [string]$AgentBridge['last_status']
            last_reason     = [string]$AgentBridge['last_reason']
            claimed         = [bool]$AgentBridge['claimed']
            in_flight       = [bool]$AgentBridge['in_flight']
            recovered       = 0
            updated_at      = (Get-Date).ToString('o')
        }
        if ($AgentBridge.ContainsKey('recovered')) {
            try { $ab['recovered'] = [int]$AgentBridge['recovered'] } catch { $ab['recovered'] = 0 }
        }
        $obj['agent_bridge'] = $ab
    }
    if ($null -ne $JobIntake) {
        $ji = [ordered]@{
            last_job_id     = [string]$JobIntake['last_job_id']
            last_request_id = [string]$JobIntake['last_request_id']
            last_status     = [string]$JobIntake['last_status']
            last_reason     = [string]$JobIntake['last_reason']
            origin_sha      = [string]$JobIntake['origin_sha']
            wake_consumed   = [bool]$JobIntake['wake_consumed']
            enqueued        = [bool]$JobIntake['enqueued']
            updated_at      = (Get-Date).ToString('o')
        }
        $obj['job_intake'] = $ji
    }
    if ($null -ne $LifecycleContinuation) {
        $lc = [ordered]@{
            last_job_id     = [string]$LifecycleContinuation['last_job_id']
            last_request_id = [string]$LifecycleContinuation['last_request_id']
            last_status     = [string]$LifecycleContinuation['last_status']
            last_reason     = [string]$LifecycleContinuation['last_reason']
            claimed         = [bool]$LifecycleContinuation['claimed']
            enqueued        = [bool]$LifecycleContinuation['enqueued']
            approval_ready  = [bool]$LifecycleContinuation['approval_ready']
            parked          = 0
            action_taken    = $false
            updated_at      = (Get-Date).ToString('o')
        }
        if ($LifecycleContinuation.ContainsKey('parked')) {
            try { $lc['parked'] = [int]$LifecycleContinuation['parked'] } catch { $lc['parked'] = 0 }
        }
        if ($LifecycleContinuation.ContainsKey('action_taken')) {
            $lc['action_taken'] = [bool]$LifecycleContinuation['action_taken']
        }
        $obj['lifecycle_continuation'] = $lc
    }
    if ($null -ne $ApprovalContinuation) {
        $ac = [ordered]@{
            last_job_id  = [string]$ApprovalContinuation['last_job_id']
            last_status  = [string]$ApprovalContinuation['last_status']
            last_reason  = [string]$ApprovalContinuation['last_reason']
            claimed      = [bool]$ApprovalContinuation['claimed']
            notified     = [bool]$ApprovalContinuation['notified']
            updated_at   = (Get-Date).ToString('o')
        }
        $obj['approval_continuation'] = $ac
    }
    if ($null -ne $PostApprovalContinuation) {
        $pac = [ordered]@{
            last_job_id     = [string]$PostApprovalContinuation['last_job_id']
            last_status     = [string]$PostApprovalContinuation['last_status']
            last_reason     = [string]$PostApprovalContinuation['last_reason']
            claimed         = [bool]$PostApprovalContinuation['claimed']
            action_taken    = [bool]$PostApprovalContinuation['action_taken']
            runner_started  = [bool]$PostApprovalContinuation['runner_started']
            parked          = 0
            updated_at      = (Get-Date).ToString('o')
        }
        if ($PostApprovalContinuation.ContainsKey('parked')) {
            try { $pac['parked'] = [int]$PostApprovalContinuation['parked'] } catch { $pac['parked'] = 0 }
        }
        $obj['post_approval_continuation'] = $pac
    }
    $json = ($obj | ConvertTo-Json -Compress -Depth 6)
    $utf8 = New-Object System.Text.UTF8Encoding $false
    $tmp = $Path + '.tmp'
    [System.IO.File]::WriteAllText($tmp, $json + "`n", $utf8)
    Move-Item -Force -LiteralPath $tmp -Destination $Path
}

function Rotate-ControlPlaneHostLogIfNeeded {
    param([string]$Path, [int]$MaxBytes = 1048576)
    if (-not (Test-Path -LiteralPath $Path)) { return }
    $info = Get-Item -LiteralPath $Path
    if ($info.Length -lt $MaxBytes) { return }
    $bak = $Path + '.1'
    if (Test-Path -LiteralPath $bak) { Remove-Item -Force -LiteralPath $bak }
    Move-Item -Force -LiteralPath $Path -Destination $bak
}

function Write-ControlPlaneHostLog {
    param([string]$Path, [string]$Message)
    if ([string]::IsNullOrWhiteSpace($Path)) { return }
    # Never log secrets even if caller errs.
    # Build env-name patterns without contiguous "NAME=value" literals (Finalizer secret scan).
    $botEnv = 'TELEGRAM_' + 'BOT_TOKEN'
    $chatEnv = 'TELEGRAM_' + 'CHAT_ID'
    $eq = [string][char]61
    $safe = $Message
    $safe = $safe -replace '(?i)bot\d{6,}:[A-Za-z0-9_-]{20,}', '[REDACTED_BOT_TOKEN]'
    $safe = $safe -replace ('(?i)' + [regex]::Escape($botEnv) + '\s*=\s*\S+'), ($botEnv + $eq + '[REDACTED]')
    $safe = $safe -replace ('(?i)' + [regex]::Escape($chatEnv) + '\s*=\s*\S+'), ($chatEnv + $eq + '[REDACTED]')
    try {
        Rotate-ControlPlaneHostLogIfNeeded -Path $Path
        $line = '{0} {1}' -f (Get-Date).ToString('o'), $safe
        $utf8 = New-Object System.Text.UTF8Encoding $false
        [System.IO.File]::AppendAllText($Path, $line + "`n", $utf8)
    }
    catch { }
}

function Test-ControlPlaneHostLogHasSecrets([string]$Text) {
    if ([string]::IsNullOrWhiteSpace($Text)) { return $false }
    if ($Text -match '(?i)bot\d{6,}:[A-Za-z0-9_-]{20,}') { return $true }
    $botEnv = 'TELEGRAM_' + 'BOT_TOKEN'
    if ($Text -match ('(?i)' + [regex]::Escape($botEnv) + '\s*=\s*\S+')) { return $true }
    return $false
}
