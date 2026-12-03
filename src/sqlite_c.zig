// Raw C bindings to SQLite 3.54.1 (translated from vendor/sqlite/sqlite3.h)
// plus tiny ergonomic helpers so `src/db.zig` stays clean Zig.

const std = @import("std");

pub const Sqlite3 = opaque {};
pub const Stmt = opaque {};

pub const OK: c_int = 0;
pub const ROW: c_int = 100;
pub const DONE: c_int = 101;
pub const NULL: c_int = 5;

/// Tells SQLite to immediately make its own copy of a bound string/blob (`SQLITE_TRANSIENT`).
pub const TRANSIENT: isize = -1;

// --- Raw SQLite3 C API ---

pub extern "c" fn sqlite3_open(filename: [*:0]const u8, ppDb: *?*Sqlite3) c_int;
pub extern "c" fn sqlite3_close(db: *Sqlite3) c_int;
pub extern "c" fn sqlite3_errmsg(db: *Sqlite3) [*:0]const u8;
pub extern "c" fn sqlite3_last_insert_rowid(db: *Sqlite3) i64;
pub extern "c" fn sqlite3_changes(db: *Sqlite3) c_int;

pub extern "c" fn sqlite3_exec(
    db: *Sqlite3,
    sql: [*:0]const u8,
    callback: ?*const anyopaque,
    arg: ?*anyopaque,
    errmsg: ?*?[*:0]u8,
) c_int;
pub extern "c" fn sqlite3_free(ptr: ?*anyopaque) void;

pub extern "c" fn sqlite3_prepare_v2(
    db: *Sqlite3,
    zSql: [*]const u8,
    nByte: c_int,
    ppStmt: *?*Stmt,
    pzTail: ?*?[*:0]const u8,
) c_int;
pub extern "c" fn sqlite3_step(stmt: *Stmt) c_int;
pub extern "c" fn sqlite3_finalize(stmt: *Stmt) c_int;

pub extern "c" fn sqlite3_bind_text(
    stmt: *Stmt,
    idx: c_int,
    val: [*]const u8,
    n: c_int,
    destructor: isize,
) c_int;
pub extern "c" fn sqlite3_bind_int64(stmt: *Stmt, idx: c_int, val: i64) c_int;
pub extern "c" fn sqlite3_bind_null(stmt: *Stmt, idx: c_int) c_int;

pub extern "c" fn sqlite3_column_text(stmt: *Stmt, col: c_int) ?[*]const u8;
pub extern "c" fn sqlite3_column_bytes(stmt: *Stmt, col: c_int) c_int;
pub extern "c" fn sqlite3_column_int64(stmt: *Stmt, col: c_int) i64;
pub extern "c" fn sqlite3_column_type(stmt: *Stmt, col: c_int) c_int;

// --- Small Zig convenience wrappers ---

/// Run one or more SQL statements that don't return rows (DDL, PRAGMAs, etc.).
pub fn exec(db: *Sqlite3, sql: [*:0]const u8) !void {
    var err_msg: ?[*:0]u8 = null;
    if (sqlite3_exec(db, sql, null, null, &err_msg) != OK) {
        if (err_msg) |msg| {
            std.debug.print("SQLite error: {s}\n", .{msg});
            sqlite3_free(msg);
        }
        return error.SqliteError;
    }
}

/// Prepare a parameterized SQL statement (`?1`, `?2`, ...). Caller must call `finalize`.
pub fn prepare(db: *Sqlite3, sql: []const u8) !*Stmt {
    var stmt: ?*Stmt = null;
    if (sqlite3_prepare_v2(db, sql.ptr, @intCast(sql.len), &stmt, null) != OK) {
        std.debug.print("SQLite prepare error: {s}\n", .{sqlite3_errmsg(db)});
        return error.SqliteError;
    }
    return stmt.?;
}

/// Bind a Zig string slice to 1-based parameter `idx` (`?1`, `?2`, ...).
pub fn bindText(stmt: *Stmt, idx: c_int, text: []const u8) !void {
    if (sqlite3_bind_text(stmt, idx, text.ptr, @intCast(text.len), TRANSIENT) != OK) {
        return error.SqliteError;
    }
}

/// Bind an optional string (or SQL NULL) to parameter `idx`.
pub fn bindOptText(stmt: *Stmt, idx: c_int, opt: ?[]const u8) !void {
    if (opt) |text| {
        try bindText(stmt, idx, text);
    } else if (sqlite3_bind_null(stmt, idx) != OK) {
        return error.SqliteError;
    }
}

/// Bind an optional i64 (or SQL NULL) to parameter `idx`.
pub fn bindOptInt(stmt: *Stmt, idx: c_int, opt: ?i64) !void {
    const rc = if (opt) |v| sqlite3_bind_int64(stmt, idx, v) else sqlite3_bind_null(stmt, idx);
    if (rc != OK) return error.SqliteError;
}

/// Read a 0-based TEXT column from the current row as a Zig slice (valid until next `step`/`finalize`).
pub fn columnText(stmt: *Stmt, col: c_int) []const u8 {
    const ptr = sqlite3_column_text(stmt, col) orelse return "";
    const len: usize = @intCast(sqlite3_column_bytes(stmt, col));
    return ptr[0..len];
}

/// Read a 0-based nullable INTEGER column from the current row.
pub fn columnOptInt(stmt: *Stmt, col: c_int) ?i64 {
    if (sqlite3_column_type(stmt, col) == NULL) return null;
    return sqlite3_column_int64(stmt, col);
}
