//! server.job_queue.* API component — Moonraker-compatible print job queue.
//!
//! Matches the endpoints registered in
//! `vendor/moonraker/moonraker/components/job_queue.py`:
//!
//!   POST   /server/job_queue/job     → server.job_queue.post_job (enqueue)
//!   DELETE /server/job_queue/job     → server.job_queue.delete_job
//!   POST   /server/job_queue/pause   → server.job_queue.pause
//!   POST   /server/job_queue/start   → server.job_queue.start
//!   GET    /server/job_queue/status  → server.job_queue.status
//!   POST   /server/job_queue/jump    → server.job_queue.jump
//!
//! Queued jobs are persisted in the DataStore under namespace "job_queue" with
//! key "queue" (Moonraker keeps them in memory only). The queue always starts
//! "paused", like Moonraker.
//!
//! States follow job_queue.py: start or an automatic transition after a
//! completed print moves "ready"/"paused" to "loading"; the dispatch worker
//! runs the transition gcode, enters "starting", sends the profile's print macro,
//! removes the loaded job, emits "job_loaded" and settles on "ready"
//! (more jobs, automatic transition) or "paused". Any failure pauses the
//! queue. `load_on_startup` loads a queued job one second after Klippy is ready;
//! shutdown pauses the queue without changing an explicit pause request.
//!
//! Queued job shape (matches job_queue.py QueuedJob.as_dict):
//!   filename, job_id, time_added, time_in_queue
//!
//! notify_job_queue_changed payload (matches _send_queue_event):
//!   {"action": str, "updated_queue": [...] | null, "queue_state": str}
//!
//! POST job params: filenames (list), reset (bool, false)
//! DELETE job params: job_ids (list) OR all (bool)
//! jump params: job_id (str)
//! status → {"queued_jobs": [...], "queue_state": str}

const std = @import("std");
const webreq = @import("../json/params.zig");
const error_text = @import("../util/error_text.zig");
const authorization = @import("authorization.zig");
const jv = @import("../json/value.zig");
const sleep = @import("../util/sleep.zig");
const registry = @import("../server/registry.zig");
const ds = @import("../store/datastore.zig");
const clock = @import("../util/clock.zig");
const notify = @import("../server/notify.zig");
const print_config = @import("print_config.zig");

const Registry = registry.Registry;
const DataStore = ds.DataStore;
const NotifyBus = notify.NotifyBus;

// --- Context ---

/// Function signature for dispatching a gcode request to Klippy.
/// Set by app.zig after both JobQueueCtx and KlippyCtx are created.
pub const DispatchFn = *const fn (ctx: *anyopaque, method: []const u8, params: std.json.Value, alloc: std.mem.Allocator) anyerror!std.json.Value;
/// Bounded dedup ledger for client-supplied `post_job` idempotency keys.
/// Keys older than the newest 128 logical operations may be forgotten;
/// a replay after that window re-enqueues (documented retention ceiling).
const max_post_keys = 128;
const DispatchReason = enum { immediate, transition, startup };
const startup_delay: std.Io.Duration = .fromSeconds(1);
/// Hard bound on queued jobs (in memory and persisted). Authenticated
/// `post_job` otherwise grows without limit / persists unboundedly.
pub const max_queued_jobs: usize = 8192;

pub const JobQueueCtx = struct {
    print_config: print_config.PrintConfig = .{},
    clock_io: std.Io,
    store: DataStore,
    bus: *NotifyBus,
    /// io is set after the event loop starts (via setIo). Notifications are
    /// only emitted when io is non-null (suppressed during App.init / unit tests).
    io: ?std.Io,
    /// Owned allocator for the in-memory job list (persisted on each change).
    gpa: std.mem.Allocator,
    /// In-memory ordered list of queued jobs (owned by gpa).
    jobs: std.ArrayList(QueuedJob) = .empty,
    /// Current queue state string.
    queue_state: []const u8 = "paused",
    /// Guards `jobs`, `queue_state` and `pause_requested`. They are mutated by
    /// Core-locked handlers and job-state events AND, off-Core, by the dispatch
    /// worker thread. Held only around the structural ops; NEVER across a
    /// blocking dispatchFn/scheduleNextJobDispatch/cancelDelayTimer call (the
    /// joined worker would otherwise wait on this lock → deadlock).
    /// Locked through constructor I/O even before notification I/O is set.
    mutex: std.Io.Mutex = .init,
    /// Serializes snapshots with their writes. Callers release `mutex` first.
    save_mutex: std.Io.Mutex = .init,
    /// Opaque pointer to KlippyCtx for print dispatch. Set by app.zig via
    /// setKlippyDispatch (avoids circular @import with klippy_connection.zig).
    klippy: ?*anyopaque = null,
    /// Dispatch function that calls into KlippyCtx to send gcode scripts.
    dispatchFn: ?DispatchFn = null,
    /// Gcode script injected between queued print jobs (config: job_transition_gcode).
    transition_gcode: ?[]const u8 = null,
    /// Delay in seconds between queued jobs (config: job_transition_delay).
    /// Moonraker default 0.01; `server.config` reports the same.
    transition_delay: f64 = 0.01,
    /// When false (Moonraker default), the queue does NOT auto-advance to the
    /// next job after one completes (config: automatic_transition).
    automatic: bool = false,
    load_on_startup: bool = false,
    /// Set by pause, cleared by start: jobs queued during a print do not make
    /// a paused queue "ready" (job_queue.py `pause_requested`).
    pause_requested: bool = false,
    /// The print macro of the front job is being sent, or waits for its answer.
    /// Klippy starts that print whatever happens here, so the worker must stay
    /// to take the job off the queue: only teardown cancels it. Guarded by `mutex`.
    start_pending: bool = false,
    /// Background thread for transition_delay timer (nil when delay is zero or
    /// no timer is active). Pattern follows proc_stat in machine.zig.
    delay_thread: ?std.Io.Future(void) = null,
    /// Atomic flag that cancels any running transition_delay timer.
    delay_cancel: std.Io.Event = .unset,
    /// Monotonic suffix for job ids — guarantees uniqueness even when two jobs
    /// are enqueued within the same clock nanosecond (a tight `post_job` loop).
    job_seq: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    /// Client idempotency keys already applied by `handlePostJob` (FIFO, bounded).
    post_keys: std.ArrayList([]const u8) = .empty,
    /// Optional file-existence check (file_manager.gcodeExistsErased). When wired,
    /// post_job rejects filenames that don't exist (Moonraker check_file_exists).
    file_check: ?*const fn (*anyopaque, []const u8) bool = null,
    file_check_ctx: ?*anyopaque = null,
    /// Optional printing-state check (job_state.isActiveErased). When a print is
    /// active the queue won't dispatch the next job (Moonraker _check_can_print).
    printing_check: ?*const fn (*anyopaque) bool = null,
    printing_ctx: ?*anyopaque = null,
    /// Enqueue completed, jobs mutex released; caller still holds Core.
    on_queued: ?*const fn (*anyopaque) void = null,
    on_queued_ctx: ?*anyopaque = null,
    /// Klippy accepted a job that `user` queued. Called under Core.
    on_started: ?*const fn (ctx: *anyopaque, user: ?[]const u8) void = null,
    on_started_ctx: ?*anyopaque = null,

    fn fileExists(self: *const JobQueueCtx, filename: []const u8) bool {
        const f = self.file_check orelse return true; // no checker → don't block
        const c = self.file_check_ctx orelse return true;
        return f(c, filename);
    }

    fn isPrinting(self: *const JobQueueCtx) bool {
        const f = self.printing_check orelse return false;
        const c = self.printing_ctx orelse return false;
        return f(c);
    }

    pub fn init(alloc: std.mem.Allocator, clock_io: std.Io, store: DataStore, bus: *NotifyBus) !JobQueueCtx {
        var ctx = JobQueueCtx{
            .clock_io = clock_io,
            .store = store,
            .bus = bus,
            .io = null,
            .gpa = alloc,
        };
        errdefer ctx.deinit();
        try ctx.loadFromStore();
        return ctx;
    }

    /// Supply a live io so notifications can be emitted. Called after the App's
    /// event loop is running (see app.zig httpServer).
    pub fn setIo(self: *JobQueueCtx, io: std.Io) void {
        self.io = io;
    }

    /// Wire Klippy dispatch so the queue can send gcode commands (start/pause)
    /// to Klippy. Called by app.zig after both contexts are created.
    pub fn setKlippyDispatch(self: *JobQueueCtx, klippy_ptr: *anyopaque, dispatch_fn: DispatchFn) void {
        self.klippy = klippy_ptr;
        self.dispatchFn = dispatch_fn;
    }

    /// Set the transition gcode and delay injected between queued print jobs.
    /// Called from app.zig during config parsing ([job_queue] section).
    /// Non-finite, negative, or >1-day delays clamp to [0, s_per_day]: a config
    /// value like 1e300 must not saturate the timer to ~292 years, and a
    /// negative value must not become a negative duration.
    pub fn setTransitionConfig(self: *JobQueueCtx, gcode: ?[]const u8, delay: f64) void {
        self.transition_gcode = gcode;
        // Config floats can be inf/nan/negative (parseFloat accepts them);
        // lossyCast would saturate inf to a ~292-year stall. Non-finite or
        // negative delays mean no delay; huge finite delays clamp to one day.
        self.transition_delay = if (!std.math.isFinite(delay) or delay < 0) 0 else @min(delay, std.time.s_per_day);
    }

    /// Set `[job_queue] automatic_transition` (auto-advance to the next job on
    /// completion).
    pub fn setAutomaticTransition(self: *JobQueueCtx, automatic: bool) void {
        self.automatic = automatic;
    }

    pub fn onKlippyReady(self: *JobQueueCtx) void {
        {
            self.lockJobs();
            defer self.unlockJobs();
            if (!self.load_on_startup or self.jobs.items.len == 0 or !self.canDispatch()) return;
            if (self.start_pending or (!std.mem.eql(u8, self.queue_state, "ready") and !std.mem.eql(u8, self.queue_state, "paused"))) return;
        }
        self.setQueueState("loading");
        _ = self.scheduleNextJobDispatch(.startup);
    }

    pub fn onKlippyShutdown(self: *JobQueueCtx) void {
        self.pauseLoad();
    }

    /// Pause the queue and stop a load that has not sent the print macro.
    /// Callers must NOT hold `mutex`: this joins the worker.
    fn pauseLoad(self: *JobQueueCtx) void {
        // A paused worker cannot send the macro any more.
        self.setQueueState("paused");
        {
            self.lockJobs();
            defer self.unlockJobs();
            if (self.start_pending) return;
        }
        self.cancelDelayTimer();
    }

    /// Returns true when Klippy is wired and connected.
    pub fn canDispatch(self: *const JobQueueCtx) bool {
        return self.klippy != null and self.dispatchFn != null;
    }

    pub fn deinit(self: *JobQueueCtx) void {
        // Stop and JOIN the dispatch worker BEFORE nulling its inputs. A worker
        // already inside dispatchNextJob reads self.klippy/dispatchFn; nulling
        // those before the join would crash it with use-of-null. The cancel flag
        // breaks any in-progress transition-delay sleep so the join is prompt.
        self.delay_cancel.set(self.clock_io);
        if (self.delay_thread) |*th| {
            _ = th.cancel(self.clock_io);
            self.delay_thread = null;
        }
        self.klippy = null;
        self.dispatchFn = null;
        self.io = null;
        for (self.jobs.items) |*j| j.deinit(self.gpa);
        self.jobs.deinit(self.gpa);
        for (self.post_keys.items) |k| self.gpa.free(k);
        self.post_keys.deinit(self.gpa);
        self.post_keys = .empty;
        self.jobs = .empty;
    }

    /// Cancel a running transition_delay timer (no-op when no timer is active).
    /// The caller may hold Core: the worker takes it only to send a script, and
    /// that wait ends on cancellation.
    pub fn cancelDelayTimer(self: *JobQueueCtx) void {
        self.delay_cancel.set(self.clock_io);
        if (self.delay_thread) |*th| {
            _ = th.cancel(self.clock_io);
            self.delay_thread = null;
        }
    }

    /// Called by JobStateCtx (under Core) when a job state transition is
    /// detected (job_queue.py `_on_job_state_changed`). A completed print loads
    /// the next job only with automatic transition and a "ready" queue; an
    /// aborted print pauses a non-empty queue.
    pub fn onJobStateChanged(self: *JobQueueCtx, event: @import("job_state.zig").JobEvent, _: std.json.ObjectMap, _: std.json.ObjectMap) void {
        switch (event) {
            .complete => {
                if (!self.automatic) return;
                {
                    self.lockJobs();
                    defer self.unlockJobs();
                    if (!std.mem.eql(u8, self.queue_state, "ready") or self.start_pending or self.jobs.items.len == 0) return;
                }
                self.setQueueState("loading");
                // Outside the lock: scheduling joins the prior worker thread.
                _ = self.scheduleNextJobDispatch(.transition);
            },
            .@"error", .cancelled => {
                const has_jobs = blk: {
                    self.lockJobs();
                    defer self.unlockJobs();
                    break :blk self.jobs.items.len > 0;
                };
                if (has_jobs) self.pauseLoad();
            },
            else => {},
        }
    }

    /// Load the front job on a dedicated worker thread. After a completed
    /// print (`after_job`) the worker first waits `transition_delay` and runs
    /// the transition gcode; a queue start loads at once. Dispatch is ALWAYS
    /// async: it makes a blocking Klippy request, and the callers (handlers and
    /// job-state events under Core) may not block on it. Cancelled by
    /// cancelDelayTimer (pause/abort/deinit). The caller sets "loading" first;
    /// a failure to start the worker pauses the queue and returns false.
    fn scheduleNextJobDispatch(self: *JobQueueCtx, reason: DispatchReason) bool {
        self.cancelDelayTimer(); // join + clear any previous timer
        self.delay_cancel.reset();
        self.delay_thread = self.clock_io.concurrent(transitionDelayCallback, .{ self, reason }) catch |err| {
            self.delay_thread = null;
            std.log.warn("job queue paused, dispatch worker not started: {}", .{err});
            self.setQueueState("paused");
            return false;
        };
        return true;
    }

    /// Load the front job (job_queue.py `_pop_job`). A failure pauses the queue.
    fn dispatchNextJob(self: *JobQueueCtx, need_transition: bool) void {
        // The worker dereferences dispatchFn/klippy; if a concurrent teardown
        // nulled them, bail rather than unwrap null.
        if (self.dispatchFn == null or self.klippy == null) return;
        var arena = std.heap.ArenaAllocator.init(self.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        self.loadNextJob(a, need_transition) catch |err| {
            std.log.warn("job queue paused, next job not loaded: {}", .{err});
            self.setQueueState("paused");
        };
    }

    /// Returns an error only before the print macro is sent. Once `start_pending`
    /// is cleared a new start may set "loading", which this worker must not
    /// overwrite.
    fn loadNextJob(self: *JobQueueCtx, a: std.mem.Allocator, need_transition: bool) !void {
        // Snapshot the front job under the lock; the lock is released before
        // the blocking Klippy requests below.
        const front: QueuedJob = blk: {
            self.lockJobs();
            defer self.unlockJobs();
            if (std.mem.eql(u8, self.queue_state, "paused")) return;
            if (self.jobs.items.len == 0) return error.QueueEmpty;
            if (!std.mem.eql(u8, self.queue_state, "loading")) return error.QueueStateChanged;
            if (self.isPrinting()) return error.PrinterBusy;
            const j = self.jobs.items[0];
            break :blk .{ .filename = try a.dupe(u8, j.filename), .job_id = try a.dupe(u8, j.job_id), .time_added = j.time_added, .user = if (j.user) |user| try a.dupe(u8, user) else null };
        };

        const transition = self.transition_gcode orelse "";
        if (need_transition and transition.len > 0) {
            try self.runScript(a, transition);
            // The transition gcode may have paused the queue.
            if (!self.queueStateEql("loading")) return error.QueueStateChanged;
        }

        // klippy_apis.py start_print: drop a leading '/', escape double quotes.
        const script = try self.print_config.script(a, front.filename);
        {
            self.lockJobs();
            defer self.unlockJobs();
            if (!std.mem.eql(u8, self.queue_state, "loading")) return error.QueueStateChanged;
            self.queue_state = "starting";
            self.start_pending = true;
        }
        emitQueueChanged(self, a, "state_changed", false);
        const sent = self.runScript(a, script);
        if (sent) |_| self.noteStarted(front.user) else |_| {}
        // The queue must be stored without the job even if a caller joins now.
        const protection = self.clock_io.swapCancelProtection(.blocked);
        defer _ = self.clock_io.swapCancelProtection(protection);
        sent catch |err| {
            std.log.warn("job queue paused, print not started: {}", .{err});
            const changed = blk: {
                self.lockJobs();
                defer self.unlockJobs();
                self.start_pending = false;
                const previous = self.queue_state;
                self.queue_state = "paused";
                break :blk !std.mem.eql(u8, previous, "paused");
            };
            if (changed) emitQueueChanged(self, a, "state_changed", false);
            return;
        };
        {
            self.lockJobs();
            defer self.unlockJobs();
            self.start_pending = false;
            // Remove the loaded job by id: handlers may have reordered or
            // deleted entries during the request.
            for (self.jobs.items, 0..) |*j, i| {
                if (!std.mem.eql(u8, j.job_id, front.job_id)) continue;
                j.deinit(self.gpa);
                _ = self.jobs.orderedRemove(i);
                break;
            }
            if (std.mem.eql(u8, self.queue_state, "starting")) {
                self.queue_state = if (self.jobs.items.len > 0 and self.automatic) "ready" else "paused";
            }
        }
        self.saveToStore(a);
        emitQueueChanged(self, a, "job_loaded", true);
    }

    /// Report who queued the started job. Whoever holds Core may be joining this
    /// worker, so a canceled one leaves the job without a user.
    fn noteStarted(self: *JobQueueCtx, user: ?[]const u8) void {
        const callback = self.on_started orelse return;
        self.bus.core.lockCancelable(self.clock_io) catch return self.clock_io.recancel();
        defer self.bus.core.unlock(self.clock_io);
        callback(self.on_started_ctx.?, user);
    }

    fn runScript(self: *JobQueueCtx, a: std.mem.Allocator, script: []const u8) !void {
        var params: std.json.ObjectMap = .empty;
        try params.put(a, "script", .{ .string = script });
        _ = try self.dispatchFn.?(self.klippy.?, "gcode/script", .{ .object = params }, a);
    }

    /// Cancellation must not interrupt a data-structure critical section.
    fn lockJobs(self: *JobQueueCtx) void {
        self.mutex.lockUncancelable(self.clock_io);
    }

    fn unlockJobs(self: *JobQueueCtx) void {
        self.mutex.unlock(self.clock_io);
    }

    /// Whether the replay ledger holds every one of `keys`. It keeps only the
    /// last `max_post_keys` of a request.
    fn hasPostKeys(self: *JobQueueCtx, keys: []const []const u8) bool {
        self.lockJobs();
        defer self.unlockJobs();
        for (keys[keys.len -| max_post_keys..]) |key| {
            for (self.post_keys.items) |used| {
                if (std.mem.eql(u8, used, key)) break;
            } else return false;
        }
        return true;
    }

    /// Let `key` be queued again once no waiting job has it as its id.
    pub fn forgetPostKey(self: *JobQueueCtx, key: []const u8) void {
        self.lockJobs();
        defer self.unlockJobs();
        for (self.post_keys.items, 0..) |used, i| if (std.mem.eql(u8, used, key)) {
            self.gpa.free(self.post_keys.orderedRemove(i));
            return;
        };
    }

    /// Set `queue_state` and announce a change (job_queue.py
    /// `_set_queue_state`). Callers must NOT hold `mutex`.
    fn setQueueState(self: *JobQueueCtx, s: []const u8) void {
        {
            self.lockJobs();
            defer self.unlockJobs();
            if (std.mem.eql(u8, self.queue_state, s)) return;
            self.queue_state = s;
        }
        var arena = std.heap.ArenaAllocator.init(self.gpa);
        defer arena.deinit();
        emitQueueChanged(self, arena.allocator(), "state_changed", false);
    }

    /// Thread-safe compare of `queue_state`.
    fn queueStateEql(self: *JobQueueCtx, s: []const u8) bool {
        self.lockJobs();
        defer self.unlockJobs();
        return std.mem.eql(u8, self.queue_state, s);
    }

    /// Persist the queued jobs. A failure is logged: the in-memory queue stays
    /// authoritative. Callers must NOT hold `mutex`.
    fn saveToStore(self: *JobQueueCtx, arena: std.mem.Allocator) void {
        self.save_mutex.lockUncancelable(self.clock_io);
        defer self.save_mutex.unlock(self.clock_io);
        const queue = buildResponse(self, arena) catch |err| {
            std.log.warn("failed to persist job queue: {} — queued jobs may be lost on restart", .{err});
            return;
        };
        self.store.insertItem(arena, ns_queue, queue_key, queue) catch |err|
            std.log.warn("failed to persist job queue: {} — queued jobs may be lost on restart", .{err});
    }

    /// Load persisted jobs from store. The persisted `queue_state` is ignored:
    /// the queue starts "paused" and no load is in flight after a restart.
    fn loadFromStore(self: *JobQueueCtx) !void {
        var arena = std.heap.ArenaAllocator.init(self.gpa);
        defer arena.deinit();
        const a = arena.allocator();

        const val = (try self.store.getItem(a, ns_queue, queue_key)) orelse return;
        if (val != .object) return;
        const qj = val.object.get("queued_jobs") orelse return;
        if (qj != .array) return;
        for (qj.array.items) |item| {
            if (self.jobs.items.len >= max_queued_jobs) break;
            if (item != .object) continue;
            const obj2 = item.object;
            const filename = obj2.get("filename") orelse continue;
            const job_id = obj2.get("job_id") orelse continue;
            if (filename != .string or job_id != .string) continue;
            // A queued job's identity is its job_id: a persisted row with
            // an empty or duplicate id can never be deleted/jumped/loaded
            // unambiguously (handleDeleteJob/handleJump/loadNextJob all key
            // on it), and an empty filename is not a printable job. Skip
            // such rows rather than reconstituting a queue the commands
            // cannot address. Non-finite time_added has no JSON form and
            // would poison time_in_queue; fall back to 0 like a missing one.
            if (filename.string.len == 0 or job_id.string.len == 0) continue;
            const duplicate = for (self.jobs.items) |existing| {
                if (std.mem.eql(u8, existing.job_id, job_id.string)) break true;
            } else false;
            if (duplicate) continue;
            const time_added_raw = switch (obj2.get("time_added") orelse .null) {
                .float => |f| f,
                .integer => |i| @as(f64, @floatFromInt(i)),
                else => 0.0,
            };
            const time_added = if (std.math.isFinite(time_added_raw)) time_added_raw else 0.0;
            const owned_filename = try self.gpa.dupe(u8, filename.string);
            errdefer self.gpa.free(owned_filename);
            const owned_id = try self.gpa.dupe(u8, job_id.string);
            errdefer self.gpa.free(owned_id);
            try self.jobs.append(self.gpa, .{
                .filename = owned_filename,
                .job_id = owned_id,
                .time_added = time_added,
            });
        }
        // A client retry after a restart must not queue a restored job again.
        const newest = self.jobs.items[self.jobs.items.len -| max_post_keys..];
        try self.post_keys.ensureTotalCapacity(self.gpa, newest.len);
        for (newest) |job| self.post_keys.appendAssumeCapacity(try self.gpa.dupe(u8, job.job_id));
    }
};

/// Dispatch worker body. After a completed print it sleeps out the transition
/// delay, waking early when the cancel event is set (pause/abort/deinit).
/// NOTE: never null `delay_thread` from here — only the joiner
/// (cancelDelayTimer/deinit) clears it after the join, else a concurrent
/// joiner could read null, skip the join, and leak/UAF the running thread.
fn transitionDelayCallback(self: *JobQueueCtx, reason: DispatchReason) void {
    const delay: std.Io.Duration = switch (reason) {
        .immediate => .zero,
        .startup => startup_delay,
        .transition => .fromNanoseconds(std.math.lossyCast(i64, self.transition_delay * std.time.ns_per_s)),
    };
    if (sleep.untilStopped(self.clock_io, delay, &self.delay_cancel)) return;
    // Bail if cancelled or torn down. deinit nulls dispatchFn, so that check
    // alone detects teardown; io may be null in tests with a non-Klippy capture
    // dispatch (only the sleep needs io).
    if (self.delay_cancel.isSet() or self.dispatchFn == null) return;
    self.dispatchNextJob(reason == .transition);
}

// --- Namespace constants ---

pub const ns_queue: [:0]const u8 = "job_queue";
pub const queue_key = "queue";

// --- QueuedJob ---

pub const QueuedJob = struct {
    filename: []u8,
    job_id: []u8,
    time_added: f64,
    /// Who queued it, for the history. Not stored: a restart forgets it.
    user: ?[]u8 = null,

    fn deinit(self: *QueuedJob, alloc: std.mem.Allocator) void {
        if (self.user) |user| alloc.free(user);
        alloc.free(self.filename);
        alloc.free(self.job_id);
    }

    fn asJson(self: *const QueuedJob, alloc: std.mem.Allocator, cur_time: f64) !std.json.Value {
        var obj: std.json.ObjectMap = .empty;
        try obj.put(alloc, "filename", .{ .string = try alloc.dupe(u8, self.filename) });
        try obj.put(alloc, "job_id", .{ .string = try alloc.dupe(u8, self.job_id) });
        try obj.put(alloc, "time_added", .{ .float = self.time_added });
        const time_in_queue = if (cur_time > self.time_added) cur_time - self.time_added else 0.0;
        try obj.put(alloc, "time_in_queue", .{ .float = time_in_queue });
        return .{ .object = obj };
    }
};

/// Get current time as float seconds (CLOCK_REALTIME).
fn nowSecs(io: std.Io) f64 {
    return clock.wallSeconds(io);
}

/// Generate a unique job_id using monotonic time + address.
fn genJobId(io: std.Io, alloc: std.mem.Allocator, seq: u32) ![]u8 {
    const ns = clock.monotonicNanos(io);
    // 16 hex ns + 4 hex seq → unique even within one nanosecond.
    var buf: [20]u8 = undefined;
    const s = try std.mem.print(&buf, "{X:0>16}{X:0>4}", .{ ns, seq & 0xFFFF });
    return alloc.dupe(u8, s);
}

// --- Helpers ---

/// The queued jobs as clients see them. Caller holds the jobs lock.
fn queueJson(c: *JobQueueCtx, alloc: std.mem.Allocator) !std.json.Array {
    const now = clock.wallSeconds(c.clock_io);
    var jobs: std.json.Array = try .initCapacity(alloc, c.jobs.items.len);
    for (c.jobs.items) |*job| jobs.appendAssumeCapacity(try job.asJson(alloc, now));
    return jobs;
}

/// Build current queue response object (queued_jobs array + queue_state).
fn buildResponse(c: *JobQueueCtx, alloc: std.mem.Allocator) !std.json.Value {
    c.lockJobs();
    defer c.unlockJobs();
    return buildResponseLocked(c, alloc);
}

fn buildResponseLocked(c: *JobQueueCtx, alloc: std.mem.Allocator) !std.json.Value {
    var obj: std.json.ObjectMap = .empty;
    try obj.put(alloc, "queued_jobs", .{ .array = try queueJson(c, alloc) });
    try obj.put(alloc, "queue_state", .{ .string = c.queue_state });
    return .{ .object = obj };
}

/// Send `notify_job_queue_changed`. No-op without io.
fn emitQueueChanged(c: *JobQueueCtx, alloc: std.mem.Allocator, action: []const u8, include_queue: bool) void {
    const io = c.io orelse return;
    tryEmitQueueChanged(c, io, alloc, action, include_queue) catch |err|
        std.log.warn("job_queue_changed ({s}) notification failed: {s}", .{ action, @errorName(err) });
}

/// The jobs lock is held until the event is sent, because the dispatch worker
/// changes jobs and state meanwhile. An allocation failure drops the event
/// instead of announcing a truncated queue.
fn tryEmitQueueChanged(c: *JobQueueCtx, io: std.Io, alloc: std.mem.Allocator, action: []const u8, include_queue: bool) !void {
    c.lockJobs();
    defer c.unlockJobs();
    var inner: std.json.ObjectMap = .empty;
    try inner.put(alloc, "action", .{ .string = action });
    try inner.put(alloc, "updated_queue", if (include_queue) .{ .array = try queueJson(c, alloc) } else .null);
    try inner.put(alloc, "queue_state", .{ .string = c.queue_state });
    // Moonraker sends the event's one argument as a one-element array.
    var params: std.json.Array = .init(alloc);
    try params.append(.{ .object = inner });
    // emitLocked does not take Core: handlers and job-state events already
    // hold it, and the dispatch worker must not wait for it, because a Core
    // holder may be joining that worker (cancelDelayTimer).
    try c.bus.emitLocked(io, notify.names.job_queue_changed, .{ .array = params });
}

// --- Handlers ---

/// GET /server/job_queue/status
pub fn handleStatus(ctx: *anyopaque, _: std.json.Value, alloc: std.mem.Allocator) anyerror!std.json.Value {
    const c: *JobQueueCtx = @ptrCast(@alignCast(ctx));
    return buildResponse(c, alloc);
}

/// POST /server/job_queue/job — enqueue filenames
pub fn handlePostJob(ctx: *anyopaque, params: std.json.Value, alloc: std.mem.Allocator) anyerror!std.json.Value {
    const c: *JobQueueCtx = @ptrCast(@alignCast(ctx));
    // `filenames` is required (Moonraker's get_list raises when absent) — without
    // this an empty POST silently enqueues nothing and returns 200.
    const files = try webreq.requiredList(alloc, params, "filenames");
    const reset = ((try webreq.optional(bool, params, "reset")) orelse false);
    const user = authorization.currentUser(params);
    // Optional client idempotency keys, one per filename. A retry after a
    // lost response re-sends the same keys; without this it enqueues (and
    // eventually prints) a second copy. Absent keys keep Moonraker behavior.
    var client_ids = try webreq.optionalList(alloc, params, "job_ids");
    var keyed_request = false;
    if (client_ids) |ids| {
        if (ids.len != files.len) return error_text.fail(error.InvalidParams, "The 'job_ids' argument must have one id for each of the 'filenames'", .{});
        for (ids) |id| {
            if (id.len == 0) return error_text.fail(error.InvalidParams, "Invalid job id: ", .{});
        }
    } else if (webreq.optional([]const u8, params, "_idempotency_key") catch null) |op_key| {
        // HTTP Idempotency-Key header (injected by transport): a retry of
        // the whole request reuses one key per file, scoped by filename
        // index, so the bounded post_keys ledger suppresses the replay.
        // job_ids in-body takes precedence when present.
        if (op_key.len != 0) {
            const derived = try alloc.alloc([]const u8, files.len);
            for (derived, files, 0..) |*id, file, i| id.* = try alloc.print("{s}:{d}:{s}", .{ op_key, i, file });
            client_ids = derived;
            keyed_request = files.len != 0;
        }
    }

    // Validate every file before touching the queue (job_queue.py queue_job):
    // a rejected request leaves the queue unchanged. Reject files that don't
    // exist under the gcodes root; no checker wired → accept.
    for (files) |filename| {
        if (!c.fileExists(filename)) return error_text.fail(error.InvalidParams, "G-Code File {s} does not exist", .{filename});
    }
    if (files.len > max_queued_jobs) return error.TooManyJobs;
    // A retried reset must not queue files that have been printed since.
    if (reset and keyed_request and c.hasPostKeys(client_ids.?)) return buildResponse(c, alloc);
    var set_ready = false;
    var queued_count: usize = 0;
    {
        c.lockJobs();
        defer c.unlockJobs();
        // Stage all allocations before replacing jobs or committing replay keys.
        // Active IDs stay unique even when they have aged out of the replay FIFO.
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        defer seen.deinit(alloc);
        if (client_ids != null and !reset) {
            for (c.jobs.items) |job| try seen.put(alloc, job.job_id, {});
            for (c.post_keys.items) |key| try seen.put(alloc, key, {});
        }
        var pending: std.ArrayList(QueuedJob) = .empty;
        defer {
            for (pending.items) |*job| job.deinit(c.gpa);
            pending.deinit(c.gpa);
        }
        const retained = if (reset) 0 else c.jobs.items.len;
        for (files, 0..) |file, i| {
            if (client_ids) |ids| {
                if ((try seen.getOrPut(alloc, ids[i])).found_existing) continue;
            }
            if (pending.items.len >= max_queued_jobs - retained) return error.TooManyJobs;
            try pending.ensureUnusedCapacity(c.gpa, 1);
            const job_id = if (client_ids) |ids| try c.gpa.dupe(u8, ids[i]) else try genJobId(c.clock_io, c.gpa, c.job_seq.fetchAdd(1, .monotonic));
            errdefer c.gpa.free(job_id);
            const filename = try c.gpa.dupe(u8, file);
            errdefer c.gpa.free(filename);
            const owned_user = if (user) |name| try c.gpa.dupe(u8, name) else null;
            pending.appendAssumeCapacity(.{ .filename = filename, .job_id = job_id, .time_added = nowSecs(c.clock_io), .user = owned_user });
        }

        try c.jobs.ensureTotalCapacity(c.gpa, retained + pending.items.len);
        const fresh = if (client_ids != null) @min(pending.items.len, max_post_keys) else 0;
        const keep = if (reset) 0 else @min(c.post_keys.items.len, max_post_keys - fresh);
        try c.post_keys.ensureTotalCapacity(c.gpa, keep + fresh);
        var staged: [max_post_keys][]const u8 = undefined;
        var copied: usize = 0;
        errdefer for (staged[0..copied]) |key| c.gpa.free(key);
        for (pending.items[pending.items.len - fresh ..]) |job| {
            staged[copied] = try c.gpa.dupe(u8, job.job_id);
            copied += 1;
        }
        if (reset) {
            for (c.jobs.items) |*j| j.deinit(c.gpa);
            c.jobs.clearRetainingCapacity();
        }
        const drop = c.post_keys.items.len - keep;
        for (c.post_keys.items[0..drop]) |key| c.gpa.free(key);
        std.mem.copyForwards([]const u8, c.post_keys.items[0..keep], c.post_keys.items[drop..]);
        c.post_keys.shrinkRetainingCapacity(keep);
        c.post_keys.appendSliceAssumeCapacity(staged[0..fresh]);
        copied = 0;
        queued_count = pending.items.len;
        c.jobs.appendSliceAssumeCapacity(pending.items);
        pending.clearRetainingCapacity();
        // Jobs queued during a print continue automatically after it.
        set_ready = c.automatic and !c.pause_requested and c.isPrinting();
    }

    // Persist (replay with every key seen enqueues nothing; still persist
    // and answer with the current queue so a retry observes success).
    c.saveToStore(alloc);
    if (queued_count != 0) {
        emitQueueChanged(c, alloc, "jobs_added", true);
        if (c.on_queued) |callback| callback(c.on_queued_ctx.?);
    }
    if (set_ready) c.setQueueState("ready");
    return buildResponse(c, alloc);
}

/// DELETE /server/job_queue/job — remove job(s) by job_ids or all=true
pub fn handleDeleteJob(ctx: *anyopaque, params: std.json.Value, alloc: std.mem.Allocator) anyerror!std.json.Value {
    const c: *JobQueueCtx = @ptrCast(@alignCast(ctx));
    const all = ((try webreq.optional(bool, params, "all")) orelse false);

    const job_ids: []const []const u8 = if (all) &.{} else try webreq.requiredList(alloc, params, "job_ids");
    // One scan of the queue, however many of its jobs the request names.
    var wanted: std.StringHashMapUnmanaged(void) = .empty;
    defer wanted.deinit(alloc);
    for (job_ids) |id| try wanted.put(alloc, id, {});
    {
        c.lockJobs();
        defer c.unlockJobs();
        // Nothing to delete: no write and, as in Moonraker, no notification.
        if (c.jobs.items.len == 0 or (!all and job_ids.len == 0)) return buildResponseLocked(c, alloc);
        var kept: usize = 0;
        for (c.jobs.items) |*job| {
            if (all or wanted.contains(job.job_id)) {
                job.deinit(c.gpa);
            } else {
                c.jobs.items[kept] = job.*;
                kept += 1;
            }
        }
        c.jobs.shrinkRetainingCapacity(kept);
    }
    c.saveToStore(alloc);
    emitQueueChanged(c, alloc, "jobs_removed", true);
    return buildResponse(c, alloc);
}

/// POST and DELETE share the route; the transport names the verb in `_method`.
pub fn handleJobDispatch(ctx: *anyopaque, params: std.json.Value, alloc: std.mem.Allocator) anyerror!std.json.Value {
    const verb = (try webreq.optional([]const u8, params, "_method")) orelse "DELETE";
    return if (std.mem.eql(u8, verb, "POST")) handlePostJob(ctx, params, alloc) else handleDeleteJob(ctx, params, alloc);
}

/// POST /server/job_queue/pause — pauses the queue only; a running print
/// continues (job_queue.py pause_queue).
pub fn handlePause(ctx: *anyopaque, _: std.json.Value, alloc: std.mem.Allocator) anyerror!std.json.Value {
    const c: *JobQueueCtx = @ptrCast(@alignCast(ctx));
    c.pauseLoad();
    {
        c.lockJobs();
        defer c.unlockJobs();
        c.pause_requested = true;
    }
    return buildResponse(c, alloc);
}

/// POST /server/job_queue/start (job_queue.py start_queue). Loads the front
/// job at once when Klippy is connected and idle; otherwise the queue waits
/// "ready" with automatic transition, else stays "paused". A start that was
/// paused while its print macro runs goes on instead of being sent again.
pub fn handleStart(ctx: *anyopaque, _: std.json.Value, alloc: std.mem.Allocator) anyerror!std.json.Value {
    const c: *JobQueueCtx = @ptrCast(@alignCast(ctx));
    // Allocate the accepted response before committing state or starting work.
    var response = try buildResponse(c, alloc);
    const previous, const state = blk: {
        c.lockJobs();
        defer c.unlockJobs();
        c.pause_requested = false;
        const old = c.queue_state;
        if (std.mem.eql(u8, old, "ready") or std.mem.eql(u8, old, "paused"))
            c.queue_state = if (c.jobs.items.len == 0)
                "paused"
            else if (c.start_pending)
                "starting"
            else if (c.canDispatch() and !c.isPrinting())
                "loading"
            else if (c.automatic) "ready" else "paused";
        break :blk .{ old, c.queue_state };
    };
    const state_slot = response.object.getPtr("queue_state").?;
    state_slot.* = .{ .string = state };
    if (std.mem.eql(u8, previous, state)) return response;
    emitQueueChanged(c, alloc, "state_changed", false);
    // Outside the lock: scheduling joins the prior worker thread.
    if (std.mem.eql(u8, state, "loading") and !c.scheduleNextJobDispatch(.immediate))
        state_slot.* = .{ .string = "paused" };
    return response;
}

/// POST /server/job_queue/jump — move job_id to front of queue
pub fn handleJump(ctx: *anyopaque, params: std.json.Value, alloc: std.mem.Allocator) anyerror!std.json.Value {
    const c: *JobQueueCtx = @ptrCast(@alignCast(ctx));
    const job_id = try webreq.required([]const u8, params, "job_id");

    {
        c.lockJobs();
        defer c.unlockJobs();
        const index = for (c.jobs.items, 0..) |job, i| {
            if (std.mem.eql(u8, job.job_id, job_id)) break i;
        } else return error_text.fail(error.InvalidParams, "Invalid job id: {s}", .{job_id});
        c.jobs.insertAssumeCapacity(0, c.jobs.orderedRemove(index));
    }

    c.saveToStore(alloc);
    return buildResponse(c, alloc);
}

// --- Registration ---
//
// Endpoint mapping (from job_queue.py):
//   /server/job_queue/status   GET       → "server.job_queue.status"
//   /server/job_queue/pause    POST      → "server.job_queue.pause"
//   /server/job_queue/start    POST      → "server.job_queue.start"
//   /server/job_queue/jump     POST      → "server.job_queue.jump"
//   /server/job_queue/job      POST+DELETE → "server.job_queue.post_job"
//                                            "server.job_queue.delete_job"

pub fn registerJobQueue(reg: *Registry, ctx: *JobQueueCtx) !void {
    const c: *anyopaque = @ptrCast(ctx);

    try reg.registerEndpoint(
        .{ .path = "/server/job_queue/status", .methods = &.{.GET} },
        c,
        handleStatus,
    );
    try reg.registerEndpoint(
        .{ .path = "/server/job_queue/pause", .methods = &.{.POST} },
        c,
        handlePause,
    );
    try reg.registerEndpoint(
        .{ .path = "/server/job_queue/start", .methods = &.{.POST} },
        c,
        handleStart,
    );
    try reg.registerEndpoint(
        .{ .path = "/server/job_queue/jump", .methods = &.{.POST} },
        c,
        handleJump,
    );
    // POST + DELETE → multi-verb → "server.job_queue.post_job" / "server.job_queue.delete_job"
    try reg.registerEndpoint(
        .{ .path = "/server/job_queue/job", .methods = &.{ .POST, .DELETE } },
        c,
        handleJobDispatch,
    );

    // Remote-only methods (no HTTP route, JSON-RPC only).
    // Moonraker: self.server.register_remote_method("pause_job_queue", ...)
    //           self.server.register_remote_method("start_job_queue", ...)
    // Names are static literals → register directly (dispatcher keys must be
    // stable-lifetime; .rodata literals are, no dupe/name_pool needed).
    try reg.dispatcher.register("pause_job_queue", c, handlePause);
    try reg.dispatcher.register("start_job_queue", c, handleStart);
}

// --- Tests ---

const testing = std.testing;

test "Klippy ready loads a persisted job after the startup delay" {
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const aio = threaded.io();
    var bus: NotifyBus = undefined;
    var ctx = try JobQueueCtx.init(std.heap.smp_allocator, aio, NoopStore.store(), &bus);
    defer ctx.deinit();
    var cap = TestDispatchCapture{ .gate_io = aio };
    defer cap.release.set(aio);
    ctx.setKlippyDispatch(&cap, TestDispatchCapture.handler);
    try ctx.jobs.append(ctx.gpa, .{
        .filename = try ctx.gpa.dupe(u8, "startup.gcode"),
        .job_id = try ctx.gpa.dupe(u8, "STARTUP"),
        .time_added = 0,
    });
    ctx.onKlippyReady();
    try testing.expect(ctx.delay_thread == null);
    ctx.load_on_startup = true;
    const start = std.Io.Clock.Timestamp.now(aio, .awake);
    ctx.onKlippyReady();
    try testing.expect(ctx.queueStateEql("loading"));
    try testing.expect(sleep.untilStopped(aio, .fromSeconds(3), &cap.entered));
    try testing.expect(start.untilNow(aio).raw.toMilliseconds() >= 900);
    cap.release.set(aio);
    if (ctx.delay_thread) |*worker| worker.await(aio);
    ctx.delay_thread = null;
    try testing.expect(cap.called);
    try testing.expectEqual(@as(usize, 0), ctx.jobs.items.len);
}

test "Klippy shutdown cancels startup without changing a requested pause" {
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const aio = threaded.io();
    var bus: NotifyBus = undefined;
    var ctx = try JobQueueCtx.init(std.heap.smp_allocator, aio, NoopStore.store(), &bus);
    defer ctx.deinit();
    var cap = TestDispatchCapture{};
    ctx.setKlippyDispatch(&cap, TestDispatchCapture.handler);
    ctx.load_on_startup = true;
    try ctx.jobs.append(ctx.gpa, .{
        .filename = try ctx.gpa.dupe(u8, "startup.gcode"),
        .job_id = try ctx.gpa.dupe(u8, "STARTUP"),
        .time_added = 0,
    });
    for ([_]bool{ false, true }) |requested| {
        ctx.pause_requested = requested;
        ctx.onKlippyReady();
        ctx.onKlippyShutdown();
        try testing.expect(ctx.queueStateEql("paused"));
        try testing.expectEqual(requested, ctx.pause_requested);
        try testing.expect(ctx.delay_thread == null);
        try testing.expect(!cap.called);
        try testing.expectEqual(@as(usize, 1), ctx.jobs.items.len);
    }
}

// ---- In-memory store for tests ----

const MemStore = @import("../testutil/mem_store.zig").MemStore;

const NullCore = @import("../server/core.zig").Core;
const NullConns = @import("../server/connections.zig").Connections;

fn mkCtx(alloc: std.mem.Allocator, mem: *MemStore) !JobQueueCtx {
    var core = NullCore.init();
    _ = &core;
    // Use a stable bus pointer via arena — unit tests don't need real emission
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var conns = NullConns.init(alloc, &core);
    defer conns.deinit(io);
    // NOTE: bus and conns are stack-allocated; tests must not call emit.
    // We build a minimal ctx that does not live-emit.
    var bus = NotifyBus.init(&core, &conns);
    return JobQueueCtx.init(alloc, std.testing.io, mem.dataStore(), &bus);
}

const mkParams = jv.parseParams;

test "handleStatus: empty queue returns paused state" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var mem = MemStore.init(a);
    defer mem.deinit();

    var core = NullCore.init();
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var conns = NullConns.init(a, &core);
    defer conns.deinit(io);
    var bus = NotifyBus.init(&core, &conns);
    var ctx = try JobQueueCtx.init(a, std.testing.io, mem.dataStore(), &bus);
    defer ctx.deinit();

    const result = try handleStatus(@ptrCast(&ctx), .null, a);
    try testing.expectEqualStrings("paused", result.object.get("queue_state").?.string);
    try testing.expectEqual(@as(usize, 0), result.object.get("queued_jobs").?.array.items.len);
}

test "handlePostJob: enqueues filenames" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var mem = MemStore.init(a);
    defer mem.deinit();

    var core = NullCore.init();
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var conns = NullConns.init(a, &core);
    defer conns.deinit(io);
    var bus = NotifyBus.init(&core, &conns);
    var ctx = try JobQueueCtx.init(a, std.testing.io, mem.dataStore(), &bus);
    defer ctx.deinit();

    const p = try mkParams(a, "{\"filenames\":[\"a.gcode\",\"b.gcode\"]}");
    const result = try handlePostJob(@ptrCast(&ctx), p, a);
    const jobs = result.object.get("queued_jobs").?.array;
    try testing.expectEqual(@as(usize, 2), jobs.items.len);
    try testing.expectEqualStrings("a.gcode", jobs.items[0].object.get("filename").?.string);
    try testing.expectEqualStrings("b.gcode", jobs.items[1].object.get("filename").?.string);
}

test "post_job: rejects queue beyond bound without mutating it" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var mem = MemStore.init(a);
    defer mem.deinit();
    var core = NullCore.init();
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    var conns = NullConns.init(a, &core);
    defer conns.deinit(threaded.io());
    var bus = NotifyBus.init(&core, &conns);
    var ctx = try JobQueueCtx.init(testing.allocator, threaded.io(), mem.dataStore(), &bus);
    defer ctx.deinit();
    try ctx.jobs.ensureTotalCapacity(ctx.gpa, max_queued_jobs);
    for (0..max_queued_jobs) |i| {
        ctx.jobs.appendAssumeCapacity(.{ .filename = try ctx.gpa.dupe(u8, "a.gcode"), .job_id = try ctx.gpa.print("{d}", .{i}), .time_added = 0 });
    }
    try testing.expectError(error.TooManyJobs, handlePostJob(&ctx, try mkParams(a, "{\"filenames\":[\"a.gcode\"]}"), a));
    try testing.expectEqual(max_queued_jobs, ctx.jobs.items.len);
    _ = try handlePostJob(&ctx, try mkParams(a, "{\"filenames\":[\"b.gcode\"],\"reset\":true}"), a);
    try testing.expectEqual(@as(usize, 1), ctx.jobs.items.len);
}

test "handlePostJob: replay with same client job_ids does not re-enqueue" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var mem = MemStore.init(a);
    defer mem.deinit();
    var core = NullCore.init();
    var conns = NullConns.init(a, &core);
    defer conns.deinit(std.testing.io);
    var bus = NotifyBus.init(&core, &conns);
    var ctx = try JobQueueCtx.init(a, std.testing.io, mem.dataStore(), &bus);
    defer ctx.deinit();

    // First delivery (client-supplied idempotency keys) then exact replay:
    // a lost response retried with the same keys must not print twice.
    const p = try mkParams(a, "{\"filenames\":[\"a.gcode\",\"b.gcode\"],\"job_ids\":[\"op-1\",\"op-2\"]}");
    _ = try handlePostJob(@ptrCast(&ctx), p, a);
    try testing.expectEqual(@as(usize, 2), ctx.jobs.items.len);
    const retry = try handlePostJob(@ptrCast(&ctx), p, a);
    try testing.expectEqual(@as(usize, 2), ctx.jobs.items.len);
    try testing.expectEqual(@as(usize, 2), retry.object.get("queued_jobs").?.array.items.len);
    // A new logical operation reusing a filename still enqueues.
    const p2 = try mkParams(a, "{\"filenames\":[\"a.gcode\"],\"job_ids\":[\"op-3\"]}");
    _ = try handlePostJob(@ptrCast(&ctx), p2, a);
    try testing.expectEqual(@as(usize, 3), ctx.jobs.items.len);
    // Mismatched job_ids length is rejected, queue unchanged.
    try testing.expectError(error.InvalidParams, handlePostJob(@ptrCast(&ctx), try mkParams(a, "{\"filenames\":[\"a.gcode\"],\"job_ids\":[\"x\",\"y\"]}"), a));
    try testing.expectEqual(@as(usize, 3), ctx.jobs.items.len);
}

test "handlePostJob: Idempotency-Key replay does not re-enqueue" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var mem = MemStore.init(a);
    defer mem.deinit();
    var core = NullCore.init();
    var conns = NullConns.init(a, &core);
    defer conns.deinit(std.testing.io);
    var bus = NotifyBus.init(&core, &conns);
    var ctx = try JobQueueCtx.init(a, std.testing.io, mem.dataStore(), &bus);
    defer ctx.deinit();

    // HTTP transport injects the header as _idempotency_key; a lost-response
    // retry with the same header must not enqueue (or print) a second copy.
    const p = try mkParams(a, "{\"filenames\":[\"a.gcode\",\"b.gcode\"],\"_idempotency_key\":\"op-9\"}");
    _ = try handlePostJob(@ptrCast(&ctx), p, a);
    try testing.expectEqual(@as(usize, 2), ctx.jobs.items.len);
    const retry = try handlePostJob(@ptrCast(&ctx), p, a);
    try testing.expectEqual(@as(usize, 2), ctx.jobs.items.len);
    try testing.expectEqual(@as(usize, 2), retry.object.get("queued_jobs").?.array.items.len);
    // A different key is a new logical operation and enqueues again.
    const p2 = try mkParams(a, "{\"filenames\":[\"a.gcode\"],\"_idempotency_key\":\"op-10\"}");
    _ = try handlePostJob(@ptrCast(&ctx), p2, a);
    try testing.expectEqual(@as(usize, 3), ctx.jobs.items.len);
    // Client-supplied job_ids keep precedence over the header-derived keys.
    const p3 = try mkParams(a, "{\"filenames\":[\"a.gcode\"],\"job_ids\":[\"fresh-1\"],\"_idempotency_key\":\"other\"}");
    _ = try handlePostJob(@ptrCast(&ctx), p3, a);
    try testing.expectEqual(@as(usize, 4), ctx.jobs.items.len);
    // The header-derived key shares the job_ids ledger: replaying its
    // derived form as an in-body job_id is also suppressed.
    const p4 = try mkParams(a, "{\"filenames\":[\"a.gcode\"],\"job_ids\":[\"op-9:0:a.gcode\"]}");
    _ = try handlePostJob(@ptrCast(&ctx), p4, a);
    try testing.expectEqual(@as(usize, 4), ctx.jobs.items.len);
}

test "enqueue hook sees committed jobs without holding the jobs mutex" {
    const Hook = struct {
        ctx: *JobQueueCtx,
        calls: usize = 0,
        unlocked: bool = false,
        fn queued(raw: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.calls += 1;
            self.unlocked = self.ctx.mutex.tryLock();
            if (self.unlocked) self.ctx.mutex.unlock(self.ctx.clock_io);
        }
    };
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var mem = MemStore.init(a);
    defer mem.deinit();
    var core = NullCore.init();
    var conns = NullConns.init(a, &core);
    defer conns.deinit(testing.io);
    var bus = NotifyBus.init(&core, &conns);
    var ctx = try JobQueueCtx.init(testing.allocator, testing.io, mem.dataStore(), &bus);
    defer ctx.deinit();
    var hook: Hook = .{ .ctx = &ctx };
    ctx.on_queued = Hook.queued;
    ctx.on_queued_ctx = &hook;
    _ = try handlePostJob(&ctx, try mkParams(a, "{\"filenames\":[\"one.gcode\"]}"), a);
    try testing.expectEqual(@as(usize, 1), hook.calls);
    try testing.expect(hook.unlocked);
    try testing.expectEqual(@as(usize, 1), ctx.jobs.items.len);
    try testing.expectError(error.InvalidParams, handlePostJob(&ctx, try mkParams(a, "{\"filenames\":[42]}"), a));
    _ = try handlePostJob(&ctx, try mkParams(a, "{\"filenames\":[]}"), a);
    try testing.expectEqual(@as(usize, 1), hook.calls);
}

test "handlePostJob: reset=true clears existing queue" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var mem = MemStore.init(a);
    defer mem.deinit();

    var core = NullCore.init();
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var conns = NullConns.init(a, &core);
    defer conns.deinit(io);
    var bus = NotifyBus.init(&core, &conns);
    var ctx = try JobQueueCtx.init(a, std.testing.io, mem.dataStore(), &bus);
    defer ctx.deinit();

    const p1 = try mkParams(a, "{\"filenames\":[\"a.gcode\"]}");
    _ = try handlePostJob(@ptrCast(&ctx), p1, a);

    const p2 = try mkParams(a, "{\"filenames\":[\"c.gcode\"],\"reset\":true}");
    const result = try handlePostJob(@ptrCast(&ctx), p2, a);
    const jobs = result.object.get("queued_jobs").?.array;
    try testing.expectEqual(@as(usize, 1), jobs.items.len);
    try testing.expectEqualStrings("c.gcode", jobs.items[0].object.get("filename").?.string);
}

test "handleDeleteJob: all=true empties queue" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var mem = MemStore.init(a);
    defer mem.deinit();

    var core = NullCore.init();
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var conns = NullConns.init(a, &core);
    defer conns.deinit(io);
    var bus = NotifyBus.init(&core, &conns);
    var ctx = try JobQueueCtx.init(a, std.testing.io, mem.dataStore(), &bus);
    defer ctx.deinit();

    const p1 = try mkParams(a, "{\"filenames\":[\"a.gcode\",\"b.gcode\"]}");
    _ = try handlePostJob(@ptrCast(&ctx), p1, a);

    const p2 = try mkParams(a, "{\"all\":true}");
    const result = try handleDeleteJob(@ptrCast(&ctx), p2, a);
    try testing.expectEqual(@as(usize, 0), result.object.get("queued_jobs").?.array.items.len);
}

test "handleDeleteJob: an empty queue is neither written nor announced" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var mem = MemStore.init(a);
    defer mem.deinit();
    var core = NullCore.init();
    var conns = NullConns.init(a, &core);
    defer conns.deinit(testing.io);
    var bus = NotifyBus.init(&core, &conns);
    const Counter = struct {
        frames: usize = 0,
        fn write(raw: *anyopaque, _: []const u8) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.frames += 1;
        }
    };
    var counter: Counter = .{};
    conns.attachWriter(testing.io, try conns.add(testing.io, false), &counter, Counter.write);
    var ctx = try JobQueueCtx.init(a, testing.io, mem.dataStore(), &bus);
    defer ctx.deinit();
    ctx.io = testing.io;
    _ = try handlePostJob(&ctx, try mkParams(a, "{\"filenames\":[\"a.gcode\"]}"), a);
    _ = try handleDeleteJob(&ctx, try mkParams(a, "{\"all\":true}"), a);
    try testing.expectEqual(@as(usize, 2), counter.frames);
    const writes = mem.writes;
    for ([_][]const u8{ "{\"all\":true}", "{\"job_ids\":[\"x\"]}" }) |text| {
        const state = try handleDeleteJob(&ctx, try mkParams(a, text), a);
        try testing.expectEqual(@as(usize, 0), state.object.get("queued_jobs").?.array.items.len);
    }
    // Moonraker requires a list unless `all` is set.
    for ([_][]const u8{ "{}", "{\"all\":false}" }) |text|
        try testing.expectError(error.InvalidParams, handleDeleteJob(&ctx, try mkParams(a, text), a));
    try testing.expectEqual(@as(usize, 2), counter.frames);
    try testing.expectEqual(writes, mem.writes);
}

test "handleDeleteJob: by job_ids removes specific jobs" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var mem = MemStore.init(a);
    defer mem.deinit();

    var core = NullCore.init();
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var conns = NullConns.init(a, &core);
    defer conns.deinit(io);
    var bus = NotifyBus.init(&core, &conns);
    var ctx = try JobQueueCtx.init(a, std.testing.io, mem.dataStore(), &bus);
    defer ctx.deinit();

    const p1 = try mkParams(a, "{\"filenames\":[\"a.gcode\",\"b.gcode\"]}");
    const enq = try handlePostJob(@ptrCast(&ctx), p1, a);
    const jobs_after_enq = enq.object.get("queued_jobs").?.array;
    const first_id = jobs_after_enq.items[0].object.get("job_id").?.string;

    // Delete first job by id
    var del_buf: [128]u8 = undefined;
    const del_str = try std.mem.print(&del_buf, "{{\"job_ids\":[\"{s}\"]}}", .{first_id});
    const p2 = try mkParams(a, del_str);
    const result = try handleDeleteJob(@ptrCast(&ctx), p2, a);
    try testing.expectEqual(@as(usize, 1), result.object.get("queued_jobs").?.array.items.len);
    try testing.expectEqualStrings("b.gcode", result.object.get("queued_jobs").?.array.items[0].object.get("filename").?.string);
}

test "handlePause: sets queue_state to paused" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var mem = MemStore.init(a);
    defer mem.deinit();

    var core = NullCore.init();
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var conns = NullConns.init(a, &core);
    defer conns.deinit(io);
    var bus = NotifyBus.init(&core, &conns);
    var ctx = try JobQueueCtx.init(a, std.testing.io, mem.dataStore(), &bus);
    defer ctx.deinit();

    ctx.queue_state = "ready";
    const result = try handlePause(@ptrCast(&ctx), .null, a);
    try testing.expectEqualStrings("paused", result.object.get("queue_state").?.string);
}

test "handleStart: without Klippy a queued job waits paused, or ready with automatic transition" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var mem = MemStore.init(a);
    defer mem.deinit();

    var core = NullCore.init();
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var conns = NullConns.init(a, &core);
    defer conns.deinit(io);
    var bus = NotifyBus.init(&core, &conns);
    var ctx = try JobQueueCtx.init(a, std.testing.io, mem.dataStore(), &bus);
    defer ctx.deinit();

    const p1 = try mkParams(a, "{\"filenames\":[\"a.gcode\"]}");
    _ = try handlePostJob(@ptrCast(&ctx), p1, a);

    // job_queue.py start_queue: the printer cannot print, so the queue only
    // waits "ready" when it may advance on its own.
    const result = try handleStart(@ptrCast(&ctx), .null, a);
    try testing.expectEqualStrings("paused", result.object.get("queue_state").?.string);
    ctx.setAutomaticTransition(true);
    const ready = try handleStart(@ptrCast(&ctx), .null, a);
    try testing.expectEqualStrings("ready", ready.object.get("queue_state").?.string);
}

test "handlePostJob: a rejected file leaves the queue unchanged" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var mem = MemStore.init(a);
    defer mem.deinit();
    var bus: NotifyBus = undefined;
    var ctx = try JobQueueCtx.init(a, std.testing.io, mem.dataStore(), &bus);
    defer ctx.deinit();

    _ = try handlePostJob(@ptrCast(&ctx), try mkParams(a, "{\"filenames\":[\"a.gcode\"]}"), a);
    try testing.expectError(error.InvalidParams, handlePostJob(@ptrCast(&ctx), try mkParams(a, "{\"filenames\":[\"b.gcode\",7],\"reset\":true}"), a));
    try testing.expectEqual(@as(usize, 1), ctx.jobs.items.len);
    try testing.expectEqualStrings("a.gcode", ctx.jobs.items[0].filename);
}

test "handlePostJob: jobs queued during a print make the automatic queue ready" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var mem = MemStore.init(a);
    defer mem.deinit();
    var bus: NotifyBus = undefined;
    var ctx = try JobQueueCtx.init(a, std.testing.io, mem.dataStore(), &bus);
    defer ctx.deinit();
    var dummy: u8 = 0;
    ctx.printing_check = jqPrintingStub;
    ctx.printing_ctx = &dummy;
    jq_printing_flag = true;
    defer jq_printing_flag = false;
    ctx.setAutomaticTransition(true);

    const params = try mkParams(a, "{\"filenames\":[\"a.gcode\"]}");
    try testing.expectEqualStrings("ready", (try handlePostJob(@ptrCast(&ctx), params, a)).object.get("queue_state").?.string);
    // An explicit pause sticks until the next start.
    _ = try handlePause(@ptrCast(&ctx), .null, a);
    try testing.expectEqualStrings("paused", (try handlePostJob(@ptrCast(&ctx), params, a)).object.get("queue_state").?.string);
}

test "handleStart: empty queue stays paused" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var mem = MemStore.init(a);
    defer mem.deinit();

    var core = NullCore.init();
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var conns = NullConns.init(a, &core);
    defer conns.deinit(io);
    var bus = NotifyBus.init(&core, &conns);
    var ctx = try JobQueueCtx.init(a, std.testing.io, mem.dataStore(), &bus);
    defer ctx.deinit();

    const result = try handleStart(@ptrCast(&ctx), .null, a);
    try testing.expectEqualStrings("paused", result.object.get("queue_state").?.string);
}

test "handleJump: moves job to front of queue" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var mem = MemStore.init(a);
    defer mem.deinit();

    var core = NullCore.init();
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var conns = NullConns.init(a, &core);
    defer conns.deinit(io);
    var bus = NotifyBus.init(&core, &conns);
    var ctx = try JobQueueCtx.init(a, std.testing.io, mem.dataStore(), &bus);
    defer ctx.deinit();

    const p1 = try mkParams(a, "{\"filenames\":[\"a.gcode\",\"b.gcode\",\"c.gcode\"]}");
    const enq = try handlePostJob(@ptrCast(&ctx), p1, a);
    const jobs_init = enq.object.get("queued_jobs").?.array;
    const last_id = jobs_init.items[2].object.get("job_id").?.string;

    var jump_buf: [128]u8 = undefined;
    const jump_str = try std.mem.print(&jump_buf, "{{\"job_id\":\"{s}\"}}", .{last_id});
    const p2 = try mkParams(a, jump_str);
    const result = try handleJump(@ptrCast(&ctx), p2, a);
    const jobs_after = result.object.get("queued_jobs").?.array;
    try testing.expectEqualStrings("c.gcode", jobs_after.items[0].object.get("filename").?.string);
}

test "handleJump: unknown job_id → NotFound" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var mem = MemStore.init(a);
    defer mem.deinit();

    var core = NullCore.init();
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var conns = NullConns.init(a, &core);
    defer conns.deinit(io);
    var bus = NotifyBus.init(&core, &conns);
    var ctx = try JobQueueCtx.init(a, std.testing.io, mem.dataStore(), &bus);
    defer ctx.deinit();

    const p = try mkParams(a, "{\"job_id\":\"XXXXXXXXXXXXXXXX\"}");
    // Moonraker answers 400, not 404.
    try testing.expectError(error.InvalidParams, handleJump(@ptrCast(&ctx), p, a));
}

test "registerJobQueue: wires expected routes and JSON-RPC methods" {
    const alloc = testing.allocator;
    const jsonrpc = @import("../jsonrpc.zig");

    var d = jsonrpc.Dispatcher.init(alloc);
    defer d.deinit();
    var reg = Registry.init(alloc, &d);
    defer reg.deinit();

    var mem = MemStore.init(alloc);
    defer mem.deinit();
    var core = NullCore.init();
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var conns = NullConns.init(alloc, &core);
    defer conns.deinit(io);
    var bus = NotifyBus.init(&core, &conns);
    var ctx = try JobQueueCtx.init(alloc, std.testing.io, mem.dataStore(), &bus);
    defer ctx.deinit();

    try registerJobQueue(&reg, &ctx);

    try testing.expect(reg.lookup(.GET, "/server/job_queue/status") != null);
    try testing.expect(reg.lookup(.POST, "/server/job_queue/pause") != null);
    try testing.expect(reg.lookup(.POST, "/server/job_queue/start") != null);
    try testing.expect(reg.lookup(.POST, "/server/job_queue/jump") != null);
    try testing.expect(reg.lookup(.POST, "/server/job_queue/job") != null);
    try testing.expect(reg.lookup(.DELETE, "/server/job_queue/job") != null);

    try testing.expect(d.methods.get("server.job_queue.status") != null);
    try testing.expect(d.methods.get("server.job_queue.pause") != null);
    try testing.expect(d.methods.get("server.job_queue.start") != null);
    try testing.expect(d.methods.get("server.job_queue.jump") != null);
    try testing.expect(d.methods.get("server.job_queue.post_job") != null);
    try testing.expect(d.methods.get("server.job_queue.delete_job") != null);
    // Remote-only methods (JSON-RPC, no HTTP route).
    try testing.expect(d.methods.get("pause_job_queue") != null);
    try testing.expect(d.methods.get("start_job_queue") != null);
}

// Thread-safe no-op store: isolates the jobs/queue_state mutex under test from
// the (separately-locked) store backend. All vtable ops are stateless no-ops.
const NoopStore = struct {
    fn g(_: *anyopaque, _: std.mem.Allocator, _: [:0]const u8, _: ds.Key) ds.Error!?std.json.Value {
        return null;
    }
    fn i(_: *anyopaque, _: std.mem.Allocator, _: [:0]const u8, _: ds.Key, _: std.json.Value) ds.Error!void {}
    fn d(_: *anyopaque, _: std.mem.Allocator, _: [:0]const u8, _: ds.Key) ds.Error!std.json.Value {
        return .null;
    }
    fn ln(_: *anyopaque, _: std.mem.Allocator) ds.Error![][]const u8 {
        return &.{};
    }
    fn gn(_: *anyopaque, _: std.mem.Allocator, _: [:0]const u8) ds.Error!std.json.Value {
        return .null;
    }
    const vtable: ds.VTable = .{ .getItem = g, .insertItem = i, .deleteItem = d, .listNamespaces = ln, .getNamespace = gn };
    var dummy: u8 = 0;
    fn store() ds.DataStore {
        return .{ .ctx = @ptrCast(&dummy), .vtable = &vtable };
    }
};

test "queue snapshots own filename and id strings" {
    const alloc = testing.allocator;
    var job = blk: {
        const filename = try alloc.dupe(u8, "original.gcode");
        errdefer alloc.free(filename);
        const id = try alloc.dupe(u8, "ONE");
        break :blk QueuedJob{ .filename = filename, .job_id = id, .time_added = 1 };
    };
    defer job.deinit(alloc);
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const snapshot = try job.asJson(arena.allocator(), 2);
    job.filename[0] = 'X';
    job.job_id[0] = 'Y';
    try testing.expectEqualStrings("original.gcode", snapshot.object.get("filename").?.string);
    try testing.expectEqualStrings("ONE", snapshot.object.get("job_id").?.string);
}

test "queue saves cannot persist older snapshots after newer changes" {
    const alloc = std.heap.smp_allocator;
    var threaded = std.Io.Threaded.init(alloc, .{ .stack_size = 1 << 20 });
    defer threaded.deinit();
    const io = threaded.io();
    var db = try @import("../store/sqlite_store.zig").SqliteStore.open(io, ":memory:");
    defer db.deinit();
    const Fixture = struct {
        io: std.Io,
        backend: ds.DataStore,
        first_blocked: std.Io.Event = .unset,
        release_first: std.Io.Event = .unset,
        second_started: std.Io.Event = .unset,
        second_committed: std.Io.Event = .unset,
        attempts: std.atomic.Value(u32) = .init(0),
        fn insert(raw: *anyopaque, a: std.mem.Allocator, ns: [:0]const u8, request_key: ds.Key, value: std.json.Value) ds.Error!void {
            const key = request_key.dotted;
            const self: *@This() = @ptrCast(@alignCast(raw));
            const first = self.attempts.fetchAdd(1, .monotonic) == 0;
            if (first) {
                self.first_blocked.set(self.io);
                if (!sleep.untilStopped(self.io, .fromSeconds(5), &self.release_first)) return error.BackendError;
            }
            try self.backend.insertItem(a, ns, key, value);
            if (!first) self.second_committed.set(self.io);
        }
        fn save(ctx: *JobQueueCtx, started: ?*std.Io.Event) void {
            var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
            defer arena.deinit();
            if (started) |event| event.set(ctx.clock_io);
            ctx.saveToStore(arena.allocator());
        }
    };
    var fixture = Fixture{ .io = io, .backend = db.dataStore() };
    var vtable = NoopStore.vtable;
    vtable.insertItem = Fixture.insert;
    var bus: NotifyBus = undefined;
    var ctx = try JobQueueCtx.init(alloc, io, .{ .ctx = &fixture, .vtable = &vtable }, &bus);
    defer ctx.deinit();
    ctx.setIo(io);
    try ctx.jobs.ensureTotalCapacity(alloc, 2);
    {
        const filename = try alloc.dupe(u8, "one.gcode");
        errdefer alloc.free(filename);
        const id = try alloc.dupe(u8, "ONE");
        errdefer alloc.free(id);
        ctx.jobs.appendAssumeCapacity(.{ .filename = filename, .job_id = id, .time_added = 1 });
    }
    var first = try io.concurrent(Fixture.save, .{ &ctx, @as(?*std.Io.Event, null) });
    defer first.cancel(io);
    defer fixture.release_first.set(io);
    try testing.expect(sleep.untilStopped(io, .fromSeconds(1), &fixture.first_blocked));
    {
        ctx.lockJobs();
        defer ctx.unlockJobs();
        const filename = try alloc.dupe(u8, "two.gcode");
        errdefer alloc.free(filename);
        const id = try alloc.dupe(u8, "TWO");
        errdefer alloc.free(id);
        ctx.jobs.appendAssumeCapacity(.{ .filename = filename, .job_id = id, .time_added = 2 });
    }
    var second = try io.concurrent(Fixture.save, .{ &ctx, @as(?*std.Io.Event, &fixture.second_started) });
    defer second.cancel(io);
    defer fixture.release_first.set(io);
    try testing.expect(sleep.untilStopped(io, .fromSeconds(1), &fixture.second_started));
    // The second save blocks on save_mutex behind the first, so it cannot
    // commit until release_first — no timed wait is needed. (Discarding a
    // 100 ms wait here only made the test slower and, on a loaded host,
    // could silently skip the interleaving it exists to probe.)
    fixture.release_first.set(io);
    first.await(io);
    second.await(io);
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const stored = (try db.getItem(arena.allocator(), ns_queue, queue_key)).?;
    const jobs = stored.object.get("queued_jobs").?.array.items;
    try testing.expectEqual(ctx.jobs.items.len, jobs.len);
    for (ctx.jobs.items, jobs) |live, saved| {
        try testing.expectEqualStrings(live.filename, saved.object.get("filename").?.string);
        try testing.expectEqualStrings(live.job_id, saved.object.get("job_id").?.string);
    }
}

test "stress: concurrent handlers + reader callback don't corrupt the queue" {
    const JE = @import("job_state.zig").JobEvent;
    // smp_allocator + no-op store are both thread-safe, so any failure is the
    // jobs/queue_state race the mutex exists to prevent (ASAN/segfault would fail
    // this; without the lock the ArrayList tears under contention).
    const alloc = std.heap.smp_allocator;
    var threaded = std.Io.Threaded.init(alloc, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var bus: NotifyBus = undefined;
    var ctx = try JobQueueCtx.init(alloc, io, NoopStore.store(), &bus);
    defer ctx.deinit();

    // A second thread reorders the queue and changes its state while the main
    // thread appends. canDispatch is false (no Klippy wired), so no dispatch
    // worker is spawned.
    const rounds = 3000;
    const Worker = struct {
        fn run(c: *JobQueueCtx) void {
            var n: usize = 0;
            while (n < rounds) : (n += 1) {
                var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
                defer arena.deinit();
                c.onJobStateChanged(JE.complete, .empty, .empty);
                c.onJobStateChanged(JE.@"error", .empty, .empty);
                var last: []const u8 = "";
                {
                    c.lockJobs();
                    defer c.unlockJobs();
                    if (c.jobs.items.len > 0) last = arena.allocator().dupe(u8, c.jobs.items[c.jobs.items.len - 1].job_id) catch return;
                }
                if (last.len == 0) continue;
                var params: std.json.ObjectMap = .empty;
                params.put(arena.allocator(), "job_id", .{ .string = last }) catch return;
                _ = handleJump(@ptrCast(c), .{ .object = params }, arena.allocator()) catch return;
            }
        }
    };
    {
        const th = try std.Thread.spawn(.{ .stack_size = 1 << 20 }, Worker.run, .{&ctx});
        defer th.join();
        var n: usize = 0;
        while (n < rounds) : (n += 1) {
            var arena = std.heap.ArenaAllocator.init(alloc);
            defer arena.deinit();
            const a = arena.allocator();
            const params = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"filenames\":[\"x.gcode\"]}", .{});
            _ = try handlePostJob(@ptrCast(&ctx), params, a);
            _ = try handleStatus(@ptrCast(&ctx), .null, a);
            _ = try handleDeleteJob(@ptrCast(&ctx), try mkParams(a, "{\"job_ids\":[]}"), a);
        }
    }
    // No append or reorder was lost: every queued job is present exactly once.
    try testing.expectEqual(@as(usize, rounds), ctx.jobs.items.len);
    var seen = std.StringHashMap(void).init(testing.allocator);
    defer seen.deinit();
    for (ctx.jobs.items) |j| try testing.expect(!(try seen.getOrPut(j.job_id)).found_existing);
    try testing.expectEqualStrings("paused", ctx.queue_state);
}

// --- Transition delay timer tests ---

test "setTransitionConfig: stores delay and gcode" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var mem = MemStore.init(a);
    defer mem.deinit();
    var core = NullCore.init();
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var conns = NullConns.init(a, &core);
    defer conns.deinit(io);
    var bus = NotifyBus.init(&core, &conns);
    var ctx = try JobQueueCtx.init(a, std.testing.io, mem.dataStore(), &bus);
    defer ctx.deinit();

    ctx.setTransitionConfig(null, 2.5);
    try testing.expectEqual(2.5, ctx.transition_delay);
    try testing.expectEqual(null, ctx.transition_gcode);

    ctx.setTransitionConfig("G28", 0.1);
    try testing.expectEqual(0.1, ctx.transition_delay);
    try testing.expectEqualStrings("G28", ctx.transition_gcode.?);
}

test "scheduleNextJobDispatch: zero-delay dispatches immediately via capture" {
    var core = NullCore.init();
    var cap = TestDispatchCapture{};
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{ .stack_size = 1 << 20 });
    defer threaded.deinit();
    const io = threaded.io();
    var conns = NullConns.init(std.heap.smp_allocator, &core);
    defer conns.deinit(io);
    var bus = NotifyBus.init(&core, &conns);
    var ctx = try JobQueueCtx.init(std.heap.smp_allocator, io, NoopStore.store(), &bus);
    defer ctx.deinit();
    ctx.setKlippyDispatch(@ptrCast(&cap), &TestDispatchCapture.handler);
    ctx.setTransitionConfig(null, 0.0);

    _ = ctx.jobs.append(ctx.gpa, .{
        .filename = try ctx.gpa.dupe(u8, "print.gcode"),
        .job_id = try ctx.gpa.dupe(u8, "JOB001"),
        .time_added = 100.0,
    }) catch unreachable;

    ctx.queue_state = "loading";
    _ = ctx.scheduleNextJobDispatch(.immediate);
    // Dispatch now runs on a worker thread (always-async); join it before asserting.
    if (ctx.delay_thread) |*th| {
        th.await(ctx.clock_io);
        ctx.delay_thread = null;
    }
    try testing.expect(cap.called);
    try testing.expectEqualStrings("gcode/script", cap.method);
    try testing.expectEqual(@as(usize, 0), ctx.jobs.items.len);
    try testing.expectEqualStrings("paused", ctx.queue_state);
}

var jq_file_exists_flag: bool = true;
fn jqFileCheckStub(_: *anyopaque, _: []const u8) bool {
    return jq_file_exists_flag;
}
var jq_printing_flag: bool = false;
fn jqPrintingStub(_: *anyopaque) bool {
    return jq_printing_flag;
}
const FailDispatch = struct {
    fn handler(_: *anyopaque, _: []const u8, _: std.json.Value, _: std.mem.Allocator) anyerror!std.json.Value {
        return error.KlippyDisconnected;
    }
};

test "handlePostJob: rejects nonexistent gcode file (G5)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var mem = MemStore.init(a);
    defer mem.deinit();
    var core = NullCore.init();
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var conns = NullConns.init(a, &core);
    defer conns.deinit(io);
    var bus = NotifyBus.init(&core, &conns);
    var ctx = try JobQueueCtx.init(a, std.testing.io, mem.dataStore(), &bus);
    defer ctx.deinit();
    var dummy: u8 = 0;
    ctx.file_check = jqFileCheckStub;
    ctx.file_check_ctx = &dummy;

    const params = (try std.json.parseFromSlice(std.json.Value, a, "{\"filenames\":[\"missing.gcode\"]}", .{})).value;
    jq_file_exists_flag = false;
    try testing.expectError(error.InvalidParams, handlePostJob(@ptrCast(&ctx), params, a));
    try testing.expectEqual(@as(usize, 0), ctx.jobs.items.len);

    jq_file_exists_flag = true;
    _ = try handlePostJob(@ptrCast(&ctx), params, a);
    try testing.expectEqual(@as(usize, 1), ctx.jobs.items.len);
}

test "dispatchNextJob: pauses the queue when start-gcode dispatch fails (G6)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var mem = MemStore.init(a);
    defer mem.deinit();
    var core = NullCore.init();
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var conns = NullConns.init(a, &core);
    defer conns.deinit(io);
    var bus = NotifyBus.init(&core, &conns);
    var ctx = try JobQueueCtx.init(a, std.testing.io, mem.dataStore(), &bus);
    defer ctx.deinit();
    var dummy: u8 = 0;
    ctx.setKlippyDispatch(&dummy, &FailDispatch.handler);

    _ = try ctx.jobs.append(ctx.gpa, .{
        .filename = try a.dupe(u8, "print.gcode"),
        .job_id = try a.dupe(u8, "JOB001"),
        .time_added = 1.0,
    });
    defer for (ctx.jobs.items) |*j| j.deinit(ctx.gpa);

    ctx.queue_state = "loading";
    ctx.dispatchNextJob(false); // start gcode fails → must pause and keep the job
    try testing.expectEqualStrings("paused", ctx.queue_state);
    try testing.expectEqual(@as(usize, 1), ctx.jobs.items.len);
}

test "handleStart: does not dispatch while a print is active (G5 can-print)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var mem = MemStore.init(a);
    defer mem.deinit();
    var core = NullCore.init();
    var cap = TestDispatchCapture{};
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var conns = NullConns.init(a, &core);
    defer conns.deinit(io);
    var bus = NotifyBus.init(&core, &conns);
    var ctx = try JobQueueCtx.init(a, std.testing.io, mem.dataStore(), &bus);
    defer ctx.deinit();
    ctx.setKlippyDispatch(@ptrCast(&cap), &TestDispatchCapture.handler);
    var dummy: u8 = 0;
    ctx.printing_check = jqPrintingStub;
    ctx.printing_ctx = &dummy;

    _ = try ctx.jobs.append(ctx.gpa, .{
        .filename = try a.dupe(u8, "print.gcode"),
        .job_id = try a.dupe(u8, "JOB001"),
        .time_added = 1.0,
    });
    defer for (ctx.jobs.items) |*j| j.deinit(ctx.gpa);

    jq_printing_flag = true;
    defer jq_printing_flag = false; // reset for other tests
    _ = try handleStart(@ptrCast(&ctx), .null, a);
    try testing.expect(!cap.called); // deferred while printing
    try testing.expectEqualStrings("paused", ctx.queue_state);
    // With automatic transition the queue waits "ready" for the print to end.
    ctx.setAutomaticTransition(true);
    _ = try handleStart(@ptrCast(&ctx), .null, a);
    try testing.expect(!cap.called);
    try testing.expectEqualStrings("ready", ctx.queue_state);
}

test "fuzz handlePostJob with file_check: never crashes" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            var mem = MemStore.init(a);
            defer mem.deinit();
            var core = NullCore.init();
            var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
            defer threaded.deinit();
            const tio = threaded.io();
            var conns = NullConns.init(a, &core);
            defer conns.deinit(tio);
            var bus = NotifyBus.init(&core, &conns);
            var ctx = JobQueueCtx.init(a, std.testing.io, mem.dataStore(), &bus) catch return;
            defer ctx.deinit();
            var dummy: u8 = 0;
            ctx.file_check = jqFileCheckStub;
            ctx.file_check_ctx = &dummy;
            jq_file_exists_flag = smith.valueWithHash(bool, 0);
            var fn_buf: [16]u8 = undefined;
            smith.bytesWithHash(&fn_buf, 1);
            var params_map: std.json.ObjectMap = .empty;
            var arr: std.json.Array = .init(a);
            arr.append(.{ .string = &fn_buf }) catch return;
            params_map.put(a, "filenames", .{ .array = arr }) catch return;
            _ = handlePostJob(@ptrCast(&ctx), .{ .object = params_map }, a) catch {};
            jq_file_exists_flag = true;
        }
    }.run, .{});
}

test "cancelDelayTimer: safe no-op when no timer active" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var mem = MemStore.init(a);
    defer mem.deinit();
    var core = NullCore.init();
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var conns = NullConns.init(a, &core);
    defer conns.deinit(io);
    var bus = NotifyBus.init(&core, &conns);
    var ctx = try JobQueueCtx.init(a, std.testing.io, mem.dataStore(), &bus);
    defer ctx.deinit();

    // Safe to call when no timer was ever started.
    ctx.cancelDelayTimer();
    try testing.expectEqual(null, ctx.delay_thread);

    // Safe to call multiple times.
    ctx.cancelDelayTimer();
    try testing.expectEqual(null, ctx.delay_thread);
}

test "handleStart: loads the front job without waiting for the transition delay" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var core = NullCore.init();
    var cap = TestDispatchCapture{};
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{ .stack_size = 1 << 20 });
    defer threaded.deinit();
    const io = threaded.io();
    var conns = NullConns.init(std.heap.smp_allocator, &core);
    defer conns.deinit(io);
    var bus = NotifyBus.init(&core, &conns);
    var ctx = try JobQueueCtx.init(std.heap.smp_allocator, io, NoopStore.store(), &bus);
    defer ctx.deinit();
    ctx.setIo(io);
    ctx.setKlippyDispatch(@ptrCast(&cap), &TestDispatchCapture.handler);
    // job_queue.py start_queue pops without the job transition delay or gcode.
    ctx.setTransitionConfig("G28", 60.0);

    _ = ctx.jobs.append(ctx.gpa, .{
        .filename = try ctx.gpa.dupe(u8, "print.gcode"),
        .job_id = try ctx.gpa.dupe(u8, "JOB001"),
        .time_added = 100.0,
    }) catch unreachable;

    const result = try handleStart(@ptrCast(&ctx), .null, a);
    try testing.expectEqualStrings("loading", result.object.get("queue_state").?.string);
    // Dispatch runs on a worker thread now (always-async); join before asserting.
    if (ctx.delay_thread) |*th| {
        th.await(ctx.clock_io);
        ctx.delay_thread = null;
    }
    try testing.expectEqual(@as(usize, 1), cap.call_count); // print only, no transition gcode
    try testing.expectEqual(@as(usize, 0), ctx.jobs.items.len);
}

test "setTransitionConfig: clamps non-finite, negative, and huge delays" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var mem = MemStore.init(a);
    defer mem.deinit();
    var core = NullCore.init();
    var conns = NullConns.init(a, &core);
    defer conns.deinit(std.testing.io);
    var bus = NotifyBus.init(&core, &conns);
    var ctx = try JobQueueCtx.init(a, std.testing.io, mem.dataStore(), &bus);
    defer ctx.deinit();
    ctx.setTransitionConfig(null, -5);
    try testing.expectEqual(@as(f64, 0), ctx.transition_delay);
    ctx.setTransitionConfig(null, std.math.nan(f64));
    try testing.expectEqual(@as(f64, 0), ctx.transition_delay);
    ctx.setTransitionConfig(null, 1e300);
    try testing.expectEqual(@as(f64, std.time.s_per_day), ctx.transition_delay);
}

test "transition_delay: handlePause cancels running delay timer" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var core = NullCore.init();
    var cap = TestDispatchCapture{};
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{ .stack_size = 1 << 20 });
    defer threaded.deinit();
    const io = threaded.io();
    var conns = NullConns.init(std.heap.smp_allocator, &core);
    defer conns.deinit(io);
    var bus = NotifyBus.init(&core, &conns);
    var ctx = try JobQueueCtx.init(std.heap.smp_allocator, io, NoopStore.store(), &bus);
    defer ctx.deinit();
    ctx.setIo(io);
    ctx.setKlippyDispatch(@ptrCast(&cap), &TestDispatchCapture.handler);
    // Long delay so the pause lands mid-wait.
    ctx.setTransitionConfig(null, 60.0);
    ctx.setAutomaticTransition(true);

    _ = ctx.jobs.append(ctx.gpa, .{
        .filename = try ctx.gpa.dupe(u8, "print.gcode"),
        .job_id = try ctx.gpa.dupe(u8, "JOB001"),
        .time_added = 100.0,
    }) catch unreachable;

    // A completed print on a ready automatic queue starts the delay timer.
    ctx.queue_state = "ready";
    ctx.onJobStateChanged(JobEvent.complete, .empty, .empty);
    try testing.expectEqualStrings("loading", ctx.queue_state);

    // Pause immediately — cancel the timer.
    const result = try handlePause(@ptrCast(&ctx), .null, a);
    try testing.expectEqualStrings("paused", result.object.get("queue_state").?.string);
    try testing.expect(!cap.called);
    try testing.expectEqual(@as(usize, 1), ctx.jobs.items.len);
}

test "transition_delay: timer completes and dispatches" {
    var core = NullCore.init();
    var cap = TestDispatchCapture{};
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{ .stack_size = 1 << 20 });
    defer threaded.deinit();
    const io = threaded.io();
    var conns = NullConns.init(std.heap.smp_allocator, &core);
    defer conns.deinit(io);
    var bus = NotifyBus.init(&core, &conns);
    var ctx = try JobQueueCtx.init(std.heap.smp_allocator, io, NoopStore.store(), &bus);
    defer ctx.deinit();
    ctx.setIo(io);
    ctx.setKlippyDispatch(@ptrCast(&cap), &TestDispatchCapture.handler);
    ctx.setTransitionConfig(null, 0.01);

    _ = ctx.jobs.append(ctx.gpa, .{
        .filename = try ctx.gpa.dupe(u8, "print.gcode"),
        .job_id = try ctx.gpa.dupe(u8, "JOB001"),
        .time_added = 100.0,
    }) catch unreachable;

    ctx.queue_state = "loading";
    _ = ctx.scheduleNextJobDispatch(.transition);

    if (ctx.delay_thread) |*th| {
        th.await(ctx.clock_io);
        ctx.delay_thread = null;
    }

    // The dispatch should have fired after the timer expired.
    try testing.expect(cap.called);
    try testing.expectEqualStrings("gcode/script", cap.method);
}

test "deinit: cancels delay timer gracefully" {
    var core = NullCore.init();
    var cap = TestDispatchCapture{};
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{ .stack_size = 1 << 20 });
    defer threaded.deinit();
    const io = threaded.io();
    var conns = NullConns.init(std.heap.smp_allocator, &core);
    defer conns.deinit(io);
    var bus = NotifyBus.init(&core, &conns);
    {
        var ctx = try JobQueueCtx.init(std.heap.smp_allocator, io, NoopStore.store(), &bus);
        defer ctx.deinit();
        ctx.setIo(io);
        ctx.setKlippyDispatch(@ptrCast(&cap), &TestDispatchCapture.handler);
        ctx.setTransitionConfig(null, 60.0);

        try ctx.jobs.append(ctx.gpa, .{
            .filename = try ctx.gpa.dupe(u8, "print.gcode"),
            .job_id = try ctx.gpa.dupe(u8, "JOB001"),
            .time_added = 100.0,
        });
        ctx.queue_state = "loading";
        _ = ctx.scheduleNextJobDispatch(.transition);
    }
    try testing.expect(!cap.called);
}

// --- Dispatch tests (Klippy gcode bridge) ---

/// Test dispatcher that captures dispatch calls for verification.
const TestDispatchCapture = struct {
    called: bool = false,
    call_count: usize = 0,
    method: []const u8 = "",
    has_params: bool = false,
    gate_io: ?std.Io = null,
    entered: std.Io.Event = .unset,
    release: std.Io.Event = .unset,

    fn handler(ctx: *anyopaque, method: []const u8, params: std.json.Value, _: std.mem.Allocator) anyerror!std.json.Value {
        const cap: *TestDispatchCapture = @ptrCast(@alignCast(ctx));
        if (cap.gate_io) |io| {
            cap.entered.set(io);
            if (!sleep.untilStopped(io, .fromSeconds(5), &cap.release)) return error.TestTimeout;
            if (!cap.release.isSet()) return error.Canceled;
        }
        cap.called = true;
        cap.call_count += 1;
        cap.method = method;
        cap.has_params = params != .null;
        return .null;
    }
};

test "setKlippyDispatch: canDispatch reflects wiring" {
    var mem = MemStore.init(testing.allocator);
    defer mem.deinit();
    var bus: NotifyBus = undefined;
    var ctx = try JobQueueCtx.init(testing.allocator, std.testing.io, mem.dataStore(), &bus);
    defer ctx.deinit();

    try testing.expect(!ctx.canDispatch());

    var cap = TestDispatchCapture{};
    ctx.setKlippyDispatch(@ptrCast(&cap), &TestDispatchCapture.handler);
    try testing.expect(ctx.canDispatch());
}

test "dispatchNextJob: builds correct gcode and calls dispatcher" {
    var mem = MemStore.init(testing.allocator);
    defer mem.deinit();
    var bus: NotifyBus = undefined;
    var ctx = try JobQueueCtx.init(testing.allocator, std.testing.io, mem.dataStore(), &bus);
    defer ctx.deinit();

    // Add a job to the queue.
    const fname = try testing.allocator.dupe(u8, "test.gcode");
    const jid = try testing.allocator.dupe(u8, "JOB001");
    try ctx.jobs.append(ctx.gpa, .{ .filename = fname, .job_id = jid, .time_added = 100.0 });

    var cap = TestDispatchCapture{};
    ctx.setKlippyDispatch(@ptrCast(&cap), &TestDispatchCapture.handler);

    ctx.queue_state = "loading";
    ctx.dispatchNextJob(false);
    try testing.expect(cap.called);
    try testing.expectEqualStrings("gcode/script", cap.method);
    try testing.expect(cap.has_params);
    try testing.expectEqual(@as(usize, 0), ctx.jobs.items.len);
}

test "a started job reports who queued it, one whose print macro failed does not" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const Fixture = struct {
        fail: bool = false,
        users: [3]?[]const u8 = @splat("unset"),
        started: usize = 0,
        buffer: [16]u8 = undefined,

        fn send(raw: *anyopaque, _: []const u8, _: std.json.Value, _: std.mem.Allocator) anyerror!std.json.Value {
            const self: *@This() = @ptrCast(@alignCast(raw));
            return if (self.fail) error.KlippyRequestFailed else .null;
        }
        fn note(raw: *anyopaque, user: ?[]const u8) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.users[self.started] = if (user) |name| copy: {
                @memcpy(self.buffer[0..name.len], name);
                break :copy self.buffer[0..name.len];
            } else null;
            self.started += 1;
        }
    };
    var mem = MemStore.init(testing.allocator);
    defer mem.deinit();
    var core = @import("../server/core.zig").Core.init();
    var conns = @import("../server/connections.zig").Connections.init(testing.allocator, &core);
    defer conns.deinit(testing.io);
    var bus = NotifyBus.init(&core, &conns);
    var ctx = try JobQueueCtx.init(testing.allocator, testing.io, mem.dataStore(), &bus);
    defer ctx.deinit();
    var fixture: Fixture = .{ .fail = true };
    ctx.setKlippyDispatch(&fixture, Fixture.send);
    ctx.on_started = Fixture.note;
    ctx.on_started_ctx = &fixture;
    for ([_][]const u8{ "{\"filenames\":[\"a.gcode\"],\"_current_user\":\"alice\"}", "{\"filenames\":[\"b.gcode\"]}" }) |raw| {
        const params = try std.json.parseFromSliceLeaky(std.json.Value, a, raw, .{});
        const reply = try handlePostJob(&ctx, params, a);
        // The user is not part of Moonraker's queue entries.
        for (reply.object.get("queued_jobs").?.array.items) |job| try testing.expect(!job.object.contains("user"));
    }
    ctx.queue_state = "loading";
    ctx.dispatchNextJob(false);
    try testing.expectEqual(@as(usize, 0), fixture.started);
    fixture.fail = false;
    ctx.queue_state = "loading";
    ctx.dispatchNextJob(false);
    try testing.expectEqualStrings("alice", fixture.users[0].?);
    ctx.queue_state = "loading";
    ctx.dispatchNextJob(false);
    try testing.expectEqual(@as(?[]const u8, null), fixture.users[1]);
    try testing.expectEqual(@as(usize, 2), fixture.started);
}

test "dispatchNextJob: start_print strips a leading slash and escapes quotes" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var mem = MemStore.init(a);
    defer mem.deinit();
    var bus: NotifyBus = undefined;
    var ctx = try JobQueueCtx.init(a, std.testing.io, mem.dataStore(), &bus);
    defer ctx.deinit();
    const Script = struct {
        var buf: [128]u8 = undefined;
        var len: usize = 0;
        fn handler(_: *anyopaque, _: []const u8, params: std.json.Value, _: std.mem.Allocator) anyerror!std.json.Value {
            const s = params.object.get("script").?.string;
            @memcpy(buf[0..s.len], s);
            len = s.len;
            return .null;
        }
    };
    var dummy: u8 = 0;
    ctx.setKlippyDispatch(&dummy, &Script.handler);
    try ctx.jobs.append(ctx.gpa, .{ .filename = try a.dupe(u8, "/a \"b\".gcode"), .job_id = try a.dupe(u8, "J1"), .time_added = 1.0 });

    ctx.queue_state = "loading";
    ctx.dispatchNextJob(false);
    try testing.expectEqualStrings("SDCARD_PRINT_FILE FILENAME=\"a \\\"b\\\".gcode\"", Script.buf[0..Script.len]);
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(testing.io, "mod_data", .default_dir);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "printer.cfg", .data = "[include mod/stock.cfg]\n" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "mod_data/variables.cfg", .data = "[Variables]\nprint_leveling = 1\n" });
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", a);
    ctx.print_config = .{ .profile = .forge_x, .io = testing.io, .root = root };
    try ctx.jobs.append(ctx.gpa, .{ .filename = try a.dupe(u8, "part.gcode"), .job_id = try a.dupe(u8, "J2"), .time_added = 2.0 });
    ctx.queue_state = "loading";
    ctx.dispatchNextJob(false);
    try testing.expectEqualStrings("LEVELING_PRINT_FILE FILENAME=\"part.gcode\"", Script.buf[0..Script.len]);
}

test "handleStart: dispatches next job when wired and queued" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{ .stack_size = 1 << 20 });
    defer threaded.deinit();
    const io = threaded.io();
    var bus: NotifyBus = undefined;
    var ctx = try JobQueueCtx.init(std.heap.smp_allocator, io, NoopStore.store(), &bus);
    defer ctx.deinit();

    try ctx.jobs.append(ctx.gpa, .{
        .filename = try ctx.gpa.dupe(u8, "printme.gcode"),
        .job_id = try ctx.gpa.dupe(u8, "JOB002"),
        .time_added = 200.0,
    });

    var cap = TestDispatchCapture{ .gate_io = io };
    ctx.setKlippyDispatch(@ptrCast(&cap), &TestDispatchCapture.handler);
    defer cap.release.set(io);

    const result = try handleStart(@ptrCast(&ctx), .null, a);
    try testing.expect(ctx.io == null);
    try testing.expect(sleep.untilStopped(io, .fromSeconds(1), &cap.entered));
    try testing.expectEqualStrings("loading", result.object.get("queue_state").?.string);
    try testing.expect(ctx.queueStateEql("starting"));
    cap.release.set(io);
    if (ctx.delay_thread) |*th| {
        th.await(ctx.clock_io);
        ctx.delay_thread = null;
    }
    try testing.expect(cap.called);
    try testing.expectEqualStrings("gcode/script", cap.method);
    try testing.expectEqual(@as(usize, 0), ctx.jobs.items.len);
    try testing.expectEqualStrings("printme.gcode", result.object.get("queued_jobs").?.array.items[0].object.get("filename").?.string);
}

test "handleStart: response allocation failure leaves the paused queue intact" {
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn run(alloc: std.mem.Allocator) !void {
            var arena = std.heap.ArenaAllocator.init(alloc);
            defer arena.deinit();
            var bus: NotifyBus = undefined;
            var ctx = try JobQueueCtx.init(std.heap.smp_allocator, testing.io, NoopStore.store(), &bus);
            defer ctx.deinit();
            var cap = TestDispatchCapture{};
            ctx.setKlippyDispatch(&cap, TestDispatchCapture.handler);
            ctx.pause_requested = true;
            try ctx.jobs.append(ctx.gpa, .{
                .filename = try ctx.gpa.dupe(u8, "one.gcode"),
                .job_id = try ctx.gpa.dupe(u8, "ONE"),
                .time_added = 1,
            });
            const response = handleStart(&ctx, .null, arena.allocator()) catch |err| {
                try testing.expect(ctx.delay_thread == null);
                try testing.expect(ctx.pause_requested);
                try testing.expect(ctx.queueStateEql("paused"));
                try testing.expectEqual(@as(usize, 1), ctx.jobs.items.len);
                return err;
            };
            try testing.expectEqualStrings("loading", response.object.get("queue_state").?.string);
        }
    }.run, .{});
}

test "handleStart: worker scheduling failure returns paused without dropping jobs" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{ .concurrent_limit = .nothing });
    defer threaded.deinit();
    var bus: NotifyBus = undefined;
    var ctx = try JobQueueCtx.init(std.heap.smp_allocator, threaded.io(), NoopStore.store(), &bus);
    defer ctx.deinit();
    var cap = TestDispatchCapture{};
    ctx.setKlippyDispatch(&cap, TestDispatchCapture.handler);
    try ctx.jobs.append(ctx.gpa, .{
        .filename = try ctx.gpa.dupe(u8, "one.gcode"),
        .job_id = try ctx.gpa.dupe(u8, "ONE"),
        .time_added = 1,
    });
    const response = try handleStart(&ctx, .null, arena.allocator());
    try testing.expectEqualStrings("paused", response.object.get("queue_state").?.string);
    try testing.expect(ctx.queueStateEql("paused"));
    try testing.expect(ctx.delay_thread == null);
    try testing.expect(!cap.called);
    try testing.expectEqual(@as(usize, 1), ctx.jobs.items.len);
}

test "handlePause: pauses the queue without pausing the print" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var mem = MemStore.init(a);
    defer mem.deinit();

    var bus: NotifyBus = undefined;
    var ctx = try JobQueueCtx.init(a, std.testing.io, mem.dataStore(), &bus);
    defer ctx.deinit();

    var cap = TestDispatchCapture{};
    ctx.setKlippyDispatch(@ptrCast(&cap), &TestDispatchCapture.handler);

    // job_queue.py pause_queue sends nothing to Klippy.
    const result = try handlePause(@ptrCast(&ctx), .null, a);
    try testing.expectEqualStrings("paused", result.object.get("queue_state").?.string);
    try testing.expect(!cap.called);
}

test "a pause, an abort or a shutdown while the print macro runs does not start the job twice" {
    const JE = @import("job_state.zig").JobEvent;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]enum { pause, abort, shutdown, pause_and_start }{ .pause, .abort, .shutdown, .pause_and_start }) |event| {
        var mem = MemStore.init(a);
        defer mem.deinit();
        var bus: NotifyBus = undefined;
        var ctx = try JobQueueCtx.init(testing.allocator, testing.io, mem.dataStore(), &bus);
        defer ctx.deinit();
        var cap = TestDispatchCapture{ .gate_io = testing.io };
        ctx.setKlippyDispatch(&cap, TestDispatchCapture.handler);
        defer cap.release.set(testing.io);
        ctx.setAutomaticTransition(true);
        _ = try handlePostJob(&ctx, try mkParams(a, "{\"filenames\":[\"one.gcode\",\"two.gcode\"]}"), a);
        _ = try handleStart(&ctx, .null, a);
        try testing.expect(sleep.untilStopped(testing.io, .fromSeconds(5), &cap.entered));
        switch (event) {
            .pause, .pause_and_start => _ = try handlePause(&ctx, .null, a),
            .abort => ctx.onJobStateChanged(JE.cancelled, .empty, .empty),
            .shutdown => ctx.onKlippyShutdown(),
        }
        try testing.expect(ctx.queueStateEql("paused"));
        if (event == .pause_and_start) {
            const response = try handleStart(&ctx, .null, a);
            try testing.expectEqualStrings("starting", response.object.get("queue_state").?.string);
        }
        cap.release.set(testing.io);
        if (ctx.delay_thread) |*worker| worker.await(testing.io);
        ctx.delay_thread = null;
        try testing.expectEqual(1, cap.call_count);
        try testing.expectEqual(1, ctx.jobs.items.len);
        try testing.expectEqualStrings("two.gcode", ctx.jobs.items[0].filename);
        try testing.expectEqualStrings(if (event == .pause_and_start) "ready" else "paused", ctx.queue_state);
        const stored = (try mem.dataStore().getItem(a, ns_queue, queue_key)).?;
        try testing.expectEqual(1, stored.object.get("queued_jobs").?.array.items.len);
    }
}

test "a load whose print macro failed does not pause a later start" {
    const Fixture = struct {
        var queue: *JobQueueCtx = undefined;
        var restarted: bool = undefined;
        fn send(_: *anyopaque, _: []const u8, _: std.json.Value, alloc: std.mem.Allocator) anyerror!std.json.Value {
            _ = try handlePause(queue, .null, alloc);
            return error.KlippyError;
        }
        /// Runs last in the load. Does what handleStart does before it joins the worker.
        fn swap(_: ?*anyopaque, new: std.Io.CancelProtection) std.Io.CancelProtection {
            if (new == .unblocked) {
                queue.lockJobs();
                defer queue.unlockJobs();
                restarted = !queue.start_pending and std.mem.eql(u8, queue.queue_state, "paused");
                queue.queue_state = "loading";
            }
            return .unblocked;
        }
    };
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var mem = MemStore.init(arena.allocator());
    defer mem.deinit();
    var vtable = testing.io.vtable.*;
    vtable.swapCancelProtection = Fixture.swap;
    var bus: NotifyBus = undefined;
    var ctx = try JobQueueCtx.init(testing.allocator, .{ .userdata = testing.io.userdata, .vtable = &vtable }, mem.dataStore(), &bus);
    defer ctx.deinit();
    Fixture.queue = &ctx;
    Fixture.restarted = false;
    ctx.setKlippyDispatch(&ctx, Fixture.send);
    _ = try handlePostJob(&ctx, try mkParams(arena.allocator(), "{\"filenames\":[\"one.gcode\"]}"), arena.allocator());
    ctx.queue_state = "loading";
    ctx.dispatchNextJob(false);
    try testing.expect(Fixture.restarted);
    try testing.expectEqualStrings("loading", ctx.queue_state);
    try testing.expectEqual(1, ctx.jobs.items.len);
}

test "a pause under Core returns while the worker waits for Core to send a script" {
    const net = std.Io.net;
    const KlippyCtx = @import("klippy_connection.zig").KlippyCtx;
    const io = testing.io;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]bool{ false, true }) |with_transition| {
        var core = NullCore.init();
        var conns = NullConns.init(testing.allocator, &core);
        defer conns.deinit(io);
        var bus = NotifyBus.init(&core, &conns);
        var klippy = try KlippyCtx.init(testing.allocator, &bus);
        defer klippy.deinit();
        klippy.setIo(io);
        var listener = try (try net.IpAddress.parse("127.0.0.1", 0)).listen(io, .{});
        defer listener.deinit(io);
        klippy.stream = try listener.socket.address.connect(io, .{ .mode = .stream });
        const peer = try listener.accept(io);
        defer peer.close(io);
        klippy.connected.store(true, .release);
        var mem = MemStore.init(a);
        defer mem.deinit();
        var ctx = try JobQueueCtx.init(testing.allocator, io, mem.dataStore(), &bus);
        defer ctx.deinit();
        ctx.setKlippyDispatch(&klippy, struct {
            fn send(k: *anyopaque, method: []const u8, params: std.json.Value, alloc: std.mem.Allocator) anyerror!std.json.Value {
                return @as(*KlippyCtx, @ptrCast(@alignCast(k))).requestOffCore(method, params, alloc);
            }
        }.send);
        ctx.setTransitionConfig(if (with_transition) "G28" else null, 0);
        _ = try handlePostJob(&ctx, try mkParams(a, "{\"filenames\":[\"one.gcode\"]}"), a);
        // The handler that pauses holds Core.
        core.lock(io);
        ctx.setQueueState("loading");
        _ = ctx.scheduleNextJobDispatch(.transition);
        var never: std.Io.Event = .unset;
        for (0..5000) |_| {
            // The worker has come to its wait for Core.
            if (core.mutex.state.load(.acquire) == .contended) break;
            _ = sleep.untilStopped(io, .fromMilliseconds(1), &never);
        } else return error.TestTimeout;
        var done: std.Io.Event = .unset;
        var task = try io.concurrent(struct {
            fn run(c: *JobQueueCtx, clock_io: std.Io, event: *std.Io.Event) void {
                c.pauseLoad();
                event.set(clock_io);
            }
        }.run, .{ &ctx, io, &done });
        const finished = sleep.untilStopped(io, .fromSeconds(3), &done);
        core.unlock(io);
        task.await(io);
        try testing.expect(finished);
    }
}

test "handleStart: does not dispatch when not wired" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var mem = MemStore.init(a);
    defer mem.deinit();

    var bus: NotifyBus = undefined;
    var ctx = try JobQueueCtx.init(a, std.testing.io, mem.dataStore(), &bus);
    defer ctx.deinit();

    try ctx.jobs.append(ctx.gpa, .{
        .filename = try a.dupe(u8, "printme.gcode"),
        .job_id = try a.dupe(u8, "JOB003"),
        .time_added = 300.0,
    });

    // No dispatch wired — handleStart should still work, just not dispatch.
    const result = try handleStart(@ptrCast(&ctx), .null, a);
    try testing.expectEqualStrings("paused", result.object.get("queue_state").?.string);
    try testing.expect(ctx.delay_thread == null);
}

test "setTransitionConfig: stores gcode and delay" {
    var mem = MemStore.init(testing.allocator);
    defer mem.deinit();
    var bus: NotifyBus = undefined;
    var ctx = try JobQueueCtx.init(testing.allocator, std.testing.io, mem.dataStore(), &bus);
    defer ctx.deinit();

    try testing.expect(ctx.transition_gcode == null);
    try testing.expect(ctx.transition_delay == 0.01);

    ctx.setTransitionConfig("G28", 2.5);
    try testing.expectEqualStrings("G28", ctx.transition_gcode.?);
    try testing.expect(ctx.transition_delay == 2.5);

    ctx.setTransitionConfig(null, 0.0);
    try testing.expect(ctx.transition_gcode == null);
    try testing.expect(ctx.transition_delay == 0.0);
}

test "dispatchNextJob: injects transition gcode when configured" {
    var mem = MemStore.init(testing.allocator);
    defer mem.deinit();
    var bus: NotifyBus = undefined;
    var ctx = try JobQueueCtx.init(testing.allocator, std.testing.io, mem.dataStore(), &bus);
    defer ctx.deinit();

    const fname = try testing.allocator.dupe(u8, "job.gcode");
    const jid = try testing.allocator.dupe(u8, "JOB100");
    try ctx.jobs.append(ctx.gpa, .{ .filename = fname, .job_id = jid, .time_added = 400.0 });

    ctx.setTransitionConfig("G28", 0.0);

    var cap = TestDispatchCapture{};
    ctx.setKlippyDispatch(@ptrCast(&cap), &TestDispatchCapture.handler);

    ctx.queue_state = "loading";
    ctx.dispatchNextJob(true);

    try testing.expect(cap.called);
    // Two dispatches: transition gcode, then print file.
    try testing.expectEqual(@as(usize, 2), cap.call_count);
    try testing.expectEqualStrings("gcode/script", cap.method); // last call = print file
    try testing.expectEqualStrings("paused", ctx.queue_state); // queue now empty
}

test "dispatchNextJob: no transition gcode when not configured" {
    var mem = MemStore.init(testing.allocator);
    defer mem.deinit();
    var bus: NotifyBus = undefined;
    var ctx = try JobQueueCtx.init(testing.allocator, std.testing.io, mem.dataStore(), &bus);
    defer ctx.deinit();

    const fname = try testing.allocator.dupe(u8, "job.gcode");
    const jid = try testing.allocator.dupe(u8, "JOB101");
    try ctx.jobs.append(ctx.gpa, .{ .filename = fname, .job_id = jid, .time_added = 500.0 });

    var cap = TestDispatchCapture{};
    ctx.setKlippyDispatch(@ptrCast(&cap), &TestDispatchCapture.handler);

    ctx.queue_state = "loading";
    ctx.dispatchNextJob(true);

    try testing.expect(cap.called);
    try testing.expectEqual(@as(usize, 1), cap.call_count);
    try testing.expectEqualStrings("gcode/script", cap.method);
}

test "dispatchNextJob: transition with empty gcode string is no-op" {
    var mem = MemStore.init(testing.allocator);
    defer mem.deinit();
    var bus: NotifyBus = undefined;
    var ctx = try JobQueueCtx.init(testing.allocator, std.testing.io, mem.dataStore(), &bus);
    defer ctx.deinit();

    const fname = try testing.allocator.dupe(u8, "job.gcode");
    const jid = try testing.allocator.dupe(u8, "JOB102");
    try ctx.jobs.append(ctx.gpa, .{ .filename = fname, .job_id = jid, .time_added = 600.0 });

    ctx.setTransitionConfig("", 0.0);

    var cap = TestDispatchCapture{};
    ctx.setKlippyDispatch(@ptrCast(&cap), &TestDispatchCapture.handler);

    ctx.queue_state = "loading";
    ctx.dispatchNextJob(true);

    try testing.expect(cap.called);
    try testing.expectEqual(@as(usize, 1), cap.call_count); // empty gcode skipped
}

test "onJobStateChanged complete: auto-advances and dispatches next" {
    var bus: NotifyBus = undefined;
    var ctx = try JobQueueCtx.init(std.heap.smp_allocator, std.testing.io, NoopStore.store(), &bus);
    defer ctx.deinit();

    // Queue two jobs.
    const fname1 = try ctx.gpa.dupe(u8, "job1.gcode");
    const jid1 = try ctx.gpa.dupe(u8, "JOB010");
    try ctx.jobs.append(ctx.gpa, .{ .filename = fname1, .job_id = jid1, .time_added = 10.0 });

    const fname2 = try ctx.gpa.dupe(u8, "job2.gcode");
    const jid2 = try ctx.gpa.dupe(u8, "JOB011");
    try ctx.jobs.append(ctx.gpa, .{ .filename = fname2, .job_id = jid2, .time_added = 20.0 });

    var cap = TestDispatchCapture{};
    ctx.setKlippyDispatch(@ptrCast(&cap), &TestDispatchCapture.handler);
    ctx.setAutomaticTransition(true);
    ctx.queue_state = "ready";

    // Simulate the current job completing.
    ctx.onJobStateChanged(JobEvent.complete, .empty, .empty);
    // Auto-advance dispatch runs on a worker thread now; join before asserting.
    if (ctx.delay_thread) |*th| {
        th.await(ctx.clock_io);
        ctx.delay_thread = null;
    }
    // The front job was loaded and removed; one remains, so the queue waits ready.
    try testing.expectEqual(@as(usize, 1), ctx.jobs.items.len);
    try testing.expectEqualStrings("job2.gcode", ctx.jobs.items[0].filename);
    try testing.expectEqualStrings("ready", ctx.queue_state);
    try testing.expect(cap.called);
    try testing.expectEqualStrings("gcode/script", cap.method);
}

test "onJobStateChanged complete: default (automatic off) does NOT auto-advance" {
    var mem = MemStore.init(testing.allocator);
    defer mem.deinit();
    var bus: NotifyBus = undefined;
    var ctx = try JobQueueCtx.init(testing.allocator, std.testing.io, mem.dataStore(), &bus);
    defer ctx.deinit();

    const fname1 = try testing.allocator.dupe(u8, "job1.gcode");
    const jid1 = try testing.allocator.dupe(u8, "JOB010");
    try ctx.jobs.append(ctx.gpa, .{ .filename = fname1, .job_id = jid1, .time_added = 10.0 });
    const fname2 = try testing.allocator.dupe(u8, "job2.gcode");
    const jid2 = try testing.allocator.dupe(u8, "JOB011");
    try ctx.jobs.append(ctx.gpa, .{ .filename = fname2, .job_id = jid2, .time_added = 20.0 });

    var cap = TestDispatchCapture{};
    ctx.setKlippyDispatch(@ptrCast(&cap), &TestDispatchCapture.handler);
    // automatic_transition defaults to false → no dispatch on completion.

    ctx.queue_state = "ready";
    ctx.onJobStateChanged(JobEvent.complete, .empty, .empty);
    try testing.expect(ctx.delay_thread == null);
    try testing.expectEqual(@as(usize, 2), ctx.jobs.items.len); // nothing removed
    try testing.expectEqualStrings("ready", ctx.queue_state);
    try testing.expect(!cap.called); // no auto-advance dispatch
}

test "onJobStateChanged complete: a paused queue keeps its jobs after a manual print" {
    var mem = MemStore.init(testing.allocator);
    defer mem.deinit();
    var bus: NotifyBus = undefined;
    var ctx = try JobQueueCtx.init(testing.allocator, std.testing.io, mem.dataStore(), &bus);
    defer ctx.deinit();

    const fname = try testing.allocator.dupe(u8, "queued.gcode");
    const jid = try testing.allocator.dupe(u8, "JOB020");
    try ctx.jobs.append(ctx.gpa, .{ .filename = fname, .job_id = jid, .time_added = 30.0 });

    var cap = TestDispatchCapture{};
    ctx.setKlippyDispatch(@ptrCast(&cap), &TestDispatchCapture.handler);
    ctx.setAutomaticTransition(true);

    // The user paused the queue and printed another file by hand.
    ctx.onJobStateChanged(JobEvent.complete, .empty, .empty);

    try testing.expect(ctx.delay_thread == null);
    try testing.expectEqual(@as(usize, 1), ctx.jobs.items.len);
    try testing.expectEqualStrings("paused", ctx.queue_state);
    try testing.expect(!cap.called);
}

const JobEvent = @import("job_state.zig").JobEvent;

// --- Fuzz tests ---

test "fuzz dispatchNextJob/setKlippyDispatch/onJobStateChanged: never panics" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
            defer threaded.deinit();
            const io = threaded.io();
            var bus: NotifyBus = undefined;
            var ctx = JobQueueCtx.init(std.heap.smp_allocator, io, NoopStore.store(), &bus) catch return;
            defer ctx.deinit();

            var cap = TestDispatchCapture{};
            ctx.setKlippyDispatch(@ptrCast(&cap), &TestDispatchCapture.handler);

            var buf: [8]u8 = undefined;
            smith.bytesWithHash(&buf, 0);

            // Optionally add a job.
            if (buf[0] & 1 == 0) {
                const fname = ctx.gpa.dupe(u8, "fuzz.gcode") catch return;
                const jid = ctx.gpa.dupe(u8, "FUZZ01") catch return;
                ctx.jobs.append(ctx.gpa, .{ .filename = fname, .job_id = jid, .time_added = 100.0 }) catch return;
            }

            // Exercise dispatch from every state.
            const states = [_][]const u8{ "paused", "ready", "loading", "starting" };
            ctx.queue_state = states[buf[2] % states.len];
            ctx.setAutomaticTransition(buf[3] & 1 == 0);
            ctx.dispatchNextJob(buf[4] & 1 == 0);

            // Exercise state transitions.
            const events = [_]JobEvent{ .standby, .started, .paused, .resumed, .complete, .@"error", .cancelled, .other };
            ctx.onJobStateChanged(events[buf[1] % events.len], .empty, .empty);
        }
    }.run, .{});
}

test "fuzz handlePostJob: never panics" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
            defer arena.deinit();
            const a = arena.allocator();

            var mem = MemStore.init(a);
            defer mem.deinit();
            var core = NullCore.init();
            var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
            defer threaded.deinit();
            const io = threaded.io();
            var conns = NullConns.init(a, &core);
            defer conns.deinit(io);
            var bus = NotifyBus.init(&core, &conns);
            var ctx = JobQueueCtx.init(a, std.testing.io, mem.dataStore(), &bus) catch return;
            defer ctx.deinit();

            var buf: [8]u8 = undefined;
            smith.bytesWithHash(&buf, 0);
            const strs = [_][]const u8{
                "{}",
                "{\"filenames\":[\"a.gcode\"]}",
                "{\"filenames\":[\"a.gcode\"],\"reset\":true}",
                "null",
                "{\"filenames\":[]}",
            };
            const p = std.json.parseFromSlice(std.json.Value, a, strs[buf[0] % strs.len], .{}) catch return;
            _ = handlePostJob(@ptrCast(&ctx), p.value, a) catch {};
        }
    }.run, .{});
}

test "fuzz handleDeleteJob: never panics" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
            defer arena.deinit();
            const a = arena.allocator();

            var mem = MemStore.init(a);
            defer mem.deinit();
            var core = NullCore.init();
            var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
            defer threaded.deinit();
            const io = threaded.io();
            var conns = NullConns.init(a, &core);
            defer conns.deinit(io);
            var bus = NotifyBus.init(&core, &conns);
            var ctx = JobQueueCtx.init(a, std.testing.io, mem.dataStore(), &bus) catch return;
            defer ctx.deinit();

            var buf: [8]u8 = undefined;
            smith.bytesWithHash(&buf, 0);
            const strs = [_][]const u8{
                "{}",
                "{\"all\":true}",
                "{\"job_ids\":[\"AAAA\"]}",
                "null",
            };
            const p = std.json.parseFromSlice(std.json.Value, a, strs[buf[0] % strs.len], .{}) catch return;
            _ = handleDeleteJob(@ptrCast(&ctx), p.value, a) catch {};
        }
    }.run, .{});
}

test "fuzz handleJump: never panics" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
            defer arena.deinit();
            const a = arena.allocator();

            var mem = MemStore.init(a);
            defer mem.deinit();
            var core = NullCore.init();
            var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
            defer threaded.deinit();
            const io = threaded.io();
            var conns = NullConns.init(a, &core);
            defer conns.deinit(io);
            var bus = NotifyBus.init(&core, &conns);
            var ctx = JobQueueCtx.init(a, std.testing.io, mem.dataStore(), &bus) catch return;
            defer ctx.deinit();

            var buf: [8]u8 = undefined;
            smith.bytesWithHash(&buf, 0);
            const strs = [_][]const u8{
                "{}",
                "{\"job_id\":\"AAAA\"}",
                "{\"job_id\":\"0000000000000001\"}",
                "null",
            };
            const p = std.json.parseFromSlice(std.json.Value, a, strs[buf[0] % strs.len], .{}) catch return;
            _ = handleJump(@ptrCast(&ctx), p.value, a) catch {};
        }
    }.run, .{});
}

test "fuzz handleStatus: never panics" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
            defer arena.deinit();
            const a = arena.allocator();

            var mem = MemStore.init(a);
            defer mem.deinit();
            var core = NullCore.init();
            var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
            defer threaded.deinit();
            const io = threaded.io();
            var conns = NullConns.init(a, &core);
            defer conns.deinit(io);
            var bus = NotifyBus.init(&core, &conns);
            var ctx = JobQueueCtx.init(a, std.testing.io, mem.dataStore(), &bus) catch return;
            defer ctx.deinit();

            var buf: [8]u8 = undefined;
            smith.bytesWithHash(&buf, 0);
            // Optionally populate the queue.
            if (buf[0] & 1 == 0) {
                ctx.jobs.append(ctx.gpa, .{ .filename = a.dupe(u8, "fuzz.gcode") catch return, .job_id = a.dupe(u8, "FUZZ01") catch return, .time_added = 100.0 }) catch return;
            }
            _ = handleStatus(@ptrCast(&ctx), .null, a) catch {};
        }
    }.run, .{});
}

test "fuzz handlePause: never panics" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
            defer arena.deinit();
            const a = arena.allocator();

            var mem = MemStore.init(a);
            defer mem.deinit();
            var core = NullCore.init();
            // capture dispatch calls
            var cap = TestDispatchCapture{};
            var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
            defer threaded.deinit();
            const io = threaded.io();
            var conns = NullConns.init(a, &core);
            defer conns.deinit(io);
            var bus = NotifyBus.init(&core, &conns);
            var ctx = JobQueueCtx.init(a, std.testing.io, mem.dataStore(), &bus) catch return;
            defer ctx.deinit();
            ctx.setKlippyDispatch(@ptrCast(&cap), &TestDispatchCapture.handler);

            var buf: [8]u8 = undefined;
            smith.bytesWithHash(&buf, 0);
            if (buf[0] & 1 == 0) {
                ctx.jobs.append(ctx.gpa, .{ .filename = a.dupe(u8, "fuzz.gcode") catch return, .job_id = a.dupe(u8, "FUZZ01") catch return, .time_added = 100.0 }) catch return;
            }
            _ = handlePause(@ptrCast(&ctx), .null, a) catch {};
        }
    }.run, .{});
}

test "fuzz handleStart: never panics" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
            defer arena.deinit();
            const a = arena.allocator();

            var cap = TestDispatchCapture{};
            var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
            defer threaded.deinit();
            const io = threaded.io();
            var bus: NotifyBus = undefined;
            var ctx = JobQueueCtx.init(std.heap.smp_allocator, io, NoopStore.store(), &bus) catch return;
            defer ctx.deinit();
            ctx.setKlippyDispatch(@ptrCast(&cap), &TestDispatchCapture.handler);

            var buf: [8]u8 = undefined;
            smith.bytesWithHash(&buf, 0);
            if (buf[0] & 1 == 0) {
                ctx.jobs.append(ctx.gpa, .{ .filename = ctx.gpa.dupe(u8, "fuzz.gcode") catch return, .job_id = ctx.gpa.dupe(u8, "FUZZ01") catch return, .time_added = 100.0 }) catch return;
            }
            _ = handleStart(@ptrCast(&ctx), .null, a) catch {};
        }
    }.run, .{});
}

test "fuzz handleJobDispatch: never panics" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
            defer arena.deinit();
            const a = arena.allocator();

            var mem = MemStore.init(a);
            defer mem.deinit();
            var core = NullCore.init();
            var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
            defer threaded.deinit();
            const io = threaded.io();
            var conns = NullConns.init(a, &core);
            defer conns.deinit(io);
            var bus = NotifyBus.init(&core, &conns);
            var ctx = JobQueueCtx.init(a, std.testing.io, mem.dataStore(), &bus) catch return;
            defer ctx.deinit();

            var buf: [8]u8 = undefined;
            smith.bytesWithHash(&buf, 0);
            const strs = [_][]const u8{
                "{}",
                "{\"method\":\"status\"}",
                "{\"method\":\"start\"}",
                "{\"method\":\"pause\"}",
                "{\"method\":\"delete_job\"}",
                "{\"method\":\"jump\"}",
                "{\"method\":\"post_job\"}",
                "null",
            };
            const p = std.json.parseFromSlice(std.json.Value, a, strs[buf[0] % strs.len], .{}) catch return;
            _ = handleJobDispatch(@ptrCast(&ctx), p.value, a) catch {};
        }
    }.run, .{});
}

test "genJobId: same-nanosecond calls differ by seq suffix" {
    const a = std.testing.allocator;
    const id0 = try genJobId(std.testing.io, a, 0);
    defer a.free(id0);
    const id1 = try genJobId(std.testing.io, a, 1);
    defer a.free(id1);
    try std.testing.expectEqual(@as(usize, 20), id0.len);
    try std.testing.expect(!std.mem.eql(u8, id0, id1));
}

test "persisted queue loading cleans up partial jobs and rejects non-string fields" {
    var db = try @import("../store/sqlite_store.zig").SqliteStore.open(testing.io, ":memory:");
    defer db.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const value = try std.json.parseFromSliceLeaky(std.json.Value, alloc,
        \\{"queued_jobs":[{"filename":"benchy.gcode","job_id":"one"},{"filename":2,"job_id":"bad"},{"filename":"bad.gcode","job_id":3}]}
    , .{});
    try db.insertItem(alloc, ns_queue, queue_key, value);
    var bus: NotifyBus = undefined;
    var baseline = testing.FailingAllocator.init(testing.allocator, .{});
    // A queue persisted mid-load restarts paused (job_queue.py starts paused).
    try db.insertItem(alloc, ns_queue, queue_key ++ ".queue_state", .{ .string = "loading" });
    var complete = try JobQueueCtx.init(baseline.allocator(), testing.io, db.dataStore(), &bus);
    try testing.expectEqualStrings("paused", complete.queue_state);
    const count = baseline.alloc_index;
    try testing.expectEqual(@as(usize, 1), complete.jobs.items.len);
    complete.deinit();
    for (0..count) |index| {
        var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = index });
        if (JobQueueCtx.init(failing.allocator(), testing.io, db.dataStore(), &bus)) |loaded| {
            var ctx = loaded;
            ctx.deinit();
        } else |err| try testing.expectEqual(error.OutOfMemory, err);
        try testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
    }
}

test "persisted queue loading skips empty and duplicate job_ids" {
    var db = try @import("../store/sqlite_store.zig").SqliteStore.open(testing.io, ":memory:");
    defer db.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    // Empty filename/id rows and a second row reusing job_id "one" cannot be
    // addressed unambiguously by delete/jump/load; only the first "one"
    // reconstitutes, with a non-finite time_added normalized to 0.
    const value = try std.json.parseFromSliceLeaky(std.json.Value, alloc,
        \\{"queued_jobs":[{"filename":"","job_id":"emptyfn"},{"filename":"a.gcode","job_id":""},{"filename":"b.gcode","job_id":"one","time_added":1e999},{"filename":"c.gcode","job_id":"one"},{"filename":"d.gcode","job_id":"two","time_added":42}]}
    , .{});
    try db.insertItem(alloc, ns_queue, queue_key, value);
    var bus: NotifyBus = undefined;
    var ctx = try JobQueueCtx.init(testing.allocator, testing.io, db.dataStore(), &bus);
    defer ctx.deinit();
    try testing.expectEqual(@as(usize, 2), ctx.jobs.items.len);
    try testing.expectEqualStrings("one", ctx.jobs.items[0].job_id);
    try testing.expectEqualStrings("b.gcode", ctx.jobs.items[0].filename);
    try testing.expectEqual(@as(f64, 0), ctx.jobs.items[0].time_added);
    try testing.expectEqualStrings("two", ctx.jobs.items[1].job_id);
    try testing.expectEqual(@as(f64, 42), ctx.jobs.items[1].time_added);
}

test "post_job allocation failures preserve the complete existing queue" {
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn run(alloc: std.mem.Allocator) !void {
            var db = try @import("../store/sqlite_store.zig").SqliteStore.open(testing.io, ":memory:");
            defer db.deinit();
            var bus: NotifyBus = undefined;
            var ctx = try JobQueueCtx.init(alloc, testing.io, db.dataStore(), &bus);
            defer ctx.deinit();
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            const first = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"filenames\":[\"original.gcode\"]}", .{});
            _ = try handlePostJob(@ptrCast(&ctx), first, a);
            const replacement = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"filenames\":[\"one.gcode\",\"two.gcode\"],\"reset\":true}", .{});
            _ = handlePostJob(@ptrCast(&ctx), replacement, a) catch |err| {
                try testing.expectEqual(@as(usize, 1), ctx.jobs.items.len);
                try testing.expectEqualStrings("original.gcode", ctx.jobs.items[0].filename);
                return err;
            };
            try testing.expectEqual(@as(usize, 2), ctx.jobs.items.len);
            try testing.expectEqualStrings("one.gcode", ctx.jobs.items[0].filename);
            try testing.expectEqualStrings("two.gcode", ctx.jobs.items[1].filename);
        }
    }.run, .{});
}

test "handlePostJob: a retried keyed reset queues nothing again" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var mem = MemStore.init(a);
    defer mem.deinit();
    var bus: NotifyBus = undefined;
    var ctx = try JobQueueCtx.init(testing.allocator, testing.io, mem.dataStore(), &bus);
    defer ctx.deinit();
    const reset = try mkParams(a, "{\"filenames\":[\"a.gcode\",\"b.gcode\"],\"reset\":true,\"_idempotency_key\":\"op\"}");
    _ = try handlePostJob(&ctx, reset, a);
    // The first file was printed before the client retried.
    var printed = ctx.jobs.orderedRemove(0);
    printed.deinit(testing.allocator);
    const retried = try handlePostJob(&ctx, reset, a);
    const jobs = retried.object.get("queued_jobs").?.array.items;
    try testing.expectEqual(@as(usize, 1), jobs.len);
    try testing.expectEqualStrings("b.gcode", jobs[0].object.get("filename").?.string);
    // Another key, or body ids, still replaces the queue.
    for ([_][]const u8{ "\"_idempotency_key\":\"next\"", "\"job_ids\":[\"op:0:a.gcode\"]", "\"job_ids\":[\"op:0:a.gcode\"]" }) |keys| {
        const result = try handlePostJob(&ctx, try mkParams(a, try a.print("{{\"filenames\":[\"a.gcode\"],\"reset\":true,{s}}}", .{keys})), a);
        try testing.expectEqualStrings("a.gcode", result.object.get("queued_jobs").?.array.items[0].object.get("filename").?.string);
    }
    // The ledger holds the end of a request with more files than keys.
    const names: [max_post_keys + 2][]const u8 = @splat("a.gcode");
    const many = try mkParams(a, try a.print("{{\"filenames\":{s},\"reset\":true,\"_idempotency_key\":\"many\"}}", .{try std.json.Stringify.valueAlloc(a, names, .{})}));
    _ = try handlePostJob(&ctx, many, a);
    printed = ctx.jobs.orderedRemove(0);
    printed.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, max_post_keys + 1), (try handlePostJob(&ctx, many, a)).object.get("queued_jobs").?.array.items.len);
}

test "fuzz hasPostKeys and forgetPostKey: agree with a search of the ledger" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *testing.Smith) !void {
            var bus: NotifyBus = undefined;
            var mem = MemStore.init(testing.allocator);
            defer mem.deinit();
            var ctx = try JobQueueCtx.init(testing.allocator, testing.io, mem.dataStore(), &bus);
            defer ctx.deinit();
            const names = [_][]const u8{ "a", "b", "c", "d" };
            const used = smith.valueRangeAtMostWithHash(u8, 0, 15, 0);
            const asked = smith.valueRangeAtMostWithHash(u8, 0, 15, 1);
            var keys: [4][]const u8 = undefined;
            var len: usize = 0;
            for (names, 0..) |name, i| {
                const bit = @as(u8, 1) << @intCast(i);
                if (used & bit != 0) try ctx.post_keys.append(testing.allocator, try testing.allocator.dupe(u8, name));
                if (asked & bit != 0) {
                    keys[len] = name;
                    len += 1;
                }
            }
            try testing.expectEqual(asked & ~used == 0, ctx.hasPostKeys(keys[0..len]));
            for (keys[0..len]) |key| {
                ctx.forgetPostKey(key);
                try testing.expect(!ctx.hasPostKeys(&.{key}));
            }
            try testing.expectEqual(@as(usize, @popCount(used & ~asked)), ctx.post_keys.items.len);
        }
    }.run, .{});
}

test "regression: full queue replay with same client job_ids does not re-enqueue" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var mem = MemStore.init(a);
    defer mem.deinit();
    var core = NullCore.init();
    var conns = NullConns.init(a, &core);
    defer conns.deinit(std.testing.io);
    var bus = NotifyBus.init(&core, &conns);
    var ctx = try JobQueueCtx.init(a, std.testing.io, mem.dataStore(), &bus);
    defer ctx.deinit();

    const p = try mkParams(a, "{\"filenames\":[\"a.gcode\"],\"job_ids\":[\"op-1\"]}");
    _ = try handlePostJob(&ctx, p, a);
    for (1..max_queued_jobs) |i| {
        try ctx.jobs.append(a, .{ .filename = try a.dupe(u8, "b"), .job_id = try a.print("other-{d}", .{i}), .time_added = 1 });
    }
    _ = try handlePostJob(&ctx, p, a);
    try testing.expectEqual(max_queued_jobs, ctx.jobs.items.len);
}
test "post_job keyed allocation failures preserve the complete existing queue" {
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn run(alloc: std.mem.Allocator) !void {
            var db = try @import("../store/sqlite_store.zig").SqliteStore.open(testing.io, ":memory:");
            defer db.deinit();
            var bus: NotifyBus = undefined;
            var ctx = try JobQueueCtx.init(alloc, testing.io, db.dataStore(), &bus);
            defer ctx.deinit();
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            const first = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"filenames\":[\"original.gcode\"]}", .{});
            _ = try handlePostJob(@ptrCast(&ctx), first, a);
            const replacement = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"filenames\":[\"one.gcode\",\"dup\",\"two.gcode\"],\"job_ids\":[\"a\",\"a\",\"b\"],\"reset\":true}", .{});
            _ = handlePostJob(@ptrCast(&ctx), replacement, a) catch |err| {
                try testing.expectEqual(@as(usize, 1), ctx.jobs.items.len);
                try testing.expectEqual(@as(usize, 0), ctx.post_keys.items.len);
                try testing.expectEqualStrings("original.gcode", ctx.jobs.items[0].filename);
                return err;
            };
            try testing.expectEqual(@as(usize, 2), ctx.jobs.items.len);
            try testing.expectEqualStrings("one.gcode", ctx.jobs.items[0].filename);
            try testing.expectEqualStrings("two.gcode", ctx.jobs.items[1].filename);
        }
    }.run, .{});
}
