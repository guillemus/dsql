#+private
package dsql

import "base:runtime"
import "core:c"
import "core:fmt"
import "core:mem"
import "core:reflect"
import "core:strings"

Kind :: enum u8 {
	Int,
	Float,
	Bool,
	String,
	Bytes,
}

// Where one column goes.
Target :: struct {
	column: c.int,
	offset: uintptr,
	// The field's type, a Maybe when maybe is set.
	type:   ^runtime.Type_Info,
	kind:   Kind,
	size:   int,
	signed: bool,
	maybe:  bool,
}

// Each column of a statement matched to a field of type, worked out once.
Plan :: struct {
	type:    typeid,
	columns: int,
	targets: []Target,
}

plan_find :: proc(
	db: ^DB,
	statement: ^Stmt,
	cached: ^Cached,
	T: typeid,
	loc: runtime.Source_Code_Location,
) -> (
	plan: Plan,
	spare: bool,
) {
	if cached == nil {
		return plan_make(db, statement, T, loc), true
	}

	columns := int(sqlite3_column_count(statement))
	for &kept in cached.plans {
		if kept.type != T do continue
		if kept.columns == columns do return kept, false

		// SQLite recompiled it after a schema change and SELECT * now has other columns.
		delete(kept.targets, db.allocator)
		kept = plan_make(db, statement, T, loc)
		return kept, false
	}

	plan = plan_make(db, statement, T, loc)
	append(&cached.plans, plan)
	return plan, false
}

plan_make :: proc(db: ^DB, statement: ^Stmt, T: typeid, loc: runtime.Source_Code_Location) -> Plan {
	columns := int(sqlite3_column_count(statement))
	targets := make([]Target, columns, db.allocator)

	base := runtime.type_info_base(type_info_of(T))
	_, is_struct := base.variant.(runtime.Type_Info_Struct)
	if !is_struct {
		if columns != 1 {
			bug(loc, "dsql: a %v takes one column but the query returns %d", T, columns)
		}

		targets[0] = target_make(type_info_of(T), 0, 0, T, "", loc)
		return Plan{T, columns, targets}
	}

	fields := fields_get(T, loc)
	taken := make(map[string]bool, context.temp_allocator)
	for column in 0 ..< columns {
		name := string(sqlite3_column_name(statement, c.int(column)))
		field, found := fields[name]
		if !found {
			bug(loc, "dsql: column %q has no field in %v", name, T)
		}
		if name in taken {
			bug(loc, "dsql: two columns are named %q; name them apart with AS", name)
		}

		taken[name] = true
		targets[column] = target_make(field.type, field.offset, c.int(column), T, name, loc)
	}

	return Plan{T, columns, targets}
}

target_make :: proc(
	type: ^runtime.Type_Info,
	offset: uintptr,
	column: c.int,
	owner: typeid,
	name: string,
	loc: runtime.Source_Code_Location,
) -> Target {
	target := Target {
		column = column,
		offset = offset,
		type   = type,
	}

	value_type := type
	if inner, is_maybe := maybe_inner(type); is_maybe {
		target.maybe = true
		value_type = inner
	}

	base := runtime.type_info_base(value_type)
	target.size = base.size

	#partial switch info in base.variant {
	case runtime.Type_Info_Integer:
		target.kind = .Int
		target.signed = info.signed
	case runtime.Type_Info_Enum:
		backing_type := runtime.type_info_base(info.base)
		target.kind = .Int
		target.signed = backing_type.variant.(runtime.Type_Info_Integer).signed
	case runtime.Type_Info_Float:
		if base.size != 4 && base.size != 8 {
			bug(loc, "dsql: %s is a %v; use f32 or f64", field_label(owner, name), value_type.id)
		}
		target.kind = .Float
	case runtime.Type_Info_Boolean:
		target.kind = .Bool
	case runtime.Type_Info_String:
		if info.is_cstring || info.encoding != .UTF_8 {
			bug(loc, "dsql: %s is a %v; use string", field_label(owner, name), value_type.id)
		}
		target.kind = .String
	case runtime.Type_Info_Slice:
		if !type_is_byte(info.elem) {
			bug(loc, "dsql: %s is a %v, which dsql can't read", field_label(owner, name), value_type.id)
		}
		target.kind = .Bytes
	case:
		bug(loc, "dsql: %s is a %v, which dsql can't read", field_label(owner, name), value_type.id)
	}

	return target
}

// Steps once and fills dest from the row, or returns .No_Rows.
row_read :: proc(
	db: ^DB,
	statement: ^Stmt,
	cached: ^Cached,
	dest: ^$T,
	sql: string,
	allocator: runtime.Allocator,
	loc: runtime.Source_Code_Location,
) -> Error {
	switch code := sqlite3_step(statement); code {
	case SQLITE_ROW:
	case SQLITE_DONE:
		return .No_Rows
	case:
		return error_report(db, code, sql, loc)
	}

	plan, spare := plan_find(db, statement, cached, T, loc)
	defer if spare do delete(plan.targets, db.allocator)

	// Into a copy, so a panic halfway leaves dest whole.
	row := dest^
	row_write(statement, plan, &row, allocator, true, loc)
	dest^ = row
	return .None
}

// Fills dest from the statement's current row. copy clones text and blobs into allocator;
// without it they point into SQLite until the next step.
row_write :: proc(
	statement: ^Stmt,
	plan: Plan,
	dest: rawptr,
	allocator: runtime.Allocator,
	copy: bool,
	loc: runtime.Source_Code_Location,
) {
	for target in plan.targets {
		field_ptr := rawptr(uintptr(dest) + target.offset)
		column := target.column
		stored_type := sqlite3_column_type(statement, column)

		if stored_type == SQLITE_NULL {
			if !target.maybe {
				name := column_name(statement, column, plan.type)
				bug(
					loc,
					"dsql: column %q is NULL but %s is %v; use Maybe(%v)",
					sqlite3_column_name(statement, column),
					field_label(plan.type, name),
					target.type.id,
					target.type.id,
				)
			}

			mem.zero(field_ptr, target.type.size)
			continue
		}

		switch target.kind {
		case .Int:
			if stored_type != SQLITE_INTEGER {
				column_mismatch(statement, plan, target, stored_type, loc)
			}

			value := sqlite3_column_int64(statement, column)
			if !int_fits(value, target.size, target.signed) {
				name := column_name(statement, column, plan.type)
				bug(
					loc,
					"dsql: column %q holds %d, which doesn't fit %s (%v)",
					sqlite3_column_name(statement, column),
					value,
					field_label(plan.type, name),
					target.type.id,
				)
			}
			int_store(field_ptr, target.size, value)
		case .Float:
			if stored_type != SQLITE_FLOAT && stored_type != SQLITE_INTEGER {
				column_mismatch(statement, plan, target, stored_type, loc)
			}

			value := sqlite3_column_double(statement, column)
			if target.size == 4 {
				(^f32)(field_ptr)^ = f32(value)
			} else {
				(^f64)(field_ptr)^ = value
			}
		case .Bool:
			if stored_type != SQLITE_INTEGER {
				column_mismatch(statement, plan, target, stored_type, loc)
			}

			flag: i64 = 0
			if sqlite3_column_int64(statement, column) != 0 {
				flag = 1
			}
			int_store(field_ptr, target.size, flag)
		case .String:
			if stored_type != SQLITE_TEXT {
				column_mismatch(statement, plan, target, stored_type, loc)
			}

			text := sqlite3_column_text(statement, column)
			text_len := int(sqlite3_column_bytes(statement, column))
			value := string(text[:text_len])
			if copy {
				value = strings.clone(value, allocator)
			}
			(^string)(field_ptr)^ = value
		case .Bytes:
			if stored_type != SQLITE_BLOB && stored_type != SQLITE_TEXT {
				column_mismatch(statement, plan, target, stored_type, loc)
			}

			data := ([^]u8)(sqlite3_column_blob(statement, column))
			bytes_len := int(sqlite3_column_bytes(statement, column))
			value: []u8
			if bytes_len > 0 {
				value = data[:bytes_len]
				if copy {
					cloned := make([]u8, bytes_len, allocator)
					runtime.copy(cloned, value)
					value = cloned
				}
			}
			(^[]u8)(field_ptr)^ = value
		}

		if target.maybe {
			reflect.set_union_variant_raw_tag(any{field_ptr, target.type.id}, 1)
		}
	}
}

column_mismatch :: proc(
	statement: ^Stmt,
	plan: Plan,
	target: Target,
	stored_type: c.int,
	loc: runtime.Source_Code_Location,
) -> ! {
	name := column_name(statement, target.column, plan.type)
	bug(
		loc,
		"dsql: column %q holds %s but %s is %v",
		sqlite3_column_name(statement, target.column),
		storage_name(stored_type),
		field_label(plan.type, name),
		target.type.id,
	)
}

// The field's path for a struct, nothing for a single value.
column_name :: proc(statement: ^Stmt, column: c.int, T: typeid) -> string {
	base := runtime.type_info_base(type_info_of(T))
	_, is_struct := base.variant.(runtime.Type_Info_Struct)
	if !is_struct do return ""

	return string(sqlite3_column_name(statement, column))
}

field_label :: proc(owner: typeid, name: string) -> string {
	if name == "" do return "the destination"

	return fmt.tprintf("%v.%s", owner, name)
}

storage_name :: proc(stored_type: c.int) -> string {
	switch stored_type {
	case SQLITE_INTEGER:
		return "an INTEGER"
	case SQLITE_FLOAT:
		return "a REAL"
	case SQLITE_TEXT:
		return "TEXT"
	case SQLITE_BLOB:
		return "a BLOB"
	}
	return "NULL"
}
