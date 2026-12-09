# Job Intake / Wake-up Contract

**Job:** `JOB-INTAKE-WAKEUP-001`  
**Status:** implementation PoC

## Gap (before this Job)

```text
origin/main:jobs/inbox/*.md
        │
        ✗  (missing Pipeline producer)
        ▼
.pipeline-local/agent-tasks/pending/*.json   ← Host Agent bridge already consumes
```

Existing pieces that do **not** close the gap:

| Component | Stops at |
|-----------|----------|
| `Receive-GitHubJobs.ps1` | Telegram `JOB_RECEIVED` notify |
| `Invoke-SubPcJobRunner.ps1` | gamma_execution_test + approval |
| Manual `Enqueue-AgentTaskRequest.ps1` | Human/Cursor-side enqueue |

## Authority model

| Signal | Role |
|--------|------|
| **Poll** (`Invoke-JobIntakeCycle`) | Authoritative. Sufficient alone if wake-up is lost. |
| **Wake-up hint** | Low-latency, non-authoritative. Never carries executable payload. |

Wake-up may only hint `check_origin` / optional `job_id`. Receiver always fetches/verifies canonical GitHub (or fixture) state before acting. Duplicate/spoofed/stale hints are harmless.

## Eligible Jobs (Pipeline-owned)

Front matter required:

- `job_id` matches `jobs/inbox/<job_id>.md` stem
- `target_agent: gamma`
- `type` ∈ `{ implementation_poc, agent_task_poc, full_e2e_validation }`
- `intake_allow_paths` — **canonical single-line** comma-separated allow_paths tokens (Pipeline-validated; never taken from free-form shell fields)

### `intake_allow_paths` canonical representation (fixed)

**Only** this form is accepted:

```yaml
intake_allow_paths: docs/fixtures/example/a.md, docs/fixtures/example/b.md
```

Rules:

- One front-matter line: `intake_allow_paths: <token>[, <token>...]`
- Tokens separated by **comma only** (no `;`, `|`, YAML lists, JSON arrays)
- YAML block lists (`intake_allow_paths:` then `- path`) → `BAD_INTAKE_ALLOW_PATHS_FORM` (fail-closed)
- Empty / missing when required → `MISSING_INTAKE_ALLOW_PATHS` (fail-closed)
- Paths are never inferred from Job body

`full_e2e_validation` requires `intake_allow_paths` always (fail-closed). Self-proof may supply paths only for the bounded self-proof Job (`implementation_poc`), never for `full_e2e_validation`.

### Candidate scheduling (anti-starvation)

Each cycle may spend at most `JobIntakeMaxJobsPerCycle` **new** processing budget (enqueue / first-time REJECT|SKIP / HASH_CONFLICT). Historical `REJECTED` / `SKIPPED` tip bookkeeping does **not** consume that budget. Candidates with no intake record are ordered ahead of historical terminal records so new eligible Jobs are not starved.

Forbidden anywhere in front matter keys/values used for binding: `command`, `shell`, `argv`, `executable`, `cwd_override`, secrets, finalize authority fields.

Markdown body is **never** executed and never becomes argv/shell.

### Self-proof gate (this Job only)

For live proof of `JOB-INTAKE-WAKEUP-001` without Cursor-side `git push` to `origin/main`, a **local** operator file may exist:

`.pipeline-local/job-intake/self-proof.json` (gitignored)

When `enabled=true` and `bound_content_sha256` matches the canonical Job content SHA, intake may proceed with the gate's `allow_paths` / `preferred_adapter`. This is **not** Telegram/remote authority. New Jobs on GitHub still require Alpha/Finalizer on `origin/main` with proper `intake_allow_paths`.

## State (`.pipeline-local/job-intake/`)

| Path | Purpose |
|------|---------|
| `state.json` | last observed `origin/main` SHA, cycle metadata |
| `jobs/<job_id>.json` | processed identity + content hash, lifecycle, notify flags, agent request/attempt ids |
| `wake-hint.json` | optional non-authoritative hint |

Lifecycle (may reuse Agent/Typed/approval/Finalizer evidence):

`INTAKED → AGENT_RUNNING → AGENT_DONE → VALIDATING → AWAITING_APPROVAL → APPROVED → FINALIZING → VERIFIED → COMPLETED`

Terminal: `FAILED` / `BLOCKED` / `REJECTED`.

## Telegram UX

| Message | Actionable? |
|---------|-------------|
| Lifecycle `STARTED` / `COMPLETED` / `FAILED` / `BLOCKED` | **No** keyboard |
| Existing Job Approval (`Send-TelegramJobApprovalRequest`) | **Yes** — sole Execute/Reject gate |

## Host integration

Control Plane Host cycle order:

`RECEIVE → JOB_INTAKE → TYPED_BRIDGE → AGENT_BRIDGE → lifecycle advance → LIFECYCLE_CONTINUATION → APPROVAL_CONTINUATION → POST_APPROVAL_CONTINUATION → lifecycle advance`

`JobLifecycleContinuation` closes `AGENT_DONE → VALIDATING` by enqueueing exactly one Pipeline-fixed Typed `RUN_VALIDATION` suite (default `approval_gate_local`; Job-specific fixed map may select another closed suite such as `mobile_first_telegram_e2e_011` for `JOB-MOBILE-FIRST-TELEGRAM-E2E-011`), then observes the Typed terminal. Parked `APPROVAL_READY` / waiting Jobs do **not** consume action budget (anti-starvation). Validation success sets `approval_ready`. `JobApprovalContinuation` then issues Telegram ACTION REQUIRED exactly once via the existing approval gate. `JobPostApprovalContinuation` drives Ready Runner/Finalizer after trusted APPROVED (hash-bound); JobIntake observes Finalizer `FINALIZED+verify_ok` for COMPLETED. Cursor adapter and Job Intake do **not** invoke Typed Executor, approval send, or Ready Runner.

### Optional single-Job scope (deny-only)

Host may start with **both** `-SingleJobId` and `-ExpectedLiveContentHash` (64-hex live inbox SHA). When active:

- Intake / lifecycle advance / Typed+Agent claim / continuation cycles process **only** that Job ID.
- Live content hash must match; mismatch rejects without new authority and without fabricating REJECTED/COMPLETED for nonselected work.
- Nonselected AWAITING/APPROVED/pending/processing records and spool files are left untouched (pending not claimed).
- Scope grants **no** approval and no extra operation types. Incomplete pair (only one of the two params) fails closed at Host start.
- A foreign in-flight Agent worker for a different Job is a Host start blocker (not cleared/killed).
- Optional Host switch `-SingleJobApprovalWait` (requires active scope): after the selected Job is `AWAITING_APPROVAL` with Agent/Typed success, approval already notified, and no worker/pending/processing, the same Host may enter an approval-wait phase. That phase does **not** extend or reset the development deadline; it only stops treating that deadline as a Host exit reason. Wait ceiling remains the existing approval `expires_at`. While waiting, Host runs Receive + PostApprovalContinuation (+ lifecycle advance for COMPLETED) only — no Intake enqueue, Agent/Typed, or approval resend. Trusted APPROVED still follows existing PAC → Runner → Finalizer. Rejection, expiry, or hash mismatch stop without publish. Opt-in off preserves prior deadline-stop behavior.

Offline matrix: `scripts/Invoke-SingleJobExecutionScopeValidation.ps1`.

### Opt-in resident GitHub dispatcher (deny-only orchestration)

`Start-GitHubResidentDispatcher.ps1` (Common: `GitHubResidentDispatchCommon.ps1`) is an **opt-in** parent that keeps a trusted fixed workspace available across Jobs without per-Job Host paste/restart.

| Rule | Value |
|------|-------|
| Activation | Records durable tip Job id→content-hash **baseline** (audit only; not forged FAILED/COMPLETED) |
| Queue | Jobs that appear on `origin/main` after baseline (commit-interval aware) are durably queued; eligible types unchanged |
| Job binding | Tip Job content SHA is over **canonical git blob bytes** (no Trim / newline rewrite) and must match SingleJob `Get-LiveJobInboxSha256` |
| Dispatch | Starts existing Control Plane Host with `-SingleJobId` + `-ExpectedLiveContentHash` + `-SingleJobApprovalWait` only |
| Child ownership | PID alone is insufficient: start time + exe + Host script + Job/hash args must match; unknown ownership → BLOCKED (no kill, no next Job) |
| Start intent | Persist STARTING intent before child create; crash before PID save adopts matching child or starts once (no duplicate) |
| Lock / state | Resident lock via atomic `CreateNew`; state/queue/baseline JSON via `*.tmp` + replace |
| Ownership (Bot) | Resident does **not** call Telegram `getUpdates`; the child SingleJob Host remains the sole Bot receiver |
| Terminal | After terminal lifecycle, wait for owned child exit + notify/post-process flags; never Force-kill on terminal detect; then clear selection for the next queued Job |
| Notify wait | First terminal observation timestamp is durable; notify wait is bounded by named `NotifyWaitTimeoutSec` (default 900). On timeout → queue/selection terminal BLOCKED reason `NOTIFY_TIMEOUT_AFTER_TERMINAL` (no child kill, no fabricated notify flags, original lifecycle evidence kept); same id+hash never resurrected |
| Same Job ID | If a Job ID is already known (baseline / queue / selection / intake) and tip hash differs → do **not** enqueue/select/dispatch; durable BLOCKED evidence `JOB_ID_HASH_CHANGED` (known hash immutable). Retry = new Job ID |
| Fail-closed | Ref rewind/divergence, live hash drift, foreign Host lock / unknown active worker, missing workspace trust, ownership unknown → BLOCKED (no force/yolo) |
| Shutdown / resume | Shutdown stops new dispatch; explicit `-ResumeFromShutdown` clears shutdown only (does **not** reset baseline/queue/selection/attempts); may stop **owned** child only; never rewinds approval offset / token state |

Offline isolation: `scripts/Invoke-GitHubResidentDispatchValidation.ps1`. Live Bot/Apply/main publication require a separate authorization.

### Reserved mobile-first docs Jobs (`JOB-MOBILE-FIRST-DOCS-<IDENTIFIER>`)

Explicit Pipeline reservation only (currently `TELEGRAM-SINGLE-JOB`). No per-Job vendor code.

| Rule | Value |
|------|-------|
| Job type / adapter | Existing `full_e2e_validation` + required `intake_preferred_adapter: cursor_cli_v1` (unspecified or other → reject; never fixture fallback) |
| `intake_allow_paths` | Exactly one create-only path: `docs/mobile-first-<identifier-lower>.md` |
| Rejects | Absolute / parent / foreign / multiple paths, reparse chain, overwrite of an existing target |
| Post-edit success | Observed change set must be that single path and non-empty UTF-8 Markdown (observation fail-closed; not an OS write-block) |
| Private READY | Derived only: `mobile-first-docs-<identifier-lower>-ready.md` under an ignored, local-only recovery tree (not a publish candidate) |
| Validation / Telegram / PAC / Finalizer | Existing fixed Pipeline path; document content review is not auto-complete |

No public listener. No Task Scheduler privilege expansion. Intake does not invoke Cursor CLI.
