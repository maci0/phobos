#!/usr/bin/env bash
# Fetch the pinned uv (version in .github/actions/setup/action.yml) into
# this checkout, mirroring scripts/setup-ci-zig.sh: verified SHA-256,
# no global install. Prints the toolchain directory so callers can put
# it on PATH; in CI it appends to $GITHUB_PATH instead.
set -euo pipefail
export LC_ALL=C
export TZ=UTC
usage() {
    cat <<'USAGE'
Usage: scripts/setup-ci-uv.sh
Fetch the pinned uv 0.14.0 into .scratch/toolchains/ (verified
SHA-256, no global install) and print its directory. Put it on PATH
for the session:
  export PATH="$(scripts/setup-ci-uv.sh):$PATH"
Then scripts/check.sh and `uv sync --locked` use that exact uv.
USAGE
}
if (($#)); then
    case "$1" in
        -h|--help) usage; exit 0 ;;
        *) echo "setup-ci-uv.sh: unknown argument: $1 (try --help)" >&2; exit 1 ;;
    esac
fi
[[ $(uname -s) == Linux || $(uname -s) == Darwin ]] || { echo 'setup-ci-uv.sh: requires Linux or macOS (hosted CI runners are Linux; macOS for local dev)' >&2; exit 1; }
case "$(uname -s)/$(uname -m)" in
    Linux/x86_64) host_os=unknown-linux-gnu; arch=x86_64; checksum=5ef099434875a9c9178db4c6d058b829f9b0619aaf9258ee38dec848acc216b9 ;;
    Linux/aarch64) host_os=unknown-linux-gnu; arch=aarch64; checksum=8c02faed8eca1fba99194a9ee56c4795ff78d894bb28559cc2898257d7a88fef ;;
    Darwin/x86_64) host_os=apple-darwin; arch=x86_64; checksum=07fdb9ee2c47f75a690aa112499a47795d16f4d4c6003e1fb039d129a7f75f45 ;;
    Darwin/aarch64|Darwin/arm64) host_os=apple-darwin; arch=aarch64; checksum=9f29a3f22aff771cb5695eb5e3f77e359177e6d09ea0278b0aa3928ec6b63fb1 ;;
    *) echo 'setup-ci-uv.sh: requires Linux or macOS x86-64 or AArch64' >&2; exit 1 ;;
esac
# GNU sha256sum (Linux); BSD/macOS fallback is shasum -a 256.
if command -v sha256sum >/dev/null 2>&1; then
    sha256_check() { sha256sum --check; }
elif command -v shasum >/dev/null 2>&1; then
    sha256_check() { shasum -a 256 --check -; }
else
    echo 'setup-ci-uv.sh: required command missing: sha256sum (or shasum)' >&2; exit 1
fi
version=0.14.0
archive="uv-$arch-$host_os.tar.gz"
directory="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)/.scratch/toolchains"
toolchain="$directory/uv-$arch-$host_os-$version"
mkdir -p "$directory"
# Reuse rules match scripts/setup-ci-zig.sh.
_archive_ok() {
    [[ -f "$directory/$archive" ]] && printf '%s  %s\n' "$checksum" "$directory/$archive" | sha256_check >/dev/null 2>&1
}
if [[ ! -x "$toolchain/uv" || $("$toolchain/uv" --version 2>/dev/null) != "uv $version "* ]] || ! _archive_ok; then
    curl --fail --location --retry 3 --proto '=https' --proto-redir '=https' --tlsv1.3 --connect-timeout 15 --max-time 300 --output "$directory/$archive" "https://github.com/astral-sh/uv/releases/download/$version/$archive"
    printf '%s  %s\n' "$checksum" "$directory/$archive" | sha256_check >&2
    # GNU tar takes --no-same-owner/--no-same-permissions; BSD tar (macOS)
    # extracts without them by default for non-root users.
    if [[ $(tar --version 2>/dev/null) == *'GNU tar'* ]]; then
        tar --no-same-owner --no-same-permissions -xzf "$directory/$archive" -C "$directory"
    else
        tar -xzf "$directory/$archive" -C "$directory"
    fi
    # Release dir is uv-$arch-$host_os/; rename to versioned path.
    extracted="$directory/uv-$arch-$host_os"
    if [[ "$extracted" != "$toolchain" && -d "$extracted" ]]; then
        rm -rf -- "$toolchain"
        mv -- "$extracted" "$toolchain"
    fi
    [[ $("$toolchain/uv" --version) == "uv $version "* ]]
fi
# $GITHUB_PATH only exists on hosted runners; locally just report the path.
if [[ -n ${GITHUB_PATH:-} ]]; then
    printf '%s\n' "$toolchain" >> "$GITHUB_PATH"
else
    printf '%s\n' "$toolchain"
fi
