// Makes the compiler's AVX2 intrinsics visible to Swift. The shuffles are wrapped because
// Swift cannot import intrinsics that are macros. No other C code is involved.
#include <immintrin.h>

/// The even 32-bit lanes of x and y, or the odd ones, within each 128-bit half.
static inline __m256i even_lanes(__m256i x, __m256i y) {
    return _mm256_castps_si256(_mm256_shuffle_ps(_mm256_castsi256_ps(x), _mm256_castsi256_ps(y), 0x88));
}
static inline __m256i odd_lanes(__m256i x, __m256i y) {
    return _mm256_castps_si256(_mm256_shuffle_ps(_mm256_castsi256_ps(x), _mm256_castsi256_ps(y), 0xdd));
}
/// The low 128-bit halves of x and y.
static inline __m256i low_halves(__m256i x, __m256i y) { return _mm256_permute2x128_si256(x, y, 0x20); }
