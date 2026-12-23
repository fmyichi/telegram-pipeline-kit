# Telegram Pipeline Kit — Setup

## For the human reading this

You do not need to understand this document.
Clone this repository, open the clone in your AI
coding tool (Cursor is what this kit is built and
tested with), and give the AI the whole of this
file. The AI does most of the setup by itself. At a
few points it will stop and hand you short steps
that only you can do (Part 2, and a few short
questions inside Part 1 — for example where your
own GitHub account is needed).
Follow those, tell the AI you are done, and it will
finish.

Two things before you start:

- **Use the Local agent in Cursor, not a Cloud
  agent.** A cloud agent runs on Cursor's servers,
  not on your PC, and it cannot write to your
  repositories or set up your PC. In Cursor, start
  a new chat and make sure the agent mode is set
  to Local before you hand it this file.
- **Clone into a folder you can write to.** Open
  PowerShell, go to your Documents folder first
  (`cd ~/Documents`), and clone there. Cloning
  into a folder your account cannot write to
  fails with "Permission denied".

One more thing, so it does not surprise you later:
while the AI works through Part 1, Cursor may show
a **Run** button for a command the AI wants to run.
That is an expected part of the setup — press Run.
There is nothing to judge; every Run button that
appears during Part 1 belongs to the setup.

When setup completes, you approve one test job on
Telegram (by pressing its "Execute this Job"
button). The report that comes back contains a
line copied from a record on your own PC, and
your AI compares the two in front of you. If they
match, the loop between your phone and your PC
works. After that, your AI hands you a short text
to give to the AI you normally talk to, so that
AI can start sending jobs to this PC too.

Keep your working copy of this repository private.
Job papers and reports travel inside it, and they
describe files and work on your own PC.

## How this kit stays safe

- Nothing runs on your PC without your approval on
  Telegram, one job at a time.
- Approvals are accepted only from the chat id you
  register in Part 2. Messages from anyone else are
  ignored.
- The agent that carries out jobs on your PC has no
  shell. It cannot run commands it invents on the
  spot. The only things that can execute are what
  was prepared in advance: operations registered in
  a local catalog, and scripts pinned by their
  SHA-256 hash in the job paper you approve.
- Your secrets never pass through the AI. The
  Telegram token is entered by you alone, directly
  into your PC's environment variables (Part 2).

---

## Part 1 — For the AI: automatic setup

You are setting up this kit on the owner's PC.
You must be running as a **Local** agent on the
owner's PC. If you are running as a Cloud agent,
stop and tell the owner to start a new chat with
the agent mode set to Local: a cloud agent cannot
write to the owner's repositories or set up their
PC, and its pushes are refused.
Use files, code and commands only. Do not operate
the screen or GUI on the owner's behalf. Never ask
the owner for a Telegram token or any other secret,
and never write one into a file or a chat message:
the secrets are entered by the owner alone, in
Part 2.

Work in the clone of this repository: the folder
the owner has open in the AI tool should be the
clone. If it is not, ask the owner where the clone
is and work there. The clone is both the mechanism
and the served repository: job papers and reports
travel inside this one repository, through its
`origin` remote.

Before running any script from this repository, read
it first and confirm it does only what this document
says it does. If a script is blocked by the Windows
execution policy, run that single invocation with a
process-scoped bypass only (for example
`powershell -ExecutionPolicy Bypass -File <script>`).
Never change the machine-wide execution policy, and
do not change the user-scope policy on the owner's
behalf (the owner sets their own in Part 2,
step 2.4, for the agent CLI).

**How to work with the owner during this setup:**

- **One owner action at a time.** When you need
  something from the owner, present exactly ONE
  action, wait for it to be done, and only then
  present the next one. Never ask for two things
  in one stop.
- **Report one step at a time.** After each step,
  tell the owner plainly what was done and the
  single next thing that will happen (or the
  single action you need from them). Never
  announce a bundle of upcoming steps.
- **Give information only when it is needed.**
  Do not cite step numbers or later steps to the
  owner, and do not hand over anything "for
  later". Give each thing at the moment it is
  used.
- **Run buttons are part of the setup.** If
  Cursor shows the owner a Run button for one of
  your commands, that is expected: the owner has
  been told in advance to press Run, so do not
  stop to ask whether they may.

Do these steps in order.

1. In the clone, set the git config value
   `core.autocrlf` to `false`. Also check that
   `user.name` and `user.email` are set (in the
   clone or globally): steps 9 and 11 ask git
   to commit, and git refuses without an
   identity. If they are missing, ask the owner
   for the values one at a time, naming each
   exactly:
   first `user.name` (their GitHub user name),
   then `user.email` (the email attached to
   their commits; GitHub's noreply address is
   fine). Set what they give you, for this clone.

2. Make the clone the owner's own repository.
   Run `git remote -v` in the clone. If `origin`
   points at the public kit repository, stop and ask
   the owner to do this, in their own GitHub
   account: create a new, empty, **private**
   repository (no README, no .gitignore) and give
   you its URL. Then set `origin` to that URL and
   push the current `main` branch once.
   From here on, that repository is the served
   repository: papers, reports and the seat record
   live there, and the dispatcher works against it.
   You do not create the seat record yourself: when
   the dispatcher starts for the first time and the
   seat is vacant, it claims the seat itself and
   writes `control/active-installation.json` into
   this repository.
   If `origin` already points at a repository the
   owner owns, continue without changing it.
   During this first push, a browser window may
   open and ask the owner to sign in to GitHub.
   That is expected: the owner signs in themselves,
   in the browser; wait for them to say they are
   done, then continue.

3. Create the installation identity. Read
   `scripts\New-PipelineInstallationIdentity.ps1`
   first: it only writes
   `.pipeline-local\installation.json` inside the
   clone. Then run it
   with `-RepoRoot` set to the clone path.
   Leave the peer installation id empty unless the
   owner says a second PC exists.
   Success prints `PIPELINE_INSTALLATION_IDENTITY=OK`.
   If the script instead reports that the identity
   already exists, this step is already done: keep
   the existing identity and continue.

4. Write the repository binding. The mechanism
   needs a local name tag that says which
   repository this installation serves. Write
   `.pipeline-local\repo-binding.json` in the
   clone, in exactly this shape, with the
   owner/name of the served repository from
   step 2 in both places:

   ```
   {"schema_version": 1, "repo": "<owner>/<served repository>", "expected_repo": "<owner>/<served repository>", "source": "setup"}
   ```

   This file is local state (it is not committed).
   Registration in step 6 refuses without
   it, and the dispatcher will not start against
   a different repository than the one named
   here.

5. Create the switch home. The Pipeline Switch
   (the start/stop switch for the always-running
   reception program that accepts the owner's
   jobs from their phone) lives in its own
   folder, separate from the clone, and keeps
   the installation registry there. Create the folder
   `PipelineSwitch` in the owner's Documents
   folder, and copy these files from the clone's
   `scripts\` folder into it, unchanged:
   `Show-PipelineSwitch.ps1`,
   `PipelineSwitchCommon.ps1`,
   `GitHubResidentDispatchCommon.ps1`,
   `RepoBindingCommon.ps1`,
   `PublicationDecisionCommon.ps1`,
   `ExternalWorkspaceCommon.ps1`,
   `ApprovalGateCommon.ps1`, and
   `Start-PipelineSwitch.cmd`.
   Registration in the next step and the Switch
   window itself both use this folder; if the
   registry lands anywhere else, the Switch
   window will not list this installation and
   its Start button stays disabled.

6. Register the installation. Read
   `scripts\Register-PipelineInstallation.ps1`
   first: it validates the clone and records the
   installation in the per-PC switch registry, and
   writes nothing else. Then run it with
   `-RepoRoot` set to the clone path and
   `-SwitchHome` set to the switch home folder
   from step 5.
   Success prints `REGISTER_OK`.

7. Ask the owner to confirm one new, dedicated
   workspace folder on this PC, and a short name
   for it (suggest the folder
   `Documents\PipelineWorkspace` and the name
   `pipeline-workspace`, and let the owner accept
   or change either). Create the folder. For this
   first registration, never reuse an existing
   folder that holds the owner's other work: a
   new, dedicated folder is the safe default.
   The folder must not overlap the repository
   clone: not the clone itself, not inside it,
   and not a folder that contains it. The
   registration in step 8 is refused otherwise.
   Later, an existing project folder elsewhere
   on the PC can also be registered, under its
   own name, by the same step 8 command; that
   is not part of this first setup.

8. Register the workspace under its name. Read
   `scripts\Register-PipelineWorkspace.ps1`
   first: it records one named workspace in
   `workspaces.json` in the switch home (the
   folder from step 5) and writes nothing else.
   Then run it from the clone, with `-Name` set
   to the name from step 7, `-Root` set to the
   folder's **absolute** path, and `-SwitchHome`
   set to the switch home folder from step 5:

   ```
   powershell -ExecutionPolicy Bypass -File scripts\Register-PipelineWorkspace.ps1 -Name <name> -Root "<absolute workspace path>" -SwitchHome "<switch home path>"
   ```

   Success prints `WORKSPACE_REGISTER_OK` with
   the name. A refusal prints
   `WORKSPACE_REGISTER_REFUSE` with a reason;
   fix what it names and run the same command
   again. Do not write `workspaces.json` by
   hand, and do not improvise changes to the
   mechanism's scripts to make it pass. If it
   still refuses after two attempts, stop and
   report what you found.

   In the maintained edition (see the
   README), a workspace can also be
   registered from the Pipeline Switch
   window itself, with its Register
   workspace button. In this edition,
   registration is by the command above.

   The registration rules, in plain terms:

   - The name uses only lowercase letters,
     digits and hyphens, and starts with a
     letter or a digit (for example
     `pipeline-workspace`).
   - The root is an existing folder, given by
     its absolute path. Registered roots must
     not overlap each other, and a root must
     not overlap a registered clone (step 7).
   - Files that jobs must never change can be
     named with the optional `-ProtectedFiles`
     list. Each entry is the absolute path of
     an existing file inside the root. This
     first registration passes no protected
     files: entries are added later, when a
     real project begins and its important
     files are known, by running the same
     command again with the same name and root
     and the full `-ProtectedFiles` list (the
     list given replaces the previous one).

   Jobs that later work on files in a workspace
   name it in the paper; a paper that names a
   path outside the registered root, or a
   workspace name that is not registered, is
   refused. More folders can be registered
   later the same way, each under its own name:
   an existing project folder is registered by
   its own absolute path, never by copying it
   into the first workspace.

9. Record the installation. Create
   `PIPELINE_INSTALLATION.md` in the clone root:
   a short note saying this PC serves the
   repository from step 2 with this kit, and
   containing this line, with the clone's current
   HEAD commit (from `git rev-parse HEAD`, 40
   hex characters) in place of the placeholder:

   ```
   - **Canonical commit:** `<HEAD>`
   ```

   The Pipeline Switch reads this line to show
   that the installation record can be read.
   Commit the file and push to `origin`. If
   GitHub asks the owner to sign in in the browser
   during this push, the owner signs in
   themselves; wait for them to say they are
   done, then continue.

10. Now stop and hand the owner Part 2 of this
   document, one step at a time, together with
   the exact command that opens the Pipeline
   Switch on this PC:
   `"<switch home path>\Start-PipelineSwitch.cmd"`
   with the switch home path from step 5, shown
   in its own code block so the owner can copy
   it. Hand each thing over at the moment the
   owner needs it; do not describe later steps
   in advance.
   Do not continue until the owner says the Part 2
   steps are done. No approval can arrive yet: the
   smoke-test paper is placed only in step 11,
   after the dispatcher has started once.

11. Place the smoke-test paper. Only now, after
   the owner confirms Part 2 is done and the
   dispatcher has been started once: copy the
   template in Part 3 into
   `jobs\inbox\JOB-SMOKE-001.md`, fill in the
   creation date, commit it and push to `origin`.
   The order matters: on its first start, the
   dispatcher records everything already in the
   inbox as pre-existing and never runs it, so a
   paper placed before that first start would
   never be offered for approval.
   If GitHub asks the owner to sign in in the browser
   during this push, the owner signs in themselves;
   wait for them to say they are done, then continue.
   After the push, tell the owner this: a red
   Telegram notice, "Blocked — DISPATCH-SYNC-FF
   [DIVERGED]", may arrive shortly. It is
   expected and settles by itself. What differs
   is the newest save: the paper exists on this
   PC first and reaches GitHub only when the
   push finishes, so for a short while the PC's
   copy is one step ahead. The receiver's copy
   only ever moves straight forward to match
   GitHub; a copy that is ahead does not fit
   that rule, so instead of guessing it stops
   and reports. When the push lands, the copies
   match and the check resumes by itself.
   Nothing is broken and nothing is needed from
   the owner. The signal that matters is the
   approval offer that follows.

12. Final report to the owner:
    - the installation id from step 3
    - the clone path, and the registered
      workspace as name plus folder path
    - the list of registration files you created
    - the Pipeline Switch command from step 10,
      in its own code block
    Then tell the owner: the dispatcher is
    running, and the paper has been placed. When
    the approval for JOB-SMOKE-001 arrives on
    Telegram, press its **"Execute this Job"**
    button. A "Job started" notice then appears:
    that is the sign that the reception program
    accepted the job and has begun running it.
    When the report comes back, read the
    Canonical commit line in it and compare it
    with the same line in
    `PIPELINE_INSTALLATION.md` (show the owner
    both lines). A match means the job really
    ran on this PC, and setup is complete.
    Also tell the owner that the kinds of
    notices Telegram will bring from now on are
    listed under "What arrives on Telegram" in
    this document.

13. Hand over to the owner's director AI. When
    the smoke test has completed and the lines
    matched, present the following to the owner,
    one item at a time, in this order. Do not
    present the next item until the owner says
    the previous one is done.

    First, this explanation, in your own words
    but with this content: "Setup is complete.
    One thing remains before your usual AI can
    give jobs to this PC: that AI must be
    connected to the GitHub repository this
    setup created (the served repository named
    in this setup). Until it is connected, it
    cannot place job papers or read reports.
    Connect it in that AI's own GitHub
    connection settings, and give it access to
    this repository. How the connection is made
    depends on the AI service you use."

    Second, when the owner says the connection
    is done, give them the handover text below,
    in a code block, exactly as written, and
    tell them: paste this into the chat with
    your director AI.

    ```
    You are the director for my Telegram Pipeline Kit installation.
    The served repository is our shared state: job papers, reports and outcomes live there, not in this chat.
    Before writing your first paper, read three files in the repository: `agents/alpha.md` (your role), `jobs/README.md` (how papers and reports are laid out), and `contracts/job-inbox-minimal.md` (the paper format and its rules).
    The rules that matter most:
    - A job paper in `jobs/inbox/` is the only way to ask the local agent to work. Nothing runs before I approve it on Telegram, one job at a time.
    - A job is done when the repository's outcome record says COMPLETED and you have checked the report against the paper — not when the report alone claims success.
    - Never put secrets (tokens, keys, passwords) in a paper or a report.
    - The local agent cannot improvise commands. A paper must be self-contained: goal, exact task, deliverable, boundaries.
    - A finished job publishes its result into the repository by itself. Only a paper that declares `publication: hold` waits for my Publish or Discard decision,
      which I make on Telegram (a Release decision notice with Publish and Discard buttons).
    Start with a small read-only job so we can watch one full round together.
    ```

    Third, tell the owner: you can now ask your
    director AI for a first small job, and
    approve it on Telegram in the same way as
    the smoke test. Your work as the setup AI
    ends here.

---

## Part 2 — For the human: the steps only you can do

Your AI will hand you these one at a time. Nothing
here is pasted into an AI chat, with one exception:
in step 2.2 you copy a browser page's text and give
it to your AI. That text holds no secret — your
token is only in the page's address, never in its
text. Each step ends with how you can tell it is
done.

### 2.1 Create your Telegram bot

1. Open **BotFather** (@BotFather) in Telegram.
2. Send `/newbot` and choose a display name and a
   username ending in `bot`.
3. BotFather replies with a **token** (shaped like
   `123456789:AA...`). Keep it private. Never paste
   it into any AI chat.

You are done when BotFather's reply shows the
token.

### 2.2 Find your chat id

Your chat id is the number that tells the kit
which Telegram chat is yours, so that approvals
are accepted only from you. You find it on a
browser page that shows what your bot has
received. You do not read that page yourself:
you copy its whole text and give it to your AI,
and the AI finds the number in it.

1. Open the link to your new bot in BotFather's
   reply message. That starts a new chat with
   your bot. Press **Start Bot** — that sends
   `/start` automatically.
2. In that same chat, also type an ordinary
   message (for example `test`) and send it.
3. In a browser, open this address, with
   `<TOKEN>` replaced by your token:

   ```
   https://api.telegram.org/bot<TOKEN>/getUpdates
   ```

   The address itself contains your token. Never
   share the address, and never send a screenshot
   that shows it. If the token ever leaks, open
   BotFather, use `/revoke` for your bot to issue
   a new one, and use the new token from then on;
   your AI will point you to the one line to run
   again.
4. Copy the **full text** the page shows, and
   give that whole text to your AI. The text is
   safe to hand over: it does not contain your
   token (the token is only in the address).
   Your AI finds your chat id in the text and
   tells you.
   If the page instead shows `"result":[]`, the
   bot has not received your messages yet: go
   back to the chat with your new bot, press
   **Start Bot** and send the `test` message,
   then reload the page and copy its text again.

You are done when your AI tells you it found your
chat id.

### 2.3 Store the two values on your PC

Open PowerShell. You will run two lines, but not
together: this step has two halves, and you do
them one at a time.

First, the token. Replace `your token` with the
token from step 2.1, then paste and run this one
line:

```
[Environment]::SetEnvironmentVariable('TELEGRAM_BOT_TOKEN', 'your token', 'User')
```

That half is done when the line runs without an
error message.

Next, the chat id. Replace `your chat id` with
the number your AI found in step 2.2, then paste
and run this one line:

```
[Environment]::SetEnvironmentVariable('TELEGRAM_CHAT_ID', 'your chat id', 'User')
```

Then close and reopen PowerShell so the values
take effect.

You are done when both lines ran without an error
message and PowerShell has been reopened.

### 2.4 Sign in to the Cursor agent CLI

First, allow your own PowerShell to run the
agent CLI. On a fresh Windows account the default
policy blocks it (the `agent` command is a
PowerShell script). Run this once, in PowerShell:

```
Set-ExecutionPolicy -Scope CurrentUser -ExecutionPolicy RemoteSigned
```

(This sets the policy for your user account only,
on your own PC.)

Next, check whether the CLI is installed. Run:

```
agent --version
```

> **If PowerShell says `agent` is not recognized,
> that is expected on a fresh PC. It is not a
> failure** — the CLI is simply not installed yet.
> Install it by running this line in PowerShell:
>
> ```
> irm 'https://cursor.com/install?win32=true' | iex
> ```
>
> Then close and reopen PowerShell, run
> `agent --version` again to check, and continue
> below.

Then sign in:

```
agent login
```

and follow the sign-in prompts (a browser window
opens for the Cursor sign-in).

You are done when PowerShell shows
"✔ Logged in as ..." — then this step is complete.

### 2.5 Create the trust record for the clone folder

The dispatcher checks for a trust record for the
clone folder before it starts, and refuses to
start without it. The record is created by
running the agent CLI once inside the folder:

1. Open PowerShell.
2. Go to the clone folder (your AI can tell you
   the exact path):

   ```
   cd <path to the clone folder>
   ```

3. Run the agent once:

   ```
   agent "hello"
   ```

4. A prompt appears, asking whether you trust
   this workspace. Press the **`a`** key to
   select "Trust this workspace".
5. The agent answers briefly. When its reply has
   finished, close PowerShell.

Opening the folder in Cursor and changing the
"Workspace Trust" setting does **not** create
this record by itself; the PowerShell steps
above are the way that works. (If Cursor
separately asks whether you trust the workspace
when you open the folder, choose to trust it as
well.)

You are done when you pressed `a`, the agent's
reply finished, and PowerShell is closed.

### 2.6 Start the dispatcher

The Pipeline Switch is the start/stop switch for
the always-running reception program that accepts
your jobs from your phone.

1. Run the command below. Your AI gave you this
   exact command together with this Part 2 (the
   path is the switch home folder on your PC):

   ```
   "<switch home path>\Start-PipelineSwitch.cmd"
   ```

2. Press **Start**.
3. If a "NOOP_SHUTDOWN_SET" dialog appears, tick
   "I understand the shutdown flag is set. Start
   anyway." and press **Start** again.
4. The window may then say "The facts disagree".
   That is expected in this setup and is not an
   error — it has completed correctly.

You are done when the Switch shows the dispatcher
started. Then tell your AI that Part 2 is done.

Right after that, a red Telegram notice may
arrive: "Blocked — DISPATCH-SYNC-FF [DIVERGED]".
Do not worry about it. What differs is the
newest save: when your AI places the test job
paper, it exists on your PC first and reaches
GitHub only when the sending (the push)
finishes, so for a short while your PC's copy is
one step ahead. The receiver's copy only ever
moves straight forward to match GitHub; a copy
that is ahead does not fit that rule, so instead
of guessing it stops and reports. When the
sending lands, the copies match and it settles
by itself. Nothing is broken, and nothing is
needed from you. The signal that matters is the
approval offer that follows.

When the approval arrives, press its
**"Execute this Job"** button. A "Job started"
notice then appears on Telegram: that is the
sign that the reception program accepted the job
and has begun running it. Afterwards, your AI
compares the line in the report with the
installation record on your PC and tells you
whether they match.

---

## Part 3 — Smoke-test paper template

The AI copies this into `jobs\inbox\JOB-SMOKE-001.md`.
`gamma` in the template is the agent name this kit
uses by default. Do not change it.

```
---
job_id: JOB-SMOKE-001
created_at: <SETUP DATE AND TIME, ISO 8601 WITH OFFSET>
created_by: setup
target_agent: gamma
type: agent_task_poc
intake_allow_paths: docs/job-reports/JOB-SMOKE-001.md
intake_preferred_adapter: cursor_cli_v1
publication: auto
---

# Goal

Smoke test for a fresh installation. Read the
installation record in this repository and copy
its Canonical commit line into the report, so the
owner can confirm that a job approved on Telegram
really reached this PC and was carried out here.

# Task

Open PIPELINE_INSTALLATION.md in this repository,
find the line that records the Canonical commit,
and write it into the report exactly as written.

# Deliverable

The report at docs/job-reports/JOB-SMOKE-001.md,
stating the Canonical commit line verbatim.

# Boundaries

- Read only, apart from writing the report file.
  Do not modify anything else in the repository.

# Safety

- Publication is automatic; no operator
  Publish action is needed after the run.
```

---

## Things that look odd but are normal

- **A console window flashes on screen for a
  moment, now and then.** The dispatcher works
  through small helper processes that it starts in
  the background to poll for jobs and messages, and
  Windows briefly shows a console window when one
  of them starts. This is the kit's own machinery
  running. Nothing is broken, and nothing outside
  this kit is being run.
- **The Pipeline Switch says "The facts
  disagree" after a successful Start.** The
  sentence compares the running dispatcher with a
  separate watchdog task that this kit does not
  install. The dispatcher itself is running; jobs
  still arrive and are offered for approval. The
  sentence is expected in this kit's setup and is
  not an error.
- **A red "Blocked — DISPATCH-SYNC-FF [DIVERGED]"
  notice arrives right after the test job paper
  is placed.** What differs is the newest save:
  the paper exists on the PC first and reaches
  GitHub only when the push finishes, so the PC's
  copy is briefly one step ahead. The receiver's
  copy only ever moves straight forward to match
  GitHub, so instead of guessing it stops and
  reports. When the push lands, the copies match
  and the next check resumes by itself. Nothing
  is broken and nothing is needed from you; the
  approval offer that follows is the signal that
  matters.

---

## If something goes wrong

- **No approval arrives on Telegram.** The
  dispatcher is not running (repeat 2.6), or the
  two values in 2.3 were set after the dispatcher
  started (stop it, reopen PowerShell, start it
  again). One more cause: if the paper was placed
  before the dispatcher's first start, the
  dispatcher recorded it as pre-existing and will
  never offer it. Ask your AI to place the paper
  again under a new job id (JOB-SMOKE-002).
- **The smoke test job fails.** Do not approve
  further jobs. Tell your AI the exact failure
  text from the Telegram notice. Your AI can read
  the job's report and result record inside the
  repository and tell you what the record shows;
  a failed first job is a setup problem to
  diagnose from that record, not something to
  retry blindly.
- **The job fails with an agent sign-in error.**
  Repeat 2.4.
- **Start is refused and the Switch or the
  dispatcher mentions trust (TRUST_MARKER_ABSENT,
  WORKSPACE_NOT_TRUSTED).** Repeat 2.5 exactly as
  written there: in PowerShell, `cd` into the
  exact clone folder your AI set up and run
  `agent "hello"` once, pressing `a` at the
  trust prompt. (Opening the folder in Cursor
  does not create the record.) Then start
  again (2.6).
- **The dispatcher refuses with
  REPO_IDENTITY_MISMATCH.** The repository named
  in the binding (Part 1, step 4) differs from
  the clone's `origin`. Ask your AI to compare
  the two and correct the binding.
- **The line in the smoke test report does not
  match the installation record.** Do not approve
  further jobs. Ask your AI to show you both
  lines side by side and to check the repository
  binding (Part 1, step 4): a mismatch usually
  means the job read a different repository's
  record than this installation's.

---

## What arrives on Telegram

Once the dispatcher is running, notices arrive in
your bot chat. Every notice starts with a colored
mark and a headline, followed by the job id (or
the name of the part that stopped). Two kinds
need your action: the execution approval, and
the release decision for a held result. The rest
are for information only.

- **🟡 Execution approval needed — (job id)**
  A job is waiting for your decision:
  **Execute this Job** starts the work, **Reject**
  drops the job. Nothing runs until you tap
  Execute. A normal request ends with the line
  "Publication is automatic; this approval covers
  it." — approving also covers the result landing
  in the repository. A job that works in a
  registered workspace folder instead shows a
  three-line summary: `Workspace:` with the
  workspace name and its folder path, `Key:` with
  a short code identifying the exact paper you
  discussed with your director AI, and a line
  saying whether publication is automatic or the
  result will park for your release decision.
- **📥 Job started — (job id)**
  You approved, and the work has begun.
  No action needed.
- **🟡 Still running — (job id)**
  A long job is still going. This repeats about
  every 30 minutes and shows the elapsed time.
  No action needed.
- **🟢 Done — (job id)**
  The job finished. Its report is in the
  repository. No action needed. If the paper
  held the result back (`publication: hold`),
  this notice instead says the work finished
  and the result is parked — kept on the PC,
  out of the repository — and a separate
  Release decision notice follows it.
- **🟡 Release decision — (job id)**
  A held result is parked and waiting for you.
  Tap **Publish** to put it into the repository,
  or **Discard** to drop it. After you tap, the
  buttons are removed from the notice. This is
  decided here, on Telegram; you do not need to
  be at the PC. (The PC scripts
  `scripts\Publish-GitHubResidentReadyJob.ps1`
  and `scripts\Discard-GitHubResidentReadyJob.ps1`
  remain as an alternative way to make the same
  decision at the PC.)
- **✅ Job finalized — (job id)**
  The job's record is finalized. This notice
  has its own shape: it shows the job, the
  branch, the commit, and "State: FINALIZED".
  No action needed.
- **🔴 Failed — (job id)**
  The job stopped with a problem. No action
  needed from you: tell your director AI, and it
  will read the job's record and decide the next
  step with you.
- **🔴 Blocked — (name)**
  The machinery itself stopped, for example the
  sync check described in this document. Some
  of these settle by themselves. If the same one
  keeps arriving, tell your AI. A job paper that
  cannot be accepted at all arrives in this shape
  too: the headline carries the job id, the
  reason is shown in brackets, and the notice
  says no action is needed and that alpha will
  handle it. That one is for your director AI,
  not for you.
- **🟢 Recovered — (name)**
  A blocked state cleared, and things are
  moving again. No action needed.
