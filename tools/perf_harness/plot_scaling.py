"""Generate offline interactive SVG/HTML performance and 1->100B scaling charts.

Consumes saved JSON outputs from `bench_micro.zig` (baseline & optimized) and
`e2e_bench.py` (baseline & optimized) plus optional SVG flamegraphs, producing
self-contained SVG charts and an offline HTML dashboard (`index.html`).
"""

from __future__ import annotations

import argparse
import html
import json
import math
from pathlib import Path
from typing import TYPE_CHECKING, Any

if TYPE_CHECKING:
    from collections.abc import Callable


def _fmt_n(n: int) -> str:
    units = ((1_000_000_000, "B"), (1_000_000, "M"), (1_000, "K"))
    for div, suf in units:
        if n >= div and n % div == 0:
            return f"{n // div}{suf}"
    return str(n)


def _fmt_si(v: float, unit: str) -> str:
    if v <= 0:
        return f"0 {unit}"
    if unit == "ns":
        if v >= 1e9:
            return f"{v / 1e9:.2f} s"
        if v >= 1e6:
            return f"{v / 1e6:.2f} ms"
        if v >= 1e3:
            return f"{v / 1e3:.2f} us"
        return f"{v:.1f} ns"
    if v >= 1e9:
        return f"{v / 1e9:.2f} G{unit}"
    if v >= 1e6:
        return f"{v / 1e6:.2f} M{unit}"
    if v >= 1e3:
        return f"{v / 1e3:.2f} K{unit}"
    return f"{v:.2f} {unit}"


def _log_points(
    rows: list[dict[str, Any]],
    metric: str,
    x_map: Callable[[int], float],
    y_map: Callable[[float], float],
) -> tuple[
    list[tuple[float, float, dict[str, Any]]],
    list[tuple[float, float, dict[str, Any]]],
]:
    measured: list[tuple[float, float, dict[str, Any]]] = []
    projected: list[tuple[float, float, dict[str, Any]]] = []
    for r in rows:
        val = float(r.get(metric, 0.0))
        if r["label"] == "N/A" or val <= 0:
            continue
        pt = (x_map(int(r["n"])), y_map(val), r)
        if r["label"] == "M":
            measured.append(pt)
        elif r["label"] == "P":
            projected.append(pt)
    return measured, projected


def _append_series(
    lines: list[str],
    label: str,
    color: str,
    rows: list[dict[str, Any]],
    metric: str,
    x_map: Callable[[int], float],
    y_map: Callable[[float], float],
) -> None:
    meas, proj = _log_points(rows, metric, x_map, y_map)
    if len(meas) >= 2:
        pts = " ".join(f"{x:.1f},{y:.1f}" for x, y, _ in meas)
        lines.append(
            f'<polyline fill="none" stroke="{color}" '
            f'stroke-width="2.4" points="{pts}"/>'
        )
    if proj:
        bridge = ([meas[-1]] if meas else []) + proj
        if len(bridge) >= 2:
            pts = " ".join(f"{x:.1f},{y:.1f}" for x, y, _ in bridge)
            lines.append(
                f'<polyline fill="none" stroke="{color}" stroke-width="2" '
                f'stroke-dasharray="6,4" points="{pts}"/>'
            )
    unit_s = "ns" if metric == "elapsed_ns" else ""
    for x, y, r in meas:
        tip = (
            f"{label} n={_fmt_n(int(r['n']))} [M]: {_fmt_si(float(r[metric]), unit_s)}"
        )
        lines.append(
            f'<circle cx="{x:.1f}" cy="{y:.1f}" r="3.5" fill="{color}">'
            f"<title>{html.escape(tip)}</title></circle>"
        )
    for x, y, r in proj:
        tip = f"{label} n={_fmt_n(int(r['n']))} [P]: {r['reason']}"
        lines.append(
            f'<circle cx="{x:.1f}" cy="{y:.1f}" r="3" fill="#fff" '
            f'stroke="{color}" stroke-width="1.5">'
            f"<title>{html.escape(tip)}</title></circle>"
        )


def render_scaling_svg(
    name: str,
    unit: str,
    base_rows: list[dict[str, Any]],
    opt_rows: list[dict[str, Any]] | None,
    metric: str = "elapsed_ns",
    y_label: str = "Elapsed time (ns, log10)",
) -> str:
    """Render a 1->100B log-log scaling SVG (solid=M, dashed=P, gaps=N/A)."""
    w, h = 760, 340
    pl, pr, pt, pb = 78, 28, 48, 52
    pw, ph = w - pl - pr, h - pt - pb

    all_rows = [base_rows] + ([opt_rows] if opt_rows else [])
    vals = [
        float(r[metric])
        for rows in all_rows
        for r in rows
        if r["label"] != "N/A" and float(r.get(metric, 0.0)) > 0
    ] or [1.0, 10.0]
    lo_exp = math.floor(math.log10(min(vals)))
    hi_exp = max(lo_exp + 1, math.ceil(math.log10(max(vals))))

    def x_map(n: int) -> float:
        return pl + (math.log10(max(1, n)) / 11.0) * pw

    def y_map(v: float) -> float:
        lv = math.log10(max(1e-12, v))
        return pt + ph * (1.0 - (lv - lo_exp) / (hi_exp - lo_exp))

    svg_open = (
        f'<svg xmlns="http://www.w3.org/2000/svg" width="{w}" height="{h}" '
        f'viewBox="0 0 {w} {h}" '
        'style="font-family:system-ui,monospace;background:#fff">'
    )
    title_el = (
        f'<text x="{w // 2}" y="22" text-anchor="middle" font-size="14" '
        f'font-weight="bold" fill="#111">{html.escape(name)} ({html.escape(unit)}) '
        "— 1 to 100B scaling</text>"
    )
    sub_el = (
        f'<text x="{w // 2}" y="38" text-anchor="middle" font-size="10" fill="#555">'
        "Solid = Measured (M), Dashed = Projected (P), Gap = N/A</text>"
    )
    lines: list[str] = [svg_open, title_el, sub_el]

    for p in range(12):
        n = 10**p
        x = x_map(n)
        lines.append(
            f'<line x1="{x:.1f}" y1="{pt}" x2="{x:.1f}" y2="{pt + ph}" '
            'stroke="#eee" stroke-width="1"/>'
        )
        lines.append(
            f'<text x="{x:.1f}" y="{pt + ph + 16}" text-anchor="middle" '
            f'font-size="10" fill="#444">{_fmt_n(n)}</text>'
        )
    step = max(1, (hi_exp - lo_exp) // 6)
    for e in range(lo_exp, hi_exp + 1, step):
        y = y_map(10.0**e)
        lines.append(
            f'<line x1="{pl}" y1="{y:.1f}" x2="{pl + pw}" y2="{y:.1f}" '
            'stroke="#eee" stroke-width="1"/>'
        )
        lines.append(
            f'<text x="{pl - 8}" y="{y + 3:.1f}" text-anchor="end" '
            f'font-size="10" fill="#444">1e{e}</text>'
        )
    lines.append(
        f'<rect x="{pl}" y="{pt}" width="{pw}" height="{ph}" '
        'fill="none" stroke="#999" stroke-width="1"/>'
    )
    lines.append(
        f'<text x="{pl + pw // 2}" y="{h - 10}" text-anchor="middle" '
        f'font-size="11" fill="#333">Scale ({html.escape(unit)}, log10)</text>'
    )
    lines.append(
        f'<text x="16" y="{pt + ph // 2}" text-anchor="middle" font-size="11" '
        f'fill="#333" transform="rotate(-90 16 {pt + ph // 2})">'
        f"{html.escape(y_label)}</text>"
    )

    series = [("Baseline", "#d95f02", base_rows)]
    if opt_rows:
        series.append(("Optimized", "#1b9e77", opt_rows))
    for label, color, rows in series:
        _append_series(lines, label, color, rows, metric, x_map, y_map)

    lx = pl + 12
    for idx, (label, color, _) in enumerate(series):
        ly = pt + 16 + idx * 16
        lines.append(
            f'<line x1="{lx}" y1="{ly}" x2="{lx + 18}" y2="{ly}" '
            f'stroke="{color}" stroke-width="2.5"/>'
        )
        lines.append(
            f'<text x="{lx + 24}" y="{ly + 4}" font-size="11" fill="#222">'
            f"{html.escape(label)}</text>"
        )
    lines.append("</svg>\n")
    return "\n".join(lines)


def render_e2e_bar_svg(
    base_wl: dict[str, Any],
    opt_wl: dict[str, Any] | None,
    metric: str,
    title: str,
    unit: str,
) -> str:
    """Render horizontal grouped bar chart comparing baseline vs optimized E2E."""
    names = [k for k in base_wl if not k.startswith("info-c")]
    row_h, w = 34, 820
    pl, pr, pt, pb = 155, 110, 44, 30
    h = pt + pb + row_h * len(names)
    pw = w - pl - pr

    max_v = max(
        [float(base_wl[n].get(metric, 0.0)) for n in names]
        + (
            [float(opt_wl[n].get(metric, 0.0)) for n in names if n in opt_wl]
            if opt_wl
            else []
        )
        + [1e-9]
    )
    svg_open = (
        f'<svg xmlns="http://www.w3.org/2000/svg" width="{w}" height="{h}" '
        f'viewBox="0 0 {w} {h}" '
        'style="font-family:system-ui,monospace;background:#fff">'
    )
    title_el = (
        f'<text x="{w // 2}" y="22" text-anchor="middle" font-size="14" '
        f'font-weight="bold" fill="#111">{html.escape(title)}</text>'
    )
    out = [svg_open, title_el]
    for idx, name in enumerate(names):
        y0 = pt + idx * row_h
        bv = float(base_wl[name].get(metric, 0.0))
        bw = (bv / max_v) * pw
        out.append(
            f'<text x="{pl - 8}" y="{y0 + 18}" text-anchor="end" font-size="11" '
            f'fill="#222">{html.escape(name)}</text>'
        )
        out.append(
            f'<rect x="{pl}" y="{y0 + 3}" width="{max(1.0, bw):.1f}" height="12" '
            'fill="#d95f02" rx="2"/>'
        )
        if opt_wl and name in opt_wl:
            ov = float(opt_wl[name].get(metric, 0.0))
            ow = (ov / max_v) * pw
            out.append(
                f'<rect x="{pl}" y="{y0 + 17}" width="{max(1.0, ow):.1f}" height="12" '
                'fill="#1b9e77" rx="2"/>'
            )
            sp = f"{bv / ov:.2f}x" if ov > 0 and bv > 0 else "-"
            txt = f"{bv:.3f} -> {ov:.3f} {unit} ({sp})"
        else:
            txt = f"{bv:.3f} {unit}"
        out.append(
            f'<text x="{pl + pw + 6}" y="{y0 + 19}" font-size="10" fill="#333">'
            f"{html.escape(txt)}</text>"
        )
    out.append("</svg>\n")
    return "\n".join(out)


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description="Generate offline SVG/HTML perf charts")
    ap.add_argument("--micro-base", type=Path, required=True)
    ap.add_argument("--micro-opt", type=Path)
    ap.add_argument("--e2e", type=Path, required=True, help="e2e_bench.py JSON")
    ap.add_argument("--flame-dir", type=Path, help="directory containing *.svg flames")
    ap.add_argument("--out-dir", type=Path, required=True)
    args = ap.parse_args(argv)

    args.out_dir.mkdir(parents=True, exist_ok=True)
    m_base = json.loads(args.micro_base.read_text(encoding="utf-8"))["benchmarks"]
    m_opt = (
        json.loads(args.micro_opt.read_text(encoding="utf-8"))["benchmarks"]
        if args.micro_opt
        else None
    )
    e2e = json.loads(args.e2e.read_text(encoding="utf-8"))
    labels = list(e2e["results"].keys())
    base_e2e = e2e["results"][labels[0]]["workloads"]
    opt_e2e = e2e["results"][labels[1]]["workloads"] if len(labels) >= 2 else None

    svg_files: list[tuple[str, str]] = []
    bar_specs = (
        (
            "End-to-End CPU ms/req",
            "e2e-cpu-ms-per-req.svg",
            "cpu_ms_per_req_median",
            "End-to-End CPU ms/req (lower is better)",
            "ms",
        ),
        (
            "End-to-End p99 Latency",
            "e2e-p99-ms.svg",
            "p99_ms_median",
            "End-to-End p99 Latency (lower is better)",
            "ms",
        ),
        (
            "Peak RSS per Workload",
            "e2e-rss-kib.svg",
            "rss_kib_max_median",
            "Peak Sampled RSS per Workload (KiB)",
            "KiB",
        ),
    )
    for sec_title, fn, metric, chart_title, unit in bar_specs:
        (args.out_dir / fn).write_text(
            render_e2e_bar_svg(base_e2e, opt_e2e, metric, chart_title, unit),
            encoding="utf-8",
        )
        svg_files.append((sec_title, fn))

    for name, data in m_base.items():
        fname = f"scaling-{name}.svg"
        opt_rows = m_opt[name]["rows"] if m_opt and name in m_opt else None
        (args.out_dir / fname).write_text(
            render_scaling_svg(name, data["unit"], data["rows"], opt_rows),
            encoding="utf-8",
        )
        svg_files.append((f"Scaling 1->100B: {name}", fname))

    flames: list[str] = []
    if args.flame_dir and args.flame_dir.exists():
        for f in sorted(args.flame_dir.glob("*.svg")):
            dest = args.out_dir / f.name
            if dest.resolve() != f.resolve():
                dest.write_bytes(f.read_bytes())
            flames.append(f.name)

    sections = [
        f"<section><h2>{html.escape(title)}</h2>"
        f'<object type="image/svg+xml" data="{html.escape(fn)}" '
        'style="max-width:100%"></object></section>'
        for title, fn in svg_files
    ]
    sections.extend(
        f"<section><h2>Flamegraph: {html.escape(fl)}</h2>"
        f'<object type="image/svg+xml" data="{html.escape(fl)}" '
        'style="max-width:100%"></object></section>'
        for fl in flames
    )

    meta = e2e.get("meta", {})
    html_doc = (
        "<!doctype html><html lang='en'><head><meta charset='utf-8'>"
        "<title>phobos Performance Report</title>"
        "<style>body{font-family:system-ui,sans-serif;max-width:1320px;"
        "margin:24px auto;padding:0 16px;color:#111;background:#fafafa}"
        "section{background:#fff;border:1px solid #e2e2e2;border-radius:8px;"
        "padding:16px;margin:18px 0}</style></head><body>"
        "<h1>phobos Performance &amp; 1-&gt;100B Scaling Dashboard</h1>"
        f"<p>Revision: <code>{html.escape(str(meta.get('git_rev', '')))}</code> | "
        f"Host: <code>{html.escape(str(meta.get('host', '')))}</code> | "
        f"Arch: <code>{html.escape(str(meta.get('arch', '')))}</code> | "
        f"Trials: {meta.get('trials', '')}</p>"
        + "\n".join(sections)
        + "</body></html>\n"
    )
    (args.out_dir / "index.html").write_text(html_doc, encoding="utf-8")
    print(
        f"Wrote {len(svg_files)} charts + {len(flames)} flamegraphs to {args.out_dir}"
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
