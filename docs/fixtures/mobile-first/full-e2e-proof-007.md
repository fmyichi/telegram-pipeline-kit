# Mobile-first full E2E proof 007

```text
MOBILE_FIRST_E2E_STATUS: BLOCKED_POST_APPROVAL_CONTINUATION
```

blocker:
APPROVAL_NOT_APPROVED was incorrectly persisted as sticky post_approval_blocked before approval, preventing re-evaluation after trusted APPROVED

- job_id: JOB-MOBILE-FIRST-FULL-E2E-007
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

Retained blocked evidence. Do not rescue / restart / reclassify this Job as PASS.
Do not start E2E-008 from this fixture.
