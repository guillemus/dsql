#+private
package dsql

import "base:intrinsics"
import "base:runtime"
import "core:reflect"
import "core:strings"

// A field a column reads into or a :name binds from, by its path: name, a db tag, or
// outer.inner for a nested struct. using fields add no segment.
Field :: struct {
	offset: uintptr,
	type:   ^runtime.Type_Info,
}

// The struct's fields by path, in the temp allocator.
fields_get :: proc(T: typeid, loc: runtime.Source_Code_Location) -> map[string]Field {
	fields := make(map[string]Field, context.temp_allocator)
	fields_collect(&fields, T, type_info_of(T), "", 0, loc)
	return fields
}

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

		is_using: bool
		when intrinsics.type_has_field(runtime.Type_Info_Struct, "field_flags") {
			is_using = .Using in struct_info.field_flags[field_idx]
		} else {
			is_using = struct_info.usings[field_idx]
		}

		switch {
		case is_using && is_struct:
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

// The T of a Maybe(T).
maybe_inner :: proc(type: ^runtime.Type_Info) -> (^runtime.Type_Info, bool) {
	info, is_union := runtime.type_info_base(type).variant.(runtime.Type_Info_Union)
	if !is_union || len(info.variants) != 1 || info.no_nil {
		return nil, false
	}

	return info.variants[0], true
}

type_is_byte :: proc(type: ^runtime.Type_Info) -> bool {
	base := runtime.type_info_base(type)
	_, is_int := base.variant.(runtime.Type_Info_Integer)
	return is_int && base.size == 1
}

// A slice or dynamic array other than bytes: what expand_in spreads.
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

int_fits :: proc(value: i64, size: int, signed: bool) -> bool {
	if size >= 8 do return signed || value >= 0

	bits := uint(size * 8)
	if signed {
		limit := i64(1) << (bits - 1)
		return value >= -limit && value < limit
	}
	return value >= 0 && value < i64(1) << bits
}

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
