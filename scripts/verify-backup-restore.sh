#!/usr/bin/env bash
# Sample-restore verification for a phobos database backup.
#
# Proves a backup file can be opened by the current engine and contains
# the expected namespaces, without touching the live data directory:
# for SQLite the namespace rows are swapped into a scratch database
# (mirroring SqliteStore.restoreDatabase, including its refusal of a
# backup missing live read-path columns in job_history/job_totals;
# the verifier additionally refuses a zero-row store and a table
# whose shape the daemon's by-name copy could not populate, because
# neither is a usable restore point unless
# PHOBOS_VERIFY_ALLOW_EMPTY=1, which verifies an empty store and warns
# instead of failing: the daemon still restores an empty backup (that
# is how an accidental restore is undone via the pre-restore snapshot),
# so verifying such a snapshot needs the opt-in. The default stays
# refusing: an empty scheduled backup is almost always a bug, not a
# restore point); for the file backend
# the archive records are streamed and JSON-validated one by one
# (mirroring FileStore.restoreDatabase validation; the verifier
# likewise refuses a magic-only archive with no records unless the
# same opt-in is set).
#
# Exit 0 = backup verified. Non-zero = do not rely on this backup.
# This script never writes to the live datadir or the backup itself;
# the SQLite scratch copy lives in a mktemp dir removed on exit (the
# file-backend path streams records and needs no scratch). It needs
# only python3 (std-lib sqlite3 + json); no daemon, port, or Klippy.
# Record caps mirror the daemon's FileStore limits (64 MiB per
# namespace file, 64 records' worth per archive) so a hostile or
# truncated archive is rejected, not loaded whole into memory.
#
# Usage:
#   scripts/verify-backup-restore.sh <backup-file> [expected-namespace ...]
#
# Examples:
#   scripts/verify-backup-restore.sh "$HOME/printer_data/backup/database/backup_20260101-120000"
#   scripts/verify-backup-restore.sh /path/to/backup moonraker history authorized_users
#
# With no expected namespaces, every namespace found is listed and at
# least one must be present. Run this after taking a backup, after
# every upgrade, and on a schedule (see docs/BACKUP_RESTORE.md
# "Verification"); scripts/check.sh also runs it against fabricated
# backups of both backends on every CI run.
set -euo pipefail
export LC_ALL=C
export TZ=UTC

usage() {
  cat <<'USAGE'
Usage: scripts/verify-backup-restore.sh <backup-file> [expected-namespace ...]
Verify a phobos database backup can be opened by the current engine and
contains the expected namespaces, without touching the live datadir.
With no expected namespaces, every namespace found is listed and at
least one must be present. Exit 0 = verified; non-zero = do not rely
on this backup. Set PHOBOS_VERIFY_ALLOW_EMPTY=1 to verify an empty
store instead (warning, not error; only for the pre-restore snapshot
that legitimately holds an emptied store). See the header for examples.
USAGE
}
case "${1:-}" in
  -h|--help) usage; exit 0 ;;
esac

if [[ $# -lt 1 ]]; then
  usage >&2
  exit 2
fi

backup="$1"; shift
expected=("$@")

if [[ ! -f "$backup" ]]; then
  echo "verify-backup-restore: no such backup file: $backup" >&2
  exit 1
fi
if [[ ! -r "$backup" ]]; then
  echo "verify-backup-restore: backup not readable: $backup" >&2
  exit 1
fi

# Backups are secret-bearing (API key, JWT seeds, password hashes) and
# published 0600 by phobos. Warn, never fail, on looser permissions:
# the operator may legitimately hold an off-device copy at 0644.
perms="$(stat -c %a "$backup" 2>/dev/null || stat -f %Lp "$backup" 2>/dev/null || echo '')"
if [[ -n "$perms" ]]; then
  # Group/other access bits (last two octal digits) must be zero.
  case "${perms: -2}" in
    00) ;;
    *) echo "verify-backup-restore: warning: backup permissions are $perms (phobos publishes 600); it holds API keys/JWT seeds; restrict it" >&2 ;;
  esac
fi

BACKUP_FILE="$backup" EXPECTED_NS="${expected[*]:-}" PHOBOS_VERIFY_ALLOW_EMPTY="${PHOBOS_VERIFY_ALLOW_EMPTY:-}" python3 - <<'PY'
import contextlib, json, os, sqlite3, sys, tempfile, urllib.parse

path = os.environ["BACKUP_FILE"]
expected = os.environ.get("EXPECTED_NS", "").split()
allow_empty = os.environ.get("PHOBOS_VERIFY_ALLOW_EMPTY", "") not in ("", "0")

# Mirror FileStore.max_file / max_backup (src/store/file_store.zig):
# 64 MiB per namespace record, 64 records' worth per archive. The daemon
# refuses a size that reaches its limit, not only one that exceeds it.
MAX_FILE = 64 * 1024 * 1024
MAX_BACKUP = MAX_FILE * 64
MAGIC = b"phobos-db-backup-v1\n"

# Mirror SqliteStore.legacy_tables: the history tables of a migrated
# Moonraker database, which the daemon creates when the live database has none.
HISTORY_TABLES = {
    "job_history": """CREATE TABLE job_history (
        job_id INTEGER PRIMARY KEY ASC,
        user TEXT NOT NULL,
        filename TEXT,
        status TEXT NOT NULL,
        start_time REAL NOT NULL,
        end_time REAL,
        print_duration REAL NOT NULL,
        total_duration REAL NOT NULL,
        filament_used REAL NOT NULL,
        metadata pyjson,
        auxiliary_data pyjson NOT NULL,
        instance_id TEXT NOT NULL)""",
    "job_totals": """CREATE TABLE job_totals (
        provider TEXT NOT NULL,
        field TEXT NOT NULL,
        maximum REAL,
        total REAL,
        instance_id TEXT NOT NULL,
        PRIMARY KEY (provider, field, instance_id))""",
}

def refuse_constant(name):
    raise ValueError(f"{name} is not JSON")

def unique_object(pairs):
    value = dict(pairs)
    if len(value) != len(pairs):
        raise ValueError("duplicate object key")
    return value

def fail(msg):
    print(f"verify-backup-restore: FAIL: {msg}", file=sys.stderr)
    sys.exit(1)

size = os.path.getsize(path)
if size == 0:
    fail("backup file is empty (zero-byte artifact; treat as no backup)")

with open(path, "rb") as fh:
    head = fh.read(len(MAGIC))

if head == MAGIC:
    kind = "file-backend archive"
    if size >= MAX_BACKUP:
        fail(f"file-backend archive is {size} bytes, and the daemon reads less than {MAX_BACKUP}; current phobos would refuse this restore")
    # Stream records one at a time (bounded header + per-record
    # payload), mirroring FileStore.restoreDatabase validation
    # without loading the whole archive into memory.
    namespaces = []
    seen = set()
    with open(path, "rb") as fh:
        fh.read(len(MAGIC))
        while True:
            line = fh.readline(64)
            if not line:
                break
            if not line.endswith(b"\n"):
                fail("file-backend archive: truncated or over-long record header")
            parts = line[:-1].split(b" ")
            if len(parts) != 2 or not parts[0].isdigit() or not parts[1].isdigit():
                fail("file-backend archive: malformed record header")
            ns_len, byt_len = int(parts[0]), int(parts[1])
            if ns_len == 0 or ns_len > 4096 or byt_len >= MAX_FILE:
                fail("file-backend archive: record length out of bounds")
            ns_raw = fh.read(ns_len)
            if len(ns_raw) < ns_len:
                fail("file-backend archive: truncated record payload")
            payload = fh.read(byt_len)
            if len(payload) < byt_len:
                fail("file-backend archive: truncated record payload")
            ns = ns_raw.decode("utf-8", "surrogateescape")
            # Mirror FileStore.fileName: '/', '\\' (Windows-hosted tooling
            # reading the same directory) and NUL all escape/confuse the
            # store dir on some host, so the daemon refuses them.
            if "/" in ns or "\\" in ns or "\x00" in ns:
                fail(f"file-backend archive: namespace {ns!r} escapes the store dir")
            if ns in seen:
                fail(f"file-backend archive: repeated namespace {ns!r}")
            seen.add(ns)
            try:
                # The daemon's parser refuses NaN/Infinity and repeated keys.
                value = json.loads(payload.decode("utf-8"),
                                   parse_constant=refuse_constant,
                                   object_pairs_hook=unique_object)
            except Exception:
                fail(f"file-backend archive: namespace {ns!r} is not valid JSON")
            if not isinstance(value, dict):
                fail(f"file-backend archive: namespace {ns!r} is not a JSON object")
            namespaces.append(ns)
    if not namespaces and not allow_empty:
        fail("file-backend archive: no namespaces in backup")
    if not namespaces:
        print("verify-backup-restore: warning: file-backend archive holds no namespaces (empty store; restorable by the daemon, but not a usable restore point; PHOBOS_VERIFY_ALLOW_EMPTY=1 was given)", file=sys.stderr)
else:
    kind = "sqlite"
    # Open read-only + immutable so the backup file is never written
    # (no WAL recovery, journal, or checkpoint touches it). Quote
    # the path so '?'/'#' in a filename cannot smuggle URI params.
    uri = "file:" + urllib.parse.quote(os.path.abspath(path)) + "?mode=ro&immutable=1"
    try:
        src = sqlite3.connect(uri, uri=True)
    except sqlite3.Error as exc:
        fail(f"not a readable SQLite backup (wrong format or truncated?): {exc}")
    try:
        rows = []
        for row in src.execute("PRAGMA integrity_check"):
            rows.append(row[0])
            if len(rows) > 3:
                break
    except sqlite3.Error as exc:
        fail(f"integrity_check failed to run: {exc}")
    if rows != ["ok"]:
        fail(f"integrity_check reported problems: {rows[:3]}")
    # Mirror SqliteStore.verifyIntegrityIn/verifyIntegrity: integrity_check
    # proves B-tree shape only. The daemon also runs foreign_key_check on the
    # attached backup and refuses orphans before any mutation (a backup
    # written with foreign_keys=OFF can hold them), so refuse here too.
    try:
        fk_rows = src.execute("PRAGMA foreign_key_check").fetchone()
    except sqlite3.Error as exc:
        fail(f"foreign_key_check failed to run: {exc}")
    if fk_rows is not None:
        fail(f"foreign_key_check reported violations: {fk_rows}; current phobos would refuse this restore")
    cols = [r[1] for r in src.execute("PRAGMA table_info(namespace_store)")]
    if cols != ["namespace", "key", "value"]:
        fail(f"namespace_store shape mismatch (columns {cols!r}); current phobos would refuse this restore")
    # Mirror SqliteStore.restoreDatabase's column guards. A backup that
    # carries a history table must carry every column the daemon reads, and
    # must supply each NOT NULL column without a default. instance_id is
    # required even though some migrated live tables default it, so that a
    # verified backup also restores into a database without that default. A
    # generated instance_id is refused: the daemon's INSERT names the column
    # and SQLite rejects writes to generated columns.
    history = {}
    with contextlib.closing(sqlite3.connect(":memory:")) as schema_db:
        for table, create in HISTORY_TABLES.items():
            if not src.execute("SELECT 1 FROM sqlite_master WHERE type='table' AND name=?",
                               (table,)).fetchone():
                continue
            schema_db.execute(create)
            history[table] = [r[1] for r in schema_db.execute(f"PRAGMA table_info({table})")]
            have = {r[1]: r[6] for r in src.execute(f"PRAGMA table_xinfo({table})")}
            missing_cols = sorted(set(history[table]) - set(have))
            if missing_cols:
                fail(f"{table} in backup is missing column(s) {missing_cols}; "
                     "current phobos would refuse this restore")
            if have["instance_id"] != 0:
                fail(f"{table}.instance_id in backup is a generated column; "
                     "the daemon's by-name INSERT would be rejected and it "
                     "would refuse this restore")
    namespaces = [r[0] for r in
                  src.execute("SELECT DISTINCT namespace FROM namespace_store ORDER BY namespace")]
    if not namespaces and not allow_empty:
        fail("backup contains no namespaces (empty store; not a usable restore point)")
    if not namespaces:
        print("verify-backup-restore: warning: backup contains no namespaces (empty store; restorable by the daemon, but not a usable restore point; PHOBOS_VERIFY_ALLOW_EMPTY=1 was given)", file=sys.stderr)
    expected_count = src.execute("SELECT COUNT(*) FROM namespace_store").fetchone()[0]
    # Sample restore into a scratch database file, exactly the swap
    # the daemon performs (ATTACH the backup read-only, copy
    # namespace_store in one transaction). A scratch file on disk,
    # not :memory:, so verifying a large backup does not need the
    # whole database in RAM at once.
    try:
        with tempfile.TemporaryDirectory(prefix="phobos-verify-") as td:
            # isolation_level=None: autocommit, so the INSERTs below do
            # not leave an implicit transaction open that the explicit
            # BEGIN for the namespace swap would collide with. uri=True:
            # ATTACH of the file: URI below only parses it as a URI when
            # the main connection was opened with SQLITE_OPEN_URI, unless
            # the library was built with SQLITE_USE_URI.
            scratch = sqlite3.connect(
                "file:" + urllib.parse.quote(os.path.join(td, "scratch.db")),
                uri=True, isolation_level=None)
            try:
                scratch.execute(
                    "CREATE TABLE namespace_store (namespace TEXT NOT NULL, key TEXT NOT NULL,"
                    " value record NOT NULL, PRIMARY KEY (namespace, key))")
                scratch.execute("ATTACH DATABASE ? AS backup", (uri,))
                # Copy the history tables by column name, as the daemon does,
                # so rows it could not insert fail here and not in the incident.
                for table, columns in history.items():
                    scratch.execute(HISTORY_TABLES[table])
                    cols = ", ".join(f'"{c}"' for c in columns)
                    scratch.execute(
                        f'INSERT INTO "{table}" ({cols})'
                        f' SELECT {cols} FROM backup."{table}"')
                    copied = scratch.execute(
                        f'SELECT COUNT(*) FROM "{table}"').fetchone()[0]
                    src_count = src.execute(
                        f'SELECT COUNT(*) FROM "{table}"').fetchone()[0]
                    if copied != src_count:
                        fail(f"{table} sample copy row count mismatch "
                             f"(got {copied}, expected {src_count})")
                scratch.execute("BEGIN")
                scratch.execute(
                    "INSERT INTO namespace_store (namespace, key, value)"
                    " SELECT namespace, key, value FROM backup.namespace_store")
                scratch.execute("COMMIT")
                scratch.execute("DETACH DATABASE backup")
                count = scratch.execute("SELECT COUNT(*) FROM namespace_store").fetchone()[0]
                if count != expected_count or (count == 0 and not allow_empty):
                    fail(f"scratch restore row count mismatch (got {count}, expected {expected_count})")
                sample = scratch.execute(
                    "SELECT namespace FROM namespace_store ORDER BY namespace LIMIT 1").fetchone()
                if not sample and not allow_empty:
                    fail("scratch restore yielded no readable namespace")
                schema = [r[1] for r in scratch.execute("PRAGMA table_info(namespace_store)")]
                if schema != ["namespace", "key", "value"]:
                    fail(f"scratch restore schema mismatch (columns {schema!r})")
            except sqlite3.Error as exc:
                try:
                    scratch.execute("ROLLBACK")
                except sqlite3.Error:
                    pass
                fail(f"sample restore into scratch failed: {exc}")
            finally:
                scratch.close()
    finally:
        src.close()

missing = [ns for ns in expected if ns not in namespaces]
if missing:
    fail(f"expected namespace(s) missing from backup: {', '.join(missing)}"
         f" (present: {', '.join(namespaces)})")

print(f"verify-backup-restore: OK ({kind}): {path}")
print(f"  namespaces ({len(namespaces)}): {', '.join(namespaces) if namespaces else '(none; empty store)'}")
if expected:
    print(f"  expected present: {', '.join(expected)}")
PY
