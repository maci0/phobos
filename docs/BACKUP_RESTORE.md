# Backup and restore

State inventory, backup contents, and recovery procedures for phobos (excludes external components).

## State inventory

All state lives in the `-d` data directory (typically `~/printer_data`), with no external DB, queue, or object store; only timelapse frames and videos default outside it. Only the database can be backed up/restored via API; back up everything else yourself.

| State | Location | In DB backup? |
| --- | --- | --- |
| Database (users, API key, JWT seeds, history, config records) | `database/` | yes |
| Job queue | database, namespace `job_queue` | yes |
| Unreported Spoolman usage | database, namespace `moonraker` | yes |
| Config | `config/moonraker.conf` + includes | no |
| MQTT secrets | `moonraker.secrets` | no |
| Allowed services | `moonraker.asvc` | no |
| Instance UUID | `.moonraker.uuid` | no |
| Uploaded files (G-code, config, etc.) | file roots (`gcodes/`, `config/`, …) | no |
| Local announcement feeds | `development/announcements/<feed>.xml` | no |
| Timelapse frames | `/tmp/timelapse/` (`frame_path`) | no |
| Rendered timelapse videos | `~/timelapse/` (`output_path`) | no |
| USB device IDs | `misc/usb.ids` | no (redownloadable) |
| Klipper estimator | `tools/klipper_estimator/` | no (redownloadable) |
| API backups | `backup/database/` | no |

### Database

- **SQLite** (default): `database/moonraker-sql.db` with `journal_mode=WAL`, `synchronous=NORMAL` (power loss may lose last committed transactions; backups are the recovery point).
- **File backend** (`backend: file`): one `0600` JSON file per namespace in `database/`, written via temp file -> fsync -> atomic rename -> dir fsync (power-loss durable).
- `[database] path` relocates the SQLite file (relative paths resolve from CWD). `:memory:` is rejected at startup (reserved for in-process tests and `--dump-api`).
- Restored job queues resume from the backup state (never blank).

### Spoolman usage

Unreported filament usage is stored at `spoolman.pending_reports` (<=128 spools) and active spool at `spoolman.spool_id`, loaded at startup and persisted every `sync_rate` while unreachable, on failed report, and on shutdown. While connected, usage since the last report is in-memory only (crash/power loss drops <=1 `sync_rate`; clean shutdown drops none). In-flight unconfirmed reports are not persisted so restarts do not double-count. Older versions kept pending usage in memory only.

### Files next to the database

- **MQTT secrets**: moved via `[secrets] secrets_path` (`~/` = `$HOME`). Protect and copy with `config/`; never recreated (missing -> empty credentials).
- **`moonraker.asvc`**: allowed services for `/machine/services`; restore or recreate on bare-metal restore.
- **`.moonraker.uuid`**: created once via fsync + atomic rename + dir fsync. Copy with `config/` so webcam UIDs do not change.
- **File API**: uploads publish via fsync + atomic rename + dir fsync; move/copy/create/delete fsync affected dirs. External writers have only their own durability.
- **Local announcement feeds**: user-supplied only; remote feeds refetch.
- **`misc/usb.ids`** (linux-usb.org) and **`tools/klipper_estimator/`** (`default_estimator_cfg.json`): optional to copy; redownloadable.
- **API backups**: live on the same disk until copied off-device.

### Timelapse

Frames default to `/tmp` (**lost on reboot**) and are deleted after finished prints; point `frame_path` to persistent storage if reboot-interrupted prints matter. Frames are hard-linked into place with frame/output dir fsyncs on link, duplicate, delete, archive publish, and dir creation (durable on persistent FS).

Rendered videos in `output_path` persist. `backup-offdevice.sh` includes `timelapse/` inside the data dir; default `~/timelapse/` needs a separate copy (or `PHOBOS_TIMELAPSE_OUTPUT_DIR`).

## Objectives

### How much you can lose

No built-in scheduler; backups run only on `POST /server/database/backup`. Disk loss loses everything since the last backup (including `authorized_users` if never backed up). **Back up after user/auth changes and on a schedule matching your history tolerance.** Copy `config/` and file roots separately.

### How long a restore takes

Minutes with a verified backup (stop -> restore -> start); exact duration depends on backup size and disk speed. Without an off-device copy, disk loss is permanent.

### How long backups are kept

Retains the 10 newest files in `backup/database/`, pruning older ones after every successful backup or restore (failed restores prune nothing; post-restore pruning never removes the restored backup or pre-restore snapshot).

**Every file in `backup/database/` counts toward the 10-file limit, including manual copies.** Store long-lived copies outside this directory and off-device.

Backup/restore responses list deletions in `pruned_backups` and set `prune_failed` if pruning failed (backup still succeeds, leaving >10 files until later pruning succeeds). Check `prune_failed` and `server.database.list`.

Names ending in `.tmp` are rejected (reserved for in-progress writes, hidden from listings, cleaned up). Backups require a privileged caller (plaintext secrets; regular JWT rejected — see [Failure domains](#failure-domains-accepted-risks)).

### How you notice a failure

No built-in alerts; monitor API responses and periodically test restores (job exit code alone is insufficient).

**Backup and restore are refused while printing**; schedule outside prints.

Stderr emits `<ISO-8601 UTC> warn: ...` (no `phobos:` prefix) on pruned backups, prune/check failures, and backup-dir sync failures; watch for `warn:` lines mentioning `backup`.

### Scheduling a backup off-device (example)

[`examples/backup-offdevice.sh`](../examples/backup-offdevice.sh) requests a backup, checks the response, copies off-device, and verifies the copy (protects against disk loss and API-key deletion). Requires `PHOBOS_API_KEY` (or `PHOBOS_API_KEY_FILE`) and `PHOBOS_BACKUP_DEST` (all options documented at top of script).

Fails if:
- phobos refuses the backup (e.g. active print),
- transfer or verification fails,
- response has `prune_failed` (copy completes first, then reports error).

Verification pulls the remote DB back and runs `scripts/verify-backup-restore.sh` (detects truncated transfers). Set `PHOBOS_NO_PULLBACK=1` only on write-only remotes (falls back to SHA-256 comparison + local verification). Remote uploads write `*.incomplete` then rename; local destinations verify the arrival file directly.

#### The files bundle

Set `PHOBOS_DATADIR` to also archive companion files into one tar bundle (`tar -h` follows symlinks, needed for Forge-X `config`/`logs`/`gcodes`):
- `config/`, `logs/`, `gcodes/`
- `.moonraker.uuid`, `moonraker.asvc`, MQTT secrets file
- `development/announcements/`, `misc/`
- `timelapse/` (finished videos and frame archives, excluding `frame*.jpg`)

Excludes live DB (API backup is the consistent copy). `config/` is mandatory (missing aborts before bundle upload, after DB upload); other missing paths are skipped (warnings emitted except for `moonraker.asvc`, MQTT secrets, `timelapse/`). Post-upload verification checks tar readability and `config/` presence.

External-path overrides (fail if missing or if `PHOBOS_DATADIR` is unset):

| Setting | Source | Bundle path |
| --- | --- | --- |
| `PHOBOS_SECRETS_FILE` | `[secrets] secrets_path` (`~` allowed) | `secrets-override/<basename>` |
| `PHOBOS_PASSWORD_FILE` | `[mqtt] password_file` | `password-override/<basename>` |
| `PHOBOS_TIMELAPSE_OUTPUT_DIR` | `[timelapse] output_path` | `timelapse-output/` (no frames) |

Deduplicates secrets already inside the bundle. Without `PHOBOS_DATADIR`, the script fails unless `PHOBOS_ALLOW_DB_ONLY=1` (prevents misleading `OK`).

#### Running it on a schedule

Use cron or a systemd timer (`OnCalendar=daily`, `Persistent=true`); script exit status (not timer activation) proves backup integrity. `ssh`/`scp` use `ConnectTimeout=15`; wrap the whole job in a timeout (transfers are unbounded). Send `X-Api-Key` only over loopback or TLS proxy; set script/key-file mode `0600` and avoid passing keys in process arguments.

## What a database backup guarantees

`POST /server/database/backup` writes `<name>.tmp`, verifies it, fsyncs file and dir, then atomically renames. Power loss leaves prior backups intact; check/sync failure returns an error and publishes nothing. Existing `filename` returns `InvalidParams` (pick a new name or delete first).

- **Backup check**: SQLite runs `PRAGMA integrity_check`; file backend validates every namespace is a JSON object.
- **Restore pre-check**: SQLite runs `PRAGMA integrity_check` and `PRAGMA foreign_key_check` (matching `scripts/verify-backup-restore.sh`); file backend validates every record.
- **Permissions**: backups are **unencrypted** and hold all DB secrets (API key, JWT seeds, password hashes). Created `0600` regardless of umask; live SQLite file is also `0600`. Secure `backup/database/` and remote copies.
- **Empty backups** (no `namespace_store` rows / no records): rejected by verification script by default (`PHOBOS_VERIFY_ALLOW_EMPTY=1` downgrades to warning), but accepted by phobos restore to undo an accidental restore into an empty DB.

## Restore

### Via the API (logical corruption, wrong state)

```
POST /server/database/restore  {"filename": "<backup name>"}
```

Requires privileged caller and no active print. Missing `filename` fails before creating snapshots or pruning.

Saves current DB to `pre-restore-<timestamp>` (returned as `pre_restore_backup`) before overwriting; aborts if snapshot fails. Undo by restoring `pre_restore_backup`.

**Restart phobos after restore** (via service or `POST /server/restart`). Unlike Moonraker, phobos does not self-restart; users, webcams, job queue, and stored announcement feeds load at startup, so skipping restart serves stale state and overwrites restored records on the next mutation.

Post-restore pruning retains 10 newest files, sparing the restored backup and pre-restore snapshot (pruning next-oldest instead); subsequent backups can prune them, so **copy both out of `backup/database/` immediately** if restoring an old backup. The snapshot shares disk and credentials with live data; copy off-device before relying on it.

#### What a restore changes

SQLite replaces `namespace_store` in one transaction and restores Moonraker tables (`job_history`, `job_totals`, `authorized_users`), clearing them if absent from an older backup. File backend rewrites/deletes namespace files. Config and uploaded files are untouched.

History tables copy by column name (extra backup columns dropped; missing live columns take defaults). Restore aborts cleanly if the backup lacks a column phobos reads or a live `NOT NULL` column without default.

### Databases written by Moonraker

phobos opens Moonraker's `moonraker-sql.db` directly (preserving history, totals, webcams, settings, metadata) and migrates Moonraker's users and API key on first start (when phobos has no users) and after restoring a Moonraker backup (preserving passwords, API key, sessions; skipping names with `.`, `/`, `\`, or control chars and logging count). Releases <=v0.13.2 did not migrate them.

One-way only: Moonraker ignores users/jobs/API keys written by phobos in `authorized_users` and `history` namespaces, and serves reads of both (including password hashes) to allowed clients. Delete those namespaces before switching back to Moonraker permanently.

### Bare-metal / instance loss (stop, copy, start)

1. Stop phobos (and Moonraker if sharing the datadir). Never run two servers on one DB.
2. Preserve old state: SQLite -> move `moonraker-sql.db` (or `[database] path`) with `-wal`/`-shm`; file backend -> preserve `database/`.
3. Restore companion files **before first start**:
   - `<datadir>/config/`, `.moonraker.uuid`, `moonraker.secrets` (never recreated), `moonraker.asvc`, file roots (`gcodes/`, `logs/`), optional `development/announcements/`.
   - External overrides from bundle (or separate copies): `secrets-override/<basename>` -> `[secrets] secrets_path`, `password-override/<basename>` -> `[mqtt] password_file`, `timelapse-output/` -> `[timelapse] output_path`.
   - Order matters: missing `.moonraker.uuid` generates a new UUID and breaks webcam UIDs; missing `config/moonraker.conf` blocks startup; missing `moonraker.asvc` falls back to built-in list. `tools/klipper_estimator/` redownloads.
4. Restore database:
   - SQLite: copy API backup to `database/moonraker-sql.db` (or `[database] path`); ensure no stale `-wal`/`-shm` remains.
   - File backend: start phobos once **after step 3** to create empty `database/`, place backup in `backup/database/`, restore via `POST /server/database/restore` (validates records + snapshots; unpack manually only as last resort), then stop phobos.
5. Start phobos; verify `/server/info` (`klippy_state: "ready"`), users, temperatures, and files.

Prefer API backups (single consistent file without `-wal`/`-shm`). Manual live SQLite copies require stopping phobos first and copying matching `-wal`/`-shm`. Unreported Spoolman usage reverts to the backup state.

## Failure domains (accepted risks)

### Same disk

DB, backups, config, and uploads share printer storage; copy `backup/database/`, `config/`, and file roots off-device.

### Same credentials

Backup create/delete/restore and DB compaction require a **privileged** caller: shared API key (`_API_KEY_USER_`) or trusted IP (`_TRUSTED_USER_`); regular JWT gets `Forbidden`; in-process calls are allowed. A compromised API key or trusted client can still delete all local backups or overwrite `authorized_users` (`0600` blocks only other local OS users). Store off-device backups under separate credentials.

### No point-in-time recovery

Restore reverts the entire DB to one backup snapshot; increase backup frequency to shrink potential loss.

### Upgrades and rollback

`namespace_store` has no versioned migrations, so older phobos versions read the same DB. To recover from upgrade-induced corruption, restore a pre-upgrade off-device backup (SQLite `.db`+`-wal`/`-shm` or API backup; file backend JSON archive). See [Forge-X rollback](../README.md#roll-back).

### Copies on another machine

Recovery point equals the last scheduler run logging `OK`; alert on missing `OK`. Freshness depends on schedule, `ConnectTimeout`, and job timeout. Recovery time equals bare-metal steps plus transfer of bundle (`gcodes/`, timelapse videos) and DB; measure and record beside the timer unit.

## Verification

Only a restore proves usability. Test read-only without touching live data:

```sh
scripts/verify-backup-restore.sh \
  ~/printer_data/backup/database/<backup> moonraker authorized_users
```

Runs `PRAGMA integrity_check` + `PRAGMA foreign_key_check` (SQLite) or full record validation (file backend), restores a sample into scratch memory, and asserts requested namespaces exist. Non-zero exit means empty, corrupt, wrong format, or missing namespace — do not rely on it.

Requires only Bash and `python3` (runs on printer). Run after every off-device copy (`backup-offdevice.sh` runs it on pullback), after upgrades or storage changes, and periodically on the latest off-device copy. Treat missed runs as failures. Periodically perform a full scratch-datadir startup drill and check `/server/info`, users, and history.

Unit tests cover backup/mutate/restore for both backends (`src/components/database.zig`, `src/store/`). `scripts/check.sh` exercises `verify-backup-restore.sh` in CI on valid, empty, and truncated backups of both backends.
