// C++23 port of blood/main.blood: same blocks, tables, hash, seed search, eight-lane loop and row
// validation. See that file for why each step works. Memory accesses are not bounds-checked.
// BLOOD_THREADS sets the worker count, as for the Blood program.
#include <algorithm>
#include <array>
#include <atomic>
#include <bit>
#include <cerrno>
#include <charconv>
#include <cstdint>
#include <cstdlib>
#include <cstring>
#include <fcntl.h>
#include <immintrin.h>
#include <iostream>
#include <limits>
#include <span>
#include <string>
#include <string_view>
#include <sys/mman.h>
#include <sys/stat.h>
#include <system_error>
#include <thread>
#include <unistd.h>
#include <utility>
#include <vector>

using u8 = std::uint8_t; using u32 = std::uint32_t; using u64 = std::uint64_t;
using i32 = std::int32_t; using i64 = std::int64_t;
using V = __m256i;

constexpr u64 SPAN = 1 << 21, CORE = SPAN - 4096, VIEW = SPAN + 4096;
constexpr u64 SLOTS = 1 << 15, SLOT_MASK = SLOTS - 1;
constexpr u64 NAME_MAX_LEN = 100, ROW_MAX = 107, DRAIN_BLOCKS = 2;
constexpr u32 FIRST_SEED = 0x9e3779b1, SHORT_ROW = 38, RESEED_TRIES = 200, COUNT_ONE = 1u << 31;
constexpr int HASH_SHIFT = 32 - 15;
constexpr i32 BIAS = 1000;
constexpr auto KEEP = [] { std::array<u8, 72> k{}; std::fill_n(k.begin(), 33, u8{0xff}); return k; }();

struct alignas(64) Slot {
    V key = _mm256_set1_epi8(';');
    u64 packed = 0;
    i64 sum = 0;
    u64 count = 0;
    u32 min = std::numeric_limits<u32>::max(), max = 0;
};

struct Agg { i64 sum; u64 count; i32 min, max; };
struct Name { u64 hash, at, len; Agg agg; };
struct Malformed : std::runtime_error { Malformed() : runtime_error("malformed row") {} };

template <class T> [[gnu::always_inline]] inline T load(const u8 *p) { T v; std::memcpy(&v, p, sizeof v); return v; }
[[gnu::always_inline]] inline u32 first(V v, char c) { return std::countr_zero(u32(_mm256_movemask_epi8(_mm256_cmpeq_epi8(v, _mm256_set1_epi8(c))))); }
[[gnu::always_inline]] inline V name_key(V raw, u32 len) { return _mm256_and_si256(raw, load<V>(&KEEP[32 - len])); }
[[gnu::always_inline]] inline bool same(V a, V b) { return _mm256_movemask_epi8(_mm256_cmpeq_epi8(a, b)) == -1; }

struct Value { i32 tenths; u64 skip; };

[[gnu::always_inline]] inline Value parse_value(u64 w) {
    int dot = std::countr_zero(~w & 0x10101000);
    i64 sign = i64(~w << 59) >> 63;
    u64 digits = ((w & ~(u64(sign) & 0xff)) << ((28 - dot) & 63)) & 0x0f000f0f00;
    i64 abs = (digits * 0x640a0001 >> 32) & 0x3ff;
    return {i32((abs ^ sign) - sign), u64(dot >> 3) + 3};
}

bool value_ok(u64 w) {
    u64 u = (w & 0xff) == '-' ? w >> 8 : w;
    u64 x = ((u & 0x1000) ? u : (u << 8 | 0x30)) ^ 0x0a302e3030;
    return ((x & 0xfff0fff0f0) | (((x & 0x0f000f0f) + 0x06000606) & 0x10001010)) == 0;
}

[[gnu::always_inline]] inline u64 hash_name(V key, u32 seed) {
    u64 word = u64(_mm256_extract_epi64(key, 0)) ^ u64(_mm256_extract_epi64(key, 1));
    return (u32(word) ^ u32(word >> 32) << 3) * seed >> HASH_SHIFT;
}

[[gnu::always_inline]] inline void bump(Slot &s, u32 v) {
    s.packed += v;
    if (v < s.min) s.min = v;
    if (v > s.max) s.max = v;
}

// Names of any length, used for long names and for the final merge.
class NameTable {
    std::vector<u32> index;
    std::string names;

public:
    std::vector<Name> rows;

    std::string_view name(const Name &r) const { return {names.data() + r.at, r.len}; }

    void add(std::string_view name_, const Agg &a) {
        if (index.empty()) index.resize(SLOTS);
        u64 hash = name_.size(), at = 0;
        auto mix = [&](u64 w) { hash = (hash ^ w) * 0x9e3779b97f4a7c15; hash ^= hash >> 32; };
        for (; at + 8 <= name_.size(); at += 8) mix(load<u64>(reinterpret_cast<const u8 *>(name_.data()) + at));
        if (at < name_.size()) { u64 w = 0;
            if (at) w = load<u64>(reinterpret_cast<const u8 *>(name_.data()) + name_.size() - 8);
            else std::memcpy(&w, name_.data(), name_.size());
            mix(w);
        }
        u64 i = hash & SLOT_MASK;
        for (; index[i]; i = (i + 1) & SLOT_MASK) {
            Name &r = rows[index[i] - 1];
            if (r.hash == hash && name(r) == name_) {
                r.agg = {r.agg.sum + a.sum, r.agg.count + a.count, std::min(r.agg.min, a.min), std::max(r.agg.max, a.max)};
                return;
            }
        }
        if (rows.size() + 1 >= SLOTS) throw std::runtime_error("too many names");
        rows.push_back({hash, names.size(), name_.size(), a});
        names += name_;
        index[i] = u32(rows.size());
    }

    void sort() { std::ranges::sort(rows, {}, [&](const Name &r) { return name(r); }); }
};

template <class F> [[gnu::always_inline]] inline void each(F f) { [&]<std::size_t... C>(std::index_sequence<C...>) { (f(C), ...); }(std::make_index_sequence<8>{}); }

enum class ScanEnd { Done, Unknown };

class Table {
    u32 seed = FIRST_SEED;
    u64 displaced = 0, reseeded_at = 0;

    u64 find_slot(V key, u64 i) {
        u64 home = i;
        for (;; i = (i + 1) & SLOT_MASK) {
            if (same(slots[i].key, key)) return i;
            if (same(slots[i].key, Slot{}.key)) {
                if (used.size() + 1 >= SLOTS) throw std::runtime_error("too many names");
                slots[i].key = key;
                used.push_back(u32(i));
                displaced += i != home;
                return i;
            }
        }
    }

    // Aggregates one row without assumptions about its name; returns the next row.
    u64 step(const u8 *data, u64 at) {
        V raw = load<V>(data + at);
        u32 len = first(raw, ';');
        if (len < 32) {
            u64 w = load<u64>(data + at + len + 1);
            if (!len || first(raw, '\n') < len || !value_ok(w)) throw Malformed();
            V key = name_key(raw, len);
            auto [value, skip] = parse_value(w);
            bump(slots[find_slot(key, hash_name(key, seed))], u32(value + BIAS) | COUNT_ONE);
            return at + len + 1 + skip;
        }
        u64 semi = at + 32;
        u32 tail = first(load<V>(data + semi), ';');
        while (tail == 32 && semi - at <= NAME_MAX_LEN) tail = first(load<V>(data + (semi += 32)), ';');
        semi += tail;
        std::string_view name(reinterpret_cast<const char *>(data) + at, semi - at);
        if (name.size() > NAME_MAX_LEN || name.contains('\n') || !value_ok(load<u64>(data + semi + 1))) throw Malformed();
        auto [v, skip] = parse_value(load<u64>(data + semi + 1));
        names.add(name, {v, 1, v, v});
        return semi + 1 + skip;
    }

    void reseed() {
        if (!displaced || used.size() < reseeded_at * 2) return;
        reseeded_at = used.size();
        drain();
        std::vector<Slot> rows;
        for (u32 i : used) rows.push_back(std::exchange(slots[i], Slot{}));
        std::vector<u32> owner(SLOTS);
        u32 best = seed, next = FIRST_SEED;
        u64 fewest = std::numeric_limits<u64>::max();
        for (u32 round = 1; round <= RESEED_TRIES; round++) {
            u64 clashes = 0;
            for (auto &r : rows) clashes += std::exchange(owner[hash_name(r.key, next)], round) == round;
            if (clashes < fewest) { fewest = clashes; best = next; }
            if (!fewest || (round >= 8 && fewest > 16)) break;
            next = next * 0x915f77f5 + 2;
        }
        seed = best;
        displaced = 0;
        used.clear();
        for (auto &r : rows) slots[find_slot(r.key, hash_name(r.key, best))] = r;
    }

    [[gnu::noinline]] bool lookup_group(const u8 *data, std::array<u32, 8> at, std::array<u32, 8> &out) const {
        for (int c = 0; c < 8; c++) {
            V raw = load<V>(data + at[c]);
            u32 len = first(raw, ';');
            if (len == 32) return false;
            V key = name_key(raw, len);
            u64 i = hash_name(key, seed);
            for (; !same(slots[i].key, key); i = (i + 1) & SLOT_MASK)
                if (same(slots[i].key, Slot{}.key)) return false;
            out[c] = u32(i);
        }
        return true;
    }

    [[gnu::noinline]] ScanEnd scan_known(const u8 *data, std::array<u32, 8> &pos, u32 rounds) {
        auto set = [](u32 x) { return _mm256_set1_epi32(i32(x)); };
        auto sel = [](V m, V a, V b) { return _mm256_blendv_epi8(b, a, m); };
        auto pair = [](__m128i a, __m128i b) { return _mm256_inserti128_si256(_mm256_castsi128_si256(a), b, 1); };
        auto even = [](V x, V y) { return _mm256_castps_si256(_mm256_shuffle_ps(_mm256_castsi256_ps(x), _mm256_castsi256_ps(y), 0x88)); };
        auto odd = [](V x, V y) { return _mm256_castps_si256(_mm256_shuffle_ps(_mm256_castsi256_ps(x), _mm256_castsi256_ps(y), 0xdd)); };
        const V zero = _mm256_setzero_si256(), byte = set(0xff);
        V wrong = zero;
        Slot *table = slots.data();
        auto p = pos;
        std::array<u32, 8> n, i;
        alignas(32) std::array<u32, 8> value, skip;
        ScanEnd end = ScanEnd::Done;
        for (; rounds; rounds--) {
            V k[8];
            each([&](auto c) { V raw = load<V>(data + p[c]); n[c] = first(raw, ';'); k[c] = name_key(raw, n[c]); });
            auto l = [&](int j) { return _mm256_castsi256_si128(k[j]); };
            V x0 = pair(_mm_unpacklo_epi64(l(0), l(1)), _mm_unpacklo_epi64(l(4), l(5))), y0 = pair(_mm_unpacklo_epi64(l(2), l(3)), _mm_unpacklo_epi64(l(6), l(7)));
            V x1 = pair(_mm_unpackhi_epi64(l(0), l(1)), _mm_unpackhi_epi64(l(4), l(5))), y1 = pair(_mm_unpackhi_epi64(l(2), l(3)), _mm_unpackhi_epi64(l(6), l(7)));
            V mixed = (even(x0, y0) ^ even(x1, y1)) ^ _mm256_slli_epi32(odd(x0, y0) ^ odd(x1, y1), 3);
            V homes = _mm256_srli_epi32(_mm256_mullo_epi32(mixed, set(seed)), HASH_SHIFT);
            __m128i h0 = _mm256_castsi256_si128(homes), h1 = _mm256_extracti128_si256(homes, 1);
            i = {u32(_mm_cvtsi128_si32(h0)), u32(_mm_extract_epi32(h0, 1)), u32(_mm_extract_epi32(h0, 2)), u32(_mm_extract_epi32(h0, 3)),
                 u32(_mm_cvtsi128_si32(h1)), u32(_mm_extract_epi32(h1, 1)), u32(_mm_extract_epi32(h1, 2)), u32(_mm_extract_epi32(h1, 3))};
            V all = _mm256_set1_epi8(-1);
            each([&](auto c) { all &= _mm256_cmpeq_epi8(table[i[c]].key, k[c]); });
            if (_mm256_movemask_epi8(all) != -1) [[unlikely]] {
                std::array<u32, 8> found;
                if (!lookup_group(data, p, found)) { end = ScanEnd::Unknown; break; }
                i = found;
            }
            auto w = [&](int j) { return _mm_loadl_epi64(reinterpret_cast<const __m128i *>(data + p[j] + n[j])); };
            V x = pair(_mm_unpacklo_epi64(w(0), w(1)), _mm_unpacklo_epi64(w(4), w(5))), y = pair(_mm_unpacklo_epi64(w(2), w(3)), _mm_unpacklo_epi64(w(6), w(7)));
            V a = even(x, y), b = odd(x, y);
            V neg = _mm256_cmpeq_epi32(_mm256_srli_epi32(a, 8) & byte, set('-'));
            V text = sel(neg, _mm256_srli_epi32(a, 16) | _mm256_slli_epi32(b, 16), _mm256_srli_epi32(a, 8) | _mm256_slli_epi32(b, 24));
            V brief = _mm256_cmpeq_epi32(text & set(0x1000), zero);
            V v = sel(brief, _mm256_slli_epi32(text, 8) | set(0x30), text) ^ set(0x302e3030);
            V digits = v & set(0x0f000f0f);
            V line = sel(brief, _mm256_srli_epi32(text, 24), sel(neg, _mm256_srli_epi32(b, 16), _mm256_srli_epi32(b, 8)));
            wrong |= (v & set(0xf0fff0f0)) | (_mm256_add_epi32(digits, set(0x06000606)) & set(0x10001010)) | ((line ^ set('\n')) & byte);
            V abs = _mm256_add_epi32(_mm256_add_epi32(_mm256_madd_epi16(digits & byte, set(100)), _mm256_madd_epi16(_mm256_srli_epi32(digits, 8) & byte, set(10))), _mm256_srli_epi32(digits, 24));
            V bias = set(u32(BIAS) | COUNT_ONE);
            _mm256_store_si256(reinterpret_cast<V *>(value.data()), sel(neg, _mm256_sub_epi32(bias, abs), _mm256_add_epi32(bias, abs)));
            _mm256_store_si256(reinterpret_cast<V *>(skip.data()), _mm256_sub_epi32(_mm256_add_epi32(set(6), brief), neg));
            // Keep the compiler from turning the loads below back into lane extracts.
            asm volatile("" : "+m"(value), "+m"(skip));
            each([&](auto c) { p[c] += n[c] + skip[c]; });
            each([&](auto c) { bump(table[i[c]], value[c]); });
        }
        pos = p;
        if (!_mm256_testz_si256(wrong, wrong)) throw Malformed();
        return end;
    }

    static u64 next_row(const u8 *data, u64 at, u64 end) {
        auto *nl = at < end ? static_cast<const u8 *>(std::memchr(data + at, '\n', end - at)) : nullptr;
        return nl ? u64(nl - data) + 1 : end;
    }

    void scan(const u8 *data, u64 start, u64 end) {
        std::array<u32, 8> pos, stop;
        u64 at = start;
        for (u64 c = 0; c < 8; c++) {
            pos[c] = u32(at);
            at = c == 7 ? end : std::max(at, next_row(data, start + (end - start) * (c + 1) / 8, end));
            stop[c] = u32(at);
        }
        for (;;) {
            u32 least = std::numeric_limits<u32>::max();
            for (int c = 0; c < 8; c++) least = std::min(least, stop[c] - std::min(pos[c], stop[c]));
            if (least < SHORT_ROW) break;
            if (scan_known(data, pos, least / SHORT_ROW) == ScanEnd::Unknown)
                for (int c = 0; c < 8; c++)
                    for (int r = 0; r < 8 && pos[c] < stop[c]; r++) pos[c] = u32(step(data, pos[c]));
        }
        for (int c = 0; c < 8; c++)
            while (pos[c] < stop[c]) pos[c] = u32(step(data, pos[c]));
    }

public:
    std::vector<Slot> slots = std::vector<Slot>(SLOTS);
    std::vector<u32> used;
    NameTable names;

    void drain() {
        for (u32 i : used) {
            Slot &s = slots[i];
            u64 count = s.packed >> 31;
            s.count += count;
            s.sum += i64(s.packed & (COUNT_ONE - 1)) - i64(count) * BIAS;
            s.packed = 0;
        }
    }

    void scan_block(const u8 *data, u64 have, bool is_first, bool last) {
        u64 start = is_first ? 0 : next_row(data, 0, have), end = last ? have : next_row(data, CORE, have);
        if (start > ROW_MAX || (!last && end > CORE + ROW_MAX)) throw Malformed();
        if (start < end) scan(data, start, end);
        reseed();
    }
};

[[noreturn]] void fail_errno() { throw std::system_error(errno, std::generic_category()); }

struct Map {
    const u8 *data;
    Map(int fd, u64 from) {
        void *p = mmap(nullptr, VIEW, PROT_READ, MAP_PRIVATE, fd, off_t(from));
        if (p == MAP_FAILED) fail_errno();
        data = static_cast<const u8 *>(p);
    }
    Map(const Map &) = delete;
    ~Map() { munmap(const_cast<u8 *>(data), VIEW); }
};

void work(Table &t, int fd, u64 len, u64 blocks, std::atomic<u64> &next) {
    u64 done = 0;
    for (u64 b; (b = next.fetch_add(1, std::memory_order_relaxed)) < blocks;) {
        u64 from = b * CORE, rest = len - from;
        bool last = b + 1 == blocks;
        if (rest >= VIEW) {
            Map map(fd, from);
            t.scan_block(map.data, VIEW, b == 0, last);
        } else {
            std::vector<u8> tail(VIEW, '\n');
            for (u64 got = 0; got < rest;) {
                ssize_t r = pread(fd, tail.data() + got, rest - got, off_t(from + got));
                if (r == 0) throw std::runtime_error("file shrank");
                if (r < 0 && errno != EINTR) fail_errno();
                if (r > 0) got += u64(r);
            }
            t.scan_block(tail.data(), rest, b == 0, last);
        }
        if (++done % DRAIN_BLOCKS == 0) t.drain();
    }
    t.drain();
}

void put(std::string &out, i64 v) {
    char digits[24];
    u64 a = u64(v < 0 ? -v : v);
    if (v < 0) out += '-';
    out.append(digits, std::to_chars(digits, digits + sizeof digits, a / 10).ptr);
    out += '.';
    out += char('0' + a % 10);
}

i64 mean(i64 sum, u64 count) {
    i64 d = i64(count) * 2, n = sum * 2 + i64(count);
    return n / d - (n % d < 0);
}

void run(const char *path) {
    int fd = open(path, O_RDONLY);
    struct stat st;
    if (fd < 0 || fstat(fd, &st)) fail_errno();
    u64 len = u64(st.st_size), blocks = (len + CORE - 1) / CORE;
    const char *env = std::getenv("BLOOD_THREADS");
    u64 width = env && std::atoi(env) > 0 ? u64(std::atoi(env)) : std::max(1u, std::thread::hardware_concurrency());
    std::vector<Table> tables(std::min({width, blocks, u64{64}}));
    std::vector<std::exception_ptr> errors(tables.size());
    std::atomic<u64> next = 0;
    {
        std::vector<std::jthread> threads;
        auto job = [&](std::size_t w) {
            // A failed worker also stops the others from claiming more blocks.
            try { work(tables[w], fd, len, blocks, next); } catch (...) { errors[w] = std::current_exception(); next = blocks; }
        };
        for (std::size_t w = 1; w < tables.size(); w++) threads.emplace_back(job, w);
        if (!tables.empty()) job(0);
    }
    for (auto &e : errors) if (e) std::rethrow_exception(e);
    NameTable all;
    for (auto &t : tables) {
        for (u32 i : t.used) {
            Slot &s = t.slots[i];
            auto tenths = [](u32 v) { return i32(v & (COUNT_ONE - 1)) - BIAS; };
            all.add({reinterpret_cast<const char *>(&s.key), first(s.key, ';')}, {s.sum, s.count, tenths(s.min), tenths(s.max)});
        }
        for (auto &r : t.names.rows) all.add(t.names.name(r), r.agg);
    }
    all.sort();
    std::string out = "{";
    for (auto &r : all.rows) {
        if (out.size() > 1) out += ", ";
        out += all.name(r);
        out += '=';
        put(out, r.agg.min); out += '/';
        put(out, mean(r.agg.sum, r.agg.count)); out += '/';
        put(out, r.agg.max);
    }
    out += "}\n";
    if (!std::cout.write(out.data(), std::streamsize(out.size())).flush()) throw std::runtime_error("cannot write");
}

int main(int argc, char **argv) {
    const char *path = argc > 1 ? argv[1] : "measurements.txt";
    try { run(path); } catch (const std::exception &e) {
        std::cerr << "bloodline: " << path << ": " << e.what() << '\n';
        return 2;
    }
}
