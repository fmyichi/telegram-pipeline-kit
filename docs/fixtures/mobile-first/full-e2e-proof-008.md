# Mobile-first full E2E proof 008

```text
MOBILE_FIRST_E2E_STATUS: BLOCKED_COMPLETION_NOTIFICATION
```

blocker / root cause:
Advance-JobIntakeLifecycle accepted Finalizer state only as [hashtable], but Read-FinalizerState returns OrderedDictionary; FINALIZED+verify_ok never matched so [LIFECYCLE] COMPLETED was never sent (Finalizer "Job finalized" notify is a different producer and did run).

- job_id: JOB-MOBILE-FIRST-FULL-E2E-008
- mobile_first: true
- headless_control_plane: true
- job_intake: automatic
- agent_adapter_core: true
- adapter: cursor
- non_ui_worker: true
- cursor_desktop_run_used: false
- lifecycle_continuation: automatic
- typed_validation: true
- approval_continuation: automatic
- post_approval_continuation: automatic
- telegram_approval: required
- runtime_effect: none

Retained blocked evidence. Do not rescue / re-notify / reclassify this Job as PASS.
Do not start E2E-009 from this fixture.
