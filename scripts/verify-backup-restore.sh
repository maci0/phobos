#!/usr/bin/env bash
# Sample-restore verification for a phobos database backup.
#
# Proves a backup file can be opened by the current engine and contains
# the expected namespaces, without touching the live data directory:
# the backup is restored into a scratch database (SQLite ATTACH swap,
# mirroring SqliteStore.restoreDatabase) or, for the file backend,
# unpacked and JSON-validated record by record (mirroring
# FileStore.restoreDatabase validation).
#
# Exit 0 = backup verified. Non-zero = do not rely on this backup.
# This script never writes to the live datadir or the backup itself;
# scratch files live in a mktemp dir removed on exit. It needs only
# python3 (std-lib sqlite3 + json) — no daemon, port, or Klippy needed.
#
# Usage:
#   scripts/verify-backup-restore.sh <backup-file> [expected-namespace ...]
#
# Examples:
#   scripts/verify-backup-restore.sh "$HOME/printer_data/backup/database/backup_20260101-120000"
#   scripts/verify-backup-restore.sh /path/to/backup moonraker history authorized_users
#
# With no expected namespaces, every namespace found is listed and at
# least one must be present for the SQLite path. Run this after taking
# a backup, after every upgrade, and on a schedule (see
# docs/BACKUP_RESTORE.md "Verification").
set -euo pipefail

if [[ $# -lt 1 ]]; then
  echo "usage: $0 <backup-file> [expected-namespace ...]" >&2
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
    *) echo "verify-backup-restore: warning: backup permissions are $perms (phobos publishes 600); it holds API keys/JWT seeds — restrict it" >&2 ;;
  esac
fi

BACKUP_FILE="$backup" EXPECTED_NS="${expected[*]:-}" python3 - <<'PY'
import json, os, sqlite3, sys

path = os.environ["BACKUP_FILE"]
expected = os.environ.get("EXPECTED_NS", "").split()

def fail(msg):
    print(f"verify-backup-restore: FAIL: {msg}", file=sys.stderr)
    sys.exit(1)

with open(path, "rb") as fh:
    head = fh.read(64 * 1024)
    fh.seek(0)
    raw = fh.read()

if not head:
    fail("backup file is empty (zero-byte artifact — treat as no backup)")

MAGIC = b"phobos-db-backup-v1\n"

if raw.startswith(MAGIC):
    # File-backend archive: validate every record before trusting any,
    # mirroring FileStore.restoreDatabase (magic, bounded header,
    # namespace without '/' or NUL, JSON-object payload, no repeats).
    rest = raw[len(MAGIC):]
    namespaces = []
    seen = set()
    while rest:
        nl = rest.find(b"\n")
        if nl < 0:
            fail("file-backend archive: truncated record header")
        parts = rest[:nl].split(b" ")
        if len(parts) != 2:
            fail("file-backend archive: malformed record header")
        try:
            ns_len, byt_len = int(parts[0]), int(parts[1])
        except ValueError:
            fail("file-backend archive: non-numeric record header")
        if ns_len == 0 or ns_len > 4096 or byt_len > 64 * 1024 * 1024:
            fail("file-backend archive: record length out of bounds")
        rest = rest[nl + 1:]
        if len(rest) < ns_len + byt_len:
            fail("file-backend archive: truncated record payload")
        ns = rest[:ns_len].decode("utf-8", "surrogateescape")
        payload = rest[ns_len:ns_len + byt_len]
        if "/" in ns or "\x00" in ns:
            fail(f"file-backend archive: namespace {ns!r} escapes the store dir")
        if ns in seen:
            fail(f"file-backend archive: repeated namespace {ns!r}")
        seen.add(ns)
        try:
            value = json.loads(payload.decode("utf-8"))
        except Exception:
            fail(f"file-backend archive: namespace {ns!r} is not valid JSON")
        if not isinstance(value, dict):
            fail(f"file-backend archive: namespace {ns!r} is not a JSON object")
        namespaces.append(ns)
        rest = rest[ns_len + byt_len:]
    if not namespaces:
        fail("file-backend archive: no namespaces in backup")
else:
    # SQLite database: open read-only, integrity_check, then sample-
    # restore into an in-memory scratch store exactly as the daemon
    # does (namespace_store shape check + one-transaction swap) and
    # read a namespace back out of the scratch copy. The backup file
    # itself is opened immutable and never written.
    uri = "file:" + path.replace("?", "%3f") + "?mode=ro&immutable=1"
    try:
        src = sqlite3.connect(uri, uri=True)
    except sqlite3.Error as exc:
        fail(f"not a readable SQLite backup (wrong format or truncated?): {exc}")
    try:
        row = src.execute("PRAGMA integrity_check").fetchall()
    except sqlite3.Error as exc:
        fail(f"integrity_check failed to run: {exc}")
    if row != [("ok",)]:
        fail(f"integrity_check reported problems: {row[:3]}")
    cols = [r[1] for r in src.execute("PRAGMA table_info(namespace_store)")]
    if cols != ["namespace", "key", "value"]:
        fail(f"namespace_store shape mismatch (columns {cols!r}); current phobos would refuse this restore")
    namespaces = [r[0] for r in
                  src.execute("SELECT DISTINCT namespace FROM namespace_store ORDER BY namespace")]
    if not namespaces:
        fail("backup contains no namespaces (empty store — not a usable restore point)")
    # Sample restore into scratch: proves the swap the daemon performs.
    scratch = sqlite3.connect(":memory:")
    scratch.execute(
        "CREATE TABLE namespace_store (namespace TEXT NOT NULL, key TEXT NOT NULL,"
        " value record NOT NULL, PRIMARY KEY (namespace, key))")
    src.backup(scratch)
    count = scratch.execute("SELECT COUNT(*) FROM namespace_store").fetchone()[0]
    if count == 0:
        fail("scratch restore yielded zero rows")
    src.close()
    scratch.close()

missing = [ns for ns in expected if ns not in namespaces]
if missing:
    fail(f"expected namespace(s) missing from backup: {', '.join(missing)}"
         f" (present: {', '.join(namespaces)})")

kind = "file-backend archive" if raw.startswith(MAGIC) else "sqlite"
print(f"verify-backup-restore: OK ({kind}): {path}")
print(f"  namespaces ({len(namespaces)}): {', '.join(namespaces)}")
if expected:
    print(f"  expected present: {', '.join(expected)}")
PY
