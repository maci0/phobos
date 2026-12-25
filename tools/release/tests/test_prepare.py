import hashlib
import json
import re
import subprocess
import zipfile
from pathlib import Path

import pytest

from tools.release import prepare


def fixture_artifacts(tmp_path: Path) -> tuple[Path, Path]:
    root = prepare.project_root(Path(__file__).resolve())
    version = prepare.package_version(root)
    profiles = subprocess.check_output(
        [str(root / "scripts/build-release.sh"), "--list"], text=True
    ).splitlines()
    source = tmp_path / "input"
    for profile in profiles:
        directory = source / f"release-{profile}"
        directory.mkdir(parents=True)
        asset = f"phobos-v{version}-{profile}"
        payload = (profile + "\n").encode()
        (directory / asset).write_bytes(payload)
        checksum = hashlib.sha256(payload).hexdigest()
        (directory / "SHA256SUMS").write_text(f"{checksum}  {asset}\n")
        (directory / "profiles.tsv").write_text(
            "profile\ttarget\tcpu\tc_softfp\tasset\n"
            f"{profile}\tfixture-target\tfixture-cpu\tfalse\t{asset}\n"
        )
        (directory / "buildinfo.txt").write_text(
            f"zig_version=0.17.1\nsource_date_epoch=0\nprofile={profile}\n"
        )
    return root, source


def test_assemble_copies_every_asset_and_combines_manifests(tmp_path: Path) -> None:
    root, source = fixture_artifacts(tmp_path)
    output = tmp_path / "output"
    prepare.assemble(root, source, output, "maci0/phobos")
    assert len((output / "SHA256SUMS").read_text().splitlines()) == 17
    assert len((output / "profiles.tsv").read_text().splitlines()) == 9
    version = prepare.package_version(root)
    assert (output / f"phobos-v{version}-armv7-soft").read_bytes() == b"armv7-soft\n"
    assert (output / f"phobos-v{version}-ad5x-mipsel").read_bytes() == b"ad5x-mipsel\n"
    assert (
        f"https://github.com/maci0/phobos/blob/v{version}/"
        in (output / "release-notes.md").read_text()
    )
    buildinfo = (output / "buildinfo.txt").read_text()
    assert "[armv7-soft]\nzig_version=0.17.1" in buildinfo
    assert "profile=cortex-a7-hardfp" in buildinfo
    sbom = json.loads((output / "sbom.cdx.json").read_text())
    assert sbom["bomFormat"] == "CycloneDX"
    assert sbom["specVersion"] == "1.5"
    assert sbom["metadata"]["component"]["bom-ref"] == (
        "pkg:github/maci0/phobos@v" + version
    )
    names = {c["name"] for c in sbom["components"]}
    assert "phobos" in names
    assert "sqlite3" in names
    assert "zig-stdlib-musl" in names
    zig = next(c for c in sbom["components"] if c["name"] == "zig-stdlib-musl")
    assert zig["version"] == "0.17.1"
    assert zig["licenses"][0]["license"]["id"] == "MIT"
    assert zig["bom-ref"] in sbom["dependencies"][0]["dependsOn"]
    notice_path = output / f"phobos-v{version}-LICENSE.txt"
    assert notice_path.is_file()
    assert notice_path.read_bytes().startswith(
        (root / "LICENSE").read_bytes()
        + b"\n\n"
        + (root / "NOTICE").read_bytes()
        + b"Third-party notices"
    )
    assert b"SPDX-License-Identifier: GPL-3.0-only" in (root / "LICENSE").read_bytes()
    with pytest.raises(ValueError, match="invalid repository name"):
        prepare.sbom_document(root, version, {}, "../bad")
    sqlite = next(c for c in sbom["components"] if c["name"] == "sqlite3")
    assert sqlite["version"] == prepare.sqlite_version_and_hash(root)[0]
    hashes = {
        line.split()[1]: line.split()[0]
        for line in (output / "SHA256SUMS").read_text().splitlines()
    }
    for name, digest in hashes.items():
        entry = next(c for c in sbom["components"] if c["name"] == name)
        assert entry["hashes"][0]["content"] == digest


def test_assemble_rejects_corrupt_or_missing_artifacts(tmp_path: Path) -> None:
    root, source = fixture_artifacts(tmp_path)
    checksum = source / "release-armv7-soft/SHA256SUMS"
    checksum.write_text("0" * 64 + "  wrong-name\n")
    with pytest.raises(ValueError, match="checksum mismatch"):
        prepare.assemble(root, source, tmp_path / "corrupt", "maci0/phobos")
    checksum.unlink()
    with pytest.raises(FileNotFoundError):
        prepare.assemble(root, source, tmp_path / "missing", "maci0/phobos")


@pytest.mark.parametrize(
    "asset", ["../escape", "phobos-v0.0.0-wrong", "file with spaces"]
)
def test_assemble_rejects_wrong_version_and_unsafe_names(
    tmp_path: Path, asset: str
) -> None:
    root, source = fixture_artifacts(tmp_path)
    metadata = source / "release-armv7-soft/profiles.tsv"
    lines = metadata.read_text().splitlines()
    fields = lines[1].split("\t")
    fields[-1] = asset
    metadata.write_text(lines[0] + "\n" + "\t".join(fields) + "\n")
    with pytest.raises(ValueError, match="invalid or duplicate asset"):
        prepare.assemble(root, source, tmp_path / "output", "maci0/phobos")


def test_assemble_refuses_old_output_and_wrong_profile(tmp_path: Path) -> None:
    root, source = fixture_artifacts(tmp_path)
    output = tmp_path / "output"
    output.mkdir()
    (output / "old").write_text("keep")
    with pytest.raises(ValueError, match="must be empty"):
        prepare.assemble(root, source, output, "maci0/phobos")
    assert (output / "old").read_text() == "keep"
    metadata = source / "release-armv7-soft/profiles.tsv"
    metadata.write_text(metadata.read_text().replace("armv7-soft\t", "wrong\t"))
    with pytest.raises(ValueError, match="incorrect profile metadata"):
        prepare.assemble(root, source, tmp_path / "wrong", "maci0/phobos")


def test_assemble_refuses_output_outside_scratch(tmp_path: Path) -> None:
    root, source = fixture_artifacts(tmp_path)
    with pytest.raises(ValueError, match=r"inside project .scratch"):
        prepare.assemble(root, source, root / "release-outside-scratch", "maci0/phobos")


def test_root_and_version_validation(tmp_path: Path) -> None:
    with pytest.raises(ValueError, match="not found"):
        prepare.project_root(Path("/nonexistent-phobos-root"))
    manifest = tmp_path / "build.zig.zon"
    manifest.write_text('.{ .version = "invalid" }')
    with pytest.raises(ValueError, match="stable package version"):
        prepare.package_version(tmp_path)
    manifest.write_text('.version = "1.2.3",\n')
    assert prepare.package_version(tmp_path) == "1.2.3"
    assert prepare.project_root(tmp_path / "nested/file") == tmp_path


def test_current_version_notes_and_readme_agree() -> None:
    root = prepare.project_root(Path(__file__).resolve())
    version = prepare.package_version(root)
    # release_notes raises an error if the notes are missing or if a relative
    # link points to nothing. So a new version without notes fails here.
    notes = prepare.release_notes(root, version, "maci0/phobos")
    assert notes.startswith(f"# phobos v{version}")
    readme = (root / "README.md").read_text()
    assert f"[v{version}](docs/releases/v{version}.md)" in readme
    assert f"phobos-v{version}-" in readme
    # Every example in the README must have the current version. With an old
    # version in a URL or a path on the printer, the download would fail or an
    # old program would run.
    stale = re.findall(r"phobos-v\d+\.\d+\.\d+", readme)
    assert stale, "README must carry a versioned install example"
    assert all(s == f"phobos-v{version}" for s in stale), stale
    urls = re.findall(r"releases/download/(v\d+\.\d+\.\d+)/", readme)
    assert urls, "README must carry a versioned download URL"
    assert all(u == f"v{version}" for u in urls), urls
    todo = (root / "TODO.md").read_text()
    assert f"[v{version}](docs/releases/v{version}.md)" in todo


def test_current_notes_commit_count_matches_history() -> None:
    # The notes of the next release say "N commits since v<previous>". Once this
    # stayed at 62 while there were 99 commits, and the notes did not mention the
    # breaking changes among the later ones. CI has the whole history
    # (fetch-depth 0). Without history, for example in a shallow export, this
    # test is skipped.
    root = prepare.project_root(Path(__file__).resolve())
    version = prepare.package_version(root)
    try:
        tags = subprocess.check_output(
            ["git", "-C", str(root), "tag", "--list", "v*"],
            text=True,
            stderr=subprocess.DEVNULL,
        ).splitlines()
    except (OSError, subprocess.CalledProcessError):
        pytest.skip("git history unavailable")
    prev = sorted(
        (t for t in tags if t != f"v{version}"),
        key=lambda t: [int(p) if p.isdigit() else p for p in t.lstrip("v").split(".")],
    )
    if not prev:
        pytest.skip("no previous release tag in history")
    previous = prev[-1]
    # Published notes count up to their tag, and notes in preparation up to HEAD.
    release = f"v{version}"
    tip = release if release in tags else "HEAD"
    try:
        count = len(
            subprocess.check_output(
                ["git", "-C", str(root), "log", "--oneline", f"{previous}..{tip}"],
                text=True,
                stderr=subprocess.DEVNULL,
            )
            .strip()
            .splitlines()
        )
    except (OSError, subprocess.CalledProcessError):
        pytest.skip("git history unavailable")
    notes = (root / f"docs/releases/v{version}.md").read_text()
    match = re.search(r"(\d+) commits since v[\d.]+", notes)
    assert match is not None, "current notes must state the commit count"
    # The notes are written before the release commit exists, so the history can
    # have one commit more.
    claimed = int(match.group(1))
    assert count - claimed in (0, 1), (
        f"notes claim {claimed} commits since {previous}, "
        f"history has {count}; refresh the count (and notes) before tagging"
    )


def test_notes_reject_invalid_repository_and_missing_target(tmp_path: Path) -> None:
    root = prepare.project_root(Path(__file__).resolve())
    with pytest.raises(ValueError, match="repository name"):
        prepare.release_notes(root, "0.2.1", "../bad")
    notes = tmp_path / "docs/releases/v1.2.3.md"
    notes.parent.mkdir(parents=True)
    notes.write_text("[missing](../../missing.md)\n")
    with pytest.raises(ValueError, match="target is missing"):
        prepare.release_notes(tmp_path, "1.2.3", "maci0/phobos")


def test_zip_package_is_deterministic_executable_and_moonraker_compatible(
    tmp_path: Path,
) -> None:
    root = prepare.project_root(Path(__file__).resolve())
    version = prepare.package_version(root)
    binary = tmp_path / f"phobos-v{version}-arm-linux-musleabihf"
    binary.write_bytes(b"verified source-build fixture")
    first = tmp_path / "first"
    second = tmp_path / "second"
    first.mkdir()
    second.mkdir()
    a = prepare.package_zip(root, binary, first, version, "maci0/phobos")
    b = prepare.package_zip(root, binary, second, version, "maci0/phobos")
    assert a.read_bytes() == b.read_bytes()
    with zipfile.ZipFile(a) as archive:
        assert archive.testzip() is None
        assert set(archive.namelist()) == {
            "phobos",
            "release_info.json",
            ".version",
            "LICENSE",
        }
        assert archive.read("phobos") == binary.read_bytes()
        assert (archive.getinfo("phobos").external_attr >> 16) & 0o777 == 0o755
        assert json.loads(archive.read("release_info.json")) == {
            "project_owner": "maci0",
            "project_name": "phobos",
            "version": f"v{version}",
            "asset_name": "phobos-arm-linux-musleabihf.zip",
        }
        assert archive.read(".version") == f"v{version}\n".encode()
        license_bytes = archive.read("LICENSE")
        assert license_bytes.startswith(
            (root / "LICENSE").read_bytes()
            + b"\n\n"
            + (root / "NOTICE").read_bytes()
            + b"Third-party notices"
        )
        assert b"Third-party notices" in license_bytes
        assert b"SQLite amalgamation" in license_bytes
        assert b"May you do good and not evil" in license_bytes
        assert prepare.sqlite_version_and_hash(root)[1].encode() in license_bytes
    with pytest.raises(FileExistsError):
        prepare.package_zip(root, binary, first, version, "maci0/phobos")


def test_workflow_actions_are_sha_pinned_and_release_assets_attested() -> None:
    # Every action from others must be pinned to a full commit SHA. A tag such as
    # @vN can be moved to other code, which would then run in CI without review
    # (the publish job has contents:write).
    # Every file on the `gh release create` line must also be in the list for the
    # attestation. Otherwise it would be published without one.
    root = prepare.project_root(Path(__file__).resolve())
    workflow = (root / ".github/workflows/ci.yml").read_text()
    setup = (root / ".github/actions/setup/action.yml").read_text()
    for text in (workflow, setup):
        for ref in re.findall(r"uses:\s*(\S+)", text):
            if ref.startswith("./"):
                continue  # an action in this repository
            name, _, pin = ref.partition("@")
            assert re.fullmatch(
                r"[0-9a-f]{40}", pin
            ), f"action {name} is not pinned to a full commit SHA: {ref}"
    create = next(line for line in workflow.splitlines() if "gh release create" in line)
    shipped = set(re.findall(r"\.scratch/bundle/(\S+)", create))
    subjects = set(
        re.findall(
            r"\.scratch/bundle/(\S+)",
            workflow.split("subject-path: |", 1)[1],
        )
    )
    assert (
        shipped <= subjects
    ), f"release assets shipped unattested: {sorted(shipped - subjects)}"
    # The license notice (phobos-v<version>-LICENSE.txt) is published through the
    # pattern phobos-*. For the attestation it also has its own pattern,
    # phobos-*-LICENSE.txt. Both must be there, so that the notice stays attested
    # if phobos-* is changed.
    assert "phobos-*" in shipped
    assert "phobos-*" in subjects
    assert "phobos-*-LICENSE.txt" in subjects
