//! File roots and exclude matching shared by the file manager and its
//! inotify observer.
//!
//! Separate from `file_manager.zig` so that `file_observer.zig` can name `Root`,
//! `SourceItem` and the exclude test without importing the manager (which
//! imports the observer to start it). `file_manager` re-exports both types
//! and delegates `FileCtx.pathExcluded` here.

const std = @import("std");

/// A configured file root: a named directory with read or read/write access.
pub const Root = struct {
    name: []const u8,
    /// Absolute, canonical path to the root directory.
    path: []const u8,
    /// True gives the permissions "rw", false gives "r" (read-only).
    full_access: bool,

    pub fn permissions(self: Root) []const u8 {
        return if (self.full_access) "rw" else "r";
    }
};

/// True when `root/rel` is an exclude or sits under one.
pub fn pathExcluded(excludes: []const []const u8, root: []const u8, rel: []const u8) bool {
    for (excludes) |ex| {
        if (!std.mem.startsWith(u8, ex, root)) continue;
        if (ex.len == root.len) return true;
        if (ex[root.len] != '/') continue;
        const rest = ex[root.len + 1 ..];
        if (std.mem.eql(u8, rel, rest)) return true;
        if (rel.len > rest.len and std.mem.startsWith(u8, rel, rest) and rel[rest.len] == std.Io.Dir.path.sep) return true;
    }
    return false;
}

pub const SourceItem = struct { root: Root, rel: []const u8 };

test "pathExcluded: exact and nested excludes" {
    try std.testing.expect(pathExcluded(&.{"gcodes/a.gcode"}, "gcodes", "a.gcode"));
    try std.testing.expect(pathExcluded(&.{"gcodes/sub"}, "gcodes", "sub/f.gcode"));
    try std.testing.expect(!pathExcluded(&.{"gcodes/sub"}, "gcodes", "sub.gcode"));
    try std.testing.expect(!pathExcluded(&.{}, "gcodes", "a.gcode"));
    // An exclude equal to the root excludes everything under it. A root that
    // only shares the prefix ("gcodes2") must not match.
    try std.testing.expect(pathExcluded(&.{"gcodes"}, "gcodes", "anything/deep.gcode"));
    try std.testing.expect(pathExcluded(&.{"gcodes"}, "gcodes", ""));
    try std.testing.expect(!pathExcluded(&.{"gcodes2/sub"}, "gcodes", "sub/f.gcode"));
    try std.testing.expect(!pathExcluded(&.{"other/sub"}, "gcodes", "sub/f.gcode"));
    try std.testing.expect(pathExcluded(&.{ "other/x", "gcodes/sub" }, "gcodes", "sub"));
    try std.testing.expectEqualStrings("rw", (Root{ .name = "gcodes", .path = "/x", .full_access = true }).permissions());
    try std.testing.expectEqualStrings("r", (Root{ .name = "gcodes", .path = "/x", .full_access = false }).permissions());
}

test "fuzz pathExcluded: never crashes" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) !void {
            var buf: [128]u8 = undefined;
            smith.bytesWithHash(&buf, 0);
            var ex_buf: [64]u8 = undefined;
            smith.bytesWithHash(&ex_buf, 1);
            const excludes = [_][]const u8{&ex_buf};
            _ = pathExcluded(&excludes, buf[0..32], buf[32..]);
        }
    }.run, .{});
}
