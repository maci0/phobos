//! Namespaced KV DataStore mirroring `database.py` (`sqlite_store.zig`, `file_store.zig`).
//! Dotted paths: empty key/segment -> `InvalidKey`; insert creates intermediate objects
//! (non-object intermediate -> `NotAnObject`); delete removes empty records; absent/null key returns namespace.

const std = @import("std");
const json = std.json;
const sort_strings = @import("../util/sort_strings.zig");

/// Row cap for the debug `get_table` read (`server.database.get_table`):
/// a debug dump must not materialize an unbounded table (every history
/// row, say) into one response on any backend.
pub const max_table_rows: usize = 10000;

pub const Error = error{
    InvalidKey,
    KeyNotFound,
    NamespaceNotFound,
    /// `getTable` names no table the backend holds (Moonraker
    /// `get_table` raises `ServerError("Table <name> not found")`).
    TableNotFound,
    NotAnObject,
    OutOfMemory,
    BackendError,
};

/// Max dotted key segments (guards stack walking/fuzzing; real Moonraker keys are 2-4).
pub const max_key_segments = 16;

/// Array segments preserve literal dots, unlike a dotted string path.
pub const Key = union(enum) {
    dotted: []const u8,
    segments: []const []const u8,

    pub fn init(value: anytype) Key {
        return if (@TypeOf(value) == Key) value else .{ .dotted = value };
    }
};

/// Parsed dotted key: a list of non-empty segments. Backed by a caller-owned
/// fixed buffer to avoid allocation on the hot path.
pub const ParsedKey = struct {
    segments: [max_key_segments][]const u8 = undefined,
    len: usize = 0,

    pub fn slice(self: *const ParsedKey) []const []const u8 {
        return self.segments[0..self.len];
    }
};

/// Split a dotted key into segments, replicating database.py
/// `parse_namespace_key`. Returns `InvalidKey` for an empty key, an empty
/// segment (e.g. `a..b`, leading/trailing dot), or more than
/// `max_key_segments` segments.
pub fn parseKey(value: anytype) Error!ParsedKey {
    return switch (Key.init(value)) {
        .segments => |segments| blk: {
            if (segments.len == 0 or segments.len > max_key_segments) return Error.InvalidKey;
            for (segments) |segment| if (segment.len == 0) return Error.InvalidKey;
            var pk: ParsedKey = .{ .len = segments.len };
            @memcpy(pk.segments[0..segments.len], segments);
            break :blk pk;
        },
        .dotted => |key| blk: {
            if (key.len == 0) return Error.InvalidKey;
            var pk: ParsedKey = .{};
            var it = std.mem.splitScalar(u8, key, '.');
            while (it.next()) |seg| {
                if (seg.len == 0) return Error.InvalidKey;
                if (pk.len == max_key_segments) return Error.InvalidKey;
                pk.segments[pk.len] = seg;
                pk.len += 1;
            }
            break :blk pk;
        },
    };
}

/// The part of `key` after `old` when `key` is `old` or a path below it.
pub fn pathBelow(key: []const u8, old: []const u8) ?[]const u8 {
    const rest = std.mem.cutPrefix(u8, key, old) orelse return null;
    return if (rest.len == 0 or rest[0] == '/') rest else null;
}

/// Walk a dotted path (segments after the first) into a decoded JSON value.
/// Each intermediate step must be an object. Returns the addressed sub-value
/// (a borrow into `root`) or `KeyNotFound`.
pub fn getPath(root: json.Value, segments: []const []const u8) Error!json.Value {
    var cur = root;
    for (segments) |seg| {
        switch (cur) {
            .object => |obj| {
                cur = obj.get(seg) orelse return Error.KeyNotFound;
            },
            else => return Error.KeyNotFound,
        }
    }
    return cur;
}

/// Return pointer to `obj[field]`, inserting an empty object if absent (leaves non-object unchanged for caller to reject).
fn getOrCreateObject(
    alloc: std.mem.Allocator,
    obj: *json.ObjectMap,
    field: []const u8,
) Error!*json.Value {
    const dup = try alloc.dupe(u8, field);
    const gop = try obj.getOrPut(alloc, dup);
    if (gop.found_existing) {
        // The duped key is unused when the entry already exists.
        alloc.free(dup);
    } else {
        gop.value_ptr.* = .{ .object = .empty };
    }
    return gop.value_ptr;
}

/// Insert `value` at trailing `segments` inside `record` (empty `segments` replaces `record`;
/// creates missing intermediate objects; rejects non-object intermediates).
pub fn insertPath(
    alloc: std.mem.Allocator,
    record: json.Value,
    segments: []const []const u8,
    value: json.Value,
) Error!json.Value {
    if (segments.len == 0) return value;

    // Coerce record to an object (database.py overwrites non-dicts).
    var root: json.Value = switch (record) {
        .object => record,
        else => .{ .object = .empty },
    };

    var cur: *json.Value = &root;
    // Walk all but the final segment, creating intermediate objects.
    for (segments[0 .. segments.len - 1]) |seg| {
        switch (cur.*) {
            .object => |*obj| {
                cur = try getOrCreateObject(alloc, obj, seg);
            },
            else => return Error.NotAnObject,
        }
    }
    switch (cur.*) {
        .object => |*obj| (try getOrCreateObject(alloc, obj, segments[segments.len - 1])).* = value,
        else => return Error.NotAnObject,
    }
    return root;
}

/// Result of a dotted-path delete.
pub const DeleteResult = struct {
    /// The value that was removed (a borrow into the original record tree).
    removed: json.Value,
    /// The new top-level record after removal, or null if the record should
    /// be deleted entirely from the namespace.
    record: ?json.Value,
};

/// Delete the value at the dotted path within `record`. Mirrors database.py
/// `delete_item`: single-segment delete removes the whole record; nested
/// delete removes the leaf and keeps the record unless it became empty.
pub fn deletePath(
    record: json.Value,
    segments: []const []const u8,
) Error!DeleteResult {
    if (segments.len == 0) {
        // Whole record removed.
        return .{ .removed = record, .record = null };
    }
    if (record != .object) return Error.KeyNotFound;
    var root = record;
    var cur: *json.Value = &root;
    for (segments[0 .. segments.len - 1]) |seg| {
        switch (cur.*) {
            .object => |obj| {
                cur = obj.getPtr(seg) orelse return Error.KeyNotFound;
            },
            else => return Error.KeyNotFound,
        }
    }
    switch (cur.*) {
        .object => |*obj| {
            const last = segments[segments.len - 1];
            const removed = obj.get(last) orelse return Error.KeyNotFound;
            _ = obj.orderedRemove(last);
            // If the top-level record is now empty, drop it entirely
            // (database.py: remove_record = False if record else True).
            const drop = root == .object and root.object.count() == 0;
            return .{ .removed = removed, .record = if (drop) null else root };
        },
        else => return Error.KeyNotFound,
    }
}

// --- DataStore interface (vtable) ---

pub const HistoryJob = struct { key: []const u8, val: json.Value };
pub const HistoryPage = struct { limit: i64, start: i64, ascending: bool };
pub const HistoryFilter = struct {
    limit: i64,
    start: i64,
    ascending: bool,
    since: f64 = -1.0,
    before: f64 = -1.0,
};
pub const RawItemResult = union(enum) {
    json: []const u8,
    not_found,
    fallback,
};
pub const RawHistoryRow = struct {
    job_id: []const u8,
    filename: []const u8,
    status: []const u8,
    user: []const u8,
    start_time: f64,
    end_time: ?f64,
    print_duration: f64,
    total_duration: f64,
    filament_used: f64,
    metadata_json: []const u8,
    auxiliary_data_json: []const u8,
};
pub const RawKvJob = struct {
    key: []const u8,
    raw_json: []const u8,
};
pub const RawHistoryPage = union(enum) {
    rows: []RawHistoryRow,
    kv: []RawKvJob,
    fallback,
};

/// Minimal projection of a `file_metadata` record needed by `HistoryCtx.findFileJobs`.
pub const FileMetadataJob = struct {
    filename: []const u8,
    modified: f64,
    start_time: f64,
    job_id: []const u8,
};

/// Result of a VACUUM compact (Moonraker `compact_database`).
pub const Compaction = struct { previous_size: i64, new_size: i64 };

/// Result of a restore (Moonraker `restore_database`): the backup's tables
/// and namespaces.
pub const RestoreInfo = struct {
    restored_tables: []const []const u8,
    restored_namespaces: []const []const u8,
};

pub const VTable = struct {
    getItem: *const fn (ctx: *anyopaque, arena: std.mem.Allocator, namespace: [:0]const u8, key: Key) Error!?json.Value,
    insertItem: *const fn (ctx: *anyopaque, arena: std.mem.Allocator, namespace: [:0]const u8, key: Key, value: json.Value) Error!void,
    deleteItem: *const fn (ctx: *anyopaque, arena: std.mem.Allocator, namespace: [:0]const u8, key: Key) Error!json.Value,
    /// Optional replacement of several whole records in one atomic write.
    insertItems: ?*const fn (ctx: *anyopaque, arena: std.mem.Allocator, namespace: [:0]const u8, records: json.ObjectMap) Error!void = null,
    /// Sorted.
    listNamespaces: *const fn (ctx: *anyopaque, arena: std.mem.Allocator) Error![][]const u8,
    getNamespace: *const fn (ctx: *anyopaque, arena: std.mem.Allocator, namespace: [:0]const u8) Error!json.Value,
    /// Optional; the in-memory test store has no such operation.
    moveRecords: ?*const fn (ctx: *anyopaque, arena: std.mem.Allocator, namespace: [:0]const u8, old: []const u8, new: ?[]const u8) Error!void = null,
    /// Optional; for a backend that reads the whole namespace on every `getItem`.
    readWhole: ?*const fn (ctx: *anyopaque, arena: std.mem.Allocator, namespace: [:0]const u8) Error!json.Value = null,
    /// Optional unfiltered history page. Null selects the namespace fallback.
    getHistoryPage: ?*const fn (ctx: *anyopaque, arena: std.mem.Allocator, page: HistoryPage) Error!?[]HistoryJob = null,
    /// Optional zero-DOM single-segment raw JSON item fetch.
    getItemRaw: ?*const fn (ctx: *anyopaque, arena: std.mem.Allocator, namespace: [:0]const u8, key: []const u8) Error!RawItemResult = null,
    /// Optional zero-DOM history page (with optional SQLite since/before filter pushdown).
    getHistoryPageRaw: ?*const fn (ctx: *anyopaque, arena: std.mem.Allocator, filter: HistoryFilter) Error!RawHistoryPage = null,
    /// Optional fast probe for any `in_progress` history job so startup can skip full-table JSON decode.
    hasInProgressHistoryJobs: ?*const fn (ctx: *anyopaque) Error!bool = null,
    /// Optional zero-DOM projection of `file_metadata` job links for `HistoryCtx.findFileJobs`.
    getFileMetadataJobs: ?*const fn (ctx: *anyopaque, arena: std.mem.Allocator) Error![]FileMetadataJob = null,
    /// Optional largest numeric job id in `history`. Null selects the
    /// namespace-scan fallback in history.nextJobId, which otherwise would
    /// decode every job record on each print start (O(history) per job).
    getHistoryMaxJobId: ?*const fn (ctx: *anyopaque, arena: std.mem.Allocator) Error!?u64 = null,
    /// Optional bulk delete of all `history` records (KV + `job_history`) in one write; null falls back to per-item delete.
    deleteAllHistoryJobs: ?*const fn (ctx: *anyopaque, arena: std.mem.Allocator) Error!void = null,
    /// Optional VACUUM compact / backup / restore (database.py). Null on
    /// backends without a native equivalent; the file backend implements
    /// all three over its per-namespace JSON files.
    compactDatabase: ?*const fn (ctx: *anyopaque, arena: std.mem.Allocator) Error!Compaction = null,
    backupDatabase: ?*const fn (ctx: *anyopaque, arena: std.mem.Allocator, dest_path: [:0]const u8) Error!void = null,
    restoreDatabase: ?*const fn (ctx: *anyopaque, arena: std.mem.Allocator, src_path: [:0]const u8) Error!RestoreInfo = null,
    /// Optional debug `get_table` hook (bounded by `row_cap`, 0 = unbounded); null falls back to synthesized `namespace_store`.
    getTable: ?*const fn (ctx: *anyopaque, arena: std.mem.Allocator, table_name: []const u8, row_cap: usize) Error![]json.Value = null,
    /// Optional monotonic generation bumped whenever the `"database"`
    /// namespace is mutated (insertItem/insertItems/deleteItem/moveRecords/
    /// restoreDatabase). Null disables policy caching in `DbCtx`.
    policyGeneration: ?*const fn (ctx: *anyopaque) u32 = null,
};

/// The vtable that calls the public methods of `Backend` named like the operations.
/// An optional operation the backend does not have stays null.
pub fn vtableOf(comptime Backend: type) VTable {
    var table: VTable = undefined;
    inline for (@typeInfo(VTable).@"struct".field_names) |name|
        @field(table, name) = if (@hasDecl(Backend, name)) erased(Backend, name) else null;
    return table;
}

fn Operation(comptime name: []const u8) type {
    const Field = @FieldType(VTable, name);
    return switch (@typeInfo(Field)) {
        .optional => |optional| optional.child,
        else => Field,
    };
}

fn erased(comptime Backend: type, comptime name: []const u8) Operation(name) {
    const signature = @typeInfo(@typeInfo(Operation(name)).pointer.child).@"fn";
    const P = signature.param_types;
    const Return = signature.return_type.?;
    const method = @field(Backend, name);
    const call = struct {
        fn with0(ctx: *anyopaque) Return {
            return method(@as(*Backend, @ptrCast(@alignCast(ctx))));
        }
        fn with1(ctx: *anyopaque, a: P[1].?) Return {
            return method(@as(*Backend, @ptrCast(@alignCast(ctx))), a);
        }
        fn with2(ctx: *anyopaque, a: P[1].?, b: P[2].?) Return {
            return method(@as(*Backend, @ptrCast(@alignCast(ctx))), a, b);
        }
        fn with3(ctx: *anyopaque, a: P[1].?, b: P[2].?, d: P[3].?) Return {
            return method(@as(*Backend, @ptrCast(@alignCast(ctx))), a, b, d);
        }
        fn with4(ctx: *anyopaque, a: P[1].?, b: P[2].?, d: P[3].?, e: P[4].?) Return {
            return method(@as(*Backend, @ptrCast(@alignCast(ctx))), a, b, d, e);
        }
    };
    return switch (P.len) {
        1 => call.with0,
        2 => call.with1,
        3 => call.with2,
        4 => call.with3,
        5 => call.with4,
        else => comptime unreachable,
    };
}

/// A DataStore is a backend-agnostic handle to a namespaced JSON store. Each
/// backend (SQLite / file) provides one via `dataStore()`. All ops allocate
/// results in the supplied `arena`.
pub const DataStore = struct {
    ctx: *anyopaque,
    vtable: *const VTable,

    pub fn getItem(self: DataStore, arena: std.mem.Allocator, namespace: [:0]const u8, key: anytype) Error!?json.Value {
        return self.vtable.getItem(self.ctx, arena, namespace, Key.init(key));
    }
    pub fn insertItem(self: DataStore, arena: std.mem.Allocator, namespace: [:0]const u8, key: anytype, value: json.Value) Error!void {
        return self.vtable.insertItem(self.ctx, arena, namespace, Key.init(key), value);
    }
    /// Replace whole records of one namespace. Both real backends store all or
    /// none; one without the operation writes them in turn. Keys are not split
    /// at dots.
    pub fn insertItems(self: DataStore, arena: std.mem.Allocator, namespace: [:0]const u8, records: json.ObjectMap) Error!void {
        if (self.vtable.insertItems) |op| return op(self.ctx, arena, namespace, records);
        for (records.keys(), records.values()) |key, value| try self.insertItem(arena, namespace, Key{ .segments = &.{key} }, value);
    }
    pub fn deleteItem(self: DataStore, arena: std.mem.Allocator, namespace: [:0]const u8, key: anytype) Error!json.Value {
        return self.vtable.deleteItem(self.ctx, arena, namespace, Key.init(key));
    }
    /// Rename `old` and `old/...` records to `new` (null deletes) in one write; not for `history` (migrated tables).
    pub fn moveRecords(self: DataStore, arena: std.mem.Allocator, namespace: [:0]const u8, old: []const u8, new: ?[]const u8) Error!void {
        const op = self.vtable.moveRecords orelse return Error.BackendError;
        return op(self.ctx, arena, namespace, old, new);
    }
    pub fn listNamespaces(self: DataStore, arena: std.mem.Allocator) Error![][]const u8 {
        return self.vtable.listNamespaces(self.ctx, arena);
    }
    pub fn getNamespace(self: DataStore, arena: std.mem.Allocator, namespace: [:0]const u8) Error!json.Value {
        return self.vtable.getNamespace(self.ctx, arena, namespace);
    }
    /// The whole namespace when reading single records of it costs as much each,
    /// else null.
    pub fn readWhole(self: DataStore, arena: std.mem.Allocator, namespace: [:0]const u8) Error!?json.Value {
        const op = self.vtable.readWhole orelse return null;
        return try op(self.ctx, arena, namespace);
    }
    pub fn getHistoryPage(self: DataStore, arena: std.mem.Allocator, page: HistoryPage) Error!?[]HistoryJob {
        const get_page = self.vtable.getHistoryPage orelse return null;
        return get_page(self.ctx, arena, page);
    }
    pub fn getItemRaw(self: DataStore, arena: std.mem.Allocator, namespace: [:0]const u8, key: []const u8) Error!RawItemResult {
        const op = self.vtable.getItemRaw orelse return .fallback;
        return op(self.ctx, arena, namespace, key);
    }
    pub fn getHistoryPageRaw(self: DataStore, arena: std.mem.Allocator, filter: HistoryFilter) Error!RawHistoryPage {
        const op = self.vtable.getHistoryPageRaw orelse return .fallback;
        return op(self.ctx, arena, filter);
    }
    /// Null when backend lacks a fast probe (caller scans all jobs).
    pub fn hasInProgressHistoryJobs(self: DataStore) Error!?bool {
        const op = self.vtable.hasInProgressHistoryJobs orelse return null;
        return try op(self.ctx);
    }
    /// Null when backend lacks a zero-DOM projection (caller falls back to `readWhole`).
    pub fn getFileMetadataJobs(self: DataStore, arena: std.mem.Allocator) Error!?[]FileMetadataJob {
        const op = self.vtable.getFileMetadataJobs orelse return null;
        return try op(self.ctx, arena);
    }
    pub fn getHistoryMaxJobId(self: DataStore, arena: std.mem.Allocator) Error!?u64 {
        const get_max = self.vtable.getHistoryMaxJobId orelse return null;
        return get_max(self.ctx, arena);
    }
    /// Delete every job record in `history`. Backends without a native
    /// bulk delete fall back to deleting each listed key, but still skip
    /// keys with no record (KeyNotFound) rather than failing the batch.
    pub fn deleteAllHistoryJobs(self: DataStore, arena: std.mem.Allocator) Error!void {
        if (self.vtable.deleteAllHistoryJobs) |op| return op(self.ctx, arena);
        const ns_obj = try self.getNamespace(arena, "history");
        if (ns_obj != .object) return;
        var it = ns_obj.object.iterator();
        while (it.next()) |kv| {
            _ = self.deleteItem(arena, "history", kv.key_ptr.*) catch |err| switch (err) {
                Error.KeyNotFound => continue,
                else => return err,
            };
        }
    }
    pub fn compactDatabase(self: DataStore, arena: std.mem.Allocator) Error!?Compaction {
        const op = self.vtable.compactDatabase orelse return null;
        return try op(self.ctx, arena);
    }
    pub fn backupDatabase(self: DataStore, arena: std.mem.Allocator, dest_path: [:0]const u8) Error!?void {
        const op = self.vtable.backupDatabase orelse return null;
        try op(self.ctx, arena, dest_path);
        return {};
    }
    pub fn restoreDatabase(self: DataStore, arena: std.mem.Allocator, src_path: [:0]const u8) Error!?RestoreInfo {
        const op = self.vtable.restoreDatabase orelse return null;
        return try op(self.ctx, arena, src_path);
    }
    /// Return all rows of `table_name` (synthesizes `namespace_store` on non-SQL backends;
    /// fails with `BackendError` if exceeding `row_cap`, 0 = unbounded).
    pub fn getTable(self: DataStore, arena: std.mem.Allocator, table_name: []const u8, row_cap: usize) Error![]json.Value {
        if (self.vtable.getTable) |op| return op(self.ctx, arena, table_name, row_cap);
        if (!std.mem.eql(u8, table_name, "namespace_store")) return Error.TableNotFound;
        const namespaces = try self.listNamespaces(arena);
        var rows: std.ArrayList(json.Value) = .empty;
        for (namespaces) |ns| {
            // Never surface credentials from fallback table dumps (matches SqliteStore).
            if (std.mem.eql(u8, ns, "authorized_users")) continue;
            const records = try self.getNamespace(arena, try arena.dupeSentinel(u8, ns, 0));
            if (records != .object) continue;
            const keys = try arena.dupe([]const u8, records.object.keys());
            sort_strings.sort(keys);
            for (keys) |key| {
                if (row_cap > 0 and rows.items.len >= row_cap) return Error.BackendError;
                var row: json.ObjectMap = .empty;
                try row.put(arena, "namespace", .{ .string = ns });
                try row.put(arena, "key", .{ .string = key });
                try row.put(arena, "value", records.object.get(key).?);
                try rows.append(arena, .{ .object = row });
            }
        }
        return rows.toOwnedSlice(arena);
    }
    /// Monotonic generation bumped when the `"database"` namespace is mutated,
    /// or null if the backend does not track it.
    pub fn policyGeneration(self: DataStore) ?u32 {
        const op = self.vtable.policyGeneration orelse return null;
        return op(self.ctx);
    }
};

// --- Tests ---

const testing = std.testing;

/// Minimal in-memory DataStore impl used to exercise the vtable dispatch
/// without a real backend. Stores a single namespace's single key.
const MemStore = struct {
    last_key: []const u8 = "",
    last_value: json.Value = .null,

    const vtable = vtableOf(MemStore);
    fn dataStore(self: *MemStore) DataStore {
        return .{ .ctx = self, .vtable = &vtable };
    }
    pub fn getItem(ctx: *anyopaque, _: std.mem.Allocator, _: [:0]const u8, request_key: Key) Error!?json.Value {
        const key = request_key.dotted;
        const self: *MemStore = @ptrCast(@alignCast(ctx));
        if (std.mem.eql(u8, key, self.last_key)) return self.last_value;
        return null;
    }
    pub fn insertItem(ctx: *anyopaque, _: std.mem.Allocator, _: [:0]const u8, request_key: Key, value: json.Value) Error!void {
        const key = request_key.dotted;
        const self: *MemStore = @ptrCast(@alignCast(ctx));
        self.last_key = key;
        self.last_value = value;
    }
    pub fn deleteItem(ctx: *anyopaque, _: std.mem.Allocator, _: [:0]const u8, _: Key) Error!json.Value {
        const self: *MemStore = @ptrCast(@alignCast(ctx));
        self.last_key = "";
        return self.last_value;
    }
    pub fn listNamespaces(_: *anyopaque, arena: std.mem.Allocator) Error![][]const u8 {
        return arena.alloc([]const u8, 0);
    }
    pub fn getNamespace(_: *anyopaque, _: std.mem.Allocator, _: [:0]const u8) Error!json.Value {
        return .{ .object = .empty };
    }
};

test "DataStore interface dispatch routes through the vtable" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var mem: MemStore = .{};
    const store = mem.dataStore();

    try store.insertItem(a, "ns", "k", .{ .integer = 11 });
    const got = (try store.getItem(a, "ns", "k")).?;
    try testing.expectEqual(@as(i64, 11), got.integer);
    try testing.expect((try store.getItem(a, "ns", "other")) == null);
    const ns = try store.listNamespaces(a);
    try testing.expectEqual(@as(usize, 0), ns.len);
}

test "vtableOf: optional operations the backend lacks are null" {
    const table = MemStore.vtable;
    try testing.expect(table.getHistoryPage == null and table.getTable == null);
    var mem: MemStore = .{};
    try table.insertItem(&mem, testing.allocator, "ns", .init("key"), .{ .integer = 7 });
    try testing.expectEqual(@as(i64, 7), (try table.getItem(&mem, testing.allocator, "ns", .init("key"))).?.integer);
    var store = DataStore{ .ctx = &mem, .vtable = &MemStore.vtable };
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    try testing.expectError(Error.TableNotFound, store.getTable(arena.allocator(), "authorized_users", 10));
}

fn parseJson(alloc: std.mem.Allocator, text: []const u8) !json.Parsed(json.Value) {
    return json.parseFromSlice(json.Value, alloc, text, .{});
}

test "parseKey: simple and dotted" {
    {
        const pk = try parseKey("a");
        try testing.expectEqual(@as(usize, 1), pk.len);
        try testing.expectEqualStrings("a", pk.segments[0]);
    }
    {
        const pk = try parseKey("a.b.c");
        try testing.expectEqual(@as(usize, 3), pk.len);
        try testing.expectEqualStrings("a", pk.segments[0]);
        try testing.expectEqualStrings("b", pk.segments[1]);
        try testing.expectEqualStrings("c", pk.segments[2]);
    }
}

test "parseKey: invalid forms" {
    try testing.expectError(Error.InvalidKey, parseKey(""));
    try testing.expectError(Error.InvalidKey, parseKey("a..b"));
    try testing.expectError(Error.InvalidKey, parseKey(".a"));
    try testing.expectError(Error.InvalidKey, parseKey("a."));
}

test "parseKey: array segments retain literal dots and enforce the path bound" {
    const segments = [_][]const u8{ "settings.v2", "theme.dark", "color" };
    const parsed = try parseKey(Key{ .segments = &segments });
    try testing.expectEqual(3, parsed.len);
    try testing.expectEqualStrings("settings.v2", parsed.segments[0]);
    try testing.expectEqualStrings("theme.dark", parsed.segments[1]);
    try testing.expectError(Error.InvalidKey, parseKey(Key{ .segments = &.{} }));
    try testing.expectError(Error.InvalidKey, parseKey(Key{ .segments = &.{ "a", "" } }));
    var boundary: [max_key_segments][]const u8 = undefined;
    @memset(&boundary, "a");
    try testing.expectEqual(max_key_segments, (try parseKey(Key{ .segments = &boundary })).len);
    var excessive: [max_key_segments + 1][]const u8 = undefined;
    @memset(&excessive, "a");
    try testing.expectError(Error.InvalidKey, parseKey(Key{ .segments = &excessive }));
}

test "getPath: nested lookup matches database.py reduce(getitem)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const parsed = try parseJson(a, "{\"b\":{\"c\":42}}");
    // segments after the first: b.c against record root
    const v = try getPath(parsed.value, &.{ "b", "c" });
    try testing.expectEqual(@as(i64, 42), v.integer);
    try testing.expectError(Error.KeyNotFound, getPath(parsed.value, &.{ "b", "x" }));
    try testing.expectError(Error.KeyNotFound, getPath(parsed.value, &.{ "b", "c", "d" }));
}

test "insertPath: builds nested objects (a.b.c) like database.py" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // Start from an empty/absent record (null) inserting at b.c.d.
    const rec = try insertPath(a, .null, &.{ "b", "c", "d" }, .{ .integer = 7 });
    const got = try getPath(rec, &.{ "b", "c", "d" });
    try testing.expectEqual(@as(i64, 7), got.integer);
}

test "insertPath: single segment replaces wholesale" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const rec = try insertPath(a, .{ .integer = 1 }, &.{}, .{ .bool = true });
    try testing.expectEqual(true, rec.bool);
}

test "insertPath: non-object intermediate is overwritten at root, error deeper" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // record is an int; inserting at b.c coerces root to object, creates b.
    const rec = try insertPath(a, .{ .integer = 5 }, &.{ "b", "c" }, .{ .integer = 9 });
    const got = try getPath(rec, &.{ "b", "c" });
    try testing.expectEqual(@as(i64, 9), got.integer);
}

test "deletePath: nested delete keeps record, returns removed value" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base = try parseJson(a, "{\"b\":{\"c\":1,\"d\":2}}");
    const res = try deletePath(base.value, &.{ "b", "c" });
    try testing.expectEqual(@as(i64, 1), res.removed.integer);
    try testing.expect(res.record != null);
    try testing.expectError(Error.KeyNotFound, getPath(res.record.?, &.{ "b", "c" }));
    try testing.expectEqual(@as(i64, 2), (try getPath(res.record.?, &.{ "b", "d" })).integer);
}

test "deletePath: emptied record is dropped" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base = try parseJson(a, "{\"only\":5}");
    const res = try deletePath(base.value, &.{"only"});
    try testing.expectEqual(@as(i64, 5), res.removed.integer);
    try testing.expect(res.record == null);
}

test "deletePath: single segment drops whole record" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base = try parseJson(a, "{\"x\":1}");
    const res = try deletePath(base.value, &.{});
    try testing.expect(res.record == null);
}

test "deletePath: missing path errors" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base = try parseJson(a, "{\"b\":{\"c\":1}}");
    try testing.expectError(Error.KeyNotFound, deletePath(base.value, &.{ "b", "zzz" }));
}

test "fuzz parseKey: never panics" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var buf: [128]u8 = undefined;
            smith.bytesWithHash(&buf, 0);
            const n = @as(usize, buf[0]) % buf.len;
            _ = parseKey(buf[0..n]) catch {};
            var segments: [max_key_segments + 1][]const u8 = undefined;
            for (&segments, 0..) |*segment, index| segment.* = buf[index .. index + buf[index] % 4];
            _ = parseKey(Key{ .segments = segments[0 .. buf[0] % segments.len] }) catch {};
        }
    }.run, .{});
}

test "fuzz path ops: random JSON + key segments never crash or leak" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();

            var buf: [64]u8 = undefined;
            smith.bytesWithHash(&buf, 0);

            // Derive a few segment names from bytes.
            var segs: [3][]const u8 = undefined;
            const names = [_][]const u8{ "a", "b", "c", "d" };
            for (0..3) |i| segs[i] = names[buf[i] % names.len];
            const nseg = buf[3] % 4; // 0..3

            // Build an arbitrary starting record.
            const starts = [_][]const u8{ "null", "5", "\"s\"", "{}", "{\"a\":{\"b\":1}}", "[1,2]" };
            const start = starts[buf[4] % starts.len];
            const parsed = parseJson(a, start) catch return;

            const val_choices = [_][]const u8{ "1", "true", "{\"k\":2}", "\"v\"" };
            const vparsed = parseJson(a, val_choices[buf[5] % val_choices.len]) catch return;

            if (buf[6] % 2 == 0)
                _ = insertPath(a, parsed.value, segs[0..nseg], vparsed.value) catch {}
            else
                _ = deletePath(parsed.value, segs[0..nseg]) catch {};
        }
    }.run, .{});
}

test "fuzz getPath: result matches a manual walk over arbitrary records" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *testing.Smith) anyerror!void {
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            var buf: [64]u8 = undefined;
            smith.bytesWithHash(&buf, 0);
            const texts = [_][]const u8{
                "null",      "5",                 "\"s\"",                     "true",                  "[]",                        "[1,2]", "{}",
                "{\"a\":1}", "{\"a\":{\"b\":2}}", "{\"a\":{\"b\":{\"c\":3}}}", "{\"a\":[1,{\"b\":4}]}", "{\"b\":1,\"a\":{\"b\":5}}",
            };
            const parsed = try std.json.parseFromSliceLeaky(json.Value, a, texts[buf[0] % texts.len], .{});
            const names = [_][]const u8{ "a", "b", "c", "d", "" };
            var segs: [4][]const u8 = undefined;
            for (0..4) |i| segs[i] = names[buf[1 + i] % names.len];
            const nseg = buf[5] % 5;
            const path = segs[0..nseg];
            // Independent oracle: walk objects only, KeyNotFound otherwise.
            var cur: json.Value = parsed;
            var found = true;
            for (path) |seg| {
                if (cur != .object or cur.object.get(seg) == null) {
                    found = false;
                    break;
                }
                cur = cur.object.get(seg).?;
            }
            if (found) {
                const got = try getPath(parsed, path);
                try testing.expectEqual(cur, got);
            } else {
                try testing.expectError(Error.KeyNotFound, getPath(parsed, path));
            }
        }
    }.run, .{});
}
