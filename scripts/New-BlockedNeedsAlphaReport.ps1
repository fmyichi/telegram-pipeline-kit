<#
.SYNOPSIS
  Create a BLOCKED_NEEDS_ALPHA Report that alpha can read without looking at the PC screen.

.EXAMPLE
  powershell -NoProfile -ExecutionPolicy Bypass -File .\scripts\New-BlockedNeedsAlphaReport.ps1 `
    -JobId JOB-X -BlockedStage git_push -BlockerType CURSOR_AUTO_REVIEW_APPROVAL `
    -ConciseSummary "git push needs user approval" -DryRun
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$JobId,
    [Parameter(Mandatory = $true)][string]$BlockedStage,
    [Parameter(Mandatory = $true)][string]$BlockerType,
    [Parameter(Mandatory = $true)][string]$ConciseSummary,
    [string]$CompletedWork = '(not specified)',
    [string]$PendingWork = '(not specified)',
    [string]$CommandOrOperationRequested = '(not specified)',
    [string]$WhyBlocked = '(not specified)',
    [string]$WorkspaceRepoState = '(not specified)',
    [string]$ChangedFiles = '(not specified)',
    [string]$CommitState = '(not specified)',
    [string]$ValidationState = '(not specified)',
    [string]$ChangesSafeToKeep = 'unknown',
    [string]$RollbackRequiredOrRecommended = 'unknown',
    [string]$SafeResumePoint = '(not specified)',
    [string]$SuggestedOptions = '(not specified)',
    [string]$Risks = '(not specified)',
    [string]$RequestedAuthorityOrDecision = '(not specified)',
    [string]$ParentOrFollowupMetadata = 'parent_job_id: (none)',
    [string]$ParentJobId = '',
    [string]$Agent = 'gamma',
    [string]$RepoRoot = '',
    [string]$OutPath = '',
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

function Escape-YamlScalar([string]$Value) {
    if ($null -eq $Value) { return "''" }
    $v = $Value -replace '\\', '\\\\' -replace "'", "''"
    if ($v -match '[:#\[\]\{\},&\*?|>!%@`]|^\s|\s$|\n') {
        return ("'{0}'" -f $v)
    }
    return $v
}

try {
    $repo = Get-RepoRoot -Hint $RepoRoot
    $blockedAt = (Get-Date).ToString('o')
    if ([string]::IsNullOrWhiteSpace($OutPath)) {
        $OutPath = Join-Path $repo ("docs\reports\{0}_blocked-needs-alpha.md" -f $JobId)
    }

    $sb = New-Object System.Text.StringBuilder
    [void]$sb.AppendLine('---')
    [void]$sb.AppendLine(('job_id: {0}' -f (Escape-YamlScalar $JobId)))
    [void]$sb.AppendLine('status: BLOCKED_NEEDS_ALPHA')
    [void]$sb.AppendLine(('blocked_at: {0}' -f (Escape-YamlScalar $blockedAt)))
    [void]$sb.AppendLine(('blocked_stage: {0}' -f (Escape-YamlScalar $BlockedStage)))
    [void]$sb.AppendLine(('blocker_type: {0}' -f (Escape-YamlScalar $BlockerType)))
    [void]$sb.AppendLine(('parent_job_id: {0}' -f (Escape-YamlScalar $ParentJobId)))
    [void]$sb.AppendLine('blocked_report_schema: blocked-recovery/v1')
    [void]$sb.AppendLine(('agent: {0}' -f (Escape-YamlScalar $Agent)))
    [void]$sb.AppendLine('---')
    [void]$sb.AppendLine('')
    [void]$sb.AppendLine(('# BLOCKED_NEEDS_ALPHA: {0}' -f $JobId))
    [void]$sb.AppendLine('')
    [void]$sb.AppendLine('Structured stop report for alpha. Do not include Secret / Token / Chat ID / credential values.')
    [void]$sb.AppendLine('')

    $sections = [ordered]@{
        concise_summary                     = $ConciseSummary
        completed_work                      = $CompletedWork
        pending_work                        = $PendingWork
        command_or_operation_requested      = $CommandOrOperationRequested
        why_blocked                         = $WhyBlocked
        workspace_repo_state                = $WorkspaceRepoState
        changed_files                       = $ChangedFiles
        commit_state                        = $CommitState
        validation_state                    = $ValidationState
        changes_safe_to_keep                = $ChangesSafeToKeep
        rollback_required_or_recommended    = $RollbackRequiredOrRecommended
        safe_resume_point                   = $SafeResumePoint
        suggested_options                   = $SuggestedOptions
        risks                               = $Risks
        requested_authority_or_decision     = $RequestedAuthorityOrDecision
        parent_or_followup_metadata         = $ParentOrFollowupMetadata
    }
    foreach ($key in $sections.Keys) {
        [void]$sb.AppendLine(('## {0}' -f $key))
        [void]$sb.AppendLine('')
        [void]$sb.AppendLine([string]$sections[$key])
        [void]$sb.AppendLine('')
    }

    $text = $sb.ToString()
    $check = Test-BlockedReportDocument -Content $text
    if (-not $check.Ok) {
        Write-Host 'BLOCKED_REPORT=SCHEMA_FAIL'
        $check.Errors | ForEach-Object { Write-Host ("SCHEMA_ERROR={0}" -f $_) }
        exit 1
    }

    if ($DryRun) {
        Write-Host 'BLOCKED_REPORT=DRY_RUN'
        Write-Host ("OUT_PATH={0}" -f $OutPath)
        Write-Host '-----BEGIN-----'
        Write-Host $text
        Write-Host '-----END-----'
        exit 0
    }

    $dir = Split-Path -Parent $OutPath
    if (-not (Test-Path -LiteralPath $dir)) {
        New-Item -ItemType Directory -Force -Path $dir | Out-Null
    }
    $utf8 = New-Object System.Text.UTF8Encoding $true
    [System.IO.File]::WriteAllText($OutPath, $text, $utf8)
    Write-Host 'BLOCKED_REPORT=OK'
    Write-Host ("OUT_PATH={0}" -f $OutPath)
    exit 0
}
catch {
    Write-Host 'BLOCKED_REPORT=FAILED'
    Write-Host ("DETAIL={0}" -f $_.Exception.Message)
    exit 1
}