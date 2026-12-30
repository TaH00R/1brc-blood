// C port of blood/main.blood: same blocks, tables, hash, seed search, eight-lane loop and row
// validation. See that file for why each step works. Memory accesses are not bounds-checked.
// BLOOD_THREADS sets the worker count, as for the Blood program.
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <immintrin.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>

typedef uint8_t u8; typedef uint32_t u32; typedef uint64_t u64; typedef int32_t i32; typedef int64_t i64;
#define INLINE static inline __attribute__((always_inline))
#define NOINLINE static __attribute__((noinline))

enum { SPAN = 1 << 21, CORE = SPAN - 4096, VIEW = SPAN + 4096, SLOTS = 1 << 15, SLOT_MASK = SLOTS - 1,
       HASH_SHIFT = 32 - 15, SHORT_ROW = 38, NAME_MAX_ = 100, ROW_MAX = 107, STOP = SPAN,
       RESEED_TRIES = 200, BIAS = 1000, DRAIN_BLOCKS = 2 };
#define FIRST_SEED 0x9e3779b1u
#define COUNT_ONE (1u << 31)

static const u8 KEEP[72] = { [0 ... 32] = 0xff };

typedef struct { _Alignas(64) __m256i key; u64 packed; i64 sum; u64 count; u32 min, max; } Slot;
typedef struct { i64 sum; u64 count; i32 min, max; } Agg;
typedef struct { u64 hash, at, len; Agg agg; } Name;
// Names of any length, used for long names and for the final merge.
typedef struct { u32 *index; u64 slots; Name *rows; u64 len, cap; u8 *names; u64 used, room; } NameTable;
typedef struct { Slot *slots; u32 *used; u64 n; NameTable names; u32 seed; u64 displaced, reseeded_at; bool bad; } Table;
typedef struct { int fd; u64 len, blocks; atomic_ullong *next; Table table; int err; pthread_t thread; } Job;

static void *need(void *p) { if (!p) { fputs("out of memory\n", stderr); exit(2); } return p; }
INLINE u64 load64(const u8 *p) { u64 w; memcpy(&w, p, 8); return w; }
INLINE __m256i load32(const u8 *p) { return _mm256_loadu_si256((const __m256i *)p); }
INLINE u32 first(__m256i v, char c) { return _tzcnt_u32(_mm256_movemask_epi8(_mm256_cmpeq_epi8(v, _mm256_set1_epi8(c)))); }
INLINE __m256i name_key(__m256i raw, u32 len) { return _mm256_and_si256(raw, load32(KEEP + 32 - len)); }
INLINE bool same(__m256i a, __m256i b) { return _mm256_movemask_epi8(_mm256_cmpeq_epi8(a, b)) == -1; }

static Slot free_slot(void) { return (Slot){ .key = _mm256_set1_epi8(';'), .min = UINT32_MAX }; }

INLINE i64 parse_value(u64 w, u64 *skip) {
    u64 dot = _tzcnt_u64(~w & 0x10101000);
    i64 sign = (i64)(~w << 59) >> 63;
    u64 digits = ((w & ~((u64)sign & 0xff)) << ((28 - dot) & 63)) & 0x0f000f0f00;
    i64 abs = (digits * 0x640a0001 >> 32) & 0x3ff;
    *skip = (dot >> 3) + 3;
    return (abs ^ sign) - sign;
}

static bool value_ok(u64 w) {
    u64 u = (w & 0xff) == '-' ? w >> 8 : w;
    u64 x = ((u & 0x1000) ? u : (u << 8 | 0x30)) ^ 0x0a302e3030;
    return ((x & 0xfff0fff0f0) | (((x & 0x0f000f0f) + 0x06000606) & 0x10001010)) == 0;
}

INLINE u64 hash_name(__m256i key, u32 seed) {
    u64 word = (u64)_mm256_extract_epi64(key, 0) ^ (u64)_mm256_extract_epi64(key, 1);
    return ((u32)word ^ (u32)(word >> 32) << 3) * seed >> HASH_SHIFT;
}

INLINE void bump(Slot *s, u32 v) {
    s->packed += v;
    if (v < s->min) s->min = v;
    if (v > s->max) s->max = v;
}

static u64 find_slot(Table *t, __m256i key, u64 home) {
    __m256i vacant = _mm256_set1_epi8(';');
    for (u64 i = home;; i = (i + 1) & SLOT_MASK) {
        if (same(t->slots[i].key, key)) return i;
        if (same(t->slots[i].key, vacant)) {
            if (t->n + 1 >= SLOTS) abort();
            t->slots[i].key = key;
            t->used[t->n++] = i;
            t->displaced += i != home;
            return i;
        }
    }
}

static void add_name(NameTable *t, const u8 *name, u64 len, Agg a) {
    if (!t->index) { t->slots = SLOTS; t->index = need(calloc(SLOTS, 4)); }
    u64 hash = len, w = 0;
    for (; w + 8 <= len; w += 8) { hash = (hash ^ load64(name + w)) * 0x9e3779b97f4a7c15; hash ^= hash >> 32; }
    if (w < len) { u64 tail = 0; if (len >= 8) tail = load64(name + len - 8); else memcpy(&tail, name, len); hash = (hash ^ tail) * 0x9e3779b97f4a7c15; hash ^= hash >> 32; }
    u64 i = hash & SLOT_MASK;
    for (u32 n; (n = t->index[i]); i = (i + 1) & SLOT_MASK) {
        Name *r = &t->rows[n - 1];
        if (r->hash == hash && r->len == len && !memcmp(t->names + r->at, name, len)) {
            r->agg.sum += a.sum; r->agg.count += a.count;
            if (a.min < r->agg.min) r->agg.min = a.min;
            if (a.max > r->agg.max) r->agg.max = a.max;
            return;
        }
    }
    if (t->len + 1 >= SLOTS) abort();
    if (t->len == t->cap) { t->cap = t->cap ? t->cap * 2 : 1024; t->rows = need(realloc(t->rows, t->cap * sizeof(Name))); }
    if (t->used + len > t->room) { t->room = (t->room + len) * 2 + 16384; t->names = need(realloc(t->names, t->room)); }
    t->rows[t->len++] = (Name){ hash, t->used, len, a };
    memcpy(t->names + t->used, name, len);
    t->used += len;
    t->index[i] = t->len;
}

static u64 step(const u8 *data, u64 at, Table *t) {
    __m256i raw = load32(data + at);
    u32 len = first(raw, ';');
    u64 skip;
    if (len < 32) {
        u64 w = load64(data + at + len + 1);
        if (!len || first(raw, '\n') < len || !value_ok(w)) { t->bad = true; return STOP; }
        __m256i key = name_key(raw, len);
        i64 value = parse_value(w, &skip);
        bump(&t->slots[find_slot(t, key, hash_name(key, t->seed))], (u32)(value + BIAS) | COUNT_ONE);
        return at + len + 1 + skip;
    }
    u64 semi = at + 32;
    u32 tail = first(load32(data + semi), ';');
    while (tail == 32 && semi - at <= NAME_MAX_) { semi += 32; tail = first(load32(data + semi), ';'); }
    semi += tail;
    if (semi - at > NAME_MAX_ || memchr(data + at, '\n', semi - at) || !value_ok(load64(data + semi + 1))) { t->bad = true; return STOP; }
    i32 v = parse_value(load64(data + semi + 1), &skip);
    add_name(&t->names, data + at, semi - at, (Agg){ v, 1, v, v });
    return semi + 1 + skip;
}

static void drain(Table *t) {
    for (u64 n = 0; n < t->n; n++) {
        Slot *s = &t->slots[t->used[n]];
        u64 count = s->packed >> 31;
        s->count += count;
        s->sum += (i64)(s->packed & (COUNT_ONE - 1)) - (i64)count * BIAS;
        s->packed = 0;
    }
}

static void reseed(Table *t) {
    if (!t->displaced || t->n < t->reseeded_at * 2) return;
    u64 count = t->reseeded_at = t->n;
    drain(t);
    Slot *rows = need(aligned_alloc(64, count * sizeof(Slot)));
    for (u64 n = 0; n < count; n++) { rows[n] = t->slots[t->used[n]]; t->slots[t->used[n]] = free_slot(); }
    u32 *owner = need(calloc(SLOTS, 4)), best = t->seed, seed = FIRST_SEED;
    u64 fewest = UINT64_MAX;
    for (u32 round = 1; round <= RESEED_TRIES; round++) {
        u64 clashes = 0;
        for (u64 n = 0; n < count; n++) { u64 i = hash_name(rows[n].key, seed); clashes += owner[i] == round; owner[i] = round; }
        if (clashes < fewest) { fewest = clashes; best = seed; }
        if (!fewest || (round >= 8 && fewest > 16)) break;
        seed = seed * 0x915f77f5 + 2;
    }
    t->seed = best; t->n = 0; t->displaced = 0;
    for (u64 n = 0; n < count; n++) t->slots[find_slot(t, rows[n].key, hash_name(rows[n].key, best))] = rows[n];
    free(owner); free(rows);
}

NOINLINE bool lookup_group(const u8 *data, const u32 *at, u32 seed, const Slot *slots, u32 *out) {
    __m256i vacant = _mm256_set1_epi8(';');
    for (int c = 0; c < 8; c++) {
        __m256i raw = load32(data + at[c]);
        u32 len = first(raw, ';');
        if (len == 32) return false;
        __m256i key = name_key(raw, len);
        u64 i = hash_name(key, seed);
        while (!same(slots[i].key, key)) {
            if (same(slots[i].key, vacant)) return false;
            i = (i + 1) & SLOT_MASK;
        }
        out[c] = i;
    }
    return true;
}

#define LO128(v) _mm256_castsi256_si128(v)
#define PAIR(f, a, b, c, d) _mm256_inserti128_si256(_mm256_castsi128_si256(f(a, b)), f(c, d), 1)
#define EVEN(x, y) _mm256_castps_si256(_mm256_shuffle_ps(_mm256_castsi256_ps(x), _mm256_castsi256_ps(y), 0x88))
#define ODD(x, y) _mm256_castps_si256(_mm256_shuffle_ps(_mm256_castsi256_ps(x), _mm256_castsi256_ps(y), 0xdd))
#define SET(x) _mm256_set1_epi32((int)(x))
#define SEL(m, a, b) _mm256_blendv_epi8(b, a, m)
#define OR _mm256_or_si256
#define AND _mm256_and_si256
#define XOR _mm256_xor_si256
#define ADD _mm256_add_epi32
#define SHR _mm256_srli_epi32
#define SHL _mm256_slli_epi32
#define EACH for (int c = 0; c < 8; c++)

typedef enum { DONE, UNKNOWN, MALFORMED } ScanEnd;

NOINLINE ScanEnd scan_known(const u8 *data, u32 *pos, u32 rounds, u32 seed, Slot *slots) {
    __m256i zero = _mm256_setzero_si256(), byte = SET(0xff), wrong = zero;
    u32 p[8], n[8], i[8];
    _Alignas(32) u32 value[8], skip[8];
    ScanEnd end = DONE;
    EACH p[c] = pos[c];
    for (; rounds; rounds--) {
        __m256i k[8];
        EACH { __m256i raw = load32(data + p[c]); n[c] = first(raw, ';'); k[c] = name_key(raw, n[c]); }
#define L(j) LO128(k[j])
        __m256i x0 = PAIR(_mm_unpacklo_epi64, L(0), L(1), L(4), L(5)), y0 = PAIR(_mm_unpacklo_epi64, L(2), L(3), L(6), L(7));
        __m256i x1 = PAIR(_mm_unpackhi_epi64, L(0), L(1), L(4), L(5)), y1 = PAIR(_mm_unpackhi_epi64, L(2), L(3), L(6), L(7));
        __m256i mixed = XOR(XOR(EVEN(x0, y0), EVEN(x1, y1)), SHL(XOR(ODD(x0, y0), ODD(x1, y1)), 3));
        __m256i homes = SHR(_mm256_mullo_epi32(mixed, SET(seed)), HASH_SHIFT);
        __m128i h0 = LO128(homes), h1 = _mm256_extracti128_si256(homes, 1);
        i[0] = _mm_cvtsi128_si32(h0); i[1] = _mm_extract_epi32(h0, 1); i[2] = _mm_extract_epi32(h0, 2); i[3] = _mm_extract_epi32(h0, 3);
        i[4] = _mm_cvtsi128_si32(h1); i[5] = _mm_extract_epi32(h1, 1); i[6] = _mm_extract_epi32(h1, 2); i[7] = _mm_extract_epi32(h1, 3);
        __m256i all = _mm256_cmpeq_epi8(slots[i[0]].key, k[0]);
        for (int c = 1; c < 8; c++) all = AND(all, _mm256_cmpeq_epi8(slots[i[c]].key, k[c]));
        if (__builtin_expect(_mm256_movemask_epi8(all) != -1, 0)) {
            u32 at[8], found[8];
            EACH at[c] = p[c];
            if (!lookup_group(data, at, seed, slots, found)) { end = UNKNOWN; break; }
            EACH i[c] = found[c];
        }
#define W(j) _mm_loadl_epi64((const __m128i *)(data + p[j] + n[j]))
        __m256i x = PAIR(_mm_unpacklo_epi64, W(0), W(1), W(4), W(5)), y = PAIR(_mm_unpacklo_epi64, W(2), W(3), W(6), W(7));
        __m256i a = EVEN(x, y), b = ODD(x, y);
        __m256i neg = _mm256_cmpeq_epi32(AND(SHR(a, 8), byte), SET('-'));
        __m256i text = SEL(neg, OR(SHR(a, 16), SHL(b, 16)), OR(SHR(a, 8), SHL(b, 24)));
        __m256i brief = _mm256_cmpeq_epi32(AND(text, SET(0x1000)), zero);
        __m256i v = XOR(SEL(brief, OR(SHL(text, 8), SET(0x30)), text), SET(0x302e3030));
        __m256i digits = AND(v, SET(0x0f000f0f));
        __m256i line = SEL(brief, SHR(text, 24), SEL(neg, SHR(b, 16), SHR(b, 8)));
        wrong = OR(OR(wrong, AND(v, SET(0xf0fff0f0))), OR(AND(ADD(digits, SET(0x06000606)), SET(0x10001010)), AND(XOR(line, SET('\n')), byte)));
        // tens * 100 + ones * 10 (digits below 2^16, so 16-bit multiplies are exact) + tenths
        __m256i abs = ADD(ADD(_mm256_madd_epi16(AND(digits, byte), SET(100)), _mm256_madd_epi16(AND(SHR(digits, 8), byte), SET(10))), SHR(digits, 24));
        __m256i bias = SET(BIAS | COUNT_ONE);
        _mm256_store_si256((__m256i *)value, SEL(neg, _mm256_sub_epi32(bias, abs), ADD(bias, abs)));
        _mm256_store_si256((__m256i *)skip, _mm256_sub_epi32(ADD(SET(6), brief), neg));
        // Keep the compiler from turning the loads below back into lane extracts.
        __asm__("" : "+m"(value), "+m"(skip));
        EACH p[c] += n[c] + skip[c];
        EACH bump(&slots[i[c]], value[c]);
    }
    EACH pos[c] = p[c];
    return _mm256_testz_si256(wrong, wrong) ? end : MALFORMED;
}

static u64 next_row(const u8 *data, u64 at, u64 end) {
    const u8 *nl = at < end ? memchr(data + at, '\n', end - at) : NULL;
    return nl ? (u64)(nl - data) + 1 : end;
}

static void scan(const u8 *data, u64 start, u64 end, Table *t) {
    u32 pos[8], stop[8];
    u64 at = start;
    EACH {
        pos[c] = at;
        if (c == 7) at = end;
        else { u64 cut = next_row(data, start + (end - start) * (c + 1) / 8, end); if (cut > at) at = cut; }
        stop[c] = at;
    }
    for (;;) {
        u32 least = UINT32_MAX;
        EACH { u32 left = pos[c] < stop[c] ? stop[c] - pos[c] : 0; if (left < least) least = left; }
        if (least < SHORT_ROW) break;
        ScanEnd r = scan_known(data, pos, least / SHORT_ROW, t->seed, t->slots);
        if (r == MALFORMED) { t->bad = true; return; }
        if (r == UNKNOWN) EACH for (int k = 0; k < 8 && pos[c] < stop[c]; k++) pos[c] = step(data, pos[c], t);
    }
    EACH while (pos[c] < stop[c]) pos[c] = step(data, pos[c], t);
}

static void scan_block(const u8 *data, u64 have, bool is_first, bool last, Table *t) {
    u64 start = is_first ? 0 : next_row(data, 0, have), end = last ? have : next_row(data, CORE, have);
    if (start > ROW_MAX || (!last && end > CORE + ROW_MAX)) { t->bad = true; return; }
    if (start < end) scan(data, start, end, t);
    if (!t->bad) reseed(t);
}

static void *work(void *arg) {
    Job *job = arg;
    Table *t = &job->table;
    t->slots = need(aligned_alloc(1 << 21, SLOTS * sizeof(Slot)));
    t->used = need(malloc(SLOTS * 4));
    t->seed = FIRST_SEED;
    for (u64 i = 0; i < SLOTS; i++) t->slots[i] = free_slot();
    for (u64 b, done = 0; !t->bad && (b = atomic_fetch_add_explicit(job->next, 1, memory_order_relaxed)) < job->blocks;) {
        u64 from = b * CORE, rest = job->len - from;
        bool last = b + 1 == job->blocks;
        if (rest >= VIEW) {
            u8 *map = mmap(NULL, VIEW, PROT_READ, MAP_PRIVATE, job->fd, from);
            if (map == MAP_FAILED) { job->err = errno; break; }
            scan_block(map, VIEW, b == 0, last, t);
            munmap(map, VIEW);
        } else {
            u8 *tail = need(malloc(VIEW));
            u64 got = 0;
            while (got < rest) {
                ssize_t r = pread(job->fd, tail + got, rest - got, from + got);
                if (r <= 0) { if (r < 0 && errno == EINTR) continue; job->err = r ? errno : EIO; break; }
                got += r;
            }
            if (job->err) { free(tail); break; }
            memset(tail + rest, '\n', VIEW - rest);
            scan_block(tail, rest, b == 0, last, t);
            free(tail);
        }
        if (++done % DRAIN_BLOCKS == 0) drain(t);
    }
    drain(t);
    return NULL;
}

static const u8 *sort_names;
static int by_name(const void *a, const void *b) {
    const Name *x = a, *y = b;
    int r = memcmp(sort_names + x->at, sort_names + y->at, x->len < y->len ? x->len : y->len);
    return r ? r : (x->len > y->len) - (x->len < y->len);
}

static char *put(char *o, i64 v) {
    if (v < 0) { *o++ = '-'; v = -v; }
    if (v >= 1000) *o++ = '0' + v / 1000;
    if (v >= 100) *o++ = '0' + v / 100 % 10;
    *o++ = '0' + v / 10 % 10; *o++ = '.'; *o++ = '0' + v % 10;
    return o;
}

static i64 mean(i64 sum, u64 count) {
    i64 c = count, n = sum * 2 + c, q = n / (c * 2);
    return n % (c * 2) < 0 ? q - 1 : q;
}

int main(int argc, char **argv) {
    const char *path = argc > 1 ? argv[1] : "measurements.txt", *env = getenv("BLOOD_THREADS");
    int fd = open(path, O_RDONLY);
    struct stat st;
    if (fd < 0 || fstat(fd, &st)) { fprintf(stderr, "bloodline: %s: %s\n", path, strerror(errno)); return 2; }
    u64 len = st.st_size, blocks = (len + CORE - 1) / CORE;
    u64 workers = env && atoi(env) > 0 ? (u64)atoi(env) : (u64)sysconf(_SC_NPROCESSORS_ONLN);
    if (workers > 64) workers = 64;
    if (workers > blocks) workers = blocks;
    atomic_ullong next = 0;
    static Job jobs[64];
    for (u64 w = 0; w < workers; w++) jobs[w] = (Job){ .fd = fd, .len = len, .blocks = blocks, .next = &next };
    for (u64 w = 1; w < workers; w++) if (pthread_create(&jobs[w].thread, NULL, work, &jobs[w])) { fputs("bloodline: cannot start a thread\n", stderr); return 2; }
    if (workers) work(&jobs[0]);
    for (u64 w = 1; w < workers; w++) pthread_join(jobs[w].thread, NULL);
    NameTable all = { 0 };
    for (u64 w = 0; w < workers; w++) {
        Table *t = &jobs[w].table;
        if (jobs[w].err) { fprintf(stderr, "bloodline: %s: %s\n", path, strerror(jobs[w].err)); return 2; }
        if (t->bad) { fprintf(stderr, "bloodline: %s: malformed row\n", path); return 2; }
        for (u64 n = 0; n < t->n; n++) {
            Slot *s = &t->slots[t->used[n]];
            i32 lo = (i32)(s->min & (COUNT_ONE - 1)) - BIAS, hi = (i32)(s->max & (COUNT_ONE - 1)) - BIAS;
            add_name(&all, (u8 *)&s->key, first(s->key, ';'), (Agg){ s->sum, s->count, lo, hi });
        }
        for (u64 n = 0; n < t->names.len; n++) add_name(&all, t->names.names + t->names.rows[n].at, t->names.rows[n].len, t->names.rows[n].agg);
    }
    sort_names = all.names;
    if (all.len) qsort(all.rows, all.len, sizeof(Name), by_name);
    char *out = need(malloc(all.used + all.len * 32 + 8)), *o = out;
    *o++ = '{';
    for (u64 n = 0; n < all.len; n++) {
        Name *r = &all.rows[n];
        if (n) { *o++ = ','; *o++ = ' '; }
        memcpy(o, all.names + r->at, r->len); o += r->len;
        *o++ = '='; o = put(o, r->agg.min); *o++ = '/'; o = put(o, mean(r->agg.sum, r->agg.count)); *o++ = '/'; o = put(o, r->agg.max);
    }
    *o++ = '}'; *o++ = '\n';
    for (char *p = out; p < o;) { ssize_t r = write(1, p, o - p); if (r < 0) return 2; p += r; }
    return 0;
}
