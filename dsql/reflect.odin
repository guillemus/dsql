package dsql

import "base:runtime"
import "core:c"
import "core:fmt"
import "core:mem"
import "core:reflect"
import "core:strings"

// A field a column reads into or a :name binds from, by its path: name, a db tag, or
// outer.inner for a nested struct. using fields add no segment.
@(private)
Field :: struct {
	offset: uintptr,
	type:   ^runtime.Type_Info,
}

// The struct's fields by path, in the temp allocator.
@(private)
fields_get :: proc(T: typeid, loc: runtime.Source_Code_Location) -> map[string]Field {
	fields := make(map[string]Field, context.temp_allocator)
	fields_collect(&fields, T, type_info_of(T), "", 0, loc)
	return fields
}

@(private = "file")
fields_collect :: proc(
	fields: ^map[string]Field,
	owner: typeid,
	type: ^runtime.Type_Info,
	prefix: string,
	base_offset: uintptr,
	loc: runtime.Source_Code_Location,
) {
	struct_info := runtime.type_info_base(type).variant.(runtime.Type_Info_Struct)
	for field_idx in 0 ..< int(struct_info.field_count) {
		name := struct_info.names[field_idx]
		if name == "_" do continue

		tag := reflect.Struct_Tag(struct_info.tags[field_idx])
		column, tagged := reflect.struct_tag_lookup(tag, "db")
		if tagged && column == "-" do continue
		if !tagged || column == "" do column = name

		field_type := struct_info.types[field_idx]
		offset := base_offset + struct_info.offsets[field_idx]
		_, is_struct := runtime.type_info_base(field_type).variant.(runtime.Type_Info_Struct)

		switch {
		case struct_info.usings[field_idx] && is_struct:
			fields_collect(fields, owner, field_type, prefix, offset, loc)
		case is_struct:
			inner_prefix := strings.concatenate({prefix, column, "."}, context.temp_allocator)
			fields_collect(fields, owner, field_type, inner_prefix, offset, loc)
		case:
			path := strings.concatenate({prefix, column}, context.temp_allocator)
			if path in fields {
				bug(loc, "dsql: two fields of %v take the column %q", owner, path)
			}
			fields[path] = Field{offset, field_type}
		}
	}
}

@(private)
Kind :: enum u8 {
	Int,
	Float,
	Bool,
	String,
	Bytes,
}

// Where one column goes.
@(private)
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
@(private)
Plan :: struct {
	type:    typeid,
	columns: int,
	targets: []Target,
}

@(private)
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

@(private = "file")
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

@(private = "file")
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

// Fills dest from the statement's current row. copy clones text and blobs into allocator;
// without it they point into SQLite until the next step.
@(private)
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

@(private = "file")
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
@(private = "file")
column_name :: proc(statement: ^Stmt, column: c.int, T: typeid) -> string {
	base := runtime.type_info_base(type_info_of(T))
	_, is_struct := base.variant.(runtime.Type_Info_Struct)
	if !is_struct do return ""

	return string(sqlite3_column_name(statement, column))
}

@(private = "file")
field_label :: proc(owner: typeid, name: string) -> string {
	if name == "" do return "the destination"

	return fmt.tprintf("%v.%s", owner, name)
}

@(private = "file")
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

@(private = "file")
int_fits :: proc(value: i64, size: int, signed: bool) -> bool {
	if size >= 8 do return signed || value >= 0

	bits := uint(size * 8)
	if signed {
		limit := i64(1) << (bits - 1)
		return value >= -limit && value < limit
	}
	return value >= 0 && value < i64(1) << bits
}

@(private = "file")
int_store :: proc(dest: rawptr, size: int, value: i64) {
	switch size {
	case 1:
		(^u8)(dest)^ = u8(value)
	case 2:
		(^u16)(dest)^ = u16(value)
	case 4:
		(^u32)(dest)^ = u32(value)
	case 8:
		(^u64)(dest)^ = u64(value)
	}
}

@(private = "file")
int_load :: proc(source: rawptr, size: int, signed: bool) -> i64 {
	switch size {
	case 1:
		if signed do return i64((^i8)(source)^)

		return i64((^u8)(source)^)
	case 2:
		if signed do return i64((^i16)(source)^)

		return i64((^u16)(source)^)
	case 4:
		if signed do return i64((^i32)(source)^)

		return i64((^u32)(source)^)
	case 8:
		return (^i64)(source)^
	}
	return 0
}

// The T of a Maybe(T).
@(private)
maybe_inner :: proc(type: ^runtime.Type_Info) -> (^runtime.Type_Info, bool) {
	info, is_union := runtime.type_info_base(type).variant.(runtime.Type_Info_Union)
	if !is_union || len(info.variants) != 1 || info.no_nil {
		return nil, false
	}

	return info.variants[0], true
}

@(private)
type_is_byte :: proc(type: ^runtime.Type_Info) -> bool {
	base := runtime.type_info_base(type)
	_, is_int := base.variant.(runtime.Type_Info_Integer)
	return is_int && base.size == 1
}

// A slice or dynamic array other than bytes: what expand_in spreads.
@(private)
list_items :: proc(value: any) -> (items: rawptr, count: int, item_type: ^runtime.Type_Info, is_list: bool) {
	if value.id == nil || value.data == nil {
		return nil, 0, nil, false
	}

	base := runtime.type_info_base(type_info_of(value.id))
	#partial switch info in base.variant {
	case runtime.Type_Info_Slice:
		if type_is_byte(info.elem) do return nil, 0, nil, false

		raw := (^runtime.Raw_Slice)(value.data)
		return raw.data, raw.len, info.elem, true
	case runtime.Type_Info_Dynamic_Array:
		if type_is_byte(info.elem) do return nil, 0, nil, false

		raw := (^runtime.Raw_Dynamic_Array)(value.data)
		return raw.data, raw.len, info.elem, true
	}
	return nil, 0, nil, false
}

// Binds one value to parameter index (from 1).
@(private)
bind_value :: proc(statement: ^Stmt, index: c.int, value: any, loc: runtime.Source_Code_Location) {
	if value.id == nil || value.data == nil {
		sqlite3_bind_null(statement, index)
		return
	}

	base := runtime.type_info_base(type_info_of(value.id))
	#partial switch info in base.variant {
	case runtime.Type_Info_Integer:
		sqlite3_bind_int64(statement, index, int_load(value.data, base.size, info.signed))
	case runtime.Type_Info_Enum:
		backing_type := runtime.type_info_base(info.base)
		signed := backing_type.variant.(runtime.Type_Info_Integer).signed
		sqlite3_bind_int64(statement, index, int_load(value.data, base.size, signed))
	case runtime.Type_Info_Float:
		switch base.size {
		case 4:
			sqlite3_bind_double(statement, index, f64((^f32)(value.data)^))
		case 8:
			sqlite3_bind_double(statement, index, (^f64)(value.data)^)
		case:
			bug(loc, "dsql: can't bind a %v; use f32 or f64", value.id)
		}
	case runtime.Type_Info_Boolean:
		flag: i64 = 0
		if int_load(value.data, base.size, false) != 0 {
			flag = 1
		}
		sqlite3_bind_int64(statement, index, flag)
	case runtime.Type_Info_String:
		if info.encoding != .UTF_8 {
			bug(loc, "dsql: can't bind a %v", value.id)
		}

		text: string
		if info.is_cstring {
			text = string((^cstring)(value.data)^)
		} else {
			text = (^string)(value.data)^
		}

		// SQLite reads a nil pointer as NULL, so an empty string points somewhere.
		data := raw_data(text)
		if len(text) == 0 do data = raw_data(string(" "))

		sqlite3_bind_text(statement, index, data, c.int(len(text)), SQLITE_TRANSIENT)
	case runtime.Type_Info_Slice:
		if !type_is_byte(info.elem) {
			bug(loc, "dsql: can't bind a %v; for IN lists use expand_in", value.id)
		}
		bind_bytes(statement, index, (^[]u8)(value.data)^)
	case runtime.Type_Info_Dynamic_Array:
		if !type_is_byte(info.elem) {
			bug(loc, "dsql: can't bind a %v; for IN lists use expand_in", value.id)
		}
		bind_bytes(statement, index, (^[dynamic]u8)(value.data)^[:])
	case runtime.Type_Info_Union:
		variant := reflect.union_variant_typeid(value)
		if variant == nil {
			sqlite3_bind_null(statement, index)
			return
		}
		bind_value(statement, index, any{value.data, variant}, loc)
	case:
		bug(loc, "dsql: can't bind a %v", value.id)
	}
}

@(private = "file")
bind_bytes :: proc(statement: ^Stmt, index: c.int, bytes: []u8) {
	// SQLite reads a nil pointer as NULL, so empty bytes point somewhere.
	data := raw_data(bytes)
	if len(bytes) == 0 do data = raw_data(string(" "))

	sqlite3_bind_blob(statement, index, data, c.int(len(bytes)), SQLITE_TRANSIENT)
}

// Binds args to the SQL's ? parameters, in order (?NNN takes argument NNN).
@(private)
bind_positional :: proc(statement: ^Stmt, args: []any, loc: runtime.Source_Code_Location) {
	param_count := int(sqlite3_bind_parameter_count(statement))
	for index in 1 ..= param_count {
		name := sqlite3_bind_parameter_name(statement, c.int(index))
		if name != nil && (^u8)(name)^ != '?' {
			bug(loc, "dsql: %s is a named parameter; use named_exec or named_get", name)
		}
	}

	if param_count != len(args) {
		bug(loc, "dsql: the SQL takes %d arguments but got %d", param_count, len(args))
	}

	for arg, i in args {
		if _, _, _, is_list := list_items(arg); is_list {
			bug(loc, "dsql: can't bind a %v; for IN lists use expand_in", arg.id)
		}
		bind_value(statement, c.int(i + 1), arg, loc)
	}
}

// Binds the SQL's :name, @name and $name parameters to arg's fields. $outer::inner reaches a
// nested struct's field.
@(private)
bind_named :: proc(statement: ^Stmt, arg: any, loc: runtime.Source_Code_Location) {
	value := arg
	arg_base := runtime.type_info_base(type_info_of(arg.id))
	if pointer, is_pointer := arg_base.variant.(runtime.Type_Info_Pointer); is_pointer {
		value = any{(^rawptr)(arg.data)^, pointer.elem.id}
	}

	value_base := runtime.type_info_base(type_info_of(value.id))
	_, is_struct := value_base.variant.(runtime.Type_Info_Struct)
	if !is_struct || value.data == nil {
		bug(loc, "dsql: named parameters take a struct, not a %v", arg.id)
	}

	fields := fields_get(value.id, loc)
	param_count := int(sqlite3_bind_parameter_count(statement))
	for index in 1 ..= param_count {
		param := sqlite3_bind_parameter_name(statement, c.int(index))
		if param == nil || (^u8)(param)^ == '?' {
			bug(loc, "dsql: named parameters can't mix with ?")
		}

		path, _ := strings.replace_all(string(param)[1:], "::", ".", context.temp_allocator)
		field, found := fields[path]
		if !found {
			bug(loc, "dsql: %s has no field in %v", param, value.id)
		}

		field_ptr := rawptr(uintptr(value.data) + field.offset)
		bind_value(statement, c.int(index), any{field_ptr, field.type.id}, loc)
	}
}
