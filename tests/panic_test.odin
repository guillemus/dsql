package tests

import "core:testing"
import "libs:dsql"

// Each mistake panics with a message naming it. A test can expect one panic, so one each.
// A panic skips the closes, so each test keeps its memory in an arena the leak check doesn't see.

@(test)
panics_on_a_column_without_a_field :: proc(t: ^testing.T) {
	context.allocator = untracked()
	db := memory_db(t)
	testing.expect_assert_message(t, `dsql: column "position" has no field in Page`)

	page: Page
	dsql.get(db, &page, `SELECT id, name, position FROM pages WHERE id = 1`, allocator = context.temp_allocator)
}

@(test)
panics_on_null_into_a_plain_field :: proc(t: ^testing.T) {
	context.allocator = untracked()
	db := memory_db(t)
	testing.expect_assert_message(t, `dsql: column "camera.x" is NULL but Page.camera.x is f64; use Maybe(f64)`)

	page: Page
	dsql.get(db, &page, `SELECT id, cam_x AS "camera.x" FROM pages WHERE id = 2`)
}

@(test)
panics_on_text_into_an_integer :: proc(t: ^testing.T) {
	context.allocator = untracked()
	db := memory_db(t)
	testing.expect_assert_message(t, `dsql: column "name" holds TEXT but the destination is i64`)

	number: i64
	dsql.get(db, &number, `SELECT name FROM pages WHERE id = 1`)
}

@(test)
panics_when_a_number_does_not_fit :: proc(t: ^testing.T) {
	context.allocator = untracked()
	db := memory_db(t)
	testing.expect_assert_message(t, `dsql: column "300" holds 300, which doesn't fit the destination (u8)`)

	small: u8
	dsql.get(db, &small, `SELECT 300`)
}

@(test)
panics_on_bad_sql :: proc(t: ^testing.T) {
	context.allocator = untracked()
	db := memory_db(t)
	testing.expect_assert_message(t, "dsql: no such table: missing\nSELECT * FROM missing")

	dsql.exec(db, `SELECT * FROM missing`)
}

@(test)
panics_on_a_double_quoted_string :: proc(t: ^testing.T) {
	context.allocator = untracked()
	db := memory_db(t)
	testing.expect_assert_message(
		t,
		`dsql: no such column: "Home" - should this be a string literal in single-quotes?` +
		"\nSELECT id FROM pages WHERE name = \"Home\"",
	)

	id: i64
	dsql.get(db, &id, `SELECT id FROM pages WHERE name = "Home"`)
}

@(test)
panics_on_the_wrong_number_of_arguments :: proc(t: ^testing.T) {
	context.allocator = untracked()
	db := memory_db(t)
	testing.expect_assert_message(t, "dsql: the SQL takes 2 arguments but got 1")

	dsql.exec(db, `UPDATE pages SET name = ? WHERE id = ?`, "x")
}

@(test)
panics_on_a_list_without_expand_in :: proc(t: ^testing.T) {
	context.allocator = untracked()
	db := memory_db(t)
	testing.expect_assert_message(t, "dsql: can't bind a []i64; for IN lists use expand_in")

	dsql.exec(db, `DELETE FROM frames WHERE id IN (?)`, []i64{1, 2})
}

@(test)
panics_on_a_named_parameter_in_exec :: proc(t: ^testing.T) {
	context.allocator = untracked()
	db := memory_db(t)
	testing.expect_assert_message(t, "dsql: :id is a named parameter; use named_exec or named_get")

	dsql.exec(db, `DELETE FROM frames WHERE id = :id`, 1)
}

@(test)
panics_on_a_name_no_field_holds :: proc(t: ^testing.T) {
	context.allocator = untracked()
	db := memory_db(t)
	testing.expect_assert_message(t, "dsql: :title has no field in Frame")

	dsql.named_exec(db, `UPDATE frames SET name = :title WHERE id = :id`, Frame{id = 1})
}

@(test)
panics_on_a_question_mark_in_named_exec :: proc(t: ^testing.T) {
	context.allocator = untracked()
	db := memory_db(t)
	testing.expect_assert_message(t, "dsql: named parameters can't mix with ?")

	dsql.named_exec(db, `UPDATE frames SET name = :name WHERE id = ?`, Frame{id = 1})
}

@(test)
panics_on_named_exec_without_a_struct :: proc(t: ^testing.T) {
	context.allocator = untracked()
	db := memory_db(t)
	testing.expect_assert_message(t, "dsql: named parameters take a struct, not a int")

	dsql.named_exec(db, `DELETE FROM frames WHERE id = :id`, 1)
}

@(test)
panics_on_two_statements_in_one_call :: proc(t: ^testing.T) {
	context.allocator = untracked()
	db := memory_db(t)
	testing.expect_assert_message(
		t,
		"dsql: one statement per call; run several with exec_script\nDELETE FROM kv; DELETE FROM kv",
	)

	dsql.exec(db, `DELETE FROM kv; DELETE FROM kv`)
}

@(test)
panics_on_two_columns_into_one_value :: proc(t: ^testing.T) {
	context.allocator = untracked()
	db := memory_db(t)
	testing.expect_assert_message(t, "dsql: a i64 takes one column but the query returns 2")

	number: i64
	dsql.get(db, &number, `SELECT 1, 2`)
}

@(test)
panics_on_two_columns_with_one_name :: proc(t: ^testing.T) {
	context.allocator = untracked()
	db := memory_db(t)
	testing.expect_assert_message(t, `dsql: two columns are named "id"; name them apart with AS`)

	both: struct {
		id: i64,
	}
	dsql.get(db, &both, `SELECT f.id, g.id FROM frames f JOIN pages g ON g.id = f.page`)
}

@(test)
panics_on_a_field_type_it_cant_read :: proc(t: ^testing.T) {
	context.allocator = untracked()
	db := memory_db(t)
	testing.expect_assert_message(t, "dsql: Wrong.camera is a [3]f64, which dsql can't read")

	Wrong :: struct {
		camera: [3]f64,
	}
	wrong: Wrong
	dsql.get(db, &wrong, `SELECT 1 AS camera`)
}

@(test)
panics_when_using_and_a_field_share_a_name :: proc(t: ^testing.T) {
	context.allocator = untracked()
	db := memory_db(t)
	testing.expect_assert_message(t, `dsql: two fields of Twice take the column "name"`)

	Twice :: struct {
		using frame: Frame,
		title:       string `db:"name"`,
	}
	twice: Twice
	dsql.get(db, &twice, `SELECT name FROM frames WHERE id = 1`)
}

@(test)
panics_on_expand_in_with_a_name :: proc(t: ^testing.T) {
	testing.expect_assert_message(t, "dsql: expand_in takes ? parameters, not : names")

	_, _, _ = dsql.expand_in(`SELECT * FROM frames WHERE id IN (?) AND page = :page`, []i64{1})
}
