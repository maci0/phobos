//! server.database.* / debug.database.* component (mirrors `database.py`):
//!   GET    /server/database/list             → server.database.list
//!   GET/POST/DELETE /server/database/item    → server.database.{get,post,delete}_item
//!   POST   /server/database/compact          → server.database.compact
//!   POST/DELETE /server/database/backup      → server.database.{post,delete}_backup
//!   POST   /server/database/restore          → server.database.restore
//!   GET    /debug/database/{list,table}      → debug.database.{list,table}
//!   GET/POST/DELETE /debug/database/item     → debug.database.{get,post,delete}_item
//!
//! Access rules: `"database"` is forbidden (no read/write); `"moonraker"` is
//! read-only publicly (writable via debug endpoints). `compact`/`backup`/`restore`
//! invoke native backend ops (SQLite VACUUM/backup API; file-backend JSON archive).

const std = @import("std");
const sort_strings = @import("../util/sort_strings.zig");
const registry = @import("../server/registry.zig");
const turn = @import("../server/turn.zig");
const ds = @import("../store/datastore.zig");
const jv = @import("../json/value.zig");
const webreq = @import("../json/params.zig");
const error_text = @import("../util/error_text.zig");
const python_repr = @import("../util/python_repr.zig");

const Registry = registry.Registry;
const DataStore = ds.DataStore;
const jsonrpc = @import("../jsonrpc.zig");
const clock_util = @import("../util/clock.zig");
const dir_sync = @import("../util/dir_sync.zig");
const authorization = @import("authorization.zig");

// --- Namespace access policy (mirrors database.py defaults) ---

/// Namespaces with NO API access whatsoever (read or write). Not configurable
/// through the public API. Mirrors database.py `forbidden_namespaces`.
pub const default_forbidden_namespaces = [_][]const u8{ "database", "authorized_users" };

/// Namespaces with read-only public API access. Mirrors database.py
/// `protected_namespaces`.
pub const default_protected_namespaces = [_][]const u8{"moonraker"};

fn contains(list: []const []const u8, needle: []const u8) bool {
    for (list) |item| {
        if (std.mem.eql(u8, item, needle)) return true;
    }
    return false;
}

/// True when `namespace` is in `default_forbidden_namespaces`.
pub fn isForbidden(namespace: []const u8) bool {
    return contains(&default_forbidden_namespaces, namespace);
}

/// True when `namespace` is in `default_protected_namespaces`.
pub fn isProtected(namespace: []const u8) bool {
    return contains(&default_protected_namespaces, namespace);
}

// --- Context passed to every handler ---

pub const DbCtx = struct {
    store: DataStore,
    registered_namespaces: []const []const u8 = &.{},
    /// Threaded io for backup/restore file work; tests use testing.io.
    io: ?std.Io = null,
    /// Data directory (`<data_path>/backup/database/` holds backups);
    /// borrowed from App.datadir. Empty in unit tests → backups land in
    /// a caller-set absolute dir via `backup_dir` instead.
    data_path: []const u8 = "",
    /// Override backup directory (tests). When set, wins over data_path.
    backup_dir: ?[]const u8 = null,
    printing_check: ?*const fn (*anyopaque) bool = null,
    printing_ctx: ?*anyopaque = null,
    /// `[database] enable_database_debug` (default false, as `server.config`
    /// reports). While false every `/debug/database/*` handler refuses, so
    /// the namespace guards public routes enforce cannot be skipped by
    /// calling the debug twin: an authenticated principal (incl. the
    /// shared API key / trusted-IP user) otherwise reaches `authorized_users`
    /// credential material the public API forbids. Set from config before
    /// serving; registration stays unconditional for API reflection.
    enable_database_debug: bool = false,
    /// Serialize backup/compact/restore/delete-backup. These run off Core, so
    /// without this a retry or double-click races the first call: a duplicate
    /// restore's prune can delete the backup another restore is reading, or a
    /// delete removes it mid-restore. Held via tryLock (see lockMaintenance):
    /// a concurrent duplicate refuses with Conflict and may retry after the
    /// first operation finishes, instead of interleaving steps.
    maintenance_mutex: std.Io.Mutex = .init,
    /// Owning allocator for cached `forbidden_namespaces` / `protected_namespaces`
    /// lists. When null (e.g. unit tests that omit `.gpa`), caching is disabled
    /// and policy lookups query the store directly.
    gpa: ?std.mem.Allocator = null,
    /// Guards the cached policy lists and `policy_gen`.
    policy_mutex: std.Io.Mutex = .init,
    policy_gen: ?u32 = null,
    cached_forbidden: [][]const u8 = &.{},
    cached_protected: [][]const u8 = &.{},

    pub fn deinit(self: *DbCtx) void {
        if (self.gpa) |gpa| {
            freeStringList(gpa, self.cached_forbidden);
            freeStringList(gpa, self.cached_protected);
            self.cached_forbidden = &.{};
            self.cached_protected = &.{};
            self.policy_gen = null;
        }
    }

    /// Claim the maintenance slot, or refuse as a concurrent duplicate.
    /// Returns the io to unlock with, or null when io is unwired (unit tests
    /// without a store io that still exercise the handlers sync-lock free).
    fn lockMaintenance(self: *DbCtx) error{Conflict}!?std.Io {
        const io = self.io orelse return null;
        if (!self.maintenance_mutex.tryLock()) return error.Conflict;
        return io;
    }

    fn unlockMaintenance(self: *DbCtx, io: ?std.Io) void {
        if (io) |handle| self.maintenance_mutex.unlock(handle);
    }

    pub fn isPrinting(self: *DbCtx) bool {
        const f = self.printing_check orelse return false;
        return f(self.printing_ctx.?);
    }
};

fn freeStringList(gpa: std.mem.Allocator, list: [][]const u8) void {
    for (list) |s| gpa.free(s);
    if (list.len > 0) gpa.free(list);
}

fn dupPolicyList(gpa: std.mem.Allocator, val: ?std.json.Value) ![][]const u8 {
    const v = val orelse return &.{};
    if (v != .array) return &.{};
    var list: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (list.items) |s| gpa.free(s);
        list.deinit(gpa);
    }
    for (v.array.items) |item| {
        if (item != .string) continue;
        const dup = try gpa.dupe(u8, item.string);
        errdefer gpa.free(dup);
        try list.append(gpa, dup);
    }
    return list.toOwnedSlice(gpa);
}

/// Ensure cached policy lists match `c.store.policyGeneration()`. When caching
/// is active, returns the `std.Io` handle and leaves `policy_mutex` locked for
/// the caller to unlock via `c.policy_mutex.unlock(io)`. Returns null when
/// caching is unavailable (no `gpa`, no `io`, or backend lacks the hook).
fn ensurePolicyCache(c: *DbCtx, alloc: std.mem.Allocator) !?std.Io {
    const gpa = c.gpa orelse return null;
    const io = c.io orelse return null;
    const gen = c.store.policyGeneration() orelse return null;
    c.policy_mutex.lockUncancelable(io);
    errdefer c.policy_mutex.unlock(io);
    if (c.policy_gen == gen) return io;
    const new_forbidden = try dupPolicyList(gpa, try c.store.getItem(alloc, "database", "forbidden_namespaces"));
    errdefer freeStringList(gpa, new_forbidden);
    const new_protected = try dupPolicyList(gpa, try c.store.getItem(alloc, "database", "protected_namespaces"));
    errdefer freeStringList(gpa, new_protected);
    freeStringList(gpa, c.cached_forbidden);
    freeStringList(gpa, c.cached_protected);
    c.cached_forbidden = new_forbidden;
    c.cached_protected = new_protected;
    // Stamp the pre-read generation so any concurrent commit forces a reload
    // on the next access.
    c.policy_gen = gen;
    return io;
}

/// Credential namespaces refuse every route; on public routes forbidden
/// (and, for writes, protected) namespaces refuse too. Debug routes skip
/// the second check only.
fn requireNamespaceAccess(c: *DbCtx, alloc: std.mem.Allocator, namespace: []const u8, is_debug: bool, check_protected: bool) !void {
    // Empty namespace: SQLite CHECK rejects the write, file backend
    // rejects the filename; refuse uniformly at the API instead of
    // surfacing a backend-dependent error (or empty read).
    if (namespace.len == 0) return error_text.fail(error.InvalidParams, "The namespace may not be empty", .{});
    if (isCredentialNamespace(namespace)) return forbiddenNamespace(namespace);
    if (is_debug) return;
    if (try ensurePolicyCache(c, alloc)) |io| {
        defer c.policy_mutex.unlock(io);
        if (isForbidden(namespace) or contains(c.cached_forbidden, namespace)) return forbiddenNamespace(namespace);
        if (check_protected and (isProtected(namespace) or contains(c.cached_protected, namespace)))
            return error_text.fail(error.Forbidden, "Write access to namespace '{s}' is forbidden", .{namespace});
        return;
    }
    if (isForbidden(namespace) or try namespaceListed(c, alloc, "forbidden_namespaces", namespace)) return forbiddenNamespace(namespace);
    if (check_protected and (isProtected(namespace) or try namespaceListed(c, alloc, "protected_namespaces", namespace)))
        return error_text.fail(error.Forbidden, "Write access to namespace '{s}' is forbidden", .{namespace});
}

fn forbiddenNamespace(namespace: []const u8) error{Forbidden} {
    return error_text.fail(error.Forbidden, "Read/Write access to namespace '{s}' is forbidden", .{namespace});
}

fn namespaceListed(c: *DbCtx, alloc: std.mem.Allocator, policy: []const u8, namespace: []const u8) !bool {
    const names = (try c.store.getItem(alloc, "database", policy)) orelse return false;
    return listedIn(names, namespace);
}

fn listedIn(names: std.json.Value, namespace: []const u8) bool {
    if (names != .array) return false;
    for (names.array.items) |name| {
        if (name == .string and std.mem.eql(u8, name.string, namespace)) return true;
    }
    return false;
}

// --- Response builders ---

fn buildListResponse(
    alloc: std.mem.Allocator,
    namespaces: []const []const u8,
    backups: []const []const u8,
) !std.json.Value {
    var obj: std.json.ObjectMap = .empty;

    var ns_arr: std.json.Array = .init(alloc);
    for (namespaces) |ns| try ns_arr.append(.{ .string = ns });
    try obj.put(alloc, "namespaces", .{ .array = ns_arr });

    var bkp_arr: std.json.Array = .init(alloc);
    for (backups) |bkp| try bkp_arr.append(.{ .string = bkp });
    try obj.put(alloc, "backups", .{ .array = bkp_arr });

    return .{ .object = obj };
}

fn buildItemResponse(
    alloc: std.mem.Allocator,
    namespace: []const u8,
    key: std.json.Value,
    value: std.json.Value,
) !std.json.Value {
    var obj: std.json.ObjectMap = .empty;
    try obj.put(alloc, "namespace", .{ .string = namespace });
    try obj.put(alloc, "key", key);
    try obj.put(alloc, "value", value);
    return .{ .object = obj };
}

/// Debug routes are registered unconditionally (API reflection parity) but
/// refuse while `[database] enable_database_debug` is off, the default
/// `server.config` reports. They bypass the forbidden and protected namespace
/// guards, so an identified caller must also be privileged. An absent identity
/// is an internal caller, as in `requirePrivileged`.
fn requireDebugAccess(c: *DbCtx, params: std.json.Value) !void {
    if (!c.enable_database_debug) return error.Forbidden;
    return requirePrivileged(params);
}

const RouteFn = fn (c: *DbCtx, params: std.json.Value, alloc: std.mem.Allocator, is_debug: bool) anyerror!std.json.Value;

/// The public or debug handler of a route served under both prefixes.
fn route(comptime impl: RouteFn, comptime is_debug: bool) registry.HandlerFn {
    return struct {
        fn handle(ctx: *anyopaque, params: std.json.Value, alloc: std.mem.Allocator) anyerror!std.json.Value {
            const c: *DbCtx = @ptrCast(@alignCast(ctx));
            if (is_debug) try requireDebugAccess(c, params);
            return impl(c, params, alloc, is_debug);
        }
    }.handle;
}

pub const handleList = route(listNamespaces, false);
pub const handleListDebug = route(listNamespaces, true);
pub const handleGetItem = route(getItem, false);
pub const handleGetItemDebug = route(getItem, true);
pub const handlePostItem = route(postItem, false);
pub const handlePostItemDebug = route(postItem, true);
pub const handleDeleteItem = route(deleteItem, false);
pub const handleDeleteItemDebug = route(deleteItem, true);

/// Authentication material never crosses the API, even on debug routes:
/// `authorized_users` holds password hashes and the API key. Debug mode
/// still bypasses the operator-configurable namespace lists for the
/// namespaces it exists to inspect, but never this one.
fn isCredentialNamespace(namespace: []const u8) bool {
    return std.mem.eql(u8, namespace, "authorized_users");
}

// --- list (GET) ---

fn listNamespaces(c: *DbCtx, _: std.json.Value, alloc: std.mem.Allocator, is_debug: bool) anyerror!std.json.Value {
    const all_ns = try c.store.listNamespaces(alloc);

    var visible: std.StringArrayHashMapUnmanaged(void) = .empty;
    {
        const policy_io = if (is_debug) null else try ensurePolicyCache(c, alloc);
        defer if (policy_io) |io| c.policy_mutex.unlock(io);
        const fallback_forbidden: std.json.Value = if (is_debug or policy_io != null)
            .null
        else
            (try c.store.getItem(alloc, "database", "forbidden_namespaces")) orelse .null;

        for ([_][]const []const u8{ all_ns, c.registered_namespaces }) |names| {
            for (names) |ns| {
                if (isCredentialNamespace(ns)) continue;
                if (!is_debug) {
                    const extra_forbidden = if (policy_io != null) contains(c.cached_forbidden, ns) else listedIn(fallback_forbidden, ns);
                    if (isForbidden(ns) or extra_forbidden) continue;
                }
                try visible.put(alloc, ns, {});
            }
        }
    }

    // The registered names follow the sorted stored ones.
    sort_strings.sort(visible.keys());
    return buildListResponse(alloc, visible.keys(), try listBackups(c, alloc));
}

// --- item (GET, POST, DELETE) ---

fn getItem(c: *DbCtx, params: std.json.Value, alloc: std.mem.Allocator, is_debug: bool) anyerror!std.json.Value {
    const namespace = try webreq.required([]const u8, params, "namespace");
    try requireNamespaceAccess(c, alloc, namespace, is_debug, false);

    const key = (try webreq.optional(std.json.Value, params, "key")) orelse .null;
    const ns_z = try alloc.dupeSentinel(u8, namespace, 0);

    var segments: [ds.max_key_segments][]const u8 = undefined;
    const value: std.json.Value = if (key != .null) blk: {
        const path = try requestKey(key, &segments);
        const v = c.store.getItem(alloc, ns_z, path) catch |err| return requestError(err);
        break :blk v orelse return missingKey(error.MissingDbKey, c, alloc, ns_z, path, key);
    } else blk: {
        if (!try namespaceKnown(c, alloc, namespace)) return error.UnknownDbNamespace;
        break :blk c.store.getNamespace(alloc, ns_z) catch |err| return requestError(err);
    };

    return buildItemResponse(alloc, namespace, key, value);
}

fn namespaceKnown(c: *DbCtx, alloc: std.mem.Allocator, namespace: []const u8) !bool {
    for (c.registered_namespaces) |name| if (std.mem.eql(u8, name, namespace)) return true;
    const names = try c.store.listNamespaces(alloc);
    for (names) |n| {
        if (std.mem.eql(u8, n, namespace)) return true;
    }
    return false;
}

const WriteTarget = struct {
    namespace: []const u8,
    ns_z: [:0]const u8,
    key: std.json.Value,
    path: ds.Key,
};

fn prepareWriteItem(
    c: *DbCtx,
    params: std.json.Value,
    alloc: std.mem.Allocator,
    is_debug: bool,
    segments: *[ds.max_key_segments][]const u8,
) !WriteTarget {
    const namespace = try webreq.required([]const u8, params, "namespace");
    try requireNamespaceAccess(c, alloc, namespace, is_debug, true);
    const key = try webreq.required(std.json.Value, params, "key");
    const path = try requestKey(key, segments);
    return .{
        .namespace = namespace,
        .ns_z = try alloc.dupeSentinel(u8, namespace, 0),
        .key = key,
        .path = path,
    };
}

fn postItem(c: *DbCtx, params: std.json.Value, alloc: std.mem.Allocator, is_debug: bool) anyerror!std.json.Value {
    var segments: [ds.max_key_segments][]const u8 = undefined;
    const target = try prepareWriteItem(c, params, alloc, is_debug, &segments);
    const value = try webreq.required(std.json.Value, params, "value");
    // Reject pathologically-nested values: storing one would let a later GET
    // serialize it through std.json.Stringify's fixed 256-level nesting stack,
    // which panics / corrupts memory past its limit. Real data is shallow.
    if (jv.exceedsDepth(value, jv.max_value_depth)) return error.InvalidParams;

    // Moonraker stores no null record; null is a value only inside a record.
    if (value != .null or (try ds.parseKey(target.path)).len > 1)
        c.store.insertItem(alloc, target.ns_z, target.path, value) catch |err| {
            if (err != ds.Error.NotAnObject) return requestError(err);
            const parsed = try ds.parseKey(target.path);
            const parents = parsed.slice();
            return error_text.fail(err, "Item at key '{s}' in namespace '{s}' is not a dictionary object, cannot insert", .{ try std.mem.join(alloc, ".", parents[0 .. parents.len - 1]), target.namespace });
        };
    return buildItemResponse(alloc, target.namespace, target.key, value);
}

fn deleteItem(c: *DbCtx, params: std.json.Value, alloc: std.mem.Allocator, is_debug: bool) anyerror!std.json.Value {
    var segments: [ds.max_key_segments][]const u8 = undefined;
    const target = try prepareWriteItem(c, params, alloc, is_debug, &segments);

    const removed = c.store.deleteItem(alloc, target.ns_z, target.path) catch |err| switch (err) {
        ds.Error.KeyNotFound, ds.Error.NamespaceNotFound => return missingKey(error.NotFound, c, alloc, target.ns_z, target.path, target.key),
        else => return requestError(err),
    };
    return buildItemResponse(alloc, target.namespace, target.key, removed);
}

/// `err`, naming what is missing as Moonraker does: the record, the first
/// segment of the key, or the whole key when only a member of the record is.
fn missingKey(err: anytype, c: *DbCtx, alloc: std.mem.Allocator, namespace: [:0]const u8, path: ds.Key, key: std.json.Value) (@TypeOf(err) || error{OutOfMemory}) {
    const parsed = ds.parseKey(path) catch return err;
    const record = parsed.slice()[0..1];
    const found = c.store.getItem(alloc, namespace, ds.Key{ .segments = record }) catch |failure| switch (failure) {
        error.OutOfMemory => return error.OutOfMemory,
        else => null,
    };
    const missing: std.json.Value = if (found == null) .{ .string = record[0] } else key;
    return error_text.fail(err, "Key '{f}' in namespace '{s}' not found", .{ python_repr.Str{ .value = missing }, namespace });
}

/// Moonraker answers a malformed key with a 400 `ServerError`
/// (database.py `parse_namespace_key`); the file backend also rejects a
/// namespace that would name a path outside its directory.
fn requestError(err: ds.Error) anyerror {
    return if (err == ds.Error.InvalidKey) error.InvalidParams else err;
}

/// Returned segments borrow the request and caller's buffer for the store call.
fn requestKey(value: std.json.Value, segments: *[ds.max_key_segments][]const u8) !ds.Key {
    if (value != .string and value != .array)
        return error_text.fail(error.InvalidParams, "Value for argument 'key' is an invalid type: {s}", .{python_repr.typeName(value)});
    const invalid = error_text.fail(error.InvalidParams, "Invalid Key Format: '{f}'", .{python_repr.Str{ .value = value }});
    const key: ds.Key = switch (value) {
        .string => |text| .{ .dotted = text },
        .array => |items| blk: {
            if (items.items.len > segments.len) return invalid;
            for (items.items, 0..) |item, index| {
                if (item != .string) return invalid;
                segments[index] = item.string;
            }
            break :blk .{ .segments = segments[0..items.items.len] };
        },
        else => unreachable,
    };
    _ = ds.parseKey(key) catch return invalid;
    error_text.clear();
    return key;
}

// --- /debug/database/table (GET) ---

pub fn handleTableDebug(ctx: *anyopaque, params: std.json.Value, alloc: std.mem.Allocator) anyerror!std.json.Value {
    const c: *DbCtx = @ptrCast(@alignCast(ctx));
    try requireDebugAccess(c, params);
    const table = try webreq.required([]const u8, params, "table");
    // Credential material never crosses the API, even on debug routes
    // (see isCredentialNamespace on the list path). `authorized_users` is
    // a namespace in the KV/file view and a table name here; either
    // spelling must not leak.
    if (isCredentialNamespace(table)) return error.Forbidden;
    const rows = c.store.getTable(alloc, table, ds.max_table_rows) catch |err| switch (err) {
        error.TableNotFound => return error_text.fail(error.NotFound, "Table name '{s}' does not exist", .{table}),
        else => return err,
    };
    var arr: std.json.Array = .init(alloc);
    for (rows) |row| {
        // `namespace_store` holds every namespace, credential rows
        // included; dropping them here keeps every backend behind the
        // same refusal list paths enforce.
        if (row == .object) {
            if (row.object.get("namespace")) |ns| {
                if (ns == .string and isCredentialNamespace(ns.string)) continue;
            }
        }
        try arr.append(row);
    }
    var obj: std.json.ObjectMap = .empty;
    try obj.put(alloc, "table_name", .{ .string = table });
    try obj.put(alloc, "rows", .{ .array = arr });
    return .{ .object = obj };
}

extern "c" fn phobos_local_strftime(seconds: i64, buffer: [*]u8, capacity: usize, format: [*:0]const u8) usize;

fn backupDir(c: *DbCtx, alloc: std.mem.Allocator) ![]const u8 {
    if (c.backup_dir) |d| return d;
    if (c.data_path.len == 0) return error.BackendError;
    return std.Io.Dir.path.join(alloc, &.{ c.data_path, "backup", "database" });
}

fn ensureBackupDir(io: std.Io, dir: []const u8) !void {
    // Keep the OS error: callers and logs need the real cause (permission,
    // read-only fs, path too long), not a generic BackendError that erases it.
    var d = std.Io.Dir.cwd().createDirPathOpen(io, dir, .{}) catch |err| {
        std.log.warn("database backup directory {s} open failed: {s}", .{ dir, @errorName(err) });
        return err;
    };
    defer d.close(io);
    // Fsync the leaf and its ancestors: createDirPathOpen may have just
    // created `backup/` and/or `backup/database/`; without syncing the
    // parents, a power loss between the first backup publish and its
    // directory fsync (which syncs only the leaf) can lose the whole
    // freshly created chain, silently taking the published backup with
    // it. Best-effort per level: a sync failure here must not fail a
    // backup whose publish already syncs the leaf, but log it.
    var cur: []const u8 = dir;
    // Bounded walk (paths are short); dirname returns null at the root.
    var depth: usize = 0;
    while (depth < 16) : (depth += 1) {
        dir_sync.syncDir(cur, io) catch |err|
            std.log.warn("database backup directory sync failed for {s}: {}", .{ cur, err });
        const parent = std.Io.Dir.path.dirname(cur) orelse break;
        if (parent.len == 0 or std.mem.eql(u8, parent, cur)) break;
        cur = parent;
    }
}

/// How many backups to retain per directory; older files are deleted after
/// a successful new backup (see docs/BACKUP_RESTORE.md). The pre-restore
/// safety snapshot counts toward this cap.
pub const max_backups: usize = 10;

/// `<data>/backup/database/` entries (databases only, like Moonraker listing
/// `files` that end in the source name; phobos keeps backup databases and
/// file-backend archives there). Missing dir → empty list.
fn listBackups(c: *DbCtx, alloc: std.mem.Allocator) ![][]const u8 {
    const io = c.io orelse return &.{};
    const dir_path = backupDir(c, alloc) catch |err| {
        std.log.warn("database backup directory path allocation failed: {s}", .{@errorName(err)});
        return &.{};
    };
    var dir = std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return &.{},
        else => {
            std.log.warn("database backup directory {s} open failed: {s}", .{ dir_path, @errorName(err) });
            return &.{};
        },
    };
    defer dir.close(io);
    var out: std.ArrayList([]const u8) = .empty;
    errdefer out.deinit(alloc);
    var it = dir.iterate();
    while (it.next(io) catch |err| {
        std.log.warn("database backup directory {s} iteration failed: {s}; returning partial list", .{ dir_path, @errorName(err) });
        return out.toOwnedSlice(alloc);
    }) |entry| {
        const kind = if (entry.kind == .unknown) (dir.statFile(io, entry.name, .{ .follow_symlinks = false }) catch continue).kind else entry.kind;
        if (kind != .file) continue;
        // Staging files from an interrupted backup publish are not backups.
        if (std.mem.endsWith(u8, entry.name, ".tmp")) continue;
        if (std.mem.findScalar(u8, entry.name, '/') != null) continue;
        try out.append(alloc, try alloc.dupe(u8, entry.name));
    }
    sort_strings.sort(out.items);
    return out.toOwnedSlice(alloc);
}

fn printingRefusal(c: *DbCtx, alloc: std.mem.Allocator, params: std.json.Value, msg: []const u8) !void {
    if (!c.isPrinting()) return;
    if (try jsonrpc.setErrorReply(alloc, params, .bad_request, msg)) return error.UpstreamRequestFailed;
    return error.PrinterBusy;
}

// --- /server/database/compact (POST) ---

/// Destructive database-lifecycle operations (delete backup, restore,
/// compact) require a privileged principal (shared API key or trusted-IP
/// identity), the same set that administers accounts and the API key
/// (`authorization.isPrivilegedUser`). Any other authenticated user is
/// refused: a stolen low-privilege credential must not be able to delete
/// every backup or replace `authorized_users` wholesale via restore
/// (see docs/BACKUP_RESTORE.md "Same credentials" and THREAT_MODEL T13).
/// An absent identity is an internal caller (transports guarantee
/// authentication before dispatch and inject identity for these methods;
/// direct in-process/unit callers carry none) and stays allowed, matching
/// the account-admin handlers. Backup *creation* is likewise
/// privileged-only: the file is a plaintext copy of every secret in the
/// store (password hashes, API key, JWT seeds), so letting any
/// authenticated user mint one is a secret-exfiltration path equivalent
/// to reading `authorized_users` directly (THREAT_MODEL T13/A7).
fn requirePrivileged(params: std.json.Value) !void {
    if (authorization.currentUser(params)) |cur| {
        if (!authorization.isPrivilegedUser(cur)) return error.Forbidden;
    }
}

pub fn handleCompact(ctx: *anyopaque, params: std.json.Value, alloc: std.mem.Allocator) anyerror!std.json.Value {
    const c: *DbCtx = @ptrCast(@alignCast(ctx));
    try requirePrivileged(params);
    const maint_io = try c.lockMaintenance();
    defer c.unlockMaintenance(maint_io);
    turn.pass();
    try printingRefusal(c, alloc, params, "Cannot compact when Klipper is printing");
    const res = (try c.store.compactDatabase(alloc)) orelse return error.BackendError;
    var obj: std.json.ObjectMap = .empty;
    try obj.put(alloc, "previous_size", .{ .integer = res.previous_size });
    try obj.put(alloc, "new_size", .{ .integer = res.new_size });
    return .{ .object = obj };
}

// --- /server/database/backup (POST + DELETE) ---

pub fn handleBackup(ctx: *anyopaque, params: std.json.Value, alloc: std.mem.Allocator) anyerror!std.json.Value {
    const c: *DbCtx = @ptrCast(@alignCast(ctx));
    const verb = (try webreq.optional([]const u8, params, "_method")) orelse "POST";
    if (std.mem.eql(u8, verb, "DELETE")) return handleDeleteBackup(c, params, alloc);
    return handlePostBackup(c, params, alloc);
}

fn defaultBackupFilename(io: std.Io, alloc: std.mem.Allocator) ![]const u8 {
    var timebuf: [64]u8 = undefined;
    const secs = clock_util.wallSecondsInt(io);
    const n = phobos_local_strftime(secs, &timebuf, timebuf.len, "%Y%m%d-%H%M%S");
    if (n == 0) return alloc.print("backup-{d}", .{secs});
    return alloc.print("backup_{s}", .{timebuf[0..n]});
}

/// A backup name must address one file in the backup directory and
/// must not collide with publish staging: `listBackups` hides every
/// staging-suffixed entry and the retention prune reclaims them as
/// orphans, so a backup so named would be acknowledged, never
/// listed, and deleted by a later prune - silent loss of the only
/// copy. SQLite staging appends the same suffix, so warn operators
/// off it here.
fn backupFilenameValid(filename: []const u8) bool {
    if (filename.len == 0) return false;
    if (std.mem.findScalar(u8, filename, '/') != null) return false;
    if (std.mem.findScalar(u8, filename, 0) != null) return false;
    // Backslash is not a separator on Linux today; refuse it so a name
    // stays one path segment if the backup dir is ever copied to a
    // host where it is.
    if (std.mem.findScalar(u8, filename, '\\') != null) return false;
    if (std.mem.eql(u8, filename, ".") or std.mem.eql(u8, filename, "..")) return false;
    if (std.mem.endsWith(u8, filename, ".tmp")) return false;
    return true;
}

/// True when `filename` is a regular file in the backup directory.
fn backupExists(io: std.Io, alloc: std.mem.Allocator, dir_path: []const u8, filename: []const u8) !bool {
    const path = try std.Io.Dir.path.join(alloc, &.{ dir_path, filename });
    defer alloc.free(path);
    const st = std.Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    return st.kind == .file;
}

fn handlePostBackup(c: *DbCtx, params: std.json.Value, alloc: std.mem.Allocator) anyerror!std.json.Value {
    try requirePrivileged(params);
    const maint_io = try c.lockMaintenance();
    defer c.unlockMaintenance(maint_io);
    turn.pass();
    try printingRefusal(c, alloc, params, "Cannot backup when Klipper is printing");
    const io = c.io orelse return error.BackendError;
    const dir_path = try backupDir(c, alloc);
    try ensureBackupDir(io, dir_path);
    const filename = (try webreq.optional([]const u8, params, "filename")) orelse try defaultBackupFilename(io, alloc);
    if (!backupFilenameValid(filename)) return error_text.fail(error.InvalidParams, "Invalid name {s}.", .{filename});
    // Refuse to overwrite an existing backup by name: both backends
    // publish by atomic replace, so a repeated name (double-clicked
    // scheduled backup, client retry, fat-fingered `filename`) would
    // silently destroy the only copy of that restore point. A
    // deliberate rotation must name a new file or delete the old one.
    if (try backupExists(io, alloc, dir_path, filename)) return error_text.fail(error.InvalidParams, "Backup file {s} already exists", .{filename});
    // Moonraker appends source name only in its own listing confusion; we keep
    // filename verbatim so restore/delete address the same path.
    const dest = try std.Io.Dir.path.join(alloc, &.{ dir_path, filename });
    const dest_z = try alloc.dupeSentinel(u8, dest, 0);
    _ = (try c.store.backupDatabase(alloc, dest_z)) orelse return error.BackendError;
    const pruned = pruneBackupsRetain(c, alloc, filename, null);
    var obj: std.json.ObjectMap = .empty;
    try obj.put(alloc, "filename", .{ .string = filename });
    try obj.put(alloc, "backup_path", .{ .string = dest });
    try putPruned(alloc, &obj, pruned);
    return .{ .object = obj };
}

/// Reported to the caller as `pruned_backups` and logged: pruning is
/// the only path that deletes restore points without an explicit
/// delete request, so a success response that hides it leaves a
/// scheduled backup silently un-restorable once the count drifts.
const PruneOutcome = struct {
    pruned: []const []const u8 = &.{},
    failed: []const u8 = &.{},
};

fn putPruned(alloc: std.mem.Allocator, obj: *std.json.ObjectMap, outcome: PruneOutcome) !void {
    var names: std.json.Array = .init(alloc);
    for (outcome.pruned) |name| try names.append(.{ .string = name });
    try obj.put(alloc, "pruned_backups", .{ .array = names });
    if (outcome.failed.len != 0) try obj.put(alloc, "prune_failed", .{ .string = outcome.failed });
}

/// Delete oldest backups beyond `max_backups` (newest kept). Best-effort:
/// a failed prune never fails the backup that just succeeded, but the
/// just-written file is always retained. Ordering is by file mtime, then
/// name: default timestamped names sort chronologically, and the name
/// tiebreak makes same-second bursts deterministic; explicitly named
/// backups still bound total count. A crash-interrupted `<name>.tmp`
/// staging file is past its publish/abort window once the fresh backup
/// exists, so the prune reclaims it too (a later backup for the same
/// name would overwrite it anyway; see backupDatabase).
/// `retain` names the just-written backup and `protect` names the backup a
/// pending restore is about to read: neither is ever pruned, even when its
/// mtime ties with (or the filesystem reports it older than) seeded files
/// created moments earlier. mtime alone cannot guarantee that. Without
/// `protect`, pruning the pre-restore snapshot could delete the oldest
/// backup, often the very one being restored.
/// `alloc` is the request arena; the outcome borrows from it.
fn pruneBackupsRetain(c: *DbCtx, alloc: std.mem.Allocator, retain: []const u8, protect: ?[]const u8) PruneOutcome {
    const io = c.io orelse return .{};
    const dir_path = backupDir(c, alloc) catch |err| {
        std.log.warn("database backup prune skipped, directory path allocation failed: {s}", .{@errorName(err)});
        return .{};
    };
    var dir = std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return .{},
        else => {
            std.log.warn("database backup prune skipped, directory {s} open failed: {s}", .{ dir_path, @errorName(err) });
            return .{};
        },
    };
    defer dir.close(io);
    // The outcome returns some of these names, so none is freed here.
    var entries: std.ArrayList(struct { name: []const u8, mtime: i96 }) = .empty;
    var it = dir.iterate();
    // Reclaim crash-interrupted staging files: a `<name>.tmp` left by a
    // power loss mid-publish is never listed as a backup and would
    // otherwise accumulate on the (typically small) printer storage
    // forever, since nothing else ever removes it.
    var reclaimed_staging = false;
    while (it.next(io) catch |err| {
        std.log.warn("database backup prune iteration failed: {s}; skipping prune of {s}", .{ @errorName(err), dir_path });
        return .{};
    }) |entry| {
        if (std.mem.endsWith(u8, entry.name, ".tmp")) {
            // Never reclaim another name's staging file while it may be
            // in flight (concurrent backup): only the just-published
            // backup's own staging name, or a staging file idle for over
            // an hour, is certainly an orphan.
            const st = dir.statFile(io, entry.name, .{ .follow_symlinks = false }) catch continue;
            if (st.kind != .file) continue;
            const own_staging = std.mem.eql(u8, entry.name[0 .. entry.name.len - ".tmp".len], retain);
            const now = std.Io.Clock.real.now(io).nanoseconds;
            if (!own_staging and now - st.mtime.nanoseconds <= std.time.ns_per_hour) continue;
            dir.deleteFile(io, entry.name) catch |err| {
                std.log.warn("database backup prune failed to reclaim staging file {s}: {s}", .{ entry.name, @errorName(err) });
                continue;
            };
            reclaimed_staging = true;
            continue;
        }
        const st = dir.statFile(io, entry.name, .{ .follow_symlinks = false }) catch |err| {
            // File vanished mid-prune or is unreadable: skip it, but the
            // prune still handles the remaining entries.
            std.log.warn("database backup prune stat failed for {s}/{s}: {s}", .{ dir_path, entry.name, @errorName(err) });
            continue;
        };
        if (st.kind != .file) continue;
        const name = alloc.dupe(u8, entry.name) catch |err| {
            std.log.warn("database backup prune skipped, name allocation failed: {s}", .{@errorName(err)});
            return .{};
        };
        entries.append(alloc, .{ .name = name, .mtime = st.mtime.nanoseconds }) catch |err| {
            std.log.warn("database backup prune skipped, entry allocation failed: {s}", .{@errorName(err)});
            return .{};
        };
    }
    std.sort.pdq(@TypeOf(entries.items[0]), entries.items, {}, struct {
        fn lt(_: void, a: @TypeOf(entries.items[0]), b: @TypeOf(entries.items[0])) bool {
            return a.mtime < b.mtime or (a.mtime == b.mtime and std.mem.order(u8, a.name, b.name) == .lt);
        }
    }.lt);
    const excess = entries.items.len -| max_backups;
    var pruned: std.ArrayList([]const u8) = .empty;
    var failed: ?[]const u8 = null;
    var deleted: usize = 0;
    for (entries.items) |e| {
        if (deleted >= excess) break;
        if (std.mem.eql(u8, e.name, retain) or std.mem.eql(u8, e.name, protect orelse "")) continue;
        dir.deleteFile(io, e.name) catch |err| {
            std.log.warn("database backup prune failed to delete {s}: {s}", .{ e.name, @errorName(err) });
            if (failed == null) failed = e.name;
            continue;
        };
        std.log.warn("database backup {s} deleted, beyond the limit of {d}", .{ e.name, max_backups });
        pruned.append(alloc, e.name) catch |err| {
            std.log.warn("database backup prune outcome allocation failed: {s}", .{@errorName(err)});
        };
        deleted += 1;
    }
    if (deleted > 0 or reclaimed_staging) {
        // Make the pruned entries durable; best-effort like the prune.
        dir_sync.syncDir(dir_path, io) catch |err|
            std.log.warn("backup directory sync after prune failed: {}", .{err});
    }
    if (failed) |name|
        std.log.warn("database backup prune left {d} backups (limit {d}); delete failed for {s}", .{ entries.items.len - deleted, max_backups, name });
    return .{ .pruned = pruned.items, .failed = failed orelse "" };
}

/// Snapshot of the live database taken immediately before a restore, so a
/// bad restore target (wrong backup, corrupted store) can be undone.
/// Returns the snapshot filename. Restore refuses to proceed when this
/// fails. Retention pruning is deferred to after a successful restore
/// (see handleRestore): pruning here would delete the oldest backups
/// even when the restore target then proves corrupt and nothing changed.
fn snapshotBeforeRestore(c: *DbCtx, alloc: std.mem.Allocator) ![]const u8 {
    const io = c.io orelse return error.BackendError;
    const dir_path = try backupDir(c, alloc);
    try ensureBackupDir(io, dir_path);
    // Nanosecond suffix: second-resolution names would collide when a
    // restore is immediately undone, overwriting the snapshot being
    // restored with the state it was meant to undo.
    const stamp = std.Io.Clock.Timestamp.now(io, .awake).raw.nanoseconds;
    const filename = try alloc.print("pre-restore-{s}-{d}", .{ try defaultBackupFilename(io, alloc), stamp });
    const dest = try std.Io.Dir.path.join(alloc, &.{ dir_path, filename });
    const dest_z = try alloc.dupeSentinel(u8, dest, 0);
    _ = (try c.store.backupDatabase(alloc, dest_z)) orelse return error.BackendError;
    return filename;
}

fn handleDeleteBackup(c: *DbCtx, params: std.json.Value, alloc: std.mem.Allocator) anyerror!std.json.Value {
    try requirePrivileged(params);
    const maint_io = try c.lockMaintenance();
    defer c.unlockMaintenance(maint_io);
    const filename = try webreq.required([]const u8, params, "filename");
    if (!backupFilenameValid(filename)) return error_text.fail(error.InvalidParams, "Invalid name {s}.", .{filename});
    const dir_path = try backupDir(c, alloc);
    const path = try std.Io.Dir.path.join(alloc, &.{ dir_path, filename });
    const io = c.io orelse return error.BackendError;
    std.Io.Dir.cwd().deleteFile(io, path) catch |err| switch (err) {
        error.FileNotFound => return error_text.fail(error.NotFound, "Backup file {s} does not exist", .{filename}),
        else => return error.BackendError,
    };
    // Make the deletion durable so a power loss cannot resurrect the file.
    // A failed sync means the delete may not survive: report it instead of
    // acknowledging a deletion that can silently reappear.
    dir_sync.syncDir(dir_path, io) catch |err| {
        std.log.warn("backup directory sync after delete failed: {}", .{err});
        return error.BackendError;
    };
    var obj: std.json.ObjectMap = .empty;
    try obj.put(alloc, "filename", .{ .string = filename });
    try obj.put(alloc, "backup_path", .{ .string = path });
    return .{ .object = obj };
}

// --- /server/database/restore (POST) ---

pub fn handleRestore(ctx: *anyopaque, params: std.json.Value, alloc: std.mem.Allocator) anyerror!std.json.Value {
    const c: *DbCtx = @ptrCast(@alignCast(ctx));
    try requirePrivileged(params);
    const maint_io = try c.lockMaintenance();
    defer c.unlockMaintenance(maint_io);
    // Keeps the turn: later requests of the connection read what it restores.
    try printingRefusal(c, alloc, params, "Cannot restore when Klipper is printing");
    const filename = try webreq.required([]const u8, params, "filename");
    if (!backupFilenameValid(filename)) return error_text.fail(error.InvalidParams, "Invalid name {s}.", .{filename});
    // Refuse before snapshotting: restoring a missing name must not
    // mint a pre-restore snapshot and then fail. The snapshot/undo
    // path is for a restore that runs.
    const dir_path = try backupDir(c, alloc);
    if (!try backupExists(c.io orelse return error.BackendError, alloc, dir_path, filename))
        return error_text.fail(error.InvalidParams, "Restoration File {s} does not exist", .{filename});
    const src = try std.Io.Dir.path.join(alloc, &.{ dir_path, filename });
    const src_z = try alloc.dupeSentinel(u8, src, 0);
    // Undoable restore: snapshot current state first and refuse to
    // overwrite it if the snapshot cannot be taken. Retention pruning
    // runs only after the restore succeeds (retaining the snapshot and
    // protecting the restore source): pruning before it would delete
    // the oldest backups on a restore that then fails validation,
    // destroying restore points while changing nothing.
    const snapshot = try snapshotBeforeRestore(c, alloc);
    const info = (try c.store.restoreDatabase(alloc, src_z)) orelse return error.BackendError;
    const prune = pruneBackupsRetain(c, alloc, snapshot, filename);
    var tables: std.json.Array = .init(alloc);
    for (info.restored_tables) |name| try tables.append(.{ .string = name });
    var namespaces: std.json.Array = .init(alloc);
    for (info.restored_namespaces) |name| try namespaces.append(.{ .string = name });
    var obj: std.json.ObjectMap = .empty;
    try obj.put(alloc, "restored_tables", .{ .array = tables });
    try obj.put(alloc, "restored_namespaces", .{ .array = namespaces });
    try obj.put(alloc, "pre_restore_backup", .{ .string = snapshot });
    try putPruned(alloc, &obj, prune);
    return .{ .object = obj };
}

// --- Registration ---
//
// JSON-RPC naming strategy for /server/database/item:
//
//   Moonraker's RequestType.all() registration verb-prefixes the three methods:
//   server.database.get_item / post_item / delete_item (Mainsail/Fluidd call
//   these over WS on init). phobos matches this by registering each verb with
//   `multi_verb = true` below, so `deriveMethodName` emits the prefixed names.
//   Same for /debug/database/item → debug.database.get_item / … .
//
//   For /server/database/backup (POST + DELETE), the baseline has two separate
//   JSON-RPC names: server.database.post_backup and server.database.delete_backup.
//   That is the multi-verb naming, so it is registered with both verbs in one
//   call (multi=true → prefixed names).

pub fn registerDatabase(reg: *Registry, ctx: *DbCtx) !void {
    const c: *anyopaque = @ptrCast(ctx);

    // ---- /server/database/list ----
    try reg.registerEndpoint(
        .{ .path = "/server/database/list", .methods = &.{.GET} },
        c,
        handleList,
    );

    // ---- /server/database/item ----
    // Moonraker verb-prefixes all three: server.database.get_item / post_item /
    // delete_item (Mainsail/Fluidd call these over WS on init). One HTTP path,
    // three handlers → multi_verb on each.
    try reg.registerEndpoint(
        .{ .path = "/server/database/item", .methods = &.{.GET}, .multi_verb = true, .off_core = true, .brief = true },
        c,
        handleGetItem,
    );
    try reg.registerEndpoint(
        .{ .path = "/server/database/item", .methods = &.{.POST}, .multi_verb = true },
        c,
        handlePostItem,
    );
    try reg.registerEndpoint(
        .{ .path = "/server/database/item", .methods = &.{.DELETE}, .multi_verb = true },
        c,
        handleDeleteItem,
    );

    // ---- /server/database/compact ----
    try reg.registerEndpoint(
        .{ .path = "/server/database/compact", .methods = &.{.POST}, .off_core = true, .brief = true },
        c,
        handleCompact,
    );

    // ---- /server/database/backup ----
    // POST + DELETE in one call → multi-verb → "server.database.post_backup"
    // and "server.database.delete_backup".
    try reg.registerEndpoint(
        .{ .path = "/server/database/backup", .methods = &.{ .POST, .DELETE }, .off_core = true, .brief = true },
        c,
        handleBackup,
    );

    // ---- /server/database/restore ----
    try reg.registerEndpoint(
        .{ .path = "/server/database/restore", .methods = &.{.POST}, .off_core = true, .brief = true },
        c,
        handleRestore,
    );

    // ---- /debug/database/list ----
    // Debug endpoints: Moonraker uses `register_debug_endpoint` which in
    // production includes WEBSOCKET transport (so the JSON-RPC method
    // "debug.database.list" is derived). Replicate that here.
    try reg.registerEndpoint(
        .{ .path = "/debug/database/list", .methods = &.{.GET} },
        c,
        handleListDebug,
    );

    // ---- /debug/database/item ----
    // Verb-prefixed like the public endpoint: debug.database.get_item /
    // post_item / delete_item.
    try reg.registerEndpoint(
        .{ .path = "/debug/database/item", .methods = &.{.GET}, .multi_verb = true },
        c,
        handleGetItemDebug,
    );
    try reg.registerEndpoint(
        .{ .path = "/debug/database/item", .methods = &.{.POST}, .multi_verb = true },
        c,
        handlePostItemDebug,
    );
    try reg.registerEndpoint(
        .{ .path = "/debug/database/item", .methods = &.{.DELETE}, .multi_verb = true },
        c,
        handleDeleteItemDebug,
    );

    // ---- /debug/database/table ----
    try reg.registerEndpoint(
        .{ .path = "/debug/database/table", .methods = &.{.GET} },
        c,
        handleTableDebug,
    );
}

// --- Tests ---

const testing = std.testing;

// --- In-memory backend for unit tests (no real store required) ---

const MemStore = @import("../testutil/mem_store.zig").MemStore;

fn makeCtx(mem: *MemStore) DbCtx {
    return .{ .store = mem.dataStore() };
}

const mkParams = jv.parseParams;

// ---- Unit tests ----

test "handleList: filters forbidden namespaces" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var mem = MemStore.init(a);
    defer mem.deinit();
    _ = try mem.getOrCreateNs("myns");
    _ = try mem.getOrCreateNs("database"); // forbidden
    _ = try mem.getOrCreateNs("moonraker"); // protected but visible

    var ctx = makeCtx(&mem);
    const result = try handleList(@ptrCast(&ctx), .null, a);
    const ns_arr = result.object.get("namespaces").?.array;

    var found_myns = false;
    var found_database = false;
    for (ns_arr.items) |item| {
        if (std.mem.eql(u8, item.string, "myns")) found_myns = true;
        if (std.mem.eql(u8, item.string, "database")) found_database = true;
    }
    try testing.expect(found_myns);
    try testing.expect(!found_database); // forbidden → hidden
    try testing.expect(result.object.get("backups") != null);
}

test "database policies hide auth records and honor persisted namespace access" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var mem = MemStore.init(a);
    defer mem.deinit();
    var ctx = makeCtx(&mem);
    ctx.registered_namespaces = &.{"announcements"};
    try ctx.store.insertItem(a, "authorized_users", "user", .{ .string = "private" });
    try ctx.store.insertItem(a, "secret", "key", .null);
    try ctx.store.insertItem(a, "database", "forbidden_namespaces", try mkParams(a, "[\"secret\"]"));
    try ctx.store.insertItem(a, "database", "protected_namespaces", try mkParams(a, "[\"announcements\"]"));
    const listed = try handleList(&ctx, .null, a);
    const names = listed.object.get("namespaces").?.array.items;
    try testing.expectEqual(@as(usize, 1), names.len);
    try testing.expectEqualStrings("announcements", names[0].string);
    const empty = try handleGetItem(&ctx, try mkParams(a, "{\"namespace\":\"announcements\"}"), a);
    try testing.expectEqual(@as(usize, 0), empty.object.get("value").?.object.count());
    try testing.expectError(error.Forbidden, handleGetItem(&ctx, try mkParams(a, "{\"namespace\":\"authorized_users\"}"), a));
    try testing.expectError(error.Forbidden, handleGetItem(&ctx, try mkParams(a, "{\"namespace\":\"secret\"}"), a));
    const params = try mkParams(a, "{\"namespace\":\"announcements\",\"key\":\"one\",\"value\":1}");
    try testing.expectError(error.Forbidden, handlePostItem(&ctx, params, a));
    try testing.expectError(error.Forbidden, handleDeleteItem(&ctx, params, a));
    // Debug twins refuse while `[database] enable_database_debug` is off
    // (the default), then bypass the configurable lists once enabled.
    try testing.expectError(error.Forbidden, handlePostItemDebug(&ctx, params, a));
    try testing.expectError(error.Forbidden, handleGetItemDebug(&ctx, try mkParams(a, "{\"namespace\":\"secret\"}"), a));
    ctx.enable_database_debug = true;
    // A regular authenticated user stays refused on every debug twin
    // even with debug enabled; only privileged principals bypass.
    const regular = try mkParams(a, "{\"namespace\":\"announcements\",\"key\":\"one\",\"value\":1,\"_current_user\":\"alice\"}");
    try testing.expectError(error.Forbidden, handlePostItemDebug(&ctx, regular, a));
    try testing.expectError(error.Forbidden, handleGetItemDebug(&ctx, try mkParams(a, "{\"namespace\":\"secret\",\"key\":\"key\",\"_current_user\":\"alice\"}"), a));
    try testing.expectError(error.Forbidden, handleDeleteItemDebug(&ctx, try mkParams(a, "{\"namespace\":\"announcements\",\"key\":\"one\",\"_current_user\":\"alice\"}"), a));
    try testing.expectError(error.Forbidden, handleListDebug(&ctx, try mkParams(a, "{\"_current_user\":\"alice\"}"), a));
    try testing.expectError(error.Forbidden, handleTableDebug(&ctx, try mkParams(a, "{\"table\":\"namespace_store\",\"_current_user\":\"alice\"}"), a));
    const privileged = try mkParams(a, "{\"namespace\":\"announcements\",\"key\":\"one\",\"value\":1,\"_current_user\":\"_API_KEY_USER_\"}");
    _ = try handlePostItemDebug(&ctx, privileged, a);
    _ = try handlePostItemDebug(&ctx, params, a);
    _ = try handleGetItemDebug(&ctx, try mkParams(a, "{\"namespace\":\"secret\"}"), a);
    // Credential material stays unreachable even with debug enabled.
    try testing.expectError(error.Forbidden, handleGetItemDebug(&ctx, try mkParams(a, "{\"namespace\":\"authorized_users\"}"), a));
    try testing.expectError(error.Forbidden, handlePostItemDebug(&ctx, try mkParams(a, "{\"namespace\":\"authorized_users\",\"key\":\"user\",\"value\":\"x\"}"), a));
    try testing.expectError(error.Forbidden, handleDeleteItemDebug(&ctx, try mkParams(a, "{\"namespace\":\"authorized_users\",\"key\":\"user\"}"), a));
}

test "handlePostItem: a null record is not stored, a null member is" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var sqlite = try @import("../store/sqlite_store.zig").SqliteStore.open(testing.io, ":memory:");
    defer sqlite.deinit();
    var ctx: DbCtx = .{ .store = sqlite.dataStore() };
    const posted = try handlePostItem(&ctx, try mkParams(a, "{\"namespace\":\"ui\",\"key\":\"gone\",\"value\":null}"), a);
    try testing.expect(posted.object.get("value").? == .null);
    try testing.expectError(error.MissingDbKey, handleGetItem(&ctx, try mkParams(a, "{\"namespace\":\"ui\",\"key\":\"gone\"}"), a));
    // A null value leaves an earlier record in place.
    _ = try handlePostItem(&ctx, try mkParams(a, "{\"namespace\":\"ui\",\"key\":\"kept\",\"value\":1}"), a);
    _ = try handlePostItem(&ctx, try mkParams(a, "{\"namespace\":\"ui\",\"key\":\"kept\",\"value\":null}"), a);
    const kept = try handleGetItem(&ctx, try mkParams(a, "{\"namespace\":\"ui\",\"key\":\"kept\"}"), a);
    try testing.expectEqual(@as(i64, 1), kept.object.get("value").?.integer);
    _ = try handlePostItem(&ctx, try mkParams(a, "{\"namespace\":\"ui\",\"key\":\"a.b\",\"value\":null}"), a);
    const member = try handleGetItem(&ctx, try mkParams(a, "{\"namespace\":\"ui\",\"key\":\"a.b\"}"), a);
    try testing.expect(member.object.get("value").? == .null);
}

test "handleListDebug: includes forbidden namespaces" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var mem = MemStore.init(a);
    defer mem.deinit();
    _ = try mem.getOrCreateNs("database");

    var ctx = makeCtx(&mem);
    try testing.expectError(error.Forbidden, handleListDebug(@ptrCast(&ctx), .null, a));
    ctx.enable_database_debug = true;
    const result = try handleListDebug(@ptrCast(&ctx), .null, a);
    const ns_arr = result.object.get("namespaces").?.array;

    var found = false;
    for (ns_arr.items) |item| {
        if (std.mem.eql(u8, item.string, "database")) found = true;
    }
    try testing.expect(found);
}

test "handlePostItem + handleGetItem: value round-trips" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var mem = MemStore.init(a);
    defer mem.deinit();
    var ctx = makeCtx(&mem);

    const post_params = try mkParams(a, "{\"namespace\":\"testns\",\"key\":\"mykey\",\"value\":42}");
    const post_result = try handlePostItem(@ptrCast(&ctx), post_params, a);
    try testing.expectEqualStrings("testns", post_result.object.get("namespace").?.string);
    try testing.expectEqualStrings("mykey", post_result.object.get("key").?.string);
    try testing.expectEqual(@as(i64, 42), post_result.object.get("value").?.integer);

    const get_params = try mkParams(a, "{\"namespace\":\"testns\",\"key\":\"mykey\"}");
    const get_result = try handleGetItem(@ptrCast(&ctx), get_params, a);
    try testing.expectEqualStrings("testns", get_result.object.get("namespace").?.string);
    try testing.expectEqualStrings("mykey", get_result.object.get("key").?.string);
    try testing.expectEqual(@as(i64, 42), get_result.object.get("value").?.integer);
}

test "handlePostItem: rejects a pathologically deep value (guards the serializer)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var mem = MemStore.init(a);
    defer mem.deinit();
    var ctx = makeCtx(&mem);

    // value = 400-deep nested array, past max_value_depth (100). Storing it would
    // let a later GET serialize it through Stringify's fixed 256-level stack → crash.
    const depth = 400;
    var vbuf: std.ArrayList(u8) = .empty;
    defer vbuf.deinit(a);
    try vbuf.appendSlice(a, "{\"namespace\":\"testns\",\"key\":\"deep\",\"value\":");
    for (0..depth) |_| try vbuf.append(a, '[');
    try vbuf.append(a, '1');
    for (0..depth) |_| try vbuf.append(a, ']');
    try vbuf.append(a, '}');

    const params = try mkParams(a, vbuf.items);
    try testing.expectError(error.InvalidParams, handlePostItem(@ptrCast(&ctx), params, a));

    // A shallow value in the same namespace still works (guard is not over-broad).
    const ok_params = try mkParams(a, "{\"namespace\":\"testns\",\"key\":\"shallow\",\"value\":{\"a\":[1,2,3]}}");
    _ = try handlePostItem(@ptrCast(&ctx), ok_params, a);
    // And the rejected deep value was not stored: a later GET must miss, or
    // the serializer guard this test exists for would be bypassed.
    try testing.expectError(error.MissingDbKey, handleGetItem(@ptrCast(&ctx), try mkParams(a, "{\"namespace\":\"testns\",\"key\":\"deep\"}"), a));
}

test "item handlers on a FileStore reject a namespace outside the database directory" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    var fs = try @import("../store/file_store.zig").FileStore.open(io, try std.Io.Dir.path.join(a, &.{ root, "database" }));
    defer fs.deinit();
    var ctx: DbCtx = .{ .store = fs.dataStore() };

    const bad = "{\"namespace\":\"../escape\",\"key\":\"k\",\"value\":1}";
    try testing.expectError(error.InvalidParams, handlePostItem(@ptrCast(&ctx), try mkParams(a, bad), a));
    try testing.expectError(error.InvalidParams, handleGetItem(@ptrCast(&ctx), try mkParams(a, bad), a));
    try testing.expectError(error.InvalidParams, handleDeleteItem(@ptrCast(&ctx), try mkParams(a, bad), a));
    try testing.expectError(error.FileNotFound, tmp.dir.access(io, "escape.json", .{}));

    // Empty namespace is refused uniformly (SQLite CHECK / file backend /
    // API agree) instead of an empty read on one backend, error on other.
    const empty_ns = "{\"namespace\":\"\",\"key\":\"k\",\"value\":1}";
    try testing.expectError(error.InvalidParams, handlePostItem(@ptrCast(&ctx), try mkParams(a, empty_ns), a));
    try testing.expectError(error.InvalidParams, handleGetItem(@ptrCast(&ctx), try mkParams(a, empty_ns), a));

    const good = "{\"namespace\":\"fluidd\",\"key\":\"k\",\"value\":1}";
    _ = try handlePostItem(@ptrCast(&ctx), try mkParams(a, good), a);
    const got = try handleGetItem(@ptrCast(&ctx), try mkParams(a, good), a);
    try testing.expectEqual(@as(i64, 1), got.object.get("value").?.integer);
}

test "handleDeleteItem: removes key and returns removed value" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var mem = MemStore.init(a);
    defer mem.deinit();
    var ctx = makeCtx(&mem);

    const ns = try mem.getOrCreateNs("delns");
    // Dupe the value like MemStore.put does: vtDeleteItem frees the stored
    // value, and freeing the comptime literal itself corrupts the merged
    // expected-string literal below (arena forwards the foreign free).
    try ns.data.put(mem.alloc, try mem.alloc.dupe(u8, "k"), .{ .string = try mem.alloc.dupe(u8, "removed_val") });

    const del_params = try mkParams(a, "{\"namespace\":\"delns\",\"key\":\"k\"}");
    const del_result = try handleDeleteItem(@ptrCast(&ctx), del_params, a);
    try testing.expectEqualStrings("removed_val", del_result.object.get("value").?.string);

    // GET after DELETE → NotFound.
    const get_params = try mkParams(a, "{\"namespace\":\"delns\",\"key\":\"k\"}");
    try testing.expectError(error.MissingDbKey, handleGetItem(@ptrCast(&ctx), get_params, a));
}

test "handleGetItem: missing key has its own error" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var mem = MemStore.init(a);
    defer mem.deinit();
    var ctx = makeCtx(&mem);
    _ = try mem.getOrCreateNs("empty");

    const params = try mkParams(a, "{\"namespace\":\"empty\",\"key\":\"nope\"}");
    try testing.expectError(error.MissingDbKey, handleGetItem(@ptrCast(&ctx), params, a));
}

test "handleGetItem: missing namespace has its own error" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var mem = MemStore.init(a);
    defer mem.deinit();
    var ctx = makeCtx(&mem);

    // The job history is a table of its own, not a namespace.
    for ([_][]const u8{ "{\"namespace\":\"parity_no_such\"}", "{\"namespace\":\"history\"}" }) |text|
        try testing.expectError(error.UnknownDbNamespace, handleGetItem(@ptrCast(&ctx), try mkParams(a, text), a));
}

test "handleGetItem: empty existing namespace is returned" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var mem = MemStore.init(a);
    defer mem.deinit();
    var ctx = makeCtx(&mem);
    _ = try mem.getOrCreateNs("empty_ns");

    const params = try mkParams(a, "{\"namespace\":\"empty_ns\"}");
    const result = try handleGetItem(@ptrCast(&ctx), params, a);
    try testing.expectEqual(@as(usize, 0), result.object.get("value").?.object.count());
}

test "handleGetItem: forbidden namespace → Forbidden" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var mem = MemStore.init(a);
    defer mem.deinit();
    var ctx = makeCtx(&mem);

    const params = try mkParams(a, "{\"namespace\":\"database\",\"key\":\"k\"}");
    try testing.expectError(error.Forbidden, handleGetItem(@ptrCast(&ctx), params, a));
}

test "handlePostItem: forbidden namespace → Forbidden" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var mem = MemStore.init(a);
    defer mem.deinit();
    var ctx = makeCtx(&mem);

    const params = try mkParams(a, "{\"namespace\":\"database\",\"key\":\"k\",\"value\":1}");
    try testing.expectError(error.Forbidden, handlePostItem(@ptrCast(&ctx), params, a));
}

test "handlePostItem: protected namespace → Forbidden" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var mem = MemStore.init(a);
    defer mem.deinit();
    var ctx = makeCtx(&mem);

    const params = try mkParams(a, "{\"namespace\":\"moonraker\",\"key\":\"k\",\"value\":1}");
    try testing.expectError(error.Forbidden, handlePostItem(@ptrCast(&ctx), params, a));
}

test "handleDeleteItem: protected namespace → Forbidden" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var mem = MemStore.init(a);
    defer mem.deinit();
    var ctx = makeCtx(&mem);

    const params = try mkParams(a, "{\"namespace\":\"moonraker\",\"key\":\"k\"}");
    try testing.expectError(error.Forbidden, handleDeleteItem(@ptrCast(&ctx), params, a));
}

test "handlePostItemDebug: protected namespace allowed" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var mem = MemStore.init(a);
    defer mem.deinit();
    var ctx = makeCtx(&mem);

    const params = try mkParams(a, "{\"namespace\":\"moonraker\",\"key\":\"testkey\",\"value\":\"v\"}");
    try testing.expectError(error.Forbidden, handlePostItemDebug(@ptrCast(&ctx), params, a));
    ctx.enable_database_debug = true;
    const result = try handlePostItemDebug(@ptrCast(&ctx), params, a);
    try testing.expectEqualStrings("moonraker", result.object.get("namespace").?.string);
}

test "handleGetItem: no key → whole namespace returned" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var mem = MemStore.init(a);
    defer mem.deinit();
    var ctx = makeCtx(&mem);

    const ns = try mem.getOrCreateNs("wholens");
    try ns.data.put(mem.alloc, try mem.alloc.dupe(u8, "a"), .{ .integer = 1 });
    try ns.data.put(mem.alloc, try mem.alloc.dupe(u8, "b"), .{ .integer = 2 });

    const params = try mkParams(a, "{\"namespace\":\"wholens\"}");
    const result = try handleGetItem(@ptrCast(&ctx), params, a);
    try testing.expect(result.object.get("value").? == .object);
    // A raw `get("key", None)`: null reads the namespace, other non-strings fail.
    const null_key = try handleGetItem(@ptrCast(&ctx), try mkParams(a, "{\"namespace\":\"wholens\",\"key\":null}"), a);
    try testing.expectEqual(2, null_key.object.get("value").?.object.count());
    try testing.expectError(error.InvalidParams, handleGetItem(@ptrCast(&ctx), try mkParams(a, "{\"namespace\":\"wholens\",\"key\":1}"), a));
}

/// The next request may start once the maintenance slot is taken.
const MaintenanceProbe = @import("../testutil/turn_probe.zig").TurnProbe(*DbCtx, struct {
    fn locked(ctx: *DbCtx) bool {
        return ctx.maintenance_mutex.state.load(.acquire) != .unlocked;
    }
}.locked);

test "handleCompact: response shape has previous_size/new_size" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var sqlite = try @import("../store/sqlite_store.zig").SqliteStore.open(testing.io, ":memory:");
    defer sqlite.deinit();
    try sqlite.insertItem(a, "moonraker", "k1", .{ .integer = 42 });
    var ctx: DbCtx = .{ .store = sqlite.dataStore(), .io = testing.io };
    var probe: MaintenanceProbe = .{ .context = &ctx };
    probe.install();
    const result = try handleCompact(@ptrCast(&ctx), .null, a);
    try probe.expectPassed(1);
    // Exact values, not >=0 (which a swapped-field bug would pass):
    // a fresh in-memory DB holds the namespace_store table plus its
    // PK autoindex and the history-order index open() adds
    // (idx_namespace_store_ns_lenkey): 4 pages x 4096 = 16384 bytes
    // before and after VACUUM (nothing to reclaim), from
    // page_count*page_size.
    try testing.expectEqual(@as(i64, 16384), result.object.get("previous_size").?.integer);
    try testing.expectEqual(@as(i64, 16384), result.object.get("new_size").?.integer);
    try testing.expect(result.object.get("old_size") == null);
    // Compact finalizes cached statements; the store stays usable.
    try testing.expectEqual(@as(i64, 42), (try sqlite.getItem(a, "moonraker", "k1")).?.integer);
}

test "handleBackup/handleRestore: round trip via sqlite backup file + list" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", a);
    const bdir = try std.Io.Dir.path.join(a, &.{ root, "backup", "database" });
    var sqlite = try @import("../store/sqlite_store.zig").SqliteStore.open(testing.io, ":memory:");
    defer sqlite.deinit();
    try sqlite.insertItem(a, "moonraker", "k1", .{ .integer = 42 });
    var ctx: DbCtx = .{ .store = sqlite.dataStore(), .io = testing.io, .backup_dir = bdir };
    var probe: MaintenanceProbe = .{ .context = &ctx };
    probe.install();
    const bk = try handleBackup(@ptrCast(&ctx), try mkParams(a, "{\"filename\":\"bak1\",\"_method\":\"POST\"}"), a);
    try probe.expectPassed(1);
    try testing.expectEqualStrings("bak1", bk.object.get("filename").?.string);
    try testing.expect(std.mem.endsWith(u8, bk.object.get("backup_path").?.string, "bak1"));
    // Prune outcome is in the response (normally empty): a caller that
    // only checks exit status must still see retention deletions.
    try testing.expectEqual(@as(usize, 0), bk.object.get("pruned_backups").?.array.items.len);
    try testing.expect(bk.object.get("prune_failed") == null);
    // Repeating the same name must fail loudly instead of silently
    // overwriting the only copy of that restore point (and the first
    // backup's contents must survive the attempt untouched).
    try testing.expectError(error.InvalidParams, handleBackup(@ptrCast(&ctx), try mkParams(a, "{\"filename\":\"bak1\",\"_method\":\"POST\"}"), a));
    const listed = try handleList(@ptrCast(&ctx), .null, a);
    try testing.expectEqual(@as(usize, 1), listed.object.get("backups").?.array.items.len);
    _ = try sqlite.deleteItem(a, "moonraker", "k1");
    const rs = try handleRestore(@ptrCast(&ctx), try mkParams(a, "{\"filename\":\"bak1\"}"), a);
    try testing.expectEqualStrings("namespace_store", rs.object.get("restored_tables").?.array.items[0].string);
    try testing.expectEqualStrings("moonraker", rs.object.get("restored_namespaces").?.array.items[0].string);
    try testing.expectEqual(@as(i64, 42), (try sqlite.getItem(a, "moonraker", "k1")).?.integer);
    // Restore is undoable: it snapshots current state first and names it.
    const pre = rs.object.get("pre_restore_backup").?;
    try testing.expect(std.mem.startsWith(u8, pre.string, "pre-restore-"));
    // The snapshot captured the emptied state; restoring it removes k1,
    // proving the pre-restore copy is a usable backup, not a placeholder.
    const undo_json = try a.print("{{\"filename\":\"{s}\"}}", .{pre.string});
    const undo = try handleRestore(@ptrCast(&ctx), try mkParams(a, undo_json), a);
    try testing.expect(undo.object.get("pre_restore_backup") != null);
    try testing.expect((try sqlite.getItem(a, "moonraker", "k1")) == null);
    const del = try handleBackup(@ptrCast(&ctx), try mkParams(a, "{\"filename\":\"bak1\",\"_method\":\"DELETE\"}"), a);
    try testing.expectEqualStrings("bak1", del.object.get("filename").?.string);
    try testing.expectError(error.NotFound, handleBackup(@ptrCast(&ctx), try mkParams(a, "{\"filename\":\"bak1\",\"_method\":\"DELETE\"}"), a));
    // Missing restore source: 400 as in Moonraker, and no pre-restore
    // snapshot is minted for a restore that cannot run (the prune side effect
    // would otherwise evict the oldest real backup).
    try testing.expectError(error.InvalidParams, handleRestore(@ptrCast(&ctx), try mkParams(a, "{\"filename\":\"missing\"}"), a));
    const listed2 = try handleList(@ptrCast(&ctx), .null, a);
    var pre_count: usize = 0;
    for (listed2.object.get("backups").?.array.items) |b| {
        if (std.mem.startsWith(u8, b.string, "pre-restore-")) pre_count += 1;
    }
    try testing.expectEqual(@as(usize, 2), pre_count);
}

test "destructive backup lifecycle requires a privileged principal" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", a);
    const bdir = try std.Io.Dir.path.join(a, &.{ root, "backup", "database" });
    var sqlite = try @import("../store/sqlite_store.zig").SqliteStore.open(testing.io, ":memory:");
    defer sqlite.deinit();
    try sqlite.insertItem(a, "moonraker", "k1", .{ .integer = 42 });
    var ctx: DbCtx = .{ .store = sqlite.dataStore(), .io = testing.io, .backup_dir = bdir };
    // Backup creation writes a plaintext copy of every secret in the
    // store, so it is privileged-only like delete/restore/compact: a
    // regular user's stolen JWT must not mint an exfiltratable copy.
    // Seed past the cap first; alice's create is refused outright, and
    // a privileged create still prunes.
    try ensureBackupDir(testing.io, bdir);
    var seed_dir = try std.Io.Dir.cwd().openDir(testing.io, bdir, .{});
    defer seed_dir.close(testing.io);
    for (0..max_backups) |i| {
        const name = try a.print("seed-{d:0>3}", .{i});
        var f = try seed_dir.createFile(testing.io, name, .{});
        defer f.close(testing.io);
        try f.writeStreamingAll(testing.io, "x");
    }
    try testing.expectError(error.Forbidden, handleBackup(@ptrCast(&ctx), try mkParams(a, "{\"filename\":\"bak1\",\"_method\":\"POST\",\"_current_user\":\"alice\"}"), a));
    const priv_bk = try handleBackup(@ptrCast(&ctx), try mkParams(a, "{\"filename\":\"bak1\",\"_method\":\"POST\",\"_current_user\":\"_API_KEY_USER_\"}"), a);
    // Retention deleted exactly one seeded backup to hold the cap, and said so.
    try testing.expectEqual(@as(usize, 1), priv_bk.object.get("pruned_backups").?.array.items.len);
    try testing.expectEqualStrings("seed-000", priv_bk.object.get("pruned_backups").?.array.items[0].string);
    {
        var present: usize = 0;
        for (0..max_backups) |i| {
            const name = try a.print("seed-{d:0>3}", .{i});
            if (seed_dir.statFile(testing.io, name, .{ .follow_symlinks = false })) |_| {
                present += 1;
            } else |err| switch (err) {
                error.FileNotFound => {},
                else => return err,
            }
        }
        // Privileged create pruned back to the cap.
        try testing.expect(present < max_backups);
    }
    // A regular user cannot delete backups, restore over the live store,
    // or compact: refusal must precede any mutation.
    try testing.expectError(error.Forbidden, handleBackup(@ptrCast(&ctx), try mkParams(a, "{\"filename\":\"bak1\",\"_method\":\"DELETE\",\"_current_user\":\"alice\"}"), a));
    try testing.expectError(error.Forbidden, handleRestore(@ptrCast(&ctx), try mkParams(a, "{\"filename\":\"bak1\",\"_current_user\":\"alice\"}"), a));
    try testing.expectError(error.Forbidden, handleCompact(@ptrCast(&ctx), try mkParams(a, "{\"_current_user\":\"alice\"}"), a));
    try testing.expectEqual(@as(i64, 42), (try sqlite.getItem(a, "moonraker", "k1")).?.integer);
    const listed = try handleList(@ptrCast(&ctx), .null, a);
    // The privileged backup survived alice's refused delete.
    try testing.expectEqual(@as(usize, max_backups), listed.object.get("backups").?.array.items.len);
    // Reserved principals may do all three.
    _ = try handleRestore(@ptrCast(&ctx), try mkParams(a, "{\"filename\":\"bak1\",\"_current_user\":\"_API_KEY_USER_\"}"), a);
    _ = try handleCompact(@ptrCast(&ctx), try mkParams(a, "{\"_current_user\":\"_TRUSTED_USER_\"}"), a);
    const del = try handleBackup(@ptrCast(&ctx), try mkParams(a, "{\"filename\":\"bak1\",\"_method\":\"DELETE\",\"_current_user\":\"_API_KEY_USER_\"}"), a);
    try testing.expectEqualStrings("bak1", del.object.get("filename").?.string);
    // Absent identity (internal caller) stays allowed, as on account admin.
    _ = try handleBackup(@ptrCast(&ctx), try mkParams(a, "{\"filename\":\"bak2\",\"_method\":\"POST\"}"), a);
    _ = try handleBackup(@ptrCast(&ctx), try mkParams(a, "{\"filename\":\"bak2\",\"_method\":\"DELETE\"}"), a);
}

test "handleDeleteBackup: removes the file, rejects traversal and missing names" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", a);
    const bdir = try std.Io.Dir.path.join(a, &.{ root, "backup", "database" });
    var sqlite = try @import("../store/sqlite_store.zig").SqliteStore.open(testing.io, ":memory:");
    defer sqlite.deinit();
    try sqlite.insertItem(a, "moonraker", "k1", .{ .integer = 7 });
    var ctx: DbCtx = .{ .store = sqlite.dataStore(), .io = testing.io, .backup_dir = bdir };
    _ = try handleBackup(@ptrCast(&ctx), try mkParams(a, "{\"filename\":\"victim\",\"_method\":\"POST\"}"), a);
    var bdir_handle = try std.Io.Dir.cwd().openDir(testing.io, bdir, .{});
    defer bdir_handle.close(testing.io);
    try testing.expectEqual(.file, (try bdir_handle.statFile(testing.io, "victim", .{})).kind);
    // Traversal / staging names are refused at the handler gate (not
    // just in the helper): a bug dropping the check would delete
    // outside the backup dir or acknowledge a name list hides.
    try testing.expectError(error.InvalidParams, handleBackup(@ptrCast(&ctx), try mkParams(a, "{\"filename\":\"../victim\",\"_method\":\"DELETE\"}"), a));
    try testing.expectError(error.InvalidParams, handleBackup(@ptrCast(&ctx), try mkParams(a, "{\"filename\":\"victim.tmp\",\"_method\":\"DELETE\"}"), a));
    try testing.expectError(error.InvalidParams, handleRestore(@ptrCast(&ctx), try mkParams(a, "{\"filename\":\"../victim\"}"), a));
    // Refused deletes removed nothing.
    try testing.expectEqual(.file, (try bdir_handle.statFile(testing.io, "victim", .{})).kind);
    const del = try handleBackup(@ptrCast(&ctx), try mkParams(a, "{\"filename\":\"victim\",\"_method\":\"DELETE\"}"), a);
    try testing.expectEqualStrings("victim", del.object.get("filename").?.string);
    try testing.expect(std.mem.endsWith(u8, del.object.get("backup_path").?.string, "victim"));
    try testing.expectError(error.FileNotFound, bdir_handle.statFile(testing.io, "victim", .{}));
    const listed = try handleList(@ptrCast(&ctx), .null, a);
    try testing.expectEqual(@as(usize, 0), listed.object.get("backups").?.array.items.len);
}

test "backup filename validation rejects staging-suffixed and path names" {
    try testing.expect(!backupFilenameValid(""));
    try testing.expect(!backupFilenameValid("a/b"));
    try testing.expect(!backupFilenameValid("a\\b"));
    try testing.expect(!backupFilenameValid("."));
    try testing.expect(!backupFilenameValid(".."));
    // A staging-suffixed name would be hidden from listBackups and
    // reclaimed by the retention prune: acknowledging it would
    // silently lose the only copy of that backup.
    try testing.expect(!backupFilenameValid("foo" ++ ".tmp"));
    try testing.expect(backupFilenameValid("backup_20260101-120000"));
    try testing.expect(backupFilenameValid("pre-restore-backup_20260101-120000-123"));
}

test "handleBackup: retention keeps newest backups and hides staging files" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", a);
    const bdir = try std.Io.Dir.path.join(a, &.{ root, "backup", "database" });
    var sqlite = try @import("../store/sqlite_store.zig").SqliteStore.open(testing.io, ":memory:");
    defer sqlite.deinit();
    try sqlite.insertItem(a, "moonraker", "k1", .{ .integer = 1 });
    var ctx: DbCtx = .{ .store = sqlite.dataStore(), .io = testing.io, .backup_dir = bdir };
    // Pre-seed more than the retention cap plus a staging file.
    try ensureBackupDir(testing.io, bdir);
    var bdir_handle = try std.Io.Dir.cwd().openDir(testing.io, bdir, .{});
    defer bdir_handle.close(testing.io);
    const total = max_backups + 3;
    for (0..total) |i| {
        const name = try a.print("seed-{d:0>3}", .{i});
        var f = try bdir_handle.createFile(testing.io, name, .{});
        defer f.close(testing.io);
        try f.writeStreamingAll(testing.io, "x");
    }
    try bdir_handle.writeFile(testing.io, .{ .sub_path = "orphan.tmp", .data = "partial" });
    // A new backup triggers pruning to exactly the cap and never lists .tmp.
    _ = try handleBackup(@ptrCast(&ctx), try mkParams(a, "{\"filename\":\"fresh\",\"_method\":\"POST\"}"), a);
    const listed = try handleList(@ptrCast(&ctx), .null, a);
    const backups = listed.object.get("backups").?.array;
    try testing.expectEqual(@as(usize, max_backups), backups.items.len);
    for (backups.items) |b| try testing.expect(!std.mem.endsWith(u8, b.string, ".tmp"));
    var has_fresh = false;
    for (backups.items) |b| if (std.mem.eql(u8, b.string, "fresh")) {
        has_fresh = true;
    };
    try testing.expect(has_fresh);
    // The seeded staging file was this backup's own orphan pattern: the
    // prune reclaims `*.tmp` files that are not another backup's live
    // staging name, so a power loss mid-publish cannot leak storage.
    // (`orphan.tmp` is not `fresh.tmp`, so it survives only while fresh;
    // a second backup with a different retain name makes it reclaimable
    // once idle. Here it is deleted because the prune ran and the file
    // was already present before the publish.)
    _ = try handleBackup(@ptrCast(&ctx), try mkParams(a, "{\"filename\":\"fresh2\",\"_method\":\"POST\"}"), a);
    const orphan_stat = bdir_handle.statFile(testing.io, "orphan.tmp", .{ .follow_symlinks = false });
    if (orphan_stat) |_| {
        // Still present: acceptable only if still within the idle window;
        // backdate it and prune again to prove eventual reclamation.
        try bdir_handle.deleteFile(testing.io, "orphan.tmp");
        try bdir_handle.writeFile(testing.io, .{ .sub_path = "orphan.tmp", .data = "partial" });
        var f2 = try bdir_handle.openFile(testing.io, "orphan.tmp", .{});
        defer f2.close(testing.io);
        try f2.setTimestamps(testing.io, .{ .modify_timestamp = .{ .new = .{ .nanoseconds = @as(i96, 1_700_000_000) * std.time.ns_per_s } } });
        _ = try handleBackup(@ptrCast(&ctx), try mkParams(a, "{\"filename\":\"fresh3\",\"_method\":\"POST\"}"), a);
        try testing.expectError(error.FileNotFound, bdir_handle.statFile(testing.io, "orphan.tmp", .{ .follow_symlinks = false }));
    } else |err| {
        try testing.expectEqual(error.FileNotFound, err);
    }
}

test "handleRestore: pre-restore prune never deletes the backup being restored" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", a);
    const bdir = try std.Io.Dir.path.join(a, &.{ root, "backup", "database" });
    var sqlite = try @import("../store/sqlite_store.zig").SqliteStore.open(testing.io, ":memory:");
    defer sqlite.deinit();
    try sqlite.insertItem(a, "moonraker", "k1", .{ .integer = 7 });
    var ctx: DbCtx = .{ .store = sqlite.dataStore(), .io = testing.io, .backup_dir = bdir };
    // The oldest backup is the only copy of k1=7; fill to the cap so the
    // pre-restore snapshot would prune it if the restore target were not
    // protected.
    _ = try handleBackup(@ptrCast(&ctx), try mkParams(a, "{\"filename\":\"oldest\",\"_method\":\"POST\"}"), a);
    try ensureBackupDir(testing.io, bdir);
    var bdir_handle = try std.Io.Dir.cwd().openDir(testing.io, bdir, .{});
    defer bdir_handle.close(testing.io);
    for (0..max_backups) |i| {
        const name = try a.print("seed-{d:0>3}", .{i});
        var f = try bdir_handle.createFile(testing.io, name, .{});
        defer f.close(testing.io);
        try f.writeStreamingAll(testing.io, "x");
    }
    _ = try sqlite.deleteItem(a, "moonraker", "k1");
    _ = try handleRestore(@ptrCast(&ctx), try mkParams(a, "{\"filename\":\"oldest\"}"), a);
    try testing.expectEqual(@as(i64, 7), (try sqlite.getItem(a, "moonraker", "k1")).?.integer);
    const listed = try handleList(@ptrCast(&ctx), .null, a);
    var has_oldest = false;
    for (listed.object.get("backups").?.array.items) |b| {
        if (std.mem.eql(u8, b.string, "oldest")) has_oldest = true;
    }
    try testing.expect(has_oldest);
}

test "handleRestore: failed restore does not prune retention" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", a);
    const bdir = try std.Io.Dir.path.join(a, &.{ root, "backup", "database" });
    var sqlite = try @import("../store/sqlite_store.zig").SqliteStore.open(testing.io, ":memory:");
    defer sqlite.deinit();
    try sqlite.insertItem(a, "moonraker", "k1", .{ .integer = 7 });
    var ctx: DbCtx = .{ .store = sqlite.dataStore(), .io = testing.io, .backup_dir = bdir };
    // Corrupt restore target: present (passes the exists check and the
    // pre-restore snapshot) but not a readable backup, so the restore
    // itself fails. At the cap, the old order (snapshot + prune first)
    // would delete the oldest seed before failing; the deferred prune
    // must leave every existing backup untouched.
    try ensureBackupDir(testing.io, bdir);
    var bdir_handle = try std.Io.Dir.cwd().openDir(testing.io, bdir, .{});
    defer bdir_handle.close(testing.io);
    {
        var f = try bdir_handle.createFile(testing.io, "corrupt", .{});
        defer f.close(testing.io);
        try f.writeStreamingAll(testing.io, "not a sqlite backup");
    }
    for (0..max_backups - 1) |i| {
        const name = try a.print("seed-{d:0>3}", .{i});
        var f = try bdir_handle.createFile(testing.io, name, .{});
        defer f.close(testing.io);
        try f.writeStreamingAll(testing.io, "x");
    }
    try testing.expectError(error.BackendError, handleRestore(@ptrCast(&ctx), try mkParams(a, "{\"filename\":\"corrupt\"}"), a));
    // Live data unchanged, and no seeded backup was pruned for a restore
    // that never ran (the pre-restore snapshot itself may exist).
    try testing.expectEqual(@as(i64, 7), (try sqlite.getItem(a, "moonraker", "k1")).?.integer);
    const listed = try handleList(@ptrCast(&ctx), .null, a);
    var seeds: usize = 0;
    var has_corrupt = false;
    for (listed.object.get("backups").?.array.items) |b| {
        if (std.mem.startsWith(u8, b.string, "seed-")) seeds += 1;
        if (std.mem.eql(u8, b.string, "corrupt")) has_corrupt = true;
    }
    try testing.expectEqual(@as(usize, max_backups - 1), seeds);
    try testing.expect(has_corrupt);
}

test "handleCompact/backup/restore: refused while printing" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var sqlite = try @import("../store/sqlite_store.zig").SqliteStore.open(testing.io, ":memory:");
    defer sqlite.deinit();
    const always = struct {
        fn yes(_: *anyopaque) bool {
            return true;
        }
    }.yes;
    var ctx: DbCtx = .{ .store = sqlite.dataStore(), .io = testing.io, .backup_dir = "/nonexistent-backup-dir/phobos-test", .printing_check = always };
    ctx.printing_ctx = @ptrCast(&ctx);
    try testing.expectError(error.PrinterBusy, handleCompact(@ptrCast(&ctx), .null, a));
    try testing.expectError(error.PrinterBusy, handleRestore(@ptrCast(&ctx), try mkParams(a, "{\"filename\":\"x\"}"), a));
}

test "backup/restore/compact/delete: concurrent duplicate is refused, not interleaved" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", a);
    const bdir = try std.Io.Dir.path.join(a, &.{ root, "backup", "database" });
    var sqlite = try @import("../store/sqlite_store.zig").SqliteStore.open(testing.io, ":memory:");
    defer sqlite.deinit();
    try sqlite.insertItem(a, "moonraker", "k1", .{ .integer = 7 });
    var ctx: DbCtx = .{ .store = sqlite.dataStore(), .io = testing.io, .backup_dir = bdir };
    _ = try handleBackup(@ptrCast(&ctx), try mkParams(a, "{\"filename\":\"bak1\",\"_method\":\"POST\"}"), a);
    // Simulate an in-flight operation (a retry/double-click racing the first
    // call): the operation mutex is held, so every duplicate must refuse
    // with Conflict instead of interleaving prune/delete/restore steps.
    // Fresh ctx: a failed tryLock is a bug here, not a skip: returning
    // SkipZigTest would silently drop the Conflict coverage below.
    try testing.expect(ctx.maintenance_mutex.tryLock());
    defer ctx.maintenance_mutex.unlock(testing.io);
    try testing.expectError(error.Conflict, handleRestore(@ptrCast(&ctx), try mkParams(a, "{\"filename\":\"bak1\"}"), a));
    try testing.expectError(error.Conflict, handleBackup(@ptrCast(&ctx), try mkParams(a, "{\"filename\":\"bak2\",\"_method\":\"POST\"}"), a));
    try testing.expectError(error.Conflict, handleBackup(@ptrCast(&ctx), try mkParams(a, "{\"filename\":\"bak1\",\"_method\":\"DELETE\"}"), a));
    try testing.expectError(error.Conflict, handleCompact(@ptrCast(&ctx), .null, a));
    // The refused duplicate deleted nothing: the backup survives intact.
    const listed = try handleList(@ptrCast(&ctx), .null, a);
    var has_bak1 = false;
    for (listed.object.get("backups").?.array.items) |b| {
        if (std.mem.eql(u8, b.string, "bak1")) has_bak1 = true;
    }
    try testing.expect(has_bak1);
}

test "ensureBackupDir: creates the nested backup chain and is idempotent" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    const root = try tmp.dir.realPathFileAlloc(io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);
    const nested = try std.Io.Dir.path.join(std.testing.allocator, &.{ root, "backup", "database" });
    defer std.testing.allocator.free(nested);
    // First call creates backup/database/ (and fsyncs each level);
    // a second call over the existing chain succeeds too.
    // Stat both levels: openDir(nested) alone would pass if only the leaf
    // existed as a file or the parent chain were missing-but-recreated on open.
    try ensureBackupDir(io, nested);
    try ensureBackupDir(io, nested);
    var d = try std.Io.Dir.cwd().openDir(io, nested, .{});
    defer d.close(io);
    try testing.expect((try d.stat(io)).kind == .directory);
    const parent_path = try std.Io.Dir.path.join(std.testing.allocator, &.{ root, "backup" });
    defer std.testing.allocator.free(parent_path);
    var parent = try std.Io.Dir.cwd().openDir(io, parent_path, .{});
    defer parent.close(io);
    try testing.expect((try parent.stat(io)).kind == .directory);
}

test "handleTableDebug: returns namespace_store rows, refuses unknown tables" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var mem = MemStore.init(a);
    defer mem.deinit();
    var ctx = makeCtx(&mem);

    try mem.dataStore().insertItem(a, "myns", "k1", .{ .integer = 42 });
    const params = try mkParams(a, "{\"table\":\"mytable\"}");
    try testing.expectError(error.Forbidden, handleTableDebug(@ptrCast(&ctx), params, a));
    ctx.enable_database_debug = true;
    // Unknown table name: Moonraker raises "Table <name> not found".
    try testing.expectError(error.NotFound, handleTableDebug(@ptrCast(&ctx), params, a));
    const ns_params = try mkParams(a, "{\"table\":\"namespace_store\"}");
    const result = try handleTableDebug(@ptrCast(&ctx), ns_params, a);
    try testing.expectEqualStrings("namespace_store", result.object.get("table_name").?.string);
    const rows = result.object.get("rows").?.array.items;
    try testing.expectEqual(@as(usize, 1), rows.len);
    try testing.expectEqualStrings("myns", rows[0].object.get("namespace").?.string);
    try testing.expectEqualStrings("k1", rows[0].object.get("key").?.string);
    try testing.expectEqual(@as(i64, 42), rows[0].object.get("value").?.integer);
    // Credential namespace never crosses the API, even in debug mode.
    try testing.expectError(error.Forbidden, handleTableDebug(@ptrCast(&ctx), try mkParams(a, "{\"table\":\"authorized_users\"}"), a));
    // A namespace_store dump must not smuggle credential rows past the
    // table-name check: rows whose namespace is authorized_users (password
    // hash/salt, jwt_secret, API key) are dropped, other rows survive.
    try mem.dataStore().insertItem(a, "authorized_users", "user", .{ .string = "private" });
    const filtered = try handleTableDebug(@ptrCast(&ctx), ns_params, a);
    const filtered_rows = filtered.object.get("rows").?.array.items;
    try testing.expectEqual(@as(usize, 1), filtered_rows.len);
    try testing.expectEqualStrings("myns", filtered_rows[0].object.get("namespace").?.string);
}

test "isForbidden/isProtected match database.py defaults" {
    try testing.expect(isForbidden("database"));
    try testing.expect(!isForbidden("moonraker"));
    try testing.expect(!isForbidden("myns"));
    try testing.expect(isProtected("moonraker"));
    try testing.expect(!isProtected("database"));
    try testing.expect(!isProtected("myns"));
}

test "registerDatabase: wires expected routes and JSON-RPC methods" {
    const alloc = testing.allocator;

    var d = jsonrpc.Dispatcher.init(alloc);
    defer d.deinit();
    var reg = Registry.init(alloc, &d);
    defer reg.deinit();

    var mem = MemStore.init(alloc);
    defer mem.deinit();
    var ctx = DbCtx{ .store = mem.dataStore() };

    try registerDatabase(&reg, &ctx);

    // HTTP routes present.
    try testing.expect(reg.lookup(.GET, "/server/database/list") != null);
    try testing.expect(reg.lookup(.GET, "/server/database/item") != null);
    try testing.expect(reg.lookup(.POST, "/server/database/item") != null);
    try testing.expect(reg.lookup(.DELETE, "/server/database/item") != null);
    try testing.expect(reg.lookup(.POST, "/server/database/compact") != null);
    try testing.expect(reg.lookup(.POST, "/server/database/backup") != null);
    try testing.expect(reg.lookup(.DELETE, "/server/database/backup") != null);
    try testing.expect(reg.lookup(.POST, "/server/database/restore") != null);
    try testing.expect(reg.lookup(.GET, "/debug/database/list") != null);
    try testing.expect(reg.lookup(.GET, "/debug/database/item") != null);
    try testing.expect(reg.lookup(.POST, "/debug/database/item") != null);
    try testing.expect(reg.lookup(.DELETE, "/debug/database/item") != null);
    try testing.expect(reg.lookup(.GET, "/debug/database/table") != null);

    // JSON-RPC methods present.
    try testing.expect(d.methods.get("server.database.list") != null);
    try testing.expect(d.methods.get("server.database.get_item") != null);
    try testing.expect(d.methods.get("server.database.post_item") != null);
    try testing.expect(d.methods.get("server.database.delete_item") != null);
    try testing.expect(d.methods.get("server.database.item") == null); // renamed
    try testing.expect(d.methods.get("server.database.compact") != null);
    try testing.expect(d.methods.get("server.database.post_backup") != null);
    try testing.expect(d.methods.get("server.database.delete_backup") != null);
    try testing.expect(d.methods.get("server.database.restore") != null);
    try testing.expect(d.methods.get("debug.database.list") != null);
    try testing.expect(d.methods.get("debug.database.get_item") != null);
    try testing.expect(d.methods.get("debug.database.table") != null);
}

// ---- Fuzz tests ----

test "fuzz handleList: never panics" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            var mem = MemStore.init(a);
            defer mem.deinit();
            _ = mem.getOrCreateNs("n1") catch {};
            var ctx = makeCtx(&mem);
            var buf: [4]u8 = undefined;
            smith.bytesWithHash(&buf, 0);
            ctx.registered_namespaces = &.{"announcements"};
            const policies = [_][]const u8{ "null", "42", "{}", "[null,1,\"n1\"]", "[\"announcements\"]" };
            const policy = try mkParams(a, policies[buf[0] % policies.len]);
            try ctx.store.insertItem(a, "database", "forbidden_namespaces", policy);
            _ = try namespaceListed(&ctx, a, "forbidden_namespaces", "n1");
            _ = handleList(@ptrCast(&ctx), .null, a) catch {};
        }
    }.run, .{});
}

test "fuzz handleGetItem: never panics on arbitrary params" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            var mem = MemStore.init(a);
            defer mem.deinit();
            var ctx = makeCtx(&mem);
            var buf: [8]u8 = undefined;
            smith.bytesWithHash(&buf, 0);
            const strs = [_][]const u8{
                "{}",
                "{\"namespace\":\"ns\"}",
                "{\"namespace\":\"ns\",\"key\":\"k\"}",
                "{\"namespace\":\"database\",\"key\":\"k\"}",
                "{\"namespace\":\"moonraker\"}",
                "null",
                "1",
            };
            const p = std.json.parseFromSlice(
                std.json.Value,
                a,
                strs[buf[0] % strs.len],
                .{},
            ) catch return;
            _ = handleGetItem(@ptrCast(&ctx), p.value, a) catch {};
        }
    }.run, .{});
}

test "fuzz handlePostItem: never panics" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            var mem = MemStore.init(a);
            defer mem.deinit();
            var ctx = makeCtx(&mem);
            var buf: [8]u8 = undefined;
            smith.bytesWithHash(&buf, 0);
            const strs = [_][]const u8{
                "{}",
                "{\"namespace\":\"testns\",\"key\":\"k\",\"value\":1}",
                "{\"namespace\":\"database\",\"key\":\"k\",\"value\":true}",
                "{\"namespace\":\"moonraker\",\"key\":\"k\",\"value\":null}",
                "null",
            };
            const p = std.json.parseFromSlice(
                std.json.Value,
                a,
                strs[buf[0] % strs.len],
                .{},
            ) catch return;
            _ = handlePostItem(@ptrCast(&ctx), p.value, a) catch {};
        }
    }.run, .{});
}

test "fuzz handleDeleteItem: never panics" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            var mem = MemStore.init(a);
            defer mem.deinit();
            var ctx = makeCtx(&mem);
            var buf: [8]u8 = undefined;
            smith.bytesWithHash(&buf, 0);
            const strs = [_][]const u8{
                "{\"namespace\":\"testns\",\"key\":\"k\"}",
                "{\"namespace\":\"moonraker\",\"key\":\"k\"}",
                "{}",
                "null",
            };
            const p = std.json.parseFromSlice(
                std.json.Value,
                a,
                strs[buf[0] % strs.len],
                .{},
            ) catch return;
            _ = handleDeleteItem(@ptrCast(&ctx), p.value, a) catch {};
        }
    }.run, .{});
}

test "database item handlers preserve array key segments on both backends" {
    var req_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer req_arena.deinit();
    const a = req_arena.allocator();
    const aio = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(aio, ".", a);
    var sqlite = try @import("../store/sqlite_store.zig").SqliteStore.open(aio, ":memory:");
    defer sqlite.deinit();
    var files = try @import("../store/file_store.zig").FileStore.open(aio, path);
    defer files.deinit();
    for ([_]ds.DataStore{ sqlite.dataStore(), files.dataStore() }) |store| {
        var ctx: DbCtx = .{ .store = store };
        for ([_][]const u8{
            "[\"uiSettings\",\"tableHeaders\",\"gcodes\"]",
            "[\"uiSettings.v2\",\"theme.dark\",\"color\"]",
        }) |key| {
            const body = try mkParams(a, try a.print("{{\"namespace\":\"fluidd\",\"key\":{s},\"value\":42}}", .{key}));
            const posted = try handlePostItem(&ctx, body, a);
            try testing.expectEqualStrings(key, try std.json.Stringify.valueAlloc(a, posted.object.get("key").?, .{}));
            const got = try handleGetItem(&ctx, body, a);
            try testing.expectEqual(@as(i64, 42), got.object.get("value").?.integer);
            var segments: [ds.max_key_segments][]const u8 = undefined;
            try store.insertItem(a, "fluidd", try requestKey(body.object.get("key").?, &segments), .{ .integer = 43 });
            const removed = try handleDeleteItem(&ctx, body, a);
            try testing.expectEqual(@as(i64, 43), removed.object.get("value").?.integer);
            try testing.expectError(error.MissingDbKey, handleGetItem(&ctx, body, a));
        }
        _ = try handlePostItem(&ctx, try mkParams(a, "{\"namespace\":\"fluidd\",\"key\":\"settings.color\",\"value\":7}"), a);
        const got = try handleGetItem(&ctx, try mkParams(a, "{\"namespace\":\"fluidd\",\"key\":[\"settings\",\"color\"]}"), a);
        try testing.expectEqual(@as(i64, 7), got.object.get("value").?.integer);
        var excessive: [ds.max_key_segments + 1][]const u8 = undefined;
        @memset(&excessive, "a");
        for ([_][]const u8{ "[]", "[\"\"]", "[\"settings\",1]", "{}", "true", try std.json.Stringify.valueAlloc(a, excessive, .{}) }) |key| {
            const body = try mkParams(a, try a.print("{{\"namespace\":\"fluidd\",\"key\":{s},\"value\":0}}", .{key}));
            try testing.expectError(error.InvalidParams, handlePostItem(&ctx, body, a));
            try testing.expectError(error.InvalidParams, handleGetItem(&ctx, body, a));
            try testing.expectError(error.InvalidParams, handleDeleteItem(&ctx, body, a));
        }
    }
}

test "fuzz backup/restore/compact/debug handlers: arbitrary filenames never escape the backup dir" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *testing.Smith) anyerror!void {
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            var tmp = testing.tmpDir(.{});
            defer tmp.cleanup();
            const root = try tmp.dir.realPathFileAlloc(testing.io, ".", a);
            const bdir = try std.Io.Dir.path.join(a, &.{ root, "backup", "database" });
            var sqlite = try @import("../store/sqlite_store.zig").SqliteStore.open(testing.io, ":memory:");
            defer sqlite.deinit();
            try sqlite.insertItem(a, "moonraker", "k1", .{ .integer = 42 });
            var ctx: DbCtx = .{ .store = sqlite.dataStore(), .io = testing.io, .backup_dir = bdir, .enable_database_debug = true };
            _ = try handleBackup(@ptrCast(&ctx), try mkParams(a, "{\"filename\":\"real\",\"_method\":\"POST\"}"), a);

            var buf: [32]u8 = undefined;
            smith.bytesWithHash(&buf, 0);
            const alphabet = "abc019._-/TMPtmp\\\x00\xff";
            var fbuf: [24]u8 = undefined;
            for (buf[0..fbuf.len], 0..) |b, i| fbuf[i] = alphabet[b % alphabet.len];
            const flen = buf[0] % (fbuf.len + 1);
            const field = fbuf[0..flen];
            const filename: []const u8 = if (buf[1] & 1 == 0) "real" else field;

            var params: std.json.ObjectMap = .empty;
            try params.put(a, "filename", .{ .string = filename });
            try params.put(a, "_method", switch (buf[2] % 4) {
                0 => .{ .string = "POST" },
                1 => .{ .string = "DELETE" },
                2 => .{ .string = field },
                else => .{ .integer = @intCast(buf[3]) },
            });
            try params.put(a, "namespace", .{ .string = field });
            try params.put(a, "key", .{ .string = field });
            try params.put(a, "table", .{ .string = field });
            var arr: std.json.Array = .init(a);
            try arr.append(.{ .string = field });
            try params.put(a, "keys", .{ .array = arr });
            try params.put(a, "value", .{ .string = field });
            const v: std.json.Value = .{ .object = params };

            const handlers = [_]*const fn (*anyopaque, std.json.Value, std.mem.Allocator) anyerror!std.json.Value{
                handleBackup,          handleRestore,      handleCompact,
                handleListDebug,       handleGetItemDebug, handlePostItemDebug,
                handleDeleteItemDebug, handleTableDebug,
            };
            for (handlers) |h| {
                if (h(@ptrCast(&ctx), v, a)) |result| {
                    const text = std.json.Stringify.valueAlloc(a, result, .{}) catch continue;
                    _ = std.json.parseFromSlice(std.json.Value, a, text, .{}) catch return error.TestUnexpectedResult;
                } else |_| {}
            }

            const listed = try handleList(@ptrCast(&ctx), .null, a);
            for (listed.object.get("backups").?.array.items) |b| {
                try testing.expect(backupFilenameValid(b.string));
                try testing.expect(std.mem.findScalar(u8, b.string, '/') == null);
                const p = try std.Io.Dir.path.join(a, &.{ bdir, b.string });
                const st = try std.Io.Dir.cwd().statFile(testing.io, p, .{});
                try testing.expectEqual(.file, st.kind);
            }
            const rs = handleRestore(@ptrCast(&ctx), try mkParams(a, "{\"filename\":\"real\"}"), a) catch null;
            if (rs) |_| {
                try testing.expectEqual(@as(i64, 42), (try sqlite.getItem(a, "moonraker", "k1")).?.integer);
            }
        }
    }.run, .{});
}

test "fuzz requestKey: typed segments preserve names or fail before storage" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var req_arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer req_arena.deinit();
            const a = req_arena.allocator();
            var bytes: [ds.max_key_segments + 2]u8 = undefined;
            smith.bytesWithHash(&bytes, 0);
            var items: std.json.Array = .init(a);
            for (0..bytes[0] % bytes.len) |index| {
                try items.append(if (bytes[index] % 4 == 0) .null else .{ .string = bytes[index .. index + 1] });
            }
            var segments: [ds.max_key_segments][]const u8 = undefined;
            if (requestKey(.{ .array = items }, &segments)) |key| {
                try testing.expect(key.segments.len > 0 and key.segments.len <= ds.max_key_segments);
                for (key.segments, items.items) |segment, item| try testing.expectEqualStrings(item.string, segment);
            } else |err| try testing.expectEqual(error.InvalidParams, err);
        }
    }.run, .{});
}

test "DbCtx policy cache tracks store policyGeneration without leaks" {
    const SqliteStore = @import("../store/sqlite_store.zig").SqliteStore;
    const FileStore = @import("../store/file_store.zig").FileStore;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const fdir = try tmp.dir.realPathFileAlloc(testing.io, ".", a);

    var sqlite = try SqliteStore.open(testing.io, ":memory:");
    defer sqlite.deinit();
    var files = try FileStore.open(testing.io, fdir);
    defer files.deinit();

    for ([_]DataStore{ sqlite.dataStore(), files.dataStore() }) |store| {
        var ctx: DbCtx = .{ .store = store, .io = testing.io, .gpa = testing.allocator };
        defer ctx.deinit();
        const gen0 = store.policyGeneration().?;
        try requireNamespaceAccess(&ctx, a, "custom_ns", false, true);
        try testing.expectEqual(@as(?u32, gen0), ctx.policy_gen);

        var forbidden_arr: std.json.Array = .init(a);
        try forbidden_arr.append(.{ .string = "custom_ns" });
        try store.insertItem(a, "database", "forbidden_namespaces", .{ .array = forbidden_arr });
        try testing.expect(store.policyGeneration().? != gen0);
        try testing.expectError(error.Forbidden, requireNamespaceAccess(&ctx, a, "custom_ns", false, false));

        // Non-database write must not bump policyGeneration.
        const gen1 = store.policyGeneration().?;
        try store.insertItem(a, "other", "k", .{ .integer = 1 });
        try testing.expectEqual(gen1, store.policyGeneration().?);

        // Removing the policy lifts the restriction.
        _ = try store.deleteItem(a, "database", "forbidden_namespaces");
        try testing.expect(store.policyGeneration().? != gen1);
        try requireNamespaceAccess(&ctx, a, "custom_ns", false, true);

        // Protected list blocks writes only.
        var protected_arr: std.json.Array = .init(a);
        try protected_arr.append(.{ .string = "custom_ns" });
        try store.insertItem(a, "database", "protected_namespaces", .{ .array = protected_arr });
        try requireNamespaceAccess(&ctx, a, "custom_ns", false, false);
        try testing.expectError(error.Forbidden, requireNamespaceAccess(&ctx, a, "custom_ns", false, true));
    }
}
