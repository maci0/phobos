"""Command line: ``python3 -m api_scanner <mode> [options]``.

Run it in the ``tools/`` directory or with ``tools`` on PYTHONPATH, for example::

    PYTHONPATH=tools python3 -m api_scanner scan --source vendor/moonraker/moonraker
"""

from __future__ import annotations

import argparse
import json
import os
import sys
from pathlib import Path
from typing import Any

from . import coverage as cov_module
from . import differ, scanner
from . import table as table_module

DEFAULT_SOURCE = "vendor/moonraker/moonraker"
DEFAULT_BASELINE = "api/api_surface.json"
PHOBOS_SOURCE = Path(__file__).resolve().parents[2] / "src"


def _dump(obj: dict[str, Any]) -> str:
    # sort_keys fixes the order of the keys. The scanner has sorted the lists.
    return json.dumps(obj, indent=2, sort_keys=True, ensure_ascii=False) + "\n"


def _load(path: str) -> dict[str, Any]:
    with open(path, encoding="utf-8") as fh:
        return json.load(fh)


def _require_source(source: str) -> bool:
    if os.path.isdir(source):
        return True
    sys.stderr.write(
        f"source not found: {source} (it must be a Moonraker checkout; "
        "clone it with: git clone https://github.com/Arksine/moonraker "
        "vendor/moonraker && git -C vendor/moonraker checkout 73e8d797660c)\n"
    )
    return False


def cmd_scan(args: argparse.Namespace) -> int:
    if not _require_source(args.source):
        return 2
    result = scanner.scan(args.source)
    sys.stdout.write(_dump(result))
    return 0


def cmd_baseline(args: argparse.Namespace) -> int:
    if not _require_source(args.source):
        return 2
    result = scanner.scan(args.source)
    out_path = args.baseline
    os.makedirs(os.path.dirname(out_path) or ".", exist_ok=True)
    with open(out_path, "w", encoding="utf-8") as fh:
        fh.write(_dump(result))
    s = result["summary"]
    sys.stderr.write(
        f"wrote {out_path}: {s['endpoint_count']} endpoints, "
        f"{s['jsonrpc_method_count']} rpc methods, "
        f"{s['remote_method_count']} remote methods, "
        f"{s['notification_count']} notifications\n"
    )
    return 0


def cmd_coverage(args: argparse.Namespace) -> int:
    if not os.path.isfile(args.baseline):
        sys.stderr.write(f"baseline not found: {args.baseline}\n")
        return 2
    if not os.path.isfile(args.phobos):
        sys.stderr.write(f"phobos dump not found: {args.phobos}\n")
        return 2

    baseline = _load(args.baseline)
    phobos_dump = _load(args.phobos)

    try:
        report = cov_module.compute_coverage(baseline, phobos_dump)
    except ValueError as exc:
        sys.stderr.write(f"{exc}\n")
        return 2
    sys.stdout.write(cov_module.format_summary(report) + "\n")
    missing_text = cov_module.format_missing(report)
    if missing_text:
        sys.stdout.write(missing_text + "\n")

    return 0 if report["covered"] == report["total"] else 1


def cmd_table(args: argparse.Namespace) -> int:
    if not os.path.isfile(args.baseline):
        sys.stderr.write(f"baseline not found: {args.baseline}\n")
        return 2
    if not os.path.isfile(args.phobos):
        sys.stderr.write(f"phobos dump not found: {args.phobos}\n")
        return 2
    if unsent := table_module.undocumented_unsent(args.phobos_source):
        sys.stderr.write(
            f"never sent: {', '.join(unsent)}; send them, or add a "
            '"notify:<name>" entry with the reason to DELTAS in table.py\n'
        )
        return 1
    rendered = table_module.generate(_load(args.baseline), _load(args.phobos))
    if args.check:
        if not os.path.isfile(args.output):
            sys.stderr.write(f"{args.output} not found; run `table --output {args.output}`\n")
            return 1
        with open(args.output, encoding="utf-8") as fh:
            current = fh.read()
        if current != rendered:
            sys.stderr.write(
                f"{args.output} is out of date; generate it again with "
                f"`python3 -m api_scanner table --phobos <dump> --output {args.output}`\n"
            )
            return 1
        sys.stderr.write(f"{args.output} is up to date\n")
        return 0
    if args.output:
        with open(args.output, "w", encoding="utf-8") as fh:
            fh.write(rendered)
        sys.stderr.write(f"wrote {args.output}\n")
    else:
        sys.stdout.write(rendered)
    return 0


def cmd_diff(args: argparse.Namespace) -> int:
    if not _require_source(args.source):
        return 2
    if not os.path.isfile(args.baseline):
        sys.stderr.write(f"baseline not found: {args.baseline}\n")
        return 2
    baseline = _load(args.baseline)
    current = scanner.scan(args.source)
    d = differ.diff(baseline, current)
    sys.stdout.write(differ.render(d))
    return 1 if differ.has_drift(d) else 0


def build_parser() -> argparse.ArgumentParser:
    p = argparse.ArgumentParser(
        prog="api_scanner",
        description=(
            "Extract the API of Moonraker from its source code, and compare it "
            "with an earlier scan or with phobos."
        ),
    )
    sub = p.add_subparsers(dest="mode", required=True)

    for name, func in (("scan", cmd_scan), ("baseline", cmd_baseline),
                       ("diff", cmd_diff)):
        sp = sub.add_parser(name)
        sp.add_argument("--source", default=DEFAULT_SOURCE,
                        help="Moonraker source directory (default: %(default)s)")
        sp.add_argument("--baseline", default=DEFAULT_BASELINE,
                        help="baseline JSON file (default: %(default)s)")
        sp.set_defaults(func=func)

    cov = sub.add_parser(
        "coverage",
        help="Compare the output of phobos --dump-api with the Moonraker baseline.",
    )
    cov.add_argument(
        "--baseline", default=DEFAULT_BASELINE,
        help="JSON file of the Moonraker baseline (default: %(default)s)",
    )
    cov.add_argument(
        "--phobos", required=True,
        help="JSON file with the output of phobos --dump-api",
    )
    cov.set_defaults(func=cmd_coverage)

    tbl = sub.add_parser(
        "table",
        help="Generate the Markdown table with the status of every API call.",
    )
    tbl.add_argument("--baseline", default=DEFAULT_BASELINE,
                     help="JSON file of the Moonraker baseline (default: %(default)s)")
    tbl.add_argument("--phobos", required=True,
                     help="JSON file with the output of phobos --dump-api")
    tbl.add_argument("--phobos-source", type=Path, default=PHOBOS_SOURCE,
                     help="src directory of phobos, searched for the notifications it sends")
    tbl.add_argument("--output", default="docs/api/API_COVERAGE.md",
                     help="File for the table; empty for stdout (default: %(default)s)")
    tbl.add_argument("--check", action="store_true",
                     help="Do not write the table. Exit 1 if --output is out of date (used in CI).")
    tbl.set_defaults(func=cmd_table)

    return p


def main(argv: Any = None) -> int:
    args = build_parser().parse_args(argv)
    return args.func(args)


if __name__ == "__main__":
    raise SystemExit(main())
