# Prerequisites

## Your Windows machine (the Penny host + runner)
- Windows 10/11 or Windows Server, PowerShell 5.1+, local admin rights
- **At most 8 GB RAM** visible to the runner environment — use an 8 GB VM
  if the physical host has more (the workflow's RAM check enforces this)
- The GitHub Actions runner agent installed as a Windows service with
  label `penny-rdp` (registration steps: docs/SECRETS.md)
- Always-on power/network suitable for a server you log into remotely
- A persistent backup folder: the machine's own disk
  (`C:\PennyDesk\backups`, default) or a network/UNC share you own

## GitHub side
- Secret: `RDP_PASSWORD` (optional: `TS_AUTHKEY`)
- Optional variables: `RDP_ALLOWED_CIDR` (private/LAN only),
  `RDP_USER`, `PENNY_TAILSCALE` (`1`/`0`, empty=auto from `TS_AUTHKEY`),
  `PENNY_SESSION_MINUTES`, `PENNY_AUTO_ROTATE`, `BACKUP_REMOTE`
  (full table: docs/SECRETS.md)
- No cloud provider account, no Terraform, no AWS anything

## Optional
- Tailscale: a tailnet + auth key (`TS_AUTHKEY` secret) to reach the
  machine without exposing 3389, or rely on the CIDR-scoped firewall rule

## Local development
- PowerShell 5.1+ to run `tests/Run-Tests.ps1` (78 assertions, no Pester needed)
