# Job Lifecycle Continuation

**Job:** `JOB-LIFECYCLE-CONTINUATION-001`  
**Status:** implemented

## Purpose

Close the Pipeline gap between authoritative Agent terminal success and Typed Executor validation without vendor adapters or Job Intake embedding Typed execution.

```text
AGENT_DONE (authoritative Agent SUCCEEDED + completed_edit)
        │
        ▼  JobLifecycleContinuation (Pipeline-owned)
Typed pending: RUN_VALIDATION suite=approval_gate_local  (exactly once)
        │
        ▼  existing Typed Bridge (unchanged)
VALIDATING → observe Typed terminal
        │
        ├─ SUCCEEDED + passed=true → approval_ready (no ACTION REQUIRED here)
        └─ FAILED / TIMEOUT / passed=false → fail-closed (no ACTION REQUIRED)
```

Authoritative **nested** Agent terminal `FAILED` / `BLOCKED` (even when bridge outer status is `SUCCEEDED`) fail-closes Intake to `FAILED`/`BLOCKED` with exactly-once `[LIFECYCLE] FAILED|BLOCKED` notify — never perpetual `SKIP`/`PARK`. Non-terminal nested statuses (`RUNNING`/`PENDING`/…) wait without Typed enqueue. Bridge outer `SUCCEEDED` alone is never Agent success.

## Non-goals

- No Cursor adapter → Typed Executor calls
- No Job Intake → Typed Executor execution
- No Job/AI-chosen validation suite
- No arbitrary shell/script/argv from Job
- No duplicate Typed enqueue across Host crash/restart/replay
- No approval ACTION REQUIRED from this component (success or failure)
- No Agent result guessing when malformed/missing

## Anti-starvation

Parked terminal-for-this-stage (`APPROVAL_READY` / `validation_status=PASSED`) and wait/replay statuses do **not** consume the per-cycle action budget. Actionable `AGENT_DONE` is prioritized so a long-lived prior Job cannot block later Typed enqueue. Parked-only cycles report `IDLE` + `parked` count (bounded observability).

## Idempotency

Deterministic Typed `request_id` = `cont-val-<agent_request_id>`.  
Bookkeeping on Job Intake record: `validation_request_id`, `validation_status`.  
Presence in Typed `pending|processing|done|rejected|results` ⇒ `ALREADY_ENQUEUED`.

## Host wiring

`PHASE=LIFECYCLE_CONTINUATION` after Agent Bridge + first lifecycle advance; before health write. Typed Bridge / Agent Bridge responsibilities unchanged.

## LocalValidation

`scripts/Invoke-JobLifecycleContinuationValidation.ps1`
