# Register this Windows RDP machine as a GitHub Actions self-hosted runner (CMD guide)

Goal: **this existing Windows RDP machine** becomes the permanent
GitHub Actions runner for this repository. Everything below uses
**Windows CMD** (run as Administrator) — no PowerShell needed for the
registration itself. No cloud provider is involved anywhere.

> **Honesty rule:** the runner is *not* active until GitHub's UI shows
> it as **Idle**. Until then, workflows with
> `runs-on: [self-hosted, Windows, X64]` will simply stay queued —
> by design there is no GitHub-hosted fallback.

Prerequisites on the RDP machine:

- Windows 10/11 or Windows Server (64-bit), local administrator
- Internet access (github.com, pkgs.tailscale.com)
- This machine is the one you RDP into; its RAM target for this project
  is ≤ 8 GB visible to the runner environment (the workflow checks)

---

## Step 1 — Download the runner

On GitHub, open the official runner download for the exact current
version: **repo → Settings → Actions → Runners → New self-hosted runner**
→ choose **Windows**. GitHub shows the exact versioned download URL and
the exact `config.cmd` command (including a one-time token) for this
repo — copy the version from there. The manual equivalent in an
**Administrator CMD**:

```bat
mkdir C:\actions-runner
cd C:\actions-runner
curl.exe -o actions-runner.zip -L https://github.com/actions/runner/releases/download/v<VERSION>/actions-runner-win-x64-<VERSION>.zip
tar.exe -xf actions-runner.zip
del actions-runner.zip
dir config.cmd svc.cmd run.cmd
```

Replace `<VERSION>` (twice) with the version from the GitHub page above
(e.g. the version in the download command GitHub generates for you).
`curl.exe` and `tar.exe` are built into modern Windows. If the link
404s, your `<VERSION>` does not match a published release — copy the
URL from the GitHub page verbatim instead of guessing.

## Step 2 — Register with a temporary token

Still in the same Administrator CMD. The registration token is
**single-use and expires after 1 hour** — take it from the GitHub page
in Step 1 and type it *only here, on this machine*:

```bat
cd C:\actions-runner
config.cmd --url https://github.com/Ambatunatanjai/Remote-dex --token <TOKEN>
```

- Token printing safety: never paste the token into chat, tickets,
  workflow logs, or this repository. It is only ever typed into this
  local CMD window. If it expires before you run the command, generate
  a new one on the GitHub page (Settings → Actions → Runners → New
  self-hosted runner) and rerun; if a partial `.runner` file was created,
  first run `config.cmd remove --token <NEW-TOKEN>` to clean up.
- Press Enter for the defaults (runner name = computer name,
  runner group = Default, work folder = `_work`).
- **No custom label is needed.** A Windows runner automatically gets
  `self-hosted`, `Windows`, `X64` — exactly what the workflow targets.

## Step 3 — Install as a Windows Service (auto-start after reboot)

```bat
cd C:\actions-runner
svc.cmd install
svc.cmd start
svc.cmd status
sc query state= all | findstr /I actions.runner
```

`svc.cmd install` registers the runner as a Windows Service with
Automatic startup, so after every reboot/restart of this RDP machine
the service starts by itself and the runner reconnects to GitHub.
Confirm the startup type in the `svc.cmd status` output; if it ever
shows Manual, fix it (note the space after `start=` is required):

```bat
sc config "<SERVICE-NAME-FROM-STATUS-OUTPUT>" start= auto
```

## Step 4 — Confirm activation in GitHub (only now it is "active")

Repo **Settings → Actions → Runners**: this runner must show **Idle**
with labels `self-hosted, Windows, X64`. Only then is it active —
do not claim otherwise. (As of the last audit of this repo, zero
runners were registered; the count becomes 1 only after you complete
Steps 1–3 on the actual RDP machine.)

Quick end-to-end test: GitHub → **Actions → Penny RDP (self-hosted) →
Run workflow → action `status`**. The run summary shows *measured*
values from the machine (hostname, RAM, RDP service/listener,
Tailscale). If it stays queued, the runner is not online yet.

## Step 5 — Tailscale: install, autostart, survive reboot

Tailscale gives you private access to this machine (including RDP on
3389 through the Tailnet) without exposing ports to the Internet.

Install (Administrator CMD), then sign in **interactively** (browser
opens; sign in to your tailnet — this avoids putting any auth key on a
command line altogether):

```bat
curl.exe -o %TEMP%\tailscale-setup.exe https://pkgs.tailscale.com/stable/tailscale-setup-latest.exe
%TEMP%\tailscale-setup.exe
"C:\Program Files\Tailscale\tailscale.exe" status
"C:\Program Files\Tailscale\tailscale.exe" ip -4
```

Alternative unattended join with an auth key — only type the key into
this local CMD on your own machine, never into GitHub, chat, or logs
(it will briefly appear in this machine's process list/history):

```bat
"C:\Program Files\Tailscale\tailscale.exe" up --authkey=<AUTH-KEY> --hostname=<NAME>
```

Make sure it restarts automatically with Windows (the installer
normally creates an Automatic service; verify and fix if needed):

```bat
sc query Tailscale
sc config Tailscale start= auto
net start Tailscale
"C:\Program Files\Tailscale\tailscale.exe" status
```

Login state persists across reboots (stored under
`C:\ProgramData\Tailscale`), so no re-login is normally needed. Check
the machine's **key expiry** in the Tailscale admin console
(Machines → this machine → key expiry) — disabling expiry prevents a
surprise re-auth months later.

Reboot test (recommended once): `shutdown /r /t 0`, wait for the
machine to come back, RDP in via its Tailnet IP, then verify in CMD:
`sc query Tailscale`, `tailscale status`, `svc.cmd status` in
`C:\actions-runner`, and the runner showing **Idle** again on GitHub.

## Step 6 — Secrets & variables in GitHub

Repo **Settings → Secrets and variables → Actions**:

**Secrets** (tab *Secrets* → *New repository secret*) — values are
masked by GitHub in all logs and are never printed by this project:

| Secret | Required | Purpose |
|---|---|---|
| `RDP_PASSWORD` | yes, for workflow `provision` | Password for the RDP account setup creates/updates (≥12 chars, ≥3 character classes). Change it here + re-run `provision` to rotate. |
| `TS_AUTHKEY` | only if the *workflow* should join Tailscale | Auth key used by `provision` when this machine is not already signed in. **Not needed** if you signed in interactively in Step 5 — setup detects the existing Tailscale login and uses it without any key. |

**Variables** (tab *Variables*, all optional):

| Variable | Default behaviour |
|---|---|
| `PENNY_TAILSCALE` | unset = auto (on if `TS_AUTHKEY` exists **or** machine already logged in); `1` = require Tailscale; `0` = disable (`tailscale down` on provision) |
| `RDP_ALLOWED_CIDR` | private/LAN CIDR allowed **only when Tailscale is off**; public CIDRs are refused |
| `PENNY_SESSION_MINUTES` | rotation deadline, default 360 |
| `PENNY_AUTO_ROTATE` | `1` (default in workflow) lets the watcher reboot at the deadline |
| `BACKUP_REMOTE` | backup folder path/UNC; default `C:\PennyDesk\backups` |
| `RDP_USER` | RDP account name, default `penny` |

## Step 7 — First workflow run

1. Dispatch **Penny RDP (self-hosted)** → `status` — confirm the runner
   picks it up and the summary shows measured machine state.
2. Dispatch `provision` — creates the RDP account, enforces NLA,
   applies the firewall policy (Tailscale range only when Tailscale is
   on), registers hourly backup + session watcher tasks.
3. Connect: your client device on the same tailnet → RDP to
   `<tailscale-ipv4>:3389`, username from the summary (default
   `penny`), password = your `RDP_PASSWORD` secret value.

## Troubleshooting (CMD)

| Symptom | Check |
|---|---|
| Job queued forever | Runner not Idle in GitHub UI. `svc.cmd status`, `sc query state= all \| findstr /I actions.runner`, internet/DNS to github.com. |
| Service not running after reboot | Re-run Step 3 (`svc.cmd install`); check StartupType with `sc qc "<name>"`; Event Viewer → Windows Logs → Application. |
| Runner logs | `cd C:\actions-runner` → `dir _diag` → open the newest `Runner_*.log` in Notepad. |
| Tailscale gone after reboot | `sc query Tailscale`, `sc config Tailscale start= auto`, `tailscale status`; check key expiry in admin console. |
| RDP unreachable (runner fine) | Workflow `status` summary (measured listener/Tailscale IP). Ensure your client is on the same tailnet; ensure the machine is signed in (`tailscale status`). |
| Remove this runner | `svc.cmd stop` → `svc.cmd uninstall` → `config.cmd remove --token <token-from-UI>` (generate token on the Runners page; never reuse an expired one). |

Related: [SECRETS.md](SECRETS.md) (full variable/secret reference and
the enforced access-policy table), [BACKUP-RESTORE.md](BACKUP-RESTORE.md),
[GITHUB-LIMITS.md](GITHUB-LIMITS.md).
