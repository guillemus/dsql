package tests

import "core:testing"
import "libs:dsql"

@(test)
exec_and_insert_write_rows :: proc(t: ^testing.T) {
	db := memory_db(t)
	defer dsql.close(db)

	id, ok := dsql.insert(db, `INSERT INTO pages (project, name) VALUES (?, ?)`, 1, "About")
	testing.expect(t, ok)
	testing.expect_value(t, id, 3)

	testing.expect(t, dsql.exec(db, `UPDATE pages SET position = position + 10 WHERE project = ?`, 1))
	testing.expect_value(t, dsql.changes(db), 3)

	position: i64
	testing.expect(t, dsql.get(db, &position, `SELECT position FROM pages WHERE id = ?`, id))
	testing.expect_value(t, position, 10)
}

@(test)
exec_runs_returning_to_the_end :: proc(t: ^testing.T) {
	db := memory_db(t)
	defer dsql.close(db)

	// Every row's update applies even though exec skips the rows it returns.
	testing.expect(t, dsql.exec(db, `UPDATE frames SET x = x + 1 RETURNING id`))
	total: f64
	testing.expect(t, dsql.get(db, &total, `SELECT sum(x) FROM frames`))
	testing.expect_value(t, total, 9.5)
}

@(test)
get_reads_what_returning_gives_back :: proc(t: ^testing.T) {
	db := memory_db(t)
	defer dsql.close(db)

	query :: `
		INSERT INTO pages (project, name, position)
		VALUES (?1, ?2, (SELECT coalesce(max(position), -1) + 1 FROM pages WHERE project = ?1))
		RETURNING id, position`

	made: struct {
		id, position: i64,
	}
	testing.expect(t, dsql.get(db, &made, query, 1, "Third"))
	testing.expect_value(t, made.id, 3)
	testing.expect_value(t, made.position, 2)
}

Frame_Write :: struct {
	using frame: Frame,
	html:        string,
	camera:      Camera,
}

@(test)
named_exec_binds_struct_fields :: proc(t: ^testing.T) {
	db := memory_db(t)
	defer dsql.close(db)

	row := Frame_Write {
		frame = Frame{id = 9, page = 2, name = "Footer", x = 3, y = 4, kind = "note"},
		html = "<footer/>",
		camera = Camera{x = 1, y = 2, zoom = 3},
	}

	upsert :: `
		INSERT INTO frames (id, page, name, x, y, html, kind, parent)
		VALUES (:id, :page, :name, $camera::x, @y, :html, :kind, :parent)
		ON CONFLICT (id) DO UPDATE SET name = excluded.name`
	testing.expect(t, dsql.named_exec(db, upsert, row))

	stored: Frame_Write
	query :: `SELECT id, page, name, x, y, kind, parent, html FROM frames WHERE id = 9`
	testing.expect(t, dsql.get(db, &stored, query))
	defer delete(stored.name)
	defer delete(stored.kind)
	defer delete(stored.html)

	testing.expect_value(t, stored.x, 1)
	testing.expect_value(t, stored.y, 4)
	testing.expect_value(t, stored.html, "<footer/>")
	testing.expect_value(t, stored.kind, "note")
	testing.expect_value(t, stored.parent, nil)

	// A pointer to the struct works too, and the conflict updates the name.
	row.name = "Renamed"
	testing.expect(t, dsql.named_exec(db, upsert, &row))
	name: string
	testing.expect(t, dsql.get(db, &name, `SELECT name FROM frames WHERE id = 9`))
	defer delete(name)
	testing.expect_value(t, name, "Renamed")
}

@(test)
named_get_reads_back_an_insert :: proc(t: ^testing.T) {
	db := memory_db(t)
	defer dsql.close(db)

	query :: `
		INSERT INTO frames (page, name, x, y, parent)
		VALUES (:page, :name, :x, :y, :parent)
		RETURNING id, (SELECT count(*) FROM frames WHERE page = :page) AS siblings`

	made: struct {
		id, siblings: i64,
	}
	frame := Frame {
		page   = 1,
		name   = "Badge",
		x      = 1,
		y      = 1,
		parent = 2,
	}
	testing.expect(t, dsql.named_get(db, &made, query, frame))
	testing.expect_value(t, made.id, 4)
	testing.expect_value(t, made.siblings, 3)

	parent: Maybe(i64)
	testing.expect(t, dsql.get(db, &parent, `SELECT parent FROM frames WHERE id = 4`))
	testing.expect_value(t, parent.? or_else 0, 2)
}

@(test)
every_kind_of_argument_binds :: proc(t: ^testing.T) {
	db := memory_db(t)
	defer dsql.close(db)

	none: Maybe(i64)
	some: Maybe(string) = "maybe"
	binary := []u8{0, 1, 2, 0}
	grown := make([dynamic]u8, context.temp_allocator)
	append(&grown, 9, 8)
	name: cstring = "cstring"
	small: u16 = 65535
	wide: f32 = 0.5

	Row :: struct {
		null_value, none, kind, yes, id, small: Maybe(i64),
		wide:                                   f64,
		empty, some, name, nul:                 Maybe(string),
		empty_blob, binary, grown, blob:        Maybe([]u8),
	}

	query :: `
		SELECT ? AS null_value, ? AS none, ? AS kind, ? AS yes, ? AS id, ? AS small, ? AS wide,
			? AS empty, ? AS some, ? AS name, ? AS nul, ? AS empty_blob, ? AS binary, ? AS grown,
			? AS blob`

	row: Row
	testing.expect(
		t,
		dsql.get(
			db,
			&row,
			query,
			nil,
			none,
			Kind.Component,
			true,
			Frame_Id(42),
			small,
			wide,
			"",
			some,
			name,
			"a\x00b",
			[]u8{},
			binary,
			grown,
			Blob{7},
			allocator = context.temp_allocator,
		),
	)

	testing.expect_value(t, row.null_value, nil)
	testing.expect_value(t, row.none, nil)
	testing.expect_value(t, row.kind.? or_else -1, 1)
	testing.expect_value(t, row.yes.? or_else -1, 1)
	testing.expect_value(t, row.id.? or_else -1, 42)
	testing.expect_value(t, row.small.? or_else -1, 65535)
	testing.expect_value(t, row.wide, 0.5)
	testing.expect_value(t, row.empty.? or_else "null", "")
	testing.expect_value(t, row.some.? or_else "null", "maybe")
	testing.expect_value(t, row.name.? or_else "null", "cstring")
	testing.expect_value(t, row.nul.? or_else "null", "a\x00b")

	empty_blob, has_empty := row.empty_blob.?
	testing.expect(t, has_empty)
	testing.expect_value(t, len(empty_blob), 0)

	stored := row.binary.? or_else nil
	testing.expect_value(t, len(stored), 4)
	testing.expect_value(t, stored[3], 0)
	testing.expect_value(t, len(row.grown.? or_else nil), 2)
	testing.expect_value(t, (row.blob.? or_else nil)[0], 7)
}

@(test)
numbered_parameters_take_arguments_by_number :: proc(t: ^testing.T) {
	db := memory_db(t)
	defer dsql.close(db)

	pair: struct {
		a, b: i64,
	}
	testing.expect(t, dsql.get(db, &pair, `SELECT ?2 AS a, ?1 + ?2 AS b`, 1, 10))
	testing.expect_value(t, pair.a, 10)
	testing.expect_value(t, pair.b, 11)
}

@(test)
expand_in_spreads_lists :: proc(t: ^testing.T) {
	db := memory_db(t)
	defer dsql.close(db)

	ids := []i64{1, 3}
	query :: `
		SELECT name -- a ? in a comment stays
		FROM frames
		WHERE id IN (?) AND name != '?' AND page > ? /* and ? here */
		ORDER BY id`

	sql, args, ok := dsql.expand_in(query, ids, 0)
	testing.expect(t, ok)
	testing.expect_value(t, len(args), 3)

	names := make([dynamic]string, context.temp_allocator)
	testing.expect(t, dsql.select(db, &names, sql, ..args))
	testing.expect_value(t, len(names), 2)
	testing.expect_value(t, names[1], "Form")

	kinds := make([dynamic]string, context.temp_allocator)
	append(&kinds, "design", "note")
	sql, args, ok = dsql.expand_in(`SELECT count(*) FROM frames WHERE kind IN (?) AND deps = ?`, kinds, []u8{1, 2})
	testing.expect(t, ok)
	testing.expect_value(t, len(args), 3)

	count: i64
	testing.expect(t, dsql.get(db, &count, sql, ..args))
	testing.expect_value(t, count, 1)
}

@(test)
expand_in_refuses_an_empty_list :: proc(t: ^testing.T) {
	captured: Log
	defer log_destroy(&captured)
	context.logger = capture(&captured)

	_, _, ok := dsql.expand_in(`SELECT 1 WHERE 1 IN (?)`, []i64{})
	testing.expect(t, !ok)
	expect_logged(t, &captured, "empty list for argument 1")
}

@(test)
transactions_commit_and_roll_back :: proc(t: ^testing.T) {
	db := memory_db(t)
	defer dsql.close(db)

	testing.expect(t, dsql.exec(db, `BEGIN`))
	testing.expect(t, dsql.exec(db, `DELETE FROM frames`))
	testing.expect(t, dsql.exec(db, `ROLLBACK`))

	count: i64
	testing.expect(t, dsql.get(db, &count, `SELECT count(*) FROM frames`))
	testing.expect_value(t, count, 3)

	testing.expect(t, dsql.exec(db, `BEGIN IMMEDIATE`))
	testing.expect(t, dsql.exec(db, `DELETE FROM frames WHERE id = ?`, 3))
	testing.expect(t, dsql.exec(db, `COMMIT`))
	testing.expect(t, dsql.get(db, &count, `SELECT count(*) FROM frames`))
	testing.expect_value(t, count, 2)
}
