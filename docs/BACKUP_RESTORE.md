# Backup and restore

This guide lists what phobos stores, what a database backup contains, and how to
get your data back. It covers phobos itself and nothing outside its control.

## State inventory

phobos keeps its state in one data directory, the one you pass with `-d`, usually
`~/printer_data`. There is no external database, queue, or object store. Only
timelapse frames and videos are outside it by default.

The database is the only store that you can back up and restore through the API.
Copy everything else yourself, or it is lost with the disk.

| State | Location | In a database backup? |
| --- | --- | --- |
| Database: users, API key, JWT seeds, history, config records | `database/` | yes |
| Job queue | database, namespace `job_queue` | yes |
| Spoolman usage not yet reported | database, namespace `moonraker` | yes |
| Configuration | `config/moonraker.conf` and its includes | no |
| MQTT secrets | `moonraker.secrets` | no |
| Allowed services | `moonraker.asvc` | no |
| Instance UUID | `.moonraker.uuid` | no |
| G-code and other uploaded files | file roots (`gcodes/`, `config/` and others) | no |
| Local announcement feeds | `development/announcements/<feed>.xml` | no |
| Timelapse frames | `/tmp/timelapse/` (`frame_path`) | no |
| Rendered timelapse videos | `~/timelapse/` (`output_path`) | no |
| USB device IDs | `misc/usb.ids` | no, can be downloaded again |
| Klipper estimator | `tools/klipper_estimator/` | no, can be downloaded again |
| Backups made through the API | `backup/database/` | no |

### Database

With SQLite, the default, the database is the file `database/moonraker-sql.db`. It
runs with `journal_mode=WAL` and `synchronous=NORMAL`, so a power loss can lose the
last committed transactions. Backups are the recovery point.

With `backend: file`, each namespace is a JSON file in `database/`. Every write goes
to a new file that replaces the old one by an atomic rename, with an fsync of the file
and the directory. A published namespace survives a power loss. The files have mode
`0600`, like a backup, because they hold the same secrets.

`[database] path` moves the SQLite file. A relative path starts at the working
directory of the process. phobos refuses `[database] path: :memory:` at startup. That
kind of store exists only for tests and `--dump-api`, which use it inside the process
and never serve it.

A restored job queue continues from the state in the backup and is never blank.

### Spoolman usage

Filament use that Spoolman has not received is stored under the key
`spoolman.pending_reports`, one entry per spool and at most 128 spools. The active
spool is stored at `spoolman.spool_id`. phobos reads both at startup. It writes the
pending use once per `sync_rate` while Spoolman is unreachable, when a report fails,
and on shutdown.

While Spoolman is connected, the use since the last report is only in memory. A crash
or power loss drops at most one `sync_rate` interval, and a clean shutdown drops
nothing.

A report that was sent but not yet confirmed is not stored as pending. After a restart
phobos cannot know whether Spoolman counted it, so it is dropped and not sent a second
time. Older versions of phobos kept pending use in memory only and do not have the key.

### Files next to the database

The MQTT secrets file holds the broker credentials that templates use. `[secrets]
secrets_path` can move it, and `~/` in that path means `$HOME`. Protect it like a
backup and copy it together with `config/`. Nothing creates it again: without it, a
new installation starts with empty MQTT credentials.

`moonraker.asvc` lists the services that `/machine/services` may restart. Copy it back
or write the list again after a bare-metal restore.

`.moonraker.uuid` is created once, by an atomic rename with an fsync of the file and
the directory. A power loss therefore cannot leave a broken file that leads to a new
UUID at the next start. Copy it with `config/`. Without it, the webcam uids change
after a bare-metal restore.

Uploads through the file API are published atomically: fsync of the file, rename,
fsync of the directory. Move, copy, create and delete fsync the directories that they
change. A published entry survives a power loss. Files that other programs write get
only the durability that those programs give them.

Local announcement feeds are files that you supply, and they exist only here. Remote
feeds can be fetched again.

`misc/usb.ids` is a download from linux-usb.org, and `tools/klipper_estimator/` holds
the installed estimator with `default_estimator_cfg.json`. You can copy `tools/` as a
whole, but you do not have to.

Backups made through the API are on the same disk as the live database until you copy
them somewhere else.

### Timelapse

Frames are on `/tmp` by default and are **lost on reboot**. They are also deleted at
the end of a finished print, so they matter only during a print. If a reboot
interrupts a long print, its frames are lost, and the video with them. Point
`frame_path` at the data directory or another persistent path if that matters to you.

Frames are hard-linked into place, and phobos fsyncs the frame and output directories
whenever it links, duplicates or deletes a frame, publishes an archive, or creates a
directory. On a persistent filesystem a published frame survives a power loss.

Rendered videos in `output_path` persist. `backup-offdevice.sh` copies finished videos
when `output_path` is a `timelapse/` directory in the data directory. The default
`~/timelapse/` needs a separate copy.

## Objectives

### How much you can lose

phobos makes no scheduled backups. A backup happens when you, or a client such as
Fluidd, call `POST /server/database/backup`. When the database is lost, everything
written since the last backup is lost, including all `authorized_users` records if
there was no backup. **Make a backup after you change users or authorization settings,
and on a schedule that fits how much your history matters.**

Configuration and uploaded files are safe only if you copy `config/` and the file
roots to another place. phobos never copies them.

### How long a restore takes

With a checked backup at hand, a restore on the printer takes minutes: stop phobos,
restore the file, start phobos. No time was measured beyond that; it depends on the
size of the backup and the speed of the disk. Without a copy on another machine, a lost
disk means lost data.

### How long backups are kept

phobos keeps the 10 newest files in `backup/database/`. It deletes older ones after
every successful backup and every successful restore. A restore that fails deletes
nothing. The deletion after a restore never removes the backup that was restored or
the snapshot that phobos took before it.

**Every file in `backup/database/` counts, also copies that you put there yourself.**
Keep long-lived copies outside this directory. A copy on another machine also survives
a lost disk and an attacker who can delete files through the API.

The responses to backup and restore name the deleted files in `pruned_backups`, which
is normally empty, and set `prune_failed` when a deletion failed. The backup itself
still succeeds in that case, so the directory can hold more than 10 files until a
later deletion works. Read `prune_failed` and not only the success of the backup, and
check the number of files with `server.database.list`.

A file name that ends in `.tmp` is refused with a client error. phobos uses that ending
for files that it is still writing, hides them from listings, and removes leftovers.

Making a backup needs a privileged caller, because the file contains every secret of
the database in plain text. The JWT of a regular user is not enough. See
[Failure domains](#failure-domains-accepted-risks).

### How you notice a failure

phobos sends no alert when a backup fails or when none was made. Your scheduler or
client must read the response of the API, and you should try a restore from time to
time. The exit code of a job is not proof.

**Backup and restore are refused while a print is active.** A schedule that only ever
runs during prints never makes a backup and never retries. Schedule it outside prints.

phobos also writes a line to stderr, as `<ISO-8601 UTC> warn: ...` without the prefix
`phobos:`, when it deleted old backups, when it could not check or delete one, and when
the backup directory could not be synced. After making or deleting backups, look for
`warn:` lines that mention `backup`.

### Scheduling a backup off-device (example)

[`examples/backup-offdevice.sh`](../examples/backup-offdevice.sh) is an example for
your own scheduler. It asks phobos for a backup, checks the response, copies the file
to another machine, and checks the copy. That copy protects you when the disk is lost
or when somebody with the API key deletes local files. A backup that stays in
`backup/database/` helps only when the data itself was damaged.

The script needs the API key, in `PHOBOS_API_KEY` or in a file named by
`PHOBOS_API_KEY_FILE`, and the destination in `PHOBOS_BACKUP_DEST`. It does not run
without them. All settings are described at the top of the script.

The script ends with an error in these cases:

- phobos refuses the backup, for example during a print
- the copy or its check fails
- the response has `prune_failed`; the backup is copied before the script reports this

To check the database copy, the script fetches it back and runs
`scripts/verify-backup-restore.sh` on it. A check of the local file alone would not
notice a transfer that was cut short. Set `PHOBOS_NO_PULLBACK=1` only for a host from
which you cannot fetch files. The script then compares SHA-256 sums and checks the
local file. Uploads to a remote host use a name that ends in `.incomplete` and are
renamed at the end, so a partial file never has the final name. For a destination on
the same machine, the script checks the file that arrived there.

#### The files bundle

Set `PHOBOS_DATADIR` to copy the other files too, as one tar file. A bare-metal restore
then needs one bundle and one database backup. The bundle contains, as far as they
exist:

- `config/`, `logs/` and `gcodes/`
- `.moonraker.uuid`, `moonraker.asvc` and the MQTT secrets file
- `development/announcements/` and `misc/`
- `timelapse/` with finished videos and frame archives, without the single
  `frame*.jpg` files

The live database is left out, because the API backup is its consistent copy. Links
are followed (`tar -h`), because Forge-X keeps `config`, `logs` and `gcodes` elsewhere.

`config/` must exist. Without it the run fails before the bundle is uploaded; the
database copy is already there by then. Anything else that is missing is left out. The
script warns about that, except for `moonraker.asvc`, the MQTT secrets file and
`timelapse/`. After the upload it checks the bundle like the database copy, and the
bundle must be a readable tar file that contains `config/`.

Three settings add files from outside the data directory. The run fails when a named
file or directory does not exist, or when one of them is set without `PHOBOS_DATADIR`.

| Setting | For | Stored as |
| --- | --- | --- |
| `PHOBOS_SECRETS_FILE` | `[secrets] secrets_path`, any name or place, `~` allowed | `secrets-override/<basename>` |
| `PHOBOS_PASSWORD_FILE` | `[mqtt] password_file` | `password-override/<basename>` |
| `PHOBOS_TIMELAPSE_OUTPUT_DIR` | `[timelapse] output_path` | `timelapse-output/`, without frames |

A secrets file that is already in the bundle is not added twice.

Without `PHOBOS_DATADIR` the script backs up only the database and fails, unless you
set `PHOBOS_ALLOW_DB_ONLY=1`. Otherwise its `OK` line would suggest that configuration,
G-code, secrets and videos were copied as well.

#### Running it on a schedule

Use cron or a systemd timer with `OnCalendar=daily` and `Persistent=true`, which runs a
missed job at the next boot. `Persistent` proves only that the timer ran. The exit
status of the script proves that the backup exists and is good.

Every `ssh` and `scp` call has `ConnectTimeout=15`, so a host that does not answer ends
the run. Set a time limit for the whole job too, because the transfer itself has none.

Send the API key in `X-Api-Key` only on loopback, or put a TLS proxy in front of
phobos. Every local user can read a key in a world-readable script. Give the script
mode `0600`, or read the key from a file with mode `0600`, and keep the key out of
process arguments where possible.

## What a database backup guarantees

`POST /server/database/backup` never leaves a broken file that looks like a good
backup. phobos writes to `<name>.tmp`, checks the file, fsyncs the file and its
directory, and then renames it atomically. A power loss during a backup leaves the
previous backup intact. When the check or the sync fails, the call returns an error and
no file is published.

A `filename` that already exists is refused with `InvalidParams`. Choose a new name or
delete the old backup first.

The check depends on the backend:

- With SQLite, phobos runs `PRAGMA integrity_check` on the new file.
- With the file backend, every namespace must be a JSON object. A damaged live
  namespace makes the backup fail, and the previous backup stays.

A restore checks the backup before it changes anything:

- With SQLite, phobos runs `PRAGMA integrity_check` and `PRAGMA foreign_key_check` on
  the backup and refuses a corrupt or inconsistent file.
  `scripts/verify-backup-restore.sh` runs the same two checks, so it does not pass a
  backup that phobos would refuse for this reason.
- With the file backend, phobos checks every record.

Backups are **not encrypted**. They contain the same secrets as the live database: the
API key, the JWT seed of every user, and the password hashes. phobos creates each backup
with mode `0600`, whatever the umask is, and sets the same mode on the live SQLite file
when it opens it. Copies on other machines have the permissions that you give them.
Keep `backup/database/` and all copies private.

An empty backup has no rows in `namespace_store` (SQLite) or no records (file backend).
The verification script refuses it, because an empty scheduled backup is almost always a
mistake. phobos itself does restore an empty backup, because that is how you undo a
restore that you made by accident into an empty database. To check such a snapshot, set
`PHOBOS_VERIFY_ALLOW_EMPTY=1`. The script then only warns.

## Restore

### Via the API (logical corruption, wrong state)

```
POST /server/database/restore  {"filename": "<backup name>"}
```

Only a privileged caller can restore (see
[Failure domains](#failure-domains-accepted-risks)), and only while nothing is
printing. A `filename` that does not exist is refused before phobos does anything, so a
typing error creates no snapshot and deletes nothing.

Before it overwrites the database, phobos saves the current one as
`pre-restore-<timestamp>` in the same directory and returns that name as
`pre_restore_backup`. If it cannot save this snapshot, it does not restore. To undo a
restore, restore the `pre_restore_backup` file the same way.

**Restart phobos after a restore**, with its service or `POST /server/restart`.
Moonraker restarts itself here; phobos does not. Users, webcams, the job queue and
stored announcement feeds are read at startup. Until the restart the API serves the old
ones, and the next change to any of them writes the old set over the restored records.

After a successful restore, phobos keeps only the 10 newest files, as after a backup.
It never deletes the backup that you restored or the snapshot at this point, even when
they are the oldest files, and removes the next oldest ones instead. Later backups can
delete them. **Copy both files out of `backup/database/` immediately** if you restored
one of the oldest backups.

The snapshot is on the same disk, in the same directory and under the same credentials
as the data that it protects. Whoever deletes `backup/database/`, by accident or on
purpose, deletes the backups and the snapshot together. Copy it to another machine
before you rely on it.

#### What a restore changes

On SQLite, a restore replaces the contents of `namespace_store` in one transaction. The
file backend rewrites or deletes the file of each namespace. Configuration files and
uploaded files are not touched.

On SQLite, a restore also returns the tables `job_history`, `job_totals` and
`authorized_users`, which come from Moonraker, to the contents of the backup. It empties
them when the backup is older than those tables. Jobs that were added after the backup
therefore do not come back.

The history tables are copied by column name, so a backup from a Moonraker version with
added, missing or reordered columns can be restored. Columns that exist only in the
backup are dropped. Columns that exist only in the live database get their defaults.
phobos refuses the whole restore, before it changes anything, in two cases:

- The backup lacks a history column that phobos reads.
- The live table has a `NOT NULL` column without a default, and the backup cannot
  supply it.

### Databases written by Moonraker

phobos opens `moonraker-sql.db` as Moonraker left it. History, totals, webcams, settings
and metadata stay. Moonraker keeps users and the API key in a table of their own. phobos
copies them at the first start on which it has no users itself, and after the restore of a
backup made by Moonraker. Passwords, the API key and sessions stay valid. A user name with
`.`, `/`, `\` or a control character is left out; the log says how many accounts were taken.
Releases up to v0.13.2 do not copy them yet: after a change to one of those, create the users
again and give your programs the new API key.

This works in one direction only: Moonraker does not see users, jobs or an API key that phobos
created or changed. phobos keeps them in the `authorized_users` and `history` namespaces,
and Moonraker answers reads of both, password hashes included, to every client it lets in.
Delete those namespaces before you return to Moonraker for good.

### Bare-metal / instance loss (stop, copy, start)

Use these steps on a new disk or a new printer.

1. Stop phobos, and Moonraker too if it uses this data directory. Never run two servers
   on one database.

2. Keep the old state so that you can look at it later.
   - SQLite: move `moonraker-sql.db` aside together with `moonraker-sql.db-wal` and
     `-shm`, if they exist. If `[database] path` points elsewhere, this means the file
     there, and you restore to that path.
   - File backend: keep the whole `database/` directory with its `<namespace>.json`
     files.

3. Copy the other files back **before the first start**. The files bundle from
   `backup-offdevice.sh` unpacks to these paths:
   - `<datadir>/config/`
   - `<datadir>/.moonraker.uuid`
   - `<datadir>/moonraker.secrets`; nothing creates it again
   - `<datadir>/moonraker.asvc`
   - the file roots that you keep, such as `gcodes/` and `logs/`
   - `<datadir>/development/announcements/`, if you use it

   The bundle also contains files from outside the data directory if you named them for
   that run. Copy `secrets-override/<basename>` to the configured `[secrets]
   secrets_path`, `password-override/<basename>` to the configured `[mqtt]
   password_file`, and the contents of `timelapse-output/` to the configured
   `[timelapse] output_path`. If the bundle does not contain them, copy them separately.

   The order matters. When `.moonraker.uuid` is missing at startup, phobos creates a new
   one, and the webcam uids change with it. They then no longer match the restored
   database. phobos does not create the configuration or the service list: without
   `config/moonraker.conf` it does not start, and without `moonraker.asvc` it uses its
   built-in list of services. `<datadir>/tools/klipper_estimator/` can be downloaded
   again.

4. Restore the database.
   - SQLite: copy the backup to `database/moonraker-sql.db`, or to the file in
     `[database] path`. Make sure that no old `-wal` or `-shm` file is left next to it.
     Such a file can bring back unwanted data or damage the restored database.
   - File backend: start phobos once, **after step 3**, so that it creates an empty
     `database/` directory. Copy the backup to `backup/database/` and restore it with
     `POST /server/database/restore`, which checks every record first and takes a
     snapshot. Unpack the archive by hand only as a last resort. Stop phobos afterwards.

5. Start phobos. Check that `/server/info` reports `klippy_state: "ready"`, then look at
   users, temperatures and files in the web interface.

A backup made through the API is one complete file without `-wal` and `-shm`. If you
copy a live `moonraker-sql.db` by hand instead, stop phobos first and copy the matching
`-wal` and `-shm` files with it. A copy taken during writes can be damaged, so prefer the
API backup.

Spoolman usage that was not yet reported returns to the state in the backup.

## Failure domains (accepted risks)

### Same disk

The live database, the backups, the configuration and the uploaded files are all on the
storage of the printer. If the disk is lost, all of them are lost. Copy
`backup/database/`, `config/` and the file roots to another machine. phobos does not
transfer anything by itself.

### Same credentials

Making, deleting and restoring a backup, and compacting the database, need a
**privileged** caller. That is the shared API key (`_API_KEY_USER_`) or a client at a
trusted IP address (`_TRUSTED_USER_`), the same callers that manage accounts and the API
key. The JWT of a regular user is refused with `Forbidden`. Calls from inside the phobos
process carry no identity and are allowed.

A stolen API key or a trusted client can still delete every local backup, or restore a
prepared file over `authorized_users`. phobos has no write-protected backups, no versions
and no copy under a separate account. Backup files have mode `0600`, so other local users
cannot read them, but a privileged caller acts as the user that runs phobos. Copy your
backups to another machine under separate credentials.

### No point-in-time recovery

A restore returns the whole database to the moment of one backup. When wrong data was
written for hours, you can only go back to the newest good backup and lose everything
since. Make backups often if that matters to you.

### Upgrades and rollback

phobos uses one stable table, `namespace_store`, without versioned migrations, so an
older phobos reads the same database. If an upgrade damages your data, the way back is a
backup from before the upgrade. With SQLite, stop phobos and copy the `.db` file with its
`-wal` and `-shm` files, or use the API backup. With the file backend, restore a JSON
archive from before the upgrade. Keep that backup on another machine, outside
`backup/database/`. See the [Forge-X installation guide](../README.md#roll-back).

### Copies on another machine

The copies are as old as the last run of your scheduler that logged `OK`. phobos does not
notice a missed run, so have your system alert you when `OK` is missing. The schedule,
`ConnectTimeout` and the time limit of the job together determine how old the copy can get
unnoticed.

After the loss of a disk, the restore takes the bare-metal steps above plus the transfer of
the bundle and the backup. Measure that transfer with your connection and your bundle size
(`gcodes/` and timelapse videos), and write both times next to the cron or systemd unit.

## Verification

Only a restore proves that a backup works. The script below tries one: it opens the backup
read-only, runs `integrity_check` (SQLite) or checks every record (file backend), restores
a sample into scratch memory, and looks for the namespaces that you name. It does not touch
the data directory or the backup.

```
scripts/verify-backup-restore.sh \
  ~/printer_data/backup/database/<backup> moonraker authorized_users
```

If the exit status is not zero, the backup is empty, damaged, in the wrong format, or lacks
a namespace. Do not rely on it. Make a new backup and find out why.

The script needs only Bash and `python3`, so it also runs on the printer. Run it:

- after every backup that you copy to another machine, because transfers can be cut short
- after every upgrade, and after you change where backups are stored
- from time to time on the newest copy on the other machine

`backup-offdevice.sh` already runs it on the database copy that it fetched back. Treat a
missed run like a failed backup.

Before you rely on a backup in an emergency, also restore the newest one into a scratch data
directory with phobos stopped, start it there, and check that `/server/info` reports ready
with the expected users and history.

The test suite makes a backup, changes the data and restores it, for both backends
(`src/components/database.zig`, `src/store/`). `scripts/check.sh` runs the verification
script in CI on new backups of both backends, and on empty and truncated files that it must
refuse.
