const std = @import("std");
const util_sort = @import("sort.zig");

/// Stably sorts byte strings in lexicographic order without allocating.
pub inline fn sort(strings: [][]const u8) void {
    util_sort.stable([]const u8, strings, {}, lessThan);
}

fn lessThan(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

/// The keys of a string map in name order; the caller frees the slice only.
/// Hash order would make side effects depend on insertion history instead
/// of the seed (DST).
pub fn sortedKeys(alloc: std.mem.Allocator, map: anytype) ![][]const u8 {
    const names = try alloc.alloc([]const u8, map.count());
    var it = map.keyIterator();
    for (names) |*name| name.* = it.next().?.*;
    sort(names);
    return names;
}

test "sort compares unsigned bytes, prefixes, and equal strings" {
    var a = [_]u8{'a'};
    var b = [_]u8{'a'};
    var strings = [_][]const u8{ "\xff", &a, "aa", "", &b, "A", "\x00" };
    sort(&strings);
    const expected = [_][]const u8{ "", "\x00", "A", &a, &b, "aa", "\xff" };
    for (expected, strings) |want, got| try std.testing.expectEqualStrings(want, got);
    try std.testing.expectEqual(@as([*]const u8, &a), strings[3].ptr);
    try std.testing.expectEqual(@as([*]const u8, &b), strings[4].ptr);
    sort(strings[0..0]);
}

test "fuzz sort agrees with stable insertion sort" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) !void {
            var input: [96]u8 = undefined;
            smith.bytesWithHash(&input, 0);
            var work: [32][]const u8 = undefined;
            for (&work, 0..) |*string, i| {
                const block = input[i * 3 ..][0..3];
                string.* = block[1..][0 .. block[0] % 3];
            }
            const len = smith.value(u8) % (work.len + 1);
            var expected = work;
            std.sort.insertion([]const u8, expected[0..len], {}, lessThan);
            sort(work[0..len]);
            for (expected, work) |want, got| {
                try std.testing.expectEqualStrings(want, got);
                try std.testing.expectEqual(want.ptr, got.ptr);
            }
        }
    }.run, .{});
}
