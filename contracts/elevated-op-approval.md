# Elevated-Op Approval (PoC)

**Status:** PoC  
**Related:** [`telegram-approval-gate.md`](telegram-approval-gate.md), [`blocked-recovery.md`](blocked-recovery.md)

## Core invariant

**Job Approval と Elevated-Op Approval は別レイヤ。**

Job が Telegram 承認済みでも、elevated-op は自動許可されない。  
Telegram 自由文を shell/code として実行しない。

## PoC schema

Sole schema in this PoC:

- `ECHO_FIXTURE` — Pipeline-owned constant result `CURSOR_TELEGRAM_ELEVATED_OP_POC_OK`

No generic command executor. No `git push` in this PoC.

## State

Local gitignored trust store:

`.pipeline-local/elevated-op-approvals.json`

Machine:

`PENDING -> APPROVED -> CONSUMED`  
or `PENDING -> REJECTED` / `PENDING -> EXPIRED`

## Scripts

| Script | Role |
|--------|------|
| `Send-TelegramElevatedOpApprovalRequest.ps1` | Create PENDING + Inline Keyboard (`ea:` / `er:`) |
| `Receive-TelegramElevatedOpApprovals.ps1` | getUpdates callbacks (distinct from Job Gate `a:` / `r:`) |
| `Invoke-ElevatedOp.ps1` | One-shot consume + ECHO_FIXTURE only |
| `Invoke-ElevatedOpValidation.ps1` | LocalValidation (+ optional `-LiveTelegram`) |
| `ElevatedOpCommon.ps1` | Shared helpers (dot-source) |

## Identity / binding

Reuse User env: `TELEGRAM_BOT_TOKEN`, `TELEGRAM_CHAT_ID`, optional `TELEGRAM_ALLOWED_USER_ID`.

Each request binds: request_id, job_id, machine, repo, workspace/cwd, op_schema, fingerprint, nonce, expiry.

## Telegram UX finalize

After APPROVED / REJECTED / EXPIRED / CONSUMED (and on replay of terminal states), edit the original message and clear `inline_keyboard` so buttons are not left looking actionable. Store `message_id` + `telegram_chat_id` on send (and refresh from callback when present). Uses the same Bot Token; no second bot.

## Non-goals

- Cursor hook `permission:allow`
- Cursor permissions.json / Run Everything
- UI automation
- Arbitrary shell from Telegram
- `PUSH_PIPELINE_MAIN` (future)
