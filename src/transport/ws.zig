//! WebSocket transport (handed off by `transport/http`). Registers sockets in `Connections`
//! with monotonic `u64` id; masked JSON-RPC requests start in order and overlap while waiting (`Requests`).
//! Auth mirrors `WebSocket.prepare`: failed upgrade sets `need_auth` (-32602 until `identify`/`access.login`).
//! Connection-bound methods (`identify`, `websocket.id`, `printer.objects.subscribe`, `access.login`)
//! run locally; others use `Dispatcher` under `Core`. Input buffer grows lazily up to 10 MiB and shrinks back.

const std = @import("std");
const util_alloc = @import("../util/alloc.zig");
const Io = std.Io;

const jsonrpc = @import("../jsonrpc.zig");
const webreq = @import("../json/params.zig");
const error_text = @import("../util/error_text.zig");
const jv = @import("../json/value.zig");
const connections = @import("../server/connections.zig");
const klippy_connection = @import("../components/klippy_connection.zig");
const printer = @import("../components/printer.zig");
const authz = @import("../components/authorization.zig");
const DeadlineWriter = @import("../util/deadline_writer.zig").DeadlineWriter;
const ws_message = @import("../util/ws_message.zig");
const MessageBuffer = ws_message.MessageBuffer;
const ExtensionsCtx = @import("../components/extensions.zig").ExtensionsCtx;
const python_repr = @import("../util/python_repr.zig");
const unicode_case = @import("../util/unicode_case.zig");
const turn = @import("../server/turn.zig");

const Connections = connections.Connections;
const outbox = @import("../server/outbox.zig");
const Outbox = outbox.Outbox;
const Connection = connections.Connection;

/// JSON-RPC method names handled directly in the WS layer (bound to the live
/// connection rather than a fixed registration context).
pub const identify_method = "server.connection.identify";
pub const websocket_id_method = "server.websocket.id";
const subscribe_method = "printer.objects.subscribe";
const login_method = "access.login";

/// Build `{"connection_id": <id>}` / `{"websocket_id": <id>}` style results.
fn idResult(alloc: std.mem.Allocator, key: []const u8, id: u64) !std.json.Value {
    var obj: std.json.ObjectMap = .empty;
    try obj.put(alloc, key, .{ .integer = @intCast(id) });
    return .{ .object = obj };
}

/// The dispatcher's view of a connection's sender.
fn callerOf(conn: *const Connection) jsonrpc.Caller {
    const need_auth = conn.need_auth.load(.acquire);
    return .{ .transport = .WEBSOCKET, .user = if (need_auth) null else conn.user, .remote_ip = conn.remote_ip, .need_auth = need_auth, .connection_id = conn.id };
}

/// Socket-independent WS request handler (unit/fuzz testable): routes connection-bound
/// methods against `conn` and delegates others to `Dispatcher` (takes Core per method).
/// Returns owned reply bytes in per-request `alloc` (empty if silent).
pub fn dispatchMessage(
    srv: *WsServer,
    conn: *Connection,
    request_json: []const u8,
    alloc: std.mem.Allocator,
) error{OutOfMemory}![]u8 {
    // Parse once; `parsed` lives in the request arena for the whole call.
    var parsed = std.json.parseFromSlice(std.json.Value, alloc, request_json, .{}) catch {
        return jv.errorResponse(alloc, .null, -32700, "Parse error");
    };
    defer parsed.deinit();
    return dispatchParsedRoot(srv, conn, parsed.value, alloc, .{});
}

/// Reply to the batch item `index`, an emergency stop that ran ahead of it.
const StopReply = struct { index: usize, reply: []const u8 };

const DispatchOptions = struct {
    stop: ?StopReply = null,
    /// Answer every request with an error instead of running it.
    refuse: bool = false,
    /// Set to the connection's `sub_gen` when a subscribe request actually ran.
    sub_gen: ?*?u64 = null,
    /// Caller already checked `jv.exceedsDepth(root, jv.max_value_depth)`.
    depth_checked: bool = false,
    /// Set when `depth_checked` is true and the root exceeded `jv.max_value_depth`.
    too_deep: bool = false,
    /// Pre-snapshotted caller (used when recursing into batch items).
    caller: ?jsonrpc.Caller = null,
};

fn dispatchParsedRoot(srv: *WsServer, conn: *Connection, root: std.json.Value, alloc: std.mem.Allocator, options: DispatchOptions) error{OutOfMemory}![]u8 {
    const own_caller = options.caller == null;
    const caller = options.caller orelse blk: {
        srv.conns.mutex.lockUncancelable(srv.io);
        defer srv.conns.mutex.unlock(srv.io);
        var snapshot = callerOf(conn);
        snapshot.trusted = srv.auth == null;
        if (snapshot.user) |user| snapshot.user = try alloc.dupe(u8, user);
        break :blk snapshot;
    };
    defer if (own_caller) if (caller.user) |user| alloc.free(user);
    // The dispatcher refuses over-deep input before any id is echoed.
    const too_deep = if (options.depth_checked) options.too_deep else jv.exceedsDepth(root, jv.max_value_depth);
    if (too_deep) return jsonrpc.Dispatcher.rejectTooDeep(alloc, caller);
    if (root == .array) {
        if (root.array.items.len == 0) return srv.dispatcher.handleParsedRoot(caller, root, alloc);
        var out: Io.Writer.Allocating = try .initCapacity(alloc, 128);
        defer out.deinit();
        for (root.array.items, 0..) |item, i| {
            const response = if (options.stop != null and options.stop.?.index == i)
                try alloc.dupe(u8, options.stop.?.reply)
            else if (item == .object)
                try dispatchParsedRoot(srv, conn, item, alloc, .{ .refuse = options.refuse, .sub_gen = options.sub_gen, .depth_checked = true, .caller = caller })
            else
                try jv.errorResponse(alloc, .null, -32600, "Invalid Request");
            defer alloc.free(response);
            if (response.len == 0) continue;
            out.writer.writeByte(if (out.written().len == 0) '[' else ',') catch return error.OutOfMemory;
            out.writer.writeAll(response) catch return error.OutOfMemory;
        }
        if (out.written().len != 0) out.writer.writeByte(']') catch return error.OutOfMemory;
        return out.toOwnedSlice();
    }
    if (root != .object) return srv.dispatcher.handleParsedRootChecked(caller, root, alloc);
    const obj = root.object;
    if (options.refuse) {
        const id = obj.get("id") orelse .null;
        return if (id == .null or !obj.contains("method")) alloc.dupe(u8, &.{}) else jv.errorResponse(alloc, id, 429, "Too many pending requests");
    }
    const jrpc = obj.get("jsonrpc") orelse .null;
    const method_v = obj.get("method") orelse .null;
    if (jrpc != .string or !std.mem.eql(u8, jrpc.string, "2.0") or method_v != .string) {
        return srv.dispatcher.handleParsedRootChecked(caller, root, alloc);
    }
    const method = method_v.string;
    const bound = std.mem.eql(u8, method, websocket_id_method) or std.mem.eql(u8, method, identify_method) or
        (srv.klippy != null and std.mem.eql(u8, method, subscribe_method)) or
        (srv.auth != null and std.mem.eql(u8, method, login_method));
    if (!bound) return srv.dispatcher.handleParsedRootChecked(caller, root, alloc);

    const id = obj.get("id") orelse .null;
    const sent = obj.get("params") orelse std.json.Value{ .object = .empty };
    if (sent != .object) return jv.errorResponse(alloc, id, -32602, "Invalid params:");
    if (conn.need_auth.load(.acquire)) {
        const entry = srv.dispatcher.methods.get(method);
        if (entry == null or entry.?.auth_required) return jv.errorResponse(alloc, id, -32602, "Unauthorized");
    }
    // Carries Klippy's own error message back to `errorReply`.
    var params = try jsonrpc.requestParams(alloc, sent.object, .POST, caller, false);
    defer params.object.deinit(alloc);

    error_text.clear();
    if (std.mem.eql(u8, method, subscribe_method)) {
        var sub_arena = std.heap.ArenaAllocator.init(srv.dispatcher.alloc);
        defer sub_arena.deinit();
        const raw = handleObjectsSubscribeRaw(srv, conn, params, options.sub_gen, sub_arena.allocator()) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            const reply = try jsonrpc.handlerErrorReply(err, params, alloc);
            return jv.errorResponse(alloc, id, reply.rpc_code, reply.message);
        };
        if (id == .null) return alloc.dupe(u8, &.{});
        return jv.successResponseRaw(alloc, id, raw);
    }
    const result = (if (std.mem.eql(u8, method, websocket_id_method))
        idResult(alloc, "websocket_id", conn.id)
    else if (std.mem.eql(u8, method, identify_method))
        handleIdentify(srv, conn, params, alloc)
    else
        handleLogin(srv, conn, caller, params, alloc)) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        const reply = try jsonrpc.handlerErrorReply(err, params, alloc);
        return jv.errorResponse(alloc, id, reply.rpc_code, reply.message);
    };
    if (id == .null) return alloc.dupe(u8, &.{});
    return jv.successResponse(alloc, id, result);
}

/// Whether the message `root` has a subscribe request, alone or in a batch.
fn subscribes(root: std.json.Value) bool {
    switch (root) {
        .array => |items| for (items.items) |item| {
            if (jsonrpc.hasMethod(item, subscribe_method)) return true;
        },
        .object => return jsonrpc.hasMethod(root, subscribe_method),
        else => {},
    }
    return false;
}

/// Service a connection-scoped `printer.objects.subscribe`: register the
/// requested objects on `conn` (fan-out gating), add them to Klippy's aggregate
/// subscription + resubscribe with the template, and return the serialized status.
fn handleObjectsSubscribeRaw(srv: *WsServer, conn: *Connection, params: std.json.Value, sub_gen: ?*?u64, alloc: std.mem.Allocator) ![]const u8 {
    const objects = params.object.get("objects") orelse std.json.Value{ .object = .empty };
    const raw = try srv.klippy.?.subscribeRaw(params, conn, objects, alloc);
    if (sub_gen) |slot| slot.* = srv.conns.subscribeGen(srv.io, conn);
    return raw;
}

/// Moonraker `_handle_identify`. The client data of a connection never changes:
/// one that lost its user by a logout may only authenticate again, which
/// Moonraker refuses like any second identify.
fn handleIdentify(srv: *WsServer, conn: *Connection, params: std.json.Value, alloc: std.mem.Allocator) !std.json.Value {
    // Logout cannot run between credential validation and identity publication.
    srv.conns.core.lock(srv.io);
    defer srv.conns.core.unlock(srv.io);
    if (conn.identified) {
        if (!conn.need_auth.load(.acquire)) return error_text.fail(
            error.InvalidParams,
            "Connection already identified: {{'name': {f}, 'version': {f}, 'type': {f}, 'url': {f}}}",
            .{ quoted(conn.client.name), quoted(conn.client.version), quoted(conn.client.type), quoted(conn.client.url) },
        );
        try authenticate(srv, conn, params, alloc);
        return idResult(alloc, "connection_id", conn.id);
    }
    const name = try webreq.required([]const u8, params, "client_name");
    const version = try webreq.required([]const u8, params, "version");
    // Full Unicode lower (Moonraker `type.lower()`): an "agent" spelled
    // with folds Python accepts (e.g. dotless ı) must not split identity.
    const client_type = try unicode_case.lower(alloc, try webreq.required([]const u8, params, "type"));
    defer alloc.free(client_type);
    const url = try webreq.required([]const u8, params, "url");
    try authenticate(srv, conn, params, alloc);
    for (client_types) |known| {
        if (std.mem.eql(u8, client_type, known)) break;
    } else return error_text.fail(error.InvalidParams, "Invalid Client Type: {s}", .{client_type});
    const is_agent = std.mem.eql(u8, client_type, "agent");
    if (is_agent) if (srv.extensions) |extensions| if (extensions.agents.contains(name)) return error.AgentDuplicate;
    try srv.conns.identify(srv.io, conn, .{ .name = name, .version = version, .type = client_type, .url = url });
    // A refused agent may identify again, so its client data is not kept.
    if (is_agent) if (srv.extensions) |extensions| extensions.registerAgent(conn, alloc) catch |err| {
        srv.conns.forgetClient(srv.io, conn);
        return err;
    };
    return idResult(alloc, "connection_id", conn.id);
}

/// Moonraker `CLIENT_TYPES`.
const client_types = [_][]const u8{ "web", "mobile", "desktop", "display", "bot", "agent", "other" };

fn quoted(text: []const u8) python_repr.Quoted {
    return .{ .text = text };
}

/// Moonraker `BaseRemoteConnection.authenticate`: an `access_token` must be a
/// valid JWT, else an `api_key` (when no user is set yet) must match; a
/// connection still needing auth without either fails. Caller holds Core.
fn authenticate(srv: *WsServer, conn: *Connection, params: std.json.Value, alloc: std.mem.Allocator) !void {
    const auth = srv.auth orelse return;
    const token = params.object.get("access_token");
    const api_key = params.object.get("api_key");
    if (token) |t| {
        if (t != .string) return error.Unauthorized;
        const user = authz.validateIdentifyCredential(auth, alloc, conn.remote_ip, t.string, null) orelse return error.Unauthorized;
        try srv.conns.setUser(srv.io, conn, user);
    } else if (api_key != null and (conn.user == null or conn.need_auth.load(.acquire))) {
        if (api_key.? != .string) return error.Unauthorized;
        _ = authz.validateIdentifyCredential(auth, alloc, conn.remote_ip, null, api_key.?.string) orelse return error.Unauthorized;
        try srv.conns.setUser(srv.io, conn, authz.api_user);
    } else if (conn.need_auth.load(.acquire)) return error.Unauthorized;
}

/// `access.login`, which also authenticates the connection it arrives on
/// (Moonraker sets `conn.user_info`).
fn handleLogin(srv: *WsServer, conn: *Connection, caller: jsonrpc.Caller, params: std.json.Value, alloc: std.mem.Allocator) !std.json.Value {
    const auth = srv.auth.?;
    const request = try jsonrpc.requestParams(alloc, params.object, .POST, caller, true);
    const result = try authz.handleLogin(@ptrCast(auth), request, alloc);
    // As for identify, logout cannot run before the identity is published. One
    // that ran since the login revoked its token.
    srv.conns.core.lock(srv.io);
    defer srv.conns.core.unlock(srv.io);
    const user = authz.validateJwt(auth, alloc, result.object.get("token").?.string) orelse return error.Unauthorized;
    try srv.conns.setUser(srv.io, conn, user);
    return result;
}

/// Bundle of shared state a WS connection needs. Mirrors `transport/http.Server`
/// but adds the `Connections` registry.
pub const WsServer = struct {
    io: Io,
    dispatcher: *jsonrpc.Dispatcher,
    conns: *Connections,
    /// Klippy bridge, so connection-scoped `printer.objects.subscribe` can
    /// register the connection + resubscribe Klippy. Null in bare unit tests.
    klippy: ?*klippy_connection.KlippyCtx = null,
    /// Validates identify credentials. Null in bare unit tests.
    auth: ?*authz.AuthCtx = null,
    /// Socket frame deadline. Null for in-memory codec tests.
    writer: ?*DeadlineWriter = null,
    /// Tells a canceled read from a failed one. Null for in-memory codec tests.
    reader: ?*const Io.net.Stream.Reader = null,
    extensions: ?*ExtensionsCtx = null,
};

/// Accept upgrade in `req` and serve session; caller owns and removes registry entry on return.
pub fn serveWebSocket(srv: *WsServer, req: *std.http.Server.Request, key: []const u8, conn: *Connection) void {
    var web_socket: std.http.Server.WebSocket = undefined;
    // Notifications use it while this task is blocked in a read.
    // `serveSession` closes it.
    var fw = FrameWriter{ .ws = &web_socket, .writer = srv.writer };
    acceptUpgrade(srv, req, key, conn, &fw) catch |err|
        return std.log.warn("websocket upgrade handshake failed: {s}", .{@errorName(err)});
    serveSession(srv, .{ .websocket = &web_socket }, conn);
}

/// Serve a client of the local socket, whose messages end with `terminator`,
/// like a WebSocket client. The caller owns the registry entry, as above.
pub fn serveTerminated(srv: *WsServer, input: *Io.Reader, conn: *Connection) void {
    var fw = FrameWriter{ .ws = null, .writer = srv.writer.? };
    conn.outbox.framing = .terminated;
    conn.outbox.attach(srv.io, .{ .context = &fw, .write = FrameWriter.write, .shutdown = FrameWriter.shutdown });
    serveSession(srv, .{ .terminated = input }, conn);
}

/// Send the 101 and attach `fw`. A client that has the 101 gets every
/// notification published after it: they are queued meanwhile.
fn acceptUpgrade(srv: *WsServer, req: *std.http.Server.Request, key: []const u8, conn: *Connection, fw: *FrameWriter) !void {
    conn.outbox.hold(srv.io);
    if (srv.writer) |writer| writer.beginFrame();
    fw.ws.?.* = try req.respondWebSocket(.{ .key = key });
    try fw.ws.?.flush();
    conn.outbox.attach(srv.io, .{ .context = fw, .write = FrameWriter.write, .shutdown = FrameWriter.shutdown });
}

/// Where a session's messages come from.
const Input = union(enum) {
    websocket: *std.http.Server.WebSocket,
    terminated: *Io.Reader,
};

/// Serve messages until the session ends and its requests have ended.
fn serveSession(srv: *WsServer, input: Input, conn: *Connection) void {
    var requests: Requests = .{ .srv = srv, .conn = conn };
    const end = switch (input) {
        .websocket => |ws| readMessages(&requests, ws),
        .terminated => |reader| readTerminated(&requests, reader),
    };
    if (end != .failed) requests.waitIdle(.{ .duration = .{ .raw = close_grace, .clock = .awake } }) catch |err| switch (err) {
        error.Timeout => {},
        error.Canceled => requests.cancel(),
    };
    // The peer waits for this answer to report a clean close. It may already
    // be gone, which ends the session all the same.
    if (end == .closed) conn.outbox.send(srv.io, .connection_close, &normal_closure, .queue) catch {};

    // Removing the agent fails the requests that wait for its answers.
    removeAgent(srv, conn);
    srv.conns.clearSubscriptions(srv.io, conn);
    // Ends the requests that wait for room in the socket.
    conn.outbox.close(srv.io, if (end == .failed or requests.canceled) .zero else flush_grace);
    requests.finish();
    // A late identify may have registered it again.
    removeAgent(srv, conn);
}

fn removeAgent(srv: *WsServer, conn: *Connection) void {
    const extensions = srv.extensions orelse return;
    srv.conns.core.run(srv.io, ExtensionsCtx.removeAgent, .{ extensions, conn }) catch |err|
        std.log.warn("agent disconnect notification failed: {s}", .{@errorName(err)});
}

/// The socket of a session as an `outbox.Sink`.
const FrameWriter = struct {
    /// Null on the local socket.
    ws: ?*std.http.Server.WebSocket,
    /// Null only in the in-memory tests of a WebSocket.
    writer: ?*DeadlineWriter,

    fn write(ctx: *anyopaque, parts: *const [2][]const u8, wait: bool) anyerror!usize {
        const self: *FrameWriter = @ptrCast(@alignCast(ctx));
        if (self.writer) |writer| return if (wait) writer.writeSome(parts) else writer.writeAvailable(parts);
        const output = self.ws.?.output;
        for (parts) |part| try output.writeAll(part);
        try output.flush();
        return parts[0].len + parts[1].len;
    }

    fn shutdown(ctx: *anyopaque) void {
        const self: *FrameWriter = @ptrCast(@alignCast(ctx));
        if (self.writer) |writer| writer.shutdown();
    }
};

/// RFC 6455 status 1000.
const normal_closure = [2]u8{ 0x03, 0xe8 };

/// How long a peer that closed its side may still wait for replies.
const close_grace: Io.Duration = .fromSeconds(2);

/// How long it may then take to receive what is already queued.
const flush_grace: Io.Duration = .fromSeconds(1);

/// How a session ended: the peer sent Close, it stopped sending, or the
/// socket or a frame was bad.
const End = enum { closed, eof, failed };

/// Read loop: never waits on requests or socket writes so emergency stops/pings are seen immediately.
fn readMessages(requests: *Requests, ws: *std.http.Server.WebSocket) End {
    const srv = requests.srv;
    const conn = requests.conn;
    var input = MessageBuffer.init(util_alloc.gpa, ws.input);
    defer input.deinit();
    while (true) {
        const msg = input.read(ws) catch |err| return readFailed(requests, err);
        switch (msg.opcode) {
            // Go on reading when it fails: an emergency stop may have arrived already.
            .ping => conn.outbox.send(srv.io, .pong, msg.data, .queue) catch {},
            .text, .binary => receive(requests, msg.data),
            // continuation/connection_close/pong are not surfaced as messages.
            else => return .failed,
        }
    }
}

/// Keep up to this much of the buffer for the next message.
const max_kept_input = 64 * 1024;

/// `readMessages` for the local socket.
fn readTerminated(requests: *Requests, input: *Io.Reader) End {
    var message: Io.Writer.Allocating = .init(util_alloc.gpa);
    defer message.deinit();
    while (true) {
        _ = input.streamDelimiterLimit(&message.writer, outbox.terminator, .limited(ws_message.max_message_size + 1)) catch |err| return readFailed(requests, err);
        // Without the terminator the client stopped sending, maybe inside a message.
        if (input.bufferedLen() == 0) return .eof;
        input.toss(1);
        receive(requests, message.written());
        if (message.writer.buffer.len > max_kept_input) {
            message.deinit();
            message = .init(util_alloc.gpa);
        } else message.clearRetainingCapacity();
    }
}

/// How the session ends after a read failed with `err`.
fn readFailed(requests: *Requests, err: anyerror) End {
    // The failed read used up a cancellation that must still end the
    // session's requests.
    if (requests.srv.reader) |reader| if (reader.err) |cause| if (cause == error.Canceled) requests.cancel();
    if (err == error.ConnectionClose) return .closed;
    if (err == error.EndOfStream) return .eof;
    // Log abnormal session closes (clean EOF/close stays silent) so operators can distinguish client/network faults.
    std.log.warn("read from connection {d} failed: {s}", .{ requests.conn.id, @errorName(err) });
    return .failed;
}

/// Start the request, or pass on the answer, that `data` holds.
fn receive(requests: *Requests, data: []const u8) void {
    const message = Message.parse(util_alloc.gpa, data) catch {
        var arena = std.heap.ArenaAllocator.init(util_alloc.gpa);
        defer arena.deinit();
        return respond(requests.srv, requests.conn, jv.errorResponse(arena.allocator(), .null, -32700, "Parse error"), .queue);
    };
    if (requests.srv.extensions) |extensions| consumeResponses(extensions, requests.conn, message.root);
    requests.start(message);
}

/// One received message. It owns its memory, itself included.
const Message = struct {
    arena: std.heap.ArenaAllocator,
    node: std.DoublyLinkedList.Node = .{},
    root: std.json.Value,
    /// Memory it holds, which can be many times its length on the wire.
    size: usize,
    stop: ?StopReply = null,
    /// Counts against `Requests.reserved_stop_bytes` while it waits.
    reserved: bool = false,
    /// Cached result of `jv.exceedsDepth(root, jv.max_value_depth)`.
    too_deep: bool = false,

    fn parse(alloc: std.mem.Allocator, data: []const u8) !*Message {
        var arena = std.heap.ArenaAllocator.init(alloc);
        errdefer arena.deinit();
        const root = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), data, .{ .allocate = .alloc_always });
        const self = try arena.allocator().create(Message);
        self.* = .{ .arena = arena, .root = root, .size = arena.queryCapacity() };
        return self;
    }

    /// The message that contains `node`. Its place in the message is aligned
    /// less than the message on 32-bit targets.
    fn from(node: *std.DoublyLinkedList.Node) *Message {
        return @alignCast(@fieldParentPtr("node", node));
    }

    fn destroy(self: *Message) void {
        var arena = self.arena;
        arena.deinit();
    }
};

/// Per-connection request scheduler: tasks take messages in order, passing `turn` (`server/turn.zig`)
/// once blocked (identity-changing requests hold turn until done). Emergency stops run on their own
/// overtaking task using current identity (waiting only for prior identity changes if unauthenticated).
const Requests = struct {
    srv: *WsServer,
    conn: *Connection,
    group: Io.Group = .init,
    /// Guards the fields below. Held only for bookkeeping.
    mutex: Io.Mutex = .init,
    queue: std.DoublyLinkedList = .{},
    queued_bytes: usize = 0,
    reserved_bytes: usize = 0,
    /// Memory of the messages that tasks have taken.
    running_bytes: usize = 0,
    turn_held: bool = false,
    tasks: usize = 0,
    stops: usize = 0,
    /// For `turn.Turn`, guarded by the turn and `FileCtx.changes.mutex`.
    waiting_change: u64 = 0,
    active_reads: usize = 0,
    canceled: bool = false,
    /// Set when the last task ends.
    idle: Io.Event = .unset,

    const max_tasks = 16;
    /// Emergency stops of one connection that wait for Klippy's answer. More
    /// are sent all the same, and answered once they are sent.
    const max_stops = 2;
    /// Memory of the messages that wait for the turn: about 500 small ones.
    /// Web interfaces send many requests at once when they load.
    const max_queued_bytes = 1024 * 1024;
    /// Memory of the messages that may run at once. A larger one runs alone.
    const max_running_bytes = 1024 * 1024;
    /// For emergency stops that wait for a change of identity.
    const reserved_stop_bytes = 64 * 1024;

    /// Run or queue `message`, which this takes over. Reader task only.
    fn start(self: *Requests, message: *Message) void {
        message.too_deep = jv.exceedsDepth(message.root, jv.max_value_depth);
        if (!message.too_deep and !self.conn.need_auth.load(.acquire)) {
            if (jsonrpc.isStop(message.root)) return self.startStop(message);
            if (message.root == .array) if (jsonrpc.stopIndex(message.root.array.items)) |index| {
                // The rest of the batch keeps its place in the queue.
                if (self.sendStop(message.root.array.items[index], message.arena.allocator())) |reply| {
                    message.stop = .{ .index = index, .reply = reply };
                } else |err| std.log.warn("emergency stop in a batch from connection {d} failed: {s}", .{ self.conn.id, @errorName(err) });
            };
        }
        // A client that does not take its replies has to wait for more of them.
        if (self.free() and isImmediate(self.srv, message.root) and !self.conn.outbox.behind(self.srv.io)) return self.answer(message, false, .queue);
        if (!self.enqueue(message)) self.answer(message, true, .queue);
    }

    /// Dispatch `message`, or refuse it, and send the reply.
    fn answer(self: *Requests, message: *Message, refuse: bool, delivery: Outbox.Delivery) void {
        defer message.destroy();
        var sub_gen: ?u64 = null;
        respond(self.srv, self.conn, dispatchParsedRoot(self.srv, self.conn, message.root, message.arena.allocator(), .{
            .stop = message.stop,
            .refuse = refuse,
            .sub_gen = &sub_gen,
            .depth_checked = true,
            .too_deep = message.too_deep,
        }), delivery);
        if (!refuse) if (sub_gen) |gen| self.srv.conns.releaseUpdatesFor(self.srv.io, self.conn, gen);
    }

    fn startStop(self: *Requests, message: *Message) void {
        const io = self.srv.io;
        const reserved = reserved: {
            self.mutex.lockUncancelable(io);
            defer self.mutex.unlock(io);
            if (self.stops == max_stops) break :reserved false;
            self.group.concurrent(io, runStop, .{ self, message }) catch |err| {
                std.log.warn("emergency stop task for connection {d} failed: {s}", .{ self.conn.id, @errorName(err) });
                break :reserved false;
            };
            self.stops += 1;
            break :reserved true;
        };
        if (reserved) return;
        defer message.destroy();
        respond(self.srv, self.conn, self.sendStop(message.root, message.arena.allocator()), .queue);
    }

    fn runStop(self: *Requests, message: *Message) void {
        self.answer(message, false, .wait);
        self.mutex.lockUncancelable(self.srv.io);
        defer self.mutex.unlock(self.srv.io);
        self.stops -= 1;
        self.signalIdle();
    }

    /// Send a stop to Klippy without waiting for its answer.
    fn sendStop(self: *Requests, request: std.json.Value, alloc: std.mem.Allocator) error{OutOfMemory}![]u8 {
        var send_only = turn.sendOnly();
        turn.current = &send_only;
        defer turn.current = null;
        return dispatchParsedRoot(self.srv, self.conn, request, alloc, .{ .depth_checked = true });
    }

    /// True when no message is queued and no task holds the turn. Only the
    /// reader task can end that state.
    fn free(self: *Requests) bool {
        self.mutex.lockUncancelable(self.srv.io);
        defer self.mutex.unlock(self.srv.io);
        return !self.turn_held and self.queue.first == null;
    }

    /// False when the queue is full or no task can run it. An emergency stop
    /// that is not authorized yet waits only for the changes of identity.
    fn enqueue(self: *Requests, message: *Message) bool {
        const is_stop = message.stop == null and anyItem(message.root, jsonrpc.isStop);
        self.mutex.lockUncancelable(self.srv.io);
        defer self.mutex.unlock(self.srv.io);
        message.reserved = is_stop and self.reserved_bytes + message.size <= reserved_stop_bytes;
        if (!message.reserved and self.queue.first != null and (self.queued_bytes + message.size > max_queued_bytes or !self.srv.conns.requestFits(message.size))) return false;
        if (is_stop) {
            var before = self.queue.last;
            while (before) |node| : (before = node.prev) {
                const queued: *const Message = .from(node);
                if (anyItem(queued.root, changesIdentity) or anyItem(queued.root, jsonrpc.isStop)) break;
            }
            if (before) |node| self.queue.insertAfter(node, &message.node) else self.queue.prepend(&message.node);
        } else self.queue.append(&message.node);
        self.waitingBytes(message).* += message.size;
        _ = self.srv.conns.request_bytes.fetchAdd(message.size, .monotonic);
        if (!self.turn_held) self.startTask();
        if (self.tasks != 0) return true;
        self.release(self.pop().?.size);
        return false;
    }

    /// The counter of `message` while it waits.
    fn waitingBytes(self: *Requests, message: *const Message) *usize {
        return if (message.reserved) &self.reserved_bytes else &self.queued_bytes;
    }

    fn release(self: *Requests, size: usize) void {
        _ = self.srv.conns.request_bytes.fetchSub(size, .monotonic);
    }

    /// Caller holds the mutex.
    fn pop(self: *Requests) ?*Message {
        const message: *Message = .from(self.queue.popFirst() orelse return null);
        self.waitingBytes(message).* -= message.size;
        return message;
    }

    /// Spawn a task for the head queued message if under limits (caller holds mutex, no active turn).
    fn startTask(self: *Requests) void {
        if (self.canceled or self.tasks == max_tasks) return;
        const extra = self.tasks != 0;
        const message: *Message = .from(self.queue.first.?);
        if (extra and (!self.fits(message.size) or !self.srv.conns.requestFits(0) or !self.srv.conns.reserveTask())) return;
        _ = self.pop();
        self.running_bytes += message.size;
        self.tasks += 1;
        self.turn_held = true;
        // The task may free the message before this returns.
        self.group.concurrent(self.srv.io, runTask, .{ self, message }) catch |err| {
            if (extra) self.srv.conns.releaseTask();
            self.turn_held = false;
            self.tasks -= 1;
            self.running_bytes -= message.size;
            self.waitingBytes(message).* += message.size;
            self.queue.prepend(&message.node);
            std.log.warn("request task for connection {d} failed: {s}", .{ self.conn.id, @errorName(err) });
        };
    }

    /// Whether a message of `size` may run now. Caller holds the mutex.
    fn fits(self: *const Requests, size: usize) bool {
        return self.running_bytes == 0 or self.running_bytes + size <= max_running_bytes;
    }

    const Task = struct {
        turn: turn.Turn = .{ .pass = passTurn },
        requests: *Requests,
        holds_turn: bool = true,
        /// Memory of the message it runs.
        size: usize = 0,

        fn passTurn(held: *turn.Turn) void {
            const task: *Task = @fieldParentPtr("turn", held);
            if (!task.holds_turn) return;
            task.holds_turn = false;
            const self = task.requests;
            self.mutex.lockUncancelable(self.srv.io);
            defer self.mutex.unlock(self.srv.io);
            self.turn_held = false;
            if (self.queue.first != null) self.startTask();
        }
    };

    fn runTask(self: *Requests, first: *Message) void {
        var task: Task = .{ .turn = .{ .pass = Task.passTurn, .waiting_change = &self.waiting_change, .active_reads = &self.active_reads }, .requests = self, .size = first.size };
        turn.current = &task.turn;
        defer turn.current = null;
        var message: ?*Message = first;
        while (message) |current| : (message = self.next(&task)) self.answer(current, false, .wait);
    }

    /// The next message, or null when `task` must end: there is none, another
    /// task has the turn, or the message must wait until one of them ends.
    fn next(self: *Requests, task: *Task) ?*Message {
        self.mutex.lockUncancelable(self.srv.io);
        defer self.mutex.unlock(self.srv.io);
        self.running_bytes -= task.size;
        self.release(task.size);
        task.size = 0;
        if (task.holds_turn or !self.turn_held) {
            const waiting = if (self.queue.first) |node| Message.from(node).size else 0;
            if (!self.canceled and self.fits(waiting)) if (self.pop()) |message| {
                task.size = message.size;
                self.running_bytes += message.size;
                task.holds_turn = true;
                self.turn_held = true;
                return message;
            };
            self.turn_held = false;
        }
        self.tasks -= 1;
        if (self.tasks != 0) self.srv.conns.releaseTask();
        self.signalIdle();
        return null;
    }

    /// Caller holds the mutex.
    fn signalIdle(self: *Requests) void {
        if (self.tasks == 0 and self.stops == 0) self.idle.set(self.srv.io);
    }

    /// Wait until every message received so far is answered. Reader task only.
    fn waitIdle(self: *Requests, timeout: Io.Timeout) Io.Event.WaitTimeoutError!void {
        {
            self.mutex.lockUncancelable(self.srv.io);
            defer self.mutex.unlock(self.srv.io);
            if (self.tasks == 0 and self.stops == 0) return;
            self.idle.reset();
        }
        return self.idle.waitTimeout(self.srv.io, timeout);
    }

    /// Start no more messages. Reader task only.
    fn cancel(self: *Requests) void {
        self.mutex.lockUncancelable(self.srv.io);
        defer self.mutex.unlock(self.srv.io);
        self.canceled = true;
    }

    /// Let every received message run to its end, as Moonraker does after a
    /// disconnect. Cancellation of the reader task cancels them instead.
    fn finish(self: *Requests) void {
        if (!self.canceled) self.waitIdle(.none) catch self.cancel();
        self.group.cancel(self.srv.io);
        while (self.pop()) |message| {
            self.release(message.size);
            message.destroy();
        }
    }
};

/// Whether `match` holds for a request or an item of a batch.
fn anyItem(root: std.json.Value, comptime match: fn (std.json.Value) bool) bool {
    if (root != .array) return match(root);
    for (root.array.items) |item| if (match(item)) return true;
    return false;
}

fn changesIdentity(request: std.json.Value) bool {
    if (jsonrpc.hasMethod(request, identify_method)) return true;
    if (request != .object) return false;
    const method = request.object.get("method") orelse return false;
    return method == .string and std.mem.startsWith(u8, method.string, "access.");
}

/// True for a request that only reads memory, so the reader task answers it.
fn isImmediate(srv: *const WsServer, root: std.json.Value) bool {
    if (root != .object) return root != .array;
    const method = root.object.get("method") orelse return true;
    if (method != .string) return true;
    if (std.mem.eql(u8, method.string, websocket_id_method) or std.mem.eql(u8, method.string, "server.info")) return true;
    for ([_][]const u8{ identify_method, subscribe_method, login_method }) |bound| if (std.mem.eql(u8, method.string, bound)) return false;
    return srv.dispatcher.find(method.string) == null;
}

/// Send a dispatch result; an empty one needs no reply. A request without its
/// reply ends the connection.
fn respond(srv: *WsServer, conn: *Connection, result: error{OutOfMemory}![]u8, delivery: Outbox.Delivery) void {
    const response = result catch |err| return conn.outbox.abort(srv.io, err);
    if (response.len != 0) conn.outbox.send(srv.io, .text, response, delivery) catch {};
}

fn consumeResponses(extensions: *ExtensionsCtx, conn: *Connection, root: std.json.Value) void {
    if (root == .array) {
        for (root.array.items) |item| if (item == .object) extensions.resolveResponse(conn, item);
    } else extensions.resolveResponse(conn, root);
}

// --- tests ---------------------------------------------------------------

test "subscribes finds the request alone and in a batch" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const request = "{\"jsonrpc\":\"2.0\",\"method\":\"printer.objects.subscribe\",\"id\":1}";
    const other = "{\"jsonrpc\":\"2.0\",\"method\":\"server.info\",\"id\":2}";
    inline for (.{ request, "[" ++ other ++ "," ++ request ++ "]" }) |text|
        try std.testing.expect(subscribes(try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), text, .{})));
    inline for (.{ other, "[]", "[" ++ other ++ ",1]", "[[" ++ request ++ "]]", "{\"method\":1}", "{}", "null" }) |text|
        try std.testing.expect(!subscribes(try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), text, .{})));
}

test "fuzz subscribes: any JSON is accepted" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) !void {
            var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer arena.deinit();
            var buffer: [256]u8 = undefined;
            const text = buffer[0..smith.slice(&buffer)];
            const root = std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), text, .{}) catch return;
            if (subscribes(root)) try std.testing.expect(std.mem.find(u8, text, "subscribe") != null or std.mem.findScalar(u8, text, '\\') != null);
        }
    }.run, .{});
}

const methods = @import("../server/methods.zig");
const registry = @import("../server/registry.zig");
const Core = @import("../server/core.zig").Core;

const Fixture = struct {
    threaded: std.Io.Threaded,
    core: Core,
    dispatcher: jsonrpc.Dispatcher,
    reg: registry.Registry,
    info: methods.ServerInfo,
    conns: Connections,
    srv: WsServer,

    fn io(self: *Fixture) Io {
        return self.threaded.io();
    }
};

fn initFixture(f: *Fixture, alloc: std.mem.Allocator) !void {
    f.threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    f.core = Core.init();
    f.dispatcher = jsonrpc.Dispatcher.init(alloc);
    f.reg = registry.Registry.init(alloc, &f.dispatcher);
    f.info = .{};
    try methods.registerCore(&f.reg, &f.info);
    try f.reg.registerEndpoint(.{ .path = "/server/connection/identify", .methods = &.{.POST}, .transports = &.{.WEBSOCKET}, .auth_required = false }, @ptrCast(&f.info), wsOnlyStub);
    try f.reg.registerEndpoint(.{ .path = "/server/websocket/id", .methods = &.{.GET}, .transports = &.{.WEBSOCKET} }, @ptrCast(&f.info), wsOnlyStub);
    f.conns = Connections.init(alloc, &f.core);
    f.srv = .{ .io = f.threaded.io(), .dispatcher = &f.dispatcher, .conns = &f.conns };
}

fn wsOnlyStub(_: *anyopaque, _: std.json.Value, _: std.mem.Allocator) anyerror!std.json.Value {
    return error.NotFound;
}

test "a client Close is answered with a Close" {
    const alloc = std.testing.allocator;
    const ts = try @import("../testutil/server.zig").TestServer.init(alloc);
    defer ts.stop();
    const client = try @import("../testutil/ws_client.zig").connect(ts, alloc);
    defer client.close();
    client.read_deadline = .fromNow(ts.io, .{ .raw = .fromSeconds(2), .clock = .awake });
    try client.sendFrame(.close, &normal_closure);
    const reply = while (true) {
        const frame = try client.readFrame();
        if (frame.opcode == .close) break frame;
        alloc.free(frame.data);
    };
    defer alloc.free(reply.data);
    try std.testing.expectEqualSlices(u8, &normal_closure, reply.data);
    try std.testing.expectError(error.EndOfStream, client.readFrame());
}

test "a connection that failed upgrade auth runs only auth-free methods" {
    const alloc = std.testing.allocator;
    var f: Fixture = undefined;
    try initFixture(&f, alloc);
    defer deinitFixture(&f);
    try f.reg.registerEndpoint(.{ .path = "/server/connection/identify", .methods = &.{.POST}, .transports = &.{.WEBSOCKET}, .auth_required = false }, @ptrCast(&f.info), wsOnlyStub);
    try f.reg.registerEndpoint(.{ .path = "/server/websocket/id", .methods = &.{.GET}, .transports = &.{.WEBSOCKET} }, @ptrCast(&f.info), wsOnlyStub);
    const conn = try f.conns.add(f.io(), false);
    conn.need_auth.store(true, .release);
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();

    for ([_][]const u8{
        \\{"jsonrpc":"2.0","method":"server.info","id":1}
        ,
        \\{"jsonrpc":"2.0","method":"server.websocket.id","id":1}
    }) |req| {
        const resp = try dispatchMessage(&f.srv, conn, req, a);
        try std.testing.expectEqualStrings(
            \\{"jsonrpc":"2.0","error":{"code":-32602,"message":"Unauthorized"},"id":1}
        , resp);
    }
    // identify is auth_required=false; without an auth component it succeeds.
    const ok = try dispatchMessage(&f.srv, conn,
        \\{"jsonrpc":"2.0","method":"server.connection.identify","params":{"client_name":"x","version":"1","type":"web","url":"u"},"id":2}
    , a);
    try std.testing.expect(std.mem.find(u8, ok, "\"connection_id\"") != null);
}

test "WS refuses a request whose id nests past max_value_depth" {
    const alloc = std.testing.allocator;
    var f: Fixture = undefined;
    try initFixture(&f, alloc);
    defer deinitFixture(&f);
    const conn = try f.conns.add(f.io(), false);
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const depth = 300;
    const req = "{\"jsonrpc\":\"2.0\",\"method\":\"server.websocket.id\",\"id\":" ++ @as([depth]u8, @splat('[')) ++ @as([depth]u8, @splat(']')) ++ "}";
    const resp = try dispatchMessage(&f.srv, conn, req, arena.allocator());
    try std.testing.expectEqualStrings(
        \\{"jsonrpc":"2.0","error":{"code":-32600,"message":"Invalid Request"},"id":null}
    , resp);
}

test "WS batches retain connection-bound methods and notification semantics" {
    const alloc = std.testing.allocator;
    var f: Fixture = undefined;
    try initFixture(&f, alloc);
    defer deinitFixture(&f);
    const conn = try f.conns.add(f.io(), false);
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    const response = try dispatchMessage(&f.srv, conn,
        \\[{"jsonrpc":"2.0","method":"server.connection.identify","params":{"client_name":"batch","version":"1","type":"web","url":"u"},"id":1},{"jsonrpc":"2.0","method":"server.websocket.id","id":2},{"jsonrpc":"2.0","method":"server.websocket.id"},[],{"jsonrpc":"2.0","method":"server.info","id":3}]
    , a);
    const result = try std.json.parseFromSliceLeaky(std.json.Value, a, response, .{});
    try std.testing.expectEqual(@as(usize, 4), result.array.items.len);
    try std.testing.expectEqualStrings("batch", conn.client.name);
    try std.testing.expectEqual(conn.id, @as(u64, @intCast(result.array.items[0].object.get("result").?.object.get("connection_id").?.integer)));
    try std.testing.expectEqual(conn.id, @as(u64, @intCast(result.array.items[1].object.get("result").?.object.get("websocket_id").?.integer)));
    try std.testing.expectEqual(@as(i64, -32600), result.array.items[2].object.get("error").?.object.get("code").?.integer);
    try std.testing.expect(result.array.items[3].object.get("result") != null);
    // An empty batch array must return a JSON-RPC Invalid Request (-32600).
    const empty_batch = try dispatchMessage(&f.srv, conn, "[]", a);
    const empty_val = try std.json.parseFromSliceLeaky(std.json.Value, a, empty_batch, .{});
    try std.testing.expectEqual(@as(i64, -32600), empty_val.object.get("error").?.object.get("code").?.integer);
}

test "revoked callers expose no authenticated user to auth-free handlers" {
    const alloc = std.testing.allocator;
    var f: Fixture = undefined;
    try initFixture(&f, alloc);
    defer deinitFixture(&f);
    const conn = try f.conns.add(f.io(), false);
    try f.conns.setUser(f.io(), conn, "alice");
    try std.testing.expectEqualStrings("alice", callerOf(conn).user.?);
    f.conns.invalidateUser(f.io(), "alice");
    try std.testing.expect(callerOf(conn).need_auth);
    try std.testing.expect(callerOf(conn).user == null);
}

fn deinitFixture(f: *Fixture) void {
    f.conns.deinit(f.io());
    f.reg.deinit();
    f.dispatcher.deinit();
    f.threaded.deinit();
}

/// The peer of one upgrade. With `publishes`, a broadcast starts as soon as it
/// has the 101.
const UpgradePeer = struct {
    input: Io.Reader,
    output: Io.Writer,
    server: std.http.Server = undefined,
    received: std.ArrayList(u8) = .empty,
    io: Io,
    conns: *Connections,
    publishes: bool = false,
    publisher: ?Io.Future(void) = null,
    published: Io.Event = .unset,

    fn init(self: *UpgradePeer, io: Io, conns: *Connections, request: []const u8, buffer: []u8) !std.http.Server.Request {
        self.* = .{ .input = .fixed(request), .output = .{ .vtable = &.{ .drain = drain }, .buffer = buffer }, .io = io, .conns = conns };
        self.server = .init(&self.input, &self.output);
        return self.server.receiveHead();
    }

    fn deinit(self: *UpgradePeer) void {
        if (self.publisher) |*publisher| publisher.await(self.io);
        self.received.deinit(std.testing.allocator);
    }

    fn publish(self: *UpgradePeer) void {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        self.conns.broadcast(self.io, arena.allocator(), .{ .frame = "after" }, null) catch {};
        self.published.set(self.io);
    }

    /// Returns once the broadcast is over, so the handshake ends after it.
    fn drain(w: *Io.Writer, data: []const []const u8, splat: usize) Io.Writer.Error!usize {
        const self: *UpgradePeer = @alignCast(@fieldParentPtr("output", w));
        const alloc = std.testing.allocator;
        self.received.appendSlice(alloc, w.buffered()) catch return error.WriteFailed;
        for (data[0 .. data.len - 1]) |bytes| self.received.appendSlice(alloc, bytes) catch return error.WriteFailed;
        for (0..splat) |_| self.received.appendSlice(alloc, data[data.len - 1]) catch return error.WriteFailed;
        if (self.publishes) {
            self.publishes = false;
            self.publisher = self.io.concurrent(publish, .{self}) catch return error.WriteFailed;
            self.published.waitTimeout(self.io, .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } }) catch return error.WriteFailed;
        }
        return w.consume(w.end + Io.Writer.countSplat(data, splat));
    }
};

test "a notification published while the 101 is being sent follows it" {
    var f: Fixture = undefined;
    try initFixture(&f, std.testing.allocator);
    defer deinitFixture(&f);
    const conn = try f.conns.add(f.io(), false);
    var buffer: [512]u8 = undefined;
    var peer: UpgradePeer = undefined;
    var req = try peer.init(f.io(), &f.conns, "GET /websocket HTTP/1.1\r\n\r\n", &buffer);
    defer peer.deinit();
    peer.publishes = true;
    var web_socket: std.http.Server.WebSocket = undefined;
    var fw: FrameWriter = .{ .ws = &web_socket, .writer = null };
    try acceptUpgrade(&f.srv, &req, "dGhlIHNhbXBsZSBub25jZQ==", conn, &fw);
    peer.publisher.?.await(f.io());
    peer.publisher = null;
    // Waits for the queued notification.
    conn.outbox.close(f.io(), .fromSeconds(5));
    try std.testing.expectStringStartsWith(peer.received.items, "HTTP/1.1 101 Switching Protocols\r\n");
    try std.testing.expect(std.mem.find(u8, peer.received.items, "sec-websocket-accept: s3pPLMBiTxaQ9kYGzzhZRbK+xOo=\r\n") != null);
    try std.testing.expectStringEndsWith(peer.received.items, "\r\n\r\n\x81\x05after");
}

test "fuzz acceptUpgrade: any key gets one 101 and an attached writer" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) !void {
            var f: Fixture = undefined;
            try initFixture(&f, std.testing.allocator);
            defer deinitFixture(&f);
            const conn = try f.conns.add(f.io(), false);
            var buffer: [256]u8 = undefined;
            var peer: UpgradePeer = undefined;
            var req = try peer.init(f.io(), &f.conns, "GET /websocket HTTP/1.1\r\n\r\n", &buffer);
            defer peer.deinit();
            var key: [64]u8 = undefined;
            const key_len = smith.sliceWithHash(&key, 0);
            var web_socket: std.http.Server.WebSocket = undefined;
            var fw: FrameWriter = .{ .ws = &web_socket, .writer = null };
            try acceptUpgrade(&f.srv, &req, key[0..key_len], conn, &fw);
            const head = "HTTP/1.1 101 Switching Protocols\r\nconnection: upgrade\r\nupgrade: websocket\r\nsec-websocket-accept: ".len + 28 + "\r\n\r\n".len;
            try std.testing.expectEqual(head, peer.received.items.len);
            try conn.outbox.send(f.io(), .text, "x", .queue);
            try std.testing.expectEqualStrings("\x81\x01x", peer.received.items[head..]);
        }
    }.run, .{});
}

test "server.websocket.id returns the connection's id" {
    const alloc = std.testing.allocator;
    var f: Fixture = undefined;
    try initFixture(&f, alloc);
    defer deinitFixture(&f);
    const io = f.io();

    const conn = try f.conns.add(io, false);
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();

    const resp = try dispatchMessage(&f.srv, conn,
        \\{"jsonrpc":"2.0","method":"server.websocket.id","id":7}
    , arena.allocator());

    const parsed = try std.json.parseFromSlice(std.json.Value, arena.allocator(), resp, .{});
    const result = parsed.value.object.get("result").?.object;
    try std.testing.expectEqual(@as(i64, @intCast(conn.id)), result.get("websocket_id").?.integer);
    try std.testing.expectEqual(@as(i64, 7), parsed.value.object.get("id").?.integer);
}

test "server.connection.identify returns connection_id and stores client data" {
    const alloc = std.testing.allocator;
    var f: Fixture = undefined;
    try initFixture(&f, alloc);
    defer deinitFixture(&f);
    const io = f.io();

    const conn = try f.conns.add(io, false);
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();

    const resp = try dispatchMessage(&f.srv, conn,
        \\{"jsonrpc":"2.0","method":"server.connection.identify","params":{"client_name":"mainsail","version":"1.2","type":"web","url":"http://h"},"id":3}
    , arena.allocator());

    const parsed = try std.json.parseFromSlice(std.json.Value, arena.allocator(), resp, .{});
    const result = parsed.value.object.get("result").?.object;
    try std.testing.expectEqual(@as(i64, @intCast(conn.id)), result.get("connection_id").?.integer);

    try std.testing.expect(conn.identified);
    try std.testing.expectEqualStrings("mainsail", conn.client.name);
    try std.testing.expectEqualStrings("web", conn.client.type);
}

test "a connection identifies once, whatever the second type" {
    const alloc = std.testing.allocator;
    var f: Fixture = undefined;
    try initFixture(&f, alloc);
    defer deinitFixture(&f);
    const io = f.io();

    const conn = try f.conns.add(io, false);
    defer f.conns.remove(io, conn);
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();

    const web = try dispatchMessage(&f.srv, conn,
        \\{"jsonrpc":"2.0","method":"server.connection.identify","params":{"client_name":"fluidd","version":"1","type":"web","url":"http://h"},"id":1}
    , a);
    try std.testing.expect(std.mem.find(u8, web, "\"result\"") != null);
    try std.testing.expectEqualStrings("web", conn.client.type);

    const escalated = try dispatchMessage(&f.srv, conn,
        \\{"jsonrpc":"2.0","method":"server.connection.identify","params":{"client_name":"worker","version":"1","type":"agent","url":"local"},"id":2}
    , a);
    const refused = "{\"jsonrpc\":\"2.0\",\"error\":{\"code\":400,\"message\":\"Connection already identified: {'name': 'fluidd', 'version': '1', 'type': 'web', 'url': 'http://h'}\"},\"id\":";
    try std.testing.expectStringStartsWith(escalated, refused);
    try std.testing.expectEqualStrings("web", conn.client.type);
    try std.testing.expectEqualStrings("fluidd", conn.client.name);

    const again = try dispatchMessage(&f.srv, conn,
        \\{"jsonrpc":"2.0","method":"server.connection.identify","params":{"client_name":"fluidd","version":"1","type":"web","url":"http://h"},"id":3}
    , a);
    try std.testing.expectStringStartsWith(again, refused);

    // After a logout it may authenticate again, and keeps its client data.
    conn.need_auth.store(true, .release);
    const restored = try dispatchMessage(&f.srv, conn,
        \\{"jsonrpc":"2.0","method":"server.connection.identify","params":{"client_name":"other","version":"2","type":"agent","url":"x"},"id":4}
    , a);
    try std.testing.expect(std.mem.find(u8, restored, "\"connection_id\"") != null);
    try std.testing.expectEqualStrings("fluidd", conn.client.name);
    try std.testing.expectEqualStrings("web", conn.client.type);
}

test "identify needs every client field and a known type" {
    const alloc = std.testing.allocator;
    var f: Fixture = undefined;
    try initFixture(&f, alloc);
    defer deinitFixture(&f);
    const conn = try f.conns.add(f.io(), false);
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][2][]const u8{
        .{ "{}", "No data for argument: client_name" },
        .{ "{\"client_name\":\"n\"}", "No data for argument: version" },
        .{ "{\"client_name\":\"n\",\"version\":\"1\"}", "No data for argument: type" },
        .{ "{\"client_name\":\"n\",\"version\":\"1\",\"type\":\"web\"}", "No data for argument: url" },
        .{ "{\"client_name\":\"n\",\"version\":\"1\",\"type\":\"Browser\",\"url\":\"u\"}", "Invalid Client Type: browser" },
    }) |case| {
        const request = try a.print("{{\"jsonrpc\":\"2.0\",\"method\":\"server.connection.identify\",\"params\":{s},\"id\":1}}", .{case[0]});
        const expected = try a.print("{{\"jsonrpc\":\"2.0\",\"error\":{{\"code\":400,\"message\":\"{s}\"}},\"id\":1}}", .{case[1]});
        try std.testing.expectEqualStrings(expected, try dispatchMessage(&f.srv, conn, request, a));
        try std.testing.expect(!conn.identified);
    }
}

test "fuzz readTerminated: every message up to a terminator gets one answer" {
    const Replies = struct {
        count: usize = 0,

        fn write(ctx: *anyopaque, _: []const u8) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.count += 1;
        }
    };
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) !void {
            var f: Fixture = undefined;
            try initFixture(&f, std.testing.allocator);
            defer deinitFixture(&f);
            const conn = try f.conns.add(f.io(), false);
            defer f.conns.remove(f.io(), conn);
            var replies: Replies = .{};
            f.conns.attachWriter(f.io(), conn, &replies, Replies.write);
            // None of these messages is a notification.
            const pieces = [_][]const u8{ "\x03", "{", "{\"jsonrpc\":\"2.0\",\"method\":\"server.websocket.id\",\"id\":1}\x03", " ", "\xff" };
            var wire: [512]u8 = undefined;
            var len: usize = 0;
            for (0..smith.valueRangeAtMostWithHash(u8, 0, 8, 0)) |_| {
                const piece = pieces[smith.valueRangeAtMostWithHash(u8, 0, pieces.len - 1, 1)];
                @memcpy(wire[len..][0..piece.len], piece);
                len += piece.len;
            }
            var source: Io.Reader = .fixed(wire[0..len]);
            var buffer: [16]u8 = undefined;
            var input = source.limited(.unlimited, &buffer);
            serveSession(&f.srv, .{ .terminated = &input.interface }, conn);
            try std.testing.expectEqual(std.mem.countScalar(u8, wire[0..len], outbox.terminator), replies.count);
        }
    }.run, .{});
}

test "two connections get distinct monotonic ids via identify" {
    const alloc = std.testing.allocator;
    var f: Fixture = undefined;
    try initFixture(&f, alloc);
    defer deinitFixture(&f);
    const io = f.io();

    const c1 = try f.conns.add(io, false);
    const c2 = try f.conns.add(io, false);

    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const req =
        \\{"jsonrpc":"2.0","method":"server.connection.identify","params":{"client_name":"a","version":"1","type":"web","url":"u"},"id":1}
    ;
    const r1 = try dispatchMessage(&f.srv, c1, req, arena.allocator());
    const r2 = try dispatchMessage(&f.srv, c2, req, arena.allocator());

    const p1 = try std.json.parseFromSlice(std.json.Value, arena.allocator(), r1, .{});
    const p2 = try std.json.parseFromSlice(std.json.Value, arena.allocator(), r2, .{});
    const id1 = p1.value.object.get("result").?.object.get("connection_id").?.integer;
    const id2 = p2.value.object.get("result").?.object.get("connection_id").?.integer;
    try std.testing.expect(id2 > id1);
}

test "server.info over WS dispatch equals HTTP result payload" {
    const alloc = std.testing.allocator;
    var f: Fixture = undefined;
    try initFixture(&f, alloc);
    defer deinitFixture(&f);
    const io = f.io();

    const conn = try f.conns.add(io, false);
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();

    const ws_resp = try dispatchMessage(&f.srv, conn,
        \\{"jsonrpc":"2.0","method":"server.info","id":1}
    , a);

    // Direct dispatcher call models the HTTP JSON-RPC bridge.
    const http_resp = try f.dispatcher.handle(
        \\{"jsonrpc":"2.0","method":"server.info","id":1}
    , a);

    const ws_parsed = try std.json.parseFromSlice(std.json.Value, a, ws_resp, .{});
    const http_parsed = try std.json.parseFromSlice(std.json.Value, a, http_resp, .{});
    const ws_result = ws_parsed.value.object.get("result").?;
    const http_result = http_parsed.value.object.get("result").?;
    const ws_s = try std.json.Stringify.valueAlloc(a, ws_result, .{});
    const http_s = try std.json.Stringify.valueAlloc(a, http_result, .{});
    try std.testing.expectEqualStrings(http_s, ws_s);
}

test "unknown method over WS returns -32601" {
    const alloc = std.testing.allocator;
    var f: Fixture = undefined;
    try initFixture(&f, alloc);
    defer deinitFixture(&f);
    const io = f.io();

    const conn = try f.conns.add(io, false);
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();

    const resp = try dispatchMessage(&f.srv, conn,
        \\{"jsonrpc":"2.0","method":"does.not.exist","id":9}
    , arena.allocator());

    const parsed = try std.json.parseFromSlice(std.json.Value, arena.allocator(), resp, .{});
    const err = parsed.value.object.get("error").?.object;
    try std.testing.expectEqual(@as(i64, -32601), err.get("code").?.integer);
    try std.testing.expectEqual(@as(i64, 9), parsed.value.object.get("id").?.integer);
}

test "notification (no id) over WS produces no response bytes" {
    const alloc = std.testing.allocator;
    var f: Fixture = undefined;
    try initFixture(&f, alloc);
    defer deinitFixture(&f);
    const io = f.io();

    const conn = try f.conns.add(io, false);
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();

    // server.websocket.id as a notification: ran, but no bytes.
    const resp = try dispatchMessage(&f.srv, conn,
        \\{"jsonrpc":"2.0","method":"server.websocket.id"}
    , arena.allocator());
    try std.testing.expectEqual(@as(usize, 0), resp.len);
}

test "fuzz_ws: random bytes through dispatchMessage never crash, valid JSON or empty" {
    const alloc = std.testing.allocator;
    var f: Fixture = undefined;
    try initFixture(&f, alloc);
    defer deinitFixture(&f);
    const io = f.io();
    const conn = try f.conns.add(io, false);

    const Ctx = struct { f: *Fixture, conn: *Connection, io: Io };
    var ctx = Ctx{ .f = &f, .conn = conn, .io = io };

    try std.testing.fuzz(&ctx, struct {
        fn run(c: *Ctx, smith: *std.testing.Smith) anyerror!void {
            var buf: [512]u8 = undefined;
            smith.bytesWithHash(&buf, 0);
            const len = @as(usize, buf[0]) % buf.len;
            const input = buf[0..len];

            var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
            defer arena.deinit();
            const a = arena.allocator();

            const resp = try dispatchMessage(&c.f.srv, c.conn, input, a);
            if (resp.len == 0) return;

            const parsed = std.json.parseFromSlice(std.json.Value, a, resp, .{}) catch {
                return error.FuzzResponseNotValidJson;
            };
            // A batch answers with an array of responses.
            const items: []const std.json.Value = switch (parsed.value) {
                .array => |arr| arr.items,
                else => &.{parsed.value},
            };
            for (items) |item| {
                const obj = item.object;
                if (obj.get("result") == null and obj.get("error") == null) {
                    return error.FuzzNoResultOrError;
                }
            }
        }
    }.run, .{});
}

test "fuzz_ws_bound: structured identify/websocket.id requests keep response and stored identity consistent" {
    const alloc = std.testing.allocator;
    var f: Fixture = undefined;
    try initFixture(&f, alloc);
    defer deinitFixture(&f);
    const io = f.io();
    const conn = try f.conns.add(io, false);

    const Ctx = struct { f: *Fixture, conn: *Connection };
    var ctx = Ctx{ .f = &f, .conn = conn };

    try std.testing.fuzz(&ctx, struct {
        fn run(c: *Ctx, smith: *std.testing.Smith) anyerror!void {
            // Random bytes almost never spell a bound method name, so build
            // a well-formed JSON-RPC envelope around fuzzed field values
            // (ids, credentials, client metadata) instead.
            var fields: [40]u8 = undefined;
            smith.bytesWithHash(&fields, 0);
            // JSON strings are UTF-8, so every prefix must be too.
            for (&fields) |*byte| byte.* &= 0x7f;
            const flen = smith.valueRangeAtMostWithHash(u8, 0, fields.len, 1);
            inline for (.{ identify_method, websocket_id_method }) |method| {
                var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
                defer arena.deinit();
                const a = arena.allocator();

                var params: std.json.ObjectMap = .empty;
                try params.put(a, "client_name", .{ .string = fields[0..flen] });
                try params.put(a, "version", .{ .string = fields[0..smith.valueRangeAtMostWithHash(u8, 0, flen, 2)] });
                try params.put(a, "type", .{ .string = fields[0..smith.valueRangeAtMostWithHash(u8, 0, flen, 3)] });
                try params.put(a, "url", .{ .string = fields[0..smith.valueRangeAtMostWithHash(u8, 0, flen, 4)] });
                try params.put(a, "access_token", .{ .string = fields[0..smith.valueRangeAtMostWithHash(u8, 0, flen, 5)] });
                try params.put(a, "api_key", .{ .string = fields[0..smith.valueRangeAtMostWithHash(u8, 0, flen, 6)] });

                // A fresh connection per method keeps identify state from
                // leaking between iterations.
                const mconn = try c.f.conns.add(c.f.io(), false);
                defer c.f.conns.remove(c.f.io(), mconn);
                const request = try std.json.Stringify.valueAlloc(a, .{
                    .jsonrpc = "2.0",
                    .method = method,
                    .params = std.json.Value{ .object = params },
                    .id = .{ .string = fields[0..smith.valueRangeAtMostWithHash(u8, 0, flen, 7)] },
                }, .{});
                const before_identified = mconn.identified;
                const resp = try dispatchMessage(&c.f.srv, mconn, request, a);

                // Stored identity (pair assertion across the trust boundary):
                // exactly the fuzzed strings that were sent, or untouched.
                if (mconn.identified and !before_identified) {
                    try std.testing.expectEqualSlices(u8, fields[0..flen], mconn.client.name);
                    try std.testing.expect(mconn.client.type.len <= flen);
                    try std.testing.expect(std.unicode.utf8ValidateSlice(mconn.client.name));
                    try std.testing.expect(std.unicode.utf8ValidateSlice(mconn.client.version));
                    try std.testing.expect(std.unicode.utf8ValidateSlice(mconn.client.type));
                    try std.testing.expect(std.unicode.utf8ValidateSlice(mconn.client.url));
                } else {
                    try std.testing.expectEqual(before_identified, mconn.identified);
                }
                if (resp.len != 0) {
                    const parsed = std.json.parseFromSlice(std.json.Value, a, resp, .{}) catch return error.FuzzResponseNotValidJson;
                    const obj = parsed.value.object;
                    try std.testing.expect(obj.get("result") != null or obj.get("error") != null);
                }
            }
        }
    }.run, .{});
}

const TestServer = @import("../testutil/server.zig").TestServer;
const ws_client = @import("../testutil/ws_client.zig");

/// A client and a Klippy simulator that withholds replies on demand.
const StopTest = struct {
    ts: *TestServer,
    client: *ws_client.WsTestConn,

    fn init() !StopTest {
        const ts = try TestServer.init(std.testing.allocator);
        errdefer ts.stop();
        try ts.startKlippyBridge();
        return .{ .ts = ts, .client = try ws_client.connect(ts, std.testing.allocator) };
    }

    fn deinit(self: StopTest) void {
        self.client.close();
        self.ts.stop();
    }

    fn send(self: StopTest, id: usize, method: []const u8, params: []const u8) !void {
        var buf: [256]u8 = undefined;
        try self.client.sendFrame(.text, try std.mem.print(&buf, "{{\"jsonrpc\":\"2.0\",\"method\":\"{s}\",\"params\":{s},\"id\":{d}}}", .{ method, params, id }));
    }

    fn sendScript(self: StopTest, id: usize) !void {
        var buf: [32]u8 = undefined;
        try self.send(id, "printer.gcode.script", try std.mem.print(&buf, "{{\"script\":\"G{d}\"}}", .{id}));
    }

    /// Read until the reply to `id` and check that it contains `expected`.
    fn expectReply(self: StopTest, id: usize, expected: []const u8) !void {
        return self.expectReplies(id, &.{expected});
    }

    /// The same for the ids from `first`, whose replies may come in any order.
    fn expectReplies(self: StopTest, first: usize, expected: []const []const u8) !void {
        var missing = expected.len;
        self.client.read_deadline = .fromNow(self.ts.io, .{ .raw = .fromSeconds(5), .clock = .awake });
        defer self.client.read_deadline = null;
        while (true) {
            const frame = try self.client.readFrame();
            defer std.testing.allocator.free(frame.data);
            if (frame.opcode != .text) continue;
            const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, frame.data, .{});
            defer parsed.deinit();
            const got = parsed.value.object.get("id") orelse continue;
            if (got != .integer or got.integer < first or got.integer >= first + expected.len) continue;
            errdefer std.debug.print("reply: {s}\n", .{frame.data});
            try std.testing.expect(std.mem.find(u8, frame.data, expected[@intCast(got.integer - @as(i64, @intCast(first)))]) != null);
            missing -= 1;
            if (missing == 0) return;
        }
    }

    fn expectReceived(self: StopTest, index: usize, expected: []const u8) !void {
        try self.ts.klippy_sim.?.waitReceived(index + 1);
        try std.testing.expectEqualStrings(expected, self.ts.klippy_sim.?.receivedAt(index));
    }
};

test "an emergency stop reaches Klippy while a script of the same connection is pending" {
    const t = try StopTest.init();
    defer t.deinit();
    const sim = t.ts.klippy_sim.?;
    sim.hold_scripts.store(true, .release);
    try t.sendScript(1);
    try t.expectReceived(0, "gcode/script G1");
    try t.send(2, jsonrpc.stop_method, "{}");
    try t.expectReceived(1, "emergency_stop");
    try t.expectReply(2, "\"result\":\"ok\"");
    // The script still waits, and replies match by id.
    try sim.release();
    try t.expectReply(1, "\"result\":\"ok\"");
}

test "an emergency stop inside a batch goes ahead of the batch and of pending scripts" {
    const t = try StopTest.init();
    defer t.deinit();
    const sim = t.ts.klippy_sim.?;
    sim.hold_scripts.store(true, .release);
    try t.sendScript(1);
    try t.expectReceived(0, "gcode/script G1");
    try t.client.sendFrame(.text,
        \\[{"jsonrpc":"2.0","method":"printer.gcode.script","params":{"script":"G2"},"id":2},{"jsonrpc":"2.0","method":"printer.emergency_stop","id":3}]
    );
    try t.expectReceived(1, "emergency_stop");
    try t.expectReceived(2, "gcode/script G2");
    try sim.release();
    // The two replies may come in either order.
    var batch: ?[]u8 = null;
    defer if (batch) |data| std.testing.allocator.free(data);
    t.client.read_deadline = .fromNow(t.ts.io, .{ .raw = .fromSeconds(5), .clock = .awake });
    while (batch == null) {
        const frame = try t.client.readFrame();
        if (frame.data[0] == '[') batch = frame.data else std.testing.allocator.free(frame.data);
    }
    try std.testing.expectEqualStrings("[{\"jsonrpc\":\"2.0\",\"result\":\"ok\",\"id\":2},{\"jsonrpc\":\"2.0\",\"result\":\"ok\",\"id\":3}]", batch.?);
    try std.testing.expectEqual(3, sim.received.items.len);
}

test "an emergency stop reaches Klippy while it starts up" {
    const ts = try TestServer.init(std.testing.allocator);
    defer ts.stop();
    var path_buf: [64]u8 = undefined;
    const sim = try @import("../testutil/klippy_sim.zig").KlippySim.init(std.testing.allocator, try @import("../testutil/tmp_path.zig").path(&path_buf, &ts.tmp, "klippy.sock"));
    ts.klippy_sim = sim;
    sim.startup_polls = std.math.maxInt(u32);
    try sim.start();
    ts.app.klippy_ctx.uds_path = sim.socket_path;
    try ts.app.klippy_ctx.start();
    try sim.waitPolled();
    const body = try ts.postJson(std.testing.allocator, "/printer/emergency_stop", "{}");
    defer std.testing.allocator.free(body);
    try std.testing.expectEqualStrings("{\"result\":\"ok\"}", body);
    try sim.waitReceived(1);
    try std.testing.expectEqualStrings("emergency_stop", sim.receivedAt(0));
}

test "at the memory limit over all connections each keeps one request running and one waiting" {
    const t = try StopTest.init();
    defer t.deinit();
    const sim = t.ts.klippy_sim.?;
    const others = Connections.max_request_bytes + 1;
    _ = t.ts.conns.request_bytes.fetchAdd(others, .monotonic);
    sim.hold_scripts.store(true, .release);
    for (0..3) |i| try t.sendScript(i);
    try t.expectReply(2, "\"code\":429");
    try t.send(3, jsonrpc.stop_method, "{}");
    try t.expectReceived(0, "gcode/script G0");
    try t.expectReceived(1, "emergency_stop");
    try t.expectReply(3, "\"result\":\"ok\"");
    try sim.release();
    try t.expectReply(1, "\"result\":\"ok\"");
    try t.expectReceived(2, "gcode/script G1");
    _ = t.ts.conns.request_bytes.fetchSub(others, .monotonic);
    for (4..6) |i| try t.sendScript(i);
    try t.expectReplies(4, &.{ "\"result\":\"ok\"", "\"result\":\"ok\"" });
}

test "an emergency stop that waits for a login has room behind a full queue" {
    var f: Fixture = undefined;
    try initFixture(&f, std.testing.allocator);
    defer deinitFixture(&f);
    var requests: Requests = .{ .srv = &f.srv, .conn = undefined, .tasks = 1, .turn_held = true };
    const stop_text = "{\"jsonrpc\":\"2.0\",\"method\":\"printer.emergency_stop\",\"id\":1}";
    const large: *Message = try .parse(std.testing.allocator, "1");
    large.size = Requests.max_queued_bytes + 1;
    try std.testing.expect(requests.enqueue(large));
    const refused: *Message = try .parse(std.testing.allocator, "2");
    defer refused.destroy();
    try std.testing.expect(!requests.enqueue(refused));
    const stop: *Message = try .parse(std.testing.allocator, stop_text);
    try std.testing.expect(requests.enqueue(stop));
    // Stops have a limit too.
    const huge: *Message = try .parse(std.testing.allocator, stop_text);
    defer huge.destroy();
    huge.size = Requests.reserved_stop_bytes;
    try std.testing.expect(!requests.enqueue(huge));
    try std.testing.expectEqual(stop, requests.pop().?);
    try std.testing.expectEqual(large, requests.pop().?);
    try std.testing.expectEqual(0, requests.queued_bytes + requests.reserved_bytes);
    for ([_]*Message{ stop, large }) |message| {
        requests.release(message.size);
        message.destroy();
    }
    try std.testing.expectEqual(0, f.conns.request_bytes.load(.monotonic));
}

test "a request that ends before its task has been started completely" {
    var f: Fixture = undefined;
    try initFixture(&f, std.testing.allocator);
    defer deinitFixture(&f);
    const Slow = struct {
        var replied: Io.Event = undefined;
        var fails: bool = undefined;

        fn write(_: *anyopaque, _: []const u8) anyerror!void {
            replied.set(std.testing.io);
        }

        /// Return after the request has sent its reply and freed its message.
        fn groupConcurrent(userdata: ?*anyopaque, group: *Io.Group, context: []const u8, alignment: std.mem.Alignment, start: *const fn (*const anyopaque) void) Io.ConcurrentError!void {
            if (fails) return error.ConcurrencyUnavailable;
            try std.testing.io.vtable.groupConcurrent(userdata, group, context, alignment, start);
            replied.waitUncancelable(std.testing.io);
            std.testing.io.sleep(.fromMilliseconds(20), .awake) catch {};
        }
    };
    var vtable = std.testing.io.vtable.*;
    vtable.groupConcurrent = Slow.groupConcurrent;
    f.srv.io = .{ .userdata = std.testing.io.userdata, .vtable = &vtable };
    const conn = try f.conns.add(f.srv.io, false);
    var context: u8 = 0;
    f.conns.attachWriter(f.srv.io, conn, &context, Slow.write);
    var requests: Requests = .{ .srv = &f.srv, .conn = conn };
    for ([_]bool{ false, true, false }) |fails| {
        Slow.replied = .unset;
        Slow.fails = fails;
        const message: *Message = try .parse(std.testing.allocator, "{\"jsonrpc\":\"2.0\",\"method\":\"server.info\",\"id\":1}");
        try std.testing.expectEqual(!fails, requests.enqueue(message));
        // It was not taken over.
        if (fails) message.destroy();
        try requests.waitIdle(.{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } });
        try std.testing.expectEqual(0, requests.queued_bytes + requests.running_bytes + f.conns.request_bytes.load(.monotonic));
        try std.testing.expect(requests.free());
    }
    requests.finish();
}

test "a full request queue refuses requests but not stops or pings" {
    const t = try StopTest.init();
    defer t.deinit();
    const sim = t.ts.klippy_sim.?;
    sim.hold_scripts.store(true, .release);
    for (0..Requests.max_tasks) |i| {
        try t.sendScript(i);
        try sim.waitReceived(i + 1);
    }
    const large = try std.testing.allocator.alloc(u8, Requests.max_queued_bytes / 4);
    defer std.testing.allocator.free(large);
    @memset(large, ' ');
    const first_queued = Requests.max_tasks;
    for (first_queued..first_queued + 5) |id| {
        const request = try std.testing.allocator.print("{{\"jsonrpc\":\"2.0\",\"method\":\"printer.gcode.script\",\"params\":{{\"script\":\"G{s}\"}},\"id\":{d}}}", .{ large, id });
        defer std.testing.allocator.free(request);
        try t.client.sendFrame(.text, request);
    }
    try t.expectReply(first_queued + 4, "\"code\":429");
    try t.client.sendFrame(.ping, "x");
    while (true) {
        t.client.read_deadline = .fromNow(t.ts.io, .{ .raw = .fromSeconds(5), .clock = .awake });
        const frame = try t.client.readFrame();
        defer std.testing.allocator.free(frame.data);
        if (frame.opcode == .pong) break;
    }
    // More stops than may wait for an answer.
    sim.hold_stops.store(true, .release);
    for (0..Requests.max_stops + 2) |i| {
        try t.send(1000 + i, jsonrpc.stop_method, "{}");
        try t.expectReceived(Requests.max_tasks + i, "emergency_stop");
    }
    try t.expectReply(1000 + Requests.max_stops, "\"result\":\"ok\"");
    try sim.release();
    try t.expectReply(first_queued, "\"result\":\"ok\"");
    // A task ends after its reply is sent.
    const deadline: Io.Clock.Timestamp = .fromNow(t.ts.io, .{ .raw = .fromSeconds(5), .clock = .awake });
    while (t.ts.conns.extra_tasks.load(.monotonic) != 0) {
        try std.testing.expect(deadline.compare(.gt, .now(t.ts.io, .awake)));
        try t.ts.io.sleep(.fromMilliseconds(1), .awake);
    }
}

test "large requests of one connection run one at a time, and a stop passes them" {
    const t = try StopTest.init();
    defer t.deinit();
    const sim = t.ts.klippy_sim.?;
    sim.hold_scripts.store(true, .release);
    const large = try std.testing.allocator.alloc(u8, Requests.max_running_bytes * 3 / 8);
    defer std.testing.allocator.free(large);
    @memset(large, ' ');
    for (0..2) |id| {
        const request = try std.testing.allocator.print("{{\"jsonrpc\":\"2.0\",\"method\":\"printer.gcode.script\",\"params\":{{\"script\":\"L{s}\"}},\"id\":{d}}}", .{ large, id });
        defer std.testing.allocator.free(request);
        try t.client.sendFrame(.text, request);
    }
    try sim.waitReceived(1);
    try t.send(2, jsonrpc.stop_method, "{}");
    try t.expectReceived(1, "emergency_stop");
    try sim.release();
    try sim.waitReceived(3);
    try t.expectReply(1, "\"result\":\"ok\"");
}

test "an emergency stop that has arrived runs after a pong cannot be sent" {
    const Stops = struct {
        count: usize = 0,

        fn handle(ctx: *anyopaque, _: std.json.Value, _: std.mem.Allocator) anyerror!std.json.Value {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.count += 1;
            return .{ .string = "ok" };
        }
    };
    var f: Fixture = undefined;
    try initFixture(&f, std.testing.allocator);
    defer deinitFixture(&f);
    var stops: Stops = .{};
    try f.dispatcher.registerEntry(jsonrpc.stop_method, .{ .ctx = &stops, .handler = Stops.handle, .off_core = true });
    const conn = try f.conns.add(f.io(), false);
    defer f.conns.remove(f.io(), conn);
    const request = "{\"jsonrpc\":\"2.0\",\"method\":\"printer.emergency_stop\",\"id\":1}";
    // A ping, a frame that is not JSON and the stop, with a mask of zeros.
    const wire = "\x89\x81\x00\x00\x00\x00p" ++ "\x81\x81\x00\x00\x00\x00{" ++ "\x81" ++ [_]u8{0x80 | request.len} ++ "\x00\x00\x00\x00" ++ request;
    var source: Io.Reader = .fixed(wire);
    var buffer: [256]u8 = undefined;
    var input = source.limited(.unlimited, &buffer);
    var output: Io.Writer = .failing;
    var ws: std.http.Server.WebSocket = .{ .key = "", .input = &input.interface, .output = &output };
    serveSession(&f.srv, .{ .websocket = &ws }, conn);
    try std.testing.expectEqual(1, stops.count);
}

test "an emergency stop is sent while Klippy has the most requests it may have" {
    const t = try StopTest.init();
    defer t.deinit();
    const klippy = t.ts.app.klippy_ctx;
    var waiters: [klippy_connection.max_pending_requests + 16]klippy_connection.Waiter = @splat(.{});
    const first = 1_000_000;
    for ([_]usize{ klippy_connection.max_pending_requests, waiters.len }, 0..) |count, round| {
        {
            klippy.pending_mutex.lockUncancelable(t.ts.io);
            defer klippy.pending_mutex.unlock(t.ts.io);
            for (waiters[0..count], 0..) |*waiter, i| try klippy.pending.put(klippy.gpa, first + i, waiter);
        }
        defer {
            klippy.pending_mutex.lockUncancelable(t.ts.io);
            defer klippy.pending_mutex.unlock(t.ts.io);
            for (0..count) |i| _ = klippy.pending.remove(first + i);
        }
        try t.send(2 * round, "printer.info", "{}");
        try t.expectReply(2 * round, "\"error\"");
        try t.send(2 * round + 1, jsonrpc.stop_method, "{}");
        try t.expectReceived(round, "emergency_stop");
        try t.expectReply(2 * round + 1, "\"result\":\"ok\"");
    }
}

test "a stalled client holds up neither Core nor an emergency stop from a button" {
    const t = try StopTest.init();
    defer t.deinit();
    const io = t.ts.io;
    const id = try t.client.call(std.testing.allocator, websocket_id_method, null);
    defer std.testing.allocator.free(id);
    const own_id = t.ts.conns.list.items[0].id;
    const stalled = try ws_client.connect(t.ts, std.testing.allocator);
    defer stalled.close();
    const stalled_id = try stalled.call(std.testing.allocator, websocket_id_method, null);
    defer std.testing.allocator.free(stalled_id);
    const target = t.ts.conns.list.items[1];

    const Task = struct {
        ts: *TestServer,
        exclude: u64,
        frame: []const u8,
        done: Io.Event = .unset,

        /// A broadcast and then a stop, both with Core held like a GPIO button.
        fn run(self: *@This()) !void {
            var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer arena.deinit();
            {
                self.ts.app.core.lock(self.ts.io);
                defer self.ts.app.core.unlock(self.ts.io);
                try self.ts.conns.broadcast(self.ts.io, arena.allocator(), .{ .frame = self.frame }, self.exclude);
                _ = try printer.handleEmergencyStop(self.ts.app.printer_ctx, .null, arena.allocator());
            }
            self.done.set(self.ts.io);
        }
    };
    // More than the socket buffers of both ends hold.
    const frame = try std.testing.allocator.alloc(u8, 32 * 1024 * 1024);
    defer std.testing.allocator.free(frame);
    @memset(frame, ' ');
    var button: Task = .{ .ts = t.ts, .exclude = own_id, .frame = frame };
    var task = try io.concurrent(Task.run, .{&button});
    defer task.await(io) catch {};
    // Less than the time after which a stalled client is disconnected.
    try button.done.waitTimeout(io, .{ .duration = .{ .raw = .fromSeconds(3), .clock = .awake } });
    try t.expectReceived(0, "emergency_stop");
    try std.testing.expect(target.outbox.behind(io));

    try t.send(1, jsonrpc.stop_method, "{}");
    try t.expectReceived(1, "emergency_stop");
    try t.expectReply(1, "\"result\":\"ok\"");
    const body = try t.ts.postJson(std.testing.allocator, "/printer/emergency_stop", "{}");
    defer std.testing.allocator.free(body);
    try std.testing.expectEqualStrings("{\"result\":\"ok\"}", body);
}

test "scripts sent in quick succession reach Klippy in order" {
    const t = try StopTest.init();
    defer t.deinit();
    const count = 150;
    for (0..count) |i| {
        try t.sendScript(i);
        // Requests that overlap must not change the order.
        if (i % 3 == 0) try t.send(1000 + i, "printer.objects.query", "{\"objects\":{}}");
        if (i % 5 == 0) try t.send(2000 + i, "machine.update.status", "{}");
    }
    var buf: [32]u8 = undefined;
    for (0..count) |i| try t.expectReceived(i, try std.mem.print(&buf, "gcode/script G{d}", .{i}));
}

test "off-Core handlers that may be overtaken only read" {
    const ts = try TestServer.init(std.testing.allocator);
    defer ts.stop();
    // Every other one keeps the turn until its effect has started.
    const overtaken = [_][]const u8{ "machine.peripherals.", "machine.update.status" };
    var methods_it = ts.app.dispatcher.methods.iterator();
    next: while (methods_it.next()) |method| {
        if (!method.value_ptr.off_core or method.value_ptr.keeps_turn) continue;
        for (overtaken) |prefix| if (std.mem.startsWith(u8, method.key_ptr.*, prefix)) continue :next;
        // The session runs a login itself, and keeps the turn.
        if (std.mem.eql(u8, method.key_ptr.*, login_method) or std.mem.eql(u8, method.key_ptr.*, jsonrpc.stop_method)) continue;
        std.debug.print("{s} may be overtaken\n", .{method.key_ptr.*});
        return error.TestUnexpectedResult;
    }
}

test "a file change waits for the ones its connection sent before it" {
    const t = try StopTest.init();
    defer t.deinit();
    const io = t.ts.io;
    const files = t.ts.app.file_ctx;
    try t.ts.tmp.dir.createDirPath(io, "gcodes");
    try t.ts.tmp.dir.writeFile(io, .{ .sub_path = "gcodes/a.gcode", .data = "G28\n" });
    // Another client's change is running.
    files.changes.wait(io, files.changes.enter(io));
    {
        defer files.changes.leave(io);
        try t.send(1, "server.files.copy", "{\"source\":\"gcodes/a.gcode\",\"dest\":\"gcodes/b.gcode\"}");
        try t.send(2, "server.files.delete_file", "{\"path\":\"gcodes/b.gcode\"}");
        // Other requests do not wait for them.
        try t.send(3, "server.job_queue.status", "{}");
        try t.expectReply(3, "\"result\"");
    }
    try t.expectReplies(1, &.{ "create_file", "delete_file" });
    try std.testing.expectError(error.FileNotFound, t.ts.tmp.dir.statFile(io, "gcodes/b.gcode", .{}));
}

test "a request that reads files sees the changes its connection sent before it" {
    const t = try StopTest.init();
    defer t.deinit();
    const io = t.ts.io;
    const files = t.ts.app.file_ctx;
    try t.ts.tmp.dir.createDirPath(io, "gcodes");
    for ([_]bool{ false, true }) |busy| {
        if (busy) files.changes.wait(io, files.changes.enter(io));
        {
            defer if (busy) files.changes.leave(io);
            try t.send(1, "server.files.post_directory", "{\"path\":\"gcodes/new\"}");
            try t.send(2, "server.files.get_directory", "{\"path\":\"gcodes/new\"}");
            try t.send(3, "server.files.delete_directory", "{\"path\":\"gcodes/new\"}");
            try t.send(4, "server.files.get_directory", "{\"path\":\"gcodes/new\"}");
            try t.send(5, "server.job_queue.status", "{}");
            if (busy) try t.expectReply(5, "\"result\"");
        }
        if (busy) {
            try t.expectReplies(1, &.{ "create_dir", "\"dirs\"", "delete_dir", "\"error\"" });
        } else try t.expectReplies(1, &.{ "create_dir", "\"dirs\"", "delete_dir", "\"error\"", "\"result\"" });
    }
}

test "a change of identity applies to the messages sent right after it" {
    const ts = try TestServer.init(std.testing.allocator);
    defer ts.stop();
    const user = try ts.postJson(std.testing.allocator, "/access/user", "{\"username\":\"ann\",\"password\":\"a long password\"}");
    defer std.testing.allocator.free(user);
    // Without a trusted address, the connection starts unauthenticated.
    try ts.app.auth_ctx.setTrustedClients("192.0.2.1");
    const t: StopTest = .{ .ts = ts, .client = try ws_client.connect(ts, std.testing.allocator) };
    defer t.client.close();
    try t.send(1, "server.job_queue.status", "{}");
    try t.send(2, login_method, "{\"username\":\"ann\",\"password\":\"a long password\"}");
    try t.send(3, websocket_id_method, "{}");
    try t.send(4, "server.job_queue.status", "{}");
    try t.send(5, jsonrpc.stop_method, "{}");
    try t.send(6, "access.logout", "{}");
    try t.send(7, websocket_id_method, "{}");
    try t.send(8, "server.job_queue.status", "{}");
    try t.expectReplies(1, &.{ "Unauthorized", "\"token\"", "websocket_id", "queue_state", "Klippy Host not connected", "\"result\"", "Unauthorized", "Unauthorized" });
}

test "an emergency stop waits only for the changes of identity sent before it" {
    var f: Fixture = undefined;
    try initFixture(&f, std.testing.allocator);
    defer deinitFixture(&f);
    const conn = try f.conns.add(f.io(), true);
    defer f.conns.remove(f.io(), conn);
    // A task holds the turn, so messages stay queued.
    var requests: Requests = .{ .srv = &f.srv, .conn = conn, .turn_held = true, .tasks = 1 };
    for ([_][]const u8{
        "{\"method\":\"printer.gcode.script\"}",
        "{\"method\":\"access.login\"}",
        "[{\"method\":\"printer.gcode.script\"}]",
        "{\"method\":\"printer.emergency_stop\"}",
        "[{\"method\":\"printer.emergency_stop\"}]",
    }) |sent| requests.start(try Message.parse(std.testing.allocator, sent));
    for ([_]bool{ false, false, true, true, false }) |is_stop| {
        const message = requests.pop().?;
        defer message.destroy();
        try std.testing.expectEqual(is_stop, anyItem(message.root, jsonrpc.isStop));
    }
    try std.testing.expectEqual(null, requests.pop());
    try std.testing.expectEqual(0, requests.queued_bytes);
}

test "a connection that closes with requests in flight frees them once they end" {
    for ([_]bool{ false, true }) |bad_frame| {
        const t = try StopTest.init();
        defer t.ts.stop();
        const sim = t.ts.klippy_sim.?;
        sim.hold_scripts.store(true, .release);
        sim.hold_stops.store(true, .release);
        for (0..Requests.max_tasks + 4) |i| try t.sendScript(i);
        try sim.waitReceived(Requests.max_tasks);
        try t.send(100, jsonrpc.stop_method, "{}");
        try sim.waitReceived(Requests.max_tasks + 1);
        if (bad_frame) {
            // Not masked, so the session ends without waiting for replies.
            try t.client.writer.interface.writeAll(&.{ 0x81, 0 });
            try t.client.writer.interface.flush();
            t.client.read_deadline = .fromNow(t.ts.io, .{ .raw = .fromSeconds(5), .clock = .awake });
            while (t.client.readFrame()) |frame| std.testing.allocator.free(frame.data) else |err| try std.testing.expectEqual(error.EndOfStream, err);
        }
        t.client.close();
        // The queued scripts still run, as after a disconnect from Moonraker.
        try sim.release();
        try sim.waitReceived(Requests.max_tasks + 5);
        const deadline: Io.Clock.Timestamp = .fromNow(t.ts.io, .{ .raw = .fromSeconds(5), .clock = .awake });
        while (t.ts.conns.count(t.ts.io) != 0) {
            try std.testing.expect(deadline.compare(.gt, .now(t.ts.io, .awake)));
            try t.ts.io.sleep(.fromMilliseconds(1), .awake);
        }
        try std.testing.expectEqual(0, t.ts.conns.request_bytes.load(.monotonic));
        try std.testing.expectEqual(0, t.ts.conns.extra_tasks.load(.monotonic));
    }
}

test "a task that ends its request leaves a message that is too large for now" {
    var f: Fixture = undefined;
    try initFixture(&f, std.testing.allocator);
    defer deinitFixture(&f);
    var requests: Requests = .{ .srv = &f.srv, .conn = undefined, .tasks = 2, .running_bytes = Requests.max_running_bytes / 2 };
    try std.testing.expect(f.conns.reserveTask());
    const text = try std.testing.allocator.alloc(u8, Requests.max_running_bytes / 2);
    defer std.testing.allocator.free(text);
    @memset(text, 'x');
    text[0] = '"';
    text[text.len - 1] = '"';
    const message: *Message = try .parse(std.testing.allocator, text);
    defer message.destroy();
    requests.queue.append(&message.node);
    requests.queued_bytes = message.size;
    f.conns.request_bytes.store(requests.running_bytes + message.size, .monotonic);

    var ending: Requests.Task = .{ .requests = &requests };
    requests.turn_held = true;
    try std.testing.expectEqual(null, requests.next(&ending));
    try std.testing.expect(!requests.turn_held);
    try std.testing.expectEqual(0, f.conns.extra_tasks.load(.monotonic));
    // The other task takes it once its own message is done.
    var last: Requests.Task = .{ .requests = &requests, .holds_turn = false, .size = requests.running_bytes };
    try std.testing.expectEqual(message, requests.next(&last));
    try std.testing.expectEqual(message.size, requests.running_bytes);
    try std.testing.expectEqual(message.size, f.conns.request_bytes.load(.monotonic));
    try std.testing.expectEqual(0, requests.queued_bytes);
}

test "server shutdown sends no more requests of a batch and keeps the Klippy socket" {
    const t = try StopTest.init();
    defer t.deinit();
    const sim = t.ts.klippy_sim.?;
    sim.hold_scripts.store(true, .release);
    try t.client.sendFrame(.text,
        \\[{"jsonrpc":"2.0","method":"printer.gcode.script","params":{"script":"G1"},"id":1},{"jsonrpc":"2.0","method":"printer.gcode.script","params":{"script":"G2"},"id":2}]
    );
    try sim.waitReceived(1);
    // Ends a shutdown that sent the second script and waits for its answer.
    var watchdog = try t.ts.io.concurrent(struct {
        fn run(s: *@TypeOf(sim.*)) !void {
            try s.waitReceived(2);
            try s.release();
        }
    }.run, .{sim});
    t.ts.serve_fut.cancel(t.ts.io);
    watchdog.cancel(t.ts.io) catch {};
    try std.testing.expectEqual(1, sim.received.items.len);
    // The socket to Klippy stays open, so its loss does not end the job first.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    _ = try t.ts.app.klippy_ctx.requestQuiet(klippy_connection.emergency_stop, .null, arena.allocator());
}

test "server shutdown closes a keep-alive connection whose request waits" {
    for ([_][]const u8{
        \\{"jsonrpc":"2.0","method":"printer.gcode.script","params":{"script":"G1"},"id":1}
        ,
        \\{"jsonrpc":"2.0","method":"server.extensions.request","params":{"agent":"a","method":"m"},"id":1}
        ,
    }, 0..) |body, case| {
        const t = try StopTest.init();
        defer t.deinit();
        const io = t.ts.io;
        t.ts.klippy_sim.?.hold_scripts.store(true, .release);
        try t.send(1, identify_method, "{\"client_name\":\"a\",\"version\":\"1\",\"type\":\"agent\",\"url\":\"u\"}");
        try t.expectReply(1, "connection_id");
        const address = try Io.net.IpAddress.parse("127.0.0.1", t.ts.port());
        const peer = try address.connect(io, .{ .mode = .stream });
        defer peer.close(io);
        var writer = peer.writer(io, &.{});
        try writer.interface.print("POST /server/jsonrpc HTTP/1.1\r\nHost: x\r\nContent-Type: application/json\r\nContent-Length: {d}\r\n\r\n{s}", .{ body.len, body });
        if (case == 0) try t.ts.klippy_sim.?.waitReceived(1) else while (true) {
            const frame = try t.client.readFrame();
            defer std.testing.allocator.free(frame.data);
            if (std.mem.find(u8, frame.data, "\"method\":\"m\"") != null) break;
        }
        var ended: Io.Event = .unset;
        var shutdown = try io.concurrent(struct {
            fn run(ts: *TestServer, done: *Io.Event) void {
                ts.serve_fut.cancel(ts.io);
                done.set(ts.io);
            }
        }.run, .{ t.ts, &ended });
        defer shutdown.await(io);
        // Lets a shutdown that waits for the next request end.
        defer peer.shutdown(io, .both) catch {};
        try ended.waitTimeout(io, .{ .duration = .{ .raw = .fromSeconds(10), .clock = .awake } });
    }
}

test "server shutdown cancels requests in flight" {
    const t = try StopTest.init();
    defer t.deinit();
    const sim = t.ts.klippy_sim.?;
    sim.hold_scripts.store(true, .release);
    sim.hold_stops.store(true, .release);
    for (0..Requests.max_tasks + 4) |i| try t.sendScript(i);
    try sim.waitReceived(Requests.max_tasks);
    try t.send(100, jsonrpc.stop_method, "{}");
    try sim.waitReceived(Requests.max_tasks + 1);
}

test "the limit on request tasks of all connections leaves each connection one" {
    const t = try StopTest.init();
    defer t.deinit();
    const sim = t.ts.klippy_sim.?;
    const conns = t.ts.conns;
    for (0..Connections.max_extra_tasks) |_| try std.testing.expect(conns.reserveTask());
    try std.testing.expect(!conns.reserveTask());
    try std.testing.expectEqual(Connections.max_extra_tasks, conns.extra_tasks.load(.monotonic));
    sim.hold_scripts.store(true, .release);
    for (0..2) |i| try t.sendScript(i);
    try sim.waitReceived(1);
    // Overtakes the second script, which would reach Klippy first if it ran.
    try t.send(2, jsonrpc.stop_method, "{}");
    try t.expectReceived(1, "emergency_stop");
    try sim.release();
    try t.expectReply(1, "\"result\":\"ok\"");
    try t.expectReceived(2, "gcode/script G1");
    try std.testing.expectEqual(Connections.max_extra_tasks, conns.extra_tasks.load(.monotonic));
    for (0..Connections.max_extra_tasks) |_| conns.releaseTask();
}

test "isImmediate treats dispatcher fallback methods as non-immediate" {
    const Dummy = struct {
        fn handle(_: *anyopaque, _: std.json.Value, _: std.mem.Allocator) anyerror!std.json.Value {
            return .{ .string = "ok" };
        }
        fn find(ctx: *anyopaque, method: []const u8) ?jsonrpc.Entry {
            if (!std.mem.eql(u8, method, "printer.gcode.firmware_restart")) return null;
            return .{ .ctx = ctx, .handler = handle, .off_core = true };
        }
    };
    var dummy: u8 = 0;
    var disp = jsonrpc.Dispatcher.init(std.testing.allocator);
    defer disp.deinit();
    disp.fallback = .{ .ctx = &dummy, .find = Dummy.find };
    var core = @import("../server/core.zig").Core.init();
    var conns = Connections.init(std.testing.allocator, &core);
    defer conns.list.deinit(std.testing.allocator);
    const srv: WsServer = .{ .io = std.testing.io, .dispatcher = &disp, .conns = &conns };

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const fallback_req = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"jsonrpc\":\"2.0\",\"method\":\"printer.gcode.firmware_restart\",\"id\":1}", .{});
    const unknown_req = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"jsonrpc\":\"2.0\",\"method\":\"no.such.method\",\"id\":2}", .{});
    const info_req = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"jsonrpc\":\"2.0\",\"method\":\"server.info\",\"id\":3}", .{});
    try std.testing.expect(!isImmediate(&srv, fallback_req));
    try std.testing.expect(isImmediate(&srv, unknown_req));
    try std.testing.expect(isImmediate(&srv, info_req));
}

test "fuzz websocket requests: every request with an id gets one reply" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            const t = try StopTest.init();
            defer t.deinit();
            const requests = [_][2][]const u8{
                .{ "server.info", "{}" },
                .{ "printer.gcode.script", "{\"script\":\"G1\"}" },
                .{ jsonrpc.stop_method, "{}" },
                .{ "printer.objects.query", "{\"objects\":{}}" },
                .{ "no.such.method", "{}" },
                .{ "server.job_queue.status", "[]" },
            };
            const count = 24;
            for (0..count) |id| {
                const request = requests[smith.valueRangeAtMostWithHash(u8, 0, requests.len - 1, 0)];
                try t.send(id, request[0], request[1]);
            }
            var answered: std.StaticBitSet(count) = .empty;
            t.client.read_deadline = .fromNow(t.ts.io, .{ .raw = .fromSeconds(5), .clock = .awake });
            while (answered.count() != count) {
                const frame = try t.client.readFrame();
                defer std.testing.allocator.free(frame.data);
                const parsed = try std.json.parseFromSlice(struct { id: ?usize = null }, std.testing.allocator, frame.data, .{ .ignore_unknown_fields = true });
                defer parsed.deinit();
                const id = parsed.value.id orelse continue;
                try std.testing.expect(!answered.isSet(id));
                answered.set(id);
            }
        }
    }.run, .{});
}
