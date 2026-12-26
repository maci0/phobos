//! Zero-relocation Base64 encoder/decoder using comptime `.rodata` lookup tables.
//! Avoids `std.base64.Base64Codecs` (which emits 4.5 KiB per codec into `.data.rel.ro`,
//! dirtying private pages at PIE startup).
const std = @import("std");

pub const Error = error{ InvalidCharacter, InvalidPadding, NoSpaceLeft };

pub fn Codec(comptime url_safe: bool, comptime padded: bool) type {
    const alphabet = if (url_safe)
        "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_"
    else
        "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";

    const decode_table: [128]u8 = comptime blk: {
        var t: [128]u8 = @splat(0xff);
        for (alphabet, 0..) |ch, i| t[ch] = @intCast(i);
        break :blk t;
    };

    return struct {
        pub fn calcSize(src_len: usize) usize {
            if (padded) return ((src_len + 2) / 3) * 4;
            const rem = src_len % 3;
            return (src_len / 3) * 4 + if (rem == 0) 0 else rem + 1;
        }

        pub fn encode(dest: []u8, src: []const u8) []u8 {
            const out_len = calcSize(src.len);
            std.debug.assert(dest.len >= out_len);
            var si: usize = 0;
            var di: usize = 0;
            while (si + 3 <= src.len) : (si += 3) {
                const v: u24 = (@as(u24, src[si]) << 16) | (@as(u24, src[si + 1]) << 8) | src[si + 2];
                dest[di] = alphabet[(v >> 18) & 0x3f];
                dest[di + 1] = alphabet[(v >> 12) & 0x3f];
                dest[di + 2] = alphabet[(v >> 6) & 0x3f];
                dest[di + 3] = alphabet[v & 0x3f];
                di += 4;
            }
            const rem = src.len - si;
            if (rem == 1) {
                const v: u24 = @as(u24, src[si]) << 16;
                dest[di] = alphabet[(v >> 18) & 0x3f];
                dest[di + 1] = alphabet[(v >> 12) & 0x3f];
                di += 2;
                if (padded) {
                    dest[di] = '=';
                    dest[di + 1] = '=';
                    di += 2;
                }
            } else if (rem == 2) {
                const v: u24 = (@as(u24, src[si]) << 16) | (@as(u24, src[si + 1]) << 8);
                dest[di] = alphabet[(v >> 18) & 0x3f];
                dest[di + 1] = alphabet[(v >> 12) & 0x3f];
                dest[di + 2] = alphabet[(v >> 6) & 0x3f];
                di += 3;
                if (padded) {
                    dest[di] = '=';
                    di += 1;
                }
            }
            return dest[0..di];
        }

        pub fn calcSizeForSlice(src: []const u8) Error!usize {
            if (src.len == 0) return 0;
            if (padded) {
                if (src.len % 4 != 0) return error.InvalidPadding;
                var pad_count: usize = 0;
                if (src[src.len - 1] == '=') pad_count += 1;
                if (src.len >= 2 and src[src.len - 2] == '=') pad_count += 1;
                return (src.len / 4) * 3 - pad_count;
            }
            const rem = src.len % 4;
            if (rem == 1) return error.InvalidPadding;
            return (src.len / 4) * 3 + if (rem == 0) 0 else rem - 1;
        }

        inline fn decodeChar(ch: u8) Error!u8 {
            if (ch >= 128) return error.InvalidCharacter;
            const v = decode_table[ch];
            if (v == 0xff) return error.InvalidCharacter;
            return v;
        }

        pub fn decode(dest: []u8, src: []const u8) Error!void {
            const out_len = try calcSizeForSlice(src);
            if (dest.len < out_len) return error.NoSpaceLeft;
            if (src.len == 0) return;

            var s = src;
            var pad_count: usize = 0;
            if (padded) {
                if (s[s.len - 1] == '=') pad_count += 1;
                if (s.len >= 2 and s[s.len - 2] == '=') pad_count += 1;
                s = s[0 .. s.len - pad_count];
            }

            var si: usize = 0;
            var di: usize = 0;
            while (si + 4 <= s.len) : (si += 4) {
                const a: u24 = try decodeChar(s[si]);
                const b: u24 = try decodeChar(s[si + 1]);
                const c: u24 = try decodeChar(s[si + 2]);
                const d: u24 = try decodeChar(s[si + 3]);
                const v = (a << 18) | (b << 12) | (c << 6) | d;
                dest[di] = @truncate(v >> 16);
                dest[di + 1] = @truncate(v >> 8);
                dest[di + 2] = @truncate(v);
                di += 3;
            }

            const rem = s.len - si;
            if (rem == 2) {
                const a: u24 = try decodeChar(s[si]);
                const b: u24 = try decodeChar(s[si + 1]);
                if ((b & 0x0f) != 0) return error.InvalidPadding;
                dest[di] = @truncate((a << 2) | (b >> 4));
            } else if (rem == 3) {
                const a: u24 = try decodeChar(s[si]);
                const b: u24 = try decodeChar(s[si + 1]);
                const c: u24 = try decodeChar(s[si + 2]);
                if ((c & 0x03) != 0) return error.InvalidPadding;
                dest[di] = @truncate((a << 2) | (b >> 4));
                dest[di + 1] = @truncate((b << 4) | (c >> 2));
            } else if (rem == 1) {
                return error.InvalidPadding;
            }
        }
    };
}

pub const standard = Codec(false, true);
pub const url_safe_no_pad = Codec(true, false);

test "standard and url_safe_no_pad match std.base64 on edge inputs" {
    const cases = [_][]const u8{ "", "f", "fo", "foo", "foob", "fooba", "foobar", "\x00\xff\xfb\xfe\x80\x7f" };
    for (cases) |input| {
        var e1: [32]u8 = undefined;
        var e2: [32]u8 = undefined;
        const got_std = standard.encode(&e1, input);
        const want_std = std.base64.standard.Encoder.encode(&e2, input);
        try std.testing.expectEqualStrings(want_std, got_std);
        var d1: [32]u8 = undefined;
        const n1 = try standard.calcSizeForSlice(got_std);
        try standard.decode(d1[0..n1], got_std);
        try std.testing.expectEqualStrings(input, d1[0..n1]);

        const got_url = url_safe_no_pad.encode(&e1, input);
        const want_url = std.base64.url_safe_no_pad.Encoder.encode(&e2, input);
        try std.testing.expectEqualStrings(want_url, got_url);
        const n2 = try url_safe_no_pad.calcSizeForSlice(got_url);
        try url_safe_no_pad.decode(d1[0..n2], got_url);
        try std.testing.expectEqualStrings(input, d1[0..n2]);
    }
    var bad: [4]u8 = undefined;
    try std.testing.expectError(error.InvalidCharacter, standard.decode(&bad, "!!!!"));
    try std.testing.expectError(error.InvalidPadding, url_safe_no_pad.calcSizeForSlice("a"));
}

test "fuzz b64 codecs round-trip and agree with std.base64" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) !void {
            var raw: [64]u8 = undefined;
            const len: usize = smith.valueRangeAtMostWithHash(u8, 0, raw.len, 0);
            smith.bytesWithHash(raw[0..len], 1);
            var enc: [96]u8 = undefined;
            var ref: [96]u8 = undefined;
            var dec: [64]u8 = undefined;

            const s = standard.encode(&enc, raw[0..len]);
            try std.testing.expectEqualStrings(std.base64.standard.Encoder.encode(&ref, raw[0..len]), s);
            const sn = try standard.calcSizeForSlice(s);
            try standard.decode(dec[0..sn], s);
            try std.testing.expectEqualSlices(u8, raw[0..len], dec[0..sn]);

            const u = url_safe_no_pad.encode(&enc, raw[0..len]);
            try std.testing.expectEqualStrings(std.base64.url_safe_no_pad.Encoder.encode(&ref, raw[0..len]), u);
            const un = try url_safe_no_pad.calcSizeForSlice(u);
            try url_safe_no_pad.decode(dec[0..un], u);
            try std.testing.expectEqualSlices(u8, raw[0..len], dec[0..un]);
        }
    }.run, .{});
}
