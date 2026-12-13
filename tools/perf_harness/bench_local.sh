#!/usr/bin/env bash
# Compare local servers with the same Klippy stub and fresh independent databases.
set -euo pipefail
# shellcheck source=tools/perf_harness/common.sh
source "$(dirname -- "$0")/common.sh"

PORT=${PHOBOS_PERF_PORT:-7140}
MOONRAKER_UNIX_PATH_BYTES=107
MOONRAKER_PYTHON=${MOONRAKER_PYTHON:-vendor/moonraker/.venv/bin/python}
[[ -x "$MOONRAKER_PYTHON" ]] || { echo 'set MOONRAKER_PYTHON to an existing Moonraker environment' >&2; exit 1; }
check_port "$PORT"
new_run bench
REPORT="$PERF_RUN/report.txt"
SOCK="$PERF_RUN/k.sock"
if ! (export LC_ALL=C; (( ${#PERF_ROOT} + ${#SOCK} + 1 <= MOONRAKER_UNIX_PATH_BYTES ))); then
    echo 'checkout path is too long for Moonraker Unix sockets' >&2
    exit 1
fi

log() { printf '%s\n' "$*" | tee -a "$REPORT"; }

# RSS/threads for a child PID. /proc is Linux-only; on a macOS/BSD dev host
# fall back to ps(1) (rss is KiB there too) so idle/loaded lines survive.
proc_status() {
    local pid=$1
    if [[ -r "/proc/$pid/status" ]]; then
        awk '/^(VmRSS|Threads):/ {printf "%s %s %s ", $1, $2, $3}' "/proc/$pid/status"
    else
        local rss threads
        rss=$(ps -o rss= -p "$pid" 2>/dev/null | tr -d ' ' || true)
        threads=$(ps -o thcount= -p "$pid" 2>/dev/null | tr -d ' ' || ps -o nlwp= -p "$pid" 2>/dev/null | tr -d ' ' || true)
        printf 'VmRSS: %s kB Threads: %s ' "${rss:-0}" "${threads:-0}"
    fi
}

bench() {
    printf 'GET %s\n' "$1" |
        vegeta attack -rate="$2" -duration=8s -max-body=0 -timeout=5s -keepalive=true |
        vegeta report -type=json |
        uv run --locked --offline python tools/perf_harness/report.py
}

run_server() {
    local name=$1 rate result
    wait_ready "$SERVER_PID" "$PORT" klippy
    log "######## $name (:$PORT) ########"
    log "idle $(proc_status "$SERVER_PID")"
    for rate in 500 2000 5000; do
        result=$(bench "http://127.0.0.1:$PORT/server/info" "$rate")
        log "server.info @ $rate: $result"
    done
    for rate in 500 2000; do
        result=$(bench "http://127.0.0.1:$PORT/printer/objects/query?heater_bed&toolhead&print_stats" "$rate")
        log "objects.query @ $rate: $result"
    done
    result=$(bench "http://127.0.0.1:$PORT/server/config" 2000)
    log "server.config @ 2000: $result"
    result=$(bench "http://127.0.0.1:$PORT/machine/system_info" 2000)
    log "machine.system_info @ 2000: $result"
    log "loaded $(proc_status "$SERVER_PID")"
}

mkdir -p "$PERF_RUN/phobos" "$PERF_RUN/moonraker/config" "$PERF_RUN/moonraker/logs" "$PERF_RUN/moonraker/misc"
: > "$PERF_RUN/moonraker/misc/usb.ids"
printf '[server]\nhost: 127.0.0.1\nport: %s\nklippy_uds_address: %s\n[machine]\nprovider: none\n[authorization]\ntrusted_clients:\n 127.0.0.1\n[announcements]\ndev_mode: true\n' "$PORT" "$SOCK" > "$PERF_RUN/moonraker/config/moonraker.conf"
cp "$PERF_RUN/moonraker/config/moonraker.conf" "$PERF_RUN/phobos.conf"
printf '[update_manager]\nenable_auto_refresh: false\nenable_system_updates: false\n' >> "$PERF_RUN/phobos.conf"

check_pinned_zig
"${ZIG:-zig}" build --seed=0 --cache-dir .scratch/zig-cache -Doptimize=ReleaseFast --prefix "$PERF_RUN/build"
printf 'build mode: ReleaseFast\n' >> "$REPORT"
start_child uv run --locked --offline python tools/perf_harness/klippy_stub.py "$SOCK" > "$PERF_RUN/stub.log" 2>&1
start_child "$PERF_RUN/build/bin/phobos" -c "$PERF_RUN/phobos.conf" -d "$PERF_ROOT/$PERF_RUN/phobos" > "$PERF_RUN/phobos.log" 2>&1
SERVER_PID=$PERF_CHILD_PID
run_server 'phobos (ReleaseFast)'
stop_child "$SERVER_PID"

# Run Moonraker with its own pinned interpreter directly, not `uv run`:
# without --locked/--with-file, bare `uv run` resolves/syncs whatever
# pyproject/uv.lock it finds (or a default env) with no hash guarantee and
# may write into the project .venv. MOONRAKER_PYTHON is documented as
# "an existing Moonraker environment" — use it as-is (like capture.py
# does for its pinned --with, but here the env is the operator's pinned
# checkout, so no resolver runs at all). --offline only guarded one
# resolution path while the cwd project file still drove the other.
start_child env PYTHONPATH=vendor/moonraker "$MOONRAKER_PYTHON" -m moonraker -d "$PERF_ROOT/$PERF_RUN/moonraker" -u "$PERF_RUN/m.sock" > "$PERF_RUN/moonraker.log" 2>&1
SERVER_PID=$PERF_CHILD_PID
run_server 'Moonraker'
stop_child "$SERVER_PID"
log "report: $REPORT"
