package examples

Frame_Id :: distinct i64

Project :: struct {
	id:    i64,
	name:  string,
	// theme is a nullable column, so it needs a Maybe.
	theme: Maybe(i64),
}

Camera :: struct {
	x, y, zoom: f64,
}

// camera takes the columns "camera.x", "camera.y" and "camera.zoom".
Page :: struct {
	id:       i64,
	project:  i64,
	name:     string,
	position: int,
	camera:   Camera,
}

Frame :: struct {
	id:       Frame_Id,
	page:     i64,
	name:     string,
	x, y:     f64,
	kind:     string,
	parent:   Maybe(Frame_Id),
	// Not a column: the app sets it, and dsql leaves it alone.
	selected: bool `db:"-"`,
}
