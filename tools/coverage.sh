#!/usr/bin/env bash
# Verify 100% Moonraker + Forge-X API name coverage and generated table freshness.
# Run from repo root: tools/coverage.sh
# Steps: (1) Debug build (CI flags), (2) dump upstream & Forge-X APIs under .scratch/,
# (3) compare vs api/api_surface.json & api/forge_x_surface.json, (4) table --check.

set -euo pipefail
export LC_ALL=C
export TZ=UTC

usage() {
    cat <<'USAGE'
Usage: tools/coverage.sh
Build phobos in Debug and write out the API of both profiles, upstream
and Forge-X. Then check that every endpoint, method and notification is
covered and that the generated table is up to date. The exit code is 0
only at 100%. The script takes no arguments. ZIG selects the compiler,
which must report version 0.17.1. scripts/check.sh runs all checks of CI.
USAGE
}
if (($#)); then
    case "$1" in
        -h|--help) usage; exit 0 ;;
        *) echo "coverage.sh: unknown argument: $1 (try --help)" >&2; exit 1 ;;
    esac
fi

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# Isolated prefix avoids overwriting a developer's ReleaseFast binary in zig-out/.
BUILD_PREFIX="${REPO_ROOT}/.scratch/coverage-build"
PHOBOS_BIN="${BUILD_PREFIX}/bin/phobos"
DUMP="${REPO_ROOT}/.scratch/api-dump.json"
FORGE_DUMP="${REPO_ROOT}/.scratch/forge-x-dump.json"

ZIG=${ZIG:-zig}
command -v "${ZIG}" >/dev/null 2>&1 || { echo "coverage.sh: zig not found ('${ZIG}'). Install Zig 0.17.1, or fetch the pinned toolchain into this checkout: export PATH=\"\$(scripts/setup-ci-zig.sh):\$PATH\"" >&2; exit 1; }
zig_version="$("${ZIG}" version)"
[[ "$zig_version" == 0.17.1 ]] || { echo "coverage.sh: zig version is $zig_version, expected 0.17.1 (pinned in build.zig.zon)." >&2; exit 1; }
# Validate pinned uv before building (matches scripts/check.sh).
command -v uv >/dev/null 2>&1 || { echo "coverage.sh: uv not found. Fetch the pinned uv into this checkout: export PATH=\"\$(scripts/setup-ci-uv.sh):\$PATH\" (or install uv from https://docs.astral.sh/uv/getting-started/installation/ and run: uv sync --locked)" >&2; exit 1; }
uv_version="$(uv --version)"
if [[ "$uv_version" != "uv 0.14.0 "* ]]; then
    echo "coverage.sh: uv version is $uv_version, expected 0.14.0 (pinned in .github/actions/setup/action.yml); fetching pinned uv into .scratch/toolchains/ ..."
    pinned_uv_dir="$("${REPO_ROOT}/scripts/setup-ci-uv.sh")"
    export PATH="${pinned_uv_dir}:$PATH"
    hash -r 2>/dev/null || true
    uv_version="$(uv --version)"
    [[ "$uv_version" == "uv 0.14.0 "* ]] || { echo "coverage.sh: uv version is $uv_version, expected 0.14.0 after fetching pinned uv (pinned in .github/actions/setup/action.yml). Put the fetched uv first on PATH: export PATH=\"\$(scripts/setup-ci-uv.sh):\$PATH\", then rerun." >&2; exit 1; }
fi

echo "==> Building phobos..."
# Keep Zig's global cache inside this checkout (see scripts/build-release.sh).
export XDG_CACHE_HOME="${XDG_CACHE_HOME:-${REPO_ROOT}/.scratch/zig-global-cache}"
mkdir -p -- "$XDG_CACHE_HOME"
# There is no -j limit, so zig uses all cores (see scripts/build-release.sh).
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
