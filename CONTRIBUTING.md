# Contributing to phobos

This page has the commands from a fresh clone to a green CI run, in order. The rules for the code are in
[`DEVELOPMENT.md`](DEVELOPMENT.md).

## 1. Toolchain

| Tool | Version | Where it is pinned |
| --- | --- | --- |
| Zig | 0.17.1 | `build.zig.zon` (`minimum_zig_version`). CI downloads the exact archive with `scripts/setup-ci-zig.sh`. |
| Python | 3.12 | `.python-version`, `pyproject.toml` (`requires-python`) |
| uv | 0.14.0 | `.github/actions/setup/action.yml` (`version`). `scripts/check.sh` uses the same version: if yours is missing or different, it fetches the pinned one into `.scratch/toolchains/` with `scripts/setup-ci-uv.sh`. `uv.lock` pins the Python dependencies. |

Some tests need these system packages. CI installs them in the exact Ubuntu versions named in
`.github/workflows/ci.yml`, and `scripts/check.sh` and `scripts/test.sh` check for them as they do for
Zig and uv.

- `openssl` (3.0.13) and `socat` (1.8.0.0) are the TLS peers in the MQTT and WebSocket client tests.
  Without them these tests are skipped, but not in CI.
- `ffmpeg` (6.1.1) is used by the test that encodes and decodes a timelapse. Without it that test is
  skipped, but not in CI.
- `shellcheck` (0.9.0), `ripgrep` (14.1.0) and `jq` (1.7) are only for `scripts/check.sh`.
- `vegeta` (pinned) is for the load test of the performance tools. `scripts/check.sh` fetches it into
  `.scratch/toolchains/vegeta` if it is missing, as CI does.

Do not run a plain glibc `zig build`. The build uses musl by default (see `DEVELOPMENT.md` §2).
`scripts/test.sh` and `scripts/check.sh` stop early with a clear message if the Zig version is wrong.

If you have no Zig, fetch the pinned compiler into the checkout and put it on `PATH` for this session.
It is the same verified archive that CI uses, and nothing is installed globally:

```sh
export PATH="$(scripts/setup-ci-zig.sh):$PATH"
zig version   # 0.17.1
```

To leave `PATH` alone, export `ZIG="$(scripts/setup-ci-zig.sh)/zig"` instead. `scripts/test.sh`,
`scripts/check.sh`, `tools/coverage.sh` and `scripts/build-release.sh` all use it.

If you have no uv, or another version, fetch the pinned one in the same way:

```sh
export PATH="$(scripts/setup-ci-uv.sh):$PATH"
uv --version   # uv 0.14.0 ...
```

`scripts/check.sh` does this by itself. You need the export to run `uv sync --locked` and the Python
tools directly.

## 2. Bootstrap (one-time)

```sh
uv sync --locked
```

This creates `.venv/` with every Python tool that the scanners and lint checks need. It installs nothing
globally and changes no system configuration.

Only the tools that compare the API with Moonraker need a Moonraker checkout in `vendor/moonraker/`,
which git ignores. Building and testing phobos does not need it:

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

A single Python test while you edit (the scanner, release and performance tools have theirs in
`tools/*/tests/`; keep `--basetemp` under `.scratch/`):

```sh
uv run --locked python -m pytest tools/api_scanner/tests/test_cli.py -q --basetemp=.scratch/local-pytest
uv run --locked python -m pytest tools/api_scanner/tests/test_cli.py -k <text> -q --basetemp=.scratch/local-pytest
```

Running one file with `zig test` only works if neither the file nor anything it imports has a `../`
import. For all other files use `zig build test` with `-Dtest-filter`, because their module root is
`src/main.zig`. Those are:

- everything in `src/components/`, `src/testutil/`, `src/transport/` and `src/oracle/`
- `src/server/{connections,methods,notify,registry}.zig` and `src/store/sqlite_store.zig`
- files with such an import further down, for example `src/config/backend.zig` through
  `../util/unicode_case.zig`

The finished test program does not accept `--test-filter`. Filter when you build it, with
`-Dtest-filter`.

## 4. Before pushing

```sh
scripts/check.sh
scripts/test.sh Debug
```

`scripts/check.sh` does what CI's `checks` job does, in the same order: shellcheck, `zig fmt --check`,
build-policy tests, SQLite hashes, Python tests, Ruff, Black and ty, a short run of the performance
tools, verification of a backup restore, both API coverage checks (Moonraker and Forge-X) and the check
of the generated table.

CI also runs the Zig tests in ReleaseSafe and ReleaseFast and builds all eight release profiles. If your
change touches build options or release profiles, run `scripts/test.sh ReleaseSafe` and
`scripts/build-release.sh` too.

## 5. Adding a component or changing behavior

`DEVELOPMENT.md` §5 describes the steps: read the Moonraker source, create the component, wire it in
`src/app.zig` and add tests. §7 says when a change is done. In short:

- Every function gets a unit test and a fuzz test in the same file.
- A handler that sends notifications gets a test over a real socket.
- With new names of endpoints, methods or notifications, `tools/coverage.sh` must stay at 100%. Only
  regenerate the baseline after you have implemented what changed in Moonraker (`DEVELOPMENT.md` §6).
- Append the change, its source and how you verified it to `docs/PROVENANCE.md`. Note a stub in the code
  and in `TODO.md`.

## 6. Commits and pull requests

- Use Conventional Commits (`feat:`, `fix:`, `docs:`, `test:`, `ci:`, `chore:`).
- No AI attribution in commits, code, docs or pull request descriptions.
- `scripts/check.sh` and `scripts/test.sh Debug` must pass before you open the pull request. CI keeps the
  output of the tests as the artifact `tests-<runner>-<mode>`.
