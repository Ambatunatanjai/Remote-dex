# Backup & restore

## What is backed up

Default scope (`scripts/backup.ps1`):

- `C:\PennyData` — the canonical user-data folder. Put files you care about
  here; it is restored byte-for-byte, including subfolders.
- Additional folders can be added with `PENNY_BACKUP_SOURCES` (semicolon
  separated) or `-SourcePaths` when calling the script.

Each archive records the original absolute path of every source, so restore
returns files to exactly where they came from. Per-file size + SHA256 are
stored in `manifest.json` inside the archive.

## Where backups live (the important part)

Backups are stored **outside the VM**, in S3 (`s3://<bucket>/backups/` by
default, bucket created/managed by Terraform next to the scripts bundle).
The bucket has versioning + SSE, public access blocked, and a lifecycle rule
expiring backups after 90 days. **Terminating the VM does not delete them.**

Each backup is a pair:

- `penny-backup-YYYYMMDD-HHmmss.zip`
- `penny-backup-YYYYMMDD-HHmmss.zip.sha256` (SHA256 sidecar)

Only the newest `PENNY_BACKUP_RETENTION` archives are kept (default 10).

## When backups happen

| Trigger | Mechanism |
|---|---|
| Hourly | Scheduled task `PennyBackupHourly` on the VM runs `backup.ps1`. |
| 30 min before the session deadline | `PennySessionWatcher` (every 5 min) calls backup once, then records `backed_up_at` in `C:\PennyDesk\state\session-state.json`. |
| On demand | Workflow action **backup**, which sends an SSM `RunPowerShellScript` command that refreshes the script bundle and runs `backup.ps1`, then waits for the result. |
| Before recreate/destroy | The same SSM backup runs best-effort; hourly backups are the floor. |

Locked files (open documents, databases) are skipped and reported by name in
the log and in the manifest's `skipped` list; everything else still backs up.

## Restore paths

1. **Automatic on (re)provision**: first-boot bootstrap runs `setup.ps1`,
   then `restore.ps1` for the newest archive. Result: a fresh VM comes up
   with your `C:\PennyData` (and any other recorded sources) already restored.
2. **Reboot rotation**: same disk, so files are already there; the watcher
   just guarantees a fresh off-VM backup exists before rebooting.
3. **Manual**: on the VM,
   ```powershell
   powershell -ExecutionPolicy Bypass -File C:\PennyDesk\scripts\restore.ps1
   # oldest/newest choice:
   powershell -ExecutionPolicy Bypass -File C:\PennyDesk\scripts\restore.ps1 -ArchiveName penny-backup-20260101-120000.zip
   ```

## Integrity guarantees (all-or-nothing)

Restore refuses to write anything if:

- the `.sha256` sidecar doesn't match the archive bytes,
- `manifest.json` is missing or has an unknown format,
- any manifest path is absolute or contains `..` (zip-slip guard),
- any file's size/hash differs from the manifest.

This is covered by the round-trip + corruption tests in `tests/Run-Tests.ps1`.

## The 6-hour cycle, end to end

1. VM boots → setup registers tasks, watcher clock starts (`started_at`).
2. Hourly backups run in the background.
3. At T−30 min the watcher takes a final backup.
4. At T (default 360 min): watcher backs up (if needed) and reboots the VM;
   independently, the scheduled workflow notices the instance age, triggers
   an SSM backup, and runs `terraform apply -replace` to build a **new**
   instance, whose bootstrap restores the newest backup.
5. Old instance replacement is handled by Terraform; its disk is disposable
   by design. Backups in S3 are untouched.

Caveat, honestly: GitHub `schedule:` triggers are best-effort and can be
delayed or dropped under load, so step 4's *replacement* may happen later
than the deadline. Data safety does not depend on it: hourly + T−30 backups
already ran. If you need a hard deadline, run recreate manually from the
workflow dispatch, or drive it from an external scheduler you control.
