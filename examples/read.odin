package examples

import "core:fmt"
import "libs:dsql"

read :: proc(db: ^dsql.DB) -> dsql.Error {
	// A single value takes the only column.
	count: int
	dsql.get(db, &count, `SELECT count(*) FROM frames`) or_return
	fmt.println("frames:", count)

	name: string
	dsql.get(db, &name, `SELECT name FROM projects WHERE id = ?`, 1, allocator = context.temp_allocator) or_return
	fmt.println("project 1:", name)

	// A struct takes the columns of its fields' names. Text is copied into the allocator.
	project: Project
	dsql.get(
		db,
		&project,
		`SELECT id, name, theme FROM projects WHERE id = ?`,
		2,
		allocator = context.temp_allocator,
	) or_return
	fmt.printfln("project 2: %v, theme %v", project.name, project.theme)

	// select appends every row, and allocates in the array's allocator.
	projects := make([dynamic]Project, context.temp_allocator)
	dsql.select(db, &projects, `SELECT id, name, theme FROM projects ORDER BY id`) or_return
	for listed in projects {
		fmt.printfln("  %d %s theme=%v", listed.id, listed.name, listed.theme)
	}

	// get returns .No_Rows when there's no row, and dest stays as it was.
	missing := Project {
		name = "unchanged",
	}
	err := dsql.get(db, &missing, `SELECT id, name, theme FROM projects WHERE id = ?`, 99)
	if err == .No_Rows {
		fmt.println("no project 99; still", missing.name)
	} else if err != .None {
		return err
	}
	return .None
}
