/*
sqlx for Odin, SQLite only. Reads fill structs by column name with core:reflect; writes bind
arguments to ? in order, or struct fields to :name.

	theme: Theme
	dsql.get(db, &theme, `SELECT id, name FROM themes WHERE id = ?`, id) or_return

	pages: [dynamic]Page
	dsql.select(db, &pages, `SELECT id, name FROM pages WHERE project = ?`, project)

	dsql.named_exec(db, `UPDATE pages SET name = :name WHERE id = :id`, page)

Every call returns an Error: .None, something the caller expects (no row, a constraint), a file
that doesn't match the code (SQL it rejects, a row that doesn't fit), or the machine's (busy, a
full disk). The last two are also logged with the SQL and the caller. A mistake in the calling code
(wrong arguments, a field type dsql can't read) panics.

Files without #+private hold the API; the ones with it hold everything else.
*/
package dsql

import "base:runtime"
import "core:log"
import "core:strings"

// Fills dest from the first row; .No_Rows when there's none. dest is left alone unless it
// returns .None. Text and blobs are copied into allocator. dest is a struct, whose fields take the
// columns of their name, or a single value like i64 or string, which takes the only column.
get :: proc(
	db: ^DB,
	dest: ^$T,
	sql: string,
	args: ..any,
	allocator := context.allocator,
	loc := #caller_location,
) -> Error {
	statement, cached := statement_get(db, sql, loc) or_return
	defer statement_release(statement, cached)

	bind_positional(statement, args, loc)
	return row_read(db, statement, cached, dest, sql, allocator, loc)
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
) -> Error {
	statement, cached := statement_get(db, sql, loc) or_return
	defer statement_release(statement, cached)

	bind_named(statement, arg, loc)
	return row_read(db, statement, cached, dest, sql, allocator, loc)
}

// Appends every row to dest. Text and blobs go in dest's allocator. On .Scan, dest keeps the rows
// before the bad one.
select :: proc(db: ^DB, dest: ^[dynamic]$T, sql: string, args: ..any, loc := #caller_location) -> Error {
	statement, cached := statement_get(db, sql, loc) or_return
	defer statement_release(statement, cached)

	bind_positional(statement, args, loc)

	allocator := dest.allocator
	if allocator.procedure == nil {
		allocator = context.allocator
	}

	plan: Plan
	spare, planned: bool
	defer if spare do delete(plan.targets, db.allocator)

	for {
		switch code := sqlite3_step(statement); code {
		case SQLITE_ROW:
		case SQLITE_DONE:
			return .None
		case:
			return error_report(db, code, sql, loc)
		}

		if !planned {
			plan, spare = plan_find(db, statement, cached, T, sql, loc) or_return
			planned = true
		}

		row_check(statement, plan, sql, loc) or_return

		row: T
		row_write(statement, plan, &row, allocator, true)
		if _, err := append(dest, row); err != nil {
			log.errorf("dsql: can't grow the list: %v", err, location = loc)
			return .No_Memory
		}
	}
}

// Runs one statement. Rows it returns, as with RETURNING, are skipped.
exec :: proc(db: ^DB, sql: string, args: ..any, loc := #caller_location) -> Error {
	statement, cached := statement_get(db, sql, loc) or_return
	defer statement_release(statement, cached)

	bind_positional(statement, args, loc)
	return statement_run(db, statement, sql, loc)
}

// exec with :name, @name and $name parameters taken from arg's fields: name or db tag, using
// fields included, $outer::inner for a nested struct's field.
named_exec :: proc(db: ^DB, sql: string, arg: any, loc := #caller_location) -> Error {
	statement, cached := statement_get(db, sql, loc) or_return
	defer statement_release(statement, cached)

	bind_named(statement, arg, loc)
	return statement_run(db, statement, sql, loc)
}

// exec, then the new row's rowid.
insert :: proc(db: ^DB, sql: string, args: ..any, loc := #caller_location) -> (id: i64, err: Error) {
	exec(db, sql, ..args, loc = loc) or_return
	return sqlite3_last_insert_rowid(db.handle), .None
}

// Runs several statements separated by semicolons, without arguments: a schema, a migration.
// It stops at the first that fails; wrap it in a transaction to keep all or none.
exec_script :: proc(db: ^DB, sql: string, loc := #caller_location) -> Error {
	script := strings.clone_to_cstring(sql, context.temp_allocator)
	code := sqlite3_exec(db.handle, script, nil, nil, nil)
	if code != SQLITE_OK {
		return error_report(db, code, "", loc)
	}
	return .None
}

// sqlx.In: spreads each slice argument over its ?, so `id IN (?)` with three ids becomes
// `id IN (?, ?, ?)`. Other arguments pass through. []u8 is a blob, not a list. .Empty_List for an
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
	err: Error,
) {
	builder := strings.builder_make(allocator)
	list := make([dynamic]any, allocator)
	next_arg_idx := 0

	for char_idx := 0; char_idx < len(sql); char_idx += 1 {
		char := sql[char_idx]
		switch char {
		case '\'', '"', '`', '[':
			closing := char
			if char == '[' do closing = ']'

			end := strings.index_byte(sql[char_idx + 1:], closing)
			stop := len(sql)
			if end >= 0 {
				stop = char_idx + 1 + end
			}

			quoted_end := min(stop + 1, len(sql))
			strings.write_string(&builder, sql[char_idx:quoted_end])
			char_idx = stop
			continue
		case '-':
			if char_idx + 1 < len(sql) && sql[char_idx + 1] == '-' {
				end := strings.index_byte(sql[char_idx:], '\n')
				stop := len(sql)
				if end >= 0 {
					stop = char_idx + end
				}

				strings.write_string(&builder, sql[char_idx:stop])
				char_idx = stop - 1
				continue
			}
		case '/':
			if char_idx + 1 < len(sql) && sql[char_idx + 1] == '*' {
				end := strings.index(sql[char_idx + 2:], "*/")
				stop := len(sql)
				if end >= 0 {
					stop = char_idx + 2 + end + 2
				}

				strings.write_string(&builder, sql[char_idx:stop])
				char_idx = stop - 1
				continue
			}
		case ':', '@', '$':
			if char_idx + 1 < len(sql) && char_is_name_start(sql[char_idx + 1]) {
				bug(loc, "dsql: expand_in takes ? parameters, not %c names", char)
			}
		case '?':
			if char_idx + 1 < len(sql) && sql[char_idx + 1] >= '0' && sql[char_idx + 1] <= '9' {
				bug(loc, "dsql: expand_in can't renumber ?NNN; use plain ?")
			}
			if next_arg_idx >= len(args) {
				bug(loc, "dsql: the SQL takes more than %d arguments", len(args))
			}

			arg := args[next_arg_idx]
			next_arg_idx += 1

			items, item_count, item_type, is_list := list_items(arg)
			if !is_list {
				strings.write_byte(&builder, '?')
				append(&list, value_copy(arg, allocator))
				continue
			}

			if item_count == 0 do return "", nil, .Empty_List

			for item_idx in 0 ..< item_count {
				if item_idx > 0 {
					strings.write_string(&builder, ", ")
				}
				strings.write_byte(&builder, '?')

				item_ptr := rawptr(uintptr(items) + uintptr(item_idx * item_type.size))
				append(&list, any{item_ptr, item_type.id})
			}
			continue
		}
		strings.write_byte(&builder, char)
	}

	if next_arg_idx != len(args) {
		bug(loc, "dsql: the SQL takes %d arguments but got %d", next_arg_idx, len(args))
	}

	// Each any points at a copy or into the caller's lists, never at args itself.
	out_args = transmute([]any)runtime.Raw_Slice{raw_data(list), len(list)}
	return strings.to_string(builder), out_args, .None
}
