package dsql

import "core:c"
import "core:fmt"
import "core:strings"

// Reads up to max_bytes of one text or blob cell from offset, without loading the rest of it:
// the head of a big value. .No_Rows when the row isn't there. The bytes go in allocator.
blob_read :: proc(
	db: ^DB,
	table, column: string,
	row: i64,
	max_bytes: int,
	offset := 0,
	allocator := context.allocator,
	loc := #caller_location,
) -> (
	[]u8,
	Error,
) {
	table_cstring := strings.clone_to_cstring(table, context.temp_allocator)
	column_cstring := strings.clone_to_cstring(column, context.temp_allocator)
	cell := fmt.tprintf("blob_read %s.%s, row %d", table, column, row)

	blob: ^Blob
	code := sqlite3_blob_open(db.handle, "main", table_cstring, column_cstring, row, 0, &blob)
	if code != SQLITE_OK {
		// SQLite reports a missing row as SQLITE_ERROR, like a missing table: tell them apart.
		missing_row := strings.has_prefix(string(sqlite3_errmsg(db.handle)), "no such rowid")
		err := Error.No_Rows
		if !missing_row {
			err = error_report(db, code, cell, loc)
		}

		sqlite3_blob_close(blob)
		return nil, err
	}
	defer sqlite3_blob_close(blob)

	cell_size := int(sqlite3_blob_bytes(blob))
	read_size := clamp(cell_size - offset, 0, max_bytes)
	bytes := make([]u8, read_size, allocator)

	code = sqlite3_blob_read(blob, raw_data(bytes), c.int(read_size), c.int(offset))
	if code != SQLITE_OK {
		delete(bytes, allocator)
		return nil, error_report(db, code, cell, loc)
	}

	return bytes, .None
}
