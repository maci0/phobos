"""Every configuration section phobos reads belongs to a component it reports.

Clients start their power, sensor, spool and other panels only for a name in
`server.info` components, so a section type missing there hides the feature.
"""

from __future__ import annotations

import pathlib
import random
import re
import string

TEST_BLOCK = re.compile(r"^test\b(?:[^\n]*\}$|.*?^\}$)", re.MULTILINE | re.DOTALL)
SOURCE = pathlib.Path(__file__).resolve().parents[3] / "src"

# How the shipped code names a section: by lookup, by the prefix of its
# `[<type> <name>]` sections, or in the loader table in app.zig.
READS = re.compile(
    r'\bhasSection\("(\w+)"\)'
    r'|\.get\w*\("(\w+)", "\w+"\)'
    r'|startsWith\(u8, sect\w*, "(\w+) "\)'
    r'|^\s*const prefix = "(\w+) ";'
    r'|^\s*\.\{ "(\w+)", add\w*Section \},',
    re.MULTILINE,
)

NOT_COMPONENTS = {
    "server": "Moonraker does not report the server itself",
    "history_field": "read by the history component",
    "klipper_estimator": "a section of the estimator's own file",
}


def sections_read(source: str) -> set[str]:
    """Section types that shipped Zig code reads."""
    return {name for match in READS.findall(TEST_BLOCK.sub("", source)) for name in match if name}


def reported(methods: str) -> set[str]:
    """Component names `server.info` can report."""
    always = re.search(r"^pub const components = .*?\{\n(.*?)^\};", methods, re.MULTILINE | re.DOTALL)
    optional = re.search(r"^pub const OptionalComponent = enum \{\n(.*?)\n\n    const", methods, re.MULTILINE | re.DOTALL)
    assert always
    assert optional
    return set(re.findall(r'"(\w+)"', always[1])) | set(re.findall(r"^    (\w+),$", optional[1], re.MULTILINE))


def test_every_section_belongs_to_a_reported_component():
    read = set().union(*(sections_read(p.read_text()) for p in SOURCE.rglob("*.zig") if "testutil" not in p.parts))
    assert {"power", "button", "sensor", "wled", "notifier", "spoolman", "mqtt"} <= read
    names = reported((SOURCE / "server/methods.zig").read_text())
    assert read - names - NOT_COMPONENTS.keys() == set(), "add it to OptionalComponent in src/server/methods.zig"
    assert NOT_COMPONENTS.keys() <= read - names


def test_sections_read_finds_each_form():
    source = """
fn load(cfg: *Config) void {
    if (cfg.hasSection("one")) {}
    _ = cfg.getInt("two", "baud");
    if (std.mem.startsWith(u8, section, "three ")) {}
    const prefix = "four ";
    const loaders = .{
        .{ "five", addFiveSection },
    };
    _ = map.get("other");
}
test "ignored" {
    _ = cfg.hasSection("six");
}
"""
    assert sections_read(source) == {"one", "two", "three", "four", "five"}


def test_fuzz_sections_read():
    rng = random.Random(0)
    pieces = ['hasSection("', '.get("', '", "', '")', "test ", "{", "}", "\n", '"', "\\", *string.ascii_lowercase]
    for _ in range(500):
        noise = "".join(rng.choices(pieces, k=rng.randrange(80)))
        assert all(re.fullmatch(r"\w+", name) for name in sections_read(noise))
        assert "power" in sections_read('_ = cfg.hasSection("power");\n' + noise)
