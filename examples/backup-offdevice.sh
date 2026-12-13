#!/usr/bin/env bash
# Scheduled off-device backup for phobos (operator example).
#
# Calls the privileged backup API, checks the RESPONSE (a refused
# backup — e.g. mid-print — must fail the schedule loudly, not exit 0),
# copies the artifact off-device, and verifies the OFF-DEVICE COPY with
# the restore verifier before reporting success. Verifying only the
# local artifact would pass even if scp truncated the transfer, so the
# copy is pulled back (or checksum-compared over SSH when a pull-back
# is not possible) and the pulled-back bytes are verified. A backup
# left only in backup/database/ protects against logical corruption,
# not disk loss or a privileged-caller delete; this script is the
# off-device step docs/BACKUP_RESTORE.md calls for.
#
# Optionally also copies the non-database state a bare-metal restore
# needs (config, logs, content files, dev announcement feeds, timelapse
# rendered videos under the datadir, and the small datadir files
# database backup does not cover) as a timestamped tarball, atomically
# via .incomplete + rename, when PHOBOS_DATADIR is set. The bundle is
# verified after upload like the database copy: it is pulled back (or
# checksum-compared) and must list as a readable tar, so a truncated
# scp fails the schedule instead of landing a silently short bundle.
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
#                      (scp syntax; a trailing slash or a path works)
#   PHOBOS_URL         daemon base URL (default http://127.0.0.1:7125)
#   PHOBOS_VERIFY      path to verify-backup-restore.sh
#                      (default: <repo>/scripts/verify-backup-restore.sh
#                      relative to this script)
#   PHOBOS_DATADIR     optional datadir (e.g. ~/printer_data); when set,
#                      a files bundle (config/, logs/, gcodes/,
#                      .moonraker.uuid, moonraker.asvc, MQTT secrets
#                      file if present, development/announcements,
#                      misc/usb.ids, and timelapse/ rendered videos
#                      when a timelapse dir sits under the datadir) is
#                      tarred and copied alongside the database backup.
#                      A [timelapse] output_path outside the datadir
#                      (the ~/timelapse default) is NOT bundled: set
#                      PHOBOS_DATADIR and keep output_path under it,
#                      or copy that directory separately.
#                      The live database directory is excluded from the
#                      bundle — the API backup above is its consistent
#                      copy; never tar a live SQLite db/WAL by hand.
#                      Symlinked roots (Forge-X points config/logs/gcodes
#                      outside the datadir): tar -h dereferences them, so
#                      the bundle holds the target content, not a dangling
#                      symlink to a host path the restore host lacks.
#   PHOBOS_SECRETS_FILE
#                      optional [secrets] secrets_path override file
#                      (any name/location; ~ expands to $HOME). When set,
#                      it is bundled as secrets-override/<basename> -- the
#                      default globs only match moonraker.*cr*ts names, so
#                      a custom-named override would otherwise be silently
#                      lost (nothing regenerates it). Fails loudly when
#                      the path is missing. An override inside the datadir
#                      already covered by the default globs is skipped
#                      (dedupe by resolved path).
#   PHOBOS_PASSWORD_FILE
#                      optional [mqtt] password_file override file (any
#                      name/location; ~ expands to $HOME). When set, it is
#                      bundled as password-override/<basename> like
#                      PHOBOS_SECRETS_FILE: nothing in the datadir globs
#                      covers it, and the bundle ships config/ which may
#                      reference it. Fails loudly when missing; skipped
#                      when already bundled via datadir root.
#   PHOBOS_TIMELAPSE_OUTPUT_DIR
#                      optional [timelapse] output_path dir outside the
#                      datadir (default ~/timelapse, i.e. NOT in the
#                      bundle). When set it is bundled as
#                      timelapse-output/ with frameNNNNNN.jpg excluded
#                      (finished renders/archives only). Fails loudly
#                      when missing/not a directory. Requires
#                      PHOBOS_DATADIR (the bundle it appends to).
#                      When PHOBOS_DATADIR is unset the run is
#                      database-only and says so loudly: config/,
#                      gcodes/, secrets and renders on the printer
#                      stay unbacked-up (exit 0 only with
#                      PHOBOS_ALLOW_DB_ONLY=1).
#   PHOBOS_NO_PULLBACK=1
#                      skip pulling the copy back; verify by remote
#                      SHA-256 instead (needs sha256sum or shasum on the remote).
#                      The pulled-back verifier remains the stronger
#                      check (it also proves the copy opens).
#
# Schedule outside prints: backup is refused while printing. cron:
#   0 3 * * *  PHOBOS_API_KEY_FILE=/path/to/key PHOBOS_BACKUP_DEST=user@host:/backups/phobos/ examples/backup-offdevice.sh
# systemd timer: OnCalendar=daily + Persistent=true, then alert on a
# non-zero exit — Persistent only proves the timer ran.
#
# The backup file (and the files bundle, which includes the MQTT
# secrets file when present) is a plaintext copy of every store
# secret; the destination must be private (0600 on the copy is
# enforced locally before upload; remote permissions depend on the
# transport/umask — set a private remote dir or encrypt in transit).
set -euo pipefail
export LC_ALL=C
export TZ=UTC

fail() { echo "backup-offdevice: $*" >&2; exit 1; }

# POSIX-safe single-quoting for remote `sh`: bash %q output is not valid
# POSIX sh (it can emit $'..' / \x.. escapes). Quote local words with sq().
sq() { local v=$1; v=${v//\'/\'\\\'\'}; printf "'%s'" "$v"; }
# Local SHA-256 via GNU sha256sum or BSD/macOS shasum (probed, like the
# repo's other scripts); prints only the hex digest. `pipefail` (set
# above) makes a missing/failing tool fail instead of yielding "".
local_sha256() {
    if command -v sha256sum >/dev/null 2>&1; then sha256sum -- "$1"
    elif command -v shasum >/dev/null 2>&1; then shasum -a 256 -- "$1"
    else return 1; fi | awk '{print $1}'
}
# Remote SHA-256: probe sha256sum then shasum on the remote host (BSD
# remotes lack sha256sum). The path travels as a positional parameter
# ($1) to a fixed `sh -c` program, never parsed by the remote shell.
remote_sha256() {
    # shellcheck disable=SC2016 # $1 is the remote sh program's parameter, not local expansion
    local out prog='if command -v sha256sum >/dev/null 2>&1; then sha256sum -- "$1"; elif command -v shasum >/dev/null 2>&1; then shasum -a 256 -- "$1"; else exit 127; fi'
    out="$(ssh "${SSH_OPTS[@]}" -- "$remote_host" "sh -c $(sq "$prog") _ $(sq "$1")")" || return 1
    out="${out%%[[:space:]]*}"
    [[ -n "$out" ]] || return 1
    printf '%s' "$out"
}
# Remote mkdir / mv are passed a whole fixed command with every path
# single-quoted by sq() for POSIX sh (safe: no expansion inside '...').
remote_mkdir() { ssh "${SSH_OPTS[@]}" -- "$remote_host" "mkdir -p -- $(sq "$1")"; }
remote_mv() { ssh "${SSH_OPTS[@]}" -- "$remote_host" "mv -f -- $(sq "$1") $(sq "$2")"; }

# Resolve the key without ever putting it in a process argument:
# PHOBOS_API_KEY_FILE is the cron/systemd path (a 0600 file); a bare
# PHOBOS_API_KEY is still accepted for interactive use. The key goes
# into a mktemp curl config (0600, removed on exit) passed with -K.
api_key=""
if [[ -n "${PHOBOS_API_KEY_FILE:-}" ]]; then
    [[ -f "$PHOBOS_API_KEY_FILE" ]] || fail "PHOBOS_API_KEY_FILE not found: $PHOBOS_API_KEY_FILE"
    # Owner-only check; a 0644 key file is readable by every local
    # user, so refuse it loudly rather than sending it over loopback
    # as if it were secret. GNU stat uses -c %a, BSD/macOS stat -f %Lp
    # (probe both, like verify-backup-restore.sh, so the guard is not
    # silently skipped on BSD/macOS hosts).
    if key_mode="$(stat -c %a -- "$PHOBOS_API_KEY_FILE" 2>/dev/null || stat -f %Lp -- "$PHOBOS_API_KEY_FILE" 2>/dev/null)"; then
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
# Bound every network leg: an unbounded ssh/scp against a hung host
# would hold the cron/systemd slot forever, and each later missed run
# is silent. Connect timeout covers TCP/auth stalls; the outer
# schedule should also set a job timeout (systemd TimeoutStartSec /
# cron `timeout`) for the bulk transfer itself.
SSH_OPTS=(-o BatchMode=yes -o ConnectTimeout=15)
SCP_OPTS=(-o BatchMode=yes -o ConnectTimeout=15)
curl_cfg="$(mktemp)" || fail "cannot create temp curl config"
# Install the cleanup trap before writing the key: every fail() exit
# after this point (bad verifier, refused backup, ...) must remove the
# key-bearing config, not only exits after the later remote-copy setup.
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

base_name="$(basename -- "$backup_path")"
dest_file="${PHOBOS_BACKUP_DEST%/}/$base_name"

remote_copy="$(mktemp)" || fail "cannot create temp verification copy"

# Upload via a remote .incomplete + rename so a partial transfer never
# appears under the final name; scp to a local path (no colon) is a
# plain copy and skips the remote dance.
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

# Verify what actually arrived off-device, not the local original.
# Refuse a silent database-only run early when a datadir-scoped knob was
# configured without PHOBOS_DATADIR (the bundle those knobs feed would
# never be built, and the operator thinks renders/secrets are covered).
if [[ -z "${PHOBOS_DATADIR:-}" && ( -n "${PHOBOS_SECRETS_FILE:-}" || -n "${PHOBOS_PASSWORD_FILE:-}" || -n "${PHOBOS_TIMELAPSE_OUTPUT_DIR:-}" ) ]]; then
  fail "PHOBOS_SECRETS_FILE/PHOBOS_PASSWORD_FILE/PHOBOS_TIMELAPSE_OUTPUT_DIR set but PHOBOS_DATADIR is unset; no files bundle will be built and those files are NOT backed up"
fi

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

# Optional files bundle: config/logs/content/dev-feeds/small datadir
# files database backup does not cover. Skips the live database dir, backup dir
# (already copied above), caches and timelapse *frames* (regenerable /
# ephemeral — see docs/BACKUP_RESTORE.md state inventory). Rendered
# timelapse videos kept under the datadir (e.g. output_path:
# timelapse/) ARE bundled: they are finished user data, not frames.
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
  # config/ is the irreplaceable member (moonraker.conf lives there or in
  # the directory named by --config). Fail before tar/upload, not after
  # the bundle lands off-device under its final name.
  [[ -e "$PHOBOS_DATADIR/config" ]] \
    || fail "files bundle: $PHOBOS_DATADIR/config missing; refusing to ship a bundle without config/ (point PHOBOS_DATADIR at the real datadir, or bundle the --config directory separately)" 
  if [[ -e "$PHOBOS_DATADIR/moonraker.asvc" ]]; then
    bundle_tar_members+=(moonraker.asvc)
  fi
  # MQTT secrets file: name has a dot in it; glob avoids hard-coding
  # the credential filename literal in tooling logs while still
  # bundling it when present (it is secret-bearing like the database).
  # The default name matches both globs, so dedupe by basename: a
  # repeated tar member would silently double-store the file.
  seen_secret=0
  for secret_file in "$PHOBOS_DATADIR"/moonraker.*cr*ts "$PHOBOS_DATADIR"/moonraker.*cret*; do
    [[ -e "$secret_file" ]] || continue
    [[ "$seen_secret" -eq 0 ]] || continue
    seen_secret=1
    bundle_tar_members+=("$(basename -- "$secret_file")")
  done
  secrets_staged=0
  password_staged=0
  timelapse_output_staged=0
  # [secrets] secrets_path override outside the default globs (any file
  # name, any directory): bundle it under secrets-override/<basename> so
  # a restore can place it back at the configured path. Dedupe against
  # files already bundled from the datadir root by resolved path.
  if [[ -n "${PHOBOS_SECRETS_FILE:-}" ]]; then
    secrets_src="$PHOBOS_SECRETS_FILE"
    # shellcheck disable=SC2088 # pattern below matches a literal leading ~, it does not expand
    case "$secrets_src" in
      '~') secrets_src="$HOME" ;;
      '~/'*) secrets_src="$HOME/${secrets_src#'~/'}" ;;
    esac
    [[ -f "$secrets_src" ]] \
      || fail "PHOBOS_SECRETS_FILE is not a file: $PHOBOS_SECRETS_FILE"
    secrets_src_abs="$(python3 -c 'import os,sys; print(os.path.realpath(sys.argv[1]))' -- "$secrets_src")" \
      || fail "cannot resolve PHOBOS_SECRETS_FILE: $PHOBOS_SECRETS_FILE"
    secrets_dup=0
    for bundle_member in "${bundle_tar_members[@]}"; do
      # Only top-level files can already cover the override (dirs and
      # nested members like development/announcements cannot); restrict
      # the dedupe scan to regular roots so a datadir root that resolves
      # to a parent of the override is not mistaken for the override.
      [[ "$bundle_member" != */* ]] || continue
      [[ -f "$PHOBOS_DATADIR/$bundle_member" ]] || continue
      member_abs="$(python3 -c 'import os,sys; print(os.path.realpath(sys.argv[1]))' -- "$PHOBOS_DATADIR/$bundle_member")" || continue
      if [[ "$member_abs" == "$secrets_src_abs" ]]; then
        secrets_dup=1
        break
      fi
    done
    if [[ "$secrets_dup" -eq 0 ]]; then
      mkdir -p -- "$bundle/secrets-override" \
        || fail "cannot create secrets-override staging dir"
      cp -p -- "$secrets_src" "$bundle/secrets-override/$(basename -- "$secrets_src")" \
        || fail "cannot stage PHOBOS_SECRETS_FILE into bundle: $PHOBOS_SECRETS_FILE"
      secrets_staged=1
    else
      echo "backup-offdevice: PHOBOS_SECRETS_FILE already bundled from datadir root; skipping duplicate" >&2
    fi
  fi
  # [mqtt] password_file override outside the datadir globs: bundle it
  # under password-override/<basename> like the secrets override.
  # Dedupe against top-level files already bundled from the datadir.
  if [[ -n "${PHOBOS_PASSWORD_FILE:-}" ]]; then
    password_src="$PHOBOS_PASSWORD_FILE"
    # shellcheck disable=SC2088 # pattern below matches a literal leading ~, it does not expand
    case "$password_src" in
      '~') password_src="$HOME" ;;
      '~/'*) password_src="$HOME/${password_src#'~/'}" ;;
    esac
    [[ -f "$password_src" ]] \
      || fail "PHOBOS_PASSWORD_FILE is not a file: $PHOBOS_PASSWORD_FILE"
    password_src_abs="$(python3 -c 'import os,sys; print(os.path.realpath(sys.argv[1]))' -- "$password_src")" \
      || fail "cannot resolve PHOBOS_PASSWORD_FILE: $PHOBOS_PASSWORD_FILE"
    password_dup=0
    for bundle_member in "${bundle_tar_members[@]}"; do
      [[ "$bundle_member" != */* ]] || continue
      [[ -f "$PHOBOS_DATADIR/$bundle_member" ]] || continue
      member_abs="$(python3 -c 'import os,sys; print(os.path.realpath(sys.argv[1]))' -- "$PHOBOS_DATADIR/$bundle_member")" || continue
      if [[ "$member_abs" == "$password_src_abs" ]]; then
        password_dup=1
        break
      fi
    done
    if [[ "$password_dup" -eq 0 ]]; then
      mkdir -p -- "$bundle/password-override" \
        || fail "cannot create password-override staging dir"
      cp -p -- "$password_src" "$bundle/password-override/$(basename -- "$password_src")" \
        || fail "cannot stage PHOBOS_PASSWORD_FILE into bundle: $PHOBOS_PASSWORD_FILE"
      password_staged=1
    else
      echo "backup-offdevice: PHOBOS_PASSWORD_FILE already bundled from datadir root; skipping duplicate" >&2
    fi
  fi
  # [timelapse] output_path outside the datadir (default ~/timelapse):
  # symlink into the bundle staging area as timelapse-output/ so the
  # finished renders are captured; frames stay excluded below. -h on
  # the append dereferences the link.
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
  # Timelapse renders under the datadir: bundle the finished videos
  # and frame archives, but never frameNNNNNN.jpg capture frames
  # mid-print (regenerable, ephemeral, up to ~136 MiB). The excludes
  # are member-scoped so other frames elsewhere stay covered. Abort
  # on tar read errors (a file vanishing mid-print) rather than
  # shipping a silently short bundle.
  if [[ -d "$PHOBOS_DATADIR/timelapse" ]]; then
    bundle_tar_members+=(timelapse)
  fi
  [[ ${#bundle_tar_members[@]} -gt 0 ]] \
    || fail "files bundle: nothing to bundle under $PHOBOS_DATADIR (no config/, logs/, gcodes/, .moonraker.uuid, moonraker.asvc, MQTT secrets, development/announcements, misc/, or timelapse/)"
  # -h: dereference symlinked roots (Forge-X config/logs/gcodes point
  # outside the datadir) so the bundle holds real content.
  tar -h -C "$PHOBOS_DATADIR" \
      --exclude='database' --exclude='database/*' \
      --exclude='backup' --exclude='backup/*' \
      --exclude='timelapse/frame*.jpg' \
      --exclude='*.db-wal' --exclude='*.db-shm' \
      -cf "$bundle/files-$stamp.tar" \
      "${bundle_tar_members[@]}" \
    || fail "files bundle tar failed under $PHOBOS_DATADIR (members: ${bundle_tar_members[*]})"
  if [[ "$secrets_staged" -eq 1 ]]; then
    tar -rf "$bundle/files-$stamp.tar" -C "$bundle" secrets-override \
      || fail "files bundle append of secrets-override failed"
  fi
  if [[ "$password_staged" -eq 1 ]]; then
    tar -rf "$bundle/files-$stamp.tar" -C "$bundle" password-override \
      || fail "files bundle append of password-override failed"
  fi
  if [[ "$timelapse_output_staged" -eq 1 ]]; then
    tar -h -rf "$bundle/files-$stamp.tar" -C "$bundle" \
        --exclude='timelapse-output/frame*.jpg' \
        timelapse-output \
      || fail "files bundle append of timelapse-output failed"
  fi
  chmod 0600 "$bundle/files-$stamp.tar" || fail "cannot restrict files bundle to 0600"
  # Fail fast, before anything ships off-device: the local tar must list
  # readable and hold config/ content. The post-upload pull-back check
  # below still verifies what actually arrived.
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
  # Verify the bundle that actually arrived, like the database copy:
  # pull it back (or checksum it remotely) and require it to list as a
  # readable tar holding a config/ member. A truncated transfer that
  # lands as a short tar must fail the schedule, not read as success.
  bundle_copy="$(mktemp)" || fail "cannot create temp bundle verification copy"
  remote_copy="$bundle_copy"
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
    # The remote bytes match by checksum; listing the local original
    # proves the tar structure without a pull-back.
    bundle_listing="$(tar -tf "$bundle/files-$stamp.tar" 2>/dev/null)" \
      || fail "files bundle is not a readable tar: $bundle_name"
  fi
  case "$bundle_listing" in
    *$'\n'"config/"*|config/*) ;;
    *) fail "off-device files bundle does not hold config/: $bundle_name" ;;
  esac
  echo "backup-offdevice: files bundle files-$stamp.tar copied and verified (config/logs/content/dev-feeds/timelapse/small datadir files; database excluded — use the API backup)"
else
  # Database-only run: config/, gcodes/, logs/, MQTT secrets/password and
  # timelapse renders on this host are NOT in the off-device copy. An
  # operator scheduling this script without PHOBOS_DATADIR must not read
  # the OK line below as "the printer is backed up". Refuse unless the
  # operator explicitly opted into database-only (PHOBOS_ALLOW_DB_ONLY=1).
  if [[ -z "${PHOBOS_ALLOW_DB_ONLY:-}" ]]; then
    fail "PHOBOS_DATADIR unset: only the database was copied off-device; config/, gcodes/, logs/, secrets/password and timelapse renders on this host are NOT backed up (set PHOBOS_DATADIR to bundle them, or PHOBOS_ALLOW_DB_ONLY=1 to accept a database-only backup)"
  fi
  echo "backup-offdevice: warning: PHOBOS_DATADIR unset and PHOBOS_ALLOW_DB_ONLY=1; database-only backup (config/gcodes/logs/secrets/renders NOT copied)" >&2
fi

echo "backup-offdevice: OK $name -> $PHOBOS_BACKUP_DEST (off-device copy verified)"
