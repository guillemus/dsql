package tests

import "core:testing"
import "libs:dsql"

@(test)
a_query_compiles_once :: proc(t: ^testing.T) {
	db := memory_db(t)
	defer dsql.close(db)

	before := db.prepares
	count: i64
	for _ in 0 ..< 5 do testing.expect(t, dsql.get(db, &count, `SELECT count(*) FROM frames WHERE page = ?`, 1))

	testing.expect_value(t, db.prepares - before, 1)
	testing.expect_value(t, count, 2)
}

@(test)
the_same_query_inside_its_own_cursor_gets_a_spare :: proc(t: ^testing.T) {
	db := memory_db(t)
	defer dsql.close(db)

	query :: `SELECT id FROM frames WHERE page = ? ORDER BY id`

	rows, ok := dsql.rows_open(db, query, 1)
	testing.expect(t, ok)
	defer dsql.rows_close(&rows)

	cached := dsql.cached_count(db)
	before := db.prepares
	seen := 0
	for dsql.rows_next(&rows) {
		id: i64
		dsql.rows_scan(&rows, &id)

		// The kept statement is stepping, so this one compiles a spare and frees it.
		inner: [dynamic]i64
		testing.expect(t, dsql.select(db, &inner, query, 2))
		testing.expect_value(t, len(inner), 1)
		delete(inner)
		seen += 1
	}

	testing.expect_value(t, seen, 2)
	testing.expect_value(t, db.prepares - before, 2)
	testing.expect_value(t, dsql.cached_count(db), cached)
	testing.expect(t, dsql.rows_close(&rows))

	// Closed, the kept statement serves again.
	before = db.prepares
	ids: [dynamic]i64
	defer delete(ids)
	testing.expect(t, dsql.select(db, &ids, query, 1))
	testing.expect_value(t, db.prepares, before)
}

@(test)
the_cache_drops_the_least_recently_used :: proc(t: ^testing.T) {
	db := memory_db(t, cache_size = 2)
	defer dsql.close(db)

	n: i64
	testing.expect(t, dsql.get(db, &n, `SELECT 1`))
	testing.expect(t, dsql.get(db, &n, `SELECT 2`))
	testing.expect(t, dsql.get(db, &n, `SELECT 1`))
	testing.expect(t, dsql.get(db, &n, `SELECT 3`))
	testing.expect_value(t, dsql.cached_count(db), 2)

	// SELECT 2 went; SELECT 1 was used since, so it stayed.
	before := db.prepares
	testing.expect(t, dsql.get(db, &n, `SELECT 1`))
	testing.expect_value(t, db.prepares, before)
	testing.expect(t, dsql.get(db, &n, `SELECT 2`))
	testing.expect_value(t, db.prepares, before + 1)
}

@(test)
a_cache_of_zero_keeps_nothing :: proc(t: ^testing.T) {
	db := memory_db(t, cache_size = 0)
	defer dsql.close(db)

	before := db.prepares
	n: i64
	for _ in 0 ..< 3 do testing.expect(t, dsql.get(db, &n, `SELECT 1`))
	testing.expect_value(t, db.prepares - before, 3)
	testing.expect_value(t, dsql.cached_count(db), 0)
}

@(test)
a_schema_change_reshapes_a_kept_query :: proc(t: ^testing.T) {
	db := memory_db(t)
	defer dsql.close(db)

	query :: `SELECT * FROM kv WHERE k = ?`
	testing.expect(t, dsql.exec(db, `INSERT INTO kv VALUES ('a', 1)`))

	Two :: struct {
		k: string,
		v: i64,
	}
	two: Two
	testing.expect(t, dsql.get(db, &two, query, "a", allocator = context.temp_allocator))
	testing.expect_value(t, two.v, 1)

	// SQLite recompiles the kept statement, and * now has three columns.
	testing.expect(t, dsql.exec(db, `ALTER TABLE kv ADD COLUMN extra INTEGER NOT NULL DEFAULT 7`))

	Three :: struct {
		using two: Two,
		extra:     i64,
	}
	three: Three
	testing.expect(t, dsql.get(db, &three, query, "a", allocator = context.temp_allocator))
	testing.expect_value(t, three.extra, 7)

	// Each type keeps its own plan for the statement.
	Two_Again :: struct {
		k:     string,
		v:     i64,
		extra: Maybe(i64),
	}
	again: Two_Again
	testing.expect(t, dsql.get(db, &again, query, "a", allocator = context.temp_allocator))
	testing.expect_value(t, again.extra.? or_else 0, 7)
}

@(test)
reads_end_so_other_writers_show_and_checkpoints_finish :: proc(t: ^testing.T) {
	path := file_path("snapshot")

	reader, ok := dsql.open(path)
	testing.expect(t, ok)
	defer dsql.close(reader)
	testing.expect(
		t,
		dsql.exec_script(
			reader,
			`PRAGMA journal_mode = WAL; CREATE TABLE n (v INTEGER); INSERT INTO n VALUES (1), (2);`,
		),
	)

	writer, writer_ok := dsql.open(path)
	testing.expect(t, writer_ok)
	defer dsql.close(writer)

	// get reads one row of two; a statement left there would keep its read open.
	v: i64
	testing.expect(t, dsql.get(reader, &v, `SELECT v FROM n ORDER BY v`))

	testing.expect(t, dsql.exec(writer, `INSERT INTO n VALUES (3)`))

	count: i64
	testing.expect(t, dsql.get(reader, &count, `SELECT count(*) FROM n`))
	testing.expect_value(t, count, 3)

	checkpoint: struct {
		busy, log, checkpointed: i64,
	}
	testing.expect(t, dsql.get(writer, &checkpoint, `PRAGMA wal_checkpoint(TRUNCATE)`))
	testing.expect_value(t, checkpoint.busy, 0)
}

@(test)
close_finalizes_kept_statements :: proc(t: ^testing.T) {
	db := memory_db(t)

	n: i64
	testing.expect(t, dsql.get(db, &n, `SELECT count(*) FROM pages`))
	testing.expect(t, dsql.cached_count(db) > 0)

	// sqlite3_close fails while any statement lives.
	testing.expect(t, dsql.close(db))
}
