#!/usr/bin/env python3
"""Compare the methods that clients call with those of Moonraker and phobos.

The result is a table in Markdown and the same data as JSON. The same input
always gives the same files.

The input files are in docs/api/client/, unless --dir names another directory:
  * moonraker_methods.json   the methods of Moonraker (from tools/api_scanner)
  * phobos_methods.json      the methods phobos registers (`phobos --dump-api`)
  * <client>.json            one for each client, from scan.py ("ui", "methods")

The table lists the methods that a client calls and phobos does not register. It
does not test what a client does without a method, or whether a registered method
works. The input files are checked in, so the diff shows what a new version of a
client or server changes.

Usage:
    python coverage.py --dir docs/api/client \
        --md docs/api/CLIENT_API_COVERAGE.md --json docs/api/client/coverage.json
"""

from __future__ import annotations

import argparse
import json
import sys
from pathlib import Path

SERVER_FILES = {"moonraker_methods.json", "phobos_methods.json", "coverage.json"}


def _methods(data) -> set:
    out = set()
    if isinstance(data, dict):
        for key in ("methods", "jsonrpc_methods"):
            v = data.get(key)
            if isinstance(v, list):
                for e in v:
                    if isinstance(e, str):
                        out.add(e)
                    elif isinstance(e, dict) and isinstance(e.get("method"), str):
                        out.add(e["method"])
    elif isinstance(data, list):
        out.update(m for m in data if isinstance(m, str))
    return out


def _load(path: Path) -> set:
    return _methods(json.loads(path.read_text()))


def _gap_note(method: str) -> str:
    """Return the known reason why phobos does not have a method of a client."""
    if method.startswith("machine.timelapse."):
        return ": the third-party plugin `moonraker-timelapse` provides it."
    if method.startswith("server.helix."):
        return ": HelixScreen's own plugin for Moonraker provides it."
    if method == "server.files.get_file":
        return ": Moonraker has no such JSON-RPC method. Files are downloaded over HTTP."
    return ""


def main(argv=None):
    ap = argparse.ArgumentParser(
        description="Compare the methods that clients call with those of Moonraker and phobos. "
        "The exit code is 1 if a client calls a method that phobos does not register."
    )
    ap.add_argument("--dir", default="docs/api/client",
                    help="directory with the input files (default: %(default)s)")
    ap.add_argument("--md", help="Markdown file to write (default: stdout)")
    ap.add_argument("--json", help="JSON file to write (default: none)")
    args = ap.parse_args(argv)
    d = Path(args.dir)

    moonraker = _load(d / "moonraker_methods.json")
    phobos = _load(d / "phobos_methods.json")
    clients = {}  # ui name -> (version, set)
    for f in sorted(d.glob("*.json")):
        if f.name in SERVER_FILES:
            continue
        doc = json.loads(f.read_text())
        if isinstance(doc, dict) and "methods" in doc:
            clients[doc.get("ui", f.stem)] = (doc.get("version", "?"), _methods(doc))

    client_names = sorted(clients)
    all_client_methods = set().union(*[m for _, m in clients.values()]) if clients else set()
    methods = sorted(moonraker | phobos | all_client_methods)
    gaps = sorted(all_client_methods - phobos)

    rows = []
    for m in methods:
        row = {"method": m, "moonraker": m in moonraker, "phobos": m in phobos}
        for c in client_names:
            row[c] = m in clients[c][1]
        rows.append(row)

    if args.json:
        Path(args.json).write_text(json.dumps({
            "clients": {c: {"version": clients[c][0], "count": len(clients[c][1])} for c in client_names},
            "moonraker_count": len(moonraker), "phobos_count": len(phobos),
            "client_gaps": gaps, "matrix": rows,
        }, indent=2) + "\n", encoding="utf-8", newline="")

    def tick(b: bool) -> str:
        return "✅" if b else "·"
    out = ["# Client API coverage matrix\n"]
    out.append("The JSON-RPC methods that Moonraker or phobos registers, or that one of the clients "
               "below calls. The clients are web and touchscreen interfaces for Moonraker. When a new "
               "version of any of them is used, regenerate this file with "
               "`tools/client_api_scanner/`. The diff then shows what changed.\n")
    out.append(f"- Moonraker: **{len(moonraker)}** · phobos: **{len(phobos)}**")
    for c in client_names:
        ver, ms = clients[c]
        out.append(f"- {c} ({ver}): **{len(ms)}** calls")
    out.append("")
    if gaps:
        out.append(f"## Client-called methods phobos does not register ({len(gaps)})\n")
        out.append("The checked-in list of phobos methods does not have these names. The matrix shows "
                   "whether Moonraker registers them, and a note names the plugin if one is known. "
                   "What a client does without the method is not tested here.\n")
        for g in gaps:
            who = ", ".join(c for c in client_names if g in clients[c][1])
            note = _gap_note(g)
            out.append(f"- `{g}`, called by {who}{note}")
        out.append("")
    else:
        out.append("## ✅ Every method any client calls is registered by phobos\n")
    out.append("## Matrix\n")
    header = ["Method", "Moonraker", "phobos", *client_names]
    out.append("| " + " | ".join(header) + " |")
    out.append("|" + "---|" * len(header))
    for r in rows:
        cells = [f"`{r['method']}`", tick(r["moonraker"]), tick(r["phobos"])] + [tick(r[c]) for c in client_names]
        out.append("| " + " | ".join(cells) + " |")
    out.append("")
    md = "\n".join(out)
    if args.md:
        Path(args.md).write_text(md, encoding="utf-8", newline="")
        print(f"coverage: {len(rows)} methods, {len(client_names)} clients, {len(gaps)} gaps -> {args.md}", file=sys.stderr)
    else:
        sys.stdout.write(md)
    return 1 if gaps else 0


if __name__ == "__main__":
    raise SystemExit(main())
