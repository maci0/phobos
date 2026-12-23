//! Shared in-memory `DataStore` for unit tests.
//!
//! One implementation for every component test, so the copies cannot
//! drift: keys and values are deep-copied into the store's allocator
//! (callers pass per-request arena memory), `updateItem` requires an
//! existing key (`NamespaceNotFound`/`KeyNotFound`, matching the real
//! backends), and reads return a deep copy (matching the backends'
//! per-get decode). The `writes` counter and `fail_reads`/`fail_writes`
//! switches let tests assert write counts and inject backend errors.
//! `read_error`/`write_error`/`delete_error` inject a specific `ds.Error`;
//! `namespace_override` replaces the `getNamespace` result.
const std = @import("std");
const ds = @import("../store/datastore.zig");
const jv = @import("../json/value.zig");

fn lessThanStr(_: void, x: []const u8, y: []const u8) bool {
    return std.mem.lessThan(u8, x, y);
}

pub const MemNamespace = struct {
    name: []const u8,
    data: std.StringHashMapUnmanaged(std.json.Value) = .{},

    pub fn deinit(self: *MemNamespace, alloc: std.mem.Allocator) void {
        var it = self.data.iterator();
        while (it.next()) |entry| {
            alloc.free(entry.key_ptr.*);
            jv.free(alloc, entry.value_ptr.*);
        }
        self.data.deinit(alloc);
    }
};

pub const MemStore = struct {
    alloc: std.mem.Allocator,
    namespaces: std.ArrayList(MemNamespace) = .empty,
    writes: usize = 0,
    fail_writes: bool = false,
    fail_reads: bool = false,
    read_error: ?ds.Error = null,
    write_error: ?ds.Error = null,
    delete_error: ?ds.Error = null,
    namespace_override: ?std.json.Value = null,

    pub fn init(alloc: std.mem.Allocator) MemStore {
        return .{ .alloc = alloc };
    }

    pub fn deinit(self: *MemStore) void {
        for (self.namespaces.items) |*ns| {
            self.alloc.free(ns.name);
            ns.deinit(self.alloc);
        }
        self.namespaces.deinit(self.alloc);
    }

    pub fn dataStore(self: *MemStore) ds.DataStore {
        return .{ .ctx = self, .vtable = &vtable };
    }

    fn getNs(self: *MemStore, name: []const u8) ?*MemNamespace {
        for (self.namespaces.items) |*ns| {
            if (std.mem.eql(u8, ns.name, name)) return ns;
        }
        return null;
    }

    pub fn getStored(self: *MemStore, ns: []const u8, key: []const u8) ?std.json.Value {
        const n = self.getNs(ns) orelse return null;
        return n.data.get(key);
    }

    pub fn storedContains(self: *MemStore, ns: []const u8, key: []const u8) bool {
        const n = self.getNs(ns) orelse return false;
        return n.data.contains(key);
    }

    pub fn getOrCreateNs(self: *MemStore, name: []const u8) !*MemNamespace {
        if (self.getNs(name)) |n| return n;
        const owned_name = try self.alloc.dupe(u8, name);
        errdefer self.alloc.free(owned_name);
        try self.namespaces.append(self.alloc, .{ .name = owned_name });
        return &self.namespaces.items[self.namespaces.items.len - 1];
    }

    fn put(self: *MemStore, ns_name: []const u8, key: []const u8, value: std.json.Value) !void {
        const ns = try self.getOrCreateNs(ns_name);
        if (ns.data.getPtr(key)) |existing| {
            const owned_value = try jv.deepCopy(self.alloc, value);
            jv.free(self.alloc, existing.*);
            existing.* = owned_value;
            return;
        }
        const owned_key = try self.alloc.dupe(u8, key);
        errdefer self.alloc.free(owned_key);
        const owned_value = try jv.deepCopy(self.alloc, value);
        errdefer jv.free(self.alloc, owned_value);
        try ns.data.put(self.alloc, owned_key, owned_value);
    }

    /// A dotted key names a record as is: paths into records are not split.
    fn recordKey(key: ds.Key) []const u8 {
        return switch (key) {
            .dotted => |text| text,
            .segments => |segments| segments[0],
        };
    }

    fn vtGetItem(ctx: *anyopaque, arena: std.mem.Allocator, ns: [:0]const u8, request_key: ds.Key) ds.Error!?std.json.Value {
        const self: *MemStore = @ptrCast(@alignCast(ctx));
        if (self.read_error) |err| return err;
        if (self.fail_reads) return ds.Error.BackendError;
        const n = self.getNs(ns) orelse return null;
        const stored = n.data.get(recordKey(request_key)) orelse return null;
        // Real backends decode a fresh tree per get; returning the stored
        // value would let a later put() free memory the caller still holds
        // (e.g. handleResetTotals snapshots totals, then saves zeros).
        return jv.deepCopy(arena, stored) catch return ds.Error.OutOfMemory;
    }

    fn vtInsertItem(ctx: *anyopaque, _: std.mem.Allocator, ns: [:0]const u8, request_key: ds.Key, value: std.json.Value) ds.Error!void {
        const self: *MemStore = @ptrCast(@alignCast(ctx));
        if (self.write_error) |err| return err;
        if (self.fail_writes) return ds.Error.BackendError;
        self.put(ns, recordKey(request_key), value) catch return ds.Error.OutOfMemory;
        self.writes += 1;
    }

    fn vtUpdateItem(ctx: *anyopaque, _: std.mem.Allocator, ns: [:0]const u8, request_key: ds.Key, value: std.json.Value) ds.Error!void {
        const self: *MemStore = @ptrCast(@alignCast(ctx));
        if (self.write_error) |err| return err;
        if (self.fail_writes) return ds.Error.BackendError;
        const n = self.getNs(ns) orelse return ds.Error.NamespaceNotFound;
        if (!n.data.contains(recordKey(request_key))) return ds.Error.KeyNotFound;
        self.put(ns, recordKey(request_key), value) catch return ds.Error.OutOfMemory;
        self.writes += 1;
    }

    fn vtDeleteItem(ctx: *anyopaque, arena: std.mem.Allocator, ns: [:0]const u8, request_key: ds.Key) ds.Error!std.json.Value {
        const self: *MemStore = @ptrCast(@alignCast(ctx));
        if (self.delete_error) |err| return err;
        if (self.read_error) |err| return err;
        const n = self.getNs(ns) orelse return ds.Error.KeyNotFound;
        const stored = n.data.get(recordKey(request_key)) orelse return ds.Error.KeyNotFound;
        const copy = jv.deepCopy(arena, stored) catch return ds.Error.OutOfMemory;
        const gone = n.data.fetchRemove(recordKey(request_key)).?;
        self.alloc.free(gone.key);
        jv.free(self.alloc, gone.value);
        return copy;
    }

    fn vtListNamespaces(ctx: *anyopaque, arena: std.mem.Allocator) ds.Error![][]const u8 {
        const self: *MemStore = @ptrCast(@alignCast(ctx));
        var out: std.ArrayList([]const u8) = .empty;
        for (self.namespaces.items) |*n| out.append(arena, n.name) catch return ds.Error.OutOfMemory;
        // Sorted to match both real backends (sqlite ORDER BY, file sort):
        // insertion order here would otherwise drift test expectations.
        std.mem.sort([]const u8, out.items, {}, lessThanStr);
        return out.toOwnedSlice(arena) catch return ds.Error.OutOfMemory;
    }

    fn vtGetHistoryPage(ctx: *anyopaque, arena: std.mem.Allocator, page: ds.HistoryPage) ds.Error!?[]ds.HistoryJob {
        const self: *MemStore = @ptrCast(@alignCast(ctx));
        if (self.fail_reads) return ds.Error.BackendError;
        const n = self.getNs("history") orelse {
            const empty = arena.alloc(ds.HistoryJob, 0) catch return ds.Error.OutOfMemory;
            return empty;
        };
        // Numeric keys only, ordered by id (mirrors the SQLite backend).
        const KeyEntry = struct { id: u64, key: []const u8 };
        var keys: std.ArrayList(KeyEntry) = .empty;
        var it = n.data.iterator();
        while (it.next()) |entry| {
            const id = std.fmt.parseInt(u64, entry.key_ptr.*, 16) catch continue;
            var canonical: [16]u8 = undefined;
            const formatted = std.mem.print(&canonical, "{X:0>6}", .{id}) catch continue;
            if (!std.mem.eql(u8, entry.key_ptr.*, formatted)) continue;
            keys.append(arena, .{ .id = id, .key = entry.key_ptr.* }) catch return ds.Error.OutOfMemory;
        }
        std.sort.pdq(KeyEntry, keys.items, page.ascending, struct {
            fn lessThan(ascending: bool, l: KeyEntry, r: KeyEntry) bool {
                return if (ascending) l.id < r.id else l.id > r.id;
            }
        }.lessThan);
        var selected = keys.items;
        if (page.limit > 0) {
            selected = selected[@min(std.math.lossyCast(usize, page.start), selected.len)..];
            selected = selected[0..@min(std.math.lossyCast(usize, page.limit), selected.len)];
        }
        const result = arena.alloc(ds.HistoryJob, selected.len) catch return ds.Error.OutOfMemory;
        for (selected, result) |sel, *job| {
            const stored = n.data.get(sel.key).?;
            const copy = jv.deepCopy(arena, stored) catch return ds.Error.OutOfMemory;
            job.* = .{ .key = sel.key, .val = copy };
        }
        return result;
    }

    fn vtGetNamespace(ctx: *anyopaque, arena: std.mem.Allocator, ns: [:0]const u8) ds.Error!std.json.Value {
        const self: *MemStore = @ptrCast(@alignCast(ctx));
        if (self.read_error) |err| return err;
        if (self.namespace_override) |value| return jv.deepCopy(arena, value) catch return ds.Error.OutOfMemory;
        const n = self.getNs(ns) orelse return .{ .object = .empty };
        var obj: std.json.ObjectMap = .empty;
        var it = n.data.iterator();
        while (it.next()) |entry| {
            const copy = jv.deepCopy(arena, entry.value_ptr.*) catch return ds.Error.OutOfMemory;
            // A later delete frees the stored key while the caller holds this one.
            try obj.put(arena, try arena.dupe(u8, entry.key_ptr.*), copy);
        }
        return .{ .object = obj };
    }

    pub const vtable: ds.VTable = .{
        .getItem = vtGetItem,
        .insertItem = vtInsertItem,
        .updateItem = vtUpdateItem,
        .deleteItem = vtDeleteItem,
        .listNamespaces = vtListNamespaces,
        .getNamespace = vtGetNamespace,
        .getHistoryPage = vtGetHistoryPage,
    };
};

test "insert, update-requires-existing, delete, namespace isolation" {
    const testing = std.testing;
    const a = std.testing.allocator;
    var mem = MemStore.init(a);
    defer mem.deinit();
    const store = mem.dataStore();
    try testing.expectEqual(@as(?std.json.Value, null), try store.getItem(a, "ns", "k"));
    try testing.expectError(ds.Error.NamespaceNotFound, store.updateItem(a, "ns", "k", .null));
    try store.insertItem(a, "ns", "k", .{ .integer = 1 });
    try testing.expectError(ds.Error.KeyNotFound, store.updateItem(a, "ns", "missing", .null));
    try store.updateItem(a, "ns", "k", .{ .integer = 2 });
    try std.testing.expectEqual(@as(i64, 2), (try store.getItem(a, "ns", "k")).?.integer);
    const removed = try store.deleteItem(a, "ns", "k");
    try std.testing.expectEqual(@as(i64, 2), removed.integer);
    try testing.expectEqual(@as(?std.json.Value, null), try store.getItem(a, "ns", "k"));
}

test "fuzz mem store insert/get/delete round-trip" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) !void {
            const a = std.testing.allocator;
            var mem = MemStore.init(a);
            defer mem.deinit();
            const store = mem.dataStore();
            const n = smith.valueRangeAtMost(u8, 0, 8);
            for (0..n) |i| {
                var kbuf: [16]u8 = undefined;
                const key = try std.mem.print(&kbuf, "k{d}", .{i});
                try store.insertItem(a, "ns", key, .{ .integer = @intCast(i) });
                const got = (try store.getItem(a, "ns", key)).?;
                try std.testing.expectEqual(@as(i64, @intCast(i)), got.integer);
            }
        }
    }.run, .{});
}
