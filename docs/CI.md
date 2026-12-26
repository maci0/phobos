# Build and release automation

[CI](https://github.com/maci0/phobos/actions/workflows/ci.yml) runs on `main` pushes, PRs, `v*` tags, and manual dispatch on GitHub Ubuntu 24.04 x86-64 and AArch64 runners (no printer access/deployment). Website publishing uses [Pages](#publish-the-website).

## What it checks

- **`checks`**: formatting, build-policy tests, SQLite hashes, Python tests/lint, API names/tables, and JSON SIMD tests compiled for every release CPU profile (x86-64 run at shipped vector width).
  - Lint/format covers perf and release tools; `ty` also checks scanner and conformance code.
  - Installs pinned Vegeta (`scripts/install-vegeta.sh`) so body-reading load tests run.
  - Pytest runs with `-rs --durations=0` and uploads `.scratch/ci-pytest-junit.xml` as `pytest-junit`.
  - Checks API names against both Moonraker and Forge-X baselines; generated Moonraker table marks Forge-X extensions without altering the pinned version.
- **`tests`**: full daemon suite on x86-64 (`Debug`, `ReleaseSafe`, `ReleaseFast`) and AArch64 (`ReleaseSafe`, `ReleaseFast`) with OpenSSL, socat, and FFmpeg installed; only the real-Klippy test may skip. Logs uploaded as artifacts.
- **`build`**: builds each of the 8 [Linux profiles](BUILDS.md) independently; validates ELF class/machine, static linking, ARM/MIPS ABI/FPU attributes, and checksums.
- **`native-smoke`**: executes built x86-64 and AArch64 binaries, checks C/Zig FP ABI, compares `--dump-api` vs baseline, and tests `server.restart` via `tools/release/restart_smoke.py`. No QEMU; ARM32/MIPS execution stays a hardware check.
- **`package`**: assembles all profiles into `release-bundle`, re-validating completeness, uniqueness, versions, and checksums, and rewrites relative release-note links to versioned repo URLs.

### Toolchain

`scripts/setup-ci-zig.sh` fetches Zig 0.17.1 with resume support and verifies SHA-256 per arch (including cached archives). Python 3.12 tools come from `uv.lock`.

### Order and permissions

`tests` starts immediately; `build` waits only for `profiles` (lists profiles from `scripts/build-release.sh`); `package` requires `[checks, tests, build, native-smoke]`.

All actions are pinned by full commit SHA; checkouts persist no credentials; default jobs have read-only repo permissions. Only the tag-publish job gets `contents: write`, `id-token: write`, and `attestations: write`. Concurrency cancels superseded `main`/PR runs, never tag runs. Run artifacts expire after 14 days; GitHub Releases are permanent. Branch protection is configured separately.

## Versioning

Single source of truth: `.version` in `build.zig.zon` (drives `--version`, CLI schema, release filenames, ZIP metadata, and tag `v<VERSION>`; mismatches are rejected).

Pre-1.0 minor releases may break compatibility (e.g. v0.6.0 changed `--version`/CLI error format and bumped min Zig to 0.17.1) and must document breaking changes in release notes. Patch releases are bug-fix only. Only the latest release is supported; security fixes ship as new patch releases; published releases are immutable.

Document guards: `test_current_notes_commit_count_matches_history` (release-note commit count vs git history) and `test_current_version_notes_and_readme_agree` (all `README.md` install examples match current version).

## Publish a release

1. Update `.version` in `build.zig.zon`, add `docs/releases/v<VERSION>.md`, and update latest-release link and versioned install URLs/filenames/paths in `README.md`.
2. Commit verified changes to `main` and wait for green CI.
3. Push an annotated tag `v<VERSION>` (never move published tags or replace assets).

Only tag pushes publish (`main`/PR/manual runs stop after `release-bundle`). Tag gates require: matching `major.minor.patch` version, annotated tag pointing to checked commit, commit reachable from `main`, and non-empty release notes.

Publish steps:
1. Create draft GitHub Release with 8 binaries, 8 ZIPs, `phobos-v<version>-LICENSE.txt`, `SHA256SUMS`, `profiles.tsv`, `buildinfo.txt`, and CycloneDX SBOM (`sbom.cdx.json` via `tools/release/prepare.py`).
2. Re-download all assets; re-verify ELF, checksums, `SHA256SUMS`, `profiles.tsv`, `buildinfo.txt`, and SBOM.
3. Attest SLSA build provenance (`actions/attest-build-provenance`) for `phobos-*`, `SHA256SUMS`, `sbom.cdx.json`, `profiles.tsv`, `buildinfo.txt`, and `release-notes.md`.
4. Publish draft.

Failure/cancellation deletes only the job's own draft (never the tag or a published release); an existing release for the tag fails without overwriting. Verify downloads via `gh attestation verify <asset> --repo maci0/phobos`.

## Publish the website

[Pages](https://github.com/maci0/phobos/actions/workflows/pages.yml) (`.github/workflows/pages.yml`) builds and deploys [SITE.md](SITE.md) on manual dispatch or `main` pushes touching `site/`, `tools/site/`, the workflow, `api/api_surface.json`, `api/forge_x_surface.json`, `docs/api/API_COVERAGE.md`, `docs/api/CLIENT_API_COVERAGE.md`, or `build.zig.zon`.

`build` (5 min timeout) runs `python3 tools/site/build.py --out .scratch/site` and uploads; `deploy` (10 min timeout, `main` only) publishes with `pages: write` and `id-token: write`. Pinned actions, no persisted creds, read-only default; in-flight deploys finish and only the newest queued run is kept. Site tests (`tools/site/tests`, including pin and watched-file checks) run in CI `checks`, not Pages.

## Local checks

`scripts/check.sh` mirrors CI `checks` with pinned Zig and `uv.lock`. Remaining jobs:

```sh
uv sync --locked --python 3.12.11
scripts/test.sh Debug
scripts/test.sh ReleaseSafe
scripts/test.sh ReleaseFast
uv run --locked python -m pytest tools/api_scanner/tests \
  tools/client_api_scanner/tests tools/perf_harness/tests tools/release/tests \
  tools/site/tests --basetemp=.scratch/ci-pytest
scripts/build-release.sh
scripts/build-release.sh --verify-only
```

`scripts/test.sh` builds `.scratch/tests-<mode>/bin/phobos-tests` via `test-artifact` and runs that exact binary under separate build/run timeouts (no cache-mtime discovery or build-runner listen protocol).

The HTTP test server disables spare async workers and uses `Io.concurrent` for accepts and WebSocket sends so blocking clients never starve others even on 2-core hosts. Perf-script tests verify the EXIT trap kills both children on failure (including Bash 5.2).

After dependency edits, run `uv lock --python 3.12.11`, review package/hash diffs, and re-run Python checks. Keep Zig archive URL/hash, `minimum_zig_version`, and build-profile assumptions in sync.
