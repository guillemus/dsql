#+private
package dsql

import "base:runtime"
import "core:c"
import "core:reflect"
import "core:strings"

// Binds args to the SQL's ? parameters, in order (?NNN takes argument NNN).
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
bind_named :: proc(statement: ^Stmt, arg: any, loc: runtime.Source_Code_Location) {
	value := arg
	arg_base := runtime.type_info_base(type_info_of(arg.id))
	if pointer, is_pointer := arg_base.variant.(^runtime.Type_Info_Pointer); is_pointer {
		value = any{(^rawptr)(arg.data)^, pointer.elem.id}
	}

	value_base := runtime.type_info_base(type_info_of(value.id))
	_, is_struct := value_base.variant.(^runtime.Type_Info_Struct)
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

// Binds one value to parameter index (from 1).
bind_value :: proc(statement: ^Stmt, index: c.int, value: any, loc: runtime.Source_Code_Location) {
	if value.id == nil || value.data == nil {
		sqlite3_bind_null(statement, index)
		return
	}

	base := runtime.type_info_base(type_info_of(value.id))
	#partial switch info in base.variant {
	case ^runtime.Type_Info_Integer:
		sqlite3_bind_int64(statement, index, int_load(value.data, base.size, info.signed))
	case ^runtime.Type_Info_Enum:
		backing_type := runtime.type_info_base(info.base)
		signed := backing_type.variant.(^runtime.Type_Info_Integer).signed
		sqlite3_bind_int64(statement, index, int_load(value.data, base.size, signed))
	case ^runtime.Type_Info_Float:
		switch base.size {
		case 4:
			sqlite3_bind_double(statement, index, f64((^f32)(value.data)^))
		case 8:
			sqlite3_bind_double(statement, index, (^f64)(value.data)^)
		case:
			bug(loc, "dsql: can't bind a %v; use f32 or f64", value.id)
		}
	case ^runtime.Type_Info_Boolean:
		flag: i64 = 0
		if int_load(value.data, base.size, false) != 0 {
			flag = 1
		}
		sqlite3_bind_int64(statement, index, flag)
	case ^runtime.Type_Info_String:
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
	case ^runtime.Type_Info_Slice:
		if !type_is_byte(info.elem) {
			bug(loc, "dsql: can't bind a %v; for IN lists use expand_in", value.id)
		}
		bind_bytes(statement, index, (^[]u8)(value.data)^)
	case ^runtime.Type_Info_Dynamic_Array:
		if !type_is_byte(info.elem) {
			bug(loc, "dsql: can't bind a %v; for IN lists use expand_in", value.id)
		}
		bind_bytes(statement, index, (^[dynamic]u8)(value.data)^[:])
	case ^runtime.Type_Info_Union:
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

bind_bytes :: proc(statement: ^Stmt, index: c.int, bytes: []u8) {
	// SQLite reads a nil pointer as NULL, so empty bytes point somewhere.
	data := raw_data(bytes)
	if len(bytes) == 0 do data = raw_data(string(" "))

	sqlite3_bind_blob(statement, index, data, c.int(len(bytes)), SQLITE_TRANSIENT)
}

// An argument's value may live only as long as the call; expand_in keeps a copy.
value_copy :: proc(value: any, allocator: runtime.Allocator) -> any {
	if value.id == nil || value.data == nil {
		return value
	}

	type_info := type_info_of(value.id)
	data, _ := runtime.mem_alloc_non_zeroed(type_info.size, type_info.align, allocator)
	runtime.mem_copy_non_overlapping(raw_data(data), value.data, type_info.size)
	return any{raw_data(data), value.id}
}

char_is_name_start :: proc(char: u8) -> bool {
	return char == '_' || (char >= 'a' && char <= 'z') || (char >= 'A' && char <= 'Z')
}
