#!/usr/bin/env bash
# A measurement that fails must still stop all processes that it started. This
# script starts two and then fails; smoke.sh checks that they are gone.
set -euo pipefail
ROOT=$(cd -- "$(dirname -- "$0")" && pwd)
while [[ ! -f "$ROOT/build.zig.zon" ]]; do
    [[ $ROOT != / ]] || exit 1
    ROOT=$(dirname -- "$ROOT")
done
# shellcheck source=tools/perf_harness/common.sh
source "$ROOT/tools/perf_harness/common.sh"
: "${PERF_FAKE_PIDS:?}"
new_run cleanup-failure
# The place of sleep depends on the system, so take it from PATH.
real_sleep=$(command -v sleep)
for _ in 1 2; do
    start_child "$real_sleep" 60
    printf '%s\n' "$PERF_CHILD_PID" >> "$PERF_FAKE_PIDS"
done
false
