package examples

import "core:fmt"
import "libs:dsql"

// A failure the program can't prevent (a constraint, a busy or full disk) returns false and
// logs the SQL and the line that ran it. Mistakes in the code (bad SQL, a column with no
// field, NULL into a plain field) panic instead.
failures :: proc(db: ^dsql.DB) -> bool {
	// Page 99 doesn't exist, so the foreign key refuses it. The log line points here.
	if !dsql.exec(db, `INSERT INTO frames (page, name, x, y, html, position) VALUES (?, 'Ghost', 0, 0, '', 0)`, 99) {
		fmt.println("  the frame wasn't added; the log says why")
	}

	// The connection is still fine afterwards.
	count: int
	dsql.get(db, &count, `SELECT count(*) FROM frames`) or_return
	fmt.println("  frames:", count)
	return true
}
