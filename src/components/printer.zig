//! Printer (`printer.*`) endpoints that Moonraker proxies to Klippy over the
//! unix-domain socket.
//!
//!   POST /printer/print/start       → printer.print.start   (param: filename)
//!   POST /printer/print/pause       → printer.print.pause
//!   POST /printer/print/resume      → printer.print.resume
//!   POST /printer/print/cancel      → printer.print.cancel
//!   POST /printer/restart           → printer.restart
//!   POST /printer/firmware_restart  → printer.firmware_restart
//!   POST /printer/emergency_stop   → printer.emergency_stop
//!
//! In real Moonraker these endpoints are registered by `klippy_apis.py`
//! (see components/klippy_apis.py:56-71) and ultimately funnel a gcode/restart
//! request through `KlippyConnection.request`. That method begins with:
//!
//!     if not self.is_connected():
//!         raise ServerError("Klippy Host not connected", 503)
//!
//! (vendor/moonraker/moonraker/components/klippy_connection.py:605-607).
//!
//! Phobos has a real Klippy connection (klippy_connection.zig). Rather than
//! dynamically registering these only when Klippy connects (as Moonraker does
//! via `_request_endpoints`), phobos registers them STATICALLY so they always
//! appear in the API surface; each handler proxies the request to Klippy when
//! connected, and returns Moonraker's exact disconnected error — a 503
//! `ServerError` "Klippy Host not connected" — only when Klippy is absent or
//! disconnected.
//!
//! Disconnected-error surfacing:
//!   * HTTP   → status 503, body {"error":{"code":503,"message":"Klippy Host not connected"}}
//!     (AuthorizedRequestHandler.write_error: {"code": status, "message": reason}).
//!   * JSON-RPC → {"error":{"code":503,"message":"Klippy Host not connected"}}
//!     (JsonRPC.execute_method maps ServerError.status_code verbatim unless it is
//!     404 → -32601 or 401 → -32602; 503 stays 503 — common.py:846-852).
//!
//! When Klippy is down the handlers return `error.KlippyDisconnected`, which the
//! transports map to the 503 shape above (see transport/http.zig / jsonrpc.zig).

const std = @import("std");
const registry = @import("../server/registry.zig");
const confighelper = @import("../config/confighelper.zig");
const jsonrpc = @import("../jsonrpc.zig");
const webreq = @import("../json/params.zig");

const Registry = registry.Registry;
const RequestType = registry.RequestType;
const KlippyCtx = @import("klippy_connection.zig").KlippyCtx;
const JobStateCtx = @import("job_state.zig").JobStateCtx;
const sanitizePrintFilename = @import("print_config.zig").sanitizePrintFilename;
const print_start = @import("print_start.zig");

const print_config_component = @import("print_config.zig");
pub const PrintConfig = print_config_component.PrintConfig;

/// Holds an optional pointer to the Klippy connection; handlers proxy to Klippy
/// when connected, else short-circuit with the disconnected error.
pub const PrinterCtx = struct {
    print_config: PrintConfig = .{},
    /// Latest print_stats. A start is refused while this is printing or paused.
    job_state: ?*JobStateCtx = null,
    /// Optional pointer to the Klippy connection; set by App after init.
    /// When non-null and Klippy is connected, handlers proxy to Klippy.
    klippy: ?*KlippyCtx = null,
    /// Forge-X `[klippy_apis] hidden_objects`. Dropped from `objects/list`.
    hidden_objects: [][]const u8 = &.{},
    hidden_owned: bool = false,
    /// Stable storage for the standard Klipper-proxied endpoint descriptors.
    /// Populated by `registerPrinter`; the registry holds pointers into this
    /// array, so it must live as long as the PrinterCtx (App owns both).
    proxies: [proxy_specs.len]ProxyEndpoint = undefined,

    /// One object name per line. Replaces any previous list.
    pub fn setHiddenObjects(self: *PrinterCtx, alloc: std.mem.Allocator, text: []const u8) !void {
        const owned = try confighelper.dupeLines(alloc, text);
        if (self.hidden_owned) confighelper.freeLines(alloc, self.hidden_objects);
        self.hidden_objects = owned;
        self.hidden_owned = true;
    }

    fn queryResult(self: *const PrinterCtx, alloc: std.mem.Allocator, value: std.json.Value) !std.json.Value {
        return if (self.print_config.profile == .forge_x) value else filterHiddenQuery(alloc, value, self.hidden_objects);
    }

    pub fn deinit(self: *PrinterCtx, alloc: std.mem.Allocator) void {
        if (!self.hidden_owned) return;
        confighelper.freeLines(alloc, self.hidden_objects);
        self.hidden_objects = &.{};
        self.hidden_owned = false;
    }
};

/// Drop hidden names from an `objects/list` result `{"objects":[...]}`.
/// Other shapes are returned unchanged.
pub fn filterObjectList(alloc: std.mem.Allocator, value: std.json.Value, hidden: []const []const u8) !std.json.Value {
    if (hidden.len == 0 or value != .object) return value;
    const objects = value.object.get("objects") orelse return value;
    if (objects != .array) return value;
    var kept: std.json.Array = .init(alloc);
    for (objects.array.items) |item| {
        if (item != .string) {
            try kept.append(item);
            continue;
        }
        var skip = false;
        for (hidden) |name| {
            if (std.mem.eql(u8, name, item.string)) {
                skip = true;
                break;
            }
        }
        if (!skip) try kept.append(item);
    }
    var out: std.json.ObjectMap = .empty;
    var it = value.object.iterator();
    while (it.next()) |e| {
        if (std.mem.eql(u8, e.key_ptr.*, "objects")) {
            try out.put(alloc, e.key_ptr.*, .{ .array = kept });
        } else {
            try out.put(alloc, e.key_ptr.*, e.value_ptr.*);
        }
    }
    return .{ .object = out };
}

/// Drop hidden object names from an `objects/query` result. Klippy puts them
/// under `status`. A bare object map is filtered at the top level.
pub fn filterHiddenQuery(alloc: std.mem.Allocator, value: std.json.Value, hidden: []const []const u8) !std.json.Value {
    if (hidden.len == 0 or value != .object) return value;
    const status_key: []const u8 = if (value.object.get("status") != null) "status" else "";
    const target = if (status_key.len == 0) value else value.object.get("status").?;
    if (target != .object) return value;
    var kept: std.json.ObjectMap = .empty;
    var it = target.object.iterator();
    while (it.next()) |e| {
        var skip = false;
        for (hidden) |name| {
            if (std.mem.eql(u8, name, e.key_ptr.*)) {
                skip = true;
                break;
            }
        }
        if (!skip) try kept.put(alloc, e.key_ptr.*, e.value_ptr.*);
    }
    if (status_key.len == 0) return .{ .object = kept };
    var out: std.json.ObjectMap = .empty;
    var oit = value.object.iterator();
    while (oit.next()) |e| {
        if (std.mem.eql(u8, e.key_ptr.*, "status")) {
            try out.put(alloc, e.key_ptr.*, .{ .object = kept });
        } else try out.put(alloc, e.key_ptr.*, e.value_ptr.*);
    }
    return .{ .object = out };
}

/// The params object sent to Klippy for a proxied request: the client's
/// arguments without the keys a transport injects. Klippy expects an object, so
/// other shapes become an empty one.
///
/// objects/query (`wrap_objects`) takes `{"objects":{name: null | [fields]}}`.
/// An HTTP GET arrives as flat query keys (?heater_bed&toolhead=pos), parsed
/// into {"heater_bed":"","toolhead":"pos"}, and is translated here.
fn klippyParams(alloc: std.mem.Allocator, params: std.json.Value, wrap_objects: bool) !std.json.Value {
    var sent: std.json.ObjectMap = .empty;
    if (params != .object) return .{ .object = sent };
    const flat = wrap_objects and !params.object.contains("objects");
    var it = params.object.iterator();
    while (it.next()) |e| {
        if (jsonrpc.isTransportKey(e.key_ptr.*)) continue;
        var value = e.value_ptr.*;
        if (flat) value = if (value == .string and value.string.len > 0) fields: {
            var fields: std.json.Array = .init(alloc);
            var parts = std.mem.splitScalar(u8, value.string, ',');
            while (parts.next()) |part| try fields.append(.{ .string = part });
            break :fields .{ .array = fields };
        } else .null;
        try sent.put(alloc, e.key_ptr.*, value);
    }
    if (!flat) return .{ .object = sent };
    var wrapped: std.json.ObjectMap = .empty;
    try wrapped.put(alloc, "objects", .{ .object = sent });
    return .{ .object = wrapped };
}

/// One Klipper-proxied endpoint (Moonraker `is_remote=True`). `endpoint` is the
/// Klippy-side path with slashes (e.g. "objects/query"); `parent` supplies the
/// live Klippy handle at call time.
pub const ProxyEndpoint = struct {
    parent: *PrinterCtx = undefined,
    endpoint: []const u8 = "",
    /// Read-only proxy (objects/query, objects/list, info, ...): dispatched
    /// off-Core on BOTH transports (the dispatcher + REST path skip the lock for
    /// the matching route/method), so the Klippy round-trip uses the no-Core path
    /// and concurrent reads run in parallel. Writes keep Core for ordering.
    off_core: bool = false,

    fn proxyReq(self: *const ProxyEndpoint, k: *KlippyCtx, client: std.json.Value, sent: std.json.Value, alloc: std.mem.Allocator) anyerror!std.json.Value {
        const result = if (self.off_core) k.requestOffCore(self.endpoint, sent, alloc) else k.request(self.endpoint, sent, alloc);
        return result catch |err| switch (err) {
            error.KlippyRequestFailed => return k.rejectClient(alloc, client),
            else => |e| return e,
        };
    }

    /// Generic proxy handler: forward the request verbatim to Klippy and return
    /// its result. Returns the disconnected error when Klippy is absent, exactly
    /// like the dedicated handlers above.
    pub fn handle(ctx: *anyopaque, params: std.json.Value, alloc: std.mem.Allocator) anyerror!std.json.Value {
        const self: *ProxyEndpoint = @ptrCast(@alignCast(ctx));
        const k = self.parent.klippy orelse return error.KlippyDisconnected;
        if (!k.isConnected()) return error.KlippyDisconnected;
        // A subscription belongs to a WebSocket connection, whose transport
        // handles it. Proxying a bare subscribe would replace phobos's own
        // Klippy subscription (klippy_connection.py:622-626).
        if (std.mem.eql(u8, self.endpoint, "objects/subscribe")) return error.NoSubscriptionConnection;

        const wraps_objects = std.mem.eql(u8, self.endpoint, "objects/query");
        const result = try self.proxyReq(k, params, try klippyParams(alloc, params, wraps_objects), alloc);
        if (std.mem.eql(u8, self.endpoint, "objects/list")) {
            return filterObjectList(alloc, result, self.parent.hidden_objects);
        }
        if (wraps_objects) return self.parent.queryResult(alloc, result);
        return result;
    }
};

/// The standard set of Klipper-proxied endpoints Moonraker registers from
/// Klippy's `list_endpoints` (minus RESERVED_ENDPOINTS). These match the
/// documented `vendor/moonraker/docs/external_api/printer.md` surface and the set a real Klippy
/// reports. Each is registered with `is_remote=true`: GET|POST HTTP route, one
/// plain dotted JSON-RPC method (`printer.<dotted endpoint>`).
const ProxySpec = struct { path: []const u8, methods: []const RequestType, endpoint: []const u8, off_core: bool = false };
const proxy_specs = [_]ProxySpec{
    .{ .path = "/printer/info", .methods = &.{ .GET, .POST }, .endpoint = "info", .off_core = true },
    .{ .path = "/printer/objects/list", .methods = &.{ .GET, .POST }, .endpoint = "objects/list", .off_core = true },
    .{ .path = "/printer/objects/query", .methods = &.{ .GET, .POST }, .endpoint = "objects/query", .off_core = true },
    .{ .path = "/printer/objects/subscribe", .methods = &.{ .GET, .POST }, .endpoint = "objects/subscribe" },
    .{ .path = "/printer/query_endstops/status", .methods = &.{ .GET, .POST }, .endpoint = "query_endstops/status", .off_core = true },
    .{ .path = "/printer/gcode/script", .methods = &.{ .GET, .POST }, .endpoint = "gcode/script" },
    .{ .path = "/printer/gcode/help", .methods = &.{ .GET, .POST }, .endpoint = "gcode/help", .off_core = true },
};

// ---------------------------------------------------------------------------
// Handlers
//
// All seven proxy to Klippy in Moonraker. With no Klippy connection every one
// returns the disconnected error. When connected, they call through to the
// Klippy socket via `KlippyCtx.request()`.
// ---------------------------------------------------------------------------

/// POST /printer/print/start → printer.print.start
/// Moonraker: klippy_apis.start_print(filename) → gcode/script SDCARD_PRINT_FILE.
pub fn handlePrintStart(ctx: *anyopaque, params: std.json.Value, alloc: std.mem.Allocator) anyerror!std.json.Value {
    const self: *PrinterCtx = @ptrCast(@alignCast(ctx));
    const k = self.klippy orelse return error.KlippyDisconnected;
    const filename = (try webreq.optional([]const u8, params, "filename")) orelse return error.MissingFilename;
    const printable = try self.print_config.printFilename(alloc, filename);
    defer if (printable.ptr != filename.ptr) alloc.free(printable);
    // The upload already started this file. Orca sends the name again and
    // treats any error as a failed upload, so the repeat is a success.
    if (k.repeatPrint(printable)) return .{ .string = "ok" };
    if (self.job_state) |state| if (state.isActive()) return error.PrinterBusy;
    return print_start.startPrint(k, printable, alloc, self.print_config) catch |err| switch (err) {
        error.KlippyRequestFailed => return k.rejectClient(alloc, params),
        else => |e| return e,
    };
}

/// Re-export: the implementation lives in `print_start.zig` so
/// `file_manager` can start-or-queue without importing this endpoint module.
pub const startPrint = print_start.startPrint;

fn klippyRequest(ctx: *anyopaque, params: std.json.Value, alloc: std.mem.Allocator, method: []const u8, script: ?[]const u8) anyerror!std.json.Value {
    const self: *PrinterCtx = @ptrCast(@alignCast(ctx));
    const k = self.klippy orelse return error.KlippyDisconnected;
    if (!k.isConnected()) return error.KlippyDisconnected;
    var sent = try std.json.ObjectMap.init(alloc, &.{}, &.{});
    if (script) |s| try sent.put(alloc, "script", .{ .string = s });
    return k.request(method, .{ .object = sent }, alloc) catch |err| switch (err) {
        error.KlippyRequestFailed => return k.rejectClient(alloc, params),
        else => |e| return e,
    };
}

/// POST /printer/print/pause → printer.print.pause (pause_resume/pause).
pub fn handlePrintPause(ctx: *anyopaque, params: std.json.Value, alloc: std.mem.Allocator) anyerror!std.json.Value {
    return klippyRequest(ctx, params, alloc, "pause_resume/pause", null);
}

/// POST /printer/print/resume → printer.print.resume (pause_resume/resume).
pub fn handlePrintResume(ctx: *anyopaque, params: std.json.Value, alloc: std.mem.Allocator) anyerror!std.json.Value {
    return klippyRequest(ctx, params, alloc, "pause_resume/resume", null);
}

/// POST /printer/print/cancel → printer.print.cancel (pause_resume/cancel).
pub fn handlePrintCancel(ctx: *anyopaque, params: std.json.Value, alloc: std.mem.Allocator) anyerror!std.json.Value {
    return klippyRequest(ctx, params, alloc, "pause_resume/cancel", null);
}

/// Klippy often closes its socket before it answers a restart. A connection
/// lost during the request therefore means the restart began (klippy_apis.py
/// do_restart).
fn restart(ctx: *anyopaque, params: std.json.Value, alloc: std.mem.Allocator, script: []const u8) anyerror!std.json.Value {
    return klippyRequest(ctx, params, alloc, "gcode/script", script) catch |err| switch (err) {
        error.KlippyConnectionLost => return .{ .string = "ok" },
        else => |e| return e,
    };
}

/// POST /printer/restart → printer.restart (gcode/script RESTART).
pub fn handleRestart(ctx: *anyopaque, params: std.json.Value, alloc: std.mem.Allocator) anyerror!std.json.Value {
    return restart(ctx, params, alloc, "RESTART");
}

/// POST /printer/firmware_restart → printer.firmware_restart (gcode/script FIRMWARE_RESTART).
pub fn handleFirmwareRestart(ctx: *anyopaque, params: std.json.Value, alloc: std.mem.Allocator) anyerror!std.json.Value {
    return restart(ctx, params, alloc, "FIRMWARE_RESTART");
}

/// POST /printer/emergency_stop → printer.emergency_stop.
pub fn handleEmergencyStop(ctx: *anyopaque, params: std.json.Value, alloc: std.mem.Allocator) anyerror!std.json.Value {
    return klippyRequest(ctx, params, alloc, "emergency_stop", null);
}

// --- Registration ---

pub fn registerPrinter(reg: *Registry, ctx: *PrinterCtx) !void {
    const c: *anyopaque = @ptrCast(ctx);

    try reg.registerEndpoint(
        .{ .path = "/printer/print/start", .methods = &.{.POST} },
        c,
        handlePrintStart,
    );
    try reg.registerEndpoint(
        .{ .path = "/printer/print/pause", .methods = &.{.POST} },
        c,
        handlePrintPause,
    );
    try reg.registerEndpoint(
        .{ .path = "/printer/print/resume", .methods = &.{.POST} },
        c,
        handlePrintResume,
    );
    try reg.registerEndpoint(
        .{ .path = "/printer/print/cancel", .methods = &.{.POST} },
        c,
        handlePrintCancel,
    );
    try reg.registerEndpoint(
        .{ .path = "/printer/restart", .methods = &.{.POST} },
        c,
        handleRestart,
    );
    try reg.registerEndpoint(
        .{ .path = "/printer/firmware_restart", .methods = &.{.POST} },
        c,
        handleFirmwareRestart,
    );
    try reg.registerEndpoint(
        .{ .path = "/printer/emergency_stop", .methods = &.{.POST} },
        c,
        handleEmergencyStop,
    );

    // Standard Klipper-proxied endpoints (is_remote). info / objects.* /
    // gcode.* / query_endstops.status. Each forwards to Klippy verbatim and
    // returns the 503 disconnected shape when Klippy is absent.
    inline for (proxy_specs, 0..) |spec, i| {
        ctx.proxies[i] = .{ .parent = ctx, .endpoint = spec.endpoint, .off_core = spec.off_core };
        try reg.registerEndpoint(
            .{ .path = spec.path, .methods = spec.methods, .is_remote = true, .off_core = spec.off_core },
            @ptrCast(&ctx.proxies[i]),
            ProxyEndpoint.handle,
        );
    }
}

// --- Tests ---

const testing = std.testing;

const all_handlers = [_]registry.HandlerFn{
    handlePrintStart,
    handlePrintPause,
    handlePrintResume,
    handlePrintCancel,
    handleRestart,
    handleFirmwareRestart,
    handleEmergencyStop,
};

test "filterObjectList drops hidden_objects from objects/list" {
    var ctx = PrinterCtx{};
    defer ctx.deinit(testing.allocator);
    try ctx.setHiddenObjects(testing.allocator, "output_pin level_h1\noutput_pin power_off\n");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const parsed = try std.json.parseFromSlice(std.json.Value, arena.allocator(),
        \\{"objects":["webhooks","output_pin level_h1","heater_bed","output_pin power_off"]}
    , .{});
    const filtered = try filterObjectList(arena.allocator(), parsed.value, ctx.hidden_objects);
    const items = filtered.object.get("objects").?.array.items;
    try testing.expectEqual(@as(usize, 2), items.len);
    try testing.expectEqualStrings("webhooks", items[0].string);
    try testing.expectEqualStrings("heater_bed", items[1].string);
}

test "filterHiddenQuery drops hidden names from status and keeps eventtime" {
    const hidden = [_][]const u8{"output_pin level_h1"};
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const parsed = try std.json.parseFromSlice(std.json.Value, arena.allocator(),
        \\{"status":{"output_pin level_h1":{"value":1},"heater_bed":{"temperature":20}},"eventtime":1.5}
    , .{});
    const filtered = try filterHiddenQuery(arena.allocator(), parsed.value, &hidden);
    const status = filtered.object.get("status").?.object;
    try testing.expect(status.get("output_pin level_h1") == null);
    try testing.expect(status.get("heater_bed") != null);
    try testing.expect(filtered.object.get("eventtime") != null);
}

test "Forge-X filters object lists while preserving queried hidden objects" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var ctx: PrinterCtx = .{};
    defer ctx.deinit(testing.allocator);
    try ctx.setHiddenObjects(testing.allocator, "output_pin private");
    const value = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"status\":{\"output_pin private\":{\"value\":1},\"heater_bed\":{}},\"eventtime\":123}", .{});
    const upstream = try ctx.queryResult(a, value);
    try testing.expect(!upstream.object.get("status").?.object.contains("output_pin private"));
    ctx.print_config.profile = .forge_x;
    const forge = try ctx.queryResult(a, value);
    try testing.expect(forge.object.get("status").?.object.contains("output_pin private"));
    const list = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"objects\":[\"output_pin private\",\"heater_bed\"]}", .{});
    const filtered = try filterObjectList(a, list, ctx.hidden_objects);
    try testing.expectEqual(@as(usize, 1), filtered.object.get("objects").?.array.items.len);
}

test "every printer handler returns KlippyDisconnected" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var ctx = PrinterCtx{};
    for (all_handlers) |h| {
        try testing.expectError(error.KlippyDisconnected, h(@ptrCast(&ctx), .null, arena.allocator()));
    }
}

test "printer handlers ignore params and still error" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var ctx = PrinterCtx{};

    const p = try std.json.parseFromSlice(std.json.Value, a, "{\"filename\":\"a.gcode\"}", .{});
    try testing.expectError(error.KlippyDisconnected, handlePrintStart(@ptrCast(&ctx), p.value, a));
}

test "registerPrinter wires all seven routes and JSON-RPC methods" {
    const alloc = testing.allocator;

    var d = jsonrpc.Dispatcher.init(alloc);
    defer d.deinit();
    var reg = Registry.init(alloc, &d);
    defer reg.deinit();

    var ctx = PrinterCtx{};
    try registerPrinter(&reg, &ctx);

    const paths = [_][]const u8{
        "/printer/print/start",
        "/printer/print/pause",
        "/printer/print/resume",
        "/printer/print/cancel",
        "/printer/restart",
        "/printer/firmware_restart",
        "/printer/emergency_stop",
    };
    for (paths) |p| {
        try testing.expect(reg.lookup(.POST, p) != null);
    }

    const rpc_methods = [_][]const u8{
        "printer.print.start",
        "printer.print.pause",
        "printer.print.resume",
        "printer.print.cancel",
        "printer.restart",
        "printer.firmware_restart",
        "printer.emergency_stop",
    };
    for (rpc_methods) |m| {
        try testing.expect(d.methods.get(m) != null);
    }

    // Klipper-proxied (is_remote): single dotted method, GET+POST HTTP routes.
    const proxied = [_][]const u8{
        "printer.info",
        "printer.objects.list",
        "printer.objects.query",
        "printer.objects.subscribe",
        "printer.query_endstops.status",
        "printer.gcode.script",
        "printer.gcode.help",
    };
    for (proxied) |m| {
        try testing.expect(d.methods.get(m) != null);
    }
    // is_remote endpoints answer both GET and POST on the same path.
    try testing.expect(reg.lookup(.GET, "/printer/objects/query") != null);
    try testing.expect(reg.lookup(.POST, "/printer/objects/query") != null);
    // ...but must NOT produce verb-prefixed method names.
    try testing.expect(d.methods.get("printer.objects.get_query") == null);
    try testing.expect(d.methods.get("printer.objects.post_query") == null);
}

test "handlePrintStart: filename sanitization strips leading slash and escapes quotes" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var ctx = PrinterCtx{};

    // Leading-slash stripping: "/foo.gcode" → "foo.gcode"
    // Quote escaping: "test\"file.gcode" → "test\\\"file.gcode"
    const p = try std.json.parseFromSlice(std.json.Value, a, "{\"filename\":\"/test\\\"file.gcode\"}", .{});
    try testing.expectError(error.KlippyDisconnected, handlePrintStart(@ptrCast(&ctx), p.value, a));
}

test "handlePrintStart requires a filename" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var k = KlippyCtx{ .gpa = testing.allocator, .bus = undefined, .uds_path = "" };
    k.connected.store(true, .release);
    var ctx = PrinterCtx{ .klippy = &k };
    const Case = struct { []const u8, anyerror };
    for ([_]Case{
        .{ "null", error.MissingFilename },
        .{ "{}", error.MissingFilename },
        .{ "{\"filename\":null}", error.InvalidParams },
        .{ "{\"filename\":7}", error.InvalidParams },
        .{ "{\"filename\":\"a.gcode\"}", error.KlippyDisconnected },
    }) |case| {
        const params = try std.json.parseFromSliceLeaky(std.json.Value, a, case[0], .{});
        try testing.expectError(case[1], handlePrintStart(@ptrCast(&ctx), params, a));
    }
}

test "handleEmergencyStop: returns KlippyDisconnected without klippy" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var ctx = PrinterCtx{};
    try testing.expectError(error.KlippyDisconnected, handleEmergencyStop(@ptrCast(&ctx), .null, arena.allocator()));
}

test "ProxyEndpoint.handle: returns KlippyDisconnected without klippy" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var ctx = PrinterCtx{};
    var pe = ProxyEndpoint{ .parent = &ctx, .endpoint = "objects/query", .off_core = true };
    // Non-object params.
    try testing.expectError(error.KlippyDisconnected, ProxyEndpoint.handle(@ptrCast(&pe), .null, a));
    // Object params with an injected _method marker.
    const p = try std.json.parseFromSlice(std.json.Value, a, "{\"_method\":\"GET\",\"objects\":{}}", .{});
    try testing.expectError(error.KlippyDisconnected, ProxyEndpoint.handle(@ptrCast(&pe), p.value, a));
}

test "ProxyEndpoint.handle: connectionless objects/subscribe is refused, never proxied" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // No io and no stream: a proxied request would fail with KlippyDisconnected.
    var k = KlippyCtx{ .gpa = testing.allocator, .bus = undefined, .uds_path = "" };
    k.connected.store(true, .release);
    var ctx = PrinterCtx{ .klippy = &k };
    var pe = ProxyEndpoint{ .parent = &ctx, .endpoint = "objects/subscribe" };
    for ([_][]const u8{ "{\"objects\":{\"toolhead\":null}}", "{\"_method\":\"GET\",\"toolhead\":\"position\"}", "null" }) |raw| {
        const p = try std.json.parseFromSlice(std.json.Value, a, raw, .{});
        try testing.expectError(error.NoSubscriptionConnection, ProxyEndpoint.handle(@ptrCast(&pe), p.value, a));
    }
    // Other endpoints still proxy.
    pe = .{ .parent = &ctx, .endpoint = "objects/query", .off_core = true };
    try testing.expectError(error.KlippyDisconnected, ProxyEndpoint.handle(@ptrCast(&pe), .null, a));
}

test "klippyParams drops transport keys and wraps a flat objects query" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const Case = struct { []const u8, bool, []const u8 };
    for ([_]Case{
        .{ "null", false, "{}" },
        .{ "[1]", true, "{}" },
        .{ "{\"_method\":\"POST\",\"_idempotency_key\":\"k\",\"_connection_id\":3,\"script\":\"M105\"}", false, "{\"script\":\"M105\"}" },
        .{ "{\"_method\":\"GET\",\"_idempotency_key\":\"k\",\"heater_bed\":\"\",\"toolhead\":\"position,status\"}", true, "{\"objects\":{\"heater_bed\":null,\"toolhead\":[\"position\",\"status\"]}}" },
        .{ "{\"_method\":\"POST\",\"_connection_id\":3,\"objects\":{\"toolhead\":null}}", true, "{\"objects\":{\"toolhead\":null}}" },
        .{ "{\"_method\":\"GET\"}", true, "{\"objects\":{}}" },
    }) |case| {
        const params = try std.json.parseFromSliceLeaky(std.json.Value, a, case[0], .{});
        const sent = try std.json.Stringify.valueAlloc(a, try klippyParams(a, params, case[1]), .{});
        try testing.expectEqualStrings(case[2], sent);
    }
}

test "fuzz klippyParams: no transport key reaches Klippy" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            var buf: [16]u8 = undefined;
            smith.bytesWithHash(&buf, 0);
            const keys = [_][]const u8{ "_method", "_idempotency_key", "_connection_id", "_current_user", "_remote_ip", "objects", "toolhead" };
            var params: std.json.ObjectMap = .empty;
            for (buf[0..8]) |b| try params.put(a, keys[b % keys.len], if (b & 0x80 != 0) .{ .string = buf[8..] } else .null);
            const wrap = buf[8] & 1 != 0;
            const sent = (try klippyParams(a, .{ .object = params }, wrap)).object;
            const names = if (wrap and !params.contains("objects")) sent.get("objects").?.object else sent;
            for (names.keys()) |key| try testing.expect(!jsonrpc.isTransportKey(key));
            try testing.expectEqual(params.contains("toolhead"), names.contains("toolhead"));
        }
    }.run, .{});
}

test "fuzz ProxyEndpoint.handle: arbitrary params never crash, always KlippyDisconnected" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            var ctx = PrinterCtx{};
            var pe = ProxyEndpoint{ .parent = &ctx, .endpoint = "objects/query", .off_core = true };

            var buf: [16]u8 = undefined;
            smith.bytesWithHash(&buf, 0);
            const strs = [_][]const u8{
                "null",    "{}",      "{\"_method\":\"POST\"}", "{\"objects\":{\"toolhead\":null}}",
                "[1,2,3]", "\"raw\"", "42",                     "{\"_method\":\"GET\",\"a\":1}",
            };
            const p = std.json.parseFromSlice(std.json.Value, a, strs[buf[0] % strs.len], .{}) catch return;
            try testing.expectError(error.KlippyDisconnected, ProxyEndpoint.handle(@ptrCast(&pe), p.value, a));
        }
    }.run, .{});
}

// --- Fuzz tests ---

test "fuzz printer handlers: arbitrary params never crash, always KlippyDisconnected" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            var ctx = PrinterCtx{};

            var buf: [16]u8 = undefined;
            smith.bytesWithHash(&buf, 0);

            const strs = [_][]const u8{
                "null",
                "{}",
                "{\"filename\":\"x.gcode\"}",
                "[1,2,3]",
                "\"raw\"",
                "42",
            };
            const p = std.json.parseFromSlice(std.json.Value, a, strs[buf[0] % strs.len], .{}) catch return;

            const h = all_handlers[buf[1] % all_handlers.len];
            try testing.expectError(error.KlippyDisconnected, h(@ptrCast(&ctx), p.value, a));
        }
    }.run, .{});
}

test "sanitizePrintFilename: strips one leading slash and escapes quotes" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try testing.expectEqualStrings("a.gcode", try sanitizePrintFilename(a, "a.gcode"));
    try testing.expectEqualStrings("a.gcode", try sanitizePrintFilename(a, "/a.gcode"));
    // Only one leading slash is stripped.
    try testing.expectEqualStrings("/a.gcode", try sanitizePrintFilename(a, "//a.gcode"));
    try testing.expectEqualStrings("", try sanitizePrintFilename(a, "/"));
    try testing.expectEqualStrings("a\\\"b", try sanitizePrintFilename(a, "a\"b"));
    try testing.expectEqualStrings("\\\"\\\"", try sanitizePrintFilename(a, "\"\""));
    // Backslashes are escaped too: a literal \ must not combine with a
    // following quote, and a trailing \ must not escape the closing quote.
    try testing.expectEqualStrings("a\\\\b.gcode", try sanitizePrintFilename(a, "a\\b.gcode"));
    try testing.expectEqualStrings("a\\\\\\\"b", try sanitizePrintFilename(a, "a\\\"b"));
}

test "fuzz sanitizePrintFilename: never crashes, every quote is escaped" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();

            var buf: [256]u8 = undefined;
            smith.bytesWithHash(&buf, 0);
            const len = @as(usize, buf[0]) % buf.len;
            const input = buf[1 .. len + 1];

            const out = try sanitizePrintFilename(a, input);

            // Invariant: in the result every '"' is immediately preceded by a
            // backslash, so it can never terminate the FILENAME="..." argument.
            for (out, 0..) |c, i| {
                if (c == '"') {
                    if (i == 0 or out[i - 1] != '\\') return error.FuzzUnescapedQuote;
                }
            }
            // Result is never longer than twice the input (worst case all quotes).
            if (out.len > input.len * 2) return error.FuzzOversizedOutput;
        }
    }.run, .{});
}

test "fuzz hidden filters: hidden names never survive, other fields stay" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            var buf: [32]u8 = undefined;
            smith.bytesWithHash(&buf, 0);
            const names = [_][]const u8{ "heater_bed", "output_pin level_h1", "toolhead", "", "x" };
            var hidden_buf: [2][]const u8 = undefined;
            for (&hidden_buf, 0..) |*h, i| h.* = names[buf[i] % names.len];
            const hidden = hidden_buf[0 .. buf[2] % 3];
            const texts = [_][]const u8{
                "null",                                               "5",                            "\"s\"",         "[]",                                                                                            "{}",
                "{\"objects\":[\"heater_bed\",\"toolhead\",1,null]}", "{\"objects\":\"heater_bed\"}", "{\"other\":1}", "{\"status\":{\"heater_bed\":{},\"toolhead\":{},\"output_pin level_h1\":{}},\"eventtime\":1.5}", "{\"status\":[1,2]}",
                "{\"heater_bed\":{},\"x\":2}",
            };
            const parsed = try std.json.parseFromSliceLeaky(std.json.Value, a, texts[buf[3] % texts.len], .{});
            const is_hidden = struct {
                fn f(list: []const []const u8, s: []const u8) bool {
                    for (list) |h| if (std.mem.eql(u8, h, s)) return true;
                    return false;
                }
            }.f;
            const filtered_list = try filterObjectList(a, parsed, hidden);
            if (parsed == .object) {
                if (parsed.object.get("objects")) |objects| {
                    if (objects == .array) {
                        const kept = filtered_list.object.get("objects").?.array.items;
                        for (kept) |item| {
                            try testing.expect(item != .string or !is_hidden(hidden, item.string));
                        }
                        var want: usize = 0;
                        for (objects.array.items) |item| {
                            if (item != .string or !is_hidden(hidden, item.string)) want += 1;
                        }
                        try testing.expectEqual(want, kept.len);
                    } else {
                        try testing.expectEqual(parsed, filtered_list);
                    }
                }
            }
            if (parsed == .object) {
                var oit = parsed.object.iterator();
                while (oit.next()) |e| {
                    if (!std.mem.eql(u8, e.key_ptr.*, "objects")) {
                        try testing.expect(filtered_list.object.contains(e.key_ptr.*));
                    }
                }
            }
            const filtered_query = try filterHiddenQuery(a, parsed, hidden);
            var target: std.json.Value = parsed;
            var nested = false;
            if (parsed == .object and parsed.object.get("status") != null) {
                target = parsed.object.get("status").?;
                nested = true;
            }
            if (target == .object) {
                const got = if (nested) filtered_query.object.get("status").? else filtered_query;
                try testing.expect(got == .object);
                var git = got.object.iterator();
                while (git.next()) |e| try testing.expect(!is_hidden(hidden, e.key_ptr.*));
                var tit = target.object.iterator();
                while (tit.next()) |e| {
                    if (!is_hidden(hidden, e.key_ptr.*)) {
                        try testing.expect(got.object.contains(e.key_ptr.*));
                    }
                }
            } else {
                try testing.expectEqual(parsed, filtered_query);
            }
        }
    }.run, .{});
}

test "hidden objects preserve ownership on allocation failure" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn check(alloc: std.mem.Allocator) !void {
            var ctx: PrinterCtx = .{};
            defer ctx.deinit(alloc);
            try ctx.setHiddenObjects(alloc, "old");
            try ctx.setHiddenObjects(alloc, "one\ntwo");
            try std.testing.expectEqual(@as(usize, 2), ctx.hidden_objects.len);
        }
    }.check, .{});
}
