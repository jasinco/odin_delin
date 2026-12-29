// Memory for the tree, and the check for keys that are set twice.
#+private
package delin

import "base:intrinsics"
import "base:runtime"
import "core:mem"

// Hands out pieces of big blocks: one call to the user's allocator for many
// objects. All pieces are aligned to 16 bytes.
Memory :: struct {
	backing:   mem.Allocator,
	block:     ^Block, // the newest
	free:      []u8,
	exhausted: bool, // an allocator had no memory left
}

Block :: struct #align(16) {
	backing:  mem.Allocator,
	previous: ^Block,
	size:     int, // with this header
}

memory_alloc :: #force_inline proc(m: ^Memory, wanted: int) -> (p: [^]u8, ok: bool) #no_bounds_check {
	size := (wanted + 15) &~ 15
	if size > len(m.free) do memory_grow(m, size) or_return
	p = raw_data(m.free)
	m.free = m.free[size:]
	return p, true
}

memory_grow :: #force_no_inline proc(m: ^Memory, size: int) -> bool {
	next := 1024 if m.block == nil else min(m.block.size * 2, 1 << 20)
	next = max(next, size + size_of(Block))
	bytes, err := mem.alloc_bytes_non_zeroed(next, 16, m.backing)
	if err == .Mode_Not_Implemented do bytes, err = mem.alloc_bytes(next, 16, m.backing)
	if err != nil && next > size + size_of(Block) {
		// not much is left: ask only for what is needed
		next = size + size_of(Block)
		bytes, err = mem.alloc_bytes_non_zeroed(next, 16, m.backing)
	}
	if err != nil || len(bytes) < next {
		m.exhausted = true
		return false
	}
	block := (^Block)(raw_data(bytes))
	block^ = {m.backing, m.block, next}
	m.block = block
	m.free = bytes[size_of(Block):]
	return true
}

// Returns the unused end of the piece that was handed out last.
memory_give_back :: proc(m: ^Memory, tail: [^]u8) {
	start := mem.align_forward_uintptr(uintptr(tail), 16)
	end := uintptr(raw_data(m.free)) + uintptr(len(m.free))
	m.free = ([^]u8)(start)[:end - start]
}

memory_destroy :: proc(m: ^Memory) {
	for block := m.block; block != nil; {
		previous := block.previous
		mem.free_with_size(block, block.size, m.backing)
		block = previous
	}
	m^ = {backing = m.backing}
}

// For the entries of objects, so that append() works on them: they are inside
// a block, which the user's allocator can't resize.
memory_allocator :: #force_inline proc(m: ^Memory) -> mem.Allocator {
	return {entries_allocator_proc, m.block}
}

entries_allocator_proc :: proc(
	data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old: rawptr, old_size: int, loc := #caller_location,
) -> ([]byte, mem.Allocator_Error) {
	backing := (^Block)(data).backing
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed:
		return backing.procedure(backing.data, mode, size, alignment, nil, 0, loc)
	case .Resize, .Resize_Non_Zeroed:
		if size <= old_size do return ([^]u8)(old)[:size], nil
		bytes, err := backing.procedure(backing.data, .Alloc, size, alignment, nil, 0, loc)
		if err != nil do return nil, err
		copy(bytes, ([^]u8)(old)[:old_size])
		return bytes, nil
	case .Free:
		return nil, nil // with the rest of the tree
	}
	return nil, .Mode_Not_Implemented
}

// ---------------------------------------------------------------------------

// A Bloom filter for the keys of one object. Most keys are new, and for those
// this is usually the only work.
Filter :: [8]u64

// Adds the key and returns whether it may have been there before. The key is
// usually in the source: then there are bytes around it that can be loaded.
filter_add :: #force_inline proc(f: ^Filter, key: string, src: string) -> (maybe: bool) #no_bounds_check {
	load :: #force_inline proc(p: uintptr) -> u64 {
		return u64(intrinsics.unaligned_load((^u64le)(p)))
	}
	p, n := uintptr(raw_data(key)), len(key)
	start := uintptr(raw_data(src))
	first, last: u64
	if n >= 8 {
		first, last = load(p), load(p + uintptr(n) - 8)
	} else if p >= start && p + 8 <= start + uintptr(len(src)) {
		first = load(p) & (1 << uint(n * 8) - 1)
	} else {
		for i in 0 ..< n do first |= u64(key[i]) << uint(i * 8)
	}
	h := (first ~ (last << 32 | last >> 32) ~ u64(n) << 24) * 0x9e37_79b9_7f4a_7c15
	word := &f[h >> 61]
	bit := u64(1) << (h >> 55 & 63)
	maybe = word^ & bit != 0
	word^ |= bit
	return
}

fold :: #force_inline proc "contextless" (a, b: u64) -> u64 {
	product := u128(a) * u128(b)
	return u64(product) ~ u64(product >> 64)
}

// Finds the entries of all objects that have more than LINEAR of them, so that
// a file takes linear time. Smaller objects are searched from start to end.
Index :: struct {
	slots: []Slot, // a power of two of them
	count: int,
	seed:  u64,
	exhausted: bool, // there was no memory for more slots
}

Slot :: struct {
	object: ^Object, // nil: a free slot
	hash:   u64,
	entry:  int,
}

LINEAR :: 64

index_find :: proc(x: ^Index, o: ^Object, entries: []Entry, key: string) -> int {
	if len(entries) <= LINEAR {
		#no_bounds_check for i in 0 ..< len(entries) do if entries[i].key == key do return i
		return -1
	}
	hash := index_hash(x, o, key)
	for i := int(hash) & (len(x.slots) - 1); x.slots[i].object != nil; i = (i + 1) & (len(x.slots) - 1) {
		s := x.slots[i]
		if s.hash == hash && s.object == o && entries[s.entry].key == key do return s.entry
	}
	return -1
}

// To be called after each new entry, which is the last one.
index_added :: #force_inline proc(x: ^Index, o: ^Object, entries: []Entry) -> bool {
	if len(entries) <= LINEAR do return true
	return index_insert(x, o, entries)
}

index_insert :: #force_no_inline proc(x: ^Index, o: ^Object, entries: []Entry) -> bool {
	first := 0 if len(entries) == LINEAR + 1 else len(entries) - 1
	for i in first ..< len(entries) {
		if x.count * 2 >= len(x.slots) {
			if x.seed == 0 do x.seed = u64(intrinsics.read_cycle_counter()) | 1
			old := x.slots
			slots, err := make([]Slot, max(256, len(old) * 2), runtime.heap_allocator())
			if err != nil {
				x.exhausted = true
				return false
			}
			x.slots = slots
			for s in old do if s.object != nil do index_put(x, s)
			delete(old, runtime.heap_allocator())
		}
		index_put(x, {o, index_hash(x, o, entries[i].key), i})
		x.count += 1
	}
	return true
}

index_put :: proc(x: ^Index, s: Slot) {
	i := int(s.hash) & (len(x.slots) - 1)
	for x.slots[i].object != nil do i = (i + 1) & (len(x.slots) - 1)
	x.slots[i] = s
}

index_hash :: proc(x: ^Index, o: ^Object, key: string) -> u64 {
	h := x.seed ~ u64(uintptr(o))
	p, n := raw_data(key), len(key)
	i := 0
	for ; i + 8 <= n; i += 8 {
		h = fold(h ~ intrinsics.unaligned_load((^u64)(&p[i])), 0x9e37_79b9_7f4a_7c15)
	}
	rest: u64
	for ; i < n; i += 1 do rest = rest << 8 | u64(p[i])
	h = fold(h ~ rest, 0xe703_7ed1_a0b4_28db)
	return fold(h ~ u64(n), 0x9e37_79b9_7f4a_7c15 ~ x.seed)
}

index_destroy :: proc(x: ^Index) {
	delete(x.slots, runtime.heap_allocator())
	x^ = {exhausted = x.exhausted}
}
