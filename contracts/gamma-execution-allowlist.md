# Gamma Execution Allowlist (PoC)

**Status:** PoC. Minimal. No command fields. No eval.  
**Extends:** [`job-inbox-minimal.md`](job-inbox-minimal.md) (does not replace inbox format)

## Purpose

Sub PC γ execution adapter が、GitHub inbox Job のうち **許可された固定 type だけ**を実行するための境界。

Job 本文を PowerShell / shell として実行しない。`Invoke-Expression` 禁止。任意 command field を Contract に追加しない。

## Allowlist (PoC)

| target_agent | type | Handler |
|--------------|------|---------|
| `gamma` | `gamma_execution_test` | Fixed safe validations inside `scripts/Invoke-GammaJob.ps1` only |

それ以外の `target_agent` / `type` は **拒否して停止**する。推測実行しない。

## Required front matter (same as inbox)

``` yaml
---
job_id: JOB-GAMMA-TEST-001
created_at: 2026-10-02T13:00:00+09:00
created_by: alpha
target_agent: gamma
type: gamma_execution_test
---
```

## Conceptual Job state (local)

Recorded under `.pipeline-local/` (gitignored). Not committed per transition.

- `RECEIVED`
- `EXECUTING`
- `COMPLETED`
- `FAILED`

Final outcome for α is the GitHub result Report only.

## Result Report

``` text
docs/reports/<job_id>_gamma-execution-result.md
```

Committed/pushed once at the end (success or handled failure). Intermediate states stay local.

## Orchestration (Auto Runner)

Polling / dispatch is handled by `scripts/Invoke-SubPcJobRunner.ps1`.  
Auto Runner **must not** add a second execution path. It only calls this allowlist Executor for eligible Jobs **after** Telegram Approval Gate passes (see `telegram-approval-gate.md`).

## Out of scope

- Auto-chaining from Receiver (Receiver stays notify-only; Runner is separate orchestration)
- Cursor Agent auto-registering Task Scheduler (install scripts exist; `-Apply` needs user/α approval)
- Treating Job front-matter approval flags as execution permission
- UE / Houdini mutation
- Arbitrary shell / script fields in Job Markdown
