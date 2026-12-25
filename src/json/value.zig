//! Helpers over std.json: JSON-RPC envelopes, depth guard, owned deep copies,
//! checked float conversion.
const std = @import("std");

/// Dynamic API values with vectorized plain ASCII and buffered UTF-8 strings.
/// Escapes, punctuation, options and scalar formatting follow std.json.
pub const StringifyValue = struct {
    value: std.json.Value,

    pub fn jsonStringify(self: @This(), stream: *std.json.Stringify) std.Io.Writer.Error!void {
        switch (self.value) {
            .string => |text| {
                if (!stream.options.escape_unicode and !stream.options.emit_strings_as_arrays) {
                    const kind = classifyAscii(text);
                    if (kind == .plain) {
                        try stream.beginWriteRaw();
                        try stream.writer.writeByte('"');
                        try stream.writer.writeAll(text);
                        try stream.writer.writeByte('"');
                        stream.endWriteRaw();
                        return;
                    }
                    if (text.len >= string_buffer_size and (kind == .needs_escape or std.unicode.utf8ValidateSlice(text))) {
                        try writeLongString(stream, text);
                        return;
                    }
                }
                try stream.write(text);
            },
            .array => |items| {
                try stream.beginArray();
                for (items.items) |item| try stream.write(StringifyValue{ .value = item });
                try stream.endArray();
            },
            .object => |object| {
                try stream.beginObject();
                const fast_keys = !stream.options.escape_unicode and !stream.options.emit_strings_as_arrays;
                var it = object.iterator();
                while (it.next()) |entry| {
                    const key = entry.key_ptr.*;
                    if (fast_keys and classifyAscii(key) == .plain) {
                        try stream.beginObjectFieldRaw();
                        try stream.writer.writeByte('"');
                        try stream.writer.writeAll(key);
                        try stream.writer.writeByte('"');
                        stream.endObjectFieldRaw();
                    } else {
                        try stream.objectField(key);
                    }
                    try stream.write(StringifyValue{ .value = entry.value_ptr.* });
                }
                try stream.endObject();
            },
            .null, .bool, .integer, .float, .number_string => try stream.write(self.value),
        }
    }
};

const string_buffer_size = 1024;
const StringEscape = struct { bytes: [6]u8 = @splat(0), len: u3 = 0 };
// Derive JSON's 34 mandatory escapes from the standard encoder at compile time.
const string_escapes: [128]StringEscape = blk: {
    @setEvalBranchQuota(10000);
    var table: [128]StringEscape = @splat(.{});
    for (&table, 0..) |*entry, byte| {
        if (byte >= 0x20 and byte != '"' and byte != '\\') continue;
        var writer = std.Io.Writer.fixed(&entry.bytes);
        std.json.Stringify.encodeJsonStringChars(&.{byte}, .{}, &writer) catch unreachable;
        entry.len = @intCast(writer.end);
    }
    break :blk table;
};

fn findJsonSpecial(comptime width: usize, chunk: *const [width]u8) usize {
    const Vector = @Vector(width, u8);
    const bytes: Vector = chunk.*;
    const special = (bytes < @as(Vector, @splat(0x20))) |
        (bytes == @as(Vector, @splat('"'))) |
        (bytes == @as(Vector, @splat('\\')));
    const mask: @Int(.unsigned, width) = @bitCast(special);
    return @ctz(mask);
}

fn writeLongString(stream: *std.json.Stringify, text: []const u8) std.Io.Writer.Error!void {
    const width = std.simd.suggestVectorLength(u8) orelse return writeBufferedString(stream, text);
    if (stream.writer.buffer.len < width + 6) return writeBufferedString(stream, text);
    try stream.beginWriteRaw();
    try stream.writer.writeByte('"');
    var offset: usize = 0;
    while (text.len - offset >= width) {
        const plain = findJsonSpecial(width, text[offset..][0..width]);
        const escape = if (plain < width) string_escapes[text[offset + plain]] else StringEscape{};
        const written = plain + escape.len;
        const output = try stream.writer.writableSliceGreedy(@max(width, written));
        @memcpy(output[0..width], text[offset..][0..width]);
        offset += plain;
        if (plain < width) {
            if (escape.len == 2)
                @memcpy(output[plain..][0..2], escape.bytes[0..2])
            else
                @memcpy(output[plain..][0..6], &escape.bytes);
            offset += 1;
        }
        stream.writer.advance(written);
    }
    for (text[offset..]) |byte| {
        if (byte < 0x20 or byte == '"' or byte == '\\') {
            const escape = string_escapes[byte];
            try stream.writer.writeAll(escape.bytes[0..escape.len]);
        } else try stream.writer.writeByte(byte);
    }
    try stream.writer.writeByte('"');
    stream.endWriteRaw();
}

fn writeBufferedString(stream: *std.json.Stringify, text: []const u8) std.Io.Writer.Error!void {
    try stream.beginWriteRaw();
    try stream.writer.writeByte('"');
    var buffer: [string_buffer_size]u8 = undefined;
    var used: usize = 0;
    var offset: usize = 0;
    if (std.simd.suggestVectorLength(u8)) |width| {
        while (text.len - offset >= width) {
            if (buffer.len - used < width + 6) {
                try stream.writer.writeAll(buffer[0..used]);
                used = 0;
            }
            const plain = findJsonSpecial(width, text[offset..][0..width]);
            @memcpy(buffer[used..][0..width], text[offset..][0..width]);
            used += plain;
            offset += plain;
            if (plain < width) {
                const escape = string_escapes[text[offset]];
                @memcpy(buffer[used..][0..6], &escape.bytes);
                used += escape.len;
                offset += 1;
            }
        }
    }
    for (text[offset..]) |byte| {
        if (used > buffer.len - 6) {
            try stream.writer.writeAll(buffer[0..used]);
            used = 0;
        }
        if (byte < 0x20 or byte == '"' or byte == '\\') {
            const escape = string_escapes[byte];
            @memcpy(buffer[used..][0..6], &escape.bytes);
            used += escape.len;
        } else {
            buffer[used] = byte;
            used += 1;
        }
    }
    try stream.writer.writeAll(buffer[0..used]);
    try stream.writer.writeByte('"');
    stream.endWriteRaw();
}

const AsciiKind = enum { plain, needs_escape, non_ascii };

fn classifyAscii(text: []const u8) AsciiKind {
    var has_escape = false;
    var offset: usize = 0;
    if (std.simd.suggestVectorLength(u8)) |width| {
        const Vector = @Vector(width, u8);
        while (text.len - offset >= width) : (offset += width) {
            const bytes: Vector = text[offset..][0..width].*;
            if (@reduce(.Or, bytes >= @as(Vector, @splat(0x80)))) return .non_ascii;
            if (!has_escape) {
                const special = (bytes < @as(Vector, @splat(0x20))) |
                    (bytes == @as(Vector, @splat('"'))) |
                    (bytes == @as(Vector, @splat('\\')));
                has_escape = @reduce(.Or, special);
            }
        }
    }
    for (text[offset..]) |byte| {
        if (byte >= 0x80) return .non_ascii;
        if (byte < 0x20 or byte == '"' or byte == '\\') has_escape = true;
    }
    return if (has_escape) .needs_escape else .plain;
}

test "StringifyValue matches std.json for every byte at vector boundaries and options" {
    const alloc = std.testing.allocator;
    var text: [2049]u8 = @splat('x');
    for ([_]usize{ 0, 1, 15, 16, 17, 31, 32, 33, 63, 64, 65, 127, 128, 129, 1023, 1024, 1025, 2048, 2049 }) |len| {
        for (0..256) |byte| {
            for ([_]usize{ 0, len / 2, len -| 1 }) |position| {
                if (len > 0) text[position] = @intCast(byte);
                defer if (len > 0) {
                    text[position] = 'x';
                };
                const value: std.json.Value = .{ .string = text[0..len] };
                // Invalid UTF-8 is emitted as a byte array by std.json.
                for ([_]std.json.Stringify.Options{ .{}, .{ .emit_strings_as_arrays = true } }) |options| {
                    const expected = try std.json.Stringify.valueAlloc(alloc, value, options);
                    defer alloc.free(expected);
                    const actual = try std.json.Stringify.valueAlloc(alloc, StringifyValue{ .value = value }, options);
                    defer alloc.free(actual);
                    try std.testing.expectEqualStrings(expected, actual);
                }
            }
        }
    }
}

test "StringifyValue buffers escaped UTF-8 across blocks and propagates short writes" {
    const alloc = std.testing.allocator;
    const line = "M117 \"quoted\"\\\n\ré水😀\x00\x01\t";
    var text: [line.len * 200]u8 = undefined;
    for (0..200) |index| @memcpy(text[index * line.len ..][0..line.len], line);
    const value: std.json.Value = .{ .string = &text };
    for ([_]std.json.Stringify.Options{ .{}, .{ .whitespace = .indent_2 }, .{ .escape_unicode = true }, .{ .emit_strings_as_arrays = true } }) |options| {
        const expected = try std.json.Stringify.valueAlloc(alloc, value, options);
        defer alloc.free(expected);
        const actual = try std.json.Stringify.valueAlloc(alloc, StringifyValue{ .value = value }, options);
        defer alloc.free(actual);
        try std.testing.expectEqualStrings(expected, actual);
    }
    var bytes: [4096]u8 = undefined;
    for ([_]usize{ 0, 1, 16, 1024, bytes.len }) |len| {
        var writer = std.Io.Writer.fixed(bytes[0..len]);
        try std.testing.expectError(error.WriteFailed, std.json.Stringify.value(StringifyValue{ .value = value }, .{}, &writer));
    }
}

test "StringifyValue fits every exact output buffer at vector boundaries" {
    const a = std.testing.allocator;
    var text: [2049]u8 = @splat('x');
    for ([_]usize{ 1024, 1025, 1039, 1040, 1041, text.len }) |len| {
        for ([_]u8{ '\n', 0, '"', '\\' }) |special| {
            for (0..len) |i| text[i] = if (i % 17 == 0) special else 'x';
            const value: std.json.Value = .{ .string = text[0..len] };
            const expected = try std.json.Stringify.valueAlloc(a, value, .{});
            defer a.free(expected);
            for (0..23) |extra| {
                const output = try a.alloc(u8, expected.len + extra);
                defer a.free(output);
                var writer = std.Io.Writer.fixed(output);
                try std.json.Stringify.value(StringifyValue{ .value = value }, .{}, &writer);
                try std.testing.expectEqualStrings(expected, output[0..writer.end]);
            }
        }
    }
}

test "StringifyValue escapes land exactly on the compiled lane width" {
    // The output must equal std.json's at whatever width this binary was
    // built with (shipped x86_64/aarch64 baseline and cortex_a7: 16; native
    // host: 32; no-vector profiles: scalar tail). Fixed 16/32 boundary lists
    // cannot place a special on the last/first lane of a binary built for
    // another width, so derive positions from the compiled width. A null width
    // uses 16 to place specials around the start of the scalar tail.
    const a = std.testing.allocator;
    const width = std.simd.suggestVectorLength(u8) orelse 16;
    var text: [4096]u8 = @splat('x');
    // Valid UTF-8 (é is 2 bytes) of at least string_buffer_size with a special
    // byte, so plainAscii is false and writeLongString takes the lane path
    // whenever a vector width exists and the writer buffer is large enough.
    const len = @max(2049, 3 * width + 65);
    for ([_]u8{ '\n', '"', '\\', 0 }) |special| {
        for ([_]usize{ width - 1, width, width + 1, 2 * width - 1, 2 * width, len - 1 }) |position| {
            for (0..len) |i| text[i] = 'x';
            @memcpy(text[100..102], "é");
            text[position] = special;
            const value: std.json.Value = .{ .string = text[0..len] };
            const expected = try std.json.Stringify.valueAlloc(a, value, .{});
            defer a.free(expected);
            const actual = try std.json.Stringify.valueAlloc(a, StringifyValue{ .value = value }, .{});
            defer a.free(actual);
            try std.testing.expectEqualStrings(expected, actual);
            // Large fixed buffer: writer.buffer.len >= width + 6, so this
            // is the writeLongString lane path, not writeBufferedString.
            var output: [16384]u8 = undefined;
            var writer = std.Io.Writer.fixed(&output);
            try std.json.Stringify.value(StringifyValue{ .value = value }, .{}, &writer);
            try std.testing.expectEqualStrings(expected, output[0..writer.end]);
        }
    }
    // Short batches around the lane width through the plainAscii fast path.
    for ([_]usize{ width - 1, width, width + 1 }) |short_len| {
        for (0..short_len) |i| text[i] = 'x';
        const value: std.json.Value = .{ .string = text[0..short_len] };
        const expected = try std.json.Stringify.valueAlloc(a, value, .{});
        defer a.free(expected);
        const actual = try std.json.Stringify.valueAlloc(a, StringifyValue{ .value = value }, .{});
        defer a.free(actual);
        try std.testing.expectEqualStrings(expected, actual);
    }
}

test "plainAscii rejects every special lane in an a-filled string" {
    // 'x' filler (used by the boundary tests above) masks a plainAscii
    // lane fault that compares a special byte against 'x': every batch
    // is rejected for the filler itself and the scalar path still
    // escapes correctly. Fill with 'a' so only the planted special can
    // reject the batch; a lane that misses it takes the plain fast
    // path and emits the special raw, failing the std.json compare.
    const a = std.testing.allocator;
    const width = std.simd.suggestVectorLength(u8) orelse 16;
    var text: [4096]u8 = @splat('a');
    const len = @max(2049, 3 * width + 65);
    for ([_]u8{ '"', '\\', 0x1f, 0x80 }) |special| {
        for ([_]usize{ width - 1, width, width + 1, 2 * width - 1, 2 * width, len - 1 }) |position| {
            for (0..len) |i| text[i] = 'a';
            text[position] = special;
            const value: std.json.Value = .{ .string = text[0..len] };
            const expected = try std.json.Stringify.valueAlloc(a, value, .{});
            defer a.free(expected);
            const actual = try std.json.Stringify.valueAlloc(a, StringifyValue{ .value = value }, .{});
            defer a.free(actual);
            try std.testing.expectEqualStrings(expected, actual);
        }
    }
    // Short batches straddling the lane width (scalar tail).
    for ([_]usize{ width - 1, width, width + 1 }) |short_len| {
        for (0..short_len) |i| text[i] = 'a';
        text[short_len - 1] = '"';
        const value: std.json.Value = .{ .string = text[0..short_len] };
        const expected = try std.json.Stringify.valueAlloc(a, value, .{});
        defer a.free(expected);
        const actual = try std.json.Stringify.valueAlloc(a, StringifyValue{ .value = value }, .{});
        defer a.free(actual);
        try std.testing.expectEqualStrings(expected, actual);
    }
}

test "StringifyValue drains small and unbuffered writers without changing UTF-8" {
    const Forwarder = struct {
        writer: std.Io.Writer,
        target: *std.Io.Writer,
        fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
            const self: *@This() = @fieldParentPtr("writer", w);
            try self.target.writeAll(w.buffer[0..w.end]);
            w.end = 0;
            return self.target.writeSplat(data, splat);
        }
    };
    const a = std.testing.allocator;
    const line = "é水😀 \"quote\"\\\n\r\t\x00";
    var text: [line.len * 100]u8 = undefined;
    for (0..100) |i| @memcpy(text[i * line.len ..][0..line.len], line);
    const value: std.json.Value = .{ .string = &text };
    const expected = try std.json.Stringify.valueAlloc(a, value, .{});
    defer a.free(expected);
    for ([_]usize{ 0, 1, 15, 21, 22, 23, 31, 32, 64 }) |capacity| {
        var target: std.Io.Writer.Allocating = .init(a);
        defer target.deinit();
        var buffer: [64]u8 = undefined;
        var forwarder: Forwarder = .{ .writer = .{ .buffer = buffer[0..capacity], .vtable = &.{ .drain = Forwarder.drain } }, .target = &target.writer };
        try std.json.Stringify.value(StringifyValue{ .value = value }, .{}, &forwarder.writer);
        try forwarder.writer.flush();
        try std.testing.expectEqualStrings(expected, target.writer.buffer[0..target.writer.end]);
    }
}

test "StringifyValue buffered flush lands escapes on the buffer boundary" {
    // writeBufferedString batches plain lanes into a 1024-byte buffer and
    // must flush before a lane that leaves < width+6 (lane) or < 6 (scalar
    // tail) bytes free, or the 6-byte escape copy overruns the buffer.
    // Reach it with a small writer buffer: with writer.buffer.len <
    // width+6, writeLongString falls back here, while valueAlloc's
    // growing buffer takes the long path instead. Fill with plain bytes
    // plus one special whose 6-byte escape (0x01) must land straddling
    // each flush point reached at the compiled width: used steps by
    // width per lane batch, so positions at buffer.len-width-1 ..
    // buffer.len-1 cover the lane guard (width+6) and the tail guard
    // (6) on every target width (16 baseline, 32 native, scalar-only
    // tail). The expected side is the raw std.json.Value, so a flush
    // fault that corrupts or drops bytes fails the exact compare.
    const a = std.testing.allocator;
    const width = std.simd.suggestVectorLength(u8) orelse 16;
    const buf_len = string_buffer_size;
    var text: [8192]u8 = @splat('a');
    const Collect = struct {
        writer: std.Io.Writer,
        target: *std.Io.Writer.Allocating,
        fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
            const self: *@This() = @fieldParentPtr("writer", w);
            try self.target.writer.writeAll(w.buffer[0..w.end]);
            w.end = 0;
            return self.target.writer.writeSplat(data, splat);
        }
    };
    for (buf_len - width - 2..buf_len) |position| {
        for (0..text.len) |i| text[i] = 'a';
        text[position] = 0x01;
        const value: std.json.Value = .{ .string = &text };
        const expected = try std.json.Stringify.valueAlloc(a, value, .{});
        defer a.free(expected);
        var target: std.Io.Writer.Allocating = .init(a);
        defer target.deinit();
        var cbuf: [16]u8 = undefined;
        var cw: Collect = .{ .writer = .{ .buffer = cbuf[0..], .vtable = &.{ .drain = Collect.drain } }, .target = &target };
        try std.json.Stringify.value(StringifyValue{ .value = value }, .{}, &cw.writer);
        try cw.writer.flush();
        try std.testing.expectEqualStrings(expected, target.writer.buffer[0..target.writer.end]);
    }
}

test "StringifyValue scalar tail flushes before a six-byte escape at the buffer end" {
    // writeBufferedString's scalar tail copies a full 6-byte escape with
    // no bounds check beyond its own flush guard, so the guard must
    // flush whenever fewer than 6 bytes remain. Suppress the lane scan
    // (writer buffer < width + 6 forces writeLongString to fall back
    // here) and then feed scalar bytes: the string is non-ASCII so
    // plainAscii cannot take the fast path, and every position before
    // the special is a plain byte. Place a 6-byte escape so it starts
    // exactly at buffer.len - 6, buffer.len - 5, and buffer.len - 1:
    // the first fits without a flush, the other two must flush first
    // or the copy runs past the fixed buffer. On a no-vector target
    // the same test runs through the tail alone.
    const a = std.testing.allocator;
    const buf_len = string_buffer_size;
    var text: [8192]u8 = @splat('a');
    const Collect = struct {
        writer: std.Io.Writer,
        target: *std.Io.Writer.Allocating,
        fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
            const self: *@This() = @fieldParentPtr("writer", w);
            try self.target.writer.writeAll(w.buffer[0..w.end]);
            w.end = 0;
            return self.target.writer.writeSplat(data, splat);
        }
    };
    for ([_]usize{ buf_len - 6, buf_len - 5, buf_len - 1 }) |position| {
        for (0..text.len) |i| text[i] = 'a';
        @memcpy(text[100..102], "é");
        text[position] = 0x01;
        const value: std.json.Value = .{ .string = &text };
        const expected = try std.json.Stringify.valueAlloc(a, value, .{});
        defer a.free(expected);
        var target: std.Io.Writer.Allocating = .init(a);
        defer target.deinit();
        var cbuf: [8]u8 = undefined;
        var cw: Collect = .{ .writer = .{ .buffer = cbuf[0..], .vtable = &.{ .drain = Collect.drain } }, .target = &target };
        try std.json.Stringify.value(StringifyValue{ .value = value }, .{}, &cw.writer);
        try cw.writer.flush();
        try std.testing.expectEqualStrings(expected, target.writer.buffer[0..target.writer.end]);
    }
}

test "StringifyValue preserves nested values, Unicode, escaping and writer failures" {
    const alloc = std.testing.allocator;
    const parsed = try std.json.parseFromSlice(std.json.Value, alloc,
        \\{"quoted\"key":["abcdefghijklmnopqrstuvwxyz0123456789","Unicode: é水😀","quote: \" slash: \\ newline: \n",null,true,1,-2.5,18446744073709551616],"empty":{}}
    , .{});
    defer parsed.deinit();
    for ([_]std.json.Stringify.Options{ .{}, .{ .whitespace = .indent_2 }, .{ .escape_unicode = true }, .{ .emit_strings_as_arrays = true }, .{ .emit_nonportable_numbers_as_strings = true } }) |options| {
        const expected = try std.json.Stringify.valueAlloc(alloc, parsed.value, options);
        defer alloc.free(expected);
        const actual = try std.json.Stringify.valueAlloc(alloc, StringifyValue{ .value = parsed.value }, options);
        defer alloc.free(actual);
        try std.testing.expectEqualStrings(expected, actual);
    }
    var empty: [0]u8 = .{};
    var writer = std.Io.Writer.fixed(&empty);
    try std.testing.expectError(error.WriteFailed, std.json.Stringify.value(StringifyValue{ .value = parsed.value }, .{}, &writer));
    try std.testing.checkAllAllocationFailures(alloc, struct {
        fn encode(a: std.mem.Allocator, value: std.json.Value) !void {
            const output = try successResponse(a, .{ .integer = 42 }, value);
            defer a.free(output);
        }
    }.encode, .{parsed.value});
}

test "fuzz StringifyValue matches std.json for bounded byte strings" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) !void {
            var text: [4096]u8 = undefined;
            smith.bytesWithHash(&text, 0);
            if (smith.value(bool)) for (&text) |*byte| {
                byte.* &= 0x7f;
            };
            const len = smith.valueRangeAtMostWithHash(u16, 0, text.len, 1);
            const value: std.json.Value = .{ .string = text[0..len] };
            const expected = try std.json.Stringify.valueAlloc(std.testing.allocator, value, .{});
            defer std.testing.allocator.free(expected);
            const actual = try std.json.Stringify.valueAlloc(std.testing.allocator, StringifyValue{ .value = value }, .{});
            defer std.testing.allocator.free(actual);
            try std.testing.expectEqualStrings(expected, actual);
            const nested_expected = try std.json.Stringify.valueAlloc(std.testing.allocator, .{ .payload = value }, .{});
            defer std.testing.allocator.free(nested_expected);
            const nested_actual = try std.json.Stringify.valueAlloc(std.testing.allocator, .{ .payload = StringifyValue{ .value = value } }, .{});
            defer std.testing.allocator.free(nested_actual);
            try std.testing.expectEqualStrings(nested_expected, nested_actual);
            const output = try std.testing.allocator.alloc(u8, nested_expected.len);
            defer std.testing.allocator.free(output);
            var writer = std.Io.Writer.fixed(output);
            try std.json.Stringify.value(.{ .payload = StringifyValue{ .value = value } }, .{}, &writer);
            try std.testing.expectEqualStrings(nested_expected, output[0..writer.end]);
        }
    }.run, .{});
}

/// Parse `text` as a JSON params value. Nothing here frees it: the caller owns
/// the tree via `alloc`.
pub fn parseParams(alloc: std.mem.Allocator, text: []const u8) !std.json.Value {
    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, text, .{});
    return parsed.value;
}

/// Checked truncation for JSON integers/floats.
pub fn floatToInt(value: f64) ?i64 {
    if (!std.math.isFinite(value) or value < -0x1p63 or value >= 0x1p63) return null;
    return @intFromFloat(value);
}

/// String field `key` of a JSON object value, or null when absent or another type.
pub fn getStr(v: std.json.Value, key: []const u8) ?[]const u8 {
    return switch (v) {
        .object => |o| switch (o.get(key) orelse return null) {
            .string => |s| s,
            else => null,
        },
        else => null,
    };
}

/// Integer field `key` of a JSON object value (with checked float truncation),
/// or null when absent, another type, non-finite, or out of `i64` range.
pub fn getInt(v: std.json.Value, key: []const u8) ?i64 {
    return switch (v) {
        .object => |o| switch (o.get(key) orelse return null) {
            .integer => |i| i,
            .float => |f| floatToInt(f),
            else => null,
        },
        else => null,
    };
}

/// Float field `key` of a JSON object value (widening integers), or null when
/// absent or another type.
pub fn getFloat(v: std.json.Value, key: []const u8) ?f64 {
    return switch (v) {
        .object => |o| switch (o.get(key) orelse return null) {
            .float => |f| f,
            .integer => |i| @floatFromInt(i),
            else => null,
        },
        else => null,
    };
}

/// Object field `key` of a JSON object value, or null when absent or another type.
pub fn getObj(v: std.json.Value, key: []const u8) ?std.json.ObjectMap {
    return switch (v) {
        .object => |o| switch (o.get(key) orelse return null) {
            .object => |child| child,
            else => null,
        },
        else => null,
    };
}

const rpc_initial_capacity = 128;

/// `{"jsonrpc":"2.0","result":<result>,"id":<id>}`. Caller owns the bytes.
pub fn successResponse(alloc: std.mem.Allocator, id: std.json.Value, result: std.json.Value) error{OutOfMemory}![]u8 {
    var aw: std.Io.Writer.Allocating = try .initCapacity(alloc, rpc_initial_capacity);
    errdefer aw.deinit();
    var jw: std.json.Stringify = .{ .writer = &aw.writer };
    jw.write(.{ .jsonrpc = "2.0", .result = StringifyValue{ .value = result }, .id = id }) catch return error.OutOfMemory;
    return aw.toOwnedSlice();
}

/// `{"jsonrpc":"2.0","result":<raw_json>,"id":<id>}`. Caller owns the bytes.
/// `raw_json` must be a single valid JSON value.
pub fn successResponseRaw(alloc: std.mem.Allocator, id: std.json.Value, raw_json: []const u8) error{OutOfMemory}![]u8 {
    const prefix = "{\"jsonrpc\":\"2.0\",\"result\":";
    const mid = ",\"id\":";
    var id_buf: [64]u8 = undefined;
    var id_writer = std.Io.Writer.fixed(&id_buf);
    const fast_id: ?[]const u8 = if (std.json.Stringify.value(id, .{}, &id_writer))
        id_writer.buffered()
    else |_|
        null;
    if (fast_id) |id_bytes| {
        const total = prefix.len + raw_json.len + mid.len + id_bytes.len + 1;
        const out = try alloc.alloc(u8, total);
        @memcpy(out[0..prefix.len], prefix);
        var pos: usize = prefix.len;
        @memcpy(out[pos..][0..raw_json.len], raw_json);
        pos += raw_json.len;
        @memcpy(out[pos..][0..mid.len], mid);
        pos += mid.len;
        @memcpy(out[pos..][0..id_bytes.len], id_bytes);
        pos += id_bytes.len;
        out[pos] = '}';
        return out;
    }
    var aw: std.Io.Writer.Allocating = try .initCapacity(alloc, prefix.len + raw_json.len + mid.len + 32);
    errdefer aw.deinit();
    aw.writer.writeAll(prefix) catch return error.OutOfMemory;
    aw.writer.writeAll(raw_json) catch return error.OutOfMemory;
    aw.writer.writeAll(mid) catch return error.OutOfMemory;
    var jw: std.json.Stringify = .{ .writer = &aw.writer };
    jw.write(id) catch return error.OutOfMemory;
    aw.writer.writeByte('}') catch return error.OutOfMemory;
    return aw.toOwnedSlice();
}

/// `{"jsonrpc":"2.0","error":{"code":<code>,"message":<message>},"id":<id>}`.
/// Caller owns the bytes.
pub fn errorResponse(alloc: std.mem.Allocator, id: std.json.Value, code: i64, message: []const u8) error{OutOfMemory}![]u8 {
    var aw: std.Io.Writer.Allocating = try .initCapacity(alloc, rpc_initial_capacity);
    errdefer aw.deinit();
    var jw: std.json.Stringify = .{ .writer = &aw.writer };
    jw.write(.{
        .jsonrpc = "2.0",
        .@"error" = .{ .code = code, .message = message },
        .id = id,
    }) catch return error.OutOfMemory;
    return aw.toOwnedSlice();
}

/// Replace invalid UTF-8 sequences with U+FFFD so hand-built Value
/// strings always serialize as JSON strings, never as std.json byte
/// arrays. Valid text is returned unchanged (no allocation); invalid
/// text returns an alloc-owned slice the caller must free with `alloc`.
pub fn sanitizeString(alloc: std.mem.Allocator, text: []const u8) error{OutOfMemory}![]const u8 {
    if (std.unicode.utf8ValidateSlice(text)) return text;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var i: usize = 0;
    while (i < text.len) {
        const b = text[i];
        if (b < 0x80) {
            try out.append(alloc, b);
            i += 1;
            continue;
        }
        const seq_len = std.unicode.utf8ByteSequenceLength(b) catch 0;
        const valid = seq_len != 0 and i + seq_len <= text.len and
            std.unicode.utf8ValidateSlice(text[i..][0..seq_len]);
        if (!valid) {
            try out.appendSlice(alloc, "\xef\xbf\xbd");
            i += 1;
        } else {
            try out.appendSlice(alloc, text[i..][0..seq_len]);
            i += seq_len;
        }
    }
    return out.toOwnedSlice(alloc);
}

fn dupeSanitized(alloc: std.mem.Allocator, text: []const u8) error{OutOfMemory}![]u8 {
    if (std.unicode.utf8ValidateSlice(text)) return alloc.dupe(u8, text);
    const sanitized = try sanitizeString(alloc, text);
    // sanitizeString allocated because validation failed above.
    return @constCast(sanitized);
}

/// Recursively copy a JSON Value into `alloc`, owning all strings/keys, so the
/// copy is independent of the source's lifetime. Bounded inputs only (callers
/// that accept untrusted JSON must `exceedsDepth`-guard first: this recurses per
/// nesting level like the serializer). Strings/keys are sanitized to valid
/// UTF-8 (U+FFFD for invalid sequences) so copies never serialize as byte arrays.
/// Keys that become equal by sanitizing keep the last value, like duplicate
/// keys in parsed JSON.
pub fn deepCopy(alloc: std.mem.Allocator, val: std.json.Value) error{OutOfMemory}!std.json.Value {
    return switch (val) {
        .string => .{ .string = try dupeSanitized(alloc, val.string) },
        .integer, .float, .bool, .null => val,
        .number_string => .{ .number_string = try alloc.dupe(u8, val.number_string) },
        .object => |obj| {
            var new_obj: std.json.ObjectMap = .empty;
            errdefer free(alloc, .{ .object = new_obj });
            // Final size is known: size the map once instead of rehashing as it grows.
            try new_obj.ensureTotalCapacity(alloc, obj.count());
            var it = obj.iterator();
            while (it.next()) |kv| {
                const key = try dupeSanitized(alloc, kv.key_ptr.*);
                const value = deepCopy(alloc, kv.value_ptr.*) catch |err| {
                    alloc.free(key);
                    return err;
                };
                const slot = new_obj.getOrPutAssumeCapacity(key);
                if (slot.found_existing) {
                    alloc.free(key);
                    free(alloc, slot.value_ptr.*);
                }
                slot.value_ptr.* = value;
            }
            return .{ .object = new_obj };
        },
        .array => |arr| {
            var new_arr: std.json.Array = .init(alloc);
            errdefer free(alloc, .{ .array = new_arr });
            // Final length is known: reserve once instead of growing per append.
            try new_arr.ensureTotalCapacity(arr.items.len);
            for (arr.items) |item| new_arr.appendAssumeCapacity(try deepCopy(alloc, item));
            return .{ .array = new_arr };
        },
    };
}

/// Release a bounded JSON tree owned by `deepCopy`, including keys and strings.
pub fn free(alloc: std.mem.Allocator, val: std.json.Value) void {
    switch (val) {
        .string => |s| alloc.free(s),
        .number_string => |s| alloc.free(s),
        .object => |obj| {
            var owned = obj;
            var it = owned.iterator();
            while (it.next()) |entry| {
                alloc.free(entry.key_ptr.*);
                free(alloc, entry.value_ptr.*);
            }
            owned.deinit(alloc);
        },
        .array => |arr| {
            var owned = arr;
            for (owned.items) |item| free(alloc, item);
            owned.deinit();
        },
        .integer, .float, .bool, .null => {},
    }
}

/// Maximum JSON nesting depth phobos accepts for stored/echoed values. Real
/// Moonraker data (config, gcode metadata, UI settings) is shallow (< 10). The
/// cap exists because `std.json.Stringify` recurses once per nesting level: in
/// safe builds its 256-level nesting stack overflows (index out of bounds), in
/// ReleaseSmall/Fast deep input overflows the thread stack. Reject over-deep
/// values on ingest so they can never reach the serializer.
pub const max_value_depth = 100;

/// True if `v` nests deeper than `max` levels. Recurses at most `max + 1` frames
/// (early-out on the first over-deep branch), so the check itself can't overflow
/// the stack on adversarial input, unlike serialization, which would.
pub fn exceedsDepth(v: std.json.Value, max: usize) bool {
    switch (v) {
        .array => |a| {
            if (max == 0) return true;
            for (a.items) |item| if (exceedsDepth(item, max - 1)) return true;
        },
        .object => |o| {
            if (max == 0) return true;
            var it = o.iterator();
            while (it.next()) |e| if (exceedsDepth(e.value_ptr.*, max - 1)) return true;
        },
        else => {},
    }
    return false;
}

test "exceedsDepth: flat values are never too deep" {
    try std.testing.expect(!exceedsDepth(.{ .integer = 1 }, 0));
    try std.testing.expect(!exceedsDepth(.{ .string = "x" }, 0));
}

test "exceedsDepth: nesting at and beyond the limit" {
    const a = std.testing.allocator;
    // Build n-deep arrays and check the boundary.
    for ([_]usize{ 5, 50, 150 }) |depth| {
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        const al = arena.allocator();
        var v: std.json.Value = .{ .integer = 1 };
        for (0..depth) |_| {
            var arr: std.json.Array = .init(al);
            try arr.append(v);
            v = .{ .array = arr };
        }
        // For `d` nested arrays, exceedsDepth(v, d-1) is true and exceedsDepth(v, d) is false.
        try std.testing.expect(exceedsDepth(v, depth - 1));
        try std.testing.expect(!exceedsDepth(v, depth));
    }
}

test "fuzz exceedsDepth: never crashes on arbitrary nesting up to a large depth" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const al = arena.allocator();
    // 5000-deep, far past max_value_depth; the early-out keeps recursion bounded.
    var v: std.json.Value = .{ .integer = 1 };
    for (0..5000) |_| {
        var arr: std.json.Array = .init(al);
        try arr.append(v);
        v = .{ .array = arr };
    }
    try std.testing.expect(exceedsDepth(v, max_value_depth));
}

// --- Tests ---

test "floatToInt rejects non-finite and overflowing values" {
    for ([_]f64{ std.math.nan(f64), std.math.inf(f64), -std.math.inf(f64), 0x1p63, -0x1p64 }) |value|
        try std.testing.expectEqual(null, floatToInt(value));
    try std.testing.expectEqual(@as(?i64, std.math.minInt(i64)), floatToInt(-0x1p63));
    try std.testing.expectEqual(@as(?i64, 42), floatToInt(42.9));
    try std.testing.expectEqual(@as(?i64, -42), floatToInt(-42.9));
}

test "fuzz floatToInt handles arbitrary IEEE values" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) !void {
            const value: f64 = @bitCast(smith.value(u64));
            if (floatToInt(value)) |integer| {
                try std.testing.expect(std.math.isFinite(value));
                try std.testing.expectEqual(@trunc(value), @as(f64, @floatFromInt(integer)));
            }
        }
    }.run, .{});
}

test "JSON copy cleans up every partial allocation" {
    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, "{\"text\":\"hello\",\"array\":[true,null,{\"n\":1}],\"object\":{}}", .{});
    defer parsed.deinit();
    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn copy(alloc: std.mem.Allocator, val: std.json.Value) !void {
            const owned = try deepCopy(alloc, val);
            defer free(alloc, owned);
        }
    }.copy, .{parsed.value});
}

test "deepCopy: keys that sanitize to the same text keep one owned entry" {
    const a = std.testing.allocator;
    var source: std.json.ObjectMap = .empty;
    defer source.deinit(a);
    try source.put(a, "k\xff", .{ .string = "first" });
    try source.put(a, "k\xfe", .{ .string = "second" });
    const copy = try deepCopy(a, .{ .object = source });
    defer free(a, copy);
    try std.testing.expectEqual(@as(usize, 1), copy.object.count());
    try std.testing.expectEqualStrings("second", copy.object.get("k\u{fffd}").?.string);
}

test "deepCopy sanitizes invalid UTF-8 instead of emitting byte arrays" {
    const a = std.testing.allocator;
    const copy = try deepCopy(a, .{ .string = "\xff\xfecaf\xe9.gcode" });
    defer free(a, copy);
    try std.testing.expect(std.unicode.utf8ValidateSlice(copy.string));
    const wire = try std.json.Stringify.valueAlloc(a, StringifyValue{ .value = copy }, .{});
    defer a.free(wire);
    try std.testing.expectEqualStrings("\"" ++ "\xef\xbf\xbd\xef\xbf\xbdcaf\xef\xbf\xbd.gcode" ++ "\"", wire);
    const parsed = try std.json.parseFromSlice(std.json.Value, a, wire, .{});
    defer parsed.deinit();
    try std.testing.expect(parsed.value == .string);
    const clean = try deepCopy(a, .{ .string = "caf\xc3\xa9 \xf0\x9f\x98\x80" });
    defer free(a, clean);
    try std.testing.expectEqualStrings("caf\xc3\xa9 \xf0\x9f\x98\x80", clean.string);
}

test "fuzz JSON copy owns and releases bounded trees" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) !void {
            var raw: [32]u8 = undefined;
            smith.bytesWithHash(&raw, 0);
            var source: std.json.Array = .init(std.testing.allocator);
            defer source.deinit();
            for (&raw) |*b| try source.append(.{ .string = b[0..1] });
            const copy = try deepCopy(std.testing.allocator, .{ .array = source });
            defer free(std.testing.allocator, copy);
            for (copy.array.items, &raw) |item, b| if (b < 0x80) try std.testing.expectEqual(b, item.string[0]) else try std.testing.expect(std.unicode.utf8ValidateSlice(item.string));
        }
    }.run, .{});
}

test "getStr/getInt/getFloat/getObj extract typed object fields and reject mismatches" {
    const a = std.testing.allocator;
    const parsed = try std.json.parseFromSlice(std.json.Value, a,
        \\{"s":"hi","i":7,"f":3.5,"big":1e30,"obj":{"k":"v"},"nullv":null}
    , .{});
    defer parsed.deinit();
    const v = parsed.value;
    try std.testing.expectEqualStrings("hi", getStr(v, "s").?);
    try std.testing.expectEqual(null, getStr(v, "i"));
    try std.testing.expectEqual(null, getStr(v, "missing"));
    try std.testing.expectEqual(@as(?i64, 7), getInt(v, "i"));
    try std.testing.expectEqual(@as(?i64, 3), getInt(v, "f"));
    try std.testing.expectEqual(null, getInt(v, "big"));
    try std.testing.expectEqual(null, getInt(v, "s"));
    try std.testing.expectEqual(@as(?f64, 3.5), getFloat(v, "f"));
    try std.testing.expectEqual(@as(?f64, 7.0), getFloat(v, "i"));
    try std.testing.expectEqual(null, getFloat(v, "nullv"));
    try std.testing.expectEqualStrings("v", getStr(.{ .object = getObj(v, "obj").? }, "k").?);
    try std.testing.expectEqual(null, getObj(v, "s"));
    try std.testing.expectEqual(null, getStr(.null, "s"));
    try std.testing.expectEqual(null, getInt(.{ .integer = 1 }, "i"));
    try std.testing.expectEqual(null, getFloat(.{ .bool = true }, "f"));
    try std.testing.expectEqual(null, getObj(.{ .string = "x" }, "obj"));
}

test "fuzz classifyAscii matches scalar expectation on arbitrary short and long slices" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) !void {
            var buf: [64]u8 = undefined;
            const len: usize = smith.valueRangeAtMostWithHash(u32, 0, buf.len, 0);
            smith.bytesWithHash(buf[0..len], 1);
            const slice = buf[0..len];
            var expected: AsciiKind = .plain;
            for (slice) |byte| {
                if (byte >= 0x80) {
                    expected = .non_ascii;
                    break;
                }
                if (byte < 0x20 or byte == '"' or byte == '\\') expected = .needs_escape;
            }
            try std.testing.expectEqual(expected, classifyAscii(slice));
        }
    }.run, .{});
}

test "successResponseRaw matches successResponse for short and long ids" {
    const a = std.testing.allocator;
    const raw = "{\"ok\":true,\"items\":[1,2,3]}";
    const parsed = try std.json.parseFromSlice(std.json.Value, a, raw, .{});
    defer parsed.deinit();

    var long_id: [96]u8 = @splat('x');
    for ([_]std.json.Value{
        .{ .integer = 1 },
        .{ .integer = -42 },
        .{ .string = "req-7" },
        .{ .string = &long_id },
        .null,
    }) |id| {
        const expected = try successResponse(a, id, parsed.value);
        defer a.free(expected);
        const actual = try successResponseRaw(a, id, raw);
        defer a.free(actual);
        try std.testing.expectEqualStrings(expected, actual);
    }
    try std.testing.checkAllAllocationFailures(a, struct {
        fn run(alloc: std.mem.Allocator) !void {
            const out = try successResponseRaw(alloc, .{ .integer = 99 }, "{\"a\":1}");
            defer alloc.free(out);
        }
    }.run, .{});
}

test "fuzz successResponseRaw preserves envelope structure for bounded ids and raw payloads" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) !void {
            const a = std.testing.allocator;
            var id_buf: [80]u8 = undefined;
            const id_len: usize = smith.valueRangeAtMostWithHash(u32, 0, id_buf.len, 0);
            smith.bytesWithHash(id_buf[0..id_len], 1);
            for (id_buf[0..id_len]) |*b| b.* = (b.* & 0x3f) + 0x20;
            const id: std.json.Value = if (smith.value(bool))
                .{ .integer = smith.value(i64) }
            else
                .{ .string = id_buf[0..id_len] };
            const raw = "null";
            const expected = try successResponse(a, id, .null);
            defer a.free(expected);
            const actual = try successResponseRaw(a, id, raw);
            defer a.free(actual);
            try std.testing.expectEqualStrings(expected, actual);
        }
    }.run, .{});
}
