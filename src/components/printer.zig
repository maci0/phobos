//! Printer (`printer.*`) endpoints proxied to Klippy over UDS:
//!   POST /printer/print/{start,pause,resume,cancel} → printer.print.*
//!   POST /printer/{restart,firmware_restart,emergency_stop} → printer.*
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
//! Phobos has a real Klippy connection (klippy_connection.zig). Moonraker
//! registers Klipper's endpoints when Klippy connects (`_request_endpoints`).
//! Phobos registers those above and the standard ones (`proxy_specs`) STATICALLY
//! so they always appear in the API surface, and adds the others that Klipper
//! names when it connects (`ExtraEndpoints`). Each handler proxies the request to Klippy when
//! connected, and returns Moonraker's exact disconnected error (a 503
//! `ServerError` "Klippy Host not connected") only when Klippy is absent or
//! disconnected.
//!
//! Disconnected-error surfacing:
//!   * HTTP   → status 503, body {"error":{"code":503,"message":"Klippy Host not connected"}}
//!     (AuthorizedRequestHandler.write_error: {"code": status, "message": reason}).
//!   * JSON-RPC → {"error":{"code":503,"message":"Klippy Host not connected"}}
//!     (JsonRPC.execute_method maps ServerError.status_code verbatim unless it is
//!     404 → -32601 or 401 → -32602; 503 stays 503, common.py:846-852).
//!
//! When Klippy is down the handlers return `error.KlippyDisconnected`, which the
//! transports map to the 503 shape above (see transport/http.zig / jsonrpc.zig).

const std = @import("std");
const registry = @import("../server/registry.zig");
const confighelper = @import("../config/confighelper.zig");
const jsonrpc = @import("../jsonrpc.zig");
const webreq = @import("../json/params.zig");
const authorization = @import("authorization.zig");

const Registry = registry.Registry;
const klippy_connection = @import("klippy_connection.zig");
const KlippyCtx = klippy_connection.KlippyCtx;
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
    /// Klipper's further endpoints.
    extras: ExtraEndpoints = .{},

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
        self.extras.deinit(alloc);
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
    var has_hidden = false;
    for (objects.array.items) |item| {
        if (item == .string and contains(hidden, item.string)) {
            has_hidden = true;
            break;
        }
    }
    if (!has_hidden) return value;
    var kept: std.json.Array = try .initCapacity(alloc, objects.array.items.len);
    for (objects.array.items) |item| if (item != .string or !contains(hidden, item.string)) kept.appendAssumeCapacity(item);
    return withField(alloc, value.object, "objects", .{ .array = kept });
}

/// Drop hidden object names from an `objects/query` result. Klippy puts them
/// under `status`. A bare object map is filtered at the top level.
pub fn filterHiddenQuery(alloc: std.mem.Allocator, value: std.json.Value, hidden: []const []const u8) !std.json.Value {
    if (hidden.len == 0 or value != .object) return value;
    const status = value.object.get("status");
    const target = status orelse value;
    if (target != .object) return value;
    const keys = target.object.keys();
    var has_hidden = false;
    for (keys) |name| {
        if (contains(hidden, name)) {
            has_hidden = true;
            break;
        }
    }
    if (!has_hidden) return value;
    var kept: std.json.ObjectMap = .empty;
    try kept.ensureTotalCapacity(alloc, keys.len);
    for (keys, target.object.values()) |name, fields| if (!contains(hidden, name)) kept.putAssumeCapacity(name, fields);
    return if (status == null) .{ .object = kept } else withField(alloc, value.object, "status", .{ .object = kept });
}

fn contains(names: []const []const u8, name: []const u8) bool {
    for (names) |candidate| if (std.mem.eql(u8, candidate, name)) return true;
    return false;
}

/// A shallow copy of `object` with its existing field `key` set to `value`.
fn withField(alloc: std.mem.Allocator, object: std.json.ObjectMap, key: []const u8, value: std.json.Value) !std.json.Value {
    var copy = try object.clone(alloc);
    copy.putAssumeCapacity(key, value);
    return .{ .object = copy };
}

/// The params Klippy gets: those of the client without the transport keys.
/// Klippy checks them, so an `objects/query` without `objects` gets its error.
fn klippyParams(alloc: std.mem.Allocator, params: std.json.Value) !std.json.Value {
    if (params != .object) return .{ .object = .empty };
    const keys = params.object.keys();
    var has_transport = false;
    for (keys) |key| {
        if (jsonrpc.isTransportKey(key)) {
            has_transport = true;
            break;
        }
    }
    if (!has_transport) return params;
    var sent: std.json.ObjectMap = .empty;
    try sent.ensureTotalCapacity(alloc, keys.len);
    for (keys, params.object.values()) |key, value| {
        if (!jsonrpc.isTransportKey(key)) sent.putAssumeCapacity(key, value);
    }
    return .{ .object = sent };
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

        const result = try k.requestFor(params, if (self.off_core) null else k.bus.core, self.endpoint, try klippyParams(alloc, params), alloc);
        if (std.mem.eql(u8, self.endpoint, "objects/list")) {
            return filterObjectList(alloc, result, self.parent.hidden_objects);
        }
        if (std.mem.eql(u8, self.endpoint, "objects/query")) return self.parent.queryResult(alloc, result);
        return result;
    }

    /// Raw-JSON fast path for `handle`. Falls back to the parsed path when
    /// `hidden_objects` filtering may drop entries from `objects/list` or
    /// non-Forge-X `objects/query`.
    pub fn handleRaw(ctx: *anyopaque, params: std.json.Value, alloc: std.mem.Allocator) anyerror!jsonrpc.RawReply {
        const self: *ProxyEndpoint = @ptrCast(@alignCast(ctx));
        const needs_filter = self.parent.hidden_objects.len > 0 and
            (std.mem.eql(u8, self.endpoint, "objects/list") or
                (self.parent.print_config.profile != .forge_x and std.mem.eql(u8, self.endpoint, "objects/query")));
        if (needs_filter) return .{ .value = try handle(ctx, params, alloc) };

        const k = self.parent.klippy orelse return error.KlippyDisconnected;
        if (!k.isConnected()) return error.KlippyDisconnected;
        if (std.mem.eql(u8, self.endpoint, "objects/subscribe")) return error.NoSubscriptionConnection;

        return k.requestRawWrappedFor(params, if (self.off_core) null else k.bus.core, self.endpoint, try klippyParams(alloc, params), alloc);
    }
};

/// Endpoints that Klipper names in `list_endpoints` and phobos has no route for,
/// such as `bed_mesh/dump_mesh` or those of a Klipper module. Moonraker registers
/// each as `/printer/<endpoint>` and `printer.<dotted endpoint>` and keeps it when
/// Klipper disconnects. The Klippy task adds entries; every other task may read.
pub const ExtraEndpoints = struct {
    entries: [max_entries]*Entry = undefined,
    /// Entries below it are complete and never change.
    count: std.atomic.Value(usize) = .init(0),

    /// Klipper has about 30 endpoints, most of them for each kind of sensor.
    pub const max_entries = 128;
    const max_name = 128;
    const path_prefix = "/printer/";

    /// Only for Klippy and the server, never for clients (klippy_connection.py).
    const reserved = [_][]const u8{ "list_endpoints", "gcode/subscribe_output", "register_remote_method" };

    const Entry = struct {
        proxy: ProxyEndpoint,
        /// `/printer/<endpoint>`; the endpoint is a slice of it.
        path: []const u8,
        method: []const u8,
        routes: std.EnumArray(registry.RequestType, ?registry.Route),
    };

    fn deinit(self: *ExtraEndpoints, alloc: std.mem.Allocator) void {
        for (self.entries[0..self.count.load(.acquire)]) |entry| {
            alloc.free(entry.path);
            alloc.free(entry.method);
            alloc.destroy(entry);
        }
        self.count.store(0, .release);
    }

    /// Add `endpoint` unless it is known, reserved or no usable name. Only the
    /// Klippy task calls this.
    fn add(self: *ExtraEndpoints, alloc: std.mem.Allocator, parent: *PrinterCtx, endpoint: []const u8) !void {
        if (endpoint.len == 0 or endpoint.len > max_name) return error.InvalidEndpoint;
        for (endpoint) |byte| if (!std.ascii.isPrint(byte) or byte == ' ') return error.InvalidEndpoint;
        if (contains(&reserved, endpoint)) return;
        const count = self.count.load(.acquire);
        for (self.entries[0..count]) |entry| if (std.mem.eql(u8, entry.proxy.endpoint, endpoint)) return;
        if (count == max_entries) return error.TooManyEndpoints;

        const entry = try alloc.create(Entry);
        errdefer alloc.destroy(entry);
        const path = try std.mem.concat(alloc, u8, &.{ path_prefix, endpoint });
        errdefer alloc.free(path);
        const method = try alloc.dupe(u8, path[1..]);
        std.mem.replaceScalar(u8, method, '/', '.');
        entry.* = .{
            .proxy = .{ .parent = parent, .endpoint = path[path_prefix.len..], .off_core = true },
            .path = path,
            .method = method,
            .routes = .initFill(null),
        };
        for ([_]registry.RequestType{ .GET, .POST }) |verb| entry.routes.set(verb, .{
            .path = path,
            .method = verb,
            .wrap_result = true,
            .auth_required = true,
            .transports = std.enums.values(registry.TransportType),
            .ctx = &entry.proxy,
            .handler = ProxyEndpoint.handle,
            .raw_handler = ProxyEndpoint.handleRaw,
            .off_core = true,
            .identity = false,
        });
        self.entries[count] = entry;
        self.count.store(count + 1, .release);
    }

    /// `registry.Registry.Fallback.find`.
    fn route(ctx: *anyopaque, verb: registry.RequestType, path: []const u8) ?*const registry.Route {
        const self: *const ExtraEndpoints = @ptrCast(@alignCast(ctx));
        if (!std.mem.startsWith(u8, path, path_prefix)) return null;
        for (self.entries[0..self.count.load(.acquire)]) |entry| if (std.mem.eql(u8, entry.path, path)) {
            return if (entry.routes.getPtr(verb).*) |*found| found else null;
        };
        return null;
    }

    /// `jsonrpc.Dispatcher.Fallback.find`.
    fn rpc(ctx: *anyopaque, method: []const u8) ?jsonrpc.Entry {
        const self: *const ExtraEndpoints = @ptrCast(@alignCast(ctx));
        for (self.entries[0..self.count.load(.acquire)]) |entry| if (std.mem.eql(u8, entry.method, method)) {
            return .{ .ctx = &entry.proxy, .handler = ProxyEndpoint.handle, .raw_handler = ProxyEndpoint.handleRaw, .off_core = true, .keeps_turn = true, .verb = .GET };
        };
        return null;
    }
};

/// Serve the endpoints of a `list_endpoints` result `{"endpoints":[...]}`
/// (klippy_connection.py `_request_endpoints`). `ctx` is the PrinterCtx.
/// Only the Klippy task calls this.
pub fn addEndpoints(ctx: *anyopaque, alloc: std.mem.Allocator, result: std.json.Value) void {
    const self: *PrinterCtx = @ptrCast(@alignCast(ctx));
    const list = if (result == .object) result.object.get("endpoints") orelse .null else .null;
    if (list != .array) return;
    for (list.array.items) |item| {
        if (item != .string) continue;
        self.extras.add(alloc, self, item.string) catch |err| {
            std.log.warn("Klipper endpoint not served: {}", .{err});
            if (err == error.TooManyEndpoints or err == error.OutOfMemory) return;
        };
    }
}

/// The standard set of Klipper-proxied endpoints Moonraker registers from
/// Klippy's `list_endpoints` (minus RESERVED_ENDPOINTS). These match the
/// documented `vendor/moonraker/docs/external_api/printer.md` surface and the set a real Klippy
/// reports. Each is registered with `is_remote=true`: GET|POST HTTP route, one
/// plain dotted JSON-RPC method (`printer.<dotted endpoint>`).
const ProxySpec = struct { path: []const u8, endpoint: []const u8, off_core: bool = false };
const proxy_specs = [_]ProxySpec{
    .{ .path = "/printer/info", .endpoint = "info", .off_core = true },
    .{ .path = "/printer/objects/list", .endpoint = "objects/list", .off_core = true },
    .{ .path = "/printer/objects/query", .endpoint = "objects/query", .off_core = true },
    .{ .path = "/printer/objects/subscribe", .endpoint = "objects/subscribe" },
    .{ .path = "/printer/query_endstops/status", .endpoint = "query_endstops/status", .off_core = true },
    .{ .path = "/printer/gcode/script", .endpoint = "gcode/script" },
    .{ .path = "/printer/gcode/help", .endpoint = "gcode/help", .off_core = true },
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
    // A halted Klipper keeps the last print state. Its own error tells more.
    if (self.job_state) |state| if (state.isActive() and !k.isHalted()) return error.PrinterBusy;
    return print_start.startPrint(k, params, authorization.currentUser(params), printable, alloc, self.print_config);
}

fn klippyRequest(ctx: *anyopaque, params: std.json.Value, alloc: std.mem.Allocator, method: []const u8, script: ?[]const u8) anyerror!std.json.Value {
    const self: *PrinterCtx = @ptrCast(@alignCast(ctx));
    const k = self.klippy orelse return error.KlippyDisconnected;
    if (!k.isConnected()) return error.KlippyDisconnected;
    var sent: std.json.ObjectMap = .empty;
    if (script) |s| try sent.put(alloc, "script", .{ .string = s });
    return k.requestFor(params, k.bus.core, method, .{ .object = sent }, alloc);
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

/// POST /printer/emergency_stop → printer.emergency_stop. Runs without Core,
/// which a slow client can hold for the length of a socket write timeout.
pub fn handleEmergencyStop(ctx: *anyopaque, params: std.json.Value, alloc: std.mem.Allocator) anyerror!std.json.Value {
    const self: *PrinterCtx = @ptrCast(@alignCast(ctx));
    const k = self.klippy orelse return error.KlippyDisconnected;
    return k.requestFor(params, null, klippy_connection.emergency_stop, .{ .object = .empty }, alloc);
}

// --- Registration ---

pub fn registerPrinter(reg: *Registry, ctx: *PrinterCtx) !void {
    reg.fallback = .{ .ctx = &ctx.extras, .find = ExtraEndpoints.route };
    reg.dispatcher.fallback = .{ .ctx = &ctx.extras, .find = ExtraEndpoints.rpc };
    inline for (.{
        .{ "print/start", handlePrintStart },
        .{ "print/pause", handlePrintPause },
        .{ "print/resume", handlePrintResume },
        .{ "print/cancel", handlePrintCancel },
        .{ "restart", handleRestart },
        .{ "firmware_restart", handleFirmwareRestart },
    }) |route| try reg.registerEndpoint(.{ .path = "/printer/" ++ route[0], .methods = &.{.POST} }, @ptrCast(ctx), route[1]);
    try reg.registerEndpoint(.{ .path = "/printer/emergency_stop", .methods = &.{.POST}, .off_core = true }, @ptrCast(ctx), handleEmergencyStop);

    // Standard Klipper-proxied endpoints (is_remote). info / objects.* /
    // gcode.* / query_endstops.status. Each forwards to Klippy verbatim and
    // returns the 503 disconnected shape when Klippy is absent.
    inline for (proxy_specs, 0..) |spec, i| {
        ctx.proxies[i] = .{ .parent = ctx, .endpoint = spec.endpoint, .off_core = spec.off_core };
        try reg.registerEndpointRaw(
            .{ .path = spec.path, .methods = &.{ .GET, .POST }, .is_remote = true, .off_core = spec.off_core },
            @ptrCast(&ctx.proxies[i]),
            ProxyEndpoint.handle,
            ProxyEndpoint.handleRaw,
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
    var core = @import("../server/core.zig").Core.init();
    var conns = @import("../server/connections.zig").Connections.init(testing.allocator, &core);
    defer conns.deinit(testing.io);
    var bus = @import("../server/notify.zig").NotifyBus.init(&core, &conns);
    var k = KlippyCtx{ .gpa = testing.allocator, .bus = &bus, .uds_path = "" };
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

test "Klipper's further endpoints get a route and a method, known and reserved ones do not" {
    const alloc = testing.allocator;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    var d = jsonrpc.Dispatcher.init(alloc);
    defer d.deinit();
    var reg = Registry.init(alloc, &d);
    defer reg.deinit();
    var ctx = PrinterCtx{};
    defer ctx.deinit(alloc);
    try registerPrinter(&reg, &ctx);
    try testing.expectEqual(null, reg.lookup(.GET, "/printer/bed_mesh/dump_mesh"));

    const list = try std.json.parseFromSliceLeaky(std.json.Value, a,
        \\{"endpoints":["bed_mesh/dump_mesh","list_endpoints","gcode/subscribe_output","register_remote_method",
        \\ "emergency_stop","info",7,"","bad name","bed_mesh/dump_mesh"]}
    , .{});
    // Klipper names them again at every connect.
    for (0..2) |_| addEndpoints(&ctx, alloc, list);
    for ([_]std.json.Value{ .null, .{ .object = .empty }, .{ .string = "x" } }) |none| addEndpoints(&ctx, alloc, none);
    try testing.expectEqual(@as(usize, 3), ctx.extras.count.load(.acquire));

    for ([_]registry.RequestType{ .GET, .POST }) |verb| {
        const route = reg.lookup(verb, "/printer/bed_mesh/dump_mesh").?;
        try testing.expect(route.auth_required and route.wrap_result and route.off_core);
        try testing.expectEqual(verb, route.method);
        try testing.expectError(error.KlippyDisconnected, route.handler(route.ctx, .null, a));
    }
    try testing.expectEqual(null, reg.lookup(.DELETE, "/printer/bed_mesh/dump_mesh"));
    const entry = d.find("printer.bed_mesh.dump_mesh").?;
    try testing.expect(entry.auth_required);
    const proxy: *ProxyEndpoint = @ptrCast(@alignCast(entry.ctx));
    try testing.expectEqualStrings("bed_mesh/dump_mesh", proxy.endpoint);
    for ([_][]const u8{ "printer.list_endpoints", "printer.gcode.subscribe_output", "printer.register_remote_method", "bed_mesh.dump_mesh", "printer.bad name" }) |method|
        try testing.expectEqual(null, d.find(method));
    for ([_][]const u8{ "/printer/list_endpoints", "/printer/bed_mesh.dump_mesh", "/bed_mesh/dump_mesh", "/printer/" }) |path|
        try testing.expectEqual(null, reg.lookup(.GET, path));

    // A GET must not stop the printer because Klipper names the endpoint too.
    try testing.expectEqual(null, reg.lookup(.GET, "/printer/emergency_stop"));
    try testing.expectEqual(@as(registry.HandlerFn, handleEmergencyStop), d.find("printer.emergency_stop").?.handler);
}

test "Klipper's further endpoints are bounded and survive allocation failures" {
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn run(alloc: std.mem.Allocator) !void {
            var ctx = PrinterCtx{};
            defer ctx.deinit(alloc);
            try ctx.extras.add(alloc, &ctx, "a/b");
            try ctx.extras.add(alloc, &ctx, "c");
        }
    }.run, .{});
    var ctx = PrinterCtx{};
    defer ctx.deinit(testing.allocator);
    var buf: [ExtraEndpoints.max_name + 1]u8 = @splat('x');
    try testing.expectError(error.InvalidEndpoint, ctx.extras.add(testing.allocator, &ctx, &buf));
    for (0..ExtraEndpoints.max_entries) |i| try ctx.extras.add(testing.allocator, &ctx, try std.mem.print(&buf, "e/{d}", .{i}));
    try testing.expectError(error.TooManyEndpoints, ctx.extras.add(testing.allocator, &ctx, "one/more"));
    try testing.expect(ExtraEndpoints.rpc(&ctx.extras, "printer.e.127") != null);
}

test "fuzz ExtraEndpoints: every accepted name is found by its path and its method" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var ctx = PrinterCtx{};
            defer ctx.deinit(testing.allocator);
            var buf: [48]u8 = undefined;
            smith.bytesWithHash(&buf, 0);
            // Half of the names are printable, with separators.
            if (buf[0] & 1 == 0) for (&buf) |*byte| {
                byte.* = "ab/._-c"[byte.* % 7];
            };
            const name = buf[0 .. buf[1] % buf.len];
            ctx.extras.add(testing.allocator, &ctx, name) catch |err| return testing.expectEqual(error.InvalidEndpoint, err);
            var path: [64]u8 = undefined;
            const wanted = try std.mem.print(&path, "/printer/{s}", .{name});
            const route = ExtraEndpoints.route(&ctx.extras, .GET, wanted).?;
            try testing.expectEqualStrings(wanted, route.path);
            std.mem.replaceScalar(u8, wanted, '/', '.');
            try testing.expect(ExtraEndpoints.rpc(&ctx.extras, wanted[1..]) != null);
        }
    }.run, .{});
}

test "klippyParams drops only the transport keys" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][2][]const u8{
        .{ "null", "{}" },
        .{ "[1]", "{}" },
        .{ "{\"_method\":\"POST\",\"_idempotency_key\":\"k\",\"_connection_id\":3,\"script\":\"M105\"}", "{\"script\":\"M105\"}" },
        .{ "{\"_method\":\"POST\",\"_connection_id\":3,\"objects\":{\"toolhead\":null}}", "{\"objects\":{\"toolhead\":null}}" },
        .{ "{\"_method\":\"POST\",\"toolhead\":null}", "{\"toolhead\":null}" },
    }) |case| {
        const params = try std.json.parseFromSliceLeaky(std.json.Value, a, case[0], .{});
        const sent = try std.json.Stringify.valueAlloc(a, try klippyParams(a, params), .{});
        try testing.expectEqualStrings(case[1], sent);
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
            const sent = (try klippyParams(a, .{ .object = params })).object;
            for (sent.keys()) |key| try testing.expect(!jsonrpc.isTransportKey(key));
            for ([_][]const u8{ "objects", "toolhead" }) |key| try testing.expectEqual(params.contains(key), sent.contains(key));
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
