package tests

import "core:testing"
import "libs:dsql"

// Each mistake panics with a message naming it. A test can expect one panic, so one each.
// A panic skips the closes, so each test keeps its memory in an arena the leak check doesn't see.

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
