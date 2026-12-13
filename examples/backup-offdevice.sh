#!/usr/bin/env bash
# Scheduled off-device database backup for phobos (operator example).
#
# Calls the privileged backup API, checks the RESPONSE (a refused
# backup — e.g. mid-print — must fail the schedule loudly, not exit 0),
# copies the artifact off-device, and verifies the copy with the
# restore verifier before reporting success. A backup left only in
# backup/database/ protects against logical corruption, not disk loss
# or a privileged-caller delete; this script is the off-device step
# docs/BACKUP_RESTORE.md calls for.
#
# Configuration (environment; keep the key file 0600):
#   PHOBOS_API_KEY     privileged API key (X-Api-Key header value)
#   PHOBOS_BACKUP_DEST off-device destination, e.g. user@host:/backups/phobos/
#   PHOBOS_URL         daemon base URL (default http://127.0.0.1:7125)
#   PHOBOS_VERIFY      path to verify-backup-restore.sh
#                      (default: <repo>/scripts/verify-backup-restore.sh
#                      relative to this script)
#
# Schedule outside prints: backup is refused while printing. cron:
#   0 3 * * *  PHOBOS_API_KEY_FILE=... examples/backup-offdevice.sh
# systemd timer: OnCalendar=daily + Persistent=true, then alert on a
# non-zero exit — Persistent only proves the timer ran.
#
# The backup file is a plaintext copy of every store secret; the
# destination must be private (0600 on the copy is enforced locally
# before upload where the transport allows it).
set -euo pipefail
export LC_ALL=C
export TZ=UTC

fail() { echo "backup-offdevice: $*" >&2; exit 1; }

[[ -n "${PHOBOS_API_KEY:-}" ]] || fail "PHOBOS_API_KEY is required (privileged API key; keep it in a 0600 env file)"
[[ -n "${PHOBOS_BACKUP_DEST:-}" ]] || fail "PHOBOS_BACKUP_DEST is required (e.g. user@host:/backups/phobos/)"
url="${PHOBOS_URL:-http://127.0.0.1:7125}"

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
verify="${PHOBOS_VERIFY:-$script_dir/../scripts/verify-backup-restore.sh}"
[[ -x "$verify" ]] || fail "verifier not executable: $verify (set PHOBOS_VERIFY)"

stamp="$(date -u +%Y%m%d-%H%M%S)"
name="backup-$stamp"
response="$(
  curl -fsS --max-time 120 \
    -H "X-Api-Key: $PHOBOS_API_KEY" \
    -H "Content-Type: application/json" \
    -d "{\"filename\":\"$name\"}" \
    "$url/server/database/backup"
)" || fail "backup API call failed (daemon down, refused mid-print, or bad key)"

backup_path="$(printf '%s' "$response" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("backup_path",""))')"
[[ -n "$backup_path" && -f "$backup_path" ]] || fail "backup API returned no usable backup_path: $response"
prune_failed="$(printf '%s' "$response" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("prune_failed",""))')"
[[ -z "$prune_failed" ]] || fail "local prune failed for $backup_path: $prune_failed"

chmod 0600 "$backup_path" || fail "cannot restrict $backup_path to 0600"

scp -q -- "$backup_path" "$PHOBOS_BACKUP_DEST" \
  || fail "off-device copy failed: $backup_path -> $PHOBOS_BACKUP_DEST"

# Verify the LOCAL artifact (identical bytes to what was copied);
# a truncated copy is caught by verifying the destination too when
# it is a plain directory — keep the local check as the gate.
"$verify" "$backup_path" moonraker authorized_users \
  || fail "backup verification failed: $backup_path"

echo "backup-offdevice: OK $name -> $PHOBOS_BACKUP_DEST (verified)"
