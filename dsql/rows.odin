package dsql

import "base:runtime"

// A cursor over a query's rows, for results too big to hold at once.
Rows :: struct {
	db:        ^DB,
	statement: ^Stmt,
	cached:    ^Cached,
	sql:       string,
	loc:       runtime.Source_Code_Location,
	plan:      Plan,
	spare:     bool,
	// Set when a step or a scan failed; rows_next stops and rows_close returns it.
	err:       Error,
	done:      bool,
}

// Starts a query to step through with rows_next and rows_scan.
//
// 	rows := dsql.rows_open(db, query, project) or_return
// 	defer dsql.rows_close(&rows)
//
// 	frame: struct {id: i64, html: string}
// 	for dsql.rows_next(&rows) {
// 		dsql.rows_scan(&rows, &frame) or_break
// 	}
// 	return rows.err
rows_open :: proc(db: ^DB, sql: string, args: ..any, loc := #caller_location) -> (rows: Rows, err: Error) {
	statement, cached := statement_get(db, sql, loc) or_return
	bind_positional(statement, args, loc)

	rows = Rows {
		db        = db,
		statement = statement,
		cached    = cached,
		sql       = sql,
		loc       = loc,
	}
	return rows, .None
}

// Moves to the next row; false at the end or when it failed (rows.err).
rows_next :: proc(rows: ^Rows) -> bool {
	if rows.done || rows.statement == nil {
		return false
	}

	switch code := sqlite3_step(rows.statement); code {
	case SQLITE_ROW:
		return true
	case SQLITE_DONE:
		rows.done = true
	case:
		rows.done = true
		rows.err = error_report(rows.db, code, rows.sql, rows.loc)
	}
	return false
}

// Fills dest from the current row. Text and blobs point into SQLite and last until the next
// rows_next: clone what you keep. .Scan when the row doesn't fit, which also ends the loop.
rows_scan :: proc(rows: ^Rows, dest: ^$T, loc := #caller_location) -> Error {
	if rows.plan.type != T {
		if rows.spare {
			delete(rows.plan.targets, rows.db.allocator)
		}

		plan, spare, err := plan_find(rows.db, rows.statement, rows.cached, T, rows.sql, loc)
		rows.plan = plan
		rows.spare = spare
		if err != .None {
			rows.err = err
			rows.done = true
			return err
		}
	}

	err := row_check(rows.statement, rows.plan, rows.sql, loc)
	if err != .None {
		rows.err = err
		rows.done = true
		return err
	}

	row_write(rows.statement, rows.plan, dest, {}, false)
	return .None
}

// Ends the query, returning the error a step met.
rows_close :: proc(rows: ^Rows) -> Error {
	if rows.statement != nil {
		statement_release(rows.statement, rows.cached)
		if rows.spare {
			delete(rows.plan.targets, rows.db.allocator)
		}
	}

	rows.statement = nil
	rows.done = true
	return rows.err
}
