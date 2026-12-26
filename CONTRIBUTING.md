# Contributing to phobos

Commands from fresh clone to green CI, in order. Coding rules: [`DEVELOPMENT.md`](DEVELOPMENT.md).

## 1. Toolchain

| Tool | Version | Pinned in |
| --- | --- | --- |
| Zig | 0.17.1 | `build.zig.zon` (`minimum_zig_version`); CI fetches via `scripts/setup-ci-zig.sh`. |
| Python | 3.12 | `.python-version`, `pyproject.toml` (`requires-python`) |
| uv | 0.14.0 | `.github/actions/setup/action.yml` (`version`). `scripts/check.sh` auto-fetches into `.scratch/toolchains/` via `scripts/setup-ci-uv.sh` on mismatch/absence. `uv.lock` pins Python deps. |

Optional/CI system packages (exact Ubuntu versions in `.github/workflows/ci.yml`; checked by `scripts/check.sh` and `scripts/test.sh`):

- `openssl` (3.0.13), `socat` (1.8.0.0): TLS peers for MQTT/WebSocket client tests (skipped locally if absent; required in CI).
- `ffmpeg` (6.1.1): timelapse encode/decode test (skipped locally if absent; required in CI).
- `shellcheck` (0.9.0), `ripgrep` (14.1.0), `jq` (1.7): required only for `scripts/check.sh`.
- `vegeta` (pinned): perf harness load test; `scripts/check.sh` auto-fetches into `.scratch/toolchains/vegeta`.

Never run a plain glibc `zig build`; default target is musl (`DEVELOPMENT.md` §2). `scripts/test.sh` and `scripts/check.sh` fail fast on Zig version mismatch.

Fetch pinned Zig/uv into this checkout without global installs:

```sh
export PATH="$(scripts/setup-ci-zig.sh):$PATH"   # or ZIG="$(scripts/setup-ci-zig.sh)/zig" (used by test/check/coverage/build-release scripts)
zig version   # 0.17.1

export PATH="$(scripts/setup-ci-uv.sh):$PATH"    # needed for direct `uv sync --locked` / Python tools; check.sh auto-fetches
uv --version  # uv 0.14.0 ...
```

## 2. Bootstrap (one-time)

```sh
uv sync --locked
```

Creates `.venv/` locally with all scanner and lint tools (no global/system changes).

Only Moonraker API-diff tools need the gitignored `vendor/moonraker/` checkout (not needed to build or test phobos):

```sh
git clone https://github.com/Arksine/moonraker vendor/moonraker
git -C vendor/moonraker checkout 73e8d797660c
```

## 3. Build and test

```sh
# Full suite (Debug; ReleaseSafe/ReleaseFast mirror other CI modes)
scripts/test.sh Debug

# Fast edit loop: substring test filter (any file)
zig build test --seed=0 --cache-dir .scratch/zig-cache -Doptimize=Debug -Dtest-filter="parseBool: true spellings"
zig build test --seed=0 --cache-dir .scratch/zig-cache -Doptimize=Debug -Dtest-filter="parseBool"

# Single-file test (only files with no ../ in transitive imports; skips SQLite link).
# Example non-capable file: src/config/backend.zig (imports ../util/unicode_case.zig).
zig test --cache-dir .scratch/zig-cache --global-cache-dir .scratch/zig-cache -target x86_64-linux-musl src/jsonrpc.zig
zig test --cache-dir .scratch/zig-cache --global-cache-dir .scratch/zig-cache -target x86_64-linux-musl --test-filter "unknown method" src/jsonrpc.zig
zig test --cache-dir .scratch/zig-cache --global-cache-dir .scratch/zig-cache -target x86_64-linux-musl src/json/value.zig
zig test --cache-dir .scratch/zig-cache --global-cache-dir .scratch/zig-cache -target x86_64-linux-musl --test-filter "JSON copy cleans" src/json/value.zig

# API name coverage gate (must stay 100%)
tools/coverage.sh
```

Single Python test (suites live in `tools/*/tests/`; keep `--basetemp` under `.scratch/`):

```sh
uv run --locked python -m pytest tools/api_scanner/tests/test_cli.py -q --basetemp=.scratch/local-pytest
uv run --locked python -m pytest tools/api_scanner/tests/test_cli.py -k <text> -q --basetemp=.scratch/local-pytest
```

Single-file `zig test` fails whenever the file or any transitive import contains `../` (including `src/components/`, `src/testutil/`, `src/transport/`, `src/oracle/`, `src/server/{connections,methods,notify,registry}.zig`, `src/store/sqlite_store.zig`, `src/config/backend.zig`). Use `zig build test -Dtest-filter` for those (module root is `src/main.zig`). The prebuilt test binary rejects `--test-filter` at runtime; filter at build time.

## 4. Before pushing

```sh
scripts/check.sh
scripts/test.sh Debug
```

`scripts/check.sh` mirrors CI's `checks` job in order: shellcheck, `zig fmt --check`, build-policy tests, SQLite hashes, Python tests, Ruff, Black, ty, perf-harness smoke run, backup-restore verification, Moonraker + Forge-X API coverage, and generated-table check.

CI also runs ReleaseSafe/ReleaseFast Zig tests and all 8 release profiles; run `scripts/test.sh ReleaseSafe` and `scripts/build-release.sh` when touching build options or release profiles.

## 5. Adding a component or changing behavior

Full procedure: `DEVELOPMENT.md` §5; completion criteria: §7. Summary:

- Every function gets a unit test and a fuzz test in the same file.
- Every emitting handler gets a real-socket notification test.
- New endpoints/methods/notifications must keep `tools/coverage.sh` at 100%; regenerate the baseline only after implementing the Moonraker delta (`DEVELOPMENT.md` §6).
- Append change, source evidence, and verification to `docs/PROVENANCE.md`; note stubs in code and `TODO.md`.

## 6. Commits and pull requests

- Conventional Commits (`feat:`, `fix:`, `docs:`, `test:`, `ci:`, `chore:`).
- No AI attribution in commits, code, docs, or PR descriptions.
- `scripts/check.sh` and `scripts/test.sh Debug` must pass before opening a PR (CI saves test output as `tests-<runner>-<mode>`).
