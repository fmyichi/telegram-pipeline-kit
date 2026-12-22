# jobs/

Where job papers and reports travel.

## inbox/

New job papers are placed here, one Markdown file
per job:

``` text
jobs/inbox/<job_id>.md
```

The contract for a job paper is
[`contracts/job-inbox-minimal.md`](../contracts/job-inbox-minimal.md).

`inbox/` is created when the first job file is
added. No placeholder file is kept for it.

The resident dispatcher (`scripts/`) polls this
repository, picks up new papers, and asks the owner
for approval on Telegram before anything runs.
The report is committed back at the path the
paper declares in `intake_allow_paths` (for an
external-workspace job, its single report file
under `docs/reports/<workspace-name>/`). Write an
external-workspace paper from the template in
[`docs/dispatch/templates/JOB-external-workspace-poc.template.md`](../docs/dispatch/templates/JOB-external-workspace-poc.template.md).
