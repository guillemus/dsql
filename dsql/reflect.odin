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
fields_of :: proc(T: typeid, loc: runtime.Source_Code_Location) -> map[string]Field {
	fields := make(map[string]Field, context.temp_allocator)
	collect(&fields, T, type_info_of(T), "", 0, loc)
	return fields
}

@(private = "file")
collect :: proc(
	fields: ^map[string]Field,
	owner: typeid,
	type: ^runtime.Type_Info,
	prefix: string,
	base_offset: uintptr,
	loc: runtime.Source_Code_Location,
) {
	info := runtime.type_info_base(type).variant.(runtime.Type_Info_Struct)
	for i in 0 ..< int(info.field_count) {
		name := info.names[i]
		if name == "_" do continue

		column, tagged := reflect.struct_tag_lookup(reflect.Struct_Tag(info.tags[i]), "db")
		if tagged && column == "-" do continue
		if !tagged || column == "" do column = name

		field_type := info.types[i]
		offset := base_offset + info.offsets[i]
		_, is_struct := runtime.type_info_base(field_type).variant.(runtime.Type_Info_Struct)

		switch {
		case info.usings[i] && is_struct:
			collect(fields, owner, field_type, prefix, offset, loc)
		case is_struct:
			inner := strings.concatenate({prefix, column, "."}, context.temp_allocator)
			collect(fields, owner, field_type, inner, offset, loc)
		case:
			path := strings.concatenate({prefix, column}, context.temp_allocator)
			if path in fields do bug(loc, "dsql: two fields of %v take the column %q", owner, path)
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
	stmt: ^Stmt,
	cached: ^Cached,
	T: typeid,
	loc: runtime.Source_Code_Location,
) -> (
	plan: Plan,
	spare: bool,
) {
	columns := int(sqlite3_column_count(stmt))
	if cached == nil do return plan_make(db, stmt, T, loc), true

	for &kept in cached.plans {
		if kept.type != T do continue
		if kept.columns == columns do return kept, false

		// SQLite recompiled it after a schema change and SELECT * now has other columns.
		delete(kept.targets, db.allocator)
		kept = plan_make(db, stmt, T, loc)
		return kept, false
	}

	plan = plan_make(db, stmt, T, loc)
	append(&cached.plans, plan)
	return plan, false
}

@(private = "file")
plan_make :: proc(db: ^DB, stmt: ^Stmt, T: typeid, loc: runtime.Source_Code_Location) -> Plan {
	columns := int(sqlite3_column_count(stmt))
	targets := make([]Target, columns, db.allocator)

	if _, is_struct := runtime.type_info_base(type_info_of(T)).variant.(runtime.Type_Info_Struct); !is_struct {
		if columns != 1 do bug(loc, "dsql: a %v takes one column but the query returns %d", T, columns)

		targets[0] = target_make(type_info_of(T), 0, 0, T, "", loc)
		return Plan{T, columns, targets}
	}

	fields := fields_of(T, loc)
	taken := make(map[string]bool, context.temp_allocator)
	for column in 0 ..< columns {
		name := string(sqlite3_column_name(stmt, c.int(column)))
		field, found := fields[name]
		if !found do bug(loc, "dsql: column %q has no field in %v", name, T)
		if name in taken do bug(loc, "dsql: two columns are named %q; name them apart with AS", name)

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

	value := type
	if inner, is_maybe := maybe_inner(type); is_maybe {
		target.maybe = true
		value = inner
	}

	base := runtime.type_info_base(value)
	target.size = base.size

	#partial switch info in base.variant {
	case runtime.Type_Info_Integer:
		target.kind = .Int
		target.signed = info.signed
	case runtime.Type_Info_Enum:
		target.kind = .Int
		target.signed = runtime.type_info_base(info.base).variant.(runtime.Type_Info_Integer).signed
	case runtime.Type_Info_Float:
		if base.size != 4 && base.size != 8 do bug(loc, "dsql: %s is a %v; use f32 or f64", label(owner, name), value.id)
		target.kind = .Float
	case runtime.Type_Info_Boolean:
		target.kind = .Bool
	case runtime.Type_Info_String:
		if info.is_cstring || info.encoding != .UTF_8 do bug(loc, "dsql: %s is a %v; use string", label(owner, name), value.id)
		target.kind = .String
	case runtime.Type_Info_Slice:
		if !is_byte(info.elem) do bug(loc, "dsql: %s is a %v, which dsql can't read", label(owner, name), value.id)
		target.kind = .Bytes
	case:
		bug(loc, "dsql: %s is a %v, which dsql can't read", label(owner, name), value.id)
	}

	return target
}

// Fills dest from the statement's current row. copy clones text and blobs into allocator;
// without it they point into SQLite until the next step.
@(private)
row_write :: proc(
	stmt: ^Stmt,
	plan: Plan,
	dest: rawptr,
	allocator: runtime.Allocator,
	copy: bool,
	loc: runtime.Source_Code_Location,
) {
	for target in plan.targets {
		ptr := rawptr(uintptr(dest) + target.offset)
		column := target.column
		stored := sqlite3_column_type(stmt, column)

		if stored == SQLITE_NULL {
			if !target.maybe {
				name := column_name(stmt, column, plan.type)
				bug(
					loc,
					"dsql: column %q is NULL but %s is %v; use Maybe(%v)",
					sqlite3_column_name(stmt, column),
					label(plan.type, name),
					target.type.id,
					target.type.id,
				)
			}

			mem.zero(ptr, target.type.size)
			continue
		}

		switch target.kind {
		case .Int:
			if stored != SQLITE_INTEGER do mismatch(stmt, plan, target, stored, loc)

			value := sqlite3_column_int64(stmt, column)
			if !int_fits(value, target.size, target.signed) {
				name := column_name(stmt, column, plan.type)
				bug(
					loc,
					"dsql: column %q holds %d, which doesn't fit %s (%v)",
					sqlite3_column_name(stmt, column),
					value,
					label(plan.type, name),
					target.type.id,
				)
			}
			int_store(ptr, target.size, value)
		case .Float:
			if stored != SQLITE_FLOAT && stored != SQLITE_INTEGER do mismatch(stmt, plan, target, stored, loc)

			value := sqlite3_column_double(stmt, column)
			if target.size == 4 {
				(^f32)(ptr)^ = f32(value)
			} else {
				(^f64)(ptr)^ = value
			}
		case .Bool:
			if stored != SQLITE_INTEGER do mismatch(stmt, plan, target, stored, loc)

			int_store(ptr, target.size, 1 if sqlite3_column_int64(stmt, column) != 0 else 0)
		case .String:
			if stored != SQLITE_TEXT do mismatch(stmt, plan, target, stored, loc)

			text := sqlite3_column_text(stmt, column)
			text_len := int(sqlite3_column_bytes(stmt, column))
			value := string(text[:text_len])
			(^string)(ptr)^ = strings.clone(value, allocator) if copy else value
		case .Bytes:
			if stored != SQLITE_BLOB && stored != SQLITE_TEXT do mismatch(stmt, plan, target, stored, loc)

			data := ([^]u8)(sqlite3_column_blob(stmt, column))
			bytes_len := int(sqlite3_column_bytes(stmt, column))
			value: []u8
			if bytes_len > 0 {
				value = data[:bytes_len]
				if copy {
					cloned := make([]u8, bytes_len, allocator)
					runtime.copy(cloned, value)
					value = cloned
				}
			}
			(^[]u8)(ptr)^ = value
		}

		if target.maybe do reflect.set_union_variant_raw_tag(any{ptr, target.type.id}, 1)
	}
}

@(private = "file")
mismatch :: proc(stmt: ^Stmt, plan: Plan, target: Target, stored: c.int, loc: runtime.Source_Code_Location) -> ! {
	name := column_name(stmt, target.column, plan.type)
	bug(
		loc,
		"dsql: column %q holds %s but %s is %v",
		sqlite3_column_name(stmt, target.column),
		storage_name(stored),
		label(plan.type, name),
		target.type.id,
	)
}

// The field's path for a struct, nothing for a single value.
@(private = "file")
column_name :: proc(stmt: ^Stmt, column: c.int, T: typeid) -> string {
	if _, is_struct := runtime.type_info_base(type_info_of(T)).variant.(runtime.Type_Info_Struct); !is_struct do return ""
	return string(sqlite3_column_name(stmt, column))
}

@(private = "file")
label :: proc(owner: typeid, name: string) -> string {
	if name == "" do return "the destination"
	return fmt.tprintf("%v.%s", owner, name)
}

@(private = "file")
storage_name :: proc(stored: c.int) -> string {
	switch stored {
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
int_store :: proc(ptr: rawptr, size: int, value: i64) {
	switch size {
	case 1:
		(^u8)(ptr)^ = u8(value)
	case 2:
		(^u16)(ptr)^ = u16(value)
	case 4:
		(^u32)(ptr)^ = u32(value)
	case 8:
		(^u64)(ptr)^ = u64(value)
	}
}

@(private = "file")
int_load :: proc(ptr: rawptr, size: int, signed: bool) -> i64 {
	switch size {
	case 1:
		return i64((^i8)(ptr)^) if signed else i64((^u8)(ptr)^)
	case 2:
		return i64((^i16)(ptr)^) if signed else i64((^u16)(ptr)^)
	case 4:
		return i64((^i32)(ptr)^) if signed else i64((^u32)(ptr)^)
	case 8:
		return (^i64)(ptr)^
	}
	return 0
}

// The T of a Maybe(T).
@(private)
maybe_inner :: proc(type: ^runtime.Type_Info) -> (^runtime.Type_Info, bool) {
	info, is_union := runtime.type_info_base(type).variant.(runtime.Type_Info_Union)
	if !is_union || len(info.variants) != 1 || info.no_nil do return nil, false
	return info.variants[0], true
}

@(private)
is_byte :: proc(type: ^runtime.Type_Info) -> bool {
	base := runtime.type_info_base(type)
	_, is_int := base.variant.(runtime.Type_Info_Integer)
	return is_int && base.size == 1
}

// A slice or dynamic array other than bytes: what expand_in spreads.
@(private)
list_of :: proc(value: any) -> (items: rawptr, count: int, elem: ^runtime.Type_Info, is_list: bool) {
	if value.id == nil || value.data == nil do return
	#partial switch info in runtime.type_info_base(type_info_of(value.id)).variant {
	case runtime.Type_Info_Slice:
		if is_byte(info.elem) do return
		raw := (^runtime.Raw_Slice)(value.data)
		return raw.data, raw.len, info.elem, true
	case runtime.Type_Info_Dynamic_Array:
		if is_byte(info.elem) do return
		raw := (^runtime.Raw_Dynamic_Array)(value.data)
		return raw.data, raw.len, info.elem, true
	}
	return
}

// Binds one value to parameter index (from 1).
@(private)
bind_value :: proc(stmt: ^Stmt, index: c.int, value: any, loc: runtime.Source_Code_Location) {
	if value.id == nil || value.data == nil {
		sqlite3_bind_null(stmt, index)
		return
	}

	base := runtime.type_info_base(type_info_of(value.id))
	#partial switch info in base.variant {
	case runtime.Type_Info_Integer:
		sqlite3_bind_int64(stmt, index, int_load(value.data, base.size, info.signed))
	case runtime.Type_Info_Enum:
		signed := runtime.type_info_base(info.base).variant.(runtime.Type_Info_Integer).signed
		sqlite3_bind_int64(stmt, index, int_load(value.data, base.size, signed))
	case runtime.Type_Info_Float:
		switch base.size {
		case 4:
			sqlite3_bind_double(stmt, index, f64((^f32)(value.data)^))
		case 8:
			sqlite3_bind_double(stmt, index, (^f64)(value.data)^)
		case:
			bug(loc, "dsql: can't bind a %v; use f32 or f64", value.id)
		}
	case runtime.Type_Info_Boolean:
		sqlite3_bind_int64(stmt, index, 1 if int_load(value.data, base.size, false) != 0 else 0)
	case runtime.Type_Info_String:
		if info.encoding != .UTF_8 do bug(loc, "dsql: can't bind a %v", value.id)

		text := string((^cstring)(value.data)^) if info.is_cstring else (^string)(value.data)^
		// SQLite reads a nil pointer as NULL, so an empty string points somewhere.
		data := raw_data(text) if len(text) > 0 else raw_data(string(" "))
		sqlite3_bind_text(stmt, index, data, c.int(len(text)), SQLITE_TRANSIENT)
	case runtime.Type_Info_Slice:
		if !is_byte(info.elem) do bug(loc, "dsql: can't bind a %v; for IN lists use expand_in", value.id)
		bind_bytes(stmt, index, (^[]u8)(value.data)^)
	case runtime.Type_Info_Dynamic_Array:
		if !is_byte(info.elem) do bug(loc, "dsql: can't bind a %v; for IN lists use expand_in", value.id)
		bind_bytes(stmt, index, (^[dynamic]u8)(value.data)^[:])
	case runtime.Type_Info_Union:
		variant := reflect.union_variant_typeid(value)
		if variant == nil {
			sqlite3_bind_null(stmt, index)
			return
		}
		bind_value(stmt, index, any{value.data, variant}, loc)
	case:
		bug(loc, "dsql: can't bind a %v", value.id)
	}
}

@(private = "file")
bind_bytes :: proc(stmt: ^Stmt, index: c.int, bytes: []u8) {
	// SQLite reads a nil pointer as NULL, so empty bytes point somewhere.
	data := raw_data(bytes) if len(bytes) > 0 else raw_data(string(" "))
	sqlite3_bind_blob(stmt, index, data, c.int(len(bytes)), SQLITE_TRANSIENT)
}

// Binds args to the SQL's ? parameters, in order (?NNN takes argument NNN).
@(private)
bind_positional :: proc(stmt: ^Stmt, args: []any, loc: runtime.Source_Code_Location) {
	count := int(sqlite3_bind_parameter_count(stmt))
	for index in 1 ..= count {
		name := sqlite3_bind_parameter_name(stmt, c.int(index))
		if name != nil && (^u8)(name)^ != '?' do bug(loc, "dsql: %s is a named parameter; use named_exec or named_get", name)
	}

	if count != len(args) do bug(loc, "dsql: the SQL takes %d arguments but got %d", count, len(args))
	for arg, i in args {
		if _, _, _, is_list := list_of(arg); is_list do bug(loc, "dsql: can't bind a %v; for IN lists use expand_in", arg.id)
		bind_value(stmt, c.int(i + 1), arg, loc)
	}
}

// Binds the SQL's :name, @name and $name parameters to arg's fields. $outer::inner reaches a
// nested struct's field.
@(private)
bind_named :: proc(stmt: ^Stmt, arg: any, loc: runtime.Source_Code_Location) {
	value := arg
	if pointer, is_pointer := runtime.type_info_base(type_info_of(value.id)).variant.(runtime.Type_Info_Pointer);
	   is_pointer {
		value = any{(^rawptr)(value.data)^, pointer.elem.id}
	}

	if _, is_struct := runtime.type_info_base(type_info_of(value.id)).variant.(runtime.Type_Info_Struct);
	   !is_struct || value.data == nil {
		bug(loc, "dsql: named parameters take a struct, not a %v", arg.id)
	}

	fields := fields_of(value.id, loc)
	count := int(sqlite3_bind_parameter_count(stmt))
	for index in 1 ..= count {
		param := sqlite3_bind_parameter_name(stmt, c.int(index))
		if param == nil || (^u8)(param)^ == '?' do bug(loc, "dsql: named parameters can't mix with ?")

		path, _ := strings.replace_all(string(param)[1:], "::", ".", context.temp_allocator)
		field, found := fields[path]
		if !found do bug(loc, "dsql: %s has no field in %v", param, value.id)

		bind_value(stmt, c.int(index), any{rawptr(uintptr(value.data) + field.offset), field.type.id}, loc)
	}
}
