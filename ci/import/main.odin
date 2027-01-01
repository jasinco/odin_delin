// A program that imports the package, to check that it compiles for a target.
// Odin compiles the test files of an imported package too, so those count as well.
package main

import delin "../.."

@(export)
check :: proc "c" (text: [^]u8, count: int) -> bool {
	context = {}
	v, err := delin.parse(string(text[:count]))
	return err == nil && v != nil
}
