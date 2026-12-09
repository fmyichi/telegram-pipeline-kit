# Telegram development entry (pilot)

**Related:** [`telegram-approval-gate.md`](telegram-approval-gate.md), [`job-intake.md`](job-intake.md), [`agent-adapter.md`](agent-adapter.md), [`job-approval-continuation.md`](job-approval-continuation.md)

## Goal

Authenticated Telegram `/dev` text → durable request → explicit Start → fixed-scope Cursor task → verify → **formal** `Send-TelegramJobApprovalRequest` (`a:`/`r:`) → Ready Runner / Finalizer → COMPLETED only after verified formal success.

## Modes

| Mode | `allowed_updates` | Behavior |
| --- | --- | --- |
| Legacy (default) | `callback_query` only | Unchanged approval receiver |
| Dev entry (`-EnableDevEntry` / `TELEGRAM_DEV_ENTRY_ENABLED=1`) | `callback_query` + `message` | Same Host-owned poller routes `/dev`, `/status`, `d:s:`/`d:c:` and `a:`/`r:` |
| Selected-Job | callback only | **Incompatible** with EnableDevEntry (fail-closed) |

Never run a second `getUpdates` poller for the same bot token.

## Commands

- `/dev <natural language>` — accept request (data only); reply with Start/Cancel buttons
- `/status <request_id>` — show durable status
- Callbacks: `d:s:<16hex>` start, `d:c:<16hex>` cancel
- Publish approval remains `a:` / `r:` only (body text “approved” is ignored)

## Auth

Reuse `Test-TelegramIdentity`: `TELEGRAM_CHAT_ID` **and** `TELEGRAM_ALLOWED_USER_ID` are **required** when Dev entry is enabled.
If allowed user is unset/empty, Host receiver fails closed (`DEV_ENTRY_ALLOWED_USER_REQUIRED`) and message/callback parse returns `ALLOWED_USER_UNSET`.

## Scope

Fixed allow root: a fixed work folder for development-entry requests, `<request_id>.md` files only.
Job id: `JOB-TELEGRAM-DEV-ENTRY-*`.
Adapter: `cursor_cli_v1` reserved binding (no `--force` on Telegram Cursor argv).
User text never becomes `allow_paths` / `preferred_adapter` / execute flags.

## Real path

| Step | Mechanism |
| --- | --- |
| Accept / start | `/dev` + `d:s:` → queue `cursor_cli_v1` |
| Observe + verify | Host `PHASE=TELEGRAM_DEV_ENTRY_OBSERVE` |
| Issue `a:`/`r:` | After verify: rewrite Job inbox with allow_path + `result_sha256` bind, then `Send-TelegramJobApprovalRequest` |
| Approve | Existing receiver `Process-ApprovalDecision` (live inbox SHA) + Dev Entry bridge re-checks allow-file `result_sha256` |
| Formal publish | Host `PHASE=TELEGRAM_DEV_ENTRY_FORMAL_PUBLISH` → Runner gate (+ terminal→IDLE) → Ensure READY → observe-or-`Invoke-JobPostApprovalReadyRunner` / Finalizer |
| COMPLETED | Only when Finalizer Job + READY fingerprint + `verify_ok` + commit match. Bare `ALREADY_FINALIZED` is not success. Local JSON is never success |

## Failure / resume

- Approval issue failure → `APPROVAL_ISSUE_FAILED`; Host observe re-issues Send without re-running Agent
- Result bytes change after approve → `PUBLISH_BLOCKED` (not COMPLETED)
- Non-terminal other Runner Job → gate stop (no state wipe); terminal other Job → IDLE then continue
- Runner/Finalizer fail or unknown → `PUBLISH_FAILED` / resume `PUBLISH_RUNNING` (not COMPLETED)
- Already-published (matched Finalizer) → COMPLETED without re-Apply
- COMPLETED + notify fail → Host formal cycle notify-only recovery (no Agent/Apply)
- Re-entry after COMPLETED+notify OK is idempotent (no second Apply)

## Non-claims

No live Bot required for isolated validation (Send `-DryRun` + ReadyRunner Apply-boundary invoker only). No UE/MCP. No second shell entry from Telegram.
