#!/usr/bin/env python3
"""Draw the phobos wordmark and symbol, and the pictures made from them.

Inputs: site/moon/radius.bin, the shape of Phobos that moon.py makes from the elevation
model, and the colours in site/tokens.css. The moon is seen from Mars, as in moon.js.

Writes assets/brand/*.svg, site/favicon.svg and site/partials/wordmark.html. With
--pictures also the PNG files: assets/brand/pictures.html in headless Chromium.

Usage:
  python3 tools/site/mark.py [--check] [--pictures] [--layers FILE]
"""

from __future__ import annotations

import argparse
import functools
import http.server
import json
import math
import os
import re
import shutil
import struct
import subprocess
import sys
import tempfile
import threading
from pathlib import Path
from typing import override

ROOT = Path(__file__).resolve().parents[2]
SHAPE = ROOT / "site/moon/radius.bin"

# Idle memory on an Adventurer 5M, KiB: phobos v0.2.3 and Moonraker (docs/MEMORY.md).
# The moon has this share of the area of its disc, wherever the two are drawn.
SHARE = 4512 / 37536
SHARE_TOLERANCE = 0.0002

# Layout of radius.bin, as in moon.py and moon.js.
GRID_W, GRID_H, RADIUS_FLOOR = 129, 65, 8000

# Units of the drawing: every round letter is a disc of radius 100, y points down.
R = 100.0
TILT = math.radians(14)
WAVES = 10  # detail of the outline: harmonics of its radius
POINTS = 30
STEM = 62.0
RISE = 88.0  # ascender and descender
FOOT = 197.0  # the h stands 3 higher than round letters, which look shorter
GAPS = (19, 15, 19, 9, 8)  # round pairs stand closer than round beside straight
# Offsets of the moon in p, o, b, o: one pass, left to right and climbing.
PASS = ((-25, 11), (-8, 4), (9, -4), (25, -11))
H_MOON = 104.0
CUT, BAR, REACH, LIFT = 30.0, 42.0, 14.0, 3.0  # the two cuts of the s
SYMBOL_MOON = (118.0, 86.0)

# Name in pictures.html, output, width and height in CSS pixels, pixel density.
PICTURES = (
    ("banner", "assets/banner.png", 880, 400, 2),
    ("social", "site/social.png", 1280, 640, 1),
    ("icon", "site/icon-180.png", 180, 180, 1),
    ("mark", "assets/brand/mark.png", 880, 340, 2),
    ("colours", "assets/brand/colours.png", 880, 420, 2),
)

Point = tuple[float, float]
Curve = tuple[Point, Point, Point, Point]


def silhouette(bins: int = 720) -> list[float]:
    """Distance from the centre to the outline, counterclockwise from the right."""
    heights = struct.unpack(f"<{GRID_W * GRID_H}H", SHAPE.read_bytes())

    def seen(row: int, col: int) -> Point:
        lat = math.pi * (0.5 - row / (GRID_H - 1))
        lon = math.pi * (2 * col / (GRID_W - 1) - 1)
        r = heights[row * GRID_W + col] + RADIUS_FLOOR
        return r * math.cos(lat) * math.sin(lon), r * math.sin(lat)

    reach = [0.0] * bins
    step = math.tau / bins

    def edge(a: Point, b: Point) -> None:
        start = math.atan2(a[1], a[0])
        turn = math.remainder(math.atan2(b[1], b[0]) - start, math.tau)
        low, high = sorted((start, start + turn))
        cross = a[0] * b[1] - a[1] * b[0]
        for k in range(math.ceil(low / step), math.floor(high / step) + 1):
            c, s = math.cos(k * step), math.sin(k * step)
            across = c * (b[1] - a[1]) - s * (b[0] - a[0])
            if across:
                reach[k % bins] = max(reach[k % bins], cross / across)

    for row in range(GRID_H - 1):
        for col in range(GRID_W - 1):
            here, right = seen(row, col), seen(row, col + 1)
            below = seen(row + 1, col)
            edge(here, right)
            edge(here, below)
            edge(right, below)
    return reach


def bend(a: Point, b: Point, c: Point, d: Point) -> Curve:
    """Curve from b to c that runs on smoothly from a and to d (Catmull-Rom)."""
    leave = (b[0] + (c[0] - a[0]) / 6, b[1] + (c[1] - a[1]) / 6)
    arrive = (c[0] - (d[0] - b[0]) / 6, c[1] - (d[1] - b[1]) / 6)
    return b, leave, arrive, c


def ring(p: list[Point]) -> list[Curve]:
    n = len(p)
    return [bend(p[i - 1], p[i], p[(i + 1) % n], p[(i + 2) % n]) for i in range(n)]


def area_and_centre(curves: list[Curve], steps: int = 24) -> tuple[float, Point]:
    points = []
    for curve in curves:
        for i in range(steps):
            t, u = i / steps, 1 - i / steps
            weights = (u**3, 3 * u * u * t, 3 * u * t * t, t**3)
            points.append(
                tuple(
                    sum(w * p[axis] for w, p in zip(weights, curve, strict=True))
                    for axis in (0, 1)
                )
            )
    area = x = y = 0.0
    for (x0, y0), (x1, y1) in zip(points, points[1:] + points[:1], strict=True):
        cross = x0 * y1 - x1 * y0
        area += cross / 2
        x += (x0 + x1) * cross / 6
        y += (y0 + y1) * cross / 6
    return abs(area), (x / area, y / area)


def drawn_share(curves: list[Curve]) -> float:
    """Share of the disc as written to the files, with one decimal."""

    def cut(p: Point) -> Point:
        return round(p[0], 1), round(p[1], 1)

    drawn = [(cut(a), cut(b), cut(c), cut(d)) for a, b, c, d in curves]
    return area_and_centre(drawn)[0] / (math.pi * R * R)


class Moon:
    """The outline of Phobos at the size that gives it SHARE of a disc of radius R."""

    def __init__(self) -> None:
        reach = silhouette()
        n = len(reach)
        self.terms = [
            tuple(
                2 / n * sum(r * wave(math.tau * k * i / n) for i, r in enumerate(reach))
                for wave in (math.cos, math.sin)
            )
            for k in range(WAVES + 1)
        ]
        self.scale, self.centre = 1.0, (0.0, 0.0)
        area, self.centre = area_and_centre(self.curves(0, 0))
        self.scale = math.sqrt(SHARE * math.pi * R * R / area)

    def at(self, angle: float) -> Point:
        t = angle - TILT
        r = self.terms[0][0] / 2 + sum(
            a * math.cos(k * t) + b * math.sin(k * t)
            for k, (a, b) in enumerate(self.terms)
            if k
        )
        x, y = r * math.cos(angle), -r * math.sin(angle)
        return (x - self.centre[0]) * self.scale, (y - self.centre[1]) * self.scale

    def curves(self, cx: float, cy: float) -> list[Curve]:
        spots = [self.at(math.tau * i / POINTS) for i in range(POINTS)]
        return ring([(x + cx, y + cy) for x, y in spots])

    def path(self, cx: float, cy: float) -> str:
        curves = self.curves(cx, cy)
        return f"M{num(*curves[0][0])}{follow(curves)}Z"

    def arch(self, cx: float, foot: float, points: int = 14) -> tuple[Point, str]:
        """The moon standing on the foot line, open below its widest points.

        Returns where the right side leaves the moon, and the way over the top."""
        turns = [math.radians(a / 4) for a in range(1440)]
        low = max(self.at(a)[1] for a in turns)
        right = max(turns, key=lambda a: self.at(a)[0])
        left = min(turns, key=lambda a: self.at(a)[0])
        right = math.remainder(right, math.tau)
        spots = [
            self.at(right + (left - right) * i / points) for i in range(points + 1)
        ]
        top = [(x + cx, y + foot - low) for x, y in spots]
        # Mirrored neighbours at both ends make the sides leave straight down.
        before = (top[1][0], 2 * top[0][1] - top[1][1])
        after = (top[-2][0], 2 * top[-1][1] - top[-2][1])
        line = [before, *top, after]
        return top[0], follow([bend(*line[i : i + 4]) for i in range(points)])


def num(*values: float) -> str:
    return " ".join(f"{round(v, 1) + 0.0:.1f}".removesuffix(".0") for v in values)


def follow(curves: list[Curve]) -> str:
    _, leave, arrive, end = curves[0]
    first = f"C{num(*leave, *arrive, *end)}"
    return first + "".join(f"S{num(*c[2], *c[3])}" for c in curves[1:])


def disc(cx: float, cy: float) -> str:
    arc = f"a{num(R, R)} 0 1 1"
    return f"M{num(cx - R, cy)}{arc} {num(2 * R)} 0{arc} {num(-2 * R)} 0Z"


def letter_s(x: float) -> str:
    """A disc with two level cuts. They sit a little high, so the top looks lighter."""
    mid = R - LIFT
    top, bottom = mid - BAR / 2, mid + BAR / 2
    end, arc = CUT / 2, f"A{num(R, R)} 0 0 1"

    def rim(y: float, side: int) -> float:
        return x + R + side * math.sqrt(R * R - (y - R) ** 2)

    upper, lower = x + R - REACH + end, x + R + REACH - end
    turn = f"A{num(end, end)} 0 0 0"
    return (
        f"M{num(rim(top - CUT, 1), top - CUT)}H{num(upper)}{turn} {num(upper, top)}"
        f"H{num(rim(top, 1))}{arc} {num(rim(bottom + CUT, -1), bottom + CUT)}"
        f"H{num(lower)}{turn} {num(lower, bottom)}"
        f"H{num(rim(bottom, -1))}{arc} {num(rim(top - CUT, 1), top - CUT)}Z"
    )


def wordmark(moon: Moon) -> tuple[list[tuple[str, str]], list[Point], float]:
    """Letters without their moons, the centres of the moons, and the width."""
    x = [0.0]
    for gap in GAPS:
        x.append(x[-1] + 2 * R + gap)
    p, h, o, b, o2, s = x
    joint = R - math.sqrt(R * R - (R - STEM) ** 2)  # where a stem meets its disc
    big, small = f"A{num(R, R)} 0 1 1", f"A{num(R, R)} 0 0 1"
    side, over = moon.arch(h + H_MOON, FOOT)
    letter_p = (
        f"M{num(p, R)}{big} {num(p + STEM, 2 * R - joint)}"
        f"V{num(2 * R + RISE)}H{num(p)}Z"
    )
    letter_h = (
        f"M{num(h, -RISE)}H{num(h + STEM)}V{num(joint)}{small} {num(h + 2 * R, R)}"
        f"V{num(FOOT)}H{num(side[0])}V{num(side[1])}{over}V{num(FOOT)}H{num(h)}Z"
    )
    letter_b = f"M{num(b, -RISE)}H{num(b + STEM)}V{num(joint)}{big} {num(b, R)}Z"
    letters = [
        ("p", letter_p),
        ("h", letter_h),
        ("o", disc(o + R, R)),
        ("b", letter_b),
        ("o", disc(o2 + R, R)),
        ("s", letter_s(s)),
    ]
    moons = [
        (left + R + dx, R + dy)
        for left, (dx, dy) in zip((p, o, b, o2), PASS, strict=True)
    ]
    return letters, moons, s + 2 * R


def colour(name: str) -> str:
    tokens = (ROOT / "site/tokens.css").read_text()
    match = re.search(rf"--{name}: (#[0-9a-f]{{6}});", tokens)
    if match is None:
        raise ValueError(f"site/tokens.css has no --{name}")
    return match.group(1)


def file(view: str, body: str) -> str:
    return (
        f'<svg xmlns="http://www.w3.org/2000/svg" viewBox="{view}">'
        f"<title>phobos</title>{body}</svg>\n"
    )


def shape(fill: str, path: str) -> str:
    return f'<path fill="{fill}" fill-rule="evenodd" d="{path}"/>'


def drawings() -> tuple[dict[str, str], dict[str, object]]:
    """Every generated text file by path, and the wordmark in parts for animation."""
    moon = Moon()
    letters, moons, width = wordmark(moon)
    for at in (*moons, SYMBOL_MOON):
        share = drawn_share(moon.curves(*at))
        if abs(share - SHARE) > SHARE_TOLERANCE:
            raise ValueError(f"a moon has {share:.4%} of its disc, not {SHARE:.4%}")

    view = f"0 {num(-RISE, width, 2 * (R + RISE))}"
    word = "".join(d for _, d in letters) + "".join(moon.path(*at) for at in moons)
    crossing = moon.path(*SYMBOL_MOON)
    symbol, square = disc(R, R) + crossing, f"0 0 {num(2 * R, 2 * R)}"
    sky, sun, basalt = colour("sky"), colour("sun"), colour("basalt")
    transit = shape(sun, disc(R, R)) + shape(basalt, crossing)
    # The disc is 14 of 16 pixels wide, so its edges fall on whole pixels in a tab.
    ground = f'<path fill="{sky}" d="M0 0h16v16H0z"/>'
    tab = f'{ground}<g transform="translate(1 1)scale(.07)">{transit}</g>'
    files = {
        "assets/brand/wordmark.svg": file(view, shape(basalt, word)),
        "assets/brand/wordmark-on-dark.svg": file(view, shape(sun, word)),
        "assets/brand/symbol.svg": file(square, shape(basalt, symbol)),
        "assets/brand/symbol-on-dark.svg": file(square, shape(sun, symbol)),
        "assets/brand/symbol-colour.svg": file(square, transit),
        "site/favicon.svg": file("0 0 16 16", tab),
        "site/partials/wordmark.html": (
            f'<svg class="wordmark" viewBox="{view}" role="img" aria-label="phobos">'
            f'{shape("currentColor", word)}</svg>\n'
        ),
    }
    layers: dict[str, object] = {
        "viewBox": view,
        "letters": letters,
        "moons": [{"cx": x, "cy": y} for x, y in moons],
        "moon": moon.path(0, 0),
        "width": width,
    }
    return files, layers


class QuietHandler(http.server.SimpleHTTPRequestHandler):
    @override
    def log_request(self, code: int | str = "-", size: int | str = "-") -> None:
        pass


def pictures() -> None:
    browser = os.environ.get("CHROMIUM") or shutil.which("chromium")
    if not browser:
        raise FileNotFoundError("Chromium not found: set CHROMIUM to its path")
    handler = functools.partial(QuietHandler, directory=str(ROOT))
    server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), handler)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    page = f"http://127.0.0.1:{server.server_port}/assets/brand/pictures.html"
    try:
        for name, output, width, height, density in PICTURES:
            with tempfile.TemporaryDirectory(prefix="phobos-mark-") as profile:
                subprocess.run(
                    [
                        browser,
                        "--headless=new",
                        "--hide-scrollbars",
                        "--use-angle=swiftshader",
                        "--enable-unsafe-swiftshader",
                        "--disable-gpu-rasterization",
                        f"--user-data-dir={profile}",
                        f"--force-device-scale-factor={density}",
                        f"--window-size={width},{height}",
                        "--virtual-time-budget=5000",
                        f"--screenshot={ROOT / output}",
                        f"{page}#{name}",
                    ],
                    check=True,
                    timeout=120,
                    capture_output=True,
                )
            print(f"{output}: {(ROOT / output).stat().st_size:,} bytes")
    finally:
        server.shutdown()


def main() -> int:
    parser = argparse.ArgumentParser(description=(__doc__ or "").split("\n", 1)[0])
    parser.add_argument(
        "--check", action="store_true", help="exit 1 if a drawing on disk differs"
    )
    parser.add_argument(
        "--pictures", action="store_true", help="also render the PNG files"
    )
    parser.add_argument(
        "--layers", type=Path, metavar="FILE", help="also write the parts as JSON"
    )
    args = parser.parse_args()

    files, layers = drawings()
    if args.check:
        stale = [
            name
            for name, text in files.items()
            if not (ROOT / name).is_file() or (ROOT / name).read_text() != text
        ]
        for name in stale:
            print(f"{name}: differs from what mark.py draws", file=sys.stderr)
        return 1 if stale else 0
    for name, text in files.items():
        (ROOT / name).write_text(text)
        print(f"{name}: {len(text):,} bytes")
    if args.layers:
        args.layers.write_text(json.dumps(layers, indent=1))
    if args.pictures:
        pictures()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
