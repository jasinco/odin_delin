// core:testing, which programs that import this package get too, does not compile for these
#+build !js
#+build !freestanding
package delin

// The fast parser has to accept the same sources as the scalar one, with the
// same result. parse() would hide a difference: it asks the scalar parser
// whenever the fast one says no.

import "core:fmt"
import "core:math/rand"
import "core:mem"
import "core:mem/virtual"
import "core:strings"
import "core:testing"

FUZZ_ROUNDS :: #config(FUZZ_ROUNDS, 60_000)

@(private="file")
same :: proc(a, b: Value) -> bool {
	switch x in a {
	case nil:    return b == nil
	case bool:   y, ok := b.(bool);   return ok && x == y
	case i128:   y, ok := b.(i128);   return ok && x == y
	case f64:    y, ok := b.(f64);    return ok && transmute(u64)x == transmute(u64)y
	case string: y, ok := b.(string); return ok && x == y
	case []Value:
		y, ok := b.([]Value)
		if !ok || len(x) != len(y) do return false
		for e, i in x do if !same(e, y[i]) do return false
		return true
	case ^Object:
		y, ok := b.(^Object)
		if !ok || len(x.entries) != len(y.entries) do return false
		for e, i in x.entries {
			f := y.entries[i]
			if e.key != f.key || e.offset != f.offset || e.implicit != f.implicit || !same(e.value, f.value) do return false
		}
		return true
	}
	return false
}

// Runs both parsers. The source is put at the very end of a page, before one
// that can't be read: a read after the end is a crash.
@(private="file")
Checker :: struct {
	arena: virtual.Arena,
	pages: []u8,
	usable: int,
}

@(private="file")
checker_init :: proc(c: ^Checker) {
	PAGE :: 4096
	c.usable = 1 << 20
	_ = virtual.arena_init_growing(&c.arena)
	c.pages, _ = virtual.reserve_and_commit(uint(c.usable + PAGE))
	virtual.protect(&c.pages[c.usable], PAGE, {})
}

@(private="file")
checker_destroy :: proc(c: ^Checker) {
	virtual.release(raw_data(c.pages), len(c.pages))
	virtual.arena_destroy(&c.arena)
}

@(private="file")
agree :: proc(t: ^testing.T, c: ^Checker, source: string, loc := #caller_location) -> (valid: bool) {
	src := string(c.pages[c.usable - len(source):c.usable])
	copy(c.pages[c.usable - len(source):], source)
	defer virtual.arena_free_all(&c.arena)
	a := virtual.arena_allocator(&c.arena)
	expected, err := parse_scalar(src, a)
	got, ok, _ := parse_fast(src, a)
	valid = err == nil
	shown := source if len(source) < 400 else source[len(source) - 400:]
	if ok != valid {
		testing.expectf(t, false, "fast: %v, scalar: %v, %d bytes: %q", ok, err, len(source), shown, loc = loc)
	} else if ok && !same(expected, got) {
		testing.expectf(t, false, "different trees, %d bytes: %q", len(source), shown, loc = loc)
	}
	return
}

@(private="file")
SAMPLES := []string{
	"", "# c", "a: 1\nb: [1, 2,]  # c\n", "a: 1, b: { c: true\n d: null }", "a.b: 1\na.c.d: 2\n\"a\".e: 3",
	`"a.b": "x\u00e9\n"`, `"\ud83d\ude00"`, `"\\"`, `"\\\"\\"`, `{"\"a\\": "\\\\", "b\/": "\t"}`,
	"a:\n  \\\\one # two \"\n  \\\\\n  \\\\three\\\nb: \"1\"", "[\n \\\\x\n , 1]", "\\\\x\r\n\\\\y\r\n",
	"true", "true: 1", "true # c\n: 1", "null.x: 1", `"a" : 1`, `"a"."b".c: 1`, "a:\r\n1\r\nb: 2",
	"[-0.5, 1e3, -170141183460469231731687303715884105728, -0, -0.0, 0e0]", "[1.7976931348623157e308, 5e-324, 1e-400]",
	"[9007199254740993.0, 123456789012345678901234567890.5, 0.000000000000000000000000001]",
	"# it's \"quoted\n a: 1 # and \" again\n b: \"# not a comment\" # é\n", "a: \"é😀\" # é😀",
	"a: 1\na: 2", "a.b: 1\na: {}", "a: {}\na.b: 1", "a: 1 b: 2", "[1 2]", "[1\n2]", "a: \\\\x", "a: \\x", "a:\n\\x", "a: blue",
	"a: 01", "a: 1.", "a: 1e", "a: -", "a: +1", "a: .5", "a: 1a", "a: truex", "a: true\"x\"", "a: \"\\x\"", "a: \"x\n\"", "a: \"x", `"\ud800"`,
	`"\udc00\ud800"`, `"\u12"`, `"\`, "a: 170141183460469231731687303715884105728", "a: 1e999", "a: {", "{}}", "a", "a: 1\rb: 2",
	"\ufeffa: 1", "a: \xff", "\"\xc3\"", "\"\xe2\x82\"", "\"\xf0\x9f\x98\"", "# \xc3", "\"\xed\xa0\x80\"", "\"\xf4\x90\x80\x80\"", "\"\xc0\x80\"",
	"# \x01", "# \x7f", "# \r", "# \r\n", "\\\\\r", "\\\\a\rb", "\"\x7f\"", "\"\x01\"", "a.: 1", ".a: 1", "a .b: 1", "a. b: 1", "a..b: 1",
	"{,}", "[,]", "[1,,2]", "{a: 1,, b: 2}", "a: 1,", ",", ":", "a:", "a: 1 # c\n, b: 2", "{a: 1 # c\n b: 2}", "a\x00: 1", "\x00", "a: \x00",
	"[\n\\\\a\n\\\\b\n\n\\\\c\n]", "[\n\\\\a\n# c\n\\\\c\n]", "a:\n\\\\x\n\\y", "1 # c", "1 2", "{} # c \"", "{}\n\\\\x",
	"[1 , 2]", "[1 ,]", "[1\n,]", "[1:2]", "[:]", "{a: 1 ,}", "{a: 1\n,}", "{a: 1\n, b: 2}", "{a: 1\n, , b: 2}", "{a:: 1}", "a: 1 :", "1 ,", "1:", "a: 1\n:",
	"{a: [1, 2] , b: {} , c: \"x\" , d: 1 # ,:\n , e: 2}", "a.b : 1 ,\na . c: 2", "[1,2\f]", "[1\f2]", "{a\x1a 1}",
}

@(test)
fast_samples :: proc(t: ^testing.T) {
	c: Checker
	checker_init(&c)
	defer checker_destroy(&c)
	for s in SAMPLES do agree(t, &c, s)
}

// Every sample at every position in a block, also at the end of a window.
@(test)
fast_offsets :: proc(t: ^testing.T) {
	c: Checker
	checker_init(&c)
	defer checker_destroy(&c)
	blanks := strings.repeat(" ", WINDOW + 64, context.temp_allocator)
	comment := strings.concatenate({"#", strings.repeat("\"", 70, context.temp_allocator)}, context.temp_allocator)
	for s in SAMPLES {
		if strings.has_prefix(s, "\ufeff") do continue
		for n in 0 ..= 66 {
			agree(t, &c, fmt.tprintf("%s%s", blanks[:n], s))
			agree(t, &c, fmt.tprintf("%s\n%s", comment[:n + 1], s))
			agree(t, &c, fmt.tprintf("%s%s\n%s", blanks[:WINDOW - n], s, blanks[:n]))
		}
		free_all(context.temp_allocator)
	}
}

@(private="file")
PIECES := []string{
	"{", "}", "[", "]", ":", ",", "\n", "\n", " ", "\t", "\r", "\r\n", "\"", "\"", "\\", "\\\\", "\n\\\\", "#", "# c\n", ".", "-",
	"a", "b", "c.d", "a.b", "a: ", "b: ", "c: 1\n", "\"a\"", "\"b\": ", "\"\\n\"", "\"\\u0041\"", "\"é\"", "\"\\\\\"", "true", "false", "null",
	"0", "1", "12.5", "1e5", "é", "\xf0\x9f", "\x80", "\x01", "\x7f", "        ", "                                ", "long_key_name",
}

@(test)
fast_soup :: proc(t: ^testing.T) {
	c: Checker
	checker_init(&c)
	defer checker_destroy(&c)
	b := strings.builder_make(context.temp_allocator)
	for _ in 0 ..< FUZZ_ROUNDS {
		strings.builder_reset(&b)
		for _ in 0 ..< rand.int_max(40) do strings.write_string(&b, rand.choice(PIECES))
		agree(t, &c, strings.to_string(b))
	}
}

// A random valid source.
@(private="file")
generate :: proc(b: ^strings.Builder, depth: int) {
	gap :: proc(b: ^strings.Builder, line := false) {
		if line do strings.write_string(b, rand.choice([]string{"\n", "\r\n", " # x \"y\" \\ é\n", "\n\n  "}))
		for rand.int_max(3) == 0 do strings.write_string(b, rand.choice([]string{" ", "\t", "\r ", "\n", "# \"c\n", "      ", "\r\n"}))
	}
	name :: proc(b: ^strings.Builder, i: int) {
		switch rand.int_max(6) {
		case 0:  fmt.sbprintf(b, `"k %d"`, i)
		case 1:  fmt.sbprintf(b, `"\u006b\n%d"`, i)
		case 2:  fmt.sbprintf(b, "dir%d.k%d", rand.int_max(3), i)
		case 3:  fmt.sbprintf(b, `dir%d."sub.%d".k%d`, rand.int_max(3), rand.int_max(2), i)
		case:    fmt.sbprintf(b, "k%d", i)
		}
	}
	// Returns whether it ends with raw text, which needs a line break.
	any_value :: proc(b: ^strings.Builder, depth: int) -> bool {
		switch rand.int_max(10 if depth > 0 else 8) {
		case 0: fmt.sbprint(b, rand.int63() >> uint(rand.int_max(63)))
		case 1: fmt.sbprintf(b, "-%d%d", rand.int63(), rand.int63() / 100)
		case 2: fmt.sbprintf(b, "%d.%de%d", rand.int63() >> uint(rand.int_max(63)), rand.int63() >> uint(rand.int_max(63)), rand.int_max(600) - 320)
		case 3: fmt.sbprintf(b, "%d.%d", rand.int_max(1000), rand.int_max(1000000))
		case 4: strings.write_string(b, rand.choice([]string{"true", "false", "null"}))
		case 5:
			strings.write_byte(b, '"')
			for _ in 0 ..< rand.int_max(30) do strings.write_string(b, rand.choice([]string{"a", "b c", "#", "é", "😀", `\"`, `\\`, `\/`, `\u20ac`, `\ud83d\ude00`, "{", "],"}))
			strings.write_byte(b, '"')
		case 6: strings.write_string(b, `"plain text"`)
		case 7:
			for _ in 0 ..= rand.int_max(3) {
				strings.write_string(b, rand.choice([]string{"\n\\\\", "\r\n  \\\\", "\n\t\\\\"}))
				for _ in 0 ..< rand.int_max(12) do strings.write_string(b, rand.choice([]string{"raw ", "\"", "\\", "# ", "é", "}", "\t"}))
			}
			return true
		case 8:
			strings.write_byte(b, '[')
			for _ in 0 ..< rand.int_max(6) {
				gap(b)
				raw := any_value(b, depth - 1)
				gap(b, raw)
				strings.write_byte(b, ',')
			}
			gap(b)
			strings.write_byte(b, ']')
		case 9:
			strings.write_byte(b, '{')
			generate(b, depth - 1)
			strings.write_byte(b, '}')
		}
		return false
	}
	count := rand.int_max(8)
	if rand.int_max(50) == 0 do count = LINEAR + rand.int_max(LINEAR)
	for i in 0 ..< count {
		gap(b)
		name(b, i)
		gap(b)
		strings.write_byte(b, ':')
		gap(b)
		raw := any_value(b, depth)
		if rand.int_max(2) == 0 {
			gap(b, true)
		} else {
			gap(b, raw)
			strings.write_byte(b, ',')
			gap(b)
		}
	}
}

// Valid sources, and the same ones with a few bytes changed.
@(test)
fast_generated :: proc(t: ^testing.T) {
	c: Checker
	checker_init(&c)
	defer checker_destroy(&c)
	b := strings.builder_make()
	defer strings.builder_destroy(&b)
	valid := 0
	rounds := FUZZ_ROUNDS / 10
	for _ in 0 ..< rounds {
		strings.builder_reset(&b)
		generate(&b, 4)
		if len(b.buf) >= c.usable do continue
		if agree(t, &c, strings.to_string(b)) do valid += 1
		if len(b.buf) == 0 do continue
		for _ in 0 ..< 4 {
			i := rand.int_max(len(b.buf))
			old := b.buf[i]
			b.buf[i] = rand.choice(transmute([]u8)string("{}[]:,\"\\# \n\r\t.-0a\x00\x01\x7f\x80\xc3\xff"))
			agree(t, &c, strings.to_string(b))
			b.buf[i] = old
		}
		free_all(context.temp_allocator)
	}
	testing.expectf(t, valid > rounds * 9 / 10, "only %d of %d were valid", valid, rounds)
}

// Without AVX2.
@(test)
fast_generic_scanner :: proc(t: ^testing.T) {
	b := strings.builder_make()
	defer strings.builder_destroy(&b)
	x := new(Scanner)
	y := new(Scanner)
	tokens := new([2]Tokens)
	defer { free(x); free(y); free(tokens) }
	for round in 0 ..< FUZZ_ROUNDS / 20 {
		strings.builder_reset(&b)
		if round % 2 == 0 do generate(&b, 4)
		else do for _ in 0 ..< rand.int_max(100) do strings.write_string(&b, rand.choice(PIECES))
		x^ = {src = strings.to_string(b), tokens = &tokens[0]}
		y^ = {src = x.src, tokens = &tokens[1]}
		for !x.done && !x.failed {
			for s in ([]^Scanner{x, y}) do s.base, s.count = s.pos, 0
			scan_window_generic(x)
			when HAS_AVX2_SCANNER {
				if use_avx2 do scan_window_avx2(y)
				else do scan_window_generic(y)
			} else {
				scan_window_generic(y)
			}
			ok := x.failed == y.failed && (x.failed || x.count == y.count && x.pos == y.pos && x.done == y.done && x.separators == y.separators &&
				mem.compare(mem.slice_to_bytes(x.tokens[:x.count]), mem.slice_to_bytes(y.tokens[:y.count])) == 0)
			testing.expectf(t, ok, "%q", strings.to_string(b))
			if !ok do return
		}
		free_all(context.temp_allocator)
	}
}

// Append works on the entries, and with a tracking heap nothing is freed twice.
@(test)
entries_can_grow :: proc(t: ^testing.T) {
	arena: virtual.Arena
	defer virtual.arena_destroy(&arena)
	v, err := parse("a: {x: 1}\nb.c: 2", virtual.arena_allocator(&arena))
	testing.expect(t, err == nil)
	root := v.(^Object)
	for i in 0 ..< 100 {
		append(&get(root, "a").value.(^Object).entries, Entry{key = "y", value = i128(i)})
		append(&get(root, "b").value.(^Object).entries, Entry{key = "z", value = i128(i)})
	}
	append(&root.entries, Entry{key = "d", value = true})
	testing.expect_value(t, len(get(root, "a").value.(^Object).entries), 101)
	testing.expect_value(t, get(get(root, "a").value.(^Object), "x").value.(i128), 1)
	testing.expect_value(t, get(get(root, "b").value.(^Object), "c").value.(i128), 2)
	testing.expect_value(t, get(root, "d").value.(bool), true)
}

// 200 000 keys: this would take minutes if each one were compared with the others.
@(test)
many_keys :: proc(t: ^testing.T) {
	arena: virtual.Arena
	defer virtual.arena_destroy(&arena)
	a := virtual.arena_allocator(&arena)
	N :: 200_000
	for format in ([]string{"key%d: 1\n", "dir.key%d: 1\n"}) {
		b := strings.builder_make(a)
		for i in 0 ..< N do fmt.sbprintf(&b, format, i)
		v, ok, _ := parse_fast(strings.to_string(b), a)
		testing.expect(t, ok)
		root := v.(^Object)
		if format[0] == 'd' do root = root.entries[0].value.(^Object)
		testing.expect_value(t, len(root.entries), N)
		fmt.sbprintf(&b, format, N / 2)
		_, err := parse(strings.to_string(b), a)
		e, bad := err.?
		testing.expect(t, bad)
		testing.expect_value(t, e.line, N + 1)
	}
}

@(private="file")
DOCUMENT :: `# all kinds of values
server.http.port: 8080, server.http."host": "0.0.0.0"
"quoted \u00e9\n": "caf\u00e9 \"é😀\" \\ \/", server.x: {a: 1 , b: [1, -2.5e3, true, false, null,], "": {}}
text:
  \\ first "line" # not a comment
  \\
	\\ last
list: [
  \\raw
  , [[]], {}, 170141183460469231731687303715884105727, 0.1234567890123456789, "long enough for more than one step of 16"
]
`

// Sources that end anywhere, also inside a character.
@(test)
every_prefix :: proc(t: ^testing.T) {
	c: Checker
	checker_init(&c)
	defer checker_destroy(&c)
	document := DOCUMENT
	testing.expect(t, agree(t, &c, document))
	for i in 0 ..= len(document) {
		agree(t, &c, document[:i])
		agree(t, &c, document[i:])
	}
	// and with any one byte replaced by any other
	b := transmute([]u8)strings.clone(DOCUMENT)
	defer delete(b)
	for i in 0 ..< len(b) {
		old := b[i]
		for x in 0 ..< 256 {
			b[i] = u8(x)
			agree(t, &c, string(b))
		}
		b[i] = old
	}
}

// Too little memory is an error, not a crash.
@(test)
little_memory :: proc(t: ^testing.T) {
	b := strings.builder_make()
	defer strings.builder_destroy(&b)
	strings.write_string(&b, DOCUMENT)
	for i in 0 ..< 200 do fmt.sbprintf(&b, "key%d: %s\ndir.key%d: %d\n", i, `{a.b: "\n"}`, i, i)
	buffer := make([]u8, 256 * 1024)
	defer delete(buffer)
	for src in ([]string{DOCUMENT, strings.to_string(b), "a: ?"}) {
		succeeded := false
		for size := 0; size <= len(buffer); size += 1 + size / 64 {
			arena: mem.Arena
			mem.arena_init(&arena, buffer[:size])
			v, err := parse(src, mem.arena_allocator(&arena))
			e, bad := err.?
			if src == "a: ?" {
				testing.expect(t, bad && (e.col == 4 || e.msg == "out of memory"))
			} else if bad {
				testing.expect_value(t, e.msg, "out of memory")
				testing.expect(t, !succeeded)
			} else {
				succeeded = true
				testing.expect(t, v != nil)
			}
		}
		testing.expect(t, succeeded || src == "a: ?")
	}
	_, err := parse("a: 1", mem.nil_allocator())
	testing.expect(t, err != nil)
}

// An allocator that only has what every allocator has.
@(test)
simple_allocator :: proc(t: ^testing.T) {
	arena: virtual.Arena
	defer virtual.arena_destroy(&arena)
	simple :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
		if mode != .Alloc do return nil, .Mode_Not_Implemented
		return virtual.arena_allocator_proc(data, mode, size, alignment, old, old_size, loc)
	}
	v, err := parse(DOCUMENT, {simple, &arena})
	testing.expect(t, err == nil)
	append(&v.(^Object).entries, Entry{key = "new"})
	testing.expect_value(t, get(v.(^Object), "new").key, "new")
}

// After an error there is only the message to free, whatever was read before it.
@(test)
errors_leave_nothing :: proc(t: ^testing.T) {
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	a := mem.tracking_allocator(&track)
	for end in ([]string{"?", "text: 1", "[", "\xff"}) {
		src := strings.concatenate({DOCUMENT, end}, context.temp_allocator)
		_, err := parse(src, a)
		e, bad := err.?
		testing.expect(t, bad)
		testing.expect_value(t, len(track.allocation_map), 1)
		delete(e.msg, a)
		testing.expect_value(t, len(track.allocation_map), 0)
		testing.expect_value(t, len(track.bad_free_array), 0)
	}
}
