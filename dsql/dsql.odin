/*
sqlx for Odin, SQLite only. Reads fill structs by column name with core:reflect; writes bind
arguments to ? in order, or struct fields to :name.

	theme: Theme
	if !dsql.get(db, &theme, `SELECT id, name FROM themes WHERE id = ?`, id) do return

	pages: [dynamic]Page
	dsql.select(db, &pages, `SELECT id, name FROM pages WHERE project = ?`, project)

	dsql.named_exec(db, `UPDATE pages SET name = :name WHERE id = :id`, page)

A failure (busy, a constraint, a full disk) is logged with the SQL and the caller, and the
call returns false. A mistake in the calling code (bad SQL, wrong arguments, a column with no
field, NULL into a field that isn't a Maybe) panics.
*/
package dsql

import "base:runtime"
import "core:log"
import "core:strings"

// Fills dest from the first row. false when there's no row or it failed; dest is left alone
// then. Text and blobs are copied into allocator. dest is a struct, whose fields take the
// columns of their name, or a single value like i64 or string, which takes the only column.
get :: proc(
	db: ^DB,
	dest: ^$T,
	sql: string,
	args: ..any,
	allocator := context.allocator,
	loc := #caller_location,
) -> bool {
	stmt, cached := statement(db, sql, loc) or_return
	defer release(stmt, cached)

	bind_positional(stmt, args, loc)
	return read_one(db, stmt, cached, dest, sql, allocator, loc)
}

// get with :name parameters taken from arg's fields, as named_exec. For an INSERT ...
// RETURNING with many values.
named_get :: proc(
	db: ^DB,
	dest: ^$T,
	sql: string,
	arg: any,
	allocator := context.allocator,
	loc := #caller_location,
) -> bool {
	stmt, cached := statement(db, sql, loc) or_return
	defer release(stmt, cached)

	bind_named(stmt, arg, loc)
	return read_one(db, stmt, cached, dest, sql, allocator, loc)
}

// Appends every row to dest. Text and blobs go in dest's allocator.
select :: proc(db: ^DB, dest: ^[dynamic]$T, sql: string, args: ..any, loc := #caller_location) -> bool {
	stmt, cached := statement(db, sql, loc) or_return
	defer release(stmt, cached)

	bind_positional(stmt, args, loc)

	allocator := dest.allocator
	if allocator.procedure == nil do allocator = context.allocator

	plan: Plan
	spare, planned: bool
	defer if spare do delete(plan.targets, db.allocator)

	for {
		switch sqlite3_step(stmt) {
		case SQLITE_ROW:
		case SQLITE_DONE:
			return true
		case:
			return fail(db, sql, loc)
		}

		if !planned {
			plan, spare = plan_find(db, stmt, cached, T, loc)
			planned = true
		}

		row: T
		row_write(stmt, plan, &row, allocator, true, loc)
		if _, err := append(dest, row); err != nil {
			log.errorf("dsql: can't grow the list: %v", err, location = loc)
			return false
		}
	}
}

// Runs one statement. Rows it returns, as with RETURNING, are skipped.
exec :: proc(db: ^DB, sql: string, args: ..any, loc := #caller_location) -> bool {
	stmt, cached := statement(db, sql, loc) or_return
	defer release(stmt, cached)

	bind_positional(stmt, args, loc)
	return run(db, stmt, sql, loc)
}

// exec with :name, @name and $name parameters taken from arg's fields: name or db tag, using
// fields included, $outer::inner for a nested struct's field.
named_exec :: proc(db: ^DB, sql: string, arg: any, loc := #caller_location) -> bool {
	stmt, cached := statement(db, sql, loc) or_return
	defer release(stmt, cached)

	bind_named(stmt, arg, loc)
	return run(db, stmt, sql, loc)
}

// exec, then the new row's rowid.
insert :: proc(db: ^DB, sql: string, args: ..any, loc := #caller_location) -> (id: i64, ok: bool) {
	exec(db, sql, ..args, loc = loc) or_return
	return sqlite3_last_insert_rowid(db.handle), true
}

// Runs several statements separated by semicolons, without arguments: a schema, a migration.
// It stops at the first that fails; wrap it in a transaction to keep all or none.
exec_script :: proc(db: ^DB, sql: string, loc := #caller_location) -> bool {
	message: cstring
	script := strings.clone_to_cstring(sql, context.temp_allocator)
	if sqlite3_exec(db.handle, script, nil, nil, &message) != SQLITE_OK {
		log.errorf("dsql: %s", message, location = loc)
		sqlite3_free(rawptr(message))
		return false
	}
	return true
}

// A cursor over a query's rows, for results too big to hold at once.
Rows :: struct {
	db:     ^DB,
	stmt:   ^Stmt,
	cached: ^Cached,
	sql:    string,
	loc:    runtime.Source_Code_Location,
	plan:   Plan,
	spare:  bool,
	// Set when a step failed; rows_next stops and rows_close returns false.
	failed: bool,
	done:   bool,
}

// Starts a query to step through with rows_next and rows_scan.
//
// 	rows := dsql.rows_open(db, query, project) or_return
// 	defer dsql.rows_close(&rows)
//
// 	frame: struct {id: i64, html: string}
// 	for dsql.rows_next(&rows) {
// 		dsql.rows_scan(&rows, &frame)
// 	}
// 	return !rows.failed
rows_open :: proc(db: ^DB, sql: string, args: ..any, loc := #caller_location) -> (rows: Rows, ok: bool) {
	stmt, cached := statement(db, sql, loc) or_return
	bind_positional(stmt, args, loc)
	return Rows{db = db, stmt = stmt, cached = cached, sql = sql, loc = loc}, true
}

// Moves to the next row; false at the end or when it failed (rows.failed).
rows_next :: proc(rows: ^Rows) -> bool {
	if rows.done || rows.stmt == nil do return false

	switch sqlite3_step(rows.stmt) {
	case SQLITE_ROW:
		return true
	case SQLITE_DONE:
		rows.done = true
	case:
		rows.done = true
		rows.failed = true
		fail(rows.db, rows.sql, rows.loc)
	}
	return false
}

// Fills dest from the current row. Text and blobs point into SQLite and last until the next
// rows_next: clone what you keep.
rows_scan :: proc(rows: ^Rows, dest: ^$T, loc := #caller_location) {
	if rows.plan.type != T {
		if rows.spare do delete(rows.plan.targets, rows.db.allocator)
		rows.plan, rows.spare = plan_find(rows.db, rows.stmt, rows.cached, T, loc)
	}
	row_write(rows.stmt, rows.plan, dest, {}, false, loc)
}

// Ends the query. false if a step failed.
rows_close :: proc(rows: ^Rows) -> bool {
	if rows.stmt != nil {
		release(rows.stmt, rows.cached)
		if rows.spare do delete(rows.plan.targets, rows.db.allocator)
	}
	rows.stmt = nil
	rows.done = true
	return !rows.failed
}

// sqlx.In: spreads each slice argument over its ?, so `id IN (?)` with three ids becomes
// `id IN (?, ?, ?)`. Other arguments pass through. []u8 is a blob, not a list. false for an
// empty list, which SQL can't express.
//
// 	sql, args := dsql.expand_in(`SELECT * FROM frames WHERE id IN (?) AND page = ?`, ids, page) or_return
// 	dsql.select(db, &frames, sql, ..args)
expand_in :: proc(
	sql: string,
	args: ..any,
	allocator := context.temp_allocator,
	loc := #caller_location,
) -> (
	out_sql: string,
	out_args: []any,
	ok: bool,
) {
	b := strings.builder_make(allocator)
	list := make([dynamic]any, allocator)
	next := 0

	for i := 0; i < len(sql); i += 1 {
		ch := sql[i]
		switch ch {
		case '\'', '"', '`', '[':
			closing := ']' if ch == '[' else ch
			end := strings.index_byte(sql[i + 1:], closing)
			stop := len(sql) if end < 0 else i + 1 + end
			strings.write_string(&b, sql[i:min(stop + 1, len(sql))])
			i = stop
			continue
		case '-':
			if i + 1 < len(sql) && sql[i + 1] == '-' {
				end := strings.index_byte(sql[i:], '\n')
				stop := len(sql) if end < 0 else i + end
				strings.write_string(&b, sql[i:stop])
				i = stop - 1
				continue
			}
		case '/':
			if i + 1 < len(sql) && sql[i + 1] == '*' {
				end := strings.index(sql[i + 2:], "*/")
				stop := len(sql) if end < 0 else i + 2 + end + 2
				strings.write_string(&b, sql[i:stop])
				i = stop - 1
				continue
			}
		case ':', '@', '$':
			if i + 1 < len(sql) && is_name_start(sql[i + 1]) do bug(loc, "dsql: expand_in takes ? parameters, not %c names", ch)
		case '?':
			if i + 1 < len(sql) && sql[i + 1] >= '0' && sql[i + 1] <= '9' {
				bug(loc, "dsql: expand_in can't renumber ?NNN; use plain ?")
			}
			if next >= len(args) do bug(loc, "dsql: the SQL takes more than %d arguments", len(args))

			arg := args[next]
			next += 1

			items, count, elem, is_list := list_of(arg)
			if !is_list {
				strings.write_byte(&b, '?')
				append(&list, value_copy(arg, allocator))
				continue
			}

			if count == 0 {
				log.errorf("dsql: expand_in got an empty list for argument %d", next, location = loc)
				return "", nil, false
			}

			for item in 0 ..< count {
				if item > 0 do strings.write_string(&b, ", ")
				strings.write_byte(&b, '?')
				append(&list, any{rawptr(uintptr(items) + uintptr(item * elem.size)), elem.id})
			}
			continue
		}
		strings.write_byte(&b, ch)
	}

	if next != len(args) do bug(loc, "dsql: the SQL takes %d arguments but got %d", next, len(args))

	// Each any points at a copy or into the caller's lists, never at args itself.
	out_args = transmute([]any)runtime.Raw_Slice{raw_data(list), len(list)}
	return strings.to_string(b), out_args, true
}

// An argument's value may live only as long as the call; keep a copy.
@(private = "file")
value_copy :: proc(value: any, allocator: runtime.Allocator) -> any {
	if value.id == nil || value.data == nil do return value

	size := type_info_of(value.id).size
	data, _ := runtime.mem_alloc_non_zeroed(size, type_info_of(value.id).align, allocator)
	runtime.mem_copy_non_overlapping(raw_data(data), value.data, size)
	return any{raw_data(data), value.id}
}

@(private = "file")
is_name_start :: proc(ch: u8) -> bool {
	return ch == '_' || (ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z')
}

@(private = "file")
read_one :: proc(
	db: ^DB,
	stmt: ^Stmt,
	cached: ^Cached,
	dest: ^$T,
	sql: string,
	allocator: runtime.Allocator,
	loc: runtime.Source_Code_Location,
) -> bool {
	switch sqlite3_step(stmt) {
	case SQLITE_ROW:
	case SQLITE_DONE:
		return false
	case:
		return fail(db, sql, loc)
	}

	plan, spare := plan_find(db, stmt, cached, T, loc)
	defer if spare do delete(plan.targets, db.allocator)

	// Into a copy, so a panic halfway leaves dest whole.
	row := dest^
	row_write(stmt, plan, &row, allocator, true, loc)
	dest^ = row
	return true
}

@(private = "file")
run :: proc(db: ^DB, stmt: ^Stmt, sql: string, loc: runtime.Source_Code_Location) -> bool {
	for {
		switch sqlite3_step(stmt) {
		case SQLITE_ROW:
		case SQLITE_DONE:
			return true
		case:
			return fail(db, sql, loc)
		}
	}
}
