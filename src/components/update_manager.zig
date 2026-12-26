//! machine.update.* component (mirrors `update_manager/update_manager.py`):
//!   GET  /machine/update/status    → machine.update.status
//!   POST /machine/update/refresh   → machine.update.refresh
//!   POST /machine/update/upgrade   → machine.update.upgrade
//!   POST /machine/update/full      → machine.update.full
//!   POST /machine/update/moonraker → machine.update.moonraker
//!   POST /machine/update/klipper   → machine.update.klipper
//!   POST /machine/update/system    → machine.update.system
//!   POST /machine/update/client    → machine.update.client
//!   POST /machine/update/recover   → machine.update.recover
//!   POST /machine/update/rollback  → machine.update.rollback
//!
//! Commands: git runs when `io` is set and source has `repo_path` (`refresh`
//! fetches `origin --prune`; `update`/`recover`/`rollback` run their handler
//! steps). `apt-get`/`pip` require an installed `shell` runner (none in daemon →
//! `error.NoPackageProvider`). Handlers return `"ok"` and emit
//! `notify_update_response` (`{application, proc_id, message, complete}`).
//! `refresh`/`status(refresh=true)` emit `notify_update_refreshed`
//! (`{...rate_limit_stats, version_info, busy}`). Tests use temp repos only.
//!
//! Commands run off Core, serialized by `commands`; notifications use `bus.emit`
//! after releasing `commands` (no-op until `setIo`). `status`/`refresh` return
//! Moonraker's `version_info` shape (unknown/default fields when no live state).

const std = @import("std");
const util_alloc = @import("../util/alloc.zig");
const webreq = @import("../json/params.zig");
const error_text = @import("../util/error_text.zig");
const python_repr = @import("../util/python_repr.zig");
const sleep = @import("../util/sleep.zig");
const clock = @import("../util/clock.zig");
const unicode_case = @import("../util/unicode_case.zig");
const registry = @import("../server/registry.zig");
const notify = @import("../server/notify.zig");
const config_helper = @import("../config/confighelper.zig");
const DataStore = @import("../store/datastore.zig").DataStore;
const NotifyBus = @import("../server/notify.zig").NotifyBus;
const process = @import("../util/process.zig");
const turn = @import("../server/turn.zig");
const net_update = @import("update_net.zig");
const http_get = @import("http_get.zig");

const update_source = @import("update_source.zig");

pub const Source = update_source.Source;
pub const SourceType = update_source.SourceType;
pub const default_sources = update_source.default_sources;
pub const sourcesFromConfig = update_source.sourcesFromConfig;

const Registry = registry.Registry;
const status_refresh_interval_s = 60;
const net_cache_namespace: [:0]const u8 = "phobos_update_cache";
extern fn phobos_local_hour(seconds: i64, hour: *c_int) c_int;

fn localHour(seconds: i64) !i64 {
    var hour: c_int = undefined;
    if (phobos_local_hour(seconds, &hour) != 0) return error.LocalTimeUnavailable;
    return hour;
}

// --- Context ---

/// `UpdateCtx.updating` during a full update.
const full_update = "full";

pub const UpdateCtx = struct {
    compatibility: @import("../compat.zig").Profile = .moonraker,
    clock_io: std.Io,
    gpa: std.mem.Allocator,
    /// Configured sources. Borrowed; owned by the App (or a test).
    sources: []const Source,
    store: ?DataStore = null,
    bus: ?*NotifyBus,
    /// Live io for notification emission. Set after the event loop starts (via
    /// setIo). Emission is a no-op while absent.
    io: ?std.Io = null,
    /// Git commands serialize outside Core; notifications take Core only after
    /// releasing this mutex.
    commands: std.Io.Mutex = .init,
    last_status_refresh: ?std.Io.Clock.Timestamp = null,
    /// The last status payload as JSON, owned by `gpa`. Answers status requests
    /// while an update or refresh holds `commands`. Null until the first status
    /// and after a mutation.
    status_text: ?[]u8 = null,
    status_mutex: std.Io.Mutex = .init,
    /// Tracks whether an update or recovery is currently in progress.
    busy: std.atomic.Value(bool) = .init(false),
    /// Guards the two fields below, and `busy` while an operation ends.
    queue_mutex: std.Io.Mutex = .init,
    /// Operations that wait for the running one, first come first served.
    waiting: std.DoublyLinkedList = .{},
    /// What a running update works on: a source name, "full" or "".
    updating: []const u8 = "",
    /// Startup environment without inherited Git repository/config overrides.
    /// Owned by this context and immutable once request workers start.
    git_environment: ?std.process.Environ.Map = null,
    /// Optional printing-state check. When it returns true, mutating update
    /// operations are refused (Moonraker: 503 "Update Refused: Klippy is
    /// printing"). Must read an atomic flag without taking Core.
    printing_check: ?*const fn (*anyopaque) bool = null,
    printing_ctx: ?*anyopaque = null,
    /// Runs one shell command. System updates use Moonraker's apt-get lines;
    /// git sources with `requirements` set run `pip install -r`. Null means
    /// no package provider (Moonraker: "Cannot upgrade packages, no provider set").
    shell: ?ShellFn = null,
    shell_ctx: ?*anyopaque = null,
    restart_service: ?*const fn (*anyopaque, std.mem.Allocator, []const u8) anyerror!void = null,
    verify_service: ?*const fn (*anyopaque, std.mem.Allocator, []const u8) anyerror!void = null,
    service_ctx: ?*anyopaque = null,
    /// Schedules in-place daemon self-restart after `[update_manager phobos]`
    /// updates/recovers/rolls back phobos (`managed_services: phobos`).
    self_restart: ?*const fn (*anyopaque) anyerror!void = null,
    self_restart_ctx: ?*anyopaque = null,
    response_handler: ?*const fn (*anyopaque, std.mem.Allocator, std.json.Value) anyerror!void = null,
    response_ctx: ?*anyopaque = null,
    git_failure: ?[]u8 = null,
    failure_mutex: std.Io.Mutex = .init,
    /// Monotonic proc-id of the in-flight mutation. Atomic: `notifyLine` with
    /// proc_id 0 (restart/verify sub-steps) reads it while another off-Core
    /// mutation may be storing a new id.
    operation_proc_id: std.atomic.Value(u32) = .init(0),
    /// Per-context monotonic proc-id counter (1, 2, ... per server run) so
    /// seeded replays emit identical `notify_update_response` bytes (DST).
    proc_counter: std.atomic.Value(u32) = .init(1),
    github_api_base: []const u8 = "https://api.github.com",
    /// GitHub rate-limit headers from last release fetch; `rate_mutex` (leaf
    /// lock, never held across I/O/other locks) prevents torn status reads.
    github_rate_limit: ?i64 = null,
    github_requests_remaining: ?i64 = null,
    github_limit_reset_time: ?i64 = null,
    rate_mutex: std.Io.Mutex = .init,
    /// `[update_manager] enable_auto_refresh`. False does not start a timer
    /// and `tickAutoRefresh` does not refresh. The printer sets this false.
    auto_refresh: bool = false,
    /// Hours between refreshes. Moonraker default 168.
    refresh_interval_hours: i64 = 168,
    /// Inclusive start hour and exclusive end hour in the host's local time.
    refresh_window_start: i64 = 0,
    refresh_window_end: i64 = 5,
    /// Moonraker's first auto-refresh ignores the window. Later ones do not.
    initial_refresh_done: bool = false,
    /// Unix seconds of the last auto-refresh. 0 means never.
    last_auto_refresh_s: i64 = 0,
    refresh_stop: std.Io.Event = .unset,
    refresh_thread: ?std.Thread = null,

    pub const ShellFn = *const fn (*anyopaque, std.mem.Allocator, []const u8) anyerror!void;

    /// Moonraker `_is_within_refresh_window`. A window that wraps midnight
    /// (start > end) matches `hour >= start` or `hour < end`.
    pub fn inRefreshWindow(start: i64, end: i64, hour: i64) bool {
        if (start < end) return hour >= start and hour < end;
        return hour >= start or hour < end;
    }

    /// True when an enabled auto-refresh should run at `hour`.
    /// Disabled stays false. The first due check ignores the window.
    /// Later checks refuse while printing, outside the window, or before
    /// `refresh_interval_hours` have passed.
    pub fn autoRefreshDue(self: *const UpdateCtx, hour: i64, printing: bool) bool {
        if (!self.auto_refresh or printing or self.busy.load(.acquire)) return false;
        if (!self.initial_refresh_done) return true;
        if (!inRefreshWindow(self.refresh_window_start, self.refresh_window_end, hour)) return false;
        const now = clock.wallSecondsInt(self.clock_io);
        const wait_s = self.refresh_interval_hours *| 3600;
        if (wait_s > 0 and self.last_auto_refresh_s > 0 and now < self.last_auto_refresh_s +| wait_s) return false;
        return true;
    }

    /// Record an auto-refresh when one is due at `hour` and return whether it
    /// is. Runs under Core; the caller refreshes after releasing it.
    pub fn tickAutoRefresh(self: *UpdateCtx, hour: i64) bool {
        if (!self.autoRefreshDue(hour, self.isPrinting())) return false;
        self.initial_refresh_done = true;
        self.last_auto_refresh_s = clock.wallSecondsInt(self.clock_io);
        return true;
    }

    /// Repair web and zip installs that a crash or power loss interrupted, then
    /// start the refresh worker when `auto_refresh` is set. Daemon only.
    pub fn startWorkers(self: *UpdateCtx) !void {
        self.repairInstalls();
        if (!self.auto_refresh or self.refresh_thread != null) return;
        self.refresh_stop.reset();
        self.refresh_thread = std.Thread.spawn(.{ .stack_size = 1 << 20 }, autoRefreshThread, .{self}) catch |err| {
            std.log.warn("update auto-refresh worker spawn failed: {s}", .{@errorName(err)});
            return err;
        };
    }

    /// `Target.open` does the repair. A source without an install is not an error.
    fn repairInstalls(self: *UpdateCtx) void {
        const io = self.io orelse return;
        self.commands.lockUncancelable(io);
        defer self.commands.unlock(io);
        var arena = std.heap.ArenaAllocator.init(self.gpa);
        defer arena.deinit();
        for (self.sources) |src| {
            if (src.type != .web and src.type != .zip or src.repo_path.len == 0) continue;
            const target = net_update.Target.open(arena.allocator(), io, src.repo_path, self.gitEnvironment()) catch |err| {
                if (err != error.FileNotFound) std.log.warn("install of update source '{s}' cannot be opened: {s}", .{ src.name, @errorName(err) });
                continue;
            };
            target.close(io);
        }
    }

    /// End and join the auto refresh worker. The caller must not hold Core: the
    /// worker waits for it before each refresh.
    pub fn stopAutoRefresh(self: *UpdateCtx) void {
        self.refresh_stop.set(self.clock_io);
        if (self.refresh_thread) |th| {
            th.join();
            self.refresh_thread = null;
        }
    }

    pub fn setIo(self: *UpdateCtx, io: std.Io) void {
        self.io = io;
    }

    pub fn setGitEnvironment(self: *UpdateCtx, environment: *const std.process.Environ.Map) !void {
        var copy = std.process.Environ.Map.init(self.gpa);
        errdefer copy.deinit();
        for (environment.keys(), environment.values()) |key, value| {
            if (!std.mem.startsWith(u8, key, "GIT_")) try copy.put(key, value);
        }
        if (self.git_environment) |*previous| previous.deinit();
        self.git_environment = copy;
    }

    pub fn setGitEnvironmentFromEnviron(self: *UpdateCtx, environ: std.process.Environ) !void {
        var copy = try environ.createMap(self.gpa);
        errdefer copy.deinit();
        var i: usize = 0;
        while (i < copy.count()) {
            const key = copy.keys()[i];
            if (std.mem.startsWith(u8, key, "GIT_")) {
                _ = copy.swapRemove(key);
            } else {
                i += 1;
            }
        }
        if (self.git_environment) |*previous| previous.deinit();
        self.git_environment = copy;
    }

    pub fn gitEnvironment(self: *const UpdateCtx) ?*const std.process.Environ.Map {
        return if (self.git_environment) |*environment| environment else null;
    }

    pub fn deinit(self: *UpdateCtx) void {
        self.stopAutoRefresh();
        if (self.git_failure) |bytes| self.gpa.free(bytes);
        self.git_failure = null;
        self.keepStatus(null);
        if (self.git_environment) |*environment| environment.deinit();
        self.git_environment = null;
    }

    pub fn beginMutation(self: *UpdateCtx) !void {
        if (self.isPrinting()) return error.UpdateRefusedPrinting;
        if (self.busy.swap(true, .acq_rel)) return error.UpdateBusy;
        self.clearFailure();
    }

    /// Each one keeps a request task: a connection has 16.
    const max_waiting = 8;

    const Waiter = struct {
        node: std.DoublyLinkedList.Node = .{},
        updating: []const u8,
        ready: std.Io.Event = .unset,
    };

    /// Like `beginMutation`, but wait for the running operation to end. The next
    /// request of the connection starts once this one has its place.
    /// `error.UpdateBusy` when the queue is full. `updating` must outlive the
    /// operation.
    fn queueMutation(self: *UpdateCtx, updating: []const u8) !void {
        return self.queueMutationInner(updating, false);
    }

    /// Like `queueMutation`, atomically rejecting duplicate targets or requests
    /// colliding with a running/queued `full_update` under `queue_mutex`.
    fn queueUpdate(self: *UpdateCtx, updating: []const u8) !void {
        return self.queueMutationInner(updating, true);
    }

    fn queueMutationInner(self: *UpdateCtx, updating: []const u8, reject_duplicate: bool) !void {
        if (self.isPrinting()) return error.UpdateRefusedPrinting;
        const io = self.clock_io;
        var waiter: Waiter = .{ .updating = updating };
        const waits = waits: {
            self.queue_mutex.lockUncancelable(io);
            defer self.queue_mutex.unlock(io);
            if (!self.busy.swap(true, .acq_rel)) {
                self.updating = updating;
                break :waits false;
            }
            if (reject_duplicate and !std.mem.eql(u8, updating, full_update)) {
                if (std.mem.eql(u8, self.updating, updating) or std.mem.eql(u8, self.updating, full_update)) return error.UpdateBusy;
                var node = self.waiting.first;
                while (node) |n| : (node = n.next) {
                    const existing: *Waiter = @fieldParentPtr("node", n);
                    if (std.mem.eql(u8, existing.updating, updating) or std.mem.eql(u8, existing.updating, full_update)) return error.UpdateBusy;
                }
            }
            if (self.waiting.len() == max_waiting) return error.UpdateBusy;
            self.waiting.append(&waiter.node);
            break :waits true;
        };
        turn.pass();
        if (waits) {
            waiter.ready.wait(io) catch |err| {
                self.leaveQueue(&waiter);
                // The session must end too, not start its next request.
                io.recancel();
                return err;
            };
            if (self.isPrinting()) {
                self.endMutation();
                return error.UpdateRefusedPrinting;
            }
        }
        self.clearFailure();
    }

    /// Give up a place in the queue, or the operation if it was granted already.
    fn leaveQueue(self: *UpdateCtx, waiter: *Waiter) void {
        {
            self.queue_mutex.lockUncancelable(self.clock_io);
            defer self.queue_mutex.unlock(self.clock_io);
            if (!waiter.ready.isSet()) return self.waiting.remove(&waiter.node);
        }
        self.endMutation();
    }

    /// Whether an update of `name` or a full update runs.
    fn isUpdating(self: *UpdateCtx, name: []const u8) bool {
        self.queue_mutex.lockUncancelable(self.clock_io);
        defer self.queue_mutex.unlock(self.clock_io);
        return std.mem.eql(u8, self.updating, name) or std.mem.eql(u8, self.updating, full_update);
    }

    fn clearFailure(self: *UpdateCtx) void {
        self.failure_mutex.lockUncancelable(self.clock_io);
        defer self.failure_mutex.unlock(self.clock_io);
        if (self.git_failure) |bytes| self.gpa.free(bytes);
        self.git_failure = null;
    }

    /// End what `beginMutation` or `queueMutation` started, and let the next
    /// waiting operation start. The kept status is out of date now.
    pub fn endMutation(self: *UpdateCtx) void {
        self.keepStatus(null);
        self.queue_mutex.lockUncancelable(self.clock_io);
        defer self.queue_mutex.unlock(self.clock_io);
        const node = self.waiting.popFirst() orelse {
            self.updating = "";
            return self.busy.store(false, .release);
        };
        const next: *Waiter = @alignCast(@fieldParentPtr("node", node));
        self.updating = next.updating;
        next.ready.set(self.clock_io);
    }

    /// Replace the kept status text. Takes ownership of `text`.
    fn keepStatus(self: *UpdateCtx, text: ?[]u8) void {
        self.status_mutex.lockUncancelable(self.clock_io);
        defer self.status_mutex.unlock(self.clock_io);
        if (self.status_text) |old| self.gpa.free(old);
        self.status_text = text;
    }

    /// The kept status with the current `busy`, or null when there is none.
    fn keptStatus(self: *UpdateCtx, alloc: std.mem.Allocator) !?std.json.Value {
        const text = blk: {
            self.status_mutex.lockUncancelable(self.clock_io);
            defer self.status_mutex.unlock(self.clock_io);
            break :blk try alloc.dupe(u8, self.status_text orelse return null);
        };
        var status = try std.json.parseFromSliceLeaky(std.json.Value, alloc, text, .{});
        try status.object.put(alloc, "busy", .{ .bool = self.busy.load(.monotonic) });
        return status;
    }

    pub fn copyGitFailure(self: *UpdateCtx, alloc: std.mem.Allocator) !?[]u8 {
        self.failure_mutex.lockUncancelable(self.clock_io);
        defer self.failure_mutex.unlock(self.clock_io);
        return if (self.git_failure) |bytes| try alloc.dupe(u8, bytes) else null;
    }

    /// True if a print is currently in progress (via the wired callback).
    pub fn isPrinting(self: *const UpdateCtx) bool {
        const f = self.printing_check orelse return false;
        const c = self.printing_ctx orelse return false;
        return f(c);
    }

    pub fn findSource(self: *const UpdateCtx, name: []const u8) ?Source {
        for (self.sources) |s| {
            if (std.mem.eql(u8, s.name, name)) return s;
        }
        return null;
    }
};

fn autoRefreshThread(ctx: *UpdateCtx) void {
    const io = ctx.io orelse return;
    const bus = ctx.bus orelse return;
    // Wait out the check interval before the first refresh so process
    // startup does not fetch. Tests call `tickAutoRefresh` directly.
    while (!ctx.refresh_stop.isSet()) {
        if (sleep.untilStopped(io, .fromSeconds(3600), &ctx.refresh_stop)) break;
        if (!ctx.auto_refresh) break;
        if (ctx.busy.load(.acquire)) continue;
        const now = clock.wallSecondsInt(ctx.clock_io);
        const hour = localHour(now) catch |err| {
            std.log.warn("update refresh time unavailable: {}", .{err});
            continue;
        };
        if (!bus.core.run(io, UpdateCtx.tickAutoRefresh, .{ ctx, hour })) continue;
        var request_arena = std.heap.ArenaAllocator.init(util_alloc.gpa);
        defer request_arena.deinit();
        _ = refreshSources(ctx, .null, request_arena.allocator(), true) catch |err|
            std.log.warn("automatic update refresh failed: {}", .{err});
    }
}

// --- Git child-process helper ---

/// Kill bound for a local git command, in seconds (Moonraker `_run_git_cmd`).
const git_local_timeout_s = 20;
/// Kill bound for a refresh `git fetch`, in seconds; the command runs outside Core.
pub const git_fetch_timeout_s = 60;
/// Kill bound for one git step of an update (Moonraker GIT_ASYNC_TIMEOUT). A
/// slow link needs more than a refresh gets to transfer a large update.
const git_update_timeout_s = 300;
/// Cap on the stdout and on the stderr bytes one git command may buffer.
const git_output_limit = 512 * 1024;

/// Run Git on the host, falling back to Forge-X's Git when the host has none.
/// Both attempts share the deadline and output limits.
/// Caller owns the result's stdout and stderr.
pub fn gitRun(io: std.Io, alloc: std.mem.Allocator, repo_path: []const u8, argv: []const []const u8, timeout_s: i64, ctx: ?*const UpdateCtx) !std.process.RunResult {
    const path = net_update.hostPath(alloc, io, repo_path, net_update.forge_x_chroot) catch repo_path;
    defer if (path.ptr != repo_path.ptr) alloc.free(path);
    const args = try std.mem.concat(alloc, []const u8, &.{ &.{ "git", "-C", path }, argv });
    defer alloc.free(args);
    const empty_environment = std.process.Environ.Map.init(alloc);
    var options: std.process.RunOptions = .{
        .argv = args,
        .environ_map = (if (ctx) |updates| updates.gitEnvironment() else null) orelse &empty_environment,
        .stdout_limit = .limited(git_output_limit),
        .stderr_limit = .limited(git_output_limit),
        .timeout = .{ .deadline = .fromNow(io, .{ .raw = .fromSeconds(timeout_s), .clock = .awake }) },
    };
    return process.run(alloc, io, options) catch |err| {
        if (err != error.FileNotFound or (ctx orelse return err).compatibility != .forge_x) return err;

        // Forge-X packages Git, its HTTPS helper, and the CA bundle in the chroot.
        const root = net_update.forge_x_chroot;
        const configured_path = if (std.Io.Dir.path.isAbsolute(repo_path)) repo_path else path;
        const inner_path = if (std.mem.startsWith(u8, configured_path, root ++ "/"))
            configured_path[root.len..]
        else
            configured_path;
        const chroot_args = try std.mem.concat(alloc, []const u8, &.{ &.{ "chroot", root, "/usr/bin/git", "-C", inner_path }, argv });
        defer alloc.free(chroot_args);
        options.argv = chroot_args;
        return process.run(alloc, io, options);
    };
}

/// Run `git -C <repo_path> <args...>` and return its stdout (caller owns). Null,
/// with the reason logged, on spawn failure, timeout, oversized output or a
/// non-zero exit.
fn gitStdout(io: std.Io, alloc: std.mem.Allocator, repo_path: []const u8, argv: []const []const u8, timeout_s: i64, ctx: ?*const UpdateCtx) ?[]u8 {
    if (repo_path.len == 0) return null;
    const result = gitRun(io, alloc, repo_path, argv, timeout_s, ctx) catch |err| {
        std.log.warn("git {s} in {s} failed: {}", .{ argv[0], repo_path, err });
        return null;
    };
    defer alloc.free(result.stderr);
    if (result.term == .exited and result.term.exited == 0) return result.stdout;
    std.log.warn("git {s} in {s} exited {t}: {s}", .{ argv[0], repo_path, result.term, std.mem.trim(u8, result.stderr, " \t\r\n") });
    alloc.free(result.stdout);
    return null;
}

/// Stdout of a local git command without its final newline (caller owns). Null
/// also for empty or non-UTF-8 output.
fn gitOutput(io: std.Io, alloc: std.mem.Allocator, repo_path: []const u8, argv: []const []const u8, ctx: ?*const UpdateCtx) ?[]const u8 {
    const stdout = gitStdout(io, alloc, repo_path, argv, git_local_timeout_s, ctx) orelse return null;
    const valid = stdout.len > 0 and std.unicode.utf8ValidateSlice(stdout);
    const text = std.mem.cutSuffix(u8, stdout, "\n") orelse stdout;
    if (valid) if (alloc.realloc(stdout, text.len)) |owned| return owned else |_| {};
    alloc.free(stdout);
    return null;
}

/// Whether a local git command exits 0.
fn gitCheck(io: std.Io, alloc: std.mem.Allocator, repo_path: []const u8, argv: []const []const u8, ctx: ?*const UpdateCtx) bool {
    alloc.free(gitStdout(io, alloc, repo_path, argv, git_local_timeout_s, ctx) orelse return false);
    return true;
}

/// Run `git fetch origin --prune` in a repo to update remote tracking refs,
/// killed after `git_fetch_timeout_s`. Fetch never modifies the working tree or
/// local branches. False without io or a repo_path, or when it fails.
fn gitFetch(io: ?std.Io, alloc: std.mem.Allocator, repo_path: []const u8, ctx: ?*const UpdateCtx) bool {
    alloc.free(gitStdout(io orelse return false, alloc, repo_path, &.{ "fetch", "origin", "--prune" }, git_fetch_timeout_s, ctx) orelse return false);
    return true;
}

/// Validate a git revision/branch/ref for bare argv use: reject leading `-`
/// (option injection), whitespace/control bytes, `..`, and `:`/`~`/`^`.
fn gitRefSafe(ref: []const u8) bool {
    if (ref.len == 0 or ref[0] == '-') return false;
    for (ref) |c| if (c <= ' ' or c == ':' or c == '~' or c == '^') return false;
    if (std.mem.find(u8, ref, "..") != null) return false;
    return true;
}

/// The checked-out branch, null for a detached HEAD. Reads the full ref because
/// a release tag can share the branch name.
fn currentBranch(io: std.Io, alloc: std.mem.Allocator, repo_path: []const u8, ctx: ?*const UpdateCtx) ?[]const u8 {
    const ref = gitOutput(io, alloc, repo_path, &.{ "symbolic-ref", "-q", "HEAD" }, ctx) orelse return null;
    return std.mem.cutPrefix(u8, ref, "refs/heads/");
}

/// Whether `ancestor` is reachable from `descendant`. Null when either commit is
/// unknown or git failed.
fn gitIsAncestor(io: std.Io, alloc: std.mem.Allocator, repo_path: []const u8, ancestor: []const u8, descendant: []const u8, ctx: ?*const UpdateCtx) ?bool {
    const result = gitRun(io, alloc, repo_path, &.{ "merge-base", "--is-ancestor", ancestor, descendant }, git_local_timeout_s, ctx) catch return null;
    alloc.free(result.stdout);
    alloc.free(result.stderr);
    if (result.term != .exited) return null;
    return switch (result.term.exited) {
        0 => true,
        1 => false,
        else => null,
    };
}

/// Whether `channel` offers the release tagged `tag` (Moonraker GitVersion):
/// `stable` takes final releases, `beta` everything but alphas.
fn channelAccepts(channel: []const u8, tag: []const u8) bool {
    const digits = "0123456789";
    var rest = if (std.ascii.startsWithIgnoreCase(tag, "v")) tag[1..] else tag;
    while (true) {
        const end = std.mem.findNone(u8, rest, digits) orelse rest.len;
        if (end == 0) return false;
        rest = rest[end..];
        if (rest.len < 2 or rest[0] != '.' or !std.ascii.isDigit(rest[1])) break;
        rest = rest[1..];
    }
    var alpha = false;
    var pre_release = false;
    const separators = "-_.";
    const word = if (rest.len > 0 and std.mem.findScalar(u8, separators, rest[0]) != null) rest[1..] else rest;
    for ([_][]const u8{ "alpha", "beta", "preview", "pre", "rc", "a", "b", "c" }) |name| {
        if (!std.ascii.startsWithIgnoreCase(word, name)) continue;
        pre_release = true;
        alpha = name[0] == 'a';
        rest = word[name.len..];
        if (rest.len > 0 and std.mem.findScalar(u8, separators, rest[0]) != null) rest = rest[1..];
        rest = std.mem.trimStart(u8, rest, digits);
        break;
    }
    var commits_past_tag = false;
    if (rest.len > 1 and rest[0] == '-') {
        if (std.mem.findNone(u8, rest[1..], digits) != null) return false;
        commits_past_tag = std.mem.findNone(u8, rest[1..], "0") != null;
    } else if (rest.len != 0) return false;
    return if (std.mem.eql(u8, channel, "stable")) !pre_release and !commits_past_tag else !alpha;
}

const Upstream = struct {
    commit: []const u8,
    /// The configured `pinned_commit` is not in the repository.
    pin_missing: bool = false,
};

/// Target commit for `update` (`GitRepo._get_upstream_version`): pinned commit,
/// newest release tag (stable/beta), or `remote_ref` tip (`head` if nothing
/// newer, null if `remote_ref` unknown). `alloc` is a request arena.
fn upstreamCommit(io: std.Io, alloc: std.mem.Allocator, src: Source, head: []const u8, remote_ref: []const u8, ctx: ?*const UpdateCtx) !?Upstream {
    if (src.pinned_commit.len > 0) {
        const spec = try alloc.print("{s}^{{commit}}", .{src.pinned_commit});
        const pin = gitOutput(io, alloc, src.repo_path, &.{ "rev-parse", "--verify", spec }, ctx) orelse
            return .{ .commit = head, .pin_missing = true };
        return .{ .commit = if (gitIsAncestor(io, alloc, src.repo_path, head, pin, ctx) == true) pin else head };
    }
    const tip = gitOutput(io, alloc, src.repo_path, &.{ "rev-parse", "--verify", remote_ref }, ctx) orelse return null;
    if (!src.tracksTags()) return .{ .commit = tip };
    const contains = try alloc.print("--contains={s}", .{head});
    const merged = try alloc.print("--merged={s}", .{remote_ref});
    const tags = gitOutput(io, alloc, src.repo_path, &.{
        "for-each-ref",
        "--count=100",
        "--sort=-creatordate",
        contains,
        merged,
        "--format=%(if)%(*objecttype)%(then)%(*objecttype) %(*objectname)%(else)%(objecttype) %(objectname)%(end) %(refname)",
        "refs/tags",
    }, ctx) orelse return .{ .commit = head };
    var lines = std.mem.splitScalar(u8, tags, '\n');
    while (lines.next()) |line| {
        var words = std.mem.tokenizeScalar(u8, line, ' ');
        if (!std.mem.eql(u8, words.next() orelse continue, "commit")) continue;
        const commit = words.next() orelse continue;
        const ref = words.next() orelse continue;
        if (channelAccepts(src.channel, std.Io.Dir.path.basename(ref))) return .{ .commit = commit };
    }
    return .{ .commit = head };
}

// --- Per-source status shape (get_update_status) ---

/// Build git_repo status (`AppDeploy.get_update_status` + `get_repo_status`).
/// Queries git when `io` and `repo_path` are present; falls back to `"?"` defaults
/// when absent.
fn buildGitStatus(io: ?std.Io, alloc: std.mem.Allocator, src: Source, ctx: ?*const UpdateCtx) !std.json.Value {
    var obj: std.json.ObjectMap = .empty;

    // --- AppDeploy.get_update_status base keys ---
    const channel = if (src.channel.len > 0) src.channel else "dev";
    try obj.put(alloc, "channel", .{ .string = channel });
    try obj.put(alloc, "debug_enabled", .{ .bool = false });
    try obj.put(alloc, "channel_invalid", .{ .bool = false });
    // is_valid and repo_detected are set below; putting them now keeps
    // Moonraker's key order.
    try obj.put(alloc, "is_valid", .{ .bool = false });
    try obj.put(alloc, "configured_type", .{ .string = src.type.name() });
    try obj.put(alloc, "info_tags", .{ .array = .init(alloc) });

    // --- GitDeploy.get_repo_status keys ---
    try obj.put(alloc, "detected_type", .{ .string = "git_repo" });
    try obj.put(alloc, "repo_detected", .{ .bool = false });
    try obj.put(alloc, "remote_alias", .{ .string = "origin" });

    var remote_url = if (src.origin.len > 0)
        try update_source.withoutCredentials(alloc, src.origin)
    else
        try alloc.print("https://github.com/{s}/{s}.git", .{ src.owner, src.repo_name });
    const official_url = remote_url;
    var owner: []const u8 = src.owner;
    var repo_name: []const u8 = src.repo_name;

    var branch: []const u8 = src.branch;
    var full_version: []const u8 = "?";
    var version: []const u8 = if (src.pinned_version.len > 0) src.pinned_version else "?";
    var remote_version: []const u8 = if (src.pinned_remote_version.len > 0) src.pinned_remote_version else "?";
    var current_hash: []const u8 = if (src.pinned_hash.len > 0) src.pinned_hash else "?";
    var remote_hash: []const u8 = if (src.pinned_remote_hash.len > 0) src.pinned_remote_hash else "?";
    var is_dirty: bool = false;
    var detached: bool = false;
    var diverged: bool = false;
    // Unknown (oversized porcelain output) counts as not pristine.
    var untracked_src_known_empty: bool = true;
    var repo_detected: bool = src.pinned_repo_detected;
    var warnings: std.json.Array = .init(alloc);
    var anomalies: std.json.Array = .init(alloc);
    var commits_behind_count: i64 = src.pinned_behind;
    var commits_behind: std.json.Array = .init(alloc);

    if (io) |live_io| if (src.repo_path.len > 0) {
        // Match Moonraker: require `.git` directly at `repo_path` (empty prefix)
        // so a parent repository never answers for an uninitialized path.
        const prefix = gitOutput(live_io, alloc, src.repo_path, &.{ "rev-parse", "--show-prefix" }, ctx);
        repo_detected = false;
        var modified: std.ArrayList(u8) = .empty;
        var untracked: std.ArrayList(u8) = .empty;
        var pin_missing = false;
        if (prefix != null and prefix.?.len == 0) {
            if (gitRun(live_io, alloc, src.repo_path, &.{ "status", "--porcelain", "-z" }, git_local_timeout_s, ctx)) |porcelain| {
                defer alloc.free(porcelain.stdout);
                defer alloc.free(porcelain.stderr);
                repo_detected = porcelain.term == .exited and porcelain.term.exited == 0;
                if (repo_detected) try listChangedFiles(alloc, porcelain.stdout, &modified, &untracked);
            } else |err| {
                repo_detected = err == error.StreamTooLong;
                untracked_src_known_empty = !repo_detected;
            }
        }
        if (untracked.items.len > 0) untracked_src_known_empty = false;

        if (repo_detected) {
            if (currentBranch(live_io, alloc, src.repo_path, ctx)) |name| {
                branch = name;
            } else detached = true;
            if (gitOutput(live_io, alloc, src.repo_path, &.{ "remote", "get-url", "origin" }, ctx)) |url| {
                remote_url = try update_source.withoutCredentials(alloc, url);
                const remote = update_source.remoteOwnerRepo(remote_url);
                owner = remote.owner;
                repo_name = remote.repo;
            }

            if (gitOutput(live_io, alloc, src.repo_path, &describe_head, ctx)) |described| {
                full_version = described;
                version = try liveGitVersion(live_io, alloc, src.repo_path, described, "HEAD", ctx);
            }
            // Moonraker's is_dirty is the `--dirty` suffix of git describe:
            // tracked changes only, untracked files never count.
            is_dirty = std.mem.endsWith(u8, full_version, "-dirty");

            const remote_ref = try alloc.print("{s}{s}", .{ remotes_prefix, branch });
            if (gitOutput(live_io, alloc, src.repo_path, &.{ "rev-parse", "HEAD" }, ctx)) |head| {
                current_hash = head;
                if (try upstreamCommit(live_io, alloc, src, head, remote_ref, ctx)) |upstream| {
                    remote_hash = upstream.commit;
                    pin_missing = upstream.pin_missing;
                }
                const behind = !std.mem.eql(u8, remote_hash, "?") and !std.mem.eql(u8, remote_hash, head);
                // check_diverged compares with the remote branch itself and is
                // skipped while detached. HEAD at that branch cannot diverge.
                if (!detached and (behind or src.pinned_commit.len > 0 or src.tracksTags()))
                    diverged = gitIsAncestor(live_io, alloc, src.repo_path, head, remote_ref, ctx) == false;
                if (behind) {
                    const range = try alloc.print("{s}..{s}", .{ head, remote_hash });
                    const listed = if (gitOutput(live_io, alloc, src.repo_path, &.{ "log", range, "--decorate-refs=refs/tags/*", commit_log_format, max_commits_arg }, ctx)) |log|
                        try parseCommits(alloc, log, &commits_behind)
                    else
                        0;
                    commits_behind_count = @intCast(listed);
                    // A full or unreadable list does not say how many there are.
                    if (listed == 0 or listed == max_listed_commits)
                        if (gitOutput(live_io, alloc, src.repo_path, &.{ "rev-list", "--count", range }, ctx)) |count| {
                            commits_behind_count = std.fmt.parseInt(i64, count, 10) catch commits_behind_count;
                        };
                }
            }
            if (!std.mem.eql(u8, remote_hash, "?")) {
                if (gitOutput(live_io, alloc, src.repo_path, &.{ "describe", "--always", "--tags", "--long", "--abbrev=8", remote_hash }, ctx)) |described|
                    remote_version = try liveGitVersion(live_io, alloc, src.repo_path, described, remote_hash, ctx);
            }
        }

        // GitRepo._check_warnings order; debug mode is never on in
        // phobos, so a detached HEAD is a warning, not an anomaly.
        if (pin_missing) try anomalies.append(.{ .string = try alloc.print("Pinned Commit {s} does not exist", .{src.pinned_commit}) });
        if (!repo_detected) try warnings.append(.{ .string = "No git repo detected at configured path" });
        if (repo_detected and !std.mem.eql(u8, branch, src.branch))
            try anomalies.append(.{ .string = try alloc.print("Repo not on official remote/branch, expected: origin/{s}, detected: origin/{s}", .{ src.branch, branch }) });
        if (src.origin.len > 0 and !update_source.sameRemote(remote_url, official_url))
            try anomalies.append(.{ .string = try alloc.print("Unofficial remote url: {s}", .{remote_url}) });
        if (untracked.items.len > 0)
            try anomalies.append(.{ .string = try alloc.print("Repo has untracked source files: [{s}]", .{untracked.items}) });
        if (diverged) try anomalies.append(.{ .string = "Repo has diverged from remote" });
        if (detached) try warnings.append(.{ .string = "Detached HEAD detected" });
        if (is_dirty)
            try warnings.append(.{ .string = try alloc.print("Repo is dirty.  Detected the following modified files: [{s}]", .{modified.items}) });
    };

    try obj.put(alloc, "remote_url", .{ .string = remote_url });
    try obj.put(alloc, "recovery_url", .{ .string = remote_url });
    try obj.put(alloc, "owner", .{ .string = owner });
    try obj.put(alloc, "repo_name", .{ .string = repo_name });
    try obj.put(alloc, "full_version_string", .{ .string = full_version });
    try obj.put(alloc, "branch", .{ .string = try alloc.dupe(u8, branch) });
    try obj.put(alloc, "version", .{ .string = try alloc.dupe(u8, version) });
    try obj.put(alloc, "remote_version", .{ .string = try alloc.dupe(u8, remote_version) });
    try obj.put(alloc, "rollback_version", .{ .string = "?" });
    try obj.put(alloc, "current_hash", .{ .string = try alloc.dupe(u8, current_hash) });
    try obj.put(alloc, "remote_hash", .{ .string = try alloc.dupe(u8, remote_hash) });
    try obj.put(alloc, "is_dirty", .{ .bool = is_dirty });
    try obj.put(alloc, "detached", .{ .bool = detached });
    try obj.put(alloc, "commits_behind", .{ .array = commits_behind });
    try obj.put(alloc, "commits_behind_count", .{ .integer = commits_behind_count });
    try obj.put(alloc, "git_messages", .{ .array = .init(alloc) });
    try obj.put(alloc, "pristine", .{ .bool = untracked_src_known_empty and !is_dirty });
    try obj.put(alloc, "corrupt", .{ .bool = false });
    try obj.put(alloc, "warnings", .{ .array = warnings });
    try obj.put(alloc, "anomalies", .{ .array = if (src.report_anomalies) anomalies else .init(alloc) });
    try obj.put(alloc, "repo_detected", .{ .bool = repo_detected });
    // GitRepo.is_valid: a detected repo with a known branch and upstream
    // commit and no recoverable error (dirty, detached or diverged).
    const branch_known = branch.len > 0 and !std.mem.eql(u8, branch, "?");
    try obj.put(alloc, "is_valid", .{ .bool = repo_detected and branch_known and !std.mem.eql(u8, remote_hash, "?") and
        !is_dirty and !detached and !diverged });

    // GitDeploy appends `name` last.
    try obj.put(alloc, "name", .{ .string = src.name });
    return .{ .object = obj };
}

/// The version Moonraker shows for `ref`: `<tag>-<commits since>`, or
/// `v0.0.0-<commit count>` when no tag reaches it. `alloc` is a request arena.
fn liveGitVersion(io: std.Io, alloc: std.mem.Allocator, repo_path: []const u8, described: []const u8, ref: []const u8, ctx: ?*const UpdateCtx) ![]const u8 {
    // Without a tag `describe --always` prints a bare hash.
    if (std.mem.find(u8, described, "-g") != null) return shortGitVersion(described);
    const count = gitOutput(io, alloc, repo_path, &.{ "rev-list", "--count", ref }, ctx) orelse return "?";
    return alloc.print("v0.0.0-{s}", .{count});
}

/// Append the modified and the untracked source files of a `git status
/// --porcelain -z` listing to two Python list bodies. -z keeps raw names:
/// plain porcelain C-quotes non-ASCII ones, which hides their extension.
fn listChangedFiles(alloc: std.mem.Allocator, porcelain: []const u8, modified: *std.ArrayList(u8), untracked: *std.ArrayList(u8)) !void {
    var fields = std.mem.splitScalar(u8, porcelain, 0);
    while (fields.next()) |field| {
        const entry = porcelainEntry(field) orelse continue;
        // The source path of a rename or copy follows as its own field.
        if (std.mem.findAny(u8, entry.prefix, "RC") != null) _ = fields.next();
        if (std.mem.eql(u8, entry.prefix, "M")) {
            try appendPyListItem(alloc, modified, entry.name);
        } else if (std.mem.eql(u8, entry.prefix, "??") and isSourceFile(entry.name)) {
            try appendPyListItem(alloc, untracked, entry.name);
        }
    }
}

const remotes_prefix = "refs/remotes/origin/";
const describe_head = [_][]const u8{ "describe", "--always", "--tags", "--long", "--dirty", "--abbrev=8" };
/// Moonraker GIT_MAX_LOG_CNT.
const max_listed_commits = 100;
const max_commits_arg = std.fmt.comptimePrint("--max-count={d}", .{max_listed_commits});
/// GIT_LOG_FMT plus the commit's tags: \x1D between fields, \x1E after a commit.
const commit_log_format = "--format=sha:%H%x1Dauthor:%an%x1Ddate:%ct%x1Dtag:%D%x1Dsubject:%s%x1Dmessage:%b%x1E";

/// Append the commits of one `commit_log_format` listing in Moonraker's
/// `commits_behind` form and return how many were listed. Only the first 30
/// commits and tagged ones are kept.
fn parseCommits(alloc: std.mem.Allocator, log: []const u8, commits: *std.json.Array) !usize {
    var count: usize = 0;
    var records = std.mem.splitScalar(u8, log, 0x1E);
    while (records.next()) |raw| {
        // git separates commits with a newline the format does not ask for.
        const record = std.mem.trim(u8, raw, &std.ascii.whitespace);
        if (record.len == 0) continue;
        count += 1;
        var commit: std.json.ObjectMap = .empty;
        var tag: std.json.Value = .null;
        var fields = std.mem.splitScalar(u8, record, 0x1D);
        while (fields.next()) |raw_field| {
            const field = std.mem.trim(u8, raw_field, &std.ascii.whitespace);
            const colon = std.mem.findScalar(u8, field, ':') orelse continue;
            const value = field[colon + 1 ..];
            if (std.mem.eql(u8, field[0..colon], "tag")) {
                // `tag: v1.1, tag: v1.0`, empty for an untagged commit.
                if (std.mem.findLast(u8, value, "tag: ")) |at|
                    tag = .{ .string = std.Io.Dir.path.basename(value[at + "tag: ".len ..]) };
            } else try commit.put(alloc, field[0..colon], .{ .string = value });
        }
        if (count > 30 and tag == .null) continue;
        try commit.put(alloc, "tag", tag);
        try commits.append(.{ .object = commit });
    }
    return count;
}

/// One `git status --porcelain -z` field split like
/// GitRepo._update_repo_status: whitespace-separated status prefix, then
/// the stripped file name.
fn porcelainEntry(line: []const u8) ?struct { prefix: []const u8, name: []const u8 } {
    const trimmed = std.mem.trim(u8, line, " \t\r");
    const gap = std.mem.findAny(u8, trimmed, " \t") orelse return null;
    const name = std.mem.trim(u8, trimmed[gap..], " \t");
    if (name.len == 0) return null;
    return .{ .prefix = trimmed[0..gap], .name = name };
}

/// GitRepo's SRC_EXTS: untracked files with these suffixes are anomalies.
fn isSourceFile(name: []const u8) bool {
    const ext = std.Io.Dir.path.extension(name);
    for ([_][]const u8{ ".py", ".c", ".cpp" }) |src_ext| if (std.mem.eql(u8, ext, src_ext)) return true;
    return false;
}

/// Append `name` to a Python list repr body (`'a', 'b'`), as Moonraker formats
/// its file lists into warning text.
fn appendPyListItem(alloc: std.mem.Allocator, list: *std.ArrayList(u8), name: []const u8) !void {
    try list.print(alloc, "{s}{f}", .{ if (list.items.len > 0) ", " else "", python_repr.Quoted{ .text = name } });
}

/// Build the system/package status shape (PackageDeploy.get_update_status).
/// No live package cache → zero pending packages.
fn buildSystemStatus(alloc: std.mem.Allocator, src: Source) !std.json.Value {
    var obj: std.json.ObjectMap = .empty;
    try obj.put(alloc, "name", .{ .string = src.name });
    try obj.put(alloc, "configured_type", .{ .string = src.type.name() });
    try obj.put(alloc, "package_count", .{ .integer = 0 });
    try obj.put(alloc, "package_list", .{ .array = .init(alloc) });
    return .{ .object = obj };
}

/// Build the web/zip status shape (NetDeploy.get_update_status). Not used by the
/// default sources but supported for `[update_manager <name>]` web clients.
fn buildWebStatus(alloc: std.mem.Allocator, src: Source) !std.json.Value {
    var obj: std.json.ObjectMap = .empty;
    // AppDeploy base keys.
    const beta = std.mem.eql(u8, src.channel, "beta");
    const invalid = !beta and src.channel.len > 0 and !std.mem.eql(u8, src.channel, "stable");
    try obj.put(alloc, "channel", .{ .string = if (beta) "beta" else "stable" });
    try obj.put(alloc, "debug_enabled", .{ .bool = false });
    try obj.put(alloc, "channel_invalid", .{ .bool = invalid });
    try obj.put(alloc, "is_valid", .{ .bool = true });
    try obj.put(alloc, "configured_type", .{ .string = src.type.name() });
    try obj.put(alloc, "info_tags", .{ .array = .init(alloc) });
    // NetDeploy keys.
    try obj.put(alloc, "name", .{ .string = src.name });
    try obj.put(alloc, "repo_name", .{ .string = src.repo_name });
    try obj.put(alloc, "owner", .{ .string = src.owner });
    try obj.put(alloc, "version", .{ .string = "?" });
    try obj.put(alloc, "remote_version", .{ .string = "?" });
    try obj.put(alloc, "rollback_version", .{ .string = "?" });
    try obj.put(alloc, "last_error", .{ .string = "" });
    try obj.put(alloc, "warnings", .{ .array = .init(alloc) });
    try obj.put(alloc, "anomalies", .{ .array = .init(alloc) });
    return .{ .object = obj };
}

fn buildSourceStatus(io: ?std.Io, alloc: std.mem.Allocator, src: Source, ctx: ?*const UpdateCtx) !std.json.Value {
    return switch (src.type) {
        .git_repo => buildGitStatus(io, alloc, src, ctx),
        .system => buildSystemStatus(alloc, src),
        .web, .zip => buildWebStatus(alloc, src),
    };
}

/// Cached git-describe versions retain the tag and commit count in API output.
fn shortGitVersion(version: []const u8) []const u8 {
    const hash_at = std.mem.findLast(u8, version, "-g") orelse return version;
    const suffix = version[hash_at + 2 ..];
    const hash = if (std.mem.findScalar(u8, suffix, '-')) |end| suffix[0..end] else suffix;
    if (hash.len == 0) return "?";
    for (hash) |ch| if (!std.ascii.isHex(ch)) return "?";
    return version[0..hash_at];
}

/// Restore Moonraker's update_manager namespace without contacting remotes.
fn buildCachedStatus(alloc: std.mem.Allocator, src: Source, cache: std.json.Value) !std.json.Value {
    var result = try buildSourceStatus(null, alloc, src, null);
    if (cache != .object) return result;
    const fields = if (src.type == .git_repo) &[_][2][]const u8{
        .{ "is_valid", "is_valid" },                   .{ "owner", "git_owner" },
        .{ "repo_name", "git_repo_name" },             .{ "remote_alias", "git_remote" },
        .{ "branch", "git_branch" },                   .{ "remote_url", "upstream_url" },
        .{ "recovery_url", "recovery_url" },           .{ "current_hash", "current_commit" },
        .{ "remote_hash", "upstream_commit" },         .{ "detached", "head_detached" },
        .{ "commits_behind", "commits_behind" },       .{ "commits_behind_count", "cbh_count" },
        .{ "git_messages", "git_messages" },           .{ "corrupt", "corrupt" },
        .{ "full_version_string", "current_version" }, .{ "full_version_string", "full_version_string" },
        .{ "version", "current_version" },             .{ "version", "full_version_string" },
        .{ "remote_version", "upstream_version" },     .{ "rollback_version", "rollback_version" },
        .{ "repo_detected", "repo_valid" },
    } else &[_][2][]const u8{
        .{ "is_valid", "is_valid" },             .{ "version", "version" },
        .{ "remote_version", "remote_version" }, .{ "rollback_version", "rollback_version" },
        .{ "last_error", "last_error" },
    };
    for (fields) |field| {
        var value = cache.object.get(field[1]) orelse continue;
        const default = result.object.get(field[0]) orelse continue;
        if (std.meta.activeTag(value) != std.meta.activeTag(default)) continue;
        if (src.type == .git_repo and
            (std.mem.eql(u8, field[0], "version") or std.mem.eql(u8, field[0], "remote_version") or std.mem.eql(u8, field[0], "rollback_version")))
            value = .{ .string = shortGitVersion(value.string) };
        try result.object.put(alloc, field[0], value);
    }
    if (src.type == .git_repo) {
        const dirty = std.mem.endsWith(u8, result.object.get("full_version_string").?.string, "-dirty");
        const untracked = cache.object.get("untracked_files") orelse .null;
        try result.object.put(alloc, "is_dirty", .{ .bool = dirty });
        try result.object.put(alloc, "pristine", .{ .bool = !dirty and (untracked != .array or untracked.array.items.len == 0) });
    }
    return result;
}

/// Fields of a cached git record that the repository itself answers. Nothing
/// rewrites the cached record after a fetch or update, so it goes stale.
const live_git_fields = [_][]const u8{
    "branch",    "full_version_string", "version",        "remote_version",       "current_hash", "remote_hash",
    "is_dirty",  "detached",            "commits_behind", "commits_behind_count", "pristine",     "repo_detected",
    "is_valid",  "warnings",            "anomalies",      "remote_url",           "recovery_url", "owner",
    "repo_name",
};

/// Replace the fields of a cached status that `live` (a `buildGitStatus`
/// result) knows better. Without a repository that is only its absence: the
/// cached versions and hashes stay. Values are borrowed from `live`.
fn overlayLiveGit(alloc: std.mem.Allocator, status: *std.json.ObjectMap, live: std.json.ObjectMap) !void {
    const detected = live.get("repo_detected") orelse return;
    const fields: []const []const u8 = if (detected == .bool and detected.bool) &live_git_fields else &.{ "repo_detected", "is_valid", "warnings" };
    for (fields) |field| try status.put(alloc, field, live.get(field) orelse continue);
}

fn rateValue(value: ?i64) std.json.Value {
    return if (value) |v| .{ .integer = v } else .null;
}

fn storeRateLimit(ctx: *UpdateCtx, rate: http_get.RateLimit) void {
    // Leaf `rate_mutex`: safe whether or not the caller holds `commands`
    // (refresh/status hold it across fetches; `updateSource` holds it too).
    // A request that never got response headers says nothing about the limits.
    if (rate.limit == null and rate.remaining == null and rate.reset == null) return;
    ctx.rate_mutex.lockUncancelable(ctx.clock_io);
    defer ctx.rate_mutex.unlock(ctx.clock_io);
    ctx.github_rate_limit = rate.limit;
    ctx.github_requests_remaining = rate.remaining;
    ctx.github_limit_reset_time = rate.reset;
}

fn loadRateLimit(ctx: *UpdateCtx) struct { limit: ?i64, remaining: ?i64, reset: ?i64 } {
    ctx.rate_mutex.lockUncancelable(ctx.clock_io);
    defer ctx.rate_mutex.unlock(ctx.clock_io);
    return .{ .limit = ctx.github_rate_limit, .remaining = ctx.github_requests_remaining, .reset = ctx.github_limit_reset_time };
}

/// Build `_handle_{status,refresh}_request` payload (`github_rate_limit`,
/// `github_requests_remaining`, `github_limit_reset_time`, null until a fetch
/// returns headers, plus `version_info` and `busy`).
fn buildStatusPayload(ctx: *UpdateCtx, alloc: std.mem.Allocator) !std.json.Value {
    const cached = if (ctx.store) |store| try store.getNamespace(alloc, "update_manager") else .null;
    const own_cached = if (ctx.store) |store| try store.getNamespace(alloc, net_cache_namespace) else .null;
    var version_info: std.json.ObjectMap = .empty;
    for (ctx.sources) |src| {
        if (src.undetected()) {
            try version_info.put(alloc, src.name, .{ .object = .empty });
            continue;
        }
        const entry = if (src.type == .web or src.type == .zip)
            try netCacheEntry(alloc, src.name, own_cached, cached)
        else if (cached == .object)
            cached.object.get(src.name)
        else
            null;
        var status = if (entry) |value|
            try buildCachedStatus(alloc, src, value)
        else
            try buildSourceStatus(ctx.io, alloc, src, ctx);
        if (entry != null and src.type == .git_repo and ctx.io != null)
            try overlayLiveGit(alloc, &status.object, (try buildGitStatus(ctx.io, alloc, src, ctx)).object);
        if (src.type == .git_repo and status.object.contains("rollback_version")) {
            if (try rollbackState(alloc, src.name, own_cached, cached)) |state|
                try status.object.put(alloc, "rollback_version", .{ .string = shortGitVersion(state.version) });
        }
        if ((src.type == .web or src.type == .zip) and src.repo_path.len > 0) if (ctx.io) |io| {
            const target = net_update.Target.open(alloc, io, src.repo_path, ctx.gitEnvironment()) catch {
                try status.object.put(alloc, "is_valid", .{ .bool = false });
                try version_info.put(alloc, src.name, status);
                continue;
            };
            defer target.close(io);
            if (target.read(alloc, io, src)) |current| {
                try status.object.put(alloc, "version", .{ .string = current.version });
                try status.object.put(alloc, "is_valid", .{ .bool = true });
            } else |_| try status.object.put(alloc, "is_valid", .{ .bool = false });
            if (target.parent.openDir(io, target.backup, .{ .follow_symlinks = false })) |backup| {
                defer backup.close(io);
                if (net_update.installed(alloc, io, backup, src)) |old| try status.object.put(alloc, "rollback_version", .{ .string = old.version }) else |_| {}
            } else |_| {}
        };
        try version_info.put(alloc, src.name, status);
    }

    var out: std.json.ObjectMap = .empty;
    const rate = loadRateLimit(ctx);
    try out.put(alloc, "github_rate_limit", rateValue(rate.limit));
    try out.put(alloc, "github_requests_remaining", rateValue(rate.remaining));
    try out.put(alloc, "github_limit_reset_time", rateValue(rate.reset));
    try out.put(alloc, "version_info", .{ .object = version_info });
    try out.put(alloc, "busy", .{ .bool = ctx.busy.load(.monotonic) });
    const payload: std.json.Value = .{ .object = out };
    ctx.keepStatus(std.json.Stringify.valueAlloc(ctx.gpa, payload, .{}) catch null);
    return payload;
}

// --- Notification emission ---

/// Emit `notify_update_refreshed` with `[status_payload]` params. No-op when the
/// bus or io is unavailable (unit tests). Takes Core: the status and refresh
/// handlers run off it.
fn emitRefreshed(ctx: *UpdateCtx, alloc: std.mem.Allocator, payload: std.json.Value) void {
    const bus = ctx.bus orelse return;
    const io = ctx.io orelse return;
    var arr: std.json.Array = .init(alloc);
    arr.append(payload) catch |err| {
        std.log.warn("update_refreshed notification dropped (params alloc failed: {s})", .{@errorName(err)});
        return;
    };
    bus.emit(io, notify.names.update_refreshed, .{ .array = arr }) catch |err|
        std.log.warn("update_refreshed notification failed: {s}", .{@errorName(err)});
}

/// Build the `notify_update_response` notification object (CommandHelper
/// notification shape): `{ message, application, proc_id, complete }`. proc_id
/// is a stable integer per request (Moonraker's `id(web_request)`); phobos uses
/// a monotonic counter.
fn buildResponseNotification(
    alloc: std.mem.Allocator,
    application: []const u8,
    proc_id: i64,
    message: []const u8,
    complete: bool,
) !std.json.Value {
    var obj: std.json.ObjectMap = .empty;
    try obj.put(alloc, "message", .{ .string = message });
    try obj.put(alloc, "application", .{ .string = application });
    try obj.put(alloc, "proc_id", .{ .integer = proc_id });
    try obj.put(alloc, "complete", .{ .bool = complete });
    return .{ .object = obj };
}

/// Emit `notify_update_response` with `[notification]` params. No-op without
/// bus/io. Returns the notification object so handlers can reuse it (and tests
/// can assert on the shape even without a live bus).
fn emitResponse(
    ctx: *UpdateCtx,
    alloc: std.mem.Allocator,
    notification: std.json.Value,
) void {
    if (ctx.response_handler) |handler| if (ctx.response_ctx) |raw| {
        handler(raw, alloc, notification) catch |err|
            std.log.warn("update progress forwarding failed: {}", .{err});
    };
    const bus = ctx.bus orelse return;
    const io = ctx.io orelse return;
    var arr: std.json.Array = .init(alloc);
    arr.append(notification) catch |err| {
        std.log.warn("update_response notification dropped (params alloc failed: {s})", .{@errorName(err)});
        return;
    };
    bus.emit(io, notify.names.update_response, .{ .array = arr }) catch |err|
        std.log.warn("update_response notification failed: {s}", .{@errorName(err)});
}

/// Monotonic per-context proc-id (`id(web_request)` parity; u32 for 32-bit ARM
/// atomic RMW; per-context keeps DST replays deterministic).
fn nextProcId(ctx: *UpdateCtx) u32 {
    return ctx.proc_counter.fetchAdd(1, .monotonic);
}

// --- GET /machine/update/status → machine.update.status ---

/// Return `version_info` status; if `refresh` is true, runs `git fetch origin
/// --prune` on live git sources and emits `notify_update_refreshed`. Returns
/// the last cached payload if an update/refresh is already running.
pub fn handleStatus(ctx_ptr: *anyopaque, params: std.json.Value, alloc: std.mem.Allocator) anyerror!std.json.Value {
    const ctx: *UpdateCtx = @ptrCast(@alignCast(ctx_ptr));
    const requested_refresh = (try webreq.optional(bool, params, "refresh")) orelse false;
    var refresh = false;
    const payload = blk: {
        if (!ctx.commands.tryLock()) {
            if (try ctx.keptStatus(alloc)) |kept| return kept;
            try ctx.commands.lock(ctx.clock_io);
        }
        defer ctx.commands.unlock(ctx.clock_io);
        const recent = if (ctx.last_status_refresh) |last| last.untilNow(ctx.clock_io).raw.toSeconds() < status_refresh_interval_s else false;
        refresh = requested_refresh and !ctx.busy.load(.acquire) and !ctx.isPrinting() and !recent;
        if (refresh) {
            for (ctx.sources) |src| try refreshSource(ctx, alloc, src);
            ctx.last_status_refresh = .now(ctx.clock_io, .awake);
        }
        break :blk try buildStatusPayload(ctx, alloc);
    };
    if (refresh) emitRefreshed(ctx, alloc, payload);
    return payload;
}

// --- POST /machine/update/refresh → machine.update.refresh ---

/// Refresh `name` (or all sources), emit `notify_update_refreshed`, and return
/// status. Runs `git fetch origin --prune` for git sources with live `io` and
/// `repo_path`; no-op otherwise.
pub fn handleRefresh(ctx_ptr: *anyopaque, params: std.json.Value, alloc: std.mem.Allocator) anyerror!std.json.Value {
    const ctx: *UpdateCtx = @ptrCast(@alignCast(ctx_ptr));
    return refreshSources(ctx, params, alloc, false);
}

/// Whether Forge-X marked `name` in Moonraker's `update_manager` namespace as
/// not to be refreshed automatically.
fn skipAutomaticRefresh(ctx: *const UpdateCtx, name: []const u8, namespace: std.json.Value) bool {
    if (ctx.compatibility != .forge_x or namespace != .object) return false;
    const cached = namespace.object.get(name) orelse return false;
    if (cached != .object) return false;
    const marker = cached.object.get("last_cfg_hash") orelse return false;
    return marker == .string and std.mem.eql(u8, marker.string, "***skip***");
}

fn refreshSources(ctx: *UpdateCtx, params: std.json.Value, alloc: std.mem.Allocator, automatic: bool) !std.json.Value {
    const name = (try webreq.optional([]const u8, params, "name"));
    if (name) |n| {
        if (ctx.findSource(n) == null) return error_text.fail(error.InvalidParams, "No updater registered for '{s}'", .{n});
    }
    if (ctx.busy.load(.acquire) or ctx.isPrinting()) return error.UpdateBusy;
    const cached_own = if (automatic and ctx.store != null) try ctx.store.?.getNamespace(alloc, "update_manager") else .null;
    const payload = blk: {
        if (!ctx.commands.tryLock()) {
            turn.pass();
            try ctx.commands.lock(ctx.clock_io);
        }
        defer ctx.commands.unlock(ctx.clock_io);
        if (ctx.busy.load(.acquire) or ctx.isPrinting()) return error.UpdateBusy;
        turn.pass();
        for (ctx.sources) |src| {
            if (name) |n| if (!std.mem.eql(u8, src.name, n)) continue;
            if (automatic and skipAutomaticRefresh(ctx, src.name, cached_own)) continue;
            try refreshSource(ctx, alloc, src);
        }
        ctx.last_status_refresh = .now(ctx.clock_io, .awake);
        break :blk try buildStatusPayload(ctx, alloc);
    };
    emitRefreshed(ctx, alloc, payload);
    return payload;
}

// --- Update handlers ---

fn unknownUpdater(name: []const u8) error{NotFound} {
    return error_text.fail(error.NotFound, "Updater {s} not available", .{name});
}

/// Send one `notify_update_response` line. Allocation failure drops the line;
/// the handler's own result still reaches the client.
fn notifyLine(ctx: *UpdateCtx, alloc: std.mem.Allocator, app: []const u8, proc_id: u32, complete: bool, comptime fmt: []const u8, args: anytype) void {
    var scratch = std.heap.ArenaAllocator.init(alloc);
    defer scratch.deinit();
    const a = scratch.allocator();
    if (proc_id != 0) ctx.operation_proc_id.store(proc_id, .release);
    const msg = a.print(fmt, args) catch |err| {
        std.log.warn("update progress line for {s} dropped (message alloc failed: {s})", .{ app, @errorName(err) });
        return;
    };
    const notification = buildResponseNotification(a, app, ctx.operation_proc_id.load(.acquire), msg, complete) catch |err| {
        std.log.warn("update progress line for {s} dropped (notification alloc failed: {s})", .{ app, @errorName(err) });
        return;
    };
    emitResponse(ctx, a, notification);
}

/// Update single `app` (`updateRepo` for git, release install for web/zip,
/// `apt-get` via `shell` for system, `pip` for `requirements`). Failures after
/// start emit `"Error updating <app>: <err>"`; undetected sources return `"ok"`.
fn runUpdate(ctx: *UpdateCtx, alloc: std.mem.Allocator, app: []const u8) anyerror!std.json.Value {
    if (ctx.isPrinting()) return error.UpdateRefusedPrinting;
    const src = ctx.findSource(app) orelse return unknownUpdater(app);
    if (ctx.isUpdating(app)) return error_text.fail(error.UpdateBusy, "Item {s} is currently updating", .{app});
    if (src.undetected()) return .{ .string = "ok" };
    if ((src.type == .system or src.requirements.len > 0) and ctx.shell == null) return error.NoPackageProvider;
    const proc_id = nextProcId(ctx);
    try ctx.queueUpdate(src.name);
    defer ctx.endMutation();

    notifyLine(ctx, alloc, app, proc_id, false, "Updating {s}...", .{app});
    const need_self_restart = updateSource(ctx, alloc, src) catch |err| {
        notifyLine(ctx, alloc, app, proc_id, true, "Error updating {s}: {s}", .{ app, failureText(ctx, alloc, err) });
        return err;
    };
    if (need_self_restart) triggerSelfRestart(ctx) catch |err| {
        notifyLine(ctx, alloc, app, proc_id, true, "Error updating {s}: {s}", .{ app, failureText(ctx, alloc, err) });
        return err;
    };
    notifyLine(ctx, alloc, app, proc_id, true, "{s} update finished", .{app});
    return .{ .string = "ok" };
}

/// The commands of one single-target update (see `runUpdate`). Returns true
/// when a deferred daemon self-restart (`phobos`) is pending.
fn updateSource(ctx: *UpdateCtx, alloc: std.mem.Allocator, src: Source) !bool {
    if (ctx.isPrinting()) return error.UpdateRefusedPrinting;
    if (ctx.compatibility == .forge_x and src.type == .git_repo and src.managed_services.len > 0) {
        const verify = ctx.verify_service orelse return error.ServiceUnavailable;
        notifyLine(ctx, alloc, src.name, 0, false, "Verifying service {s}...", .{src.managed_services[0]});
        try verify(ctx.service_ctx orelse return error.ServiceUnavailable, alloc, src.managed_services[0]);
        notifyLine(ctx, alloc, src.name, 0, false, "Verification step passed.", .{});
    }
    var changed = false;
    {
        try ctx.commands.lock(ctx.clock_io);
        defer ctx.commands.unlock(ctx.clock_io);
        if (ctx.isPrinting()) return error.UpdateRefusedPrinting;
        if (src.type == .git_repo) {
            if (ctx.io) |io| changed = try updateRepo(ctx, alloc, io, src);
        }
        if (src.type == .web or src.type == .zip) {
            const io = ctx.io orelse return error.IoUnavailable;
            const target = try net_update.Target.open(alloc, io, src.repo_path, ctx.gitEnvironment());
            defer target.close(io);
            const current = try target.read(alloc, io, src);
            const cache = try storedNetCache(ctx, alloc, src.name);
            var rate: http_get.RateLimit = .{};
            defer storeRateLimit(ctx, rate);
            const release = net_update.cachedRelease(cache) orelse
                try net_update.refresh(alloc, io, src, current, ctx.github_api_base, &rate);
            changed = try net_update.install(alloc, io, target, src, release, false);
            saveInstalled(ctx, alloc, src, release);
        }
        try updatePackages(ctx, alloc, src);
    }
    if (changed) return try restartServices(ctx, alloc, src);
    return false;
}

const invalid_repo = "Update aborted, repo not valid";

/// `GitDeploy.update`: reject detached/diverged/dirty repos, fetch, move branch
/// to upstream (hard-reset on rewritten remote), record rollback commit.
/// Returns whether HEAD moved (`alloc` is a request arena).
fn updateRepo(ctx: *UpdateCtx, alloc: std.mem.Allocator, io: std.Io, src: Source) !bool {
    const path = src.repo_path;
    const branch = currentBranch(io, alloc, path, ctx) orelse return gitFailed(ctx, invalid_repo);
    const remote_ref = try alloc.print("{s}{s}", .{ remotes_prefix, branch });
    const previous = gitOutput(io, alloc, path, &.{ "rev-parse", "HEAD" }, ctx) orelse return error.GitFailed;
    const version = gitOutput(io, alloc, path, &describe_head, ctx) orelse return error.GitFailed;
    if (gitIsAncestor(io, alloc, path, previous, remote_ref, ctx) == false) return gitFailed(ctx, invalid_repo);
    if (std.mem.endsWith(u8, version, "-dirty")) return gitFailed(ctx, "Update aborted, repo has been modified");
    notifyLine(ctx, alloc, src.name, 0, false, "Fetching {s}...", .{src.name});
    try updateGit(ctx, alloc, path, &.{ "fetch", "origin", "--prune" });
    const upstream = (try upstreamCommit(io, alloc, src, previous, remote_ref, ctx)) orelse
        return gitFailed(ctx, try alloc.print("origin has no branch {s}", .{branch}));
    if (std.mem.eql(u8, upstream.commit, previous)) return false;
    if (gitIsAncestor(io, alloc, path, previous, upstream.commit, ctx) orelse return error.GitFailed) {
        try updateGit(ctx, alloc, path, &.{ "merge", "--ff-only", upstream.commit });
    } else {
        notifyLine(ctx, alloc, src.name, 0, false, "Repo has diverged, attempting git reset", .{});
        try updateGit(ctx, alloc, path, &.{ "reset", "--hard", upstream.commit });
    }
    saveRollback(ctx, alloc, src.name, .{ .commit = previous, .branch = branch, .version = version });
    return true;
}

/// The state `machine.update.rollback` returns a git source to.
const RollbackState = struct { commit: []const u8, branch: []const u8, version: []const u8 };

/// Record `state` for rollback. The repository has already moved, so a store
/// failure only costs the rollback.
fn saveRollback(ctx: *UpdateCtx, alloc: std.mem.Allocator, name: []const u8, state: RollbackState) void {
    const store = ctx.store orelse return;
    storeRollback(store, alloc, name, state) catch |err|
        std.log.warn("rollback state for '{s}' not stored: {}", .{ name, err });
}

fn storeRollback(store: DataStore, alloc: std.mem.Allocator, name: []const u8, state: RollbackState) !void {
    var record: std.json.ObjectMap = .empty;
    inline for (@typeInfo(RollbackState).@"struct".field_names) |field|
        try record.put(alloc, "rollback_" ++ field, .{ .string = @field(state, field) });
    try store.insertItem(alloc, net_cache_namespace, try netCacheKey(alloc, name), .{ .object = record });
}

/// The rollback state recorded by phobos, else the one Moonraker left in its
/// own record. Null when neither is complete.
fn rollbackState(alloc: std.mem.Allocator, name: []const u8, own: std.json.Value, vendor: std.json.Value) !?RollbackState {
    for ([_]std.json.Value{ own, vendor }, [_][]const u8{ try netCacheKey(alloc, name), name }) |namespace, key| {
        if (namespace != .object) continue;
        const record = namespace.object.get(key) orelse continue;
        if (record != .object) continue;
        var state: RollbackState = undefined;
        inline for (@typeInfo(RollbackState).@"struct".field_names) |field| {
            const value = record.object.get("rollback_" ++ field) orelse break;
            if (value != .string or !gitRefSafe(value.string) or std.mem.eql(u8, value.string, "?")) break;
            @field(state, field) = value.string;
        } else return state;
    }
    return null;
}

fn saveNetCache(ctx: *UpdateCtx, alloc: std.mem.Allocator, src: Source, release: net_update.Release, version: []const u8) !void {
    const store = ctx.store orelse return;
    var cache: std.json.ObjectMap = .empty;
    try cache.put(alloc, "version", .{ .string = version });
    try cache.put(alloc, "remote_version", .{ .string = release.version });
    try cache.put(alloc, "is_valid", .{ .bool = true });
    try cache.put(alloc, "last_error", .{ .string = "" });
    var info: std.json.Array = .init(alloc);
    try info.append(.{ .string = release.url });
    try info.append(.{ .string = "application/zip" });
    try info.append(.{ .integer = @intCast(release.size) });
    try cache.put(alloc, "dl_info", .{ .array = info });
    try store.insertItem(alloc, net_cache_namespace, try netCacheKey(alloc, src.name), .{ .object = cache });
}

/// Record a finished install. The new files are already live, so a store
/// failure must not stop the service restart.
fn saveInstalled(ctx: *UpdateCtx, alloc: std.mem.Allocator, src: Source, release: net_update.Release) void {
    saveNetCache(ctx, alloc, src, release, release.version) catch |err|
        std.log.warn("installed release of '{s}' not recorded: {}", .{ src.name, err });
}

/// A single DataStore segment, including for dotted or empty source names.
fn netCacheKey(alloc: std.mem.Allocator, name: []const u8) ![]const u8 {
    return alloc.print("x{x}", .{name});
}

fn netCacheValid(cache: std.json.Value) bool {
    if (cache != .object) return false;
    for ([_][]const u8{ "version", "remote_version" }) |field| {
        const value = cache.object.get(field) orelse return false;
        if (value != .string or value.string.len == 0 or !std.unicode.utf8ValidateSlice(value.string)) return false;
    }
    for ([_][]const u8{ "rollback_version", "last_error" }) |field| if (cache.object.get(field)) |value| {
        if (value != .string or !std.unicode.utf8ValidateSlice(value.string)) return false;
    };
    if (cache.object.get("is_valid")) |value| if (value != .bool) return false;
    if (cache.object.get("dl_info")) |info| {
        if (info != .array or info.array.items.len != 3) return false;
        for (info.array.items[0..2]) |value| if (value != .string or !std.unicode.utf8ValidateSlice(value.string)) return false;
        const size = info.array.items[2];
        if (size != .integer or size.integer < 0 or size.integer > 128 * 1024 * 1024) return false;
    }
    return true;
}

/// Prefer the private cache, then accept a literal legacy Moonraker key.
fn netCacheEntry(alloc: std.mem.Allocator, name: []const u8, own: std.json.Value, vendor: std.json.Value) !?std.json.Value {
    if (own == .object) if (own.object.get(try netCacheKey(alloc, name))) |value| {
        if (netCacheValid(value)) return value;
    };
    if (vendor == .object) if (vendor.object.get(name)) |value| {
        if (netCacheValid(value)) return value;
    };
    return null;
}

/// The stored record of a web or zip source, null when there is no valid one.
/// Reads single keys: the private key is one segment (`x<hex>`), the legacy key
/// is the source name with its dots taken literally.
fn storedNetCache(ctx: *UpdateCtx, alloc: std.mem.Allocator, name: []const u8) !std.json.Value {
    const store = ctx.store orelse return .null;
    if (try store.getItem(alloc, net_cache_namespace, try netCacheKey(alloc, name))) |own| if (netCacheValid(own)) return own;
    const legacy_key: @import("../store/datastore.zig").Key = .{ .segments = &.{name} };
    if (try store.getItem(alloc, "update_manager", legacy_key)) |legacy| if (netCacheValid(legacy)) return legacy;
    return .null;
}

/// Refresh one source's remote info; logs failures (storing `last_error` on
/// web/zip) so remaining sources and status still succeed (Moonraker parity).
fn refreshSource(ctx: *UpdateCtx, alloc: std.mem.Allocator, src: Source) !void {
    switch (src.type) {
        .git_repo => _ = gitFetch(ctx.io, alloc, src.repo_path, ctx),
        .web, .zip => refreshNet(ctx, alloc, src) catch |err| {
            if (err == error.Canceled) return err;
            std.log.warn("update refresh for '{s}' failed: {s}", .{ src.name, @errorName(err) });
        },
        .system => {},
    }
}

/// Add `last_error` to the stored record, keeping the release it describes.
fn saveNetError(ctx: *UpdateCtx, alloc: std.mem.Allocator, name: []const u8, version: []const u8, err: anyerror) !void {
    const store = ctx.store orelse return;
    const stored = try storedNetCache(ctx, alloc, name);
    var record: std.json.ObjectMap = if (stored == .object) stored.object else .empty;
    if (record.get("last_error")) |last| if (last == .string and std.mem.eql(u8, last.string, @errorName(err))) return;
    if (stored != .object) {
        try record.put(alloc, "version", .{ .string = version });
        try record.put(alloc, "remote_version", .{ .string = "?" });
    }
    try record.put(alloc, "last_error", .{ .string = @errorName(err) });
    try store.insertItem(alloc, net_cache_namespace, try netCacheKey(alloc, name), .{ .object = record });
}

fn refreshNet(ctx: *UpdateCtx, alloc: std.mem.Allocator, src: Source) !void {
    const io = ctx.io orelse return;
    if (src.repo_path.len == 0) return;
    const target = net_update.Target.open(alloc, io, src.repo_path, ctx.gitEnvironment()) catch |err| {
        std.log.warn("update refresh for '{s}' failed opening target {s}: {s}", .{ src.name, src.repo_path, @errorName(err) });
        return;
    };
    defer target.close(io);
    const current = target.read(alloc, io, src) catch |err| {
        std.log.warn("update refresh for '{s}' failed reading current release: {s}", .{ src.name, @errorName(err) });
        return;
    };
    var rate: http_get.RateLimit = .{};
    defer storeRateLimit(ctx, rate);
    const release = net_update.refresh(alloc, io, src, current, ctx.github_api_base, &rate) catch |err| {
        if (err != error.Canceled) try saveNetError(ctx, alloc, src.name, current.version, err);
        return err;
    };
    try saveNetCache(ctx, alloc, src, release, current.version);
}

fn restartServices(ctx: *UpdateCtx, alloc: std.mem.Allocator, src: Source) !bool {
    if (src.managed_services.len == 0) return false;
    var need_self_restart = false;
    for (src.managed_services) |service| {
        if (std.mem.eql(u8, service, "phobos") and ctx.self_restart != null) {
            notifyLine(ctx, alloc, src.name, 0, false, "Restarting service {s}", .{service});
            need_self_restart = true;
            continue;
        }
        const restart = ctx.restart_service orelse return error.ServiceUnavailable;
        const service_ctx = ctx.service_ctx orelse return error.ServiceUnavailable;
        notifyLine(ctx, alloc, src.name, 0, false, "Restarting service {s}", .{service});
        try restart(service_ctx, alloc, service);
    }
    return need_self_restart;
}

fn triggerSelfRestart(ctx: *UpdateCtx) !void {
    const restart = ctx.self_restart orelse return error.ServiceUnavailable;
    const restart_ctx = ctx.self_restart_ctx orelse return error.ServiceUnavailable;
    try restart(restart_ctx);
}

/// Run one git step of an update, storing its output as the failure text when it
/// fails.
fn updateGit(ctx: *UpdateCtx, alloc: std.mem.Allocator, path: []const u8, argv: []const []const u8) !void {
    const result = try gitRun(ctx.io orelse return error.IoUnavailable, alloc, path, argv, git_update_timeout_s, ctx);
    defer alloc.free(result.stdout);
    defer alloc.free(result.stderr);
    if (result.term == .exited and result.term.exited == 0) return;
    return gitFailed(ctx, if (result.stderr.len != 0) result.stderr else result.stdout);
}

/// Store `detail` as the failure text of the running operation and return
/// error.GitFailed.
fn gitFailed(ctx: *UpdateCtx, detail: []const u8) error{ OutOfMemory, GitFailed } {
    // Cut on a code-point boundary: a byte cap inside a multi-byte sequence
    // would store invalid UTF-8 that later JSON encoding rejects/mangles.
    const copy = try ctx.gpa.dupe(u8, unicode_case.truncateUtf8(detail, 32768));
    ctx.failure_mutex.lockUncancelable(ctx.clock_io);
    defer ctx.failure_mutex.unlock(ctx.clock_io);
    if (ctx.git_failure) |old| ctx.gpa.free(old);
    ctx.git_failure = copy;
    return error.GitFailed;
}

/// The text a completion line gives for `err`: the stored git failure, or the
/// error name.
fn failureText(ctx: *UpdateCtx, alloc: std.mem.Allocator, err: anyerror) []const u8 {
    if (err == error.GitFailed) if (ctx.copyGitFailure(alloc) catch null) |detail| {
        const trimmed = std.mem.trim(u8, detail, &std.ascii.whitespace);
        if (trimmed.len > 0 and std.unicode.utf8ValidateSlice(trimmed)) return trimmed;
    };
    return @errorName(err);
}

/// apt-get for the system source, then pip for a source with `requirements`.
fn updatePackages(ctx: *UpdateCtx, alloc: std.mem.Allocator, src: Source) !void {
    if (src.type == .system) try upgradePackages(ctx, alloc);
    if (src.requirements.len > 0) try pipInstallRequirements(ctx, alloc, src.requirements);
}

fn updateHandler(comptime name: ?[]const u8) fn (*anyopaque, std.json.Value, std.mem.Allocator) anyerror!std.json.Value {
    return struct {
        fn handle(ctx_ptr: *anyopaque, _: std.json.Value, alloc: std.mem.Allocator) anyerror!std.json.Value {
            const ctx: *UpdateCtx = @ptrCast(@alignCast(ctx_ptr));
            return if (name) |n| runUpdate(ctx, alloc, n) else runFullUpdate(ctx, alloc);
        }
    }.handle;
}

/// POST /machine/update/moonraker → "ok".
pub const handleUpdateMoonraker = updateHandler("moonraker");

/// POST /machine/update/klipper → "ok".
pub const handleUpdateKlipper = updateHandler("klipper");

/// Moonraker `AptCliProvider`: `apt-get update` then `apt-get upgrade --yes`,
/// both under `sudo DEBIAN_FRONTEND=noninteractive`.
pub fn upgradePackages(ctx: *UpdateCtx, alloc: std.mem.Allocator) !void {
    const sh = ctx.shell orelse return error.NoPackageProvider;
    const shell_ctx = ctx.shell_ctx orelse return error.NoPackageProvider;
    try sh(shell_ctx, alloc, "sudo DEBIAN_FRONTEND=noninteractive apt-get update");
    try sh(shell_ctx, alloc, "sudo DEBIAN_FRONTEND=noninteractive apt-get upgrade --yes");
}

/// POSIX single-quote one shell word: wrap in `'...'`, escaping embedded
/// single quotes as `'\''`. Safe for any byte string (a NUL would truncate
/// at execve, but such a path cannot name a file anyway).
pub fn shellQuote(alloc: std.mem.Allocator, word: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    try out.append(alloc, '\'');
    for (word) |c| {
        if (c == '\'') {
            try out.appendSlice(alloc, "'\\''");
        } else {
            try out.append(alloc, c);
        }
    }
    try out.append(alloc, '\'');
    return out.toOwnedSlice(alloc);
}

/// Join argv into one quoted shell command (`shellQuote`) for `ShellFn` runners
/// to prevent command injection from spaces or shell metacharacters.
pub fn shellJoin(alloc: std.mem.Allocator, argv: []const []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    for (argv, 0..) |arg, i| {
        if (i != 0) try out.append(alloc, ' ');
        const quoted = try shellQuote(alloc, arg);
        defer alloc.free(quoted);
        try out.appendSlice(alloc, quoted);
    }
    return out.toOwnedSlice(alloc);
}

/// Moonraker `AsyncPipExecutor.install_packages` for a requirements file:
/// `pip install -r <path>`. The path is single-quoted before it reaches the
/// shell string.
pub fn pipInstallRequirements(ctx: *UpdateCtx, alloc: std.mem.Allocator, requirements: []const u8) !void {
    const sh = ctx.shell orelse return error.NoPackageProvider;
    const shell_ctx = ctx.shell_ctx orelse return error.NoPackageProvider;
    const cmd = try shellJoin(alloc, &.{ "pip", "install", "-r", requirements });
    defer alloc.free(cmd);
    try sh(shell_ctx, alloc, cmd);
}

/// POST /machine/update/system → "ok" after apt-get update and upgrade.
pub const handleUpdateSystem = updateHandler("system");

/// POST /machine/update/client?name=<name> and /machine/update/upgrade → "ok".
/// Without a `name` param both are a full update (`_handle_update_request`).
pub fn handleUpdateClient(ctx_ptr: *anyopaque, params: std.json.Value, alloc: std.mem.Allocator) anyerror!std.json.Value {
    const ctx: *UpdateCtx = @ptrCast(@alignCast(ctx_ptr));
    const name = (try webreq.optional([]const u8, params, "name")) orelse return runFullUpdate(ctx, alloc);
    return runUpdate(ctx, alloc, name);
}

/// Full update across every source, with the same Git and package commands as
/// a single-source update. Undetected sources are left out. A failure sends
/// "Error updating <source>: <err>".
fn runFullUpdate(ctx: *UpdateCtx, alloc: std.mem.Allocator) anyerror!std.json.Value {
    if (ctx.isPrinting()) return error.UpdateRefusedPrinting;
    for (ctx.sources) |src| {
        if (src.undetected()) continue;
        if ((src.type == .system or src.requirements.len > 0) and ctx.shell == null) return error.NoPackageProvider;
    }
    const proc_id = nextProcId(ctx);
    try ctx.queueMutation(full_update);
    defer ctx.endMutation();

    notifyLine(ctx, alloc, "full", proc_id, false, "Preparing full software update...", .{});
    var need_self_restart = false;
    for (ctx.sources) |src| {
        if (src.undetected()) continue;
        notifyLine(ctx, alloc, "full", proc_id, false, "Updating {s}...", .{src.name});
        const wants_self = updateSource(ctx, alloc, src) catch |err| {
            notifyLine(ctx, alloc, "full", proc_id, true, "Error updating {s}: {s}", .{ src.name, failureText(ctx, alloc, err) });
            return err;
        };
        if (wants_self) need_self_restart = true;
    }
    if (need_self_restart) triggerSelfRestart(ctx) catch |err| {
        notifyLine(ctx, alloc, "full", proc_id, true, "Error updating phobos: {s}", .{failureText(ctx, alloc, err)});
        return err;
    };
    notifyLine(ctx, alloc, "full", proc_id, true, "Full Update Complete", .{});
    return .{ .string = "ok" };
}

/// POST /machine/update/full → "ok". See `runFullUpdate`.
pub const handleFull = updateHandler(null);

// --- POST /machine/update/recover → machine.update.recover ---

/// Recover source (`_handle_repo_recovery`): git hard = `reset --hard HEAD` +
/// `clean -fd`; git soft = restore modified, checkout primary branch, reset to
/// HEAD if in `origin/<branch>` else `origin/<branch>` (no reclone). Under
/// `--compat forge-x`, web/zip uses `recoverNet` (Forge-X d8c38d6). Failure
/// emits `"Error Recovering <app>"` + error.
pub fn handleRecover(ctx_ptr: *anyopaque, params: std.json.Value, alloc: std.mem.Allocator) anyerror!std.json.Value {
    const ctx: *UpdateCtx = @ptrCast(@alignCast(ctx_ptr));
    if (ctx.isPrinting()) return error_text.failWith(error.UpdateRefusedPrinting, .bad_request, "Recovery Attempt Refused: Klippy is printing", .{});
    const app = try webreq.required([]const u8, params, "name");
    const hard = ((try webreq.optional(bool, params, "hard")) orelse false);
    _ = ((try webreq.optional(bool, params, "update_deps")) orelse false);
    const src = ctx.findSource(app) orelse return unknownUpdater(app);
    const net = (src.type == .web or src.type == .zip) and ctx.compatibility == .forge_x;
    if ((!src.isGit() or src.undetected()) and !net) return error_text.fail(error.InvalidParams, "Updater {s} is not a Git Repo Type", .{app});

    const proc_id = nextProcId(ctx);
    try ctx.queueMutation("");
    defer ctx.endMutation();

    notifyLine(ctx, alloc, app, proc_id, false, "Recovering {s}...", .{app});
    // Git runs only when io and a repo path are set. Unit tests leave io null.
    var need_self_restart = false;
    if (ctx.io != null) {
        if (src.repo_path.len > 0) need_self_restart = (if (net) recoverNet(ctx, alloc, src) else recoverRepo(ctx, alloc, src, hard)) catch |err| {
            notifyLine(ctx, alloc, app, proc_id, false, "Error Recovering {s}", .{app});
            notifyLine(ctx, alloc, app, proc_id, true, "{s}", .{failureText(ctx, alloc, err)});
            return err;
        };
    }
    if (need_self_restart) triggerSelfRestart(ctx) catch |err| {
        notifyLine(ctx, alloc, app, proc_id, false, "Error Recovering {s}", .{app});
        notifyLine(ctx, alloc, app, proc_id, true, "{s}", .{failureText(ctx, alloc, err)});
        return err;
    };
    notifyLine(ctx, alloc, app, proc_id, true, "{s} recovery finished", .{app});
    return .{ .string = "ok" };
}

/// Forge-X `ZipDeploy.recover`: reinstall the configured repository's latest
/// release, ignoring the cached release and the broken install's metadata,
/// then restart the source's services.
fn recoverNet(ctx: *UpdateCtx, alloc: std.mem.Allocator, src: Source) !bool {
    const io = ctx.io orelse return error.IoUnavailable;
    var rate: http_get.RateLimit = .{};
    defer storeRateLimit(ctx, rate);
    const release = try net_update.refresh(alloc, io, src, .{ .version = "?" }, ctx.github_api_base, &rate);
    {
        try ctx.commands.lock(ctx.clock_io);
        defer ctx.commands.unlock(ctx.clock_io);
        if (ctx.isPrinting()) return error.UpdateRefusedPrinting;
        const target = try net_update.Target.open(alloc, io, src.repo_path, ctx.gitEnvironment());
        defer target.close(io);
        _ = try net_update.install(alloc, io, target, src, release, true);
        saveInstalled(ctx, alloc, src, release);
    }
    return try restartServices(ctx, alloc, src);
}

fn recoverRepo(ctx: *UpdateCtx, alloc: std.mem.Allocator, src: Source, hard: bool) !bool {
    const io = ctx.io orelse return false;
    {
        try ctx.commands.lock(ctx.clock_io);
        defer ctx.commands.unlock(ctx.clock_io);
        if (ctx.isPrinting()) return error.UpdateRefusedPrinting;
        const path = src.repo_path;
        const head = gitOutput(io, alloc, path, &.{ "rev-parse", "HEAD" }, ctx);
        if (hard) {
            try updateGit(ctx, alloc, path, &.{ "reset", "--hard", "HEAD" });
            try updateGit(ctx, alloc, path, &.{ "clean", "-fd" });
        } else {
            if (!gitRefSafe(src.branch)) return gitFailed(ctx, "Invalid primary_branch");
            const remote_ref = try alloc.print("{s}{s}", .{ remotes_prefix, src.branch });
            // Restoring fails without tracked files; the reset still applies.
            _ = gitCheck(io, alloc, path, &.{ "checkout", "--", "." }, ctx);
            try updateGit(ctx, alloc, path, &.{ "checkout", src.branch, "--" });
            const keep = head != null and gitIsAncestor(io, alloc, path, head.?, remote_ref, ctx) == true;
            try updateGit(ctx, alloc, path, &.{ "reset", "--hard", if (keep) head.? else remote_ref });
        }
        // Moonraker drops the older rollback state: only the recovered commit
        // is known to be good.
        if (currentBranch(io, alloc, path, ctx)) |branch|
            if (gitOutput(io, alloc, path, &.{ "rev-parse", "HEAD" }, ctx)) |commit|
                if (gitOutput(io, alloc, path, &describe_head, ctx)) |version|
                    saveRollback(ctx, alloc, src.name, .{ .commit = commit, .branch = branch, .version = version });
    }
    return try restartServices(ctx, alloc, src);
}

// --- POST /machine/update/rollback → machine.update.rollback ---

const RollbackOutcome = enum { none, done, done_self_restart };

/// Roll back source (`_handle_rollback`): previous web/zip install or
/// `rollbackRepo` for git; emits `"Rollback not performed"` if unavailable, or
/// `"Error Rolling Back <app>"` on failure.
pub fn handleRollback(ctx_ptr: *anyopaque, params: std.json.Value, alloc: std.mem.Allocator) anyerror!std.json.Value {
    const ctx: *UpdateCtx = @ptrCast(@alignCast(ctx_ptr));
    if (ctx.isPrinting()) return error_text.failWith(error.UpdateRefusedPrinting, .bad_request, "Rollback Attempt Refused: Klippy is printing", .{});
    const app = try webreq.required([]const u8, params, "name");
    const src = ctx.findSource(app) orelse return unknownUpdater(app);
    if (src.type == .system or src.undetected()) return error.InvalidParams;

    const proc_id = nextProcId(ctx);
    try ctx.queueMutation("");
    defer ctx.endMutation();

    notifyLine(ctx, alloc, app, proc_id, false, "Rolling Back {s}...", .{app});
    const outcome = rollbackSource(ctx, alloc, src) catch |err| {
        notifyLine(ctx, alloc, app, proc_id, false, "Error Rolling Back {s}", .{app});
        notifyLine(ctx, alloc, app, proc_id, true, "{s}", .{failureText(ctx, alloc, err)});
        return err;
    };
    if (outcome == .done_self_restart) triggerSelfRestart(ctx) catch |err| {
        notifyLine(ctx, alloc, app, proc_id, false, "Error Rolling Back {s}", .{app});
        notifyLine(ctx, alloc, app, proc_id, true, "{s}", .{failureText(ctx, alloc, err)});
        return err;
    };
    if (outcome != .none) {
        notifyLine(ctx, alloc, app, proc_id, true, "{s} rollback finished", .{app});
    } else notifyLine(ctx, alloc, app, proc_id, true, "Rollback not performed", .{});
    return .{ .string = "ok" };
}

fn rollbackSource(ctx: *UpdateCtx, alloc: std.mem.Allocator, src: Source) !RollbackOutcome {
    {
        try ctx.commands.lock(ctx.clock_io);
        defer ctx.commands.unlock(ctx.clock_io);
        if (ctx.isPrinting()) return error.UpdateRefusedPrinting;
        if (src.type == .git_repo) {
            if (!try rollbackRepo(ctx, alloc, src)) return .none;
        } else {
            const io = ctx.io orelse return error.IoUnavailable;
            const target = try net_update.Target.open(alloc, io, src.repo_path, ctx.gitEnvironment());
            defer target.close(io);
            try net_update.rollback(alloc, io, target, src);
        }
    }
    return if (try restartServices(ctx, alloc, src)) .done_self_restart else .done;
}

/// GitRepo.rollback: check out the recorded branch and hard-reset it to the
/// recorded commit. False without a record or when already there. The caller
/// holds `commands`.
fn rollbackRepo(ctx: *UpdateCtx, alloc: std.mem.Allocator, src: Source) !bool {
    const io = ctx.io orelse return false;
    const store = ctx.store orelse return false;
    const state = (try rollbackState(alloc, src.name, try store.getNamespace(alloc, net_cache_namespace), try store.getNamespace(alloc, "update_manager"))) orelse return false;
    const head = gitOutput(io, alloc, src.repo_path, &.{ "rev-parse", "HEAD" }, ctx) orelse return error.GitFailed;
    if (!std.mem.eql(u8, currentBranch(io, alloc, src.repo_path, ctx) orelse "", state.branch)) {
        try updateGit(ctx, alloc, src.repo_path, &.{ "checkout", state.branch, "--" });
    } else if (std.mem.eql(u8, head, state.commit)) return false;
    try updateGit(ctx, alloc, src.repo_path, &.{ "reset", "--hard", state.commit });
    return true;
}

// --- Registration ---
//
// Every path is registered POST-only (except status which is GET-only), so each
// derives a single dotted JSON-RPC method name matching Moonraker:
//   /machine/update/status   GET  → machine.update.status
//   /machine/update/refresh  POST → machine.update.refresh
//   ... etc.

pub fn registerUpdateManager(reg: *Registry, ctx: *UpdateCtx) !void {
    const c: *anyopaque = @ptrCast(ctx);

    // Command state has its own mutex; subprocess waits never hold Core.
    try reg.registerEndpoint(.{ .path = "/machine/update/status", .methods = &.{.GET}, .off_core = true }, c, handleStatus);
    try reg.registerEndpoint(.{ .path = "/machine/update/refresh", .methods = &.{.POST}, .off_core = true, .brief = true }, c, handleRefresh);
    try reg.registerEndpoint(.{ .path = "/machine/update/upgrade", .methods = &.{.POST}, .off_core = true, .brief = true }, c, handleUpdateClient);
    try reg.registerEndpoint(.{ .path = "/machine/update/full", .methods = &.{.POST}, .off_core = true, .brief = true }, c, handleFull);
    try reg.registerEndpoint(.{ .path = "/machine/update/moonraker", .methods = &.{.POST}, .off_core = true, .brief = true }, c, handleUpdateMoonraker);
    try reg.registerEndpoint(.{ .path = "/machine/update/klipper", .methods = &.{.POST}, .off_core = true, .brief = true }, c, handleUpdateKlipper);
    try reg.registerEndpoint(.{ .path = "/machine/update/system", .methods = &.{.POST}, .off_core = true, .brief = true }, c, handleUpdateSystem);
    try reg.registerEndpoint(.{ .path = "/machine/update/client", .methods = &.{.POST}, .off_core = true, .brief = true }, c, handleUpdateClient);
    try reg.registerEndpoint(.{ .path = "/machine/update/recover", .methods = &.{.POST}, .off_core = true, .brief = true }, c, handleRecover);
    try reg.registerEndpoint(.{ .path = "/machine/update/rollback", .methods = &.{.POST}, .off_core = true, .brief = true }, c, handleRollback);
}

// ===========================================================================
// Tests
// ===========================================================================

const testing = std.testing;

fn objParams(alloc: std.mem.Allocator, json_str: []const u8) !std.json.Value {
    const p = try std.json.parseFromSlice(std.json.Value, alloc, json_str, .{});
    return p.value;
}

/// `default_sources` with repository paths. The tests leave `io` null, so no
/// Git command runs on them.
const detected_sources = blk: {
    var sources = default_sources;
    for (sources[1..]) |*src| src.repo_path = "/no/such/repo";
    break :blk sources;
};

fn testCtx() UpdateCtx {
    return .{ .clock_io = testing.io, .gpa = testing.allocator, .sources = &detected_sources, .bus = null, .io = null };
}

test "sourcesFromConfig status shape: version_info mirrors configured sources" {
    const alloc = std.testing.allocator;
    const body = "[update_manager]\nenable_system_updates: False\n\n[update_manager forge-x]\ntype: git_repo\nchannel: dev\npath: /no/such/forge-x\norigin: https://github.com/DrA1ex/ff5m.git\nprimary_branch: 1.4.2\n\n[update_manager fluidd]\ntype: web\nrepo: fluidd-core/fluidd\npath: /no/such/fluidd\n\n[update_manager guppyscreen]\ntype: zip\nchannel: stable\nrepo: DrA1ex/guppyscreen\npath: /no/such/guppy\n";
    var cfg = config_helper.ConfigParser.init(alloc);
    defer cfg.deinit();
    try cfg.parseString(body);
    var sources_arena = std.heap.ArenaAllocator.init(alloc);
    defer sources_arena.deinit();
    const sources = try sourcesFromConfig(sources_arena.allocator(), &cfg, null);
    var ctx = UpdateCtx{ .clock_io = std.testing.io, .gpa = alloc, .sources = sources, .bus = null, .io = null };
    defer ctx.deinit();
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const status = try handleStatus(@ptrCast(&ctx), .null, arena.allocator());
    const info = status.object.get("version_info").?.object;
    try std.testing.expect(info.get("system") == null);
    try std.testing.expectEqualStrings("git_repo", info.get("forge-x").?.object.get("configured_type").?.string);
    try std.testing.expectEqualStrings("dev", info.get("forge-x").?.object.get("channel").?.string);
    try std.testing.expectEqualStrings("1.4.2", info.get("forge-x").?.object.get("branch").?.string);
    try std.testing.expectEqualStrings("https://github.com/DrA1ex/ff5m.git", info.get("forge-x").?.object.get("remote_url").?.string);
    try std.testing.expectEqualStrings("web", info.get("fluidd").?.object.get("configured_type").?.string);
    try std.testing.expectEqualStrings("zip", info.get("guppyscreen").?.object.get("configured_type").?.string);
}

test "Forge-X skip markers affect automatic refresh only" {
    var db = try @import("../store/sqlite_store.zig").SqliteStore.open(testing.io, ":memory:");
    defer db.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var marker: std.json.ObjectMap = .empty;
    try marker.put(a, "last_cfg_hash", .{ .string = "***skip***" });
    try db.dataStore().insertItem(a, "update_manager", "moonraker", .{ .object = marker });
    var ctx = testCtx();
    defer ctx.deinit();
    ctx.store = db.dataStore();
    const cached = try db.dataStore().getNamespace(a, "update_manager");
    try testing.expect(!skipAutomaticRefresh(&ctx, "moonraker", cached));
    ctx.compatibility = .forge_x;
    try testing.expect(skipAutomaticRefresh(&ctx, "moonraker", cached));
    try testing.expect(!skipAutomaticRefresh(&ctx, "klipper", cached));
    try testing.expect(!skipAutomaticRefresh(&ctx, "moonraker", .null));
    _ = try handleRefresh(&ctx, .null, a);
}

test "Forge-X failed service verification prevents Git commands" {
    const Verify = struct {
        calls: usize = 0,
        fn run(raw: *anyopaque, _: std.mem.Allocator, name: []const u8) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.calls += 1;
            try testing.expectEqualStrings("forge-x", name);
            return error.PreflightRejected;
        }
    };
    var verify: Verify = .{};
    const sources = [_]Source{.{ .name = "forge-x", .type = .git_repo, .repo_path = "does-not-exist", .managed_services = &.{"forge-x"} }};
    var ctx = testCtx();
    defer ctx.deinit();
    ctx.compatibility = .forge_x;
    ctx.sources = &sources;
    ctx.verify_service = Verify.run;
    ctx.service_ctx = &verify;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    try testing.expectError(error.PreflightRejected, runUpdate(&ctx, arena_state.allocator(), "forge-x"));
    try testing.expectEqual(@as(usize, 1), verify.calls);
    try testing.expect(!ctx.busy.load(.acquire));
}

test "update caches persist dotted and plain source names separately across reopen" {
    var temp = testing.tmpDir(.{});
    defer temp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const root = try temp.dir.realPathFileAlloc(testing.io, ".", a);
    const path = try a.printSentinel("{s}/updates.db", .{root}, 0);
    const SqliteStore = @import("../store/sqlite_store.zig").SqliteStore;
    var db = try SqliteStore.open(testing.io, path);
    var open = true;
    defer if (open) db.deinit();
    const sources = [_]Source{
        .{ .name = "foo.bar", .type = .web },
        .{ .name = "foo", .type = .web },
    };
    var ctx: UpdateCtx = .{ .clock_io = testing.io, .gpa = testing.allocator, .sources = &sources, .bus = null, .store = db.dataStore() };
    defer ctx.deinit();
    try saveNetCache(&ctx, a, sources[0], .{ .version = "dot.remote", .url = "http://127.0.0.1/dot.zip", .size = 42 }, "dot.current");
    try saveNetCache(&ctx, a, sources[1], .{ .version = "plain.remote", .url = "http://127.0.0.1/plain.zip", .size = 24 }, "plain.current");
    db.deinit();
    open = false;
    db = try SqliteStore.open(testing.io, path);
    open = true;
    ctx.store = db.dataStore();
    const status = try handleStatus(&ctx, .null, a);
    const info = status.object.get("version_info").?.object;
    try testing.expectEqualStrings("dot.current", info.get("foo.bar").?.object.get("version").?.string);
    try testing.expectEqualStrings("dot.remote", info.get("foo.bar").?.object.get("remote_version").?.string);
    try testing.expectEqualStrings("plain.current", info.get("foo").?.object.get("version").?.string);
    try testing.expectEqualStrings("plain.remote", info.get("foo").?.object.get("remote_version").?.string);
    const cached = try db.dataStore().getNamespace(a, net_cache_namespace);
    try testing.expectEqual(@as(usize, 2), cached.object.count());
    const dotted = (try netCacheEntry(a, "foo.bar", cached, .null)).?;
    const plain = (try netCacheEntry(a, "foo", cached, .null)).?;
    try testing.expectEqualStrings("http://127.0.0.1/dot.zip", net_update.cachedRelease(dotted).?.url);
    try testing.expectEqualStrings("http://127.0.0.1/plain.zip", net_update.cachedRelease(plain).?.url);
    try testing.expectEqualStrings("x666f6f2e626172", try netCacheKey(a, "foo.bar"));
    try testing.expectEqualStrings("x666f6f", try netCacheKey(a, "foo"));
}

test "invalid private update records fall back to literal vendor cache entries" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const vendor = try objParams(a, "{\"foo.bar\":{\"version\":\"legacy.current\",\"remote_version\":\"legacy.remote\"}}");
    var own: std.json.ObjectMap = .empty;
    const key = try netCacheKey(a, "foo.bar");
    for ([_][]const u8{
        "null",
        "{\"version\":42,\"remote_version\":\"bad\"}",
        "{\"version\":\"bad\",\"remote_version\":\"bad\",\"is_valid\":\"true\"}",
        "{\"version\":\"bad\",\"remote_version\":\"bad\",\"dl_info\":[\"http://127.0.0.1/bad\",\"zip\",-1]}",
    }) |body| {
        try own.put(a, key, try objParams(a, body));
        const entry = (try netCacheEntry(a, "foo.bar", .{ .object = own }, vendor)).?;
        try testing.expectEqualStrings("legacy.current", entry.object.get("version").?.string);
    }
    try own.put(a, key, try objParams(a, "{\"version\":\"private.current\",\"remote_version\":\"private.remote\"}"));
    const entry = (try netCacheEntry(a, "foo.bar", .{ .object = own }, vendor)).?;
    try testing.expectEqualStrings("private.current", entry.object.get("version").?.string);
    try testing.expect((try netCacheEntry(a, "foo", .{ .object = own }, vendor)) == null);
}

test "fuzz update cache keys roundtrip arbitrary bytes and validate stored fields" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *testing.Smith) !void {
            var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena_state.deinit();
            const a = arena_state.allocator();
            var bytes: [64]u8 = undefined;
            smith.bytesWithHash(&bytes, 0);
            const name = bytes[0..smith.valueRangeAtMost(u8, 0, bytes.len)];
            const key = try netCacheKey(a, name);
            try testing.expectEqual(@as(usize, name.len * 2 + 1), key.len);
            try testing.expect(std.mem.findScalar(u8, key, '.') == null);
            var decoded: [64]u8 = undefined;
            try testing.expectEqualSlices(u8, name, try std.fmt.hexToBytes(&decoded, key[1..]));
            var record: std.json.ObjectMap = .empty;
            try record.put(a, "version", .{ .string = &bytes });
            try record.put(a, "remote_version", .{ .string = "remote" });
            try record.put(a, "last_error", if (smith.value(bool)) .{ .integer = -1 } else .{ .string = "" });
            const value: std.json.Value = .{ .object = record };
            var cache: std.json.ObjectMap = .empty;
            try cache.put(a, key, value);
            const result = try netCacheEntry(a, name, .{ .object = cache }, .null);
            try testing.expectEqual(netCacheValid(value), result != null);
        }
    }.run, .{});
}

test "status reads persistent git and web versions without refreshing" {
    var db = try @import("../store/sqlite_store.zig").SqliteStore.open(testing.io, ":memory:");
    defer db.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const store = db.dataStore();
    try store.insertItem(a, "update_manager", "forge-x", try objParams(a,
        \\{"is_valid":true,"git_owner":"DrA1ex","git_repo_name":"ff5m","git_remote":"origin","git_branch":"1.4.2","current_version":"1.4.2-beta-4-16-g69663338","upstream_version":"1.4.2-beta-4-16-g69663338","rollback_version":"1.4.2-beta-4-0-g95d1771d","current_commit":"69663338","upstream_commit":"69663338","head_detached":false,"modified_files":[],"untracked_files":[],"commits_behind":[],"cbh_count":0,"git_messages":[],"corrupt":false}
    ));
    try store.insertItem(a, "update_manager", "fluidd", try objParams(a,
        \\{"is_valid":true,"version":"v1.37.7","remote_version":"1.37.7","rollback_version":"v1.37.6","last_error":""}
    ));
    const sources = [_]Source{
        default_sources[1],
        .{ .name = "forge-x", .type = .git_repo, .owner = "DrA1ex", .repo_name = "ff5m", .repo_path = "/no/such/repo", .branch = "1.4.2" },
        .{ .name = "fluidd", .type = .web, .owner = "fluidd-core", .repo_name = "fluidd" },
    };
    var ctx = UpdateCtx{ .clock_io = std.testing.io, .gpa = testing.allocator, .sources = &sources, .store = store, .bus = null };
    defer ctx.deinit();
    const result = try handleStatus(&ctx, .null, a);
    const info = result.object.get("version_info").?.object;
    const git = info.get("forge-x").?.object;
    try testing.expectEqualStrings("1.4.2-beta-4-16-g69663338", git.get("full_version_string").?.string);
    try testing.expectEqualStrings("1.4.2-beta-4-16", git.get("version").?.string);
    try testing.expectEqualStrings("1.4.2-beta-4-16", git.get("remote_version").?.string);
    try testing.expectEqualStrings("1.4.2-beta-4-0", git.get("rollback_version").?.string);
    try testing.expectEqualStrings("69663338", git.get("current_hash").?.string);
    try testing.expectEqual(false, git.get("repo_detected").?.bool);
    const web = info.get("fluidd").?.object;
    try testing.expectEqualStrings("v1.37.7", web.get("version").?.string);
    try testing.expectEqualStrings("1.37.7", web.get("remote_version").?.string);
    try testing.expectEqualStrings("v1.37.6", web.get("rollback_version").?.string);
    try testing.expectEqual(@as(usize, 0), info.get("moonraker").?.object.count());
    try testing.expect(!ctx.initial_refresh_done);
}

test "status reports the live repository over a stale cached git record" {
    var repo = try TestRepo.init();
    defer repo.deinit();
    const io = testing.io;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expect(gitCheck(io, a, repo.path, &.{ "-c", "user.name=fixture", "-c", "user.email=fixture@example.invalid", "-c", "commit.gpgsign=false", "commit", "--allow-empty", "-m", "upstream" }, null));
    try testing.expect(gitFetch(io, a, repo.path, null));
    const parent = gitOutput(io, a, repo.path, &.{ "rev-parse", "HEAD~1" }, null).?;
    defer a.free(parent);
    try testing.expect(gitCheck(io, a, repo.path, &.{ "reset", "-q", "--hard", parent }, null));
    const head = gitOutput(io, a, repo.path, &.{ "rev-parse", "HEAD" }, null).?;
    const remote = gitOutput(io, a, repo.path, &.{ "rev-parse", "origin/main" }, null).?;
    try testing.expect(gitCheck(io, a, repo.path, &.{ "tag", "main", "HEAD" }, null));

    var db = try @import("../store/sqlite_store.zig").SqliteStore.open(io, ":memory:");
    defer db.deinit();
    const store = db.dataStore();
    try store.insertItem(a, "update_manager", "forge-x", try objParams(a,
        \\{"is_valid":true,"git_branch":"old","current_version":"1.0-1-g69663338","upstream_version":"1.0-1-g69663338","rollback_version":"1.0-0-g95d1771d","current_commit":"69663338","upstream_commit":"69663338","head_detached":false,"untracked_files":[],"commits_behind":[],"cbh_count":0}
    ));
    const sources = [_]Source{.{ .name = "forge-x", .type = .git_repo, .owner = "DrA1ex", .repo_name = "ff5m", .repo_path = repo.path, .branch = "main" }};
    var ctx = UpdateCtx{ .clock_io = io, .gpa = testing.allocator, .sources = &sources, .store = store, .bus = null, .io = io };
    defer ctx.deinit();
    const result = try handleStatus(&ctx, .null, a);
    const git = result.object.get("version_info").?.object.get("forge-x").?.object;
    try testing.expectEqualStrings(head, git.get("current_hash").?.string);
    try testing.expectEqualStrings(remote, git.get("remote_hash").?.string);
    try testing.expectEqualStrings("main", git.get("branch").?.string);
    try testing.expectEqual(@as(i64, 1), git.get("commits_behind_count").?.integer);
    try testing.expectEqual(@as(usize, 1), git.get("commits_behind").?.array.items.len);
    try testing.expectEqualStrings("main-0", git.get("version").?.string);
    try testing.expect(std.mem.startsWith(u8, git.get("remote_version").?.string, "main-1"));
    try testing.expectEqualStrings("1.0-0", git.get("rollback_version").?.string);
}

test "live versions use Moonraker's short form with and without a tag" {
    var repo = try TestRepo.init();
    defer repo.deinit();
    try testing.expect(gitFetch(testing.io, testing.allocator, repo.path, null));
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const src: Source = .{ .name = "fixture", .type = .git_repo, .repo_path = repo.path, .branch = "main" };
    const untagged = (try buildGitStatus(testing.io, arena.allocator(), src, null)).object;
    try testing.expectEqualStrings("v0.0.0-1", untagged.get("version").?.string);
    try testing.expectEqualStrings("v0.0.0-1", untagged.get("remote_version").?.string);
    try testing.expectEqual(@as(usize, 8), untagged.get("full_version_string").?.string.len);

    // On the tagged commit itself both sides must read the same, or a client
    // offers an update that does not exist.
    try testing.expect(gitCheck(testing.io, testing.allocator, repo.path, &.{ "tag", "v1.0" }, null));
    const tagged = (try buildGitStatus(testing.io, arena.allocator(), src, null)).object;
    try testing.expectEqualStrings("v1.0-0", tagged.get("version").?.string);
    try testing.expectEqualStrings("v1.0-0", tagged.get("remote_version").?.string);
    try testing.expect(std.mem.startsWith(u8, tagged.get("full_version_string").?.string, "v1.0-0-g"));
}

test "commits behind keep every field, their tags and the full count" {
    var repo = try TestRepo.init();
    defer repo.deinit();
    const base = gitOutput(testing.io, testing.allocator, repo.path, &.{ "rev-parse", "HEAD" }, null).?;
    defer testing.allocator.free(base);
    try testCommit(repo.path, "first\n\nbody: with a colon");
    try testing.expect(gitCheck(testing.io, testing.allocator, repo.path, &.{ "tag", "v1.1" }, null));
    for (0..100) |_| try testCommit(repo.path, "later");
    try testing.expect(gitFetch(testing.io, testing.allocator, repo.path, null));
    try testing.expect(gitCheck(testing.io, testing.allocator, repo.path, &.{ "reset", "-q", "--hard", base }, null));
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const src: Source = .{ .name = "fixture", .type = .git_repo, .repo_path = repo.path, .branch = "main" };
    const status = (try buildGitStatus(testing.io, arena.allocator(), src, null)).object;
    // 101 commits behind, 100 listed, the first 30 kept. The tagged commit is
    // the oldest one and falls outside the listing.
    try testing.expectEqual(@as(i64, 101), status.get("commits_behind_count").?.integer);
    const commits = status.get("commits_behind").?.array.items;
    try testing.expectEqual(@as(usize, 30), commits.len);
    for (commits) |commit| {
        try testing.expectEqual(@as(usize, 40), commit.object.get("sha").?.string.len);
        try testing.expectEqualStrings("later", commit.object.get("subject").?.string);
        try testing.expect(commit.object.get("tag").? == .null);
    }
    var tagged: std.json.Array = .init(arena.allocator());
    const log = gitOutput(testing.io, arena.allocator(), repo.path, &.{ "log", "v1.1", "--decorate-refs=refs/tags/*", commit_log_format, max_commits_arg }, null).?;
    try testing.expectEqual(@as(usize, 2), try parseCommits(arena.allocator(), log, &tagged));
    const first = tagged.items[0].object;
    try testing.expectEqualStrings("v1.1", first.get("tag").?.string);
    try testing.expectEqualStrings("first", first.get("subject").?.string);
    try testing.expectEqualStrings("body: with a colon", first.get("message").?.string);
    try testing.expectEqualStrings("", tagged.items[1].object.get("message").?.string);
}

test "channelAccepts agrees with Moonraker's GitVersion" {
    const Case = struct { tag: []const u8, stable: bool, beta: bool };
    for ([_]Case{
        .{ .tag = "v1", .stable = true, .beta = true },
        .{ .tag = "1.0.0", .stable = true, .beta = true },
        .{ .tag = "V2.3.4", .stable = true, .beta = true },
        .{ .tag = "v1.2.3-0", .stable = true, .beta = true },
        .{ .tag = "v1.2.3-5", .stable = false, .beta = true },
        .{ .tag = "v1.0-beta.1", .stable = false, .beta = true },
        .{ .tag = "v1.0-beta-3", .stable = false, .beta = true },
        .{ .tag = "v1.0rc2", .stable = false, .beta = true },
        .{ .tag = "v1.0_rc1", .stable = false, .beta = true },
        .{ .tag = "v1.0c1", .stable = false, .beta = true },
        .{ .tag = "v1.0.0b3-2", .stable = false, .beta = true },
        .{ .tag = "v1.0-pre", .stable = false, .beta = true },
        .{ .tag = "v1.0.0-preview2", .stable = false, .beta = true },
        .{ .tag = "v1.0-alpha", .stable = false, .beta = false },
        .{ .tag = "v1.0a1", .stable = false, .beta = false },
        .{ .tag = "nightly", .stable = false, .beta = false },
        .{ .tag = "v", .stable = false, .beta = false },
        .{ .tag = "v1.", .stable = false, .beta = false },
        .{ .tag = "v1.0-foo", .stable = false, .beta = false },
        .{ .tag = "v1.0.post1", .stable = false, .beta = false },
        .{ .tag = "release-1.0", .stable = false, .beta = false },
        .{ .tag = "", .stable = false, .beta = false },
    }) |case| {
        errdefer std.debug.print("tag '{s}'\n", .{case.tag});
        try testing.expectEqual(case.stable, channelAccepts("stable", case.tag));
        try testing.expectEqual(case.beta, channelAccepts("beta", case.tag));
    }
}

test "fuzz channelAccepts: stable releases are a subset of beta ones" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *testing.Smith) !void {
            const parts = [_][]const u8{ "v", "1", "0", ".", "-", "_", "alpha", "beta", "rc", "a", "b", "x" };
            var buffer: [64]u8 = undefined;
            var tag: std.Io.Writer = .fixed(&buffer);
            for (0..smith.valueRangeAtMostWithHash(u8, 0, 10, 0)) |_|
                try tag.writeAll(parts[smith.valueRangeAtMostWithHash(u8, 0, parts.len - 1, 1)]);
            const text = tag.buffered();
            if (channelAccepts("stable", text)) {
                try testing.expect(channelAccepts("beta", text));
                try testing.expect(std.mem.findAny(u8, text, "abx_") == null);
            }
        }
    }.run, .{});
}

test "listChangedFiles separates modified, untracked source and renamed files" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var modified: std.ArrayList(u8) = .empty;
    var untracked: std.ArrayList(u8) = .empty;
    try listChangedFiles(arena.allocator(), " M a.py\x00R  new.py\x00?? old.py\x00?? caf\u{e9}.py\x00?? notes.txt\x00", &modified, &untracked);
    try testing.expectEqualStrings("'a.py'", modified.items);
    try testing.expectEqualStrings("'caf\u{e9}.py'", untracked.items);
}

test "fuzz listChangedFiles: arbitrary listings only add names they contain" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *testing.Smith) !void {
            const alphabet = "\x00 MRC?a.py";
            var listing: [64]u8 = undefined;
            smith.bytesWithHash(&listing, 0);
            for (&listing) |*c| c.* = alphabet[c.* % alphabet.len];
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            var modified: std.ArrayList(u8) = .empty;
            var untracked: std.ArrayList(u8) = .empty;
            try listChangedFiles(arena.allocator(), &listing, &modified, &untracked);
            if (std.mem.findScalar(u8, &listing, 'M') == null) try testing.expectEqual(@as(usize, 0), modified.items.len);
            if (std.mem.find(u8, &listing, "??") == null) try testing.expectEqual(@as(usize, 0), untracked.items.len);
        }
    }.run, .{});
}

test "a git source follows its channel's release tags or stops at its pinned commit" {
    var origin = try TestRepo.init();
    defer origin.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const head = [_][]const u8{ "rev-parse", "HEAD" };
    const base = gitOutput(testing.io, a, origin.path, &head, null).?;
    // Commits of the same second sort by tag name, so the beta's sorts first.
    var commits: [4][]const u8 = undefined;
    for (&commits, [_][]const u8{ "v1.0", "1.1-beta.1", "v1.2-alpha.1", "" }) |*commit, tag| {
        try testCommit(origin.path, "release");
        commit.* = gitOutput(testing.io, a, origin.path, &head, null).?;
        if (tag.len > 0) try testing.expect(gitCheck(testing.io, a, origin.path, &.{ "tag", tag }, null));
    }
    const Case = struct { channel: []const u8 = "dev", pinned_commit: []const u8 = "", expected: []const u8, behind: i64 };
    for ([_]Case{
        .{ .channel = "stable", .expected = commits[0], .behind = 1 },
        .{ .channel = "beta", .expected = commits[1], .behind = 2 },
        .{ .expected = commits[3], .behind = 4 },
        .{ .pinned_commit = commits[2][0..10], .expected = commits[2], .behind = 3 },
        .{ .channel = "stable", .pinned_commit = base, .expected = base, .behind = 0 },
    }) |case| {
        var repo = try TestRepo.cloneAt(&origin, base);
        defer repo.deinit();
        const sources = [_]Source{.{ .name = "moonraker", .type = .git_repo, .repo_path = repo.path, .branch = "main", .channel = case.channel, .pinned_commit = case.pinned_commit }};
        const status = (try buildGitStatus(testing.io, a, sources[0], null)).object;
        try testing.expectEqualStrings(case.expected, status.get("remote_hash").?.string);
        try testing.expectEqual(case.behind, status.get("commits_behind_count").?.integer);
        try testing.expect(status.get("is_valid").?.bool);
        var ctx: UpdateCtx = .{ .clock_io = testing.io, .gpa = testing.allocator, .sources = &sources, .bus = null, .io = testing.io };
        defer ctx.deinit();
        _ = try handleUpdateMoonraker(&ctx, .null, a);
        try testing.expectEqualStrings(case.expected, gitOutput(testing.io, a, repo.path, &head, null).?);
        // Already there: the next update has nothing to do.
        _ = try handleUpdateMoonraker(&ctx, .null, a);
        try testing.expectEqualStrings(case.expected, gitOutput(testing.io, a, repo.path, &head, null).?);
        try testing.expectEqualStrings("main", currentBranch(testing.io, a, repo.path, null).?);
    }
}

test "a pinned commit the repository lacks is an anomaly and stops updates" {
    var origin = try TestRepo.init();
    defer origin.deinit();
    var repo = try TestRepo.cloneAt(&origin, "HEAD");
    defer repo.deinit();
    try testCommit(origin.path, "newer");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const before = gitOutput(testing.io, a, repo.path, &.{ "rev-parse", "HEAD" }, null).?;
    const sources = [_]Source{.{ .name = "moonraker", .type = .git_repo, .repo_path = repo.path, .branch = "main", .pinned_commit = "0123456789" }};
    const status = (try buildGitStatus(testing.io, a, sources[0], null)).object;
    try expectOnlyString(status.get("anomalies").?, "Pinned Commit 0123456789 does not exist");
    var ctx: UpdateCtx = .{ .clock_io = testing.io, .gpa = testing.allocator, .sources = &sources, .bus = null, .io = testing.io };
    defer ctx.deinit();
    _ = try handleUpdateMoonraker(&ctx, .null, a);
    try testing.expectEqualStrings(before, gitOutput(testing.io, a, repo.path, &.{ "rev-parse", "HEAD" }, null).?);
}

test "overlayLiveGit keeps cached versions when the repository is gone" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var status: std.json.ObjectMap = .empty;
    try status.put(a, "version", .{ .string = "v1.0-0" });
    try status.put(a, "repo_detected", .{ .bool = true });
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const src: Source = .{ .name = "gone", .type = .git_repo, .repo_path = try tmp.dir.realPathFileAlloc(testing.io, ".", a) };
    try overlayLiveGit(a, &status, (try buildGitStatus(testing.io, a, src, null)).object);
    try testing.expectEqualStrings("v1.0-0", status.get("version").?.string);
    try testing.expect(!status.get("repo_detected").?.bool);
    try expectOnlyString(status.get("warnings").?, "No git repo detected at configured path");
}

test "parseCommits keeps tagged commits past the thirtieth" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var log: std.ArrayList(u8) = .empty;
    for (0..40) |i| try log.print(a, "sha:{d}\x1Dtag:{s}\x1Dmessage:\x1E\n", .{ i, if (i == 35) "tag: v2.0, tag: rel/v1.9" else "" });
    var commits: std.json.Array = .init(a);
    try testing.expectEqual(@as(usize, 40), try parseCommits(a, log.items, &commits));
    try testing.expectEqual(@as(usize, 31), commits.items.len);
    try testing.expectEqualStrings("35", commits.items[30].object.get("sha").?.string);
    try testing.expectEqualStrings("v1.9", commits.items[30].object.get("tag").?.string);
}

test "fuzz parseCommits: every listed commit has a tag key and none is invented" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *testing.Smith) !void {
            const alphabet = [_]u8{ 0x1D, 0x1E, '\n', ':', ' ', 't', 'a', 'g', ',', '/', 's' };
            var log: [96]u8 = undefined;
            smith.bytesWithHash(&log, 0);
            for (&log) |*c| c.* = alphabet[c.* % alphabet.len];
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            var commits: std.json.Array = .init(arena.allocator());
            const listed = try parseCommits(arena.allocator(), &log, &commits);
            try testing.expect(listed <= std.mem.countScalar(u8, &log, 0x1E) + 1);
            try testing.expect(commits.items.len <= listed);
            for (commits.items) |commit| try testing.expect(commit.object.contains("tag"));
        }
    }.run, .{});
}

test "cached git versions keep the tag count and full hash separately" {
    try testing.expectEqualStrings("v0.10.1-20", shortGitVersion("v0.10.1-20-g900848584374"));
    try testing.expectEqualStrings("v1.0-0", shortGitVersion("v1.0-0-gabcdef-dirty"));
    try testing.expectEqualStrings("?", shortGitVersion("v1.0-0-g"));
    try testing.expectEqualStrings("?", shortGitVersion("v1.0-0-gxyz"));
    try testing.expectEqualStrings("?", shortGitVersion("?"));
}

test "fuzz cached update status: malformed fields keep their declared types" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            var buf: [64]u8 = undefined;
            smith.bytesWithHash(&buf, 0);
            _ = shortGitVersion(&buf);
            var cache: std.json.ObjectMap = .empty;
            try cache.put(a, "current_version", .{ .string = &buf });
            try cache.put(a, "upstream_version", .{ .integer = 42 });
            try cache.put(a, "head_detached", .{ .string = "wrong" });
            try cache.put(a, "untracked_files", .{ .integer = 1 });
            for ([_]SourceType{ .git_repo, .web, .zip }) |kind| {
                var src = default_sources[1];
                src.type = kind;
                const result = try buildCachedStatus(a, src, .{ .object = cache });
                try testing.expect(result.object.get("version").? == .string);
                try testing.expect(result.object.get("remote_version").? == .string);
                if (kind == .git_repo) try testing.expect(result.object.get("detached").? == .bool);
                _ = try buildCachedStatus(a, src, .null);
            }
        }
    }.run, .{});
}

test "a failed release lookup keeps the other sources and the status payload" {
    var repo = try TestRepo.init();
    defer repo.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(testing.io, "client", .default_dir);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "client/release_info.json", .data = "{\"project_owner\":\"o\",\"project_name\":\"r\",\"version\":\"v1.0\"}" });
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Bound and closed again: connecting to it is refused.
    var closed = try (try std.Io.net.IpAddress.parseIp4("127.0.0.1", 0)).listen(testing.io, .{});
    const port = closed.socket.address.getPort();
    closed.deinit(testing.io);
    var db = try @import("../store/sqlite_store.zig").SqliteStore.open(testing.io, ":memory:");
    defer db.deinit();
    const sources = [_]Source{
        .{ .name = "client", .type = .web, .owner = "o", .repo_name = "r", .repo_path = try tmp.dir.realPathFileAlloc(testing.io, "client", a) },
        .{ .name = "fixture", .type = .git_repo, .repo_path = repo.path, .branch = "main" },
    };
    var ctx: UpdateCtx = .{ .clock_io = testing.io, .gpa = testing.allocator, .sources = &sources, .store = db.dataStore(), .bus = null, .io = testing.io, .github_api_base = try a.print("http://127.0.0.1:{d}", .{port}) };
    defer ctx.deinit();
    storeRateLimit(&ctx, .{ .limit = 60, .remaining = 7 });

    const status = try handleStatus(&ctx, try objParams(a, "{\"refresh\":true}"), a);
    try testing.expect(ctx.last_status_refresh != null);
    // The git source after the failing one was still fetched.
    try testing.expect(gitCheck(testing.io, testing.allocator, repo.path, &.{ "show-ref", "--verify", "refs/remotes/origin/main" }, null));
    const client = status.object.get("version_info").?.object.get("client").?.object;
    try testing.expectEqualStrings("v1.0", client.get("version").?.string);
    try testing.expect(client.get("last_error").?.string.len > 0);
    // No response headers arrived, so the known limits stay.
    try testing.expectEqual(@as(i64, 7), status.object.get("github_requests_remaining").?.integer);

    // A later failure keeps the release the record already describes.
    try saveNetCache(&ctx, a, sources[0], .{ .version = "v2.0", .url = "http://127.0.0.1/client.zip", .size = 42 }, "v1.0");
    _ = try handleRefresh(&ctx, .null, a);
    const stored = try storedNetCache(&ctx, a, "client");
    try testing.expectEqualStrings("v2.0", net_update.cachedRelease(stored).?.version);
    try testing.expect(stored.object.get("last_error").?.string.len > 0);
}

test "fuzz overlayLiveGit: live fields replace cached ones and the rest stay" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            var buf: [64]u8 = undefined;
            smith.bytesWithHash(&buf, 0);
            const detected = smith.valueWithHash(bool, 1);
            var live: std.json.ObjectMap = .empty;
            try live.put(a, "repo_detected", .{ .bool = detected });
            try live.put(a, "version", .{ .string = &buf });
            try live.put(a, "current_hash", .{ .string = &buf });
            try live.put(a, "rollback_version", .{ .string = "live" });
            var status: std.json.ObjectMap = .empty;
            try status.put(a, "current_hash", .{ .string = "cached" });
            try status.put(a, "rollback_version", .{ .string = "cached" });
            try status.put(a, "remote_hash", .{ .string = "cached" });
            try overlayLiveGit(a, &status, live);
            try testing.expectEqual(detected, status.get("repo_detected").?.bool);
            try testing.expectEqualStrings(if (detected) &buf else "cached", status.get("current_hash").?.string);
            try testing.expectEqual(detected, status.contains("version"));
            try testing.expectEqualStrings("cached", status.get("rollback_version").?.string);
            try testing.expectEqualStrings("cached", status.get("remote_hash").?.string);
        }
    }.run, .{});
}

var test_printing_flag: bool = false;
fn testPrintingCheck(_: *anyopaque) bool {
    return test_printing_flag;
}

test "update refused while printing (U1): 503-mapped error, allowed otherwise" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var dummy: u8 = 0;
    var ctx = testCtx();
    defer ctx.deinit();
    var sink: u8 = 0;
    ctx.shell = okShell;
    ctx.shell_ctx = &sink;
    ctx.printing_check = testPrintingCheck;
    ctx.printing_ctx = &dummy;

    // Not printing → updates proceed.
    test_printing_flag = false;
    try testing.expectEqualStrings("ok", (try handleUpdateMoonraker(@ptrCast(&ctx), .null, a)).string);
    try testing.expectEqualStrings("ok", (try handleFull(@ptrCast(&ctx), .null, a)).string);

    // Printing → every mutating op is refused with error.UpdateRefusedPrinting.
    test_printing_flag = true;
    try testing.expectError(error.UpdateRefusedPrinting, handleUpdateMoonraker(@ptrCast(&ctx), .null, a));
    try testing.expectError(error.UpdateRefusedPrinting, handleUpdateKlipper(@ptrCast(&ctx), .null, a));
    try testing.expectError(error.UpdateRefusedPrinting, handleFull(@ptrCast(&ctx), .null, a));
    const recover_params = try std.json.parseFromSlice(std.json.Value, a, "{\"name\":\"klipper\"}", .{});
    try testing.expectError(error.UpdateRefusedPrinting, handleRecover(@ptrCast(&ctx), recover_params.value, a));
    try testing.expectError(error.UpdateRefusedPrinting, handleRollback(@ptrCast(&ctx), recover_params.value, a));
    test_printing_flag = false; // reset for other tests
}

test "isPrinting: false without a wired check" {
    var ctx = testCtx();
    defer ctx.deinit();
    try testing.expect(!ctx.isPrinting());
}

test "fuzz isPrinting: never crashes regardless of flag" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var dummy: u8 = 0;
            var ctx = testCtx();
            defer ctx.deinit();
            const wired = smith.valueWithHash(bool, 0);
            if (wired) {
                ctx.printing_check = testPrintingCheck;
                ctx.printing_ctx = &dummy;
                test_printing_flag = smith.valueWithHash(bool, 1);
            }
            _ = ctx.isPrinting();
            test_printing_flag = false;
        }
    }.run, .{});
}

// ---- buildSourceStatus / version_info shape ----

test "buildGitStatus: full git_repo key set present" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const v = try buildGitStatus(null, a, default_sources[1], null); // moonraker
    const o = v.object;
    for ([_][]const u8{
        "channel",             "debug_enabled",  "channel_invalid",      "is_valid",
        "configured_type",     "info_tags",      "detected_type",        "repo_detected",
        "remote_alias",        "branch",         "owner",                "repo_name",
        "remote_url",          "recovery_url",   "version",              "remote_version",
        "rollback_version",    "current_hash",   "remote_hash",          "is_dirty",
        "detached",            "commits_behind", "commits_behind_count", "git_messages",
        "full_version_string", "pristine",       "corrupt",              "warnings",
        "anomalies",           "name",
    }) |k| {
        try testing.expect(o.get(k) != null);
    }
    try testing.expectEqualStrings("git_repo", o.get("detected_type").?.string);
    try testing.expectEqualStrings("moonraker", o.get("name").?.string);
    try testing.expectEqualStrings("Arksine", o.get("owner").?.string);
    try testing.expectEqual(@as(i64, 0), o.get("commits_behind_count").?.integer);
}

test "buildSystemStatus: package key set" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const v = try buildSystemStatus(a, default_sources[0]);
    const o = v.object;
    try testing.expectEqualStrings("system", o.get("name").?.string);
    try testing.expectEqualStrings("system", o.get("configured_type").?.string);
    try testing.expectEqual(@as(i64, 0), o.get("package_count").?.integer);
    try testing.expect(o.get("package_list").? == .array);
}

test "buildWebStatus: web key set" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const src: Source = .{ .name = "mainsail", .type = .web, .owner = "mainsail-crew", .repo_name = "mainsail" };
    const v = try buildWebStatus(a, src);
    const o = v.object;
    try testing.expectEqualStrings("web", o.get("configured_type").?.string);
    try testing.expectEqualStrings("mainsail", o.get("name").?.string);
    try testing.expect(o.get("last_error") != null);
    try testing.expect(o.get("warnings").? == .array);
}

test "buildWebStatus: a channel web clients do not have falls back to stable" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    for ([_]struct { channel: []const u8, reported: []const u8, invalid: bool }{
        .{ .channel = "", .reported = "stable", .invalid = false },
        .{ .channel = "stable", .reported = "stable", .invalid = false },
        .{ .channel = "beta", .reported = "beta", .invalid = false },
        .{ .channel = "dev", .reported = "stable", .invalid = true },
    }) |case| {
        const status = (try buildWebStatus(arena.allocator(), .{ .name = "ui", .type = .web, .channel = case.channel })).object;
        try testing.expectEqualStrings(case.reported, status.get("channel").?.string);
        try testing.expectEqual(case.invalid, status.get("channel_invalid").?.bool);
    }
}

test "status answers from the last payload while an update holds the command lock" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var ctx = testCtx();
    defer ctx.deinit();
    const first = try handleStatus(&ctx, .null, arena.allocator());
    try testing.expect(!first.object.get("busy").?.bool);
    {
        try ctx.beginMutation();
        defer ctx.endMutation();
        try testing.expect(ctx.commands.tryLock());
        defer ctx.commands.unlock(testing.io);
        const during = try handleStatus(&ctx, .null, arena.allocator());
        try testing.expect(during.object.get("busy").?.bool);
        try testing.expectEqual(first.object.get("version_info").?.object.count(), during.object.get("version_info").?.object.count());
    }
    try testing.expectEqual(null, try ctx.keptStatus(arena.allocator()));
}

test "fuzz the kept status returns the payload it was given with the current busy flag" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *testing.Smith) !void {
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            var ctx = testCtx();
            defer ctx.deinit();
            var bytes: [9]u8 = undefined;
            smith.bytesWithHash(&bytes, 0);
            const name = try arena.allocator().print("{x}", .{bytes[1..]});
            ctx.keepStatus(try testing.allocator.print("{{\"version_info\":{{\"{s}\":{{}}}},\"busy\":false}}", .{name}));
            ctx.busy.store(bytes[0] & 1 != 0, .release);
            const kept = (try ctx.keptStatus(arena.allocator())).?;
            try testing.expectEqual(bytes[0] & 1 != 0, kept.object.get("busy").?.bool);
            try testing.expect(kept.object.get("version_info").?.object.contains(name));
        }
    }.run, .{});
}

test "startWorkers puts back a web client whose update was interrupted" {
    var temp = testing.tmpDir(.{});
    defer temp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const root = try temp.dir.realPathFileAlloc(testing.io, ".", arena.allocator());
    try temp.dir.createDirPath(testing.io, ".ui.phobos-rollback");
    try temp.dir.writeFile(testing.io, .{ .sub_path = ".ui.phobos-rollback/index.html", .data = "ui" });
    const path = try std.Io.Dir.path.join(arena.allocator(), &.{ root, "ui" });
    var ctx: UpdateCtx = .{ .clock_io = testing.io, .gpa = testing.allocator, .io = testing.io, .bus = null, .sources = &.{
        .{ .name = "absent", .type = .web, .repo_path = try std.Io.Dir.path.join(arena.allocator(), &.{ root, "absent" }) },
        .{ .name = "ui", .type = .web, .repo_path = path },
        .{ .name = "system", .type = .system },
    } };
    defer ctx.deinit();
    try ctx.startWorkers();
    try temp.dir.access(testing.io, "ui/index.html", .{});
    try testing.expectEqual(null, ctx.refresh_thread);
}

test "fuzz startWorkers repairs only web and zip installs" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *testing.Smith) !void {
            var temp = testing.tmpDir(.{});
            defer temp.cleanup();
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            const root = try temp.dir.realPathFileAlloc(testing.io, ".", arena.allocator());
            try temp.dir.createDirPath(testing.io, ".ui.phobos-rollback");
            var bytes: [1]u8 = undefined;
            smith.bytesWithHash(&bytes, 0);
            const types = std.enums.values(SourceType);
            const kind = types[bytes[0] % types.len];
            var ctx: UpdateCtx = .{ .clock_io = testing.io, .gpa = testing.allocator, .io = testing.io, .bus = null, .sources = &.{
                .{ .name = "ui", .type = kind, .repo_path = try std.Io.Dir.path.join(arena.allocator(), &.{ root, "ui" }) },
            } };
            defer ctx.deinit();
            try ctx.startWorkers();
            const restored = if (temp.dir.access(testing.io, "ui", .{})) |_| true else |_| false;
            try testing.expectEqual(kind == .web or kind == .zip, restored);
        }
    }.run, .{});
}

test "buildStatusPayload: stored rate-limit values surface as integers" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var ctx = testCtx();
    defer ctx.deinit();
    ctx.github_rate_limit = 60;
    ctx.github_requests_remaining = 42;
    ctx.github_limit_reset_time = 1893456000;
    const v = try buildStatusPayload(&ctx, a);
    const o = v.object;
    try testing.expectEqual(@as(i64, 60), o.get("github_rate_limit").?.integer);
    try testing.expectEqual(@as(i64, 42), o.get("github_requests_remaining").?.integer);
    try testing.expectEqual(@as(i64, 1893456000), o.get("github_limit_reset_time").?.integer);
}

test "buildStatusPayload: version_info has all sources + rate-limit keys" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var ctx = testCtx();
    defer ctx.deinit();
    const v = try buildStatusPayload(&ctx, a);
    const o = v.object;
    try testing.expect(o.get("github_rate_limit").? == .null);
    try testing.expect(o.get("github_requests_remaining").? == .null);
    try testing.expect(o.get("github_limit_reset_time").? == .null);
    try testing.expectEqual(false, o.get("busy").?.bool);
    const vi = o.get("version_info").?.object;
    try testing.expect(vi.get("moonraker") != null);
    try testing.expect(vi.get("klipper") != null);
    try testing.expect(vi.get("system") != null);
    try testing.expectEqualStrings("git_repo", vi.get("klipper").?.object.get("detected_type").?.string);
    try testing.expectEqualStrings("system", vi.get("system").?.object.get("configured_type").?.string);
}

// ---- handleStatus ----

test "storeRateLimit/loadRateLimit: concurrent stores never tear the triple" {
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var ctx = testCtx();
    ctx.clock_io = io;
    defer ctx.deinit();
    const Worker = struct {
        ctx: *UpdateCtx,
        base: i64,
        count: usize,
        torn: *std.atomic.Value(bool),
        fn run(self: *@This()) void {
            var i: usize = 0;
            while (i < self.count) : (i += 1) {
                const limit = self.base + @as(i64, @intCast(i));
                storeRateLimit(self.ctx, .{ .limit = limit, .remaining = limit - 18, .reset = limit + 1000 });
                const loaded = loadRateLimit(self.ctx);
                if (loaded.limit) |l| {
                    if (loaded.remaining != l - 18 or loaded.reset != l + 1000) self.torn.store(true, .release);
                }
            }
        }
    };
    defer ctx.deinit();
    var torn = std.atomic.Value(bool).init(false);
    const workers = 4;
    const per_worker = 250;
    var ws: [workers]Worker = undefined;
    for (&ws, 0..) |*w, idx| w.* = .{ .ctx = &ctx, .base = @as(i64, @intCast(idx * per_worker)), .count = per_worker, .torn = &torn };
    var futs: [workers]@TypeOf(io.async(Worker.run, .{&ws[0]})) = undefined;
    for (&futs, 0..) |*f, idx| f.* = try io.concurrent(Worker.run, .{&ws[idx]});
    for (&futs) |*f| f.await(io);
    try testing.expect(!torn.load(.acquire));
}

test "handleStatus: returns payload, refresh=false no error" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var ctx = testCtx();
    defer ctx.deinit();
    const v = try handleStatus(@ptrCast(&ctx), .null, a);
    try testing.expectEqualStrings("git_repo", v.object.get("version_info").?.object.get("klipper").?.object.get("detected_type").?.string);
    try testing.expectEqual(false, v.object.get("busy").?.bool);
    const v2 = try handleStatus(@ptrCast(&ctx), try objParams(a, "{\"refresh\":true}"), a);
    try testing.expectEqualStrings("git_repo", v2.object.get("version_info").?.object.get("klipper").?.object.get("detected_type").?.string);
}

// ---- handleRefresh ----

test "handleRefresh: all sources returns payload" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var ctx = testCtx();
    defer ctx.deinit();
    const v = try handleRefresh(@ptrCast(&ctx), .null, a);
    try testing.expect(v.object.get("version_info").?.object.get("moonraker") != null);
}

test "handleRefresh: named source ok; unknown source InvalidParams" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var ctx = testCtx();
    defer ctx.deinit();
    const v = try handleRefresh(@ptrCast(&ctx), try objParams(a, "{\"name\":\"klipper\"}"), a);
    try testing.expect(v.object.get("version_info") != null);
    try testing.expectError(error.InvalidParams, handleRefresh(@ptrCast(&ctx), try objParams(a, "{\"name\":\"nope\"}"), a));
}

// ---- update handlers ----

fn okShell(_: *anyopaque, _: std.mem.Allocator, _: []const u8) anyerror!void {}

const CmdLog = struct {
    cmds: [4][]const u8 = .{ "", "", "", "" },
    n: usize = 0,
    fn run(ctx: *anyopaque, alloc: std.mem.Allocator, cmd: []const u8) anyerror!void {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        if (self.n >= self.cmds.len) return error.TooManyCommands;
        self.cmds[self.n] = try alloc.dupe(u8, cmd);
        self.n += 1;
    }
};

test "handleUpdateMoonraker/Klipper: return ok ack; system needs a package provider" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var ctx = testCtx();
    defer ctx.deinit();
    try testing.expectEqualStrings("ok", (try handleUpdateMoonraker(@ptrCast(&ctx), .null, a)).string);
    try testing.expectEqualStrings("ok", (try handleUpdateKlipper(@ptrCast(&ctx), .null, a)).string);
    try testing.expectError(error.NoPackageProvider, handleUpdateSystem(@ptrCast(&ctx), .null, a));
}

test "handleUpdateSystem: runs apt-get update then apt-get upgrade" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var log = CmdLog{};
    var ctx = testCtx();
    defer ctx.deinit();
    ctx.shell = CmdLog.run;
    ctx.shell_ctx = &log;
    try testing.expectEqualStrings("ok", (try handleUpdateSystem(@ptrCast(&ctx), .null, a)).string);
    try testing.expectEqual(@as(usize, 2), log.n);
    try testing.expectEqualStrings("sudo DEBIAN_FRONTEND=noninteractive apt-get update", log.cmds[0]);
    try testing.expectEqualStrings("sudo DEBIAN_FRONTEND=noninteractive apt-get upgrade --yes", log.cmds[1]);
}

test "git update with requirements runs pip install -r" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const sources = [_]Source{.{
        .name = "moonraker",
        .type = .git_repo,
        .owner = "Arksine",
        .repo_name = "moonraker",
        .repo_path = "/no/such/repo",
        .requirements = "scripts/moonraker-requirements.txt",
    }};
    var log = CmdLog{};
    var ctx = testCtx();
    defer ctx.deinit();
    ctx.sources = &sources;
    ctx.shell = CmdLog.run;
    ctx.shell_ctx = &log;
    try testing.expectEqualStrings("ok", (try handleUpdateMoonraker(@ptrCast(&ctx), .null, a)).string);
    try testing.expectEqual(@as(usize, 1), log.n);
    try testing.expectEqualStrings("'pip' 'install' '-r' 'scripts/moonraker-requirements.txt'", log.cmds[0]);
}

test "shellQuote/shellJoin neutralize shell metacharacters" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings("'plain'", try shellQuote(a, "plain"));
    try testing.expectEqualStrings("''", try shellQuote(a, ""));
    try testing.expectEqualStrings("'a'\\''b'", try shellQuote(a, "a'b"));
    try testing.expectEqualStrings("'a;rm -rf /'", try shellQuote(a, "a;rm -rf /"));
    try testing.expectEqualStrings("'$(id)'", try shellQuote(a, "$(id)"));
    try testing.expectEqualStrings("'pip' 'install' '-r' 'x;id>f'", try shellJoin(a, &.{ "pip", "install", "-r", "x;id>f" }));
}

test "handleUpdateClient: name=source ok; no name → full update ok" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var ctx = testCtx();
    defer ctx.deinit();
    var sink: u8 = 0;
    ctx.shell = okShell;
    ctx.shell_ctx = &sink;
    try testing.expectEqualStrings("ok", (try handleUpdateClient(@ptrCast(&ctx), try objParams(a, "{\"name\":\"moonraker\"}"), a)).string);
    try testing.expectEqualStrings("ok", (try handleUpdateClient(@ptrCast(&ctx), .null, a)).string);
    try testing.expectError(error.NotFound, handleUpdateClient(@ptrCast(&ctx), try objParams(a, "{\"name\":\"ghost\"}"), a));
}

test "a klipper or moonraker without a path has no status and no actions" {
    var db = try @import("../store/sqlite_store.zig").SqliteStore.open(testing.io, ":memory:");
    defer db.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // A record from the time a path was known must not offer an update.
    try db.dataStore().insertItem(a, "update_manager", "klipper", try objParams(a,
        \\{"is_valid":true,"current_commit":"1","upstream_commit":"2","cbh_count":1,"commits_behind":[{"sha":"2"}]}
    ));
    const Lines = struct {
        text: std.ArrayList(u8) = .empty,
        fn add(raw: *anyopaque, _: std.mem.Allocator, line: std.json.Value) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            try self.text.print(testing.allocator, "{s}\n", .{line.object.get("message").?.string});
        }
    };
    var lines: Lines = .{};
    defer lines.text.deinit(testing.allocator);
    var log: CmdLog = .{};
    // Undetected sources stand before one that can be updated.
    const sources = [_]Source{ default_sources[1], default_sources[2], default_sources[0] };
    var ctx = testCtx();
    defer ctx.deinit();
    ctx.sources = &sources;
    ctx.store = db.dataStore();
    ctx.shell = CmdLog.run;
    ctx.shell_ctx = &log;
    ctx.response_handler = Lines.add;
    ctx.response_ctx = &lines;

    const info = (try handleStatus(&ctx, .null, a)).object.get("version_info").?.object;
    for ([_][]const u8{ "moonraker", "klipper" }) |name| {
        const params = try objParams(a, try a.print("{{\"name\":\"{s}\"}}", .{name}));
        try testing.expectEqual(@as(usize, 0), info.get(name).?.object.count());
        try testing.expectEqualStrings("ok", (try handleUpdateClient(&ctx, params, a)).string);
        try testing.expectError(error.InvalidParams, handleRecover(&ctx, params, a));
        try testing.expectError(error.InvalidParams, handleRollback(&ctx, params, a));
    }
    try testing.expectEqualStrings("", lines.text.items);

    try testing.expectEqualStrings("ok", (try handleFull(&ctx, .null, a)).string);
    try testing.expectEqual(@as(usize, 2), log.n);
    try testing.expectEqualStrings("Preparing full software update...\nUpdating system...\nFull Update Complete\n", lines.text.items);
}

test "handleFull: returns ok ack" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var ctx = testCtx();
    defer ctx.deinit();
    var sink: u8 = 0;
    ctx.shell = okShell;
    ctx.shell_ctx = &sink;
    try testing.expectEqualStrings("ok", (try handleFull(@ptrCast(&ctx), .null, a)).string);
}

// ---- recover / rollback ----

test "handleRecover: git source ok; system source InvalidParams; missing name" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var ctx = testCtx();
    defer ctx.deinit();
    try testing.expectEqualStrings("ok", (try handleRecover(@ptrCast(&ctx), try objParams(a, "{\"name\":\"klipper\"}"), a)).string);
    // system is not a git repo
    try testing.expectError(error.InvalidParams, handleRecover(@ptrCast(&ctx), try objParams(a, "{\"name\":\"system\"}"), a));
    // unknown source
    try testing.expectError(error.NotFound, handleRecover(@ptrCast(&ctx), try objParams(a, "{\"name\":\"ghost\"}"), a));
    // missing name param
    try testing.expectError(error.InvalidParams, handleRecover(@ptrCast(&ctx), .null, a));
}

test "handleRecover: zip sources recover only under Forge-X, from the release API" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const sources = [_]Source{.{ .name = "guppyscreen", .type = .zip, .owner = "owner", .repo_name = "project", .repo_path = "/no/such/guppy" }};
    // Nothing listens on port 1, so the release lookup fails before touching the path.
    var ctx: UpdateCtx = .{ .clock_io = testing.io, .gpa = testing.allocator, .sources = &sources, .bus = null, .io = testing.io, .github_api_base = "http://127.0.0.1:1" };
    defer ctx.deinit();
    const params = try objParams(a, "{\"name\":\"guppyscreen\"}");
    try testing.expectError(error.InvalidParams, handleRecover(@ptrCast(&ctx), params, a));
    ctx.compatibility = .forge_x;
    try testing.expectError(error.ConnectionRefused, handleRecover(@ptrCast(&ctx), params, a));
}

test "handleRollback: known source ok; unknown NotFound; non-git InvalidParams" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var ctx = testCtx();
    defer ctx.deinit();
    try testing.expectEqualStrings("ok", (try handleRollback(@ptrCast(&ctx), try objParams(a, "{\"name\":\"moonraker\"}"), a)).string);
    try testing.expectError(error.NotFound, handleRollback(@ptrCast(&ctx), try objParams(a, "{\"name\":\"ghost\"}"), a));
    try testing.expectError(error.InvalidParams, handleRollback(@ptrCast(&ctx), .null, a));
    // system is not a git repo; rollback must reject.
    try testing.expectError(error.InvalidParams, handleRollback(@ptrCast(&ctx), try objParams(a, "{\"name\":\"system\"}"), a));
}

// ---- buildResponseNotification ----

test "buildResponseNotification: exact CommandHelper shape" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const v = try buildResponseNotification(a, "klipper", 7, "Updating klipper...", false);
    const o = v.object;
    try testing.expectEqualStrings("klipper", o.get("application").?.string);
    try testing.expectEqual(@as(i64, 7), o.get("proc_id").?.integer);
    try testing.expectEqualStrings("Updating klipper...", o.get("message").?.string);
    try testing.expectEqual(false, o.get("complete").?.bool);
}

// ---- param helpers ----

test "request booleans accept bools and strings and reject integers" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var ctx = testCtx();
    defer ctx.deinit();
    try testing.expect(((try webreq.optional(bool, try objParams(a, "{\"x\":true}"), "x")) orelse false));
    try testing.expect(((try webreq.optional(bool, try objParams(a, "{\"x\":\"true\"}"), "x")) orelse false));
    try testing.expectError(error.InvalidParams, handleStatus(&ctx, try objParams(a, "{\"refresh\":1}"), a));
    try testing.expect(!((try webreq.optional(bool, try objParams(a, "{\"x\":false}"), "x")) orelse true));
    try testing.expect(((try webreq.optional(bool, .null, "x")) orelse true));
}

test "registerUpdateManager: wires expected routes and JSON-RPC methods" {
    const jsonrpc = @import("../jsonrpc.zig");
    var d = jsonrpc.Dispatcher.init(testing.allocator);
    defer d.deinit();
    var reg = Registry.init(testing.allocator, &d);
    defer reg.deinit();

    var ctx = testCtx();
    defer ctx.deinit();
    try registerUpdateManager(&reg, &ctx);

    try testing.expect(reg.lookup(.GET, "/machine/update/status") != null);
    try testing.expect(reg.lookup(.POST, "/machine/update/refresh") != null);
    try testing.expect(reg.lookup(.POST, "/machine/update/upgrade") != null);
    try testing.expect(reg.lookup(.POST, "/machine/update/full") != null);
    try testing.expect(reg.lookup(.POST, "/machine/update/moonraker") != null);
    try testing.expect(reg.lookup(.POST, "/machine/update/klipper") != null);
    try testing.expect(reg.lookup(.POST, "/machine/update/system") != null);
    try testing.expect(reg.lookup(.POST, "/machine/update/client") != null);
    try testing.expect(reg.lookup(.POST, "/machine/update/recover") != null);
    try testing.expect(reg.lookup(.POST, "/machine/update/rollback") != null);
    // git status and fetch must not hold Core.
    try testing.expect(d.methods.get("machine.update.status").?.off_core);
    try testing.expect(d.methods.get("machine.update.refresh").?.off_core);
    try testing.expect(d.methods.get("machine.update.client").?.off_core);
}

// ---- git status with real io ----

test "buildGitStatus: empty repo_path with null io returns defaults" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const v = try buildGitStatus(null, a, default_sources[1], null); // moonraker, no repo_path
    const o = v.object;
    try testing.expectEqualStrings("?", o.get("version").?.string);
    try testing.expectEqualStrings("?", o.get("current_hash").?.string);
    try testing.expectEqual(false, o.get("is_dirty").?.bool);
    try testing.expectEqual(false, o.get("detached").?.bool);
    try testing.expectEqual(false, o.get("repo_detected").?.bool);
    try testing.expectEqual(false, o.get("is_valid").?.bool);
}

test "buildGitStatus: empty repo_path with non-null io still returns defaults" {
    // No real StdIo needed; we test with our own project path that has no
    // repo_path set, so gitOutput/gitCheck are never called.
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const src_no_path: Source = .{
        .name = "test_git",
        .type = .git_repo,
        .owner = "test",
        .repo_name = "test",
        .branch = "main",
        .repo_path = "",
    };
    const v = try buildGitStatus(null, a, src_no_path, null);
    const o = v.object;
    try testing.expectEqualStrings("?", o.get("version").?.string);
    try testing.expectEqualStrings("?", o.get("current_hash").?.string);
    try testing.expectEqual(false, o.get("is_dirty").?.bool);
    try testing.expectEqual(false, o.get("repo_detected").?.bool);
    try testing.expectEqual(false, o.get("is_valid").?.bool);
}

test "buildGitStatus: with repo_path set honors defaults when io is null" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const src_with_path: Source = .{
        .name = "test_git",
        .type = .git_repo,
        .owner = "test",
        .repo_name = "test",
        .branch = "main",
        .repo_path = "/nonexistent",
    };
    // io is null, so git commands are never run; "?" defaults are used.
    const v = try buildGitStatus(null, a, src_with_path, null);
    const o = v.object;
    try testing.expectEqualStrings("?", o.get("version").?.string);
    try testing.expectEqualStrings("?", o.get("current_hash").?.string);
    try testing.expectEqual(false, o.get("is_dirty").?.bool);
    try testing.expectEqual(false, o.get("repo_detected").?.bool);
    try testing.expectEqual(false, o.get("is_valid").?.bool);
}

// ---- gitFetch ----

test "gitFetch: returns false with empty repo_path" {
    try testing.expect(!gitFetch(null, testing.allocator, "", null));
    try testing.expect(!gitFetch(@as(?std.Io, undefined), testing.allocator, "", null));
}

test "gitFetch: returns false when io is null" {
    try testing.expect(!gitFetch(null, testing.allocator, "/some/repo", null));
}

test "gitFetch: returns false for nonexistent repo" {
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    try testing.expect(!gitFetch(threaded.io(), std.heap.smp_allocator, "/nonexistent/path", null));
}

const TestRepo = struct {
    tmp: testing.TmpDir,
    path: [:0]u8,

    fn init() !TestRepo {
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        const path = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
        errdefer testing.allocator.free(path);
        try testing.expect(gitCheck(testing.io, testing.allocator, path, &.{ "init", "--initial-branch=main" }, null));
        try testing.expect(gitCheck(testing.io, testing.allocator, path, &.{ "-c", "user.name=fixture", "-c", "user.email=fixture@example.invalid", "-c", "commit.gpgsign=false", "commit", "--allow-empty", "-m", "initial" }, null));
        try testing.expect(gitCheck(testing.io, testing.allocator, path, &.{ "remote", "add", "origin", path }, null));
        return .{ .tmp = tmp, .path = path };
    }

    /// A clone of `upstream` whose `main` is reset to `commit`.
    fn cloneAt(upstream: *const TestRepo, commit: []const u8) !TestRepo {
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        const path = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
        errdefer testing.allocator.free(path);
        try testing.expect(gitCheck(testing.io, testing.allocator, path, &.{ "clone", "-q", upstream.path, "." }, null));
        try testing.expect(gitCheck(testing.io, testing.allocator, path, &.{ "reset", "-q", "--hard", commit }, null));
        return .{ .tmp = tmp, .path = path };
    }

    fn deinit(self: *TestRepo) void {
        self.tmp.cleanup();
        testing.allocator.free(self.path);
    }
};

fn testCommit(path: []const u8, message: []const u8) !void {
    try testing.expect(gitCheck(testing.io, testing.allocator, path, &.{ "-c", "user.name=fixture", "-c", "user.email=fixture@example.invalid", "-c", "commit.gpgsign=false", "commit", "-q", "--allow-empty", "-m", message }, null));
}

fn expectOnlyString(arr: std.json.Value, expected: []const u8) !void {
    try testing.expectEqual(@as(usize, 1), arr.array.items.len);
    try testing.expectEqualStrings(expected, arr.array.items[0].string);
}

test "a git command that is canceled or times out leaves no index.lock" {
    for ([_]bool{ true, false }) |cancel| {
        var repo = try TestRepo.init();
        defer repo.deinit();
        try repo.tmp.dir.writeFile(testing.io, .{ .sub_path = ".gitattributes", .data = "*.txt filter=slow\n" });
        try repo.tmp.dir.writeFile(testing.io, .{ .sub_path = "a.txt", .data = "a\n" });
        try testing.expect(gitCheck(testing.io, testing.allocator, repo.path, &.{ "add", "." }, null));
        try testCommit(repo.path, "filtered");
        // Git holds the lock while the filter writes the file.
        try testing.expect(gitCheck(testing.io, testing.allocator, repo.path, &.{ "config", "filter.slow.smudge", "sleep 30" }, null));
        try repo.tmp.dir.deleteFile(testing.io, "a.txt");

        var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
        defer threaded.deinit();
        const io = threaded.io();
        var reset = try io.concurrent(gitRun, .{ io, std.heap.smp_allocator, repo.path, &.{ "reset", "--hard" }, @as(i64, if (cancel) 60 else 3), null });
        var tries: usize = 0;
        const locked = while (tries < 1000) : (tries += 1) {
            if (repo.tmp.dir.access(testing.io, ".git/index.lock", .{})) |_| break true else |_| {}
            try testing.io.sleep(.fromMilliseconds(2), .awake);
        } else false;
        try testing.expectError(if (cancel) error.Canceled else error.Timeout, if (cancel) reset.cancel(io) else reset.await(io));
        try testing.expect(locked);
        try testing.expectError(error.FileNotFound, repo.tmp.dir.access(testing.io, ".git/index.lock", .{}));
    }
}

test "appendPyListItem matches Python repr for quoted and control names" {
    const cases = [_]struct { name: []const u8, want: []const u8 }{
        .{ .name = "simple.py", .want = "'simple.py'" },
        .{ .name = "it's.py", .want = "\"it's.py\"" },
        .{ .name = "say \"hi\".py", .want = "'say \"hi\".py'" },
        .{ .name = "both'and\".py", .want = "'both\\'and\".py'" },
        .{ .name = "back\\slash.py", .want = "'back\\\\slash.py'" },
        .{ .name = "tab\there.py", .want = "'tab\\there.py'" },
        .{ .name = "bad\x01x.py", .want = "'bad\\x01x.py'" },
        .{ .name = "del\x7fx.py", .want = "'del\\x7fx.py'" },
        .{ .name = "caf\xc3\xa9.py", .want = "'caf\xc3\xa9.py'" },
        .{ .name = "bad\xff.py", .want = "'bad\\xff.py'" },
    };
    for (cases) |c| {
        var list: std.ArrayList(u8) = .empty;
        defer list.deinit(testing.allocator);
        try appendPyListItem(testing.allocator, &list, c.name);
        try testing.expectEqualStrings(c.want, list.items);
    }
    var list: std.ArrayList(u8) = .empty;
    defer list.deinit(testing.allocator);
    try appendPyListItem(testing.allocator, &list, "a.py");
    try appendPyListItem(testing.allocator, &list, "it's.py");
    try testing.expectEqualStrings("'a.py', \"it's.py\"", list.items);
}

test "fuzz appendPyListItem never crashes on arbitrary bytes" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *testing.Smith) !void {
            var buf: [64]u8 = undefined;
            smith.bytesWithHash(&buf, 0);
            var list: std.ArrayList(u8) = .empty;
            defer list.deinit(std.testing.allocator);
            try appendPyListItem(std.testing.allocator, &list, &buf);
            try testing.expect(list.items.len >= 2);
        }
    }.run, .{});
}

test "buildGitStatus marks dirty, detached and diverged repos invalid as Moonraker does" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var repo = try TestRepo.init();
    defer repo.deinit();
    const src: Source = .{ .name = "fixture", .type = .git_repo, .owner = "o", .repo_name = "r", .branch = "main", .repo_path = repo.path };
    try repo.tmp.dir.writeFile(testing.io, .{ .sub_path = "tracked.py", .data = "a\n" });
    try testing.expect(gitCheck(testing.io, testing.allocator, repo.path, &.{ "add", "tracked.py" }, null));
    try testCommit(repo.path, "add tracked");
    try testing.expect(gitFetch(testing.io, testing.allocator, repo.path, null));

    // An untracked source file is an anomaly only: still valid and not dirty.
    try repo.tmp.dir.writeFile(testing.io, .{ .sub_path = "new.py", .data = "" });
    const untracked = (try buildGitStatus(testing.io, a, src, null)).object;
    try testing.expectEqual(true, untracked.get("is_valid").?.bool);
    try testing.expectEqual(false, untracked.get("is_dirty").?.bool);
    try testing.expectEqual(false, untracked.get("pristine").?.bool);
    try expectOnlyString(untracked.get("anomalies").?, "Repo has untracked source files: ['new.py']");
    try repo.tmp.dir.deleteFile(testing.io, "new.py");

    // Non-ASCII names arrive raw under -z, not C-quoted
    // ("caf\303\251.py"): the untracked-source check must still see the
    // .py extension, and the reported name must be the real one.
    try repo.tmp.dir.writeFile(testing.io, .{ .sub_path = "caf\u{e9}.py", .data = "" });
    const untracked_utf8 = (try buildGitStatus(testing.io, a, src, null)).object;
    try testing.expectEqual(false, untracked_utf8.get("pristine").?.bool);
    try expectOnlyString(untracked_utf8.get("anomalies").?, "Repo has untracked source files: ['caf\u{e9}.py']");
    try repo.tmp.dir.deleteFile(testing.io, "caf\u{e9}.py");

    // A modified tracked file makes the repo dirty and invalid.
    try repo.tmp.dir.writeFile(testing.io, .{ .sub_path = "tracked.py", .data = "b\n" });
    const dirty = (try buildGitStatus(testing.io, a, src, null)).object;
    try testing.expectEqual(true, dirty.get("is_dirty").?.bool);
    try testing.expectEqual(false, dirty.get("is_valid").?.bool);
    try expectOnlyString(dirty.get("warnings").?, "Repo is dirty.  Detected the following modified files: ['tracked.py']");
    try testing.expect(gitCheck(testing.io, testing.allocator, repo.path, &.{ "checkout", "-q", "--", "tracked.py" }, null));

    // A local commit the remote branch lacks: diverged, so invalid.
    try testCommit(repo.path, "local only");
    const diverged = (try buildGitStatus(testing.io, a, src, null)).object;
    try testing.expectEqual(false, diverged.get("is_valid").?.bool);
    try expectOnlyString(diverged.get("anomalies").?, "Repo has diverged from remote");
    try testing.expectEqual(@as(usize, 0), diverged.get("warnings").?.array.items.len);

    // Detached HEAD: a warning and invalid; divergence is not checked.
    try testing.expect(gitCheck(testing.io, testing.allocator, repo.path, &.{ "checkout", "-q", "--detach" }, null));
    const detached = (try buildGitStatus(testing.io, a, src, null)).object;
    try testing.expectEqual(true, detached.get("detached").?.bool);
    try testing.expectEqual(false, detached.get("is_valid").?.bool);
    try expectOnlyString(detached.get("warnings").?, "Detached HEAD detected");
    try testing.expectEqual(@as(usize, 0), detached.get("anomalies").?.array.items.len);
}

test "a repository moved to another remote or branch is reported as Moonraker does" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var repo = try TestRepo.init();
    defer repo.deinit();
    var src: Source = .{ .name = "fixture", .type = .git_repo, .owner = "o", .repo_name = "r", .branch = "release", .repo_path = repo.path, .origin = "https://github.com/o/r.git" };
    try testing.expect(gitCheck(testing.io, testing.allocator, repo.path, &.{ "remote", "set-url", "origin", "https://token@github.com/fork/r2.git" }, null));
    const status = (try buildGitStatus(testing.io, a, src, null)).object;
    for ([_][]const u8{ "remote_url", "recovery_url" }) |key| try testing.expectEqualStrings("https://github.com/fork/r2.git", status.get(key).?.string);
    try testing.expectEqualStrings("fork", status.get("owner").?.string);
    try testing.expectEqualStrings("r2", status.get("repo_name").?.string);
    for ([_][3][]const u8{
        .{ "https://git.example/mirror/r3.git", "mirror", "r3" },
        .{ "git@github.com:fork/r2.git", "?", "r2" },
    }) |case| {
        try testing.expect(gitCheck(testing.io, testing.allocator, repo.path, &.{ "remote", "set-url", "origin", case[0] }, null));
        const moved = (try buildGitStatus(testing.io, a, src, null)).object;
        try testing.expectEqualStrings(case[1], moved.get("owner").?.string);
        try testing.expectEqualStrings(case[2], moved.get("repo_name").?.string);
    }
    const anomalies = status.get("anomalies").?.array.items;
    try testing.expectEqual(2, anomalies.len);
    try testing.expectEqualStrings("Repo not on official remote/branch, expected: origin/release, detected: origin/main", anomalies[0].string);
    try testing.expectEqualStrings("Unofficial remote url: https://github.com/fork/r2.git", anomalies[1].string);

    src.report_anomalies = false;
    const quiet = (try buildGitStatus(testing.io, a, src, null)).object;
    try testing.expectEqual(0, quiet.get("anomalies").?.array.items.len);
}

test "buildGitStatus reports repo detection, validity and the missing-repo warning" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var repo = try TestRepo.init();
    defer repo.deinit();
    const src: Source = .{ .name = "fixture", .type = .git_repo, .owner = "o", .repo_name = "r", .branch = "main", .repo_path = repo.path };

    // Detected, but origin/main is unknown before the first fetch.
    const unfetched = (try buildGitStatus(testing.io, a, src, null)).object;
    try testing.expectEqual(true, unfetched.get("repo_detected").?.bool);
    try testing.expectEqual(false, unfetched.get("is_valid").?.bool);
    try testing.expectEqual(@as(usize, 0), unfetched.get("warnings").?.array.items.len);

    try testing.expect(gitFetch(testing.io, testing.allocator, repo.path, null));
    const fetched = (try buildGitStatus(testing.io, a, src, null)).object;
    try testing.expectEqual(true, fetched.get("repo_detected").?.bool);
    try testing.expectEqual(true, fetched.get("is_valid").?.bool);
    // Moonraker's get_repo_status order: detected_type, repo_detected, remote_alias.
    const keys = fetched.keys();
    const at = for (keys, 0..) |key, i| {
        if (std.mem.eql(u8, key, "repo_detected")) break i;
    } else return error.TestUnexpectedResult;
    try testing.expectEqualStrings("detected_type", keys[at - 1]);
    try testing.expectEqualStrings("remote_alias", keys[at + 1]);

    var plain = testing.tmpDir(.{});
    defer plain.cleanup();
    const plain_path = try plain.dir.realPathFileAlloc(testing.io, ".", a);
    var missing = src;
    missing.repo_path = plain_path;
    const absent = (try buildGitStatus(testing.io, a, missing, null)).object;
    try testing.expectEqual(false, absent.get("repo_detected").?.bool);
    try testing.expectEqual(false, absent.get("is_valid").?.bool);
    try testing.expectEqualStrings("No git repo detected at configured path", absent.get("warnings").?.array.items[0].string);
}

test "gitFetch: fetches only the local fixture origin" {
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var repo = try TestRepo.init();
    defer repo.deinit();
    try testing.expect(gitFetch(io, testing.allocator, repo.path, null));
    const head = gitOutput(io, testing.allocator, repo.path, &.{ "rev-parse", "HEAD" }, null).?;
    defer testing.allocator.free(head);
    const remote = gitOutput(io, testing.allocator, repo.path, &.{ "rev-parse", "origin/main" }, null).?;
    defer testing.allocator.free(remote);
    try testing.expectEqualStrings(head, remote);
}

test "gitOutput rejects invalid UTF8 version names before JSON serialization" {
    var repo = try TestRepo.init();
    defer repo.deinit();
    try testing.expect(gitCheck(testing.io, testing.allocator, repo.path, &.{ "tag", "release-\xff" }, null));
    const output = gitOutput(testing.io, testing.allocator, repo.path, &.{ "describe", "--tags", "--always" }, null);
    defer if (output) |bytes| testing.allocator.free(bytes);
    try testing.expectEqual(null, output);
}

test "updateGit stores failure detail cut on a UTF-8 boundary" {
    // A repo whose identity is unset makes `git commit` fail; the failure
    // detail is stored (32768-byte cap) and later JSON-encoded, so the cut
    // must not split a multi-byte sequence.
    var repo = try TestRepo.init();
    defer repo.deinit();
    var ctx: UpdateCtx = .{ .clock_io = testing.io, .gpa = testing.allocator, .sources = &.{}, .bus = null, .io = testing.io };
    // Pin empty git identity so `commit` fails deterministically (host global
    // config could otherwise satisfy it, and `--unset` exits 5 when absent).
    _ = gitCheck(testing.io, testing.allocator, repo.path, &.{ "config", "--unset", "user.name" }, null);
    _ = gitCheck(testing.io, testing.allocator, repo.path, &.{ "config", "--unset", "user.email" }, null);
    try testing.expectError(error.GitFailed, updateGit(&ctx, testing.allocator, repo.path, &.{ "-c", "user.name=", "-c", "user.email=", "-c", "commit.gpgsign=false", "commit", "--allow-empty", "-m", "x" }));
    defer ctx.deinit();
    const stored = (try ctx.copyGitFailure(testing.allocator)).?;
    defer testing.allocator.free(stored);
    try testing.expect(stored.len > 0);
    try testing.expect(std.unicode.utf8ValidateSlice(stored));
}

test "fuzz Git version output is valid UTF8 or unavailable" {
    try testing.fuzz({}, struct {
        fn check(_: void, smith: *testing.Smith) !void {
            var repo = try TestRepo.init();
            defer repo.deinit();
            var tag: [18]u8 = undefined;
            tag[0] = 'v';
            tag[1] = '-';
            smith.bytes(tag[2..]);
            for (tag[2..]) |*byte| {
                if (byte.* < 0x80) byte.* = 'a' + byte.* % 26;
            }
            try testing.expect(gitCheck(testing.io, testing.allocator, repo.path, &.{ "tag", &tag }, null));
            const output = gitOutput(testing.io, testing.allocator, repo.path, &.{ "describe", "--tags", "--always" }, null);
            defer if (output) |bytes| testing.allocator.free(bytes);
            if (std.unicode.utf8ValidateSlice(&tag)) {
                try testing.expectEqualStrings(&tag, output orelse return error.MissingGitOutput);
            } else {
                try testing.expectEqual(null, output);
            }
        }
    }.check, .{});
}

test "Git ignores inherited repository overrides and preserves connection environment" {
    var repo = try TestRepo.init();
    defer repo.deinit();
    var other = try TestRepo.init();
    defer other.deinit();
    var environment = std.process.Environ.Map.init(testing.allocator);
    defer environment.deinit();
    const other_git = try std.Io.Dir.path.join(testing.allocator, &.{ other.path, ".git" });
    defer testing.allocator.free(other_git);
    try environment.put("GIT_DIR", other_git);
    try environment.put("GIT_WORK_TREE", other.path);
    try environment.put("GIT_INDEX_FILE", "unused-index");
    try environment.put("HOME", repo.path);
    try environment.put("HTTPS_PROXY", "http://proxy.invalid:8080");
    try environment.put("SSH_AUTH_SOCK", "/nonexistent/fixture-agent");
    const block = try environment.createPosixBlock(testing.allocator, .{});
    defer block.deinit(testing.allocator);
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{ .environ = .{ .block = block } });
    defer threaded.deinit();
    const io = threaded.io();
    const output = gitOutput(io, testing.allocator, repo.path, &.{ "rev-parse", "--show-toplevel" }, null) orelse return error.MissingGitOutput;
    defer testing.allocator.free(output);
    try testing.expectEqualStrings(repo.path, output);

    var ctx = testCtx();
    defer ctx.deinit();
    try ctx.setGitEnvironment(&environment);
    const sanitized = ctx.gitEnvironment().?;
    try testing.expectEqualStrings(repo.path, sanitized.get("HOME").?);
    try testing.expectEqualStrings("http://proxy.invalid:8080", sanitized.get("HTTPS_PROXY").?);
    try testing.expectEqualStrings("/nonexistent/fixture-agent", sanitized.get("SSH_AUTH_SOCK").?);
    for (sanitized.keys()) |key| try testing.expect(!std.mem.startsWith(u8, key, "GIT_"));
    const configured_output = gitOutput(io, testing.allocator, repo.path, &.{ "rev-parse", "--show-toplevel" }, &ctx) orelse return error.MissingGitOutput;
    defer testing.allocator.free(configured_output);
    try testing.expectEqualStrings(repo.path, configured_output);

    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn check(alloc: std.mem.Allocator, original: *const std.process.Environ.Map) !void {
            var updates: UpdateCtx = .{ .clock_io = testing.io, .gpa = alloc, .sources = &.{}, .bus = null };
            defer updates.deinit();
            try updates.setGitEnvironment(original);
            try updates.setGitEnvironment(original);
            try testing.expectEqualStrings(original.get("HOME").?, updates.gitEnvironment().?.get("HOME").?);
        }
    }.check, .{&environment});
}

test "Forge-X falls back to chroot Git when host Git is missing" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{
        .sub_path = "chroot",
        .data = "#!/bin/sh\nprintf '%s\\n' \"$@\"\n",
        .flags = .{ .permissions = .executable_file },
    });
    const path = try tmp.dir.realPathFileAlloc(testing.io, ".", alloc);
    defer alloc.free(path);
    var environment = std.process.Environ.Map.init(alloc);
    defer environment.deinit();
    try environment.put("PATH", path);
    const block = try environment.createPosixBlock(alloc, .{});
    defer block.deinit(alloc);
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{ .environ = .{ .block = block } });
    defer threaded.deinit();
    const io = threaded.io();
    var ctx = testCtx();
    defer ctx.deinit();
    ctx.clock_io = io;
    const root = net_update.forge_x_chroot;
    const repo = "/root/printer_data/config/mod";

    try testing.expectError(error.FileNotFound, gitRun(io, alloc, repo, &.{"status"}, git_local_timeout_s, &ctx));
    ctx.compatibility = .forge_x;
    try testing.fuzz(&ctx, struct {
        fn check(updates: *UpdateCtx, smith: *testing.Smith) !void {
            var arg: [16]u8 = undefined;
            smith.bytes(&arg);
            for (&arg) |*byte| byte.* = 'a' + byte.* % 26;
            const prefix = root ++ "\n/usr/bin/git\n-C\n" ++ repo ++ "\nlog\n";
            for ([_][]const u8{ repo, root ++ repo }) |repo_path| {
                const output = gitOutput(updates.clock_io, alloc, repo_path, &.{ "log", &arg }, updates) orelse return error.MissingGitOutput;
                defer alloc.free(output);
                try testing.expect(std.mem.startsWith(u8, output, prefix));
                try testing.expectEqualStrings(&arg, output[prefix.len..]);
            }
        }
    }.check, .{});

    try tmp.dir.writeFile(testing.io, .{
        .sub_path = "git",
        .data = "#!/bin/sh\nexit 1\n",
        .flags = .{ .permissions = .executable_file },
    });
    try testing.expect(!gitCheck(io, alloc, repo, &.{"status"}, &ctx));
}

test "fuzz Git environment filtering preserves owned ordinary entries" {
    try testing.fuzz({}, struct {
        fn check(_: void, smith: *testing.Smith) !void {
            var bytes: [48]u8 = undefined;
            smith.bytes(&bytes);
            var original = std.process.Environ.Map.init(testing.allocator);
            defer original.deinit();
            try original.put("HOME", &bytes);
            try original.put("GIT_DIR", &bytes);
            var updates = testCtx();
            defer updates.deinit();
            try updates.setGitEnvironment(&original);
            original.clearRetainingCapacity();
            const copy = updates.gitEnvironment().?;
            try testing.expectEqualStrings(&bytes, copy.get("HOME").?);
            try testing.expect(copy.get("GIT_DIR") == null);
        }
    }.check, .{});
}

test "fuzz git command arguments: long read-only lists retain every argument" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *testing.Smith) !void {
            var repo = try TestRepo.init();
            defer repo.deinit();
            var args: [32][]const u8 = @splat("--is-inside-work-tree");
            args[0] = "rev-parse";
            const count = 2 + @as(usize, smith.value(u8) % 31);
            try testing.expect(gitCheck(testing.io, testing.allocator, repo.path, args[0..count], null));
            const output = gitOutput(testing.io, testing.allocator, repo.path, args[0..count], null) orelse return error.MissingGitOutput;
            defer testing.allocator.free(output);
            try testing.expectEqual(count - 1, std.mem.count(u8, output, "true"));
        }
    }.run, .{});
}

test "handleRefresh: fetches sources from a local repository" {
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var repo = try TestRepo.init();
    defer repo.deinit();
    const test_sources = [_]Source{
        .{ .name = "system", .type = .system },
        .{ .name = "moonraker", .type = .git_repo, .owner = "test", .repo_name = "test", .repo_path = repo.path, .branch = "main" },
    };
    var ctx: UpdateCtx = .{ .clock_io = std.testing.io, .gpa = std.heap.smp_allocator, .sources = &test_sources, .bus = null, .io = io };
    defer ctx.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const v = try handleRefresh(@ptrCast(&ctx), .null, a);
    try testing.expect(v.object.get("version_info") != null);
    try testing.expect(v.object.get("version_info").?.object.get("moonraker") != null);
    try testing.expect(gitCheck(io, testing.allocator, repo.path, &.{ "show-ref", "--verify", "refs/remotes/origin/main" }, null));
}

test "Feather status refreshes its local source while automatic skip markers suppress fetching" {
    var repo = try TestRepo.init();
    defer repo.deinit();
    var db = try @import("../store/sqlite_store.zig").SqliteStore.open(testing.io, ":memory:");
    defer db.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const marker = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"last_cfg_hash\":\"***skip***\"}", .{});
    try db.dataStore().insertItem(a, "update_manager", "forge-x", marker);
    const sources = [_]Source{.{ .name = "forge-x", .type = .git_repo, .repo_path = repo.path, .branch = "main" }};
    var ctx: UpdateCtx = .{ .clock_io = testing.io, .gpa = testing.allocator, .sources = &sources, .bus = null, .io = testing.io, .store = db.dataStore(), .compatibility = .forge_x };
    defer ctx.deinit();
    _ = try refreshSources(&ctx, .null, a, true);
    try testing.expect(!gitCheck(testing.io, testing.allocator, repo.path, &.{ "show-ref", "--verify", "refs/remotes/origin/main" }, null));
    const feather = @import("feather_updates.zig");
    var adapter: feather.FeatherCtx = .{ .updates = &ctx };
    const response = try feather.freshStatus(&adapter, a, 77);
    try testing.expectEqual(@as(i64, 77), response.object.get("token").?.integer);
    try testing.expect(gitCheck(testing.io, testing.allocator, repo.path, &.{ "show-ref", "--verify", "refs/remotes/origin/main" }, null));
}

test "handleStatus: refresh=true fetches before building payload" {
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var repo = try TestRepo.init();
    defer repo.deinit();
    const test_sources = [_]Source{
        .{ .name = "system", .type = .system },
        .{ .name = "moonraker", .type = .git_repo, .owner = "test", .repo_name = "test", .repo_path = repo.path, .branch = "main" },
    };
    var ctx: UpdateCtx = .{ .clock_io = std.testing.io, .gpa = std.heap.smp_allocator, .sources = &test_sources, .bus = null, .io = io };
    defer ctx.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const v = try handleStatus(@ptrCast(&ctx), try objParams(a, "{\"refresh\":true}"), a);
    try testing.expect(v.object.get("version_info") != null);
    try testing.expect(v.object.get("version_info").?.object.get("moonraker") != null);
    try testing.expect(gitCheck(io, testing.allocator, repo.path, &.{ "show-ref", "--verify", "refs/remotes/origin/main" }, null));
}

test "refresh refuses busy and printing states and status refresh is throttled" {
    var repo = try TestRepo.init();
    defer repo.deinit();
    const sources = [_]Source{.{ .name = "fixture", .type = .git_repo, .repo_path = repo.path, .branch = "main" }};
    var printing = true;
    var ctx: UpdateCtx = .{
        .clock_io = testing.io,
        .gpa = testing.allocator,
        .sources = &sources,
        .bus = null,
        .io = testing.io,
        .printing_ctx = &printing,
        .printing_check = struct {
            fn check(raw: *anyopaque) bool {
                return @as(*bool, @ptrCast(@alignCast(raw))).*;
            }
        }.check,
    };
    defer ctx.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();
    const refresh = try objParams(alloc, "{\"refresh\":true}");
    try testing.expectError(error.UpdateBusy, handleRefresh(&ctx, .null, alloc));
    _ = try handleStatus(&ctx, refresh, alloc);
    try testing.expectEqual(null, ctx.last_status_refresh);
    printing = false;
    ctx.busy.store(true, .release);
    try testing.expectError(error.UpdateBusy, handleRefresh(&ctx, .null, alloc));
    _ = try handleStatus(&ctx, refresh, alloc);
    try testing.expectEqual(null, ctx.last_status_refresh);
    ctx.busy.store(false, .release);
    _ = try handleStatus(&ctx, refresh, alloc);
    try testing.expect(ctx.last_status_refresh != null);
    try testing.expect(gitCheck(testing.io, testing.allocator, repo.path, &.{ "update-ref", "-d", "refs/remotes/origin/main" }, null));
    _ = try handleStatus(&ctx, refresh, alloc);
    try testing.expect(!gitCheck(testing.io, testing.allocator, repo.path, &.{ "show-ref", "--verify", "refs/remotes/origin/main" }, null));
    _ = try handleRefresh(&ctx, .null, alloc);
    try testing.expect(gitCheck(testing.io, testing.allocator, repo.path, &.{ "show-ref", "--verify", "refs/remotes/origin/main" }, null));
}

test "update dispatcher runs commands outside Core and serializes the operation" {
    const Core = @import("../server/core.zig").Core;
    const Runner = struct {
        ctx: *UpdateCtx,
        core: *Core,
        calls: usize = 0,
        fn run(raw: *anyopaque, _: std.mem.Allocator, _: []const u8) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            try testing.expect(self.core.mutex.tryLock());
            self.core.unlock(testing.io);
            try testing.expect(!self.ctx.commands.tryLock());
            try testing.expect(self.ctx.busy.load(.acquire));
            try testing.expectError(error.UpdateBusy, self.ctx.beginMutation());
            self.calls += 1;
        }
    };
    var core: Core = .init();
    var ctx = testCtx();
    defer ctx.deinit();
    var runner: Runner = .{ .ctx = &ctx, .core = &core };
    ctx.shell = Runner.run;
    ctx.shell_ctx = &runner;
    var dispatcher = @import("../jsonrpc.zig").Dispatcher.init(testing.allocator);
    defer dispatcher.deinit();
    dispatcher.setRuntime(&core, testing.io);
    var registry_instance = Registry.init(testing.allocator, &dispatcher);
    defer registry_instance.deinit();
    try registerUpdateManager(&registry_instance, &ctx);
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();
    const reply = try dispatcher.handle("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"machine.update.system\"}", alloc);
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, alloc, reply, .{});
    try testing.expectEqualStrings("ok", parsed.object.get("result").?.string);
    try testing.expect(runner.calls >= 2);
    try testing.expect(!ctx.busy.load(.acquire));
    try testing.expect(ctx.commands.tryLock());
    ctx.commands.unlock(testing.io);
}

test "full update applies the Git source in a local fixture" {
    const Restart = struct {
        ctx: *UpdateCtx,
        calls: usize = 0,
        verified: bool = false,
        fn verify(raw: *anyopaque, _: std.mem.Allocator, _: []const u8) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.verified = true;
        }
        fn run(raw: *anyopaque, _: std.mem.Allocator, service: []const u8) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            try testing.expect(self.verified);
            try testing.expectEqualStrings("klipper", service);
            try testing.expect(self.ctx.commands.tryLock());
            self.ctx.commands.unlock(testing.io);
            try testing.expect(self.ctx.busy.load(.acquire));
            self.calls += 1;
        }
    };
    var repo = try TestRepo.init();
    defer repo.deinit();
    try repo.tmp.dir.writeFile(testing.io, .{ .sub_path = "tracked", .data = "original" });
    try testing.expect(gitCheck(testing.io, testing.allocator, repo.path, &.{ "add", "tracked" }, null));
    try testing.expect(gitCheck(testing.io, testing.allocator, repo.path, &.{ "-c", "user.name=fixture", "-c", "user.email=fixture@example.invalid", "-c", "commit.gpgsign=false", "commit", "-m", "tracked" }, null));
    // The clone starts one commit behind its origin.
    const base = gitOutput(testing.io, testing.allocator, repo.path, &.{ "rev-parse", "HEAD" }, null).?;
    defer testing.allocator.free(base);
    try repo.tmp.dir.writeFile(testing.io, .{ .sub_path = "tracked", .data = "updated" });
    try testing.expect(gitCheck(testing.io, testing.allocator, repo.path, &.{ "-c", "user.name=fixture", "-c", "user.email=fixture@example.invalid", "-c", "commit.gpgsign=false", "commit", "-am", "updated" }, null));
    var clone = try TestRepo.cloneAt(&repo, base);
    defer clone.deinit();
    const sources = [_]Source{.{ .name = "fixture", .type = .git_repo, .repo_path = clone.path, .branch = "main", .managed_services = &.{"klipper"} }};
    var ctx: UpdateCtx = .{ .clock_io = testing.io, .gpa = testing.allocator, .sources = &sources, .bus = null, .io = testing.io };
    defer ctx.deinit();
    ctx.compatibility = .forge_x;
    var restarted: Restart = .{ .ctx = &ctx };
    ctx.restart_service = Restart.run;
    ctx.verify_service = Restart.verify;
    ctx.service_ctx = &restarted;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    try testing.expectEqualStrings("ok", (try handleFull(&ctx, .null, arena_state.allocator())).string);
    var bytes: [32]u8 = undefined;
    const data = try clone.tmp.dir.readFile(testing.io, "tracked", &bytes);
    try testing.expectEqualStrings("updated", data);
    try testing.expectEqual(@as(usize, 1), restarted.calls);
    _ = try handleFull(&ctx, .null, arena_state.allocator());
    try testing.expectEqual(@as(usize, 1), restarted.calls);
}

test "an update refuses a modified, detached or diverged repository and keeps its content" {
    var origin = try TestRepo.init();
    defer origin.deinit();
    try origin.tmp.dir.writeFile(testing.io, .{ .sub_path = "tracked", .data = "original" });
    try testing.expect(gitCheck(testing.io, testing.allocator, origin.path, &.{ "add", "tracked" }, null));
    try testCommit(origin.path, "tracked");
    var repo = try TestRepo.cloneAt(&origin, "HEAD");
    defer repo.deinit();
    try testCommit(origin.path, "upstream");
    const sources = [_]Source{.{ .name = "moonraker", .type = .git_repo, .repo_path = repo.path, .branch = "main" }};
    var ctx: UpdateCtx = .{ .clock_io = testing.io, .gpa = testing.allocator, .sources = &sources, .bus = null, .io = testing.io };
    defer ctx.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try repo.tmp.dir.writeFile(testing.io, .{ .sub_path = "tracked", .data = "local edit" });
    try testing.expectError(error.GitFailed, handleUpdateMoonraker(&ctx, .null, a));
    try testing.expectEqualStrings("Update aborted, repo has been modified", (try ctx.copyGitFailure(a)).?);
    var bytes: [32]u8 = undefined;
    try testing.expectEqualStrings("local edit", try repo.tmp.dir.readFile(testing.io, "tracked", &bytes));
    try testing.expect(gitCheck(testing.io, testing.allocator, repo.path, &.{ "checkout", "-q", "--", "." }, null));

    try testing.expect(gitCheck(testing.io, testing.allocator, repo.path, &.{ "checkout", "-q", "--detach" }, null));
    try testing.expectError(error.GitFailed, handleUpdateMoonraker(&ctx, .null, a));
    try testing.expectEqualStrings(invalid_repo, (try ctx.copyGitFailure(a)).?);
    try testing.expect(gitCheck(testing.io, testing.allocator, repo.path, &.{ "checkout", "-q", "main" }, null));

    try testCommit(repo.path, "local only");
    const local = gitOutput(testing.io, a, repo.path, &.{ "rev-parse", "HEAD" }, null).?;
    try testing.expectError(error.GitFailed, handleUpdateMoonraker(&ctx, .null, a));
    try testing.expectEqualStrings(invalid_repo, (try ctx.copyGitFailure(a)).?);
    try testing.expectEqualStrings(local, gitOutput(testing.io, a, repo.path, &.{ "rev-parse", "HEAD" }, null).?);
}

test "soft recovery keeps a published commit and drops a local one" {
    var origin = try TestRepo.init();
    defer origin.deinit();
    try origin.tmp.dir.writeFile(testing.io, .{ .sub_path = "tracked", .data = "original" });
    try testing.expect(gitCheck(testing.io, testing.allocator, origin.path, &.{ "add", "tracked" }, null));
    try testCommit(origin.path, "tracked");
    const published = gitOutput(testing.io, testing.allocator, origin.path, &.{ "rev-parse", "HEAD" }, null).?;
    defer testing.allocator.free(published);
    try testCommit(origin.path, "newer");
    var repo = try TestRepo.cloneAt(&origin, published);
    defer repo.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const sources = [_]Source{.{ .name = "moonraker", .type = .git_repo, .repo_path = repo.path, .branch = "main" }};
    var ctx: UpdateCtx = .{ .clock_io = testing.io, .gpa = testing.allocator, .sources = &sources, .bus = null, .io = testing.io };
    defer ctx.deinit();
    const head = [_][]const u8{ "rev-parse", "HEAD" };
    const params = try objParams(a, "{\"name\":\"moonraker\"}");

    // A modified, detached checkout of an older published commit stays there.
    try testing.expect(gitCheck(testing.io, testing.allocator, repo.path, &.{ "checkout", "-q", "--detach" }, null));
    try repo.tmp.dir.writeFile(testing.io, .{ .sub_path = "tracked", .data = "local edit" });
    _ = try handleRecover(&ctx, params, a);
    try testing.expectEqualStrings(published, gitOutput(testing.io, a, repo.path, &head, null).?);
    try testing.expectEqualStrings("main", currentBranch(testing.io, a, repo.path, null).?);
    var bytes: [32]u8 = undefined;
    try testing.expectEqualStrings("original", try repo.tmp.dir.readFile(testing.io, "tracked", &bytes));

    // A commit origin does not have cannot be kept.
    try testCommit(repo.path, "local only");
    _ = try handleRecover(&ctx, params, a);
    try testing.expectEqualStrings(gitOutput(testing.io, a, origin.path, &head, null).?, gitOutput(testing.io, a, repo.path, &head, null).?);
}

test "rollback returns a git source to the commit its last update replaced" {
    var origin = try TestRepo.init();
    defer origin.deinit();
    var repo = try TestRepo.cloneAt(&origin, "HEAD");
    defer repo.deinit();
    try testing.expect(gitCheck(testing.io, testing.allocator, repo.path, &.{ "tag", "v1.0" }, null));
    try testCommit(origin.path, "upstream");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var db = try @import("../store/sqlite_store.zig").SqliteStore.open(testing.io, ":memory:");
    defer db.deinit();
    const sources = [_]Source{.{ .name = "moonraker", .type = .git_repo, .repo_path = repo.path, .branch = "main" }};
    var ctx: UpdateCtx = .{ .clock_io = testing.io, .gpa = testing.allocator, .sources = &sources, .store = db.dataStore(), .bus = null, .io = testing.io };
    defer ctx.deinit();
    const head = [_][]const u8{ "rev-parse", "HEAD" };
    const before = gitOutput(testing.io, a, repo.path, &head, null).?;
    const params = try objParams(a, "{\"name\":\"moonraker\"}");

    // Nothing recorded yet: acknowledged without touching the repository.
    _ = try handleRollback(&ctx, params, a);
    try testing.expectEqualStrings(before, gitOutput(testing.io, a, repo.path, &head, null).?);

    _ = try handleUpdateMoonraker(&ctx, .null, a);
    const updated = gitOutput(testing.io, a, repo.path, &head, null).?;
    try testing.expect(!std.mem.eql(u8, before, updated));
    const status = try handleStatus(&ctx, .null, a);
    try testing.expectEqualStrings("v1.0-0", status.object.get("version_info").?.object.get("moonraker").?.object.get("rollback_version").?.string);

    // From another branch the recorded one is checked out again.
    try testing.expect(gitCheck(testing.io, testing.allocator, repo.path, &.{ "checkout", "-q", "-b", "other" }, null));
    _ = try handleRollback(&ctx, params, a);
    try testing.expectEqualStrings(before, gitOutput(testing.io, a, repo.path, &head, null).?);
    try testing.expectEqualStrings("main", currentBranch(testing.io, a, repo.path, null).?);
    _ = try handleRollback(&ctx, params, a);
    try testing.expectEqualStrings(before, gitOutput(testing.io, a, repo.path, &head, null).?);
}

test "fuzz rollbackState: only complete records with safe refs are used" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *testing.Smith) !void {
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            var record: std.json.ObjectMap = .empty;
            const values = [_]std.json.Value{ .null, .{ .string = "?" }, .{ .string = "" }, .{ .string = "-x" }, .{ .string = "a b" }, .{ .integer = 1 }, .{ .string = "main" }, .{ .string = "main" } };
            var good = true;
            for ([_][]const u8{ "rollback_commit", "rollback_branch", "rollback_version" }) |key| {
                const pick = smith.value(u8) % values.len;
                good = good and pick >= 6;
                try record.put(a, key, values[pick]);
            }
            var vendor: std.json.ObjectMap = .empty;
            try vendor.put(a, "src", .{ .object = record });
            try testing.expectEqual(good, (try rollbackState(a, "src", .null, .{ .object = vendor })) != null);
            try testing.expect((try rollbackState(a, "other", .null, .{ .object = vendor })) == null);
        }
    }.run, .{});
}

test "an update follows a rewritten upstream and refuses to overwrite untracked files" {
    var origin = try TestRepo.init();
    defer origin.deinit();
    const base = gitOutput(testing.io, testing.allocator, origin.path, &.{ "rev-parse", "HEAD" }, null).?;
    defer testing.allocator.free(base);
    try testCommit(origin.path, "replaced");
    var repo = try TestRepo.cloneAt(&origin, "HEAD");
    defer repo.deinit();
    try testing.expect(gitCheck(testing.io, testing.allocator, origin.path, &.{ "reset", "-q", "--hard", base }, null));
    try testCommit(origin.path, "rewritten");
    const sources = [_]Source{.{ .name = "moonraker", .type = .git_repo, .repo_path = repo.path, .branch = "main" }};
    var ctx: UpdateCtx = .{ .clock_io = testing.io, .gpa = testing.allocator, .sources = &sources, .bus = null, .io = testing.io };
    defer ctx.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const head = [_][]const u8{ "rev-parse", "HEAD" };
    _ = try handleUpdateMoonraker(&ctx, .null, a);
    try testing.expectEqualStrings(gitOutput(testing.io, a, origin.path, &head, null).?, gitOutput(testing.io, a, repo.path, &head, null).?);

    // The new upstream commit adds a file that exists here untracked.
    try origin.tmp.dir.writeFile(testing.io, .{ .sub_path = "local.cfg", .data = "upstream" });
    try testing.expect(gitCheck(testing.io, testing.allocator, origin.path, &.{ "add", "local.cfg" }, null));
    try testCommit(origin.path, "adds a file");
    try repo.tmp.dir.writeFile(testing.io, .{ .sub_path = "local.cfg", .data = "mine" });
    try testing.expectError(error.GitFailed, handleUpdateMoonraker(&ctx, .null, a));
    try testing.expect(std.mem.find(u8, (try ctx.copyGitFailure(a)).?, "local.cfg") != null);
    var bytes: [32]u8 = undefined;
    try testing.expectEqualStrings("mine", try repo.tmp.dir.readFile(testing.io, "local.cfg", &bytes));
}

test "source services parse explicit choices and disabled defaults" {
    var cfg = config_helper.ConfigParser.init(testing.allocator);
    defer cfg.deinit();
    try cfg.parseString(
        \\[update_manager moonraker-2]
        \\path: /srv/moonraker-2
        \\type: git_repo
        \\[update_manager disabled]
        \\path: /srv/disabled
        \\type: zip
        \\is_system_service: false
        \\[update_manager client]
        \\path: /srv/client
        \\type: zip
        \\managed_services: klipper, moonraker
        \\[update_manager web]
        \\path: /srv/web
        \\type: web
        \\managed_services: moonraker
    );
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const sources = try sourcesFromConfig(arena_state.allocator(), &cfg, null);
    var ctx: UpdateCtx = .{ .clock_io = testing.io, .gpa = testing.allocator, .sources = sources, .bus = null };
    defer ctx.deinit();
    try testing.expectEqualStrings("moonraker-2", ctx.findSource("moonraker-2").?.managed_services[0]);
    try testing.expectEqual(@as(usize, 0), ctx.findSource("disabled").?.managed_services.len);
    try testing.expectEqual(@as(usize, 2), ctx.findSource("client").?.managed_services.len);
    try testing.expectEqual(@as(usize, 0), ctx.findSource("web").?.managed_services.len);
    try cfg.parseString("[update_manager invalid]\ntype: zip\npath: /srv/invalid\nmanaged_services: shutdown\n");
    try testing.expectEqual(sources.len, (try sourcesFromConfig(arena_state.allocator(), &cfg, null)).len);
}

test "fuzz service restart callbacks propagate failures without a command lock" {
    try testing.fuzz({}, struct {
        fn check(_: void, smith: *testing.Smith) !void {
            const Runner = struct {
                fail: bool,
                ctx: *UpdateCtx,
                fn run(raw: *anyopaque, _: std.mem.Allocator, _: []const u8) !void {
                    const self: *@This() = @ptrCast(@alignCast(raw));
                    try testing.expect(self.ctx.commands.tryLock());
                    self.ctx.commands.unlock(testing.io);
                    if (self.fail) return error.ServiceFailed;
                }
            };
            var ctx = testCtx();
            defer ctx.deinit();
            var runner: Runner = .{ .fail = smith.value(bool), .ctx = &ctx };
            ctx.restart_service = Runner.run;
            ctx.service_ctx = &runner;
            const source: Source = .{ .name = "fixture", .type = .git_repo, .managed_services = &.{"klipper"} };
            if (runner.fail) {
                try testing.expectError(error.ServiceFailed, restartServices(&ctx, testing.allocator, source));
            } else try testing.expect(!try restartServices(&ctx, testing.allocator, source));
        }
    }.check, .{});
}

test "phobos ZIP updater defaults managed_services and uses self_restart" {
    var cfg = config_helper.ConfigParser.init(testing.allocator);
    defer cfg.deinit();
    try cfg.parseString(
        \\[update_manager phobos]
        \\type: zip
        \\repo: maci0/phobos
        \\path: /data/phobos
        \\[update_manager phobos_no_restart]
        \\type: zip
        \\repo: maci0/phobos
        \\path: /data/phobos2
        \\is_system_service: false
    );
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const sources = try update_source.sourcesFromConfig(arena.allocator(), &cfg, null);
    var ctx: UpdateCtx = .{ .clock_io = testing.io, .gpa = testing.allocator, .sources = sources, .bus = null };
    defer ctx.deinit();
    const phobos_src = ctx.findSource("phobos").?;
    try testing.expectEqual(@as(usize, 1), phobos_src.managed_services.len);
    try testing.expectEqualStrings("phobos", phobos_src.managed_services[0]);
    try testing.expectEqual(@as(usize, 0), ctx.findSource("phobos_no_restart").?.managed_services.len);

    const SelfProbe = struct {
        called: usize = 0,
        fail: bool = false,
        fn run(raw: *anyopaque) anyerror!void {
            const p: *@This() = @ptrCast(@alignCast(raw));
            p.called += 1;
            if (p.fail) return error.ServiceUnavailable;
        }
    };
    var probe: SelfProbe = .{};
    ctx.self_restart = SelfProbe.run;
    ctx.self_restart_ctx = &probe;
    try testing.expect(try restartServices(&ctx, testing.allocator, phobos_src));
    try testing.expectEqual(@as(usize, 0), probe.called);
    try triggerSelfRestart(&ctx);
    try testing.expectEqual(@as(usize, 1), probe.called);
    probe.fail = true;
    try testing.expectError(error.ServiceUnavailable, triggerSelfRestart(&ctx));
}

test "fuzz restartServices: phobos service routes to self_restart when wired" {
    try std.testing.fuzz({}, struct {
        fn check(_: void, smith: *std.testing.Smith) anyerror!void {
            const Probe = struct {
                svc_calls: usize = 0,
                self_calls: usize = 0,
                fn svc(raw: *anyopaque, _: std.mem.Allocator, _: []const u8) anyerror!void {
                    @as(*@This(), @ptrCast(@alignCast(raw))).svc_calls += 1;
                }
                fn self(raw: *anyopaque) anyerror!void {
                    @as(*@This(), @ptrCast(@alignCast(raw))).self_calls += 1;
                }
            };
            var probe: Probe = .{};
            const is_phobos = smith.valueWithHash(bool, 0);
            const has_self = smith.valueWithHash(bool, 1);
            var ctx: UpdateCtx = .{
                .clock_io = testing.io,
                .gpa = testing.allocator,
                .sources = &.{},
                .bus = null,
                .restart_service = Probe.svc,
                .service_ctx = &probe,
                .self_restart = if (has_self) Probe.self else null,
                .self_restart_ctx = if (has_self) &probe else null,
            };
            defer ctx.deinit();
            const src: Source = .{
                .name = if (is_phobos) "phobos" else "fixture",
                .type = .zip,
                .managed_services = if (is_phobos) &.{"phobos"} else &.{"klipper"},
            };
            const wants_self = try restartServices(&ctx, testing.allocator, src);
            try testing.expectEqual(is_phobos and has_self, wants_self);
            try testing.expectEqual(@as(usize, if (is_phobos and has_self) 0 else 1), probe.svc_calls);
            if (wants_self) {
                try triggerSelfRestart(&ctx);
                try testing.expectEqual(@as(usize, 1), probe.self_calls);
            }
        }
    }.check, .{});
}

/// Runs one queued operation and appends its name to `log`.
const QueuedOperation = struct {
    ctx: *UpdateCtx,
    name: []const u8,
    log: *std.ArrayList(u8),
    /// The operation ends when this is set. Null ends it at once.
    end: ?*std.Io.Event = null,

    fn run(self: QueuedOperation) !void {
        try self.ctx.queueMutation(self.name);
        defer self.ctx.endMutation();
        // `queueMutation` runs one operation at a time, so the log needs no lock.
        self.log.appendSliceAssumeCapacity(self.name);
        if (self.end) |end| end.waitUncancelable(testing.io);
    }

    fn waitQueued(ctx: *UpdateCtx, count: usize) !void {
        const deadline: std.Io.Clock.Timestamp = .fromNow(testing.io, .{ .raw = .fromSeconds(5), .clock = .awake });
        while (true) {
            {
                ctx.queue_mutex.lockUncancelable(testing.io);
                defer ctx.queue_mutex.unlock(testing.io);
                if (ctx.busy.load(.acquire) and ctx.waiting.len() == count) return;
            }
            try testing.expect(deadline.compare(.gt, .now(testing.io, .awake)));
            try testing.io.sleep(.fromMilliseconds(1), .awake);
        }
    }
};

test "updates wait for the running one in the order sent" {
    var ctx = testCtx();
    defer ctx.deinit();
    var storage: [8]u8 = undefined;
    var log: std.ArrayList(u8) = .initBuffer(&storage);
    var end: std.Io.Event = .unset;
    var a = try testing.io.concurrent(QueuedOperation.run, .{.{ .ctx = &ctx, .name = "a", .log = &log, .end = &end }});
    defer a.cancel(testing.io) catch {};
    defer end.set(testing.io);
    try QueuedOperation.waitQueued(&ctx, 0);
    // As in Moonraker, a second update of the same item is refused.
    try testing.expect(ctx.isUpdating("a"));
    try testing.expect(!ctx.isUpdating("b"));
    var b = try testing.io.concurrent(QueuedOperation.run, .{.{ .ctx = &ctx, .name = "b", .log = &log }});
    defer b.cancel(testing.io) catch {};
    try QueuedOperation.waitQueued(&ctx, 1);
    var c = try testing.io.concurrent(QueuedOperation.run, .{.{ .ctx = &ctx, .name = "c", .log = &log }});
    defer c.cancel(testing.io) catch {};
    try QueuedOperation.waitQueued(&ctx, 2);
    var d = try testing.io.concurrent(QueuedOperation.run, .{.{ .ctx = &ctx, .name = "d", .log = &log }});
    defer d.cancel(testing.io) catch {};
    try QueuedOperation.waitQueued(&ctx, 3);
    try testing.expectError(error.Canceled, c.cancel(testing.io));
    end.set(testing.io);
    try a.await(testing.io);
    try b.await(testing.io);
    try d.await(testing.io);
    try testing.expectEqualStrings("abd", log.items);
    try testing.expect(!ctx.busy.load(.acquire));
    try testing.expect(!ctx.isUpdating("d"));
}

test "an update is refused when the queue is full" {
    var ctx = testCtx();
    defer ctx.deinit();
    var waiters: [UpdateCtx.max_waiting]UpdateCtx.Waiter = @splat(.{ .updating = "" });
    try ctx.queueMutation("a");
    for (&waiters) |*waiter| ctx.waiting.append(&waiter.node);
    try testing.expectError(error.UpdateBusy, ctx.queueMutation("b"));
    try testing.expectEqual(waiters.len, ctx.waiting.len());
    for (waiters) |_| ctx.endMutation();
    try testing.expect(ctx.busy.load(.acquire));
    ctx.endMutation();
    try testing.expect(!ctx.busy.load(.acquire));
    for (&waiters) |*waiter| try testing.expect(waiter.ready.isSet());
}

test "duplicate queued target and saturated refresh interval are handled" {
    var ctx = testCtx();
    defer ctx.deinit();
    var waiter: UpdateCtx.Waiter = .{ .updating = "b" };
    try ctx.queueUpdate("a");
    try testing.expectError(error.UpdateBusy, ctx.queueUpdate("a"));
    ctx.waiting.append(&waiter.node);
    try testing.expectError(error.UpdateBusy, ctx.queueUpdate("b"));
    ctx.endMutation();
    try testing.expect(waiter.ready.isSet());
    ctx.endMutation();
    ctx.initial_refresh_done = true;
    ctx.refresh_interval_hours = std.math.maxInt(i64);
    ctx.last_auto_refresh_s = 1;
    try testing.expect(!ctx.autoRefreshDue(12, false));
}

test "a queued update passes the turn and is refused once a print runs" {
    const Next = struct {
        turn: turn.Turn = .{ .pass = pass },
        ctx: *UpdateCtx,
        printing: bool = false,
        passed: usize = 0,
        fn pass(held: *turn.Turn) void {
            const self: *@This() = @fieldParentPtr("turn", held);
            self.passed += 1;
            // The next request finds this one started or in the queue.
            std.debug.assert(self.ctx.busy.load(.acquire));
            if (self.ctx.waiting.len() == 0) return;
            self.printing = true;
            self.ctx.endMutation();
        }
        fn isPrinting(raw: *anyopaque) bool {
            const self: *@This() = @ptrCast(@alignCast(raw));
            return self.printing;
        }
    };
    var ctx = testCtx();
    defer ctx.deinit();
    var next: Next = .{ .ctx = &ctx };
    ctx.printing_check = Next.isPrinting;
    ctx.printing_ctx = &next;
    turn.current = &next.turn;
    defer turn.current = null;
    try ctx.queueMutation("a");
    try testing.expectEqual(1, next.passed);
    try testing.expectError(error.UpdateRefusedPrinting, ctx.queueMutation("b"));
    try testing.expectEqual(2, next.passed);
    try testing.expect(!ctx.busy.load(.acquire));
}

test "an update of the item that is updating is refused" {
    var ctx = testCtx();
    defer ctx.deinit();
    const name = ctx.sources[0].name;
    for ([_][]const u8{ name, full_update }) |updating| {
        try ctx.queueMutation(updating);
        defer ctx.endMutation();
        try testing.expectError(error.UpdateBusy, runUpdate(&ctx, testing.allocator, name));
    }
}

test "every update request keeps the turn until it has its place" {
    var dispatcher = @import("../jsonrpc.zig").Dispatcher.init(testing.allocator);
    defer dispatcher.deinit();
    var reg = Registry.init(testing.allocator, &dispatcher);
    defer reg.deinit();
    var ctx = testCtx();
    defer ctx.deinit();
    try registerUpdateManager(&reg, &ctx);
    var methods = dispatcher.methods.iterator();
    while (methods.next()) |method|
        try testing.expectEqual(!std.mem.eql(u8, method.key_ptr.*, "machine.update.status"), method.value_ptr.keeps_turn);
}

test "fuzz queued updates: one runs at a time, and each runs or leaves" {
    try testing.fuzz({}, struct {
        fn check(_: void, smith: *testing.Smith) !void {
            var ctx = testCtx();
            defer ctx.deinit();
            var storage: [8]u8 = undefined;
            var log: std.ArrayList(u8) = .initBuffer(&storage);
            var futures: [storage.len]std.Io.Future(@typeInfo(@TypeOf(QueuedOperation.run)).@"fn".return_type.?) = undefined;
            var ran: usize = 0;
            {
                for (&futures) |*future| future.* = try testing.io.concurrent(QueuedOperation.run, .{.{ .ctx = &ctx, .name = "x", .log = &log }});
                for (&futures) |*future| {
                    const result = if (smith.value(bool)) future.cancel(testing.io) else future.await(testing.io);
                    if (result) ran += 1 else |err| try testing.expectEqual(error.Canceled, err);
                }
            }
            try testing.expectEqual(ran, log.items.len);
            try testing.expect(!ctx.busy.load(.acquire));
            try testing.expectEqual(null, ctx.waiting.first);
        }
    }.check, .{});
}

test "fuzz update operation admission retains the current busy owner" {
    try testing.fuzz({}, struct {
        fn check(_: void, smith: *testing.Smith) !void {
            const already_busy = smith.value(bool);
            var ctx = testCtx();
            defer ctx.deinit();
            ctx.busy.store(already_busy, .release);
            if (already_busy) {
                try testing.expectError(error.UpdateBusy, ctx.beginMutation());
            } else {
                try ctx.beginMutation();
            }
            try testing.expect(ctx.busy.load(.acquire));
        }
    }.check, .{});
}

// ---- fuzz ----

test "fuzz_status: arbitrary params never crash handleStatus, always payload" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var buf: [32]u8 = undefined;
            smith.bytesWithHash(&buf, 0);
            var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
            defer arena.deinit();
            const a = arena.allocator();
            var ctx: UpdateCtx = .{ .clock_io = std.testing.io, .gpa = a, .sources = &detected_sources, .bus = null, .io = null };
            defer ctx.deinit();
            const refresh = (buf[0] & 1) == 0;
            const params: std.json.Value = if (refresh) .{ .bool = true } else .null;
            const v = try handleStatus(@ptrCast(&ctx), params, a);
            try std.testing.expect(v.object.get("version_info") != null);
            try std.testing.expect(v.object.get("busy") != null);
        }
    }.run, .{});
}

test "fuzz_handlers: arbitrary name params never crash update/recover/rollback" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var buf: [24]u8 = undefined;
            smith.bytesWithHash(&buf, 0);
            var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
            defer arena.deinit();
            const a = arena.allocator();
            var ctx: UpdateCtx = .{ .clock_io = std.testing.io, .gpa = a, .sources = &detected_sources, .bus = null, .io = null };
            defer ctx.deinit();

            // Build a random-ish name from a safe alphabet.
            const alphabet = "abcklmnopr_";
            var name_buf: [24]u8 = undefined;
            var n: usize = 0;
            for (buf) |b| {
                name_buf[n] = alphabet[b % alphabet.len];
                n += 1;
            }
            const params = try a.print("{{\"name\":\"{s}\"}}", .{name_buf[0..n]});
            const pv = try objParams(a, params);

            // None of these may panic; they return either ok or a mapped error.
            _ = handleUpdateClient(@ptrCast(&ctx), pv, a) catch {};
            _ = handleRecover(@ptrCast(&ctx), pv, a) catch {};
            _ = handleRollback(@ptrCast(&ctx), pv, a) catch {};
            _ = handleRefresh(@ptrCast(&ctx), pv, a) catch {};
        }
    }.run, .{});
}

test "fuzz_handlers_update_full_system: never crash on update_moonraker/klipper/system/full" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var buf: [24]u8 = undefined;
            smith.bytesWithHash(&buf, 0);
            var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
            defer arena.deinit();
            const a = arena.allocator();
            var ctx: UpdateCtx = .{ .clock_io = std.testing.io, .gpa = a, .sources = &detected_sources, .bus = null, .io = null };
            defer ctx.deinit();

            _ = handleUpdateMoonraker(@ptrCast(&ctx), .null, a) catch {};
            _ = handleUpdateKlipper(@ptrCast(&ctx), .null, a) catch {};
            _ = handleUpdateSystem(@ptrCast(&ctx), .null, a) catch {};
            _ = handleFull(@ptrCast(&ctx), .null, a) catch {};
        }
    }.run, .{});
}

test "fuzz_buildGitStatus: arbitrary source fields never crash" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var buf: [64]u8 = undefined;
            smith.bytesWithHash(&buf, 0);
            var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
            defer arena.deinit();
            const a = arena.allocator();

            const alphabet = "abcdefghijklmnopqrstuvwxyz./_-";
            var name: [16]u8 = undefined;
            var owner: [16]u8 = undefined;
            var repo: [16]u8 = undefined;
            var rpath: [32]u8 = undefined;
            for (&name, 0..) |*c, i| c.* = alphabet[buf[i % 32] % alphabet.len];
            for (&owner, 0..) |*c, i| c.* = alphabet[buf[16 + i % 16] % alphabet.len];
            for (&repo, 0..) |*c, i| c.* = alphabet[buf[24 + i % 16] % alphabet.len];
            for (&rpath, 0..) |*c, i| c.* = alphabet[buf[32 + i % 32] % alphabet.len];

            const rpath_len = @as(usize, buf[48]) % rpath.len;
            const src: Source = .{
                .name = &name,
                .type = .git_repo,
                .owner = &owner,
                .repo_name = &repo,
                .branch = "main",
                .repo_path = rpath[0..rpath_len],
            };
            // io is always null → never runs real git; must not crash.
            _ = try buildGitStatus(null, a, src, null);
        }
    }.run, .{});
}

test "gitRefSafe rejects option-like and whitespace refs" {
    try testing.expect(!gitRefSafe(""));
    try testing.expect(!gitRefSafe("--upload-pack=touch pwned"));
    try testing.expect(!gitRefSafe("-c"));
    try testing.expect(!gitRefSafe("main branch"));
    try testing.expect(!gitRefSafe("a\tb"));
    try testing.expect(gitRefSafe("main"));
    try testing.expect(gitRefSafe("origin/1.4.2"));
    try testing.expect(gitRefSafe("HEAD"));
    // A ref containing `..`/`:`/`~`/`^` splits into rev ranges, rev:path,
    // or ancestor syntax. Refused even mid-string so `origin/<branch>`
    // prefixes stay inert.
    try testing.expect(!gitRefSafe("--"));
    try testing.expect(!gitRefSafe("main..evil"));
    try testing.expect(!gitRefSafe("main:evil"));
    try testing.expect(!gitRefSafe("origin/main..evil"));
    try testing.expect(!gitRefSafe("origin/main:evil"));
    try testing.expect(gitRefSafe("origin/dev/feature_x-1.2"));
}

test "gitOutput: returns null for empty repo_path" {
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const result = gitOutput(io, testing.allocator, "", &.{}, null);
    try testing.expect(result == null);
}

test "gitOutput: returns null for nonexistent path" {
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const result = gitOutput(io, testing.allocator, "/nonexistent/path/repo", &.{ "rev-parse", "HEAD" }, null);
    try testing.expect(result == null);
}

test "gitCheck: returns false for empty repo_path" {
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    try testing.expectEqual(false, gitCheck(io, testing.allocator, "", &.{ "rev-parse", "HEAD" }, null));
}

test "gitCheck: returns false for nonexistent path" {
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    try testing.expectEqual(false, gitCheck(io, testing.allocator, "/nonexistent/path/repo", &.{ "rev-parse", "HEAD" }, null));
}

test "git helpers pass a repo path with shell metacharacters as one argument" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const name = "re po 'q\"$(x);";
    try tmp.dir.createDirPath(testing.io, name);
    const path = try tmp.dir.realPathFileAlloc(testing.io, name, testing.allocator);
    defer testing.allocator.free(path);
    try testing.expect(gitCheck(testing.io, testing.allocator, path, &.{"init"}, null));
    const inside = gitOutput(testing.io, testing.allocator, path, &.{ "rev-parse", "--is-inside-work-tree" }, null) orelse return error.MissingGitOutput;
    defer testing.allocator.free(inside);
    try testing.expectEqualStrings("true", inside);
    // A NUL byte cannot reach argv: the spawn fails instead.
    try testing.expect(gitOutput(testing.io, testing.allocator, "/p\x00ath/null", &.{"status"}, null) == null);
    try testing.expect(!gitCheck(testing.io, testing.allocator, "/p\x00ath/null", &.{"status"}, null));
}

test "update failures send Moonraker's completion lines" {
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const Rec = struct {
        frames: std.ArrayList([]u8) = .empty,
        fn write(ctx: *anyopaque, bytes: []const u8) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            try self.frames.append(testing.allocator, try testing.allocator.dupe(u8, bytes));
        }
        fn deinit(self: *@This()) void {
            for (self.frames.items) |f| testing.allocator.free(f);
            self.frames.deinit(testing.allocator);
        }
        /// `params[0]` of frame `i` from the end, as (message, complete).
        fn line(self: *@This(), a: std.mem.Allocator, from_end: usize) !struct { []const u8, bool } {
            const frame = self.frames.items[self.frames.items.len - 1 - from_end];
            const v = try std.json.parseFromSliceLeaky(std.json.Value, a, frame, .{});
            const n = v.object.get("params").?.array.items[0].object;
            return .{ n.get("message").?.string, n.get("complete").?.bool };
        }
        fn failShell(_: *anyopaque, _: std.mem.Allocator, _: []const u8) anyerror!void {
            return error.ShellFailed;
        }
    };
    var rec: Rec = .{};
    defer rec.deinit();
    var core: @import("../server/core.zig").Core = .init();
    var conns = @import("../server/connections.zig").Connections.init(testing.allocator, &core);
    defer conns.deinit(io);
    conns.attachWriter(io, try conns.add(io, false), &rec, Rec.write);
    var bus = NotifyBus.init(&core, &conns);
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var repo = try TestRepo.init();
    defer repo.deinit();
    var sources = [_]Source{
        .{ .name = "system", .type = .system },
        .{ .name = "moonraker", .type = .git_repo, .repo_path = repo.path, .branch = "main" },
        .{ .name = "client", .type = .zip, .repo_path = repo.path },
    };
    var dummy: u8 = 0;
    var db = try @import("../store/sqlite_store.zig").SqliteStore.open(io, ":memory:");
    defer db.deinit();
    try storeRollback(db.dataStore(), a, "moonraker", .{ .commit = "missing", .branch = "main", .version = "v1.0-0-gabcdef12" });
    var ctx: UpdateCtx = .{ .clock_io = io, .gpa = testing.allocator, .sources = &sources, .store = db.dataStore(), .bus = &bus, .io = io, .shell = Rec.failShell, .shell_ctx = &dummy };
    defer ctx.deinit();

    try testing.expectError(error.ShellFailed, handleUpdateSystem(&ctx, .null, a));
    var l = try rec.line(a, 0);
    try testing.expectEqualStrings("Error updating system: ShellFailed", l[0]);
    try testing.expect(l[1]);

    // The line carries git's own message for a remote that cannot be fetched.
    try testing.expect(gitCheck(io, testing.allocator, repo.path, &.{ "remote", "set-url", "origin", "/nonexistent/origin" }, null));
    try testing.expectError(error.GitFailed, handleUpdateMoonraker(&ctx, .null, a));
    l = try rec.line(a, 0);
    try testing.expect(std.mem.startsWith(u8, l[0], "Error updating moonraker: "));
    try testing.expect(std.mem.find(u8, l[0], "/nonexistent/origin") != null);
    try testing.expect(l[1]);
    try testing.expect(!ctx.busy.load(.monotonic));

    try testing.expectError(error.GitFailed, handleRollback(&ctx, try objParams(a, "{\"name\":\"moonraker\"}"), a));
    l = try rec.line(a, 1);
    try testing.expectEqualStrings("Error Rolling Back moonraker", l[0]);
    try testing.expect(!l[1]);
    l = try rec.line(a, 0);
    try testing.expect(std.mem.find(u8, l[0], "missing") != null);
    try testing.expect(l[1]);

    try testing.expectError(error.GitDirectory, handleRollback(&ctx, try objParams(a, "{\"name\":\"client\"}"), a));
    l = try rec.line(a, 1);
    try testing.expectEqualStrings("Error Rolling Back client", l[0]);
    try testing.expect(!l[1]);
    l = try rec.line(a, 0);
    try testing.expectEqualStrings("GitDirectory", l[0]);
    try testing.expect(l[1]);

    const old = gitOutput(io, a, repo.path, &.{ "rev-parse", "HEAD" }, null).?;
    try testCommit(repo.path, "newer");
    try storeRollback(db.dataStore(), a, "moonraker", .{ .commit = old, .branch = "main", .version = "v1.0-0-gabcdef12" });
    sources[1].managed_services = &.{"klipper"};
    ctx.restart_service = Rec.failShell;
    ctx.service_ctx = &dummy;
    try testing.expectError(error.ShellFailed, handleRollback(&ctx, try objParams(a, "{\"name\":\"moonraker\"}"), a));
    l = try rec.line(a, 0);
    try testing.expectEqualStrings("ShellFailed", l[0]);
    try testing.expect(l[1]);
    try testing.expect(!ctx.busy.load(.acquire));
}

test "refresh with a name fetches only that source" {
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var first = try TestRepo.init();
    defer first.deinit();
    var second = try TestRepo.init();
    defer second.deinit();
    const sources = [_]Source{
        .{ .name = "first", .type = .git_repo, .repo_path = first.path, .branch = "main" },
        .{ .name = "second", .type = .git_repo, .repo_path = second.path, .branch = "main" },
    };
    var ctx: UpdateCtx = .{ .clock_io = io, .gpa = testing.allocator, .sources = &sources, .bus = null, .io = io };
    defer ctx.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    _ = try handleRefresh(&ctx, try objParams(a, "{\"name\":\"second\"}"), a);
    try testing.expect(gitCheck(io, testing.allocator, second.path, &.{ "show-ref", "--verify", "refs/remotes/origin/main" }, null));
    try testing.expect(!gitCheck(io, testing.allocator, first.path, &.{ "show-ref", "--verify", "refs/remotes/origin/main" }, null));
}

test "oversized status output keeps the repo detected and not pristine" {
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var repo = try TestRepo.init();
    defer repo.deinit();
    // Each untracked file is one porcelain line; enough of them pass the cap.
    var name_buf: [64]u8 = undefined;
    var i: usize = 0;
    while (i * 40 <= git_output_limit) : (i += 1) {
        const name = try std.mem.print(&name_buf, "untracked-file-with-a-long-name-{d:0>6}", .{i});
        try repo.tmp.dir.writeFile(io, .{ .sub_path = name, .data = "" });
    }
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const src: Source = .{ .name = "moonraker", .type = .git_repo, .repo_path = repo.path, .branch = "main" };
    const status = try buildGitStatus(io, arena.allocator(), src, null);
    // Untracked files are not dirty (git describe --dirty), but an unread
    // file list cannot prove the tree pristine.
    try testing.expect(status.object.get("repo_detected").?.bool);
    try testing.expect(!status.object.get("is_dirty").?.bool);
    try testing.expect(!status.object.get("pristine").?.bool);
}

// --- Fuzz tests for internal builders ---

test "fuzz buildSystemStatus: never panics, returns expected shape" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var buf: [16]u8 = undefined;
            smith.bytesWithHash(&buf, 0);
            var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
            defer arena.deinit();
            const a = arena.allocator();

            const alphabet = "abcdefghijklmnopqrstuvwxyz_-";
            var name_buf: [12]u8 = undefined;
            for (buf[0..@min(8, buf.len)], 0..) |b, i| {
                name_buf[i] = alphabet[b % alphabet.len];
            }
            const s: Source = .{ .name = name_buf[0..@max(1, buf[0] % 8)], .type = .system };

            const result = try buildSystemStatus(a, s);
            try testing.expectEqualStrings(s.name, result.object.get("name").?.string);
            try testing.expect(result.object.get("package_count") != null);
            try testing.expect(result.object.get("package_list") != null);
        }
    }.run, .{});
}

test "fuzz buildWebStatus: never panics, returns expected shape" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var buf: [32]u8 = undefined;
            smith.bytesWithHash(&buf, 0);
            var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
            defer arena.deinit();
            const a = arena.allocator();

            const alphabet = "abcdefghijklmnopqrstuvwxyz._-";
            var name_buf: [12]u8 = undefined;
            for (buf[0..@min(8, buf.len)], 0..) |b, i| {
                name_buf[i] = alphabet[b % alphabet.len];
            }
            const t: SourceType = if (buf[0] % 2 == 0) .web else .zip;
            const s: Source = .{
                .name = name_buf[0..@max(1, buf[0] % 8)],
                .type = t,
                .owner = "owner",
                .repo_name = "repo",
            };

            const result = try buildWebStatus(a, s);
            try testing.expect(result.object.get("name") != null);
            try testing.expect(result.object.get("version") != null);
            try testing.expect(result.object.get("remote_version") != null);
            try testing.expect(result.object.get("owner") != null);
            try testing.expect(result.object.get("repo_name") != null);
        }
    }.run, .{});
}

test "fuzz buildSourceStatus: dispatches correctly by source type" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            const source_type_val = smith.valueRangeLessThanWithHash(i64, 0, 4, 0);
            var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
            defer arena.deinit();
            const a = arena.allocator();

            const st: SourceType = @fromBackingInt(@intCast(@as(u2, @intCast(source_type_val))));
            const s: Source = switch (st) {
                .git_repo => .{ .name = "moonraker", .type = .git_repo, .owner = "Arksine", .repo_name = "moonraker" },
                .system => .{ .name = "system", .type = .system },
                .web => .{ .name = "client", .type = .web, .owner = "owner", .repo_name = "repo" },
                .zip => .{ .name = "client", .type = .zip, .owner = "owner", .repo_name = "repo" },
            };

            // io is null → git just returns "?" defaults safely
            const result = try buildSourceStatus(null, a, s, null);
            try testing.expect(result.object.get("name") != null);
        }
    }.run, .{});
}

test "fuzz buildStatusPayload: never panics with any source set" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var buf: [8]u8 = undefined;
            smith.bytesWithHash(&buf, 0);
            var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
            defer arena.deinit();
            const a = arena.allocator();

            // Use a varying subset of default sources
            const all = default_sources ++ detected_sources;
            const start: usize = buf[0] % all.len;
            const end: usize = @min(all.len, start + @as(usize, buf[1]) % 3 + 1);
            const sources: []const Source = all[start..end];

            var ctx = UpdateCtx{ .clock_io = std.testing.io, .gpa = a, .sources = sources, .bus = null, .io = null, .busy = .init(buf[2] % 2 == 0) };
            defer ctx.deinit();
            const payload = try buildStatusPayload(&ctx, a);

            try testing.expect(payload.object.get("version_info") != null);
            try testing.expect(payload.object.get("busy") != null);
            try testing.expect(payload.object.get("github_rate_limit") != null);
        }
    }.run, .{});
}

test "fuzz buildResponseNotification: never panics, correct shape" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var buf: [8]u8 = undefined;
            smith.bytesWithHash(&buf, 0);
            var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
            defer arena.deinit();
            const a = arena.allocator();

            const apps = [_][]const u8{ "moonraker", "klipper", "system", "client" };
            const msgs = [_][]const u8{ "Updating...", "Update complete", "Error" };
            const app = apps[buf[0] % apps.len];
            const msg = msgs[buf[1] % msgs.len];
            const proc_id = @as(i64, @intCast(buf[2]));
            const complete = buf[3] % 2 == 0;

            const n = try buildResponseNotification(a, app, proc_id, msg, complete);
            try testing.expectEqualStrings(app, n.object.get("application").?.string);
            try testing.expectEqualStrings(msg, n.object.get("message").?.string);
            try testing.expectEqual(proc_id, n.object.get("proc_id").?.integer);
            try testing.expectEqual(complete, n.object.get("complete").?.bool);
        }
    }.run, .{});
}

test "fuzz nextProcId: monotonic, never wraps" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            const n = smith.valueRangeLessThanWithHash(i64, 1, 100, 0);
            var ctx = testCtx();
            defer ctx.deinit();
            var last: i64 = nextProcId(&ctx) -| 1; // ~monotonic baseline
            for (0..@as(usize, @intCast(n))) |_| {
                const curr = nextProcId(&ctx);
                try testing.expect(curr > last);
                last = curr;
            }
        }
    }.run, .{});
}

test "nextProcId: fresh contexts replay identical ids (DST)" {
    // Per-context counter: each fresh context must start `proc_id` at 1 for
    // deterministic DST replays.
    var a = testCtx();
    defer a.deinit();
    var b = testCtx();
    defer b.deinit();
    // Burn ids on an unrelated context first: a global counter would shift b.
    for (0..5) |_| _ = nextProcId(&a);
    try testing.expectEqual(@as(u32, 1), nextProcId(&b));
    try testing.expectEqual(@as(u32, 2), nextProcId(&b));
    try testing.expectEqual(@as(u32, 6), nextProcId(&a));
}

test "tickAutoRefresh: disabled and out of window do not refresh" {
    var ctx = testCtx();
    defer ctx.deinit();
    ctx.io = null;
    try testing.expect(!ctx.tickAutoRefresh(2));

    ctx.auto_refresh = true;
    try testing.expect(ctx.tickAutoRefresh(23));
    try testing.expect(ctx.initial_refresh_done);

    ctx.last_auto_refresh_s = clock.wallSecondsInt(ctx.clock_io);
    try testing.expect(!ctx.tickAutoRefresh(2));

    ctx.last_auto_refresh_s = 0;
    try testing.expect(ctx.tickAutoRefresh(2));

    ctx.last_auto_refresh_s = 0;
    var dummy: u8 = 0;
    ctx.printing_check = testPrintingCheck;
    ctx.printing_ctx = &dummy;
    test_printing_flag = true;
    defer test_printing_flag = false;
    try testing.expect(!ctx.tickAutoRefresh(2));
    try testing.expect(!UpdateCtx.inRefreshWindow(0, 5, 12));
    try testing.expect(UpdateCtx.inRefreshWindow(0, 5, 0));
    try testing.expect(UpdateCtx.inRefreshWindow(22, 5, 23));
}

test "refresh hours follow local offsets and daylight saving without global TZ mutation" {
    const Case = struct { zone: []const u8, timestamp: []const u8, hour: []const u8 };
    for ([_]Case{
        .{ .zone = "UTC0", .timestamp = "0", .hour = "0\n" },
        .{ .zone = "UTC0", .timestamp = "-1", .hour = "23\n" },
        .{ .zone = "EST5EDT,M3.2.0/2,M11.1.0/2", .timestamp = "1705320000", .hour = "7\n" },
        .{ .zone = "EST5EDT,M3.2.0/2,M11.1.0/2", .timestamp = "1721044800", .hour = "8\n" },
        .{ .zone = "EST5EDT,M3.2.0/2,M11.1.0/2", .timestamp = "2541499200", .hour = "8\n" },
        .{ .zone = "NST3:30", .timestamp = "0", .hour = "20\n" },
    }) |case| {
        var environment = std.process.Environ.Map.init(testing.allocator);
        defer environment.deinit();
        try environment.put("TZ", case.zone);
        const result = try process.run(testing.allocator, testing.io, .{
            .argv = &.{ @import("build_options").local_time_probe, case.timestamp },
            .environ_map = &environment,
            .stdout_limit = .limited(32),
            .stderr_limit = .limited(256),
            .timeout = .{ .deadline = .fromNow(testing.io, .{ .raw = .fromSeconds(3), .clock = .awake }) },
        });
        defer testing.allocator.free(result.stdout);
        defer testing.allocator.free(result.stderr);
        try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, result.term);
        try testing.expectEqualStrings(case.hour, result.stdout);
    }
    const hour = try localHour(clock.wallSecondsInt(testing.io));
    try testing.expect(hour >= 0 and hour < 24);
}

test "fuzz local refresh hours stay within a day" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *testing.Smith) !void {
            const seconds = smith.valueRangeAtMost(i64, -2208988800, 4102444800);
            const hour = try localHour(seconds);
            try testing.expect(hour >= 0 and hour < 24);
        }
    }.run, .{});
}
