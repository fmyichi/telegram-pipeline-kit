# Agent Adapter contract (v1)

**Status:** Authoritative v1 (`JOB-AGENT-ADAPTER-CONTRACT-001`) — **vendor-neutral core**; vendor runtimes not implemented  
**Related:** [`typed-executor.md`](typed-executor.md), [`telegram-approval-gate.md`](telegram-approval-gate.md), [`pipeline-finalizer.md`](pipeline-finalizer.md), [`blocked-recovery.md`](blocked-recovery.md)

## Purpose

Keep Pipeline **AI-vendor independent**. Cursor, Codex, Dots, and future workers are **replaceable adapters**, not trust roots.

Pipeline core owns Jobs, approvals, typed execution, finalization, and **Agent Adapter Core** (task identity, scope, spool, routing policy, audit). Vendor adapters translate core messages to a specific runtime.

## Layering

``` text
Human (ChatGPT plan / Telegram approve)
        |
   Pipeline Core
   - Job inbox / SHA binding
   - Control Plane (approval host)
   - Typed Executor + bridge
   - Finalizer / Ready Runner
   - Agent Adapter Core (this contract + spool)
        |
   Agent Adapter Contract  <== vendor-neutral
        |
   Vendor Adapter (Cursor | Codex | Dots | …)  <== later Jobs
        |
   Vendor Runtime (CLI / ACP / API / …)
```

### What must NOT appear in Pipeline Core schemas/policy

- Vendor executable names, CLI flags, model names
- ACP/cloud-agent transport details, API keys, auth cookies
- Cursor `Run` / Auto-review / Always Run / chat or composer IDs
- UI automation, keystroke/mouse injection
- Generic `RUN_COMMAND` / arbitrary shell / caller-supplied cwd/env/executable

Proven: `PIPELINE_APPROVED_CURSOR_STILL_BLOCKED`.

---

## Core operations (v1)

| Operation | Purpose |
|-----------|---------|
| `DISCOVER_CAPABILITIES` | Ask core which adapters are configured and what capability classes they advertise |
| `START_TASK` | Create/claim a bounded agent task from a canonical Job |
| `GET_TASK_STATUS` | Read non-secret task state |
| `GET_TASK_RESULT` | Read bounded terminal result (or empty if not terminal) |
| `CANCEL_TASK` | Cooperative cancel of a non-terminal attempt |

There is **no** arbitrary prompt executor and **no** shell endpoint in core.

---

## Task request binding (`START_TASK`)

Required fields:

| Field | Rule |
|-------|------|
| `schema_version` | `1` |
| `operation` | `START_TASK` |
| `operation_version` | `1` |
| `request_id` | Stable id; idempotency key with fingerprint |
| `job_id` | Canonical inbox Job id |
| `attempt_id` | Unique per attempt |
| `repo` | Must equal Pipeline expected identity (`example/kit-repo`) |
| `workspace_ref` | Pipeline-owned binding token / absolute path that must resolve to the fixed workspace (not caller arbitrary cwd) |
| `job_source_rel` | Canonical `jobs/inbox/<job_id>.md` |
| `job_sha256` | Live inbox SHA; must match disk at claim/start |
| `capability_class` | From vocabulary below |
| `edit_scope` | `allow_paths[]` and/or `policy_ref` (Pipeline-owned) |
| `timeout_sec` | Positive int; core hard cap applies |
| `correlation_id` | Audit correlation |

Optional: `preferred_adapter_id` (must be in allowlist or ignored per routing policy).

### Forbidden fields (recursive, any nesting)

Reject if present (same spirit as Typed Executor):  
`command`, `shell`, `powershell`, `bash`, `cmd`, `script`, `iex`, `invoke_expression`, `argv`, `executable`, `cwd_override`, `script_path`, `executable_path`, `bot_token`, `api_token`, `password`, `secret`, `telegram_bot_token`, vendor auth blobs, `commit`, `push`, `force_push`, `finalize_apply` (as agent-granted authority).

### Fingerprint / idempotency

Canonical JSON of material fields (sorted keys) → SHA256.  
Same `request_id` + same fingerprint → replay prior terminal/non-conflicting outcome (`ALREADY_DONE`).  
Same `request_id` + different fingerprint → `IDEMPOTENCY_CONFLICT`.

---

## Task state machine

``` text
PENDING
  --atomic claim--> CLAIMED
CLAIMED
  --adapter accepted--> RUNNING
  --claim abandoned / stale--> PENDING | REJECTED (policy)
RUNNING
  --adapter success--> SUCCEEDED
  --adapter fail--> FAILED
  --policy block--> BLOCKED
  --cancel--> CANCELLED
  --deadline--> TIMED_OUT
```

Terminal: `SUCCEEDED | FAILED | BLOCKED | CANCELLED | TIMED_OUT` (immutable; stale non-terminal writes rejected).

Rules:

- Atomic claim (rename/move) so two pollers cannot own the same task.
- Default: **one active non-terminal attempt per `job_id`**; additional `START_TASK` while active → reject unless policy explicitly allows.
- Stale `CLAIMED`/`RUNNING` beyond threshold → fail-closed recover to `rejected/` with reason (re-enqueue new attempt_id to retry).
- Cancel only affects non-terminal attempts; terminal cancel → no-op / already terminal.

Spool (gitignored): `.pipeline-local/agent-adapter/tasks/{pending,processing,done,rejected}/` + `results/` + `audit.jsonl` + `idempotency.json`.

---

## Capability vocabulary (versioned, vendor-neutral)

`capability_class` / advertised bits use only these names:

| Capability | Meaning |
|------------|---------|
| `repo_read` | Read repository within workspace |
| `bounded_edit` | Edit files within `edit_scope` |
| `structured_result` | Emit contract result schema |
| `noninteractive_exec` | Can run without interactive desktop UI |
| `declares_shell_need` | May declare shell requirement (core may still deny) |
| `typed_op_handoff` | May request Typed Executor ops |
| `continuation_resume` | Adapter-local resume (not Pipeline trust) |

Unknown capability → reject. Product names (Cursor/Codex/…) must not appear as capability tokens.

---

## Result model

``` yaml
schema_version: 1
request_id: "..."
attempt_id: "..."
job_id: "..."
status: SUCCEEDED|FAILED|BLOCKED|CANCELLED|TIMED_OUT
outcome:
  kind: completed_edit|noop|blocked_human_prerequisite|blocked_needs_typed_op|failed|timed_out|cancelled
summary: "human-safe short text"
changed_paths: []          # repo-relative; must ⊆ edit_scope
evidence_refs: []          # optional paths under docs/ or .pipeline-local refs
typed_operation_requests: []  # Typed Executor envelopes or refs (shape-validated)
diagnostics: {}            # bounded, redacted
selected_adapter_id: "..." # configured id, not executable path
```

Result **never** grants commit/push/finalize authority.

Changed paths outside `edit_scope` → reject result (`SCOPE_VIOLATION`).

---

## Typed Executor handoff

Agent/core may attach `typed_operation_requests[]` whose `operation` is limited to Typed Executor v1 vocabulary:

`REPO_STATUS`, `READ_JOB_STATE`, `RUN_VALIDATION`, `VERIFY_REMOTE`, `FINALIZE_JOB`, `SYNC_REPOSITORY`

Core validates shape and enqueues to the existing Typed Executor bridge spool. Adapters do not execute those ops themselves.

---

## Trust / authority table

| Action | Agent Adapter / worker | Pipeline Core |
|--------|------------------------|---------------|
| Read canonical Job | MAY | owns truth |
| Bounded edit in scope | MAY | validates scope on result |
| Structured status/result | MAY | audits |
| Request typed ops | MAY request | executes / denies |
| Commit / push / history rewrite | MUST NOT | Finalizer only |
| Telegram approval state mutate | MUST NOT | Control Plane only |
| Task Scheduler / host privilege | MUST NOT | human-approved scripts only |
| Expand trust policy / allowlists | MUST NOT | code/review only |
| Inject executable/cwd/env/auth via core contract | MUST NOT | forbidden fields |

---

## Vendor adapter interface (thin)

Vendor adapters (future) must implement a Pipeline-owned bridge that:

1. Accepts core `START_TASK` context (no vendor fields in core).
2. Reports `CAPABILITIES` using vocabulary above.
3. Returns **normalized** outcomes (`SUCCEEDED`/`FAILED`/… + `outcome.kind`) — core never scrapes vendor prose for success.
4. Owns runtime discovery, auth-state reporting (`auth_ok` boolean only), and transport translation.

Configured `adapter_id` examples (opaque ids, not paths): `cursor_cli_v1`, `codex_cli_v1`, `dots_v1`, `fixture_v1`.

---

## Selection / routing policy (v1)

Configured ordered allowlist + optional preference:

1. If `preferred_adapter_id` in allowlist and available → select it.  
2. Else walk allowlist.  
3. Unavailable → next only if policy `fallback_on_unavailable=true`.  
4. Auth required / privacy or cost boundary change → **`BLOCKED`**; never silent switch.  
5. Capability mismatch → reject or next per `fallback_on_capability_mismatch`.  
6. Audit `selected_adapter_id` + reason code.

No autonomous optimizer.

---

## Implementation notes

| Item | Location |
|------|----------|
| Contract | this file |
| Core/spool helpers | `scripts/AgentAdapterCommon.ps1` |
| Entry (core ops only) | `scripts/Invoke-AgentAdapterCore.ps1` |
| LocalValidation (core) | `scripts/Invoke-AgentAdapterValidation.ps1` |
| Fixture adapter | in-process `fixture_v1` (no vendor runtime) |
| Cursor vendor adapter | `scripts/agent-adapters/cursor/` (`cursor_cli_v1`, CLI print transport) |
| Host Agent Task bridge | `scripts/AgentTaskBridgeCommon.ps1` + `Enqueue-AgentTaskRequest.ps1` |

Core schemas must not embed Cursor executable names, CLI flags, ACP methods, or auth secrets. Vendor discovery/invocation stays under `scripts/agent-adapters/`.

---

## Remaining work

1. ~~Cursor Agent CLI install + auth + live non-UI smoke~~ (`JOB-CURSOR-AGENT-ADAPTER-MVP-001`).
2. Host Agent Task bridge implemented under `.pipeline-local/agent-tasks/` → Core only; **live Host restart requires explicit approval**.
3. Full Mobile-first E2E: Job → adapter → EDIT → Typed Executor → Telegram → Finalize/Verify.

Host must invoke `scripts/Invoke-AgentAdapterCore.ps1` only (never Cursor CLI). Fairness: nonblocking Core child + poll each Host cycle.
