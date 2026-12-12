//! Owned pseudo-terminal fixture for serial protocols, with bounded peer I/O.
//!
//! The peer end is a plain `std.Io.File` (not `components/serial.Serial`):
//! testutil must not depend on production components, and peer tests only
//! need bounded read/write with timeouts — implemented here via the same
//! Io.Select pattern as Serial. Init puts the line discipline in raw mode
//! (no echo, no canonical line buffering) so bytes pass through unchanged.
const std = @import("std");

pub const Pty = struct {
    io: std.Io,
    master_file: std.Io.File,
    path_buf: [64]u8,
    path_len: usize,

    pub fn init(io: std.Io) !Pty {
        const master = try std.Io.Dir.cwd().openFile(io, "/dev/ptmx", .{ .mode = .read_write });
        errdefer master.close(io);
        var unlock: c_int = 0;
        if ((try io.operate(.{ .device_io_control = .{ .file = master, .code = std.os.linux.T.IOCSPTLCK, .arg = &unlock } })).device_io_control != 0)
            return error.PtyUnlock;
        var number: c_uint = undefined;
        if ((try io.operate(.{ .device_io_control = .{ .file = master, .code = std.os.linux.T.IOCGPTN, .arg = &number } })).device_io_control != 0)
            return error.PtyNumber;
        // Master and slave share one termios on Linux.
        var t = try std.posix.tcgetattr(master.handle);
        t.iflag = .{};
        t.oflag = .{};
        t.lflag = .{};
        try std.posix.tcsetattr(master.handle, .NOW, t);
        var self: Pty = .{ .io = io, .master_file = master, .path_buf = undefined, .path_len = 0 };
        self.path_len = (try std.mem.print(&self.path_buf, "/dev/pts/{d}", .{number})).len;
        return self;
    }

    pub fn path(self: *const Pty) []const u8 {
        return self.path_buf[0..self.path_len];
    }

    pub fn deinit(self: *Pty) void {
        self.master_file.close(self.io);
    }

    /// Bounded peer write; cancels and joins at `timeout`.
    pub fn writeTimeout(self: *Pty, bytes: []const u8, timeout: std.Io.Timeout) !void {
        const Outcome = union(enum) { wrote: anyerror!void, expired: std.Io.Cancelable!void };
        var outcomes: [2]Outcome = undefined;
        var select: std.Io.Select(Outcome) = .init(self.io, &outcomes);
        defer select.cancelDiscard();
        try select.concurrent(.wrote, writeAll, .{ self, bytes });
        try select.concurrent(.expired, std.Io.Timeout.sleep, .{ timeout, self.io });
        switch (try select.await()) {
            .wrote => |result| try result,
            .expired => |result| {
                try result;
                return error.Timeout;
            },
        }
    }

    fn writeAll(self: *Pty, bytes: []const u8) !void {
        try self.master_file.writeStreamingAll(self.io, bytes);
    }

    /// Bounded peer read; cancels and joins at `timeout`.
    pub fn readSomeTimeout(self: *Pty, buf: []u8, timeout: std.Io.Timeout) !usize {
        const Outcome = union(enum) { read: anyerror!usize, expired: std.Io.Cancelable!void };
        var outcomes: [2]Outcome = undefined;
        var select: std.Io.Select(Outcome) = .init(self.io, &outcomes);
        defer select.cancelDiscard();
        try select.concurrent(.read, readSome, .{ self, buf });
        try select.concurrent(.expired, std.Io.Timeout.sleep, .{ timeout, self.io });
        return switch (try select.await()) {
            .read => |result| try result,
            .expired => |result| blk: {
                try result;
                break :blk error.Timeout;
            },
        };
    }

    fn readSome(self: *Pty, buf: []u8) !usize {
        return self.master_file.readStreaming(self.io, &.{buf}) catch |err| switch (err) {
            error.EndOfStream => 0,
            else => return err,
        };
    }
};

test "Pty peer round-trips bounded bytes with timeouts" {
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var pty = try Pty.init(io);
    defer pty.deinit();
    var slave = try std.Io.Dir.cwd().openFile(io, pty.path(), .{ .mode = .read_write });
    defer slave.close(io);
    const timeout: std.Io.Timeout = .{ .duration = .{ .raw = .fromSeconds(2), .clock = .awake } };
    try pty.writeTimeout("ping", timeout);
    var buf: [4]u8 = undefined;
    try slave.writeStreamingAll(io, "pong");
    const n = try pty.readSomeTimeout(&buf, timeout);
    try std.testing.expectEqualStrings("pong", buf[0..n]);
}

test "fuzz Pty peer preserves bounded bytes" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) !void {
            var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
            defer threaded.deinit();
            const io = threaded.io();
            var pty = try Pty.init(io);
            defer pty.deinit();
            var slave = try std.Io.Dir.cwd().openFile(io, pty.path(), .{ .mode = .read_write });
            defer slave.close(io);
            var expected: [16]u8 = undefined;
            smith.bytesWithHash(&expected, 0);
            const timeout: std.Io.Timeout = .{ .duration = .{ .raw = .fromSeconds(2), .clock = .awake } };
            try pty.writeTimeout(&expected, timeout);
            var actual: [16]u8 = undefined;
            var got: usize = 0;
            while (got < actual.len) {
                const n = try slave.readStreaming(io, &.{actual[got..]});
                if (n == 0) break;
                got += n;
            }
            try std.testing.expectEqualSlices(u8, &expected, &actual);
        }
    }.run, .{});
}
