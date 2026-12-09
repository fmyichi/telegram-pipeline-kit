<#
.SYNOPSIS
  Consume one APPROVED elevated-op request and run the hard-coded ECHO_FIXTURE action.

.DESCRIPTION
  Never executes Telegram text. Never Invoke-Expression.
  Sole PoC schema: ECHO_FIXTURE -> constant CURSOR_TELEGRAM_ELEVATED_OP_POC_OK.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$RequestId,
    [string]$JobId = 'JOB-CURSOR-TELEGRAM-ELEVATED-OP-POC-001',
    [string]$RepoRoot = '',
    [switch]$DryRun
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$here = Split-Path -Parent $PSCommandPath
. (Join-Path $here 'RepoBindingCommon.ps1')
. (Join-Path $here 'ApprovalGateCommon.ps1')
. (Join-Path $here 'ElevatedOpCommon.ps1')

function Get-RepoRoot([string]$Hint) {
    if (-not [string]::IsNullOrWhiteSpace($Hint)) {
        return (Resolve-Path -LiteralPath $Hint).Path
    }
    return (Resolve-Path -LiteralPath (Join-Path $here '..')).Path
}

$lock = $null
try {
    $repo = Get-RepoRoot -Hint $RepoRoot
    $bind = Get-PipelineRepoBinding -RepoRoot $repo
    if (-not $bind.Ok -or [string]::IsNullOrWhiteSpace([string]$bind.Repo)) {
        Write-Host 'EOP_EXEC=FAILED'
        Write-Host ("REASON=BINDING_{0}" -f $(if ($bind.Reason) { $bind.Reason } else { 'UNRESOLVED' }))
        exit 1
    }
    $repoIdentity = [string]$bind.Repo
    $workspace = Get-NormalizedPath $repo
    $cwd = $workspace
    $statePath = Get-ElevatedOpStatePath -Repo $repo
    $lockPath = Get-ElevatedOpLockPath -Repo $repo

    $lock = Enter-ElevatedOpLock -LockPath $lockPath -TimeoutMs 10000
    $state = Read-ElevatedOpState -Path $statePath

    if (-not $state.requests.ContainsKey($RequestId)) {
        Write-Host 'EOP_EXEC=FAILED'
        Write-Host 'REASON=REQUEST_NOT_FOUND'
        exit 1
    }

    $req = ConvertTo-StringHashtable $state.requests[$RequestId]
    $label = [string](Get-EopProperty $req 'label')
    $expectedFp = Get-EchoFixtureFingerprint -JobId $JobId -RepoIdentity $repoIdentity `
        -WorkspaceRoot $workspace -Cwd $cwd -Label $label

    # Prefer stored fingerprint match against recomputation at consume-time workspace.
    $check = Test-CanConsumeElevatedOp -Req $req -ExpectedJobId $JobId `
        -ExpectedRepoIdentity $repoIdentity -ExpectedWorkspace $workspace `
        -ExpectedCwd $cwd -ExpectedFingerprint ([string](Get-EopProperty $req 'command_fingerprint'))

    if (-not $check.Ok) {
        if ($check.Reason -eq 'EXPIRED_AT_CONSUME') {
            Set-ElevatedOpRequest -State $state -RequestId $RequestId -Fields @{
                status = 'EXPIRED'; reason = 'EXPIRED_AT_CONSUME'
            }
            Save-ElevatedOpState -Path $statePath -State $state
        }
        Write-Host 'EOP_EXEC=FAILED'
        Write-Host ("REASON={0}" -f $check.Reason)
        exit 1
    }

    # Also require consume-time recomputed fingerprint equals stored (binds current workspace).
    if ($expectedFp.ToLowerInvariant() -ne ([string](Get-EopProperty $req 'command_fingerprint')).ToLowerInvariant()) {
        Write-Host 'EOP_EXEC=FAILED'
        Write-Host 'REASON=FINGERPRINT_MISMATCH'
        exit 1
    }

    if ($DryRun) {
        Write-Host 'EOP_EXEC=DRY_RUN'
        Write-Host ("REQUEST_ID={0}" -f $RequestId)
        Write-Host 'RESULT=CURSOR_TELEGRAM_ELEVATED_OP_POC_OK'
        exit 0
    }

    $chatId = [string](Get-EopProperty $req 'telegram_chat_id')
    $msgId = [string](Get-EopProperty $req 'message_id')
    $schema = [string](Get-EopProperty $req 'op_schema')
    if ([string]::IsNullOrWhiteSpace($schema)) { $schema = 'ECHO_FIXTURE' }

    Set-ElevatedOpRequest -State $state -RequestId $RequestId -Fields @{
        status      = 'CONSUMED'
        consumed_at = (Get-Date).ToString('o')
        consumer    = 'Invoke-ElevatedOp.ps1'
    }
    Save-ElevatedOpState -Path $statePath -State $state
    Exit-ElevatedOpLock $lock
    $lock = $null

    $action = Invoke-EchoFixtureAction -Repo $repo -RequestId $RequestId -Label $label

    # Best-effort Telegram UX: remove buttons / show CONSUMED (never blocks fixture success).
    try {
        $bot = Get-PipelineEnvValue -Name 'TELEGRAM_BOT_TOKEN'
        $finalText = Build-ElevatedOpFinalText -UxStatus 'CONSUMED' -RequestId $RequestId `
            -OpSchema $schema -JobId $JobId
        $ux = Update-ElevatedOpTelegramUx -BotToken $bot -ChatId $chatId -MessageId $msgId -Text $finalText
        Write-Host ("UX_EDIT ok={0} reason={1}" -f $ux.Ok, $ux.Reason)
    }
    catch {
        Write-Host 'UX_EDIT ok=False reason=EXCEPTION'
    }
    finally { $bot = $null }

    Write-Host 'EOP_EXEC=OK'
    Write-Host ("REQUEST_ID={0}" -f $RequestId)
    Write-Host ("RESULT={0}" -f $action.Result)
    Write-Host ("RESULT_PATH={0}" -f $action.ResultPath)
    exit 0
}
catch {
    Write-Host 'EOP_EXEC=FAILED'
    Write-Host 'REASON=SCRIPT_ERROR'
    Write-Host ("DETAIL={0}" -f $_.Exception.Message)
    exit 1
}
finally {
    Exit-ElevatedOpLock $lock
}
