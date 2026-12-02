#!/usr/bin/env bash
# Install only the two Linux toolchains used by hosted CI runners.
set -euo pipefail
BUILD_ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
while [[ ! -f "$BUILD_ROOT/build.zig.zon" ]]; do
    [[ $BUILD_ROOT != / ]] || { echo 'build.zig.zon not found' >&2; exit 1; }
    BUILD_ROOT=$(dirname -- "$BUILD_ROOT")
done
cd -- "$BUILD_ROOT"
case "$(uname -m)" in
    x86_64) arch=x86_64; checksum=3581863e3cbcfd0fce0efc682ce7e9e93da96668a977791d356a26d2a7e9b17a ;;
    aarch64) arch=aarch64; checksum=a1546d5646eb184437918d6635ca6b762a0e889eac09cef720ee7a1ed3fe7795 ;;
    *) echo 'CI requires Linux x86-64 or AArch64' >&2; exit 1 ;;
esac
[[ $(uname -s) == Linux ]]
archive="zig-$arch-linux-0.17.1.tar.xz"
directory="$BUILD_ROOT/.scratch/toolchains"
mkdir -p "$directory"
curl --fail --location --retry 3 --output "$directory/$archive" "https://ziglang.org/download/0.17.1/$archive"
printf '%s  %s\n' "$checksum" "$directory/$archive" | sha256sum --check
tar -xJf "$directory/$archive" -C "$directory"
[[ $("$directory/zig-$arch-linux-0.17.1/zig" version) == 0.17.1 ]]
printf '%s\n' "$directory/zig-$arch-linux-0.17.1" >> "$GITHUB_PATH"
