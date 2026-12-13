"""Dependency-manifest hygiene gates (supply-chain review).

Pins the properties the audit verified by hand so they cannot
silently regress: every direct Python dependency is an exact pin,
uv resolves against the single named PyPI index (no fallthrough to
an ambient or extra index), the committed lockfile carries a hash
for every registry package, and no executable script invokes uv
without --locked/--frozen (a bare `uv run` would re-resolve against
whatever the ambient environment offers, bypassing the lock).
"""

from __future__ import annotations

import re
import tomllib
from pathlib import Path

from tools.release import prepare


def _root() -> Path:
    return prepare.project_root(Path(__file__).resolve())


def test_direct_dependencies_are_exactly_pinned() -> None:
    manifest = tomllib.loads((_root() / "pyproject.toml").read_text())
    dev = manifest["dependency-groups"]["dev"]
    assert dev, "dev dependency group must not be empty"
    for pin in dev:
        assert "==" in pin, f"dependency must be exactly pinned: {pin}"
        assert not any(
            op in pin for op in ("~=", ">=", "<=", "!=", "==*", ";")
        ), f"floating or marker-bearing pin: {pin}"


def test_uv_resolves_against_single_named_pypi_index() -> None:
    manifest = tomllib.loads((_root() / "pyproject.toml").read_text())
    indexes = manifest["tool"]["uv"]["index"]
    assert len(indexes) == 1, indexes
    assert indexes[0]["url"] == "https://pypi.org/simple"
    assert indexes[0].get("default") is True


def test_lockfile_hashes_every_registry_package() -> None:
    text = (_root() / "uv.lock").read_text()
    blocks = text.split("[[package]]")[1:]
    assert blocks
    for block in blocks:
        name = re.search(r'name = "([^"]+)"', block)
        assert name is not None
        if "source = { registry =" not in block:
            continue  # the root package itself is not fetched
        assert (
            'hash = "sha256:' in block
        ), f"uv.lock package {name.group(1)} has no sha256 hash"


def test_no_bare_uv_invocation_in_executable_scripts() -> None:
    root = _root()
    offenders: list[str] = []
    for base in ("scripts", "tools", "conformance"):
        for path in sorted((root / base).rglob("*")):
            if not path.is_file() or path.suffix not in (".sh", ".py"):
                continue
            for lineno, line in enumerate(
                path.read_text(errors="ignore").splitlines(), 1
            ):
                if not re.search(r"\buv (run|sync|pip|tool)\b", line):
                    continue
                if "--locked" in line or "--frozen" in line:
                    continue
                stripped = line.strip()
                if stripped.startswith("#") or "bare" in line:
                    continue  # comments warning about bare uv, not calls
                offenders.append(f"{path.relative_to(root)}:{lineno}:{stripped}")
    assert offenders == [], "bare uv invocation(s) bypass uv.lock:\n" + "\n".join(
        offenders
    )


def test_every_direct_dependency_is_used() -> None:
    # A declared-but-unused pin is pure supply-chain surface. Imports
    # may be dynamic (tree_sitter_cpp/typescript load via __import__
    # in tools/client_api_scanner/scan.py) or a CLI binary invoked by
    # scripts/check.sh (black/ruff/ty), so check both spellings.
    root = _root()
    manifest = tomllib.loads((root / "pyproject.toml").read_text())
    pins = [pin.split("==", 1)[0] for pin in manifest["dependency-groups"]["dev"]]
    corpus = ""
    for base in ("scripts", "tools", "conformance"):
        for path in (root / base).rglob("*"):
            if path.is_file() and path.suffix in (".sh", ".py"):
                corpus += path.read_text(errors="ignore") + "\n"
    for name in pins:
        module = name.replace("-", "_")
        patterns = (
            module,
            name,
            f"uv run --locked {name}",
            f"python -m {module}",
        )
        assert any(
            p in corpus for p in patterns
        ), f"dependency {name} is declared but never referenced"
