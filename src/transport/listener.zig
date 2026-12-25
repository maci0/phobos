//! TCP listener over `std.Io.net`, running on the `std.Io.Threaded` backend.
//! Owns the accept loop and starts a task per connection. Socket I/O uses
//! `std.Io`; TCP options and SO_REUSEADDR use typed libc because `std.Io.net`
//! has no socket-option setter for them, and its `reuse_address` would also set
//! SO_REUSEPORT, letting a second daemon bind the same port.

const std = @import("std");
const Io = std.Io;
const net = std.Io.net;

pub fn initThreaded(alloc: std.mem.Allocator, environ: std.process.Environ) std.Io.Threaded {
    return .init(alloc, .{ .stack_size = Listener.handler_stack_size, .environ = environ });
}

/// A connection handler carrying an opaque context pointer. Used to wire the
/// HTTP transport (`serveConn`), which needs the shared server state, into the
/// accept loop without globals.
pub const CtxHandler = *const fn (ctx: *anyopaque, io: Io, stream: net.Stream) void;

/// Wait after an accept failure caused by descriptor or memory exhaustion, so
/// the loop does not spin while connections close and free resources.
const accept_retry_delay: Io.Duration = .fromSeconds(1);

pub const ListenError = error{ SocketFailed, SocketOptionFailed, AddressInUse, AccessDenied, AddressUnavailable, Unexpected };

/// A TCP listening socket with SO_REUSEADDR but not SO_REUSEPORT, like
/// Moonraker's. std's `reuse_address` sets both, which lets a second daemon
/// bind the same port and share the database, and std has no option for
/// SO_REUSEADDR alone.
fn listenExclusive(address: net.IpAddress) ListenError!net.Socket {
    const family: c_uint = switch (address) {
        .ip4 => std.c.AF.INET,
        .ip6 => std.c.AF.INET6,
    };
    const rc = std.c.socket(family, std.c.SOCK.STREAM | std.c.SOCK.CLOEXEC, 0);
    if (rc < 0) return error.SocketFailed;
    const fd: std.c.fd_t = rc;
    errdefer _ = std.c.close(fd);
    const enabled: c_int = 1;
    if (std.c.setsockopt(fd, std.c.SOL.SOCKET, std.c.SO.REUSEADDR, &enabled, @sizeOf(c_int)) != 0)
        return error.SocketOptionFailed;
    var storage: std.c.sockaddr.storage = undefined;
    var len: std.c.socklen_t = switch (address) {
        .ip4 => |a| len: {
            const sa: *std.c.sockaddr.in = @ptrCast(&storage);
            sa.* = .{ .port = std.mem.nativeToBig(u16, a.port), .addr = @bitCast(a.bytes) };
            break :len @sizeOf(std.c.sockaddr.in);
        },
        .ip6 => |a| len: {
            const sa: *std.c.sockaddr.in6 = @ptrCast(&storage);
            sa.* = .{ .port = std.mem.nativeToBig(u16, a.port), .flowinfo = a.flow, .addr = a.bytes, .scope_id = a.interface.index };
            break :len @sizeOf(std.c.sockaddr.in6);
        },
    };
    if (std.c.bind(fd, @ptrCast(&storage), len) != 0) return switch (std.c.errno(@as(c_int, -1))) {
        .ADDRINUSE => error.AddressInUse,
        .ACCES => error.AccessDenied,
        .ADDRNOTAVAIL => error.AddressUnavailable,
        else => error.Unexpected,
    };
    if (std.c.listen(fd, net.default_kernel_backlog) != 0) return switch (std.c.errno(@as(c_int, -1))) {
        .ADDRINUSE => error.AddressInUse,
        else => error.Unexpected,
    };
    // Port 0 binds an ephemeral port; read back the one the kernel chose.
    if (std.c.getsockname(fd, @ptrCast(&storage), &len) != 0) return error.Unexpected;
    var bound = address;
    bound.setPort(std.mem.bigToNative(u16, @as(*const std.c.sockaddr.in, @ptrCast(&storage)).port));
    return .{ .handle = fd, .address = bound };
}

/// How long sent data may stay unacknowledged, or wait on a closed receive
/// window, before the kernel drops the connection. HTTP response writes have no
/// deadline of their own, so this frees the handler of a peer that stops
/// reading or vanishes. A slow reader that makes progress is unaffected.
const stalled_peer_timeout_ms: c_uint = 60_000;

fn setTcpOptions(socket: net.Socket, stalled_ms: c_uint) error{SocketOptionFailed}!void {
    const options = [_]struct { u32, c_uint }{
        .{ std.c.TCP.NODELAY, 1 },
        .{ std.c.TCP.USER_TIMEOUT, stalled_ms },
    };
    for (options) |option| {
        if (std.c.setsockopt(socket.handle, std.c.IPPROTO.TCP, option[0], &option[1], @sizeOf(c_uint)) != 0)
            return error.SocketOptionFailed;
    }
}

/// The connections on reserved handlers, oldest first. A new one replaces the
/// oldest, so peers that send no request cannot keep the handlers. An emergency
/// stop that was read is carried out even when its connection is dropped.
const Reserve = struct {
    mutex: Io.Mutex = .init,
    streams: [Listener.reserved_conns]net.Stream = undefined,
    len: usize = 0,

    fn add(self: *Reserve, io: Io, stream: net.Stream) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.streams[self.len] = stream;
        self.len += 1;
    }

    /// Call before the stream is closed, while its descriptor is unique.
    fn remove(self: *Reserve, io: Io, stream: net.Stream) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        for (self.streams[0..self.len], 0..) |open, i| if (open.socket.handle == stream.socket.handle) {
            @memmove(self.streams[i .. self.len - 1], self.streams[i + 1 .. self.len]);
            self.len -= 1;
            return;
        };
    }

    fn dropOldest(self: *Reserve, io: Io) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.len != 0) self.streams[0].shutdown(io, .both) catch |err| if (err == error.Canceled) io.recancel();
    }

    fn full(self: *Reserve, io: Io) bool {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        return self.len == self.streams.len;
    }
};

pub const Listener = struct {
    server: net.Server,
    /// Serves connections accepted while `max_concurrent_conns` are open, so an
    /// emergency stop does not wait for one of them to close. It must end soon.
    reserve_handler: ?CtxHandler = null,
    /// Called when the accept loop ends, before the live connections are
    /// canceled. A handler sees a cancellation once, so one that spent it on a
    /// request needs another sign not to wait for the next request.
    on_stop: ?*const fn (ctx: *anyopaque) void = null,
    /// Called when connections are still open `join_limit` after a shutdown.
    /// Not canceled when they close meanwhile.
    on_overdue: ?*const fn () void = null,
    join_limit: Io.Duration = .fromSeconds(2),

    /// Bind a TCP listener to `host:port`. `port == 0` requests an
    /// ephemeral port (read back later via `port()`). A port another process
    /// listens on fails with `error.AddressInUse`.
    pub fn bind(io: Io, host: []const u8, bind_port: u16) !Listener {
        const addr = try net.IpAddress.parse(host, bind_port);
        var server: net.Server = .{ .socket = try listenExclusive(addr), .options = {} };
        errdefer server.deinit(io);
        // Linux inherits these on accept, including after WebSocket upgrade.
        try setTcpOptions(server.socket, stalled_peer_timeout_ms);
        return .{ .server = server };
    }

    /// The actual bound port, resolving the ephemeral port when 0 was passed.
    pub fn port(self: *const Listener) u16 {
        return self.server.socket.address.getPort();
    }

    /// Upper bound on connection handlers running at once. `std.Io.Threaded`
    /// grows its worker pool to the peak number of concurrent `concurrent` tasks
    /// and never shrinks it, so with an unbounded accept loop a burst of slow
    /// (e.g. Klippy-blocked) connections would raise the thread and fd count
    /// without limit. With this bound, excess connections wait in the listen
    /// backlog instead of starting a worker.
    pub const max_concurrent_conns = 128;

    /// Handlers that `reserve_handler` may run above `max_concurrent_conns`.
    pub const reserved_conns = 8;

    /// Per-handler stack size used by the daemon's owned Threaded backend. The
    /// deepest handler path (streaming upload: 64 KB read + 32 KB write buffers
    /// nested under the connection's 24 KB) needs about 120 KB at its peak, so
    /// 1 MB is about 8 times that. Runtime initialization and the stack-stress
    /// tests both use this constant, so the tests check the size in production.
    pub const handler_stack_size: usize = 1 << 20;

    fn connTaskCtxBounded(ctx: *anyopaque, io: Io, stream: net.Stream, handler: CtxHandler, sem: *Io.Semaphore, open: *std.atomic.Value(u32), reserve: ?*Reserve) void {
        defer sem.post(io);
        defer if (reserve == null) {
            _ = open.fetchSub(1, .monotonic);
        };
        defer stream.close(io);
        defer if (reserve) |r| r.remove(io, stream);
        handler(ctx, io, stream);
    }

    /// Accept loop: run `handler` with `ctx` for each connection on its own
    /// task, at most `max_concurrent_conns` at once, plus `reserved_conns` with
    /// a `reserve_handler`. A failed accept of one connection does not stop the
    /// loop; descriptor or memory exhaustion waits `accept_retry_delay` first.
    /// Returns when the listener shuts down or the loop is canceled, after
    /// canceling and joining live connections.
    pub fn serveWith(self: *Listener, io: Io, ctx: *anyopaque, handler: CtxHandler) !void {
        var group: Io.Group = .init;
        var shut_down = false;
        defer {
            if (self.on_stop) |onStop| onStop(ctx);
            var limit: ?Io.Future(void) = null;
            if (shut_down and self.on_overdue != null) limit = io.concurrent(limitJoin, .{ self, io }) catch |err| none: {
                std.log.warn("shutdown waits for open connections without a time limit ({s})", .{@errorName(err)});
                break :none null;
            };
            group.cancel(io);
            if (limit) |*timer| timer.cancel(io);
        }
        var sem: Io.Semaphore = .{ .permits = max_concurrent_conns + if (self.reserve_handler != null) @as(usize, reserved_conns) else 0 };
        // Connections on `handler`.
        var open: std.atomic.Value(u32) = .init(0);
        var reserve: Reserve = .{};
        while (true) {
            const stream = self.server.accept(io) catch |err| switch (err) {
                error.SocketNotListening, error.Canceled => {
                    shut_down = true;
                    return;
                },
                error.ConnectionAborted, error.ProtocolFailure, error.BlockedByFirewall => continue,
                error.ProcessFdQuotaExceeded, error.SystemFdQuotaExceeded, error.SystemResources => {
                    std.log.warn("cannot accept a connection ({s}); trying again in {d}s", .{ @errorName(err), accept_retry_delay.toSeconds() });
                    try io.sleep(accept_retry_delay, .awake);
                    continue;
                },
                error.NetworkDown, error.WouldBlock, error.Unexpected => {
                    std.log.warn("listener stopped accepting connections ({s})", .{@errorName(err)});
                    return err;
                },
            };
            if (open.load(.monotonic) == max_concurrent_conns and reserve.full(io)) reserve.dropOldest(io);
            // Acquire a slot before spawning; blocks once all handlers are in
            // flight, so the worker pool can't grow past the cap.
            sem.wait(io) catch |err| {
                stream.close(io);
                std.log.warn("listener stopped while waiting for a free connection slot ({s})", .{@errorName(err)});
                return err;
            };
            const reserved = open.load(.monotonic) == max_concurrent_conns;
            if (reserved) reserve.add(io, stream) else _ = open.fetchAdd(1, .monotonic);
            const serve = if (reserved) self.reserve_handler.? else handler;
            group.concurrent(io, connTaskCtxBounded, .{ ctx, io, stream, serve, &sem, &open, if (reserved) &reserve else null }) catch |err| {
                if (reserved) reserve.remove(io, stream) else _ = open.fetchSub(1, .monotonic);
                // The spawn failed after acquiring sem: release the slot and close
                // the accepted stream, or both leak and the listener gets stuck.
                sem.post(io);
                stream.close(io);
                std.log.warn("connection closed, its handler could not start: {s}", .{@errorName(err)});
                continue;
            };
        }
    }

    fn limitJoin(self: *Listener, io: Io) void {
        io.sleep(self.join_limit, .awake) catch return;
        // `serveWith` cancels this task when the last connection closes.
        _ = io.swapCancelProtection(.blocked);
        self.on_overdue.?();
    }

    pub fn deinit(self: *Listener, io: Io) void {
        self.server.deinit(io);
    }
};

// --- tests ---------------------------------------------------------------

test "accepted TCP sockets inherit the listener options on both IP families" {
    const io = std.testing.io;
    for ([_][]const u8{ "127.0.0.1", "::1" }) |host| {
        var listener = try Listener.bind(io, host, 0);
        defer listener.deinit(io);
        const client = try listener.server.socket.address.connect(io, .{ .mode = .stream });
        defer client.close(io);
        const accepted = try listener.server.accept(io);
        defer accepted.close(io);
        var enabled: c_int = 0;
        var len: std.c.socklen_t = @sizeOf(c_int);
        try std.testing.expectEqual(@as(c_int, 0), std.c.getsockopt(accepted.socket.handle, std.c.IPPROTO.TCP, std.c.TCP.NODELAY, &enabled, &len));
        try std.testing.expectEqual(@as(c_int, 1), enabled);
        var stalled: c_uint = 0;
        len = @sizeOf(c_uint);
        try std.testing.expectEqual(@as(c_int, 0), std.c.getsockopt(accepted.socket.handle, std.c.IPPROTO.TCP, std.c.TCP.USER_TIMEOUT, &stalled, &len));
        try std.testing.expectEqual(stalled_peer_timeout_ms, stalled);
    }
    try std.testing.expectError(error.SocketOptionFailed, setTcpOptions(.{ .handle = -1, .address = try net.IpAddress.parse("127.0.0.1", 0) }, 1));
}

test "a write to a peer that stops reading fails instead of blocking forever" {
    const io = std.testing.io;
    var listener = try Listener.bind(io, "127.0.0.1", 0);
    defer listener.deinit(io);
    try setTcpOptions(listener.server.socket, 200);
    const client = try listener.server.socket.address.connect(io, .{ .mode = .stream });
    defer client.close(io);
    const accepted = try listener.server.accept(io);
    defer accepted.close(io);
    // Only bounds a failing test; the kernel timeout must come first.
    var deadline: @import("../util/socket_deadline.zig").SocketDeadline = .{ .base_io = io, .timeout = .{ .deadline = .fromNow(io, .{ .raw = .fromSeconds(20), .clock = .awake }) } };
    var writer = accepted.writer(deadline.io(), &.{});
    const chunk: [64 * 1024]u8 = @splat('x');
    const started = Io.Clock.Timestamp.now(io, .awake);
    while (true) writer.interface.writeAll(&chunk) catch break;
    try std.testing.expect(started.untilNow(io).raw.toMilliseconds() < 15_000);
}

test "a second listener on a bound port fails with AddressInUse" {
    const io = std.testing.io;
    for ([_][]const u8{ "127.0.0.1", "::1" }) |host| {
        var first = try Listener.bind(io, host, 0);
        defer first.deinit(io);
        try std.testing.expectError(error.AddressInUse, Listener.bind(io, host, first.port()));
    }
}

test "fuzz TCP listeners preserve NODELAY across repeated accepts" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) !void {
            const io = std.testing.io;
            const host = if (smith.value(bool)) "127.0.0.1" else "::1";
            var listener = try Listener.bind(io, host, 0);
            defer listener.deinit(io);
            const count = smith.valueRangeAtMostWithHash(u8, 1, 4, 1);
            for (0..count) |_| {
                const client = try listener.server.socket.address.connect(io, .{ .mode = .stream });
                defer client.close(io);
                const accepted = try listener.server.accept(io);
                defer accepted.close(io);
                var enabled: c_int = 0;
                var len: std.c.socklen_t = @sizeOf(c_int);
                try std.testing.expectEqual(@as(c_int, 0), std.c.getsockopt(accepted.socket.handle, std.c.IPPROTO.TCP, std.c.TCP.NODELAY, &enabled, &len));
                try std.testing.expectEqual(@as(c_int, 1), enabled);
            }
        }
    }.run, .{});
}

fn sendLine(io: Io, address: net.IpAddress, payload: []const u8, out: *[256]u8) ![]const u8 {
    const cs = try address.connect(io, .{ .mode = .stream });
    defer cs.close(io);

    var wbuf: [256]u8 = undefined;
    var w = cs.writer(io, &wbuf);
    try w.interface.writeAll(payload);
    try w.interface.writeByte('\n');
    try w.interface.flush();

    var r = cs.reader(io, out);
    return r.interface.takeDelimiterExclusive('\n');
}

// Context-carrying echo handler: prefixes the echo with a per-context tag so the
// test can prove the opaque context reached the handler.
const TagCtx = struct { tag: u8 };

fn taggedEcho(ctx: *anyopaque, io: Io, stream: net.Stream) void {
    const c: *TagCtx = @ptrCast(@alignCast(ctx));
    var rbuf: [256]u8 = undefined;
    var r = stream.reader(io, &rbuf);
    const line = r.interface.takeDelimiterExclusive('\n') catch return;
    var wbuf: [256]u8 = undefined;
    var w = stream.writer(io, &wbuf);
    w.interface.print("{c}:{s}\n", .{ c.tag, line }) catch return;
    w.interface.flush() catch return;
}

fn serveIgnoring(l: *Listener, io: Io, c: *anyopaque, h: CtxHandler) void {
    l.serveWith(io, c, h) catch {};
}

test "serveWith threads context to per-connection handlers on both IP families" {
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    for ([_][]const u8{ "127.0.0.1", "::1" }) |host| {
        var lst = try Listener.bind(io, host, 0);
        try std.testing.expect(lst.port() != 0);
        var ctx = TagCtx{ .tag = 'X' };
        var srv_fut = try io.concurrent(serveIgnoring, .{ &lst, io, @as(*anyopaque, @ptrCast(&ctx)), @as(CtxHandler, taggedEcho) });
        const address = try net.IpAddress.parse(host, lst.port());
        var out_a: [256]u8 = undefined;
        var out_b: [256]u8 = undefined;
        // Two sequential connections: the loop keeps accepting.
        const a = sendLine(io, address, "hi", &out_a);
        const b = sendLine(io, address, "again", &out_b);
        srv_fut.cancel(io);
        lst.deinit(io);
        try std.testing.expectEqualStrings("X:hi", try a);
        try std.testing.expectEqualStrings("X:again", try b);
    }
}

/// Handler that blocks until the peer closes, like an idle WebSocket session.
fn holdOpen(_: *anyopaque, io: Io, stream: net.Stream) void {
    var rbuf: [16]u8 = undefined;
    var r = stream.reader(io, &rbuf);
    _ = r.interface.discardRemaining() catch {};
}

test "canceling serveWith cancels live connections instead of waiting for them" {
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var lst = try Listener.bind(io, "127.0.0.1", 0);
    defer lst.deinit(io);
    var ctx = TagCtx{ .tag = 'X' };
    var srv_fut = try io.concurrent(serveIgnoring, .{ &lst, io, @as(*anyopaque, @ptrCast(&ctx)), @as(CtxHandler, holdOpen) });
    const client = try (try net.IpAddress.parse("127.0.0.1", lst.port())).connect(io, .{ .mode = .stream });
    defer client.close(io);
    // Let the server accept the connection and start the handler.
    try io.sleep(.fromMilliseconds(50), .awake);
    const start = Io.Clock.Timestamp.now(io, .awake);
    srv_fut.cancel(io);
    try std.testing.expect(start.untilNow(io).raw.toMilliseconds() < 1000);
}

test "a connection that outlives its cancellation is overdue after the limit" {
    const Ctx = struct {
        var overdue: Io.Event = .unset;
        var started: Io.Event = .unset;
        var released = false;
        var finished = false;
        var test_io: Io = undefined;
        fn handler(_: *anyopaque, io: Io, _: net.Stream) void {
            started.set(io);
            io.sleep(.fromSeconds(60), .awake) catch {};
            released = if (overdue.waitTimeout(io, .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } })) |_| true else |_| false;
        }
        fn onOverdue() void {
            overdue.set(test_io);
            // The last connection closes during this.
            finished = if (test_io.sleep(.fromMilliseconds(100), .awake)) |_| true else |_| false;
        }
    };
    var threaded = Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var lst = try Listener.bind(io, "127.0.0.1", 0);
    defer lst.deinit(io);
    Ctx.test_io = io;
    lst.on_overdue = Ctx.onOverdue;
    lst.join_limit = .fromMilliseconds(10);
    var ctx = TagCtx{ .tag = 'X' };
    var serving = try io.concurrent(serveIgnoring, .{ &lst, io, @as(*anyopaque, @ptrCast(&ctx)), @as(CtxHandler, Ctx.handler) });
    defer serving.cancel(io);
    const client = try (try net.IpAddress.parse("127.0.0.1", lst.port())).connect(io, .{ .mode = .stream });
    defer client.close(io);
    try Ctx.started.waitTimeout(io, .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } });
    serving.cancel(io);
    try std.testing.expect(Ctx.released);
    try std.testing.expect(Ctx.finished);
}

test "canceling a saturated listener releases the accepted connection" {
    const Ctx = struct {
        io: Io,
        listener: *Listener,
        accepted: std.atomic.Value(usize) = .init(0),
        canceled: Io.Event = .unset,
        future: ?Io.Future(void) = null,
        fn handler(raw: *anyopaque, io: Io, stream: net.Stream) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            _ = self.accepted.fetchAdd(1, .release);
            holdOpen(raw, io, stream);
        }
        fn serve(self: *@This()) void {
            self.listener.serveWith(self.io, self, handler) catch {};
        }
        fn cancel(self: *@This()) void {
            self.future.?.cancel(self.io);
            self.canceled.set(self.io);
        }
    };
    var threaded = Io.Threaded.init(std.heap.smp_allocator, .{ .stack_size = Listener.handler_stack_size });
    defer threaded.deinit();
    const io = threaded.io();
    var listener = try Listener.bind(io, "127.0.0.1", 0);
    defer listener.deinit(io);
    var ctx: Ctx = .{ .io = io, .listener = &listener };
    ctx.future = try io.concurrent(Ctx.serve, .{&ctx});
    defer if (!ctx.canceled.isSet()) ctx.future.?.cancel(io);
    var clients: [Listener.max_concurrent_conns + 1]net.Stream = undefined;
    var count: usize = 0;
    defer for (clients[0..count]) |client| client.close(io);
    const address = try net.IpAddress.parse("127.0.0.1", listener.port());
    for (&clients) |*client| {
        client.* = try address.connect(io, .{ .mode = .stream });
        count += 1;
    }
    const deadline = Io.Clock.awake.now(io).addDuration(.fromSeconds(5));
    while (ctx.accepted.load(.acquire) != Listener.max_concurrent_conns) {
        if (deadline.nanoseconds <= Io.Clock.awake.now(io).nanoseconds) return error.Timeout;
        try io.sleep(.fromMilliseconds(1), .awake);
    }
    // Let accept consume the extra connection before canceling the slot wait.
    try io.sleep(.fromMilliseconds(30), .awake);
    var canceler = try io.concurrent(Ctx.cancel, .{&ctx});
    const timely = if (ctx.canceled.waitTimeout(io, .{ .duration = .{ .raw = .fromSeconds(2), .clock = .awake } })) |_| true else |_| false;
    // A regression must fail rather than leave uncancelable workers stuck.
    for (clients[0..count]) |client| client.shutdown(io, .both) catch {};
    canceler.await(io);
    try std.testing.expect(timely);
}

test "fuzz_listener: random payload round-trips through serveWith" {
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var lst = try Listener.bind(io, "127.0.0.1", 0);
    var ctx = TagCtx{ .tag = 'F' };
    var srv_fut = try io.concurrent(serveIgnoring, .{ &lst, io, @as(*anyopaque, @ptrCast(&ctx)), @as(CtxHandler, taggedEcho) });
    defer {
        srv_fut.cancel(io);
        lst.deinit(io);
    }
    const Ctx = struct { io: Io, address: net.IpAddress };
    try std.testing.fuzz(Ctx{ .io = io, .address = try net.IpAddress.parse("127.0.0.1", lst.port()) }, struct {
        fn run(c: Ctx, smith: *std.testing.Smith) anyerror!void {
            var payload: [200]u8 = undefined;
            const n = smith.valueRangeAtMostWithHash(u8, 0, payload.len, 0);
            smith.bytesWithHash(payload[0..n], 1);
            // A single line: no '\n' in the payload.
            std.mem.replaceScalar(u8, payload[0..n], '\n', ' ');
            var out: [256]u8 = undefined;
            const echoed = try sendLine(c.io, c.address, payload[0..n], &out);
            try std.testing.expectEqualStrings("F:", echoed[0..2]);
            try std.testing.expectEqualStrings(payload[0..n], echoed[2..]);
        }
    }.run, .{});
}

fn expectChildEnvironment(marker: []const u8) !void {
    const alloc = std.heap.smp_allocator;
    var entry_buffer: [128]u8 = undefined;
    const entry = try std.mem.printSentinel(&entry_buffer, "PHOBOS_IO_TEST={s}", .{marker}, 0);
    const block = [_:null]?[*:0]const u8{ entry.ptr, "PATH=/usr/bin:/bin" };
    var threaded = initThreaded(alloc, .{ .block = .{ .slice = &block } });
    defer threaded.deinit();
    const aio = threaded.io();
    const output = try @import("../util/process.zig").run(alloc, aio, .{
        .argv = &.{ "printenv", "PHOBOS_IO_TEST" },
        .stdout_limit = .limited(1024),
        .stderr_limit = .limited(1024),
        .timeout = .{ .deadline = .fromNow(aio, .{ .raw = .fromSeconds(3), .clock = .awake }) },
    });
    defer alloc.free(output.stdout);
    defer alloc.free(output.stderr);
    var expected_buffer: [128]u8 = undefined;
    const expected = try std.mem.print(&expected_buffer, "{s}\n", .{marker});
    try std.testing.expectEqualStrings(expected, output.stdout);
    try std.testing.expect(output.term == .exited and output.term.exited == 0);
}

test "runtime I/O preserves the environment passed to child processes" {
    try expectChildEnvironment("retained");
}

test "fuzz runtime I/O child environment retains variable values" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) !void {
            var marker_buffer: [32]u8 = undefined;
            const marker = try std.mem.print(&marker_buffer, "{d}", .{smith.value(u32)});
            try expectChildEnvironment(marker);
        }
    }.run, .{});
}

test "fuzz reserved connections keep their order and never exceed the reserve" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) !void {
            const io = std.testing.io;
            var reserve: Reserve = .{};
            for (0..64) |i| {
                const stream: net.Stream = .{ .socket = .{ .handle = @intCast(i), .address = .{ .ip4 = .loopback(0) } } };
                if (reserve.full(io) or smith.valueRangeAtMostWithHash(u8, 0, 2, 0) == 0) {
                    if (reserve.len != 0) reserve.remove(io, reserve.streams[smith.valueRangeAtMostWithHash(u8, 0, @intCast(reserve.len - 1), 1)]);
                } else reserve.add(io, stream);
                for (reserve.streams[0..reserve.len], 0..) |open, n| {
                    if (n != 0) try std.testing.expect(reserve.streams[n - 1].socket.handle < open.socket.handle);
                }
            }
        }
    }.run, .{});
}
