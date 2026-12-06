package tests

import "core:testing"
import "libs:dsql"

@(test)
a_missing_parent_is_foreign_key :: proc(t: ^testing.T) {
	db := memory_db(t)
	defer dsql.close(db)

	captured: Log
	defer log_destroy(&captured)
	context.logger = log_capture(&captured)

	err := dsql.exec(db, `INSERT INTO pages (project, name) VALUES (?, ?)`, 99, "Orphan")
	testing.expect_value(t, err, dsql.Error.Foreign_Key)
	testing.expect_value(t, dsql.error_message(db), "FOREIGN KEY constraint failed")
	testing.expect_value(t, len(captured.lines), 0)
}

@(test)
constraint_failures_have_their_kind :: proc(t: ^testing.T) {
	db := memory_db(t)
	defer dsql.close(db)

	captured: Log
	defer log_destroy(&captured)
	context.logger = log_capture(&captured)

	cases := [?]struct {
		sql:     string,
		arg:     any,
		want:    dsql.Error,
		message: string,
	} {
		{`INSERT INTO projects (id, name) VALUES (1, ?)`, "Again", .Unique, "UNIQUE constraint failed: projects.id"},
		{`INSERT INTO kv (k, v) VALUES ('x', 1), (?, 2)`, "x", .Unique, "UNIQUE constraint failed: kv.k"},
		{`INSERT INTO projects (name) VALUES (?)`, nil, .Constraint, "NOT NULL constraint failed: projects.name"},
		{
			`INSERT INTO kv (k, v) VALUES ('a', ?)`,
			"bad",
			.Constraint,
			"CHECK constraint failed: v IS NULL OR v != 'bad'",
		},
	}

	for test_case in cases {
		testing.expect_value(t, dsql.exec(db, test_case.sql, test_case.arg), test_case.want)
		testing.expect_value(t, dsql.error_message(db), test_case.message)
	}
	testing.expect_value(t, len(captured.lines), 0)

	// A failed statement leaves the connection usable.
	expect_ok(t, dsql.exec(db, `INSERT INTO kv (k, v) VALUES ('a', 'good')`))
}

@(test)
no_rows_is_returned_not_logged :: proc(t: ^testing.T) {
	db := memory_db(t)
	defer dsql.close(db)

	captured: Log
	defer log_destroy(&captured)
	context.logger = log_capture(&captured)

	name: string
	testing.expect_value(t, dsql.get(db, &name, `SELECT name FROM projects WHERE id = ?`, 99), dsql.Error.No_Rows)
	testing.expect_value(t, len(captured.lines), 0)
}

@(test)
a_locked_database_fails_and_recovers :: proc(t: ^testing.T) {
	path := file_path("locked")

	writer, err := dsql.open(path)
	expect_ok(t, err)
	defer dsql.close(writer)
	expect_ok(t, dsql.exec_script(writer, `PRAGMA journal_mode = WAL; CREATE TABLE n (v INTEGER);`))

	// No busy timeout, so it fails at once instead of waiting.
	other, other_err := dsql.open(path, busy_ms = 0)
	expect_ok(t, other_err)
	defer dsql.close(other)

	expect_ok(t, dsql.exec(writer, `BEGIN IMMEDIATE`))
	expect_ok(t, dsql.exec(writer, `INSERT INTO n VALUES (1)`))

	{
		captured: Log
		defer log_destroy(&captured)
		context.logger = log_capture(&captured)
		testing.expect_value(t, dsql.exec(other, `INSERT INTO n VALUES (2)`), dsql.Error.Busy)
		expect_logged(t, &captured, "database is locked")
	}

	expect_ok(t, dsql.exec(writer, `COMMIT`))
	expect_ok(t, dsql.exec(other, `INSERT INTO n VALUES (2)`))

	count: i64
	expect_ok(t, dsql.get(writer, &count, `SELECT count(*) FROM n`))
	testing.expect_value(t, count, 2)
}

@(test)
a_read_only_connection_refuses_writes :: proc(t: ^testing.T) {
	path := file_path("read_only")

	writer, err := dsql.open(path)
	expect_ok(t, err)
	expect_ok(t, dsql.exec_script(writer, `CREATE TABLE n (v INTEGER); INSERT INTO n VALUES (1);`))
	expect_ok(t, dsql.close(writer))

	reader, reader_err := dsql.open(path, read_only = true)
	expect_ok(t, reader_err)
	defer dsql.close(reader)

	captured: Log
	defer log_destroy(&captured)
	context.logger = log_capture(&captured)

	testing.expect_value(t, dsql.exec(reader, `INSERT INTO n VALUES (2)`), dsql.Error.Read_Only)
	expect_logged(t, &captured, "attempt to write a readonly database")

	count: i64
	expect_ok(t, dsql.get(reader, &count, `SELECT count(*) FROM n`))
	testing.expect_value(t, count, 1)
}

@(test)
opening_a_missing_folder_fails :: proc(t: ^testing.T) {
	captured: Log
	defer log_destroy(&captured)
	context.logger = log_capture(&captured)

	db, err := dsql.open("build/test-db/missing/folder/x.db")
	testing.expect_value(t, err, dsql.Error.IO)
	testing.expect(t, db == nil)
	expect_logged(t, &captured, "can't open")
}

@(test)
a_failing_script_returns_its_error :: proc(t: ^testing.T) {
	db := memory_db(t)
	defer dsql.close(db)

	captured: Log
	defer log_destroy(&captured)
	context.logger = log_capture(&captured)

	err := dsql.exec_script(db, `INSERT INTO kv VALUES ('x', 1); INSERT INTO kv VALUES ('x', 2);`)
	testing.expect_value(t, err, dsql.Error.Unique)
	testing.expect_value(t, dsql.error_message(db), "UNIQUE constraint failed: kv.k")
	testing.expect_value(t, len(captured.lines), 0)
}
