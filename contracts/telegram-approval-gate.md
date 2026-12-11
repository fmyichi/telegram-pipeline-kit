# Telegram Approval Gate (PoC)

**Status:** PoC  
**Related:** [`job-inbox-minimal.md`](job-inbox-minimal.md), [`gamma-execution-allowlist.md`](gamma-execution-allowlist.md)

## Core invariant

**GitHub に Job が存在するだけでは実行許可にならない。**

Job Markdown 内の `approved` / `execute_immediately` / `user_approved` 等は **無視**する。  
Approval は Job content とは別の local trust object である。

## Execution eligibility

``` text
Human Approval (Telegram, hash-bound, one-time)
      +
Executor Allowlist (gamma_execution_test, …)
      =
Execution Eligible
```

どちらか一方では実行しない。

Approval の意味は「何でもしてよい」ではない。  
**Job scope 内の `NORMAL_JOB_OPERATION`**（[`blocked-recovery.md`](blocked-recovery.md)）を許可する。  
`ELEVATED_OR_OUT_OF_SCOPE` は元 Approval だけでは許可せず、安全停止 → Follow-up Job へ。

## Finalize eligibility (Ready Finalizer Runner)

`READY_FOR_FINALIZE` / Report 存在だけでは Finalizer Apply を起動しない。

Trusted proof: `.pipeline-local/approval-gate-state.json` via `Test-JobTelegramAuthorization`:

- `jobs[job_id]` exists
- `decision == approve` and `used == true`
- `status` in `{ APPROVED, COMPLETED }`
- live `jobs/inbox/<job_id>.md` SHA-256 equals bound `job_sha256`

Second Telegram confirmation for ordinary finalization is **not** required once the Job itself was authorized.

## Job hash binding

Approval は `job_id` だけでなく、承認時点の Job ファイル内容 SHA-256 に結び付く。

Bind / verify の共通ソースは **working-tree** `jobs/inbox/<job_id>.md`
（`Get-LiveJobInboxSha256`）。`git show origin/main:...` は使わない
（CRLF/autocrlf や remote tip とのズレで false HASH_MISMATCH になる）。

Live SHA が取れない場合は fail-closed（`LIVE_JOB_HASH_MISSING`）。空 SHA で hash 検査をスキップしない。

Approval 後（または pending 中）に Job が 1 byte でも変われば実行禁止:

- `JOB_CHANGED_AFTER_APPROVAL`
- `APPROVAL_INVALID`

## Telegram UX

- Inline Keyboard: Job 固有 callback（opaque token、64-byte 制限遵守）
- 自由文の「実行して」を全 Job 共通 command としては扱わない
- 指示内容の二重確認をユーザーに要求しない（実行許可のみ）

## Identity

- `TELEGRAM_CHAT_ID` 一致必須
- 任意で `TELEGRAM_ALLOWED_USER_ID`（グループ chat 向け推奨）
- Token / Chat ID / User ID の値を Repo / Report / log に書かない

## Inbound

- Sub PC outbound `getUpdates`（long poll 可）
- Webhook / inbound port 公開はしない
- **Cursor Agent must not own the approval receiver.** Use independent Control Plane OneShot (external terminal / `.cmd` launcher). Cursor Run/API gate must not be in the approval path.

### Selected-Job receive scope (optional, deny-only)

`Receive-TelegramApprovals.ps1` may take both `-SingleJobId` and `-ExpectedLiveContentHash` together.
When both are set (selected mode):

- OneShot only; combination with Watch is rejected before effects
- `CurrentJobSha256` override and `InjectCallbackJson` are rejected
- Canonical live inbox SHA must match the expected hash before approval processing; the expected value is never used as a substitute for the measured live hash
- The entire getUpdates batch is validated (update_id order/range, callback shape, token→trusted Job binding) **before** any approval-state mutation, offset advance, `answerCallbackQuery`, or message edit
- Any other Job's callback, an unknown/invalid token, or a malformed callback in the batch blocks the **whole** batch: no state/token updates, no offset advance, no Telegram side effects, no ack that would drop unprocessed updates
- An update that is not a callback at all (for example an ordinary message such as `/start`) does not block the batch: it is classified as skipped only after it passes the update_id checks, it receives no `answerCallbackQuery`, and on batch success the saved offset advances past it. Skipping applies only to non-callback updates; the callback protections above are unchanged, and availability must not weaken them
- After scope passes, existing `Process-ApprovalDecision` identity / token / one-time / expiry / live-hash checks still apply unchanged

Omitting both scope parameters leaves legacy receive behavior unchanged.

## Telegram UX (callback accepted)

- Clear/disable inline keyboard after terminal APPROVED / REJECTED
- Show `承認済み` or `拒否済み` on the original message when edit succeeds
- UI/edit failure must **not** revert trusted approval state
- Replay / unexpected chat/user / expired / hash mismatch → fail closed

## State (local, `.pipeline-local/`)

`DISCOVERED` → `PENDING_APPROVAL` → `APPROVED` → `EXECUTING` → `COMPLETED`  
または `REJECTED` / `FAILED` / `APPROVAL_INVALID` / `JOB_CHANGED_AFTER_APPROVAL`

Scripts:

- `scripts/Send-TelegramJobApprovalRequest.ps1`
- `scripts/Receive-TelegramApprovals.ps1`
- `scripts/Invoke-PipelineControlPlane.ps1`（`-Mode OneShotApproval` — Cursor-independent wrapper）
- `scripts/Start-PipelineControlPlaneOneShot.cmd`（manual OneShot launcher）
- `scripts/Start-PipelineControlPlaneHost.ps1` / `.cmd`（Watch host for Task Scheduler — receive only; `-Headless` for no-console launch）
- `scripts/Register-PipelineControlPlaneTask.ps1`（OS registration/update; `-LauncherMode Visible|Headless`; default DryRun / cutover `AWAITING_USER_APPROVAL`）
- `scripts/Get-PipelineControlPlaneTaskStatus.ps1`（task definition + host health/PID/`console_mode`）
- `scripts/Invoke-PipelineControlPlaneHeadlessValidation.ps1`（headless LocalValidation; does not mutate live task）
- `scripts/Invoke-SubPcJobRunner.ps1`（gate 付き orchestration）
- `scripts/ApprovalGateCommon.ps1`

Pipeline approval does **not** satisfy Cursor native Run (see `PIPELINE_APPROVED_CURSOR_STILL_BLOCKED`). Hosting the receiver is independent of AI-vendor Run/resume (see `contracts/agent-adapter.md`).
