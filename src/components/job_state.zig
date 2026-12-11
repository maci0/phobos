//! JobState component — tracks Klippy print_stats and fires state-change
//! events into History and JobQueue.
//!
//! Equivalent to `vendor/moonraker/moonraker/components/job_state.py`.
//!
//! This component receives `print_stats` data from Klippy status updates,
//! detects state transitions (standby→printing→paused→resumed→complete/error/
//! cancelled), and notifies History (for live job tracking) and JobQueue
//! (for auto-advance) directly.

const std = @import("std");
const jv = @import("../json/value.zig");

// ---------------------------------------------------------------------------
// JobEvent — mirrors Moonraker common.JobEvent
// ---------------------------------------------------------------------------

pub const JobEvent = enum(u3) {
    standby = 1,
    started = 2,
    paused = 3,
    resumed = 4,
    complete = 5,
    @"error" = 6,
    cancelled = 7,

    pub fn fromString(s: []const u8) JobEvent {
        return std.meta.stringToEnum(JobEvent, s) orelse .standby;
    }

    pub fn finished(self: JobEvent) bool {
        return @backingInt(self) >= 5;
    }

    pub fn aborted(self: JobEvent) bool {
        return @backingInt(self) >= 6;
    }

    pub fn isPrinting(self: JobEvent) bool {
        return self == .started or self == .resumed;
    }
};

// ---------------------------------------------------------------------------
// JobStateCtx
// ---------------------------------------------------------------------------

pub const JobStateCtx = struct {
    gpa: std.mem.Allocator,

    /// Owned snapshot. Readers copy under `mutex` (see getLastStats); raw
    /// borrows are only safe for callers holding Core, which serializes
    /// statusUpdate with them. The leaf mutex also covers the off-Core
    /// analysis checkWritable read and the teardown handleServerExit read.
    last_print_stats: std.json.ObjectMap,
    stats_arenas: [2]std.heap.ArenaAllocator,
    active_arena: u1 = 0,
    active: std.atomic.Value(bool) = .init(false),
    last_event: JobEvent,
    /// Leaf lock for `last_print_stats`/`last_event` snapshots. Never held
    /// across history/job-queue callbacks or any other lock.
    mutex: std.Io.Mutex = .init,
    /// Threaded io for `mutex`; null in single-threaded tests (no locking).
    io: ?std.Io = null,

    /// Cross-component pointers — set by App after init.
    history: ?*@import("history.zig").HistoryCtx = null,
    job_queue: ?*@import("job_queue.zig").JobQueueCtx = null,

    pub fn init(alloc: std.mem.Allocator) JobStateCtx {
        return JobStateCtx{
            .gpa = alloc,
            .last_print_stats = .empty,
            .stats_arenas = .{ .init(alloc), .init(alloc) },
            .last_event = .standby,
        };
    }

    pub fn deinit(self: *JobStateCtx) void {
        for (&self.stats_arenas) |*arena| arena.deinit();
    }

    /// True while printing or paused; safe for background update checks.
    pub fn isActive(self: *const JobStateCtx) bool {
        return self.active.load(.acquire);
    }

    /// Type-erased adapter for components (e.g. update_manager) that hold an
    /// opaque printing-check callback rather than importing this module.
    pub fn isActiveErased(ctx: *anyopaque) bool {
        const self: *const JobStateCtx = @ptrCast(@alignCast(ctx));
        return self.isActive();
    }

    /// Called when Klippy disconnects or shuts down while a job is active.
    /// Updates internal state to error so that getLastStats() reflects the
    /// forced error. Does NOT fire a JobEvent — the caller (klippy_connection
    /// or history) is responsible for calling the appropriate history handler
    /// (handleKlippyDisconnect / handleKlippyShutdown).
    fn lock(self: *JobStateCtx) void {
        if (self.io) |io| self.mutex.lockUncancelable(io);
    }
    fn unlock(self: *JobStateCtx) void {
        if (self.io) |io| self.mutex.unlock(io);
    }

    pub fn handleDisconnect(self: *JobStateCtx) void {
        self.lock();
        defer self.unlock();
        const state_val = self.last_print_stats.get("state") orelse return;
        if (state_val != .string) return;
        const state = state_val.string;
        if (!std.mem.eql(u8, state, "printing") and !std.mem.eql(u8, state, "paused")) return;

        self.last_print_stats.getPtr("state").?.* = .{ .string = "error" };
        self.active.store(false, .release);
        self.last_event = .@"error";
    }

    /// Called when Klippy delivers a status update containing print_stats.
    /// `print_stats` must be the decoded JSON object for "print_stats".
    pub fn statusUpdate(self: *JobStateCtx, print_stats: std.json.Value) void {
        self.updateStats(print_stats, true);
    }

    /// Seed a newly connected printer without replaying past job events.
    pub fn initialize(self: *JobStateCtx, print_stats: std.json.Value) void {
        self.updateStats(print_stats, false);
    }

    fn updateStats(self: *JobStateCtx, print_stats: std.json.Value, emit_events: bool) void {
        if (print_stats != .object) return;
        const ps = print_stats.object;

        if (jv.exceedsDepth(print_stats, jv.max_value_depth)) return;
        const state_val: std.json.Value = ps.get("state") orelse self.last_print_stats.get("state") orelse .{ .string = "standby" };
        if (state_val != .string) return;
        const new_state_str = state_val.string;
        const old_state_str = if (self.last_print_stats.get("state")) |s|
            if (s == .string) s.string else "standby"
        else
            "standby";
        const prev_ps = self.last_print_stats;
        const next_arena = self.active_arena ^ 1;
        const arena = &self.stats_arenas[next_arena];
        _ = arena.reset(.retain_capacity);
        const alloc = arena.allocator();
        var new_ps = (jv.deepCopy(alloc, .{ .object = prev_ps }) catch |err| {
            std.log.warn("print_stats update dropped, previous-state copy failed: {s}", .{@errorName(err)});
            return;
        }).object;
        var it = ps.iterator();
        while (it.next()) |kv| {
            const value = jv.deepCopy(alloc, kv.value_ptr.*) catch |err| {
                std.log.warn("print_stats update dropped, field '{s}' copy failed: {s}", .{ kv.key_ptr.*, @errorName(err) });
                return;
            };
            if (new_ps.getPtr(kv.key_ptr.*)) |existing| {
                existing.* = value;
            } else {
                const key = alloc.dupe(u8, kv.key_ptr.*) catch |err| {
                    std.log.warn("print_stats update dropped, field '{s}' key copy failed: {s}", .{ kv.key_ptr.*, @errorName(err) });
                    return;
                };
                new_ps.put(alloc, key, value) catch |err| {
                    std.log.warn("print_stats update dropped, field '{s}' store failed: {s}", .{ kv.key_ptr.*, @errorName(err) });
                    return;
                };
            }
        }
        self.lock();
        self.last_print_stats = new_ps;
        self.active_arena = next_arena;
        self.active.store(std.mem.eql(u8, new_state_str, "printing") or std.mem.eql(u8, new_state_str, "paused"), .release);
        self.unlock();

        // Mirrors job_state.py _status_update, including standby events.
        if (emit_events and !std.mem.eql(u8, new_state_str, old_state_str)) {
            const event: JobEvent = if (std.mem.eql(u8, new_state_str, "printing"))
                if (checkResumed(prev_ps, new_ps)) .resumed else .started
            else blk: {
                // Send a started event prior to the detected event.
                if (checkIdle(old_state_str) and !std.mem.eql(u8, new_state_str, "standby"))
                    self.sendJobEvent(.started, prev_ps, new_ps);
                break :blk JobEvent.fromString(new_state_str);
            };
            self.sendJobEvent(event, prev_ps, new_ps);
        }
    }

    fn sendJobEvent(self: *JobStateCtx, event: JobEvent, prev_ps: std.json.ObjectMap, new_ps: std.json.ObjectMap) void {
        self.lock();
        self.last_event = event;
        self.unlock();

        // Notify History for live job tracking.
        if (self.history) |h| {
            h.onJobStateChanged(event, prev_ps, new_ps);
        }

        // Notify JobQueue for auto-advance.
        if (self.job_queue) |jq| {
            jq.onJobStateChanged(event, prev_ps, new_ps);
        }
    }

    /// Borrowed snapshot of the current stats. Only valid until the NEXT
    /// updateStats (which recycles the inactive arena) — callers that need
    /// the values beyond that must use `getLastStatsCopy` or dup under Core.
    /// Mutations (statusUpdate/handleDisconnect) run under Core, so a Core
    /// holder is safe; off-Core callers must not borrow (see analysis).
    pub fn getLastStats(self: *JobStateCtx) std.json.ObjectMap {
        return self.last_print_stats;
    }

    /// Owned copy of the current stats, safe to use after further updates.
    /// `alloc` owns the copy; free with `jv.free`.
    pub fn getLastStatsCopy(self: *JobStateCtx, alloc: std.mem.Allocator) !std.json.ObjectMap {
        self.lock();
        defer self.unlock();
        return (try jv.deepCopy(alloc, .{ .object = self.last_print_stats })).object;
    }

    pub fn getLastEvent(self: *JobStateCtx) JobEvent {
        self.lock();
        defer self.unlock();
        return self.last_event;
    }

    /// Owned copy of the loaded filename, read atomically with the active
    /// flag so a concurrent update cannot split the check from the read.
    /// Returns null when not printing/paused or unnamed.
    pub fn getLoadedFilename(self: *JobStateCtx, alloc: std.mem.Allocator) ?[]u8 {
        self.lock();
        defer self.unlock();
        if (!self.active.load(.acquire)) return null;
        const v = self.last_print_stats.get("filename") orelse return null;
        if (v != .string or v.string.len == 0) return null;
        return alloc.dupe(u8, v.string) catch null;
    }
};

// ---------------------------------------------------------------------------
// State machine helpers (package-private)
// ---------------------------------------------------------------------------

fn checkResumed(prev_ps: std.json.ObjectMap, new_ps: std.json.ObjectMap) bool {
    const prev_state = prev_ps.get("state") orelse return false;
    if (prev_state != .string) return false;
    if (!std.mem.eql(u8, prev_state.string, "paused")) return false;

    const prev_filename = prev_ps.get("filename") orelse return false;
    const new_filename = new_ps.get("filename") orelse return false;
    if (prev_filename != .string or new_filename != .string) return false;
    if (!std.mem.eql(u8, prev_filename.string, new_filename.string)) return false;

    const prev_td = prev_ps.get("total_duration") orelse return false;
    const new_td = new_ps.get("total_duration") orelse return false;
    const prev_dur: f64 = switch (prev_td) {
        .float => |f| f,
        .integer => |i| @floatFromInt(i),
        else => return false,
    };
    const new_dur: f64 = switch (new_td) {
        .float => |f| f,
        .integer => |i| @floatFromInt(i),
        else => return false,
    };
    return prev_dur < new_dur;
}

fn checkIdle(state: []const u8) bool {
    return std.mem.eql(u8, state, "standby") or
        std.mem.eql(u8, state, "complete") or
        std.mem.eql(u8, state, "cancelled") or
        std.mem.eql(u8, state, "error");
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

test "JobEvent fromString" {
    try testing.expectEqual(JobEvent.standby, JobEvent.fromString("standby"));
    try testing.expectEqual(JobEvent.started, JobEvent.fromString("started"));
    try testing.expectEqual(JobEvent.paused, JobEvent.fromString("paused"));
    try testing.expectEqual(JobEvent.resumed, JobEvent.fromString("resumed"));
    try testing.expectEqual(JobEvent.complete, JobEvent.fromString("complete"));
    try testing.expectEqual(JobEvent.@"error", JobEvent.fromString("error"));
    try testing.expectEqual(JobEvent.cancelled, JobEvent.fromString("cancelled"));
    try testing.expectEqual(JobEvent.standby, JobEvent.fromString("garbage"));
}

test "JobEvent finished" {
    try testing.expect(!JobEvent.standby.finished());
    try testing.expect(!JobEvent.started.finished());
    try testing.expect(!JobEvent.paused.finished());
    try testing.expect(!JobEvent.resumed.finished());
    try testing.expect(JobEvent.complete.finished());
    try testing.expect(JobEvent.@"error".finished());
    try testing.expect(JobEvent.cancelled.finished());
}

test "JobEvent aborted" {
    try testing.expect(!JobEvent.complete.aborted());
    try testing.expect(JobEvent.@"error".aborted());
    try testing.expect(JobEvent.cancelled.aborted());
}

test "JobEvent isPrinting" {
    try testing.expect(!JobEvent.standby.isPrinting());
    try testing.expect(JobEvent.started.isPrinting());
    try testing.expect(!JobEvent.paused.isPrinting());
    try testing.expect(JobEvent.resumed.isPrinting());
    try testing.expect(!JobEvent.complete.isPrinting());
}

test "checkIdle" {
    try testing.expect(checkIdle("standby"));
    try testing.expect(checkIdle("complete"));
    try testing.expect(checkIdle("cancelled"));
    try testing.expect(checkIdle("error"));
    try testing.expect(!checkIdle("printing"));
    try testing.expect(!checkIdle("paused"));
    try testing.expect(!checkIdle(""));
}

test "checkResumed same file longer duration" {
    var prev: std.json.ObjectMap = .empty;
    defer prev.deinit(std.heap.smp_allocator);
    try prev.put(std.heap.smp_allocator, "state", .{ .string = "paused" });
    try prev.put(std.heap.smp_allocator, "filename", .{ .string = "test.gcode" });
    try prev.put(std.heap.smp_allocator, "total_duration", .{ .float = 100.0 });

    var newm: std.json.ObjectMap = .empty;
    defer newm.deinit(std.heap.smp_allocator);
    try newm.put(std.heap.smp_allocator, "state", .{ .string = "printing" });
    try newm.put(std.heap.smp_allocator, "filename", .{ .string = "test.gcode" });
    try newm.put(std.heap.smp_allocator, "total_duration", .{ .float = 150.0 });

    try testing.expect(checkResumed(prev, newm));
}

test "checkResumed different file" {
    var prev: std.json.ObjectMap = .empty;
    defer prev.deinit(std.heap.smp_allocator);
    try prev.put(std.heap.smp_allocator, "state", .{ .string = "paused" });
    try prev.put(std.heap.smp_allocator, "filename", .{ .string = "test.gcode" });

    var newm: std.json.ObjectMap = .empty;
    defer newm.deinit(std.heap.smp_allocator);
    try newm.put(std.heap.smp_allocator, "state", .{ .string = "printing" });
    try newm.put(std.heap.smp_allocator, "filename", .{ .string = "other.gcode" });

    try testing.expect(!checkResumed(prev, newm));
}

test "checkResumed not paused" {
    var prev: std.json.ObjectMap = .empty;
    defer prev.deinit(std.heap.smp_allocator);
    try prev.put(std.heap.smp_allocator, "state", .{ .string = "standby" });

    var newm: std.json.ObjectMap = .empty;
    defer newm.deinit(std.heap.smp_allocator);
    try newm.put(std.heap.smp_allocator, "state", .{ .string = "printing" });

    try testing.expect(!checkResumed(prev, newm));
}

test "checkResumed shorter duration" {
    var prev: std.json.ObjectMap = .empty;
    defer prev.deinit(std.heap.smp_allocator);
    try prev.put(std.heap.smp_allocator, "state", .{ .string = "paused" });
    try prev.put(std.heap.smp_allocator, "filename", .{ .string = "test.gcode" });
    try prev.put(std.heap.smp_allocator, "total_duration", .{ .float = 150.0 });

    var newm: std.json.ObjectMap = .empty;
    defer newm.deinit(std.heap.smp_allocator);
    try newm.put(std.heap.smp_allocator, "state", .{ .string = "printing" });
    try newm.put(std.heap.smp_allocator, "filename", .{ .string = "test.gcode" });
    try newm.put(std.heap.smp_allocator, "total_duration", .{ .float = 100.0 });

    try testing.expect(!checkResumed(prev, newm));
}

test "JobStateCtx init/deinit" {
    var js = JobStateCtx.init(testing.allocator);
    defer js.deinit();
    try testing.expectEqual(JobEvent.standby, js.last_event);
    try testing.expect(js.last_print_stats.count() == 0);
}

test "statusUpdate idle to printing emits started" {
    var js = JobStateCtx.init(testing.allocator);
    defer js.deinit();

    // Initial state: standby (default).
    {
        var initial: std.json.ObjectMap = .empty;
        defer initial.deinit(testing.allocator);
        try initial.put(testing.allocator, "state", .{ .string = "standby" });
        js.statusUpdate(.{ .object = initial });
    }

    // Build print_stats as std.json.Value
    var ps_map: std.json.ObjectMap = .empty;
    defer ps_map.deinit(std.heap.smp_allocator);
    try ps_map.put(std.heap.smp_allocator, "state", .{ .string = "printing" });
    try ps_map.put(std.heap.smp_allocator, "filename", .{ .string = "test.gcode" });
    const ps_val = std.json.Value{ .object = ps_map };

    js.statusUpdate(ps_val);

    try testing.expectEqual(JobEvent.started, js.last_event);
}

test "isActive: true for printing/paused, false otherwise" {
    var js = JobStateCtx.init(testing.allocator);
    defer js.deinit();

    try testing.expect(!js.isActive()); // no state yet
    for ([_]struct { s: []const u8, active: bool }{
        .{ .s = "printing", .active = true },
        .{ .s = "paused", .active = true },
        .{ .s = "standby", .active = false },
        .{ .s = "complete", .active = false },
        .{ .s = "error", .active = false },
    }) |c| {
        {
            var initial: std.json.ObjectMap = .empty;
            defer initial.deinit(testing.allocator);
            try initial.put(testing.allocator, "state", .{ .string = c.s });
            js.statusUpdate(.{ .object = initial });
        }
        try testing.expectEqual(c.active, js.isActive());
        // isActiveErased must agree with isActive.
        try testing.expectEqual(js.isActive(), JobStateCtx.isActiveErased(&js));
    }
}

test "fuzz isActive: arbitrary state string never crashes" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var js = JobStateCtx.init(testing.allocator);
            defer js.deinit();
            var sbuf: [16]u8 = undefined;
            smith.bytesWithHash(&sbuf, 0);
            {
                var initial: std.json.ObjectMap = .empty;
                defer initial.deinit(testing.allocator);
                try initial.put(testing.allocator, "state", .{ .string = &sbuf });
                js.statusUpdate(.{ .object = initial });
            }
            const s: []const u8 = &sbuf;
            try testing.expectEqual(std.mem.eql(u8, s, "printing") or std.mem.eql(u8, s, "paused"), js.isActive());
        }
    }.run, .{});
}

test "statusUpdate printing to complete" {
    var js = JobStateCtx.init(testing.allocator);
    defer js.deinit();

    {
        var initial: std.json.ObjectMap = .empty;
        defer initial.deinit(testing.allocator);
        try initial.put(testing.allocator, "state", .{ .string = "printing" });
        js.statusUpdate(.{ .object = initial });
    }
    {
        var initial: std.json.ObjectMap = .empty;
        defer initial.deinit(testing.allocator);
        try initial.put(testing.allocator, "filename", .{ .string = "test.gcode" });
        js.statusUpdate(.{ .object = initial });
    }

    var ps_map: std.json.ObjectMap = .empty;
    defer ps_map.deinit(std.heap.smp_allocator);
    try ps_map.put(std.heap.smp_allocator, "state", .{ .string = "complete" });
    try ps_map.put(std.heap.smp_allocator, "filename", .{ .string = "test.gcode" });
    const ps_val = std.json.Value{ .object = ps_map };

    js.statusUpdate(ps_val);

    try testing.expectEqual(JobEvent.complete, js.last_event);
}

test "statusUpdate printing to paused" {
    var js = JobStateCtx.init(testing.allocator);
    defer js.deinit();

    {
        var initial: std.json.ObjectMap = .empty;
        defer initial.deinit(testing.allocator);
        try initial.put(testing.allocator, "state", .{ .string = "printing" });
        js.statusUpdate(.{ .object = initial });
    }
    {
        var initial: std.json.ObjectMap = .empty;
        defer initial.deinit(testing.allocator);
        try initial.put(testing.allocator, "filename", .{ .string = "test.gcode" });
        js.statusUpdate(.{ .object = initial });
    }

    var ps_map: std.json.ObjectMap = .empty;
    defer ps_map.deinit(std.heap.smp_allocator);
    try ps_map.put(std.heap.smp_allocator, "state", .{ .string = "paused" });
    try ps_map.put(std.heap.smp_allocator, "filename", .{ .string = "test.gcode" });
    const ps_val = std.json.Value{ .object = ps_map };

    js.statusUpdate(ps_val);

    try testing.expectEqual(JobEvent.paused, js.last_event);
}

test "statusUpdate sends standby events like Moonraker" {
    var js = JobStateCtx.init(testing.allocator);
    defer js.deinit();
    for ([_]struct { state: []const u8, event: JobEvent }{
        .{ .state = "printing", .event = .started },
        .{ .state = "standby", .event = .standby },
        .{ .state = "complete", .event = .complete },
        .{ .state = "printing", .event = .started },
        .{ .state = "complete", .event = .complete },
        .{ .state = "standby", .event = .standby },
    }) |step| {
        js.last_event = .paused;
        var ps: std.json.ObjectMap = .empty;
        defer ps.deinit(testing.allocator);
        try ps.put(testing.allocator, "state", .{ .string = step.state });
        js.statusUpdate(.{ .object = ps });
        try testing.expectEqual(step.event, js.last_event);
    }
}

test "statusUpdate paused to printing resumed" {
    var js = JobStateCtx.init(testing.allocator);
    defer js.deinit();

    {
        var initial: std.json.ObjectMap = .empty;
        defer initial.deinit(testing.allocator);
        try initial.put(testing.allocator, "state", .{ .string = "paused" });
        js.statusUpdate(.{ .object = initial });
    }
    {
        var initial: std.json.ObjectMap = .empty;
        defer initial.deinit(testing.allocator);
        try initial.put(testing.allocator, "filename", .{ .string = "test.gcode" });
        js.statusUpdate(.{ .object = initial });
    }
    {
        var initial: std.json.ObjectMap = .empty;
        defer initial.deinit(testing.allocator);
        try initial.put(testing.allocator, "total_duration", .{ .float = 100.0 });
        js.statusUpdate(.{ .object = initial });
    }

    var ps_map: std.json.ObjectMap = .empty;
    defer ps_map.deinit(std.heap.smp_allocator);
    try ps_map.put(std.heap.smp_allocator, "state", .{ .string = "printing" });
    try ps_map.put(std.heap.smp_allocator, "filename", .{ .string = "test.gcode" });
    try ps_map.put(std.heap.smp_allocator, "total_duration", .{ .float = 150.0 });
    const ps_val = std.json.Value{ .object = ps_map };

    js.statusUpdate(ps_val);

    try testing.expectEqual(JobEvent.resumed, js.last_event);
}

test "statusUpdate no state change" {
    var js = JobStateCtx.init(testing.allocator);
    defer js.deinit();

    {
        var initial: std.json.ObjectMap = .empty;
        defer initial.deinit(testing.allocator);
        try initial.put(testing.allocator, "state", .{ .string = "printing" });
        js.statusUpdate(.{ .object = initial });
    }

    var ps_map: std.json.ObjectMap = .empty;
    defer ps_map.deinit(std.heap.smp_allocator);
    try ps_map.put(std.heap.smp_allocator, "state", .{ .string = "printing" });
    const ps_val = std.json.Value{ .object = ps_map };

    js.last_event = .standby; // reset
    js.statusUpdate(ps_val);

    try testing.expectEqual(JobEvent.standby, js.last_event); // no event emitted
}

test "statusUpdate no print_stats" {
    var js = JobStateCtx.init(testing.allocator);
    defer js.deinit();

    js.statusUpdate(.{ .object = .empty }); // no "state" key
    try testing.expectEqual(JobEvent.standby, js.last_event);
}

test "getLastStats getLastEvent" {
    var js = JobStateCtx.init(testing.allocator);
    defer js.deinit();

    {
        var initial: std.json.ObjectMap = .empty;
        defer initial.deinit(testing.allocator);
        try initial.put(testing.allocator, "filename", .{ .string = "test.gcode" });
        js.statusUpdate(.{ .object = initial });
    }
    js.last_event = .started;

    const stats = js.getLastStats();
    try testing.expectEqual(JobEvent.started, js.getLastEvent());
    _ = stats;
}

test "handleDisconnect: printing to error" {
    var js = JobStateCtx.init(testing.allocator);
    defer js.deinit();

    {
        var initial: std.json.ObjectMap = .empty;
        defer initial.deinit(testing.allocator);
        try initial.put(testing.allocator, "state", .{ .string = "printing" });
        js.statusUpdate(.{ .object = initial });
    }
    {
        var initial: std.json.ObjectMap = .empty;
        defer initial.deinit(testing.allocator);
        try initial.put(testing.allocator, "filename", .{ .string = "test.gcode" });
        js.statusUpdate(.{ .object = initial });
    }

    js.handleDisconnect();

    try testing.expectEqual(JobEvent.@"error", js.last_event);
    try testing.expectEqualStrings("error", js.last_print_stats.get("state").?.string);
}

test "handleDisconnect: paused to error" {
    var js = JobStateCtx.init(testing.allocator);
    defer js.deinit();

    {
        var initial: std.json.ObjectMap = .empty;
        defer initial.deinit(testing.allocator);
        try initial.put(testing.allocator, "state", .{ .string = "paused" });
        js.statusUpdate(.{ .object = initial });
    }
    {
        var initial: std.json.ObjectMap = .empty;
        defer initial.deinit(testing.allocator);
        try initial.put(testing.allocator, "filename", .{ .string = "test.gcode" });
        js.statusUpdate(.{ .object = initial });
    }

    js.handleDisconnect();

    try testing.expectEqual(JobEvent.@"error", js.last_event);
}

test "handleDisconnect: standby no-op" {
    var js = JobStateCtx.init(testing.allocator);
    defer js.deinit();

    {
        var initial: std.json.ObjectMap = .empty;
        defer initial.deinit(testing.allocator);
        try initial.put(testing.allocator, "state", .{ .string = "standby" });
        js.statusUpdate(.{ .object = initial });
    }
    js.last_event = .standby;

    js.handleDisconnect();

    try testing.expectEqual(JobEvent.standby, js.last_event); // unchanged
}

test "handleDisconnect: complete no-op" {
    var js = JobStateCtx.init(testing.allocator);
    defer js.deinit();

    {
        var initial: std.json.ObjectMap = .empty;
        defer initial.deinit(testing.allocator);
        try initial.put(testing.allocator, "state", .{ .string = "complete" });
        js.statusUpdate(.{ .object = initial });
    }
    js.last_event = .complete;

    js.handleDisconnect();

    try testing.expectEqual(JobEvent.complete, js.last_event); // unchanged
}

test "handleDisconnect: no state field no-op" {
    var js = JobStateCtx.init(testing.allocator);
    defer js.deinit();

    js.handleDisconnect(); // no state in last_print_stats

    try testing.expectEqual(JobEvent.standby, js.last_event);
}

// ---------------------------------------------------------------------------
// Fuzz tests
// ---------------------------------------------------------------------------

test "fuzz job_state statusUpdate" {
    var js = JobStateCtx.init(testing.allocator);
    defer js.deinit();

    // Test all valid state transitions without crashing.
    const states = [_][]const u8{ "standby", "printing", "paused", "complete", "error", "cancelled" };
    for (states) |from| {
        {
            var initial: std.json.ObjectMap = .empty;
            defer initial.deinit(testing.allocator);
            try initial.put(testing.allocator, "state", .{ .string = from });
            js.statusUpdate(.{ .object = initial });
        }
        var last: []const u8 = from;
        for (states, 0..) |to, idx| {
            defer last = to;
            var ps_map: std.json.ObjectMap = .empty;
            defer ps_map.deinit(std.heap.smp_allocator);
            try ps_map.put(std.heap.smp_allocator, "state", .{ .string = to });
            try ps_map.put(std.heap.smp_allocator, "filename", .{ .string = "fuzz.gcode" });
            try ps_map.put(std.heap.smp_allocator, "total_duration", .{ .float = @floatFromInt(@backingInt(js.last_event)) });
            // Nested info object on even iterations.
            var info_obj: std.json.ObjectMap = .empty;
            defer info_obj.deinit(std.heap.smp_allocator);
            if (idx % 2 == 0) {
                try info_obj.put(std.heap.smp_allocator, "current_layer", .{ .integer = @as(i64, @intCast(idx)) });
                try info_obj.put(std.heap.smp_allocator, "total_layer", .{ .integer = 200 });
                try ps_map.put(std.heap.smp_allocator, "info", .{ .object = info_obj });
            }
            const ps_val = std.json.Value{ .object = ps_map };
            js.statusUpdate(ps_val);
            try testing.expectEqualStrings(to, js.getLastStats().get("state").?.string);
            try testing.expectEqual(std.mem.eql(u8, to, "printing") or std.mem.eql(u8, to, "paused"), js.isActive());
            if (!std.mem.eql(u8, last, to) and !std.mem.eql(u8, to, "printing")) {
                try testing.expectEqual(JobEvent.fromString(to), js.getLastEvent());
            }
        }
    }
}

test "fuzz job_state fromString" {
    inline for (@typeInfo(JobEvent).@"enum".field_names) |name| {
        try testing.expectEqual(@field(JobEvent, name), JobEvent.fromString(name));
    }
    // Unknown names, including print_stats' "printing", fall back to standby.
    for ([_][]const u8{ "", "printing", "garbage", "STANDBY", "Standby" }) |s| {
        try testing.expectEqual(JobEvent.standby, JobEvent.fromString(s));
    }
}

test "fuzz checkIdle" {
    for ([_][]const u8{ "standby", "complete", "cancelled", "error" }) |s| try testing.expect(checkIdle(s));
    for ([_][]const u8{ "printing", "paused", "", "unknown", "STANDBY" }) |s| try testing.expect(!checkIdle(s));
}

test "fuzz checkResumed" {
    // Exercise checkResumed with various state combos.
    const states = [_][]const u8{ "paused", "printing", "standby", "complete" };
    const fnames = [_][]const u8{ "a.gcode", "b.gcode", "a.gcode" };
    const durs = [_]f64{ 1.0, 100.0, 200.0, -1.0 };

    for (states) |prev_state| {
        for (states) |new_state| {
            for (fnames) |pf| {
                for (fnames) |nf| {
                    for (durs) |pd| {
                        for (durs) |nd| {
                            var prev: std.json.ObjectMap = .empty;
                            defer prev.deinit(std.heap.smp_allocator);
                            prev.put(std.heap.smp_allocator, "state", .{ .string = prev_state }) catch continue;
                            prev.put(std.heap.smp_allocator, "filename", .{ .string = pf }) catch continue;
                            prev.put(std.heap.smp_allocator, "total_duration", .{ .float = pd }) catch continue;

                            var newm: std.json.ObjectMap = .empty;
                            defer newm.deinit(std.heap.smp_allocator);
                            newm.put(std.heap.smp_allocator, "state", .{ .string = new_state }) catch continue;
                            newm.put(std.heap.smp_allocator, "filename", .{ .string = nf }) catch continue;
                            newm.put(std.heap.smp_allocator, "total_duration", .{ .float = nd }) catch continue;

                            const expected = std.mem.eql(u8, prev_state, "paused") and std.mem.eql(u8, pf, nf) and pd < nd;
                            try testing.expectEqual(expected, checkResumed(prev, newm));
                        }
                    }
                }
            }
        }
    }
}

test "fuzz JobEvent methods" {
    // common.JobEvent: finished = complete/error/cancelled, aborted =
    // error/cancelled, is_printing = started/resumed.
    const Row = struct { e: JobEvent, finished: bool, aborted: bool, printing: bool };
    const rows = [_]Row{
        .{ .e = .standby, .finished = false, .aborted = false, .printing = false },
        .{ .e = .started, .finished = false, .aborted = false, .printing = true },
        .{ .e = .paused, .finished = false, .aborted = false, .printing = false },
        .{ .e = .resumed, .finished = false, .aborted = false, .printing = true },
        .{ .e = .complete, .finished = true, .aborted = false, .printing = false },
        .{ .e = .@"error", .finished = true, .aborted = true, .printing = false },
        .{ .e = .cancelled, .finished = true, .aborted = true, .printing = false },
    };
    for (rows) |r| {
        try testing.expectEqual(r.finished, r.e.finished());
        try testing.expectEqual(r.aborted, r.e.aborted());
        try testing.expectEqual(r.printing, r.e.isPrinting());
    }
}

test "fuzz handleDisconnect" {
    var js = JobStateCtx.init(testing.allocator);
    defer js.deinit();

    const states = [_][]const u8{ "standby", "printing", "paused", "complete", "error", "cancelled", "unknown" };
    for (states) |s| {
        var ps: std.json.ObjectMap = .empty;
        defer ps.deinit(testing.allocator);
        try ps.put(testing.allocator, "state", .{ .string = s });
        js.statusUpdate(.{ .object = ps });
        const event_before = js.getLastEvent();
        js.handleDisconnect();
        const was_active = std.mem.eql(u8, s, "printing") or std.mem.eql(u8, s, "paused");
        try testing.expectEqualStrings(if (was_active) "error" else s, js.getLastStats().get("state").?.string);
        try testing.expectEqual(if (was_active) JobEvent.@"error" else event_before, js.getLastEvent());
        try testing.expect(!js.isActive());
    }
}

test "fuzz getLastStats/getLastEvent" {
    var js = JobStateCtx.init(testing.allocator);
    defer js.deinit();

    const events = [_]JobEvent{ .standby, .started, .paused, .resumed, .complete, .@"error", .cancelled };
    for (events) |e| {
        js.last_event = e;
        try testing.expectEqual(@as(usize, 0), js.getLastStats().count());
        try testing.expectEqual(e, js.getLastEvent());
    }
}

test "print stats own partial updates after source is freed" {
    var js = JobStateCtx.init(testing.allocator);
    defer js.deinit();
    {
        const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator,
            \\{"state":"printing","filename":"benchy.gcode","info":{"current_layer":1},"tags":["PLA"]}
        , .{});
        defer parsed.deinit();
        js.statusUpdate(parsed.value);
    }
    for (0..100) |n| {
        var partial: std.json.ObjectMap = .empty;
        defer partial.deinit(testing.allocator);
        try partial.put(testing.allocator, "total_duration", .{ .integer = @intCast(n) });
        js.statusUpdate(.{ .object = partial });
    }
    try testing.expect(js.isActive());
    try testing.expectEqualStrings("benchy.gcode", js.getLastStats().get("filename").?.string);
    try testing.expectEqualStrings("PLA", js.getLastStats().get("tags").?.array.items[0].string);
    try testing.expectEqual(@as(i64, 99), js.getLastStats().get("total_duration").?.integer);
    js.handleDisconnect();
    try testing.expect(!js.isActive());
    try testing.expectEqualStrings("error", js.getLastStats().get("state").?.string);
}

test "fuzz print stats copy bounded arbitrary strings" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) !void {
            var js = JobStateCtx.init(testing.allocator);
            defer js.deinit();
            var raw: [32]u8 = undefined;
            smith.bytesWithHash(&raw, 0);
            var ps: std.json.ObjectMap = .empty;
            defer ps.deinit(testing.allocator);
            try ps.put(testing.allocator, "filename", .{ .string = &raw });
            js.statusUpdate(.{ .object = ps });
            const expected = raw;
            @memset(&raw, 0);
            try testing.expectEqualSlices(u8, &expected, js.getLastStats().get("filename").?.string);
        }
    }.run, .{});
}
