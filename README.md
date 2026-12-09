# Remote-dex — GitHub-hosted CI

All automation in this repository runs on **official GitHub-hosted
runners**. There is no RDP machine, no VPS/cloud provisioning, and no
self-hosted runner anywhere in the current project. (Earlier revisions
built an RDP/self-hosted system; that direction was explicitly
abandoned — see CHANGELOG.md for the history.)

## Current state (audited)

At the time of this pivot, the repository contains **no application
code** — no Node.js bot, no Python code, and no Baileys/WhatsApp code
exists in the tree or in git history (the original reference archive
contained only an RDP workflow and a PowerShell setup script). This
README therefore does not invent a bot. What *is* in place is the
hosted CI that will validate such code the moment it is added, plus
the policy checks that keep every workflow on hosted runners.

## Workflow

`.github/workflows/ci.yml` (the only workflow):

- Triggers: push to `main`, pull requests, manual dispatch.
- Runner: `ubuntu-latest`, **timeout 15 minutes**, `contents: read`
  only, no artifacts uploaded (zero storage usage), superseded PR runs
  are cancelled via concurrency (saves Actions minutes).
- Steps:
  1. Parses every workflow YAML and enforces policy: every job's
     `runs-on` must be a GitHub-hosted label (`ubuntu-latest` /
     `windows-latest` / `macos-latest`) and every job must set
     `timeout-minutes ≤ 30`. A self-hosted label fails CI.
  2. **Node.js** (only if `package.json` exists): Node 20, `npm ci`
     when a lockfile is present (with npm cache), otherwise
     `npm install`; runs `npm test` if a test script exists.
     A Baileys-based bot is just a Node app by this definition —
     its dependencies install like any other, and its test script
     is what CI executes.
  3. **Python** (only if `*.py` files exist): Python 3.12 +
     `compileall` syntax check.

`windows-latest` is intentionally **not** used: no job in this repo
currently needs Windows. Add a Windows job only for code that truly
requires Windows, keeping a short `timeout-minutes`.

## Adding application code later

- Node/Baileys bot: add `package.json` (+ `package-lock.json` for
  reproducible `npm ci`), keep secrets out of the tree (below), and
  CI will install and test it automatically.
- Python: add `.py` files; add `requirements.txt` handling to the
  workflow only when the code actually needs third-party packages.
- Nothing may depend on local files, an RDP machine, or a runner
  registration — a fresh hosted checkout must be sufficient.

## Secrets & variables

**None are currently required** — the repository has no secrets or
variables configured, and CI needs none. Only add secrets the
application itself truly needs (for example a bot token), via
*Settings → Secrets and variables → Actions → Secrets*. Never commit
credentials, session files, or tokens; never print them in logs
(GitHub masks secret values automatically).

## Quota notes

Hosted minutes are the only resource used: one short job per push/PR,
hard-capped at 15 minutes, no artifacts, no scheduled/keep-alive runs,
no job chaining. Please keep it that way.

## Layout

```
.github/workflows/ci.yml   hosted CI (YAML policy + Node/Python checks)
README.md                  this file
REQUIREMENTS.md            what CI needs (nothing local)
CHANGELOG.md               full history, including the RDP era
```

History note: until commit `af5c9b1` this repository was an
RDP/self-hosted-runner project; a later commit briefly re-added AWS
provisioning (`fb318bc`), which was then removed again. The git
history remains available for reference; the working tree is
hosted-CI only.
