package dsql

import "base:runtime"
import "core:c"
import "core:fmt"
import "core:log"
import "core:strings"

// One connection and its compiled statements. Use a DB from one thread at a time: give each
// thread its own.
DB :: struct {
	handle:     ^Sqlite,
	allocator:  runtime.Allocator,
	stmts:      map[string]^Cached,
	cache_size: int,
	clock:      u64,
	// How many statements were compiled, cached or not.
	prepares:   int,
}

@(private)
Cached :: struct {
	sql:       string,
	stmt:      ^Stmt,
	last_used: u64,
	plans:     [dynamic]Plan,
}

// Opens or creates the database at path (":memory:" keeps nothing). Pragmas such as
// journal_mode and foreign_keys are the caller's: run them with exec.
open :: proc(
	path: string,
	read_only := false,
	busy_ms := 2000,
	cache_size := 256,
	allocator := context.allocator,
	loc := #caller_location,
) -> (
	db: ^DB,
	ok: bool,
) {
	flags: c.int = SQLITE_OPEN_READONLY if read_only else SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE
	handle: ^Sqlite
	file := strings.clone_to_cstring(path, context.temp_allocator)
	if sqlite3_open_v2(file, &handle, flags | SQLITE_OPEN_URI, nil) != SQLITE_OK {
		log.errorf("dsql: can't open %s: %s", path, sqlite3_errmsg(handle), location = loc)
		sqlite3_close_v2(handle)
		return nil, false
	}

	sqlite3_extended_result_codes(handle, 1)
	// "x" names a column, never a string, even where the SQLite was built to allow it.
	sqlite3_db_config(handle, SQLITE_DBCONFIG_DQS_DML, c.int(0), (^c.int)(nil))
	sqlite3_db_config(handle, SQLITE_DBCONFIG_DQS_DDL, c.int(0), (^c.int)(nil))
	if busy_ms > 0 do sqlite3_busy_timeout(handle, c.int(busy_ms))

	db = new(DB, allocator)
	db.handle = handle
	db.allocator = allocator
	db.stmts = make(map[string]^Cached, allocator)
	db.cache_size = cache_size
	return db, true
}

// Finalizes the cached statements and closes the connection. Close every Rows first.
close :: proc(db: ^DB, loc := #caller_location) -> bool {
	if db == nil do return true

	for _, entry in db.stmts do cached_free(db, entry)
	delete(db.stmts)

	ok := true
	if sqlite3_close(db.handle) != SQLITE_OK {
		log.errorf("dsql: can't close: %s", sqlite3_errmsg(db.handle), location = loc)
		sqlite3_close_v2(db.handle)
		ok = false
	}

	free(db, db.allocator)
	return ok
}

// Rows the last INSERT, UPDATE or DELETE changed.
changes :: proc(db: ^DB) -> int {
	return int(sqlite3_changes64(db.handle))
}

// Compiled statements kept for reuse.
cached_count :: proc(db: ^DB) -> int {
	return len(db.stmts)
}

// The kept statement for sql, compiling it the first time. While the kept one is stepping
// (a cursor still open on it), a spare is compiled and cached is nil.
@(private)
statement :: proc(
	db: ^DB,
	sql: string,
	loc: runtime.Source_Code_Location,
) -> (
	stmt: ^Stmt,
	cached: ^Cached,
	ok: bool,
) {
	db.clock += 1

	if entry, found := db.stmts[sql]; found {
		if sqlite3_stmt_busy(entry.stmt) == 0 {
			entry.last_used = db.clock
			return entry.stmt, entry, true
		}

		stmt = prepare(db, sql, 0, loc) or_return
		return stmt, nil, true
	}

	if db.cache_size <= 0 {
		stmt = prepare(db, sql, 0, loc) or_return
		return stmt, nil, true
	}

	stmt = prepare(db, sql, SQLITE_PREPARE_PERSISTENT, loc) or_return
	if len(db.stmts) >= db.cache_size do evict_oldest(db)

	entry := new(Cached, db.allocator)
	entry.sql = strings.clone(sql, db.allocator)
	entry.stmt = stmt
	entry.last_used = db.clock
	entry.plans = make([dynamic]Plan, db.allocator)
	db.stmts[entry.sql] = entry
	return stmt, entry, true
}

@(private)
prepare :: proc(db: ^DB, sql: string, flags: c.uint, loc: runtime.Source_Code_Location) -> (stmt: ^Stmt, ok: bool) {
	if len(sql) == 0 do bug(loc, "dsql: the SQL is empty")

	tail: [^]u8
	result := sqlite3_prepare_v3(db.handle, raw_data(sql), c.int(len(sql)), flags, &stmt, &tail)
	if result != SQLITE_OK {
		// SQLITE_ERROR is the SQL itself: a typo, a table or column that doesn't exist.
		if result & 0xff == SQLITE_ERROR do bug(loc, "dsql: %s\n%s", sqlite3_errmsg(db.handle), sql)
		return nil, fail(db, sql, loc)
	}

	if stmt == nil do bug(loc, "dsql: the SQL holds no statement\n%s", sql)

	db.prepares += 1
	used := int(uintptr(tail) - uintptr(raw_data(sql)))
	if strings.trim_space(sql[used:]) != "" {
		sqlite3_finalize(stmt)
		bug(loc, "dsql: one statement per call; run several with exec_script\n%s", sql)
	}

	return stmt, true
}

// Rewinds a kept statement for its next use, or frees a spare.
@(private)
release :: proc(stmt: ^Stmt, cached: ^Cached) {
	if cached != nil {
		sqlite3_reset(stmt)
		sqlite3_clear_bindings(stmt)
	} else {
		sqlite3_finalize(stmt)
	}
}

@(private)
evict_oldest :: proc(db: ^DB) {
	oldest: ^Cached
	for _, entry in db.stmts {
		if sqlite3_stmt_busy(entry.stmt) != 0 do continue
		if oldest == nil || entry.last_used < oldest.last_used do oldest = entry
	}

	if oldest == nil do return

	delete_key(&db.stmts, oldest.sql)
	cached_free(db, oldest)
}

@(private)
cached_free :: proc(db: ^DB, entry: ^Cached) {
	sqlite3_finalize(entry.stmt)
	for plan in entry.plans do delete(plan.targets, db.allocator)
	delete(entry.plans)
	delete(entry.sql, db.allocator)
	free(entry, db.allocator)
}

// Logs SQLite's last error with the SQL and the caller, and returns false.
@(private)
fail :: proc(db: ^DB, sql: string, loc: runtime.Source_Code_Location) -> bool {
	log.errorf("dsql: %s\n\t%s", sqlite3_errmsg(db.handle), strings.trim_space(sql), location = loc)
	return false
}

// A mistake in the calling code, not a state to recover from.
@(private)
bug :: proc(loc: runtime.Source_Code_Location, format: string, args: ..any) -> ! {
	panic(fmt.tprintf(format, ..args), loc)
}
