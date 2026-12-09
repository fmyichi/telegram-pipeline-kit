<#
.SYNOPSIS
  Local publication decision store (DISPATCH-027; dot-source only).
.DESCRIPTION
  The Telegram approval authorizes EXECUTION only. Publication of a parked Job's
  result requires a local decision record bound to the exact job_id + READY
  fingerprint (+ live Job hash). Two writers share this store:
  Publish-GitHubResidentReadyJob.ps1 (the operator Publish tool), and the
  fixed-operation auto-publication path (DISPATCH-049). The auto writer adds
  decision_source=auto. The Publish tool's record shape is unchanged.

    .pipeline-local\publication-decisions\<job_id>.json
      { schema_version, job_id, ready_fingerprint, job_sha256, report_rel,
        decided_at, decision = 'publish' }

  A discard record (<job_id>.discarded.json, Discard-GitHubResidentReadyJob.ps1)
  makes the Job's READY permanently ineligible for publication.
#>

Set-StrictMode -Version Latest

function Get-PublicationDecisionDir([string]$RepoRoot) {
    return (Join-Path $RepoRoot '.pipeline-local\publication-decisions')
}

function Test-PublicationDecisionJobIdSafe([string]$JobId) {
    if ([string]::IsNullOrWhiteSpace($JobId)) { return $false }
    return ($JobId -match '^[A-Za-z0-9][A-Za-z0-9._-]*$')
}

function Get-PublicationDecisionPath([string]$RepoRoot, [string]$JobId) {
    return (Join-Path (Get-PublicationDecisionDir $RepoRoot) ($JobId + '.json'))
}

function Get-PublicationDiscardRecordPath([string]$RepoRoot, [string]$JobId) {
    return (Join-Path (Get-PublicationDecisionDir $RepoRoot) ($JobId + '.discarded.json'))
}

function Read-PublicationDecisionJsonFile([string]$Path) {
    if (-not (Test-Path -LiteralPath $Path)) { return $null }
    try {
        $raw = [System.IO.File]::ReadAllText($Path)
        if ([string]::IsNullOrWhiteSpace($raw)) { return $null }
        return ($raw | ConvertFrom-Json)
    }
    catch { return $null }
}

function Get-PublicationDecisionProp($Obj, [string]$Name) {
    if ($null -eq $Obj) { return '' }
    if ($Obj -is [System.Collections.IDictionary]) {
        if ($Obj.Contains($Name)) { return [string]$Obj[$Name] }
        return ''
    }
    if ($null -ne $Obj.PSObject.Properties[$Name]) { return [string]$Obj.$Name }
    return ''
}

function Write-PublicationDecisionJsonAtomic([string]$Path, $Obj) {
    $dir = Split-Path -Parent $Path
    if (-not (Test-Path -LiteralPath $dir)) {
        New-Item -ItemType Directory -Force -Path $dir | Out-Null
    }
    $json = ($Obj | ConvertTo-Json -Depth 6) + "`n"
    $tmp = $Path + '.tmp'
    [System.IO.File]::WriteAllText($tmp, $json, (New-Object System.Text.UTF8Encoding $false))
    Move-Item -LiteralPath $tmp -Destination $Path -Force
}

function Read-PublicationDecisionRecord {
    param([string]$RepoRoot, [string]$JobId)
    if (-not (Test-PublicationDecisionJobIdSafe $JobId)) { return $null }
    return (Read-PublicationDecisionJsonFile (Get-PublicationDecisionPath $RepoRoot $JobId))
}

function Read-PublicationDiscardRecord {
    param([string]$RepoRoot, [string]$JobId)
    if (-not (Test-PublicationDecisionJobIdSafe $JobId)) { return $null }
    return (Read-PublicationDecisionJsonFile (Get-PublicationDiscardRecordPath $RepoRoot $JobId))
}

function Test-PublicationDecisionDiscarded {
    param([string]$RepoRoot, [string]$JobId)
    if (-not (Test-PublicationDecisionJobIdSafe $JobId)) { return $false }
    return (Test-Path -LiteralPath (Get-PublicationDiscardRecordPath $RepoRoot $JobId))
}

function Test-PublicationDecisionExists {
    <# True when a publish decision file exists for the Job and the Job was not discarded (binding not checked). #>
    param([string]$RepoRoot, [string]$JobId)
    if (-not (Test-PublicationDecisionJobIdSafe $JobId)) { return $false }
    if (Test-PublicationDecisionDiscarded -RepoRoot $RepoRoot -JobId $JobId) { return $false }
    return (Test-Path -LiteralPath (Get-PublicationDecisionPath $RepoRoot $JobId))
}

function Write-PublicationDecisionRecord {
    param(
        [string]$RepoRoot,
        [string]$JobId,
        [string]$ReadyFingerprint,
        [string]$JobSha256,
        [string]$ReportRel,
        [string]$DecisionSource = ''
    )
    if (-not (Test-PublicationDecisionJobIdSafe $JobId)) { throw 'PUBLICATION_DECISION_JOB_ID_INVALID' }
    if ([string]::IsNullOrWhiteSpace($ReadyFingerprint)) { throw 'PUBLICATION_DECISION_FINGERPRINT_MISSING' }
    $path = Get-PublicationDecisionPath $RepoRoot $JobId
    $rec = [ordered]@{
        schema_version    = 1
        job_id            = $JobId
        ready_fingerprint = $ReadyFingerprint.Trim().ToLowerInvariant()
        job_sha256        = $(if ([string]::IsNullOrWhiteSpace($JobSha256)) { '' } else { $JobSha256.Trim().ToLowerInvariant() })
        report_rel        = $(if ([string]::IsNullOrWhiteSpace($ReportRel)) { '' } else { $ReportRel.Trim() })
        decided_at        = (Get-Date).ToString('o')
        decision          = 'publish'
    }
    if (-not [string]::IsNullOrWhiteSpace($DecisionSource)) {
        $rec['decision_source'] = $DecisionSource.Trim()
    }
    Write-PublicationDecisionJsonAtomic -Path $path -Obj $rec
    return $path
}

function Remove-PublicationDecisionRecord {
    param([string]$RepoRoot, [string]$JobId)
    if (-not (Test-PublicationDecisionJobIdSafe $JobId)) { return }
    $path = Get-PublicationDecisionPath $RepoRoot $JobId
    if (Test-Path -LiteralPath $path) { Remove-Item -LiteralPath $path -Force }
}

function Write-PublicationDiscardRecord {
    param(
        [string]$RepoRoot,
        [string]$JobId,
        [string]$JobSha256 = '',
        [string]$ReadyFingerprint = '',
        [string]$ReportRel = '',
        [string[]]$RestoredPaths = @(),
        [string[]]$RemovedPaths = @()
    )
    if (-not (Test-PublicationDecisionJobIdSafe $JobId)) { throw 'PUBLICATION_DECISION_JOB_ID_INVALID' }
    $path = Get-PublicationDiscardRecordPath $RepoRoot $JobId
    $rec = [ordered]@{
        schema_version    = 1
        job_id            = $JobId
        job_sha256        = $JobSha256
        ready_fingerprint = $ReadyFingerprint
        report_rel        = $ReportRel
        restored_paths    = @($RestoredPaths)
        removed_paths     = @($RemovedPaths)
        discarded_at      = (Get-Date).ToString('o')
        decision          = 'discard'
    }
    Write-PublicationDecisionJsonAtomic -Path $path -Obj $rec
    return $path
}

function Test-PublicationDecisionAuthorization {
    <#
      Publication authorization (replaces Telegram approval for the Ready Runner).
      Ok only when a 'publish' decision exists for this exact job_id + READY fingerprint
      (+ live Job hash when the record carries one) and the Job was not discarded.
    #>
    param(
        [string]$RepoRoot,
        [string]$JobId,
        [string]$ReadyFingerprint,
        [string]$LiveJobSha256 = ''
    )
    if (-not (Test-PublicationDecisionJobIdSafe $JobId)) {
        return [pscustomobject]@{ Ok = $false; Reason = 'PUBLICATION_DECISION_INVALID'; DecidedAt = '' }
    }
    if (Test-PublicationDecisionDiscarded -RepoRoot $RepoRoot -JobId $JobId) {
        return [pscustomobject]@{ Ok = $false; Reason = 'PUBLICATION_DISCARDED'; DecidedAt = '' }
    }
    $path = Get-PublicationDecisionPath $RepoRoot $JobId
    if (-not (Test-Path -LiteralPath $path)) {
        return [pscustomobject]@{ Ok = $false; Reason = 'PUBLICATION_NOT_DECIDED'; DecidedAt = '' }
    }
    $rec = Read-PublicationDecisionJsonFile $path
    if ($null -eq $rec) {
        return [pscustomobject]@{ Ok = $false; Reason = 'PUBLICATION_DECISION_INVALID'; DecidedAt = '' }
    }
    $recJob = Get-PublicationDecisionProp $rec 'job_id'
    $recFp = (Get-PublicationDecisionProp $rec 'ready_fingerprint').Trim().ToLowerInvariant()
    $recSha = (Get-PublicationDecisionProp $rec 'job_sha256').Trim().ToLowerInvariant()
    $recDecision = Get-PublicationDecisionProp $rec 'decision'
    $decidedAt = Get-PublicationDecisionProp $rec 'decided_at'
    if ($recDecision -ne 'publish' -or [string]::IsNullOrWhiteSpace($recFp) -or [string]::IsNullOrWhiteSpace($decidedAt)) {
        return [pscustomobject]@{ Ok = $false; Reason = 'PUBLICATION_DECISION_INVALID'; DecidedAt = $decidedAt }
    }
    if ($recJob -ne $JobId) {
        return [pscustomobject]@{ Ok = $false; Reason = 'PUBLICATION_DECISION_JOB_MISMATCH'; DecidedAt = $decidedAt }
    }
    $want = if ($null -eq $ReadyFingerprint) { '' } else { $ReadyFingerprint.Trim().ToLowerInvariant() }
    if ([string]::IsNullOrWhiteSpace($want) -or $recFp -ne $want) {
        return [pscustomobject]@{ Ok = $false; Reason = 'PUBLICATION_DECISION_FINGERPRINT_MISMATCH'; DecidedAt = $decidedAt }
    }
    if (-not [string]::IsNullOrWhiteSpace($recSha)) {
        $live = if ($null -eq $LiveJobSha256) { '' } else { $LiveJobSha256.Trim().ToLowerInvariant() }
        if ($live -ne $recSha) {
            return [pscustomobject]@{ Ok = $false; Reason = 'PUBLICATION_DECISION_JOB_HASH_MISMATCH'; DecidedAt = $decidedAt }
        }
    }
    return [pscustomobject]@{ Ok = $true; Reason = ''; DecidedAt = $decidedAt }
}
