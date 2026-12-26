"""CPU (`perf` + flamegraph) and eBPF (`bpftrace`) profiler for phobos on Linux VMs.

Collects:
1. On-CPU sampled call stacks (`perf record -F 999 -g --call-graph=fp`), folded
   stacks, top self/inclusive functions, and a self-contained interactive SVG
   flamegraph (plus differential flamegraphs when `--diff-against` is provided).
2. Scoped eBPF measurements (`bpftrace`) for the target PID: syscall counts &
   cumulative latency, off-CPU scheduling delays, and user page faults.
"""

from __future__ import annotations

import argparse
import html
import json
import shutil
import signal
import subprocess
import tempfile
import threading
import time
from collections import Counter
from pathlib import Path
from typing import Any

from tools.perf_harness import e2e_bench

PERF_CANDIDATES = (
    "/usr/lib/linux-tools/6.8.0-163-generic/perf",
    "perf",
)


def find_perf() -> str | None:
    for cand in PERF_CANDIDATES:
        found = (
            shutil.which(cand)
            if "/" not in cand
            else (cand if Path(cand).exists() else None)
        )
        if found:
            return found
    return None


def fold_perf_script(script_text: str) -> Counter[str]:
    """Convert `perf script` output into FlameGraph-style folded stacks."""
    stacks: Counter[str] = Counter()
    cur: list[str] = []
    for line in script_text.splitlines():
        if not line.strip():
            if cur:
                cur.reverse()
                stacks[";".join(cur)] += 1
                cur = []
            continue
        if not line[0].isspace():
            continue
        parts = line.strip().split(None, 2)
        if len(parts) < 2:
            continue
        sym = parts[1].split("+", 1)[0]
        if sym in ("[unknown]", "0"):
            sym = parts[2].strip("()") if len(parts) > 2 else "[unknown]"
        cur.append(sym)
    if cur:
        cur.reverse()
        stacks[";".join(cur)] += 1
    return stacks


def summarize_stacks(stacks: Counter[str], top_n: int = 20) -> dict[str, Any]:
    """Compute self and inclusive sample rankings from folded stacks."""
    total = sum(stacks.values())
    self_cnt: Counter[str] = Counter()
    incl_cnt: Counter[str] = Counter()
    for stack, count in stacks.items():
        frames = stack.split(";")
        self_cnt[frames[-1]] += count
        for f in set(frames):
            incl_cnt[f] += count

    def fmt(cnt: Counter[str]) -> list[dict[str, Any]]:
        return [
            {
                "symbol": sym,
                "samples": n,
                "pct": round((n / total) * 100.0, 2) if total else 0.0,
            }
            for sym, n in cnt.most_common(top_n)
        ]

    return {
        "total_samples": total,
        "top_self": fmt(self_cnt),
        "top_inclusive": fmt(incl_cnt),
    }


class _TrieNode:
    __slots__ = ("base", "children", "name", "val")

    def __init__(self, name: str) -> None:
        self.name = name
        self.val = 0
        self.base = 0
        self.children: dict[str, _TrieNode] = {}


def _build_trie(stacks: Counter[str], diff_base: Counter[str] | None) -> _TrieNode:
    root = _TrieNode("all")
    for stack, cnt in stacks.items():
        cur = root
        cur.val += cnt
        for frame in stack.split(";"):
            nxt = cur.children.get(frame)
            if nxt is None:
                nxt = _TrieNode(frame)
                cur.children[frame] = nxt
            cur = nxt
            cur.val += cnt
    if diff_base:
        for stack, cnt in diff_base.items():
            cur = root
            cur.base += cnt
            for frame in stack.split(";"):
                nxt = cur.children.get(frame)
                if nxt is None:
                    break
                cur = nxt
                cur.base += cnt
    return root


def _node_color(node: _TrieNode, total: int, base_total: int, *, is_diff: bool) -> str:
    if is_diff and total > 0 and base_total > 0:
        delta = (node.val / total) - (node.base / base_total)
        intensity = min(1.0, abs(delta) * 12.0)
        if delta > 0.002:
            g = int(235 - 160 * intensity)
            return f"rgb(245,{g},{g})"
        if delta < -0.002:
            r = int(235 - 160 * intensity)
            return f"rgb({r},{r},245)"
        return "rgb(230,230,230)"
    h = sum(ord(c) * (i + 1) for i, c in enumerate(node.name))
    return f"rgb({215 + (h % 35)},{125 + ((h // 7) % 90)},{55 + ((h // 19) % 55)})"


def _fit_label(name: str, w: float) -> str:
    if w < 48:
        return ""
    max_chars = max(0, int((w - 6) / 6.5))
    if len(name) <= max_chars:
        return name
    return (name[: max_chars - 2] + "..") if max_chars >= 4 else ""


def render_flamegraph_svg(
    stacks: Counter[str],
    title: str,
    subtitle: str,
    diff_base: Counter[str] | None = None,
) -> str:
    """Generate a self-contained offline SVG flamegraph (or differential SVG)."""
    total = sum(stacks.values())
    base_total = sum(diff_base.values()) if diff_base else 0
    width, bar_h, margin_top, margin_x = 1280, 18, 56, 12
    root = _build_trie(stacks, diff_base)
    rects: list[tuple[int, float, float, str, str, str]] = []
    max_depth = 0

    def walk(node: _TrieNode, depth: int, x: float, avail_w: float) -> None:
        nonlocal max_depth
        max_depth = max(max_depth, depth)
        if node.val <= 0 or total <= 0:
            return
        w = avail_w * (node.val / total) if depth == 0 else avail_w
        if w < 1.2:
            return
        pct = (node.val / total) * 100.0
        tip = f"{node.name} ({node.val} samples, {pct:.2f}%)"
        if diff_base and base_total > 0:
            old_pct = (node.base / base_total) * 100.0
            tip += f" [base {old_pct:.2f}%, delta {pct - old_pct:+.2f}%]"
        fill = _node_color(node, total, base_total, is_diff=diff_base is not None)
        rects.append((depth, x, w, fill, tip, _fit_label(node.name, w)))
        cx = x
        for child in sorted(node.children.values(), key=lambda c: -c.val):
            cw = w * (child.val / node.val)
            walk(child, depth + 1, cx, cw)
            cx += cw

    walk(root, 0, float(margin_x), float(width - 2 * margin_x))
    height = margin_top + (max_depth + 2) * bar_h + 24

    svg_open = (
        f'<svg xmlns="http://www.w3.org/2000/svg" width="{width}" height="{height}" '
        f'viewBox="0 0 {width} {height}" '
        f'style="font-family:monospace;background:#fafafa">'
    )
    title_el = (
        f'<text x="{width // 2}" y="24" text-anchor="middle" font-size="16" '
        f'font-weight="bold" fill="#111">{html.escape(title)}</text>'
    )
    sub_el = (
        f'<text x="{width // 2}" y="42" text-anchor="middle" font-size="11" '
        f'fill="#555">{html.escape(subtitle)}</text>'
    )
    out = [svg_open, title_el, sub_el]
    for depth, x, w, fill, tip, label in rects:
        y = height - 20 - (depth + 1) * bar_h
        rw = max(0.5, w - 0.6)
        out.append(
            f"<g><title>{html.escape(tip)}</title>"
            f'<rect x="{x:.1f}" y="{y}" width="{rw:.1f}" height="{bar_h - 1}" '
            f'rx="2" fill="{fill}" stroke="#fff" stroke-width="0.4"/>'
        )
        if label:
            out.append(
                f'<text x="{x + 3:.1f}" y="{y + 13}" font-size="11" fill="#111">'
                f"{html.escape(label)}</text>"
            )
        out.append("</g>")
    out.append("</svg>\n")
    return "\n".join(out)


def run_bpftrace_profile(pid: int, duration_s: float) -> dict[str, Any]:
    """Capture scoped eBPF syscall counts/times, off-CPU waits, and page faults."""
    bpf = shutil.which("bpftrace")
    sudo = shutil.which("sudo")
    if not bpf or not sudo:
        return {"available": False, "reason": "bpftrace or sudo unavailable"}

    script = f"""
tracepoint:raw_syscalls:sys_enter /pid == {pid}/ {{
    @sc_enter[tid] = nsecs;
    @sc_id[tid] = args->id;
    @sc_cnt[args->id] = count();
}}
tracepoint:raw_syscalls:sys_exit /pid == {pid} && @sc_enter[tid]/ {{
    $dt = nsecs - @sc_enter[tid];
    @sc_ns[@sc_id[tid]] = sum($dt);
    delete(@sc_enter[tid]);
    delete(@sc_id[tid]);
}}
tracepoint:sched:sched_switch /prev_pid == {pid}/ {{
    @off_start[prev_pid] = nsecs;
}}
tracepoint:sched:sched_switch /next_pid == {pid} && @off_start[next_pid]/ {{
    @offcpu_us = hist((nsecs - @off_start[next_pid]) / 1000);
    @offcpu_total_ns = sum(nsecs - @off_start[next_pid]);
    delete(@off_start[next_pid]);
}}
tracepoint:exceptions:page_fault_user /pid == {pid}/ {{
    @page_faults = count();
}}
interval:ms:{int(duration_s * 1000)} {{
    exit();
}}
"""
    res = subprocess.run(  # noqa: S603
        [sudo, bpf, "-e", script],
        capture_output=True,
        text=True,
        timeout=duration_s + 20,
        check=False,
    )
    return {
        "available": res.returncode == 0,
        "returncode": res.returncode,
        "stdout": res.stdout[-8000:],
        "stderr": res.stderr[-1000:],
    }


def _drive_workload(port: int, workload: str, dur: float) -> None:
    if workload == "ws-subscribe-280":
        t_end = time.perf_counter() + dur
        while time.perf_counter() < t_end:
            e2e_bench.run_ws_subscribe_280(port, count=5)
        return
    path_map = {
        "history-20": "/server/history/list?limit=20",
        "database64k-json": "/server/database/item?namespace=bench&key=cfg",
        "klippy-config-http": "/printer/objects/query?configfile",
        "info": "/server/info",
    }
    e2e_bench.run_http_workload(port, [path_map[workload]], dur, 4, warmup_s=0.3)


def _load_folded(path: Path) -> Counter[str]:
    out: Counter[str] = Counter()
    for ln in path.read_text(encoding="utf-8").splitlines():
        if " " in ln:
            st, cnt_s = ln.rsplit(" ", 1)
            out[st] += int(cnt_s)
    return out


def _capture_perf(
    perf_bin: str,
    sudo_bin: str,
    pid: int,
    port: int,
    root: Path,
    args: argparse.Namespace,
) -> dict[str, Any]:
    perf_data = root / "perf.data"
    t = threading.Thread(
        target=_drive_workload, args=(port, args.workload, args.duration + 0.5)
    )
    t.start()
    time.sleep(0.2)
    rec = subprocess.run(  # noqa: S603
        [
            sudo_bin,
            perf_bin,
            "record",
            "-F",
            "999",
            "-e",
            "cpu-clock",
            "-g",
            "--call-graph=fp",
            "-p",
            str(pid),
            "-o",
            str(perf_data),
            "--",
            "sleep",
            f"{args.duration:.2f}",
        ],
        capture_output=True,
        text=True,
        check=False,
    )
    t.join()
    if rec.returncode != 0:
        return {"available": False, "stderr": rec.stderr[-500:]}
    scr = subprocess.run(  # noqa: S603
        [sudo_bin, perf_bin, "script", "-i", str(perf_data)],
        capture_output=True,
        text=True,
        check=False,
    )
    stacks = fold_perf_script(scr.stdout)
    folded_path = args.out_dir / f"{args.label}-{args.workload}.folded"
    folded_path.write_text(
        "\n".join(f"{k} {v}" for k, v in stacks.most_common()) + "\n",
        encoding="utf-8",
    )
    svg_path = args.out_dir / f"{args.label}-{args.workload}-flamegraph.svg"
    sub = f"perf cpu-clock @ 999 Hz, --call-graph=fp, {sum(stacks.values())} samples"
    svg_path.write_text(
        render_flamegraph_svg(stacks, f"phobos {args.label}: {args.workload}", sub),
        encoding="utf-8",
    )
    if args.diff_against and args.diff_against.exists():
        diff_svg = args.out_dir / f"diff-{args.label}-{args.workload}-flamegraph.svg"
        diff_title = f"Diff FlameGraph: {args.label} vs baseline ({args.workload})"
        diff_sub = "Red = higher % share, Blue = lower % share (see table for ms/req)"
        diff_svg.write_text(
            render_flamegraph_svg(
                stacks, diff_title, diff_sub, diff_base=_load_folded(args.diff_against)
            ),
            encoding="utf-8",
        )
    return {
        "available": True,
        "event": "cpu-clock",
        "freq_hz": 999,
        **summarize_stacks(stacks),
        "folded": str(folded_path),
        "svg": str(svg_path),
    }


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description="Profile phobos with perf + bpftrace")
    ap.add_argument("--bin", type=Path, required=True, help="phobos -Dprofile binary")
    ap.add_argument(
        "--workload",
        choices=(
            "ws-subscribe-280",
            "history-20",
            "database64k-json",
            "klippy-config-http",
            "info",
        ),
        required=True,
    )
    ap.add_argument("--duration", type=float, default=5.0)
    ap.add_argument("--label", default="baseline")
    ap.add_argument("--out-dir", type=Path, required=True)
    ap.add_argument("--diff-against", type=Path, help="baseline folded stacks")
    ap.add_argument("--bpf", action="store_true", help="also run scoped bpftrace")
    args = ap.parse_args(argv)

    repo_root = Path(__file__).resolve().parents[2]
    args.out_dir.mkdir(parents=True, exist_ok=True)
    perf_bin = find_perf()
    sudo_bin = shutil.which("sudo")

    with tempfile.TemporaryDirectory(prefix="phobos-prof-") as tmp:
        root = Path(tmp)
        data_dir = root / "data"
        (data_dir / "database").mkdir(parents=True)
        e2e_bench.seed_database(
            data_dir / "database" / "moonraker-sql.db", data_dir / "gcodes"
        )
        klippy_sock = root / "klippy.sock"
        stub = e2e_bench.start_klippy_stub(repo_root, klippy_sock, 145)
        port = e2e_bench.free_port()
        cfg = e2e_bench.write_config(data_dir, port, klippy_sock)
        proc = subprocess.Popen(  # noqa: S603
            [str(args.bin.resolve()), "-d", str(data_dir), "-c", str(cfg)],
            stdout=subprocess.DEVNULL,
            stderr=subprocess.PIPE,
        )
        try:
            e2e_bench.wait_server_ready(port)
            _drive_workload(port, args.workload, 0.6)

            perf_summary: dict[str, Any] = {"available": False}
            if perf_bin and sudo_bin:
                perf_summary = _capture_perf(
                    perf_bin, sudo_bin, proc.pid, port, root, args
                )

            bpf_summary: dict[str, Any] = {"available": False, "skipped": not args.bpf}
            if args.bpf:
                t2 = threading.Thread(
                    target=_drive_workload,
                    args=(port, args.workload, args.duration + 0.5),
                )
                t2.start()
                time.sleep(0.2)
                bpf_summary = run_bpftrace_profile(proc.pid, args.duration)
                t2.join()

            out_json = args.out_dir / f"{args.label}-{args.workload}-profile.json"
            out_json.write_text(
                json.dumps(
                    {
                        "label": args.label,
                        "workload": args.workload,
                        "perf": perf_summary,
                        "bpftrace": bpf_summary,
                    },
                    indent=2,
                )
                + "\n",
                encoding="utf-8",
            )
            print(f"Profile saved to {out_json}")
            if perf_summary.get("available"):
                print("Top self functions:")
                for row in perf_summary["top_self"][:10]:
                    print(f"  {row['pct']:5.1f}% ({row['samples']:4d}) {row['symbol']}")
        finally:
            proc.send_signal(signal.SIGTERM)
            try:
                proc.wait(timeout=5)
            except subprocess.TimeoutExpired:
                proc.kill()
                proc.wait()
            stub.terminate()
            stub.wait(timeout=5)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
