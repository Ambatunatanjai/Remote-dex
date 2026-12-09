# Configuration: self-hosted runner, variables & secrets

There is **no cloud provider** in this project. The workflow runs on a
GitHub Actions **self-hosted runner** that you register on your own
Windows machine. That machine is the RDP host, so it must be:

- Windows 10/11 or Windows Server, PowerShell 5.1+, admin rights,
- **at most 8 GB RAM** in the environment the runner sees (run it inside
  an 8 GB VM if the physical host has more),
- left powered on (it's your server now), with an uninterruptible-enough
  connection for your use.

## 1. Register the runner (once, on the Windows machine)

1. On GitHub: repo **Settings → Actions → Runners → New self-hosted runner**,
   choose **Windows**, and follow the download steps on the machine
   (you'll extract the runner package into e.g. `C:\actions-runner`).
2. Configure it with the extra label this workflow requires:

   ```powershell
   cd C:\actions-runner
   .\config.cmd --url https://github.com/<OWNER>/<REPO> --token <TOKEN> --labels penny-rdp
   ```

3. Install as a service so it restarts with the machine (needed for the
   rotation/reboot cycle to come back by itself):

   ```powershell
   .\svc.cmd install
   .\svc.cmd start
   ```

4. In the GitHub UI the runner should show **Idle** with labels
   `self-hosted, Windows, X64, penny-rdp`. The workflow targets exactly
   `[self-hosted, Windows, X64, penny-rdp]` and has **no GitHub-hosted
   fallback on purpose** (docs/GITHUB-LIMITS.md).

> If you previously set AWS/Terraform repository variables from the older
> revision of this project, you can delete them — nothing reads them anymore.

## 2. Repository variables (Settings → Secrets and variables → Actions → Variables)

| Variable | Required | Example | Purpose |
|---|---|---|---|
| `RDP_ALLOWED_CIDR` | recommended | `203.0.113.4/32` | Your current public IP as CIDR; only this source may reach TCP 3389. Can also be given per-run in the `allowed_cidr` dispatch input. Find yours with e.g. `curl ifconfig.me` and add `/32`. |
| `RDP_USER` | no | `penny` | Windows username created by setup. Default `penny`. |
| `PENNY_SESSION_MINUTES` | no | `360` | Rotation deadline in minutes (60–360). Watcher backs up at T−30 and reboots at T. |
| `PENNY_AUTO_ROTATE` | no | `1` | `1` = watcher may reboot the machine at T. Default in the workflow: `1`. |
| `BACKUP_REMOTE` | no | `\\nas\share\penny-backups` | Persistent backup folder (local path or UNC share you own). Default `C:\PennyDesk\backups` on the runner machine's disk. |

## 3. Repository secrets (Settings → Secrets and variables → Actions → Secrets)

| Secret | Required | Notes |
|---|---|---|
| `RDP_PASSWORD` | yes for `provision` | ≥12 chars, mix at least 3 of upper/lower/digit/symbol. Used once by setup to create/reset the RDP account. **Displayed nowhere** — not in logs, not in the run summary, not in files. To connect, use exactly the value you set here. Rotating = change the secret and run `provision` again. |
| `TS_AUTHKEY` | optional | Tailscale auth key, passed to Tailscale via the `TS_AUTHKEY` environment variable (never as a command-line argument). Leave unset to skip Tailscale. |

> GitHub masks secrets in logs (`***`) and this project's scripts
> additionally never echo them. If a value ever appears unmasked in a log
> of this workflow, treat that as a bug and report it.

## 4. Run it

Dispatch **Penny RDP (self-hosted)** → action `provision`. The summary
prints IP, port, username, status and RAM cap. Then connect any RDP
client to `<IP>:3389`.
