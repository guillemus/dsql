package tests

import "core:mem"
import "core:strings"
import "core:testing"
import "libs:dsql"

PAGE_GET :: `
	SELECT id, name,
		coalesce(cam_x, 0) AS "camera.x",
		coalesce(cam_y, 0) AS "camera.y",
		coalesce(zoom, 0) AS "camera.zoom"
	FROM pages
	WHERE id = ?`

@(test)
get_fills_a_struct_with_a_nested_one :: proc(t: ^testing.T) {
	db := memory_db(t)
	defer dsql.close(db)

	page: Page
	expect_ok(t, dsql.get(db, &page, PAGE_GET, 1))
	defer delete(page.name)

	testing.expect_value(t, page.id, 1)
	testing.expect_value(t, page.name, "Home")
	testing.expect_value(t, page.camera, Camera{10, 20, 1.5})
}

@(test)
get_without_a_row_leaves_dest_alone :: proc(t: ^testing.T) {
	db := memory_db(t)
	defer dsql.close(db)

	page := Page {
		id   = -1,
		name = "kept",
	}
	testing.expect_value(t, dsql.get(db, &page, PAGE_GET, 99), dsql.Error.No_Rows)
	testing.expect_value(t, page.id, -1)
	testing.expect_value(t, page.name, "kept")
}

@(test)
get_reads_single_values :: proc(t: ^testing.T) {
	db := memory_db(t)
	defer dsql.close(db)

	count: i64
	expect_ok(t, dsql.get(db, &count, `SELECT count(*) FROM frames`))
	testing.expect_value(t, count, 3)

	name: string
	expect_ok(t, dsql.get(db, &name, `SELECT name FROM projects WHERE id = ?`, 1))
	defer delete(name)
	testing.expect_value(t, name, "Designobo")

	zoom: f32
	expect_ok(t, dsql.get(db, &zoom, `SELECT zoom FROM pages WHERE id = 1`))
	testing.expect_value(t, zoom, 1.5)

	has_theme: bool
	expect_ok(t, dsql.get(db, &has_theme, `SELECT theme IS NOT NULL FROM projects WHERE id = 1`))
	testing.expect(t, has_theme)

	theme: Maybe(i64) = 99
	expect_ok(t, dsql.get(db, &theme, `SELECT theme FROM projects WHERE id = 2`))
	testing.expect_value(t, theme, nil)
	expect_ok(t, dsql.get(db, &theme, `SELECT theme FROM projects WHERE id = 1`))
	theme_id := theme.? or_else 0
	testing.expect_value(t, theme_id, 7)

	small: u8
	expect_ok(t, dsql.get(db, &small, `SELECT 255`))
	testing.expect_value(t, small, 255)

	negative: i16
	expect_ok(t, dsql.get(db, &negative, `SELECT -32768`))
	testing.expect_value(t, negative, -32768)

	// A REAL column can hold a whole number SQLite stored as INTEGER.
	x: f64
	expect_ok(t, dsql.get(db, &x, `SELECT 3`))
	testing.expect_value(t, x, 3)
}

@(test)
get_fills_an_anonymous_struct :: proc(t: ^testing.T) {
	db := memory_db(t)
	defer dsql.close(db)

	place: struct {
		project, page: i64,
	}
	query :: `
		SELECT g.project, f.page
		FROM frames f
		JOIN pages g ON g.id = f.page
		WHERE f.id = ?`
	expect_ok(t, dsql.get(db, &place, query, 3))
	testing.expect_value(t, place.project, 1)
	testing.expect_value(t, place.page, 2)
}

@(test)
select_appends_every_row :: proc(t: ^testing.T) {
	db := memory_db(t)
	defer dsql.close(db)

	query :: `
		SELECT id, page, name, x, y, kind, parent
		FROM frames
		ORDER BY id`

	frames: [dynamic]Frame
	defer {
		for frame in frames do delete(frame.name)
		for frame in frames do delete(frame.kind)
		delete(frames)
	}
	expect_ok(t, dsql.select(db, &frames, query))

	has_three := testing.expect_value(t, len(frames), 3)
	if !has_three do return

	second_parent := frames[1].parent.? or_else 0
	testing.expect_value(t, frames[0].name, "Header")
	testing.expect_value(t, frames[0].parent, nil)
	testing.expect_value(t, second_parent, 1)
	testing.expect_value(t, frames[2].x, 1.5)
	testing.expect_value(t, frames[2].kind, "design")

	none: [dynamic]Frame
	expect_ok(t, dsql.select(db, &none, `SELECT id, page, name, x, y, kind, parent FROM frames WHERE id < 0`))
	testing.expect_value(t, len(none), 0)
}

@(test)
select_puts_text_in_the_lists_allocator :: proc(t: ^testing.T) {
	db := memory_db(t)
	defer dsql.close(db)

	tracking: mem.Tracking_Allocator
	mem.tracking_allocator_init(&tracking, context.allocator)
	defer mem.tracking_allocator_destroy(&tracking)

	names := make([dynamic]string, mem.tracking_allocator(&tracking))
	expect_ok(t, dsql.select(db, &names, `SELECT name FROM frames ORDER BY id`))
	testing.expect_value(t, len(names), 3)

	// The list's buffer and one string per row.
	testing.expect_value(t, len(tracking.allocation_map), 4)

	for name in names do delete(name, names.allocator)
	delete(names)
	testing.expect_value(t, len(tracking.allocation_map), 0)
}

@(test)
db_tags_rename_and_skip_fields :: proc(t: ^testing.T) {
	db := memory_db(t)
	defer dsql.close(db)

	Project :: struct {
		id:     i64,
		title:  string `db:"name"`,
		edited: i64 `db:"updated_at"`,
		note:   string `db:"-"`,
	}

	project := Project {
		note = "mine",
	}
	expect_ok(t, dsql.get(db, &project, `SELECT id, name, updated_at FROM projects WHERE id = 1`))
	defer delete(project.title)

	testing.expect_value(t, project.title, "Designobo")
	testing.expect_value(t, project.edited, 100)
	testing.expect_value(t, project.note, "mine")
}

@(test)
a_tag_renames_a_nested_structs_prefix :: proc(t: ^testing.T) {
	db := memory_db(t)
	defer dsql.close(db)

	View :: struct {
		id:   i64,
		view: Camera `db:"cam"`,
	}

	view: View
	query :: `SELECT id, cam_x AS "cam.x", cam_y AS "cam.y", zoom AS "cam.zoom" FROM pages WHERE id = 1`
	expect_ok(t, dsql.get(db, &view, query))
	testing.expect_value(t, view.view, Camera{10, 20, 1.5})
}

@(test)
using_fields_read_as_the_outer_structs :: proc(t: ^testing.T) {
	db := memory_db(t)
	defer dsql.close(db)

	Frame_Placed :: struct {
		using frame: Frame,
		project:     i64,
	}

	query :: `
		SELECT f.id, f.page, f.name, f.x, f.y, f.kind, f.parent, g.project
		FROM frames f
		JOIN pages g ON g.id = f.page
		WHERE f.id = ?`

	placed: Frame_Placed
	expect_ok(t, dsql.get(db, &placed, query, 2))
	defer delete(placed.name)
	defer delete(placed.kind)

	parent := placed.parent.? or_else 0
	testing.expect_value(t, placed.name, "Logo")
	testing.expect_value(t, parent, 1)
	testing.expect_value(t, placed.project, 1)
}

@(test)
a_field_without_a_column_is_left_alone :: proc(t: ^testing.T) {
	db := memory_db(t)
	defer dsql.close(db)

	frame := Frame {
		kind = "kept",
		x    = -1,
	}
	expect_ok(t, dsql.get(db, &frame, `SELECT id, name FROM frames WHERE id = 1`))
	defer delete(frame.name)

	testing.expect_value(t, frame.name, "Header")
	testing.expect_value(t, frame.kind, "kept")
	testing.expect_value(t, frame.x, -1)
}

@(test)
maybe_tells_null_from_empty :: proc(t: ^testing.T) {
	db := memory_db(t)
	defer dsql.close(db)

	Deps :: struct {
		id:   i64,
		deps: Maybe(Blob),
	}

	rows: [dynamic]Deps
	defer {
		for row in rows {
			if deps, has_deps := row.deps.?; has_deps do delete(deps)
		}
		delete(rows)
	}
	expect_ok(t, dsql.select(db, &rows, `SELECT id, deps FROM frames ORDER BY id`))
	has_three := testing.expect_value(t, len(rows), 3)
	if !has_three do return

	first, has_first := rows[0].deps.?
	testing.expect(t, has_first)
	testing.expect_value(t, len(first), 2)
	testing.expect_value(t, first[1], 2)

	_, has_second := rows[1].deps.?
	testing.expect(t, !has_second)

	// x'' is an empty blob, not NULL.
	empty, has_empty := rows[2].deps.?
	testing.expect(t, has_empty)
	testing.expect_value(t, len(empty), 0)

	text: Maybe(string)
	expect_ok(t, dsql.get(db, &text, `SELECT ''`))
	empty_text := text.? or_else "null"
	testing.expect_value(t, empty_text, "")
	expect_ok(t, dsql.get(db, &text, `SELECT NULL`))
	testing.expect_value(t, text, nil)
}

Kind :: enum u8 {
	Design,
	Component,
	Note,
}

Frame_Id :: distinct i64

@(test)
enums_distinct_types_and_bools_read_from_integers :: proc(t: ^testing.T) {
	db := memory_db(t)
	defer dsql.close(db)

	Row :: struct {
		id:       Frame_Id,
		kind:     Kind,
		favorite: bool,
		big:      b32,
		count:    i32,
		ratio:    f32,
	}

	row: Row
	expect_ok(t, dsql.get(db, &row, `SELECT 7 AS id, 2 AS kind, 1 AS favorite, 5 AS big, -3 AS count, 0.25 AS ratio`))
	testing.expect_value(t, row, Row{7, .Note, true, true, -3, 0.25})
}

@(test)
one_statement_serves_two_types :: proc(t: ^testing.T) {
	db := memory_db(t)
	defer dsql.close(db)

	query :: `SELECT id FROM pages ORDER BY id`

	ids: [dynamic]i64
	defer delete(ids)
	expect_ok(t, dsql.select(db, &ids, query))

	Id :: struct {
		id: i64,
	}
	rows: [dynamic]Id
	defer delete(rows)
	expect_ok(t, dsql.select(db, &rows, query))

	testing.expect_value(t, len(ids), 2)
	testing.expect_value(t, len(rows), 2)
	testing.expect_value(t, rows[1].id, ids[1])
	testing.expect_value(t, db.prepares, 1)
}

@(test)
rows_steps_through_without_copying :: proc(t: ^testing.T) {
	db := memory_db(t)
	defer dsql.close(db)

	rows, err := dsql.rows_open(db, `SELECT id, html FROM frames WHERE page = ? ORDER BY id`, 1)
	expect_ok(t, err)
	defer dsql.rows_close(&rows)

	tracking: mem.Tracking_Allocator
	mem.tracking_allocator_init(&tracking, context.allocator)
	defer mem.tracking_allocator_destroy(&tracking)

	frame: struct {
		id:   i64,
		html: string,
	}
	html: [2]string
	count := 0
	{
		context.allocator = mem.tracking_allocator(&tracking)
		for dsql.rows_next(&rows) {
			dsql.rows_scan(&rows, &frame)
			// Valid until the next row, so keep a copy outside the tracked allocator.
			if count < len(html) {
				html[count] = strings.clone(frame.html, context.temp_allocator)
			}
			count += 1
		}
	}

	testing.expect_value(t, count, 2)
	testing.expect_value(t, frame.id, 2)
	testing.expect_value(t, html, [2]string{"<div/>", "<img/>"})
	testing.expect_value(t, tracking.total_allocation_count, 0)
	expect_ok(t, rows.err)
	expect_ok(t, dsql.rows_close(&rows))
}
