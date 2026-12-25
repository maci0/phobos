//! The frames one WebSocket connection sends.
//!
//! `send` never waits for the client unless it is asked to: what the socket does
//! not take at once is queued, and one task at a time writes the queue. So a
//! notification costs a caller that holds Core no more than one send per client,
//! whether or not the client reads. Frames leave in the order of the `send` calls.
//!
//! A client that takes nothing for `deadline_writer.write_timeout`, or falls
//! further behind than the limits below, is disconnected. A client that takes
//! every frame at once needs no memory here.

const std = @import("std");
const Io = std.Io;
const Opcode = std.http.Server.WebSocket.Opcode;

/// What the transport offers for one connection.
pub const Sink = struct {
    context: *anyopaque,
    /// Send the start of `parts`, which continue one frame, and return the
    /// count. Without `wait` it may be 0. An error means the connection is lost.
    write: *const fn (context: *anyopaque, parts: *const [2][]const u8, wait: bool) anyerror!usize,
    /// End the reads and writes of the connection, also those in progress.
    shutdown: *const fn (context: *anyopaque) void,
};

/// State of all the connections of one registry.
pub const Shared = struct {
    /// Must be thread-safe.
    alloc: std.mem.Allocator,
    queued: std.atomic.Value(usize) = .init(0),
};

pub const Framing = enum {
    websocket,
    /// Moonraker's local socket: the text, ended by `terminator`. JSON escapes
    /// that byte. There are no control frames.
    terminated,
};

pub const terminator = 0x03;

/// A frame a server sends, without a mask.
const Frame = struct {
    head: [10]u8 = undefined,
    head_len: u8,
    payload: []const u8,
    /// Follows `payload` in place of a header.
    tail: []const u8 = "",
    sent: usize = 0,

    fn terminated(payload: []const u8) Frame {
        return .{ .head_len = 0, .payload = payload, .tail = &.{terminator} };
    }

    fn init(opcode: Opcode, payload: []const u8) Frame {
        var frame: Frame = .{ .head_len = 2, .payload = payload };
        frame.head[0] = 0x80 | @as(u8, @backingInt(opcode));
        if (payload.len < 126) {
            frame.head[1] = @intCast(payload.len);
        } else if (payload.len <= std.math.maxInt(u16)) {
            frame.head[1] = 126;
            std.mem.writeInt(u16, frame.head[2..4], @intCast(payload.len), .big);
            frame.head_len = 4;
        } else {
            frame.head[1] = 127;
            std.mem.writeInt(u64, frame.head[2..10], payload.len, .big);
            frame.head_len = 10;
        }
        return frame;
    }

    fn rest(self: *const Frame) [2][]const u8 {
        if (self.tail.len != 0) return .{ self.payload[@min(self.sent, self.payload.len)..], self.tail[self.sent -| self.payload.len..] };
        return .{ self.head[@min(self.sent, self.head_len)..self.head_len], self.payload[self.sent -| self.head_len..] };
    }

    fn done(self: *const Frame) bool {
        return self.sent == self.head_len + self.payload.len + self.tail.len;
    }
};

/// A frame that waits for room in the socket.
const Pending = struct {
    node: std.DoublyLinkedList.Node = .{},
    frame: Frame,
    /// Set when the frame leaves the queue. Null when the queue owns the frame.
    ended: ?*Io.Event = null,

    fn from(node: *std.DoublyLinkedList.Node) *Pending {
        return @alignCast(@fieldParentPtr("node", node));
    }

    fn size(self: *const Pending) usize {
        return @sizeOf(Pending) + self.frame.payload.len;
    }
};

pub const Outbox = struct {
    shared: *Shared,
    /// Connection id, for the log.
    id: u64,
    /// Set before `attach`.
    framing: Framing = .websocket,
    /// Guards the fields below. Held only for bookkeeping and sends that do not wait.
    mutex: Io.Mutex = .init,
    /// Null before the session starts. Frames are dropped then.
    sink: ?Sink = null,
    /// Empty unless `flushing`.
    queue: std.DoublyLinkedList = .{},
    /// Memory of the frames that the queue owns.
    queued: usize = 0,
    /// One task writes the queue, or `hold` was called.
    flushing: bool = false,
    /// A Close frame was sent; nothing may follow it.
    closing: bool = false,
    /// The connection is lost or closed. Nothing is sent any more.
    dead: bool = false,
    flusher: Io.Group = .init,
    /// Set when `flushing` ends. Only `close` waits for it.
    drained: Io.Event = .unset,

    /// Memory of the frames that wait for one client: allows large file
    /// listings to drain over slow Wi-Fi while status updates arrive behind
    /// them. A single frame may exceed it.
    pub const max_queued = 512 * 1024;
    /// The same over all clients; each may still have `min_queued`.
    pub const max_queued_total = 2 * 1024 * 1024;
    pub const min_queued = 32 * 1024;

    pub const Delivery = enum {
        /// Return at once; the queue copies what is left of the frame.
        queue,
        /// Return when the frame is sent or the connection lost. Never under Core.
        wait,
    };

    /// Send one frame after the ones sent before it. After a Close, and before
    /// the session has started, it is dropped.
    pub fn send(self: *Outbox, io: Io, opcode: Opcode, payload: []const u8, delivery: Delivery) error{ConnectionDead}!void {
        var ended: Io.Event = .unset;
        var own: Pending = .{
            .frame = switch (self.framing) {
                .websocket => .init(opcode, payload),
                .terminated => .terminated(payload),
            },
            .ended = &ended,
        };
        const flush_own = blk: {
            self.mutex.lockUncancelable(io);
            defer self.mutex.unlock(io);
            if (self.dead) return error.ConnectionDead;
            if (self.closing) return;
            if (!self.flushing) {
                const sink = self.sink orelse return;
                own.frame.sent = sink.write(sink.context, &own.frame.rest(), false) catch |err| return self.lose(err);
            }
            self.closing = opcode == .connection_close;
            if (own.frame.done()) return;
            if (delivery == .queue) {
                self.enqueueCopy(own.frame) catch |err| return self.lose(err);
                if (!self.flushing) try self.startFlush(io);
                return;
            }
            self.queue.append(&own.node);
            defer self.flushing = true;
            break :blk !self.flushing;
        };
        if (flush_own) self.flush(io, &own) else ended.waitUncancelable(io);
        if (!own.frame.done()) return error.ConnectionDead;
    }

    /// Caller holds the mutex.
    fn enqueueCopy(self: *Outbox, frame: Frame) error{ OutOfMemory, TooFarBehind }!void {
        const alloc = self.shared.alloc;
        var copy: Pending = .{ .frame = frame };
        const total = self.queued +| copy.size();
        if (self.queued != 0 and total > max_queued) return error.TooFarBehind;
        if (self.queued != 0 and total > min_queued and self.shared.queued.load(.monotonic) +| copy.size() > max_queued_total) return error.TooFarBehind;
        copy.frame.payload = try alloc.dupe(u8, frame.payload);
        errdefer alloc.free(copy.frame.payload);
        const pending = try alloc.create(Pending);
        pending.* = copy;
        self.queue.append(&pending.node);
        self.queued = total;
        _ = self.shared.queued.fetchAdd(copy.size(), .monotonic);
    }

    /// Caller holds the mutex and has taken `pending` from the queue. The memory
    /// of a frame the queue does not own may be gone after this.
    fn release(self: *Outbox, io: Io, pending: *Pending) void {
        if (pending.ended) |ended| ended.set(io) else self.free(pending);
    }

    fn free(self: *Outbox, pending: *Pending) void {
        self.queued -= pending.size();
        _ = self.shared.queued.fetchSub(pending.size(), .monotonic);
        self.shared.alloc.free(pending.frame.payload);
        self.shared.alloc.destroy(pending);
    }

    /// Caller holds the mutex, and nobody else writes the queue.
    fn startFlush(self: *Outbox, io: Io) error{ConnectionDead}!void {
        self.flushing = true;
        self.flusher.concurrent(io, flush, .{ self, io, null }) catch |err| {
            self.endFlush(io);
            return self.lose(err);
        };
    }

    /// Write the queue until it is empty, or until `own` is sent: another task
    /// then writes the rest, because the caller has more to do than that.
    fn flush(self: *Outbox, io: Io, own: ?*const Pending) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        while (!self.dead) {
            const pending: *Pending = .from(self.queue.first orelse break);
            const sink = self.sink.?;
            const rest = pending.frame.rest();
            self.mutex.unlock(io);
            const written = sink.write(sink.context, &rest, true);
            self.mutex.lockUncancelable(io);
            pending.frame.sent += written catch |err| {
                self.lose(err) catch {};
                break;
            };
            if (!pending.frame.done()) continue;
            _ = self.queue.popFirst();
            self.release(io, pending);
            if (pending == own and self.queue.first != null and !self.dead) return self.startFlush(io) catch {};
        }
        self.endFlush(io);
    }

    /// Drop what is left in the queue. Caller holds the mutex.
    fn endFlush(self: *Outbox, io: Io) void {
        while (self.queue.popFirst()) |node| self.release(io, .from(node));
        self.flushing = false;
        self.drained.set(io);
    }

    /// Shut the connection down, which also ends the session's read. The first
    /// reason is logged. Caller holds the mutex.
    fn lose(self: *Outbox, reason: anyerror) error{ConnectionDead}!void {
        if (!self.dead) std.log.warn("websocket connection {d} ended: {s}", .{ self.id, @errorName(reason) });
        self.dead = true;
        if (self.sink) |sink| sink.shutdown(sink.context);
        return error.ConnectionDead;
    }

    /// End the connection because of `reason`.
    pub fn abort(self: *Outbox, io: Io, reason: anyerror) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.lose(reason) catch {};
    }

    /// Queue every frame until `attach`: the transport writes the upgrade
    /// response meanwhile.
    pub fn hold(self: *Outbox, io: Io) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.flushing = true;
    }

    /// Start sending. `sink` must stay valid until `close` returns.
    pub fn attach(self: *Outbox, io: Io, sink: Sink) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.sink = sink;
        if (self.dead) {
            sink.shutdown(sink.context);
            self.endFlush(io);
            return;
        }
        if (self.queue.first == null) self.flushing = false else self.startFlush(io) catch {};
    }

    /// Whether frames wait for the client.
    pub fn behind(self: *Outbox, io: Io) bool {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        return self.flushing;
    }

    /// Give the queue `grace` to be sent, then shut the connection down. A
    /// `send` that waits ends too. The session calls it once.
    pub fn close(self: *Outbox, io: Io, grace: Io.Duration) void {
        const wait = blk: {
            self.mutex.lockUncancelable(io);
            defer self.mutex.unlock(io);
            self.drained.reset();
            break :blk self.flushing and grace.nanoseconds != 0;
        };
        if (wait) self.drained.waitTimeout(io, .{ .duration = .{ .raw = grace, .clock = .awake } }) catch |err| switch (err) {
            error.Timeout => {},
            error.Canceled => io.recancel(),
        };
        {
            self.mutex.lockUncancelable(io);
            defer self.mutex.unlock(io);
            self.dead = true;
            if (self.sink) |sink| sink.shutdown(sink.context);
        }
        self.flusher.cancel(io);
    }

    /// Free what a connection that never started its session left behind.
    pub fn deinit(self: *Outbox) void {
        while (self.queue.popFirst()) |node| self.free(.from(node));
    }
};

/// A client that takes as many bytes as the test gives it room for.
const TestClient = struct {
    io: Io,
    mutex: Io.Mutex = .init,
    changed: Io.Condition = .init,
    room: usize = 0,
    /// Writes that wait for room.
    waiting: usize = 0,
    stopped: bool = false,
    got: std.ArrayList(u8) = .empty,

    fn sink(self: *TestClient) Sink {
        return .{ .context = self, .write = write, .shutdown = shutdown };
    }

    fn write(context: *anyopaque, parts: *const [2][]const u8, wait: bool) anyerror!usize {
        const self: *TestClient = @ptrCast(@alignCast(context));
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        while (self.room == 0 and !self.stopped) {
            if (!wait) return 0;
            self.waiting += 1;
            self.changed.broadcast(self.io);
            self.changed.waitUncancelable(self.io, &self.mutex);
            self.waiting -= 1;
        }
        if (self.stopped) return error.WriteFailed;
        var count: usize = 0;
        for (parts) |part| {
            const taken = part[0..@min(part.len, self.room)];
            try self.got.appendSlice(std.testing.allocator, taken);
            self.room -= taken.len;
            count += taken.len;
        }
        self.changed.broadcast(self.io);
        return count;
    }

    fn shutdown(context: *anyopaque) void {
        const self: *TestClient = @ptrCast(@alignCast(context));
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.stopped = true;
        self.changed.broadcast(self.io);
    }

    fn give(self: *TestClient, room: usize) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.room += room;
        self.changed.broadcast(self.io);
    }

    /// Wait until a task waits for room.
    fn expectBlocked(self: *TestClient) !void {
        const deadline: Io.Timeout = .{ .deadline = .fromNow(self.io, .{ .raw = .fromSeconds(5), .clock = .awake }) };
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        while (self.waiting == 0 or self.room != 0) try self.changed.waitTimeout(self.io, &self.mutex, deadline);
    }

    /// Wait for `count` bytes and check that they are the frames `expected`.
    fn expectFrames(self: *TestClient, expected: []const []const u8) !void {
        var count: usize = 0;
        for (expected) |payload| count += Frame.init(.text, payload).head_len + payload.len;
        const deadline: Io.Timeout = .{ .deadline = .fromNow(self.io, .{ .raw = .fromSeconds(5), .clock = .awake }) };
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        while (self.got.items.len < count) try self.changed.waitTimeout(self.io, &self.mutex, deadline);
        var in: Io.Reader = .fixed(self.got.items);
        for (expected) |payload| {
            const frame = try takeFrame(&in);
            try std.testing.expectEqualStrings(payload, frame.payload);
            try std.testing.expectEqual(0x81, frame.first);
        }
        try std.testing.expectEqual(0, in.bufferedLen());
    }

    fn takeFrame(in: *Io.Reader) !struct { first: u8, payload: []const u8 } {
        const head = (try in.takeArray(2)).*;
        const len: usize = switch (head[1]) {
            126 => try in.takeInt(u16, .big),
            127 => @intCast(try in.takeInt(u64, .big)),
            else => |short| short,
        };
        return .{ .first = head[0], .payload = try in.take(len) };
    }
};

const TestOutbox = struct {
    shared: Shared = .{ .alloc = std.testing.allocator },
    outbox: Outbox,
    client: TestClient,

    fn init(self: *TestOutbox, room: usize) void {
        self.* = .{ .client = .{ .io = std.testing.io, .room = room }, .outbox = .{ .shared = &self.shared, .id = 1 } };
        self.outbox.attach(std.testing.io, self.client.sink());
    }

    fn deinit(self: *TestOutbox) void {
        self.outbox.close(std.testing.io, .zero);
        self.outbox.deinit();
        self.client.got.deinit(std.testing.allocator);
        std.debug.assert(self.shared.queued.load(.monotonic) == 0 and self.outbox.queued == 0);
    }

    /// Whether the last frame in the queue is one that a sender waits for.
    fn replyQueued(self: *TestOutbox) bool {
        self.outbox.mutex.lockUncancelable(std.testing.io);
        defer self.outbox.mutex.unlock(std.testing.io);
        return Pending.from(self.outbox.queue.last.?).ended != null;
    }

    fn sendLater(self: *TestOutbox, payload: []const u8) Io.ConcurrentError!Io.Future(error{ConnectionDead}!void) {
        return std.testing.io.concurrent(Outbox.send, .{ &self.outbox, std.testing.io, .text, payload, .wait });
    }
};

test "a frame that fits is sent at once with the right header" {
    const large: [65536]u8 = @splat('x');
    for ([_]usize{ 0, 125, 126, 65535, 65536 }) |len| {
        var t: TestOutbox = undefined;
        t.init(std.math.maxInt(usize));
        defer t.deinit();
        try t.outbox.send(std.testing.io, .text, large[0..len], .queue);
        try t.outbox.send(std.testing.io, .text, "next", .wait);
        try std.testing.expect(!t.outbox.behind(std.testing.io));
        try t.client.expectFrames(&.{ large[0..len], "next" });
    }
}

test "frames behind one that was sent in part leave whole and in order" {
    const io = std.testing.io;
    var t: TestOutbox = undefined;
    t.init(3);
    defer t.deinit();
    try t.outbox.send(io, .text, "first", .queue);
    try t.client.expectBlocked();
    try std.testing.expect(t.outbox.behind(io));
    try t.outbox.send(io, .text, "second", .queue);
    var reply = try t.sendLater("reply");
    defer reply.cancel(io) catch {};
    for (0..5000) |_| {
        if (t.replyQueued()) break;
        try io.sleep(.fromMilliseconds(1), .awake);
    } else return error.Timeout;
    try t.outbox.send(io, .text, "third", .queue);
    for (0..9) |_| {
        t.client.give(1);
        try t.client.expectBlocked();
    }
    t.client.give(1000);
    try reply.await(io);
    try t.client.expectFrames(&.{ "first", "second", "reply", "third" });
    t.outbox.close(io, .fromSeconds(5));
    try std.testing.expectEqual(0, t.shared.queued.load(.monotonic));
}

test "a reply that writes the queue itself returns once it is sent" {
    const io = std.testing.io;
    var t: TestOutbox = undefined;
    t.init(0);
    defer t.deinit();
    var reply = try t.sendLater("reply");
    defer reply.cancel(io) catch {};
    try t.client.expectBlocked();
    try t.outbox.send(io, .text, "after", .queue);
    t.client.give(2 + "reply".len);
    try reply.await(io);
    try t.client.expectBlocked();
    try t.client.expectFrames(&.{"reply"});
    t.client.give(1000);
    try t.client.expectFrames(&.{ "reply", "after" });
}

test "a client too far behind loses the connection, one frame has no limit" {
    const io = std.testing.io;
    const alloc = std.testing.allocator;
    const large = try alloc.alloc(u8, Outbox.max_queued + 1);
    defer alloc.free(large);
    @memset(large, 'x');
    var t: TestOutbox = undefined;
    t.init(0);
    defer t.deinit();
    try t.outbox.send(io, .text, large, .queue);
    try std.testing.expectError(error.ConnectionDead, t.outbox.send(io, .text, "x", .queue));
    try std.testing.expect(t.client.stopped);
    try std.testing.expectError(error.ConnectionDead, t.outbox.send(io, .text, "x", .queue));
}

test "at the total limit a client may still have a small queue" {
    const io = std.testing.io;
    var t: TestOutbox = undefined;
    t.init(0);
    defer t.deinit();
    _ = t.shared.queued.fetchAdd(Outbox.max_queued_total, .monotonic);
    defer _ = t.shared.queued.fetchSub(Outbox.max_queued_total, .monotonic);
    const part: [Outbox.min_queued / 4]u8 = @splat('x');
    for (0..3) |_| try t.outbox.send(io, .text, &part, .queue);
    try std.testing.expectError(error.ConnectionDead, t.outbox.send(io, .text, &part, .queue));
}

test "close ends a send that waits, and lets a client catch up before that" {
    const io = std.testing.io;
    var t: TestOutbox = undefined;
    t.init(0);
    defer t.deinit();
    var reply = try t.sendLater("reply");
    defer reply.cancel(io) catch {};
    try t.client.expectBlocked();
    t.outbox.close(io, .fromMilliseconds(1));
    try std.testing.expectError(error.ConnectionDead, reply.await(io));

    var late: TestOutbox = undefined;
    late.init(1);
    defer late.deinit();
    try late.outbox.send(io, .connection_close, "", .queue);
    try late.client.expectBlocked();
    // Nothing follows a Close.
    try late.outbox.send(io, .text, "dropped", .queue);
    var closing = try io.concurrent(Outbox.close, .{ &late.outbox, io, .fromSeconds(5) });
    late.client.give(1000);
    closing.await(io);
    try std.testing.expectEqualStrings("\x88\x00", late.client.got.items);
}

test "without a task for the queue the connection ends and every sender returns" {
    const io = std.testing.io;
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{ .concurrent_limit = .nothing });
    defer threaded.deinit();
    const taskless = threaded.io();
    var t: TestOutbox = undefined;
    t.init(0);
    defer t.deinit();
    try std.testing.expectError(error.ConnectionDead, t.outbox.send(taskless, .text, "x", .queue));

    var handed: TestOutbox = undefined;
    handed.init(0);
    defer handed.deinit();
    // This one writes the queue, and has nobody to leave the rest to.
    var first = try io.concurrent(Outbox.send, .{ &handed.outbox, taskless, .text, "first", .wait });
    defer first.cancel(io) catch {};
    try handed.client.expectBlocked();
    try handed.outbox.send(taskless, .text, "second", .queue);
    var third = try io.concurrent(Outbox.send, .{ &handed.outbox, taskless, .text, "third", .wait });
    defer third.cancel(io) catch {};
    handed.client.give(2 + "first".len);
    try first.await(io);
    try std.testing.expectError(error.ConnectionDead, third.await(io));
    try handed.client.expectFrames(&.{"first"});
}

test "frames sent during the upgrade follow it, and earlier ones are dropped" {
    const io = std.testing.io;
    var shared: Shared = .{ .alloc = std.testing.allocator };
    var outbox: Outbox = .{ .shared = &shared, .id = 1 };
    defer outbox.deinit();
    try outbox.send(io, .text, "too early", .queue);
    outbox.hold(io);
    try outbox.send(io, .text, "one", .queue);
    try outbox.send(io, .text, "two", .queue);
    var client: TestClient = .{ .io = io, .room = 1000 };
    defer client.got.deinit(std.testing.allocator);
    outbox.attach(io, client.sink());
    defer outbox.close(io, .zero);
    try client.expectFrames(&.{ "one", "two" });
    // The client has the last frame before the queue has freed it.
    outbox.close(io, .fromSeconds(5));

    // A failed upgrade leaves its queue to `deinit`.
    var failed: Outbox = .{ .shared = &shared, .id = 2 };
    failed.hold(io);
    try failed.send(io, .text, "lost", .queue);
    failed.deinit();
    try std.testing.expectEqual(0, shared.queued.load(.monotonic));
}

test "a failed allocation ends the connection and frees the queue" {
    const io = std.testing.io;
    for (0..2) |index| {
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = index });
        var t: TestOutbox = undefined;
        t.init(0);
        defer t.deinit();
        t.shared.alloc = failing.allocator();
        try std.testing.expectError(error.ConnectionDead, t.outbox.send(io, .text, "x", .queue));
        try std.testing.expect(t.client.stopped);
    }
}

test "Outbox: attach after abort shuts down the sink instead of hanging" {
    const io = std.testing.io;
    var shared: Shared = .{ .alloc = std.testing.allocator };
    var outbox: Outbox = .{ .shared = &shared, .id = 1 };
    defer outbox.deinit();
    outbox.abort(io, error.ConnectionResetByPeer);
    var client: TestClient = .{ .io = io, .room = 0 };
    defer client.got.deinit(std.testing.allocator);
    outbox.attach(io, client.sink());
    try std.testing.expect(client.stopped);
    try std.testing.expect(!outbox.flushing);
}

test "fuzz Outbox: a client gets every frame whole and in order" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) !void {
            const io = std.testing.io;
            var t: TestOutbox = undefined;
            t.init(0);
            defer t.deinit();
            var payloads: [24][]const u8 = undefined;
            var bytes: [300]u8 = undefined;
            for (&bytes, 0..) |*byte, i| byte.* = 'a' + @as(u8, @intCast(i % 26));
            for (&payloads, 0..) |*payload, i| {
                t.client.give(smith.valueRangeAtMostWithHash(u16, 0, 400, 0));
                const start = i % 26;
                payload.* = bytes[start..][0..smith.valueRangeAtMostWithHash(u16, 0, 250, 1)];
                if (smith.valueWithHash(bool, 2)) {
                    var waiting = try t.sendLater(payload.*);
                    t.client.give(300);
                    // Whatever is queued has at most this left to send.
                    t.client.give(300 * payloads.len);
                    try waiting.await(io);
                } else try t.outbox.send(io, .text, payload.*, .queue);
            }
            t.client.give(300 * payloads.len);
            try t.client.expectFrames(&payloads);
            t.outbox.close(io, .fromSeconds(5));
        }
    }.run, .{});
}

test "fuzz Frame: what is sent decodes to the payload in both framings" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) !void {
            const len = smith.valueRangeAtMostWithHash(u32, 0, 70_000, 0);
            const payload = try std.testing.allocator.alloc(u8, len);
            defer std.testing.allocator.free(payload);
            @memset(payload, 'p');
            const terminated = smith.valueWithHash(bool, 2);
            var frame: Frame = if (terminated) .terminated(payload) else .init(.binary, payload);
            var out: std.ArrayList(u8) = .empty;
            defer out.deinit(std.testing.allocator);
            while (!frame.done()) {
                const parts = frame.rest();
                const step = smith.valueRangeAtMostWithHash(u32, 1, 70_000, 1);
                const head = parts[0][0..@min(step, parts[0].len)];
                const body = parts[1][0..@min(step - head.len, parts[1].len)];
                try out.appendSlice(std.testing.allocator, head);
                try out.appendSlice(std.testing.allocator, body);
                frame.sent += head.len + body.len;
            }
            if (terminated) {
                try std.testing.expectEqualStrings(payload, out.items[0..len]);
                return std.testing.expectEqualStrings("\x03", out.items[len..]);
            }
            var in: Io.Reader = .fixed(out.items);
            const got = try TestClient.takeFrame(&in);
            try std.testing.expectEqual(0x82, got.first);
            try std.testing.expectEqualStrings(payload, got.payload);
            try std.testing.expectEqual(0, in.bufferedLen());
        }
    }.run, .{});
}
