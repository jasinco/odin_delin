// DeLiN (.dln) 0.1.0: https://delin-lang.github.io/delin/spec.html
//
//   v, err := delin.parse(text)
//   if e, bad := err.?; bad do fmt.eprintfln("%d:%d: %s", e.line, e.col, e.msg)
//
// A superset of JSON: the outer braces, quotes around simple keys and commas
// between lines are optional, `#` starts a comment, `a.b: 1` nests, and lines
// that start with \\ are raw text.
package delin

import "core:fmt"
import "core:strings"
import "core:unicode/utf8"

MAX_DEPTH :: 128

// nil is null.
Value :: union {
	bool,
	i128,
	f64,
	string,
	[]Value,
	^Object,
}

// Entries keep the order of the file.
Object :: struct {
	entries: [dynamic]Entry,
}

Entry :: struct {
	key:      string,
	value:    Value,
	offset:   int,  // of the key, for position()
	implicit: bool, // made by a dotted path: later paths may add to it
}

Error :: struct {
	line, col: int, // from 1; col counts characters
	msg:       string,
}

// Everything is allocated with `allocator`; use an arena or the temp allocator,
// there is no destroy. Strings without escapes point into `src`.
//
// After an error only its message is left in `allocator`. The message is "out of
// memory" when `allocator` had too little for the tree.
//
// The time is linear in the size of the source, also for objects with many keys.
parse :: proc(src: string, allocator := context.allocator) -> (v: Value, err: Maybe(Error)) {
	ok, out_of_memory: bool
	if v, ok, out_of_memory = parse_fast(src, allocator); ok do return v, nil
	if out_of_memory do return nil, Error{1, 1, "out of memory"}
	return nil, explain(src, allocator)
}

get :: proc(o: ^Object, key: string) -> ^Entry {
	if o == nil do return nil
	for &e in o.entries do if e.key == key do return &e
	return nil
}

position :: proc(src: string, offset: int) -> (line, col: int) {
	before := src[:clamp(offset, 0, len(src))]
	start := strings.last_index_byte(before, '\n') + 1
	return strings.count(before, "\n") + 1, utf8.rune_count_in_string(before[start:]) + 1
}

// Writes s as a quoted string.
write_string :: proc(b: ^strings.Builder, s: string) {
	strings.write_byte(b, '"')
	for i in 0 ..< len(s) {
		switch c := s[i]; c {
		case '"':  strings.write_string(b, `\"`)
		case '\\': strings.write_string(b, `\\`)
		case '\n': strings.write_string(b, `\n`)
		case '\t': strings.write_string(b, `\t`)
		case '\r': strings.write_string(b, `\r`)
		case 0 ..= 0x1f: fmt.sbprintf(b, "\\u%04x", c)
		case: strings.write_byte(b, c)
		}
	}
	strings.write_byte(b, '"')
}
