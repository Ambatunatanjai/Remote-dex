# Backup & restore

## What is backed up

Default scope (`scripts/backup.ps1`):

- `C:\PennyData` — the canonical user-data folder. Put files you care
  about here; it is restored byte-for-byte, including subfolders.
- Additional folders with `PENNY_BACKUP_SOURCES` (semicolon separated,
  machine env) or `-SourcePaths` when calling the script.

Each archive records the original absolute path of every source, so
restore returns files to exactly where they came from. Per-file size +
SHA256 are stored in `manifest.json` inside the archive.

## Where backups live

In a persistent folder **on the runner machine itself**:
`C:\PennyDesk\backups` by default, or any local/UNC path you own via
`BACKUP_REMOTE` / `PENNY_BACKUP_REMOTE` (e.g. a NAS share). This is outside
the workflow workspace, so archives survive job ends, checkouts being
cleaned, and reboots.

Honest scope: a folder on the same disk does **not** survive loss of that
disk or host. If the host must be disposable, point `BACKUP_REMOTE` at a
network folder on another machine you own — no cloud provider involved.

Each backup is a pair:

- `penny-backup-YYYYMMDD-HHmmss.zip`
- `penny-backup-YYYYMMDD-HHmmss.zip.sha256` (SHA256 sidecar)

Only the newest `PENNY_BACKUP_RETENTION` archives are kept (default 10).

## When backups happen

| Trigger | Mechanism |
|---|---|
| Hourly | Scheduled task `PennyBackupHourly` on the machine runs `backup.ps1`. |
| 30 min before the session deadline | `PennySessionWatcher` (every 5 min) backs up once, then records `backed_up_at` in `C:\PennyDesk\state\session-state.json`. |
| On demand | Workflow action `backup` (and `restart`/`maintenance`, which back up first). Short-lived jobs on the same machine. |

Locked files (open documents, databases) are skipped and reported by
name in the log and in the manifest's `skipped` list; everything else
still backs up.

## Restore

Manual, on the machine:

```powershell
powershell -ExecutionPolicy Bypass -File C:\PennyDesk\scripts\restore.ps1
# specific archive instead of the newest:
powershell -ExecutionPolicy Bypass -File C:\PennyDesk\scripts\restore.ps1 -ArchiveName penny-backup-20260101-120000.zip
```

Typical disaster-recovery flow after reinstalling/moving to a new machine:
copy the backup folder over (or point it at the same network share), run
`setup.ps1` via workflow `provision`, then run `restore.ps1` above.

## Integrity guarantees (all-or-nothing)

Restore refuses to write anything if:

- the `.sha256` sidecar doesn't match the archive bytes,
- `manifest.json` is missing or has an unknown format,
- any manifest path is absolute or contains `..` (zip-slip guard),
- any file's size/hash differs from the manifest.

Covered by the round-trip + corruption tests in `tests/Run-Tests.ps1`.

## The 6-hour cycle on one persistent machine

1. `provision` runs setup, registers tasks, starts the watcher clock
   (`started_at` in `C:\PennyDesk\state\session-state.json`).
2. Hourly backups run in the background.
3. At T−30 min the watcher takes a final backup.
4. At T (default 360 min) the watcher backs up (if needed) and reboots
   the machine; the runner service is installed to start with Windows,
   so both the runner and Penny come back by themselves, same disk,
   data intact. The workflow `rotate` action does the same on demand.
5. Nothing depends on GitHub being reachable for timing safety — the
   watcher is a local scheduled task. GitHub is only the control panel.
