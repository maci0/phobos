//! Config error set and configparser boolean spellings used by
//! confighelper.zig.
const std = @import("std");
const unicode_case = @import("../util/unicode_case.zig");

pub const Error = error{
    NoSection,
    NoOption,
    ParseError,
    InvalidValue,
    OutOfMemory,
};

/// Parse a boolean from configparser-compatible strings.
/// Returns null if the value is unrecognised.
pub fn parseBool(raw: []const u8) ?bool {
    const v = unicode_case.trim(raw);
    // Python configparser compares the lowered value; fold beyond ASCII
    // so e.g. a long-s or ligature spelling matches like .lower()/.upper().
    inline for (.{ "true", "yes", "1", "on" }) |tok| {
        if (unicode_case.eqlFoldToken(v, tok)) return true;
    }
    inline for (.{ "false", "no", "0", "off" }) |tok| {
        if (unicode_case.eqlFoldToken(v, tok)) return false;
    }
    return null;
}

// --- Tests ---

test "parseBool: true spellings" {
    for (&[_][]const u8{ "true", "True", "TRUE", "yes", "YES", "Yes", "1", "on", "ON", "On" }) |s| {
        try std.testing.expect(parseBool(s).? == true);
    }
}

test "parseBool: false spellings" {
    for (&[_][]const u8{ "false", "False", "FALSE", "no", "NO", "No", "0", "off", "OFF", "Off" }) |s| {
        try std.testing.expect(parseBool(s).? == false);
    }
}

test "parseBool: Unicode whitespace around token accepted like Python" {
    try std.testing.expect(parseBool("\u{a0}true\u{3000}").? == true);
    try std.testing.expect(parseBool("\u{2003}off\u{a0}").? == false);
}

test "parseBool: Python-folded spellings (long s, ligature) match" {
    try std.testing.expect(parseBool("fal\u{17f}e").? == false);
    try std.testing.expect(parseBool("o\u{fb00}").? == false);
    try std.testing.expect(parseBool("tru\u{212a}") == null);
}

test "parseBool: invalid returns null" {
    try std.testing.expect(parseBool("maybe") == null);
    try std.testing.expect(parseBool("") == null);
    try std.testing.expect(parseBool("2") == null);
}

test "fuzz parseBool: never panics on arbitrary input" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var buf: [256]u8 = undefined;
            smith.bytesWithHash(&buf, 0);
            // Use only the first 32 bytes as the "value" to keep it sane-ish.
            const val = buf[0..@min(32, buf.len)];
            _ = parseBool(val);
        }
    }.run, .{});
}
