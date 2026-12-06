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
	statements: map[string]^Cached,
	cache_size: int,
	clock:      u64,
	// How many statements were compiled, cached or not.
	prepares:   int,
}

@(private)
Cached :: struct {
	sql:       string,
	statement: ^Stmt,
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
	err: Error,
) {
	flags: c.int = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE
	if read_only do flags = SQLITE_OPEN_READONLY

	handle: ^Sqlite
	path_cstring := strings.clone_to_cstring(path, context.temp_allocator)
	code := sqlite3_open_v2(path_cstring, &handle, flags | SQLITE_OPEN_URI, nil)
	if code != SQLITE_OK {
		log.errorf("dsql: can't open %s: %s", path, sqlite3_errmsg(handle), location = loc)
		sqlite3_close_v2(handle)
		return nil, error_from_code(code)
	}

	sqlite3_extended_result_codes(handle, 1)
	// "x" names a column, never a string, even where the SQLite was built to allow it.
	sqlite3_db_config(handle, SQLITE_DBCONFIG_DQS_DML, c.int(0), (^c.int)(nil))
	sqlite3_db_config(handle, SQLITE_DBCONFIG_DQS_DDL, c.int(0), (^c.int)(nil))
	if busy_ms > 0 do sqlite3_busy_timeout(handle, c.int(busy_ms))

	db = new(DB, allocator)
	db.handle = handle
	db.allocator = allocator
	db.statements = make(map[string]^Cached, allocator)
	db.cache_size = cache_size
	return db, .None
}

// Finalizes the cached statements and closes the connection. Close every Rows first.
close :: proc(db: ^DB, loc := #caller_location) -> Error {
	if db == nil do return .None

	for _, entry in db.statements do cached_free(db, entry)
	delete(db.statements)

	err := Error.None
	code := sqlite3_close(db.handle)
	if code != SQLITE_OK {
		err = error_report(db, code, "", loc)
		sqlite3_close_v2(db.handle)
	}

	free(db, db.allocator)
	return err
}

// Rows the last INSERT, UPDATE or DELETE changed.
changes :: proc(db: ^DB) -> int {
	return int(sqlite3_changes64(db.handle))
}

// Compiled statements kept for reuse.
cached_count :: proc(db: ^DB) -> int {
	return len(db.statements)
}

// The kept statement for sql, compiling it the first time. While the kept one is stepping
// (a cursor still open on it), a spare is compiled and cached is nil.
@(private)
statement_get :: proc(
	db: ^DB,
	sql: string,
	loc: runtime.Source_Code_Location,
) -> (
	statement: ^Stmt,
	cached: ^Cached,
	err: Error,
) {
	db.clock += 1

	if entry, found := db.statements[sql]; found {
		if sqlite3_stmt_busy(entry.statement) == 0 {
			entry.last_used = db.clock
			return entry.statement, entry, .None
		}

		statement = statement_prepare(db, sql, 0, loc) or_return
		return statement, nil, .None
	}

	if db.cache_size <= 0 {
		statement = statement_prepare(db, sql, 0, loc) or_return
		return statement, nil, .None
	}

	statement = statement_prepare(db, sql, SQLITE_PREPARE_PERSISTENT, loc) or_return
	if len(db.statements) >= db.cache_size {
		cached_evict_oldest(db)
	}

	entry := new(Cached, db.allocator)
	entry.sql = strings.clone(sql, db.allocator)
	entry.statement = statement
	entry.last_used = db.clock
	entry.plans = make([dynamic]Plan, db.allocator)
	db.statements[entry.sql] = entry
	return statement, entry, .None
}

@(private)
statement_prepare :: proc(
	db: ^DB,
	sql: string,
	flags: c.uint,
	loc: runtime.Source_Code_Location,
) -> (
	statement: ^Stmt,
	err: Error,
) {
	if len(sql) == 0 do bug(loc, "dsql: the SQL is empty")

	tail: [^]u8
	code := sqlite3_prepare_v3(db.handle, raw_data(sql), c.int(len(sql)), flags, &statement, &tail)
	if code != SQLITE_OK {
		// SQLITE_ERROR is the SQL itself: a typo, a table or column that doesn't exist.
		if code & 0xff == SQLITE_ERROR {
			bug(loc, "dsql: %s\n%s", sqlite3_errmsg(db.handle), sql)
		}
		return nil, error_report(db, code, sql, loc)
	}

	if statement == nil do bug(loc, "dsql: the SQL holds no statement\n%s", sql)

	db.prepares += 1
	used_len := int(uintptr(tail) - uintptr(raw_data(sql)))
	if strings.trim_space(sql[used_len:]) != "" {
		sqlite3_finalize(statement)
		bug(loc, "dsql: one statement per call; run several with exec_script\n%s", sql)
	}

	return statement, .None
}

// Rewinds a kept statement for its next use, or frees a spare.
@(private)
statement_release :: proc(statement: ^Stmt, cached: ^Cached) {
	if cached != nil {
		sqlite3_reset(statement)
		sqlite3_clear_bindings(statement)
	} else {
		sqlite3_finalize(statement)
	}
}

@(private)
cached_evict_oldest :: proc(db: ^DB) {
	oldest: ^Cached
	for _, entry in db.statements {
		if sqlite3_stmt_busy(entry.statement) != 0 do continue

		if oldest == nil || entry.last_used < oldest.last_used {
			oldest = entry
		}
	}

	if oldest == nil do return

	delete_key(&db.statements, oldest.sql)
	cached_free(db, oldest)
}

@(private)
cached_free :: proc(db: ^DB, entry: ^Cached) {
	sqlite3_finalize(entry.statement)
	for plan in entry.plans {
		delete(plan.targets, db.allocator)
	}
	delete(entry.plans)
	delete(entry.sql, db.allocator)
	free(entry, db.allocator)
}

// A mistake in the calling code, not a state to recover from.
@(private)
bug :: proc(loc: runtime.Source_Code_Location, format: string, args: ..any) -> ! {
	panic(fmt.tprintf(format, ..args), loc)
}
