package dsql

import "base:runtime"
import "core:c"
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

// How long a call waits for another connection's lock before it returns .Busy; 0 doesn't wait.
busy_timeout_set :: proc(db: ^DB, ms: int) {
	sqlite3_busy_timeout(db.handle, c.int(ms))
}

// True between a BEGIN and its COMMIT or ROLLBACK.
transaction_active :: proc(db: ^DB) -> bool {
	return sqlite3_get_autocommit(db.handle) == 0
}

// Whether the linked SQLite lets each thread use a connection of its own.
thread_safe :: proc() -> bool {
	return sqlite3_threadsafe() != 0
}
