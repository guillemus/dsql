package examples

import "core:fmt"
import "libs:dsql"

// A failure the program can't prevent comes back as an Error. Expected ones (no row, a
// constraint) are yours to handle. A file that doesn't match the code (SQL it rejects, a row that
// doesn't fit) and the machine's (busy, a full disk) are also logged with the SQL and the line
// that ran it. Mistakes in the code (wrong arguments) panic instead.
failures :: proc(db: ^dsql.DB) -> dsql.Error {
	// Page 99 doesn't exist, so the foreign key refuses the frame.
	err := dsql.exec(db, `INSERT INTO frames (page, name, x, y, html, position) VALUES (?, 'Ghost', 0, 0, '', 0)`, 99)
	#partial switch err {
	case .None:
	case .Foreign_Key:
		fmt.println("  no page 99:", dsql.error_message(db))
	case:
		return err
	}

	// The connection is still fine afterwards.
	count: int
	dsql.get(db, &count, `SELECT count(*) FROM frames`) or_return
	fmt.println("  frames:", count)
	return .None
}
