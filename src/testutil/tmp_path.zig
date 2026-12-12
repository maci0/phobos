//! Paths into a `std.testing.TmpDir` for APIs that take a path string
//! (Unix socket binds, config loaders, device opens).
const std = @import("std");

/// `<tmp>/<name>` in `buf`; `name` need not exist. Relative to the cwd when
/// `tmp` lies under it, so Unix socket paths fit `sun_path`; else absolute.
pub fn path(buf: []u8, tmp: *const std.testing.TmpDir, name: []const u8) ![]u8 {
    const io = std.testing.io;
    var dir_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const dir = dir_buf[0..try tmp.dir.realPath(io, &dir_buf)];
    var cwd_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const cwd = cwd_buf[0..try std.Io.Dir.cwd().realPath(io, &cwd_buf)];
    const under_cwd = dir.len > cwd.len and std.mem.startsWith(u8, dir, cwd) and dir[cwd.len] == std.Io.Dir.path.sep;
    return std.mem.print(buf, "{s}{c}{s}", .{ if (under_cwd) dir[cwd.len + 1 ..] else dir, std.Io.Dir.path.sep, name });
}

test "path names a file inside the tmp dir, relative to the cwd" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "probe", .data = "x" });
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const p = try path(&buf, &tmp, "probe");
    try std.testing.expect(!std.Io.Dir.path.isAbsolute(p));
    const data = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, p, std.testing.allocator, .limited(16));
    defer std.testing.allocator.free(data);
    try std.testing.expectEqualStrings("x", data);
}
