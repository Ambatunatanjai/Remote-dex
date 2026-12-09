# Requirements

## GitHub Actions (the whole runtime)

- GitHub-hosted runners only (`ubuntu-latest` by default in
  `.github/workflows/ci.yml`). No RDP machine, no VPS, no cloud
  provider account, no self-hosted runner, no local files.
- Repository secrets/variables: **none required** by the current CI.
  Add a secret only when application code (e.g. a bot) truly needs
  one, and reference it solely via `secrets.*` contexts.

## Per-language (only when that code exists in the repo)

- Node.js 20 (`package.json`; `package-lock.json` enables `npm ci`
  + cache). Baileys/WhatsApp bots fall under this.
- Python 3.12 (any `*.py` files get a syntax check).

## Local development (optional)

- Node 20 and/or Python 3.12 to run the same checks locally.
- Nothing Windows-, RDP-, or Tailscale-specific is required anymore.
