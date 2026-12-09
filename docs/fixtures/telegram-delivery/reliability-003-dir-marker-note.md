# RELIABILITY-003 directory marker note

```text
TELEGRAM_DELIVERY_RELIABILITY_STATUS: BLOCKED_LIFECYCLE_CONTINUATION_PARKED_AGENT_NOT_SUCCEEDED
```

Nested Agent FAILED summary (authoritative):

> Target path scripts is a directory; cannot create/update job marker file content without editing another path.

Input shape:

```text
edit_scope.allow_paths = ["scripts","tests","docs"]
```

Exact failing prompt construction (pre-fix):

```text
$primary = [string]$AllowPaths[0]   # → "scripts"
Target file ONLY: $primary          # directory root treated as file
```

Do not rescue / re-run / state-rewrite `JOB-TELEGRAM-DELIVERY-RELIABILITY-003`.
