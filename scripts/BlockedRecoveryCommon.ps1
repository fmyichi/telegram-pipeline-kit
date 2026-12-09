<#
.SYNOPSIS
  Shared helpers for BLOCKED_NEEDS_ALPHA recovery contract (dot-source only).
#>

Set-StrictMode -Version Latest

function Get-BlockedNotifyStatePath([string]$Repo) {
    return (Join-Path $Repo '.pipeline-local\blocked-notify-state.json')
}

function New-EmptyBlockedNotifyState {
    return @{
        version = 1
        entries = @{}
    }
}

function Read-BlockedNotifyState([string]$Path) {
    if (-not (Test-Path -LiteralPath $Path)) { return (New-EmptyBlockedNotifyState) }
    $raw = Get-Content -LiteralPath $Path -Raw -Encoding UTF8
    if ([string]::IsNullOrWhiteSpace($raw)) { return (New-EmptyBlockedNotifyState) }
    $obj = $raw | ConvertFrom-Json
    $entries = @{}
    if ($null -ne $obj.entries) {
        foreach ($p in $obj.entries.PSObject.Properties) { $entries[$p.Name] = $p.Value }
    }
    return @{ version = 1; entries = $entries }
}

function Save-BlockedNotifyState([string]$Path, [hashtable]$State) {
    $dir = Split-Path -Parent $Path
    if (-not (Test-Path -LiteralPath $dir)) {
        New-Item -ItemType Directory -Force -Path $dir | Out-Null
    }
    $out = [ordered]@{}
    foreach ($k in ($State.entries.Keys | Sort-Object)) {
        $e = $State.entries[$k]
        if ($e -is [hashtable]) {
            $ord = [ordered]@{}
            foreach ($jk in ($e.Keys | Sort-Object)) { $ord[$jk] = $e[$jk] }
            $out[$k] = $ord
        }
        else {
            $ord = [ordered]@{}
            foreach ($prop in $e.PSObject.Properties) { $ord[$prop.Name] = $prop.Value }
            $out[$k] = $ord
        }
    }
    $payload = [ordered]@{ version = 1; entries = $out }
    $json = $payload | ConvertTo-Json -Depth 8
    $utf8 = New-Object System.Text.UTF8Encoding $true
    [System.IO.File]::WriteAllText($Path, $json + "`n", $utf8)
}

function Get-BlockerFingerprint {
    param(
        [Parameter(Mandatory = $true)][string]$JobId,
        [Parameter(Mandatory = $true)][string]$BlockerType,
        [string]$BlockedStage = '',
        [string]$CommandOrOperation = ''
    )
    $material = (@($JobId.Trim().ToLowerInvariant(), $BlockerType.Trim().ToLowerInvariant(),
            $BlockedStage.Trim().ToLowerInvariant(), $CommandOrOperation.Trim().ToLowerInvariant()) -join '|')
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        $bytes = [System.Text.Encoding]::UTF8.GetBytes($material)
        $hash = $sha.ComputeHash($bytes)
        return ([System.BitConverter]::ToString($hash) -replace '-', '').ToLowerInvariant().Substring(0, 16)
    }
    finally { $sha.Dispose() }
}

function Test-BlockedNotifyAllowed {
    param(
        [hashtable]$State,
        [string]$Fingerprint,
        [int]$CooldownHours = 6
    )
    if (-not $State.entries.ContainsKey($Fingerprint)) { return $true }
    $e = $State.entries[$Fingerprint]
    $last = $null
    if ($e -is [hashtable]) { $last = [string]$e['last_notified_at'] }
    else { $last = [string]$e.last_notified_at }
    if ([string]::IsNullOrWhiteSpace($last)) { return $true }
    try {
        $dt = [datetime]::Parse($last, $null, [System.Globalization.DateTimeStyles]::RoundtripKind)
        return ((Get-Date) - $dt).TotalHours -ge $CooldownHours
    }
    catch { return $true }
}

function Set-BlockedNotifyRecord {
    param(
        [hashtable]$State,
        [string]$Fingerprint,
        [string]$JobId,
        [string]$BlockerType
    )
    $State.entries[$Fingerprint] = @{
        job_id           = $JobId
        blocker_type     = $BlockerType
        last_notified_at = (Get-Date).ToString('o')
    }
}

function Get-RequiredBlockedFrontMatterKeys {
    return @(
        'job_id', 'status', 'blocked_at', 'blocked_stage', 'blocker_type', 'blocked_report_schema'
    )
}

function Get-RequiredBlockedBodyHeadings {
    return @(
        'concise_summary',
        'completed_work',
        'pending_work',
        'command_or_operation_requested',
        'why_blocked',
        'workspace_repo_state',
        'changed_files',
        'commit_state',
        'validation_state',
        'changes_safe_to_keep',
        'rollback_required_or_recommended',
        'safe_resume_point',
        'suggested_options',
        'risks',
        'requested_authority_or_decision',
        'parent_or_followup_metadata'
    )
}

function Get-FrontMatterMapFromText([string]$Content) {
    $map = @{}
    if ($Content -match '(?s)\A---\r?\n(.*?)\r?\n---\r?\n') {
        $fm = $Matches[1]
        foreach ($line in ($fm -split '\r?\n')) {
            if ($line -match '^\s*([A-Za-z0-9_]+)\s*:\s*(.*)$') {
                $map[$Matches[1]] = $Matches[2].Trim().Trim("'").Trim('"')
            }
        }
    }
    return $map
}

function Test-BlockedReportDocument {
    param([Parameter(Mandatory = $true)][string]$Content)

    $errors = New-Object System.Collections.Generic.List[string]
    $map = Get-FrontMatterMapFromText -Content $Content
    foreach ($k in (Get-RequiredBlockedFrontMatterKeys)) {
        if (-not $map.ContainsKey($k) -or [string]::IsNullOrWhiteSpace([string]$map[$k])) {
            [void]$errors.Add("missing_front_matter:$k")
        }
    }
    if ($map.ContainsKey('status') -and [string]$map['status'] -ne 'BLOCKED_NEEDS_ALPHA') {
        [void]$errors.Add('status_must_be_BLOCKED_NEEDS_ALPHA')
    }
    if ($map.ContainsKey('blocked_report_schema') -and [string]$map['blocked_report_schema'] -ne 'blocked-recovery/v1') {
        [void]$errors.Add('unexpected_schema')
    }
    foreach ($h in (Get-RequiredBlockedBodyHeadings)) {
        $pat = '(?im)^##\s+' + [regex]::Escape($h) + '\s*$'
        if ($Content -notmatch $pat) {
            [void]$errors.Add("missing_heading:$h")
        }
    }
    # crude secret heuristics (values only; names OK)
    if ($Content -match '(?i)bot\d{6,}:[A-Za-z0-9_-]{20,}') {
        [void]$errors.Add('possible_bot_token')
    }
    return [pscustomobject]@{
        Ok     = ($errors.Count -eq 0)
        Errors = @($errors)
        Map    = $map
    }
}

function Test-FollowUpMayResume {
    param(
        [hashtable]$FollowUpMeta,
        [string]$CurrentParentSha256 = '',
        [string]$CurrentWorkspaceRevision = '',
        [int]$MaxResumeAttempt = 5
    )
    $attempt = 1
    if ($FollowUpMeta.ContainsKey('resume_attempt') -and -not [string]::IsNullOrWhiteSpace([string]$FollowUpMeta['resume_attempt'])) {
        [void][int]::TryParse([string]$FollowUpMeta['resume_attempt'], [ref]$attempt)
    }
    if ($attempt -gt $MaxResumeAttempt) {
        return [pscustomobject]@{ Ok = $false; Reason = 'RESUME_LOOP_LIMIT' }
    }
    if ($FollowUpMeta.ContainsKey('expected_parent_sha256') -and -not [string]::IsNullOrWhiteSpace([string]$FollowUpMeta['expected_parent_sha256'])) {
        $exp = [string]$FollowUpMeta['expected_parent_sha256']
        if ([string]::IsNullOrWhiteSpace($CurrentParentSha256) -or ($exp.ToLowerInvariant() -ne $CurrentParentSha256.ToLowerInvariant())) {
            return [pscustomobject]@{ Ok = $false; Reason = 'PARENT_SHA_MISMATCH' }
        }
    }
    if ($FollowUpMeta.ContainsKey('expected_workspace_revision') -and -not [string]::IsNullOrWhiteSpace([string]$FollowUpMeta['expected_workspace_revision'])) {
        $exp = [string]$FollowUpMeta['expected_workspace_revision']
        if ([string]::IsNullOrWhiteSpace($CurrentWorkspaceRevision) -or ($exp -ne $CurrentWorkspaceRevision)) {
            return [pscustomobject]@{ Ok = $false; Reason = 'WORKSPACE_REVISION_MISMATCH' }
        }
    }
    if (-not $FollowUpMeta.ContainsKey('parent_job_id') -or [string]::IsNullOrWhiteSpace([string]$FollowUpMeta['parent_job_id'])) {
        return [pscustomobject]@{ Ok = $false; Reason = 'MISSING_PARENT_JOB_ID' }
    }
    return [pscustomobject]@{ Ok = $true; Reason = 'OK' }
}

function Test-IsBlockedTerminalStatus([string]$Status) {
    return @(
        'COMPLETED', 'FAILED', 'REJECTED', 'SKIPPED_RESULT_EXISTS',
        'REJECTED_NOT_ALLOWLISTED', 'REJECTED_INVALID_METADATA',
        'APPROVAL_INVALID', 'JOB_CHANGED_AFTER_APPROVAL',
        'BLOCKED_NEEDS_ALPHA'
    ) -contains $Status
}
