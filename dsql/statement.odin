#+private
package dsql

import "base:runtime"
import "core:c"
import "core:strings"

Cached :: struct {
	sql:       string,
	statement: ^Stmt,
	last_used: u64,
	plans:     [dynamic]Plan,
}

// The kept statement for sql, compiling it the first time. While the kept one is stepping
// (a cursor still open on it), a spare is compiled and cached is nil.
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
statement_release :: proc(statement: ^Stmt, cached: ^Cached) {
	if cached != nil {
		sqlite3_reset(statement)
		sqlite3_clear_bindings(statement)
	} else {
		sqlite3_finalize(statement)
	}
}

// Steps to the end, skipping any rows.
statement_run :: proc(db: ^DB, statement: ^Stmt, sql: string, loc: runtime.Source_Code_Location) -> Error {
	for {
		switch code := sqlite3_step(statement); code {
		case SQLITE_ROW:
		case SQLITE_DONE:
			return .None
		case:
			return error_report(db, code, sql, loc)
		}
	}
}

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

cached_free :: proc(db: ^DB, entry: ^Cached) {
	sqlite3_finalize(entry.statement)
	for plan in entry.plans {
		delete(plan.targets, db.allocator)
	}
	delete(entry.plans)
	delete(entry.sql, db.allocator)
	free(entry, db.allocator)
}
