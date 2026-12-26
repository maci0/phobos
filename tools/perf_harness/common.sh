#!/usr/bin/env bash
# Shared setup for local perf scripts (isolates outputs per run; pins locale/TZ for deterministic output).
export LC_ALL=C
export TZ=UTC

PERF_ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
while [[ ! -f "$PERF_ROOT/build.zig.zon" ]]; do
    [[ "$PERF_ROOT" != / ]] || { echo 'build.zig.zon not found' >&2; exit 1; }
    PERF_ROOT=$(dirname -- "$PERF_ROOT")
done
cd -- "$PERF_ROOT" || exit
# Honor explicit SOURCE_DATE_EPOCH (incl. 0); else use checkout HEAD timestamp (placed after cd).
if [[ -z ${SOURCE_DATE_EPOCH:-} ]]; then
    SOURCE_DATE_EPOCH=$(git log -1 --format=%ct HEAD 2>/dev/null || printf '0')
    export SOURCE_DATE_EPOCH
fi
[[ $SOURCE_DATE_EPOCH =~ ^[0-9]+$ ]] || { echo "common.sh: SOURCE_DATE_EPOCH must be a non-negative integer (got '$SOURCE_DATE_EPOCH')" >&2; exit 1; }
# Isolate Zig global cache in checkout (honors caller XDG_CACHE_HOME; see scripts/build-release.sh).
export XDG_CACHE_HOME="${XDG_CACHE_HOME:-$PWD/.scratch/zig-global-cache}"
mkdir -p -- "$XDG_CACHE_HOME"
# Check uv early before building (warn on version mismatch here; scripts/check.sh enforces exact pin).
# shellcheck disable=SC2016 # literal $(...) instruction for the user, not an expansion here
command -v uv >/dev/null 2>&1 || { echo 'common.sh: uv not found. Fetch the pinned uv into this checkout: export PATH="$(scripts/setup-ci-uv.sh):$PATH" (or install uv from https://docs.astral.sh/uv/getting-started/installation/ and run: uv sync --locked)' >&2; exit 1; }
uv_version="$(uv --version 2>/dev/null || true)"
[[ "$uv_version" == "uv 0.14.0 "* ]] || echo "common.sh: warning: uv version is '${uv_version:-unknown}', expected 0.14.0 (pinned in .github/actions/setup/action.yml); the measurements may differ from CI" >&2

# Require pinned Zig 0.17.1 before every perf `zig build` (fake zig in smoke test also reports 0.17.1).
check_pinned_zig() {
    local zig_bin="${ZIG:-zig}" zig_ver
    command -v "$zig_bin" >/dev/null 2>&1 || { echo "common.sh: zig not found ('$zig_bin'). Install Zig 0.17.1 (see CONTRIBUTING.md section 1) or fetch the pinned toolchain: export PATH=\"\$(scripts/setup-ci-zig.sh):\$PATH\"." >&2; return 1; }
    zig_ver="$("$zig_bin" version 2>/dev/null)" || { echo "common.sh: '$zig_bin version' failed, so it is not known to be Zig 0.17.1." >&2; return 1; }
    [[ "$zig_ver" == 0.17.1 ]] || { echo "common.sh: zig version is $zig_ver, expected 0.17.1 (pinned in build.zig.zon). Set ZIG to the pinned toolchain (scripts/setup-ci-zig.sh fetches it into .scratch/toolchains/)." >&2; return 1; }
}

PERF_CHILDREN=()
PERF_STOP_TIMEOUT_SECONDS=5
PERF_READY_TIMEOUT_SECONDS=30

start_child() {
    "$@" &
    PERF_CHILD_PID=$!
    PERF_CHILDREN+=("$PERF_CHILD_PID")
}

stop_child() {
    local pid=$1 index deadline
    [[ "$pid" =~ ^[1-9][0-9]*$ ]] || return 1
    for index in "${!PERF_CHILDREN[@]}"; do
        if [[ "${PERF_CHILDREN[$index]}" == "$pid" ]]; then
            kill "$pid" 2>/dev/null || true
            deadline=$((SECONDS + PERF_STOP_TIMEOUT_SECONDS))
            while kill -0 "$pid" 2>/dev/null; do
                if (( SECONDS >= deadline )); then
                    kill -KILL "$pid" 2>/dev/null || true
                    break
                fi
                sleep 0.1
            done
            wait "$pid" 2>/dev/null || true
            unset 'PERF_CHILDREN[index]'
            return 0
        fi
    done
    return 1
}

cleanup_children() {
    local pid
    for pid in "${PERF_CHILDREN[@]}"; do
        stop_child "$pid"
    done
}

new_run() {
    mkdir -p .scratch
    PERF_RUN=$(mktemp -d ".scratch/$1-XXXXXX")
    trap cleanup_children EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    printf 'captures: %s\n' "$PERF_RUN"
}

check_port() {
    [[ "$1" =~ ^[1-9][0-9]{0,4}$ && "$1" -le 65535 && "$1" -ne 7125 ]] || {
        echo 'use a non-production TCP port between 1 and 65535' >&2
        return 1
    }
    if curl -s --connect-timeout 1 --max-time 1 "http://127.0.0.1:$1/" -o /dev/null; then
        echo "port $1 already serves HTTP" >&2
        return 1
    fi
}

wait_ready() {
    local pid=$1 port=$2 deadline=$((SECONDS + PERF_READY_TIMEOUT_SECONDS))
    while (( SECONDS < deadline )); do
        kill -0 "$pid" 2>/dev/null || { echo 'server exited before readiness' >&2; return 1; }
        if curl -fsS --connect-timeout 1 --max-time 1 "http://127.0.0.1:$port/server/info" -o "$PERF_RUN/server-info.json" 2>/dev/null; then
            if [[ ${3:-http} == http ]] || jq -e '.result.klippy_state == "ready"' "$PERF_RUN/server-info.json" >/dev/null; then
                kill -0 "$pid" 2>/dev/null
                return
            fi
        fi
        sleep 0.1
    done
    echo 'server readiness timed out' >&2
    return 1
}
