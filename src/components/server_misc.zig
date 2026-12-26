//! Core server misc endpoints (`server.py` / `loghelper.py`):
//! - `POST /server/restart` (`server.restart`): returns `"ok"`, restarts after
//!   100 ms; unlike Moonraker, refuses during active print or update.
//! - `POST /server/logs/rollover` (`server.logs.rollover`, optional
//!   `application`: `"moonraker"`|`"klipper"`): returns `{rolled_over, failed}`
//!   (both fail with Moonraker's text since phobos has no log file/Klipper unit).

const std = @import("std");
const Core = @import("../server/core.zig").Core;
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
    core: ?*Core = null,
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

    /// Schedule delayed in-place self-restart from off-Core `update_manager`
    /// after phobos updates/recovers/rolls back its own install dir. Acquires
    /// Core if wired; skips `update_busy` since the caller is the finishing update.
    pub fn scheduleRestartForUpdate(self: *ServerMiscCtx) !void {
        if (self.core) |core| core.lock(self.io);
        defer if (self.core) |core| core.unlock(self.io);
        if (self.printing_check) |isPrinting| if (isPrinting(self.printing_ctx.?)) return error.PrinterBusy;
        if (self.on_restart == null) return error.ServiceUnavailable;
        if (self.restart_task == null) self.restart_task = try self.io.concurrent(ServerMiscCtx.restartTask, .{self});
    }

    pub fn scheduleRestartForUpdateErased(ctx: *anyopaque) anyerror!void {
        const self: *ServerMiscCtx = @ptrCast(@alignCast(ctx));
        return self.scheduleRestartForUpdate();
    }

    fn restartTask(self: *ServerMiscCtx) void {
        self.io.sleep(restart_delay, .awake) catch return;
        self.on_restart.?();
    }
};

// --- Handlers ---

/// POST /server/restart. Moonraker returns the bare string "ok" (not an
/// object): `async def _handle_server_restart(...) -> str: return "ok"`.
/// A second request before the restart does not start another one.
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

/// POST /server/logs/rollover answers {"rolled_over": [], "failed": {...}}.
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

    // A single verb, so the method name is "server.restart".
    try reg.registerEndpoint(
        .{ .path = "/server/restart", .methods = &.{.POST} },
        c,
        handleRestart,
    );

    // A single verb, so the method name is "server.logs.rollover".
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

test "scheduleRestartForUpdate: bypasses update_busy, respects printing and daemon hook" {
    RestartProbe.reset();
    var core: Core = .{};
    var printing = true;
    var busy: std.atomic.Value(bool) = .init(true);
    var ctx: ServerMiscCtx = .{
        .io = testing.io,
        .core = &core,
        .printing_check = RestartProbe.isPrinting,
        .printing_ctx = &printing,
        .update_busy = &busy,
        .on_restart = RestartProbe.restart,
    };
    defer ctx.deinit();
    try testing.expectError(error.PrinterBusy, ServerMiscCtx.scheduleRestartForUpdateErased(&ctx));
    printing = false;
    try ServerMiscCtx.scheduleRestartForUpdateErased(&ctx);
    try RestartProbe.restarted.waitTimeout(testing.io, .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } });
    ctx.restart_task.?.await(testing.io);
    try testing.expectEqual(@as(u32, 1), RestartProbe.count.load(.monotonic));
}

test "fuzz scheduleRestartForUpdate: enforces printing and on_restart invariants" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var core: Core = .{};
            var printing = smith.valueWithHash(bool, 0);
            var busy: std.atomic.Value(bool) = .init(smith.valueWithHash(bool, 1));
            const has_hook = smith.valueWithHash(bool, 2);
            var ctx: ServerMiscCtx = .{
                .io = testing.io,
                .core = &core,
                .printing_check = RestartProbe.isPrinting,
                .printing_ctx = &printing,
                .update_busy = &busy,
                .on_restart = if (has_hook) RestartProbe.restart else null,
            };
            defer ctx.deinit();
            const res = ctx.scheduleRestartForUpdate();
            if (printing) {
                try testing.expectError(error.PrinterBusy, res);
            } else if (!has_hook) {
                try testing.expectError(error.ServiceUnavailable, res);
            } else {
                try res;
                try testing.expect(ctx.restart_task != null);
            }
        }
    }.run, .{});
}

test "handleLogsRollover: no param puts both apps in failed, none in rolled_over" {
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

test "handleLogsRollover: application=moonraker puts only moonraker in failed" {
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

test "handleLogsRollover: application=klipper puts only klipper in failed" {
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
    // Check the values too: swapped or missing error text must fail here.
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
