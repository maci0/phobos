//! SQLite-backed DataStore compatible with Moonraker `moonraker-sql.db` (opened FULLMUTEX).
//! `namespace_store(namespace TEXT, key TEXT, value record, PRIMARY KEY(namespace,key))` encoding:
//!   int: 'q'+LE i64 | float: 'd'+LE f64 | bool: '?'+1B | str: 's'+UTF-8 | list/dict: JSON | None: 0x00
//! Dotted-key semantics live in `datastore.zig`.

const std = @import("std");
const builtin = @import("builtin");
const json = std.json;
const json_parse = @import("../json/parse.zig");
const raw_scan = @import("../json/raw_scan.zig");
const c = @import("sqlite_c.zig");
const ds = @import("datastore.zig");
const dir_sync = @import("../util/dir_sync.zig");
const jv = @import("../json/value.zig");
const util_alloc = @import("../util/alloc.zig");
const Error = ds.Error;

var sqlite_mem_configured: std.atomic.Value(bool) = .init(false);
const compact_sqlite_methods: c.sqlite3_mem_methods = .{
    .xMalloc = util_alloc.sqlite_mem.xMalloc,
    .xFree = util_alloc.sqlite_mem.xFree,
    .xRealloc = util_alloc.sqlite_mem.xRealloc,
    .xSize = util_alloc.sqlite_mem.xSize,
    .xRoundup = util_alloc.sqlite_mem.xRoundup,
    .xInit = util_alloc.sqlite_mem.xInit,
    .xShutdown = util_alloc.sqlite_mem.xShutdown,
};

fn initSqliteSubsystem() Error!void {
    if (!builtin.is_test and builtin.mode != .debug) {
        if (!sqlite_mem_configured.swap(true, .acq_rel)) {
            _ = c.sqlite3_config(c.SQLITE_CONFIG_MALLOC, &compact_sqlite_methods);
        }
    }
    if (c.sqlite3_initialize() != c.SQLITE_OK) return Error.BackendError;
}

pub const SqliteStore = struct {
    io: std.Io,
    db: *c.sqlite3,
    /// Serializes operations: FULLMUTEX covers individual C calls, not a whole
    /// read-modify-write or the table/KV history transaction. Readers must not
    /// observe that transaction before it commits. Mirrors FileStore.
    rmw_lock: std.Io.Mutex = .init,
    /// Prepared on first use and kept for reuse, guarded by rmw_lock.
    stmts: std.EnumArray(Query, ?*c.sqlite3_stmt) = .initFill(null),
    /// Bumped after any committed mutation to the `"database"` namespace or
    /// restore, so `DbCtx` can cache policy lists safely.
    policy_gen: std.atomic.Value(u32) = .init(0),
    /// Cached `PRAGMA schema_version` and `job_history` table presence, guarded by rmw_lock.
    schema_version: ?i64 = null,
    has_job_history: bool = false,

    /// Statements that run often enough to stay prepared.
    const Query = enum {
        namespaces,
        table_exists,
        schema_version,
        record_get,
        record_put,
        record_delete,
        records_delete,
        records_move,
        namespace_rows,
        history_keys,
        history_keys_asc,
        history_keys_desc,
        history_ids_asc,
        history_ids_desc,
        table_page_asc,
        table_page_desc,
        table_page_filtered_asc,
        table_page_filtered_desc,
        table_ids_asc,
        table_ids_desc,
        table_jobs,
        table_job,
        table_job_delete,
        table_max_id,
        table_totals,

        /// The record ?2 and those below it: '0' is the character after '/'.
        const path_records = "namespace=?1 AND key>=?2 AND key<?2||'0' AND (key=?2 OR key>?2||'/')";
        /// Canonical keys are hex with at least 6 digits, so numeric order is
        /// (length, text). Selecting value inline avoids N+1 point lookups on
        /// every history page.
        const page_keys = "SELECT key, value FROM namespace_store WHERE namespace='history' ORDER BY ";
        /// Merged job_history pages only need keys and the leading-brace shape
        /// check during the scan; avoid loading full JSON blobs twice.
        const page_key_ids = "SELECT key, length(CAST(value AS BLOB)) >= 2 AND substr(CAST(value AS BLOB), 1, 1) = x'7B' " ++
            "FROM namespace_store WHERE namespace='history' ORDER BY ";
        const page_ids = "SELECT job_id FROM job_history WHERE job_id >= 0 AND NOT EXISTS " ++
            "(SELECT 1 FROM namespace_store WHERE namespace='history' AND key=printf('%06llX',job_history.job_id)) ORDER BY job_id ";

        fn sql(self: Query) []const u8 {
            return switch (self) {
                .namespaces => "SELECT DISTINCT namespace FROM namespace_store ORDER BY namespace",
                .table_exists => "SELECT 1 FROM sqlite_schema WHERE type='table' AND name=?1",
                .schema_version => "PRAGMA schema_version",
                .record_get => "SELECT value FROM namespace_store WHERE namespace=?1 AND key=?2",
                .record_put => "INSERT INTO namespace_store (namespace,key,value) VALUES (?1,?2,?3) " ++
                    "ON CONFLICT DO UPDATE SET value=excluded.value WHERE value IS NOT excluded.value",
                .record_delete => "DELETE FROM namespace_store WHERE namespace=?1 AND key=?2",
                .records_delete => "DELETE FROM namespace_store WHERE " ++ path_records,
                .records_move => "UPDATE OR REPLACE namespace_store SET key=?3||substr(key,length(?2)+1) WHERE " ++ path_records,
                .namespace_rows => "SELECT key, value FROM namespace_store WHERE namespace=?1",
                .history_keys => "SELECT key FROM namespace_store WHERE namespace='history'",
                .history_keys_asc => page_keys ++ "length(key) ASC, key ASC",
                .history_keys_desc => page_keys ++ "length(key) DESC, key DESC",
                .history_ids_asc => page_key_ids ++ "length(key) ASC, key ASC",
                .history_ids_desc => page_key_ids ++ "length(key) DESC, key DESC",
                .table_page_asc => job_history_select ++ " WHERE job_id >= 0 ORDER BY job_id ASC LIMIT ?1 OFFSET ?2",
                .table_page_desc => job_history_select ++ " WHERE job_id >= 0 ORDER BY job_id DESC LIMIT ?1 OFFSET ?2",
                .table_page_filtered_asc => job_history_select ++ " WHERE job_id >= 0 AND (?3 < 0 OR start_time > ?3) AND (?4 < 0 OR (end_time IS NOT NULL AND end_time >= 0 AND end_time < ?4)) ORDER BY job_id ASC LIMIT ?1 OFFSET ?2",
                .table_page_filtered_desc => job_history_select ++ " WHERE job_id >= 0 AND (?3 < 0 OR start_time > ?3) AND (?4 < 0 OR (end_time IS NOT NULL AND end_time >= 0 AND end_time < ?4)) ORDER BY job_id DESC LIMIT ?1 OFFSET ?2",
                .table_ids_asc => page_ids ++ "ASC",
                .table_ids_desc => page_ids ++ "DESC",
                .table_jobs => job_history_select,
                .table_job => job_history_select ++ " WHERE job_id=?1",
                .table_job_delete => "DELETE FROM job_history WHERE job_id=?1",
                .table_max_id => "SELECT MAX(job_id) FROM job_history",
                .table_totals => "SELECT provider, field, maximum, total FROM job_totals",
            };
        }
    };

    fn lockRmw(self: *SqliteStore) void {
        self.rmw_lock.lockUncancelable(self.io);
    }
    fn unlockRmw(self: *SqliteStore) void {
        self.rmw_lock.unlock(self.io);
    }

    const namespace_store_columns =
        \\(
        \\    namespace TEXT NOT NULL CHECK (length(namespace) > 0),
        \\    key TEXT NOT NULL CHECK (length(key) > 0),
        \\    value record NOT NULL CHECK (length(value) > 0),
        \\    PRIMARY KEY (namespace, key)
        \\);
    ;

    pub noinline fn open(io: std.Io, path: [:0]const u8) Error!SqliteStore {
        if (std.mem.findScalar(u8, path, 0) != null) return Error.BackendError;
        if (std.Io.Dir.path.dirname(path)) |parent| {
            var parent_dir = std.Io.Dir.cwd().createDirPathOpen(io, parent, .{}) catch return Error.BackendError;
            parent_dir.close(io);
        }
        // Built with SQLITE_OMIT_AUTOINIT: configure CompactAllocator before
        // initializing; opening after a failed initialize is undefined.
        try initSqliteSubsystem();
        var self = SqliteStore{ .io = io, .db = try openDb(path) };
        errdefer self.deinit();
        // The database holds API keys and JWT seeds, and SQLite creates it
        // with umask permissions. Restrict it before anything is written;
        // SQLite then gives new -wal and -shm files the same mode.
        const on_disk = !std.mem.eql(u8, path, ":memory:");
        if (on_disk) try restrictToOwner(io, path);
        // Wait up to 5s on a lock held by another process instead of failing
        // at once. First, so that it also covers the statements below.
        self.execSql("PRAGMA busy_timeout=5000;") catch |err|
            std.log.warn("sqlite PRAGMA busy_timeout failed: {}; writes may fail under contention", .{err});
        if (try self.enableWal()) {
            self.execSql("PRAGMA synchronous=NORMAL;") catch |err|
                std.log.warn("sqlite PRAGMA synchronous=NORMAL failed: {}", .{err});
            self.execSql("PRAGMA journal_size_limit = 8388608;") catch |err|
                std.log.warn("sqlite PRAGMA journal_size_limit failed: {}", .{err});
        } else {
            // Without WAL, synchronous=NORMAL can lose committed transactions
            // on power loss; FULL is the rollback-journal durability mode.
            std.log.warn("sqlite WAL unavailable, using synchronous=FULL", .{});
            self.execSql("PRAGMA synchronous=FULL;") catch |err|
                std.log.warn("sqlite PRAGMA synchronous=FULL failed: {}", .{err});
        }
        // Enforce FOREIGN KEY constraints on migrated Moonraker tables;
        // SQLite defaults this off per connection.
        self.execSql("PRAGMA foreign_keys=ON;") catch |err|
            std.log.warn("sqlite PRAGMA foreign_keys=ON failed: {}", .{err});
        self.execSql("PRAGMA temp_store=MEMORY;") catch |err|
            std.log.warn("sqlite PRAGMA temp_store=MEMORY failed: {}", .{err});
        // Fast-path for already-initialized databases: verify table CHECKs and
        // history index via plain `sqlite_schema` reads in Zig so warm boots skip
        // SQLite's DDL parser, `pragma_table_info` vtab, and `LIKE` engine.
        if (!try self.isNamespaceStoreReady()) try self.ensureNamespaceStoreSchema();
        // Sidecars left by an earlier process keep the mode they had.
        if (on_disk) for ([_][]const u8{ "-wal", "-shm" }) |suffix| {
            var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const sidecar = std.mem.print(&buf, "{s}{s}", .{ path, suffix }) catch return Error.BackendError;
            try restrictToOwner(io, sidecar);
        };
        try self.importUsers();
        _ = c.sqlite3_db_release_memory(self.db);
        return self;
    }

    /// True when `namespace_store` has CHECK constraints and `idx_namespace_store_ns_lenkey` exists.
    fn isNamespaceStoreReady(self: *SqliteStore) Error!bool {
        const stmt = try self.prepare("SELECT sql FROM sqlite_schema WHERE type='table' AND name='namespace_store'");
        defer _ = c.sqlite3_finalize(stmt);
        if (c.sqlite3_step(stmt) != c.SQLITE_ROW) return false;
        const ptr = c.sqlite3_column_text(stmt, 0) orelse return false;
        const len: usize = @intCast(@max(0, c.sqlite3_column_bytes(stmt, 0)));
        const sql = ptr[0..len];
        if (std.mem.find(u8, sql, "length(namespace)") == null or
            std.mem.find(u8, sql, "length(key)") == null or
            std.mem.find(u8, sql, "length(value)") == null)
            return false;
        const idx_stmt = try self.prepare("SELECT 1 FROM sqlite_schema WHERE type='index' AND name='idx_namespace_store_ns_lenkey'");
        defer _ = c.sqlite3_finalize(idx_stmt);
        return c.sqlite3_step(idx_stmt) == c.SQLITE_ROW;
    }

    /// Cold first-boot / legacy-upgrade DDL path for `namespace_store`.
    noinline fn ensureNamespaceStoreSchema(self: *SqliteStore) Error!void {
        try self.execSql("CREATE TABLE IF NOT EXISTS namespace_store " ++ namespace_store_columns);
        // Exact shape only: the rebuild copies three columns and would drop
        // the data of any other.
        const exact_shape = try self.queryInt("SELECT count(*)=3 AND sum(name IN ('namespace','key','value'))=3 FROM pragma_table_info('namespace_store')", &.{}) != 0;
        if (exact_shape) {
            const has_checks = try self.queryInt("SELECT sql LIKE '%length(namespace)%' AND sql LIKE '%length(key)%' AND sql LIKE '%length(value)%' " ++
                "FROM sqlite_schema WHERE type='table' AND name='namespace_store'", &.{}) != 0;
            if (!has_checks) try self.rebuildNamespaceStore();
            // getHistoryPage walks keys in (length(key), key) order. The
            // primary key orders them as text, so without this index every
            // page sorts the whole history namespace.
            try self.execSql("CREATE INDEX IF NOT EXISTS idx_namespace_store_ns_lenkey ON namespace_store (namespace, length(key), key);");
        }
    }

    /// Migrate Moonraker accounts and API key only when phobos has no users yet (skips unloadable rows).
    fn importUsers(self: *SqliteStore) Error!void {
        if (!try self.hasTable("authorized_users")) return;
        if (try self.queryInt("SELECT count(*) FROM namespace_store WHERE namespace='authorized_users'", &.{}) != 0) return;
        if (try self.queryInt("SELECT count(*) FROM (VALUES " ++ user_columns ++ ") WHERE column1 COLLATE NOCASE NOT IN " ++
            "(SELECT name FROM pragma_table_info('authorized_users'))", &.{}) != 0)
        {
            std.log.warn("Moonraker's user table has an unknown layout; its users and API key were not taken over", .{});
            return;
        }
        try self.execSql(
            \\INSERT INTO namespace_store (namespace, key, value)
            \\SELECT 'authorized_users', username, CAST(json_object('username', username, 'password', password, 'created_on', created_on,
            \\    'salt', salt, 'source', source, 'jwt_secret', jwt_secret, 'jwk_id', jwk_id) AS BLOB)
            \\FROM authorized_users
            \\WHERE typeof(username)='text' AND length(username) > 0 AND instr(CAST(username AS BLOB), x'00') = 0
            \\    AND username NOT GLOB '*[./\' || char(1) || '-' || char(31) || char(127) || ']*'
            \\    AND typeof(password)='text' AND (username <> '_API_KEY_USER_' OR length(password) = 32)
            \\    AND typeof(salt)='text' AND typeof(source)='text' AND created_on BETWEEN 0 AND 1e15
            \\    AND typeof(jwt_secret) IN ('text', 'null') AND typeof(jwk_id) IN ('text', 'null')
        );
        const total = try self.queryInt("SELECT count(*) FROM authorized_users", &.{});
        const taken = try self.queryInt("SELECT count(*) FROM namespace_store WHERE namespace='authorized_users'", &.{});
        std.log.info("took over {d} of {d} account(s) from Moonraker, its API key included", .{ taken, total });
    }

    fn openDb(path: [:0]const u8) Error!*c.sqlite3 {
        var db: ?*c.sqlite3 = null;
        const flags = c.SQLITE_OPEN_READWRITE | c.SQLITE_OPEN_CREATE | c.SQLITE_OPEN_FULLMUTEX;
        if (c.sqlite3_open_v2(path.ptr, &db, flags, null) != c.SQLITE_OK) {
            _ = c.sqlite3_close(db);
            return Error.BackendError;
        }
        return db orelse Error.BackendError;
    }

    /// Set mode 0600 by path (never open/close a live DB fd: closing drops process POSIX locks).
    fn restrictToOwner(io: std.Io, path: []const u8) Error!void {
        std.Io.Dir.cwd().setFilePermissions(io, path, .fromMode(0o600), .{}) catch |err| switch (err) {
            error.FileNotFound => {},
            else => {
                std.log.warn("sqlite file permissions could not be restricted to 0600: {}", .{err});
                return Error.BackendError;
            },
        };
    }

    /// True when the database runs in WAL mode, or in memory.
    fn enableWal(self: *SqliteStore) Error!bool {
        const stmt = try self.prepare("PRAGMA journal_mode=WAL");
        defer _ = c.sqlite3_finalize(stmt);
        if (c.sqlite3_step(stmt) != c.SQLITE_ROW) return false;
        const mode = colBytes(stmt, 0);
        return std.mem.eql(u8, mode, "wal") or std.mem.eql(u8, mode, "memory");
    }

    /// Add the CHECK constraints to a table that lacks them. Empty rows and
    /// duplicates (possible without a primary key; the first wins) are dropped
    /// with a warning so that the database still opens.
    fn rebuildNamespaceStore(self: *SqliteStore) Error!void {
        try self.beginWriteTx();
        errdefer self.rollbackWriteTx();
        try self.execSql("CREATE TABLE namespace_store_new " ++ namespace_store_columns);
        try self.copyNamespaceRows("namespace_store_new", "namespace_store");
        try self.execSql("DROP TABLE namespace_store; ALTER TABLE namespace_store_new RENAME TO namespace_store;");
        try self.execSql("COMMIT");
    }

    /// Copy every row the CHECK constraints accept into the empty table `to`.
    fn copyNamespaceRows(self: *SqliteStore, comptime to: []const u8, comptime from: []const u8) Error!void {
        const total = try self.queryInt("SELECT count(*) FROM " ++ from, &.{});
        try self.execSql("INSERT OR IGNORE INTO " ++ to ++ "(namespace,key,value) SELECT namespace,key,value FROM " ++ from ++
            " WHERE length(namespace) > 0 AND length(key) > 0 AND length(value) > 0");
        const kept = try self.queryInt("SELECT count(*) FROM " ++ to, &.{});
        if (kept != total)
            std.log.warn("skipped {d} empty or duplicate row(s) of {d} copying {s}", .{ total - kept, total, from });
    }

    /// Finalize every cached statement. Caller holds rmw_lock (except deinit,
    /// where the store is unreachable).
    fn finalizeAllStmts(self: *SqliteStore) void {
        for (&self.stmts.values) |*slot| {
            _ = c.sqlite3_finalize(slot.*);
            slot.* = null;
        }
    }

    pub fn deinit(self: *SqliteStore) void {
        self.finalizeAllStmts();
        _ = c.sqlite3_close(self.db);
    }

    /// The kept statement for `query`, ready to bind. Release it with
    /// `defer resetStmt(stmt)`.
    fn cachedStmt(self: *SqliteStore, query: Query) Error!*c.sqlite3_stmt {
        const slot = self.stmts.getPtr(query);
        if (slot.* == null) slot.* = try self.prepare(query.sql());
        return slot.*.?;
    }

    fn resetStmt(stmt: *c.sqlite3_stmt) void {
        _ = c.sqlite3_reset(stmt);
        _ = c.sqlite3_clear_bindings(stmt);
    }

    /// First column of the first row, with text arguments bound in order.
    fn queryInt(self: *SqliteStore, sql: []const u8, args: []const []const u8) Error!i64 {
        const stmt = try self.prepare(sql);
        defer _ = c.sqlite3_finalize(stmt);
        for (args, 1..) |arg, index| try bindText(stmt, @intCast(index), arg);
        if (c.sqlite3_step(stmt) != c.SQLITE_ROW) return Error.BackendError;
        return c.sqlite3_column_int64(stmt, 0);
    }

    /// For tests and fixtures: history tests in components drive a real
    /// store, so the raw-SQL helper must be visible across modules.
    pub fn execSql(self: *SqliteStore, sql: [:0]const u8) Error!void {
        if (c.sqlite3_exec(self.db, sql.ptr, null, null, null) != c.SQLITE_OK) return Error.BackendError;
    }

    fn prepare(self: *SqliteStore, sql: []const u8) Error!*c.sqlite3_stmt {
        return prepareOn(self.db, sql);
    }

    fn prepareOn(db: *c.sqlite3, sql: []const u8) Error!*c.sqlite3_stmt {
        var stmt: ?*c.sqlite3_stmt = null;
        if (c.sqlite3_prepare_v2(db, sql.ptr, @intCast(sql.len), &stmt, null) != c.SQLITE_OK) return Error.BackendError;
        return stmt orelse Error.BackendError;
    }

    /// Bind without copying: `s` must stay valid until the bindings are cleared.
    fn bindText(stmt: *c.sqlite3_stmt, idx: c_int, s: []const u8) Error!void {
        if (c.sqlite3_bind_text(stmt, idx, s.ptr, @intCast(s.len), c.SQLITE_STATIC) != c.SQLITE_OK)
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
                // A JSON number that didn't fit i64/f64. Store it as int if it
                // parses, else as float, like Moonraker's typed encoding.
                if (std.fmt.parseInt(i64, s, 10)) |i| {
                    return encodeRecord(arena, .{ .integer = i });
                } else |_| {
                    const f = std.fmt.parseFloat(f64, s) catch return Error.BackendError;
                    return encodeRecord(arena, .{ .float = f });
                }
            },
            .array, .object => {
                // Raw JSON (begins '[' or '{'), as Moonraker stores a list or dict.
                // This runs on every write, so use phobos's StringifyValue (SIMD
                // plain-ASCII fast path) instead of the raw std encoder.
                var aw: std.Io.Writer.Allocating = std.Io.Writer.Allocating.initCapacity(arena, 256) catch return error.OutOfMemory;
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
        const stmt = try self.cachedStmt(.record_get);
        defer resetStmt(stmt);
        try bindText(stmt, 1, namespace);
        try bindText(stmt, 2, record_key);
        return switch (c.sqlite3_step(stmt)) {
            c.SQLITE_ROW => try decodeRecord(arena, colBytes(stmt, 0)),
            c.SQLITE_DONE => null,
            else => Error.BackendError,
        };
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

    fn putRecord(self: *SqliteStore, arena: std.mem.Allocator, namespace: []const u8, record_key: []const u8, value: json.Value) Error!void {
        const bytes = try encodeRecord(arena, value);
        const stmt = try self.cachedStmt(.record_put);
        defer resetStmt(stmt);
        try bindText(stmt, 1, namespace);
        try bindText(stmt, 2, record_key);
        if (c.sqlite3_bind_blob(stmt, 3, bytes.ptr, @intCast(bytes.len), c.SQLITE_STATIC) != c.SQLITE_OK) return Error.BackendError;
        if (c.sqlite3_step(stmt) != c.SQLITE_DONE) return Error.BackendError;
    }

    fn deleteStoredRecord(self: *SqliteStore, namespace: []const u8, record_key: []const u8) Error!void {
        const stmt = try self.cachedStmt(.record_delete);
        defer resetStmt(stmt);
        try bindText(stmt, 1, namespace);
        try bindText(stmt, 2, record_key);
        if (c.sqlite3_step(stmt) != c.SQLITE_DONE) return Error.BackendError;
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

    /// Zero-DOM single-segment raw JSON fetch from `namespace_store`.
    /// Avoids JSON parse + DOM allocation + re-stringify for object/array/string records.
    pub fn getItemRaw(self: *SqliteStore, arena: std.mem.Allocator, namespace: [:0]const u8, key: []const u8) Error!ds.RawItemResult {
        if (std.mem.eql(u8, namespace, "history") or std.mem.eql(u8, namespace, "history_totals")) return .fallback;
        self.lockRmw();
        defer self.unlockRmw();
        const stmt = try self.cachedStmt(.record_get);
        defer resetStmt(stmt);
        try bindText(stmt, 1, namespace);
        try bindText(stmt, 2, key);
        switch (c.sqlite3_step(stmt)) {
            c.SQLITE_DONE => return .not_found,
            c.SQLITE_ROW => {},
            else => return Error.BackendError,
        }
        const bytes = colBytes(stmt, 0);
        if (bytes.len == 0) return Error.BackendError;
        switch (bytes[0]) {
            0 => return .{ .json = "null" },
            '?' => {
                if (bytes.len != 2) return Error.BackendError;
                return .{ .json = if (bytes[1] != 0) "true" else "false" };
            },
            'q' => {
                if (bytes.len != 9) return Error.BackendError;
                const iv = std.mem.readInt(i64, bytes[1..9], .little);
                return .{ .json = try arena.print("{d}", .{iv}) };
            },
            'd' => {
                if (bytes.len != 9) return Error.BackendError;
                const fv: f64 = @bitCast(std.mem.readInt(u64, bytes[1..9], .little));
                if (!std.math.isFinite(fv)) return .fallback;
                const s = std.json.Stringify.valueAlloc(arena, fv, .{}) catch return Error.OutOfMemory;
                return .{ .json = s };
            },
            's' => {
                const str = bytes[1..];
                if (!std.unicode.utf8ValidateSlice(str)) return Error.BackendError;
                var aw: std.Io.Writer.Allocating = std.Io.Writer.Allocating.initCapacity(arena, str.len + 16) catch return Error.OutOfMemory;
                jv.writeJsonString(&aw.writer, str) catch return Error.OutOfMemory;
                return .{ .json = aw.written() };
            },
            '[', '{' => {
                var has_non_ascii = false;
                const end = raw_scan.skipValueTracked(bytes, 0, jv.max_value_depth, &has_non_ascii) orelse return .fallback;
                if (raw_scan.skipWhitespace(bytes, end) != bytes.len) return .fallback;
                if (has_non_ascii and !std.unicode.utf8ValidateSlice(bytes)) return .fallback;
                return .{ .json = try arena.dupe(u8, bytes) };
            },
            else => return Error.BackendError,
        }
    }

    /// IMMEDIATE takes the write lock before the first read, so another
    /// process on the same file cannot write between a read and the write that
    /// depends on it. Callers must hold no transaction already.
    fn beginWriteTx(self: *SqliteStore) Error!void {
        try self.execSql("BEGIN IMMEDIATE");
    }
    fn rollbackWriteTx(self: *SqliteStore) void {
        self.execSql("ROLLBACK") catch |err|
            std.log.warn("write transaction rollback failed: {}", .{err});
    }

    fn bumpPolicyIfDatabase(self: *SqliteStore, namespace: []const u8) void {
        if (std.mem.eql(u8, namespace, "database")) _ = self.policy_gen.fetchAdd(1, .release);
    }

    pub fn policyGeneration(self: *SqliteStore) u32 {
        return self.policy_gen.load(.acquire);
    }

    pub fn insertItem(self: *SqliteStore, arena: std.mem.Allocator, namespace: [:0]const u8, key: anytype, value: json.Value) Error!void {
        const pk = try ds.parseKey(key);
        const segs = pk.slice();
        self.lockRmw();
        defer self.unlockRmw();
        // Replacing a whole record reads nothing, so it needs no transaction.
        if (segs.len == 1) {
            try self.putRecord(arena, namespace, segs[0], value);
            self.bumpPolicyIfDatabase(namespace);
            return;
        }
        try self.beginWriteTx();
        errdefer self.rollbackWriteTx();
        const record = (try self.getRecord(arena, namespace, segs[0])) orelse json.Value{ .object = .empty };
        try self.putRecord(arena, namespace, segs[0], try ds.insertPath(arena, record, segs[1..], value));
        try self.execSql("COMMIT");
        self.bumpPolicyIfDatabase(namespace);
    }

    pub fn insertItems(self: *SqliteStore, arena: std.mem.Allocator, namespace: [:0]const u8, records: json.ObjectMap) Error!void {
        self.lockRmw();
        defer self.unlockRmw();
        try self.beginWriteTx();
        errdefer self.rollbackWriteTx();
        for (records.keys(), records.values()) |key, value| try self.putRecord(arena, namespace, key, value);
        try self.execSql("COMMIT");
        self.bumpPolicyIfDatabase(namespace);
    }

    pub fn moveRecords(self: *SqliteStore, _: std.mem.Allocator, namespace: [:0]const u8, old: []const u8, new: ?[]const u8) Error!void {
        self.lockRmw();
        defer self.unlockRmw();
        const stmt = try self.cachedStmt(if (new == null) .records_delete else .records_move);
        defer resetStmt(stmt);
        try bindText(stmt, 1, namespace);
        try bindText(stmt, 2, old);
        if (new) |key| try bindText(stmt, 3, key);
        if (c.sqlite3_step(stmt) != c.SQLITE_DONE) return Error.BackendError;
        self.bumpPolicyIfDatabase(namespace);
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
        self.bumpPolicyIfDatabase(namespace);
        return removed;
    }

    /// Delete every job in one transaction, both KV records and migrated
    /// `job_history` rows. Totals stay, as in Moonraker.
    pub fn deleteAllHistoryJobs(self: *SqliteStore, arena: std.mem.Allocator) Error!void {
        _ = arena;
        self.lockRmw();
        defer self.unlockRmw();
        try self.beginWriteTx();
        errdefer self.rollbackWriteTx();
        try self.execSql("DELETE FROM namespace_store WHERE namespace='history'");
        // Only a migrated Moonraker database has this table.
        if (try self.hasTable("job_history")) try self.execSql("DELETE FROM job_history");
        try self.execSql("COMMIT");
    }

    fn deleteRecord(self: *SqliteStore, arena: std.mem.Allocator, namespace: [:0]const u8, segs: []const []const u8) Error!json.Value {
        const record = (try self.getRecord(arena, namespace, segs[0])) orelse return Error.KeyNotFound;
        const res = try ds.deletePath(record, segs[1..]);
        if (res.record) |new_record| {
            try self.putRecord(arena, namespace, segs[0], new_record);
        } else {
            // Removing the last shadow field must not resurrect its table row.
            if (std.mem.eql(u8, namespace, "history")) try self.deleteHistoryRow(segs[0]);
            if (std.mem.eql(u8, namespace, "history_totals") and std.mem.eql(u8, segs[0], "totals") and try self.hasTable("job_totals"))
                try self.execSql("DELETE FROM job_totals WHERE provider='history'");
            try self.deleteStoredRecord(namespace, segs[0]);
        }
        return res.removed;
    }

    pub fn listNamespaces(self: *SqliteStore, arena: std.mem.Allocator) Error![][]const u8 {
        self.lockRmw();
        defer self.unlockRmw();
        const stmt = try self.cachedStmt(.namespaces);
        defer resetStmt(stmt);
        return textRows(arena, stmt);
    }

    /// First column of every remaining row.
    fn textRows(arena: std.mem.Allocator, stmt: *c.sqlite3_stmt) Error![][]const u8 {
        var out: std.ArrayList([]const u8) = .empty;
        var rc = c.sqlite3_step(stmt);
        while (rc == c.SQLITE_ROW) : (rc = c.sqlite3_step(stmt)) try out.append(arena, try colText(arena, stmt, 0));
        if (rc != c.SQLITE_DONE) return Error.BackendError;
        return out.toOwnedSlice(arena);
    }

    /// Dump all rows of `table_name` for debug route (`get_table`), decoding `record`/`pyjson`
    /// columns and failing if rows exceed `row_cap`.
    pub fn getTable(self: *SqliteStore, arena: std.mem.Allocator, table_name: []const u8, row_cap: usize) Error![]json.Value {
        self.lockRmw();
        defer self.unlockRmw();
        if (!try self.hasTable(table_name)) return Error.TableNotFound;
        var sql: std.Io.Writer.Allocating = .init(arena);
        sql.writer.writeAll("SELECT rowid, * FROM ") catch return Error.OutOfMemory;
        writeQuotedIdent(&sql.writer, table_name) catch return Error.OutOfMemory;
        const stmt = try self.prepare(sql.written());
        defer _ = c.sqlite3_finalize(stmt);
        const Column = struct { name: []const u8, kind: enum { plain, record, pyjson } };
        const columns = try arena.alloc(Column, @intCast(c.sqlite3_column_count(stmt)));
        for (columns, 0..) |*column, i| {
            const name = c.sqlite3_column_name(stmt, @intCast(i)) orelse return Error.OutOfMemory;
            const declared = if (c.sqlite3_column_decltype(stmt, @intCast(i))) |text| std.mem.span(text) else "";
            column.* = .{
                .name = try arena.dupe(u8, std.mem.span(name)),
                .kind = if (std.ascii.eqlIgnoreCase(declared, "record")) .record else if (std.ascii.eqlIgnoreCase(declared, "pyjson")) .pyjson else .plain,
            };
        }
        const is_ns = std.ascii.eqlIgnoreCase(table_name, "namespace_store");
        var rows: std.ArrayList(json.Value) = .empty;
        var rc = c.sqlite3_step(stmt);
        while (rc == c.SQLITE_ROW) : (rc = c.sqlite3_step(stmt)) {
            if (row_cap > 0 and rows.items.len >= row_cap) return Error.BackendError;
            var row: json.ObjectMap = .empty;
            try row.ensureTotalCapacity(arena, columns.len);
            for (columns, 0..) |column, i| {
                const idx: c_int = @intCast(i);
                row.putAssumeCapacity(column.name, switch (c.sqlite3_column_type(stmt, idx)) {
                    c.SQLITE_INTEGER => .{ .integer = c.sqlite3_column_int64(stmt, idx) },
                    c.SQLITE_FLOAT => .{ .float = c.sqlite3_column_double(stmt, idx) },
                    c.SQLITE_TEXT, c.SQLITE_BLOB => switch (column.kind) {
                        .record => try decodeRecord(arena, colBytes(stmt, idx)),
                        .pyjson => try colJson(arena, stmt, idx, .null),
                        .plain => .{ .string = try arena.dupe(u8, colBytes(stmt, idx)) },
                    },
                    else => .null,
                });
            }
            // Password hashes and signing secrets never cross this API.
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
        const stmt = try self.cachedStmt(.namespace_rows);
        defer resetStmt(stmt);
        try bindText(stmt, 1, namespace);
        var obj: json.ObjectMap = .empty;
        var rc = c.sqlite3_step(stmt);
        while (rc == c.SQLITE_ROW) : (rc = c.sqlite3_step(stmt)) {
            try obj.put(arena, try colText(arena, stmt, 0), try decodeRecord(arena, colBytes(stmt, 1)));
        }
        if (rc != c.SQLITE_DONE) return Error.BackendError;
        // Merge Moonraker `job_history`/`job_totals` tables with KV records (KV shadows table rows).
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

    fn canonicalHistoryKey(key: []const u8) ?u64 {
        if (key.len < 6 or key.len > 16) return null;
        if (key.len > 6 and key[0] == '0') return null;
        var id: u64 = 0;
        for (key) |ch| {
            const digit: u64 = switch (ch) {
                '0'...'9' => ch - '0',
                'A'...'F' => ch - 'A' + 10,
                else => return null,
            };
            id = (id << 4) | digit;
        }
        return id;
    }

    fn canonicalHistoryId(key: []const u8, raw: []const u8) ?u64 {
        if (raw.len < 2 or raw[0] != '{') return null;
        return canonicalHistoryKey(key);
    }

    /// Stream canonical history page decoding selected KV values inline (no N+1 lookups);
    /// returns null on non-canonical KV entries so caller falls back to full namespace load.
    pub fn getHistoryPage(self: *SqliteStore, arena: std.mem.Allocator, page: ds.HistoryPage) Error!?[]ds.HistoryJob {
        self.lockRmw();
        defer self.unlockRmw();
        const Job = struct {
            id: u64,
            from_kv: bool,
            fn before(ascending: bool, a: @This(), b: @This()) bool {
                return if (ascending) a.id < b.id else a.id > b.id;
            }
        };
        const start = if (page.limit > 0) std.math.lossyCast(usize, page.start) else 0;
        const limit = if (page.limit > 0) std.math.lossyCast(usize, page.limit) else std.math.maxInt(usize);
        // Neither source can contribute an id past this many to the page.
        const bound = start +| limit;
        if (!try self.hasJobHistory()) {
            const keys = try self.cachedStmt(if (page.ascending) .history_keys_asc else .history_keys_desc);
            defer resetStmt(keys);
            var result: std.ArrayList(ds.HistoryJob) = .empty;
            if (page.limit > 0) try result.ensureTotalCapacity(arena, @min(limit, 1024));
            var idx: usize = 0;
            while (idx < bound) : (idx += 1) {
                switch (c.sqlite3_step(keys)) {
                    c.SQLITE_ROW => {},
                    c.SQLITE_DONE => break,
                    else => return Error.BackendError,
                }
                const key = colBytes(keys, 0);
                const raw = colBytes(keys, 1);
                if (canonicalHistoryId(key, raw) == null) return null;
                if (idx < start) continue;
                try result.append(arena, .{
                    .key = try arena.dupe(u8, key),
                    .val = try decodeRecord(arena, raw),
                });
            }
            return try result.toOwnedSlice(arena);
        }
        // Open until the page is read: in the merged job_history path, each
        // record lookup would otherwise start and end a read transaction of its own.
        const keys = try self.cachedStmt(if (page.ascending) .history_ids_asc else .history_ids_desc);
        defer resetStmt(keys);
        var jobs: std.ArrayList(Job) = .empty;
        while (jobs.items.len < bound) {
            switch (c.sqlite3_step(keys)) {
                c.SQLITE_ROW => {},
                c.SQLITE_DONE => break,
                else => return Error.BackendError,
            }
            if (c.sqlite3_column_int64(keys, 1) == 0) return null;
            const id = canonicalHistoryKey(colBytes(keys, 0)) orelse return null;
            try jobs.append(arena, .{ .id = id, .from_kv = true });
        }
        if (jobs.items.len == 0) return try self.tablePage(arena, page);
        const from_kv = jobs.items.len;
        const stmt = try self.cachedStmt(if (page.ascending) .table_ids_asc else .table_ids_desc);
        defer resetStmt(stmt);
        while (jobs.items.len - from_kv < bound) {
            switch (c.sqlite3_step(stmt)) {
                c.SQLITE_ROW => {},
                c.SQLITE_DONE => break,
                else => return Error.BackendError,
            }
            try jobs.append(arena, .{ .id = @intCast(c.sqlite3_column_int64(stmt, 0)), .from_kv = false });
        }
        std.mem.sortUnstable(Job, jobs.items, page.ascending, Job.before);
        const from = @min(start, jobs.items.len);
        const selected = jobs.items[from..][0..@min(limit, jobs.items.len - from)];
        const result = try arena.alloc(ds.HistoryJob, selected.len);
        for (selected, result) |job, *out| {
            const key = try arena.print("{X:0>6}", .{job.id});
            const val = if (job.from_kv) try self.getStoredRecord(arena, "history", key) else try self.historyJobFromTable(arena, key);
            out.* = .{ .key = key, .val = val orelse return Error.BackendError };
        }
        return result;
    }

    /// History page when only the migrated table holds jobs.
    fn tablePage(self: *SqliteStore, arena: std.mem.Allocator, page: ds.HistoryPage) Error![]ds.HistoryJob {
        const stmt = try self.cachedStmt(if (page.ascending) .table_page_asc else .table_page_desc);
        defer resetStmt(stmt);
        if (c.sqlite3_bind_int64(stmt, 1, if (page.limit > 0) page.limit else -1) != c.SQLITE_OK or
            c.sqlite3_bind_int64(stmt, 2, if (page.limit > 0) @max(0, page.start) else 0) != c.SQLITE_OK) return Error.BackendError;
        var result: std.ArrayList(ds.HistoryJob) = .empty;
        var rc = c.sqlite3_step(stmt);
        while (rc == c.SQLITE_ROW) : (rc = c.sqlite3_step(stmt)) {
            const row = (try mapJobRow(arena, stmt)) orelse return Error.BackendError;
            try result.append(arena, .{ .key = row.key, .val = row.value });
        }
        if (rc != c.SQLITE_DONE) return Error.BackendError;
        return result.toOwnedSlice(arena);
    }

    /// Zero-DOM history page with optional SQLite `since`/`before` pushdown.
    pub fn getHistoryPageRaw(self: *SqliteStore, arena: std.mem.Allocator, filter: ds.HistoryFilter) Error!ds.RawHistoryPage {
        self.lockRmw();
        defer self.unlockRmw();
        const limited = filter.limit > 0;
        const start: usize = if (limited) std.math.lossyCast(usize, filter.start) else 0;
        const limit: usize = if (limited) std.math.lossyCast(usize, filter.limit) else std.math.maxInt(usize);
        const has_filter = filter.since >= 0 or filter.before >= 0;

        if (!try self.hasJobHistory()) {
            const keys = try self.cachedStmt(if (filter.ascending) .history_keys_asc else .history_keys_desc);
            defer resetStmt(keys);
            var out: std.ArrayList(ds.RawKvJob) = .empty;
            if (limited) try out.ensureTotalCapacity(arena, @min(limit, 1024));
            var skipped: usize = 0;
            while (out.items.len < limit) {
                switch (c.sqlite3_step(keys)) {
                    c.SQLITE_ROW => {},
                    c.SQLITE_DONE => break,
                    else => return Error.BackendError,
                }
                const key = colBytes(keys, 0);
                const raw = colBytes(keys, 1);
                if (canonicalHistoryId(key, raw) == null) return .fallback;
                const end = raw_scan.skipValue(raw, 0, jv.max_value_depth) orelse return .fallback;
                if (raw_scan.skipWhitespace(raw, end) != raw.len or !std.unicode.utf8ValidateSlice(raw)) return .fallback;
                if (has_filter) {
                    if (filter.since >= 0) {
                        const st = raw_scan.findNumericField(raw, "start_time") orelse -1.0;
                        if (st <= filter.since) continue;
                    }
                    if (filter.before >= 0) {
                        const et = raw_scan.findNumericField(raw, "end_time") orelse continue;
                        if (et < 0 or et >= filter.before) continue;
                    }
                }
                if (skipped < start) {
                    skipped += 1;
                    continue;
                }
                try out.append(arena, .{
                    .key = try arena.dupe(u8, key),
                    .raw_json = try arena.dupe(u8, raw),
                });
            }
            return .{ .kv = try out.toOwnedSlice(arena) };
        }

        // Check whether any KV row shadows `job_history`; fall back to merged path if so.
        {
            const kv_check = try self.cachedStmt(.history_keys);
            defer resetStmt(kv_check);
            switch (c.sqlite3_step(kv_check)) {
                c.SQLITE_ROW => return .fallback,
                c.SQLITE_DONE => {},
                else => return Error.BackendError,
            }
        }

        const stmt = try self.cachedStmt(if (has_filter)
            (if (filter.ascending) .table_page_filtered_asc else .table_page_filtered_desc)
        else
            (if (filter.ascending) .table_page_asc else .table_page_desc));
        defer resetStmt(stmt);
        if (c.sqlite3_bind_int64(stmt, 1, if (limited) filter.limit else -1) != c.SQLITE_OK or
            c.sqlite3_bind_int64(stmt, 2, if (limited) @max(0, filter.start) else 0) != c.SQLITE_OK) return Error.BackendError;
        if (has_filter) {
            if (c.sqlite3_bind_double(stmt, 3, filter.since) != c.SQLITE_OK or
                c.sqlite3_bind_double(stmt, 4, filter.before) != c.SQLITE_OK) return Error.BackendError;
        }
        var rows: std.ArrayList(ds.RawHistoryRow) = .empty;
        if (limited) try rows.ensureTotalCapacity(arena, @min(limit, 1024));
        var rc = c.sqlite3_step(stmt);
        while (rc == c.SQLITE_ROW) : (rc = c.sqlite3_step(stmt)) {
            const jid = std.math.cast(u64, c.sqlite3_column_int64(stmt, 0)) orelse return Error.BackendError;
            const key = try arena.print("{X:0>6}", .{jid});
            const meta_raw = colBytes(stmt, 9);
            const meta_valid = meta_raw.len > 0 and blk: {
                const e = raw_scan.skipValue(meta_raw, 0, jv.max_value_depth) orelse break :blk false;
                break :blk raw_scan.skipWhitespace(meta_raw, e) == meta_raw.len and std.unicode.utf8ValidateSlice(meta_raw);
            };
            const aux_raw = colBytes(stmt, 10);
            const aux_valid = aux_raw.len > 0 and blk: {
                const e = raw_scan.skipValue(aux_raw, 0, jv.max_value_depth) orelse break :blk false;
                break :blk raw_scan.skipWhitespace(aux_raw, e) == aux_raw.len and std.unicode.utf8ValidateSlice(aux_raw);
            };
            try rows.append(arena, .{
                .job_id = key,
                .user = try colText(arena, stmt, 1),
                .filename = try colText(arena, stmt, 2),
                .status = try colText(arena, stmt, 3),
                .start_time = c.sqlite3_column_double(stmt, 4),
                .end_time = colFloat(stmt, 5),
                .print_duration = c.sqlite3_column_double(stmt, 6),
                .total_duration = c.sqlite3_column_double(stmt, 7),
                .filament_used = c.sqlite3_column_double(stmt, 8),
                .metadata_json = if (meta_valid) try arena.dupe(u8, meta_raw) else "{}",
                .auxiliary_data_json = if (aux_valid) try arena.dupe(u8, aux_raw) else "[]",
            });
        }
        if (rc != c.SQLITE_DONE) return Error.BackendError;
        return .{ .rows = try rows.toOwnedSlice(arena) };
    }

    /// Only a migrated Moonraker database has `job_history` and `job_totals`.
    fn hasTable(self: *SqliteStore, name: []const u8) Error!bool {
        const stmt = try self.cachedStmt(.table_exists);
        defer resetStmt(stmt);
        try bindText(stmt, 1, name);
        return switch (c.sqlite3_step(stmt)) {
            c.SQLITE_ROW => true,
            c.SQLITE_DONE => false,
            else => Error.BackendError,
        };
    }

    /// Cached `hasTable("job_history")`, re-checked only when `PRAGMA schema_version`
    /// changes (avoiding a `SCAN sqlite_schema` on every history page while still
    /// tracking direct-SQL `CREATE TABLE`/`DROP TABLE`). Caller holds rmw_lock.
    fn hasJobHistory(self: *SqliteStore) Error!bool {
        const stmt = try self.cachedStmt(.schema_version);
        defer resetStmt(stmt);
        if (c.sqlite3_step(stmt) != c.SQLITE_ROW) return Error.BackendError;
        const version = c.sqlite3_column_int64(stmt, 0);
        if (self.schema_version != version) {
            self.has_job_history = try self.hasTable("job_history");
            self.schema_version = version;
        }
        return self.has_job_history;
    }

    /// Add each Moonraker `job_history` row to `obj` in the `{job_id: job}`
    /// shape phobos's history component expects, unless `obj` already holds
    /// that id.
    fn mergeHistoryTable(self: *SqliteStore, arena: std.mem.Allocator, obj: *json.ObjectMap) Error!void {
        if (!try self.hasTable("job_history")) return;
        const stmt = try self.cachedStmt(.table_jobs);
        defer resetStmt(stmt);
        var rc = c.sqlite3_step(stmt);
        while (rc == c.SQLITE_ROW) : (rc = c.sqlite3_step(stmt)) {
            // Skip shadowed rows before decoding the whole job.
            const id = std.math.cast(u64, c.sqlite3_column_int64(stmt, 0)) orelse continue;
            var key: [16]u8 = undefined;
            if (obj.contains(std.mem.print(&key, "{X:0>6}", .{id}) catch unreachable)) continue;
            const row = (try mapJobRow(arena, stmt)) orelse continue;
            try obj.put(arena, row.key, row.value);
        }
        if (rc != c.SQLITE_DONE) return Error.BackendError;
    }

    /// Primary-key lookup of one job in `job_history` by 6-hex `job_key` (null if absent/invalid).
    fn historyJobFromTable(self: *SqliteStore, arena: std.mem.Allocator, job_key: []const u8) Error!?json.Value {
        const jid = jobRowId(job_key) orelse return null;
        if (!try self.hasTable("job_history")) return null;
        const stmt = try self.cachedStmt(.table_job);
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
        const stmt = try self.cachedStmt(.table_job_delete);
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
        const stmt = try self.cachedStmt(.table_totals);
        defer resetStmt(stmt);
        var job: json.ObjectMap = .empty;
        var aux: json.Array = .init(arena);
        var rc = c.sqlite3_step(stmt);
        while (rc == c.SQLITE_ROW) : (rc = c.sqlite3_step(stmt)) {
            const provider = colBytes(stmt, 0);
            const field = try colText(arena, stmt, 1);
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

    /// Fast startup probe: true when any KV or migrated history row may have
    /// `status == "in_progress"`. False lets startup skip full-history decode.
    pub fn hasInProgressHistoryJobs(self: *SqliteStore) Error!bool {
        self.lockRmw();
        defer self.unlockRmw();
        const kv = try self.prepare("SELECT 1 FROM namespace_store WHERE namespace='history' AND instr(CAST(value AS BLOB), x'696E5F70726F6772657373') > 0 LIMIT 1");
        defer _ = c.sqlite3_finalize(kv);
        const kv_rc = c.sqlite3_step(kv);
        if (kv_rc == c.SQLITE_ROW) return true;
        if (kv_rc != c.SQLITE_DONE) return Error.BackendError;
        if (!try self.hasTable("job_history")) return false;
        const tbl = try self.prepare("SELECT 1 FROM job_history WHERE status='in_progress' LIMIT 1");
        defer _ = c.sqlite3_finalize(tbl);
        const tbl_rc = c.sqlite3_step(tbl);
        if (tbl_rc == c.SQLITE_ROW) return true;
        if (tbl_rc != c.SQLITE_DONE) return Error.BackendError;
        return false;
    }

    /// Zero-DOM projection of `gcode_metadata` rows to `(filename, modified, start_time, job_id)`.
    pub fn getFileMetadataJobs(self: *SqliteStore, arena: std.mem.Allocator) Error![]ds.FileMetadataJob {
        self.lockRmw();
        defer self.unlockRmw();
        const stmt = try self.cachedStmt(.namespace_rows);
        defer resetStmt(stmt);
        try bindText(stmt, 1, "gcode_metadata");
        var out: std.ArrayList(ds.FileMetadataJob) = .empty;
        var rc = c.sqlite3_step(stmt);
        while (rc == c.SQLITE_ROW) : (rc = c.sqlite3_step(stmt)) {
            const raw = colBytes(stmt, 1);
            if (raw.len < 2 or raw[0] != '{') continue;
            var it = raw_scan.ObjectIter.init(raw, jv.max_value_depth) catch continue;
            var modified: ?f64 = null;
            var start_time: ?f64 = null;
            var job_id: ?[]const u8 = null;
            while (it.next() catch break) |entry| {
                if (entry.key_has_escape) continue;
                const val = raw[entry.val_start..entry.val_end];
                if (std.mem.eql(u8, entry.key, "modified")) {
                    const v = std.fmt.parseFloat(f64, val) catch continue;
                    if (std.math.isFinite(v)) modified = v;
                } else if (std.mem.eql(u8, entry.key, "print_start_time")) {
                    const v = std.fmt.parseFloat(f64, val) catch continue;
                    if (std.math.isFinite(v)) start_time = v;
                } else if (std.mem.eql(u8, entry.key, "job_id")) {
                    if (val.len >= 2 and val[0] == '"' and val[val.len - 1] == '"') {
                        if (std.mem.findScalar(u8, val[1 .. val.len - 1], '\\') == null) {
                            job_id = val[1 .. val.len - 1];
                        } else {
                            job_id = json.parseFromSliceLeaky([]const u8, arena, val, .{}) catch null;
                        }
                    }
                }
            }
            if (modified != null and start_time != null and job_id != null) {
                try out.append(arena, .{
                    .filename = try colText(arena, stmt, 0),
                    .modified = modified.?,
                    .start_time = start_time.?,
                    .job_id = try arena.dupe(u8, job_id.?),
                });
            }
        }
        if (rc != c.SQLITE_DONE) return Error.BackendError;
        return out.toOwnedSlice(arena);
    }

    /// Largest job id across the KV records and the migrated table, 0 when
    /// there is none. A key that is not hex is not a job id.
    pub fn getHistoryMaxJobId(self: *SqliteStore, arena: std.mem.Allocator) Error!?u64 {
        _ = arena;
        self.lockRmw();
        defer self.unlockRmw();
        var max_id: u64 = 0;
        const keys = try self.cachedStmt(.history_keys);
        defer resetStmt(keys);
        var rc = c.sqlite3_step(keys);
        while (rc == c.SQLITE_ROW) : (rc = c.sqlite3_step(keys))
            max_id = @max(max_id, std.fmt.parseInt(u64, colBytes(keys, 0), 16) catch continue);
        if (rc != c.SQLITE_DONE) return Error.BackendError;
        if (try self.hasTable("job_history")) {
            const stmt = try self.cachedStmt(.table_max_id);
            defer resetStmt(stmt);
            // An unread maximum would hand out an id that is already in use.
            if (c.sqlite3_step(stmt) != c.SQLITE_ROW) return Error.BackendError;
            max_id = @max(max_id, std.math.lossyCast(u64, c.sqlite3_column_int64(stmt, 0)));
        }
        return max_id;
    }

    // --- database.py maintenance: compact / backup / restore -------------

    fn fileSizeLocked(self: *SqliteStore) Error!i64 {
        return self.queryInt("SELECT page_count * page_size FROM pragma_page_count, pragma_page_size", &.{});
    }

    /// VACUUM the database (Moonraker `compact_database`).
    pub fn compactDatabase(self: *SqliteStore, arena: std.mem.Allocator) Error!ds.Compaction {
        _ = arena;
        self.lockRmw();
        defer self.unlockRmw();
        self.finalizeAllStmts();
        const previous = try self.fileSizeLocked();
        try self.execSql("VACUUM;");
        return .{ .previous_size = previous, .new_size = try self.fileSizeLocked() };
    }

    /// Online backup to `dest_path`: write `<name>.tmp`, verify `PRAGMA integrity_check`,
    /// fsync file + parent dir, atomic rename (see docs/BACKUP_RESTORE.md).
    pub fn backupDatabase(self: *SqliteStore, arena: std.mem.Allocator, dest_path: [:0]const u8) Error!void {
        self.lockRmw();
        defer self.unlockRmw();
        const tmp_path = try arena.printSentinel("{s}.tmp", .{dest_path}, 0);
        const cwd = std.Io.Dir.cwd();
        const removeTmp = struct {
            fn run(io: std.Io, dir: std.Io.Dir, path: [:0]const u8, label: []const u8) void {
                dir.deleteFile(io, path) catch |err| switch (err) {
                    error.FileNotFound => {},
                    else => std.log.warn("cannot remove the {s} {s}: {s}", .{ label, path, @errorName(err) }),
                };
            }
        }.run;
        removeTmp(self.io, cwd, tmp_path, "old temporary sqlite backup");
        errdefer removeTmp(self.io, cwd, tmp_path, "temporary file of a failed sqlite backup");
        {
            const dest = try openDb(tmp_path);
            defer _ = c.sqlite3_close(dest);
            // Before the backup API writes any secret into the file.
            try restrictToOwner(self.io, tmp_path);
            const backup = c.sqlite3_backup_init(dest, "main", self.db, "main") orelse return Error.BackendError;
            const rc = c.sqlite3_backup_step(backup, -1);
            const finished = c.sqlite3_backup_finish(backup);
            if (rc != c.SQLITE_DONE or finished != c.SQLITE_OK) return Error.BackendError;
            // The copy carries the source's WAL flag; publish one plain file.
            if (c.sqlite3_exec(dest, "PRAGMA journal_mode=DELETE;", null, null, null) != c.SQLITE_OK) return Error.BackendError;
            try verifyIntegrity(dest, "main");
        }
        {
            var file = cwd.openFile(self.io, tmp_path, .{ .mode = .write_only }) catch return Error.BackendError;
            defer file.close(self.io);
            file.sync(self.io) catch return Error.BackendError;
        }
        cwd.rename(tmp_path, cwd, dest_path, self.io) catch return Error.BackendError;
        dir_sync.syncDir(std.Io.Dir.path.dirname(dest_path) orelse ".", self.io) catch return Error.BackendError;
    }

    /// Fail unless `schema` passes both the B-tree and the foreign key check.
    /// integrity_check alone accepts orphans written with foreign_keys=OFF.
    fn verifyIntegrity(db: *c.sqlite3, comptime schema: []const u8) Error!void {
        const check = try prepareOn(db, "PRAGMA " ++ schema ++ ".integrity_check(1)");
        defer _ = c.sqlite3_finalize(check);
        if (c.sqlite3_step(check) != c.SQLITE_ROW) return Error.BackendError;
        if (!std.mem.eql(u8, colBytes(check, 0), "ok")) return Error.BackendError;
        const orphans = try prepareOn(db, "PRAGMA " ++ schema ++ ".foreign_key_check");
        defer _ = c.sqlite3_finalize(orphans);
        if (c.sqlite3_step(orphans) != c.SQLITE_DONE) return Error.BackendError;
    }

    /// The columns `importUsers` reads.
    const user_columns = "('username'),('password'),('created_on'),('salt'),('source'),('jwt_secret'),('jwk_id')";

    /// Moonraker tables that hold data outside `namespace_store`.
    const legacy_tables = [_]struct { name: [:0]const u8, create: [:0]const u8, read_columns: []const u8 }{
        .{
            .name = "job_history",
            .create =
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
            ,
            .read_columns = "('job_id'),('user'),('filename'),('status'),('start_time'),('end_time'),('print_duration')," ++
                "('total_duration'),('filament_used'),('metadata'),('auxiliary_data')",
        },
        .{
            .name = "job_totals",
            .create =
            \\CREATE TABLE job_totals (
            \\    provider TEXT NOT NULL,
            \\    field TEXT NOT NULL,
            \\    maximum REAL,
            \\    total REAL,
            \\    instance_id TEXT NOT NULL,
            \\    PRIMARY KEY (provider, field, instance_id)
            \\)
            ,
            .read_columns = "('provider'),('field'),('maximum'),('total')",
        },
        .{
            .name = "authorized_users",
            .create =
            \\CREATE TABLE authorized_users (
            \\    username TEXT PRIMARY KEY NOT NULL,
            \\    password TEXT NOT NULL,
            \\    created_on REAL NOT NULL,
            \\    salt TEXT NOT NULL,
            \\    source TEXT NOT NULL,
            \\    jwt_secret TEXT,
            \\    jwk_id TEXT,
            \\    groups pyjson
            \\)
            ,
            .read_columns = user_columns,
        },
    };

    /// Replace this database's contents with `src_path` (Moonraker
    /// `restore_database`) in one transaction: a refused or failed restore
    /// changes nothing.
    pub fn restoreDatabase(self: *SqliteStore, arena: std.mem.Allocator, src_path: [:0]const u8) Error!ds.RestoreInfo {
        self.lockRmw();
        defer self.unlockRmw();
        self.finalizeAllStmts();
        self.schema_version = null;
        {
            const attach = try self.prepare("ATTACH DATABASE ?1 AS backup");
            defer _ = c.sqlite3_finalize(attach);
            try bindText(attach, 1, src_path);
            if (c.sqlite3_step(attach) != c.SQLITE_DONE) return Error.BackendError;
        }
        defer self.execSql("DETACH DATABASE backup;") catch |err|
            std.log.warn("database restore: DETACH DATABASE backup failed: {s}", .{@errorName(err)});
        try verifyIntegrity(self.db, "backup");
        if (!try self.backupHasColumns("namespace_store", "('namespace'),('key'),('value')")) return Error.BackendError;
        var tables: std.ArrayList([]const u8) = .empty;
        try self.beginWriteTx();
        errdefer self.rollbackWriteTx();
        try self.execSql("DELETE FROM namespace_store;");
        try self.copyNamespaceRows("namespace_store", "backup.namespace_store");
        try tables.append(arena, "namespace_store");
        inline for (legacy_tables) |table| {
            if (try self.queryInt("SELECT count(*) FROM backup.sqlite_schema WHERE type='table' AND name=?1", &.{table.name}) != 0) {
                if (!try self.backupHasColumns(table.name, table.read_columns)) return Error.BackendError;
                if (!try self.hasTable(table.name)) try self.execSql(table.create);
                try self.execSql("DELETE FROM " ++ table.name);
                try self.copyTableByName(arena, table.name);
                try tables.append(arena, table.name);
            } else if (try self.hasTable(table.name)) {
                // Rows kept here would resurrect jobs the restore undoes.
                try self.execSql("DELETE FROM " ++ table.name);
            }
        }
        // A backup made by Moonraker has its accounts only in the table.
        try self.importUsers();
        const names = try self.prepare("SELECT DISTINCT namespace FROM namespace_store ORDER BY namespace");
        const namespaces = blk: {
            defer _ = c.sqlite3_finalize(names);
            break :blk try textRows(arena, names);
        };
        try self.execSql("COMMIT");
        _ = self.policy_gen.fetchAdd(1, .release);
        return .{ .restored_tables = try tables.toOwnedSlice(arena), .restored_namespaces = namespaces };
    }

    /// True when `backup.<table>` exists with every column in the VALUES list
    /// `columns`.
    fn backupHasColumns(self: *SqliteStore, table: []const u8, comptime columns: []const u8) Error!bool {
        return try self.queryInt("SELECT count(*) FROM (VALUES " ++ columns ++ ") " ++
            "WHERE column1 COLLATE NOCASE NOT IN (SELECT name FROM pragma_table_info(?1, 'backup'))", &.{table}) == 0;
    }

    /// Copy `backup.<table>` into empty live table by column name (drops extra backup cols,
    /// defaults live-only cols, rejects missing non-default NOT NULL cols; omits generated cols).
    fn copyTableByName(self: *SqliteStore, arena: std.mem.Allocator, table: [:0]const u8) Error!void {
        const uncopyable = try self.queryInt("SELECT count(*) FROM pragma_table_info(?1, 'main') WHERE \"notnull\" AND dflt_value IS NULL " ++
            "AND NOT (pk AND upper(type)='INTEGER') AND name COLLATE NOCASE NOT IN (SELECT name FROM pragma_table_info(?1, 'backup'))", &.{table});
        if (uncopyable != 0) return Error.BackendError;
        const columns = blk: {
            const stmt = try self.prepare("SELECT group_concat('\"' || replace(name,'\"','\"\"') || '\"') FROM pragma_table_info(?1, 'main') " ++
                "WHERE name COLLATE NOCASE IN (SELECT name FROM pragma_table_info(?1, 'backup'))");
            defer _ = c.sqlite3_finalize(stmt);
            try bindText(stmt, 1, table);
            if (c.sqlite3_step(stmt) != c.SQLITE_ROW) return Error.BackendError;
            break :blk try colText(arena, stmt, 0);
        };
        try self.execSql(try arena.printSentinel("INSERT INTO \"{s}\" ({s}) SELECT {s} FROM backup.\"{s}\"", .{ table, columns, columns, table }, 0));
    }

    fn writeQuotedIdent(w: *std.Io.Writer, name: []const u8) !void {
        try w.writeByte('"');
        for (name) |ch| {
            if (ch == '"') try w.writeByte('"');
            try w.writeByte(ch);
        }
        try w.writeByte('"');
    }

    // --- DataStore vtable adapter -----------------------------------------

    pub fn dataStore(self: *SqliteStore) ds.DataStore {
        return .{ .ctx = self, .vtable = &vtable };
    }

    /// Exposed for cross-module tests that clone-and-clear entries
    /// (e.g. forcing the namespace fallback path in history tests).
    pub const vtable: ds.VTable = ds.vtableOf(SqliteStore);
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

/// Column bytes, "" for NULL. Valid until the statement steps or resets.
fn colBytes(stmt: *c.sqlite3_stmt, idx: c_int) []const u8 {
    const ptr = c.sqlite3_column_blob(stmt, idx) orelse return "";
    return @as([*]const u8, @ptrCast(ptr))[0..@intCast(c.sqlite3_column_bytes(stmt, idx))];
}
/// `colBytes` duped into `arena`.
fn colText(arena: std.mem.Allocator, stmt: *c.sqlite3_stmt, idx: c_int) Error![]const u8 {
    return arena.dupe(u8, colBytes(stmt, idx));
}
fn colFloat(stmt: *c.sqlite3_stmt, idx: c_int) ?f64 {
    return if (c.sqlite3_column_type(stmt, idx) == c.SQLITE_NULL) null else c.sqlite3_column_double(stmt, idx);
}
/// Parse a JSON-text column into a Value, or `default` if NULL/empty/invalid.
fn colJson(arena: std.mem.Allocator, stmt: *c.sqlite3_stmt, idx: c_int, default: json.Value) Error!json.Value {
    const text = colBytes(stmt, idx);
    if (text.len == 0) return default;
    return json_parse.parseLeaky(arena, text) catch |err| switch (err) {
        error.OutOfMemory => Error.OutOfMemory,
        else => default,
    };
}

/// A `job_history` row mapped to phobos's `{job_id: job}` shape. `key` (the
/// 6-hex job id) is shared with the job object's `job_id` field: both borrow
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
    // Repeated writes and deletes reset and rebind the cached statements.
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
    // The live database holds API keys and JWT seeds, so only the owner may
    // read it, whatever the umask, like the backup staging file (see
    // backupDatabase).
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
    try testing.expectEqualStrings("wal", colBytes(stmt, 0));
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
        try seed.execSql("DROP INDEX idx_namespace_store_ns_lenkey; CREATE TABLE idx_namespace_store_ns_lenkey (x);");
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
    // A backup holds secrets, so only the owner may read it, whatever the umask.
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
    // A migrated job added after the backup must not survive the restore.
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

const moonraker_users =
    \\CREATE TABLE authorized_users (username TEXT PRIMARY KEY NOT NULL, password TEXT NOT NULL, created_on REAL NOT NULL,
    \\    salt TEXT NOT NULL, source TEXT NOT NULL, jwt_secret TEXT, jwk_id TEXT, groups pyjson);
    \\INSERT INTO authorized_users VALUES ('_API_KEY_USER_','0123456789abcdef0123456789abcdef',1700000000.5,'','moonraker',NULL,NULL,'["admin"]');
    \\INSERT INTO authorized_users VALUES ('ann "a" ü','hash',1700000001.5,'salt','moonraker','seed','kid','["admin"]');
    \\INSERT INTO authorized_users VALUES ('john.doe','hash',1.0,'','moonraker',NULL,NULL,NULL);
    \\INSERT INTO authorized_users VALUES ('a\b','hash',1.0,'','moonraker',NULL,NULL,NULL);
    \\INSERT INTO authorized_users VALUES ('new' || char(10) || 'line','hash',1.0,'','moonraker',NULL,NULL,NULL);
    \\INSERT INTO authorized_users VALUES ('blob',x'00',1.0,'','moonraker',NULL,NULL,NULL);
;

test "SqliteStore takes over Moonraker's users once" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(root);
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const path = try a.printSentinel("{s}/live.db", .{root}, 0);
    const backup = try a.printSentinel("{s}/backup.db", .{root}, 0);
    {
        var db = try SqliteStore.open(testing.io, path);
        defer db.deinit();
        try testing.expectEqual(0, (try db.getNamespace(a, "authorized_users")).object.count());
        try db.execSql(moonraker_users);
        try db.backupDatabase(a, backup);
    }
    {
        var db = try SqliteStore.open(testing.io, path);
        defer db.deinit();
        const users = (try db.getNamespace(a, "authorized_users")).object;
        try testing.expectEqual(2, users.count());
        try testing.expectEqualStrings("0123456789abcdef0123456789abcdef", users.get("_API_KEY_USER_").?.object.get("password").?.string);
        const ann = users.get("ann \"a\" ü").?.object;
        try testing.expectEqual(1700000001.5, ann.get("created_on").?.float);
        for ([_][2][]const u8{ .{ "password", "hash" }, .{ "salt", "salt" }, .{ "source", "moonraker" }, .{ "jwt_secret", "seed" }, .{ "jwk_id", "kid" } }) |field|
            try testing.expectEqualStrings(field[1], ann.get(field[0]).?.string);
        _ = try db.deleteItem(a, "authorized_users", "ann \"a\" ü");
    }
    var db = try SqliteStore.open(testing.io, path);
    defer db.deinit();
    try testing.expectEqual(1, (try db.getNamespace(a, "authorized_users")).object.count());

    // Restoring a backup made by Moonraker brings its accounts back.
    const restored = try db.restoreDatabase(a, backup);
    try testing.expectEqualStrings("authorized_users", restored.restored_tables[restored.restored_tables.len - 1]);
    try testing.expectEqual(2, (try db.getNamespace(a, "authorized_users")).object.count());
}

test "SqliteStore leaves a user table with another layout alone" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(root);
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const path = try a.printSentinel("{s}/live.db", .{root}, 0);
    for (0..2) |_| {
        var db = try SqliteStore.open(testing.io, path);
        defer db.deinit();
        try testing.expectEqual(0, (try db.getNamespace(a, "authorized_users")).object.count());
        try db.execSql("CREATE TABLE IF NOT EXISTS authorized_users (username TEXT); INSERT INTO authorized_users VALUES ('ann');");
    }
}

test "fuzz importUsers: any name is taken over whole or left out" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *testing.Smith) anyerror!void {
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            var db = try SqliteStore.open(testing.io, ":memory:");
            defer db.deinit();
            try db.execSql("CREATE TABLE authorized_users (username TEXT, password TEXT, created_on REAL, salt TEXT, source TEXT, jwt_secret TEXT, jwk_id TEXT)");
            var buf: [12]u8 = undefined;
            const name = buf[0..smith.sliceWithHash(&buf, 0)];
            for (name) |*byte| byte.* &= 0x7f;
            const stmt = try db.prepare("INSERT INTO authorized_users VALUES (?1,'p',1.5,'','moonraker',NULL,NULL)");
            defer _ = c.sqlite3_finalize(stmt);
            try SqliteStore.bindText(stmt, 1, name);
            try testing.expectEqual(c.SQLITE_DONE, c.sqlite3_step(stmt));
            try db.importUsers();
            const users = (try db.getNamespace(a, "authorized_users")).object;
            const loadable = name.len > 0 and for (name) |byte| {
                if (byte < 0x20 or byte == 0x7f or std.mem.findScalar(u8, "./\\", byte) != null) break false;
            } else true;
            try testing.expectEqual(@intFromBool(loadable), users.count());
            if (loadable) try testing.expectEqualStrings(name, users.get(name).?.object.get("username").?.string);
        }
    }.run, .{});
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

test "SqliteStore.insertItem: an unchanged record is not written again" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var db = try SqliteStore.open(testing.io, ":memory:");
    defer db.deinit();
    const changes = "SELECT total_changes()";
    for ([_]i64{ 1, 1, 2 }, [_]i64{ 1, 0, 1 }) |value, written| {
        const before = try db.queryInt(changes, &.{});
        try db.insertItem(a, "ns", "key", .{ .integer = value });
        try testing.expectEqual(before + written, try db.queryInt(changes, &.{}));
        try testing.expectEqual(value, (try db.getItem(a, "ns", "key")).?.integer);
    }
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

test "SqliteStore.getTable: rows carry their rowid and decoded JSON columns" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var db = try SqliteStore.open(testing.io, ":memory:");
    defer db.deinit();
    try createJobHistory(&db);
    const row = (try db.getTable(a, "job_history", 0))[1].object;
    try testing.expectEqual(@as(i64, 1), row.get("job_id").?.integer);
    try testing.expectEqual(@as(i64, 3), row.get("metadata").?.object.get("layers").?.integer);
    try testing.expectEqual(@as(usize, 0), row.get("auxiliary_data").?.array.items.len);
    try db.insertItem(a, "test", "k", .{ .bool = true });
    try testing.expectEqual(@as(i64, 1), (try db.getTable(a, "namespace_store", 0))[0].object.get("rowid").?.integer);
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
    try testing.expectEqualStrings("value", colBytes(stmt, 0));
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

    // Verify matching-schema restore preserves `user`/`filename` column mapping.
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
    try testing.expectEqualStrings("alice", colBytes(stmt, 1));
    try testing.expectEqualStrings("old.gcode", colBytes(stmt, 2));
    try testing.expectEqualStrings("default", colBytes(stmt, 3));
    try testing.expectEqual(c.SQLITE_DONE, c.sqlite3_step(stmt));

    // Verify by-name restore drops extra `future_col` and defaults missing `instance_id`.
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
    try testing.expectEqualStrings("mallory", colBytes(kept, 1));
    try testing.expectEqualStrings("evil.gcode", colBytes(kept, 2));
    try testing.expectEqualStrings("default", colBytes(kept, 3));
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
    for (0..2) |operation| {
        var s = try SqliteStore.open(testing.io, ":memory:");
        defer s.deinit();
        try createJobHistory(&s);
        switch (operation) {
            0 => try s.insertItem(a, "history", "000001.metadata.layers", .{ .integer = 8 }),
            1 => try testing.expectEqual(@as(i64, 3), (try s.deleteItem(a, "history", "000001.metadata.layers")).integer),
            else => unreachable,
        }
        try testing.expectEqualStrings("a.gcode", (try s.getItem(a, "history", "000001.filename")).?.string);
        const layers = try s.getItem(a, "history", "000001.metadata.layers");
        if (operation == 1) try testing.expect(layers == null) else try testing.expectEqual(@as(i64, 8), layers.?.integer);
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
    {
        var s = try SqliteStore.open(io, path);
        defer s.deinit();
        const stmt = try s.prepare("SELECT sql FROM sqlite_schema WHERE type='index' AND name='idx_namespace_store_ns_lenkey'");
        defer _ = c.sqlite3_finalize(stmt);
        try testing.expectEqual(c.SQLITE_ROW, c.sqlite3_step(stmt));
        const sql = colBytes(stmt, 0);
        try testing.expect(std.mem.find(u8, sql, "length(key)") != null);
    }
    // Opening again must not fail on the existing index (IF NOT EXISTS).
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

test "SqliteStore: job_totals without a key may repeat rows" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.Io.Dir.path.joinZ(a, &.{ try tmp.dir.realPathFileAlloc(testing.io, ".", a), "db.sqlite" });
    for (0..2) |opened| {
        var s = try SqliteStore.open(testing.io, path);
        defer s.deinit();
        if (opened == 0) try s.execSql(
            \\CREATE TABLE job_totals (provider TEXT, field TEXT, maximum REAL, total REAL);
            \\INSERT INTO job_totals VALUES ('history','total_jobs',NULL,9), ('history','total_jobs',NULL,9), ('other','reading',NULL,99);
        );
        const totals = (try s.totalsFromTable(a)).object.get("totals").?.object;
        try testing.expectEqual(@as(f64, 9), totals.get("total_jobs").?.float);
        try testing.expect(totals.get("reading") == null);
    }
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
    try s.insertItem(a, "history_totals", "totals.total_time", .{ .integer = 20 });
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
            const operation = bytes[0] % 2;
            switch (operation) {
                0 => try s.insertItem(a, "history", "000001.metadata.layers", .{ .integer = number }),
                1 => _ = try s.deleteItem(a, "history", "000001.metadata.layers"),
                else => unreachable,
            }
            try testing.expectEqualStrings("a.gcode", (try s.getItem(a, "history", "000001.filename")).?.string);
            const layers = try s.getItem(a, "history", "000001.metadata.layers");
            if (operation == 1) try testing.expect(layers == null) else try testing.expectEqual(number, layers.?.integer);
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
    // A legacy schema without the CHECKs (as an older phobos/Moonraker DB has
    // it), with one valid row and one empty-namespace row that violates a CHECK.
    {
        var legacy = try SqliteStore.open(io, path);
        try legacy.execSql("DROP TABLE namespace_store;");
        try legacy.execSql("CREATE TABLE namespace_store (namespace TEXT NOT NULL, key TEXT NOT NULL, value record NOT NULL, PRIMARY KEY (namespace, key));");
        try legacy.execSql("INSERT INTO namespace_store VALUES ('demo','k',x'717100000000000000');");
        try legacy.execSql("INSERT INTO namespace_store VALUES ('','bad',x'00');");
        legacy.deinit();
    }
    // Opening it again migrates it: the valid row survives, the empty row is
    // dropped with a warning, and the table enforces the CHECKs.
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
    // Opening it once more changes nothing (the table already has the CHECKs).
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
    // A legacy schema without a primary key can hold (namespace,key)
    // duplicates, which the rebuilt table cannot. The rebuild in open() must
    // skip the duplicate (first row wins) and not abort on its UNIQUE violation.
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
    // The rebuilt table has the primary key: a duplicate insert fails.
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
    // A table with only the CHECK on the namespace length: key and value stay
    // unchecked unless it is rebuilt, so the empty-key row must be dropped and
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
    // A table with an extra column does not have the exact legacy shape, so no
    // rebuild may silently drop that column. The table must survive open intact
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
        try s.insertItem(a, "moonraker", "file_manager.metadata_version", .{ .integer = 4 });
        try s.insertItem(a, "moonraker", "instance_id", .{ .string = "abc" });
    }
    {
        var s = try SqliteStore.open(testing.io, path);
        defer s.deinit();
        try testing.expectEqual(@as(i64, 4), (try s.getItem(a, "moonraker", "file_manager.metadata_version")).?.integer);
        const names = try s.listNamespaces(a);
        // Only "moonraker" was inserted. `len >= 1` would also accept a
        // wrong namespace (e.g. from a column-offset bug), and
        // backup/restore would then act on it.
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
    // Moonraker's dedicated history tables with a few rows.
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

    // getNamespace("history") maps the rows to {hex_job_id: job}.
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
    try testing.expectEqual(@as(f64, 150.0), totals.get("longest_job").?.float); // from the maximum column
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
    // Reordered `filename`/`user` columns (with quoted names + constraint) must restore by name, not position.
    {
        var src = try SqliteStore.open(io, try a.dupeSentinel(u8, src_path, 0));
        try src.execSql(
            \\CREATE TABLE job_history (job_id INTEGER PRIMARY KEY ASC, "filename" TEXT, [user] TEXT NOT NULL,
            \\ `status` TEXT NOT NULL, start_time REAL NOT NULL, end_time REAL,
            \\ print_duration REAL NOT NULL, total_duration REAL NOT NULL, filament_used REAL NOT NULL,
            \\ metadata pyjson, auxiliary_data pyjson NOT NULL, instance_id TEXT NOT NULL,
            \\ CONSTRAINT used CHECK (filament_used >= 0));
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
    // The backup's job_history lacks the `metadata` column that phobos reads. A
    // by-name copy would default it on every row, so restore refuses before it
    // copies and leaves the live rows untouched.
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
            // The backup is older than instance_id, which live requires NOT NULL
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
    // Fuzz restoreDatabase: errors must leave sentinel row intact; successes must stay writable/readable.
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
            var noise: [4096]u8 = undefined;
            smith.bytesWithHash(&noise, 0);
            var crafted: []u8 = &noise;
            if (smith.value(bool)) {
                crafted = try std.Io.Dir.cwd().readFileAlloc(io, src_path, a, .limited(1 << 20));
                const at = smith.valueRangeAtMostWithHash(u32, 0, @intCast(crafted.len - 1), 1);
                const span = smith.valueRangeAtMostWithHash(u32, 0, 24, 2);
                smith.bytesWithHash(crafted[at..@min(at + span, crafted.len)], 3);
                if (smith.value(bool)) crafted = crafted[0..smith.valueRangeAtMostWithHash(u32, 0, @intCast(crafted.len), 4)];
            }
            try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = crafted_path, .data = crafted });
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
