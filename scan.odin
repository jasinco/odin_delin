// Stage 1 of the fast parser: finds where the tokens start, 64 bytes at a time.
//
// The method is simdjson's (Langdale & Lemire, "Parsing Gigabytes of JSON per
// Second"), with two additions for DeLiN:
//   - A # comment and a \\ line hide everything up to the end of the line, also
//     quotes. Blocks that have one outside a string go through resolve().
//   - The source is scanned one window at a time, when the builder runs out of
//     tokens. So the token buffer has a fixed size and stays in the cache.
#+private
package delin

import "base:intrinsics"
import "core:simd"
import "core:sys/info"

_ :: info // only used on amd64

WINDOW :: 8192 // bytes of source; a multiple of 64

// The tokens are: each of {}[], the opening quote of a string, the first byte of
// every other word, and the \ that starts a line of raw text.
//
// There are none for : and , since the builder knows where to look for them. They
// are counted here: when the builder has used as many, there is none too many.
Scanner :: struct {
	src:           string,
	base:          int, // of the window: tokens are offsets from here
	pos:           int, // the next byte to scan
	cur, count:    int, // in tokens
	done, failed:  bool,
	separators:    int, // the : and , so far
	carry:         Carry,
	tokens:        ^Tokens,
}

Tokens :: [WINDOW + 64]u32

// What a block ended in.
Carry :: struct {
	in_string:     u64,  // all ones or 0
	escaped:       u64,  // 1: the next byte follows a backslash
	word:          u64,  // 1: a word
	high:          u64,  // the bytes that are not ASCII
	raw:           bool, // a comment or a \\ line
}

// Without optimization the procedures below are not inlined into the one that
// has AVX2 enabled, and LLVM can't compile them.
HAS_AVX2_SCANNER :: ODIN_ARCH == .amd64 && ODIN_OPTIMIZATION_MODE > .Minimal

when HAS_AVX2_SCANNER {
	// These need the same types as in core:simd/x86: Odin refuses a program that has
	// both declarations with different ones. The procedures of that package can't be
	// used here, since only a procedure with AVX2 enabled can inline them, and the
	// scanner is also compiled without. x86_test.odin checks this.
	@(default_calling_convention="none")
	foreign _ {
		@(link_name="llvm.x86.avx2.pshuf.b")
		pshufb256 :: proc(table, indices: simd.u8x32) -> simd.u8x32 ---
		@(link_name="llvm.x86.pclmulqdq")
		pclmulqdq :: proc(a, b: simd.i64x2, #const which: u8) -> simd.i64x2 ---
	}

	use_avx2: bool

	@(init)
	detect_avx2 :: proc "contextless" () {
		use_avx2 = info.CPU_Features{.avx2, .bmi1, .bmi2, .popcnt, .pclmulqdq} <= info.cpu_features()
	}

	@(enable_target_feature="avx2,bmi,bmi2,popcnt,pclmul")
	scan_window_avx2 :: #force_no_inline proc "contextless" (s: ^Scanner) {
		scan_window(s, true)
	}
}

scan_window_generic :: #force_no_inline proc "contextless" (s: ^Scanner) {
	scan_window(s, false)
}

// The next token and its byte; len(src) and 0 at the end, and after an error.
//
// `cur` is a local copy of s.cur, so that it can stay in a register: otherwise
// each token waits for the one before it to be stored. It has to be written back
// before a call that needs s.cur.
next :: #force_inline proc "contextless" (s: ^Scanner, cur: ^int) -> (at: int, c: u8) #no_bounds_check {
	if cur^ == s.count {
		at, c = refill(s)
		cur^ = s.cur
		return
	}
	at = s.base + int(s.tokens[cur^])
	cur^ += 1
	return at, s.src[at]
}

refill :: #force_no_inline proc "contextless" (s: ^Scanner) -> (at: int, c: u8) #no_bounds_check {
	for {
		s.cur, s.count = 0, 0
		if s.done || s.failed do return len(s.src), 0
		s.base = s.pos
		when HAS_AVX2_SCANNER {
			if use_avx2 do scan_window_avx2(s)
			else do scan_window_generic(s)
		} else {
			scan_window_generic(s)
		}
		if !s.failed && s.count > 0 do break
	}
	s.cur = 1
	at = s.base + int(s.tokens[0])
	return at, s.src[at]
}

scan_window :: #force_inline proc "contextless" (s: ^Scanner, $AVX2: bool) #no_bounds_check {
	src := raw_data(s.src)
	n := len(s.src)
	// Local, or they would be in memory: a token could overwrite them, as far as
	// the compiler knows.
	carry := s.carry
	base, pos, count := s.pos, s.pos, 0
	separators := s.separators
	stop := base + WINDOW
	bad: u64
	// A block may look at the 3 bytes before it and the one after it. The first
	// and the last block don't have those: they are copied.
	if pos == 0 && n > 64 {
		bad |= scan_copy(s, &carry, &count, &separators, 0, 0, 64, src[64], AVX2)
		pos = 64
	}
	for pos < stop && pos + 64 < n {
		bad |= scan_block(s, &carry, &count, &separators, src[pos:], pos - base, AVX2)
		pos += 64
	}
	if pos < stop && pos + 64 >= n {
		bad |= scan_copy(s, &carry, &count, &separators, pos, pos - base, n - pos, ' ', AVX2)
		pos = n
		s.done = true
		// a string or a character that goes on after the end
		bad |= carry.in_string
		if n >= 1 && src[n - 1] >= 0xc0 do bad = 1
		if n >= 2 && src[n - 2] >= 0xe0 do bad = 1
		if n >= 3 && src[n - 3] >= 0xf0 do bad = 1
	}
	s.carry = carry
	s.pos, s.count, s.separators = pos, count, separators
	s.failed = bad != 0
}

scan_copy :: #force_inline proc "contextless" (
	s: ^Scanner, carry: ^Carry, count, separators: ^int, pos, offset, size: int, after: u8, $AVX2: bool,
) -> u64 #no_bounds_check {
	buf: [80]u8 = ' '
	before := min(pos, 3)
	intrinsics.mem_copy_non_overlapping(&buf[3 - before], raw_data(s.src)[pos - before:], before + size)
	buf[3 + 64] = after
	return scan_block(s, carry, count, separators, raw_data(buf[3:]), offset, AVX2)
}

// The high bit of each byte.
mask :: #force_inline proc "contextless" (v: simd.u8x32) -> u64 {
	return u64(transmute(u32)simd.extract_msbs(v))
}

eq :: #force_inline proc "contextless" (v: simd.u8x32, c: u8) -> simd.u8x32 {
	return simd.lanes_eq(v, simd.u8x32(c))
}

// The bytes of a block that are c.
find :: #force_inline proc "contextless" (p: [^]u8, c: u8) -> u64 {
	low := intrinsics.unaligned_load((^simd.u8x32)(p))
	high := intrinsics.unaligned_load((^simd.u8x32)(p[32:]))
	return mask(eq(low, c)) | mask(eq(high, c)) << 32
}

// Returns 0 if the block is valid.
scan_block :: #force_inline proc "contextless" (
	s: ^Scanner, carry: ^Carry, total, separators: ^int, p: [^]u8, offset: int, $AVX2: bool,
) -> (bad: u64) #no_bounds_check {
	PUNCT :: simd.u8x32{10 = ':', 11 = '{', 12 = ',', 13 = '}', 26 = ':', 27 = '{', 28 = ',', 29 = '}'}
	BLANK :: simd.u8x32{
		0 = ' ', 1 ..< 9 = 0xff, 9 = '\t', 10 = '\n', 11 ..< 13 = 0xff, 13 = '\r', 14 ..< 16 = 0xff,
		16 = ' ', 17 ..< 25 = 0xff, 25 = '\t', 26 = '\n', 27 ..< 29 = 0xff, 29 = '\r', 30 ..< 32 = 0xff,
	}
	high, bit6, quotes, special, punct, blank, control: u64
	#unroll for half in 0 ..< 2 {
		v := intrinsics.unaligned_load((^simd.u8x32)(p[half * 32:]))
		shift := uint(half * 32)
		folded := simd.bit_or(v, simd.u8x32(0x20)) // [ becomes { and ] becomes }
		is_punct, is_blank: simd.u8x32
		when AVX2 {
			// The low half of a byte selects the one character it could be. This
			// also takes 0x0c and 0x1a for separators: then the count is wrong.
			is_punct = simd.lanes_eq(folded, pshufb256(PUNCT, v))
			is_blank = simd.lanes_eq(v, pshufb256(BLANK, v))
		} else {
			is_punct = simd.bit_or(
				simd.bit_or(eq(folded, '{'), eq(folded, '}')), simd.bit_or(eq(v, ':'), eq(v, ',')))
			is_blank = simd.bit_or(
				simd.bit_or(eq(v, ' '), eq(v, '\t')), simd.bit_or(eq(v, '\n'), eq(v, '\r')))
		}
		high    |= mask(v) << shift
		bit6    |= mask(simd.add(v, v)) << shift
		quotes  |= mask(eq(v, '"')) << shift
		special |= mask(simd.bit_or(eq(v, '\\'), eq(v, '#'))) << shift
		punct   |= mask(is_punct) << shift
		blank   |= mask(is_blank) << shift
		control |= mask(simd.lanes_eq(simd.min(v, simd.u8x32(0x1f)), v)) << shift
	}

	if high | carry.high != 0 do bad |= check_utf8(p, AVX2)
	carry.high = high

	backslashes: u64
	escaped := carry.escaped
	if special == 0 {
		carry.escaped = 0
	} else {
		// a byte is escaped after an odd number of backslashes
		ODD :: 0xaaaa_aaaa_aaaa_aaaa
		backslashes = find(p, '\\')
		escape := backslashes &~ escaped
		ends := ((escape << 1 | ODD) - escape) ~ ODD
		escaped = ends ~ (backslashes | carry.escaped)
		carry.escaped = (ends & backslashes) >> 63
	}
	quotes &~= escaped

	// from each opening quote up to its closing one
	strings := prefix_xor(quotes, AVX2) ~ carry.in_string
	raw, starts: u64
	if carry.raw || special &~ strings != 0 {
		newlines := find(p, '\n')
		strings, raw, starts, carry.in_string, carry.raw = resolve(
			quotes, special, backslashes, newlines, carry.in_string != 0, carry.raw)
		quotes &~= raw
		// \r is fine only as a part of \r\n
		returns := find(p, '\r') & (newlines >> 1 | u64(p[64] == '\n') << 63)
		bad |= raw & (control &~ (find(p, '\t') | returns) | find(p, 0x7f))
	} else {
		carry.in_string = u64(i64(strings) >> 63)
	}
	bad |= control & strings

	hidden := strings | raw
	words := ~(punct | blank | quotes | hidden)
	word_starts := words &~ (words << 1 | carry.word)
	carry.word = words >> 63

	punct &~= hidden
	separators^ += int(intrinsics.count_ones(punct &~ bit6)) // not the brackets
	tokens := punct & bit6 | quotes & strings | word_starts | starts
	count := int(intrinsics.count_ones(tokens))
	out := raw_data(s.tokens[total^:])
	total^ += count
	first := u32(offset)
	// More than needed, but with few branches.
	#unroll for i in 0 ..< 4 {
		out[i] = first + u32(intrinsics.count_trailing_zeros(tokens))
		tokens &= tokens - 1
	}
	if count > 4 {
		#unroll for i in 4 ..< 8 {
			out[i] = first + u32(intrinsics.count_trailing_zeros(tokens))
			tokens &= tokens - 1
		}
		for i := 8; i < count; i += 1 {
			out[i] = first + u32(intrinsics.count_trailing_zeros(tokens))
			tokens &= tokens - 1
		}
	}
	return
}

// Bit i of the result is the xor of the bits 0 to i.
prefix_xor :: #force_inline proc "contextless" (x: u64, $AVX2: bool) -> u64 {
	when AVX2 {
		return u64(simd.extract(pclmulqdq({i64(x), 0}, {-1, 0}, 0), 0))
	} else {
		x := x
		x ~= x << 1
		x ~= x << 2
		x ~= x << 4
		x ~= x << 8
		x ~= x << 16
		x ~= x << 32
		return x
	}
}

// What is a string and what is raw, for a block with a comment or a \\ line:
// goes from one quote, #, \ or line break to the next. `special` is # and \.
resolve :: proc "contextless" (
	quotes, special, backslashes, newlines: u64, starts_in_string, starts_in_raw: bool,
) -> (strings, raw, starts: u64, ends_in_string: u64, ends_in_raw: bool) {
	from :: #force_inline proc "contextless" (bits: u64, i: uint) -> u64 {
		return bits & (max(u64) << i)
	}
	i: uint
	in_string, in_raw := starts_in_string, starts_in_raw
	for {
		if in_raw {
			end := from(newlines, i)
			if end == 0 {
				raw |= max(u64) << i
				ends_in_raw = true
				return
			}
			lowest := end & -end
			raw |= (lowest - 1) & (max(u64) << i)
			i = uint(intrinsics.count_trailing_zeros(end))
			in_raw = false
		} else if in_string {
			end := from(quotes, i)
			if end == 0 {
				strings |= max(u64) << i
				ends_in_string = max(u64)
				return
			}
			lowest := end & -end
			strings |= (lowest - 1) & (max(u64) << i)
			i = uint(intrinsics.count_trailing_zeros(end)) + 1
			in_string = false
		} else {
			event := from(quotes | special, i)
			if event == 0 do return
			i = uint(intrinsics.count_trailing_zeros(event))
			bit := u64(1) << i
			if quotes & bit != 0 {
				in_string = true
				strings |= bit
				i += 1
			} else {
				in_raw = true
				starts |= backslashes & bit
			}
		}
	}
}

// Keiser & Lemire, "Validating UTF-8 In Less Than One Instruction Per Byte".
// Three lookups with a byte and the one before it leave a bit for each error.
check_utf8 :: #force_inline proc "contextless" (p: [^]u8, $AVX2: bool) -> u64 #no_bounds_check {
	TOO_SHORT      :: 1 << 0
	TOO_LONG       :: 1 << 1
	OVERLONG_3     :: 1 << 2
	TOO_LARGE      :: 1 << 3
	SURROGATE      :: 1 << 4
	OVERLONG_2     :: 1 << 5
	TOO_LARGE_1000 :: 1 << 6
	OVERLONG_4     :: 1 << 6
	TWO_CONTS      :: 1 << 7
	CARRY          :: TOO_SHORT | TOO_LONG | TWO_CONTS
	LARGE          :: CARRY | TOO_LARGE | TOO_LARGE_1000

	// each table twice: a shuffle works on 16 bytes at a time
	FIRST_HIGH :: simd.u8x32{
		0 ..< 8 = TOO_LONG, 8 ..< 12 = TWO_CONTS,
		12 = TOO_SHORT | OVERLONG_2, 13 = TOO_SHORT, 14 = TOO_SHORT | OVERLONG_3 | SURROGATE,
		15 = TOO_SHORT | TOO_LARGE | TOO_LARGE_1000 | OVERLONG_4,
		16 ..< 24 = TOO_LONG, 24 ..< 28 = TWO_CONTS,
		28 = TOO_SHORT | OVERLONG_2, 29 = TOO_SHORT, 30 = TOO_SHORT | OVERLONG_3 | SURROGATE,
		31 = TOO_SHORT | TOO_LARGE | TOO_LARGE_1000 | OVERLONG_4,
	}
	FIRST_LOW :: simd.u8x32{
		0 = CARRY | OVERLONG_3 | OVERLONG_2 | OVERLONG_4, 1 = CARRY | OVERLONG_2, 2 ..< 4 = CARRY,
		4 = CARRY | TOO_LARGE, 5 ..< 13 = LARGE, 13 = LARGE | SURROGATE, 14 ..< 16 = LARGE,
		16 = CARRY | OVERLONG_3 | OVERLONG_2 | OVERLONG_4, 17 = CARRY | OVERLONG_2, 18 ..< 20 = CARRY,
		20 = CARRY | TOO_LARGE, 21 ..< 29 = LARGE, 29 = LARGE | SURROGATE, 30 ..< 32 = LARGE,
	}
	CONT :: TOO_LONG | OVERLONG_2 | TWO_CONTS
	SECOND_HIGH :: simd.u8x32{
		0 ..< 8 = TOO_SHORT, 8 = CONT | OVERLONG_3 | TOO_LARGE_1000 | OVERLONG_4,
		9 = CONT | OVERLONG_3 | TOO_LARGE, 10 ..< 12 = CONT | SURROGATE | TOO_LARGE, 12 ..< 16 = TOO_SHORT,
		16 ..< 24 = TOO_SHORT, 24 = CONT | OVERLONG_3 | TOO_LARGE_1000 | OVERLONG_4,
		25 = CONT | OVERLONG_3 | TOO_LARGE, 26 ..< 28 = CONT | SURROGATE | TOO_LARGE, 28 ..< 32 = TOO_SHORT,
	}
	lookup :: #force_inline proc "contextless" (table, indices: simd.u8x32, $AVX2: bool) -> simd.u8x32 {
		when AVX2 do return pshufb256(table, indices)
		else do return simd.runtime_swizzle(table, indices)
	}
	error: simd.u8x32
	#unroll for half in 0 ..< 2 {
		q := p[half * 32:]
		v := intrinsics.unaligned_load((^simd.u8x32)(q))
		prev1 := intrinsics.unaligned_load((^simd.u8x32)(([^]u8)(uintptr(q) - 1)))
		prev2 := intrinsics.unaligned_load((^simd.u8x32)(([^]u8)(uintptr(q) - 2)))
		prev3 := intrinsics.unaligned_load((^simd.u8x32)(([^]u8)(uintptr(q) - 3)))
		four := simd.u8x32(4)
		special := lookup(FIRST_HIGH, simd.shr(prev1, four), AVX2)
		special = simd.bit_and(special, lookup(FIRST_LOW, simd.bit_and(prev1, simd.u8x32(0x0f)), AVX2))
		special = simd.bit_and(special, lookup(SECOND_HIGH, simd.shr(v, four), AVX2))
		// the third and fourth bytes of a character must be continuations
		third := simd.saturating_sub(prev2, simd.u8x32(0xe0 - 0x80))
		fourth := simd.saturating_sub(prev3, simd.u8x32(0xf0 - 0x80))
		must := simd.bit_and(simd.bit_or(third, fourth), simd.u8x32(0x80))
		error = simd.bit_or(error, simd.bit_xor(must, special))
	}
	return u64(simd.reduce_or(error))
}
