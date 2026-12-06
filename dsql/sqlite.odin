package dsql

import "core:c"

// The SQLite to link: the system's by default, or your own build with a path Odin can
// import, relative to this folder or in a collection: -define:DSQL_SQLITE_LIB=libs:sqlite/libsqlite3.a
SQLITE_LIB :: #config(DSQL_SQLITE_LIB, "system:sqlite3")
foreign import sqlite {SQLITE_LIB}

Sqlite :: struct {}
Stmt :: struct {}
Blob_Handle :: struct {}

SQLITE_OK :: 0
SQLITE_ERROR :: 1
SQLITE_BUSY :: 5
SQLITE_LOCKED :: 6
SQLITE_ROW :: 100
SQLITE_DONE :: 101

SQLITE_INTEGER :: 1
SQLITE_FLOAT :: 2
SQLITE_TEXT :: 3
SQLITE_BLOB :: 4
SQLITE_NULL :: 5

SQLITE_OPEN_READONLY :: 0x1
SQLITE_OPEN_READWRITE :: 0x2
SQLITE_OPEN_CREATE :: 0x4
SQLITE_OPEN_URI :: 0x40

SQLITE_PREPARE_PERSISTENT :: 0x01

SQLITE_DBCONFIG_DQS_DML :: 1013
SQLITE_DBCONFIG_DQS_DDL :: 1014

// Tells SQLite to copy bound text and blobs.
SQLITE_TRANSIENT := rawptr(~uintptr(0))

@(default_calling_convention = "c")
foreign sqlite {
	sqlite3_libversion :: proc() -> cstring ---
	sqlite3_open_v2 :: proc(filename: cstring, db: ^^Sqlite, flags: c.int, vfs: cstring) -> c.int ---
	sqlite3_close :: proc(db: ^Sqlite) -> c.int ---
	sqlite3_close_v2 :: proc(db: ^Sqlite) -> c.int ---
	sqlite3_db_config :: proc(db: ^Sqlite, op: c.int, #c_vararg args: ..any) -> c.int ---
	sqlite3_extended_result_codes :: proc(db: ^Sqlite, onoff: c.int) -> c.int ---
	sqlite3_busy_timeout :: proc(db: ^Sqlite, ms: c.int) -> c.int ---
	sqlite3_errmsg :: proc(db: ^Sqlite) -> cstring ---
	sqlite3_errstr :: proc(code: c.int) -> cstring ---
	sqlite3_extended_errcode :: proc(db: ^Sqlite) -> c.int ---
	sqlite3_exec :: proc(db: ^Sqlite, sql: cstring, cb: rawptr, arg: rawptr, err: ^cstring) -> c.int ---
	sqlite3_free :: proc(p: rawptr) ---
	sqlite3_last_insert_rowid :: proc(db: ^Sqlite) -> i64 ---
	sqlite3_changes64 :: proc(db: ^Sqlite) -> i64 ---
	sqlite3_get_autocommit :: proc(db: ^Sqlite) -> c.int ---

	sqlite3_prepare_v3 :: proc(db: ^Sqlite, sql: [^]u8, n: c.int, flags: c.uint, stmt: ^^Stmt, tail: ^[^]u8) -> c.int ---
	sqlite3_step :: proc(s: ^Stmt) -> c.int ---
	sqlite3_reset :: proc(s: ^Stmt) -> c.int ---
	sqlite3_finalize :: proc(s: ^Stmt) -> c.int ---
	sqlite3_clear_bindings :: proc(s: ^Stmt) -> c.int ---
	sqlite3_stmt_busy :: proc(s: ^Stmt) -> c.int ---
	sqlite3_sql :: proc(s: ^Stmt) -> cstring ---

	sqlite3_bind_parameter_count :: proc(s: ^Stmt) -> c.int ---
	sqlite3_bind_parameter_name :: proc(s: ^Stmt, i: c.int) -> cstring ---
	sqlite3_bind_null :: proc(s: ^Stmt, i: c.int) -> c.int ---
	sqlite3_bind_int64 :: proc(s: ^Stmt, i: c.int, v: i64) -> c.int ---
	sqlite3_bind_double :: proc(s: ^Stmt, i: c.int, v: f64) -> c.int ---
	sqlite3_bind_text :: proc(s: ^Stmt, i: c.int, text: [^]u8, n: c.int, destructor: rawptr) -> c.int ---
	sqlite3_bind_blob :: proc(s: ^Stmt, i: c.int, data: rawptr, n: c.int, destructor: rawptr) -> c.int ---

	sqlite3_column_count :: proc(s: ^Stmt) -> c.int ---
	sqlite3_column_name :: proc(s: ^Stmt, i: c.int) -> cstring ---
	sqlite3_column_type :: proc(s: ^Stmt, i: c.int) -> c.int ---
	sqlite3_column_int64 :: proc(s: ^Stmt, i: c.int) -> i64 ---
	sqlite3_column_double :: proc(s: ^Stmt, i: c.int) -> f64 ---
	sqlite3_column_text :: proc(s: ^Stmt, i: c.int) -> [^]u8 ---
	sqlite3_column_blob :: proc(s: ^Stmt, i: c.int) -> rawptr ---
	sqlite3_column_bytes :: proc(s: ^Stmt, i: c.int) -> c.int ---

	sqlite3_blob_open :: proc(db: ^Sqlite, schema, table, column: cstring, row: i64, flags: c.int, blob: ^^Blob_Handle) -> c.int ---
	sqlite3_blob_bytes :: proc(blob: ^Blob_Handle) -> c.int ---
	sqlite3_blob_read :: proc(blob: ^Blob_Handle, data: rawptr, n: c.int, offset: c.int) -> c.int ---
	sqlite3_blob_close :: proc(blob: ^Blob_Handle) -> c.int ---
}
