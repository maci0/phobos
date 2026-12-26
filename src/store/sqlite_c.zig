//! Minimal hand-declared bindings for the vendored SQLite amalgamation
//! (vendor/sqlite/sqlite3.c, 3.54.1). Only the symbols the DataStore backend
//! needs are declared here, keeping cross-compilation simple without `@cImport`.
//! Built with SQLITE_OMIT_AUTOINIT, so `sqlite3_initialize` must be called once
//! before use.

pub const sqlite3 = opaque {};
pub const sqlite3_stmt = opaque {};
pub const sqlite3_backup = opaque {};

// Result codes.
pub const SQLITE_OK: c_int = 0;
pub const SQLITE_ROW: c_int = 100;
pub const SQLITE_DONE: c_int = 101;

pub const SQLITE_NULL: c_int = 5;

// open flags.
pub const SQLITE_OPEN_READWRITE: c_int = 0x00000002;
pub const SQLITE_OPEN_CREATE: c_int = 0x00000004;
pub const SQLITE_OPEN_FULLMUTEX: c_int = 0x00010000;

// Storage classes (sqlite3_column_type).
pub const SQLITE_INTEGER: c_int = 1;
pub const SQLITE_FLOAT: c_int = 2;
pub const SQLITE_TEXT: c_int = 3;
pub const SQLITE_BLOB: c_int = 4;
/// bind_* destructor: the value outlives the binding, so SQLite need not copy it.
pub const SQLITE_STATIC: ?*const anyopaque = null;

pub const SQLITE_CONFIG_MALLOC: c_int = 4;

pub const sqlite3_mem_methods = extern struct {
    xMalloc: *const fn (c_int) callconv(.c) ?*anyopaque,
    xFree: *const fn (?*anyopaque) callconv(.c) void,
    xRealloc: *const fn (?*anyopaque, c_int) callconv(.c) ?*anyopaque,
    xSize: *const fn (?*anyopaque) callconv(.c) c_int,
    xRoundup: *const fn (c_int) callconv(.c) c_int,
    xInit: *const fn (?*anyopaque) callconv(.c) c_int,
    xShutdown: *const fn (?*anyopaque) callconv(.c) void,
    pAppData: ?*anyopaque = null,
};

pub extern "c" fn sqlite3_config(op: c_int, ...) c_int;
pub extern "c" fn sqlite3_initialize() c_int;
pub extern "c" fn sqlite3_open_v2(filename: [*:0]const u8, ppDb: *?*sqlite3, flags: c_int, zVfs: ?[*:0]const u8) c_int;
pub extern "c" fn sqlite3_close(db: ?*sqlite3) c_int;
pub extern "c" fn sqlite3_db_release_memory(db: ?*sqlite3) c_int;
pub extern "c" fn sqlite3_exec(db: ?*sqlite3, sql: [*:0]const u8, cb: ?*const anyopaque, arg: ?*anyopaque, errmsg: ?*?[*:0]u8) c_int;

pub extern "c" fn sqlite3_prepare_v2(db: ?*sqlite3, zSql: [*]const u8, nByte: c_int, ppStmt: *?*sqlite3_stmt, pzTail: ?*?[*:0]const u8) c_int;
pub extern "c" fn sqlite3_finalize(stmt: ?*sqlite3_stmt) c_int;
pub extern "c" fn sqlite3_step(stmt: ?*sqlite3_stmt) c_int;
pub extern "c" fn sqlite3_reset(stmt: ?*sqlite3_stmt) c_int;
pub extern "c" fn sqlite3_clear_bindings(stmt: ?*sqlite3_stmt) c_int;

pub extern "c" fn sqlite3_bind_text(stmt: ?*sqlite3_stmt, idx: c_int, text: [*]const u8, n: c_int, destructor: ?*const anyopaque) c_int;
pub extern "c" fn sqlite3_bind_blob(stmt: ?*sqlite3_stmt, idx: c_int, blob: ?*const anyopaque, n: c_int, destructor: ?*const anyopaque) c_int;
pub extern "c" fn sqlite3_bind_int64(stmt: ?*sqlite3_stmt, idx: c_int, value: i64) c_int;
pub extern "c" fn sqlite3_bind_double(stmt: ?*sqlite3_stmt, idx: c_int, value: f64) c_int;

pub extern "c" fn sqlite3_column_decltype(stmt: ?*sqlite3_stmt, iCol: c_int) ?[*:0]const u8;
pub extern "c" fn sqlite3_column_bytes(stmt: ?*sqlite3_stmt, iCol: c_int) c_int;
pub extern "c" fn sqlite3_column_type(stmt: ?*sqlite3_stmt, iCol: c_int) c_int;
pub extern "c" fn sqlite3_column_blob(stmt: ?*sqlite3_stmt, iCol: c_int) ?*const anyopaque;
pub extern "c" fn sqlite3_column_text(stmt: ?*sqlite3_stmt, iCol: c_int) ?[*:0]const u8;
pub extern "c" fn sqlite3_column_int64(stmt: ?*sqlite3_stmt, iCol: c_int) i64;
pub extern "c" fn sqlite3_column_double(stmt: ?*sqlite3_stmt, iCol: c_int) f64;
pub extern "c" fn sqlite3_column_count(stmt: ?*sqlite3_stmt) c_int;
pub extern "c" fn sqlite3_column_name(stmt: ?*sqlite3_stmt, iCol: c_int) ?[*:0]const u8;

pub extern "c" fn sqlite3_backup_init(dest: ?*sqlite3, destName: [*:0]const u8, source: ?*sqlite3, sourceName: [*:0]const u8) ?*sqlite3_backup;
pub extern "c" fn sqlite3_backup_step(backup: ?*sqlite3_backup, nPage: c_int) c_int;
pub extern "c" fn sqlite3_backup_finish(backup: ?*sqlite3_backup) c_int;
