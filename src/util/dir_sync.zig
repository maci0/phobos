//! Directory fsync helpers: make a rename/link/delete inside a directory
//! survive power loss. `std.Io.Dir` has no sync operation, and a Dir handle
//! may be O_PATH, which fsync rejects, so a plain open gives an fd that can be
//! synced. Both DataStore backends and the file publishers share this file, so
//! that neither backend imports the other for it.
const std = @import("std");

/// fsync a directory by path. Returns anyerror on failure; callers map
/// to their own error set.
pub fn syncDir(path: []const u8, io: std.Io) !void {
    var file = try std.Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    try file.sync(io);
}

/// fsync an already-open (checked) directory handle.
pub fn syncHandle(dir: std.Io.Dir, io: std.Io) !void {
    var file = try dir.openFile(io, ".", .{});
    defer file.close(io);
    try file.sync(io);
}

test "syncDir and syncHandle on a temp dir" {
    const io = std.testing.io;
    var t = std.testing.tmpDir(.{});
    defer t.cleanup();
    try t.dir.createDir(io, "d", .fromMode(0o755));
    const sub = try t.dir.realPathFileAlloc(io, "d", std.testing.allocator);
    defer std.testing.allocator.free(sub);
    try syncDir(sub, io);
    var dir = try t.dir.openDir(io, "d", .{});
    defer dir.close(io);
    try syncHandle(dir, io);
    try std.testing.expectError(error.FileNotFound, syncDir("nonexistent-dir-sync-test", io));
}

test "fuzz syncDir tolerates arbitrary paths" {
    const io = std.testing.io;
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) !void {
            var buf: [32]u8 = undefined;
            const n = smith.value(u8) % buf.len;
            for (0..n) |i| buf[i] = @intCast(smith.value(u8) % 26 + 'a');
            _ = syncDir(buf[0..n], io) catch {};
        }
    }.run, .{});
}
