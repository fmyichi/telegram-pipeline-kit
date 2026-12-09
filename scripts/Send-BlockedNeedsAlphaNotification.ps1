<#
.SYNOPSIS
  Send a short NEEDS_ALPHA Telegram notification for BLOCKED_NEEDS_ALPHA (spam-throttled).
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$JobId,
    [Parameter(Mandatory = $true)][string]$BlockerType,
    [string]$BlockedStage = '',
    [string]$CommandOrOperation = '',
    [string]$Agent = 'gamma / Unreal',
    [string]$ReportPathHint = 'docs/reports/<job_id>_blocked-needs-alpha.md',
    [string]$RepoRoot = '',
    [int]$CooldownHours = 6,
    [switch]$Force,
    [switch]$DryRun
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$here = Split-Path -Parent $PSCommandPath
. (Join-Path $here 'BlockedRecoveryCommon.ps1')

function Get-RepoRoot([string]$Hint) {
    if (-not [string]::IsNullOrWhiteSpace($Hint)) {
        return (Resolve-Path -LiteralPath $Hint).Path
    }
    return (Resolve-Path -LiteralPath (Join-Path $here '..')).Path
}

function Escape-SingleQuoted([string]$Value) {
    if ($null -eq $Value) { return '' }
    return $Value.Replace("'", "''")
}

try {
    $repo = Get-RepoRoot -Hint $RepoRoot
    $fp = Get-BlockerFingerprint -JobId $JobId -BlockerType $BlockerType -BlockedStage $BlockedStage -CommandOrOperation $CommandOrOperation
    $statePath = Get-BlockedNotifyStatePath -Repo $repo
    $state = Read-BlockedNotifyState -Path $statePath

    if (-not $Force -and -not (Test-BlockedNotifyAllowed -State $state -Fingerprint $fp -CooldownHours $CooldownHours)) {
        Write-Host 'BLOCKED_NOTIFY=SKIPPED_COOLDOWN'
        Write-Host ("FINGERPRINT={0}" -f $fp)
        exit 0
    }

    # Finding 3 / 5: NEEDS_ALPHA English body; machine reason only via Result (trailing code).
    $reasonPlain = 'Work stopped safely. Report saved to GitHub.'
    if (-not [string]::IsNullOrWhiteSpace($BlockedStage)) {
        $reasonPlain = ('Work stopped at {0}.' -f $BlockedStage.Trim())
    }
    elseif (-not [string]::IsNullOrWhiteSpace($CommandOrOperation)) {
        $reasonPlain = ('Work stopped during {0}.' -f $CommandOrOperation.Trim())
    }
    $result = $BlockerType
    if ([string]::IsNullOrWhiteSpace($result)) { $result = 'BLOCKED_NEEDS_ALPHA' }
    $next = 'No action needed — α will handle it in chat.'
    $notify = Join-Path $repo 'scripts\Send-TelegramActionableNotification.ps1'
    if (-not (Test-Path -LiteralPath $notify)) { throw 'Send-TelegramActionableNotification.ps1 missing' }

    $parts = New-Object System.Collections.Generic.List[string]
    [void]$parts.Add("& `"$notify`"")
    [void]$parts.Add("-Type 'NEEDS_ALPHA'")
    [void]$parts.Add(("-Agent '{0}'" -f (Escape-SingleQuoted $Agent)))
    [void]$parts.Add(("-JobId '{0}'" -f (Escape-SingleQuoted $JobId)))
    [void]$parts.Add(("-Summary '{0}'" -f (Escape-SingleQuoted $reasonPlain)))
    [void]$parts.Add(("-Result '{0}'" -f (Escape-SingleQuoted $result)))
    [void]$parts.Add(("-NextAction '{0}'" -f (Escape-SingleQuoted $next)))
    [void]$parts.Add(("-RepoRoot '{0}'" -f (Escape-SingleQuoted $repo)))
    if ($DryRun) { [void]$parts.Add('-DryRun') }
    $cmd = ($parts -join ' ')
    $encoded = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($cmd))
    & powershell -NoProfile -ExecutionPolicy Bypass -EncodedCommand $encoded
    $code = $LASTEXITCODE

    if ($code -eq 0) {
        Set-BlockedNotifyRecord -State $state -Fingerprint $fp -JobId $JobId -BlockerType $BlockerType
        if (-not $DryRun) {
            Save-BlockedNotifyState -Path $statePath -State $state
        }
        Write-Host 'BLOCKED_NOTIFY=OK'
        Write-Host ("FINGERPRINT={0}" -f $fp)
        Write-Host ("REPORT_HINT={0}" -f $ReportPathHint)
        exit 0
    }

    Write-Host 'BLOCKED_NOTIFY=FAILED'
    Write-Host ("NOTIFY_EXIT={0}" -f $code)
    exit $code
}
catch {
    Write-Host 'BLOCKED_NOTIFY=FAILED'
    Write-Host ("DETAIL={0}" -f $_.Exception.Message)
    exit 1
}