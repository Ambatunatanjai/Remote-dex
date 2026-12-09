# Why the session runs on a self-hosted runner, not GitHub-hosted

## What the original project did

The original `penny-rdp.yml` ran on `windows-latest` with
`timeout-minutes: 360`, enabled RDP on the hosted runner, published its
Tailscale IP back into the repo, and then sleep-looped ("session alive…")
until GitHub's 6-hour hosted-job limit killed it.

That pattern is not something this project will do, for reasons
independent of intent:

1. **Purpose**: GitHub-hosted runners are allocated for CI/CD work, not
   as general-purpose remote desktops. Holding one open with a sleep
   loop is not a build/test workload.
2. **Limits**: hosted jobs have a max runtime (6 hours) and per-account
   minute quotas. Designing around the maximum — or rotating/chaining
   anything to evade it — circumvents the platform's usage rules. There
   is no keep-alive loop, job chaining, or disguised runtime anywhere
   in this repo.
3. **Ephemerality**: hosted runners are destroyed when the job ends, so
   a "pure GitHub-hosted RDP" cannot persist data or sessions by design.

## The shape used instead (still pure GitHub Actions)

- The **workflow is GitHub Actions**, but `runs-on` is pinned to
  `[self-hosted, Windows, X64]`. Your existing Windows RDP machine
  registers as that runner (installed as a Windows Service); jobs run
  for minutes (provision/status/backup/start/stop/restart/maintenance)
  and exit well inside normal limits, always on that same machine.
- The **machine is the persistent host**: RDP, scheduled backup tasks
  and the session watcher live in Windows, so the session survives
  between jobs and the hourly/T−30 backups happen even if GitHub is down.
- **No cloud provider anywhere**: no AWS/Terraform/S3/SSM (an earlier
  revision used them; they were removed on request). Backups go to a
  folder on the machine's own disk or a network share you own.
- The **6-hour number is a data-safety policy**, not a platform limit:
  watcher backup at T−30, backup + reboot at T. The machine could run
  longer; the cap is kept because the original requirement asked for it.
- If no `self-hosted` Windows/X64 runner is online, jobs simply stay queued. The
  workflow **never falls back to a GitHub-hosted runner** — that
  fallback is exactly the prohibited pattern, so it was removed rather
  than left as a switch.

## Cost/ownership note

A self-hosted runner means the machine, its electricity/bandwidth and
its Windows licensing are yours to provide and to secure (patch it,
scope the RDP firewall to your CIDR as setup does, keep the runner
token private). In exchange there are no per-minute platform quotas on
the session itself — GitHub-hosted minute billing applies only in the
sense that self-hosted runners are not billed per minute by GitHub.
