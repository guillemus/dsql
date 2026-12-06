package examples

import "core:fmt"
import "libs:dsql"

// One script per schema version, in order. Never edit one that shipped: add the next.
// The tables are a trimmed copy of designobo's.
MIGRATIONS := [?]string {
	`
	CREATE TABLE projects (
		id    INTEGER PRIMARY KEY,
		name  TEXT NOT NULL,
		theme INTEGER
	);

	CREATE TABLE pages (
		id       INTEGER PRIMARY KEY,
		project  INTEGER NOT NULL REFERENCES projects (id),
		name     TEXT NOT NULL,
		position INTEGER NOT NULL,
		cam_x    REAL,
		cam_y    REAL,
		zoom     REAL
	);

	CREATE TABLE frames (
		id       INTEGER PRIMARY KEY AUTOINCREMENT,
		page     INTEGER NOT NULL REFERENCES pages (id),
		name     TEXT NOT NULL,
		x        REAL NOT NULL,
		y        REAL NOT NULL,
		position INTEGER NOT NULL,
		html     TEXT NOT NULL
	);`,
	`
	ALTER TABLE frames ADD COLUMN kind TEXT NOT NULL DEFAULT 'design';
	ALTER TABLE frames ADD COLUMN parent INTEGER;`,
}

// SQLite keeps the schema version in the file's header, as PRAGMA user_version. Each
// migration and its version bump commit together, so a failure leaves the last good version.
migrate :: proc(db: ^dsql.DB) -> dsql.Error {
	dsql.exec(db, `PRAGMA foreign_keys = ON`) or_return

	version: int
	dsql.get(db, &version, `PRAGMA user_version`) or_return

	for script, i in MIGRATIONS[version:] {
		next_version := version + i + 1
		dsql.exec(db, `BEGIN IMMEDIATE`) or_return

		// A PRAGMA takes no ? arguments, so the number goes into the SQL.
		err := dsql.exec_script(db, script)
		if err == .None {
			err = dsql.exec(db, fmt.tprintf("PRAGMA user_version = %d", next_version))
		}
		if err != .None {
			dsql.exec(db, `ROLLBACK`)
			return err
		}

		dsql.exec(db, `COMMIT`) or_return
		fmt.printfln("schema at version %d", next_version)
	}
	return .None
}
