//! Inotify file observer. Started by `file_manager.zig`, which supplies a
//! `Host` (allocator, io, live roots/excludes/bus, symlink-safe directory
//! opens and the observed-change notification). This module deliberately
//! does not import the file manager: the manager owns `Resolved` path
//! safety and the notification payload, the observer owns watch state and
//! event coalescing. That keeps the dependency one-way (manager -> observer).
//! The synchronous drive methods (`init`/`queue`/`process`/...) are `pub`
//! because the integration tests live in `file_manager.zig` (they need a
//! `FileCtx` host and a full TestServer); shipped code uses `start`/`stop`.

const std = @import("std");
const file_roots = @import("file_roots.zig");
const notify = @import("../server/notify.zig");
pub const linux = std.os.linux; // re-exported for file_manager observer tests
const Io = std.Io;
const Dir = Io.Dir;

pub const Kind = enum { none, inotify };

pub const max_watches = 512;
pub const max_pending = 128;
pub const max_owned_path_bytes = 128 * 1024;
const read_buffer_bytes = 16 * 1024;
pub const bundle_ms = 250;
const move_ms = 1000;
// MASK_ADD keeps the events a directory shared by two roots already reports.
const watch_flags = linux.IN.CREATE | linux.IN.DELETE | linux.IN.MOVED_FROM | linux.IN.MOVED_TO |
    linux.IN.CLOSE_WRITE | linux.IN.ONLYDIR | linux.IN.MASK_ADD | linux.IN.DELETE_SELF | linux.IN.MOVE_SELF;

// Zig 0.17 has no Io watch operation; only watch setup uses the Linux adapter.
const Native = struct {
    fn open() !Io.File {
        const rc = linux.inotify_init1(linux.IN.CLOEXEC);
        if (linux.errno(rc) != .SUCCESS) return error.ObserverUnavailable;
        return .{ .handle = @intCast(rc), .flags = .{ .nonblocking = false } };
    }

    /// Log files stay open and grow while a printer idles, so read-only roots
    /// report a file when its writer closes it, not on every write.
    fn add(file: Io.File, dir: Dir, report_writes: bool) !i32 {
        var path_buffer: [64]u8 = undefined;
        const path = try std.mem.printSentinel(&path_buffer, "/proc/self/fd/{d}", .{dir.handle}, 0);
        const rc = linux.inotify_add_watch(file.handle, path, if (report_writes) watch_flags | linux.IN.MODIFY else watch_flags);
        if (linux.errno(rc) != .SUCCESS) return error.WatchFailed;
        return @intCast(rc);
    }

    fn remove(file: Io.File, wd: i32) !void {
        switch (linux.errno(linux.inotify_rm_watch(file.handle, wd))) {
            .SUCCESS, .INVAL => {}, // The kernel removes deleted directories first.
            else => return error.WatchFailed,
        }
    }
};

pub const Action = enum {
    create_file,
    modify_file,
    delete_file,
    create_dir,
    delete_dir,
    move_file,
    move_dir,
    from_file,
    from_dir,
};
const Watch = struct { wd: i32, root: usize, path: []const u8 };
const Source = struct { root: usize, path: []const u8 };
const Pending = struct {
    action: Action,
    root: usize,
    path: []const u8,
    source: ?Source = null,
    deadline: ?i64,
    cookie: u32 = 0,
    created: bool = false,
    writing: bool = false,
};

pub const Event = struct {
    wd: i32,
    mask: u32,
    cookie: u32,
    name: []const u8,

    pub fn take(input: *[]const u8) !?Event {
        if (input.len == 0) return null;
        if (input.len < @sizeOf(linux.inotify_event)) return error.InvalidEvent;
        // Kernel inotify records are native-endian but unaligned inside the
        // read buffer (header+name length varies); decode fields explicitly
        // instead of bytesToValue, which requires natural alignment and
        // traps on strict-alignment targets (ARM/MIPS without fixups).
        const header_bytes = input.*[0..@sizeOf(linux.inotify_event)];
        const header: linux.inotify_event = .{
            .wd = @bitCast(std.mem.readInt(u32, header_bytes[0..4], .native)),
            .mask = std.mem.readInt(u32, header_bytes[4..8], .native),
            .cookie = std.mem.readInt(u32, header_bytes[8..12], .native),
            .len = std.mem.readInt(u32, header_bytes[12..16], .native),
        };
        comptime std.debug.assert(@sizeOf(linux.inotify_event) == 16);
        const rest = input.*[@sizeOf(linux.inotify_event)..];
        if (header.len > rest.len) return error.InvalidEvent;
        const padded = rest[0..header.len];
        const name = if (padded.len == 0) "" else padded[0 .. std.mem.findScalar(u8, padded, 0) orelse return error.InvalidEvent];
        if (name.len > 255 or std.mem.findScalar(u8, name, '/') != null) return error.InvalidEvent;
        input.* = rest[header.len..];
        return .{ .wd = header.wd, .mask = header.mask, .cookie = header.cookie, .name = name };
    }
};

/// Services the observer needs from its host (the file manager). Roots,
/// excludes and the bus are read through callbacks so live replacement of
/// the root slice (registered Klippy roots) stays visible; `gpa`/`io`
/// never change for a started observer. Stored by value in the observer;
/// `ctx` borrows the host object, which outlives the observer.
pub const Host = struct {
    ctx: *anyopaque,
    gpa: std.mem.Allocator,
    io: ?std.Io,
    root_count: *const fn (*anyopaque) usize,
    root_at: *const fn (*anyopaque, usize) file_roots.Root,
    excludes: *const fn (*anyopaque) []const []const u8,
    bus: *const fn (*anyopaque) ?*notify.NotifyBus,
    notify_observed: *const fn (*anyopaque, []const u8, file_roots.Root, []const u8, ?file_roots.SourceItem) anyerror!void,
    open_directory: *const fn (*anyopaque, file_roots.Root, []const u8, std.Io, std.mem.Allocator) anyerror!std.Io.Dir,
    leaf_is_symlink: *const fn (*anyopaque, file_roots.Root, []const u8, std.Io, std.mem.Allocator) bool,
};

pub const Observer = struct {
    host: Host,
    io: Io,
    file: Io.File,
    future: ?Io.Future(void) = null,
    active: std.atomic.Value(bool) = .init(false),
    watches: [max_watches]Watch = undefined,
    watch_count: usize = 0,
    /// Roots skipped because adding their subtree hit `max_watches`. Guarded by
    /// Core once the worker starts; file_manager still emits API events for them.
    unwatched: std.bit_set.Static(max_tracked_roots) = .empty,
    /// Set if any root with index >= `max_tracked_roots` hit `max_watches`.
    unwatched_overflow: bool = false,
    pending: [max_pending]Pending = undefined,
    pending_count: usize = 0,
    path_bytes: usize = 0,

    const max_tracked_roots = 64;

    pub fn watchesRoot(self: *const Observer, root_index: usize) bool {
        if (!self.active.load(.acquire)) return false;
        if (root_index >= max_tracked_roots) return !self.unwatched_overflow;
        return !self.unwatched.isSet(root_index);
    }

    fn markUnwatched(self: *Observer, index: usize) void {
        if (index < max_tracked_roots) {
            self.unwatched.set(index);
        } else {
            self.unwatched_overflow = true;
        }
    }

    pub fn start(host: Host) !*Observer {
        const self = try host.gpa.create(Observer);
        errdefer host.gpa.destroy(self);
        try self.init(host);
        errdefer self.deinit();
        self.active.store(true, .release);
        self.future = try self.io.concurrent(run, .{self});
        return self;
    }

    pub fn stop(self: *Observer) void {
        self.active.store(false, .release);
        // `cancel` joins: the worker must not touch `self` (watches, pending,
        // file) after we free it below. The worker may be parked acquiring
        // Core; callers must not hold Core here (App.deinit does not).
        if (self.future) |*future| future.cancel(self.io);
        self.future = null;
        const alloc = self.host.gpa;
        self.deinit();
        alloc.destroy(self);
    }

    /// Creates watches without starting the worker; used by file_manager
    /// tests that drive the observer synchronously.
    pub fn init(self: *Observer, host: Host) !void {
        const io = host.io orelse return error.NotReady;
        self.* = .{ .host = host, .io = io, .file = try Native.open() };
        errdefer self.deinit();
        var watched_any = false;
        for (0..host.root_count(host.ctx)) |index| {
            const before = self.watch_count;
            self.scan(index, "") catch |err| switch (err) {
                error.ObserverWatchLimit => {
                    // Drop partial watches for this root so it falls back to API
                    // notifications instead of silently missing subdirectories.
                    self.removeTree(index, "") catch {};
                    self.markUnwatched(index);
                    std.log.warn("file observer skipped root {d} ({s}): watch limit reached; API changes are still reported", .{ index, host.root_at(host.ctx, index).name });
                    continue;
                },
                else => return err,
            };
            if (self.watch_count > before) watched_any = true;
        }
        if (!watched_any and (self.unwatched.count() != 0 or self.unwatched_overflow)) return error.ObserverWatchLimit;
    }

    /// Registered roots change under Core, which also guards worker processing.
    pub fn updateRoot(self: *Observer, root: usize) !void {
        try self.removeTree(root, "");
        if (root < max_tracked_roots) self.unwatched.unset(root);
        var index: usize = 0;
        while (index < self.pending_count) {
            if (self.pending[index].root == root) {
                self.freePending(self.takePending(index));
            } else index += 1;
        }
        self.scan(root, "") catch |err| switch (err) {
            error.ObserverWatchLimit => {
                self.removeTree(root, "") catch {};
                self.markUnwatched(root);
                std.log.warn("file observer skipped root {d} ({s}): watch limit reached; API changes are still reported", .{ root, self.host.root_at(self.host.ctx, root).name });
            },
            else => return err,
        };
        try self.host.notify_observed(self.host.ctx, "root_update", self.host.root_at(self.host.ctx, root), "", null);
    }

    pub fn deinit(self: *Observer) void {
        self.file.close(self.io);
        for (self.watches[0..self.watch_count]) |watch| self.freePath(watch.path);
        for (self.pending[0..self.pending_count]) |pending| self.freePending(pending);
    }

    pub fn ownPath(self: *Observer, path: []const u8) ![]const u8 {
        if (path.len > Dir.max_path_bytes or path.len > max_owned_path_bytes - self.path_bytes) return error.ObserverPathLimit;
        const owned = try self.host.gpa.dupe(u8, path);
        self.path_bytes += path.len;
        return owned;
    }

    pub fn freePath(self: *Observer, path: []const u8) void {
        self.path_bytes -= path.len;
        self.host.gpa.free(path);
    }

    pub fn freePending(self: *Observer, pending: Pending) void {
        self.freePath(pending.path);
        if (pending.source) |source| self.freePath(source.path);
    }

    fn excluded(self: *Observer, root: usize, path: []const u8) bool {
        var parts = std.mem.splitScalar(u8, path, '/');
        while (parts.next()) |part| if (std.mem.eql(u8, part, ".thumbs") or std.mem.eql(u8, part, ".git")) return true;
        return file_roots.pathExcluded(self.host.excludes(self.host.ctx), self.host.root_at(self.host.ctx, root).name, path);
    }

    pub fn add(self: *Observer, root: usize, path: []const u8) !bool {
        if (self.excluded(root, path)) return false;
        const dir = self.host.open_directory(self.host.ctx, self.host.root_at(self.host.ctx, root), path, self.io, self.host.gpa) catch |err| switch (err) {
            error.NotFound, error.FileNotFound, error.NotDir, error.Forbidden => return false,
            else => return err,
        };
        defer dir.close(self.io);
        if (self.watch_count == max_watches) return error.ObserverWatchLimit;
        const owned = try self.ownPath(path);
        errdefer self.freePath(owned);
        const wd = try Native.add(self.file, dir, self.host.root_at(self.host.ctx, root).full_access);
        // Inode aliases share one watch and report its first registered path.
        for (self.watches[0..self.watch_count]) |watch| if (watch.wd == wd) {
            self.freePath(owned);
            return false;
        };
        self.watches[self.watch_count] = .{ .wd = wd, .root = root, .path = owned };
        self.watch_count += 1;
        return true;
    }

    fn scan(self: *Observer, root: usize, path: []const u8) !void {
        const start_index = self.watch_count;
        if (!try self.add(root, path)) return;
        var index = start_index;
        while (index < self.watch_count) : (index += 1) {
            const watch = self.watches[index];
            const dir = self.host.open_directory(self.host.ctx, self.host.root_at(self.host.ctx, watch.root), watch.path, self.io, self.host.gpa) catch |err| switch (err) {
                error.NotFound, error.FileNotFound, error.NotDir, error.Forbidden => continue,
                else => return err,
            };
            defer dir.close(self.io);
            var it = dir.iterate();
            while (try it.next(self.io)) |entry| {
                if (entry.kind != .directory and entry.kind != .sym_link and entry.kind != .unknown) continue;
                if (!std.unicode.utf8ValidateSlice(entry.name)) continue;
                var buffer: [Dir.max_path_bytes]u8 = undefined;
                const child = try joinPath(&buffer, watch.path, entry.name);
                _ = try self.add(watch.root, child);
            }
        }
    }

    pub fn removeTree(self: *Observer, root: usize, sub_path: []const u8) !void {
        var path_buffer: [Dir.max_path_bytes]u8 = undefined;
        const path = try std.mem.print(&path_buffer, "{s}", .{sub_path});
        var index: usize = 0;
        while (index < self.watch_count) {
            const watch = self.watches[index];
            if (watch.root != root or !inside(path, watch.path)) {
                index += 1;
                continue;
            }
            try Native.remove(self.file, watch.wd);
            self.freePath(watch.path);
            self.watch_count -= 1;
            self.watches[index] = self.watches[self.watch_count];
        }
    }

    pub fn takePending(self: *Observer, index: usize) Pending {
        const item = self.pending[index];
        self.pending_count -= 1;
        self.pending[index] = self.pending[self.pending_count];
        return item;
    }

    fn findPending(self: *Observer, root: usize, path: []const u8) ?usize {
        for (self.pending[0..self.pending_count], 0..) |pending, index| {
            if (pending.root == root and std.mem.eql(u8, pending.path, path)) return index;
        }
        return null;
    }

    fn dropChildren(self: *Observer, root: usize, path: []const u8) void {
        var index: usize = 0;
        while (index < self.pending_count) {
            const pending = self.pending[index];
            if (pending.root == root and !std.mem.eql(u8, pending.path, path) and inside(path, pending.path)) {
                self.freePending(self.takePending(index));
            } else index += 1;
        }
    }

    pub fn queue(self: *Observer, action: Action, root: usize, path: []const u8, ready: bool, source: ?Source) !void {
        const deadline = now(self.io) + bundle_ms;
        for (self.pending[0..self.pending_count]) |*pending| {
            if ((pending.action == .create_dir or pending.action == .delete_dir) and pending.root == root and
                !std.mem.eql(u8, path, pending.path) and inside(pending.path, path))
            {
                pending.deadline = if (ready) deadline else null;
                if (pending.action == .delete_dir) return;
            }
        }
        if (action == .delete_dir) self.dropChildren(root, path);
        if (self.findPending(root, path)) |index| {
            const existing = &self.pending[index];
            if ((action == .delete_file and existing.action == .create_file) or
                (action == .delete_dir and existing.action == .create_dir))
            {
                self.freePending(self.takePending(index));
                return;
            }
            if (action == .modify_file and (existing.action == .create_file or existing.action == .move_file)) {
                existing.deadline = if (ready) deadline else null;
                existing.writing = !ready;
                return;
            }
            self.freePending(self.takePending(index));
        }
        if (self.pending_count == max_pending) return error.ObserverPendingLimit;
        const owned = try self.ownPath(path);
        errdefer self.freePath(owned);
        const owned_source: ?Source = if (source) |src| .{ .root = src.root, .path = try self.ownPath(src.path) } else null;
        self.pending[self.pending_count] = .{
            .action = action,
            .root = root,
            .path = owned,
            .source = owned_source,
            .deadline = if (ready) deadline else null,
            .writing = !ready,
        };
        self.pending_count += 1;
    }

    pub fn movedFrom(self: *Observer, root: usize, path: []const u8, cookie: u32, is_dir: bool) !void {
        const previous: ?Pending = if (self.findPending(root, path)) |index| self.takePending(index) else null;
        defer if (previous) |item| self.freePending(item);
        if (is_dir) {
            try self.removeTree(root, path);
            self.dropChildren(root, path);
        }
        try self.queue(if (is_dir) .from_dir else .from_file, root, path, true, if (previous) |item| item.source else null);
        if (self.findPending(root, path)) |index| {
            const pending = &self.pending[index];
            pending.cookie = cookie;
            pending.created = if (previous) |item| item.action == .create_file or item.action == .create_dir else false;
            pending.writing = if (previous) |item| item.writing else false;
            pending.deadline = now(self.io) + move_ms;
        }
    }

    pub fn movedTo(self: *Observer, root: usize, path: []const u8, cookie: u32, is_dir: bool) !void {
        if (is_dir) try self.scan(root, path);
        for (self.pending[0..self.pending_count], 0..) |pending, index| {
            if (cookie == 0 or pending.cookie != cookie) continue;
            const source = self.takePending(index);
            defer self.freePending(source);
            try self.queue(if (source.created)
                (if (is_dir) .create_dir else .create_file)
            else
                (if (is_dir) .move_dir else .move_file), root, path, !source.writing, if (source.created) null else source.source orelse .{ .root = source.root, .path = source.path });
            return;
        }
        try self.queue(if (is_dir) .create_dir else .create_file, root, path, true, null);
    }

    pub fn process(self: *Observer, event: Event) !void {
        if (event.mask & linux.IN.Q_OVERFLOW != 0) return error.ObserverOverflow;
        const watch = for (self.watches[0..self.watch_count]) |watch| {
            if (watch.wd == event.wd) break watch;
        } else return;
        if (event.mask & linux.IN.IGNORED != 0) {
            try self.removeTree(watch.root, watch.path);
            return;
        }
        if (event.name.len == 0) {
            if (watch.path.len == 0 and event.mask & (linux.IN.DELETE_SELF | linux.IN.MOVE_SELF | linux.IN.UNMOUNT) != 0) {
                // Root replaced/deleted externally: rebuild its watch tree
                // (updateRoot is the sibling path for registered-root changes).
                try self.updateRoot(watch.root);
                return;
            }
            return;
        }
        if (!std.unicode.utf8ValidateSlice(event.name) or std.mem.eql(u8, event.name, ".") or std.mem.eql(u8, event.name, "..")) return;
        var buffer: [Dir.max_path_bytes]u8 = undefined;
        const path = try joinPath(&buffer, watch.path, event.name);
        if (self.excluded(watch.root, path)) return;
        const is_dir = event.mask & linux.IN.ISDIR != 0;
        if (event.mask & linux.IN.MOVED_FROM != 0) {
            try self.movedFrom(watch.root, path, event.cookie, is_dir);
        } else if (event.mask & linux.IN.MOVED_TO != 0) {
            try self.movedTo(watch.root, path, event.cookie, is_dir);
        } else if (event.mask & linux.IN.CREATE != 0) {
            if (is_dir) try self.scan(watch.root, path);
            const linked = self.host.leaf_is_symlink(self.host.ctx, self.host.root_at(self.host.ctx, watch.root), path, self.io, self.host.gpa);
            if (linked) try self.scan(watch.root, path);
            try self.queue(if (is_dir) .create_dir else .create_file, watch.root, path, is_dir or linked, null);
        } else if (event.mask & linux.IN.DELETE != 0) {
            if (is_dir) try self.removeTree(watch.root, path);
            try self.queue(if (is_dir) .delete_dir else .delete_file, watch.root, path, true, null);
        } else if (!is_dir and event.mask & linux.IN.MODIFY != 0) {
            try self.queue(.modify_file, watch.root, path, false, null);
        } else if (!is_dir and event.mask & linux.IN.CLOSE_WRITE != 0) {
            if (self.findPending(watch.root, path) != null or !self.host.root_at(self.host.ctx, watch.root).full_access)
                try self.queue(.modify_file, watch.root, path, true, null);
        }
    }

    pub fn flush(self: *Observer) !void {
        const current = now(self.io);
        var index: usize = 0;
        while (index < self.pending_count) {
            const deadline = self.pending[index].deadline orelse {
                index += 1;
                continue;
            };
            if (deadline > current) {
                index += 1;
                continue;
            }
            const candidate = &self.pending[index];
            if (candidate.action == .create_dir) {
                const writing = for (self.pending[0..self.pending_count]) |child| {
                    if (child.root == candidate.root and child.writing and child.cookie == 0 and inside(candidate.path, child.path)) break true;
                } else false;
                if (writing) {
                    // Re-arm instead of clearing: a writer that never closes
                    // (crashed/slow upload) must not park this entry forever.
                    // The child still flushes on its own deadline; the dir
                    // gets a fresh bundle window once it is gone.
                    candidate.deadline = current + bundle_ms;
                    index += 1;
                    continue;
                }
            }
            const pending = self.takePending(index);
            defer self.freePending(pending);
            if (pending.action == .create_dir) self.dropChildren(pending.root, pending.path);
            const action: Action = switch (pending.action) {
                .from_file => .delete_file,
                .from_dir => .delete_dir,
                else => pending.action,
            };
            // Unmaterialized atomic files never become public entries.
            if (pending.created and pending.cookie != 0) continue;
            const from = pending.action == .from_file or pending.action == .from_dir;
            const target: Source = if (from) (pending.source orelse .{ .root = pending.root, .path = pending.path }) else .{ .root = pending.root, .path = pending.path };
            const source: ?file_roots.SourceItem = if (!from and pending.source != null) .{ .root = self.host.root_at(self.host.ctx, pending.source.?.root), .rel = pending.source.?.path } else null;
            try self.host.notify_observed(self.host.ctx, @tagName(action), self.host.root_at(self.host.ctx, target.root), target.path, source);
        }
    }

    pub fn timeout(self: *Observer) Io.Timeout {
        var nearest: ?i64 = null;
        for (self.pending[0..self.pending_count]) |pending| if (pending.deadline) |deadline| {
            nearest = @min(nearest orelse deadline, deadline);
        };
        const deadline = nearest orelse return .none;
        return .{ .deadline = .{ .raw = .fromNanoseconds(@as(i96, deadline) * std.time.ns_per_ms), .clock = .awake } };
    }

    /// One batch failed. A malformed record drops only that batch. After any
    /// other error events are lost and pending changes may wait for a close
    /// that was already read, so rebuild every watch tree and have clients
    /// refresh the roots. Directory walks run off Core so recovery never
    /// freezes Klippy status fan-out or other clients.
    fn recoverBatch(self: *Observer, err: anyerror) void {
        if (err == error.Canceled) return;
        if (err == error.InvalidEvent) return std.log.warn("file observer batch dropped: {s}", .{@errorName(err)});
        std.log.warn("file observer lost events ({s}); rebuilding watches", .{@errorName(err)});
        if (self.host.bus(self.host.ctx)) |bus| {
            self.rescanAllOffCore(bus);
        } else {
            self.rescanAll();
        }
    }

    /// Collect directory paths for `root` without touching `self.watches` or
    /// holding Core. Tracks canonical paths so symlink cycles cannot hit
    /// `max_watches`, skips excluded subtrees before counting, and checks
    /// `.sym_link`/`.unknown` entries are real directories.
    fn collectRootPaths(self: *Observer, alloc: std.mem.Allocator, root: file_roots.Root, excludes: []const []const u8) !?[]const []const u8 {
        var paths: std.ArrayList([]const u8) = .empty;
        errdefer paths.deinit(alloc);
        var visited: std.StringHashMapUnmanaged(void) = .empty;
        defer visited.deinit(alloc);
        try paths.append(alloc, "");
        var index: usize = 0;
        while (index < paths.items.len) : (index += 1) {
            if (!self.active.load(.acquire)) return null;
            const current = paths.items[index];
            if (pathSkipped(excludes, root.name, current)) continue;
            var iter_arena = std.heap.ArenaAllocator.init(self.host.gpa);
            defer iter_arena.deinit();
            const ia = iter_arena.allocator();
            const dir = self.host.open_directory(self.host.ctx, root, current, self.io, ia) catch |err| switch (err) {
                error.NotFound, error.FileNotFound, error.NotDir, error.Forbidden => continue,
                else => return err,
            };
            defer dir.close(self.io);
            if (index == 0) {
                var root_buf: [Dir.max_path_bytes]u8 = undefined;
                const root_real = dir.realPath(self.io, &root_buf) catch continue;
                try visited.put(alloc, try alloc.dupe(u8, root_buf[0..root_real]), {});
            }
            var it = dir.iterate();
            while (try it.next(self.io)) |entry| {
                if (entry.kind != .directory and entry.kind != .sym_link and entry.kind != .unknown) continue;
                if (!std.unicode.utf8ValidateSlice(entry.name)) continue;
                var buffer: [Dir.max_path_bytes]u8 = undefined;
                const child = try joinPath(&buffer, current, entry.name);
                if (pathSkipped(excludes, root.name, child)) continue;
                // Verify candidate is a real in-root directory not already visited
                // (prevents symlink cycles and non-directory links from hitting max_watches).
                var child_arena = std.heap.ArenaAllocator.init(self.host.gpa);
                defer child_arena.deinit();
                const child_dir = self.host.open_directory(self.host.ctx, root, child, self.io, child_arena.allocator()) catch |err| switch (err) {
                    error.NotFound, error.FileNotFound, error.NotDir, error.Forbidden => continue,
                    else => return err,
                };
                defer child_dir.close(self.io);
                var real_buf: [Dir.max_path_bytes]u8 = undefined;
                const real_len = child_dir.realPath(self.io, &real_buf) catch continue;
                const real = real_buf[0..real_len];
                if (visited.contains(real)) continue;
                if (paths.items.len >= max_watches) return error.ObserverWatchLimit;
                try visited.put(alloc, try alloc.dupe(u8, real), {});
                try paths.append(alloc, try alloc.dupe(u8, child));
            }
        }
        return try paths.toOwnedSlice(alloc);
    }

    fn pathSkipped(excludes: []const []const u8, root_name: []const u8, path: []const u8) bool {
        var parts = std.mem.splitScalar(u8, path, '/');
        while (parts.next()) |part| if (std.mem.eql(u8, part, ".thumbs") or std.mem.eql(u8, part, ".git")) return true;
        return file_roots.pathExcluded(excludes, root_name, path);
    }

    fn applyRootPaths(self: *Observer, index: usize, expected_path: []const u8, paths: ?[]const []const u8, overflowed: bool) void {
        if (!self.active.load(.acquire)) return;
        if (index >= self.host.root_count(self.host.ctx)) return;
        const root = self.host.root_at(self.host.ctx, index);
        if (!std.mem.eql(u8, root.path, expected_path)) return;
        self.removeTree(index, "") catch |err| {
            self.active.store(false, .release);
            std.log.warn("file observer stopped, only API changes are reported: rescan of root {d} failed: {s}", .{ index, @errorName(err) });
            return;
        };
        if (index < max_tracked_roots) self.unwatched.unset(index);
        var p: usize = 0;
        while (p < self.pending_count) {
            if (self.pending[p].root == index) {
                self.freePending(self.takePending(p));
            } else p += 1;
        }
        if (overflowed) {
            self.markUnwatched(index);
            std.log.warn("file observer skipped root {d} ({s}): watch limit reached; API changes are still reported", .{ index, root.name });
        } else if (paths) |list| {
            for (list) |rel| {
                _ = self.add(index, rel) catch |err| switch (err) {
                    error.ObserverWatchLimit => {
                        self.removeTree(index, "") catch {};
                        self.markUnwatched(index);
                        std.log.warn("file observer skipped root {d} ({s}): watch limit reached; API changes are still reported", .{ index, root.name });
                        break;
                    },
                    else => {
                        self.active.store(false, .release);
                        std.log.warn("file observer stopped, only API changes are reported: rescan of root {d} failed: {s}", .{ index, @errorName(err) });
                        return;
                    },
                };
            }
        }
        self.host.notify_observed(self.host.ctx, "root_update", root, "", null) catch |err| {
            self.active.store(false, .release);
            std.log.warn("file observer stopped, only API changes are reported: root_update for root {d} failed: {s}", .{ index, @errorName(err) });
        };
    }

    fn rescanAllOffCore(self: *Observer, bus: *notify.NotifyBus) void {
        var arena = std.heap.ArenaAllocator.init(self.host.gpa);
        defer arena.deinit();
        const alloc = arena.allocator();
        const count, const excludes = blk: {
            bus.core.lock(self.io);
            defer bus.core.unlock(self.io);
            const raw_excludes = self.host.excludes(self.host.ctx);
            const copied = alloc.alloc([]const u8, raw_excludes.len) catch return;
            for (raw_excludes, copied) |src, *dst| dst.* = alloc.dupe(u8, src) catch return;
            break :blk .{ self.host.root_count(self.host.ctx), copied };
        };
        for (0..count) |index| {
            if (!self.active.load(.acquire)) return;
            const root = blk: {
                bus.core.lock(self.io);
                defer bus.core.unlock(self.io);
                if (index >= self.host.root_count(self.host.ctx)) return;
                const live = self.host.root_at(self.host.ctx, index);
                break :blk file_roots.Root{
                    .name = alloc.dupe(u8, live.name) catch return,
                    .path = alloc.dupe(u8, live.path) catch return,
                    .full_access = live.full_access,
                };
            };
            var overflowed = false;
            const paths = self.collectRootPaths(alloc, root, excludes) catch |err| switch (err) {
                error.ObserverWatchLimit => blk: {
                    overflowed = true;
                    break :blk null;
                },
                else => {
                    bus.core.lock(self.io);
                    self.active.store(false, .release);
                    bus.core.unlock(self.io);
                    std.log.warn("file observer stopped, only API changes are reported: rescan of root {d} failed: {s}", .{ index, @errorName(err) });
                    return;
                },
            };
            if (!overflowed and paths == null) return;
            bus.core.run(self.io, Observer.applyRootPaths, .{ self, index, root.path, paths, overflowed });
        }
        bus.core.lock(self.io);
        defer bus.core.unlock(self.io);
        if (self.watch_count == 0 and (self.unwatched.count() != 0 or self.unwatched_overflow)) {
            self.active.store(false, .release);
        }
    }

    /// An active observer replaces the API's own notifications, so incomplete
    /// watches must not stay active.
    fn rescanAll(self: *Observer) void {
        for (0..self.host.root_count(self.host.ctx)) |index| {
            self.updateRoot(index) catch |err| {
                self.active.store(false, .release);
                std.log.warn("file observer stopped, only API changes are reported: rescan of root {d} failed: {s}", .{ index, @errorName(err) });
                return;
            };
        }
        if (self.watch_count == 0 and (self.unwatched.count() != 0 or self.unwatched_overflow)) {
            self.active.store(false, .release);
        }
    }

    fn loop(self: *Observer) !void {
        var buffer: [read_buffer_bytes]u8 = undefined;
        while (self.active.load(.acquire)) {
            const deadline = if (self.host.bus(self.host.ctx)) |bus| bus.core.run(self.io, Observer.timeout, .{self}) else self.timeout();
            const result = self.io.operateTimeout(.{ .file_read_streaming = .{ .file = self.file, .data = &.{&buffer} } }, deadline) catch |err| switch (err) {
                error.Timeout => {
                    self.consume(&.{}) catch |batch_err| self.recoverBatch(batch_err);
                    continue;
                },
                else => return err,
            };
            const count = try result.file_read_streaming;
            self.consume(buffer[0..count]) catch |err| {
                if (err == error.Canceled) return err;
                self.recoverBatch(err);
            };
        }
    }

    pub fn consume(self: *Observer, bytes: []const u8) !void {
        if (self.host.bus(self.host.ctx)) |bus| bus.core.lock(self.io);
        defer if (self.host.bus(self.host.ctx)) |bus| bus.core.unlock(self.io);
        if (!self.active.load(.acquire)) return;
        var input = bytes;
        while (try Event.take(&input)) |event| try self.process(event);
        try self.flush();
    }

    fn run(self: *Observer) void {
        defer self.active.store(false, .release);
        self.loop() catch |err| {
            if (err != error.Canceled) std.log.warn("file observer stopped: {}", .{err});
        };
    }
};

pub fn now(io: Io) i64 {
    return Io.Clock.awake.now(io).toMilliseconds();
}

fn inside(parent: []const u8, path: []const u8) bool {
    return parent.len == 0 or std.mem.eql(u8, parent, path) or
        (path.len > parent.len and std.mem.startsWith(u8, path, parent) and path[parent.len] == std.Io.Dir.path.sep);
}

fn joinPath(buffer: []u8, parent: []const u8, name: []const u8) ![]const u8 {
    if (parent.len == 0) return std.mem.print(buffer, "{s}", .{name});
    if (parent[parent.len - 1] == std.Io.Dir.path.sep) return std.mem.print(buffer, "{s}{s}", .{ parent, name });
    return std.mem.print(buffer, "{s}{c}{s}", .{ parent, std.Io.Dir.path.sep, name });
}

test "file observer: event decoder rejects truncated names and headers" {
    const testing = std.testing;
    var input: []const u8 = &.{};
    try testing.expect(try Event.take(&input) == null);
    input = "a";
    try testing.expectError(error.InvalidEvent, Event.take(&input));
    var header: linux.inotify_event = .{ .wd = 2, .mask = linux.IN.CREATE, .cookie = 7, .len = 4 };
    var bytes: [20]u8 = undefined;
    @memcpy(bytes[0..16], std.mem.asBytes(&header));
    @memcpy(bytes[16..], "abc\x00");
    input = &bytes;
    const event = (try Event.take(&input)).?;
    try testing.expectEqualStrings("abc", event.name);
    try testing.expectEqual(@as(u32, 7), event.cookie);
    try testing.expectEqual(@as(usize, 0), input.len);
    bytes[19] = 'd';
    input = &bytes;
    try testing.expectError(error.InvalidEvent, Event.take(&input));
    header.len = 5;
    @memcpy(bytes[0..16], std.mem.asBytes(&header));
    input = &bytes;
    try testing.expectError(error.InvalidEvent, Event.take(&input));
    try testing.expect(inside("dir", "dir/a"));
    try testing.expect(!inside("dir", "directory/a"));
}

// Structure-aware harness colocated with the decoder it covers: half the
// iterations build a well-formed inotify record (optionally lying about its
// length/name) so `Event.take` success paths and invariants are reached,
// not only rejection of random bytes. Names/masks are filesystem-derived
// (untrusted uploads choose them), so a crash here is remotely reachable.
test "fuzz file observer event decoding never crashes and stays bounded" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) !void {
            const testing = std.testing;
            var bytes: [512]u8 = undefined;
            const len = smith.valueRangeAtMostWithHash(u16, 0, bytes.len, 0);
            smith.bytesWithHash(bytes[0..len], 1);
            if (smith.value(bool) and len >= @sizeOf(linux.inotify_event)) {
                std.mem.writeInt(u32, bytes[0..4], 1, .native);
                const name_len: u16 = @intCast(@min(len - @sizeOf(linux.inotify_event), 64));
                std.mem.writeInt(u32, bytes[12..16], name_len, .native);
                if (name_len > 0) {
                    bytes[@sizeOf(linux.inotify_event) + name_len - 1] = 0;
                    std.mem.replaceScalar(u8, bytes[@sizeOf(linux.inotify_event) .. @sizeOf(linux.inotify_event) + name_len - 1], '/', '_');
                }
            }
            var input: []const u8 = bytes[0..len];
            var consumed: usize = 0;
            while (true) {
                const before = input.len;
                const event = Event.take(&input) catch |err| {
                    try testing.expectEqual(error.InvalidEvent, err);
                    return;
                };
                if (event == null) {
                    try testing.expectEqual(@as(usize, 0), input.len);
                    break;
                }
                consumed += before - input.len;
                try testing.expect(event.?.name.len <= 255);
                try testing.expect(std.mem.findScalar(u8, event.?.name, 0) == null);
                try testing.expect(std.mem.findScalar(u8, event.?.name, '/') == null);
                try testing.expect(consumed <= len);
            }
        }
    }.run, .{});
}

test "file observer: overflow batch rebuilds watches instead of stopping" {
    const testing = std.testing;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "root/sub");
    const root_path = try tmp.dir.realPathFileAlloc(io, "root", testing.allocator);
    defer testing.allocator.free(root_path);
    const roots = [_]file_roots.Root{.{ .name = "gcodes", .path = root_path, .full_access = true }};
    const HostCtx = struct {
        roots: []const file_roots.Root,
        fn rootCount(ctx: *anyopaque) usize {
            return @as(*@This(), @ptrCast(@alignCast(ctx))).roots.len;
        }
        fn rootAt(ctx: *anyopaque, index: usize) file_roots.Root {
            return @as(*@This(), @ptrCast(@alignCast(ctx))).roots[index];
        }
        fn excludes(_: *anyopaque) []const []const u8 {
            return &.{};
        }
        fn busFn(_: *anyopaque) ?*notify.NotifyBus {
            return null;
        }
        fn notifyObserved(_: *anyopaque, _: []const u8, _: file_roots.Root, _: []const u8, _: ?file_roots.SourceItem) anyerror!void {}
        fn openDirectory(ctx: *anyopaque, root: file_roots.Root, path: []const u8, dir_io: Io, _: std.mem.Allocator) anyerror!Io.Dir {
            _ = ctx;
            var buf: [1024]u8 = undefined;
            const full = if (path.len == 0) root.path else std.fmt.bufPrint(&buf, "{s}/{s}", .{ root.path, path }) catch return error.NotReady;
            return Io.Dir.cwd().openDir(dir_io, full, .{ .iterate = true, .follow_symlinks = false });
        }
        fn leafIsSymlink(_: *anyopaque, _: file_roots.Root, _: []const u8, _: Io, _: std.mem.Allocator) bool {
            return false;
        }
    };
    var host_ctx: HostCtx = .{ .roots = &roots };
    const observer = try testing.allocator.create(Observer);
    defer testing.allocator.destroy(observer);
    try observer.init(.{
        .ctx = &host_ctx,
        .gpa = testing.allocator,
        .io = io,
        .root_count = HostCtx.rootCount,
        .root_at = HostCtx.rootAt,
        .excludes = HostCtx.excludes,
        .bus = HostCtx.busFn,
        .notify_observed = HostCtx.notifyObserved,
        .open_directory = HostCtx.openDirectory,
        .leaf_is_symlink = HostCtx.leafIsSymlink,
    });
    defer observer.deinit();
    const watches_before = observer.watch_count;
    try testing.expect(watches_before > 0);
    try tmp.dir.createDirPath(io, "root/late/sub2");
    observer.recoverBatch(error.InvalidEvent);
    try testing.expectEqual(@as(usize, watches_before), observer.watch_count);
    observer.recoverBatch(error.ObserverOverflow);
    try testing.expect(observer.watch_count > watches_before);
    observer.recoverBatch(error.Canceled);
    try testing.expect(observer.watch_count > watches_before);

    // Files whose close event was in a dropped batch must not stay pending.
    observer.active.store(true, .release);
    for (0..max_pending) |index| {
        var name: [32]u8 = undefined;
        try observer.queue(.create_file, 0, try std.mem.print(&name, "file-{d}", .{index}), false, null);
    }
    observer.recoverBatch(error.ObserverPendingLimit);
    try testing.expectEqual(@as(usize, 0), observer.pending_count);
    try testing.expect(observer.active.load(.acquire));

    // Too many directories: stop, so that API notifications resume.
    for (0..max_watches) |index| {
        var name: [32]u8 = undefined;
        try tmp.dir.createDirPath(io, try std.mem.print(&name, "root/dir-{d}", .{index}));
    }
    observer.recoverBatch(error.ObserverWatchLimit);
    try testing.expect(!observer.active.load(.acquire));
}

test "collectRootPaths skips symlink cycles, non-directory links, and excluded subtrees" {
    const testing = std.testing;
    var threaded = Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "root/real");
    try tmp.dir.createDirPath(io, "root/excluded");
    try tmp.dir.writeFile(io, .{ .sub_path = "root/file.gcode", .data = "G1" });
    const root_path = try tmp.dir.realPathFileAlloc(io, "root", testing.allocator);
    defer testing.allocator.free(root_path);
    try tmp.dir.symLink(io, root_path, "root/loop", .{});
    try tmp.dir.symLink(io, "file.gcode", "root/file_link", .{});
    const roots = [_]file_roots.Root{.{ .name = "gcodes", .path = root_path, .full_access = true }};
    const HostCtx = struct {
        roots: []const file_roots.Root,
        fn rootCount(ctx: *anyopaque) usize {
            return @as(*@This(), @ptrCast(@alignCast(ctx))).roots.len;
        }
        fn rootAt(ctx: *anyopaque, index: usize) file_roots.Root {
            return @as(*@This(), @ptrCast(@alignCast(ctx))).roots[index];
        }
        fn excludes(_: *anyopaque) []const []const u8 {
            return &.{"gcodes/excluded"};
        }
        fn busFn(_: *anyopaque) ?*notify.NotifyBus {
            return null;
        }
        fn notifyObserved(_: *anyopaque, _: []const u8, _: file_roots.Root, _: []const u8, _: ?file_roots.SourceItem) anyerror!void {}
        fn openDirectory(_: *anyopaque, root: file_roots.Root, path: []const u8, dir_io: Io, _: std.mem.Allocator) anyerror!Io.Dir {
            var buf: [1024]u8 = undefined;
            const full = if (path.len == 0) root.path else std.fmt.bufPrint(&buf, "{s}/{s}", .{ root.path, path }) catch return error.NotReady;
            return Io.Dir.cwd().openDir(dir_io, full, .{ .iterate = true, .follow_symlinks = true });
        }
        fn leafIsSymlink(_: *anyopaque, _: file_roots.Root, _: []const u8, _: Io, _: std.mem.Allocator) bool {
            return false;
        }
    };
    var host_ctx: HostCtx = .{ .roots = &roots };
    var observer = Observer{
        .host = .{
            .ctx = &host_ctx,
            .gpa = testing.allocator,
            .io = io,
            .root_count = HostCtx.rootCount,
            .root_at = HostCtx.rootAt,
            .excludes = HostCtx.excludes,
            .bus = HostCtx.busFn,
            .notify_observed = HostCtx.notifyObserved,
            .open_directory = HostCtx.openDirectory,
            .leaf_is_symlink = HostCtx.leafIsSymlink,
        },
        .io = io,
        .file = undefined,
    };
    observer.active.store(true, .release);
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const paths = (try observer.collectRootPaths(arena.allocator(), roots[0], &.{"gcodes/excluded"})).?;
    try testing.expectEqual(@as(usize, 2), paths.len);
    try testing.expectEqualStrings("", paths[0]);
    try testing.expectEqualStrings("real", paths[1]);
}
