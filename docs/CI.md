# Build and release automation

[CI](https://github.com/maci0/phobos/actions/workflows/ci.yml) runs on main pushes, PRs, `v*` tags, and manual dispatch on Ubuntu 24.04 (native x86-64/AArch64; no printer credentials or deploys).

## Checks and build artifacts

- **Toolchain**: Zig 0.17.1 (`scripts/setup-ci-zig.sh`, resumable, SHA-256 verified incl. cache) and Python 3.12 (`uv.lock`).
- **`checks` job**: formatting, build-policy tests, SQLite hashes, Python tests/lint (Ruff/Black/ty), perf smoke, backup-restore check, separate upstream + Forge-X coverage gates, and `table --check`. Installs pinned Vegeta (`scripts/install-vegeta.sh`), logs skip reasons (`-rs`), durations (`--durations=0`), and uploads JUnit XML (`.scratch/ci-pytest-junit.xml` as `pytest-junit`). Also compiles JSON SIMD tests for every shipped CPU profile and runs x86-64 ones at shipped vector width.
- **Tests job**: runs full standalone daemon suite in Debug/ReleaseSafe/ReleaseFast (x86-64) and ReleaseSafe/ReleaseFast (native AArch64) with OpenSSL, socat, and FFmpeg (physical Klippy may skip). Logs saved as artifacts.
- **Builds & native smoke**: builds all 8 [Linux profiles](BUILDS.md) independently (checks ELF class/machine, static link, ARM/MIPS ABI/FPU, checksums). Executes exact x86-64/AArch64 assets natively for C/Zig FP ABI probes, API dump coverage, and `tools/release/restart_smoke.py`. ARM32/MIPS execution are separate hardware checks (no QEMU in CI).
- **DAG & permissions**: `tests` starts at checkout; `build` waits only for `profiles` (reads static array in `scripts/build-release.sh`); packaging requires `[checks, tests, build, native-smoke]`. All actions pinned to full SHAs. Jobs are read-only with non-persisted checkout creds; only tag publish gets `contents: write`, `id-token: write`, `attestations: write`. Main/PR runs cancel superseded runs; tag runs are never canceled. Artifacts retained 14 days.

## Versioning

`build.zig.zon` `.version` is the single source of truth (`--version`, CLI schema, asset names, ZIP metadata, `v<VERSION>` tag). Pre-1.0 minor bumps may break compatibility (documented in release notes); patch releases are bugfixes only. CI gates release-note commit count (`test_current_notes_commit_count_matches_history`) and README versioned examples (`test_current_version_notes_and_readme_agree`). Only the latest release is supported.

## Publish a release

1. Update `.version` in `build.zig.zon`, add `docs/releases/v<VERSION>.md`, and update latest-release link + versioned install examples in `README.md`.
2. Commit to `main` and wait for CI.
3. Push an annotated `v<VERSION>` tag pointing to that reachable commit. Never move a published tag or overwrite assets.

Tag publish creates a draft GitHub release with 8 binaries, 8 ZIPs, `phobos-v<version>-LICENSE.txt`, `SHA256SUMS`, `profiles.tsv`, and CycloneDX SBOM (`sbom.cdx.json` from `tools/release/prepare.py`). It re-downloads assets to repeat ELF/checksum/metadata checks, attests SLSA provenance (`actions/attest-build-provenance`; verify via `gh attestation verify <asset> --repo maci0/phobos`), then publishes. Failure/cancellation deletes only the job's own still-draft release. Stable `major.minor.patch` only; existing releases are never clobbered. Relative release-note links become versioned repo links.

## Local checks

`scripts/check.sh` reproduces `checks`. Remaining jobs:
```sh
uv sync --locked --python 3.12.11
scripts/test.sh Debug
scripts/test.sh ReleaseSafe
scripts/test.sh ReleaseFast
uv run --locked python -m pytest tools/api_scanner/tests \
  tools/client_api_scanner/tests tools/perf_harness/tests tools/release/tests \
  --basetemp=.scratch/ci-pytest
scripts/build-release.sh
scripts/build-release.sh --verify-only
```

`scripts/test.sh` builds and runs `.scratch/tests-<mode>/bin/phobos-tests` with separate build/run timeouts. HTTP test fixtures disable spare async workers and use `Io.concurrent` for accept/WS emission so blocking peers progress even on 2-core runners. Measurement smoke tests verify failure EXIT traps stop both owned children (incl. Bash 5.2). On dep changes: `uv lock --python 3.12.11`, review diffs/hashes, rerun Python checks.
