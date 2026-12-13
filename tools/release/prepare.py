"""Assemble verified per-profile artifacts and render versioned release notes."""

from __future__ import annotations

import argparse
import csv
import hashlib
import json
import os
import re
import shutil
import stat
import subprocess
import zipfile
from datetime import UTC, datetime
from pathlib import Path


def _epoch() -> int:
    """SOURCE_DATE_EPOCH if set (validated), else 0.

    Unset means a fixed epoch (not HEAD time) so two prepare runs
    from different checkouts/times produce byte-identical bundles
    and identical file mtimes; CI sets it via build-release.sh.
    """
    raw = os.environ.get("SOURCE_DATE_EPOCH")
    if raw is None or raw == "":
        return 0
    if not raw.isdigit():
        raise ValueError(
            f"SOURCE_DATE_EPOCH must be a non-negative integer (got {raw!r})"
        )
    return int(raw)


def _zip_datetime(epoch: int) -> tuple[int, int, int, int, int, int]:
    # ZIP stores local time with 2-second granularity, range 1980-2107;
    # clamp the epoch into range so an out-of-range value cannot fail.
    clamped = min(max(epoch, 0), 4102444799)  # 2099-12-31T23:59:59Z
    dt = datetime.fromtimestamp(clamped, tz=UTC)
    if dt.year < 1980:
        return (1980, 1, 1, 0, 0, 0)
    return (dt.year, dt.month, dt.day, dt.hour, dt.minute, dt.second - dt.second % 2)


def _normalize_mtime(path: Path, epoch: int) -> None:
    os.utime(path, (epoch, epoch))


def project_root(start: Path) -> Path:
    for candidate in (start, *start.parents):
        if (candidate / "build.zig.zon").is_file():
            return candidate
    raise ValueError("build.zig.zon not found")


def package_version(root: Path) -> str:
    match = re.search(
        r'^\s*\.version\s*=\s*"([0-9]+\.[0-9]+\.[0-9]+)"',
        (root / "build.zig.zon").read_text(encoding="utf-8"),
        re.MULTILINE,
    )
    if match is None:
        raise ValueError("a stable package version is required")
    return match[1]


def release_notes(root: Path, version: str, repository: str) -> str:
    if not re.fullmatch(r"[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+", repository) or any(
        part in (".", "..") for part in repository.split("/")
    ):
        raise ValueError("invalid repository name")
    notes = root / f"docs/releases/v{version}.md"

    def absolute_link(match: re.Match[str]) -> str:
        target = match[1]
        if "://" in target or target.startswith("#"):
            return match[0]
        path, separator, fragment = target.partition("#")
        resolved = (notes.parent / path).resolve()
        if not resolved.is_file():
            raise ValueError(f"release note target is missing: {path}")
        relative = resolved.relative_to(root.resolve()).as_posix()
        return f"](https://github.com/{repository}/blob/v{version}/{relative}{separator}{fragment})"

    return re.sub(r"\]\(([^)]+)\)", absolute_link, notes.read_text(encoding="utf-8"))


def package_zip(
    root: Path, binary: Path, output: Path, version: str, repository: str
) -> Path:
    """Wrap an already verified source-build artifact for Moonraker's ZIP updater."""
    if not re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+", version):
        raise ValueError("invalid package version")
    if not re.fullmatch(r"[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+", repository) or any(
        part in (".", "..") for part in repository.split("/")
    ):
        raise ValueError("invalid repository name")
    if not re.fullmatch(rf"phobos-v{re.escape(version)}-[A-Za-z0-9_.+-]+", binary.name):
        raise ValueError("invalid binary asset name")
    owner, project = repository.split("/")
    name = "phobos-" + binary.name.removeprefix(f"phobos-v{version}-") + ".zip"
    metadata = {
        "project_owner": owner,
        "project_name": project,
        "version": "v" + version,
        "asset_name": name,
    }
    destination = output / name
    entries = {
        "phobos": (binary.read_bytes(), 0o755),
        "release_info.json": ((json.dumps(metadata, indent=2) + "\n").encode(), 0o644),
        ".version": (("v" + version + "\n").encode(), 0o644),
        "LICENSE": (sqlite_notice(root), 0o644),
    }
    epoch = _epoch()
    with zipfile.ZipFile(
        destination, "x", compression=zipfile.ZIP_DEFLATED, compresslevel=9
    ) as archive:
        for name, (content, mode) in entries.items():
            entry = zipfile.ZipInfo(name, date_time=_zip_datetime(epoch))
            entry.create_system = 3
            entry.external_attr = (stat.S_IFREG | mode) << 16
            entry.compress_type = zipfile.ZIP_DEFLATED
            archive.writestr(entry, content)
    destination.chmod(0o644)
    _normalize_mtime(destination, epoch)
    return destination


def sqlite_notice(root: Path) -> bytes:
    """LICENSE + third-party notices for the release ZIP.

    The ZIP must carry the GPL text and the SQLite public-domain
    blessing so consumers can trace the vendored grant without a
    checkout (the stripped binary alone carries neither).
    """
    sqlite_ver, sqlite_hash = sqlite_version_and_hash(root)
    notice = (
        b"Third-party notices\n"
        b"===================\n"
        b"\n"
        b"SQLite amalgamation " + sqlite_ver.encode() + b" (vendor/sqlite/)\n"
        b"SHA-256 (sqlite3.c): " + sqlite_hash.encode() + b"\n"
        b"License: public domain (SQLite authors' dedication; see sqlite3.h)\n"
        b"\n"
        b"The author disclaims copyright to this source code. In place of\n"
        b"a legal notice, here is a blessing:\n"
        b"\n"
        b"May you do good and not evil. May you find forgiveness for\n"
        b"yourself and forgive others. May you share freely, never taking\n"
        b"more than you give.\n"
        b"\n"
        b"This project is GPL-3.0-only; see LICENSE. SQLite's dedication is\n"
        b"compatible with distribution under those terms.\n"
    )
    root_notice = root / "NOTICE"
    notice_file = root_notice.read_bytes() if root_notice.is_file() else b""
    return (
        (root / "LICENSE").read_bytes()
        + b"\n\n"
        + notice_file
        + (b"\n" if notice_file and not notice_file.endswith(b"\n") else b"")
        + notice
    )


def sqlite_version_and_hash(root: Path) -> tuple[str, str]:
    header = (root / "vendor/sqlite/sqlite3.h").read_text(
        encoding="utf-8", errors="replace"
    )
    match = re.search(r'#define SQLITE_VERSION\s+"([^"]+)"', header)
    if match is None:
        raise ValueError("sqlite version not found in vendored header")
    expected = {}
    sums = (root / "vendor/sqlite/SHA256SUMS").read_text(encoding="utf-8")
    for line in sums.splitlines():
        parts = line.split()
        if len(parts) == 2:
            expected[parts[1]] = parts[0]
    if "sqlite3.c" not in expected:
        raise ValueError("sqlite3.c checksum not found in SHA256SUMS")
    # The SBOM/notice hash below must describe the bytes actually
    # compiled, not merely the recorded pin: verify both vendored
    # files against SHA256SUMS before trusting either. scripts/
    # build-release.sh performs the same check before compiling.
    for name, want in expected.items():
        if name not in ("sqlite3.c", "sqlite3.h"):
            raise ValueError(f"unexpected entry in SHA256SUMS: {name}")
        with (root / "vendor/sqlite" / name).open("rb") as stream:
            actual = hashlib.file_digest(stream, "sha256").hexdigest()
        if actual != want:
            raise ValueError(
                f"vendored sqlite checksum mismatch: {name} "
                f"(SHA256SUMS {want}, actual {actual})"
            )
    return match.group(1), expected["sqlite3.c"]


def zig_toolchain_version(root: Path) -> str:
    match = re.search(
        r"^\s*\.minimum_zig_version\s*=\s*\"([^\"]+)\"",
        (root / "build.zig.zon").read_text(encoding="utf-8"),
        re.MULTILINE,
    )
    if match is None:
        raise ValueError("zig toolchain version not found in build.zig.zon")
    return match.group(1)


def sbom_document(
    root: Path,
    version: str,
    asset_hashes: dict[str, str],
    repository: str = "maci0/phobos",
) -> dict:
    """Deterministic CycloneDX 1.5 SBOM for the shipped binary.

    Components: the phobos binary itself, its only vendored
    third-party code (SQLite amalgamation; public-domain dedication in
    sqlite3.h), and the pinned Zig toolchain whose stdlib/musl libc is
    linked into every static binary (see scripts/setup-ci-zig.sh).
    One file entry per release asset lets scanners match SBOM entries
    to release files by hash.
    """
    if not re.fullmatch(r"[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+", repository) or any(
        part in (".", "..") for part in repository.split("/")
    ):
        raise ValueError("invalid repository name")
    sqlite_ver, sqlite_hash = sqlite_version_and_hash(root)
    app = {
        "type": "application",
        "bom-ref": f"pkg:github/{repository}@v" + version,
        "name": "phobos",
        "version": version,
        "licenses": [{"license": {"id": "GPL-3.0-only"}}],
    }
    sqlite = {
        "type": "library",
        "bom-ref": f"pkg:generic/sqlite@{sqlite_ver}",
        "name": "sqlite3",
        "version": sqlite_ver,
        "licenses": [{"expression": "LicenseRef-Public-Domain"}],
        "hashes": [{"alg": "SHA-256", "content": sqlite_hash}],
        "externalReferences": [
            {"type": "distribution", "url": "https://www.sqlite.org/download.html"}
        ],
    }
    zig_ver = zig_toolchain_version(root)
    zig = {
        "type": "library",
        "bom-ref": f"pkg:generic/zig-stdlib@{zig_ver}",
        "name": "zig-stdlib-musl",
        "version": zig_ver,
        "licenses": [{"license": {"id": "MIT"}}],
        "externalReferences": [
            {"type": "distribution", "url": "https://ziglang.org/download/"},
            {"type": "vcs", "url": "https://codeberg.org/ziglang/zig"},
        ],
    }
    files = [
        {
            "type": "file",
            "bom-ref": f"file:{name}",
            "name": name,
            "hashes": [{"alg": "SHA-256", "content": asset_hashes[name]}],
        }
        for name in sorted(asset_hashes)
    ]
    return {
        "bomFormat": "CycloneDX",
        "specVersion": "1.5",
        "version": 1,
        "metadata": {
            "timestamp": "1970-01-01T00:00:00Z",
            "tools": [
                {
                    "vendor": "phobos",
                    "name": "tools/release/prepare.py",
                    "version": version,
                }
            ],
            "component": app,
        },
        "components": [app, sqlite, zig, *files],
        "dependencies": [
            {"ref": app["bom-ref"], "dependsOn": [sqlite["bom-ref"], zig["bom-ref"]]}
        ],
    }


def assemble(root: Path, source: Path, output: Path, repository: str) -> None:
    epoch = _epoch()
    if not output.resolve().is_relative_to((root / ".scratch").resolve()):
        raise ValueError("output must be inside project .scratch")
    version = package_version(root)
    notes = release_notes(root, version, repository)
    # The existing build helper owns the profile list; no shell command is constructed.
    profiles = subprocess.check_output(
        [str(root / "scripts/build-release.sh"), "--list"], text=True
    ).splitlines()
    if not profiles or len(profiles) != len(set(profiles)):
        raise ValueError("invalid build profile list")
    output.mkdir(parents=True, exist_ok=True)
    if any(output.iterdir()):
        raise ValueError("output must be empty")
    checksums = []
    metadata = []
    buildinfo_sections = []
    asset_hashes: dict[str, str] = {}
    seen = set()
    for profile in profiles:
        directory = source / f"release-{profile}"
        with (directory / "profiles.tsv").open(encoding="utf-8") as stream:
            entries = list(csv.DictReader(stream, delimiter="\t"))
        if len(entries) != 1 or entries[0].get("profile") != profile:
            raise ValueError(f"incorrect profile metadata: {profile}")
        entry = entries[0]
        asset = entry["asset"]
        if (
            not re.fullmatch(rf"phobos-v{re.escape(version)}-[A-Za-z0-9_.+-]+", asset)
            or asset in seen
        ):
            raise ValueError(f"invalid or duplicate asset: {asset}")
        seen.add(asset)
        match = re.fullmatch(
            r"([0-9a-f]{64})  " + re.escape(asset) + r"\n?",
            (directory / "SHA256SUMS").read_text(encoding="utf-8"),
        )
        with (directory / asset).open("rb") as stream:
            actual = hashlib.file_digest(stream, "sha256").hexdigest()
        if match is None or match[1] != actual:
            raise ValueError(f"asset checksum mismatch: {profile}")
        buildinfo_path = directory / "buildinfo.txt"
        if not buildinfo_path.is_file():
            raise ValueError(f"missing buildinfo.txt: {profile}")
        buildinfo_sections.append(
            f"[{profile}]\n{buildinfo_path.read_text(encoding='utf-8').rstrip()}\n"
        )
        shutil.copyfile(directory / asset, output / asset)
        (output / asset).chmod(0o755)
        _normalize_mtime(output / asset, epoch)
        checksums.append(f"{actual}  {asset}\n")
        asset_hashes[asset] = actual
        zipped = package_zip(root, output / asset, output, version, repository)
        with zipped.open("rb") as stream:
            zipped_hash = hashlib.file_digest(stream, "sha256").hexdigest()
        checksums.append(f"{zipped_hash}  {zipped.name}\n")
        asset_hashes[zipped.name] = zipped_hash
        metadata.append(entry)
    # Bare binaries ship without the ZIP's LICENSE+SQLite notice; carry the
    # same notice as a top-level asset so the grant stays traceable
    # alongside them (and inside SHA256SUMS/SBOM like every other asset).
    notice = output / f"phobos-v{version}-LICENSE.txt"
    notice.write_bytes(sqlite_notice(root))
    notice.chmod(0o644)
    _normalize_mtime(notice, epoch)
    with notice.open("rb") as stream:
        notice_hash = hashlib.file_digest(stream, "sha256").hexdigest()
    checksums.append(f"{notice_hash}  {notice.name}\n")
    asset_hashes[notice.name] = notice_hash
    # newline="": text mode would translate LF to CRLF on Windows,
    # changing the release bytes (and SHA256SUMS hashes) per host.
    (output / "SHA256SUMS").write_text("".join(checksums), encoding="utf-8", newline="")
    with (output / "profiles.tsv").open("w", encoding="utf-8", newline="") as stream:
        writer = csv.DictWriter(
            stream,
            fieldnames=["profile", "target", "cpu", "c_softfp", "asset"],
            delimiter="\t",
            lineterminator="\n",
        )
        writer.writeheader()
        writer.writerows(metadata)
    sbom = sbom_document(root, version, asset_hashes, repository)
    (output / "buildinfo.txt").write_text(
        "\n".join(buildinfo_sections) + "\n", encoding="utf-8", newline=""
    )
    (output / "release-notes.md").write_text(notes, encoding="utf-8", newline="")
    (output / "sbom.cdx.json").write_text(
        json.dumps(sbom, indent=2, sort_keys=True) + "\n", encoding="utf-8", newline=""
    )
    for name in (
        "SHA256SUMS",
        "profiles.tsv",
        "buildinfo.txt",
        "release-notes.md",
        "sbom.cdx.json",
    ):
        p = output / name
        p.chmod(0o644)
        _normalize_mtime(p, epoch)


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--input", type=Path, required=True)
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--repository", default="maci0/phobos")
    args = parser.parse_args()
    assemble(
        project_root(Path(__file__).resolve()), args.input, args.output, args.repository
    )


if __name__ == "__main__":
    main()
