# RELIABILITY-005 unexpected dirty-path evidence

```text
TELEGRAM_DELIVERY_RELIABILITY_STATUS: BLOCKED_POST_APPROVAL_UNEXPECTED_DIRTY_PATH
```

Job: `JOB-TELEGRAM-DELIVERY-RELIABILITY-005`

Preserved intake shape (do not rescue / re-approve / Runner-start / state-rewrite):

```text
lifecycle: APPROVED
post_approval_blocked: true
post_approval_block_reason: UNEXPECTED_DIRTY_PATH
approval_finalize_allow_paths: ["scripts","tests","docs"]
agent_changed_paths: ["scripts","scripts/pipeline-cursor-nonui-marker.md"]
Runner/Finalizer: not started (ready-finalizer-runner-state IDLE)
```

Mismatch: `Get-WorkingTreeClassification` exact-matches allow entries, so directory roots alone do not cover the verified marker file under `scripts/`.

Do not rescue / re-run / state-rewrite this Job.
