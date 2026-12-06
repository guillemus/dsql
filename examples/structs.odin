package examples

import "core:fmt"
import "libs:dsql"

structs :: proc(db: ^dsql.DB) -> dsql.Error {
	// Name a column "camera.x" to fill page.camera.x. The Settings camera is NULL, and
	// Camera's fields aren't Maybes, so the SQL picks the default.
	pages := make([dynamic]Page, context.temp_allocator)
	dsql.select(
		db,
		&pages,
		`SELECT id, project, name, position,
			coalesce(cam_x, 0) AS "camera.x", coalesce(cam_y, 0) AS "camera.y", coalesce(zoom, 1) AS "camera.zoom"
		FROM pages ORDER BY position`,
	) or_return
	for page in pages {
		fmt.printfln("  %s at %v", page.name, page.camera)
	}

	// Or keep the NULL with Maybe fields, and the db tag names the column.
	Page_Camera :: struct {
		name: string,
		x:    Maybe(f64) `db:"cam_x"`,
		zoom: Maybe(f64),
	}
	settings: Page_Camera
	dsql.get(
		db,
		&settings,
		`SELECT name, cam_x, zoom FROM pages WHERE id = 2`,
		allocator = context.temp_allocator,
	) or_return
	fmt.printfln("  %s x=%v zoom=%v", settings.name, settings.x, settings.zoom)

	// using adds a struct's fields to another's: the columns of Frame plus html.
	Frame_Html :: struct {
		using frame: Frame,
		html:        string,
	}
	hero: Frame_Html
	dsql.get(
		db,
		&hero,
		`SELECT id, page, name, x, y, kind, parent, html FROM frames WHERE name = ?`,
		"Hero",
		allocator = context.temp_allocator,
	) or_return
	fmt.printfln("  frame %d %s, kind %s, parent %v, %s", hero.id, hero.name, hero.kind, hero.parent, hero.html)
	return .None
}
