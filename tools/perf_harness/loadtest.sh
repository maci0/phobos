#!/usr/bin/env bash
# Load an explicitly selected backend. Captures stay under the project scratch directory.
set -euo pipefail
# shellcheck source=tools/perf_harness/common.sh
source "$(dirname -- "$0")/common.sh"

TARGET=${1:?usage: loadtest.sh host:port label [rate] [duration]}
LABEL=${2:?provide a label}
RATE=${3:-200}
DURATION=${4:-15s}
[[ "$TARGET" =~ ^[a-zA-Z0-9.:-]+$ ]] || { echo 'invalid host:port' >&2; exit 1; }
# This script times whatever already serves $TARGET; it builds nothing.
# Warn when the label does not name the shipped mode, so a Debug binary
# cannot stand in for ReleaseFast figures without a visible sign.
case "$LABEL" in
    *ReleaseFast*) ;;
    *) echo "loadtest: warning: label '$LABEL' does not name ReleaseFast; confirm $TARGET is the shipped ReleaseFast build before recording figures (this script builds nothing)" >&2 ;;
esac
# Visible sign beside the figures: persist the label in the run dir so a
# later reader sees which mode was claimed without scrolling the log.
# (TARGET is host:port or host only; the label is the operator's claim,
# the warning above is the check — this script builds nothing to verify.)
new_run load
printf 'target: %s\nlabel: %s\nrate: %s\nduration: %s\n' "$TARGET" "$LABEL" "$RATE" "$DURATION" > "$PERF_RUN/label.txt"
sed "s#TARGET#$TARGET#g" tools/perf_harness/targets.txt |
    vegeta attack -rate="$RATE" -duration="$DURATION" -max-body=0 -timeout=10s -keepalive=true |
    tee "$PERF_RUN/results.bin" |
    vegeta report -type=text
printf 'latency histogram (%s)\n' "$LABEL"
vegeta report '-type=hist[0,1ms,2ms,5ms,10ms,25ms,50ms,100ms]' "$PERF_RUN/results.bin"
