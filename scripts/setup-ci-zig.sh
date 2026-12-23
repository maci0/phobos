#!/usr/bin/env bash
# Install only the two Linux toolchains used by hosted CI runners,
# plus the macOS archives for local development on BSD/macOS hosts
# (docs/BUILDS.md: releases are Linux-only, but the build runs on macOS).
set -euo pipefail
export LC_ALL=C
export TZ=UTC
usage() {
    cat <<'USAGE'
Usage: scripts/setup-ci-zig.sh
Fetch the pinned Zig 0.17.1 toolchain into .scratch/toolchains/ (verified
SHA-256, no global install) and print its directory. In CI the directory
is appended to $GITHUB_PATH instead. Put it on PATH for the session:
  export PATH="$(scripts/setup-ci-zig.sh):$PATH"
or set ZIG="$(scripts/setup-ci-zig.sh)/zig" for scripts/test.sh,
scripts/check.sh, tools/coverage.sh and scripts/build-release.sh.
USAGE
}
if (($#)); then
    case "$1" in
        -h|--help) usage; exit 0 ;;
        *) echo "setup-ci-zig.sh: unknown argument: $1 (try --help)" >&2; exit 1 ;;
    esac
fi
BUILD_ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
while [[ ! -f "$BUILD_ROOT/build.zig.zon" ]]; do
    [[ $BUILD_ROOT != / ]] || { echo 'build.zig.zon not found' >&2; exit 1; }
    BUILD_ROOT=$(dirname -- "$BUILD_ROOT")
done
cd -- "$BUILD_ROOT"
case "$(uname -s)/$(uname -m)" in
    Linux/x86_64) host_os=linux; arch=x86_64; checksum=3581863e3cbcfd0fce0efc682ce7e9e93da96668a977791d356a26d2a7e9b17a ;;
    Linux/aarch64) host_os=linux; arch=aarch64; checksum=a1546d5646eb184437918d6635ca6b762a0e889eac09cef720ee7a1ed3fe7795 ;;
    Darwin/x86_64) host_os=macos; arch=x86_64; checksum=9af07b20319fbd0c92ee46ad23e81d6a782b1aaea2cfb8dcbff35f1d2c7ddbb7 ;;
    Darwin/aarch64|Darwin/arm64) host_os=macos; arch=aarch64; checksum=75f1bc7a1e9852f17ec9a0c1895f767c4ec56d46bc8a834920eece1d0359dd8d ;;
    *) echo 'setup-ci-zig.sh: requires Linux or macOS x86-64 or AArch64' >&2; exit 1 ;;
esac
# GNU sha256sum (Linux); BSD/macOS fallback is shasum -a 256.
if command -v sha256sum >/dev/null 2>&1; then
    sha256_check() { sha256sum --check; }
elif command -v shasum >/dev/null 2>&1; then
    sha256_check() { shasum -a 256 --check -; }
else
    echo 'setup-ci-zig.sh: required command missing: sha256sum (or shasum)' >&2; exit 1
fi
archive="zig-$arch-$host_os-0.17.1.tar.xz"
directory="$BUILD_ROOT/.scratch/toolchains"
toolchain="$directory/zig-$arch-$host_os-0.17.1"
mkdir -p "$directory"
# Reuse an extracted toolchain only when it reports the pinned version and
# its cached archive still matches the checksum. The extracted files are not
# checked, so .scratch/toolchains must be writable only by the build user.
_archive_ok() {
    [[ -f "$directory/$archive" ]] && printf '%s  %s\n' "$checksum" "$directory/$archive" | sha256_check >/dev/null 2>&1
}
fetched=0
if ! _archive_ok; then
    rm -f -- "$directory/$archive"
    # ziglang.org can be slow enough to hit --max-time, so later attempts resume.
    for attempt in 1 2 3 4; do
        if curl --fail --location --proto '=https' --proto-redir '=https' --tlsv1.3 --connect-timeout 15 --max-time 300 --continue-at - --output "$directory/$archive" "https://ziglang.org/download/0.17.1/$archive"; then break; fi
        (( attempt < 4 )) || { echo "setup-ci-zig.sh: cannot download $archive" >&2; exit 1; }
        sleep "$attempt"
    done
    printf '%s  %s\n' "$checksum" "$directory/$archive" | sha256_check >&2
    fetched=1
fi
if (( fetched )) || [[ ! -x "$toolchain/zig" || $("$toolchain/zig" version 2>/dev/null) != 0.17.1 ]]; then
    rm -rf -- "$toolchain"
    # GNU tar takes --no-same-owner/--no-same-permissions; BSD tar
    # (macOS) extracts without them by default for non-root users.
    if [[ $(tar --version 2>/dev/null) == *'GNU tar'* ]]; then
        tar --no-same-owner --no-same-permissions -xJf "$directory/$archive" -C "$directory"
    else
        tar -xJf "$directory/$archive" -C "$directory"
    fi
    [[ $("$toolchain/zig" version) == 0.17.1 ]]
fi
# $GITHUB_PATH only exists on hosted runners; locally just report the path.
if [[ -n ${GITHUB_PATH:-} ]]; then
    printf '%s\n' "$toolchain" >> "$GITHUB_PATH"
else
    printf '%s\n' "$toolchain"
fi
