package tests

import "core:testing"
import "libs:dsql"

@(test)
a_query_compiles_once :: proc(t: ^testing.T) {
	db := memory_db(t)
	defer dsql.close(db)

	before := db.prepares
	count: i64
	for _ in 0 ..< 5 {
		expect_ok(t, dsql.get(db, &count, `SELECT count(*) FROM frames WHERE page = ?`, 1))
	}

	testing.expect_value(t, db.prepares - before, 1)
	testing.expect_value(t, count, 2)
}

@(test)
the_same_query_inside_its_own_cursor_gets_a_spare :: proc(t: ^testing.T) {
	db := memory_db(t)
	defer dsql.close(db)

	query :: `SELECT id FROM frames WHERE page = ? ORDER BY id`

	rows, err := dsql.rows_open(db, query, 1)
	expect_ok(t, err)
	defer dsql.rows_close(&rows)

	cached := dsql.cached_count(db)
	before := db.prepares
	seen := 0
	for dsql.rows_next(&rows) {
		id: i64
		dsql.rows_scan(&rows, &id)

		// The kept statement is stepping, so this one compiles a spare and frees it.
		inner: [dynamic]i64
		expect_ok(t, dsql.select(db, &inner, query, 2))
		testing.expect_value(t, len(inner), 1)
		delete(inner)
		seen += 1
	}

	testing.expect_value(t, seen, 2)
	testing.expect_value(t, db.prepares - before, 2)
	testing.expect_value(t, dsql.cached_count(db), cached)
	expect_ok(t, dsql.rows_close(&rows))

	// Closed, the kept statement serves again.
	before = db.prepares
	ids: [dynamic]i64
	defer delete(ids)
	expect_ok(t, dsql.select(db, &ids, query, 1))
	testing.expect_value(t, db.prepares, before)
}

@(test)
the_cache_drops_the_least_recently_used :: proc(t: ^testing.T) {
	db := memory_db(t, cache_size = 2)
	defer dsql.close(db)

	number: i64
	expect_ok(t, dsql.get(db, &number, `SELECT 1`))
	expect_ok(t, dsql.get(db, &number, `SELECT 2`))
	expect_ok(t, dsql.get(db, &number, `SELECT 1`))
	expect_ok(t, dsql.get(db, &number, `SELECT 3`))
	testing.expect_value(t, dsql.cached_count(db), 2)

	// SELECT 2 went; SELECT 1 was used since, so it stayed.
	before := db.prepares
	expect_ok(t, dsql.get(db, &number, `SELECT 1`))
	testing.expect_value(t, db.prepares, before)
	expect_ok(t, dsql.get(db, &number, `SELECT 2`))
	testing.expect_value(t, db.prepares, before + 1)
}

@(test)
a_cache_of_zero_keeps_nothing :: proc(t: ^testing.T) {
	db := memory_db(t, cache_size = 0)
	defer dsql.close(db)

	before := db.prepares
	number: i64
	for _ in 0 ..< 3 {
		expect_ok(t, dsql.get(db, &number, `SELECT 1`))
	}
	testing.expect_value(t, db.prepares - before, 3)
	testing.expect_value(t, dsql.cached_count(db), 0)
}

@(test)
a_schema_change_reshapes_a_kept_query :: proc(t: ^testing.T) {
	db := memory_db(t)
	defer dsql.close(db)

	query :: `SELECT * FROM kv WHERE k = ?`
	expect_ok(t, dsql.exec(db, `INSERT INTO kv VALUES ('a', 1)`))

	Two :: struct {
		k: string,
		v: i64,
	}
	two: Two
	expect_ok(t, dsql.get(db, &two, query, "a", allocator = context.temp_allocator))
	testing.expect_value(t, two.v, 1)

	// SQLite recompiles the kept statement, and * now has three columns.
	expect_ok(t, dsql.exec(db, `ALTER TABLE kv ADD COLUMN extra INTEGER NOT NULL DEFAULT 7`))

	Three :: struct {
		using two: Two,
		extra:     i64,
	}
	three: Three
	expect_ok(t, dsql.get(db, &three, query, "a", allocator = context.temp_allocator))
	testing.expect_value(t, three.extra, 7)

	// Each type keeps its own plan for the statement.
	Two_Again :: struct {
		k:     string,
		v:     i64,
		extra: Maybe(i64),
	}
	again: Two_Again
	expect_ok(t, dsql.get(db, &again, query, "a", allocator = context.temp_allocator))
	extra := again.extra.? or_else 0
	testing.expect_value(t, extra, 7)
}

@(test)
a_schema_change_a_kept_plan_no_longer_fits_is_scan :: proc(t: ^testing.T) {
	db := memory_db(t)
	defer dsql.close(db)

	captured: Log
	defer log_destroy(&captured)
	context.logger = log_capture(&captured)

	query :: `SELECT * FROM kv WHERE k = ?`
	expect_ok(t, dsql.exec(db, `INSERT INTO kv VALUES ('a', 1)`))

	Two :: struct {
		k: string,
		v: i64,
	}
	two: Two
	expect_ok(t, dsql.get(db, &two, query, "a", allocator = context.temp_allocator))

	// An older build reading a newer file: * now has a column Two has no field for.
	expect_ok(t, dsql.exec(db, `ALTER TABLE kv ADD COLUMN extra INTEGER NOT NULL DEFAULT 7`))
	testing.expect_value(t, dsql.get(db, &two, query, "a"), dsql.Error.Scan)
	expect_logged(t, &captured, `column "extra" has no field in Two`)
	log_clear(&captured)

	// The plan that no longer fits is dropped, so it fails the same way again.
	testing.expect_value(t, dsql.get(db, &two, query, "a"), dsql.Error.Scan)
	expect_logged(t, &captured, `column "extra" has no field in Two`)
}

@(test)
reads_end_so_other_writers_show_and_checkpoints_finish :: proc(t: ^testing.T) {
	path := file_path("snapshot")

	reader, err := dsql.open(path)
	expect_ok(t, err)
	defer dsql.close(reader)
	expect_ok(
		t,
		dsql.exec_script(
			reader,
			`PRAGMA journal_mode = WAL; CREATE TABLE n (v INTEGER); INSERT INTO n VALUES (1), (2);`,
		),
	)

	writer, writer_err := dsql.open(path)
	expect_ok(t, writer_err)
	defer dsql.close(writer)

	// get reads one row of two; a statement left there would keep its read open.
	v: i64
	expect_ok(t, dsql.get(reader, &v, `SELECT v FROM n ORDER BY v`))

	expect_ok(t, dsql.exec(writer, `INSERT INTO n VALUES (3)`))

	count: i64
	expect_ok(t, dsql.get(reader, &count, `SELECT count(*) FROM n`))
	testing.expect_value(t, count, 3)

	checkpoint: struct {
		busy, log, checkpointed: i64,
	}
	expect_ok(t, dsql.get(writer, &checkpoint, `PRAGMA wal_checkpoint(TRUNCATE)`))
	testing.expect_value(t, checkpoint.busy, 0)
}

@(test)
close_finalizes_kept_statements :: proc(t: ^testing.T) {
	db := memory_db(t)

	count: i64
	expect_ok(t, dsql.get(db, &count, `SELECT count(*) FROM pages`))
	testing.expect(t, dsql.cached_count(db) > 0)

	// sqlite3_close fails while any statement lives.
	expect_ok(t, dsql.close(db))
}
