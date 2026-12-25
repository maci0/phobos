//! Percent-decoding for URI components.
//!
//! Separate from the HTTP transport so that file-path consumers do not import
//! the transport (and its TestServer test graph) only to decode a path.
const std = @import("std");

/// Percent-decode to valid UTF-8; `form` also decodes '+' as a space.
/// Returned storage belongs to the caller's allocator or borrows `encoded`.
pub fn decodeUriPart(alloc: std.mem.Allocator, encoded: []const u8, form: bool) ![]const u8 {
    const text = if (form and std.mem.findScalar(u8, encoded, '+') != null) blk: {
        const copy = try alloc.dupe(u8, encoded);
        std.mem.replaceScalar(u8, copy, '+', ' ');
        break :blk copy;
    } else encoded;
    const decoded = try (std.Uri.Component{ .percent_encoded = text }).toRawMaybeAlloc(alloc);
    if (!std.unicode.utf8ValidateSlice(decoded)) return error.InvalidParams;
    return decoded;
}

test "decodeUriPart: percent-decoding, form plus, and UTF-8 validation" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("a b", try decodeUriPart(a, "a%20b", false));
    try std.testing.expectEqualStrings("a+b", try decodeUriPart(a, "a+b", false));
    try std.testing.expectEqualStrings("a b", try decodeUriPart(a, "a+b", true));
    try std.testing.expectEqualStrings("a/b", try decodeUriPart(a, "a%2fb", false));
    try std.testing.expectError(error.InvalidParams, decodeUriPart(a, "%ff", false));
}

test "fuzz decodeUriPart: never crashes on arbitrary bytes" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) !void {
            var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer arena.deinit();
            var input: [64]u8 = undefined;
            smith.bytesWithHash(&input, 0);
            for ([_]bool{ true, false }) |form| {
                _ = decodeUriPart(arena.allocator(), &input, form) catch {};
            }
        }
    }.run, .{});
}
