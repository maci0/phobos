//! Request argument readers with Moonraker's `WebRequest` rules (common.py
//! `_get_converted_arg` and `_parse_list`). Handlers receive their arguments as
//! a JSON object: HTTP query values arrive as strings, JSON bodies and JSON-RPC
//! params keep their JSON types.
//!
//! A missing key, or params that are not an object, reads as null from the
//! `optional*` readers and fails `required` with `error.InvalidParams`. A
//! present value, JSON null included, must convert; a failed conversion is
//! `error.InvalidParams` (HTTP 400, as Moonraker's `ServerError` default). Both
//! give Moonraker's text to the reply (`util/error_text.zig`).
//!
//! - `bool`: a JSON bool, or "true"/"false" in any case.
//! - `i64`: Python `int()`: an integer, a bool (0 or 1), a float truncated
//!   toward zero, or a base-10 string with an optional sign, surrounding
//!   Unicode whitespace, Unicode decimal digits (e.g. Arabic-Indic or
//!   fullwidth) and single `_` separators between digits. "5.0" fails. Values
//!   outside the i64 range fail.
//! - `f64`: Python `float()`: a number, a bool, or a decimal string with
//!   optional exponent, "inf", "infinity" or "nan", surrounding Unicode
//!   whitespace and Unicode decimal digits.
//!   Hexadecimal strings fail.
//! - `[]const u8`: a JSON string only. Moonraker `str()`-converts any value,
//!   but every phobos caller needs text, and `str()` of the other JSON types
//!   yields Python reprs ("None", "True", "[1]") that name no file, namespace
//!   or device; phobos rejects them instead.
//! - `std.json.Value`: Moonraker `get`: any value, unconverted.
//! - `optionalList`: `get_list` with `str` items: an array of strings, or a
//!   string split on ',' with each item trimmed and empty items dropped.
const std = @import("std");
const jv = @import("value.zig");
const unicode_case = @import("../util/unicode_case.zig");
const error_text = @import("../util/error_text.zig");
const python_repr = @import("../util/python_repr.zig");

pub const Error = error{InvalidParams};

/// The converted value at `key`, or null when the key is absent.
pub fn optional(comptime T: type, params: std.json.Value, key: []const u8) Error!?T {
    const v = lookup(params, key) orelse return null;
    if (T == std.json.Value) return v;
    return convert(T, v) catch |err| switch (T) {
        // Without the value, which may be a password.
        []const u8 => error_text.fail(err, "Invalid value received for argument '{s}'.  Expected str type, received {s}", .{ key, python_repr.typeName(v) }),
        else => error_text.fail(err, "Unable to convert argument [{s}] to <class '{s}'>: value received: {f}", .{ key, switch (T) {
            bool => "bool",
            i64 => "int",
            f64 => "float",
            else => comptime unreachable,
        }, python_repr.Str{ .value = v } }),
    };
}

fn convert(comptime T: type, v: std.json.Value) Error!T {
    return switch (T) {
        []const u8 => if (v == .string) v.string else error.InvalidParams,
        bool => switch (v) {
            .bool => |b| b,
            .string => |s| if (unicode_case.eqlFoldToken(s, "true")) true else if (unicode_case.eqlFoldToken(s, "false")) false else error.InvalidParams,
            else => error.InvalidParams,
        },
        i64 => switch (v) {
            .integer => |i| i,
            .bool => |b| @intFromBool(b),
            .float => |f| jv.floatToInt(f) orelse error.InvalidParams,
            .string, .number_string => |s| try parseInt(s),
            else => error.InvalidParams,
        },
        f64 => switch (v) {
            .float => |f| f,
            .integer => |i| @floatFromInt(i),
            .bool => |b| @floatFromInt(@intFromBool(b)),
            .string, .number_string => |s| try parseFloat(s),
            else => error.InvalidParams,
        },
        else => @compileError("unsupported parameter type " ++ @typeName(T)),
    };
}

/// The converted value at `key`; an absent key is `error.InvalidParams`.
pub fn required(comptime T: type, params: std.json.Value, key: []const u8) Error!T {
    return (try optional(T, params, key)) orelse missing(key);
}

/// `error.InvalidParams` for an argument that the request must have.
pub fn missing(key: []const u8) Error {
    return error_text.fail(error.InvalidParams, "No data for argument: {s}", .{key});
}

/// Moonraker `get_list(key)` items, or null when the key is absent. Split
/// strings borrow `params`; the returned slice is allocated in `alloc`.
pub fn optionalList(alloc: std.mem.Allocator, params: std.json.Value, key: []const u8) (Error || std.mem.Allocator.Error)!?[]const []const u8 {
    const v = lookup(params, key) orelse return null;
    var items: std.ArrayList([]const u8) = .empty;
    errdefer items.deinit(alloc);
    switch (v) {
        .array => |a| {
            try items.ensureTotalCapacityPrecise(alloc, a.items.len);
            for (a.items) |item| {
                if (item != .string) return error_text.fail(error.InvalidParams, "Invalid list format for argument '{s}', expected all values to be of type str.", .{key});
                items.appendAssumeCapacity(item.string);
            }
        },
        .string => |s| {
            var it = std.mem.splitScalar(u8, s, ',');
            while (it.next()) |part| {
                const trimmed = unicode_case.trim(part);
                if (trimmed.len > 0) try items.append(alloc, trimmed);
            }
        },
        else => return error_text.fail(error.InvalidParams, "Invalid value received for argument '{s}'.  Expected List type, received {s}", .{ key, python_repr.typeName(v) }),
    }
    return try items.toOwnedSlice(alloc);
}

/// `optionalList`; an absent key is `error.InvalidParams`.
pub fn requiredList(alloc: std.mem.Allocator, params: std.json.Value, key: []const u8) (Error || std.mem.Allocator.Error)![]const []const u8 {
    return (try optionalList(alloc, params, key)) orelse missing(key);
}

fn lookup(params: std.json.Value, key: []const u8) ?std.json.Value {
    return if (params == .object) params.object.get(key) else null;
}

fn parseInt(s: []const u8) Error!i64 {
    const t = unicode_case.trim(s);
    try validateSeparators(t);
    // Python `int()` accepts Unicode decimal digits; spell them in ASCII
    // (dropping validated `_` separators) for `std.fmt.parseInt`.
    var buf: [128]u8 = undefined;
    if (t.len > buf.len) {
        // Still need Nd digits past the stack buffer: parse via fallback.
        return parseIntLong(t);
    }
    const ascii = unicode_case.asciiDigits(t, &buf) orelse t;
    return std.fmt.parseInt(i64, ascii, 10) catch error.InvalidParams;
}

fn parseIntLong(t: []const u8) Error!i64 {
    // Long digit strings (separators already validated): count
    // significant digits, then accumulate only the fitting tail.
    var i: usize = 0;
    var neg = false;
    if (t.len > 0 and (t[0] == '+' or t[0] == '-')) {
        neg = t[0] == '-';
        i = 1;
    }
    if (i >= t.len) return error.InvalidParams;
    var sig_start: usize = i;
    var digits: usize = 0;
    var j = i;
    while (j < t.len) {
        const len = unicode_case.firstCodepointLen(t[j..]);
        if (len == 0) return error.InvalidParams;
        const cp = std.unicode.utf8Decode(t[j..][0..len]) catch return error.InvalidParams;
        j += len;
        if (cp == '_') continue;
        const d = unicode_case.decimalDigit(cp) orelse return error.InvalidParams;
        if (d != 0 or digits > 0) {
            if (digits == 0) sig_start = j - len;
            digits += 1;
            if (digits > 19) return error.InvalidParams;
        }
    }
    if (digits == 0) return 0;
    // Accumulate the significant tail (at most 19 digits) with checks.
    var acc: u64 = 0;
    var k = sig_start;
    while (k < t.len) {
        const len = unicode_case.firstCodepointLen(t[k..]);
        const cp = std.unicode.utf8Decode(t[k..][0..len]) catch return error.InvalidParams;
        k += len;
        if (cp == '_') continue;
        const d: u64 = unicode_case.decimalDigit(cp) orelse return error.InvalidParams;
        acc = acc * 10 + d;
        if (acc > @as(u64, @intCast(std.math.maxInt(i64))) + @intFromBool(neg)) return error.InvalidParams;
    }
    if (neg) {
        if (acc == @as(u64, @intCast(std.math.maxInt(i64))) + 1) return std.math.minInt(i64);
        return -@as(i64, @intCast(acc));
    }
    return @intCast(acc);
}

fn parseFloat(s: []const u8) Error!f64 {
    const t = unicode_case.trim(s);
    try validateSeparators(t);
    if (std.mem.findAny(u8, t, "xX") != null) return error.InvalidParams;
    var buf: [512]u8 = undefined;
    if (t.len > buf.len) {
        // Extremely long literals: Nd digits cannot be spelled on the
        // stack. Strip leading sign/zeros is not safe for floats with
        // exponents; reject rather than misparse (Python would accept).
        // Such lengths exceed any legitimate query value.
        if (std.unicode.utf8ValidateSlice(t) and hasNonAsciiDigit(t)) return error.InvalidParams;
        return std.fmt.parseFloat(f64, t) catch error.InvalidParams;
    }
    const ascii = unicode_case.asciiDigits(t, &buf) orelse t;
    return std.fmt.parseFloat(f64, ascii) catch error.InvalidParams;
}

fn hasNonAsciiDigit(t: []const u8) bool {
    var i: usize = 0;
    while (i < t.len) {
        const len = unicode_case.firstCodepointLen(t[i..]);
        if (len == 0) return false;
        const cp = std.unicode.utf8Decode(t[i..][0..len]) catch return false;
        if (cp >= 0x80 and unicode_case.decimalDigit(cp) != null) return true;
        i += len;
    }
    return false;
}

// Python permits underscores only between decimal digits (Nd, not only
// ASCII), so "١_٢" is valid while "_1", "1_", "1__2" and "1_.5" are not.
fn validateSeparators(text: []const u8) Error!void {
    var prev_digit = false;
    var i: usize = 0;
    while (i < text.len) {
        const len = unicode_case.firstCodepointLen(text[i..]);
        if (len == 0) {
            // Invalid byte: not a digit, not a separator (parse rejects).
            prev_digit = false;
            i += 1;
            continue;
        }
        const cp = std.unicode.utf8Decode(text[i..][0..len]) catch {
            prev_digit = false;
            i += 1;
            continue;
        };
        if (cp == '_') {
            if (!prev_digit) return error.InvalidParams;
            // Next code point must be a decimal digit.
            const next_at = i + len;
            if (next_at >= text.len) return error.InvalidParams;
            const nlen = unicode_case.firstCodepointLen(text[next_at..]);
            if (nlen == 0) return error.InvalidParams;
            const ncp = std.unicode.utf8Decode(text[next_at..][0..nlen]) catch return error.InvalidParams;
            if (unicode_case.decimalDigit(ncp) == null) return error.InvalidParams;
            prev_digit = false;
        } else {
            prev_digit = unicode_case.decimalDigit(cp) != null;
        }
        i += len;
    }
}

// --- Tests ---

const testing = std.testing;

fn testParams(alloc: std.mem.Allocator, json: []const u8) !std.json.Parsed(std.json.Value) {
    return std.json.parseFromSlice(std.json.Value, alloc, json, .{});
}

test "optional and required: absent keys and non-object params" {
    const p = try testParams(testing.allocator, "{\"a\":\"x\"}");
    defer p.deinit();
    inline for (.{ std.json.Value, []const u8, bool, i64, f64 }) |T| {
        try testing.expectEqual(null, try optional(T, p.value, "missing"));
        try testing.expectEqual(null, try optional(T, .null, "a"));
        try testing.expectError(error.InvalidParams, required(T, p.value, "missing"));
        try testing.expectError(error.InvalidParams, required(T, .{ .array = .init(testing.allocator) }, "a"));
    }
    try testing.expectEqualStrings("x", try required([]const u8, p.value, "a"));
}

test "raw value: any JSON value, null included" {
    const p = try testParams(testing.allocator, "{\"n\":null,\"o\":{\"a\":1}}");
    defer p.deinit();
    try testing.expectEqual(.null, std.meta.activeTag((try optional(std.json.Value, p.value, "n")).?));
    try testing.expectEqual(1, (try required(std.json.Value, p.value, "o")).object.get("a").?.integer);
}

test "string: only JSON strings, null is present" {
    const p = try testParams(testing.allocator,
        \\{"s":"text","e":"","n":null,"i":5,"b":true,"l":["a"],"o":{}}
    );
    defer p.deinit();
    try testing.expectEqualStrings("text", (try optional([]const u8, p.value, "s")).?);
    try testing.expectEqualStrings("", (try optional([]const u8, p.value, "e")).?);
    for ([_][]const u8{ "n", "i", "b", "l", "o" }) |k|
        try testing.expectError(error.InvalidParams, optional([]const u8, p.value, k));
}

test "bool: JSON bools and case-insensitive true/false strings" {
    const p = try testParams(testing.allocator,
        \\{"t":true,"f":false,"ts":"TRUE","fs":"False","one":"1","i":1,"n":null,"y":"yes","sp":" true"}
    );
    defer p.deinit();
    try testing.expectEqual(true, try required(bool, p.value, "t"));
    try testing.expectEqual(false, try required(bool, p.value, "f"));
    try testing.expectEqual(true, try required(bool, p.value, "ts"));
    try testing.expectEqual(false, try required(bool, p.value, "fs"));
    const folded = try testParams(testing.allocator, "{\"ls\":\"fal\\u017fe\",\"lig\":\"o\\ufb00\"}");
    defer folded.deinit();
    try testing.expectEqual(false, try required(bool, folded.value, "ls"));
    try testing.expectError(error.InvalidParams, optional(bool, folded.value, "lig"));
    for ([_][]const u8{ "one", "i", "n", "y", "sp" }) |k|
        try testing.expectError(error.InvalidParams, optional(bool, p.value, k));
}

test "int: Python int() conversions" {
    const p = try testParams(testing.allocator,
        \\{"i":-7,"s":"5","ws":" +12\n","us":"1_000","f":2.9,"nf":-2.9,"b":true,
        \\ "dec":"5.0","dus":"1__0","lus":"_1","hex":"0x10","e":"","n":null,"l":[1],
        \\ "big":"9223372036854775808","bigj":9223372036854775808,"inf":1e400}
    );
    defer p.deinit();
    try testing.expectEqual(-7, try required(i64, p.value, "i"));
    try testing.expectEqual(5, try required(i64, p.value, "s"));
    try testing.expectEqual(12, try required(i64, p.value, "ws"));
    try testing.expectEqual(1000, try required(i64, p.value, "us"));
    try testing.expectEqual(2, try required(i64, p.value, "f"));
    try testing.expectEqual(-2, try required(i64, p.value, "nf"));
    try testing.expectEqual(1, try required(i64, p.value, "b"));
    for ([_][]const u8{ "dec", "dus", "lus", "hex", "e", "n", "l", "big", "bigj", "inf" }) |k|
        try testing.expectError(error.InvalidParams, optional(i64, p.value, k));
}

test "float: Python float() conversions" {
    const p = try testParams(testing.allocator,
        \\{"f":2.5,"i":3,"s":"2.5","ws":"\t-1e3 ","us":"1_0.5","inf":"-Infinity","nan":"nan",
        \\ "b":false,"big":1e400,"hex":"0x1p3","e":"","n":null,"w":"1.5x","o":{}}
    );
    defer p.deinit();
    try testing.expectEqual(2.5, try required(f64, p.value, "f"));
    try testing.expectEqual(3, try required(f64, p.value, "i"));
    try testing.expectEqual(2.5, try required(f64, p.value, "s"));
    try testing.expectEqual(-1000, try required(f64, p.value, "ws"));
    try testing.expectEqual(10.5, try required(f64, p.value, "us"));
    try testing.expectEqual(-std.math.inf(f64), try required(f64, p.value, "inf"));
    try testing.expect(std.math.isNan(try required(f64, p.value, "nan")));
    try testing.expectEqual(0, try required(f64, p.value, "b"));
    try testing.expectEqual(std.math.inf(f64), try required(f64, p.value, "big"));
    for ([_][]const u8{ "hex", "e", "n", "w", "o" }) |k|
        try testing.expectError(error.InvalidParams, optional(f64, p.value, k));
}

test "optionalList: arrays of strings and comma-separated strings" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const p = try testParams(a,
        \\{"arr":["a.gcode","b c"],"csv":" a.gcode, ,b c ,","empty":"","ea":[],"mixed":["a",1],"num":5,"n":null}
    );
    try testing.expectEqual(null, try optionalList(a, p.value, "missing"));
    try testing.expectEqual(null, try optionalList(a, .null, "arr"));
    for ([_][]const u8{ "arr", "csv" }) |k| {
        const items = (try optionalList(a, p.value, k)).?;
        try testing.expectEqual(2, items.len);
        try testing.expectEqualStrings("a.gcode", items[0]);
        try testing.expectEqualStrings("b c", items[1]);
    }
    try testing.expectEqual(0, (try optionalList(a, p.value, "empty")).?.len);
    try testing.expectEqual(0, (try optionalList(a, p.value, "ea")).?.len);
    for ([_][]const u8{ "mixed", "num", "n" }) |k|
        try testing.expectError(error.InvalidParams, optionalList(a, p.value, k));
}

test "failed arguments give Moonraker's text" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const p = (try testParams(a,
        \\{"n":null,"s":"No","l":[1,"a'b"],"secret":[1]}
    )).value;
    const Case = struct {
        fn check(comptime T: type, params: std.json.Value, key: []const u8, want: []const u8) !void {
            try testing.expectError(error.InvalidParams, required(T, params, key));
            try testing.expectEqualStrings(want, error_text.take(error.InvalidParams).?.text);
        }
    };
    inline for (.{ std.json.Value, []const u8, bool, i64, f64 }) |T| try Case.check(T, p, "gone", "No data for argument: gone");
    try Case.check(i64, p, "n", "Unable to convert argument [n] to <class 'int'>: value received: None");
    try Case.check(f64, p, "l", "Unable to convert argument [l] to <class 'float'>: value received: [1, \"a'b\"]");
    try Case.check(bool, p, "s", "Unable to convert argument [s] to <class 'bool'>: value received: No");
    try Case.check([]const u8, p, "secret", "Invalid value received for argument 'secret'.  Expected str type, received list");

    try testing.expectError(error.InvalidParams, requiredList(a, p, "gone"));
    try testing.expectEqualStrings("No data for argument: gone", error_text.take(error.InvalidParams).?.text);
    try testing.expectError(error.InvalidParams, requiredList(a, p, "l"));
    try testing.expectEqualStrings("Invalid list format for argument 'l', expected all values to be of type str.", error_text.take(error.InvalidParams).?.text);
    try testing.expectError(error.InvalidParams, requiredList(a, p, "n"));
    try testing.expectEqualStrings("Invalid value received for argument 'n'.  Expected List type, received NoneType", error_text.take(error.InvalidParams).?.text);
    try testing.expectEqualStrings("No", (try requiredList(a, p, "s"))[0]);
}

test "numeric and list strings trim Unicode whitespace like Python" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var fields: std.json.ObjectMap = .empty;
    try fields.put(a, "int", .{ .string = "\u{a0}\u{3000}12\u{a0}" });
    try fields.put(a, "float", .{ .string = "\u{2003}1.5\u{202f}" });
    try fields.put(a, "list", .{ .string = "\u{a0}a.gcode\u{3000}, b\u{a0}" });
    const params: std.json.Value = .{ .object = fields };
    try testing.expectEqual(12, try required(i64, params, "int"));
    try testing.expectEqual(1.5, try required(f64, params, "float"));
    const items = (try optionalList(a, params, "list")).?;
    try testing.expectEqual(2, items.len);
    try testing.expectEqualStrings("a.gcode", items[0]);
    try testing.expectEqualStrings("b", items[1]);
}

test "numeric strings accept Unicode decimal digits like Python" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cases = [_]struct { int_text: []const u8, int_want: i64, float_text: []const u8, float_want: f64 }{
        .{ .int_text = "\u{661}\u{662}\u{663}", .int_want = 123, .float_text = "\u{661}\u{662}\u{663}", .float_want = 123 },
        .{ .int_text = "\u{ff11}\u{ff12}\u{ff13}", .int_want = 123, .float_text = "\u{ff11}.5", .float_want = 1.5 },
        .{ .int_text = "-\u{661}\u{662}", .int_want = -12, .float_text = "-\u{ff11}\u{ff12}", .float_want = -12 },
        .{ .int_text = "\u{661}_\u{662}", .int_want = 12, .float_text = "\u{661}.\u{662}e\u{663}", .float_want = 1.2e3 },
        .{ .int_text = "\u{967}\u{968}\u{969}", .int_want = 123, .float_text = "\u{967}e\u{967}", .float_want = 10 },
    };
    for (cases) |c| {
        var fields: std.json.ObjectMap = .empty;
        try fields.put(a, "i", .{ .string = c.int_text });
        try fields.put(a, "f", .{ .string = c.float_text });
        const params: std.json.Value = .{ .object = fields };
        try testing.expectEqual(c.int_want, try required(i64, params, "i"));
        try testing.expectEqual(c.float_want, try required(f64, params, "f"));
    }
    // Non-Nd numerics and misplaced underscores stay rejected.
    for ([_][]const u8{ "\u{b2}", "\u{bd}", "\u{661}__\u{662}", "_\u{661}", "\u{661}_" }) |text| {
        var fields: std.json.ObjectMap = .empty;
        try fields.put(a, "v", .{ .string = text });
        const params: std.json.Value = .{ .object = fields };
        try testing.expectError(error.InvalidParams, required(i64, params, "v"));
        try testing.expectError(error.InvalidParams, required(f64, params, "v"));
    }
    // "١.5" is a valid float but not an int, as in Python.
    {
        var fields: std.json.ObjectMap = .empty;
        try fields.put(a, "v", .{ .string = "\u{661}.5" });
        const params: std.json.Value = .{ .object = fields };
        try testing.expectError(error.InvalidParams, required(i64, params, "v"));
        try testing.expectEqual(@as(f64, 1.5), try required(f64, params, "v"));
    }
    // Python rejects fullwidth punctuation (only Nd digits are folded).
    for ([_][]const u8{ "\u{ff11}\u{ff0e}\u{ff15}", "\u{ff0d}1", "\u{ff11}\u{ff45}3" }) |text| {
        var fields: std.json.ObjectMap = .empty;
        try fields.put(a, "f", .{ .string = text });
        const params: std.json.Value = .{ .object = fields };
        try testing.expectError(error.InvalidParams, required(f64, params, "f"));
    }
}

test "optionalList releases its slice on allocation failure" {
    const p = try testParams(testing.allocator, "{\"csv\":\"a,b,c,d,e,f,g,h,i\",\"arr\":[\"a\",\"b\"]}");
    defer p.deinit();
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn run(alloc: std.mem.Allocator, params: std.json.Value) !void {
            for ([_][]const u8{ "csv", "arr" }) |k| {
                const items = (try optionalList(alloc, params, k)).?;
                alloc.free(items);
            }
        }
    }.run, .{p.value});
}

test "numeric strings reject underscores outside digit separators" {
    for ([_][]const u8{ "_1", "1_", "1__0", "1_.0", "1._0", "1_e3", "1e_3", "1e+_3" }) |text| {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        var fields: std.json.ObjectMap = .empty;
        try fields.put(arena.allocator(), "value", .{ .string = text });
        const params: std.json.Value = .{ .object = fields };
        try testing.expectError(error.InvalidParams, required(i64, params, "value"));
        try testing.expectError(error.InvalidParams, required(f64, params, "value"));
    }
}

/// One fuzzed argument value: a string of fuzzed bytes or a fuzzed scalar.
fn fuzzValue(smith: *testing.Smith, buf: []u8) std.json.Value {
    return switch (smith.valueRangeAtMost(u8, 0, 4)) {
        0 => .{ .string = buf[0..smith.slice(buf)] },
        1 => .{ .integer = smith.value(i64) },
        2 => .{ .float = @bitCast(smith.value(u64)) },
        3 => .{ .bool = smith.value(bool) },
        else => .null,
    };
}

test "fuzz optional and required agree and convert consistently" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *testing.Smith) !void {
            var buf: [24]u8 = undefined;
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            var obj: std.json.ObjectMap = .empty;
            try obj.put(arena.allocator(), "k", fuzzValue(smith, &buf));
            const params: std.json.Value = .{ .object = obj };
            inline for (.{ std.json.Value, []const u8, bool, i64, f64 }) |T| {
                if (optional(T, params, "k")) |opt| {
                    const req = try required(T, params, "k");
                    switch (T) {
                        std.json.Value => try testing.expectEqual(std.meta.activeTag(params.object.get("k").?), std.meta.activeTag(req)),
                        f64 => try testing.expectEqual(@as(u64, @bitCast(opt.?)), @as(u64, @bitCast(req))),
                        else => try testing.expectEqual(opt.?, req),
                    }
                } else |_| try testing.expectError(error.InvalidParams, required(T, params, "k"));
            }
            if (optional(i64, params, "k") catch null) |i| if (params.object.get("k").? == .string) {
                // A converted string is a decimal integer: float() reads it too.
                try testing.expectEqual(@as(f64, @floatFromInt(i)), try required(f64, params, "k"));
            };
        }
    }.run, .{});
}

test "fuzz optionalList returns trimmed non-empty items" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *testing.Smith) !void {
            var buf: [48]u8 = undefined;
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            var obj: std.json.ObjectMap = .empty;
            try obj.put(arena.allocator(), "k", fuzzValue(smith, &buf));
            const items = (optionalList(testing.allocator, .{ .object = obj }, "k") catch |err| {
                try testing.expectEqual(error.InvalidParams, err);
                return;
            }).?;
            defer testing.allocator.free(items);
            for (items) |item| {
                try testing.expect(item.len > 0);
                try testing.expect(std.mem.findScalar(u8, item, ',') == null);
                try testing.expectEqualStrings(std.mem.trim(u8, item, &std.ascii.whitespace), item);
            }
        }
    }.run, .{});
}

test "fuzz parseIntLong: long numeric strings match the short spelling parse" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *testing.Smith) !void {
            // >128 bytes after trim, so parseInt takes parseIntLong, which
            // the short-string fuzz harness (24-byte values) never reaches.
            var buf: [256]u8 = undefined;
            var w: usize = 0;
            const len = 130 + smith.valueRangeAtMost(u32, 0, 60);
            while (w < len) {
                switch (smith.valueRangeAtMost(u8, 0, 9)) {
                    0 => {
                        buf[w] = '0';
                        w += 1;
                    },
                    1...8 => {
                        buf[w] = '1' + smith.valueRangeAtMost(u8, 0, 7);
                        w += 1;
                    },
                    9 => {
                        buf[w] = '_';
                        w += 1;
                    },
                    else => unreachable,
                }
            }
            // A few structure mutations: sign, separator, junk, space, Nd lead.
            var edits = smith.valueRangeAtMost(u32, 0, 4);
            while (edits > 0) : (edits -= 1) {
                const at = smith.valueRangeAtMost(u32, 0, @intCast(len - 1));
                switch (smith.valueRangeAtMost(u8, 0, 3)) {
                    0 => buf[at] = if (at == 0) '-' else '_',
                    1 => buf[at] = 'x',
                    2 => buf[at] = ' ',
                    else => buf[at] = 0xD9,
                }
            }
            const text = buf[0..len];
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            var obj: std.json.ObjectMap = .empty;
            try obj.put(arena.allocator(), "k", .{ .string = text });
            const params: std.json.Value = .{ .object = obj };
            const got = optional(i64, params, "k");
            const t = unicode_case.trim(text);
            // Differential: with separators valid, parseIntLong must agree
            // with stdlib parsing of the folded ASCII spelling.
            validateSeparators(t) catch {
                try testing.expectError(error.InvalidParams, got);
                return checkAgree(params, got);
            };
            {
                var spell_buf: [256]u8 = undefined;
                const spelling = unicode_case.asciiDigits(t, &spell_buf) orelse t;
                const want = std.fmt.parseInt(i64, spelling, 10) catch null;
                if (want) |v| {
                    try testing.expectEqual(v, (try got).?);
                    try testing.expectEqual(@as(f64, @floatFromInt(v)), try required(f64, params, "k"));
                } else {
                    try testing.expectError(error.InvalidParams, got);
                }
            }
            return checkAgree(params, got);
        }

        fn checkAgree(params: std.json.Value, got: Error!?i64) !void {
            if (got) |opt| {
                try testing.expectEqual(opt.?, try required(i64, params, "k"));
            } else |_| {
                try testing.expectError(error.InvalidParams, required(i64, params, "k"));
            }
        }
    }.run, .{});
}
