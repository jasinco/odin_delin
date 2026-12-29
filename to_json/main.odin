// Reads .dln on stdin and writes JSON on stdout: the decoder protocol of the
// conformance suite in https://github.com/delin-lang/delin/tree/main/conformance
package main

import delin ".."
import "core:fmt"
import "core:os"
import "core:strings"

main :: proc() {
	src, read_err := os.read_entire_file(os.stdin, context.allocator)
	if read_err != nil {
		fmt.eprintln("can't read stdin:", read_err)
		os.exit(2)
	}
	v, err := delin.parse(string(src))
	if e, bad := err.?; bad {
		fmt.eprintfln("%d:%d: %s", e.line, e.col, e.msg)
		os.exit(1)
	}
	b := strings.builder_make()
	write(&b, v)
	fmt.println(strings.to_string(b))
}

write :: proc(b: ^strings.Builder, v: delin.Value) {
	switch x in v {
	case nil:    strings.write_string(b, "null")
	case bool:   strings.write_string(b, "true" if x else "false")
	case i128:   fmt.sbprint(b, x)
	case string: delin.write_string(b, x)
	case f64:
		// %v is the shortest text that reads back as x; JSON needs a mark of a float
		start := strings.builder_len(b^)
		fmt.sbprint(b, x)
		if !strings.contains_any(strings.to_string(b^)[start:], ".eE") do strings.write_string(b, ".0")
	case []delin.Value:
		strings.write_byte(b, '[')
		for e, i in x {
			if i > 0 do strings.write_byte(b, ',')
			write(b, e)
		}
		strings.write_byte(b, ']')
	case ^delin.Object:
		strings.write_byte(b, '{')
		for e, i in x.entries {
			if i > 0 do strings.write_byte(b, ',')
			delin.write_string(b, e.key)
			strings.write_byte(b, ':')
			write(b, e.value)
		}
		strings.write_byte(b, '}')
	}
}
