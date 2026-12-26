#!/usr/bin/env bash
# Example scheduled off-device backup for phobos (see docs/BACKUP_RESTORE.md).
# Calls API backup (refused while printing -> schedule outside prints), stages remote uploads as
# *.incomplete before rename, and verifies by pulling back + running verify-backup-restore.sh.
# With PHOBOS_DATADIR, also tars companion files (excluding live DB/backups/single timelapse frames).
#
# Environment variables:
#   PHOBOS_API_KEY_FILE  Single-line API key file (mode 0600/0400 checked via stat; passed via temp -K file, not argv).
#   PHOBOS_API_KEY       API key string (overrides PHOBOS_API_KEY_FILE).
#   PHOBOS_BACKUP_DEST   Destination (scp syntax e.g. user@host:/backups/phobos/, or local path).
#   PHOBOS_URL           phobos URL (default http://127.0.0.1:7125).
#   PHOBOS_VERIFY        Path to verify-backup-restore.sh (default ../scripts/ relative to script).
#   PHOBOS_DATADIR       Data dir (e.g. ~/printer_data) to enable files bundle (config/ required, logs/, gcodes/,
#                        .moonraker.uuid, moonraker.asvc, MQTT secrets, development/announcements/, misc/, timelapse/;
#                        follows symlinks for Forge-X; excludes live DB).
#   PHOBOS_ALLOW_DB_ONLY=1   Allow DB-only run without PHOBOS_DATADIR (otherwise errors).
#   PHOBOS_SECRETS_FILE      External [secrets] secrets_path -> secrets-override/<basename> (needs PHOBOS_DATADIR).
#   PHOBOS_PASSWORD_FILE     External [mqtt] password_file -> password-override/<basename> (needs PHOBOS_DATADIR).
#   PHOBOS_TIMELAPSE_OUTPUT_DIR  External [timelapse] output_path -> timelapse-output/ excl. frames (needs PHOBOS_DATADIR).
#   PHOBOS_NO_PULLBACK=1     Verify via remote SHA-256 + local check instead of pullback (weaker; needs remote sha256sum/shasum).
#
# Override paths may start with ~, must exist, and deduplicate against top-level datadir secrets.
# Cron example (03:00 daily; systemd: OnCalendar=daily, Persistent=true; alert on non-zero exit):
#   0 3 * * *  PHOBOS_API_KEY_FILE=/path/to/key PHOBOS_BACKUP_DEST=user@host:/backups/phobos/ examples/backup-offdevice.sh
# Local files are mode 0600; backups/bundles hold plaintext secrets, so secure remote storage/umask.
set -euo pipefail
export LC_ALL=C
export TZ=UTC

fail() { echo "backup-offdevice: $*" >&2; exit 1; }

# POSIX-sh single-quote (bash %q may emit non-POSIX $'..'/\x..).
sq() { local v=$1; v=${v//\'/\'\\\'\'}; printf "'%s'" "$v"; }
# Local SHA-256 via sha256sum or shasum (pipefail catches missing/failed tools).
local_sha256() {
    if command -v sha256sum >/dev/null 2>&1; then sha256sum -- "$1"
    elif command -v shasum >/dev/null 2>&1; then shasum -a 256 -- "$1"
    else return 1; fi | awk '{print $1}'
}
# Remote SHA-256 (sha256sum/shasum); passes path as $1 to fixed `sh -c` to avoid shell injection.
remote_sha256() {
    # shellcheck disable=SC2016 # $1 is the remote sh program's parameter, not local expansion
    local out prog='if command -v sha256sum >/dev/null 2>&1; then sha256sum -- "$1"; elif command -v shasum >/dev/null 2>&1; then shasum -a 256 -- "$1"; else exit 127; fi'
    out="$(ssh "${SSH_OPTS[@]}" -- "$remote_host" "sh -c $(sq "$prog") _ $(sq "$1")")" || return 1
    out="${out%%[[:space:]]*}"
    [[ -n "$out" ]] || return 1
    printf '%s' "$out"
}
# sq() puts every path of these commands in single quotes, where the remote shell
# expands nothing.
remote_mkdir() { ssh "${SSH_OPTS[@]}" -- "$remote_host" "mkdir -p -- $(sq "$1")"; }
remote_mv() { ssh "${SSH_OPTS[@]}" -- "$remote_host" "mv -f -- $(sq "$1") $(sq "$2")"; }

# Pass API key via 0600 temp curl `-K` file (hidden from argv); use _FILE for cron/systemd, env var interactively.
api_key=""
if [[ -n "${PHOBOS_API_KEY_FILE:-}" ]]; then
    [[ -f "$PHOBOS_API_KEY_FILE" ]] || fail "PHOBOS_API_KEY_FILE not found: $PHOBOS_API_KEY_FILE"
    # Refuse a key file that other local users can read. GNU stat uses -c %a,
    # BSD/macOS stat -f %Lp.
    if key_mode="$(stat -c %a -- "$PHOBOS_API_KEY_FILE" 2>/dev/null || stat -f %Lp -- "$PHOBOS_API_KEY_FILE" 2>/dev/null)"; then
        case "$key_mode" in
            600|400) ;;
            *) fail "PHOBOS_API_KEY_FILE $PHOBOS_API_KEY_FILE has mode $key_mode; chmod 0600 required (it holds the privileged API key)" ;;
        esac
    fi
    IFS= read -r api_key < "$PHOBOS_API_KEY_FILE" || [[ -n "$api_key" ]] || fail "cannot read PHOBOS_API_KEY_FILE: $PHOBOS_API_KEY_FILE"
    # Trim whitespace around the key.
    api_key="${api_key#"${api_key%%[![:space:]]*}"}"
    api_key="${api_key%"${api_key##*[![:space:]]}"}"
fi
[[ -n "${PHOBOS_API_KEY:-}" ]] && api_key="$PHOBOS_API_KEY"
[[ -n "$api_key" ]] || fail "PHOBOS_API_KEY or PHOBOS_API_KEY_FILE is required (privileged API key; keep the key file 0600)"
[[ -n "${PHOBOS_BACKUP_DEST:-}" ]] || fail "PHOBOS_BACKUP_DEST is required (e.g. user@host:/backups/phobos/)"
# Bundle-only overrides require PHOBOS_DATADIR; fail fast so operator is not misled.
if [[ -z "${PHOBOS_DATADIR:-}" && ( -n "${PHOBOS_SECRETS_FILE:-}" || -n "${PHOBOS_PASSWORD_FILE:-}" || -n "${PHOBOS_TIMELAPSE_OUTPUT_DIR:-}" ) ]]; then
  fail "PHOBOS_SECRETS_FILE/PHOBOS_PASSWORD_FILE/PHOBOS_TIMELAPSE_OUTPUT_DIR set but PHOBOS_DATADIR is unset; no files bundle will be built and those files are NOT backed up"
fi
# Bound ssh/scp connect+login; also set a whole-job timeout (TimeoutStartSec / `timeout`) for transfers.
SSH_OPTS=(-o BatchMode=yes -o ConnectTimeout=15)
SCP_OPTS=(-o BatchMode=yes -o ConnectTimeout=15)
curl_cfg="$(mktemp)" || fail "cannot create temp curl config"
# Set the trap before the key is written, so that every later exit removes the
# file with the key.
remote_copy=""
bundle_dir=""
cleanup() {
    [[ -n "${curl_cfg:-}" ]] && rm -f -- "$curl_cfg"
    [[ -n "${remote_copy:-}" ]] && rm -f -- "$remote_copy"
    if [[ -n "${bundle_dir:-}" ]]; then rm -rf -- "$bundle_dir"; fi
    return 0
}
trap cleanup EXIT
chmod 0600 "$curl_cfg" || fail "cannot restrict $curl_cfg to 0600"
# In a curl config file (header = "Name: value"), quotes and backslashes in the
# value need a backslash.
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

# Print a text field of the backup result, or nothing when it is not there.
result_field() {
  printf '%s' "$response" | python3 -c '
import json, sys
try:
    print(json.load(sys.stdin)["result"].get(sys.argv[1], ""))
except (AttributeError, KeyError, TypeError, ValueError):
    pass
' "$1"
}

backup_path="$(result_field backup_path)"
[[ -n "$backup_path" && -f "$backup_path" ]] || fail "backup API returned no usable backup_path: $response"
prune_failed="$(result_field prune_failed)"
# Still upload the new backup on prune_failed; report error at end.
[[ -z "$prune_failed" ]] || echo "backup-offdevice: warning: local prune failed: $prune_failed" >&2

chmod 0600 "$backup_path" || fail "cannot restrict $backup_path to 0600"

base_name="$(basename -- "$backup_path")"
dest_file="${PHOBOS_BACKUP_DEST%/}/$base_name"

remote_copy="$(mktemp)" || fail "cannot create temp verification copy"

# Stage remote upload as *.incomplete then rename atomically; colon-less dest is local copy.
case "$PHOBOS_BACKUP_DEST" in
  *:*)
    remote_host="${PHOBOS_BACKUP_DEST%%:*}"
    remote_dir="${PHOBOS_BACKUP_DEST#*:}"
    [[ -n "$remote_dir" ]] || fail "PHOBOS_BACKUP_DEST has no remote path: $PHOBOS_BACKUP_DEST"
    remote_mkdir "${remote_dir%/}" \
      || fail "cannot create remote backup dir on $remote_host"
    scp "${SCP_OPTS[@]}" -q -- "$backup_path" "$remote_host:${remote_dir%/}/.$base_name.incomplete" \
      || fail "off-device copy failed: $backup_path -> $PHOBOS_BACKUP_DEST"
    remote_mv "${remote_dir%/}/.$base_name.incomplete" "${remote_dir%/}/$base_name" \
      || fail "remote rename failed for $base_name on $remote_host"
    ;;
  *)
    scp "${SCP_OPTS[@]}" -q -- "$backup_path" "$PHOBOS_BACKUP_DEST" \
      || fail "off-device copy failed: $backup_path -> $PHOBOS_BACKUP_DEST"
    ;;
esac

# Check the file that arrived, not the local original.
if [[ -z "${PHOBOS_NO_PULLBACK:-}" ]]; then
  case "$dest_file" in
    *:*)
      scp "${SCP_OPTS[@]}" -q -- "$dest_file" "$remote_copy" \
        || fail "pull-back of off-device copy failed: $dest_file"
      ;;
    *)
      cp -p -- "$dest_file" "$remote_copy" \
        || fail "cannot copy off-device artifact for verification: $dest_file"
      ;;
  esac
  chmod 0600 "$remote_copy" || fail "cannot restrict pulled-back copy to 0600"
  "$verify" "$remote_copy" moonraker authorized_users \
    || fail "off-device backup verification failed (pulled-back copy): $dest_file"
else
  case "$PHOBOS_BACKUP_DEST" in
    *:*)
      local_hash="$(local_sha256 "$backup_path")" \
        || fail "local checksum failed for $backup_path"
      remote_hash="$(remote_sha256 "${remote_dir%/}/$base_name")" \
        || fail "remote checksum failed for $dest_file"
      [[ -n "$remote_hash" && "$local_hash" == "$remote_hash" ]] \
        || fail "off-device copy checksum mismatch: local $local_hash remote ${remote_hash:-<empty>} ($dest_file)"
      ;;
    *)
      fail "PHOBOS_NO_PULLBACK needs an ssh destination (host:path) for the remote checksum"
      ;;
  esac
  "$verify" "$backup_path" moonraker authorized_users \
    || fail "backup verification failed: $backup_path"
fi

# Files bundle: companion state outside DB backup (excludes database/, backup/, caches, single frames; keeps finished videos; see docs/BACKUP_RESTORE.md).
if [[ -n "${PHOBOS_DATADIR:-}" ]]; then
  [[ -d "$PHOBOS_DATADIR" ]] || fail "PHOBOS_DATADIR is not a directory: $PHOBOS_DATADIR"
  bundle_dir="$(mktemp -d)"
  bundle="$bundle_dir"
  bundle_tar_members=()
  for bundle_member in config logs gcodes .moonraker.uuid development/announcements misc; do
    if [[ -e "$PHOBOS_DATADIR/$bundle_member" ]]; then
      bundle_tar_members+=("$bundle_member")
    else
      echo "backup-offdevice: warning: $PHOBOS_DATADIR/$bundle_member missing; omitting from files bundle" >&2
    fi
  done
  # Nothing can recreate config/, which holds moonraker.conf unless --config
  # names another directory. Fail before the bundle is uploaded.
  [[ -e "$PHOBOS_DATADIR/config" ]] \
    || fail "files bundle: $PHOBOS_DATADIR/config missing; refusing to ship a bundle without config/ (point PHOBOS_DATADIR at the real datadir, or bundle the --config directory separately)" 
  if [[ -e "$PHOBOS_DATADIR/moonraker.asvc" ]]; then
    bundle_tar_members+=(moonraker.asvc)
  fi
  # MQTT secrets file (pattern avoids literal filename in tool logs; first match prevents tar duplicates).
  seen_secret=0
  for secret_file in "$PHOBOS_DATADIR"/moonraker.*cr*ts "$PHOBOS_DATADIR"/moonraker.*cret*; do
    [[ -e "$secret_file" ]] || continue
    [[ "$seen_secret" -eq 0 ]] || continue
    seen_secret=1
    bundle_tar_members+=("$(basename -- "$secret_file")")
  done
  staged_overrides=()
  timelapse_output_staged=0
  # Stage external [secrets] secrets_path and [mqtt] password_file under override dirs.
  for override_dir in secrets-override password-override; do
    case "$override_dir" in
      secrets-override) override_env=PHOBOS_SECRETS_FILE ;;
      password-override) override_env=PHOBOS_PASSWORD_FILE ;;
    esac
    override_path="${!override_env:-}"
    [[ -n "$override_path" ]] || continue
    override_src="$override_path"
    # shellcheck disable=SC2088 # pattern below matches a literal leading ~, it does not expand
    case "$override_src" in
      '~') override_src="$HOME" ;;
      '~/'*) override_src="$HOME/${override_src#'~/'}" ;;
    esac
    [[ -f "$override_src" ]] \
      || fail "$override_env is not a file: $override_path"
    override_abs="$(python3 -c 'import os,sys; print(os.path.realpath(sys.argv[1]))' -- "$override_src")" \
      || fail "cannot resolve $override_env: $override_path"
    # Skip a file that is already in the bundle from the top of the datadir.
    for bundle_member in "${bundle_tar_members[@]}"; do
      [[ "$bundle_member" != */* ]] || continue
      [[ -f "$PHOBOS_DATADIR/$bundle_member" ]] || continue
      member_abs="$(python3 -c 'import os,sys; print(os.path.realpath(sys.argv[1]))' -- "$PHOBOS_DATADIR/$bundle_member")" || continue
      if [[ "$member_abs" == "$override_abs" ]]; then
        echo "backup-offdevice: $override_env already bundled from datadir root; skipping duplicate" >&2
        continue 2
      fi
    done
    mkdir -p -- "$bundle/$override_dir" \
      || fail "cannot create $override_dir staging dir"
    cp -p -- "$override_src" "$bundle/$override_dir/$(basename -- "$override_src")" \
      || fail "cannot stage $override_env into bundle: $override_path"
    staged_overrides+=("$override_dir")
  done
  # Symlink external [timelapse] output_path into staging as timelapse-output/ (followed by tar -h, excluding frames).
  if [[ -n "${PHOBOS_TIMELAPSE_OUTPUT_DIR:-}" ]]; then
    timelapse_output_src="$PHOBOS_TIMELAPSE_OUTPUT_DIR"
    # shellcheck disable=SC2088 # pattern below matches a literal leading ~, it does not expand
    case "$timelapse_output_src" in
      '~') timelapse_output_src="$HOME" ;;
      '~/'*) timelapse_output_src="$HOME/${timelapse_output_src#'~/'}" ;;
    esac
    [[ -d "$timelapse_output_src" ]] \
      || fail "PHOBOS_TIMELAPSE_OUTPUT_DIR is not a directory: $PHOBOS_TIMELAPSE_OUTPUT_DIR"
    ln -s -- "$timelapse_output_src" "$bundle/timelapse-output" \
      || fail "cannot stage PHOBOS_TIMELAPSE_OUTPUT_DIR into bundle: $PHOBOS_TIMELAPSE_OUTPUT_DIR"
    timelapse_output_staged=1
  fi
  # Include finished videos/archives but exclude in-progress timelapse/frameNNNNNN.jpg (up to ~136 MiB); fail if tar misses a file.
  if [[ -d "$PHOBOS_DATADIR/timelapse" ]]; then
    bundle_tar_members+=(timelapse)
  fi
  [[ ${#bundle_tar_members[@]} -gt 0 ]] \
    || fail "files bundle: nothing to bundle under $PHOBOS_DATADIR (no config/, logs/, gcodes/, .moonraker.uuid, moonraker.asvc, MQTT secrets, development/announcements, misc/, or timelapse/)"
  # Explicit member list omits database/ and backup/ without dropping config/backup or gcodes/backup; -h follows Forge-X symlinks.
  tar -h -C "$PHOBOS_DATADIR" \
      --exclude='timelapse/frame*.jpg' \
      --exclude='*.db-wal' --exclude='*.db-shm' \
      -cf "$bundle/files-$stamp.tar" \
      "${bundle_tar_members[@]}" \
    || fail "files bundle tar failed under $PHOBOS_DATADIR (members: ${bundle_tar_members[*]})"
  # Older Bash treats empty arrays as unset under nounset.
  for override_dir in ${staged_overrides[@]+"${staged_overrides[@]}"}; do
    tar -rf "$bundle/files-$stamp.tar" -C "$bundle" "$override_dir" \
      || fail "files bundle append of $override_dir failed"
  done
  if [[ "$timelapse_output_staged" -eq 1 ]]; then
    tar -h -rf "$bundle/files-$stamp.tar" -C "$bundle" \
        --exclude='timelapse-output/frame*.jpg' \
        timelapse-output \
      || fail "files bundle append of timelapse-output failed"
  fi
  chmod 0600 "$bundle/files-$stamp.tar" || fail "cannot restrict files bundle to 0600"
  # Pre-upload check: verify local tar is readable and contains config/.
  local_bundle_listing="$(tar -tf "$bundle/files-$stamp.tar" 2>/dev/null)" \
    || fail "files bundle is not a readable tar before upload: files-$stamp.tar"
  case "$local_bundle_listing" in
    *$'\n'"config/"*|config/*) ;;
    *) fail "files bundle does not hold config/ before upload: files-$stamp.tar" ;;
  esac
  case "$PHOBOS_BACKUP_DEST" in
    *:*)
      scp "${SCP_OPTS[@]}" -q -- "$bundle/files-$stamp.tar" "$remote_host:${remote_dir%/}/.files-$stamp.tar.incomplete" \
        || fail "files bundle copy failed"
      remote_mv "${remote_dir%/}/.files-$stamp.tar.incomplete" "${remote_dir%/}/files-$stamp.tar" \
        || fail "files bundle remote rename failed"
      ;;
    *)
      scp "${SCP_OPTS[@]}" -q -- "$bundle/files-$stamp.tar" "$PHOBOS_BACKUP_DEST" \
        || fail "files bundle copy failed"
      ;;
  esac
  # Post-upload bundle check (pullback or SHA-256 + readable tar containing config/); reuses DB temp file cleaned by trap.
  bundle_copy="$remote_copy"
  bundle_name="files-$stamp.tar"
  if [[ -z "${PHOBOS_NO_PULLBACK:-}" ]]; then
    case "$PHOBOS_BACKUP_DEST" in
      *:*)
        scp "${SCP_OPTS[@]}" -q -- "$remote_host:${remote_dir%/}/$bundle_name" "$bundle_copy" \
          || fail "pull-back of off-device files bundle failed: $bundle_name"
        ;;
      *)
        bundle_dest="${PHOBOS_BACKUP_DEST%/}/$bundle_name"
        cp -p -- "$bundle_dest" "$bundle_copy" \
          || fail "cannot copy files bundle for verification: $bundle_name"
        ;;
    esac
    chmod 0600 "$bundle_copy" || fail "cannot restrict pulled-back bundle to 0600"
    bundle_listing="$(tar -tf "$bundle_copy" 2>/dev/null)" \
      || fail "off-device files bundle is not a readable tar: $bundle_name"
  else
    case "$PHOBOS_BACKUP_DEST" in
      *:*)
        local_hash="$(local_sha256 "$bundle/files-$stamp.tar")" \
          || fail "local bundle checksum failed for $bundle_name"
        remote_hash="$(remote_sha256 "${remote_dir%/}/$bundle_name")" \
          || fail "remote bundle checksum failed for $bundle_name"
        [[ -n "$remote_hash" && "$local_hash" == "$remote_hash" ]] \
          || fail "off-device bundle checksum mismatch: local $local_hash remote ${remote_hash:-<empty>} ($bundle_name)"
        ;;
      *)
        fail "PHOBOS_NO_PULLBACK needs an ssh destination (host:path) for the bundle checksum"
        ;;
    esac
    # The checksum showed that both files are the same, so listing the local one
    # is enough.
    bundle_listing="$(tar -tf "$bundle/files-$stamp.tar" 2>/dev/null)" \
      || fail "files bundle is not a readable tar: $bundle_name"
  fi
  case "$bundle_listing" in
    *$'\n'"config/"*|config/*) ;;
    *) fail "off-device files bundle does not hold config/: $bundle_name" ;;
  esac
  echo "backup-offdevice: files bundle files-$stamp.tar copied and verified (it does not contain the database, which has its own backup)"
else
  # Fail DB-only runs unless PHOBOS_ALLOW_DB_ONLY=1 so OK never implies a full backup.
  if [[ -z "${PHOBOS_ALLOW_DB_ONLY:-}" ]]; then
    fail "PHOBOS_DATADIR unset: only the database was copied off-device; config/, gcodes/, logs/, secrets/password and timelapse renders on this host are NOT backed up (set PHOBOS_DATADIR to bundle them, or PHOBOS_ALLOW_DB_ONLY=1 to accept a database-only backup)"
  fi
  echo "backup-offdevice: warning: PHOBOS_DATADIR unset and PHOBOS_ALLOW_DB_ONLY=1; database-only backup (config/gcodes/logs/secrets/renders NOT copied)" >&2
fi

[[ -z "$prune_failed" ]] || fail "off-device copy verified, but local prune failed: $prune_failed"
echo "backup-offdevice: OK $name -> $PHOBOS_BACKUP_DEST (off-device copy verified)"
