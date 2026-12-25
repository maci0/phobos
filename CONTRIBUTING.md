# Contributing to phobos

Runnable path from fresh clone to green CI. Architecture rules live in [`DEVELOPMENT.md`](DEVELOPMENT.md).

## 1. Toolchain

| Tool | Version | Pinned in |
| --- | --- | --- |
| Zig | 0.17.1 | `build.zig.zon` (`minimum_zig_version`); CI uses `scripts/setup-ci-zig.sh` |
| Python | 3.12 | `.python-version`, `pyproject.toml` (`requires-python`) |
| uv | 0.14.0 | `.github/actions/setup/action.yml` (`version`); `scripts/check.sh` fetches it into `.scratch/toolchains/` via `scripts/setup-ci-uv.sh` if missing/mismatched; `uv.lock` pins Python deps |

Test-only system packages (pinned to Ubuntu versions in `.github/workflows/ci.yml`):
- `openssl` (3.0.13), `socat` (1.8.0.0): TLS test peers for MQTT/WS client tests (skip locally if absent; required in CI).
- `ffmpeg` (6.1.1): timelapse encode/decode fixture (skips locally if absent; required in CI).
- `shellcheck` (0.9.0), `ripgrep` (14.1.0), `jq` (1.7): `scripts/check.sh` only.
- `vegeta` (pinned): perf-harness loadtest test; fetched into `.scratch/toolchains/vegeta` by `scripts/check.sh` if missing.

Never run a plain glibc `zig build` (build defaults to musl; see `DEVELOPMENT.md` §2). `scripts/test.sh` and `scripts/check.sh` fail early on wrong Zig version.

Install pinned Zig or uv locally (no global install):
```sh
export PATH="$(scripts/setup-ci-zig.sh):$PATH"   # zig 0.17.1 (or set ZIG="$(scripts/setup-ci-zig.sh)/zig")
export PATH="$(scripts/setup-ci-uv.sh):$PATH"    # uv 0.14.0 (needed to run uv sync / Python tools directly)
```

## 2. Bootstrap (one-time)

```sh
uv sync --locked
```

Moonraker reference checkout (`vendor/moonraker/`, gitignored; drift/coverage baseline regen only):
```sh
git clone https://github.com/Arksine/moonraker vendor/moonraker
git -C vendor/moonraker checkout 73e8d797660c
```

## 3. Build and test

```sh
scripts/test.sh Debug   # or ReleaseSafe / ReleaseFast

# Filtered build-time run (any file, incl. src/components/)
zig build test --seed=0 --cache-dir .scratch/zig-cache -Doptimize=Debug -Dtest-filter="parseBool"

# Single-file test (only files with no ../ in transitive imports; e.g. jsonrpc.zig, json/value.zig)
zig test --cache-dir .scratch/zig-cache --global-cache-dir .scratch/zig-cache -target x86_64-linux-musl --test-filter "unknown method" src/jsonrpc.zig

# API name coverage gate (must stay 100%)
tools/coverage.sh

# Single Python test (--basetemp under .scratch/)
uv run --locked python -m pytest tools/api_scanner/tests/test_cli.py -k <text> -q --basetemp=.scratch/local-pytest
```

Files with `../` in their transitive imports (`src/components/`, `src/testutil/`, `src/transport/`, `src/oracle/`, `src/server/{connections,methods,notify,registry}.zig`, `src/store/sqlite_store.zig`, `src/config/backend.zig`) require `zig build test -Dtest-filter=...` (see `DEVELOPMENT.md` §2 for full list). `phobos-tests` accepts no runtime `--test-filter`.

## 4. Before pushing

```sh
scripts/check.sh
scripts/test.sh Debug
```

`scripts/check.sh` mirrors CI's `checks` job: shellcheck, `zig fmt --check`, build-policy tests, SQLite hashes, Python tests, Ruff/Black/ty, perf-harness smoke, backup-restore verification, upstream + Forge-X API coverage gates, and generated-table check. Run `scripts/test.sh ReleaseSafe` and `scripts/build-release.sh` when changing build options or release profiles.

## 5. Adding a component or changing behavior

Follow `DEVELOPMENT.md` §5 and §7:
- Unit + fuzz test per function in the same file; socket-level notification test for emitting handlers.
- Keep `tools/coverage.sh` at 100%; regenerate baseline only after implementing the upstream delta (`DEVELOPMENT.md` §6).
- Append change, source evidence, and verification to `docs/PROVENANCE.md`; note stubs in code and `TODO.md`.

## 6. Commits and pull requests

- Conventional Commits (`feat:`, `fix:`, `docs:`, `test:`, `ci:`, `chore:`).
- No AI attribution in commits, code, docs, or PRs.
- Keep `scripts/check.sh` and `scripts/test.sh Debug` green; CI archives failure output as `tests-<runner>-<mode>`.
