package examples

import "core:fmt"
import "libs:dsql"

// exec and insert bind arguments to ? in order.
seed :: proc(db: ^dsql.DB) -> dsql.Error {
	project := dsql.insert(db, `INSERT INTO projects (name) VALUES (?)`, "Designobo") or_return
	dsql.exec(db, `INSERT INTO projects (name, theme) VALUES (?, ?)`, "Website", 3) or_return

	home := dsql.insert(
		db,
		`INSERT INTO pages (project, name, position, cam_x, cam_y, zoom) VALUES (?, ?, 0, ?, ?, ?)`,
		project,
		"Home",
		120,
		-40,
		1.5,
	) or_return
	// nil binds NULL: this page has no camera yet.
	dsql.exec(
		db,
		`INSERT INTO pages (project, name, position, cam_x, cam_y, zoom) VALUES (?, ?, 1, ?, ?, ?)`,
		project,
		"Settings",
		nil,
		nil,
		nil,
	) or_return

	// ?1 is used twice: a numbered parameter takes its argument by number.
	add_frame :: `
		INSERT INTO frames (page, name, x, y, html, position)
		VALUES (?1, ?2, ?3, ?4, ?5, (SELECT count(*) FROM frames WHERE page = ?1))`
	header := dsql.insert(db, add_frame, home, "Header", 0, 0, "<header/>") or_return
	dsql.exec(db, add_frame, home, "Hero", 0, 120, "<section/>") or_return
	dsql.exec(db, add_frame, home, "Footer", 0, 600, "<footer/>") or_return

	dsql.exec(db, `UPDATE frames SET kind = 'note', parent = ? WHERE name = 'Hero'`, header) or_return
	fmt.printfln("the last update changed %d row", dsql.changes(db))
	return .None
}
