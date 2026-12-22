---
job_id: {{JOB_ID}}
created_at: {{CREATED_AT_ISO_WITH_TIMEZONE}}
created_by: alpha
target_agent: gamma
type: external_workspace_poc
external_workspace: {{REGISTERED_WORKSPACE_NAME}}
intake_allow_paths: docs/reports/{{REGISTERED_WORKSPACE_NAME}}/{{JOB_ID}}.md
external_allow_paths: {{EXISTING_FOLDER_IN_WORKSPACE_ROOT}}
intake_preferred_adapter: cursor_cli_v1
publication: hold
---

# Goal

{{WHAT_THIS_JOB_PROVES_OR_DOES, AND THE SHAPE OF THE RUN}}

# Preconditions

{{THE STATE THAT MUST ALREADY HOLD BEFORE THIS JOB RUNS, EACH ITEM CHECKABLE}}

# Task

{{THE TASK, IN THE SHAPE THE EXECUTING ENVIRONMENT CAN ACTUALLY DO.
FOR agent_task ACCEPTANCE TASKS: COPY-ONLY TASKS (COPY ONE EXISTING LINE
VERBATIM PLUS ONE FIXED SENTENCE). NO BYTE COUNTS, NO HASHES: THE
ENVIRONMENT HAS NO SHELL.}}

# Deliverable

The report at docs/reports/{{REGISTERED_WORKSPACE_NAME}}/{{JOB_ID}}.md.
{{WHAT THE REPORT MUST STATE}}

# Boundaries

- The only external path in scope is the one named in external_allow_paths.
{{ANY FURTHER BOUNDARIES}}

# Safety

{{WHAT COUNTS AS A FAILURE OF THE RUN, AND WHAT MUST NOT BE DONE}}

<!--
TEMPLATE — external_workspace_poc, hold shape.
Source of truth: JOB-DISPATCH-083-ACCEPT-006, the paper that passed intake
and completed the formal live acceptance of DISPATCH-083 on 2026-12-17
(the served repository). Every fixed value above is that paper's value, unchanged.

HOW TO USE
1. Copy this file. Never write a paper from memory or from prose docs.
2. Replace every {{SLOT}}. Change nothing else in the front matter.
3. Fixed values — do not alter:
   - created_by: alpha
   - target_agent: gamma
   - type: external_workspace_poc
   - intake_preferred_adapter: cursor_cli_v1
     (the intake accepts only fixture_v1 and cursor_cli_v1; any other
     value is refused at intake as BAD_PREFERRED_ADAPTER)
   - publication: hold (omit the field entirely for the auto shape)
4. Path rules:
   - intake_allow_paths is the single report file itself:
     docs/reports/<workspace>/<job_id>.md. The directory form
     (docs/reports/<workspace>) is refused at intake with
     OP_ALLOW_PATH_INVALID. (Both proven papers carry the
     full file path.)
   - external_allow_paths carries NO trailing slash. A trailing slash
     splits into an empty segment and intake refuses the paper with
     EXTERNAL_ALLOW_ESCAPE.
   - Every external allow path must EXIST in the workspace root when
     the paper is judged.
5. The front matter must start at the first byte of the file with the
   opening --- fence, and must carry all ten fields above. A missing
   created_at / created_by / target_agent makes the paper
   MALFORMED_FRONT_MATTER: intake excludes it.
6. A refused paper is not silent: since DISPATCH-089 (which shipped
   the DISPATCH-079 design), the sync cycle sends one Blocked notice
   per paper version, naming the reason and the paper's Key. If no
   approval notice arrives, look for that Blocked notice and suspect
   the paper first.
-->
