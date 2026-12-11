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
# Preflight: name the problem instead of failing mid-compile (see CONTRIBUTING.md).
command -v "${ZIG:-zig}" >/dev/null 2>&1 || { echo 'test.sh: zig not found. Install Zig 0.17.1 (see DEVELOPMENT.md section 1).' >&2; exit 1; }
zig_version=$("${ZIG:-zig}" version)
[[ "$zig_version" == 0.17.1 ]] || { echo "test.sh: zig version is $zig_version, expected 0.17.1 (pinned in build.zig.zon)." >&2; exit 1; }
for tool in openssl socat; do
    command -v "$tool" >/dev/null 2>&1 || echo "test.sh: warning: $tool not found; TLS client tests will skip locally (CI installs it)." >&2
done
command -v ffmpeg >/dev/null 2>&1 || echo 'test.sh: warning: ffmpeg not found; timelapse encode/decode fixture will skip locally (CI installs it).' >&2
mode=${1:-Debug}
case "$mode" in Debug|ReleaseSafe|ReleaseFast) ;; *) echo 'expected Debug, ReleaseSafe or ReleaseFast' >&2; exit 1 ;; esac
prefix=".scratch/tests-$mode"
# No -j cap (see scripts/check.sh): zig defaults to all cores; -j2 was
# measured slower cold with no recorded rationale.
timeout 600 "${ZIG:-zig}" build test-artifact -Doptimize="$mode" --prefix "$prefix"
echo "test run: $mode (SKIP lines in output name gated tests that did not run: missing openssl/socat/ffmpeg, or /tmp/klippy_uds for the real-Klippy test)"
timeout 600 "$prefix/bin/phobos-tests" --cache-dir=./.zig-cache
