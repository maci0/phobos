#!/usr/bin/env bash
# One-command API-coverage check: build phobos, dump its API, report coverage.
#
# Usage (from repo root):
#   tools/coverage.sh
#
# The script:
#   1. Builds phobos (Debug, same flags as CI's checks job).
#   2. Runs phobos --dump-api and saves the output to .scratch/api-dump.json.
#   3. Runs the api_scanner coverage subcommand against both baselines:
#      api/api_surface.json (upstream) and api/forge_x_surface.json (Forge-X).
#   4. Exits 0 if 100% covered on both, 1 if not.

set -euo pipefail
export LC_ALL=C
export TZ=UTC

usage() {
    cat <<'USAGE'
Usage: tools/coverage.sh
Build phobos in Debug, dump both API profiles, and check endpoint,
method, and notification coverage plus the generated table (exit 0
only at 100%). Takes no arguments; ZIG selects the compiler (must
report version 0.17.1). For everything CI runs, see scripts/check.sh.
USAGE
}
if (($#)); then
    case "$1" in
        -h|--help) usage; exit 0 ;;
        *) echo "coverage.sh: unknown argument: $1 (try --help)" >&2; exit 1 ;;
    esac
fi

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# Own prefix under .scratch, never zig-out: a bare `zig build` here
# overwrote whatever (possibly ReleaseFast) binary the developer launches
# from zig-out with this Debug dump binary.
BUILD_PREFIX="${REPO_ROOT}/.scratch/coverage-build"
PHOBOS_BIN="${BUILD_PREFIX}/bin/phobos"
DUMP="${REPO_ROOT}/.scratch/api-dump.json"
FORGE_DUMP="${REPO_ROOT}/.scratch/forge-x-dump.json"

ZIG=${ZIG:-zig}
command -v "${ZIG}" >/dev/null 2>&1 || { echo "coverage.sh: zig not found ('${ZIG}'). Install Zig 0.17.1, or fetch the pinned toolchain into this checkout: export PATH=\"\$(scripts/setup-ci-zig.sh):\$PATH\"" >&2; exit 1; }
zig_version="$("${ZIG}" version)"
[[ "$zig_version" == 0.17.1 ]] || { echo "coverage.sh: zig version is $zig_version, expected 0.17.1 (pinned in build.zig.zon)." >&2; exit 1; }
# Preflight uv before the long build (same gate as scripts/check.sh):
# without it a missing/wrong uv fails as a bare "uv: command not found"
# only after the build, and a floating local uv diverges from CI's pin.
command -v uv >/dev/null 2>&1 || { echo "coverage.sh: uv not found. Fetch the pinned uv into this checkout: export PATH=\"\$(scripts/setup-ci-uv.sh):\$PATH\" (or install uv from https://docs.astral.sh/uv/getting-started/installation/ and run: uv sync --locked)" >&2; exit 1; }
uv_version="$(uv --version)"
if [[ "$uv_version" != "uv 0.13.14 "* ]]; then
    echo "coverage.sh: uv version is $uv_version, expected 0.13.14 (pinned in .github/actions/setup/action.yml); fetching pinned uv into .scratch/toolchains/ ..."
    pinned_uv_dir="$("${REPO_ROOT}/scripts/setup-ci-uv.sh")"
    export PATH="${pinned_uv_dir}:$PATH"
    hash -r 2>/dev/null || true
    uv_version="$(uv --version)"
    [[ "$uv_version" == "uv 0.13.14 "* ]] || { echo "coverage.sh: uv version is $uv_version, expected 0.13.14 after fetching pinned uv (pinned in .github/actions/setup/action.yml). Put the fetched uv first on PATH: export PATH=\"\$(scripts/setup-ci-uv.sh):\$PATH\", then rerun." >&2; exit 1; }
fi

echo "==> Building phobos..."
# Hermetic global cache (see scripts/build-release.sh): `zig build` in
# 0.17.1 has no --global-cache-dir; keep the global cache checkout-local.
export XDG_CACHE_HOME="${XDG_CACHE_HOME:-${REPO_ROOT}/.scratch/zig-global-cache}"
mkdir -p -- "$XDG_CACHE_HOME"
# No -j cap: zig defaults to all cores (see scripts/check.sh rationale).
mkdir -p "${BUILD_PREFIX}"
(cd "${REPO_ROOT}" && "${ZIG}" build --seed=0 --cache-dir "${REPO_ROOT}/.scratch/zig-cache" -Doptimize=Debug --prefix "${BUILD_PREFIX}")

echo "==> Running phobos --dump-api..."
mkdir -p "${REPO_ROOT}/.scratch"
"${PHOBOS_BIN}" -d "${REPO_ROOT}/.scratch/api-dump-data" --dump-api > "${DUMP}"
"${PHOBOS_BIN}" --compat forge-x -d "${REPO_ROOT}/.scratch/forge-x-data" --dump-api > "${FORGE_DUMP}"

echo "==> Computing API coverage (upstream + Forge-X)..."
PYTHONPATH="${REPO_ROOT}/tools" uv run --locked python -m api_scanner coverage \
    --baseline "${REPO_ROOT}/api/api_surface.json" --phobos "${DUMP}"
PYTHONPATH="${REPO_ROOT}/tools" uv run --locked python -m api_scanner coverage \
    --baseline "${REPO_ROOT}/api/forge_x_surface.json" --phobos "${FORGE_DUMP}"
PYTHONPATH="${REPO_ROOT}/tools" uv run --locked python -m api_scanner table \
    --phobos "${DUMP}" --check
