# dsql

sqlx for Odin, SQLite only. Reads fill structs by column name through `core:reflect`. Writes bind arguments to `?` or struct fields to `:name`.

```odin
import "libs:dsql"

db := dsql.open("app.db") or_return
defer dsql.close(db)

page: Page
dsql.get(db, &page, `SELECT id, name, cam_x AS "camera.x" FROM pages WHERE id = ?`, id) or_return

pages: [dynamic]Page
dsql.select(db, &pages, `SELECT id, name FROM pages WHERE project = ?`, project) or_return

dsql.named_exec(db, `UPDATE pages SET name = :name, cam_x = $camera::x WHERE id = :id`, page) or_return
id := dsql.insert(db, `INSERT INTO pages (name) VALUES (?)`, "Home") or_return
```

## Setup

Copy `dsql/` into your project, for example as `libs/dsql`, and import it as `libs:dsql`.

It links the system SQLite by default, so there's nothing to build. To link your own build instead, pass its path relative to the `dsql/` folder or through a collection:

```sh
odin build . -collection:libs=libs -define:DSQL_SQLITE_LIB=libs:sqlite/libsqlite3.a
```

Odin rejects absolute paths here.

## API

| Proc | Does |
| --- | --- |
| `open`, `close` | Opens a connection with its statement cache, and closes it |
| `get` | Reads the first row into a struct or a single value |
| `select` | Appends every row to a `[dynamic]T` |
| `rows_open`, `rows_next`, `rows_scan`, `rows_close` | Reads row by row without allocating; strings are borrowed until the next row |
| `exec`, `insert` | Runs one statement; `insert` returns the new rowid |
| `named_exec`, `named_get` | Bind `:name`, `@name` and `$name` from the fields of a struct |
| `exec_script` | Runs several statements, such as a migration |
| `expand_in` | Turns `IN (?)` with a slice into `IN (?, ?, ?)` |
| `changes` | Rows changed by the last write |
| `blob_read` | Reads the head of a big text or blob cell without loading the rest |
| `busy_timeout_set` | How long a call waits for another connection's lock |
| `transaction_active` | True between a `BEGIN` and its end |
| `thread_safe` | Whether the linked SQLite allows a connection per thread |
| `error_message` | SQLite's message for the last failure |

## Rules

- A column fills the field with its name. `db:"other"` renames a field, and `db:"-"` skips it.
- `using` fields flatten. A nested struct takes columns like `"camera.x"`. In named parameters, write `$camera::x`, since SQLite doesn't allow a `.` there.
- NULL goes only into a `Maybe(T)`.
- Fields can be integers, enums, floats, bools, strings, `[]u8`, or distinct types of these.
- Every call returns an `Error`, and `.None` is zero, so `or_return` works.
  - Expected ones are yours to handle and aren't logged: `No_Rows` (from `get`), `Empty_List` (from `expand_in`), `Unique`, `Foreign_Key`, `Constraint`.
  - A file that doesn't match the code is logged with the SQL and the caller: `SQL` (SQLite rejected it: a typo, or a table or column the file doesn't have) and `Scan` (a row doesn't fit: a column with no field, NULL into a plain field, the wrong type, a number too big). A row that doesn't fit writes nothing.
  - The machine's are also logged: `Busy`, `Read_Only`, `Full`, `IO`, `Corrupt`, `No_Memory`, `Other`.
  - Match a group with a range: `case .No_Rows ..= .Constraint:`, `case .SQL ..= .Scan:` or `case .Busy ..= .Other:`.
- Mistakes in the calling code panic, since they fail the same way every run. These include wrong arguments and a field type dsql can't read.
- Statements are compiled once and kept (`cache_size`, 256 by default).
- Double-quoted strings are off on every connection: `"x"` is always a column.

## Develop

```sh
mise run test      # tests
mise run example   # examples/: a tour of the API, one file per part
```
