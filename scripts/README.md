# scripts/

The kit's mechanism. Everything in this folder runs
on the owner's PC; the resident dispatcher is
assembled from these files.

You normally touch only a few entry points:

| File | What it is for |
|------|----------------|
| `Show-PipelineSwitch.ps1` | The Pipeline Switch window: start and stop the dispatcher, and see which PC holds the seat. This is the one window you operate by hand. |
| `Publish-GitHubResidentReadyJob.ps1` | Publish a finished job whose paper declared `publication: hold`, which is waiting for your decision. Run it on this PC, with `-RepoRoot` set to the clone and the job id. |
| `Discard-GitHubResidentReadyJob.ps1` | Discard a finished job whose paper declared `publication: hold`, which is waiting for your decision. Run it on this PC, with `-RepoRoot` set to the clone and `-JobId` set to the job id. |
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
