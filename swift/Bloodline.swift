// Swift port of blood/main.blood: same blocks, tables, hash, seed search, eight-lane loop and row
// validation. See that file for why each step works. The scanning code uses unsafe pointers.
// BLOOD_THREADS sets the worker count, as for the Blood program.
import Glibc
import Synchronization
import Intrinsics

/// Vectors stay `__m256i` in the scanning code: the generic SIMD operators do not reliably become
/// single instructions.
typealias Bytes = __m256i
typealias Lanes = SIMD8<UInt32>
typealias Words = SIMD4<UInt64>
typealias Data = UnsafeRawPointer

let span = 1 << 21, core = span - 4096, view = span + 4096
let slotCount = 1 << 15
@inline(__always) var slotMask: Int { slotCount - 1 }
let nameMax = 100, rowMax = 107, drainBlocks = 2, reseedTries: UInt32 = 200, shortRow: UInt32 = 38
let firstSeed: UInt32 = 0x9e37_79b1
@inline(__always) var hashShift: UInt32 { 32 - 15 }
@inline(__always) var bias: Int32 { 1000 }
@inline(__always) var countOne: UInt32 { 1 << 31 }
@inline(__always) var vacant: Bytes { _mm256_set1_epi8(0x3b) }
@inline(__always) var semicolon: UInt8 { 0x3b }
@inline(__always) var newline: UInt8 { 0x0a }

enum Failure: Error { case malformedRow, tooManyNames, fileShrank, system(Int32) }

struct Slot {
    var key = vacant
    var packed: UInt64 = 0
    var sum: Int64 = 0
    var count: UInt64 = 0
    var min = UInt32.max
    var max: UInt32 = 0

    @inline(__always) mutating func bump(_ v: UInt32) {
        packed &+= UInt64(v)
        if v < min { min = v }
        if v > max { max = v }
    }
}

struct Agg { var sum: Int64, count: UInt64, min: Int32, max: Int32 }
struct Name { var hash: UInt64, at: Int, len: Int, agg: Agg }

@inline(__always) func load<T>(_ p: Data, _ at: Int, as: T.Type = T.self) -> T { p.loadUnaligned(fromByteOffset: at, as: T.self) }
/// Index of the first `c` in `v`, or 32.
@inline(__always) func first(_ v: Bytes, _ c: UInt8) -> Int {
    UInt32(bitPattern: _mm256_movemask_epi8(_mm256_cmpeq_epi8(v, _mm256_set1_epi8(CChar(bitPattern: c))))).trailingZeroBitCount
}
@inline(__always) func isZero(_ v: Bytes) -> Bool { _mm256_testz_si256(v, v) != 0 }
@inline(__always) func same(_ a: Bytes, _ b: Bytes) -> Bool { isZero(xor(a, b)) }
@inline(__always) func and(_ a: Bytes, _ b: Bytes) -> Bytes { _mm256_and_si256(a, b) }
@inline(__always) func or(_ a: Bytes, _ b: Bytes) -> Bytes { _mm256_or_si256(a, b) }
@inline(__always) func xor(_ a: Bytes, _ b: Bytes) -> Bytes { _mm256_xor_si256(a, b) }

@inline(__always) func parseValue(_ w: UInt64) -> (Int32, Int) {
    let dot = (~w & 0x1010_1000).trailingZeroBitCount
    let sign = Int64(bitPattern: ~w &<< 59) &>> 63
    let digits = ((w & ~(UInt64(bitPattern: sign) & 0xff)) &<< UInt64(truncatingIfNeeded: 28 &- dot)) & 0x0f_000f_0f00
    let abs = Int64((digits &* 0x640a_0001) &>> 32 & 0x3ff)
    return (Int32(truncatingIfNeeded: (abs ^ sign) &- sign), (dot &>> 3) &+ 3)
}

func valueOK(_ w: UInt64) -> Bool {
    let u = w & 0xff == 0x2d ? w >> 8 : w
    let x = (u & 0x1000 == 0 ? u << 8 | 0x30 : u) ^ 0x0a_302e_3030
    return x & 0xff_f0ff_f0f0 | ((x & 0x0f00_0f0f) + 0x0600_0606) & 0x1000_1010 == 0
}

@inline(__always) func hashName(_ key: Bytes, _ seed: UInt32) -> Int {
    let words = unsafeBitCast(key, to: Words.self)
    let word = words[0] ^ words[1]
    return Int(((UInt32(truncatingIfNeeded: word) ^ (UInt32(truncatingIfNeeded: word &>> 32) &<< 3)) &* seed) &>> hashShift)
}

/// Names of any length, used for long names and for the final merge.
struct NameTable {
    var index: [UInt32] = []
    var rows: [Name] = []
    var names: [UInt8] = []

    mutating func add(_ name: UnsafeRawBufferPointer, _ a: Agg) throws(Failure) {
        if index.isEmpty { index = Array(repeating: 0, count: slotCount) }
        let base = name.baseAddress!
        var hash = UInt64(name.count)
        var w = 0
        while w + 8 <= name.count {
            hash = (hash ^ load(base, w)) &* 0x9e37_79b9_7f4a_7c15
            hash ^= hash >> 32
            w += 8
        }
        if w < name.count {
            var tail: UInt64 = 0
            if w > 0 { tail = load(base, name.count - 8) } else { memcpy(&tail, base, name.count) }
            hash = (hash ^ tail) &* 0x9e37_79b9_7f4a_7c15
            hash ^= hash >> 32
        }
        var i = Int(truncatingIfNeeded: hash) & slotMask
        while index[i] != 0 {
            let n = Int(index[i]) - 1
            let found = rows.withUnsafeMutableBufferPointer { rows in
                let r = rows.baseAddress! + n
                guard r.pointee.hash == hash && r.pointee.len == name.count
                    && names.withUnsafeBytes({ memcmp($0.baseAddress! + r.pointee.at, base, name.count) == 0 }) else { return false }
                r.pointee.agg.sum += a.sum
                r.pointee.agg.count += a.count
                r.pointee.agg.min = min(r.pointee.agg.min, a.min)
                r.pointee.agg.max = max(r.pointee.agg.max, a.max)
                return true
            }
            if found { return }
            i = (i + 1) & slotMask
        }
        if rows.count + 1 >= slotCount { throw .tooManyNames }
        rows.append(Name(hash: hash, at: names.count, len: name.count, agg: a))
        names.append(contentsOf: name)
        index[i] = UInt32(rows.count)
    }
}

func nextRow(_ data: Data, _ at: Int, _ end: Int) -> Int {
    guard at < end, let nl = memchr(data + at, Int32(newline), end - at) else { return end }
    return Data(nl) - data + 1
}

final class Table {
    let slots: UnsafeMutablePointer<Slot>
    let keep: UnsafeMutableRawPointer
    /// Lane buffer. It is a heap allocation written through `Data`, so lanes reach scalar code
    /// with one store and eight loads.
    let buffer: UnsafeMutablePointer<UInt32>
    var used: [UInt32] = []
    var names = NameTable()
    var seed = firstSeed
    var displaced = 0
    var reseededAt = 0

    init() {
        slots = UnsafeMutableRawPointer.allocate(byteCount: slotCount * MemoryLayout<Slot>.stride, alignment: 1 << 21).bindMemory(to: Slot.self, capacity: slotCount)
        slots.initialize(repeating: Slot(), count: slotCount)
        keep = .allocate(byteCount: 72, alignment: 8)
        for i in 0..<72 { keep.storeBytes(of: i < 33 ? 0xff : 0, toByteOffset: i, as: UInt8.self) }
        buffer = UnsafeMutableRawPointer.allocate(byteCount: 64, alignment: 64).bindMemory(to: UInt32.self, capacity: 16)
    }

    @inline(__always) func nameKey(_ raw: Bytes, _ len: Int) -> Bytes { and(raw, load(Data(keep), 32 &- len)) }

    func findSlot(_ key: Bytes, _ home: Int) throws(Failure) -> Int {
        var i = home
        while true {
            if same(slots[i].key, key) { return i }
            if same(slots[i].key, vacant) {
                if used.count + 1 >= slotCount { throw .tooManyNames }
                slots[i].key = key
                used.append(UInt32(i))
                if i != home { displaced += 1 }
                return i
            }
            i = (i + 1) & slotMask
        }
    }

    /// Aggregates one row without assumptions about its name; returns the next row.
    func step(_ data: Data, _ at: Int) throws(Failure) -> Int {
        let raw: Bytes = load(data, at)
        let len = first(raw, semicolon)
        if len < 32 {
            let w: UInt64 = load(data, at + len + 1)
            if len == 0 || first(raw, newline) < len || !valueOK(w) { throw .malformedRow }
            let key = nameKey(raw, len)
            let (value, skip) = parseValue(w)
            slots[try findSlot(key, hashName(key, seed))].bump(UInt32(value + bias) | countOne)
            return at + len + 1 + skip
        }
        guard let end = memchr(data + at, Int32(semicolon), nameMax + 1) else { throw .malformedRow }
        let semi = Data(end) - data
        let w: UInt64 = load(data, semi + 1)
        if memchr(data + at, Int32(newline), semi - at) != nil || !valueOK(w) { throw .malformedRow }
        let (v, skip) = parseValue(w)
        try names.add(UnsafeRawBufferPointer(start: data + at, count: semi - at), Agg(sum: Int64(v), count: 1, min: v, max: v))
        return semi + 1 + skip
    }

    func drain() {
        for i in used {
            let s = slots + Int(i)
            let count = s.pointee.packed >> 31
            s.pointee.count += count
            s.pointee.sum += Int64(s.pointee.packed & UInt64(countOne - 1)) - Int64(count) * Int64(bias)
            s.pointee.packed = 0
        }
    }

    func reseed() throws(Failure) {
        if displaced == 0 || used.count < reseededAt * 2 { return }
        reseededAt = used.count
        drain()
        let rows = used.map { slots[Int($0)] }
        for i in used { slots[Int(i)] = Slot() }
        var owner = [UInt32](repeating: 0, count: slotCount)
        var best = seed, next = firstSeed, fewest = Int.max
        for round in 1...reseedTries {
            var clashes = 0
            for r in rows {
                let i = hashName(r.key, next)
                if owner[i] == round { clashes += 1 }
                owner[i] = round
            }
            if clashes < fewest { fewest = clashes; best = next }
            if fewest == 0 || (round >= 8 && fewest > 16) { break }
            next = next &* 0x915f_77f5 &+ 2
        }
        seed = best
        displaced = 0
        used.removeAll(keepingCapacity: true)
        for r in rows { slots[try findSlot(r.key, hashName(r.key, best))] = r }
    }

    @inline(never) func lookupGroup(_ data: Data, _ at: Lanes) -> Lanes? {
        var out = Lanes()
        for c in 0..<8 {
            let raw: Bytes = load(data, Int(at[c]))
            let len = first(raw, semicolon)
            if len == 32 { return nil }
            let key = nameKey(raw, len)
            var i = hashName(key, seed)
            while !same(slots[i].key, key) {
                if same(slots[i].key, vacant) { return nil }
                i = (i + 1) & slotMask
            }
            out[c] = UInt32(i)
        }
        return out
    }

    /// The hot loop. Returns false, with `pos` at the current group, on meeting an unknown name.
    @inline(never) func scanKnown(_ data: Data, _ pos: inout Lanes, _ rounds: UInt32) throws(Failure) -> Bool {
        @inline(__always) func set(_ x: UInt32) -> Bytes { _mm256_set1_epi32(Int32(bitPattern: x)) }
        @inline(__always) func pick(_ m: Bytes, _ a: Bytes, _ b: Bytes) -> Bytes { _mm256_blendv_epi8(b, a, m) }
        @inline(__always) func shr(_ a: Bytes, _ n: Int32) -> Bytes { _mm256_srli_epi32(a, n) }
        @inline(__always) func shl(_ a: Bytes, _ n: Int32) -> Bytes { _mm256_slli_epi32(a, n) }
        @inline(__always) func add(_ a: Bytes, _ b: Bytes) -> Bytes { _mm256_add_epi32(a, b) }
        @inline(__always) func sub(_ a: Bytes, _ b: Bytes) -> Bytes { _mm256_sub_epi32(a, b) }
        @inline(__always) func eq(_ a: Bytes, _ b: Bytes) -> Bytes { _mm256_cmpeq_epi32(a, b) }
        @inline(__always) func row(_ p: Int) -> (Int, Bytes) {
            let raw: Bytes = load(data, p)
            let n = first(raw, semicolon)
            return (n, nameKey(raw, n))
        }
        /// Words 0 (or 1) of four names.
        @inline(__always) func low(_ a: Bytes, _ b: Bytes, _ c: Bytes, _ d: Bytes) -> Bytes {
            low_halves(_mm256_unpacklo_epi64(a, b), _mm256_unpacklo_epi64(c, d))
        }
        @inline(__always) func high(_ a: Bytes, _ b: Bytes, _ c: Bytes, _ d: Bytes) -> Bytes {
            low_halves(_mm256_unpackhi_epi64(a, b), _mm256_unpackhi_epi64(c, d))
        }
        @inline(__always) func word(_ p: Int) -> Int64 { load(data, p) }
        let slots = self.slots, buffer = self.buffer
        let seeds = set(seed), byte = set(0xff), zero = _mm256_setzero_si256()
        var wrong = zero
        var known = true
        var (p0, p1, p2, p3) = (Int(pos[0]), Int(pos[1]), Int(pos[2]), Int(pos[3]))
        var (p4, p5, p6, p7) = (Int(pos[4]), Int(pos[5]), Int(pos[6]), Int(pos[7]))
        @inline(__always) func positions() -> Lanes {
            Lanes(UInt32(truncatingIfNeeded: p0), UInt32(truncatingIfNeeded: p1), UInt32(truncatingIfNeeded: p2), UInt32(truncatingIfNeeded: p3),
                  UInt32(truncatingIfNeeded: p4), UInt32(truncatingIfNeeded: p5), UInt32(truncatingIfNeeded: p6), UInt32(truncatingIfNeeded: p7))
        }
        var left = rounds
        while left > 0 {
            let (n0, k0) = row(p0), (n1, k1) = row(p1), (n2, k2) = row(p2), (n3, k3) = row(p3)
            let (n4, k4) = row(p4), (n5, k5) = row(p5), (n6, k6) = row(p6), (n7, k7) = row(p7)
            let x0 = low(k0, k1, k4, k5), y0 = low(k2, k3, k6, k7)
            let x1 = high(k0, k1, k4, k5), y1 = high(k2, k3, k6, k7)
            let lo = xor(even_lanes(x0, y0), even_lanes(x1, y1)), hi = xor(odd_lanes(x0, y0), odd_lanes(x1, y1))
            var homes = unsafeBitCast(shr(_mm256_mullo_epi32(xor(lo, shl(hi, 3)), seeds), Int32(hashShift)), to: Lanes.self)
            var s0 = slots + Int(homes[0]), s1 = slots + Int(homes[1]), s2 = slots + Int(homes[2]), s3 = slots + Int(homes[3])
            var s4 = slots + Int(homes[4]), s5 = slots + Int(homes[5]), s6 = slots + Int(homes[6]), s7 = slots + Int(homes[7])
            let diff0 = or(or(xor(s0.pointee.key, k0), xor(s1.pointee.key, k1)), or(xor(s2.pointee.key, k2), xor(s3.pointee.key, k3)))
            let diff1 = or(or(xor(s4.pointee.key, k4), xor(s5.pointee.key, k5)), or(xor(s6.pointee.key, k6), xor(s7.pointee.key, k7)))
            if !isZero(or(diff0, diff1)) {
                guard let found = lookupGroup(data, positions()) else { known = false; break }
                homes = found
                s0 = slots + Int(homes[0]); s1 = slots + Int(homes[1]); s2 = slots + Int(homes[2]); s3 = slots + Int(homes[3])
                s4 = slots + Int(homes[4]); s5 = slots + Int(homes[5]); s6 = slots + Int(homes[6]); s7 = slots + Int(homes[7])
            }
            p0 &+= n0; p1 &+= n1; p2 &+= n2; p3 &+= n3; p4 &+= n4; p5 &+= n5; p6 &+= n6; p7 &+= n7
            let x = _mm256_set_epi64x(word(p5), word(p4), word(p1), word(p0)), y = _mm256_set_epi64x(word(p7), word(p6), word(p3), word(p2))
            let a = even_lanes(x, y), b = odd_lanes(x, y)
            let neg = eq(and(shr(a, 8), byte), set(0x2d))
            let text = pick(neg, or(shr(a, 16), shl(b, 16)), or(shr(a, 8), shl(b, 24)))
            let brief = eq(and(text, set(0x1000)), zero)
            let v = xor(pick(brief, or(shl(text, 8), set(0x30)), text), set(0x302e_3030))
            let digits = and(v, set(0x0f00_0f0f))
            let line = pick(brief, shr(text, 24), pick(neg, shr(b, 16), shr(b, 8)))
            let bad = or(and(v, set(0xf0ff_f0f0)), and(add(digits, set(0x0600_0606)), set(0x1000_1010)))
            wrong = or(wrong, or(bad, and(xor(line, set(UInt32(newline))), byte)))
            let tens = _mm256_madd_epi16(and(digits, byte), set(100)), ones = _mm256_madd_epi16(and(shr(digits, 8), byte), set(10))
            let abs = add(add(tens, ones), shr(digits, 24))
            let base = set(UInt32(bias) | countOne)
            let raw = UnsafeMutableRawPointer(buffer)
            raw.storeBytes(of: pick(neg, sub(base, abs), add(base, abs)), as: Bytes.self)
            raw.storeBytes(of: sub(add(set(6), brief), neg), toByteOffset: 32, as: Bytes.self)
            p0 &+= Int(buffer[8]); p1 &+= Int(buffer[9]); p2 &+= Int(buffer[10]); p3 &+= Int(buffer[11])
            p4 &+= Int(buffer[12]); p5 &+= Int(buffer[13]); p6 &+= Int(buffer[14]); p7 &+= Int(buffer[15])
            s0.pointee.bump(buffer[0]); s1.pointee.bump(buffer[1]); s2.pointee.bump(buffer[2]); s3.pointee.bump(buffer[3])
            s4.pointee.bump(buffer[4]); s5.pointee.bump(buffer[5]); s6.pointee.bump(buffer[6]); s7.pointee.bump(buffer[7])
            left -= 1
        }
        pos = positions()
        if !isZero(wrong) { throw .malformedRow }
        return known
    }

    func scan(_ data: Data, _ start: Int, _ end: Int) throws(Failure) {
        var pos = Lanes(), stop = Lanes()
        var at = start
        for c in 0..<8 {
            pos[c] = UInt32(at)
            at = c == 7 ? end : max(at, nextRow(data, start + (end - start) * (c + 1) / 8, end))
            stop[c] = UInt32(at)
        }
        while true {
            var least = UInt32.max
            for c in 0..<8 { least = min(least, stop[c] - min(pos[c], stop[c])) }
            if least < shortRow { break }
            if try !scanKnown(data, &pos, least / shortRow) {
                for c in 0..<8 {
                    for _ in 0..<8 where pos[c] < stop[c] { pos[c] = UInt32(try step(data, Int(pos[c]))) }
                }
            }
        }
        for c in 0..<8 { while pos[c] < stop[c] { pos[c] = UInt32(try step(data, Int(pos[c]))) } }
    }

    func scanBlock(_ data: Data, _ have: Int, isFirst: Bool, last: Bool) throws(Failure) {
        let start = isFirst ? 0 : nextRow(data, 0, have)
        let end = last ? have : nextRow(data, core, have)
        if start > rowMax || (!last && end > core + rowMax) { throw .malformedRow }
        if start < end { try scan(data, start, end) }
        try reseed()
    }
}

final class Job: @unchecked Sendable {
    let fd: Int32, size: Int, blocks: Int
    let next = Atomic<Int>(0)
    var results: [Result<Table, Failure>?]

    init(fd: Int32, size: Int, blocks: Int, width: Int) {
        (self.fd, self.size, self.blocks) = (fd, size, blocks)
        results = Array(repeating: nil, count: width)
    }

    func work() throws(Failure) -> Table {
        let t = Table()
        var done = 0
        while true {
            let b = next.wrappingAdd(1, ordering: .relaxed).oldValue
            if b >= blocks { break }
            let from = b * core, rest = size - from, last = b + 1 == blocks
            if rest >= view {
                guard let map = mmap(nil, view, PROT_READ, MAP_PRIVATE, fd, from), map != MAP_FAILED else { throw .system(errno) }
                defer { munmap(map, view) }
                try t.scanBlock(map, view, isFirst: b == 0, last: last)
            } else {
                let tail = UnsafeMutableRawPointer.allocate(byteCount: view, alignment: 64)
                defer { tail.deallocate() }
                memset(tail, Int32(newline), view)
                var got = 0
                while got < rest {
                    let r = pread(fd, tail + got, rest - got, from + got)
                    if r < 0 && errno == EINTR { continue }
                    if r < 0 { throw .system(errno) }
                    if r == 0 { throw .fileShrank }
                    got += r
                }
                try t.scanBlock(tail, rest, isFirst: b == 0, last: last)
            }
            done += 1
            if done % drainBlocks == 0 { t.drain() }
        }
        t.drain()
        return t
    }
}

final class Start { let job: Job, body: @Sendable () -> Void; init(_ j: Job, _ b: @escaping @Sendable () -> Void) { job = j; body = b } }

func put(_ out: inout [UInt8], _ v: Int64) {
    if v < 0 { out.append(0x2d) }
    let a = v.magnitude
    out.append(contentsOf: String(a / 10).utf8)
    out.append(0x2e)
    out.append(UInt8(0x30 + a % 10))
}

func mean(_ sum: Int64, _ count: UInt64) -> Int64 {
    let (q, r) = (sum * 2 + Int64(count)).quotientAndRemainder(dividingBy: Int64(count) * 2)
    return r < 0 ? q - 1 : q
}

func run(_ path: String) throws(Failure) {
    let fd = open(path, O_RDONLY)
    var st = stat()
    if fd < 0 || fstat(fd, &st) != 0 { throw .system(errno) }
    let size = Int(st.st_size), blocks = (size + core - 1) / core
    var width = getenv("BLOOD_THREADS").flatMap { Int(String(cString: $0)) } ?? 0
    if width <= 0 { width = sysconf(Int32(_SC_NPROCESSORS_ONLN)) }
    width = min(width, blocks, 64)
    let job = Job(fd: fd, size: size, blocks: blocks, width: width)
    job.results.withUnsafeMutableBufferPointer { results in
        nonisolated(unsafe) let results = results
        let body: @Sendable (Int) -> Void = { w in
            do throws(Failure) { results[w] = .success(try job.work()) } catch {
                results[w] = .failure(error)
                job.next.store(blocks, ordering: .relaxed)  // stop the others from claiming more
            }
        }
        var threads: [pthread_t] = []
        for w in 1..<max(width, 1) {
            var t = pthread_t()
            let start = Unmanaged.passRetained(Start(job) { body(w) })
            let code = pthread_create(&t, nil, { Unmanaged<Start>.fromOpaque($0!).takeRetainedValue().body(); return nil }, start.toOpaque())
            precondition(code == 0, "cannot start a thread")
            threads.append(t)
        }
        if width > 0 { body(0) }
        for t in threads { pthread_join(t, nil) }
    }
    var all = NameTable()
    func tenths(_ v: UInt32) -> Int32 { Int32(v & (countOne - 1)) - bias }
    for r in job.results {
        let t = try r!.get()
        for i in t.used {
            let s = t.slots + Int(i)
            try all.add(UnsafeRawBufferPointer(start: s, count: first(s.pointee.key, semicolon)),
                        Agg(sum: s.pointee.sum, count: s.pointee.count, min: tenths(s.pointee.min), max: tenths(s.pointee.max)))
        }
        for r in t.names.rows {
            let name = Array(t.names.names[r.at..<r.at + r.len])
            let done: Result<Void, Failure> = name.withUnsafeBytes { p in
                do throws(Failure) { return .success(try all.add(p, r.agg)) } catch { return .failure(error) }
            }
            try done.get()
        }
    }
    let names = all.names
    all.rows.sort { names[$0.at..<$0.at + $0.len].lexicographicallyPrecedes(names[$1.at..<$1.at + $1.len]) }
    var out: [UInt8] = [0x7b]
    for (n, r) in all.rows.enumerated() {
        if n > 0 { out += [0x2c, 0x20] }
        out += names[r.at..<r.at + r.len]
        out.append(0x3d)
        put(&out, Int64(r.agg.min))
        out.append(0x2f)
        put(&out, mean(r.agg.sum, r.agg.count))
        out.append(0x2f)
        put(&out, Int64(r.agg.max))
    }
    out += [0x7d, newline]
    var at = 0
    while at < out.count {
        let r = out.withUnsafeBytes { write(1, $0.baseAddress! + at, out.count - at) }
        if r < 0 { throw .system(errno) }
        at += r
    }
}

@main enum Bloodline {
    static func main() {
        let path = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "measurements.txt"
        do throws(Failure) { try run(path) } catch {
            let text = if case .system(let code) = error { String(cString: strerror(code)) } else { "\(error)" }
            let line = "bloodline: \(path): \(text)\n"
            _ = line.withCString { write(2, $0, strlen($0)) }
            exit(2)
        }
    }
}
