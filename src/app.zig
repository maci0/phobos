//! App: single assembly point for the phobos server.
//!
//! `App.init` constructs and owns every shared component (Core, Dispatcher,
//! Registry, Connections, NotifyBus, ServerInfo) and calls `registerAll()`,
//! which is the one canonical place where every currently-implemented endpoint,
//! JSON-RPC method, and notification name is wired in.
//!
//! The `--dump-api` command and the test harness both build an App so prod and
//! test share identical registration logic.

const std = @import("std");

const Core = @import("server/core.zig").Core;
const jsonrpc = @import("jsonrpc.zig");
const registry = @import("server/registry.zig");
const connections = @import("server/connections.zig");
const notify = @import("server/notify.zig");
const methods = @import("server/methods.zig");
const contains = methods.contains;
const ws = @import("transport/ws.zig");
const http_transport = @import("transport/http.zig");
const unicode_case = @import("util/unicode_case.zig");
const db_component = @import("components/database.zig");
const history_component = @import("components/history.zig");
const job_queue_component = @import("components/job_queue.zig");
const job_state_component = @import("components/job_state.zig");
const announcements_component = @import("components/announcements.zig");
const data_store_component = @import("components/data_store.zig");
const server_misc_component = @import("components/server_misc.zig");
const notifier_component = @import("components/notifier.zig");
const webcam_component = @import("components/webcam.zig");
const sensor_component = @import("components/sensor.zig");
const authorization_component = @import("components/authorization.zig");
const spoolman_component = @import("components/spoolman.zig");
const mqtt_component = @import("components/mqtt.zig");
const mqtt_credentials = @import("components/mqtt_credentials.zig");
const extensions_component = @import("components/extensions.zig");
const analysis_component = @import("components/analysis.zig");
const file_manager_component = @import("components/file_manager.zig");
const machine_component = @import("components/machine.zig");
const update_manager_component = @import("components/update_manager.zig");
const power_component = @import("components/power.zig");
const button_component = @import("components/button.zig");
const wled_component = @import("components/wled.zig");
const td1_component = @import("components/td1.zig");
const printer_component = @import("components/printer.zig");
const klippy_connection_component = @import("components/klippy_connection.zig");
const octoprint_component = @import("components/octoprint_compat.zig");
const zeroconf_component = @import("components/zeroconf.zig");
const paneldue_component = @import("components/paneldue.zig");
const feather_updates_component = @import("components/feather_updates.zig");
const timelapse_component = @import("components/timelapse.zig");
const ds = @import("store/datastore.zig");
const dir_sync = @import("util/dir_sync.zig");
const sqlite_store = @import("store/sqlite_store.zig");
const file_store = @import("store/file_store.zig");
const compat = @import("compat.zig");
const config_helper = @import("config/confighelper.zig");
const json_value = @import("json/value.zig");
const clock = @import("util/clock.zig");
const upload_prompt = @import("components/upload_prompt.zig");
const usb_ids_component = @import("components/usb_ids.zig");
const serial_component = @import("components/serial.zig");
const mqtt_proto = @import("components/mqtt_proto.zig");

fn timelapseRpc(ctx: *anyopaque, alloc: std.mem.Allocator, method: []const u8, params: std.json.Value) !std.json.Value {
    const app: *App = @ptrCast(@alignCast(ctx));
    return app.klippy_ctx.requestQuiet(method, params, alloc);
}

fn timelapseQueue(ctx: *anyopaque, method: []const u8) !void {
    const app: *App = @ptrCast(@alignCast(ctx));
    const aio = app.timelapse_ctx.io;
    const request = (try remoteMethodRequest(app.alloc, method, .{ .object = .empty })) orelse return error.InvalidParams;
    const queued = app.remote_calls.put(aio, &.{request}, 0) catch 0;
    if (queued == 0) {
        app.alloc.free(request);
        return error.QueueFull;
    }
}

fn restartUpdatedService(ctx: *anyopaque, alloc: std.mem.Allocator, service: []const u8) !void {
    const machine: *MachineCtx = @ptrCast(@alignCast(ctx));
    try machine.serviceAction(alloc, .restart, service);
}

fn verifyUpdatedService(ctx: *anyopaque, alloc: std.mem.Allocator, service: []const u8) !void {
    const machine: *MachineCtx = @ptrCast(@alignCast(ctx));
    try machine.verifyService(alloc, service);
}

fn featherPrinterIdle(ctx: *anyopaque) bool {
    const app: *App = @ptrCast(@alignCast(ctx));
    return app.core.run(app.update_ctx.clock_io, featherPrinterIdleLocked, .{app});
}

fn featherPrinterIdleLocked(app: *App) bool {
    if (!app.info.klippy_connected) return false;
    if (!std.mem.eql(u8, app.info.klippy_state, "ready")) return false;
    return !app.job_state_ctx.isActive();
}

fn hostPowerArg(arg: []const u8) bool {
    return std.mem.eql(u8, arg, "reboot") or std.mem.eql(u8, arg, "shutdown") or std.mem.eql(u8, arg, "poweroff");
}

const GitSpawnFn = *const fn (*anyopaque, std.mem.Allocator, []const []const u8) anyerror!void;

/// Production Feather runner. Git argv runs as `git -C <configured repo>`.
/// `machine.update.client` goes through `handleUpdateClient`. `featherCmd` has
/// refused reboot, shutdown and poweroff. A null `git_spawn` runs git only when
/// the update manager has a live io; tests install `git_spawn` and never
/// spawn git. Apt and pip strings are not executed here.
fn daemonFeatherRun(app: *App, alloc: std.mem.Allocator, argv: []const []const u8) anyerror!void {
    if (argv.len >= 1 and std.mem.eql(u8, argv[0], "machine.update.client")) {
        if (argv.len < 2 or argv[1].len == 0) return error.UpdateFailed;
        var arena_state = std.heap.ArenaAllocator.init(alloc);
        defer arena_state.deinit();
        const a = arena_state.allocator();
        var params: std.json.ObjectMap = .empty;
        try params.put(a, "name", .{ .string = argv[1] });
        const result = update_manager_component.handleUpdateClient(app.update_ctx, .{ .object = params }, a) catch return error.UpdateFailed;
        if (result != .string or !std.mem.eql(u8, result.string, "ok")) return error.UpdateFailed;
        return;
    }
    if (argv.len >= 1 and std.mem.eql(u8, argv[0], "git")) {
        const src = app.update_ctx.findSource(app.feather.update_key) orelse return error.NoCommandRunner;
        if (src.repo_path.len == 0) return error.NoCommandRunner;
        if (app.git_spawn) |spawn| {
            const full = try std.mem.concat(alloc, []const u8, &.{ &.{ "git", "-C", src.repo_path }, argv[1..] });
            defer alloc.free(full);
            return spawn(app.git_spawn_ctx orelse return error.NoCommandRunner, alloc, full);
        }
        const io = app.update_ctx.io orelse return error.NoCommandRunner;
        const result = update_manager_component.gitRun(io, alloc, src.repo_path, argv[1..], update_manager_component.git_fetch_timeout_s, app.update_ctx) catch return error.GitFailed;
        defer alloc.free(result.stdout);
        defer alloc.free(result.stderr);
        if (!(result.term == .exited and result.term.exited == 0)) return error.GitFailed;
        return;
    }
    return error.NoCommandRunner;
}

fn featherCmd(ctx: *anyopaque, alloc: std.mem.Allocator, argv: []const []const u8) anyerror!void {
    const app: *App = @ptrCast(@alignCast(ctx));
    for (argv) |arg| {
        if (hostPowerArg(arg)) return error.Refused;
    }
    // Only tests install a shell (TestServer's no-op), so HTTP update tests do
    // not spawn git, apt, or pip. The daemon runs `daemonFeatherRun`.
    if (app.update_ctx.shell) |sh| {
        const shell_ctx = app.update_ctx.shell_ctx orelse return error.NoCommandRunner;
        // The shell runner takes a command string; quote every argv word so
        // a Feather filename/ref containing spaces or metacharacters cannot
        // break out into a second command.
        const buf = try update_manager_component.shellJoin(alloc, argv);
        defer alloc.free(buf);
        try sh(shell_ctx, alloc, buf);
        return;
    }
    try daemonFeatherRun(app, alloc, argv);
}

fn featherKlippySend(ctx: *anyopaque, alloc: std.mem.Allocator, method: []const u8, params: std.json.Value) anyerror!void {
    const app: *App = @ptrCast(@alignCast(ctx));
    if (!app.klippy_ctx.isConnected()) return;
    app.klippy_ctx.postMethod(method, params, alloc) catch |err| std.log.warn("klippy {s} post failed: {s}", .{ method, @errorName(err) });
}

fn uploadPrompt(ctx: *anyopaque, alloc: std.mem.Allocator, stage: []const u8, filename: []const u8, detail: []const u8) !void {
    const app: *App = @ptrCast(@alignCast(ctx));
    const script = try upload_prompt.script(alloc, stage, filename, detail);
    defer alloc.free(script);
    var params: std.json.ObjectMap = .empty;
    try params.put(alloc, "script", .{ .string = script });
    try app.klippy_ctx.postMethod("gcode/script", .{ .object = params }, alloc);
}

fn featherProgress(ctx: *anyopaque, alloc: std.mem.Allocator, value: std.json.Value) !void {
    const app: *App = @ptrCast(@alignCast(ctx));
    try app.feather.progress(alloc, value);
}

/// Pending Klipper remote-method calls; further calls are dropped with a warning.
const remote_call_queue_len = 16;
/// Bound active remote calls independently of the pending reader queue.
const max_concurrent_remote_calls = 16;

/// Klippy remote methods for Feather, timelapse and the core components.
const klippy_remote_methods = feather_updates_component.remote_methods ++ timelapse_component.remote_methods ++ [_][]const u8{
    "set_device_power",
    "set_wled_state",
    "set_wled",
    "spoolman_set_active_spool",
    "publish_mqtt_topic",
    "notify",
    "paneldue_beep",
    "pause_job_queue",
    "start_job_queue",
    "shutdown_machine",
    "reboot_machine",
};

/// The JSON-RPC methods of remote methods that go by another name.
const remote_method_targets: std.StaticStringMap([]const u8) = .initComptime(.{
    .{ "publish_mqtt_topic", "server.mqtt.publish_mqtt_topic" },
    .{ "shutdown_machine", "machine.shutdown" },
    .{ "reboot_machine", "machine.reboot" },
});

/// Klippy `RemoteHandler`, run on the Klippy reader under Core. Queues the
/// call for `remoteWorker`.
fn onKlippyRemoteMethod(ctx: *anyopaque, alloc: std.mem.Allocator, method: []const u8, params: std.json.Value) anyerror!void {
    const app: *App = @ptrCast(@alignCast(ctx));
    if (app.timelapse_ctx.enabled and std.mem.eql(u8, method, "timelapse_cancel_render")) {
        app.timelapse_ctx.cancelOperation();
        return;
    }
    if (try app.extensions_ctx.forwardRemote(method, params, alloc)) return;
    const io = app.klippy_ctx.io orelse return;
    const req = (try remoteMethodRequest(app.alloc, method, params)) orelse return;
    const queued = app.remote_calls.put(io, &.{req}, 0) catch 0;
    if (queued == 0) {
        app.alloc.free(req);
        std.log.warn("Klipper remote method {s} dropped: queue full", .{method});
    }
}

fn onKlippyState(ctx: *anyopaque, aio: std.Io, state: klippy_connection_component.State) void {
    const app: *App = @ptrCast(@alignCast(ctx));
    app.mqtt_ctx.klippyState(state != .disconnected) catch |err|
        std.log.warn("MQTT Klippy state: {}", .{err});
    app.spoolman_ctx.onKlippyStateLocked(state == .ready and app.spoolman_ctx.api_url != null);
    app.analysis_ctx.klippy_ready.store(state == .ready, .release);
    if (state == .ready) app.analysis_ctx.ready_event.set(aio);
    app.paneldue.onState(state);
    app.power_ctx.onKlippyState(@tagName(state), clock.monotonicSeconds(aio));
    switch (state) {
        .ready => {
            app.job_queue_ctx.onKlippyReady();
            if (app.timelapse_ctx.enabled) timelapseQueue(app, "_timelapse_setup") catch |err|
                std.log.warn("timelapse setup queue: {}", .{err});
        },
        .disconnected => {
            app.octoprint_ctx.setKlippyDisconnected();
            app.job_queue_ctx.onKlippyShutdown();
        },
        .shutdown, .@"error" => app.job_queue_ctx.onKlippyShutdown(),
        .startup => {},
    }
}

/// History stores the file's metadata with a job when the print starts and ends.
fn beforeKlippyStatus(ctx: *anyopaque, status: std.json.Value) void {
    const app: *App = @ptrCast(@alignCast(ctx));
    if (status != .object) return;
    const stats = status.object.get("print_stats") orelse return;
    if (stats != .object) return;
    if (stats.object.get("filename")) |name| {
        if (name == .string) app.file_ctx.warmMetadata(name.string);
    } else if (stats.object.contains("state")) {
        const name = app.job_state_ctx.getFilename(app.alloc) orelse return;
        defer app.alloc.free(name);
        app.file_ctx.warmMetadata(name);
    }
}

fn onKlippyStatus(ctx: *anyopaque, _: std.Io, status: std.json.Value, eventtime: std.json.Value) void {
    const app: *App = @ptrCast(@alignCast(ctx));
    // The initial subscription snapshot precedes the completed-handshake event.
    app.mqtt_ctx.klippyState(app.klippy_ctx.state != .disconnected) catch |err|
        std.log.warn("MQTT Klippy state: {}", .{err});
    app.mqtt_ctx.klippyStatus(status, eventtime) catch |err|
        std.log.warn("MQTT Klippy status: {}", .{err});
    app.spoolman_ctx.onKlippyStateLocked(app.klippy_ctx.state == .ready and app.spoolman_ctx.api_url != null);
    app.spoolman_ctx.onKlippyStatusLocked(status, eventtime) catch |err|
        std.log.warn("Spoolman Klippy status: {}", .{err});
    app.power_ctx.onKlippyStatus(status);
    app.paneldue.statusUpdate(status);
    app.timelapse_ctx.statusUpdate(status);
    if (status == .object) if (status.object.get("print_stats")) |ps| app.octoprint_ctx.statusUpdate(ps);
}

fn onKlippyGcode(ctx: *anyopaque, _: std.Io, params: std.json.Value) void {
    const app: *App = @ptrCast(@alignCast(ctx));
    const response = switch (params) {
        .object => params.object.get("response") orelse return,
        else => params,
    };
    switch (response) {
        .string => {
            app.paneldue.handleGcodeResponse(response.string);
            app.timelapse_ctx.gcodeResponse(response.string);
        },
        .array => |values| for (values.items) |value| {
            if (value == .string) {
                app.paneldue.handleGcodeResponse(value.string);
                app.timelapse_ctx.gcodeResponse(value.string);
            }
        },
        else => {},
    }
}

fn onJobQueued(ctx: *anyopaque) void {
    const app: *App = @ptrCast(@alignCast(ctx));
    app.power_ctx.onJobQueued();
}

fn powerServiceAction(ctx: *anyopaque, alloc: std.mem.Allocator, action: []const u8, name: []const u8) !void {
    const app: *App = @ptrCast(@alignCast(ctx));
    const kind = machine_component.ServiceAction.parse(action) orelse return error.InvalidParams;
    try app.machine_ctx.serviceActionLocked(alloc, kind, name);
}

fn powerServiceValidate(ctx: *anyopaque, alloc: std.mem.Allocator, name: []const u8) !void {
    const app: *App = @ptrCast(@alignCast(ctx));
    app.machine_ctx.validateBoundService(alloc, name) catch |err| {
        std.log.warn("bound service '{s}' cannot be used: {s}", .{ name, @errorName(err) });
        return err;
    };
}

fn powerFirmwareRestart(ctx: *anyopaque, alloc: std.mem.Allocator) !void {
    const app: *App = @ptrCast(@alignCast(ctx));
    _ = try printer_component.handleFirmwareRestart(app.printer_ctx, .null, alloc);
}

/// Button templates already hold Core; invoke the registered handler directly.
/// Params and the result are copied into the caller's rendering arena.
fn buttonCallMethod(ctx: *anyopaque, method: []const u8, args: std.json.Value, alloc: std.mem.Allocator) !std.json.Value {
    const app: *App = @ptrCast(@alignCast(ctx));
    const entry = app.dispatcher.methods.get(method) orelse return error.NotFound;
    if (std.mem.findScalar(registry.TransportType, entry.transports, .INTERNAL) == null) return error.NotFound;
    if (args != .object or json_value.exceedsDepth(args, json_value.max_value_depth)) return error.InvalidParams;
    const copied = try json_value.deepCopy(alloc, args);
    const params = try jsonrpc.requestParams(alloc, copied.object, entry.verb, .{}, std.mem.startsWith(u8, method, "access."));
    if (entry.off_core) app.core.unlock(app.button_ctx.io.?);
    defer if (entry.off_core) app.core.lock(app.button_ctx.io.?);
    const result = try entry.handler(entry.ctx, params, alloc);
    if (json_value.exceedsDepth(result, json_value.max_value_depth)) return error.InvalidParams;
    return json_value.deepCopy(alloc, result);
}

fn paneldueBeep(ctx: *anyopaque, params: std.json.Value, _: std.mem.Allocator) !std.json.Value {
    const app: *App = @ptrCast(@alignCast(ctx));
    if (app.info.failed.contains(.paneldue)) return error.NotFound;
    try app.paneldue.beep(params);
    return .null;
}

/// The JSON-RPC request for Klipper remote method `method`, gpa-owned, or
/// null for an unknown method or a `set_device_power` state Moonraker ignores.
/// Names outside `remote_method_targets`, Feather's included, are kept, and so
/// are the kwargs.
fn remoteMethodRequest(alloc: std.mem.Allocator, method: []const u8, params: std.json.Value) error{OutOfMemory}!?[]u8 {
    const kwargs: std.json.Value = if (params == .object) params else .{ .object = .empty };
    if (std.mem.eql(u8, method, "set_device_power")) {
        _ = devicePowerAction(kwargs.object.get("state") orelse .null) orelse return null;
        const device = kwargs.object.get("device") orelse return null;
        if (device != .string) return null;
    }
    if (!contains(&(klippy_remote_methods ++ timelapse_component.internal_methods), method)) return null;
    const target = remote_method_targets.get(method) orelse method;
    return try std.json.Stringify.valueAlloc(alloc, .{ .jsonrpc = "2.0", .method = target, .params = kwargs }, .{});
}

/// power.py `set_device_power` state rules: a bool, or a case-insensitive
/// "on", "off", "toggle", "true" or "false". Anything else is ignored.
fn devicePowerAction(state: std.json.Value) ?[]const u8 {
    switch (state) {
        .bool => |b| return if (b) "on" else "off",
        .string => |s| {
            inline for (.{ .{ "on", "on" }, .{ "true", "on" }, .{ "off", "off" }, .{ "false", "off" }, .{ "toggle", "toggle" } }) |pair| {
                if (unicode_case.eqlFoldToken(s, pair[0])) return pair[1];
            }
            return null;
        },
        else => return null,
    }
}

/// Run bounded independent calls; cancel and join every child on exit.
fn remoteWorker(app: *App, io: std.Io) void {
    var group: std.Io.Group = .init;
    defer group.cancel(io);
    var permits: std.Io.Semaphore = .{ .permits = max_concurrent_remote_calls };
    while (true) {
        permits.wait(io) catch |err| {
            if (err != error.Canceled) std.log.warn("Klipper remote method worker stopped: {}", .{err});
            return;
        };
        const req = app.remote_calls.getOne(io) catch |err| {
            permits.post(io);
            // Canceled/Closed are teardown (queue closed on App deinit).
            if (err != error.Canceled and err != error.Closed)
                std.log.warn("Klipper remote method queue read failed: {}", .{err});
            return;
        };
        group.concurrent(io, runRemoteCallBounded, .{ app, io, req, &permits }) catch |err| {
            app.alloc.free(req);
            permits.post(io);
            std.log.warn("Klipper remote method dropped: {}", .{err});
        };
    }
}

fn runRemoteCallBounded(app: *App, io: std.Io, req: []u8, permits: *std.Io.Semaphore) void {
    defer permits.post(io);
    runRemoteCall(app, req);
}

/// Run one queued request and free it. Feather commands run outside Core;
/// the dispatcher takes Core per handler. Moonraker
/// logs a failed remote method; Klipper gets no reply.
fn runRemoteCall(app: *App, req: []u8) void {
    defer app.alloc.free(req);
    var arena = std.heap.ArenaAllocator.init(app.alloc);
    defer arena.deinit();
    const a = arena.allocator();
    // `remoteMethodRequest` built `req`, so its shape is known. Log a
    // parse failure, but never the payload: it may carry params.
    const root = std.json.parseFromSliceLeaky(std.json.Value, a, req, .{}) catch |err| {
        std.log.warn("Klipper remote method dropped, unparseable request: {}", .{err});
        return;
    };
    const method = root.object.get("method").?.string;
    if (contains(&(timelapse_component.remote_methods ++ timelapse_component.internal_methods), method)) {
        app.timelapse_ctx.remote(a, method, root.object.get("params").?) catch |err|
            std.log.warn("timelapse method {s}: {}", .{ method, err });
        return;
    }
    if (contains(&feather_updates_component.remote_methods, method)) {
        feather_updates_component.onKlippyMethod(&app.feather, app.alloc, method, root.object.get("params").?) catch |err|
            std.log.warn("Klipper remote method {s} failed: {}", .{ method, err });
        return;
    }
    const out = app.dispatcher.handleParsedRoot(.{ .transport = .INTERNAL }, root, a) catch |err| {
        std.log.warn("Klipper remote method failed: {s}: {}", .{ method, err });
        return;
    };
    // A request without an id is answered only when it fails.
    if (out.len != 0) std.log.warn("Klipper remote method failed: {s}", .{out});
}

const Registry = registry.Registry;
const Dispatcher = jsonrpc.Dispatcher;
const Connections = connections.Connections;
const NotifyBus = notify.NotifyBus;
const ServerInfo = methods.ServerInfo;
const DbCtx = db_component.DbCtx;
const HistoryCtx = history_component.HistoryCtx;
const JobQueueCtx = job_queue_component.JobQueueCtx;
const JobStateCtx = job_state_component.JobStateCtx;
const AnnouncementsCtx = announcements_component.AnnouncementsCtx;
const DataStoreCtx = data_store_component.DataStoreCtx;
const ServerMiscCtx = server_misc_component.ServerMiscCtx;
const NotifierCtx = notifier_component.NotifierCtx;
const WebcamCtx = webcam_component.WebcamCtx;
const SensorCtx = sensor_component.SensorCtx;
const AuthCtx = authorization_component.AuthCtx;
const SpoolmanCtx = spoolman_component.SpoolmanCtx;
const MqttCtx = mqtt_component.MqttCtx;
const ExtensionsCtx = extensions_component.ExtensionsCtx;
const AnalysisCtx = analysis_component.AnalysisCtx;
const FileCtx = file_manager_component.FileCtx;
const FileRoot = file_manager_component.Root;
const MachineCtx = machine_component.MachineCtx;
const UpdateCtx = update_manager_component.UpdateCtx;
const PowerCtx = power_component.PowerCtx;
const ButtonCtx = button_component.ButtonCtx;
const WledCtx = wled_component.WledCtx;
const Td1Ctx = td1_component.Td1Ctx;
const PrinterCtx = printer_component.PrinterCtx;
const KlippyConnectionCtx = klippy_connection_component.KlippyCtx;
const OctoPrintCtx = octoprint_component.OctoPrintCtx;
const ZeroconfCtx = zeroconf_component.ZeroconfCtx;

/// Replace an owned path with its canonical target. Missing paths are unchanged.
fn canonicalPath(alloc: std.mem.Allocator, aio: std.Io, path: []u8) ![]u8 {
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const n = std.Io.Dir.cwd().realPathFile(aio, path, &buf) catch return path;
    if (std.mem.eql(u8, buf[0..n], path)) return path;
    const resolved = try alloc.dupe(u8, buf[0..n]);
    alloc.free(path);
    return resolved;
}

/// config, logs, gcodes, config_examples, docs, timelapse and timelapse_frames.
const max_file_roots = 7;

/// SQLite is Moonraker database-compatible; file uses atomic-rename JSON.
pub const StoreBackend = enum {
    sqlite,
    file,

    /// `[database] backend` config string → kind, null if unknown. Derived
    /// from the tags so a future backend cannot be added to the enum
    /// without the startup parser accepting it.
    pub fn parse(value: []const u8) ?StoreBackend {
        return std.meta.stringToEnum(StoreBackend, value);
    }

    pub fn name(self: StoreBackend) []const u8 {
        return @tagName(self);
    }
};

/// Owns the concrete store backend behind the DataStore vtable, so App can hold
/// either without a comptime-fixed type. Dispatches dataStore()/deinit.
const StoreHolder = union(StoreBackend) {
    sqlite: *sqlite_store.SqliteStore,
    file: *file_store.FileStore,

    fn dataStore(self: StoreHolder) ds.DataStore {
        return switch (self) {
            inline else => |s| s.dataStore(),
        };
    }
    fn deinit(self: StoreHolder, alloc: std.mem.Allocator) void {
        switch (self) {
            inline else => |s| {
                s.deinit();
                alloc.destroy(s);
            },
        }
    }
};

/// Null when the option is absent. A present but invalid value stays an error.
fn optional(value: anytype) !?@typeInfo(@TypeOf(value)).error_union.payload {
    return value catch |err| if (err == error.NoOption) return null else return err;
}

/// Options of one `[<kind> <name>]` section.
const Section = struct {
    cfg: *const config_helper.ConfigParser,
    name: []const u8,

    fn text(self: Section, key: []const u8) ?[]const u8 {
        return self.cfg.get(self.name, key);
    }

    fn required(self: Section, key: []const u8) ![]const u8 {
        return self.text(key) orelse self.cfg.reject(key, error.NoOption);
    }

    fn value(self: Section, comptime T: type, key: []const u8, default: T) !T {
        const found = try optional(switch (T) {
            bool => self.cfg.getBoolean(self.name, key),
            i64, ?i64 => self.cfg.getInt(self.name, key),
            f64 => self.cfg.getFloat(self.name, key),
            else => comptime unreachable,
        });
        return found orelse default;
    }
};

/// The fully-assembled server application. All fields are heap-allocated and
/// owned by this struct; call `deinit` to release them.
pub const App = struct {
    alloc: std.mem.Allocator,

    core: *Core,
    dispatcher: *Dispatcher,
    reg: *Registry,
    info: *ServerInfo,
    conns: *Connections,
    bus: *NotifyBus,
    db_ctx: *DbCtx,
    history_ctx: *HistoryCtx,
    timelapse_ctx: *timelapse_component.Timelapse,
    job_queue_ctx: *JobQueueCtx,
    job_state_ctx: *JobStateCtx,
    announcements_ctx: *AnnouncementsCtx,
    data_store_ctx: *DataStoreCtx,
    server_misc_ctx: *ServerMiscCtx,
    notifier_ctx: *NotifierCtx,
    webcam_ctx: *WebcamCtx,
    sensor_ctx: *SensorCtx,
    /// Routes inbound MQTT messages to the sensor component under the Core lock.
    /// Stable storage so MqttCtx can hold a pointer to it.
    sensor_mqtt_bridge: SensorMqttBridge = undefined,
    auth_ctx: *AuthCtx,
    spoolman_ctx: *SpoolmanCtx,
    mqtt_ctx: *MqttCtx,
    extensions_ctx: *ExtensionsCtx,
    analysis_ctx: *AnalysisCtx,
    file_ctx: *FileCtx,
    machine_ctx: *MachineCtx,
    update_ctx: *UpdateCtx,
    power_ctx: *PowerCtx,
    button_ctx: *ButtonCtx,
    wled_ctx: *WledCtx,
    td1_ctx: *Td1Ctx,
    printer_ctx: *PrinterCtx,
    klippy_ctx: *KlippyConnectionCtx,
    octoprint_ctx: *OctoPrintCtx,
    zeroconf_ctx: *ZeroconfCtx,
    /// Absolute datadir whose subfolders back the file_manager roots. Owned and
    /// freed in deinit. The root paths in `file_roots` point into the joined
    /// strings owned alongside it.
    datadir: []u8,
    /// `datadir` is the per-instance /tmp fallback; deinit deletes it.
    temp_datadir: bool,
    /// Moonraker `.moonraker.uuid` (32 hex chars, owned), or empty.
    instance_uuid: []u8 = &.{},
    /// Read off Core by file downloads and uploads. A published array or path
    /// is therefore never freed or rewritten before deinit: `roots_arena` owns
    /// them, the array has room for `max_file_roots`, and a changed path goes
    /// into a copy.
    file_roots: []FileRoot,
    roots_arena: std.heap.ArenaAllocator,
    /// Owns the active DataStore backend (SQLite or atomic-rename file).
    db_store: StoreHolder,
    /// Parsed configuration. Null when no file was loaded; owned until deinit.
    cfg: ?*config_helper.ConfigParser = null,
    config_path_owned: ?[]u8 = null,
    /// Allowed CORS origins from `[authorization] cors_domains`, borrowed from `cfg`.
    /// The array is owned. Passed to the HTTP server.
    cors_domains: [][]const u8 = &.{},
    /// `[server] use_xheaders`, Moonraker default true. Copied onto the HTTP
    /// server in `httpServer`.
    use_xheaders: bool = true,
    /// `[server] max_websocket_connections`, Moonraker default 50.
    max_websocket_connections: usize = http_transport.default_max_websocket_connections,
    /// `[server] http_header_timeout` (seconds): absolute deadline for one
    /// HTTP head. Default 60 s (see `default_http_header_timeout`).
    http_header_timeout: std.Io.Duration = http_transport.default_http_header_timeout,
    /// [server] http_body_timeout (seconds): idle timeout per request-body
    /// socket read. Default 60 s (see default_http_body_timeout).
    http_body_timeout: std.Io.Duration = http_transport.default_http_body_timeout,
    /// Optional PanelDue serial device and protocol state.
    paneldue: paneldue_component.PanelDue = .{},
    /// Forge-X Feather update adapter. Enabled when `[feather_updates]` exists.
    feather: feather_updates_component.FeatherCtx = .{},
    /// Klipper `call_remote_method` calls as gpa-owned JSON-RPC request
    /// strings. The Klippy reader enqueues without blocking; `remoteWorker`
    /// runs them so git, device and broker I/O never stalls the status
    /// drain. Bound in `httpServer`.
    remote_calls: std.Io.Queue([]u8) = .init(&.{}),
    remote_call_buf: [remote_call_queue_len][]u8 = undefined,
    remote_worker: ?std.Io.Future(void) = null,
    /// Records `git -C <repo>` argv in tests. Production leaves this null and
    /// `daemonFeatherRun` spawns git only when update io is set.
    git_spawn: ?GitSpawnFn = null,
    git_spawn_ctx: ?*anyopaque = null,
    /// Owns `update_ctx.sources` once `sourcesFromConfig` has replaced the defaults.
    update_sources_arena: ?std.heap.ArenaAllocator = null,

    /// App with an in-memory SQLite database (tests, --dump-api). `data_path`
    /// is as for `initWithStore`.
    pub fn init(alloc: std.mem.Allocator, aio: std.Io, data_path: ?[]const u8) !App {
        return initWithStore(alloc, .sqlite, aio, ":memory:", data_path);
    }

    /// Assemble the App with an explicit DataStore backend. `data_path` is
    /// the file_manager datadir (Moonraker's `-d`); when null, a per-instance
    /// `/tmp/phobos-data-<n>` is used and `deinit` deletes it. `db_path`
    /// defaults to `<datadir>/database/moonraker-sql.db` (sqlite) or
    /// `<datadir>/database` (file). Never keep real data under /tmp, which is
    /// tmpfs on embedded targets.
    pub fn initWithStore(alloc: std.mem.Allocator, db_backend: StoreBackend, aio: std.Io, db_path: ?[]const u8, data_path: ?[]const u8) !App {
        return initWithStoreTmp(alloc, db_backend, aio, db_path, data_path, null);
    }

    /// As `initWithStore`, but the scratch datadir for a null `data_path` is
    /// created under `tmpdir` when that is absolute. Pass the process TMPDIR.
    pub fn initWithStoreTmp(alloc: std.mem.Allocator, db_backend: StoreBackend, aio: std.Io, db_path: ?[]const u8, data_path: ?[]const u8, tmpdir: ?[]const u8) !App {
        // Validate an explicitly configured datadir up front (before any
        // allocation) so a rejection doesn't leak partially-built state. A
        // relative `-d` would resolve against an unpredictable cwd.
        if (data_path) |dp| {
            if (!std.Io.Dir.path.isAbsolute(dp)) return error.InvalidDataPath;
        }
        const core = try alloc.create(Core);
        errdefer alloc.destroy(core);
        core.* = Core.init();

        const dispatcher = try alloc.create(Dispatcher);
        errdefer alloc.destroy(dispatcher);
        dispatcher.* = Dispatcher.init(alloc);
        errdefer dispatcher.deinit();

        const reg = try alloc.create(Registry);
        errdefer alloc.destroy(reg);
        reg.* = Registry.init(alloc, dispatcher);
        errdefer reg.deinit();

        const info = try alloc.create(ServerInfo);
        errdefer alloc.destroy(info);
        info.* = .{};

        const conns = try alloc.create(Connections);
        errdefer alloc.destroy(conns);
        conns.* = Connections.init(alloc, core);
        errdefer conns.deinit(aio);

        const bus = try alloc.create(NotifyBus);
        errdefer alloc.destroy(bus);
        bus.* = NotifyBus.init(core, conns);

        var dd_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const datadir = if (data_path) |dp| dd: {
            // Configured datadir (Moonraker's `-d`, validated absolute above):
            // create it and any missing parents fail-fast so a bad/unwritable
            // path is reported at startup, not at request time.
            var data_dir = try std.Io.Dir.cwd().createDirPathOpen(aio, dp, .{});
            data_dir.close(aio);
            break :dd try alloc.dupe(u8, dp);
        } else dd: {
            // Fixed scratch name, not the core pointer: an address-derived
            // path appears in logs/responses and cannot replay byte-for-byte.
            // Probe upward from 0: creating the directory claims it, so
            // concurrent instances get distinct dirs and a crashed run's stale
            // dir is skipped, not reused.
            // A relative or missing TMPDIR falls back to /tmp.
            const fallback_tmp = std.Io.Dir.path.sep_str ++ "tmp";
            const base = if (tmpdir) |td| (if (std.Io.Dir.path.isAbsolute(td)) std.mem.trimEnd(u8, td, "/\\") else fallback_tmp) else fallback_tmp;
            if (base.len > 0) try std.Io.Dir.cwd().createDirPath(aio, base);
            for (0..1000) |suffix| {
                const dd_tmp = try std.mem.print(&dd_buf, "{s}{c}phobos-data-{d}", .{ base, std.Io.Dir.path.sep, suffix });
                std.Io.Dir.cwd().createDir(aio, dd_tmp, .default_dir) catch |err| switch (err) {
                    error.PathAlreadyExists => continue,
                    else => return err,
                };
                break :dd try alloc.dupe(u8, dd_tmp);
            }
            return error.PathAlreadyExists;
        };
        errdefer alloc.free(datadir);
        // Best-effort: a failed temp cleanup must not mask the init error.
        errdefer if (data_path == null) std.Io.Dir.cwd().deleteTree(aio, datadir) catch {};

        const db_ctx = try alloc.create(DbCtx);
        errdefer alloc.destroy(db_ctx);

        // Build the DataStore behind the selected backend.
        const store_path = if (db_path) |p| try alloc.dupeSentinel(u8, p, 0) else switch (db_backend) {
            .sqlite => try std.Io.Dir.path.joinZ(alloc, &.{ datadir, "database", "moonraker-sql.db" }),
            .file => try std.Io.Dir.path.joinZ(alloc, &.{ datadir, "database" }),
        };
        defer alloc.free(store_path);
        const db_store: StoreHolder = switch (db_backend) {
            .sqlite => blk: {
                const SqliteStore = sqlite_store.SqliteStore;
                const store_ptr = try alloc.create(SqliteStore);
                errdefer alloc.destroy(store_ptr);
                store_ptr.* = try SqliteStore.open(aio, store_path);
                break :blk .{ .sqlite = store_ptr };
            },
            .file => blk: {
                const FileStore = file_store.FileStore;
                const store_ptr = try alloc.create(FileStore);
                errdefer alloc.destroy(store_ptr);
                store_ptr.* = FileStore.open(aio, store_path) catch return error.BackendOpenFailed;
                break :blk .{ .file = store_ptr };
            },
        };
        errdefer db_store.deinit(alloc);
        db_ctx.* = .{ .store = db_store.dataStore(), .io = aio, .data_path = datadir };

        // --- History context ---
        const history_ctx = try alloc.create(HistoryCtx);
        errdefer alloc.destroy(history_ctx);
        history_ctx.* = HistoryCtx{
            .clock_io = aio,
            .store = db_ctx.store,
            .bus = bus,
            .io = null,
            .gpa = alloc,
        };

        // --- Job queue context ---
        const job_queue_ctx = try alloc.create(JobQueueCtx);
        errdefer alloc.destroy(job_queue_ctx);
        job_queue_ctx.* = try JobQueueCtx.init(alloc, aio, db_ctx.store, bus);
        errdefer job_queue_ctx.deinit();

        // --- Job state context ---
        const job_state_ctx = try alloc.create(JobStateCtx);
        errdefer alloc.destroy(job_state_ctx);
        job_state_ctx.* = JobStateCtx.init(alloc);
        errdefer job_state_ctx.deinit();
        // Cross-wire: JobState → History + JobQueue for state-change events.
        // Type-erased sinks keep job_state free of history/job_queue imports.
        job_state_ctx.history_ctx = history_ctx;
        job_state_ctx.history_sink = struct {
            fn sink(ctx: *anyopaque, event: JobStateCtx.Event, prev_ps: std.json.ObjectMap, new_ps: std.json.ObjectMap) void {
                const h: *HistoryCtx = @ptrCast(@alignCast(ctx));
                h.onJobStateChanged(event, prev_ps, new_ps);
            }
        }.sink;
        job_state_ctx.job_queue_ctx = job_queue_ctx;
        job_state_ctx.job_queue_sink = struct {
            fn sink(ctx: *anyopaque, event: JobStateCtx.Event, prev_ps: std.json.ObjectMap, new_ps: std.json.ObjectMap) void {
                const jq: *JobQueueCtx = @ptrCast(@alignCast(ctx));
                jq.onJobStateChanged(event, prev_ps, new_ps);
            }
        }.sink;
        db_ctx.printing_check = JobStateCtx.isActiveErased;
        db_ctx.printing_ctx = job_state_ctx;

        // Mark any jobs left "in_progress" from a previous run as interrupted.
        history_ctx.markInterruptedJobs() catch |err|
            std.log.warn("failed to mark interrupted jobs on startup: {}; stale 'in_progress' jobs may remain", .{err});

        // --- Announcements context ---
        const announcements_ctx = try alloc.create(AnnouncementsCtx);
        errdefer alloc.destroy(announcements_ctx);
        announcements_ctx.* = try AnnouncementsCtx.init(alloc, aio, db_ctx.store, bus);
        announcements_ctx.data_path = datadir;
        errdefer announcements_ctx.deinit();

        // --- Data store context (gcode_store + temperature_store) ---
        const data_store_ctx = try alloc.create(DataStoreCtx);
        errdefer alloc.destroy(data_store_ctx);
        data_store_ctx.* = try DataStoreCtx.init(alloc);
        errdefer data_store_ctx.deinit();

        // --- Server misc context (restart + logs/rollover) ---
        const server_misc_ctx = try alloc.create(ServerMiscCtx);
        errdefer alloc.destroy(server_misc_ctx);
        server_misc_ctx.* = .{ .io = aio };

        // --- Notifier context (notifiers/list) ---
        const notifier_ctx = try alloc.create(NotifierCtx);
        errdefer alloc.destroy(notifier_ctx);
        notifier_ctx.* = .{};

        // --- Webcam context (webcams CRUD) ---
        const webcam_ctx = try alloc.create(WebcamCtx);
        errdefer alloc.destroy(webcam_ctx);
        webcam_ctx.* = try WebcamCtx.init(alloc, aio, db_ctx.store, bus);
        errdefer webcam_ctx.deinit();

        // --- Sensor context (sensors list/info/measurements) ---
        const sensor_ctx = try alloc.create(SensorCtx);
        errdefer alloc.destroy(sensor_ctx);
        sensor_ctx.* = SensorCtx.init(alloc, bus);
        errdefer sensor_ctx.deinit();
        sensor_ctx.history_ctx = history_ctx; // report measurements to history aux fields

        // --- Authorization context (access.* + auth hook) ---
        const auth_ctx = try alloc.create(AuthCtx);
        errdefer alloc.destroy(auth_ctx);
        // Issuer mirrors Moonraker's "http://<hostname>:<port>". The default
        // host/port keep tokens self-consistent within this instance.
        auth_ctx.* = try AuthCtx.init(alloc, aio, db_ctx.store, "http://localhost:7125");
        errdefer auth_ctx.deinit();

        // --- Spoolman context (spool_id persistence + proxy stubs) ---
        // io is not stored here; setIo() is called after the event loop starts
        // (see httpServer). Notifications are suppressed until then.
        // The server URL is set later in setConfig when the config file is parsed.
        const spoolman_ctx = try alloc.create(SpoolmanCtx);
        errdefer alloc.destroy(spoolman_ctx);
        spoolman_ctx.* = try SpoolmanCtx.init(alloc, db_ctx.store, bus);

        // --- MQTT context (no broker; faithful endpoint shapes) ---
        const mqtt_ctx = try alloc.create(MqttCtx);
        errdefer alloc.destroy(mqtt_ctx);
        mqtt_ctx.* = MqttCtx.init(alloc);

        // --- Extension agents ---
        const extensions_ctx = try alloc.create(ExtensionsCtx);
        errdefer alloc.destroy(extensions_ctx);
        extensions_ctx.* = .{ .alloc = alloc, .io = aio, .bus = bus };
        errdefer extensions_ctx.deinit();

        // --- Analysis context (execution requires an injected runner) ---
        const analysis_ctx = try alloc.create(AnalysisCtx);
        errdefer alloc.destroy(analysis_ctx);
        analysis_ctx.* = .{ .data_path = datadir, .io = aio };

        const timelapse_ctx = try alloc.create(timelapse_component.Timelapse);
        errdefer alloc.destroy(timelapse_ctx);
        timelapse_ctx.* = .{ .gpa = alloc, .io = aio, .store = db_ctx.store, .bus = bus };
        errdefer timelapse_ctx.deinit();

        // --- File manager context (server.files.*) ---
        const root_specs = [_]struct { name: []const u8, full: bool }{
            .{ .name = "config", .full = true },
            .{ .name = "logs", .full = false },
            .{ .name = "gcodes", .full = true },
        };
        var roots_arena: std.heap.ArenaAllocator = .init(alloc);
        errdefer roots_arena.deinit();
        const file_roots = (try roots_arena.allocator().alloc(FileRoot, max_file_roots))[0..root_specs.len];
        for (root_specs, file_roots) |spec, *root| {
            const p = try std.Io.Dir.path.join(roots_arena.allocator(), &.{ datadir, spec.name });
            var root_dir = try std.Io.Dir.cwd().createDirPathOpen(aio, p, .{});
            root_dir.close(aio);
            // Forge-x points printer_data/{config,logs,gcodes} at /opt/config,
            // /data/logFiles, and /data. Moonraker reports the symlink target.
            root.* = .{ .name = spec.name, .path = try canonicalPath(roots_arena.allocator(), aio, p), .full_access = spec.full };
        }

        const file_ctx = try alloc.create(FileCtx);
        errdefer alloc.destroy(file_ctx);
        file_ctx.* = .{ .gpa = alloc, .roots = file_roots, .bus = bus, .job_state = job_state_ctx, .server_info = info, .job_queue = job_queue_ctx };
        analysis_ctx.files = file_ctx;

        // --- Machine context (machine.* + machine.proc_stats) ---
        // io is wired later via httpServer/setIo so /proc & /sys reads work.
        const machine_ctx = try alloc.create(MachineCtx);
        errdefer alloc.destroy(machine_ctx);
        machine_ctx.* = .{
            .clock_io = aio,
            .gpa = alloc,
            .bus = bus,
            .conns = conns,
            .usb_ids = try usb_ids_component.Ctx.init(alloc, aio, datadir, db_ctx.store),
        };
        errdefer machine_ctx.deinit();
        try machine_ctx.loadAllowedServices(aio, datadir);
        webcam_ctx.machine_ctx = machine_ctx;

        // --- Update manager context (machine.update.*) ---
        // The default source set (system + moonraker + klipper git repos) is a
        // static borrow; real git/package state is stubbed. io is wired later via
        // setIo so notifications reach connected WebSocket clients.
        const update_ctx = try alloc.create(UpdateCtx);
        errdefer alloc.destroy(update_ctx);
        update_ctx.* = .{
            .clock_io = aio,
            .gpa = alloc,
            .store = db_ctx.store,
            .sources = &update_manager_component.default_sources,
            .bus = bus,
            // Refuse update operations while a print is active (Moonraker 503).
            .printing_check = JobStateCtx.isActiveErased,
            .printing_ctx = job_state_ctx,
            .restart_service = restartUpdatedService,
            .verify_service = verifyUpdatedService,
            .service_ctx = machine_ctx,
        };

        // --- Power device context (machine.device_power.*) ---
        // Native adapters borrow the startup parser for their lifetime.
        const power_ctx = try alloc.create(PowerCtx);
        errdefer alloc.destroy(power_ctx);
        power_ctx.* = PowerCtx.init(alloc, bus);
        // Reject locked_while_printing changes during a print (Moonraker power.py).
        power_ctx.printing_check = JobStateCtx.isActiveErased;
        power_ctx.printing_ctx = job_state_ctx;

        const button_ctx = try alloc.create(ButtonCtx);
        errdefer alloc.destroy(button_ctx);
        button_ctx.* = ButtonCtx.init(alloc, bus);
        errdefer button_ctx.deinit();

        // --- WLED context (machine.wled.*) ---
        // Strips come from [wled <name>] config (none in the bare spine).
        // Address strips use the WLED JSON HTTP API; serial strips write JSON to
        // the character device (see wled.zig).
        const wled_ctx = try alloc.create(WledCtx);
        errdefer alloc.destroy(wled_ctx);
        wled_ctx.* = WledCtx.init(alloc);

        // --- TD-1 context (machine.td1.*) ---
        // Discovery owns persistent per-device readers after I/O is wired.
        const td1_ctx = try alloc.create(Td1Ctx);
        errdefer alloc.destroy(td1_ctx);
        td1_ctx.* = Td1Ctx.init(alloc, aio);

        // --- Printer context (printer.*, proxied to Klippy) ---
        const printer_ctx = try alloc.create(PrinterCtx);
        errdefer alloc.destroy(printer_ctx);
        printer_ctx.* = .{};

        // --- Klippy connection context (Unix-socket bridge to Klippy) ---
        const klippy_ctx = try alloc.create(KlippyConnectionCtx);
        errdefer alloc.destroy(klippy_ctx);
        klippy_ctx.* = try KlippyConnectionCtx.init(alloc, bus);
        errdefer klippy_ctx.deinit();
        klippy_ctx.server_info = info;
        klippy_ctx.job_state = job_state_ctx;
        klippy_ctx.history = history_ctx;
        extensions_ctx.klippy = klippy_ctx;
        file_ctx.klippy = klippy_ctx;

        // Wire the Klippy connection into the printer context so handlers
        // (print.start, pause, resume, cancel, restart, firmware_restart)
        // can proxy requests through the Unix-domain socket bridge.
        printer_ctx.klippy = klippy_ctx;
        printer_ctx.job_state = job_state_ctx;
        klippy_ctx.on_endpoints = printer_component.addEndpoints;
        klippy_ctx.on_endpoints_ctx = printer_ctx;

        // Wire Klippy dispatch into the job queue so it can start/pause prints.
        job_queue_ctx.setKlippyDispatch(@ptrCast(klippy_ctx), &jobQueueKlippyDispatch);
        // Reject enqueuing a missing gcode file; defer dispatch while printing.
        job_queue_ctx.file_check = FileCtx.gcodeExistsErased;
        job_queue_ctx.file_check_ctx = file_ctx;
        job_queue_ctx.printing_check = JobStateCtx.isActiveErased;
        job_queue_ctx.printing_ctx = job_state_ctx;
        job_queue_ctx.on_started = struct {
            fn started(ctx: *anyopaque, user: ?[]const u8) void {
                const history: *HistoryCtx = @ptrCast(@alignCast(ctx));
                history.setJobUser(user);
            }
        }.started;
        job_queue_ctx.on_started_ctx = history_ctx;
        server_misc_ctx.printing_check = JobStateCtx.isActiveErased;
        server_misc_ctx.printing_ctx = job_state_ctx;
        server_misc_ctx.update_busy = &update_ctx.busy;
        // Jobs store their file's metadata and report whether it still exists;
        // the file's metadata names the last job that printed it.
        history_ctx.files = .{ .ctx = file_ctx, .modified = FileCtx.gcodeModifiedErased, .metadata = FileCtx.gcodeMetadataErased };
        file_ctx.history = history_ctx;

        // --- OctoPrint compatibility context (/api/*) ---
        const octoprint_ctx = try alloc.create(OctoPrintCtx);
        errdefer alloc.destroy(octoprint_ctx);
        octoprint_ctx.* = .{};
        octoprint_ctx.server_info = info;
        octoprint_ctx.temp_store = data_store_ctx;
        octoprint_ctx.run_gcode = octoprintKlippyRequest;
        octoprint_ctx.run_gcode_ctx = klippy_ctx;
        octoprint_ctx.klippy_connected = octoprintKlippyConnected;
        octoprint_ctx.files = file_ctx;
        klippy_ctx.temp_store = data_store_ctx;
        db_ctx.registered_namespaces = &.{ "moonraker", "announcements", "update_manager" };

        // --- Zeroconf/SSDP context (/server/zeroconf/ssdp) ---
        const zeroconf_ctx = try alloc.create(ZeroconfCtx);
        errdefer alloc.destroy(zeroconf_ctx);
        zeroconf_ctx.* = .{};

        var app = App{
            .alloc = alloc,
            .core = core,
            .dispatcher = dispatcher,
            .reg = reg,
            .info = info,
            .conns = conns,
            .bus = bus,
            .db_ctx = db_ctx,
            .history_ctx = history_ctx,
            .timelapse_ctx = timelapse_ctx,
            .job_queue_ctx = job_queue_ctx,
            .job_state_ctx = job_state_ctx,
            .announcements_ctx = announcements_ctx,
            .data_store_ctx = data_store_ctx,
            .server_misc_ctx = server_misc_ctx,
            .notifier_ctx = notifier_ctx,
            .webcam_ctx = webcam_ctx,
            .sensor_ctx = sensor_ctx,
            .auth_ctx = auth_ctx,
            .spoolman_ctx = spoolman_ctx,
            .mqtt_ctx = mqtt_ctx,
            .extensions_ctx = extensions_ctx,
            .analysis_ctx = analysis_ctx,
            .file_ctx = file_ctx,
            .machine_ctx = machine_ctx,
            .update_ctx = update_ctx,
            .power_ctx = power_ctx,
            .button_ctx = button_ctx,
            .wled_ctx = wled_ctx,
            .td1_ctx = td1_ctx,
            .printer_ctx = printer_ctx,
            .klippy_ctx = klippy_ctx,
            .octoprint_ctx = octoprint_ctx,
            .zeroconf_ctx = zeroconf_ctx,
            .datadir = datadir,
            .temp_datadir = data_path == null,
            .file_roots = file_roots,
            .roots_arena = roots_arena,
            .db_store = db_store,
        };

        app.syncRegisteredDirectories();
        try app.registerAll();
        return app;
    }

    pub fn setCompatibility(self: *App, profile: compat.Profile) void {
        std.debug.assert(self.cfg == null);
        self.update_ctx.compatibility = profile;
        const gcodes = for (self.file_roots) |root| {
            if (std.mem.eql(u8, root.name, "gcodes")) break root.path;
        } else "";
        const print_config: printer_component.PrintConfig = .{ .profile = profile, .io = self.machine_ctx.clock_io, .root = self.file_roots[0].path, .gcodes = gcodes };
        self.printer_ctx.print_config = print_config;
        self.file_ctx.print_config = print_config;
        self.job_queue_ctx.print_config = print_config;
    }

    /// Copy file-root names into `server.info` `registered_directories`.
    /// Names are stable literals. The fixed array is updated under the same
    /// lock the info handler uses, so a root added during handshake is visible
    /// without reallocating a slice the handler might be reading.
    fn syncRegisteredDirectories(self: *App) void {
        const io = self.file_ctx.io;
        if (io) |i| self.info.state_mutex.lockUncancelable(i);
        defer if (io) |i| self.info.state_mutex.unlock(i);
        const n = @min(self.file_roots.len, self.info.directory_names.len);
        for (self.file_roots[0..n], 0..) |r, i| self.info.directory_names[i] = r.name;
        self.info.directory_count = @intCast(n);
    }

    /// Parse and apply a config file. Parse errors leave configuration unset.
    pub fn setConfig(self: *App, aio: std.Io, config_path: []const u8) !void {
        if (self.cfg != null) return error.ConfigAlreadyLoaded;
        const cfg = parsed: {
            const cfg = try self.alloc.create(config_helper.ConfigParser);
            errdefer self.alloc.destroy(cfg);
            cfg.* = config_helper.ConfigParser.init(self.alloc);
            errdefer cfg.deinit();
            try cfg.parseFile(aio, config_path);
            break :parsed cfg;
        };
        try self.setParsedConfig(aio, config_path, cfg);
    }

    /// Consumes cfg, including on error. It must use self.alloc. After an error
    /// the App keeps the config until teardown; discard the App. A bad option
    /// is an error only in the sections of components Moonraker always loads;
    /// see `loadOptional` for the others.
    pub fn setParsedConfig(self: *App, aio: std.Io, config_path: []const u8, cfg: *config_helper.ConfigParser) !void {
        var published = false;
        errdefer if (!published) {
            cfg.deinit();
            self.alloc.destroy(cfg);
        };
        if (self.cfg != null) return error.ConfigAlreadyLoaded;
        var rejected: ?[]const u8 = null;
        cfg.rejected = &rejected;
        defer cfg.rejected = null;
        const queue_gcode_uploads = try optional(cfg.getBoolean("file_manager", "queue_gcode_uploads")) orelse false;
        const owned_path = try self.alloc.dupe(u8, config_path);
        self.cfg = cfg;
        published = true;
        self.config_path_owned = owned_path;
        self.info.cfg = cfg;
        self.info.config_file_path = owned_path;
        {
            const sections = try cfg.sectionNames(self.alloc);
            defer self.alloc.free(sections);
            self.info.arena = self.roots_arena.allocator();
            try self.info.loadSections(sections);
        }
        self.data_store_ctx.setIo(aio);
        self.ensureInstanceUuid(aio);

        // [database] enable_database_debug (default false, as Moonraker and
        // `server.config` report): `/debug/database/*` handlers refuse while
        // off, so their namespace-guard bypass cannot be reached by any
        // authenticated principal. Fail-fast on a present-but-invalid value.
        if (try optional(cfg.getBoolean("database", "enable_database_debug"))) |v| self.db_ctx.enable_database_debug = v;

        // [server] use_xheaders defaults true. False keeps the socket peer
        // even when X-Forwarded-For / X-Real-Ip are present. Fail-fast on a
        // present-but-invalid value:
        // silently keeping the default inverts the operator's intent.
        if (try optional(cfg.getBoolean("server", "use_xheaders"))) |v| self.use_xheaders = v;
        if (try optional(cfg.getInt("server", "max_websocket_connections"))) |n| {
            // Present-but-non-positive is a startup error, not a silent
            // default: 0 would refuse every WebSocket.
            if (n <= 0) return cfg.refuse("server", "max_websocket_connections", error.InvalidValue);
            self.max_websocket_connections = std.math.cast(usize, n) orelse return cfg.refuse("server", "max_websocket_connections", error.InvalidValue);
        }
        if (try optional(cfg.getInt("server", "http_header_timeout"))) |n| {
            // Seconds, bounded: below 1 s would race real clients, above the
            // old 3600 s Tornado default reopens the slow-loris pin. A
            // present-but-out-of-range value fails startup like every other
            // validated key; silently keeping the default inverts intent.
            if (n < 1 or n > 3600) return cfg.refuse("server", "http_header_timeout", error.InvalidValue);
            self.http_header_timeout = .fromSeconds(@intCast(n));
        }
        if (try optional(cfg.getInt("server", "http_body_timeout"))) |n| {
            // Same bounds rationale as http_header_timeout.
            if (n < 1 or n > 3600) return cfg.refuse("server", "http_body_timeout", error.InvalidValue);
            self.http_body_timeout = .fromSeconds(@intCast(n));
        }

        if (cfg.get("server", "klippy_uds_address")) |uds| {
            if (uds.len > 0) self.klippy_ctx.uds_path = uds;
        }

        try self.loadOptional(aio, .td1, loadTd1);
        try self.loadOptional(aio, .paneldue, loadPanelDue);
        // Analysis never downloads an executable or installs a process runner.
        self.analysis_ctx.io = aio;
        try self.loadOptional(aio, .analysis, loadAnalysis);
        try self.loadOptional(aio, .spoolman, loadSpoolman);

        // System provider for machine.services.* ([machine] provider): selects
        // systemctl vs supervisorctl vs in-memory. Default stays systemd_dbus.
        if (cfg.get("machine", "provider")) |p| {
            if (machine_component.parseProvider(p) == null) return cfg.refuse("machine", "provider", error.InvalidValue);
            try self.machine_ctx.setProvider(p);
        }
        if (cfg.get("machine", "supervisord_config_path")) |path| self.machine_ctx.setSupervisordConfigPath(path) catch |err| return cfg.refuse("machine", "supervisord_config_path", err);
        // Forge-X `[machine] script_path` is the directory SimpleProvider runs.
        // reboot and shutdown stay no-ops; this path is only a service script.
        if (cfg.get("machine", "script_path")) |p| self.machine_ctx.setScriptPath(p) catch |err| return cfg.refuse("machine", "script_path", err);
        if (try optional(cfg.getFloat("machine", "script_timeout"))) |t| {
            // `t <= 0` is false for NaN, so finiteness needs its own gate:
            // NaN would become a 0ns deadline (instant kill) and +inf a
            // year-long one.
            if (!std.math.isFinite(t) or t <= 0) return cfg.refuse("machine", "script_timeout", error.InvalidValue);
            self.machine_ctx.script_timeout_s = t;
        }

        // CORS allow-list ([authorization] cors_domains): a
        // whitespace/newline/comma separated list of origins (`*`, `*.dom`,
        // or exact). Enables a cross-origin web UI to talk to phobos.
        if (cfg.get("authorization", "cors_domains")) |raw| {
            var list: std.ArrayList([]const u8) = .empty;
            var it = std.mem.tokenizeAny(u8, raw, " \t\r\n,");
            errdefer list.deinit(self.alloc);
            var warned_wildcard = false;
            while (it.next()) |dom| {
                if (!warned_wildcard and http_transport.corsPatternNamesNoHost(dom)) {
                    warned_wildcard = true;
                    std.log.warn("[authorization] cors_domains entry '{s}' names no host: it allows credentialless reads and WebSocket upgrades, but not cross-origin POST/PUT/DELETE/PATCH (uploads/saves). List explicit origins instead.", .{dom});
                }
                try list.append(self.alloc, dom);
            }
            self.cors_domains = try list.toOwnedSlice(self.alloc);
        }

        // Wire [authorization] security options into the auth context. Without
        // this an operator who sets force_logins / enable_api_key /
        // login_timeout / default_source in the config has those values
        // silently ignored: a
        // login requirement that is never enforced, or an API key that stays
        // enabled after being disabled, is a security misconfiguration.
        if (cfg.hasSection("authorization")) {
            // Fail-fast on present-but-invalid security values: `force_logins:
            // ture` must not leave logins off while the operator believes
            // they are on. An absent option keeps the documented default.
            if (try optional(cfg.getBoolean("authorization", "force_logins"))) |v| self.auth_ctx.force_logins = v;
            if (try optional(cfg.getBoolean("authorization", "enable_api_key"))) |v| self.auth_ctx.enable_api_key = v;
            // login_timeout is expressed in days (Moonraker default 90); a
            // non-positive or unparseable present value is a startup error,
            // not a silently-kept default, for the same reason.
            if (try optional(cfg.getInt("authorization", "login_timeout"))) |days| {
                // Bound to avoid i64 overflow in `days * 86400` and `now + exp`.
                if (days <= 0 or days > 365_000) return cfg.refuse("authorization", "login_timeout", error.InvalidValue);
                self.auth_ctx.login_timeout_days = days;
            }
            if (try optional(cfg.getInt("authorization", "max_login_attempts"))) |attempts| {
                if (attempts <= 0) return cfg.refuse("authorization", "max_login_attempts", error.InvalidValue);
                self.auth_ctx.max_login_attempts = std.math.lossyCast(u32, attempts);
            }
            // default_source names the source assumed at login when the
            // request omits one; an empty present value fails startup like
            // the other present-but-invalid values above.
            if (cfg.get("authorization", "default_source")) |src| {
                self.auth_ctx.setDefaultSource(src) catch |err| return cfg.refuse("authorization", "default_source", err);
            }
            // As in Moonraker the section without this option trusts nobody.
            // A value with no usable entry fails startup.
            self.auth_ctx.setTrustedClients(cfg.get("authorization", "trusted_clients") orelse "") catch |err|
                return cfg.refuse("authorization", "trusted_clients", err);
        }

        // Also without its section: Moonraker and Klipper have built-in sources.
        try self.loadComponent(aio, .update_manager, loadUpdateManager);

        self.bindFeather();
        if (cfg.hasSection("announcements")) {
            if (try optional(cfg.getBoolean("announcements", "dev_mode"))) |v| self.announcements_ctx.dev_mode = v;
            if (try optional(cfg.getBoolean("announcements", "enable_moonlight"))) |v| self.announcements_ctx.moonlight_enabled = v;
            if (cfg.get("announcements", "subscriptions")) |raw| {
                var it = std.mem.tokenizeAny(u8, raw, " \t\r\n,");
                var position: usize = 1;
                while (it.next()) |name| : (position += 1) {
                    self.announcements_ctx.addSubscription(name) catch |err|
                        self.info.warn("[announcements] option 'subscriptions': entry {d} not added: {s}", .{ position, @errorName(err) });
                }
            }
        }

        if (cfg.hasSection("data_store")) {
            // 0 is Moonraker's "keep default" sentinel (conformance configs
            // use it); a negative present value is a startup error.
            if (try optional(cfg.getInt("data_store", "gcode_store_size"))) |n| {
                if (n < 0) return cfg.refuse("data_store", "gcode_store_size", error.InvalidValue);
                if (n > 0) self.data_store_ctx.setGcodeStoreSize(std.math.cast(usize, n) orelse return cfg.refuse("data_store", "gcode_store_size", error.InvalidValue)) catch |err|
                    return cfg.refuse("data_store", "gcode_store_size", if (err == error.InvalidCapacity) error.InvalidValue else err);
            }
            if (try optional(cfg.getInt("data_store", "temperature_store_size"))) |n| {
                if (n < 0) return cfg.refuse("data_store", "temperature_store_size", error.InvalidValue);
                if (n > 0) self.data_store_ctx.setTemperatureStoreSize(std.math.cast(usize, n) orelse return cfg.refuse("data_store", "temperature_store_size", error.InvalidValue)) catch |err|
                    return cfg.refuse("data_store", "temperature_store_size", if (err == error.InvalidCapacity) error.InvalidValue else err);
            }
        }

        self.file_ctx.queue_gcode_uploads = queue_gcode_uploads;

        if (cfg.get("file_manager", "file_system_observer")) |raw| {
            // Fail fast like sibling [file_manager]/[server] keys: a typo
            // ("inotfy") must not silently disable observation (stale
            // listings/metadata) while the operator believes inotify runs.
            if (std.ascii.eqlIgnoreCase(raw, "inotify")) {
                self.file_ctx.observer_kind = .inotify;
            } else if (std.ascii.eqlIgnoreCase(raw, "none")) {
                self.file_ctx.observer_kind = .none;
            } else {
                return cfg.refuse("file_manager", "file_system_observer", error.InvalidValue);
            }
        }

        if (cfg.get("file_manager", "excludes")) |raw| {
            self.file_ctx.setExcludes(raw) catch |err| return cfg.refuse("file_manager", "excludes", err);
        }

        if (cfg.get("klippy_apis", "hidden_objects")) |raw| {
            self.printer_ctx.setHiddenObjects(self.alloc, raw) catch |err| return cfg.refuse("klippy_apis", "hidden_objects", err);
        }

        try self.loadOptional(aio, .octoprint_compat, loadOctoPrint);
        try self.loadOptional(aio, .feather_updates, loadFeather);

        // Wire job_queue transition gcode/delay + behaviour flags from the
        // [job_queue] section.
        if (cfg.hasSection("job_queue")) {
            const tg = cfg.get("job_queue", "job_transition_gcode");
            const td: f64 = try optional(cfg.getFloat("job_queue", "job_transition_delay")) orelse 0.01;
            // getFloat already rejects non-finite text, but a negative
            // present value parses fine and setTransitionConfig would
            // silently clamp it to 0: the operator's delay never applies.
            // Fail fast like other bounded keys; absent keeps Moonraker's
            // 0.01 s default (the value `server.config` reports).
            if (td < 0 or !std.math.isFinite(td)) return cfg.refuse("job_queue", "job_transition_delay", error.InvalidValue);
            self.job_queue_ctx.setTransitionConfig(tg, td);
            // Moonraker defaults: both false.
            self.job_queue_ctx.setAutomaticTransition(try optional(cfg.getBoolean("job_queue", "automatic_transition")) orelse false);
            self.job_queue_ctx.load_on_startup = try optional(cfg.getBoolean("job_queue", "load_on_startup")) orelse false;
        }

        self.mqtt_ctx.server_info = self.info;
        try self.loadOptional(aio, .mqtt, loadMqtt);

        self.power_ctx.server_info = self.info;
        self.button_ctx.server_info = self.info;
        self.power_ctx.links = .{ .klippy = self.klippy_ctx, .mqtt = self.mqtt_ctx, .datadir = self.datadir, .home = self.mqtt_ctx.home_directory };
        self.power_ctx.configure(aio, cfg) catch |err| switch (err) {
            error.UnsupportedType => self.disable(.power),
            else => return err,
        };
        try self.button_ctx.configure(cfg);

        self.notifier_ctx.deinit(self.alloc);
        try self.applyNamedSections(cfg);
        self.history_ctx.restoreAuxTotals() catch |err|
            std.log.warn("history auxiliary totals not read yet: {}", .{err});

        try self.loadOptional(aio, .timelapse, loadTimelapse);
    }

    const Loader = fn (*App, std.Io, *const config_helper.ConfigParser) anyerror!void;

    /// Load the component of section `component`, if there is one.
    fn loadOptional(self: *App, aio: std.Io, component: methods.OptionalComponent, load: *const Loader) !void {
        if (self.cfg.?.hasSection(@tagName(component))) try self.loadComponent(aio, component, load);
    }

    /// As in Moonraker, a bad option disables its component, with a warning,
    /// and not the server. `load` must leave the component unconfigured on error.
    fn loadComponent(self: *App, aio: std.Io, component: methods.OptionalComponent, load: *const Loader) !void {
        const cfg = self.cfg.?;
        load(self, aio, cfg) catch |err| switch (err) {
            error.OutOfMemory, error.Canceled => return err,
            else => {
                self.info.skipSection(cfg, @tagName(component), err);
                self.disable(component);
            },
        };
    }

    /// Report `component` as failed and answer its endpoints with Not Found.
    /// Before the server accepts requests.
    fn disable(self: *App, component: methods.OptionalComponent) void {
        self.info.failComponent(component);
        self.reg.replaceHandlers(switch (component) {
            .analysis => self.analysis_ctx,
            .mqtt => self.mqtt_ctx,
            .octoprint_compat => self.octoprint_ctx,
            .power => self.power_ctx,
            .spoolman => self.spoolman_ctx,
            .td1 => self.td1_ctx,
            .timelapse => self.timelapse_ctx,
            .update_manager => self.update_ctx,
            else => return,
        }, componentNotLoaded);
    }

    fn loadTd1(self: *App, _: std.Io, cfg: *const config_helper.ConfigParser) !void {
        const baud = std.math.cast(u32, try optional(cfg.getInt("td1", "baudrate")) orelse 115200) orelse return cfg.reject("baudrate", error.InvalidValue);
        _ = serial_component.Serial.baudToSpeed(baud) catch |err| return cfg.reject("baudrate", err);
        self.td1_ctx.baud = baud;
    }

    fn loadPanelDue(self: *App, _: std.Io, cfg: *const config_helper.ConfigParser) !void {
        try self.paneldue.configure(cfg);
    }

    /// `[spoolman]` requires a server and a positive reporting interval.
    fn loadSpoolman(self: *App, _: std.Io, cfg: *const config_helper.ConfigParser) !void {
        const server = cfg.get("spoolman", "server") orelse return cfg.reject("server", error.NoOption);
        const sync_rate = try optional(cfg.getInt("spoolman", "sync_rate")) orelse spoolman_component.default_sync_rate_seconds;
        self.spoolman_ctx.setSyncRate(sync_rate) catch |err| return cfg.reject("sync_rate", err);
        // Last: a server starts the workers.
        self.spoolman_ctx.setServerUrl(server) catch |err| return cfg.reject("server", err);
        try self.history_ctx.trackSpools(self.spoolman_ctx.active_spool);
        self.spoolman_ctx.on_active_spool = activeSpoolSet;
        self.spoolman_ctx.on_active_spool_ctx = self.history_ctx;
    }

    /// `[update_manager]` and its `[update_manager <name>]` sections. Paths are
    /// recorded only; status does not fetch unless a later refresh asks it to.
    fn loadUpdateManager(self: *App, _: std.Io, cfg: *const config_helper.ConfigParser) !void {
        // Not the built-in sources: they would ignore what the section forbids.
        errdefer self.update_ctx.sources = &.{};
        const section = "update_manager";
        const auto_refresh = try optional(cfg.getBoolean(section, "enable_auto_refresh"));
        const interval = try optional(cfg.getInt(section, "refresh_interval"));
        if (interval) |hours| if (hours <= 0 or hours > 87_600) return cfg.reject("refresh_interval", error.InvalidValue);
        const window = if (cfg.get(section, "refresh_window")) |text|
            parseRefreshWindow(text) catch |err| return cfg.reject("refresh_window", err)
        else
            null;
        var arena = std.heap.ArenaAllocator.init(self.alloc);
        errdefer arena.deinit();
        const sources = try update_manager_component.sourcesFromConfig(arena.allocator(), cfg, self.info);
        if (self.update_sources_arena) |*old| old.deinit();
        self.update_sources_arena = arena;
        self.update_ctx.sources = sources;
        if (auto_refresh) |enabled| self.update_ctx.auto_refresh = enabled;
        if (interval) |hours| self.update_ctx.refresh_interval_hours = hours;
        if (window) |hours| {
            self.update_ctx.refresh_window_start = hours[0];
            self.update_ctx.refresh_window_end = hours[1];
        }
    }

    fn loadOctoPrint(self: *App, _: std.Io, cfg: *const config_helper.ConfigParser) !void {
        const section: Section = .{ .cfg = cfg, .name = "octoprint_compat" };
        var next = self.octoprint_ctx.*;
        inline for (.{ "enable_ufp", "flip_h", "flip_v", "rotate_90", "webcam_enabled" }) |name|
            @field(next, name) = try section.value(bool, name, @field(next, name));
        next.stream_url = section.text("stream_url") orelse next.stream_url;
        self.octoprint_ctx.* = next;
    }

    fn loadFeather(self: *App, _: std.Io, cfg: *const config_helper.ConfigParser) !void {
        if (cfg.get("feather_updates", "update_key")) |key| {
            if (key.len == 0 or key.len > 64) return cfg.reject("update_key", error.InvalidValue);
            self.feather.update_key = key;
        }
        self.feather.enabled = true;
    }

    fn loadTimelapse(self: *App, _: std.Io, cfg: *const config_helper.ConfigParser) !void {
        if (self.file_roots.len + 2 > max_file_roots) return error.TooManyFileRoots;
        self.timelapse_ctx.webcams = self.webcam_ctx;
        try self.timelapse_ctx.configure(cfg, self.datadir, self.mqtt_ctx.home_directory orelse self.datadir);
        try self.addTimelapseRoots();
    }

    /// Load every `[<kind> <name>]` section in file order. Moonraker serves
    /// without a section it rejects.
    fn applyNamedSections(self: *App, cfg: *const config_helper.ConfigParser) !void {
        const loaders = std.StaticStringMap(*const fn (*App, Section, []const u8) anyerror!void).initComptime(.{
            .{ "notifier", addNotifierSection },
            .{ "webcam", addWebcamSection },
            .{ "wled", addWledSection },
            .{ "history_field", addHistoryFieldSection },
            .{ "sensor", addSensorSection },
        });
        const names = try cfg.sectionNames(self.alloc);
        defer self.alloc.free(names);
        for (names) |section| {
            const kind, const name = std.mem.cutScalar(u8, section, ' ') orelse continue;
            if (name.len == 0) continue;
            const load = loaders.get(kind) orelse continue;
            load(self, .{ .cfg = cfg, .name = section }, name) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => self.info.skipSection(cfg, section, err),
            };
        }
    }

    fn addNotifierSection(self: *App, section: Section, name: []const u8) !void {
        self.notifier_ctx.addNotifier(self.alloc, .{
            .name = name,
            .url = try section.required("url"),
            .title = section.text("title"),
            .body = section.text("body"),
            .body_format = section.text("body_format"),
            .events = try section.required("events"),
        }) catch |err| return switch (err) {
            error.InvalidNotifierUrl => section.cfg.reject("url", err),
            error.InvalidBodyFormat => section.cfg.reject("body_format", err),
            else => err,
        };
    }

    fn addWebcamSection(self: *App, section: Section, name: []const u8) !void {
        self.webcam_ctx.addFromConfig(.{
            .name = name,
            .enabled = try section.value(bool, "enabled", true),
            .icon = section.text("icon") orelse "mdiWebcam",
            .aspect_ratio = section.text("aspect_ratio") orelse "4:3",
            .target_fps = try section.value(i64, "target_fps", 15),
            .target_fps_idle = try section.value(i64, "target_fps_idle", 5),
            .location = section.text("location") orelse "printer",
            .service = section.text("service") orelse "mjpegstreamer",
            .stream_url = try section.required("stream_url"),
            .snapshot_url = section.text("snapshot_url") orelse "",
            .flip_horizontal = try section.value(bool, "flip_horizontal", false),
            .flip_vertical = try section.value(bool, "flip_vertical", false),
            .rotation = try section.value(i64, "rotation", 0),
        }) catch |err| return if (err == error.InvalidParams) section.cfg.reject("stream_url", err) else err;
    }

    /// Moonraker wled.py: `type` http (address/port/protocol) or serial
    /// (serial/baud); other types fail the strip.
    fn addWledSection(self: *App, section: Section, name: []const u8) !void {
        const strip_type = section.text("type") orelse "http";
        var url_buf: [512]u8 = undefined;
        const transport: wled_component.Transport = if (std.ascii.eqlIgnoreCase(strip_type, "http")) http: {
            const address = try section.required("address");
            const port = try section.value(i64, "port", 80);
            if (port < 1 or port > 65535) return section.cfg.reject("port", error.InvalidPort);
            break :http .{ .http = std.mem.print(&url_buf, "{s}://{s}:{d}/json", .{ section.text("protocol") orelse "http", address, port }) catch |err| return section.cfg.reject("address", err) };
        } else if (std.ascii.eqlIgnoreCase(strip_type, "serial")) .{ .serial = .{
            .path = try section.required("serial"),
            .baud = std.math.cast(u32, try section.value(i64, "baud", wled_component.default_baud)) orelse return section.cfg.reject("baud", error.InvalidBaud),
        } } else return section.cfg.reject("type", error.UnsupportedType);
        const timeout_s = try section.value(f64, "timeout", 2.0);
        if (timeout_s <= 0) return section.cfg.reject("timeout", error.InvalidTimeout);
        const chain_count = std.math.cast(usize, try section.value(i64, "chain_count", 1)) orelse 0;
        if (chain_count == 0) return section.cfg.reject("chain_count", error.InvalidChainCount);
        const initial_preset = try section.value(i64, "initial_preset", -1);
        if (initial_preset < -1) return section.cfg.reject("initial_preset", error.InvalidPreset);
        if (transport == .serial) _ = serial_component.Serial.baudToSpeed(transport.serial.baud) catch |err| return section.cfg.reject("baud", err);
        try self.wled_ctx.addStrip(.{
            .name = name,
            .chain_count = chain_count,
            .initial_preset = initial_preset,
            .initial_color = .{
                try section.value(f64, "initial_red", 0.5),
                try section.value(f64, "initial_green", 0.5),
                try section.value(f64, "initial_blue", 0.5),
                try section.value(f64, "initial_white", 0.5),
            },
            .transport = transport,
            .timeout = .fromMilliseconds(std.math.lossyCast(i64, @min(timeout_s, machine_component.max_timeout_s) * std.time.ms_per_s)),
        });
    }

    fn addHistoryFieldSection(self: *App, section: Section, name: []const u8) !void {
        // `[spoolman]` provides this field without a section.
        if (std.mem.eql(u8, name, "spool_ids") and std.mem.eql(u8, section.text("provider") orelse "", "spoolman") and self.history_ctx.spoolField() != null) return;
        const strategy = history_component.AuxStrategy.parse(section.text("strategy") orelse "basic") catch |err| return section.cfg.reject("strategy", err);
        try self.history_ctx.registerAuxFieldOptions(try section.required("provider"), name, try section.required("parameter"), section.text("units"), strategy, .{
            .description = section.text("description"),
            .init_tracker = try section.value(bool, "init_tracker", false),
            .exclude_paused = try section.value(bool, "exclude_paused", false),
            .report_total = try section.value(bool, "report_total", true),
            .report_maximum = try section.value(bool, "report_maximum", false),
            .precision = try section.value(?i64, "precision", null),
        });
    }

    /// The state topic is subscribed when the broker connects.
    fn addSensorSection(self: *App, section: Section, name: []const u8) !void {
        const sensor_type = section.text("type") orelse "mqtt";
        if (!std.ascii.eqlIgnoreCase(sensor_type, "mqtt")) return section.cfg.reject("type", error.UnsupportedType);
        if (self.mqtt_ctx.config == null) {
            // As in Moonraker, the sensor needs [mqtt].
            self.info.failComponent(.mqtt);
            return section.cfg.reject("type", error.MqttNotConfigured);
        }
        const store_size = try section.value(i64, "sensor_store_size", sensor_component.default_store_size);
        if (store_size <= 0 or store_size > sensor_component.max_store_size) return section.cfg.reject("sensor_store_size", error.InvalidStoreSize);
        const qos = try section.value(i64, "qos", 0);
        if (qos < 0 or qos > 2) return section.cfg.reject("qos", error.InvalidQos);
        _ = try self.sensor_ctx.addSensor(name, .{
            .type = sensor_type,
            .name = section.text("name"),
            .store_size = @intCast(store_size),
            .state_topic = section.text("state_topic"),
            .state_response_template = section.text("state_response_template"),
            .config = section.cfg,
            .section = section.name,
        });
    }

    /// Set a mock command-runner on the machine component so tests don't
    /// exec real systemctl/reboot/shutdown commands on the host.
    pub fn setMachineRunCmdFn(self: *App, run_cmd_fn: MachineCtx.RunCmdFn, ctx: *anyopaque) void {
        self.machine_ctx.setRunCmdFn(run_cmd_fn, ctx);
    }

    /// Finish the running job as `server_exit`, as Moonraker does when it stops.
    /// Caller holds Core, or every other thread has ended.
    pub fn recordExitLocked(self: *App) void {
        self.history_ctx.handleServerExit(self.job_state_ctx.getLastStats());
    }

    /// Stop and join workers before freeing their dependencies.
    pub fn deinit(self: *App, io: std.Io) void {
        self.server_misc_ctx.deinit();
        // Stop the callback producer while every consumer is still alive.
        self.klippy_ctx.stop(io);
        self.analysis_ctx.stop(io);
        self.power_ctx.stopTimerWorker();
        self.button_ctx.stop();
        self.file_ctx.stopObserver();
        self.remote_calls.close(io);
        if (self.remote_worker) |*w| {
            // Cancel and join the worker's calls before component teardown.
            w.cancel(io);
        }
        while (self.remote_calls.getOneUncancelable(io)) |req| self.alloc.free(req) else |_| {}
        self.job_queue_ctx.cancelDelayTimer();
        // MQTT dispatch and sensor delivery borrow components torn down below.
        self.mqtt_ctx.deinit();
        self.timelapse_ctx.deinit();
        self.paneldue.deinit();
        self.update_ctx.deinit();
        self.analysis_ctx.deinit(self.alloc);
        self.announcements_ctx.deinit();
        self.sensor_ctx.stopSampler();
        self.recordExitLocked();
        // Stop Spoolman's socket and reporting workers before io/conns teardown.
        self.spoolman_ctx.deinit();
        // Stop the TD-1 discovery/poll thread (uses io + core) before teardown.
        self.td1_ctx.stopPolling();
        self.wled_ctx.stopInitialization();
        // Stop the machine proc_stat timer thread before tearing down
        // connections (the timer thread may access conns within emitProcStatUpdate).
        self.machine_ctx.deinit();
        self.conns.deinit(io);
        self.reg.deinit();
        self.dispatcher.deinit();
        // Auth context must be torn down before the store closes (it persists
        // users to the DataStore).
        self.auth_ctx.deinit();
        self.extensions_ctx.deinit();
        self.roots_arena.deinit();
        self.alloc.free(self.instance_uuid);
        self.file_ctx.deinit(); // frees the metadata cache
        if (self.update_sources_arena) |*arena| arena.deinit();
        self.power_ctx.deinit();
        self.button_ctx.deinit();
        self.wled_ctx.deinit();
        self.td1_ctx.deinit();
        self.printer_ctx.deinit(self.alloc);
        self.klippy_ctx.deinit();
        // Best-effort: shutdown continues if the temp tree cannot be removed.
        if (self.temp_datadir) std.Io.Dir.cwd().deleteTree(io, self.datadir) catch |err|
            std.log.warn("temp data directory {s} cleanup failed: {s}", .{ self.datadir, @errorName(err) });
        self.alloc.free(self.datadir);
        self.alloc.free(self.cors_domains);
        self.sensor_ctx.deinit();
        self.webcam_ctx.deinit();
        self.notifier_ctx.deinit(self.alloc);
        self.data_store_ctx.deinit();
        self.job_queue_ctx.deinit();
        self.job_state_ctx.deinit();
        self.history_ctx.deinit();
        self.db_store.deinit(self.alloc);
        if (self.cfg) |cfg| {
            cfg.deinit();
            self.alloc.destroy(cfg);
        }
        if (self.config_path_owned) |path| self.alloc.free(path);
        // Every pointer to a single item is a component `initWithStoreTmp` created.
        inline for (@typeInfo(App).@"struct".field_names) |name| {
            const field = @typeInfo(@FieldType(App, name));
            if (field == .pointer and field.pointer.size == .one) self.alloc.destroy(@field(self, name));
        }
    }

    /// Register ALL currently-implemented endpoints, JSON-RPC methods, and
    /// transport routes in one place. This is the single authoritative list of
    /// what phobos exposes. Extend this function when adding new handlers.
    fn registerAll(self: *App) !void {
        // Core HTTP + JSON-RPC endpoints: server.info, server.config.
        try methods.registerCore(self.reg, self.info);

        // Database component: server.database.* endpoints.
        try db_component.registerDatabase(self.reg, self.db_ctx);

        // History component: server.history.* endpoints.
        try history_component.registerHistory(self.reg, self.history_ctx);
        try timelapse_component.register(self.reg, self.timelapse_ctx);

        // Job queue component: server.job_queue.* endpoints.
        try job_queue_component.registerJobQueue(self.reg, self.job_queue_ctx);

        // Announcements component: server.announcements.* endpoints.
        try announcements_component.registerAnnouncements(self.reg, self.announcements_ctx);

        // Data store component: server.gcode_store + server.temperature_store.
        try data_store_component.registerDataStore(self.reg, self.data_store_ctx);

        // Server misc component: server.restart + server.logs.rollover.
        try server_misc_component.registerServerMisc(self.reg, self.server_misc_ctx);

        // Notifier component: server.notifiers.list + debug.notifiers.test.
        try notifier_component.registerNotifier(self.reg, self.notifier_ctx);

        // Webcam component: server.webcams.* endpoints.
        try webcam_component.registerWebcam(self.reg, self.webcam_ctx);

        // Sensor component: server.sensors.* endpoints.
        try sensor_component.registerSensor(self.reg, self.sensor_ctx);

        // Authorization component: access.* endpoints.
        try authorization_component.registerAuthorization(self.reg, self.auth_ctx);

        // Spoolman component: server.spoolman.* endpoints.
        try spoolman_component.registerSpoolman(self.reg, self.spoolman_ctx);

        // MQTT component: server.mqtt.* endpoints.
        try mqtt_component.registerMqtt(self.reg, self.mqtt_ctx);

        // Extensions component: server.extensions.* + connection.* endpoints.
        try extensions_component.registerExtensions(self.reg, self.extensions_ctx);

        // Analysis component: server.analysis.* endpoints.
        try analysis_component.registerAnalysis(self.reg, self.analysis_ctx);

        // File manager component: server.files.* endpoints.
        try file_manager_component.registerFileManager(self.reg, self.file_ctx);

        // Machine component: machine.* + machine.proc_stats endpoints.
        try machine_component.registerMachine(self.reg, self.machine_ctx);

        // Update manager component: machine.update.* endpoints.
        try update_manager_component.registerUpdateManager(self.reg, self.update_ctx);

        // Power device component: machine.device_power.* endpoints.
        try power_component.registerPower(self.reg, self.power_ctx);

        // WLED component: machine.wled.* endpoints.
        try wled_component.registerWled(self.reg, self.wled_ctx);

        // TD-1 component: machine.td1.* endpoints.
        try td1_component.registerTd1(self.reg, self.td1_ctx);

        // Printer component: printer.* endpoints (proxied to Klippy). With no
        // Klippy connection every handler returns the 503 disconnected error.
        try printer_component.registerPrinter(self.reg, self.printer_ctx);

        // OctoPrint compatibility shim: /api/* (HTTP-only, no JSON-RPC).
        try octoprint_component.registerOctoPrint(self.reg, self.octoprint_ctx);

        // Zeroconf/SSDP discovery: /server/zeroconf/ssdp (HTTP-only).
        try zeroconf_component.registerZeroconf(self.reg, self.zeroconf_ctx);

        // WS-only endpoints (server.connection.identify, server.websocket.id):
        // handled inside the WS transport layer per-connection (they need the
        // live *Connection). Register them as WEBSOCKET-only endpoints so they
        // appear in the API surface (both as endpoints and JSON-RPC methods);
        // the derived dispatcher entry points at a no-op stub the WS layer
        // intercepts before the dispatcher is consulted.
        try self.reg.registerEndpoint(
            .{ .path = "/server/connection/identify", .methods = &.{.POST}, .transports = &.{.WEBSOCKET}, .auth_required = false },
            @ptrCast(self.info),
            wsStubHandler,
        );
        try self.reg.registerEndpoint(
            .{ .path = "/server/websocket/id", .methods = &.{.GET}, .transports = &.{.WEBSOCKET} },
            @ptrCast(self.info),
            wsStubHandler,
        );
        // Guard: the registry-derived names must match the WS layer constants,
        // or the WS interception in transport/ws.zig would never fire.
        comptime {
            std.debug.assert(std.mem.eql(u8, ws.identify_method, "server.connection.identify"));
            std.debug.assert(std.mem.eql(u8, ws.websocket_id_method, "server.websocket.id"));
        }

        // `bindFeather` sets the handler once App is at its final address.
        self.klippy_ctx.remote_methods = &klippy_remote_methods;
        try self.dispatcher.registerEntry("paneldue_beep", .{ .ctx = self.info, .handler = wsStubHandler, .transports = &.{.INTERNAL} });
    }

    /// Read or create `<datadir>/.moonraker.uuid` and point webcam config uids
    /// at it. Moonraker writes `uuid4().hex` once and keeps that file.
    fn ensureInstanceUuid(self: *App, io: std.Io) void {
        if (self.instance_uuid.len == 0) self.loadInstanceUuid(io) catch |err|
            std.log.warn("instance uuid is unavailable: {s}", .{@errorName(err)});
        self.webcam_ctx.instance_uuid = self.instance_uuid;
    }

    /// Read `.moonraker.uuid`, or write a new one when it is missing or invalid.
    fn loadInstanceUuid(self: *App, io: std.Io) !void {
        const name = ".moonraker.uuid";
        var dir = try std.Io.Dir.cwd().openDir(io, self.datadir, .{});
        defer dir.close(io);
        var hex: [32]u8 = undefined;
        var raw: [80]u8 = undefined;
        const text = dir.readFile(io, name, &raw) catch |err| text: {
            if (err != error.FileNotFound) std.log.warn("instance uuid file read failed: {s}; generating a new one", .{@errorName(err)});
            break :text "";
        };
        if (!webcam_component.canonicalInstanceHex(text, &hex)) {
            if (text.len != 0) std.log.warn("instance uuid file has invalid content; generating a new one", .{});
            var bytes: [16]u8 = undefined;
            try io.randomSecure(&bytes);
            bytes[6] = (bytes[6] & 0x0f) | 0x40;
            bytes[8] = (bytes[8] & 0x3f) | 0x80;
            hex = std.fmt.bytesToHex(bytes, .lower);
            saveInstanceUuid(io, dir, name, &hex) catch |err|
                std.log.warn("instance uuid not saved: {s}; it will change on restart", .{@errorName(err)});
        }
        self.instance_uuid = try self.alloc.dupe(u8, &hex);
    }

    /// Replace the file durably: a lost uuid would change every webcam uid.
    fn saveInstanceUuid(io: std.Io, dir: std.Io.Dir, name: []const u8, hex: []const u8) !void {
        var pending = try dir.createFileAtomic(io, name, .{ .replace = true });
        defer pending.deinit(io);
        try pending.file.writeStreamingAll(io, hex);
        try pending.file.sync(io);
        try pending.replace(io);
        try dir_sync.syncHandle(dir, io);
    }

    /// Bind App pointers only after init returned it to its final address.
    fn bindFeather(self: *App) void {
        self.timelapse_ctx.rpc = timelapseRpc;
        self.timelapse_ctx.rpc_ctx = self;
        self.timelapse_ctx.queue = timelapseQueue;
        self.timelapse_ctx.queue_ctx = self;
        self.update_ctx.response_handler = featherProgress;
        self.update_ctx.response_ctx = self;
        self.file_ctx.upload_prompt = uploadPrompt;
        self.file_ctx.upload_prompt_ctx = self;
        self.feather.updates = self.update_ctx;
        self.feather.idle = featherPrinterIdle;
        self.feather.idle_ctx = self;
        self.feather.cmd = featherCmd;
        self.feather.cmd_ctx = self;
        self.feather.klippy_send = featherKlippySend;
        self.feather.klippy_send_ctx = self;
        self.klippy_ctx.remote_handler = onKlippyRemoteMethod;
        self.klippy_ctx.remote_handler_ctx = self;
        self.klippy_ctx.event_ctx = self;
        self.klippy_ctx.before_status = beforeKlippyStatus;
        self.klippy_ctx.on_state = onKlippyState;
        self.klippy_ctx.on_status = onKlippyStatus;
        self.klippy_ctx.on_gcode = onKlippyGcode;
        self.power_ctx.action_ctx = self;
        self.power_ctx.service_action = powerServiceAction;
        self.power_ctx.service_validate = powerServiceValidate;
        self.power_ctx.firmware_restart = powerFirmwareRestart;
        self.job_queue_ctx.on_queued = onJobQueued;
        self.job_queue_ctx.on_queued_ctx = self;
        self.button_ctx.method_ctx = self;
        self.button_ctx.call_method = buttonCallMethod;
        self.dispatcher.methods.getPtr("paneldue_beep").?.ctx = self;
        self.dispatcher.methods.getPtr("paneldue_beep").?.handler = paneldueBeep;
    }

    /// Moonraker registers `config_examples` and `docs` only after Klippy
    /// reports `klipper_path` and those directories exist. A missing directory
    /// is skipped. `..` in the path is rejected. The callback must copy; this
    /// joins new owned paths onto `file_roots`.
    pub fn registerKlipperRoots(self: *App, klipper_path: []const u8) void {
        if (klipper_path.len < 2 or klipper_path[0] != '/') return;
        if (std.mem.eql(u8, klipper_path, "/")) return;
        if (std.mem.find(u8, klipper_path, "..") != null) return;
        const io = self.file_ctx.io orelse return;
        self.addReadRoot(io, "config_examples", klipper_path, "config");
        self.addReadRoot(io, "docs", klipper_path, "docs");
    }

    fn onKlipperPaths(ctx: *anyopaque, klipper_path: []const u8, log_file: []const u8) void {
        const self: *App = @ptrCast(@alignCast(ctx));
        const io = self.file_ctx.io orelse return;
        self.core.run(io, App.registerKlipperRoots, .{ self, klipper_path });
        self.core.run(io, file_manager_component.FileCtx.setKlippyLog, .{ self.file_ctx, log_file });
    }

    fn addReadRoot(self: *App, io: std.Io, name: []const u8, parent: []const u8, child: []const u8) void {
        const joined = std.Io.Dir.path.join(self.alloc, &.{ parent, child }) catch return;
        defer self.alloc.free(joined);
        var dir = std.Io.Dir.cwd().openDir(io, joined, .{}) catch return;
        dir.close(io);
        const index = for (self.file_roots, 0..) |r, i| {
            if (std.mem.eql(u8, r.name, name)) break i;
        } else self.file_roots.len;
        const arena = self.roots_arena.allocator();
        if (index < self.file_roots.len) {
            if (std.mem.eql(u8, self.file_roots[index].path, joined)) return;
            const copy = arena.alloc(FileRoot, max_file_roots) catch return;
            @memcpy(copy[0..self.file_roots.len], self.file_roots);
            copy[index].path = arena.dupe(u8, joined) catch return;
            self.publishRoots(copy[0..self.file_roots.len]);
        } else self.appendRoot(name, joined, false) catch return;
        self.file_ctx.observeRoot(name);
    }

    fn addTimelapseRoots(self: *App) !void {
        try self.appendRoot("timelapse", self.timelapse_ctx.output_path, true);
        try self.appendRoot("timelapse_frames", self.timelapse_ctx.frame_path, false);
    }

    /// Add one root in the spare capacity. `name` is a literal; `path` is copied.
    fn appendRoot(self: *App, name: []const u8, path: []const u8, full_access: bool) !void {
        const count = self.file_roots.len;
        if (count == max_file_roots) return error.TooManyFileRoots;
        const grown = self.file_roots.ptr[0 .. count + 1];
        grown[count] = .{ .name = name, .path = try self.roots_arena.allocator().dupe(u8, path), .full_access = full_access };
        self.publishRoots(grown);
    }

    fn publishRoots(self: *App, roots: []FileRoot) void {
        self.file_roots = roots;
        self.file_ctx.setRoots(roots);
        self.syncRegisteredDirectories();
    }

    /// Read `[mqtt]` like mqtt.py: `address` is required, `instance_name`
    /// defaults to the host name and `api_qos` to `default_qos`.
    fn loadMqtt(self: *App, aio: std.Io, cfg: *const config_helper.ConfigParser) !void {
        const address = cfg.get("mqtt", "address") orelse return cfg.reject("address", error.NoOption);
        const port = std.math.cast(u16, try optional(cfg.getInt("mqtt", "port")) orelse 1883) orelse return cfg.reject("port", error.InvalidPort);
        const default_qos = try optional(cfg.getInt("mqtt", "default_qos")) orelse 0;
        const api_qos: ?i64 = try optional(cfg.getInt("mqtt", "api_qos"));
        if (default_qos < 0 or default_qos > 2) return cfg.reject("default_qos", error.InvalidQos);
        if (api_qos) |qos| if (qos < 0 or qos > 2) return cfg.reject("api_qos", error.InvalidQos);
        const enable_api = try optional(cfg.getBoolean("mqtt", "enable_moonraker_api")) orelse true;
        const enable_tls = try optional(cfg.getBoolean("mqtt", "enable_tls")) orelse false;
        const protocol = mqtt_proto.Protocol.parse(cfg.get("mqtt", "mqtt_protocol") orelse "v3.1.1") catch |err| return cfg.reject("mqtt_protocol", err);
        const status_interval = if (cfg.hasOption("mqtt", "status_interval")) blk: {
            const value = try cfg.getFloat("mqtt", "status_interval");
            if (value <= 0.25) return cfg.reject("status_interval", error.InvalidStatusInterval);
            break :blk value;
        } else 0;
        const split_status = try optional(cfg.getBoolean("mqtt", "publish_split_status")) orelse false;
        var config_arena = std.heap.ArenaAllocator.init(self.alloc);
        defer config_arena.deinit();
        const objects = mqtt_component.parseStatusObjects(config_arena.allocator(), cfg.get("mqtt", "status_objects") orelse "") catch |err| return cfg.reject("status_objects", err);
        var generated_id: [23]u8 = undefined;
        const requested_id = cfg.get("mqtt", "client_id") orelse "";
        const client_id = if (protocol == .v31 and requested_id.len == 0) blk: {
            var random: [8]u8 = undefined;
            try aio.randomSecure(&random);
            break :blk try std.mem.print(&generated_id, "phobos{s}", .{std.fmt.bytesToHex(random, .lower)});
        } else requested_id;
        var credentials = try mqtt_credentials.load(self.alloc, aio, self.datadir, self.mqtt_ctx.home_directory, cfg);
        defer credentials.deinit();
        var host_buf: [64]u8 = undefined; // HOST_NAME_MAX
        // `/proc` is absent in some chroots; a missing hostname file must
        // not abort `[mqtt]` loading (other host probes here tolerate it).
        const instance_name = cfg.get("mqtt", "instance_name") orelse blk: {
            const host = std.Io.Dir.cwd().readFile(aio, "/proc/sys/kernel/hostname", &host_buf) catch "";
            const trimmed = std.mem.trim(u8, host, &std.ascii.whitespace);
            break :blk if (trimmed.len == 0) "phobos" else trimmed;
        };
        self.mqtt_ctx.setConfig(.{
            .address = address,
            .protocol = protocol,
            .clock_io = aio,
            .status_objects = objects,
            .status_interval = status_interval,
            .publish_split_status = split_status,
            .port = port,
            .username = credentials.username,
            .password = credentials.password,
            .client_id = client_id,
            .instance_name = instance_name,
            .default_qos = default_qos,
            .api_qos = api_qos,
            .enable_moonraker_api = enable_api,
            .enable_tls = enable_tls,
        }) catch |err| return if (err == error.InvalidInstanceName) cfg.reject("instance_name", err) else err;
    }

    /// Inject before requests are served. The embedding owns backend authentication.
    pub fn setAnalysisRunner(self: *App, runner: ?analysis_component.Runner) void {
        self.analysis_ctx.setRunner(runner);
    }

    fn loadAnalysis(self: *App, _: std.Io, cfg: *const config_helper.ConfigParser) !void {
        const configured = cfg.get("analysis", "platform") orelse "auto";
        const builtin = @import("builtin");
        const plat: []const u8 = if (contains(&.{ "linux", "rpi", "osx" }, configured))
            configured
        else if (!std.mem.eql(u8, configured, "auto"))
            return cfg.reject("platform", error.InvalidValue)
        else if (builtin.os.tag == .macos)
            "osx"
        else if (builtin.cpu.arch == .arm or builtin.cpu.arch == .aarch64)
            "rpi"
        else
            "linux";
        const seconds = try optional(cfg.getInt("analysis", "estimator_timeout")) orelse 600;
        if (seconds <= 0) return cfg.reject("estimator_timeout", error.InvalidValue);
        const bin_name = try self.alloc.print("klipper_estimator_{s}", .{plat});
        defer self.alloc.free(bin_name);
        const bin = try std.Io.Dir.path.join(self.alloc, &.{ self.datadir, "tools", "klipper_estimator", bin_name });
        errdefer self.alloc.free(bin);
        var cfg_path = try std.Io.Dir.path.join(self.alloc, &.{ self.datadir, "tools", "klipper_estimator", "default_estimator_cfg.json" });
        errdefer self.alloc.free(cfg_path);
        if (cfg.get("analysis", "estimator_config")) |rel| {
            const trimmed = std.mem.trim(u8, rel, " \t/");
            var segments = std.mem.splitScalar(u8, trimmed, '/');
            while (segments.next()) |segment| if (std.mem.eql(u8, segment, "..")) return cfg.reject("estimator_config", error.InvalidValue);
            var local = std.heap.ArenaAllocator.init(self.alloc);
            defer local.deinit();
            const path = file_manager_component.resolveRequestPath(self.file_ctx, local.allocator(), try local.allocator().print("config/{s}", .{trimmed})) catch |err| return cfg.reject("estimator_config", err);
            const file = path.openFile(self.analysis_ctx.io.?, local.allocator()) catch |err| return cfg.reject("estimator_config", err);
            file.close(self.analysis_ctx.io.?);
            const custom = try self.alloc.dupe(u8, path.abs);
            self.alloc.free(cfg_path);
            cfg_path = custom;
        }
        const options = try analysis_component.parseOptions(cfg);
        self.analysis_ctx.options = options;
        self.file_ctx.auto_analysis = if (options.auto) self.analysis_ctx else null;
        if (self.analysis_ctx.paths_owned) {
            self.alloc.free(self.analysis_ctx.estimator_path);
            self.alloc.free(self.analysis_ctx.estimator_config);
        }
        self.analysis_ctx.estimator_path = bin;
        self.analysis_ctx.estimator_config = cfg_path;
        self.analysis_ctx.paths_owned = true;
        self.analysis_ctx.timeout = .fromSeconds(@min(seconds, machine_component.max_timeout_s));
    }

    fn notifyUserChange(self: *App, io: std.Io, change: authorization_component.UserChange, user: []const u8) !void {
        var arena = std.heap.ArenaAllocator.init(self.alloc);
        defer arena.deinit();
        var object: std.json.ObjectMap = .empty;
        try object.put(arena.allocator(), "username", .{ .string = user });
        var params: std.json.Array = .init(arena.allocator());
        try params.append(.{ .object = object });
        // The callback runs under Core except for a creation.
        return switch (change) {
            .created => self.bus.emit(io, notify.names.user_created, .{ .array = params }),
            .logged_out => self.bus.emitLocked(io, notify.names.user_logged_out, .{ .array = params }),
            .deleted => self.bus.emitLocked(io, notify.names.user_deleted, .{ .array = params }),
        };
    }

    /// Returns the HTTP transport Server configured with this App's components.
    /// The caller must supply a live `io` (from a threaded event loop). The
    /// returned Server borrows all App-owned pointers; the App must outlive it.
    pub fn httpServer(self: *App, io: std.Io) http_transport.Server {
        // Rebind after App is at its final address (init returned it by value).
        self.bindFeather();
        self.auth_ctx.on_user_change = onUserChange;
        self.auth_ctx.on_user_change_ctx = self;
        if (self.remote_worker == null) {
            self.remote_calls = .init(&self.remote_call_buf);
            self.remote_worker = io.concurrent(remoteWorker, .{ self, io }) catch |err| blk: {
                self.remote_calls.close(io);
                std.log.warn("Klipper remote methods disabled: {}", .{err});
                break :blk null;
            };
        }
        self.ensureInstanceUuid(io);
        // Temperature store needs io to lock its buffer from the RPC handler.
        // Wire Core+io into the dispatcher so it takes the Core lock per-method
        // (read-only `off_core` methods skip it). Without this every JSON-RPC
        // method would run unlocked.
        self.dispatcher.setRuntime(self.core, io);
        self.job_state_ctx.io = io;
        self.data_store_ctx.setIo(io);
        // Wire the live io into the spoolman component so it can emit
        // notify_active_spool_set to connected WebSocket clients.
        self.spoolman_ctx.setIo(io);
        // Spoolman WebSocket, deletion pushes and periodic filament reports.
        self.spoolman_ctx.on_spool_deleted = spoolmanSpoolDeleted;
        self.spoolman_ctx.on_spool_deleted_ctx = self;
        self.spoolman_ctx.startWs();
        // TD-1 filament sensor: background USB discovery + serial polling.
        self.td1_ctx.setIo(io);
        self.td1_ctx.setCore(self.core);
        if (self.cfg != null and self.cfg.?.hasSection("td1") and !self.info.failed.contains(.td1)) self.td1_ctx.startPolling() catch |err|
            std.log.warn("TD1 discovery disabled: {}", .{err});
        // Wire io into the file manager so it can emit notify_filelist_changed.
        self.file_ctx.setIo(io);
        self.analysis_ctx.io = io;
        self.analysis_ctx.core = self.core;
        self.klippy_ctx.on_klipper_paths = onKlipperPaths;
        self.klippy_ctx.on_klipper_paths_ctx = self;
        // Wire io into the machine component for /proc & /sys reads.
        self.machine_ctx.core = self.core;
        self.machine_ctx.setIo(io) catch |err|
            std.log.warn("machine proc_stat worker not started: {}", .{err});
        // Wire io into the update manager so it can emit notify_update_response /
        // notify_update_refreshed to connected WebSocket clients.
        self.update_ctx.setIo(io);
        // Wire io into the power component so it can emit notify_power_changed.
        self.power_ctx.setIo(io);
        // Handlers hold Core from here on; device HTTP releases it.
        self.power_ctx.core = self.core;
        self.button_ctx.io = io;
        self.button_ctx.core = self.core;
        self.wled_ctx.setIo(io);
        self.wled_ctx.core = self.core;
        self.wled_ctx.startInitialization() catch |err|
            std.log.warn("WLED initialization disabled: {}", .{err});
        self.sensor_ctx.setIo(io);
        // Wire io into the job queue so it can emit notify_job_queue_changed.
        self.job_queue_ctx.setIo(io);
        // Wire io into the history component so it can emit notify_history_changed.
        self.history_ctx.setIo(io);
        // Wire io into the announcements component so it can emit notify_announcement_*.
        self.announcements_ctx.setIo(io);
        // Wire io into the webcam component so it can emit notify_webcams_changed.
        self.webcam_ctx.setIo(io);
        // Wire io into the klippy connection so it can connect and handshake.
        self.klippy_ctx.setIo(io);
        if (self.timelapse_ctx.enabled) self.klippy_ctx.addSubscriptionObject("gcode_macro _START_PRINT") catch |err|
            std.log.warn("timelapse subscription: {}", .{err});
        self.paneldue.bind(io, self.alloc, self.core, self.klippy_ctx, self.file_ctx);
        self.paneldue.start() catch |err| std.log.warn("PanelDue startup: {}", .{err});
        // Wire io into MQTT and, when a broker is configured, connect to it in
        // the background (a slow/unreachable broker must not stall startup).
        self.mqtt_ctx.io = io;
        // Bridge inbound MQTT messages → sensors (under the Core lock) and
        // subscribe sensor topics on connect.
        self.sensor_mqtt_bridge = .{ .app = self };
        self.mqtt_ctx.on_message = SensorMqttBridge.onMessage;
        self.mqtt_ctx.on_message_ctx = &self.sensor_mqtt_bridge;
        // JSON-RPC-over-MQTT bridge: dispatch api_request frames through the
        // shared dispatcher and publish the response.
        self.mqtt_ctx.api_dispatch = mqttApiDispatch;
        self.mqtt_ctx.api_dispatch_ctx = self;
        self.mqtt_ctx.on_connected = SensorMqttBridge.onConnected;
        self.mqtt_ctx.on_connected_ctx = &self.sensor_mqtt_bridge;
        self.mqtt_ctx.on_connection = SensorMqttBridge.onConnection;
        self.mqtt_ctx.on_connection_ctx = &self.sensor_mqtt_bridge;
        var power_devices = self.power_ctx.devices.valueIterator();
        while (power_devices.next()) |dev| {
            const driver = dev.driver orelse continue;
            if (driver.kind == .klipper_device) self.klippy_ctx.addSubscriptionObject(driver.opt("object_name").?) catch |err|
                std.log.warn("Klippy power subscription failed: {}", .{err});
        }
        self.mqtt_ctx.start();
        var subscription_arena = std.heap.ArenaAllocator.init(self.alloc);
        defer subscription_arena.deinit();
        const selectors = self.mqtt_ctx.statusSubscription(subscription_arena.allocator()) catch |err| blk: {
            std.log.warn("MQTT Klippy subscription: {}", .{err});
            break :blk std.json.Value{ .object = .empty };
        };
        for (selectors.object.keys()) |name| self.klippy_ctx.addSubscriptionObject(name) catch |err|
            std.log.warn("MQTT Klippy subscription '{s}': {}", .{ name, err });
        // Wire connections and io into ServerInfo so server.info reports live
        // websocket_count.
        self.info.conns = self.conns;
        self.info.io = io;
        return .{
            .io = io,
            .core = self.core,
            .reg = self.reg,
            .dispatcher = self.dispatcher,
            .conns = self.conns,
            .auth = self.auth_ctx,
            .file_ctx = self.file_ctx,
            .datadir = self.datadir,
            .klippy_ctx = self.klippy_ctx,
            .extensions_ctx = self.extensions_ctx,
            .cors_domains = self.cors_domains,
            .use_xheaders = self.use_xheaders,
            .max_websocket_connections = self.max_websocket_connections,
            .http_header_timeout = self.http_header_timeout,
            .http_body_timeout = self.http_body_timeout,
            .octoprint_upload = !self.info.failed.contains(.octoprint_compat),
        };
    }
};

/// Announce an account change. The connections of a user that is logged out or
/// deleted still get the notification and then lose their access. The user's
/// bridges end first, because a slow client can hold up the notification.
fn onUserChange(ctx: *anyopaque, change: authorization_component.UserChange, user: []const u8) void {
    const instance: *App = @ptrCast(@alignCast(ctx));
    const io = instance.auth_ctx.io;
    if (change != .created) instance.conns.endBridges(io, user);
    instance.notifyUserChange(io, change, user) catch |err|
        std.log.warn("notification about a user ({t}) not sent: {t}", .{ change, err });
    if (change != .created) instance.conns.invalidateUser(io, user);
}

/// Answers the endpoints of a component `App.disable` turned off. Moonraker
/// registers none for it.
fn componentNotLoaded(_: *anyopaque, _: std.json.Value, _: std.mem.Allocator) anyerror!std.json.Value {
    return error.NotFound;
}

/// `[update_manager] refresh_window`: two distinct hours from 0 to 23. An equal
/// pair would match every hour.
fn parseRefreshWindow(text: []const u8) error{InvalidValue}![2]i64 {
    var hours: [2]i64 = undefined;
    var count: usize = 0;
    var tokens = std.mem.tokenizeAny(u8, text, "-,\n\t ");
    while (tokens.next()) |token| : (count += 1) {
        if (count == hours.len or !config_helper.validSeparators(token)) return error.InvalidValue;
        hours[count] = std.fmt.parseInt(i64, token, 10) catch return error.InvalidValue;
        if (hours[count] < 0 or hours[count] > 23) return error.InvalidValue;
    }
    if (count != hours.len or hours[0] == hours[1]) return error.InvalidValue;
    return hours;
}

/// Placeholder handler for WS-only methods registered in the dispatcher for
/// reflection purposes. The real implementations in `transport/ws.zig`
/// intercept those method names before the dispatcher is consulted.
fn wsStubHandler(_: *anyopaque, _: std.json.Value, _: std.mem.Allocator) anyerror!std.json.Value {
    return error.WsOnlyMethod;
}

/// Dispatch a parsed MQTT API request through the JSON-RPC dispatcher and
/// return the response bytes. Wired into MqttCtx.api_dispatch; runs on the MQTT
/// reader thread, which does not hold Core. The dispatcher takes Core per
/// method, so wrapping this in core.run would deadlock. The reader handles one
/// request at a time, so no method open to MQTT may wait for Klippy.
fn mqttApiDispatch(ctx: *anyopaque, request: std.json.Value, alloc: std.mem.Allocator) anyerror![]u8 {
    const app: *App = @ptrCast(@alignCast(ctx));
    // MQTT requests carry no credentials: `need_auth` makes every
    // `auth_required` method answer "Unauthorized" (denied) instead of
    // executing as a trusted caller. The broker session is the trust
    // boundary the operator configures; in-band identity is not accepted.
    return app.dispatcher.handleParsedRoot(.{
        .transport = .MQTT,
        .need_auth = true,
        .screen = .{ .ctx = app.mqtt_ctx, .run = MqttCtx.screenRequest },
    }, request, alloc);
}

/// The active spool changed. Runs under Core.
fn activeSpoolSet(ctx: *anyopaque, spool_id: ?i64) void {
    const history: *HistoryCtx = @ptrCast(@alignCast(ctx));
    history.recordSpool(spool_id);
}

/// Spoolman WS spool-deletion hook: clear the active spool (if it was the
/// deleted one) under the Core lock. Runs off the WS supervisor thread.
fn spoolmanSpoolDeleted(ctx: *anyopaque, spool_id: i64) void {
    const app: *App = @ptrCast(@alignCast(ctx));
    const io = app.spoolman_ctx.io orelse return;
    app.core.run(io, SpoolmanCtx.handleSpoolDeletedLocked, .{ app.spoolman_ctx, spool_id }) catch |err|
        std.log.warn("failed to clear deleted spool {d}: {}", .{ spool_id, err });
}

/// Glue between the MQTT reader thread and the sensor component. Inbound
/// messages enter the sensor store under the Core lock so they serialize with
/// JSON-RPC handlers and notifications.
pub const SensorMqttBridge = struct {
    app: *App = undefined,

    pub fn onConnection(ctx: *anyopaque, connected: bool) void {
        const self: *SensorMqttBridge = @ptrCast(@alignCast(ctx));
        const app = self.app;
        const io = app.mqtt_ctx.io orelse return;
        app.core.run(io, PowerCtx.onBrokerState, .{ app.power_ctx, connected });
        app.core.run(io, SensorCtx.onMqttConnection, .{ app.sensor_ctx, connected });
    }

    /// MQTT inbound-message hook. Runs sensor ingestion under the Core lock.
    pub fn onMessage(ctx: *anyopaque, topic: []const u8, payload: []const u8) void {
        const self: *SensorMqttBridge = @ptrCast(@alignCast(ctx));
        const app = self.app;
        const io = app.mqtt_ctx.io orelse return;
        var arena = std.heap.ArenaAllocator.init(app.alloc);
        defer arena.deinit();
        app.core.run(io, PowerCtx.onBrokerMessage, .{ app.power_ctx, topic, payload, arena.allocator() });
        app.core.run(io, SensorCtx.ingestMqttMessage, .{ app.sensor_ctx, topic, payload, arena.allocator() });
    }

    /// MQTT post-connect hook: subscribe every MQTT sensor's state topic.
    pub fn onConnected(ctx: *anyopaque) void {
        const self: *SensorMqttBridge = @ptrCast(@alignCast(ctx));
        const app = self.app;
        const io = app.mqtt_ctx.io orelse return;
        var arena = std.heap.ArenaAllocator.init(app.alloc);
        defer arena.deinit();
        const topics = app.core.run(io, copyTopics, .{ self, arena.allocator() }) catch |err| {
            std.log.warn("sensor topics not subscribed: {}", .{err});
            return;
        };
        for (topics) |t| app.mqtt_ctx.subscribeTopicLive(t.topic, t.qos);
        const drivers = app.core.run(io, copyPowerTopics, .{ self, arena.allocator() }) catch |err| {
            std.log.warn("power topics not subscribed: {}", .{err});
            return;
        };
        for (drivers) |d| app.mqtt_ctx.subscribeTopicLive(d.topic, d.qos);
        publishMissedStatus(app, io, arena.allocator()) catch |err|
            std.log.warn("MQTT: Klipper's status not published on connect: {}", .{err});
    }

    /// Klipper gave its first status before the broker was connected: ask again.
    pub fn publishMissedStatus(app: *App, io: std.Io, alloc: std.mem.Allocator) !void {
        const selectors = try app.mqtt_ctx.missedStatus(alloc) orelse return;
        var params: std.json.ObjectMap = .empty;
        try params.put(alloc, "objects", selectors);
        const reply = try app.klippy_ctx.requestQuiet("objects/query", .{ .object = params }, alloc);
        if (reply != .object) return error.InvalidStatus;
        const status = reply.object.get("status") orelse return error.InvalidStatus;
        try app.core.run(io, MqttCtx.klippyStatus, .{ app.mqtt_ctx, status, reply.object.get("eventtime") orelse return error.InvalidStatus });
    }

    /// A `qos` of 0 selects `[mqtt] default_qos` (see `MqttCtx.subscribeTopicLive`).
    const Topic = struct { topic: []const u8, qos: u2 };
    fn copyPowerTopics(self: *SensorMqttBridge, alloc: std.mem.Allocator) ![]Topic {
        var topics: std.ArrayList(Topic) = .empty;
        var it = self.app.power_ctx.devices.valueIterator();
        while (it.next()) |dev| {
            const d = dev.driver orelse continue;
            if (d.kind != .mqtt) continue;
            try topics.append(alloc, .{ .topic = try alloc.dupe(u8, d.opt("state_topic").?), .qos = try std.fmt.parseInt(u2, d.opt("qos") orelse "0", 10) });
        }
        return topics.toOwnedSlice(alloc);
    }

    fn copyTopics(self: *SensorMqttBridge, alloc: std.mem.Allocator) ![]Topic {
        var topics: std.ArrayList(Topic) = .empty;
        var it = self.app.sensor_ctx.sensors.iterator();
        while (it.next()) |entry| {
            const topic = entry.value_ptr.*.state_topic orelse continue;
            const section = try alloc.print("sensor {s}", .{entry.key_ptr.*});
            // Range-checked when the section was read; an absent option is 0.
            const qos: i64 = if (self.app.cfg) |cfg| cfg.getInt(section, "qos") catch 0 else 0;
            try topics.append(alloc, .{ .topic = try alloc.dupe(u8, topic), .qos = std.math.cast(u2, qos) orelse 0 });
        }
        return topics.toOwnedSlice(alloc);
    }
};

/// Dispatches a gcode request to Klippy on behalf of the job_queue component.
/// This is the adapter that bridges job_queue's anyopaque dispatch to
/// KlippyCtx.requestOffCore(). Called via JobQueueCtx.setKlippyDispatch.
fn jobQueueKlippyDispatch(klippy_opaque: *anyopaque, method: []const u8, params: std.json.Value, alloc: std.mem.Allocator) anyerror!std.json.Value {
    const k: *KlippyConnectionCtx = @ptrCast(@alignCast(klippy_opaque));
    // Job dispatch runs on a dedicated worker thread
    // (job_queue.scheduleNextJobDispatch) that holds no Core and is not the
    // Klippy reader (which would block on its own response).
    return k.requestOffCore(method, params, alloc);
}

/// Adapters bridging the OctoPrint shim's Klippy callbacks (kept opaque so
/// `octoprint_compat.zig` does not import `klippy_connection.zig`) to
/// KlippyCtx. Called via OctoPrintCtx.run_gcode / klippy_connected.
fn octoprintKlippyRequest(klippy_opaque: *anyopaque, command: []const u8, alloc: std.mem.Allocator) anyerror!std.json.Value {
    const k: *KlippyConnectionCtx = @ptrCast(@alignCast(klippy_opaque));
    var script: std.json.ObjectMap = .empty;
    try script.put(alloc, "script", .{ .string = command });
    return k.request("gcode/script", .{ .object = script }, alloc);
}

fn octoprintKlippyConnected(klippy_opaque: *anyopaque) bool {
    const k: *KlippyConnectionCtx = @ptrCast(@alignCast(klippy_opaque));
    return k.isConnected();
}

// --- tests ---------------------------------------------------------------

const tmp_path = @import("testutil/tmp_path.zig");

test "deinit drains queued remote calls even without a worker" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = path_buf[0..try tmp.dir.realPath(std.testing.io, &path_buf)];
    var instance = try App.init(alloc, std.testing.io, path);
    instance.remote_calls = .init(&instance.remote_call_buf);
    const req = (try remoteMethodRequest(alloc, "set_wled", .null)).?;
    try std.testing.expectEqualStrings(
        \\{"jsonrpc":"2.0","method":"set_wled","params":{}}
    , req);
    try instance.remote_calls.putAll(std.testing.io, &.{req});
    // deinit must free the queued request (a leak here fails the leak check
    // at test end) and leave the queue empty for its drain loop to exit.
    instance.deinit(std.testing.io);
}

/// App whose datadir is `tmp`.
fn testApp(alloc: std.mem.Allocator, io: std.Io, tmp: *std.testing.TmpDir) !App {
    const data_path = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(data_path);
    return App.init(alloc, io, data_path);
}

test "App.init registers server.info and server.config" {
    const alloc = std.testing.allocator;
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var app = try testApp(alloc, io, &tmp);
    defer app.deinit(io);

    // HTTP routes present in the registry.
    try std.testing.expect(app.reg.lookup(.GET, "/server/info") != null);
    try std.testing.expect(app.reg.lookup(.GET, "/server/config") != null);

    // JSON-RPC methods present in the dispatcher.
    try std.testing.expect(app.dispatcher.methods.get("server.info") != null);
    try std.testing.expect(app.dispatcher.methods.get("server.config") != null);
}

test "setConfig [server] use_xheaders false is what httpServer serves" {
    const alloc = std.testing.allocator;
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cfg_buf: [64]u8 = undefined;
    const cfg_path = try tmp_path.path(&cfg_buf, &tmp, "moonraker.conf");
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = cfg_path, .data = "[server]\nuse_xheaders: false\n" });

    var app = try testApp(alloc, io, &tmp);
    defer app.deinit(io);
    const before = app.httpServer(io);
    try std.testing.expect(before.use_xheaders);
    try app.setConfig(io, cfg_path);
    const after = app.httpServer(io);
    try std.testing.expect(!after.use_xheaders);
}

test "setConfig rejects invalid security and server values, valid values apply" {
    const aio = std.testing.io;
    const alloc = std.testing.allocator;
    const bad_configs = [_][]const u8{
        "[authorization]\nforce_logins: ture\n",
        "[authorization]\nenable_api_key: maybe\n",
        "[authorization]\nlogin_timeout: -5\n",
        "[authorization]\nlogin_timeout: soon\n",
        "[authorization]\nmax_login_attempts: 0\n",
        "[authorization]\nmax_login_attempts: few\n",
        "[server]\nuse_xheaders: perhap\n",
        "[server]\nmax_websocket_connections: many\n",
        "[server]\nmax_websocket_connections: 0\n",
        "[server]\nmax_websocket_connections: -1\n",
        "[machine]\nscript_timeout: 0\n",
        "[machine]\nscript_timeout: -2\n",
        "[machine]\nscript_timeout: nan\n",
        "[machine]\nscript_timeout: inf\n",
        "[data_store]\ngcode_store_size: -1\n",
        "[data_store]\ntemperature_store_size: -1\n",
        "[server]\nhttp_header_timeout: soon\n",
        "[job_queue]\njob_transition_delay: -1\n",
    };
    for (bad_configs) |data| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try tmp.dir.writeFile(aio, .{ .sub_path = "bad.cfg", .data = data });
        const path = try tmp.dir.realPathFileAlloc(aio, "bad.cfg", alloc);
        defer alloc.free(path);
        var app = try testApp(alloc, aio, &tmp);
        defer app.deinit(aio);
        try std.testing.expectError(error.InvalidValue, app.setConfig(aio, path));
        try std.testing.expect(!app.auth_ctx.force_logins);
        try std.testing.expect(app.auth_ctx.enable_api_key);
        try std.testing.expectEqual(@as(i64, 90), app.auth_ctx.login_timeout_days);
        try std.testing.expect(app.use_xheaders);
    }
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(aio, .{ .sub_path = "good.cfg", .data = "[authorization]\nforce_logins: true\nlogin_timeout: 30\nmax_login_attempts: 4\n[server]\nuse_xheaders: false\nhttp_header_timeout: 120\n" });
    const path = try tmp.dir.realPathFileAlloc(aio, "good.cfg", alloc);
    defer alloc.free(path);
    var app = try testApp(alloc, aio, &tmp);
    defer app.deinit(aio);
    try app.setConfig(aio, path);
    try std.testing.expect(app.auth_ctx.force_logins);
    // The section without `trusted_clients` trusts nobody.
    try std.testing.expect(!app.auth_ctx.trusted.isTrusted(try std.Io.net.IpAddress.parse("127.0.0.1", 0)));
    try std.testing.expectEqual(@as(i64, 30), app.auth_ctx.login_timeout_days);
    try std.testing.expectEqual(4, app.auth_ctx.max_login_attempts.?);
    try std.testing.expect(!app.use_xheaders);
    try std.testing.expectEqual(@as(i64, 120), app.http_header_timeout.toSeconds());
    try std.testing.expectEqual(@as(i64, 120), app.httpServer(aio).http_header_timeout.toSeconds());
}

test "setConfig accepts persistent_files with a trailing slash" {
    const aio = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [64]u8 = undefined;
    const path = try tmp_path.path(&path_buf, &tmp, "moonraker.conf");
    try tmp.dir.writeFile(aio, .{ .sub_path = "moonraker.conf", .data = "[update_manager ui]\ntype: web\nrepo: owner/ui\npath: /srv/ui\npersistent_files:\n    themes/\n    config.json\n" });
    var app = try testApp(std.testing.allocator, aio, &tmp);
    defer app.deinit(aio);
    try app.setConfig(aio, path);
    for (app.update_ctx.sources) |source| {
        if (!std.mem.eql(u8, source.name, "ui")) continue;
        try std.testing.expectEqual(@as(usize, 2), source.persistent_files.len);
        return std.testing.expectEqualStrings("themes", source.persistent_files[0]);
    }
    return error.TestExpectedSource;
}

test "http_header_timeout out of range fails startup instead of silently changing the bound" {
    const aio = std.testing.io;
    const alloc = std.testing.allocator;
    for ([_][]const u8{ "[server]\nhttp_header_timeout: 0\n", "[server]\nhttp_header_timeout: 99999\n", "[server]\nhttp_header_timeout: -3\n" }) |data| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try tmp.dir.writeFile(aio, .{ .sub_path = "edge.cfg", .data = data });
        const path = try tmp.dir.realPathFileAlloc(aio, "edge.cfg", alloc);
        defer alloc.free(path);
        var app = try testApp(alloc, aio, &tmp);
        defer app.deinit(aio);
        try std.testing.expectError(error.InvalidValue, app.setConfig(aio, path));
        try std.testing.expectEqual(http_transport.default_http_header_timeout.toSeconds(), app.http_header_timeout.toSeconds());
    }
    // Both bounds are accepted verbatim.
    for ([_]i64{ 1, 3600 }) |secs| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var buf: [64]u8 = undefined;
        const data = try std.mem.print(&buf, "[server]\nhttp_header_timeout: {d}\n", .{secs});
        try tmp.dir.writeFile(aio, .{ .sub_path = "edge.cfg", .data = data });
        const path = try tmp.dir.realPathFileAlloc(aio, "edge.cfg", alloc);
        defer alloc.free(path);
        var app = try testApp(alloc, aio, &tmp);
        defer app.deinit(aio);
        try app.setConfig(aio, path);
        try std.testing.expectEqual(secs, app.http_header_timeout.toSeconds());
    }
    // http_body_timeout mirrors the same bounds and wiring.
    for ([_][]const u8{ "[server]\nhttp_body_timeout: 0\n", "[server]\nhttp_body_timeout: 99999\n" }) |data| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try tmp.dir.writeFile(aio, .{ .sub_path = "edge.cfg", .data = data });
        const path = try tmp.dir.realPathFileAlloc(aio, "edge.cfg", alloc);
        defer alloc.free(path);
        var app = try testApp(alloc, aio, &tmp);
        defer app.deinit(aio);
        try std.testing.expectError(error.InvalidValue, app.setConfig(aio, path));
        try std.testing.expectEqual(http_transport.default_http_body_timeout.toSeconds(), app.http_body_timeout.toSeconds());
    }
    {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try tmp.dir.writeFile(aio, .{ .sub_path = "edge.cfg", .data = "[server]\nhttp_body_timeout: 120\n" });
        const path = try tmp.dir.realPathFileAlloc(aio, "edge.cfg", alloc);
        defer alloc.free(path);
        var app = try testApp(alloc, aio, &tmp);
        defer app.deinit(aio);
        try app.setConfig(aio, path);
        try std.testing.expectEqual(@as(i64, 120), app.http_body_timeout.toSeconds());
        try std.testing.expectEqual(@as(i64, 120), app.httpServer(aio).http_body_timeout.toSeconds());
    }
}

test "fuzz setConfig security values never panic and reject invalid spellings" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            const aio = std.testing.io;
            const alloc = std.testing.allocator;
            var bytes: [24]u8 = undefined;
            smith.bytesWithHash(&bytes, 0);
            for (&bytes) |*b| b.* = 'a' + b.* % 26;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var buf: [128]u8 = undefined;
            const data = try std.mem.print(&buf, "[authorization]\nforce_logins: {s}\n", .{bytes});
            try tmp.dir.writeFile(aio, .{ .sub_path = "f.cfg", .data = data });
            const path = try tmp.dir.realPathFileAlloc(aio, "f.cfg", alloc);
            defer alloc.free(path);
            var app = try testApp(alloc, aio, &tmp);
            defer app.deinit(aio);
            if (app.setConfig(aio, path)) {
                try std.testing.expect(app.auth_ctx.force_logins);
            } else |err| {
                try std.testing.expectEqual(error.InvalidValue, err);
                try std.testing.expect(!app.auth_ctx.force_logins);
            }
        }
    }.run, .{});
}

test "a late config error retains borrowed configuration until App teardown" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const aio = std.testing.io;
    try tmp.dir.writeFile(aio, .{ .sub_path = "invalid.cfg", .data = "[job_queue]\nload_on_startup: invalid\n" });
    const path = try tmp.dir.realPathFileAlloc(aio, "invalid.cfg", std.testing.allocator);
    defer std.testing.allocator.free(path);
    const data_path = try tmp.dir.realPathFileAlloc(aio, ".", std.testing.allocator);
    defer std.testing.allocator.free(data_path);
    var server_app = try App.init(std.testing.allocator, aio, data_path);
    defer server_app.deinit(aio);
    try std.testing.expectError(error.InvalidValue, server_app.setConfig(aio, path));
    try std.testing.expect(server_app.cfg != null);
    try std.testing.expectEqualStrings("invalid", server_app.cfg.?.get("job_queue", "load_on_startup").?);
    try std.testing.expect(server_app.info.cfg == server_app.cfg);
    try std.testing.expectEqualStrings(path, server_app.config_path_owned.?);
}

test "setConfig loads trusted clients, update sources, and feather_updates" {
    const alloc = std.testing.allocator;
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cfg_buf: [64]u8 = undefined;
    const cfg_path = try tmp_path.path(&cfg_buf, &tmp, "moonraker.conf");
    const body =
        \\[server]
        \\klippy_uds_address: /no/such/klippy.sock
        \\
        \\[authorization]
        \\trusted_clients:
        \\    0.0.0.0/0
        \\
        \\[update_manager]
        \\enable_system_updates: False
        \\
        \\[feather_updates]
        \\update_key: forge-x
        \\
        \\[update_manager forge-x]
        \\type: git_repo
        \\channel: dev
        \\path: /no/such/forge-x
        \\origin: https://github.com/DrA1ex/ff5m.git
        \\primary_branch: 1.4.2
        \\
        \\[update_manager fluidd]
        \\type: web
        \\repo: fluidd-core/fluidd
        \\path: /no/such/fluidd
        \\
    ;
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = cfg_path, .data = body });

    var app = try testApp(alloc, io, &tmp);
    defer app.deinit(io);
    try app.setConfig(io, cfg_path);

    const addr = try std.Io.net.IpAddress.parse("8.8.8.8", 0);
    try std.testing.expect(app.auth_ctx.trusted.isTrusted(addr));
    try std.testing.expectEqualStrings("/no/such/klippy.sock", app.klippy_ctx.uds_path);
    try std.testing.expect(app.feather.enabled);
    try std.testing.expectEqualStrings("forge-x", app.feather.update_key);
    try std.testing.expectEqual(klippy_remote_methods.len, app.klippy_ctx.remote_methods.len);
    try std.testing.expect(app.klippy_ctx.remote_handler != null);

    var saw_system = false;
    var saw_forge = false;
    for (app.update_ctx.sources) |s| {
        if (std.mem.eql(u8, s.name, "system")) saw_system = true;
        if (std.mem.eql(u8, s.name, "forge-x")) {
            saw_forge = true;
            try std.testing.expectEqualStrings("ff5m", s.repo_name);
            try std.testing.expectEqualStrings("1.4.2", s.branch);
        }
    }
    try std.testing.expect(!saw_system);
    try std.testing.expect(saw_forge);

    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const built = try methods.serverInfoHandler(app.info, .null, arena.allocator());
    var found_update = false;
    var found_octo = false;
    var found_feather = false;
    for (built.object.get("components").?.array.items) |c| {
        if (std.mem.eql(u8, c.string, "update_manager")) found_update = true;
        if (std.mem.eql(u8, c.string, "octoprint_compat")) found_octo = true;
        if (std.mem.eql(u8, c.string, "feather_updates")) found_feather = true;
    }
    try std.testing.expect(found_update);
    // No [octoprint_compat] section: Moonraker does not load it, so it is not reported.
    try std.testing.expect(!found_octo);
    try std.testing.expect(found_feather);

    const status = try feather_updates_component.statusResponse(&app.feather, arena.allocator(), 3);
    try std.testing.expectEqual(@as(i64, 3), status.object.get("token").?.integer);
    // Config points forge-x at /no/such/forge-x, so buildGitStatus leaves
    // version/remote_version at "?"; forgeXUpdateSnapshot rejects "?" via
    // versionOf, so statusResponse must take its error branch with that
    // exact message and no snapshot keys. The old `error.len>0 or
    // installed_version!=null` passed on either branch, hiding a regression
    // that returned an empty error with no snapshot (updateResponse would
    // then misread it as a valid, empty offer).
    try std.testing.expectEqualStrings("InvalidStatus", status.object.get("error").?.string);
    try std.testing.expect(status.object.get("installed_version") == null);
    try std.testing.expect(status.object.get("available") == null);

    const Rec = struct {
        method: []const u8 = "",
        fn send(ctx: *anyopaque, _: std.mem.Allocator, method: []const u8, _: std.json.Value) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.method = method;
        }
    };
    var rec = Rec{};
    app.feather.klippy_send = Rec.send;
    app.feather.klippy_send_ctx = &rec;
    var params: std.json.ObjectMap = .empty;
    try params.put(arena.allocator(), "token", .{ .integer = 1 });
    var frame: std.json.ObjectMap = .empty;
    try frame.put(arena.allocator(), "params", .{ .object = params });
    // Remote calls queue for the worker; run the one queued call here.
    app.remote_calls = .init(&app.remote_call_buf);
    app.klippy_ctx.io = io;
    try app.klippy_ctx.dispatchRemoteMethod(io, "feather_request_forge_x_update_status", .{ .object = frame });
    try std.testing.expectEqualStrings("", rec.method);
    runRemoteCall(&app, try app.remote_calls.getOne(io));
    try std.testing.expectEqualStrings("feather/update_status", rec.method);
    try std.testing.expectEqualStrings("feather_request_forge_x_update_status", app.klippy_ctx.remote_methods[0]);
    try std.testing.expectEqualStrings("feather_start_forge_x_update", app.klippy_ctx.remote_methods[1]);
    try std.testing.expectEqualStrings("feather_reset_forge_x_update", app.klippy_ctx.remote_methods[2]);
}

test "dispatchFrame: id-less reset uses the daemon runner and does not spawn git" {
    const alloc = std.testing.allocator;
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cfg_buf: [64]u8 = undefined;
    const cfg_path = try tmp_path.path(&cfg_buf, &tmp, "moonraker.conf");
    const body =
        \\[feather_updates]
        \\update_key: forge-x
        \\
        \\[update_manager forge-x]
        \\type: git_repo
        \\channel: dev
        \\path: /no/such/feather-repo
        \\origin: https://github.com/DrA1ex/ff5m.git
        \\primary_branch: 1.4.2
        \\
    ;
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = cfg_path, .data = body });

    var app = try testApp(alloc, io, &tmp);
    defer app.deinit(io);
    try app.setConfig(io, cfg_path);
    app.bindFeather();
    // No package runner: apt and pip updates are refused before they start.
    try std.testing.expect(app.update_ctx.shell == null);
    try std.testing.expect(app.update_ctx.io == null);
    app.info.klippy_connected = true;
    app.info.klippy_state = "ready";

    const SpawnRec = struct {
        alloc: std.mem.Allocator,
        cmds: std.ArrayList([]const u8),
        fn spawn(ctx: *anyopaque, call_alloc: std.mem.Allocator, argv: []const []const u8) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            var buf: std.ArrayList(u8) = .empty;
            defer buf.deinit(call_alloc);
            for (argv, 0..) |arg, i| {
                if (i != 0) try buf.append(call_alloc, ' ');
                try buf.appendSlice(call_alloc, arg);
            }
            try self.cmds.append(self.alloc, try self.alloc.dupe(u8, buf.items));
        }
    };
    var rec = SpawnRec{ .alloc = alloc, .cmds = .empty };
    defer {
        for (rec.cmds.items) |s| alloc.free(s);
        rec.cmds.deinit(alloc);
    }
    app.git_spawn = SpawnRec.spawn;
    app.git_spawn_ctx = &rec;

    try std.testing.expectError(error.Refused, featherCmd(&app, alloc, &.{ "git", "reboot" }));
    try std.testing.expectError(error.Refused, featherCmd(&app, alloc, &.{"shutdown"}));
    try std.testing.expectError(error.Refused, featherCmd(&app, alloc, &.{"poweroff"}));
    try std.testing.expectEqual(@as(usize, 0), rec.cmds.items.len);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    try featherCmd(&app, arena_state.allocator(), &.{ "machine.update.client", "forge-x" });
    try std.testing.expectEqual(@as(usize, 0), rec.cmds.items.len);
    try std.testing.expectError(error.UpdateFailed, featherCmd(&app, arena_state.allocator(), &.{ "machine.update.client", "missing-source" }));

    const Prog = struct {
        alloc: std.mem.Allocator,
        methods: std.ArrayList([]const u8),
        states: std.ArrayList([]const u8),
        fn send(ctx: *anyopaque, _: std.mem.Allocator, method: []const u8, params: std.json.Value) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            try self.methods.append(self.alloc, try self.alloc.dupe(u8, method));
            if (params == .object) {
                if (params.object.get("state")) |st| {
                    if (st == .string) try self.states.append(self.alloc, try self.alloc.dupe(u8, st.string));
                }
            }
        }
    };
    var prog = Prog{ .alloc = alloc, .methods = .empty, .states = .empty };
    defer {
        for (prog.methods.items) |s| alloc.free(s);
        prog.methods.deinit(alloc);
        for (prog.states.items) |s| alloc.free(s);
        prog.states.deinit(alloc);
    }
    app.feather.klippy_send = Prog.send;
    app.feather.klippy_send_ctx = &prog;

    const payload = "{\"method\":\"feather_reset_forge_x_update\",\"params\":{\"token\":8}}";
    try std.testing.expect(std.mem.find(u8, payload, "\"id\"") == null);
    app.remote_calls = .init(&app.remote_call_buf);
    app.klippy_ctx.io = io;
    try app.klippy_ctx.dispatchFrame(io, payload);
    runRemoteCall(&app, try app.remote_calls.getOne(io));
    try std.testing.expectEqual(@as(usize, 2), rec.cmds.items.len);
    try std.testing.expectEqualStrings("git -C /no/such/feather-repo reset --hard HEAD", rec.cmds.items[0]);
    try std.testing.expectEqualStrings("git -C /no/such/feather-repo clean -fd", rec.cmds.items[1]);
    try std.testing.expectEqualStrings("feather/update_progress", prog.methods.items[0]);
    try std.testing.expectEqualStrings("reset_complete", prog.states.items[0]);
}

test "setConfig loads announcement subscriptions and gcode store size" {
    const alloc = std.testing.allocator;
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cfg_buf: [64]u8 = undefined;
    const cfg_path = try tmp_path.path(&cfg_buf, &tmp, "moonraker.conf");
    const body =
        \\[announcements]
        \\dev_mode: True
        \\subscriptions:
        \\    fluidd
        \\
        \\[data_store]
        \\gcode_store_size: 2
        \\temperature_store_size: 3
        \\
    ;
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = cfg_path, .data = body });

    var app = try testApp(alloc, io, &tmp);
    defer app.deinit(io);
    try app.setConfig(io, cfg_path);
    try std.testing.expect(app.announcements_ctx.dev_mode);
    try std.testing.expectEqual(@as(usize, 2), app.data_store_ctx.gcode_ring.entries.buffer.len);
    try std.testing.expectEqual(@as(usize, 3), app.data_store_ctx.temp_capacity);
    try app.data_store_ctx.pushGcodeCommand("one", 1);
    try app.data_store_ctx.pushGcodeCommand("two", 2);
    try app.data_store_ctx.pushGcodeCommand("three", 3);
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const feeds = try announcements_component.handleListFeeds(@ptrCast(app.announcements_ctx), .null, arena.allocator());
    var found = false;
    for (feeds.object.get("feeds").?.array.items) |f| {
        if (std.mem.eql(u8, f.string, "fluidd")) found = true;
    }
    try std.testing.expect(found);
    const store = try data_store_component.handleGcodeStore(@ptrCast(app.data_store_ctx), .null, arena.allocator());
    try std.testing.expectEqual(@as(usize, 2), store.object.get("gcode_store").?.array.items.len);
}

test "setConfig [octoprint_compat] is what /api/settings returns" {
    const alloc = std.testing.allocator;
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cfg_buf: [64]u8 = undefined;
    const cfg_path = try tmp_path.path(&cfg_buf, &tmp, "moonraker.conf");
    const body =
        \\[octoprint_compat]
        \\enable_ufp: false
        \\flip_h: true
        \\rotate_90: true
        \\webcam_enabled: false
        \\stream_url: http://cam/stream
        \\
    ;
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = cfg_path, .data = body });

    var app = try testApp(alloc, io, &tmp);
    defer app.deinit(io);
    try app.setConfig(io, cfg_path);
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const settings = try octoprint_component.handleSettings(@ptrCast(app.octoprint_ctx), .null, arena.allocator());
    try std.testing.expect(settings.object.get("plugins").?.object.get("UltimakerFormatPackage") == null);
    const webcam = settings.object.get("webcam").?.object;
    try std.testing.expect(webcam.get("flipH").?.bool);
    try std.testing.expect(webcam.get("rotate90").?.bool);
    try std.testing.expect(!webcam.get("webcamEnabled").?.bool);
    try std.testing.expectEqualStrings("http://cam/stream", webcam.get("streamUrl").?.string);

    const info = try methods.serverInfoHandler(app.info, .null, arena.allocator());
    const reported = info.object.get("components").?.array.items;
    try std.testing.expectEqualStrings("octoprint_compat", reported[reported.len - 1].string);
    for (reported) |c| try std.testing.expect(!std.mem.eql(u8, c.string, "update_manager"));
}

test "setConfig loads [webcam name] cameras into the list" {
    const alloc = std.testing.allocator;
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cfg_buf: [64]u8 = undefined;
    const cfg_path = try tmp_path.path(&cfg_buf, &tmp, "moonraker.conf");
    const body =
        \\[webcam cam]
        \\enabled: True
        \\service: mjpegstreamer-adaptive
        \\stream_url: /webcam/?action=stream
        \\snapshot_url: /webcam/?action=snapshot
        \\
        \\[webcam Example]
        \\enabled: False
        \\stream_url: http://your_IP:8080/?action=stream
        \\snapshot_url: http://your_IP:8080/?action=snapshot
        \\
        \\[webcam broken]
        \\enabled: maybe
        \\stream_url: /broken
        \\
    ;
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = cfg_path, .data = body });

    var app = try testApp(alloc, io, &tmp);
    defer app.deinit(io);
    const uuid_path = try alloc.print("{s}/.moonraker.uuid", .{app.datadir});
    defer alloc.free(uuid_path);
    {
        const uuid_file = try std.Io.Dir.cwd().createFile(io, uuid_path, .{});
        defer uuid_file.close(io);
        var wbuf: [64]u8 = undefined;
        var w = uuid_file.writer(io, &wbuf);
        try w.interface.writeAll("a48b28888e484d4fac9b7bc09e068dea");
        try w.interface.flush();
    }
    try app.setConfig(io, cfg_path);

    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const listed = try webcam_component.handleWebcamList(@ptrCast(app.webcam_ctx), .null, arena.allocator());
    const cams = listed.object.get("webcams").?.array;
    try std.testing.expectEqual(@as(usize, 2), cams.items.len);
    const cam = cams.items[0].object;
    try std.testing.expectEqualStrings("cam", cam.get("name").?.string);
    try std.testing.expectEqualStrings("1616e509-4515-53e4-8cd8-74875fb859c9", cam.get("uid").?.string);
    try std.testing.expectEqualStrings("config", cam.get("source").?.string);
    try std.testing.expectEqualStrings("mjpegstreamer-adaptive", cam.get("service").?.string);
    try std.testing.expectEqualStrings("/webcam/?action=stream", cam.get("stream_url").?.string);
    try std.testing.expect(cam.get("enabled").?.bool);
    const example = cams.items[1].object;
    try std.testing.expectEqualStrings("Example", example.get("name").?.string);
    try std.testing.expectEqualStrings("e98363d4-af2e-5f41-8515-e84af7baf3c2", example.get("uid").?.string);
    try std.testing.expect(!example.get("enabled").?.bool);
}

test "setConfig [machine] provider simple restarts through script_path and does not reboot" {
    const alloc = std.testing.allocator;
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cfg_buf: [64]u8 = undefined;
    const cfg_path = try tmp_path.path(&cfg_buf, &tmp, "moonraker.conf");
    const body =
        \\[machine]
        \\provider: simple
        \\supervisord_config_path: provider config.conf
        \\script_path: /no/such/scripts
        \\script_timeout: 12
        \\validate_service: false
        \\validate_config: false
        \\
    ;
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = cfg_path, .data = body });

    var app = try testApp(alloc, io, &tmp);
    defer app.deinit(io);
    try app.setConfig(io, cfg_path);
    try std.testing.expectEqualStrings("simple", app.machine_ctx.provider_name);
    try std.testing.expectEqualStrings("provider config.conf", app.machine_ctx.supervisord_config_path.?);
    try std.testing.expectEqualStrings("/no/such/scripts", app.machine_ctx.script_path);
    try std.testing.expectEqual(@as(f64, 12), app.machine_ctx.script_timeout_s);

    const Rec = struct {
        path: []const u8 = "",
        action: []const u8 = "",
        calls: usize = 0,
        alloc: std.mem.Allocator,
        fn run(ctx: *anyopaque, _: std.mem.Allocator, argv: []const []const u8) anyerror!machine_component.MachineCtx.RunCmdResult {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.calls += 1;
            if (argv.len >= 1) self.path = try self.alloc.dupe(u8, argv[0]);
            if (argv.len >= 2) self.action = try self.alloc.dupe(u8, argv[1]);
            return .{ .stdout = &.{}, .stderr = &.{} };
        }
    };
    var rec = Rec{ .alloc = alloc };
    defer if (rec.path.len > 0) alloc.free(rec.path);
    defer if (rec.action.len > 0) alloc.free(rec.action);
    app.setMachineRunCmdFn(Rec.run, @ptrCast(&rec));
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const params = try std.json.parseFromSlice(std.json.Value, arena.allocator(), "{\"service\":\"klipper\"}", .{});
    defer params.deinit();
    const restarted = try machine_component.handleServiceRestart(@ptrCast(app.machine_ctx), params.value, arena.allocator());
    try std.testing.expectEqualStrings("ok", restarted.string);
    try std.testing.expectEqualStrings("/no/such/scripts/klipper", rec.path);
    try std.testing.expectEqualStrings("restart", rec.action);
    // AGENT: NEVER turn these two calls into systemctl/reboot/shutdown/poweroff.
    // They must stay no-ops. rec.calls stays 1 (the service restart only).
    // Implementing the real command reboots the machine that runs the tests.
    _ = try machine_component.handleReboot(@ptrCast(app.machine_ctx), .null, arena.allocator());
    _ = try machine_component.handleShutdown(@ptrCast(app.machine_ctx), .null, arena.allocator());
    try std.testing.expectEqual(@as(usize, 1), rec.calls);
}

test "setConfig loads auto-refresh, excludes, and hidden objects" {
    const alloc = std.testing.allocator;
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cfg_buf: [64]u8 = undefined;
    const cfg_path = try tmp_path.path(&cfg_buf, &tmp, "moonraker.conf");
    const body =
        \\[update_manager]
        \\enable_auto_refresh: False
        \\refresh_interval: 168
        \\refresh_window: 0-5
        \\
        \\[file_manager]
        \\file_system_observer: none
        \\queue_gcode_uploads: True
        \\excludes:
        \\    gcodes/.mod
        \\    gcodes/logFiles
        \\
        \\[klippy_apis]
        \\hidden_objects:
        \\    output_pin level_h1
        \\    output_pin power_off
        \\
    ;
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = cfg_path, .data = body });

    var app = try testApp(alloc, io, &tmp);
    defer app.deinit(io);
    try app.setConfig(io, cfg_path);
    try std.testing.expect(!app.update_ctx.auto_refresh);
    try std.testing.expectEqual(@as(i64, 168), app.update_ctx.refresh_interval_hours);
    try std.testing.expectEqual(@as(i64, 0), app.update_ctx.refresh_window_start);
    try std.testing.expectEqual(@as(i64, 5), app.update_ctx.refresh_window_end);
    try std.testing.expect(app.update_ctx.refresh_thread == null);
    try std.testing.expectEqual(.none, app.file_ctx.observer_kind);
    try std.testing.expect(app.file_ctx.queue_gcode_uploads);
    try std.testing.expect(app.file_ctx.observer == null);
    try std.testing.expect(file_manager_component.pathExcluded(app.file_ctx.excludes, "gcodes", ".mod"));
    try std.testing.expect(file_manager_component.pathExcluded(app.file_ctx.excludes, "gcodes", "logFiles/a.log"));
    try std.testing.expect(!app.update_ctx.tickAutoRefresh(2));
    try std.testing.expectEqual(@as(usize, 2), app.printer_ctx.hidden_objects.len);
    try std.testing.expectEqualStrings("output_pin level_h1", app.printer_ctx.hidden_objects[0]);
    try std.testing.expectEqualStrings("output_pin power_off", app.printer_ctx.hidden_objects[1]);
}

test "setConfig refuses an invalid file_system_observer value" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    // A typo must fail fast (like sibling [file_manager] keys), not silently
    // degrade to .none with stale listings while believing inotify runs.
    for ([_][]const u8{ "inotfy", "inotifyy", "poll", "" }) |raw| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const data = try std.fmt.allocPrint(alloc, "[file_manager]\nfile_system_observer: {s}\n", .{raw});
        defer alloc.free(data);
        try tmp.dir.writeFile(io, .{ .sub_path = "moonraker.conf", .data = data });
        const path = try tmp.dir.realPathFileAlloc(io, "moonraker.conf", alloc);
        defer alloc.free(path);
        var application = try testApp(alloc, io, &tmp);
        defer application.deinit(io);
        try std.testing.expectEqual(.inotify, application.file_ctx.observer_kind);
        try std.testing.expectError(error.InvalidValue, application.setConfig(io, path));
        try std.testing.expectEqual(.inotify, application.file_ctx.observer_kind);
    }
    // Valid spellings (case-insensitive) still apply.
    for ([_]struct { raw: []const u8, kind: @import("components/file_observer.zig").Kind }{
        .{ .raw = "inotify", .kind = .inotify },
        .{ .raw = "INOTIFY", .kind = .inotify },
        .{ .raw = "none", .kind = .none },
        .{ .raw = "None", .kind = .none },
    }) |case| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const data = try std.fmt.allocPrint(alloc, "[file_manager]\nfile_system_observer: {s}\n", .{case.raw});
        defer alloc.free(data);
        try tmp.dir.writeFile(io, .{ .sub_path = "moonraker.conf", .data = data });
        const path = try tmp.dir.realPathFileAlloc(io, "moonraker.conf", alloc);
        defer alloc.free(path);
        var application = try testApp(alloc, io, &tmp);
        defer application.deinit(io);
        try application.setConfig(io, path);
        try std.testing.expectEqual(case.kind, application.file_ctx.observer_kind);
    }
}

test "setConfig refuses an invalid upload queue boolean" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "moonraker.conf", .data = "[file_manager]\nqueue_gcode_uploads: invalid\n" });
    const path = try tmp.dir.realPathFileAlloc(io, "moonraker.conf", alloc);
    defer alloc.free(path);
    var application = try testApp(alloc, io, &tmp);
    defer application.deinit(io);
    try std.testing.expect(!application.file_ctx.queue_gcode_uploads);
    try std.testing.expectError(error.InvalidValue, application.setConfig(io, path));
    try std.testing.expect(!application.file_ctx.queue_gcode_uploads);
    try std.testing.expect(application.cfg == null);
    try std.testing.expect(application.info.cfg == null);
}

test "setConfig refuses invalid file_system_observer and all-invalid trusted_clients" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "moonraker.conf", .data = "[file_manager]\nfile_system_observer: inotfy\n" });
    const path = try tmp.dir.realPathFileAlloc(io, "moonraker.conf", alloc);
    defer alloc.free(path);
    var application = try testApp(alloc, io, &tmp);
    defer application.deinit(io);
    try std.testing.expectError(error.InvalidValue, application.setConfig(io, path));
    // A published-but-invalid config retains cfg for teardown (see
    // setParsedConfig contract); the observer kind must stay at its default.
    try std.testing.expectEqual(.inotify, application.file_ctx.observer_kind);
}

test "the instance uuid is created once and an invalid one is replaced" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var app = try testApp(alloc, io, &tmp);
    defer app.deinit(io);
    var dir = try std.Io.Dir.cwd().openDir(io, app.datadir, .{});
    defer dir.close(io);
    app.ensureInstanceUuid(io);
    const created = app.instance_uuid;
    defer alloc.free(created);
    try std.testing.expectEqual(created.ptr, app.webcam_ctx.instance_uuid.ptr);
    var buf: [80]u8 = undefined;
    try std.testing.expectEqualStrings(created, try dir.readFile(io, ".moonraker.uuid", &buf));
    // The next start reads the file back.
    app.instance_uuid = &.{};
    app.ensureInstanceUuid(io);
    const reread = app.instance_uuid;
    defer alloc.free(reread);
    try std.testing.expectEqualStrings(created, reread);
    app.instance_uuid = &.{};
    try dir.writeFile(io, .{ .sub_path = ".moonraker.uuid", .data = "not a uuid" });
    app.ensureInstanceUuid(io);
    try std.testing.expect(!std.mem.eql(u8, created, app.instance_uuid));
    try std.testing.expectEqualStrings(app.instance_uuid, try dir.readFile(io, ".moonraker.uuid", &buf));
}

test "fuzz loadInstanceUuid: any file content yields a uuid" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var app = try testApp(std.testing.allocator, io, &tmp);
            defer app.deinit(io);
            var dir = try std.Io.Dir.cwd().openDir(io, app.datadir, .{});
            defer dir.close(io);
            var content: [96]u8 = undefined;
            smith.bytesWithHash(&content, 0);
            const len = smith.valueRangeAtMostWithHash(u8, 0, content.len, 1);
            try dir.writeFile(io, .{ .sub_path = ".moonraker.uuid", .data = content[0..len] });
            try app.loadInstanceUuid(io);
            for (app.instance_uuid) |c| try std.testing.expect(std.ascii.isHex(c));
            try std.testing.expectEqual(@as(usize, 32), app.instance_uuid.len);
        }
    }.run, .{});
}

test "setConfig [power] reads pin and protocol URLs without leaking" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cfg_buf: [64]u8 = undefined;
    const cfg_path = try tmp_path.path(&cfg_buf, &tmp, "moonraker.conf");
    const body =
        \\[power psu]
        \\type: gpio
        \\pin: !gpiochip0/gpio23
        \\locked_while_printing: True
        \\initial_state: on
        \\
        \\[power plug]
        \\type: shelly
        \\address: 10.0.0.9
        \\output_id: 2
        \\
        \\[power bad]
        \\type: gpio
        \\pin: nope
        \\
    ;
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = cfg_path, .data = body });

    var app = try testApp(alloc, io, &tmp);
    defer app.deinit(io);
    try app.setConfig(io, cfg_path);
    const psu = app.power_ctx.findDevice("psu").?;
    try std.testing.expectEqual(@as(?u32, 23), psu.gpio_pin);
    try std.testing.expect(psu.gpio_active_low);
    try std.testing.expect(psu.locked_while_printing);
    try std.testing.expectEqualStrings("on", psu.initial_state.?);
    try std.testing.expectEqualStrings("off", psu.state);
    const plug = app.power_ctx.findDevice("plug").?;
    try std.testing.expectEqualStrings("10.0.0.9", plug.driver.?.opt("address").?);
    try std.testing.expectEqual(@as(?u16, 2), plug.driver.?.output);
    try std.testing.expect(app.power_ctx.findDevice("bad") == null);
}

test "setConfig keeps serving with an unsupported power type or an invalid button" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cfg_buf: [64]u8 = undefined;
    const cfg_path = try tmp_path.path(&cfg_buf, &tmp, "moonraker.conf");
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = cfg_path, .data =
        \\[power psu]
        \\type: gpio
        \\pin: gpiochip0/gpio23
        \\
        \\[power odd]
        \\type: toaster
        \\
        \\[button silent]
        \\pin: gpiochip0/gpio24
        \\
        \\[notifier later]
        \\url: json://127.0.0.1
        \\events: started
        \\
    });
    var app = try testApp(alloc, io, &tmp);
    defer app.deinit(io);
    try app.setConfig(io, cfg_path);
    // One unknown type fails the whole power component.
    try std.testing.expectEqual(@as(usize, 0), app.power_ctx.devices.count());
    try std.testing.expect(app.info.failed.contains(.power) and !app.info.loaded.contains(.power));
    try std.testing.expectEqual(@as(usize, 0), app.button_ctx.buttons.count());
    // Sections read after the rejected ones still load.
    try std.testing.expectEqual(@as(usize, 1), app.notifier_ctx.notifiers.len);
}

test "setConfig reads GPIO button sections without starting device readers" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "moonraker.conf", .data = "[button estop]\npin: !gpiochip1/gpio3\non_press: {% do call_method('printer.emergency_stop') %}\n" });
    var path: [128]u8 = undefined;
    const config_path = try tmp_path.path(&path, &tmp, "moonraker.conf");
    var application = try testApp(alloc, io, &tmp);
    defer application.deinit(io);
    try application.setConfig(io, config_path);
    const button = application.button_ctx.buttons.get("estop").?;
    try std.testing.expectEqual(@as(u32, 1), button.pin.chip);
    try std.testing.expect(button.pin.inverted);
    try std.testing.expect(button.input == null and button.reader == null and button.worker == null);
}

test "setConfig [wled] builds http and serial transports and rejects bad strips" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cfg_buf: [64]u8 = undefined;
    const cfg_path = try tmp_path.path(&cfg_buf, &tmp, "moonraker.conf");
    const body =
        \\[wled desk]
        \\address: 10.0.0.5
        \\chain_count: 3
        \\timeout: 0.5
        \\
        \\[wled shelf]
        \\type: serial
        \\serial: /dev/ttyWLED
        \\timeout: 1e300
        \\
        \\[wled nowhere]
        \\type: serial
        \\
        \\[wled odd]
        \\type: dmx
        \\
        \\[wled broken]
        \\address: 10.0.0.6
        \\chain_count: many
        \\
        \\[wled badport]
        \\address: 10.0.0.7
        \\port: 70000
        \\
    ;
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = cfg_path, .data = body });

    var app = try testApp(alloc, io, &tmp);
    defer app.deinit(io);
    try app.setConfig(io, cfg_path);
    const desk = app.wled_ctx.findStrip("desk").?;
    try std.testing.expectEqualStrings("http://10.0.0.5:80/json", desk.transport.http);
    try std.testing.expectEqual(@as(usize, 3), desk.chain_count);
    try std.testing.expectEqual(@as(i64, 500), desk.timeout.toMilliseconds());
    const shelf = app.wled_ctx.findStrip("shelf").?;
    try std.testing.expectEqualStrings("/dev/ttyWLED", shelf.transport.serial.path);
    try std.testing.expectEqual(wled_component.default_baud, shelf.transport.serial.baud);
    try std.testing.expectEqual(machine_component.max_timeout_s, shelf.timeout.toSeconds());
    try std.testing.expect(app.wled_ctx.findStrip("nowhere") == null);
    try std.testing.expect(app.wled_ctx.findStrip("odd") == null);
    try std.testing.expect(app.wled_ctx.findStrip("broken") == null);
    // Out-of-range port must reject the strip, not silently fall back to :80.
    try std.testing.expect(app.wled_ctx.findStrip("badport") == null);
}

test "httpServer does not start TD1 discovery without its configuration section" {
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const aio = threaded.io();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(aio, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);
    var app = try testApp(std.heap.smp_allocator, aio, &tmp);
    defer app.deinit(aio);
    app.td1_ctx.tty_root = root;
    _ = app.httpServer(aio);
    try std.testing.expect(app.td1_ctx.poll_thread == null);
}

test "setConfig validates TD1 baudrate" {
    const alloc = std.testing.allocator;
    const aio = std.testing.io;
    for ([_][]const u8{ "9600", "-1", "123456", "4294967296", "bad" }) |baud| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var cfg_buf: [96]u8 = undefined;
        const cfg_path = try tmp_path.path(&cfg_buf, &tmp, "moonraker.conf");
        var body: [64]u8 = undefined;
        try std.Io.Dir.cwd().writeFile(aio, .{ .sub_path = cfg_path, .data = try std.mem.print(&body, "[td1]\nbaudrate: {s}\n", .{baud}) });
        var app = try testApp(alloc, aio, &tmp);
        defer app.deinit(aio);
        try app.setConfig(aio, cfg_path);
        const valid = std.mem.eql(u8, baud, "9600");
        if (valid) try std.testing.expectEqual(@as(u32, 9600), app.td1_ctx.baud);
        try std.testing.expectEqual(!valid, app.info.failed.contains(.td1));
    }
}

test "setConfig [paneldue] processPanelDueLine strips checksummed file commands" {
    const alloc = std.testing.allocator;
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cfg_buf: [64]u8 = undefined;
    const cfg_path = try tmp_path.path(&cfg_buf, &tmp, "moonraker.conf");
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = cfg_path, .data = "[paneldue]\nserial: paneldue-fixture\nenable_checksum: true\n" });

    var app = try testApp(alloc, io, &tmp);
    defer app.deinit(io);
    try app.setConfig(io, cfg_path);

    const body = "N10 M32  plate.gco  ";
    var sum: u8 = 0;
    for (body) |c| sum ^= c;
    var core: [64]u8 = undefined;
    const checksummed = std.mem.print(&core, "{s}*{d}", .{ body, sum }) catch unreachable;
    var wrapped: [80]u8 = undefined;
    const line = std.mem.print(&wrapped, "  {s}\r\n", .{checksummed}) catch unreachable;

    try app.paneldue.processLine(line);
    try std.testing.expectEqual(@as(usize, 2), app.paneldue.part_count);
    try std.testing.expectEqualStrings("M32", app.paneldue.parts[0]);
    try std.testing.expectEqualStrings("plate.gco", app.paneldue.parts[1]);

    const bare = "M98";
    sum = 0;
    for (bare) |c| sum ^= c;
    const m98 = std.mem.print(&core, "{s}*{d}", .{ bare, sum }) catch unreachable;
    try app.paneldue.processLine(m98);
    try std.testing.expectEqual(@as(usize, 2), app.paneldue.part_count);
    try std.testing.expectEqualStrings("M98", app.paneldue.parts[0]);
    try std.testing.expectEqualStrings("", app.paneldue.parts[1]);

    try std.testing.expectError(error.InvalidChecksum, app.paneldue.processLine("N1 M30 my file.gco*0"));
}

test "setConfig loads an analysis platform and a notifier record" {
    const alloc = std.testing.allocator;
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cfg_buf: [64]u8 = undefined;
    const cfg_path = try tmp_path.path(&cfg_buf, &tmp, "moonraker.conf");
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = cfg_path, .data =
        \\[analysis]
        \\platform: linux
        \\
        \\[notifier desk]
        \\url: tgram://token/chat
        \\title: hi
        \\body: there
        \\body_format: text
        \\events: complete, error
        \\
        \\[notifier bad-url]
        \\url: relative/path
        \\events: *
        \\
        \\[notifier bad-format]
        \\url: json://host
        \\body_format: xml
        \\events: *
        \\
    });

    var app = try testApp(alloc, io, &tmp);
    defer app.deinit(io);
    try app.setConfig(io, cfg_path);
    try std.testing.expect(std.mem.endsWith(u8, app.analysis_ctx.estimator_path, "klipper_estimator_linux"));
    try std.testing.expect(std.mem.endsWith(u8, app.analysis_ctx.estimator_config, "default_estimator_cfg.json"));

    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    const status = try analysis_component.handleStatus(@ptrCast(app.analysis_ctx), .null, a);
    try std.testing.expectEqualStrings("klipper_estimator_linux", status.object.get("estimator_executable").?.string);
    try std.testing.expectEqual(false, status.object.get("estimator_ready").?.bool);
    try std.testing.expectEqual(true, status.object.get("using_default_config").?.bool);

    const listed = try notifier_component.handleNotifierList(@ptrCast(app.notifier_ctx), .null, a);
    const items = listed.object.get("notifiers").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), items.len);
    try std.testing.expectEqualStrings("desk", items[0].object.get("name").?.string);
    try std.testing.expectEqualStrings("tgram://token/chat", items[0].object.get("url").?.string);
    try std.testing.expectEqual(@as(usize, 2), items[0].object.get("events").?.array.items.len);
    var params: std.json.ObjectMap = .empty;
    try params.put(a, "name", .{ .string = "desk" });
    try std.testing.expectError(error.AppriseNotAvailable, notifier_component.handleNotifierTest(@ptrCast(app.notifier_ctx), .{ .object = params }, a));
}

test "analysis config validates timeout platform and checked custom paths" {
    const alloc = std.testing.allocator;
    const aio = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var app = try testApp(alloc, aio, &tmp);
    defer app.deinit(aio);
    try tmp.dir.writeFile(aio, .{ .sub_path = "config/my..settings.json", .data = "{}" });
    for ([_][]const u8{
        "[analysis]\nplatform: unsupported\n",
        "[analysis]\nestimator_timeout: 0\n",
        "[analysis]\nestimator_timeout: -1\n",
        "[analysis]\nestimator_timeout: invalid\n",
        "[analysis]\nestimator_config: ../outside.json\n",
    }) |text| {
        var cfg = config_helper.ConfigParser.init(alloc);
        defer cfg.deinit();
        try cfg.parseString(text);
        try std.testing.expectError(error.InvalidValue, app.loadAnalysis(aio, &cfg));
    }
    var cfg = config_helper.ConfigParser.init(alloc);
    defer cfg.deinit();
    try cfg.parseString("[analysis]\nestimator_timeout: 7\nestimator_config: my..settings.json\n");
    try app.loadAnalysis(aio, &cfg);
    try std.testing.expectEqual(@as(i64, 7), app.analysis_ctx.timeout.toSeconds());
    try std.testing.expect(std.mem.endsWith(u8, app.analysis_ctx.estimator_config, "/config/my..settings.json"));
    try std.testing.expect(app.analysis_ctx.core == null);
    try std.testing.expect(app.analysis_ctx.runner == null);

    var longest = config_helper.ConfigParser.init(alloc);
    defer longest.deinit();
    try longest.parseString("[analysis]\nestimator_timeout: 9223372036854775807\n");
    try app.loadAnalysis(aio, &longest);
    try std.testing.expectEqual(machine_component.max_timeout_s, app.analysis_ctx.timeout.toSeconds());
}

test "fuzz analysis config accepts positive estimator timeouts without changing runner ownership" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var app = try testApp(std.testing.allocator, std.testing.io, &tmp);
            defer app.deinit(std.testing.io);
            const seconds = smith.valueRangeAtMostWithHash(i64, -2, 30, 0);
            var body: [128]u8 = undefined;
            var cfg = config_helper.ConfigParser.init(std.testing.allocator);
            defer cfg.deinit();
            try cfg.parseString(try std.mem.print(&body, "[analysis]\nestimator_timeout: {d}\nplatform: rpi\n", .{seconds}));
            if (seconds <= 0) {
                try std.testing.expectError(error.InvalidValue, app.loadAnalysis(std.testing.io, &cfg));
            } else {
                try app.loadAnalysis(std.testing.io, &cfg);
                try std.testing.expectEqual(seconds, app.analysis_ctx.timeout.toSeconds());
                try std.testing.expect(std.mem.endsWith(u8, app.analysis_ctx.estimator_path, "klipper_estimator_rpi"));
            }
            try std.testing.expect(app.analysis_ctx.runner == null);
            try std.testing.expect(app.analysis_ctx.core == null);
        }
    }.run, .{});
}

test "setConfig reads Moonraker's [mqtt] address and defaults" {
    const alloc = std.testing.allocator;
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cfg_buf: [64]u8 = undefined;
    const cfg_path = try tmp_path.path(&cfg_buf, &tmp, "moonraker.conf");
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = cfg_path, .data =
        \\[mqtt]
        \\address: broker.lan
        \\default_qos: 1
        \\enable_tls: true
        \\
    });
    var app = try testApp(alloc, io, &tmp);
    defer app.deinit(io);
    try app.setConfig(io, cfg_path);
    const mqtt = app.mqtt_ctx.config.?;
    try std.testing.expectEqualStrings("broker.lan", mqtt.address);
    try std.testing.expectEqual(@as(u16, 1883), mqtt.port);
    try std.testing.expectEqual(@as(u2, 1), mqtt.api_qos);
    try std.testing.expect(mqtt.enable_tls and mqtt.enable_moonraker_api);
    try std.testing.expect(mqtt.instance_name.len > 0);
    try std.testing.expect(std.mem.endsWith(u8, mqtt.status_topic, "/moonraker/status"));

    // Without `address` MQTT stays unconfigured.
    var app2 = try testApp(alloc, io, &tmp);
    defer app2.deinit(io);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = cfg_path, .data = "[mqtt]\nhost: broker.lan\n" });
    try app2.setConfig(io, cfg_path);
    try std.testing.expect(app2.mqtt_ctx.config == null);
}

test "a bad option fails its optional component and nothing else" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    const Case = struct { component: methods.OptionalComponent, options: []const u8, warning: []const u8 };
    const cases = [_]Case{
        .{ .component = .analysis, .options = "platform: secret", .warning = "option 'platform': InvalidValue" },
        .{ .component = .analysis, .options = "estimator_timeout: 0", .warning = "option 'estimator_timeout': InvalidValue" },
        .{ .component = .analysis, .options = "estimator_config: ../secret.json", .warning = "option 'estimator_config': InvalidValue" },
        .{ .component = .analysis, .options = "enable_auto_analysis: secret", .warning = "option 'enable_auto_analysis': InvalidValue" },
        .{ .component = .feather_updates, .options = "update_key:", .warning = "option 'update_key': InvalidValue" },
        .{ .component = .mqtt, .options = "address: 127.0.0.1\nport: 65536", .warning = "option 'port': InvalidPort" },
        .{ .component = .mqtt, .options = "address: 127.0.0.1\napi_qos: 3", .warning = "option 'api_qos': InvalidQos" },
        .{ .component = .mqtt, .options = "address: 127.0.0.1\nenable_moonraker_api: secret", .warning = "option 'enable_moonraker_api': InvalidValue" },
        .{ .component = .mqtt, .options = "address: 127.0.0.1\nenable_tls: secret", .warning = "option 'enable_tls': InvalidValue" },
        .{ .component = .mqtt, .options = "address: 127.0.0.1\nusername: u\npassword_file: /secret/none", .warning = "option 'password_file': FileNotFound" },
        .{ .component = .mqtt, .options = "address: 127.0.0.1\ninstance_name: secret/#", .warning = "option 'instance_name': InvalidInstanceName" },
        .{ .component = .octoprint_compat, .options = "enable_ufp: false\nflip_h: secret", .warning = "option 'flip_h': InvalidValue" },
        .{ .component = .paneldue, .options = "baud: 57600", .warning = "option 'serial': NoOption" },
        .{ .component = .paneldue, .options = "serial: fixture\nbaud: 123456", .warning = "option 'baud': UnsupportedBaud" },
        .{ .component = .paneldue, .options = "serial: fixture\nenable_checksum: secret", .warning = "option 'enable_checksum': InvalidValue" },
        .{ .component = .spoolman, .options = "sync_rate: 1", .warning = "option 'server': NoOption" },
        .{ .component = .spoolman, .options = "server: http://", .warning = "option 'server': InvalidUrl" },
        .{ .component = .spoolman, .options = "server: 127.0.0.1:1\nsync_rate: 0", .warning = "option 'sync_rate': InvalidSyncRate" },
        .{ .component = .spoolman, .options = "server: 127.0.0.1:1\nsync_rate: secret", .warning = "option 'sync_rate': InvalidValue" },
        .{ .component = .td1, .options = "baudrate: 123456", .warning = "option 'baudrate': UnsupportedBaud" },
        .{ .component = .timelapse, .options = "enabled: secret", .warning = "option 'enabled': InvalidValue" },
        .{ .component = .timelapse, .options = "output_framerate: 0", .warning = "option 'output_framerate': InvalidParams" },
        .{ .component = .timelapse, .options = "frame_path: frames\noutput_path: video\nrender_timeout: 0", .warning = "option 'render_timeout': InvalidConfig" },
        .{ .component = .timelapse, .options = "frame_path: same\noutput_path: same", .warning = "option 'frame_path': InvalidConfig" },
        .{ .component = .update_manager, .options = "enable_system_updates: secret", .warning = "option 'enable_system_updates': InvalidValue" },
        .{ .component = .update_manager, .options = "enable_auto_refresh: secret", .warning = "option 'enable_auto_refresh': InvalidValue" },
        .{ .component = .update_manager, .options = "enable_auto_refresh: true\nrefresh_interval: 0", .warning = "option 'refresh_interval': InvalidValue" },
        .{ .component = .update_manager, .options = "enable_auto_refresh: true\nrefresh_window: 0-24", .warning = "option 'refresh_window': InvalidValue" },
    };
    for (cases) |case| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var cfg_buf: [64]u8 = undefined;
        const cfg_path = try tmp_path.path(&cfg_buf, &tmp, "moonraker.conf");
        var arena = std.heap.ArenaAllocator.init(alloc);
        defer arena.deinit();
        const a = arena.allocator();
        const name = @tagName(case.component);
        try tmp.dir.writeFile(io, .{ .sub_path = "moonraker.conf", .data = try a.print("[{s}]\n{s}\n[notifier next]\nurl: json://127.0.0.1\nevents: started\n[power psu]\ntype: gpio\npin: gpio4\n", .{ name, case.options }) });
        var app = try testApp(alloc, io, &tmp);
        defer app.deinit(io);
        const roots = app.file_roots.len;
        try app.setConfig(io, cfg_path);

        errdefer std.debug.print("[{s}] {s}\n", .{ name, case.options });
        const info = (try methods.serverInfoHandler(app.info, .null, a)).object;
        const failed = info.get("failed_components").?.array.items;
        try std.testing.expectEqual(@as(usize, 1), failed.len);
        try std.testing.expectEqualStrings(name, failed[0].string);
        for (info.get("components").?.array.items) |loaded| try std.testing.expect(!std.mem.eql(u8, name, loaded.string));
        const warnings = info.get("warnings").?.array.items;
        try std.testing.expectEqual(@as(usize, 1), warnings.len);
        try std.testing.expectEqualStrings(try a.print("[{s}] not loaded: {s}", .{ name, case.warning }), warnings[0].string);
        // The sections after it work.
        try std.testing.expectEqual(@as(usize, 1), app.notifier_ctx.notifiers.len);
        try std.testing.expect(app.power_ctx.findDevice("psu") != null);

        // The component keeps nothing that a worker or a client could use.
        const srv = app.httpServer(io);
        try app.analysis_ctx.start(io, "127.0.0.1", 0);
        try app.update_ctx.startWorkers();
        try std.testing.expect(app.spoolman_ctx.ws_thread == null and app.spoolman_ctx.report_thread == null and app.spoolman_ctx.api_url == null);
        try std.testing.expect(app.mqtt_ctx.connect_thread == null and app.mqtt_ctx.config == null);
        try std.testing.expect(app.td1_ctx.poll_thread == null);
        try std.testing.expect(app.paneldue.serial_worker == null and app.paneldue.gcode_worker == null);
        try std.testing.expect(app.update_ctx.refresh_thread == null);
        try std.testing.expect(!app.timelapse_ctx.enabled and app.timelapse_ctx.frame_path.len == 0 and !app.feather.enabled);
        try std.testing.expect(app.octoprint_ctx.enable_ufp);
        try std.testing.expectEqual(roots, app.file_roots.len);
        try std.testing.expectEqual(case.component != .octoprint_compat, srv.octoprint_upload);
        if (case.component == .update_manager) try std.testing.expectEqual(@as(usize, 0), app.update_ctx.sources.len);
    }
}

test "endpoints of a failed component answer Not Found and keep their authentication" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cfg_buf: [64]u8 = undefined;
    const cfg_path = try tmp_path.path(&cfg_buf, &tmp, "moonraker.conf");
    try tmp.dir.writeFile(io, .{ .sub_path = "moonraker.conf", .data = "[analysis]\nplatform: x\n[mqtt]\n[octoprint_compat]\nflip_h: x\n[power p]\n[spoolman]\n[td1]\nbaudrate: x\n[timelapse]\nenabled: x\n[update_manager]\nrefresh_interval: x\n[paneldue]\n" });
    var app = try testApp(alloc, io, &tmp);
    defer app.deinit(io);
    var reference_tmp = std.testing.tmpDir(.{});
    defer reference_tmp.cleanup();
    var reference = try testApp(alloc, io, &reference_tmp);
    defer reference.deinit(io);
    try app.setConfig(io, cfg_path);
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();

    const prefixes = [_][]const u8{ "/server/analysis/", "/server/mqtt/", "/api/", "/machine/device_power/", "/server/spoolman/", "/machine/td1/", "/machine/timelapse/", "/machine/update/" };
    var seen: [prefixes.len]usize = @splat(0);
    for (app.reg.routes.items, reference.reg.routes.items) |route, before| {
        const index = for (prefixes, 0..) |prefix, i| {
            if (std.mem.startsWith(u8, route.path, prefix)) break i;
        } else null;
        // An optimized build may give functions with the same body one address, so
        // the other routes are compared with the handler they had before.
        const expected: registry.HandlerFn = if (index != null) &componentNotLoaded else before.handler;
        try std.testing.expectEqual(expected, route.handler);
        if (index) |i| seen[i] += 1;
        try std.testing.expectEqual(before.auth_required, route.auth_required);
        try std.testing.expectEqualSlices(registry.TransportType, before.transports, route.transports);
        try std.testing.expectEqual(before.wrap_result, route.wrap_result);
        try std.testing.expectEqual(before.off_core, route.off_core);
    }
    for (seen) |count| try std.testing.expect(count != 0);

    for ([_][]const u8{ "server.analysis.status", "server.mqtt.publish", "server.mqtt.publish_mqtt_topic", "machine.device_power.on", "server.spoolman.status", "machine.td1.data", "machine.timelapse.render", "machine.update.status", "machine.update.full", "paneldue_beep" }) |method| {
        const request = try std.json.parseFromSliceLeaky(std.json.Value, a, try a.print("{{\"jsonrpc\":\"2.0\",\"method\":\"{s}\",\"params\":{{\"topic\":\"t\",\"frequency\":1,\"duration\":1}},\"id\":1}}", .{method}), .{});
        const reply = try std.json.parseFromSliceLeaky(std.json.Value, a, try app.dispatcher.handleParsedRoot(.{}, request, a), .{});
        errdefer std.debug.print("{s}\n", .{method});
        try std.testing.expectEqual(@as(i64, -32601), reply.object.get("error").?.object.get("code").?.integer);
        if (std.mem.eql(u8, method, "paneldue_beep")) continue; // Internal only.
        const refused = try std.json.parseFromSliceLeaky(std.json.Value, a, try app.dispatcher.handleParsedRoot(.{ .transport = .WEBSOCKET, .need_auth = true }, request, a), .{});
        try std.testing.expectEqualStrings("Unauthorized", refused.object.get("error").?.object.get("message").?.string);
    }
}

test "HTTP answers 404 for a failed octoprint_compat, uploads included, after authentication" {
    const alloc = std.testing.allocator;
    const TestServer = @import("testutil/server.zig").TestServer;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cfg_buf: [64]u8 = undefined;
    const cfg_path = try tmp_path.path(&cfg_buf, &tmp, "moonraker.conf");
    for ([_]struct { []const u8, []const u8 }{ .{ "127.0.0.1", "404" }, .{ "10.0.0.1", "401" } }) |case| {
        var text: [128]u8 = undefined;
        try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "moonraker.conf", .data = try std.mem.print(&text, "[authorization]\ntrusted_clients: {s}\n[octoprint_compat]\nflip_h: x\n", .{case[0]}) });
        const ts = try TestServer.initWithConfig(alloc, cfg_path);
        defer ts.stop();
        for ([_][]u8{
            try ts.get(alloc, "/api/version"),
            try ts.postJson(alloc, "/api/files/local", "------phobostestboundary--\r\n"),
        }) |reply| {
            defer alloc.free(reply);
            errdefer std.debug.print("{s}\n", .{reply});
            try std.testing.expect(std.mem.find(u8, reply, case[1]) != null);
        }
    }
}

test "a bad option skips its section, and the warning names it without its value" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cfg_buf: [64]u8 = undefined;
    const cfg_path = try tmp_path.path(&cfg_buf, &tmp, "moonraker.conf");
    try tmp.dir.writeFile(io, .{ .sub_path = "moonraker.conf", .data =
        \\[mqtt]
        \\address: 127.0.0.1
        \\[sensor type]
        \\type: secret
        \\[sensor size]
        \\type: mqtt
        \\sensor_store_size: 0
        \\[sensor qos]
        \\type: mqtt
        \\qos: 3
        \\[sensor template]
        \\type: mqtt
        \\state_response_template: {% if secret %}
        \\[sensor field]
        \\type: mqtt
        \\history_field_x: secret
        \\[sensor good]
        \\type: mqtt
        \\state_topic: t
        \\[wled preset]
        \\address: 127.0.0.1
        \\initial_preset: -7
        \\[wled good]
        \\address: 127.0.0.1
        \\[notifier format]
        \\url: json://secret
        \\events: started
        \\body_format: secret
        \\[notifier good]
        \\url: json://127.0.0.1
        \\events: started
        \\[button estop]
        \\pin: secret
        \\on_press: G28
        \\[button good]
        \\pin: gpiochip0/gpio3
        \\on_press: G28
        \\[power token]
        \\type: homeassistant
        \\address: 127.0.0.1
        \\device: switch.a
        \\enable_native_driver: true
        \\[power locked]
        \\type: gpio
        \\pin: gpio4
        \\locked_while_printing: secret
        \\[power restrict]
        \\type: gpio
        \\pin: gpio4
        \\restrict_action_processing: secret
        \\[power good]
        \\type: gpio
        \\pin: gpio4
        \\[update_manager klipper]
        \\pinned_commit: secret
        \\
    });
    var app = try testApp(alloc, io, &tmp);
    defer app.deinit(io);
    try app.setConfig(io, cfg_path);
    try std.testing.expect(app.info.failed.eql(.empty));
    const all = try std.mem.join(alloc, "\n", app.info.warnings);
    defer alloc.free(all);
    try std.testing.expectEqualStrings(
        \\[update_manager klipper] not loaded: option 'pinned_commit': InvalidPinnedCommit
        \\[power token] not loaded: option 'token': InvalidValue
        \\[power locked] not loaded: option 'locked_while_printing': InvalidValue
        \\[power restrict] not loaded: option 'restrict_action_processing': InvalidValue
        \\[button estop] not loaded: option 'pin': InvalidPin
        \\[sensor type] not loaded: option 'type': UnsupportedType
        \\[sensor size] not loaded: option 'sensor_store_size': InvalidStoreSize
        \\[sensor qos] not loaded: option 'qos': InvalidQos
        \\[sensor template] not loaded: option 'state_response_template': ParseError
        \\[sensor field] not loaded: option 'history_field_x': InvalidConfig
        \\[wled preset] not loaded: option 'initial_preset': InvalidPreset
        \\[notifier format] not loaded: option 'body_format': InvalidBodyFormat
    , all);
    try std.testing.expectEqual(@as(usize, 1), app.sensor_ctx.sensors.count());
    try std.testing.expect(app.wled_ctx.findStrip("good") != null and app.wled_ctx.findStrip("preset") == null);
    try std.testing.expectEqual(@as(usize, 1), app.notifier_ctx.notifiers.len);
    try std.testing.expectEqual(@as(usize, 1), app.button_ctx.buttons.count());
    try std.testing.expectEqual(@as(usize, 1), app.power_ctx.devices.count());
}

test "a source with a refused pin cannot be updated, recovered or rolled back" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cfg_buf: [64]u8 = undefined;
    const cfg_path = try tmp_path.path(&cfg_buf, &tmp, "moonraker.conf");
    try tmp.dir.writeFile(io, .{ .sub_path = "moonraker.conf", .data = "[update_manager]\nenable_system_updates: false\n[update_manager klipper]\npinned_commit: main\n[update_manager moonraker]\ntype: bogus\n[update_manager plugin]\ntype: git_repo\npath: /no/such/plugin\npinned_commit: v1\n[update_manager ui]\ntype: bogus\npath: /no/such/ui\n" });
    var app = try testApp(alloc, io, &tmp);
    defer app.deinit(io);
    try app.setConfig(io, cfg_path);
    try std.testing.expect(app.info.loaded.contains(.update_manager));
    try std.testing.expectEqual(@as(usize, 4), app.info.warnings.len);
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{ "klipper", "moonraker", "plugin", "ui" }) |name| {
        for ([_][]const u8{ "machine.update.client", "machine.update.upgrade", "machine.update.recover", "machine.update.rollback" }) |method| {
            try std.testing.expect(app.dispatcher.methods.contains(method));
            const request = try std.json.parseFromSliceLeaky(std.json.Value, a, try a.print("{{\"jsonrpc\":\"2.0\",\"method\":\"{s}\",\"params\":{{\"name\":\"{s}\"}},\"id\":1}}", .{ method, name }), .{});
            const reply = try std.json.parseFromSliceLeaky(std.json.Value, a, try app.dispatcher.handleParsedRoot(.{}, request, a), .{});
            errdefer std.debug.print("{s} {s}\n", .{ method, name });
            try std.testing.expectEqual(@as(i64, -32601), reply.object.get("error").?.object.get("code").?.integer);
        }
    }
    const status = try update_manager_component.handleStatus(app.update_ctx, .null, a);
    try std.testing.expectEqual(@as(usize, 0), status.object.get("version_info").?.object.count());
}

test "fuzz parseRefreshWindow: an accepted window has two distinct hours" {
    try std.testing.expectEqual([2]i64{ 22, 5 }, try parseRefreshWindow("22-5"));
    for ([_][]const u8{ "", "5", "soon", "0-0", "0-24", "1-2-3", "1__0-5", "0-5_" }) |text|
        try std.testing.expectError(error.InvalidValue, parseRefreshWindow(text));
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) !void {
            const alphabet = "0123456789-, x_";
            var text: [8]u8 = undefined;
            smith.bytesWithHash(&text, 0);
            for (&text) |*byte| byte.* = alphabet[byte.* % alphabet.len];
            const hours = parseRefreshWindow(&text) catch return;
            try std.testing.expect(hours[0] != hours[1]);
            for (hours) |hour| try std.testing.expect(hour >= 0 and hour <= 23);
        }
    }.run, .{});
}

test "setConfig reports the components of the configured sections" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cfg_buf: [64]u8 = undefined;
    const cfg_path = try tmp_path.path(&cfg_buf, &tmp, "moonraker.conf");
    try tmp.dir.writeFile(io, .{ .sub_path = "extra.conf", .data = "[td1]\n" });
    // [mqtt] lacks its address.
    try tmp.dir.writeFile(io, .{ .sub_path = "moonraker.conf", .data = "[mqtt]\n[power psu]\ntype: gpio\npin: gpiochip0/gpio1\n[power lamp]\ntype: gpio\npin: gpiochip0/gpio2\n[power old]\ntype: gpio\npin: hunter2\n[button]\n[button b]\npin: gpiochip0/gpio3\n[spoolman]\nserver: http://spool.lan:7912\n[simplyprint]\n[wled desk]\ntype: http\n[notifier n]\nurl: json://hunter2\n[sensor room]\nqos: 7\n[update_manager ui]\ntype: web\n[update_manager klipper]\n[pwer psu]\n[include extra.conf]\n" });
    var app = try testApp(alloc, io, &tmp);
    defer app.deinit(io);
    try app.setConfig(io, cfg_path);
    // One bad section leaves its component listed, as in Moonraker.
    try std.testing.expect(app.info.loaded.eql(.initMany(&.{ .button, .notifier, .power, .sensor, .spoolman, .td1, .update_manager, .wled })));
    try std.testing.expect(app.info.failed.eql(.initMany(&.{ .mqtt, .simplyprint })));
    try std.testing.expectEqual(@as(usize, 1), app.info.unknown.len);
    try std.testing.expectEqualStrings("pwer", app.info.unknown[0]);
    const all = try std.mem.join(alloc, "\n", app.info.warnings);
    defer alloc.free(all);
    // Neither configured value ("hunter2") appears.
    try std.testing.expectEqualStrings(
        \\[simplyprint] is not supported
        \\[pwer psu] is not supported
        \\[update_manager ui] not loaded: option 'path': NoOption
        \\[update_manager klipper] ignored: update source 'klipper' already added
        \\[mqtt] not loaded: option 'address': NoOption
        \\[power old] not loaded: option 'pin': InvalidPin
        \\[button b] not loaded: option 'on_press': MissingButtonTemplate
        \\[wled desk] not loaded: option 'address': NoOption
        \\[notifier n] not loaded: option 'events': NoOption
        \\[sensor room] not loaded: option 'type': MqttNotConfigured
    , all);
}

test "canonicalPath follows a directory symlink" {
    const alloc = std.testing.allocator;
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "real/config");
    const target = try tmp.dir.realPathFileAlloc(io, "real", alloc);
    defer alloc.free(target);
    try tmp.dir.symLink(io, target, "data", .{});
    var joined_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    // canonicalPath takes ownership of its argument.
    const joined = try alloc.dupe(u8, try tmp_path.path(&joined_buf, &tmp, "data/config"));
    const got = try canonicalPath(alloc, io, joined);
    defer alloc.free(got);
    try std.testing.expect(std.mem.endsWith(u8, got, "/real/config"));
}

test "registerKlipperRoots adds config_examples and docs when those directories exist" {
    const alloc = std.testing.allocator;
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var klipper = std.testing.tmpDir(.{});
    defer klipper.cleanup();
    try klipper.dir.createDirPath(io, "config");
    try klipper.dir.createDirPath(io, "docs");
    const base = try klipper.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(base);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var app = try testApp(alloc, io, &tmp);
    defer app.deinit(io);
    app.file_ctx.setIo(io);
    try std.testing.expectEqual(@as(usize, 3), app.file_roots.len);
    app.registerKlipperRoots(base);
    try std.testing.expectEqual(@as(usize, 5), app.file_roots.len);
    try std.testing.expectEqualStrings("config_examples", app.file_roots[3].name);
    try std.testing.expect(std.mem.endsWith(u8, app.file_roots[3].path, "/config"));
    try std.testing.expectEqualStrings("docs", app.file_roots[4].name);
    try std.testing.expect(!app.file_roots[3].full_access);
    App.onKlipperPaths(@ptrCast(&app), base, "/var/log/klippy.log");
    try std.testing.expectEqualStrings("/var/log/klippy.log", app.file_ctx.klippy_log.?);
    try std.testing.expectEqual(@as(usize, 5), app.file_roots.len);
    try std.testing.expectEqual(@as(u8, 5), app.info.directory_count);
    try std.testing.expectEqualStrings("config_examples", app.info.directory_names[3]);
    try std.testing.expectEqualStrings("docs", app.info.directory_names[4]);
    app.registerKlipperRoots("/no/such/klipper");
    app.registerKlipperRoots("/no/such/klipper/../etc");
    try std.testing.expectEqual(@as(usize, 5), app.file_roots.len);
}

test "MQTT subscriptions use the qos of their sensor and power sections" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cfg_buf: [64]u8 = undefined;
    const cfg_path = try tmp_path.path(&cfg_buf, &tmp, "moonraker.conf");
    try tmp.dir.writeFile(io, .{ .sub_path = "moonraker.conf", .data =
        \\[mqtt]
        \\address: 127.0.0.1
        \\[sensor two]
        \\type: mqtt
        \\state_topic: s/2
        \\qos: 2
        \\[sensor zero]
        \\type: mqtt
        \\state_topic: s/0
        \\qos: 0
        \\[sensor unset]
        \\type: mqtt
        \\state_topic: s/-
        \\[sensor bad]
        \\type: mqtt
        \\state_topic: s/3
        \\qos: 3
        \\[power plug]
        \\type: mqtt
        \\enable_native_driver: true
        \\command_topic: p/c
        \\command_payload: {command}
        \\state_topic: p/1
        \\qos: 1
        \\
    });
    var app = try testApp(alloc, io, &tmp);
    defer app.deinit(io);
    try app.setConfig(io, cfg_path);
    var bridge: SensorMqttBridge = .{ .app = &app };
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const topics = try bridge.copyTopics(arena.allocator());
    try std.testing.expectEqual(@as(usize, 3), topics.len);
    for (topics) |t| try std.testing.expectEqual(@as(u2, if (std.mem.eql(u8, t.topic, "s/2")) 2 else 0), t.qos);
    const power = try bridge.copyPowerTopics(arena.allocator());
    try std.testing.expectEqual(@as(usize, 1), power.len);
    try std.testing.expectEqual(1, power[0].qos);
}

test "file roots held by a request stay valid while Klippy adds and moves roots" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_][]const u8{ "one/config", "one/docs", "two/config", "two/docs" }) |dir| try tmp.dir.createDirPath(io, dir);
    const one = try tmp.dir.realPathFileAlloc(io, "one", alloc);
    defer alloc.free(one);
    const two = try tmp.dir.realPathFileAlloc(io, "two", alloc);
    defer alloc.free(two);
    var app = try testApp(alloc, io, &tmp);
    defer app.deinit(io);
    app.file_ctx.setIo(io);
    const initial = app.file_ctx.roots;
    app.registerKlipperRoots(one);
    const before = app.file_ctx.roots;
    const examples = app.file_ctx.findRoot("config_examples").?;
    app.registerKlipperRoots(two);
    try std.testing.expectEqualStrings("config", initial[0].name);
    try std.testing.expectEqual(@as(usize, 5), before.len);
    try std.testing.expect(std.mem.endsWith(u8, before[3].path, "one/config"));
    try std.testing.expect(std.mem.endsWith(u8, examples.path, "one/config"));
    try std.testing.expect(std.mem.endsWith(u8, app.file_ctx.findRoot("config_examples").?.path, "two/config"));
    try std.testing.expect(std.mem.endsWith(u8, app.file_ctx.findRoot("docs").?.path, "two/docs"));
    try app.addTimelapseRoots();
    try std.testing.expectEqual(@as(usize, max_file_roots), app.file_roots.len);
    try std.testing.expectError(error.TooManyFileRoots, app.appendRoot("extra", "/x", false));
}

test "setConfig parses [sensor <name>] and wires topic + state_response_template" {
    const alloc = std.testing.allocator;
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cfg_buf: [64]u8 = undefined;
    const cfg_path = try tmp_path.path(&cfg_buf, &tmp, "moonraker.conf");
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = cfg_path, .data = "[mqtt]\naddress: 127.0.0.1\n[sensor chamber]\n" ++
        "type: mqtt\n" ++
        "state_topic: test/chamber\n" ++
        "name: Chamber Air\n" ++
        "sensor_store_size: 5\n" ++
        "parameter_temp:\n  units = C\n  description = Chamber temperature\n" ++
        "history_field_peak:\n  parameter = temp\n  strategy = maximum\n  units = C\n  init_tracker = true\n  exclude_paused = true\n  report_total = true\n  report_maximum = true\n  precision = 2\n" ++
        "state_response_template: {% set d = payload|fromjson %}{ set_result(\"temp\", d.t|float) }\n" });

    var app = try testApp(alloc, io, &tmp);
    defer app.deinit(io);
    try app.setConfig(io, cfg_path);

    // Sensor registered with its topic + template.
    const s = app.sensor_ctx.findSensor("chamber") orelse return error.SensorNotRegistered;
    try std.testing.expectEqualStrings("test/chamber", s.state_topic.?);
    try std.testing.expect(s.state_response_template != null);
    try std.testing.expectEqualStrings("Chamber Air", s.name);
    try std.testing.expectEqual(@as(usize, 5), s.store_size);

    // A payload on its topic flows through the template into a measurement.
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    app.sensor_ctx.ingestMqttMessage("test/chamber", "{\"t\": 42.5}", arena.allocator());
    try std.testing.expectEqual(@as(f64, 42.5), s.last_measurements.get("temp").?);
    const a = arena.allocator();
    const params = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"sensor\":\"chamber\",\"extended\":true}", .{});
    const extended = try sensor_component.handleSensorInfo(app.sensor_ctx, params, a);
    const parameter = extended.object.get("parameter_info").?.array.items[0].object;
    try std.testing.expectEqualStrings("Chamber temperature", parameter.get("description").?.string);
    const field = extended.object.get("history_fields").?.array.items[0].object;
    try std.testing.expectEqualStrings("sensor chamber", field.get("provider").?.string);
    try std.testing.expectEqualStrings("temp", field.get("parameter").?.string);
    try std.testing.expect(field.get("init_tracker").?.bool);
    try std.testing.expect(!app.history_ctx.aux_fields.items[0].has_value);

    const Event = @import("components/job_state.zig").JobEvent;
    app.history_ctx.onJobStateChanged(Event.started, .empty, .empty);
    app.sensor_ctx.ingestMqttMessage("test/chamber", "{\"t\":40}", a);
    app.history_ctx.onJobStateChanged(Event.paused, .empty, .empty);
    app.sensor_ctx.ingestMqttMessage("test/chamber", "{\"t\":99}", a);
    app.history_ctx.onJobStateChanged(Event.resumed, .empty, .empty);
    app.sensor_ctx.ingestMqttMessage("test/chamber", "{\"t\":43.123}", a);
    app.history_ctx.onJobStateChanged(Event.complete, .empty, .empty);
    const totals = try history_component.handleTotals(app.history_ctx, .null, a);
    const aux = totals.object.get("auxiliary_totals").?.array.items[0].object;
    try std.testing.expectEqualStrings("peak", aux.get("field").?.string);
    try std.testing.expectEqual(@as(f64, 43.12), aux.get("total").?.float);
    try std.testing.expectEqual(@as(f64, 43.12), aux.get("maximum").?.float);
}

test "top-level [history_field] carries AuxOptions into the registry" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg_path = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(cfg_path);
    const path = try std.Io.Dir.path.join(alloc, &.{ cfg_path, "moonraker.conf" });
    defer alloc.free(path);
    try std.Io.Dir.writeFile(tmp.dir, io, .{ .sub_path = "moonraker.conf", .data = "[history_field peak]\n" ++
        "provider: sensor chamber\n" ++
        "parameter: temp\n" ++
        "strategy: maximum\n" ++
        "units: C\n" ++
        "init_tracker: true\n" ++
        "exclude_paused: true\n" ++
        "report_total: false\n" ++
        "report_maximum: true\n" ++
        "precision: 2\n" ++
        "description: Peak temp\n" });
    var app = try testApp(alloc, io, &tmp);
    defer app.deinit(io);
    try app.setConfig(io, path);
    try std.testing.expectEqual(@as(usize, 1), app.history_ctx.aux_fields.items.len);
    const f = app.history_ctx.aux_fields.items[0];
    try std.testing.expect(f.options.init_tracker);
    try std.testing.expect(f.options.exclude_paused);
    try std.testing.expect(!f.options.report_total);
    try std.testing.expect(f.options.report_maximum);
    try std.testing.expectEqual(@as(?i64, 2), f.options.precision);
    try std.testing.expectEqualStrings("Peak temp", f.options.description.?);
}

test "live MQTT sensor bridge replaces readings, samples history and reports broker disconnect" {
    const alloc = std.heap.smp_allocator;
    var threaded = std.Io.Threaded.init(alloc, .{ .stack_size = 1 << 20 });
    defer threaded.deinit();
    const io = threaded.io();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const Broker = @import("components/mqtt_client.zig").TestBroker;
    var broker = try Broker.bind(io);
    defer broker.deinit();
    const Fixture = struct {
        fn brokerRun(server: *Broker, done: *std.Io.Event) void {
            defer done.set(server.io);
            server.run(2); // Online status and the sensor's subscription.
        }
        fn received(instance: *App, expected: f64) bool {
            const sensor = instance.sensor_ctx.findSensor("env").?;
            return (sensor.last_measurements.get("temperature") orelse return false) == expected;
        }
        fn disconnected(instance: *App) bool {
            const sensor = instance.sensor_ctx.findSensor("env").?;
            return std.mem.eql(u8, sensor.error_state orelse return false, "MQTT Disconnected") and sensor.last_measurements.count() == 0;
        }
        fn sampled(instance: *App) bool {
            const sensor = instance.sensor_ctx.findSensor("env").?;
            return if (sensor.history.get("temperature")) |ring| ring.len > 0 else false;
        }
    };
    var broker_done: std.Io.Event = .unset;
    var task = try io.concurrent(Fixture.brokerRun, .{ &broker, &broker_done });
    defer task.cancel(io);
    var instance = try testApp(alloc, io, &tmp);
    defer instance.deinit(io);
    instance.td1_ctx.tty_root = instance.datadir;
    instance.td1_ctx.dev_prefix = instance.datadir;
    _ = try instance.sensor_ctx.addSensor("env", .{ .type = "mqtt", .state_topic = "test/environment", .store_size = 3 });
    try instance.mqtt_ctx.setConfig(.{ .address = "127.0.0.1", .port = broker.port(), .instance_name = "sensor-fixture", .enable_moonraker_api = false });
    _ = instance.httpServer(io);
    try std.testing.expect(@import("util/sleep.zig").untilStopped(io, .fromSeconds(2), &broker_done));
    task.await(io);
    try std.testing.expectEqualStrings("test/environment", broker.last_subscribe[0..broker.last_subscribe_len]);

    var request = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer request.deinit();
    const a = request.allocator();
    const params = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"sensor\":\"env\"}", .{});
    for ([_][]const u8{ "{\"temperature\":20,\"humidity\":40}", "{\"temperature\":21}" }, [_]f64{ 20, 21 }) |payload, expected| {
        try broker.injectPublish("test/environment", payload);
        var received = false;
        for (0..400) |_| {
            received = instance.core.run(io, Fixture.received, .{ &instance, expected });
            if (received) break;
            try io.sleep(.fromMilliseconds(5), .awake);
        }
        try std.testing.expect(received);
    }
    const info = try instance.core.run(io, sensor_component.handleSensorInfo, .{ @as(*anyopaque, instance.sensor_ctx), params, a });
    try std.testing.expectEqual(@as(f64, 21), info.object.get("values").?.object.get("temperature").?.float);
    try std.testing.expect(info.object.get("values").?.object.get("humidity") == null);
    const before = try instance.core.run(io, sensor_component.handleSensorMeasurements, .{ @as(*anyopaque, instance.sensor_ctx), params, a });
    try std.testing.expectEqual(@as(usize, 0), before.object.get("env").?.object.count());
    try instance.sensor_ctx.startSampler();
    var timer_sampled = false;
    for (0..600) |_| {
        timer_sampled = instance.core.run(io, Fixture.sampled, .{&instance});
        if (timer_sampled) break;
        try io.sleep(.fromMilliseconds(5), .awake);
    }
    instance.sensor_ctx.stopSampler();
    try std.testing.expect(timer_sampled);
    instance.core.run(io, SensorCtx.sampleSensors, .{ instance.sensor_ctx, a });
    instance.core.run(io, SensorCtx.sampleSensors, .{ instance.sensor_ctx, a });
    const sampled = try instance.core.run(io, sensor_component.handleSensorMeasurements, .{ @as(*anyopaque, instance.sensor_ctx), params, a });
    const readings = sampled.object.get("env").?.object.get("temperature").?.array.items;
    try std.testing.expectEqual(@as(usize, 3), readings.len);
    try std.testing.expectEqual(@as(f64, 21), readings[1].float);
    try broker.stream.?.shutdown(io, .both);
    var disconnected = false;
    for (0..400) |_| {
        disconnected = instance.core.run(io, Fixture.disconnected, .{&instance});
        if (disconnected) break;
        try io.sleep(.fromMilliseconds(5), .awake);
    }
    try std.testing.expect(disconnected);
    const after = try instance.core.run(io, sensor_component.handleSensorInfo, .{ @as(*anyopaque, instance.sensor_ctx), params, a });
    try std.testing.expectEqual(@as(usize, 0), after.object.get("values").?.object.count());
}

test "initWithStore: file backend builds + database round-trips" {
    const alloc = std.testing.allocator;
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dp = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(dp);

    var app = try App.initWithStore(alloc, .file, io, null, dp);
    defer app.deinit(io);
    try std.testing.expect(app.db_store == .file);
    // Without a db_path the store lives under <datadir>/database.
    try tmp.dir.access(io, "database", .{});

    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    try app.db_ctx.store.insertItem(a, "moonraker", "file_manager.version", .{ .integer = 7 });
    const got = (try app.db_ctx.store.getItem(a, "moonraker", "file_manager.version")).?;
    try std.testing.expectEqual(@as(i64, 7), got.integer);
}

test "initWithStore: data_path sets the datadir (Moonraker -d) and default database" {
    const alloc = std.testing.allocator;
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dp = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(dp);

    var app = try App.initWithStore(alloc, .sqlite, std.testing.io, null, dp);
    defer app.deinit(io);
    try std.testing.expectEqualStrings(dp, app.datadir);
    try std.testing.expect(!app.temp_datadir);
    try tmp.dir.access(io, "database/moonraker-sql.db", .{});
}

test "initWithStoreTmp: null data_path uses TMPDIR override for scratch datadir" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", alloc);
    defer alloc.free(root);
    var app = try App.initWithStoreTmp(alloc, .sqlite, std.testing.io, ":memory:", null, root);
    defer app.deinit(std.testing.io);
    try std.testing.expect(std.mem.startsWith(u8, app.datadir, root));
    try std.testing.expect(std.mem.find(u8, app.datadir, "phobos-data-") != null);
}

test "initWithStoreTmp: instances sharing a TMPDIR get their own scratch datadir" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(root);
    // A crashed run left this one behind.
    try tmp.dir.createDirPath(io, "phobos-data-0");
    var first = try App.initWithStoreTmp(alloc, .sqlite, io, ":memory:", null, root);
    defer first.deinit(io);
    {
        var second = try App.initWithStoreTmp(alloc, .sqlite, io, ":memory:", null, root);
        defer second.deinit(io);
        try std.testing.expect(!std.mem.eql(u8, first.datadir, second.datadir));
    }
    try std.Io.Dir.cwd().access(io, first.datadir, .{});
    try tmp.dir.access(io, "phobos-data-0", .{});
}

test "initWithStoreTmp: relative TMPDIR falls back to /tmp scratch datadir" {
    const alloc = std.testing.allocator;
    var app = try App.initWithStoreTmp(alloc, .sqlite, std.testing.io, ":memory:", null, "relative/tmp");
    defer app.deinit(std.testing.io);
    try std.testing.expect(std.mem.startsWith(u8, app.datadir, "/tmp/phobos-data-"));
}

test "initWithStore: relative data_path is rejected at startup" {
    const alloc = std.testing.allocator;
    // A relative -d would resolve against an unpredictable cwd: fail fast.
    try std.testing.expectError(error.InvalidDataPath, App.initWithStore(alloc, .sqlite, std.testing.io, null, "relative/datadir"));
}

test "initWithStore: nested absolute data_path is created (mkdir -p)" {
    const alloc = std.testing.allocator;
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(root);
    // Parent does not exist yet: ensureDirPathRaw must create the whole chain,
    // and each gcodes/config/logs root under it (mkdirChecked). If any step
    // failed, initWithStore would return an error rather than reach here.
    const dp = try std.Io.Dir.path.join(alloc, &.{ root, "a", "b", "c" });
    defer alloc.free(dp);
    var app = try App.initWithStore(alloc, .sqlite, std.testing.io, null, dp);
    defer app.deinit(io);
    try std.testing.expectEqualStrings(dp, app.datadir);
    // The gcodes root beneath the nested datadir must now be openable.
    var d = try tmp.dir.openDir(io, "a/b/c/gcodes", .{});
    d.close(io);
}

test "App.init registers WS-only methods in the dispatcher" {
    const alloc = std.testing.allocator;
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var app = try testApp(alloc, io, &tmp);
    defer app.deinit(io);

    try std.testing.expect(app.dispatcher.methods.get("server.connection.identify") != null);
    try std.testing.expect(app.dispatcher.methods.get("server.websocket.id") != null);
}

test "App.init: dispatcher has exactly the expected methods" {
    const alloc = std.testing.allocator;
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var app = try testApp(alloc, io, &tmp);
    defer app.deinit(io);

    const expected = [_][]const u8{
        // Core
        "server.info",
        "server.config",
        // Database public
        "server.database.list",
        "server.database.get_item",
        "server.database.post_item",
        "server.database.delete_item",
        "server.database.compact",
        "server.database.post_backup",
        "server.database.delete_backup",
        "server.database.restore",
        // Database debug
        "debug.database.list",
        "debug.database.get_item",
        "debug.database.post_item",
        "debug.database.delete_item",
        "debug.database.table",
        // History
        "server.history.list",
        "server.history.totals",
        "server.history.reset_totals",
        "server.history.get_job",
        "server.history.delete_job",
        // Job queue
        "server.job_queue.status",
        "server.job_queue.pause",
        "server.job_queue.start",
        "server.job_queue.jump",
        "server.job_queue.post_job",
        "server.job_queue.delete_job",
        "pause_job_queue",
        "start_job_queue",
        // Announcements
        "server.announcements.list",
        "server.announcements.dismiss",
        "server.announcements.update",
        "server.announcements.post_feed",
        "server.announcements.delete_feed",
        "server.announcements.feeds",
        // Data store
        "server.gcode_store",
        "server.temperature_store",
        // Server misc
        "server.restart",
        "server.logs.rollover",
        // Notifier
        "server.notifiers.list",
        "debug.notifiers.test",
        "notify",
        // Webcam (item endpoint is verb-prefixed)
        "server.webcams.list",
        "server.webcams.get_item",
        "server.webcams.post_item",
        "server.webcams.delete_item",
        "server.webcams.test",
        // Sensor
        "server.sensors.list",
        "server.sensors.info",
        "server.sensors.measurements",
        // Authorization (access.*)
        "access.login",
        "access.logout",
        "access.refresh_jwt",
        "access.get_user",
        "access.post_user",
        "access.delete_user",
        "access.users.list",
        "access.user.password",
        "access.get_api_key",
        "access.post_api_key",
        "access.oneshot_token",
        "access.info",
        // Spoolman
        "server.spoolman.get_spool_id",
        "server.spoolman.post_spool_id",
        "server.spoolman.proxy",
        "server.spoolman.status",
        // MQTT
        "server.mqtt.publish",
        "server.mqtt.subscribe",
        "server.mqtt.publish_mqtt_topic",
        // Extensions
        "server.extensions.list",
        "server.extensions.request",
        "connection.register_remote_method",
        "connection.send_event",
        // Analysis
        "server.analysis.status",
        "server.analysis.estimate",
        "server.analysis.process",
        "server.analysis.dump_config",
        // File manager (server.files.*)
        "server.files.roots",
        "server.files.list",
        "server.files.metadata",
        "server.files.metascan",
        "server.files.thumbnails",
        "server.files.get_directory",
        "server.files.post_directory",
        "server.files.delete_directory",
        "server.files.move",
        "server.files.copy",
        "server.files.zip",
        "server.files.delete_file",
        // Machine (machine.* + machine.proc_stats)
        "machine.system_info",
        "machine.timelapse.render",
        "machine.timelapse.saveframes",
        "machine.timelapse.get_settings",
        "machine.timelapse.post_settings",
        "machine.timelapse.lastframeinfo",
        "machine.proc_stats",
        "machine.reboot",
        "machine.shutdown",
        "machine.services.restart",
        "machine.services.stop",
        "machine.services.start",
        "machine.sudo.info",
        "machine.sudo.password",
        "machine.peripherals.usb",
        "machine.peripherals.serial",
        "machine.peripherals.video",
        "machine.peripherals.canbus",
        // Update manager (machine.update.*)
        "machine.update.status",
        "machine.update.refresh",
        "machine.update.upgrade",
        "machine.update.full",
        "machine.update.moonraker",
        "machine.update.klipper",
        "machine.update.system",
        "machine.update.client",
        "machine.update.recover",
        "machine.update.rollback",
        // Power device (machine.device_power.*)
        "machine.device_power.devices",
        "machine.device_power.status",
        "machine.device_power.on",
        "machine.device_power.off",
        "machine.device_power.get_device",
        "machine.device_power.post_device",
        "set_device_power",
        "paneldue_beep",
        // WLED (machine.wled.*)
        "machine.wled.strips",
        "machine.wled.status",
        "machine.wled.on",
        "machine.wled.off",
        "machine.wled.toggle",
        "machine.wled.get_strip",
        "machine.wled.post_strip",
        // TD-1 (machine.td1.*)
        "machine.td1.data",
        "machine.td1.reboot",
        // Printer (printer.*, proxied to Klippy)
        "printer.print.start",
        "printer.print.pause",
        "printer.print.resume",
        "printer.print.cancel",
        "printer.restart",
        "printer.firmware_restart",
        "printer.emergency_stop",
        // Klipper-proxied (is_remote): single dotted method, GET|POST route.
        "printer.info",
        "printer.objects.list",
        "printer.objects.query",
        "printer.objects.subscribe",
        "printer.query_endstops.status",
        "printer.gcode.script",
        "printer.gcode.help",
        // WS-only stubs
        "server.connection.identify",
        "server.websocket.id",
        "set_wled_state",
        "set_wled",
        "spoolman_set_active_spool",
    };
    try std.testing.expectEqual(@as(usize, expected.len), app.dispatcher.methods.count());
    for (expected) |m| {
        try std.testing.expect(app.dispatcher.methods.get(m) != null);
    }
}

test "MQTT clients reach only methods that never wait for Klippy" {
    const aio = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var app = try testApp(std.testing.allocator, aio, &tmp);
    defer app.deinit(aio);
    var open: usize = 0;
    var it = app.dispatcher.methods.iterator();
    while (it.next()) |entry| {
        if (entry.value_ptr.auth_required or std.mem.findScalar(registry.TransportType, entry.value_ptr.transports, .MQTT) == null) continue;
        try std.testing.expect(contains(&.{ "access.login", "access.refresh_jwt", "access.info" }, entry.key_ptr.*));
        open += 1;
    }
    try std.testing.expectEqual(@as(usize, 3), open);
}

test "Forge-X startup config registers native timelapse roots and behavior" {
    const alloc = std.testing.allocator;
    const aio = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(aio, ".", alloc);
    defer alloc.free(root);
    try tmp.dir.writeFile(aio, .{ .sub_path = "moonraker.conf", .data = "[timelapse]\nframe_path: frames\noutput_path: timelapse\n[feather_updates]\n" });
    var instance = try App.init(alloc, aio, root);
    defer instance.deinit(aio);
    instance.setCompatibility(.forge_x);
    const cfg_path = try std.Io.Dir.path.join(alloc, &.{ root, "moonraker.conf" });
    defer alloc.free(cfg_path);
    try instance.setConfig(aio, cfg_path);
    try std.testing.expect(instance.timelapse_ctx.enabled);
    try std.testing.expectEqual(@as(usize, 5), instance.file_ctx.roots.len);
    try std.testing.expectEqualStrings("timelapse_frames", instance.file_ctx.roots[4].name);
    try std.testing.expect(!instance.file_ctx.roots[4].full_access);
    try std.testing.expect(instance.file_ctx.roots[3].full_access);
    try std.testing.expectEqual(@as(usize, 2), instance.info.loaded.count());
    try std.testing.expectEqual(.forge_x, instance.printer_ctx.print_config.profile);
    try std.testing.expectEqual(.forge_x, instance.file_ctx.print_config.profile);
    try std.testing.expectEqual(.forge_x, instance.job_queue_ctx.print_config.profile);
}

test "App.init idempotency: double init+deinit does not corrupt allocator" {
    const alloc = std.testing.allocator;
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    // Two independent App instances must each init and deinit cleanly.
    var tmp_a = std.testing.tmpDir(.{});
    defer tmp_a.cleanup();
    var tmp_b = std.testing.tmpDir(.{});
    defer tmp_b.cleanup();
    var a = try testApp(alloc, io, &tmp_a);
    var b = try testApp(alloc, io, &tmp_b);
    defer a.deinit(io);
    defer b.deinit(io);

    try std.testing.expect(a.dispatcher.methods.get("server.info") != null);
    try std.testing.expect(b.dispatcher.methods.get("server.info") != null);
}

test "fuzz_app: App.init/deinit cycle never crashes" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            // Use the smith to vary iterations but App.init has no fuzz-able parameters.
            var b: [4]u8 = undefined;
            smith.bytesWithHash(&b, 0);
            const _count = b[0]; // Suppress "never mutated" warning by reading.
            _ = _count;

            var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
            defer threaded.deinit();
            const io = threaded.io();

            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var app = try testApp(std.heap.smp_allocator, io, &tmp);
            app.deinit(io);
        }
    }.run, .{});
}

test "App initialization frees partial state on allocation failure" {
    const aio = std.testing.io;
    var dir = std.testing.tmpDir(.{});
    defer dir.cleanup();
    const path = try dir.dir.realPathFileAlloc(aio, ".", std.testing.allocator);
    defer std.testing.allocator.free(path);
    var baseline = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var complete = try App.initWithStore(baseline.allocator(), .sqlite, aio, ":memory:", path);
    const count = baseline.alloc_index;
    complete.deinit(aio);
    for (0..count) |index| {
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = index });
        if (App.initWithStore(failing.allocator(), .sqlite, aio, ":memory:", path)) |built| {
            var partial = built;
            partial.deinit(aio);
        } else |_| {}
        try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
    }
}

test "setConfig rejects a partial parse without applying any options" {
    const aio = std.testing.io;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var app = try testApp(alloc, aio, &tmp);
    defer app.deinit(aio);
    try tmp.dir.writeFile(aio, .{ .sub_path = "bad.conf", .data = "[server]\nklippy_uds_address: /unwanted\n[broken\n" });
    const path = try tmp.dir.realPathFileAlloc(aio, "bad.conf", alloc);
    defer alloc.free(path);
    try std.testing.expectError(error.ParseError, app.setConfig(aio, path));
    try std.testing.expect(app.cfg == null);
    try std.testing.expect(app.info.cfg == null);
    try std.testing.expectEqualStrings("/tmp/klippy_uds", app.klippy_ctx.uds_path);
    try tmp.dir.writeFile(aio, .{ .sub_path = "bad.conf", .data = "[server]\n" });
    try app.setConfig(aio, path);
    try std.testing.expectError(error.ConfigAlreadyLoaded, app.setConfig(aio, path));
}

test "startup accepts symlinked file roots and database parents" {
    const alloc = std.testing.allocator;
    const aio = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(aio, "real", .default_dir);
    try tmp.dir.symLink(aio, "real", "config", .{ .is_directory = true });
    const root = try tmp.dir.realPathFileAlloc(aio, ".", alloc);
    defer alloc.free(root);
    const database = try std.Io.Dir.path.join(alloc, &.{ root, "config", "test.db" });
    defer alloc.free(database);
    var app = try App.initWithStore(alloc, .sqlite, aio, database, root);
    defer app.deinit(aio);
    try std.testing.expect(std.mem.endsWith(u8, app.file_roots[0].path, "/real"));
    const FileStore = @import("store/file_store.zig").FileStore;
    const path = try std.Io.Dir.path.join(alloc, &.{ root, "config" });
    defer alloc.free(path);
    var store = try FileStore.open(aio, path);
    defer store.deinit();
}

test "Klipper remote methods map to Moonraker's JSON-RPC requests" {
    const alloc = std.testing.allocator;
    var params: std.json.ObjectMap = .empty;
    defer params.deinit(alloc);
    try params.put(alloc, "device", .{ .string = "psu" });
    try params.put(alloc, "state", .{ .string = "TRUE" });
    const power = (try remoteMethodRequest(alloc, "set_device_power", .{ .object = params })).?;
    defer alloc.free(power);
    try std.testing.expectEqualStrings(
        \\{"jsonrpc":"2.0","method":"set_device_power","params":{"device":"psu","state":"TRUE"}}
    , power);
    // power.py ignores unknown states; unknown methods are dropped.
    try params.put(alloc, "state", .{ .string = "blink" });
    try std.testing.expect(try remoteMethodRequest(alloc, "set_device_power", .{ .object = params }) == null);
    try std.testing.expect(try remoteMethodRequest(alloc, "no_such_method", .{ .object = params }) == null);
    const mqtt = (try remoteMethodRequest(alloc, "publish_mqtt_topic", .null)).?;
    defer alloc.free(mqtt);
    try std.testing.expectEqualStrings(
        \\{"jsonrpc":"2.0","method":"server.mqtt.publish_mqtt_topic","params":{}}
    , mqtt);
    params.clearRetainingCapacity();
    try params.put(alloc, "name", .{ .string = "desk" });
    try params.put(alloc, "message", .{ .string = "done" });
    const notification = (try remoteMethodRequest(alloc, "notify", .{ .object = params })).?;
    defer alloc.free(notification);
    const parsed_notification = try std.json.parseFromSlice(std.json.Value, alloc, notification, .{});
    defer parsed_notification.deinit();
    try std.testing.expectEqualStrings("notify", parsed_notification.value.object.get("method").?.string);
    try std.testing.expectEqualStrings("desk", parsed_notification.value.object.get("params").?.object.get("name").?.string);
    try std.testing.expectEqualStrings("done", parsed_notification.value.object.get("params").?.object.get("message").?.string);
    try std.testing.expectEqualStrings("toggle", devicePowerAction(.{ .string = "Toggle" }).?);
    try std.testing.expectEqualStrings("off", devicePowerAction(.{ .bool = false }).?);
    try std.testing.expect(devicePowerAction(.{ .integer = 1 }) == null);
}

test "Klipper macros control the job queue and may ask for a shutdown" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var app = try testApp(alloc, io, &tmp);
    defer app.deinit(io);
    app.bindFeather();
    app.remote_calls = .init(&app.remote_call_buf);
    app.klippy_ctx.io = io;
    for ([_]struct { []const u8, bool }{ .{ "pause_job_queue", true }, .{ "start_job_queue", false } }) |case| {
        try std.testing.expect(contains(app.klippy_ctx.remote_methods, case[0]));
        try app.klippy_ctx.dispatchRemoteMethod(io, case[0], .null);
        var queued: [1][]u8 = undefined;
        try std.testing.expectEqual(1, try app.remote_calls.get(io, &queued, 0));
        runRemoteCall(&app, queued[0]);
        try std.testing.expectEqual(case[1], app.job_queue_ctx.pause_requested);
    }
    for ([_][2][]const u8{ .{ "shutdown_machine", "machine.shutdown" }, .{ "reboot_machine", "machine.reboot" } }) |case| {
        try std.testing.expect(contains(app.klippy_ctx.remote_methods, case[0]));
        const request = (try remoteMethodRequest(alloc, case[0], .null)).?;
        defer alloc.free(request);
        const want = try alloc.print("{{\"jsonrpc\":\"2.0\",\"method\":\"{s}\",\"params\":{{}}}}", .{case[1]});
        defer alloc.free(want);
        try std.testing.expectEqualStrings(want, request);
        try std.testing.expect(app.dispatcher.methods.contains(case[1]));
    }
}

test "fuzz remoteMethodRequest: any method and kwargs give valid JSON or null" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            const alloc = std.testing.allocator;
            var buf: [24]u8 = undefined;
            smith.bytesWithHash(&buf, 0);
            const names = klippy_remote_methods ++ [_][]const u8{"unknown"};
            var params: std.json.ObjectMap = .empty;
            defer params.deinit(alloc);
            try params.put(alloc, "device", .{ .string = buf[0..8] });
            try params.put(alloc, "state", .{ .string = buf[8..] });
            const req = (try remoteMethodRequest(alloc, names[buf[0] % names.len], .{ .object = params })) orelse return;
            defer alloc.free(req);
            const parsed = try std.json.parseFromSlice(std.json.Value, alloc, req, .{});
            parsed.deinit();
        }
    }.run, .{});
}

test "setParsedConfig consumes the parser when path allocation fails" {
    const aio = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    const alloc = failing.allocator();
    var app = try testApp(alloc, aio, &tmp);
    defer app.deinit(aio);
    const cfg = try alloc.create(config_helper.ConfigParser);
    cfg.* = config_helper.ConfigParser.init(alloc);
    try cfg.parseString("[server]\nuse_xheaders: false\n");
    failing.fail_index = failing.alloc_index;
    try std.testing.expectError(error.OutOfMemory, app.setParsedConfig(aio, "startup.conf", cfg));
    try std.testing.expect(app.cfg == null);
    try std.testing.expect(app.info.cfg == null);
    try std.testing.expect(app.use_xheaders);
}

const RemoteCallGate = struct {
    io: std.Io,
    ready: std.Io.Semaphore = .{},
    release: std.Io.Event = .unset,
    fast_done: std.Io.Event = .unset,
    active: std.atomic.Value(usize) = .init(0),
    started: std.atomic.Value(usize) = .init(0),
    finished: std.atomic.Value(usize) = .init(0),
    exceeded_limit: std.atomic.Value(bool) = .init(false),

    fn handle(ctx: *anyopaque, params: std.json.Value, _: std.mem.Allocator) anyerror!std.json.Value {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        const active = self.active.fetchAdd(1, .seq_cst) + 1;
        defer _ = self.active.fetchSub(1, .seq_cst);
        defer _ = self.finished.fetchAdd(1, .seq_cst);
        if (active > 16) self.exceeded_limit.store(true, .seq_cst);
        _ = self.started.fetchAdd(1, .seq_cst);
        self.ready.post(self.io);
        const block = params.object.get("block").?.bool;
        if (block) try self.release.waitTimeout(self.io, .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } }) else self.fast_done.set(self.io);
        return .null;
    }

    fn enqueue(self: *@This(), app: *App, block: bool) !void {
        const request = try std.json.Stringify.valueAlloc(app.alloc, .{
            .jsonrpc = "2.0",
            .method = "test.remote",
            .params = .{ .block = block },
            .id = 0,
        }, .{});
        errdefer app.alloc.free(request);
        try app.remote_calls.putOne(self.io, request);
    }

    fn start(self: *@This(), app: *App) !void {
        try app.dispatcher.registerEntry("test.remote", .{ .ctx = self, .handler = handle, .off_core = true });
        app.dispatcher.setRuntime(app.core, self.io);
        app.remote_calls = .init(&app.remote_call_buf);
        app.remote_worker = try self.io.concurrent(remoteWorker, .{ app, self.io });
    }
};

test "remote worker runs a second call while the first is stalled and joins on teardown" {
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{ .stack_size = 1 << 20 });
    defer threaded.deinit();
    const io = threaded.io();
    var owned = std.heap.SafeAllocator.init(std.heap.smp_allocator, .{});
    defer std.debug.assert(owned.deinit() == 0);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var app = try testApp(owned.allocator(), io, &tmp);
    var live = true;
    defer if (live) app.deinit(io);
    var gate: RemoteCallGate = .{ .io = io };
    try gate.start(&app);
    try gate.enqueue(&app, true);
    try gate.ready.waitTimeout(io, .{ .duration = .{ .raw = .fromSeconds(2), .clock = .awake } });
    try gate.enqueue(&app, false);
    try gate.fast_done.waitTimeout(io, .{ .duration = .{ .raw = .fromMilliseconds(250), .clock = .awake } });
    try std.testing.expect(gate.active.load(.seq_cst) >= 1);
    app.deinit(io);
    live = false;
    try std.testing.expectEqual(@as(usize, 0), gate.active.load(.seq_cst));
    try std.testing.expectEqual(@as(usize, 2), gate.finished.load(.seq_cst));
}

test "remote worker bounds active calls and queued ownership during cancellation" {
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{ .stack_size = 1 << 20 });
    defer threaded.deinit();
    const io = threaded.io();
    var owned = std.heap.SafeAllocator.init(std.heap.smp_allocator, .{});
    defer std.debug.assert(owned.deinit() == 0);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var app = try testApp(owned.allocator(), io, &tmp);
    var live = true;
    defer if (live) app.deinit(io);
    var gate: RemoteCallGate = .{ .io = io };
    try gate.start(&app);
    for (0..16) |_| try gate.enqueue(&app, true);
    for (0..16) |_| try gate.ready.waitTimeout(io, .{ .duration = .{ .raw = .fromSeconds(2), .clock = .awake } });
    try std.testing.expectEqual(@as(usize, 16), gate.active.load(.seq_cst));
    for (0..remote_call_queue_len) |_| try gate.enqueue(&app, true);
    const extra = try app.alloc.dupe(u8, "not queued");
    const inserted = try app.remote_calls.put(io, &.{extra}, 0);
    if (inserted == 0) app.alloc.free(extra);
    try std.testing.expectEqual(@as(usize, 0), inserted);
    app.deinit(io);
    live = false;
    try std.testing.expect(!gate.exceeded_limit.load(.seq_cst));
    try std.testing.expectEqual(@as(usize, 0), gate.active.load(.seq_cst));
    try std.testing.expectEqual(@as(usize, 16), gate.finished.load(.seq_cst));
}

test "remote worker frees rejected tasks when native concurrency is exhausted" {
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{ .stack_size = 1 << 20, .concurrent_limit = .limited(1) });
    defer threaded.deinit();
    const io = threaded.io();
    var owned = std.heap.SafeAllocator.init(std.heap.smp_allocator, .{});
    defer std.debug.assert(owned.deinit() == 0);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var app = try testApp(owned.allocator(), io, &tmp);
    defer app.deinit(io);
    var gate: RemoteCallGate = .{ .io = io };
    try gate.start(&app);
    for (0..remote_call_queue_len) |_| try gate.enqueue(&app, false);
    app.remote_calls.close(io);
    app.remote_worker.?.await(io);
    app.remote_worker = null;
    try std.testing.expectEqual(@as(usize, 0), gate.started.load(.seq_cst));
}

test "fuzz remote worker shutdown joins tasks and drains every owned request" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            const count = smith.valueRangeAtMostWithHash(u8, 0, 8, 0);
            const concurrency = smith.valueRangeAtMostWithHash(u8, 1, 5, 1);
            var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{ .stack_size = 1 << 20, .concurrent_limit = .limited(concurrency) });
            defer threaded.deinit();
            const io = threaded.io();
            var owned = std.heap.SafeAllocator.init(std.heap.smp_allocator, .{});
            defer std.debug.assert(owned.deinit() == 0);
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var app = try testApp(owned.allocator(), io, &tmp);
            var live = true;
            defer if (live) app.deinit(io);
            var gate: RemoteCallGate = .{ .io = io };
            try gate.start(&app);
            for (0..count) |index| try gate.enqueue(&app, index % 2 == 0);
            app.deinit(io);
            live = false;
            try std.testing.expectEqual(@as(usize, 0), gate.active.load(.seq_cst));
            try std.testing.expectEqual(gate.started.load(.seq_cst), gate.finished.load(.seq_cst));
            try std.testing.expect(!gate.exceeded_limit.load(.seq_cst));
        }
    }.run, .{});
}

test "remote worker reuses permits after calls finish" {
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{ .stack_size = 1 << 20 });
    defer threaded.deinit();
    const io = threaded.io();
    var owned = std.heap.SafeAllocator.init(std.heap.smp_allocator, .{});
    defer std.debug.assert(owned.deinit() == 0);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var app = try testApp(owned.allocator(), io, &tmp);
    defer app.deinit(io);
    var gate: RemoteCallGate = .{ .io = io };
    try gate.start(&app);
    for (0..16) |_| try gate.enqueue(&app, true);
    for (0..16) |_| try gate.ready.waitTimeout(io, .{ .duration = .{ .raw = .fromSeconds(2), .clock = .awake } });
    for (0..8) |_| try gate.enqueue(&app, false);
    gate.release.set(io);
    for (0..8) |_| try gate.ready.waitTimeout(io, .{ .duration = .{ .raw = .fromSeconds(2), .clock = .awake } });
    app.remote_calls.close(io);
    app.remote_worker.?.await(io);
    app.remote_worker = null;
    try std.testing.expectEqual(@as(usize, 24), gate.finished.load(.seq_cst));
    try std.testing.expect(!gate.exceeded_limit.load(.seq_cst));
}

test "remote worker teardown drains pending calls under canceled lock contention" {
    const Probe = struct {
        io: std.Io,
        app: *App,
        live: *bool,
        kick: std.Io.Event = .unset,
        locked: std.Io.Event = .unset,
        release: std.Io.Event = .unset,
        ready: std.Io.Event = .unset,
        park: std.Io.Event = .unset,
        const timeout: std.Io.Timeout = .{ .duration = .{ .raw = .fromSeconds(2), .clock = .awake } };

        fn hold(self: *@This()) void {
            self.kick.waitTimeout(self.io, timeout) catch return;
            self.app.remote_calls.type_erased.mutex.lockUncancelable(self.io);
            defer self.app.remote_calls.type_erased.mutex.unlock(self.io);
            self.locked.set(self.io);
            self.release.waitTimeout(self.io, timeout) catch return;
        }
        fn worker(self: *@This()) void {
            self.park.waitTimeout(self.io, timeout) catch {};
            self.kick.set(self.io);
            self.locked.waitTimeout(self.io, timeout) catch return;
        }
        fn releaseAfterLock(self: *@This()) void {
            self.locked.waitTimeout(self.io, timeout) catch return;
            self.io.sleep(.fromMilliseconds(20), .awake) catch return;
            self.release.set(self.io);
        }
        fn teardown(self: *@This()) void {
            self.ready.set(self.io);
            self.park.waitTimeout(self.io, timeout) catch |err| {
                if (err == error.Canceled) self.io.recancel();
            };
            self.app.deinit(self.io);
            self.live.* = false;
        }
    };
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{ .stack_size = 1 << 20 });
    defer threaded.deinit();
    const io = threaded.io();
    var owned = std.heap.SafeAllocator.init(std.heap.smp_allocator, .{});
    defer std.debug.assert(owned.deinit() == 0);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var app = try testApp(owned.allocator(), io, &tmp);
    var live = true;
    defer if (live) app.deinit(io);
    app.remote_calls = .init(&app.remote_call_buf);
    const req = try app.alloc.dupe(u8, "owned pending call");
    try app.remote_calls.putOne(io, req);
    var probe: Probe = .{ .io = io, .app = &app, .live = &live };
    var holder = try io.concurrent(Probe.hold, .{&probe});
    defer holder.cancel(io);
    var releaser = try io.concurrent(Probe.releaseAfterLock, .{&probe});
    defer releaser.cancel(io);
    app.remote_worker = try io.concurrent(Probe.worker, .{&probe});
    var teardown = try io.concurrent(Probe.teardown, .{&probe});
    defer teardown.cancel(io);
    defer probe.release.set(io);
    try probe.ready.waitTimeout(io, Probe.timeout);
    teardown.cancel(io);
    holder.await(io);
    releaser.await(io);
    teardown.await(io);
    // The teardown ran App.deinit on its thread; it must have completed and
    // freed the pending call (owned allocator reports no leaks at scope exit)
    // before this test returns: without awaiting it, deinit could race the
    // deferred `owned.deinit` assert and app teardown below.
    try std.testing.expect(!live);
}

test "setConfig renders MQTT secrets and selects protocol and status configuration" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cfg_buf: [96]u8 = undefined;
    const cfg_path = try tmp_path.path(&cfg_buf, &tmp, "moonraker.conf");
    try tmp.dir.writeFile(io, .{ .sub_path = "moonraker.secrets", .data = "{\"mqtt\":{\"username\":\"user\",\"password\":\"pass\"}}" });
    try tmp.dir.writeFile(io, .{ .sub_path = "password", .data = "file value\n" });
    for ([_][]const u8{ "v3.1", "v3.1.1", "v5" }) |protocol| {
        var source: std.Io.Writer.Allocating = .init(alloc);
        defer source.deinit();
        try source.writer.print(
            "[mqtt]\naddress: broker.lan\nmqtt_protocol: {s}\nusername: {{secrets.mqtt.username}}\npassword: {{secrets.mqtt.password}}\npassword_file: ~/password\nstatus_objects:\n  extruder=temperature,target\n  heater_bed\nstatus_interval: 0.5\npublish_split_status: true\n",
            .{protocol},
        );
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = cfg_path, .data = source.written() });
        var app = try testApp(alloc, io, &tmp);
        defer app.deinit(io);
        try app.mqtt_ctx.setHomeDirectory(app.datadir);
        try app.setConfig(io, cfg_path);
        const mqtt = app.mqtt_ctx.config.?;
        try std.testing.expectEqual(try @import("components/mqtt_proto.zig").Protocol.parse(protocol), mqtt.protocol);
        try std.testing.expectEqualStrings("user", mqtt.username.?);
        try std.testing.expectEqualStrings("pass", mqtt.password.?);
        if (mqtt.protocol == .v31) {
            try std.testing.expectEqual(@as(usize, 22), mqtt.client_id.len);
            for (mqtt.client_id) |byte| try std.testing.expect(std.ascii.isAlphanumeric(byte));
        }
        var arena = std.heap.ArenaAllocator.init(alloc);
        defer arena.deinit();
        const selectors = try app.mqtt_ctx.statusSubscription(arena.allocator());
        try std.testing.expectEqual(@as(usize, 2), selectors.object.count());
        try std.testing.expectEqual(@as(usize, 2), selectors.object.get("extruder").?.array.items.len);
        try std.testing.expect(selectors.object.get("heater_bed").? == .null);
    }
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = cfg_path, .data = "[mqtt]\naddress: broker.lan\nmqtt_protocol: unsupported\n" });
    var invalid = try testApp(alloc, io, &tmp);
    defer invalid.deinit(io);
    try invalid.setConfig(io, cfg_path);
    try std.testing.expect(invalid.mqtt_ctx.config == null);
}

test "setConfig loads Spoolman sync rate" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [128]u8 = undefined;
    const path = try tmp_path.path(&path_buf, &tmp, "spoolman.conf");
    const cases = .{
        .{ "[spoolman]\nserver: 127.0.0.1:1234\nsync_rate: 9\n", @as(u32, 9) },
        .{ "[spoolman]\nserver: 127.0.0.1:1234\n", @as(u32, 5) },
    };
    inline for (cases) |case| {
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = case[0] });
        var instance = try testApp(std.testing.allocator, io, &tmp);
        defer instance.deinit(io);
        try instance.setConfig(io, path);
        try std.testing.expectEqual(case[1], instance.spoolman_ctx.sync_rate_seconds);
        try std.testing.expect(instance.spoolman_ctx.report_thread == null);
    }
}

test "USB ID cache setup never starts a network worker in HTTP test servers" {
    const aio = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(aio, ".", std.testing.allocator);
    defer std.testing.allocator.free(path);
    var instance = try App.init(std.testing.allocator, aio, path);
    defer instance.deinit(aio);
    instance.machine_ctx.no_proc_stat_timer = true;
    _ = instance.httpServer(aio);
    try std.testing.expect(instance.machine_ctx.usb_ids != null);
    try std.testing.expect(instance.machine_ctx.usb_ids.?.worker == null);
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(aio, "misc/usb.ids", .{}));
}

test "daemon component callbacks bind after App reaches its final address" {
    const aio = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var instance = try testApp(std.testing.allocator, aio, &tmp);
    defer instance.deinit(aio);
    instance.machine_ctx.no_proc_stat_timer = true;
    try instance.power_ctx.addDevice(.{ .name = "psu", .type_str = "gpio", .state = "off", .initial_state = "on" });
    _ = instance.httpServer(aio);
    try std.testing.expect(instance.klippy_ctx.on_status != null);
    try std.testing.expect(instance.klippy_ctx.on_gcode != null);
    try std.testing.expect(instance.power_ctx.action_ctx == @as(*anyopaque, &instance));
    try std.testing.expect(instance.power_ctx.service_action != null);
    try std.testing.expect(instance.power_ctx.service_validate != null);
    try std.testing.expect(instance.power_ctx.firmware_restart != null);
    try std.testing.expect(instance.button_ctx.method_ctx == @as(*anyopaque, &instance));
    try std.testing.expect(instance.button_ctx.call_method != null);
    try std.testing.expectEqualStrings("off", instance.power_ctx.findDevice("psu").?.state);
    try std.testing.expect(instance.power_ctx.timer_worker == null);
    var buttons = instance.button_ctx.buttons.valueIterator();
    while (buttons.next()) |button| try std.testing.expect(button.*.worker == null);
    try std.testing.expect(instance.sensor_ctx.sampler_thread == null);
    try std.testing.expect(instance.announcements_ctx.refresh_thread == null);
    try std.testing.expect(instance.announcements_ctx.notification_thread == null);
}

test "Klippy frame entry point fans out owned component state and repeated extrusion" {
    const aio = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var instance = try testApp(std.testing.allocator, aio, &tmp);
    defer instance.deinit(aio);
    instance.bindFeather();
    instance.klippy_ctx.setIo(aio);
    instance.paneldue.bind(aio, instance.alloc, instance.core, instance.klippy_ctx, instance.file_ctx);
    var req_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer req_arena.deinit();
    const a = req_arena.allocator();
    try instance.mqtt_ctx.setConfig(.{ .address = "127.0.0.1", .instance_name = "p", .clock_io = aio, .status_objects = try mqtt_component.parseStatusObjects(a, "extruder=temperature") });
    instance.mqtt_ctx.status.?.setBrokerConnected(true);
    try instance.spoolman_ctx.setServerUrl("127.0.0.1:1");
    try instance.spoolman_ctx.setSpoolId(1);
    try instance.power_ctx.addDevice(.{ .name = "psu", .type_str = "gpio", .state = "on", .off_when_shutdown = true });
    instance.klippy_ctx.connected.store(true, .release);
    try instance.klippy_ctx.dispatchFrame(aio,
        \\{"method":"process_status_update","params":{"eventtime":1,"status":{"webhooks":{"state":"ready"},"toolhead":{"position":[0,0,0,0]},"extruder":{"temperature":22},"print_stats":{"filename":"sample.gcode"}}}}
    );
    try std.testing.expect(instance.analysis_ctx.klippy_ready.load(.acquire));
    try std.testing.expect(instance.mqtt_ctx.klippy_connected);
    try std.testing.expectEqual(@as(usize, 2), instance.mqtt_ctx.status.?.pending.len);
    try std.testing.expect(instance.spoolman_ctx.extrusion_initialized);
    try std.testing.expectEqualStrings("sample.gcode", instance.paneldue.filename.bytes[0..instance.paneldue.filename.len]);
    try instance.klippy_ctx.dispatchFrame(aio,
        \\{"method":"process_status_update","params":{"eventtime":2,"status":{"toolhead":{"position":[0,0,0,5]}}}}
    );
    try std.testing.expectEqual(@as(f64, 5), instance.spoolman_ctx.pending_reports.get(1).?.used);
    try instance.klippy_ctx.dispatchFrame(aio,
        \\{"method":"process_gcode_response","params":{"response":["!! first",17,"!! second",null]}}
    );
    try std.testing.expectEqualStrings("!! second", instance.paneldue.last_response.bytes[0..instance.paneldue.last_response.len]);
    try instance.klippy_ctx.dispatchFrame(aio,
        \\{"method":"process_gcode_response","params":[false,"!! third",{},"!! fourth"]}
    );
    try std.testing.expectEqualStrings("!! fourth", instance.paneldue.last_response.bytes[0..instance.paneldue.last_response.len]);
    try instance.klippy_ctx.dispatchFrame(aio,
        \\{"method":"process_status_update","params":{"status":{"webhooks":{"state":"shutdown"}}}}
    );
    try std.testing.expect(!instance.analysis_ctx.klippy_ready.load(.acquire));
    try std.testing.expect(!instance.spoolman_ctx.klippy_ready);
    try std.testing.expect(instance.power_ctx.klippy_shutdown);
    try std.testing.expect(instance.mqtt_ctx.klippy_connected);
    instance.core.run(aio, onKlippyState, .{ @as(*anyopaque, &instance), aio, .disconnected });
    try std.testing.expect(!instance.mqtt_ctx.klippy_connected);
    try std.testing.expect(!instance.spoolman_ctx.extrusion_initialized);
}

test "a print's metadata is read before Core is taken and stored with its job" {
    const aio = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var instance = try testApp(std.testing.allocator, aio, &tmp);
    defer instance.deinit(aio);
    instance.bindFeather();
    instance.klippy_ctx.setIo(aio);
    instance.file_ctx.setIo(aio);
    instance.klippy_ctx.connected.store(true, .release);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const name = "whole.gcode";
    const path = try std.Io.Dir.path.join(a, &.{ instance.file_ctx.findRoot("gcodes").?.path, name });
    const text = "; generated by PrusaSlicer 2.7.4 on 2026-10-20\nG28\n   ";
    try std.Io.Dir.cwd().writeFile(aio, .{ .sub_path = path, .data = text });

    // Under Core an unread file has no metadata.
    instance.core.lock(aio);
    const unread = FileCtx.gcodeMetadataErased(instance.file_ctx, a, name);
    instance.core.unlock(aio);
    try std.testing.expect(unread == null);

    for ([_][]const u8{
        "{\"filename\":\"whole.gcode\",\"state\":\"standby\"}",
        "{\"state\":\"printing\"}",
        "{\"state\":\"complete\"}",
    }, 0..) |stats, round| {
        // Each update reads the changed file, named by the update or before it.
        try std.Io.Dir.cwd().writeFile(aio, .{ .sub_path = path, .data = text[0 .. text.len - round] });
        try instance.klippy_ctx.dispatchFrame(aio, try a.print("{{\"method\":\"process_status_update\",\"params\":{{\"eventtime\":1,\"status\":{{\"print_stats\":{s}}}}}}}", .{stats}));
        try std.testing.expect(FileCtx.gcodeMetadataErased(instance.file_ctx, a, name) != null);
    }
    const job = (try instance.history_ctx.store.getItem(a, "history", "000001")).?.object;
    try std.testing.expectEqualStrings("completed", job.get("status").?.string);
    try std.testing.expectEqualStrings("PrusaSlicer", job.get("metadata").?.object.get("slicer").?.string);
}

test "queued files reach power and remote power preserves force through the dispatcher" {
    const aio = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var instance = try testApp(std.testing.allocator, aio, &tmp);
    defer instance.deinit(aio);
    instance.bindFeather();
    instance.dispatcher.setRuntime(instance.core, aio);
    instance.power_ctx.setIo(aio);
    instance.power_ctx.core = instance.core;
    try instance.power_ctx.addDevice(.{ .name = "psu", .type_str = "gpio", .state = "off", .on_when_job_queued = true, .locked_while_printing = true });
    instance.job_queue_ctx.file_check = null;
    var req_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer req_arena.deinit();
    const a = req_arena.allocator();
    _ = try instance.dispatcher.handle(
        \\{"jsonrpc":"2.0","method":"server.job_queue.post_job","params":{"filenames":["sample.gcode"]},"id":1}
    , a);
    try std.testing.expect(instance.power_ctx.findDevice("psu").?.queued_on);
    instance.job_state_ctx.active.store(true, .release);
    const params = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"device\":\"psu\",\"state\":true,\"force\":true}", .{});
    const request = (try remoteMethodRequest(instance.alloc, "set_device_power", params)).?;
    runRemoteCall(&instance, request);
    try std.testing.expectEqualStrings("on", instance.power_ctx.findDevice("psu").?.state);
    const blocked_root = try std.json.parseFromSliceLeaky(std.json.Value, a,
        \\{"jsonrpc":"2.0","method":"set_device_power","params":{"device":"psu","state":false,"force":true},"id":2}
    , .{});
    const blocked = try instance.dispatcher.handleParsedRoot(.{ .transport = .WEBSOCKET }, blocked_root, a);
    try std.testing.expect(std.mem.find(u8, blocked, "Method not found for transport") != null);
    try std.testing.expectEqualStrings("on", instance.power_ctx.findDevice("psu").?.state);
}

test "button templates invoke internal handlers once with copied transport params" {
    const Calls = struct {
        core: *Core,
        count: usize = 0,
        fn run(raw: *anyopaque, params: std.json.Value, _: std.mem.Allocator) !std.json.Value {
            const self: *@This() = @ptrCast(@alignCast(raw));
            try std.testing.expect(!self.core.mutex.tryLock());
            try std.testing.expectEqualStrings("POST", params.object.get("_method").?.string);
            try std.testing.expect(params.object.get("_connection_id") == null);
            try std.testing.expectEqualStrings("psu", params.object.get("device").?.string);
            self.count += 1;
            return .null;
        }
        fn offCore(raw: *anyopaque, _: std.json.Value, _: std.mem.Allocator) !std.json.Value {
            const self: *@This() = @ptrCast(@alignCast(raw));
            try std.testing.expect(self.core.mutex.tryLock());
            self.core.mutex.unlock(std.testing.io);
            self.count += 1;
            return .null;
        }
    };
    const aio = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var instance = try testApp(std.testing.allocator, aio, &tmp);
    defer instance.deinit(aio);
    var cfg = config_helper.ConfigParser.init(std.testing.allocator);
    defer cfg.deinit();
    try cfg.parseString("[button test]\npin: gpiochip0/gpio23\non_press: {% do call_method('test.action', device='psu', _method='DELETE', _connection_id=19) %}\n");
    try instance.button_ctx.configure(&cfg);
    instance.button_ctx.io = aio;
    instance.bindFeather();
    var calls: Calls = .{ .core = instance.core };
    try instance.dispatcher.registerEntry("test.action", .{ .ctx = &calls, .handler = Calls.run });
    try instance.dispatcher.registerEntry("test.off_core", .{ .ctx = &calls, .handler = Calls.offCore, .off_core = true });
    var req_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer req_arena.deinit();
    const a = req_arena.allocator();
    instance.button_ctx.initialize(instance.button_ctx.buttons.get("test").?, false, 1);
    try instance.core.run(aio, ButtonCtx.edge, .{ instance.button_ctx, "test", true, 2 });
    try instance.core.run(aio, ButtonCtx.tick, .{ instance.button_ctx, 3, a });
    try std.testing.expectEqual(@as(usize, 1), calls.count);
    _ = try instance.core.run(aio, buttonCallMethod, .{ @as(*anyopaque, &instance), "test.off_core", std.json.Value{ .object = .empty }, a });
    try std.testing.expectEqual(@as(usize, 2), calls.count);
    try std.testing.expectError(error.NotFound, instance.core.run(aio, buttonCallMethod, .{ @as(*anyopaque, &instance), ws.identify_method, std.json.Value{ .object = .empty }, a }));
}

test "HTTP runtime merges MQTT selectors before Klippy starts and maps publish timeout" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const aio = std.testing.io;
    const cfg_path = try tmp.dir.realPathFileAlloc(aio, ".", std.testing.allocator);
    defer std.testing.allocator.free(cfg_path);
    const config_path = try std.Io.Dir.path.join(std.testing.allocator, &.{ cfg_path, "moonraker.conf" });
    defer std.testing.allocator.free(config_path);
    try tmp.dir.writeFile(aio, .{ .sub_path = "moonraker.conf", .data = "[mqtt]\naddress: 127.0.0.1\nport: 1\nstatus_objects:\n temperature_sensor chamber = temperature\n" });
    const TestServer = @import("testutil/server.zig").TestServer;
    const server = try TestServer.initWithConfig(std.testing.allocator, config_path);
    defer server.stop();
    const Check = struct {
        fn selectors(app: *App) bool {
            return app.klippy_ctx.extra_sub_objects.contains("temperature_sensor chamber") and app.klippy_ctx.task == null;
        }
    };
    try std.testing.expect(server.app.core.run(server.io, Check.selectors, .{server.app}));
    const response = try server.postJson(std.testing.allocator, "/server/mqtt/publish", "{\"topic\":\"test\",\"timeout\":0}");
    defer std.testing.allocator.free(response);
    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, response, .{});
    defer parsed.deinit();
    try std.testing.expectEqual(@as(i64, 504), parsed.value.object.get("error").?.object.get("code").?.integer);
    try std.testing.expectEqualStrings("MQTT Publish Timed Out", parsed.value.object.get("error").?.object.get("message").?.string);
}

test "internal PanelDue beep and power restart use registered daemon targets" {
    const TestServer = @import("testutil/server.zig").TestServer;
    const server = try TestServer.init(std.testing.allocator);
    defer server.stop();
    try server.startKlippyBridge();
    var req_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer req_arena.deinit();
    const a = req_arena.allocator();
    const params = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"frequency\":440,\"duration\":0.25}", .{});
    const req = (try remoteMethodRequest(server.app.alloc, "paneldue_beep", params)).?;
    runRemoteCall(server.app, req);
    var queued: [1][]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 1), try server.app.paneldue.output.get(server.io, &queued, 0));
    const beep = queued[0];
    defer server.app.alloc.free(beep);
    const response = try std.json.parseFromSliceLeaky(std.json.Value, a, beep, .{});
    try std.testing.expectEqual(@as(i64, 440), response.object.get("beep_freq").?.integer);
    try std.testing.expectEqual(@as(i64, 250), response.object.get("beep_length").?.integer);
    try server.app.core.run(server.io, powerFirmwareRestart, .{ @as(*anyopaque, server.app), a });
}

test "daemon power initial states validate services off Core and execute actions under Core" {
    const Commands = struct {
        app: *App,
        listed: bool = false,
        started: bool = false,
        fn run(raw: *anyopaque, alloc: std.mem.Allocator, argv: []const []const u8) !MachineCtx.RunCmdResult {
            const self: *@This() = @ptrCast(@alignCast(raw));
            try std.testing.expect(self.app.core.mutex.tryLock());
            self.app.core.unlock(std.testing.io);
            if (argv.len >= 2 and std.mem.eql(u8, argv[1], "list-units")) {
                self.listed = true;
                return .{ .stdout = try alloc.dupe(u8, "klipper.service loaded active running\n"), .stderr = &.{} };
            }
            if (argv.len >= 2 and std.mem.eql(u8, argv[1], "show")) return .{ .stdout = try alloc.dupe(u8, "active\nrunning\n"), .stderr = &.{} };
            if (argv.len >= 3 and std.mem.eql(u8, argv[1], "start") and std.mem.eql(u8, argv[argv.len - 1], "klipper")) self.started = true;
            return .{ .stdout = &.{}, .stderr = &.{} };
        }
    };
    const aio = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var instance = try testApp(std.testing.allocator, aio, &tmp);
    defer instance.deinit(aio);
    instance.bindFeather();
    instance.machine_ctx.no_proc_stat_timer = true;
    instance.machine_ctx.core = instance.core;
    try instance.machine_ctx.setIo(aio);
    instance.power_ctx.core = instance.core;
    instance.power_ctx.setIo(aio);
    var commands: Commands = .{ .app = &instance };
    instance.setMachineRunCmdFn(Commands.run, &commands);
    try instance.power_ctx.addDevice(.{ .name = "psu", .type_str = "gpio", .state = "off", .initial_state = "on", .bound_services = "klipper" });
    var req_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer req_arena.deinit();
    try instance.power_ctx.validateBoundServices(req_arena.allocator());
    try std.testing.expect(commands.listed);
    instance.core.run(aio, PowerCtx.applyInitialStates, .{instance.power_ctx});
    try std.testing.expectEqualStrings("on", instance.power_ctx.findDevice("psu").?.state);
    try std.testing.expect(commands.started);
    try std.testing.expectError(error.KlippyDisconnected, instance.core.run(aio, powerFirmwareRestart, .{ @as(*anyopaque, &instance), req_arena.allocator() }));
}

test "App teardown cancels remote calls while PanelDue queues are still alive" {
    const Pending = struct {
        app: *App,
        io: std.Io,
        entered: std.Io.Event = .unset,
        never: std.Io.Event = .unset,
        cancelled: bool = false,
        output_open: bool = false,
        fn run(raw: *anyopaque, params: std.json.Value, _: std.mem.Allocator) !std.json.Value {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.entered.set(self.io);
            self.never.wait(self.io) catch |err| {
                self.cancelled = true;
                const protection = self.io.swapCancelProtection(.blocked);
                defer _ = self.io.swapCancelProtection(protection);
                self.app.paneldue.beep(params) catch return err;
                self.output_open = true;
                return err;
            };
            return .null;
        }
    };
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const aio = threaded.io();
    var owned = std.heap.SafeAllocator.init(std.heap.smp_allocator, .{});
    defer std.debug.assert(owned.deinit() == 0);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var instance = try testApp(owned.allocator(), aio, &tmp);
    var alive = true;
    defer if (alive) instance.deinit(aio);
    instance.machine_ctx.no_proc_stat_timer = true;
    _ = instance.httpServer(aio);
    var pending: Pending = .{ .app = &instance, .io = aio };
    try instance.dispatcher.registerEntry("test.pending", .{ .ctx = &pending, .handler = Pending.run, .off_core = true });
    const req = try instance.alloc.dupe(u8,
        \\{"jsonrpc":"2.0","method":"test.pending","params":{"frequency":440,"duration":0.1},"id":1}
    );
    try instance.remote_calls.putAll(aio, &.{req});
    try std.testing.expect(@import("util/sleep.zig").untilStopped(aio, .fromSeconds(2), &pending.entered));
    instance.deinit(aio);
    alive = false;
    try std.testing.expect(pending.cancelled);
    try std.testing.expect(pending.output_open);
}

test "fuzz daemon Klippy fanout and internal method validation remain bounded" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) !void {
            const aio = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var instance = try testApp(std.testing.allocator, aio, &tmp);
            defer instance.deinit(aio);
            instance.bindFeather();
            instance.button_ctx.io = aio;
            var req_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer req_arena.deinit();
            const a = req_arena.allocator();
            var data: [128]u8 = undefined;
            smith.bytesWithHash(&data, 0);
            var values: std.json.Array = .init(a);
            try values.append(.{ .string = &data });
            try values.append(.{ .integer = data[0] });
            const states = std.enums.values(klippy_connection_component.State);
            const state = states[data[1] % states.len];
            try instance.power_ctx.addDevice(.{ .name = "psu", .type_str = "gpio", .state = "off", .on_when_job_queued = data[2] & 1 != 0 });
            instance.core.run(aio, onKlippyState, .{ @as(*anyopaque, &instance), aio, state });
            instance.core.run(aio, onJobQueued, .{@as(*anyopaque, &instance)});
            instance.core.run(aio, onKlippyGcode, .{ @as(*anyopaque, &instance), aio, std.json.Value{ .array = values } });
            instance.core.run(aio, onKlippyStatus, .{ @as(*anyopaque, &instance), aio, std.json.Value.null, std.json.Value.null });
            _ = instance.core.run(aio, buttonCallMethod, .{ @as(*anyopaque, &instance), data[0..16], std.json.Value{ .object = .empty }, a }) catch |err| switch (err) {
                error.NotFound => {},
                else => return err,
            };
            try std.testing.expectEqual(state == .ready, instance.analysis_ctx.klippy_ready.load(.acquire));
            try std.testing.expectEqual(data[2] & 1 != 0, instance.power_ctx.findDevice("psu").?.queued_on);
        }
    }.run, .{});
}

test "stalled handshake reports startup until HTTP proxy requests are available" {
    const klippy_frame = @import("components/klippy_frame.zig");
    const TestServer = @import("testutil/server.zig").TestServer;
    const Peer = struct {
        listener: std.Io.net.Server,
        stalled: std.Io.Event = .unset,
        resume_handshake: std.Io.Event = .unset,
        proxy_seen: std.Io.Event = .unset,

        fn run(self: *@This(), io: std.Io) !void {
            const stream = try self.listener.accept(io);
            defer stream.close(io);
            var deadline: @import("util/socket_deadline.zig").SocketDeadline = .{ .base_io = io, .timeout = .{ .deadline = .fromNow(io, .{ .raw = .fromSeconds(10), .clock = .awake }) } };
            var rbuf: [4096]u8 = undefined;
            var reader = stream.reader(deadline.io(), &rbuf);
            var writer = stream.writer(deadline.io(), &.{});
            var stalled = false;
            for (0..100) |_| {
                const payload = try klippy_frame.read(std.heap.smp_allocator, &reader.interface);
                defer std.heap.smp_allocator.free(payload);
                const parsed = try std.json.parseFromSlice(std.json.Value, std.heap.smp_allocator, payload, .{});
                defer parsed.deinit();
                const method = parsed.value.object.get("method").?.string;
                const id = parsed.value.object.get("id").?.string;
                if (std.mem.eql(u8, method, "gcode/subscribe_output")) {
                    self.stalled.set(io);
                    try self.resume_handshake.waitTimeout(io, .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } });
                    stalled = true;
                }
                if (stalled and std.mem.eql(u8, method, "objects/query")) self.proxy_seen.set(io);
                const result: []const u8 = if (std.mem.eql(u8, method, "info"))
                    "{\"state\":\"ready\"}"
                else if (std.mem.eql(u8, method, "objects/query"))
                    "{\"eventtime\":1,\"status\":{\"webhooks\":{\"state\":\"ready\"}}}"
                else
                    "{}";
                var response: [256]u8 = undefined;
                try klippy_frame.write(&writer.interface, try std.mem.print(&response, "{{\"id\":\"{s}\",\"result\":{s}}}", .{ id, result }));
                try writer.interface.flush();
            }
            return error.TooManyRequests;
        }
    };
    const server = try TestServer.init(std.testing.allocator);
    defer server.stop();
    const io = server.io;
    var socket_buf: [128]u8 = undefined;
    const path = try @import("testutil/tmp_path.zig").path(&socket_buf, &server.tmp, "stalled.sock");
    var peer: Peer = .{ .listener = try (try std.Io.net.UnixAddress.init(path)).listen(io, .{}) };
    defer peer.listener.deinit(io);
    var peer_task = try io.concurrent(Peer.run, .{ &peer, io });
    defer _ = peer_task.cancel(io) catch {};
    const ctx = server.app.klippy_ctx;
    ctx.uds_path = path;
    try ctx.start();
    defer ctx.stop(io);
    try peer.stalled.waitTimeout(io, .{ .duration = .{ .raw = .fromSeconds(2), .clock = .awake } });
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const initial = try std.json.parseFromSliceLeaky(std.json.Value, a, try server.get(a, "/server/info"), .{});
    try std.testing.expectEqual(klippy_connection_component.State.ready, ctx.state);
    try std.testing.expect(initial.object.get("result").?.object.get("klippy_connected").?.bool);
    try std.testing.expectEqualStrings("startup", initial.object.get("result").?.object.get("klippy_state").?.string);
    const unavailable = try std.json.parseFromSliceLeaky(std.json.Value, a, try server.get(a, "/printer/objects/query?webhooks"), .{});
    try std.testing.expectEqual(@as(i64, 503), unavailable.object.get("error").?.object.get("code").?.integer);
    peer.resume_handshake.set(io);
    var ready = false;
    for (0..200) |_| {
        const info = try std.json.parseFromSliceLeaky(std.json.Value, a, try server.get(a, "/server/info"), .{});
        if (std.mem.eql(u8, info.object.get("result").?.object.get("klippy_state").?.string, "ready")) {
            ready = true;
            try std.testing.expect(ctx.isConnected());
            break;
        }
        try io.sleep(.fromMilliseconds(5), .awake);
    }
    try std.testing.expect(ready);
    const available = try std.json.parseFromSliceLeaky(std.json.Value, a, try server.get(a, "/printer/objects/query?webhooks"), .{});
    try std.testing.expectEqualStrings("ready", available.object.get("result").?.object.get("status").?.object.get("webhooks").?.object.get("state").?.string);
    try std.testing.expect(peer.proxy_seen.isSet());
}
