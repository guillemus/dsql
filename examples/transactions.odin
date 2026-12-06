package examples

import "core:fmt"
import "libs:dsql"

transactions :: proc(db: ^dsql.DB) -> dsql.Error {
	before: int
	dsql.get(db, &before, `SELECT count(*) FROM frames WHERE page = 1`) or_return

	// Moving to a page that doesn't exist fails halfway, and nothing moves.
	err := move_frames(db, from = 1, to = 99)
	if err != .None do fmt.println("  the move rolled back:", err)

	after: int
	dsql.get(db, &after, `SELECT count(*) FROM frames WHERE page = 1`) or_return
	fmt.printfln("  page 1 still has %d of %d frames", after, before)

	move_frames(db, from = 1, to = 2) or_return
	dsql.get(db, &after, `SELECT count(*) FROM frames WHERE page = 2`) or_return
	fmt.printfln("  page 2 has %d frames", after)
	return .None
}

// BEGIN IMMEDIATE takes the write lock up front, so a busy database fails at the start, not
// halfway. The deferred ROLLBACK runs on every early return.
move_frames :: proc(db: ^dsql.DB, from, to: i64) -> (err: dsql.Error) {
	dsql.exec(db, `BEGIN IMMEDIATE`) or_return
	defer if err != .None do dsql.exec(db, `ROLLBACK`)

	dsql.exec(db, `UPDATE frames SET position = position + 100 WHERE page = ?`, from) or_return
	dsql.exec(db, `UPDATE frames SET page = ? WHERE page = ?`, to, from) or_return
	return dsql.exec(db, `COMMIT`)
}
