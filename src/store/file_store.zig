//! FileStore — an atomic-rename JSON DataStore backend.
//!
//! One file per namespace: `<dir>/<namespace>.json` holds a JSON object mapping
//! each top-level record key to its record value. `std.Io.File.Atomic` publishes
//! each complete namespace. Data is synced before replacement; failed writes
//! leave the previous namespace in place and clean up the temporary file.
//!
//! Pure Zig, no C dependency — the lean alternative to the SQLite backend for
//! deployments that don't need Moonraker `moonraker-sql.db` compatibility. The
//! dotted-key path semantics are shared with the other backends via
//! `datastore.zig` (`parseKey`/`getPath`/`insertPath`/`updatePath`/`deletePath`).

const std = @import("std");
const sort_strings = @import("../util/sort_strings.zig");
const json = std.json;
const ds = @import("datastore.zig");
const jv = @import("../json/value.zig");
const dir_sync = @import("../util/dir_sync.zig");
const Error = ds.Error;

pub const FileStore = struct {
    io: std.Io,
    dir: std.Io.Dir,
    /// Absolute path of `dir`, owned (smp_allocator); used to fsync the
    /// directory after an atomic rename publishes a namespace file.
    path: []const u8 = "",
    /// Serializes read-modify-write so concurrent inserts to one namespace can't
    /// lose updates. Required: `GET /server/database/item` and background
    /// workers reach the store outside the Core lock.
    mutex: std.Io.Mutex = .init,

    /// Per-namespace file size cap — bounds memory on a hostile/corrupt file.
    const max_file: usize = 64 * 1024 * 1024;
    /// Whole-backup cap: 64 records x max_file. On 32-bit targets
    /// `max_file * 64` overflows usize (2^32) at comptime, so express
    /// the product in u64 and clamp to the addressable maximum. The
    /// backup format bounds record count by EOF checks below, so a
    /// clamped cap on 32-bit still rejects oversized hostile files
    /// (they cannot address a >4 GiB buffer anyway).
    const max_backup: usize = @intCast(@min(@as(u64, max_file) * 64, @as(u64, std.math.maxInt(usize))));

    /// Open (creating if absent) the database directory.
    pub fn open(io: std.Io, dir_path: []const u8) !FileStore {
        const cwd = std.Io.Dir.cwd();
        const dir = try cwd.createDirPathOpen(io, dir_path, .{ .open_options = .{ .iterate = true } });
        errdefer dir.close(io);
        const abs = dir.realPathFileAlloc(io, ".", std.heap.smp_allocator) catch
            (std.heap.smp_allocator.dupe(u8, dir_path) catch return error.OutOfMemory);
        return .{ .io = io, .dir = dir, .path = abs };
    }

    pub fn deinit(self: *FileStore) void {
        self.dir.close(self.io);
        if (self.path.len > 0) std.heap.smp_allocator.free(self.path);
    }

    // --- namespace file load/save -----------------------------------------

    /// `<namespace>.json`, relative to the store directory. A namespace is
    /// request input, so a path separator or NUL is `InvalidKey`.
    fn fileName(arena: std.mem.Allocator, namespace: []const u8) Error![]const u8 {
        // Empty mirrors the SQLite CHECK(length(namespace) > 0); a
        // backslash is a separator on Windows-hosted tooling reading
        // the same directory, so reject it like '/'.
        if (namespace.len == 0 or std.mem.findAny(u8, namespace, "/\\\x00") != null) return Error.InvalidKey;
        return arena.print("{s}.json", .{namespace});
    }

    /// Read + parse a namespace's JSON object into `arena`. Empty when absent.
    fn load(self: *FileStore, arena: std.mem.Allocator, namespace: []const u8) Error!json.ObjectMap {
        const fname = try fileName(arena, namespace);
        const bytes = self.dir.readFileAlloc(self.io, fname, arena, .limited(max_file)) catch |e| switch (e) {
            error.FileNotFound => return .empty,
            else => return Error.BackendError,
        };
        const v = json.parseFromSliceLeaky(json.Value, arena, bytes, .{}) catch return Error.BackendError;
        return switch (v) {
            .object => |o| o,
            else => Error.BackendError,
        };
    }

    /// Serialize `obj` and write it to `<namespace>.json` atomically (temp+rename).
    fn save(self: *FileStore, arena: std.mem.Allocator, namespace: []const u8, obj: json.ObjectMap) Error!void {
        const fname = try fileName(arena, namespace);
        // A namespace without keys does not exist, as in the SQLite store.
        if (obj.count() == 0) {
            self.dir.deleteFile(self.io, fname) catch |err| switch (err) {
                error.FileNotFound => return,
                else => return Error.BackendError,
            };
            if (self.path.len > 0) dir_sync.syncDir(self.path, self.io) catch return Error.BackendError;
            return;
        }
        var aw: std.Io.Writer.Allocating = .init(arena);
        var jw: json.Stringify = .{ .writer = &aw.writer };
        // Same SIMD plain-ASCII fast path as the SQLite backend: this save
        // serializes the whole namespace file on every write.
        jw.write(jv.StringifyValue{ .value = .{ .object = obj } }) catch return Error.BackendError;
        const bytes = aw.written();
        // Never publish a namespace this backend could not load back:
        // load rejects max_file bytes and up, so such a file would brick every
        // later op on the namespace with BackendError. Refuse here,
        // before any temp file is created, leaving the old file intact.
        if (bytes.len >= max_file) return Error.BackendError;

        // Namespace files hold the same secrets as a backup (API key,
        // JWT seeds, password hashes), so publish owner-only regardless
        // of umask — mirroring backupDatabase. Without this a daemon
        // started under a permissive umask leaves every namespace
        // world-readable while the backup of the same data is 0600.
        var pending = self.dir.createFileAtomic(self.io, fname, .{ .replace = true, .permissions = .fromMode(0o600) }) catch return Error.BackendError;
        defer pending.deinit(self.io);
        pending.file.writeStreamingAll(self.io, bytes) catch return Error.BackendError;
        pending.file.sync(self.io) catch return Error.BackendError;
        pending.replace(self.io) catch return Error.BackendError;
        // fsync the directory so the rename itself survives power loss;
        // without it the new namespace file can vanish on reboot.
        if (self.path.len > 0) dir_sync.syncDir(self.path, self.io) catch return Error.BackendError;
    }

    // --- DataStore API (shared dotted-key path helpers) -------------------

    pub fn getItem(self: *FileStore, arena: std.mem.Allocator, namespace: [:0]const u8, key: anytype) Error!?json.Value {
        const pk = try ds.parseKey(key);
        const segs = pk.slice();
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        var obj = try self.load(arena, namespace);
        const record = obj.get(segs[0]) orelse return null;
        return ds.getPath(record, segs[1..]) catch |e| switch (e) {
            ds.Error.KeyNotFound => null,
            else => |other| other,
        };
    }

    pub fn insertItem(self: *FileStore, arena: std.mem.Allocator, namespace: [:0]const u8, key: anytype, value: json.Value) Error!void {
        const pk = try ds.parseKey(key);
        const segs = pk.slice();
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        var obj = try self.load(arena, namespace);
        var record: json.Value = .null;
        if (segs.len > 1) record = obj.get(segs[0]) orelse .{ .object = .empty };
        const new_record = try ds.insertPath(arena, record, segs[1..], value);
        obj.put(arena, try arena.dupe(u8, segs[0]), new_record) catch return Error.BackendError;
        try self.save(arena, namespace, obj);
    }

    pub fn updateItem(self: *FileStore, arena: std.mem.Allocator, namespace: [:0]const u8, key: anytype, value: json.Value) Error!void {
        const pk = try ds.parseKey(key);
        const segs = pk.slice();
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        var obj = try self.load(arena, namespace);
        const record = obj.get(segs[0]) orelse return Error.KeyNotFound;
        const new_record = try ds.updatePath(arena, record, segs[1..], value);
        obj.put(arena, try arena.dupe(u8, segs[0]), new_record) catch return Error.BackendError;
        try self.save(arena, namespace, obj);
    }

    pub fn deleteItem(self: *FileStore, arena: std.mem.Allocator, namespace: [:0]const u8, key: anytype) Error!json.Value {
        const pk = try ds.parseKey(key);
        const segs = pk.slice();
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        var obj = try self.load(arena, namespace);
        const record = obj.get(segs[0]) orelse return Error.KeyNotFound;
        const res = try ds.deletePath(record, segs[1..]);
        if (res.record) |new_record| {
            obj.put(arena, try arena.dupe(u8, segs[0]), new_record) catch return Error.BackendError;
        } else {
            _ = obj.swapRemove(segs[0]);
        }
        try self.save(arena, namespace, obj);
        return res.removed;
    }

    /// Bulk form of deleteItem for the whole `history` namespace: one
    /// deletion instead of load/save per job (the per-item
    /// loop in history delete-all rewrote the entire file N times).
    pub fn deleteAllHistoryJobs(self: *FileStore, arena: std.mem.Allocator) Error!void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        try self.save(arena, "history", .empty);
    }

    pub fn getNamespace(self: *FileStore, arena: std.mem.Allocator, namespace: [:0]const u8) Error!json.Value {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const obj = try self.load(arena, namespace);
        return .{ .object = obj };
    }

    /// History page over the `history` namespace file. The file still loads
    /// whole (one namespace file — no per-row store exists here), but callers
    /// get page semantics instead of a full namespace copy on each list
    /// request: keys are parsed once, sorted numerically, and only the
    /// selected page's values are returned (they borrow the loaded object in
    /// `arena`). Mirrors SqliteStore.getHistoryPage limits: start applies
    /// only with a positive limit; keys are hex ids.
    pub fn getHistoryPage(self: *FileStore, arena: std.mem.Allocator, page: ds.HistoryPage) Error!?[]ds.HistoryJob {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const obj = try self.load(arena, "history");
        const Entry = struct { key: []const u8, id: u64, val: json.Value };
        var entries: std.ArrayList(Entry) = .empty;
        // Pre-size to count (no realloc churn on a full history file).
        try entries.ensureTotalCapacityPrecise(arena, obj.count());
        var it = obj.iterator();
        while (it.next()) |kv| {
            const id = std.fmt.parseInt(u64, kv.key_ptr.*, 16) catch continue;
            // Canonical keys only, matching SqliteStore/MemStore pages: a
            // noncanonical spelling ("1", "0000001") of the same id would
            // otherwise appear twice and diverge from the sqlite backend.
            var canonical_buf: [16]u8 = undefined;
            const formatted = std.mem.print(&canonical_buf, "{X:0>6}", .{id}) catch continue;
            if (!std.mem.eql(u8, kv.key_ptr.*, formatted)) continue;
            try entries.append(arena, .{ .key = kv.key_ptr.*, .id = id, .val = kv.value_ptr.* });
        }
        std.sort.pdq(Entry, entries.items, page.ascending, struct {
            fn lt(ascending: bool, a: Entry, b: Entry) bool {
                return if (ascending) a.id < b.id else a.id > b.id;
            }
        }.lt);
        var selected = entries.items;
        if (page.limit > 0) {
            selected = selected[@min(std.math.lossyCast(usize, page.start), selected.len)..];
            selected = selected[0..@min(std.math.lossyCast(usize, page.limit), selected.len)];
        }
        const out = try arena.alloc(ds.HistoryJob, selected.len);
        for (out, selected) |*job, entry| job.* = .{ .key = entry.key, .val = entry.val };
        return out;
    }

    /// Largest hex job id in the `history` file. The one-file-per-namespace
    /// backend still parses the file (there is no per-row store), but the
    /// sort and page copy of getHistoryPage are skipped; callers needing only
    /// the maximum get the same O(file) floor as any load, without O(n log n).
    pub fn getHistoryMaxJobId(self: *FileStore, arena: std.mem.Allocator) Error!?u64 {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const obj = try self.load(arena, "history");
        var max_id: u64 = 0;
        var it = obj.iterator();
        while (it.next()) |kv| {
            const id = std.fmt.parseInt(u64, kv.key_ptr.*, 16) catch continue;
            if (id > max_id) max_id = id;
        }
        return max_id;
    }

    pub fn listNamespaces(self: *FileStore, arena: std.mem.Allocator) Error![][]const u8 {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        var out: std.ArrayList([]const u8) = .empty;
        var it = self.dir.iterate();
        while (it.next(self.io) catch return Error.BackendError) |entry| {
            const name = entry.name;
            // A namespace file is "<name>.json"; atomic-write temporaries have
            // no extension.
            if (!std.mem.endsWith(u8, name, ".json")) continue;
            const ns = name[0 .. name.len - ".json".len];
            try out.append(arena, try arena.dupe(u8, ns));
        }
        // Sorted: readdir order is filesystem-defined. Mirrors the SQLite
        // backend's ORDER BY so both backends return the same sequence
        // for the same logical contents.
        sort_strings.sort(out.items);
        return out.toOwnedSlice(arena);
    }

    // --- database.py maintenance: compact / backup / restore -------------
    // File backend has no pages to reclaim: compact sums live file sizes.
    // Backup writes one JSON manifest {"<ns>": <file bytes as string>} style
    // is avoided; instead dest is a directory-less archive file holding
    // concatenated namespace JSON objects separated by markers is fragile.
    // Simpler contract kept symmetric: backup/restore operate on a single
    // archive file whose format is:
    //   line 1: "phobos-db-backup-v1\n"
    //   then records: "<ns_len> <byte_len>\n<ns><bytes>" where bytes are the
    //   raw <ns>.json contents. Restore validates all records first, then
    //   atomically replaces each namespace file (save()), deleting live
    //   namespaces absent from the archive.

    const backup_magic = "phobos-db-backup-v1\n";

    fn dirSizeLocked(self: *FileStore) Error!i64 {
        var total: i64 = 0;
        var it = self.dir.iterate();
        while (it.next(self.io) catch return Error.BackendError) |entry| {
            if (!std.mem.endsWith(u8, entry.name, ".json")) continue;
            const st = self.dir.statFile(self.io, entry.name, .{}) catch return Error.BackendError;
            total += @intCast(st.size);
        }
        return total;
    }

    pub fn compactDatabase(self: *FileStore, arena: std.mem.Allocator) Error!ds.Compaction {
        _ = arena;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const size = try self.dirSizeLocked();
        return .{ .previous_size = size, .new_size = size };
    }

    pub fn backupDatabase(self: *FileStore, arena: std.mem.Allocator, dest_path: [:0]const u8) Error!void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        // Collect namespace names first (iterate copy under lock).
        var names: std.ArrayList([]const u8) = .empty;
        defer names.deinit(arena);
        var it = self.dir.iterate();
        while (it.next(self.io) catch return Error.BackendError) |entry| {
            if (!std.mem.endsWith(u8, entry.name, ".json")) continue;
            try names.append(arena, try arena.dupe(u8, entry.name[0 .. entry.name.len - ".json".len]));
        }
        std.sort.pdq([]const u8, names.items, {}, struct {
            fn lt(_: void, a: []const u8, b: []const u8) bool {
                return std.mem.order(u8, a, b) == .lt;
            }
        }.lt);
        var cwd = std.Io.Dir.cwd();
        var out = cwd.createFileAtomic(self.io, dest_path, .{ .replace = true, .permissions = .fromMode(0o600) }) catch return Error.BackendError;
        defer out.deinit(self.io);
        var buf: [8192]u8 = undefined;
        var w = out.file.writer(self.io, &buf);
        w.interface.writeAll(backup_magic) catch return Error.BackendError;
        for (names.items) |ns| {
            const fname = try fileName(arena, ns);
            const bytes = self.dir.readFileAlloc(self.io, fname, arena, .limited(max_file)) catch return Error.BackendError;
            // Refuse to publish a backup the daemon itself would reject
            // at restore: a torn/corrupt live namespace (non-object JSON)
            // must fail here, not be archived and reported as a good
            // backup that leaves the previous, restorable one as the
            // only fallback. Mirrors restoreDatabase validation.
            const v = json.parseFromSliceLeaky(json.Value, arena, bytes, .{}) catch return Error.BackendError;
            if (v != .object) return Error.BackendError;
            var hdr: [64]u8 = undefined;
            const h = std.mem.print(&hdr, "{d} {d}\n", .{ ns.len, bytes.len }) catch return Error.BackendError;
            w.interface.writeAll(h) catch return Error.BackendError;
            w.interface.writeAll(ns) catch return Error.BackendError;
            w.interface.writeAll(bytes) catch return Error.BackendError;
        }
        w.flush() catch return Error.BackendError;
        out.file.sync(self.io) catch return Error.BackendError;
        out.replace(self.io) catch return Error.BackendError;
        // fsync the destination directory so the published backup name
        // survives power loss (mirrors the SQLite backend).
        if (std.Io.Dir.path.dirname(dest_path)) |parent| {
            dir_sync.syncDir(parent, self.io) catch return Error.BackendError;
        }
    }

    pub fn restoreDatabase(self: *FileStore, arena: std.mem.Allocator, src_path: [:0]const u8) Error!ds.RestoreInfo {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        var cwd = std.Io.Dir.cwd();
        const data = cwd.readFileAlloc(self.io, src_path, arena, .limited(max_backup)) catch return Error.BackendError;
        if (!std.mem.startsWith(u8, data, backup_magic)) return Error.BackendError;
        var rest = data[backup_magic.len..];
        const Rec = struct { ns: []const u8, bytes: []const u8 };
        var recs: std.ArrayList(Rec) = .empty;
        defer recs.deinit(arena);
        var restored_names: std.ArrayList([]const u8) = .empty;
        defer restored_names.deinit(arena);
        while (rest.len > 0) {
            const nl = std.mem.findScalar(u8, rest, '\n') orelse return Error.BackendError;
            const hdr = rest[0..nl];
            var parts = std.mem.splitScalar(u8, hdr, ' ');
            const ns_len_s = parts.next() orelse return Error.BackendError;
            const byt_len_s = parts.next() orelse return Error.BackendError;
            if (parts.next() != null) return Error.BackendError;
            const ns_len = std.fmt.parseInt(usize, ns_len_s, 10) catch return Error.BackendError;
            const byt_len = std.fmt.parseInt(usize, byt_len_s, 10) catch return Error.BackendError;
            if (ns_len == 0 or ns_len > 4096 or byt_len >= max_file) return Error.BackendError;
            rest = rest[nl + 1 ..];
            if (rest.len < ns_len + byt_len) return Error.BackendError;
            const ns = rest[0..ns_len];
            const bytes = rest[ns_len .. ns_len + byt_len];
            // Validate namespace + JSON object before any mutation.
            _ = fileName(arena, ns) catch |err| return if (err == Error.InvalidKey) Error.BackendError else err;
            const v = json.parseFromSliceLeaky(json.Value, arena, bytes, .{}) catch return Error.BackendError;
            if (v != .object) return Error.BackendError;
            // A repeated namespace would apply twice and report twice;
            // reject the archive before any mutation.
            for (recs.items) |r| {
                if (std.mem.eql(u8, r.ns, ns)) return Error.BackendError;
            }
            try recs.append(arena, .{ .ns = try arena.dupe(u8, ns), .bytes = bytes });
            try restored_names.append(arena, try arena.dupe(u8, ns));
            rest = rest[ns_len + byt_len ..];
        }
        var existing: std.ArrayList([]const u8) = .empty;
        defer existing.deinit(arena);
        var it = self.dir.iterate();
        while (it.next(self.io) catch return Error.BackendError) |entry| {
            if (!std.mem.endsWith(u8, entry.name, ".json")) continue;
            try existing.append(arena, try arena.dupe(u8, entry.name[0 .. entry.name.len - ".json".len]));
        }
        // Replace archived namespaces first (each save is atomic), then
        // delete live namespaces absent from the archive: a failed save
        // must not leave the store missing data the archive never replaced.
        for (recs.items) |r| {
            const v2 = json.parseFromSliceLeaky(json.Value, arena, r.bytes, .{}) catch return Error.BackendError;
            try self.save(arena, r.ns, v2.object);
        }
        for (existing.items) |ns| {
            var present = false;
            for (recs.items) |r| if (std.mem.eql(u8, r.ns, ns)) {
                present = true;
                break;
            };
            if (!present) {
                const fname = try fileName(arena, ns);
                self.dir.deleteFile(self.io, fname) catch return Error.BackendError;
            }
        }
        // Deletions above must survive power loss too.
        if (self.path.len > 0) dir_sync.syncDir(self.path, self.io) catch return Error.BackendError;
        // The file backend's namespaces stand for the one SQL table.
        const tables = try arena.dupe([]const u8, &.{"namespace_store"});
        return .{ .restored_tables = tables, .restored_namespaces = try restored_names.toOwnedSlice(arena) };
    }

    // --- DataStore vtable adapter -----------------------------------------

    pub fn dataStore(self: *FileStore) ds.DataStore {
        return .{ .ctx = self, .vtable = &vtable };
    }

    const vtable: ds.VTable = .{
        .getItem = vtGetItem,
        .insertItem = vtInsertItem,
        .updateItem = vtUpdateItem,
        .deleteItem = vtDeleteItem,
        .listNamespaces = vtListNamespaces,
        .getNamespace = vtGetNamespace,
        .getHistoryPage = vtGetHistoryPage,
        .getHistoryMaxJobId = vtGetHistoryMaxJobId,
        .deleteAllHistoryJobs = vtDeleteAllHistoryJobs,
        .compactDatabase = vtCompactDatabase,
        .backupDatabase = vtBackupDatabase,
        .restoreDatabase = vtRestoreDatabase,
    };

    fn vtGetItem(ctx: *anyopaque, arena: std.mem.Allocator, namespace: [:0]const u8, key: ds.Key) Error!?json.Value {
        return getItem(@ptrCast(@alignCast(ctx)), arena, namespace, key);
    }
    fn vtInsertItem(ctx: *anyopaque, arena: std.mem.Allocator, namespace: [:0]const u8, key: ds.Key, value: json.Value) Error!void {
        return insertItem(@ptrCast(@alignCast(ctx)), arena, namespace, key, value);
    }
    fn vtUpdateItem(ctx: *anyopaque, arena: std.mem.Allocator, namespace: [:0]const u8, key: ds.Key, value: json.Value) Error!void {
        return updateItem(@ptrCast(@alignCast(ctx)), arena, namespace, key, value);
    }
    fn vtDeleteItem(ctx: *anyopaque, arena: std.mem.Allocator, namespace: [:0]const u8, key: ds.Key) Error!json.Value {
        return deleteItem(@ptrCast(@alignCast(ctx)), arena, namespace, key);
    }
    fn vtListNamespaces(ctx: *anyopaque, arena: std.mem.Allocator) Error![][]const u8 {
        return listNamespaces(@ptrCast(@alignCast(ctx)), arena);
    }
    fn vtGetNamespace(ctx: *anyopaque, arena: std.mem.Allocator, namespace: [:0]const u8) Error!json.Value {
        return getNamespace(@ptrCast(@alignCast(ctx)), arena, namespace);
    }
    fn vtGetHistoryPage(ctx: *anyopaque, arena: std.mem.Allocator, page: ds.HistoryPage) Error!?[]ds.HistoryJob {
        return getHistoryPage(@ptrCast(@alignCast(ctx)), arena, page);
    }
    fn vtGetHistoryMaxJobId(ctx: *anyopaque, arena: std.mem.Allocator) Error!?u64 {
        return getHistoryMaxJobId(@ptrCast(@alignCast(ctx)), arena);
    }
    fn vtDeleteAllHistoryJobs(ctx: *anyopaque, arena: std.mem.Allocator) Error!void {
        return deleteAllHistoryJobs(@ptrCast(@alignCast(ctx)), arena);
    }
    fn vtCompactDatabase(ctx: *anyopaque, arena: std.mem.Allocator) Error!ds.Compaction {
        return compactDatabase(@ptrCast(@alignCast(ctx)), arena);
    }
    fn vtBackupDatabase(ctx: *anyopaque, arena: std.mem.Allocator, dest_path: [:0]const u8) Error!void {
        return backupDatabase(@ptrCast(@alignCast(ctx)), arena, dest_path);
    }
    fn vtRestoreDatabase(ctx: *anyopaque, arena: std.mem.Allocator, src_path: [:0]const u8) Error!ds.RestoreInfo {
        return restoreDatabase(@ptrCast(@alignCast(ctx)), arena, src_path);
    }
};

// ===========================================================================
// Tests
// ===========================================================================

const testing = std.testing;

test "FileStore: insert / get / update / delete round-trip + persistence" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", a);

    {
        var fs = try FileStore.open(io, dir);
        defer fs.deinit();
        try fs.insertItem(a, "moonraker", "file_manager.metadata_version", .{ .integer = 3 });
        const got = (try fs.getItem(a, "moonraker", "file_manager.metadata_version")).?;
        try testing.expectEqual(@as(i64, 3), got.integer);
        // update
        try fs.updateItem(a, "moonraker", "file_manager.metadata_version", .{ .integer = 4 });
        try testing.expectEqual(@as(i64, 4), (try fs.getItem(a, "moonraker", "file_manager.metadata_version")).?.integer);
        // a string record + a whole-namespace read
        try fs.insertItem(a, "moonraker", "instance_id", .{ .string = "abc123" });
        const ns = try fs.getNamespace(a, "moonraker");
        try testing.expectEqualStrings("abc123", ns.object.get("instance_id").?.string);
        // Live namespace files are secret-bearing (same contents as a
        // backup), so they publish owner-only regardless of umask.
        const st = try fs.dir.statFile(io, "moonraker.json", .{});
        try testing.expectEqual(@as(u32, 0o600), @as(u32, @intCast(st.permissions.toMode() & 0o777)));
    }
    // Reopen: data persisted to disk (atomic rename committed it).
    {
        var fs = try FileStore.open(io, dir);
        defer fs.deinit();
        try testing.expectEqual(@as(i64, 4), (try fs.getItem(a, "moonraker", "file_manager.metadata_version")).?.integer);
        const removed = try fs.deleteItem(a, "moonraker", "instance_id");
        try testing.expectEqualStrings("abc123", removed.string);
        try testing.expect((try fs.getItem(a, "moonraker", "instance_id")) == null);
        // listNamespaces sees the namespace file (not the .tmp).
        const names = try fs.listNamespaces(a);
        var found = false;
        for (names) |n| if (std.mem.eql(u8, n, "moonraker")) {
            found = true;
        };
        try testing.expect(found);
    }
}

test "FileStore: missing key/namespace error/empty as expected" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", a);
    var fs = try FileStore.open(io, dir);
    defer fs.deinit();

    try testing.expect((try fs.getItem(a, "nope", "x")) == null);
    try testing.expectError(Error.KeyNotFound, fs.updateItem(a, "nope", "x", .{ .integer = 1 }));
    try testing.expectError(Error.KeyNotFound, fs.deleteItem(a, "nope", "x"));
    const empty = try fs.getNamespace(a, "nope");
    try testing.expectEqual(@as(usize, 0), empty.object.count());
}

test "FileStore: deleting the last key removes the namespace" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var fs = try FileStore.open(testing.io, try tmp.dir.realPathFileAlloc(testing.io, ".", a));
    defer fs.deinit();
    try fs.insertItem(a, "gone", "k", .{ .integer = 1 });
    try fs.insertItem(a, "history", "000001", .{ .integer = 1 });
    _ = try fs.deleteItem(a, "gone", "k");
    try fs.deleteAllHistoryJobs(a);
    try testing.expectEqual(@as(usize, 0), (try fs.listNamespaces(a)).len);
}

test "FileStore: a namespace cannot leave the database directory" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const dir = try std.Io.Dir.path.join(a, &.{ root, "db" });
    var fs = try FileStore.open(io, dir);
    defer fs.deinit();

    try testing.expectError(Error.InvalidKey, fs.insertItem(a, "../escape", "k", .{ .integer = 1 }));
    try testing.expectError(Error.InvalidKey, fs.getItem(a, "../escape", "k"));
    try testing.expectError(Error.InvalidKey, fs.getNamespace(a, "a/b"));
    try testing.expectError(error.FileNotFound, tmp.dir.access(io, "escape.json", .{}));
}

test "FileStore restore: round-trips, replaces, drops, rejects duplicates" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const dir = try std.Io.Dir.path.join(a, &.{ root, "db" });
    const dest = try std.Io.Dir.path.join(a, &.{ root, "snap" });
    const dest_z = try a.dupeSentinel(u8, dest, 0);
    var fs = try FileStore.open(io, dir);
    defer fs.deinit();
    try fs.insertItem(a, "keep", "k", .{ .integer = 1 });
    try fs.insertItem(a, "got", "k", .{ .integer = 2 });
    try fs.backupDatabase(a, dest_z);
    // Live store drifts: archived namespace replaced, live-only one dies on restore.
    try fs.insertItem(a, "keep", "k", .{ .integer = 9 });
    try fs.insertItem(a, "extra", "k", .{ .integer = 3 });
    const info = try fs.restoreDatabase(a, dest_z);
    try testing.expectEqual(@as(usize, 1), info.restored_tables.len);
    try testing.expectEqual(@as(usize, 2), info.restored_namespaces.len);
    try testing.expectEqual(@as(i64, 1), (try fs.getItem(a, "keep", "k")).?.integer);
    try testing.expect((try fs.getItem(a, "extra", "k")) == null);
    try testing.expectEqual(@as(usize, 0), (try fs.getNamespace(a, "extra")).object.count());
    // A hand-built archive repeating a namespace is rejected before mutation,
    // with existing data untouched.
    var dup: std.ArrayList(u8) = .empty;
    try dup.appendSlice(a, FileStore.backup_magic);
    const rec = "4 8\nkeep{\"k\":1}";
    try dup.appendSlice(a, rec);
    try dup.appendSlice(a, rec);
    const dup_path = try std.Io.Dir.path.join(a, &.{ root, "dup" });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = dup_path, .data = dup.items });
    try testing.expectError(Error.BackendError, fs.restoreDatabase(a, try a.dupeSentinel(u8, dup_path, 0)));
    try testing.expectEqual(@as(i64, 1), (try fs.getItem(a, "keep", "k")).?.integer);
}

test "FileStore: backup refuses a corrupt (non-object) namespace instead of publishing an unrestorable archive" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const dir = try std.Io.Dir.path.join(a, &.{ root, "db" });
    var fs = try FileStore.open(io, dir);
    defer fs.deinit();
    try fs.insertItem(a, "keep", "k", .{ .integer = 1 });
    // Corrupt the live namespace file directly (simulating torn/corrupt
    // on-disk state a previous crash or bad write left behind).
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = try std.Io.Dir.path.join(a, &.{ dir, "bad.json" }), .data = "[1,2,3]" });
    // A good backup taken before the corruption must stay the published
    // one: the failed backup must not replace it with an archive the
    // daemon's own restore would reject.
    const dest = try std.Io.Dir.path.join(a, &.{ root, "snap" });
    const dest_z = try a.dupeSentinel(u8, dest, 0);
    const before = blk: {
        const clean_dir = try std.Io.Dir.path.join(a, &.{ root, "clean" });
        var clean = try FileStore.open(io, clean_dir);
        defer clean.deinit();
        try clean.insertItem(a, "keep", "k", .{ .integer = 7 });
        try clean.backupDatabase(a, dest_z);
        break :blk try std.Io.Dir.cwd().readFileAlloc(io, dest, a, .limited(8192));
    };
    try testing.expectError(Error.BackendError, fs.backupDatabase(a, dest_z));
    const after = try std.Io.Dir.cwd().readFileAlloc(io, dest, a, .limited(8192));
    try testing.expectEqualSlices(u8, before, after);
}

test "FileStore: getHistoryMaxJobId returns the largest hex key" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", a);
    var fs = try FileStore.open(io, dir);
    defer fs.deinit();
    try testing.expectEqual(@as(?u64, 0), try fs.getHistoryMaxJobId(a));
    try fs.insertItem(a, "history", "00000A", .{ .object = .empty });
    try fs.insertItem(a, "history", "000002", .{ .object = .empty });
    try testing.expectEqual(@as(?u64, 10), try fs.getHistoryMaxJobId(a));
    try testing.expectEqual(@as(?u64, 10), try fs.dataStore().getHistoryMaxJobId(a));
}

test "FileStore: getHistoryPage pages hex keys in numeric order" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", a);
    var fs = try FileStore.open(io, dir);
    defer fs.deinit();

    // Non-hex meta key must be skipped; hex keys sort numerically, not lexically.
    try fs.insertItem(a, "history", "000002", .{ .integer = 2 });
    try fs.insertItem(a, "history", "00000A", .{ .integer = 10 });
    try fs.insertItem(a, "history", "000001", .{ .integer = 1 });
    try fs.insertItem(a, "history", "meta", .{ .integer = 99 });
    // Noncanonical spelling of id 1 must not duplicate it in the page.
    try fs.insertItem(a, "history", "1", .{ .integer = 111 });

    const desc = (try fs.getHistoryPage(a, .{ .limit = 2, .start = 0, .ascending = false })).?;
    try testing.expectEqual(@as(usize, 2), desc.len);
    try testing.expectEqualStrings("00000A", desc[0].key);
    try testing.expectEqualStrings("000002", desc[1].key);

    const asc_page = (try fs.getHistoryPage(a, .{ .limit = 1, .start = 1, .ascending = true })).?;
    try testing.expectEqual(@as(usize, 1), asc_page.len);
    try testing.expectEqualStrings("000002", asc_page[0].key);

    // limit<=0 returns all (start ignored), matching SqliteStore semantics.
    const all = (try fs.getHistoryPage(a, .{ .limit = 0, .start = 1, .ascending = true })).?;
    try testing.expectEqual(@as(usize, 3), all.len);
    try testing.expectEqualStrings("000001", all[0].key);

    // Interface dispatch reaches the same page.
    const via_vt = (try fs.dataStore().getHistoryPage(a, .{ .limit = 1, .start = 0, .ascending = true })).?;
    try testing.expectEqualStrings("000001", via_vt[0].key);
}

test "FileStore: deleteAllHistoryJobs clears the namespace in one save" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", a);
    var fs = try FileStore.open(io, dir);
    defer fs.deinit();
    try fs.insertItem(a, "history", "000001", .{ .integer = 1 });
    try fs.insertItem(a, "history", "000002", .{ .integer = 2 });
    try fs.insertItem(a, "other", "k", .{ .integer = 9 });
    try fs.dataStore().deleteAllHistoryJobs(a);
    try testing.expectEqual(@as(usize, 0), (try fs.getNamespace(a, "history")).object.count());
    try testing.expectEqual(@as(i64, 9), (try fs.getItem(a, "other", "k")).?.integer);
    // Idempotent on an already-empty namespace.
    try fs.dataStore().deleteAllHistoryJobs(a);
}

test "FileStore: empty and backslash namespaces rejected; over-cap save refused before write" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", a);
    var fs = try FileStore.open(io, dir);
    defer fs.deinit();
    // Empty namespace mirrors the SQLite length CHECK; backslash is a
    // path separator on some hosts reading the same directory.
    try testing.expectError(Error.InvalidKey, fs.insertItem(a, "", "k", .{ .integer = 1 }));
    try testing.expectError(Error.InvalidKey, fs.getItem(a, "", "k"));
    try testing.expectError(Error.InvalidKey, fs.insertItem(a, "a\\b", "k", .{ .integer = 1 }));
    // A namespace whose serialized form exceeds max_file (the load cap)
    // must be refused at save time, not published unloadable: the prior
    // value stays readable.
    try fs.insertItem(a, "big", "k", .{ .string = "before" });
    // {"k":"..."} around the string brings the file to exactly max_file.
    const huge = try a.alloc(u8, FileStore.max_file - "{\"k\":\"\"}".len);
    @memset(huge, 'x');
    try testing.expectError(Error.BackendError, fs.insertItem(a, "big", "k", .{ .string = huge }));
    try testing.expectEqualStrings("before", (try fs.getItem(a, "big", "k")).?.string);
}

test "FileStore restore: a namespace naming a path is a bad archive, not a bad request" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", a);
    var fs = try FileStore.open(testing.io, try std.Io.Dir.path.join(a, &.{ root, "db" }));
    defer fs.deinit();
    try fs.insertItem(a, "keep", "k", .{ .integer = 1 });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "crafted", .data = FileStore.backup_magic ++ "9 2\n../escape{}" });
    const src = try a.dupeSentinel(u8, try std.Io.Dir.path.join(a, &.{ root, "crafted" }), 0);
    try testing.expectError(Error.BackendError, fs.restoreDatabase(a, src));
    try testing.expectEqual(@as(i64, 1), (try fs.getItem(a, "keep", "k")).?.integer);
}

test "fuzz FileStore restore: mutated archives never crash or mutate on error" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            const io = testing.io;
            var tmp = testing.tmpDir(.{});
            defer tmp.cleanup();
            const root = try tmp.dir.realPathFileAlloc(io, ".", a);
            const dir = try std.Io.Dir.path.join(a, &.{ root, "db" });
            const dest = try std.Io.Dir.path.join(a, &.{ root, "snap" });
            const dest_z = try a.dupeSentinel(u8, dest, 0);
            var fs = try FileStore.open(io, dir);
            defer fs.deinit();
            try fs.insertItem(a, "keep", "k", .{ .integer = 41 });
            try fs.backupDatabase(a, dest_z);
            const valid = try std.Io.Dir.cwd().readFileAlloc(io, dest, a, .limited(8192));
            var bytes: [2048]u8 = undefined;
            @memset(&bytes, 0);
            @memcpy(bytes[0..valid.len], valid);
            const pos = smith.valueRangeAtMost(u16, 0, @intCast(bytes.len - 1));
            const span = smith.valueRangeAtMostWithHash(u16, 0, 24, 1);
            smith.bytesWithHash(bytes[pos..][0..span], 2);
            const len = if (smith.value(bool)) smith.valueRangeAtMost(u16, 0, @intCast(bytes.len)) else @as(u16, @intCast(valid.len));
            const crafted = bytes[0..len];
            const crafted_path = try std.Io.Dir.path.join(a, &.{ root, "crafted" });
            try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = crafted_path, .data = crafted });
            const src_z = try a.dupeSentinel(u8, crafted_path, 0);
            try fs.insertItem(a, "keep", "k", .{ .integer = 99 });
            try fs.insertItem(a, "extra", "k", .{ .integer = 3 });
            if (fs.restoreDatabase(a, src_z)) |info| {
                for (info.restored_namespaces) |ns| {
                    const ns_z = try a.dupeSentinel(u8, ns, 0);
                    _ = try fs.getNamespace(a, ns_z);
                }
            } else |err| {
                try testing.expectEqual(Error.BackendError, err);
                try testing.expectEqual(@as(i64, 99), (try fs.getItem(a, "keep", "k")).?.integer);
                try testing.expectEqual(@as(i64, 3), (try fs.getItem(a, "extra", "k")).?.integer);
            }
        }
    }.run, .{});
}

test "fuzz FileStore: arbitrary namespace/key stays inside the directory" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            const io = testing.io;
            var tmp = testing.tmpDir(.{ .iterate = true });
            defer tmp.cleanup();
            const root = try tmp.dir.realPathFileAlloc(io, ".", a);
            var fs = try FileStore.open(io, try std.Io.Dir.path.join(a, &.{ root, "db" }));
            defer fs.deinit();
            var nbuf: [16:0]u8 = @splat(0);
            const nn = smith.valueRangeAtMostWithHash(u32, 0, 16, 2);
            smith.bytesWithHash(nbuf[0..nn], 3);
            nbuf[nn] = 0;
            const ns = nbuf[0..nn :0];
            var kbuf: [48]u8 = undefined;
            const kn = smith.valueRangeAtMostWithHash(u32, 0, 48, 0);
            smith.bytesWithHash(kbuf[0..kn], 1);
            fs.insertItem(a, ns, kbuf[0..kn], .{ .integer = 7 }) catch {};
            _ = fs.getItem(a, ns, kbuf[0..kn]) catch {};
            _ = fs.getNamespace(a, ns) catch {};
            var it = tmp.dir.iterate();
            while (try it.next(io)) |entry| try testing.expectEqualStrings("db", entry.name);
        }
    }.run, .{});
}
