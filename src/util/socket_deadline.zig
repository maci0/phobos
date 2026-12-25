//! Absolute deadlines for native socket readers and writers.
const std = @import("std");
const Io = std.Io;

pub const SocketDeadline = struct {
    base_io: Io,
    timeout: Io.Timeout,

    /// This adapter only supports socket read/write operations. It must outlive
    /// every native reader or writer using the returned handle.
    pub fn io(self: *SocketDeadline) Io {
        return .{ .userdata = self, .vtable = &vtable };
    }

    const vtable: Io.VTable = blk: {
        var result = Io.failing.vtable.*;
        result.operate = operate;
        break :blk result;
    };

    fn operate(userdata: ?*anyopaque, operation: Io.Operation) Io.Cancelable!Io.Operation.Result {
        const self: *SocketDeadline = @ptrCast(@alignCast(userdata.?));
        switch (operation) {
            .net_read => return self.base_io.operateTimeout(operation, self.timeout) catch |err| switch (err) {
                error.Canceled => |e| return e,
                error.Timeout => .{ .net_read = error.ConnectionTimedOut },
                error.ConcurrencyUnavailable => .{ .net_read = error.SystemResources },
            },
            .net_write => |o| return .{ .net_write = write(self.base_io, o, self.timeout) catch |err| switch (err) {
                error.Canceled => |e| return e,
                else => |e| e,
            } },
            else => unreachable,
        }
    }
};

/// Send as much of `o` as the socket takes at once, waiting for room until
/// `timeout`. The deadline of a `std.Io.Threaded` `net_write` covers only the
/// wait for the first room: its send then blocks until everything is queued.
pub fn write(io: Io, o: Io.Operation.NetWrite, timeout: Io.Timeout) (Io.Cancelable || Io.Operation.NetWrite.Error)!usize {
    if (timeout == .none) return (try io.operate(.{ .net_write = o })).net_write;
    const limit = timeout.toDeadline(io);
    var backoff_ms: u32 = 0;
    while (true) {
        try io.checkCancel();
        if (limit.deadline.compare(.lte, .now(io, limit.deadline.clock))) return error.ConnectionTimedOut;
        return sendAvailable(o) catch |err| switch (err) {
            error.WouldBlock => {
                // Short of memory, the kernel can refuse a send to a socket
                // that polls as writable.
                if (backoff_ms > 0) {
                    try io.sleep(.fromMilliseconds(backoff_ms), .awake);
                    backoff_ms = @min(backoff_ms * 2, 16);
                } else {
                    backoff_ms = 1;
                }
                // An empty write returns once the socket has room.
                const ready = io.operateTimeout(.{ .net_write = .{ .socket_handle = o.socket_handle, .data = &.{""} } }, limit) catch |wait_err| switch (wait_err) {
                    error.Canceled => |e| return e,
                    error.Timeout => return error.ConnectionTimedOut,
                    error.ConcurrencyUnavailable => return error.SystemResources,
                };
                _ = try ready.net_write;
                continue;
            },
            else => |e| return e,
        };
    }
}

/// Send what the socket takes at once. `std.Io` has no stream send that
/// returns instead of blocking.
pub fn sendAvailable(o: Io.Operation.NetWrite) (error{WouldBlock} || Io.Operation.NetWrite.Error)!usize {
    std.debug.assert(o.control.len == 0);
    var parts: [16]std.posix.iovec_const = undefined;
    var count: usize = 0;
    const pattern = o.data.len - 1;
    for (0..1 + pattern + @min(o.splat, parts.len)) |i| {
        const bytes = if (i == 0) o.header else o.data[@min(i - 1, pattern)];
        if (bytes.len == 0) continue;
        if (count == parts.len) break;
        parts[count] = .{ .base = bytes.ptr, .len = bytes.len };
        count += 1;
    }
    const message: std.c.msghdr_const = .{ .name = null, .namelen = 0, .iov = &parts, .iovlen = @intCast(count), .control = null, .controllen = 0, .flags = 0 };
    while (true) {
        const sent = std.c.sendmsg(o.socket_handle, &message, std.c.MSG.DONTWAIT | std.c.MSG.NOSIGNAL);
        return switch (std.c.errno(sent)) {
            .SUCCESS => @intCast(sent),
            .INTR => continue,
            .AGAIN => error.WouldBlock,
            .PIPE, .NOTCONN => error.SocketUnconnected,
            .CONNRESET => error.ConnectionResetByPeer,
            .TIMEDOUT => error.ConnectionTimedOut,
            .NOBUFS, .NOMEM => error.SystemResources,
            .HOSTUNREACH => error.HostUnreachable,
            .NETUNREACH => error.NetworkUnreachable,
            .NETDOWN => error.NetworkDown,
            else => |err| std.posix.unexpectedErrno(err),
        };
    }
}

test "native socket reader fails at its absolute deadline" {
    const io = std.testing.io;
    var listener = try (try Io.net.IpAddress.parse("127.0.0.1", 0)).listen(io, .{});
    defer listener.deinit(io);
    const client = try listener.socket.address.connect(io, .{ .mode = .stream });
    defer client.close(io);
    const server = try listener.accept(io);
    defer server.close(io);
    var deadline: SocketDeadline = .{ .base_io = io, .timeout = .{ .deadline = .fromNow(io, .{ .raw = .fromMilliseconds(20), .clock = .awake }) } };
    var buffer: [16]u8 = undefined;
    var reader = server.reader(deadline.io(), &buffer);
    try std.testing.expectError(error.ReadFailed, reader.interface.takeByte());
    try std.testing.expectEqual(error.ConnectionTimedOut, reader.err.?);
}

test "one write larger than the send buffer ends at its deadline on a Unix socket" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path: [128]u8 = undefined;
    const address = try Io.net.UnixAddress.init(try @import("../testutil/tmp_path.zig").path(&path, &tmp, "s"));
    var listener = try address.listen(io, .{});
    defer listener.deinit(io);
    const payload: [512 * 1024]u8 = @splat('x');
    const limit: Io.Clock.Duration = .{ .raw = .fromMilliseconds(50), .clock = .awake };
    for ([_]bool{ false, true }) |absolute| {
        const timeout: Io.Timeout = if (absolute) .{ .deadline = .fromNow(io, limit) } else .{ .duration = limit };
        const client = try address.connect(io);
        defer client.close(io);
        const server = try listener.accept(io);
        defer server.close(io);
        const Task = struct {
            fn run(stream: Io.net.Stream, expiry: Io.Timeout, bytes: []const u8, done: *Io.Event) anyerror!void {
                defer done.set(std.testing.io);
                var deadline: SocketDeadline = .{ .base_io = std.testing.io, .timeout = expiry };
                var writer = stream.writer(deadline.io(), &.{});
                try std.testing.expectError(error.WriteFailed, writer.interface.writeAll(bytes));
                try std.testing.expectEqual(error.ConnectionTimedOut, writer.err.?);
            }
        };
        var done: Io.Event = .unset;
        var writing = try io.concurrent(Task.run, .{ client, timeout, &payload, &done });
        const ended = done.waitTimeout(io, .{ .duration = .{ .raw = .fromSeconds(1), .clock = .awake } });
        // Releases a sender that ignored the deadline.
        client.shutdown(io, .both) catch {};
        const result = writing.await(io);
        try ended;
        try result;
    }
}

test "fuzz native deadline sockets preserve payloads and repeated writes" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            const io = std.testing.io;
            var listener = try (try Io.net.IpAddress.parse("127.0.0.1", 0)).listen(io, .{});
            defer listener.deinit(io);
            const client = try listener.socket.address.connect(io, .{ .mode = .stream });
            defer client.close(io);
            const server = try listener.accept(io);
            defer server.close(io);
            var deadline: SocketDeadline = .{ .base_io = io, .timeout = .{ .deadline = .fromNow(io, .{ .raw = .fromSeconds(1), .clock = .awake }) } };
            var bytes: [256]u8 = undefined;
            const len = smith.valueRangeAtMostWithHash(u16, 0, bytes.len, 0);
            smith.bytesWithHash(bytes[0..len], 1);
            var writer = client.writer(deadline.io(), &.{});
            try writer.interface.writeAll(bytes[0..len]);
            try writer.interface.splatBytesAll("ab", 3);
            var buffer: [512]u8 = undefined;
            var reader = server.reader(deadline.io(), &buffer);
            try std.testing.expectEqualSlices(u8, bytes[0..len], try reader.interface.take(len));
            try std.testing.expectEqualStrings("ababab", try reader.interface.take(6));
        }
    }.run, .{});
}
