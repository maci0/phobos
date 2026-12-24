//! Native socket writes that shut the connection down when the peer stops reading.
const std = @import("std");
const Io = std.Io;
const socket_deadline = @import("socket_deadline.zig");
const SocketDeadline = socket_deadline.SocketDeadline;

pub const write_timeout: Io.Duration = .fromSeconds(5);

pub const DeadlineWriter = struct {
    io: Io,
    stream: Io.net.Stream,
    timeout: Io.Duration = write_timeout,
    deadline: ?Io.Clock.Timestamp = null,
    interface: Io.Writer,

    pub fn init(io: Io, stream: Io.net.Stream, buffer: []u8) DeadlineWriter {
        return .{ .io = io, .stream = stream, .interface = .{ .vtable = &.{ .drain = drain }, .buffer = buffer } };
    }

    /// Give the next frame written through `interface` its own deadline. The
    /// caller is the only writer of the stream.
    pub fn beginFrame(self: *DeadlineWriter) void {
        self.deadline = .fromNow(self.io, .{ .raw = self.timeout, .clock = .awake });
    }

    /// Send what the socket takes of `parts` without waiting, and return the
    /// count: 0 when the socket is full. Nothing may be left in the buffer. A
    /// caller that stops inside a frame must finish it before the next one.
    pub fn writeAvailable(self: *DeadlineWriter, parts: []const []const u8) error{WriteFailed}!usize {
        std.debug.assert(self.interface.end == 0);
        return socket_deadline.sendAvailable(.{ .socket_handle = self.stream.socket.handle, .data = parts }) catch |err| switch (err) {
            error.WouldBlock => 0,
            else => self.fail(),
        };
    }

    /// The same, but wait up to `timeout` for the socket to take something.
    pub fn writeSome(self: *DeadlineWriter, parts: []const []const u8) error{WriteFailed}!usize {
        std.debug.assert(self.interface.end == 0);
        return socket_deadline.write(self.io, .{ .socket_handle = self.stream.socket.handle, .data = parts }, .{ .duration = .{ .raw = self.timeout, .clock = .awake } }) catch |err| {
            defer if (err == error.Canceled) self.io.recancel();
            return self.fail();
        };
    }

    fn drain(w: *Io.Writer, data: []const []const u8, splat: usize) Io.Writer.Error!usize {
        const self: *DeadlineWriter = @alignCast(@fieldParentPtr("interface", w));
        if (self.deadline == null) self.beginFrame();
        return w.consume(socket_deadline.write(self.io, .{
            .socket_handle = self.stream.socket.handle,
            .header = w.buffered(),
            .data = data,
            .splat = splat,
        }, .{ .deadline = self.deadline.? }) catch |err| {
            // The caller sees only WriteFailed, so its task must meet the
            // cancellation again.
            defer if (err == error.Canceled) self.io.recancel();
            return self.fail();
        });
    }

    fn fail(self: *DeadlineWriter) error{WriteFailed} {
        self.shutdown();
        return error.WriteFailed;
    }

    /// Shut down both directions, which releases a blocked reader or writer,
    /// also when the task is being cancelled.
    pub fn shutdown(self: *DeadlineWriter) void {
        const protection = self.io.swapCancelProtection(.blocked);
        defer _ = self.io.swapCancelProtection(protection);
        self.stream.shutdown(self.io, .both) catch {};
    }
};

/// A connected TCP pair over loopback: `server` is the accepted end.
const LoopbackPair = struct {
    listener: Io.net.Server,
    client: Io.net.Stream,
    server: Io.net.Stream,

    fn init(io: Io) !LoopbackPair {
        var addr = try Io.net.IpAddress.parse("127.0.0.1", 0);
        var listener = try addr.listen(io, .{});
        errdefer listener.deinit(io);
        const client = try listener.socket.address.connect(io, .{ .mode = .stream });
        errdefer client.close(io);
        return .{ .listener = listener, .client = client, .server = try listener.accept(io) };
    }

    fn setBuffer(stream: Io.net.Stream, option: u32) !void {
        const bytes: c_int = 4096;
        if (std.c.setsockopt(stream.socket.handle, std.c.SOL.SOCKET, option, &bytes, @sizeOf(c_int)) != 0) return error.SocketOptionFailed;
    }

    fn deinit(self: *LoopbackPair, io: Io) void {
        self.server.close(io);
        self.client.close(io);
        self.listener.deinit(io);
    }
};

test "DeadlineWriter gives up on a peer that stops reading and shuts the socket down" {
    const io = std.testing.io;
    var pair = try LoopbackPair.init(io);
    defer pair.deinit(io);
    var buf: [1024]u8 = undefined;
    var out = DeadlineWriter.init(io, pair.server, &buf);
    out.timeout = .fromMilliseconds(100);
    out.beginFrame();
    const chunk: [64 * 1024]u8 = @splat('x');
    const start = Io.Clock.Timestamp.now(io, .awake);
    const failed = for (0..1024) |_| {
        out.interface.writeAll(&chunk) catch break true;
    } else false;
    try std.testing.expect(failed);
    try std.testing.expect(start.untilNow(io).raw.toMilliseconds() < 5000);
    var read_deadline: SocketDeadline = .{ .base_io = io, .timeout = .{ .deadline = .fromNow(io, .{ .raw = .fromSeconds(1), .clock = .awake }) } };
    var rbuf: [64 * 1024]u8 = undefined;
    var r = pair.client.reader(read_deadline.io(), &rbuf);
    _ = try r.interface.discardRemaining();
}

/// Writes one frame on its own task, so a test can bound a write that hangs.
const FrameTask = struct {
    out: *DeadlineWriter,
    frame: []const u8,
    failed: bool = false,
    done: Io.Event = .unset,

    fn run(self: *FrameTask) void {
        defer self.done.set(self.out.io);
        self.out.beginFrame();
        self.out.interface.writeAll(self.frame) catch {
            self.failed = true;
        };
    }
};

/// One frame larger than the send buffer fails at its deadline. The peer reads
/// nothing, or 64 bytes every 2 ms until long after the deadline.
fn expectFrameTimeout(reads: bool) !void {
    const io = std.testing.io;
    const frame: [256 * 1024]u8 = @splat('x');
    var pair = try LoopbackPair.init(io);
    defer pair.deinit(io);
    try LoopbackPair.setBuffer(pair.server, std.c.SO.SNDBUF);
    try LoopbackPair.setBuffer(pair.client, std.c.SO.RCVBUF);
    var out = DeadlineWriter.init(io, pair.server, &.{});
    out.timeout = .fromMilliseconds(100);
    var task: FrameTask = .{ .out = &out, .frame = &frame };
    var writing = try io.concurrent(FrameTask.run, .{&task});
    defer writing.await(io);
    // Releases a sender that ignored the deadline.
    defer pair.server.shutdown(io, .both) catch {};
    const limit: Io.Clock.Timestamp = .fromNow(io, .{ .raw = .fromSeconds(1), .clock = .awake });
    var read_deadline: SocketDeadline = .{ .base_io = io, .timeout = .{ .deadline = limit } };
    var buf: [64]u8 = undefined;
    var reader = pair.client.reader(read_deadline.io(), &buf);
    while (reads and !task.done.isSet() and limit.compare(.gt, .now(io, .awake))) {
        reader.interface.fillMore() catch break;
        reader.interface.tossBuffered();
        try io.sleep(.fromMilliseconds(2), .awake);
    }
    try task.done.waitTimeout(io, .{ .deadline = limit });
    try std.testing.expect(task.failed);
}

test "DeadlineWriter ends a frame larger than the send buffer when the peer never reads" {
    try expectFrameTimeout(false);
}

test "DeadlineWriter ends a frame larger than the send buffer when the peer reads slowly" {
    try expectFrameTimeout(true);
}

test "DeadlineWriter delivers a frame larger than the send buffer whole" {
    const io = std.testing.io;
    var pair = try LoopbackPair.init(io);
    defer pair.deinit(io);
    try LoopbackPair.setBuffer(pair.server, std.c.SO.SNDBUF);
    var frame: [256 * 1024]u8 = undefined;
    for (&frame, 0..) |*byte, i| byte.* = @truncate(i *% 31 +% i / 256);
    var out = DeadlineWriter.init(io, pair.server, &.{});
    var task: FrameTask = .{ .out = &out, .frame = &frame };
    var writing = try io.concurrent(FrameTask.run, .{&task});
    defer writing.await(io);
    defer pair.server.shutdown(io, .both) catch {};
    var read_deadline: SocketDeadline = .{ .base_io = io, .timeout = .{ .deadline = .fromNow(io, .{ .raw = .fromSeconds(5), .clock = .awake }) } };
    var buf: [4096]u8 = undefined;
    var reader = pair.client.reader(read_deadline.io(), &buf);
    var got: [frame.len]u8 = undefined;
    try reader.interface.readSliceAll(&got);
    try std.testing.expectEqualSlices(u8, &frame, &got);
    try task.done.waitTimeout(io, .{ .duration = .{ .raw = .fromSeconds(2), .clock = .awake } });
    try std.testing.expect(!task.failed);
}

test "DeadlineWriter shuts down a cancelled write and leaves the task cancelled" {
    const io = std.testing.io;
    var pair = try LoopbackPair.init(io);
    defer pair.deinit(io);
    try LoopbackPair.setBuffer(pair.server, std.c.SO.SNDBUF);
    try LoopbackPair.setBuffer(pair.client, std.c.SO.RCVBUF);
    const Writer = struct {
        fn run(out: *DeadlineWriter, frame: []const u8) Io.Cancelable!bool {
            out.interface.writeAll(frame) catch {
                try out.io.checkCancel();
                return false;
            };
            return true;
        }
    };
    const frame: [256 * 1024]u8 = @splat('x');
    var out = DeadlineWriter.init(io, pair.server, &.{});
    var writing = try io.concurrent(Writer.run, .{ &out, &frame });
    try std.testing.expectError(error.Canceled, writing.cancel(io));
    var read_deadline: SocketDeadline = .{ .base_io = io, .timeout = .{ .deadline = .fromNow(io, .{ .raw = .fromSeconds(1), .clock = .awake }) } };
    var buf: [4096]u8 = undefined;
    var reader = pair.client.reader(read_deadline.io(), &buf);
    _ = try reader.interface.discardRemaining();
}

test "writeAvailable takes what fits, returns 0 when full and fails on a closed peer" {
    const io = std.testing.io;
    var pair = try LoopbackPair.init(io);
    defer pair.deinit(io);
    try LoopbackPair.setBuffer(pair.server, std.c.SO.SNDBUF);
    var frame: [256 * 1024]u8 = undefined;
    for (&frame, 0..) |*byte, i| byte.* = @truncate(i *% 31 +% i / 256);
    var out = DeadlineWriter.init(io, pair.server, &.{});
    try std.testing.expectEqual(@as(usize, 0), try out.writeAvailable(&.{""}));
    var sent: usize = 0;
    var full = false;
    var read_deadline: SocketDeadline = .{ .base_io = io, .timeout = .{ .deadline = .fromNow(io, .{ .raw = .fromSeconds(5), .clock = .awake }) } };
    var buf: [4096]u8 = undefined;
    var reader = pair.client.reader(read_deadline.io(), &buf);
    var got: usize = 0;
    while (got < frame.len) {
        while (sent < frame.len) {
            const count = try out.writeAvailable(&.{ frame[sent..][0..@min(7, frame.len - sent)], frame[@min(sent + 7, frame.len)..] });
            if (count == 0) {
                full = true;
                break;
            }
            sent += count;
        }
        const bytes = try reader.interface.peekGreedy(1);
        try std.testing.expectEqualSlices(u8, frame[got..][0..bytes.len], bytes);
        got += bytes.len;
        reader.interface.toss(bytes.len);
    }
    try std.testing.expect(full);
    try pair.server.shutdown(io, .send);
    try std.testing.expectError(error.WriteFailed, out.writeAvailable(&.{"late"}));
}

test "fuzz writeAvailable: counts match the bytes that arrive" {
    const io = std.testing.io;
    var pair = try LoopbackPair.init(io);
    defer pair.deinit(io);
    try std.testing.fuzz(&pair, struct {
        fn run(p: *LoopbackPair, smith: *std.testing.Smith) !void {
            var bytes: [64]u8 = undefined;
            smith.bytesWithHash(&bytes, 0);
            const len = smith.valueRangeAtMostWithHash(u8, 0, bytes.len, 1);
            var out = DeadlineWriter.init(std.testing.io, p.server, &.{});
            const count = try out.writeAvailable(&.{ bytes[0 .. len / 2], bytes[len / 2 .. len] });
            var read_deadline: SocketDeadline = .{ .base_io = std.testing.io, .timeout = .{ .deadline = .fromNow(std.testing.io, .{ .raw = .fromSeconds(2), .clock = .awake }) } };
            var reader = p.client.reader(read_deadline.io(), &.{});
            var got: [64]u8 = undefined;
            try reader.interface.readSliceAll(got[0..count]);
            try std.testing.expectEqualSlices(u8, bytes[0..count], got[0..count]);
        }
    }.run, .{});
}

test "DeadlineWriter keeps the first deadline across successful partial frame writes" {
    const io = std.testing.io;
    var pair = try LoopbackPair.init(io);
    defer pair.deinit(io);
    var out = DeadlineWriter.init(io, pair.server, &.{});
    out.timeout = .fromMilliseconds(20);
    out.beginFrame();
    try out.interface.writeAll("first");
    try Io.sleep(io, .fromMilliseconds(30), .awake);
    try std.testing.expectError(error.WriteFailed, out.interface.writeAll("second"));
    var read_deadline: SocketDeadline = .{ .base_io = io, .timeout = .{ .deadline = .fromNow(io, .{ .raw = .fromSeconds(1), .clock = .awake }) } };
    var buf: [16]u8 = undefined;
    var reader = pair.client.reader(read_deadline.io(), &buf);
    try std.testing.expectEqualStrings("first", try reader.interface.take(5));
    try std.testing.expectError(error.EndOfStream, reader.interface.takeByte());
}

test "DeadlineWriter starts a fresh budget after an idle completed frame" {
    const io = std.testing.io;
    var pair = try LoopbackPair.init(io);
    defer pair.deinit(io);
    var out = DeadlineWriter.init(io, pair.server, &.{});
    out.timeout = .fromMilliseconds(20);
    out.beginFrame();
    try out.interface.writeAll("first");
    try Io.sleep(io, .fromMilliseconds(30), .awake);
    out.beginFrame();
    try out.interface.writeAll("second");
    var read_deadline: SocketDeadline = .{ .base_io = io, .timeout = .{ .deadline = .fromNow(io, .{ .raw = .fromSeconds(1), .clock = .awake }) } };
    var buf: [16]u8 = undefined;
    var reader = pair.client.reader(read_deadline.io(), &buf);
    try std.testing.expectEqualStrings("firstsecond", try reader.interface.take(11));
}

test "fuzz DeadlineWriter delivers every byte to a reading peer" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            const io = std.testing.io;
            var pair = try LoopbackPair.init(io);
            defer pair.deinit(io);
            var payload: [9000]u8 = undefined;
            const n = smith.valueRangeAtMostWithHash(u16, 0, payload.len, 0);
            smith.bytesWithHash(payload[0..n], 1);
            var buf: [100]u8 = undefined;
            var out = DeadlineWriter.init(io, pair.server, &buf);
            out.beginFrame();
            try out.interface.writeAll(payload[0..n]);
            try out.interface.splatBytesAll("ab", 3);
            try out.interface.flush();
            try pair.server.shutdown(io, .send);
            var read_deadline: SocketDeadline = .{ .base_io = io, .timeout = .{ .deadline = .fromNow(io, .{ .raw = .fromSeconds(1), .clock = .awake }) } };
            var rbuf: [16 * 1024]u8 = undefined;
            var reader = pair.client.reader(read_deadline.io(), &rbuf);
            var got: Io.Writer.Allocating = .init(std.testing.allocator);
            defer got.deinit();
            _ = try reader.interface.streamRemaining(&got.writer);
            try std.testing.expectEqualSlices(u8, payload[0..n], got.written()[0..n]);
            try std.testing.expectEqualStrings("ababab", got.written()[n..]);
        }
    }.run, .{});
}
