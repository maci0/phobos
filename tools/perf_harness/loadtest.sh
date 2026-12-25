#!/usr/bin/env bash
# Send load to the server that is named on the command line. The results stay
# in .scratch/.
set -euo pipefail
# shellcheck source=tools/perf_harness/common.sh
source "$(dirname -- "$0")/common.sh"

TARGET=${1:?usage: loadtest.sh host:port label [rate] [duration]}
LABEL=${2:?provide a label}
RATE=${3:-200}
DURATION=${4:-15s}
[[ "$TARGET" =~ ^[a-zA-Z0-9.:-]+$ ]] || { echo 'invalid host:port' >&2; exit 1; }
# This script builds nothing and measures the server that already runs at
# $TARGET. If the label does not say ReleaseFast, print a warning, so that
# nobody takes the numbers of a Debug build for those of a release.
case "$LABEL" in
    *ReleaseFast*) ;;
    *) echo "loadtest: warning: label '$LABEL' does not say ReleaseFast. This script builds nothing: make sure that $TARGET runs the released ReleaseFast build before you record its numbers" >&2 ;;
esac
# Save the label next to the results, so that a later reader sees which build
# was measured without searching the log. The label is only what the caller
# says; the script cannot check it. TARGET is host:port or only a host.
new_run load
printf 'target: %s\nlabel: %s\nrate: %s\nduration: %s\n' "$TARGET" "$LABEL" "$RATE" "$DURATION" > "$PERF_RUN/label.txt"
sed "s#TARGET#$TARGET#g" tools/perf_harness/targets.txt |
    vegeta attack -rate="$RATE" -duration="$DURATION" -max-body=0 -timeout=10s -keepalive=true |
    tee "$PERF_RUN/results.bin" |
    vegeta report -type=text
printf 'latency histogram (%s)\n' "$LABEL"
vegeta report '-type=hist[0,1ms,2ms,5ms,10ms,25ms,50ms,100ms]' "$PERF_RUN/results.bin"
