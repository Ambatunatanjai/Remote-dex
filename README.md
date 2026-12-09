# BWPennyDesk RDP — GitHub Actions + self-hosted runner

A Windows RDP desktop (“Penny”) with a hard **8 GB RAM ceiling**, hourly +
pre-expiry **backups**, and **rotation/reboot recovery**, driven entirely
from GitHub Actions. **No cloud provider is used anywhere** — no AWS, no
Terraform, no S3/SSM.

> **How it runs.** The workflow executes on a **self-hosted Windows runner
> registered to your own machine** (label `penny-rdp`). Your machine is the
> persistent host: it stays on between workflow runs, so the RDP session
> lives in Windows services, not in a CI job. Jobs only run
> setup/status/backup/rotate for a few minutes and exit. There is
> deliberately **no GitHub-hosted fallback**: holding an RDP session on a
> GitHub-hosted runner would use CI infrastructure as a free VPS, which
> GitHub's usage rules do not allow (see [docs/GITHUB-LIMITS.md](docs/GITHUB-LIMITS.md)).

```
GitHub Actions UI (dispatch: provision / status / backup / rotate)
        │
        ▼   runs-on: [self-hosted, Windows, X64, penny-rdp]
┌──────────────────────────────────────────────────────────────┐
│ Your Windows machine (≤ 8 GB RAM host or VM)                 │
│  ├─ GitHub runner agent (service)                            │
│  ├─ scripts/setup.ps1 → RDP + NLA + scoped firewall          │
│  ├─ C:\PennyData                 (your files)                │
│  ├─ scheduled tasks: hourly backup + session watcher (5 min) │
│  └─ C:\PennyDesk\backups         (persistent on this disk)   │
└──────────────────────────────────────────────────────────────┘
```

## Provision a fresh Windows VM (AWS, one dispatch)

No VM is created by merely reading this repo — every cloud provider
requires the account owner to activate an account first (payment method
included); that step cannot be automated or skipped, and is never faked
with a GitHub-hosted runner. After that one activation, everything else
is automated: set the credentials/secrets in
[docs/PROVISION-VM.md](docs/PROVISION-VM.md), dispatch
**Provision Windows VM (AWS)** → `provision`, wait for first boot, and
re-run `status` until the summary shows the measured Tailscale `100.x`
address. The created VM is Windows Server 2022 on an 8 GiB instance
(`t3.large` default; Terraform refuses non-8 GiB types), RDP reachable
only via Tailscale.

## Quick start (your own Windows machine as self-hosted runner)

Prerequisites: a Windows machine/VM with **at most 8 GB RAM** (or an 8 GB
VM on a larger host), admin rights, PowerShell 5.1+, and internet access
for Windows Update / Tailscale if used.

1. Register a **self-hosted runner** on that Windows machine with the
   label **`penny-rdp`** and install it as a service so it survives reboots:
   repo *Settings → Actions → Runners → New self-hosted runner* (Windows),
   then on the machine run the configure command with `--labels penny-rdp`
   and `.\svc.cmd install` / `.\svc.cmd start`. Details:
   [docs/SECRETS.md](docs/SECRETS.md).
2. Set the GitHub secret **`RDP_PASSWORD`** (≥12 chars, ≥3 character
   classes). Optional secret `TS_AUTHKEY`. Optional variables:
   `RDP_ALLOWED_CIDR`, `PENNY_SESSION_MINUTES`, `PENNY_AUTO_ROTATE`,
   `BACKUP_REMOTE`, `RDP_USER`.
3. Run workflow **Penny RDP (self-hosted)** with action `provision`.
   Recommended: also set the `TS_AUTHKEY` secret so access is via
   Tailscale (next section). Without Tailscale you may only allow a
   private/LAN CIDR (e.g. `192.168.1.0/24`); a public CIDR is refused.
4. The run summary shows **IP, port (3389), username, status, RAM cap**.
   The **password is never printed** — connect with the `RDP_PASSWORD`
   secret value you set.
5. Later actions (same workflow): `status` measures and prints the live
machine state, `backup` backs up now, `start`/`stop` toggle the RDP
service, `restart` backs up and reboots the machine (runner service
resumes automatically; Penny comes back with the same disk),
`maintenance` runs the session-watcher check + backup + status.

## Tailscale (recommended remote-access path)

Port 3389 is **never exposed to the public Internet** by this project.
With Tailscale on, Windows Firewall allows 3389 **only from the Tailnet
range `100.64.0.0/10`** — your other devices join the tailnet and connect
to this machine's `100.x` address. Setup:

1. In the Tailscale admin console create an **auth key** for this machine
   (prefer a dedicated key; note its expiry) and store it as the
   `TS_AUTHKEY` GitHub secret. It is passed via environment, never argv/log.
2. Leave `PENNY_TAILSCALE` unset (auto: on when a key exists) or set it
   to `1` to require it. Run `provision`. The summary's live status shows
   the measured `tailscale_ipv4` and backend state — nothing is invented.
3. Restrict further with a Tailscale ACL granting only your devices
   access to this machine on TCP 3389 (example in docs/SECRETS.md).
4. **Disable**: set variable `PENNY_TAILSCALE=0` and run `provision`
   again — setup runs `tailscale down` and reapplies the firewall policy
   (private CIDR only if configured, otherwise no inbound rule).

The 6-hour cycle needs no GitHub schedule: local scheduled tasks on the
machine run the hourly backup and the session watcher (backup at T−30 min,
backup + reboot at T), even if GitHub is unreachable.

## The 8 GB RAM ceiling

1. **Host layer**: workflow's first script step runs `ram-limit.ps1`,
   which refuses to continue if the machine reports more than 8 GB.
2. **Guest layer**: `setup.ps1` asserts again before configuring anything.
3. **Workloads**: WSL2 is pinned (`memory=8GB` in `.wslconfig`) and child
   processes can be confined by a Windows Job Object (`Start-LimitedProcess`).

So run the runner inside a VM with 8 GB assigned when your physical host
has more — the check measures the environment it runs in.

## Backup, rotation, restore

- Hourly scheduled task + watcher backup at T−30 min + on-demand workflow
  `backup`/`rotate` actions.
- Archives (+SHA256 sidecars, manifest) go to `C:\PennyDesk\backups` on
  this machine's persistent disk — or a network/UNC folder you own via
  `BACKUP_REMOTE`. Newest 10 kept by default.
- Restore (manual or after reinstalling the machine) is one command and
  verifies checksums/manifest before writing anything.
- Honest scope: a backup folder on the *same* disk survives reboots and
  job ends, but not loss of that disk/host. Point `BACKUP_REMOTE` at a NAS
  or network share if the host itself must be disposable.
- Details: [docs/BACKUP-RESTORE.md](docs/BACKUP-RESTORE.md).

## Security posture

- NLA **on**; firewall per `scripts/access-policy.ps1` — Tailscale range
  only, or an explicitly private CIDR, or no inbound rule. The built-in
  any-source Remote Desktop firewall group is disabled on every setup
  run, and public CIDRs are refused. Password validated, never shown or
  stored in files; Tailscale key by environment (never argv); the run
  summary is built from *live measured* status (`scripts/status.ps1`),
  and if status cannot be collected the workflow fails instead of
  printing invented details. Workflow permissions `contents: read`.

## Tests

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File tests\Run-Tests.ps1
```

72 assertions: script parsing, RAM ceiling (incl. executing a child under
the Job Object), watcher decisions, secret redaction, backup→restore
round-trip, corruption + zip-slip rejection, retention pruning, and a
full `setup.ps1 -DryRun`.

## Layout

```
.github/workflows/penny-rdp.yml   GitHub Actions workflow (self-hosted only)
scripts/access-policy.ps1         Tailscale/private-CIDR/no-rule decision (refuses public 3389)
scripts/status.ps1                live measured machine status (RAM, service, listener, Tailscale)
scripts/rdp-service.ps1           TermService start/stop control
scripts/setup.ps1                 desktop setup (RDP/NLA/firewall/user/tasks)
scripts/ram-limit.ps1             8 GB ceiling: assert + WSL pin + Job Object
scripts/backup.ps1                archive → persistent folder, manifest+sha256, retention
scripts/restore.ps1               verified, traversal-safe restore
scripts/session-watcher.ps1       T−30 backup / T rotation decisions
scripts/common.ps1                shared helpers (log redaction etc.)
tests/Run-Tests.ps1               test suite (no Pester dependency)
docs/                             SECRETS · BACKUP-RESTORE · GITHUB-LIMITS
```

See [CHANGELOG.md](CHANGELOG.md) for what changed from the original
GitHub-hosted-runner version — and for the revision that removed every
cloud provider.
