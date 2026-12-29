// Prints the best speed of delin.parse for each file. See bench/simdjson.cpp.
package main

import delin ".."
import "core:fmt"
import "core:mem/virtual"
import "core:os"
import "core:time"

main :: proc() {
	SECONDS :: 0.4
	for path in os.args[1:] {
		data, read_err := os.read_entire_file(path, context.allocator)
		if read_err != nil {
			fmt.eprintln(path, read_err)
			os.exit(1)
		}
		// Like simdjson's parser object: the memory is used again for each run.
		arena: virtual.Arena
		_ = virtual.arena_init_static(&arena, 1 << 32, 1 << 26)
		best := max(f64)
		for start := time.tick_now(); time.duration_seconds(time.tick_since(start)) < SECONDS; {
			virtual.arena_free_all(&arena)
			run := time.tick_now()
			_, err := delin.parse(string(data), virtual.arena_allocator(&arena))
			best = min(best, time.duration_seconds(time.tick_since(run)))
			if e, bad := err.?; bad {
				fmt.eprintfln("%s:%d:%d: %s", path, e.line, e.col, e.msg)
				os.exit(1)
			}
		}
		fmt.printfln("%-40s %6.2f GB/s", path, f64(len(data)) / best / 1e9)
	}
}
