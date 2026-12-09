# Changelog

## Pivot — GitHub-hosted runners only (no RDP, no self-hosted, no cloud)

- Audit finding: this repository's history contains **no Node.js/Python/
  Baileys bot code** (single branch; the original reference archive was
  an RDP workflow + PowerShell setup). Nothing of the sort was invented
  or deleted — there was none to preserve.
- **Deleted**: the self-hosted RDP workflow (`penny-rdp.yml`), all
  PowerShell RDP/backup/watcher scripts (`scripts/`), RDP docs
  (`docs/`), the PowerShell test suite, and `connection.example.json`.
  No `RDP_PASSWORD`, Tailscale-for-RDP, runner registration, AWS, or
  VM-provisioning configuration remains anywhere in the tree.
- **Added** `.github/workflows/ci.yml`: GitHub-hosted only
  (`ubuntu-latest`, 15-min timeout, `contents: read`, no artifacts,
  PR concurrency cancellation). It validates all workflow YAML and
  enforces that every job uses a hosted label with a bounded timeout;
  Node 20 install/test runs only if `package.json` appears, Python
  3.12 syntax check only if `*.py` files appear. No Windows job is
  defined because no current code needs Windows.
- README/REQUIREMENTS rewritten for the hosted-CI project; `.gitignore`
  now covers Node/Python artifacts and secrets. Verified by actually
  running the workflow on GitHub-hosted runners (see run log) — not
  claimed from local parsing alone.

## Revision — CMD runner registration guide + existing-Tailscale-login detection

- Added `docs/RUNNER-SETUP.md`: complete Administrator-CMD walkthrough
  (download runner, register with the temporary token from the GitHub
  UI, install as an automatic Windows Service, verify in the GitHub UI,
  Tailscale install + `sc config Tailscale start= auto` autostart,
  reboot test, secrets/variables, troubleshooting, removal).
  `docs/SECRETS.md` §1 now summarises this with CMD verification commands.
- `scripts/access-policy.ps1`: new `Get-TailscalePlan` — a machine
  already signed in to Tailscale (interactive login on the RDP console)
  is used as-is without needing a `TS_AUTHKEY` secret or a re-join;
  `PENNY_TAILSCALE=1` is satisfied by a live connection. `setup.ps1`
  and `status.ps1` use the plan, so access mode/status reflect the
  existing login honestly. Tests: 78 assertions.

## Revision — existing Windows RDP machine as the self-hosted runner (final shape)

- **Removed again, permanently**: the AWS/Terraform provisioning layer
  (`infra/terraform/`, `provision-vm.yml`, `docs/PROVISION-VM.md`).
  No cloud provider, no VM creation, no provider credentials are
  requested or used anywhere in this repository.
- **Runner labels simplified** to exactly `[self-hosted, Windows, X64]`
  (the custom `penny-rdp` label requirement is gone; a standard Windows
  runner registration receives these labels by default). Every job runs
  on the same existing Windows RDP machine, which registers via the
  official GitHub self-hosted runner mechanism and is installed as a
  Windows Service (`svc.cmd install`) so it reconnects automatically
  after reboots/restarts.
- Docs: registration + service verification + troubleshooting in
  `docs/SECRETS.md`; README/GITHUB-LIMITS aligned. The self-hosted
  workflow, Tailscale access policy, live status and backup/rotation
  features are unchanged.

## Revision — Tailscale-only exposure, live status, start/stop/restart

- **Access policy** (`scripts/access-policy.ps1`): port 3389 is never
  exposed publicly. Tailscale on → firewall allows `100.64.0.0/10` only;
  Tailscale off → only an explicitly private/LAN CIDR (public CIDRs are
  refused & unit-tested, incl. a signed-shift overflow bug the tests
  caught); neither → no inbound rule. The built-in any-source Remote
  Desktop firewall group fallback was deleted from setup and is now
  disabled on every run.
- **Tailscale toggle** `PENNY_TAILSCALE` (empty=auto from `TS_AUTHKEY`
  secret, `1`=require, `0`=disable + `tailscale down` during provision).
  Join happens before firewall configuration; if Tailscale is enabled
  but not connected, setup refuses to open any other path.
- **Live status** (`scripts/status.ps1`): workflow `status` (and the
  post-action summary for provision/start/stop/maintenance) now prints
  measured hostname, RAM, TermService state, actual 3389 listener,
  Tailscale backend/IP, session age and latest backup. If status cannot
  be collected the workflow fails instead of inventing details.
- **Workflow actions** added: `start`, `stop` (TermService control via
  `scripts/rdp-service.ps1`), `restart` (backup + reboot; replaces
  `rotate`), `maintenance` (watcher check + backup + live status).
  A pre-flight validation step enforces the access configuration before
  anything on the machine is touched.
- Tests: 72 assertions (access-policy matrix, classifier boundaries,
  service DryRun, injected live-status builder with a no-credential-
  fields assertion).

## Revision — GitHub Actions self-hosted only, no cloud provider

- **Removed**: the entire AWS/Terraform layer (`infra/terraform/`, S3, SSM,
  OIDC deployer role, EC2 bootstrap). `git rm`'d; nothing in the repo
  provisions or talks to any cloud provider anymore.
- **Workflow rewritten** (`penny-rdp.yml`): pure GitHub Actions pinned to
  `[self-hosted, Windows, X64, penny-rdp]` with **no GitHub-hosted fallback**
  (no `windows-latest`). Actions are `provision/status/backup/rotate`;
  jobs run setup/backup/status in minutes and exit; scripts are staged to
  the canonical `C:\PennyDesk\scripts` on the runner machine so the local
  scheduled tasks keep working between jobs.
- **Backups** now go to a persistent folder on the runner machine
  (`C:\PennyDesk\backups` default, or a network/UNC path via
  `BACKUP_REMOTE`). The S3 transports were removed from `backup.ps1` /
  `restore.ps1`; restore is a purely local-file operation now.
- **Rotation** is local: hourly task + watcher (backup at T−30, backup +
  reboot at T) on the persistent machine; the runner service is installed
  to restart with Windows. The scheduled GitHub age-check is gone because
  local tasks are strictly more reliable than best-effort cron.
- Docs/config rewritten accordingly (`README.md`, `docs/SECRETS.md`
  self-hosted-runner registration, `docs/BACKUP-RESTORE.md`,
  `docs/GITHUB-LIMITS.md`, `REQUIREMENTS.md`). Old AWS repository
  variables are ignored and can be deleted in GitHub settings.
- Tests: same suite, now 46 assertions (bootstrap parse target removed;
  no cloud
  references remain in scripts).

## Rebuild (previous release) — from the `bwpennydesk-rdp-main` reference

### Architecture
- **Removed**: RDP session hosted on a GitHub-hosted `windows-latest` runner
  held open by a 360-minute sleep loop until the platform job limit killed it.
- **Added**: short-lived GitHub Actions control plane (Ubuntu, OIDC to AWS)
  that provisions/backups/replaces a real EC2 Windows VM via Terraform,
  then exits. See docs/GITHUB-LIMITS.md for why.
- Concurrency group and `persist-credentials: false` kept from the original.

### RAM ceiling (new)
- Terraform allow-lists 8 GiB instance types (`t3.large` default) and
  requires `ram_limit_gb == 8` at plan time (precondition).
- Guest assert in `scripts/ram-limit.ps1`: refuses to run on >8 GB hosts,
  pins WSL2 via `.wslconfig`, and supports Job Object memory limits
  (`Start-LimitedProcess`, executed in tests).

### Backup / restore / rotation (new)
- `scripts/backup.ps1`: timestamped zip + manifest (per-file SHA256) +
  checksum sidecar → S3 (or a local path self-hosted), retention pruning.
- `scripts/restore.ps1`: sidecar + manifest-hash verification, zip-slip
  validation, all-or-nothing restore; runs automatically at first boot.
- `scripts/session-watcher.ps1`: backup at T−30 min, backup+reboot at T;
  scheduled workflow can also replace the instance, which restores the
  newest backup. Hourly scheduled backup task as the floor.

### Security fixes vs. the original `setup.ps1`
- NLA enforced (`UserAuthentication = 1`); the original set `0`.
- Firewall scoped to `RDP_ALLOWED_CIDR` / security-group CIDR instead of
  opening 3389 to any source.
- Password presence/strength validated (≥12 chars, ≥3 character classes,
  case-sensitive matching); passwords are never printed or stored in files.
- Tailscale auth key passed via `TS_AUTHKEY` env var, not argv.
- Hard-coded third-party wallpaper URL removed (now opt-in `PENNY_WALLPAPER_URL`,
  TLS 1.2, 20 MB cap).
- `connection.json` (live IP + run id) is no longer committed to git; details
  go to the run summary and a git-ignored local state file.
- TLS 1.2 set explicitly where downloads happen.

### Robustness fixes
- `SESSION_MINUTES` unset/non-numeric now fails with an actionable message
  instead of a cast error; values clamp to 60–360 with a warning.
- The original's `git push` of connection info (which also could not work
  with `persist-credentials: false`) is gone.
- Scripts are dot-source-safe libraries (`-LibraryOnly`) with a shared
  `common.ps1`; `setup.ps1 -DryRun` previews every change.

### Workflow
- Actions are `provision|recreate|status|backup|destroy` (+ scheduled
  auto-recreate check when `ENABLE_AUTO_RECREATE=true`), timeout 30 min,
  Terraform pinned to 1.9.8, AWS via OIDC (`AWS_ROLE_ARN` variable), SSM
  on-demand backup, connection summary prints IP/port/user/status/RAM cap
  and explicitly not the password.

### Tests (new)
- `tests/Run-Tests.ps1` — 47 assertions (parse, RAM, Job Object run,
  watcher matrix, secret redaction, backup/restore round-trip, corruption +
  traversal rejection, pruning, setup DryRun).
- Terraform `fmt`/`validate` and workflow YAML parsing were run locally
  during the rebuild; full AWS provisioning and SSM execution require real
  account credentials and were therefore not executed here (see README).

## v2 (original reference)

- "SAFE MODE NO ADMIND YA" — original single-script setup on a GitHub-hosted
  Windows runner with Tailscale exposure and session sleep loop.
