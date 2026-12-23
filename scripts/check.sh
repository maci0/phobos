#!/usr/bin/env bash
# Reproduce every check in CI's `checks` job locally, in the same order.
#
# Usage (from repo root):
#   scripts/check.sh
#
# This mirrors .github/workflows/ci.yml's `checks` job: shellcheck,
# timing-script mode pin, zig fmt, build-policy tests, SQLite hashes,
# Python tests, Ruff/Black/ty, perf-harness smoke, and both
# API-coverage gates. It does NOT run the full
# Zig test suite (scripts/test.sh) or the release builds
# (scripts/build-release.sh); run those before pushing too.
#
# Missing tools are named with an install hint instead of a bare
# "command not found" halfway through the run.
set -euo pipefail
export LC_ALL=C
export TZ=UTC
# Hermetic global cache for EVERY zig invocation below (see
# scripts/build-release.sh: `zig build` has no --global-cache-dir in
# 0.17.1). Pinned here, before any build/test, so no step can
# read/write the ambient ~/.cache/zig; the lane step's later pin is
# then a no-op reaffirmation.
REPO_ROOT_EARLY="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export XDG_CACHE_HOME="${XDG_CACHE_HOME:-$REPO_ROOT_EARLY/.scratch/zig-global-cache}"
mkdir -p -- "$XDG_CACHE_HOME"

usage() {
    cat <<'USAGE'
Usage: scripts/check.sh
Reproduce CI's checks job locally in order: shellcheck, timing-script
mode pin, zig fmt, build-policy tests, SQLite hashes, Python tests and
Ruff/Black/ty, perf-harness smoke, backup-restore verification, and
both API-coverage gates plus the generated-table check. Takes no
arguments; missing tools are named with an install hint. It does not
run the full Zig suite (scripts/test.sh) or the release builds
(scripts/build-release.sh).
USAGE
}
if (($#)); then
    case "$1" in
        -h|--help) usage; exit 0 ;;
        *) echo "check.sh: unknown argument: $1 (try --help)" >&2; exit 1 ;;
    esac
fi

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_ROOT"

fail() {
    echo "check.sh: $*" >&2
    exit 1
}

# Per-step timing: the gate's own time must be visible, not guessed.
# Each step_start records the previous step's wall seconds; a summary
# prints at exit (success or failure) so the slowest step is named in
# the log. SECONDS is a bash builtin (no fork per step).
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
    echo "check.sh: step times (s):"
    for i in "${!STEP_NAMES[@]}"; do
        printf 'check.sh:   %4ss  %s\n' "${STEP_SECS[$i]}" "${STEP_NAMES[$i]}"
    done
    printf 'check.sh:   %4ss  %s (in progress at exit)\n' "$((SECONDS - STEP_START))" "$STEP_LABEL"
}
trap print_step_times EXIT

ZIG=${ZIG:-zig}
command -v "${ZIG}" >/dev/null 2>&1 || fail "zig not found ('${ZIG}'). Install Zig 0.17.1 (see CONTRIBUTING.md section 1) or fetch the pinned toolchain into this checkout: export PATH=\"\$(scripts/setup-ci-zig.sh):\$PATH\""
# Export so `zig` calls below and child scripts resolve the same compiler.
zig_bin_dir="$(dirname "$(command -v "${ZIG}")")"
export PATH="${zig_bin_dir}:$PATH"
command -v uv >/dev/null 2>&1 || fail "uv not found. Fetch the pinned uv into this checkout: export PATH=\"\$(scripts/setup-ci-uv.sh):\$PATH\" (or install uv from https://docs.astral.sh/uv/getting-started/installation/ and run: uv sync --locked)"
command -v shellcheck >/dev/null 2>&1 || fail "shellcheck not found. Install it (e.g. apt install shellcheck=0.9.0-1) — CI installs it too."
command -v rg >/dev/null 2>&1 || fail "rg (ripgrep) not found. Install it (e.g. apt install ripgrep=14.1.0-1) — CI installs it too."
command -v jq >/dev/null 2>&1 || fail "jq not found. Install it (e.g. apt install jq=1.7.1-3ubuntu0.24.04.3) — the perf-harness smoke step needs it."
# Keep in step with the exact apt pins in .github/workflows/ci.yml: a
# floating ripgrep/shellcheck/jq would lint and discover scripts
# differently locally and in CI (same rationale as the uv gate below).
rg_version="$(rg --version | head -n 1)"
[[ "$rg_version" == "ripgrep 14.1.0"* ]] || fail "rg version is '$rg_version', expected ripgrep 14.1.0 (pinned in .github/workflows/ci.yml)."
shellcheck_version="$(shellcheck --version | awk '/^version:/ {print $2; exit}')"
[[ "$shellcheck_version" == "0.9.0" ]] || fail "shellcheck version is '$shellcheck_version', expected 0.9.0 (pinned in .github/workflows/ci.yml)."
jq_version="$(jq --version)"
[[ "$jq_version" == "jq-1.7"* ]] || fail "jq version is '$jq_version', expected jq-1.7 (pinned in .github/workflows/ci.yml)."
# GNU sha256sum (Linux); BSD/macOS fallback is shasum -a 256.
if command -v sha256sum >/dev/null 2>&1; then
    sha256() { sha256sum "$@"; }
    sha256_check() { sha256sum --check "$@"; }
elif command -v shasum >/dev/null 2>&1; then
    sha256() { shasum -a 256 "$@"; }
    sha256_check() { shasum -a 256 --check - "$@"; }
else
    fail "sha256sum (or shasum) not found. Install coreutils (Linux) or use BSD shasum — the SQLite hash step needs it."
fi
# The backup-verify fabrication step below invokes bare `python3` (not
# `uv run python`); preflight it so a missing interpreter fails here
# named, not mid-run as "command not found" after the long test steps.
command -v python3 >/dev/null 2>&1 || fail "python3 not found. Install Python 3.12 (see DEVELOPMENT.md section 1; CI provides it via uv) — the backup-fixture fabrication step needs a bare python3."

zig_version="$("${ZIG}" version)"
[[ "$zig_version" == 0.17.1 ]] || fail "zig version is $zig_version, expected 0.17.1 (pinned in build.zig.zon minimum_zig_version). Set ZIG to the pinned toolchain (scripts/setup-ci-zig.sh fetches it into .scratch/toolchains/)."

# Keep in step with version in .github/actions/setup/action.yml: a
# floating uv would let an unreviewed toolchain resolve and install the
# locked Python dependencies differently locally and in CI. Like the
# pinned Zig and Vegeta, a missing/wrong ambient uv falls back to the
# verified project-local fetch rather than demanding a global install.
uv_version="$(uv --version)"
if [[ "$uv_version" != "uv 0.13.15 "* ]]; then
    echo "check.sh: uv version is $uv_version, expected 0.13.15 (pinned in .github/actions/setup/action.yml); fetching pinned uv into .scratch/toolchains/ ..."
    pinned_uv_dir="$(scripts/setup-ci-uv.sh)"
    export PATH="${pinned_uv_dir}:$PATH"
    hash -r 2>/dev/null || true
    uv_version="$(uv --version)"
    [[ "$uv_version" == "uv 0.13.15 "* ]] || fail "uv version is $uv_version, expected 0.13.15 after fetching pinned uv (pinned in .github/actions/setup/action.yml). Put the fetched uv first on PATH: export PATH=\"\$(scripts/setup-ci-uv.sh):\$PATH\", then rerun."
fi

step_start "uv sync --locked"
uv sync --locked

# CI installs the pinned Vegeta (sudo scripts/install-vegeta.sh) so the
# loadtest test runs instead of skipping. Locally, fetch the same pinned
# binary into .scratch/ when missing — no sudo, no global state.
if ! command -v vegeta >/dev/null 2>&1; then
    step_start "vegeta (pinned, local install)"
    VEGETA_INSTALL_DIR="$REPO_ROOT/.scratch/toolchains/vegeta" scripts/install-vegeta.sh
    export PATH="$REPO_ROOT/.scratch/toolchains/vegeta:$PATH"
fi
# Never skip silently: if vegeta is still missing/wrong after the install
# attempt, fail here naming it — otherwise test_metrics.py's skipif turns a
# missing tool into a green gate that never ran the loadtest body-drain check.
command -v vegeta >/dev/null 2>&1 || fail "vegeta not found after install attempt; loadtest test would skip. Install pinned Vegeta (scripts/install-vegeta.sh) and rerun."
vegeta_version="$(vegeta --version 2>&1)"
[[ "$vegeta_version" == *"Version: v12.13.0"* ]] || fail "vegeta version is $vegeta_version, expected v12.13.0 (pinned in scripts/install-vegeta.sh)."

step_start "shellcheck"
# Every shell script in the tree, not a hand-maintained glob subset:
# build-release.sh / install-vegeta.sh / setup-ci-zig.sh / test.sh were
# previously omitted while check.sh itself and the perf harness were linted.
# -x follows sourced helpers (common.sh); rg --files keeps this in step
# with new scripts instead of a glob that silently misses subdirectories.
# Discover tree-wide (--hidden, minus vendor/output dirs): a fixed root
# list (scripts/ tools/ .github/) would silently miss a script added at
# the repo root, in examples/ or conformance/ — the same failure the
# hand-kept glob subset had, one level up.
mapfile -t SHELL_SCRIPTS < <(rg --files --hidden -g '!.git/**' -g '!.scratch/**' -g '!.venv/**' -g '!.testenv/**' -g '!.zig-cache/**' -g '!zig-out/**' -g '!vendor/**' -g '!__pycache__/**' | rg '\.sh$' | LC_ALL=C sort)
# Fail closed on an empty list: `shellcheck -x` with no files exits 3
# (usage), but a future refactor to a guarded call could turn an empty
# collection (rg missing a tree) into a silent pass over zero scripts.
(( ${#SHELL_SCRIPTS[@]} > 0 )) || fail "shellcheck: no shell scripts found via rg (tree-wide, vendor/output excluded); refusing to pass over an empty list."
printf 'check.sh: shellcheck on %s scripts\n' "${#SHELL_SCRIPTS[@]}"
# Optional checks beyond the default set, each verified clean on the
# tree at introduction: nullary conditions, unassigned uppercase vars,
# deprecated `which`, unquoted-safe vars, single-bracket tests. Every
# name must appear in the pinned shellcheck's --list-optional output:
# 0.9.0 silently ignores an unknown --enable name, so a check that
# does not exist here would configure a gate that never runs.
# --enable=all stays off: its style/info checks (SC2250 braces, SC2312
# masked returns) fire hundreds of times on this tree's idioms.
shellcheck --enable=avoid-nullary-conditions,check-unassigned-uppercase,deprecate-which,quote-safe-variables,require-double-brackets -x "${SHELL_SCRIPTS[@]}"

step_start "timing scripts build the shipped mode"
# Benchmark/profile/memory scripts take speed-dependent figures; a
# bare build there would silently measure Debug. Pin each one.
# The list is discovered, not hand-kept: any script sourcing the perf
# harness helper (common.sh) or naming vegeta/perf is a timing script,
# so a new one cannot inherit no gate by omission. Every discovered
# script must be classified below; a new one fails naming itself until
# a maintainer pins its mode (or names it non-building here).
# The mode is pinned by variable (BUILD_MODE) so this gate fails on the
# concrete line that builds the measured binary — a grep of the file for
# the flag anywhere (e.g. in this comment or an echo) would pass on a
# bare build added beside it. Direct flag form stays acceptable too.
# Build lines match case-insensitively: every shipped timing script
# invokes "${ZIG:-zig}" / "$ZIG" (uppercase), which a lowercase-only
# `zig.*build` pattern misses entirely (zero lines read, gate green).
TIMING_SCRIPTS=(scripts/measure-memory.sh tools/perf_harness/bench_local.sh tools/perf_harness/profile.sh)
# common.sh is the shared helper every timing script sources; it builds
# nothing itself (callers pin the mode), so it is non-building by role.
# Python timing helpers (report/plot/metrics) likewise build nothing:
# they format vegeta output captured by a pinned shell script.
TIMING_NON_BUILDING=(tools/perf_harness/common.sh tools/perf_harness/loadtest.sh tools/perf_harness/compare.sh scripts/install-vegeta.sh tools/perf_harness/tests/smoke.sh tools/perf_harness/tests/cleanup_failure.sh examples/backup-offdevice.sh tools/perf_harness/report.py tools/perf_harness/plot_perf.py tools/perf_harness/tests/test_metrics.py tools/perf_harness/tests/test_plot_perf.py tools/release/tests/test_dependency_manifest.py)
mapfile -t DISCOVERED_TIMING < <(rg -l -i -g '*.sh' -g '*.py' -g '!.scratch/**' -g '!vendor/**' -g '!zig-out/**' -g '!scripts/check.sh' -- 'common\.sh|vegeta|perf (record|report)' . 2>/dev/null | sed 's|^\./||' | LC_ALL=C sort -u || true)
(( ${#DISCOVERED_TIMING[@]} > 0 )) || fail "timing-scripts: no scripts discovered via rg (common.sh/vegeta/perf); refusing to pass over an empty list."
for discovered in "${DISCOVERED_TIMING[@]}"; do
    case " ${TIMING_SCRIPTS[*]} ${TIMING_NON_BUILDING[*]} " in
        *" $discovered "*) ;;
        *) fail "timing-scripts: unclassified timing script '$discovered' builds or measures without a mode pin; add it to TIMING_SCRIPTS (pin -Doptimize=ReleaseFast) or TIMING_NON_BUILDING (builds nothing) in scripts/check.sh" ;;
    esac
done
for script in "${TIMING_NON_BUILDING[@]}"; do
    # Non-building measurers must keep building nothing: a build line
    # appearing here measures whatever mode it happens to pick.
    # Comment lines are prose, not invocations (the helper's own header
    # mentions `zig build` in passing), so they do not count.
    if rg -ni -- '(zig|ZIG)[^#\n]*build' "$script" | grep -v '^[0-9]*:[[:space:]]*#' | grep -v 'build\.zig\.zon'; then
        fail "$script is classified non-building but contains a build line; pin -Doptimize=ReleaseFast and move it to TIMING_SCRIPTS"
    fi
done
for script in "${TIMING_SCRIPTS[@]}"; do
    rg -q -- '-Doptimize=ReleaseFast|-Doptimize=\$\{BUILD_MODE|BUILD_MODE=ReleaseFast' "$script" || { echo "$script does not build ReleaseFast" >&2; exit 1; }
done
# Every build line in a timing script must carry ReleaseFast in
# either form; a line relying on the variable needs BUILD_MODE pinned.
# It must also carry --seed=0 and the hermetic .scratch cache, like
# test.sh/build-release.sh: without --cache-dir the build reads and
# writes the ambient ~/.cache/zig, so a stale entry changes what is
# measured and CI/local figures diverge for no recorded reason. The
# same applies to the global cache: `zig build` in 0.17.1 has no
# --global-cache-dir, so timing scripts must also pin
# XDG_CACHE_HOME checkout-locally (via common.sh, like LC_ALL/TZ).
# Fail closed on zero matched lines: a script whose build line the
# pattern misses (renamed variable, split line) must not pass over
# zero lines — the same silent-pass shape as an empty glob above.
# shellcheck disable=SC2016 # BUILD_MODE branch matches literal script text; must not expand here
for script in "${TIMING_SCRIPTS[@]}"; do
    build_lines=$(rg -ni -- '(zig|ZIG).*build' "$script" | grep -v '^[0-9]*:#' || true)
    [[ -n $build_lines ]] || fail "$script: no build lines matched (pattern (zig|ZIG).*build); cannot prove ReleaseFast pin — refusing to pass over zero lines"
    while IFS= read -r line; do
        case "$line" in
            *'-Doptimize=ReleaseFast'*|*'-Doptimize=${BUILD_MODE}'*) ;;
            *) echo "$script: timing script has a zig build without -Doptimize=ReleaseFast: $line" >&2; exit 1 ;;
        esac
        case "$line" in
            *'--seed=0'*) ;;
            *) echo "$script: timing script has a zig build without --seed=0 (reproducible-build mode): $line" >&2; exit 1 ;;
        esac
        case "$line" in
            *'--cache-dir .scratch/zig-cache'*|*'--cache-dir=.scratch/zig-cache'*) ;;
            *) echo "$script: timing script has a zig build without --cache-dir .scratch/zig-cache (hermetic mode): $line" >&2; exit 1 ;;
        esac
    done <<< "$build_lines"
done

step_start "C hardening flags pinned in build.zig"
# Every C flag list in build.zig (first-party, probes, SQLite) must pin
# _FORTIFY_SOURCE=2 so a refactor cannot silently drop it from a shipped
# or test binary. Occurrence-counted (rg -o), not grep-anywhere: a comment
# mentioning the flag must not satisfy the gate.
fortify_count=$(rg -o -- '-D_FORTIFY_SOURCE=2' build.zig | wc -l | tr -d ' ')
[[ "$fortify_count" =~ ^[0-9]+$ ]] || fortify_count=0
(( fortify_count >= 7 )) || fail "build.zig: expected >=7 -D_FORTIFY_SOURCE=2 pins (first-party x2, probes x4, SQLite x1), found $fortify_count"
# Full RELRO likewise pinned in build.zig (link_z_relro=true +
# link_z_lazy=false on all three executables => -z relro,-z now),
# not left to the Zig/lld default a toolchain bump could flip.
relro_count=$(rg -o -- 'link_z_relro = true' build.zig | wc -l | tr -d ' ')
[[ "$relro_count" =~ ^[0-9]+$ ]] || relro_count=0
(( relro_count >= 3 )) || fail "build.zig: expected >=3 link_z_relro=true pins (phobos + float probe + local-time probe), found $relro_count"
lazy_count=$(rg -o -- 'link_z_lazy = false' build.zig | wc -l | tr -d ' ')
[[ "$lazy_count" =~ ^[0-9]+$ ]] || lazy_count=0
(( lazy_count >= 3 )) || fail "build.zig: expected >=3 link_z_lazy=false pins (phobos + float probe + local-time probe), found $lazy_count"
# Timing scripts must also pin locale/timezone via common.sh (or directly):
# a bare build there inherits host LC_ALL/TZ and wall-clock, making
# perf/memory figures locale-dependent.
for script in "${TIMING_SCRIPTS[@]}"; do
    if rg -q -- 'common\.sh' "$script"; then
        rg -q -- 'export LC_ALL=C' tools/perf_harness/common.sh || fail "tools/perf_harness/common.sh does not pin LC_ALL=C (timing builds inherit host locale)"
        rg -q -- 'export TZ=UTC' tools/perf_harness/common.sh || fail "tools/perf_harness/common.sh does not pin TZ=UTC (timing builds inherit host timezone)"
        rg -q -- 'XDG_CACHE_HOME=.*\.scratch/zig-global-cache' tools/perf_harness/common.sh || fail "tools/perf_harness/common.sh does not pin a checkout-local XDG_CACHE_HOME (timing builds read/write the ambient ~/.cache/zig global cache)"
        # Pinned-compiler guard: without it a timing script measures
        # whatever ambient zig is on PATH, not the shipped 0.17.1 binary.
        rg -q -- 'check_pinned_zig\(\)' tools/perf_harness/common.sh || fail "tools/perf_harness/common.sh does not define check_pinned_zig (timing builds accept any ambient zig)"
        rg -q -- 'check_pinned_zig' "$script" || fail "$script does not call check_pinned_zig before building (ambient zig version not pinned)"
    else
        rg -q -- 'export LC_ALL=C' "$script" || fail "$script does not pin LC_ALL=C and does not source common.sh"
        rg -q -- 'export TZ=UTC' "$script" || fail "$script does not pin TZ=UTC and does not source common.sh"
        rg -q -- 'XDG_CACHE_HOME=.*\.scratch/zig-global-cache' "$script" || fail "$script does not pin a checkout-local XDG_CACHE_HOME and does not source common.sh"
        rg -q -- '0\.17\.1' "$script" || fail "$script does not pin Zig 0.17.1 (timing builds accept any ambient zig)"
    fi
done

step_start "zig fmt --check"
# Discover every .zig file tree-wide instead of the hand-listed
# `build.zig src tests/fixtures/float_abi_probe.zig`: a new .zig file
# outside src/ (a fixture, a tool, a root module) escaped fmt silently.
# vendor/ holds only C SQLite sources today; excluding it keeps a
# future vendored .zig from failing fmt on upstream style. Fail closed
# on an empty discovery, like the shellcheck list.
mapfile -t ZIG_FILES < <(rg --files --hidden -g '!.git/**' -g '!.scratch/**' -g '!.venv/**' -g '!.testenv/**' -g '!.zig-cache/**' -g '!zig-out/**' -g '!vendor/**' -g '!__pycache__/**' | rg '\.zig$' | LC_ALL=C sort)
(( ${#ZIG_FILES[@]} > 0 )) || fail "zig fmt: no .zig files found via rg (tree-wide, vendor/output excluded); refusing to pass over an empty list."
printf 'check.sh: zig fmt --check on %s files\n' "${#ZIG_FILES[@]}"
zig fmt --check build.zig.zon "${ZIG_FILES[@]}"

step_start "zig test build.zig (build-policy tests)"
# --seed is a `zig build` flag only (0.17.1 `zig test` rejects it); the
# hermetic cache-dir is the reproducibility pin that applies here.
policy_log=".scratch/ci-policy-test.log"
mkdir -p -- .scratch
zig test --cache-dir .scratch/zig-cache --global-cache-dir .scratch/zig-cache -target native-native-musl build.zig 2>&1 | tee "$policy_log"
policy_ran=$(grep -Ec '^[0-9]+/[0-9]+ ' "$policy_log" || true)
[[ $policy_ran =~ ^[0-9]+$ ]] || policy_ran=0
policy_skips=$(grep -c 'SKIP ' "$policy_log" || true)
[[ $policy_skips =~ ^[0-9]+$ ]] || policy_skips=0
policy_total=$(grep -Eo '^[0-9]+/[0-9]+' "$policy_log" | head -n 1 | cut -d/ -f2)
policy_missing=$(python3 - "$policy_log" "$policy_total" <<'POLICOPY'
import re, sys
nums = []
for line in open(sys.argv[1], encoding="utf-8", errors="replace"):
    m = re.match(r"^(\d+)/", line)
    if m:
        nums.append(int(m.group(1)))
total = int(sys.argv[2]) if sys.argv[2].isdigit() else 0
print(" ".join(str(n) for n in range(1, total + 1) if n not in set(nums)) if nums != list(range(1, total + 1)) else "")
POLICOPY
)
echo "check.sh: build-policy tests reported: $policy_ran of ${policy_total:-?} (log: $policy_log)"
# A zero-test zig test exits 0 printing "All 0 tests passed." — prove
# the declared build-policy tests actually ran instead of trusting the
# exit code alone. Require every number 1..total exactly once (a
# truncated log loses trailing tests silently) and zero skips: a
# skipped policy test is a gate that did not run, and build.zig's
# tests have no documented skip gate to allow here.
(( policy_ran >= 1 )) || fail "zig test build.zig reported $policy_ran test(s); refusing a zero-test pass (build-policy tests may have been lost)"
[[ $policy_total =~ ^[0-9]+$ ]] || fail "zig test build.zig log has no numbered tests (total='${policy_total}'); refusing a zero-test pass"
if [[ -n $policy_missing ]]; then
    fail "zig test build.zig is missing numbered test(s): $policy_missing (reported $policy_ran of $policy_total); refusing an incomplete pass"
fi
if (( policy_skips > 0 )); then
    grep 'SKIP ' "$policy_log" || true
    fail "zig test build.zig skipped $policy_skips test(s); a skipped policy test is a gate that did not run"
fi

step_start "every artifact compiles in the unoptimized edit-loop mode"
# The edit loop builds Debug; an artifact only the optimized graph
# compiles (both probes are not default installs) would break there
# first, on the next person's machine. One graph step (compile-all in
# build.zig) depends on every artifact's compile step, so a new
# artifact joins by construction; a renamed/removed step fails here
# by name. No run, no install into zig-out/ (--prefix is scratch).
rm -rf -- .scratch/debug-compile-all
mkdir -p -- .scratch/debug-compile-all
zig build compile-all --seed=0 --cache-dir .scratch/zig-cache -Doptimize=Debug --prefix .scratch/debug-compile-all
# compile-all installs exactly the default deliverable; the probes
# and test binary are compile-only inputs (their compile steps, not
# install wrappers, are its dependencies), so anything beyond phobos
# here means an artifact leaked onto the default install.
compile_all_installed=$(cd .scratch/debug-compile-all && find . -type f | LC_ALL=C sort)
[[ $compile_all_installed == './bin/phobos' ]] || fail "compile-all installed unexpected files: $compile_all_installed (expected exactly ./bin/phobos)"
# test-check contract stays pinned separately (compile-only, installs
# nothing into a fresh empty prefix).
rm -rf -- .scratch/debug-test-check
mkdir -p -- .scratch/debug-test-check
zig build test-check --seed=0 --cache-dir .scratch/zig-cache -Doptimize=Debug --prefix .scratch/debug-test-check
[[ -z "$(find .scratch/debug-test-check -type f -print 2>/dev/null | head -n 1)" ]] || fail "test-check installed files into .scratch/debug-test-check; its contract is compile-only"

step_start "SQLite amalgamation hashes"
(cd vendor/sqlite && sha256_check SHA256SUMS)

step_start "Release SBOM sqlite entry matches vendored sources"
uv run --locked python - <<'PY'
import hashlib, json, sys
from pathlib import Path
sys.path.insert(0, "tools")
from release.prepare import sbom_document, sqlite_version_and_hash
root = Path(".")
version = "0.0.0"
# asset hashes are inputs; use real vendored file hashes as probe values
probe = {n: hashlib.sha256((root / "vendor/sqlite" / n).read_bytes()).hexdigest() for n in ("sqlite3.c",)}
sbom = sbom_document(root, version, probe)
sqlite = next(c for c in sbom["components"] if c["name"] == "sqlite3")
ver, chash = sqlite_version_and_hash(root)
assert sqlite["version"] == ver, sqlite
assert sqlite["hashes"][0]["content"] == chash == probe["sqlite3.c"], sqlite
assert sqlite["bom-ref"] in sbom["dependencies"][0]["dependsOn"]
print("sbom sqlite entry OK:", ver, chash)
PY

step_start "every declared test file is collected by a running binary"
# A test file reached by import is not a test collected: pytest collects by
# directory + test_*.py pattern, and Zig collects only modules reachable from
# the test root (main.zig refAllDecls). Guard both lists against silent drift
# (fail, naming the orphan) instead of trusting the hand-kept lists below.
uv run --locked python - <<'PY'
import os, pathlib, re, subprocess, sys
root = pathlib.Path(".")
py_dirs = ["tools/api_scanner/tests", "tools/client_api_scanner/tests",
           "tools/perf_harness/tests", "tools/release/tests"]
# Tracked plus untracked-but-not-ignored files: gitignored trees (.scratch/,
# .testenv/, vendor clones) hold copies and third-party tests, not ours.
listed = subprocess.run(["git", "ls-files", "-z", "--cached", "--others",
                         "--exclude-standard", "--", "*test_*.py"],
                        capture_output=True, text=True, check=True).stdout
on_disk = sorted(p for p in listed.split("\0")
                 if p and pathlib.PurePath(p).name.startswith("test_")
                 and "vendor" not in pathlib.PurePath(p).parts)
orphans = [p for p in on_disk if not any(p.startswith(d + "/") for d in py_dirs)]
if orphans:
    print("python test files in no pytest directory:", orphans, file=sys.stderr)
    sys.exit(1)
out = subprocess.run([sys.executable, "-m", "pytest", *py_dirs,
                      "--collect-only", "-q", "--basetemp=.scratch/ci-collect"],
                     capture_output=True, text=True)
if out.returncode != 0:
    print(out.stdout[-2000:], out.stderr[-2000:], file=sys.stderr)
    sys.exit(1)
collected_files = {line.split("::")[0].strip() for line in out.stdout.splitlines() if "::" in line}
missing = [p for p in on_disk if p not in collected_files]
if missing:
    print("python test files collecting zero tests:", missing, file=sys.stderr)
    sys.exit(1)
print(f"python collected check OK: {len(on_disk)} files, "
      f"{sum(1 for l in out.stdout.splitlines() if '::' in l)} tests")
imp = re.compile(r'@import\("([^"]+)"\)')
files = sorted((root / "src").rglob("*.zig"))
allset = {str(p) for p in files}
graph = {}
for fp in files:
    outs = set()
    for m in imp.finditer(fp.read_text(errors="ignore")):
        rel = m.group(1)
        if rel in ("builtin", "build_options", "root", "std"):
            continue
        outs.add(os.path.normpath(os.path.join(str(fp.parent), rel)))
    graph[str(fp)] = outs
seen, stack = set(), ["src/main.zig"]
while stack:
    cur = stack.pop()
    if cur in seen:
        continue
    seen.add(cur)
    stack.extend(graph.get(cur, ()))
orphan_tests = [x for x in sorted(allset - seen)
                if re.search(r"(?m)^\s*test\s", pathlib.Path(x).read_text(errors="ignore"))]
if orphan_tests:
    print("zig test files unreachable from src/main.zig:", orphan_tests, file=sys.stderr)
    sys.exit(1)
print(f"zig reachable check OK: {len(allset)} files, 0 unreachable test files")
PY

step_start "Python tests"
# --durations=0 (all, not just 10): per-test times and every skip reason
# reason land in the CI log, so a silently-gated test (e.g. vegeta missing,
# test_metrics.py skipif) is visible instead of buried. Cost: log lines only.
uv run --locked python -m pytest tools/api_scanner/tests tools/client_api_scanner/tests tools/perf_harness/tests tools/release/tests --basetemp=.scratch/ci-pytest -rs --durations=0 --junitxml=.scratch/ci-pytest-junit.xml
# Never skip silently: -rs prints skips but pytest still exits 0, so a
# missing vegeta/matplotlib would pass while running nothing. Fail
# closed if the junit proves tests were skipped or cannot be read
# (missing file, malformed XML, absent counts). Mirrors test.sh's
# strict Zig-skip count; no test in these dirs may skip.
uv run --locked python - <<'PY'
import sys
import xml.etree.ElementTree as ET
path = ".scratch/ci-pytest-junit.xml"
try:
    tree = ET.parse(path)
except Exception as exc:
    print(f"check.sh: error: cannot read pytest junit {path}: {exc}. Failing closed.", file=sys.stderr)
    sys.exit(1)
skipped = 0
names = []
suites = list(tree.getroot().iter("testsuite"))
# Fail closed on an empty junit: no testsuite means pytest wrote no
# counts at all, and `(suite.get("skipped") or 0)` would sum to a
# passing 0 over zero suites — the same silent-pass shape as a missing
# skipped attribute, which pytest always emits. Require at least one
# suite with a parseable skipped count.
if not suites:
    print(f"check.sh: error: no testsuite in pytest junit {path}; cannot prove the skip count. Failing closed.", file=sys.stderr)
    sys.exit(1)
for suite in suites:
    raw = suite.get("skipped")
    if raw is None:
        print(f"check.sh: error: testsuite in {path} has no skipped count; cannot prove the skip count. Failing closed.", file=sys.stderr)
        sys.exit(1)
    try:
        skipped += int(raw)
    except ValueError:
        print(f"check.sh: error: unparseable skipped count in {path}. Failing closed.", file=sys.stderr)
        sys.exit(1)
for case in tree.getroot().iter("testcase"):
    skipped_el = case.find("skipped")
    if skipped_el is not None:
        names.append(f"{case.get('classname')}::{case.get('name')} ({skipped_el.get('message') or 'no reason'})")
if skipped or names:
    print(f"check.sh: error: {skipped} pytest test(s) skipped; a skipped test is not a passed test. Skipped: {names}. Install the missing tool (vegeta / locked deps) and rerun.", file=sys.stderr)
    sys.exit(1)
print("check.sh: pytest junit OK: 0 skipped")
PY

PYTHON_LINT_FILES=(
    tools/perf_harness/plot_perf.py
    tools/perf_harness/report.py
    tools/perf_harness/klippy_stub.py
    tools/perf_harness/tests
    tools/release
    scripts/python-memory.py
    # Full ruff/black clean today (verified with the pyproject select
    # and `black --check`); the rest of api_scanner stays ty-only.
    tools/api_scanner/__init__.py
    tools/api_scanner/tests/__init__.py
    tools/api_scanner/tests/conftest.py
)
# ty covers the partially-typed scanner/conformance tree too (full ruff/black
# there is still dirty legacy; ty passes after the Endpoint/test fixes).
PYTHON_TY_FILES=(
    "${PYTHON_LINT_FILES[@]}"
    tools/api_scanner
    tools/client_api_scanner
    tools/coverage_heatmap.py
    tools/heatmap_png.py
    conformance
)

step_start "Ruff"
uv run --locked ruff check "${PYTHON_LINT_FILES[@]}"

step_start "Black"
uv run --locked black --check "${PYTHON_LINT_FILES[@]}"

step_start "ty"
# --error-on-warning: warning-level diagnostics (e.g. missing generic
# type arguments) must fail the gate, not scroll by. Clean today.
uv run --locked ty check --error-on-warning "${PYTHON_TY_FILES[@]}"

step_start "Ruff (proven-clean categories on the ty-only tree)"
# A, PIE, PLC (minus PLC0415: deferred imports in conformance/replay.py
# retry loops), W, RET, LOG, G, FA, PGH, PLE, PLW, PYI, TC, TRY004,
# TRY201, ARG, DTZ, ERA, FIX, FLY, Q, TID, AIR, FURB, NPY, RSE, T10, YTT, EXE, B
# (bugbear, incl. B039/B904/B905), TRY300, TRY301, TRY400, TRY401, RUF012, UP, PERF,
# SIM, C4, I, E702, E1, E7, C41, ISC, ICN, N, PT, S (minus the six
# per-file-ignored rules below) and RUF are proven clean on the full
# Python tree; enforce them there so the scanner/conformance tree
# cannot regress on those categories while its remaining ruff/black
# debt is worked off category by category. The S ignores name
# intentional code, not debt: S101 assert-by-design in tests, S603/
# S607 fixed-argv subprocess in operators, S108 stub log/config
# paths, S110 readiness polls that retry until a deadline, S311
# seeded fuzz RNG. E501 stays out of this tree-wide line (112
# legacy long lines incl. 311-char generated-table rows) but is
# enforced on PYTHON_LINT_FILES via pyproject.toml, so new linted
# files cannot introduce long lines.
uv run --locked ruff check --select A,PIE,PLC,W,RET,LOG,G,FA,PGH,PLE,PLW,PYI,TC,TRY004,TRY201,TRY300,TRY301,TRY400,TRY401,B,B039,RUF012,ARG,DTZ,ERA,FIX,FLY,Q,TID,AIR,FURB,NPY,RSE,T10,YTT,EXE,UP,PERF,SIM,C4,I,E702,E1,E7,C41,ISC,ICN,N,PT,S,RUF --ignore PLC0415,S101,S603,S607,S108,S110,S311 "${PYTHON_TY_FILES[@]}"

step_start "every Python file is linted, typed or named uncovered"
# PYTHON_LINT_FILES / PYTHON_TY_FILES above are hand-kept root lists: a
# new .py file under a root nobody listed (a new top-level tools/ module,
# a new scripts/ helper) escaped ruff, black and ty silently, the same
# drift the shellcheck glob subset had. Inventory every .py in the tree
# (vendor/output excluded, like the shellcheck/zig-fmt discovery) and
# fail, naming each orphan as uncovered, until it joins a list above —
# or, deliberately, PYTHON_UNCOVERED below with a reason. A listed
# entry that matches nothing on disk also fails, so a renamed tree
# cannot shrink the gate unnoticed.
PYTHON_UNCOVERED=(
    # Deliberately outside full ruff/black (the legacy tree below had
    # 559 findings incl. 114 E501). They are still typed via
    # PYTHON_TY_FILES; the F,E9 floor below additionally catches dead
    # imports/variables there that ty and the proven-clean categories
    # miss. Listing them here names the intent; a file listed ONLY here
    # (in no TY entry) runs under the F,E9 floor alone.
    conformance/capture.py
    conformance/replay.py
    tools/api_scanner
    tools/client_api_scanner
    tools/coverage_heatmap.py
    tools/heatmap_png.py
)
mapfile -t PYTHON_FILES < <(rg --files --hidden -g '!.git/**' -g '!.scratch/**' -g '!.venv/**' -g '!.testenv/**' -g '!.zig-cache/**' -g '!zig-out/**' -g '!vendor/**' -g '!__pycache__/**' | rg '\.py$' | LC_ALL=C sort)
(( ${#PYTHON_FILES[@]} > 0 )) || fail "python inventory: no .py files found via rg (tree-wide, vendor/output excluded); refusing to pass over an empty list."
uv run --locked python - "${PYTHON_LINT_FILES[@]}" ::: "${PYTHON_TY_FILES[@]}" ::: "${PYTHON_UNCOVERED[@]}" ::: "${PYTHON_FILES[@]}" <<'PY'
import sys

def covered(path: str, entries: list[str]) -> bool:
    return any(path == e or path.startswith(e + "/") for e in entries)

def split(argv: list[str]) -> list[list[str]]:
    groups: list[list[str]] = [[]]
    for arg in argv:
        if arg == ":::":
            groups.append([])
        else:
            groups[-1].append(arg)
    return groups

lint_entries, ty_entries, uncovered_entries, py_files = split(sys.argv[1:])
on_disk = set(py_files)
errors: list[str] = []
for label, entries in (("PYTHON_LINT_FILES", lint_entries),
                       ("PYTHON_TY_FILES", ty_entries),
                       ("PYTHON_UNCOVERED", uncovered_entries)):
    for entry in entries:
        if entry not in on_disk and not any(f.startswith(entry + "/") for f in on_disk):
            # A directory entry is covered by its files; a file entry
            # must exist exactly. Either way a stale entry names itself.
            errors.append(f"{label} entry matches no .py file: {entry}")
orphans = [f for f in py_files
           if not (covered(f, lint_entries) or covered(f, ty_entries)
                   or covered(f, uncovered_entries))]
if orphans:
    errors.append(
        ".py file(s) in no lint/ty/uncovered list (add to PYTHON_LINT_FILES, "
        f"PYTHON_TY_FILES or PYTHON_UNCOVERED in scripts/check.sh): {orphans}")
if errors:
    for error in errors:
        print(f"check.sh: error: python inventory: {error}", file=sys.stderr)
    sys.exit(1)
print(f"check.sh: python inventory OK: {len(py_files)} files, "
      f"{sum(covered(f, lint_entries) for f in py_files)} linted, "
      f"{sum(covered(f, ty_entries) and not covered(f, lint_entries) for f in py_files)} ty-only, "
      f"{sum(covered(f, uncovered_entries) and not covered(f, lint_entries) and not covered(f, ty_entries) for f in py_files)} uncovered-only")
PY

step_start "Ruff (F,E9 floor on the uncovered-named tree)"
# The uncovered-named files above still catch real bugs today: unused
# imports/variables (F) and syntax/runtime errors (E9) on the whole
# Python tree. Fixing F on the legacy tree (20 findings) earned this
# floor; the remaining E501/UP/ANN/... debt stays out until worked off
# category by category, like the proven-clean categories above. Nothing
# in the tree is outside every ruff selection after this step.
uv run --locked ruff check --select F,E9 tools conformance scripts/python-memory.py

step_start "perf-harness smoke"
# GNU timeout is absent on some BSD/macOS hosts (Homebrew: gtimeout);
# probe both spellings, else run direct.
TIMEOUT_CMD=$(command -v timeout || command -v gtimeout || true)
if [[ -n $TIMEOUT_CMD ]]; then
    "$TIMEOUT_CMD" 90 bash tools/perf_harness/tests/smoke.sh
else
    bash tools/perf_harness/tests/smoke.sh
fi

step_start "backup sample-restore verification (both backends)"
# A backup never restored is a hypothesis (docs/BACKUP_RESTORE.md).
# Fabricate one backup per backend under .scratch, verify each with
# the operator script (SQLite: integrity_check + scratch swap;
# file backend: streamed record validation), then confirm the
# verifier rejects damaged artifacts: a zero-byte file, a truncated
# archive, and a good backup missing an expected namespace. This is
# the only scheduled restore proof; the Zig suite's round-trip tests
# prove the daemon's own code, not this operator-facing script.
rm -rf -- .scratch/ci-backup-verify
mkdir -p -- .scratch/ci-backup-verify
python3 - "${PWD}/.scratch/ci-backup-verify" <<'PY'
import json
import os
import sqlite3
import sys

out = sys.argv[1]
os.makedirs(out, exist_ok=True)

# SQLite backup: real namespace_store schema (value declared `record`,
# mirroring SqliteStore.open) with rows in two namespaces.
con = sqlite3.connect(os.path.join(out, "sqlite-backup"))
con.execute(
    "CREATE TABLE namespace_store (namespace TEXT NOT NULL, key TEXT NOT NULL,"
    " value record NOT NULL, PRIMARY KEY (namespace, key))")
con.execute(
    "INSERT INTO namespace_store VALUES ('moonraker', 'instance_id', ?)",
    (b"\x71\x01\x00value-not-decoded-by-verifier",))
con.execute(
    "INSERT INTO namespace_store VALUES ('authorized_users', 'alice', ?)",
    (b"\x71\x01\x00value-not-decoded-by-verifier",))
con.commit()
con.close()

# File-backend archive: magic + "<ns_len> <byte_len>\n<ns><json>"
# records (mirroring FileStore.backupDatabase), published 0600.
archive = os.path.join(out, "file-backup")
with open(archive, "wb") as fh:
    fh.write(b"phobos-db-backup-v1\n")
    for ns, obj in (("moonraker", {"k1": 1}),
                    ("history", {"abc": {"filename": "x.gcode"}})):
        payload = json.dumps(obj).encode()
        fh.write(f"{len(ns)} {len(payload)}\n".encode())
        fh.write(ns.encode())
        fh.write(payload)
os.chmod(archive, 0o600)

open(os.path.join(out, "empty-backup"), "wb").close()
with open(os.path.join(out, "truncated-backup"), "wb") as fh:
    fh.write(b"phobos-db-backup-v1\n5 100\nmoona")
# Magic-only file archive: valid header, zero records. The verifier
# must refuse it (an empty backup is not a usable restore point).
with open(os.path.join(out, "empty-archive"), "wb") as fh:
    fh.write(b"phobos-db-backup-v1\n")
# File-backend archive with a backslash in a namespace name: the daemon's
# FileStore.fileName refuses it as a store-dir escape, so the verifier must.
with open(os.path.join(out, "backslash-backup"), "wb") as fh:
    fh.write(b"phobos-db-backup-v1\n")
    _ns = "a\\b"
    _payload = json.dumps({"k": 1}).encode()
    fh.write(f"{len(_ns)} {len(_payload)}\n".encode())
    fh.write(_ns.encode())
    fh.write(_payload)
# JSON the daemon's parser refuses but Python accepts by default.
for _name, _payload in (("nan-backup", b'{"k": NaN}'),
                        ("duplicate-key-backup", b'{"k": 1, "k": 2}')):
    with open(os.path.join(out, _name), "wb") as fh:
        fh.write(b"phobos-db-backup-v1\n9 %d\nmoonraker%s" % (len(_payload), _payload))
# SQLite backup whose job_history lacks columns the live read path
# names: the daemon refuses this restore, so the verifier must too.
con = sqlite3.connect(os.path.join(out, "bad-history-backup"))
con.execute(
    "CREATE TABLE namespace_store (namespace TEXT NOT NULL, key TEXT NOT NULL,"
    " value record NOT NULL, PRIMARY KEY (namespace, key))")
con.execute("INSERT INTO namespace_store VALUES ('moonraker', 'instance_id', ?)",
            (b"\x71\x01\x00value-not-decoded-by-verifier",))
con.execute("CREATE TABLE job_history (job_id INTEGER PRIMARY KEY, filename TEXT)")
con.commit()
con.close()
# SQLite backup carrying every read-path column but missing the live
# tables' NOT NULL instance_id: tableCanCopyByName refuses this too,
# so the verifier must refuse it (its by-name sample copy names the
# column and fails).
con = sqlite3.connect(os.path.join(out, "no-instance-backup"))
con.execute(
    "CREATE TABLE namespace_store (namespace TEXT NOT NULL, key TEXT NOT NULL,"
    " value record NOT NULL, PRIMARY KEY (namespace, key))")
con.execute("INSERT INTO namespace_store VALUES ('moonraker', 'instance_id', ?)",
            (b"\x71\x01\x00value-not-decoded-by-verifier",))
con.execute(
    "CREATE TABLE job_history (job_id INTEGER PRIMARY KEY, user TEXT NOT NULL,"
    " filename TEXT, status TEXT NOT NULL, start_time REAL NOT NULL,"
    " end_time REAL, print_duration REAL NOT NULL, total_duration REAL NOT NULL,"
    " filament_used REAL NOT NULL, metadata pyjson, auxiliary_data pyjson NOT NULL)")
con.execute(
    "INSERT INTO job_history VALUES (1, 'me', 'a.gcode', 'completed', 100.0,"
    " 200.0, 90.0, 100.0, 42.5, '{\"layers\":3}', '[]')")
con.commit()
con.close()
# Well-formed SQLite backup with full history tables: the verifier's
# sample by-name copy must accept it (positive control for the guards).
con = sqlite3.connect(os.path.join(out, "sqlite-history-backup"))
con.execute(
    "CREATE TABLE namespace_store (namespace TEXT NOT NULL, key TEXT NOT NULL,"
    " value record NOT NULL, PRIMARY KEY (namespace, key))")
con.execute("INSERT INTO namespace_store VALUES ('moonraker', 'instance_id', ?)",
            (b"\x71\x01\x00value-not-decoded-by-verifier",))
con.execute(
    "CREATE TABLE job_history (job_id INTEGER PRIMARY KEY ASC, user TEXT NOT NULL,"
    " filename TEXT, status TEXT NOT NULL, start_time REAL NOT NULL, end_time REAL,"
    " print_duration REAL NOT NULL, total_duration REAL NOT NULL,"
    " filament_used REAL NOT NULL, metadata pyjson, auxiliary_data pyjson NOT NULL,"
    " instance_id TEXT NOT NULL)")
con.execute(
    "INSERT INTO job_history VALUES (1, 'me', 'a.gcode', 'completed', 100.0,"
    " 200.0, 90.0, 100.0, 42.5, '{\"layers\":3}', '[]', 'default')")
con.execute(
    "CREATE TABLE job_totals (provider TEXT NOT NULL, field TEXT NOT NULL, maximum REAL,"
    " total REAL, instance_id TEXT NOT NULL, PRIMARY KEY (provider, field, instance_id))")
con.execute(
    "INSERT INTO job_totals VALUES ('history', 'total_jobs', NULL, 1.0, 'default')")
con.commit()
con.close()
# Well-formed SQLite backup whose only defect is a foreign-key orphan
# (written with foreign_keys=OFF): integrity_check passes, so only the
# verifier's foreign_key_check mirror of the daemon's restore guard
# rejects it. Negative control for that guard.
con = sqlite3.connect(os.path.join(out, "fk-orphan-backup"))
con.execute("PRAGMA foreign_keys=OFF")
con.execute(
    "CREATE TABLE namespace_store (namespace TEXT NOT NULL, key TEXT NOT NULL,"
    " value record NOT NULL, PRIMARY KEY (namespace, key))")
con.execute("INSERT INTO namespace_store VALUES ('moonraker', 'instance_id', ?)",
            (b"\x71\x01\x00value-not-decoded-by-verifier",))
con.execute("CREATE TABLE parent (id INTEGER PRIMARY KEY)")
con.execute("CREATE TABLE child (id INTEGER PRIMARY KEY, pid INTEGER NOT NULL REFERENCES parent(id))")
con.execute("INSERT INTO child VALUES (1, 999)")
con.commit()
con.close()
# SQLite backup whose job_history.instance_id is GENERATED: present by
# name, but the daemons by-name INSERT names it and SQLite rejects
# writes to generated columns, so the restore is refused and the
# verifier must refuse it too. Negative control for that guard.
con = sqlite3.connect(os.path.join(out, "generated-instance-backup"))
con.execute(
    "CREATE TABLE namespace_store (namespace TEXT NOT NULL, key TEXT NOT NULL,"
    " value record NOT NULL, PRIMARY KEY (namespace, key))")
con.execute("INSERT INTO namespace_store VALUES ('moonraker', 'instance_id', ?)",
            (b"\x71\x01\x00value-not-decoded-by-verifier",))
con.execute(
    "CREATE TABLE job_history (job_id INTEGER PRIMARY KEY ASC, user TEXT NOT NULL,"
    " filename TEXT, status TEXT NOT NULL, start_time REAL NOT NULL, end_time REAL,"
    " print_duration REAL NOT NULL, total_duration REAL NOT NULL,"
    " filament_used REAL NOT NULL, metadata pyjson, auxiliary_data pyjson NOT NULL,"
    " instance_id TEXT GENERATED ALWAYS AS ('default') VIRTUAL)")
con.execute(
    "INSERT INTO job_history (job_id, user, filename, status, start_time, end_time,"
    " print_duration, total_duration, filament_used, metadata, auxiliary_data)"
    " VALUES (1, 'me', 'a.gcode', 'completed', 100.0, 200.0, 90.0, 100.0, 42.5,"
    " '{\"layers\":3}', '[]')")
con.commit()
con.close()
print("fabricated backup fixtures OK")
PY
scripts/verify-backup-restore.sh "$PWD/.scratch/ci-backup-verify/sqlite-backup" moonraker authorized_users
scripts/verify-backup-restore.sh "$PWD/.scratch/ci-backup-verify/file-backup" moonraker history
scripts/verify-backup-restore.sh "$PWD/.scratch/ci-backup-verify/sqlite-history-backup" moonraker
if scripts/verify-backup-restore.sh "$PWD/.scratch/ci-backup-verify/empty-backup" >/dev/null 2>&1; then
    echo "check.sh: verify-backup-restore accepted a zero-byte backup" >&2
    exit 1
fi
if scripts/verify-backup-restore.sh "$PWD/.scratch/ci-backup-verify/truncated-backup" >/dev/null 2>&1; then
    echo "check.sh: verify-backup-restore accepted a truncated backup" >&2
    exit 1
fi
if scripts/verify-backup-restore.sh "$PWD/.scratch/ci-backup-verify/sqlite-backup" nosuchns >/dev/null 2>&1; then
    echo "check.sh: verify-backup-restore accepted a missing expected namespace" >&2
    exit 1
fi
if scripts/verify-backup-restore.sh "$PWD/.scratch/ci-backup-verify/empty-archive" >/dev/null 2>&1; then
    echo "check.sh: verify-backup-restore accepted a magic-only (zero-record) archive" >&2
    exit 1
fi
if scripts/verify-backup-restore.sh "$PWD/.scratch/ci-backup-verify/bad-history-backup" >/dev/null 2>&1; then
    echo "check.sh: verify-backup-restore accepted a backup missing live job_history columns" >&2
    exit 1
fi
if scripts/verify-backup-restore.sh "$PWD/.scratch/ci-backup-verify/no-instance-backup" >/dev/null 2>&1; then
    echo "check.sh: verify-backup-restore accepted a backup missing the live job_history instance_id column" >&2
    exit 1
fi
if scripts/verify-backup-restore.sh "$PWD/.scratch/ci-backup-verify/fk-orphan-backup" >/dev/null 2>&1; then
    echo "check.sh: verify-backup-restore accepted a backup with foreign-key orphans" >&2
    exit 1
fi
if scripts/verify-backup-restore.sh "$PWD/.scratch/ci-backup-verify/backslash-backup" >/dev/null 2>&1; then
    echo "check.sh: verify-backup-restore accepted a file-backend archive with a backslash namespace" >&2
    exit 1
fi
if scripts/verify-backup-restore.sh "$PWD/.scratch/ci-backup-verify/generated-instance-backup" >/dev/null 2>&1; then
    echo "check.sh: verify-backup-restore accepted a backup with a generated instance_id column" >&2
    exit 1
fi
for refused in nan-backup duplicate-key-backup; do
    if scripts/verify-backup-restore.sh "$PWD/.scratch/ci-backup-verify/$refused" >/dev/null 2>&1; then
        echo "check.sh: verify-backup-restore accepted $refused, which the daemon refuses" >&2
        exit 1
    fi
done
# Empty-store opt-in: the daemon still restores an empty backup (undoing
# an accidental restore via the pre-restore snapshot), so the verifier
# must verify one with PHOBOS_VERIFY_ALLOW_EMPTY=1 (warning, exit 0)
# while still refusing it by default (asserted above via empty-archive).
PHOBOS_VERIFY_ALLOW_EMPTY=1 scripts/verify-backup-restore.sh "$PWD/.scratch/ci-backup-verify/empty-archive" >/dev/null \
    || { echo "check.sh: verify-backup-restore refused an empty archive under PHOBOS_VERIFY_ALLOW_EMPTY=1" >&2; exit 1; }

step_start "API coverage prelude"
export PYTHONPATH="$REPO_ROOT/tools"
# No -j cap: zig defaults to all cores; the old -j2 measured 12-23% slower
# cold on a 4-core runner with no recorded rationale (single-TU SQLite
# still bounds the gain). Drop the cap; memory stays bounded by --maxrss if set.
# The Debug dump build installs into an owned prefix, never zig-out: a
# plain `zig build` here overwrote whatever mode a developer had launched
# from zig-out with a Debug binary they then measured as shipped.
step_start "JSON lanes at shipped widths (baseline x86_64/aarch64, no-vector ARM, scalar tail)"
# Shipped-level exactness: the Debug builds below and scripts/test.sh
# compile the JSON SIMD lanes at the host width (32 on x86_64/aarch64
# hosts), while release assets ship at baseline (width 16) on
# x86_64/aarch64/cortex_a7 and with no vector (suggestVectorLength ==
# null, scalar tail only) on armv7-hardfp/armv7-soft/armv6/mipsel
# (scripts/build-release.sh profiles; verified by comptime probe:
# x86_64-baseline=16, aarch64-baseline=16, cortex_a7=16, all other
# shipped profiles=null). A width-16-only or scalar-tail-only lane
# fault would pass the host-width suite and fault the shipped
# binary, so re-run the lane tests compiled for each shipped level.
# x86_64-baseline binaries run anywhere; each no-vector profile
# below is compiled at its shipped CPU (and run only on a matching
# host or under qemu), so on x86 hosts it is a compile check plus,
# where qemu is present, a run — never a silent skip. The lanes are integer-only
# (no float reassociation/FMA surface), so exact vs std.json is the
# contract on every level. Mirror of the CI step in
# .github/workflows/ci.yml (keep the two in step).
export XDG_CACHE_HOME="${XDG_CACHE_HOME:-$PWD/.scratch/zig-global-cache}"
mkdir -p -- "$XDG_CACHE_HOME"
lane_level() {
  local label=$1 target=$2 cpu=$3 run_bin=${4:-}
  for lane_test in src/json/value.zig src/json/parse.zig; do
    lane_log=$(mktemp .scratch/lane-log.XXXXXX)
    zig test --cache-dir .scratch/zig-cache --global-cache-dir .scratch/zig-cache -target "$target" -mcpu="$cpu" -O ReleaseFast --test-no-exec -femit-bin=.scratch/lane-testbin "$lane_test" > "$lane_log" 2>&1 || { cat "$lane_log"; rm -f -- "$lane_log"; fail "lane compile failed for $lane_test at $label ($target/-mcpu=$cpu)"; }
    if [[ -n $run_bin ]]; then
      if [[ $run_bin == identity ]]; then
        .scratch/lane-testbin >> "$lane_log" 2>&1 || { cat "$lane_log"; rm -f -- "$lane_log"; fail "lane tests failed for $lane_test at $label"; }
      else
        "$run_bin" .scratch/lane-testbin >> "$lane_log" 2>&1 || { cat "$lane_log"; rm -f -- "$lane_log"; fail "lane tests failed for $lane_test at $label under $run_bin"; }
      fi
      lane_ran=$(grep -Ec '^[0-9]+/[0-9]+ ' "$lane_log" || true)
      lane_skips=$(grep -c 'SKIP ' "$lane_log" || true)
      [[ $lane_ran =~ ^[0-9]+$ ]] || lane_ran=0
      [[ $lane_skips =~ ^[0-9]+$ ]] || lane_skips=0
      echo "check.sh: lane $lane_test ($label): $lane_ran test(s) reported, $lane_skips skip(s) (log: $lane_log)"
      if (( lane_skips > 0 )); then
        grep 'SKIP ' "$lane_log" || true
        fail "lane tests skipped at $label ($lane_test): $lane_skips skip(s); a skipped lane test is not a pass"
      fi
      # A lane binary that collected zero tests exits 0 printing
      # "All 0 tests passed." (verified locally), so an exit code
      # alone cannot prove the lanes ran. Count per-test lines.
      (( lane_ran >= 1 )) || fail "lane $lane_test ran $lane_ran tests at $label; refusing a zero-test pass (tests may have been lost from the lane binary)"
    else
      echo "check.sh: lane $lane_test ($label): compiled at shipped level ($target); run requires matching hardware or qemu (not executed here)"
    fi
    rm -f -- "$lane_log"
  done
}
# Shipped width-16 levels: x86_64-baseline runs on this host when it
# is x86_64; aarch64-baseline has no qemu-user on most hosts, so it
# is compile-only here (CI aarch64 leg runs it natively) and run
# under qemu-aarch64 when present.
case "$(uname -m)" in
  x86_64|amd64) lane_level "x86_64 baseline width 16" x86_64-linux-musl baseline identity ;;
  *) echo "check.sh: lane x86_64 baseline width 16: not executed ($(uname -m) host); compile-only below" ;;
esac
if command -v qemu-aarch64 >/dev/null 2>&1; then
  lane_level "aarch64 baseline width 16" aarch64-linux-musl baseline qemu-aarch64
elif command -v qemu-aarch64-static >/dev/null 2>&1; then
  lane_level "aarch64 baseline width 16" aarch64-linux-musl baseline qemu-aarch64-static
else
  lane_level "aarch64 baseline width 16" aarch64-linux-musl baseline ""
fi
# Every remaining shipped profile: width-16 cortex_a7 (the primary
# target) and the four no-vector scalar-tail profiles, each compiled
# at its shipped CPU (scripts/build-release.sh profile table) and
# run under qemu where present. armv7-hardfp represents the null
# width, but a compile-only gap in another profile's lane codegen
# (soft_float / softfp / mipsel back ends) would pass here, so none
# is left uncompiled.
for lane_profile in \
  "cortex-a7 width 16|arm-linux-musleabihf|cortex_a7" \
  "no-vector scalar tail (armv7-hardfp)|arm-linux-musleabihf|generic+has_v7+aclass+vfp3d16" \
  "no-vector scalar tail (armv6-hardfp)|arm-linux-musleabihf|arm1176jzf_s" \
  "no-vector scalar tail (armv7-soft)|arm-linux-musleabi|generic+has_v7+aclass+soft_float" \
  "no-vector scalar tail (armv7-softfp)|arm-linux-musleabi|generic+has_v7+aclass+vfp3" \
  "no-vector scalar tail (mipsel)|mipsel-linux-musleabihf|mips32r5+fp64+nan2008"
do
  IFS='|' read -r lane_label lane_target lane_cpu <<< "$lane_profile"
  lane_run=""
  case "$lane_target" in
    arm-*)
      if command -v qemu-arm >/dev/null 2>&1; then lane_run=qemu-arm
      elif command -v qemu-arm-static >/dev/null 2>&1; then lane_run=qemu-arm-static
      fi ;;
    mipsel-*)
      if command -v qemu-mipsel >/dev/null 2>&1; then lane_run=qemu-mipsel
      elif command -v qemu-mipsel-static >/dev/null 2>&1; then lane_run=qemu-mipsel-static
      fi ;;
  esac
  lane_level "$lane_label" "$lane_target" "$lane_cpu" "$lane_run"
done
unset -f lane_level

step_start "every artifact compiles in Debug (float-abi probe included)"
# compile-all above already compiled every artifact (probes and test
# binary included) in Debug; the float-abi probe binary itself runs
# only on a matching native target, so no run here. This block only
# stages the fresh prefix the API-dump + install-set checks below read.
rm -rf -- .scratch/ci-coverage-build
mkdir -p -- .scratch/ci-coverage-build
zig build --seed=0 --cache-dir .scratch/zig-cache -Doptimize=Debug --prefix .scratch/ci-coverage-build
# Same fresh prefix doubles as the default-install-set check: a second
# identical Debug build into ci-install-check only re-copied/linked the
# same cached artifact (warm 0s here, ~21s cold per distinct prefix)
# while proving nothing the coverage prefix does not. The prefix was
# just rm -rf'd, so it is empty before this build.
step_start "default install set is exactly the declared deliverable"
installed=$(cd .scratch/ci-coverage-build && find . -type f | LC_ALL=C sort)
expected='./bin/phobos'
if [[ "$installed" != "$expected" ]]; then
    echo "default install set drifted: expected only $expected, got:" >&2
    echo "$installed" >&2
    exit 1
fi
step_start "API coverage (upstream + Forge-X) and generated table"
"$PWD/.scratch/ci-coverage-build/bin/phobos" -d "$PWD/.scratch/ci-api-data" --dump-api > .scratch/ci-api.json
uv run --locked python -m api_scanner coverage --baseline api/api_surface.json --phobos .scratch/ci-api.json
"$PWD/.scratch/ci-coverage-build/bin/phobos" --compat forge-x -d "$PWD/.scratch/ci-forge-x-data" --dump-api > .scratch/ci-forge-x.json
uv run --locked python -m api_scanner coverage --baseline api/forge_x_surface.json --phobos .scratch/ci-forge-x.json
uv run --locked python -m api_scanner table --phobos .scratch/ci-api.json --check

echo "check.sh: all CI checks passed"
