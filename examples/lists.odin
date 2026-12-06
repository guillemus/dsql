package examples

import "core:fmt"
import "libs:dsql"

// An IN list is spelled out: expand_in turns IN (?) and a slice into IN (?, ?, ?).
lists :: proc(db: ^dsql.DB) -> dsql.Error {
	picked := []string{"Header", "Footer", "Badge"}
	sql, args := dsql.expand_in(
		`SELECT id FROM frames WHERE name IN (?) AND page = ? ORDER BY id`,
		picked,
		1,
	) or_return
	fmt.println(" ", sql)

	ids := make([dynamic]Frame_Id, context.temp_allocator)
	dsql.select(db, &ids, sql, ..args) or_return

	// IN () isn't SQL, so expand_in refuses an empty list: check first.
	if len(ids) == 0 do return .None

	sql, args = dsql.expand_in(`UPDATE frames SET y = y + 10 WHERE id IN (?)`, ids[:]) or_return
	dsql.exec(db, sql, ..args) or_return
	fmt.printfln("moved %d frames", dsql.changes(db))
	return .None
}
