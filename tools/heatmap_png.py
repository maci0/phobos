#!/usr/bin/env python3
"""Draw where phobos differs from Moonraker, from the per-call API table.

Counts the reviewed statuses in docs/api/API_COVERAGE.md per component. The
picture shows recorded differences, not a completeness score.

Usage:
    uv run --locked python -m tools.heatmap_png \
        docs/api/API_COVERAGE.md docs/api/coverage_heatmap.png
"""

from __future__ import annotations

import re
import sys
import textwrap
from collections import Counter, defaultdict
from pathlib import Path

from tools.perf_harness import plot_perf as style

SAME, DIFFERS, IDLE = "same", "differs", "idle"
STATUSES = {
    "✅ Full": SAME,
    "⚠️ Partial": DIFFERS,
    "🚫 No-op": IDLE,
    "❌ Missing": IDLE,
}
CELL, ROW = 15, 31


def parse(md: str) -> dict[str, Counter[str]]:
    """Count the calls of each component by what the table records about them."""
    components: defaultdict[str, Counter[str]] = defaultdict(Counter)
    status = None
    for line in md.splitlines():
        cells = [cell.strip() for cell in re.split(r"(?<!\\)\|", line)[1:-1]]
        if "Status" in cells:
            status = cells.index("Status")
        elif not cells:
            status = None
        elif status is not None and set(cells[status]) != {"-"}:
            if cells[status] not in STATUSES:
                raise ValueError(f"unknown status: {cells[status]}")
            components[cells[status - 1]][STATUSES[cells[status]]] += 1
    return dict(components)


def baseline(md: str) -> str:
    found = re.search(r"Moonraker baseline: `([^`]+)`", md)
    if not found:
        raise ValueError("the table names no Moonraker baseline")
    return found[1]


def draw_cell(ax: style.Axes, x: float, y: float, kind: str) -> None:
    fill = style.SUN if kind == SAME else style.BASALT
    style.box(ax, x, y - CELL / 2, (CELL, CELL), fill)
    if kind == IDLE:
        style.box(ax, x + 3, y - CELL / 2 + 3, (CELL - 6, CELL - 6), style.SKY)


def render(components: dict[str, Counter[str]], version: str, out_path: Path) -> None:
    totals = sum(components.values(), Counter())
    different = {
        name: kinds for name, kinds in components.items() if kinds.total() > kinds[SAME]
    }
    rows = sorted(
        different.items(), key=lambda item: (item[1][SAME] - item[1].total(), item[0])
    )
    same = sorted(set(components) - set(different))
    listed = textwrap.wrap(", ".join(same).replace("_", " "), 74)
    key = (
        (DIFFERS, f"{totals[DIFFERS]} behave differently"),
        (IDLE, f"{totals[IDLE]} do nothing or are never sent"),
        (SAME, f"{totals[SAME]} have no recorded difference"),
    )
    first = 3 * style.LINE + 24
    after = first + ROW * len(rows) + 14
    fig, ax = style.page(
        "Where phobos differs from Moonraker",
        "One square is one endpoint, JSON-RPC method, notification or remote method",
        after + style.LINE * (len(listed) + 1) + 24,
        f"Moonraker {version}",
        ["Counted from docs/api/API_COVERAGE.md, which describes each difference."],
    )
    for index, (kind, words) in enumerate(key):
        y = style.HEAD + 12 + style.LINE * index
        draw_cell(ax, style.EDGE, y, kind)
        style.write(ax, style.EDGE + CELL + 11, y, words)
    left = 0.0
    for index, (name, _) in enumerate(rows):
        y = style.HEAD + first + ROW * (index + 0.5)
        words = name.replace("_", " ")
        label = style.write(ax, style.EDGE, y, words, weight=style.HEAVY)
        left = max(left, style.EDGE + style.width(label) + 28)
    most = max((kinds.total() for _, kinds in rows), default=1)
    pitch = min(CELL + 3, (style.WIDTH - style.EDGE - left - 90) / most)
    for index, (_, kinds) in enumerate(rows):
        y = style.HEAD + first + ROW * (index + 0.5)
        x = left
        for kind in (DIFFERS, IDLE, SAME):
            for _ in range(kinds[kind]):
                draw_cell(ax, x, y, kind)
                x += pitch
        style.write(ax, x + 6, y, f"{kinds.total() - kinds[SAME]} of {kinds.total()}")
    y = style.HEAD + after + style.LINE / 2
    style.write(ax, style.EDGE, y, "No recorded difference", weight=style.HEAVY)
    for index, line in enumerate(listed, 1):
        style.write(ax, style.EDGE, y + style.LINE * index, line)
    style.save(fig, out_path)


def main(argv: list[str] | None = None) -> int:
    argv = sys.argv[1:] if argv is None else argv
    if len(argv) != 2:
        print("usage: python -m tools.heatmap_png TABLE.md OUTPUT.png", file=sys.stderr)
        return 2
    md = Path(argv[0]).read_text(encoding="utf-8")
    components = parse(md)
    if not components:
        print("no component rows parsed", file=sys.stderr)
        return 1
    render(components, baseline(md), Path(argv[1]))
    print(f"wrote {argv[1]} ({sum(components.values(), Counter()).total()} calls)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
