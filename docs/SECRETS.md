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
| `RDP_ALLOWED_CIDR` | only without Tailscale | `192.168.1.0/24` | Private/LAN CIDR allowed to reach TCP 3389 **only when Tailscale is off**. Public CIDRs are refused by the access policy. Can also be given per-run in the `allowed_cidr` input. Ignored while Tailscale is on. |
| `PENNY_TAILSCALE` | no | `1` | Tailscale toggle: empty = auto (on iff `TS_AUTHKEY` secret exists), `1` = require Tailscale (provision fails without a key), `0` = disabled (setup runs `tailscale down` and reapplies firewall policy). |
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

## 4. Tailscale configuration

Tailscale is the recommended (and default when configured) way to reach
RDP: port 3389 is then reachable **only from Tailnet addresses**
(`100.64.0.0/10`), never from the public Internet.

1. In the [Tailscale admin console](https://login.tailscale.com/admin/settings/keys)
   generate an **auth key** for this machine. Prefer a dedicated,
   short-lived key and rotate it by updating the secret + re-running
   `provision`. Store it only as the `TS_AUTHKEY` repository secret —
   never commit it, never put it in a variable.
2. Enable: leave `PENNY_TAILSCALE` unset (auto-on with a key present) or
   set it to `1`. Run `provision`. Setup installs Tailscale if missing,
   joins with `tailscale up` (key via the `TS_AUTHKEY` environment
   variable, never argv), then applies the firewall rule for
   `100.64.0.0/10` only. The workflow's **live status** summary shows the
   measured backend state and this machine's Tailnet IPv4.
3. Lock it down further in your tailnet ACL/policy so only your devices
   may reach this machine on 3389, e.g.:

   ```json
   {
     "grants": [
       { "src": ["autogroup:member"], "dst": ["<this-machine>", "3389"] }
     ]
   }
   ```

   (Use the machine's tag/name in place of `<this-machine>` per your
   policy style.)
4. Disable: set `PENNY_TAILSCALE=0`, optionally set a private
   `RDP_ALLOWED_CIDR` for same-LAN access, and run `provision` again.
   Setup runs `tailscale down` and removes the Tailscale firewall rule.
   With neither Tailscale nor a private CIDR, setup creates **no**
   inbound 3389 rule at all (console-only access).
5. Troubleshooting: run workflow `status` — it prints measured
   `tailscale_enabled_configured`, backend state, IPv4 and any
   configuration error. Nothing about Tailscale is taken from memory or
   files written at provision time alone.

Firewall behaviour by mode (enforced by `scripts/access-policy.ps1`,
unit-tested):

| Mode | Enabled when | Inbound 3389 allowed from |
|---|---|---|
| `tailscale` | key present and toggle not `0` (or toggle `1`) | `100.64.0.0/10` only |
| `private-cidr` | Tailscale off and a private CIDR configured | that CIDR only |
| `none` | neither of the above | nobody (no rule created) |

The built-in Windows "Remote Desktop" firewall group (any source) is
disabled on every setup run and is never re-enabled as a fallback.

## 5. Run it

Dispatch **Penny RDP (self-hosted)** → action `provision`. The summary
prints IP, port, username, status and RAM cap. Then connect any RDP
client to `<IP>:3389`.
