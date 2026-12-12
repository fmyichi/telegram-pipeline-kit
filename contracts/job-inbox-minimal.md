# Minimal Job Inbox Contract

**Status:** Current. This is the smallest contract a
job paper must satisfy for the resident dispatcher
to accept it.
**Path:** `jobs/inbox/<job_id>.md`
**Format:** Markdown + YAML front matter

## Purpose

The director places a job paper in the served
repository. The resident dispatcher on the owner's
PC detects it, asks the owner for approval on
Telegram, and only then lets the local agent carry
it out. A paper by itself never authorizes anything:
approval on Telegram is always required before a
job runs.

## Required front matter

``` yaml
---
job_id: JOB-EXAMPLE-001
created_at: 2026-01-01T09:00:00+09:00
created_by: alpha
target_agent: gamma
type: agent_task_poc
intake_allow_paths: docs/job-reports/JOB-EXAMPLE-001.md
intake_preferred_adapter: cursor_cli_v1
---
```

| Field | Required | Notes |
|-------|----------|-------|
| `job_id` | Yes | Unique id. Must match the file name. |
| `created_at` | Yes | ISO 8601, with offset. |
| `created_by` | Yes | Who issued the paper. |
| `target_agent` | Yes | The kit's default agent name is `gamma`. |
| `type` | Yes | One of the eligible types below. |
| `intake_allow_paths` | Yes | Comma-separated, repository-relative paths the job may write. The report path goes here. |
| `intake_preferred_adapter` | For agent and external-workspace jobs | `cursor_cli_v1`. A paper of type `external_script_poc` must NOT carry this field. |
| `publication` | No | Absent, or `auto`: the mechanism publishes the result by itself. `hold`: a finished job waits for the operator's local Publish / Discard decision. Any other value is refused. Declare `hold` when the owner wants to see the result on the PC before it lands in the repository; the owner asks for it, and the director declares it in the paper. |

## Eligible types

| Type | What runs |
|------|-----------|
| `agent_task_poc` | The local agent carries out the task in the paper, writing only the declared paths. |
| `external_workspace_poc` | The local agent works in the registered external workspace (see below). |
| `external_script_poc` | One prepared script, pinned by SHA-256, runs once (see below). |
| `fixed_operation_poc` | One operation registered in the local catalog runs with typed arguments (fields `operation`, `operation_args`). |
| `implementation_poc` | Reserved for the kit's own development proofs. |
| `full_e2e_validation` | Reserved for the kit's own end-to-end proofs. |

## Type-specific fields

External-workspace jobs (`external_workspace_poc`,
`external_script_poc`) also carry:

| Field | Notes |
|-------|-------|
| `external_allow_paths` | Comma-separated paths relative to the registered workspace root. Each entry must already exist when the paper is validated, and must not end with a slash. Only changes under these entries are observed as the job's evidence. |

Script jobs (`external_script_poc`) also carry:

| Field | Notes |
|-------|-------|
| `script_rel_path` | The script to run, relative to the workspace root. |
| `script_sha256` | The script's SHA-256. The executor re-checks it before running and refuses on any mismatch. |
| `script_args` | A single-line JSON object of scalar values. |
| `script_timeout_sec` | The run's time limit in seconds. |

## Body sections (recommended)

``` markdown
# Goal
# Preconditions
# Task
# Deliverable
# Boundaries
# Safety
```

## Inbox rules

- Place new papers under `jobs/inbox/`, one file
  per job, named `<job_id>.md`.
- Reports are committed back under
  `docs/job-reports/<job_id>.md`.
- Do not put secrets in job files.
- The agent has no shell. It cannot run commands it
  invents on the spot; only prepared operations and
  hash-pinned scripts execute.
