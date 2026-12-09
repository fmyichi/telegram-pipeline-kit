# Job Post-Approval Continuation

**Job:** `JOB-POST-APPROVAL-CONTINUATION-001`  
**Status:** implemented

## Purpose

After Telegram ACTION REQUIRED is trusted `APPROVED`, automatically drive the existing Ready Runner / Finalizer path without Cursor desktop input, and without embedding finalize into Cursor adapter, Agent Bridge, Typed Bridge, Job Intake, or JobApprovalContinuation.

```text
AWAITING_APPROVAL + trusted APPROVED (hash-bound)
        │
        ▼  JobPostApprovalContinuation (Pipeline-owned)
re-check Agent / Typed / scope / expected_base / dirty ⊆ allow
        │
        ▼
lifecycle → APPROVED
        │
        ▼  Ready Runner gate (same Job | other terminal→IDLE | other non-terminal→BLOCKED)
Ensure/Discover READY_FOR_FINALIZE
        │
        ▼
Invoke-ReadyFinalizerRunner DryRun → Apply (exactly once)
        │
        ▼
lifecycle → FINALIZING → VERIFIED
        │
        ▼  JobIntake Advance (existing)
COMPLETED notify when Finalizer same job_id + FINALIZED + verify_ok
```

## Non-goals

- Do **not** treat `ApprovalState.used=true` alone as finalize authorization or completion.
- Do **not** send Telegram COMPLETED from this component.
- Do **not** unconditional Runner state delete/rewrite.
- Do **not** ForceResend / Cursor native Run / direct git commit/push.

## Host

`PHASE=POST_APPROVAL_CONTINUATION` after `APPROVAL_CONTINUATION`. Health: `post_approval_continuation`.

## Starvation

Historical `COMPLETED` / `VERIFIED` / `BLOCKED` / parked Jobs do not consume the per-cycle action budget that should go to a new trusted-APPROVED `AWAITING_APPROVAL` Job.

## Waiting vs sticky BLOCKED

`APPROVAL_NOT_APPROVED` and `APPROVAL_MISSING` are **retryable waiting** (`Status=WAITING`): do **not** set `post_approval_blocked=true`. Later cycles re-evaluate the same Job when trusted `APPROVED` appears.

True fail-closed reasons (hash mismatch, rejected approval, Agent/Typed/scope/base failures, etc.) remain sticky `post_approval_blocked`.
