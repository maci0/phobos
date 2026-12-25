//! Registry of active WebSocket connections.
//!
//! Each live WS connection gets a monotonic `u64` id (Moonraker's `sc.uid`),
//! handed out under the serialized `Core` so ids are globally ordered and
//! distinct across all connection tasks. The registry tracks the set of active
//! connections so the notification bus can fan out to every client.
//!
//! Thread-safety: all mutating and reading operations take the registry's own
//! `Io.Mutex`. Connection ids use `Core.nextSeq` under the Core lock so ids
//! share the one global monotonic sequence with the rest of the server.

const std = @import("std");
const Io = std.Io;
const Core = @import("core.zig").Core;
const jv = @import("../json/value.zig");
const outbox = @import("outbox.zig");
const Outbox = outbox.Outbox;

pub const max_subscription_objects = 1024;
pub const max_subscription_name_len = 256;

pub const Message = union(enum) {
    /// One complete frame for every client.
    frame: []const u8,
    /// A `notify_status_update` built for each client from its subscription.
    status: struct { objects: std.json.Value, eventtime: std.json.Value },
};

/// Identify metadata supplied by `server.connection.identify`. All fields are
/// owned by the connection record (duped into the registry allocator) so they
/// outlive the per-request arena the params were parsed in.
pub const ClientData = struct {
    name: []const u8 = "",
    version: []const u8 = "",
    type: []const u8 = "",
    url: []const u8 = "",
};

/// Receives the payload of each frame in tests, see `attachWriter`.
pub const WriteFn = *const fn (ctx: *anyopaque, bytes: []const u8) anyerror!void;

/// One active WebSocket connection.
pub const Connection = struct {
    /// Monotonic connection id (Moonraker `uid`). Stable for the connection's
    /// lifetime.
    id: u64,
    /// True once `server.connection.identify` has run for this connection.
    identified: bool = false,
    /// Identify metadata; the slices are owned by `Connections.alloc`.
    client: ClientData = .{},
    /// Authenticated user (Moonraker `user_info`), owned by `Connections.alloc`.
    /// The serve loop replaces this under the registry mutex; revocation reads
    /// it under that mutex and retains the string until the serve loop frees it.
    user: ?[]const u8 = null,
    /// The upgrade request failed authentication: `auth_required` methods are
    /// refused until identify supplies credentials. Broadcast reads atomically.
    need_auth: std.atomic.Value(bool) = .init(false),
    /// Client address, borrowed from the transport for the session.
    remote_ip: ?[]const u8 = null,
    /// Every frame to the client goes through it.
    outbox: Outbox,
    /// Status subscriptions: object names map to null (all fields) or a field
    /// array. Empty means unsubscribed. Keys and values use Connections.alloc
    /// and are guarded by the registry mutex.
    subs: std.json.ObjectMap = .empty,
    /// Guarded by the registry mutex, like `held`.
    updates: Updates = .sent,
    /// Monotonic generation bumped on every `dropUpdates` so stale/invalid
    /// subscribe requests cannot release updates held for a newer subscribe.
    sub_gen: u64 = 0,
    /// Status frames for after the subscribe reply, owned by `Connections.alloc`.
    held: std.ArrayList([]const u8) = .empty,
    /// `pin` calls without `unpin`. Guarded by the registry mutex.
    refs: u32 = 0,
    /// Set by `remove` when a connection is unlinked while `refs > 0`; the last
    /// `unpin` frees it.
    pending_free: bool = false,
};

/// What becomes of a connection's status updates around a subscribe request.
/// Klippy reports a change once, so a client must not apply the values of the
/// subscribe reply after an update that is newer.
const Updates = enum {
    sent,
    /// Until Klippy answers. The answer has these values too.
    dropped,
    /// Until the reply is sent.
    held,
};

/// An open `/klippysocket` session. Its task owns it and the sockets; the
/// registry mutex guards the fields while it is registered.
pub const Bridge = struct {
    node: std.DoublyLinkedList.Node = .{},
    client: Io.net.Stream,
    /// The bridge's own connection to Klippy, once open.
    klippy: ?Io.net.Stream = null,
    /// Owned by `Connections.alloc`.
    user: ?[]const u8 = null,
    revoked: bool = false,
};

pub const Connections = struct {
    alloc: std.mem.Allocator,
    core: *Core,
    mutex: Io.Mutex = .init,
    /// Pointer-stable storage: each Connection is heap-allocated so handlers can
    /// hold a `*Connection` while the list mutates underneath them.
    list: std.ArrayList(*Connection) = .empty,
    bridges: std.DoublyLinkedList = .{},
    /// Request tasks of all connections, not counting one for each connection.
    extra_tasks: std.atomic.Value(u32) = .init(0),

    outboxes: outbox.Shared,

    /// Memory of the requests that all connections have pending.
    request_bytes: std.atomic.Value(usize) = .init(0),

    pub const max_extra_tasks = 64;

    /// Above this, a connection may have one request running and one waiting.
    /// Mainsail 2.20 and Fluidd 1.39 each have up to 16 requests pending while
    /// they load, about 32 KiB.
    pub const max_request_bytes = 2 * 1024 * 1024;

    /// Whether `size` more is within the limit. Requests that arrive at the same
    /// time on other connections may exceed it together.
    pub fn requestFits(self: *const Connections, size: usize) bool {
        return self.request_bytes.load(.monotonic) +| size <= max_request_bytes;
    }

    /// Reserve a request task for a connection that already runs one.
    pub fn reserveTask(self: *Connections) bool {
        if (self.extra_tasks.fetchAdd(1, .monotonic) < max_extra_tasks) return true;
        self.releaseTask();
        return false;
    }

    pub fn releaseTask(self: *Connections) void {
        _ = self.extra_tasks.fetchSub(1, .monotonic);
    }

    pub fn init(alloc: std.mem.Allocator, core: *Core) Connections {
        return .{ .alloc = alloc, .core = core, .outboxes = .{ .alloc = alloc } };
    }

    pub fn deinit(self: *Connections, io: Io) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        for (self.list.items) |c| self.freeConn(c);
        self.list.deinit(self.alloc);
    }

    fn freeConn(self: *Connections, c: *Connection) void {
        c.outbox.deinit();
        self.dropHeld(c);
        self.alloc.free(c.client.name);
        self.alloc.free(c.client.version);
        self.alloc.free(c.client.type);
        self.alloc.free(c.client.url);
        if (c.user) |u| self.alloc.free(u);
        jv.free(self.alloc, .{ .object = c.subs });
        self.alloc.destroy(c);
    }

    /// For tests: hand the payload of each frame to `write_fn` instead of a socket.
    pub fn attachWriter(_: *Connections, io: Io, conn: *Connection, ctx: *anyopaque, comptime write_fn: WriteFn) void {
        conn.outbox.attach(io, .{
            .context = ctx,
            .write = struct {
                fn whole(context: *anyopaque, parts: *const [2][]const u8, _: bool) anyerror!usize {
                    try write_fn(context, parts[1]);
                    return parts[0].len + parts[1].len;
                }
            }.whole,
            .shutdown = struct {
                fn none(_: *anyopaque) void {}
            }.none,
        });
    }

    /// Send `message` to every authenticated connection but `exclude`, without
    /// waiting for any client. `alloc` is the caller's per-broadcast arena.
    /// Allocation failure returns `error.OutOfMemory` before any frame is sent.
    pub fn broadcast(self: *Connections, io: Io, alloc: std.mem.Allocator, message: Message, exclude: ?u64) error{OutOfMemory}!void {
        const Target = struct { conn: *Connection, frame: []const u8 };
        var targets: std.ArrayList(Target) = .empty;
        // Clients whose subscriptions select the same fields share one frame.
        const StatusGroup = struct { selected: std.json.ObjectMap, frame: []const u8 };
        var status_groups: std.ArrayList(StatusGroup) = .empty;

        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        try targets.ensureTotalCapacity(alloc, self.list.items.len);
        for (self.list.items) |conn| {
            if (exclude == conn.id) continue;
            if (conn.need_auth.load(.acquire)) continue;
            const frame = switch (message) {
                .frame => |frame| frame,
                .status => |s| frame: {
                    if (conn.updates == .dropped) continue;
                    const selected = (try filterStatus(alloc, conn.subs, s.objects, false)).object;
                    if (selected.count() == 0) continue;
                    for (status_groups.items) |group| if (sameSelection(group.selected, selected)) break :frame group.frame;
                    const frame = try std.json.Stringify.valueAlloc(alloc, .{
                        .jsonrpc = "2.0",
                        .method = @import("notify.zig").names.status_update,
                        .params = .{ jv.StringifyValue{ .value = .{ .object = selected } }, jv.StringifyValue{ .value = s.eventtime } },
                    }, .{});
                    try status_groups.append(alloc, .{ .selected = selected, .frame = frame });
                    break :frame frame;
                },
            };
            if (message == .status and conn.updates == .held) {
                self.holdFrame(conn, frame) catch |err| conn.outbox.abort(io, err);
                continue;
            }
            targets.appendAssumeCapacity(.{ .conn = conn, .frame = frame });
        }
        // A lost client is logged once by its outbox.
        for (targets.items) |target| target.conn.outbox.send(io, .text, target.frame, .queue) catch {};
    }

    /// Replace one connection's complete subscription. Invalid input or an
    /// allocation failure leaves the previous subscription intact.
    pub fn replaceSubscriptions(self: *Connections, io: Io, conn: *Connection, objects: std.json.Value) !void {
        if (objects != .object or objects.object.count() > max_subscription_objects) return error.InvalidParams;
        var it = objects.object.iterator();
        while (it.next()) |entry| {
            if (entry.key_ptr.len > max_subscription_name_len) return error.InvalidParams;
            switch (entry.value_ptr.*) {
                .null => {},
                .array => |fields| {
                    if (fields.items.len > max_subscription_objects) return error.InvalidParams;
                    for (fields.items) |field| {
                        if (field != .string or field.string.len > max_subscription_name_len) return error.InvalidParams;
                    }
                },
                else => return error.InvalidParams,
            }
        }
        const replacement = try jv.deepCopy(self.alloc, objects);
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        jv.free(self.alloc, .{ .object = conn.subs });
        conn.subs = replacement.object;
    }

    /// Drop the subscription of `conn`, or of every connection when null.
    pub fn clearSubscriptions(self: *Connections, io: Io, conn: ?*Connection) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        for (self.list.items) |c| if (conn == null or conn == c) {
            jv.free(self.alloc, .{ .object = c.subs });
            c.subs = .empty;
            self.dropHeld(c);
            c.updates = .sent;
        };
    }

    /// Updates one client may miss before its subscribe reply is sent.
    const max_held = 64;

    /// Caller holds the mutex.
    fn holdFrame(self: *Connections, conn: *Connection, frame: []const u8) error{ OutOfMemory, TooFarBehind }!void {
        if (conn.held.items.len == max_held) return error.TooFarBehind;
        try conn.held.ensureUnusedCapacity(self.alloc, 1);
        conn.held.appendAssumeCapacity(try self.alloc.dupe(u8, frame));
    }

    /// Caller holds the mutex.
    fn dropHeld(self: *Connections, conn: *Connection) void {
        for (conn.held.items) |frame| self.alloc.free(frame);
        conn.held.clearAndFree(self.alloc);
    }

    /// Send `conn` no status update until `holdUpdates` and `releaseUpdates`.
    pub fn dropUpdates(self: *Connections, io: Io, conn: *Connection) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.dropHeld(conn);
        conn.updates = .dropped;
        conn.sub_gen +%= 1;
    }

    pub fn subscribeGen(self: *Connections, io: Io, conn: *Connection) u64 {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        return conn.sub_gen;
    }

    /// Release held updates only if `gen` still matches the latest `dropUpdates`.
    pub fn releaseUpdatesFor(self: *Connections, io: Io, conn: *Connection, gen: u64) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (conn.sub_gen != gen or conn.updates != .held) return;
        conn.updates = .sent;
        for (conn.held.items) |frame| conn.outbox.send(io, .text, frame, .queue) catch break;
        self.dropHeld(conn);
    }

    /// Klippy has answered the subscribe request of connection `id`: keep the
    /// updates that follow.
    pub fn holdUpdates(self: *Connections, io: Io, id: u64) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        for (self.list.items) |conn| if (conn.id == id and conn.updates == .dropped) {
            conn.updates = .held;
        };
    }

    /// The reply is sent: send the updates kept for `conn`, and every later one.
    /// Of overlapping subscribe requests the first reply after the last answer counts.
    pub fn releaseUpdates(self: *Connections, io: Io, conn: *Connection) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (conn.updates != .held) return;
        conn.updates = .sent;
        for (conn.held.items) |frame| conn.outbox.send(io, .text, frame, .queue) catch break;
        self.dropHeld(conn);
    }

    /// Append owned object names from all live connections to an aggregate.
    pub fn appendSubscriptionObjects(self: *Connections, io: Io, alloc: std.mem.Allocator, objects: *std.json.ObjectMap) !void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        for (self.list.items) |conn| {
            for (conn.subs.keys()) |name| {
                if (!objects.contains(name)) {
                    const owned = try alloc.dupe(u8, name);
                    errdefer alloc.free(owned);
                    try objects.put(alloc, owned, .null);
                }
            }
        }
    }

    /// Create a connection while acquiring Core for its globally ordered id.
    pub fn add(self: *Connections, io: Io, need_auth: bool) !*Connection {
        self.core.lock(io);
        defer self.core.unlock(io);
        return self.addLocked(io, need_auth);
    }

    /// Create and register a fresh connection with a globally ordered id. Returns a
    /// pointer-stable `*Connection` the caller (and handlers) can retain until
    /// `remove`. Thread-safe.
    /// Caller holds Core, including authentication and identity setup.
    pub fn addLocked(self: *Connections, io: Io, need_auth: bool) !*Connection {
        const id = self.core.nextSeq();
        const c = try self.alloc.create(Connection);
        errdefer self.alloc.destroy(c);
        c.* = .{ .id = id, .need_auth = .init(need_auth), .outbox = .{ .shared = &self.outboxes, .id = id } };

        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        try self.list.append(self.alloc, c);
        return c;
    }

    /// Remove a connection by identity and free it. No-op if not present.
    /// Thread-safe.
    pub fn remove(self: *Connections, io: Io, conn: *Connection) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        for (self.list.items, 0..) |c, i| {
            if (c == conn) {
                _ = self.list.swapRemove(i);
                if (c.refs == 0) self.freeConn(c) else c.pending_free = true;
                return;
            }
        }
    }

    /// Number of active connections. Thread-safe.
    pub fn count(self: *Connections, io: Io) usize {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        return self.list.items.len;
    }

    /// WebSockets that count towards `max_websocket_connections`: the active
    /// connections and the bridges. `server.info` reports `count`, as Moonraker does.
    pub fn sockets(self: *Connections, io: Io) usize {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        return self.list.items.len + self.bridges.len();
    }

    /// True if a connection with `id` is currently registered. Thread-safe.
    pub fn has(self: *Connections, io: Io, id: u64) bool {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        for (self.list.items) |c| if (c.id == id) return true;
        return false;
    }

    /// Keep a live connection allocated without the registry mutex.
    pub fn pin(self: *Connections, io: Io, id: u64) !*Connection {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        for (self.list.items) |conn| if (conn.id == id) {
            conn.refs += 1;
            return conn;
        };
        return error.AgentDisconnected;
    }

    pub fn unpin(self: *Connections, io: Io, conn: *Connection) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        conn.refs -= 1;
        if (conn.refs == 0 and conn.pending_free) self.freeConn(conn);
    }

    /// Record the authenticated user (copied) and clear `need_auth`. Called
    /// only from the connection's own serve loop.
    pub fn setUser(self: *Connections, io: Io, conn: *Connection, user: []const u8) !void {
        const owned = try self.alloc.dupe(u8, user);
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (conn.user) |old| self.alloc.free(old);
        conn.user = owned;
        conn.need_auth.store(false, .release);
    }

    /// Restore a connection's prior user and `need_auth` state on failed identify.
    pub fn restoreUser(self: *Connections, io: Io, conn: *Connection, prev_user: ?[]const u8, prev_need_auth: bool) void {
        var need_auth = prev_need_auth;
        const owned = if (prev_user) |u| self.alloc.dupe(u8, u) catch blk: {
            need_auth = true;
            break :blk null;
        } else null;
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (conn.user) |old| self.alloc.free(old);
        conn.user = owned;
        conn.need_auth.store(need_auth, .release);
    }

    /// Register a bridge that `user` opened. Caller holds Core since before the
    /// authentication, so a logout or deletion cannot fall in between.
    pub fn addBridge(self: *Connections, io: Io, bridge: *Bridge, user: ?[]const u8) !void {
        bridge.user = if (user) |name| try self.alloc.dupe(u8, name) else null;
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.bridges.append(&bridge.node);
    }

    /// Set or clear the Klippy socket of a bridge. False when it was revoked.
    /// The task clears it before it closes the socket.
    pub fn setBridgeKlippy(self: *Connections, io: Io, bridge: *Bridge, klippy: ?Io.net.Stream) bool {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        bridge.klippy = klippy;
        return !bridge.revoked;
    }

    /// Call before the client socket is closed.
    pub fn removeBridge(self: *Connections, io: Io, bridge: *Bridge) void {
        self.mutex.lockUncancelable(io);
        self.bridges.remove(&bridge.node);
        self.mutex.unlock(io);
        if (bridge.user) |name| self.alloc.free(name);
    }

    /// Revoke existing sessions after a durable logout or deletion. The serve
    /// loop retains ownership of its user string until reauthentication or close.
    pub fn invalidateUser(self: *Connections, io: Io, user: []const u8) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        for (self.list.items) |conn| {
            if (conn.user) |name| if (std.mem.eql(u8, name, user)) conn.need_auth.store(true, .release);
        }
    }

    /// End the bridges of a user after a durable logout or deletion. A bridge
    /// cannot authenticate again, so its sockets are shut down, which does not
    /// block; its task then ends by itself. Klippy's comes first: nothing that the
    /// client has already sent may still be passed on.
    pub fn endBridges(self: *Connections, io: Io, user: []const u8) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const protection = io.swapCancelProtection(.blocked);
        defer _ = io.swapCancelProtection(protection);
        var node = self.bridges.first;
        while (node) |n| : (node = n.next) {
            const bridge: *Bridge = @fieldParentPtr("node", n);
            if (!std.mem.eql(u8, bridge.user orelse continue, user)) continue;
            bridge.revoked = true;
            // An error means that the peer has already disconnected.
            if (bridge.klippy) |stream| stream.shutdown(io, .both) catch {};
            bridge.client.shutdown(io, .both) catch {};
        }
    }

    /// Store identify metadata on a connection, replacing any prior values.
    /// Copies all strings into the registry allocator. Thread-safe.
    pub fn identify(self: *Connections, io: Io, conn: *Connection, data: ClientData) !void {
        const name = try self.alloc.dupe(u8, data.name);
        errdefer self.alloc.free(name);
        const version = try self.alloc.dupe(u8, data.version);
        errdefer self.alloc.free(version);
        const ctype = try self.alloc.dupe(u8, data.type);
        errdefer self.alloc.free(ctype);
        const url = try self.alloc.dupe(u8, data.url);
        errdefer self.alloc.free(url);

        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        // Free any previously-stored values.
        self.alloc.free(conn.client.name);
        self.alloc.free(conn.client.version);
        self.alloc.free(conn.client.type);
        self.alloc.free(conn.client.url);
        conn.client = .{ .name = name, .version = version, .type = ctype, .url = url };
        conn.identified = true;
    }

    /// Snapshot `conn.client` into `alloc` (caller owns the duped slices).
    pub fn snapshotClient(self: *Connections, io: Io, alloc: std.mem.Allocator, conn: *Connection) !ClientData {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const name = try alloc.dupe(u8, conn.client.name);
        errdefer alloc.free(name);
        const version = try alloc.dupe(u8, conn.client.version);
        errdefer alloc.free(version);
        const ctype = try alloc.dupe(u8, conn.client.type);
        errdefer alloc.free(ctype);
        const url = try alloc.dupe(u8, conn.client.url);
        return .{ .name = name, .version = version, .type = ctype, .url = url };
    }

    /// Restore `conn.client` and `conn.identified` under `self.mutex`. On OOM
    /// while copying `prev`, clears `client` to empty slices and `identified`
    /// to false rather than leaving freed or failed state behind.
    pub fn restoreClient(self: *Connections, io: Io, conn: *Connection, prev_identified: bool, prev: ClientData) void {
        const owned: ?ClientData = blk: {
            const name = self.alloc.dupe(u8, prev.name) catch break :blk null;
            const version = self.alloc.dupe(u8, prev.version) catch {
                self.alloc.free(name);
                break :blk null;
            };
            const ctype = self.alloc.dupe(u8, prev.type) catch {
                self.alloc.free(name);
                self.alloc.free(version);
                break :blk null;
            };
            const url = self.alloc.dupe(u8, prev.url) catch {
                self.alloc.free(name);
                self.alloc.free(version);
                self.alloc.free(ctype);
                break :blk null;
            };
            break :blk .{ .name = name, .version = version, .type = ctype, .url = url };
        };
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.alloc.free(conn.client.name);
        self.alloc.free(conn.client.version);
        self.alloc.free(conn.client.type);
        self.alloc.free(conn.client.url);
        if (owned) |c| {
            conn.client = c;
            conn.identified = prev_identified;
        } else {
            conn.client = .{};
            conn.identified = false;
        }
    }
};

/// Prune status to the requested objects and fields. Returned maps borrow the
/// source values; alloc must be a request arena. Serialize before either source changes.
pub fn filterStatus(alloc: std.mem.Allocator, subscriptions: std.json.ObjectMap, status: std.json.Value, include_empty: bool) !std.json.Value {
    var out: std.json.ObjectMap = .empty;
    if (status != .object) return .{ .object = out };
    var it = status.object.iterator();
    while (it.next()) |entry| {
        const fields = subscriptions.get(entry.key_ptr.*) orelse continue;
        if (fields == .null) {
            const empty = entry.value_ptr.* == .object and entry.value_ptr.object.count() == 0;
            if (include_empty or !empty) try out.put(alloc, entry.key_ptr.*, entry.value_ptr.*);
        } else if (fields == .array and entry.value_ptr.* == .object) {
            var selected: std.json.ObjectMap = .empty;
            for (fields.array.items) |field| {
                if (entry.value_ptr.object.get(field.string)) |value| try selected.put(alloc, field.string, value);
            }
            if (include_empty or selected.count() != 0) try out.put(alloc, entry.key_ptr.*, .{ .object = selected });
        }
    }
    return .{ .object = out };
}

/// True when two `filterStatus` results of one status hold the same fields. The
/// order may differ only between field lists, and then they do not match.
fn sameSelection(a: std.json.ObjectMap, b: std.json.ObjectMap) bool {
    if (!sameNames(a.keys(), b.keys())) return false;
    for (a.values(), b.values()) |x, y| {
        if (x == .object and !sameNames(x.object.keys(), y.object.keys())) return false;
    }
    return true;
}

fn sameNames(a: []const []const u8, b: []const []const u8) bool {
    if (a.len != b.len) return false;
    if (a.ptr == b.ptr) return true;
    for (a, b) |x, y| if (!std.mem.eql(u8, x, y)) return false;
    return true;
}

// --- tests ---------------------------------------------------------------

test "fuzz clearSubscriptions: one or every connection is emptied" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) !void {
            const io = std.testing.io;
            var core = Core.init();
            var conns = Connections.init(std.testing.allocator, &core);
            defer conns.deinit(io);
            var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer arena.deinit();
            const objects = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), "{\"toolhead\":[\"position\"],\"extruder\":null}", .{});
            var members: [3]*Connection = undefined;
            for (&members) |*member| {
                member.* = try conns.add(io, false);
                try conns.replaceSubscriptions(io, member.*, objects);
            }
            const picked = smith.valueRangeAtMostWithHash(u8, 0, members.len, 0);
            conns.clearSubscriptions(io, if (picked == members.len) null else members[picked]);
            for (members, 0..) |member, i| {
                const want: usize = if (picked == members.len or picked == i) 0 else objects.object.count();
                try std.testing.expectEqual(want, member.subs.count());
            }
        }
    }.run, .{});
}

test "connection ids are monotonic and distinct" {
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var core = Core.init();
    var conns = Connections.init(std.testing.allocator, &core);
    defer conns.deinit(io);

    const a = (try conns.add(io, false)).id;
    const b = (try conns.add(io, false)).id;
    const c = (try conns.add(io, false)).id;
    try std.testing.expect(b > a);
    try std.testing.expect(c > b);
}

test "add assigns increasing ids and tracks count" {
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var core = Core.init();
    var conns = Connections.init(std.testing.allocator, &core);
    defer conns.deinit(io);

    try std.testing.expectEqual(@as(usize, 0), conns.count(io));
    const c1 = try conns.add(io, false);
    const c2 = try conns.add(io, false);
    try std.testing.expect(c2.id > c1.id);
    try std.testing.expectEqual(@as(usize, 2), conns.count(io));
    try std.testing.expect(conns.has(io, c1.id));
    try std.testing.expect(conns.has(io, c2.id));
}

test "remove drops the connection and frees it" {
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var core = Core.init();
    var conns = Connections.init(std.testing.allocator, &core);
    defer conns.deinit(io);

    const c1 = try conns.add(io, false);
    const c2 = try conns.add(io, false);
    const id1 = c1.id;
    conns.remove(io, c1);
    try std.testing.expectEqual(@as(usize, 1), conns.count(io));
    try std.testing.expect(!conns.has(io, id1));
    try std.testing.expect(conns.has(io, c2.id));

    // Double remove is a no-op.
    conns.remove(io, c1);
    try std.testing.expectEqual(@as(usize, 1), conns.count(io));
}

test "setUser copies the user, replaces the old one and clears need_auth" {
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var core = Core.init();
    var conns = Connections.init(std.testing.allocator, &core);
    defer conns.deinit(io);

    const c = try conns.add(io, false);
    c.need_auth.store(true, .release);
    var name = "alice".*;
    try conns.setUser(io, c, &name);
    name[0] = 'X';
    try std.testing.expectEqualStrings("alice", c.user.?);
    try std.testing.expect(!c.need_auth.load(.acquire));
    try conns.setUser(io, c, "bob");
    try std.testing.expectEqualStrings("bob", c.user.?);
}

test "broadcast skips unauthenticated connections until identify authenticates" {
    const io = std.testing.io;
    const alloc = std.testing.allocator;
    var core = Core.init();
    var conns = Connections.init(alloc, &core);
    defer conns.deinit(io);
    const conn = try conns.add(io, true);
    var writer = RecordWriter{ .alloc = alloc };
    defer writer.deinit();
    conns.attachWriter(io, conn, &writer, RecordWriter.write);
    defer conn.outbox.close(io, .zero);
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    try conns.broadcast(io, arena.allocator(), .{ .frame = "private output" }, null);
    try std.testing.expectEqual(@as(usize, 0), writer.frames.items.len);
    try conns.setUser(io, conn, "authenticated");
    try conns.broadcast(io, arena.allocator(), .{ .frame = "private output" }, null);
    try std.testing.expectEqual(@as(usize, 1), writer.frames.items.len);
    try std.testing.expectEqualStrings("private output", writer.frames.items[0]);
}

test "revocation retains user ownership and blocks only matching sessions" {
    const io = std.testing.io;
    var core = Core.init();
    var conns = Connections.init(std.testing.allocator, &core);
    defer conns.deinit(io);
    const alice = try conns.add(io, false);
    const bob = try conns.add(io, false);
    try conns.setUser(io, alice, "alice");
    try conns.setUser(io, bob, "bob");
    const original = alice.user.?.ptr;
    conns.invalidateUser(io, "alice");
    try std.testing.expect(alice.need_auth.load(.acquire));
    try std.testing.expect(!bob.need_auth.load(.acquire));
    try std.testing.expect(alice.user.?.ptr == original);
    try std.testing.expectEqualStrings("alice", alice.user.?);
    try conns.setUser(io, alice, "new identity");
    conns.invalidateUser(io, "alice");
    try std.testing.expect(!alice.need_auth.load(.acquire));
    try std.testing.expectEqualStrings("new identity", alice.user.?);
}

/// A connected loopback pair.
const Pair = struct {
    ours: Io.net.Stream,
    peer: Io.net.Stream,

    fn init(io: Io) !Pair {
        var server = try (try Io.net.IpAddress.parse("127.0.0.1", 0)).listen(io, .{});
        defer server.deinit(io);
        const peer = try server.socket.address.connect(io, .{ .mode = .stream });
        errdefer peer.close(io);
        return .{ .ours = try server.accept(io), .peer = peer };
    }

    fn deinit(self: Pair, io: Io) void {
        self.ours.close(io);
        self.peer.close(io);
    }

    /// Ends the stream for the peer, which waits otherwise.
    fn isShut(self: Pair, io: Io) !bool {
        try self.peer.shutdown(io, .send);
        var buf: [1]u8 = undefined;
        var writer = self.ours.writer(io, &.{});
        writer.interface.writeAll("x") catch return true;
        var reader = self.peer.reader(io, &buf);
        _ = try reader.interface.takeByte();
        return false;
    }
};

test "revocation shuts down the bridges of the user, also before Klippy is connected" {
    var threaded = Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var core = Core.init();
    var conns = Connections.init(std.testing.allocator, &core);
    defer conns.deinit(io);
    var pairs: [4]Pair = undefined;
    for (&pairs) |*pair| pair.* = try .init(io);
    defer for (pairs) |pair| pair.deinit(io);

    var open: Bridge = .{ .client = pairs[0].ours };
    var connecting: Bridge = .{ .client = pairs[1].ours };
    var other: Bridge = .{ .client = pairs[2].ours };
    var name = "alice".*;
    try conns.addBridge(io, &open, &name);
    name = @splat('x');
    try conns.addBridge(io, &connecting, "alice");
    try conns.addBridge(io, &other, null);
    try std.testing.expect(conns.setBridgeKlippy(io, &open, pairs[3].ours));
    conns.endBridges(io, "alice");
    try std.testing.expect(!conns.setBridgeKlippy(io, &connecting, null));
    try std.testing.expect(!conns.setBridgeKlippy(io, &open, null));
    try std.testing.expect(conns.setBridgeKlippy(io, &other, null));
    for (pairs, [_]bool{ true, true, false, true }) |pair, shut| try std.testing.expectEqual(shut, try pair.isShut(io));
    for ([_]*Bridge{ &connecting, &other, &open }) |bridge| conns.removeBridge(io, bridge);
    try std.testing.expect(conns.bridges.first == null);
}

test "fuzz bridge revocation matches complete owned user names" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) !void {
            var threaded = Io.Threaded.init(std.heap.smp_allocator, .{});
            defer threaded.deinit();
            const io = threaded.io();
            var core = Core.init();
            var conns = Connections.init(std.testing.allocator, &core);
            defer conns.deinit(io);
            const pair: Pair = try .init(io);
            defer pair.deinit(io);
            var names: [2][2]u8 = undefined;
            var lens: [2]usize = undefined;
            for (&names, &lens, 0..) |*name, *len, i| {
                len.* = smith.valueRangeAtMostWithHash(u8, 0, name.len, @intCast(i));
                for (name, 0..) |*byte, k| byte.* = smith.valueRangeAtMostWithHash(u8, 'a', 'b', @intCast(10 + 2 * i + k));
            }
            var bridge: Bridge = .{ .client = pair.ours };
            try conns.addBridge(io, &bridge, names[0][0..lens[0]]);
            defer conns.removeBridge(io, &bridge);
            conns.endBridges(io, names[1][0..lens[1]]);
            const same = std.mem.eql(u8, names[0][0..lens[0]], names[1][0..lens[1]]);
            try std.testing.expectEqual(!same, conns.setBridgeKlippy(io, &bridge, null));
        }
    }.run, .{});
}

test "fuzz session revocation matches complete owned user names" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) !void {
            const io = std.testing.io;
            var core = Core.init();
            var conns = Connections.init(std.testing.allocator, &core);
            defer conns.deinit(io);
            const conn = try conns.add(io, false);
            var name: [32]u8 = undefined;
            const len = smith.valueRangeAtMostWithHash(u8, 0, name.len, 0);
            smith.bytesWithHash(name[0..len], 1);
            try conns.setUser(io, conn, name[0..len]);
            conns.invalidateUser(io, name[0..len]);
            try std.testing.expect(conn.need_auth.load(.acquire));
            try conns.setUser(io, conn, "another");
            conns.invalidateUser(io, name[0..len]);
            try std.testing.expectEqual(std.mem.eql(u8, name[0..len], "another"), conn.need_auth.load(.acquire));
        }
    }.run, .{});
}

test "fuzz setUser owns every user it stores" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
            defer threaded.deinit();
            const io = threaded.io();
            var core = Core.init();
            var conns = Connections.init(std.testing.allocator, &core);
            defer conns.deinit(io);
            const c = try conns.add(io, false);
            var buf: [32]u8 = undefined;
            for (0..smith.valueRangeAtMostWithHash(u8, 0, 4, 0)) |i| {
                const n = smith.valueRangeAtMostWithHash(u8, 0, buf.len, @intCast(i + 1));
                smith.bytesWithHash(buf[0..n], @intCast(i + 10));
                try conns.setUser(io, c, buf[0..n]);
                try std.testing.expectEqualSlices(u8, buf[0..n], c.user.?);
            }
        }
    }.run, .{});
}

test "identify stores client data and sets identified" {
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var core = Core.init();
    var conns = Connections.init(std.testing.allocator, &core);
    defer conns.deinit(io);

    const c = try conns.add(io, false);
    try std.testing.expect(!c.identified);
    try conns.identify(io, c, .{ .name = "mainsail", .version = "0.1", .type = "web", .url = "http://x" });
    try std.testing.expect(c.identified);
    try std.testing.expectEqualStrings("mainsail", c.client.name);
    try std.testing.expectEqualStrings("web", c.client.type);

    // Re-identify replaces (and frees) the prior strings.
    try conns.identify(io, c, .{ .name = "fluidd", .version = "2", .type = "web", .url = "u" });
    try std.testing.expectEqualStrings("fluidd", c.client.name);
}

const Worker = struct {
    io: Io,
    conns: *Connections,
    ids: []u64,
    base: usize,
    count: usize,
};

fn addWorker(w: *Worker) void {
    var i: usize = 0;
    while (i < w.count) : (i += 1) {
        const c = w.conns.add(w.io, false) catch return;
        w.ids[w.base + i] = c.id;
    }
}

test "concurrent add: ids are globally distinct, count is exact" {
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var core = Core.init();
    var conns = Connections.init(std.testing.allocator, &core);
    defer conns.deinit(io);

    const workers = 4;
    const per = 100;
    const total = workers * per;
    var ids: [total]u64 = undefined;
    var ctxs: [workers]Worker = undefined;
    for (&ctxs, 0..) |*w, k| {
        w.* = .{ .io = io, .conns = &conns, .ids = &ids, .base = k * per, .count = per };
    }
    var futs: [workers]@TypeOf(io.async(addWorker, .{&ctxs[0]})) = undefined;
    for (&futs, 0..) |*f, k| f.* = try io.concurrent(addWorker, .{&ctxs[k]});
    for (&futs) |*f| f.await(io);

    try std.testing.expectEqual(@as(usize, total), conns.count(io));
    std.mem.sort(u64, &ids, {}, comptime std.sort.asc(u64));
    for (ids[1..], 1..) |id, i| {
        try std.testing.expect(id > ids[i - 1]); // strictly increasing => distinct
    }
}

test "fuzz_connections: random add/remove sequence keeps count consistent" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var ops: [128]u8 = undefined;
            smith.bytesWithHash(&ops, 0);

            var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
            defer threaded.deinit();
            const io = threaded.io();

            var core = Core.init();
            var conns = Connections.init(std.heap.smp_allocator, &core);
            defer conns.deinit(io);

            var live: std.ArrayList(*Connection) = .empty;
            defer live.deinit(std.heap.smp_allocator);

            var expected: usize = 0;
            for (ops) |b| {
                if (b & 1 == 0 or live.items.len == 0) {
                    const c = try conns.add(io, false);
                    try live.append(std.heap.smp_allocator, c);
                    expected += 1;
                } else {
                    const idx = b % live.items.len;
                    const c = live.swapRemove(idx);
                    conns.remove(io, c);
                    expected -= 1;
                }
                try std.testing.expectEqual(expected, conns.count(io));
            }
        }
    }.run, .{});
}

// A capturing test writer that records every frame it is handed, so we can
// assert ordering and content without real sockets.
const RecordWriter = struct {
    alloc: std.mem.Allocator,
    frames: std.ArrayList([]u8) = .empty,
    fail: bool = false,

    fn deinit(self: *RecordWriter) void {
        for (self.frames.items) |f| self.alloc.free(f);
        self.frames.deinit(self.alloc);
    }

    fn write(ctx: *anyopaque, bytes: []const u8) anyerror!void {
        const self: *RecordWriter = @ptrCast(@alignCast(ctx));
        if (self.fail) return error.WriteFailed;
        const dup = try self.alloc.dupe(u8, bytes);
        errdefer self.alloc.free(dup);
        try self.frames.append(self.alloc, dup);
    }
};

/// Broadcast `n` as the status of an object that the test connection subscribed.
fn testUpdate(conns: *Connections, a: std.mem.Allocator, n: i64) !void {
    var status: std.json.ObjectMap = .empty;
    var fields: std.json.ObjectMap = .empty;
    try fields.put(a, "n", .{ .integer = n });
    try status.put(a, "o", .{ .object = fields });
    try conns.broadcast(std.testing.io, a, .{ .status = .{ .objects = .{ .object = status }, .eventtime = .{ .integer = n } } }, null);
}

test "status updates around a subscribe request are dropped, then held, then sent" {
    const io = std.testing.io;
    const alloc = std.testing.allocator;
    var core = Core.init();
    var conns = Connections.init(alloc, &core);
    defer conns.deinit(io);
    const conn = try conns.add(io, false);
    var rec: RecordWriter = .{ .alloc = alloc };
    defer rec.deinit();
    conns.attachWriter(io, conn, &rec, RecordWriter.write);
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    conns.dropUpdates(io, conn);
    try conns.replaceSubscriptions(io, conn, try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"o\":null}", .{}));
    try testUpdate(&conns, a, 1);
    conns.releaseUpdates(io, conn); // The reply to an earlier request.
    try testUpdate(&conns, a, 2);
    conns.holdUpdates(io, conn.id + 1);
    try testUpdate(&conns, a, 3);
    conns.holdUpdates(io, conn.id);
    try testUpdate(&conns, a, 4);
    try testUpdate(&conns, a, 5);
    try conns.broadcast(io, a, .{ .frame = "other" }, null);
    try std.testing.expectEqual(@as(usize, 1), rec.frames.items.len);
    conns.releaseUpdates(io, conn);
    try testUpdate(&conns, a, 6);
    try std.testing.expectEqual(@as(usize, 4), rec.frames.items.len);
    for (rec.frames.items[1..], 4..) |frame, n| {
        var buffer: [32]u8 = undefined;
        try std.testing.expect(std.mem.endsWith(u8, frame, try std.mem.print(&buffer, "{{\"n\":{d}}}}},{d}]}}", .{ n, n })));
    }
    // A failed request drops what was held.
    conns.dropUpdates(io, conn);
    conns.holdUpdates(io, conn.id);
    try testUpdate(&conns, a, 7);
    conns.clearSubscriptions(io, conn);
    conns.releaseUpdates(io, conn);
    try std.testing.expectEqual(@as(usize, 4), rec.frames.items.len);
    // A reply that never leaves does not hold updates without end.
    try conns.replaceSubscriptions(io, conn, try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"o\":null}", .{}));
    conns.dropUpdates(io, conn);
    conns.holdUpdates(io, conn.id);
    for (0..Connections.max_held) |_| try testUpdate(&conns, a, 8);
    try std.testing.expect(!conn.outbox.dead);
    try testUpdate(&conns, a, 9);
    try std.testing.expect(conn.outbox.dead);
}

test "fuzz status updates around subscribe requests: none is lost, doubled or out of order" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) !void {
            const io = std.testing.io;
            const alloc = std.testing.allocator;
            var core = Core.init();
            var conns = Connections.init(alloc, &core);
            defer conns.deinit(io);
            const conn = try conns.add(io, false);
            var rec: RecordWriter = .{ .alloc = alloc };
            defer rec.deinit();
            conns.attachWriter(io, conn, &rec, RecordWriter.write);
            var arena = std.heap.ArenaAllocator.init(alloc);
            defer arena.deinit();
            const a = arena.allocator();
            const objects = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"o\":null}", .{});
            try conns.replaceSubscriptions(io, conn, objects);
            var expected: std.ArrayList(i64) = .empty;
            var held: std.ArrayList(i64) = .empty;
            var state: Updates = .sent;
            for (0..48) |n| switch (smith.value(enum { update, drop, hold, release })) {
                .update => {
                    try testUpdate(&conns, a, @intCast(n));
                    switch (state) {
                        .sent => try expected.append(a, @intCast(n)),
                        .dropped => {},
                        .held => try held.append(a, @intCast(n)),
                    }
                },
                .drop => {
                    conns.dropUpdates(io, conn);
                    held.clearRetainingCapacity();
                    state = .dropped;
                },
                .hold => {
                    conns.holdUpdates(io, conn.id);
                    if (state == .dropped) state = .held;
                },
                .release => {
                    conns.releaseUpdates(io, conn);
                    if (state == .held) {
                        try expected.appendSlice(a, held.items);
                        held.clearRetainingCapacity();
                        state = .sent;
                    }
                },
            };
            try std.testing.expectEqual(expected.items.len, rec.frames.items.len);
            for (expected.items, rec.frames.items) |n, frame| {
                const message = try std.json.parseFromSliceLeaky(std.json.Value, a, frame, .{});
                try std.testing.expectEqual(n, message.object.get("params").?.array.items[1].integer);
            }
        }
    }.run, .{});
}

test "a cancelled broadcast still reaches every connection" {
    const io = std.testing.io;
    const Writer = struct {
        frames: usize = 0,
        fn write(ctx: *anyopaque, _: []const u8) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.frames += 1;
        }
        fn emit(conns: *Connections, started: *std.Io.Event) bool {
            var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer arena.deinit();
            started.set(std.testing.io);
            std.testing.io.sleep(.fromSeconds(10), .awake) catch std.testing.io.recancel();
            conns.broadcast(std.testing.io, arena.allocator(), .{ .frame = "x" }, null) catch return false;
            std.testing.io.checkCancel() catch return true;
            return false;
        }
    };
    var core = Core.init();
    var conns = Connections.init(std.testing.allocator, &core);
    defer conns.deinit(io);
    var writers: [3]Writer = @splat(.{});
    for (&writers) |*writer| conns.attachWriter(io, try conns.add(io, false), writer, Writer.write);
    var started: std.Io.Event = .unset;
    var emitting = try io.concurrent(Writer.emit, .{ &conns, &started });
    started.waitUncancelable(io);
    // The task keeps its cancellation for its own next step.
    try std.testing.expect(emitting.cancel(io));
    for (writers) |writer| try std.testing.expectEqual(@as(usize, 1), writer.frames);
    for (conns.list.items) |conn| try std.testing.expect(!conn.outbox.dead);
}

test "a connection removed while it is pinned is freed by the last unpin" {
    const io = std.testing.io;
    var core = Core.init();
    var conns = Connections.init(std.testing.allocator, &core);
    defer conns.deinit(io);
    const conn = try conns.add(io, false);
    var rec: RecordWriter = .{ .alloc = std.testing.allocator };
    defer rec.deinit();
    conns.attachWriter(io, conn, &rec, RecordWriter.write);
    for (0..2) |_| try std.testing.expectEqual(conn, try conns.pin(io, conn.id));
    conns.remove(io, conn);
    try std.testing.expectEqual(0, conns.count(io));
    conns.unpin(io, conn);
    try conn.outbox.send(io, .text, "still valid", .queue);
    try std.testing.expectEqual(1, rec.frames.items.len);
    conns.unpin(io, conn);
}

test "broadcast reports allocation failure, and sends nothing" {
    const io = std.testing.io;
    const alloc = std.testing.allocator;
    var core = Core.init();
    var conns = Connections.init(alloc, &core);
    defer conns.deinit(io);
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    var recs: [2]RecordWriter = .{ .{ .alloc = alloc }, .{ .alloc = alloc } };
    defer for (&recs) |*rec| rec.deinit();
    for (&recs) |*rec| {
        const conn = try conns.add(io, false);
        conns.attachWriter(io, conn, rec, RecordWriter.write);
        try conns.replaceSubscriptions(io, conn, try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"toolhead\":null}", .{}));
    }
    const status = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"toolhead\":{\"position\":[1,2,3]}}", .{});
    // Fail each allocation in turn (target list, then each target's filter and
    // frame) until the broadcast completes.
    const failures = for (0..64) |fail_index| {
        var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = fail_index });
        conns.broadcast(io, failing.allocator(), .{ .status = .{ .objects = status, .eventtime = .{ .integer = 10 } } }, null) catch |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            for (recs) |rec| try std.testing.expectEqual(@as(usize, 0), rec.frames.items.len);
            continue;
        };
        break fail_index;
    } else return error.BroadcastNeverSucceeded;
    try std.testing.expect(failures >= 3);
    for (recs) |rec| try std.testing.expectEqual(@as(usize, 1), rec.frames.items.len);
}

test "subscription replacement filters fields and removes stale aggregate names" {
    const io = std.testing.io;
    const alloc = std.testing.allocator;
    var core = Core.init();
    var conns = Connections.init(alloc, &core);
    defer conns.deinit(io);
    const conn = try conns.add(io, false);
    var rec: RecordWriter = .{ .alloc = alloc };
    defer rec.deinit();
    conns.attachWriter(io, conn, &rec, RecordWriter.write);
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    const objects = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"toolhead\":[\"position\"]}", .{});
    try conns.replaceSubscriptions(io, conn, objects);
    const printer = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"toolhead\":{\"position\":[1,2,3],\"velocity\":4},\"extruder\":{\"temperature\":21}}", .{});
    try conns.broadcast(io, a, .{ .status = .{ .objects = printer, .eventtime = .{ .integer = 10 } } }, null);
    try std.testing.expectEqual(@as(usize, 1), rec.frames.items.len);
    const message = try std.json.parseFromSliceLeaky(std.json.Value, a, rec.frames.items[0], .{});
    const status = message.object.get("params").?.array.items[0].object;
    try std.testing.expectEqual(@as(usize, 1), status.count());
    const toolhead = status.get("toolhead").?.object;
    try std.testing.expectEqual(@as(usize, 1), toolhead.count());
    try std.testing.expect(toolhead.contains("position"));
    try conns.replaceSubscriptions(io, conn, try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"extruder\":null}", .{}));
    try conns.broadcast(io, a, .{ .status = .{ .objects = printer, .eventtime = .{ .integer = 10 } } }, null);
    try std.testing.expectEqual(@as(usize, 2), rec.frames.items.len);
    try std.testing.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"method\":\"notify_status_update\",\"params\":[{\"extruder\":{\"temperature\":21}},10]}", rec.frames.items[1]);
    var aggregate: std.json.ObjectMap = .empty;
    try conns.appendSubscriptionObjects(io, a, &aggregate);
    try std.testing.expectEqual(@as(usize, 1), aggregate.count());
    try std.testing.expect(aggregate.contains("extruder"));
    try std.testing.expectError(error.InvalidParams, conns.replaceSubscriptions(io, conn, try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"toolhead\":[1]}", .{})));
    try std.testing.expect(conn.subs.contains("extruder"));
    conn.outbox.close(io, .zero);
    conns.remove(io, conn);
    aggregate = .empty;
    try conns.appendSubscriptionObjects(io, a, &aggregate);
    try std.testing.expectEqual(@as(usize, 0), aggregate.count());
}

test "clients selecting the same fields share one status frame" {
    const io = std.testing.io;
    const alloc = std.testing.allocator;
    var core = Core.init();
    var conns = Connections.init(alloc, &core);
    defer conns.deinit(io);
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    const Pointer = struct {
        frame: ?[*]const u8 = null,
        fn write(ctx: *anyopaque, bytes: []const u8) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.frame = bytes.ptr;
        }
    };
    const subs = [_][]const u8{
        "{\"extruder\":null,\"fan\":null}",
        "{\"idle\":null,\"fan\":null,\"extruder\":null}",
        "{\"extruder\":[\"temperature\",\"target\"],\"fan\":null}",
        "{\"extruder\":[\"temperature\"],\"fan\":null}",
        "{\"extruder\":null}",
    };
    var seen: [subs.len]Pointer = @splat(.{});
    for (subs, &seen) |text, *pointer| {
        const conn = try conns.add(io, false);
        conns.attachWriter(io, conn, pointer, Pointer.write);
        try conns.replaceSubscriptions(io, conn, try std.json.parseFromSliceLeaky(std.json.Value, a, text, .{}));
    }
    const status = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"extruder\":{\"temperature\":21,\"target\":0},\"fan\":{\"speed\":1}}", .{});
    try conns.broadcast(io, a, .{ .status = .{ .objects = status, .eventtime = .{ .integer = 1 } } }, null);
    try std.testing.expectEqual(seen[0].frame.?, seen[1].frame.?);
    try std.testing.expectEqual(seen[0].frame.?, seen[2].frame.?);
    try std.testing.expect(seen[3].frame.? != seen[0].frame.?);
    try std.testing.expect(seen[4].frame.? != seen[0].frame.?);
    try std.testing.expect(seen[4].frame.? != seen[3].frame.?);
}

test "fuzz sameSelection: a match means identical JSON" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) !void {
            var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            const status = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"a\":{\"x\":1,\"y\":2},\"b\":{\"x\":3},\"c\":4}", .{});
            const requests = [_][]const u8{ "null", "[]", "[\"x\"]", "[\"x\",\"y\"]", "[\"y\",\"x\"]" };
            var selected: [2]std.json.ObjectMap = undefined;
            for (&selected, 0..) |*one, i| {
                var subs: std.json.ObjectMap = .empty;
                for ([_][]const u8{ "a", "b", "c" }, 0..) |name, j| {
                    const pick = smith.valueRangeAtMostWithHash(u8, 0, requests.len, @intCast(i * 3 + j));
                    if (pick < requests.len) try subs.put(a, name, try std.json.parseFromSliceLeaky(std.json.Value, a, requests[pick], .{}));
                }
                one.* = (try filterStatus(a, subs, status, false)).object;
            }
            var texts: [2][]const u8 = undefined;
            for (&texts, selected) |*text, one| text.* = try std.json.Stringify.valueAlloc(a, std.json.Value{ .object = one }, .{});
            try std.testing.expectEqual(std.mem.eql(u8, texts[0], texts[1]), sameSelection(selected[0], selected[1]));
        }
    }.run, .{});
}

test "subscription replacement preserves old state on allocation failure" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn run(alloc: std.mem.Allocator) !void {
            const io = std.testing.io;
            var core = Core.init();
            var conns = Connections.init(alloc, &core);
            defer conns.deinit(io);
            const conn = try conns.add(io, false);
            var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            const old = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"toolhead\":[\"position\"]}", .{});
            const next = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"extruder\":[\"temperature\",\"target\"]}", .{});
            try conns.replaceSubscriptions(io, conn, old);
            conns.replaceSubscriptions(io, conn, next) catch |err| {
                try std.testing.expect(conn.subs.contains("toolhead"));
                try std.testing.expect(!conn.subs.contains("extruder"));
                return err;
            };
            try std.testing.expect(!conn.subs.contains("toolhead"));
            try std.testing.expect(conn.subs.contains("extruder"));
        }
    }.run, .{});
}

test "fuzz subscription replacement and status filtering keep only requested fields" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) !void {
            const io = std.testing.io;
            var core = Core.init();
            var conns = Connections.init(std.testing.allocator, &core);
            defer conns.deinit(io);
            const conn = try conns.add(io, false);
            var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            const names = [_][]const u8{ "toolhead", "extruder" };
            const fields = [_][]const u8{ "temperature", "position", "unknown" };
            var request: std.json.ObjectMap = .empty;
            for (names, 0..) |name, i| {
                if (smith.valueRangeAtMostWithHash(u8, 0, 1, @intCast(i)) == 0) continue;
                var selected: std.json.Array = .init(a);
                const field = fields[smith.valueRangeAtMostWithHash(u8, 0, fields.len - 1, @intCast(i + 10))];
                try selected.append(.{ .string = field });
                try request.put(a, name, if (smith.valueRangeAtMostWithHash(u8, 0, 1, @intCast(i + 20)) == 0) .null else .{ .array = selected });
            }
            try conns.replaceSubscriptions(io, conn, .{ .object = request });
            const status = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"toolhead\":{\"position\":[0,0,0],\"temperature\":1},\"extruder\":{\"temperature\":21}}", .{});
            const filtered = try filterStatus(a, conn.subs, status, true);
            var it = filtered.object.iterator();
            while (it.next()) |entry| {
                const selected = request.get(entry.key_ptr.*).?;
                if (selected == .array) {
                    var values = entry.value_ptr.object.iterator();
                    while (values.next()) |value| try std.testing.expectEqualStrings(selected.array.items[0].string, value.key_ptr.*);
                }
            }
            try std.testing.expect(filtered.object.count() <= request.count());
            var record: RecordWriter = .{ .alloc = a };
            defer record.deinit();
            conns.attachWriter(io, conn, &record, RecordWriter.write);
            try conns.broadcast(io, a, .{ .status = .{ .objects = status, .eventtime = .{ .integer = 42 } } }, null);
            const expected = try filterStatus(a, conn.subs, status, false);
            try std.testing.expectEqual(@as(usize, if (expected.object.count() == 0) 0 else 1), record.frames.items.len);
            if (record.frames.items.len != 0) {
                const actual = try std.json.parseFromSliceLeaky(std.json.Value, a, record.frames.items[0], .{});
                const args = actual.object.get("params").?.array.items;
                try std.testing.expectEqual(@as(i64, 42), args[1].integer);
                try std.testing.expectEqualStrings(try std.json.Stringify.valueAlloc(a, expected, .{}), try std.json.Stringify.valueAlloc(a, args[0], .{}));
            }
        }
    }.run, .{});
}

test "Fluidd subscriptions accept 262 printer objects and preserve the limit" {
    const aio = std.testing.io;
    var core = Core.init();
    var conns = Connections.init(std.testing.allocator, &core);
    defer conns.deinit(aio);
    const conn = try conns.add(aio, false);
    var req_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer req_arena.deinit();
    const a = req_arena.allocator();
    var objects: std.json.ObjectMap = .empty;
    const fluidd_object_count = 262;
    for (0..fluidd_object_count) |index| {
        try objects.put(a, try a.print("gcode_macro FLUIDD_{d}", .{index}), .null);
    }
    try conns.replaceSubscriptions(aio, conn, .{ .object = objects });
    try std.testing.expectEqual(fluidd_object_count, conn.subs.count());
    var aggregate: std.json.ObjectMap = .empty;
    try conns.appendSubscriptionObjects(aio, a, &aggregate);
    try std.testing.expectEqual(fluidd_object_count, aggregate.count());
    var index: usize = fluidd_object_count;
    while (index < max_subscription_objects) : (index += 1) {
        try objects.put(a, try a.print("gcode_macro FLUIDD_{d}", .{index}), .null);
    }
    try conns.replaceSubscriptions(aio, conn, .{ .object = objects });
    try objects.put(a, "gcode_macro OVERFLOW", .null);
    try std.testing.expectError(error.InvalidParams, conns.replaceSubscriptions(aio, conn, .{ .object = objects }));
    try std.testing.expectEqual(max_subscription_objects, conn.subs.count());
}

test "restoreClient, restoreUser, and releaseUpdatesFor guard against partial rollback and stale gens" {
    const aio = std.testing.io;
    var core = Core.init();
    var conns = Connections.init(std.testing.allocator, &core);
    defer conns.deinit(aio);
    const conn = try conns.add(aio, true);
    try conns.identify(aio, conn, .{ .name = "old", .version = "1", .type = "web", .url = "http://old" });
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const prev = try conns.snapshotClient(aio, arena.allocator(), conn);
    try conns.setUser(aio, conn, "alice");
    try conns.identify(aio, conn, .{ .name = "new", .version = "2", .type = "agent", .url = "http://new" });
    conns.restoreClient(aio, conn, true, prev);
    try std.testing.expectEqualStrings("old", conn.client.name);
    try std.testing.expectEqualStrings("web", conn.client.type);
    try std.testing.expect(conn.identified);
    conns.restoreUser(aio, conn, null, true);
    try std.testing.expect(conn.user == null);
    try std.testing.expect(conn.need_auth.load(.acquire));

    // OOM in restoreUser must drop auth rather than retaining the newly granted user.
    try conns.setUser(aio, conn, "bob");
    var fail = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    const orig_alloc = conns.alloc;
    conns.alloc = fail.allocator();
    conns.restoreUser(aio, conn, "alice", false);
    conns.alloc = orig_alloc;
    try std.testing.expect(conn.user == null);
    try std.testing.expect(conn.need_auth.load(.acquire));

    // Stale generation must not release held updates after a new dropUpdates.
    conns.dropUpdates(aio, conn);
    const gen1 = conns.subscribeGen(aio, conn);
    conns.holdUpdates(aio, conn.id);
    conns.dropUpdates(aio, conn);
    const gen2 = conns.subscribeGen(aio, conn);
    try std.testing.expect(gen1 != gen2);
    conns.holdUpdates(aio, conn.id);
    conns.releaseUpdatesFor(aio, conn, gen1);
    try std.testing.expectEqual(.held, conn.updates);
    conns.releaseUpdatesFor(aio, conn, gen2);
    try std.testing.expectEqual(.sent, conn.updates);
}
