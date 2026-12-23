"""Behavior of repository shell scripts on hosts and paths CI does not cover."""

from __future__ import annotations

import os
import shutil
import subprocess
from pathlib import Path

import pytest

from tools.release import prepare

ROOT = prepare.project_root(Path(__file__).resolve())


def _command(path: Path, text: str) -> None:
    path.write_text("#!/bin/sh\n" + text)
    path.chmod(0o755)


def test_test_script_prints_help_without_a_toolchain(tmp_path: Path) -> None:
    for name in ("bash", "cat", "dirname", "mkdir"):
        found = shutil.which(name)
        assert found is not None
        (tmp_path / name).symlink_to(found)
    result = subprocess.run(
        [str(tmp_path / "bash"), str(ROOT / "scripts/test.sh"), "--help"],
        env={"PATH": str(tmp_path), "XDG_CACHE_HOME": str(tmp_path / "cache")},
        capture_output=True,
        text=True,
        timeout=10,
        check=False,
    )
    assert result.returncode == 0, result.stderr
    assert result.stdout.startswith("Usage: scripts/test.sh")


@pytest.mark.skipif(shutil.which("shasum") is None, reason="requires shasum")
@pytest.mark.parametrize("script", ["scripts/build-release.sh", "scripts/check.sh"])
def test_shasum_fallback_checks_the_named_file(tmp_path: Path, script: str) -> None:
    lines = (ROOT / script).read_text().splitlines()
    (define,) = [
        line for line in lines if "sha256_check()" in line and "shasum" in line
    ]
    (tmp_path / "asset").write_text("content")
    sums = subprocess.check_output(["shasum", "-a", "256", "asset"], cwd=tmp_path)
    (tmp_path / "SHA256SUMS").write_bytes(sums)
    for content, status in (("content", 0), ("changed", 1)):
        (tmp_path / "asset").write_text(content)
        result = subprocess.run(
            ["bash", "-c", f"{define}\nsha256_check SHA256SUMS"],
            cwd=tmp_path,
            stdin=subprocess.DEVNULL,
            capture_output=True,
            text=True,
            timeout=10,
            check=False,
        )
        assert result.returncode == status, result.stderr


def test_interrupted_comparison_leaves_no_captures(tmp_path: Path) -> None:
    commands = tmp_path / "bin"
    commands.mkdir()
    _command(commands / "vegeta", 'kill -TERM "$PPID"\n')
    captures = tmp_path / "tmp"
    captures.mkdir()
    result = subprocess.run(
        [
            "sh",
            str(ROOT / "tools/perf_harness/compare.sh"),
            "127.0.0.1:1",
            "a-ReleaseFast",
            "127.0.0.1:2",
            "b-ReleaseFast",
        ],
        env={
            **os.environ,
            "PATH": f"{commands}:{os.environ['PATH']}",
            "TMPDIR": str(captures),
        },
        capture_output=True,
        timeout=10,
        check=False,
    )
    assert result.returncode != 0
    assert list(captures.iterdir()) == []
