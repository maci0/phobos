//! Python's `str`, `repr` and type names of JSON values, which Moonraker puts
//! into its messages.

const std = @import("std");
const python_float = @import("python_float.zig");

/// CPython `repr(str)`: single quotes unless the text contains `'` and not `"`,
/// then double quotes; backslash, the quote, `\n`/`\r`/`\t` are escaped, other
/// control characters use `\x`, and so do invalid UTF-8 bytes (where Python has
/// a lone surrogate). Other non-ASCII characters pass unchanged, also the few
/// that Python calls not printable.
pub fn writeString(w: *std.Io.Writer, text: []const u8) std.Io.Writer.Error!void {
    const quote: u8 = if (std.mem.findScalar(u8, text, '\'') != null and std.mem.findScalar(u8, text, '"') == null) '"' else '\'';
    try w.writeByte(quote);
    var i: usize = 0;
    while (i < text.len) {
        const b = text[i];
        const len: usize = if (b < 0x80) 1 else valid: {
            const n = std.unicode.utf8ByteSequenceLength(b) catch break :valid 0;
            break :valid if (i + n <= text.len and std.unicode.utf8ValidateSlice(text[i..][0..n])) n else 0;
        };
        switch (b) {
            '\\' => try w.writeAll("\\\\"),
            '\n' => try w.writeAll("\\n"),
            '\r' => try w.writeAll("\\r"),
            '\t' => try w.writeAll("\\t"),
            else => if (b == quote)
                try w.writeAll(&.{ '\\', b })
            else if (b < 0x20 or b == 0x7f or len == 0)
                try w.print("\\x{x:0>2}", .{b})
            else if (b == 0xc2 and text[i + 1] < 0xa0)
                try w.print("\\x{x:0>2}", .{text[i + 1]}) // U+0080 to U+009F
            else
                try w.writeAll(text[i..][0..len]),
        }
        i += @max(len, 1);
    }
    try w.writeByte(quote);
}

/// `repr(value)`. The caller bounds the depth of `value`.
pub fn write(w: *std.Io.Writer, value: std.json.Value) std.Io.Writer.Error!void {
    switch (value) {
        .null => try w.writeAll("None"),
        .bool => |b| try w.writeAll(if (b) "True" else "False"),
        .integer => |i| try w.print("{d}", .{i}),
        .float => |f| try python_float.write(w, f),
        .number_string => |s| try w.writeAll(s),
        .string => |s| try writeString(w, s),
        .array => |a| {
            try w.writeByte('[');
            for (a.items, 0..) |item, i| {
                if (i > 0) try w.writeAll(", ");
                try write(w, item);
            }
            try w.writeByte(']');
        },
        .object => |o| {
            try w.writeByte('{');
            for (o.keys(), o.values(), 0..) |key, item, i| {
                if (i > 0) try w.writeAll(", ");
                try writeString(w, key);
                try w.writeAll(": ");
                try write(w, item);
            }
            try w.writeByte('}');
        },
    }
}

/// `{f}` argument that prints `str(value)`: a string as it is, the rest as
/// `repr`.
pub const Str = struct {
    value: std.json.Value,

    pub fn format(self: Str, w: *std.Io.Writer) std.Io.Writer.Error!void {
        if (self.value == .string) return w.writeAll(self.value.string);
        try write(w, self.value);
    }
};

/// `{f}` argument that prints `repr(text)`.
pub const Quoted = struct {
    text: []const u8,

    pub fn format(self: Quoted, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try writeString(w, self.text);
    }
};

/// `type(value).__name__`.
pub fn typeName(value: std.json.Value) []const u8 {
    return switch (value) {
        .null => "NoneType",
        .bool => "bool",
        .integer, .number_string => "int",
        .float => "float",
        .string => "str",
        .array => "list",
        .object => "dict",
    };
}

const testing = std.testing;

test "writeString matches Python repr" {
    for ([_][2][]const u8{
        .{ "a.py", "'a.py'" },
        .{ "", "''" },
        .{ "it's", "\"it's\"" },
        .{ "it's \"x\"", "'it\\'s \"x\"'" },
        .{ "a\\b\n\r\t\x01\x7f", "'a\\\\b\\n\\r\\t\\x01\\x7f'" },
        .{ "\u{e9}\u{85}\u{a0}\u{1f600}", "'\u{e9}\\x85\u{a0}\u{1f600}'" },
        .{ "\xff\xc3", "'\\xff\\xc3'" },
    }) |case| {
        var buf: [64]u8 = undefined;
        try testing.expectEqualStrings(case[1], try std.mem.print(&buf, "{f}", .{Quoted{ .text = case[0] }}));
    }
}

test "values print as Python str, with their type names" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    for ([_][3][]const u8{
        .{ "null", "None", "NoneType" },
        .{ "true", "True", "bool" },
        .{ "-5", "-5", "int" },
        .{ "99999999999999999999", "99999999999999999999", "int" },
        .{ "2.0", "2.0", "float" },
        .{ "\"it's\"", "it's", "str" },
        .{ "[1,\"a'b\",[]]", "[1, \"a'b\", []]", "list" },
        .{ "{\"a\":null,\"b\":false}", "{'a': None, 'b': False}", "dict" },
    }) |case| {
        const value = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), case[0], .{});
        var buf: [64]u8 = undefined;
        try testing.expectEqualStrings(case[1], try std.mem.print(&buf, "{f}", .{Str{ .value = value }}));
        try testing.expectEqualStrings(case[2], typeName(value));
    }
}

test "fuzz writeString: valid UTF-8 without control characters, for any bytes" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *testing.Smith) !void {
            var buf: [48]u8 = undefined;
            const text = buf[0..smith.slice(&buf)];
            var out: [48 * 4 + 2]u8 = undefined;
            const repr = try std.mem.print(&out, "{f}", .{Quoted{ .text = text }});
            try testing.expect(std.unicode.utf8ValidateSlice(repr));
            try testing.expect(repr.len >= 2 and repr[0] == repr[repr.len - 1]);
            for (repr) |b| try testing.expect(b >= 0x20 and b != 0x7f);
        }
    }.run, .{});
}

test "fuzz write prints any parsed value" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *testing.Smith) !void {
            var buf: [64]u8 = undefined;
            const parsed = std.json.parseFromSlice(std.json.Value, testing.allocator, buf[0..smith.slice(&buf)], .{}) catch return;
            defer parsed.deinit();
            var out: std.Io.Writer.Allocating = .init(testing.allocator);
            defer out.deinit();
            try write(&out.writer, parsed.value);
            try testing.expect(out.written().len > 0);
            try testing.expect(typeName(parsed.value).len > 0);
        }
    }.run, .{});
}
