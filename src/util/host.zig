//! Host-string helpers shared by URL consumers.
const std = @import("std");

/// Strip one pair of surrounding `[` `]` brackets (an IPv6 literal in a
/// URI host), returning the input unchanged otherwise. The length guard
/// keeps a single-character host from slicing out of bounds.
pub fn unbracket(host: []const u8) []const u8 {
    if (host.len >= 2 and host[0] == '[' and host[host.len - 1] == ']') return host[1 .. host.len - 1];
    return host;
}

test "unbracket strips IPv6 brackets only" {
    try std.testing.expectEqualStrings("::1", unbracket("[::1]"));
    try std.testing.expectEqualStrings("", unbracket("[]"));
    try std.testing.expectEqualStrings("[", unbracket("["));
    try std.testing.expectEqualStrings("]", unbracket("]"));
    try std.testing.expectEqualStrings("example.com", unbracket("example.com"));
    try std.testing.expectEqualStrings("", unbracket(""));
}

test "fuzz unbracket never panics and strips at most the outer pair" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) !void {
            var buf: [16]u8 = undefined;
            const n: usize = smith.valueRangeAtMost(u8, 0, @intCast(buf.len));
            for (0..n) |i| buf[i] = smith.value(u8);
            if (n >= 1) buf[0] = '[';
            if (n >= 2) buf[n - 1] = ']';
            const out = unbracket(buf[0..n]);
            try std.testing.expect(out.len <= n);
            if (n >= 2) try std.testing.expectEqual(n - 2, out.len);
        }
    }.run, .{});
}
