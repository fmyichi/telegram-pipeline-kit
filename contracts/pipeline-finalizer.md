# Pipeline Finalizer

**Status:** Apply PoC + Ready Finalizer Runner PoC + Control Plane OneShot PoC — Finalizer remains sole Git mutator; Runner gates on Telegram Job approval received by Cursor-independent Control Plane  
**Related:** [`job-inbox-minimal.md`](job-inbox-minimal.md), [`telegram-approval-gate.md`](telegram-approval-gate.md), [`elevated-op-approval.md`](elevated-op-approval.md), [`blocked-recovery.md`](blocked-recovery.md)

## Purpose

Move ordinary end-of-Job Git finalization (`add` / `commit` / `push`) out of Cursor Agent shell so IDE **Run** is not required for that step.

Cursor still performs edits/tests/Report and writes `READY_FOR_FINALIZE`, then **stops**. The Ready Finalizer Runner may invoke Finalizer only after Telegram Job authorization proof. Finalizer performs narrow Git finalization.

## Scripts

| Script | Role |
|--------|------|
| `Invoke-PipelineFinalizer.ps1 -ReportPath <path> -DryRun` | Parse READY + validate plan; **no mutation** |
| `Invoke-PipelineFinalizer.ps1 -ReportPath <path> -Apply` | Same checks + stage→commit→push→verify→notify |
| `Invoke-ReadyFinalizerRunner.ps1` | Authorization proof → Finalizer DryRun → Apply (no Git of its own) |
| `Invoke-PipelineFinalizerValidation.ps1` | Isolated fixture LocalValidation matrix |
| `Invoke-ReadyFinalizerRunnerValidation.ps1` | Runner LocalValidation matrix |
| `PipelineFinalizerCommon.ps1` / `ReadyFinalizerRunnerCommon.ps1` | Shared helpers (dot-source) |

Modes are **mutually exclusive**. Calling without `-DryRun` or `-Apply` fails closed (`MODE_REQUIRED`).

## READY_FOR_FINALIZE schema (`schema_version: 1`)

Primary source of truth: fenced YAML in the Job Report under `docs/reports/`.

``` yaml
schema_version: 1
status: READY_FOR_FINALIZE
job_id: JOB-...
repo: example/kit-repo
workspace_root: "C:/absolute/workspace"
expected_branch: main
commit_message: "Finalize JOB-...."
expected_base_sha: <optional 40-hex; if set must equal pre-finalization HEAD>
allow_paths:
  - docs/reports/example.md
  - scripts/example.ps1
```

### Required fields

- `status` = `READY_FOR_FINALIZE`
- `job_id`
- `repo` = `example/kit-repo`
- `workspace_root` (absolute; must match Finalizer workspace)
- `expected_branch`
- `allow_paths` (non-empty list of **exact** repo-relative file paths)

### Optional

- `schema_version` (default 1; other values rejected)
- `commit_message` (default `Finalize <job_id>.`)
- `expected_base_sha` (if present, must equal validated pre-finalization base)

### Parser fail-closed

Missing/duplicate READY blocks, malformed YAML subset, empty `allow_paths`, absolute/`..` paths, `.git/` / `.pipeline-local/` allow paths, repo/workspace/job mismatch.

No eval/expression parsing. Restricted YAML: scalars + one-level string lists only.

## Path rules (PoC)

- Repo-relative, `/`-normalized, exact files only (trailing `/` directory allowlists unsupported).
- Reject: absolute paths, `..`, `.git/**`, `.pipeline-local/**`.

## DryRun behavior

Read-only Git: status/diff/rev-parse/branch/upstream tip (`origin/main` local ref; **no fetch** in DryRun).

Never: add/stage/commit/push/reset/checkout/rebase/merge/force/global config mutation.

Results: `DRY_RUN_READY` or `BLOCKED_NEEDS_ALPHA`. Always `MUTATIONS_EXECUTED=NONE`.

## Apply behavior

Explicit `-Apply` only. Possession of a valid READY block is necessary but not sufficient; invocation must be intentional (this PoC: local Pipeline/user). Not wired to Cursor hook, Telegram free text, Auto Runner, or Task Scheduler.

### Preflight (under exclusive lock, before staging)

1. repo identity exactly `example/kit-repo` (from configured `remote.origin.url`)
2. normalized `workspace_root`
3. expected Job ID
4. branch exactly per READY (currently `main`); reject detached HEAD
5. READY schema/version + exact `allow_paths`
6. working-tree classification; reject unrelated modified/untracked/staged
7. secret scan of candidates
8. cleanup expectations
9. `git fetch origin main` (credentials never printed)
10. remote/base relation policy below
11. `expected_base_sha` binding when present

### Remote / base policy

| Relation | Action |
|----------|--------|
| `origin/main == HEAD` | proceed if other checks pass |
| remote ahead | `BLOCKED_NEEDS_ALPHA` / `REMOTE_ADVANCED` (no merge/rebase) |
| local ahead | block unless proven same Finalizer attempt (push-retry) |
| diverged / unknown | block |

### Staging / commit / push

- Stage **exact** `allow_paths` only (`git add -- <path>`). Never `git add .` / `-A` / wildcards.
- After staging, index must contain only allowed paths; intended candidates accounted for.
- Commit with READY `commit_message` (no amend, no `--no-verify`, no signing config changes).
- Push only normal `git push origin main` (no force / force-with-lease / tags / other branches / remote URL mutation).
- After push: require `origin/main == created_commit_sha` before `FINALIZED`.

### Idempotency state

Gitignored JSON under `.pipeline-local/pipeline-finalizer-state.json` (atomic write), bound to job_id, READY fingerprint, candidate fingerprint (`allow_paths` contents), base SHA, commit message, created commit SHA, push/verify/notify flags.

Recovery:

- commit ok / push fail → second `-Apply` may retry same push only
- push ok / process died → recover `FINALIZED` / `ALREADY_FINALIZED` without new commit
- already `FINALIZED` → `ALREADY_FINALIZED` (no new commit/push)

### Telegram

After remote verify: completion notification via existing helper. Notify failure does **not** roll back Git; persist `FINALIZED` first; notify may retry without Git mutation. Never print Bot Token/chat/user IDs.

## Results

- `DRY_RUN_READY`
- `FINALIZED`
- `ALREADY_FINALIZED`
- `BLOCKED_NEEDS_ALPHA`
- `APPLY_FAILED_SAFE`

Safe reason codes include: `REMOTE_ADVANCED`, `DIVERGED`, `UNRELATED_WORKTREE_CHANGE`, `UNRELATED_STAGED_FILE`, `SECRET_SCAN_FAILED`, `BASE_SHA_MISMATCH`, `PUSH_REJECTED_REMOTE_MOVED`, `REMOTE_VERIFY_FAILED`, `LOCK_BUSY`, `LOCAL_AHEAD_UNRELATED`, `MODE_REQUIRED`.

## Lock

Exclusive lock: `.pipeline-local/pipeline-finalizer.lock` (gitignored). Acquired for DryRun and Apply; released on exit. Must not leave stale locks after tests.

## Non-goals

- Generic command executor
- Force push / history rewrite
- Cursor permission broadening / Run Everything / hook `allow`
- Task Scheduler registration (separate α decision)
- Auto Runner / Telegram free-text Apply wiring
- Touching other repositories

## Local private READY through explicit ReportPath

The self-contained publishable Job report remains under docs/reports/.
A READY document is operational input and need not be included in the publication candidates.
When its matching absolute workspace_root would disclose private machine information, a local-only READY may reside in an existing ignored recovery tree and be supplied through the existing explicit -ReportPath interface.
Use a repo-contained ordinary file with no reparse traversal. Verify Git ignores the READY and that it is not tracked, staged or present in allow_paths.
The public report records only a repo-relative reference and a safe summary. Do not publish the private READY, absolute workspace value or raw Finalizer output.

This placement does not change schema or authority: the actual absolute workspace must still match; repo/branch/base/Job bindings and exact allow_paths remain mandatory.
Use Invoke-ReadyFinalizerRunner.ps1 -ReportPath for authorized finalization; a fresh valid Telegram approval for the live canonical Job is still required.
Private READY presence, a successful Finalizer DryRun or an alpha placement instruction is never execution approval.
Keep DiscoverReports unchanged: automatic discovery remains limited to its documented docs/reports scan and does not discover private recovery files.
Do not run Apply directly to avoid Runner authorization.
Finalizer alone stages/commits/pushes exact allow_paths. A private READY omitted from allow_paths must remain excluded from staging, candidates and published history.
Retain a private READY only while needed for the pending attempt/recovery; after verified finalization and preserved necessary evidence, remove it through an explicitly authorized cleanup. Never auto-delete it on a failed/ambiguous attempt.
