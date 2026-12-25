# Build and release automation

[CI](https://github.com/maci0/phobos/actions/workflows/ci.yml) runs when `main` changes, for pull
requests, for `v*` tags and when someone starts it by hand. It uses GitHub's Ubuntu 24.04 machines,
with real x86-64 and AArch64 processors. It has no access to a printer and installs nothing on one.
A second workflow, [Pages](#publish-the-website), publishes the website.

## What it checks

The `checks` job runs formatting checks, build-policy tests, SQLite source hashes, Python tests and the
checks of the API names and tables.

- Python lint and format checks cover the maintained performance and release tools. `ty` also covers
  the scanner and the conformance code. The behavior of the scanner is tested.
- The job installs the pinned Vegeta (`scripts/install-vegeta.sh`), so that the load test that reads
  answer bodies runs and is not skipped.
- Python tests show why a test was skipped (`-rs`) and how long each one took (`--durations=0`). The
  JUnit report `.scratch/ci-pytest-junit.xml` is kept as the artifact `pytest-junit`, so both are
  available after the run.
- The API names are checked twice, once against Moonraker and once against Forge-X. The generated
  Moonraker table marks Forge-X extensions without changing the pinned version.
- `scripts/check.sh` also compiles the JSON SIMD tests for every CPU profile in the release and runs the
  x86-64 ones at the vector width that is shipped.

The `tests` job runs the whole daemon test program on x86-64 in Debug, ReleaseSafe and ReleaseFast, and
on AArch64 in ReleaseSafe and ReleaseFast. OpenSSL, socat and FFmpeg are installed for the TLS and
timelapse tests. The test that needs a real Klippy may be skipped. The logs are kept as artifacts. No
test uses the database of a real printer.

The `build` job builds each of the eight [Linux profiles](BUILDS.md) on its own. It checks the ELF class
and machine, static linking, the ABI and FPU attributes of ARM and MIPS, and the checksums.

The `native-smoke` job runs the finished x86-64 and AArch64 files. It checks the C and Zig floating-point
ABI, compares the API of the program with the baseline and restarts it through `server.restart` with
`tools/release/restart_smoke.py`. CI does not use QEMU, so running the ARM32 and MIPS files remains a
separate check on hardware.

The `package` job collects the files of all profiles into one `release-bundle` and checks again that
every profile and checksum is there. A file that is missing, damaged, present twice or of the wrong
version stops it. Relative links in the release notes become links to the repository at that version.

### Toolchain

`scripts/setup-ci-zig.sh` downloads Zig 0.17.1 from the official archive and checks it against the
pinned SHA-256 for the processor. An interrupted download continues where it stopped. The archive is
cached between jobs, and the checksum is verified for a cached archive too. The Python 3.12 tools come
from `uv.lock`.

### Order and permissions

`tests` starts at once. `build` waits only for the `profiles` job, which takes seconds and lists the
profiles in `scripts/build-release.sh`. `package` needs `[checks, tests, build, native-smoke]`. A failed
check therefore still stops the bundle and the release, but the tests and builds do not wait for the
whole run of `check.sh`.

All actions are pinned to full commits. Ordinary jobs can only read the repository, and the checkout
does not store credentials. Only the last job, which publishes a tag, gets `contents: write` and the
two permissions for signed build provenance. A new run for `main` or a pull request cancels the older
run of the same ref. Runs for tags are not canceled this way.

Artifacts of a run (test logs, the files of each profile, the release bundle) are kept for 14 days. The
files of the published GitHub release are the permanent copy.

Rules and branch protection of the repository are managed separately. A green run alone does not stop a
maintainer from pushing an unverified commit to `main`.

## Versioning

The version is written once, as `.version` in `build.zig.zon`. `phobos --version`, the CLI schema, the
names of the release files, the ZIP metadata and the tag `v<VERSION>` all follow from it, and a tag that
does not match is refused.

Before 1.0, a minor version may break compatibility. For example, v0.6.0 changed the text of
`--version` and the form of CLI errors, and raised the minimum Zig version to 0.17.1. The release notes
must name every breaking change. Patch releases only fix bugs. Only the latest release is supported. A
security fix comes as a new patch release, and a published release is never changed.

Two tests guard the documents. `test_current_notes_commit_count_matches_history` compares the number of
commits in the release notes with the history. `test_current_version_notes_and_readme_agree` checks
that every installation example in `README.md` names the current version.

## Publish a release

1. Set `.version` in `build.zig.zon` and add `docs/releases/v<VERSION>.md`. In `README.md`, change the
   link to the latest release and the version in the installation examples: the download address, the
   file names and the paths on the printer.
2. Commit the verified changes to `main` and wait until CI has passed.
3. Create an annotated tag `v<VERSION>` and push it normally. Never move a published tag or replace its
   files.

Only a pushed tag publishes. Runs for `main`, pull requests and by hand make the verified bundle and
stop there. CI refuses a tag unless all of these are true:

- the version of the package matches
- the tag is annotated and points to the checked commit
- `main` contains that commit
- the release notes are not empty

Only versions of the form `major.minor.patch` are supported.

When everything has passed, CI does this:

1. It creates a draft release on GitHub with the eight binaries, their ZIP packages,
   `phobos-v<version>-LICENSE.txt` with the notices for the bare binaries, `SHA256SUMS`, `profiles.tsv`,
   `buildinfo.txt` and the CycloneDX SBOM (`sbom.cdx.json`, from `tools/release/prepare.py`).
2. It downloads these files again, repeats the ELF and checksum checks and compares `SHA256SUMS`,
   `profiles.tsv`, `buildinfo.txt` and the SBOM.
3. It adds GitHub's SLSA build provenance (`actions/attest-build-provenance`, with the permissions
   `id-token: write` and `attestations: write`) for every file: `phobos-*`, `SHA256SUMS`,
   `sbom.cdx.json`, `profiles.tsv`, `buildinfo.txt` and `release-notes.md`.
4. It publishes the draft.

If a step fails or is canceled, nothing is published. The job then deletes its own draft for this tag,
but never the tag or a published release, so it can run again. Read its log first. If a release for the
tag already exists, the job fails and overwrites nothing.

To verify a download, run `gh attestation verify <asset> --repo maci0/phobos`.

## Publish the website

[Pages](https://github.com/maci0/phobos/actions/workflows/pages.yml) (`.github/workflows/pages.yml`)
builds the [website](SITE.md) and publishes it on GitHub Pages. It runs when a push to `main` changes one
of these, and when someone starts it by hand:

- `site/`, `tools/site/` or the workflow itself
- the data that the pages show: `api/api_surface.json`, `api/forge_x_surface.json`,
  `docs/api/API_COVERAGE.md`, `docs/api/CLIENT_API_COVERAGE.md` and `build.zig.zon`

The `build` job runs `python3 tools/site/build.py --out .scratch/site` and uploads the result. The
`deploy` job publishes it, and only from `main`, because a run by hand can start from any branch. The
time limits are 5 minutes for `build` and 10 minutes for `deploy`.

As in CI, the actions are pinned to full commits, and the checkout does not store credentials. The
workflow can only read the repository. Only `deploy` gets the two permissions for publishing,
`pages: write` and `id-token: write`. A deployment that has started always finishes. Of the runs that
wait for it, only the newest is kept.

Pages does not wait for CI and runs no tests. The tests of the website (`tools/site/tests`) are part of
the `checks` job in CI. One of them checks that the workflow pins its actions and watches every data file
that the pages use.

## Local checks

`scripts/check.sh` does the same as the `checks` job, in the same order and with the same tool versions
(`uv.lock` and the pinned Zig). For the other jobs, run:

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

`scripts/test.sh` builds `bin/phobos-tests` under `.scratch/tests-<mode>/` and runs exactly that file,
with one time limit for the build and one for the run. The build step behind it is `test-artifact`,
which installs the test program under the selected Zig prefix. The script does not search for a test
program by its time in the cache and does not use the listen protocol of the build runner.

The HTTP test server turns off spare async workers and uses `Io.concurrent` to accept connections and to
send WebSocket messages, because clients that block must not stop each other even on a machine with two
cores. The tests of the measurement scripts also check that a failure stops both child processes through
the EXIT trap, including on Bash 5.2.

After a change of dependencies, run `uv lock --python 3.12.11`, read the changes to packages and hashes,
and run the Python checks again. Keep the address and hash of the Zig archive, the minimum compiler
version of the package and the assumptions of the build profiles in step.
