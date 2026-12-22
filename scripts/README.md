# scripts/

The kit's mechanism. Everything in this folder runs
on the owner's PC; the resident dispatcher is
assembled from these files.

You normally touch only a few entry points:

| File | What it is for |
|------|----------------|
| `Show-PipelineSwitch.ps1` | The Pipeline Switch window: start and stop the dispatcher, and see which PC holds the seat. This is the one window you operate by hand. |
| `Publish-GitHubResidentReadyJob.ps1` | The PC-side alternative for publishing a finished job whose paper declared `publication: hold`. Normally you decide on Telegram, by tapping Publish on the Release decision notice; this script makes the same decision at the PC. Run it with `-RepoRoot` set to the clone and `-JobId` set to the job id. |
| `Discard-GitHubResidentReadyJob.ps1` | The PC-side alternative for discarding such a held job. Normally you tap Discard on the Telegram Release decision notice; this script makes the same decision at the PC. Run it with `-RepoRoot` set to the clone and `-JobId` set to the job id. |
| `Register-PipelineWorkspace.ps1` | Register a folder outside the repository as a named workspace that jobs may work in (or update / remove a registration). Run it with `-Name`, `-Root` (the folder's absolute path) and `-SwitchHome`; `-ProtectedFiles` optionally lists existing files inside the root that jobs must never change, and `-Remove` unregisters the name. Success prints `WORKSPACE_REGISTER_OK`; a refusal prints `WORKSPACE_REGISTER_REFUSE` with a reason. |
| `Get-DispatchBaseCheck.ps1` | For the director writing a job paper: generate or check the paper's Base claims (each file's byte count and SHA-256 at a named commit) from the repository itself, so the numbers are never typed from memory. `-Mode Emit` with `-Commit` and `-Path` prints one claim line per path; `-Mode Verify` with `-PaperPath` checks every claim in a paper's Base section against that commit. |
| `New-PipelineInstallationIdentity.ps1` | Setup: creates this clone's installation identity. Used once, from SETUP. |
| `Register-PipelineInstallation.ps1` | Setup: registers this clone with the Pipeline Switch. Used once, from SETUP. |
| `Start-PipelineSwitch.cmd` | Starts the Pipeline Switch window. |

The rest is machinery:

- The `*Common.ps1` files are the shared code the
  dispatcher loads: intake, approval, execution,
  publication, the seat, and Telegram messaging.
- `agent-adapters/cursor/` holds the adapter that
  drives the local agent (Cursor's CLI).
- The `Invoke-*Validation.ps1` files are the kit's
  self-checks. Each one exercises a part of the
  mechanism against its own fixtures and reports
  pass or fail.
- `fixtures/` holds the material those self-checks
  run against.

Files are installed and updated as a set, byte for
byte. If you edit them, you are running your own
fork of the mechanism.
