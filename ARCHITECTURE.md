# Architecture

This kit lets one person direct work on their own
PC from a phone, with an AI partner doing the
planning and checking.

## The pieces

- **Owner.** The human. Talks to the director,
  approves jobs on Telegram, and makes the final
  decisions. A finished job's result is published
  automatically, unless its paper held it back
  for the owner's Publish or Discard decision,
  made on Telegram.
- **Director (alpha).** The owner's AI partner.
  Turns requests into job papers, issues them to
  the repository, reads the reports that come
  back, and decides the next step with the owner.
  The director is a role, not a program in this
  repository; see `agents/alpha.md`.
- **Served repository.** A GitHub repository the
  owner owns (kept private). Job papers, reports
  and the seat record travel inside it. It is the
  shared state between the director and the PC:
  conversations can be forgotten, the repository
  cannot.
- **Resident dispatcher.** A program from
  `scripts/` that runs on the owner's PC. It polls
  the served repository, and for each new job paper
  asks the owner for approval on Telegram. After
  approval it runs the job, publishes the result
  into the repository — or parks it on the PC,
  when the paper declares `publication: hold`,
  until the owner taps Publish or Discard on
  the Telegram Release decision notice (the PC
  Publish / Discard scripts are an alternative)
  — and finalizes it.
- **Local agent (gamma).** The AI on the owner's
  PC that carries out agent jobs. It works with
  file tools only and has no shell. See
  `agents/gamma-unreal.md`.
- **Pipeline Switch.** A small window on the PC
  for starting and stopping the dispatcher, and
  for handing the seat to a second PC.
- **Catalog.** A per-PC local file
  (`.pipeline-local/operations/catalog.json`)
  listing the fixed operations this PC offers.
  Only operations registered here can ever run as
  commands. Registration is done by the owner, on
  the PC, never by a job paper.
- **External workspaces.** Folders on the PC
  that jobs may read and write under declared
  paths. Several can be registered, each under
  a name, in `workspaces.json` in the Switch
  home (the Pipeline Switch folder, separate
  from the clone); registration is done on the
  PC with `scripts/Register-PipelineWorkspace.ps1`,
  never by a job paper. A paper names its
  workspace in the `external_workspace` field:
  with one workspace registered the field may
  be omitted, with several it must name one —
  an unnamed paper is refused as ambiguous
  (`EXTERNAL_WORKSPACE_AMBIGUOUS`) and an
  unknown name is refused
  (`EXTERNAL_WORKSPACE_UNKNOWN`). Registered
  roots must not overlap each other or a
  registered clone. For jobs that use a
  workspace, files listed as protected are
  hashed before and after the job; a change
  stops the job.

## How a job flows

1. The director writes a job paper to
   `jobs/inbox/` in the served repository.
2. The dispatcher sees the paper and sends the
   owner an approval request on Telegram. The
   approval is bound to the paper's exact content
   (its hash). Editing the paper invalidates it.
3. The owner approves (or not). Nothing runs
   before approval.
4. The job runs in one of three forms:
   - **Agent job.** The local agent does file work
     and returns one report.
   - **Fixed operation.** A catalog entry runs with
     typed arguments from the paper. The paper can
     never name a command or a program.
   - **Script job.** A script file on the PC, named
     in the paper together with its SHA-256. The
     executor re-checks the hash before running;
     a mismatch means the job does not run.
5. Publication — committing
   the report and deliverables into the repository
   — happens automatically. Only a paper that
   declares `publication: hold` parks its result
   — keeps it on the PC, out of the repository —
   to wait for the owner to publish or discard
   it: normally by tapping Publish or Discard
   on the Telegram Release decision notice, or
   with the Publish / Discard scripts at the PC.
6. The director reads the report and checks it
   against the paper before proposing anything
   further.

## Safety model

- Nothing runs without the owner's Telegram
  approval, one job at a time. Approvals are
  accepted only from the owner's registered chat
  id, are bound to the paper's hash, and are
  one-time.
- The agent route has no shell. Command execution
  exists only in the two pre-arranged forms above:
  the local catalog, and hash-pinned scripts.
- Secrets (the Telegram bot token and chat id)
  live in the owner's Windows user environment
  variables. They are never written into the
  repository, a paper, a report or a log.
- Local state (`.pipeline-local/`) is never
  committed. It holds the installation identity,
  the repository binding, the catalog and
  publication decisions. The workspace
  registrations live in the Switch home
  (`workspaces.json`), also never committed.
- A job that cannot proceed inside its paper's
  boundaries stops and reports why. It does not
  improvise, and it does not widen its own
  permissions.

## Two PCs (optional)

An installation can exist on two PCs. A single
seat record in the served repository
(`control/active-installation.json`) says which PC
is active. Only the active PC's dispatcher runs
jobs. Handing the seat over is an explicit action
in the Pipeline Switch; the other PC never starts
on its own. With one PC, that PC simply holds the
seat and the handover never happens.

## Where things live

- Papers: `jobs/inbox/<job_id>.md`
- Reports: the path the paper declares in
  `intake_allow_paths`. For an external-workspace
  job that is its single report file under
  `docs/reports/<workspace-name>/`.
- Contracts for each job family: `contracts/`
- Mechanism: `scripts/`
- Local state (not committed): `.pipeline-local/`
