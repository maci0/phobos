#!/usr/bin/env bash
# Build static ReleaseFast artifacts and check their ELF architecture and float ABI.
set -euo pipefail
export LC_ALL=C
export TZ=UTC
BUILD_ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
while [[ ! -f "$BUILD_ROOT/build.zig.zon" ]]; do
    [[ "$BUILD_ROOT" != / ]] || { echo 'build.zig.zon not found' >&2; exit 1; }
    BUILD_ROOT=$(dirname -- "$BUILD_ROOT")
done
cd -- "$BUILD_ROOT"
# Hermetic global cache: Zig 0.17.1 `zig build` has no --global-cache-dir
# (only `zig test` does), so the package/stdlib global cache would
# otherwise read/write the ambient ~/.cache/zig, host state that can
# change what is linked. Point XDG_CACHE_HOME at a checkout-local dir
# (verified: zig build-exe honors it). If the caller already pinned
# XDG_CACHE_HOME, honor it. Ceiling: if Zig gains --global-cache-dir
# on `zig build`, pin that explicitly instead. Resolved after cd so
# an invocation from another cwd still pins the checkout, not the
# caller's cwd (and the HEAD-derived epoch below reads this checkout).
export XDG_CACHE_HOME="${XDG_CACHE_HOME:-$BUILD_ROOT/.scratch/zig-global-cache}"
mkdir -p -- "$XDG_CACHE_HOME"
# Honor SOURCE_DATE_EPOCH exactly when set (including 0, per
# reproducible-builds.org: an explicit 0 must pin the epoch, not be
# silently replaced by HEAD time or prepare.py's unset-default 0);
# derive from HEAD only when unset/empty.
if [[ -z ${SOURCE_DATE_EPOCH:-} ]]; then
    SOURCE_DATE_EPOCH=$(git log -1 --format=%ct HEAD 2>/dev/null || printf '0')
    export SOURCE_DATE_EPOCH
fi
[[ $SOURCE_DATE_EPOCH =~ ^[0-9]+$ ]] || { echo "build-release.sh: SOURCE_DATE_EPOCH must be a non-negative integer (got '$SOURCE_DATE_EPOCH')" >&2; exit 1; }
# Normalize artifact mtimes to SOURCE_DATE_EPOCH so two builds produce
# identical directory metadata (ls -l, tar of the output dir), not just
# identical bytes. GNU touch -d @epoch first; BSD fallback via touch -t.
norm_mtime() {
    local path=$1 stamp
    if touch -d "@$SOURCE_DATE_EPOCH" -- "$path" 2>/dev/null; then return 0; fi
    stamp=$(date -u -d "@$SOURCE_DATE_EPOCH" +%Y%m%d%H%M.%S 2>/dev/null || date -u -r "$SOURCE_DATE_EPOCH" +%Y%m%d%H%M.%S 2>/dev/null || true)
    [[ -n $stamp ]] && touch -t "$stamp" -- "$path"
}
PINNED_ZIG_VERSION=0.17.1

PROFILES=(armv6-hardfp armv7-soft armv7-softfp-c armv7-hardfp cortex-a7-hardfp aarch64 x86_64 ad5x-mipsel)
ZIG=${ZIG:-zig}
# Unset BUILD_JOBS leaves zig uncapped (all cores); the former -j2 default
# measured 12-23% slower cold with no recorded rationale (see check.sh).
BUILD_JOBS=${BUILD_JOBS:-}
BUILD_TIMEOUT_SECONDS=${BUILD_TIMEOUT_SECONDS:-600}
OUTPUT=
VERIFY_ONLY=false
SELECTED=()

fail() { printf '%s\n' "$*" >&2; exit 1; }

# SHA-256 tool: GNU sha256sum on Linux; BSD/macOS ship shasum(1) instead
# (feature-probed once, not by OS name — BusyBox sha256sum also works).
if command -v sha256sum >/dev/null 2>&1; then
    sha256() { sha256sum "$@"; }
    sha256_check() { sha256sum --check "$@"; }
elif command -v shasum >/dev/null 2>&1; then
    sha256() { shasum -a 256 "$@"; }
    sha256_check() { shasum -a 256 --check - "$@"; }
else
    fail "required command missing: sha256sum (or shasum)"
fi

usage() {
    cat <<'USAGE'
Usage: scripts/build-release.sh [--output DIR] [--verify-only] [PROFILE ...]
Build every profile in ReleaseFast by default, or select profiles from:
  armv6-hardfp armv7-soft armv7-softfp-c armv7-hardfp
  cortex-a7-hardfp aarch64 x86_64 ad5x-mipsel

Outputs must stay below the checkout's ignored .scratch directory.
--verify-only checks existing artifacts without compiling or executing them.
ZIG selects the compiler (must report version 0.17.1); BUILD_JOBS unset leaves zig uncapped (set it to cap); BUILD_TIMEOUT_SECONDS to 600.
armv7-softfp-c uses VFPv3-D32 in C and software floating point in Zig.
USAGE
}

profile() {
    local name=$1
    SOFTFP=false
    ELF_CLASS=ELF32
    MACHINE=ARM
    FLOAT_ABI=hard
    case "$name" in
        armv6-hardfp)
            TARGET=arm-linux-musleabihf; CPU=arm1176jzf_s
            ASSET="phobos-v$VERSION-armv6-linux-musleabihf" ;;
        armv7-soft)
            TARGET=arm-linux-musleabi; CPU=generic+has_v7+aclass+soft_float; FLOAT_ABI=soft
            ASSET="phobos-v$VERSION-armv7-linux-musleabi-soft" ;;
        armv7-softfp-c)
            TARGET=arm-linux-musleabi; CPU=generic+has_v7+aclass+vfp3; FLOAT_ABI=soft; SOFTFP=true
            ASSET="phobos-v$VERSION-armv7-linux-musleabi-softfp-c" ;;
        armv7-hardfp)
            TARGET=arm-linux-musleabihf; CPU=generic+has_v7+aclass+vfp3d16
            ASSET="phobos-v$VERSION-armv7-linux-musleabihf" ;;
        cortex-a7-hardfp)
            TARGET=arm-linux-musleabihf; CPU=cortex_a7
            ASSET="phobos-v$VERSION-arm-linux-musleabihf" ;;
        aarch64)
            TARGET=aarch64-linux-musl; CPU=baseline; ELF_CLASS=ELF64; MACHINE=AArch64; FLOAT_ABI=none
            ASSET="phobos-v$VERSION-aarch64-linux-musl" ;;
        x86_64)
            TARGET=x86_64-linux-musl; CPU=baseline; ELF_CLASS=ELF64; MACHINE=X86-64; FLOAT_ABI=none
            ASSET="phobos-v$VERSION-x86_64-linux-musl" ;;
        ad5x-mipsel)
            TARGET=mipsel-linux-musleabihf; CPU=mips32r5+fp64+nan2008; MACHINE=MIPS
            ASSET="phobos-v$VERSION-mipsel-linux-musleabihf" ;;
        *) fail "unknown profile: $name" ;;
    esac
}

verify() {
    local name=$1 binary=$2 header programs dynamic attributes
    header=$("$READELF" -hW -- "$binary")
    [[ $header =~ Class:[[:space:]]+$ELF_CLASS ]] || fail "$name: incorrect ELF class"
    [[ $header =~ Machine:[^$'\n']*$MACHINE ]] || fail "$name: incorrect ELF machine"
    [[ $header == *'little endian'* ]] || fail "$name: incorrect ELF byte order"
    programs=$("$READELF" -lW -- "$binary")
    dynamic=$("$READELF" -dW -- "$binary")
    [[ $programs != *INTERP* && $dynamic != *'(NEEDED)'* ]] || fail "$name: binary is dynamically linked"
    [[ $header == *'DYN (Position-Independent Executable file)'* ]] || fail "$name: binary is not PIE (Type must be DYN)"
    # Hardening Zig/musl defaults provide but nothing pinned until now:
    # full RELRO (GNU_RELRO) + BIND_NOW, and a non-executable stack.
    # MIPS (Zig 0.17.1 lld) emits no GNU_RELRO segment even with -z relro
    # (verified: fixture below), so RELRO is gated only where the linker
    # supports it; BIND_NOW + NX stack still gate every profile.
    if [[ $MACHINE != MIPS ]]; then
        [[ $programs == *GNU_RELRO* ]] || fail "$name: binary lacks GNU_RELRO (full RELRO)"
    fi
    [[ $dynamic == *'BIND_NOW'* ]] || fail "$name: binary lacks BIND_NOW (full RELRO requires -z now)"
    [[ $programs == *GNU_STACK* ]] || fail "$name: missing GNU_STACK program header"
    if [[ $programs == *GNU_STACK*' RWE '* ]]; then fail "$name: GNU_STACK is executable (requires -z noexecstack)"; fi
    if [[ $MACHINE == ARM ]]; then
        [[ $header == *'Version5 EABI'* ]] || fail "$name: incorrect ARM EABI version"
        [[ $header == *"$FLOAT_ABI-float ABI"* ]] || fail "$name: incorrect ARM float ABI"
        attributes=$("$READELF" -AW -- "$binary")
        if [[ $FLOAT_ABI == hard ]]; then
            [[ $attributes == *'Tag_ABI_VFP_args: VFP registers'* ]] || fail "$name: missing VFP argument ABI"
        else
            [[ $attributes != *'Tag_ABI_VFP_args: VFP registers'* ]] || fail "$name: incompatible VFP argument ABI"
        fi
        case "$name" in
            armv6-hardfp) [[ $attributes == *'Tag_FP_arch: VFPv2'* ]] || fail "$name: unexpected FPU requirement" ;;
            armv7-soft) [[ $attributes != *Tag_FP_arch:* ]] || fail "$name: software profile requires an FPU" ;;
            armv7-softfp-c) [[ $attributes == *'Tag_FP_arch: VFPv3'* && $attributes != *'Tag_FP_arch: VFPv3-D16'* ]] || fail "$name: expected VFPv3-D32" ;;
            armv7-hardfp) [[ $attributes == *'Tag_FP_arch: VFPv3-D16'* ]] || fail "$name: expected VFPv3-D16" ;;
        esac
        if [[ $name == armv7-* ]]; then
            [[ $attributes != *Tag_Advanced_SIMD_arch:* ]] || fail "$name: generic profile unexpectedly requires NEON"
        fi
    elif [[ $MACHINE == MIPS ]]; then
        [[ $header == *nan2008* && $header == *o32* ]] || fail "$name: expected NaN2008 and o32 ABI"
        attributes=$("$READELF" -AW -- "$binary")
        [[ $attributes == *'ISA: MIPS32r5'* ]] || fail "$name: expected MIPS32r5"
        [[ $attributes == *'FP ABI: Hard float (32-bit CPU, 64-bit FPU)'* ]] || fail "$name: expected FP64 hard float"
        [[ $attributes == *'ISA Extension: None'* && $attributes =~ ASEs:[[:space:]]+None([[:space:]]|$) ]] || fail "$name: unexpected MIPS ISA extension"
    fi
}

while (($#)); do
    case "$1" in
        --help|-h) usage; exit 0 ;;
        --list) printf '%s\n' "${PROFILES[@]}"; exit 0 ;;
        --output) (($# >= 2)) || fail '--output requires a directory'; OUTPUT=$2; shift 2 ;;
        --verify-only) VERIFY_ONLY=true; shift ;;
        -*) fail "unknown option: $1" ;;
        *) SELECTED+=("$1"); shift ;;
    esac
done
[[ -z $BUILD_JOBS || $BUILD_JOBS =~ ^[1-9][0-9]*$ ]] || fail 'BUILD_JOBS must be a positive integer or unset'
[[ $BUILD_TIMEOUT_SECONDS =~ ^[1-9][0-9]*$ ]] || fail 'BUILD_TIMEOUT_SECONDS must be a positive integer'
VERSION=
version_pattern='^[[:space:]]*\.version[[:space:]]*=[[:space:]]*"([A-Za-z0-9.+-]+)"'
while IFS= read -r line; do
    if [[ $line =~ $version_pattern ]]; then VERSION=${BASH_REMATCH[1]}; break; fi
done < build.zig.zon
[[ -n $VERSION ]] || fail 'package version not found'
((${#SELECTED[@]})) || SELECTED=("${PROFILES[@]}")
for selected in "${SELECTED[@]}"; do profile "$selected"; done
# GNU readelf/realpath/timeout. macOS has no readelf/timeout and its BSD
# realpath lacks -m; Homebrew installs the GNU tools under g-prefixed names
# (coreutils, binutils) by default, so probe both spellings instead of
# requiring the unprefixed gnubin directory on PATH. `timeout` is absent
# on some BSD/macOS hosts: probe it (as test.sh/check.sh do) and run
# unbounded when missing rather than refusing to build. --verify-only
# never builds, so a missing timeout must not block it.
READELF=$(command -v readelf || command -v greadelf || true)
[[ -n $READELF ]] || fail 'required command missing: GNU readelf (binutils; macOS: brew install binutils)'
REALPATH_CMD=$(command -v realpath || command -v grealpath || true)
TIMEOUT_CMD=
if ! $VERIFY_ONLY; then
    TIMEOUT_CMD=$(command -v timeout || command -v gtimeout || true)
    [[ -n $TIMEOUT_CMD ]] || echo 'build-release: warning: timeout not found; builds will run unbounded (BUILD_TIMEOUT_SECONDS ignored)' >&2
fi
ZIG_VERSION=
if ! $VERIFY_ONLY; then
    command -v "$ZIG" >/dev/null || fail "compiler not found: $ZIG"
    ZIG_VERSION=$("$ZIG" version 2>/dev/null || true)
    [[ $ZIG_VERSION == "$PINNED_ZIG_VERSION" ]] || fail "compiler must be Zig $PINNED_ZIG_VERSION (found '${ZIG_VERSION:-unknown}'); set ZIG to the pinned toolchain"
fi
# `realpath -m` is GNU-only (BSD/macOS realpath has no -m and requires
# the path to exist). Probe capability, not OS name: fall back to
# creating the directory then resolving it, which works everywhere.
# Without any realpath, anchor to $PWD so the .scratch containment
# check below still applies to an absolute path.
OUTPUT_RAW=${OUTPUT:-$BUILD_ROOT/.scratch/release-v$VERSION}
if [[ -n $REALPATH_CMD ]] && OUTPUT=$("$REALPATH_CMD" -m -- "$OUTPUT_RAW" 2>/dev/null); then
    :
elif [[ -n $REALPATH_CMD ]]; then
    mkdir -p -- "$OUTPUT_RAW"
    OUTPUT=$("$REALPATH_CMD" -- "$OUTPUT_RAW")
else
    mkdir -p -- "$OUTPUT_RAW"
    case "$OUTPUT_RAW" in
        /*) OUTPUT=$OUTPUT_RAW ;;
        *) OUTPUT=$PWD/$OUTPUT_RAW ;;
    esac
fi
# Compare after canonicalizing the root too: BUILD_ROOT comes from logical
# `pwd`, which keeps a symlinked prefix (macOS /tmp -> /private/tmp, a
# symlinked checkout) that `realpath` resolves away. Without any
# realpath, BUILD_ROOT is already absolute (from `pwd` above).
if [[ -n $REALPATH_CMD ]]; then
    BUILD_ROOT_REAL=$("$REALPATH_CMD" -- "$BUILD_ROOT")
else
    BUILD_ROOT_REAL=$BUILD_ROOT
fi
case "$OUTPUT/" in "$BUILD_ROOT_REAL"/.scratch/*) ;; *) fail 'output must be below this checkout .scratch directory' ;; esac
if $VERIFY_ONLY; then
    [[ -f $OUTPUT/SHA256SUMS ]] || fail 'recorded SHA256SUMS is missing'
else
    mkdir -p -- "$OUTPUT"
fi
manifest=$(mktemp "$OUTPUT/.SHA256SUMS.XXXXXX")
metadata=$(mktemp "$OUTPUT/.profiles.XXXXXX")
buildinfo=$(mktemp "$OUTPUT/.buildinfo.XXXXXX")
trap 'rm -f -- "$manifest" "$metadata" "$buildinfo"' EXIT
printf 'profile\ttarget\tcpu\tc_softfp\tasset\n' > "$metadata"
# Buildinfo manifest: enough to attempt a faithful rebuild (toolchain,
# inputs, epoch). Written only on a real build; verify-only leaves the
# recorded bundle untouched.
if ! $VERIFY_ONLY; then
    {
        printf 'zig_version=%s\n' "$ZIG_VERSION"
        printf 'source_date_epoch=%s\n' "$SOURCE_DATE_EPOCH"
        printf 'package_version=%s\n' "$VERSION"
        printf 'git_commit=%s\n' "$(git rev-parse HEAD 2>/dev/null || printf 'unknown')"
        printf 'lc_all=%s\n' "$LC_ALL"
        printf 'tz=%s\n' "$TZ"
        printf 'profiles=%s\n' "${SELECTED[*]}"
    } > "$buildinfo"
fi
# Verify the vendored SQLite amalgamation before compiling it: the
# release path ships binaries built from vendor/sqlite/, so a
# tampered sqlite3.c/h must fail here, not only in check.sh (the CI
# build job runs this script without check.sh). Same pin as
# tools/release/prepare.py sqlite_version_and_hash.
if ! $VERIFY_ONLY; then
    (cd -- vendor/sqlite && sha256_check SHA256SUMS) || fail 'vendored SQLite checksum mismatch: vendor/sqlite does not match SHA256SUMS'
    rm -f -- "$OUTPUT/SHA256SUMS"
fi
# Per-profile build times print on exit (success or failure) so the
# slowest profile — and any growth in it — is named in the log, like
# check.sh's step times. SECONDS is a bash builtin (no fork per step);
# the trap fires only after the manifest mv below or on fail().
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
print_step_times() {
    local i
    echo "build-release.sh: step times (s):"
    for i in "${!STEP_NAMES[@]}"; do
        printf 'build-release.sh:   %4ss  %s\n' "${STEP_SECS[$i]}" "${STEP_NAMES[$i]}"
    done
    printf 'build-release.sh:   %4ss  %s (in progress at exit)\n' "$((SECONDS - STEP_START))" "$STEP_LABEL"
}
trap 'rm -f -- "$manifest" "$metadata" "$buildinfo"; print_step_times' EXIT
for selected in "${SELECTED[@]}"; do
    profile "$selected"
    prefix="$OUTPUT/profiles/$selected"
    binary="$OUTPUT/$ASSET"
    if ! $VERIFY_ONLY; then
        step_start "build $selected ($TARGET, $CPU)"
        mkdir -p -- "$prefix"
        jobs_flag=()
        [[ -z $BUILD_JOBS ]] || jobs_flag=("-j$BUILD_JOBS")
        if [[ -n $TIMEOUT_CMD ]]; then
            build_cmd=("$TIMEOUT_CMD" "$BUILD_TIMEOUT_SECONDS" "$ZIG")
        else
            build_cmd=("$ZIG")
        fi
        if ! "${build_cmd[@]}" build --seed=0 --cache-dir .scratch/zig-cache -Doptimize=ReleaseFast -Dtarget="$TARGET" -Dcpu="$CPU" -Dsoftfp="$SOFTFP" "${jobs_flag[@]}" --prefix "$prefix" > "$prefix/build.log" 2>&1; then
            cat "$prefix/build.log" >&2
            fail "$selected: build failed"
        fi
        cp -- "$prefix/bin/phobos" "$binary"
        norm_mtime "$binary"
    fi
    verify "$selected" "$binary"
    if $VERIFY_ONLY; then
        recorded=false
        while read -r checksum filename; do
            if [[ $filename == "$ASSET" && $checksum =~ ^[0-9a-fA-F]{64}$ ]]; then recorded=true; break; fi
        done < "$OUTPUT/SHA256SUMS"
        $recorded || fail "$selected: checksum is not recorded"
    else
        "$READELF" -hW -lW -AW -- "$binary" > "$OUTPUT/$ASSET.elf.txt"
        norm_mtime "$OUTPUT/$ASSET.elf.txt"
        (cd -- "$OUTPUT" && sha256 -- "$ASSET") >> "$manifest"
        printf '%s\t%s\t%s\t%s\t%s\n' "$selected" "$TARGET" "$CPU" "$SOFTFP" "$ASSET" >> "$metadata"
    fi
    printf 'verified %s\n' "$ASSET"
done
if ! $VERIFY_ONLY; then
    mv -- "$manifest" "$OUTPUT/SHA256SUMS"
    mv -- "$metadata" "$OUTPUT/profiles.tsv"
    mv -- "$buildinfo" "$OUTPUT/buildinfo.txt"
    norm_mtime "$OUTPUT/SHA256SUMS"
    norm_mtime "$OUTPUT/profiles.tsv"
    norm_mtime "$OUTPUT/buildinfo.txt"
fi
(cd -- "$OUTPUT" && sha256_check SHA256SUMS)
printf 'artifacts: %s\n' "$OUTPUT"
