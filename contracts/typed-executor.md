# Typed Executor (MVP implemented)

**Status:** MVP implemented (`JOB-TYPED-EXECUTOR-MVP-001`) — entry point `scripts/Invoke-TypedExecutor.ps1`  
**Architecture:** `JOB-MOBILE-FIRST-AGENT-EXECUTOR-ARCH-001` / commit `29361634e0431876c149890b376ea8321048fe75`  
**Related:** [`telegram-approval-gate.md`](telegram-approval-gate.md), [`pipeline-finalizer.md`](pipeline-finalizer.md), [`agent-adapter.md`](agent-adapter.md), [`blocked-recovery.md`](blocked-recovery.md), [`gamma-execution-allowlist.md`](gamma-execution-allowlist.md)

## Purpose

Move deterministic, allowlisted Pipeline operations out of Cursor native `Run` into a **Pipeline-owned Typed Executor**.

Human mobile path target:

``` text
ChatGPT (plan)  +  Telegram (approve)
        ->  Control Plane / Typed Executor
        ->  (optional) Agent Adapter -> AI worker for REASONING/EDIT only
```

Telegram approval does **not** unlock Cursor Run (`PIPELINE_APPROVED_CURSOR_STILL_BLOCKED`). Typed execution must not depend on that bridge.

## Non-goals

- No arbitrary `command` / `shell` / `argv` string field in the trusted protocol
- No Cursor UI automation
- No Telegram free-text shell
- No Always Run / privilege elevation / Windows Service / Task Scheduler mutation from this contract
- No new AI-vendor dependency in Pipeline core
- No silent widening of allowlists by AI-authored content

## Trust rule

**AI-generated operation requests are untrusted input** until:

1. Schema/typed-field validation passes;
2. Policy allowlist accepts the `operation` type + version;
3. Repository / `job_id` / workspace bindings match local truth;
4. Approval preconditions (when required) are proven via existing Control Plane trust objects;
5. Parameters are within fixed enums / exact path allowlists (no path traversal).

## Protocol envelope (`schema_version: 1`)

Trusted request (conceptual; JSON or restricted YAML — same restricted subset as Finalizer READY):

``` yaml
schema_version: 1
operation: REPO_STATUS          # enum only
operation_version: 1
request_id: "<uuid>"            # caller-generated; used for idempotency/audit
correlation_id: "<uuid>"        # ties adapter turn / human session
job_id: JOB-...                 # required for job-scoped ops
repo: example/kit-repo
workspace_root: "C:/path/to/your/clone"
requested_by: agent_adapter|control_plane|human_tool
params: {}                      # operation-specific; no freeform shell
```

Trusted result:

``` yaml
schema_version: 1
operation: REPO_STATUS
operation_version: 1
request_id: "<uuid>"
correlation_id: "<uuid>"
job_id: JOB-...
executor_id: typed-executor-local-v1
started_at: "<iso8601>"
finished_at: "<iso8601>"
status: SUCCEEDED|FAILED|REJECTED|TIMEOUT|CANCELLED|DENIED_APPROVAL
reason: ""                      # machine code when not SUCCEEDED
result: {}                      # bounded, redacted fields only
audit_id: "<opaque>"            # points to local audit record
```

### Forbidden fields (any nesting)

`command`, `shell`, `powershell`, `bash`, `cmd`, `script`, `iex`, `invoke_expression`, `argv`, `executable`, `cwd_override` (except fixed workspace_root binding), raw credential fields.

## Common fields (every operation)

| Field | Rule |
|-------|------|
| `operation` / `operation_version` | Closed enum; unknown → `REJECTED` |
| `job_id` | Required except pure repo ops marked below; must exist under `jobs/inbox/` when required |
| `repo` | Must equal `example/kit-repo` |
| `workspace_root` | Absolute; must match Executor workspace |
| `request_id` | Idempotency key (see below) |
| Approval | Per-operation; uses existing Telegram Job approval / elevated-op contracts — **no new trust root** |
| Timeout | Hard wall-clock; on expiry → `TIMEOUT`, no partial Git mutation left untracked |
| Cancellation | Cooperative cancel flag in local state; in-flight Git mutations follow Finalizer fail-closed rules |
| Audit | Append-only local record under `.pipeline-local/` (gitignored): request hash, result status, timings; **no secrets** |
| Replay | Same `request_id` + identical request fingerprint → return prior terminal result (`ALREADY_DONE`); conflicting fingerprint → `REJECTED` |

## MVP operation set (selected)

Smallest useful set that removes Cursor Run from the typed stages of a normal Job:

| Operation | MVP? | Notes |
|-----------|------|--------|
| `REPO_STATUS` | **Yes** | Read-only git/worktree snapshot |
| `SYNC_REPOSITORY` | **Yes** | `fetch` + ff-only to `origin/main` (or fail closed on diverge) |
| `RUN_VALIDATION` | **Yes** | Invoke **named** validation suite keys only |
| `FINALIZE_JOB` | **Yes** | Thin gate → existing Ready Finalizer Runner / Finalizer |
| `VERIFY_REMOTE` | **Yes** | `fetch` + compare local HEAD vs `origin/main` |
| `READ_JOB_STATE` | **Yes** | Redacted approval/runner/finalizer/host summary |
| `RUN_TEST_SUITE` | Later | Fold into `RUN_VALIDATION` suites first |
| `RUN_SECRET_SCAN` | Later | Already inside Finalizer; optional standalone later |

### `REPO_STATUS` (v1)

- **Params:** none (or optional `include_diff: bool` default false; diff truncated)
- **Approval:** no (read-only)
- **Preconditions:** workspace is the bound repo; git available
- **Result (bounded):** `branch`, `head_sha`, `origin_main_sha` (local ref), `dirty` bool, `porcelain_paths[]` (capped), optional truncated diff summary
- **Idempotent:** yes (read-only)
- **Failures:** `GIT_UNAVAILABLE`, `REPO_IDENTITY_MISMATCH`, `TIMEOUT`

### `SYNC_REPOSITORY` (v1)

- **Params:** `mode: ff_only_main` (only allowed value in MVP)
- **Approval:** required if worktree dirty **or** if policy marks sync as gated; otherwise allowed under existing Job `APPROVED` for `NORMAL_JOB_OPERATION` when `job_id` bound. MVP recommendation: require Job Telegram authorization when `job_id` present; deny anonymous sync of dirty trees.
- **Preconditions:** clean worktree for ff-only merge; `expected_base_sha` optional bind
- **Result:** `before_sha`, `after_sha`, `fetched`, `fast_forwarded`
- **Idempotent:** yes if already at tip
- **Failures:** `DIRTY_WORKTREE`, `NON_FF`, `FETCH_FAILED`, `DENIED_APPROVAL`

### `RUN_VALIDATION` (v1)

- **Params:** `suite` enum only, e.g. `approval_gate_local`, `control_plane_host_local`, `control_plane_headless_local`, `finalizer_local`, `ready_runner_local`
- **Approval:** Job Telegram authorization when suite is job-scoped; LocalValidation suites that never mutate may run under Job approval
- **Preconditions:** suite maps to a **fixed script path + fixed argv** inside repo `scripts/` (table maintained in Executor policy, not in request)
- **Result:** `suite`, `exit_code`, `summary_lines[]` (capped, redacted), `passed` bool
- **Idempotent:** re-run allowed; each `request_id` distinct unless replay
- **Failures:** `UNKNOWN_SUITE`, `SUITE_FAILED`, `TIMEOUT`, `DENIED_APPROVAL`

### `FINALIZE_JOB` (v1)

- **Params:** `report_rel` (exact repo-relative path under `docs/reports/`), `mode: dry_run|apply`
- **Approval:** existing `Test-JobTelegramAuthorization` for `job_id` (same as Ready Finalizer Runner). READY text alone never authorizes Apply.
- **Preconditions:** READY_FOR_FINALIZE parse OK; allow_paths policy; secret scan; expected_base_sha
- **Behavior:** invoke repository-owned `Invoke-ReadyFinalizerRunner.ps1` / Finalizer only (fixed path). Typed Executor does **not** reimplement Git.
- **Result:** `runner_result`, `finalizer_result`, `commit_sha` (if any), `verify_ok`
- **Idempotent:** `ALREADY_FINALIZED` preserved
- **Failures:** mirror Runner/Finalizer machine reasons

### `VERIFY_REMOTE` (v1)

- **Params:** optional `expect_sha` (40-hex)
- **Approval:** no (read-only after fetch of refs)
- **Result:** `local_head`, `origin_main`, `match`, `expect_ok`
- **Failures:** `FETCH_FAILED`, `MISMATCH`

### `READ_JOB_STATE` (v1)

- **Params:** `sections[]` enum: `approval`, `runner`, `finalizer`, `host_health`
- **Approval:** no for redacted summaries; never returns tokens/chat ids/bot secrets
- **Result:** status enums, timestamps, pids, shas, booleans only
- **Failures:** `SECTION_UNKNOWN`, `STATE_UNREADABLE`

## Mapping from existing components

| Concern today | Owner today | Typed Executor role |
|---------------|-------------|---------------------|
| Telegram approval receive | Control Plane host | unchanged; Executor **consumes** trust state |
| READY → commit/push | Finalizer + Runner | `FINALIZE_JOB` invokes them |
| Gamma allowlist exec | `Invoke-GammaJob.ps1` | **out of MVP** (separate allowlist; keep) |
| Cursor shell for git status/validate | Cursor native Run | replace with typed ops |
| Elevated ops | `elevated-op-approval.md` | not folded into MVP typed set |

## Executor identity

MVP: single local identity `typed-executor-local-v1` running as the interactive user (same security principal as Control Plane host: Common / LIMITED). No service account elevation.

## Audit / observability

- Local JSONL or JSON state under `.pipeline-local/typed-executor/` (gitignored)
- Telegram notify: reuse actionable notifications for `DENIED` / `FAILED` needing human; do not spam SUCCEEDED
- Logs must apply existing secret redaction patterns

## Implementation boundary (next Job — not this Job)

This document is architecture only. Implementation must not begin until a dedicated implementation Job is approved after `ARCH_STATUS: READY_FOR_REVIEW`.

---

## Implementation notes (MVP)

| Item | Location |
|------|----------|
| Entry point | `scripts/Invoke-TypedExecutor.ps1` (`-RequestPath` / `-RequestJson` / `-LocalValidation`) |
| Core | `scripts/TypedExecutorCommon.ps1` |
| LocalValidation | `scripts/Invoke-TypedExecutorValidation.ps1` |
| Audit / idempotency | `.pipeline-local/typed-executor/` (gitignored) |
| Enabled suites | `approval_gate_local`, `finalizer_local`, `ready_runner_local`, `control_plane_host_local` |
| `SYNC_REPOSITORY` auth | Canonical: `job_id` + `Test-JobTelegramAuthorization` required; dirty → `DIRTY_WORKTREE` (no stash) |
| `FINALIZE_JOB` | Revalidates Telegram auth + READY parse, then invokes fixed `Invoke-ReadyFinalizerRunner.ps1` only |
| Control Plane bridge | `TypedExecutorBridgeCommon.ps1` + host cycle; spool `requests/{pending,processing,done,rejected}` + `results/`; enqueue helper `Enqueue-TypedExecutorRequest.ps1` |
| Bridge LocalValidation | `scripts/Invoke-TypedExecutorBridgeValidation.ps1` |
