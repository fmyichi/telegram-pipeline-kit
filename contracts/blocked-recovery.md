# Blocked Recovery & Unattended Execution (PoC Contract)

**Status:** PoC  
**Related:** [`telegram-approval-gate.md`](telegram-approval-gate.md), [`gamma-execution-allowlist.md`](gamma-execution-allowlist.md), [`job-inbox-minimal.md`](job-inbox-minimal.md)

## Purpose

Telegram Approval 後の通常作業は **unattended completion** を目標としつつ、
危険操作・権限不足・対話 UI 等で安全に続行できないときは
勝手に権限拡大せず停止し、α / User が遠隔復旧できること。

``` text
BLOCKED_NEEDS_ALPHA
  -> α reads Report on GitHub
  -> User ↔ α decide
  -> α issues Follow-up Job
  -> Telegram Approval Gate (new)
  -> Resume (prefer not restarting from scratch)
```

## Telegram Approval meaning

Telegram Job Approval は「何でもしてよい」ではない。

**Job scope 内の `NORMAL_JOB_OPERATION` capability** を許可する。

二重承認をユーザーへ要求しない（指示内容の再確認はしない）。

---

## Permission classes

### NORMAL_JOB_OPERATION

Telegram Job Approval に原則含められる候補:

- Job scope 内の Pipeline Repository file edit
- build / validation / LocalValidation / test
- `git status` / `diff` / `log` / `fetch` / ff-only merge
- Job 成果の通常 `commit` / `push`（force なし、対象 branch は運用合意済み）
- Report 生成・更新
- 既存 allowlisted scripts の実行
- Telegram Actionable / Approval scripts（既存契約どおり）

### ELEVATED_OR_OUT_OF_SCOPE

元 Job Approval だけでは原則許可しない。Follow-up + 新 Approval（または明示 User 判断）が必要:

- Job scope 外 filesystem 変更（your registered projects and workspaces）
- credential / secret 作成・表示・永続化
- force push / history rewrite / `git config` 恒久変更
- destructive bulk delete
- OS persistent settings / Cursor security の恒久緩和
- Task Scheduler 本登録・変更（`-Apply`）
- software install / admin elevation / UAC
- 未定義 external executable / unexpected command
- UI automation による confirmation 強制クリック

Agent は elevated が必要になった時点で **安全停止**し、`BLOCKED_NEEDS_ALPHA` Report を残す。

---

## Terminal statuses (execution outcome)

| Status | Meaning |
|--------|---------|
| `COMPLETED` | Job scope 完了 |
| `FAILED` | 再試行しても同じ前提では成功見込みが低い技術失敗 |
| `BLOCKED_NEEDS_ALPHA` | 判断・権限・追加指示があれば続行可能。自動 retry しない |

`BLOCKED_NEEDS_ALPHA` は Runner 上 **terminal** として扱う（短周期 auto-retry 禁止）。

---

## BLOCKED Report contract

Path recommendation:

``` text
docs/reports/<job_id>_blocked-needs-alpha.md
```

Machine-readable YAML front matter（必須）:

``` yaml
---
job_id: JOB-...
status: BLOCKED_NEEDS_ALPHA
blocked_at: 2026-10-02T16:00:00+09:00
blocked_stage: <string>
blocker_type: <string>
parent_job_id: ''
blocked_report_schema: blocked-recovery/v1
---
```

Human / AI 向け本文に最低限:

| Field | Required |
|-------|----------|
| concise_summary | Yes |
| completed_work | Yes |
| pending_work | Yes |
| command_or_operation_requested | Yes（Secret を含めない） |
| why_blocked | Yes |
| workspace_repo_state | Yes |
| changed_files | Yes |
| commit_state | Yes |
| validation_state | Yes |
| changes_safe_to_keep | Yes |
| rollback_required_or_recommended | Yes |
| safe_resume_point | Yes |
| suggested_options | Yes（事実と選択肢。方針決定しない） |
| risks | Yes |
| requested_authority_or_decision | Yes |
| parent_or_followup_metadata | Yes |

スクリーンショットは不要なら取らない。Secret を出さない。

生成ヘルパー: `scripts/New-BlockedNeedsAlphaReport.ps1`

---

## Telegram blocked notification

長い技術情報を Telegram に流さない。

Actionable Type: **`NEEDS_ALPHA`**（既存 Contract）

例:

``` text
🔴 αの判断が必要です

γ / JOB-...
作業を安全に停止しました。
ReportをGitHubへ保存しました。

次のアクション:
ChatGPT α に「状況を確認して」と送ってください。
```

同一 `job_id` + 同一 `blocker_fingerprint` の短周期再通知禁止。  
Local: `.pipeline-local/blocked-notify-state.json`（既定 cooldown 6h）

---

## Follow-up / Resume Job front matter

α のみが Follow-up を発行する。β / γ は権限拡大 Follow-up を自己発行・自己承認しない。

Follow-up も **Telegram Approval Gate 必須**。

追加 front matter（任意だが resume 時推奨）:

``` yaml
parent_job_id: JOB-UE-042
resume_from: validation
resolution_for_blocker: allow_git_push_origin_main_once
blocked_report_path: docs/reports/JOB-UE-042_blocked-needs-alpha.md
expected_parent_sha256: <optional>
expected_workspace_revision: <optional git rev>
supersedes_job_id: ''
resume_attempt: 1
```

Resume 前チェック:

1. parent / blocked report が読める
2. `expected_*` があれば一致（不一致なら再び BLOCKED / 停止）
3. 変更済み状態が安全なら rollback せず継続
4. `resume_attempt` 上限（PoC 既定: 5）を超えたら `FAILED` または BLOCKED（loop 防止）

---

## Recovery state machine

Approval Gate と矛盾しない拡張:

``` text
PENDING_APPROVAL
 -> APPROVED
 -> EXECUTING
 -> COMPLETED
 -> FAILED
 -> BLOCKED_NEEDS_ALPHA
        |
        v
   (α issues Follow-up Job)
        |
        v
   FOLLOWUP_PENDING_APPROVAL
        |
        v
   RESUMING
        |
        +-> COMPLETED
        +-> FAILED
        +-> BLOCKED_NEEDS_ALPHA
```

Local runner state は親 Job を `BLOCKED_NEEDS_ALPHA` のまま terminal とし、
Follow-up は **新しい job_id** で独立管理する。

---

## Interactive stop detection (future Agent Adapter)

現状 Cursor Agent Adapter は未実装。将来 Adapter が満たすべき interface:

1. 正式な non-interactive / unattended interface（Cursor Run Modes / CLI）を優先
2. Job scope に限定した事前 permission policy（`permissions.json` 等）— **全許可は禁止**
3. heartbeat 欠落 / confirmation wait timeout → `BLOCKED_NEEDS_ALPHA`
4. UI automation は最後の候補（基本設計にしない）

観測事実（本 Repo 作業ログ）:

- `git push origin main` は Auto-review によりユーザー承認カードが必要な事例あり
- 「Run」ラベルの UI 文言はログ上断定できない場合がある → Report で confirmed / unknown を分離

---

## Heartbeat / timeout (future)

| Field | Meaning |
|-------|---------|
| `started_at` | 実行開始 |
| `last_progress_at` | 最後の意味ある進捗 |
| `stage` | 現在 stage |
| `lease_seconds` | stage ごとの期待上限（固定短時間のみにしない） |
| `on_timeout` | `BLOCKED_NEEDS_ALPHA`（判断待ちの可能性）または `FAILED` |

長時間の legitimate build / cook は stage 別 lease を長くする。  
無言永久停止を防ぐことが目的。

---

## Scripts

| Script | Role |
|--------|------|
| `scripts/BlockedRecoveryCommon.ps1` | schema / fingerprint / notify cooldown / resume checks |
| `scripts/New-BlockedNeedsAlphaReport.ps1` | BLOCKED Report 生成 |
| `scripts/Send-BlockedNeedsAlphaNotification.ps1` | NEEDS_ALPHA + spam 防止 |
| `scripts/Invoke-BlockedRecoveryValidation.ps1` | LocalValidation |

## Out of scope (this PoC)

- Cursor / OS security 設定の勝手な恒久緩和
- Task Scheduler 本登録
- UE / Houdini 変更
- Agent Adapter 本体実装
- Job body eval / `Invoke-Expression`
