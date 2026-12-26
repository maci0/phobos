//! Place compile-time string/table bytes in `.rodata.cold` on ELF targets so
//! cold CLI/schema/error text never shares 4 KiB pages with hot startup rodata.
const std = @import("std");
const builtin = @import("builtin");

pub fn coldBytes(comptime text: []const u8) []const u8 {
    if (builtin.object_format == .elf) {
        const S = struct {
            const data: [text.len]u8 linksection(".rodata.cold") = text[0..text.len].*;
        };
        return &S.data;
    }
    return text;
}

test "coldBytes preserves exact slice contents" {
    const s = coldBytes("phobos cold rodata");
    try std.testing.expectEqualStrings("phobos cold rodata", s);
    try std.testing.expectEqual(@as(usize, 0), coldBytes("").len);
}

test "fuzz coldBytes matches runtime slice comparison" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) !void {
            const samples = [_][]const u8{
                coldBytes(""),
                coldBytes("a"),
                coldBytes("usage: phobos"),
                coldBytes("\x00\xffbinary"),
            };
            const idx: usize = smith.valueRangeAtMostWithHash(u8, 0, samples.len - 1, 0);
            const expected = [_][]const u8{ "", "a", "usage: phobos", "\x00\xffbinary" };
            try std.testing.expectEqualStrings(expected[idx], samples[idx]);
        }
    }.run, .{});
}
