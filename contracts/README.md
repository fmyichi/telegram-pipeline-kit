# contracts/

The contracts the kit's mechanism is built and
checked against. Each document fixes the shape of
one part of the pipeline: how a job paper is
written, how approval works, how results are
published, and how failures are handled.

If you are setting the kit up, you do not need to
read these. They are here so that you (or your AI)
can check exactly what the mechanism promises.

| Document | What it fixes |
|----------|---------------|
| [`job-inbox-minimal.md`](job-inbox-minimal.md) | The smallest contract a job paper must satisfy: front matter, eligible types, type-specific fields. Start here to write a paper. |
| [`job-intake.md`](job-intake.md) | How the dispatcher notices new papers and wakes up. |
| [`telegram-approval-gate.md`](telegram-approval-gate.md) | Telegram approval: a paper existing is not approval; approval binds to the paper's hash. |
| [`agent-adapter.md`](agent-adapter.md) | The contract between the dispatcher and the local agent that carries jobs out. |
| [`gamma-execution-allowlist.md`](gamma-execution-allowlist.md) | What the local agent may and may not do: no command fields, no eval. |
| [`typed-executor.md`](typed-executor.md) | The typed executor that runs registered operations and hash-pinned scripts. |
| [`job-approval-continuation.md`](job-approval-continuation.md) | What happens between approval and execution. |
| [`job-post-approval-continuation.md`](job-post-approval-continuation.md) | What happens after approval, through to the published result. |
| [`job-lifecycle-continuation.md`](job-lifecycle-continuation.md) | How a job's life cycle is carried to a terminal state. |
| [`pipeline-finalizer.md`](pipeline-finalizer.md) | How results are committed and published; the finalizer is the only part that writes to the repository. |
| [`blocked-recovery.md`](blocked-recovery.md) | How a blocked job is reported and resumed. |
| [`elevated-op-approval.md`](elevated-op-approval.md) | Approval for elevated operations. |
| [`telegram-dev-entry.md`](telegram-dev-entry.md) | A pilot entry point for development jobs from Telegram. |
