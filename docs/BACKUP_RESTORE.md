# Backup and restore

What phobos state survives what, and how to get it back. This document
states the recovery objectives the code can actually meet; it does not
describe infrastructure phobos does not control.

## State inventory

Everything phobos writes lives under one data directory (`-d`, default
`~/printer_data`). There is no external database, queue, or object store.

| State | Location | Durability |
| --- | --- | --- |
| DataStore (users, API key, JWT seeds, history, config records) | `database/moonraker-sql.db` (SQLite, WAL) or per-namespace JSON files with `backend: file` | SQLite: `journal_mode=WAL`, `synchronous=NORMAL` (a power loss can lose the last committed transactions; backups are the recovery point). File backend: atomic rename + file and directory fsync per namespace write, so a published namespace survives power loss. |
| Configuration | `config/moonraker.conf` (+ includes) | Plain files. **Not** covered by database backup. Back up separately. |
| G-code and other uploaded files | file roots (`gcodes/`, `config/`, …) | Plain files. Uploads publish atomically (file fsync + rename + directory fsync) via the file API; moves, copies, creates and deletes fsync the affected directories, so a published entry survives power loss. Files written by other tools on the host get only their own durability. **Not** covered by database backup. |
| Backups produced by the API | `backup/database/` under the data directory | See below. Same disk as the live database unless the operator copies them out. |

## Objectives

- **RPO (database):** unbounded between manual backups. Phobos takes no
  scheduled backup by itself; the operator (or a client such as Fluidd)
  calls `POST /server/database/backup`. With no backup taken, a lost
  database loses everything written since the last backup — including
  all `authorized_users` records. **Take a backup after changing users
  or authorization settings, and on a schedule appropriate to how much
  history matters.**
- **RPO (config/files):** zero only if the operator copies `config/` and
  file roots elsewhere. Phobos never copies them out.
- **RTO:** minutes on the printer itself: stop the daemon, restore the
  backup file, start the daemon (see below). No restore has a measured
  time budget beyond backup size / local disk speed.
- **Retention:** the 10 newest backups in `backup/database/` are kept;
  older ones are deleted automatically after each successful backup
  (including the automatic pre-restore snapshot). Retention is by
  backup count on this disk only — copy backups off the printer to
  keep them longer, to survive disk loss, or to keep a point-in-time
  copy an attacker with API access cannot delete.
- **Alerting:** phobos emits no backup-failure alert and no
  missed-schedule signal; a backup that was never taken is silent.
  The operator's scheduler/client must check the backup API result
  (and periodically restore, below) — job exit code alone is not proof.

## What a database backup guarantees

`POST /server/database/backup` (SQLite backend) writes to a staging
`<name>.tmp` file, runs `PRAGMA integrity_check` on it, fsyncs the file
and its directory, then atomically renames it into place. A power loss
mid-backup leaves the previous backup intact, never a truncated file
presented as good. A backup that cannot be verified or synced is
rejected with an error and no file is published.

The file backend writes its JSON archive the same way (atomic publish +
file and directory fsync) and verifies every record on restore before
mutating anything.

Backups are **not encrypted**. They contain the same secrets as the live
database (API key, per-user JWT seeds, password hashes). Phobos
publishes each backup `0600` (owner read/write only) regardless of
umask, but copies you make off-device keep whatever permissions you
give them. Treat `backup/database/` as secret-bearing: restrict
permissions and keep copies private.

A SQLite restore first runs `PRAGMA integrity_check` on the attached
backup and refuses a corrupt file before mutating anything.

## Restore

### Via the API (logical corruption, wrong state)

```
POST /server/database/restore  {"filename": "<backup name>"}
```

Refused while printing. Before overwriting anything, phobos snapshots
the current database to `pre-restore-<timestamp>` in the same backup
directory and returns its name as `pre_restore_backup`; if that
snapshot cannot be taken, the restore does not proceed. To undo a bad
restore, restore the `pre_restore_backup` file the same way.

This replaces `namespace_store` contents in one transaction (SQLite) or
rewrites/deletes per-namespace files (file backend). On SQLite it also
reverts Moonraker's migrated `job_history`/`job_totals` tables to the
backup's contents (clearing them when the backup predates those
tables), so post-backup migrated jobs cannot resurrect after an undo.
The table copy is by column name across both schemas, so a backup from
a Moonraker version whose history tables gained, dropped, or reordered
columns restores into this schema (newer columns take defaults) instead
of failing the whole restore. It does not touch configuration files or
uploaded files.

### Bare-metal / instance loss (stop, copy, start)

1. Stop phobos (and Moonraker, if it also uses this data directory).
   Never run two daemons against one database.
2. Preserve the current `moonraker-sql.db` together with any `-wal` /
   `-shm` sidecars so the broken state remains inspectable.
3. Copy the chosen backup (and, for a live-copy rollback, its matching
   WAL/SHM files) over `database/moonraker-sql.db`.
4. Start phobos. Confirm `klippy_state: "ready"` via `/server/info`,
   then check users, temperatures and files in the UI.

Restoring only the `.db` file while a stale `-wal` from the broken
database remains can resurrect unwanted state or corrupt the restore;
remove or preserve sidecars deliberately, as in step 2.

## Failure domains — accepted risks

- **Same disk:** live database, backups, config and uploaded files all
  live on the printer's storage. Instance/disk loss destroys live data
  and every local backup together. The mitigation is operator copying
  `backup/database/`, `config/` and file roots off-device; phobos has
  no off-device transfer.
- **Same credentials:** anyone who can call the backup/delete/restore
  API or read the data directory can delete backups. There is no
  immutability, versioning or separate-account copy.
- **No point-in-time recovery:** restores are whole-database snapshots.
  Hours of logical corruption (bad writes accepted between backups)
  can only be rolled back to the newest backup, losing everything
  since. Backup frequently if that window matters.
- **Bad deploy:** a new phobos version writes the same SQLite schema
  (`namespace_store`) and the same Moonraker record encoding, so
  rollback to a previous binary reads the same database. A backup
  taken before an upgrade (stop daemon, copy `.db` + sidecars) is the
  rollback path; see the [Forge-X installation guide](../README.md#roll-back).

## Verification

Backup success is proven by restore, not by job exit alone. The test
suite round-trips backup → mutate → restore for both backends
(`src/components/database.zig`, `src/store/`). After upgrading, after
changing backup storage, and periodically otherwise, restore the
newest backup into a scratch data directory on a stopped daemon and
confirm `/server/info` reports ready with the expected users/history
before relying on it in an incident.
