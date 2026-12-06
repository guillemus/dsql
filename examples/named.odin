package examples

import "core:fmt"
import "libs:dsql"

// named_exec and named_get bind :name, @name and $name from a struct's fields.
named :: proc(db: ^dsql.DB) -> dsql.Error {
	page: Page
	dsql.get(
		db,
		&page,
		`SELECT id, project, name, position, cam_x AS "camera.x", cam_y AS "camera.y", zoom AS "camera.zoom"
		FROM pages WHERE id = 1`,
		allocator = context.temp_allocator,
	) or_return

	// Nested fields are $camera::x: SQLite doesn't allow a . in a parameter name.
	page.camera.zoom = 2
	page.name = "Landing"
	dsql.named_exec(
		db,
		`UPDATE pages SET name = :name, cam_x = $camera::x, cam_y = $camera::y, zoom = $camera::zoom WHERE id = :id`,
		page,
	) or_return

	// named_get reads what RETURNING gives back. A Maybe that's nil binds NULL.
	frame := Frame {
		page = page.id,
		name = "Badge",
		x    = 40,
		y    = 40,
		kind = "design",
	}
	made: struct {
		id:       Frame_Id,
		position: int,
	}
	dsql.named_get(
		db,
		&made,
		`INSERT INTO frames (page, name, x, y, kind, parent, html, position)
		VALUES (:page, :name, :x, :y, :kind, :parent, '', (SELECT count(*) FROM frames WHERE page = :page))
		RETURNING id, position`,
		frame,
	) or_return
	fmt.printfln("renamed page %d to %s; added frame %d at position %d", page.id, page.name, made.id, made.position)
	return .None
}
