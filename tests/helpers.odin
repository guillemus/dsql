package tests

import "base:runtime"
import "core:fmt"
import "core:log"
import "core:mem/virtual"
import "core:os"
import "core:strings"
import "core:testing"
import "libs:dsql"

SCHEMA :: `
PRAGMA foreign_keys = ON;

CREATE TABLE projects (
	id         INTEGER PRIMARY KEY,
	name       TEXT NOT NULL,
	theme      INTEGER,
	updated_at INTEGER NOT NULL DEFAULT 0
);

CREATE TABLE pages (
	id       INTEGER PRIMARY KEY,
	project  INTEGER NOT NULL REFERENCES projects (id),
	name     TEXT NOT NULL,
	position INTEGER NOT NULL DEFAULT 0,
	cam_x    REAL,
	cam_y    REAL,
	zoom     REAL
);

CREATE TABLE frames (
	id     INTEGER PRIMARY KEY,
	page   INTEGER NOT NULL REFERENCES pages (id),
	name   TEXT NOT NULL,
	x      REAL NOT NULL,
	y      REAL NOT NULL,
	html   TEXT NOT NULL DEFAULT '',
	kind   TEXT NOT NULL DEFAULT 'design',
	parent INTEGER,
	deps   BLOB
);

CREATE TABLE kv (
	k TEXT PRIMARY KEY,
	v CHECK (v IS NULL OR v != 'bad')
);

INSERT INTO projects (id, name, theme, updated_at) VALUES (1, 'Designobo', 7, 100), (2, 'Empty', NULL, 50);
INSERT INTO pages (id, project, name, position, cam_x, cam_y, zoom) VALUES
	(1, 1, 'Home', 0, 10, 20, 1.5),
	(2, 1, 'Settings', 1, NULL, NULL, NULL);
INSERT INTO frames (id, page, name, x, y, html, parent, deps) VALUES
	(1, 1, 'Header', 0, 0, '<div/>', NULL, x'0102'),
	(2, 1, 'Logo', 5, 5, '<img/>', 1, NULL),
	(3, 2, 'Form', 1.5, 2.5, '', NULL, x'');
`

Camera :: struct {
	x, y, zoom: f64,
}

Page :: struct {
	id:     i64,
	name:   string,
	camera: Camera,
}

Blob :: distinct []u8

Frame :: struct {
	id:     i64,
	page:   i64,
	name:   string,
	x, y:   f64,
	kind:   string,
	parent: Maybe(i64),
}

// A database in memory with SCHEMA's tables and rows.
memory_db :: proc(t: ^testing.T, cache_size := 256, loc := #caller_location) -> ^dsql.DB {
	db, err := dsql.open(":memory:", cache_size = cache_size)
	expect_ok(t, err, loc)
	expect_ok(t, dsql.exec_script(db, SCHEMA), loc)
	return db
}

expect_ok :: proc(t: ^testing.T, err: dsql.Error, loc := #caller_location) -> bool {
	return testing.expect_value(t, err, dsql.Error.None, loc = loc)
}

// A database file of its own under build/test-db, removed first.
file_path :: proc(name: string) -> string {
	os.make_directory_all("build/test-db")
	path := fmt.tprintf("build/test-db/%s.db", name)
	for suffix in ([]string{"", "-wal", "-shm"}) {
		file := strings.concatenate({path, suffix}, context.temp_allocator)
		os.remove(file)
	}
	return path
}

// Keeps what's logged, so a test can check that a failure was reported and where.
Log :: struct {
	lines: [dynamic]Logged,
}

Logged :: struct {
	text: string,
	file: string,
}

log_capture :: proc(captured: ^Log) -> log.Logger {
	return log.Logger{procedure = log_capture_proc, data = captured, lowest_level = .Debug}
}

@(private = "file")
log_capture_proc :: proc(
	data: rawptr,
	level: log.Level,
	text: string,
	options: log.Options,
	location := #caller_location,
) {
	captured := (^Log)(data)
	line := Logged{strings.clone(text), strings.clone(location.file_path)}
	append(&captured.lines, line)
}

log_clear :: proc(captured: ^Log) {
	for line in captured.lines {
		delete(line.text)
		delete(line.file)
	}
	clear(&captured.lines)
}

log_destroy :: proc(captured: ^Log) {
	log_clear(captured)
	delete(captured.lines)
}

// The one line logged holds text and points at this test file.
expect_logged :: proc(t: ^testing.T, captured: ^Log, text: string, loc := #caller_location) {
	line_count := len(captured.lines)
	logged_one := testing.expectf(
		t,
		line_count == 1,
		"logged %d lines, want 1: %v",
		line_count,
		captured.lines,
		loc = loc,
	)
	if !logged_one do return

	line := captured.lines[0]
	testing.expectf(t, strings.contains(line.text, text), "logged %q, want it to hold %q", line.text, text, loc = loc)
	testing.expectf(t, line.file == loc.file_path, "logged at %s, want %s", line.file, loc.file_path, loc = loc)
}

// An arena outside the test runner's leak check, for tests that end in a panic.
untracked :: proc() -> runtime.Allocator {
	arena := new(virtual.Arena, runtime.heap_allocator())
	_ = virtual.arena_init_growing(arena)
	return virtual.arena_allocator(arena)
}
