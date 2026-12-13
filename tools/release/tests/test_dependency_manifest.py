"""Dependency-manifest hygiene gates (supply-chain review).

Pins the properties the audit verified by hand so they cannot
silently regress: every direct Python dependency is an exact pin,
uv resolves against the single named PyPI index (no fallthrough to
an ambient or extra index), the committed lockfile carries a hash
for every registry package, and no executable script invokes uv
without --locked/--frozen (a bare `uv run` would re-resolve against
whatever the ambient environment offers, bypassing the lock).
Also pins the non-PyPI copies of the same pins -- the Zig toolchain
fetcher against build.zig.zon, the uv fetcher against the CI setup
action and check.sh, the exact apt pins in ci.yml against the
local version gates in check.sh/test.sh, and the Python patch
version -- plus the fetchers' HTTPS-only curl and verify-before-
extract ordering, so a one-sided bump or a dropped checksum check
fails here instead of silently changing what CI runs.
"""

from __future__ import annotations

import re
import tomllib
from pathlib import Path

from tools.release import prepare


def _root() -> Path:
    return prepare.project_root(Path(__file__).resolve())


def _text(rel: str) -> str:
    return (_root() / rel).read_text(encoding="utf-8")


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
    for base in ("scripts", "tools", "conformance", ".github", "examples"):
        for path in sorted((root / base).rglob("*")):
            if not path.is_file() or path.suffix not in (".sh", ".py", ".yml"):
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


def test_zig_fetcher_matches_zon_pin() -> None:
    zon = _text("build.zig.zon")
    match = re.search(r'minimum_zig_version\s*=\s*"([^"]+)"', zon)
    assert match is not None, "build.zig.zon must pin minimum_zig_version"
    zigver = match.group(1)
    fetcher = _text("scripts/setup-ci-zig.sh")
    # Every semver literal in the fetcher is the pinned compiler; a
    # bump that updates build.zig.zon but not the fetcher (or the
    # reverse) would fetch a compiler the binary cannot build with.
    assert set(re.findall(r"(?<![0-9a-fA-F])\d+\.\d+\.\d+(?![0-9])", fetcher)) == {
        zigver
    }
    assert f"https://ziglang.org/download/{zigver}/" in fetcher
    assert prepare.zig_toolchain_version(_root()) == zigver


def test_uv_version_agrees_across_fetcher_action_and_check() -> None:
    fetcher = _text("scripts/setup-ci-uv.sh")
    match = re.search(r"^version=(\S+)$", fetcher, re.MULTILINE)
    assert match is not None, "setup-ci-uv.sh must pin version="
    uvver = match.group(1)
    action = _text(".github/actions/setup/action.yml")
    assert (
        re.search(r"version: '" + re.escape(uvver) + r"'", action) is not None
    ), f"setup action uv version drifted from scripts/setup-ci-uv.sh ({uvver})"
    assert f"uv {uvver} " in _text(
        "scripts/check.sh"
    ), "check.sh uv gate drifted from scripts/setup-ci-uv.sh"


def test_vegeta_version_agrees_across_fetcher_and_check() -> None:
    fetcher = _text("scripts/install-vegeta.sh")
    match = re.search(r"^version=(\S+)$", fetcher, re.MULTILINE)
    assert match is not None, "install-vegeta.sh must pin version="
    assert f"v{match.group(1)}" in _text(
        "scripts/check.sh"
    ), "check.sh Vegeta gate drifted from scripts/install-vegeta.sh"


def test_python_patch_version_agrees_across_all_files() -> None:
    patch = _text(".python-version").strip()
    assert patch
    assert (
        re.search(
            r"python-version: '" + re.escape(patch) + r"'",
            _text(".github/actions/setup/action.yml"),
        )
        is not None
    ), ".github/actions/setup python-version drifted from .python-version"
    assert 'requires-python = ">=3.12,<3.13"' in _text("pyproject.toml")


def test_ci_apt_pins_match_local_version_gates() -> None:
    ci = _text(".github/workflows/ci.yml")
    apt = dict(
        re.findall(r"\b(ripgrep|shellcheck|jq|openssl|socat|ffmpeg)=([^\s\\]+)", ci)
    )
    assert set(apt) == {
        "ripgrep",
        "shellcheck",
        "jq",
        "openssl",
        "socat",
        "ffmpeg",
    }, apt
    for pin in apt.values():
        assert re.search(r"\d", pin), pin  # every apt line is an exact version
    check = _text("scripts/check.sh")
    test = _text("scripts/test.sh")
    # Local gates carry only the upstream part of the apt pin (apt
    # adds the distro revision; --version omits it).
    assert f"ripgrep {apt['ripgrep'].removesuffix('-1')}" in check
    assert re.search(
        r'shellcheck_version" == "'
        + re.escape(apt["shellcheck"].removesuffix("-1"))
        + r'"',
        check,
    )
    assert "jq-1.7" in check
    assert apt["jq"].startswith("1.7.")
    assert re.search(
        r"OpenSSL\\ " + re.escape(apt["openssl"].split("-")[0]) + r"\\ ", test
    )
    socat_gate = r'"\$socat_version" == ' + re.escape(apt["socat"].split("-")[0]) + " "
    assert re.search(socat_gate, test)
    assert re.search(
        r"ffmpeg\\ version\\ " + re.escape(apt["ffmpeg"].split(":", 1)[-1]) + r"\\ ",
        test,
    )


def test_toolchain_fetchers_verify_hash_before_extract() -> None:
    for rel in (
        "scripts/setup-ci-zig.sh",
        "scripts/setup-ci-uv.sh",
        "scripts/install-vegeta.sh",
    ):
        text = _text(rel)
        assert text.count("checksum=") == 4, f"{rel}: one pin per host/arch"
        assert text.count("--proto '=https'") == 1, f"{rel}: curl must be HTTPS-only"
        assert (
            text.count("--proto-redir '=https'") == 1
        ), f"{rel}: curl redirects must stay HTTPS-only"
        for flag in ("--tlsv1.3", "--connect-timeout", "--max-time", "--fail"):
            assert flag in text, f"{rel}: curl missing {flag}"
        verify = text.find("| sha256_check")
        extract = re.search(r"^\s+tar\b", text, re.MULTILINE)
        assert verify >= 0, f"{rel}: no checksum verify"
        assert extract is not None, f"{rel}: no tar extract"
        assert verify < extract.start(), f"{rel}: archive extracted before verify"
