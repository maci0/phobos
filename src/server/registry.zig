//! Endpoint registry.
//!
//! Mirrors Moonraker's `APIDefinition` (vendor/moonraker/moonraker/common.py):
//! a single `registerEndpoint` call registers both an HTTP route (path + verb)
//! and the derived JSON-RPC method name(s) in the shared `Dispatcher`, so the one
//! handler is reachable over every transport.
//!
//! JSON-RPC name derivation (`APIDefinition.create`):
//!   * path "/"            -> "."
//!   * single request type -> dotted path  ("/server/info" -> "server.info")
//!   * multiple types      -> last segment prefixed with the verb,
//!                            ("/server/x" GET+POST -> "server.get_x","server.post_x")
//! Verb order is fixed GET, POST, DELETE (the declaration order of RequestType).

const std = @import("std");
const jsonrpc = @import("../jsonrpc.zig");

pub const RequestType = @import("enums.zig").RequestType;
pub const TransportType = @import("enums.zig").TransportType;

/// The handler signature is the Dispatcher's erased handler: it is invoked the
/// same way for HTTP and JSON-RPC, and the transports differ only in framing.
pub const HandlerFn = jsonrpc.HandlerFn;
pub const RawReply = jsonrpc.RawReply;
pub const RawHandlerFn = jsonrpc.RawHandlerFn;

/// Definition of one endpoint. `methods` is the set of HTTP verbs the path
/// accepts; `transports` the channels it is exposed on.
pub const ApiDef = struct {
    path: []const u8,
    methods: []const RequestType,
    transports: []const TransportType = std.enums.values(TransportType),
    /// When true the HTTP transport wraps the handler result as
    /// `{"result": <r>}`; when false the raw handler result is the body.
    wrap_result: bool = true,
    auth_required: bool = true,
    /// Klipper-proxied endpoint (Moonraker `is_remote=True`). Such endpoints
    /// accept GET|POST on the HTTP route but map to a single dotted JSON-RPC
    /// method with no `get_`/`post_` verb prefix (common.py APIDefinition.create).
    is_remote: bool = false,
    /// Force verb-prefixed JSON-RPC names even for a single-verb registration.
    /// Use when one HTTP path is split across separate registrations per verb
    /// (different handlers) but Moonraker treats it as multi-verb, e.g.
    /// `/server/files/directory`, which gives `server.files.get_directory`, and
    /// the same with `post_` and `delete_`.
    multi_verb: bool = false,
    /// Read-only handler that touches no Core-protected state: both transports run
    /// it without the Core lock so concurrent reads execute in parallel. Only set
    /// for handlers proven not to mutate shared state or emit notifications.
    off_core: bool = false,
    /// The next request of the same WebSocket connection starts after this
    /// off-Core handler: it only reads memory or the database, or later requests
    /// may depend on its effect. A handler that also has slow work calls
    /// `turn.pass` once its effect has started. Later requests do not wait for
    /// other off-Core handlers, and may overtake them.
    brief: bool = false,
};

/// A registered HTTP route: matched by (path, method).
pub const Route = struct {
    path: []const u8,
    method: RequestType,
    wrap_result: bool,
    auth_required: bool,
    transports: []const TransportType,
    ctx: *anyopaque,
    handler: HandlerFn,
    /// Optional raw-JSON fast path used by transports when present.
    raw_handler: ?RawHandlerFn = null,
    /// Run without the Core lock (see ApiDef.off_core).
    off_core: bool = false,
    /// See `jsonrpc.takesIdentity`.
    identity: bool,
};

/// Maximum dotted method name length we derive without allocation.
pub const max_method_name = 256;

/// Derive the JSON-RPC method name for a (path, verb) pair into `buf`.
///
/// `multi` indicates the endpoint declares more than one request type, which
/// triggers the verb-prefixed last-segment form. Returns a slice of `buf`.
pub fn deriveMethodName(
    buf: []u8,
    path: []const u8,
    verb: RequestType,
    multi: bool,
) error{NameTooLong}![]const u8 {
    // Moonraker strips the leading '/' then replaces '/' with '.'.
    // "/" is the root endpoint and maps to ".".
    const trimmed = if (std.mem.eql(u8, path, "/")) path else std.mem.trimStart(u8, path, "/");
    // Multi-verb: the final segment gets the verb prefix.
    const prefix, const tail_start = if (multi)
        .{ verb.prefix(), if (std.mem.findScalarLast(u8, trimmed, '/')) |slash| slash + 1 else 0 }
    else
        .{ "", 0 };
    const name = std.mem.print(buf, "{s}{s}{s}", .{ trimmed[0..tail_start], prefix, trimmed[tail_start..] }) catch return error.NameTooLong;
    std.mem.replaceScalar(u8, name, '/', '.');
    return name;
}

/// Derive the dotted JSON-RPC method name at compile time into a static string
/// that lives in `.rodata`, so registration allocates no names. The Dispatcher
/// requires keys that stay valid, and a comptime literal does.
fn deriveNameConst(comptime path: []const u8, comptime verb: RequestType, comptime multi: bool) []const u8 {
    const arr = comptime blk: {
        var buf: [max_method_name]u8 = undefined;
        const s = deriveMethodName(&buf, path, verb, multi) catch @compileError("method name too long: " ++ path);
        var out: [s.len]u8 = undefined;
        @memcpy(&out, s);
        break :blk out;
    };
    return &arr;
}

pub const Registry = struct {
    alloc: std.mem.Allocator,
    dispatcher: *jsonrpc.Dispatcher,
    routes: std.ArrayList(Route) = .empty,
    /// Route index per verb for each path, so that `lookup` is O(1) and does
    /// not scan every route on each HTTP request. Values are indices into
    /// `routes.items` (stable across ArrayList reallocation, unlike pointers).
    /// Keys are the comptime-literal `def.path` strings: stable, no dup needed.
    path_index: std.StringHashMapUnmanaged(VerbSlots) = .empty,
    /// Finds routes that become known while the server runs.
    fallback: ?Fallback = null,

    pub const Fallback = struct {
        ctx: *anyopaque,
        /// Called without locks, from any task. The route must stay valid.
        find: *const fn (*anyopaque, RequestType, path: []const u8) ?*const Route,
    };

    const VerbSlots = std.EnumArray(RequestType, ?u32);

    pub fn init(alloc: std.mem.Allocator, dispatcher: *jsonrpc.Dispatcher) Registry {
        return .{ .alloc = alloc, .dispatcher = dispatcher };
    }

    pub fn deinit(self: *Registry) void {
        self.routes.deinit(self.alloc);
        self.path_index.deinit(self.alloc);
    }

    /// Register one endpoint: an HTTP route per declared verb plus the derived
    /// JSON-RPC method(s) on the shared dispatcher (when a non-HTTP transport is
    /// present, matching Moonraker which only derives rpc methods then).
    ///
    /// `def` is comptime so the dotted method names are derived at compile time
    /// into static strings (no startup heap dupes). `ctx`/`handler` stay runtime.
    pub fn registerEndpoint(
        self: *Registry,
        comptime def: ApiDef,
        ctx: *anyopaque,
        handler: HandlerFn,
    ) !void {
        return self.registerEndpointWithRaw(def, ctx, handler, null);
    }

    /// Like `registerEndpoint`, with an optional raw-JSON fast path handler.
    pub fn registerEndpointRaw(
        self: *Registry,
        comptime def: ApiDef,
        ctx: *anyopaque,
        handler: HandlerFn,
        raw_handler: RawHandlerFn,
    ) !void {
        return self.registerEndpointWithRaw(def, ctx, handler, raw_handler);
    }

    fn registerEndpointWithRaw(
        self: *Registry,
        comptime def: ApiDef,
        ctx: *anyopaque,
        handler: HandlerFn,
        raw_handler: ?RawHandlerFn,
    ) !void {
        const multi = comptime (def.methods.len > 1 or def.multi_verb);

        // HTTP routes: one per verb.
        inline for (def.methods) |verb| {
            const idx: u32 = @intCast(self.routes.items.len);
            try self.routes.append(self.alloc, .{
                .path = def.path,
                .method = verb,
                .wrap_result = def.wrap_result,
                .auth_required = def.auth_required,
                .transports = def.transports,
                .ctx = ctx,
                .handler = handler,
                .raw_handler = raw_handler,
                .off_core = def.off_core,
                .identity = comptime jsonrpc.takesIdentity(deriveNameConst(def.path, verb, multi)),
            });
            const slots = try self.path_index.getOrPutValue(self.alloc, def.path, .initFill(null));
            slots.value_ptr.set(verb, idx);
        }

        // JSON-RPC methods: derived only when a non-HTTP transport exists, to
        // mirror Moonraker (`transports != TransportType.HTTP`).
        if (comptime hasNonHttpTransport(def.transports)) {
            const entry: jsonrpc.Entry = .{
                .ctx = ctx,
                .handler = handler,
                .raw_handler = raw_handler,
                .off_core = def.off_core,
                .keeps_turn = def.brief or def.is_remote,
                .auth_required = def.auth_required,
                .verb = def.methods[0],
                .transports = def.transports,
            };
            if (comptime def.is_remote) {
                // Klipper-proxied: one plain dotted method regardless of verbs.
                try self.dispatcher.registerEntry(comptime deriveNameConst(def.path, def.methods[0], false), entry);
            } else {
                inline for (def.methods) |verb| {
                    var verb_entry = entry;
                    verb_entry.verb = verb;
                    try self.dispatcher.registerEntry(comptime deriveNameConst(def.path, verb, multi), verb_entry);
                }
            }
        }
    }

    /// Answer every endpoint registered with `ctx` through `handler`. Routes,
    /// method names, authentication and transports stay. Call before the server
    /// accepts requests.
    pub fn replaceHandlers(self: *Registry, ctx: *anyopaque, handler: HandlerFn) void {
        for (self.routes.items) |*route| if (route.ctx == ctx) {
            route.handler = handler;
            route.raw_handler = null;
        };
        var entries = self.dispatcher.methods.valueIterator();
        while (entries.next()) |entry| if (entry.ctx == ctx) {
            entry.handler = handler;
            entry.raw_handler = null;
        };
    }

    /// A route whose path ends in one Moonraker regex group `(?P<name>.+)`,
    /// with the group name and the captured, non-empty path tail.
    pub const PatternMatch = struct { route: *const Route, name: []const u8, value: []const u8 };

    /// Match `path` against routes ending in `(?P<name>.+)` by prefix. Only
    /// called after `lookup` misses; scans the route list.
    pub fn lookupPattern(self: *Registry, method: RequestType, path: []const u8) ?PatternMatch {
        const open_tag = "(?P<";
        const close_tag = ">.+)";
        for (self.routes.items) |*r| {
            if (r.method != method or !std.mem.endsWith(u8, r.path, close_tag)) continue;
            const open = std.mem.find(u8, r.path, open_tag) orelse continue;
            const prefix = r.path[0..open];
            if (path.len <= prefix.len or !std.mem.startsWith(u8, path, prefix)) continue;
            return .{ .route = r, .name = r.path[open + open_tag.len .. r.path.len - close_tag.len], .value = path[prefix.len..] };
        }
        return null;
    }

    /// Look up a route by (verb, path). Returns null when no match. O(1) via the
    /// path index. A registered path hides that of the fallback for every verb.
    pub fn lookup(self: *Registry, method: RequestType, path: []const u8) ?*const Route {
        const slots = self.path_index.get(path) orelse {
            const fallback = self.fallback orelse return null;
            return fallback.find(fallback.ctx, method, path);
        };
        return &self.routes.items[slots.get(method) orelse return null];
    }
};

fn hasNonHttpTransport(transports: []const TransportType) bool {
    for (transports) |t| {
        if (t != .HTTP) return true;
    }
    return false;
}

// --- tests ---------------------------------------------------------------

fn nameOf(path: []const u8, verb: RequestType, multi: bool) ![]const u8 {
    const S = struct {
        var buf: [max_method_name]u8 = undefined;
    };
    return deriveMethodName(&S.buf, path, verb, multi);
}

test "deriveMethodName: root path maps to dot" {
    try std.testing.expectEqualStrings(".", try nameOf("/", .GET, false));
}

test "deriveMethodName: single verb dotted path" {
    try std.testing.expectEqualStrings("server.info", try nameOf("/server/info", .GET, false));
    try std.testing.expectEqualStrings("server.config", try nameOf("/server/config", .GET, false));
}

test "deriveMethodName: single segment" {
    try std.testing.expectEqualStrings("info", try nameOf("/info", .GET, false));
}

test "deriveMethodName: multi-verb prefixes last segment with get_/post_/delete_" {
    try std.testing.expectEqualStrings("machine.get_device", try nameOf("/machine/device", .GET, true));
    try std.testing.expectEqualStrings("machine.post_device", try nameOf("/machine/device", .POST, true));
    try std.testing.expectEqualStrings("machine.delete_device", try nameOf("/machine/device", .DELETE, true));
}

test "deriveMethodName: multi-verb single segment" {
    try std.testing.expectEqualStrings("get_device", try nameOf("/device", .GET, true));
    try std.testing.expectEqualStrings("delete_device", try nameOf("/device", .DELETE, true));
}

test "deriveMethodName: deep path multi-verb" {
    try std.testing.expectEqualStrings(
        "server.database.post_item",
        try nameOf("/server/database/item", .POST, true),
    );
}

test "deriveMethodName: name too long errors" {
    var small: [4]u8 = undefined;
    try std.testing.expectError(error.NameTooLong, deriveMethodName(&small, "/server/info", .GET, false));
}

fn dummyHandler(_: *anyopaque, params: std.json.Value, _: std.mem.Allocator) anyerror!std.json.Value {
    return params;
}

var _ctx: u8 = 0;

test "registerEndpoint registers HTTP route and JSON-RPC method" {
    const alloc = std.testing.allocator;
    var d = jsonrpc.Dispatcher.init(alloc);
    defer d.deinit();
    var reg = Registry.init(alloc, &d);
    defer reg.deinit();

    try reg.registerEndpoint(
        .{ .path = "/server/info", .methods = &.{.GET} },
        @ptrCast(&_ctx),
        dummyHandler,
    );

    // HTTP route present.
    const r = reg.lookup(.GET, "/server/info");
    try std.testing.expect(r != null);
    try std.testing.expect(reg.lookup(.POST, "/server/info") == null);

    // JSON-RPC method present in the shared dispatcher.
    try std.testing.expect(d.methods.get("server.info") != null);
}

test "registerEndpoint multi-verb registers all routes and methods" {
    const alloc = std.testing.allocator;
    var d = jsonrpc.Dispatcher.init(alloc);
    defer d.deinit();
    var reg = Registry.init(alloc, &d);
    defer reg.deinit();

    try reg.registerEndpoint(
        .{ .path = "/machine/device", .methods = &.{ .GET, .POST, .DELETE } },
        @ptrCast(&_ctx),
        dummyHandler,
    );

    try std.testing.expect(reg.lookup(.GET, "/machine/device") != null);
    try std.testing.expect(reg.lookup(.POST, "/machine/device") != null);
    try std.testing.expect(reg.lookup(.DELETE, "/machine/device") != null);

    try std.testing.expect(d.methods.get("machine.get_device") != null);
    try std.testing.expect(d.methods.get("machine.post_device") != null);
    try std.testing.expect(d.methods.get("machine.delete_device") != null);
}

test "HTTP routes take the caller's identity exactly when their JSON-RPC methods do" {
    const alloc = std.testing.allocator;
    var d = jsonrpc.Dispatcher.init(alloc);
    defer d.deinit();
    var reg = Registry.init(alloc, &d);
    defer reg.deinit();
    inline for (.{
        .{ "/access/user", true, true },
        .{ "/server/database/backup", true, true },
        .{ "/server/database/restore", false, true },
        .{ "/server/database/item", true, false },
        .{ "/printer/print/start", false, true },
        .{ "/printer/print/pause", false, false },
        .{ "/api/files/moonraker/(?P<relative_path>.+)", false, true },
        .{ "/server/info", false, false },
    }) |case| {
        const verbs: []const RequestType = if (case[1]) &.{ .POST, .DELETE } else &.{.POST};
        try reg.registerEndpoint(.{ .path = case[0], .methods = verbs }, @ptrCast(&_ctx), dummyHandler);
        for (verbs) |verb| {
            try std.testing.expectEqual(case[2], reg.lookup(verb, case[0]).?.identity);
            try std.testing.expectEqual(case[2], jsonrpc.takesIdentity(try nameOf(case[0], verb, case[1])));
        }
    }
}

test "registerEndpoint HTTP-only transport derives no JSON-RPC method" {
    const alloc = std.testing.allocator;
    var d = jsonrpc.Dispatcher.init(alloc);
    defer d.deinit();
    var reg = Registry.init(alloc, &d);
    defer reg.deinit();

    try reg.registerEndpoint(
        .{ .path = "/server/info", .methods = &.{.GET}, .transports = &.{.HTTP} },
        @ptrCast(&_ctx),
        dummyHandler,
    );

    try std.testing.expect(reg.lookup(.GET, "/server/info") != null);
    try std.testing.expect(d.methods.get("server.info") == null);
}

test "registerEndpoint gives each JSON-RPC method its verb, auth flag and transports" {
    const alloc = std.testing.allocator;
    var d = jsonrpc.Dispatcher.init(alloc);
    defer d.deinit();
    var reg = Registry.init(alloc, &d);
    defer reg.deinit();

    try reg.registerEndpoint(.{ .path = "/a/b", .methods = &.{ .GET, .DELETE }, .auth_required = false }, @ptrCast(&_ctx), dummyHandler);
    try reg.registerEndpoint(.{ .path = "/a/ws", .methods = &.{.POST}, .transports = &.{.WEBSOCKET} }, @ptrCast(&_ctx), dummyHandler);
    const get = d.methods.get("a.get_b").?;
    try std.testing.expectEqual(RequestType.GET, get.verb);
    try std.testing.expect(!get.auth_required);
    try std.testing.expectEqual(RequestType.DELETE, d.methods.get("a.delete_b").?.verb);
    try std.testing.expectEqual(@as(usize, 4), get.transports.len);
    const ws = d.methods.get("a.ws").?;
    try std.testing.expect(ws.auth_required);
    try std.testing.expectEqualSlices(TransportType, &.{.WEBSOCKET}, ws.transports);
}

test "fuzz_registry: deriveMethodName never crashes and stays in bounds" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var raw: [128]u8 = undefined;
            smith.bytesWithHash(&raw, 0);
            const n = @as(usize, raw[0]) % raw.len;

            // Build a path-ish input from fuzz bytes restricted to a small alphabet
            // including '/' so we exercise segment splitting.
            const alphabet = "abc/";
            var path_buf: [129]u8 = undefined;
            path_buf[0] = '/';
            var len: usize = 1;
            for (raw[0..n]) |b| {
                path_buf[len] = alphabet[b % alphabet.len];
                len += 1;
            }
            const path = path_buf[0..len];

            const verb: RequestType = switch (raw[0] % 3) {
                0 => .GET,
                1 => .POST,
                else => .DELETE,
            };
            const multi = (raw[0] & 1) == 0;

            var out: [max_method_name]u8 = undefined;
            const name = deriveMethodName(&out, path, verb, multi) catch return;
            // Result must be a slice of out.
            try std.testing.expect(@intFromPtr(name.ptr) >= @intFromPtr(&out));
            try std.testing.expect(name.len <= out.len);
        }
    }.run, .{});
}

test "fuzz_registry: registerEndpoint then lookup is consistent" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            const alloc = std.heap.smp_allocator;
            var raw: [32]u8 = undefined;
            smith.bytesWithHash(&raw, 0);

            var d = jsonrpc.Dispatcher.init(alloc);
            defer d.deinit();
            var reg = Registry.init(alloc, &d);
            defer reg.deinit();

            // Fixed valid path; vary the method set. registerEndpoint takes a
            // comptime def, so select the literal set via an inline switch.
            switch (raw[0] % 4) {
                inline 0...3 => |k| {
                    const methods: []const RequestType = comptime switch (k) {
                        0 => &.{.GET},
                        1 => &.{ .GET, .POST },
                        2 => &.{ .GET, .POST, .DELETE },
                        else => &.{.POST},
                    };
                    reg.registerEndpoint(.{ .path = "/server/x", .methods = methods }, @ptrCast(&_ctx), dummyHandler) catch return;
                    for (methods) |verb| {
                        try std.testing.expect(reg.lookup(verb, "/server/x") != null);
                    }
                },
                else => unreachable,
            }
        }
    }.run, .{});
}

test "fuzz lookupPattern: arbitrary paths never crash and matches stay in-bounds" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            const alloc = std.testing.allocator;
            var d = jsonrpc.Dispatcher.init(alloc);
            defer d.deinit();
            var reg = Registry.init(alloc, &d);
            defer reg.deinit();
            var dummy: u8 = 0;
            const H = struct {
                fn h(_: *anyopaque, _: std.json.Value, _: std.mem.Allocator) anyerror!std.json.Value {
                    return .null;
                }
            };
            try reg.registerEndpoint(.{ .path = "/api/files/moonraker/(?P<relative_path>.+)", .methods = &.{ .GET, .POST }, .transports = &.{.HTTP} }, &dummy, H.h);
            try reg.registerEndpoint(.{ .path = "/server/files/(?P<path>.+)", .methods = &.{.DELETE}, .transports = &.{.HTTP} }, &dummy, H.h);
            try reg.registerEndpoint(.{ .path = "/server/info", .methods = &.{.GET}, .transports = &.{.HTTP} }, &dummy, H.h);
            const prefixes = [_][]const u8{ "/api/files/moonraker/", "/api/files/moonraker", "/api/files/", "/server/files/", "/server/", "/" };
            var path_buf: [512]u8 = undefined;
            var path_len: usize = 0;
            if (smith.value(bool)) {
                const prefix = prefixes[smith.valueRangeAtMostWithHash(u8, 0, prefixes.len - 1, 1)];
                @memcpy(path_buf[0..prefix.len], prefix);
                path_len = prefix.len;
            }
            const tail_len = smith.valueRangeAtMostWithHash(u16, 0, @intCast(path_buf.len - path_len), 2);
            smith.bytesWithHash(path_buf[path_len..][0..tail_len], 3);
            if (smith.value(bool)) {
                for (path_buf[path_len..][0..tail_len]) |*b| if (b.* == 0) {
                    b.* = '/';
                };
            }
            const path = path_buf[0 .. path_len + tail_len];
            const verb: RequestType = switch (smith.valueRangeAtMostWithHash(u8, 0, 2, 4)) {
                0 => .GET,
                1 => .POST,
                else => .DELETE,
            };
            const match = reg.lookupPattern(verb, path) orelse return;
            try std.testing.expect(match.route.method == verb);
            try std.testing.expect(std.mem.endsWith(u8, match.route.path, ">.+)"));
            try std.testing.expect(match.name.len > 0);
            try std.testing.expect(match.value.len > 0);
            try std.testing.expect(@intFromPtr(match.value.ptr) >= @intFromPtr(&path[0]));
            try std.testing.expect(@intFromPtr(match.value.ptr) + match.value.len == @intFromPtr(&path[0]) + path.len);
            const group_open = std.mem.findPos(u8, match.route.path, 0, "(?P<").?;
            try std.testing.expectEqual(group_open, @intFromPtr(match.value.ptr) - @intFromPtr(&path[0]));
            try std.testing.expect(std.mem.startsWith(u8, path, match.route.path[0..group_open]));
            try std.testing.expectEqualStrings(match.route.path[group_open + "(?P<".len .. match.route.path.len - ">.+)".len], match.name);
            if (reg.lookup(verb, path)) |exact| {
                try std.testing.expect(exact != match.route);
            }
        }
    }.run, .{});
}
test "lookupPattern captures the tail of a (?P<name>.+) route" {
    const jsonrpc_mod = @import("../jsonrpc.zig");
    var d = jsonrpc_mod.Dispatcher.init(std.testing.allocator);
    defer d.deinit();
    var reg = Registry.init(std.testing.allocator, &d);
    defer reg.deinit();
    var dummy: u8 = 0;
    const H = struct {
        fn h(_: *anyopaque, _: std.json.Value, _: std.mem.Allocator) anyerror!std.json.Value {
            return .null;
        }
    };
    try reg.registerEndpoint(.{ .path = "/api/files/moonraker/(?P<relative_path>.+)", .methods = &.{.POST}, .transports = &.{.HTTP} }, &dummy, H.h);
    const m = reg.lookupPattern(.POST, "/api/files/moonraker/gcodes/a b.gcode").?;
    try std.testing.expectEqualStrings("relative_path", m.name);
    try std.testing.expectEqualStrings("gcodes/a b.gcode", m.value);
    // `.+` needs at least one character, and the verb must match.
    try std.testing.expect(reg.lookupPattern(.POST, "/api/files/moonraker/") == null);
    try std.testing.expect(reg.lookupPattern(.GET, "/api/files/moonraker/gcodes/a.gcode") == null);
    try std.testing.expect(reg.lookupPattern(.POST, "/api/files/other/a") == null);
}
