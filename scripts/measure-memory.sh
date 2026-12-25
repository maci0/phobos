#!/usr/bin/env bash
# Measure the memory of an idle ReleaseFast server that runs on its own, and
# of a bare Python interpreter for comparison.
set -euo pipefail
usage() {
    cat <<'USAGE'
Usage: scripts/measure-memory.sh [port]
Build phobos in ReleaseFast and run it idle on 127.0.0.1:<port>. Then
print its resident memory, and that of a bare Python interpreter for
comparison. The default port is 7188. Any port except the production
port 7125 is allowed. $ZIG selects the compiler, which must be 0.17.1.
USAGE
}
case "${1:-}" in
    -h|--help) usage; exit 0 ;;
esac
# shellcheck source=tools/perf_harness/common.sh
source "$(dirname -- "$0")/../tools/perf_harness/common.sh"

PORT=${1:-7188}
check_port "$PORT"
new_run memory
mkdir -p "$PERF_RUN/data"
printf '[server]\nhost: 127.0.0.1\nport: %s\nklippy_uds_address: %s/no-klippy.sock\n[machine]\nprovider: none\n[authorization]\ntrusted_clients:\n 127.0.0.1\n[announcements]\ndev_mode: true\n[update_manager]\nenable_auto_refresh: false\nenable_system_updates: false\n' "$PORT" "$PERF_RUN" > "$PERF_RUN/phobos.conf"
check_pinned_zig
"${ZIG:-zig}" build --seed=0 --cache-dir .scratch/zig-cache -Doptimize=ReleaseFast --prefix "$PERF_RUN/build"
BINARY="$PERF_RUN/build/bin/phobos"
start_child "$BINARY" -c "$PERF_RUN/phobos.conf" -d "$PERF_ROOT/$PERF_RUN/data" > "$PERF_RUN/phobos.log" 2>&1
SERVER_PID=$PERF_CHILD_PID
wait_ready "$SERVER_PID" "$PORT"
sleep 6
kill -0 "$SERVER_PID"

printf 'commit: %s\n' "$(git rev-parse HEAD)"
printf 'build mode: ReleaseFast\n'
bytes=$(wc -c < "$BINARY" | tr -d ' ')
printf 'binary bytes: %s\n' "$bytes"
# Only Linux has /proc. On macOS and BSD, take the numbers from ps and print
# them in the same format, so that logs from both can be compared. smoke.sh
# searches the output for the Python line.
if [[ -r "/proc/$SERVER_PID/status" ]]; then
    awk '/^(VmRSS|VmHWM|VmData|Threads):/' "/proc/$SERVER_PID/status"
else
    rss_kb=$(ps -o rss= -p "$SERVER_PID" 2>/dev/null | tr -d ' ' || true)
    threads=$(ps -o thcount= -p "$SERVER_PID" 2>/dev/null | tr -d ' ' || ps -o nlwp= -p "$SERVER_PID" 2>/dev/null | tr -d ' ' || true)
    [[ -n $rss_kb ]] && printf 'VmRSS: %s kB\n' "$rss_kb"
    [[ -n $threads ]] && printf 'Threads: %s\n' "$threads"
fi
uv run --locked --offline python scripts/python-memory.py
