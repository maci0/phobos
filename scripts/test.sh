#!/usr/bin/env bash
# Run the installed standalone artifact, avoiding the build-runner listen mode.
set -euo pipefail
export LC_ALL=C
export TZ=UTC
BUILD_ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
while [[ ! -f "$BUILD_ROOT/build.zig.zon" ]]; do
    [[ $BUILD_ROOT != / ]] || { echo 'build.zig.zon not found' >&2; exit 1; }
    BUILD_ROOT=$(dirname -- "$BUILD_ROOT")
done
cd -- "$BUILD_ROOT"
# Hermetic global cache (see scripts/build-release.sh): `zig build` in
# 0.17.1 has no --global-cache-dir, so point XDG_CACHE_HOME at a
# checkout-local dir instead of the ambient ~/.cache/zig. Honor a
# caller-pinned XDG_CACHE_HOME.
export XDG_CACHE_HOME="${XDG_CACHE_HOME:-$PWD/.scratch/zig-global-cache}"
mkdir -p -- "$XDG_CACHE_HOME"
# Preflight: name the problem instead of failing mid-compile (see CONTRIBUTING.md).
command -v "${ZIG:-zig}" >/dev/null 2>&1 || { echo "test.sh: zig not found. Install Zig 0.17.1 (see CONTRIBUTING.md section 1) or fetch the pinned toolchain into this checkout: export PATH=\"\$(scripts/setup-ci-zig.sh):\$PATH\"." >&2; exit 1; }
zig_version=$("${ZIG:-zig}" version)
[[ "$zig_version" == 0.17.1 ]] || { echo "test.sh: zig version is $zig_version, expected 0.17.1 (pinned in build.zig.zon)." >&2; exit 1; }
# External-tool tests skip (SkipZigTest) when their peer is absent, and the
# Zig runner still exits 0 printing "...OK" (compiler-verified: mqtt TLS test
# with no openssl on PATH reported OK). A green run must not hide that, so:
# locally, warn loudly per missing tool; in CI (CI=true, always set on
# GitHub-hosted runners) fail here, before the long build, naming the tool.
# PHOBOS_TEST_STRICT=1 forces the same failure outside CI.
strict=0
[[ ${CI:-false} == true || ${PHOBOS_TEST_STRICT:-0} == 1 ]] && strict=1
missing_tools=()
for tool in openssl socat ffmpeg; do
    command -v "$tool" >/dev/null 2>&1 || missing_tools+=("$tool")
done
# Keep in step with the exact apt pins in .github/workflows/ci.yml
# (tests job): a floating openssl/socat/ffmpeg must not change which
# TLS/timelapse fixtures run between local and CI. Version only when
# present — a missing tool is already named above; strict mode then
# fails, local mode warns. socat -V prints a banner line, then
# "socat version X on <date>".
if command -v openssl >/dev/null 2>&1; then
    openssl_version="$(openssl version 2>/dev/null | head -n 1)"
    [[ "$openssl_version" == OpenSSL\ 3.0.13\ * ]] || missing_tools+=("openssl(version:$openssl_version)")
fi
if command -v socat >/dev/null 2>&1; then
    socat_version="$(socat -V 2>&1 | sed -n 's/^socat version \([^ ]*\).*/\1/p')"
    [[ "$socat_version" == 1.8.0.0 ]] || missing_tools+=("socat(version:$socat_version)")
fi
if command -v ffmpeg >/dev/null 2>&1; then
    ffmpeg_version="$(ffmpeg -version 2>/dev/null | head -n 1)"
    [[ "$ffmpeg_version" == ffmpeg\ version\ 6.1.1-3ubuntu5\ * ]] || missing_tools+=("ffmpeg(version:$ffmpeg_version)")
fi
# timelapse probes PATH locations (/usr/local/bin, /bin, /usr/bin, …),
# not just this shell's PATH — but `command -v` above already covers
# the PATH case; also accept a well-known absolute location so a
# stripped-PATH CI host with /usr/bin/ffmpeg still counts as present.
{ command -v ffmpeg >/dev/null 2>&1 || [[ -x /usr/bin/ffmpeg || -x /usr/local/bin/ffmpeg || -x /bin/ffmpeg ]]; } || { [[ " ${missing_tools[*]:-} " == *" ffmpeg "* ]] || missing_tools+=(ffmpeg); }
if (( ${#missing_tools[@]} > 0 )); then
    if (( strict )); then
        echo "test.sh: error: missing test tool(s): ${missing_tools[*]}; their tests would skip silently (TLS mqtt/ws, timelapse ffmpeg). Install them (CI does) or unset CI/PHOBOS_TEST_STRICT for a local run." >&2
        exit 1
    fi
    echo "test.sh: warning: missing test tool(s): ${missing_tools[*]}; TLS/timelapse tests will SKIP and the runner will still exit 0. Install them for a full local run." >&2
fi
usage() {
    cat <<'USAGE'
Usage: scripts/test.sh [Debug|ReleaseSafe|ReleaseFast]
Build the standalone test artifact in the named mode (default Debug)
and run it. Preflight names a missing or wrong-version zig and, in
strict mode (CI or PHOBOS_TEST_STRICT=1), a missing openssl/socat/ffmpeg.
Single test while editing: zig build test --seed=0 --cache-dir .scratch/zig-cache -Doptimize=Debug -Dtest-filter="<text>" (fast loop only: a test that needs the shipped mode must not pass with nothing run there)
USAGE
}
if (($#)); then
    case "$1" in
        -h|--help) usage; exit 0 ;;
        Debug|ReleaseSafe|ReleaseFast) ;;
        *) echo "test.sh: unknown argument: $1 (expected Debug, ReleaseSafe or ReleaseFast; try --help)" >&2; exit 1 ;;
    esac
    if (($# > 1)); then
        echo "test.sh: expected at most one argument (Debug, ReleaseSafe or ReleaseFast; try --help)" >&2
        exit 1
    fi
fi
mode=${1:-Debug}
prefix=".scratch/tests-$mode"
# No -j cap (see scripts/check.sh): zig defaults to all cores; -j2 was
# measured slower cold with no recorded rationale.
# GNU timeout (Linux/coreutils); BSD/macOS may lack it, and Homebrew
# coreutils installs it as gtimeout — probe both spellings, else run
# unbounded (the build itself is the bound that matters here).
# Hermetic cache: --cache-dir under .scratch, never the ambient ~/.cache/zig
# (global cache is host state; a stale/corrupted entry changes the artifact).
TIMEOUT_CMD=$(command -v timeout || command -v gtimeout || true)
mkdir -p .scratch
# Per-phase timing, printed on exit (success or failure) like check.sh:
# the build compiles and links, the run executes; one total hides which
# phase grew. SECONDS is a bash builtin (no fork per step).
declare -a STEP_NAMES=() STEP_SECS=()
STEP_START=$SECONDS
STEP_LABEL="preflight"
step_start() {
    STEP_NAMES+=("$STEP_LABEL")
    STEP_SECS+=("$((SECONDS - STEP_START))")
    STEP_LABEL="$1"
    STEP_START=$SECONDS
    echo "==> $1"
}
# shellcheck disable=SC2317 # reached only via the EXIT trap below
print_step_times() {
    local i
    echo "test.sh: step times (s):"
    for i in "${!STEP_NAMES[@]}"; do
        printf 'test.sh:   %4ss  %s\n' "${STEP_SECS[$i]}" "${STEP_NAMES[$i]}"
    done
    printf 'test.sh:   %4ss  %s (in progress at exit)\n' "$((SECONDS - STEP_START))" "$STEP_LABEL"
}
trap print_step_times EXIT
step_start "build test-artifact ($mode)"
if [[ -n $TIMEOUT_CMD ]]; then
    "$TIMEOUT_CMD" 600 "${ZIG:-zig}" build --seed=0 --cache-dir .scratch/zig-cache test-artifact -Doptimize="$mode" --prefix "$prefix"
else
    "${ZIG:-zig}" build --seed=0 --cache-dir .scratch/zig-cache test-artifact -Doptimize="$mode" --prefix "$prefix"
fi
# Tee to a log so skipped tests are counted, not just printed: the summary
# line ("N passed; M skipped; 0 failed") is the runner's own count. In strict
# mode (CI) any skip beyond the documented real-Klippy gate fails the run —
# real-Klippy tests may skip in CI (no /tmp/klippy_uds there); every other
# skip fails.
log=".scratch/tests-$mode.log"
step_start "run phobos-tests ($mode)"
start=$SECONDS
set +e
if [[ -n $TIMEOUT_CMD ]]; then
    "$TIMEOUT_CMD" 600 "$prefix/bin/phobos-tests" --cache-dir=.scratch/zig-cache 2>&1 | tee "$log"
else
    "$prefix/bin/phobos-tests" --cache-dir=.scratch/zig-cache 2>&1 | tee "$log"
fi
rc=${PIPESTATUS[0]}
set -e
elapsed=$((SECONDS - start))
echo "test.sh: $mode run finished in ${elapsed}s (rc=$rc); log: $log"
# Display-only echoes of the runner's own summary and SKIP lines. The
# strict-mode proof below re-reads the log and fails closed, so a
# summary-less log must say so here instead of printing nothing (a
# bare `|| true` grep exits 0 with no output and hides that the runner
# never reported its skip count).
# Echoed lines carry a "test.sh: " prefix so CI's per-test tabulator,
# which reads this output, never counts a re-printed row twice.
if ! grep -a -E '^[0-9]+ passed; [0-9]+ skipped; [0-9]+ failed\.' "$log" | sed 's/^/test.sh: summary: /' | grep -a .; then
    echo "test.sh: warning: no runner summary line in $log (see the strict-mode check below)" >&2
fi
grep -a -E '^.*SKIP ' "$log" | sed 's/^/test.sh: skip: /' | grep -a . || echo "test.sh: no SKIP lines in $log"
# Name the count outside strict mode too, so a local run never passes
# with skips visible only as buried log lines.
skip_lines=$(grep -a -c 'SKIP ' "$log" || true)
[[ $skip_lines =~ ^[0-9]+$ ]] || skip_lines=0
echo "test.sh: $skip_lines SKIP line(s) in $log (strict=$strict; real-Klippy skips are the only ones strict mode allows)"
if (( strict )); then
    # Fail closed: no summary line means the runner's own count is missing
    # (e.g. its wording changed in a toolchain upgrade), so a green exit
    # must not be trusted to mean nothing skipped.
    if ! grep -a -Eq '^[0-9]+ passed; [0-9]+ skipped; [0-9]+ failed\.' "$log"; then
        echo "test.sh: error: no runner summary line in $log; cannot prove the skip count in strict mode (runner wording may have changed). Failing closed." >&2
        rc=1
    fi
    skipped=$(grep -a -Eo '[0-9]+ skipped' "$log" | tail -1 | awk '{print $1}' || true)
    # A zero-test run also prints a well-formed summary ("0 passed; 0
    # skipped; 0 failed.") and exits 0, so require at least one passed
    # test in strict mode: a binary that lost its tests must fail here,
    # not pass as an empty gate.
    passed_count=$(grep -a -Eo '^[0-9]+ passed' "$log" | tail -1 | awk '{print $1}' || true)
    [[ $passed_count =~ ^[0-9]+$ && $passed_count -ge 1 ]] || { echo "test.sh: error: runner reports ${passed_count:-no} passed test(s) in $log; refusing a zero-test pass in strict mode." >&2; rc=1; }
    klippy_skips=$(grep -a -c 'SKIP real Klippy test' "$log" || true)
    [[ $klippy_skips =~ ^[0-9]+$ ]] || klippy_skips=0
    # grep -c prints 0 but exits 1 when the log is missing/unreadable only
    # if it prints nothing at all; treat an empty count as the max skip so
    # the comparison below cannot pass on an unparseable log.
    [[ -n $skipped && $skipped =~ ^[0-9]+$ ]] || { echo "test.sh: error: cannot parse skipped count from $log in strict mode. Failing closed." >&2; rc=1; skipped=999999; }
    if (( skipped > klippy_skips )); then
        echo "test.sh: error: $skipped test(s) skipped, only $klippy_skips allowed (real-Klippy gate). A skipped test is not a passed test; see SKIP lines above." >&2
        rc=1
    fi
fi
exit "$rc"
