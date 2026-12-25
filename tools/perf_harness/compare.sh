#!/usr/bin/env sh
# Send the same load to two Moonraker-compatible servers, for example Moonraker
# and phobos, one after the other. Both must run on the same hardware, or the
# numbers cannot be compared.
#
# Start both servers on that host, on two ports or swapped onto one port, then
# run:
#   tools/perf_harness/compare.sh <hostA:portA> <labelA> <hostB:portB> <labelB> [rate] [dur]
#
# For each server this prints the requests per second, the share of successful
# requests and the latency percentiles.
set -eu
export LC_ALL=C
export TZ=UTC
# sh has no pipefail, so every step writes a file and is checked by itself.
A="${1:?usage: compare.sh hostA:portA labelA hostB:portB labelB [rate] [dur]}"
LA="${2:?provide labelA}"; B="${3:?provide hostB:portB}"; LB="${4:?provide labelB}"
RATE="${5:-200}"; DUR="${6:-15s}"
case "$A:$B" in *[!A-Za-z0-9.:-]*|'':*) echo 'compare: invalid host:port' >&2; exit 1 ;; esac
command -v vegeta >/dev/null 2>&1 || { echo 'compare: vegeta not found. Install the pinned Vegeta (scripts/install-vegeta.sh) or run scripts/check.sh first.' >&2; exit 1; }
DIR="$(dirname "$0")"
WORK=$(mktemp -d "${TMPDIR:-/tmp}/compare.XXXXXX")
trap 'rm -rf -- "$WORK"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

run() {
  target="$1"; label="$2"
  case "$label" in
    *ReleaseFast*) ;;
    *) echo "compare: warning: label '$label' does not say ReleaseFast. This script builds nothing: make sure that $target runs the released ReleaseFast build before you record its numbers" >&2 ;;
  esac
  echo "================ $label  ($target, $RATE req/s, $DUR) ================"
  sed "s#TARGET#${target}#g" "$DIR/targets.txt" > "$WORK/targets"
  vegeta attack -targets="$WORK/targets" -rate="$RATE" -duration="$DUR" -max-body=0 -timeout=10s -keepalive=true > "$WORK/raw" ||
    { echo "compare: vegeta attack failed for $target" >&2; exit 1; }
  vegeta report -type=text "$WORK/raw" > "$WORK/report" ||
    { echo "compare: vegeta report failed for $target" >&2; exit 1; }
  grep -iE 'Requests|Latencies|Success|Throughput' "$WORK/report"
  echo
}

run "$A" "$LA"
run "$B" "$LB"
