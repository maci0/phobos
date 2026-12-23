//! Forge-X Feather update adapter.
//!
//! Mirrors `forge-x` `feather_updates.py`: a bounded snapshot of one
//! `[update_manager <key>]` source, plus status/update/reset decisions.
//! Update and reset refuse unless the printer is idle. They do not reboot
//! the host. Reset runs `git reset --hard HEAD` and `git clean -fd` only
//! through the injectable command runner. Update runs `machine.update.client`
//! through that same runner. Tests install a recorder, so neither path
//! spawns git on the machine running the tests.

const std = @import("std");
const update_manager = @import("update_manager.zig");
const max_progress_bytes = 160;
const max_failure_bytes = 32768;
const max_conflict_paths = 64;

pub const CmdFn = *const fn (*anyopaque, std.mem.Allocator, []const []const u8) anyerror!void;
pub const KlippySendFn = *const fn (*anyopaque, std.mem.Allocator, []const u8, std.json.Value) anyerror!void;

/// Remote methods Forge-X registers with Klippy.
pub const remote_methods = [_][]const u8{
    "feather_request_forge_x_update_status",
    "feather_start_forge_x_update",
    "feather_reset_forge_x_update",
};

pub const FeatherCtx = struct {
    operation_mutex: std.Io.Mutex = .init,
    active_token: ?i64 = null,
    update_key: []const u8 = "forge-x",
    enabled: bool = false,
    updates: ?*update_manager.UpdateCtx = null,
    /// Returns true only when Klippy is ready and no job is active.
    /// Null means "not idle", so an update is refused.
    idle: ?*const fn (*anyopaque) bool = null,
    idle_ctx: ?*anyopaque = null,
    /// Runs git / client-update commands. Tests install a recorder. A null
    /// runner refuses the operation instead of spawning a host process.
    cmd: ?CmdFn = null,
    cmd_ctx: ?*anyopaque = null,
    /// Sends `feather/update_status` and `feather/update_progress` to Klippy.
    klippy_send: ?KlippySendFn = null,
    klippy_send_ctx: ?*anyopaque = null,

    pub fn printerIdle(self: *const FeatherCtx) bool {
        const pred = self.idle orelse return false;
        const ctx = self.idle_ctx orelse return false;
        return pred(ctx);
    }

    pub fn progress(self: *FeatherCtx, alloc: std.mem.Allocator, value: std.json.Value) !void {
        const updates = self.updates orelse return;
        self.operation_mutex.lockUncancelable(updates.clock_io);
        const token = self.active_token;
        self.operation_mutex.unlock(updates.clock_io);
        if (token == null or value != .object) return;
        if (!std.mem.eql(u8, jsonStr(value.object, "application"), self.update_key)) return;
        if (value.object.get("complete")) |complete| if (complete == .bool and complete.bool) return;
        const raw = jsonStr(value.object, "message");
        if (raw.len == 0) return;
        var buffer: [max_progress_bytes]u8 = undefined;
        const message = progressText(&buffer, raw);
        const restarting = std.mem.find(u8, message, "Restarting service forge-x") != null or std.mem.find(u8, message, "restarting service forge-x") != null;
        sendProgress(self, alloc, try progressState(alloc, token.?, if (restarting) "restarting" else "progress", if (restarting) "RESTARTING PRINTER..." else message));
    }
};

fn progressText(buffer: []u8, raw: []const u8) []const u8 {
    var tokens = std.mem.tokenizeAny(u8, raw, " \r\n\t");
    var length: usize = 0;
    while (tokens.next()) |word| {
        if (length == buffer.len) break;
        if (length != 0) {
            buffer[length] = ' ';
            length += 1;
            if (length == buffer.len) break;
        }
        const count = @min(word.len, buffer.len - length);
        // Replace invalid bytes in place (one '?' per bad byte) before
        // copying, so valid text after a bad byte survives instead of the
        // whole tail being dropped by the validity trim below. A cut
        // multi-byte sequence at the buffer limit is then trimmed back.
        @memcpy(buffer[length..][0..count], word[0..count]);
        var i = length;
        while (i < length + count) {
            const seq_len = std.unicode.utf8ByteSequenceLength(buffer[i]) catch 1;
            if (i + seq_len <= length + count and std.unicode.utf8ValidateSlice(buffer[i .. i + seq_len])) {
                i += seq_len;
            } else {
                buffer[i] = '?';
                i += 1;
            }
        }
        length += count;
    }
    while (length != 0 and !std.unicode.utf8ValidateSlice(buffer[0..length])) length -= 1;
    return buffer[0..length];
}

fn versionOf(value: std.json.Value) ?[]const u8 {
    if (value != .string) return null;
    const s = std.mem.trim(u8, value.string, " \t\r\n");
    if (s.len == 0 or std.mem.eql(u8, s, "?")) return null;
    return s;
}

/// `forge_x_update_snapshot`. `info` is one `version_info` entry.
pub fn forgeXUpdateSnapshot(alloc: std.mem.Allocator, info: std.json.Value) !std.json.Value {
    if (info != .object) return error.InvalidStatus;
    const o = info.object;
    const installed = versionOf(o.get("version") orelse .null) orelse return error.InvalidStatus;
    const remote = versionOf(o.get("remote_version") orelse .null) orelse return error.InvalidStatus;
    const behind_v = o.get("commits_behind_count") orelse std.json.Value{ .integer = 0 };
    const behind: i64 = switch (behind_v) {
        .integer => |n| @max(n, 0),
        else => return error.InvalidStatus,
    };
    const current_rev = if (o.get("current_hash")) |v| versionOf(v) else null;
    const remote_rev = if (o.get("remote_hash")) |v| versionOf(v) else null;
    const valid = if (o.get("is_valid")) |v| v == .bool and v.bool else false;
    const corrupt = if (o.get("corrupt")) |v| v == .bool and v.bool else false;
    const dirty = if (o.get("is_dirty")) |v| v == .bool and v.bool else false;
    const available = valid and !corrupt and !dirty and !std.mem.eql(u8, installed, remote) and behind > 0 and current_rev != null and remote_rev != null and !std.mem.eql(u8, current_rev.?, remote_rev.?);

    var changes: std.json.Array = .init(alloc);
    if (o.get("commits_behind")) |commits| {
        if (commits == .array) {
            for (commits.array.items, 0..) |commit, i| {
                if (i >= 24) break;
                if (commit != .object) continue;
                const subject = commit.object.get("subject") orelse continue;
                if (subject != .string) continue;
                const trimmed = std.mem.trim(u8, subject.string, " \t\r\n");
                if (trimmed.len == 0) continue;
                var n = @min(trimmed.len, 160);
                while (!std.unicode.utf8ValidateSlice(trimmed[0..n])) n -= 1;
                try changes.append(.{ .string = try alloc.dupe(u8, trimmed[0..n]) });
            }
        }
    }

    var out: std.json.ObjectMap = .empty;
    try out.put(alloc, "available", .{ .bool = available });
    try out.put(alloc, "installed_version", .{ .string = try alloc.dupe(u8, installed) });
    try out.put(alloc, "available_version", .{ .string = try alloc.dupe(u8, remote) });
    try out.put(alloc, "available_revision", .{ .string = try alloc.dupe(u8, remote_rev orelse "") });
    try out.put(alloc, "changes", .{ .array = changes });
    try out.put(alloc, "changes_total", .{ .integer = behind });
    return .{ .object = out };
}

fn sourceInfo(status: std.json.Value, key: []const u8) ?std.json.Value {
    if (status != .object) return null;
    const versions = status.object.get("version_info") orelse return null;
    if (versions != .object) return null;
    return versions.object.get(key);
}

/// Forge-X snapshot without a `git fetch`. `token` is Feather's
/// request id. On failure `error` is set and the snapshot keys are absent.
pub fn statusResponse(self: *FeatherCtx, alloc: std.mem.Allocator, token: i64) !std.json.Value {
    const status = if (self.updates) |updates| update_manager.handleStatus(updates, .null, alloc) catch null else null;
    return snapshotResponse(self, alloc, token, status);
}

/// `statusResponse` from an update manager status payload. Null means there is
/// none.
fn snapshotResponse(self: *FeatherCtx, alloc: std.mem.Allocator, token: i64, payload: ?std.json.Value) !std.json.Value {
    var obj: std.json.ObjectMap = .empty;
    try obj.put(alloc, "token", .{ .integer = token });
    try obj.put(alloc, "error", .{ .string = "" });
    const status = payload orelse {
        try obj.put(alloc, "error", .{ .string = "Moonraker update status is unavailable" });
        return .{ .object = obj };
    };
    const info = sourceInfo(status, self.update_key) orelse {
        const msg = try alloc.print("Configured update source is unavailable: {s}", .{self.update_key});
        try obj.put(alloc, "error", .{ .string = msg });
        return .{ .object = obj };
    };
    const snap = forgeXUpdateSnapshot(alloc, info) catch |err| {
        try obj.put(alloc, "error", .{ .string = @errorName(err) });
        return .{ .object = obj };
    };
    if (snap == .object) {
        var it = snap.object.iterator();
        while (it.next()) |e| try obj.put(alloc, e.key_ptr.*, e.value_ptr.*);
    }
    return .{ .object = obj };
}

fn failState(alloc: std.mem.Allocator, token: i64, message: []const u8) !std.json.Value {
    return progressState(alloc, token, "failed", message);
}

fn sendProgress(self: *FeatherCtx, alloc: std.mem.Allocator, payload: std.json.Value) void {
    const send = self.klippy_send orelse return;
    const ctx = self.klippy_send_ctx orelse return;
    send(ctx, alloc, "feather/update_progress", payload) catch |err| std.log.warn("feather update_progress post failed: {s}", .{@errorName(err)});
}

fn runCmd(self: *FeatherCtx, alloc: std.mem.Allocator, argv: []const []const u8) !void {
    const cmd = self.cmd orelse return error.NoCommandRunner;
    const ctx = self.cmd_ctx orelse return error.NoCommandRunner;
    try cmd(ctx, alloc, argv);
}

/// Refuses unless the printer is idle and the offered version still matches.
/// On a match, the command runner performs `machine.update.client` (the
/// daemon calls `handleUpdateClient`; a test recorder only records the argv).
/// No runner means failure. Never reboots the host.
pub fn updateResponse(self: *FeatherCtx, alloc: std.mem.Allocator, expected_version: []const u8, expected_revision: []const u8, token: i64) !std.json.Value {
    if (!self.printerIdle()) return failState(alloc, token, "Printer is not safely idle");
    if (expected_version.len == 0 or expected_revision.len == 0 or std.mem.eql(u8, expected_version, "?")) {
        return failState(alloc, token, "Invalid update offer; check again");
    }
    const status = statusResponse(self, alloc, token) catch return failState(alloc, token, "InvalidStatus");
    if (status != .object) return failState(alloc, token, "InvalidStatus");
    const err = status.object.get("error") orelse return failState(alloc, token, "InvalidStatus");
    if (err != .string or err.string.len != 0) return failState(alloc, token, if (err == .string) err.string else "InvalidStatus");
    const available = status.object.get("available") orelse return failState(alloc, token, "Available update changed; check again");
    const ver = status.object.get("available_version") orelse .null;
    const rev = status.object.get("available_revision") orelse .null;
    const offer_ok = available == .bool and available.bool and ver == .string and rev == .string and std.mem.eql(u8, ver.string, expected_version) and std.mem.eql(u8, rev.string, expected_revision);
    if (!offer_ok) return failState(alloc, token, "Available update changed; check again");
    if (!self.printerIdle()) return failState(alloc, token, "Printer is not safely idle");

    const updates = self.updates orelse return failState(alloc, token, "Moonraker update status is unavailable");
    self.operation_mutex.lockUncancelable(updates.clock_io);
    if (self.active_token != null) {
        self.operation_mutex.unlock(updates.clock_io);
        return failState(alloc, token, "Another update is already in progress");
    }
    self.active_token = token;
    self.operation_mutex.unlock(updates.clock_io);
    defer {
        self.operation_mutex.lockUncancelable(updates.clock_io);
        self.active_token = null;
        self.operation_mutex.unlock(updates.clock_io);
    }
    const accepted = try progressState(alloc, token, "accepted", "PREPARING FORGE-X UPDATE...");
    sendProgress(self, alloc, accepted);
    runCmd(self, alloc, &.{ "machine.update.client", self.update_key }) catch |cmd_err| {
        const msg: []const u8 = if (cmd_err == error.UpdateFailed) "machine.update.client failed" else "Cannot update, no command runner";
        const detail = try updates.copyGitFailure(alloc);
        defer if (detail) |bytes| alloc.free(bytes);
        return failureState(alloc, token, detail orelse msg);
    };
    return progressState(alloc, token, "complete", "UPDATE COMPLETE. RESTARTING PRINTER...");
}

/// Refuses unless the printer is idle. A reset reports complete only after
/// the runner has executed `git reset --hard HEAD` and `git clean -fd`.
pub fn resetResponse(self: *FeatherCtx, alloc: std.mem.Allocator, token: i64) !std.json.Value {
    if (!self.printerIdle()) return failState(alloc, token, "Printer is not safely idle");
    const updates = self.updates orelse return failState(alloc, token, "Moonraker update status is unavailable");
    updates.beginMutation() catch return failState(alloc, token, "Moonraker update manager is busy");
    defer updates.endMutation();
    try updates.commands.lock(updates.clock_io);
    defer updates.commands.unlock(updates.clock_io);
    if (updates.isPrinting()) return failState(alloc, token, "Printer is not safely idle");
    runCmd(self, alloc, &.{ "git", "reset", "--hard", "HEAD" }) catch {
        return failState(alloc, token, "git reset failed");
    };
    runCmd(self, alloc, &.{ "git", "clean", "-fd" }) catch {
        return failState(alloc, token, "git clean failed");
    };
    return progressState(alloc, token, "reset_complete", "FORGE-X RESET COMPLETE");
}

fn progressState(alloc: std.mem.Allocator, token: i64, state: []const u8, message: []const u8) !std.json.Value {
    var obj: std.json.ObjectMap = .empty;
    try obj.put(alloc, "token", .{ .integer = token });
    try obj.put(alloc, "state", .{ .string = state });
    try obj.put(alloc, "message", .{ .string = message });
    return .{ .object = obj };
}

fn jsonStr(obj: std.json.ObjectMap, key: []const u8) []const u8 {
    const v = obj.get(key) orelse return "";
    return if (v == .string) v.string else "";
}

/// Klippy remote-method entry. `dispatchFrame` routes an id-less
/// `call_remote_method` payload here. Replies are `feather/update_status`
/// or `feather/update_progress`.
pub fn onKlippyMethod(ctx: *anyopaque, alloc: std.mem.Allocator, method: []const u8, params: std.json.Value) anyerror!void {
    const self: *FeatherCtx = @ptrCast(@alignCast(ctx));
    if (!self.enabled) return;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const obj = if (params == .object) params.object else null;
    const requested: std.json.Value = if (obj) |o| o.get("token") orelse .null else .null;
    const token = if (requested == .integer) requested.integer else 0;
    if (std.mem.eql(u8, method, "feather_request_forge_x_update_status")) {
        const payload = try freshStatus(self, a, token);
        const send = self.klippy_send orelse return;
        const sctx = self.klippy_send_ctx orelse return;
        try send(sctx, a, "feather/update_status", payload);
        return;
    }
    if (std.mem.eql(u8, method, "feather_start_forge_x_update")) {
        const ver = if (obj) |o| jsonStr(o, "expected_version") else "";
        const rev = if (obj) |o| jsonStr(o, "expected_revision") else "";
        const payload = try updateResponse(self, a, ver, rev, token);
        sendProgress(self, a, payload);
        return;
    }
    if (std.mem.eql(u8, method, "feather_reset_forge_x_update")) {
        const payload = try resetResponse(self, a, token);
        sendProgress(self, a, payload);
        return;
    }
}

pub fn freshStatus(self: *FeatherCtx, alloc: std.mem.Allocator, token: i64) !std.json.Value {
    const updates = self.updates orelse return statusResponse(self, alloc, token);
    var params: std.json.ObjectMap = .empty;
    try params.put(alloc, "name", .{ .string = self.update_key });
    const status = update_manager.handleRefresh(updates, .{ .object = params }, alloc) catch |err| {
        var response: std.json.ObjectMap = .empty;
        try response.put(alloc, "token", .{ .integer = token });
        try response.put(alloc, "error", .{ .string = @errorName(err) });
        return .{ .object = response };
    };
    return snapshotResponse(self, alloc, token, status);
}

fn failureState(alloc: std.mem.Allocator, token: i64, message: []const u8) !std.json.Value {
    var scratch = std.heap.ArenaAllocator.init(alloc);
    defer scratch.deinit();
    const a = scratch.allocator();
    var buffer: [max_progress_bytes]u8 = undefined;
    var result = try failState(alloc, token, try alloc.dupe(u8, progressText(&buffer, message)));
    var conflicts: std.json.Array = .init(alloc);
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    var kind: ?[]const u8 = null;
    var lines = std.mem.splitScalar(u8, message[0..@min(message.len, max_failure_bytes)], '\n');
    while (lines.next()) |line| {
        const value = std.mem.trim(u8, line, " \t\r");
        if (std.mem.find(u8, value, "The following untracked working tree files would be overwritten by merge:") != null) {
            kind = "UNTRACKED";
            continue;
        }
        if (std.mem.find(u8, value, "Your local changes to the following files would be overwritten by merge:") != null) {
            kind = "MODIFIED";
            continue;
        }
        if (value.len == 0 or std.mem.startsWith(u8, value, "Please ") or std.mem.eql(u8, value, "Aborting") or std.mem.startsWith(u8, value, "error:")) {
            kind = null;
            continue;
        }
        const label = kind orelse continue;
        var length = @min(value.len, max_progress_bytes);
        while (length != 0 and !std.unicode.utf8ValidateSlice(value[0..length])) length -= 1;
        if (length == 0) continue;
        const path = try a.print("{s}: {s}", .{ label, value[0..length] });
        const entry = try seen.getOrPut(a, path);
        if (!entry.found_existing and conflicts.items.len < max_conflict_paths) try conflicts.append(.{ .string = try alloc.dupe(u8, path) });
    }
    try result.object.put(alloc, "recovery_required", .{ .bool = seen.count() != 0 });
    try result.object.put(alloc, "conflicting_files", .{ .array = conflicts });
    try result.object.put(alloc, "conflicts_total", .{ .integer = @intCast(seen.count()) });
    return result;
}

test "Feather failure reports bounded deduplicated conflict paths" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const value = try failureState(
        arena_state.allocator(),
        42,
        "Your local changes to the following files would be overwritten by merge:\n" ++
            "  printer.cfg\n  printer.cfg\nPlease commit your changes\nAborting\n",
    );
    try std.testing.expect(value.object.get("recovery_required").?.bool);
    try std.testing.expectEqual(@as(i64, 1), value.object.get("conflicts_total").?.integer);
    try std.testing.expectEqualStrings("MODIFIED: printer.cfg", value.object.get("conflicting_files").?.array.items[0].string);
    try std.testing.expectEqual(@as(i64, 42), value.object.get("token").?.integer);
}

test "progressText: invalid byte becomes a marker without dropping the valid tail" {
    var buffer: [max_progress_bytes]u8 = undefined;
    try std.testing.expectEqualStrings("a?b caf\u{e9}", progressText(&buffer, "a\xffb caf\u{e9}"));
    try std.testing.expectEqualStrings("caf\u{e9}", progressText(&buffer, "caf\u{e9}"));
}

test "Feather forwards intermediate progress only for the active source and token" {
    const ProgressRecorder = struct {
        count: usize = 0,
        fn send(raw: *anyopaque, _: std.mem.Allocator, method: []const u8, value: std.json.Value) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            try std.testing.expectEqualStrings("feather/update_progress", method);
            try std.testing.expectEqual(@as(i64, 7), value.object.get("token").?.integer);
            try std.testing.expectEqualStrings("restarting", value.object.get("state").?.string);
            try std.testing.expectEqualStrings("RESTARTING PRINTER...", value.object.get("message").?.string);
            self.count += 1;
        }
    };
    var updates: update_manager.UpdateCtx = .{ .gpa = std.testing.allocator, .clock_io = std.testing.io, .bus = null, .sources = &.{.{ .name = "forge-x", .type = .git_repo }} };
    defer updates.deinit();
    var recorder: ProgressRecorder = .{};
    var self: FeatherCtx = .{ .updates = &updates, .active_token = 7, .klippy_send = ProgressRecorder.send, .klippy_send_ctx = &recorder };
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const value = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"application\":\"forge-x\",\"message\":\"Restarting service forge-x\",\"complete\":false}", .{});
    try self.progress(a, value);
    self.active_token = null;
    try self.progress(a, value);
    try std.testing.expectEqual(@as(usize, 1), recorder.count);
    self.active_token = 7;
    const busy = struct {
        fn yes(_: *anyopaque) bool {
            return true;
        }
    };
    updates.printing_check = busy.yes;
    updates.printing_ctx = &recorder;
    const failed = try freshStatus(&self, a, 8);
    try std.testing.expectEqualStrings("UpdateBusy", failed.object.get("error").?.string);
}

test "onKlippyMethod: disabled FeatherCtx drops calls" {
    var rec = Recorder{ .cmds = .empty, .methods = .empty, .states = .empty, .alloc = std.testing.allocator };
    defer {
        for (rec.cmds.items) |s| std.testing.allocator.free(s);
        rec.cmds.deinit(std.testing.allocator);
        for (rec.methods.items) |s| std.testing.allocator.free(s);
        rec.methods.deinit(std.testing.allocator);
        for (rec.states.items) |s| std.testing.allocator.free(s);
        rec.states.deinit(std.testing.allocator);
    }
    var feather = FeatherCtx{ .idle_ctx = &rec, .cmd = Recorder.cmd, .cmd_ctx = &rec, .klippy_send = Recorder.send, .klippy_send_ctx = &rec };
    try onKlippyMethod(&feather, std.testing.allocator, "feather_reset_forge_x_update", .{ .object = .empty });
    try std.testing.expectEqual(@as(usize, 0), rec.cmds.items.len);
    try std.testing.expectEqual(@as(usize, 0), rec.methods.items.len);
}

test "fuzz Feather failure text remains bounded" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) !void {
            var bytes: [512]u8 = undefined;
            smith.bytesWithHash(&bytes, 0);
            var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer arena_state.deinit();
            const value = try failureState(arena_state.allocator(), 1, &bytes);
            try std.testing.expect(value.object.get("message").?.string.len <= 160);
            try std.testing.expect(value.object.get("conflicting_files").?.array.items.len <= 64);
            const input = try arena_state.allocator().print("Your local changes to the following files would be overwritten by merge:\n{s}\n", .{bytes});
            const paths = try failureState(arena_state.allocator(), 2, input);
            for (paths.object.get("conflicting_files").?.array.items) |path|
                try std.testing.expect(std.unicode.utf8ValidateSlice(path.string));
        }
    }.run, .{});
}

test "forgeXUpdateSnapshot: available only when versions and revisions differ" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var info: std.json.ObjectMap = .empty;
    try info.put(arena, "version", .{ .string = "1.4.2" });
    try info.put(arena, "remote_version", .{ .string = "1.4.3" });
    try info.put(arena, "commits_behind_count", .{ .integer = 2 });
    try info.put(arena, "current_hash", .{ .string = "aaa" });
    try info.put(arena, "remote_hash", .{ .string = "bbb" });
    try info.put(arena, "is_valid", .{ .bool = true });
    try info.put(arena, "corrupt", .{ .bool = false });
    try info.put(arena, "is_dirty", .{ .bool = false });
    var commits: std.json.Array = .init(arena);
    var one: std.json.ObjectMap = .empty;
    try one.put(arena, "subject", .{ .string = "fix heater" });
    try commits.append(.{ .object = one });
    try info.put(arena, "commits_behind", .{ .array = commits });

    const snap = try forgeXUpdateSnapshot(arena, .{ .object = info });
    try std.testing.expect(snap.object.get("available").?.bool);
    try std.testing.expectEqualStrings("1.4.3", snap.object.get("available_version").?.string);
    try std.testing.expectEqual(@as(i64, 2), snap.object.get("changes_total").?.integer);
    try std.testing.expectEqualStrings("fix heater", snap.object.get("changes").?.array.items[0].string);

    var unicode_subject: [162]u8 = @splat('a');
    @memcpy(unicode_subject[159..], "€");
    try commits.items[0].object.put(arena, "subject", .{ .string = &unicode_subject });
    const unicode_snap = try forgeXUpdateSnapshot(arena, .{ .object = info });
    const subject = unicode_snap.object.get("changes").?.array.items[0].string;
    try std.testing.expectEqual(@as(usize, 159), subject.len);
    try std.testing.expect(std.unicode.utf8ValidateSlice(subject));

    try info.put(arena, "remote_version", .{ .string = "1.4.2" });
    const same = try forgeXUpdateSnapshot(arena, .{ .object = info });
    try std.testing.expect(!same.object.get("available").?.bool);
}

test "fuzz Feather change summaries keep valid bounded UTF8" {
    try std.testing.fuzz({}, struct {
        fn check(_: void, smith: *std.testing.Smith) !void {
            var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer arena_state.deinit();
            const alloc = arena_state.allocator();
            var bytes: [320]u8 = undefined;
            smith.bytes(&bytes);
            const size = smith.valueRangeAtMost(u16, 0, bytes.len);
            var commit: std.json.ObjectMap = .empty;
            try commit.put(alloc, "subject", .{ .string = bytes[0..size] });
            var commits: std.json.Array = .init(alloc);
            try commits.append(.{ .object = commit });
            var info: std.json.ObjectMap = .empty;
            try info.put(alloc, "version", .{ .string = "1" });
            try info.put(alloc, "remote_version", .{ .string = "2" });
            try info.put(alloc, "commits_behind", .{ .array = commits });
            const result = try forgeXUpdateSnapshot(alloc, .{ .object = info });
            for (result.object.get("changes").?.array.items) |entry| {
                try std.testing.expect(entry.string.len <= 160);
                try std.testing.expect(std.unicode.utf8ValidateSlice(entry.string));
            }
        }
    }.check, .{});
}

const Recorder = struct {
    cmds: std.ArrayList([]const u8),
    methods: std.ArrayList([]const u8),
    states: std.ArrayList([]const u8),
    alloc: std.mem.Allocator,

    fn cmd(ctx: *anyopaque, alloc: std.mem.Allocator, argv: []const []const u8) anyerror!void {
        const self: *Recorder = @ptrCast(@alignCast(ctx));
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(alloc);
        for (argv, 0..) |arg, i| {
            if (i != 0) try buf.append(alloc, ' ');
            try buf.appendSlice(alloc, arg);
        }
        try self.cmds.append(self.alloc, try self.alloc.dupe(u8, buf.items));
    }

    fn send(ctx: *anyopaque, _: std.mem.Allocator, method: []const u8, params: std.json.Value) anyerror!void {
        const self: *Recorder = @ptrCast(@alignCast(ctx));
        try self.methods.append(self.alloc, try self.alloc.dupe(u8, method));
        if (params == .object) {
            if (params.object.get("state")) |st| {
                if (st == .string) try self.states.append(self.alloc, try self.alloc.dupe(u8, st.string));
            }
        }
    }
};

fn idleYes(_: *anyopaque) bool {
    return true;
}

test "dispatchRemoteMethod: reset runs git through the runner before reset_complete" {
    const alloc = std.testing.allocator;
    var json_arena = std.heap.ArenaAllocator.init(alloc);
    defer json_arena.deinit();
    const ja = json_arena.allocator();
    var rec = Recorder{
        .cmds = .empty,
        .methods = .empty,
        .states = .empty,
        .alloc = alloc,
    };
    defer {
        for (rec.cmds.items) |s| alloc.free(s);
        rec.cmds.deinit(alloc);
        for (rec.methods.items) |s| alloc.free(s);
        rec.methods.deinit(alloc);
        for (rec.states.items) |s| alloc.free(s);
        rec.states.deinit(alloc);
    }
    var updates = update_manager.UpdateCtx{ .clock_io = std.testing.io, .gpa = alloc, .sources = &update_manager.default_sources, .bus = null, .io = null };
    defer updates.deinit();
    var feather = FeatherCtx{
        .updates = &updates,
        .idle = idleYes,
        .idle_ctx = &rec,
        .cmd = Recorder.cmd,
        .cmd_ctx = &rec,
        .enabled = true,
        .klippy_send = Recorder.send,
        .klippy_send_ctx = &rec,
    };
    const klippy = @import("klippy_connection.zig");
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    var kctx = klippy.KlippyCtx{
        .gpa = alloc,
        .bus = undefined,
        .uds_path = "/no/such/klippy.sock",
        .remote_handler = onKlippyMethod,
        .remote_handler_ctx = &feather,
    };

    var params: std.json.ObjectMap = .empty;
    try params.put(ja, "token", .{ .integer = 9 });
    var frame: std.json.ObjectMap = .empty;
    try frame.put(ja, "method", .{ .string = "feather_reset_forge_x_update" });
    try frame.put(ja, "params", .{ .object = params });
    try kctx.dispatchRemoteMethod(threaded.io(), "feather_reset_forge_x_update", .{ .object = frame });

    try std.testing.expectEqual(@as(usize, 2), rec.cmds.items.len);
    try std.testing.expectEqualStrings("git reset --hard HEAD", rec.cmds.items[0]);
    try std.testing.expectEqualStrings("git clean -fd", rec.cmds.items[1]);
    try std.testing.expectEqual(@as(usize, 1), rec.methods.items.len);
    try std.testing.expectEqualStrings("feather/update_progress", rec.methods.items[0]);
    try std.testing.expectEqualStrings("reset_complete", rec.states.items[0]);
}

test "dispatchRemoteMethod: idle refusal does not run git" {
    const alloc = std.testing.allocator;
    var json_arena = std.heap.ArenaAllocator.init(alloc);
    defer json_arena.deinit();
    const ja = json_arena.allocator();
    var rec = Recorder{ .cmds = .empty, .methods = .empty, .states = .empty, .alloc = alloc };
    defer {
        for (rec.cmds.items) |s| alloc.free(s);
        rec.cmds.deinit(alloc);
        for (rec.methods.items) |s| alloc.free(s);
        rec.methods.deinit(alloc);
        for (rec.states.items) |s| alloc.free(s);
        rec.states.deinit(alloc);
    }
    var updates = update_manager.UpdateCtx{ .clock_io = std.testing.io, .gpa = alloc, .sources = &update_manager.default_sources, .bus = null, .io = null };
    defer updates.deinit();
    var feather = FeatherCtx{
        .updates = &updates,
        .cmd = Recorder.cmd,
        .cmd_ctx = &rec,
        .enabled = true,
        .klippy_send = Recorder.send,
        .klippy_send_ctx = &rec,
    };
    const klippy = @import("klippy_connection.zig");
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    var kctx = klippy.KlippyCtx{
        .gpa = alloc,
        .bus = undefined,
        .uds_path = "/no/such/klippy.sock",
        .remote_handler = onKlippyMethod,
        .remote_handler_ctx = &feather,
    };
    var params: std.json.ObjectMap = .empty;
    try params.put(ja, "token", .{ .integer = 4 });
    var frame: std.json.ObjectMap = .empty;
    try frame.put(ja, "params", .{ .object = params });
    try kctx.dispatchRemoteMethod(threaded.io(), "feather_reset_forge_x_update", .{ .object = frame });
    try std.testing.expectEqual(@as(usize, 0), rec.cmds.items.len);
    try std.testing.expectEqualStrings("feather/update_progress", rec.methods.items[0]);
    try std.testing.expectEqualStrings("failed", rec.states.items[0]);
}

test "dispatchRemoteMethod: update calls machine.update.client before complete" {
    const alloc = std.testing.allocator;
    var json_arena = std.heap.ArenaAllocator.init(alloc);
    defer json_arena.deinit();
    const ja = json_arena.allocator();
    var rec = Recorder{ .cmds = .empty, .methods = .empty, .states = .empty, .alloc = alloc };
    defer {
        for (rec.cmds.items) |s| alloc.free(s);
        rec.cmds.deinit(alloc);
        for (rec.methods.items) |s| alloc.free(s);
        rec.methods.deinit(alloc);
        for (rec.states.items) |s| alloc.free(s);
        rec.states.deinit(alloc);
    }
    const sources = [_]update_manager.Source{.{
        .name = "forge-x",
        .type = .git_repo,
        .owner = "DrA1ex",
        .repo_name = "ff5m",
        .repo_path = "/no/such/repo",
        .branch = "1.4.2",
        .pinned_version = "1.4.2",
        .pinned_remote_version = "1.4.3",
        .pinned_hash = "aaa",
        .pinned_remote_hash = "bbb",
        .pinned_behind = 2,
        .pinned_repo_detected = true,
    }};
    var updates = update_manager.UpdateCtx{ .clock_io = std.testing.io, .gpa = alloc, .sources = &sources, .bus = null, .io = null };
    defer updates.deinit();
    var feather = FeatherCtx{
        .update_key = "forge-x",
        .updates = &updates,
        .idle = idleYes,
        .idle_ctx = &rec,
        .cmd = Recorder.cmd,
        .cmd_ctx = &rec,
        .enabled = true,
        .klippy_send = Recorder.send,
        .klippy_send_ctx = &rec,
    };
    const klippy = @import("klippy_connection.zig");
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    var kctx = klippy.KlippyCtx{
        .gpa = alloc,
        .bus = undefined,
        .uds_path = "/no/such/klippy.sock",
        .remote_handler = onKlippyMethod,
        .remote_handler_ctx = &feather,
    };
    var params: std.json.ObjectMap = .empty;
    try params.put(ja, "token", .{ .integer = 11 });
    try params.put(ja, "expected_version", .{ .string = "1.4.3" });
    try params.put(ja, "expected_revision", .{ .string = "bbb" });
    var frame: std.json.ObjectMap = .empty;
    try frame.put(ja, "params", .{ .object = params });
    try kctx.dispatchRemoteMethod(threaded.io(), "feather_start_forge_x_update", .{ .object = frame });
    try std.testing.expectEqualStrings("machine.update.client forge-x", rec.cmds.items[0]);
    try std.testing.expectEqualStrings("accepted", rec.states.items[0]);
    try std.testing.expectEqualStrings("complete", rec.states.items[rec.states.items.len - 1]);
    try std.testing.expectEqualStrings("feather/update_progress", rec.methods.items[0]);
}

test "dispatchFrame: id-less feather reset reaches onKlippyMethod" {
    const alloc = std.testing.allocator;
    var rec = Recorder{ .cmds = .empty, .methods = .empty, .states = .empty, .alloc = alloc };
    defer {
        for (rec.cmds.items) |s| alloc.free(s);
        rec.cmds.deinit(alloc);
        for (rec.methods.items) |s| alloc.free(s);
        rec.methods.deinit(alloc);
        for (rec.states.items) |s| alloc.free(s);
        rec.states.deinit(alloc);
    }
    var updates = update_manager.UpdateCtx{ .clock_io = std.testing.io, .gpa = alloc, .sources = &update_manager.default_sources, .bus = null, .io = null };
    defer updates.deinit();
    var feather = FeatherCtx{
        .updates = &updates,
        .idle = idleYes,
        .idle_ctx = &rec,
        .cmd = Recorder.cmd,
        .cmd_ctx = &rec,
        .enabled = true,
        .klippy_send = Recorder.send,
        .klippy_send_ctx = &rec,
    };
    const klippy = @import("klippy_connection.zig");
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    // dispatchFrame runs method frames under the bus's Core.
    var core = @import("../server/core.zig").Core.init();
    var conns = @import("../server/connections.zig").Connections.init(alloc, &core);
    defer conns.deinit(threaded.io());
    var bus = @import("../server/notify.zig").NotifyBus.init(&core, &conns);
    var kctx = klippy.KlippyCtx{
        .gpa = alloc,
        .bus = &bus,
        .uds_path = "/no/such/klippy.sock",
        .remote_handler = onKlippyMethod,
        .remote_handler_ctx = &feather,
    };
    // Klippy call_remote_method shape: response_template method plus params, no id.
    const payload = "{\"method\":\"feather_reset_forge_x_update\",\"params\":{\"token\":5}}";
    try kctx.dispatchFrame(threaded.io(), payload);
    try std.testing.expectEqual(@as(usize, 2), rec.cmds.items.len);
    try std.testing.expectEqualStrings("git reset --hard HEAD", rec.cmds.items[0]);
    try std.testing.expectEqualStrings("git clean -fd", rec.cmds.items[1]);
    try std.testing.expectEqualStrings("feather/update_progress", rec.methods.items[0]);
    try std.testing.expectEqualStrings("reset_complete", rec.states.items[0]);
}

test "dispatchRemoteMethod: no runner does not report reset_complete" {
    const alloc = std.testing.allocator;
    var json_arena = std.heap.ArenaAllocator.init(alloc);
    defer json_arena.deinit();
    const ja = json_arena.allocator();
    var rec = Recorder{ .cmds = .empty, .methods = .empty, .states = .empty, .alloc = alloc };
    defer {
        for (rec.methods.items) |s| alloc.free(s);
        rec.methods.deinit(alloc);
        for (rec.states.items) |s| alloc.free(s);
        rec.states.deinit(alloc);
        rec.cmds.deinit(alloc);
    }
    var updates = update_manager.UpdateCtx{ .clock_io = std.testing.io, .gpa = alloc, .sources = &update_manager.default_sources, .bus = null, .io = null };
    defer updates.deinit();
    var feather = FeatherCtx{
        .updates = &updates,
        .idle = idleYes,
        .idle_ctx = &rec,
        .enabled = true,
        .klippy_send = Recorder.send,
        .klippy_send_ctx = &rec,
    };
    const klippy = @import("klippy_connection.zig");
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    var kctx = klippy.KlippyCtx{
        .gpa = alloc,
        .bus = undefined,
        .uds_path = "/no/such/klippy.sock",
        .remote_handler = onKlippyMethod,
        .remote_handler_ctx = &feather,
    };
    var params: std.json.ObjectMap = .empty;
    try params.put(ja, "token", .{ .integer = 5 });
    var frame: std.json.ObjectMap = .empty;
    try frame.put(ja, "params", .{ .object = params });
    try kctx.dispatchRemoteMethod(threaded.io(), "feather_reset_forge_x_update", .{ .object = frame });
    try std.testing.expectEqual(@as(usize, 0), rec.cmds.items.len);
    try std.testing.expectEqualStrings("failed", rec.states.items[0]);
    try std.testing.expect(rec.states.items[0].len > 0);
    for (rec.states.items) |st| try std.testing.expect(!std.mem.eql(u8, st, "reset_complete"));
}

test "updateResponse: refuses while the printer is not idle" {
    var ctx = FeatherCtx{};
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();
    const res = try updateResponse(&ctx, alloc, "1.4.3", "bbb", 7);
    try std.testing.expectEqualStrings("failed", res.object.get("state").?.string);
    try std.testing.expectEqualStrings("Printer is not safely idle", res.object.get("message").?.string);
    const reset = try resetResponse(&ctx, alloc, 7);
    try std.testing.expectEqualStrings("failed", reset.object.get("state").?.string);
}

test "Feather reset keeps both commands inside one update operation" {
    const Runner = struct {
        updates: *update_manager.UpdateCtx,
        calls: usize = 0,
        fn run(raw: *anyopaque, _: std.mem.Allocator, _: []const []const u8) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            try std.testing.expect(self.updates.busy.load(.acquire));
            try std.testing.expect(!self.updates.commands.tryLock());
            self.calls += 1;
        }
    };
    var updates: update_manager.UpdateCtx = .{ .clock_io = std.testing.io, .gpa = std.testing.allocator, .sources = &.{}, .bus = null };
    defer updates.deinit();
    var runner: Runner = .{ .updates = &updates };
    var feather: FeatherCtx = .{ .updates = &updates, .idle = idleYes, .idle_ctx = &runner, .cmd = Runner.run, .cmd_ctx = &runner };
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const result = try resetResponse(&feather, arena_state.allocator(), 1);
    try std.testing.expectEqualStrings("reset_complete", result.object.get("state").?.string);
    try std.testing.expectEqual(@as(usize, 2), runner.calls);
    try std.testing.expect(!updates.busy.load(.acquire));
    try std.testing.expect(updates.commands.tryLock());
    updates.commands.unlock(std.testing.io);
}
