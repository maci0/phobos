#!/usr/bin/env python3
"""Generate an LLD hot/cold linker script from Valgrind Lackey traces + LLD -Map.

Usage:
    gen_linker_script.py --map phobos.map --trace lackey.log \\
        --output src/linux-x86_64.ld
    gen_linker_script.py --map x86.map --trace lackey.log \\
        --transfer-map arm.map --output src/linux-arm.ld
"""

from __future__ import annotations

import argparse
import bisect
import re
from pathlib import Path

# LLD -Map indentation distinguishes output sections (1 space), input sections
# (9 spaces), and symbols (17 spaces):
#   5ce20   5ce20   277e65   16 .text
#   5f637   5f637     212a    1         .scratch/rsmall-mapped.lto.o:(.text.main)
#   5ce20   5ce20        0    1                 _start
OUT_SEC_RE = re.compile(
    r"^\s*([0-9a-fA-F]+)\s+[0-9a-fA-F]+\s+([0-9a-fA-F]+)\s+\d+\s(\.[A-Za-z0-9_.-]+)\s*$"
)
MAP_LINE_RE = re.compile(
    r"^\s*([0-9a-fA-F]+)\s+[0-9a-fA-F]+\s+([0-9a-fA-F]+)\s+\d+\s{2,}(.+?):\((.+)\)\s*$"
)
SYM_LINE_RE = re.compile(
    r"^\s*([0-9a-fA-F]+)\s+[0-9a-fA-F]+\s+[0-9a-fA-F]+\s+\d+\s{10,}(\S+)\s*$"
)
LACKEY_SB_RE = re.compile(r"^SB\s+([0-9a-fA-F]+)")
LACKEY_MEM_RE = re.compile(r"^\s*[LM]\s+([0-9a-fA-F]+),")
FUNC_SUFFIX_RE = re.compile(r"__func_\d+")
ERASED_SUFFIX_RE = re.compile(r"\.with(\d+)\.\d+")

Interval = tuple[int, int, str, str, str]
ConstSections = (".rodata.cst32", ".rodata.cst16", ".rodata.cst8", ".rodata.cst4")


def parse_map(path: Path) -> tuple[list[Interval], int | None]:
    """Return sorted intervals (start, end, out_sec, obj, in_sec) and _start VMA."""
    intervals: list[Interval] = []
    cur_out = ""
    start_vma: int | None = None
    with path.open("r", encoding="utf-8", errors="replace") as f:
        for line in f:
            m_out = OUT_SEC_RE.match(line)
            if m_out:
                cur_out = m_out.group(3)
                continue
            m_in = MAP_LINE_RE.match(line)
            if m_in:
                vma = int(m_in.group(1), 16)
                size = int(m_in.group(2), 16)
                if size > 0 and cur_out in (".text", ".rodata", ".hot", ".rodata.hot"):
                    obj = m_in.group(3).strip()
                    in_sec = m_in.group(4).strip()
                    intervals.append((vma, vma + size, cur_out, obj, in_sec))
                continue
            m_sym = SYM_LINE_RE.match(line)
            if m_sym and m_sym.group(2) == "_start":
                start_vma = int(m_sym.group(1), 16)
    intervals.sort(key=lambda x: x[0])
    return intervals, start_vma


def escape_lld_pattern(sec: str) -> str:
    """Escape LLD glob metacharacters (`[` and `]`) to `?`."""
    return sec.replace("[", "?").replace("]", "?")


def is_cold_section(sec: str) -> bool:
    return sec.startswith(".rodata.cold") or ".cold" in sec


def normalize_for_transfer(sec: str) -> str:
    """Strip arch/build-specific suffixes for cross-arch matching."""
    sec = FUNC_SUFFIX_RE.sub("__func_*", sec)
    return ERASED_SUFFIX_RE.sub(r".with\1.*", sec)


def lookup_interval(
    intervals: list[Interval], starts: list[int], vma: int
) -> Interval | None:
    idx = bisect.bisect_right(starts, vma) - 1
    if idx >= 0:
        iv = intervals[idx]
        if iv[0] <= vma < iv[1]:
            return iv
    return None


def trace_sections(
    intervals: list[Interval],
    start_vma: int,
    trace_path: Path,
    base_override: int | None,
) -> tuple[list[str], list[str]]:
    starts = [iv[0] for iv in intervals]
    base: int | None = base_override
    hot_text: list[str] = []
    hot_rodata: list[str] = []
    seen_text: set[str] = set()
    seen_rodata: set[str] = set()

    with trace_path.open("r", encoding="utf-8", errors="replace") as f:
        for line in f:
            m_sb = LACKEY_SB_RE.match(line)
            if m_sb:
                addr = int(m_sb.group(1), 16)
                if base is None:
                    base = addr - start_vma
                iv = lookup_interval(intervals, starts, addr - base)
                if (
                    iv is not None
                    and iv[2] in (".text", ".hot")
                    and iv[4] not in seen_text
                ):
                    seen_text.add(iv[4])
                    hot_text.append(iv[4])
                continue
            if base is None:
                continue
            m_mem = LACKEY_MEM_RE.match(line)
            if not m_mem:
                continue
            iv = lookup_interval(intervals, starts, int(m_mem.group(1), 16) - base)
            if (
                iv is not None
                and iv[2] in (".rodata", ".rodata.hot")
                and not is_cold_section(iv[4])
                and iv[4] not in seen_rodata
            ):
                seen_rodata.add(iv[4])
                hot_rodata.append(iv[4])

    return hot_text, hot_rodata


def _index_dst(
    dst_intervals: list[Interval], out_names: tuple[str, ...], *, skip_cold: bool
) -> tuple[dict[str, list[tuple[str, int]]], dict[str, list[tuple[str, int]]]]:
    by_exact: dict[str, list[tuple[str, int]]] = {}
    by_norm: dict[str, list[tuple[str, int]]] = {}
    for start, end, out_sec, _obj, in_sec in dst_intervals:
        if out_sec not in out_names or (skip_cold and is_cold_section(in_sec)):
            continue
        entry = (in_sec, end - start)
        by_exact.setdefault(in_sec, []).append(entry)
        by_norm.setdefault(normalize_for_transfer(in_sec), []).append(entry)
    return by_exact, by_norm


def _match_list(
    src_secs: list[str],
    by_exact: dict[str, list[tuple[str, int]]],
    by_norm: dict[str, list[tuple[str, int]]],
    *,
    skip_anon: bool,
) -> tuple[list[str], int]:
    out: list[str] = []
    seen: set[str] = set()
    total = 0
    for sec in src_secs:
        if skip_anon and "__anon_" in sec:
            continue
        matches = by_exact.get(sec)
        if not matches:
            norm = normalize_for_transfer(sec)
            if "__anon_" not in norm:
                matches = by_norm.get(norm)
        for m_sec, m_sz in matches or ():
            if m_sec not in seen:
                seen.add(m_sec)
                out.append(m_sec)
                total += m_sz
    return out, total


def transfer_sections(
    src_text: list[str],
    src_rodata: list[str],
    dst_intervals: list[Interval],
) -> tuple[list[str], list[str], int, int]:
    """Map hot section names from an x86_64 trace onto another target's LLD map."""
    text_exact, text_norm = _index_dst(
        dst_intervals, (".text", ".hot"), skip_cold=False
    )
    ro_exact, ro_norm = _index_dst(
        dst_intervals, (".rodata", ".rodata.hot"), skip_cold=True
    )
    out_text, text_bytes = _match_list(src_text, text_exact, text_norm, skip_anon=False)
    out_ro, ro_bytes = _match_list(src_rodata, ro_exact, ro_norm, skip_anon=True)
    return out_text, out_ro, text_bytes, ro_bytes


def emit_linker_script(
    output: Path,
    hot_rodata: list[str],
    hot_text: list[str],
    header: str,
    *,
    include_str1: bool = True,
) -> None:
    lines: list[str] = [f"/* {header} */", "SECTIONS { .rodata.hot : {"]
    lines.extend(f'*("{cst}")' for cst in ConstSections)
    seen_ro: set[str] = set(ConstSections)
    for sec in hot_rodata:
        if sec in seen_ro or sec in (".rodata.str1.1", ".rodata.str1.4"):
            continue
        seen_ro.add(sec)
        lines.append(f'*("{escape_lld_pattern(sec)}")')
    if include_str1:
        lines.append('*(".rodata.str1.1")')
    lines.append("} } INSERT BEFORE .rodata;")
    lines.append(
        'SECTIONS { .rodata.cold : { *(".rodata.cold") } } INSERT AFTER .rodata;'
    )
    lines.append("SECTIONS { .hot : {")
    lines.append("*rcrt1*(.text*)")
    seen_t: set[str] = set()
    for sec in hot_text:
        if sec in seen_t or sec == ".text":
            continue
        seen_t.add(sec)
        lines.append(f'*("{escape_lld_pattern(sec)}")')
    lines.append("} } INSERT BEFORE .text;")
    output.write_text("\n".join(lines) + "\n", encoding="utf-8")


def merge_traces(
    intervals: list[Interval],
    start_vma: int,
    traces: list[Path],
    base_override: int | None,
) -> tuple[list[str], list[str], int, int]:
    hot_text: list[str] = []
    hot_rodata: list[str] = []
    seen_text: set[str] = set()
    seen_rodata: set[str] = set()
    text_bytes = 0
    ro_bytes = 0
    sizes = {iv[4]: iv[1] - iv[0] for iv in intervals}
    for trace_path in traces:
        t_secs, r_secs = trace_sections(intervals, start_vma, trace_path, base_override)
        for s in t_secs:
            if s not in seen_text:
                seen_text.add(s)
                hot_text.append(s)
                text_bytes += sizes.get(s, 0)
        for s in r_secs:
            if s not in seen_rodata:
                seen_rodata.add(s)
                hot_rodata.append(s)
                ro_bytes += sizes.get(s, 0)
    return hot_text, hot_rodata, text_bytes, ro_bytes


def append_extras(
    target: list[str], extra_paths: list[Path], *, skip_cold: bool
) -> None:
    seen = set(target)
    for path in extra_paths:
        for line in path.read_text(encoding="utf-8").splitlines():
            sec = line.strip()
            if sec and sec not in seen and not (skip_cold and is_cold_section(sec)):
                seen.add(sec)
                target.append(sec)


def parse_args() -> argparse.Namespace:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--map", required=True, type=Path, help="x86_64 LLD -Map file")
    parser.add_argument(
        "--trace",
        required=True,
        action="append",
        type=Path,
        help="Valgrind Lackey trace log(s), ordered hottest/idle first",
    )
    parser.add_argument(
        "--transfer-map", type=Path, default=None, help="Target arch LLD -Map file"
    )
    parser.add_argument(
        "--output", required=True, type=Path, help="Output .ld linker script path"
    )
    parser.add_argument(
        "--base", type=lambda s: int(s, 0), default=None, help="Optional PIE load base"
    )
    parser.add_argument(
        "--header", default="Generated hot/cold layout via Valgrind Lackey + LLD -Map"
    )
    parser.add_argument(
        "--extra-text",
        action="append",
        default=[],
        type=Path,
        help="Optional newline-delimited extra .text section names",
    )
    parser.add_argument(
        "--extra-rodata",
        action="append",
        default=[],
        type=Path,
        help="Optional newline-delimited extra .rodata section names",
    )
    parser.add_argument(
        "--no-str1",
        action="store_true",
        help="Do not pull all .rodata.str1.1 into .rodata.hot",
    )
    return parser.parse_args()


def main() -> None:
    args = parse_args()
    intervals, start_vma = parse_map(args.map)
    if start_vma is None:
        raise SystemExit(f"could not locate _start in {args.map}")

    hot_text, hot_rodata, text_bytes, ro_bytes = merge_traces(
        intervals, start_vma, args.trace, args.base
    )
    print(
        f"traced ({len(args.trace)} trace(s)): {len(hot_text)} text "
        f"({text_bytes / 1024:.1f} KiB), {len(hot_rodata)} rodata "
        f"({ro_bytes / 1024:.1f} KiB)"
    )

    if args.transfer_map is not None:
        dst_intervals, _ = parse_map(args.transfer_map)
        hot_text, hot_rodata, text_bytes, ro_bytes = transfer_sections(
            hot_text, hot_rodata, dst_intervals
        )
        print(
            f"transferred to {args.transfer_map.name}: {len(hot_text)} text "
            f"({text_bytes / 1024:.1f} KiB), {len(hot_rodata)} rodata "
            f"({ro_bytes / 1024:.1f} KiB)"
        )

    append_extras(hot_text, args.extra_text, skip_cold=False)
    append_extras(hot_rodata, args.extra_rodata, skip_cold=True)
    emit_linker_script(
        args.output, hot_rodata, hot_text, args.header, include_str1=not args.no_str1
    )
    print(f"wrote {args.output}")


if __name__ == "__main__":
    main()
