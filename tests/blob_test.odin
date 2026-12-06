package tests

import "core:testing"
import "libs:dsql"

@(test)
blob_read_reads_the_head_of_a_cell :: proc(t: ^testing.T) {
	db := memory_db(t)
	defer dsql.close(db)

	head, err := dsql.blob_read(db, "frames", "html", 1, 3, allocator = context.temp_allocator)
	expect_ok(t, err)
	testing.expect_value(t, string(head), "<di")

	tail, tail_err := dsql.blob_read(db, "frames", "html", 1, 100, offset = 4, allocator = context.temp_allocator)
	expect_ok(t, tail_err)
	testing.expect_value(t, string(tail), "/>")

	deps, deps_err := dsql.blob_read(db, "frames", "deps", 1, 100, allocator = context.temp_allocator)
	expect_ok(t, deps_err)
	testing.expect_value(t, len(deps), 2)
	testing.expect_value(t, deps[1], 2)
}

@(test)
blob_read_of_a_missing_row_is_no_rows :: proc(t: ^testing.T) {
	db := memory_db(t)
	defer dsql.close(db)

	captured: Log
	defer log_destroy(&captured)
	context.logger = log_capture(&captured)

	bytes, err := dsql.blob_read(db, "frames", "html", 99, 10)
	testing.expect_value(t, err, dsql.Error.No_Rows)
	testing.expect_value(t, len(bytes), 0)
	testing.expect_value(t, len(captured.lines), 0)
}

@(test)
blob_read_of_a_missing_column_is_sql :: proc(t: ^testing.T) {
	db := memory_db(t)
	defer dsql.close(db)

	captured: Log
	defer log_destroy(&captured)
	context.logger = log_capture(&captured)

	_, err := dsql.blob_read(db, "frames", "nope", 1, 10)
	testing.expect_value(t, err, dsql.Error.SQL)
	expect_logged(t, &captured, "blob_read frames.nope, row 1")
}

@(test)
transaction_active_is_true_inside_begin :: proc(t: ^testing.T) {
	db := memory_db(t)
	defer dsql.close(db)

	testing.expect(t, !dsql.transaction_active(db))
	expect_ok(t, dsql.exec(db, `BEGIN`))
	testing.expect(t, dsql.transaction_active(db))
	expect_ok(t, dsql.exec(db, `ROLLBACK`))
	testing.expect(t, !dsql.transaction_active(db))
}

@(test)
busy_timeout_set_zero_fails_at_once :: proc(t: ^testing.T) {
	path := file_path("busy_timeout_set")

	db, err := dsql.open(path)
	expect_ok(t, err)
	defer dsql.close(db)
	expect_ok(t, dsql.exec(db, `CREATE TABLE n (v INTEGER)`))

	other, other_err := dsql.open(path)
	expect_ok(t, other_err)
	defer dsql.close(other)
	dsql.busy_timeout_set(other, 0)

	captured: Log
	defer log_destroy(&captured)
	context.logger = log_capture(&captured)

	expect_ok(t, dsql.exec(db, `BEGIN IMMEDIATE`))
	testing.expect_value(t, dsql.exec(other, `INSERT INTO n VALUES (1)`), dsql.Error.Busy)
	expect_ok(t, dsql.exec(db, `ROLLBACK`))
}

@(test)
thread_safe_is_on :: proc(t: ^testing.T) {
	testing.expect(t, dsql.thread_safe())
}
