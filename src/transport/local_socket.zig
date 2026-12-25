//! Moonraker's local socket, `comms/moonraker.sock` under the data path.
//!
//! Clients exchange the JSON-RPC messages of the WebSocket, each ended by the
//! byte 0x03. The permissions of the socket file decide who may connect, so a
//! client needs no credentials; Moonraker does the same.

const std = @import("std");
const Io = std.Io;
const net = std.Io.net;

const authz = @import("../components/authorization.zig");
const connections = @import("../server/connections.zig");
const DeadlineWriter = @import("../util/deadline_writer.zig").DeadlineWriter;
const http = @import("http.zig");
const Listener = @import("listener.zig").Listener;
const ws = @import("ws.zig");

pub const sub_path = "comms/moonraker.sock";

/// Create the socket, in place of the file that an earlier process left. The
/// caller closes the listener; the file stays. Fails with `NameTooLong` when
/// the path does not fit a socket address.
pub fn listen(io: Io, data_path: []const u8) !Listener {
    var buf: [net.UnixAddress.max_len]u8 = undefined;
    const path = std.mem.print(&buf, "{s}/" ++ sub_path, .{data_path}) catch return error.NameTooLong;
    const cwd = Io.Dir.cwd();
    try cwd.createDirPath(io, Io.Dir.path.dirname(path).?);
    if (cwd.statFile(io, path, .{ .follow_symlinks = false })) |stat| {
        if (stat.kind != .unix_domain_socket) return error.PathAlreadyExists;
        try cwd.deleteFile(io, path);
    } else |err| if (err != error.FileNotFound) return err;
    const address = try net.UnixAddress.init(path);
    return .{ .server = try address.listen(io, .{}) };
}

/// `Listener.serveWith` handler; `ctx` is the `http.Server`.
pub fn connHandler(ctx: *anyopaque, _: Io, stream: net.Stream) void {
    const srv: *http.Server = @ptrCast(@alignCast(ctx));
    const conns = srv.conns orelse return;
    const conn = register(srv, conns) catch |err|
        return std.log.warn("local socket connection refused: {s}", .{@errorName(err)});
    defer conns.remove(srv.io, conn);
    var input: [4096]u8 = undefined;
    var reader = stream.reader(srv.io, &input);
    var writer: DeadlineWriter = .init(srv.io, stream, &.{});
    var session: ws.WsServer = .{
        .io = srv.io,
        .dispatcher = srv.dispatcher,
        .conns = conns,
        .klippy = srv.klippy_ctx,
        .auth = srv.auth,
        .writer = &writer,
        .reader = &reader,
        .extensions = srv.extensions_ctx,
    };
    ws.serveTerminated(&session, &reader.interface, conn);
}

/// Local clients share the limit of the WebSockets.
fn register(srv: *http.Server, conns: *connections.Connections) !*connections.Connection {
    srv.core.lock(srv.io);
    defer srv.core.unlock(srv.io);
    if (conns.sockets(srv.io) >= srv.max_websocket_connections) return error.TooManyConnections;
    const conn = try conns.addLocked(srv.io, false);
    errdefer conns.remove(srv.io, conn);
    try conns.setUser(srv.io, conn, authz.trusted_user);
    return conn;
}

// --- tests ---------------------------------------------------------------

const testing = std.testing;
const SocketDeadline = @import("../util/socket_deadline.zig").SocketDeadline;
const TestServer = @import("../testutil/server.zig").TestServer;
const tmpPath = @import("../testutil/tmp_path.zig").path;

/// A `TestServer` with its local socket.
const Fixture = struct {
    ts: *TestServer,
    path_buf: [net.UnixAddress.max_len]u8 = undefined,
    path: []const u8 = "",
    listener: Listener = undefined,
    serving: Io.Future(void) = undefined,

    fn init(self: *Fixture) !void {
        self.* = .{ .ts = try TestServer.init(testing.allocator) };
        errdefer self.ts.stop();
        self.path = try tmpPath(&self.path_buf, &self.ts.tmp, sub_path);
        self.listener = try listen(self.ts.io, self.path[0 .. self.path.len - sub_path.len - 1]);
        errdefer self.listener.deinit(self.ts.io);
        self.serving = try self.ts.io.concurrent(serve, .{self});
    }

    fn serve(self: *Fixture) void {
        self.listener.serveWith(self.ts.io, self.ts.srv, connHandler) catch {};
    }

    fn deinit(self: *Fixture) void {
        self.serving.cancel(self.ts.io);
        self.listener.deinit(self.ts.io);
        self.ts.stop();
    }
};

const Client = struct {
    stream: net.Stream,
    deadline: SocketDeadline,
    reader: net.Stream.Reader,
    buffer: [16 * 1024]u8,

    fn connect(self: *Client, f: *const Fixture) !void {
        const io = f.ts.io;
        self.stream = try (try net.UnixAddress.init(f.path)).connect(io);
        self.deadline = .{ .base_io = io, .timeout = .{ .deadline = .fromNow(io, .{ .raw = .fromSeconds(20), .clock = .awake }) } };
        self.reader = self.stream.reader(self.deadline.io(), &self.buffer);
    }

    fn send(self: *Client, bytes: []const u8) !void {
        var writer = self.stream.writer(self.deadline.io(), &.{});
        try writer.interface.writeAll(bytes);
    }

    /// The next message, without its end byte. Valid until the next call.
    fn receive(self: *Client) ![]const u8 {
        const message = try self.reader.interface.takeDelimiterInclusive(0x03);
        return message[0 .. message.len - 1];
    }

    fn expect(self: *Client, expected: []const u8) !void {
        try testing.expectEqualStrings(expected, try self.receive());
    }
};

test "a local client is served like a WebSocket client" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const io = f.ts.io;
    var client: Client = undefined;
    try client.connect(&f);
    var open = true;
    defer if (open) client.stream.close(io);

    // Two messages in one write, the second completed by a later one.
    try client.send("{\"jsonrpc\":\"2.0\",\"method\":\"access.info\",\"id\":1}\x03{\"jsonrpc\":\"2.0\",\"method\":");
    try testing.expectStringStartsWith(try client.receive(), "{\"jsonrpc\":\"2.0\",\"result\":{");
    try client.send("\"server.websocket.id\",\"id\":2}\x03");
    var expected: [64]u8 = undefined;
    const id = f.ts.conns.list.items[0].id;
    try client.expect(try std.mem.print(&expected, "{{\"jsonrpc\":\"2.0\",\"result\":{{\"websocket_id\":{d}}},\"id\":2}}", .{id}));
    try client.send("{\x03");
    try client.expect("{\"jsonrpc\":\"2.0\",\"error\":{\"code\":-32700,\"message\":\"Parse error\"},\"id\":null}");

    try client.send("{\"jsonrpc\":\"2.0\",\"method\":\"server.connection.identify\",\"params\":{\"client_name\":\"worker\",\"version\":\"1\",\"type\":\"agent\",\"url\":\"local\"},\"id\":3}\x03");
    try testing.expect(std.mem.find(u8, try client.receive(), "\"connection_id\"") != null);
    try testing.expectEqual(1, f.ts.app.extensions_ctx.agents.count());
    try f.ts.emit("notify_test", .{ .string = "a\x03b" });
    try client.expect("{\"jsonrpc\":\"2.0\",\"method\":\"notify_test\",\"params\":\"a\\u0003b\"}");

    // A client may stop sending and still get the reply.
    try client.send("{\"jsonrpc\":\"2.0\",\"method\":\"server.websocket.id\",\"id\":4}\x03");
    try client.stream.shutdown(io, .send);
    try client.expect(try std.mem.print(&expected, "{{\"jsonrpc\":\"2.0\",\"result\":{{\"websocket_id\":{d}}},\"id\":4}}", .{id}));
    try testing.expectError(error.EndOfStream, client.receive());
    client.stream.close(io);
    open = false;
    const limit: Io.Clock.Timestamp = .fromNow(io, .{ .raw = .fromSeconds(5), .clock = .awake });
    while (f.ts.conns.count(io) != 0) {
        try testing.expect(limit.compare(.gt, .now(io, .awake)));
        try io.sleep(.fromMilliseconds(1), .awake);
    }
    try testing.expectEqual(0, f.ts.app.extensions_ctx.agents.count());
}

test "local clients count towards the connection limit, and stopping ends them" {
    var f: Fixture = undefined;
    try f.init();
    var stopped = false;
    defer if (!stopped) f.deinit();
    f.ts.srv.max_websocket_connections = 1;
    var first: Client = undefined;
    try first.connect(&f);
    defer first.stream.close(testing.io);
    try first.send("{\"jsonrpc\":\"2.0\",\"method\":\"server.websocket.id\",\"id\":1}\x03");
    _ = try first.receive();
    var second: Client = undefined;
    try second.connect(&f);
    defer second.stream.close(testing.io);
    try testing.expectError(error.EndOfStream, second.receive());
    f.deinit();
    stopped = true;
}

test "listen replaces a socket file and nothing else" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [net.UnixAddress.max_len]u8 = undefined;
    const data_path = try tmpPath(&buf, &tmp, "data");
    for (0..2) |_| {
        var listener = try listen(io, data_path);
        listener.deinit(io);
    }
    try tmp.dir.deleteFile(io, "data/" ++ sub_path);
    try tmp.dir.writeFile(io, .{ .sub_path = "data/" ++ sub_path, .data = "kept" });
    try testing.expectError(error.PathAlreadyExists, listen(io, data_path));
    var text: [8]u8 = undefined;
    try testing.expectEqualStrings("kept", try tmp.dir.readFile(io, "data/" ++ sub_path, &text));
}

test "fuzz listen: a path that does not fit is refused before any change" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *testing.Smith) !void {
            const fits = net.UnixAddress.max_len - sub_path.len - 1;
            var path: [net.UnixAddress.max_len * 2]u8 = @splat('x');
            const len = smith.valueRangeAtMost(u8, fits + 1, path.len);
            try testing.expectError(error.NameTooLong, listen(testing.io, path[0..len]));
        }
    }.run, .{});
}
