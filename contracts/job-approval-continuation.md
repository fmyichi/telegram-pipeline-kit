# Job Approval Continuation

**Job:** `JOB-LIFECYCLE-APPROVAL-CONTINUATION-001`  
**Status:** implemented

## Purpose

After `JobLifecycleContinuation` sets `approval_ready` from authoritative Typed `RUN_VALIDATION` success, automatically issue **exactly one** Telegram ACTION REQUIRED using the existing approval gate — without embedding approval into Cursor adapter, Agent Bridge, Typed Bridge, or Job Intake.

```text
VALIDATING + approval_ready + validation_status=PASSED
        │
        ▼  JobApprovalContinuation (Pipeline-owned)
Send-TelegramJobApprovalRequest (Job live hash bound)
        │
        ▼
PENDING_APPROVAL → (Advance) AWAITING_APPROVAL
```

## Preconditions (fail-closed)

- Live inbox Job SHA == intake `content_sha256`
- Agent terminal SUCCEEDED + `completed_edit`
- Changed paths ⊆ declared `allow_paths`
- Typed terminal SUCCEEDED + `passed=true`
- No reuse of another Job’s approval row
- Replay/restart → `ALREADY_NOTIFIED` (no duplicate ACTION REQUIRED)

## Host

`PHASE=APPROVAL_CONTINUATION` after `LIFECYCLE_CONTINUATION`. Health: `approval_continuation`.
