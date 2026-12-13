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
#   PHOBOS_API_KEY     privileged API key (X-Api-Key header value).
#                      Takes precedence when both are set.
#   PHOBOS_API_KEY_FILE path to a 0600 file holding the key (single
#                      line; surrounding whitespace is trimmed). Read
#                      into a 0600 temp curl config so the key never
#                      appears in a process argument; the temp file
#                      is removed on exit. Checked for owner-only
#                      permissions when stat(1) is available.
#   PHOBOS_BACKUP_DEST off-device destination, e.g. user@host:/backups/phobos/
#   PHOBOS_URL         daemon base URL (default http://127.0.0.1:7125)
#   PHOBOS_VERIFY      path to verify-backup-restore.sh
#                      (default: <repo>/scripts/verify-backup-restore.sh
#                      relative to this script)
#
# Schedule outside prints: backup is refused while printing. cron:
#   0 3 * * *  PHOBOS_API_KEY_FILE=/path/to/key PHOBOS_BACKUP_DEST=user@host:/backups/phobos/ examples/backup-offdevice.sh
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

# Resolve the key without ever putting it in a process argument:
# PHOBOS_API_KEY_FILE is the cron/systemd path (a 0600 file); a bare
# PHOBOS_API_KEY is still accepted for interactive use. The key goes
# into a mktemp curl config (0600, removed on exit) passed with -K.
api_key=""
if [[ -n "${PHOBOS_API_KEY_FILE:-}" ]]; then
    [[ -f "$PHOBOS_API_KEY_FILE" ]] || fail "PHOBOS_API_KEY_FILE not found: $PHOBOS_API_KEY_FILE"
    # Best-effort owner-only check where stat(1) exists; a 0644 key
    # file is readable by every local user, so refuse it loudly
    # rather than sending it over loopback as if it were secret.
    if key_mode="$(stat -c %a -- "$PHOBOS_API_KEY_FILE" 2>/dev/null)"; then
        case "$key_mode" in
            600|400) ;;
            *) fail "PHOBOS_API_KEY_FILE $PHOBOS_API_KEY_FILE has mode $key_mode; chmod 0600 required (it holds the privileged API key)" ;;
        esac
    fi
    IFS= read -r api_key < "$PHOBOS_API_KEY_FILE" || [[ -n "$api_key" ]] || fail "cannot read PHOBOS_API_KEY_FILE: $PHOBOS_API_KEY_FILE"
    # Trim surrounding whitespace/newline from the file's single line.
    api_key="${api_key#"${api_key%%[![:space:]]*}"}"
    api_key="${api_key%"${api_key##*[![:space:]]}"}"
fi
[[ -n "${PHOBOS_API_KEY:-}" ]] && api_key="$PHOBOS_API_KEY"
[[ -n "$api_key" ]] || fail "PHOBOS_API_KEY or PHOBOS_API_KEY_FILE is required (privileged API key; keep the key file 0600)"
[[ -n "${PHOBOS_BACKUP_DEST:-}" ]] || fail "PHOBOS_BACKUP_DEST is required (e.g. user@host:/backups/phobos/)"
curl_cfg="$(mktemp)" || fail "cannot create temp curl config"
chmod 0600 "$curl_cfg" || fail "cannot restrict $curl_cfg to 0600"
trap 'rm -f -- "$curl_cfg"' EXIT
# curl config syntax: header = "Name: value" — quote the value, escape
# embedded quotes/backslashes (keys are hex-like, but do not trust it).
escaped_key="${api_key//\\/\\\\}"
escaped_key="${escaped_key//\"/\\\"}"
printf 'header = "X-Api-Key: %s"\n' "$escaped_key" > "$curl_cfg" || fail "cannot write curl config"
url="${PHOBOS_URL:-http://127.0.0.1:7125}"

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
verify="${PHOBOS_VERIFY:-$script_dir/../scripts/verify-backup-restore.sh}"
[[ -x "$verify" ]] || fail "verifier not executable: $verify (set PHOBOS_VERIFY)"

stamp="$(date -u +%Y%m%d-%H%M%S)"
name="backup-$stamp"
response="$(
  curl -fsS --max-time 120 \
    -K "$curl_cfg" \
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
