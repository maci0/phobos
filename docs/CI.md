# Build and release automation

[CI](https://github.com/maci0/phobos/actions/workflows/ci.yml) runs on main
pushes, pull requests, `v*` tags and manual dispatch. It uses GitHub-hosted
Ubuntu 24.04 runners, with native x86-64 and AArch64 execution. It has no
printer credentials and does not deploy to a printer.

## Checks and build artifacts

- Zig 0.17.1 is downloaded from the official archive (`scripts/setup-ci-zig.sh`)
  and checked against the pinned SHA-256 for the runner architecture. An
  interrupted download resumes, and the archive is cached between jobs. The
  checksum is verified on cached archives too. Python
  3.12 tooling uses `uv.lock`.
- Formatting, build-policy tests, SQLite source hashes, Python tests and API
  registration/table checks must pass. Python lint/format checks cover the
  maintained performance and release helpers, and `ty` also covers
  the scanner/conformance tree; scanner behavior is tested.
  The checks job installs the pinned Vegeta (`scripts/install-vegeta.sh`) so the
  loadtest body-draining test runs instead of skipping, and reports Python skip
  reasons (`-rs`), all per-test durations (`--durations=0`), and saves
  the JUnit report (`.scratch/ci-pytest-junit.xml`, uploaded as the
  `pytest-junit` artifact) so per-test times and skip reasons survive
  the run instead of living only in the log.
- Upstream and Forge-X API baselines have separate coverage gates. The generated
  upstream table identifies Forge-X extensions without changing the vendor pin.
- The complete standalone daemon suite runs in Debug, ReleaseSafe and ReleaseFast
  on x86-64, and ReleaseSafe and ReleaseFast on native AArch64. The physical-Klippy
  fixture may skip. OpenSSL, socat and FFmpeg are installed for TLS and native
  timelapse encoding/decoding fixtures.
  Logs are retained as artifacts. No test uses a live printer database.
  `scripts/check.sh` also compiles the JSON SIMD tests for every shipped CPU
  profile and runs the x86-64 ones at the shipped vector width.
- All eight [Linux profiles](BUILDS.md) build independently. The build helper
  checks ELF class/machine, static linkage, ARM and MIPS ABI/FPU attributes and checksums.
- The exact x86-64 and AArch64 release assets execute natively, check their
  C/Zig floating-point ABI probes and dump the API for the coverage gate.
  `tools/release/restart_smoke.py` restarts each through `server.restart`.
  ARM32 and MIPS execution remain separate hardware checks; CI does not use QEMU.
- Per-profile artifacts are assembled into one `release-bundle`, checked again
  for all required profiles and checksums. Missing, corrupt, duplicated or
  wrong-version assets fail preparation. Relative release-note links become
  versioned repository links.

Daemon tests start at checkout (they read no `checks` output); profile builds
wait only for a seconds-long `profiles` job that lists `scripts/build-release.sh`'s
static profile array. Packaging needs `[checks, tests, build, native-smoke]`,
so a failed check still blocks the bundle and publication; it only stops
delaying the test/build matrices behind the full `check.sh` run.

The workflow actions are pinned to full commits. Ordinary jobs have read-only
repository permissions; checkout does not persist credentials. Only the final
tag publication job receives `contents: write` and the two permissions for
signed build provenance. New main/PR runs cancel older
runs for the same ref; tag runs are not canceled by this policy.

## Versioning

`build.zig.zon` `.version` is the single source of truth: `phobos --version`,
the CLI schema, release asset names, ZIP metadata and the `v<VERSION>` tag all
derive from it, and the tag check below refuses a mismatch. Pre-1.0, minor
bumps may carry breaking changes (v0.6.0 changed `--version` text, CLI error
shape and raised the minimum Zig to 0.17.1); patch releases are bugfixes only.
Breaking changes must be named in the release notes. The notes' commit
count must match history at tag time (gated by
`test_current_notes_commit_count_matches_history`), and every versioned
`README.md` install example must name the current version (gated by
`test_current_version_notes_and_readme_agree`). Support policy: only the
latest release is supported; security fixes land in a new patch release, not
by amending a published one.

## Publish a release

1. Update `.version` in `build.zig.zon` and add `docs/releases/v<VERSION>.md`.
   Also update the latest-release link and the versioned install examples in
   `README.md` (the download URL, asset names and on-printer paths).
2. Commit verified changes to main and wait for CI to pass.
3. Create an annotated `v<VERSION>` tag and push it normally. Never move a
   published tag or overwrite its assets.

Tag checks require the package version to match, an annotated tag pointing to
the checked commit, that commit to be reachable from main, and nonempty release
notes. Only a tag push can publish. Main, pull-request and manual runs produce
the verified bundle without publishing anything.

After all tests, builds, native smoke checks and packaging pass, CI creates a
draft GitHub release containing the eight binaries, their ZIP packages, the
`phobos-v<version>-LICENSE.txt` notice for the bare binaries, `SHA256SUMS`,
`profiles.tsv` and the CycloneDX SBOM (`sbom.cdx.json`, from
`tools/release/prepare.py`). It downloads those uploaded files, repeats ELF/checksum checks
and compares `SHA256SUMS`, `profiles.tsv` and the SBOM before publishing the draft. An upload/verification
failure leaves the release unpublished. An existing release causes creation to
fail; the workflow has no clobber path. On failure or cancellation the publish job removes
only its own still-draft release for the tag (never the tag, never a
published release), so the job can be rerun; inspect the job log before
rerunning. Stable `major.minor.patch` versions are supported.
Before publishing the draft, the job adds GitHub SLSA build provenance
(`actions/attest-build-provenance`, permissions `id-token: write` and
`attestations: write`) over every shipped asset (`phobos-*`,
`SHA256SUMS`, `sbom.cdx.json`, `profiles.tsv`, `buildinfo.txt` and
`release-notes.md`), so
an attestation failure leaves an unpublished draft instead of a live
release with no rerun path; verify a download with
`gh attestation verify <asset> --repo maci0/phobos`.

Repository rules or branch protections are managed separately. A green workflow
does not itself prevent a maintainer from pushing an unverified main commit.

Uploaded artifacts (test logs, per-profile releases, the release bundle) are
retained for 14 days; the published GitHub release assets are the durable copy.

## Local checks

`scripts/check.sh` reproduces the `checks` job below in order (same tool
versions via `uv.lock` and the pinned Zig). The remaining jobs need:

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

`test-artifact` now installs `bin/phobos-tests` under the selected Zig prefix.
`scripts/test.sh` builds it under `.scratch/tests-<mode>/` and runs that exact
artifact with separate build/run timeouts. It does not discover a test binary
by cache timestamp or use the build runner's listen protocol.

The HTTP fixture disables spare async workers and uses `Io.concurrent` for its
accept loop and WebSocket emitter. Blocking peers must make concurrent progress
even on a two-core runner. The measurement smoke suite also checks that an EXIT
trap triggered by a failure stops both owned children, including on Bash 5.2.

When dependencies change, run `uv lock --python 3.12.11`, review the dependency
and hash changes, and rerun the Python checks. Keep the Zig archive URL/hash,
package minimum compiler and build-profile assumptions in step.
