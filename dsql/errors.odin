package dsql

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
