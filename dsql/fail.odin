#+private
package dsql

import "base:runtime"
import "core:c"
import "core:fmt"
import "core:log"
import "core:strings"

// Turns a failed result code into an Error, logging it when it's the machine's.
error_report :: proc(db: ^DB, code: c.int, sql: string, loc: runtime.Source_Code_Location) -> Error {
	err := error_from_code(code)
	if err >= .SQL {
		if sql == "" {
			log.errorf("dsql: %s", sqlite3_errmsg(db.handle), location = loc)
		} else {
			log.errorf("dsql: %s\n\t%s", sqlite3_errmsg(db.handle), strings.trim_space(sql), location = loc)
		}
	}
	return err
}

error_from_code :: proc(code: c.int) -> Error {
	switch code {
	case SQLITE_CONSTRAINT_UNIQUE, SQLITE_CONSTRAINT_PRIMARYKEY:
		return .Unique
	case SQLITE_CONSTRAINT_FOREIGNKEY:
		return .Foreign_Key
	}

	switch code & 0xff {
	case SQLITE_ERROR:
		return .SQL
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

// Logs why a row doesn't fit its destination, with the SQL and the caller.
scan_fail :: proc(sql: string, loc: runtime.Source_Code_Location, format: string, args: ..any) -> Error {
	message := fmt.tprintf(format, ..args)
	log.errorf("dsql: %s\n\t%s", message, strings.trim_space(sql), location = loc)
	return .Scan
}

// A mistake in the calling code, not a state to recover from.
bug :: proc(loc: runtime.Source_Code_Location, format: string, args: ..any) -> ! {
	panic(fmt.tprintf(format, ..args), loc)
}
