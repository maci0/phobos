//! server.files.* component (mirrors `file_manager/file_manager.py`):
//!   GET    /server/files/roots       → server.files.roots
//!   GET    /server/files/list        → server.files.list
//!   GET    /server/files/metadata    → server.files.metadata
//!   POST   /server/files/metascan    → server.files.metascan
//!   GET    /server/files/thumbnails  → server.files.thumbnails
//!   ALL    /server/files/directory   → server.files.{get,post,delete}_directory
//!   POST   /server/files/move        → server.files.move
//!   POST   /server/files/copy        → server.files.copy
//!   POST   /server/files/zip         → server.files.zip
//!   DELETE /server/files/delete_file → server.files.delete_file (WS-only)
//!
//! Upload (`POST /server/files/upload`) and download (`GET /server/files/<root>/<path>`)
//! live in `transport/http.zig` (binary streaming).
//!
//! Path safety: `resolveRequestPath` normalizes relative paths; `Resolved` opens
//! via checked root handles, resolves links in-root, rejects escapes, and never
//! follows replacement symlinks (`Resolved.abs` is display/cache-key only).
//! Mutations emit `notify_filelist_changed` via `bus.emitLocked`:
//!   `[{"action": "create_file"|"delete_file"|"create_dir"|"delete_dir"|
//!     "move_file"|"move_dir"|"modify_file", "item": {...}, "source_item"?: {...}}]`
//!
//! Uses `std.Io.Dir` + musl `fstatvfs`; returns `error.NotReady` until `setIo()`.
//! Extended gcodes listings share the bounded metadata cache (`buildMetadata`).

const std = @import("std");
const util_sort = @import("../util/sort.zig");
const util_b64 = @import("../util/b64.zig");
const sort_strings = @import("../util/sort_strings.zig");
const webreq = @import("../json/params.zig");
const error_text = @import("../util/error_text.zig");
const registry = @import("../server/registry.zig");
const notify = @import("../server/notify.zig");
const jv = @import("../json/value.zig");
const raw_scan = @import("../json/raw_scan.zig");
const confighelper = @import("../config/confighelper.zig");
const NotifyBus = @import("../server/notify.zig").NotifyBus;
const gcode_metadata = @import("gcode_metadata.zig");
const HistoryCtx = @import("history.zig").HistoryCtx;
const pathBelow = @import("../store/datastore.zig").pathBelow;
const job_state_component = @import("job_state.zig");
const ServerInfo = @import("../server/methods.zig").ServerInfo;
const zip_writer = @import("../util/zip_writer.zig");
const file_observer = @import("file_observer.zig");
const job_queue_component = @import("job_queue.zig");
const KlippyCtx = @import("klippy_connection.zig").KlippyCtx;
const sqlite_store = @import("../store/sqlite_store.zig");
const unicode_case = @import("../util/unicode_case.zig");
const print_config = @import("print_config.zig");
const print_start = @import("print_start.zig");
const file_roots = @import("file_roots.zig");
const gcode_3mf = @import("gcode_3mf.zig");
const dir_sync = @import("../util/dir_sync.zig");
const clock = @import("../util/clock.zig");
const jsonrpc = @import("../jsonrpc.zig");
const turn = @import("../server/turn.zig");
const ReplayLedger = @import("../util/replay_ledger.zig").ReplayLedger;

const Registry = registry.Registry;
const Dir = std.Io.Dir;

// --- Roots ---

pub const Root = file_roots.Root;
pub const pathExcluded = file_roots.pathExcluded;
/// Valid gcode file extensions (mirrors VALID_GCODE_EXTS in file_manager.py).
pub const valid_gcode_exts = [_][]const u8{ ".gcode", ".g", ".gco", ".ufp", ".nc" };

fn isGcodeExt(name: []const u8) bool {
    const dot = std.mem.findScalarLast(u8, name, '.') orelse return false;
    const ext = name[dot..];
    var buf: [16]u8 = undefined;
    if (ext.len > buf.len) return false;
    const lower = std.ascii.lowerString(buf[0..ext.len], ext);
    for (valid_gcode_exts) |e| {
        if (std.mem.eql(u8, e, lower)) return true;
    }
    return false;
}

// --- Context ---

/// A cached metadata record, valid while the file keeps this size and mtime.
const MetaEntry = struct {
    size: u64,
    mtime: f64,
    /// The record as JSON text, a fraction of the size of its parsed form.
    json: []u8,
};

/// Metadata cache caps. Mainsail and Fluidd request metadata for every file in a
/// listing, and each uncached request reads and parses up to 512 KiB. A record
/// larger than the byte cap is not cached.
const metadata_cache_cap = 1024;
const metadata_cache_max_bytes = 1024 * 1024;

/// Applied `_idempotency_key` values per operation. Handlers run under Core,
/// so no extra lock is needed.
const Replays = ReplayLedger(128);

/// What an idempotency key was applied to. Paths cannot contain NUL.
fn replayIdentity(alloc: std.mem.Allocator, source: ?Resolved, target: Resolved) ![]const u8 {
    if (source) |src| return std.mem.join(alloc, "\x00", &.{ src.root.name, src.rel, target.root.name, target.rel });
    return std.mem.join(alloc, "\x00", &.{ target.root.name, target.rel });
}

/// Changes to files, one at a time in the order requested.
const Changes = struct {
    mutex: std.Io.Mutex = .init,
    left: std.Io.Condition = .init,
    /// Tickets given out, and tickets done.
    entered: u64 = 0,
    done: u64 = 0,

    /// Take a ticket, the number of changes that must be done first. `leave`
    /// must follow, after `wait`.
    pub fn enter(self: *Changes, io: std.Io) u64 {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        defer self.entered += 1;
        return self.entered;
    }

    pub fn ready(self: *Changes, io: std.Io, ticket: u64) bool {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        return self.done >= ticket;
    }

    pub fn readyForChange(self: *Changes, io: std.Io, ticket: u64, active_reads: ?*usize) bool {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        return self.done >= ticket and (active_reads == null or active_reads.?.* == 0);
    }

    /// Not cancelable: a ticket that is given up would block the later ones.
    /// The change that runs is canceled as well, so this ends.
    pub fn wait(self: *Changes, io: std.Io, ticket: u64) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        while (self.done < ticket) self.left.waitUncancelable(io, &self.mutex);
    }

    pub fn waitForChange(self: *Changes, io: std.Io, ticket: u64, active_reads: ?*usize) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        while (self.done < ticket or (active_reads != null and active_reads.?.* != 0)) self.left.waitUncancelable(io, &self.mutex);
    }

    pub fn beginRead(self: *Changes, io: std.Io, counter: *usize) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        counter.* += 1;
    }

    pub fn endRead(self: *Changes, io: std.Io, counter: *usize) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        counter.* -= 1;
        if (counter.* == 0) self.left.broadcast(io);
    }

    pub fn leave(self: *Changes, io: std.Io) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.done += 1;
        self.left.broadcast(io);
    }

    /// Changes behind the one that runs.
    pub fn waiting(self: *Changes, io: std.Io) u64 {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        return self.entered - self.done -| 1;
    }
};

pub const FileCtx = struct {
    auto_analysis: ?*anyopaque = null,
    gpa: std.mem.Allocator,
    /// Configured roots. Borrowed; owned by the App. Updates go through `setRoots`.
    roots: []const Root,
    /// Guards off-Core reads of `roots` against live updates in `setRoots`.
    roots_mutex: std.Io.Mutex = .init,
    bus: ?*NotifyBus,
    /// Live io for filesystem operations + notification emission. Set after the
    /// event loop starts (via setIo). Handlers error with NotReady if absent.
    io: ?std.Io = null,
    /// Parsed-metadata cache keyed by absolute path (key owned by gpa).
    metadata_cache: std.StringHashMapUnmanaged(MetaEntry) = .empty,
    /// Sum of `MetaEntry.json` lengths in `metadata_cache`.
    metadata_cache_bytes: usize = 0,
    /// Guards metadata_cache, which is read and filled outside Core. No-op when
    /// io is unset.
    metadata_cache_mutex: std.Io.Mutex = .init,
    /// Moonraker's `sync_lock`. Never wait for it with Core held; see
    /// `lockChanges`.
    changes: Changes = .{},
    /// `root/relative` paths omitted from listings. Forge-X `excludes`.
    excludes: [][]const u8 = &.{},
    excludes_owned: bool = false,
    /// print_stats source for `checkInUse`. Borrowed; set by the App.
    job_state: ?*job_state_component.JobStateCtx = null,
    /// Names the last job that printed a file in its metadata.
    history: ?*const HistoryCtx = null,
    /// Klipper's log file, owned by `gpa`. Guarded by Core.
    klippy_log: ?[]const u8 = null,
    /// Klippy readiness for the loaded-file lock. Borrowed; set by the App.
    server_info: ?*ServerInfo = null,
    queue_gcode_uploads: bool = false,
    print_config: print_config.PrintConfig = .{},
    upload_prompt: ?*const fn (*anyopaque, std.mem.Allocator, []const u8, []const u8, []const u8) anyerror!void = null,
    upload_prompt_ctx: ?*anyopaque = null,
    /// Borrowed upload/select-to-print dependencies, wired by the App.
    job_queue: ?*job_queue_component.JobQueueCtx = null,
    klippy: ?*KlippyCtx = null,
    observer_kind: file_observer.Kind = .inotify,
    observer: ?*file_observer.Observer = null,
    /// A keyed retry of an applied mkdir succeeds instead of failing on the
    /// existing directory.
    mkdir_replays: Replays = .{},
    /// A keyed retry of an applied move succeeds instead of answering 404 for
    /// the source it already moved.
    move_replays: Replays = .{},
    /// A keyed retry of an applied copy does not copy a source changed since.
    copy_replays: Replays = .{},

    pub fn startObserver(self: *FileCtx) !void {
        if (self.observer_kind == .none) return;
        const io = try self.requireIo();
        if (self.bus) |bus| bus.core.lock(io);
        defer if (self.bus) |bus| bus.core.unlock(io);
        if (self.observer != null) return;
        self.observer = try file_observer.Observer.start(self.observerHost());
    }

    /// Core must be free: this takes Core, then joins the observer, which takes Core.
    pub fn stopObserver(self: *FileCtx) void {
        const io = self.io orelse return;
        if (self.bus) |bus| bus.core.lock(io);
        const observer = self.observer;
        if (observer) |value| value.active.store(false, .release);
        self.observer = null;
        if (self.bus) |bus| bus.core.unlock(io);
        if (observer) |value| value.stop();
    }

    /// Refresh a registered root's native watches. Call under Core.
    pub fn observeRoot(self: *FileCtx, name: []const u8) void {
        const observer = self.observer orelse return;
        if (!observer.active.load(.acquire)) return;
        for (self.roots, 0..) |root, index| {
            if (std.mem.eql(u8, root.name, name)) {
                observer.updateRoot(index) catch |err| {
                    observer.active.store(false, .release);
                    std.log.warn("file observer root update failed: {}", .{err});
                };
                return;
            }
        }
    }

    /// Invalidate cached metadata and publish an observation. Call under Core.
    pub fn notifyObservedLocked(self: *FileCtx, action: []const u8, root: Root, rel: []const u8, source: ?SourceItem) !void {
        const io = try self.requireIo();
        const bus = self.bus orelse return;
        var arena = std.heap.ArenaAllocator.init(self.gpa);
        defer arena.deinit();
        const alloc = arena.allocator();
        const abs = try std.Io.Dir.path.join(alloc, &.{ root.path, rel });
        const resolved: Resolved = .{ .root = root, .rel = rel, .abs = abs };
        // Skip files that vanished between inotify and stat (create+delete/rename
        // race); surface other errors (permission, symlink race) instead of dropping.
        if (!std.mem.startsWith(u8, action, "delete_")) _ = resolved.stat(io, alloc) catch |err| switch (err) {
            error.NotFound, error.FileNotFound => return,
            else => {
                std.log.warn("filelist_changed observation skipped for {s}:{s} ({s}): {s}", .{ root.name, rel, action, @errorName(err) });
                return;
            },
        };
        const item: SourceItem = .{ .root = root, .rel = rel };
        if (source) |src| self.moveObservedRecords(io, alloc, src, item);
        if (std.mem.startsWith(u8, action, "delete_")) self.moveObservedRecords(io, alloc, item, null);
        if (std.mem.eql(u8, action, "delete_file")) removeThumbnails(io, self.gpa, resolved);
        if (std.mem.eql(u8, action, "move_file")) if (source) |src| removeThumbnails(io, self.gpa, .{ .root = src.root, .rel = src.rel, .abs = "" });
        self.forgetMetadata(action, abs, if (source) |src| try std.Io.Dir.path.join(alloc, &.{ src.root.path, src.rel }) else null);
        const info = try buildNotifyInfo(io, alloc, action, root, rel, abs, source);
        var params: std.json.Array = .init(alloc);
        try params.append(info);
        try bus.emitLocked(io, notify.names.filelist_changed, .{ .array = params });
    }

    pub fn setIo(self: *FileCtx, io: std.Io) void {
        self.io = io;
    }

    /// Callbacks for `file_observer` (live roots, excludes, bus, `Resolved` dir
    /// opens) so path safety stays here without a circular import.
    pub fn observerHost(self: *FileCtx) file_observer.Host {
        return .{
            .ctx = self,
            .gpa = self.gpa,
            .io = self.io,
            .root_count = observerRootCount,
            .root_at = observerRootAt,
            .excludes = observerExcludes,
            .bus = observerBus,
            .notify_observed = observerNotifyObserved,
            .open_directory = observerOpenDirectory,
            .leaf_is_symlink = observerLeafIsSymlink,
        };
    }

    fn observerRootCount(ctx: *anyopaque) usize {
        const self_ctx: *FileCtx = @ptrCast(@alignCast(ctx));
        if (self_ctx.io) |io| self_ctx.roots_mutex.lockUncancelable(io);
        defer if (self_ctx.io) |io| self_ctx.roots_mutex.unlock(io);
        return self_ctx.roots.len;
    }

    fn observerRootAt(ctx: *anyopaque, index: usize) Root {
        const self_ctx: *FileCtx = @ptrCast(@alignCast(ctx));
        if (self_ctx.io) |io| self_ctx.roots_mutex.lockUncancelable(io);
        defer if (self_ctx.io) |io| self_ctx.roots_mutex.unlock(io);
        return self_ctx.roots[index];
    }

    fn observerExcludes(ctx: *anyopaque) []const []const u8 {
        return (@as(*FileCtx, @ptrCast(@alignCast(ctx)))).excludes;
    }

    fn observerBus(ctx: *anyopaque) ?*NotifyBus {
        return (@as(*FileCtx, @ptrCast(@alignCast(ctx)))).bus;
    }

    fn observerNotifyObserved(ctx: *anyopaque, action: []const u8, root: Root, rel: []const u8, source: ?SourceItem) anyerror!void {
        return (@as(*FileCtx, @ptrCast(@alignCast(ctx)))).notifyObservedLocked(action, root, rel, source);
    }

    fn observerOpenDirectory(_: *anyopaque, root: Root, rel: []const u8, io: std.Io, alloc: std.mem.Allocator) anyerror!std.Io.Dir {
        const resolved: Resolved = .{ .root = root, .rel = rel, .abs = "" };
        return resolved.openDirectory(io, alloc);
    }

    fn observerLeafIsSymlink(_: *anyopaque, root: Root, rel: []const u8, io: std.Io, alloc: std.mem.Allocator) bool {
        const resolved: Resolved = .{ .root = root, .rel = rel, .abs = "" };
        var parent = resolved.parent(io, alloc, .{}) catch return false;
        defer parent.close(io);
        const st = parent.dir.statFile(io, parent.name, .{ .follow_symlinks = false }) catch return false;
        return st.kind == .sym_link;
    }

    /// Replace the exclude list. Each entry is `root/relative`, one per line.
    pub fn setExcludes(self: *FileCtx, text: []const u8) !void {
        const owned = try confighelper.dupeLines(self.gpa, text);
        if (self.excludes_owned) confighelper.freeLines(self.gpa, self.excludes);
        self.excludes = owned;
        self.excludes_owned = true;
    }

    pub fn deinit(self: *FileCtx) void {
        self.stopObserver();
        if (self.klippy_log) |path| self.gpa.free(path);
        self.klippy_log = null;
        if (self.excludes_owned) {
            confighelper.freeLines(self.gpa, self.excludes);
            self.excludes = &.{};
            self.excludes_owned = false;
        }
        // Observer is stopped+joined above; take the cache lock so a metadata
        // reader still in flight cannot race the evict/deinit below.
        self.lockMeta();
        defer self.unlockMeta();
        self.evictMetadata();
        self.metadata_cache.deinit(self.gpa);
        self.mkdir_replays.deinit(self.gpa);
        self.move_replays.deinit(self.gpa);
        self.copy_replays.deinit(self.gpa);
    }

    /// Record the log file that Klipper reports. A path that is not absolute
    /// keeps the previous one. Call under Core.
    pub fn setKlippyLog(self: *FileCtx, path: []const u8) void {
        if (!std.Io.Dir.path.isAbsolute(path)) return;
        const owned = self.gpa.dupe(u8, path) catch |err|
            return std.log.warn("Klipper log path not recorded: {s}", .{@errorName(err)});
        if (self.klippy_log) |old| self.gpa.free(old);
        self.klippy_log = owned;
    }

    fn lockMeta(self: *FileCtx) void {
        if (self.io) |io| self.metadata_cache_mutex.lockUncancelable(io);
    }
    fn unlockMeta(self: *FileCtx) void {
        if (self.io) |io| self.metadata_cache_mutex.unlock(io);
    }

    const MetaStamp = struct { size: u64, mtime: f64 };

    fn lookupCachedMetadata(self: *FileCtx, alloc: std.mem.Allocator, abs: []const u8, stamp: ?MetaStamp) ?std.json.Value {
        const json = blk: {
            self.lockMeta();
            defer self.unlockMeta();
            const entry = self.metadata_cache.getPtr(abs) orelse return null;
            if (stamp) |expected| {
                if (entry.size != expected.size or entry.mtime != expected.mtime) return null;
            }
            break :blk alloc.dupe(u8, entry.json) catch return null;
        };
        const record = std.json.parseFromSliceLeaky(std.json.Value, alloc, json, .{}) catch return null;
        restoreFloats(record.object);
        return record;
    }

    /// The cached metadata for `abs` in `alloc`, an arena, when it is still valid
    /// for (size, mtime). Its values have the types `buildMetadata` gives them.
    fn cachedMetadata(self: *FileCtx, alloc: std.mem.Allocator, abs: []const u8, size: u64, mtime: f64) ?std.json.Value {
        return self.lookupCachedMetadata(alloc, abs, .{ .size = size, .mtime = mtime });
    }

    /// Raw cached metadata JSON slice in `alloc` without DOM parse/stringify.
    fn cachedMetadataRaw(self: *FileCtx, alloc: std.mem.Allocator, abs: []const u8, size: u64, mtime: f64) ?[]const u8 {
        self.lockMeta();
        defer self.unlockMeta();
        const entry = self.metadata_cache.getPtr(abs) orelse return null;
        if (entry.size != size or entry.mtime != mtime) return null;
        return alloc.dupe(u8, entry.json) catch return null;
    }

    /// The metadata of a gcode file as it was last read, without a look at the
    /// file. Null when it is not cached.
    pub fn knownMetadata(self: *FileCtx, alloc: std.mem.Allocator, filename: []const u8) ?std.json.Value {
        const resolved = resolveGcode(self, alloc, filename) catch return null;
        return self.lookupCachedMetadata(alloc, resolved.abs, null);
    }

    /// Cache a freshly built record, replacing the one for this path. Out of
    /// memory only means the record is parsed again next time.
    fn cacheMetadata(self: *FileCtx, abs: []const u8, size: u64, mtime: f64, value: std.json.Value) void {
        const BoundedWriter = struct {
            writer: std.Io.Writer,
            alloc: std.mem.Allocator,
            buf: std.ArrayList(u8) = .empty,
            max_len: usize,

            fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
                const self_w: *@This() = @fieldParentPtr("writer", w);
                const buffered = w.buffer[0..w.end];
                var added: usize = buffered.len;
                if (data.len > 0) {
                    for (data[0 .. data.len - 1]) |slice| added +|= slice.len;
                    added +|= data[data.len - 1].len *| splat;
                }
                if (self_w.buf.items.len +| added > self_w.max_len) return error.WriteFailed;
                self_w.buf.ensureTotalCapacity(self_w.alloc, self_w.buf.items.len + added) catch return error.WriteFailed;
                self_w.buf.appendSliceAssumeCapacity(buffered);
                w.end = 0;
                var consumed: usize = 0;
                for (data, 0..) |slice, i| {
                    if (i + 1 == data.len) {
                        for (0..splat) |_| {
                            self_w.buf.appendSliceAssumeCapacity(slice);
                            consumed += slice.len;
                        }
                    } else {
                        self_w.buf.appendSliceAssumeCapacity(slice);
                        consumed += slice.len;
                    }
                }
                return consumed;
            }
        };
        var scratch: [256]u8 = undefined;
        var bounded: BoundedWriter = .{
            .writer = .{ .buffer = &scratch, .vtable = &.{ .drain = BoundedWriter.drain } },
            .alloc = self.gpa,
            .max_len = metadata_cache_max_bytes,
        };
        defer bounded.buf.deinit(self.gpa);
        const ok = blk: {
            std.json.Stringify.value(jv.StringifyValue{ .value = value }, .{}, &bounded.writer) catch break :blk false;
            bounded.writer.flush() catch break :blk false;
            break :blk true;
        };
        if (!ok) {
            self.lockMeta();
            defer self.unlockMeta();
            self.evictEntry(abs);
            return;
        }
        const json = bounded.buf.toOwnedSlice(self.gpa) catch return;
        self.lockMeta();
        defer self.unlockMeta();
        self.evictEntry(abs);
        // Evict only until the new entry fits: clearing everything would make
        // each extended listing of more than `cap` files miss every file.
        while (self.metadata_cache.count() >= metadata_cache_cap or self.metadata_cache_bytes + json.len > metadata_cache_max_bytes) {
            var it = self.metadata_cache.keyIterator();
            self.evictEntry(it.next().?.*);
        }
        const key = self.gpa.dupe(u8, abs) catch return self.gpa.free(json);
        self.metadata_cache.put(self.gpa, key, .{ .size = size, .mtime = mtime, .json = json }) catch {
            self.gpa.free(key);
            self.gpa.free(json);
            return;
        };
        self.metadata_cache_bytes += json.len;
    }

    /// The stored metadata records follow gcode files that moved within gcodes,
    /// and go when the files are deleted or leave it.
    fn moveRecords(self: *const FileCtx, source: SourceItem, target: ?SourceItem) void {
        const history = self.history orelse return;
        if (!std.mem.eql(u8, source.root.name, "gcodes")) return;
        const kept = if (target) |item| std.mem.eql(u8, item.root.name, "gcodes") else false;
        history.moveFileRecords(source.rel, if (kept) target.?.rel else null);
    }

    /// `moveRecords` for a directory that was copied to `target` and then removed
    /// only in part. Files that are still at the source keep their records.
    fn moveRemovedRecords(self: *const FileCtx, io: std.Io, alloc: std.mem.Allocator, source: Resolved, target: Resolved) !void {
        var walker = try RootWalker.init(io, alloc, target, .list);
        defer walker.deinit(io);
        var moved: ?[]const u8 = null;
        while (try walker.next(io)) |entry| {
            if (moved) |path| if (pathBelow(entry.path, path) != null) continue;
            if (entry.kind != .directory and !isGcodeExt(entry.basename)) continue;
            const from = try childResolved(alloc, source, entry.path);
            if (try resolvedKind(io, alloc, from) != .missing) continue;
            const to = try childResolved(alloc, target, entry.path);
            self.moveRecords(.{ .root = from.root, .rel = from.rel }, .{ .root = to.root, .rel = to.rel });
            moved = try alloc.dupe(u8, entry.path);
        }
    }

    /// `moveRecords` for a change that was observed, perhaps some time ago. A
    /// path that exists again keeps its records.
    fn moveObservedRecords(self: *const FileCtx, io: std.Io, alloc: std.mem.Allocator, source: SourceItem, target: ?SourceItem) void {
        const path: Resolved = .{ .root = source.root, .rel = source.rel, .abs = "" };
        const kind = resolvedKind(io, alloc, path) catch return;
        if (kind == .missing) self.moveRecords(source, target);
    }

    /// Drop the records an observed change can affect. Records are also
    /// validated by size and mtime, so unrelated files stay cached.
    fn forgetMetadata(self: *FileCtx, action: []const u8, abs: []const u8, source: ?[]const u8) void {
        self.lockMeta();
        defer self.unlockMeta();
        if (!std.mem.endsWith(u8, action, "_file")) return self.evictMetadata();
        self.evictEntry(abs);
        if (source) |path| self.evictEntry(path);
    }

    /// `abs` may be the entry's own key.
    fn evictEntry(self: *FileCtx, abs: []const u8) void {
        const removed = self.metadata_cache.fetchRemove(abs) orelse return;
        self.metadata_cache_bytes -= removed.value.json.len;
        self.gpa.free(removed.value.json);
        self.gpa.free(removed.key);
    }

    fn evictMetadata(self: *FileCtx) void {
        var it = self.metadata_cache.iterator();
        while (it.next()) |e| {
            self.gpa.free(e.value_ptr.json);
            self.gpa.free(e.key_ptr.*);
        }
        self.metadata_cache.clearRetainingCapacity();
        self.metadata_cache_bytes = 0;
    }

    pub fn setRoots(self: *FileCtx, roots: []const Root) void {
        if (self.io) |io| self.roots_mutex.lockUncancelable(io);
        defer if (self.io) |io| self.roots_mutex.unlock(io);
        self.roots = roots;
    }

    pub fn findRoot(self: *const FileCtx, name: []const u8) ?Root {
        const mutex: *std.Io.Mutex = @constCast(&self.roots_mutex);
        if (self.io) |io| mutex.lockUncancelable(io);
        defer if (self.io) |io| mutex.unlock(io);
        for (self.roots) |r| {
            if (std.mem.eql(u8, r.name, name)) return r;
        }
        return null;
    }

    /// Run `function` with Core released (long file/dir work; connection's next
    /// request may start). `Root` stays valid until shutdown. Call under Core.
    fn outsideCore(self: *const FileCtx, io: std.Io, comptime function: anytype, args: anytype) @typeInfo(@TypeOf(function)).@"fn".return_type.? {
        turn.pass();
        if (self.bus) |bus| bus.core.unlock(io);
        defer if (self.bus) |bus| bus.core.lock(io);
        return @call(.auto, function, args);
    }

    /// Wait for the changes requested before this one and any in-flight reads
    /// on the same connection. Call under Core, and `changes.leave` afterwards.
    /// Core and the turn are kept unless it waits.
    fn lockChanges(self: *FileCtx, io: std.Io) void {
        const reads = if (turn.current) |current| current.active_reads else null;
        const ticket = self.changes.enter(io);
        // Record the ticket even when uncontended so a pipelined read waits
        // if this change later yields Core (e.g. a cross-FS move or directory copy).
        if (turn.current) |current| if (current.waiting_change) |latest| {
            latest.* = ticket + 1;
        };
        if (self.changes.readyForChange(io, ticket, reads)) return;
        self.outsideCore(io, Changes.waitForChange, .{ &self.changes, io, ticket, reads });
    }

    /// Call under Core before files are read. Behind a change that the same
    /// connection requested and that still waits, the read has to wait like a
    /// change: true means that `changes.leave` must follow.
    fn lockRead(self: *FileCtx, io: std.Io) bool {
        const latest = (turn.current orelse return false).waiting_change orelse return false;
        if (latest.* == 0 or self.changes.ready(io, latest.*)) return false;
        self.lockChanges(io);
        return true;
    }

    /// Track an uncontended off-Core read on this connection so a pipelined
    /// mutation waits for it, while non-file requests and other reads run
    /// concurrently once `outsideCore` passes the turn.
    fn beginRead(self: *FileCtx, io: std.Io) ?*usize {
        const counter = (turn.current orelse return null).active_reads orelse return null;
        self.changes.beginRead(io, counter);
        return counter;
    }

    fn endRead(self: *FileCtx, io: std.Io, counter: *usize) void {
        self.changes.endRead(io, counter);
    }

    fn requireIo(self: *const FileCtx) error{NotReady}!std.Io {
        return self.io orelse error.NotReady;
    }

    /// True if `rel` exists as a regular file under the named root. Used by
    /// job_queue to reject enqueuing/printing a missing file (Moonraker
    /// `check_file_exists`). False if io is absent or the path is invalid.
    pub fn fileExists(self: *const FileCtx, root_name: []const u8, rel: []const u8) bool {
        return self.fileModified(root_name, rel) != null;
    }

    /// Modification time of the regular file `rel` under the named root.
    fn fileModified(self: *const FileCtx, root_name: []const u8, rel: []const u8) ?f64 {
        const io = self.io orelse return null;
        var arena = std.heap.ArenaAllocator.init(self.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        // Looked up once per listed history job, so skip resolveRequestPath's
        // join and split of the whole path.
        const root = self.findRoot(root_name) orelse return null;
        const norm = normalizeRel(a, rel) catch return null;
        if (norm.len == 0) return null;
        const abs = std.Io.Dir.path.join(a, &.{ root.path, norm }) catch return null;
        const resolved: Resolved = .{ .root = root, .rel = norm, .abs = abs };
        const info = resolved.stat(io, a) catch return null;
        return if (info.kind == .file) mtimeSecs(info) else null;
    }

    /// Type-erased adapter: does "gcodes/<filename>" exist as a file?
    pub fn gcodeExistsErased(ctx: *anyopaque, filename: []const u8) bool {
        return gcodeModifiedErased(ctx, filename) != null;
    }

    /// `HistoryCtx.Files.modified`.
    pub fn gcodeModifiedErased(ctx: *anyopaque, filename: []const u8) ?f64 {
        const self: *const FileCtx = @ptrCast(@alignCast(ctx));
        return self.fileModified("gcodes", filename);
    }

    /// `HistoryCtx.Files.metadata`. Runs under Core, so it never parses a file.
    pub fn gcodeMetadataErased(ctx: *anyopaque, arena: std.mem.Allocator, filename: []const u8) ?std.json.Value {
        const self: *FileCtx = @ptrCast(@alignCast(ctx));
        return fileRecord(self, arena, resolveGcode(self, arena, filename) catch return null, .cached, null) catch null;
    }

    /// Cache the metadata of a gcode file for `gcodeMetadataErased`. Call off Core.
    pub fn warmMetadata(self: *FileCtx, filename: []const u8) void {
        const io = self.io orelse return;
        const bus = self.bus orelse return;
        var arena = std.heap.ArenaAllocator.init(self.gpa);
        defer arena.deinit();
        const resolved = bus.core.run(io, resolveGcode, .{ self, arena.allocator(), filename }) catch return;
        _ = fileRecord(self, arena.allocator(), resolved, .parse, null) catch |err| switch (err) {
            error.MetadataNotAvailable => {},
            else => std.log.warn("no metadata of {s}: {}", .{ resolved.rel, err }),
        };
    }

    /// Moonraker `_handle_operation_check`: while printing/paused and Klippy is
    /// ready, refuse modifying the loaded gcode (or enclosing dir when `is_dir`).
    /// Safe under or off Core (reads owned filename under JobState lock).
    pub fn checkInUse(self: *const FileCtx, path: Resolved, is_dir: bool) error{FileInUse}!void {
        if (!std.mem.eql(u8, path.root.name, "gcodes")) return;
        if (self.server_info) |info| {
            const aio = self.io orelse info.io;
            if (aio) |i| info.state_mutex.lockUncancelable(i);
            defer if (aio) |i| info.state_mutex.unlock(i);
            if (!std.mem.eql(u8, info.klippy_state, "ready")) return;
        }
        const js = self.job_state orelse return;
        if (!js.isActive()) return;
        // Owned copy under JobState leaf lock (borrowed stats race Core's
        // statusUpdate arena recycle; off-Core callers like analysis reach here).
        const loaded = js.getLoadedFilename(self.gpa) orelse return;
        defer self.gpa.free(loaded);
        const name = std.mem.trimStart(u8, loaded, "/");
        const in_use = if (is_dir)
            path.rel.len == 0 or (std.mem.startsWith(u8, name, path.rel) and name.len > path.rel.len and name[path.rel.len] == std.Io.Dir.path.sep)
        else
            std.mem.eql(u8, name, path.rel);
        if (in_use) return error.FileInUse;
    }

    /// An upload may outlive the print-state check made before streaming.
    /// Call under Core immediately before making its temporary file visible.
    pub fn replaceUpload(self: *const FileCtx, alloc: std.mem.Allocator, atomic: *std.Io.File.Atomic, path: Resolved) !void {
        const io = try self.requireIo();
        try self.checkInUse(path, false);
        try atomic.replace(io);
        // The caller synced the file before publishing; sync the actual
        // directory where `atomic.replace` renamed it (which may be the target
        // directory of an in-root symlink).
        _ = alloc;
        try dir_sync.syncHandle(atomic.dir, io);
    }

    pub const PrintResult = struct { started: bool = false, queued: bool = false };

    pub fn promptUpload(self: *const FileCtx, alloc: std.mem.Allocator, stage: []const u8, filename: []const u8, detail: []const u8) void {
        const send = self.upload_prompt orelse return;
        send(self.upload_prompt_ctx orelse return, alloc, stage, filename, detail) catch |err|
            std.log.warn("upload prompt failed: {}", .{err});
    }

    /// Upload and OctoPrint select share Moonraker's start-or-queue behavior.
    /// `user` asked for it, for the history; null when not known.
    /// Call under Core; Klippy request releases Core while awaiting its reply.
    pub fn startOrQueue(self: *const FileCtx, filename: []const u8, can_start: bool, alloc: std.mem.Allocator, dedupe_upload: bool, user: ?[]const u8) !PrintResult {
        var ready = false;
        if (self.server_info) |info| {
            const io = self.io orelse info.io;
            if (io) |aio| info.state_mutex.lockUncancelable(aio);
            ready = info.klippy_connected and std.mem.eql(u8, info.klippy_state, "ready");
            if (io) |aio| info.state_mutex.unlock(aio);
        }
        const active = if (self.job_state) |state| state.isActive() else false;
        if (can_start and ready and !active) if (self.klippy) |klippy| {
            // An upload waits only so long for Klippy's reply: a start macro that
            // heats or levels would outlast the timeout of browsers and proxies.
            const timeout: std.Io.Timeout = if (dedupe_upload) .{ .duration = .{ .raw = .fromSeconds(20), .clock = .awake } } else .none;
            if (print_start.startPrintWithTimeout(klippy, .null, user, filename, alloc, self.print_config, timeout)) |_| {
                return .{ .started = true };
            } else |err| switch (err) {
                error.OutOfMemory, error.Canceled => return err,
                else => {}, // A failed start may still be queued, as in Moonraker.
            }
        };
        if (self.queue_gcode_uploads) if (self.job_queue) |queue| {
            // Uploads only: pass a stable `job_id` so lost-response retries don't
            // enqueue a duplicate print while waiting or after starting; OctoPrint
            // select-to-print keeps Moonraker's queue-each-time semantics.
            if (dedupe_upload and active) if (self.job_state) |state| {
                const loaded = state.getLastStats().get("filename") orelse .null;
                if (loaded == .string and std.mem.eql(u8, std.mem.trimStart(u8, loaded.string, "/"), filename)) {
                    return .{ .queued = true };
                }
            };
            var filenames: std.json.Array = .init(alloc);
            try filenames.append(.{ .string = filename });
            var params: std.json.ObjectMap = .empty;
            try params.put(alloc, "filenames", .{ .array = filenames });
            if (user) |name| try params.put(alloc, jsonrpc.current_user_key, .{ .string = name });
            if (dedupe_upload) {
                var job_ids: std.json.Array = .init(alloc);
                const job_id = try alloc.print("upload:{s}", .{filename});
                try job_ids.append(.{ .string = job_id });
                try params.put(alloc, "job_ids", .{ .array = job_ids });
                // A later upload of a file that left the queue is a new job.
                queue.forgetPostKey(job_id);
            }
            _ = try job_queue_component.handlePostJob(@ptrCast(queue), .{ .object = params }, alloc);
            return .{ .queued = true };
        };
        return .{};
    }
};

// --- Path resolution (SECURITY CRITICAL) ---

pub const ResolveError = error{
    InvalidParams,
    Forbidden,
    OutOfMemory,
};

/// A resolved request path.
pub const Resolved = struct {
    root: Root,
    /// Relative path inside the root, normalized, no leading slash. "" for the
    /// root itself.
    rel: []const u8,
    /// Lexical path for display and cache keys. Open through the methods below.
    abs: []const u8,

    pub const ParentOptions = struct {
        make_path: bool = false,
        follow_leaf: bool = false,
    };

    pub const Parent = struct {
        dir: Dir,
        name: []const u8,
        arena: std.heap.ArenaAllocator,

        pub fn close(self: *Parent, io: std.Io) void {
            self.dir.close(io);
            self.arena.deinit();
        }

        /// Fsync this directory so renames/replaces survive power loss
        /// (`File.Atomic.replace` does not fsync parent dirs; see `BACKUP_RESTORE.md`).
        pub fn sync(self: *Parent, io: std.Io) !void {
            // `dir` may be an O_PATH handle, which fsync rejects: reopen
            // through /proc/self/fd (see util/dir_sync.zig).
            var path_buf: [Dir.max_path_bytes]u8 = undefined;
            const real = try self.dir.realPath(io, &path_buf);
            try dir_sync.syncDir(path_buf[0..real], io);
        }
    };

    /// Owns the returned directory and name. Resolve links within this root,
    /// then open each directory without following a replacement symlink.
    pub fn parent(self: Resolved, io: std.Io, alloc: std.mem.Allocator, options: ParentOptions) !Parent {
        var local = std.heap.ArenaAllocator.init(alloc);
        errdefer local.deinit();
        const a = local.allocator();
        const root_dir = try Dir.cwd().openDir(io, self.root.path, .{});
        defer root_dir.close(io);
        var root_buf: [Dir.max_path_bytes]u8 = undefined;
        const canonical_root = root_buf[0..try root_dir.realPath(io, &root_buf)];
        var dir = try root_dir.openDir(io, ".", .{});
        errdefer dir.close(io);
        if (self.rel.len > Dir.max_path_bytes) return error.InvalidParams;
        var pending: []const u8 = try normalizeRel(a, self.rel);
        var links: usize = 0;
        resolve: while (true) {
            if (pending.len == 0) return .{ .dir = dir, .name = ".", .arena = local };
            var parts = std.mem.splitScalar(u8, pending, '/');
            while (parts.next()) |part| {
                const tail = parts.rest();
                const last = tail.len == 0;
                if (!last or options.follow_leaf) {
                    const is_link = if (dir.statFile(io, part, .{ .follow_symlinks = false })) |info|
                        info.kind == .sym_link
                    else |err| switch (err) {
                        error.FileNotFound => false,
                        else => return err,
                    };
                    if (is_link) {
                        links += 1;
                        if (links > max_path_links) return error.Forbidden;
                        var target_buf: [Dir.max_path_bytes]u8 = undefined;
                        const target = target_buf[0..try dir.realPathFile(io, part, &target_buf)];
                        const relative = if (std.mem.eql(u8, canonical_root, std.Io.Dir.path.sep_str))
                            target[1..]
                        else if (std.mem.eql(u8, target, canonical_root))
                            ""
                        else if (std.mem.startsWith(u8, target, canonical_root) and target.len > canonical_root.len and target[canonical_root.len] == std.Io.Dir.path.sep)
                            target[canonical_root.len + 1 ..]
                        else
                            return error.Forbidden;
                        if (insideGit(relative)) return error.Forbidden;
                        pending = try std.Io.Dir.path.join(a, &.{ relative, tail });
                        if (pending.len > Dir.max_path_bytes) return error.Forbidden;
                        const restarted = try root_dir.openDir(io, ".", .{});
                        dir.close(io);
                        dir = restarted;
                        continue :resolve;
                    }
                }
                if (last) return .{ .dir = dir, .name = try a.dupe(u8, part), .arena = local };
                const next = dir.openDir(io, part, .{ .follow_symlinks = false }) catch |err| blk: {
                    if (err != error.FileNotFound or !options.make_path) return err;
                    try dir.createDirPath(io, part);
                    // Fsync new dir entry into its parent so later publishes
                    // beneath it cannot lose the path on power loss.
                    try dir_sync.syncHandle(dir, io);
                    break :blk try dir.openDir(io, part, .{ .follow_symlinks = false });
                };
                dir.close(io);
                dir = next;
            }
            unreachable;
        }
    }

    pub fn openFile(self: Resolved, io: std.Io, alloc: std.mem.Allocator) !std.Io.File {
        var p = self.parent(io, alloc, .{ .follow_leaf = true }) catch |err| return accessError(err);
        defer p.close(io);
        const before = p.dir.statFile(io, p.name, .{ .follow_symlinks = false }) catch |err| return accessError(err);
        if (before.kind == .sym_link) return error.Forbidden;
        if (before.kind != .file) return error.NotFound;
        const file = p.dir.openFile(io, p.name, .{ .follow_symlinks = false }) catch |err| return accessError(err);
        errdefer file.close(io);
        if ((try file.stat(io)).kind != .file) return error.NotFound;
        return file;
    }

    pub fn openDirectory(self: Resolved, io: std.Io, alloc: std.mem.Allocator) !Dir {
        var p = self.parent(io, alloc, .{ .follow_leaf = true }) catch |err| return accessError(err);
        defer p.close(io);
        return p.dir.openDir(io, p.name, .{ .iterate = true, .follow_symlinks = false }) catch |err| return accessError(err);
    }

    pub fn stat(self: Resolved, io: std.Io, alloc: std.mem.Allocator) !std.Io.File.Stat {
        var p = self.parent(io, alloc, .{ .follow_leaf = true }) catch |err| return accessError(err);
        defer p.close(io);
        const result = try p.dir.statFile(io, p.name, .{ .follow_symlinks = false });
        if (result.kind == .sym_link) return error.Forbidden;
        return result;
    }

    /// A complete, synced copy that is not visible yet.
    const StagedCopy = struct {
        parent: Parent,
        file: std.Io.File.Atomic,

        /// Without `publish` this discards the copy.
        fn deinit(self: *StagedCopy, io: std.Io) void {
            self.file.deinit(io);
            self.parent.close(io);
        }

        fn publish(self: *StagedCopy, io: std.Io) !void {
            try self.file.replace(io);
            try self.parent.sync(io);
        }
    };

    /// Dir.copyFile reopens its source by name; keep the checked file open here.
    fn stageCopy(self: Resolved, io: std.Io, alloc: std.mem.Allocator, destination: Resolved) !StagedCopy {
        const source = try self.openFile(io, alloc);
        defer source.close(io);
        const info = try source.stat(io);
        var p = try destination.parent(io, alloc, .{ .make_path = true });
        errdefer p.close(io);
        var output = try p.dir.createFileAtomic(io, p.name, .{ .permissions = info.permissions, .replace = true });
        errdefer output.deinit(io);
        var reader: std.Io.File.Reader = .initSize(source, io, &.{}, info.size);
        var buf: [4096]u8 = undefined;
        var writer = output.file.writer(io, &buf);
        // On 32-bit targets std's kernel copy ends at 4 GiB, and `sendFileAll`
        // counts in `usize`.
        if (info.size > std.math.maxInt(usize)) writer.mode = .positional_simple;
        reader.interface.streamExact64(&writer.interface, info.size) catch |err| switch (err) {
            error.EndOfStream => {}, // The source shrank; copy what is left.
            error.ReadFailed => return reader.err.?,
            error.WriteFailed => return writer.err.?,
        };
        try writer.flush();
        // shutil.copy2 keeps the modification time.
        try output.file.setTimestamps(io, .{ .modify_timestamp = .init(info.mtime) });
        // File.Atomic.replace renames without syncing; match the upload path.
        try output.file.sync(io);
        return .{ .parent = p, .file = output };
    }

    pub fn copyTo(self: Resolved, io: std.Io, alloc: std.mem.Allocator, destination: Resolved) !void {
        var staged = try self.stageCopy(io, alloc, destination);
        defer staged.deinit(io);
        try staged.publish(io);
    }
};

const max_path_links = 40;

// Dir.Walker cannot accept checked child handles. Resolve linked directories
// within the root, then open without following a replacement link.
const RootWalker = struct {
    alloc: std.mem.Allocator,
    base: Resolved,
    mode: Mode,
    /// Paths that are neither returned nor entered, as for `FileCtx.excludes`.
    excludes: []const []const u8 = &.{},
    stack: std.ArrayList(Frame) = .empty,
    visited: std.StringHashMapUnmanaged(void) = .empty,
    directories: usize = 1,
    last_path: ?[]u8 = null,

    const max_directories = 4096;
    const Mode = union(enum) { list, list_gcodes, copy: []const u8 };
    const Frame = struct {
        dir: Dir,
        entries: std.ArrayList(Dir.Entry) = .empty,
        index: usize = 0,
        prefix: []u8,
        canonical: []u8,
    };

    /// Read and byte-sort directory entries for deterministic replay across
    /// readdir orders (DST). Dupes names since `Dir.Iterator` storage is transient.
    fn sortedEntries(io: std.Io, alloc: std.mem.Allocator, dir: Dir, gcodes_only: bool) !std.ArrayList(Dir.Entry) {
        var out: std.ArrayList(Dir.Entry) = .empty;
        errdefer {
            for (out.items) |e| alloc.free(e.name);
            out.deinit(alloc);
        }
        var iter = dir.iterate();
        while (try iter.next(io)) |entry| {
            if (gcodes_only and entry.kind == .file and !isGcodeExt(entry.name)) continue;
            const name = try alloc.dupe(u8, entry.name);
            errdefer alloc.free(name);
            try out.append(alloc, .{ .name = name, .kind = entry.kind, .inode = entry.inode });
        }
        util_sort.stable(Dir.Entry, out.items, {}, struct {
            fn lessThan(_: void, a: Dir.Entry, b: Dir.Entry) bool {
                return std.mem.lessThan(u8, a.name, b.name);
            }
        }.lessThan);
        return out;
    }

    fn freeFrame(alloc: std.mem.Allocator, mode: Mode, io: std.Io, frame: *Frame) void {
        frame.dir.close(io);
        for (frame.entries.items) |e| alloc.free(e.name);
        frame.entries.deinit(alloc);
        alloc.free(frame.prefix);
        if (mode == .copy) alloc.free(frame.canonical);
    }
    const Entry = struct { path: []const u8, kind: std.Io.File.Kind, dir: Dir, basename: []const u8 };

    fn init(io: std.Io, alloc: std.mem.Allocator, base: Resolved, mode: Mode) !RootWalker {
        const dir = try base.openDirectory(io, alloc);
        errdefer dir.close(io);
        const prefix = try alloc.dupe(u8, "");
        errdefer alloc.free(prefix);
        var canonical_buf: [Dir.max_path_bytes]u8 = undefined;
        const canonical = try alloc.dupe(u8, canonical_buf[0..try dir.realPath(io, &canonical_buf)]);
        errdefer alloc.free(canonical);
        var self: RootWalker = .{ .alloc = alloc, .base = base, .mode = mode };
        errdefer self.stack.deinit(alloc);
        errdefer self.visited.deinit(alloc);
        var entries = try sortedEntries(io, alloc, dir, mode == .list_gcodes);
        errdefer {
            for (entries.items) |e| alloc.free(e.name);
            entries.deinit(alloc);
        }
        if (mode != .copy) try self.visited.put(alloc, canonical, {});
        errdefer {
            if (mode != .copy) _ = self.visited.remove(canonical);
        }
        try self.stack.append(alloc, .{ .dir = dir, .entries = entries, .prefix = prefix, .canonical = canonical });
        return self;
    }

    fn deinit(self: *RootWalker, io: std.Io) void {
        while (self.stack.items.len > 0) {
            var frame = self.stack.pop().?;
            freeFrame(self.alloc, self.mode, io, &frame);
        }
        if (self.last_path) |path| self.alloc.free(path);
        self.stack.deinit(self.alloc);
        var keys = self.visited.keyIterator();
        while (keys.next()) |key| self.alloc.free(key.*);
        self.visited.deinit(self.alloc);
    }

    /// Whether a link leads into an excluded directory.
    fn excluded(self: *const RootWalker, canonical: []const u8) bool {
        const root = self.stack.items[0].canonical;
        if (!std.mem.startsWith(u8, canonical, root) or canonical.len <= root.len or canonical[root.len] != std.Io.Dir.path.sep) return false;
        return pathExcluded(self.excludes, self.base.root.name, canonical[root.len + 1 ..]);
    }

    /// Entry storage remains valid until the next call or deinit.
    fn next(self: *RootWalker, io: std.Io) !?Entry {
        if (self.last_path) |path| self.alloc.free(path);
        self.last_path = null;
        while (self.stack.items.len > 0) {
            const top = &self.stack.items[self.stack.items.len - 1];
            if (top.index >= top.entries.items.len) {
                var frame = self.stack.pop().?;
                freeFrame(self.alloc, self.mode, io, &frame);
                continue;
            }
            const entry = top.entries.items[top.index];
            top.index += 1;
            // Skip non-UTF-8 names in listings (std.json would emit them as
            // byte arrays); copy mode still moves raw names byte-for-byte.
            if (self.mode != .copy and !std.unicode.utf8ValidateSlice(entry.name)) continue;
            if (self.mode != .copy and std.mem.eql(u8, entry.name, ".git")) continue;
            const parent_dir = top.dir;
            // DT_UNKNOWN: ask the filesystem without following a link.
            var kind = if (entry.kind != .unknown) entry.kind else if (parent_dir.statFile(io, entry.name, .{ .follow_symlinks = false })) |st| st.kind else |_| .unknown;
            if (self.mode == .list_gcodes and kind == .file and !isGcodeExt(entry.name)) continue;
            const path = try std.Io.Dir.path.join(self.alloc, &.{ top.prefix, entry.name });
            errdefer self.alloc.free(path);
            if (pathExcluded(self.excludes, self.base.root.name, path)) {
                self.alloc.free(path);
                continue;
            }
            const linked = kind == .sym_link;
            if (linked) {
                const child = try childResolved(self.alloc, self.base, path);
                defer self.alloc.free(child.rel);
                defer self.alloc.free(child.abs);
                const st = if (self.mode == .copy) try child.stat(io, self.alloc) else try entryStat(io, self.alloc, parent_dir, entry.name, kind, child) orelse {
                    self.alloc.free(path);
                    continue;
                };
                if (st.kind == .directory) kind = .directory;
            }
            if (kind == .directory) {
                const opened = if (linked) blk: {
                    const child = try childResolved(self.alloc, self.base, path);
                    defer self.alloc.free(child.rel);
                    defer self.alloc.free(child.abs);
                    break :blk child.openDirectory(io, self.alloc);
                } else parent_dir.openDir(io, entry.name, .{ .iterate = true, .follow_symlinks = false });
                if (opened) |dir| enter: {
                    errdefer dir.close(io);
                    var canonical_buf: [Dir.max_path_bytes]u8 = undefined;
                    const canonical = try self.alloc.dupe(u8, canonical_buf[0..try dir.realPath(io, &canonical_buf)]);
                    errdefer self.alloc.free(canonical);
                    if (self.mode != .copy) {
                        if (self.visited.contains(canonical) or self.excluded(canonical)) {
                            self.alloc.free(canonical);
                            dir.close(io);
                            break :enter;
                        }
                    } else for (self.stack.items) |frame| {
                        if (std.mem.eql(u8, frame.canonical, canonical)) return error.InvalidParams;
                    }
                    if (self.mode == .copy) {
                        const destination = self.mode.copy;
                        if (std.mem.eql(u8, destination, canonical) or
                            (std.mem.startsWith(u8, destination, canonical) and destination.len > canonical.len and destination[canonical.len] == std.Io.Dir.path.sep) or
                            (std.mem.startsWith(u8, canonical, destination) and canonical.len > destination.len and canonical[destination.len] == std.Io.Dir.path.sep)) return error.InvalidParams;
                    }
                    if (self.directories >= max_directories) return error.InvalidParams;
                    const prefix = try self.alloc.dupe(u8, path);
                    errdefer self.alloc.free(prefix);
                    if (self.mode != .copy) try self.visited.put(self.alloc, canonical, {});
                    errdefer {
                        if (self.mode != .copy) _ = self.visited.remove(canonical);
                    }
                    var child_entries = try sortedEntries(io, self.alloc, dir, self.mode == .list_gcodes);
                    errdefer {
                        for (child_entries.items) |e| self.alloc.free(e.name);
                        child_entries.deinit(self.alloc);
                    }
                    try self.stack.append(self.alloc, .{ .dir = dir, .entries = child_entries, .prefix = prefix, .canonical = canonical });
                    self.directories += 1;
                } else |err| switch (err) {
                    error.AccessDenied, error.PermissionDenied, error.NotFound, error.FileNotFound, error.NotDir, error.Forbidden => if (self.mode == .copy) return err,
                    else => return err,
                }
            }
            self.last_path = path;
            return .{ .path = path, .kind = kind, .dir = parent_dir, .basename = std.Io.Dir.path.basename(path) };
        }
        return null;
    }
};

fn accessError(err: anyerror) anyerror {
    return switch (err) {
        error.FileNotFound, error.NotDir => error.NotFound,
        error.SymLinkLoop, error.AccessDenied, error.PermissionDenied => error.Forbidden,
        error.NameTooLong, error.BadPathName => error.InvalidParams,
        error.PathAlreadyExists => error.FileExists,
        else => err,
    };
}

/// Lexically normalize a relative path (collapse `.`/empty, resolve `..`,
/// reject escapes above virtual root). Filesystem containment is enforced by
/// `Resolved` on open.
pub fn normalizeRel(alloc: std.mem.Allocator, rel: []const u8) ResolveError![]const u8 {
    var stack: std.ArrayList([]const u8) = .empty;
    defer stack.deinit(alloc);

    var it = std.mem.splitScalar(u8, rel, '/');
    while (it.next()) |seg| {
        if (seg.len == 0 or std.mem.eql(u8, seg, ".")) continue;
        if (std.mem.eql(u8, seg, "..")) {
            // Escape attempt: cannot pop above the root.
            if (stack.items.len == 0) return error.Forbidden;
            _ = stack.pop();
            continue;
        }
        // Reject embedded NUL and other path tricks.
        if (std.mem.findScalar(u8, seg, 0) != null) return error.Forbidden;
        try stack.append(alloc, seg);
    }

    if (stack.items.len == 0) return "";
    return std.mem.join(alloc, "/", stack.items);
}

/// True when a component is `.git`. Requests never reach repository internals,
/// whose config can hold remote credentials.
fn insideGit(rel: []const u8) bool {
    var parts = std.mem.splitScalar(u8, rel, '/');
    while (parts.next()) |part| if (std.mem.eql(u8, part, ".git")) return true;
    return false;
}

/// Parse a request path of the form "<root>" or "<root>/<relative...>" into the
/// root, normalized relative path, and absolute on-disk path. Rejects unknown
/// roots, lexical escapes and `.git`; `Resolved` checks symlinks when opening
/// the path.
pub fn resolveRequestPath(
    ctx: *const FileCtx,
    alloc: std.mem.Allocator,
    request_path: []const u8,
) ResolveError!Resolved {
    // Strip leading/trailing slashes around the whole request.
    const trimmed = std.mem.trim(u8, request_path, "/");
    if (trimmed.len == 0) return error_text.fail(error.InvalidParams, "Invalid root path (.)", .{});

    // Split into root segment + remainder.
    const slash = std.mem.findScalar(u8, trimmed, '/');
    const root_name = if (slash) |s| trimmed[0..s] else trimmed;
    const remainder = if (slash) |s| trimmed[s + 1 ..] else "";

    const root = ctx.findRoot(root_name) orelse return error_text.fail(error.InvalidParams, "Invalid root path ({s})", .{root_name});

    const rel = normalizeRel(alloc, remainder) catch |err| return switch (err) {
        error.Forbidden => error_text.failWith(error.Forbidden, .bad_request, "Invalid path request, '{s}' is outside root '{s}'", .{ request_path, root_name }),
        else => |e| e,
    };
    if (insideGit(rel)) return error_text.fail(error.Forbidden, "Access to .git folders is forbidden", .{});

    const abs = if (rel.len == 0)
        try alloc.dupe(u8, root.path)
    else
        try std.Io.Dir.path.join(alloc, &.{ root.path, rel });

    return .{ .root = root, .rel = rel, .abs = abs };
}

/// Rootless Moonraker logs (`klippy.log` from Klipper, `moonraker.log` from
/// this process's log file) or null. Journal-backed logs fail on open. Takes Core.
pub fn resolveLogFile(ctx: *FileCtx, io: std.Io, alloc: std.mem.Allocator, request_path: []const u8) !?Resolved {
    if (std.mem.eql(u8, request_path, "moonraker.log")) return try resolveFile(io, alloc, "/proc/self/fd/2");
    if (!std.mem.eql(u8, request_path, "klippy.log")) return null;
    const path = blk: {
        if (ctx.bus) |bus| bus.core.lock(io);
        defer if (ctx.bus) |bus| bus.core.unlock(io);
        break :blk try alloc.dupe(u8, ctx.klippy_log orelse "/tmp/klippy.log");
    };
    return try resolveFile(io, alloc, path);
}

/// The file behind `path`, links followed, as the only entry used of its
/// read-only directory. The result is allocated in `alloc`, an arena.
fn resolveFile(io: std.Io, alloc: std.mem.Allocator, path: []const u8) !Resolved {
    var buf: [Dir.max_path_bytes]u8 = undefined;
    const real = buf[0 .. Dir.cwd().realPathFile(io, path, &buf) catch |err| return accessError(err)];
    const abs = try alloc.dupe(u8, real);
    return .{
        .root = .{ .name = "logs", .path = std.Io.Dir.path.dirname(abs) orelse "/", .full_access = false },
        .rel = std.Io.Dir.path.basename(abs),
        .abs = abs,
    };
}

// --- stat helpers ---

/// File size as i64, saturating at maxInt: a sparse file above 2^63 bytes
/// would otherwise panic/wrap in the narrowing cast.
fn sizeI64(size: u64) i64 {
    return if (size > std.math.maxInt(i64)) std.math.maxInt(i64) else @intCast(size);
}

/// mtime in fractional seconds (Moonraker reports st_mtime as a float).
fn mtimeSecs(st: std.Io.File.Stat) f64 {
    const ns: i128 = @intCast(st.mtime.nanoseconds);
    return @as(f64, @floatFromInt(ns)) / 1_000_000_000.0;
}

/// Build a `{ "modified", "size", "permissions" }` object for a path, matching
/// Moonraker's `get_path_info`. On stat failure returns the zeroed shape.
fn buildPathInfo(alloc: std.mem.Allocator, st: ?std.Io.File.Stat, permissions: []const u8) !std.json.Value {
    var obj: std.json.ObjectMap = .empty;
    if (st) |s| {
        try obj.put(alloc, "modified", .{ .float = mtimeSecs(s) });
        try obj.put(alloc, "size", .{ .integer = sizeI64(s.size) });
        try obj.put(alloc, "permissions", .{ .string = permissions });
    } else {
        try obj.put(alloc, "modified", .{ .integer = 0 });
        try obj.put(alloc, "size", .{ .integer = 0 });
        try obj.put(alloc, "permissions", .{ .string = "" });
    }
    return .{ .object = obj };
}

const StatKind = enum { file, dir, other, missing };

// --- notify_filelist_changed emission ---

pub const SourceItem = file_roots.SourceItem;

/// Build the notify_info object: `{ action, item, source_item? }`. The `item`
/// is path_info augmented with `path` (relative) and `root`.
fn buildNotifyInfo(
    io: std.Io,
    alloc: std.mem.Allocator,
    action: []const u8,
    root: Root,
    rel: []const u8,
    abs: []const u8,
    source: ?SourceItem,
) !std.json.Value {
    const resolved: Resolved = .{ .root = root, .rel = rel, .abs = abs };
    var item = try buildPathInfo(alloc, resolved.stat(io, alloc) catch null, root.permissions());
    try item.object.put(alloc, "path", .{ .string = rel });
    try item.object.put(alloc, "root", .{ .string = root.name });

    var info: std.json.ObjectMap = .empty;
    try info.put(alloc, "action", .{ .string = action });
    try info.put(alloc, "item", item);
    if (source) |src| {
        var src_obj: std.json.ObjectMap = .empty;
        try src_obj.put(alloc, "path", .{ .string = src.rel });
        try src_obj.put(alloc, "root", .{ .string = src.root.name });
        try info.put(alloc, "source_item", .{ .object = src_obj });
    }
    return .{ .object = info };
}

/// Emit `notify_filelist_changed` with `[notify_info]` via `emitLocked`
/// (handlers already hold non-reentrant Core; no-op when bus is null). Always
/// returns the value for handler reuse.
fn emitFilelistChanged(ctx: *FileCtx, io: std.Io, alloc: std.mem.Allocator, notify_info: std.json.Value) void {
    if (ctx.observer) |observer| if (observer.active.load(.acquire)) {
        const root_name = if (notify_info == .object)
            if (notify_info.object.get("item")) |item|
                if (item == .object)
                    if (item.object.get("root")) |r| if (r == .string) r.string else null else null
                else
                    null
            else
                null
        else
            null;
        const watched = if (root_name) |name| blk: {
            for (ctx.roots, 0..) |root, index| {
                if (std.mem.eql(u8, root.name, name)) break :blk observer.watchesRoot(index);
            }
            break :blk false;
        } else true;
        if (watched) return;
    };
    const bus = ctx.bus orelse return;
    var arr: std.json.Array = .init(alloc);
    arr.append(notify_info) catch |err| {
        std.log.warn("filelist_changed payload assembly failed: {s}", .{@errorName(err)});
        return;
    };
    bus.emitLocked(io, notify.names.filelist_changed, .{ .array = arr }) catch |err|
        std.log.warn("filelist_changed notification failed: {s}", .{@errorName(err)});
}

// --- GET /server/files/roots → server.files.roots ---

pub fn handleRoots(ctx_ptr: *anyopaque, _: std.json.Value, alloc: std.mem.Allocator) anyerror!std.json.Value {
    const ctx: *FileCtx = @ptrCast(@alignCast(ctx_ptr));
    var arr: std.json.Array = .init(alloc);
    for (ctx.roots) |r| {
        var obj: std.json.ObjectMap = .empty;
        try obj.put(alloc, "name", .{ .string = r.name });
        try obj.put(alloc, "path", .{ .string = r.path });
        try obj.put(alloc, "permissions", .{ .string = r.permissions() });
        try arr.append(.{ .object = obj });
    }
    return .{ .array = arr };
}

// --- GET /server/files/list → server.files.list ---
// Flat recursive file list for a root. Each entry:
//   { "path": <rel>, "modified": <mtime>, "size": <bytes>, "permissions": <p> }

pub fn handleList(ctx_ptr: *anyopaque, params: std.json.Value, alloc: std.mem.Allocator) anyerror!std.json.Value {
    const ctx: *FileCtx = @ptrCast(@alignCast(ctx_ptr));
    const io = try ctx.requireIo();
    const locked = ctx.lockRead(io);
    defer if (locked) ctx.changes.leave(io);
    const root_name = ((try webreq.optional([]const u8, params, "root")) orelse "gcodes");
    const root = ctx.findRoot(root_name) orelse return error_text.fail(error.InvalidParams, "Failed to build file list, invalid path: {s}: None", .{root_name});
    const reads = if (!locked) ctx.beginRead(io) else null;
    defer if (reads) |counter| ctx.endRead(io, counter);
    return ctx.outsideCore(io, listRoot, .{ ctx, io, alloc, root });
}

fn listRoot(ctx: *const FileCtx, io: std.Io, alloc: std.mem.Allocator, root: Root) !std.json.Value {
    var arr: std.json.Array = .init(alloc);
    const base: Resolved = .{ .root = root, .rel = "", .abs = root.path };
    const gcodes_only = std.mem.eql(u8, root.name, "gcodes");
    var walker = RootWalker.init(io, ctx.gpa, base, if (gcodes_only) .list_gcodes else .list) catch |err| switch (err) {
        error.FileNotFound, error.NotFound, error.NotDir => return .{ .array = arr },
        else => return err,
    };
    defer walker.deinit(io);
    walker.excludes = ctx.excludes;
    while (try walker.next(io)) |entry| {
        if (entry.kind == .directory) continue;
        // get_file_list lists only gcode extensions in the gcodes root.
        if (gcodes_only and !isGcodeExt(entry.basename)) continue;
        const rel = try alloc.dupe(u8, entry.path);
        const stat = try entryStat(io, alloc, entry.dir, entry.basename, entry.kind, .{ .root = root, .rel = rel, .abs = "" }) orelse continue;
        if (stat.kind != .file) continue;
        var info = try buildPathInfo(alloc, stat, if (entry.kind == .sym_link) "r" else root.permissions());
        try info.object.put(alloc, "path", .{ .string = rel });
        try arr.append(info);
    }
    // Moonraker sorts by `str.lower` (Unicode); std.mem.sort is stable
    // like `sorted`. `std.ascii.orderIgnoreCase` would rank e.g. 'É'
    // after 'Z' instead of with 'e'.
    {
        const Decorated = struct { key: []const u8, owned: ?[]u8, value: std.json.Value };
        const decorated = try alloc.alloc(Decorated, arr.items.len);
        defer alloc.free(decorated);
        var built: usize = 0;
        defer for (decorated[0..built]) |entry| {
            if (entry.owned) |buf| alloc.free(buf);
        };
        for (arr.items, 0..) |item, idx| {
            const path = item.object.get("path").?.string;
            if (isAsciiOnly(path)) {
                decorated[idx] = .{ .key = path, .owned = null, .value = item };
            } else {
                const lower = try unicode_case.lower(alloc, path);
                decorated[idx] = .{ .key = lower, .owned = lower, .value = item };
            }
            built = idx + 1;
        }
        util_sort.stable(Decorated, decorated, {}, struct {
            fn lessThan(_: void, a: Decorated, b: Decorated) bool {
                if (a.owned == null and b.owned == null) return std.ascii.orderIgnoreCase(a.key, b.key) == .lt;
                if (a.owned != null and b.owned != null) return std.mem.order(u8, a.key, b.key) == .lt;
                const n = @min(a.key.len, b.key.len);
                for (0..n) |i| {
                    const ca = if (a.owned == null) std.ascii.toLower(a.key[i]) else a.key[i];
                    const cb = if (b.owned == null) std.ascii.toLower(b.key[i]) else b.key[i];
                    if (ca != cb) return ca < cb;
                }
                return a.key.len < b.key.len;
            }
        }.lessThan);
        for (decorated, 0..) |entry, idx| arr.items[idx] = entry.value;
    }
    return .{ .array = arr };
}

fn isAsciiOnly(s: []const u8) bool {
    for (s) |byte| if (byte >= 0x80) return false;
    return true;
}

/// Stat a listed entry. In-root links are followed; a link that escapes the
/// root, dangles or loops yields null, as os.path.exists does for a broken
/// link. `child` is the entry's path from the root.
fn entryStat(io: std.Io, alloc: std.mem.Allocator, dir: Dir, name: []const u8, kind: std.Io.File.Kind, child: Resolved) !?std.Io.File.Stat {
    if (kind != .sym_link and kind != .unknown) return dir.statFile(io, name, .{ .follow_symlinks = false }) catch null;
    return child.stat(io, alloc) catch |err| switch (accessError(err)) {
        error.NotFound, error.Forbidden, error.InvalidParams => null,
        else => |e| e,
    };
}

// ---------------------------------------------------------------------------
// GET /server/files/directory → server.files.get_directory
// POST/DELETE handled by handlePostDirectory / handleDeleteDirectory.
// ---------------------------------------------------------------------------
// GET response:
//   { "dirs": [...], "files": [...], "disk_usage": {...}, "root_info": {...} }

pub fn handleGetDirectory(ctx_ptr: *anyopaque, params: std.json.Value, alloc: std.mem.Allocator) anyerror!std.json.Value {
    const ctx: *FileCtx = @ptrCast(@alignCast(ctx_ptr));
    const io = try ctx.requireIo();
    const locked = ctx.lockRead(io);
    defer if (locked) ctx.changes.leave(io);
    const path = ((try webreq.optional([]const u8, params, "path")) orelse "gcodes");
    const extended = ((try webreq.optional(bool, params, "extended")) orelse false);
    const resolved = try resolveRequestPath(ctx, alloc, path);
    const reads = if (!locked) ctx.beginRead(io) else null;
    defer if (reads) |counter| ctx.endRead(io, counter);
    return ctx.outsideCore(io, readDirectory, .{ ctx, io, alloc, resolved, extended }) catch |err|
        if (err == error.NotFound) missingDirectory(path) else err;
}

/// Zero-DOM raw JSON fast path for `GET /server/files/directory`: splices cached
/// gcode metadata JSON directly without per-file DOM parse/stringify.
pub fn handleGetDirectoryRaw(ctx_ptr: *anyopaque, params: std.json.Value, alloc: std.mem.Allocator) anyerror!registry.RawReply {
    const ctx: *FileCtx = @ptrCast(@alignCast(ctx_ptr));
    const io = try ctx.requireIo();
    const locked = ctx.lockRead(io);
    defer if (locked) ctx.changes.leave(io);
    const path = ((try webreq.optional([]const u8, params, "path")) orelse "gcodes");
    const extended = ((try webreq.optional(bool, params, "extended")) orelse false);
    const resolved = try resolveRequestPath(ctx, alloc, path);
    const reads = if (!locked) ctx.beginRead(io) else null;
    defer if (reads) |counter| ctx.endRead(io, counter);
    const wrapped = ctx.outsideCore(io, readDirectoryRaw, .{ ctx, io, alloc, resolved, extended }) catch |err|
        return if (err == error.NotFound) missingDirectory(path) else err;
    return .{ .raw_wrapped = wrapped };
}

fn readDirectoryRaw(ctx: *FileCtx, io: std.Io, alloc: std.mem.Allocator, resolved: Resolved, extended: bool) ![]const u8 {
    const DirEntry = struct {
        name: []const u8,
        modified: f64,
        size: i64,
        permissions: []const u8,
    };
    const FileEntry = struct {
        name: []const u8,
        modified: f64,
        size: i64,
        permissions: []const u8,
        meta_json: ?[]const u8 = null,
        job: ?HistoryCtx.FileJob = null,
    };

    var dirs: std.ArrayList(DirEntry) = .empty;
    var files: std.ArrayList(FileEntry) = .empty;
    var printed: std.ArrayList(HistoryCtx.PrintedFile) = .empty;
    var printed_at: std.ArrayList(usize) = .empty;

    var dir = resolved.openDirectory(io, alloc) catch |err| return accessError(err);
    defer dir.close(io);

    const is_gcodes = extended and std.mem.eql(u8, resolved.root.name, "gcodes");
    const root_perms = resolved.root.permissions();

    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (!std.unicode.utf8ValidateSlice(entry.name)) continue;
        const lstat = if (entry.kind == .unknown) (dir.statFile(io, entry.name, .{ .follow_symlinks = false }) catch continue) else null;
        const kind = if (lstat) |st| st.kind else entry.kind;
        const name = try alloc.dupe(u8, entry.name);
        const child_rel = if (resolved.rel.len == 0) name else try alloc.print("{s}/{s}", .{ resolved.rel, name });
        if (pathExcluded(ctx.excludes, resolved.root.name, child_rel)) continue;
        var child: Resolved = .{ .root = resolved.root, .rel = child_rel, .abs = "" };
        const stat = (if (kind != .sym_link and kind != .unknown) lstat else null) orelse try entryStat(io, alloc, dir, name, kind, child) orelse continue;
        const permissions = if (std.mem.eql(u8, name, ".git")) "" else if (kind == .sym_link and stat.kind == .file) "r" else root_perms;
        const mtime = mtimeSecs(stat);
        const size = sizeI64(stat.size);
        switch (stat.kind) {
            .directory => try dirs.append(alloc, .{
                .name = name,
                .modified = mtime,
                .size = size,
                .permissions = permissions,
            }),
            .file => {
                var meta_json: ?[]const u8 = null;
                if (is_gcodes and isGcodeExt(name)) {
                    child.abs = try std.Io.Dir.path.join(alloc, &.{ resolved.abs, name });
                    if (ctx.cachedMetadataRaw(alloc, child.abs, stat.size, mtime)) |cached| {
                        meta_json = cached;
                        try printed.append(alloc, .{ .filename = child_rel, .modified = mtime });
                        try printed_at.append(alloc, files.items.len);
                    } else if (fileRecord(ctx, alloc, child, .parse, stat)) |metadata| {
                        meta_json = ctx.cachedMetadataRaw(alloc, child.abs, stat.size, mtime) orelse
                            try std.json.Stringify.valueAlloc(alloc, jv.StringifyValue{ .value = metadata }, .{});
                        const meta_fn = if (metadata.object.get("filename")) |f| if (f == .string) f.string else child_rel else child_rel;
                        const meta_mod = if (metadata.object.get("modified")) |m| if (m == .float) m.float else mtime else mtime;
                        try printed.append(alloc, .{ .filename = meta_fn, .modified = meta_mod });
                        try printed_at.append(alloc, files.items.len);
                    } else |err| switch (err) {
                        error.MetadataNotAvailable => {},
                        error.OutOfMemory, error.Canceled => return err,
                        else => std.log.warn("no metadata for listed file {s}: {s}", .{ child_rel, @errorName(err) }),
                    }
                }
                try files.append(alloc, .{
                    .name = name,
                    .modified = mtime,
                    .size = size,
                    .permissions = permissions,
                    .meta_json = meta_json,
                });
            },
            else => {},
        }
    }

    if (ctx.history) |history| if (printed.items.len > 0) {
        history.findFileJobs(alloc, printed.items) catch |err|
            std.log.warn("could not read the last jobs of listed files: {}", .{err});
        for (printed.items, printed_at.items) |file, at| if (file.job) |job| {
            files.items[at].job = job;
        };
    };

    var total: u64 = 0;
    var used: u64 = 0;
    var free: u64 = 0;
    if (phobos_disk_usage(dir.handle, &total, &used, &free) != 0) return error.DiskUsageUnavailable;

    if (dirs.items.len >= 2) {
        util_sort.stable(DirEntry, dirs.items, {}, struct {
            fn lessThan(_: void, a: DirEntry, b: DirEntry) bool {
                return std.mem.lessThan(u8, a.name, b.name);
            }
        }.lessThan);
    }
    if (files.items.len >= 2) {
        util_sort.stable(FileEntry, files.items, {}, struct {
            fn lessThan(_: void, a: FileEntry, b: FileEntry) bool {
                return std.mem.lessThan(u8, a.name, b.name);
            }
        }.lessThan);
    }

    var cap: usize = 256 + dirs.items.len * 96 + files.items.len * 128;
    for (files.items) |f| if (f.meta_json) |m| {
        cap += m.len;
    };
    var aw: std.Io.Writer.Allocating = try .initCapacity(alloc, cap);
    errdefer aw.deinit();
    const w = &aw.writer;

    w.writeAll("{\"result\":{\"dirs\":[") catch return error.OutOfMemory;
    for (dirs.items, 0..) |d, i| {
        if (i != 0) w.writeByte(',') catch return error.OutOfMemory;
        w.writeAll("{\"modified\":") catch return error.OutOfMemory;
        jv.writeJsonFloat(w, d.modified) catch return error.OutOfMemory;
        w.print(",\"size\":{d},\"permissions\":", .{d.size}) catch return error.OutOfMemory;
        jv.writeJsonString(w, d.permissions) catch return error.OutOfMemory;
        w.writeAll(",\"dirname\":") catch return error.OutOfMemory;
        jv.writeJsonString(w, d.name) catch return error.OutOfMemory;
        w.writeByte('}') catch return error.OutOfMemory;
    }

    w.writeAll("],\"files\":[") catch return error.OutOfMemory;
    for (files.items, 0..) |f, i| {
        if (i != 0) w.writeByte(',') catch return error.OutOfMemory;
        w.writeByte('{') catch return error.OutOfMemory;
        if (f.meta_json) |mj| {
            var saw_mod = false;
            var saw_size = false;
            var saw_perms = false;
            var first_field = true;
            if (raw_scan.ObjectIter.init(mj, jv.max_value_depth)) |iter_init| {
                var iter = iter_init;
                while (iter.next() catch null) |field| {
                    if (!field.key_has_escape) {
                        if (std.mem.eql(u8, field.key, "filename")) continue;
                        if (f.job != null and (std.mem.eql(u8, field.key, "print_start_time") or std.mem.eql(u8, field.key, "job_id"))) continue;
                        if (std.mem.eql(u8, field.key, "modified")) saw_mod = true;
                        if (std.mem.eql(u8, field.key, "size")) saw_size = true;
                        if (std.mem.eql(u8, field.key, "permissions")) saw_perms = true;
                    }
                    if (!first_field) w.writeByte(',') catch return error.OutOfMemory;
                    first_field = false;
                    w.writeByte('"') catch return error.OutOfMemory;
                    w.writeAll(field.key) catch return error.OutOfMemory;
                    w.writeAll("\":") catch return error.OutOfMemory;
                    w.writeAll(mj[field.val_start..field.val_end]) catch return error.OutOfMemory;
                }
            } else |_| {}
            if (!saw_mod) {
                if (!first_field) w.writeByte(',') catch return error.OutOfMemory;
                first_field = false;
                w.writeAll("\"modified\":") catch return error.OutOfMemory;
                jv.writeJsonFloat(w, f.modified) catch return error.OutOfMemory;
            }
            if (!saw_size) {
                if (!first_field) w.writeByte(',') catch return error.OutOfMemory;
                first_field = false;
                w.print("\"size\":{d}", .{f.size}) catch return error.OutOfMemory;
            }
            if (!saw_perms) {
                if (!first_field) w.writeByte(',') catch return error.OutOfMemory;
                first_field = false;
                w.writeAll("\"permissions\":") catch return error.OutOfMemory;
                jv.writeJsonString(w, f.permissions) catch return error.OutOfMemory;
            }
            if (!first_field) w.writeByte(',') catch return error.OutOfMemory;
            w.writeAll("\"filename\":") catch return error.OutOfMemory;
            jv.writeJsonString(w, f.name) catch return error.OutOfMemory;
            if (f.job) |job| {
                w.writeAll(",\"print_start_time\":") catch return error.OutOfMemory;
                jv.writeJsonFloat(w, job.start_time) catch return error.OutOfMemory;
                w.writeAll(",\"job_id\":") catch return error.OutOfMemory;
                jv.writeJsonString(w, job.job_id) catch return error.OutOfMemory;
            }
        } else {
            w.writeAll("\"modified\":") catch return error.OutOfMemory;
            jv.writeJsonFloat(w, f.modified) catch return error.OutOfMemory;
            w.print(",\"size\":{d},\"permissions\":", .{f.size}) catch return error.OutOfMemory;
            jv.writeJsonString(w, f.permissions) catch return error.OutOfMemory;
            w.writeAll(",\"filename\":") catch return error.OutOfMemory;
            jv.writeJsonString(w, f.name) catch return error.OutOfMemory;
        }
        w.writeByte('}') catch return error.OutOfMemory;
    }

    w.print("],\"disk_usage\":{{\"total\":{d},\"used\":{d},\"free\":{d}}},\"root_info\":{{\"name\":", .{
        std.math.lossyCast(i64, total),
        std.math.lossyCast(i64, used),
        std.math.lossyCast(i64, free),
    }) catch return error.OutOfMemory;
    jv.writeJsonString(w, resolved.root.name) catch return error.OutOfMemory;
    w.writeAll(",\"permissions\":") catch return error.OutOfMemory;
    jv.writeJsonString(w, root_perms) catch return error.OutOfMemory;
    w.writeAll("}}}") catch return error.OutOfMemory;
    return try aw.toOwnedSlice();
}

/// Moonraker answers a request for a missing directory with 400.
fn missingDirectory(path: []const u8) error{NotFound} {
    return error_text.failWith(error.NotFound, .bad_request, "Directory does not exist ({s})", .{path});
}

/// Moonraker answers changes below a read-only root with 405.
fn readOnlyDirectory() error{Forbidden} {
    return error_text.failWith(error.Forbidden, .method_not_allowed, "Operation Not Supported", .{});
}

/// `accessError` of a change that creates or replaces `path`. Moonraker passes
/// on the operating system's refusals with 400.
fn creationError(err: anyerror, path: []const u8) anyerror {
    return switch (accessError(err)) {
        error.NotFound => error_text.failWith(error.NotFound, .bad_request, "No such file or directory: '{s}'", .{path}),
        error.FileExists => error_text.fail(error.FileExists, "File exists: '{s}'", .{path}),
        else => |e| e,
    };
}

fn readDirectory(ctx: *FileCtx, io: std.Io, alloc: std.mem.Allocator, resolved: Resolved, extended: bool) !std.json.Value {
    var dirs: std.json.Array = .init(alloc);
    var files: std.json.Array = .init(alloc);
    // Files with metadata, and their places in `files`.
    var printed: std.ArrayList(HistoryCtx.PrintedFile) = .empty;
    var printed_at: std.ArrayList(usize) = .empty;

    var dir = resolved.openDirectory(io, alloc) catch |err| return accessError(err);
    defer dir.close(io);

    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (!std.unicode.utf8ValidateSlice(entry.name)) continue;
        const lstat = if (entry.kind == .unknown) (dir.statFile(io, entry.name, .{ .follow_symlinks = false }) catch continue) else null;
        const kind = if (lstat) |st| st.kind else entry.kind;
        const child_rel = if (resolved.rel.len == 0) entry.name else try alloc.print("{s}/{s}", .{ resolved.rel, entry.name });
        if (pathExcluded(ctx.excludes, resolved.root.name, child_rel)) continue;
        var child: Resolved = .{ .root = resolved.root, .rel = child_rel, .abs = "" };
        const stat = (if (kind != .sym_link and kind != .unknown) lstat else null) orelse try entryStat(io, alloc, dir, entry.name, kind, child) orelse continue;
        const permissions = if (std.mem.eql(u8, entry.name, ".git")) "" else if (kind == .sym_link and stat.kind == .file) "r" else resolved.root.permissions();
        var info = try buildPathInfo(alloc, stat, permissions);
        switch (stat.kind) {
            .directory => {
                try info.object.put(alloc, "dirname", .{ .string = try alloc.dupe(u8, entry.name) });
                try dirs.append(info);
            },
            .file => {
                if (extended and std.mem.eql(u8, resolved.root.name, "gcodes") and isGcodeExt(entry.name)) {
                    child.abs = try std.Io.Dir.path.join(alloc, &.{ resolved.abs, entry.name });
                    // A file without metadata is still listed (`gcode_metadata.get(rel, {})`).
                    const record: anyerror!std.json.Value = if (ctx.cachedMetadata(alloc, child.abs, stat.size, mtimeSecs(stat))) |cached|
                        cached
                    else
                        fileRecord(ctx, alloc, child, .parse, stat);
                    if (record) |metadata| {
                        var fields = metadata.object.iterator();
                        while (fields.next()) |field| try info.object.put(alloc, field.key_ptr.*, field.value_ptr.*);
                        try printed.append(alloc, .{ .filename = metadata.object.get("filename").?.string, .modified = metadata.object.get("modified").?.float });
                        try printed_at.append(alloc, files.items.len);
                    } else |err| switch (err) {
                        error.MetadataNotAvailable => {},
                        error.OutOfMemory, error.Canceled => return err,
                        else => std.log.warn("no metadata for listed file {s}: {s}", .{ child_rel, @errorName(err) }),
                    }
                }
                try info.object.put(alloc, "filename", .{ .string = try alloc.dupe(u8, entry.name) });
                try files.append(info);
            },
            else => {},
        }
    }

    if (ctx.history) |history| {
        history.findFileJobs(alloc, printed.items) catch |err|
            std.log.warn("could not read the last jobs of listed files: {}", .{err});
        for (printed.items, printed_at.items) |file, at| if (file.job) |job| setLastJob(&files.items[at].object, job);
    }

    // Readdir order is filesystem-dependent; sort by name (as get_file_list
    // sorts by path, loadBackups by name) so a seeded replay of the same
    // tree serializes byte-for-byte (DST).
    try sortByField(alloc, dirs.items, "dirname");
    try sortByField(alloc, files.items, "filename");

    var out: std.json.ObjectMap = .empty;
    try out.put(alloc, "dirs", .{ .array = dirs });
    try out.put(alloc, "files", .{ .array = files });
    try out.put(alloc, "disk_usage", try diskUsage(alloc, dir));

    var root_info: std.json.ObjectMap = .empty;
    try root_info.put(alloc, "name", .{ .string = resolved.root.name });
    try root_info.put(alloc, "permissions", .{ .string = resolved.root.permissions() });
    try out.put(alloc, "root_info", .{ .object = root_info });

    return .{ .object = out };
}

fn sortByField(alloc: std.mem.Allocator, items: []std.json.Value, field: []const u8) !void {
    if (items.len < 2) return;
    const Decorated = struct { name: []const u8, value: std.json.Value };
    const decorated = try alloc.alloc(Decorated, items.len);
    defer alloc.free(decorated);
    for (items, decorated) |item, *slot| {
        slot.* = .{ .name = item.object.get(field).?.string, .value = item };
    }
    util_sort.stable(Decorated, decorated, {}, struct {
        fn lessThan(_: void, a: Decorated, b: Decorated) bool {
            return std.mem.lessThan(u8, a.name, b.name);
        }
    }.lessThan);
    for (decorated, items) |entry, *slot| slot.* = entry.value;
}

/// `{ "total", "used", "free" }` matching shutil.disk_usage._asdict().
fn diskUsage(alloc: std.mem.Allocator, dir: Dir) !std.json.Value {
    var obj: std.json.ObjectMap = .empty;
    var total: u64 = 0;
    var used: u64 = 0;
    var free: u64 = 0;
    // shutil.disk_usage raises on failure, so Moonraker answers 500 too.
    if (phobos_disk_usage(dir.handle, &total, &used, &free) != 0) return error.DiskUsageUnavailable;
    try obj.put(alloc, "total", .{ .integer = std.math.lossyCast(i64, total) });
    try obj.put(alloc, "used", .{ .integer = std.math.lossyCast(i64, used) });
    try obj.put(alloc, "free", .{ .integer = std.math.lossyCast(i64, free) });
    return .{ .object = obj };
}

/// Returns 0, or the fstatvfs errno with the outputs unchanged.
extern "c" fn phobos_disk_usage(fd: c_int, total: *u64, used: *u64, available: *u64) c_int;

pub fn availableBytes(dir: Dir) !u64 {
    var total: u64 = undefined;
    var used: u64 = undefined;
    var available: u64 = undefined;
    if (phobos_disk_usage(dir.handle, &total, &used, &available) != 0) return error.DiskUsageUnavailable;
    return available;
}

const WritablePath = struct {
    ctx: *FileCtx,
    io: std.Io,
    path: []const u8,
    resolved: Resolved,
};

fn resolveWritablePath(ctx_ptr: *anyopaque, params: std.json.Value, alloc: std.mem.Allocator) anyerror!WritablePath {
    const ctx: *FileCtx = @ptrCast(@alignCast(ctx_ptr));
    const io = try ctx.requireIo();
    const path = try webreq.required([]const u8, params, "path");
    const resolved = try resolveRequestPath(ctx, alloc, path);
    if (!resolved.root.full_access) return readOnlyDirectory();
    return .{ .ctx = ctx, .io = io, .path = path, .resolved = resolved };
}

// --- POST /server/files/directory (mkdir) ---

pub fn handlePostDirectory(ctx_ptr: *anyopaque, params: std.json.Value, alloc: std.mem.Allocator) anyerror!std.json.Value {
    const wp = try resolveWritablePath(ctx_ptr, params, alloc);
    const ctx = wp.ctx;
    const io = wp.io;
    const path = wp.path;
    const resolved = wp.resolved;
    if (resolved.rel.len == 0) return error_text.failWith(error.Forbidden, .bad_request, "File exists: '{s}'", .{path});

    ctx.lockChanges(io);
    defer ctx.changes.leave(io);
    // Keyed lost-response retry: replay success without re-creating/re-notifying;
    // unkeyed retries keep Moonraker os.mkdir semantics (400 on existing).
    const idem_key = webreq.optional([]const u8, params, jsonrpc.idempotency_key_key) catch null;
    const identity = try replayIdentity(alloc, null, resolved);
    if (ctx.mkdir_replays.find(idem_key, identity) != null) {
        return buildNotifyInfo(io, alloc, "create_dir", resolved.root, resolved.rel, resolved.abs, null);
    }

    // os.mkdir: a missing parent or an existing entry is a 400 error.
    var parent = resolved.parent(io, alloc, .{}) catch |err| return switch (accessError(err)) {
        error.NotFound => error_text.fail(error.InvalidParams, "No such file or directory: '{s}'", .{path}),
        else => |e| e,
    };
    defer parent.close(io);
    parent.dir.createDir(io, parent.name, .default_dir) catch |err| return creationError(err, path);
    parent.sync(io) catch |err| return accessError(err);
    ctx.mkdir_replays.record(ctx.gpa, idem_key, identity, "create_dir");

    const info = try buildNotifyInfo(io, alloc, "create_dir", resolved.root, resolved.rel, resolved.abs, null);
    emitFilelistChanged(ctx, io, alloc, info);
    return info;
}

// --- DELETE /server/files/directory (rmdir, optional recursive force) ---

pub fn handleDeleteDirectory(ctx_ptr: *anyopaque, params: std.json.Value, alloc: std.mem.Allocator) anyerror!std.json.Value {
    const wp = try resolveWritablePath(ctx_ptr, params, alloc);
    const ctx = wp.ctx;
    const io = wp.io;
    const path = wp.path;
    const resolved = wp.resolved;
    if (resolved.rel.len == 0) return error_text.failWith(error.Forbidden, .bad_request, "Cannot delete root directory", .{});
    ctx.lockChanges(io);
    defer ctx.changes.leave(io);
    if (try resolvedKind(io, alloc, resolved) != .dir) return missingDirectory(path);
    const force = ((try webreq.optional(bool, params, "force")) orelse false);
    // Guard applies to both rmdir flavors regardless of `force` so neither
    // entry point can bypass the active-print loaded-file check.
    try ctx.checkInUse(resolved, true);
    var parent = resolved.parent(io, alloc, .{}) catch |err| return accessError(err);
    defer parent.close(io);
    if (force) {
        parent.dir.deleteTree(io, parent.name) catch |err| return accessError(err);
    } else {
        parent.dir.deleteDir(io, parent.name) catch |err| return accessError(err);
    }
    parent.sync(io) catch |err| return accessError(err);
    ctx.moveRecords(.{ .root = resolved.root, .rel = resolved.rel }, null);

    const info = try buildNotifyInfo(io, alloc, "delete_dir", resolved.root, resolved.rel, resolved.abs, null);
    emitFilelistChanged(ctx, io, alloc, info);
    return info;
}

// --- POST /server/files/move  and  POST /server/files/copy ---

pub fn handleMove(ctx_ptr: *anyopaque, params: std.json.Value, alloc: std.mem.Allocator) anyerror!std.json.Value {
    return moveOrCopy(ctx_ptr, params, alloc, true);
}

pub fn handleCopy(ctx_ptr: *anyopaque, params: std.json.Value, alloc: std.mem.Allocator) anyerror!std.json.Value {
    return moveOrCopy(ctx_ptr, params, alloc, false);
}

fn moveOrCopy(ctx_ptr: *anyopaque, params: std.json.Value, alloc: std.mem.Allocator, is_move: bool) anyerror!std.json.Value {
    const ctx: *FileCtx = @ptrCast(@alignCast(ctx_ptr));
    const io = try ctx.requireIo();
    const source = try webreq.required([]const u8, params, "source");
    const dest = try webreq.required([]const u8, params, "dest");
    const src = try resolveRequestPath(ctx, alloc, source);
    const dst = try resolveRequestPath(ctx, alloc, dest);
    if (!dst.root.full_access) return error_text.failWith(error.Forbidden, .bad_request, "Destination path is read-only: {s}", .{dst.root.name});
    ctx.lockChanges(io);
    defer ctx.changes.leave(io);
    const idem_key = webreq.optional([]const u8, params, jsonrpc.idempotency_key_key) catch null;
    const src_kind = try resolvedKind(io, alloc, src);
    if (src_kind == .missing) {
        // Keyed lost-response retry: source is gone; replay only if computed
        // target still exists (guards reused key after unrelated deletion).
        // A directory target either received the source or is the moved dir.
        if (is_move) for ([_]Resolved{ dst, try childResolved(alloc, dst, std.Io.Dir.path.basename(src.abs)) }) |moved| {
            const recorded = ctx.move_replays.find(idem_key, try replayIdentity(alloc, src, moved)) orelse continue;
            if (try resolvedKind(io, alloc, moved) == .missing) continue;
            return buildNotifyInfo(io, alloc, recorded, moved.root, moved.rel, moved.abs, .{ .root = src.root, .rel = src.rel });
        };
        return error_text.failWith(error.NotFound, .bad_request, "File {s} does not exist", .{source});
    }
    // file_manager.py checks the requested destination, then a moved source.
    const dst_kind = try resolvedKind(io, alloc, dst);
    if (dst_kind != .missing) try ctx.checkInUse(dst, dst_kind == .dir);
    if (is_move) {
        if (!src.root.full_access) return error_text.failWith(error.Forbidden, .bad_request, "Source path is read-only, cannot move: {s}", .{src.root.name});
        try ctx.checkInUse(src, src_kind == .dir);
    }
    // shutil.move and copy2 place the source inside an existing directory;
    // copytree creates its destination and refuses an existing one.
    const copies_tree = !is_move and src_kind == .dir;
    const target = if (dst_kind == .dir and !copies_tree) try childResolved(alloc, dst, std.Io.Dir.path.basename(src.abs)) else dst;
    if (std.mem.eql(u8, src.abs, target.abs)) {
        if (!is_move or src_kind == .dir) return error_text.fail(error.InvalidParams, "'{s}' and '{s}' are the same file", .{ source, dest });
        if (dst_kind == .dir) return creationError(error.FileExists, dest);
        // rename(2) of a file onto itself does nothing and succeeds.
        const info = try buildNotifyInfo(io, alloc, "move_file", target.root, target.rel, target.abs, .{ .root = src.root, .rel = src.rel });
        emitFilelistChanged(ctx, io, alloc, info);
        return info;
    }
    if (src_kind == .dir and std.mem.startsWith(u8, target.abs, src.abs) and
        target.abs.len > src.abs.len and target.abs[src.abs.len] == std.Io.Dir.path.sep)
        return error_text.fail(error.InvalidParams, "Cannot {s} a directory '{s}' into itself '{s}'.", .{ if (is_move) "move" else "copy", source, dest });

    const identity = try replayIdentity(alloc, src, target);
    if (!is_move) {
        // Keyed lost-response retry: replay without re-copying/re-notifying if
        // target still exists (reused key for different paths misses; vanished
        // target re-copies). Keyless retries fall through (`modify_file` parity).
        if (ctx.copy_replays.find(idem_key, identity)) |recorded| {
            if (try resolvedKind(io, alloc, target) != .missing) {
                return buildNotifyInfo(io, alloc, recorded, target.root, target.rel, target.abs, null);
            }
        }
        if (copies_tree and dst_kind != .missing) return creationError(error.FileExists, dest);
    } else if (dst_kind != .missing and (dst_kind == .dir or src_kind == .dir) and try resolvedKind(io, alloc, target) != .missing) {
        // shutil.move never overwrites inside a directory, nor a file with one.
        return creationError(error.FileExists, dest);
    }

    var action: []const u8 = undefined;
    if (is_move) {
        var sp = src.parent(io, alloc, .{}) catch |err| return accessError(err);
        defer sp.close(io);
        var dp = target.parent(io, alloc, .{}) catch |err| return creationError(err, dest);
        defer dp.close(io);
        sp.dir.rename(sp.name, dp.dir, dp.name, io) catch |err| switch (err) {
            error.CrossDevice => moveByCopy(ctx, io, alloc, src, target, sp, dp, src_kind) catch |copy_err| {
                if (copy_err == error.SourceNotRemoved and src_kind == .dir) ctx.moveRemovedRecords(io, alloc, src, target) catch |record_err|
                    std.log.warn("stored metadata below {s} not updated: {s}", .{ src.rel, @errorName(record_err) });
                return accessError(copy_err);
            },
            else => return accessError(err),
        };
        // Directory entries are not durable until the directories sync;
        // fsync both sides so the move survives power loss. Skip the second
        // sync when source and destination share the same parent directory.
        sp.sync(io) catch |err| return accessError(err);
        const same_parent = std.mem.eql(u8, src.root.path, target.root.path) and
            std.mem.eql(u8, std.Io.Dir.path.dirname(src.rel) orelse "", std.Io.Dir.path.dirname(target.rel) orelse "");
        if (!same_parent) dp.sync(io) catch |err| return accessError(err);
        ctx.moveRecords(.{ .root = src.root, .rel = src.rel }, .{ .root = target.root, .rel = target.rel });
        action = if (src_kind == .dir) "move_dir" else "move_file";
        // The next metadata request stores them again under the new name.
        if (src_kind != .dir) {
            removeThumbnails(io, ctx.gpa, src);
            removeThumbnails(io, ctx.gpa, target);
        }
        ctx.move_replays.record(ctx.gpa, idem_key, identity, action);
    } else if (src_kind == .dir) {
        try ctx.outsideCore(io, copyTree, .{ io, alloc, src, target });
        action = "create_dir";
        ctx.copy_replays.record(ctx.gpa, idem_key, identity, action);
    } else {
        var staged = ctx.outsideCore(io, Resolved.stageCopy, .{ src, io, alloc, target }) catch |err| return creationError(err, dest);
        defer staged.deinit(io);
        // Printing may have started during the copy.
        try ctx.checkInUse(target, false);
        action = if (try resolvedKind(io, alloc, target) == .file) "modify_file" else "create_file";
        staged.publish(io) catch |err| return accessError(err);
        ctx.copy_replays.record(ctx.gpa, idem_key, identity, action);
    }
    const info = try buildNotifyInfo(io, alloc, action, target.root, target.rel, target.abs, if (is_move) .{ .root = src.root, .rel = src.rel } else null);
    emitFilelistChanged(ctx, io, alloc, info);
    return info;
}

/// Cross-filesystem move (Core held on entry, released during copy). Discards
/// failed copy; removes source only after full copy succeeds (failed/canceled
/// removal may leave partial source deleted, copy kept).
fn moveByCopy(ctx: *const FileCtx, io: std.Io, alloc: std.mem.Allocator, source: Resolved, target: Resolved, source_parent: Resolved.Parent, target_parent: Resolved.Parent, kind: StatKind) !void {
    if (kind == .dir) {
        if (try resolvedKind(io, alloc, target) != .missing) return error.FileExists;
        errdefer target_parent.dir.deleteTree(io, target_parent.name) catch |cleanup|
            std.log.warn("partial copy {s} left behind: {s}", .{ target.rel, @errorName(cleanup) });
        try ctx.outsideCore(io, copyTree, .{ io, alloc, source, target });
        try ctx.checkInUse(source, true);
    } else {
        var staged = try ctx.outsideCore(io, Resolved.stageCopy, .{ source, io, alloc, target });
        defer staged.deinit(io);
        // Printing may have started during the copy.
        try ctx.checkInUse(source, false);
        try ctx.checkInUse(target, false);
        try staged.publish(io);
    }
    const removed = if (kind == .dir) source_parent.dir.deleteTree(io, source_parent.name) else source_parent.dir.deleteFile(io, source_parent.name);
    removed catch |err| {
        if (err == error.Canceled) return err;
        std.log.warn("moved {s} but could not remove it: {s}", .{ source.abs, @errorName(err) });
        return error.SourceNotRemoved;
    };
}

fn resolvedKind(io: std.Io, alloc: std.mem.Allocator, path: Resolved) !StatKind {
    const info = path.stat(io, alloc) catch |err| switch (err) {
        error.FileNotFound, error.NotFound, error.NotDir => return .missing,
        else => return accessError(err),
    };
    return switch (info.kind) {
        .file => .file,
        .directory => .dir,
        else => .other,
    };
}

fn copyTree(io: std.Io, gpa: std.mem.Allocator, source: Resolved, destination: Resolved) !void {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const alloc = arena.allocator();
    var target = try destination.parent(io, alloc, .{ .make_path = true, .follow_leaf = true });
    defer target.close(io);
    var source_dir = try source.openDirectory(io, alloc);
    defer source_dir.close(io);
    var source_buf: [Dir.max_path_bytes]u8 = undefined;
    var target_buf: [Dir.max_path_bytes]u8 = undefined;
    const source_real = source_buf[0..try source_dir.realPath(io, &source_buf)];
    const parent_real = target_buf[0..try target.dir.realPath(io, &target_buf)];
    const target_real = try std.Io.Dir.path.resolveAlloc(alloc, &.{ parent_real, target.name });
    if (std.mem.eql(u8, source_real, target_real) or
        (std.mem.startsWith(u8, target_real, source_real) and target_real.len > source_real.len and target_real[source_real.len] == std.Io.Dir.path.sep)) return error.InvalidParams;
    try target.dir.createDirPath(io, target.name);
    try target.sync(io);
    var walker = try RootWalker.init(io, alloc, source, .{ .copy = target_real });
    defer walker.deinit(io);
    var directories: std.ArrayList(struct { path: Resolved, mtime: std.Io.Timestamp }) = .empty;
    try directories.append(alloc, .{ .path = destination, .mtime = (try source_dir.stat(io)).mtime });
    while (try walker.next(io)) |entry| {
        const from = try childResolved(alloc, source, entry.path);
        const to = try childResolved(alloc, destination, entry.path);
        switch (entry.kind) {
            .directory => {
                var parent = try to.parent(io, alloc, .{ .make_path = true, .follow_leaf = true });
                defer parent.close(io);
                try parent.dir.createDirPath(io, parent.name);
                try parent.sync(io);
                try directories.append(alloc, .{ .path = to, .mtime = (try from.stat(io, alloc)).mtime });
            },
            .file => try from.copyTo(io, alloc, to),
            // shutil.copytree copies the target of a linked file.
            .sym_link => if (try entryStat(io, alloc, entry.dir, entry.basename, entry.kind, from)) |st| {
                if (st.kind == .file) try from.copyTo(io, alloc, to);
            },
            else => {},
        }
    }
    // shutil.copytree keeps directory times. Filling a directory changes its own.
    for (directories.items) |directory| {
        var parent = try directory.path.parent(io, alloc, .{ .follow_leaf = true });
        defer parent.close(io);
        try parent.dir.setTimestamps(io, parent.name, .{ .modify_timestamp = .init(directory.mtime) });
    }
}

fn childResolved(alloc: std.mem.Allocator, base: Resolved, child: []const u8) !Resolved {
    const rel = try std.Io.Dir.path.join(alloc, &.{ base.rel, child });
    errdefer alloc.free(rel);
    return .{ .root = base.root, .rel = rel, .abs = try std.Io.Dir.path.join(alloc, &.{ base.abs, child }) };
}

// ---------------------------------------------------------------------------
// DELETE /server/files/delete_file → server.files.delete_file (WS-only)
// Also the implementation backing DELETE /server/files/<root>/<path>.
// ---------------------------------------------------------------------------

pub fn handleDeleteFile(ctx_ptr: *anyopaque, params: std.json.Value, alloc: std.mem.Allocator) anyerror!std.json.Value {
    const ctx: *FileCtx = @ptrCast(@alignCast(ctx_ptr));
    const path = try webreq.required([]const u8, params, "path");
    return deleteFileImpl(ctx, alloc, path);
}

pub fn deleteFileImpl(ctx: *FileCtx, alloc: std.mem.Allocator, path: []const u8) anyerror!std.json.Value {
    const io = try ctx.requireIo();
    const resolved = try resolveRequestPath(ctx, alloc, path);
    if (!resolved.root.full_access) return error_text.failWith(error.Forbidden, .method_not_allowed, "Path not available for DELETE: {s}", .{path});
    ctx.lockChanges(io);
    defer ctx.changes.leave(io);
    if (try resolvedKind(io, alloc, resolved) != .file) return error_text.failWith(error.NotFound, .bad_request, "Invalid file path: {s}", .{path});
    try ctx.checkInUse(resolved, false);
    var parent = resolved.parent(io, alloc, .{}) catch |err| return accessError(err);
    defer parent.close(io);
    parent.dir.deleteFile(io, parent.name) catch |err| return accessError(err);
    parent.sync(io) catch |err| return accessError(err);
    removeThumbnails(io, ctx.gpa, resolved);
    ctx.moveRecords(.{ .root = resolved.root, .rel = resolved.rel }, null);

    const info = try buildNotifyInfo(io, alloc, "delete_file", resolved.root, resolved.rel, resolved.abs, null);
    emitFilelistChanged(ctx, io, alloc, info);
    return info;
}

// --- GET /server/files/metadata → server.files.metadata ---
// Returns cached stat-derived and parsed gcode metadata.

pub fn handleMetadata(ctx_ptr: *anyopaque, params: std.json.Value, alloc: std.mem.Allocator) anyerror!std.json.Value {
    const ctx: *FileCtx = @ptrCast(@alignCast(ctx_ptr));
    const io = try ctx.requireIo();
    const locked = ctx.lockRead(io);
    defer if (locked) ctx.changes.leave(io);
    const resolved = try resolveGcode(ctx, alloc, try webreq.required([]const u8, params, "filename"));
    const reads = if (!locked) ctx.beginRead(io) else null;
    defer if (reads) |counter| ctx.endRead(io, counter);
    return ctx.outsideCore(io, metadataOf, .{ ctx, alloc, resolved });
}

/// The metadata of `filename` under the gcodes root. Core stays held.
pub fn fileMetadata(ctx: *FileCtx, alloc: std.mem.Allocator, filename: []const u8) !std.json.Value {
    return metadataOf(ctx, alloc, try resolveGcode(ctx, alloc, filename));
}

fn resolveGcode(ctx: *const FileCtx, alloc: std.mem.Allocator, filename: []const u8) !Resolved {
    // Moonraker keeps metadata only for gcode files under the gcodes root;
    // anything else is 404 "Metadata not available for <filename>".
    if (!isGcodeExt(filename)) return error.MetadataNotAvailable;
    const req = try alloc.print("gcodes/{s}", .{filename});
    return resolveRequestPath(ctx, alloc, req);
}

/// The metadata of a gcode file with the last job that printed it. Needs no Core.
fn metadataOf(ctx: *FileCtx, alloc: std.mem.Allocator, resolved: Resolved) !std.json.Value {
    return withLastJob(ctx, alloc, try fileRecord(ctx, alloc, resolved, .parse, null));
}

/// The metadata of a gcode file from the cache. An uncached file is parsed, or
/// has no metadata with `.cached`. When `known_stat` is supplied, the caller
/// already checked `cachedMetadata` for that `(size, mtime)`.
fn fileRecord(ctx: *FileCtx, alloc: std.mem.Allocator, resolved: Resolved, uncached: enum { cached, parse }, known_stat: ?std.Io.File.Stat) !std.json.Value {
    const io = try ctx.requireIo();
    const file = resolved.openFile(io, alloc) catch |err| return switch (accessError(err)) {
        error.NotFound => error.MetadataNotAvailable,
        else => |e| e,
    };
    defer file.close(io);
    const st = known_stat orelse try file.stat(io);
    const mtime = mtimeSecs(st);

    if (known_stat == null) {
        // Return the cached record if the file is unchanged (size + mtime). Avoids
        // re-reading and re-parsing up to 512 KiB on every request.
        if (ctx.cachedMetadata(alloc, resolved.abs, st.size, mtime)) |cached| return cached;
        if (uncached == .cached) return error.MetadataNotAvailable;
    }

    const value = try buildMetadata(io, ctx.gpa, alloc, file, st, resolved);
    ctx.cacheMetadata(resolved.abs, st.size, mtime, value);
    return value;
}

/// Add the job that last printed this version of the file. The cache keeps
/// the record without it, since a job may finish at any time.
fn withLastJob(ctx: *const FileCtx, alloc: std.mem.Allocator, value: std.json.Value) std.json.Value {
    const history = ctx.history orelse return value;
    var metadata = value.object;
    const last = history.fileJob(alloc, metadata.get("filename").?.string, metadata.get("modified").?.float) catch |err| {
        std.log.warn("could not read the last job of a gcode file: {}", .{err});
        return value;
    } orelse return value;
    setLastJob(&metadata, last);
    return .{ .object = metadata };
}

/// Both keys are already present, so neither put allocates.
fn setLastJob(metadata: *std.json.ObjectMap, job: HistoryCtx.FileJob) void {
    metadata.putAssumeCapacity("print_start_time", .{ .float = job.start_time });
    metadata.putAssumeCapacity("job_id", .{ .string = job.job_id });
}

/// Build the metadata record: file stat, then the fields `gcode_metadata` finds
/// in the first and last part of the file. `st` is the open file's stat.
/// Transient reads use gpa; only the returned JSON survives in response_alloc.
fn buildMetadata(io: std.Io, gpa: std.mem.Allocator, response_alloc: std.mem.Allocator, file: std.Io.File, st: std.Io.File.Stat, resolved: Resolved) !std.json.Value {
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    const alloc = scratch.allocator();
    var obj: std.json.ObjectMap = .empty;
    try obj.put(alloc, "size", .{ .integer = sizeI64(st.size) });
    try obj.put(alloc, "modified", .{ .float = mtimeSecs(st) });
    try obj.put(alloc, "uuid", .{ .string = try stableUuid(alloc, resolved.rel) });
    try obj.put(alloc, "print_start_time", .null);
    try obj.put(alloc, "job_id", .null);
    try obj.put(alloc, "filename", .{ .string = resolved.rel });
    try obj.put(alloc, "file_processors", .{ .array = .init(alloc) });

    const header = try readMetadataHeader(io, alloc, file, st.size);
    const footer = if (st.size <= header.len) header else try readWindow(io, alloc, file, st.size -| metadata_window_bytes, metadata_window_bytes);
    const parsed = try gcode_metadata.parse(alloc, header, footer, st.size);
    inline for (@typeInfo(gcode_metadata.Metadata).@"struct".field_names) |name| {
        if (@field(parsed.metadata, name)) |value| try obj.put(alloc, name, try metadataValue(alloc, value));
    }
    const thumbs = try thumbnailsJson(io, alloc, resolved, parsed.thumbnails);
    if (thumbs.array.items.len != 0) try obj.put(alloc, "thumbnails", thumbs);
    var parsing_errors: std.json.Array = .init(alloc);
    for (parsed.errors) |failure| {
        var entry: std.json.ObjectMap = .empty;
        try entry.put(alloc, "field", .{ .string = failure.field });
        try entry.put(alloc, "message", .{ .string = failure.message });
        try parsing_errors.append(.{ .object = entry });
    }
    try obj.put(alloc, "parsing_errors", .{ .array = parsing_errors });

    return jv.deepCopy(response_alloc, .{ .object = obj });
}

fn metadataValue(alloc: std.mem.Allocator, value: anytype) !std.json.Value {
    return switch (@TypeOf(value)) {
        i64 => .{ .integer = value },
        f64 => .{ .float = value },
        []const u8 => .{ .string = value },
        else => blk: {
            var list: std.json.Array = try .initCapacity(alloc, value.len);
            for (value) |item| list.appendAssumeCapacity(try metadataValue(alloc, item));
            break :blk .{ .array = list };
        },
    };
}

/// JSON text does not tell a whole float from an integer. Turn the numbers that
/// `buildMetadata` stores as floats back into floats.
fn restoreFloats(record: std.json.ObjectMap) void {
    if (record.getPtr("modified")) |value| restoreFloat(value);
    const fields = @typeInfo(gcode_metadata.Metadata).@"struct";
    inline for (fields.field_names, fields.field_types) |name, T| {
        if (record.getPtr(name)) |value| switch (T) {
            ?f64 => restoreFloat(value),
            ?[]const f64 => for (value.array.items) |*item| restoreFloat(item),
            else => {},
        };
    }
}

fn restoreFloat(value: *std.json.Value) void {
    const number: f64 = switch (value.*) {
        .integer => |int| @floatFromInt(int),
        // An integer of more than 64 bits.
        .number_string => |text| std.fmt.parseFloat(f64, text) catch return,
        else => return,
    };
    value.* = .{ .float = number };
}

/// Persist embedded images; the returned paths and JSON belong to alloc. An image
/// that cannot be stored (full or read-only filesystem) is left out.
fn thumbnailsJson(io: std.Io, alloc: std.mem.Allocator, gcode: Resolved, thumbnails: []const gcode_metadata.Thumbnail) !std.json.Value {
    var thumbs: std.json.Array = try .initCapacity(alloc, thumbnails.len);
    if (!gcode.root.full_access) return .{ .array = thumbs };
    for (thumbnails) |t| {
        if (t.width <= 0 or t.height <= 0) continue;
        const size = util_b64.standard.calcSizeForSlice(t.data) catch continue;
        const image = try alloc.alloc(u8, size);
        util_b64.standard.decode(image, t.data) catch continue;
        const relative_path = try alloc.print(".thumbs/{s}-{d}x{d}.{s}", .{ std.Io.Dir.path.stem(gcode.rel), t.width, t.height, t.extension });
        const image_rel = try std.Io.Dir.path.join(alloc, &.{ std.Io.Dir.path.dirname(gcode.rel) orelse "", relative_path });
        storeThumbnail(io, alloc, .{ .root = gcode.root, .rel = image_rel, .abs = "" }, image) catch |err| switch (err) {
            error.OutOfMemory, error.Canceled, error.Forbidden => return err,
            else => {
                std.log.warn("thumbnail {s} not stored: {s}", .{ image_rel, @errorName(err) });
                continue;
            },
        };
        var tobj: std.json.ObjectMap = .empty;
        try tobj.put(alloc, "width", .{ .integer = t.width });
        try tobj.put(alloc, "height", .{ .integer = t.height });
        try tobj.put(alloc, "size", .{ .integer = sizeI64(size) });
        try tobj.put(alloc, "relative_path", .{ .string = relative_path });
        thumbs.appendAssumeCapacity(.{ .object = tobj });
    }
    return .{ .array = thumbs };
}

/// Delete the images stored for a gcode file that was deleted, moved or
/// replaced. Best effort: a leftover image is only wasted space.
fn removeThumbnails(io: std.Io, gpa: std.mem.Allocator, gcode: Resolved) void {
    if (!std.mem.eql(u8, gcode.root.name, "gcodes") or !isGcodeExt(gcode.rel)) return;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    removeThumbnailsIn(io, arena.allocator(), gcode) catch |err| switch (err) {
        error.NotFound => {},
        else => std.log.warn("thumbnails of {s} not removed: {s}", .{ gcode.rel, @errorName(err) }),
    };
}

fn removeThumbnailsIn(io: std.Io, alloc: std.mem.Allocator, gcode: Resolved) !void {
    const directory: Resolved = .{
        .root = gcode.root,
        .rel = try std.Io.Dir.path.join(alloc, &.{ std.Io.Dir.path.dirname(gcode.rel) orelse "", ".thumbs" }),
        .abs = "",
    };
    const dir = try directory.openDirectory(io, alloc);
    defer dir.close(io);
    // Deleting while iterating may skip entries on some filesystems.
    var names: std.ArrayList([]const u8) = .empty;
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (isThumbnailOf(entry.name, std.Io.Dir.path.stem(gcode.rel))) try names.append(alloc, try alloc.dupe(u8, entry.name));
    }
    for (names.items) |name| try dir.deleteFile(io, name);
}

/// True for `<stem>-<width>x<height>.<png|jpg>`, the name `thumbnailsJson` stores.
fn isThumbnailOf(name: []const u8, stem: []const u8) bool {
    if (!std.mem.startsWith(u8, name, stem) or !(std.mem.endsWith(u8, name, ".png") or std.mem.endsWith(u8, name, ".jpg"))) return false;
    if (name.len < stem.len + "-1x1.png".len or name[stem.len] != '-') return false;
    const size = name[stem.len + 1 .. name.len - ".png".len];
    const x = std.mem.findScalar(u8, size, 'x') orelse return false;
    if (x == 0 or x + 1 == size.len) return false;
    for (size, 0..) |byte, i| if (i != x and !std.ascii.isDigit(byte)) return false;
    return true;
}

/// Not synced: an image lost or cut short by a power failure differs from its
/// source and is written again on the next metadata request.
fn storeThumbnail(io: std.Io, alloc: std.mem.Allocator, target: Resolved, image: []const u8) !void {
    var parent = try target.parent(io, alloc, .{ .make_path = true });
    defer parent.close(io);
    if (try fileHolds(io, parent.dir, parent.name, image)) return;
    var output = try parent.dir.createFileAtomic(io, parent.name, .{ .replace = true });
    defer output.deinit(io);
    try output.file.writePositionalAll(io, image, 0);
    try output.replace(io);
}

/// True when `name` is a readable regular file with exactly these bytes.
fn fileHolds(io: std.Io, dir: Dir, name: []const u8, bytes: []const u8) !bool {
    const info = dir.statFile(io, name, .{ .follow_symlinks = false }) catch |err| return if (err == error.Canceled) error.Canceled else false;
    if (info.kind != .file or info.size != bytes.len) return false;
    const file = dir.openFile(io, name, .{ .follow_symlinks = false }) catch |err| return if (err == error.Canceled) error.Canceled else false;
    defer file.close(io);
    var buf: [4096]u8 = undefined;
    var offset: usize = 0;
    while (offset < bytes.len) {
        const want = bytes[offset..][0..@min(buf.len, bytes.len - offset)];
        const got = file.readPositionalAll(io, buf[0..want.len], offset) catch |err| return if (err == error.Canceled) error.Canceled else false;
        if (!std.mem.eql(u8, buf[0..got], want)) return false;
        offset += got;
    }
    return true;
}

/// Bytes parsed at each end of a G-code file. Moonraker reads 1 MiB; slicer
/// headers and config blocks fit in this, except large embedded thumbnails.
const metadata_window_bytes = 256 * 1024;
const max_metadata_header_bytes = 1024 * 1024;

/// The first window, longer when it would cut a thumbnail block.
fn readMetadataHeader(io: std.Io, alloc: std.mem.Allocator, file: std.Io.File, size: u64) ![]u8 {
    const header = try readWindow(io, alloc, file, 0, @min(size, metadata_window_bytes));
    if (size <= header.len or !gcode_metadata.endsInsideThumbnail(header)) return header;
    alloc.free(header);
    return readWindow(io, alloc, file, 0, @min(size, max_metadata_header_bytes));
}

/// Up to `len` bytes at `offset`; shorter when the file shrank.
fn readWindow(io: std.Io, alloc: std.mem.Allocator, file: std.Io.File, offset: u64, len: u64) ![]u8 {
    const buf = try alloc.alloc(u8, @intCast(len));
    errdefer alloc.free(buf);
    const got = try file.readPositionalAll(io, buf, offset);
    return alloc.realloc(buf, got);
}

/// A deterministic uuid-shaped string derived from the filename (NOT a parsed
/// gcode uuid). Stable across calls so clients can key on it.
fn stableUuid(alloc: std.mem.Allocator, seed: []const u8) ![]const u8 {
    var h = std.hash.Wyhash.init(0x9e3779b9);
    h.update(seed);
    const a = h.final();
    var h2 = std.hash.Wyhash.init(0x12345678);
    h2.update(seed);
    const b = h2.final();
    return alloc.print("{x:0>8}-{x:0>4}-{x:0>4}-{x:0>4}-{x:0>12}", .{
        @as(u32, @truncate(a >> 32)),
        @as(u16, @truncate(a >> 16)),
        @as(u16, @truncate(a)),
        @as(u16, @truncate(b >> 48)),
        @as(u48, @truncate(b)),
    });
}

// --- POST /server/files/metascan → server.files.metascan ---
// Rebuild the metadata record from the file without consulting the cache
// (after validating the file exists and is a gcode file).

pub fn handleMetascan(ctx_ptr: *anyopaque, params: std.json.Value, alloc: std.mem.Allocator) anyerror!std.json.Value {
    const ctx: *FileCtx = @ptrCast(@alignCast(ctx_ptr));
    const io = try ctx.requireIo();
    const filename = try webreq.required([]const u8, params, "filename");
    const req = try alloc.print("gcodes/{s}", .{filename});
    const missing = error_text.fail(error.NotFound, "File '{s}' does not exist", .{filename});
    const resolved = resolveRequestPath(ctx, alloc, req) catch |err| return switch (err) {
        error.OutOfMemory => err,
        else => error_text.failWith(err, .not_found, "File '{s}' does not exist", .{filename}),
    };
    if (try resolvedKind(io, alloc, resolved) != .file) return missing;
    if (!isGcodeExt(filename)) return error_text.fail(error.InvalidParams, "File {s} is not a valid gcode file", .{filename});
    ctx.lockChanges(io);
    // The estimator may run for minutes and replaces only an unchanged file, so
    // it holds up no other change.
    ctx.changes.leave(io);
    if (ctx.auto_analysis) |analysis| @import("analysis.zig").autoProcess(analysis, alloc, filename);
    return ctx.outsideCore(io, rescan, .{ ctx, io, alloc, resolved });
}

fn rescan(ctx: *FileCtx, io: std.Io, alloc: std.mem.Allocator, resolved: Resolved) !std.json.Value {
    const file = resolved.openFile(io, alloc) catch |err| return accessError(err);
    defer file.close(io);
    const st = try file.stat(io);
    const value = try buildMetadata(io, ctx.gpa, alloc, file, st, resolved);
    ctx.cacheMetadata(resolved.abs, st.size, mtimeSecs(st), value);
    return value;
}

// --- GET /server/files/thumbnails → server.files.thumbnails ---
// Returns persisted thumbnail paths relative to the gcodes root.

pub fn handleThumbnails(ctx_ptr: *anyopaque, params: std.json.Value, alloc: std.mem.Allocator) anyerror!std.json.Value {
    // Moonraker get_str("filename") is 400 "No data for argument: filename"
    // when the argument is absent. A present empty string looks up metadata
    // and returns an empty list.
    const filename = (try webreq.optional([]const u8, params, "filename")) orelse return error.MissingFilename;
    if (filename.len == 0) return .{ .array = .init(alloc) };
    const metadata = handleMetadata(ctx_ptr, params, alloc) catch |err| switch (err) {
        error.MetadataNotAvailable => return .{ .array = .init(alloc) },
        else => return err,
    };
    const thumbs = metadata.object.get("thumbnails") orelse return .{ .array = .init(alloc) };
    for (thumbs.array.items) |*thumb| {
        if (thumb.object.fetchOrderedRemove("relative_path")) |entry| {
            const path = try std.Io.Dir.path.join(alloc, &.{ std.Io.Dir.path.dirname(filename) orelse "", entry.value.string });
            try thumb.object.put(alloc, "thumbnail_path", .{ .string = path });
        }
    }
    return thumbs;
}

// --- POST /server/files/zip → server.files.zip ---
// Archive creation uses a bounded source list and streaming native DEFLATE.
// Like the pinned file_manager, selected directories include immediate files.

pub fn handleZip(ctx_ptr: *anyopaque, params: std.json.Value, alloc: std.mem.Allocator) anyerror!std.json.Value {
    const ctx: *FileCtx = @ptrCast(@alignCast(ctx_ptr));
    const io = try ctx.requireIo();
    const store_only = (try webreq.optional(bool, params, "store_only")) orelse false;
    var timestamp_buf: [32]u8 = undefined;
    const timestamp = clock.iso8601(io, &timestamp_buf);
    const default_dest = try alloc.print("config/collection-{s}{s}{s}-{s}{s}{s}.zip", .{ timestamp[0..4], timestamp[5..7], timestamp[8..10], timestamp[11..13], timestamp[14..16], timestamp[17..19] });
    const dest = (try webreq.optional([]const u8, params, "dest")) orelse default_dest;

    const destination = try resolveRequestPath(ctx, alloc, dest);
    if (!destination.root.full_access) return error_text.failWith(error.Forbidden, .bad_request, "Destination Root '{s}' is read-only", .{destination.root.name});
    if (archiveReserved(ctx.excludes, destination)) return error.Forbidden;
    ctx.lockChanges(io);
    defer ctx.changes.leave(io);
    if (destination.rel.len == 0 or try resolvedKind(io, alloc, destination) == .dir)
        return error_text.fail(error.InvalidParams, "Cannot create archive at '{s}'.  Path exists as a directory.", .{dest});
    const requested = try webreq.requiredList(alloc, params, "items");
    if (requested.len == 0) return error_text.fail(error.InvalidParams, "At least one file or directory must be specified", .{});
    if (requested.len > zip_writer.Archive.max_entries) return error_text.fail(error.InvalidParams, "An archive may have at most {d} files", .{zip_writer.Archive.max_entries});
    try ctx.checkInUse(destination, false);
    return ctx.outsideCore(io, createArchive, .{ ctx, destination, requested, store_only, alloc }) catch |err| switch (err) {
        error.ArchiveTooLarge => error.InvalidParams,
        else => accessError(err),
    };
}

fn archiveReserved(excludes: []const []const u8, path: Resolved) bool {
    return pathExcluded(excludes, path.root.name, path.rel) or insideGit(path.rel);
}

const ArchiveSources = struct {
    items: std.ArrayList(struct { resolved: Resolved, name: []const u8 }) = .empty,
    canonical: std.StringHashMapUnmanaged(void) = .empty,
    path_bytes: usize = 0,
    scanned: usize = 0,

    fn append(self: *ArchiveSources, io: std.Io, alloc: std.mem.Allocator, transient: std.mem.Allocator, resolved: Resolved) !void {
        var parent = try resolved.parent(io, transient, .{ .follow_leaf = true });
        defer parent.close(io);
        var canonical_buf: [Dir.max_path_bytes]u8 = undefined;
        const canonical = canonical_buf[0..try parent.dir.realPathFile(io, parent.name, &canonical_buf)];
        if (self.canonical.contains(canonical)) return;
        const name_len = resolved.root.name.len + 1 + resolved.rel.len;
        const bytes = canonical.len + name_len + resolved.abs.len + resolved.rel.len;
        if (self.items.items.len >= zip_writer.Archive.max_entries or bytes > zip_writer.Archive.max_names_bytes - self.path_bytes) return error.ArchiveTooLarge;
        const canonical_owned = try alloc.dupe(u8, canonical);
        try self.canonical.put(alloc, canonical_owned, {});
        const name = try std.Io.Dir.path.join(alloc, &.{ resolved.root.name, resolved.rel });
        const owned: Resolved = .{ .root = resolved.root, .rel = try alloc.dupe(u8, resolved.rel), .abs = try alloc.dupe(u8, resolved.abs) };
        try self.items.append(alloc, .{ .resolved = owned, .name = name });
        self.path_bytes += bytes;
    }
};

fn createArchive(ctx: *FileCtx, destination: Resolved, requested: []const []const u8, store_only: bool, alloc: std.mem.Allocator) !std.json.Value {
    const io = try ctx.requireIo();
    var scratch_arena = std.heap.ArenaAllocator.init(ctx.gpa);
    defer scratch_arena.deinit();
    const scratch = scratch_arena.allocator();
    var sources: ArchiveSources = .{};
    var transient_arena = std.heap.ArenaAllocator.init(ctx.gpa);
    defer transient_arena.deinit();
    var item_arena = std.heap.ArenaAllocator.init(ctx.gpa);
    defer item_arena.deinit();
    for (requested) |request| {
        _ = transient_arena.reset(.retain_capacity);
        const a = transient_arena.allocator();
        const source = try resolveRequestPath(ctx, a, request);
        if (archiveReserved(ctx.excludes, source)) return error.Forbidden;
        const info = source.stat(io, a) catch |err| return switch (accessError(err)) {
            error.NotFound => error_text.failWith(error.NotFound, .bad_request, "No file/directory exits at '{s}'", .{request}), // Moonraker's typo
            else => |e| e,
        };
        if (info.kind == .file) {
            try sources.append(io, scratch, a, source);
        } else if (info.kind == .directory) {
            const dir = try source.openDirectory(io, a);
            defer dir.close(io);
            // Entry order is archive byte order: sort names so the same
            // tree serializes byte-identically (DST). Kind is re-derived
            // by the per-child stat below, as before.
            var names: std.ArrayList([]const u8) = .empty;
            defer names.deinit(a);
            {
                var iter = dir.iterate();
                while (try iter.next(io)) |entry| {
                    try names.append(a, try a.dupe(u8, entry.name));
                    sources.scanned += 1;
                    if (sources.scanned > 65536) return error.ArchiveTooLarge;
                }
            }
            sort_strings.sort(names.items);
            for (names.items) |entry_name| {
                // Resolve each file independently, including in-root links.
                // Missing, inaccessible and escaping children are omitted.
                _ = item_arena.reset(.retain_capacity);
                const ca = item_arena.allocator();
                const child = try childResolved(ca, source, entry_name);
                if (archiveReserved(ctx.excludes, child)) continue;
                const st = child.stat(io, ca) catch |err| switch (err) {
                    error.NotFound, error.FileNotFound, error.Forbidden, error.AccessDenied, error.PermissionDenied, error.SymLinkLoop => continue,
                    else => return err,
                };
                if (st.kind == .file) try sources.append(io, scratch, ca, child);
            }
        } else return error_text.fail(error.InvalidParams, "Item at path '{s}' is not a valid file or directory", .{request});
    }
    // Stage the source list first, so the atomic temporary never archives itself.
    var parent = destination.parent(io, scratch, .{}) catch |err| return switch (accessError(err)) {
        error.NotFound => error_text.failWith(error.NotFound, .bad_request, "Cannot create archive at '{s}/{s}'.  Parent directory does not exist.", .{ destination.root.name, destination.rel }),
        else => |e| e,
    };
    defer parent.close(io);
    if (parent.dir.statFile(io, parent.name, .{ .follow_symlinks = false })) |st| {
        if (st.kind == .directory) return error.InvalidParams;
        if (st.kind == .sym_link) return error.Forbidden;
    } else |err| if (err != error.FileNotFound) return err;
    var atomic = try parent.dir.createFileAtomic(io, parent.name, .{ .replace = true });
    defer atomic.deinit(io);
    var buf: [8192]u8 = undefined;
    var output = atomic.file.writer(io, &buf);
    var archive = zip_writer.Archive.init(ctx.gpa, &output, store_only);
    defer archive.deinit();
    for (sources.items.items) |source| {
        _ = item_arena.reset(.retain_capacity);
        const file = try source.resolved.openFile(io, item_arena.allocator());
        defer file.close(io);
        try archive.addFile(file, source.name);
    }
    try archive.finish();
    try atomic.file.sync(io);
    if (ctx.bus) |bus| return bus.core.run(io, commitArchive, .{ ctx, &atomic, destination, alloc });
    return commitArchive(ctx, &atomic, destination, alloc);
}

fn commitArchive(ctx: *FileCtx, atomic: *std.Io.File.Atomic, destination: Resolved, alloc: std.mem.Allocator) !std.json.Value {
    const io = try ctx.requireIo();
    // Printing may have started while compression ran outside Core.
    try ctx.checkInUse(destination, false);
    var item = try buildPathInfo(alloc, try atomic.file.stat(io), destination.root.permissions());
    try item.object.put(alloc, "path", .{ .string = destination.rel });
    try item.object.put(alloc, "root", .{ .string = destination.root.name });
    var notification: std.json.ObjectMap = .empty;
    try notification.put(alloc, "action", .{ .string = "create_file" });
    try notification.put(alloc, "item", item);
    var out: std.json.ObjectMap = .empty;
    try out.put(alloc, "destination", item);
    try out.put(alloc, "action", .{ .string = "zip_files" });
    try atomic.replace(io);
    // commitArchive runs under Core via core.run; fsync the destination
    // directory so the published entry survives power loss.
    var parent = try destination.parent(io, alloc, .{});
    defer parent.close(io);
    try parent.sync(io);
    emitFilelistChanged(ctx, io, alloc, .{ .object = notification });
    return .{ .object = out };
}

// --- Upload result (used by transport/http upload wiring) ---

/// Build upload response (`_finish_*_upload`: `{item, action:"create_file"}` +
/// `print_started`/`print_queued` for gcodes) and emit `notify_filelist_changed`.
/// `user` is recorded in print history (null if unknown).
pub fn buildUploadResult(ctx: *FileCtx, alloc: std.mem.Allocator, resolved: Resolved, start_print: bool, user: ?[]const u8) !std.json.Value {
    const io = try ctx.requireIo();
    const info = try buildNotifyInfo(io, alloc, "create_file", resolved.root, resolved.rel, resolved.abs, null);
    // A move may have taken the file away since it was published.
    const present = ctx.fileExists(resolved.root.name, resolved.rel);
    if (present) emitFilelistChanged(ctx, io, alloc, info);
    const printable = std.mem.eql(u8, resolved.root.name, "gcodes") and isGcodeExt(resolved.rel);
    const printing = if (start_print and present and printable) try ctx.startOrQueue(resolved.rel, true, alloc, true, user) else FileCtx.PrintResult{};

    var out: std.json.ObjectMap = .empty;
    try out.put(alloc, "item", info.object.get("item").?);
    try out.put(alloc, "action", .{ .string = "create_file" });
    if (printable) {
        try out.put(alloc, "print_started", .{ .bool = printing.started });
        try out.put(alloc, "print_queued", .{ .bool = printing.queued });
    }
    return .{ .object = out };
}

/// Called off Core after the complete form has arrived. The source stays private.
pub fn finishUpload(ctx: *FileCtx, alloc: std.mem.Allocator, staged: *std.Io.File.Atomic, initial: ?Resolved, root: []const u8, path: []const u8, filename: []const u8, plate_index: ?[]const u8) !Resolved {
    const io = try ctx.requireIo();
    const packaged = ctx.print_config.profile == .forge_x and std.mem.eql(u8, root, "gcodes") and gcode_3mf.isPackaged(filename);
    const requested = try std.Io.Dir.path.join(alloc, &.{ root, path, filename });
    const destination = try resolveRequestPath(ctx, alloc, requested);
    if (!packaged and initial != null and std.mem.eql(u8, initial.?.abs, destination.abs)) {
        if (!destination.root.full_access or destination.rel.len == 0) return error.Forbidden;
        try publishUpload(ctx, alloc, staged, destination);
        return destination;
    }
    // Atomic's named staging descriptor may be write-only on ARM Linux.
    const source = try staged.dir.openFile(io, &std.fmt.hex(staged.file_basename_hex), .{ .follow_symlinks = false, .allow_directory = false });
    defer source.close(io);
    if ((try source.stat(io)).inode != (try staged.file.stat(io)).inode) return error.UploadChanged;
    return prepareUpload(ctx, alloc, source, root, path, filename, plate_index);
}

/// Extracts or relocates the private source into a checked destination.
pub fn prepareUpload(ctx: *FileCtx, alloc: std.mem.Allocator, source: std.Io.File, root: []const u8, path: []const u8, filename: []const u8, plate_index: ?[]const u8) !Resolved {
    const io = try ctx.requireIo();
    const packaged = ctx.print_config.profile == .forge_x and std.mem.eql(u8, root, "gcodes") and gcode_3mf.isPackaged(filename);
    const name = if (packaged) filename[0 .. filename.len - 4] else filename;
    const requested = try std.Io.Dir.path.join(alloc, &.{ root, path, name });
    const resolved = try resolveRequestPath(ctx, alloc, requested);
    if (!resolved.root.full_access or resolved.rel.len == 0) return error.Forbidden;
    if (packaged) ctx.promptUpload(alloc, "stage", filename, "Extracting G-code from archive...");
    errdefer if (packaged) ctx.promptUpload(alloc, "failed", filename, "Unable to prepare the file.");
    var parent = try resolved.parent(io, alloc, .{ .make_path = true, .follow_leaf = true });
    defer parent.close(io);
    var output = try parent.dir.createFileAtomic(io, parent.name, .{ .replace = true });
    defer output.deinit(io);
    if (packaged) {
        try gcode_3mf.extract(io, source, output.file, plate_index);
        ctx.promptUpload(alloc, "stage", filename, "Processing G-code...");
    } else {
        var input_buffer: [32768]u8 = undefined;
        var output_buffer: [32768]u8 = undefined;
        var reader = source.reader(io, &input_buffer);
        var writer = output.file.writer(io, &output_buffer);
        _ = try reader.interface.streamRemaining(&writer.interface);
        try writer.end();
        try output.file.sync(io);
    }
    try publishUpload(ctx, alloc, &output, resolved);
    return resolved;
}

/// Make a complete upload visible, then scan it. Call off Core. The scan can take
/// as long as the estimator, so it holds up no other transfer; a move may take the
/// file away meanwhile.
fn publishUpload(ctx: *FileCtx, alloc: std.mem.Allocator, output: *std.Io.File.Atomic, resolved: Resolved) !void {
    const io = try ctx.requireIo();
    {
        // A move deletes its source after copying it. An upload that became
        // visible there in between would be deleted with it.
        ctx.changes.wait(io, ctx.changes.enter(io));
        defer ctx.changes.leave(io);
        if (ctx.bus) |bus| try bus.core.run(io, FileCtx.replaceUpload, .{ ctx, alloc, output, resolved }) else try ctx.replaceUpload(alloc, output, resolved);
    }
    if (ctx.bus) |bus| return bus.core.run(io, scanUpload, .{ ctx, alloc, resolved });
    return scanUpload(ctx, alloc, resolved);
}

/// Process a visible upload with the estimator and store its metadata. Call under
/// Core, which is released meanwhile.
fn scanUpload(ctx: *FileCtx, alloc: std.mem.Allocator, resolved: Resolved) !void {
    if (std.mem.eql(u8, resolved.root.name, "gcodes") and isGcodeExt(resolved.rel)) {
        if (ctx.auto_analysis) |analysis| @import("analysis.zig").autoProcess(analysis, alloc, resolved.rel);
        // The file is already published: a metadata failure must not report
        // the upload as failed.
        _ = ctx.outsideCore(try ctx.requireIo(), metadataOf, .{ ctx, alloc, resolved }) catch |err| switch (err) {
            error.Canceled => return err,
            else => std.log.warn("no metadata for upload {s}: {s}", .{ resolved.rel, @errorName(err) }),
        };
    }
}

// --- Registration ---
// `/server/files/directory` has single JSON-RPC name `server.files.directory`
// (GET uses default transports; POST/DELETE are HTTP-only). `delete_file` is
// WS-only (`server.files.delete_file`, no HTTP route).

pub fn registerFileManager(reg: *Registry, ctx: *FileCtx) !void {
    const c: *anyopaque = @ptrCast(ctx);

    try reg.registerEndpoint(.{ .path = "/server/files/roots", .methods = &.{.GET} }, c, handleRoots);
    try reg.registerEndpoint(.{ .path = "/server/files/list", .methods = &.{.GET} }, c, handleList);
    try reg.registerEndpoint(.{ .path = "/server/files/metadata", .methods = &.{.GET} }, c, handleMetadata);
    try reg.registerEndpoint(.{ .path = "/server/files/metascan", .methods = &.{.POST} }, c, handleMetascan);
    try reg.registerEndpoint(.{ .path = "/server/files/thumbnails", .methods = &.{.GET} }, c, handleThumbnails);

    // directory: one HTTP path split across three handlers, but Moonraker
    // verb-prefixes ALL of them → server.files.get_directory / post_directory /
    // delete_directory (each also a JSON-RPC method, used by Mainsail/Fluidd).
    try reg.registerEndpointRaw(.{ .path = "/server/files/directory", .methods = &.{.GET}, .multi_verb = true }, c, handleGetDirectory, handleGetDirectoryRaw);
    try reg.registerEndpoint(.{ .path = "/server/files/directory", .methods = &.{.POST}, .multi_verb = true }, c, handlePostDirectory);
    try reg.registerEndpoint(.{ .path = "/server/files/directory", .methods = &.{.DELETE}, .multi_verb = true }, c, handleDeleteDirectory);

    try reg.registerEndpoint(.{ .path = "/server/files/move", .methods = &.{.POST} }, c, handleMove);
    try reg.registerEndpoint(.{ .path = "/server/files/copy", .methods = &.{.POST} }, c, handleCopy);
    try reg.registerEndpoint(.{ .path = "/server/files/zip", .methods = &.{.POST} }, c, handleZip);

    // delete_file: WS-only (matches Moonraker transports=WEBSOCKET). Derives
    // the JSON-RPC method "server.files.delete_file" with no HTTP route.
    try reg.registerEndpoint(.{ .path = "/server/files/delete_file", .methods = &.{.DELETE}, .transports = &.{.WEBSOCKET} }, c, handleDeleteFile);
}

// ===========================================================================
// Tests
// ===========================================================================

const testing = std.testing;

/// A temp directory tree with gcodes/config/logs roots and a live threaded io.
const TestRoots = struct {
    tmp: testing.TmpDir,
    io: std.Io,
    base_path: []u8,
    roots: [3]Root,
    alloc: std.mem.Allocator,

    fn init(alloc: std.mem.Allocator) !TestRoots {
        var tr: TestRoots = undefined;
        tr.alloc = alloc;
        tr.io = testing.io;
        tr.tmp = testing.tmpDir(.{});
        errdefer tr.tmp.cleanup();
        tr.base_path = try tr.tmp.dir.realPathFileAlloc(tr.io, ".", alloc);

        const dir = Dir.cwd();
        const g = try std.Io.Dir.path.join(alloc, &.{ tr.base_path, "gcodes" });
        const cfg = try std.Io.Dir.path.join(alloc, &.{ tr.base_path, "config" });
        const lg = try std.Io.Dir.path.join(alloc, &.{ tr.base_path, "logs" });
        try dir.createDirPath(tr.io, g);
        try dir.createDirPath(tr.io, cfg);
        try dir.createDirPath(tr.io, lg);

        tr.roots = .{
            .{ .name = "gcodes", .path = g, .full_access = true },
            .{ .name = "config", .path = cfg, .full_access = true },
            .{ .name = "logs", .path = lg, .full_access = false },
        };
        return tr;
    }

    fn ctx(self: *TestRoots) FileCtx {
        return .{ .gpa = self.alloc, .roots = &self.roots, .bus = null, .io = self.io };
    }

    fn deinit(self: *TestRoots) void {
        self.tmp.cleanup();
    }

    fn writeFile(self: *TestRoots, rel: []const u8, contents: []const u8) !void {
        const abs = try std.Io.Dir.path.join(self.alloc, &.{ self.base_path, rel });
        if (std.Io.Dir.path.dirname(abs)) |d| try Dir.cwd().createDirPath(self.io, d);
        try Dir.cwd().writeFile(self.io, .{ .sub_path = abs, .data = contents });
    }

    fn exists(self: *TestRoots, rel_to_base: []const u8) StatKind {
        const st = self.tmp.dir.statFile(self.io, rel_to_base, .{}) catch return .missing;
        return switch (st.kind) {
            .file => .file,
            .directory => .dir,
            else => .other,
        };
    }
};

fn objParams(alloc: std.mem.Allocator, json_str: []const u8) !std.json.Value {
    const p = try std.json.parseFromSlice(std.json.Value, alloc, json_str, .{});
    return p.value;
}

// ---- normalizeRel / resolveRequestPath (path safety) ----

test "excludes omit a directory from the file list" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var tr = try TestRoots.init(arena.allocator());
    defer tr.deinit();
    try tr.writeFile("gcodes/keep.gcode", "G1\n");
    try tr.writeFile("gcodes/.mod/secret.gcode", "G1\n");
    var c = tr.ctx();
    defer c.deinit();
    try c.setExcludes("gcodes/.mod\n");
    const listed = try handleList(@ptrCast(&c), try objParams(arena.allocator(), "{\"root\":\"gcodes\"}"), arena.allocator());
    var saw_keep = false;
    var saw_secret = false;
    for (listed.array.items) |item| {
        const path = item.object.get("path").?.string;
        if (std.mem.eql(u8, path, "keep.gcode")) saw_keep = true;
        if (std.mem.find(u8, path, "secret.gcode") != null) saw_secret = true;
    }
    try testing.expect(saw_keep);
    try testing.expect(!saw_secret);
    try testing.expect(pathExcluded(c.excludes, "gcodes", ".mod/secret.gcode"));
}

test "normalizeRel: collapses . and empty segments" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings("a/b", try normalizeRel(a, "a/./b"));
    try testing.expectEqualStrings("a/b", try normalizeRel(a, "a//b/"));
    try testing.expectEqualStrings("a/b/c", try normalizeRel(a, "a/b/d/../c"));
    try testing.expectEqualStrings("", try normalizeRel(a, ""));
    try testing.expectEqualStrings("", try normalizeRel(a, "./."));
}

test "normalizeRel: rejects escape above root" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectError(error.Forbidden, normalizeRel(a, ".."));
    try testing.expectError(error.Forbidden, normalizeRel(a, "a/../.."));
    try testing.expectError(error.Forbidden, normalizeRel(a, "../etc/passwd"));
    try testing.expectError(error.Forbidden, normalizeRel(a, "a\x00b"));
}

test "resolveRequestPath: valid path stays inside root" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tr = try TestRoots.init(a);
    defer tr.deinit();
    var c = tr.ctx();

    const r = try resolveRequestPath(&c, a, "gcodes/sub/file.gcode");
    try testing.expectEqualStrings("gcodes", r.root.name);
    try testing.expectEqualStrings("sub/file.gcode", r.rel);
    try testing.expect(std.mem.startsWith(u8, r.abs, tr.roots[0].path));
}

test "a copy waits for another transfer without holding Core" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;
    var tr = try TestRoots.init(a);
    defer tr.deinit();
    try tr.writeFile("gcodes/a.gcode", "G28\n");
    var core = @import("../server/core.zig").Core.init();
    var conns = @import("../server/connections.zig").Connections.init(a, &core);
    defer conns.deinit(io);
    var bus = NotifyBus.init(&core, &conns);
    var c = tr.ctx();
    c.bus = &bus;
    defer c.deinit();
    const params = try objParams(a, "{\"source\":\"gcodes/a.gcode\",\"dest\":\"gcodes/b.gcode\"}");

    c.changes.wait(io, c.changes.enter(io));
    var copy = try io.concurrent(struct {
        fn run(ctx: *FileCtx, p: std.json.Value, alloc: std.mem.Allocator) anyerror!void {
            _ = try ctx.bus.?.core.run(testing.io, handleCopy, .{ @as(*anyopaque, @ptrCast(ctx)), p, alloc });
        }
    }.run, .{ &c, params, a });
    var ms: usize = 0;
    while (c.changes.waiting(io) == 0 and ms < 10_000) : (ms += 1) try io.sleep(.fromMilliseconds(1), .awake);
    const core_free = core.mutex.tryLock();
    if (core_free) core.unlock(io);
    c.changes.leave(io);
    try copy.await(io);
    try testing.expect(core_free);
    try testing.expectEqual(StatKind.file, tr.exists("gcodes/b.gcode"));
}

test "an upload waits for a running transfer without holding Core" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;
    var tr = try TestRoots.init(a);
    defer tr.deinit();
    var core = @import("../server/core.zig").Core.init();
    var conns = @import("../server/connections.zig").Connections.init(a, &core);
    defer conns.deinit(io);
    var bus = NotifyBus.init(&core, &conns);
    var c = tr.ctx();
    c.bus = &bus;
    defer c.deinit();
    const initial = try resolveRequestPath(&c, a, "config/a.cfg");
    // The upload keeps its name, or is relocated.
    for ([_][]const u8{ "a.cfg", "b.cfg" }) |name| {
        var staged = try tr.tmp.dir.createFileAtomic(io, "config/a.cfg", .{ .replace = true });
        defer staged.deinit(io);
        try staged.file.writePositionalAll(io, name, 0);
        const path = try std.Io.Dir.path.join(a, &.{ "config", name });

        c.changes.wait(io, c.changes.enter(io));
        var upload = try io.concurrent(finishUpload, .{ &c, a, &staged, initial, "config", "", name, null });
        var ms: usize = 0;
        while (c.changes.waiting(io) == 0 and tr.exists(path) == .missing and ms < 10_000) : (ms += 1) try io.sleep(.fromMilliseconds(1), .awake);
        const early = tr.exists(path);
        const core_free = core.mutex.tryLock();
        if (core_free) core.unlock(io);
        c.changes.leave(io);
        _ = try upload.await(io);
        try testing.expectEqual(StatKind.missing, early);
        try testing.expect(core_free);
        try testing.expectEqualStrings(name, try tr.tmp.dir.readFileAlloc(io, path, a, .limited(32)));
    }
}

test "a change that finds no other keeps Core and the turn" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;
    var tr = try TestRoots.init(a);
    defer tr.deinit();
    try tr.writeFile("gcodes/a.gcode", "G28\n");
    var core = @import("../server/core.zig").Core.init();
    var conns = @import("../server/connections.zig").Connections.init(a, &core);
    defer conns.deinit(io);
    var bus = NotifyBus.init(&core, &conns);
    var c = tr.ctx();
    c.bus = &bus;
    defer c.deinit();
    var probe: @import("../testutil/turn_probe.zig").TurnProbe(void, struct {
        fn never(_: void) bool {
            return false;
        }
    }.never) = .{ .context = {} };
    probe.install();
    core.lock(io);
    defer core.unlock(io);
    _ = try handlePostDirectory(@ptrCast(&c), try objParams(a, "{\"path\":\"gcodes/new\"}"), a);
    _ = try handleDeleteDirectory(@ptrCast(&c), try objParams(a, "{\"path\":\"gcodes/new\"}"), a);
    _ = try handleMove(@ptrCast(&c), try objParams(a, "{\"source\":\"gcodes/a.gcode\",\"dest\":\"gcodes/b.gcode\"}"), a);
    _ = try handleDeleteFile(@ptrCast(&c), try objParams(a, "{\"path\":\"gcodes/b.gcode\"}"), a);
    try probe.expectPassed(0);
}

test "listings pass the WebSocket turn and skip non-gcode files in gcodes" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;
    var tr = try TestRoots.init(a);
    defer tr.deinit();
    try tr.writeFile("gcodes/print.gcode", "G28\n");
    try tr.writeFile("gcodes/sub/nested.gcode", "G28\n");
    try tr.writeFile("gcodes/sub/report.csv", "a,b\n");
    try tr.writeFile("gcodes/sub/plot.png", "png");
    var core = @import("../server/core.zig").Core.init();
    var conns = @import("../server/connections.zig").Connections.init(a, &core);
    defer conns.deinit(io);
    var bus = NotifyBus.init(&core, &conns);
    var c = tr.ctx();
    // Use testing.allocator as gpa so RootWalker frame/path frees are checked.
    c.gpa = testing.allocator;
    c.bus = &bus;
    defer c.deinit();

    var probe: @import("../testutil/turn_probe.zig").TurnProbe(void, struct {
        fn always(_: void) bool {
            return true;
        }
    }.always) = .{ .context = {} };
    probe.install();
    core.lock(io);
    defer core.unlock(io);
    const listed = try handleList(@ptrCast(&c), try objParams(a, "{\"root\":\"gcodes\"}"), a);
    try testing.expectEqual(@as(usize, 2), listed.array.items.len);
    try testing.expectEqualStrings("print.gcode", listed.array.items[0].object.get("path").?.string);
    try testing.expectEqualStrings("sub/nested.gcode", listed.array.items[1].object.get("path").?.string);
    _ = try handleGetDirectory(@ptrCast(&c), try objParams(a, "{\"path\":\"gcodes\"}"), a);
    try probe.expectPassed(2);
}

test "Changes holds a change until active reads on the same connection finish" {
    const io = testing.io;
    var changes: Changes = .{};
    var active_reads: usize = 0;
    changes.beginRead(io, &active_reads);
    const ticket = changes.enter(io);
    try testing.expect(!changes.readyForChange(io, ticket, &active_reads));
    var finished: std.atomic.Value(bool) = .init(false);
    var waiter = try io.concurrent(struct {
        fn run(c: *Changes, aio: std.Io, t: u64, reads: *usize, done_flag: *std.atomic.Value(bool)) void {
            c.waitForChange(aio, t, reads);
            defer c.leave(aio);
            done_flag.store(true, .release);
        }
    }.run, .{ &changes, io, ticket, &active_reads, &finished });
    try io.sleep(.fromMilliseconds(10), .awake);
    try testing.expect(!finished.load(.acquire));
    changes.endRead(io, &active_reads);
    waiter.await(io);
    try testing.expect(finished.load(.acquire));
    try testing.expectEqual(@as(usize, 0), active_reads);
    try testing.expect(changes.ready(io, ticket + 1));
}

test "fuzz Changes with active reads: changes wait until all prior reads end" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *testing.Smith) !void {
            const io = testing.io;
            var changes: Changes = .{};
            var active_reads: usize = 0;
            const read_count = smith.valueRangeAtMostWithHash(u8, 0, 5, 0);
            for (0..read_count) |_| changes.beginRead(io, &active_reads);
            const ticket = changes.enter(io);
            try testing.expectEqual(read_count == 0, changes.readyForChange(io, ticket, &active_reads));
            var saw_reads = false;
            var waiter = try io.concurrent(struct {
                fn run(c: *Changes, aio: std.Io, t: u64, reads: *usize, bad: *bool) void {
                    c.waitForChange(aio, t, reads);
                    defer c.leave(aio);
                    c.mutex.lockUncancelable(aio);
                    if (reads.* != 0) bad.* = true;
                    c.mutex.unlock(aio);
                }
            }.run, .{ &changes, io, ticket, &active_reads, &saw_reads });
            for (0..read_count) |_| changes.endRead(io, &active_reads);
            waiter.await(io);
            try testing.expect(!saw_reads);
            try testing.expect(changes.ready(io, ticket + 1));
        }
    }.run, .{});
}

test "Changes run in the order requested" {
    const io = testing.io;
    var changes: Changes = .{};
    var order: std.ArrayList(u64) = .empty;
    defer order.deinit(testing.allocator);
    const first = changes.enter(io);
    var group: std.Io.Group = .init;
    defer group.cancel(io);
    // Later tickets start to wait first.
    for ([_]u64{ 3, 2, 1 }) |_| _ = changes.enter(io);
    for ([_]u64{ 3, 2, 1 }) |ticket| try group.concurrent(io, struct {
        fn run(self: *Changes, aio: std.Io, own: u64, list: *std.ArrayList(u64)) void {
            self.wait(aio, own);
            defer self.leave(aio);
            list.append(testing.allocator, own) catch {};
        }
    }.run, .{ &changes, io, ticket, &order });
    changes.wait(io, first);
    try testing.expectEqual(3, changes.waiting(io));
    changes.leave(io);
    try group.await(io);
    try testing.expectEqualSlices(u64, &.{ 1, 2, 3 }, order.items);
}

test "fuzz Changes: tickets run in order, whichever waits first" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *testing.Smith) !void {
            const io = testing.io;
            var changes: Changes = .{};
            var done: u64 = 0;
            var group: std.Io.Group = .init;
            defer group.cancel(io);
            const count = smith.valueRangeAtMostWithHash(u8, 1, 6, 0);
            for (0..count) |_| _ = changes.enter(io);
            const first = smith.valueRangeAtMostWithHash(u8, 0, count - 1, 1);
            for (0..count) |i| try group.concurrent(io, struct {
                fn change(self: *Changes, own: u64, next: *u64) void {
                    self.wait(testing.io, own);
                    defer self.leave(testing.io);
                    if (next.* == own) next.* += 1;
                }
            }.change, .{ &changes, (first + i) % count, &done });
            try group.await(io);
            try testing.expectEqual(count, done);
        }
    }.run, .{});
}

test "resolveRequestPath: unknown root → InvalidParams" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tr = try TestRoots.init(a);
    defer tr.deinit();
    var c = tr.ctx();
    try testing.expectError(error.InvalidParams, resolveRequestPath(&c, a, "nope/x"));
    try testing.expectError(error.InvalidParams, resolveRequestPath(&c, a, ""));
}

test "resolveRequestPath: escape attempt → Forbidden" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tr = try TestRoots.init(a);
    defer tr.deinit();
    var c = tr.ctx();
    try testing.expectError(error.Forbidden, resolveRequestPath(&c, a, "gcodes/../../etc/passwd"));
    try testing.expectError(error.Forbidden, resolveRequestPath(&c, a, "gcodes/../config/secret"));
}

test ".git is listed without permissions and never opened, changed or linked into" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tr = try TestRoots.init(a);
    defer tr.deinit();
    var c = tr.ctx();
    defer c.deinit();
    try tr.writeFile("config/.git/config", "url = https://token@host\n");
    try tr.writeFile("config/printer.cfg", "[mcu]\n");
    try tr.writeFile("config/.gitignore", "*.bak\n");
    try tr.tmp.dir.symLink(tr.io, ".git/config", "config/remote.cfg", .{});
    for ([_][]const u8{ "config/.git", "config/.git/config", "config/x/../.git/config", "config/sub/.git/HEAD" }) |path| {
        try testing.expectError(error.Forbidden, resolveRequestPath(&c, a, path));
    }
    const linked = try resolveRequestPath(&c, a, "config/remote.cfg");
    try testing.expectError(error.Forbidden, linked.openFile(tr.io, a));
    const ignore = try resolveRequestPath(&c, a, "config/.gitignore");
    (try ignore.openFile(tr.io, a)).close(tr.io);

    const files = try handleList(@ptrCast(&c), try objParams(a, "{\"root\":\"config\"}"), a);
    try testing.expectEqual(@as(usize, 2), files.array.items.len);
    const listing = try handleGetDirectory(@ptrCast(&c), try objParams(a, "{\"path\":\"config\"}"), a);
    const dirs = listing.object.get("dirs").?.array.items;
    try testing.expectEqual(@as(usize, 1), dirs.len);
    try testing.expectEqualStrings(".git", dirs[0].object.get("dirname").?.string);
    try testing.expectEqualStrings("", dirs[0].object.get("permissions").?.string);
}

test "fileExists checks regular file metadata without opening its data" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var tr = try TestRoots.init(arena.allocator());
    defer tr.deinit();
    var ctx = tr.ctx();
    defer ctx.deinit();
    try tr.writeFile("gcodes/present.gcode", "data");
    try tr.writeFile("config/secret.gcode", "private");
    try tr.tmp.dir.symLink(tr.io, "present.gcode", "gcodes/alias.gcode", .{});
    try tr.tmp.dir.symLink(tr.io, "../config/secret.gcode", "gcodes/escape.gcode", .{});
    var vtable = testing.io.vtable.*;
    vtable.dirOpenFile = struct {
        fn open(userdata: ?*anyopaque, dir: Dir, name: []const u8, options: Dir.OpenFileOptions) std.Io.File.OpenError!std.Io.File {
            if (std.mem.eql(u8, name, "present.gcode")) return error.AccessDenied;
            return testing.io.vtable.dirOpenFile(userdata, dir, name, options);
        }
    }.open;
    ctx.io = .{ .userdata = testing.io.userdata, .vtable = &vtable };
    try testing.expect(ctx.fileExists("gcodes", "present.gcode"));
    try testing.expect(ctx.fileExists("gcodes", "alias.gcode"));
    try testing.expect(!ctx.fileExists("gcodes", "escape.gcode"));
    try testing.expect(!ctx.fileExists("gcodes", "../config/secret.gcode"));
    try testing.expect(!ctx.fileExists("gcodes", "."));
    try testing.expect(!ctx.fileExists("gcodes", "missing.gcode"));
}

test "fuzz fileExists observes file creation and deletion" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *testing.Smith) !void {
            var name: [16]u8 = undefined;
            smith.bytesWithHash(&name, 0);
            for (&name) |*byte| byte.* = 'a' + byte.* % 26;
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            var tr = try TestRoots.init(arena.allocator());
            defer tr.deinit();
            var ctx = tr.ctx();
            defer ctx.deinit();
            const path = try arena.allocator().print("gcodes/{s}", .{name});
            try testing.expect(!ctx.fileExists("gcodes", &name));
            try tr.writeFile(path, "data");
            try testing.expect(ctx.fileExists("gcodes", &name));
            try tr.tmp.dir.deleteFile(tr.io, path);
            try testing.expect(!ctx.fileExists("gcodes", &name));
        }
    }.run, .{});
}

test "file operations reject symlink escapes from their registered root" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tr = try TestRoots.init(alloc);
    defer tr.deinit();
    var ctx = tr.ctx();
    defer ctx.deinit();
    try tr.writeFile("config/secret.gcode", "secret\n");
    const target = try std.Io.Dir.path.join(alloc, &.{ tr.roots[1].path, "secret.gcode" });
    const link = try std.Io.Dir.path.join(alloc, &.{ tr.roots[0].path, "escape.gcode" });
    try Dir.cwd().symLink(tr.io, target, link, .{});
    try testing.expectError(error.Forbidden, handleMetadata(@ptrCast(&ctx), try objParams(alloc, "{\"filename\":\"escape.gcode\"}"), alloc));
    try testing.expect(!ctx.fileExists("gcodes", "escape.gcode"));
    try testing.expectError(error.Forbidden, handleCopy(@ptrCast(&ctx), try objParams(alloc, "{\"source\":\"gcodes/escape.gcode\",\"dest\":\"gcodes/copied.gcode\"}"), alloc));
    try testing.expectEqual(StatKind.missing, tr.exists("gcodes/copied.gcode"));
    try tr.writeFile("gcodes/inside.gcode", "inside\n");
    try tr.tmp.dir.symLink(tr.io, tr.roots[1].path, "gcodes/outside", .{});
    const cases = .{
        .{ handleGetDirectory, "{\"path\":\"gcodes/outside\"}" },
        .{ handlePostDirectory, "{\"path\":\"gcodes/outside/new\"}" },
        .{ handleDeleteDirectory, "{\"path\":\"gcodes/outside/sub\",\"force\":true}" },
        .{ handleDeleteFile, "{\"path\":\"gcodes/outside/secret.gcode\"}" },
        .{ handleMove, "{\"source\":\"gcodes/inside.gcode\",\"dest\":\"gcodes/outside/moved.gcode\"}" },
        .{ handleCopy, "{\"source\":\"gcodes/inside.gcode\",\"dest\":\"gcodes/outside/copied.gcode\"}" },
    };
    inline for (cases) |case| try testing.expectError(error.Forbidden, case[0](@ptrCast(&ctx), try objParams(alloc, case[1]), alloc));
    try testing.expectEqual(StatKind.file, tr.exists("config/secret.gcode"));
    try testing.expectEqual(StatKind.file, tr.exists("gcodes/inside.gcode"));
    try testing.expectEqual(StatKind.missing, tr.exists("config/new"));
    try testing.expectEqual(StatKind.missing, tr.exists("config/moved.gcode"));
    try testing.expectEqual(StatKind.missing, tr.exists("config/copied.gcode"));
}

test "root handles retain in-root aliases and reject link loops and recursive copies" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tr = try TestRoots.init(alloc);
    defer tr.deinit();
    var ctx = tr.ctx();
    defer ctx.deinit();
    try tr.writeFile("gcodes/real/file.gcode", "G1\n");
    try tr.tmp.dir.symLink(tr.io, "real", "gcodes/alias", .{});
    const real = try std.Io.Dir.path.join(alloc, &.{ tr.roots[0].path, "real" });
    try tr.tmp.dir.symLink(tr.io, real, "gcodes/absolute", .{});
    for ([_][]const u8{ "alias/file.gcode", "absolute/file.gcode" }) |name| {
        const params = try alloc.print("{{\"filename\":\"{s}\"}}", .{name});
        const metadata = try handleMetadata(@ptrCast(&ctx), try objParams(alloc, params), alloc);
        try testing.expectEqual(@as(i64, 3), metadata.object.get("size").?.integer);
        try testing.expectEqualStrings(name, metadata.object.get("filename").?.string);
    }
    try tr.writeFile("gcodes/target.gcode", "wrong\n");
    try tr.writeFile("gcodes/real/target.gcode", "correct\n");
    try tr.writeFile("gcodes/real/sub/empty.gcode", "");
    try tr.tmp.dir.symLink(tr.io, "real/sub", "gcodes/inner", .{});
    try tr.tmp.dir.symLink(tr.io, "inner/../target.gcode", "gcodes/indirect", .{});
    const indirect = try resolveRequestPath(&ctx, alloc, "gcodes/indirect");
    const opened = try indirect.openFile(tr.io, alloc);
    defer opened.close(tr.io);
    try testing.expectEqualStrings("correct\n", try readMetadataHeader(tr.io, alloc, opened, (try opened.stat(tr.io)).size));
    try tr.tmp.dir.symLink(tr.io, "loop_b.gcode", "gcodes/loop_a.gcode", .{});
    try tr.tmp.dir.symLink(tr.io, "loop_a.gcode", "gcodes/loop_b.gcode", .{});
    try testing.expectError(error.Forbidden, handleMetadata(@ptrCast(&ctx), try objParams(alloc, "{\"filename\":\"loop_a.gcode\"}"), alloc));
    const prefix_escape = try alloc.print("{s}-outside/file.gcode", .{tr.roots[0].path});
    try tr.writeFile("gcodes-outside/file.gcode", "outside\n");
    try tr.tmp.dir.symLink(tr.io, prefix_escape, "gcodes/prefix_escape.gcode", .{});
    try testing.expectError(error.Forbidden, handleMetadata(@ptrCast(&ctx), try objParams(alloc, "{\"filename\":\"prefix_escape.gcode\"}"), alloc));
    try testing.expectError(error.InvalidParams, handleCopy(@ptrCast(&ctx), try objParams(alloc, "{\"source\":\"gcodes/real\",\"dest\":\"gcodes/alias/copy\"}"), alloc));
    try testing.expectEqual(StatKind.missing, tr.exists("gcodes/real/copy"));
    const copied = try handleCopy(@ptrCast(&ctx), try objParams(alloc, "{\"source\":\"gcodes/real\",\"dest\":\"gcodes/copied\"}"), alloc);
    try testing.expectEqualStrings("create_dir", copied.object.get("action").?.string);
    const file = try Dir.cwd().readFileAlloc(tr.io, try std.Io.Dir.path.join(alloc, &.{ tr.roots[0].path, "copied/file.gcode" }), alloc, .limited(32));
    try testing.expectEqualStrings("G1\n", file);
}

test "root traversal and copies release partial allocations" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tr = try TestRoots.init(alloc);
    defer tr.deinit();
    var ctx = tr.ctx();
    try tr.writeFile("gcodes/source/sub/file.gcode", "G28\n");
    const source = try resolveRequestPath(&ctx, alloc, "gcodes/source");
    const destination = try resolveRequestPath(&ctx, alloc, "gcodes/destination");
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn run(gpa: std.mem.Allocator, aio: std.Io, from: Resolved, to: Resolved) !void {
            var walker = try RootWalker.init(aio, gpa, from, .list);
            defer walker.deinit(aio);
            var count: usize = 0;
            while (try walker.next(aio)) |_| count += 1;
            try testing.expectEqual(@as(usize, 2), count);
            try copyTree(aio, gpa, from, to);
        }
    }.run, .{ tr.io, source, destination });
}

test "listings follow in-root links and skip escaping or dangling ones" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tr = try TestRoots.init(alloc);
    defer tr.deinit();
    var ctx = tr.ctx();
    defer ctx.deinit();
    var vtable = testing.io.vtable.*;
    vtable.dirRead = struct {
        fn read(userdata: ?*anyopaque, reader: *Dir.Reader, entries: []Dir.Entry) Dir.Reader.Error!usize {
            const count = try testing.io.vtable.dirRead(userdata, reader, entries);
            for (entries[0..count]) |*entry| entry.kind = .unknown;
            return count;
        }
    }.read;
    ctx.io = .{ .userdata = testing.io.userdata, .vtable = &vtable };
    try tr.writeFile("gcodes/real/file.gcode", "G1\n");
    try tr.writeFile("gcodes/Zeta.gcode", "G1\n");
    try tr.writeFile("gcodes/notes.txt", "x\n");
    try tr.writeFile("config/secret.gcode", "secret\n");
    try tr.tmp.dir.symLink(tr.io, "real", "gcodes/alias", .{});
    try tr.tmp.dir.symLink(tr.io, "real/file.gcode", "gcodes/link.gcode", .{});
    try tr.tmp.dir.symLink(tr.io, "file.gcode", "gcodes/real/inner.gcode", .{});
    try tr.tmp.dir.symLink(tr.io, "missing.gcode", "gcodes/dangling.gcode", .{});
    var long_component: [Dir.max_name_bytes + 1]u8 = undefined;
    @memset(&long_component, 'x');
    try tr.tmp.dir.symLink(tr.io, &long_component, "gcodes/too-long.gcode", .{});
    try tr.tmp.dir.symLink(tr.io, tr.roots[1].path, "gcodes/outside", .{});
    const secret = try std.Io.Dir.path.join(alloc, &.{ tr.roots[1].path, "secret.gcode" });
    try tr.tmp.dir.symLink(tr.io, secret, "gcodes/escape.gcode", .{});

    const listing = try handleGetDirectory(@ptrCast(&ctx), try objParams(alloc, "{\"path\":\"gcodes\"}"), alloc);
    var names: std.ArrayList(u8) = .empty;
    for (listing.object.get("dirs").?.array.items) |d| try names.print(alloc, "d:{s} ", .{d.object.get("dirname").?.string});
    for (listing.object.get("files").?.array.items) |f| {
        try names.print(alloc, "f:{s} ", .{f.object.get("filename").?.string});
        if (std.mem.eql(u8, f.object.get("filename").?.string, "link.gcode")) try testing.expectEqualStrings("r", f.object.get("permissions").?.string);
    }
    for ([_][]const u8{ "d:real ", "d:alias ", "f:link.gcode ", "f:Zeta.gcode " }) |want| {
        try testing.expect(std.mem.find(u8, names.items, want) != null);
    }
    for ([_][]const u8{ "dangling", "escape", "outside", "too-long" }) |hidden| {
        try testing.expect(std.mem.find(u8, names.items, hidden) == null);
    }

    // The first directory alias in byte order wins ("alias" < "real"),
    // regardless of readdir order (DST); returned paths sort
    // case-insensitively.
    const list = try handleList(@ptrCast(&ctx), try objParams(alloc, "{\"root\":\"gcodes\"}"), alloc);
    try testing.expectEqual(@as(usize, 4), list.array.items.len);
    const expected: [4][]const u8 = .{ "alias/file.gcode", "alias/inner.gcode", "link.gcode", "Zeta.gcode" };
    for (expected, list.array.items) |want, got| {
        try testing.expectEqualStrings(want, got.object.get("path").?.string);
        try testing.expectEqual(@as(i64, 3), got.object.get("size").?.integer);
        if (std.mem.eql(u8, want, "link.gcode")) try testing.expectEqualStrings("r", got.object.get("permissions").?.string);
    }

    _ = try handleCopy(@ptrCast(&ctx), try objParams(alloc, "{\"source\":\"gcodes/real\",\"dest\":\"gcodes/copied\"}"), alloc);
    const inner = try std.Io.Dir.path.join(alloc, &.{ tr.roots[0].path, "copied/inner.gcode" });
    try testing.expectEqualStrings("G1\n", try Dir.cwd().readFileAlloc(tr.io, inner, alloc, .limited(16)));
}

test "DST: directory walks replay in byte order, not readdir order" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tr = try TestRoots.init(alloc);
    defer tr.deinit();
    // Creation order differs from byte order on purpose: an unsorted walk
    // (creation/inode order on tmpfs) must not reach listing aliases,
    // copy side effects, or zip entry order.
    try tr.writeFile("gcodes/Zeta.gcode", "G1\n");
    try tr.writeFile("gcodes/alpha.gcode", "G1\n");
    try tr.writeFile("gcodes/mid.gcode", "G1\n");
    try tr.writeFile("gcodes/real/file.gcode", "G1\n");
    try tr.writeFile("gcodes/real/inner.gcode", "G1\n");
    try tr.tmp.dir.symLink(tr.io, "real", "gcodes/alias", .{});
    try tr.tmp.dir.symLink(tr.io, "real", "gcodes/zalias", .{});
    var ctx = tr.ctx();
    defer ctx.deinit();

    // First alias in byte order ("alias" < "real" < "zalias") wins the
    // canonical directory, whichever way the filesystem listed them.
    const base = try resolveRequestPath(&ctx, alloc, "gcodes");
    var walker = try RootWalker.init(tr.io, alloc, base, .list);
    defer walker.deinit(tr.io);
    var seen: std.ArrayList([]const u8) = .empty;
    defer seen.deinit(alloc);
    while (try walker.next(tr.io)) |entry| try seen.append(alloc, try alloc.dupe(u8, entry.path));
    try testing.expectEqualStrings("Zeta.gcode|alias|alias/file.gcode|alias/inner.gcode|alpha.gcode|mid.gcode|real|zalias", try std.mem.join(alloc, "|", seen.items));

    // Zip entries follow archive-source byte order, so the same tree
    // produces byte-identical archives from any readdir order.
    _ = try handleZip(@ptrCast(&ctx), try objParams(alloc, "{\"dest\":\"config/out.zip\",\"items\":[\"gcodes\"],\"store_only\":true}"), alloc);
    const zip_path = try std.Io.Dir.path.join(alloc, &.{ tr.base_path, "config/out.zip" });
    const file = try Dir.cwd().openFile(tr.io, zip_path, .{});
    defer file.close(tr.io);
    var read_buf: [8192]u8 = undefined;
    var reader = file.reader(tr.io, &read_buf);
    var iter = try std.zip.Iterator.init(&reader);
    var names: std.ArrayList([]const u8) = .empty;
    defer names.deinit(alloc);
    while (try iter.next()) |entry| {
        var snk: std.Io.Writer.Allocating = .init(alloc);
        defer snk.deinit();
        try entry.extractTo(&reader, &snk.writer);
        var name_buf: [256]u8 = undefined;
        const fname = try entry.getFilename(&reader, &name_buf, .{});
        try names.append(alloc, try alloc.dupe(u8, fname));
    }
    try testing.expectEqualStrings("gcodes/Zeta.gcode|gcodes/alpha.gcode|gcodes/mid.gcode", try std.mem.join(alloc, "|", names.items));
}

test "server.files.list skips a directory it cannot open" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tr = try TestRoots.init(alloc);
    defer tr.deinit();
    var ctx = tr.ctx();
    try tr.writeFile("gcodes/open.gcode", "G1\n");
    try tr.writeFile("gcodes/locked/hidden.gcode", "G1\n");
    var vtable = testing.io.vtable.*;
    vtable.dirOpenDir = struct {
        fn open(userdata: ?*anyopaque, dir: Dir, name: []const u8, options: Dir.OpenOptions) Dir.OpenError!Dir {
            if (std.mem.eql(u8, name, "locked")) return error.AccessDenied;
            return testing.io.vtable.dirOpenDir(userdata, dir, name, options);
        }
    }.open;
    ctx.io = .{ .userdata = testing.io.userdata, .vtable = &vtable };
    const list = try handleList(@ptrCast(&ctx), try objParams(alloc, "{\"root\":\"gcodes\"}"), alloc);
    var saw_open = false;
    for (list.array.items) |item| {
        if (std.mem.eql(u8, item.object.get("path").?.string, "open.gcode")) saw_open = true;
        try testing.expect(!std.mem.endsWith(u8, item.object.get("path").?.string, "hidden.gcode"));
    }
    try testing.expect(saw_open);
}

test "linked directories are listed once and copied with their contents" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tr = try TestRoots.init(a);
    defer tr.deinit();
    var ctx = tr.ctx();
    defer ctx.deinit();
    try tr.writeFile("gcodes/target/file.gcode", "G28\n");
    try tr.tmp.dir.createDirPath(tr.io, "gcodes/source");
    try tr.tmp.dir.symLink(tr.io, "../target", "gcodes/source/alias", .{});
    try tr.tmp.dir.symLink(tr.io, "../target", "gcodes/source/second", .{});
    const list = try handleList(@ptrCast(&ctx), try objParams(a, "{\"root\":\"gcodes\"}"), a);
    try testing.expectEqual(@as(usize, 1), list.array.items.len);
    const listed = list.array.items[0].object.get("path").?.string;
    try testing.expect(std.mem.eql(u8, listed, "source/alias/file.gcode") or std.mem.eql(u8, listed, "source/second/file.gcode") or std.mem.eql(u8, listed, "target/file.gcode"));
    _ = try handleCopy(@ptrCast(&ctx), try objParams(a, "{\"source\":\"gcodes/source\",\"dest\":\"gcodes/copy\"}"), a);
    const copied = try std.Io.Dir.path.join(a, &.{ tr.roots[0].path, "copy/alias/file.gcode" });
    try testing.expectEqualStrings("G28\n", try Dir.cwd().readFileAlloc(tr.io, copied, a, .limited(32)));
    const second = try std.Io.Dir.path.join(a, &.{ tr.roots[0].path, "copy/second/file.gcode" });
    try testing.expectEqualStrings("G28\n", try Dir.cwd().readFileAlloc(tr.io, second, a, .limited(32)));
}

test "linked copy cycles and links into the output are rejected" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tr = try TestRoots.init(a);
    defer tr.deinit();
    var ctx = tr.ctx();
    defer ctx.deinit();
    try tr.writeFile("gcodes/source/file.gcode", "G28\n");
    try tr.tmp.dir.symLink(tr.io, ".", "gcodes/source/loop", .{});
    const list = try handleList(@ptrCast(&ctx), try objParams(a, "{\"root\":\"gcodes\"}"), a);
    try testing.expectEqual(@as(usize, 1), list.array.items.len);
    try testing.expectError(error.InvalidParams, handleCopy(@ptrCast(&ctx), try objParams(a, "{\"source\":\"gcodes/source\",\"dest\":\"gcodes/copy\"}"), a));
    try tr.tmp.dir.deleteTree(tr.io, "gcodes/copy");
    try tr.tmp.dir.deleteFile(tr.io, "gcodes/source/loop");
    try tr.tmp.dir.symLink(tr.io, "../copy", "gcodes/source/output", .{});
    try testing.expectError(error.InvalidParams, handleCopy(@ptrCast(&ctx), try objParams(a, "{\"source\":\"gcodes/source\",\"dest\":\"gcodes/copy\"}"), a));
}

test "root traversal refuses directories beyond its work limit" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tr = try TestRoots.init(a);
    defer tr.deinit();
    var ctx = tr.ctx();
    try tr.writeFile("gcodes/sub/file.gcode", "G28\n");
    const base = try resolveRequestPath(&ctx, a, "gcodes");
    var walker = try RootWalker.init(tr.io, testing.allocator, base, .list);
    defer walker.deinit(tr.io);
    walker.directories = RootWalker.max_directories;
    try testing.expectError(error.InvalidParams, walker.next(tr.io));
}

test "fuzz root traversal: linked directories cannot escape or recurse forever" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *testing.Smith) !void {
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            var tr = try TestRoots.init(a);
            defer tr.deinit();
            var ctx = tr.ctx();
            defer ctx.deinit();
            try tr.writeFile("gcodes/source/local.gcode", "inside\n");
            try tr.writeFile("gcodes/target/linked.gcode", "linked\n");
            try tr.writeFile("config/secret.gcode", "outside\n");
            const targets = [_][]const u8{ "../target", ".", "..", "../../config", "missing", "../copy" };
            const target = targets[smith.value(u8) % targets.len];
            try tr.tmp.dir.symLink(tr.io, target, "gcodes/source/alias", .{});
            const list = try handleList(@ptrCast(&ctx), try objParams(a, "{\"root\":\"gcodes\"}"), a);
            try testing.expectEqual(@as(usize, 2), list.array.items.len);
            for (list.array.items) |item| try testing.expect(!std.mem.endsWith(u8, item.object.get("path").?.string, "secret.gcode"));
            const params = try objParams(a, "{\"source\":\"gcodes/source\",\"dest\":\"gcodes/copy\"}");
            if (handleCopy(@ptrCast(&ctx), params, a)) |_| {
                try testing.expectEqualStrings("../target", target);
                const path = try std.Io.Dir.path.join(a, &.{ tr.roots[0].path, "copy/alias/linked.gcode" });
                try testing.expectEqualStrings("linked\n", try Dir.cwd().readFileAlloc(tr.io, path, a, .limited(32)));
            } else |err| switch (err) {
                error.InvalidParams, error.NotFound, error.FileNotFound, error.Forbidden => {},
                else => return err,
            }
        }
    }.run, .{});
}

test "file changes unlock a paused gcode after Klippy shutdown" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tr = try TestRoots.init(a);
    defer tr.deinit();
    try tr.writeFile("gcodes/print.gcode", "G28\n");
    var js = job_state_component.JobStateCtx.init(testing.allocator);
    defer js.deinit();
    var info: ServerInfo = .{ .klippy_state = "ready", .io = tr.io };
    var ctx = tr.ctx();
    ctx.job_state = &js;
    ctx.server_info = &info;
    js.statusUpdate(try objParams(a, "{\"state\":\"paused\",\"filename\":\"print.gcode\"}"));
    const params = try objParams(a, "{\"path\":\"gcodes/print.gcode\"}");
    try testing.expectError(error.FileInUse, handleDeleteFile(@ptrCast(&ctx), params, a));
    info.klippy_state = "shutdown";
    _ = try handleDeleteFile(@ptrCast(&ctx), params, a);
    try testing.expectEqual(StatKind.missing, tr.exists("gcodes/print.gcode"));
}

test "fuzz root file access: links cannot expose another registered root" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *testing.Smith) !void {
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            const alloc = arena.allocator();
            var tr = try TestRoots.init(alloc);
            defer tr.deinit();
            var ctx = tr.ctx();
            defer ctx.deinit();
            try tr.writeFile("gcodes/sub/file.gcode", "inside\n");
            try tr.writeFile("config/file.gcode", "outside\n");
            const segments = [_][]const u8{ "sub", "..", ".", "config", "file.gcode", "alias" };
            var target: std.ArrayList(u8) = .empty;
            for (0..1 + smith.value(u8) % 8) |_| {
                if (target.items.len != 0) try target.append(alloc, '/');
                try target.appendSlice(alloc, segments[smith.value(u8) % segments.len]);
            }
            try tr.tmp.dir.symLink(tr.io, target.items, "gcodes/alias", .{});
            const path = try resolveRequestPath(&ctx, alloc, "gcodes/alias");
            const file = path.openFile(tr.io, alloc) catch return;
            defer file.close(tr.io);
            try testing.expectEqualStrings("inside\n", try readMetadataHeader(tr.io, alloc, file, (try file.stat(tr.io)).size));
            var parent = try path.parent(tr.io, alloc, .{ .follow_leaf = true });
            defer parent.close(tr.io);
            const canonical = try parent.dir.realPathFileAlloc(tr.io, parent.name, alloc);
            try testing.expect(std.mem.startsWith(u8, canonical, tr.roots[0].path));
            try testing.expectEqual(@as(u64, 7), (try path.stat(tr.io, alloc)).size);
        }
    }.run, .{});
}

// ---- handlers ----

test "handleRoots: lists configured roots with permissions" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tr = try TestRoots.init(a);
    defer tr.deinit();
    var c = tr.ctx();

    const result = try handleRoots(@ptrCast(&c), .null, a);
    try testing.expectEqual(@as(usize, 3), result.array.items.len);
    const first = result.array.items[0].object;
    try testing.expectEqualStrings("gcodes", first.get("name").?.string);
    try testing.expectEqualStrings("rw", first.get("permissions").?.string);
    const logs = result.array.items[2].object;
    try testing.expectEqualStrings("logs", logs.get("name").?.string);
    try testing.expectEqualStrings("r", logs.get("permissions").?.string);
}

test "handleList: returns files in root with path/size/modified" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tr = try TestRoots.init(a);
    defer tr.deinit();
    try tr.writeFile("gcodes/a.gcode", "G28\n");
    try tr.writeFile("gcodes/sub/b.gcode", "G1\n");
    var c = tr.ctx();

    const result = try handleList(@ptrCast(&c), try objParams(a, "{\"root\":\"gcodes\"}"), a);
    try testing.expectEqual(@as(usize, 2), result.array.items.len);
    // Sorted case-insensitively by path (handleList contract); sizes are the
    // exact byte counts written above, modified is a positive float epoch.
    try testing.expectEqualStrings("a.gcode", result.array.items[0].object.get("path").?.string);
    try testing.expectEqualStrings("sub/b.gcode", result.array.items[1].object.get("path").?.string);
    try testing.expectEqual(@as(i64, 4), result.array.items[0].object.get("size").?.integer); // "G28\n"
    try testing.expectEqual(@as(i64, 3), result.array.items[1].object.get("size").?.integer); // "G1\n"
    for (result.array.items) |it| {
        try testing.expect(it.object.get("modified").?.float > 0);
    }
}

test "handleList: sorts by Unicode lower, not ASCII order" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tr = try TestRoots.init(a);
    defer tr.deinit();
    try tr.writeFile("gcodes/\u{00c9}.gcode", "G28\n");
    try tr.writeFile("gcodes/Z.gcode", "G28\n");
    try tr.writeFile("gcodes/e.gcode", "G28\n");
    var c = tr.ctx();
    const result = try handleList(@ptrCast(&c), try objParams(a, "{\"root\":\"gcodes\"}"), a);
    try std.testing.expectEqual(@as(usize, 3), result.array.items.len);
    try std.testing.expectEqualStrings("e.gcode", result.array.items[0].object.get("path").?.string);
    try std.testing.expectEqualStrings("Z.gcode", result.array.items[1].object.get("path").?.string);
    try std.testing.expectEqualStrings("\u{00c9}.gcode", result.array.items[2].object.get("path").?.string);
}

test "listings skip non-UTF8 filenames instead of emitting byte arrays" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tr = try TestRoots.init(a);
    defer tr.deinit();
    try tr.writeFile("gcodes/good.gcode", "G28\n");
    const bad = try std.Io.Dir.path.join(a, &.{ tr.roots[0].path, "\xff\xfecaf\xe9.gcode" });
    try Dir.cwd().writeFile(tr.io, .{ .sub_path = bad, .data = "G28\n" });
    var c = tr.ctx();
    defer c.deinit();
    const list = try handleList(@ptrCast(&c), try objParams(a, "{\"root\":\"gcodes\"}"), a);
    try std.testing.expectEqual(@as(usize, 1), list.array.items.len);
    try std.testing.expectEqualStrings("good.gcode", list.array.items[0].object.get("path").?.string);
    try std.testing.expect(std.unicode.utf8ValidateSlice(list.array.items[0].object.get("path").?.string));
    const dir = try handleGetDirectory(@ptrCast(&c), try objParams(a, "{\"path\":\"gcodes\"}"), a);
    try std.testing.expectEqual(@as(usize, 1), dir.object.get("files").?.array.items.len);
    try std.testing.expectEqualStrings("good.gcode", dir.object.get("files").?.array.items[0].object.get("filename").?.string);
}

test "handleGetDirectory: dirs/files/disk_usage/root_info shape" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tr = try TestRoots.init(a);
    defer tr.deinit();
    try tr.writeFile("gcodes/top.gcode", "G28\n");
    try Dir.cwd().createDirPath(tr.io, try std.Io.Dir.path.join(a, &.{ tr.roots[0].path, "subdir" }));
    var c = tr.ctx();

    const result = try handleGetDirectory(@ptrCast(&c), try objParams(a, "{\"path\":\"gcodes\"}"), a);
    const o = result.object;
    try testing.expect(o.get("dirs").? == .array);
    try testing.expect(o.get("files").? == .array);
    const du = o.get("disk_usage").?.object;
    const total = du.get("total").?.integer;
    const used = du.get("used").?.integer;
    const free = du.get("free").?.integer;
    try testing.expect(total > 0);
    try testing.expect(used >= 0 and free >= 0);
    try testing.expect(used + free <= total);
    const ri = o.get("root_info").?.object;
    try testing.expectEqualStrings("gcodes", ri.get("name").?.string);
    try testing.expectEqualStrings("rw", ri.get("permissions").?.string);
    try testing.expectEqual(@as(usize, 1), o.get("dirs").?.array.items.len);
    try testing.expectEqual(@as(usize, 1), o.get("files").?.array.items.len);
}

test "diskUsage: an invalid directory is an error, not zero byte counts" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    try testing.expectError(error.DiskUsageUnavailable, diskUsage(arena.allocator(), .{ .handle = -1 }));
}

test "handleGetDirectory: extended gcodes include metadata and preserve basenames" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tr = try TestRoots.init(a);
    defer tr.deinit();
    const gcode = "; generated by PrusaSlicer 2.7.4 on 2024-01-15 at 08:30:00 UTC\n; estimated printing time (normal mode) = 5025s\n";
    try tr.writeFile("gcodes/sub/print.gcode", gcode);
    try tr.writeFile("config/print.gcode", gcode);
    var c = tr.ctx();
    defer c.deinit();

    const plain = try handleGetDirectory(@ptrCast(&c), try objParams(a, "{\"path\":\"gcodes/sub\"}"), a);
    try testing.expect(plain.object.get("files").?.array.items[0].object.get("slicer") == null);
    const extended = try handleGetDirectory(@ptrCast(&c), try objParams(a, "{\"path\":\"gcodes/sub\",\"extended\":true}"), a);
    const file = extended.object.get("files").?.array.items[0].object;
    try testing.expectEqualStrings("print.gcode", file.get("filename").?.string);
    try testing.expectEqualStrings("rw", file.get("permissions").?.string);
    try testing.expect(file.get("slicer") != null);
    try testing.expectEqualStrings("PrusaSlicer", file.get("slicer").?.string);
    try testing.expectEqual(@as(f64, 5025), file.get("estimated_time").?.float);
    try testing.expectEqual(@as(usize, 1), c.metadata_cache.count());

    const config = try handleGetDirectory(@ptrCast(&c), try objParams(a, "{\"path\":\"config\",\"extended\":\"true\"}"), a);
    try testing.expect(config.object.get("files").?.array.items[0].object.get("slicer") == null);
}

test "handleGetDirectory: one unreadable gcode does not hide the others" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tr = try TestRoots.init(a);
    defer tr.deinit();
    try tr.writeFile("gcodes/good.gcode", "; generated by PrusaSlicer 2.7.4 on 2024-01-15\n");
    try tr.writeFile("gcodes/locked.gcode", "G28\n");
    var c = tr.ctx();
    defer c.deinit();
    var vtable = testing.io.vtable.*;
    vtable.dirOpenFile = struct {
        fn open(userdata: ?*anyopaque, dir: Dir, name: []const u8, options: Dir.OpenFileOptions) std.Io.File.OpenError!std.Io.File {
            if (std.mem.eql(u8, name, "locked.gcode")) return error.AccessDenied;
            return testing.io.vtable.dirOpenFile(userdata, dir, name, options);
        }
    }.open;
    c.io = .{ .userdata = testing.io.userdata, .vtable = &vtable };
    const listed = try handleGetDirectory(@ptrCast(&c), try objParams(a, "{\"path\":\"gcodes\",\"extended\":true}"), a);
    const files = listed.object.get("files").?.array.items;
    try testing.expectEqual(@as(usize, 2), files.len);
    try testing.expectEqualStrings("PrusaSlicer", files[0].object.get("slicer").?.string);
    try testing.expectEqualStrings("locked.gcode", files[1].object.get("filename").?.string);
    try testing.expectEqual(@as(i64, 4), files[1].object.get("size").?.integer);
    try testing.expect(files[1].object.get("slicer") == null);
}

test "fuzz diskUsage: directory handles return bounded byte counts" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            const dir: Dir = if (smith.valueWithHash(bool, 0))
                try Dir.cwd().openDir(testing.io, ".", .{ .iterate = true })
            else
                .{ .handle = -1 };
            defer if (dir.handle != -1) dir.close(testing.io);
            const result = diskUsage(a, dir) catch |err| {
                try testing.expect(dir.handle == -1 and err == error.DiskUsageUnavailable);
                return;
            };
            const total = result.object.get("total").?.integer;
            const used = result.object.get("used").?.integer;
            const free = result.object.get("free").?.integer;
            try testing.expect(total >= 0 and used >= 0 and free >= 0);
            try testing.expect(used + free <= total);
        }
    }.run, .{});
}

test "handlePostDirectory: mkdir then notify info shape" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tr = try TestRoots.init(a);
    defer tr.deinit();
    var c = tr.ctx();

    const result = try handlePostDirectory(@ptrCast(&c), try objParams(a, "{\"path\":\"gcodes/newdir\"}"), a);
    try testing.expectEqualStrings("create_dir", result.object.get("action").?.string);
    const item = result.object.get("item").?.object;
    try testing.expectEqualStrings("newdir", item.get("path").?.string);
    try testing.expectEqualStrings("gcodes", item.get("root").?.string);
    try testing.expectEqual(StatKind.dir, tr.exists("gcodes/newdir"));

    // os.mkdir semantics: no parents, no existing entry.
    try testing.expectError(error.FileExists, handlePostDirectory(@ptrCast(&c), try objParams(a, "{\"path\":\"gcodes/newdir\"}"), a));
    try testing.expectError(error.InvalidParams, handlePostDirectory(@ptrCast(&c), try objParams(a, "{\"path\":\"gcodes/missing/child\"}"), a));
    try testing.expectEqual(StatKind.missing, tr.exists("gcodes/missing"));
}

test "handlePostDirectory: keyed retry of applied mkdir succeeds, unkeyed still errors" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tr = try TestRoots.init(a);
    defer tr.deinit();
    var c = tr.ctx();
    defer c.deinit();

    const first = try handlePostDirectory(@ptrCast(&c), try objParams(a, "{\"path\":\"gcodes/keyed\",\"_idempotency_key\":\"mk1\"}"), a);
    try testing.expectEqualStrings("create_dir", first.object.get("action").?.string);
    // Lost-response retry with the same key: same success result, no error.
    const retry = try handlePostDirectory(@ptrCast(&c), try objParams(a, "{\"path\":\"gcodes/keyed\",\"_idempotency_key\":\"mk1\"}"), a);
    try testing.expectEqualStrings("create_dir", retry.object.get("action").?.string);
    try testing.expectEqualStrings("keyed", retry.object.get("item").?.object.get("path").?.string);
    try testing.expectEqual(StatKind.dir, tr.exists("gcodes/keyed"));
    // A different key is a new logical mkdir: existing entry still errors.
    try testing.expectError(error.FileExists, handlePostDirectory(@ptrCast(&c), try objParams(a, "{\"path\":\"gcodes/keyed\",\"_idempotency_key\":\"mk2\"}"), a));
    // Same key, different path: not a replay of mk1.
    const other = try handlePostDirectory(@ptrCast(&c), try objParams(a, "{\"path\":\"gcodes/other\",\"_idempotency_key\":\"mk1\"}"), a);
    try testing.expectEqualStrings("other", other.object.get("item").?.object.get("path").?.string);
    try testing.expectEqual(StatKind.dir, tr.exists("gcodes/other"));
}

test "handleMove: keyed retry of applied move succeeds, unkeyed still 404" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tr = try TestRoots.init(a);
    defer tr.deinit();
    try tr.writeFile("gcodes/orig.gcode", "G28\n");
    try tr.writeFile("gcodes/d1.gcode", "G1\n");
    try tr.writeFile("gcodes/dangle.gcode", "G2\n");
    var c = tr.ctx();
    defer c.deinit();

    const first = try handleMove(@ptrCast(&c), try objParams(a, "{\"source\":\"gcodes/orig.gcode\",\"dest\":\"gcodes/moved.gcode\",\"_idempotency_key\":\"mv1\"}"), a);
    try testing.expectEqualStrings("move_file", first.object.get("action").?.string);
    try testing.expectEqualStrings("orig.gcode", first.object.get("source_item").?.object.get("path").?.string);
    // Lost-response retry with the same key: same success, no second move.
    const retry = try handleMove(@ptrCast(&c), try objParams(a, "{\"source\":\"gcodes/orig.gcode\",\"dest\":\"gcodes/moved.gcode\",\"_idempotency_key\":\"mv1\"}"), a);
    try testing.expectEqualStrings("move_file", retry.object.get("action").?.string);
    try testing.expectEqualStrings("moved.gcode", retry.object.get("item").?.object.get("path").?.string);
    try testing.expectEqualStrings("orig.gcode", retry.object.get("source_item").?.object.get("path").?.string);
    try testing.expectEqual(StatKind.file, tr.exists("gcodes/moved.gcode"));
    try testing.expectEqual(StatKind.missing, tr.exists("gcodes/orig.gcode"));
    // Unkeyed retry keeps Moonraker semantics: source gone is a 404.
    try testing.expectError(error.NotFound, handleMove(@ptrCast(&c), try objParams(a, "{\"source\":\"gcodes/orig.gcode\",\"dest\":\"gcodes/moved.gcode\"}"), a));
    // A different key is a new logical move: still 404.
    try testing.expectError(error.NotFound, handleMove(@ptrCast(&c), try objParams(a, "{\"source\":\"gcodes/orig.gcode\",\"dest\":\"gcodes/moved.gcode\",\"_idempotency_key\":\"mv2\"}"), a));
    // Same key, different dest: not a replay of mv1.
    try testing.expectError(error.NotFound, handleMove(@ptrCast(&c), try objParams(a, "{\"source\":\"gcodes/orig.gcode\",\"dest\":\"gcodes/elsewhere.gcode\",\"_idempotency_key\":\"mv1\"}"), a));
    // Dest-is-a-directory form: target computed inside the directory.
    try tr.writeFile("gcodes/sub/keep.txt", "x");
    _ = try handleMove(@ptrCast(&c), try objParams(a, "{\"source\":\"gcodes/d1.gcode\",\"dest\":\"gcodes/sub\",\"_idempotency_key\":\"mvdir\"}"), a);
    const retry_dir = try handleMove(@ptrCast(&c), try objParams(a, "{\"source\":\"gcodes/d1.gcode\",\"dest\":\"gcodes/sub\",\"_idempotency_key\":\"mvdir\"}"), a);
    try testing.expectEqualStrings("move_file", retry_dir.object.get("action").?.string);
    // Guard: a recorded key whose target has since vanished is not a replay.
    _ = try handleMove(@ptrCast(&c), try objParams(a, "{\"source\":\"gcodes/dangle.gcode\",\"dest\":\"gcodes/dangled.gcode\",\"_idempotency_key\":\"mvgone\"}"), a);
    try Dir.cwd().deleteFile(tr.io, try std.Io.Dir.path.join(a, &.{ tr.roots[0].path, "dangled.gcode" }));
    try testing.expectError(error.NotFound, handleMove(@ptrCast(&c), try objParams(a, "{\"source\":\"gcodes/dangle.gcode\",\"dest\":\"gcodes/dangled.gcode\",\"_idempotency_key\":\"mvgone\"}"), a));
}

test "handleMove: keyed retry survives past mkdir ledger, no double-free on eviction" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tr = try TestRoots.init(a);
    defer tr.deinit();
    var c = tr.ctx();
    defer c.deinit();
    // Fill past the 128 cap: eviction frees the oldest entries exactly once
    // (testing allocator catches a double-free / leak at c.deinit).
    var i: usize = 0;
    while (i < 140) : (i += 1) {
        const src = try std.fmt.allocPrint(a, "gcodes/f{d}.gcode", .{i});
        const dst = try std.fmt.allocPrint(a, "gcodes/g{d}.gcode", .{i});
        const key = try std.fmt.allocPrint(a, "evict-{d}", .{i});
        try tr.writeFile(src, "x");
        const params = try std.fmt.allocPrint(a, "{{\"source\":\"{s}\",\"dest\":\"{s}\",\"_idempotency_key\":\"{s}\"}}", .{ src, dst, key });
        _ = try handleMove(@ptrCast(&c), try objParams(a, params), a);
    }
    const retry_last = try handleMove(@ptrCast(&c), try objParams(a, "{\"source\":\"gcodes/f139.gcode\",\"dest\":\"gcodes/g139.gcode\",\"_idempotency_key\":\"evict-139\"}"), a);
    try testing.expectEqualStrings("move_file", retry_last.object.get("action").?.string);
    // Oldest entry evicted: its retry is a plain 404 again (documented ceiling).
    try testing.expectError(error.NotFound, handleMove(@ptrCast(&c), try objParams(a, "{\"source\":\"gcodes/f0.gcode\",\"dest\":\"gcodes/g0.gcode\",\"_idempotency_key\":\"evict-0\"}"), a));
}

test "startOrQueue: retried upload queues the file only once" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tr = try TestRoots.init(a);
    defer tr.deinit();
    var c = tr.ctx();
    defer c.deinit();

    var sqlite = try sqlite_store.SqliteStore.open(testing.io, ":memory:");
    defer sqlite.deinit();
    var core = @import("../server/core.zig").Core.init();
    var conns = @import("../server/connections.zig").Connections.init(a, &core);
    defer conns.deinit(testing.io);
    var bus = NotifyBus.init(&core, &conns);
    var queue = try job_queue_component.JobQueueCtx.init(a, testing.io, sqlite.dataStore(), &bus);
    defer queue.deinit();
    c.job_queue = &queue;
    c.queue_gcode_uploads = true;

    // Printer busy: first upload queues. A retry (lost response) must not
    // enqueue a second copy that would print again after the first.
    const first = try c.startOrQueue("a.gcode", false, a, true, null);
    try testing.expect(first.queued);
    const second = try c.startOrQueue("a.gcode", false, a, true, null);
    try testing.expect(second.queued);
    try testing.expectEqual(@as(usize, 1), queue.jobs.items.len);

    // Retry arriving after the first attempt already started this file:
    // already printing is the goal state, so nothing new is queued.
    var js = job_state_component.JobStateCtx.init(a);
    defer js.deinit();
    js.initialize(try objParams(a, "{\"state\":\"printing\",\"filename\":\"a.gcode\"}"));
    c.job_state = &js;
    const third = try c.startOrQueue("a.gcode", false, a, true, null);
    try testing.expect(third.queued);
    try testing.expectEqual(@as(usize, 1), queue.jobs.items.len);
    // A different file still queues behind the active print.
    const other = try c.startOrQueue("b.gcode", false, a, true, null);
    try testing.expect(other.queued);
    try testing.expectEqual(@as(usize, 2), queue.jobs.items.len);

    // Once the job has left the queue, a new upload of the file queues again.
    _ = try job_queue_component.handleDeleteJob(&queue, try objParams(a, "{\"job_ids\":[\"upload:b.gcode\"]}"), a);
    try testing.expectEqual(@as(usize, 1), queue.jobs.items.len);
    try testing.expect((try c.startOrQueue("b.gcode", false, a, true, null)).queued);
    try testing.expectEqual(@as(usize, 2), queue.jobs.items.len);
    try testing.expectEqualStrings("b.gcode", queue.jobs.items[1].filename);
}

test "handlePostDirectory: read-only root → Forbidden" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tr = try TestRoots.init(a);
    defer tr.deinit();
    var c = tr.ctx();
    try testing.expectError(error.Forbidden, handlePostDirectory(@ptrCast(&c), try objParams(a, "{\"path\":\"logs/x\"}"), a));
}

test "handleDeleteDirectory: rmdir empty and force recursive" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tr = try TestRoots.init(a);
    defer tr.deinit();
    try Dir.cwd().createDirPath(tr.io, try std.Io.Dir.path.join(a, &.{ tr.roots[0].path, "empty" }));
    try tr.writeFile("gcodes/full/inner.gcode", "G1\n");
    var c = tr.ctx();

    const r1 = try handleDeleteDirectory(@ptrCast(&c), try objParams(a, "{\"path\":\"gcodes/empty\"}"), a);
    try testing.expectEqualStrings("delete_dir", r1.object.get("action").?.string);

    try testing.expectError(error.DirNotEmpty, handleDeleteDirectory(@ptrCast(&c), try objParams(a, "{\"path\":\"gcodes/full\"}"), a));
    const r2 = try handleDeleteDirectory(@ptrCast(&c), try objParams(a, "{\"path\":\"gcodes/full\",\"force\":true}"), a);
    try testing.expectEqualStrings("delete_dir", r2.object.get("action").?.string);
}

test "handleDeleteDirectory: cannot delete root" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tr = try TestRoots.init(a);
    defer tr.deinit();
    var c = tr.ctx();
    try testing.expectError(error.Forbidden, handleDeleteDirectory(@ptrCast(&c), try objParams(a, "{\"path\":\"gcodes\"}"), a));
}

test "handleMove: moves file and emits move_file action with source_item" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tr = try TestRoots.init(a);
    defer tr.deinit();
    try tr.writeFile("gcodes/orig.gcode", "G28\n");
    var c = tr.ctx();

    const result = try handleMove(@ptrCast(&c), try objParams(a, "{\"source\":\"gcodes/orig.gcode\",\"dest\":\"gcodes/moved.gcode\"}"), a);
    try testing.expectEqualStrings("move_file", result.object.get("action").?.string);
    const src = result.object.get("source_item").?.object;
    try testing.expectEqualStrings("orig.gcode", src.get("path").?.string);
    try testing.expectEqualStrings("gcodes", src.get("root").?.string);
    try testing.expectEqual(StatKind.file, tr.exists("gcodes/moved.gcode"));
    try testing.expectEqual(StatKind.missing, tr.exists("gcodes/orig.gcode"));
}

test "handleCopy: copies file with create_file then modify_file" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tr = try TestRoots.init(a);
    defer tr.deinit();
    try tr.writeFile("gcodes/src.gcode", "G28\n");
    var c = tr.ctx();

    const r1 = try handleCopy(@ptrCast(&c), try objParams(a, "{\"source\":\"gcodes/src.gcode\",\"dest\":\"gcodes/dst.gcode\"}"), a);
    try testing.expectEqualStrings("create_file", r1.object.get("action").?.string);
    const destination = try std.Io.Dir.path.join(a, &.{ tr.roots[0].path, "dst.gcode" });
    try testing.expectEqualStrings("G28\n", try Dir.cwd().readFileAlloc(tr.io, destination, a, .limited(32)));
    try tr.writeFile("gcodes/src.gcode", "G1 X1\n");
    const r2 = try handleCopy(@ptrCast(&c), try objParams(a, "{\"source\":\"gcodes/src.gcode\",\"dest\":\"gcodes/dst.gcode\"}"), a);
    try testing.expectEqualStrings("modify_file", r2.object.get("action").?.string);
    try testing.expectEqualStrings("G1 X1\n", try Dir.cwd().readFileAlloc(tr.io, destination, a, .limited(32)));
}

test "handleCopy: files and directories keep their modification time" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tr = try TestRoots.init(a);
    defer tr.deinit();
    try tr.tmp.dir.createDirPath(tr.io, "gcodes/set/inner");
    try tr.writeFile("gcodes/set/inner/a.gcode", "G28\n");
    const old: std.Io.Timestamp = .{ .nanoseconds = 1_700_000_000 * std.time.ns_per_s };
    for ([_][]const u8{ "gcodes/set/inner/a.gcode", "gcodes/set/inner", "gcodes/set" }) |path|
        try tr.tmp.dir.setTimestamps(tr.io, path, .{ .modify_timestamp = .{ .new = old } });
    var c = tr.ctx();
    defer c.deinit();
    _ = try handleCopy(@ptrCast(&c), try objParams(a, "{\"source\":\"gcodes/set\",\"dest\":\"gcodes/copy\"}"), a);
    const file = try handleCopy(@ptrCast(&c), try objParams(a, "{\"source\":\"gcodes/set/inner/a.gcode\",\"dest\":\"gcodes/b.gcode\"}"), a);
    try testing.expectEqual(@as(f64, 1_700_000_000), file.object.get("item").?.object.get("modified").?.float);
    for ([_][]const u8{ "gcodes/copy/inner/a.gcode", "gcodes/copy/inner", "gcodes/copy", "gcodes/b.gcode" }) |path|
        try testing.expectEqual(old, (try tr.tmp.dir.statFile(tr.io, path, .{})).mtime);
}

test "handleCopy: keyed retry replays without re-copying newer source bytes" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tr = try TestRoots.init(a);
    defer tr.deinit();
    try tr.writeFile("gcodes/src.gcode", "G28\n");
    var c = tr.ctx();
    defer c.deinit();

    const first = try handleCopy(@ptrCast(&c), try objParams(a, "{\"source\":\"gcodes/src.gcode\",\"dest\":\"gcodes/dst.gcode\",\"_idempotency_key\":\"cp1\"}"), a);
    try testing.expectEqualStrings("create_file", first.object.get("action").?.string);
    const destination = try std.Io.Dir.path.join(a, &.{ tr.roots[0].path, "dst.gcode" });
    try testing.expectEqualStrings("G28\n", try Dir.cwd().readFileAlloc(tr.io, destination, a, .limited(32)));

    // Source modified after first copy: keyed retry must replay recorded result
    // without overwriting dst or emitting `modify_file`.
    try tr.writeFile("gcodes/src.gcode", "G1 X1\n");
    const retry = try handleCopy(@ptrCast(&c), try objParams(a, "{\"source\":\"gcodes/src.gcode\",\"dest\":\"gcodes/dst.gcode\",\"_idempotency_key\":\"cp1\"}"), a);
    try testing.expectEqualStrings("create_file", retry.object.get("action").?.string);
    try testing.expectEqualStrings("G28\n", try Dir.cwd().readFileAlloc(tr.io, destination, a, .limited(32)));

    // A different key is a new logical copy: it re-copies and reports modify.
    const fresh = try handleCopy(@ptrCast(&c), try objParams(a, "{\"source\":\"gcodes/src.gcode\",\"dest\":\"gcodes/dst.gcode\",\"_idempotency_key\":\"cp2\"}"), a);
    try testing.expectEqualStrings("modify_file", fresh.object.get("action").?.string);
    try testing.expectEqualStrings("G1 X1\n", try Dir.cwd().readFileAlloc(tr.io, destination, a, .limited(32)));

    // Same key with a different target is a different logical operation.
    try testing.expectError(error.NotFound, handleCopy(@ptrCast(&c), try objParams(a, "{\"source\":\"gcodes/missing.gcode\",\"dest\":\"gcodes/dst.gcode\",\"_idempotency_key\":\"cp1\"}"), a));

    // Keyless copy keeps Moonraker semantics: always re-copies.
    try tr.writeFile("gcodes/src.gcode", "G28\n");
    const keyless = try handleCopy(@ptrCast(&c), try objParams(a, "{\"source\":\"gcodes/src.gcode\",\"dest\":\"gcodes/dst.gcode\"}"), a);
    try testing.expectEqualStrings("modify_file", keyless.object.get("action").?.string);
    try testing.expectEqualStrings("G28\n", try Dir.cwd().readFileAlloc(tr.io, destination, a, .limited(32)));
}

test "handleCopy: keyed directory retry replays create_dir without re-copying" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tr = try TestRoots.init(a);
    defer tr.deinit();
    try tr.writeFile("gcodes/real/file.gcode", "G1\n");
    var c = tr.ctx();
    defer c.deinit();

    const first = try handleCopy(@ptrCast(&c), try objParams(a, "{\"source\":\"gcodes/real\",\"dest\":\"gcodes/copied\",\"_idempotency_key\":\"cpd1\"}"), a);
    try testing.expectEqualStrings("create_dir", first.object.get("action").?.string);
    try tr.writeFile("gcodes/real/file.gcode", "G2\n");
    const retry = try handleCopy(@ptrCast(&c), try objParams(a, "{\"source\":\"gcodes/real\",\"dest\":\"gcodes/copied\",\"_idempotency_key\":\"cpd1\"}"), a);
    try testing.expectEqualStrings("create_dir", retry.object.get("action").?.string);
    try testing.expectEqualStrings("copied", retry.object.get("item").?.object.get("path").?.string);
    try testing.expectEqual(StatKind.missing, tr.exists("gcodes/copied/real"));
    const copied_file = try std.Io.Dir.path.join(a, &.{ tr.roots[0].path, "copied/file.gcode" });
    try testing.expectEqualStrings("G1\n", try Dir.cwd().readFileAlloc(tr.io, copied_file, a, .limited(32)));
}

test "handleCopy/Move: destination directory receives the source inside it" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tr = try TestRoots.init(a);
    defer tr.deinit();
    try tr.writeFile("gcodes/orig.gcode", "G28\n");
    // Create gcodes/sub as a directory by placing a file under it.
    try tr.writeFile("gcodes/sub/keep.txt", "x");
    var c = tr.ctx();

    // Copy onto the directory → lands at gcodes/sub/orig.gcode.
    const rc = try handleCopy(@ptrCast(&c), try objParams(a, "{\"source\":\"gcodes/orig.gcode\",\"dest\":\"gcodes/sub\"}"), a);
    try testing.expectEqualStrings("create_file", rc.object.get("action").?.string);
    try testing.expectEqual(StatKind.file, tr.exists("gcodes/sub/orig.gcode"));
    try testing.expectEqual(StatKind.file, tr.exists("gcodes/orig.gcode")); // copy left source

    try tr.tmp.dir.deleteFile(tr.io, "gcodes/sub/orig.gcode");
    // Move onto the directory → lands at gcodes/sub/orig.gcode, source gone.
    const rm = try handleMove(@ptrCast(&c), try objParams(a, "{\"source\":\"gcodes/orig.gcode\",\"dest\":\"gcodes/sub\"}"), a);
    try testing.expectEqualStrings("move_file", rm.object.get("action").?.string);
    try testing.expectEqual(StatKind.missing, tr.exists("gcodes/orig.gcode"));
    try testing.expectEqual(StatKind.file, tr.exists("gcodes/sub/orig.gcode"));
}

test "handleMove: keyed retry of a directory move finds the renamed directory" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tr = try TestRoots.init(a);
    defer tr.deinit();
    try tr.writeFile("gcodes/old/file.gcode", "G1\n");
    var c = tr.ctx();
    defer c.deinit();
    const request = try objParams(a, "{\"source\":\"gcodes/old\",\"dest\":\"gcodes/new\",\"_idempotency_key\":\"mvd\"}");
    for (0..2) |_| {
        const moved = try handleMove(@ptrCast(&c), request, a);
        try testing.expectEqualStrings("move_dir", moved.object.get("action").?.string);
        try testing.expectEqualStrings("new", moved.object.get("item").?.object.get("path").?.string);
    }
    try testing.expectEqual(StatKind.file, tr.exists("gcodes/new/file.gcode"));
}

test "handleCopy/Move: an occupied destination is refused like shutil" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tr = try TestRoots.init(a);
    defer tr.deinit();
    try tr.writeFile("gcodes/a.gcode", "new\n");
    try tr.writeFile("gcodes/sub/a.gcode", "keep\n");
    try tr.writeFile("gcodes/tree/b.gcode", "G1\n");
    var c = tr.ctx();
    defer c.deinit();
    // Moving into a directory does not overwrite the file it already holds.
    try testing.expectError(error.FileExists, handleMove(@ptrCast(&c), try objParams(a, "{\"source\":\"gcodes/a.gcode\",\"dest\":\"gcodes/sub\"}"), a));
    try testing.expectEqualStrings("keep\n", try tr.tmp.dir.readFileAlloc(tr.io, "gcodes/sub/a.gcode", a, .limited(32)));
    try testing.expectEqual(StatKind.file, tr.exists("gcodes/a.gcode"));
    // Copying a directory neither merges into nor nests in an existing one.
    try testing.expectError(error.FileExists, handleCopy(@ptrCast(&c), try objParams(a, "{\"source\":\"gcodes/tree\",\"dest\":\"gcodes/sub\"}"), a));
    try testing.expectError(error.FileExists, handleCopy(@ptrCast(&c), try objParams(a, "{\"source\":\"gcodes/tree\",\"dest\":\"gcodes/a.gcode\"}"), a));
    try testing.expectEqual(StatKind.missing, tr.exists("gcodes/sub/tree"));
    // Naming the file itself still overwrites it.
    _ = try handleMove(@ptrCast(&c), try objParams(a, "{\"source\":\"gcodes/a.gcode\",\"dest\":\"gcodes/sub/a.gcode\"}"), a);
    try testing.expectEqualStrings("new\n", try tr.tmp.dir.readFileAlloc(tr.io, "gcodes/sub/a.gcode", a, .limited(32)));
}

test "handleMove: a move between filesystems copies, then removes the source" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tr = try TestRoots.init(a);
    defer tr.deinit();
    try tr.writeFile("gcodes/a.gcode", "G28\n");
    try tr.writeFile("gcodes/tree/sub/b.gcode", "G1\n");
    try tr.writeFile("gcodes/looped/c.gcode", "G2\n");
    try tr.tmp.dir.symLink(tr.io, ".", "gcodes/looped/self", .{});
    var c = tr.ctx();
    defer c.deinit();
    var vtable = testing.io.vtable.*;
    vtable.dirRename = struct {
        fn rename(userdata: ?*anyopaque, old_dir: Dir, old_name: []const u8, new_dir: Dir, new_name: []const u8) Dir.RenameError!void {
            for ([_][]const u8{ "a.gcode", "tree", "looped" }) |name| if (std.mem.eql(u8, old_name, name)) return error.CrossDevice;
            return testing.io.vtable.dirRename(userdata, old_dir, old_name, new_dir, new_name);
        }
    }.rename;
    c.io = .{ .userdata = testing.io.userdata, .vtable = &vtable };
    const file = try handleMove(@ptrCast(&c), try objParams(a, "{\"source\":\"gcodes/a.gcode\",\"dest\":\"config/a.gcode\"}"), a);
    try testing.expectEqualStrings("move_file", file.object.get("action").?.string);
    try testing.expectEqualStrings("G28\n", try tr.tmp.dir.readFileAlloc(tr.io, "config/a.gcode", a, .limited(32)));
    try testing.expectEqual(StatKind.missing, tr.exists("gcodes/a.gcode"));
    const tree = try handleMove(@ptrCast(&c), try objParams(a, "{\"source\":\"gcodes/tree\",\"dest\":\"config/tree\"}"), a);
    try testing.expectEqualStrings("move_dir", tree.object.get("action").?.string);
    try testing.expectEqualStrings("G1\n", try tr.tmp.dir.readFileAlloc(tr.io, "config/tree/sub/b.gcode", a, .limited(32)));
    try testing.expectEqual(StatKind.missing, tr.exists("gcodes/tree"));
    // A copy that cannot finish keeps the source and leaves no partial target.
    try testing.expectError(error.InvalidParams, handleMove(@ptrCast(&c), try objParams(a, "{\"source\":\"gcodes/looped\",\"dest\":\"config/looped\"}"), a));
    try testing.expectEqual(StatKind.file, tr.exists("gcodes/looped/c.gcode"));
    try testing.expectEqual(StatKind.missing, tr.exists("config/looped"));
}

test "handleMove: a source that cannot be removed leaves the whole copy" {
    const Fault = struct {
        var after: usize = undefined;
        var injected: ?Dir.DeleteFileError = undefined;

        fn rename(userdata: ?*anyopaque, old_dir: Dir, old_name: []const u8, new_dir: Dir, new_name: []const u8) Dir.RenameError!void {
            for ([_][]const u8{ "tree", "single.gcode" }) |name| if (std.mem.eql(u8, old_name, name)) return error.CrossDevice;
            return testing.io.vtable.dirRename(userdata, old_dir, old_name, new_dir, new_name);
        }

        /// Fails once after `after` deletions, as a cancellation does.
        fn deleteFile(userdata: ?*anyopaque, dir: Dir, name: []const u8) Dir.DeleteFileError!void {
            if (after == 0) if (injected) |err| {
                injected = null;
                return err;
            };
            try testing.io.vtable.dirDeleteFile(userdata, dir, name);
            after -|= 1;
        }
    };
    var vtable = testing.io.vtable.*;
    vtable.dirRename = Fault.rename;
    vtable.dirDeleteFile = Fault.deleteFile;
    for ([_]struct { Dir.DeleteFileError, anyerror }{ .{ error.AccessDenied, error.SourceNotRemoved }, .{ error.Canceled, error.Canceled } }) |case| {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var tr = try TestRoots.init(a);
        defer tr.deinit();
        const names = [_][]const u8{ "a.gcode", "b.gcode", "sub/c.gcode", "sub/d.gcode" };
        for (names) |name| try tr.writeFile(try std.Io.Dir.path.join(a, &.{ "gcodes/tree", name }), name);
        try tr.writeFile("gcodes/single.gcode", "G28\n");
        var c = tr.ctx();
        defer c.deinit();
        c.io = .{ .userdata = testing.io.userdata, .vtable = &vtable };

        Fault.after = 2;
        Fault.injected = case[0];
        try testing.expectError(case[1], handleMove(@ptrCast(&c), try objParams(a, "{\"source\":\"gcodes/tree\",\"dest\":\"config/tree\"}"), a));
        try testing.expectEqual(null, Fault.injected);
        var left: usize = 0;
        for (names) |name| {
            if (tr.exists(try std.Io.Dir.path.join(a, &.{ "gcodes/tree", name })) == .file) left += 1;
            try testing.expectEqualStrings(name, try tr.tmp.dir.readFileAlloc(tr.io, try std.Io.Dir.path.join(a, &.{ "config/tree", name }), a, .limited(32)));
        }
        try testing.expectEqual(names.len - 2, left);

        Fault.after = 0;
        Fault.injected = case[0];
        try testing.expectError(case[1], handleMove(@ptrCast(&c), try objParams(a, "{\"source\":\"gcodes/single.gcode\",\"dest\":\"config/single.gcode\"}"), a));
        try testing.expectEqualStrings("G28\n", try tr.tmp.dir.readFileAlloc(tr.io, "config/single.gcode", a, .limited(32)));
        try testing.expectEqual(StatKind.file, tr.exists("gcodes/single.gcode"));
    }
}

test "handleCopy: source == destination is rejected (no self-truncation)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tr = try TestRoots.init(a);
    defer tr.deinit();
    const contents = "G28\nG1 X10\n";
    try tr.writeFile("gcodes/a.gcode", contents);
    var c = tr.ctx();

    // Both forms resolve dst == src; a copy must NOT open-then-truncate the file.
    try testing.expectError(error.InvalidParams, handleCopy(@ptrCast(&c), try objParams(a, "{\"source\":\"gcodes/a.gcode\",\"dest\":\"gcodes/a.gcode\"}"), a));
    try testing.expectError(error.InvalidParams, handleCopy(@ptrCast(&c), try objParams(a, "{\"source\":\"gcodes/a.gcode\",\"dest\":\"gcodes\"}"), a));
    // The source file is untouched (still its original size, not truncated to 0).
    const file = try Dir.cwd().openFile(tr.io, try std.Io.Dir.path.join(a, &.{ tr.roots[0].path, "a.gcode" }), .{});
    defer file.close(tr.io);
    const md = try buildMetadata(tr.io, testing.allocator, a, file, try file.stat(tr.io), .{ .root = tr.roots[0], .rel = "a.gcode", .abs = "" });
    try testing.expectEqual(@as(i64, @intCast(contents.len)), md.object.get("size").?.integer);
}

test "handleCopy: read-only destination root → Forbidden" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tr = try TestRoots.init(a);
    defer tr.deinit();
    try tr.writeFile("gcodes/src.gcode", "G28\n");
    var c = tr.ctx();
    try testing.expectError(error.Forbidden, handleCopy(@ptrCast(&c), try objParams(a, "{\"source\":\"gcodes/src.gcode\",\"dest\":\"logs/x.gcode\"}"), a));
}

test "handleDeleteFile: deletes and emits delete_file" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tr = try TestRoots.init(a);
    defer tr.deinit();
    try tr.writeFile("gcodes/del.gcode", "G28\n");
    var c = tr.ctx();

    const result = try handleDeleteFile(@ptrCast(&c), try objParams(a, "{\"path\":\"gcodes/del.gcode\"}"), a);
    try testing.expectEqualStrings("delete_file", result.object.get("action").?.string);
    try testing.expectEqual(StatKind.missing, tr.exists("gcodes/del.gcode"));
}

test "file changes refuse the gcode loaded by an active print" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tr = try TestRoots.init(a);
    defer tr.deinit();
    try tr.writeFile("gcodes/sub/print.gcode", "G28\n");
    try tr.writeFile("gcodes/other.gcode", "G1\n");
    try tr.writeFile("config/print.gcode", "G1\n");
    var js = job_state_component.JobStateCtx.init(testing.allocator);
    defer js.deinit();
    var c = tr.ctx();
    c.job_state = &js;
    var ps: std.json.ObjectMap = .empty;
    try ps.put(a, "state", .{ .string = "printing" });
    try ps.put(a, "filename", .{ .string = "sub/print.gcode" });
    js.statusUpdate(.{ .object = ps });

    const refused = .{
        .{ handleDeleteFile, "{\"path\":\"gcodes/sub/print.gcode\"}" },
        .{ handleDeleteDirectory, "{\"path\":\"gcodes/sub\",\"force\":true}" },
        .{ handleDeleteDirectory, "{\"path\":\"gcodes/sub\"}" },
        .{ handleMove, "{\"source\":\"gcodes/sub/print.gcode\",\"dest\":\"gcodes/moved.gcode\"}" },
        .{ handleMove, "{\"source\":\"gcodes/sub\",\"dest\":\"gcodes/moved\"}" },
        .{ handleCopy, "{\"source\":\"gcodes/other.gcode\",\"dest\":\"gcodes/sub/print.gcode\"}" },
        .{ handleCopy, "{\"source\":\"gcodes/other.gcode\",\"dest\":\"gcodes/sub\"}" },
    };
    inline for (refused) |case| try testing.expectError(error.FileInUse, case[0](@ptrCast(&c), try objParams(a, case[1]), a));
    try testing.expectEqual(StatKind.file, tr.exists("gcodes/sub/print.gcode"));
    try testing.expectEqual(StatKind.missing, tr.exists("gcodes/sub/other.gcode"));
    // Other roots and other files stay writable.
    _ = try handleDeleteFile(@ptrCast(&c), try objParams(a, "{\"path\":\"config/print.gcode\"}"), a);
    _ = try handleCopy(@ptrCast(&c), try objParams(a, "{\"source\":\"gcodes/other.gcode\",\"dest\":\"gcodes/copy.gcode\"}"), a);

    ps.getPtr("state").?.* = .{ .string = "complete" };
    js.statusUpdate(.{ .object = ps });
    _ = try handleDeleteFile(@ptrCast(&c), try objParams(a, "{\"path\":\"gcodes/sub/print.gcode\"}"), a);
}

test "fuzz checkInUse: only an active print blocks its file and parent directories" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *testing.Smith) !void {
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            var js = job_state_component.JobStateCtx.init(testing.allocator);
            defer js.deinit();
            const roots = [_]Root{.{ .name = "gcodes", .path = "/srv/gcodes", .full_access = true }};
            const ready = smith.value(bool);
            var info: ServerInfo = .{ .klippy_state = if (ready) "ready" else "shutdown" };
            const c: FileCtx = .{ .gpa = testing.allocator, .roots = &roots, .bus = null, .job_state = &js, .server_info = &info };
            const alphabet = "ab/";
            var lbuf: [6]u8 = undefined;
            var rbuf: [6]u8 = undefined;
            for (&lbuf) |*ch| ch.* = alphabet[smith.value(u8) % alphabet.len];
            for (&rbuf) |*ch| ch.* = alphabet[smith.value(u8) % alphabet.len];
            const loaded = lbuf[0 .. smith.value(u8) % (lbuf.len + 1)];
            const rel = rbuf[0 .. smith.value(u8) % (rbuf.len + 1)];
            const states = [_][]const u8{ "printing", "paused", "standby", "complete" };
            const state = states[smith.value(u8) % states.len];
            var ps: std.json.ObjectMap = .empty;
            try ps.put(a, "state", .{ .string = state });
            try ps.put(a, "filename", .{ .string = loaded });
            js.statusUpdate(.{ .object = ps });
            const is_dir = smith.value(bool);
            const blocked = if (c.checkInUse(.{ .root = roots[0], .rel = rel, .abs = "" }, is_dir)) |_| false else |_| true;
            const name = std.mem.trimStart(u8, loaded, "/");
            if (!ready or !js.isActive() or loaded.len == 0) return testing.expect(!blocked);
            if (!is_dir) return testing.expectEqual(std.mem.eql(u8, name, rel), blocked);
            if (blocked and rel.len > 0) try testing.expect(std.mem.startsWith(u8, name, rel));
            if (rel.len == 0) try testing.expect(blocked) else if (std.mem.eql(u8, name, rel)) try testing.expect(!blocked);
        }
    }.run, .{});
}

test "handleDeleteFile: missing file → NotFound" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tr = try TestRoots.init(a);
    defer tr.deinit();
    var c = tr.ctx();
    try testing.expectError(error.NotFound, handleDeleteFile(@ptrCast(&c), try objParams(a, "{\"path\":\"gcodes/nope.gcode\"}"), a));
}

test "checkInUse: concurrent off-Core reads never borrow a recycled snapshot" {
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var js = job_state_component.JobStateCtx.init(std.heap.smp_allocator);
    defer js.deinit();
    js.io = io;
    const roots = [_]Root{.{ .name = "gcodes", .path = "/srv/gcodes", .full_access = true }};
    var info: ServerInfo = .{ .klippy_state = "ready", .io = io };
    const c: FileCtx = .{ .gpa = std.heap.smp_allocator, .roots = &roots, .bus = null, .io = io, .job_state = &js, .server_info = &info };
    const Writer = struct {
        js: *job_state_component.JobStateCtx,
        stop: *std.atomic.Value(bool),
        fn run(self: *@This()) void {
            var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
            defer arena.deinit();
            const a = arena.allocator();
            var flip = false;
            while (!self.stop.load(.acquire)) {
                flip = !flip;
                var ps: std.json.ObjectMap = .empty;
                ps.put(a, "state", .{ .string = "printing" }) catch return;
                ps.put(a, "filename", .{ .string = if (flip) "aaa.gcode" else "/bbb.gcode" }) catch return;
                self.js.statusUpdate(.{ .object = ps });
                _ = arena.reset(.retain_capacity);
            }
        }
    };
    var stop = std.atomic.Value(bool).init(false);
    var writer_ctx = Writer{ .js = &js, .stop = &stop };
    var fut = try io.concurrent(Writer.run, .{&writer_ctx});
    defer fut.cancel(io);
    const target = Resolved{ .root = roots[0], .rel = "aaa.gcode", .abs = "" };
    var i: usize = 0;
    while (i < 20000) : (i += 1) {
        // Result may be blocked or allowed depending on the winning writer
        // tick; the invariant is no torn read, crash, or garbage compare.
        _ = c.checkInUse(target, false) catch |err| try testing.expectEqual(error.FileInUse, err);
    }
    stop.store(true, .release);
}

test "handleMetadata: stat-based record shape" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tr = try TestRoots.init(a);
    defer tr.deinit();
    try tr.writeFile("gcodes/m.gcode", "G28\nG1 X0\n");
    var c = tr.ctx();

    const result = try handleMetadata(@ptrCast(&c), try objParams(a, "{\"filename\":\"m.gcode\"}"), a);
    const o = result.object;
    try testing.expectEqualStrings("m.gcode", o.get("filename").?.string);
    try testing.expectEqual(@as(i64, 10), o.get("size").?.integer); // "G28\nG1 X0\n"
    try testing.expect(o.get("modified").?.float > 0);
    // stableUuid is deterministic from rel ("m.gcode"): pinning the exact
    // value catches a seed/hash change that `!= null` would wave through.
    try testing.expectEqualStrings("29739c9d-746c-0146-9e2a-c1d46fc4ec18", o.get("uuid").?.string);
    try testing.expect(o.get("thumbnails") == null);
    try testing.expect(o.get("print_start_time").? == .null);
    try testing.expect(o.get("job_id").? == .null);
}

test "handleMetadata: cache hit returns same record; file change invalidates" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tr = try TestRoots.init(a);
    defer tr.deinit();
    try tr.writeFile("gcodes/c.gcode", "G28\n");
    var c = tr.ctx();
    defer c.deinit();

    const p = try objParams(a, "{\"filename\":\"c.gcode\"}");
    const r1 = try handleMetadata(@ptrCast(&c), p, a);
    const size1 = r1.object.get("size").?.integer;
    try testing.expectEqual(@as(usize, 1), c.metadata_cache.count()); // populated

    // Second call hits the cache and yields the same size.
    const r2 = try handleMetadata(@ptrCast(&c), p, a);
    try testing.expectEqual(size1, r2.object.get("size").?.integer);

    // Rewriting the file changes its size → the (size,mtime) stamp no longer
    // matches, so the cache must rebuild and report the new size.
    try tr.writeFile("gcodes/c.gcode", "G28\nG1 X10\nG1 Y10\nG1 Z5\n");
    const r3 = try handleMetadata(@ptrCast(&c), p, a);
    try testing.expect(r3.object.get("size").?.integer != size1);
}

test "handleMetadata: names the last job that printed this version of the file" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tr = try TestRoots.init(a);
    defer tr.deinit();
    try tr.writeFile("gcodes/c.gcode", "; generated by PrusaSlicer 2.7.4 on 2026-10-20\nG28\n; layer_height = 1\n");
    // Whole numbers in a cached record must come back as the floats they were.
    try tr.tmp.dir.setTimestamps(tr.io, "gcodes/c.gcode", .{ .modify_timestamp = .{ .new = .{ .nanoseconds = 1_700_000_000 * std.time.ns_per_s } } });
    var c = tr.ctx();
    defer c.deinit();
    var mem = @import("../testutil/mem_store.zig").MemStore.init(a);
    defer mem.deinit();
    const history: HistoryCtx = .{ .clock_io = testing.io, .store = mem.dataStore(), .bus = undefined, .io = null };
    c.history = &history;

    const params = try objParams(a, "{\"filename\":\"c.gcode\"}");
    const unprinted = (try handleMetadata(@ptrCast(&c), params, a)).object;
    try testing.expect(unprinted.get("job_id").? == .null);
    const modified = unprinted.get("modified").?.float;
    for ([_]f64{ modified, modified - 1 }) |printed| {
        const record = try objParams(a, try a.print("{{\"modified\":{d},\"print_start_time\":12.5,\"job_id\":\"00000A\"}}", .{printed}));
        try mem.dataStore().insertItem(a, "gcode_metadata", "c.gcode", record);
        const metadata = (try handleMetadata(@ptrCast(&c), params, a)).object;
        if (printed == modified) {
            try testing.expectEqual(@as(f64, 12.5), metadata.get("print_start_time").?.float);
            try testing.expectEqualStrings("00000A", metadata.get("job_id").?.string);
        } else try testing.expect(metadata.get("job_id").? == .null);
        try testing.expectEqual(@as(f64, 1), metadata.get("layer_height").?.float);
    }
}

test "a directory listing reads the stored metadata records once and keeps only the last jobs" {
    const FileStore = @import("../store/file_store.zig").FileStore;
    const SqliteStore = @import("../store/sqlite_store.zig").SqliteStore;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tr = try TestRoots.init(a);
    defer tr.deinit();
    var files = try FileStore.open(tr.io, try std.Io.Dir.path.join(a, &.{ tr.base_path, "db" }));
    defer files.deinit();
    var sqlite = try SqliteStore.open(tr.io, ":memory:");
    defer sqlite.deinit();
    var ctx = tr.ctx();
    defer ctx.deinit();
    const count = 100;
    var records: std.json.ObjectMap = .empty;
    for (0..count) |i| {
        const name = try a.print("m{d:0>3}.gcode", .{i});
        try tr.writeFile(try a.print("gcodes/{s}", .{name}), "; generated by PrusaSlicer 2.7.4 on 2026-10-20 at 12:00:00 UTC\nG28\n; layer_height = 0.2\n");
        var record = (try handleMetadata(@ptrCast(&ctx), try objParams(a, try a.print("{{\"filename\":\"{s}\"}}", .{name})), a)).object;
        try record.put(a, "print_start_time", .{ .float = @floatFromInt(i) });
        try record.put(a, "job_id", .{ .string = try a.print("{X:0>6}", .{i}) });
        if (i > 0) try records.put(a, name, .{ .object = record });
    }
    for ([_]@import("../store/datastore.zig").DataStore{ files.dataStore(), sqlite.dataStore() }) |store| {
        try store.insertItems(a, "gcode_metadata", records);
        var scratch = testing.FailingAllocator.init(testing.allocator, .{});
        const history: HistoryCtx = .{ .clock_io = testing.io, .store = store, .bus = undefined, .io = null, .gpa = scratch.allocator() };
        ctx.history = &history;
        var kept = testing.FailingAllocator.init(testing.allocator, .{});
        var response = std.heap.ArenaAllocator.init(kept.allocator());
        defer response.deinit();
        const output = try handleGetDirectory(@ptrCast(&ctx), try objParams(a, "{\"path\":\"gcodes\",\"extended\":true}"), response.allocator());
        const listed = output.object.get("files").?.array.items;
        try testing.expectEqual(count, listed.len);
        try testing.expect(listed[0].object.get("job_id").? == .null);
        for (listed[1..], 1..) |file, i| {
            try testing.expectEqualStrings(try a.print("{X:0>6}", .{i}), file.object.get("job_id").?.string);
            try testing.expectEqual(@as(f64, @floatFromInt(i)), file.object.get("print_start_time").?.float);
        }
        try testing.expect(kept.allocated_bytes <= 4 * 1024 * 1024);
        try testing.expect(scratch.allocated_bytes <= 4 * 1024 * 1024);
    }
}

test "stored metadata records follow moved files and go with deleted ones" {
    const FileStore = @import("../store/file_store.zig").FileStore;
    const SqliteStore = @import("../store/sqlite_store.zig").SqliteStore;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]bool{ false, true }) |file_backend| {
        var tr = try TestRoots.init(a);
        defer tr.deinit();
        var files = try FileStore.open(tr.io, try std.Io.Dir.path.join(a, &.{ tr.base_path, "db" }));
        defer files.deinit();
        var sqlite = try SqliteStore.open(tr.io, ":memory:");
        defer sqlite.deinit();
        const store = if (file_backend) files.dataStore() else sqlite.dataStore();
        const history: HistoryCtx = .{ .clock_io = testing.io, .store = store, .bus = undefined, .io = null, .gpa = testing.allocator };
        var core: @import("../server/core.zig").Core = .{};
        var conns = @import("../server/connections.zig").Connections.init(testing.allocator, &core);
        defer conns.deinit(tr.io);
        var bus = NotifyBus.init(&core, &conns);
        var ctx = tr.ctx();
        defer ctx.deinit();
        ctx.history = &history;
        ctx.bus = &bus;
        core.lock(tr.io);
        defer core.unlock(tr.io);
        var records: std.json.ObjectMap = .empty;
        for ([_][]const u8{ "a.gcode", "b.gcode", "c.gcode", "d/e.gcode", "d/f/g.gcode", "d2/h.gcode", "i.gcode", "j.gcode" }) |name| {
            try tr.writeFile(try a.print("gcodes/{s}", .{name}), name);
            const modified = ctx.fileModified("gcodes", name).?;
            try records.put(a, name, try objParams(a, try a.print("{{\"modified\":{d},\"print_start_time\":1.5,\"job_id\":\"{s}\"}}", .{ modified, name })));
        }
        try store.insertItems(a, "gcode_metadata", records);

        _ = try handleMove(@ptrCast(&ctx), try objParams(a, "{\"source\":\"gcodes/a.gcode\",\"dest\":\"gcodes/k.gcode\"}"), a);
        _ = try handleMove(@ptrCast(&ctx), try objParams(a, "{\"source\":\"gcodes/d\",\"dest\":\"gcodes/d2\"}"), a);
        _ = try handleMove(@ptrCast(&ctx), try objParams(a, "{\"source\":\"gcodes/b.gcode\",\"dest\":\"config\"}"), a);
        _ = try deleteFileImpl(&ctx, a, "gcodes/c.gcode");
        try testing.expectEqualStrings("a.gcode", (try history.fileJob(a, "k.gcode", ctx.fileModified("gcodes", "k.gcode").?)).?.job_id);
        // The observer reports the same moves later, and changes made by others.
        const gcodes = tr.roots[0];
        try ctx.notifyObservedLocked("move_file", gcodes, "k.gcode", .{ .root = gcodes, .rel = "a.gcode" });
        try ctx.notifyObservedLocked("move_dir", gcodes, "d2/d", .{ .root = gcodes, .rel = "d" });
        // This path exists again.
        try ctx.notifyObservedLocked("delete_file", gcodes, "i.gcode", null);
        try tr.tmp.dir.deleteFile(tr.io, "gcodes/j.gcode");
        try ctx.notifyObservedLocked("delete_file", gcodes, "j.gcode", null);
        const kept = (try store.getNamespace(a, "gcode_metadata")).object;
        try testing.expectEqual(5, kept.count());
        for ([_][2][]const u8{ .{ "k.gcode", "a.gcode" }, .{ "d2/d/e.gcode", "d/e.gcode" }, .{ "d2/d/f/g.gcode", "d/f/g.gcode" }, .{ "d2/h.gcode", "d2/h.gcode" }, .{ "i.gcode", "i.gcode" } }) |pair|
            try testing.expectEqualStrings(pair[1], kept.get(pair[0]).?.object.get("job_id").?.string);

        _ = try handleDeleteDirectory(@ptrCast(&ctx), try objParams(a, "{\"path\":\"gcodes/d2\",\"force\":true}"), a);
        try testing.expectEqual(2, (try store.getNamespace(a, "gcode_metadata")).object.count());
    }
}

test "stored metadata records of files that a move could not remove stay" {
    const SqliteStore = @import("../store/sqlite_store.zig").SqliteStore;
    const Fault = struct {
        var after: usize = undefined;

        fn rename(userdata: ?*anyopaque, old_dir: Dir, old_name: []const u8, new_dir: Dir, new_name: []const u8) Dir.RenameError!void {
            if (std.mem.eql(u8, old_name, "tree")) return error.CrossDevice;
            return testing.io.vtable.dirRename(userdata, old_dir, old_name, new_dir, new_name);
        }

        fn deleteFile(userdata: ?*anyopaque, dir: Dir, name: []const u8) Dir.DeleteFileError!void {
            if (after == 0) return error.AccessDenied;
            try testing.io.vtable.dirDeleteFile(userdata, dir, name);
            after -= 1;
        }
    };
    var vtable = testing.io.vtable.*;
    vtable.dirRename = Fault.rename;
    vtable.dirDeleteFile = Fault.deleteFile;
    const names = [_][]const u8{ "a.gcode", "b.gcode", "sub/c.gcode", "sub/d.gcode" };
    for (0..names.len + 1) |removed| {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var tr = try TestRoots.init(a);
        defer tr.deinit();
        var sqlite = try SqliteStore.open(tr.io, ":memory:");
        defer sqlite.deinit();
        const store = sqlite.dataStore();
        const history: HistoryCtx = .{ .clock_io = testing.io, .store = store, .bus = undefined, .io = null, .gpa = testing.allocator };
        var ctx = tr.ctx();
        defer ctx.deinit();
        ctx.io = .{ .userdata = testing.io.userdata, .vtable = &vtable };
        ctx.history = &history;
        var records: std.json.ObjectMap = .empty;
        for (names) |name| {
            try tr.writeFile(try a.print("gcodes/tree/{s}", .{name}), name);
            try records.put(a, try a.print("tree/{s}", .{name}), .{ .string = name });
        }
        try store.insertItems(a, "gcode_metadata", records);

        Fault.after = removed;
        const result = handleMove(@ptrCast(&ctx), try objParams(a, "{\"source\":\"gcodes/tree\",\"dest\":\"gcodes/new\"}"), a);
        if (removed < names.len) try testing.expectError(error.SourceNotRemoved, result) else _ = try result;
        const stored = (try store.getNamespace(a, "gcode_metadata")).object;
        try testing.expectEqual(names.len, stored.count());
        var left: usize = 0;
        for (names) |name| {
            const kept = tr.exists(try a.print("gcodes/tree/{s}", .{name})) == .file;
            if (kept) left += 1;
            const key = try a.print("{s}/{s}", .{ if (kept) "tree" else "new", name });
            try testing.expectEqualStrings(name, stored.get(key).?.string);
        }
        try testing.expectEqual(names.len - removed, left);
    }
}

test "extended directory metadata releases per-file parsing buffers" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tr = try TestRoots.init(a);
    defer tr.deinit();
    const header = "; generated by PrusaSlicer 2.7.4 on 2026-10-20 at 12:00:00 UTC\n; thumbnail begin 1x1 4\n; QUJD\n; thumbnail end\n";
    const footer = "; estimated printing time (normal mode) = 5s\n; layer_height = 0.2\n";
    const body = try a.alloc(u8, 2 * metadata_window_bytes + 64);
    @memset(body, '\n');
    @memcpy(body[0..header.len], header);
    @memcpy(body[body.len - footer.len ..], footer);
    var memory = testing.FailingAllocator.init(testing.allocator, .{});
    var peak_retained: usize = 0;
    const retained_limit = 128 * 1024;
    {
        var ctx = tr.ctx();
        ctx.gpa = memory.allocator();
        defer ctx.deinit();
        var written: usize = 0;
        for ([_]usize{ 1, 8 }) |count| {
            while (written < count) : (written += 1) try tr.writeFile(try a.print("gcodes/m{d}.gcode", .{written}), body);
            var response = std.heap.ArenaAllocator.init(memory.allocator());
            defer response.deinit();
            const output = try handleGetDirectory(@ptrCast(&ctx), try objParams(response.allocator(), "{\"path\":\"gcodes\",\"extended\":true}"), response.allocator());
            const files = output.object.get("files").?.array.items;
            try testing.expectEqual(count, files.len);
            for (files) |file| {
                try testing.expectEqualStrings("PrusaSlicer", file.object.get("slicer").?.string);
                try testing.expectEqualStrings("2.7.4", file.object.get("slicer_version").?.string);
                try testing.expectEqual(@as(f64, 5), try std.json.innerParseFromValue(f64, a, file.object.get("estimated_time").?, .{}));
                const thumbnail = file.object.get("thumbnails").?.array.items[0].object;
                try testing.expect(std.mem.endsWith(u8, thumbnail.get("relative_path").?.string, "-1x1.png"));
                try testing.expectEqual(@as(i64, 3), thumbnail.get("size").?.integer);
            }
            const live = memory.allocated_bytes - memory.freed_bytes;
            peak_retained = @max(peak_retained, live);
        }
    }
    try testing.expectEqual(memory.allocated_bytes, memory.freed_bytes);
    try testing.expect(peak_retained <= retained_limit);
}

test "metadata releases parsing buffers when copying its response fails" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tr = try TestRoots.init(a);
    defer tr.deinit();
    try tr.writeFile("gcodes/m.gcode", "; generated by PrusaSlicer 2.7.4 on 2026-10-20\nG28\n");
    const file = try tr.tmp.dir.openFile(tr.io, "gcodes/m.gcode", .{});
    defer file.close(tr.io);
    var scratch_memory = testing.FailingAllocator.init(testing.allocator, .{});
    var failed_response = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 0 });
    var response = std.heap.ArenaAllocator.init(failed_response.allocator());
    defer response.deinit();
    try testing.expectError(error.OutOfMemory, buildMetadata(tr.io, scratch_memory.allocator(), response.allocator(), file, try file.stat(tr.io), .{ .root = tr.roots[0], .rel = "m.gcode", .abs = "" }));
    try testing.expect(scratch_memory.allocated_bytes > 0);
    try testing.expectEqual(scratch_memory.allocated_bytes, scratch_memory.freed_bytes);
}

test "fuzz metadata snapshots: parsed strings survive scratch teardown" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *testing.Smith) !void {
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            var tr = try TestRoots.init(a);
            defer tr.deinit();
            var ctx = tr.ctx();
            ctx.gpa = testing.allocator;
            defer ctx.deinit();
            var version_buf: [32]u8 = undefined;
            const version = try std.mem.print(&version_buf, "{d}.{d}.{d}", .{ smith.value(u8), smith.value(u8), smith.value(u8) });
            var tail: [256]u8 = undefined;
            smith.bytesWithHash(&tail, 0);
            const body = try a.print("; generated by PrusaSlicer {s} on 2026-10-20\n; thumbnail begin 1x1 4\n; QUJD\n; thumbnail end\n{s}", .{ version, tail[0..smith.value(u8)] });
            try tr.writeFile("gcodes/m.gcode", body);
            const value = try handleMetascan(@ptrCast(&ctx), try objParams(a, "{\"filename\":\"m.gcode\"}"), a);
            try testing.expectEqualStrings(version, value.object.get("slicer_version").?.string);
            try testing.expectEqualStrings(".thumbs/m-1x1.png", value.object.get("thumbnails").?.array.items[0].object.get("relative_path").?.string);
        }
    }.run, .{});
}

test "handleMetadata: thumbnail-heavy records keep the cache under its byte cap" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tr = try TestRoots.init(a);
    defer tr.deinit();
    var c = tr.ctx();
    defer c.deinit();
    const thumb_len = 200 * 1024;
    const body = try a.alloc(u8, thumb_len);
    @memset(body, 'A');
    const gcode = try a.print("; thumbnail begin 1x1 {d}\n; {s}\n; thumbnail end\n", .{ thumb_len, body });
    const names = [_][]const u8{ "t0.gcode", "t1.gcode", "t2.gcode", "t3.gcode" };
    for (names) |name| try tr.writeFile(try a.print("gcodes/{s}", .{name}), gcode);
    for (names) |name| {
        const params = try objParams(a, try a.print("{{\"filename\":\"{s}\"}}", .{name}));
        for (0..2) |_| {
            const md = try handleMetadata(@ptrCast(&c), params, a);
            try testing.expectEqual(@as(i64, thumb_len / 4 * 3), md.object.get("thumbnails").?.array.items[0].object.get("size").?.integer);
        }
        try testing.expect(c.metadata_cache_bytes <= metadata_cache_max_bytes);
        var sum: usize = 0;
        var it = c.metadata_cache.valueIterator();
        while (it.next()) |e| sum += e.json.len;
        try testing.expectEqual(sum, c.metadata_cache_bytes);
    }
    try testing.expectEqual(names.len, c.metadata_cache.count());
}

test "fuzz knownMetadata: answers only for cached gcode files" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *testing.Smith) !void {
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            const roots = [_]Root{.{ .name = "gcodes", .path = "/r", .full_access = true }};
            var c: FileCtx = .{ .gpa = testing.allocator, .roots = &roots, .bus = null };
            defer c.deinit();
            var record: std.json.ObjectMap = .empty;
            try record.put(a, "estimated_time", .{ .float = 90 });
            c.cacheMetadata("/r/a.gcode", 1, 1, .{ .object = record });
            // The answer needs neither an io nor the file.
            try testing.expectEqual(@as(f64, 90), c.knownMetadata(a, "a.gcode").?.object.get("estimated_time").?.float);
            var bytes: [24]u8 = undefined;
            smith.bytesWithHash(&bytes, 0);
            const name = try a.print("{s}{s}", .{ bytes[0..smith.valueRangeAtMostWithHash(u8, 0, bytes.len, 1)], if (smith.value(bool)) "/../a.gcode" else ".gcode" });
            if (c.knownMetadata(a, name) != null) try testing.expectEqualStrings("a.gcode", (try resolveGcode(&c, a, name)).rel);
        }
    }.run, .{});
}

test "cacheMetadata: capacity pressure evicts only enough to fit, not the whole cache" {
    const alloc = testing.allocator;
    var c = FileCtx{ .gpa = alloc, .roots = &.{}, .bus = null };
    defer c.deinit();
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    var obj: std.json.ObjectMap = .empty;
    try obj.put(a, "slicer", .{ .string = "x" });
    const value: std.json.Value = .{ .object = obj };
    // Fill to the cap, then insert one more: exactly one resident must go.
    for (0..metadata_cache_cap) |i| {
        c.cacheMetadata(try a.print("/r/f{d}.gcode", .{i}), 1, 1, value);
    }
    try testing.expectEqual(metadata_cache_cap, c.metadata_cache.count());
    c.cacheMetadata("/r/extra.gcode", 1, 1, value);
    try testing.expectEqual(metadata_cache_cap, c.metadata_cache.count());
    try testing.expect(c.metadata_cache_bytes <= metadata_cache_max_bytes);
    try testing.expect(c.cachedMetadata(a, "/r/extra.gcode", 1, 1) != null);
    // All but one of the original residents survive (which one is hash order).
    var hits: usize = 0;
    for (0..metadata_cache_cap) |i| {
        if (c.cachedMetadata(a, try a.print("/r/f{d}.gcode", .{i}), 1, 1) != null) hits += 1;
    }
    try testing.expectEqual(metadata_cache_cap - 1, hits);
}

test "handleMetadata: missing file → MetadataNotAvailable" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tr = try TestRoots.init(a);
    defer tr.deinit();
    var c = tr.ctx();
    try testing.expectError(error.MetadataNotAvailable, handleMetadata(@ptrCast(&c), try objParams(a, "{\"filename\":\"none.gcode\"}"), a));

    // file_manager.py: 404 "Metadata not available for <name>", -32601 over JSON-RPC.
    var d = jsonrpc.Dispatcher.init(testing.allocator);
    defer d.deinit();
    var reg = Registry.init(testing.allocator, &d);
    defer reg.deinit();
    try registerFileManager(&reg, &c);
    const out = try d.handle("{\"jsonrpc\":\"2.0\",\"method\":\"server.files.metadata\",\"params\":{\"filename\":\"none.gcode\"},\"id\":1}", testing.allocator);
    defer testing.allocator.free(out);
    const parsed = try std.json.parseFromSlice(std.json.Value, a, out, .{});
    const err = parsed.value.object.get("error").?.object;
    try testing.expectEqual(@as(i64, -32601), err.get("code").?.integer);
    try testing.expectEqualStrings("Metadata not available for <none.gcode>", err.get("message").?.string);
}

test "handleMetadata: gcode header parsing extracts slicer and stats" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tr = try TestRoots.init(a);
    defer tr.deinit();

    const gcode =
        \\; generated by PrusaSlicer 2.7.4 on 2024-01-15 at 08:30:00 UTC
        \\; total layers count = 42
        \\; estimated printing time (normal mode) = 5025s
        \\; filament used [mm] = 1234.5
        \\; total filament used [g] = 150.0
        \\; nozzle_diameter = 0.4
        \\; first_layer_temperature = 210
        \\; first_layer_bed_temperature = 60
        \\; layer_height = 0.2
        \\; max_z_height: 155.0
        \\; thumbnail begin 16x16 12
        \\iVBORw0KGgo=
        \\; thumbnail end
        \\G28 X0 Y0
        \\
        \\G1 X100 Y100
        \\
    ;
    try tr.writeFile("gcodes/parsed.gcode", gcode);
    var c = tr.ctx();

    const result = try handleMetadata(@ptrCast(&c), try objParams(a, "{\"filename\":\"parsed.gcode\"}"), a);
    const o = result.object;
    try testing.expectEqualStrings("parsed.gcode", o.get("filename").?.string);
    try testing.expectEqualStrings("PrusaSlicer", o.get("slicer").?.string);
    try testing.expectEqualStrings("2.7.4", o.get("slicer_version").?.string);
    try testing.expectEqual(@as(i64, 42), o.get("layer_count").?.integer);
    try testing.expectEqual(@as(f64, 5025.0), o.get("estimated_time").?.float);
    try testing.expectEqual(@as(f64, 1234.5), o.get("filament_total").?.float);
    try testing.expectEqual(@as(f64, 150.0), o.get("filament_weight_total").?.float);
    try testing.expectEqual(@as(f64, 0.4), o.get("nozzle_diameter").?.float);
    try testing.expectEqual(@as(f64, 210.0), o.get("first_layer_extr_temp").?.float);
    try testing.expectEqual(@as(f64, 60.0), o.get("first_layer_bed_temp").?.float);
    try testing.expectEqual(@as(f64, 0.2), o.get("layer_height").?.float);
    try testing.expectEqual(@as(f64, 155.0), o.get("object_height").?.float);

    const thumbs = o.get("thumbnails").?.array;
    try testing.expectEqual(@as(usize, 1), thumbs.items.len);
    try testing.expectEqual(@as(i64, 16), thumbs.items[0].object.get("width").?.integer);
    try testing.expectEqual(@as(usize, 0), o.get("parsing_errors").?.array.items.len);
}

test "handleMetadata: filament_weights and the 100-entry parsing error" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tr = try TestRoots.init(a);
    defer tr.deinit();
    var c = tr.ctx();

    // Older PrusaSlicer continues the line after the weights.
    try tr.writeFile("gcodes/two.gcode",
        \\; generated by PrusaSlicer 2.3.0 on 2024-01-15 at 08:30:00 UTC
        \\; filament used [g] = 1.5, 2.25; filament used [cm3] = 9.0
        \\
    );
    const two = (try handleMetadata(@ptrCast(&c), try objParams(a, "{\"filename\":\"two.gcode\"}"), a)).object;
    const weights = two.get("filament_weights").?.array.items;
    try testing.expectEqual(@as(usize, 2), weights.len);
    try testing.expectEqual(@as(f64, 1.5), weights[0].float);
    try testing.expectEqual(@as(f64, 2.25), weights[1].float);
    // PrusaSlicer writes the total on its own line; Moonraker does not derive it.
    try testing.expect(two.get("filament_weight_total") == null);
    try testing.expectEqual(@as(usize, 0), two.get("parsing_errors").?.array.items.len);

    // Cura: 101 weights fail both the list and the total built from it.
    var weighted: std.ArrayList(u8) = .empty;
    try weighted.appendSlice(a, ";Generated with Cura_SteamEngine 5.6.0\n;Filament weight = [");
    for (0..101) |i| try weighted.appendSlice(a, if (i == 0) "1.0" else ", 1.0");
    try weighted.appendSlice(a, "]\n");
    try tr.writeFile("gcodes/many.gcode", weighted.items);
    const many = (try handleMetadata(@ptrCast(&c), try objParams(a, "{\"filename\":\"many.gcode\"}"), a)).object;
    try testing.expect(many.get("filament_weights") == null);
    try testing.expect(many.get("filament_weight_total") == null);
    const errors = many.get("parsing_errors").?.array.items;
    try testing.expectEqual(@as(usize, 2), errors.len);
    try testing.expectEqualStrings("filament_weight_total", errors[0].object.get("field").?.string);
    try testing.expectEqualStrings("filament_weights", errors[1].object.get("field").?.string);
    try testing.expectEqualStrings("Parsed value contains too many elements. Detected Count: 101, Max Allowed: 100", errors[1].object.get("message").?.string);
}

test "handleMetadata: non-gcode files have no metadata; unknown slicers are Unknown" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tr = try TestRoots.init(a);
    defer tr.deinit();
    try tr.writeFile("gcodes/test.txt", "not a gcode file");
    var c = tr.ctx();
    try testing.expectError(error.MetadataNotAvailable, handleMetadata(@ptrCast(&c), try objParams(a, "{\"filename\":\"test.txt\"}"), a));
    try tr.writeFile("gcodes/plain.gcode", "G28\n");
    const result = try handleMetadata(@ptrCast(&c), try objParams(a, "{\"filename\":\"plain.gcode\"}"), a);
    try testing.expectEqualStrings("Unknown", result.object.get("slicer").?.string);
    try testing.expect(result.object.get("parsing_errors").? == .array);
}

test "handleMetadata: large gcodes parse bounded header and footer" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tr = try TestRoots.init(a);
    defer tr.deinit();
    const prefix = "; generated by PrusaSlicer 2.7.4 on 2024-01-15 at 08:30:00 UTC\n";
    const footer = "; estimated printing time (normal mode) = 5025s\n";
    const content = try a.alloc(u8, 2 * metadata_window_bytes);
    @memset(content, '\n');
    @memcpy(content[0..prefix.len], prefix);
    @memcpy(content[content.len - footer.len ..], footer);
    try tr.writeFile("gcodes/large.gcode", content);
    var c = tr.ctx();
    defer c.deinit();

    const result = try handleMetadata(@ptrCast(&c), try objParams(a, "{\"filename\":\"large.gcode\"}"), a);
    try testing.expectEqualStrings("PrusaSlicer", result.object.get("slicer").?.string);
    try testing.expectEqual(@as(f64, 5025), result.object.get("estimated_time").?.float);
}

test "a thumbnail block cut by the first window is read whole" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tr = try TestRoots.init(a);
    defer tr.deinit();
    const encoded = try a.alloc(u8, metadata_window_bytes);
    @memset(encoded, 'A');
    try tr.writeFile("gcodes/big.gcode", try a.print("; thumbnail begin 9x9 {d}\n; {s}\n; thumbnail end\nG28\nG1 X1\n", .{ encoded.len, encoded }));
    var ctx = tr.ctx();
    defer ctx.deinit();
    const value = try handleMetadata(@ptrCast(&ctx), try objParams(a, "{\"filename\":\"big.gcode\"}"), a);
    try testing.expectEqual(@as(i64, metadata_window_bytes / 4 * 3), value.object.get("thumbnails").?.array.items[0].object.get("size").?.integer);
}

test "buildMetadata frees everything after any allocation failure" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var tr = try TestRoots.init(arena.allocator());
    defer tr.deinit();
    try tr.writeFile("gcodes/a.gcode", "; generated by PrusaSlicer 2.7.4 on 2024-01-15 at 08:30:00\n; filament_type = PLA;PETG\n; filament_colour = #1;#2\n; temperature = 1,2\n; thumbnail begin 9x9 4\n; QUJD\n; thumbnail end\n");
    var ctx = tr.ctx();
    defer ctx.deinit();
    const resolved = try resolveRequestPath(&ctx, arena.allocator(), "gcodes/a.gcode");
    const file = try resolved.openFile(tr.io, arena.allocator());
    defer file.close(tr.io);
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn run(alloc: std.mem.Allocator, io: std.Io, source: std.Io.File, st: std.Io.File.Stat, path: Resolved) !void {
            const value = try buildMetadata(io, alloc, alloc, source, st, path);
            defer jv.free(alloc, value);
            try testing.expectEqual(@as(usize, 1), value.object.get("thumbnails").?.array.items.len);
        }
    }.run, .{ tr.io, file, try file.stat(tr.io), resolved });
}

test "fuzz readWindow: returns exactly the file bytes in range" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var tmp = testing.tmpDir(.{});
            defer tmp.cleanup();
            var content: [200]u8 = undefined;
            for (&content, 0..) |*c, i| c.* = @truncate(i);
            const size = smith.valueRangeAtMostWithHash(u8, 0, content.len, 0);
            const offset = smith.valueRangeAtMostWithHash(u8, 0, 255, 1);
            const len = smith.valueRangeAtMostWithHash(u8, 0, 255, 2);
            try tmp.dir.writeFile(testing.io, .{ .sub_path = "f", .data = content[0..size] });
            const file = try tmp.dir.openFile(testing.io, "f", .{});
            defer file.close(testing.io);
            const got = try readWindow(testing.io, testing.allocator, file, offset, len);
            defer testing.allocator.free(got);
            const start = @min(offset, size);
            try testing.expectEqualSlices(u8, content[start..@min(start + @as(usize, len), size)], got);
        }
    }.run, .{});
}

test "handleMetascan: validates gcode ext" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tr = try TestRoots.init(a);
    defer tr.deinit();
    try tr.writeFile("gcodes/scan.gcode", "G28\n");
    try tr.writeFile("gcodes/notgcode.txt", "hi\n");
    var c = tr.ctx();

    const ok = try handleMetascan(@ptrCast(&c), try objParams(a, "{\"filename\":\"scan.gcode\"}"), a);
    try testing.expectEqualStrings("scan.gcode", ok.object.get("filename").?.string);
    try testing.expectError(error.InvalidParams, handleMetascan(@ptrCast(&c), try objParams(a, "{\"filename\":\"notgcode.txt\"}"), a));
}

test "an observed file change forgets only that file's metadata" {
    const alloc = testing.allocator;
    var c = FileCtx{ .gpa = alloc, .roots = &.{}, .bus = null };
    defer c.deinit();
    const names = [_][]const u8{ "/r/a.gcode", "/r/b.gcode", "/r/c.gcode" };
    for (names) |name| c.cacheMetadata(name, 1, 1, .{ .object = .empty });
    c.forgetMetadata("modify_file", "/r/a.gcode", null);
    try testing.expect(!c.metadata_cache.contains("/r/a.gcode"));
    try testing.expectEqual(@as(usize, 2), c.metadata_cache.count());
    c.forgetMetadata("move_file", "/r/new.gcode", "/r/b.gcode");
    try testing.expect(c.metadata_cache.contains("/r/c.gcode"));
    try testing.expectEqual(@as(usize, 1), c.metadata_cache.count());
    c.forgetMetadata("move_dir", "/r/sub", "/r/old");
    try testing.expectEqual(@as(usize, 0), c.metadata_cache.count());
    try testing.expectEqual(@as(usize, 0), c.metadata_cache_bytes);
}

test "handleThumbnails: parses embedded thumbnails from gcode header" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tr = try TestRoots.init(a);
    defer tr.deinit();

    // Write a gcode file with a thumbnail block.
    const gcode =
        \\; thumbnail begin 32x32 24
        \\iVBORw0KGgoAAAANSUhEUg==
        \\; thumbnail end
        \\G28 X0 Y0
        \\
    ;
    try tr.writeFile("gcodes/test.gcode", gcode);

    var c = tr.ctx();
    const result = try handleThumbnails(@ptrCast(&c), try objParams(a, "{\"filename\":\"test.gcode\"}"), a);
    try testing.expect(result == .array);
    try testing.expectEqual(@as(usize, 1), result.array.items.len);
    const t = result.array.items[0].object;
    try testing.expectEqual(@as(i64, 32), t.get("width").?.integer);
    try testing.expectEqual(@as(i64, 32), t.get("height").?.integer);
    try testing.expectEqualStrings(".thumbs/test-32x32.png", t.get("thumbnail_path").?.string);
    try testing.expectEqual(@as(i64, 16), t.get("size").?.integer);

    // Missing filename is 400. An empty string is a lookup that finds nothing.
    try testing.expectError(error.MissingFilename, handleThumbnails(@ptrCast(&c), .null, a));
    const empty = try handleThumbnails(@ptrCast(&c), try objParams(a, "{\"filename\":\"\"}"), a);
    try testing.expect(empty == .array);
    try testing.expectEqual(@as(usize, 0), empty.array.items.len);
}

test "handleThumbnails: non-gcode file returns empty list" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tr = try TestRoots.init(a);
    defer tr.deinit();
    try tr.writeFile("gcodes/test.txt", "hello");
    var c = tr.ctx();
    const result = try handleThumbnails(@ptrCast(&c), try objParams(a, "{\"filename\":\"test.txt\"}"), a);
    try testing.expect(result == .array);
    try testing.expectEqual(@as(usize, 0), result.array.items.len);
}

test "thumbnail writes cannot follow a .thumbs link outside the gcode root" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tr = try TestRoots.init(a);
    defer tr.deinit();
    var ctx = tr.ctx();
    defer ctx.deinit();
    try tr.writeFile("gcodes/model.gcode", "; thumbnail begin 1x1 4\n; QUJD\n; thumbnail end\n");
    try tr.writeFile("config/model-1x1.png", "keep");
    try tr.tmp.dir.symLink(tr.io, tr.roots[1].path, "gcodes/.thumbs", .{});
    try testing.expectError(error.Forbidden, handleMetadata(@ptrCast(&ctx), try objParams(a, "{\"filename\":\"model.gcode\"}"), a));
    const contents = try tr.tmp.dir.readFileAlloc(tr.io, "config/model-1x1.png", a, .limited(16));
    try testing.expectEqualStrings("keep", contents);
}

test "a thumbnail that cannot be stored fails neither metadata nor the upload" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tr = try TestRoots.init(a);
    defer tr.deinit();
    var ctx = tr.ctx();
    defer ctx.deinit();
    // A regular file named .thumbs makes the image directory unusable.
    try tr.writeFile("gcodes/.thumbs", "");
    const destination = try resolveRequestPath(&ctx, a, "gcodes/model.gcode");
    var parent = try destination.parent(tr.io, a, .{});
    defer parent.close(tr.io);
    var staged = try parent.dir.createFileAtomic(tr.io, parent.name, .{ .replace = true });
    defer staged.deinit(tr.io);
    try staged.file.writePositionalAll(tr.io, "; thumbnail begin 1x1 4\n; QUJD\n; thumbnail end\n", 0);
    try publishUpload(&ctx, a, &staged, destination);
    try testing.expectEqual(StatKind.file, tr.exists("gcodes/model.gcode"));
    const metadata = try handleMetadata(@ptrCast(&ctx), try objParams(a, "{\"filename\":\"model.gcode\"}"), a);
    try testing.expect(metadata.object.get("thumbnails") == null);
    try testing.expectEqual(@as(usize, 0), (try handleThumbnails(@ptrCast(&ctx), try objParams(a, "{\"filename\":\"model.gcode\"}"), a)).array.items.len);
}

test "storeThumbnail keeps an identical image and repairs a different one" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tr = try TestRoots.init(a);
    defer tr.deinit();
    const target: Resolved = .{ .root = tr.roots[0], .rel = ".thumbs/m-1x1.png", .abs = "" };
    const image = try a.alloc(u8, 9000);
    for (image, 0..) |*byte, i| byte.* = @truncate(i);
    try storeThumbnail(tr.io, a, target, image);
    const first = try tr.tmp.dir.statFile(tr.io, "gcodes/.thumbs/m-1x1.png", .{});
    try storeThumbnail(tr.io, a, target, image);
    const second = try tr.tmp.dir.statFile(tr.io, "gcodes/.thumbs/m-1x1.png", .{});
    try testing.expectEqual(first.inode, second.inode);
    try tr.writeFile("gcodes/.thumbs/m-1x1.png", try a.dupe(u8, image[0..100]));
    try storeThumbnail(tr.io, a, target, image);
    try testing.expectEqualSlices(u8, image, try tr.tmp.dir.readFileAlloc(tr.io, "gcodes/.thumbs/m-1x1.png", a, .limited(image.len + 1)));
    image[8999] +%= 1;
    try storeThumbnail(tr.io, a, target, image);
    try testing.expectEqualSlices(u8, image, try tr.tmp.dir.readFileAlloc(tr.io, "gcodes/.thumbs/m-1x1.png", a, .limited(image.len + 1)));
}

test "deleting or moving a gcode removes its stored thumbnails only" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tr = try TestRoots.init(a);
    defer tr.deinit();
    var ctx = tr.ctx();
    defer ctx.deinit();
    const gcode = "; thumbnail begin 1x1 4\n; QUJD\n; thumbnail end\n";
    for ([_][]const u8{ "sub/a.gcode", "sub/a-1.gcode", "sub/b.gcode" }) |name| {
        try tr.writeFile(try a.print("gcodes/{s}", .{name}), gcode);
        _ = try handleMetadata(@ptrCast(&ctx), try objParams(a, try a.print("{{\"filename\":\"{s}\"}}", .{name})), a);
    }
    _ = try deleteFileImpl(&ctx, a, "gcodes/sub/a.gcode");
    try testing.expectEqual(StatKind.missing, tr.exists("gcodes/sub/.thumbs/a-1x1.png"));
    try testing.expectEqual(StatKind.file, tr.exists("gcodes/sub/.thumbs/a-1-1x1.png"));
    _ = try handleMove(@ptrCast(&ctx), try objParams(a, "{\"source\":\"gcodes/sub/b.gcode\",\"dest\":\"gcodes/c.gcode\"}"), a);
    try testing.expectEqual(StatKind.missing, tr.exists("gcodes/sub/.thumbs/b-1x1.png"));
    _ = try handleMetadata(@ptrCast(&ctx), try objParams(a, "{\"filename\":\"c.gcode\"}"), a);
    try testing.expectEqual(StatKind.file, tr.exists("gcodes/.thumbs/c-1x1.png"));
}

test "isThumbnailOf matches only the stored name format" {
    try testing.expect(isThumbnailOf("a-32x32.png", "a"));
    try testing.expect(isThumbnailOf("a-32x32.jpg", "a"));
    try testing.expect(isThumbnailOf("a-1-300x300.png", "a-1"));
    for ([_][]const u8{ "a-1-300x300.png", "a.png", "a-x1.png", "a-1x.png", "a-1x1x1.png", "ab-1x1.png", "a-1x1.gif", "a-1.png" }) |name| {
        try testing.expect(!isThumbnailOf(name, "a"));
    }
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *testing.Smith) !void {
            var bytes: [16]u8 = undefined;
            smith.bytes(&bytes);
            _ = isThumbnailOf(&bytes, bytes[0 .. bytes[0] % bytes.len]);
            var buf: [48]u8 = undefined;
            const name = try std.mem.print(&buf, "{s}-{d}x{d}.png", .{ bytes[0..4], bytes[5], bytes[6] });
            try testing.expect(isThumbnailOf(name, bytes[0..4]));
        }
    }.run, .{});
}

test "fuzz thumbnail persistence validates dimensions and base64 before writing" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *testing.Smith) !void {
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            var tr = try TestRoots.init(a);
            defer tr.deinit();
            var data: [64]u8 = undefined;
            smith.bytesWithHash(&data, 0);
            const encoded: []const u8 = if (smith.value(bool)) "QUJD" else data[0 .. smith.value(u8) % data.len];
            const thumbnails = [_]gcode_metadata.Thumbnail{.{
                .width = smith.value(i8),
                .height = smith.value(i8),
                .extension = if (smith.value(bool)) "png" else "jpg",
                .data = encoded,
            }};
            const value = try thumbnailsJson(tr.io, a, .{ .root = tr.roots[0], .rel = "model.gcode", .abs = "" }, &thumbnails);
            for (value.array.items) |thumbnail| {
                const rel = thumbnail.object.get("relative_path").?.string;
                try testing.expect(std.mem.startsWith(u8, rel, ".thumbs/model-"));
                const image = try tr.tmp.dir.readFileAlloc(tr.io, try std.Io.Dir.path.join(a, &.{ "gcodes", rel }), a, .limited(data.len));
                try testing.expectEqual(@as(i64, @intCast(image.len)), thumbnail.object.get("size").?.integer);
                const expected = try a.alloc(u8, try std.base64.standard.Decoder.calcSizeForSlice(encoded));
                try std.base64.standard.Decoder.decode(expected, encoded);
                try testing.expectEqualSlices(u8, expected, image);
            }
        }
    }.run, .{});
}

test "handleThumbnails: missing file returns an empty list" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tr = try TestRoots.init(a);
    defer tr.deinit();
    var c = tr.ctx();
    const result = try handleThumbnails(@ptrCast(&c), try objParams(a, "{\"filename\":\"nonexistent.gcode\"}"), a);
    try testing.expectEqual(@as(usize, 0), result.array.items.len);
}

test "handleZip creates a readable archive with selected root paths" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tr = try TestRoots.init(a);
    defer tr.deinit();
    var c = tr.ctx();
    try tr.writeFile("gcodes/cube.gcode", "G1 X0\n");
    const result = try handleZip(@ptrCast(&c), try objParams(a, "{\"dest\":\"config/out.zip\",\"items\":[\"gcodes/cube.gcode\"]}"), a);
    try testing.expectEqualStrings("zip_files", result.object.get("action").?.string);
    const dst = result.object.get("destination").?.object;
    try testing.expectEqualStrings("out.zip", dst.get("path").?.string);
    try testing.expectEqualStrings("config", dst.get("root").?.string);
    const archive = try tr.tmp.dir.openFile(tr.io, "config/out.zip", .{});
    defer archive.close(tr.io);
    var buf: [1024]u8 = undefined;
    var reader = archive.reader(tr.io, &buf);
    var iter = try std.zip.Iterator.init(&reader);
    const entry = (try iter.next()).?;
    var name_buf: [128]u8 = undefined;
    try testing.expectEqualStrings("gcodes/cube.gcode", try entry.getFilename(&reader, &name_buf, .{}));
    var contents: [128]u8 = undefined;
    var output: std.Io.Writer = .fixed(&contents);
    try entry.extractTo(&reader, &output);
    try testing.expectEqualStrings("G1 X0\n", output.buffered());
    try testing.expectEqual(null, try iter.next());
}

test "resolveLogFile finds Klipper's log through a link and nothing else" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    try tmp.dir.writeFile(io, .{ .sub_path = "printer.log", .data = "started\n" });
    try tmp.dir.symLink(io, "printer.log", "klippy.log", .{});
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    var ctx: FileCtx = .{ .gpa = testing.allocator, .roots = &.{}, .bus = null };
    defer ctx.deinit();
    ctx.setKlippyLog(try std.Io.Dir.path.join(a, &.{ base, "missing.log" }));
    try testing.expectError(error.NotFound, resolveLogFile(&ctx, io, a, "klippy.log"));
    ctx.setKlippyLog(try std.Io.Dir.path.join(a, &.{ base, "klippy.log" }));
    // Klipper without a log file reports null.
    ctx.setKlippyLog("");
    const log = (try resolveLogFile(&ctx, io, a, "klippy.log")).?;
    try testing.expectEqualStrings("printer.log", log.rel);
    try testing.expect(!log.root.full_access);
    const file = try log.openFile(io, a);
    defer file.close(io);
    try testing.expect(try resolveLogFile(&ctx, io, a, "gcodes/klippy.log") == null);
    // The form in which this process's own log is found.
    const own = try resolveFile(io, a, try a.print("/proc/self/fd/{d}", .{file.handle}));
    try testing.expectEqualStrings(log.abs, own.abs);
}

test "fuzz resolveLogFile serves only its two names" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *testing.Smith) !void {
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            var buf: [16]u8 = undefined;
            const name = buf[0..smith.valueRangeAtMost(u8, 0, buf.len)];
            smith.bytes(name);
            if (std.mem.eql(u8, name, "klippy.log") or std.mem.eql(u8, name, "moonraker.log")) return;
            var ctx: FileCtx = .{ .gpa = testing.allocator, .roots = &.{}, .bus = null };
            defer ctx.deinit();
            try testing.expect(try resolveLogFile(&ctx, testing.io, arena.allocator(), name) == null);
        }
    }.run, .{});
}

test "a listing does not enter excluded directories, also through a link" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tr = try TestRoots.init(a);
    defer tr.deinit();
    for ([_][]const u8{ "gcodes/cube.gcode", "gcodes/sub/part.gcode", "gcodes/.mod/system.gcode", "gcodes/.mod/deep/er/system.gcode", "gcodes/.modern/new.gcode" }) |path| try tr.writeFile(path, "G28");
    try tr.tmp.dir.symLink(tr.io, ".mod/deep", "gcodes/link", .{ .is_directory = true });
    var c = tr.ctx();
    var excludes = [_][]const u8{"gcodes/.mod"};
    c.excludes = &excludes;
    const root = c.findRoot("gcodes").?;
    const listed = try listRoot(&c, tr.io, a, root);
    const expected = [_][]const u8{ ".modern/new.gcode", "cube.gcode", "sub/part.gcode" };
    try testing.expectEqual(expected.len, listed.array.items.len);
    for (expected, listed.array.items) |path, item| try testing.expectEqualStrings(path, item.object.get("path").?.string);
    var walker = try RootWalker.init(tr.io, a, .{ .root = root, .rel = "", .abs = root.path }, .list);
    defer walker.deinit(tr.io);
    walker.excludes = &excludes;
    while (try walker.next(tr.io)) |_| {}
    // The root, `.modern` and `sub`.
    try testing.expectEqual(@as(usize, 3), walker.directories);
}

test "handleZip directories are shallow, excluded paths are omitted and aliases deduplicate" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tr = try TestRoots.init(a);
    defer tr.deinit();
    try tr.writeFile("gcodes/cube.gcode", "cube");
    try tr.writeFile("gcodes/sub/deeper.gcode", "omit subdirectories");
    try tr.writeFile("gcodes/private.gcode", "excluded");
    try tr.writeFile("config/secret.cfg", "outside source root");
    try tr.tmp.dir.symLink(tr.io, "cube.gcode", "gcodes/alias.gcode", .{});
    try tr.tmp.dir.symLink(tr.io, "../config/secret.cfg", "gcodes/escape.gcode", .{});
    var c = tr.ctx();
    var excludes = [_][]const u8{"gcodes/private.gcode"};
    c.excludes = &excludes;
    _ = try handleZip(@ptrCast(&c), try objParams(a, "{\"dest\":\"config/out.zip\",\"items\":[\"gcodes/cube.gcode\",\"gcodes\"],\"store_only\":true}"), a);
    const file = try tr.tmp.dir.openFile(tr.io, "config/out.zip", .{});
    defer file.close(tr.io);
    var buf: [1024]u8 = undefined;
    var reader = file.reader(tr.io, &buf);
    var iter = try std.zip.Iterator.init(&reader);
    const entry = (try iter.next()).?;
    var name_buf: [128]u8 = undefined;
    try testing.expectEqualStrings("gcodes/cube.gcode", try entry.getFilename(&reader, &name_buf, .{}));
    try testing.expectEqual(std.zip.CompressionMethod.store, entry.compression_method);
    try testing.expectEqual(null, try iter.next());
}

test "handleZip validation and late failures preserve the existing destination" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tr = try TestRoots.init(a);
    defer tr.deinit();
    try tr.writeFile("config/out.zip", "previous archive");
    try tr.writeFile("gcodes/cube.gcode", "cube");
    try tr.writeFile("config/.git/config", "reserved");
    var c = tr.ctx();
    const cases = [_]struct { params: []const u8, err: anyerror }{
        .{ .params = "{\"dest\":\"config/out.zip\"}", .err = error.InvalidParams },
        .{ .params = "{\"dest\":\"config/out.zip\",\"items\":[]}", .err = error.InvalidParams },
        .{ .params = "{\"dest\":\"config/out.zip\",\"items\":[5]}", .err = error.InvalidParams },
        .{ .params = "{\"dest\":\"config/out.zip\",\"items\":[\"gcodes/missing\"]}", .err = error.NotFound },
        .{ .params = "{\"dest\":\"config/out.zip\",\"items\":[\"config/.git/config\"]}", .err = error.Forbidden },
        .{ .params = "{\"dest\":\"logs/out.zip\",\"items\":[\"gcodes/cube.gcode\"]}", .err = error.Forbidden },
        .{ .params = "{\"dest\":\"config/sub/out.zip\",\"items\":[\"gcodes/cube.gcode\"]}", .err = error.NotFound },
    };
    for (cases) |case| {
        try testing.expectError(case.err, handleZip(@ptrCast(&c), try objParams(a, case.params), a));
        try testing.expectEqualStrings("previous archive", try tr.tmp.dir.readFileAlloc(tr.io, "config/out.zip", a, .limited(100)));
    }
    const huge = try tr.tmp.dir.createFile(tr.io, "gcodes/huge.gcode", .{});
    defer huge.close(tr.io);
    try huge.setLength(tr.io, std.math.maxInt(u32));
    try testing.expectError(error.InvalidParams, handleZip(@ptrCast(&c), try objParams(a, "{\"dest\":\"config/out.zip\",\"items\":[\"gcodes/huge.gcode\"]}"), a));
    try testing.expectEqualStrings("previous archive", try tr.tmp.dir.readFileAlloc(tr.io, "config/out.zip", a, .limited(100)));
    var dir = try tr.tmp.dir.openDir(tr.io, "config", .{ .iterate = true });
    defer dir.close(tr.io);
    var iter = dir.iterate();
    var count: usize = 0;
    while (try iter.next(tr.io)) |_| count += 1;
    try testing.expectEqual(@as(usize, 2), count); // out.zip and .git; no temporary remains.
}

test "handleZip rejects escaping destinations and bounded source tables" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tr = try TestRoots.init(a);
    defer tr.deinit();
    try tr.writeFile("gcodes/cube.gcode", "cube");
    try tr.tmp.dir.symLink(tr.io, "../logs", "config/outside", .{ .is_directory = true });
    var c = tr.ctx();
    try testing.expectError(error.Forbidden, handleZip(@ptrCast(&c), try objParams(a, "{\"dest\":\"config/outside/out.zip\",\"items\":[\"gcodes/cube.gcode\"]}"), a));
    try testing.expectEqual(StatKind.missing, tr.exists("logs/out.zip"));
    const source = try resolveRequestPath(&c, a, "gcodes/cube.gcode");
    var sources: ArchiveSources = .{};
    defer sources.items.deinit(a);
    defer sources.canonical.deinit(a);
    sources.path_bytes = zip_writer.Archive.max_names_bytes;
    try testing.expectError(error.ArchiveTooLarge, sources.append(tr.io, a, a, source));
    sources.path_bytes = 0;
    try sources.items.resize(a, zip_writer.Archive.max_entries);
    try testing.expectError(error.ArchiveTooLarge, sources.append(tr.io, a, a, source));
}

test "fuzz handleZip archives only the selected file and preserves its contents" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *testing.Smith) !void {
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            var tr = try TestRoots.init(a);
            defer tr.deinit();
            var buf: [2048]u8 = undefined;
            const bytes = buf[0..smith.slice(&buf)];
            try tr.writeFile("gcodes/print.gcode", bytes);
            var c = tr.ctx();
            const params = try objParams(a, if (smith.value(bool)) "{\"dest\":\"config/out.zip\",\"items\":[\"gcodes/print.gcode\",\"gcodes/print.gcode\"],\"store_only\":true}" else "{\"dest\":\"config/out.zip\",\"items\":[\"gcodes/print.gcode\"]}");
            _ = try handleZip(@ptrCast(&c), params, a);
            const file = try tr.tmp.dir.openFile(tr.io, "config/out.zip", .{});
            defer file.close(tr.io);
            var read_buf: [1024]u8 = undefined;
            var reader = file.reader(tr.io, &read_buf);
            var iter = try std.zip.Iterator.init(&reader);
            const entry = (try iter.next()).?;
            var data: std.Io.Writer.Allocating = .init(a);
            defer data.deinit();
            try entry.extractTo(&reader, &data.writer);
            try testing.expectEqualSlices(u8, bytes, data.written());
            try testing.expectEqual(std.hash.Crc32.hash(bytes), entry.crc32);
            try testing.expectEqual(null, try iter.next());
        }
    }.run, .{});
}

test "upload replacement refuses a file that became active while streaming" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tr = try TestRoots.init(a);
    defer tr.deinit();
    try tr.writeFile("gcodes/active.gcode", "original print");
    var c = tr.ctx();
    var state = job_state_component.JobStateCtx.init(a);
    defer state.deinit();
    c.job_state = &state;
    var info: ServerInfo = .{ .klippy_connected = true, .klippy_state = "ready", .io = tr.io };
    c.server_info = &info;
    const destination = try resolveRequestPath(&c, a, "gcodes/active.gcode");
    try c.checkInUse(destination, false);
    var parent = try destination.parent(tr.io, a, .{});
    defer parent.close(tr.io);
    var atomic = try parent.dir.createFileAtomic(tr.io, parent.name, .{ .replace = true });
    defer atomic.deinit(tr.io);
    try atomic.file.writePositionalAll(tr.io, "replacement", 0);
    state.initialize(try objParams(a, "{\"state\":\"printing\",\"filename\":\"active.gcode\"}"));
    try testing.expectError(error.FileInUse, c.replaceUpload(a, &atomic, destination));
    try testing.expectEqualStrings("original print", try tr.tmp.dir.readFileAlloc(tr.io, "gcodes/active.gcode", a, .limited(100)));
}

test "fuzz upload replacement preserves active files and commits other files" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *testing.Smith) !void {
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            var tr = try TestRoots.init(a);
            defer tr.deinit();
            try tr.writeFile("gcodes/target.gcode", "original");
            var c = tr.ctx();
            var state = job_state_component.JobStateCtx.init(a);
            defer state.deinit();
            c.job_state = &state;
            const active = smith.value(bool);
            const loaded = smith.value(bool);
            const ready = smith.value(bool);
            var info: ServerInfo = .{ .klippy_connected = ready, .klippy_state = if (ready) "ready" else "shutdown", .io = tr.io };
            c.server_info = &info;
            state.initialize(try objParams(a, try a.print("{{\"state\":\"{s}\",\"filename\":\"{s}\"}}", .{ if (active) "paused" else "standby", if (loaded) "target.gcode" else "another.gcode" })));
            const destination = try resolveRequestPath(&c, a, "gcodes/target.gcode");
            var parent = try destination.parent(tr.io, a, .{});
            defer parent.close(tr.io);
            var atomic = try parent.dir.createFileAtomic(tr.io, parent.name, .{ .replace = true });
            defer atomic.deinit(tr.io);
            try atomic.file.writePositionalAll(tr.io, "replacement", 0);
            const locked = active and loaded and ready;
            if (locked) try testing.expectError(error.FileInUse, c.replaceUpload(a, &atomic, destination)) else try c.replaceUpload(a, &atomic, destination);
            try testing.expectEqualStrings(if (locked) "original" else "replacement", try tr.tmp.dir.readFileAlloc(tr.io, "gcodes/target.gcode", a, .limited(100)));
        }
    }.run, .{});
}

test "isGcodeExt: recognizes valid extensions" {
    try testing.expect(isGcodeExt("a.gcode"));
    try testing.expect(isGcodeExt("a.G"));
    try testing.expect(isGcodeExt("a.gco"));
    try testing.expect(isGcodeExt("a.ufp"));
    try testing.expect(!isGcodeExt("a.txt"));
    try testing.expect(!isGcodeExt("noext"));
}

test "registerFileManager: wires routes and JSON-RPC methods" {
    const alloc = testing.allocator;
    var d = jsonrpc.Dispatcher.init(alloc);
    defer d.deinit();
    var reg = Registry.init(alloc, &d);
    defer reg.deinit();

    var ctx = FileCtx{ .gpa = alloc, .roots = &.{}, .bus = null };
    try registerFileManager(&reg, &ctx);

    try testing.expect(reg.lookup(.GET, "/server/files/roots") != null);
    try testing.expect(reg.lookup(.GET, "/server/files/list") != null);
    try testing.expect(reg.lookup(.GET, "/server/files/directory") != null);
    try testing.expect(reg.lookup(.POST, "/server/files/directory") != null);
    try testing.expect(reg.lookup(.DELETE, "/server/files/directory") != null);
    try testing.expect(reg.lookup(.POST, "/server/files/move") != null);
    try testing.expect(reg.lookup(.POST, "/server/files/copy") != null);
    try testing.expect(reg.lookup(.POST, "/server/files/zip") != null);

    const expected_methods = [_][]const u8{
        "server.files.roots",          "server.files.list",
        "server.files.metadata",       "server.files.metascan",
        "server.files.thumbnails",     "server.files.get_directory",
        "server.files.post_directory", "server.files.delete_directory",
        "server.files.move",           "server.files.copy",
        "server.files.zip",            "server.files.delete_file",
    };
    for (expected_methods) |m| {
        try testing.expect(d.methods.get(m) != null);
    }
    // The old single-name "server.files.directory" must NOT exist (renamed to
    // the verb-prefixed get_/post_/delete_ trio above).
    try testing.expect(d.methods.get("server.files.directory") == null);
}

// ---- Fuzz tests ----

test "fuzz normalizeRel: never escapes the root, never crashes" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var buf: [64]u8 = undefined;
            smith.bytesWithHash(&buf, 0);
            const n = 1 + (@as(usize, buf[0]) % 60);

            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();

            const alphabet = "ab/.";
            var path_buf: [128]u8 = undefined;
            var len: usize = 0;
            for (buf[0..n]) |b| {
                path_buf[len] = alphabet[b % alphabet.len];
                len += 1;
            }
            const rel = path_buf[0..len];

            const out = normalizeRel(a, rel) catch return;
            var it = std.mem.splitScalar(u8, out, '/');
            while (it.next()) |seg| {
                try testing.expect(!std.mem.eql(u8, seg, ".."));
            }
        }
    }.run, .{});
}

test "fuzz resolveRequestPath: abs always inside root or rejected" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var buf: [64]u8 = undefined;
            smith.bytesWithHash(&buf, 0);
            const n = 1 + (@as(usize, buf[0]) % 60);

            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();

            const roots = [_]Root{.{ .name = "gcodes", .path = "/srv/gcodes", .full_access = true }};
            var ctx = FileCtx{ .gpa = a, .roots = &roots, .bus = null };

            const alphabet = "ab/.g";
            var path_buf: [128]u8 = undefined;
            const prefix = "gcodes/";
            @memcpy(path_buf[0..prefix.len], prefix);
            var len: usize = prefix.len;
            for (buf[0..n]) |b| {
                path_buf[len] = alphabet[b % alphabet.len];
                len += 1;
            }
            const req = path_buf[0..len];

            const r = resolveRequestPath(&ctx, a, req) catch return;
            try testing.expect(std.mem.startsWith(u8, r.abs, "/srv/gcodes"));
        }
    }.run, .{});
}

test "fuzz decode file-serve path: accepted paths stay inside the root" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var buf: [96]u8 = undefined;
            smith.bytesWithHash(&buf, 0);
            const n = 1 + (@as(usize, buf[0]) % 80);

            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();

            // Structure-aware-ish: a fixed literal prefix the file-serve
            // handler strips, then fuzzed raw bytes (percent escapes,
            // NULs, slashes, dots, invalid UTF-8). The decoded value
            // must either be rejected or stay inside the registered root.
            const roots = [_]Root{.{ .name = "gcodes", .path = "/srv/gcodes", .full_access = true }};
            var ctx = FileCtx{ .gpa = a, .roots = &roots, .bus = null };

            const alphabet = "ab/.%0g+_";
            var path_buf: [128]u8 = undefined;
            const prefix = "gcodes/";
            @memcpy(path_buf[0..prefix.len], prefix);
            var len: usize = prefix.len;
            for (buf[0..n]) |b| {
                path_buf[len] = alphabet[b % alphabet.len];
                len += 1;
            }
            const request_path = path_buf[0..len];

            const decoded = @import("../util/uri_decode.zig").decodeUriPart(a, request_path, false) catch return;
            try testing.expect(std.unicode.utf8ValidateSlice(decoded));
            if (resolveRequestPath(&ctx, a, decoded)) |r| {
                try testing.expect(std.mem.startsWith(u8, r.abs, "/srv/gcodes"));
                if (r.abs.len > "/srv/gcodes".len) {
                    try testing.expectEqual(@as(u8, '/'), r.abs["/srv/gcodes".len]);
                }
                try testing.expect(std.mem.findScalar(u8, r.rel, 0) == null);
                var it = std.mem.splitScalar(u8, r.rel, '/');
                while (it.next()) |seg| try testing.expect(!std.mem.eql(u8, seg, ".."));
            } else |err| switch (err) {
                error.Forbidden => {},
                else => return err,
            }
        }
    }.run, .{});
}

test "fuzz handlers: arbitrary params never crash" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var buf: [8]u8 = undefined;
            smith.bytesWithHash(&buf, 0);

            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();

            var tr = TestRoots.init(a) catch return;
            defer tr.deinit();
            try tr.writeFile("gcodes/print.gcode", "; generated by PrusaSlicer 2.7.4\n");
            var c = tr.ctx();
            defer c.deinit();

            const cases = [_][]const u8{
                "{}",
                "{\"root\":\"gcodes\"}",
                "{\"path\":\"gcodes\",\"extended\":true}",
                "{\"path\":\"gcodes/../etc\"}",
                "{\"path\":\"gcodes/x\"}",
                "{\"filename\":\"a.gcode\"}",
                "{\"source\":\"gcodes/a\",\"dest\":\"gcodes/b\"}",
                "null",
            };
            const p = std.json.parseFromSlice(std.json.Value, a, cases[buf[0] % cases.len], .{}) catch return;
            _ = handleRoots(@ptrCast(&c), p.value, a) catch {};
            _ = handleList(@ptrCast(&c), p.value, a) catch {};
            _ = handleGetDirectory(@ptrCast(&c), p.value, a) catch {};
            _ = handlePostDirectory(@ptrCast(&c), p.value, a) catch {};
            _ = handleDeleteDirectory(@ptrCast(&c), p.value, a) catch {};
            _ = handleMove(@ptrCast(&c), p.value, a) catch {};
            _ = handleCopy(@ptrCast(&c), p.value, a) catch {};
            _ = handleDeleteFile(@ptrCast(&c), p.value, a) catch {};
            _ = handleMetadata(@ptrCast(&c), p.value, a) catch {};
            _ = handleMetascan(@ptrCast(&c), p.value, a) catch {};
            _ = handleThumbnails(@ptrCast(&c), p.value, a) catch {};
            _ = handleZip(@ptrCast(&c), p.value, a) catch {};
        }
    }.run, .{});
}

test "file excludes preserve ownership on allocation failure" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn check(alloc: std.mem.Allocator) !void {
            var ctx: FileCtx = .{ .gpa = alloc, .roots = &.{}, .bus = null };
            defer ctx.deinit();
            try ctx.setExcludes("gcodes/old");
            try ctx.setExcludes("gcodes/new\nconfig/private");
            try std.testing.expectEqual(@as(usize, 2), ctx.excludes.len);
        }
    }.check, .{});
}
test "file observer: external writes renames and deletes reach the websocket" {
    const TestServer = @import("../testutil/server.zig").TestServer;
    const ws = @import("../testutil/ws_client.zig");
    const ts = try TestServer.init(testing.allocator);
    defer ts.stop();
    const client = try ws.connect(ts, testing.allocator);
    defer client.close();
    try ts.app.file_ctx.startObserver();
    const root = ts.app.file_ctx.findRoot("gcodes").?;
    const dir = try std.Io.Dir.cwd().openDir(ts.io, root.path, .{});
    defer dir.close(ts.io);
    const actions = [_][]const u8{ "create_file", "modify_file", "move_file", "delete_file" };
    for (actions, 0..) |action, index| {
        switch (index) {
            0 => try dir.writeFile(ts.io, .{ .sub_path = "external.gcode", .data = "G28\n" }),
            1 => try dir.writeFile(ts.io, .{ .sub_path = "external.gcode", .data = "G90\nG28\n" }),
            2 => try dir.rename("external.gcode", dir, "renamed.gcode", ts.io),
            3 => try dir.deleteFile(ts.io, "renamed.gcode"),
            else => unreachable,
        }
        client.read_deadline = .fromNow(ts.io, .{ .raw = .fromSeconds(3), .clock = .awake });
        const frame = try client.readFrame();
        defer testing.allocator.free(frame.data);
        const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, frame.data, .{});
        defer parsed.deinit();
        try testing.expectEqualStrings("notify_filelist_changed", parsed.value.object.get("method").?.string);
        const change = parsed.value.object.get("params").?.array.items[0].object;
        try testing.expectEqualStrings(action, change.get("action").?.string);
        const item = change.get("item").?.object;
        try testing.expectEqualStrings("gcodes", item.get("root").?.string);
        try testing.expectEqualStrings(if (index < 2) "external.gcode" else "renamed.gcode", item.get("path").?.string);
        try testing.expectEqual(@as(i64, if (index == 3) 0 else if (index == 0) 4 else 8), item.get("size").?.integer);
        try testing.expectEqualStrings(if (index == 3) "" else "rw", item.get("permissions").?.string);
        if (index == 2) try testing.expectEqualStrings("external.gcode", change.get("source_item").?.object.get("path").?.string);
    }
}

test "file observer: recursive directory creation move and deletion reach the websocket" {
    const TestServer = @import("../testutil/server.zig").TestServer;
    const ws = @import("../testutil/ws_client.zig");
    const ts = try TestServer.init(testing.allocator);
    defer ts.stop();
    const client = try ws.connect(ts, testing.allocator);
    defer client.close();
    const dir = try Dir.cwd().openDir(ts.io, ts.app.file_ctx.findRoot("gcodes").?.path, .{});
    defer dir.close(ts.io);
    try dir.createDirPath(ts.io, "initial/nested");
    try ts.app.file_ctx.startObserver();
    const paths = [_][]const u8{ "initial/nested/a.gcode", "created", "created/b.gcode", "moved", "moved/b.gcode", "moved" };
    const actions = [_][]const u8{ "create_file", "create_dir", "create_file", "move_dir", "modify_file", "delete_dir" };
    for (paths, actions, 0..) |path, action, index| {
        switch (index) {
            0, 2, 4 => try dir.writeFile(ts.io, .{ .sub_path = path, .data = "G28\n" }),
            1 => try dir.createDirPath(ts.io, path),
            3 => try dir.rename("created", dir, path, ts.io),
            5 => try dir.deleteTree(ts.io, path),
            else => unreachable,
        }
        client.read_deadline = .fromNow(ts.io, .{ .raw = .fromSeconds(3), .clock = .awake });
        const frame = try client.readFrame();
        defer testing.allocator.free(frame.data);
        const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, frame.data, .{});
        defer parsed.deinit();
        const change = parsed.value.object.get("params").?.array.items[0].object;
        try testing.expectEqualStrings(action, change.get("action").?.string);
        try testing.expectEqualStrings(path, change.get("item").?.object.get("path").?.string);
        if (index == 3) try testing.expectEqualStrings("created", change.get("source_item").?.object.get("path").?.string);
    }
}

test "file observer: atomic replacement emits one final file and skips thumbnails and excludes" {
    const TestServer = @import("../testutil/server.zig").TestServer;
    const ws = @import("../testutil/ws_client.zig");
    const ts = try TestServer.init(testing.allocator);
    defer ts.stop();
    try ts.app.file_ctx.setExcludes("gcodes/excluded");
    const client = try ws.connect(ts, testing.allocator);
    defer client.close();
    const dir = try Dir.cwd().openDir(ts.io, ts.app.file_ctx.findRoot("gcodes").?.path, .{});
    defer dir.close(ts.io);
    try dir.createDirPath(ts.io, ".thumbs");
    try dir.createDirPath(ts.io, ".git");
    try dir.createDirPath(ts.io, "excluded");
    try ts.app.file_ctx.startObserver();
    try dir.writeFile(ts.io, .{ .sub_path = ".thumbs/a.png", .data = "png" });
    try dir.writeFile(ts.io, .{ .sub_path = ".git/config", .data = "git" });
    try dir.writeFile(ts.io, .{ .sub_path = "excluded/a.gcode", .data = "G28\n" });
    var atomic = try dir.createFileAtomic(ts.io, "final.gcode", .{ .replace = true });
    defer atomic.deinit(ts.io);
    try atomic.file.writeStreamingAll(ts.io, "G28\n");
    try atomic.replace(ts.io);
    client.read_deadline = .fromNow(ts.io, .{ .raw = .fromSeconds(3), .clock = .awake });
    const frame = try client.readFrame();
    defer testing.allocator.free(frame.data);
    const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, frame.data, .{});
    defer parsed.deinit();
    const change = parsed.value.object.get("params").?.array.items[0].object;
    try testing.expectEqualStrings("create_file", change.get("action").?.string);
    try testing.expectEqualStrings("final.gcode", change.get("item").?.object.get("path").?.string);
    ts.app.file_ctx.stopObserver();
    client.read_deadline = .fromNow(ts.io, .{ .raw = .fromMilliseconds(100), .clock = .awake });
    try testing.expectError(error.ReadFailed, client.readFrame());
}

test "file observer: bounded state checked links and disabled startup" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "root/child");
    try tmp.dir.createDirPath(io, "outside");
    try tmp.dir.symLink(io, "../outside", "root/escape", .{});
    try tmp.dir.symLink(io, "child", "root/alias", .{});
    try tmp.dir.symLink(io, ".", "root/cycle", .{});
    const root_path = try tmp.dir.realPathFileAlloc(io, "root", testing.allocator);
    defer testing.allocator.free(root_path);
    const roots = [_]file_roots.Root{.{ .name = "gcodes", .path = root_path, .full_access = true }};
    var ctx: @import("file_manager.zig").FileCtx = .{ .gpa = testing.allocator, .roots = &roots, .bus = null, .io = io };
    defer ctx.deinit();
    ctx.observer_kind = .none;
    try ctx.startObserver();
    try testing.expect(ctx.observer == null);
    const observer = try testing.allocator.create(file_observer.Observer);
    defer testing.allocator.destroy(observer);
    try observer.init(ctx.observerHost());
    defer observer.deinit();
    try testing.expectEqual(@as(usize, 2), observer.watch_count);
    try testing.expectError(error.ObserverOverflow, observer.process(.{ .wd = -1, .mask = file_observer.linux.IN.Q_OVERFLOW, .cookie = 0, .name = "" }));
    const root_wd = observer.watches[0].wd;
    try observer.process(.{ .wd = root_wd, .mask = file_observer.linux.IN.MOVE_SELF, .cookie = 0, .name = "" });
    try testing.expectEqual(@as(usize, 2), observer.watch_count);
    try testing.expect(!try observer.add(0, "escape"));
    const owned = try observer.ownPath("abc");
    defer observer.freePath(owned);
    const before = observer.path_bytes;
    observer.path_bytes = file_observer.max_owned_path_bytes;
    try testing.expectError(error.ObserverPathLimit, observer.ownPath("x"));
    observer.path_bytes = before;
    for (0..file_observer.max_pending) |index| {
        var buffer: [32]u8 = undefined;
        try observer.queue(.create_file, 0, try std.mem.print(&buffer, "file-{d}", .{index}), false, null);
    }
    try testing.expectError(error.ObserverPendingLimit, observer.queue(.create_file, 0, "overflow", false, null));
    try testing.expect(observer.timeout() == .none);
}

test "file observer: daemon worker cancels an idle native read" {
    const TestServer = @import("../testutil/server.zig").TestServer;
    const ts = try TestServer.init(testing.allocator);
    defer ts.stop();
    try ts.app.file_ctx.startObserver();
    try ts.app.file_ctx.startObserver();
    const start = file_observer.now(ts.io);
    ts.app.file_ctx.stopObserver();
    ts.app.file_ctx.stopObserver();
    try testing.expect(file_observer.now(ts.io) - start < 1000);
}

test "file observer: appends to an open read-only file wake nobody until it closes" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "logs");
    const log = try tmp.dir.createFile(io, "logs/klippy.log", .{});
    var open = true;
    defer if (open) log.close(io);
    const path = try tmp.dir.realPathFileAlloc(io, "logs", testing.allocator);
    defer testing.allocator.free(path);
    const roots = [_]file_roots.Root{.{ .name = "logs", .path = path, .full_access = false }};
    var ctx: FileCtx = .{ .gpa = testing.allocator, .roots = &roots, .bus = null, .io = io };
    defer ctx.deinit();
    const observer = try testing.allocator.create(file_observer.Observer);
    defer testing.allocator.destroy(observer);
    try observer.init(ctx.observerHost());
    defer observer.deinit();
    observer.active.store(true, .release);
    var buffer: [4096]u8 = undefined;
    try log.writeStreamingAll(io, "Stats 1.0\n");
    const soon: std.Io.Timeout = .{ .duration = .{ .raw = .fromMilliseconds(100), .clock = .awake } };
    try testing.expectError(error.Timeout, io.operateTimeout(.{ .file_read_streaming = .{ .file = observer.file, .data = &.{&buffer} } }, soon));
    log.close(io);
    open = false;
    const count = try observer.file.readStreaming(io, &.{&buffer});
    try observer.consume(buffer[0..count]);
    try testing.expectEqual(@as(usize, 1), observer.pending_count);
    try testing.expectEqual(file_observer.Action.modify_file, observer.pending[0].action);
    try testing.expectEqualStrings("klippy.log", observer.pending[0].path);
}

test "file observer: a renamed open file notifies after its completed write" {
    const TestServer = @import("../testutil/server.zig").TestServer;
    const ws = @import("../testutil/ws_client.zig");
    const ts = try TestServer.init(testing.allocator);
    defer ts.stop();
    const client = try ws.connect(ts, testing.allocator);
    defer client.close();
    try ts.app.file_ctx.startObserver();
    const dir = try Dir.cwd().openDir(ts.io, ts.app.file_ctx.findRoot("gcodes").?.path, .{});
    defer dir.close(ts.io);
    {
        const file = try dir.createFile(ts.io, "open.gcode", .{});
        defer file.close(ts.io);
        try file.writeStreamingAll(ts.io, "G28\n");
        try dir.rename("open.gcode", dir, "finished.gcode", ts.io);
        client.read_deadline = .fromNow(ts.io, .{ .raw = .fromMilliseconds(file_observer.bundle_ms + 100), .clock = .awake });
        try testing.expectError(error.ReadFailed, client.readFrame());
        try file.writeStreamingAll(ts.io, "G90\n");
    }
    client.read_deadline = .fromNow(ts.io, .{ .raw = .fromSeconds(3), .clock = .awake });
    const frame = try client.readFrame();
    defer testing.allocator.free(frame.data);
    const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, frame.data, .{});
    defer parsed.deinit();
    const change = parsed.value.object.get("params").?.array.items[0].object;
    try testing.expectEqualStrings("create_file", change.get("action").?.string);
    try testing.expectEqualStrings("finished.gcode", change.get("item").?.object.get("path").?.string);
    try testing.expectEqual(@as(i64, 8), change.get("item").?.object.get("size").?.integer);
}

test "file observer: live registered roots update watches and notify clients" {
    const TestServer = @import("../testutil/server.zig").TestServer;
    const ws = @import("../testutil/ws_client.zig");
    const ts = try TestServer.init(testing.allocator);
    defer ts.stop();
    const client = try ws.connect(ts, testing.allocator);
    defer client.close();
    try testing.expect(ts.app.file_ctx.observer == null);
    try ts.app.file_ctx.startObserver();
    for ([_][]const u8{ "first", "replacement" }) |base| {
        var path_buffer: [Dir.max_path_bytes]u8 = undefined;
        const path = try std.mem.print(&path_buffer, "{s}/klipper", .{base});
        const dir = try ts.tmp.dir.createDirPathOpen(ts.io, path, .{});
        defer dir.close(ts.io);
        try dir.createDirPath(ts.io, "config");
        try dir.createDirPath(ts.io, "docs");
        const absolute = try dir.realPathFileAlloc(ts.io, ".", testing.allocator);
        defer testing.allocator.free(absolute);
        ts.app.core.lock(ts.io);
        ts.app.registerKlipperRoots(absolute);
        ts.app.core.unlock(ts.io);
        for (0..2) |_| {
            client.read_deadline = .fromNow(ts.io, .{ .raw = .fromSeconds(3), .clock = .awake });
            const frame = try client.readFrame();
            defer testing.allocator.free(frame.data);
            const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, frame.data, .{});
            defer parsed.deinit();
            const change = parsed.value.object.get("params").?.array.items[0].object;
            try testing.expectEqualStrings("root_update", change.get("action").?.string);
            try testing.expectEqualStrings("", change.get("item").?.object.get("path").?.string);
        }
        try dir.writeFile(ts.io, .{ .sub_path = "docs/readme.txt", .data = "docs" });
        client.read_deadline = .fromNow(ts.io, .{ .raw = .fromSeconds(3), .clock = .awake });
        const frame = try client.readFrame();
        defer testing.allocator.free(frame.data);
        const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, frame.data, .{});
        defer parsed.deinit();
        const item = parsed.value.object.get("params").?.array.items[0].object.get("item").?.object;
        try testing.expectEqualStrings("docs", item.get("root").?.string);
        try testing.expectEqualStrings("readme.txt", item.get("path").?.string);
        try testing.expectEqualStrings("r", item.get("permissions").?.string);
    }
}

test "file observer: allocation failures release watched paths and pending sources" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "child");
    const path = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(path);
    const roots = [_]file_roots.Root{.{ .name = "gcodes", .path = path, .full_access = true }};
    const Harness = struct {
        fn run(alloc: std.mem.Allocator, root_slice: []const file_roots.Root) !void {
            var ctx: @import("file_manager.zig").FileCtx = .{ .gpa = alloc, .roots = root_slice, .bus = null, .io = testing.io };
            defer ctx.deinit();
            const observer = try alloc.create(file_observer.Observer);
            defer alloc.destroy(observer);
            try observer.init(ctx.observerHost());
            defer observer.deinit();
            try observer.queue(.create_file, 0, "file.gcode", false, null);
            try observer.queue(.move_file, 0, "moved.gcode", true, .{ .root = 0, .path = "source.gcode" });
        }
    };
    try testing.checkAllAllocationFailures(testing.allocator, Harness.run, .{&roots});
}

test "fuzz file observer: bounded native event decoding and coalescing" {
    const Ctx = struct {
        fn run(_: void, smith: *testing.Smith) !void {
            var tmp = testing.tmpDir(.{});
            defer tmp.cleanup();
            const root_path = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
            defer testing.allocator.free(root_path);
            const roots = [_]file_roots.Root{.{ .name = "gcodes", .path = root_path, .full_access = true }};
            var ctx: @import("file_manager.zig").FileCtx = .{ .gpa = testing.allocator, .roots = &roots, .bus = null, .io = testing.io };
            defer ctx.deinit();
            const observer = try testing.allocator.create(file_observer.Observer);
            defer testing.allocator.destroy(observer);
            try observer.init(ctx.observerHost());
            defer observer.deinit();
            try observer.updateRoot(0);
            observer.active.store(true, .release);
            try observer.consume(&.{});
            var bytes: [512]u8 = undefined;
            smith.bytesWithHash(&bytes, 0);
            // Half the iterations forge a well-formed record for the live
            // watch so consume/process/queue/flush actually run; pure
            // random bytes almost never pass Event.take + watch lookup.
            if (smith.value(bool) and observer.watch_count > 0 and bytes.len >= 32) {
                std.mem.writeInt(u32, bytes[0..4], @bitCast(observer.watches[0].wd), .native);
                const masks = [_]u32{ file_observer.linux.IN.CREATE, file_observer.linux.IN.MODIFY, file_observer.linux.IN.DELETE, file_observer.linux.IN.CLOSE_WRITE, file_observer.linux.IN.MOVED_FROM, file_observer.linux.IN.MOVED_TO, file_observer.linux.IN.CREATE | file_observer.linux.IN.ISDIR };
                std.mem.writeInt(u32, bytes[4..8], masks[smith.valueWithHash(u8, 9) % masks.len], .native);
                const name_len: u16 = @intCast(@min(bytes.len - @sizeOf(file_observer.linux.inotify_event), 32));
                std.mem.writeInt(u32, bytes[12..16], name_len, .native);
                if (name_len > 0) {
                    bytes[@sizeOf(file_observer.linux.inotify_event) + name_len - 1] = 0;
                    std.mem.replaceScalar(u8, bytes[@sizeOf(file_observer.linux.inotify_event) .. @sizeOf(file_observer.linux.inotify_event) + name_len - 1], '/', '_');
                }
                observer.consume(&bytes) catch |err| switch (err) {
                    error.InvalidEvent, error.ObserverOverflow, error.ObserverWatchLimit, error.ObserverPendingLimit, error.ObserverPathLimit => {},
                    else => return err,
                };
            }
            const data = &bytes;
            var input: []const u8 = data;
            while (file_observer.Event.take(&input) catch null) |event| {
                observer.process(event) catch |err| switch (err) {
                    error.ObserverOverflow, error.ObserverRootChanged => {},
                    else => return err,
                };
            }
            // The steps below start from an empty queue.
            while (observer.pending_count > 0) observer.freePending(observer.takePending(0));
            const path = if (data.len > 0 and data[0] & 1 == 0) "a.gcode" else "dir/b.gcode";
            try observer.queue(.create_file, 0, path, false, null);
            try observer.queue(.modify_file, 0, path, true, null);
            try observer.movedFrom(0, path, 1, false);
            try observer.movedTo(0, "renamed.gcode", 1, false);
            try testing.expectEqual(@as(usize, 1), observer.pending_count);
            try testing.expectEqual(file_observer.Action.create_file, observer.pending[0].action);
            try observer.queue(.delete_file, 0, "renamed.gcode", true, null);
            try testing.expectEqual(@as(usize, 0), observer.pending_count);
            try observer.movedFrom(0, "original.gcode", 2, false);
            try observer.movedTo(0, "intermediate.gcode", 2, false);
            try observer.movedFrom(0, "intermediate.gcode", 3, false);
            try observer.movedTo(0, "last.gcode", 3, false);
            try testing.expectEqualStrings("original.gcode", observer.pending[0].source.?.path);
            observer.freePending(observer.takePending(0));
            try observer.queue(.modify_file, 0, path, true, null);
            observer.pending[0].deadline = 0;
            try observer.flush();
            try testing.expectEqual(@as(usize, 0), observer.pending_count);
            try observer.queue(.create_dir, 0, "dir", true, null);
            try observer.queue(.create_file, 0, "dir/open.gcode", false, null);
            observer.pending[0].deadline = 0;
            try observer.flush();
            try testing.expect(observer.pending[0].deadline != null); // re-armed, not parked
            try observer.queue(.modify_file, 0, "dir/open.gcode", true, null);
            observer.pending[0].deadline = 0;
            try observer.flush();
            try testing.expectEqual(@as(usize, 0), observer.pending_count);
            try testing.expect(observer.path_bytes <= file_observer.max_owned_path_bytes);
            try observer.removeTree(0, "");
            var worker_ctx: @import("file_manager.zig").FileCtx = .{ .gpa = std.heap.smp_allocator, .roots = &roots, .bus = null, .io = testing.io };
            defer worker_ctx.deinit();
            try worker_ctx.startObserver();
            try worker_ctx.startObserver();
            worker_ctx.stopObserver();
            worker_ctx.stopObserver();
        }
    };
    try testing.fuzz({}, Ctx.run, .{});
}

test "file observer: startup watch limit fails without retaining partial state" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    for (0..file_observer.max_watches) |index| {
        var buffer: [32]u8 = undefined;
        try tmp.dir.createDirPath(testing.io, try std.mem.print(&buffer, "dir-{d}", .{index}));
    }
    const path = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(path);
    const roots = [_]file_roots.Root{.{ .name = "gcodes", .path = path, .full_access = true }};
    var ctx: @import("file_manager.zig").FileCtx = .{ .gpa = testing.allocator, .roots = &roots, .bus = null, .io = testing.io };
    defer ctx.deinit();
    try testing.expectError(error.ObserverWatchLimit, ctx.startObserver());
    try testing.expect(ctx.observer == null);
}

test "file observer: oversized gcodes root still watches config and keeps API events for gcodes" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tr = try TestRoots.init(a);
    defer tr.deinit();
    for (0..file_observer.max_watches) |index| {
        var buffer: [32]u8 = undefined;
        try tr.tmp.dir.createDirPath(testing.io, try std.mem.print(&buffer, "gcodes/dir-{d}", .{index}));
    }
    var c = tr.ctx();
    defer c.deinit();
    const observer = try testing.allocator.create(file_observer.Observer);
    defer testing.allocator.destroy(observer);
    try observer.init(c.observerHost());
    defer observer.deinit();
    observer.active.store(true, .release);
    try testing.expect(!observer.watchesRoot(0));
    try testing.expect(observer.watchesRoot(1));
    try testing.expect(observer.watch_count >= 1);
}

test "sizeI64 saturates above i64 max" {
    try testing.expectEqual(@as(i64, 42), sizeI64(42));
    try testing.expectEqual(std.math.maxInt(i64), sizeI64(std.math.maxInt(u64)));
}
