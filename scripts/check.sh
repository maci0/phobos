#!/usr/bin/env bash
# Mirrors CI's `checks` job (.github/workflows/ci.yml) in order. Run from repo root: scripts/check.sh
# Excludes full Zig test suite (scripts/test.sh) and release matrix (scripts/build-release.sh).
# Missing tools fail fast with install instructions; see usage() for step list.
set -euo pipefail
export LC_ALL=C
export TZ=UTC
# Keep Zig's global cache inside this checkout and not in ~/.cache/zig, for all
# zig commands below (see scripts/build-release.sh).
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export XDG_CACHE_HOME="${XDG_CACHE_HOME:-$REPO_ROOT/.scratch/zig-global-cache}"
mkdir -p -- "$XDG_CACHE_HOME"

usage() {
    cat <<'USAGE'
Usage: scripts/check.sh
Run the checks of the checks job in CI on this machine, in the same order:
  - shellcheck, and the build mode of the scripts that measure
  - the hardening options in build.zig, zig fmt, the tests of build.zig,
    and a Debug build of every artifact
  - the hashes of the SQLite sources and their entry in the SBOM
  - the Python tests, Ruff, Black and ty
  - the smoke test of the performance harness
  - a sample restore of a backup for both database backends
  - the JSON tests at the vector widths of the release builds
  - the API coverage for both profiles, and the generated table
The script takes no arguments. When a tool is missing, it says how to
install it. It does not run the whole Zig test suite (scripts/test.sh)
or the release builds (scripts/build-release.sh).
USAGE
}
if (($#)); then
    case "$1" in
        -h|--help) usage; exit 0 ;;
        *) echo "check.sh: unknown argument: $1 (try --help)" >&2; exit 1 ;;
    esac
fi

cd "$REPO_ROOT"

fail() {
    echo "check.sh: $*" >&2
    exit 1
}

# Record per-step duration via bash SECONDS; print all timings on exit (incl. failure).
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
# With this PATH, the scripts that are called below use the same compiler.
zig_bin_dir="$(dirname "$(command -v "${ZIG}")")"
export PATH="${zig_bin_dir}:$PATH"
command -v uv >/dev/null 2>&1 || fail "uv not found. Fetch the pinned uv into this checkout: export PATH=\"\$(scripts/setup-ci-uv.sh):\$PATH\" (or install uv from https://docs.astral.sh/uv/getting-started/installation/ and run: uv sync --locked)"
command -v shellcheck >/dev/null 2>&1 || fail "shellcheck not found. Install it (e.g. apt install shellcheck=0.9.0-1); CI installs it too."
command -v rg >/dev/null 2>&1 || fail "rg (ripgrep) not found. Install it (e.g. apt install ripgrep=14.1.0-1); CI installs it too."
command -v jq >/dev/null 2>&1 || fail "jq not found. Install it (e.g. apt install jq=1.7.1-3ubuntu0.24.04.4); the perf-harness smoke step needs it."
# Match apt pins in .github/workflows/ci.yml so local checks match CI.
rg_version="$(rg --version | head -n 1)"
[[ "$rg_version" == "ripgrep 14.1.0"* ]] || fail "rg version is '$rg_version', expected ripgrep 14.1.0 (pinned in .github/workflows/ci.yml)."
shellcheck_version="$(shellcheck --version | awk '/^version:/ {print $2; exit}')"
[[ "$shellcheck_version" == "0.9.0" ]] || fail "shellcheck version is '$shellcheck_version', expected 0.9.0 (pinned in .github/workflows/ci.yml)."
jq_version="$(jq --version)"
[[ "$jq_version" == "jq-1.7"* ]] || fail "jq version is '$jq_version', expected jq-1.7 (pinned in .github/workflows/ci.yml)."
# Linux has sha256sum. BSD and macOS have shasum -a 256 instead.
if command -v sha256sum >/dev/null 2>&1; then
    sha256_check() { sha256sum --check "$@"; }
elif command -v shasum >/dev/null 2>&1; then
    sha256_check() { shasum -a 256 --check "$@"; }
else
    fail "sha256sum (or shasum) not found. Install coreutils (Linux) or use BSD shasum; the SQLite hash step needs it."
fi
# Sample-backup check calls `python3` directly; verify early.
command -v python3 >/dev/null 2>&1 || fail "python3 not found. Install Python 3.12 (see DEVELOPMENT.md section 1; CI provides it via uv); the step that makes the sample backups needs it."

zig_version="$("${ZIG}" version)"
[[ "$zig_version" == 0.17.1 ]] || fail "zig version is $zig_version, expected 0.17.1 (pinned in build.zig.zon minimum_zig_version). Set ZIG to the pinned toolchain (scripts/setup-ci-zig.sh fetches it into .scratch/toolchains/)."

# Match .github/actions/setup/action.yml uv pin; auto-fetch locally into checkout on mismatch.
uv_version="$(uv --version)"
if [[ "$uv_version" != "uv 0.14.0 "* ]]; then
    echo "check.sh: uv version is $uv_version, expected 0.14.0 (pinned in .github/actions/setup/action.yml); fetching pinned uv into .scratch/toolchains/ ..."
    pinned_uv_dir="$(scripts/setup-ci-uv.sh)"
    export PATH="${pinned_uv_dir}:$PATH"
    hash -r 2>/dev/null || true
    uv_version="$(uv --version)"
    [[ "$uv_version" == "uv 0.14.0 "* ]] || fail "uv version is $uv_version, expected 0.14.0 after fetching pinned uv (pinned in .github/actions/setup/action.yml). Put the fetched uv first on PATH: export PATH=\"\$(scripts/setup-ci-uv.sh):\$PATH\", then rerun."
fi

step_start "uv sync --locked"
uv sync --locked

# Fetch pinned Vegeta into .scratch if absent (CI installs via sudo scripts/install-vegeta.sh) so loadtest.sh is not skipped.
if ! command -v vegeta >/dev/null 2>&1; then
    step_start "vegeta (pinned, local install)"
    VEGETA_INSTALL_DIR="$REPO_ROOT/.scratch/toolchains/vegeta" scripts/install-vegeta.sh
    export PATH="$REPO_ROOT/.scratch/toolchains/vegeta:$PATH"
fi
# Fail if still absent so test_metrics.py cannot silently skip loadtest.sh.
command -v vegeta >/dev/null 2>&1 || fail "vegeta not found after the attempt to install it; the test of loadtest.sh would be skipped. Install pinned Vegeta (scripts/install-vegeta.sh) and rerun."
vegeta_version="$(vegeta --version 2>&1)"
[[ "$vegeta_version" == *"Version: v12.13.0"* ]] || fail "vegeta version is $vegeta_version, expected v12.13.0 (pinned in scripts/install-vegeta.sh)."

step_start "shellcheck"
# Discover all shell scripts via rg (excluding vendor/ and outputs) so none are missed; -x follows sourced files.
mapfile -t SHELL_SCRIPTS < <(rg --files --hidden -g '!.git/**' -g '!.scratch/**' -g '!.venv/**' -g '!.testenv/**' -g '!.zig-cache/**' -g '!zig-out/**' -g '!vendor/**' -g '!__pycache__/**' | rg '\.sh$' | LC_ALL=C sort)
# An empty list is an error, because then nothing would be checked.
(( ${#SHELL_SCRIPTS[@]} > 0 )) || fail "shellcheck: rg found no shell scripts, so nothing would be checked."
printf 'check.sh: shellcheck on %s scripts\n' "${#SHELL_SCRIPTS[@]}"
# Optional checks currently clean; names must match `shellcheck --list-optional` (0.9.0 silently ignores unknown names).
# Avoids --enable=all (SC2250/SC2312 produce hundreds of noisy style warnings).
shellcheck --enable=avoid-nullary-conditions,check-unassigned-uppercase,deprecate-which,quote-safe-variables,require-double-brackets -x "${SHELL_SCRIPTS[@]}"

step_start "timing scripts build the shipped mode"
# Require every perf/memory script (files referencing common.sh/vegeta/perf) to be categorized below
# and check every build line (case-insensitive for `${ZIG:-zig}`) for ReleaseFast (literal or via BUILD_MODE).
TIMING_SCRIPTS=(scripts/measure-memory.sh tools/perf_harness/bench_local.sh tools/perf_harness/profile.sh)
# These files measure or work with measurements, but build nothing.
TIMING_NON_BUILDING=(tools/perf_harness/common.sh tools/perf_harness/loadtest.sh tools/perf_harness/compare.sh scripts/install-vegeta.sh tools/perf_harness/tests/smoke.sh tools/perf_harness/tests/cleanup_failure.sh examples/backup-offdevice.sh tools/perf_harness/report.py tools/perf_harness/plot_perf.py tools/perf_harness/printer_bench.py tools/perf_harness/profile_vm.py tools/perf_harness/tests/test_metrics.py tools/perf_harness/tests/test_plot_perf.py tools/perf_harness/tests/test_printer_bench.py tools/release/tests/test_dependency_manifest.py tools/release/tests/test_shell_scripts.py)
mapfile -t DISCOVERED_TIMING < <(rg -l -i -g '*.sh' -g '*.py' -g '!.scratch/**' -g '!vendor/**' -g '!zig-out/**' -g '!scripts/check.sh' -- 'common\.sh|vegeta|perf (record|report)' . 2>/dev/null | sed 's|^\./||' | LC_ALL=C sort -u || true)
(( ${#DISCOVERED_TIMING[@]} > 0 )) || fail "timing-scripts: rg found no script that uses common.sh, vegeta or perf, so nothing would be checked."
for discovered in "${DISCOVERED_TIMING[@]}"; do
    case " ${TIMING_SCRIPTS[*]} ${TIMING_NON_BUILDING[*]} " in
        *" $discovered "*) ;;
        *) fail "timing-scripts: '$discovered' is in neither list of scripts/check.sh. Add it to TIMING_SCRIPTS if it builds (with -Doptimize=ReleaseFast) or to TIMING_NON_BUILDING if it builds nothing." ;;
    esac
done
for script in "${TIMING_NON_BUILDING[@]}"; do
    # Must contain no non-comment build lines.
    if rg -ni -- '(zig|ZIG)[^#\n]*build' "$script" | grep -v '^[0-9]*:[[:space:]]*#' | grep -v 'build\.zig\.zon'; then
        fail "$script is in TIMING_NON_BUILDING but has a line that builds. Use -Doptimize=ReleaseFast there and move the script to TIMING_SCRIPTS."
    fi
done
for script in "${TIMING_SCRIPTS[@]}"; do
    rg -q -- '-Doptimize=ReleaseFast|-Doptimize=\$\{BUILD_MODE|BUILD_MODE=ReleaseFast' "$script" || { echo "$script does not build ReleaseFast" >&2; exit 1; }
done
# Every build line must also pin --seed=0 and .scratch cache (global cache checked below); fail if 0 build lines match.
# shellcheck disable=SC2016 # BUILD_MODE branch matches literal script text; must not expand here
for script in "${TIMING_SCRIPTS[@]}"; do
    build_lines=$(rg -ni -- '(zig|ZIG).*build' "$script" | grep -v '^[0-9]*:#' || true)
    [[ -n $build_lines ]] || fail "$script: found no line that builds (pattern (zig|ZIG).*build), so its mode is unknown"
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
            *) echo "$script: timing script has a zig build without --cache-dir .scratch/zig-cache (cache inside the checkout): $line" >&2; exit 1 ;;
        esac
    done <<< "$build_lines"
done

step_start "C hardening flags pinned in build.zig"
# Ensure all C flag lists in build.zig (own code, probes, SQLite) keep _FORTIFY_SOURCE=2.
fortify_count=$(rg -o -- '-D_FORTIFY_SOURCE=2' build.zig | wc -l | tr -d ' ')
[[ "$fortify_count" =~ ^[0-9]+$ ]] || fortify_count=0
(( fortify_count >= 7 )) || fail "build.zig: expected >=7 -D_FORTIFY_SOURCE=2 pins (first-party x2, probes x4, SQLite x1), found $fortify_count"
# Ensure all three executables explicitly pin full RELRO (link_z_relro=true, link_z_lazy=false).
relro_count=$(rg -o -- 'link_z_relro = true' build.zig | wc -l | tr -d ' ')
[[ "$relro_count" =~ ^[0-9]+$ ]] || relro_count=0
(( relro_count >= 3 )) || fail "build.zig: expected >=3 link_z_relro=true pins (phobos + float probe + local-time probe), found $relro_count"
lazy_count=$(rg -o -- 'link_z_lazy = false' build.zig | wc -l | tr -d ' ')
[[ "$lazy_count" =~ ^[0-9]+$ ]] || lazy_count=0
(( lazy_count >= 3 )) || fail "build.zig: expected >=3 link_z_lazy=false pins (phobos + float probe + local-time probe), found $lazy_count"
# Require perf scripts to pin locale, TZ, and global cache (via common.sh or directly).
for script in "${TIMING_SCRIPTS[@]}"; do
    if rg -q -- 'common\.sh' "$script"; then
        rg -q -- 'export LC_ALL=C' tools/perf_harness/common.sh || fail "tools/perf_harness/common.sh does not pin LC_ALL=C (timing builds inherit host locale)"
        rg -q -- 'export TZ=UTC' tools/perf_harness/common.sh || fail "tools/perf_harness/common.sh does not pin TZ=UTC (timing builds inherit host timezone)"
        rg -q -- 'XDG_CACHE_HOME=.*\.scratch/zig-global-cache' tools/perf_harness/common.sh || fail "tools/perf_harness/common.sh does not pin a checkout-local XDG_CACHE_HOME (timing builds read and write the global cache in ~/.cache/zig)"
        # Without this check a script could measure a build of another Zig
        # version than 0.17.1.
        rg -q -- 'check_pinned_zig\(\)' tools/perf_harness/common.sh || fail "tools/perf_harness/common.sh does not define check_pinned_zig (timing builds accept any zig on PATH)"
        rg -q -- 'check_pinned_zig' "$script" || fail "$script does not call check_pinned_zig before building (it would accept any zig on PATH)"
    else
        rg -q -- 'export LC_ALL=C' "$script" || fail "$script does not pin LC_ALL=C and does not source common.sh"
        rg -q -- 'export TZ=UTC' "$script" || fail "$script does not pin TZ=UTC and does not source common.sh"
        rg -q -- 'XDG_CACHE_HOME=.*\.scratch/zig-global-cache' "$script" || fail "$script does not pin a checkout-local XDG_CACHE_HOME and does not source common.sh"
        rg -q -- '0\.17\.1' "$script" || fail "$script does not pin Zig 0.17.1 (timing builds accept any zig on PATH)"
    fi
done

step_start "zig fmt --check"
# Discover all .zig files outside vendor/ via rg.
mapfile -t ZIG_FILES < <(rg --files --hidden -g '!.git/**' -g '!.scratch/**' -g '!.venv/**' -g '!.testenv/**' -g '!.zig-cache/**' -g '!zig-out/**' -g '!vendor/**' -g '!__pycache__/**' | rg '\.zig$' | LC_ALL=C sort)
(( ${#ZIG_FILES[@]} > 0 )) || fail "zig fmt: rg found no .zig files, so nothing would be checked."
printf 'check.sh: zig fmt --check on %s files\n' "${#ZIG_FILES[@]}"
zig fmt --check build.zig.zon "${ZIG_FILES[@]}"

step_start "zig test build.zig (build-policy tests)"
# `zig test` in 0.17.1 does not accept --seed, only `zig build` does.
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
# Reject 0-test runs, truncated logs (verify 1..total each appear once), and any skips in build.zig tests.
(( policy_ran >= 1 )) || fail "zig test build.zig reported $policy_ran test(s); at least one must run (the build-policy tests may have been lost)"
[[ $policy_total =~ ^[0-9]+$ ]] || fail "the log of zig test build.zig has no numbered tests (total='${policy_total}')"
if [[ -n $policy_missing ]]; then
    fail "zig test build.zig did not report the test(s) $policy_missing (reported $policy_ran of $policy_total)"
fi
if (( policy_skips > 0 )); then
    grep 'SKIP ' "$policy_log" || true
    fail "zig test build.zig skipped $policy_skips test(s); none of them may be skipped"
fi

step_start "every artifact compiles in the unoptimized edit-loop mode"
# Compile every Debug artifact (phobos, probes, test binary) via build.zig `compile-all` without running or touching zig-out/.
rm -rf -- .scratch/debug-compile-all
mkdir -p -- .scratch/debug-compile-all
zig build compile-all --seed=0 --cache-dir .scratch/zig-cache -Doptimize=Debug --prefix .scratch/debug-compile-all
# Verify default install emits only phobos (probes/tests compile-only).
compile_all_installed=$(cd .scratch/debug-compile-all && find . -type f | LC_ALL=C sort)
[[ $compile_all_installed == './bin/phobos' ]] || fail "compile-all installed unexpected files: $compile_all_installed (expected exactly ./bin/phobos)"
# test-check must only compile, and install nothing.
rm -rf -- .scratch/debug-test-check
mkdir -p -- .scratch/debug-test-check
zig build test-check --seed=0 --cache-dir .scratch/zig-cache -Doptimize=Debug --prefix .scratch/debug-test-check
[[ -z "$(find .scratch/debug-test-check -type f -print 2>/dev/null | head -n 1)" ]] || fail "test-check installed files into .scratch/debug-test-check, but it must only compile"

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
# sbom_document needs the hashes of the release files. For this check the hash of
# a vendored file is enough.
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
# Fail if any test_*.py or src/*.zig sits outside collected pytest dirs / main.zig reachability.
uv run --locked python - <<'PY'
import os, pathlib, re, subprocess, sys
root = pathlib.Path(".")
py_dirs = ["tools/api_scanner/tests", "tools/client_api_scanner/tests",
           "tools/perf_harness/tests", "tools/release/tests", "tools/site/tests"]
# Tracked + unignored files only (excludes .scratch/, .testenv/, vendor/).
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
# -rs and --durations=0 surface skip reasons and test timings in logs.
uv run --locked python -m pytest tools/api_scanner/tests tools/client_api_scanner/tests tools/perf_harness/tests tools/release/tests tools/site/tests --basetemp=.scratch/ci-pytest -rs --durations=0 --junitxml=.scratch/ci-pytest-junit.xml
# Fail on any skipped pytest test or unreadable JUnit report (pytest exits 0 with skips).
uv run --locked python - <<'PY'
import sys
import xml.etree.ElementTree as ET
path = ".scratch/ci-pytest-junit.xml"
try:
    tree = ET.parse(path)
except Exception as exc:
    print(f"check.sh: error: cannot read the JUnit file {path}: {exc}", file=sys.stderr)
    sys.exit(1)
skipped = 0
names = []
suites = list(tree.getroot().iter("testsuite"))
# Require at least one testsuite with an explicit `skipped` attribute.
if not suites:
    print(f"check.sh: error: no testsuite in {path}, so the number of skipped tests is unknown", file=sys.stderr)
    sys.exit(1)
for suite in suites:
    raw = suite.get("skipped")
    if raw is None:
        print(f"check.sh: error: a testsuite in {path} has no number of skipped tests", file=sys.stderr)
        sys.exit(1)
    try:
        skipped += int(raw)
    except ValueError:
        print(f"check.sh: error: cannot read the number of skipped tests in {path}", file=sys.stderr)
        sys.exit(1)
for case in tree.getroot().iter("testcase"):
    skipped_el = case.find("skipped")
    if skipped_el is not None:
        names.append(f"{case.get('classname')}::{case.get('name')} ({skipped_el.get('message') or 'no reason'})")
if skipped or names:
    print(f"check.sh: error: {skipped} pytest test(s) skipped. A skipped test does not count as passed. Skipped: {names}. Install the missing tool (vegeta or the locked Python packages) and run this again.", file=sys.stderr)
    sys.exit(1)
print("check.sh: pytest junit OK: 0 skipped")
PY

PYTHON_LINT_FILES=(
    tools/perf_harness/e2e_bench.py
    tools/perf_harness/gen_linker_script.py
    tools/perf_harness/plot_perf.py
    tools/perf_harness/plot_scaling.py
    tools/perf_harness/printer_bench.py
    tools/perf_harness/profile_vm.py
    tools/perf_harness/report.py
    tools/perf_harness/klippy_stub.py
    tools/perf_harness/tests
    tools/release
    tools/site
    scripts/python-memory.py
    # The rest of api_scanner is not clean for all of Ruff and Black yet. It is
    # in PYTHON_TY_FILES.
    tools/api_scanner/__init__.py
    tools/api_scanner/tests/__init__.py
    tools/api_scanner/tests/conftest.py
)
# ty also checks scanners/conformance (still pending full Ruff/Black cleanup).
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
# A warning, such as a missing type argument, must also fail here.
uv run --locked ty check --error-on-warning "${PYTHON_TY_FILES[@]}"

step_start "Ruff (proven-clean categories on the ty-only tree)"
# Repo-wide clean Ruff categories (intentional ignores: PLC0415 local imports in conformance/replay.py,
# S101 test asserts, S603/S607 fixed-arg subprocess, S108 stub paths, S110 readiness polls, S311 fuzz RNG).
# E501 excluded globally (112 legacy long lines, incl. table.py) but enforced on PYTHON_LINT_FILES via pyproject.toml.
uv run --locked ruff check --select A,PIE,PLC,W,RET,LOG,G,FA,PGH,PLE,PLW,PYI,TC,TRY004,TRY201,TRY300,TRY301,TRY400,TRY401,B,B039,RUF012,ARG,DTZ,ERA,FIX,FLY,Q,TID,AIR,FURB,NPY,RSE,T10,YTT,EXE,UP,PERF,SIM,C4,I,E702,E1,E7,C41,ISC,ICN,N,PT,S,RUF --ignore PLC0415,S101,S603,S607,S108,S110,S311 "${PYTHON_TY_FILES[@]}"

step_start "every Python file is linted, typed or named uncovered"
# Ensure every non-vendor .py file is listed in PYTHON_LINT_FILES or PYTHON_UNCOVERED and no entry is stale.
PYTHON_UNCOVERED=(
    # Exempt from full Ruff/Black (559 legacy findings, 114 E501); still checked by ty (PYTHON_TY_FILES) and F/E9 below.
    conformance/capture.py
    conformance/replay.py
    tools/api_scanner
    tools/client_api_scanner
    tools/coverage_heatmap.py
    tools/heatmap_png.py
)
mapfile -t PYTHON_FILES < <(rg --files --hidden -g '!.git/**' -g '!.scratch/**' -g '!.venv/**' -g '!.testenv/**' -g '!.zig-cache/**' -g '!zig-out/**' -g '!vendor/**' -g '!__pycache__/**' | rg '\.py$' | LC_ALL=C sort)
(( ${#PYTHON_FILES[@]} > 0 )) || fail "python inventory: rg found no .py files, so nothing would be checked."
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
            errors.append(f"{label} entry matches no .py file: {entry}")
orphans = [f for f in py_files
           if not (covered(f, lint_entries) or covered(f, ty_entries)
                   or covered(f, uncovered_entries))]
if orphans:
    errors.append(
        ".py file(s) in no list (add them to PYTHON_LINT_FILES, "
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
# Run Ruff F (unused imports/vars) and E9 (syntax/runtime) across all Python files including PYTHON_UNCOVERED.
uv run --locked ruff check --select F,E9 tools conformance scripts/python-memory.py

step_start "perf-harness smoke"
# Use timeout/gtimeout if available; unbounded otherwise.
TIMEOUT_CMD=$(command -v timeout || command -v gtimeout || true)
if [[ -n $TIMEOUT_CMD ]]; then
    "$TIMEOUT_CMD" 90 bash tools/perf_harness/tests/smoke.sh
else
    bash tools/perf_harness/tests/smoke.sh
fi

step_start "backup sample-restore verification (both backends)"
# Test scripts/verify-backup-restore.sh (docs/BACKUP_RESTORE.md) against valid, corrupt, and missing-namespace
# backups for both backends (Zig tests cover daemon restore itself).
rm -rf -- .scratch/ci-backup-verify
mkdir -p -- .scratch/ci-backup-verify
python3 - "${PWD}/.scratch/ci-backup-verify" <<'PY'
import json
import os
import sqlite3
import sys

out = sys.argv[1]
os.makedirs(out, exist_ok=True)

# Valid SQLite backup with `namespace_store` (`record` type matching SqliteStore.open) and 2 namespaces.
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

# Valid mode-0600 file-backend archive (`FileStore.backupDatabase` header + `<ns_len> <byte_len>\n<ns><json>`).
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
# Valid header with 0 records (must be rejected by default).
with open(os.path.join(out, "empty-archive"), "wb") as fh:
    fh.write(b"phobos-db-backup-v1\n")
# Namespace containing '\' (rejected by FileStore.fileName).
with open(os.path.join(out, "backslash-backup"), "wb") as fh:
    fh.write(b"phobos-db-backup-v1\n")
    _ns = "a\\b"
    _payload = json.dumps({"k": 1}).encode()
    fh.write(f"{len(_ns)} {len(_payload)}\n".encode())
    fh.write(_ns.encode())
    fh.write(_payload)
# JSON that phobos refuses and Python accepts by default.
for _name, _payload in (("nan-backup", b'{"k": NaN}'),
                        ("duplicate-key-backup", b'{"k": 1, "k": 2}')):
    with open(os.path.join(out, _name), "wb") as fh:
        fh.write(b"phobos-db-backup-v1\n9 %d\nmoonraker%s" % (len(_payload), _payload))
# A record of exactly FileStore.max_file (64 MiB). That is the first size that
# phobos refuses.
with open(os.path.join(out, "record-at-limit-backup"), "wb") as fh:
    _payload = b'{"k":"' + b"a" * (64 * 1024 * 1024 - 8) + b'"}'
    fh.write(b"phobos-db-backup-v1\n9 %d\nmoonraker%s" % (len(_payload), _payload))
# A SQLite backup whose job_history lacks columns that phobos reads. phobos
# refuses to restore it.
con = sqlite3.connect(os.path.join(out, "bad-history-backup"))
con.execute(
    "CREATE TABLE namespace_store (namespace TEXT NOT NULL, key TEXT NOT NULL,"
    " value record NOT NULL, PRIMARY KEY (namespace, key))")
con.execute("INSERT INTO namespace_store VALUES ('moonraker', 'instance_id', ?)",
            (b"\x71\x01\x00value-not-decoded-by-verifier",))
con.execute("CREATE TABLE job_history (job_id INTEGER PRIMARY KEY, filename TEXT)")
con.commit()
con.close()
# SQLite backup missing NOT NULL `instance_id` (must fail copyTableByName check).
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
# History row with NULL status (rejected by SqliteStore.legacy_tables).
con = sqlite3.connect(os.path.join(out, "null-status-backup"))
con.execute(
    "CREATE TABLE namespace_store (namespace TEXT NOT NULL, key TEXT NOT NULL,"
    " value record NOT NULL, PRIMARY KEY (namespace, key))")
con.execute("INSERT INTO namespace_store VALUES ('moonraker', 'instance_id', ?)",
            (b"\x71\x01\x00value-not-decoded-by-verifier",))
con.execute(
    "CREATE TABLE job_history (job_id INTEGER PRIMARY KEY, user, filename, status,"
    " start_time, end_time, print_duration, total_duration, filament_used, metadata,"
    " auxiliary_data, instance_id)")
con.execute(
    "INSERT INTO job_history VALUES (1, 'me', 'a.gcode', NULL, 100.0,"
    " 200.0, 90.0, 100.0, 42.5, '{}', '[]', 'default')")
con.commit()
con.close()
# A good SQLite backup with complete history tables. The script must accept it.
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
# Broken FK (written with foreign_keys=OFF); caught only by foreign_key_check, not integrity_check.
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
# GENERATED `job_history.instance_id` (rejected because daemon INSERT names the column).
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
print("sample backups written")
PY
scripts/verify-backup-restore.sh "$PWD/.scratch/ci-backup-verify/sqlite-backup" moonraker authorized_users
scripts/verify-backup-restore.sh "$PWD/.scratch/ci-backup-verify/file-backup" moonraker history
scripts/verify-backup-restore.sh "$PWD/.scratch/ci-backup-verify/sqlite-history-backup" moonraker
# Assert every negative fixture exists and is rejected.
while IFS='|' read -r refused reason; do
    [[ -f .scratch/ci-backup-verify/$refused ]] || fail "the sample backup $refused was not written"
    if scripts/verify-backup-restore.sh "$PWD/.scratch/ci-backup-verify/$refused" >/dev/null 2>&1 </dev/null; then
        fail "verify-backup-restore accepted $reason"
    fi
done <<'REFUSED'
empty-backup|a zero-byte backup
truncated-backup|a truncated backup
empty-archive|an archive without records
bad-history-backup|a backup whose job_history lacks columns that phobos reads
no-instance-backup|a backup whose job_history has no instance_id column
fk-orphan-backup|a backup with a foreign key that points to a missing row
backslash-backup|an archive with a backslash in the name of a namespace
generated-instance-backup|a backup with a generated instance_id column
nan-backup|a NaN value, which phobos refuses
duplicate-key-backup|a duplicate key, which phobos refuses
record-at-limit-backup|a record at the size limit of phobos
null-status-backup|a history row that phobos could not insert
REFUSED
if scripts/verify-backup-restore.sh "$PWD/.scratch/ci-backup-verify/sqlite-backup" nosuchns >/dev/null 2>&1; then
    fail "verify-backup-restore accepted a backup without an expected namespace"
fi
# PHOBOS_VERIFY_ALLOW_EMPTY=1 accepts empty pre-restore snapshots with a warning (exit 0).
PHOBOS_VERIFY_ALLOW_EMPTY=1 scripts/verify-backup-restore.sh "$PWD/.scratch/ci-backup-verify/empty-archive" >/dev/null \
    || fail "verify-backup-restore refused an empty archive although PHOBOS_VERIFY_ALLOW_EMPTY=1 was set"

step_start "JSON lanes at shipped widths (baseline x86_64/aarch64, no-vector ARM, scalar tail)"
# Compile JSON SIMD tests for every release profile CPU (host uses width 32; release uses width 16 on
# x86_64/aarch64/cortex_a7 and scalar loop on all others where suggestVectorLength is null).
# Executes natively or under qemu when available; integer-only logic must match std.json at all widths.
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
      if grep -a 'SKIP ' "$lane_log"; then
        fail "lane tests skipped at $label ($lane_test); none of them may be skipped"
      fi
      # Guard against empty/truncated test binaries: require 1..total each reported once.
      lane_total=$(grep -aEom1 '^[0-9]+/[0-9]+ ' "$lane_log" | tr -d ' ' | cut -d/ -f2 || true)
      if [[ ! $lane_total =~ ^[1-9][0-9]*$ ]] ||
        ! cmp -s <(grep -aEo '^[0-9]+/[0-9]+ ' "$lane_log") <(seq -f "%.0f/$lane_total " "$lane_total"); then
        fail "lane $lane_test at $label did not report each of its ${lane_total:-0} numbered tests exactly once"
      fi
      echo "check.sh: lane $lane_test ($label): all $lane_total tests reported, none skipped"
    else
      echo "check.sh: lane $lane_test ($label): compiled for $target, but not run; that needs matching hardware or qemu"
    fi
    rm -f -- "$lane_log"
  done
}
# Runs natively on matching arch or via qemu-aarch64 (CI aarch64 job runs natively).
case "$(uname -m)" in
  x86_64|amd64) lane_level "x86_64 baseline width 16" x86_64-linux-musl baseline identity ;;
  *) lane_level "x86_64 baseline width 16" x86_64-linux-musl baseline "" ;;
esac
if command -v qemu-aarch64 >/dev/null 2>&1; then
  lane_level "aarch64 baseline width 16" aarch64-linux-musl baseline qemu-aarch64
elif command -v qemu-aarch64-static >/dev/null 2>&1; then
  lane_level "aarch64 baseline width 16" aarch64-linux-musl baseline qemu-aarch64-static
else
  lane_level "aarch64 baseline width 16" aarch64-linux-musl baseline ""
fi
# Remaining release CPUs: cortex_a7 (width 16) plus scalar profiles (soft_float, softfp, mipsel).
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
# Build isolated Debug phobos for API dump (avoids clobbering zig-out/; compile-all already built probes/tests).
rm -rf -- .scratch/ci-coverage-build
mkdir -p -- .scratch/ci-coverage-build
zig build --seed=0 --cache-dir .scratch/zig-cache -Doptimize=Debug --prefix .scratch/ci-coverage-build
# Empty prefix also verifies default install contents without a redundant rebuild.
step_start "default install set is exactly the declared deliverable"
installed=$(cd .scratch/ci-coverage-build && find . -type f | LC_ALL=C sort)
expected='./bin/phobos'
if [[ "$installed" != "$expected" ]]; then
    echo "a default build must install only $expected, but it installed:" >&2
    echo "$installed" >&2
    exit 1
fi
step_start "API coverage (upstream + Forge-X) and generated table"
export PYTHONPATH="$REPO_ROOT/tools"
"$PWD/.scratch/ci-coverage-build/bin/phobos" -d "$PWD/.scratch/ci-api-data" --dump-api > .scratch/ci-api.json
uv run --locked python -m api_scanner coverage --baseline api/api_surface.json --phobos .scratch/ci-api.json
"$PWD/.scratch/ci-coverage-build/bin/phobos" --compat forge-x -d "$PWD/.scratch/ci-forge-x-data" --dump-api > .scratch/ci-forge-x.json
uv run --locked python -m api_scanner coverage --baseline api/forge_x_surface.json --phobos .scratch/ci-forge-x.json
uv run --locked python -m api_scanner table --phobos .scratch/ci-api.json --check

echo "check.sh: all CI checks passed"
