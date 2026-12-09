# Telegram delivery reliability 002 — retained blocked evidence

```text
TELEGRAM_DELIVERY_RELIABILITY_STATUS: BLOCKED_AGENT_ADAPTER_CRASH
```

blocker / root cause:
Invoke-AgentAdapterCore → Cursor vendor adapter pre-launch FsStamp used `$item.Length` on allow_paths that resolve to directories (`scripts`, `tests`, `docs`). `Get-Item` returns `System.IO.DirectoryInfo`, which has no `Length` under Set-StrictMode → PropertyNotFoundStrict → WORKER_NONZERO_OR_CRASH / exit 1.

- job_id: JOB-TELEGRAM-DELIVERY-RELIABILITY-002
- request_id: intake-4c00c23f1691
- attempt_id: att-bb9dd102ca2c
- agent_status: FAILED
- agent_reason: WORKER_NONZERO_OR_CRASH
- lifecycle: FAILED
- STARTED notified: true
- ACTION REQUIRED: not reached
- Typed / ApprovalContinuation: not reached

Retained blocked evidence. Do not rescue / re-run / state-rewrite this Job as PASS.
Do not start RELIABILITY-003 from this fixture.
