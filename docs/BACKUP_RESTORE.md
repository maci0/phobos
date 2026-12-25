# Backup and restore

What phobos state survives what, and how to get it back. This document
states the recovery objectives the code can actually meet; it does not
describe infrastructure phobos does not control.

## State inventory

Everything phobos writes lives under one data directory (`-d`, default
`~/printer_data`). There is no external database, queue, or object store.

| State | Location | Durability |
| --- | --- | --- |
| DataStore (users, API key, JWT seeds, history, config records) | `database/moonraker-sql.db` (SQLite, WAL) or per-namespace JSON files in `database/` with `backend: file`; a `[database] path` override replaces the SQLite file location (relative paths resolve against the process working directory; the daemon refuses `[database] path: :memory:` at startup; that ephemeral store exists only for tests and `--dump-api`, which use it in-process and never serve) | SQLite: `journal_mode=WAL`, `synchronous=NORMAL` (a power loss can lose the last committed transactions; backups are the recovery point). File backend: atomic rename + file and directory fsync per namespace write, published `0600` like a backup (same secrets), so a published namespace survives power loss. The DataStore is the only store with an API backup/restore path; everything else below is copied out by the operator or lost. |
| Configuration | `config/moonraker.conf` (+ includes) | Plain files. **Not** covered by database backup. Back up separately. |
| MQTT secrets | `<datadir>/moonraker.secrets` (default; `[secrets] secrets_path` overrides, `~/` expands to `$HOME`) | Plain file holding the broker credentials templates render. Secret-bearing like a backup: **not** covered by database backup. Copy it with `config/`, or a bare-metal restore starts with empty MQTT credentials until it is recreated; nothing regenerates it. |
| Allowed services | `<datadir>/moonraker.asvc` | Plain file listing the services `/machine/services` may restart. **Not** covered by database backup; recopy it or recreate the list after a bare-metal restore. |
| G-code and other uploaded files | file roots (`gcodes/`, `config/`, …) | Plain files. Uploads publish atomically (file fsync + rename + directory fsync) via the file API; moves, copies, creates and deletes fsync the affected directories, so a published entry survives power loss. Files written by other tools on the host get only their own durability. **Not** covered by database backup. |
| Timelapse frames and rendered videos | timelapse `frame_path` / `output_path` (default `/tmp/timelapse/` and `~/timelapse/`, not under the data directory) | Frames are hard-linked into place and the frame/output directories are fsynced (link, duplicate, cleanup-delete, archive publish, and directory-create paths), so a published frame survives power loss on the same filesystem. Frames live on `/tmp` by default and are **lost on reboot**; rendered videos in `output_path` persist. Frames are also deleted at the end of a finished print, so the frame directory only matters mid-print (a weekend-long print interrupted by reboot loses its frames, and with them the video; point `frame_path` at the data directory or another persistent path if that matters). Neither is covered by database backup; `backup-offdevice.sh` bundles finished videos when `output_path` is a `timelapse/` dir under the datadir, but the default `~/timelapse/` needs a separate copy. |
| USB device IDs cache | `misc/usb.ids` under the data directory | Downloaded snapshot published by atomic rename + file/directory fsync; re-downloadable from linux-usb.org, so loss is recoverable. **Not** covered by database backup. |
| Job queue | persisted in the DataStore (`job_queue` namespace) | Covered by database backup; a restored queue resumes from the backed-up state, never from blank. |
| Instance UUID | `<datadir>/.moonraker.uuid` | Minted once and published by atomic rename + file/directory fsync, so a power loss cannot leave an empty/partial file that mints a new UUID (and new webcam uids) on the next start. **Not** covered by database backup; copy it with `config/` (see bare-metal step 3) or webcam uids change after a bare-metal restore. |
| Backups produced by the API | `backup/database/` under the data directory | See below. Same disk as the live database unless the operator copies them out. |
| Tool binaries | `<datadir>/tools/klipper_estimator/` (binary + `default_estimator_cfg.json`) | Installed estimator helper; re-downloadable/rebuildable, so loss is recoverable. **Not** covered by database backup; copying `tools/` wholesale also works but is not required. |
| Spoolman pending usage reports | DataStore `moonraker` namespace, key `spoolman.pending_reports` (unclaimed filament use per spool; active spool id at `spoolman.spool_id`) | Unclaimed pending use is written once per `sync_rate` while Spoolman is unreachable, when a report fails and on shutdown, and reloaded on init, so it is covered by database backup/restore. While Spoolman is connected, use since the last report is only in memory: a crash or power loss drops at most one `sync_rate` interval, a clean shutdown none. An in-flight claim (sent to Spoolman, settle not yet recorded) is deliberately not durable-pending: after a restart its outcome is ambiguous, Spoolman may already have applied it, so it is dropped at-most-once rather than re-sent and double-counted. Bounded to 128 spools. (Older phobos kept this in memory only; the key is absent there.) |
| Local announcement feeds | `<datadir>/development/announcements/<feed>.xml` | Operator-supplied dev feeds read from disk; plain files, **not** covered by database backup. Recopy with `config/` on a bare-metal restore; remote feeds are re-fetchable, local ones exist only here. |

## Objectives

- **RPO (database):** unbounded between manual backups. Phobos takes no
  scheduled backup by itself; the operator (or a client such as Fluidd)
  calls `POST /server/database/backup`. With no backup taken, a lost
  database loses everything written since the last backup, including
  all `authorized_users` records. **Take a backup after changing users
  or authorization settings, and on a schedule appropriate to how much
  history matters.**
- **RPO (config/files):** zero only if the operator copies `config/` and
  file roots elsewhere. Phobos never copies them out.
- **RTO:** minutes on the printer itself if a verified backup was
  copied off `backup/database/` in advance: stop the daemon, restore
  the backup file, start the daemon (see below). No restore has a
  measured time budget beyond backup size / local disk speed; if no
  off-host copy exists, RTO for instance loss is unbounded (the data
  is gone with the disk).
- **Retention:** the 10 newest backups in `backup/database/` are kept;
  older ones are deleted automatically after each successful privileged
  backup and after each successful restore (the pre-restore snapshot is
  pruned only once the restore has succeeded, and that prune never
  deletes the backup being restored or the snapshot). A restore that
  fails validation deletes nothing. Backup *creation* is privileged-only too: the file is a
  plaintext copy of every secret in the store, so a regular
  authenticated user's JWT cannot mint one. The backup and restore
  responses now name what retention deleted (`pruned_backups`,
  normally empty; `prune_failed` when a delete failed) and the prune
  logs at `warn` when it deletes and at `info` when it had to keep
  extra files; the backup itself still succeeds either way, so the
  directory can exceed 10 files until a later prune succeeds; check
  the count with `server.database.list` and heed `prune_failed`, not
  just the backup's success. Retention is by
  backup count on this disk only; copy backups off the printer to
  keep them longer, to survive disk loss, or to keep a point-in-time
  copy an attacker with API access cannot delete. **Retention
  counts every file in `backup/database/`, including copies you place
  there yourself**: a manually copied backup left in that directory
  will be pruned once 10 newer backups exist. Keep long-lived copies
  outside `backup/database/` (or accept they are on the same 10-file
  rotation as API backups). Backup filenames ending in the staging
  suffix `.tmp` are refused with a client error: that suffix marks
  in-flight publish files (hidden from listings, reclaimed by the
  prune), so a backup so named would be acknowledged and then
  silently deleted. Choose any other name.
- **Alerting:** phobos emits no backup-failure alert and no
  missed-schedule signal; a backup that was never taken is silent.
  The operator's scheduler/client must check the backup API result
  (and periodically restore, below); job exit code alone is not proof.
  Note backup and restore are *refused while a print is active*, so a
  schedule that only ever fires mid-print never creates a backup and
  never retries: schedule outside prints. A prune that deleted
  backups, had to skip files, or a directory sync that failed after
  a publish/move/delete is logged on stderr as
  `[<ISO-8601 UTC>] warn: ...` (no `phobos:` prefix); the prune
  outcome is also in the backup/restore response (`pruned_backups` /
  `prune_failed`). Watch stderr for `warn:` lines mentioning
  `database backup` after backup, upload, move, and delete calls.

### Scheduling a backup off-device (example)

Phobos schedules nothing by itself; the operator's scheduler calls the
privileged backup API, checks the *response* (not just the exit code),
copies the artifact off-device under separate credentials, and verifies
the copy. The copy is the step that protects against instance/disk loss
and against the privileged caller deleting local files; a backup left
in `backup/database/` alone protects only against logical corruption.
`examples/backup-offdevice.sh` is that scheduler body as a runnable
script with an explicit `scp` placeholder: set `PHOBOS_API_KEY`,
`PHOBOS_BACKUP_DEST`, and the schedule (outside prints; backup is
refused while printing, so a mid-print-only schedule silently never
backs up; check the response for that refusal). It refuses to run
without both values set, fails non-zero when the API refuses or the
copy/verifier fails (and, after copying, when the response carries
`prune_failed`), uploads via a remote `.incomplete` + rename (a
partial transfer never appears under the final name), and verifies
what arrived off-device; it pulls the off-device copy back and runs
`scripts/verify-backup-restore.sh` on those bytes (set
`PHOBOS_NO_PULLBACK=1` only for hosts where a pull-back is impossible;
that falls back to a remote SHA-256 comparison plus verifying the
local artifact). Verifying only the local original would pass even
if `scp` truncated the transfer. When `PHOBOS_DATADIR` is set it also
copies a files bundle (`config/`, `logs/`, `gcodes/`, `.moonraker.uuid`,
`moonraker.asvc`, the MQTT secrets file when present, and
`development/announcements/` when present, excluding
the live database directory; the API backup is its consistent copy)
so a bare-metal restore is one bundle plus one database backup. A root
missing under `PHOBOS_DATADIR` is warned about and omitted from the
bundle rather than failing the whole backup, except `config/`, whose
absence fails the run before anything ships, since a bundle without it
is not a restore point, and a datadir with none of the bundle members
fails loudly. Set `PHOBOS_SECRETS_FILE` to a `[secrets]` `secrets_path`
override outside the datadir (any name/location; `~` expands) to bundle
it as `secrets-override/<basename>` (fail-loudly if missing; deduped by
resolved path when it is already a covered datadir-root file). Set
`PHOBOS_PASSWORD_FILE` likewise for an `[mqtt] password_file` outside
the datadir (bundled as `password-override/<basename>`, fail-loudly if
missing), and `PHOBOS_TIMELAPSE_OUTPUT_DIR` for a `[timelapse] output_path`
outside the datadir (bundled as `timelapse-output/`, frames excluded,
fail-loudly if missing). A run without `PHOBOS_DATADIR` is
database-only and fails unless `PHOBOS_ALLOW_DB_ONLY=1` is set: its `OK`
line would otherwise read as full coverage while config, gcodes, secrets
and renders stayed on the printer. Any of the three bundle knobs set
without `PHOBOS_DATADIR` also fails before any backup work.
Symlinked bundle roots (Forge-X `config`/`logs`/`gcodes`) are
dereferenced (`tar -h`), so the bundle holds their targets' content,
not dangling host-path symlinks. Every `ssh`/`scp` leg carries
`ConnectTimeout=15`, so a hung backup host fails the run instead of
holding the cron/systemd slot indefinitely (set a job timeout too for
the bulk transfer). The bundle is verified after
upload the same way the database copy is: pulled back (or
checksum-compared under `PHOBOS_NO_PULLBACK=1`) and required to list
as a readable tar holding `config/`, so a truncated `scp` fails the
schedule instead of landing a silently short bundle. The local tar is
checked for `config/` content before upload as well, so a mispointed
`PHOBOS_DATADIR` fails fast with nothing shipped off-device. For a
local-path destination the pulled-back verification copy is taken
from the file that landed at the destination, not the staging
original. A `[timelapse]`
`output_path` kept **under** the datadir (e.g. `output_path: timelapse/`)
is bundled with its finished videos/frame archives (capture
`frame*.jpg` files are excluded); the default `~/timelapse/` outside
the datadir is bundled only with `PHOBOS_TIMELAPSE_OUTPUT_DIR`, or
point `output_path` under the datadir. Wire it to cron or a systemd timer
(`OnCalendar=daily`, `Persistent=true` so a missed run fires at boot,
and check the log: `Persistent` only proves the timer ran, the script's
exit status proves the backup exists and verifies). Authenticate with
the API key over `X-Api-Key` on loopback, or front the daemon with TLS;
the key in a world-readable script is readable by every local user, so
keep the script `0600` (or source the key from a `0600` env file) and
out of process arguments where possible.

## What a database backup guarantees

`POST /server/database/backup` (SQLite backend) writes to a staging
`<name>.tmp` file, runs `PRAGMA integrity_check` on it, fsyncs the file
and its directory, then atomically renames it into place. A power loss
mid-backup leaves the previous backup intact, never a truncated file
presented as good. A backup that cannot be verified or synced is
rejected with an error and no file is published. Repeating a
`filename` that already exists is refused (`InvalidParams`) rather
than silently overwriting that restore point; pick a new name or
delete the old backup first; a deliberate rotation must name a new
file.

The file backend writes its JSON archive the same way (atomic publish +
file and directory fsync), validates every namespace as a JSON object
before publishing (a corrupt live namespace fails the backup and leaves
the previous backup published, rather than archiving an unrestorable
file), and verifies every record on restore before mutating anything.

Backups are **not encrypted**. They contain the same secrets as the live
database (API key, per-user JWT seeds, password hashes). The live
SQLite database file itself is likewise restricted `0600` on open.
Phobos publishes each backup `0600` (owner read/write only) regardless of
umask, but copies you make off-device keep whatever permissions you
give them. Treat `backup/database/` as secret-bearing: restrict
permissions and keep copies private.

A SQLite restore first runs `PRAGMA integrity_check` and
`PRAGMA foreign_key_check` on the attached backup and refuses a corrupt
or referentially inconsistent file before mutating anything; the
operator verifier runs the same two checks, so a backup the daemon
would refuse does not verify clean. The
operator verifier (`scripts/verify-backup-restore.sh`) also
refuses an empty backup (a SQLite store with zero `namespace_store`
rows, or a file archive with zero records): an empty backup is not a
usable restore point; take a fresh one instead. (The daemon itself
still restores an empty backup, because restoring the pre-restore
snapshot of an emptied store is how an accidental restore is undone;
verify such a snapshot with `PHOBOS_VERIFY_ALLOW_EMPTY=1`, which
warns instead of failing; the default refusal is deliberate, since an
empty scheduled backup is almost always a bug, not a restore point.)

## Restore

### Via the API (logical corruption, wrong state)

```
POST /server/database/restore  {"filename": "<backup name>"}
```

Privileged principals only (see Failure domains); refused for regular
users and while printing. Refused with `NotFound` before anything is
snapshotted if `filename` does not name an existing backup file, so a
mistyped restore mints no snapshot and prunes nothing. Before
overwriting anything, phobos snapshots
the current database to `pre-restore-<timestamp>` in the same backup
directory and returns its name as `pre_restore_backup`; if that
snapshot cannot be taken, the restore does not proceed. After a
successful restore the snapshot triggers the same 10-file retention
prune as any backup, with one exception: the prune never deletes the
backup being restored or the pre-restore snapshot, even when they are
the oldest files (the usual case for a restore-the-oldest disaster
recovery). A restore that fails deletes nothing. If you restore the
oldest backup, the prune instead removes the next-oldest files, so
afterwards **copy the
restore source and the pre-restore snapshot out of
`backup/database/` immediately**; they will be pruned by subsequent
backups. To undo a bad restore, restore the `pre_restore_backup` file
the same way. The pre-restore snapshot is the undo path for a bad
restore, but it is a file in the **same directory, on the same disk,
under the same credentials** as the data it protects: an attacker or
fat-finger delete of `backup/database/` removes live database,
backups, and undo copy together. Copy it off-device before trusting
it through an incident.

This replaces `namespace_store` contents in one transaction (SQLite) or
rewrites/deletes per-namespace files (file backend). On SQLite it also
reverts Moonraker's migrated `job_history`, `job_totals` and
`authorized_users` tables to the backup's contents (clearing them when
the backup predates those tables), so post-backup migrated jobs cannot
resurrect after an undo.
The history-table copy names columns on both sides, so a backup from
a Moonraker version whose history tables gained, dropped, or
reordered columns restores into this schema instead of landing
values in the wrong live columns: backup-only columns are dropped
and live-only columns with defaults take them. Before that copy,
restore refuses a backup missing a history-table column the live
read path names, or a live `NOT NULL` column without a default the
copy cannot supply; a backup that would fail those guards fails the
whole restore before anything is mutated. It does not touch
configuration files or uploaded files.

Restart phobos after a restore, with its service or `POST /server/restart`.

### Databases written by Moonraker

phobos opens `moonraker-sql.db` as Moonraker left it. History, totals, webcams, settings
and metadata stay. Moonraker keeps users and the API key in a table of their own. phobos
copies them at the first start on which it has no users itself, and after the restore of a
backup made by Moonraker. Passwords, the API key and sessions stay valid. A user name with
`.`, `/`, `\` or a control character is left out; the log says how many accounts were taken.

The way back is one-sided: Moonraker does not see users, jobs or an API key that phobos
created or changed. phobos keeps them in the `authorized_users` and `history` namespaces,
and Moonraker answers reads of both, password hashes included, to every client it lets in.
Delete those namespaces before you return to Moonraker for good.
Moonraker restarts itself here; phobos does not. Users,
webcams, the job queue and stored announcement feeds are read at
startup, so until the restart the API serves the old ones, and the next
change to any of them writes the old set over the restored records.

### Bare-metal / instance loss (stop, copy, start)

1. Stop phobos (and Moonraker, if it also uses this data directory).
   Never run two daemons against one database.
2. Preserve the current `moonraker-sql.db` together with any `-wal` /
   `-shm` sidecars so the broken state remains inspectable (file
   backend: preserve the whole `database/` directory of
   `<namespace>.json` files instead; see step 3). If
   `[database] path` points elsewhere, preserve that file
   (plus its `-wal`/`-shm`) instead, and restore to that path.
3. Recopy the non-database state **before the first start** of the
   restored daemon: `<datadir>/config/` (incl. any `[secrets]`
   `secrets_path` override file), `<datadir>/.moonraker.uuid`,
   `<datadir>/moonraker.secrets`, `<datadir>/moonraker.asvc`, any
   uploaded file roots you keep (`gcodes/`, `logs/`, …), and
   `<datadir>/development/announcements/` if used. None of them is
   inside a database backup, and nothing regenerates
   `moonraker.secrets`. Order matters: phobos mints a fresh
   `.moonraker.uuid` (and new webcam uids), a default
   `config/moonraker.conf`, and an empty `moonraker.asvc` on first
   start when they are absent; a daemon started before this step
   has already minted replacements, and webhook/UI state then
   diverges from the restored backup it was paired with. The files
   bundle from `backup-offdevice.sh` unpacks to exactly these paths
   (extract it here, not after first start). A `[secrets]`
   `secrets_path` override outside the default datadir globs is in the
   bundle only when `PHOBOS_SECRETS_FILE` was set for the run; extract
   `secrets-override/<basename>` back to the configured `secrets_path`
   (absolute, `~` from the config) before first start; otherwise copy
   that file separately. Likewise extract `password-override/<basename>`
   to the configured `[mqtt] password_file` path and `timelapse-output/`
   to the configured `[timelapse] output_path` before first start. `<datadir>/tools/klipper_estimator/` is
   re-downloadable, so it need not be recopied. Spoolman pending
   usage reports return to the state in the backup (see the state
   inventory).
4. SQLite backend: move any existing `moonraker-sql.db-wal` / `-shm`
   sidecars aside with the preserved database (step 2), then copy the
   chosen backup over `database/moonraker-sql.db` (or over the
   `[database] path` file, if set). A backup produced
   by the API is a checkpointed, standalone file with no WAL/SHM
   sidecars; only a manual live copy of `moonraker-sql.db` needs its
   matching `-wal`/`-shm` copied with it, and only while the daemon is
   stopped (see step 2); a live copy taken while writes are in flight
   can still tear, so prefer the API backup. File backend (`backend: file`, no `.db` file
   exists): there is no file to copy a backup over; instead start
   phobos once **after step 3** so it creates an empty `database/`
   directory, stop it, then restore via the API
   (`POST /server/database/restore`, above) naming the copied-in
   backup file, or unpack the verified archive by hand only as a
   last resort. The API path also takes the pre-restore snapshot and
   validates every record before mutating. (Step 3 having run first
   is what keeps that one seeding start from minting a new UUID or
   default config.)
5. Start phobos. Confirm `klippy_state: "ready"` via `/server/info`,
   then check users, temperatures and files in the UI.

Restoring only the `.db` file while a stale `-wal` from the broken
database remains can resurrect unwanted state or corrupt the restore;
remove or preserve sidecars deliberately, as in step 2.

## Failure domains (accepted risks)

- **RPO/RTO for off-device copies:** the Objectives above state the
  daemon-side bounds; the off-device copies inherit the scheduler's
  bounds. RPO is the interval since the last run that logged `OK`
  (schedule, `ConnectTimeout`, and job timeout together bound how
  stale that can silently get; a missed run is silent in phobos, so
  alert on absence of `OK`, per Alerting above). RTO for instance
  loss is the bare-metal steps above plus transfer time for the
  bundle + API backup at hand; measure that transfer on your link
  and bundle size (`gcodes/`, timelapse videos) and record both next
  to the cron/systemd unit.
- **Same disk:** live database, backups, config and uploaded files all
  live on the printer's storage. Instance/disk loss destroys live data
  and every local backup together. The mitigation is operator copying
  `backup/database/`, `config/` and file roots off-device; phobos has
  no off-device transfer.
- **Same credentials:** deleting a backup, restoring one, and
  compacting the database require a **privileged** principal: the
  shared API key (`_API_KEY_USER_`) or a trusted-IP identity
  (`_TRUSTED_USER_`), the same set that administers accounts and the
  API key. A regular authenticated user's JWT is refused (`Forbidden`)
  for those three operations and for backup *creation* (a plaintext
  copy of all store secrets, so minting one is exfiltration).
  Internal in-process callers carry
  no identity and stay allowed. That narrows, but does not remove,
  the blast radius: a stolen API key or a trusted-IP session can
  still delete every local backup and restore a planted file over
  `authorized_users`. There is no immutability, versioning or
  separate-account copy, and phobos cannot read the secrets inside
  backup files for you; they are `0600`, so other local users cannot,
  but the privileged caller above is the daemon's own user anyway.
  Copy backups off-device under separate credentials to survive
  either.
- **No point-in-time recovery:** restores are whole-database snapshots.
  Hours of logical corruption (bad writes accepted between backups)
  can only be rolled back to the newest backup, losing everything
  since. Backup frequently if that window matters.
- **Bad deploy / schema:** phobos uses a single stable `namespace_store`
  table (there are no versioned migrations in the store), so a previous
  binary reads the same database. Rollback on the file backend means
  restoring a pre-upgrade JSON archive (see Restore). A backup taken
  before an upgrade (stop daemon, copy `.db` + sidecars) is the
  rollback path; see the [Forge-X installation guide](../README.md#roll-back).
  There is no point-in-time recovery between backups: a bad deploy that
  corrupts data for hours is recovered only to the newest backup, losing
  every write since; take a pre-upgrade backup and keep it off-device
  (outside `backup/database/`, per Retention above).

## Verification

Backup success is proven by restore, not by job exit alone. The test
suite round-trips backup → mutate → restore for both backends
(`src/components/database.zig`, `src/store/`). After upgrading, after
changing backup storage, and periodically otherwise, run the sample
restore script against the newest backup; it opens the backup
read-only, runs `integrity_check` (SQLite) or validates every record
(file backend), sample-restores into scratch memory, and checks the
expected namespaces, all without touching the live data directory or
the backup file:

```
scripts/verify-backup-restore.sh \
  ~/printer_data/backup/database/<backup> moonraker authorized_users
```

A non-zero exit means the backup is not a usable restore point (empty,
corrupt, wrong format, or missing a namespace); take a fresh one and
investigate before relying on it. `scripts/check.sh` also runs this
script in CI against freshly fabricated backups of both backends
(plus zero-byte and truncated artifacts it must reject), so a
verifier regression fails the build rather than surfacing during
an incident. Schedule it after every backup you
take off-device (copying is where truncation happens) and after every
upgrade. `backup-offdevice.sh` already runs it on the pulled-back
off-device copy of the database backup; run it by hand against the
newest off-device copies periodically as the drill of record, and
treat a missed schedule the same as a failed backup; if the script
has not logged `OK` within its interval, page on the absence, not
just on a non-zero exit. The script needs Bash and `python3`, so it also runs on the
printer. Before relying on a backup in an incident, also sample
restore the newest backup into a scratch data directory on a stopped
daemon and confirm `/server/info` reports ready with the expected
users/history.
