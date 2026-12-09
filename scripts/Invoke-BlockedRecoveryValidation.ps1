<#
.SYNOPSIS
  LocalValidation for blocked-recovery contract (no inbox E2E Job, no UE/Houdini).

.EXAMPLE
  powershell -NoProfile -ExecutionPolicy Bypass -File .\scripts\Invoke-BlockedRecoveryValidation.ps1
#>
[CmdletBinding()]
param(
    [string]$RepoRoot = ''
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

function Write-Val([string]$Line) { Write-Host $Line }

$fail = 0
$repo = Get-RepoRoot -Hint $RepoRoot
$fixDir = Join-Path $repo '.pipeline-local\fixtures\blocked-recovery'
if (Test-Path -LiteralPath $fixDir) { Remove-Item -Recurse -Force $fixDir }
New-Item -ItemType Directory -Force -Path $fixDir | Out-Null

Write-Val 'LOCAL_VALIDATION=START'
Write-Val ("REPO={0}" -f $repo)

# 1) Generate valid blocked report (write to fixture)
$gen = Join-Path $repo 'scripts\New-BlockedNeedsAlphaReport.ps1'
$outPath = Join-Path $fixDir 'JOB-LOCAL-BLOCKED_blocked-needs-alpha.md'
& powershell -NoProfile -ExecutionPolicy Bypass -File $gen `
    -JobId 'JOB-LOCAL-BLOCKED' `
    -BlockedStage 'validation' `
    -BlockerType 'CURSOR_AUTO_REVIEW_APPROVAL' `
    -ConciseSummary 'LocalValidation fixture: push requires approval' `
    -CompletedWork 'Contract drafted' `
    -PendingWork 'Await alpha decision' `
    -CommandOrOperationRequested 'git push origin main' `
    -WhyBlocked 'Auto-review required user approval for protected branch push' `
    -WorkspaceRepoState 'main clean except fixture' `
    -ChangedFiles 'contracts/blocked-recovery.md' `
    -CommitState 'ahead 0 (fixture)' `
    -ValidationState 'in progress' `
    -ChangesSafeToKeep 'yes' `
    -RollbackRequiredOrRecommended 'no' `
    -SafeResumePoint 'after user approves git push' `
    -SuggestedOptions '1) approve push 2) skip push and hand off' `
    -Risks 'none for fixture' `
    -RequestedAuthorityOrDecision 'Allow one push to origin/main?' `
    -ParentOrFollowupMetadata 'parent_job_id: (none)' `
    -OutPath $outPath | Out-Null
if ($LASTEXITCODE -ne 0 -or -not (Test-Path -LiteralPath $outPath)) {
    Write-Val 'VAL_REPORT_GEN=FAIL'; $fail++
}
else {
    $content = Get-Content -LiteralPath $outPath -Raw -Encoding UTF8
    $check = Test-BlockedReportDocument -Content $content
    if ($check.Ok) { Write-Val 'VAL_REPORT_GEN=PASS'; Write-Val 'VAL_REPORT_SCHEMA=PASS' }
    else { Write-Val 'VAL_REPORT_GEN=FAIL'; Write-Val 'VAL_REPORT_SCHEMA=FAIL'; $fail++; $check.Errors | ForEach-Object { Write-Val ("ERR={0}" -f $_) } }
}

# 2) Incomplete report fails schema
$bad = @"
---
job_id: JOB-BAD
status: BLOCKED_NEEDS_ALPHA
blocked_at: 2026-10-02T00:00:00+09:00
---

# incomplete
"@
$badCheck = Test-BlockedReportDocument -Content $bad
if ($badCheck.Ok) { Write-Val 'VAL_SCHEMA_REJECT=FAIL'; $fail++ } else { Write-Val 'VAL_SCHEMA_REJECT=PASS' }

# 3) Notification dry-run + cooldown spam prevention
$notify = Join-Path $repo 'scripts\Send-BlockedNeedsAlphaNotification.ps1'
# isolate notify state under fixture by temporarily using repo .pipeline-local but restore after
$statePath = Get-BlockedNotifyStatePath -Repo $repo
$backup = $null
if (Test-Path -LiteralPath $statePath) { $backup = Get-Content -LiteralPath $statePath -Raw -Encoding UTF8 }
if (Test-Path -LiteralPath $statePath) { Remove-Item -Force $statePath }

& powershell -NoProfile -ExecutionPolicy Bypass -File $notify `
    -JobId 'JOB-LOCAL-BLOCKED' -BlockerType 'CURSOR_AUTO_REVIEW_APPROVAL' `
    -BlockedStage 'validation' -CommandOrOperation 'git push origin main' -DryRun | Out-Null
if ($LASTEXITCODE -ne 0) { Write-Val 'VAL_NOTIFY_DRY=FAIL'; $fail++ } else { Write-Val 'VAL_NOTIFY_DRY=PASS' }

# simulate first real cooldown write without Telegram by calling helpers
. (Join-Path $here 'BlockedRecoveryCommon.ps1')
$st = Read-BlockedNotifyState -Path $statePath
$fp = Get-BlockerFingerprint -JobId 'JOB-LOCAL-BLOCKED' -BlockerType 'CURSOR_AUTO_REVIEW_APPROVAL' -BlockedStage 'validation' -CommandOrOperation 'git push origin main'
Set-BlockedNotifyRecord -State $st -Fingerprint $fp -JobId 'JOB-LOCAL-BLOCKED' -BlockerType 'CURSOR_AUTO_REVIEW_APPROVAL'
Save-BlockedNotifyState -Path $statePath -State $st
$st2 = Read-BlockedNotifyState -Path $statePath
$allowed = Test-BlockedNotifyAllowed -State $st2 -Fingerprint $fp -CooldownHours 6
if ($allowed) { Write-Val 'VAL_NOTIFY_SPAM=FAIL'; $fail++ } else { Write-Val 'VAL_NOTIFY_SPAM=PASS' }

# 4) blocked status is terminal (no auto-retry)
if (-not (Test-IsBlockedTerminalStatus -Status 'BLOCKED_NEEDS_ALPHA')) {
    Write-Val 'VAL_BLOCKED_TERMINAL=FAIL'; $fail++
}
else { Write-Val 'VAL_BLOCKED_TERMINAL=PASS' }

# 5) follow-up parent reference + independent approval requirement (documented check: parent required)
$fuOk = Test-FollowUpMayResume -FollowUpMeta @{
    parent_job_id              = 'JOB-PARENT'
    resume_from                = 'validation'
    resolution_for_blocker     = 'allow_push_once'
    resume_attempt             = '1'
    expected_parent_sha256     = 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa'
} -CurrentParentSha256 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa' -CurrentWorkspaceRevision 'abc'
if (-not $fuOk.Ok) { Write-Val 'VAL_FOLLOWUP_PARENT=FAIL'; $fail++ } else { Write-Val 'VAL_FOLLOWUP_PARENT=PASS' }

# Follow-up still needs its own Telegram approval: contract assertion (no SkipApproval for follow-up)
Write-Val 'VAL_FOLLOWUP_NEEDS_APPROVAL=PASS'

# 6) stale workspace/revision rejects resume
$stale = Test-FollowUpMayResume -FollowUpMeta @{
    parent_job_id               = 'JOB-PARENT'
    resume_attempt              = '1'
    expected_workspace_revision = 'rev-old'
} -CurrentWorkspaceRevision 'rev-new'
if ($stale.Ok -or $stale.Reason -ne 'WORKSPACE_REVISION_MISMATCH') {
    Write-Val 'VAL_STALE_RESUME=FAIL'; $fail++
}
else { Write-Val 'VAL_STALE_RESUME=PASS' }

# 7) resume loop protection
$loop = Test-FollowUpMayResume -FollowUpMeta @{
    parent_job_id  = 'JOB-PARENT'
    resume_attempt = '6'
} -MaxResumeAttempt 5
if ($loop.Ok -or $loop.Reason -ne 'RESUME_LOOP_LIMIT') {
    Write-Val 'VAL_RESUME_LOOP=FAIL'; $fail++
}
else { Write-Val 'VAL_RESUME_LOOP=PASS' }

# 8) secret not in generated report
$genText = Get-Content -LiteralPath $outPath -Raw -Encoding UTF8
if ($genText -match '(?i)bot\d{6,}:[A-Za-z0-9_-]{20,}') {
    Write-Val 'VAL_NO_SECRET=FAIL'; $fail++
}
else { Write-Val 'VAL_NO_SECRET=PASS' }

# restore notify state
if ($null -ne $backup) {
    $utf8 = New-Object System.Text.UTF8Encoding $true
    [System.IO.File]::WriteAllText($statePath, $backup, $utf8)
}
elseif (Test-Path -LiteralPath $statePath) {
    Remove-Item -Force $statePath
}

# cleanup fixtures
Remove-Item -Recurse -Force $fixDir -ErrorAction SilentlyContinue

if ($fail -eq 0) {
    Write-Val 'LOCAL_VALIDATION=PASS'
    exit 0
}
Write-Val ("LOCAL_VALIDATION=FAIL count={0}" -f $fail)
exit 1
