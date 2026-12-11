#!/usr/bin/env bash
# Reproduce every check in CI's `checks` job locally, in the same order.
#
# Usage (from repo root):
#   scripts/check.sh
#
# This mirrors .github/workflows/ci.yml's `checks` job: shellcheck, zig fmt,
# build-policy tests, SQLite hashes, Python tests, Ruff/Black/ty,
# perf-harness smoke, and both API-coverage gates. It does NOT run the full
# Zig test suite (scripts/test.sh) or the release builds
# (scripts/build-release.sh); run those before pushing too.
#
# Missing tools are named with an install hint instead of a bare
# "command not found" halfway through the run.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_ROOT"

fail() {
    echo "check.sh: $*" >&2
    exit 1
}

command -v zig >/dev/null 2>&1 || fail "zig not found. Install Zig 0.17.1 (see DEVELOPMENT.md §1)."
command -v uv >/dev/null 2>&1 || fail "uv not found. Install uv (https://docs.astral.sh/uv/getting-started/installation/) then run: uv sync --locked"
command -v shellcheck >/dev/null 2>&1 || fail "shellcheck not found. Install it (e.g. apt install shellcheck) — CI installs it too."

zig_version="$(zig version)"
[[ "$zig_version" == 0.17.1 ]] || fail "zig version is $zig_version, expected 0.17.1 (pinned in build.zig.zon minimum_zig_version)."

echo "==> uv sync --locked"
uv sync --locked

echo "==> shellcheck"
shellcheck -x scripts/*.sh tools/*.sh tools/perf_harness/*.sh tools/perf_harness/tests/*.sh

echo "==> zig fmt --check"
zig fmt --check build.zig build.zig.zon src tests/fixtures/float_abi_probe.zig

echo "==> zig test build.zig (build-policy tests)"
zig test -target native-native-musl build.zig

echo "==> SQLite amalgamation hashes"
(cd vendor/sqlite && sha256sum --check SHA256SUMS)

echo "==> Python tests"
uv run --locked python -m pytest tools/api_scanner/tests tools/client_api_scanner/tests tools/perf_harness/tests tools/release/tests --basetemp=.scratch/ci-pytest

PYTHON_LINT_FILES=(
    tools/perf_harness/plot_perf.py
    tools/perf_harness/report.py
    tools/perf_harness/klippy_stub.py
    tools/perf_harness/tests
    tools/release
    scripts/python-memory.py
)

echo "==> Ruff"
uv run --locked ruff check "${PYTHON_LINT_FILES[@]}"

echo "==> Black"
uv run --locked black --check "${PYTHON_LINT_FILES[@]}"

echo "==> ty"
uv run --locked ty check "${PYTHON_LINT_FILES[@]}"

echo "==> perf-harness smoke"
timeout 90 bash tools/perf_harness/tests/smoke.sh

echo "==> API coverage (upstream + Forge-X) and generated table"
export PYTHONPATH="$REPO_ROOT/tools"
zig build -Doptimize=Debug -j2
zig-out/bin/phobos -d "$PWD/.scratch/ci-api-data" --dump-api > .scratch/ci-api.json
uv run --locked python -m api_scanner coverage --baseline api/api_surface.json --phobos .scratch/ci-api.json
zig-out/bin/phobos --compat forge-x -d "$PWD/.scratch/ci-forge-x-data" --dump-api > .scratch/ci-forge-x.json
uv run --locked python -m api_scanner coverage --baseline api/forge_x_surface.json --phobos .scratch/ci-forge-x.json
uv run --locked python -m api_scanner table --phobos .scratch/ci-api.json --check

echo "check.sh: all CI checks passed"
