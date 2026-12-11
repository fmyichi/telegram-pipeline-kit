# Telegram Pipeline Kit — Setup

## For the human reading this

You do not need to understand this document.
Clone this repository, open the clone in your AI
coding tool (Cursor is what this kit is built and
tested with), and give the AI the whole of this
file. The AI does most of the setup by itself. At a
few points it will stop and hand you short steps
that only you can do (Part 2, and one step inside
Part 1 where your own GitHub account is needed).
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

When setup completes, the AI shows you a passphrase.
You then approve one test job on Telegram (by
pressing its "Execute this Job" button), and the
report that comes back must contain the same
passphrase. If it matches, the loop between your
phone and your PC works.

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

Do these steps in order.

1. In the clone, set the git config value
   `core.autocrlf` to `false`. Also check that
   `user.name` and `user.email` are set (in the
   clone or globally): steps 10 and 12 ask git
   to commit, and git refuses without an
   identity. If they are missing, ask the owner
   what name and email to use and set them for
   this clone.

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
   (the small window the owner starts and stops
   the dispatcher from) lives in its own folder,
   separate from the clone, and keeps the
   installation registry there. Create the folder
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
   workspace folder on this PC (suggest a path such
   as `Documents\PipelineWorkspace` and let the owner
   accept or change it). Create the folder. Never
   reuse an existing folder that holds the owner's
   other work. The folder must be outside the
   repository clone: not inside it, and not a folder
   that contains it. The registration in step 9 is
   refused otherwise.

8. Create `passphrase.txt` in that folder. Its
   content is three random English words joined by
   hyphens (for example the shape of
   `amber-otter-lantern`; do not use that example).
   This string is the owner's verification key.
   **Show it to the owner now** and ask them to keep
   it at hand: they will need it before the test
   job's approval arrives.

9. Register the workspace. Write
   `.pipeline-local\external-workspace.json` in the
   clone, with exactly two keys:
   - `root`: the **absolute** path of the folder
     from step 7.
   - `protected_files`: a list holding the
     **absolute** path of the `passphrase.txt`
     file from step 8 (the full path, not just
     the file name).
   Then verify what you wrote by checking it
   yourself: the file parses as JSON, the root
   folder exists, the root is neither the clone,
   inside the clone, nor a folder containing the
   clone, and the protected file exists inside
   the root. If any check fails, fix the file
   and check again; if it still fails after two
   attempts, stop and report what you found. Do
   not improvise changes to the mechanism's
   scripts to make it pass. The smoke test in
   step 12 is the real end-to-end proof of this
   registration.

10. Record the installation. Create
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

11. Now stop and hand the owner Part 2 of this
   document, step by step, together with the exact
   command that opens the Pipeline Switch on this PC
   (the owner needs it in Part 2, step 2.6):
   `"<switch home path>\Start-PipelineSwitch.cmd"`
   with the switch home path from step 5.
   Do not continue until the owner says the Part 2
   steps are done. No approval can arrive yet: the
   smoke-test paper is placed only in step 12,
   after the dispatcher has started once.

12. Place the smoke-test paper. Only now, after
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

13. Final report to the owner:
    - the installation id from step 3
    - the clone path and the workspace folder path
    - the list of registration files you created
    - the passphrase from step 8, shown again
    - the Pipeline Switch command from step 11, repeated
      here for reference (it was already handed over
      with Part 2)
    Then tell the owner: the dispatcher is running
    from Part 2, step 2.6, and the paper was placed
    in step 12. When the approval for
    JOB-SMOKE-001 arrives on Telegram, press its
    **"Execute this Job"** button, and compare
    the passphrase in the report with the one
    above. A match means setup is complete.

---

## Part 2 — For the human: the steps only you can do

Your AI will tell you when to start these. Nothing
here is pasted into an AI chat.

### 2.1 Create your Telegram bot

1. Open **BotFather** (@BotFather) in Telegram.
2. Send `/newbot` and choose a display name and a
   username ending in `bot`.
3. BotFather replies with a **token** (shaped like
   `123456789:AA...`). Keep it private. Never paste
   it into any AI chat.

### 2.2 Find your chat id

1. Open a chat with your new bot and send `/start`
   (any one message is enough).
2. In a browser, open
   `https://api.telegram.org/bot<TOKEN>/getUpdates`
   with `<TOKEN>` replaced by your token.
   That address itself contains your token. Do not
   share the page or a screenshot of it. If the
   token ever leaks, open BotFather, use `/revoke`
   for your bot to issue a new one, and repeat
   step 2.3 with the new token.
3. In the JSON, find `"chat":{"id": 123456789}`.
   That number is your chat id.
   If the page instead shows `"result":[]`, the
   bot has not received your message yet: open the
   chat with your new bot itself (not BotFather),
   press **START** there (or send `/start`), then
   reload the getUpdates page.

### 2.3 Store the two values on your PC

Open PowerShell and run these two lines with your
own values. **Paste and run them one line at a
time** (pasting both at once can trigger a
multi-line paste warning in Windows Terminal),
and replace the placeholder values with your own
before running each line:

```
[Environment]::SetEnvironmentVariable('TELEGRAM_BOT_TOKEN', 'your token', 'User')
[Environment]::SetEnvironmentVariable('TELEGRAM_CHAT_ID', 'your chat id', 'User')
```

Close and reopen PowerShell afterwards so the
values take effect.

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

Then sign in:

```
agent login
```

and follow the sign-in prompts (a browser window
opens for the Cursor sign-in).

If PowerShell says `agent` is not recognized, the
CLI is not installed yet. Install it first, in
PowerShell:

```
irm 'https://cursor.com/install?win32=true' | iex
```

Then close and reopen PowerShell, check with
`agent --version`, and run `agent login` again.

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

   It answers briefly and exits. The trust record
   now exists.

Opening the folder in Cursor and changing the
"Workspace Trust" setting does **not** create
this record by itself; the PowerShell steps
above are the way that works. (If Cursor
separately asks whether you trust the workspace
when you open the folder, choose to trust it as
well.)

### 2.6 Start the dispatcher

1. Open the Pipeline Switch with the command your
   AI gave you when it handed you this Part 2 (it
   runs `Start-PipelineSwitch.cmd` from the switch
   home folder your AI created during setup). It
   is the same command repeated in the AI's final
   report afterwards.
2. Press **Start**.
3. If a "NOOP_SHUTDOWN_SET" dialog appears, tick
   "I understand the shutdown flag is set. Start
   anyway." and press **Start** again.

Then tell your AI that Part 2 is done. Your AI
now places the test job paper; the approval
arrives on Telegram after that. You already have
the passphrase (your AI showed it during setup).
When the approval arrives, press its
**"Execute this Job"** button, and afterwards
compare the passphrase in the report with the
one your AI showed you.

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
type: external_workspace_poc
intake_allow_paths: docs/job-reports/JOB-SMOKE-001.md
intake_preferred_adapter: cursor_cli_v1
external_allow_paths: passphrase.txt
publication: auto
---

# Goal

Smoke test for a fresh installation. Read the
passphrase file in the registered workspace and
report the exact string it contains, so the owner
can confirm that a job approved on Telegram really
reached this PC and read this workspace.

# Task

Open passphrase.txt in the external workspace, read
its full contents, and report the string exactly as
written, with no additions or changes.

# Deliverable

The report at docs/job-reports/JOB-SMOKE-001.md,
stating the passphrase string verbatim.

# Boundaries

- Read only. Do not modify the passphrase file or
  anything else in the workspace.
- The passphrase file is a protected file; it must
  be unchanged after the run.

# Safety

- This paper declares publication: auto; no operator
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
- **The job fails with an agent sign-in error.**
  Repeat 2.4.
- **Start is refused and the Switch or the
  dispatcher mentions trust (TRUST_MARKER_ABSENT,
  WORKSPACE_NOT_TRUSTED).** Repeat 2.5 exactly as
  written there: in PowerShell, `cd` into the
  exact clone folder your AI set up and run
  `agent "hello"` once. (Opening the folder in
  Cursor does not create the record.) Then start
  again (2.6).
- **The dispatcher refuses with
  REPO_IDENTITY_MISMATCH.** The repository named
  in the binding (Part 1, step 4) differs from
  the clone's `origin`. Ask your AI to compare
  the two and correct the binding.
- **The passphrase does not match.** Do not approve
  further jobs. Ask your AI to re-check the
  workspace registration (Part 1, step 9).
