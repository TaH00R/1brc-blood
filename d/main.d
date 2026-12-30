/// D port of blood/main.blood: same blocks, tables, hash, seed search, eight-lane loop and row
/// validation. See that file for why each step works. The scanning code uses unchecked pointers.
/// BLOOD_THREADS sets the worker count, as for the Blood program.
module bloodline;

import core.atomic : atomicFetchAdd, atomicStore, MemoryOrder;
import core.simd;
import core.stdc.string : memchr;
import core.sys.posix.sys.mman;
import core.sys.posix.unistd : pread;
import core.thread : Thread;
import ldc.attributes : cold;
import ldc.gccbuiltins_x86 : __builtin_ia32_pmovmskb256;
import ldc.intrinsics : llvm_cttz, llvm_expect;
import ldc.llvmasm : __asm;
import ldc.simd : loadUnaligned, shufflevector;
import std.algorithm : max, min, sort;
import std.array : appender, Appender;
import std.exception : enforce, errnoEnforce;
import std.stdio : File, stderr, stdout;

alias Bytes = __vector(ubyte[32]);
alias Lanes = __vector(uint[8]);
alias Words = __vector(ulong[4]);

enum ulong SPAN = 1 << 21, CORE = SPAN - 4096, VIEW = SPAN + 4096;
enum ulong SLOTS = 1 << 15, SLOT_MASK = SLOTS - 1;
enum ulong NAME_MAX = 100, ROW_MAX = 107, DRAIN_BLOCKS = 2;
enum uint FIRST_SEED = 0x9e3779b1, HASH_SHIFT = 32 - 15, SHORT_ROW = 38, RESEED_TRIES = 200, COUNT_ONE = 1u << 31;
enum int BIAS = 1000;

immutable ubyte[72] KEEP = () { ubyte[72] k; k[0 .. 33] = 0xff; return k; }();

align(64) struct Slot
{
    Bytes key = ';';
    ulong packed;
    long sum;
    ulong count;
    uint min = uint.max, max;
}

struct Agg { long sum; ulong count; int min, max; }
struct Name { ulong hash; const(ubyte)[] text; Agg agg; }

pragma(inline, true):

T load(T)(const(ubyte)* p) { return loadUnaligned!T(cast(typeof(T.init[0])*) p); }
ulong load64(const(ubyte)* p) { return *cast(const(ulong)*) p; }
uint mask(Bytes eq) { return __builtin_ia32_pmovmskb256(cast(byte32) eq); }
/// Index of the first `c` in `v`, or 32.
uint first(Bytes v, ubyte c) { Bytes all = c; return llvm_cttz(mask(cast(Bytes)(v == all)), false); }
Bytes nameKey(Bytes raw, uint len) { return raw & load!Bytes(KEEP.ptr + 32 - len); }
bool same(Bytes a, Bytes b) { return mask(cast(Bytes)(a == b)) == uint.max; }

int parseValue(ulong w, out ulong skip)
{
    immutable dot = llvm_cttz(~w & 0x10101000, false);
    immutable sign = cast(long)(~w << 59) >> 63;
    immutable digits = ((w & ~(cast(ulong) sign & 0xff)) << ((28 - dot) & 63)) & 0x0f000f0f00;
    immutable abs = cast(long)((digits * 0x640a0001 >> 32) & 0x3ff);
    skip = (dot >> 3) + 3;
    return cast(int)((abs ^ sign) - sign);
}

bool valueOk(ulong w)
{
    immutable u = (w & 0xff) == '-' ? w >> 8 : w;
    immutable x = ((u & 0x1000) ? u : (u << 8 | 0x30)) ^ 0x0a302e3030;
    return ((x & 0xfff0fff0f0) | (((x & 0x0f000f0f) + 0x06000606) & 0x10001010)) == 0;
}

ulong hashName(Bytes key, uint seed)
{
    immutable words = cast(Words) key;
    immutable word = words[0] ^ words[1];
    return ((cast(uint) word ^ (cast(uint)(word >> 32) << 3)) * seed) >> HASH_SHIFT;
}

ulong mix(ulong hash, ulong word)
{
    hash = (hash ^ word) * 0x9e3779b97f4a7c15;
    return hash ^ (hash >> 32);
}

void bump(ref Slot s, uint v)
{
    s.packed += v;
    if (v < s.min) s.min = v;
    if (v > s.max) s.max = v;
}

/// GC arrays are only 16-byte aligned, which is too little for `Slot`. These are never freed.
Slot[] newSlots(ulong n)
{
    import core.exception : onOutOfMemoryError;
    import core.sys.posix.stdlib : posix_memalign;
    void* p;
    if (posix_memalign(&p, 1 << 21, max(n, 1) * Slot.sizeof)) onOutOfMemoryError();
    auto slots = (cast(Slot*) p)[0 .. n];
    slots[] = Slot.init;
    return slots;
}

/// Eight words as their low and high halves, one lane per word.
void halves(Words x, Words y, out Lanes lo, out Lanes hi)
{
    lo = shufflevector!(Lanes, 0, 2, 8, 10, 4, 6, 12, 14)(cast(Lanes) x, cast(Lanes) y);
    hi = shufflevector!(Lanes, 1, 3, 9, 11, 5, 7, 13, 15)(cast(Lanes) x, cast(Lanes) y);
}

/// Products of single digits fit in 16 bits, and 16-bit multiplies are cheaper.
Lanes times(Lanes digit, ushort by) { __vector(ushort[16]) b = by; return cast(Lanes)(cast(__vector(ushort[16])) digit * b); }
Lanes splat(uint x) { Lanes v = x; return v; }
Lanes select(Lanes m, Lanes a, Lanes b) { return (a & m) | (b & ~m); }

pragma(inline, false):

/// Names of any length, used for long names and for the final merge.
struct NameTable
{
    uint[] index;
    Name[] rows;

    void add(const(ubyte)[] name, Agg a)
    {
        if (!index.length) index = new uint[SLOTS];
        ulong hash = name.length;
        auto rest = name;
        for (; rest.length >= 8; rest = rest[8 .. $]) hash = mix(hash, load64(rest.ptr));
        if (rest.length)
        {
            ubyte[8] w;
            if (name.length >= 8) w = name[$ - 8 .. $]; else w[0 .. rest.length] = rest;
            hash = mix(hash, load64(w.ptr));
        }
        ulong i = hash & SLOT_MASK;
        for (; index[i]; i = (i + 1) & SLOT_MASK)
        {
            auto r = &rows[index[i] - 1];
            if (r.hash == hash && r.text == name)
            {
                r.agg = Agg(r.agg.sum + a.sum, r.agg.count + a.count, min(r.agg.min, a.min), max(r.agg.max, a.max));
                return;
            }
        }
        enforce(rows.length + 1 < SLOTS, "too many names");
        rows ~= Name(hash, name.dup, a);
        index[i] = cast(uint) rows.length;
    }
}

ulong nextRow(const(ubyte)* data, ulong at, ulong end)
{
    auto nl = at < end ? cast(const(ubyte)*) memchr(data + at, '\n', end - at) : null;
    return nl ? nl - data + 1 : end;
}

void malformed() { throw new Exception("malformed row"); }

struct Table
{
    Slot[] slots;
    uint[] used;
    NameTable names;
    uint seed = FIRST_SEED;
    ulong displaced, reseededAt;

    ulong findSlot(Bytes key, ulong home)
    {
        for (ulong i = home;; i = (i + 1) & SLOT_MASK)
        {
            if (same(slots[i].key, key)) return i;
            if (same(slots[i].key, Slot.init.key))
            {
                enforce(used.length + 1 < SLOTS, "too many names");
                slots[i].key = key;
                used ~= cast(uint) i;
                displaced += i != home;
                return i;
            }
        }
    }

    /// Aggregates one row without assumptions about its name; returns the next row.
    ulong step(const(ubyte)* data, ulong at)
    {
        immutable raw = load!Bytes(data + at);
        immutable len = first(raw, ';');
        ulong skip;
        if (len < 32)
        {
            immutable w = load64(data + at + len + 1);
            if (!len || first(raw, '\n') < len || !valueOk(w)) malformed();
            immutable key = nameKey(raw, len);
            immutable value = parseValue(w, skip);
            bump(slots[findSlot(key, hashName(key, seed))], cast(uint)(value + BIAS) | COUNT_ONE);
            return at + len + 1 + skip;
        }
        ulong semi = at + 32;
        uint tail = first(load!Bytes(data + semi), ';');
        while (tail == 32 && semi - at <= NAME_MAX) { semi += 32; tail = first(load!Bytes(data + semi), ';'); }
        semi += tail;
        if (semi - at > NAME_MAX || memchr(data + at, '\n', semi - at) || !valueOk(load64(data + semi + 1))) malformed();
        immutable v = parseValue(load64(data + semi + 1), skip);
        names.add(data[at .. semi], Agg(v, 1, v, v));
        return semi + 1 + skip;
    }

    void drain()
    {
        foreach (i; used)
        {
            auto s = &slots[i];
            immutable count = s.packed >> 31;
            s.count += count;
            s.sum += cast(long)(s.packed & (COUNT_ONE - 1)) - cast(long) count * BIAS;
            s.packed = 0;
        }
    }

    void reseed()
    {
        if (!displaced || used.length < reseededAt * 2) return;
        reseededAt = used.length;
        drain();
        auto rows = newSlots(used.length);
        foreach (n, i; used) { rows[n] = slots[i]; slots[i] = Slot.init; }
        auto owner = new uint[SLOTS];
        uint best = seed, next = FIRST_SEED;
        ulong fewest = ulong.max;
        foreach (uint round; 1 .. RESEED_TRIES + 1)
        {
            ulong clashes = 0;
            foreach (ref r; rows) { immutable i = hashName(r.key, next); clashes += owner[i] == round; owner[i] = round; }
            if (clashes < fewest) { fewest = clashes; best = next; }
            if (!fewest || (round >= 8 && fewest > 16)) break;
            next = next * 0x915f77f5 + 2;
        }
        seed = best;
        displaced = 0;
        used.length = 0;
        used.assumeSafeAppend();
        foreach (ref r; rows) slots[findSlot(r.key, hashName(r.key, best))] = r;
    }

    @cold bool lookupGroup(const(ubyte)* data, ref const ulong[8] at, ref uint[8] found) const
    {
        foreach (c; 0 .. 8)
        {
            immutable raw = load!Bytes(data + at[c]);
            immutable len = first(raw, ';');
            if (len == 32) return false;
            immutable key = nameKey(raw, len);
            ulong i = hashName(key, seed);
            for (; !same(slots.ptr[i].key, key); i = (i + 1) & SLOT_MASK)
                if (same(slots.ptr[i].key, Slot.init.key)) return false;
            found[c] = cast(uint) i;
        }
        return true;
    }

    /// The hot loop. Returns false, with `pos` at the current group, on meeting an unknown name.
    bool scanKnown(const(ubyte)* data, ref uint[8] pos, uint rounds)
    {
        immutable zero = splat(0), low = splat(0xff), seeds = splat(seed);
        Lanes wrong = 0;
        auto table = slots.ptr;
        uint[8] n = void, i = void;
        // Wide positions: with 32 bits LLVM packs these sums into vectors, which costs more.
        ulong[8] p = void;
        foreach (c; 0 .. 8) p[c] = pos[c];
        align(32) uint[8] value = void, skip = void;
        bool known = true;
        for (; rounds; rounds--)
        {
            Bytes[8] k = void;
            static foreach (c; 0 .. 8)
            {{
                immutable raw = load!Bytes(data + p[c]);
                n[c] = first(raw, ';');
                k[c] = nameKey(raw, n[c]);
            }}
            static Words gather(int at)(ref Bytes[8] k, int a, int b, int c, int d)
            {
                pragma(inline, true);
                immutable x = shufflevector!(Words, at, 4 + at, at, 4 + at)(cast(Words) k[a], cast(Words) k[b]);
                immutable y = shufflevector!(Words, at, 4 + at, at, 4 + at)(cast(Words) k[c], cast(Words) k[d]);
                return shufflevector!(Words, 0, 1, 4, 5)(x, y);
            }
            Lanes lo, hi, lo2, hi2, a, b;
            halves(gather!0(k, 0, 1, 4, 5), gather!0(k, 2, 3, 6, 7), lo, hi);
            halves(gather!1(k, 0, 1, 4, 5), gather!1(k, 2, 3, 6, 7), lo2, hi2);
            immutable homes = (((lo ^ lo2) ^ ((hi ^ hi2) << splat(3))) * seeds) >> splat(HASH_SHIFT);
            Bytes diff = 0;
            static foreach (c; 0 .. 8) { i[c] = homes[c]; diff |= table[i[c]].key ^ k[c]; }
            if (llvm_expect(!same(diff, cast(Bytes) zero), false))
            {
                uint[8] found;
                if (!lookupGroup(data, p, found)) { known = false; break; }
                i = found;
            }
            Words x = void, y = void;
            static foreach (c, w; [0, 1, 4, 5]) x[c] = load64(data + p[w] + n[w]);
            static foreach (c, w; [2, 3, 6, 7]) y[c] = load64(data + p[w] + n[w]);
            halves(x, y, a, b);
            immutable neg = cast(Lanes)(((a >> splat(8)) & low) == splat('-'));
            immutable text = select(neg, (a >> splat(16)) | (b << splat(16)), (a >> splat(8)) | (b << splat(24)));
            immutable brief = cast(Lanes)((text & splat(0x1000)) == zero);
            immutable v = select(brief, (text << splat(8)) | splat(0x30), text) ^ splat(0x302e3030);
            immutable digits = v & splat(0x0f000f0f);
            immutable line = select(brief, text >> splat(24), select(neg, b >> splat(16), b >> splat(8)));
            wrong |= (v & splat(0xf0fff0f0)) | ((digits + splat(0x06000606)) & splat(0x10001010)) | ((line ^ splat('\n')) & low);
            immutable abs = times(digits & low, 100) + times((digits >> splat(8)) & low, 10) + (digits >> splat(24));
            immutable bias = splat(BIAS | COUNT_ONE);
            *cast(Lanes*) value.ptr = select(neg, bias - abs, bias + abs);
            *cast(Lanes*) skip.ptr = splat(6) + brief - neg;
            // Keep the compiler from turning the loads below back into lane extracts.
            __asm("", "r,r,~{memory}", value.ptr, skip.ptr);
            static foreach (c; 0 .. 8) p[c] += cast(ulong) n[c] + skip[c];
            static foreach (c; 0 .. 8) bump(table[i[c]], value[c]);
        }
        foreach (c; 0 .. 8) pos[c] = cast(uint) p[c];
        if (!same(cast(Bytes) wrong, cast(Bytes) zero)) malformed();
        return known;
    }

    void scan(const(ubyte)* data, ulong start, ulong end)
    {
        uint[8] pos, stop;
        ulong at = start;
        foreach (c; 0 .. 8)
        {
            pos[c] = cast(uint) at;
            at = c == 7 ? end : max(at, nextRow(data, start + (end - start) * (c + 1) / 8, end));
            stop[c] = cast(uint) at;
        }
        for (;;)
        {
            uint least = uint.max;
            foreach (c; 0 .. 8) least = min(least, stop[c] - min(pos[c], stop[c]));
            if (least < SHORT_ROW) break;
            if (!scanKnown(data, pos, least / SHORT_ROW))
                foreach (c; 0 .. 8)
                    for (int r = 0; r < 8 && pos[c] < stop[c]; r++) pos[c] = cast(uint) step(data, pos[c]);
        }
        foreach (c; 0 .. 8)
            while (pos[c] < stop[c]) pos[c] = cast(uint) step(data, pos[c]);
    }

    void scanBlock(const(ubyte)* data, ulong have, bool isFirst, bool last)
    {
        immutable start = isFirst ? 0 : nextRow(data, 0, have);
        immutable end = last ? have : nextRow(data, CORE, have);
        if (start > ROW_MAX || (!last && end > CORE + ROW_MAX)) malformed();
        if (start < end) scan(data, start, end);
        reseed();
    }
}

void work(ref Table t, int fd, ulong len, ulong blocks, ref shared ulong next)
{
    t.slots = newSlots(SLOTS);
    t.used.reserve(1024);
    ulong done;
    for (ulong b; (b = atomicFetchAdd!(MemoryOrder.raw)(next, 1)) < blocks;)
    {
        immutable from = b * CORE, rest = len - from;
        immutable last = b + 1 == blocks;
        if (rest >= VIEW)
        {
            auto map = mmap(null, VIEW, PROT_READ, MAP_PRIVATE, fd, from);
            errnoEnforce(map != MAP_FAILED, "mmap");
            scope (exit) munmap(map, VIEW);
            t.scanBlock(cast(const(ubyte)*) map, VIEW, b == 0, last);
        }
        else
        {
            auto tail = new ubyte[VIEW];
            tail[] = '\n';
            for (ulong got; got < rest;)
            {
                immutable r = pread(fd, tail.ptr + got, rest - got, from + got);
                errnoEnforce(r >= 0, "read");
                enforce(r > 0, "file shrank");
                got += r;
            }
            t.scanBlock(tail.ptr, rest, b == 0, last);
        }
        if (++done % DRAIN_BLOCKS == 0) t.drain();
    }
    t.drain();
}

long mean(long sum, ulong count)
{
    immutable d = cast(long) count * 2, n = sum * 2 + cast(long) count;
    return n / d - (n % d < 0);
}

void put(ref Appender!(ubyte[]) o, long v)
{
    immutable a = v < 0 ? -v : v;
    if (v < 0) o ~= '-';
    if (a >= 1000) o ~= cast(ubyte)('0' + a / 1000);
    if (a >= 100) o ~= cast(ubyte)('0' + a / 100 % 10);
    o ~= cast(ubyte)('0' + a / 10 % 10);
    o ~= '.';
    o ~= cast(ubyte)('0' + a % 10);
}

void run(string path)
{
    import std.conv : to;
    import std.parallelism : totalCPUs;
    import std.process : environment;

    auto file = File(path, "rb");
    immutable len = file.size, blocks = (len + CORE - 1) / CORE;
    ulong width;
    try width = environment.get("BLOOD_THREADS", "0").to!ulong; catch (Exception) {}
    if (!width) width = totalCPUs;
    auto tables = new Table[min(width, blocks, 64)];
    auto errors = new Exception[tables.length];
    shared ulong next;
    immutable fd = file.fileno;
    void job(size_t w)
    {
        // A failed worker also stops the others from claiming more blocks.
        try work(tables[w], fd, len, blocks, next); catch (Exception e) { errors[w] = e; atomicStore(next, blocks); }
    }
    Thread spawn(size_t w) { return new Thread(() => job(w)).start(); }
    Thread[] threads;
    foreach (w; 1 .. tables.length) threads ~= spawn(w);
    if (tables.length) job(0);
    foreach (t; threads) t.join();
    foreach (e; errors) if (e) throw e;

    NameTable all;
    static int tenths(uint v) { return cast(int)(v & (COUNT_ONE - 1)) - BIAS; }
    foreach (ref t; tables)
    {
        foreach (i; t.used)
        {
            auto s = &t.slots[i];
            all.add((cast(ubyte*)&s.key)[0 .. first(s.key, ';')], Agg(s.sum, s.count, tenths(s.min), tenths(s.max)));
        }
        foreach (ref r; t.names.rows) all.add(r.text, r.agg);
    }
    all.rows.sort!((ref a, ref b) => a.text < b.text);
    auto o = appender!(ubyte[]);
    o ~= '{';
    foreach (n, ref r; all.rows)
    {
        if (n) { o ~= ','; o ~= ' '; }
        o ~= r.text;
        o ~= '='; put(o, r.agg.min);
        o ~= '/'; put(o, mean(r.agg.sum, r.agg.count));
        o ~= '/'; put(o, r.agg.max);
    }
    o ~= '}';
    o ~= '\n';
    stdout.rawWrite(o[]);
    stdout.flush();
}

int main(string[] args)
{
    immutable path = args.length > 1 ? args[1] : "measurements.txt";
    try run(path);
    catch (Exception e) { stderr.writeln("bloodline: ", path, ": ", e.msg); return 2; }
    return 0;
}
