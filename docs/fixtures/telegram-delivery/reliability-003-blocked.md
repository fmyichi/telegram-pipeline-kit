# Telegram delivery reliability 003 — retained blocked evidence

```text
TELEGRAM_DELIVERY_RELIABILITY_STATUS: BLOCKED_LIFECYCLE_CONTINUATION_PARKED_AGENT_NOT_SUCCEEDED
```

blocker / root cause:
Agent nested result was terminal `FAILED` (`outcome.kind=failed`, directory job-marker vs allow_paths roots) while bridge outer status was `SUCCEEDED` / `exit_code=0`. JobIntake advanced to `AGENT_DONE` using bridge outer success. LifecycleContinuation treated nested non-SUCCEEDED as perpetual `SKIP`/`AGENT_NOT_SUCCEEDED` park — never fail-closed, never Typed, never Approval / ACTION REQUIRED.

- job_id: JOB-TELEGRAM-DELIVERY-RELIABILITY-003
- request_id: intake-5fb088e532e1
- attempt_id: att-44244f857231
- origin_sha: 23fa3da5e396444b3020b0e102a73fc9f0db2285
- bridge status: SUCCEEDED (exit 0)
- nested status: FAILED
- nested summary: Target path scripts is a directory; cannot create/update job marker file content without editing another path.
- changed_paths: null
- intake lifecycle: AGENT_DONE (parked)
- intake agent_status: SUCCEEDED (bridge outer; misleading)
- STARTED notified: true
- ACTION REQUIRED: not reached
- Typed / ApprovalContinuation: not reached
- Agent worker process: not alive (finished ~64s)

Retained blocked evidence. Do not rescue / re-run / state-rewrite this Job as PASS.
Directory marker / allow_paths roots issue remains open for a separate Job.
