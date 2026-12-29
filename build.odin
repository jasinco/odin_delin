// Stage 2 of the fast parser: makes the tree from the tokens of scan.odin.
//
// It only says whether the source is valid. The reasons, with a position, come
// from the parser in scalar.odin, which then reads the source again.
#+private
package delin

import "base:intrinsics"
import "base:runtime"
import "core:mem"
import "core:simd"
import "core:strconv"
import "core:strings"

Builder :: struct {
	using scanner: Scanner,
	memory: Memory,
	keys:   Index,
	found:  int, // the : and , so far
	full:   bool, // see parse_fast
	last:   int, // where the word starts that the source ends in, or len(src)

	// The entries and elements of the containers that are still open. They move
	// to `memory` when the container closes and its size is known.
	stack:  []u8,
	top:    int,
	first:  []u8, // the stack, until it needs more
}

// Apart from Builder, since they must not be filled with zeros: that takes longer
// than to parse a small file. For a struct with padding Odin does that even with
// `---`, so this one can't have any.
Buffers :: struct {
	tokens: Tokens,
	stack:  [1024]Cell,
}
#assert(size_of(Buffers) == size_of(Tokens) + 1024 * size_of(Cell))

// Value has an i128, which needs this alignment.
Cell :: struct #align(16) {
	bytes: [16]u8,
}
#assert(align_of(Entry) <= align_of(Cell))

// What the bytes are outside strings.
Class :: enum u8 {
	Key,       // in a bare key
	Key_Start, // and at its start
	Stop,      // ends a word: blanks, punctuation, quotes, # and \
}

@(rodata)
classes := #partial [256]bit_set[Class; u8]{
	'a' ..= 'z' = {.Key, .Key_Start}, 'A' ..= 'Z' = {.Key, .Key_Start},
	'_' = {.Key, .Key_Start}, '$' = {.Key, .Key_Start},
	'0' ..= '9' = {.Key}, '-' = {.Key},
	' ' = {.Stop}, '\t' = {.Stop}, '\r' = {.Stop}, '\n' = {.Stop},
	'{' = {.Stop}, '}' = {.Stop}, '[' = {.Stop}, ']' = {.Stop}, ':' = {.Stop}, ',' = {.Stop},
	'"' = {.Stop}, '#' = {.Stop}, '\\' = {.Stop},
}

// If it fails, `out_of_memory` says whether that was the reason.
parse_fast :: proc(src: string, allocator: mem.Allocator) -> (v: Value, ok: bool, out_of_memory: bool) {
	if strings.has_prefix(src, "\ufeff") do return
	context.allocator = allocator // for what is shared with the scalar parser
	buffers: Buffers = ---
	b: Builder
	b.tokens = &buffers.tokens
	b.first = mem.slice_to_bytes(buffers.stack[:])
	b.memory.backing = allocator
	b.last = len(src)
	for b.last > 0 && (.Stop not_in classes[src[b.last - 1]]) do b.last -= 1

	// A comma directly after a value is easy to see. One after a blank, before a
	// closing bracket or a new line, is not looked for at first, since there is
	// almost never one. When the count says that there was, all is read again.
	v, ok = document_fast(&b, src, false)
	if ok && b.found != b.separators {
		memory_destroy(&b.memory)
		v, ok = document_fast(&b, src, true)
		ok &&= b.found == b.separators
	}
	if !ok {
		out_of_memory = b.memory.exhausted || b.keys.exhausted
		memory_destroy(&b.memory)
		return nil, false, out_of_memory
	}
	return v, true, false
}

document_fast :: proc(b: ^Builder, src: string, full: bool) -> (v: Value, ok: bool) #no_bounds_check {
	b.src = src
	b.base, b.pos, b.cur, b.count, b.separators = 0, 0, 0, 0, 0
	b.done, b.failed = false, false
	b.carry = {}
	b.keys = {}
	b.found, b.top, b.full = 0, 0, full
	b.stack = b.first
	defer {
		if raw_data(b.stack) != raw_data(b.first) do delete(b.stack, runtime.heap_allocator())
		index_destroy(&b.keys)
	}

	look := Parser{src = src, fresh = true}
	space(&look) or_return
	if !is_root_value(&look) {
		o := object(b, 1, false) or_return
		return o, !b.failed
	}
	r: Reader
	at, c := next(b, &r.cur)
	slot := push(b, Value) or_return
	value(b, &r, slot, at, c, 0) or_return
	b.found += r.found
	at, _ = next(b, &r.cur)
	return (^Value)(&b.stack[slot])^, at == len(src) && !b.failed
}

// Where a container is in the source. It is local, so that it can stay in
// registers: otherwise each token waits for the one before it to be stored.
Reader :: struct {
	cur:   int, // a copy of b.cur
	end:   int, // after the last key or value
	found: int, // to be added to b.found
}

// Reserves an item on the stack. It is an offset, since the stack can move.
push :: #force_inline proc(b: ^Builder, $T: typeid) -> (slot: int, ok: bool) #no_bounds_check {
	slot = b.top
	if slot + size_of(T) > len(b.stack) do grow_stack(b) or_return
	b.top = slot + size_of(T)
	return slot, true
}

grow_stack :: #force_no_inline proc(b: ^Builder) -> bool {
	bigger, err := mem.alloc_bytes_non_zeroed(len(b.stack) * 2, 16, runtime.heap_allocator())
	if err != nil {
		b.memory.exhausted = true
		return false
	}
	copy(bigger, b.stack[:b.top])
	if raw_data(b.stack) != raw_data(b.first) do delete(b.stack, runtime.heap_allocator())
	b.stack = bigger
	return true
}

// Moves the items from `start` on out of the stack.
pop :: #force_inline proc(b: ^Builder, start: int, $T: typeid) -> (items: []T, ok: bool) #no_bounds_check {
	size := b.top - start
	b.top = start
	if size == 0 do return nil, true
	to := ([^]u64)(memory_alloc(&b.memory, size) or_return)
	from := ([^]u64)(&b.stack[start])
	// Word by word, as they were written. The last ones were written just now, and
	// the CPU can't load two of those at once without waiting for the cache.
	// Volatile, or the compiler would load them in pairs.
	words := size / size_of(u64)
	recent := max(words - 64, 0)
	if recent > 0 do intrinsics.mem_copy_non_overlapping(to, from, recent * size_of(u64))
	for i := recent; i < words; i += 4 {
		#unroll for j in 0 ..< 4 do to[i + j] = intrinsics.volatile_load(&from[i + j])
	}
	return ([^]T)(to)[:size / size_of(T)], true
}

// The value that starts with the token `at`.
value :: #force_inline proc(b: ^Builder, r: ^Reader, slot: int, at: int, c: u8, depth: int) -> bool #no_bounds_check {
	at_slot :: #force_inline proc(b: ^Builder, slot: int) -> ^Value #no_bounds_check {
		return (^Value)(&b.stack[slot])
	}
	switch c {
	case '"':
		at_slot(b, slot)^ = quoted_token(b, r, at) or_return
	case '{':
		if depth >= MAX_DEPTH do return false
		b.cur = r.cur
		o := object(b, depth + 1, true) or_return
		at_slot(b, slot)^ = o
		r.cur = b.cur
		r.end = b.base + int(b.tokens[r.cur - 1]) + 1
	case '[':
		if depth >= MAX_DEPTH do return false
		b.cur = r.cur
		array(b, slot, depth + 1) or_return
		r.cur = b.cur
		r.end = b.base + int(b.tokens[r.cur - 1]) + 1
	case '-', '0' ..= '9':
		r.end = number(b, at_slot(b, slot), at) or_return
	case '\\':
		b.cur = r.cur
		text: string
		text, r.end = raw_text(b, at) or_return
		at_slot(b, slot)^ = text
		r.cur = b.cur
	case 't':
		r.end = at + 4
		if !is_word(b, at, "true") do return false
		at_slot(b, slot)^ = true
	case 'f':
		r.end = at + 5
		if !is_word(b, at + 1, "alse") do return false
		at_slot(b, slot)^ = false
	case 'n':
		r.end = at + 4
		if !is_word(b, at, "null") do return false
		at_slot(b, slot)^ = nil
	case:
		return false
	}
	return true
}

is_word :: #force_inline proc(b: ^Builder, at: int, $WORD: string) -> bool #no_bounds_check {
	#assert(len(WORD) == 4)
	W :: u32(WORD[0]) | u32(WORD[1]) << 8 | u32(WORD[2]) << 16 | u32(WORD[3]) << 24
	end := at + 4
	if end > len(b.src) || u32(intrinsics.unaligned_load((^u32le)(&raw_data(b.src)[at]))) != W do return false
	return end == len(b.src) || .Stop in classes[b.src[end]]
}

// Takes the : or , at the first byte after r.end that is not blank.
separator :: #force_inline proc(b: ^Builder, r: ^Reader, $C: u8) -> bool #no_bounds_check {
	if r.end < len(b.src) && b.src[r.end] == C {
		r.found += 1
		return true
	}
	return false
}

separator_after_blanks :: #force_no_inline proc(b: ^Builder, r: ^Reader, c: u8) -> bool {
	p := Parser{src = b.src, i = r.end}
	if _, ok := space(&p); !ok || at(&p) != c do return false
	r.found += 1
	return true
}

object :: proc(b: ^Builder, depth: int, braces: bool) -> (o: ^Object, ok: bool) #no_bounds_check {
	src := b.src
	o = (^Object)(memory_alloc(&b.memory, size_of(Object)) or_return)
	start := b.top
	filter: Filter
	r := Reader{cur = b.cur}
	at, c := next(b, &r.cur)
	for {
		if c == '}' {
			if !braces do return nil, false
			break
		}
		if at == len(src) {
			if braces do return nil, false
			break
		}

		// the key
		name: string
		key_at := at
		if c == '"' {
			name = quoted_token(b, &r, at) or_return
		} else {
			if .Key_Start not_in classes[c] do return nil, false
			end := at + 1
			for end < len(src) && (.Key in classes[src[end]]) do end += 1
			r.end = end
			name = src[at:end]
		}
		into: ^Object // where a dotted path leads to
		inner := depth
		if separator(b, &r, ':') {
			if filter_add(&filter, name, src) && index_find(&b.keys, o, open_entries(b, start), name) >= 0 do return nil, false
			at, c = next(b, &r.cur)
		} else {
			if r.end < len(src) && src[r.end] == '.' {
				b.cur = r.cur
				into, name, key_at, inner, r.end = path(b, o, start, &filter, name, at, r.end, depth) or_return
				r.cur = b.cur
				if index_find(&b.keys, into, into.entries[:], name) >= 0 do return nil, false
			} else if filter_add(&filter, name, src) && index_find(&b.keys, o, open_entries(b, start), name) >= 0 {
				return nil, false
			}
			if !separator(b, &r, ':') && !separator_after_blanks(b, &r, ':') do return nil, false
			// what a path is made of can also be tokens
			for at, c = next(b, &r.cur); at < r.end; at, c = next(b, &r.cur) {}
		}

		slot := push(b, Entry) or_return
		value(b, &r, slot + int(offset_of(Entry, value)), at, c, inner) or_return
		e := (^Entry)(&b.stack[slot])
		e.key = name
		e.offset = key_at
		e.implicit = false
		if into == nil {
			if b.top - start > LINEAR * size_of(Entry) {
				index_insert(&b.keys, o, open_entries(b, start)) or_return
			}
		} else {
			b.top = slot
			add_entry(b, into, e^) or_return
		}

		was_raw := c == '\\'
		if separator(b, &r, ',') {
			at, c = next(b, &r.cur)
			continue
		}
		at, c = next(b, &r.cur)
		if was_raw || b.full {
			if separator_after_blanks(b, &r, ',') do continue
		}
		if c != '}' && at < len(src) && !has_newline(src[r.end:at]) {
			if !separator_after_blanks(b, &r, ',') do return nil, false
		}
	}
	b.cur = r.cur
	b.found += r.found
	entries := pop(b, start, Entry) or_return
	o.entries = transmute([dynamic]Entry)runtime.Raw_Dynamic_Array{
		data = raw_data(entries), len = len(entries), cap = len(entries),
		allocator = memory_allocator(&b.memory),
	}
	return o, true
}

// The entries so far of the object that is on top of the stack.
open_entries :: #force_inline proc(b: ^Builder, start: int) -> []Entry #no_bounds_check {
	return ([^]Entry)(&b.stack[start])[:(b.top - start) / size_of(Entry)]
}

has_newline :: #force_inline proc(gap: string) -> bool {
	for i in 0 ..< len(gap) do if gap[i] == '\n' do return true
	return false
}

// A dotted path: `name`, in front of the dot at `name_end`, is the first of the
// objects to go into. Returns the last one, the key in it, the depth there and
// where the path ends.
path :: #force_no_inline proc(
	b: ^Builder, o: ^Object, start: int, filter: ^Filter, name: string, name_at, name_end, depth: int,
) -> (into: ^Object, leaf: string, leaf_at, inner, end: int, ok: bool) {
	leaf, leaf_at, inner = name, name_at, depth
	p := Parser{src = b.src, i = name_end}
	for {
		inner += 1
		if inner > MAX_DEPTH do return
		scope := into if into != nil else o
		entries := into.entries[:] if into != nil else open_entries(b, start)
		if i := index_find(&b.keys, scope, entries, leaf); i >= 0 {
			if !entries[i].implicit do return
			into = entries[i].value.(^Object)
		} else {
			child := (^Object)(memory_alloc(&b.memory, size_of(Object)) or_return)
			child.entries = {}
			child.entries.allocator = memory_allocator(&b.memory)
			e := Entry{leaf, child, leaf_at, true}
			if into != nil {
				add_entry(b, into, e) or_return
			} else {
				slot := push(b, Entry) or_return
				(^Entry)(&b.stack[slot])^ = e
				filter_add(filter, leaf, b.src)
				index_added(&b.keys, o, open_entries(b, start)) or_return
			}
			into = child
		}
		p.i += 1 // the dot
		leaf_at = p.i
		if p.i < len(p.src) && .Key_Start in classes[p.src[p.i]] {
			for p.i < len(p.src) && (.Key in classes[p.src[p.i]]) do p.i += 1
			leaf = p.src[leaf_at:p.i]
		} else {
			leaf = key(&p) or_return
		}
		if p.i >= len(p.src) do return
		if p.src[p.i] != '.' do break
	}
	return into, leaf, leaf_at, inner, p.i, .Stop in classes[p.src[p.i]]
}

// Adds to an object that a path made.
add_entry :: proc(b: ^Builder, o: ^Object, e: Entry) -> bool #no_bounds_check {
	raw := (^runtime.Raw_Dynamic_Array)(&o.entries)
	if raw.len == raw.cap {
		capacity := max(4, raw.cap * 2)
		data := memory_alloc(&b.memory, capacity * size_of(Entry)) or_return
		intrinsics.mem_copy_non_overlapping(data, raw.data, raw.len * size_of(Entry))
		raw.data, raw.cap = data, capacity
	}
	([^]Entry)(raw.data)[raw.len] = e
	raw.len += 1
	return index_added(&b.keys, o, o.entries[:])
}

// The elements of an array, up to its ]. The result goes directly to its slot:
// returning it costs a store and a load of another size, which the CPU can't
// forward.
array :: proc(b: ^Builder, result: int, depth: int) -> bool #no_bounds_check {
	start := b.top
	r := Reader{cur = b.cur}
	at, c := next(b, &r.cur)
	for c != ']' {
		slot := push(b, Value) or_return
		value(b, &r, slot, at, c, depth) or_return
		was_raw := c == '\\'
		comma := separator(b, &r, ',')
		at, c = next(b, &r.cur)
		if comma do continue
		if c != ']' || was_raw || b.full {
			if !separator_after_blanks(b, &r, ',') && c != ']' do return false
		}
	}
	b.cur = r.cur
	b.found += r.found
	list := pop(b, start, Value) or_return
	(^Value)(&b.stack[result])^ = list
	return true
}

// The string whose opening quote is the token `at`.
quoted_token :: #force_inline proc(b: ^Builder, r: ^Reader, at: int) -> (s: string, ok: bool) #no_bounds_check {
	STEP :: 16
	src := raw_data(b.src)
	i := at + 1
	for i + STEP <= len(b.src) {
		v := intrinsics.unaligned_load((^simd.u8x16)(&src[i]))
		quotes := u32(transmute(u16)simd.extract_msbs(simd.lanes_eq(v, simd.u8x16('"'))))
		backslashes := u32(transmute(u16)simd.extract_msbs(simd.lanes_eq(v, simd.u8x16('\\'))))
		if (backslashes - 1) & quotes != 0 { // a quote before the first backslash
			end := i + int(intrinsics.count_trailing_zeros(quotes))
			r.end = end + 1
			return string(src[at + 1:end]), true
		}
		if backslashes != 0 do break
		i += STEP
	}
	return quoted_slow(b, r, at, i)
}

// A string with escapes, or near the end of the source. There is nothing special
// before `from`.
quoted_slow :: #force_no_inline proc(b: ^Builder, r: ^Reader, at: int, from: int) -> (s: string, ok: bool) #no_bounds_check {
	src := b.src
	limit: int // somewhere after the closing quote
	if r.cur < b.count {
		limit = b.base + int(b.tokens[r.cur])
	} else {
		escaped := false
		i := from
		for i < len(src) && src[i] != '"' {
			if src[i] == '\\' {
				escaped = true
				i += 1
			}
			i += 1
		}
		if i >= len(src) do return "", false
		limit = i + 1
		if !escaped {
			r.end = limit
			return src[at + 1:i], true
		}
	}

	STEP :: 16
	// never longer than the source, except for what a step writes too much
	out := memory_alloc(&b.memory, limit - at + STEP) or_return
	i, n := at + 1, 0
	for {
		// copy up to the next quote or backslash
		if i + STEP <= len(src) {
			v := intrinsics.unaligned_load((^simd.u8x16)(&raw_data(src)[i]))
			intrinsics.unaligned_store((^simd.u8x16)(&out[n]), v)
			special := simd.bit_or(simd.lanes_eq(v, simd.u8x16('\\')), simd.lanes_eq(v, simd.u8x16('"')))
			found := u32(transmute(u16)simd.extract_msbs(special))
			plain := int(intrinsics.count_trailing_zeros(found | 1 << STEP))
			i += plain
			n += plain
			if plain == STEP do continue
		} else if src[i] != '\\' && src[i] != '"' {
			out[n] = src[i]
			i += 1
			n += 1
			continue
		}
		if src[i] == '"' do break
		// the closing quote is still to come, so there is a byte after this one
		c := src[i + 1]
		if c != 'u' {
			c = simple_escapes[c]
			if c == 0 do return "", false
			out[n] = c
			i += 2
			n += 1
			continue
		}
		char := hex4(src, i) or_return
		i += 6
		if char >= 0xd800 && char <= 0xdfff {
			low := hex4(src, i) or_return
			i += 6
			if char >= 0xdc00 || low < 0xdc00 || low > 0xdfff do return "", false
			char = 0x10000 + (char - 0xd800) << 10 + (low - 0xdc00)
		}
		switch {
		case char < 0x80:
			out[n] = u8(char)
			n += 1
		case char < 0x800:
			out[n], out[n + 1] = u8(0xc0 | char >> 6), u8(0x80 | char & 0x3f)
			n += 2
		case char < 0x10000:
			out[n], out[n + 1] = u8(0xe0 | char >> 12), u8(0x80 | char >> 6 & 0x3f)
			out[n + 2] = u8(0x80 | char & 0x3f)
			n += 3
		case:
			out[n], out[n + 1] = u8(0xf0 | char >> 18), u8(0x80 | char >> 12 & 0x3f)
			out[n + 2], out[n + 3] = u8(0x80 | char >> 6 & 0x3f), u8(0x80 | char & 0x3f)
			n += 4
		}
	}
	r.end = i + 1
	memory_give_back(&b.memory, out[n:])
	return string(out[:n]), true
}

@(rodata)
simple_escapes := #partial [256]u8{
	'"' = '"', '\\' = '\\', '/' = '/', 'b' = '\b', 'f' = '\f', 'n' = '\n', 'r' = '\r', 't' = '\t',
}

// 0xff: not a hex digit
@(rodata)
hex_digits := [256]u8{
	0 ..< '0' = 0xff,
	'0' = 0, '1' = 1, '2' = 2, '3' = 3, '4' = 4, '5' = 5, '6' = 6, '7' = 7, '8' = 8, '9' = 9,
	'9' + 1 ..< 'A' = 0xff,
	'A' = 10, 'B' = 11, 'C' = 12, 'D' = 13, 'E' = 14, 'F' = 15,
	'F' + 1 ..< 'a' = 0xff,
	'a' = 10, 'b' = 11, 'c' = 12, 'd' = 13, 'e' = 14, 'f' = 15,
	'f' + 1 ..= 255 = 0xff,
}

// The \uXXXX at i.
hex4 :: #force_inline proc(s: string, i: int) -> (n: u32, ok: bool) #no_bounds_check {
	if i + 6 > len(s) || s[i] != '\\' || s[i + 1] != 'u' do return 0, false
	d0, d1, d2, d3 := hex_digits[s[i + 2]], hex_digits[s[i + 3]], hex_digits[s[i + 4]], hex_digits[s[i + 5]]
	return u32(d0) << 12 | u32(d1) << 8 | u32(d2) << 4 | u32(d3), (d0 | d1 | d2 | d3) < 16
}

// Lines that start with \\, joined with \n. The first one starts at `at`.
raw_text :: #force_no_inline proc(b: ^Builder, at: int) -> (s: string, end: int, ok: bool) {
	// The line without its \\, and where its line break is.
	line :: proc(src: string, at: int) -> (text: string, end: int) {
		end = strings.index_byte(src[at:], '\n')
		end = len(src) if end < 0 else at + end
		text = src[at + 2:end]
		if end < len(src) do text = strings.trim_suffix(text, "\r")
		return
	}
	is_raw :: proc(src: string, at: int) -> bool {
		return strings.has_prefix(src[at:], `\\`)
	}
	src := b.src
	if !is_raw(src, at) do return "", 0, false
	i := at
	for i > 0 && (src[i - 1] == ' ' || src[i - 1] == '\t' || src[i - 1] == '\r') do i -= 1
	if i > 0 && src[i - 1] != '\n' do return "", 0, false // not on its own line

	s, end = line(src, at)
	size := len(s)
	count := 1
	for i = end; i < len(src); count += 1 {
		i += 1
		for i < len(src) && (src[i] == ' ' || src[i] == '\t' || src[i] == '\r') do i += 1
		if !is_raw(src, i) do break
		next(b, &b.cur) // its token
		text: string
		text, i = line(src, i)
		size += 1 + len(text)
		end = i
	}
	if count == 1 do return s, end, true

	out := memory_alloc(&b.memory, size) or_return
	n := copy(out[:size], s)
	i = at
	for n < size {
		_, i = line(src, i)
		i += 1
		for src[i] != '\\' do i += 1
		text, _ := line(src, i)
		out[n] = '\n'
		n += 1 + copy(out[n + 1:size], text)
	}
	return string(out[:size]), end, true
}

number :: #force_inline proc(b: ^Builder, v: ^Value, at: int) -> (end: int, ok: bool) #no_bounds_check {
	// Before b.last there is a byte that ends the number, so no need to look
	// for the end of the source.
	if at >= b.last do return long_number(b, v, at)
	src := raw_data(b.src)
	i := at
	negative := src[i] == '-'
	i += int(negative)
	first := i
	m: u64
	for {
		d := src[i] - '0'
		if d > 9 do break
		m = m * 10 + u64(d)
		i += 1
	}
	count := i - first
	if count == 0 || (count > 1 && src[first] == '0') do return 0, false
	if src[i] != '.' && src[i] | 0x20 != 'e' {
		if count > 19 do return long_number(b, v, at)
		v^ = -i128(m) if negative else i128(m)
		return i, .Stop in classes[src[i]]
	}

	exp := 0
	if src[i] == '.' {
		i += 1
		start := i
		for i + 8 <= len(b.src) {
			eight := intrinsics.unaligned_load((^u64le)(&src[i]))
			if !strconv.is_made_of_eight_digits_fast(u64(eight)) do break
			m = m * 100_000_000 + strconv.parse_eight_digits_unrolled(u64(eight))
			i += 8
		}
		if i + 4 <= len(b.src) {
			four := intrinsics.unaligned_load((^u32le)(&src[i]))
			if strconv.is_made_of_four_digits_fast(u32(four)) {
				m = m * 10_000 + strconv.parse_four_digits_unrolled(u32(four))
				i += 4
			}
		}
		for {
			d := src[i] - '0'
			if d > 9 do break
			m = m * 10 + u64(d)
			i += 1
		}
		if i == start do return 0, false
		exp = start - i
		count += i - start
	}
	if src[i] | 0x20 == 'e' {
		i += 1
		minus := src[i] == '-'
		if minus || src[i] == '+' do i += 1
		start := i
		e := 0
		for {
			d := src[i] - '0'
			if d > 9 do break
			if e < 100_000 do e = e * 10 + int(d)
			i += 1
		}
		if i == start do return 0, false
		exp += -e if minus else e
	}
	if .Stop not_in classes[src[i]] do return 0, false
	if count > 19 do return long_number(b, v, at) // m is not exact

	f: f64
	if m <= 1 << 53 && exp >= -22 && exp <= 22 {
		// both are exact, so there is only one rounding
		f = f64(m) / powers[-exp] if exp < 0 else f64(m) * powers[exp]
	} else {
		bits := #force_inline strconv.fast_float_compute_float(f64, exp, m)
		if bits == 0x7ff << 52 do return 0, false
		f = transmute(f64)bits
	}
	v^ = -f if negative else f
	return i, true
}

@(rodata)
powers := [23]f64{
	1e0, 1e1, 1e2, 1e3, 1e4, 1e5, 1e6, 1e7, 1e8, 1e9, 1e10, 1e11,
	1e12, 1e13, 1e14, 1e15, 1e16, 1e17, 1e18, 1e19, 1e20, 1e21, 1e22,
}

long_number :: #force_no_inline proc(b: ^Builder, v: ^Value, at: int) -> (end: int, ok: bool) {
	p := Parser{src = b.src, i = at}
	v^ = scalar_number(&p) or_return
	return p.i, p.i == len(p.src) || .Stop in classes[p.src[p.i]]
}
