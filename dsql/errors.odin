package dsql

import "base:runtime"
import "core:c"
import "core:log"
import "core:strings"

// What went wrong. None is zero, so calls compose with or_return. Mistakes in the calling code
// aren't here: they panic.
//
// 	switch err {
// 	case .None:
// 	case .No_Rows ..= .Constraint: // expected: the data said no
// 	case .Busy ..= .Other:         // the machine: retry, or tell the user
// 	}
Error :: enum u8 {
	None,

	// Expected: the caller handles these, so they aren't logged.
	No_Rows, // get found no row
	Empty_List, // expand_in got an empty list, which SQL can't express
	Unique, // a UNIQUE or PRIMARY KEY constraint
	Foreign_Key,
	Constraint, // NOT NULL, CHECK and the rest

	// The machine: logged with the SQL and the caller.
	Busy, // another connection held the lock past busy_ms
	Read_Only,
	Full,
	IO,
	Corrupt,
	No_Memory,
	Other,
}

// SQLite's message for the connection's last failure, such as
// "UNIQUE constraint failed: pages.name". It lasts until the next call.
error_message :: proc(db: ^DB) -> string {
	return string(sqlite3_errmsg(db.handle))
}

// Turns a failed result code into an Error, logging it when it's the machine's.
@(private)
error_report :: proc(db: ^DB, code: c.int, sql: string, loc: runtime.Source_Code_Location) -> Error {
	err := error_from_code(code)
	if err >= .Busy {
		if sql == "" {
			log.errorf("dsql: %s", sqlite3_errmsg(db.handle), location = loc)
		} else {
			log.errorf("dsql: %s\n\t%s", sqlite3_errmsg(db.handle), strings.trim_space(sql), location = loc)
		}
	}
	return err
}

@(private)
error_from_code :: proc(code: c.int) -> Error {
	switch code {
	case SQLITE_CONSTRAINT_UNIQUE, SQLITE_CONSTRAINT_PRIMARYKEY:
		return .Unique
	case SQLITE_CONSTRAINT_FOREIGNKEY:
		return .Foreign_Key
	}

	switch code & 0xff {
	case SQLITE_CONSTRAINT, SQLITE_MISMATCH:
		return .Constraint
	case SQLITE_BUSY, SQLITE_LOCKED:
		return .Busy
	case SQLITE_READONLY:
		return .Read_Only
	case SQLITE_FULL:
		return .Full
	case SQLITE_IOERR, SQLITE_CANTOPEN:
		return .IO
	case SQLITE_CORRUPT, SQLITE_NOTADB:
		return .Corrupt
	case SQLITE_NOMEM:
		return .No_Memory
	}
	// Never None: a failure that reads as success would be worse than a vague one.
	return .Other
}
