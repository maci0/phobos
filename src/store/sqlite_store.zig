//! SqliteStore — a SQLite-backed DataStore, drop-in compatible with Moonraker's
//! `moonraker-sql.db` (the database backend current Moonraker uses).
//!
//! Stores the namespaced key/value data in the `namespace_store` table
//! (`namespace TEXT, key TEXT, value record, PRIMARY KEY(namespace,key)`), with
//! Moonraker's exact `record` value encoding so an existing Moonraker database
//! reads/writes interchangeably:
//!   int   → 'q' + 8-byte little-endian i64
//!   float → 'd' + 8-byte little-endian f64
//!   bool  → '?' + 1 byte
//!   str   → 's' + UTF-8 bytes
//!   list  → raw JSON (begins '[')
//!   dict  → raw JSON (begins '{')
//!   None  → 0x00
//!
//! Dotted-key path semantics are shared with the other backends via
//! `datastore.zig`. SQLite is opened SERIALIZED (FULLMUTEX) so it is safe across
//! phobos's threads.

const std = @import("std");
const json = std.json;
const json_parse = @import("../json/parse.zig");
const c = @import("sqlite_c.zig");
const ds = @import("datastore.zig");
const dir_sync = @import("../util/dir_sync.zig");
const jv = @import("../json/value.zig");
const Error = ds.Error;

// SQLite storage classes (sqlite3_column_type results). sqlite_c.zig
// declares only SQLITE_NULL; the rest are compared by value here.
const SQLITE_INTEGER: c_int = 1;
const SQLITE_FLOAT: c_int = 2;
const SQLITE_TEXT: c_int = 3;
const SQLITE_BLOB: c_int = 4;

/// Row cap for the debug `get_table` read (see `ds.max_table_rows`):
/// a debug dump of a large history table must not materialize unbounded
/// rows into one response.
pub const max_table_rows = ds.max_table_rows;

/// Selection-query bound for one history page. `getHistoryPage` with a
/// positive limit returns at most `limit` rows; a descriptor query needs
/// only `start + limit` candidate ids (skipped ids are walked past, never
/// decoded).
pub const SqliteStore = struct {
    io: std.Io,
    db: *c.sqlite3,
    /// Serializes operations: FULLMUTEX covers individual C calls, not a whole
    /// read-modify-write or the table/KV history transaction. Readers must not
    /// observe that transaction before it commits. Mirrors FileStore.
    rmw_lock: std.Io.Mutex = .init,
    // Reuse under rmw_lock; results are read anew on every execution.
    namespace_list_stmt: ?*c.sqlite3_stmt = null,
    table_exists_stmt: ?*c.sqlite3_stmt = null,
    record_get_stmt: ?*c.sqlite3_stmt = null,
    record_put_stmt: ?*c.sqlite3_stmt = null,
    record_del_stmt: ?*c.sqlite3_stmt = null,
    // Same reuse discipline as the record_* statements above. These were
    // re-prepared on every call: the sqlite history fast path alone prepares
    // four extra statements per paged list, and getNamespace prepares one.
    history_kv_keys_stmt: ?*c.sqlite3_stmt = null,
    history_kv_desc_stmt: ?*c.sqlite3_stmt = null,
    history_keys_asc_stmt: ?*c.sqlite3_stmt = null,
    history_keys_desc_stmt: ?*c.sqlite3_stmt = null,
    history_ids_stmt: ?*c.sqlite3_stmt = null,
    history_ids_desc_stmt: ?*c.sqlite3_stmt = null,
    history_max_keys_stmt: ?*c.sqlite3_stmt = null,
    namespace_rows_stmt: ?*c.sqlite3_stmt = null,
    job_history_all_stmt: ?*c.sqlite3_stmt = null,
    job_history_get_stmt: ?*c.sqlite3_stmt = null,
    job_history_delete_stmt: ?*c.sqlite3_stmt = null,
    job_totals_stmt: ?*c.sqlite3_stmt = null,
    job_history_max_stmt: ?*c.sqlite3_stmt = null,

    fn lockRmw(self: *SqliteStore) void {
        self.rmw_lock.lockUncancelable(self.io);
    }
    fn unlockRmw(self: *SqliteStore) void {
        self.rmw_lock.unlock(self.io);
    }

    pub fn open(io: std.Io, raw_path: [:0]const u8) Error!SqliteStore {
        if (std.mem.findScalar(u8, raw_path, 0) != null) return Error.BackendError;
        // Resolve a relative `[database] path` against the process
        // working directory, so a later path use cannot name another file.
        var owned_path: ?[:0]const u8 = null;
        defer if (owned_path) |p| std.heap.smp_allocator.free(p);
        const path: [:0]const u8 = if (std.mem.eql(u8, raw_path, ":memory:") or std.mem.startsWith(u8, raw_path, "file:") or std.Io.Dir.path.isAbsolute(raw_path))
            raw_path
        else blk: {
            // smp_allocator: SqliteStore owns no allocator; path must outlive open only.
            const abs = std.Io.Dir.cwd().realPathFileAlloc(io, ".", std.heap.smp_allocator) catch return Error.BackendError;
            defer std.heap.smp_allocator.free(abs);
            const joined = std.Io.Dir.path.joinZ(std.heap.smp_allocator, &.{ abs, raw_path }) catch return Error.BackendError;
            owned_path = joined;
            break :blk joined;
        };
        if (std.Io.Dir.path.dirname(path)) |parent| {
            var parent_dir = std.Io.Dir.cwd().createDirPathOpen(io, parent, .{}) catch return Error.BackendError;
            parent_dir.close(io);
        }
        // Built with SQLITE_OMIT_AUTOINIT: opening after a failed initialize
        // is undefined.
        if (c.sqlite3_initialize() != c.SQLITE_OK) return Error.BackendError;
        var db: ?*c.sqlite3 = null;
        const flags = c.SQLITE_OPEN_READWRITE | c.SQLITE_OPEN_CREATE | c.SQLITE_OPEN_FULLMUTEX;
        if (c.sqlite3_open_v2(path.ptr, &db, flags, null) != c.SQLITE_OK) {
            if (db) |d| _ = c.sqlite3_close(d);
            return Error.BackendError;
        }
        errdefer _ = c.sqlite3_close(db.?);
        // Live DB holds API keys/JWT seeds (same secrets as backup staging,
        // restricted at sqlite_store.zig createBackup): sqlite3_open_v2
        // creates it with umask-derived permissions (typically 0644).
        // Restrict before any WAL pragma writes secrets into sidecars.
        // Best-effort: :memory:/URI paths have no named file; a stat
        // failure on a real path still fails open below via sqlite.
        if (!std.mem.eql(u8, path, ":memory:") and !std.mem.startsWith(u8, path, "file:") and std.Io.Dir.path.isAbsolute(path)) {
            std.Io.Dir.cwd().setFilePermissions(io, path, .fromMode(0o600), .{}) catch |err| {
                std.log.warn("sqlite database permissions could not be restricted to 0600: {}", .{err});
                return Error.BackendError;
            };
        }
        var self = SqliteStore{ .io = io, .db = db.? };
        // sqlite3_close refuses a handle that still has prepared statements.
        errdefer self.finalizeAllStmts();
        // First: switching to WAL and creating the schema below need locks too.
        self.execSql("PRAGMA busy_timeout=5000;") catch |err|
            std.log.warn("sqlite PRAGMA busy_timeout failed: {}; writes may fail under contention", .{err});
        // WAL for crash-safety + concurrency; create the namespace table to match
        // Moonraker's schema (the `record` declared type drives no behaviour here
        // — we encode/decode the blobs ourselves — but keeps the schema identical).
        self.execSql("PRAGMA journal_mode=WAL;") catch |err|
            std.log.warn("sqlite PRAGMA journal_mode=WAL failed: {} — reduced crash-safety", .{err});
        const wal_ok = blk: {
            const stmt = (self.prepare("PRAGMA journal_mode") catch break :blk false);
            defer _ = c.sqlite3_finalize(stmt);
            if (c.sqlite3_step(stmt) != c.SQLITE_ROW) break :blk false;
            const mode = colTextRaw(stmt, 0) orelse break :blk false;
            break :blk std.mem.eql(u8, mode, "wal") or std.mem.eql(u8, mode, "memory");
        };
        if (wal_ok) {
            self.execSql("PRAGMA synchronous=NORMAL;") catch |err|
                std.log.warn("sqlite PRAGMA synchronous=NORMAL failed: {}", .{err});
        } else {
            // Without WAL, synchronous=NORMAL can lose committed transactions
            // on power loss; FULL is the rollback-journal durability mode.
            std.log.warn("sqlite WAL unavailable \u{2014} using synchronous=FULL", .{});
            self.execSql("PRAGMA synchronous=FULL;") catch |err|
                std.log.warn("sqlite PRAGMA synchronous=FULL failed: {}", .{err});
        }
        // Bound WAL growth on a long-lived database: the default 1000-page
        // autocheckpoint bounds it only when WAL mode was actually granted.
        if (wal_ok) {
            self.execSql("PRAGMA wal_autocheckpoint=1000;") catch |err|
                std.log.warn("sqlite PRAGMA wal_autocheckpoint failed: {}", .{err});
        }
        // Enforce FOREIGN KEY constraints on migrated Moonraker tables;
        // SQLite defaults this off per-connection, so a stray FK clause
        // would silently not constrain anything.
        self.execSql("PRAGMA foreign_keys=ON;") catch |err|
            std.log.warn("sqlite PRAGMA foreign_keys=ON failed: {}", .{err});
        try self.execSql(
            \\CREATE TABLE IF NOT EXISTS namespace_store (
            \\    namespace TEXT NOT NULL CHECK (length(namespace) > 0),
            \\    key TEXT NOT NULL CHECK (length(key) > 0),
            \\    value record NOT NULL CHECK (length(value) > 0),
            \\    PRIMARY KEY (namespace, key)
            \\);
        );
        // Migrate a pre-CHECK table in place (CREATE IF NOT EXISTS above is
        // a no-op for it): rebuild under the tx below, copying only rows
        // that satisfy the CHECKs (see the guarded WHERE) so a legacy DB
        // with empty rows still opens instead of failing on data a
        // constraint cannot retroactively reject; dropped rows are warned.
        // A wrong-shape table skips the rebuild entirely.
        // Foreign keys are ON on this connection: namespace_store is never
        // a FK parent in this schema, so the rebuild cannot orphan rows.
        const need_rebuild = blk: {
            const stmt = try self.prepare("SELECT sql FROM sqlite_schema WHERE type='table' AND name='namespace_store'");
            defer _ = c.sqlite3_finalize(stmt);
            if (c.sqlite3_step(stmt) != c.SQLITE_ROW) break :blk false;
            const sql = colTextRaw(stmt, 0) orelse break :blk false;
            if (containsCi(sql, "length(namespace)") and containsCi(sql, "length(key)") and containsCi(sql, "length(value)")) break :blk false;
            // Exact shape only: a wrong-shape table (restore tests/models
            // recreate it, extra columns included) must not be rebuilt —
            // the copy names only namespace/key/value, so rebuilding
            // would silently drop every other column's data. Such tables
            // skip the rebuild and restoreDatabase refuses them later.
            const cols = try tableColumnsIn(&self, "main", "namespace_store");
            defer freeColumnNames(cols);
            break :blk cols.len == 3 and containsStr(cols, "namespace") and containsStr(cols, "key") and containsStr(cols, "value");
        };
        if (need_rebuild) {
            // Guarded copy: INSERT..SELECT with the CHECK predicates in
            // WHERE so a violating legacy row is skipped, never blocking
            // open. OR IGNORE likewise skips a duplicate (namespace,key)
            // from a PK-less legacy table (which could hold duplicates a
            // plain INSERT would abort the whole rebuild on); the first
            // row wins. Count rows first — a partial copy must be
            // visible, so warn rather than silently drop.
            const total_stmt = try self.prepare("SELECT count(*) FROM namespace_store");
            if (c.sqlite3_step(total_stmt) != c.SQLITE_ROW) {
                _ = c.sqlite3_finalize(total_stmt);
                return Error.BackendError;
            }
            const total = c.sqlite3_column_int64(total_stmt, 0);
            _ = c.sqlite3_finalize(total_stmt);
            try self.execSql("BEGIN IMMEDIATE;");
            errdefer self.execSql("ROLLBACK;") catch |err|
                std.log.warn("namespace_store rebuild rollback failed: {}", .{err});
            try self.execSql(
                \\CREATE TABLE namespace_store_new (
                \\    namespace TEXT NOT NULL CHECK (length(namespace) > 0),
                \\    key TEXT NOT NULL CHECK (length(key) > 0),
                \\    value record NOT NULL CHECK (length(value) > 0),
                \\    PRIMARY KEY (namespace, key)
                \\);
            );
            try self.execSql(
                \\INSERT OR IGNORE INTO namespace_store_new(namespace,key,value)
                \\SELECT namespace,key,value FROM namespace_store
                \\WHERE length(namespace) > 0 AND length(key) > 0 AND length(value) > 0;
            );
            const kept_stmt = try self.prepare("SELECT count(*) FROM namespace_store_new");
            if (c.sqlite3_step(kept_stmt) != c.SQLITE_ROW) {
                _ = c.sqlite3_finalize(kept_stmt);
                return Error.BackendError;
            }
            const kept = c.sqlite3_column_int64(kept_stmt, 0);
            _ = c.sqlite3_finalize(kept_stmt);
            try self.execSql("DROP TABLE namespace_store;");
            try self.execSql("ALTER TABLE namespace_store_new RENAME TO namespace_store;");
            try self.execSql("COMMIT;");
            if (kept != total)
                std.log.warn("namespace_store schema migration dropped {d} empty/invalid/duplicate row(s) of {d}; remaining rows kept", .{ total - kept, total });
        }
        // Moonraker's job_totals declares PRIMARY KEY(provider,field,
        // instance_id), whose autoindex leads with provider — the column
        // totalsFromTable filters on. A PK-less variant (older/hand-made
        // schema) has no such index, so that lookup scans the table.
        // Add a plain (non-unique) index there: it cannot fail on legacy
        // duplicate rows the way a UNIQUE index could block open, and
        // IF NOT EXISTS keeps it idempotent/reversible (DROP INDEX).
        if (try self.hasTable("job_totals")) {
            const totals_cols = try tableColumnsIn(&self, "main", "job_totals");
            defer freeColumnNames(totals_cols);
            const has_provider_field = containsStr(totals_cols, "provider") and containsStr(totals_cols, "field");
            var has_pk_index = false;
            {
                const stmt = try self.prepare("SELECT 1 FROM sqlite_schema WHERE type='index' AND tbl_name='job_totals' AND name='sqlite_autoindex_job_totals_1' LIMIT 1");
                defer _ = c.sqlite3_finalize(stmt);
                has_pk_index = c.sqlite3_step(stmt) == c.SQLITE_ROW;
            }
            if (has_provider_field and !has_pk_index) {
                try self.execSql("CREATE INDEX IF NOT EXISTS idx_job_totals_provider_field ON job_totals (provider, field);");
            }
        }
        // getHistoryPage walks the `history` KV keys in (length(key), key)
        // order — numeric order for canonical fixed-width hex ids — in
        // both directions, stopping after `start + limit` candidates.
        // The PRIMARY KEY(namespace, key) autoindex leads with namespace
        // but orders by key as TEXT, so every page re-sorts the whole
        // history namespace in a temp B-tree (mixed 6/7-digit ids make
        // plain text order wrong, which is why length() is in the key).
        // One expression index in ASC order serves both directions (the
        // DESC walk is a backward index scan). Plain and IF NOT EXISTS:
        // it cannot fail on existing rows and is idempotent — the same
        // treatment as the job_totals index above. Shape-gated so a
        // wrong-shape namespace_store (restore tests recreate it) is
        // left alone; a fresh table carries the exact shape by the
        // CREATE above (the CHECK rebuild recreates it too).
        {
            const ns_cols = try tableColumnsIn(&self, "main", "namespace_store");
            defer freeColumnNames(ns_cols);
            if (ns_cols.len == 3 and containsStr(ns_cols, "namespace") and containsStr(ns_cols, "key") and containsStr(ns_cols, "value")) {
                try self.execSql("CREATE INDEX IF NOT EXISTS idx_namespace_store_ns_lenkey ON namespace_store (namespace, length(key), key);");
            }
        }
        // WAL pass above may have created -wal/-shm sidecars with umask
        // permissions; restrict them too before returning the live handle.
        if (!std.mem.eql(u8, path, ":memory:") and !std.mem.startsWith(u8, path, "file:") and std.Io.Dir.path.isAbsolute(path)) {
            for ([_][]const u8{ "-wal", "-shm" }) |suffix| {
                var sbuf: [1024]u8 = undefined;
                const side = std.mem.printSentinel(&sbuf, "{s}{s}", .{ std.mem.sliceTo(path, 0), suffix }, 0) catch {
                    std.log.warn("sqlite WAL sidecar path too long to restrict permissions", .{});
                    return Error.BackendError;
                };
                // By path: closing any descriptor on these files drops the POSIX
                // locks SQLite holds on them in this process, and another
                // process may then reset the live shared-memory file.
                std.Io.Dir.cwd().setFilePermissions(io, side, .fromMode(0o600), .{}) catch |err| switch (err) {
                    error.FileNotFound => {},
                    else => {
                        std.log.warn("sqlite WAL sidecar permissions could not be restricted to 0600: {}", .{err});
                        return Error.BackendError;
                    },
                };
            }
        }
        return self;
    }

    fn allStmtSlots(self: *SqliteStore) [18]*?*c.sqlite3_stmt {
        return .{ &self.namespace_list_stmt, &self.table_exists_stmt, &self.record_get_stmt, &self.record_put_stmt, &self.record_del_stmt, &self.history_kv_keys_stmt, &self.history_kv_desc_stmt, &self.history_keys_asc_stmt, &self.history_keys_desc_stmt, &self.history_ids_stmt, &self.history_ids_desc_stmt, &self.history_max_keys_stmt, &self.namespace_rows_stmt, &self.job_history_all_stmt, &self.job_history_get_stmt, &self.job_history_delete_stmt, &self.job_totals_stmt, &self.job_history_max_stmt };
    }

    /// Finalize and clear every cached statement. Caller holds rmw_lock
    /// (except deinit, where the store is unreachable).
    fn finalizeAllStmts(self: *SqliteStore) void {
        for (self.allStmtSlots()) |slot| {
            if (slot.*) |stmt| {
                _ = c.sqlite3_finalize(stmt);
                slot.* = null;
            }
        }
    }

    pub fn deinit(self: *SqliteStore) void {
        self.finalizeAllStmts();
        _ = c.sqlite3_close(self.db);
    }

    /// Reusable-statement accessor: prepare once, reset+clear bindings on
    /// every use (sqlite3_reset does not clear bindings). Caller steps and
    /// consumes the statement, then calls `resetStmt` via `defer`.
    fn cachedStmt(self: *SqliteStore, slot: *?*c.sqlite3_stmt, sql: []const u8) Error!*c.sqlite3_stmt {
        if (slot.*) |stmt| {
            _ = c.sqlite3_reset(stmt);
            _ = c.sqlite3_clear_bindings(stmt);
            return stmt;
        }
        const stmt = try self.prepare(sql);
        slot.* = stmt;
        return stmt;
    }

    fn resetStmt(stmt: *c.sqlite3_stmt) void {
        _ = c.sqlite3_reset(stmt);
        _ = c.sqlite3_clear_bindings(stmt);
    }

    /// Test/fixture entry point: history tests in components drive a real
    /// store, so the raw-SQL helper must be visible across modules.
    pub fn execSql(self: *SqliteStore, sql: [:0]const u8) Error!void {
        if (c.sqlite3_exec(self.db, sql.ptr, null, null, null) != c.SQLITE_OK) return Error.BackendError;
    }

    fn prepare(self: *SqliteStore, sql: []const u8) Error!*c.sqlite3_stmt {
        var stmt: ?*c.sqlite3_stmt = null;
        if (c.sqlite3_prepare_v2(self.db, sql.ptr, @intCast(sql.len), &stmt, null) != c.SQLITE_OK) return Error.BackendError;
        return stmt orelse Error.BackendError;
    }

    fn bindText(stmt: *c.sqlite3_stmt, idx: c_int, s: []const u8) Error!void {
        if (c.sqlite3_bind_text(stmt, idx, s.ptr, @intCast(s.len), c.SQLITE_TRANSIENT) != c.SQLITE_OK)
            return Error.BackendError;
    }

    // --- record encode/decode (Moonraker format) --------------------------

    fn encodeRecord(arena: std.mem.Allocator, value: json.Value) Error![]u8 {
        switch (value) {
            .null => return arena.dupe(u8, &[_]u8{0}),
            .bool => |b| return arena.dupe(u8, &[_]u8{ '?', @intFromBool(b) }),
            .integer => |i| {
                var buf = try arena.alloc(u8, 9);
                buf[0] = 'q';
                std.mem.writeInt(i64, buf[1..9], i, .little);
                return buf;
            },
            .float => |f| {
                var buf = try arena.alloc(u8, 9);
                buf[0] = 'd';
                std.mem.writeInt(u64, buf[1..9], @bitCast(f), .little);
                return buf;
            },
            .string => |s| {
                var buf = try arena.alloc(u8, s.len + 1);
                buf[0] = 's';
                @memcpy(buf[1..], s);
                return buf;
            },
            .number_string => |s| {
                // A JSON number that didn't fit i64/f64 — store as int if it parses,
                // else float, mirroring Moonraker's typed encoding.
                if (std.fmt.parseInt(i64, s, 10)) |i| {
                    return encodeRecord(arena, .{ .integer = i });
                } else |_| {
                    const f = std.fmt.parseFloat(f64, s) catch return Error.BackendError;
                    return encodeRecord(arena, .{ .float = f });
                }
            },
            .array, .object => {
                // Raw JSON (begins '[' or '{') — matches Moonraker's list/dict.
                // Use phobos's StringifyValue (SIMD plain-ASCII fast path) on
                // this per-write path instead of the raw std encoder.
                var aw: std.Io.Writer.Allocating = .init(arena);
                var jw: json.Stringify = .{ .writer = &aw.writer };
                jw.write(jv.StringifyValue{ .value = value }) catch return error.OutOfMemory;
                return aw.written();
            },
        }
    }

    fn decodeRecord(arena: std.mem.Allocator, bytes: []const u8) Error!json.Value {
        if (bytes.len == 0) return Error.BackendError;
        switch (bytes[0]) {
            0 => return .null,
            '?' => {
                if (bytes.len != 2) return Error.BackendError;
                return .{ .bool = bytes[1] != 0 };
            },
            'q' => {
                if (bytes.len != 9) return Error.BackendError;
                return .{ .integer = std.mem.readInt(i64, bytes[1..9], .little) };
            },
            'd' => {
                if (bytes.len != 9) return Error.BackendError;
                return .{ .float = @bitCast(std.mem.readInt(u64, bytes[1..9], .little)) };
            },
            's' => {
                if (!std.unicode.utf8ValidateSlice(bytes[1..])) return Error.BackendError;
                return .{ .string = try arena.dupe(u8, bytes[1..]) };
            },
            '[', '{' => return json_parse.parseLeaky(arena, bytes) catch |err| switch (err) {
                error.OutOfMemory => Error.OutOfMemory,
                else => Error.BackendError,
            },
            // Moonraker `decode_record` raises on an unknown format byte.
            else => return Error.BackendError,
        }
    }

    // --- raw record get/put over namespace_store --------------------------

    fn getStoredRecord(self: *SqliteStore, arena: std.mem.Allocator, namespace: []const u8, record_key: []const u8) Error!?json.Value {
        if (self.record_get_stmt == null)
            self.record_get_stmt = try self.prepare("SELECT value FROM namespace_store WHERE namespace=?1 AND key=?2");
        const stmt = self.record_get_stmt.?;
        errdefer {
            _ = c.sqlite3_reset(stmt);
            _ = c.sqlite3_clear_bindings(stmt);
        }
        try bindText(stmt, 1, namespace);
        try bindText(stmt, 2, record_key);
        const rc = c.sqlite3_step(stmt);
        if (rc == c.SQLITE_DONE) {
            if (c.sqlite3_reset(stmt) != c.SQLITE_OK or c.sqlite3_clear_bindings(stmt) != c.SQLITE_OK)
                return Error.BackendError;
            return null;
        }
        if (rc != c.SQLITE_ROW) return Error.BackendError;
        const n: usize = @intCast(c.sqlite3_column_bytes(stmt, 0));
        if (n == 0) return Error.BackendError;
        const ptr = c.sqlite3_column_blob(stmt, 0) orelse return Error.BackendError;
        const src = @as([*]const u8, @ptrCast(ptr))[0..n];
        // Decode before reset/finalize invalidates the column; strings are owned.
        const value = try decodeRecord(arena, src);
        if (c.sqlite3_reset(stmt) != c.SQLITE_OK or c.sqlite3_clear_bindings(stmt) != c.SQLITE_OK)
            return Error.BackendError;
        return value;
    }

    /// Load the same logical record for reads and mutations. A KV record
    /// shadows its migrated table row.
    fn getRecord(self: *SqliteStore, arena: std.mem.Allocator, namespace: []const u8, record_key: []const u8) Error!?json.Value {
        if (try self.getStoredRecord(arena, namespace, record_key)) |stored| return stored;
        if (std.mem.eql(u8, namespace, "history")) return self.historyJobFromTable(arena, record_key);
        if (std.mem.eql(u8, namespace, "history_totals")) {
            const totals = try self.totalsFromTable(arena);
            return totals.object.get(record_key);
        }
        return null;
    }

    fn putRecordRaw(self: *SqliteStore, namespace: []const u8, record_key: []const u8, value: ?[]const u8) Error!void {
        if (value) |v| {
            if (self.record_put_stmt == null)
                self.record_put_stmt = try self.prepare("INSERT OR REPLACE INTO namespace_store (namespace,key,value) VALUES (?1,?2,?3)");
            const stmt = self.record_put_stmt.?;
            errdefer {
                _ = c.sqlite3_reset(stmt);
                _ = c.sqlite3_clear_bindings(stmt);
            }
            try bindText(stmt, 1, namespace);
            try bindText(stmt, 2, record_key);
            if (c.sqlite3_bind_blob(stmt, 3, v.ptr, @intCast(v.len), c.SQLITE_TRANSIENT) != c.SQLITE_OK)
                return Error.BackendError;
            if (c.sqlite3_step(stmt) != c.SQLITE_DONE) return Error.BackendError;
            if (c.sqlite3_reset(stmt) != c.SQLITE_OK or c.sqlite3_clear_bindings(stmt) != c.SQLITE_OK)
                return Error.BackendError;
        } else {
            if (self.record_del_stmt == null)
                self.record_del_stmt = try self.prepare("DELETE FROM namespace_store WHERE namespace=?1 AND key=?2");
            const stmt = self.record_del_stmt.?;
            errdefer {
                _ = c.sqlite3_reset(stmt);
                _ = c.sqlite3_clear_bindings(stmt);
            }
            try bindText(stmt, 1, namespace);
            try bindText(stmt, 2, record_key);
            if (c.sqlite3_step(stmt) != c.SQLITE_DONE) return Error.BackendError;
            if (c.sqlite3_reset(stmt) != c.SQLITE_OK or c.sqlite3_clear_bindings(stmt) != c.SQLITE_OK)
                return Error.BackendError;
        }
    }

    // --- DataStore API (shared dotted-key path helpers) -------------------

    pub fn getItem(self: *SqliteStore, arena: std.mem.Allocator, namespace: [:0]const u8, key: anytype) Error!?json.Value {
        self.lockRmw();
        defer self.unlockRmw();
        const pk = try ds.parseKey(key);
        const segs = pk.slice();
        const record = (try self.getRecord(arena, namespace, segs[0])) orelse return null;
        return ds.getPath(record, segs[1..]) catch |e| switch (e) {
            ds.Error.KeyNotFound => null,
            else => |o| o,
        };
    }

    /// Write transaction for a dotted read-modify-write: rmw_lock
    /// serializes this process's threads, but the read (getRecord) and
    /// the write (putRecordRaw) are separate statements — without
    /// BEGIN IMMEDIATE a second connection/process interleaving between
    /// them loses an update silently (e.g. two daemons sharing one
    /// moonraker-sql.db), and a failure after the read leaves the
    /// half-applied path change unrolled. IMMEDIATE takes the RESERVED
    /// lock up front so the competing writer blocks on busy_timeout
    /// instead of interleaving. Callers must hold no transaction
    /// already (deleteAllHistoryJobs/restoreDatabase manage their own).
    fn beginWriteTx(self: *SqliteStore) Error!void {
        try self.execSql("BEGIN IMMEDIATE");
    }
    fn rollbackWriteTx(self: *SqliteStore) void {
        self.execSql("ROLLBACK") catch |err|
            std.log.warn("write transaction rollback failed: {}", .{err});
    }

    pub fn insertItem(self: *SqliteStore, arena: std.mem.Allocator, namespace: [:0]const u8, key: anytype, value: json.Value) Error!void {
        const pk = try ds.parseKey(key);
        const segs = pk.slice();
        self.lockRmw();
        defer self.unlockRmw();
        // Single-segment insert is a blind REPLACE (no read), so it needs
        // no transaction; a dotted insert reads the record first.
        if (segs.len <= 1) {
            try self.putRecordRaw(namespace, segs[0], try encodeRecord(arena, value));
            return;
        }
        try self.beginWriteTx();
        errdefer self.rollbackWriteTx();
        var record: json.Value = .null;
        if (segs.len > 1) record = (try self.getRecord(arena, namespace, segs[0])) orelse .{ .object = .empty };
        const new_record = try ds.insertPath(arena, record, segs[1..], value);
        try self.putRecordRaw(namespace, segs[0], try encodeRecord(arena, new_record));
        try self.execSql("COMMIT");
    }

    pub fn updateItem(self: *SqliteStore, arena: std.mem.Allocator, namespace: [:0]const u8, key: anytype, value: json.Value) Error!void {
        const pk = try ds.parseKey(key);
        const segs = pk.slice();
        self.lockRmw();
        defer self.unlockRmw();
        try self.beginWriteTx();
        errdefer self.rollbackWriteTx();
        const record = (try self.getRecord(arena, namespace, segs[0])) orelse return Error.KeyNotFound;
        const new_record = try ds.updatePath(arena, record, segs[1..], value);
        try self.putRecordRaw(namespace, segs[0], try encodeRecord(arena, new_record));
        try self.execSql("COMMIT");
    }

    pub fn deleteItem(self: *SqliteStore, arena: std.mem.Allocator, namespace: [:0]const u8, key: anytype) Error!json.Value {
        const pk = try ds.parseKey(key);
        const segs = pk.slice();
        self.lockRmw();
        defer self.unlockRmw();
        try self.beginWriteTx();
        errdefer self.rollbackWriteTx();
        const removed = try self.deleteRecord(arena, namespace, segs);
        try self.execSql("COMMIT");
        return removed;
    }

    /// Bulk form of deleteItem for the whole `history` namespace: one
    /// transaction clears the KV rows and the migrated `job_history`
    /// table, instead of one BEGIN/decode/delete/COMMIT per job (the
    /// per-item loop in history delete-all was N+1 round-trips).
    pub fn deleteAllHistoryJobs(self: *SqliteStore, arena: std.mem.Allocator) Error!void {
        _ = arena;
        self.lockRmw();
        defer self.unlockRmw();
        try self.execSql("BEGIN IMMEDIATE");
        errdefer self.execSql("ROLLBACK") catch |err|
            std.log.warn("history deletion rollback failed: {}", .{err});
        try self.execSql("DELETE FROM namespace_store WHERE namespace='history'");
        // Drop-in rows only exist in a migrated Moonraker db; a fresh
        // phobos db has no such table and must not error (mirrors the
        // hasTable guards on the read/delete paths).
        if (try self.hasTable("job_history")) {
            try self.execSql("DELETE FROM job_history");
        }
        try self.execSql("COMMIT");
    }

    fn deleteRecord(self: *SqliteStore, arena: std.mem.Allocator, namespace: [:0]const u8, segs: []const []const u8) Error!json.Value {
        const record = (try self.getRecord(arena, namespace, segs[0])) orelse return Error.KeyNotFound;
        const res = try ds.deletePath(record, segs[1..]);
        if (res.record) |new_record| {
            try self.putRecordRaw(namespace, segs[0], try encodeRecord(arena, new_record));
        } else {
            // Removing the last shadow field must not resurrect its table row.
            if (std.mem.eql(u8, namespace, "history")) try self.deleteHistoryRow(segs[0]);
            if (std.mem.eql(u8, namespace, "history_totals") and std.mem.eql(u8, segs[0], "totals") and try self.hasTable("job_totals"))
                try self.execSql("DELETE FROM job_totals WHERE provider='history'");
            try self.putRecordRaw(namespace, segs[0], null);
        }
        return res.removed;
    }

    pub fn listNamespaces(self: *SqliteStore, arena: std.mem.Allocator) Error![][]const u8 {
        self.lockRmw();
        defer self.unlockRmw();
        if (self.namespace_list_stmt == null)
            self.namespace_list_stmt = try self.prepare("SELECT DISTINCT namespace FROM namespace_store ORDER BY namespace");
        const stmt = self.namespace_list_stmt.?;
        errdefer _ = c.sqlite3_reset(stmt);
        var out: std.ArrayList([]const u8) = .empty;
        var rc = c.sqlite3_step(stmt);
        while (rc == c.SQLITE_ROW) : (rc = c.sqlite3_step(stmt)) {
            const n: usize = @intCast(c.sqlite3_column_bytes(stmt, 0));
            const txt = c.sqlite3_column_text(stmt, 0) orelse continue;
            try out.append(arena, try arena.dupe(u8, txt[0..n]));
        }
        if (rc != c.SQLITE_DONE) return Error.BackendError;
        if (c.sqlite3_reset(stmt) != c.SQLITE_OK) return Error.BackendError;
        return out.toOwnedSlice(arena);
    }

    /// Full-table read for the debug route (Moonraker `get_table`):
    /// every row of `table_name` as a column-to-value object, in table
    /// order. Unknown tables are `TableNotFound`. `namespace_store`
    /// values decode through the Moonraker record codec; other tables
    /// map by storage class (BLOB to lossy UTF-8 text). Capped at
    /// `max_table_rows` so a debug dump cannot materialize an unbounded
    /// history table into one response.
    pub fn getTable(self: *SqliteStore, arena: std.mem.Allocator, table_name: []const u8, row_cap: usize) Error![]json.Value {
        self.lockRmw();
        defer self.unlockRmw();
        if (!try self.hasTable(table_name)) return Error.TableNotFound;
        var buf: [256]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buf);
        w.writeAll("SELECT * FROM ") catch return Error.BackendError;
        writeQuotedIdent(&w, table_name) catch return Error.BackendError;
        const sql = buf[0..w.end];
        const stmt = try self.prepare(sql);
        defer _ = c.sqlite3_finalize(stmt);
        const ncols: usize = @intCast(c.sqlite3_column_count(stmt));
        var names: std.ArrayList([]const u8) = .empty;
        for (0..ncols) |i| {
            const nm = c.sqlite3_column_name(stmt, @intCast(i)) orelse return Error.BackendError;
            try names.append(arena, try arena.dupe(u8, std.mem.span(nm)));
        }
        const is_ns = std.mem.eql(u8, table_name, "namespace_store");
        var rows: std.ArrayList(json.Value) = .empty;
        var rc = c.sqlite3_step(stmt);
        while (rc == c.SQLITE_ROW) : (rc = c.sqlite3_step(stmt)) {
            if (row_cap > 0 and rows.items.len >= row_cap) return Error.BackendError;
            var row: json.ObjectMap = .empty;
            for (names.items, 0..) |name, i| {
                const idx: c_int = @intCast(i);
                const val: json.Value = switch (c.sqlite3_column_type(stmt, idx)) {
                    c.SQLITE_NULL => .null,
                    SQLITE_INTEGER => .{ .integer = c.sqlite3_column_int64(stmt, idx) },
                    SQLITE_FLOAT => .{ .float = c.sqlite3_column_double(stmt, idx) },
                    SQLITE_TEXT => .{ .string = try colText(arena, stmt, idx) },
                    SQLITE_BLOB => blk: {
                        const n2: usize = @intCast(c.sqlite3_column_bytes(stmt, idx));
                        const p = c.sqlite3_column_blob(stmt, idx);
                        const bytes: []const u8 = if (p) |pp| @as([*]const u8, @ptrCast(pp))[0..n2] else &.{};
                        if (is_ns and std.mem.eql(u8, name, "value")) {
                            break :blk try decodeRecord(arena, bytes);
                        }
                        break :blk .{ .string = try arena.dupe(u8, bytes) };
                    },
                    else => .null,
                };
                try row.put(arena, name, val);
            }
            // Credential rows never cross this API: a whole-table dump
            // is the one path that could otherwise leak password hashes
            // and signing secrets (database.zig refuses them elsewhere).
            if (is_ns) {
                if (row.get("namespace")) |ns| {
                    if (ns == .string and std.mem.eql(u8, ns.string, "authorized_users")) continue;
                }
            }
            try rows.append(arena, .{ .object = row });
        }
        if (rc != c.SQLITE_DONE) return Error.BackendError;
        return rows.toOwnedSlice(arena);
    }

    pub fn getNamespace(self: *SqliteStore, arena: std.mem.Allocator, namespace: [:0]const u8) Error!json.Value {
        self.lockRmw();
        defer self.unlockRmw();
        const stmt = try self.cachedStmt(&self.namespace_rows_stmt, "SELECT key, value FROM namespace_store WHERE namespace=?1");
        defer resetStmt(stmt);
        try bindText(stmt, 1, namespace);
        var obj: json.ObjectMap = .empty;
        var rc = c.sqlite3_step(stmt);
        while (rc == c.SQLITE_ROW) : (rc = c.sqlite3_step(stmt)) {
            const kn: usize = @intCast(c.sqlite3_column_bytes(stmt, 0));
            const ktxt = c.sqlite3_column_text(stmt, 0) orelse continue;
            const key = try arena.dupe(u8, ktxt[0..kn]);
            const vn: usize = @intCast(c.sqlite3_column_bytes(stmt, 1));
            const vptr = c.sqlite3_column_blob(stmt, 1);
            const vbytes = if (vptr) |p| @as([*]const u8, @ptrCast(p))[0..vn] else &[_]u8{};
            try obj.put(arena, key, try decodeRecord(arena, vbytes));
        }
        if (rc != c.SQLITE_DONE) return Error.BackendError;
        // Drop-in compatibility: a Moonraker `moonraker-sql.db` keeps job history
        // in the dedicated `job_history`/`job_totals` tables. History adds every
        // table job whose id has no KV record (KV wins); totals come from the
        // table until phobos saves its own.
        if (std.mem.eql(u8, namespace, "history")) try self.mergeHistoryTable(arena, &obj);
        if (std.mem.eql(u8, namespace, "history_totals")) {
            const totals = try self.totalsFromTable(arena);
            var it = totals.object.iterator();
            while (it.next()) |entry| {
                const gop = try obj.getOrPut(arena, entry.key_ptr.*);
                if (!gop.found_existing) gop.value_ptr.* = entry.value_ptr.*;
            }
        }
        return .{ .object = obj };
    }

    /// Select scalar IDs before decoding metadata. Noncanonical KV records use
    /// the namespace path so its key/type/error semantics stay unchanged.
    pub fn getHistoryPage(self: *SqliteStore, arena: std.mem.Allocator, page: ds.HistoryPage) Error!?[]ds.HistoryJob {
        self.lockRmw();
        defer self.unlockRmw();
        const Key = struct { id: u64, from_kv: bool = false };
        var keys: std.ArrayList(Key) = .empty;
        // Descriptor scan: fetch keys plus an integer gate flag computed
        // from only the first value byte (`substr`/`length`), never whole
        // record blobs. Fetching `value` pulled every job record through
        // SQLite storage on each paged list just to check the leading
        // `'{'`. The flag preserves the old failure mode: any non-object
        // descriptor in the streamed order returns `null` (caller's KV
        // fallback re-reads the full namespace), while the `LIMIT` bound
        // keeps the scan to `start + limit` candidates for a page.
        const desc_bound: i64 = if (page.limit > 0)
            @max(0, page.start) +| page.limit
        else
            -1;
        // Canonical keys are minimum-width-6 hex, so numeric order is
        // (length, text): a 7-digit id (>= 0x1000000) sorts after every
        // 6-digit one, which plain text order would invert.
        const kv_sql = if (page.ascending)
            "SELECT key, (hex(substr(value,1,1))='7B' AND length(value) >= 2) FROM namespace_store WHERE namespace='history' ORDER BY length(key) ASC, key ASC"
        else
            "SELECT key, (hex(substr(value,1,1))='7B' AND length(value) >= 2) FROM namespace_store WHERE namespace='history' ORDER BY length(key) DESC, key DESC";
        const kv = try self.cachedStmt(if (page.ascending) &self.history_kv_keys_stmt else &self.history_kv_desc_stmt, kv_sql);
        defer resetStmt(kv);
        var rc = c.sqlite3_step(kv);
        while (rc == c.SQLITE_ROW) : (rc = c.sqlite3_step(kv)) {
            const key = colTextRaw(kv, 0) orelse return null;
            const id = std.fmt.parseInt(u64, key, 16) catch return null;
            var canonical: [16]u8 = undefined;
            const formatted = std.mem.print(&canonical, "{X:0>6}", .{id}) catch unreachable;
            if (!std.mem.eql(u8, key, formatted)) return null;
            if (c.sqlite3_column_int64(kv, 1) == 0) return null;
            try keys.append(arena, .{ .id = id, .from_kv = true });
            // Page bound without a SQL LIMIT: stepping stops here, so a
            // small page never walks the whole namespace. (A bound
            // `LIMIT ?1` re-prepares this cached statement on every
            // step-after-reset in the vendored SQLite.)
            if (desc_bound >= 0 and keys.items.len >= @as(usize, @intCast(desc_bound))) break;
        }
        if (rc != c.SQLITE_DONE and rc != c.SQLITE_ROW) return Error.BackendError;
        const has_history_table = try self.hasTable("job_history");
        if (has_history_table and keys.items.len == 0) {
            const rows_sql = if (page.ascending)
                job_history_select ++ " WHERE job_id >= 0 ORDER BY job_id ASC LIMIT ?1 OFFSET ?2"
            else
                job_history_select ++ " WHERE job_id >= 0 ORDER BY job_id DESC LIMIT ?1 OFFSET ?2";
            const rows = try self.cachedStmt(if (page.ascending) &self.history_keys_asc_stmt else &self.history_keys_desc_stmt, rows_sql);
            defer resetStmt(rows);
            if (c.sqlite3_bind_int64(rows, 1, if (page.limit > 0) page.limit else -1) != c.SQLITE_OK or
                c.sqlite3_bind_int64(rows, 2, if (page.limit > 0) @max(0, page.start) else 0) != c.SQLITE_OK) return Error.BackendError;
            var result: std.ArrayList(ds.HistoryJob) = .empty;
            rc = c.sqlite3_step(rows);
            while (rc == c.SQLITE_ROW) : (rc = c.sqlite3_step(rows)) {
                const row = (try mapJobRow(arena, rows)) orelse return Error.BackendError;
                try result.append(arena, .{ .key = row.key, .val = row.value });
            }
            if (rc != c.SQLITE_DONE) return Error.BackendError;
            return try result.toOwnedSlice(arena);
        }
        if (has_history_table) {
            // Table ids join the KV descriptors in direction order with
            // the same page bound, so the merge below never materializes
            // the full id space for a small page.
            const ids_suffix_asc = " ORDER BY job_id ASC";
            const ids_suffix_desc = " ORDER BY job_id DESC";
            const ids_sql = if (keys.items.len == 0)
                (if (page.ascending) "SELECT job_id FROM job_history WHERE job_id >= 0" ++ ids_suffix_asc else "SELECT job_id FROM job_history WHERE job_id >= 0" ++ ids_suffix_desc)
            else if (page.ascending)
                "SELECT job_id FROM job_history WHERE job_id >= 0 AND NOT EXISTS " ++
                    "(SELECT 1 FROM namespace_store WHERE namespace='history' AND key=printf('%06llX',job_history.job_id))" ++
                    ids_suffix_asc
            else
                "SELECT job_id FROM job_history WHERE job_id >= 0 AND NOT EXISTS " ++
                    "(SELECT 1 FROM namespace_store WHERE namespace='history' AND key=printf('%06llX',job_history.job_id))" ++
                    ids_suffix_desc;
            const ids = try self.cachedStmt(if (page.ascending) &self.history_ids_stmt else &self.history_ids_desc_stmt, ids_sql);
            defer resetStmt(ids);
            rc = c.sqlite3_step(ids);
            var ids_seen: usize = 0;
            while (rc == c.SQLITE_ROW) : (rc = c.sqlite3_step(ids)) {
                const id: u64 = @intCast(c.sqlite3_column_int64(ids, 0));
                try keys.append(arena, .{ .id = id });
                ids_seen += 1;
                if (desc_bound >= 0 and ids_seen >= @as(usize, @intCast(desc_bound))) break;
            }
            if (rc != c.SQLITE_DONE and rc != c.SQLITE_ROW) return Error.BackendError;
        }
        // Both streams arrive in direction order (KV by canonical key text,
        // which is numeric order for fixed-width hex; ids numerically).
        // Merge them in place instead of sorting the union: O(n) with no
        // comparisons past the page window. Duplicate ids (a KV row
        // shadowing a table row of the same id) resolve KV-first, as
        // before. A page slice then walks past `start` ids without
        // decoding any of them.
        if (keys.items.len > 1) {
            const kv_count = blk: {
                var n: usize = 0;
                for (keys.items) |k| {
                    if (!k.from_kv) break;
                    n += 1;
                }
                break :blk n;
            };
            const merged = try arena.alloc(Key, keys.items.len);
            defer arena.free(merged);
            var i: usize = 0;
            var j: usize = kv_count;
            var w: usize = 0;
            while (i < kv_count and j < keys.items.len) {
                const take_kv = if (page.ascending)
                    keys.items[i].id <= keys.items[j].id
                else
                    keys.items[i].id >= keys.items[j].id;
                if (take_kv) {
                    merged[w] = keys.items[i];
                    i += 1;
                } else {
                    merged[w] = keys.items[j];
                    j += 1;
                }
                w += 1;
            }
            while (i < kv_count) : (i += 1) {
                merged[w] = keys.items[i];
                w += 1;
            }
            while (j < keys.items.len) : (j += 1) {
                merged[w] = keys.items[j];
                w += 1;
            }
            @memcpy(keys.items, merged[0..w]);
        }
        var selected = keys.items;
        if (page.limit > 0) {
            selected = selected[@min(std.math.lossyCast(usize, page.start), selected.len)..];
            selected = selected[0..@min(std.math.lossyCast(usize, page.limit), selected.len)];
        }
        const result = try arena.alloc(ds.HistoryJob, selected.len);
        var table_row: ?*c.sqlite3_stmt = null;
        defer if (table_row) |stmt| resetStmt(stmt);
        for (selected, result) |entry, *job| {
            if (entry.from_kv) {
                const key = try arena.print("{X:0>6}", .{entry.id});
                job.* = .{ .key = key, .val = (try self.getRecord(arena, "history", key)) orelse return Error.BackendError };
            } else {
                if (table_row == null) table_row = try self.cachedStmt(&self.job_history_get_stmt, job_history_select ++ " WHERE job_id=?1");
                const stmt = table_row.?;
                resetStmt(stmt);
                if (c.sqlite3_bind_int64(stmt, 1, @intCast(entry.id)) != c.SQLITE_OK) return Error.BackendError;
                if (c.sqlite3_step(stmt) != c.SQLITE_ROW) return Error.BackendError;
                const row = (try mapJobRow(arena, stmt)) orelse return Error.BackendError;
                job.* = .{ .key = row.key, .val = row.value };
            }
        }
        return result;
    }

    /// True when the database has a table named `name`. Distinguishes a fresh
    /// phobos database from a failing read of a migrated Moonraker table.
    fn hasTable(self: *SqliteStore, name: []const u8) Error!bool {
        if (self.table_exists_stmt == null)
            self.table_exists_stmt = try self.prepare("SELECT 1 FROM sqlite_schema WHERE type='table' AND name=?1");
        const stmt = self.table_exists_stmt.?;
        errdefer {
            _ = c.sqlite3_reset(stmt);
            _ = c.sqlite3_clear_bindings(stmt);
        }
        try bindText(stmt, 1, name);
        const exists = switch (c.sqlite3_step(stmt)) {
            c.SQLITE_ROW => true,
            c.SQLITE_DONE => false,
            else => return Error.BackendError,
        };
        if (c.sqlite3_reset(stmt) != c.SQLITE_OK or c.sqlite3_clear_bindings(stmt) != c.SQLITE_OK)
            return Error.BackendError;
        return exists;
    }

    /// Add each Moonraker `job_history` row to `obj` in the `{job_id: job}`
    /// shape phobos's history component expects, unless `obj` already holds
    /// that id.
    fn mergeHistoryTable(self: *SqliteStore, arena: std.mem.Allocator, obj: *json.ObjectMap) Error!void {
        if (!try self.hasTable("job_history")) return;
        const stmt = try self.cachedStmt(&self.job_history_all_stmt, job_history_select);
        defer resetStmt(stmt);
        var rc = c.sqlite3_step(stmt);
        while (rc == c.SQLITE_ROW) : (rc = c.sqlite3_step(stmt)) {
            // Skip rows the KV side already shadows before decoding: mapJobRow
            // materializes the whole job object (many allocations) that
            // getOrPut would then discard.
            const id = std.math.cast(u64, c.sqlite3_column_int64(stmt, 0)) orelse continue;
            var key_buf: [16]u8 = undefined;
            const key = std.mem.print(&key_buf, "{X:0>6}", .{id}) catch unreachable;
            if (obj.contains(key)) continue;
            const row = (try mapJobRow(arena, stmt)) orelse continue;
            const gop = try obj.getOrPut(arena, row.key);
            if (!gop.found_existing) gop.value_ptr.* = row.value;
        }
        if (rc != c.SQLITE_DONE) return Error.BackendError;
    }

    /// Read a single job from Moonraker's `job_history` table by its hex
    /// `job_key` (phobos's 6-hex job id), using the table's PRIMARY KEY for an
    /// indexed lookup. Returns null if the table is absent, the key is not a
    /// hex job id, or no such job exists.
    fn historyJobFromTable(self: *SqliteStore, arena: std.mem.Allocator, job_key: []const u8) Error!?json.Value {
        const jid = jobRowId(job_key) orelse return null;
        if (!try self.hasTable("job_history")) return null;
        const stmt = try self.cachedStmt(&self.job_history_get_stmt, job_history_select ++ " WHERE job_id=?1");
        defer resetStmt(stmt);
        if (c.sqlite3_bind_int64(stmt, 1, jid) != c.SQLITE_OK) return Error.BackendError;
        return switch (c.sqlite3_step(stmt)) {
            c.SQLITE_ROW => if (try mapJobRow(arena, stmt)) |row| row.value else null,
            c.SQLITE_DONE => null,
            else => Error.BackendError,
        };
    }

    /// Delete a backing history row, if one exists.
    fn deleteHistoryRow(self: *SqliteStore, job_key: []const u8) Error!void {
        const id = jobRowId(job_key) orelse return;
        if (!try self.hasTable("job_history")) return;
        const stmt = try self.cachedStmt(&self.job_history_delete_stmt, "DELETE FROM job_history WHERE job_id=?1");
        defer resetStmt(stmt);
        if (c.sqlite3_bind_int64(stmt, 1, id) != c.SQLITE_OK) return Error.BackendError;
        if (c.sqlite3_step(stmt) != c.SQLITE_DONE) return Error.BackendError;
    }

    /// The `history_totals` records phobos would hold for a migrated
    /// `job_totals` table: `totals` with the job fields and `aux_totals` with
    /// one `{provider, field, maximum, total}` per auxiliary field.
    fn totalsFromTable(self: *SqliteStore, arena: std.mem.Allocator) Error!json.Value {
        var records: json.ObjectMap = .empty;
        if (!try self.hasTable("job_totals")) return .{ .object = records };
        const stmt = try self.cachedStmt(&self.job_totals_stmt, "SELECT provider, field, maximum, total FROM job_totals");
        defer resetStmt(stmt);
        var job: json.ObjectMap = .empty;
        var aux: json.Array = .init(arena);
        var rc = c.sqlite3_step(stmt);
        while (rc == c.SQLITE_ROW) : (rc = c.sqlite3_step(stmt)) {
            const provider = colTextRaw(stmt, 0) orelse continue;
            const field = try arena.dupe(u8, colTextRaw(stmt, 1) orelse continue);
            const maximum = colFloat(stmt, 2);
            const total = colFloat(stmt, 3);
            if (std.mem.eql(u8, provider, "history")) {
                // As Moonraker reads its rows: a field has one or the other.
                try job.put(arena, field, .{ .float = maximum orelse total orelse 0 });
                continue;
            }
            var item: json.ObjectMap = .empty;
            try item.put(arena, "provider", .{ .string = try arena.dupe(u8, provider) });
            try item.put(arena, "field", .{ .string = field });
            try item.put(arena, "maximum", if (maximum) |v| .{ .float = v } else .null);
            try item.put(arena, "total", if (total) |v| .{ .float = v } else .null);
            try aux.append(.{ .object = item });
        }
        if (rc != c.SQLITE_DONE) return Error.BackendError;
        if (job.count() > 0) try records.put(arena, "totals", .{ .object = job });
        if (aux.items.len > 0) try records.put(arena, "aux_totals", .{ .array = aux });
        return .{ .object = records };
    }

    /// Largest job id across the KV records and the migrated table, without
    /// decoding any record body: the KV keys are hex-parsed (a non-hex key
    /// is not a job id, matching loadAllJobs' filter), and the table side is
    /// a scalar MAX over its INTEGER PRIMARY KEY.
    pub fn getHistoryMaxJobId(self: *SqliteStore, arena: std.mem.Allocator) Error!?u64 {
        _ = arena;
        self.lockRmw();
        defer self.unlockRmw();
        var max_id: u64 = 0;
        var any: bool = false;
        const kv = try self.cachedStmt(&self.history_max_keys_stmt, "SELECT key FROM namespace_store WHERE namespace='history'");
        defer resetStmt(kv);
        var rc = c.sqlite3_step(kv);
        while (rc == c.SQLITE_ROW) : (rc = c.sqlite3_step(kv)) {
            const key = colTextRaw(kv, 0) orelse continue;
            const id = std.fmt.parseInt(u64, key, 16) catch continue;
            any = true;
            if (id > max_id) max_id = id;
        }
        if (rc != c.SQLITE_DONE) return Error.BackendError;
        if (try self.hasTable("job_history")) {
            const stmt2 = try self.cachedStmt(&self.job_history_max_stmt, "SELECT MAX(job_id) FROM job_history");
            defer resetStmt(stmt2);
            // An unread maximum would hand out an id that is already in use.
            if (c.sqlite3_step(stmt2) != c.SQLITE_ROW) return Error.BackendError;
            const v = c.sqlite3_column_int64(stmt2, 0);
            if (v > 0) {
                any = true;
                if (@as(u64, @intCast(v)) > max_id) max_id = @intCast(v);
            }
        }
        return if (any) max_id else 0;
    }

    // --- database.py maintenance: compact / backup / restore -------------

    fn scalarPragmaInt(self: *SqliteStore, comptime name: []const u8) Error!i64 {
        const stmt = try self.prepare("PRAGMA " ++ name);
        defer _ = c.sqlite3_finalize(stmt);
        const rc = c.sqlite3_step(stmt);
        if (rc != c.SQLITE_ROW) return Error.BackendError;
        return c.sqlite3_column_int64(stmt, 0);
    }

    fn fileSizeLocked(self: *SqliteStore) Error!i64 {
        return (try self.scalarPragmaInt("page_count")) * (try self.scalarPragmaInt("page_size"));
    }

    /// VACUUM the database (Moonraker `compact_database`).
    pub fn compactDatabase(self: *SqliteStore, arena: std.mem.Allocator) Error!ds.Compaction {
        _ = arena;
        self.lockRmw();
        defer self.unlockRmw();
        self.finalizeAllStmts();
        // A failed size probe must not masquerade as a real size: reporting
        // previous=0/new=previous tells the operator compaction shrank
        // nothing (or everything) when the probe itself failed. Propagate
        // before VACUUM so a broken store is reported, not papered over;
        // after VACUUM, propagate so a successful shrink is not hidden
        // behind stale numbers.
        const previous = try self.fileSizeLocked();
        try self.execSql("VACUUM;");
        const new_size = try self.fileSizeLocked();
        return .{ .previous_size = previous, .new_size = new_size };
    }

    /// Online backup to `dest_path` (Moonraker `backup_database`).
    ///
    /// Writes to a sibling `<name>.tmp` file, verifies it with
    /// `PRAGMA integrity_check`, fsyncs file and parent directory, then
    /// atomically renames it into place. A power loss mid-backup therefore
    /// leaves either the previous backup or a complete new one, never a
    /// truncated file acknowledged as good (see docs/BACKUP_RESTORE.md).
    pub fn backupDatabase(self: *SqliteStore, arena: std.mem.Allocator, dest_path: [:0]const u8) Error!void {
        self.lockRmw();
        defer self.unlockRmw();
        const dest_slice: []const u8 = std.mem.sliceTo(dest_path, 0);
        const tmp_path = try arena.print("{s}.tmp", .{dest_slice});
        const tmp_z = try arena.dupeSentinel(u8, tmp_path, 0);
        std.Io.Dir.cwd().deleteFile(self.io, tmp_path) catch |err| switch (err) {
            error.FileNotFound => {},
            else => std.log.warn("sqlite backup staging {s} removal failed: {s}", .{ tmp_path, @errorName(err) }),
        };
        errdefer std.Io.Dir.cwd().deleteFile(self.io, tmp_path) catch |err| switch (err) {
            error.FileNotFound => {},
            else => std.log.warn("sqlite backup staging {s} cleanup failed: {s}", .{ tmp_path, @errorName(err) }),
        };
        {
            var dest_db: ?*c.sqlite3 = null;
            const flags = c.SQLITE_OPEN_READWRITE | c.SQLITE_OPEN_CREATE | c.SQLITE_OPEN_FULLMUTEX;
            if (c.sqlite3_open_v2(tmp_z.ptr, &dest_db, flags, null) != c.SQLITE_OK) {
                if (dest_db) |d| _ = c.sqlite3_close_v2(d);
                return Error.BackendError;
            }
            const dest = dest_db.?;
            // Backups contain API keys/JWT seeds (docs/BACKUP_RESTORE.md):
            // restrict the staging file to 0600 immediately, before the
            // backup API writes any secrets into it. sqlite3_open_v2
            // creates the file with umask-derived permissions (typically
            // 0644); chmod-ing only after close (below) would leave the
            // full secret window world-readable for the whole copy.
            {
                var staging = std.Io.Dir.cwd().openFile(self.io, tmp_path, .{ .mode = .write_only }) catch return Error.BackendError;
                defer staging.close(self.io);
                staging.setPermissions(self.io, .fromMode(0o600)) catch return Error.BackendError;
            }
            // Close on every error path below (destOk/verifyIntegrity `try`s);
            // the success path closes explicitly and clears this guard.
            var dest_closed = false;
            defer {
                if (!dest_closed) _ = c.sqlite3_close_v2(dest);
            }
            try destOk(dest, "PRAGMA journal_mode=DELETE;");
            const backup = c.sqlite3_backup_init(dest, "main", self.db, "main") orelse return Error.BackendError;
            var rc = c.sqlite3_backup_step(backup, -1);
            if (rc != c.SQLITE_DONE) {
                var tries: usize = 0;
                while ((rc == 5 or rc == 6) and tries < 20) : (tries += 1) {
                    rc = c.sqlite3_backup_step(backup, -1);
                    if (rc == c.SQLITE_DONE) break;
                }
            }
            const finish_rc = c.sqlite3_backup_finish(backup);
            if (rc != c.SQLITE_DONE or finish_rc != c.SQLITE_OK or c.sqlite3_errcode(dest) != c.SQLITE_OK) {
                return Error.BackendError;
            }
            // Remove any stale WAL/sidecars left by an earlier aborted temp
            // file; the publish below is a single database file.
            try destOk(dest, "PRAGMA wal_checkpoint(TRUNCATE);");
            try verifyIntegrity(dest);
            if (c.sqlite3_close_v2(dest) != c.SQLITE_OK) {
                dest_closed = true;
                return Error.BackendError;
            }
            dest_closed = true;
            // fsync the closed file through a fresh std.Io handle: closing
            // flushed SQLite's caches; this sync makes the bytes durable
            // before the atomic rename publishes them.
            var synced = std.Io.Dir.cwd().openFile(self.io, tmp_path, .{ .mode = .write_only }) catch return Error.BackendError;
            defer synced.close(self.io);
            // Re-assert 0600 before the rename (staging was already
            // restricted above; this covers any umask/path quirk).
            synced.setPermissions(self.io, .fromMode(0o600)) catch return Error.BackendError;
            synced.sync(self.io) catch return Error.BackendError;
        }
        const parent_path = std.Io.Dir.path.dirname(tmp_path) orelse ".";
        var parent_dir = std.Io.Dir.cwd().openDir(self.io, parent_path, .{}) catch return Error.BackendError;
        defer parent_dir.close(self.io);
        parent_dir.rename(std.Io.Dir.path.basename(tmp_path), parent_dir, std.Io.Dir.path.basename(dest_slice), self.io) catch return Error.BackendError;
        dir_sync.syncDir(parent_path, self.io) catch return Error.BackendError;
    }

    fn destOk(db: *c.sqlite3, sql: [:0]const u8) Error!void {
        if (c.sqlite3_exec(db, sql.ptr, null, null, null) != c.SQLITE_OK) return Error.BackendError;
        if (c.sqlite3_errcode(db) != c.SQLITE_OK) return Error.BackendError;
    }

    fn verifyIntegrityIn(self: *SqliteStore, schema: []const u8) Error!void {
        var buf: [128]u8 = undefined;
        const sql = std.mem.print(&buf, "PRAGMA {s}.integrity_check", .{schema}) catch return Error.BackendError;
        const stmt = try self.prepare(sql);
        defer _ = c.sqlite3_finalize(stmt);
        const rc = c.sqlite3_step(stmt);
        if (rc != c.SQLITE_ROW) return Error.BackendError;
        const text = colTextRaw(stmt, 0) orelse return Error.BackendError;
        if (!std.mem.eql(u8, text, "ok")) return Error.BackendError;
        if (c.sqlite3_step(stmt) == c.SQLITE_ROW) return Error.BackendError;
        // integrity_check proves B-tree shape only, never FKs: a backup
        // written with foreign_keys=OFF can hold orphans that fail only
        // when the live connection (foreign_keys=ON) copies them. Refuse
        // before any mutation.
        var fk_buf: [128]u8 = undefined;
        const fk_sql = std.mem.print(&fk_buf, "PRAGMA {s}.foreign_key_check", .{schema}) catch return Error.BackendError;
        const fk_stmt = try self.prepare(fk_sql);
        defer _ = c.sqlite3_finalize(fk_stmt);
        if (c.sqlite3_step(fk_stmt) == c.SQLITE_ROW) return Error.BackendError;
    }

    fn verifyIntegrity(db: *c.sqlite3) Error!void {
        var stmt: ?*c.sqlite3_stmt = null;
        const sql: [*:0]const u8 = "PRAGMA integrity_check";
        if (c.sqlite3_prepare_v2(db, sql, -1, &stmt, null) != c.SQLITE_OK) return Error.BackendError;
        const st = stmt.?;
        defer _ = c.sqlite3_finalize(st);
        const rc = c.sqlite3_step(st);
        if (rc != c.SQLITE_ROW) return Error.BackendError;
        const text = colTextRaw(st, 0) orelse return Error.BackendError;
        if (!std.mem.eql(u8, text, "ok")) return Error.BackendError;
        // Any second row means further problems were reported.
        if (c.sqlite3_step(st) == c.SQLITE_ROW) return Error.BackendError;
        // Backup destination is published as authoritative but never
        // re-opened by this process; an FK orphan inside it must not be
        // published as "verified" (see verifyIntegrityIn).
        const fk_sql: [*:0]const u8 = "PRAGMA foreign_key_check";
        var fk_stmt: ?*c.sqlite3_stmt = null;
        if (c.sqlite3_prepare_v2(db, fk_sql, -1, &fk_stmt, null) != c.SQLITE_OK) return Error.BackendError;
        const fk_st = fk_stmt.?;
        defer _ = c.sqlite3_finalize(fk_st);
        if (c.sqlite3_step(fk_st) == c.SQLITE_ROW) return Error.BackendError;
    }

    /// Moonraker tables that hold data outside `namespace_store`.
    const legacy_tables = [_]struct { name: []const u8, create: [:0]const u8 }{
        .{ .name = "job_history", .create =
        \\CREATE TABLE job_history (
        \\    job_id INTEGER PRIMARY KEY ASC,
        \\    user TEXT NOT NULL,
        \\    filename TEXT,
        \\    status TEXT NOT NULL,
        \\    start_time REAL NOT NULL,
        \\    end_time REAL,
        \\    print_duration REAL NOT NULL,
        \\    total_duration REAL NOT NULL,
        \\    filament_used REAL NOT NULL,
        \\    metadata pyjson,
        \\    auxiliary_data pyjson NOT NULL,
        \\    instance_id TEXT NOT NULL
        \\)
        },
        .{ .name = "job_totals", .create =
        \\CREATE TABLE job_totals (
        \\    provider TEXT NOT NULL,
        \\    field TEXT NOT NULL,
        \\    maximum REAL,
        \\    total REAL,
        \\    instance_id TEXT NOT NULL,
        \\    PRIMARY KEY (provider, field, instance_id)
        \\)
        },
    };

    /// Restore `src_path` over this database (Moonraker `restore_database`):
    /// attach the backup, swap namespace_store rows in one transaction.
    /// Caller removes the attached file after DETACH (deferred here).
    pub fn restoreDatabase(self: *SqliteStore, arena: std.mem.Allocator, src_path: [:0]const u8) Error!ds.RestoreInfo {
        self.lockRmw();
        defer self.unlockRmw();
        self.finalizeAllStmts();
        {
            const attach = try self.prepare("ATTACH DATABASE ?1 AS backup");
            defer _ = c.sqlite3_finalize(attach);
            if (c.sqlite3_bind_text(attach, 1, src_path.ptr, @intCast(src_path.len), c.SQLITE_TRANSIENT) != c.SQLITE_OK) return Error.BackendError;
            const rc = c.sqlite3_step(attach);
            if (rc != c.SQLITE_DONE) return Error.BackendError;
        }
        defer self.execSql("DETACH DATABASE backup;") catch |err|
            std.log.warn("database restore: DETACH DATABASE backup failed: {s}", .{@errorName(err)});
        // Refuse a corrupt backup before mutating anything; the backup
        // path is operator/API input that may name any file in the
        // backup directory (see docs/BACKUP_RESTORE.md).
        try self.verifyIntegrityIn("backup");
        if (!try self.hasTableIn("backup", "namespace_store")) return Error.BackendError;
        if (!try self.tableHasColumns("backup", "namespace_store", &.{ "namespace", "key", "value" })) return Error.BackendError;
        try self.execSql("BEGIN IMMEDIATE;");
        errdefer self.execSql("ROLLBACK;") catch |err|
            std.log.warn("database restore: ROLLBACK failed after error: {s}", .{@errorName(err)});
        // A database phobos created has neither table, but a backup taken from
        // a migrated Moonraker database does.
        for (legacy_tables) |table| {
            if (!try self.hasTable(table.name) and try self.hasTableIn("backup", table.name)) try self.execSql(table.create);
        }
        // job_history/job_totals restore by column name (copyTableByName),
        // so a schema-version drift (gained/dropped/reordered columns) is
        // safe — newer live columns take their defaults. Refuse a backup
        // missing a column the live read path names: copying without it
        // would silently default every row for a column the app reads.
        // Also refuse when a live NOT NULL column without a default is
        // absent from the backup (including generated columns, which no
        // INSERT column list may name) — the copy would otherwise fail
        // mid-transaction, after namespace rows were already swapped.
        if (try self.hasTable("job_history") and try self.hasTableIn("backup", "job_history") and
            !try self.tableHasColumns("backup", "job_history", &.{ "job_id", "user", "filename", "status", "start_time", "end_time", "print_duration", "total_duration", "filament_used", "metadata", "auxiliary_data" }))
            return Error.BackendError;
        if (try self.hasTable("job_totals") and try self.hasTableIn("backup", "job_totals") and
            !try self.tableHasColumns("backup", "job_totals", &.{ "provider", "field", "maximum", "total" }))
            return Error.BackendError;
        if (try self.hasTable("job_history") and try self.hasTableIn("backup", "job_history") and
            !try self.tableCanCopyByName("job_history"))
            return Error.BackendError;
        if (try self.hasTable("job_totals") and try self.hasTableIn("backup", "job_totals") and
            !try self.tableCanCopyByName("job_totals"))
            return Error.BackendError;
        var restored: std.ArrayList([]const u8) = .empty;
        defer restored.deinit(arena);
        {
            const stmt = try self.prepare("SELECT DISTINCT namespace FROM backup.namespace_store ORDER BY namespace");
            defer _ = c.sqlite3_finalize(stmt);
            var rc = c.sqlite3_step(stmt);
            while (rc == c.SQLITE_ROW) : (rc = c.sqlite3_step(stmt)) {
                const name = colTextRaw(stmt, 0) orelse return Error.BackendError;
                try restored.append(arena, try arena.dupe(u8, name));
            }
            if (rc != c.SQLITE_DONE) return Error.BackendError;
        }
        // Live schema (foreign_keys=ON) may declare CHECK/NOT NULL the
        // backup predates (cf. open()'s guarded rebuild). Copy only rows
        // satisfying every live CHECK, never abort the whole restore on
        // one legacy empty or duplicate row (OR IGNORE skips a duplicate
        // (namespace,key) from a PK-less legacy backup; first row wins);
        // count first so the drop stays visible.
        const ns_total_stmt = try self.prepare("SELECT count(*) FROM backup.namespace_store");
        if (c.sqlite3_step(ns_total_stmt) != c.SQLITE_ROW) {
            _ = c.sqlite3_finalize(ns_total_stmt);
            return Error.BackendError;
        }
        const ns_total = c.sqlite3_column_int64(ns_total_stmt, 0);
        _ = c.sqlite3_finalize(ns_total_stmt);
        try self.execSql("DELETE FROM namespace_store;");
        try self.execSql(
            \\INSERT OR IGNORE INTO namespace_store(namespace,key,value)
            \\SELECT namespace,key,value FROM backup.namespace_store
            \\WHERE length(namespace) > 0 AND length(key) > 0 AND length(value) > 0;
        );
        const ns_kept_stmt = try self.prepare("SELECT count(*) FROM namespace_store");
        if (c.sqlite3_step(ns_kept_stmt) != c.SQLITE_ROW) {
            _ = c.sqlite3_finalize(ns_kept_stmt);
            return Error.BackendError;
        }
        const ns_kept = c.sqlite3_column_int64(ns_kept_stmt, 0);
        _ = c.sqlite3_finalize(ns_kept_stmt);
        if (ns_kept != ns_total)
            std.log.warn("database restore skipped {d} empty/invalid/duplicate namespace_store row(s) of {d}; remaining rows kept", .{ ns_total - ns_kept, ns_total });
        // Whole-database restore must also revert Moonraker's migrated
        // job_history/job_totals tables; leaving them would resurrect
        // post-backup jobs the restore was taken to undo (see
        // docs/BACKUP_RESTORE.md). Absent tables stay absent.
        if (try self.hasTable("job_history")) {
            if (try self.hasTableIn("backup", "job_history")) {
                // Copy by column name, not position: restoreDatabase has
                // already refused a backup missing a read-path or
                // required NOT NULL column (see above), so the common
                // set covers every column the live read path names.
                // Backup-only columns are dropped and live-only columns
                // with defaults take them; reordered columns cannot
                // swap values the way a positional SELECT * would.
                try self.execSql("DELETE FROM job_history;");
                try copyTableByName(self, "job_history");
            } else {
                try self.execSql("DELETE FROM job_history;");
            }
        }
        if (try self.hasTable("job_totals")) {
            if (try self.hasTableIn("backup", "job_totals")) {
                try self.execSql("DELETE FROM job_totals;");
                try copyTableByName(self, "job_totals");
            } else {
                try self.execSql("DELETE FROM job_totals;");
            }
        }
        var tables: std.ArrayList([]const u8) = .empty;
        try tables.append(arena, "namespace_store");
        for (legacy_tables) |table| {
            if (try self.hasTableIn("backup", table.name)) try tables.append(arena, table.name);
        }
        const namespaces = try restored.toOwnedSlice(arena);
        try self.execSql("COMMIT;");
        return .{ .restored_tables = try tables.toOwnedSlice(arena), .restored_namespaces = namespaces };
    }

    /// `INSERT INTO <table>(common...) SELECT common... FROM backup.<table>`,
    /// where the common set is every column present in BOTH schemas (in the
    /// live table's order). Callers must first pass restoreDatabase's
    /// guards, which refuse a backup missing a read-path column or a live
    /// NOT NULL column without a default; this helper then copies by name
    /// instead of by position, so gained/dropped/reordered backup columns
    /// cannot land values in the wrong live columns (backup-only columns
    /// drop, live-only columns with defaults take them). Deriving the set
    /// from both schemas (instead of a fixed known list) also carries
    /// NOT NULL columns such as job_history.instance_id that a hard-coded
    /// list would miss.
    /// Caller has already cleared the live table and holds the restore
    /// transaction. Table/column names come from the SQLite schema itself,
    /// quoted as identifiers, never from request input.
    fn copyTableByName(self: *SqliteStore, table: []const u8) Error!void {
        const live_cols = try tableColumnsIn(self, "main", table);
        defer freeColumnNames(live_cols);
        const backup_cols = try tableColumnsIn(self, "backup", table);
        defer freeColumnNames(backup_cols);
        var buf: [2048]u8 = undefined;
        var stmt: std.Io.Writer = .fixed(&buf);
        stmt.writeAll("INSERT INTO ") catch return Error.BackendError;
        writeQuotedIdent(&stmt, table) catch return Error.BackendError;
        stmt.writeAll("(") catch return Error.BackendError;
        var n: usize = 0;
        for (live_cols) |col| {
            if (!containsStr(backup_cols, col)) continue;
            if (n > 0) stmt.writeAll(",") catch return Error.BackendError;
            writeQuotedIdent(&stmt, col) catch return Error.BackendError;
            n += 1;
        }
        if (n == 0) return;
        stmt.writeAll(") SELECT ") catch return Error.BackendError;
        var m: usize = 0;
        for (live_cols) |col| {
            if (!containsStr(backup_cols, col)) continue;
            if (m > 0) stmt.writeAll(",") catch return Error.BackendError;
            writeQuotedIdent(&stmt, col) catch return Error.BackendError;
            m += 1;
        }
        stmt.writeAll(" FROM backup.") catch return Error.BackendError;
        writeQuotedIdent(&stmt, table) catch return Error.BackendError;
        stmt.writeAll(";") catch return Error.BackendError;
        const sql = std.heap.smp_allocator.dupeSentinel(u8, buf[0..stmt.end], 0) catch return Error.OutOfMemory;
        defer std.heap.smp_allocator.free(sql);
        try self.execSql(sql);
    }

    fn containsStr(items: []const []const u8, needle: []const u8) bool {
        for (items) |it| if (std.mem.eql(u8, it, needle)) return true;
        return false;
    }

    fn containsCi(haystack: []const u8, needle_lower: []const u8) bool {
        if (needle_lower.len > haystack.len) return false;
        var i: usize = 0;
        while (i + needle_lower.len <= haystack.len) : (i += 1) {
            var ok = true;
            for (needle_lower, 0..) |ch, j| {
                if (std.ascii.toLower(haystack[i + j]) != ch) {
                    ok = false;
                    break;
                }
            }
            if (ok) return true;
        }
        return false;
    }

    fn freeColumnNames(names: []const []const u8) void {
        for (names) |name| std.heap.smp_allocator.free(name);
        std.heap.smp_allocator.free(names);
    }

    fn writeQuotedIdent(w: *std.Io.Writer, name: []const u8) !void {
        try w.writeAll("\"");
        for (name) |ch| {
            if (ch == '"') try w.writeAll("\"\"") else try w.writeAll(&.{ch});
        }
        try w.writeAll("\"");
    }

    fn hasTableIn(self: *SqliteStore, schema: []const u8, table: []const u8) Error!bool {
        var buf: [256]u8 = undefined;
        const sql = std.mem.print(&buf, "SELECT 1 FROM {s}.sqlite_master WHERE type='table' AND name=?1 LIMIT 1", .{schema}) catch return Error.BackendError;
        const stmt = try self.prepare(sql);
        defer _ = c.sqlite3_finalize(stmt);
        try bindText(stmt, 1, table);
        const rc = c.sqlite3_step(stmt);
        if (rc == c.SQLITE_ROW) return true;
        if (rc == c.SQLITE_DONE) return false;
        return Error.BackendError;
    }

    fn tableHasColumns(self: *SqliteStore, schema: []const u8, table: []const u8, cols: []const []const u8) Error!bool {
        // NOTE: `SELECT name FROM <schema>.pragma_table_info(...)` does NOT
        // honor the schema qualifier — SQLite table-valued PRAGMAs always
        // read `main` (verified against vendored SQLite; the dotted
        // `PRAGMA <schema>.table_info` form returns no rows for attached
        // databases either). Column checks against the attached backup must
        // therefore read that schema's own sqlite_master. Columns are
        // derived from its CREATE TABLE (see tableColumnsIn).
        const have = try tableColumnsIn(self, schema, table);
        defer freeColumnNames(have);
        for (cols) |col| {
            if (!containsStr(have, col)) return false;
        }
        return true;
    }

    /// Column names of `<schema>.<table>` in declaration order, parsed from
    /// that schema's `sqlite_master.sql` (see tableHasColumns for why
    /// pragma_table_info cannot be used for attached databases). Owned by
    /// the caller. Names are taken from <table>.sql only — no request input
    /// reaches the SQL (schema/table are code-internal constants).
    fn tableColumnsIn(self: *SqliteStore, schema: []const u8, table: []const u8) Error![][]const u8 {
        var buf: [256]u8 = undefined;
        const sql = std.mem.print(&buf, "SELECT sql FROM {s}.sqlite_master WHERE type='table' AND name=?1", .{schema}) catch return Error.BackendError;
        const stmt = try self.prepare(sql);
        defer _ = c.sqlite3_finalize(stmt);
        try bindText(stmt, 1, table);
        const rc = c.sqlite3_step(stmt);
        if (rc == c.SQLITE_DONE) return &.{};
        if (rc != c.SQLITE_ROW) return Error.BackendError;
        const create_sql = colTextRaw(stmt, 0) orelse return &.{};
        return parseCreateTableColumns(create_sql);
    }

    /// First parenthesized column list of a CREATE TABLE statement: split the
    /// body on top-level commas and take each entry's leading identifier,
    /// skipping table constraints (PRIMARY KEY/FOREIGN KEY/UNIQUE/CHECK/
    /// CONSTRAINT). Quoted identifiers ("...", `...`, [...]) are unquoted.
    /// Best-effort by design: a parse miss yields fewer names, which makes
    /// the caller's column check fail closed (restore refused) rather than
    /// accept a wrongly-shaped backup.
    fn parseCreateTableColumns(create_sql: []const u8) Error![][]const u8 {
        const open_paren = std.mem.findScalar(u8, create_sql, '(') orelse return &.{};
        var depth: usize = 0;
        var close: usize = create_sql.len;
        var i: usize = open_paren;
        while (i < create_sql.len) : (i += 1) {
            switch (create_sql[i]) {
                '(' => depth += 1,
                ')' => {
                    depth -= 1;
                    if (depth == 0) {
                        close = i;
                        break;
                    }
                },
                else => {},
            }
        }
        const body = create_sql[open_paren + 1 .. close];
        var out: std.ArrayList([]const u8) = .empty;
        errdefer {
            for (out.items) |name| std.heap.smp_allocator.free(name);
            out.deinit(std.heap.smp_allocator);
        }
        var start: usize = 0;
        var d: usize = 0;
        var j: usize = 0;
        while (j <= body.len) : (j += 1) {
            if (j == body.len or (body[j] == ',' and d == 0)) {
                const entry = std.mem.trim(u8, body[start..j], " \t\r\n");
                start = j + 1;
                if (entry.len == 0) continue;
                const name = leadingIdent(entry) orelse continue;
                if (isTableConstraintKeyword(name)) continue;
                try out.append(std.heap.smp_allocator, std.heap.smp_allocator.dupe(u8, name) catch return Error.OutOfMemory);
                continue;
            }
            switch (body[j]) {
                '(' => d += 1,
                ')' => d -= 1,
                else => {},
            }
        }
        return out.toOwnedSlice(std.heap.smp_allocator) catch Error.OutOfMemory;
    }

    fn leadingIdent(entry: []const u8) ?[]const u8 {
        if (entry.len == 0) return null;
        switch (entry[0]) {
            '"', '`' => {
                const end_quote = std.mem.findScalarPos(u8, entry, 1, entry[0]) orelse return null;
                return entry[1..end_quote];
            },
            '[' => {
                const end_bracket = std.mem.findScalar(u8, entry, ']') orelse return null;
                return entry[1..end_bracket];
            },
            else => {
                var n: usize = 0;
                while (n < entry.len and (std.ascii.isAlphanumeric(entry[n]) or entry[n] == '_')) n += 1;
                if (n == 0) return null;
                return entry[0..n];
            },
        }
    }

    fn isTableConstraintKeyword(name: []const u8) bool {
        // SQLite table-constraint starters only. ("key"/"index" are not
        // SQLite constraint keywords — and `key` is a real column name in
        // namespace_store, so listing it here would drop that column.)
        const keywords = [_][]const u8{ "primary", "foreign", "unique", "check", "constraint" };
        for (keywords) |kw| {
            if (std.mem.eql(u8, name, kw)) return true;
            // Case-insensitive compare for the common upper-case spellings.
            var folded: [16]u8 = undefined;
            if (name.len == kw.len and name.len <= folded.len) {
                for (name, 0..) |ch, idx| folded[idx] = std.ascii.toLower(ch);
                if (std.mem.eql(u8, folded[0..name.len], kw)) return true;
            }
        }
        return false;
    }

    /// True when `backup.<table>` can restore into `main.<table>` by name:
    /// every live column that is NOT NULL, has no default, and is not
    /// autogenerated (INTEGER PRIMARY KEY, or a generated column the
    /// INSERT list cannot name) must exist in the backup. The live-column
    /// probe reads `main` by design (attached table-valued pragmas ignore
    /// the qualifier); backup columns come from backup's sqlite_master,
    /// so both sides still name their own schema.
    fn tableCanCopyByName(self: *SqliteStore, table: []const u8) Error!bool {
        const backup_cols = try tableColumnsIn(self, "backup", table);
        defer freeColumnNames(backup_cols);
        var buf: [256]u8 = undefined;
        // `table` is an internal literal, never user input.
        const sql = std.mem.print(&buf, "SELECT name, \"notnull\", dflt_value, type, hidden FROM pragma_table_xinfo(?)", .{}) catch return Error.BackendError;
        const stmt = try self.prepare(sql);
        defer _ = c.sqlite3_finalize(stmt);
        try bindText(stmt, 1, table);
        var rc = c.sqlite3_step(stmt);
        while (rc == c.SQLITE_ROW) : (rc = c.sqlite3_step(stmt)) {
            const name = colTextRaw(stmt, 0) orelse return Error.BackendError;
            const required = c.sqlite3_column_int64(stmt, 1) != 0 and c.sqlite3_column_type(stmt, 2) == c.SQLITE_NULL;
            // hidden: 2=virtual-generated, 3=stored-generated — an INSERT
            // column list may never name them; a copy naming one fails.
            const generated = c.sqlite3_column_int64(stmt, 4) >= 2;
            const col_type = colTextRaw(stmt, 3) orelse "";
            const ipk = std.mem.eql(u8, col_type, "INTEGER");
            if (required and !generated and !ipk and !containsStr(backup_cols, name)) return false;
            if (generated and required and !containsStr(backup_cols, name)) return false;
        }
        if (rc != c.SQLITE_DONE) return Error.BackendError;
        return true;
    }

    // --- DataStore vtable adapter -----------------------------------------

    pub fn dataStore(self: *SqliteStore) ds.DataStore {
        return .{ .ctx = self, .vtable = &vtable };
    }

    /// Exposed for cross-module tests that clone-and-clear entries
    /// (e.g. forcing the namespace fallback path in history tests).
    pub const vtable: ds.VTable = .{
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
        .getTable = vtGetTable,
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
    fn vtGetTable(ctx: *anyopaque, arena: std.mem.Allocator, table_name: []const u8, row_cap: usize) Error![]json.Value {
        return getTable(@ptrCast(@alignCast(ctx)), arena, table_name, row_cap);
    }
};

// --- Moonraker job_history table mapping ------------------------------------

/// Column order is fixed: `mapJobRow` reads by index.
const job_history_select = "SELECT job_id, user, filename, status, start_time, end_time, print_duration, total_duration, filament_used, metadata, auxiliary_data FROM job_history";
const job_history_field_count = 11;

/// `job_history.job_id` for a hex job key. A sign or a value above the
/// INTEGER range names no row.
fn jobRowId(job_key: []const u8) ?i64 {
    return std.fmt.parseUnsigned(u63, job_key, 16) catch null;
}

/// Column text duped into `arena` ("" if NULL).
fn colText(arena: std.mem.Allocator, stmt: *c.sqlite3_stmt, idx: c_int) Error![]const u8 {
    const n: usize = @intCast(c.sqlite3_column_bytes(stmt, idx));
    const t = c.sqlite3_column_text(stmt, idx) orelse return "";
    return arena.dupe(u8, t[0..n]);
}
/// Column text as a transient slice into SQLite memory (valid until next step).
fn colTextRaw(stmt: *c.sqlite3_stmt, idx: c_int) ?[]const u8 {
    const n: usize = @intCast(c.sqlite3_column_bytes(stmt, idx));
    const t = c.sqlite3_column_text(stmt, idx) orelse return null;
    return t[0..n];
}
fn colFloat(stmt: *c.sqlite3_stmt, idx: c_int) ?f64 {
    return if (c.sqlite3_column_type(stmt, idx) == c.SQLITE_NULL) null else c.sqlite3_column_double(stmt, idx);
}
/// Parse a JSON-text column into a Value, or `default` if NULL/empty/invalid.
fn colJson(arena: std.mem.Allocator, stmt: *c.sqlite3_stmt, idx: c_int, default: json.Value) Error!json.Value {
    const t = c.sqlite3_column_text(stmt, idx) orelse return default;
    const n: usize = @intCast(c.sqlite3_column_bytes(stmt, idx));
    if (n == 0) return default;
    return json_parse.parseLeaky(arena, t[0..n]) catch |err| switch (err) {
        error.OutOfMemory => Error.OutOfMemory,
        else => default,
    };
}

/// A `job_history` row mapped to phobos's `{job_id: job}` shape. `key` (the
/// 6-hex job id) is shared with the job object's `job_id` field — both borrow
/// the same arena-owned string.
const MappedJob = struct { key: []const u8, value: json.Value };

/// Map the current `job_history_select` row into a job object. A negative
/// job_id has no phobos key and maps to null.
fn mapJobRow(arena: std.mem.Allocator, stmt: *c.sqlite3_stmt) Error!?MappedJob {
    // Unsigned 6-hex like phobos's own keys; signed formatting would emit a sign.
    const jid = std.math.cast(u64, c.sqlite3_column_int64(stmt, 0)) orelse return null;
    var job: json.ObjectMap = .empty;
    try job.ensureTotalCapacity(arena, job_history_field_count);
    job.putAssumeCapacity("filename", .{ .string = try colText(arena, stmt, 2) });
    job.putAssumeCapacity("status", .{ .string = try colText(arena, stmt, 3) });
    job.putAssumeCapacity("user", .{ .string = try colText(arena, stmt, 1) });
    job.putAssumeCapacity("start_time", .{ .float = c.sqlite3_column_double(stmt, 4) });
    job.putAssumeCapacity("end_time", if (colFloat(stmt, 5)) |end| .{ .float = end } else .null);
    job.putAssumeCapacity("print_duration", .{ .float = c.sqlite3_column_double(stmt, 6) });
    job.putAssumeCapacity("total_duration", .{ .float = c.sqlite3_column_double(stmt, 7) });
    job.putAssumeCapacity("filament_used", .{ .float = c.sqlite3_column_double(stmt, 8) });
    job.putAssumeCapacity("metadata", try colJson(arena, stmt, 9, .{ .object = .empty }));
    job.putAssumeCapacity("auxiliary_data", try colJson(arena, stmt, 10, .{ .array = .init(arena) }));
    const key = try arena.print("{X:0>6}", .{jid});
    job.putAssumeCapacity("job_id", .{ .string = key });
    return .{ .key = key, .value = .{ .object = job } };
}

// ===========================================================================
// Tests
// ===========================================================================

const testing = std.testing;

test "SqliteStore links the pinned SQLite version and source revision" {
    var store = try SqliteStore.open(testing.io, ":memory:");
    defer store.deinit();
    var stmt: ?*c.sqlite3_stmt = null;
    try testing.expectEqual(c.SQLITE_OK, c.sqlite3_prepare_v2(store.db, "SELECT sqlite_version(), sqlite_source_id()", -1, &stmt, null));
    defer _ = c.sqlite3_finalize(stmt.?);
    try testing.expectEqual(c.SQLITE_ROW, c.sqlite3_step(stmt.?));
    try testing.expectEqualStrings("3.54.1", std.mem.span(c.sqlite3_column_text(stmt.?, 0).?));
    try testing.expectEqualStrings("2026-10-16 14:45:20 555e07ef33f69a0957d24d8e555b702464a131d6f1607f4c3c1e4551e8e6ca76", std.mem.span(c.sqlite3_column_text(stmt.?, 1).?));
}

test "SqliteStore.open rejects embedded NUL before creating database parents" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(root);
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = try std.mem.printSentinel(&buf, "{s}/new-parent/db\x00ignored", .{root}, 0);
    if (SqliteStore.open(testing.io, path)) |opened| {
        var store = opened;
        store.deinit();
        return error.TestUnexpectedSuccess;
    } else |err| try testing.expectEqual(Error.BackendError, err);
    try testing.expectError(error.FileNotFound, tmp.dir.access(testing.io, "new-parent", .{}));
}

test "fuzz SqliteStore.open rejects every embedded NUL position" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *testing.Smith) anyerror!void {
            var tmp = testing.tmpDir(.{});
            defer tmp.cleanup();
            const root = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
            defer testing.allocator.free(root);
            var name: [12]u8 = undefined;
            smith.bytesWithHash(&name, 0);
            for (&name) |*byte| byte.* = 'a' + byte.* % 26;
            name[smith.valueRangeAtMostWithHash(u8, 0, name.len - 1, 1)] = 0;
            var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const path = try std.mem.printSentinel(&buf, "{s}/new-parent/{s}", .{ root, name }, 0);
            try testing.expectError(Error.BackendError, SqliteStore.open(testing.io, path));
            try testing.expectError(error.FileNotFound, tmp.dir.access(testing.io, "new-parent", .{}));
        }
    }.run, .{});
}

test "SqliteStore.open creates missing database parents" {
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(root);
    var path_buf: [512]u8 = undefined;
    const path = try std.mem.printSentinel(&path_buf, "{s}/missing/database/moonraker-sql.db", .{root}, 0);
    var db = try SqliteStore.open(testing.io, path);
    defer db.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try db.insertItem(a, "test", "value", .{ .integer = 42 });
    const value = (try db.getItem(a, "test", "value")).?;
    try testing.expectEqual(@as(i64, 42), value.integer);
    var again = try SqliteStore.open(testing.io, path);
    defer again.deinit();
    try testing.expectEqual(@as(i64, 42), (try again.getItem(a, "test", "value")).?.integer);
}

test "SqliteStore reuses prepared put/delete statements across writes" {
    var db = try SqliteStore.open(testing.io, ":memory:");
    defer db.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Repeated writes/deletes exercise reset+rebind of the cached statements.
    try db.insertItem(a, "test", "k1", .{ .integer = 1 });
    try db.insertItem(a, "test", "k2", .{ .integer = 2 });
    try db.insertItem(a, "test", "k1", .{ .integer = 3 });
    try testing.expectEqual(@as(i64, 3), (try db.getItem(a, "test", "k1")).?.integer);
    try testing.expectEqual(@as(i64, 2), (try db.getItem(a, "test", "k2")).?.integer);
    _ = try db.deleteItem(a, "test", "k1");
    try testing.expectError(error.KeyNotFound, db.deleteItem(a, "test", "missing"));
    try testing.expect((try db.getItem(a, "test", "k1")) == null);
    try testing.expectEqual(@as(i64, 2), (try db.getItem(a, "test", "k2")).?.integer);
    // Compact finalizes the cached statements; writes still work after.
    _ = try db.compactDatabase(a);
    try db.insertItem(a, "test", "k3", .{ .integer = 4 });
    try testing.expectEqual(@as(i64, 4), (try db.getItem(a, "test", "k3")).?.integer);
}

test "SqliteStore.open restricts live database file to owner-only" {
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(root);
    var buf: [512]u8 = undefined;
    const path = try std.mem.printSentinel(&buf, "{s}/live.db", .{root}, 0);
    var db = try SqliteStore.open(io, path);
    defer db.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    try db.insertItem(arena.allocator(), "proof", "k", .{ .integer = 7 });
    // Live DB holds API keys/JWT seeds: owner-only regardless of umask,
    // like the backup staging file (see createBackup).
    {
        var bf = try std.Io.Dir.cwd().openFile(io, std.mem.sliceTo(path, 0), .{});
        defer bf.close(io);
        try testing.expectEqual(@as(u32, 0o600), @as(u32, @intCast((try bf.stat(io)).permissions.toMode() & 0o777)));
    }
}

test "SqliteStore.open keeps the shared-memory lock while restricting permissions" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const io = testing.io;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    var db = try SqliteStore.open(io, try std.Io.Dir.path.joinZ(a, &.{ root, "live.db" }));
    defer db.deinit();
    const st = try tmp.dir.statFile(io, "live.db-shm", .{});
    try testing.expectEqual(@as(u32, 0o600), @as(u32, @intCast(st.permissions.toMode() & 0o777)));
    // SQLite holds a read lock on byte 128 of the -shm file for as long as the
    // database is open (UNIX_SHM_DMS).
    const held = try a.print(":{d} 128 128", .{st.inode});
    // procfs reports size 0, which ends a sized read at once.
    const file = try std.Io.Dir.cwd().openFile(io, "/proc/locks", .{});
    defer file.close(io);
    var buf: [4096]u8 = undefined;
    var reader = file.readerStreaming(io, &buf);
    const locks = try reader.interface.allocRemaining(a, .limited(1 << 20));
    try testing.expect(std.mem.find(u8, locks, held) != null);
}

test "SqliteStore.open waits for a lock another connection releases" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(root);
    var path_buf: [512]u8 = undefined;
    const path = try std.mem.printSentinel(&path_buf, "{s}/live.db", .{root}, 0);
    try testing.expectEqual(c.SQLITE_OK, c.sqlite3_initialize());
    var other: ?*c.sqlite3 = null;
    defer _ = c.sqlite3_close(other);
    try testing.expectEqual(c.SQLITE_OK, c.sqlite3_open_v2(path.ptr, &other, c.SQLITE_OPEN_READWRITE | c.SQLITE_OPEN_CREATE | c.SQLITE_OPEN_FULLMUTEX, null));
    try testing.expectEqual(c.SQLITE_OK, c.sqlite3_exec(other, "CREATE TABLE t(x); BEGIN EXCLUSIVE;", null, null, null));
    const thread = try std.Thread.spawn(.{ .stack_size = 1 << 20 }, struct {
        fn release(db: ?*c.sqlite3, clock: std.Io) void {
            clock.sleep(.fromMilliseconds(200), .awake) catch {};
            _ = c.sqlite3_exec(db, "COMMIT;", null, null, null);
        }
    }.release, .{ other, io });
    defer thread.join();
    var db = try SqliteStore.open(io, path);
    defer db.deinit();
    const stmt = try db.prepare("PRAGMA journal_mode");
    defer _ = c.sqlite3_finalize(stmt);
    try testing.expectEqual(c.SQLITE_ROW, c.sqlite3_step(stmt));
    try testing.expectEqualStrings("wal", colTextRaw(stmt, 0).?);
}

test "SqliteStore.open closes the database when a late step fails" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(root);
    var path_buf: [512]u8 = undefined;
    const path = try std.mem.printSentinel(&path_buf, "{s}/live.db", .{root}, 0);
    {
        // A table under the index's name makes creating that index fail.
        var seed = try SqliteStore.open(io, path);
        defer seed.deinit();
        try seed.execSql("CREATE TABLE job_totals (provider TEXT, field TEXT); CREATE TABLE idx_job_totals_provider_field (x);");
    }
    try testing.expectError(Error.BackendError, SqliteStore.open(io, path));
    // Closing the last connection removes the write-ahead log.
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "live.db-wal", .{}));
}

test "SqliteStore backup publishes a verified durable file atomically" {
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(root);
    var src_buf: [512]u8 = undefined;
    const src_path = try std.mem.printSentinel(&src_buf, "{s}/live.db", .{root}, 0);
    var db = try SqliteStore.open(io, src_path);
    defer db.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try db.insertItem(a, "proof", "k", .{ .integer = 7 });
    var dest_buf: [512]u8 = undefined;
    const dest_path = try std.mem.printSentinel(&dest_buf, "{s}/snap.db", .{root}, 0);
    try db.backupDatabase(a, dest_path);
    // Published file exists and is a readable database with the row;
    // the staging file is gone.
    var snap = try SqliteStore.open(io, dest_path);
    defer snap.deinit();
    try testing.expectEqual(@as(i64, 7), (try snap.getItem(a, "proof", "k")).?.integer);
    var tmp_buf: [512]u8 = undefined;
    const tmp_path = try std.mem.printSentinel(&tmp_buf, "{s}/snap.db.tmp", .{root}, 0);
    try testing.expectError(error.FileNotFound, tmp.dir.access(io, std.mem.sliceTo(tmp_path, 0), .{}));
    // Secret-bearing backups publish owner-only regardless of umask.
    {
        var bf = try std.Io.Dir.cwd().openFile(io, dest_path, .{});
        defer bf.close(io);
        try testing.expectEqual(@as(u32, 0o600), @as(u32, @intCast((try bf.stat(io)).permissions.toMode() & 0o777)));
    }
    // A second backup atomically replaces the first.
    try db.insertItem(a, "proof", "k", .{ .integer = 9 });
    try db.backupDatabase(a, dest_path);
    // Reopen: the rename replaced the path beneath the first connection.
    snap.deinit();
    snap = try SqliteStore.open(io, dest_path);
    try testing.expectEqual(@as(i64, 9), (try snap.getItem(a, "proof", "k")).?.integer);
}

test "SqliteStore restore reverts migrated job_history and rejects corrupt backups" {
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(root);
    var src_buf: [512]u8 = undefined;
    const src_path = try std.mem.printSentinel(&src_buf, "{s}/live.db", .{root}, 0);
    var db = try SqliteStore.open(io, src_path);
    defer db.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try createJobHistory(&db);
    // Backup with only job 1/2 present at backup time.
    try db.execSql("DELETE FROM job_history WHERE job_id=2;");
    var dest_buf: [512]u8 = undefined;
    const dest_path = try std.mem.printSentinel(&dest_buf, "{s}/snap.db", .{root}, 0);
    try db.backupDatabase(a, dest_path);
    // Post-backup migrated job must not survive restore.
    try db.execSql("INSERT INTO job_history VALUES (2,'me','b.gcode','cancelled',300.0,350.0,40.0,50.0,10.0,NULL,'[]','default');");
    _ = try db.restoreDatabase(a, dest_path);
    try testing.expect(try db.hasTable("job_history"));
    const only_one = try db.prepare("SELECT count(*) FROM job_history");
    defer _ = c.sqlite3_finalize(only_one);
    try testing.expectEqual(c.SQLITE_ROW, c.sqlite3_step(only_one));
    // Fixture also holds job -5; the deleted job 2 must stay deleted.
    try testing.expectEqual(@as(i64, 2), c.sqlite3_column_int64(only_one, 0));
    // Corrupt backup is refused before mutation.
    var bad_buf: [512]u8 = undefined;
    const bad_path = try std.mem.printSentinel(&bad_buf, "{s}/bad.db", .{root}, 0);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = bad_path, .data = "not-a-database" });
    try testing.expectError(Error.BackendError, db.restoreDatabase(a, bad_path));
    try testing.expectEqual(c.SQLITE_ROW, blk: {
        const s2 = try db.prepare("SELECT count(*) FROM job_history");
        defer _ = c.sqlite3_finalize(s2);
        break :blk c.sqlite3_step(s2);
    });
}

test "fuzz SqliteStore.open creates bounded nested paths" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *testing.Smith) anyerror!void {
            var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
            defer threaded.deinit();
            const io = threaded.io();
            var tmp = testing.tmpDir(.{});
            defer tmp.cleanup();
            const root = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
            defer testing.allocator.free(root);
            var name: [12]u8 = undefined;
            smith.bytesWithHash(&name, 0);
            for (&name) |*ch| ch.* = 'a' + ch.* % 26;
            var path_buf: [512]u8 = undefined;
            const path = try std.mem.printSentinel(&path_buf, "{s}/{s}/database/db.sqlite", .{ root, name }, 0);
            var db = try SqliteStore.open(testing.io, path);
            defer db.deinit();
            var file = try std.Io.Dir.cwd().openFile(io, path, .{});
            file.close(io);
        }
    }.run, .{});
}

test "SqliteStore.getTable: namespace_store decodes, unknown table refused" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var db = try SqliteStore.open(testing.io, ":memory:");
    defer db.deinit();
    try testing.expectError(Error.TableNotFound, db.getTable(a, "nope", 0));
    try db.insertItem(a, "test", "k1", .{ .integer = 42 });
    try db.insertItem(a, "test", "k2", .{ .string = "hi" });
    const rows = try db.getTable(a, "namespace_store", 0);
    try testing.expectEqual(@as(usize, 2), rows.len);
    var seen_k1 = false;
    for (rows) |row| {
        const key = row.object.get("key").?.string;
        if (std.mem.eql(u8, key, "k1")) {
            seen_k1 = true;
            try testing.expectEqualStrings("test", row.object.get("namespace").?.string);
            try testing.expectEqual(@as(i64, 42), row.object.get("value").?.integer);
        }
    }
    try testing.expect(seen_k1);
}

test "SqliteStore.getTable: namespace_store never returns credential rows" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var db = try SqliteStore.open(testing.io, ":memory:");
    defer db.deinit();
    try db.insertItem(a, "authorized_users", "user", .{ .string = "private" });
    try db.insertItem(a, "myns", "k1", .{ .integer = 42 });
    const rows = try db.getTable(a, "namespace_store", 0);
    try testing.expectEqual(@as(usize, 1), rows.len);
    try testing.expectEqualStrings("myns", rows[0].object.get("namespace").?.string);
}

test "SqliteStore.getTable: row cap refuses oversized dumps on every backend" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var db = try SqliteStore.open(testing.io, ":memory:");
    defer db.deinit();
    try db.insertItem(a, "test", "k1", .{ .integer = 42 });
    try db.insertItem(a, "test", "k2", .{ .string = "hi" });
    try testing.expectEqual(@as(usize, 2), (try db.getTable(a, "namespace_store", 2)).len);
    try testing.expectError(Error.BackendError, db.getTable(a, "namespace_store", 1));
    const store = db.dataStore();
    try testing.expectError(Error.BackendError, store.getTable(a, "namespace_store", 1));
    try testing.expectEqual(@as(usize, 2), (try store.getTable(a, "namespace_store", 2)).len);
}

test "fuzz SqliteStore.getTable: arbitrary table names never crash" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *testing.Smith) anyerror!void {
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            var db = try SqliteStore.open(testing.io, ":memory:");
            defer db.deinit();
            var name: [24]u8 = undefined;
            smith.bytesWithHash(&name, 0);
            for (&name) |*ch| ch.* = 'a' + ch.* % 26;
            name[smith.valueRangeAtMostWithHash(u8, 0, name.len - 1, 1)] = 34;
            const rows = db.getTable(a, &name, 0) catch |err| {
                try testing.expectEqual(Error.TableNotFound, err);
                return;
            };
            _ = rows;
        }
    }.run, .{});
}

test "SqliteStore: record encode/decode round-trips every type" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cases = [_]json.Value{
        .null,
        .{ .bool = true },
        .{ .bool = false },
        .{ .integer = -9223372036854775808 },
        .{ .integer = 42 },
        .{ .float = 3.14159 },
        .{ .string = "hello world" },
    };
    for (cases) |v| {
        const enc = try SqliteStore.encodeRecord(a, v);
        const dec = try SqliteStore.decodeRecord(a, enc);
        try testing.expect(@as(std.meta.Tag(json.Value), dec) == @as(std.meta.Tag(json.Value), v));
    }
    // Known Moonraker encodings.
    try testing.expectEqualSlices(u8, &[_]u8{0}, try SqliteStore.encodeRecord(a, .null));
    try testing.expectEqual(@as(u8, 'q'), (try SqliteStore.encodeRecord(a, .{ .integer = 1 }))[0]);
    try testing.expectEqual(@as(u8, 's'), (try SqliteStore.encodeRecord(a, .{ .string = "x" }))[0]);
    // Moonraker decode_record raises on an unknown format byte.
    try testing.expectError(Error.BackendError, SqliteStore.decodeRecord(a, "zzz"));
}

test "SqliteStore: binding errors propagate before executing a query" {
    var s = try SqliteStore.open(testing.io, ":memory:");
    defer s.deinit();
    const stmt = try s.prepare("SELECT ?1");
    defer _ = c.sqlite3_finalize(stmt);
    try testing.expectError(Error.BackendError, SqliteStore.bindText(stmt, 2, "outside parameter range"));
    try SqliteStore.bindText(stmt, 1, "value");
    try testing.expectEqual(c.SQLITE_ROW, c.sqlite3_step(stmt));
    try testing.expectEqualStrings("value", colTextRaw(stmt, 0).?);
}

test "SqliteStore: malformed scalar records are backend errors" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const bad = [_][]const u8{
        "", "?", "?\x00\x01", "q", "d", "q\x00\x00\x00\x00\x00\x00\x00\x00\x00", "d\x00\x00\x00\x00\x00\x00\x00\x00\x00", "s\xff",
    };
    for (bad) |bytes| try testing.expectError(Error.BackendError, SqliteStore.decodeRecord(a, bytes));
    try testing.expectEqualStrings("", (try SqliteStore.decodeRecord(a, "s")).string);
    try testing.expectEqualStrings("é", (try SqliteStore.decodeRecord(a, "sé")).string);
}

test "fuzz SqliteStore: scalar encoding round-trips values" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *testing.Smith) anyerror!void {
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            var bytes: [32]u8 = undefined;
            smith.bytesWithHash(&bytes, 0);
            const integer = std.mem.readInt(i64, bytes[0..8], .little);
            const floating: f64 = @floatFromInt(integer);
            var text: [32]u8 = undefined;
            for (&text, bytes) |*out, byte| out.* = 'a' + byte % 26;
            const cases = [_]json.Value{ .null, .{ .bool = bytes[0] & 1 != 0 }, .{ .integer = integer }, .{ .float = floating }, .{ .string = &text } };
            for (cases) |value| {
                const decoded = try SqliteStore.decodeRecord(a, try SqliteStore.encodeRecord(a, value));
                try testing.expectEqualDeep(value, decoded);
            }
        }
    }.run, .{});
}

/// Moonraker's `job_history` schema with rows 1, 2 and a foreign negative id.
fn createJobHistory(s: *SqliteStore) !void {
    try s.execSql(
        \\CREATE TABLE job_history (job_id INTEGER PRIMARY KEY ASC, user TEXT NOT NULL,
        \\ filename TEXT, status TEXT NOT NULL, start_time REAL NOT NULL, end_time REAL,
        \\ print_duration REAL NOT NULL, total_duration REAL NOT NULL, filament_used REAL NOT NULL,
        \\ metadata pyjson, auxiliary_data pyjson NOT NULL, instance_id TEXT NOT NULL);
        \\INSERT INTO job_history VALUES
        \\ (1,'me','a.gcode','completed',100.0,200.0,90.0,100.0,42.5,'{"layers":3}','[]','default'),
        \\ (2,'me','b.gcode','cancelled',300.0,350.0,40.0,50.0,10.0,NULL,'[]','default'),
        \\ (-5,'me','c.gcode','completed',1.0,2.0,1.0,1.0,0.0,NULL,'[]','default');
    );
}

test "SqliteStore restore copies job_history by column name within the live schema" {
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(root);
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // Live schema: current Moonraker job_history, columns in this order.
    // This happy-path fixture keeps the backup sequence identical and
    // checks user/filename do not swap; restoreDatabase refuses a backup
    // only when it lacks a read-path or required NOT NULL column, and
    // the by-name copy (see the reordered-columns test below) keeps
    // reordered columns from swapping values.
    var live_buf: [512]u8 = undefined;
    const live_path = try std.mem.printSentinel(&live_buf, "{s}/live.db", .{root}, 0);
    var live = try SqliteStore.open(io, live_path);
    defer live.deinit();
    try live.execSql(
        \\CREATE TABLE job_history (job_id INTEGER PRIMARY KEY ASC, user TEXT NOT NULL,
        \\ filename TEXT, status TEXT NOT NULL, start_time REAL NOT NULL, end_time REAL,
        \\ print_duration REAL NOT NULL, total_duration REAL NOT NULL, filament_used REAL NOT NULL,
        \\ metadata pyjson, auxiliary_data pyjson NOT NULL, instance_id TEXT NOT NULL DEFAULT 'default');
    );

    // Backup schema: same job_history columns in the same order.
    var bak_buf: [512]u8 = undefined;
    const bak_path = try std.mem.printSentinel(&bak_buf, "{s}/old.db", .{root}, 0);
    var old = try SqliteStore.open(io, bak_path);
    try old.execSql(
        \\CREATE TABLE job_history (job_id INTEGER PRIMARY KEY ASC, user TEXT NOT NULL,
        \\ filename TEXT, status TEXT NOT NULL, start_time REAL NOT NULL, end_time REAL,
        \\ print_duration REAL NOT NULL, total_duration REAL NOT NULL, filament_used REAL NOT NULL,
        \\ metadata pyjson, auxiliary_data pyjson NOT NULL, instance_id TEXT NOT NULL);
        \\INSERT INTO job_history VALUES
        \\ (7,'alice','old.gcode','completed',10.0,20.0,5.0,10.0,1.5,NULL,'[]','default');
    );
    old.deinit();

    _ = try live.restoreDatabase(a, bak_path);
    const stmt = try live.prepare("SELECT job_id, user, filename, instance_id FROM job_history");
    defer _ = c.sqlite3_finalize(stmt);
    try testing.expectEqual(c.SQLITE_ROW, c.sqlite3_step(stmt));
    try testing.expectEqual(@as(i64, 7), c.sqlite3_column_int64(stmt, 0));
    try testing.expectEqualStrings("alice", colTextRaw(stmt, 1).?);
    try testing.expectEqualStrings("old.gcode", colTextRaw(stmt, 2).?);
    try testing.expectEqualStrings("default", colTextRaw(stmt, 3).?);
    try testing.expectEqual(c.SQLITE_DONE, c.sqlite3_step(stmt));

    // A drifted backup missing instance_id (live NOT NULL but with the
    // 'default' default above, so tableCanCopyByName permits it) plus an
    // extra future_col restores by name: future_col drops, instance_id
    // takes its default, and user/filename land in their own columns.
    // Backups missing a read-path or no-default NOT NULL column are
    // refused instead — see the missing-columns tests below.
    {
        var drift_buf: [512]u8 = undefined;
        const drift_path = try std.mem.printSentinel(&drift_buf, "{s}/drift.db", .{root}, 0);
        var drift = try SqliteStore.open(io, drift_path);
        try drift.execSql(
            \\CREATE TABLE job_history (job_id INTEGER PRIMARY KEY ASC, user TEXT NOT NULL,
            \\ filename TEXT, status TEXT NOT NULL, start_time REAL NOT NULL, end_time REAL,
            \\ print_duration REAL NOT NULL, total_duration REAL NOT NULL, filament_used REAL NOT NULL,
            \\ metadata pyjson, auxiliary_data pyjson NOT NULL);
            \\INSERT INTO job_history VALUES
            \\ (8,'mallory','evil.gcode','completed',10.0,20.0,5.0,10.0,1.5,NULL,'[]');
        );
        drift.deinit();
        _ = try live.restoreDatabase(a, drift_path);
    }
    const kept = try live.prepare("SELECT job_id, user, filename, instance_id FROM job_history");
    defer _ = c.sqlite3_finalize(kept);
    try testing.expectEqual(c.SQLITE_ROW, c.sqlite3_step(kept));
    try testing.expectEqual(@as(i64, 8), c.sqlite3_column_int64(kept, 0));
    try testing.expectEqualStrings("mallory", colTextRaw(kept, 1).?);
    try testing.expectEqualStrings("evil.gcode", colTextRaw(kept, 2).?);
    try testing.expectEqualStrings("default", colTextRaw(kept, 3).?);
    try testing.expectEqual(c.SQLITE_DONE, c.sqlite3_step(kept));
}

test "SqliteStore legacy history rows reserve their known fields" {
    var s = try SqliteStore.open(testing.io, ":memory:");
    defer s.deinit();
    try createJobHistory(&s);
    try s.execSql(
        \\DELETE FROM job_history;
        \\WITH RECURSIVE ids(id) AS (SELECT 1 UNION ALL SELECT id+1 FROM ids WHERE id<200)
        \\INSERT INTO job_history SELECT id,'me','fixture.gcode','completed',100.0,NULL,
        \\ 90.0,100.0,42.5,'{"payload":"kept"}','[]','default' FROM ids;
    );
    var tracked = testing.FailingAllocator.init(testing.allocator, .{});
    var response = std.heap.ArenaAllocator.init(tracked.allocator());
    defer response.deinit();
    const page = (try s.getHistoryPage(response.allocator(), .{ .limit = 0, .start = 0, .ascending = false })).?;
    try testing.expectEqual(@as(usize, 200), page.len);
    for (page, 0..) |job, index| {
        var key: [16]u8 = undefined;
        try testing.expectEqualStrings(try std.mem.print(&key, "{X:0>6}", .{200 - index}), job.key);
        try testing.expectEqual(@as(usize, 11), job.val.object.count());
        try testing.expectEqualStrings("fixture.gcode", job.val.object.get("filename").?.string);
        try testing.expectEqualStrings("kept", job.val.object.get("metadata").?.object.get("payload").?.string);
        try testing.expect(job.val.object.get("end_time").? == .null);
    }
    const retained = tracked.allocated_bytes - tracked.freed_bytes;
    try testing.expect(retained < 768 * 1024);
}

test "SqliteStore history page key indexes retain scalar IDs" {
    var s = try SqliteStore.open(testing.io, ":memory:");
    defer s.deinit();
    var seed = std.heap.ArenaAllocator.init(testing.allocator);
    defer seed.deinit();
    const a = seed.allocator();
    for (1..1025) |id| {
        var buf: [16]u8 = undefined;
        try s.insertItem(a, "history", try std.mem.print(&buf, "{X:0>6}", .{id}), .{ .object = .empty });
    }
    for ([_][]const u8{ "000000", "7FFFFFFFFFFFFFFF", "8000000000000000", "FFFFFFFFFFFFFFFF" }) |key|
        try s.insertItem(a, "history", key, .{ .object = .empty });
    var tracked = testing.FailingAllocator.init(testing.allocator, .{});
    var response = std.heap.ArenaAllocator.init(tracked.allocator());
    defer response.deinit();
    const page = (try s.getHistoryPage(response.allocator(), .{ .limit = 20, .start = 0, .ascending = false })).?;
    try testing.expectEqual(@as(usize, 20), page.len);
    try testing.expectEqualStrings("FFFFFFFFFFFFFFFF", page[0].key);
    try testing.expectEqualStrings("8000000000000000", page[1].key);
    try testing.expectEqualStrings("7FFFFFFFFFFFFFFF", page[2].key);
    try testing.expectEqualStrings("0003F0", page[19].key);
    const retained = tracked.allocated_bytes - tracked.freed_bytes;
    try testing.expect(retained < 64 * 1024);
    const first = (try s.getHistoryPage(a, .{ .limit = 1, .start = 0, .ascending = true })).?;
    try testing.expectEqualStrings("000000", first[0].key);
}

test "SqliteStore history overrides preserve full-width legacy IDs" {
    var s = try SqliteStore.open(testing.io, ":memory:");
    defer s.deinit();
    try createJobHistory(&s);
    try s.execSql(
        \\INSERT INTO job_history VALUES
        \\ (2147483648,'me','wide.gcode','completed',100.0,NULL,0.0,0.0,0.0,'{}','[]','default'),
        \\ (4294967296,'me','shadow.gcode','completed',100.0,NULL,0.0,0.0,0.0,'{}','[]','default'),
        \\ (9223372036854775807,'me','shadow.gcode','completed',100.0,NULL,0.0,0.0,0.0,'{}','[]','default');
    );
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const job = try json.parseFromSliceLeaky(json.Value, a, "{\"filename\":\"override.gcode\"}", .{});
    for ([_][]const u8{ "100000000", "7FFFFFFFFFFFFFFF" }) |key|
        try s.insertItem(a, "history", key, job);
    const page = (try s.getHistoryPage(a, .{ .limit = 0, .start = 0, .ascending = false })).?;
    try testing.expectEqual(@as(usize, 5), page.len);
    for (page, [_][]const u8{ "7FFFFFFFFFFFFFFF", "100000000", "80000000", "000002", "000001" }) |row, key|
        try testing.expectEqualStrings(key, row.key);
    for (page[0..2]) |row|
        try testing.expectEqualStrings("override.gcode", row.val.object.get("filename").?.string);
    try testing.expectEqualStrings("wide.gcode", page[2].val.object.get("filename").?.string);
}

test "SqliteStore history pages own interleaved table and KV rows" {
    var s = try SqliteStore.open(testing.io, ":memory:");
    defer s.deinit();
    try createJobHistory(&s);
    try s.execSql(
        \\UPDATE job_history SET metadata='{"payload":"second"}' WHERE job_id=2;
        \\INSERT INTO job_history VALUES
        \\ (3,'me','shadow.gcode','completed',400.0,NULL,0.0,0.0,0.0,'{}','[]','default'),
        \\ (4,'me','fourth.gcode','completed',500.0,NULL,0.0,0.0,0.0,'{"payload":"fourth"}','[]','default');
    );
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const stored = try json.parseFromSliceLeaky(json.Value, a, "{\"filename\":\"kv.gcode\",\"metadata\":{\"payload\":\"kv\"}}", .{});
    try s.insertItem(a, "history", "000001", stored);
    try s.insertItem(a, "history", "000003", stored);
    const page = (try s.getHistoryPage(a, .{ .limit = 4, .start = 0, .ascending = true })).?;
    try testing.expectEqual(@as(usize, 4), page.len);
    try s.execSql("UPDATE job_history SET filename='replaced',metadata='{}'; DELETE FROM namespace_store WHERE namespace='history';");
    for (page, [_][]const u8{ "000001", "000002", "000003", "000004" }, [_][]const u8{ "kv", "second", "kv", "fourth" }) |job, key, payload| {
        try testing.expectEqualStrings(key, job.key);
        try testing.expectEqualStrings(payload, job.val.object.get("metadata").?.object.get("payload").?.string);
    }
    try testing.expectEqualStrings("fourth.gcode", page[3].val.object.get("filename").?.string);
    try testing.expect(page[3].val.object.get("end_time").? == .null);
}

test "SqliteStore history pages release every partial request allocation" {
    var s = try SqliteStore.open(testing.io, ":memory:");
    defer s.deinit();
    try createJobHistory(&s);
    for (0..2) |phase| {
        if (phase == 1) try s.execSql("INSERT INTO namespace_store VALUES ('history','000003',x'7b226d65746164617461223a7b226c6179657273223a32307d7d');");
        var no_resize = testing.FailingAllocator.init(testing.allocator, .{ .resize_fail_index = 0 });
        try testing.checkAllAllocationFailures(no_resize.allocator(), struct {
            fn run(alloc: std.mem.Allocator, store: *SqliteStore) !void {
                var arena = std.heap.ArenaAllocator.init(alloc);
                defer arena.deinit();
                const page = (try store.dataStore().getHistoryPage(arena.allocator(), .{ .limit = 2, .start = 0, .ascending = true })).?;
                try testing.expectEqual(@as(usize, 2), page.len);
                try testing.expectEqualStrings("000001", page[0].key);
                try testing.expectEqualStrings("000002", page[1].key);
            }
        }.run, .{&s});
    }
}

test "SqliteStore JSON reads own their bytes without a retained encoded copy" {
    var s = try SqliteStore.open(testing.io, ":memory:");
    defer s.deinit();
    var seed = std.heap.ArenaAllocator.init(testing.allocator);
    defer seed.deinit();
    const a = seed.allocator();
    var payload: [64 * 1024]u8 = undefined;
    @memset(&payload, 'x');
    var record: json.ObjectMap = .empty;
    try record.put(a, "payload", .{ .string = &payload });
    try s.insertItem(a, "test", "large", .{ .object = record });
    var tracked = testing.FailingAllocator.init(testing.allocator, .{});
    var request = std.heap.ArenaAllocator.init(tracked.allocator());
    defer request.deinit();
    const result = (try s.getItem(request.allocator(), "test", "large")).?;
    try s.insertItem(a, "test", "large", .{ .string = "replacement" });
    try testing.expectEqualStrings(&payload, result.object.get("payload").?.string);
    const retained = tracked.allocated_bytes - tracked.freed_bytes;
    try testing.expect(retained < 3 * payload.len);
}

test "SqliteStore: migrated job_history stays visible beside new KV jobs" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var s = try SqliteStore.open(testing.io, ":memory:");
    defer s.deinit();
    try createJobHistory(&s);

    // A job id above the INTEGER range or a negative row id names no job.
    try testing.expect((try s.getItem(a, "history", "FFFFFFFFFFFFFFFF")) == null);
    try testing.expectEqual(@as(usize, 2), (try s.getNamespace(a, "history")).object.count());

    // The first new phobos job must not hide the migrated rows; KV wins on a
    // shared id.
    try s.insertItem(a, "history", "000003", .{ .string = "new" });
    try s.insertItem(a, "history", "000001", .{ .string = "kv" });
    const merged = (try s.getNamespace(a, "history")).object;
    try testing.expectEqual(@as(usize, 3), merged.count());
    try testing.expectEqualStrings("kv", merged.get("000001").?.string);
    try testing.expectEqualStrings("b.gcode", merged.get("000002").?.object.get("filename").?.string);

    // Deleting a table-only job removes the row; deleting a shadowed job
    // removes both copies.
    const removed = try s.deleteItem(a, "history", "000002");
    try testing.expectEqualStrings("b.gcode", removed.object.get("filename").?.string);
    try testing.expectEqualStrings("kv", (try s.deleteItem(a, "history", "000001")).string);
    try testing.expect((try s.getItem(a, "history", "000001")) == null);
    try testing.expectError(Error.KeyNotFound, s.deleteItem(a, "history", "000002"));
    try testing.expectEqual(@as(usize, 1), (try s.getNamespace(a, "history")).object.count());
}

test "SqliteStore: a KV job hides only the table row with the same id" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var s = try SqliteStore.open(testing.io, ":memory:");
    defer s.deinit();
    try createJobHistory(&s);
    // KV key 0x100000 spells the decimal id of an unrelated table row.
    try s.execSql("UPDATE job_history SET job_id=100000 WHERE job_id=2;");
    try s.insertItem(a, "history", "100000", .{ .object = .empty });
    const jobs = (try s.getNamespace(a, "history")).object;
    try testing.expectEqual(@as(usize, 3), jobs.count());
    try testing.expectEqualStrings("b.gcode", jobs.get("0186A0").?.object.get("filename").?.string);
}

test "SqliteStore: deleteAllHistoryJobs clears KV and migrated rows in one call" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var s = try SqliteStore.open(testing.io, ":memory:");
    defer s.deinit();
    try createJobHistory(&s);
    try s.insertItem(a, "history", "000003", .{ .string = "new" });
    try s.insertItem(a, "history", "000001", .{ .string = "kv" });
    try s.insertItem(a, "other", "000009", .{ .integer = 9 });
    try s.dataStore().deleteAllHistoryJobs(a);
    try testing.expectEqual(@as(usize, 0), (try s.getNamespace(a, "history")).object.count());
    try testing.expect((try s.dataStore().getHistoryMaxJobId(a)).? == 0);
    // Other namespaces and tables are untouched; totals still read back.
    try testing.expectEqual(@as(i64, 9), (try s.getItem(a, "other", "000009")).?.integer);
    _ = try s.getNamespace(a, "history_totals");
}

test "SqliteStore: deleteAllHistoryJobs keeps migrated totals" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var s = try SqliteStore.open(testing.io, ":memory:");
    defer s.deinit();
    try createJobHistory(&s);
    try s.execSql(
        \\CREATE TABLE job_totals (provider TEXT NOT NULL, field TEXT NOT NULL, maximum REAL,
        \\ total REAL, instance_id TEXT NOT NULL, PRIMARY KEY (provider, field, instance_id));
        \\INSERT INTO job_totals VALUES
        \\ ('history','total_jobs',NULL,9,'default'),
        \\ ('history','total_time',NULL,10,'default'),
        \\ ('other','reading',NULL,99,'default');
    );
    try s.dataStore().deleteAllHistoryJobs(a);
    try testing.expectEqual(@as(usize, 0), (try s.getNamespace(a, "history")).object.count());
    // Moonraker clears totals only through reset_totals.
    const totals = (try s.getItem(a, "history_totals", "totals")).?.object;
    try testing.expectEqual(@as(f64, 9), totals.get("total_jobs").?.float);
    try testing.expectEqual(@as(f64, 10), totals.get("total_time").?.float);
}

test "SqliteStore: deleteAllHistoryJobs on a fresh db without job_history succeeds" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var s = try SqliteStore.open(testing.io, ":memory:");
    defer s.deinit();
    try s.insertItem(a, "history", "000001", .{ .integer = 1 });
    try s.deleteAllHistoryJobs(a);
    try testing.expectEqual(@as(usize, 0), (try s.getNamespace(a, "history")).object.count());
}

test "SqliteStore: dotted mutations preserve migrated job records" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for (0..3) |operation| {
        var s = try SqliteStore.open(testing.io, ":memory:");
        defer s.deinit();
        try createJobHistory(&s);
        switch (operation) {
            0 => try s.insertItem(a, "history", "000001.metadata.layers", .{ .integer = 8 }),
            1 => try s.updateItem(a, "history", "000001.metadata.layers", .{ .integer = 8 }),
            2 => try testing.expectEqual(@as(i64, 3), (try s.deleteItem(a, "history", "000001.metadata.layers")).integer),
            else => unreachable,
        }
        try testing.expectEqualStrings("a.gcode", (try s.getItem(a, "history", "000001.filename")).?.string);
        const layers = try s.getItem(a, "history", "000001.metadata.layers");
        if (operation == 2) try testing.expect(layers == null) else try testing.expectEqual(@as(i64, 8), layers.?.integer);
        try testing.expectEqual(@as(usize, 2), (try s.getNamespace(a, "history")).object.count());
    }
}

test "SqliteStore: deleting the last shadow field cannot restore its migrated row" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var s = try SqliteStore.open(testing.io, ":memory:");
    defer s.deinit();
    try createJobHistory(&s);
    var shadow: json.ObjectMap = .empty;
    try shadow.put(a, "only", .{ .integer = 7 });
    try s.insertItem(a, "history", "000001", .{ .object = shadow });
    try s.execSql("CREATE TRIGGER prevent_delete BEFORE DELETE ON namespace_store BEGIN SELECT RAISE(ABORT,'record unavailable'); END;");
    try testing.expectError(Error.BackendError, s.deleteItem(a, "history", "000001.only"));
    try testing.expectEqual(@as(i64, 7), (try s.getItem(a, "history", "000001.only")).?.integer);
    try testing.expect((try s.historyJobFromTable(a, "000001")) != null);
    try s.execSql("DROP TRIGGER prevent_delete");
    _ = try s.deleteItem(a, "history", "000001.only");
    try testing.expect((try s.getItem(a, "history", "000001")) == null);
    try testing.expect((try s.historyJobFromTable(a, "000001")) == null);
}

test "SqliteStore: PK-less job_totals gains provider index on open" {
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(root);
    var path_buf: [512]u8 = undefined;
    const path = try std.mem.printSentinel(&path_buf, "{s}/db.sqlite", .{root}, 0);
    {
        var legacy = try SqliteStore.open(io, path);
        try legacy.execSql(
            \\CREATE TABLE job_totals (provider TEXT, field TEXT, maximum REAL, total REAL);
            \\INSERT INTO job_totals VALUES ('history','total_jobs',NULL,9), ('history','total_jobs',NULL,9), ('other','reading',NULL,99);
        );
        legacy.deinit();
    }
    var s = try SqliteStore.open(io, path);
    defer s.deinit();
    {
        const stmt = try s.prepare("SELECT 1 FROM sqlite_schema WHERE type='index' AND name='idx_job_totals_provider_field'");
        defer _ = c.sqlite3_finalize(stmt);
        try testing.expectEqual(c.SQLITE_ROW, c.sqlite3_step(stmt));
    }
    {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const totals = try s.totalsFromTable(a);
        try testing.expectEqual(@as(f64, 9), totals.object.get("totals").?.object.get("total_jobs").?.float);
    }
    // The index is already there on the next open.
    var again = try SqliteStore.open(io, path);
    defer again.deinit();
}

test "SqliteStore: open adds the history-order index to a plain namespace_store" {
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(root);
    var path_buf: [512]u8 = undefined;
    const path = try std.mem.printSentinel(&path_buf, "{s}/db.sqlite", .{root}, 0);
    {
        var legacy = try SqliteStore.open(io, path);
        try legacy.execSql("DROP INDEX IF EXISTS idx_namespace_store_ns_lenkey;");
        legacy.deinit();
    }
    var s = try SqliteStore.open(io, path);
    defer s.deinit();
    {
        const stmt = try s.prepare("SELECT sql FROM sqlite_schema WHERE type='index' AND name='idx_namespace_store_ns_lenkey'");
        defer _ = c.sqlite3_finalize(stmt);
        try testing.expectEqual(c.SQLITE_ROW, c.sqlite3_step(stmt));
        const sql = colTextRaw(stmt, 0) orelse return error.TestUnexpectedResult;
        try testing.expect(std.mem.find(u8, sql, "length(key)") != null);
    }
    // Reopen stays idempotent (IF NOT EXISTS): no duplicate-index error.
    s.deinit();
    var s2 = try SqliteStore.open(io, path);
    defer s2.deinit();
}

test "SqliteStore: concurrent dotted write does not lose a committed update" {
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(root);
    var path_buf: [512]u8 = undefined;
    const path = try std.mem.printSentinel(&path_buf, "{s}/db.sqlite", .{root}, 0);
    var conn1 = try SqliteStore.open(io, path);
    defer conn1.deinit();
    var conn2 = try SqliteStore.open(io, path);
    defer conn2.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try conn1.insertItem(a, "test", "rec", .{ .object = .empty });
    try conn1.insertItem(a, "test", "rec.x", .{ .integer = 1 });
    try conn2.execSql("BEGIN IMMEDIATE;");
    try conn2.execSql("UPDATE namespace_store SET value=x'7b2278223a312c2279223a327d' WHERE namespace='test' AND key='rec';");
    const Worker = struct {
        store: *SqliteStore,
        alloc: std.mem.Allocator,
        io: std.Io,
        done: std.Io.Event = .unset,
        result: Error!void = {},
        fn run(w: *@This()) void {
            w.result = w.store.insertItem(w.alloc, "test", "rec.z", .{ .integer = 3 });
            w.done.set(w.io);
        }
    };
    var worker: Worker = .{ .store = &conn1, .alloc = a, .io = io };
    const th = try std.Thread.spawn(.{ .stack_size = 1 << 20 }, Worker.run, .{&worker});
    // Far below the busy timeout, after which the write would fail.
    const early = worker.done.waitTimeout(io, .{ .duration = .{ .raw = .fromMilliseconds(50), .clock = .awake } });
    const committed = conn2.execSql("COMMIT;");
    th.join();
    try testing.expectError(error.Timeout, early);
    try committed;
    try worker.result;
    const rec = (try conn1.getItem(a, "test", "rec")).?.object;
    try testing.expectEqual(@as(i64, 1), rec.get("x").?.integer);
    try testing.expectEqual(@as(i64, 2), rec.get("y").?.integer);
    try testing.expectEqual(@as(i64, 3), rec.get("z").?.integer);
}

test "SqliteStore: migrated totals stay visible and mutations preserve other fields" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var s = try SqliteStore.open(testing.io, ":memory:");
    defer s.deinit();
    try s.execSql(
        \\CREATE TABLE job_totals (provider TEXT, field TEXT, maximum REAL, total REAL);
        \\INSERT INTO job_totals VALUES ('history','total_jobs',NULL,9), ('history','total_time',NULL,10), ('other','reading',NULL,99);
    );
    try s.insertItem(a, "history_totals", "note", .{ .string = "keep" });
    const all = (try s.getNamespace(a, "history_totals")).object;
    try testing.expectEqual(@as(usize, 3), all.count());
    try testing.expectEqualStrings("reading", all.get("aux_totals").?.array.items[0].object.get("field").?.string);
    try testing.expectEqual(@as(f64, 10), all.get("totals").?.object.get("total_time").?.float);
    try s.insertItem(a, "history_totals", "totals.total_jobs", .{ .integer = 11 });
    try s.updateItem(a, "history_totals", "totals.total_time", .{ .integer = 20 });
    _ = try s.deleteItem(a, "history_totals", "totals.total_jobs");
    try testing.expect((try s.getItem(a, "history_totals", "totals.total_jobs")) == null);
    try testing.expectEqual(@as(i64, 20), (try s.getItem(a, "history_totals", "totals.total_time")).?.integer);
    try s.execSql("CREATE TRIGGER prevent_delete BEFORE DELETE ON namespace_store BEGIN SELECT RAISE(ABORT,'record unavailable'); END;");
    try testing.expectError(Error.BackendError, s.deleteItem(a, "history_totals", "totals.total_time"));
    try testing.expectEqual(@as(f64, 10), (try s.totalsFromTable(a)).object.get("totals").?.object.get("total_time").?.float);
    try s.execSql("DROP TRIGGER prevent_delete");
    _ = try s.deleteItem(a, "history_totals", "totals.total_time");
    try testing.expect((try s.getItem(a, "history_totals", "totals")) == null);
    const remaining = (try s.getNamespace(a, "history_totals")).object;
    try testing.expect(remaining.get("totals") == null);
    try testing.expectEqualStrings("keep", remaining.get("note").?.string);
    const stmt = try s.prepare("SELECT total FROM job_totals WHERE provider='other'");
    defer _ = c.sqlite3_finalize(stmt);
    try testing.expectEqual(c.SQLITE_ROW, c.sqlite3_step(stmt));
    try testing.expectEqual(@as(f64, 99), c.sqlite3_column_double(stmt, 0));
}

test "fuzz SqliteStore: migrated dotted mutations retain unrelated job fields" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *testing.Smith) anyerror!void {
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            var s = try SqliteStore.open(testing.io, ":memory:");
            defer s.deinit();
            try createJobHistory(&s);
            var bytes: [8]u8 = undefined;
            smith.bytesWithHash(&bytes, 0);
            const number = std.mem.readInt(i64, &bytes, .little);
            const operation = bytes[0] % 3;
            switch (operation) {
                0 => try s.insertItem(a, "history", "000001.metadata.layers", .{ .integer = number }),
                1 => try s.updateItem(a, "history", "000001.metadata.layers", .{ .integer = number }),
                2 => _ = try s.deleteItem(a, "history", "000001.metadata.layers"),
                else => unreachable,
            }
            try testing.expectEqualStrings("a.gcode", (try s.getItem(a, "history", "000001.filename")).?.string);
            const layers = try s.getItem(a, "history", "000001.metadata.layers");
            if (operation == 2) try testing.expect(layers == null) else try testing.expectEqual(number, layers.?.integer);
        }
    }.run, .{});
}

test "SqliteStore: an unreadable job_history table is an error, not an empty history" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var s = try SqliteStore.open(testing.io, ":memory:");
    defer s.deinit();
    try testing.expectEqual(@as(usize, 0), (try s.getNamespace(a, "history")).object.count());
    try s.execSql("CREATE TABLE job_history (unrelated TEXT);");
    try testing.expectError(Error.BackendError, s.getNamespace(a, "history"));
    try testing.expectError(Error.BackendError, s.getItem(a, "history", "000001"));
}

test "SqliteStore: failed history deletion rolls back both persisted copies" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var s = try SqliteStore.open(testing.io, ":memory:");
    defer s.deinit();
    try createJobHistory(&s);
    try s.insertItem(a, "history", "000001", .{ .string = "shadow" });
    try s.execSql("CREATE TRIGGER prevent_delete BEFORE DELETE ON namespace_store BEGIN SELECT RAISE(ABORT,'record unavailable'); END;");
    try testing.expectError(Error.BackendError, s.deleteItem(a, "history", "000001"));
    try testing.expectEqualStrings("shadow", (try s.getItem(a, "history", "000001")).?.string);
    try testing.expectEqualStrings("a.gcode", (try s.historyJobFromTable(a, "000001")).?.object.get("filename").?.string);
    try s.execSql("DROP TRIGGER prevent_delete");
    _ = try s.deleteItem(a, "history", "000001");
    try testing.expect((try s.historyJobFromTable(a, "000001")) == null);
}

test "fuzz SqliteStore: history deletion commits or preserves both copies" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *testing.Smith) anyerror!void {
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            var s = try SqliteStore.open(testing.io, ":memory:");
            defer s.deinit();
            try createJobHistory(&s);
            var bytes: [8]u8 = undefined;
            smith.bytesWithHash(&bytes, 0);
            try s.insertItem(a, "history", "000001", .{ .integer = std.mem.readInt(i64, &bytes, .little) });
            const fail = bytes[0] & 1 != 0;
            if (fail) try s.execSql("CREATE TRIGGER prevent_delete BEFORE DELETE ON namespace_store BEGIN SELECT RAISE(ABORT,'record unavailable'); END;");
            if (fail) {
                try testing.expectError(Error.BackendError, s.deleteItem(a, "history", "000001"));
            } else {
                _ = try s.deleteItem(a, "history", "000001");
            }
            try testing.expectEqual(fail, (try s.getItem(a, "history", "000001")) != null);
            try testing.expectEqual(fail, (try s.historyJobFromTable(a, "000001")) != null);
        }
    }.run, .{});
}

test "fuzz SqliteStore history keys: arbitrary job keys never panic" {
    var s = try SqliteStore.open(testing.io, ":memory:");
    defer s.deinit();
    try createJobHistory(&s);
    try testing.fuzz(&s, struct {
        fn run(store: *SqliteStore, smith: *std.testing.Smith) anyerror!void {
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            var kbuf: [20]u8 = undefined;
            const kn = smith.valueRangeAtMostWithHash(u32, 0, 20, 0);
            smith.bytesWithHash(kbuf[0..kn], 1);
            const key = kbuf[0..kn];
            if (jobRowId(key)) |id| try testing.expect(id >= 0);
            _ = store.getItem(a, "history", key) catch |err| switch (err) {
                Error.InvalidKey => {},
                else => return err,
            };
        }
    }.run, .{});
}

test "SqliteStore: CHECK rejects empty namespace/key/value; legacy table migrates in place" {
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(root);
    var path_buf: [512]u8 = undefined;
    const path = try std.mem.printSentinel(&path_buf, "{s}/db.sqlite", .{root}, 0);
    // Legacy pre-CHECK schema (as an older phobos/Moonraker DB has it), with
    // one valid row and one empty-namespace row that violates the new CHECK.
    {
        var legacy = try SqliteStore.open(io, path);
        try legacy.execSql("DROP TABLE namespace_store;");
        try legacy.execSql("CREATE TABLE namespace_store (namespace TEXT NOT NULL, key TEXT NOT NULL, value record NOT NULL, PRIMARY KEY (namespace, key));");
        try legacy.execSql("INSERT INTO namespace_store VALUES ('demo','k',x'717100000000000000');");
        try legacy.execSql("INSERT INTO namespace_store VALUES ('','bad',x'00');");
        legacy.deinit();
    }
    // Reopen migrates: valid row survives, empty row is dropped (warned),
    // and the CHECK now enforces at the DB level.
    var s = try SqliteStore.open(io, path);
    {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        try testing.expectEqual(@as(i64, 113), (try s.getItem(a, "demo", "k")).?.integer);
    }
    try testing.expectError(Error.BackendError, s.execSql("INSERT INTO namespace_store VALUES ('','k',x'00');"));
    try testing.expectError(Error.BackendError, s.execSql("INSERT INTO namespace_store VALUES ('ns','',x'00');"));
    try testing.expectError(Error.BackendError, s.execSql("INSERT INTO namespace_store VALUES ('ns','k',x'');"));
    // Reopen is a no-op (table already carries CHECKs).
    s.deinit();
    var s2 = try SqliteStore.open(io, path);
    defer s2.deinit();
    {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        try testing.expectEqual(@as(usize, 1), (try s2.listNamespaces(a)).len);
    }
}

test "SqliteStore: PK-less legacy table with duplicate rows migrates in place" {
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(root);
    var path_buf: [512]u8 = undefined;
    const path = try std.mem.printSentinel(&path_buf, "{s}/db.sqlite", .{root}, 0);
    // PK-less legacy schema: (namespace,key) duplicates a primary-keyed
    // table cannot hold. open()'s guarded rebuild must skip the
    // duplicate (first row wins), not abort on its UNIQUE violation.
    {
        var legacy = try SqliteStore.open(io, path);
        try legacy.execSql("DROP TABLE namespace_store;");
        try legacy.execSql("CREATE TABLE namespace_store (namespace TEXT NOT NULL, key TEXT NOT NULL, value record NOT NULL);");
        try legacy.execSql("INSERT INTO namespace_store VALUES ('demo','k',x'717100000000000000'),('demo','k',x'717200000000000000'),('demo','k2',x'00');");
        legacy.deinit();
    }
    var s = try SqliteStore.open(io, path);
    defer s.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqual(@as(i64, 113), (try s.getItem(a, "demo", "k")).?.integer);
    try testing.expectEqual(@as(?i64, null), blk: {
        const v = try s.getItem(a, "demo", "k2");
        break :blk if (v) |vv| if (vv == .null) null else vv.integer else null;
    });
    const ns = try s.getNamespace(a, "demo");
    try testing.expectEqual(@as(usize, 2), ns.object.count());
    // The rebuilt table carries the PK: a duplicate insert fails.
    try testing.expectError(Error.BackendError, s.execSql("INSERT INTO namespace_store VALUES ('demo','k',x'00');"));
}

test "SqliteStore restore: PK-less backup with duplicate rows restores first-wins" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(root);
    var live_buf: [512]u8 = undefined;
    const live_path = try std.mem.printSentinel(&live_buf, "{s}/live.db", .{root}, 0);
    var live = try SqliteStore.open(io, live_path);
    defer live.deinit();
    try live.insertItem(a, "moonraker", "keep", .{ .integer = 7 });
    var bak_buf: [512]u8 = undefined;
    const bak_path = try std.mem.printSentinel(&bak_buf, "{s}/bak.db", .{root}, 0);
    {
        var old = try SqliteStore.open(io, bak_path);
        defer old.deinit();
        try old.execSql("DROP TABLE namespace_store;");
        try old.execSql("CREATE TABLE namespace_store (namespace TEXT NOT NULL, key TEXT NOT NULL, value record NOT NULL);");
        try old.execSql("INSERT INTO namespace_store VALUES ('demo','k',x'717100000000000000'),('demo','k',x'717200000000000000');");
    }
    _ = try live.restoreDatabase(a, bak_path);
    try testing.expectEqual(@as(i64, 113), (try live.getItem(a, "demo", "k")).?.integer);
    try testing.expect((try live.getItem(a, "moonraker", "keep")) == null);
}

test "SqliteStore: partial CHECK migrates; extra-column table is not rebuilt" {
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    // Partial CHECK (only namespace length): key/value stay unchecked
    // unless the rebuild fires, so the empty-key row must be dropped and
    // all three CHECKs enforced afterwards.
    {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        const root = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
        defer testing.allocator.free(root);
        var path_buf: [512]u8 = undefined;
        const path = try std.mem.printSentinel(&path_buf, "{s}/db.sqlite", .{root}, 0);
        {
            var legacy = try SqliteStore.open(io, path);
            try legacy.execSql("DROP TABLE namespace_store;");
            try legacy.execSql("CREATE TABLE namespace_store (namespace TEXT NOT NULL CHECK (length(namespace) > 0), key TEXT NOT NULL, value record NOT NULL, PRIMARY KEY (namespace, key));");
            try legacy.execSql("INSERT INTO namespace_store VALUES ('demo','k',x'717100000000000000');");
            try legacy.execSql("INSERT INTO namespace_store VALUES ('demo','',x'00');");
            legacy.deinit();
        }
        var s = try SqliteStore.open(io, path);
        defer s.deinit();
        try testing.expectError(Error.BackendError, s.execSql("INSERT INTO namespace_store VALUES ('demo','',x'00');"));
        try testing.expectError(Error.BackendError, s.execSql("INSERT INTO namespace_store VALUES ('demo','k2',x'');"));
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        try testing.expectEqual(@as(i64, 113), (try s.getItem(a, "demo", "k")).?.integer);
    }
    // Extra-column table: not the exact legacy shape, so no rebuild may
    // silently drop the extra column. The table must survive open intact
    // (restoreDatabase still refuses such a shape later).
    {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        const root = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
        defer testing.allocator.free(root);
        var path_buf: [512]u8 = undefined;
        const path = try std.mem.printSentinel(&path_buf, "{s}/db.sqlite", .{root}, 0);
        {
            var legacy = try SqliteStore.open(io, path);
            try legacy.execSql("DROP TABLE namespace_store;");
            try legacy.execSql("CREATE TABLE namespace_store (namespace TEXT NOT NULL, key TEXT NOT NULL, value record NOT NULL, extra TEXT, PRIMARY KEY (namespace, key));");
            try legacy.execSql("INSERT INTO namespace_store VALUES ('demo','k',x'717100000000000000','keepme');");
            legacy.deinit();
        }
        var s = try SqliteStore.open(io, path);
        defer s.deinit();
        const stmt = try s.prepare("SELECT count(*) FROM pragma_table_info('namespace_store')");
        defer _ = c.sqlite3_finalize(stmt);
        try testing.expectEqual(c.SQLITE_ROW, c.sqlite3_step(stmt));
        try testing.expectEqual(@as(i64, 4), c.sqlite3_column_int64(stmt, 0));
    }
}

test "SqliteStore restore: FK-orphan backup refused before mutation; empty rows skipped not fatal" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(root);
    var live_buf: [512]u8 = undefined;
    const live_path = try std.mem.printSentinel(&live_buf, "{s}/live.db", .{root}, 0);
    var live = try SqliteStore.open(io, live_path);
    defer live.deinit();
    try live.insertItem(a, "moonraker", "keep", .{ .integer = 7 });
    try createJobHistory(&live);
    var bak_buf: [512]u8 = undefined;
    const bak_path = try std.mem.printSentinel(&bak_buf, "{s}/bak.db", .{root}, 0);
    {
        var old = try SqliteStore.open(io, bak_path);
        defer old.deinit();
        try old.execSql("PRAGMA foreign_keys=OFF;");
        try old.execSql(
            \\CREATE TABLE parent (id INTEGER PRIMARY KEY);
            \\CREATE TABLE child (id INTEGER PRIMARY KEY, pid INTEGER REFERENCES parent(id));
            \\INSERT INTO child VALUES (1,99);
        );
    }
    try testing.expectError(Error.BackendError, live.restoreDatabase(a, bak_path));
    try testing.expectEqual(@as(i64, 7), (try live.getItem(a, "moonraker", "keep")).?.integer);
    {
        var old = try SqliteStore.open(io, bak_path);
        defer old.deinit();
        try old.execSql("DROP TABLE child; DROP TABLE parent;");
        try old.execSql("DROP TABLE namespace_store;");
        try old.execSql("CREATE TABLE namespace_store (namespace TEXT NOT NULL, key TEXT NOT NULL, value record NOT NULL, PRIMARY KEY (namespace, key));");
        try old.execSql("INSERT INTO namespace_store VALUES ('','bad',x'00');");
        try old.execSql("INSERT INTO namespace_store VALUES ('demo','k',x'717100000000000000');");
    }
    _ = try live.restoreDatabase(a, bak_path);
    try testing.expectEqual(@as(i64, 113), (try live.getItem(a, "demo", "k")).?.integer);
}

test "SqliteStore: insert/get/update/delete + persistence (in-file)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const path = try a.printSentinel("{s}/moonraker-sql.db", .{root}, 0);
    {
        var s = try SqliteStore.open(testing.io, path);
        defer s.deinit();
        try s.insertItem(a, "moonraker", "file_manager.metadata_version", .{ .integer = 3 });
        try testing.expectEqual(@as(i64, 3), (try s.getItem(a, "moonraker", "file_manager.metadata_version")).?.integer);
        try s.updateItem(a, "moonraker", "file_manager.metadata_version", .{ .integer = 4 });
        try s.insertItem(a, "moonraker", "instance_id", .{ .string = "abc" });
    }
    {
        var s = try SqliteStore.open(testing.io, path);
        defer s.deinit();
        try testing.expectEqual(@as(i64, 4), (try s.getItem(a, "moonraker", "file_manager.metadata_version")).?.integer);
        const names = try s.listNamespaces(a);
        // Exact: only "moonraker" was inserted. len>=1 passed even if
        // listNamespaces returned a wrong/garbage namespace (e.g. a
        // column-offset bug), which backup/restore would then act on.
        try testing.expectEqual(@as(usize, 1), names.len);
        try testing.expectEqualStrings("moonraker", names[0]);
        const removed = try s.deleteItem(a, "moonraker", "instance_id");
        try testing.expectEqualStrings("abc", removed.string);
        try testing.expect((try s.getItem(a, "moonraker", "instance_id")) == null);
    }
}

test "SqliteStore reuses read statements while observing namespace and schema changes" {
    const Authorizer = struct {
        extern "c" fn sqlite3_set_authorizer(db: ?*c.sqlite3, callback: ?*const fn (?*anyopaque, c_int, ?[*:0]const u8, ?[*:0]const u8, ?[*:0]const u8, ?[*:0]const u8) callconv(.c) c_int, context: ?*anyopaque) c_int;

        fn count(context: ?*anyopaque, action: c_int, _: ?[*:0]const u8, _: ?[*:0]const u8, _: ?[*:0]const u8, _: ?[*:0]const u8) callconv(.c) c_int {
            const prepares: *usize = @ptrCast(@alignCast(context.?));
            if (action == 21) prepares.* += 1; // SQLITE_SELECT authorizes each preparation.
            return c.SQLITE_OK;
        }
    };
    var s = try SqliteStore.open(testing.io, ":memory:");
    defer s.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var prepares: usize = 0;
    try testing.expectEqual(c.SQLITE_OK, Authorizer.sqlite3_set_authorizer(s.db, Authorizer.count, &prepares));
    defer _ = Authorizer.sqlite3_set_authorizer(s.db, null, null);
    try s.insertItem(a, "first", "key", .null);
    try testing.expectEqual(@as(usize, 1), (try s.listNamespaces(a)).len);
    prepares = 0;
    try s.insertItem(a, "second", "key", .null);
    const names = try s.listNamespaces(a);
    try testing.expectEqual(@as(usize, 2), names.len);
    try testing.expectEqual(@as(usize, 0), prepares);
    try testing.expect(try s.hasTable("namespace_store"));
    prepares = 0;
    try testing.expect(!try s.hasTable("probe"));
    try testing.expect(try s.hasTable("namespace_store"));
    try testing.expectEqual(@as(usize, 0), prepares);
    try s.execSql("CREATE TABLE probe (value INTEGER)");
    try testing.expect(try s.hasTable("probe"));
    try s.execSql("DROP TABLE probe");
    try testing.expect(!try s.hasTable("probe"));
    try testing.expectEqual(@as(usize, 2), (try s.listNamespaces(a)).len);
}

test "SqliteStore getHistoryMaxJobId tracks KV and table maxima" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var s = try SqliteStore.open(testing.io, ":memory:");
    defer s.deinit();
    // Empty store: no jobs yet.
    try testing.expectEqual(@as(?u64, 0), try s.getHistoryMaxJobId(a));
    try s.insertItem(a, "history", "000002", .{ .object = .empty });
    try s.insertItem(a, "history", "00000A", .{ .object = .empty });
    try s.insertItem(a, "history", "not-a-job", .{ .integer = 1 });
    try testing.expectEqual(@as(?u64, 10), try s.getHistoryMaxJobId(a));
    // A migrated table row beyond the KV maximum wins.
    try s.execSql("CREATE TABLE job_history (job_id INTEGER PRIMARY KEY, filename TEXT);");
    try s.execSql("INSERT INTO job_history (job_id, filename) VALUES (42, 'old.gcode');");
    try testing.expectEqual(@as(?u64, 42), try s.getHistoryMaxJobId(a));
    _ = try s.deleteItem(a, "history", "00000A");
    try testing.expectEqual(@as(?u64, 42), try s.getHistoryMaxJobId(a));
}

test "SqliteStore getHistoryMaxJobId reports a failed table read" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var s = try SqliteStore.open(testing.io, ":memory:");
    defer s.deinit();
    // abs() of the smallest integer raises an overflow while stepping.
    try s.execSql("CREATE TABLE job_history (raw INTEGER); INSERT INTO job_history VALUES (-9223372036854775807 - 1);");
    try s.execSql("ALTER TABLE job_history ADD COLUMN job_id INTEGER GENERATED ALWAYS AS (abs(raw));");
    try testing.expectError(Error.BackendError, s.getHistoryMaxJobId(a));
}

test "SqliteStore reuses history page statements across calls" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var s = try SqliteStore.open(testing.io, ":memory:");
    defer s.deinit();
    try s.insertItem(a, "history", "000001", .{ .object = .empty });
    const Authorizer = struct {
        extern "c" fn sqlite3_set_authorizer(db: ?*c.sqlite3, callback: ?*const fn (?*anyopaque, c_int, ?[*:0]const u8, ?[*:0]const u8, ?[*:0]const u8, ?[*:0]const u8) callconv(.c) c_int, context: ?*anyopaque) c_int;
        fn count(context: ?*anyopaque, action: c_int, p1: ?[*:0]const u8, p2: ?[*:0]const u8, db: ?[*:0]const u8, trig: ?[*:0]const u8) callconv(.c) c_int {
            _ = p1;
            _ = p2;
            _ = db;
            _ = trig;
            const prepares: *usize = @ptrCast(@alignCast(context.?));
            if (action == 21) prepares.* += 1;
            return c.SQLITE_OK;
        }
    };
    var prepares: usize = 0;
    try testing.expectEqual(c.SQLITE_OK, Authorizer.sqlite3_set_authorizer(s.db, Authorizer.count, &prepares));
    defer _ = Authorizer.sqlite3_set_authorizer(s.db, null, null);
    _ = try s.getHistoryPage(a, .{ .limit = 10, .start = 0, .ascending = false });
    _ = try s.getHistoryMaxJobId(a);
    _ = try s.getNamespace(a, "history");
    const first = prepares;
    try testing.expect(first > 0);
    prepares = 0;
    _ = try s.getHistoryPage(a, .{ .limit = 10, .start = 0, .ascending = false });
    _ = try s.getHistoryMaxJobId(a);
    _ = try s.getNamespace(a, "history");
    try testing.expectEqual(@as(usize, 0), prepares);
}

test "SqliteStore reuses record lookup statement across history pages" {
    const Authorizer = struct {
        extern "c" fn sqlite3_set_authorizer(db: ?*c.sqlite3, callback: ?*const fn (?*anyopaque, c_int, ?[*:0]const u8, ?[*:0]const u8, ?[*:0]const u8, ?[*:0]const u8) callconv(.c) c_int, context: ?*anyopaque) c_int;

        fn count(context: ?*anyopaque, action: c_int, _: ?[*:0]const u8, _: ?[*:0]const u8, _: ?[*:0]const u8, _: ?[*:0]const u8) callconv(.c) c_int {
            const prepares: *usize = @ptrCast(@alignCast(context.?));
            if (action == 21) prepares.* += 1;
            return c.SQLITE_OK;
        }
    };
    var s = try SqliteStore.open(testing.io, ":memory:");
    defer s.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for (1..21) |id| {
        var buf: [16]u8 = undefined;
        try s.insertItem(a, "history", try std.mem.print(&buf, "{X:0>6}", .{id}), .{ .object = .empty });
    }
    var prepares: usize = 0;
    try testing.expectEqual(c.SQLITE_OK, Authorizer.sqlite3_set_authorizer(s.db, Authorizer.count, &prepares));
    defer _ = Authorizer.sqlite3_set_authorizer(s.db, null, null);
    const page = (try s.getHistoryPage(a, .{ .limit = 20, .start = 0, .ascending = false })).?;
    try testing.expectEqual(@as(usize, 20), page.len);
    try testing.expect(prepares <= 4);
    prepares = 0;
    const again = (try s.getHistoryPage(a, .{ .limit = 20, .start = 0, .ascending = false })).?;
    try testing.expectEqual(@as(usize, 20), again.len);
    try testing.expect(prepares <= 3);
    try testing.expectEqualStrings("000014", again[0].key);
}

test "fuzz SqliteStore reused table query observes alternating schema changes" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var s = try SqliteStore.open(testing.io, ":memory:");
            defer s.deinit();
            var present = false;
            const count = smith.valueRangeAtMostWithHash(u32, 1, 8, 0);
            for (0..count) |index| {
                if (smith.valueWithHash(bool, @intCast(index + 1))) {
                    try s.execSql(if (present) "DROP TABLE probe" else "CREATE TABLE probe (value INTEGER)");
                    present = !present;
                }
                try testing.expectEqual(present, try s.hasTable("probe"));
                try testing.expect(try s.hasTable("namespace_store"));
            }
        }
    }.run, .{});
}

test "SqliteStore reused namespace query recovers after every request allocation failure" {
    var s = try SqliteStore.open(testing.io, ":memory:");
    defer s.deinit();
    try s.execSql("INSERT INTO namespace_store VALUES ('first','key',x'00'),('second','key',x'00')");
    var no_resize = testing.FailingAllocator.init(testing.allocator, .{ .resize_fail_index = 0 });
    try testing.checkAllAllocationFailures(no_resize.allocator(), struct {
        fn run(alloc: std.mem.Allocator, store: *SqliteStore) !void {
            var arena = std.heap.ArenaAllocator.init(alloc);
            defer arena.deinit();
            const names = try store.listNamespaces(arena.allocator());
            try testing.expectEqual(@as(usize, 2), names.len);
            try testing.expectEqualStrings("first", names[0]);
            try testing.expectEqualStrings("second", names[1]);
        }
    }.run, .{&s});
}

test "SqliteStore long JSON records own their bytes within a bounded request arena" {
    const a = testing.allocator;
    const text: [256 * 1024]u8 = @splat('x');
    const wire = try json.Stringify.valueAlloc(a, .{ .payload = &text }, .{});
    defer a.free(wire);
    var tracked = testing.FailingAllocator.init(a, .{});
    var arena = std.heap.ArenaAllocator.init(tracked.allocator());
    defer arena.deinit();
    const value = try SqliteStore.decodeRecord(arena.allocator(), wire);
    @memset(wire, 'z');
    try testing.expectEqualStrings(&text, value.object.get("payload").?.string);
    try testing.expect(tracked.allocated_bytes < wire.len * 2 + 4096);
}

test "SqliteStore: reads Moonraker job_history/job_totals tables (drop-in compat)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const path = try a.printSentinel("{s}/moonraker-sql.db", .{root}, 0);
    var s = try SqliteStore.open(testing.io, path);
    defer s.deinit();
    // Recreate Moonraker's dedicated history tables + a couple of rows.
    try s.execSql(
        \\CREATE TABLE job_history (job_id INTEGER PRIMARY KEY ASC, user TEXT NOT NULL,
        \\ filename TEXT, status TEXT NOT NULL, start_time REAL NOT NULL, end_time REAL,
        \\ print_duration REAL NOT NULL, total_duration REAL NOT NULL, filament_used REAL NOT NULL,
        \\ metadata pyjson, auxiliary_data pyjson NOT NULL, instance_id TEXT NOT NULL);
    );
    try s.execSql(
        \\INSERT INTO job_history VALUES
        \\ (1,'me','a.gcode','completed',100.0,200.0,90.0,100.0,42.5,'{"layers":3}','[]','default'),
        \\ (2,'me','b.gcode','cancelled',300.0,350.0,40.0,50.0,10.0,NULL,'[]','default');
    );
    try s.execSql(
        \\CREATE TABLE job_totals (provider TEXT NOT NULL, field TEXT NOT NULL, maximum REAL,
        \\ total REAL, instance_id TEXT NOT NULL, PRIMARY KEY (provider, field, instance_id));
    );
    try s.execSql(
        \\INSERT INTO job_totals VALUES
        \\ ('history','total_jobs',NULL,2.0,'default'),
        \\ ('history','total_filament_used',NULL,52.5,'default'),
        \\ ('history','longest_job',150.0,NULL,'default');
    );

    // getNamespace("history") maps rows → {hex_job_id: job}.
    const hist = try s.getNamespace(a, "history");
    try testing.expect(hist == .object);
    try testing.expectEqual(@as(usize, 2), hist.object.count());
    const j1 = hist.object.get("000001").?.object;
    try testing.expectEqualStrings("a.gcode", j1.get("filename").?.string);
    try testing.expectEqualStrings("completed", j1.get("status").?.string);
    try testing.expectEqual(@as(f64, 42.5), j1.get("filament_used").?.float);
    try testing.expectEqual(@as(i64, 3), j1.get("metadata").?.object.get("layers").?.integer);
    try testing.expectEqualStrings("000001", j1.get("job_id").?.string);

    // getItem reaches a single mapped job, and the totals key.
    const j2 = (try s.getItem(a, "history", "000002")).?.object;
    try testing.expectEqualStrings("b.gcode", j2.get("filename").?.string);
    const totals = (try s.getItem(a, "history_totals", "totals")).?.object;
    try testing.expectEqual(@as(f64, 2.0), totals.get("total_jobs").?.float);
    try testing.expectEqual(@as(f64, 52.5), totals.get("total_filament_used").?.float);
    try testing.expectEqual(@as(f64, 150.0), totals.get("longest_job").?.float); // uses maximum col
}

test "SqliteStore restore brings migrated history into a database without the tables" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const src_path = try std.Io.Dir.path.joinZ(a, &.{ root, "src.db" });
    {
        var src = try SqliteStore.open(io, src_path);
        defer src.deinit();
        try createJobHistory(&src);
        try src.execSql(
            \\CREATE TABLE job_totals (provider TEXT NOT NULL, field TEXT NOT NULL, maximum REAL,
            \\ total REAL, instance_id TEXT NOT NULL, PRIMARY KEY (provider, field, instance_id));
            \\INSERT INTO job_totals VALUES ('history','total_jobs',NULL,9,'default');
        );
    }
    var live = try SqliteStore.open(io, try std.Io.Dir.path.joinZ(a, &.{ root, "live.db" }));
    defer live.deinit();
    _ = try live.restoreDatabase(a, src_path);
    try testing.expectEqualStrings("a.gcode", (try live.getItem(a, "history", "000001")).?.object.get("filename").?.string);
    try testing.expectEqual(@as(f64, 9), (try live.getItem(a, "history_totals", "totals")).?.object.get("total_jobs").?.float);
}

test "SqliteStore restore copies reordered job_history columns by name" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const live_path = try std.Io.Dir.path.join(a, &.{ root, "live.db" });
    const src_path = try std.Io.Dir.path.join(a, &.{ root, "src.db" });
    var live = try SqliteStore.open(io, try a.dupeSentinel(u8, live_path, 0));
    defer live.deinit();
    try createJobHistory(&live);
    // Same column names/count as live, but filename/user swapped: a
    // positional SELECT * restore would land each value in the wrong column,
    // so restore copies by name and the values stay in their own columns.
    {
        var src = try SqliteStore.open(io, try a.dupeSentinel(u8, src_path, 0));
        try src.execSql(
            \\CREATE TABLE job_history (job_id INTEGER PRIMARY KEY ASC, filename TEXT, user TEXT NOT NULL,
            \\ status TEXT NOT NULL, start_time REAL NOT NULL, end_time REAL,
            \\ print_duration REAL NOT NULL, total_duration REAL NOT NULL, filament_used REAL NOT NULL,
            \\ metadata pyjson, auxiliary_data pyjson NOT NULL, instance_id TEXT NOT NULL);
            \\INSERT INTO job_history VALUES (1,'evil.gcode','mallory','completed',1.0,2.0,1.0,1.0,0.0,NULL,'[]','default');
        );
        src.deinit();
    }
    _ = try live.restoreDatabase(a, try a.dupeSentinel(u8, src_path, 0));
    const j1 = (try live.getItem(a, "history", "000001")).?.object;
    try testing.expectEqualStrings("evil.gcode", j1.get("filename").?.string);
    try testing.expectEqualStrings("mallory", j1.get("user").?.string);
}

test "SqliteStore restore refuses backups missing read columns before mutation" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const live_path = try std.Io.Dir.path.join(a, &.{ root, "live.db" });
    const src_path = try std.Io.Dir.path.join(a, &.{ root, "src.db" });
    var live = try SqliteStore.open(io, try a.dupeSentinel(u8, live_path, 0));
    defer live.deinit();
    try createJobHistory(&live);
    // Backup job_history missing the app-read `metadata` column: a by-name
    // copy would default it on every row, so restore refuses up front and
    // leaves the live rows untouched.
    {
        var bad = try SqliteStore.open(io, try a.dupeSentinel(u8, src_path, 0));
        try bad.execSql(
            \\CREATE TABLE job_history (job_id INTEGER PRIMARY KEY ASC, user TEXT NOT NULL,
            \\ filename TEXT, status TEXT NOT NULL, start_time REAL NOT NULL, end_time REAL,
            \\ print_duration REAL NOT NULL, total_duration REAL NOT NULL, filament_used REAL NOT NULL,
            \\ auxiliary_data pyjson NOT NULL, instance_id TEXT NOT NULL);
            \\INSERT INTO job_history VALUES (1,'me','evil.gcode','completed',1.0,2.0,1.0,1.0,0.0,'[]','default');
        );
        bad.deinit();
    }
    try testing.expectError(Error.BackendError, live.restoreDatabase(a, try a.dupeSentinel(u8, src_path, 0)));
    try testing.expectEqualStrings("a.gcode", (try live.getItem(a, "history", "000001")).?.object.get("filename").?.string);
}

test "fuzz SqliteStore restore: missing NOT NULL no-default column refuses before mutation" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *testing.Smith) anyerror!void {
            const io = testing.io;
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            var tmp = testing.tmpDir(.{});
            defer tmp.cleanup();
            const root = try tmp.dir.realPathFileAlloc(io, ".", a);
            const live_path = try std.Io.Dir.path.joinZ(a, &.{ root, "live.db" });
            const src_path = try std.Io.Dir.path.joinZ(a, &.{ root, "src.db" });
            var live = try SqliteStore.open(io, live_path);
            defer live.deinit();
            try createJobHistory(&live);
            var keep: [64]u8 = undefined;
            const keep_len = smith.valueRangeAtMostWithHash(u32, 0, 64, 0);
            smith.bytesWithHash(keep[0..keep_len], 1);
            try live.insertItem(a, "demo", "k", .{ .integer = @intCast(keep_len) });
            // Backup predates instance_id, which live requires NOT NULL
            // with no default: the by-name copy cannot supply it.
            {
                var src = try SqliteStore.open(io, src_path);
                try src.execSql(
                    \\CREATE TABLE job_history (job_id INTEGER PRIMARY KEY ASC, user TEXT NOT NULL,
                    \\ filename TEXT, status TEXT NOT NULL, start_time REAL NOT NULL, end_time REAL,
                    \\ print_duration REAL NOT NULL, total_duration REAL NOT NULL, filament_used REAL NOT NULL,
                    \\ metadata pyjson, auxiliary_data pyjson NOT NULL);
                    \\INSERT INTO job_history VALUES (1,'me','a.gcode','completed',1.0,2.0,1.0,1.0,0.0,NULL,'[]');
                );
                src.deinit();
            }
            try testing.expectError(Error.BackendError, live.restoreDatabase(a, src_path));
            try testing.expectEqual(@as(i64, @intCast(keep_len)), (try live.getItem(a, "demo", "k")).?.integer);
            try testing.expectEqualStrings("a.gcode", (try live.getItem(a, "history", "000001")).?.object.get("filename").?.string);
        }
    }.run, .{});
}

test "SqliteStore restore validates the attached backup, not the live schema" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const live_path = try std.Io.Dir.path.join(a, &.{ root, "live.db" });
    const src_path = try std.Io.Dir.path.join(a, &.{ root, "src.db" });
    var live = try SqliteStore.open(io, try a.dupeSentinel(u8, live_path, 0));
    defer live.deinit();
    try live.insertItem(a, "demo", "k", .{ .integer = 7 });
    // Backup file with a namespace_store of the wrong shape: restore must
    // refuse it (the live table is well-formed, so an unqualified
    // pragma_table_info would wrongly accept it) and leave data intact.
    {
        var bad = try SqliteStore.open(io, try a.dupeSentinel(u8, src_path, 0));
        try bad.execSql("DROP TABLE namespace_store; CREATE TABLE namespace_store (wrong TEXT); INSERT INTO namespace_store VALUES ('x');");
        bad.deinit();
    }
    try testing.expectError(Error.BackendError, live.restoreDatabase(a, try a.dupeSentinel(u8, src_path, 0)));
    try testing.expectEqual(@as(i64, 7), (try live.getItem(a, "demo", "k")).?.integer);
    // A well-formed backup restores in one transaction.
    {
        var good = try SqliteStore.open(io, try a.dupeSentinel(u8, src_path, 0));
        try good.execSql("DROP TABLE namespace_store; CREATE TABLE namespace_store (namespace TEXT NOT NULL, key TEXT NOT NULL, value record NOT NULL, PRIMARY KEY (namespace,key)); INSERT INTO namespace_store VALUES ('demo','k',x'717100000000000000');");
        good.deinit();
    }
    const info = try live.restoreDatabase(a, try a.dupeSentinel(u8, src_path, 0));
    try testing.expectEqual(@as(usize, 1), info.restored_tables.len);
    try testing.expectEqualStrings("namespace_store", info.restored_tables[0]);
    try testing.expectEqual(@as(usize, 1), info.restored_namespaces.len);
    try testing.expectEqualStrings("demo", info.restored_namespaces[0]);
    try testing.expectEqual(@as(i64, 113), (try live.getItem(a, "demo", "k")).?.integer);
}

test "fuzz SqliteStore restore: mutated backups never crash or mutate on error" {
    // restoreDatabase ATTACHes an operator-supplied SQLite file and copies
    // its schema/data into the live DB; no prior fuzz target reached it.
    // Pair invariant: on error the live sentinel row is unchanged; on
    // success the store stays readable with a harness-written row.
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            const io = testing.io;
            var tmp = testing.tmpDir(.{});
            defer tmp.cleanup();
            const root = try tmp.dir.realPathFileAlloc(io, ".", a);
            const live_path = try std.Io.Dir.path.join(a, &.{ root, "live.db" });
            const src_path = try std.Io.Dir.path.join(a, &.{ root, "src.db" });
            const crafted_path = try std.Io.Dir.path.join(a, &.{ root, "crafted.db" });
            var live = try SqliteStore.open(io, try a.dupeSentinel(u8, live_path, 0));
            defer live.deinit();
            try live.insertItem(a, "demo", "k", .{ .integer = 41 });
            {
                var good = try SqliteStore.open(io, try a.dupeSentinel(u8, src_path, 0));
                try good.insertItem(a, "demo", "k", .{ .integer = 7 });
                good.deinit();
            }
            var bytes: [4096]u8 = undefined;
            smith.bytesWithHash(&bytes, 0);
            var crafted_len: usize = bytes.len;
            if (smith.value(bool)) {
                const valid = try std.Io.Dir.cwd().readFileAlloc(io, src_path, a, .limited(bytes.len));
                if (valid.len == 0) return;
                @memcpy(bytes[0..valid.len], valid);
                const at = smith.valueRangeAtMostWithHash(u16, 0, @intCast(valid.len - 1), 1);
                const span = smith.valueRangeAtMostWithHash(u16, 0, 24, 2);
                const end = @min(at + span, valid.len);
                smith.bytesWithHash(bytes[at..end], 3);
                crafted_len = if (smith.value(bool))
                    smith.valueRangeAtMostWithHash(u16, 0, @intCast(valid.len), 4)
                else
                    valid.len;
            }
            try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = crafted_path, .data = bytes[0..crafted_len] });
            try live.insertItem(a, "demo", "k", .{ .integer = 99 });
            if (live.restoreDatabase(a, try a.dupeSentinel(u8, crafted_path, 0))) |info| {
                _ = info;
                const got = (try live.getItem(a, "demo", "k")) orelse return error.TestUnexpectedResult;
                try testing.expect(got == .integer and (got.integer == 99 or got.integer == 7));
            } else |err| {
                try testing.expectEqual(Error.BackendError, err);
                try testing.expectEqual(@as(i64, 99), (try live.getItem(a, "demo", "k")).?.integer);
            }
        }
    }.run, .{});
}

test "fuzz SqliteStore record decode: arbitrary bytes never crash" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            var buf: [64]u8 = undefined;
            const n = smith.valueRangeAtMostWithHash(u32, 0, 64, 0);
            smith.bytesWithHash(buf[0..n], 1);
            _ = SqliteStore.decodeRecord(a, buf[0..n]) catch {};
        }
    }.run, .{});
}

test "fuzz parseCreateTableColumns: backup CREATE TABLE text yields only owned in-body names" {
    // restoreDatabase parses the attached backup's sqlite_master.sql with
    // this helper; the only prior coverage reached it indirectly through
    // byte-mutated database files, which rarely keep a valid schema row.
    // Assert the contract callers rely on (fail-closed column checks):
    // every returned name is non-empty, occurs verbatim in the input,
    // is not a table-constraint keyword, and is caller-owned. A
    // well-formed statement must decode to exactly its declared columns.
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var buf: [512]u8 = undefined;
            smith.bytesWithHash(&buf, 0);
            const alphabet = "abcXYZ_09 ()[],\"`'PRIMARYKEYFORIGNUCHECKCONSTRAINTx";
            for (&buf) |*byte| byte.* = alphabet[byte.* % alphabet.len];
            const len = smith.valueRangeAtMostWithHash(u16, 0, buf.len, 1);
            const cols = SqliteStore.parseCreateTableColumns(buf[0..len]) catch |err| {
                try testing.expectEqual(Error.OutOfMemory, err);
                return;
            };
            defer SqliteStore.freeColumnNames(cols);
            for (cols) |name| {
                try testing.expect(name.len > 0);
                try testing.expect(!SqliteStore.isTableConstraintKeyword(name));
                try testing.expect(std.mem.find(u8, buf[0..len], name) != null);
            }
            if (smith.value(bool)) {
                var sql_buf: [256]u8 = undefined;
                var w = std.Io.Writer.fixed(&sql_buf);
                try w.print("CREATE TABLE t (alpha INTEGER, \"beta\" TEXT, [gamma] REAL, PRIMARY KEY(alpha), delta)", .{});
                const exact = try SqliteStore.parseCreateTableColumns(w.buffered());
                defer SqliteStore.freeColumnNames(exact);
                try testing.expectEqual(@as(usize, 4), exact.len);
                try testing.expectEqualStrings("alpha", exact[0]);
                try testing.expectEqualStrings("beta", exact[1]);
                try testing.expectEqualStrings("gamma", exact[2]);
                try testing.expectEqualStrings("delta", exact[3]);
            }
        }
    }.run, .{});
}
