#!/usr/bin/env bash
# Build the tests as a program of their own and run it directly, so that they
# do not run in the listen mode of the Zig build runner.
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
# Keep Zig's global cache inside this checkout and not in ~/.cache/zig.
# `zig build` in 0.17.1 has no --global-cache-dir, so XDG_CACHE_HOME has to do
# it (see scripts/build-release.sh). A value set by the caller is kept.
export XDG_CACHE_HOME="${XDG_CACHE_HOME:-$PWD/.scratch/zig-global-cache}"
mkdir -p -- "$XDG_CACHE_HOME"
# Check the compiler now, so that a problem has a clear message and does not
# show up in the middle of the build (see CONTRIBUTING.md).
command -v "${ZIG:-zig}" >/dev/null 2>&1 || { echo "test.sh: zig not found. Install Zig 0.17.1 (see CONTRIBUTING.md section 1) or fetch the pinned toolchain into this checkout: export PATH=\"\$(scripts/setup-ci-zig.sh):\$PATH\"." >&2; exit 1; }
zig_version=$("${ZIG:-zig}" version)
[[ "$zig_version" == 0.17.1 ]] || { echo "test.sh: zig version is $zig_version, expected 0.17.1 (pinned in build.zig.zon)." >&2; exit 1; }
# Tests that need an external tool skip themselves (SkipZigTest) when it is
# missing. The Zig runner still prints "...OK" and exits 0. This was checked
# with the MQTT TLS test and no openssl on PATH. So that a passing run does
# not hide this, a local run warns about every missing tool. In CI (CI=true,
# which GitHub-hosted runners always set) the script stops here, before the
# long build. PHOBOS_TEST_STRICT=1 does the same outside CI.
strict=0
[[ ${CI:-false} == true || ${PHOBOS_TEST_STRICT:-0} == 1 ]] && strict=1
missing_tools=()
for tool in openssl socat ffmpeg; do
    command -v "$tool" >/dev/null 2>&1 || missing_tools+=("$tool")
done
# These versions must be the same as the apt pins of the tests job in
# .github/workflows/ci.yml, so that the same TLS and timelapse tests run
# locally and in CI. Only tools that are present are checked here, because a
# missing one is already in the list. `socat -V` prints a banner line first
# and then "socat version X on <date>".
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
# timeout is part of GNU coreutils. BSD and macOS may not have it, and
# Homebrew installs it as gtimeout. Without either, there is no time limit.
TIMEOUT_CMD=$(command -v timeout || command -v gtimeout || true)
mkdir -p .scratch
# Time the build and the test run separately, because one total does not show
# which of the two became slower. The times are printed at exit, also after a
# failure, as in check.sh. SECONDS is a bash builtin and starts no process.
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
# The build has no -j limit, so zig uses all cores. The earlier -j2 was slower
# in a cold build, and no reason for it was recorded. --cache-dir keeps the
# cache in .scratch, because an old or damaged entry in ~/.cache/zig could
# change the result.
if [[ -n $TIMEOUT_CMD ]]; then
    "$TIMEOUT_CMD" 600 "${ZIG:-zig}" build --seed=0 --cache-dir .scratch/zig-cache test-artifact -Doptimize="$mode" --prefix "$prefix"
else
    "${ZIG:-zig}" build --seed=0 --cache-dir .scratch/zig-cache test-artifact -Doptimize="$mode" --prefix "$prefix"
fi
# The output also goes to a log, so that skipped tests can be counted. The
# summary line ("N passed; M skipped; 0 failed") is the runner's own count. In
# strict mode only the tests against a real Klippy may skip, because CI has no
# /tmp/klippy_uds. Any other skipped test makes the run fail.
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
# Print the runner's summary and SKIP lines again. This is only for the
# reader; the strict check below reads the log itself. If the log has no
# summary line, say so, because printing nothing would hide that the runner
# never reported how many tests it skipped.
# The printed lines start with "test.sh: ". The step in CI that makes a table
# of all tests reads this output, and must not count a line twice.
if ! grep -a -E '^[0-9]+ passed; [0-9]+ skipped; [0-9]+ failed\.' "$log" | sed 's/^/test.sh: summary: /' | grep -a .; then
    echo "test.sh: warning: no runner summary line in $log; strict mode treats this as a failure" >&2
fi
grep -a -E '^.*SKIP ' "$log" | sed 's/^/test.sh: skip: /' | grep -a . || echo "test.sh: no SKIP lines in $log"
# Print the number of skipped tests in every mode. In a local run it would
# otherwise be visible only somewhere in the log.
skip_lines=$(grep -a -c 'SKIP ' "$log" || true)
[[ $skip_lines =~ ^[0-9]+$ ]] || skip_lines=0
echo "test.sh: $skip_lines SKIP line(s) in $log (strict=$strict; strict mode allows only the tests against a real Klippy to skip)"
if (( strict )); then
    # Without a summary line the runner's own count is missing, for example
    # because a new Zig version words it differently. Then exit code 0 does
    # not prove that no test was skipped, so the run fails.
    if ! grep -a -Eq '^[0-9]+ passed; [0-9]+ skipped; [0-9]+ failed\.' "$log"; then
        echo "test.sh: error: no runner summary line in $log, so the number of skipped tests is unknown. The wording of the runner may have changed. Strict mode treats this as a failure." >&2
        rc=1
    fi
    skipped=$(grep -a -Eo '[0-9]+ skipped' "$log" | tail -1 | awk '{print $1}' || true)
    # A test program without any tests also prints a correct summary ("0
    # passed; 0 skipped; 0 failed.") and exits 0. So at least one test must
    # have passed.
    passed_count=$(grep -a -Eo '^[0-9]+ passed' "$log" | tail -1 | awk '{print $1}' || true)
    [[ $passed_count =~ ^[0-9]+$ && $passed_count -ge 1 ]] || { echo "test.sh: error: runner reports ${passed_count:-no} passed test(s) in $log; strict mode needs at least one." >&2; rc=1; }
    klippy_skips=$(grep -a -c 'SKIP real Klippy test' "$log" || true)
    [[ $klippy_skips =~ ^[0-9]+$ ]] || klippy_skips=0
    # If the count cannot be read from the log, use a very large number, so
    # that the comparison below fails.
    [[ -n $skipped && $skipped =~ ^[0-9]+$ ]] || { echo "test.sh: error: cannot read the number of skipped tests from $log. Strict mode treats this as a failure." >&2; rc=1; skipped=999999; }
    if (( skipped > klippy_skips )); then
        echo "test.sh: error: $skipped test(s) skipped, but only the $klippy_skips test(s) against a real Klippy may be skipped. A skipped test does not count as passed; see the SKIP lines above." >&2
        rc=1
    fi
fi
exit "$rc"
