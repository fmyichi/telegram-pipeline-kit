# Telegram Pipeline Kit

Give your AI coding agent jobs from your phone, and
approve them on Telegram before anything runs.

**New here?** Follow the illustrated quickstart:
https://front-mission.net/quickstart/

**Free — and complete as released.** This kit
is free under the MIT license. This public
edition is complete as released. Separately,
there is a maintained edition. The maintained
edition receives fixes and updates as they
are made. For example, the current maintained
edition can register workspaces from the
Pipeline Switch window. In the free public
edition, registration is by command line.
The maintained edition is not sold by
subscription. Send a support tip, and you
will receive an archive of the maintained
edition as it stands at that time, sent to
the email address used for the tip:
https://donate.stripe.com/cNi7sMa0D6nc3CtbHHcV203

You write a short job paper (a Markdown file in this
repository). A small dispatcher on your PC notices
it, asks you on Telegram, and only after your
approval does the local agent do the work. The
report comes back into the repository by itself.
A paper can instead hold its result back, for a
Publish or Discard decision that you make on
Telegram.

## How it works

1. A **director** (you, or an AI you direct) writes a
   job paper into `jobs/inbox/` of your private
   repository and pushes it.
2. The **dispatcher** on your PC picks the paper up
   and sends you an approval request on Telegram.
3. You approve or reject from your phone. Approvals
   are accepted only from your registered chat id.
4. The **local agent** (Cursor's agent CLI) carries
   out the job and writes a report. Results are
   published into the repository automatically,
   unless the paper itself says `publication: hold`.

The agent that runs jobs has **no shell**. It cannot
invent commands on the spot. The only things that
can execute are prepared in advance: operations you
registered in a local catalog, and scripts pinned by
their SHA-256 hash in the paper you approved.

Jobs can also work in folders outside the
repository. Each such folder is registered on
the PC under a name — several can be registered,
including existing project folders — and a job
paper names the one it may work in.

See `ARCHITECTURE.md` for the full picture and
`AGENT_RULES.md` for the rules the agents follow.

## What arrives on Telegram

Every notice starts with a colored mark and a
headline, followed by the job id (or the name of
the part that stopped). Two kinds need your
action: the execution approval, and the release
decision for a held result.

- **🟡 Execution approval needed** — a job is
  waiting. **Execute this Job** starts the work,
  **Reject** drops it. Nothing runs until you tap
  Execute. A normal request ends with the line
  "Publication is automatic; this approval covers
  it." — approving also covers the result landing
  in the repository. A job that works in a
  registered workspace folder instead shows a
  three-line summary: the workspace name and
  folder (`Workspace:`), a short code for the
  exact paper (`Key:`), and whether publication
  is automatic or the result will park.
- **📥 Job started** — you approved, and the work
  has begun. No action needed.
- **🟡 Still running** — a long job is still
  going; this repeats about every 30 minutes.
  No action needed.
- **🟢 Done** — the job finished; its report is
  in the repository. No action needed. If the
  paper held the result back (`publication:
  hold`), this notice instead says the result
  is parked on the PC, and a separate Release
  decision notice follows it.
- **🟡 Release decision** — a held result is
  parked and waiting for you. Tap **Publish** to
  put it into the repository, or **Discard** to
  drop it, here on Telegram. After you tap, the
  buttons are removed from the notice. (The same decision
  can also be made at the PC with the Publish /
  Discard scripts in `scripts/`.)
- **✅ Job finalized** — the job's record is
  finalized. No action needed.
- **🔴 Failed** — the job stopped with a problem.
  Tell your director AI; it reads the record and
  decides the next step with you.
- **🔴 Blocked** — the machinery itself stopped.
  Some of these settle by themselves; if the same
  one keeps arriving, tell your AI. A paper that
  cannot be accepted at all also arrives as
  Blocked, with the reason in brackets and a line
  saying alpha will handle it — hand that one to
  your director AI.
- **🟢 Recovered** — a blocked state cleared.
  No action needed.

## Requirements

- A Windows PC that can stay on while you use it
- Cursor (the kit is built and tested with Cursor's
  agent CLI)
- A GitHub account, and a private repository for
  your working copy
- A Telegram account

## Setup

Follow `SETUP.md`. You do not need to understand it:
clone this repository, open the clone in your AI
coding tool, and hand the AI the whole of
`SETUP.md`. It does most of the setup itself and
stops at the few steps only you can do. At the end,
a smoke test proves the loop: you approve one test
job on Telegram, and your AI checks that the
report's copy of the installation record's
Canonical commit line matches the record itself.

Keep your working copy of this repository private.
Job papers and reports travel inside it, and they
describe files and work on your own PC.

## Two PCs (optional)

The kit supports a second PC with a seat handover:
exactly one installation is live at a time, and the
Pipeline Switch hands the seat over deliberately.
A single PC works with no extra setup — leave the
peer installation id empty when SETUP asks.

## Feedback

Questions, impressions and problem reports are
welcome as [issues](https://github.com/fmyichi/telegram-pipeline-kit/issues).
If you tried the kit, a short note on how it went
is appreciated.

## License

MIT. See `LICENSE`.
