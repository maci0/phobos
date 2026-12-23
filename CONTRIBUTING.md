# Contributing to phobos

phobos is a Zig 0.17 reimplementation of Moonraker. This page is the runnable
route from a fresh clone to a green CI run. [`DEVELOPMENT.md`](DEVELOPMENT.md)
has the architecture rules; this file only collects the commands in order.

## 1. Toolchain

| Tool | Version | Where it's pinned |
| --- | --- | --- |
| Zig | 0.17.1 | `build.zig.zon` (`minimum_zig_version`); CI downloads the exact archive in `scripts/setup-ci-zig.sh` |
| Python | 3.12 | `.python-version`, `pyproject.toml` (`requires-python`) |
| uv | 0.13.15 | CI pins it in `.github/actions/setup/action.yml` (`version`); `scripts/check.sh` enforces it locally (fetches the pinned release into `.scratch/toolchains/` via `scripts/setup-ci-uv.sh` when the ambient uv is missing or wrong). `uv.lock` pins the Python dependencies |

System packages needed only by tests (CI installs the same set, pinned to
exact Ubuntu versions in `.github/workflows/ci.yml`; `scripts/check.sh` and
`scripts/test.sh` gate on them the same way they gate on Zig/uv):

- `openssl` (3.0.13) and `socat` (1.8.0.0): TLS test peers for the
  MQTT/WebSocket client tests. Without them those tests skip; CI does not.
- `ffmpeg` (6.1.1): exercised by the timelapse encode/decode fixture.
  Without it that fixture skips; CI does not.
- `shellcheck` (0.9.0), `ripgrep` (14.1.0) and `jq` (1.7): only for
  `scripts/check.sh`.
- `vegeta` (pinned): for the perf-harness loadtest test; `scripts/check.sh`
  fetches it into `.scratch/toolchains/vegeta` when missing, as CI does.

Do not run a plain glibc `zig build`: the build defaults to musl (see
`DEVELOPMENT.md` §2). `scripts/test.sh` and `scripts/check.sh` fail early with
a named message if the Zig version is wrong.

No Zig installed yet? Fetch the pinned compiler into the checkout (the same
verified archive CI uses, no global install) and put it on `PATH` for the
session:

```sh
export PATH="$(scripts/setup-ci-zig.sh):$PATH"
zig version   # 0.17.1
```

Export `ZIG="$(scripts/setup-ci-zig.sh)/zig"` instead to point
`scripts/test.sh`, `scripts/check.sh`, `tools/coverage.sh` and
`scripts/build-release.sh` at it without touching `PATH`
(`scripts/check.sh` and `tools/coverage.sh` honor `ZIG` like the others).

No pinned uv installed yet (or a different uv is on `PATH`)? Fetch it
into the checkout the same way and put it on `PATH`:

```sh
export PATH="$(scripts/setup-ci-uv.sh):$PATH"
uv --version   # uv 0.13.15 ...
```

`scripts/check.sh` does this automatically when the ambient uv is
missing or the wrong version; the explicit export is needed to run
`uv sync --locked` and the Python tools directly.

## 2. Bootstrap (one-time)

```sh
uv sync --locked
```

That creates `.venv/` with every Python tool the scanners and lint checks
need. No global installs, no system config changes.

The Moonraker reference checkout (`vendor/moonraker/`, gitignored) is needed
only for the drift/coverage tooling, not for building or testing phobos:

```sh
git clone https://github.com/Arksine/moonraker vendor/moonraker
git -C vendor/moonraker checkout 73e8d797660c
```

## 3. Build and test

```sh
# Full suite (Debug; use ReleaseSafe/ReleaseFast to mirror other CI modes)
scripts/test.sh Debug

# Fast loop while editing: run only matching tests
zig build test --seed=0 --cache-dir .scratch/zig-cache -Doptimize=Debug -Dtest-filter="parseBool: true spellings"
zig build test --seed=0 --cache-dir .scratch/zig-cache -Doptimize=Debug -Dtest-filter="parseBool"

# Single file with no ../ imports in its transitive imports (no SQLite link, seconds not minutes). src/config/backend.zig is not single-file-capable; it imports ../util/unicode_case.zig.
zig test --cache-dir .scratch/zig-cache --global-cache-dir .scratch/zig-cache -target x86_64-linux-musl src/jsonrpc.zig
zig test --cache-dir .scratch/zig-cache --global-cache-dir .scratch/zig-cache -target x86_64-linux-musl --test-filter "unknown method" src/jsonrpc.zig
zig test --cache-dir .scratch/zig-cache --global-cache-dir .scratch/zig-cache -target x86_64-linux-musl src/json/value.zig
zig test --cache-dir .scratch/zig-cache --global-cache-dir .scratch/zig-cache -target x86_64-linux-musl --test-filter "JSON copy cleans" src/json/value.zig

# API name coverage gate (must stay at 100%)
tools/coverage.sh
```

Single Python test while editing (scanner, release and perf-harness tools
live under `tools/*/tests/`; pass `--basetemp` under `.scratch/`):

```sh
uv run --locked python -m pytest tools/api_scanner/tests/test_cli.py -q --basetemp=.scratch/local-pytest
uv run --locked python -m pytest tools/api_scanner/tests/test_cli.py -k <text> -q --basetemp=.scratch/local-pytest
```

Files under `src/components/`, `src/testutil/`, `src/transport/` and `src/oracle/`, plus `src/server/{connections,methods,notify,registry}.zig`, `src/store/sqlite_store.zig`, and files that transitively import them (e.g. `src/config/backend.zig` via `../util/unicode_case.zig`), use `../`
imports and only build via `zig build test` (module root `src/main.zig`); use
`-Dtest-filter` for those instead of a single-file run. Single-file `zig test` works only when transitive imports contain no `../`. The standalone test
binary does not accept `--test-filter`; filter at build time with
`-Dtest-filter`.

## 4. Before pushing: everything CI will check

```sh
scripts/check.sh
scripts/test.sh Debug
```

`scripts/check.sh` reproduces CI's `checks` job locally in order: shellcheck,
`zig fmt --check`, build-policy tests, SQLite hashes, Python tests,
Ruff/Black/ty, perf-harness smoke, backup-restore verification, and both
API-coverage gates (upstream and Forge-X) plus the generated-table check.
CI also runs the Zig suite in ReleaseSafe/ReleaseFast and builds all eight
release profiles; run `scripts/test.sh ReleaseSafe` and
`scripts/build-release.sh` when your change touches build options or release
profiles.

## 5. Adding a component or changing behavior

Follow `DEVELOPMENT.md` §5 (read the Moonraker source, create the component,
wire it in `src/app.zig`, add tests) and §7 (definition of done). In short:

- Every function gets a unit test and a fuzz test in the same file.
- Emitting handlers get a socket-level notification test.
- New endpoint/method/notification names must keep `tools/coverage.sh` at
  100%; regenerate the baseline only after implementing the delta
  (`DEVELOPMENT.md` §6).
- Append the change, source evidence and verification to
  `docs/PROVENANCE.md`; note stubs in code and `TODO.md`.

## 6. Commits and pull requests

- Conventional Commits (`feat:`, `fix:`, `docs:`, `test:`, `ci:`, `chore:`).
- No AI attribution in commits, code, docs or PR descriptions.
- Keep the diff runnable: `scripts/check.sh` and `scripts/test.sh Debug`
  green before opening the PR; CI failure output is archived as the
  `tests-<runner>-<mode>` artifact.
