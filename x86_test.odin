#+build amd64
#+build !freestanding
package delin

@(require) import "core:math/rand"
@(require) import "core:simd"
@(require) import "core:simd/x86"
import "core:testing"

// The intrinsics of the scanner next to those of core:simd/x86. This doesn't even
// compile when the two are declared with different types.
@(test)
same_intrinsics :: proc(t: ^testing.T) {
	when HAS_AVX2_SCANNER {
		@(enable_target_feature="avx2,pclmul")
		compare :: proc(x: u64, table, indices: simd.u8x32) -> (xor, shuffle: bool) {
			product := x86._mm_clmulepi64_si128({i64(x), 0}, {-1, 0}, 0)
			xor = u64(simd.extract(product, 0)) == prefix_xor(x, true) && prefix_xor(x, true) == prefix_xor(x, false)
			theirs := x86._mm256_shuffle_epi8(transmute(x86.__m256i)table, transmute(x86.__m256i)indices)
			shuffle = transmute([32]u8)theirs == transmute([32]u8)pshufb256(table, indices)
			return
		}
		if !use_avx2 do return
		for _ in 0 ..< 1000 {
			table, indices: [32]u8
			for i in 0 ..< 32 do table[i], indices[i] = u8(rand.uint32()), u8(rand.uint32())
			xor, shuffle := compare(rand.uint64(), transmute(simd.u8x32)table, transmute(simd.u8x32)indices)
			testing.expect(t, xor)
			testing.expect(t, shuffle)
		}
	}
}
