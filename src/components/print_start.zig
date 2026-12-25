//! Shared print-start entry point: send the profile-selected print macro
//! (`PrintConfig.script`) to Klippy as `gcode/script`.
//!
//! Split out of `printer.zig` so `file_manager`'s start-or-queue and
//! `printer`'s print/start handler share one implementation without
//! importing each other, and kept out of `print_config.zig` (a leaf type
//! module `job_queue` depends on) because it needs a live KlippyCtx:
//! `print_start -> klippy_connection + print_config`, no cycle back.

const std = @import("std");
const KlippyCtx = @import("klippy_connection.zig").KlippyCtx;
const PrintConfig = @import("print_config.zig").PrintConfig;

/// Profile-selected print macro with a leading slash stripped and quotes escaped.
/// `user` started it, for the history; null when not known.
/// Core held; the Klippy request releases it while waiting.
pub fn startPrint(k: *KlippyCtx, client: std.json.Value, user: ?[]const u8, filename: []const u8, alloc: std.mem.Allocator, config: PrintConfig) anyerror!std.json.Value {
    if (!k.isConnected()) return error.KlippyDisconnected;
    if (filename.len == 0) return error.InvalidParams;
    // The upload and a following printer.print.start both arrive here. The
    // second one is the archive name or the extracted name of a start that
    // just opened the virtual SD card. It is already printing.
    if (k.repeatPrint(filename)) return .{ .string = "ok" };
    const script = try config.script(alloc, filename);
    var params_obj: std.json.ObjectMap = .empty;
    try params_obj.put(alloc, "script", .{ .string = script });
    const result = try k.requestFor(client, k.bus.core, "gcode/script", .{ .object = params_obj }, alloc);
    k.notePrint(filename);
    if (k.history) |history| history.setJobUser(user);
    return result;
}

test "fuzz startPrint: disconnected Klippy rejects any filename" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) !void {
            var buf: [128]u8 = undefined;
            smith.bytesWithHash(&buf, 0);
            const alloc = std.testing.allocator;
            var core = @import("../server/core.zig").Core.init();
            var conns = @import("../server/connections.zig").Connections.init(alloc, &core);
            defer conns.deinit(std.testing.io);
            var bus = @import("../server/notify.zig").NotifyBus.init(&core, &conns);
            var ctx = try KlippyCtx.init(alloc, &bus);
            defer ctx.deinit();
            _ = startPrint(&ctx, .null, null, buf[0..64], alloc, .{}) catch |err| {
                try std.testing.expect(err == error.KlippyDisconnected or err == error.InvalidParams);
            };
        }
    }.run, .{});
}
