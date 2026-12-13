#!/usr/bin/env bash
# Install the pinned Vegeta release used by the perf harness and its tests.
# Version 12.13.0 matches the captured benchmark inputs under docs/perf/.
# The archive is verified against its pinned SHA-256 before extraction.
set -euo pipefail
export LC_ALL=C
export TZ=UTC

usage() {
    cat <<'USAGE'
Usage: scripts/install-vegeta.sh
Install the pinned Vegeta 12.13.0 (verified SHA-256) into
$VEGETA_INSTALL_DIR (default /usr/local/bin; requires permission there).
For a project-local install use:
  VEGETA_INSTALL_DIR=.scratch/toolchains/vegeta scripts/install-vegeta.sh
scripts/check.sh fetches it there automatically when missing.
USAGE
}
if (($#)); then
    case "$1" in
        -h|--help) usage; exit 0 ;;
        *) echo "install-vegeta.sh: unknown argument: $1 (try --help)" >&2; exit 1 ;;
    esac
fi
case "$(uname -s)/$(uname -m)" in
    Linux/x86_64) os=linux; arch=amd64; checksum=e8759ce45c14e18374bdccd3ba6068197bc3a9f9b7e484db3837f701b9d12e61 ;;
    Linux/aarch64) os=linux; arch=arm64; checksum=950381173a5575e25e8e086f36fc03bf65d61a2433329b48e41e1cb5e4133bba ;;
    Darwin/x86_64) os=darwin; arch=amd64; checksum=4e912c83ce07db4e1e394e1cbb657f2396dff2f7ed90f03869a184cc17d0f994 ;;
    Darwin/aarch64|Darwin/arm64) os=darwin; arch=arm64; checksum=fc408e242c4f4839e6fe536dbf1130bb02f430134827f6d831bf367a0929a799 ;;
    *) echo 'vegeta install requires Linux or macOS x86-64 or AArch64' >&2; exit 1 ;;
esac
# GNU sha256sum (Linux); BSD/macOS fallback is shasum -a 256.
if command -v sha256sum >/dev/null 2>&1; then
    sha256() { sha256sum "$@"; }
    sha256_check() { sha256sum --check; }
elif command -v shasum >/dev/null 2>&1; then
    sha256() { shasum -a 256 "$@"; }
    sha256_check() { shasum -a 256 --check -; }
else
    echo 'install-vegeta.sh: required command missing: sha256sum (or shasum)' >&2; exit 1
fi

version=12.13.0
archive="vegeta_${version}_${os}_${arch}.tar.gz"
url="https://github.com/tsenart/vegeta/releases/download/v${version}/${archive}"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

curl --fail --location --retry 3 --proto '=https' --proto-redir '=https' --tlsv1.3 --connect-timeout 15 --max-time 120 --output "$tmp/$archive" "$url"
printf '%s  %s\n' "$checksum" "$tmp/$archive" | sha256_check
# GNU tar takes --no-same-owner/--no-same-permissions; BSD tar (macOS)
# extracts without them by default for non-root users.
if tar --version 2>/dev/null | grep -qi 'gnu tar'; then
    tar --no-same-owner --no-same-permissions -xzf "$tmp/$archive" -C "$tmp"
else
    tar -xzf "$tmp/$archive" -C "$tmp"
fi
mkdir -p "${VEGETA_INSTALL_DIR:-/usr/local/bin}"
install -m 0755 "$tmp/vegeta" "${VEGETA_INSTALL_DIR:-/usr/local/bin}/vegeta"
case "$("${VEGETA_INSTALL_DIR:-/usr/local/bin}/vegeta" --version 2>&1)" in
    *"Version: v${version}"*) ;;
    *) echo "unexpected vegeta version" >&2; exit 1 ;;
esac
