# Telegram Pipeline Kit

Give your AI coding agent jobs from your phone, and
approve them on Telegram before anything runs.

**New here?** Follow the illustrated quickstart (in Japanese):
https://front-mission.net/quickstart/

You write a short job paper (a Markdown file in this
repository). A small dispatcher on your PC notices
it, asks you on Telegram, and only after your
approval does the local agent do the work. The
report comes back into the repository, and jobs that
need your eyes wait for a Publish decision that you
make on the PC itself.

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
   parked until you publish them from the PC, unless
   the paper itself says `publication: auto`.

The agent that runs jobs has **no shell**. It cannot
invent commands on the spot. The only things that
can execute are prepared in advance: operations you
registered in a local catalog, and scripts pinned by
their SHA-256 hash in the paper you approved.

See `ARCHITECTURE.md` for the full picture and
`AGENT_RULES.md` for the rules the agents follow.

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
job on Telegram, and the report must contain the
same passphrase your AI showed you during setup.

Keep your working copy of this repository private.
Job papers and reports travel inside it, and they
describe files and work on your own PC.

## Two PCs (optional)

The kit supports a second PC with a seat handover:
exactly one installation is live at a time, and the
Pipeline Switch hands the seat over deliberately.
A single PC works with no extra setup — leave the
peer installation id empty when SETUP asks.

## License

MIT. See `LICENSE`.
