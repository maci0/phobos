//! Miscellaneous server endpoints from Moonraker's core server:
//!
//!   POST /server/restart          → server.restart
//!   POST /server/logs/rollover    → server.logs.rollover
//!
//! server.restart (server.py _handle_server_restart):
//!   Response: "ok" (a bare string, matching the Python `-> str` return type).
//!   The restart follows 100 ms later, as in Moonraker. Unlike Moonraker,
//!   phobos refuses it during a print and while an update runs.
//!
//! server.logs.rollover (loghelper.py _handle_log_rollover):
//!   Optional param: application (str): "moonraker" or "klipper"
//!   Response: {"rolled_over": [...], "failed": {...}}
//!   phobos has no log file and no Klipper service unit, so each requested
//!   application fails with Moonraker's text for that case.

const std = @import("std");
const registry = @import("../server/registry.zig");
const jv = @import("../json/value.zig");
const error_text = @import("../util/error_text.zig");
const python_repr = @import("../util/python_repr.zig");

const Registry = registry.Registry;

// --- Context ---

/// Time for the answer to reach the client (server.py `_stop_server`).
const restart_delay: std.Io.Duration = .fromMilliseconds(100);

pub const ServerMiscCtx = struct {
    io: std.Io,
    printing_check: ?*const fn (*anyopaque) bool = null,
    printing_ctx: ?*anyopaque = null,
    /// True while the update manager works.
    update_busy: ?*const std.atomic.Value(bool) = null,
    /// Ends the serving loop and starts phobos again. Only the daemon sets it.
    on_restart: ?*const fn () void = null,
    restart_task: ?std.Io.Future(void) = null,

    /// Core must be free or the task ended: this joins the restart task.
    pub fn deinit(self: *ServerMiscCtx) void {
        if (self.restart_task) |*task| task.cancel(self.io);
        self.restart_task = null;
    }

    fn restartTask(self: *ServerMiscCtx) void {
        self.io.sleep(restart_delay, .awake) catch return;
        self.on_restart.?();
    }
};

// --- Handlers ---

/// POST /server/restart → "ok"
/// Moonraker returns the bare string "ok" (not an object), matching Python
/// `async def _handle_server_restart(...) -> str: return "ok"`.
/// A second request before the restart starts no other one.
pub fn handleRestart(ctx: *anyopaque, _: std.json.Value, _: std.mem.Allocator) anyerror!std.json.Value {
    const c: *ServerMiscCtx = @ptrCast(@alignCast(ctx));
    if (c.printing_check) |isPrinting| if (isPrinting(c.printing_ctx.?)) return error.PrinterBusy;
    if (c.update_busy) |busy| if (busy.load(.acquire)) return error.UpdateBusy;
    if (c.on_restart == null) return error.ServiceUnavailable;
    if (c.restart_task == null) c.restart_task = try c.io.concurrent(ServerMiscCtx.restartTask, .{c});
    return .{ .string = "ok" };
}

/// Moonraker's rollover failure for its own log: phobos keeps no log file.
const moonraker_rollover_error = "File Logging Disabled";
/// Moonraker's rollover failure when it has no Klipper service unit
/// (`KlippyConnection.rollover_log`); phobos never detects one.
const klipper_rollover_error = "Unable to detect Klipper Service, cannot perform manual rollover";

/// POST /server/logs/rollover → {"rolled_over": [], "failed": {...}}
/// Every requested application fails with Moonraker's text for its missing
/// log or service. Another string `application` is error.UnknownApplication
/// ("Unknown application <app>"); null or a number, which Moonraker
/// str()-converts, is error.InvalidParams.
pub fn handleLogsRollover(_: *anyopaque, params: std.json.Value, alloc: std.mem.Allocator) anyerror!std.json.Value {
    const app: ?std.json.Value = if (params == .object) params.object.get("application") else null;
    const want_moonraker, const want_klipper = if (app) |v| blk: {
        if (v != .string) return error_text.fail(error.InvalidParams, "Unknown application {f}", .{python_repr.Str{ .value = v }});
        if (std.mem.eql(u8, v.string, "moonraker")) break :blk .{ true, false };
        if (std.mem.eql(u8, v.string, "klipper")) break :blk .{ false, true };
        return error.UnknownApplication;
    } else .{ true, true };

    var failed_obj: std.json.ObjectMap = .empty;
    if (want_moonraker) try failed_obj.put(alloc, "moonraker", .{ .string = moonraker_rollover_error });
    if (want_klipper) try failed_obj.put(alloc, "klipper", .{ .string = klipper_rollover_error });

    var result: std.json.ObjectMap = .empty;
    try result.put(alloc, "rolled_over", .{ .array = .init(alloc) });
    try result.put(alloc, "failed", .{ .object = failed_obj });
    return .{ .object = result };
}

// --- Registration ---

pub fn registerServerMisc(reg: *Registry, ctx: *ServerMiscCtx) !void {
    const c: *anyopaque = @ptrCast(ctx);

    // POST /server/restart: single verb → "server.restart"
    try reg.registerEndpoint(
        .{ .path = "/server/restart", .methods = &.{.POST} },
        c,
        handleRestart,
    );

    // POST /server/logs/rollover: single verb → "server.logs.rollover"
    try reg.registerEndpoint(
        .{ .path = "/server/logs/rollover", .methods = &.{.POST} },
        c,
        handleLogsRollover,
    );
}

// --- Tests ---

const testing = std.testing;

const mkParams = jv.parseParams;

const RestartProbe = struct {
    var count: std.atomic.Value(u32) = .init(0);
    var restarted: std.Io.Event = .unset;

    fn restart() void {
        _ = count.fetchAdd(1, .monotonic);
        restarted.set(testing.io);
    }

    fn reset() void {
        count.store(0, .monotonic);
        restarted.reset();
    }

    fn isPrinting(raw: *anyopaque) bool {
        const printing: *const bool = @ptrCast(raw);
        return printing.*;
    }
};

test "handleRestart: answers 'ok' and restarts once" {
    RestartProbe.reset();
    var ctx: ServerMiscCtx = .{ .io = testing.io, .on_restart = RestartProbe.restart };
    defer ctx.deinit();
    for (0..2) |_| try testing.expectEqualStrings("ok", (try handleRestart(&ctx, .null, testing.allocator)).string);
    try RestartProbe.restarted.waitTimeout(testing.io, .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } });
    ctx.restart_task.?.await(testing.io);
    try testing.expectEqual(@as(u32, 1), RestartProbe.count.load(.monotonic));
}

test "handleRestart: refused during a print, during an update and without a daemon" {
    RestartProbe.reset();
    var printing = true;
    var busy: std.atomic.Value(bool) = .init(true);
    var ctx: ServerMiscCtx = .{ .io = testing.io, .printing_check = RestartProbe.isPrinting, .printing_ctx = &printing, .update_busy = &busy };
    defer ctx.deinit();
    try testing.expectError(error.PrinterBusy, handleRestart(&ctx, .null, testing.allocator));
    printing = false;
    try testing.expectError(error.UpdateBusy, handleRestart(&ctx, .null, testing.allocator));
    busy.store(false, .release);
    try testing.expectError(error.ServiceUnavailable, handleRestart(&ctx, .null, testing.allocator));
    try testing.expect(ctx.restart_task == null);
}

test "handleLogsRollover: no param → both apps in failed, none rolled_over" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var ctx: ServerMiscCtx = .{ .io = testing.io };

    const result = try handleLogsRollover(@ptrCast(&ctx), .null, a);
    const rolled = result.object.get("rolled_over").?.array;
    const failed = result.object.get("failed").?.object;

    try testing.expectEqual(@as(usize, 0), rolled.items.len);
    try testing.expectEqualStrings("File Logging Disabled", failed.get("moonraker").?.string);
    try testing.expectEqualStrings("Unable to detect Klipper Service, cannot perform manual rollover", failed.get("klipper").?.string);
}

test "handleLogsRollover: application=moonraker → only moonraker in failed" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var ctx: ServerMiscCtx = .{ .io = testing.io };

    const params = try mkParams(a, "{\"application\":\"moonraker\"}");
    const result = try handleLogsRollover(@ptrCast(&ctx), params, a);
    const failed = result.object.get("failed").?.object;

    try testing.expectEqualStrings(moonraker_rollover_error, failed.get("moonraker").?.string);
    try testing.expect(failed.get("klipper") == null);
    try testing.expectEqual(@as(usize, 0), result.object.get("rolled_over").?.array.items.len);
}

test "handleLogsRollover: application=klipper → only klipper in failed" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var ctx: ServerMiscCtx = .{ .io = testing.io };

    const params = try mkParams(a, "{\"application\":\"klipper\"}");
    const result = try handleLogsRollover(@ptrCast(&ctx), params, a);
    const failed = result.object.get("failed").?.object;

    try testing.expectEqualStrings(klipper_rollover_error, failed.get("klipper").?.string);
    try testing.expect(failed.get("moonraker") == null);
    try testing.expectEqual(@as(usize, 0), result.object.get("rolled_over").?.array.items.len);
}

test "handleLogsRollover: unknown application is refused" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var ctx: ServerMiscCtx = .{ .io = testing.io };

    try testing.expectError(error.UnknownApplication, handleLogsRollover(@ptrCast(&ctx), try mkParams(a, "{\"application\":\"unknown_app\"}"), a));
    for ([_][]const u8{ "{\"application\":null}", "{\"application\":5}" }) |body| {
        try testing.expectError(error.InvalidParams, handleLogsRollover(@ptrCast(&ctx), try mkParams(a, body), a));
    }
}

test "handleLogsRollover: response has both rolled_over and failed keys" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var ctx: ServerMiscCtx = .{ .io = testing.io };

    const result = try handleLogsRollover(@ptrCast(&ctx), .null, a);
    // Values, not just keys: swapped/missing error text must fail here.
    try testing.expectEqual(@as(usize, 0), result.object.get("rolled_over").?.array.items.len);
    const failed = result.object.get("failed").?.object;
    try testing.expectEqualStrings(moonraker_rollover_error, failed.get("moonraker").?.string);
    try testing.expectEqualStrings(klipper_rollover_error, failed.get("klipper").?.string);
}

test "registerServerMisc: wires routes and JSON-RPC methods" {
    const alloc = testing.allocator;
    const jsonrpc = @import("../jsonrpc.zig");

    var d = jsonrpc.Dispatcher.init(alloc);
    defer d.deinit();
    var reg = Registry.init(alloc, &d);
    defer reg.deinit();

    var ctx: ServerMiscCtx = .{ .io = testing.io };
    try registerServerMisc(&reg, &ctx);

    try testing.expect(reg.lookup(.POST, "/server/restart") != null);
    try testing.expect(reg.lookup(.POST, "/server/logs/rollover") != null);
    try testing.expect(d.methods.get("server.restart") != null);
    try testing.expect(d.methods.get("server.logs.rollover") != null);
}

// --- Fuzz tests ---

test "fuzz handleRestart: a restart starts only when nothing forbids it" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var printing = smith.valueRangeAtMostWithHash(u8, 0, 1, 0) == 1;
            var busy: std.atomic.Value(bool) = .init(smith.valueRangeAtMostWithHash(u8, 0, 1, 1) == 1);
            const daemon = smith.valueRangeAtMostWithHash(u8, 0, 1, 2) == 1;
            var ctx: ServerMiscCtx = .{
                .io = testing.io,
                .printing_check = RestartProbe.isPrinting,
                .printing_ctx = &printing,
                .update_busy = &busy,
                .on_restart = if (daemon) RestartProbe.restart else null,
            };
            defer ctx.deinit();
            const accepted = if (handleRestart(&ctx, .null, testing.allocator)) |_| true else |_| false;
            try testing.expectEqual(!printing and !busy.load(.acquire) and daemon, accepted);
            try testing.expectEqual(accepted, ctx.restart_task != null);
        }
    }.run, .{});
}

test "fuzz handleLogsRollover: arbitrary params never crash" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            var ctx: ServerMiscCtx = .{ .io = testing.io };

            var buf: [8]u8 = undefined;
            smith.bytesWithHash(&buf, 0);

            const strs = [_][]const u8{
                "null",
                "{}",
                "{\"application\":\"moonraker\"}",
                "{\"application\":\"klipper\"}",
                "{\"application\":\"bogus\"}",
                "{\"application\":null}",
                "1",
            };
            const p = std.json.parseFromSlice(
                std.json.Value,
                a,
                strs[buf[0] % strs.len],
                .{},
            ) catch return;
            _ = handleLogsRollover(@ptrCast(&ctx), p.value, a) catch {};
        }
    }.run, .{});
}
