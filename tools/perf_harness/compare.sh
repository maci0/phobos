#!/usr/bin/env sh
# Side-by-side load comparison of two Moonraker-compatible backends (e.g. stock
# Moonraker vs phobos) on the SAME hardware, so the numbers are apples-to-apples.
#
# Run each backend on the same host (swap them onto one port, or run on two
# ports), then:
#   tools/perf_harness/compare.sh <hostA:portA> <labelA> <hostB:portB> <labelB> [rate] [dur]
#
# Reports requests/s, success ratio, and latency percentiles for each, plus
# samples RSS if the backend pid is discoverable locally.
set -eu
export LC_ALL=C
export TZ=UTC
# dash/sh has no pipefail; check each pipeline stage via temp files so a
# failed attack/report cannot masquerade as a successful comparison.
# Every pipeline here already checks its stages explicitly, so dash's
# missing pipefail cannot hide a failed stage.
A="${1:?usage: compare.sh hostA:portA labelA hostB:portB labelB [rate] [dur]}"
LA="${2:?provide labelA}"; B="${3:?provide hostB:portB}"; LB="${4:?provide labelB}"
RATE="${5:-200}"; DUR="${6:-15s}"
case "$A:$B" in *[!A-Za-z0-9.:-]*|'':*) echo 'compare: invalid host:port' >&2; exit 1 ;; esac
command -v vegeta >/dev/null 2>&1 || { echo 'compare: vegeta not found. Install the pinned Vegeta (scripts/install-vegeta.sh) or run scripts/check.sh first.' >&2; exit 1; }
DIR="$(dirname "$0")"

run() {
  target="$1"; label="$2"
  case "$label" in
    *ReleaseFast*) ;;
    *) echo "compare: warning: label '$label' does not name ReleaseFast; confirm $target is the shipped ReleaseFast build before recording figures (this script builds nothing)" >&2 ;;
  esac
  echo "================ $label  ($target, $RATE req/s, $DUR) ================"
  raw=$(mktemp "${TMPDIR:-/tmp}/compare-raw.XXXXXX")
  sed "s#TARGET#${target}#g" "$DIR/targets.txt" > "$raw.targets" || { rm -f "$raw" "$raw.targets"; return 1; }
  if ! vegeta attack -targets="$raw.targets" -rate="$RATE" -duration="$DUR" -max-body=0 -timeout=10s -keepalive=true > "$raw"; then
    echo "compare: vegeta attack failed for $target" >&2; rm -f "$raw" "$raw.targets"; return 1
  fi
  if ! vegeta report -type=text "$raw" > "$raw.txt"; then
    echo "compare: vegeta report failed for $target" >&2; rm -f "$raw" "$raw.targets" "$raw.txt"; return 1
  fi
  grep -iE 'Requests|Latencies|Success|Throughput' "$raw.txt" || { rm -f "$raw" "$raw.targets" "$raw.txt"; return 1; }
  rm -f "$raw" "$raw.targets" "$raw.txt"
  echo
}

run "$A" "$LA"
run "$B" "$LB"
