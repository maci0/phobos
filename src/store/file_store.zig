//! FileStore: an atomic-rename JSON DataStore backend.
//!
//! One file per namespace: `<dir>/<namespace>.json` holds a JSON object mapping
//! each top-level record key to its record value. `std.Io.File.Atomic` publishes
//! each complete namespace. Data is synced before replacement; failed writes
//! leave the previous namespace in place and clean up the temporary file.
//!
//! Pure Zig with no C dependency: the alternative to the SQLite backend for
//! deployments that don't need Moonraker `moonraker-sql.db` compatibility. The
//! dotted-key path semantics are shared with the other backends via
//! `datastore.zig` (`parseKey`/`getPath`/`insertPath`/`deletePath`).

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
    /// Absolute path of `dir`, owned (smp_allocator), for syncing it after a
    /// namespace file is replaced or deleted.
    path: []const u8,
    /// Serializes read-modify-write so concurrent inserts to one namespace can't
    /// lose updates. Required: `GET /server/database/item` and background
    /// workers reach the store outside the Core lock.
    mutex: std.Io.Mutex = .init,
    /// Bumped after any committed mutation to the `"database"` namespace or
    /// restore, so `DbCtx` can cache policy lists safely.
    policy_gen: std.atomic.Value(u64) = .init(0),

    /// Per-namespace file size cap: bounds memory on a hostile/corrupt file.
    const max_file: usize = 64 * 1024 * 1024;
    /// Whole-backup cap, clamped to what a 32-bit target can address.
    const max_backup: usize = @intCast(@min(@as(u64, max_file) * 64, @as(u64, std.math.maxInt(usize))));

    /// Open (creating if absent) the database directory.
    pub fn open(io: std.Io, dir_path: []const u8) !FileStore {
        const cwd = std.Io.Dir.cwd();
        const dir = try cwd.createDirPathOpen(io, dir_path, .{ .open_options = .{ .iterate = true } });
        errdefer dir.close(io);
        return .{ .io = io, .dir = dir, .path = try dir.realPathFileAlloc(io, ".", std.heap.smp_allocator) };
    }

    pub fn deinit(self: *FileStore) void {
        self.dir.close(self.io);
        std.heap.smp_allocator.free(self.path);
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

    /// Read and parse a namespace's JSON object into `arena`. Empty when absent.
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

    fn bumpPolicyIfDatabase(self: *FileStore, namespace: []const u8) void {
        if (std.mem.eql(u8, namespace, "database")) _ = self.policy_gen.fetchAdd(1, .release);
    }

    pub fn policyGeneration(self: *FileStore) u64 {
        return self.policy_gen.load(.acquire);
    }

    /// Store `obj` as the namespace's contents. An empty object deletes the
    /// file: a namespace without keys does not exist, as in the SQLite store.
    fn save(self: *FileStore, arena: std.mem.Allocator, namespace: []const u8, obj: json.ObjectMap) Error!void {
        if (obj.count() == 0) {
            try self.remove(arena, namespace);
            self.bumpPolicyIfDatabase(namespace);
            return;
        }
        var aw: std.Io.Writer.Allocating = .init(arena);
        var jw: json.Stringify = .{ .writer = &aw.writer };
        jw.write(jv.StringifyValue{ .value = .{ .object = obj } }) catch return Error.OutOfMemory;
        try self.publish(arena, namespace, aw.written());
        try self.syncDir();
        self.bumpPolicyIfDatabase(namespace);
    }

    /// Replace `<namespace>.json` atomically. The caller syncs the directory.
    fn publish(self: *FileStore, arena: std.mem.Allocator, namespace: []const u8, bytes: []const u8) Error!void {
        // `load` rejects a file of max_file bytes or more, so publishing one
        // would lock the namespace.
        if (bytes.len >= max_file) return Error.BackendError;
        const fname = try fileName(arena, namespace);
        // Owner-only regardless of umask: namespaces hold API keys, JWT seeds
        // and password hashes.
        var pending = self.dir.createFileAtomic(self.io, fname, .{ .replace = true, .permissions = .fromMode(0o600) }) catch return Error.BackendError;
        defer pending.deinit(self.io);
        pending.file.writeStreamingAll(self.io, bytes) catch return Error.BackendError;
        pending.file.sync(self.io) catch return Error.BackendError;
        pending.replace(self.io) catch return Error.BackendError;
    }

    fn remove(self: *FileStore, arena: std.mem.Allocator, namespace: []const u8) Error!void {
        self.dir.deleteFile(self.io, try fileName(arena, namespace)) catch |err| switch (err) {
            error.FileNotFound => return,
            else => return Error.BackendError,
        };
        try self.syncDir();
    }

    /// Without this a rename or deletion can be undone by a power loss.
    fn syncDir(self: *FileStore) Error!void {
        dir_sync.syncDir(self.path, self.io) catch return Error.BackendError;
    }

    /// Sorted, so both backends list the same sequence.
    fn namespaces(self: *FileStore, arena: std.mem.Allocator) Error![][]const u8 {
        var out: std.ArrayList([]const u8) = .empty;
        var it = self.dir.iterate();
        while (it.next(self.io) catch return Error.BackendError) |entry| {
            // Temporaries of an atomic write have no extension.
            const ns = std.mem.cutSuffix(u8, entry.name, ".json") orelse continue;
            try out.append(arena, try arena.dupe(u8, ns));
        }
        sort_strings.sort(out.items);
        return out.toOwnedSlice(arena);
    }

    // --- DataStore API (shared dotted-key path helpers) -------------------

    /// Parse `key` and load `namespace` (caller holds `self.mutex`).
    fn loadForKey(self: *FileStore, arena: std.mem.Allocator, namespace: [:0]const u8, key: anytype) Error!struct { pk: ds.ParsedKey, obj: json.ObjectMap } {
        const pk = try ds.parseKey(key);
        return .{ .pk = pk, .obj = try self.load(arena, namespace) };
    }

    pub fn getItem(self: *FileStore, arena: std.mem.Allocator, namespace: [:0]const u8, key: anytype) Error!?json.Value {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const loaded = try self.loadForKey(arena, namespace, key);
        const segs = loaded.pk.slice();
        const record = loaded.obj.get(segs[0]) orelse return null;
        return ds.getPath(record, segs[1..]) catch |e| switch (e) {
            ds.Error.KeyNotFound => null,
            else => |other| other,
        };
    }

    pub fn insertItem(self: *FileStore, arena: std.mem.Allocator, namespace: [:0]const u8, key: anytype, value: json.Value) Error!void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        var loaded = try self.loadForKey(arena, namespace, key);
        const segs = loaded.pk.slice();
        var record: json.Value = .null;
        if (segs.len > 1) record = loaded.obj.get(segs[0]) orelse .{ .object = .empty };
        const new_record = try ds.insertPath(arena, record, segs[1..], value);
        try loaded.obj.put(arena, segs[0], new_record);
        try self.save(arena, namespace, loaded.obj);
    }

    pub fn insertItems(self: *FileStore, arena: std.mem.Allocator, namespace: [:0]const u8, records: json.ObjectMap) Error!void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        var obj = try self.load(arena, namespace);
        for (records.keys(), records.values()) |key, value| try obj.put(arena, key, value);
        try self.save(arena, namespace, obj);
    }

    pub fn moveRecords(self: *FileStore, arena: std.mem.Allocator, namespace: [:0]const u8, old: []const u8, new: ?[]const u8) Error!void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const obj = try self.load(arena, namespace);
        var kept: json.ObjectMap = .empty;
        var moved: json.ObjectMap = .empty;
        for (obj.keys(), obj.values()) |key, value| {
            if (ds.pathBelow(key, old)) |rest| {
                try moved.put(arena, try arena.print("{s}{s}", .{ new orelse old, rest }), value);
            } else try kept.put(arena, key, value);
        }
        if (moved.count() == 0) return;
        if (new != null) for (moved.keys(), moved.values()) |key, value| try kept.put(arena, key, value);
        try self.save(arena, namespace, kept);
    }

    pub fn deleteItem(self: *FileStore, arena: std.mem.Allocator, namespace: [:0]const u8, key: anytype) Error!json.Value {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        var loaded = try self.loadForKey(arena, namespace, key);
        const segs = loaded.pk.slice();
        const record = loaded.obj.get(segs[0]) orelse return Error.KeyNotFound;
        const res = try ds.deletePath(record, segs[1..]);
        if (res.record) |new_record| {
            try loaded.obj.put(arena, segs[0], new_record);
        } else {
            _ = loaded.obj.swapRemove(segs[0]);
        }
        try self.save(arena, namespace, loaded.obj);
        return res.removed;
    }

    /// Bulk form of deleteItem for the whole `history` namespace.
    pub fn deleteAllHistoryJobs(self: *FileStore, arena: std.mem.Allocator) Error!void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        try self.remove(arena, "history");
    }

    pub fn getNamespace(self: *FileStore, arena: std.mem.Allocator, namespace: [:0]const u8) Error!json.Value {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const obj = try self.load(arena, namespace);
        return .{ .object = obj };
    }

    pub const readWhole = getNamespace;

    /// History page over the `history` namespace file. The whole file is still
    /// loaded, because this backend has no per-row store, but a list request
    /// does not get a copy of the whole namespace: keys are parsed once, sorted
    /// numerically, and only the selected page's values are returned (they
    /// borrow the loaded object in `arena`). Mirrors SqliteStore.getHistoryPage
    /// limits: start applies only with a positive limit; keys are hex ids.
    pub fn getHistoryPage(self: *FileStore, arena: std.mem.Allocator, page: ds.HistoryPage) Error!?[]ds.HistoryJob {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const obj = try self.load(arena, "history");
        const Entry = struct { key: []const u8, id: u64, val: json.Value };
        var entries: std.ArrayList(Entry) = .empty;
        // Reserve for every key, so that a full history file does not reallocate.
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
    /// sort and page copy of getHistoryPage are skipped. A caller that needs
    /// only the maximum pays O(file), as for any load, without O(n log n).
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
        return self.namespaces(arena);
    }

    // --- database.py maintenance: compact / backup / restore -------------
    // A backup is one archive file: `backup_magic`, then one record
    // "<ns_len> <byte_len>\n<ns><bytes>" per namespace, where bytes are the raw
    // contents of `<ns>.json`.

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
        var cwd = std.Io.Dir.cwd();
        var out = cwd.createFileAtomic(self.io, dest_path, .{ .replace = true, .permissions = .fromMode(0o600) }) catch return Error.BackendError;
        defer out.deinit(self.io);
        var buf: [8192]u8 = undefined;
        var w = out.file.writer(self.io, &buf);
        w.interface.writeAll(backup_magic) catch return Error.BackendError;
        for (try self.namespaces(arena)) |ns| {
            const fname = try fileName(arena, ns);
            const bytes = self.dir.readFileAlloc(self.io, fname, arena, .limited(max_file)) catch return Error.BackendError;
            // A corrupt namespace must fail here: restore would refuse the
            // archive after it had been reported as good.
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
        // Values borrow `data`, all validated before any mutation. An empty
        // value is a namespace without keys, which has no file.
        var records: std.array_hash_map.String([]const u8) = .empty;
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
            _ = fileName(arena, ns) catch |err| return if (err == Error.InvalidKey) Error.BackendError else err;
            const v = json.parseFromSliceLeaky(json.Value, arena, bytes, .{}) catch return Error.BackendError;
            if (v != .object) return Error.BackendError;
            const entry = try records.getOrPut(arena, ns);
            if (entry.found_existing) return Error.BackendError;
            entry.value_ptr.* = if (v.object.count() == 0) "" else bytes;
            rest = rest[ns_len + byt_len ..];
        }
        const existing = try self.namespaces(arena);
        // Replace first, delete last: a failed write must not leave the store
        // without data the archive never replaced.
        for (records.keys(), records.values()) |ns, bytes| {
            if (bytes.len > 0) try self.publish(arena, ns, bytes);
        }
        for (existing) |ns| {
            const archived = records.get(ns);
            if (archived == null or archived.?.len == 0) self.dir.deleteFile(self.io, try fileName(arena, ns)) catch return Error.BackendError;
        }
        try self.syncDir();
        _ = self.policy_gen.fetchAdd(1, .release);
        const tables = try arena.dupe([]const u8, &.{"namespace_store"});
        return .{ .restored_tables = tables, .restored_namespaces = records.keys() };
    }

    // --- DataStore vtable adapter -----------------------------------------

    pub fn dataStore(self: *FileStore) ds.DataStore {
        return .{ .ctx = self, .vtable = &vtable };
    }

    const vtable: ds.VTable = ds.vtableOf(FileStore);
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
        try fs.insertItem(a, "moonraker", "file_manager.metadata_version", .{ .integer = 4 });
        try testing.expectEqual(@as(i64, 4), (try fs.getItem(a, "moonraker", "file_manager.metadata_version")).?.integer);
        // A string record and a read of the whole namespace.
        try fs.insertItem(a, "moonraker", "instance_id", .{ .string = "abc123" });
        const ns = try fs.getNamespace(a, "moonraker");
        try testing.expectEqualStrings("abc123", ns.object.get("instance_id").?.string);
        // Live namespace files hold secrets (same contents as a backup), so only
        // the owner may read them, whatever the umask.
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

/// The records below as JSON, on either backend.
fn movedRecords(a: std.mem.Allocator, store: ds.DataStore, keys: []const []const u8, old: []const u8, new: ?[]const u8) ![]const u8 {
    var records: json.ObjectMap = .empty;
    for (keys, 0..) |key, i| try records.put(a, key, .{ .integer = @intCast(i) });
    try store.insertItems(a, "ns", records);
    try store.insertItem(a, "other", ds.Key{ .segments = &.{old} }, .{ .integer = 7 });
    try store.moveRecords(a, "ns", old, new);
    try testing.expectEqual(7, (try store.getItem(a, "other", ds.Key{ .segments = &.{old} })).?.integer);
    const left = (try store.getNamespace(a, "ns")).object;
    const names = try a.dupe([]const u8, left.keys());
    sort_strings.sort(names);
    var out: std.Io.Writer.Allocating = .init(a);
    for (names) |name| {
        try out.writer.print("{s}={d} ", .{ name, left.get(name).?.integer });
        _ = try store.deleteItem(a, "ns", ds.Key{ .segments = &.{name} });
    }
    return out.written();
}

test "moveRecords: moves or deletes a path with everything below it on both backends" {
    const SqliteStore = @import("sqlite_store.zig").SqliteStore;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var files = try FileStore.open(testing.io, try tmp.dir.realPathFileAlloc(testing.io, ".", a));
    defer files.deinit();
    var sqlite = try SqliteStore.open(testing.io, ":memory:");
    defer sqlite.deinit();
    const keys = [_][]const u8{ "a", "a-b", "a.g", "a/b.g", "a/c/\u{e9}.g", "a0", "b/b.g", "%", "z" };
    for ([_]ds.DataStore{ files.dataStore(), sqlite.dataStore() }) |store| {
        for ([_]struct { []const u8, ?[]const u8, []const u8 }{
            .{ "a", null, "%=7 a-b=1 a.g=2 a0=5 b/b.g=6 z=8 " },
            .{ "a", "b", "%=7 a-b=1 a.g=2 a0=5 b=0 b/b.g=3 b/c/\u{e9}.g=4 z=8 " },
            .{ "a/c/\u{e9}.g", "\u{e9}/x", "%=7 a=0 a-b=1 a.g=2 a/b.g=3 a0=5 b/b.g=6 z=8 \u{e9}/x=4 " },
            .{ "z", "a", "%=7 a=8 a-b=1 a.g=2 a/b.g=3 a/c/\u{e9}.g=4 a0=5 b/b.g=6 " },
            .{ "none", "a", "%=7 a=0 a-b=1 a.g=2 a/b.g=3 a/c/\u{e9}.g=4 a0=5 b/b.g=6 z=8 " },
        }) |case| try testing.expectEqualStrings(case[2], try movedRecords(a, store, &keys, case[0], case[1]));
    }
}

test "fuzz moveRecords: both backends agree" {
    const SqliteStore = @import("sqlite_store.zig").SqliteStore;
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *testing.Smith) anyerror!void {
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            var tmp = testing.tmpDir(.{});
            defer tmp.cleanup();
            var files = try FileStore.open(testing.io, try tmp.dir.realPathFileAlloc(testing.io, ".", a));
            defer files.deinit();
            var sqlite = try SqliteStore.open(testing.io, ":memory:");
            defer sqlite.deinit();
            const parts = [_][]const u8{ "a", "b", "a/b", "a/a", "a0", "a-", "\u{e9}", "\u{e9}/a" };
            var keys: [4][]const u8 = undefined;
            for (&keys, 0..) |*key, i| key.* = parts[smith.valueRangeAtMostWithHash(u8, 0, parts.len - 1, @intCast(i))];
            const old = parts[smith.valueRangeAtMostWithHash(u8, 0, parts.len - 1, 4)];
            const pick = smith.valueRangeAtMostWithHash(u8, 0, parts.len, 5);
            const new = if (pick < parts.len) parts[pick] else null;
            // A path does not move onto itself, below itself or onto its parent.
            if (new) |path| if (ds.pathBelow(path, old) != null or ds.pathBelow(old, path) != null) return;
            try testing.expectEqualStrings(
                try movedRecords(a, files.dataStore(), &keys, old, new),
                try movedRecords(a, sqlite.dataStore(), &keys, old, new),
            );
        }
    }.run, .{});
}

test "insertItems: replaces whole records on both backends and keeps the others" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var files = try FileStore.open(testing.io, try tmp.dir.realPathFileAlloc(testing.io, ".", a));
    defer files.deinit();
    var sqlite = try @import("sqlite_store.zig").SqliteStore.open(testing.io, ":memory:");
    defer sqlite.deinit();
    for ([_]ds.DataStore{ files.dataStore(), sqlite.dataStore() }) |store| {
        try store.insertItem(a, "ns", "kept", .{ .integer = 1 });
        try store.insertItem(a, "ns", "old", .{ .integer = 2 });
        var records: json.ObjectMap = .empty;
        try records.put(a, "old", .{ .bool = true });
        // Not split at the dot.
        try records.put(a, "new.key", .{ .integer = 3 });
        try store.insertItems(a, "ns", records);
        const stored = (try store.getNamespace(a, "ns")).object;
        try testing.expectEqual(@as(usize, 3), stored.count());
        try testing.expectEqual(@as(i64, 1), stored.get("kept").?.integer);
        try testing.expect(stored.get("old").?.bool);
        try testing.expectEqual(@as(i64, 3), stored.get("new.key").?.integer);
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
    // After the backup, change the archived namespace and add one. The restore must undo both.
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
    const rec = "4 7\nkeep{\"k\":1}";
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

test "FileStore restore: a namespace without keys gets no file" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", a);
    var fs = try FileStore.open(testing.io, try std.Io.Dir.path.join(a, &.{ root, "db" }));
    defer fs.deinit();
    try fs.insertItem(a, "live", "k", .{ .integer = 1 });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "snap", .data = FileStore.backup_magic ++ "4 2\nlive{}3 2\nnew{}4 7\nkeep{\"k\":1}" });
    _ = try fs.restoreDatabase(a, try std.Io.Dir.path.joinZ(a, &.{ root, "snap" }));
    const names = try fs.listNamespaces(a);
    try testing.expectEqual(@as(usize, 1), names.len);
    try testing.expectEqualStrings("keep", names[0]);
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
            const span = @min(smith.valueRangeAtMostWithHash(u16, 0, 24, 1), bytes.len - pos);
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
