# BWPennyDesk RDP — rebuilt

A Windows RDP desktop (“Penny”) with a hard **8 GB RAM ceiling**, hourly +
pre-expiry **off-VM backups**, and **restore-on-recreate**, driven from
GitHub Actions.

> **Architecture in one paragraph.** GitHub Actions is now only a
> short-lived *control plane*: it authenticates to AWS with OIDC, runs
> Terraform for a few minutes, and exits. The RDP session itself runs on a
> real EC2 Windows VM (8 GiB instance type) that you own. Backups stream to
> an S3 bucket that survives instance replacement, and a fresh VM restores
> the newest backup at first boot. This replaces the original design —
> a 360-minute sleep loop on a GitHub-hosted Windows runner — which used
> CI runners as a free RDP host. See [docs/GITHUB-LIMITS.md](docs/GITHUB-LIMITS.md).

```
GitHub Actions (ubuntu, minutes)          AWS account (yours)
┌─────────────────────────────┐           ┌──────────────────────────────────┐
│ dispatch: provision /       │  OIDC     │ EC2 Windows VM · t3.large · 8GB  │
│  recreate / backup / status │ ────────► │  ├─ RDP :3389 (NLA, your CIDR)   │
│ terraform apply · SSM backup│           │  ├─ setup.ps1 + watcher + hourly │
└─────────────────────────────┘           │  └─ C:\PennyData                 │
                                          │ S3 bucket (persistent)           │
                                          │  ├─ backups/*.zip (+sha256)      │
                                          │  └─ scripts/scripts.zip          │
                                          └──────────────────────────────────┘
```

## Quick start (AWS path)

Prerequisites: an AWS account, a GitHub repo with this code, Terraform ≥1.5
(locally only if you run it by hand — the workflow installs it).

1. Create the Terraform state bucket once (commands in
   [docs/SECRETS.md](docs/SECRETS.md#one-time-aws-setup)).
2. Create the OIDC deployer role trusted from this repo, and set the
   repository **variables** (`AWS_REGION`, `AWS_ROLE_ARN`,
   `TF_STATE_BUCKET`, `OPERATOR_CIDR`, optionally `SESSION_MINUTES`,
   `ENABLE_AUTO_RECREATE=true`) and **secrets** (`RDP_PASSWORD`, optional
   `TS_AUTHKEY`). Full table: [docs/SECRETS.md](docs/SECRETS.md).
3. Run the workflow **Penny RDP (provisioned VM)** with action `provision`
   (set `operator_cidr` input if you didn't set the variable).
4. The run summary shows **IP, port (3389), username, status, RAM cap**.
   The **password is never printed** — it is the `RDP_PASSWORD` secret you
   set (GitHub masks secrets; on the VM it exists only in SSM
   SecureString `/penny-rdp/rdp-password`).
5. Wait a few minutes for first-boot setup, then connect your RDP client to
   `<IP>:3389` as that user. Only your `OPERATOR_CIDR` can reach the port.

Later operations on the same workflow: `status` (re-print connection info),
`backup` (SSM-triggered on-demand backup), `recreate` (backup → replace VM →
restore), `destroy` (terminate VM; S3 backups are kept 90 days).

## The 8 GB RAM ceiling

Enforced at three layers, not printed-and-hoped:

1. **Provisioning**: Terraform only accepts 8 GiB instance types
   (`t3.large` default) and `ram_limit_gb` must equal 8 — a plan
   precondition refuses anything else (`infra/terraform/`).
2. **Guest**: `scripts/setup.ps1` asserts total physical RAM ≤ 8 GB via
   `ram-limit.ps1` and refuses to configure an oversized host.
3. **Workloads**: WSL2 is pinned (`memory=8GB` in `.wslconfig`) and child
   processes can be confined by a Windows Job Object memory limit
   (`Start-LimitedProcess`).

On a self-hosted host: the machine/VM running the desktop must itself have
≤8 GB (e.g. an 8 GB Hyper-V VM) — the guest check enforces exactly that.

## Backup, rotation, restore

- Hourly task + watcher backup at T−30 min + on-demand SSM backup.
- Archives (+SHA256 sidecars, manifest) in S3, newest 10 kept, 90-day lifecycle.
- At the deadline (default 360 min): backup → reboot; the workflow can also
  replace the instance (`-replace`), and the new VM restores the newest
  backup during first boot.
- Details, scope, manual restore commands, and the honest caveat about
  GitHub schedule delays: [docs/BACKUP-RESTORE.md](docs/BACKUP-RESTORE.md).

## Self-hosted path (no AWS)

Same guest scripts on your own Windows server/VM. Steps and env vars:
[docs/GITHUB-LIMITS.md](docs/GITHUB-LIMITS.md#paths-for-other-platforms).
Preview everything first with `setup.ps1 -DryRun`.

## Security posture

- NLA **on** (the original disabled it), firewall scoped to your CIDR at
  both the AWS security group and Windows Firewall, IMDSv2 required.
- Secrets via GitHub Secrets → SSM SecureString only; the Tailscale key is
  passed by environment, never argv; connection info goes to the run
  summary + a git-ignored local file (`connection.json` is git-ignored now —
  the original committed a live IP; `connection.example.json` shows the shape).
- The guest's IAM role can only read its own SSM params and its backup
  prefix — it cannot provision/replace infrastructure.

## Tests

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File tests\Run-Tests.ps1
```

47 assertions: script parsing, RAM ceiling (incl. Job Object execution),
watcher decisions, password/log-redaction rules, backup→restore round-trip,
corruption + zip-slip rejection, retention pruning, and a full
`setup.ps1 -DryRun`. Terraform is checked with `fmt`/`validate` and the
workflow YAML with a parser (see CHANGELOG for what could not be exercised
without real AWS credentials).

## Layout

```
.github/workflows/penny-rdp.yml   control-plane workflow (provision/backup/recreate/…)
infra/terraform/                  AWS VM (8 GiB), SG, IAM, SSM, S3 backups, bootstrap
scripts/setup.ps1                 in-guest desktop setup (RDP/NLA/firewall/user/tasks)
scripts/ram-limit.ps1             8 GB ceiling: assert + WSL pin + Job Object
scripts/backup.ps1                archive → S3/local, manifest+sha256, retention
scripts/restore.ps1               verified, traversal-safe restore
scripts/session-watcher.ps1       T−30 backup / T rotation decisions
scripts/common.ps1                shared helpers (log redaction etc.)
tests/Run-Tests.ps1               test suite (no Pester dependency)
docs/                             SECRETS · BACKUP-RESTORE · GITHUB-LIMITS
```

## What changed from the original (summary)

Full list in [CHANGELOG.md](CHANGELOG.md). Headlines: no RDP on
GitHub-hosted runners, RAM actually enforced, NLA on, firewall scoped,
passwords validated and never shown/committed, Tailscale key out of argv,
hard-coded wallpaper URL removed, live `connection.json` no longer
committed, backups off-VM with restore-on-recreate, and a runnable test suite.
