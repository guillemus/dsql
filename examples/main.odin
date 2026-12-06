// A tour of dsql on a small canvas app: projects hold pages, pages hold frames.
// Run it with `mise run example`. Each file shows one part of the API.
package examples

import "core:fmt"
import "core:log"
import "core:os"
import "libs:dsql"

main :: proc() {
	context.logger = log.create_console_logger(.Info, {.Level, .Short_File_Path, .Line})
	defer log.destroy_console_logger(context.logger)

	db, err := dsql.open(":memory:")
	if err != .None do os.exit(1)
	defer dsql.close(db)

	steps := [?]struct {
		name: string,
		run:  proc(db: ^dsql.DB) -> dsql.Error,
	} {
		{"migrate", migrate},
		{"seed", seed},
		{"read", read},
		{"structs", structs},
		{"named", named},
		{"rows", rows},
		{"lists", lists},
		{"failures", failures},
		{"transactions", transactions},
	}

	for step in steps {
		fmt.printfln("\n# %s", step.name)
		if step_err := step.run(db); step_err != .None {
			fmt.eprintfln("%s failed: %v", step.name, step_err)
			os.exit(1)
		}
		free_all(context.temp_allocator)
	}
}
