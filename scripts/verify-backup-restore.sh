#!/usr/bin/env bash
# Verify a phobos DB backup is restorable (read-only; stdlib python3 only; no daemon/Klippy needed).
# Usage: scripts/verify-backup-restore.sh <backup-file> [expected-namespace ...]
# Examples:
#   scripts/verify-backup-restore.sh "$HOME/printer_data/backup/database/backup_20260101-120000"
#   scripts/verify-backup-restore.sh /path/to/backup moonraker history authorized_users
#
# Exit 0 = valid; non-zero = do not trust. Without expected namespaces, lists all found and requires >=1.
# Mirrors SqliteStore/FileStore.restoreDatabase checks (integrity + foreign_key_check + history column checks;
# file-backend streaming JSON validation capped at 64 MiB/namespace, 64x per archive).
# Rejects empty backups unless PHOBOS_VERIFY_ALLOW_EMPTY=1 (downgrades to warning for empty pre-restore snapshots).
# See "Verification" in docs/BACKUP_RESTORE.md; exercised in CI by scripts/check.sh.
set -euo pipefail
export LC_ALL=C
export TZ=UTC

usage() {
  cat <<'USAGE'
Usage: scripts/verify-backup-restore.sh <backup-file> [expected-namespace ...]
Check that a phobos database backup can be restored and contains the
expected namespaces. The data directory is not touched. Without expected
namespaces, the script lists every namespace it finds and requires at
least one. Exit 0 means that the backup is good; with any other exit
status, do not rely on it.
Set PHOBOS_VERIFY_ALLOW_EMPTY=1 to accept a backup without namespaces
with a warning. Use it only for the snapshot that phobos took before a
restore. The start of this script has examples.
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

# Warn only on mode looser than 0600 (backups hold plaintext secrets, but off-device copies may use 0644).
perms="$(stat -c %a "$backup" 2>/dev/null || stat -f %Lp "$backup" 2>/dev/null || echo '')"
if [[ -n "$perms" ]]; then
  # Group/other access bits (last two octal digits) must be zero.
  case "${perms: -2}" in
    00) ;;
    *) echo "verify-backup-restore: warning: backup permissions are $perms, and the file holds the API key and JWT seeds; use chmod 600" >&2 ;;
  esac
fi

BACKUP_FILE="$backup" EXPECTED_NS="${expected[*]:-}" PHOBOS_VERIFY_ALLOW_EMPTY="${PHOBOS_VERIFY_ALLOW_EMPTY:-}" python3 - <<'PY'
import contextlib, json, os, sqlite3, sys, tempfile, urllib.parse

path = os.environ["BACKUP_FILE"]
expected = os.environ.get("EXPECTED_NS", "").split()
allow_empty = os.environ.get("PHOBOS_VERIFY_ALLOW_EMPTY", "") not in ("", "0")

# Match FileStore.max_file (64 MiB) and max_backup (64x) in src/store/file_store.zig (exact limit rejected).
MAX_FILE = 64 * 1024 * 1024
MAX_BACKUP = MAX_FILE * 64
MAGIC = b"phobos-db-backup-v1\n"

# Match SqliteStore.legacy_tables (migrated Moonraker history tables).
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
    # Read one record at a time, each with a limited size, and check it as
    # FileStore.restoreDatabase does.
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
            # Match FileStore.fileName: reject '/', '\\', and NUL to prevent path traversal.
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
    # mode=ro&immutable=1 prevents any WAL/journal write; quote path so '?'/'#' cannot inject URI params.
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
    # Run foreign_key_check too (matching SqliteStore.verifyIntegrity) to catch orphan rows from foreign_keys=OFF.
    try:
        fk_rows = src.execute("PRAGMA foreign_key_check").fetchone()
    except sqlite3.Error as exc:
        fail(f"foreign_key_check failed to run: {exc}")
    if fk_rows is not None:
        fail(f"foreign_key_check reported violations: {fk_rows}; current phobos would refuse this restore")
    cols = [r[1] for r in src.execute("PRAGMA table_info(namespace_store)")]
    if cols != ["namespace", "key", "value"]:
        fail(f"namespace_store shape mismatch (columns {cols!r}); current phobos would refuse this restore")
    # Match SqliteStore.restoreDatabase column checks: require all read columns, all non-default NOT NULL columns,
    # and non-generated `instance_id` (INSERT names it explicitly, which fails on generated columns or tables lacking default).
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
    # Mirror daemon restore into a file-backed scratch DB (no full-DB RAM requirement) in one transaction.
    try:
        with tempfile.TemporaryDirectory(prefix="phobos-verify-") as td:
            # isolation_level=None avoids implicit open tx before BEGIN; uri=True enables file: URI in ATTACH.
            scratch = sqlite3.connect(
                "file:" + urllib.parse.quote(os.path.join(td, "scratch.db")),
                uri=True, isolation_level=None)
            try:
                scratch.execute(
                    "CREATE TABLE namespace_store (namespace TEXT NOT NULL, key TEXT NOT NULL,"
                    " value record NOT NULL, PRIMARY KEY (namespace, key))")
                scratch.execute("ATTACH DATABASE ? AS backup", (uri,))
                # Copy history tables by column name to catch insert errors before an emergency.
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
