#!/usr/bin/env python3
"""Build the project website from site/ into a directory that any web server can serve.

Fills {{name}} in the HTML files from site/partials/ and from the repository, so the
version and the API tables are never written down twice.

Usage:
  python3 tools/site/build.py [--out DIR] [--serve PORT]
"""

from __future__ import annotations

import argparse
import datetime as dt
import functools
import http.server
import json
import re
import shutil
import subprocess
from collections import Counter
from dataclasses import dataclass, replace
from html import escape
from itertools import pairwise
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
SITE = ROOT / "site"
SITE_URL = "https://maci0.github.io/phobos/"
REPO_URL = "https://github.com/maci0/phobos/blob/main/"
COMMIT_URL = "https://github.com/maci0/phobos/commit/"
UPSTREAM_URL = "https://github.com/Arksine/moonraker/blob/"
UPSTREAM_DOCS = "https://moonraker.readthedocs.io/en/latest/external_api/"
PRINTER_URL = "http://printer.local:7125"  # an example; the page has a field for it
PARTIALS = "partials"
DOCUMENT = r"docs/[\w/]+\.md"
FIELD = re.compile(r"\{\{\s*([a-z_]+)\s*\}\}")

# In the order of the columns on the page.
CLIENTS = {
    "fluidd": "Fluidd",
    "mainsail": "Mainsail",
    "klipperscreen": "KlipperScreen",
    "guppyscreen": "GuppyScreen",
    "helixscreen": "HelixScreen",
}

# Status in API_COVERAGE.md: key on the page, short label, sentence in the details.
STATUS = {
    "Full": ("full", "none known", "No known difference from Moonraker"),
    "Partial": ("partial", "differs", "Differs from Moonraker"),
    "No-op": ("noop", "does nothing", "Answers, but does nothing"),
    "Missing": ("missing", "missing", "Not in phobos"),
    "": ("unlisted", "not compared", "Not compared with Moonraker"),
}
KINDS = {
    "request": "request",
    "notification": "notification",
    "remote": "remote method",
}
BEYOND = "phobos methods/notifications beyond the static baseline"  # a heading
PROXIED = (
    "Klipper registers this endpoint and answers it. Moonraker and phobos pass it on."
)
TIMELAPSE = "Forge-X timelapse, built into phobos. See docs/TIMELAPSE.md."

# Page of Moonraker's API documentation for each of its components.
DOCS = {
    "analysis": "integrations",
    "announcements": "announcements",
    "authorization": "authorization",
    "data_store": "server",
    "database": "database",
    "extensions": "extensions",
    "file_manager": "file_manager",
    "history": "history",
    "job_queue": "job_queue",
    "klippy_apis": "printer",
    "klippy_connection": "printer",
    "loghelper": "server",
    "machine": "machine",
    "mqtt": "devices",
    "notifier": "integrations",
    "octoprint_compat": "integrations",
    "power": "devices",
    "proc_stats": "machine",
    "sensor": "devices",
    "server": "server",
    "spoolman": "integrations",
    "td1": "integrations",
    "update_manager": "update_manager",
    "webcam": "webcams",
    "websockets": "server",
    "wled": "devices",
}

# Served outside Moonraker's endpoint registry, so in no coverage table:
# src/transport/http.zig answers them.
FIXED_ROUTES = [
    ("GET", "/websocket", "websockets", "The WebSocket that carries JSON-RPC."),
    ("GET", "/klippysocket", "websockets", "A WebSocket to Klipper's own API socket."),
    ("POST", "/server/jsonrpc", "application", "One JSON-RPC request over HTTP."),
    (
        "GET",
        "/server/redirect",
        "application",
        "Answers 400 to every address. Moonraker redirects to those it trusts.",
    ),
    (
        "POST",
        "/server/files/upload",
        "file_manager",
        "Uploads one file as multipart/form-data. See docs/FILE_MANAGEMENT.md.",
    ),
    (
        "GET, DELETE",
        "/server/files/<root>/<path>",
        "file_manager",
        "Downloads or deletes one file. See docs/FILE_MANAGEMENT.md.",
    ),
    (
        "GET",
        "/server/files/klippy.log",
        "file_manager",
        "Downloads Klipper's log. See docs/FILE_MANAGEMENT.md.",
    ),
    (
        "GET",
        "/server/files/moonraker.log",
        "file_manager",
        "Downloads the log of phobos. See docs/FILE_MANAGEMENT.md.",
    ),
    (
        "POST",
        "/api/files/local",
        "octoprint_compat",
        "The upload address that slicers use for OctoPrint.",
    ),
]
SOCKETS = ("/websocket", "/klippysocket")  # curl cannot talk to these


@dataclass(frozen=True)
class Call:
    kind: str  # request, notification or remote
    component: str
    status: str  # a key of STATUS
    note: str = ""
    verb: str = ""
    path: str = ""  # empty when HTTP cannot reach it
    method: str = ""  # empty when JSON-RPC cannot reach it
    remote: str = ""  # name for Klipper
    clients: tuple[str, ...] | None = None  # None: the scan does not cover it
    login: bool = True
    source: str = ""  # in Moonraker

    @property
    def anchor(self) -> str:
        if self.remote:
            return f"remote:{self.remote}"
        return self.method or self.path.partition("<")[0]

    @property
    def order(self) -> tuple[str, int]:
        path = self.path or "/" + self.method.replace(".", "/")
        return path, ["", "GET", "POST", "DELETE"].index(self.verb.partition(",")[0])


def version() -> str:
    match = re.search(
        r'^\s*\.version\s*=\s*"([^"]+)"',
        (ROOT / "build.zig.zon").read_text(),
        re.MULTILINE,
    )
    if match is None:
        raise ValueError("build.zig.zon has no version")
    return match.group(1)


def tables(name: str) -> dict[str, list[list[str]]]:
    """The body rows of a Markdown file's tables, by the heading above them."""
    found: dict[str, list[list[str]]] = {}
    rows: list[list[str]] = []
    for line in (ROOT / name).read_text().splitlines():
        if line.startswith("#"):
            rows = found.setdefault(line.lstrip("# "), [])
        elif line.startswith("|---"):
            rows.pop()  # the header row
        elif line.startswith("|"):
            cells = re.split(r"(?<!\\)\|", line)[1:-1]
            cells = [c.strip().replace("\\|", "|") for c in cells]
            rows.append([re.sub(r"^`([^`]*)`$", r"\1", c) for c in cells])
    return found


def coverage_tables() -> dict[str, list[list[str]]]:
    """API_COVERAGE.md without the note that it gives calls with nothing to report."""
    coverage = tables("docs/api/API_COVERAGE.md")
    listed = [rows for name, rows in coverage.items() if name != BEYOND]
    full = Counter(
        row[-1] for rows in listed for row in rows if row[-2].endswith(" Full")
    )
    usual = full.most_common(1)[0][0]
    for rows in listed:
        for row in rows:
            if row[-1] == usual:
                row[-1] = ""
    return coverage


def client_calls() -> dict[str, tuple[str, ...]]:
    """JSON-RPC method: the clients that call it."""
    rows = tables("docs/api/CLIENT_API_COVERAGE.md")["Matrix"]
    # The matrix has its client columns in alphabetical order.
    names = sorted(CLIENTS)
    return {
        method: tuple(c for c in CLIENTS if ticks[names.index(c)] == "✅")
        for method, _, _, *ticks in rows
    }


def client_versions() -> dict[str, str]:
    text = (ROOT / "docs/api/CLIENT_API_COVERAGE.md").read_text()
    versions = dict(re.findall(r"^- (\w+) \(([^)]+)\): ", text, re.MULTILINE))
    if versions.keys() != CLIENTS.keys():
        raise ValueError(f"clients changed: {sorted(versions)}")
    return versions


def endpoint_calls(entry: dict, clients: dict[str, tuple[str, ...]]) -> list[Call]:
    """One call for each verb of an endpoint, with the JSON-RPC method it maps to."""
    verbs, methods = entry["request_types"], entry["jsonrpc_methods"]
    pairs = [(", ".join(verbs), methods[0] if methods else "")]
    if entry["multi_verb"]:
        pairs = list(zip(verbs, methods, strict=True))
    # The scanner records transports that Moonraker computes as <dynamic>.
    http = entry["transports"] != ["WEBSOCKET"]
    return [
        Call(
            kind="request",
            component=entry["component"],
            status="",
            verb=verb if http else "",
            path=entry["path"] if http else "",
            method=method,
            clients=clients.get(method, ()) if method else None,
            login=entry["auth_required"],
        )
        for verb, method in pairs
    ]


def registered(baseline: dict[str, list[dict]]) -> list[Call]:
    """The endpoints that Moonraker registers under a fixed path."""
    coverage = coverage_tables()
    by_path = {row[0]: row[4:] for row in coverage["HTTP endpoints"]}
    by_method = {row[0]: row[2:] for row in coverage["JSON-RPC methods"]}
    clients = client_calls()
    calls = []
    for entry in baseline["endpoints"]:
        if entry["path"] == "<dynamic>":
            continue
        path = re.sub(r"\(\?P(<\w+>)\.\+\)", r"\1", entry["path"])
        for call in endpoint_calls(entry | {"path": path}, clients):
            status, note = by_method.get(call.method) or by_path[entry["path"]]
            calls.append(
                replace(
                    call,
                    status=status.partition(" ")[2],
                    note=note,
                    source=entry["source"],
                )
            )
    return calls


def proxied(baseline: dict[str, list[dict]]) -> list[Call]:
    """Klipper reports these when it connects: the baseline has one record for all."""
    clients = client_calls()
    record = next(
        e for e in baseline["endpoints"] if e["is_remote"] and e["path"] == "<dynamic>"
    )
    coverage = coverage_tables()
    status, common = next(
        row[4:]
        for row in coverage["HTTP endpoints"]
        if row[0] == "<dynamic>" and row[3] == record["component"]
    )
    common = common.removeprefix("Dynamic endpoint registration: ")
    # A sentence about one call stands beside that call in the other table, too.
    common = re.sub(r"(?<=\.) `/[^`]+`[^.]*\.", "", common)
    calls = []
    for method, kind in coverage[BEYOND]:
        if kind.startswith("Klipper-proxied"):
            own = kind.partition(". ")[2]
            note = " ".join(filter(None, [PROXIED, own, common]))
            entry = record | {
                "path": "/" + method.replace(".", "/"),
                "jsonrpc_methods": [method],
            }
            # phobos has its own handler for this one, src/components/printer.zig.
            if method == "printer.emergency_stop":
                entry["request_types"] = ["POST"]
            calls += [
                replace(call, status=status.partition(" ")[2], note=note)
                for call in endpoint_calls(entry, clients)
            ]
    return calls


def requests(baseline: dict[str, list[dict]]) -> list[Call]:
    clients = client_calls()
    forge_x = json.loads((ROOT / "api/forge_x_surface.json").read_text())
    timelapse = [
        replace(call, note=TIMELAPSE)
        for entry in forge_x["endpoints"]
        if entry["component"] == "timelapse"
        for call in endpoint_calls(entry, clients)
    ]
    fixed = [
        Call("request", component, "", note, verb, path)
        for verb, path, component, note in FIXED_ROUTES
    ]
    return registered(baseline) + timelapse + proxied(baseline) + fixed


def gaps() -> list[Call]:
    """Methods that a client calls and phobos does not register."""
    text = (ROOT / "docs/api/CLIENT_API_COVERAGE.md").read_text()
    clients = client_calls()
    return [
        Call("request", "plugin", "Missing", note, "", "", method, "", clients[method])
        for method, note in re.findall(
            r"^- `([\w.]+)`, called by [^:\n]+: (.+)$", text, re.MULTILINE
        )
    ]


def notifications(baseline: dict[str, list[dict]]) -> list[Call]:
    coverage = coverage_tables()
    sources = {n["name"]: n["source"] for n in baseline["notifications"]}
    calls = [
        Call(
            kind="notification",
            component=component,
            status=status.partition(" ")[2],
            note=note,
            method=name,
            source=sources[name],
        )
        for name, component, status, note in coverage["Notifications"]
    ]
    for name, _ in coverage[BEYOND]:
        if name.startswith("notify_"):
            calls.append(Call("notification", "timelapse", "", TIMELAPSE, method=name))
    return calls


def remote_methods(baseline: dict[str, list[dict]]) -> list[Call]:
    coverage = coverage_tables()
    sources = {r["name"]: r["source"] for r in baseline["remote_methods"]}
    also = {
        method.rpartition(".")[2]: method
        for method, kind in coverage[BEYOND]
        if kind.startswith("Klipper remote method (also exposed")
    }
    return [
        Call(
            kind="remote",
            component=component,
            status=status.partition(" ")[2],
            note=note,
            method=also.get(name, ""),
            remote=name,
            source=sources[name],
        )
        for name, component, status, note in coverage[
            "Klipper→Moonraker remote methods"
        ]
        if name != "<dynamic>"  # the function that registers the others
    ]


def all_calls() -> list[Call]:
    baseline = json.loads((ROOT / "api/api_surface.json").read_text())
    return [
        *sorted(requests(baseline) + gaps(), key=lambda call: call.order),
        *sorted(notifications(baseline), key=lambda call: call.method),
        *remote_methods(baseline),
    ]


def prose(note: str, notes: dict[str, str]) -> str:
    """A coverage note as HTML, with the files and calls it names as links."""
    alias = re.fullmatch(r"See `?([\w.]+\w)`?\.", note)
    if alias and notes.get(alias[1]):
        note = f"Same as {alias[1]}: {notes[alias[1]]}"
    if re.match(r"[a-z]+(?![\w.])", note):  # a word, not the name of a field
        note = note[0].upper() + note[1:]
    note = note.rstrip(".") + "."

    def link(match: re.Match[str]) -> str:
        text = match[0].strip("`")
        shown = f"<code>{text}</code>" if match[0].startswith("`") else text
        if re.fullmatch(DOCUMENT, text):
            return f'<a href="{REPO_URL}{text}">{shown}</a>'
        return f'<a href="#{text}">{shown}</a>' if text in notes else shown

    names = rf"`[^`]+`|{DOCUMENT}|\b[a-z]+(?:\.\w+)+"
    return re.sub(names, link, escape(note, quote=False))


def broken(name: str) -> str:
    """A name that may wrap after each separator."""
    return re.sub(r"(?<=[./_])(?=\w)", "<wbr>", escape(name))


def copies(call: Call) -> list[tuple[str, str]]:
    """What the page offers to copy: a label, and HTML whose text is copied."""
    copy = []
    if call.remote:
        macro = f'{{action_call_remote_method(<wbr>"{call.remote}")}}'
        copy.append(("G-code macro", macro))
    if call.path:
        copy.append(("Path", escape(call.path)))
        if call.path not in SOCKETS:
            verb = call.verb.partition(",")[0]
            flag = "" if verb == "GET" else f"-X {verb} "
            url = f"'<span>{PRINTER_URL}</span>{broken(call.path)}'"
            copy.append(("curl", f"curl {flag}{url}"))
    if call.kind == "notification":
        copy.append(("Name", call.method))
    elif call.method:
        method = f'<wbr>"method":"{broken(call.method)}"'
        copy.append(("JSON-RPC", f'{{"jsonrpc":"2.0",{method},<wbr>"id":1}}'))
    page = broken("api.html#" + call.anchor)
    copy.append(("Link", f'<a href="#{call.anchor}">{page}</a>'))
    return copy


def transports(call: Call) -> str:
    if not call.path:
        return "WebSocket only"
    return "HTTP and JSON-RPC" if call.method else "HTTP"


def facts(call: Call) -> list[tuple[str, str]]:
    found = []
    if call.clients is not None:
        callers = ", ".join(CLIENTS[c] for c in call.clients)
        found.append(("Called by", callers or "none of the five clients"))
    found.append(("Component", call.component))
    if call.kind != "request":
        found.append(("Kind", KINDS[call.kind]))
    elif call.status != "Missing":
        found.append(("Works over", transports(call)))
    if not call.login:
        found.append(("Login", "not needed"))
    if call.component in DOCS:
        page = DOCS[call.component]
        if call.kind == "notification":
            page = "jsonrpc_notifications"
        link = f'<a href="{UPSTREAM_DOCS}{page}/">Moonraker&rsquo;s documentation</a>'
        found.append(("Parameters", link))
    if call.source:
        file, _, line = call.source.partition(":")
        link = f"{UPSTREAM_URL}{commit()}/moonraker/{file}#L{line}"
        name = file.rpartition("/")[2]
        found.append(("Source", f'<a href="{link}">Moonraker&rsquo;s {name}</a>'))
    return found


def details(call: Call, notes: dict[str, str]) -> str:
    name = call.remote or call.method or call.path
    parts = [part for part in re.split(r"(?<=[./])(?=[\w<])", name) if part != "/"]
    longest = max(len(part) for part in parts)
    title = "".join(f"<span>{escape(part)}</span>" for part in parts)
    key, _, sentence = STATUS[call.status]
    if call.status == "Full" and call.note:
        sentence = "How phobos does it"
    out = [
        f'<p class="title" style="--n:{longest}" aria-hidden="true">{title}</p>',
        f'<h3 class="verdict mark {key}">{sentence}</h3>',
    ]
    if call.note:
        out.append(f"<p>{prose(call.note, notes)}</p>")
    out.append('<dl class="copy">')
    for term, text in copies(call):
        out.append(f"<div><dt>{term}</dt><dd><code>{text}</code></dd></div>")
    out.append('</dl><dl class="facts">')
    out += [f"<dt>{term}</dt><dd>{text}</dd>" for term, text in facts(call)]
    out.append("</dl>")
    return "".join(out)


def cell(column: str, name: str, instead: str = "") -> str:
    if name:
        return f'<code class="{column}">{broken(name)}</code>'
    return f'<i class="other {column}">{instead}</i>'


def row(call: Call, notes: dict[str, str], *, first: bool) -> str:
    key, label, _ = STATUS[call.status]
    cells = []
    if call.kind == "request":
        unreachable = "" if call.status == "Missing" else "WebSocket only"
        cells += [
            f'<b class="verb">{call.verb.replace(", ", " ")}</b>',
            cell("path", call.path, unreachable),
            cell("method", call.method, "HTTP only"),
        ]
    else:
        cells += [
            cell("name", call.remote or call.method),
            f'<i class="other kind">{KINDS[call.kind]}</i>',
        ]
    cells.append(f'<span class="component">{broken(call.component)}</span>')
    cells.append(f'<span class="status mark">{label}</span>')
    if call.clients is not None:
        names = ", ".join(CLIENTS[c] for c in call.clients)
        letters = "".join(
            f'<i class="{c}">{CLIENTS[c][0]}</i>' for c in CLIENTS if c in call.clients
        )
        spoken = f"called by {names}" if names else "called by no client"
        cells.append(
            f'<span class="sr">{spoken}</span>'
            f'<span class="by" aria-hidden="true">{letters}</span>'
        )
    also = f'data-method="{call.method}" ' if call.remote and call.method else ""
    return (
        f'<details class="call {key}{" first" if first else ""}" name="call" '
        f'id="{escape(call.anchor)}" {also}data-status="{key}" '
        f'data-by="{" ".join(call.clients or ())}">'
        f"<summary>{' '.join(cells)}</summary>"
        f'<div class="more">{details(call, notes)}</div></details>\n'
    )


@functools.cache
def commit() -> str:
    baseline = json.loads((ROOT / "api/api_surface.json").read_text())
    return baseline["summary"]["moonraker_commit"]


def revision() -> str:
    """What the page describes, with a link to the commit if git can tell."""
    branch = "phobos on the main branch"
    try:
        log = subprocess.run(
            ["/usr/bin/env", "git", "log", "-1", "--format=%H %cs"],
            cwd=ROOT,
            check=True,
            capture_output=True,
            text=True,
            timeout=10,
        )
    except (OSError, subprocess.SubprocessError):
        return branch
    commit_hash, day = log.stdout.split()
    date = dt.date.fromisoformat(day)
    return (
        f'{branch} at <a href="{COMMIT_URL}{commit_hash}">{commit_hash[:7]}</a>'
        f" from {date:%B} {date.day}, {date.year}"
    )


def api_fields() -> dict[str, str]:
    calls = all_calls()
    notes = {call.anchor: call.note for call in calls}
    if len(notes) != len(calls):
        raise ValueError("two calls share an anchor")
    values = {
        "call_count": str(len(calls)),
        "moonraker_commit": commit()[:7],
        "phobos_revision": revision(),
        "printer_url": PRINTER_URL,
    }
    for kind in ("request", "notification", "remote"):
        group = [call for call in calls if call.kind == kind]
        firsts = [True, *(a.component != b.component for a, b in pairwise(group))]
        values[f"{kind}_count"] = str(len(group))
        values[f"{kind}_rows"] = "".join(
            row(call, notes, first=first)
            for call, first in zip(group, firsts, strict=True)
        )
    values["component_options"] = "".join(
        f"<option>{name}</option>" for name in sorted({c.component for c in calls})
    )
    for client, release in client_versions().items():
        values[f"{client}_version"] = release
    return values


def social_image() -> str:
    """Open Graph wants an absolute address, so this one cannot be relative."""
    if not (SITE / "social.png").exists():
        return ""
    return (
        f'<meta property="og:image" content="{SITE_URL}social.png">\n'
        '<meta property="og:image:width" content="1280">\n'
        '<meta property="og:image:height" content="640">\n'
        '<meta name="twitter:card" content="summary_large_image">'
    )


def fields() -> dict[str, str]:
    """Values for {{name}}: the partials by file name, and facts from the repository."""
    values = {path.stem: path.read_text() for path in (SITE / PARTIALS).iterdir()}
    return (
        values | api_fields() | {"version": version(), "social_image": social_image()}
    )


def fill(text: str, values: dict[str, str], source: str) -> str:
    def value(match: re.Match[str]) -> str:
        name = match.group(1)
        if name not in values:
            raise KeyError(f"{source}: unknown field {name}")
        return values[name].strip()

    # Partials may use fields themselves, one level deep.
    return FIELD.sub(value, FIELD.sub(value, text))


def build(out: Path) -> None:
    if out.exists():
        shutil.rmtree(out)
    shutil.copytree(SITE, out, ignore=shutil.ignore_patterns(PARTIALS))
    values = fields()
    for page in out.rglob("*.html"):
        here = f'href="{page.name}"'
        header = values["header"].replace(here, f'{here} aria-current="page"')
        page.write_text(fill(page.read_text(), values | {"header": header}, page.name))


class Handler(http.server.SimpleHTTPRequestHandler):
    """Serves the site at / and, as GitHub Pages does, at /phobos/ with 404.html."""

    def translate_path(self, path: str) -> str:
        return super().translate_path(path.removeprefix("/phobos"))

    def send_error(
        self, code: int, message: str | None = None, explain: str | None = None
    ) -> None:
        page = Path(self.directory) / "404.html"
        if code != http.HTTPStatus.NOT_FOUND or not page.exists():
            super().send_error(code, message, explain)
            return
        body = page.read_bytes()
        self.send_response(code)
        self.send_header("Content-Type", "text/html")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(body)


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--out", type=Path, default=ROOT / ".scratch" / "site")
    parser.add_argument("--serve", type=int, metavar="PORT")
    args = parser.parse_args()
    build(args.out)
    print(f"built {args.out}")
    if args.serve:
        handler = functools.partial(Handler, directory=str(args.out))
        print(f"http://127.0.0.1:{args.serve}/phobos/")
        http.server.ThreadingHTTPServer(
            ("127.0.0.1", args.serve), handler
        ).serve_forever()


if __name__ == "__main__":
    main()
