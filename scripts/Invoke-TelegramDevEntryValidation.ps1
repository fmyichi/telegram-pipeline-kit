<#
.SYNOPSIS
  Offline validation for Telegram development-entry pilot (mock Bot / temp state / no live Host).
  Covers reject paths, idempotent start, verify mismatch, and accept→…→publish local path.
#>
[CmdletBinding()]
param(
    [string]$RepoRoot = ''
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$here = Split-Path -Parent $PSCommandPath
$implRoot = (Resolve-Path -LiteralPath (Join-Path $here '..')).Path
# Scripts load from the implementation tree; all durable fixture writes use a dedicated temp workroot.
# Never default RepoRoot to the implementation clone — that leaves inbox/work residue in the review tree.
if ([string]::IsNullOrWhiteSpace($RepoRoot)) {
    $RepoRoot = ''
}

. (Join-Path $here 'ApprovalGateCommon.ps1')
. (Join-Path $here 'PipelineFinalizerCommon.ps1')
. (Join-Path $here 'ReadyFinalizerRunnerCommon.ps1')
. (Join-Path $here 'JobPostApprovalContinuationCommon.ps1')
. (Join-Path $here 'AgentTaskBridgeCommon.ps1')
. (Join-Path $here 'JobIntakeCommon.ps1')
. (Join-Path $here 'TelegramDevEntryCommon.ps1')
. (Join-Path $here 'AgentAdapterCommon.ps1')

$fail = 0
function Assert-True([bool]$Cond, [string]$Name) {
    if ($Cond) { Write-Host ("PASS {0}" -f $Name) }
    else { Write-Host ("FAIL {0}" -f $Name); $script:fail++ }
}

# Receiver callback path (Process-CallbackUpdate) — functions only; no live poll.
. (Join-Path $here 'Receive-TelegramApprovals.ps1') -FunctionsOnly
Assert-True ((Get-Command Process-CallbackUpdate -ErrorAction SilentlyContinue) -ne $null) 'receiver_callback_functions_loaded'

# Isolation: no live Bot/remote publish. Fixture ONLY the ReadyRunner Apply boundary
# (JobPostApprovalContinuationRunnerInvoker). Gate + Ensure READY + observe verification stay real.
$script:TelegramDevEntryApprovalSendDryRun = $true
$script:TdevMockRunnerMode = 'SUCCESS'
$script:TdevMockApplyCalls = 0
$baseSha = 'deadbeefdeadbeefdeadbeefdeadbeefdeadbeef'
$script:JobPostApprovalContinuationRunnerInvoker = {
    param($RepoRoot, $JobId, $ReportPath)
    $script:TdevMockApplyCalls++
    if ($script:TdevMockRunnerMode -eq 'FAIL') {
        return [pscustomobject]@{
            Ok = $false; Result = 'BLOCKED_NEEDS_ALPHA'; Reason = 'FIXTURE_DRY_RUN_FAIL'
            Commit = ''; DryOk = $false; ApplyInvoked = $true
        }
    }
    if ($script:TdevMockRunnerMode -eq 'UNKNOWN') {
        return [pscustomobject]@{
            Ok = $false; Result = ''; Reason = 'FORMAL_RUNNER_NOT_VERIFIED'
            Commit = ''; DryOk = $true; ApplyInvoked = $true
        }
    }
    if ($script:TdevMockRunnerMode -eq 'ALREADY_UNVERIFIED') {
        # Emulate Runner saying ALREADY_FINALIZED without matching Finalizer Job/READY/commit proof.
        return [pscustomobject]@{
            Ok = $true; Result = 'ALREADY_FINALIZED'; Reason = ''
            Commit = ('b' + ('0' * 39)); DryOk = $true; ApplyInvoked = $true
        }
    }
    $raw = Get-Content -LiteralPath $ReportPath -Raw -Encoding UTF8
    $parsed = Parse-ReadyForFinalizeReport -ReportText $raw `
        -ExpectedJobId $JobId -ExpectedWorkspace $RepoRoot
    if (-not [bool]$parsed.Ok) {
        return [pscustomobject]@{
            Ok = $false; Result = ''; Reason = ('FIXTURE_READY_PARSE:' + [string]$parsed.Reason)
            Commit = ''; DryOk = $false; ApplyInvoked = $true
        }
    }
    $readyFp = Get-ReadyFingerprint -Ready $parsed.Data
    $commit = ('f' + $script:TdevMockApplyCalls.ToString() + ('0' * 38)).Substring(0, 40)
    $rel = ConvertTo-RepoRelativePath -RepoRoot $RepoRoot -Path $ReportPath
    if ([string]::IsNullOrWhiteSpace($rel)) { $rel = 'docs/reports/tdev-ready.md' }
    $fp = Get-FinalizerStatePath -Repo $RepoRoot
    Save-FinalizerState -Path $fp -State (@{
            version            = 1
            job_id             = $JobId
            status             = 'FINALIZED'
            verify_ok          = $true
            push_ok            = $true
            created_commit_sha = $commit
            ready_fingerprint  = $readyFp
            report_rel         = $rel
            base_sha           = [string]$parsed.Data['expected_base_sha']
            commit_message     = [string]$parsed.Data['commit_message']
            notify_ok          = $true
            notify_error       = ''
            updated_at         = (Get-Date).ToString('o')
        })
    return [pscustomobject]@{
        Ok = $true; Result = 'FINALIZED'; Reason = ''; Commit = $commit
        DryOk = $true; ApplyInvoked = $true
    }
}

$fixture = Join-Path $env:TEMP ('tdev-val-' + [guid]::NewGuid().ToString('n'))
New-Item -ItemType Directory -Force -Path $fixture | Out-Null
$workRoot = Join-Path $fixture 'workroot'
foreach ($leaf in @(
        'jobs\inbox',
        'docs\telegram-pilot\work',
        '.pipeline-local'
    )) {
    New-Item -ItemType Directory -Force -Path (Join-Path $workRoot $leaf) | Out-Null
}
if ([string]::IsNullOrWhiteSpace($RepoRoot)) {
    $RepoRoot = $workRoot
}
elseif (([IO.Path]::GetFullPath($RepoRoot)).TrimEnd('\','/') -ieq $implRoot.TrimEnd('\','/')) {
    throw 'VALIDATION_REFUSES_IMPL_ROOT_AS_FIXTURE_WORKROOT'
}
$script:TelegramDevEntryStateOverride = Join-Path $fixture 'state'
$script:TelegramDevEntryNotifyDryRun = $true
$script:TelegramDevEntryNotifyCaptureDir = Join-Path $fixture 'notify'
New-Item -ItemType Directory -Force -Path $script:TelegramDevEntryNotifyCaptureDir | Out-Null
Initialize-TelegramDevEntryStore -RepoRoot $RepoRoot | Out-Null
Write-Host ("FIXTURE_WORKROOT={0}" -f $RepoRoot)
Write-Host ("IMPL_ROOT={0}" -f $implRoot)

$chat = '424242'
$user = '99'

# --- allowed user required ---
$unsetUp = [pscustomobject]@{
    update_id = 900
    message   = [pscustomobject]@{
        message_id = 1
        text       = '/dev should reject'
        chat       = [pscustomobject]@{ id = $chat }
        from       = [pscustomobject]@{ id = $user }
    }
}
$pUnset = Parse-TelegramDevEntryMessage -Update $unsetUp -ExpectedChatId $chat -AllowedUserId ''
Assert-True ($pUnset.Reason -eq 'ALLOWED_USER_UNSET') 'reject_allowed_user_unset'
$rUnset = Invoke-TelegramDevEntryRouteUpdate -RepoRoot $RepoRoot -Update $unsetUp `
    -ExpectedChatId $chat -AllowedUserId '' -BotToken '' -BaseCommit $baseSha
Assert-True ($rUnset.Reason -eq 'ALLOWED_USER_UNSET') 'route_reject_allowed_user_unset'

# --- auth / reject shapes ---
$badUser = [pscustomobject]@{
    update_id = 1
    message   = [pscustomobject]@{
        message_id = 10
        text       = '/dev hello pilot'
        chat       = [pscustomobject]@{ id = $chat }
        from       = [pscustomobject]@{ id = '100' }
    }
}
$pBad = Parse-TelegramDevEntryMessage -Update $badUser -ExpectedChatId $chat -AllowedUserId $user
Assert-True ($pBad.Reason -eq 'USER_ID_MISMATCH') 'reject_other_user'

$fwd = [pscustomobject]@{
    update_id = 2
    message   = [pscustomobject]@{
        message_id   = 11
        text         = '/dev hello'
        chat         = [pscustomobject]@{ id = $chat }
        from         = [pscustomobject]@{ id = $user }
        forward_date = 123
    }
}
$pFwd = Parse-TelegramDevEntryMessage -Update $fwd -ExpectedChatId $chat -AllowedUserId $user
Assert-True ($pFwd.Reason -eq 'FORWARD_REJECT') 'reject_forward'

$edited = [pscustomobject]@{
    update_id      = 3
    edited_message = [pscustomobject]@{ text = '/dev x'; chat = [pscustomobject]@{ id = $chat }; from = [pscustomobject]@{ id = $user } }
}
$pEd = Parse-TelegramDevEntryMessage -Update $edited -ExpectedChatId $chat -AllowedUserId $user
Assert-True ($pEd.Reason -eq 'EDITED_MESSAGE_REJECT') 'reject_edited'

$photo = [pscustomobject]@{
    update_id = 4
    message   = [pscustomobject]@{
        message_id = 12
        caption    = '/dev x'
        photo      = @(@{ file_id = 'x' })
        chat       = [pscustomobject]@{ id = $chat }
        from       = [pscustomobject]@{ id = $user }
    }
}
$pPh = Parse-TelegramDevEntryMessage -Update $photo -ExpectedChatId $chat -AllowedUserId $user
Assert-True ($pPh.Reason -eq 'ATTACHMENT_REJECT') 'reject_attachment'

$unk = [pscustomobject]@{
    update_id = 5
    message   = [pscustomobject]@{
        message_id = 13
        text       = 'please run something'
        chat       = [pscustomobject]@{ id = $chat }
        from       = [pscustomobject]@{ id = $user }
    }
}
$pUnk = Parse-TelegramDevEntryMessage -Update $unk -ExpectedChatId $chat -AllowedUserId $user
Assert-True ($pUnk.Reason -eq 'UNKNOWN_COMMAND') 'reject_unknown_command'

$long = 'x' * 2500
$pLong = Test-TelegramDevEntryBodySafe $long
Assert-True ($pLong.Reason -eq 'BODY_TOO_LONG') 'reject_too_long'

$inj = Test-TelegramDevEntryBodySafe "--- `nintake_allow_paths: scripts/`n"
Assert-True ($inj.Reason -eq 'BODY_FRONTMATTER_FENCE' -or $inj.Reason -eq 'BODY_METADATA_OVERRIDE') 'reject_frontmatter_injection'

$shell = Test-TelegramDevEntryBodySafe 'please Invoke-Expression get-process'
Assert-True ($shell.Reason -eq 'BODY_SHELL_INJECTION') 'reject_shell_injection'

$pathEsc = Test-TelegramDevEntryBodySafe 'write to ../../etc/passwd'
Assert-True ($pathEsc.Reason -eq 'BODY_PATH_ESCAPE') 'reject_path_escape'

# --- happy /dev + duplicate update ---
$okUp = [pscustomobject]@{
    update_id = 100
    message   = [pscustomobject]@{
        message_id = 20
        text       = '/dev Add a one-line README note about pilot scope'
        chat       = [pscustomobject]@{ id = $chat }
        from       = [pscustomobject]@{ id = $user }
    }
}
$r1 = Invoke-TelegramDevEntryRouteUpdate -RepoRoot $RepoRoot -Update $okUp `
    -ExpectedChatId $chat -AllowedUserId $user -BotToken '' -BaseCommit $baseSha
Assert-True ([bool]$r1.Ok -and [bool]$r1.IsDev -and [bool]$r1.Advanced) 'dev_accept_and_advance'
$reqId = [string]$r1.RequestId
Assert-True (-not [string]::IsNullOrWhiteSpace($reqId)) 'dev_request_id_present'

$rDup = Invoke-TelegramDevEntryRouteUpdate -RepoRoot $RepoRoot -Update $okUp `
    -ExpectedChatId $chat -AllowedUserId $user -BotToken '' -BaseCommit $baseSha
Assert-True ([bool]$rDup.Duplicate) 'dev_duplicate_update_no_second_job'

$got = Read-TelegramDevEntryRequest -RepoRoot $RepoRoot -RequestId $reqId
Assert-True ($got.Ok -and [string]$got.Record.status -eq 'AWAITING_START_CONFIRM') 'request_awaiting_start'
$token = [string]$got.Record.start_token

# --- start confirm queues agent task once ---
$startCb = [pscustomobject]@{
    update_id      = 101
    callback_query = [pscustomobject]@{
        id      = 'cq1'
        data    = ('d:s:' + $token)
        from    = [pscustomobject]@{ id = $user }
        message = [pscustomobject]@{ chat = [pscustomobject]@{ id = $chat }; message_id = 21 }
    }
}
$rStart = Invoke-TelegramDevEntryRouteUpdate -RepoRoot $RepoRoot -Update $startCb `
    -ExpectedChatId $chat -AllowedUserId $user -BotToken '' -BaseCommit $baseSha
Assert-True ([bool]$rStart.Ok -and [bool]$rStart.IsDev) 'dev_start_callback'
$got2 = Read-TelegramDevEntryRequest -RepoRoot $RepoRoot -RequestId $reqId
Assert-True ([string]$got2.Record.status -eq 'QUEUED') 'request_queued'
$agentReq = [string]$got2.Record.agent_request_id
$pendingName = Get-AgentTaskBridgeSafeFileName $agentReq
$pendingPath = Join-Path (Get-AgentTaskBridgeRequestsDir -RepoRoot $RepoRoot -Leaf 'pending') $pendingName
Assert-True (Test-Path -LiteralPath $pendingPath) 'agent_pending_exists'
$jobPath = Join-Path $RepoRoot ('jobs\inbox\' + [string]$got2.Record.job_id + '.md')
Assert-True (Test-Path -LiteralPath $jobPath) 'sanitized_job_md_written'
$jobRaw = Get-Content -LiteralPath $jobPath -Raw
Assert-True ($jobRaw -match 'User request \(data\)') 'job_embeds_body_as_data'
Assert-True ($jobRaw -notmatch '(?m)^execute:') 'job_no_execute_flag_from_body'

# replay same update_id must not double-queue
$rStart2 = Invoke-TelegramDevEntryRouteUpdate -RepoRoot $RepoRoot -Update $startCb `
    -ExpectedChatId $chat -AllowedUserId $user -BotToken '' -BaseCommit $baseSha
Assert-True ([bool]$rStart2.Duplicate) 'start_callback_duplicate_update'

# crash/resume: NEW update_id with same start token must NOT second-queue
$pendingBefore = @(Get-ChildItem -LiteralPath (Get-AgentTaskBridgeRequestsDir -RepoRoot $RepoRoot -Leaf 'pending') -File).Count
$startCbResume = [pscustomobject]@{
    update_id      = 102
    callback_query = [pscustomobject]@{
        id      = 'cq1b'
        data    = ('d:s:' + $token)
        from    = [pscustomobject]@{ id = $user }
        message = [pscustomobject]@{ chat = [pscustomobject]@{ id = $chat }; message_id = 22 }
    }
}
$rStart3 = Invoke-TelegramDevEntryRouteUpdate -RepoRoot $RepoRoot -Update $startCbResume `
    -ExpectedChatId $chat -AllowedUserId $user -BotToken '' -BaseCommit $baseSha
Assert-True ([bool]$rStart3.Duplicate -and $rStart3.Reason -eq 'ALREADY_STARTED') 'start_resend_no_double_queue'
$pendingAfter = @(Get-ChildItem -LiteralPath (Get-AgentTaskBridgeRequestsDir -RepoRoot $RepoRoot -Leaf 'pending') -File).Count
Assert-True ($pendingAfter -eq $pendingBefore) 'pending_count_unchanged_after_resend'
$got3 = Read-TelegramDevEntryRequest -RepoRoot $RepoRoot -RequestId $reqId
Assert-True ([string]$got3.Record.agent_request_id -eq $agentReq) 'agent_request_id_stable'

# --- job_sha256 must match bytes actually written to inbox ---
$jobBytes = [IO.File]::ReadAllBytes($jobPath)
$jobDiskSha = Get-TelegramDevEntryBytesHash $jobBytes
Assert-True ([string]$got2.Record.job_sha256 -ceq $jobDiskSha) 'job_sha256_matches_written_bytes'

# --- Host real path: agent terminal observe → verify (not Simulate→Verify helper chain) ---
Initialize-AgentTaskBridgeSpool $RepoRoot
$allowRel = [string]$got2.Record.allow_paths[0]
$allowFull = Join-Path $RepoRoot ($allowRel -replace '/', '\')
$allowDir = Split-Path -Parent $allowFull
if (-not (Test-Path -LiteralPath $allowDir)) { New-Item -ItemType Directory -Force -Path $allowDir | Out-Null }
$allowBody = ("# Pilot result`n`n" + [string]$got2.Record.body + "`n")
$utf8 = New-Object System.Text.UTF8Encoding $false
$allowBytes = $utf8.GetBytes(($allowBody -replace "`r`n", "`n"))
[IO.File]::WriteAllBytes($allowFull, $allowBytes)
[void](Write-AgentTaskBridgeResultArtifact -RepoRoot $RepoRoot -RequestId $agentReq -Payload @{
        status     = 'SUCCEEDED'
        request_id = $agentReq
        job_id     = [string]$got2.Record.job_id
    })
$hostObs = Invoke-TelegramDevEntryHostObserveCycle -RepoRoot $RepoRoot -BotToken ''
Assert-True ([int]$hostObs.Observed -ge 1) 'host_observe_agent_result'
$gotV = Read-TelegramDevEntryRequest -RepoRoot $RepoRoot -RequestId $reqId
Assert-True ([string]$gotV.Record.status -eq 'AWAITING_PUBLISH_APPROVAL') 'awaiting_publish_approval'
Assert-True ([string]$gotV.Record.publish_status -eq 'PENDING_APPROVAL_ISSUED') 'formal_approval_issued_after_verify'
Assert-True ([string]$gotV.Record.result_sha256 -match '^[a-fA-F0-9]{64}$') 'result_sha_bound_on_request'

# Approval must come from Send-TelegramJobApprovalRequest (not hand-built token/state).
$apPath = Get-ApprovalStatePath -Repo $RepoRoot
Assert-True (Test-Path -LiteralPath $apPath) 'approval_state_written_by_send'
$apprState = Read-ApprovalState -Path $apPath
$jobIdV = [string]$gotV.Record.job_id
Assert-True ($apprState.jobs.ContainsKey($jobIdV)) 'approval_job_present_from_send'
$apprTok = [string](Get-JobProperty $apprState.jobs[$jobIdV] 'approval_token')
$boundSha = [string](Get-JobProperty $apprState.jobs[$jobIdV] 'job_sha256')
$boundResult = [string](Get-JobProperty $apprState.jobs[$jobIdV] 'result_sha256')
Assert-True ($apprTok -match '^[a-f0-9]{16}$') 'approval_token_from_send'
Assert-True ($boundSha -ceq [string]$gotV.Record.job_sha256) 'approval_bound_to_publish_bind_job_sha'
Assert-True ($boundResult -ceq [string]$gotV.Record.result_sha256) 'approval_bound_to_result_sha'
$liveInbox = Get-LiveJobInboxSha256 -RepoRoot $RepoRoot -JobId $jobIdV
Assert-True ([bool]$liveInbox.Ok -and $liveInbox.Sha256 -ceq $boundSha) 'live_inbox_matches_approval_bind'

# --- a:/r: via Process-CallbackUpdate on Send-issued state → PUBLISH_APPROVED (not COMPLETED) ---
$approveUp = [pscustomobject]@{
    update_id      = 150
    callback_query = [pscustomobject]@{
        id      = 'cq-appr'
        data    = ('a:' + $apprTok)
        from    = [pscustomobject]@{ id = $user }
        message = [pscustomobject]@{ chat = [pscustomobject]@{ id = $chat }; message_id = 90; text = 'Approve?' }
    }
}
$resolveLive = {
    param($jid)
    $live = Get-LiveJobInboxSha256 -RepoRoot $RepoRoot -JobId $jid
    if ($live.Ok) { return $live.Sha256 }
    return ''
}.GetNewClosure()
[void](Process-CallbackUpdate -State $apprState -Update $approveUp `
        -ExpectedChatId $chat -AllowedUserId $user -Token '' -DoAnswer:$false `
        -ResolveLiveSha $resolveLive -RepoRoot $RepoRoot -BridgeDevEntryPublish)
Save-ApprovalState -Path $apPath -State $apprState
$gotAp = Read-TelegramDevEntryRequest -RepoRoot $RepoRoot -RequestId $reqId
Assert-True ([string]$gotAp.Record.status -eq 'PUBLISH_APPROVED') 'a_r_bridges_to_publish_approved'
Assert-True ([string]$gotAp.Record.publish_status -eq 'AWAITING_FORMAL_RUNNER') 'awaiting_formal_runner_not_local_json'
Assert-True ([string]$gotAp.Record.status -ne 'COMPLETED') 'completed_forbidden_before_formal'

# --- Host formal publish cycle → COMPLETED only after Runner/Finalizer success fixture ---
$script:TdevMockRunnerMode = 'SUCCESS'
$callsBefore = [int]$script:TdevMockApplyCalls
$hostPub = Invoke-TelegramDevEntryFormalPublishCycle -RepoRoot $RepoRoot -BotToken ''
Assert-True ([int]$hostPub.Completed -ge 1) 'host_formal_publish_cycle'
Assert-True (([int]$script:TdevMockApplyCalls) -gt $callsBefore) 'formal_runner_apply_boundary_invoked'
$gotP = Read-TelegramDevEntryRequest -RepoRoot $RepoRoot -RequestId $reqId
Assert-True ([string]$gotP.Record.status -eq 'COMPLETED' -and [string]$gotP.Record.publish_status -eq 'FORMAL_RUNNER_FINALIZED') 'completed_after_formal_runner_only'
$detail0 = @($hostPub.Details | Where-Object { $_.RequestId -eq $reqId } | Select-Object -First 1)
Assert-True ($detail0.Count -eq 1 -and [bool]$detail0[0].ApplyInvoked) 'first_complete_invokes_apply'

# Idempotent: second formal cycle must not re-run / fake another COMPLETED transition
$callsMid = [int]$script:TdevMockApplyCalls
$hostPub2 = Invoke-TelegramDevEntryFormalPublishCycle -RepoRoot $RepoRoot -BotToken ''
Assert-True ([int]$hostPub2.Completed -eq 0) 'no_double_completed_on_rerun'
Assert-True (([int]$script:TdevMockApplyCalls) -eq $callsMid) 'no_double_apply_after_completed'

# Already-published resume: crash after Finalizer before COMPLETED → observe, no re-Apply
[void](Update-TelegramDevEntryRequestStatus -RepoRoot $RepoRoot -RequestId $reqId -Status 'PUBLISH_RUNNING' -Set @{
        publish_status   = 'FORMAL_RUNNER_CLAIMED'
        formal_notify_ok = $false
    })
$callsObs = [int]$script:TdevMockApplyCalls
$script:TdevMockRunnerMode = 'SUCCESS'
$hostObs = Invoke-TelegramDevEntryFormalPublishCycle -RepoRoot $RepoRoot -BotToken ''
$gotObs = Read-TelegramDevEntryRequest -RepoRoot $RepoRoot -RequestId $reqId
Assert-True ([string]$gotObs.Record.status -eq 'COMPLETED') 'already_published_resumes_completed'
Assert-True (([int]$script:TdevMockApplyCalls) -eq $callsObs) 'already_published_no_reapply'
$detObs = @($hostObs.Details | Where-Object { $_.RequestId -eq $reqId } | Select-Object -First 1)
Assert-True ($detObs.Count -eq 1 -and [string]$detObs[0].Reason -eq 'COMPLETED_OBSERVED') 'already_published_observed_reason'
Assert-True (-not [bool]$detObs[0].ApplyInvoked) 'already_published_apply_invoked_false'

# --- STARTING orphan resume (crash after STARTING save, before enqueue) ---
$okUpStart = [pscustomobject]@{
    update_id = 160
    message   = [pscustomobject]@{
        message_id = 91
        text       = '/dev Orphan starting resume case'
        chat       = [pscustomobject]@{ id = $chat }
        from       = [pscustomobject]@{ id = $user }
    }
}
$rOr = Invoke-TelegramDevEntryRouteUpdate -RepoRoot $RepoRoot -Update $okUpStart `
    -ExpectedChatId $chat -AllowedUserId $user -BotToken '' -BaseCommit $baseSha
$reqOr = [string]$rOr.RequestId
$tokOr = [string](Read-TelegramDevEntryRequest -RepoRoot $RepoRoot -RequestId $reqOr).Record.start_token
$attemptOr = ('att-' + (New-TelegramDevEntryToken))
$agentOr = ('areq-' + (New-TelegramDevEntryToken))
[void](Update-TelegramDevEntryRequestStatus -RepoRoot $RepoRoot -RequestId $reqOr -Status 'STARTING' -Set @{
        attempt_id = $attemptOr; agent_request_id = $agentOr
    })
$resumeObs = Invoke-TelegramDevEntryHostObserveCycle -RepoRoot $RepoRoot -BotToken ''
Assert-True ([int]$resumeObs.Resumed -ge 1) 'host_resumes_orphan_starting'
$gotOr = Read-TelegramDevEntryRequest -RepoRoot $RepoRoot -RequestId $reqOr
Assert-True ([string]$gotOr.Record.status -eq 'QUEUED') 'orphan_starting_becomes_queued'
$pendingOr = Join-Path (Get-AgentTaskBridgeRequestsDir -RepoRoot $RepoRoot -Leaf 'pending') (Get-AgentTaskBridgeSafeFileName $agentOr)
Assert-True (Test-Path -LiteralPath $pendingOr) 'orphan_starting_enqueued_pending'

# --- Telegram Cursor launch must not use --force ---
$cursorSrc = Get-Content -LiteralPath (Join-Path $here 'agent-adapters\cursor\CursorAgentAdapterCommon.ps1') -Raw
Assert-True ($cursorSrc -match 'AgentAdapterTelegramDevEntryPromptMode' -and $cursorSrc -match '\$useForceApply = \$false') 'telegram_path_omits_force_flag'

# --- formal publish FAIL stays non-COMPLETED ---
$okFail = [pscustomobject]@{
    update_id = 170
    message   = [pscustomobject]@{
        message_id = 92
        text       = '/dev Formal runner fail case'
        chat       = [pscustomobject]@{ id = $chat }
        from       = [pscustomobject]@{ id = $user }
    }
}
$rFail = Invoke-TelegramDevEntryRouteUpdate -RepoRoot $RepoRoot -Update $okFail `
    -ExpectedChatId $chat -AllowedUserId $user -BotToken '' -BaseCommit $baseSha
$reqFail = [string]$rFail.RequestId
$tokFail = [string](Read-TelegramDevEntryRequest -RepoRoot $RepoRoot -RequestId $reqFail).Record.start_token
[void](Invoke-TelegramDevEntryRouteUpdate -RepoRoot $RepoRoot -Update ([pscustomobject]@{
            update_id = 171
            callback_query = [pscustomobject]@{
                id = 'cq-fail'; data = ('d:s:' + $tokFail)
                from = [pscustomobject]@{ id = $user }
                message = [pscustomobject]@{ chat = [pscustomobject]@{ id = $chat }; message_id = 93 }
            }
        }) -ExpectedChatId $chat -AllowedUserId $user -BotToken '' -BaseCommit $baseSha)
$gotFailQ = Read-TelegramDevEntryRequest -RepoRoot $RepoRoot -RequestId $reqFail
$agentFail = [string]$gotFailQ.Record.agent_request_id
$allowFail = [string]$gotFailQ.Record.allow_paths[0]
$allowFailFull = Join-Path $RepoRoot ($allowFail -replace '/', '\')
New-Item -ItemType Directory -Force -Path (Split-Path $allowFailFull) | Out-Null
[IO.File]::WriteAllBytes($allowFailFull, $utf8.GetBytes("# fail case`n"))
[void](Write-AgentTaskBridgeResultArtifact -RepoRoot $RepoRoot -RequestId $agentFail -Payload @{
        status = 'SUCCEEDED'; request_id = $agentFail; job_id = [string]$gotFailQ.Record.job_id
    })
[void](Invoke-TelegramDevEntryHostObserveCycle -RepoRoot $RepoRoot -BotToken '')
$apFail = Read-ApprovalState -Path (Get-ApprovalStatePath -Repo $RepoRoot)
$jobFail = [string](Read-TelegramDevEntryRequest -RepoRoot $RepoRoot -RequestId $reqFail).Record.job_id
$tokApFail = [string](Get-JobProperty $apFail.jobs[$jobFail] 'approval_token')
[void](Process-CallbackUpdate -State $apFail -Update ([pscustomobject]@{
            update_id = 172
            callback_query = [pscustomobject]@{
                id = 'cq-af'; data = ('a:' + $tokApFail)
                from = [pscustomobject]@{ id = $user }
                message = [pscustomobject]@{ chat = [pscustomobject]@{ id = $chat }; message_id = 94; text = 'x' }
            }
        }) -ExpectedChatId $chat -AllowedUserId $user -Token '' -DoAnswer:$false `
        -ResolveLiveSha $resolveLive -RepoRoot $RepoRoot -BridgeDevEntryPublish)
$script:TdevMockRunnerMode = 'FAIL'
[void](Invoke-TelegramDevEntryFormalPublishCycle -RepoRoot $RepoRoot -BotToken '')
$gotFailP = Read-TelegramDevEntryRequest -RepoRoot $RepoRoot -RequestId $reqFail
Assert-True ([string]$gotFailP.Record.status -eq 'PUBLISH_FAILED') 'formal_runner_fail_not_completed'
Assert-True ([string]$gotFailP.Record.status -ne 'COMPLETED') 'fail_path_forbids_completed'

# --- result changed after a:/r: → PUBLISH_BLOCKED ---
$okCh = [pscustomobject]@{
    update_id = 180
    message   = [pscustomobject]@{
        message_id = 95
        text       = '/dev Result change after approve'
        chat       = [pscustomobject]@{ id = $chat }
        from       = [pscustomobject]@{ id = $user }
    }
}
$rCh = Invoke-TelegramDevEntryRouteUpdate -RepoRoot $RepoRoot -Update $okCh `
    -ExpectedChatId $chat -AllowedUserId $user -BotToken '' -BaseCommit $baseSha
$reqCh = [string]$rCh.RequestId
$tokCh = [string](Read-TelegramDevEntryRequest -RepoRoot $RepoRoot -RequestId $reqCh).Record.start_token
[void](Invoke-TelegramDevEntryRouteUpdate -RepoRoot $RepoRoot -Update ([pscustomobject]@{
            update_id = 181
            callback_query = [pscustomobject]@{
                id = 'cq-ch'; data = ('d:s:' + $tokCh)
                from = [pscustomobject]@{ id = $user }
                message = [pscustomobject]@{ chat = [pscustomobject]@{ id = $chat }; message_id = 96 }
            }
        }) -ExpectedChatId $chat -AllowedUserId $user -BotToken '' -BaseCommit $baseSha)
$gotChQ = Read-TelegramDevEntryRequest -RepoRoot $RepoRoot -RequestId $reqCh
$agentCh = [string]$gotChQ.Record.agent_request_id
$allowCh = [string]$gotChQ.Record.allow_paths[0]
$allowChFull = Join-Path $RepoRoot ($allowCh -replace '/', '\')
New-Item -ItemType Directory -Force -Path (Split-Path $allowChFull) | Out-Null
[IO.File]::WriteAllBytes($allowChFull, $utf8.GetBytes("# change-case original`n"))
[void](Write-AgentTaskBridgeResultArtifact -RepoRoot $RepoRoot -RequestId $agentCh -Payload @{
        status = 'SUCCEEDED'; request_id = $agentCh; job_id = [string]$gotChQ.Record.job_id
    })
[void](Invoke-TelegramDevEntryHostObserveCycle -RepoRoot $RepoRoot -BotToken '')
$apCh = Read-ApprovalState -Path (Get-ApprovalStatePath -Repo $RepoRoot)
$jobCh = [string](Read-TelegramDevEntryRequest -RepoRoot $RepoRoot -RequestId $reqCh).Record.job_id
$tokApCh = [string](Get-JobProperty $apCh.jobs[$jobCh] 'approval_token')
[void](Process-CallbackUpdate -State $apCh -Update ([pscustomobject]@{
            update_id = 182
            callback_query = [pscustomobject]@{
                id = 'cq-ac'; data = ('a:' + $tokApCh)
                from = [pscustomobject]@{ id = $user }
                message = [pscustomobject]@{ chat = [pscustomobject]@{ id = $chat }; message_id = 97; text = 'x' }
            }
        }) -ExpectedChatId $chat -AllowedUserId $user -Token '' -DoAnswer:$false `
        -ResolveLiveSha $resolveLive -RepoRoot $RepoRoot -BridgeDevEntryPublish)
# Mutate allow file after approve; formal cycle must block.
[IO.File]::WriteAllBytes($allowChFull, $utf8.GetBytes("# change-case MUTATED`n"))
$script:TdevMockRunnerMode = 'SUCCESS'
[void](Invoke-TelegramDevEntryFormalPublishCycle -RepoRoot $RepoRoot -BotToken '')
$gotChP = Read-TelegramDevEntryRequest -RepoRoot $RepoRoot -RequestId $reqCh
Assert-True ([string]$gotChP.Record.status -eq 'PUBLISH_BLOCKED') 'result_change_blocks_formal'
Assert-True ([string]$gotChP.Record.status -ne 'COMPLETED') 'result_change_forbids_completed'

# --- PUBLISH_RUNNING unknown → resume → COMPLETED once (restart) ---
$okRs = [pscustomobject]@{
    update_id = 185
    message   = [pscustomobject]@{
        message_id = 98
        text       = '/dev Formal runner resume after unknown'
        chat       = [pscustomobject]@{ id = $chat }
        from       = [pscustomobject]@{ id = $user }
    }
}
$rRs = Invoke-TelegramDevEntryRouteUpdate -RepoRoot $RepoRoot -Update $okRs `
    -ExpectedChatId $chat -AllowedUserId $user -BotToken '' -BaseCommit $baseSha
$reqRs = [string]$rRs.RequestId
$tokRs = [string](Read-TelegramDevEntryRequest -RepoRoot $RepoRoot -RequestId $reqRs).Record.start_token
[void](Invoke-TelegramDevEntryRouteUpdate -RepoRoot $RepoRoot -Update ([pscustomobject]@{
            update_id = 186
            callback_query = [pscustomobject]@{
                id = 'cq-rs'; data = ('d:s:' + $tokRs)
                from = [pscustomobject]@{ id = $user }
                message = [pscustomobject]@{ chat = [pscustomobject]@{ id = $chat }; message_id = 99 }
            }
        }) -ExpectedChatId $chat -AllowedUserId $user -BotToken '' -BaseCommit $baseSha)
$gotRsQ = Read-TelegramDevEntryRequest -RepoRoot $RepoRoot -RequestId $reqRs
$agentRs = [string]$gotRsQ.Record.agent_request_id
$allowRs = [string]$gotRsQ.Record.allow_paths[0]
$allowRsFull = Join-Path $RepoRoot ($allowRs -replace '/', '\')
New-Item -ItemType Directory -Force -Path (Split-Path $allowRsFull) | Out-Null
[IO.File]::WriteAllBytes($allowRsFull, $utf8.GetBytes("# resume-case`n"))
[void](Write-AgentTaskBridgeResultArtifact -RepoRoot $RepoRoot -RequestId $agentRs -Payload @{
        status = 'SUCCEEDED'; request_id = $agentRs; job_id = [string]$gotRsQ.Record.job_id
    })
[void](Invoke-TelegramDevEntryHostObserveCycle -RepoRoot $RepoRoot -BotToken '')
$apRs = Read-ApprovalState -Path (Get-ApprovalStatePath -Repo $RepoRoot)
$jobRs = [string](Read-TelegramDevEntryRequest -RepoRoot $RepoRoot -RequestId $reqRs).Record.job_id
$tokApRs = [string](Get-JobProperty $apRs.jobs[$jobRs] 'approval_token')
[void](Process-CallbackUpdate -State $apRs -Update ([pscustomobject]@{
            update_id = 187
            callback_query = [pscustomobject]@{
                id = 'cq-ars'; data = ('a:' + $tokApRs)
                from = [pscustomobject]@{ id = $user }
                message = [pscustomobject]@{ chat = [pscustomobject]@{ id = $chat }; message_id = 100; text = 'x' }
            }
        }) -ExpectedChatId $chat -AllowedUserId $user -Token '' -DoAnswer:$false `
        -ResolveLiveSha $resolveLive -RepoRoot $RepoRoot -BridgeDevEntryPublish)
$script:TdevMockRunnerMode = 'UNKNOWN'
$callsBeforeRs = [int]$script:TdevMockApplyCalls
[void](Invoke-TelegramDevEntryFormalPublishCycle -RepoRoot $RepoRoot -BotToken '')
$gotRsMid = Read-TelegramDevEntryRequest -RepoRoot $RepoRoot -RequestId $reqRs
Assert-True ([string]$gotRsMid.Record.status -eq 'PUBLISH_RUNNING') 'unknown_leaves_publish_running'
Assert-True ([string]$gotRsMid.Record.status -ne 'COMPLETED') 'unknown_forbids_completed'
$script:TdevMockRunnerMode = 'SUCCESS'
[void](Invoke-TelegramDevEntryFormalPublishCycle -RepoRoot $RepoRoot -BotToken '')
$gotRsDone = Read-TelegramDevEntryRequest -RepoRoot $RepoRoot -RequestId $reqRs
Assert-True ([string]$gotRsDone.Record.status -eq 'COMPLETED') 'resume_completes_after_verified_runner'
$callsAfterRs = [int]$script:TdevMockApplyCalls
Assert-True (($callsAfterRs - $callsBeforeRs) -eq 2) 'resume_invokes_apply_once_per_cycle'
[void](Invoke-TelegramDevEntryFormalPublishCycle -RepoRoot $RepoRoot -BotToken '')
Assert-True (([int]$script:TdevMockApplyCalls) -eq $callsAfterRs) 'resume_no_double_apply_after_completed'

# --- notify fail after verified runner: COMPLETED with formal_notify_ok=false (not fake pre-publish COMPLETED) ---
$okNf = [pscustomobject]@{
    update_id = 190
    message   = [pscustomobject]@{
        message_id = 101
        text       = '/dev Formal notify fail case'
        chat       = [pscustomobject]@{ id = $chat }
        from       = [pscustomobject]@{ id = $user }
    }
}
$rNf = Invoke-TelegramDevEntryRouteUpdate -RepoRoot $RepoRoot -Update $okNf `
    -ExpectedChatId $chat -AllowedUserId $user -BotToken '' -BaseCommit $baseSha
$reqNf = [string]$rNf.RequestId
$tokNf = [string](Read-TelegramDevEntryRequest -RepoRoot $RepoRoot -RequestId $reqNf).Record.start_token
[void](Invoke-TelegramDevEntryRouteUpdate -RepoRoot $RepoRoot -Update ([pscustomobject]@{
            update_id = 191
            callback_query = [pscustomobject]@{
                id = 'cq-nf'; data = ('d:s:' + $tokNf)
                from = [pscustomobject]@{ id = $user }
                message = [pscustomobject]@{ chat = [pscustomobject]@{ id = $chat }; message_id = 102 }
            }
        }) -ExpectedChatId $chat -AllowedUserId $user -BotToken '' -BaseCommit $baseSha)
$gotNfQ = Read-TelegramDevEntryRequest -RepoRoot $RepoRoot -RequestId $reqNf
$agentNf = [string]$gotNfQ.Record.agent_request_id
$allowNf = [string]$gotNfQ.Record.allow_paths[0]
$allowNfFull = Join-Path $RepoRoot ($allowNf -replace '/', '\')
New-Item -ItemType Directory -Force -Path (Split-Path $allowNfFull) | Out-Null
[IO.File]::WriteAllBytes($allowNfFull, $utf8.GetBytes("# notify-fail`n"))
[void](Write-AgentTaskBridgeResultArtifact -RepoRoot $RepoRoot -RequestId $agentNf -Payload @{
        status = 'SUCCEEDED'; request_id = $agentNf; job_id = [string]$gotNfQ.Record.job_id
    })
[void](Invoke-TelegramDevEntryHostObserveCycle -RepoRoot $RepoRoot -BotToken '')
$apNf = Read-ApprovalState -Path (Get-ApprovalStatePath -Repo $RepoRoot)
$jobNf = [string](Read-TelegramDevEntryRequest -RepoRoot $RepoRoot -RequestId $reqNf).Record.job_id
$tokApNf = [string](Get-JobProperty $apNf.jobs[$jobNf] 'approval_token')
[void](Process-CallbackUpdate -State $apNf -Update ([pscustomobject]@{
            update_id = 192
            callback_query = [pscustomobject]@{
                id = 'cq-anf'; data = ('a:' + $tokApNf)
                from = [pscustomobject]@{ id = $user }
                message = [pscustomobject]@{ chat = [pscustomobject]@{ id = $chat }; message_id = 103; text = 'x' }
            }
        }) -ExpectedChatId $chat -AllowedUserId $user -Token '' -DoAnswer:$false `
        -ResolveLiveSha $resolveLive -RepoRoot $RepoRoot -BridgeDevEntryPublish)
$script:TdevMockRunnerMode = 'SUCCESS'
$script:TelegramDevEntryNotifyForceFail = $true
$nfCycle = Invoke-TelegramDevEntryFormalPublishCycle -RepoRoot $RepoRoot -BotToken ''
$script:TelegramDevEntryNotifyForceFail = $false
$gotNfP = Read-TelegramDevEntryRequest -RepoRoot $RepoRoot -RequestId $reqNf
Assert-True ([string]$gotNfP.Record.status -eq 'COMPLETED') 'notify_fail_still_completed_after_verified'
Assert-True (-not [bool]$gotNfP.Record.formal_notify_ok) 'notify_fail_marks_formal_notify_ok_false'
$nfDetail = @($nfCycle.Details | Where-Object { $_.RequestId -eq $reqNf } | Select-Object -First 1)
Assert-True ($nfDetail.Count -eq 1 -and [string]$nfDetail[0].Reason -eq 'COMPLETED_NOTIFY_FAILED') 'notify_fail_surfaces_completed_notify_failed'
$callsNf = [int]$script:TdevMockApplyCalls
$nfRecycle = Invoke-TelegramDevEntryFormalPublishCycle -RepoRoot $RepoRoot -BotToken ''
Assert-True (([int]$script:TdevMockApplyCalls) -eq $callsNf) 'notify_fail_no_double_apply_on_rerun'
Assert-True ([int]$nfRecycle.Notified -ge 1) 'notify_recovery_from_host_formal_cycle'
$gotNf2 = Read-TelegramDevEntryRequest -RepoRoot $RepoRoot -RequestId $reqNf
Assert-True ([bool]$gotNf2.Record.formal_notify_ok) 'notify_recovery_sets_formal_notify_ok'
$nfDet2 = @($nfRecycle.Details | Where-Object { $_.RequestId -eq $reqNf } | Select-Object -First 1)
Assert-True ($nfDet2.Count -eq 1 -and [string]$nfDet2[0].Reason -eq 'NOTIFY_RECOVERED') 'notify_recovery_reason'
Assert-True (-not [bool]$nfDet2[0].ApplyInvoked) 'notify_recovery_no_apply'

# --- ALREADY_FINALIZED without Finalizer Job/READY/commit proof must NOT complete ---
$okUv = [pscustomobject]@{
    update_id = 193
    message   = [pscustomobject]@{
        message_id = 104
        text       = '/dev Unverified ALREADY_FINALIZED case'
        chat       = [pscustomobject]@{ id = $chat }
        from       = [pscustomobject]@{ id = $user }
    }
}
$rUv = Invoke-TelegramDevEntryRouteUpdate -RepoRoot $RepoRoot -Update $okUv `
    -ExpectedChatId $chat -AllowedUserId $user -BotToken '' -BaseCommit $baseSha
$reqUv = [string]$rUv.RequestId
$tokUv = [string](Read-TelegramDevEntryRequest -RepoRoot $RepoRoot -RequestId $reqUv).Record.start_token
[void](Invoke-TelegramDevEntryRouteUpdate -RepoRoot $RepoRoot -Update ([pscustomobject]@{
            update_id = 194
            callback_query = [pscustomobject]@{
                id = 'cq-uv'; data = ('d:s:' + $tokUv)
                from = [pscustomobject]@{ id = $user }
                message = [pscustomobject]@{ chat = [pscustomobject]@{ id = $chat }; message_id = 105 }
            }
        }) -ExpectedChatId $chat -AllowedUserId $user -BotToken '' -BaseCommit $baseSha)
$gotUvQ = Read-TelegramDevEntryRequest -RepoRoot $RepoRoot -RequestId $reqUv
$agentUv = [string]$gotUvQ.Record.agent_request_id
$allowUv = [string]$gotUvQ.Record.allow_paths[0]
$allowUvFull = Join-Path $RepoRoot ($allowUv -replace '/', '\')
New-Item -ItemType Directory -Force -Path (Split-Path $allowUvFull) | Out-Null
[IO.File]::WriteAllBytes($allowUvFull, $utf8.GetBytes("# unverified-already`n"))
[void](Write-AgentTaskBridgeResultArtifact -RepoRoot $RepoRoot -RequestId $agentUv -Payload @{
        status = 'SUCCEEDED'; request_id = $agentUv; job_id = [string]$gotUvQ.Record.job_id
    })
[void](Invoke-TelegramDevEntryHostObserveCycle -RepoRoot $RepoRoot -BotToken '')
$apUv = Read-ApprovalState -Path (Get-ApprovalStatePath -Repo $RepoRoot)
$jobUv = [string](Read-TelegramDevEntryRequest -RepoRoot $RepoRoot -RequestId $reqUv).Record.job_id
$tokApUv = [string](Get-JobProperty $apUv.jobs[$jobUv] 'approval_token')
[void](Process-CallbackUpdate -State $apUv -Update ([pscustomobject]@{
            update_id = 195
            callback_query = [pscustomobject]@{
                id = 'cq-auv'; data = ('a:' + $tokApUv)
                from = [pscustomobject]@{ id = $user }
                message = [pscustomobject]@{ chat = [pscustomobject]@{ id = $chat }; message_id = 106; text = 'x' }
            }
        }) -ExpectedChatId $chat -AllowedUserId $user -Token '' -DoAnswer:$false `
        -ResolveLiveSha $resolveLive -RepoRoot $RepoRoot -BridgeDevEntryPublish)
$script:TdevMockRunnerMode = 'ALREADY_UNVERIFIED'
[void](Invoke-TelegramDevEntryFormalPublishCycle -RepoRoot $RepoRoot -BotToken '')
$gotUvP = Read-TelegramDevEntryRequest -RepoRoot $RepoRoot -RequestId $reqUv
Assert-True ([string]$gotUvP.Record.status -eq 'PUBLISH_FAILED') 'unverified_already_finalized_fails'
Assert-True ([string]$gotUvP.Record.status -ne 'COMPLETED') 'unverified_already_forbids_completed'
Assert-True ([string]$gotUvP.Record.result_summary -like 'FORMAL_ALREADY_FINALIZED_UNVERIFIED*') 'unverified_already_reason'

# --- Runner gate: non-terminal other Job blocks without state wipe ---
$okGt = [pscustomobject]@{
    update_id = 196
    message   = [pscustomobject]@{
        message_id = 107
        text       = '/dev Runner gate other job non-terminal'
        chat       = [pscustomobject]@{ id = $chat }
        from       = [pscustomobject]@{ id = $user }
    }
}
$rGt = Invoke-TelegramDevEntryRouteUpdate -RepoRoot $RepoRoot -Update $okGt `
    -ExpectedChatId $chat -AllowedUserId $user -BotToken '' -BaseCommit $baseSha
$reqGt = [string]$rGt.RequestId
$tokGt = [string](Read-TelegramDevEntryRequest -RepoRoot $RepoRoot -RequestId $reqGt).Record.start_token
[void](Invoke-TelegramDevEntryRouteUpdate -RepoRoot $RepoRoot -Update ([pscustomobject]@{
            update_id = 197
            callback_query = [pscustomobject]@{
                id = 'cq-gt'; data = ('d:s:' + $tokGt)
                from = [pscustomobject]@{ id = $user }
                message = [pscustomobject]@{ chat = [pscustomobject]@{ id = $chat }; message_id = 108 }
            }
        }) -ExpectedChatId $chat -AllowedUserId $user -BotToken '' -BaseCommit $baseSha)
$gotGtQ = Read-TelegramDevEntryRequest -RepoRoot $RepoRoot -RequestId $reqGt
$agentGt = [string]$gotGtQ.Record.agent_request_id
$allowGt = [string]$gotGtQ.Record.allow_paths[0]
$allowGtFull = Join-Path $RepoRoot ($allowGt -replace '/', '\')
New-Item -ItemType Directory -Force -Path (Split-Path $allowGtFull) | Out-Null
[IO.File]::WriteAllBytes($allowGtFull, $utf8.GetBytes("# gate-block`n"))
[void](Write-AgentTaskBridgeResultArtifact -RepoRoot $RepoRoot -RequestId $agentGt -Payload @{
        status = 'SUCCEEDED'; request_id = $agentGt; job_id = [string]$gotGtQ.Record.job_id
    })
[void](Invoke-TelegramDevEntryHostObserveCycle -RepoRoot $RepoRoot -BotToken '')
$apGt = Read-ApprovalState -Path (Get-ApprovalStatePath -Repo $RepoRoot)
$jobGt = [string](Read-TelegramDevEntryRequest -RepoRoot $RepoRoot -RequestId $reqGt).Record.job_id
$tokApGt = [string](Get-JobProperty $apGt.jobs[$jobGt] 'approval_token')
[void](Process-CallbackUpdate -State $apGt -Update ([pscustomobject]@{
            update_id = 198
            callback_query = [pscustomobject]@{
                id = 'cq-agt'; data = ('a:' + $tokApGt)
                from = [pscustomobject]@{ id = $user }
                message = [pscustomobject]@{ chat = [pscustomobject]@{ id = $chat }; message_id = 109; text = 'x' }
            }
        }) -ExpectedChatId $chat -AllowedUserId $user -Token '' -DoAnswer:$false `
        -ResolveLiveSha $resolveLive -RepoRoot $RepoRoot -BridgeDevEntryPublish)
$otherState = New-EmptyReadyRunnerState
$otherState['job_id'] = 'JOB-OTHER-NON-TERMINAL'
$otherState['status'] = 'AUTHORIZED'
$otherState['ready_fingerprint'] = 'other-fp'
Save-ReadyRunnerState -Path (Get-ReadyRunnerStatePath -Repo $RepoRoot) -State $otherState
$callsGt = [int]$script:TdevMockApplyCalls
$script:TdevMockRunnerMode = 'SUCCESS'
$gtCycle = Invoke-TelegramDevEntryFormalPublishCycle -RepoRoot $RepoRoot -BotToken ''
$gotGtP = Read-TelegramDevEntryRequest -RepoRoot $RepoRoot -RequestId $reqGt
Assert-True ([string]$gotGtP.Record.status -eq 'PUBLISH_RUNNING') 'gate_nonterminal_leaves_running'
Assert-True ([string]$gotGtP.Record.status -ne 'COMPLETED') 'gate_nonterminal_forbids_completed'
Assert-True (([int]$script:TdevMockApplyCalls) -eq $callsGt) 'gate_nonterminal_no_apply'
$stAfter = Read-ReadyRunnerState -Path (Get-ReadyRunnerStatePath -Repo $RepoRoot)
Assert-True ([string]$stAfter['job_id'] -eq 'JOB-OTHER-NON-TERMINAL') 'gate_nonterminal_no_state_wipe'
Assert-True ([string]$stAfter['status'] -eq 'AUTHORIZED') 'gate_nonterminal_status_preserved'
$gtDet = @($gtCycle.Details | Where-Object { $_.RequestId -eq $reqGt } | Select-Object -First 1)
Assert-True ($gtDet.Count -eq 1 -and [string]$gtDet[0].Reason -eq 'STALE_RUNNER_STATE_OTHER_JOB_NON_TERMINAL') 'gate_nonterminal_reason'

# Terminal other Job → IDLE transition then formal success
$otherState2 = New-EmptyReadyRunnerState
$otherState2['job_id'] = 'JOB-OTHER-TERMINAL'
$otherState2['status'] = 'FINALIZED'
$otherState2['ready_fingerprint'] = 'other-term-fp'
Save-ReadyRunnerState -Path (Get-ReadyRunnerStatePath -Repo $RepoRoot) -State $otherState2
$callsTerm = [int]$script:TdevMockApplyCalls
$script:TdevMockRunnerMode = 'SUCCESS'
[void](Invoke-TelegramDevEntryFormalPublishCycle -RepoRoot $RepoRoot -BotToken '')
$gotGtDone = Read-TelegramDevEntryRequest -RepoRoot $RepoRoot -RequestId $reqGt
Assert-True ([string]$gotGtDone.Record.status -eq 'COMPLETED') 'gate_terminal_other_allows_complete'
Assert-True (([int]$script:TdevMockApplyCalls) -eq ($callsTerm + 1)) 'gate_terminal_other_applies_once'

# --- Approval issue failure resume via Host observe (no Agent re-run) ---
$okAi = [pscustomobject]@{
    update_id = 199
    message   = [pscustomobject]@{
        message_id = 110
        text       = '/dev Approval issue resume case'
        chat       = [pscustomobject]@{ id = $chat }
        from       = [pscustomobject]@{ id = $user }
    }
}
$rAi = Invoke-TelegramDevEntryRouteUpdate -RepoRoot $RepoRoot -Update $okAi `
    -ExpectedChatId $chat -AllowedUserId $user -BotToken '' -BaseCommit $baseSha
$reqAi = [string]$rAi.RequestId
$tokAi = [string](Read-TelegramDevEntryRequest -RepoRoot $RepoRoot -RequestId $reqAi).Record.start_token
[void](Invoke-TelegramDevEntryRouteUpdate -RepoRoot $RepoRoot -Update ([pscustomobject]@{
            update_id = 205
            callback_query = [pscustomobject]@{
                id = 'cq-ai'; data = ('d:s:' + $tokAi)
                from = [pscustomobject]@{ id = $user }
                message = [pscustomobject]@{ chat = [pscustomobject]@{ id = $chat }; message_id = 111 }
            }
        }) -ExpectedChatId $chat -AllowedUserId $user -BotToken '' -BaseCommit $baseSha)
$gotAiQ = Read-TelegramDevEntryRequest -RepoRoot $RepoRoot -RequestId $reqAi
$agentAi = [string]$gotAiQ.Record.agent_request_id
$allowAi = [string]$gotAiQ.Record.allow_paths[0]
$allowAiFull = Join-Path $RepoRoot ($allowAi -replace '/', '\')
New-Item -ItemType Directory -Force -Path (Split-Path $allowAiFull) | Out-Null
[IO.File]::WriteAllBytes($allowAiFull, $utf8.GetBytes("# approval-issue-resume`n"))
[void](Write-AgentTaskBridgeResultArtifact -RepoRoot $RepoRoot -RequestId $agentAi -Payload @{
        status = 'SUCCEEDED'; request_id = $agentAi; job_id = [string]$gotAiQ.Record.job_id
    })
# Real send-boundary failure: inject fail AFTER PENDING state save (notified=false remains).
$script:TelegramDevEntryApprovalSendDryRun = $true
try {
    $env:TELEGRAM_APPROVAL_INJECT_SEND_FAIL = '1'
    [void](Invoke-TelegramDevEntryHostObserveCycle -RepoRoot $RepoRoot -BotToken '')
}
finally {
    Remove-Item Env:\TELEGRAM_APPROVAL_INJECT_SEND_FAIL -ErrorAction SilentlyContinue
}
$gotAiV = Read-TelegramDevEntryRequest -RepoRoot $RepoRoot -RequestId $reqAi
Assert-True ([string]$gotAiV.Record.status -eq 'AWAITING_PUBLISH_APPROVAL') 'approval_issue_case_awaiting'
Assert-True ([string]$gotAiV.Record.publish_status -eq 'APPROVAL_ISSUE_FAILED') 'approval_issue_failed_after_send_inject'
$jidAi = [string]$gotAiV.Record.job_id
$apAiPath = Get-ApprovalStatePath -Repo $RepoRoot
$apAiFail = Read-ApprovalState -Path $apAiPath
Assert-True ($apAiFail.jobs.ContainsKey($jidAi)) 'approval_pending_state_after_send_fail'
Assert-True ([string](Get-JobProperty $apAiFail.jobs[$jidAi] 'status') -eq 'PENDING_APPROVAL') 'approval_status_pending_after_send_fail'
Assert-True (-not [bool](Get-JobProperty $apAiFail.jobs[$jidAi] 'notified')) 'approval_notified_false_after_send_fail'
$tokenAiBefore = [string](Get-JobProperty $apAiFail.jobs[$jidAi] 'approval_token')
$expAiBefore = [string](Get-JobProperty $apAiFail.jobs[$jidAi] 'expires_at')
$shaAiBefore = [string](Get-JobProperty $apAiFail.jobs[$jidAi] 'job_sha256')
Assert-True (-not [string]::IsNullOrWhiteSpace($tokenAiBefore)) 'approval_token_present_after_send_fail'
Assert-True (-not [string]::IsNullOrWhiteSpace($expAiBefore)) 'approval_expires_present_after_send_fail'
$evAiFail = Test-TelegramDevEntryApprovalSendEvidence -RepoRoot $RepoRoot -JobId $jidAi
Assert-True ((-not [bool]$evAiFail.Ok) -and [bool]$evAiFail.NeedsNotifyResume) 'send_evidence_pending_unnotified'
Assert-True ([string]$evAiFail.Reason -eq 'PENDING_UNNOTIFIED') 'send_evidence_reason_pending_unnotified'
# Host resume via formal Send (no ForceResend, no hand-built token, no state wipe).
$aiResume = Invoke-TelegramDevEntryHostObserveCycle -RepoRoot $RepoRoot -BotToken ''
Assert-True ([int]$aiResume.Resumed -ge 1) 'host_resumes_approval_issue'
$gotAiR = Read-TelegramDevEntryRequest -RepoRoot $RepoRoot -RequestId $reqAi
Assert-True ([string]$gotAiR.Record.publish_status -eq 'PENDING_APPROVAL_ISSUED') 'approval_reissued_after_host_resume'
$aiDet = @($aiResume.Details | Where-Object { $_.RequestId -eq $reqAi -and $_.Action -eq 'APPROVAL_ISSUE_RESUME' } | Select-Object -First 1)
Assert-True ($aiDet.Count -eq 1 -and [bool]$aiDet[0].Ok) 'approval_issue_resume_detail_ok'
Assert-True ([string]$aiDet[0].Reason -eq 'NOTIFY_RESUMED') 'approval_resume_notify_resumed'
$apAiOk = Read-ApprovalState -Path $apAiPath
Assert-True ([bool](Get-JobProperty $apAiOk.jobs[$jidAi] 'notified')) 'approval_notified_true_after_host_resume'
$tokenAiAfter = [string](Get-JobProperty $apAiOk.jobs[$jidAi] 'approval_token')
$expAiAfter = [string](Get-JobProperty $apAiOk.jobs[$jidAi] 'expires_at')
$shaAiAfter = [string](Get-JobProperty $apAiOk.jobs[$jidAi] 'job_sha256')
Assert-True ($tokenAiAfter -ceq $tokenAiBefore) 'approval_token_preserved_on_resume'
Assert-True ($expAiAfter -ceq $expAiBefore) 'approval_expires_preserved_on_resume'
Assert-True ($shaAiAfter -ceq $shaAiBefore) 'approval_job_sha_preserved_on_resume'
# Valid a: callback with preserved Send-issued token → PUBLISH_APPROVED.
[void](Process-CallbackUpdate -State $apAiOk -Update ([pscustomobject]@{
            update_id = 206
            callback_query = [pscustomobject]@{
                id = 'cq-ai-ok'; data = ('a:' + $tokenAiAfter)
                from = [pscustomobject]@{ id = $user }
                message = [pscustomobject]@{ chat = [pscustomobject]@{ id = $chat }; message_id = 112; text = 'x' }
            }
        }) -ExpectedChatId $chat -AllowedUserId $user -Token '' -DoAnswer:$false `
        -ResolveLiveSha $resolveLive -RepoRoot $RepoRoot -BridgeDevEntryPublish)
Save-ApprovalState -Path $apAiPath -State $apAiOk
$gotAiCb = Read-TelegramDevEntryRequest -RepoRoot $RepoRoot -RequestId $reqAi
Assert-True ([string]$gotAiCb.Record.status -eq 'PUBLISH_APPROVED') 'approval_resume_callback_publishes_approved'
# Agent artifact untouched / not re-queued: still SUCCEEDED single result.
$artAi = Read-TelegramDevEntryAgentResultArtifact -RepoRoot $RepoRoot -AgentRequestId $agentAi
Assert-True ([bool]$artAi.Ok -and [string]$artAi.Status -eq 'SUCCEEDED') 'approval_resume_no_agent_rerun'

# --- verify mismatch path (separate request) ---
$okUp2 = [pscustomobject]@{
    update_id = 200
    message   = [pscustomobject]@{
        message_id = 50
        text       = '/dev Write a short pilot note'
        chat       = [pscustomobject]@{ id = $chat }
        from       = [pscustomobject]@{ id = $user }
    }
}
$r2 = Invoke-TelegramDevEntryRouteUpdate -RepoRoot $RepoRoot -Update $okUp2 `
    -ExpectedChatId $chat -AllowedUserId $user -BotToken '' -BaseCommit $baseSha
$req2 = [string]$r2.RequestId
$gotB = Read-TelegramDevEntryRequest -RepoRoot $RepoRoot -RequestId $req2
$token2 = [string]$gotB.Record.start_token
$start2 = [pscustomobject]@{
    update_id      = 201
    callback_query = [pscustomobject]@{
        id      = 'cq2'
        data    = ('d:s:' + $token2)
        from    = [pscustomobject]@{ id = $user }
        message = [pscustomobject]@{ chat = [pscustomobject]@{ id = $chat }; message_id = 51 }
    }
}
[void](Invoke-TelegramDevEntryRouteUpdate -RepoRoot $RepoRoot -Update $start2 `
        -ExpectedChatId $chat -AllowedUserId $user -BotToken '' -BaseCommit $baseSha)
$impl2 = Invoke-TelegramDevEntrySimulateCursorImplement -RepoRoot $RepoRoot -RequestId $req2 -Content "# bad`n"
Assert-True ([bool]$impl2.Ok) 'mismatch_fixture_written'
$verBad = Invoke-TelegramDevEntryVerifyAndNotify -RepoRoot $RepoRoot -RequestId $req2 -BotToken '' `
    -ExpectedContentSha256 ('0' * 64)
Assert-True ((-not [bool]$verBad.Ok) -and $verBad.Reason -eq 'CONTENT_SHA_MISMATCH') 'verify_content_mismatch'
$gotBad = Read-TelegramDevEntryRequest -RepoRoot $RepoRoot -RequestId $req2
Assert-True ([string]$gotBad.Record.status -eq 'VERIFY_FAILED') 'verify_failed_status'

# --- verify missing file ---
$okUp3 = [pscustomobject]@{
    update_id = 300
    message   = [pscustomobject]@{
        message_id = 60
        text       = '/dev Missing file case'
        chat       = [pscustomobject]@{ id = $chat }
        from       = [pscustomobject]@{ id = $user }
    }
}
$r3 = Invoke-TelegramDevEntryRouteUpdate -RepoRoot $RepoRoot -Update $okUp3 `
    -ExpectedChatId $chat -AllowedUserId $user -BotToken '' -BaseCommit $baseSha
$req3 = [string]$r3.RequestId
$token3 = [string](Read-TelegramDevEntryRequest -RepoRoot $RepoRoot -RequestId $req3).Record.start_token
$start3 = [pscustomobject]@{
    update_id      = 301
    callback_query = [pscustomobject]@{
        id      = 'cq3'
        data    = ('d:s:' + $token3)
        from    = [pscustomobject]@{ id = $user }
        message = [pscustomobject]@{ chat = [pscustomobject]@{ id = $chat }; message_id = 61 }
    }
}
[void](Invoke-TelegramDevEntryRouteUpdate -RepoRoot $RepoRoot -Update $start3 `
        -ExpectedChatId $chat -AllowedUserId $user -BotToken '' -BaseCommit $baseSha)
[void](Invoke-TelegramDevEntrySimulateCursorImplement -RepoRoot $RepoRoot -RequestId $req3 -SkipWrite)
$verMiss = Invoke-TelegramDevEntryVerifyAndNotify -RepoRoot $RepoRoot -RequestId $req3 -BotToken ''
Assert-True ((-not [bool]$verMiss.Ok) -and $verMiss.Reason -eq 'ALLOW_FILE_MISSING') 'verify_missing_file'

# --- approval a: callback is not claimed as IsDev ---
$appr = [pscustomobject]@{
    update_id      = 400
    callback_query = [pscustomobject]@{
        id      = 'cqA'
        data    = 'a:0123456789abcdef'
        from    = [pscustomobject]@{ id = $user }
        message = [pscustomobject]@{ chat = [pscustomobject]@{ id = $chat }; message_id = 30 }
    }
}
$rAppr = Invoke-TelegramDevEntryRouteUpdate -RepoRoot $RepoRoot -Update $appr `
    -ExpectedChatId $chat -AllowedUserId $user -BotToken '' -BaseCommit $baseSha
Assert-True ((-not [bool]$rAppr.IsDev) -and [bool]$rAppr.Ok) 'approval_callback_passthrough_same_poller'

# --- adapter allow scope ---
$jobId = [string]$got2.Record.job_id
$allow = @($got2.Record.allow_paths | ForEach-Object { [string]$_ })
$scopeOk = Test-AgentAdapterTelegramDevEntryAllowScope -JobId $jobId -AllowPaths $allow
Assert-True ([bool]$scopeOk.Ok) 'adapter_allow_scope_ok'
$scopeBad = Test-AgentAdapterTelegramDevEntryAllowScope -JobId $jobId -AllowPaths @('scripts/foo.ps1')
Assert-True (-not [bool]$scopeBad.Ok) 'adapter_reject_foreign_path'
$scopeMulti = Test-AgentAdapterTelegramDevEntryAllowScope -JobId $jobId -AllowPaths @($allow[0], 'docs/telegram-pilot/work/other.md')
Assert-True (-not [bool]$scopeMulti.Ok) 'adapter_reject_multi_allow'

# --- status ---
$st = [pscustomobject]@{
    update_id = 500
    message   = [pscustomobject]@{
        message_id = 40
        text       = ('/status ' + $reqId)
        chat       = [pscustomobject]@{ id = $chat }
        from       = [pscustomobject]@{ id = $user }
    }
}
$rSt = Invoke-TelegramDevEntryRouteUpdate -RepoRoot $RepoRoot -Update $st `
    -ExpectedChatId $chat -AllowedUserId $user -BotToken '' -BaseCommit $baseSha
Assert-True ([bool]$rSt.Ok -and [bool]$rSt.IsDev) 'status_ok'

# --- unknown update quarantined + advanced ---
$weird = [pscustomobject]@{ update_id = 600; inline_query = [pscustomobject]@{ id = 'iq' } }
$rW = Invoke-TelegramDevEntryRouteUpdate -RepoRoot $RepoRoot -Update $weird `
    -ExpectedChatId $chat -AllowedUserId $user -BotToken '' -BaseCommit $baseSha
Assert-True ([bool]$rW.Advanced -and $rW.Reason -eq 'UNKNOWN_UPDATE_TYPE') 'unknown_quarantine_advance'
$qPath = Join-Path (Get-TelegramDevEntryRoot $RepoRoot) 'quarantine\600.json'
Assert-True (Test-Path -LiteralPath $qPath) 'quarantine_file_exists'

# Host receiver wiring: EnableDevEntry without allowed user (structural check via script text)
$recv = Get-Content -LiteralPath (Join-Path $here 'Receive-TelegramApprovals.ps1') -Raw
Assert-True ($recv -match 'DEV_ENTRY_ALLOWED_USER_REQUIRED') 'receiver_requires_allowed_user'
Assert-True ($recv -match 'EnableDevEntry') 'receiver_has_dev_entry_switch'
Assert-True ($recv -match 'BridgeDevEntryPublish' -and $recv -match 'Complete-TelegramDevEntryPublishApproval') 'receiver_wires_a_r_publish_bridge'
$hostTxt = Get-Content -LiteralPath (Join-Path $here 'Start-PipelineControlPlaneHost.ps1') -Raw
Assert-True ($hostTxt -match 'TELEGRAM_DEV_ENTRY_ENABLED') 'host_wires_dev_entry_flag'
Assert-True ($hostTxt -match 'PHASE=TELEGRAM_DEV_ENTRY_OBSERVE' -and $hostTxt -match 'Invoke-TelegramDevEntryHostObserveCycle') 'host_wires_observe_cycle'
Assert-True ($hostTxt -match 'PHASE=TELEGRAM_DEV_ENTRY_FORMAL_PUBLISH' -and $hostTxt -match 'Invoke-TelegramDevEntryFormalPublishCycle') 'host_wires_formal_publish_cycle'
$tdevSrc = Get-Content -LiteralPath (Join-Path $here 'TelegramDevEntryCommon.ps1') -Raw
Assert-True ($tdevSrc -match 'Send-TelegramJobApprovalRequest' -and $tdevSrc -match 'Register-TelegramDevEntryPublishApproval') 'tdev_issues_formal_approval_send'
Assert-True ($tdevSrc -match 'Test-JobPostApprovalRunnerGate' -and $tdevSrc -match 'Invoke-JobPostApprovalRunnerIdleTransition') 'tdev_reuses_runner_gate_idle'
Assert-True ($tdevSrc -match 'Ensure-JobPostApprovalReadyReport' -and $tdevSrc -match 'Invoke-JobPostApprovalReadyRunner') 'tdev_hands_off_formal_runner'
Assert-True ($tdevSrc -match 'Test-TelegramDevEntryFormalPublishObserved') 'tdev_verifies_already_finalized'
Assert-True ($tdevSrc -notmatch 'TelegramDevEntryFormalRunnerFixture') 'tdev_no_whole_handoff_fixture'
Assert-True ($tdevSrc -notmatch 'formal_record_no_remote_push') 'tdev_no_local_json_completed_marker'
Assert-True ($tdevSrc -match 'APPROVAL_ISSUE_FAILED' -and $tdevSrc -match 'NOTIFY_RECOVERED') 'tdev_host_notify_and_approval_resume'
Assert-True ($tdevSrc -match 'Test-TelegramDevEntryApprovalSendEvidence' -and $tdevSrc -match 'PENDING_UNNOTIFIED') 'tdev_requires_send_evidence'
Assert-True ($tdevSrc -match 'NOTIFY_RESUMED') 'tdev_notify_resume_reason'

# Implementation clone must stay free of UE review dirs and of this suite's fixture residue.
$ueDocs = @(Get-ChildItem -LiteralPath (Join-Path $implRoot 'docs\reviews') -Directory -Filter 'ue-*' -ErrorAction SilentlyContinue)
Assert-True ($ueDocs.Count -eq 0) 'no_ue_review_docs_in_impl_clone'
$implInboxResidue = @(Get-ChildItem -LiteralPath (Join-Path $implRoot 'jobs\inbox') -Filter 'JOB-TELEGRAM-DEV-ENTRY-tdev-*.md' -File -ErrorAction SilentlyContinue)
Assert-True ($implInboxResidue.Count -eq 0) 'impl_clone_inbox_has_no_tdev_fixture'
$implWorkResidue = @(Get-ChildItem -LiteralPath (Join-Path $implRoot 'docs\telegram-pilot\work') -Filter 'tdev-*.md' -File -ErrorAction SilentlyContinue)
Assert-True ($implWorkResidue.Count -eq 0) 'impl_clone_work_has_no_tdev_fixture'
$workRootFull = [IO.Path]::GetFullPath($RepoRoot).TrimEnd('\', '/')
$implFull = [IO.Path]::GetFullPath($implRoot).TrimEnd('\', '/')
Assert-True ($workRootFull -ine $implFull) 'fixture_workroot_distinct_from_impl'

Write-Host ("RESULT fail={0}" -f $fail)
Write-Host ("FIXTURE_ROOT_KEEP={0}" -f $fixture)
if ($fail -gt 0) { exit 1 }
exit 0
