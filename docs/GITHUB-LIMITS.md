# Why this is no longer "RDP inside GitHub Actions"

## What the original project did

The original `penny-rdp.yml` ran on `windows-latest` with
`timeout-minutes: 360`, enabled RDP on the runner, published its Tailscale IP
back into the repo, and then sleep-looped ("session alive…") until the job
would be killed at the 6-hour GitHub-hosted job limit.

That pattern has three problems, independent of intent:

1. **Purpose**: GitHub Actions runners are allocated for CI/CD work, not as
   general-purpose always-on remote desktops. Holding a runner open with a
   sleep loop is not a build/test workload.
2. **Limits**: GitHub-hosted jobs have a maximum runtime (6 hours) and
   per-account minute quotas. Designing around the maximum — or anything
   intended to extend/rotate sessions to evade those limits — circumvents
   the platform's usage rules. We do not do that here, and there is no
   mechanism in this repo to disguise runtime, chain jobs, or otherwise
   work around quotas.
3. **Ephemerality & safety**: hosted runners are destroyed after the job,
   so anything not backed up externally is lost; and committing a live
   host/IP + run id into a git repository publishes connection metadata.

## The legal shape used instead

- **GitHub Actions = control plane only.** Jobs run on `ubuntu-latest` for a
  few minutes: authenticate via OIDC, run Terraform, optionally trigger an
  SSM backup command, print the connection summary, exit well inside a
  normal 30-minute timeout.
- **The RDP session lives on infrastructure you own/pay for**: an AWS EC2
  Windows VM provisioned by Terraform (default), or your own Windows
  server/VM with a self-hosted runner if you prefer that topology.
- **The 6-hour number is now a data-safety policy, not a platform limit**:
  watcher backup at T−30 min, rotation/recreate at T. The VM itself could
  run indefinitely if you set `SESSION_MINUTES` higher… except the project
  caps it at 360 by design, per the original requirement. Remove the cap in
  `scripts/setup.ps1` / Terraform only if you understand you are changing
  that policy — nothing in GitHub's rules requires it either way.
- **No quota gaming**: no job chaining, no `timeout-minutes` abuse, no
  keep-alive loops, no hiding activity. The scheduled workflow does a
  minutes-long age check; that's ordinary automation.

## If AWS is not your platform

The in-guest scripts (`scripts/setup.ps1`, `backup.ps1`, `restore.ps1`,
`session-watcher.ps1`, `ram-limit.ps1`) are cloud-neutral. On your own
Windows host/VM (≤8 GB RAM total, or an 8 GB Hyper-V VM on a bigger host):

1. Copy `scripts/` to `C:\PennyDesk\scripts`.
2. Set machine env vars: `RDP_USER`, `RDP_PASSWORD` (secret store, not a
   file), `RDP_ALLOWED_CIDR`, `PENNY_BACKUP_REMOTE` (local path or
   `s3://…`), `PENNY_SESSION_MINUTES`, `PENNY_AUTO_ROTATE`.
3. Run `setup.ps1 -DryRun` to preview, then `setup.ps1` for real.
4. Backups go to the configured remote (use a network/S3 path so they
   survive the host); restore is the same `restore.ps1`.

For Azure/GCP, keep the same guest scripts and swap only the provisioning
layer (`infra/terraform` is AWS-specific by design, not by accident).
