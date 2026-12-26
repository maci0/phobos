#!/usr/bin/env bash
# Build standalone test binary and run directly (avoids Zig build runner listen mode).
set -euo pipefail
export LC_ALL=C
export TZ=UTC
usage() {
    cat <<'USAGE'
Usage: scripts/test.sh [Debug|ReleaseSafe|ReleaseFast]
Build the test program in the named mode (default Debug) and run it.
The script stops before the build when zig is missing or has the wrong
version. Some tests need openssl, socat and ffmpeg. When one of these is
missing or has another version than in CI, the script prints a warning.
In strict mode (CI=true or PHOBOS_TEST_STRICT=1) it stops instead.

To run a single test while you edit, use:
  zig build test --seed=0 --cache-dir .scratch/zig-cache -Doptimize=Debug -Dtest-filter="<text>"
This is only for quick checks. If a test needs the release mode, run
that mode too: it does not count as passed when nothing ran there.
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
BUILD_ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
while [[ ! -f "$BUILD_ROOT/build.zig.zon" ]]; do
    [[ $BUILD_ROOT != / ]] || { echo 'build.zig.zon not found' >&2; exit 1; }
    BUILD_ROOT=$(dirname -- "$BUILD_ROOT")
done
cd -- "$BUILD_ROOT"
# Keep Zig global cache inside checkout (`zig build` 0.17.1 lacks --global-cache-dir; honors caller XDG_CACHE_HOME).
export XDG_CACHE_HOME="${XDG_CACHE_HOME:-$PWD/.scratch/zig-global-cache}"
mkdir -p -- "$XDG_CACHE_HOME"
# Fail fast on missing/wrong Zig before building (see CONTRIBUTING.md).
command -v "${ZIG:-zig}" >/dev/null 2>&1 || { echo "test.sh: zig not found. Install Zig 0.17.1 (see CONTRIBUTING.md section 1) or fetch the pinned toolchain into this checkout: export PATH=\"\$(scripts/setup-ci-zig.sh):\$PATH\"." >&2; exit 1; }
zig_version=$("${ZIG:-zig}" version)
[[ "$zig_version" == 0.17.1 ]] || { echo "test.sh: zig version is $zig_version, expected 0.17.1 (pinned in build.zig.zon)." >&2; exit 1; }
# Tests skip (SkipZigTest, exit 0) when external tools are absent; warn locally, fail fast in CI=true / PHOBOS_TEST_STRICT=1.
strict=0
[[ ${CI:-false} == true || ${PHOBOS_TEST_STRICT:-0} == 1 ]] && strict=1
missing_tools=()
for tool in openssl socat ffmpeg; do
    command -v "$tool" >/dev/null 2>&1 || missing_tools+=("$tool")
done
# Match apt pins in .github/workflows/ci.yml `tests` job for present tools (`socat -V` puts version on line 2).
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
if (( ${#missing_tools[@]} > 0 )); then
    if (( strict )); then
        echo "test.sh: error: missing test tool(s): ${missing_tools[*]}; the tests that need them (MQTT and WebSocket over TLS, timelapse with ffmpeg) would be skipped without notice. Install these tools as CI does, or unset CI and PHOBOS_TEST_STRICT for a local run." >&2
        exit 1
    fi
    echo "test.sh: warning: missing test tool(s): ${missing_tools[*]}; the TLS and timelapse tests will be skipped and the runner will still exit 0. Install these tools for a full local run." >&2
fi
mode=${1:-Debug}
prefix=".scratch/tests-$mode"
# Prefer timeout/gtimeout (Homebrew coreutils); run unbounded if neither exists.
TIMEOUT_CMD=$(command -v timeout || command -v gtimeout || true)
mkdir -p .scratch
# Time build and run separately via bash SECONDS; print on exit including failure.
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
# No -j limit (uses all cores); --cache-dir keeps build hermetic in .scratch.
if [[ -n $TIMEOUT_CMD ]]; then
    "$TIMEOUT_CMD" 600 "${ZIG:-zig}" build --seed=0 --cache-dir .scratch/zig-cache test-artifact -Doptimize="$mode" --prefix "$prefix"
else
    "${ZIG:-zig}" build --seed=0 --cache-dir .scratch/zig-cache test-artifact -Doptimize="$mode" --prefix "$prefix"
fi
# Tee to log to parse "N passed; M skipped; 0 failed"; strict mode allows only real-Klippy skips.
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
# Echo summary/SKIP lines prefixed with "test.sh: " so CI's log parser does not double-count them.
if ! grep -a -E '^[0-9]+ passed; [0-9]+ skipped; [0-9]+ failed\.' "$log" | sed 's/^/test.sh: summary: /' | grep -a .; then
    echo "test.sh: warning: no runner summary line in $log; strict mode treats this as a failure" >&2
fi
grep -a -E '^.*SKIP ' "$log" | sed 's/^/test.sh: skip: /' | grep -a . || echo "test.sh: no SKIP lines in $log"
# Always print skip count for visibility in local runs.
skip_lines=$(grep -a -c 'SKIP ' "$log" || true)
[[ $skip_lines =~ ^[0-9]+$ ]] || skip_lines=0
echo "test.sh: $skip_lines SKIP line(s) in $log (strict=$strict; strict mode allows only the tests against a real Klippy to skip)"
if (( strict )); then
    # Missing summary means skip count is unverified; fail strict mode.
    if ! grep -a -Eq '^[0-9]+ passed; [0-9]+ skipped; [0-9]+ failed\.' "$log"; then
        echo "test.sh: error: no runner summary line in $log, so the number of skipped tests is unknown. The wording of the runner may have changed. Strict mode treats this as a failure." >&2
        rc=1
    fi
    skipped=$(grep -a -Eo '[0-9]+ skipped' "$log" | tail -1 | awk '{print $1}' || true)
    # Reject 0-test runs ("0 passed; 0 skipped; 0 failed." still exits 0).
    passed_count=$(grep -a -Eo '^[0-9]+ passed' "$log" | tail -1 | awk '{print $1}' || true)
    [[ $passed_count =~ ^[0-9]+$ && $passed_count -ge 1 ]] || { echo "test.sh: error: runner reports ${passed_count:-no} passed test(s) in $log; strict mode needs at least one." >&2; rc=1; }
    klippy_skips=$(grep -a -c 'SKIP real Klippy test' "$log" || true)
    [[ $klippy_skips =~ ^[0-9]+$ ]] || klippy_skips=0
    # Force comparison failure if skip count cannot be parsed.
    [[ -n $skipped && $skipped =~ ^[0-9]+$ ]] || { echo "test.sh: error: cannot read the number of skipped tests from $log. Strict mode treats this as a failure." >&2; rc=1; skipped=999999; }
    if (( skipped > klippy_skips )); then
        echo "test.sh: error: $skipped test(s) skipped, but only the $klippy_skips test(s) against a real Klippy may be skipped. A skipped test does not count as passed; see the SKIP lines above." >&2
        rc=1
    fi
fi
exit "$rc"
