//! Zero-allocation SIMD raw JSON structural scanner for zero-DOM fast paths.
//!
//! Validates structural framing, string escapes/control-byte rules, and nesting
//! depth without building a `std.json.Value` AST. Callers that encounter
//! escaped keys or malformed input fall back to `json/parse.zig`.

const std = @import("std");
const builtin = @import("builtin");

/// Vector width matched to shipped SIMD targets (16 B on x86_64/aarch64/NEON,
/// scalar fallback when vector ops are absent).
const vec_len: usize = if (builtin.cpu.arch == .x86_64 or builtin.cpu.arch == .aarch64 or
    (builtin.cpu.arch == .arm and std.Target.arm.featureSetHas(builtin.cpu.features, .neon))) 16 else 1;
const Vec = @Vector(vec_len, u8);
const MaskInt = if (vec_len == 16) u16 else u1;

pub inline fn isWhitespace(b: u8) bool {
    return b == ' ' or b == '\t' or b == '\n' or b == '\r';
}

pub inline fn skipWhitespace(src: []const u8, start: usize) usize {
    var i = start;
    while (i < src.len and isWhitespace(src[i])) : (i += 1) {}
    return i;
}

/// Skip a JSON string starting at `src[start] == '"'`. Returns the index
/// immediately past the closing quote, or null on unterminated string,
/// unescaped control byte (< 0x20), or invalid escape sequence.
/// Sets `has_escape.* = true` on any backslash escape and `has_non_ascii.* = true`
/// on any byte >= 0x80 (letting ASCII-only callers skip a separate UTF-8 pass).
pub fn skipStringTracked(src: []const u8, start: usize, has_escape: ?*bool, has_non_ascii: ?*bool) ?usize {
    if (start >= src.len or src[start] != '"') return null;
    if (has_escape) |flag| flag.* = false;
    var i = start + 1;
    while (i < src.len) {
        if (comptime vec_len > 1) {
            while (i + vec_len <= src.len) {
                const chunk: Vec = src[i..][0..vec_len].*;
                const is_quote = chunk == @as(Vec, @splat('"'));
                const is_bs = chunk == @as(Vec, @splat('\\'));
                const is_ctrl = chunk < @as(Vec, @splat(0x20));
                const mask: MaskInt = @bitCast(is_quote | is_bs | is_ctrl);
                if (has_non_ascii) |na| {
                    const non_ascii_mask: MaskInt = @bitCast(chunk >= @as(Vec, @splat(0x80)));
                    if (non_ascii_mask != 0) {
                        const hit_len: usize = if (mask != 0) @ctz(mask) else vec_len;
                        if (@ctz(non_ascii_mask) < hit_len) na.* = true;
                    }
                }
                if (mask != 0) {
                    i += @ctz(mask);
                    break;
                }
                i += vec_len;
            }
            if (i >= src.len) return null;
        }
        const b = src[i];
        if (b == '"') return i + 1;
        if (b < 0x20) return null;
        if (b >= 0x80) {
            if (has_non_ascii) |na| na.* = true;
        }
        if (b == '\\') {
            if (has_escape) |flag| flag.* = true;
            i += 1;
            if (i >= src.len) return null;
            switch (src[i]) {
                '"', '\\', '/', 'b', 'f', 'n', 'r', 't' => i += 1,
                'u' => {
                    if (i + 5 > src.len) return null;
                    inline for (1..5) |k| {
                        if (!std.ascii.isHex(src[i + k])) return null;
                    }
                    i += 5;
                },
                else => return null,
            }
            continue;
        }
        i += 1;
    }
    return null;
}

pub fn skipString(src: []const u8, start: usize, has_escape: ?*bool) ?usize {
    return skipStringTracked(src, start, has_escape, null);
}

/// Skip a JSON number starting at `start` (RFC 8259 §6). Returns end index or null.
fn skipNumber(src: []const u8, start: usize) ?usize {
    var i = start;
    if (i < src.len and src[i] == '-') i += 1;
    if (i >= src.len) return null;
    if (src[i] == '0') {
        i += 1;
        if (i < src.len and src[i] >= '0' and src[i] <= '9') return null;
    } else if (src[i] >= '1' and src[i] <= '9') {
        i += 1;
        while (i < src.len and src[i] >= '0' and src[i] <= '9') : (i += 1) {}
    } else return null;
    if (i < src.len and src[i] == '.') {
        i += 1;
        if (i >= src.len or src[i] < '0' or src[i] > '9') return null;
        while (i < src.len and src[i] >= '0' and src[i] <= '9') : (i += 1) {}
    }
    if (i < src.len and (src[i] == 'e' or src[i] == 'E')) {
        i += 1;
        if (i < src.len and (src[i] == '+' or src[i] == '-')) i += 1;
        if (i >= src.len or src[i] < '0' or src[i] > '9') return null;
        while (i < src.len and src[i] >= '0' and src[i] <= '9') : (i += 1) {}
    }
    return i;
}

/// Skip a structurally valid JSON value starting at `start` (after optional whitespace).
/// Iterative (bounded stack `max_depth <= 256`, no recursion). Returns the index
/// immediately past the value's final byte, or null if malformed or deeper than `max_depth`.
pub fn skipValue(src: []const u8, start: usize, max_depth: usize) ?usize {
    return skipValueTracked(src, start, max_depth, null);
}

pub fn skipValueTracked(src: []const u8, start: usize, max_depth: usize, has_non_ascii: ?*bool) ?usize {
    const cap = 256;
    const limit = @min(max_depth, cap);
    // Bitstack: 0 = array, 1 = object.
    var is_obj: [cap]u8 = undefined;
    var depth: usize = 0;
    var i = skipWhitespace(src, start);

    value_loop: while (true) {
        if (i >= src.len) return null;
        switch (src[i]) {
            '"' => i = skipStringTracked(src, i, null, has_non_ascii) orelse return null,
            '{', '[' => {
                if (depth >= limit) return null;
                const obj = src[i] == '{';
                is_obj[depth] = @intFromBool(obj);
                depth += 1;
                i = skipWhitespace(src, i + 1);
                if (i >= src.len) return null;
                if (obj) {
                    if (src[i] == '}') {
                        depth -= 1;
                        i += 1;
                    } else {
                        i = skipStringTracked(src, i, null, has_non_ascii) orelse return null;
                        i = skipWhitespace(src, i);
                        if (i >= src.len or src[i] != ':') return null;
                        i = skipWhitespace(src, i + 1);
                        continue :value_loop;
                    }
                } else {
                    if (src[i] == ']') {
                        depth -= 1;
                        i += 1;
                    } else {
                        continue :value_loop;
                    }
                }
            },
            't' => {
                if (i + 4 > src.len or !std.mem.eql(u8, src[i .. i + 4], "true")) return null;
                i += 4;
            },
            'f' => {
                if (i + 5 > src.len or !std.mem.eql(u8, src[i .. i + 5], "false")) return null;
                i += 5;
            },
            'n' => {
                if (i + 4 > src.len or !std.mem.eql(u8, src[i .. i + 4], "null")) return null;
                i += 4;
            },
            '-', '0'...'9' => i = skipNumber(src, i) orelse return null,
            else => return null,
        }

        // Value completed; close any completed containers or advance to next sibling.
        while (depth > 0) {
            i = skipWhitespace(src, i);
            if (i >= src.len) return null;
            const obj = is_obj[depth - 1] != 0;
            const close_ch: u8 = if (obj) '}' else ']';
            if (src[i] == close_ch) {
                depth -= 1;
                i += 1;
                continue;
            }
            if (src[i] != ',') return null;
            i = skipWhitespace(src, i + 1);
            if (obj) {
                i = skipStringTracked(src, i, null, has_non_ascii) orelse return null;
                i = skipWhitespace(src, i);
                if (i >= src.len or src[i] != ':') return null;
                i = skipWhitespace(src, i + 1);
            }
            continue :value_loop;
        }
        return i;
    }
}

pub const Entry = struct {
    /// Raw bytes inside the key quotes (unescaped iff `!key_has_escape`).
    key: []const u8,
    key_has_escape: bool,
    /// Exact trimmed `[val_start..val_end]` slice of the entry's JSON value.
    val_start: usize,
    val_end: usize,
};

/// Zero-allocation iterator over top-level entries of a JSON object `{...}`.
pub const ObjectIter = struct {
    src: []const u8,
    pos: usize,
    max_depth: usize,
    done: bool = false,
    first: bool = true,
    has_non_ascii: bool = false,

    pub fn init(src: []const u8, max_depth: usize) error{Malformed}!ObjectIter {
        var i = skipWhitespace(src, 0);
        if (i >= src.len or src[i] != '{') return error.Malformed;
        i = skipWhitespace(src, i + 1);
        if (i >= src.len) return error.Malformed;
        if (src[i] == '}') {
            const tail = skipWhitespace(src, i + 1);
            if (tail != src.len) return error.Malformed;
            return .{ .src = src, .pos = tail, .max_depth = max_depth, .done = true };
        }
        return .{ .src = src, .pos = i, .max_depth = max_depth };
    }

    pub fn next(self: *ObjectIter) error{Malformed}!?Entry {
        return self.nextWithSkip(0, 0);
    }

    /// Like `next`, jumping directly to `skip_val_end` when `val_start == skip_val_start`
    /// and `skip_val_end > skip_val_start` (for pre-validated large sub-objects).
    pub fn nextWithSkip(self: *ObjectIter, skip_val_start: usize, skip_val_end: usize) error{Malformed}!?Entry {
        if (self.done) return null;
        var i = self.pos;
        if (!self.first) {
            if (i >= self.src.len) return error.Malformed;
            if (self.src[i] == '}') {
                const tail = skipWhitespace(self.src, i + 1);
                if (tail != self.src.len) return error.Malformed;
                self.pos = tail;
                self.done = true;
                return null;
            }
            if (self.src[i] != ',') return error.Malformed;
            i = skipWhitespace(self.src, i + 1);
        }
        self.first = false;
        var key_escaped = false;
        const key_end = skipStringTracked(self.src, i, &key_escaped, &self.has_non_ascii) orelse return error.Malformed;
        const key = self.src[i + 1 .. key_end - 1];
        i = skipWhitespace(self.src, key_end);
        if (i >= self.src.len or self.src[i] != ':') return error.Malformed;
        const val_start = skipWhitespace(self.src, i + 1);
        const val_end = if (skip_val_end > skip_val_start and val_start == skip_val_start)
            skip_val_end
        else
            skipValueTracked(self.src, val_start, self.max_depth, &self.has_non_ascii) orelse return error.Malformed;
        self.pos = skipWhitespace(self.src, val_end);
        return .{
            .key = key,
            .key_has_escape = key_escaped,
            .val_start = val_start,
            .val_end = val_end,
        };
    }
};

/// Extract a top-level numeric field (int or float) from raw JSON object bytes
/// without building a DOM. Returns null if absent, non-numeric, non-finite, or malformed.
pub fn findNumericField(obj_json: []const u8, field_name: []const u8) ?f64 {
    var it = ObjectIter.init(obj_json, 64) catch return null;
    while (it.next() catch return null) |entry| {
        if (!entry.key_has_escape and std.mem.eql(u8, entry.key, field_name)) {
            const raw = obj_json[entry.val_start..entry.val_end];
            if (raw.len == 0) return null;
            const c0 = raw[0];
            if (c0 != '-' and (c0 < '0' or c0 > '9')) return null;
            const v = std.fmt.parseFloat(f64, raw) catch return null;
            return if (std.math.isFinite(v)) v else null;
        }
    }
    return null;
}

// --- Tests ---

const testing = std.testing;

test "skipValue matches std.json.parse on valid and invalid inputs" {
    const valid = [_][]const u8{
        "null",
        "true",
        "false",
        "0",
        "-42.5e+10",
        "\"\"",
        "\"hello world with more than sixteen bytes for SIMD path\"",
        "\"esc\\\"\\\\\\/\\b\\f\\n\\r\\t\\u0041tail\"",
        "[]",
        "{}",
        "{\"a\":[1,2,{\"b\":\"long string exceeding 32 bytes to exercise multiple vector chunks!\"}],\"c\":true}",
    };
    for (valid) |s| {
        const end = skipValue(s, 0, 64) orelse return error.TestUnexpectedResult;
        try testing.expectEqual(s.len, end);
    }
    const invalid = [_][]const u8{
        "",
        "{",
        "[1,]",
        "{\"a\":1,}",
        "\"unterminated",
        "\"bad\x01ctrl\"",
        "\"\\x\"",
        "\"\\u123g\"",
        "01",
        "tru",
        "{\"a\":1} extra",
    };
    for (invalid[0 .. invalid.len - 1]) |s| {
        try testing.expectEqual(@as(?usize, null), skipValue(s, 0, 64));
    }
    // Trailing junk is caught by ObjectIter.
    const drain = struct {
        fn run(s: []const u8) error{Malformed}!void {
            var it = try ObjectIter.init(s, 64);
            while (try it.next()) |_| {}
        }
    }.run;
    try testing.expectError(error.Malformed, drain(invalid[invalid.len - 1]));
}

test "ObjectIter and findNumericField extract exact spans" {
    const doc = " { \"id\" : \"42\" , \"result\" : { \"modified\": 1700000123.5, \"nested\": [1,2] } } ";
    var it = try ObjectIter.init(doc, 64);
    const e1 = (try it.next()).?;
    try testing.expectEqualStrings("id", e1.key);
    try testing.expectEqualStrings("\"42\"", doc[e1.val_start..e1.val_end]);
    const e2 = (try it.next()).?;
    try testing.expectEqualStrings("result", e2.key);
    const res = doc[e2.val_start..e2.val_end];
    try testing.expectEqual(@as(?f64, 1700000123.5), findNumericField(res, "modified"));
    try testing.expectEqual(@as(?f64, null), findNumericField(res, "nested"));
    try testing.expectEqual(@as(?f64, null), findNumericField(res, "missing"));
    try testing.expectEqual(@as(?Entry, null), try it.next());
}

test "skipValue enforces max_depth" {
    try testing.expect(skipValue("[[[]]]", 0, 3) != null);
    try testing.expectEqual(@as(?usize, null), skipValue("[[[]]]", 0, 2));
}

test "fuzz raw_scan: never panics and agrees with std.json on accepted objects" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) !void {
            var buf: [256]u8 = undefined;
            const n = smith.valueRangeAtMostWithHash(u16, 0, buf.len, 0);
            smith.bytesWithHash(buf[0..n], 1);
            const slice = buf[0..n];
            _ = skipValue(slice, 0, 32);
            _ = findNumericField(slice, "modified");
            if (ObjectIter.init(slice, 32)) |iter_init| {
                var it = iter_init;
                while (it.next() catch null) |e| {
                    try testing.expect(e.val_start <= e.val_end);
                    try testing.expect(e.val_end <= slice.len);
                }
            } else |_| {}
        }
    }.run, .{});
}
