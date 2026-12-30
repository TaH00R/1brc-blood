//! Zig port of blood/main.blood: same blocks, tables, hash, seed search, eight-lane loop and row
//! validation. See that file for why each step works. Built with ReleaseFast, which turns off
//! safety checks; ReleaseSafe also works. BLOOD_THREADS sets the worker count.
const std = @import("std");
const Allocator = std.mem.Allocator;
const linux = std.os.linux;

const Bytes = @Vector(32, u8);
const Lanes = @Vector(8, u32);
const Words = @Vector(4, u64);

const SPAN = 1 << 21;
const CORE = SPAN - 4096;
const VIEW = SPAN + 4096;
const SLOTS = 1 << 15;
const SLOT_MASK = SLOTS - 1;
const FIRST_SEED: u32 = 0x9e3779b1;
const HASH_SHIFT = 32 - 15;
const SHORT_ROW = 38;
const NAME_MAX = 100;
const ROW_MAX = 107;
const RESEED_TRIES = 200;
const BIAS = 1000;
const COUNT_ONE: u32 = 1 << 31;
const DRAIN_BLOCKS = 2;

const KEEP: [72]u8 = @as([33]u8, @splat(0xff)) ++ @as([39]u8, @splat(0));
const VACANT: Bytes = @splat(';');

const Slot = struct {
    key: Bytes align(64) = VACANT,
    acc: u64 = 0,
    sum: i64 = 0,
    count: u64 = 0,
    min: u32 = std.math.maxInt(u32),
    max: u32 = 0,
};

const Agg = struct { sum: i64, count: u64, min: i32, max: i32 };
const Name = struct { hash: u64, at: usize, len: usize, agg: Agg };
const Error = error{ MalformedRow, TooManyNames, FileShrank, ReadFailed, MapFailed } || Allocator.Error;

inline fn load(data: [*]const u8, at: usize) Bytes {
    return data[at..][0..32].*;
}
inline fn load64(data: [*]const u8, at: usize) u64 {
    return @bitCast(data[at..][0..8].*);
}
/// Index of the first `c` in `v`, or 32.
inline fn first(v: Bytes, c: u8) u32 {
    return @ctz(@as(u32, @bitCast(v == @as(Bytes, @splat(c)))));
}
inline fn nameKey(raw: Bytes, len: u32) Bytes {
    return raw & load(&KEEP, 32 - len);
}
inline fn same(a: Bytes, b: Bytes) bool {
    return @reduce(.And, a == b);
}

inline fn parseValue(w: u64) struct { i32, usize } {
    const dot: u32 = @ctz(~w & 0x10101000);
    const sign = @as(i64, @bitCast(~w << 59)) >> 63;
    const digits = ((w & ~(@as(u64, @bitCast(sign)) & 0xff)) << @truncate(28 -% dot)) & 0x0f000f0f00;
    const abs: i64 = @intCast((digits *% 0x640a0001 >> 32) & 0x3ff);
    return .{ @intCast((abs ^ sign) - sign), (dot >> 3) + 3 };
}

fn valueOk(w: u64) bool {
    const u = if (w & 0xff == '-') w >> 8 else w;
    const x = (if (u & 0x1000 == 0) (u << 8) | 0x30 else u) ^ 0x0a302e3030;
    return (x & 0xfff0fff0f0) | (((x & 0x0f000f0f) + 0x06000606) & 0x10001010) == 0;
}

inline fn hashName(key: Bytes, seed: u32) usize {
    const words: Words = @bitCast(key);
    const word = words[0] ^ words[1];
    return ((@as(u32, @truncate(word)) ^ (@as(u32, @truncate(word >> 32)) << 3)) *% seed) >> HASH_SHIFT;
}

inline fn bump(s: *Slot, v: u32) void {
    s.acc +%= v;
    if (v < s.min) s.min = v;
    if (v > s.max) s.max = v;
}

/// Names of any length, used for long names and for the final merge.
const NameTable = struct {
    index: []u32 = &.{},
    rows: std.ArrayList(Name) = .empty,
    names: std.ArrayList(u8) = .empty,

    fn text(t: *const NameTable, r: Name) []const u8 {
        return t.names.items[r.at..][0..r.len];
    }

    inline fn mix(hash: u64, word: u64) u64 {
        const h = (hash ^ word) *% 0x9e3779b97f4a7c15;
        return h ^ (h >> 32);
    }

    fn add(t: *NameTable, gpa: Allocator, name: []const u8, a: Agg) Error!void {
        if (t.index.len == 0) {
            t.index = try gpa.alloc(u32, SLOTS);
            @memset(t.index, 0);
        }
        var hash: u64 = name.len;
        var w: usize = 0;
        while (w + 8 <= name.len) : (w += 8) hash = mix(hash, load64(name.ptr, w));
        if (w < name.len) {
            var tail: [8]u8 = @splat(0);
            if (w > 0) tail = name[name.len - 8 ..][0..8].* else @memcpy(tail[0..name.len], name);
            hash = mix(hash, @bitCast(tail));
        }
        var i: usize = @truncate(hash & SLOT_MASK);
        while (t.index[i] != 0) : (i = (i + 1) & SLOT_MASK) {
            const r = &t.rows.items[t.index[i] - 1];
            if (r.hash == hash and std.mem.eql(u8, t.text(r.*), name)) {
                r.agg.sum += a.sum;
                r.agg.count += a.count;
                r.agg.min = @min(r.agg.min, a.min);
                r.agg.max = @max(r.agg.max, a.max);
                return;
            }
        }
        if (t.rows.items.len + 1 >= SLOTS) return error.TooManyNames;
        try t.rows.append(gpa, .{ .hash = hash, .at = t.names.items.len, .len = name.len, .agg = a });
        try t.names.appendSlice(gpa, name);
        t.index[i] = @intCast(t.rows.items.len);
    }
};

fn nextRow(data: [*]const u8, at: usize, end: usize) usize {
    if (at >= end) return end;
    return if (std.mem.findScalar(u8, data[at..end], '\n')) |n| at + n + 1 else end;
}

/// The low and high halves of eight words, one lane per word.
inline fn halves(x: Words, y: Words) [2]Lanes {
    const a: Lanes = @bitCast(x);
    const b: Lanes = @bitCast(y);
    return .{
        @shuffle(u32, a, b, [8]i32{ 0, 2, ~@as(i32, 0), ~@as(i32, 2), 4, 6, ~@as(i32, 4), ~@as(i32, 6) }),
        @shuffle(u32, a, b, [8]i32{ 1, 3, ~@as(i32, 1), ~@as(i32, 3), 5, 7, ~@as(i32, 5), ~@as(i32, 7) }),
    };
}

inline fn splat(x: u32) Lanes {
    return @splat(x);
}
inline fn shl(v: Lanes, comptime n: u5) Lanes {
    return v << @splat(n);
}
inline fn shr(v: Lanes, comptime n: u5) Lanes {
    return v >> @splat(n);
}
/// Products of single digits fit in 16 bits, and 16-bit multiplies are cheaper.
inline fn times(digit: Lanes, comptime by: u16) Lanes {
    return @bitCast(@as(@Vector(16, u16), @bitCast(digit)) *% @as(@Vector(16, u16), @splat(by)));
}
inline fn select(m: @Vector(8, bool), a: Lanes, b: Lanes) Lanes {
    return @select(u32, m, a, b);
}

const Table = struct {
    gpa: Allocator,
    slots: []Slot,
    used: std.ArrayList(u32) = .empty,
    names: NameTable = .{},
    seed: u32 = FIRST_SEED,
    displaced: usize = 0,
    reseeded_at: usize = 0,

    fn init(gpa: Allocator) Error!Table {
        const slots = try gpa.alloc(Slot, SLOTS);
        @memset(slots, .{});
        return .{ .gpa = gpa, .slots = slots };
    }

    fn findSlot(t: *Table, key: Bytes, home: usize) Error!usize {
        var i = home;
        while (true) : (i = (i + 1) & SLOT_MASK) {
            if (same(t.slots[i].key, key)) return i;
            if (same(t.slots[i].key, VACANT)) {
                if (t.used.items.len + 1 >= SLOTS) return error.TooManyNames;
                t.slots[i].key = key;
                try t.used.append(t.gpa, @intCast(i));
                t.displaced += @intFromBool(i != home);
                return i;
            }
        }
    }

    /// Aggregates one row without assumptions about its name; returns the next row.
    fn step(t: *Table, data: [*]const u8, at: usize) Error!usize {
        const raw = load(data, at);
        const len = first(raw, ';');
        if (len < 32) {
            const w = load64(data, at + len + 1);
            if (len == 0 or first(raw, '\n') < len or !valueOk(w)) return error.MalformedRow;
            const key = nameKey(raw, len);
            const value, const skip = parseValue(w);
            const i = try t.findSlot(key, hashName(key, t.seed));
            bump(&t.slots[i], @as(u32, @intCast(value + BIAS)) | COUNT_ONE);
            return at + len + 1 + skip;
        }
        // One pass finds the ';' and any newline before it.
        var semi = at;
        var chunk = raw;
        const bad = while (true) {
            const n = first(chunk, ';');
            const line = first(chunk, '\n');
            if (n < 32 or line < 32 or semi - at > NAME_MAX) {
                semi += n;
                break line < n;
            }
            semi += 32;
            chunk = load(data, semi);
        };
        const name = data[at..semi];
        if (bad or name.len > NAME_MAX or !valueOk(load64(data, semi + 1))) return error.MalformedRow;
        const v, const skip = parseValue(load64(data, semi + 1));
        try t.names.add(t.gpa, name, .{ .sum = v, .count = 1, .min = v, .max = v });
        return semi + 1 + skip;
    }

    fn drain(t: *Table) void {
        for (t.used.items) |i| {
            const s = &t.slots[i];
            const count = s.acc >> 31;
            s.count += count;
            s.sum += @as(i64, @intCast(s.acc & (COUNT_ONE - 1))) - @as(i64, @intCast(count)) * BIAS;
            s.acc = 0;
        }
    }

    fn reseed(t: *Table) Error!void {
        if (t.displaced == 0 or t.used.items.len < t.reseeded_at * 2) return;
        t.reseeded_at = t.used.items.len;
        t.drain();
        const rows = try t.gpa.alloc(Slot, t.used.items.len);
        defer t.gpa.free(rows);
        for (rows, t.used.items) |*r, i| {
            r.* = t.slots[i];
            t.slots[i] = .{};
        }
        const owner = try t.gpa.alloc(u32, SLOTS);
        defer t.gpa.free(owner);
        @memset(owner, 0);
        var best = t.seed;
        var next = FIRST_SEED;
        var fewest: usize = std.math.maxInt(usize);
        for (1..RESEED_TRIES + 1) |round| {
            var clashes: usize = 0;
            for (rows) |r| {
                const i = hashName(r.key, next);
                clashes += @intFromBool(owner[i] == round);
                owner[i] = @intCast(round);
            }
            if (clashes < fewest) {
                fewest = clashes;
                best = next;
            }
            if (fewest == 0 or (round >= 8 and fewest > 16)) break;
            next = next *% 0x915f77f5 +% 2;
        }
        t.seed = best;
        t.displaced = 0;
        t.used.clearRetainingCapacity();
        for (rows) |r| t.slots[try t.findSlot(r.key, hashName(r.key, best))] = r;
    }

    noinline fn lookupGroup(t: *const Table, data: [*]const u8, at: *const [8]usize) ?[8]u32 {
        var out: [8]u32 = undefined;
        for (&out, at) |*o, p| {
            const raw = load(data, p);
            const len = first(raw, ';');
            if (len == 32) return null;
            const key = nameKey(raw, len);
            var i = hashName(key, t.seed);
            while (!same(t.slots[i].key, key)) : (i = (i + 1) & SLOT_MASK) {
                if (same(t.slots[i].key, VACANT)) return null;
            }
            o.* = @intCast(i);
        }
        return out;
    }

    /// The hot loop. Returns false, with `pos` at the current group, on meeting an unknown name.
    noinline fn scanKnown(t: *Table, data: [*]const u8, pos: *[8]u32, rounds: u32) Error!bool {
        const zero = splat(0);
        const byte = splat(0xff);
        const seeds = splat(t.seed);
        const table = t.slots.ptr;
        var wrong = zero;
        // Wide positions: with 32 bits LLVM packs these sums into vectors, which costs more.
        var p: [8]usize = undefined;
        for (&p, pos) |*wide, narrow| wide.* = narrow;
        defer for (p, pos) |wide, *narrow| {
            narrow.* = @intCast(wide);
        };
        var n: [8]u32 = undefined;
        var value: [8]u32 align(32) = undefined;
        var skip: [8]u32 align(32) = undefined;
        var known = true;
        for (0..rounds) |_| {
            var k: [8]Bytes = undefined;
            var w: [8]Words = undefined;
            inline for (0..8) |c| {
                const raw = load(data, p[c]);
                n[c] = first(raw, ';');
                k[c] = nameKey(raw, n[c]);
                w[c] = @bitCast(k[c]);
            }
            const lo, const hi = halves(.{ w[0][0], w[1][0], w[4][0], w[5][0] }, .{ w[2][0], w[3][0], w[6][0], w[7][0] });
            const lo2, const hi2 = halves(.{ w[0][1], w[1][1], w[4][1], w[5][1] }, .{ w[2][1], w[3][1], w[6][1], w[7][1] });
            const homes = shr((lo ^ lo2 ^ shl(hi ^ hi2, 3)) *% seeds, HASH_SHIFT);
            var i: [8]u32 = homes;
            var diff: Bytes = @splat(0);
            inline for (0..8) |c| diff |= table[i[c]].key ^ k[c];
            if (!same(diff, @splat(0))) {
                @branchHint(.unlikely);
                i = t.lookupGroup(data, &p) orelse {
                    known = false;
                    break;
                };
            }
            var v8: [8]u64 = undefined;
            inline for (0..8) |c| v8[c] = load64(data, p[c] + n[c]);
            const a, const b = halves(.{ v8[0], v8[1], v8[4], v8[5] }, .{ v8[2], v8[3], v8[6], v8[7] });
            const neg = (shr(a, 8) & byte) == splat('-');
            const text = select(neg, shr(a, 16) | shl(b, 16), shr(a, 8) | shl(b, 24));
            const brief = (text & splat(0x1000)) == zero;
            const v = select(brief, shl(text, 8) | splat(0x30), text) ^ splat(0x302e3030);
            const digits = v & splat(0x0f000f0f);
            const line = select(brief, shr(text, 24), select(neg, shr(b, 16), shr(b, 8)));
            wrong |= (v & splat(0xf0fff0f0)) | ((digits +% splat(0x06000606)) & splat(0x10001010)) | ((line ^ splat('\n')) & byte);
            const abs = times(digits & byte, 100) +% times(shr(digits, 8) & byte, 10) +% shr(digits, 24);
            const bias = splat(BIAS | COUNT_ONE);
            value = select(neg, bias -% abs, bias +% abs);
            skip = splat(5) +% select(neg, splat(1), zero) +% select(brief, zero, splat(1));
            // Keep the compiler from turning the loads below back into lane extracts.
            asm volatile (""
                :
                : [v] "r" (&value),
                  [s] "r" (&skip),
                : .{ .memory = true });
            inline for (0..8) |c| p[c] = p[c] +% n[c] +% @as(usize, skip[c]);
            inline for (0..8) |c| bump(&table[i[c]], value[c]);
        }
        if (@reduce(.Or, wrong) != 0) return error.MalformedRow;
        return known;
    }

    fn scan(t: *Table, data: [*]const u8, start: usize, end: usize) Error!void {
        var pos: [8]u32 = undefined;
        var stop: [8]u32 = undefined;
        var at = start;
        for (0..8) |c| {
            pos[c] = @intCast(at);
            at = if (c == 7) end else @max(at, nextRow(data, start + (end - start) * (c + 1) / 8, end));
            stop[c] = @intCast(at);
        }
        while (true) {
            const least = @reduce(.Min, @as(Lanes, stop) -| @as(Lanes, pos));
            if (least < SHORT_ROW) break;
            if (!try t.scanKnown(data, &pos, least / SHORT_ROW)) {
                for (&pos, stop) |*p, s| {
                    var r: u32 = 0;
                    while (r < 8 and p.* < s) : (r += 1) p.* = @intCast(try t.step(data, p.*));
                }
            }
        }
        for (&pos, stop) |*p, s| {
            while (p.* < s) p.* = @intCast(try t.step(data, p.*));
        }
    }

    fn scanBlock(t: *Table, data: [*]const u8, have: usize, is_first: bool, last: bool) Error!void {
        const start = if (is_first) 0 else nextRow(data, 0, have);
        const end = if (last) have else nextRow(data, CORE, have);
        if (start > ROW_MAX or (!last and end > CORE + ROW_MAX)) return error.MalformedRow;
        if (start < end) try t.scan(data, start, end);
        try t.reseed();
    }
};

const Job = struct {
    gpa: Allocator,
    fd: linux.fd_t,
    len: usize,
    blocks: usize,
    next: std.atomic.Value(usize) = .init(0),

    fn run(job: *Job, out: *Error!Table) void {
        out.* = job.work();
        // A failed worker also stops the others from claiming more blocks.
        if (out.*) |_| {} else |_| job.next.store(job.blocks, .monotonic);
    }

    fn work(job: *Job) Error!Table {
        var t: Table = try .init(job.gpa);
        var done: usize = 0;
        while (true) {
            const b = job.next.fetchAdd(1, .monotonic);
            if (b >= job.blocks) break;
            const from = b * CORE;
            const rest = job.len - from;
            const last = b + 1 == job.blocks;
            if (rest >= VIEW) {
                const map = std.posix.mmap(null, VIEW, .{ .READ = true }, .{ .TYPE = .PRIVATE }, job.fd, from) catch return error.MapFailed;
                defer std.posix.munmap(map);
                try t.scanBlock(map.ptr, VIEW, b == 0, last);
            } else {
                const tail = try job.gpa.alloc(u8, VIEW);
                defer job.gpa.free(tail);
                @memset(tail, '\n');
                var got: usize = 0;
                while (got < rest) {
                    const r = linux.pread(job.fd, tail[got..].ptr, rest - got, @intCast(from + got));
                    switch (linux.errno(r)) {
                        .SUCCESS => {},
                        .INTR => continue,
                        else => return error.ReadFailed,
                    }
                    if (r == 0) return error.FileShrank;
                    got += r;
                }
                try t.scanBlock(tail.ptr, rest, b == 0, last);
            }
            done += 1;
            if (done % DRAIN_BLOCKS == 0) t.drain();
        }
        t.drain();
        return t;
    }
};

fn put(gpa: Allocator, out: *std.ArrayList(u8), v: i64) !void {
    const a = @abs(v);
    try out.print(gpa, "{s}{d}.{d}", .{ if (v < 0) "-" else "", a / 10, a % 10 });
}

fn tenths(v: u32) i32 {
    return @as(i32, @intCast(v & (COUNT_ONE - 1))) - BIAS;
}

fn run(init: std.process.Init, path: []const u8) !void {
    const gpa = std.heap.smp_allocator;
    const io = init.io;
    const file = try std.Io.Dir.cwd().openFile(io, path, .{});
    const len: usize = @intCast(try file.length(io));
    var job: Job = .{ .gpa = gpa, .fd = file.handle, .len = len, .blocks = (len + CORE - 1) / CORE };
    var width: usize = 0;
    if (init.environ_map.get("BLOOD_THREADS")) |s| width = std.fmt.parseInt(usize, s, 10) catch 0;
    if (width == 0) width = std.Thread.getCpuCount() catch 1;
    width = @min(width, job.blocks, 64);
    var tables: [64]Error!Table = undefined;
    var threads: [64]std.Thread = undefined;
    for (1..@max(width, 1)) |w| threads[w] = try std.Thread.spawn(.{}, Job.run, .{ &job, &tables[w] });
    if (width > 0) job.run(&tables[0]);
    for (1..@max(width, 1)) |w| threads[w].join();

    var all: NameTable = .{};
    for (tables[0..width]) |result| {
        const t = try result;
        for (t.used.items) |i| {
            const s = &t.slots[i];
            const key: [32]u8 = s.key;
            try all.add(gpa, key[0..first(s.key, ';')], .{ .sum = s.sum, .count = s.count, .min = tenths(s.min), .max = tenths(s.max) });
        }
        for (t.names.rows.items) |r| try all.add(gpa, t.names.text(r), r.agg);
    }
    std.mem.sortUnstable(Name, all.rows.items, &all, struct {
        fn less(t: *const NameTable, a: Name, b: Name) bool {
            return std.mem.lessThan(u8, t.text(a), t.text(b));
        }
    }.less);
    var out: std.ArrayList(u8) = .empty;
    try out.append(gpa, '{');
    for (all.rows.items, 0..) |r, n| {
        if (n > 0) try out.appendSlice(gpa, ", ");
        try out.appendSlice(gpa, all.text(r));
        try out.append(gpa, '=');
        try put(gpa, &out, r.agg.min);
        try out.append(gpa, '/');
        const count: i64 = @intCast(r.agg.count);
        try put(gpa, &out, @divFloor(r.agg.sum * 2 + count, count * 2));
        try out.append(gpa, '/');
        try put(gpa, &out, r.agg.max);
    }
    try out.appendSlice(gpa, "}\n");
    try std.Io.File.stdout().writeStreamingAll(io, out.items);
}

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const path: []const u8 = if (args.len > 1) args[1] else "measurements.txt";
    run(init, path) catch |e| {
        std.debug.print("bloodline: {s}: {t}\n", .{ path, e });
        std.process.exit(2);
    };
}
