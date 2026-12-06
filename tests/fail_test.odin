package tests

import "core:strings"
import "core:testing"
import "libs:dsql"

@(test)
a_foreign_key_failure_is_logged :: proc(t: ^testing.T) {
	db := memory_db(t)
	defer dsql.close(db)

	captured: Log
	defer log_destroy(&captured)
	context.logger = capture(&captured)

	testing.expect(t, !dsql.exec(db, `INSERT INTO pages (project, name) VALUES (?, ?)`, 99, "Orphan"))
	expect_logged(t, &captured, "FOREIGN KEY constraint failed")
	testing.expect(t, len(captured.lines) == 1 && strings.contains(captured.lines[0].text, "INSERT INTO pages"))
}

@(test)
constraint_failures_are_logged :: proc(t: ^testing.T) {
	db := memory_db(t)
	defer dsql.close(db)

	cases := [?]struct {
		sql:  string,
		arg:  any,
		want: string,
	} {
		{`INSERT INTO projects (id, name) VALUES (1, ?)`, "Again", "UNIQUE constraint failed: projects.id"},
		{`INSERT INTO projects (name) VALUES (?)`, nil, "NOT NULL constraint failed: projects.name"},
		{`INSERT INTO kv (k, v) VALUES ('a', ?)`, "bad", "CHECK constraint failed"},
	}

	for c in cases {
		captured: Log
		context.logger = capture(&captured)
		testing.expect(t, !dsql.exec(db, c.sql, c.arg))
		expect_logged(t, &captured, c.want)
		log_destroy(&captured)
	}

	// A failed statement leaves the connection usable.
	testing.expect(t, dsql.exec(db, `INSERT INTO kv (k, v) VALUES ('a', 'good')`))
}

@(test)
a_locked_database_fails_and_recovers :: proc(t: ^testing.T) {
	path := file_path("locked")

	writer, ok := dsql.open(path)
	testing.expect(t, ok)
	defer dsql.close(writer)
	testing.expect(t, dsql.exec_script(writer, `PRAGMA journal_mode = WAL; CREATE TABLE n (v INTEGER);`))

	// No busy timeout, so it fails at once instead of waiting.
	other, other_ok := dsql.open(path, busy_ms = 0)
	testing.expect(t, other_ok)
	defer dsql.close(other)

	testing.expect(t, dsql.exec(writer, `BEGIN IMMEDIATE`))
	testing.expect(t, dsql.exec(writer, `INSERT INTO n VALUES (1)`))

	{
		captured: Log
		defer log_destroy(&captured)
		context.logger = capture(&captured)
		testing.expect(t, !dsql.exec(other, `INSERT INTO n VALUES (2)`))
		expect_logged(t, &captured, "database is locked")
	}

	testing.expect(t, dsql.exec(writer, `COMMIT`))
	testing.expect(t, dsql.exec(other, `INSERT INTO n VALUES (2)`))

	count: i64
	testing.expect(t, dsql.get(writer, &count, `SELECT count(*) FROM n`))
	testing.expect_value(t, count, 2)
}

@(test)
a_read_only_connection_refuses_writes :: proc(t: ^testing.T) {
	path := file_path("read_only")

	writer, ok := dsql.open(path)
	testing.expect(t, ok)
	testing.expect(t, dsql.exec_script(writer, `CREATE TABLE n (v INTEGER); INSERT INTO n VALUES (1);`))
	testing.expect(t, dsql.close(writer))

	reader, reader_ok := dsql.open(path, read_only = true)
	testing.expect(t, reader_ok)
	defer dsql.close(reader)

	captured: Log
	defer log_destroy(&captured)
	context.logger = capture(&captured)

	testing.expect(t, !dsql.exec(reader, `INSERT INTO n VALUES (2)`))
	expect_logged(t, &captured, "attempt to write a readonly database")

	count: i64
	testing.expect(t, dsql.get(reader, &count, `SELECT count(*) FROM n`))
	testing.expect_value(t, count, 1)
}

@(test)
opening_a_missing_folder_fails :: proc(t: ^testing.T) {
	captured: Log
	defer log_destroy(&captured)
	context.logger = capture(&captured)

	db, ok := dsql.open("build/test-db/missing/folder/x.db")
	testing.expect(t, !ok)
	testing.expect(t, db == nil)
	expect_logged(t, &captured, "can't open")
}

@(test)
a_failing_script_is_logged :: proc(t: ^testing.T) {
	db := memory_db(t)
	defer dsql.close(db)

	captured: Log
	defer log_destroy(&captured)
	context.logger = capture(&captured)

	testing.expect(t, !dsql.exec_script(db, `INSERT INTO kv VALUES ('x', 1); INSERT INTO kv VALUES ('x', 2);`))
	expect_logged(t, &captured, "UNIQUE constraint failed: kv.k")
}
