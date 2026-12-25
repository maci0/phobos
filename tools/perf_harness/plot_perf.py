"""Plot matched trials from measured Vegeta and process samples."""

from __future__ import annotations

import argparse
import functools
import hashlib
import io
import json
import math
import statistics
import textwrap
from collections import Counter
from dataclasses import dataclass
from pathlib import Path
from typing import TYPE_CHECKING

if TYPE_CHECKING:
    from collections.abc import Sequence

    from matplotlib.axes import Axes
    from matplotlib.figure import Figure
    from matplotlib.text import Text

BACKENDS = ("phobos", "moonraker")
NAMES = ("phobos", "Moonraker")

# Names for the workload identifiers of the recorded studies, in reading order.
WORKLOADS = {
    "info": "Server info",
    "independent": "Mixed reads",
    "history": "Job history",
    "database64k": "64 KiB database item",
    "klippy-config": "Large Klipper config",
}

# Same values as site/tokens.css.
SKY = "#7db0dc"
SUN = "#fff6dc"
DUST = "#d9a77f"
BASALT = "#14110f"
COLORS = (BASALT, SUN)

# Static Latin cuts of Geologica 1.010: matplotlib reads neither WOFF2 nor the
# weight axis of a variable font.
FONTS = Path(__file__).resolve().parent / "fonts"
REGULAR, HEAVY = 400, 800
CAPITAL = 0.7

# Pixels at the width GitHub gives a picture in a document. The files hold twice
# as many.
WIDTH = 880
EDGE = 40
HEAD = 144
LINE = 27
BAR = 24
GAP = 9
SHORTEST_RANGE = 5
RANGE_NOTE = "lowest to highest, if long enough to see."


@dataclass(frozen=True)
class Trial:
    backend: str
    workload: str
    repetition: int
    requested_rate: float
    duration_seconds: float
    throughput: float
    success: float
    p99_ms: float
    cpu_percent: float
    rss_mib: float


def field(value: object, key: str) -> object:
    if not isinstance(value, dict) or key not in value:
        raise ValueError(f"missing measurement: {key}")
    return value[key]


def number(value: object, key: str) -> float:
    item = field(value, key)
    if isinstance(item, bool) or not isinstance(item, (int, float)):
        raise TypeError(f"measurement must be numeric: {key}")
    result = float(item)
    if not math.isfinite(result) or result < 0:
        raise ValueError(f"measurement must be finite and nonnegative: {key}")
    return result


def text(value: object, key: str) -> str:
    item = field(value, key)
    if not isinstance(item, str) or not item:
        raise ValueError(f"measurement must be a nonempty string: {key}")
    return item


def load_trials(path: Path) -> list[Trial]:
    values = json.loads(path.read_text())
    if not isinstance(values, list) or not values:
        raise ValueError("summary must contain measured trials")
    trials = []
    for value in values:
        report = field(value, "vegeta")
        latencies = field(report, "latencies")
        process = field(value, "process")
        repetition = number(value, "repetition")
        duration = number(value, "duration_seconds")
        success = number(report, "success")
        if (
            repetition != int(repetition)
            or repetition < 1
            or duration == 0
            or success > 1
        ):
            raise ValueError("invalid repetition, duration or success fraction")
        trials.append(
            Trial(
                backend=text(value, "backend"),
                workload=text(value, "workload"),
                repetition=int(repetition),
                requested_rate=number(value, "requested_rate"),
                duration_seconds=duration,
                throughput=number(report, "throughput"),
                success=success,
                p99_ms=number(latencies, "99th") / 1e6,
                cpu_percent=number(process, "cpu_percent_one_core"),
                rss_mib=number(process, "rss_kib_max") / 1024,
            )
        )
    if {trial.backend for trial in trials} != set(BACKENDS):
        raise ValueError("both phobos and moonraker measurements are required")
    seen: set[tuple[str, str, int]] = set()
    for trial in trials:
        key = (trial.backend, trial.workload, trial.repetition)
        if key in seen:
            raise ValueError("duplicate measured trial")
        seen.add(key)
    for workload in {trial.workload for trial in trials}:
        rows = [trial for trial in trials if trial.workload == workload]
        if len({(trial.requested_rate, trial.duration_seconds) for trial in rows}) != 1:
            raise ValueError(f"unmatched rate or duration: {workload}")
        repetitions = [
            {trial.repetition for trial in rows if trial.backend == backend}
            for backend in BACKENDS
        ]
        if not repetitions[0] or repetitions[0] != repetitions[1]:
            raise ValueError(f"unmatched repetitions: {workload}")
    return trials


@dataclass(frozen=True)
class Bar:
    median: float
    low: float
    high: float


@dataclass(frozen=True)
class Row:
    lines: tuple[str, ...]
    bars: tuple[Bar, ...]


@functools.cache
def load_fonts() -> None:
    from matplotlib import font_manager

    for weight in (REGULAR, HEAVY):
        font_manager.fontManager.addfont(FONTS / f"geologica-{weight}.ttf")


def write(
    ax: Axes, x: float, y: float, words: str, size: int = 20, weight: int = REGULAR
) -> Text:
    """Write one line whose capitals are centered on y."""
    return ax.text(
        x,
        y + CAPITAL / 2 * size,
        words,
        color=BASALT,
        family="Geologica",
        size=size * 0.72,
        weight=weight,
        parse_math=False,
    )


def width(words: Text) -> float:
    return words.get_window_extent().width


def box(ax: Axes, x: float, y: float, size: tuple[float, float], color: str) -> None:
    from matplotlib.patches import Rectangle

    ax.add_patch(Rectangle((x, y), *size, facecolor=color, linewidth=0))


def page(
    title: str, lead: str, body: int, source: str, notes: Sequence[str]
) -> tuple[Figure, Axes]:
    """Lay out all text around `body` empty pixels below HEAD.

    The axes count pixels from the top left corner.
    """
    from matplotlib.backends.backend_agg import FigureCanvasAgg
    from matplotlib.figure import Figure

    load_fonts()
    lines = [(line, HEAVY) for line in textwrap.wrap(source, 70)]
    lines += [(note, REGULAR) for note in notes]
    ground = HEAD + body
    height = ground + LINE * len(lines) + 36
    fig = Figure(figsize=(WIDTH / 100, height / 100), dpi=100, facecolor=SKY)
    FigureCanvasAgg(fig)
    ax = fig.add_axes((0, 0, 1, 1), xlim=(0, WIDTH), ylim=(height, 0))
    ax.set_axis_off()
    write(ax, EDGE, 58, title, 40, HEAVY)
    write(ax, EDGE, 102, lead)
    box(ax, 0, ground, (WIDTH, height - ground), DUST)
    for index, (line, weight) in enumerate(lines):
        write(ax, EDGE, ground + 18 + LINE * (index + 0.5), line, weight=weight)
    return fig, ax


def save(fig: Figure, path: Path) -> None:
    """Write a PNG with a palette, a third of the size of matplotlib's own."""
    from PIL import Image

    pixels = io.BytesIO()
    fig.savefig(pixels, dpi=200)
    with Image.open(pixels) as image:
        flat = image.convert("RGB").quantize(64, dither=Image.Dither.NONE)
    flat.save(path, optimize=True)


def workload_name(workload: str, rate: float) -> str:
    """Name a recorded workload; an unknown identifier stays as it is."""
    kind = workload.removesuffix(f"{rate:.0f}").removesuffix("-")
    return WORKLOADS.get(kind, workload)


def workload_order(workload: str, rate: float) -> tuple[int, str, float]:
    name = workload_name(workload, rate)
    known = list(WORKLOADS.values())
    return known.index(name) if name in known else len(known), name, -rate


def value_label(value: float) -> str:
    if value == 0:
        return "0"
    return f"{value:,.0f}" if value >= 100 else f"{value:#.3g}".rstrip(".")


def measured_rows(trials: list[Trial], attribute: str) -> list[Row]:
    rates = {trial.workload: trial.requested_rate for trial in trials}
    rows = []
    for workload, rate in sorted(rates.items(), key=lambda item: workload_order(*item)):
        bars = []
        for backend in BACKENDS:
            values = [
                getattr(trial, attribute)
                for trial in trials
                if trial.backend == backend and trial.workload == workload
            ]
            bars.append(Bar(statistics.median(values), min(values), max(values)))
        load = f"{rate:,g} requests/s" if rate else "no rate limit"
        lines = (*textwrap.wrap(workload_name(workload, rate), 24), load)
        rows.append(Row(lines, tuple(bars)))
    return rows


def draw_bar(
    ax: Axes, origin: tuple[float, float], scale: float, bar: Bar, place: int
) -> float:
    """Draw a bar and the range of its trials; return the x where they end."""
    left, y = origin
    low, median, high = (left + v * scale for v in (bar.low, bar.median, bar.high))
    box(ax, left, y - BAR / 2, (median - left, BAR), COLORS[place])
    if high - low < SHORTEST_RANGE:
        return median
    thick = 1.5
    for start, end, cap, color in (
        (low, median, low, COLORS[1 - place]),
        (median, high, max(median, high - thick), BASALT),
    ):
        box(ax, start, y - thick / 2, (end - start, thick), color)
        box(ax, cap, y - 5, (min(thick, end - start), 10), color)
    return high


def draw_rows(ax: Axes, rows: list[Row], pitch: int) -> None:
    left = 0.0
    for index, row in enumerate(rows):
        for step, line in enumerate(row.lines):
            y = HEAD + pitch * index + BAR / 2 + LINE * step
            weight = REGULAR if step == len(row.lines) - 1 else HEAVY
            label = write(ax, EDGE, y, line, weight=weight)
            left = max(left, EDGE + width(label) + 28)

    longest = max(bar.high for row in rows for bar in row.bars) or 1.0
    # Name the servers once, in the first row whose bars are long enough to match.
    named = max(
        rows, key=lambda row: min(0.02, *(b.median / longest for b in row.bars))
    )
    marks: list[tuple[Bar, int, float, list[Text]]] = []
    for index, row in enumerate(rows):
        for place, bar in enumerate(row.bars):
            y = HEAD + pitch * index + BAR / 2 + LINE * place
            words = [write(ax, 0, y, value_label(bar.median), weight=HEAVY)]
            if row is named:
                name = write(ax, left + GAP, y, NAMES[place])
                if bar.median > 0.4 * longest:
                    name.set_color(COLORS[1 - place])
                else:
                    words.append(name)
            marks.append((bar, place, y, words))

    room = WIDTH - EDGE - left
    scale = min(
        (
            (room - sum(width(word) + GAP for word in words)) / bar.high
            for bar, _, _, words in marks
            if bar.high
        ),
        default=1.0,
    )
    for bar, place, y, words in marks:
        x = draw_bar(ax, (left, y), scale, bar, place)
        for word in words:
            word.set_x(x + GAP)
            x += GAP + width(word)


def render(input_path: Path, output: Path, title: str) -> None:
    trials = load_trials(input_path)
    idle_paths = [input_path.parent / backend / "idle.json" for backend in BACKENDS]
    idle_values = [json.loads(path.read_text()) for path in idle_paths]
    idle_rss = [number(value, "rss_kib_median") / 1024 for value in idle_values]
    idle_cpu = [number(value, "cpu_percent_one_core") for value in idle_values]

    output.mkdir(parents=True, exist_ok=True)
    counts = Counter(trial.workload for trial in trials if trial.backend == "phobos")
    repetitions = "/".join(str(count) for count in sorted(set(counts.values())))
    success = min(trial.success for trial in trials)
    specs = (
        (
            "throughput",
            "throughput",
            "Requests served, higher is better",
            "Successful requests per second, both servers at the same offered rate",
            None,
        ),
        (
            "latency",
            "p99_ms",
            "Reply time, lower is better",
            "Milliseconds within which 99 of 100 replies arrive (p99)",
            None,
        ),
        (
            "memory",
            "rss_mib",
            "Memory in use, lower is better",
            "Resident memory (RSS) in MiB, highest sample of each trial",
            idle_rss,
        ),
        (
            "cpu",
            "cpu_percent",
            "CPU use, lower is better",
            "Percent of one core, both servers at the same request rate",
            idle_cpu,
        ),
    )
    for filename, attribute, heading, lead, idle in specs:
        rows = measured_rows(trials, attribute)
        notes = [
            f"Bars: median of {repetitions} trials. Thin lines: {RANGE_NOTE}",
            f"Lowest request success rate: {success:.2%}.",
        ]
        if idle is not None:
            bars = tuple(Bar(value, value, value) for value in idle)
            rows.insert(0, Row(("Idle", "no requests"), bars))
            notes[-1] += " Idle: recorded baseline of each server."
        pitch = LINE * max(len(row.lines) for row in rows) + 26
        fig, ax = page(heading, lead, pitch * len(rows) + 6, title, notes)
        draw_rows(ax, rows, pitch)
        save(fig, output / f"{filename}.png")
    inputs = [input_path, *idle_paths]
    manifest = {
        path.relative_to(input_path.parent)
        .as_posix(): hashlib.sha256(path.read_bytes())
        .hexdigest()
        for path in inputs
    }
    (output / "plot-inputs.json").write_text(
        json.dumps(manifest, indent=2) + "\n", encoding="utf-8", newline=""
    )


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--input",
        type=Path,
        required=True,
        help="measured summary.json with Vegeta and process metrics",
    )
    parser.add_argument("--output-dir", type=Path, required=True)
    parser.add_argument("--title", default="host loopback, Klippy stub")
    args = parser.parse_args()
    render(args.input, args.output_dir, args.title)


if __name__ == "__main__":
    main()
