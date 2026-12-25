#!/usr/bin/env bash
# Build phobos, run it on loopback with the Klippy stub, and profile it under
# load.
set -euo pipefail
# shellcheck source=tools/perf_harness/common.sh
source "$(dirname -- "$0")/common.sh"

ENDPOINT=${1:-/printer/objects/query?heater_bed&toolhead&print_stats}
RATE=${2:-4000}
SECONDS_TO_SAMPLE=${3:-10}
PORT=${PHOBOS_PERF_PORT:-7141}
# There is no default below $HOME, because a run must not depend on anything
# outside the checkout that is not named here.
FLAMEGRAPH=${FLAMEGRAPH_DIR:?set FLAMEGRAPH_DIR to a FlameGraph checkout (see tools/perf_harness/README.md)}
PERF_COMMAND=(perf)
if [[ ${PERF_SUDO:-0} == 1 ]]; then PERF_COMMAND=(sudo -n perf); fi
[[ "$ENDPOINT" == /* && "$ENDPOINT" != *$'\n'* && "$ENDPOINT" != *$'\r'* ]] || { echo 'endpoint must be a single absolute URL path' >&2; exit 1; }
[[ "$SECONDS_TO_SAMPLE" =~ ^[1-9][0-9]*$ ]] || { echo 'seconds must be a positive integer' >&2; exit 1; }
[[ -x "$FLAMEGRAPH/flamegraph.pl" ]] || { echo "FlameGraph not found at $FLAMEGRAPH" >&2; exit 1; }
check_port "$PORT"
new_run profile
OUTPUT=${4:-$PERF_RUN/flamegraph.svg}
SOCK="$PERF_RUN/k.sock"

check_pinned_zig
"${ZIG:-zig}" build --seed=0 --cache-dir .scratch/zig-cache -Doptimize=ReleaseFast -Dprofile --prefix "$PERF_RUN/build"
printf 'build mode: ReleaseFast -Dprofile\n'
mkdir -p "$PERF_RUN/data" "$(dirname -- "$OUTPUT")"
printf '[server]\nhost: 127.0.0.1\nport: %s\nklippy_uds_address: %s\n[machine]\nprovider: none\n[authorization]\ntrusted_clients:\n 127.0.0.1\n[announcements]\ndev_mode: true\n[update_manager]\nenable_auto_refresh: false\nenable_system_updates: false\n' "$PORT" "$SOCK" > "$PERF_RUN/phobos.conf"
start_child uv run --locked --offline python tools/perf_harness/klippy_stub.py "$SOCK" > "$PERF_RUN/stub.log" 2>&1
start_child "$PERF_RUN/build/bin/phobos" -c "$PERF_RUN/phobos.conf" -d "$PERF_ROOT/$PERF_RUN/data" > "$PERF_RUN/phobos.log" 2>&1
SERVER_PID=$PERF_CHILD_PID
wait_ready "$SERVER_PID" "$PORT" klippy

printf 'GET http://127.0.0.1:%s%s\n' "$PORT" "$ENDPOINT" > "$PERF_RUN/targets.txt"
LOAD_INDEX=${#PERF_CHILDREN[@]}
start_child vegeta attack -targets="$PERF_RUN/targets.txt" -rate="$RATE" -duration="$((SECONDS_TO_SAMPLE + 4))s" -max-body=0 -keepalive=true -workers=8 -max-workers=64 > "$PERF_RUN/vegeta.bin" 2> "$PERF_RUN/vegeta.log"
LOAD_PID=$PERF_CHILD_PID
sleep 2

if [[ ${USE_BPFTRACE:-0} == 1 ]]; then
    # Some BSD and macOS hosts have no timeout; Homebrew installs it as
    # gtimeout. Without either, bpftrace runs with no time limit.
    TIMEOUT_CMD=$(command -v timeout || command -v gtimeout || true)
    if [[ -n $TIMEOUT_CMD ]]; then
        run_bpftrace() { "$TIMEOUT_CMD" --signal=INT "$SECONDS_TO_SAMPLE" bpftrace -e "profile:hz:99 /pid == $SERVER_PID/ { @[ustack] = count(); }" -o "$PERF_RUN/bpf.out"; }
    else
        echo 'profile.sh: warning: timeout (or gtimeout) not found; bpftrace runs without a time limit' >&2
        run_bpftrace() { bpftrace -e "profile:hz:99 /pid == $SERVER_PID/ { @[ustack] = count(); }" -o "$PERF_RUN/bpf.out"; }
    fi
    if run_bpftrace; then
        :
    else
        result=$?
        [[ $result == 124 ]] || exit "$result"
    fi
else
    "${PERF_COMMAND[@]}" record -e cycles:u -g --call-graph=fp -F 1999 -o "$PERF_RUN/phobos.perf" -p "$SERVER_PID" -- sleep "$SECONDS_TO_SAMPLE"
fi
load_status=0
wait "$LOAD_PID" || load_status=$?
unset "PERF_CHILDREN[$LOAD_INDEX]"
(( load_status == 0 )) || exit "$load_status"
vegeta report -type=json "$PERF_RUN/vegeta.bin" > "$PERF_RUN/vegeta.json"
jq -e '.success == 1 and .requests > 0' "$PERF_RUN/vegeta.json" >/dev/null

if [[ ${USE_BPFTRACE:-0} == 1 ]]; then
    "$FLAMEGRAPH/stackcollapse-bpftrace.pl" "$PERF_RUN/bpf.out" |
        tee "$PERF_RUN/folded.txt" |
        "$FLAMEGRAPH/flamegraph.pl" --title "phobos $ENDPOINT" --colors java > "$OUTPUT"
else
    "${PERF_COMMAND[@]}" report -i "$PERF_RUN/phobos.perf" --stdio --no-children --call-graph=none > "$PERF_RUN/report.txt"
    "${PERF_COMMAND[@]}" script -i "$PERF_RUN/phobos.perf" |
        tee "$PERF_RUN/stacks.txt" |
        "$FLAMEGRAPH/stackcollapse-perf.pl" |
        tee "$PERF_RUN/folded.txt" |
        "$FLAMEGRAPH/flamegraph.pl" --title "phobos $ENDPOINT" --width 1500 --colors java > "$OUTPUT"
fi
printf 'flamegraph: %s\n' "$OUTPUT"
