import json
import re
import subprocess
from dataclasses import replace
from html.parser import HTMLParser
from pathlib import Path
from urllib.parse import unquote, urljoin, urlsplit

import pytest

from tools.site import build

ORIGIN = "https://site.test"
HOME = f"{ORIGIN}/phobos/"
COVERAGE = "docs/api/API_COVERAGE.md"
LOADED_LINKS = {"stylesheet", "icon", "preload", "modulepreload", "apple-touch-icon"}


class Page(HTMLParser):
    """Collects what a page loads, what it links to, and the ids it has."""

    def __init__(self, path: Path) -> None:
        super().__init__()
        self.base = HOME + path.name
        self.ids: list[str] = []
        self.loads: list[str] = []
        self.links: list[str] = []
        self.inline = ""
        self._raw = False
        self.feed(path.read_text())
        self.loads += references(self.inline)

    def handle_starttag(self, tag: str, attrs: list[tuple[str, str | None]]) -> None:
        values = {name: value or "" for name, value in attrs}
        self._raw = tag in ("style", "script")
        self.inline += values.get("style", "") + "\n"
        if "id" in values:
            self.ids.append(values["id"])
        if tag == "base":
            self.base = urljoin(HOME, values["href"])
        elif tag in ("a", "use"):
            self.links.append(values.get("href", "#"))
        elif tag == "link" and LOADED_LINKS & set(values["rel"].split()):
            self.loads.append(values["href"])
        for name in ("src", "poster", "data", "action"):
            if name in values:
                self.loads.append(values[name])
        for candidate in values.get("srcset", "").split(","):
            self.loads += candidate.split()[:1]

    def handle_endtag(self, tag: str) -> None:
        if tag in ("style", "script"):
            self._raw = False

    def handle_data(self, data: str) -> None:
        if self._raw:
            self.inline += data


def references(code: str) -> list[str]:
    """Addresses that a style sheet or a script loads. Skips data: addresses."""
    found = re.findall(r"""url\(\s*(['"]?)(.*?)\1\s*\)""", code)
    found += re.findall(r"""(?m)^\s*import\b[^'"();]*(['"])([^'"]+)\1""", code)
    found += re.findall(r"""\bimport\(\s*(['"])([^'"]+)\1""", code)
    found += re.findall(r"""\b(?:fetch|new URL)\(\s*(['"])([^'"]+)\1""", code)
    return [address for _, address in found if not address.startswith("data:")]


def target(root: Path, address: str) -> Path:
    path = unquote(urlsplit(address).path).removeprefix("/phobos/")
    return root / (path or "index.html")


@pytest.fixture(scope="module")
def built(tmp_path_factory: pytest.TempPathFactory) -> Path:
    out = tmp_path_factory.mktemp("site") / "out"
    build.build(out)
    return out


@pytest.fixture(scope="module")
def pages(built: Path) -> dict[str, Page]:
    return {path.name: Page(path) for path in sorted(built.rglob("*.html"))}


@pytest.fixture(scope="module")
def baseline() -> dict[str, list[dict]]:
    return json.loads((build.ROOT / "api/api_surface.json").read_text())


def test_build_fills_every_field(built: Path) -> None:
    pages = list(built.rglob("*.html"))
    assert {"404.html", "api.html", "index.html"} <= {page.name for page in pages}
    for page in pages:
        assert not re.findall(r"\{\{.*?\}\}", page.read_text()), page.name
    assert not (built / build.PARTIALS).exists()


def test_unknown_field_fails() -> None:
    with pytest.raises(KeyError, match=r"page\.html: unknown field nothing"):
        build.fill("<p>{{ nothing }}</p>", {"version": "1"}, "page.html")


def test_partials_may_use_fields() -> None:
    values = {"footer": "phobos {{ version }}\n", "version": "1.2.3"}
    assert build.fill("<p>{{footer}}</p>", values, "x") == "<p>phobos 1.2.3</p>"


def test_build_replaces_the_previous_output(tmp_path: Path) -> None:
    out = tmp_path / "out"
    out.mkdir()
    (out / "stale.html").write_text("{{ nothing }}")
    build.build(out)
    assert not (out / "stale.html").exists()


def test_relative_links_and_fragments_exist(
    built: Path, pages: dict[str, Page]
) -> None:
    missing = []
    for name, page in pages.items():
        assert len(page.ids) == len(set(page.ids)), f"{name} repeats an id"
        for link in page.links:
            # A page with <base> resolves even "#x" against it.
            address = urljoin(page.base, link)
            if not address.startswith(ORIGIN):
                continue
            file = target(built, address)
            fragment = unquote(urlsplit(address).fragment)
            if not file.is_file() or (
                fragment and fragment not in pages[file.name].ids
            ):
                missing.append(f"{name}: {link}")
    assert not missing


def test_every_loaded_file_is_in_the_site(built: Path, pages: dict[str, Page]) -> None:
    loads = [(name, page.base, page.loads) for name, page in pages.items()]
    for file in [*built.rglob("*.css"), *built.rglob("*.js")]:
        name = file.relative_to(built).as_posix()
        loads.append((name, HOME + name, references(file.read_text())))
    assert any(found for name, _, found in loads if name == "base.css")
    wrong = []
    for name, base, addresses in loads:
        urls = [urljoin(base, address) for address in addresses]
        # moon.js names a directory and then the files in it.
        folders = [HOME, *(url for url in urls if url.endswith("/"))]
        for address, url in zip(addresses, urls, strict=True):
            if not url.startswith(HOME):
                wrong.append(f"{name}: loads from outside {address}")
                continue
            places = [url, *(urljoin(folder, address) for folder in folders)]
            if not any(target(built, place).exists() for place in places):
                wrong.append(f"{name}: no file {address}")
    assert not wrong


def test_not_found_page_works_at_any_depth(pages: dict[str, Page]) -> None:
    assert pages["404.html"].base == HOME


def test_version_is_the_one_in_the_package(built: Path) -> None:
    line = next(
        line
        for line in (build.ROOT / "build.zig.zon").read_text().splitlines()
        if line.strip().startswith(".version")
    )
    version = line.split('"')[1]
    assert build.version() == version
    assert version in (built / "index.html").read_text()


def test_api_page_has_every_call_of_the_baseline(
    baseline: dict[str, list[dict]], pages: dict[str, Page]
) -> None:
    calls = build.all_calls()
    ids = set(pages["api.html"].ids)
    assert {call.anchor for call in calls} <= ids

    # Listed calls that the baseline lacks have no source in Moonraker.
    ours = [call for call in calls if call.source]
    for kind, group in (
        ("notification", "notifications"),
        ("remote", "remote_methods"),
    ):
        listed = sorted(c.remote or c.method for c in ours if c.kind == kind)
        names = sorted(entry["name"] for entry in baseline[group])
        assert listed == [name for name in names if name != "<dynamic>"]

    fixed = [e for e in baseline["endpoints"] if e["path"] != "<dynamic>"]
    requests = [call for call in ours if call.kind == "request"]
    methods = [method for entry in fixed for method in entry["jsonrpc_methods"]]
    assert sorted(call.method for call in requests if call.method) == sorted(methods)
    assert {call.source for call in requests} == {entry["source"] for entry in fixed}
    assert len(baseline["endpoints"]) - len(fixed) == 2


def test_api_page_counts_match_its_rows(built: Path) -> None:
    text = (built / "api.html").read_text()
    calls = build.all_calls()
    assert len(re.findall(r'<details class="call ', text)) == len(calls)
    assert f"{len(calls)} calls" in text


def test_status_and_clients_come_from_the_coverage_tables() -> None:
    calls = {call.method: call for call in build.all_calls()}
    for method, clients in build.client_calls().items():
        if clients or method in calls:
            assert (calls[method].clients or ()) == clients, method
    coverage = build.tables(COVERAGE)
    for method, _, status, _ in coverage["JSON-RPC methods"]:
        assert calls[method].status == status.partition(" ")[2], method


def test_calls_beyond_the_baseline_are_listed() -> None:
    methods = {call.method for call in build.all_calls()}
    for method, kind in build.tables(COVERAGE)[build.BEYOND]:
        assert (method in methods) == ("clients cannot call it" not in kind), method


def test_notes_may_be_reworded(monkeypatch: pytest.MonkeyPatch) -> None:
    before = build.all_calls()
    original = build.tables

    def reworded(name: str) -> dict[str, list[list[str]]]:
        found = original(name)
        if name == COVERAGE:
            for section, rows in found.items():
                if section != build.BEYOND:
                    for row in rows:
                        row[-1] = f"In other words, `{row[-1]}`"
        return found

    monkeypatch.setattr(build, "tables", reworded)
    after = build.all_calls()
    assert [bool(call.note) for call in after] == [bool(call.note) for call in before]
    assert [call.anchor for call in after] == [call.anchor for call in before]


@pytest.mark.parametrize(
    ("note", "html"),
    [
        ("resets the repository", "Resets the repository."),
        ("throttled_state is null.", "throttled_state is null."),
        ("`id` is a string.", "<code>id</code> is a string."),
        ("Accepts a & b < c.", "Accepts a &amp; b &lt; c."),
        ("Like server.info.", 'Like <a href="#server.info">server.info</a>.'),
        (
            "Like `server.info`.",
            'Like <a href="#server.info"><code>server.info</code></a>.',
        ),
        (
            "See server.info.",
            'Same as <a href="#server.info">server.info</a>: Differs.',
        ),
        (
            "See docs/api/X.md.",
            f'See <a href="{build.REPO_URL}docs/api/X.md">docs/api/X.md</a>.',
        ),
    ],
)
def test_note_becomes_html(note: str, html: str) -> None:
    assert build.prose(note, {"server.info": "Differs."}) == html


def test_table_cells_keep_their_code_marks(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    table = "## T\n| Name | Note |\n|---|---|\n| `a.b` | `x` and a \\| or `y` |\n"
    (tmp_path / "t.md").write_text(table)
    monkeypatch.setattr(build, "ROOT", tmp_path)
    assert build.tables("t.md") == {"T": [["a.b", "`x` and a | or `y`"]]}


def test_links_into_the_repository_exist(pages: dict[str, Page]) -> None:
    linked = {
        link.removeprefix(build.REPO_URL).partition("#")[0]
        for page in pages.values()
        for link in page.links
        if link.startswith(build.REPO_URL)
    }
    assert linked
    assert not [path for path in linked if not (build.ROOT / path).is_file()]


def test_page_names_the_commit_it_describes(
    built: Path, tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    assert build.revision() in (built / "api.html").read_text()
    # No repository here, and none above: git looks no higher than the ceiling.
    monkeypatch.setenv("GIT_CEILING_DIRECTORIES", str(tmp_path.parent))
    monkeypatch.setattr(build, "ROOT", tmp_path)
    assert build.revision() == "phobos on the main branch"
    monkeypatch.setattr(build, "ROOT", tmp_path / "missing")
    assert build.revision() == "phobos on the main branch"


def test_revision_links_the_commit(monkeypatch: pytest.MonkeyPatch) -> None:
    log = subprocess.CompletedProcess([], 0, stdout=f"{'ab12' * 10} 2026-01-05\n")
    monkeypatch.setattr(build.subprocess, "run", lambda *_, **__: log)
    assert build.revision() == (
        f'phobos on the main branch at <a href="{build.COMMIT_URL}{"ab12" * 10}">'
        "ab12ab1</a> from January 5, 2026"
    )


def test_heading_never_denies_a_note() -> None:
    call = build.Call("request", "server", "Full", method="server.info")
    assert "No known difference" in build.details(call, {})
    noted = replace(call, note="Moonraker sends one more.")
    assert "No known difference" not in build.details(noted, {})


def test_calls_of_klipper_have_the_status_of_their_table_row() -> None:
    calls = {call.method: call for call in build.all_calls()}
    row = next(
        row
        for row in build.tables(COVERAGE)["HTTP endpoints"]
        if row[0] == "<dynamic>" and row[3] == "klippy_connection"
    )
    for method in ("printer.info", "printer.emergency_stop"):
        assert calls[method].status == row[4].partition(" ")[2]
        assert calls[method].note.startswith(build.PROXIED)
    assert "only POST" in calls["printer.emergency_stop"].note
    assert "only POST" not in calls["printer.info"].note


def test_difference_of_every_call_is_still_in_the_table() -> None:
    # site/api.html says this in its own words: change both together.
    table = (build.ROOT / COVERAGE).read_text()
    assert "phobos refuses a number or a list as the value of a text parameter" in table


def test_social_image_is_optional(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    monkeypatch.setattr(build, "SITE", tmp_path)
    assert build.social_image() == ""
    (tmp_path / "social.png").write_bytes(b"")
    assert f'content="{build.SITE_URL}social.png"' in build.social_image()


def test_pages_workflow_pins_actions_and_watches_the_data() -> None:
    workflow = (build.ROOT / ".github/workflows/pages.yml").read_text()
    actions = re.findall(r"uses:\s*(\S+)(.*)", workflow)
    assert actions
    for action, comment in actions:
        assert re.fullmatch(r"[\w./-]+@[0-9a-f]{40}", action), action
        assert re.fullmatch(r" # v\d+\.\d+\.\d+", comment), action
    source = Path(build.__file__).read_text()
    for data in set(re.findall(r'"((?:api|docs/api)/[\w.]+|build\.zig\.zon)"', source)):
        assert f"- {data}\n" in workflow, data
