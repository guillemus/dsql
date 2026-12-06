package examples

import "core:fmt"
import "libs:dsql"

// A cursor reads one row at a time and allocates nothing: for results too big to hold.
rows :: proc(db: ^dsql.DB) -> dsql.Error {
	cursor := dsql.rows_open(
		db,
		`SELECT id, page, name, x, y, kind, parent FROM frames ORDER BY page, position`,
	) or_return
	defer dsql.rows_close(&cursor)

	frame: Frame
	for dsql.rows_next(&cursor) {
		dsql.rows_scan(&cursor, &frame) or_break
		// frame.name points into SQLite until the next row: clone it to keep it.
		fmt.printfln("  page %d  %-7s (%v, %v)", frame.page, frame.name, frame.x, frame.y)
	}
	return dsql.rows_close(&cursor)
}
