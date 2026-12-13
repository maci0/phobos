//! Host-string and path helpers shared by URL/config consumers.
const std = @import("std");
const Allocator = std.mem.Allocator;

/// Expand a leading `~/` (or bare `~`) against `home`. Both the POSIX
/// `/` (every Moonraker config, including ones written on Windows and
/// read on Linux) and the platform separator are accepted after `~`, so
/// a `~\` config still expands on POSIX and a `~/` config still expands
/// on Windows. Returns `path` unchanged when it does not start with
/// `~`; `error.MissingHomeDirectory` when `home` is null and expansion
/// is needed. Caller owns the result only when it is not `path` itself
/// (join/dupe allocate).
pub fn expandHome(alloc: Allocator, path: []const u8, home: ?[]const u8) ![]const u8 {
    if (std.mem.eql(u8, path, "~")) return try alloc.dupe(u8, home orelse return error.MissingHomeDirectory);
    if (path.len > 1 and path[0] == '~' and (path[1] == '/' or std.Io.Dir.path.isSep(path[1])))
        return try std.Io.Dir.path.join(alloc, &.{ home orelse return error.MissingHomeDirectory, path[2..] });
    return path;
}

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

test "expandHome joins home and leaves other paths unchanged" {
    const alloc = std.testing.allocator;
    const joined = try expandHome(alloc, "~/alias", "/home/u");
    defer alloc.free(joined);
    try std.testing.expectEqualStrings("/home/u/alias", joined);
    const bare = try expandHome(alloc, "~", "/home/u");
    defer alloc.free(bare);
    try std.testing.expectEqualStrings("/home/u", bare);
    try std.testing.expectEqualStrings("/etc/x", try expandHome(alloc, "/etc/x", "/home/u"));
    try std.testing.expectError(error.MissingHomeDirectory, expandHome(alloc, "~/alias", null));
    // A Windows-written config (`~\alias`) must still expand on POSIX:
    // `/` and the platform separator are both accepted after `~`.
    if (std.Io.Dir.path.sep != '/') {
        const win_joined = try expandHome(alloc, "~\\alias", "/home/u");
        defer alloc.free(win_joined);
        try std.testing.expectEqualStrings("/home/u/alias", win_joined);
    }
}

test "fuzz expandHome never panics on arbitrary paths" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) !void {
            var buf: [16]u8 = undefined;
            const n: usize = smith.valueRangeAtMost(u8, 0, @intCast(buf.len));
            for (0..n) |i| buf[i] = smith.value(u8);
            const out = expandHome(std.testing.allocator, buf[0..n], "/h") catch |err| switch (err) {
                error.MissingHomeDirectory => return,
                else => return err,
            };
            if (!std.mem.eql(u8, out, buf[0..n])) std.testing.allocator.free(out);
        }
    }.run, .{});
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
