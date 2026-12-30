// Odin port of blood/main.blood: same blocks, tables, hash, seed search, eight-lane loop and row
// validation. See that file for why each step works. The scanning code uses unchecked pointers.
// BLOOD_THREADS sets the worker count, as for the Blood program.
package bloodline

import "base:intrinsics"
import "core:bytes"
import "core:fmt"
import "core:math/bits"
import "core:os"
import "core:simd"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:sys/linux"
import "core:thread"

Bytes :: #simd[32]u8
Lanes :: #simd[8]u32
Words :: #simd[4]u64

SPAN :: 1 << 21
CORE :: SPAN - 4096
VIEW :: SPAN + 4096
SLOTS :: 1 << 15
SLOT_MASK :: SLOTS - 1
FIRST_SEED :: u32(0x9e3779b1)
HASH_SHIFT :: 32 - 15
SHORT_ROW :: 38
NAME_MAX :: 100
ROW_MAX :: 107
RESEED_TRIES :: 200
BIAS :: 1000
COUNT_ONE :: u32(1) << 31
DRAIN_BLOCKS :: 2
VACANT :: Bytes(';')

@(rodata)
KEEP := [72]u8{0 ..= 32 = 0xff, 33 ..= 71 = 0}

Slot :: struct #align (64) {
	key:      Bytes,
	acc:      u64,
	sum:      i64,
	count:    u64,
	min, max: u32,
}

Agg :: struct {
	sum:      i64,
	count:    u64,
	min, max: i32,
}

Name :: struct {
	hash: u64,
	text: string,
	agg:  Agg,
}

Error :: enum {
	None,
	Malformed_Row,
	Too_Many_Names,
	Map_Failed,
	Read_Failed,
	Open_Failed,
	Write_Failed,
}

load :: #force_inline proc "contextless" ($T: typeid, data: [^]u8, at: $I) -> T {
	return intrinsics.unaligned_load(cast(^T)&data[at])
}

// Index of the first `c` in `v`, or 32.
first :: #force_inline proc "contextless" (v: Bytes, c: u8) -> u32 {
	eq := simd.lanes_eq(v, Bytes(c))
	return intrinsics.count_trailing_zeros(transmute(u32)simd.extract_msbs(eq))
}

name_key :: #force_inline proc "contextless" (raw: Bytes, len: u32) -> Bytes {
	return simd.bit_and(raw, load(Bytes, raw_data(KEEP[:]), 32 - len))
}

is_zero :: #force_inline proc "contextless" (v: Bytes) -> bool {
	return simd.reduce_or(transmute(Words)v) == 0
}

same :: #force_inline proc "contextless" (a, b: Bytes) -> bool {
	return is_zero(simd.bit_xor(a, b))
}

parse_value :: #force_inline proc "contextless" (w: u64) -> (i32, u64) {
	dot := intrinsics.count_trailing_zeros(~w & 0x10101000)
	sign := i64(~w << 59) >> 63
	digits := ((w & ~(u64(sign) & 0xff)) << ((28 - dot) & 63)) & 0x0f000f0f00
	abs := i64((digits * 0x640a0001 >> 32) & 0x3ff)
	return i32((abs ~ sign) - sign), (dot >> 3) + 3
}

value_ok :: proc "contextless" (w: u64) -> bool {
	u := w >> 8 if w & 0xff == '-' else w
	x := ((u << 8 | 0x30) if u & 0x1000 == 0 else u) ~ 0x0a302e3030
	return (x & 0xfff0fff0f0) | (((x & 0x0f000f0f) + 0x06000606) & 0x10001010) == 0
}

hash_name :: #force_inline proc "contextless" (key: Bytes, seed: u32) -> u32 {
	words := transmute(Words)key
	word := simd.extract(words, 0) ~ simd.extract(words, 1)
	return ((u32(word) ~ (u32(word >> 32) << 3)) * seed) >> HASH_SHIFT
}

bump :: #force_inline proc "contextless" (s: ^Slot, v: u32) {
	s.acc += u64(v)
	if v < s.min do s.min = v
	if v > s.max do s.max = v
}

free_slot :: proc "contextless" () -> Slot {
	return {key = VACANT, min = max(u32)}
}

// Names of any length, used for long names and for the final merge.
Name_Table :: struct {
	index: []u32,
	rows:  [dynamic]Name,
}

mix :: #force_inline proc "contextless" (hash, word: u64) -> u64 {
	h := (hash ~ word) * 0x9e3779b97f4a7c15
	return h ~ (h >> 32)
}

add_name :: proc(t: ^Name_Table, text: string, a: Agg) -> Error {
	if t.index == nil do t.index = make([]u32, SLOTS)
	hash := u64(len(text))
	data, at := raw_data(text), 0
	for ; at + 8 <= len(text); at += 8 do hash = mix(hash, load(u64, data, at))
	if at < len(text) {
		word: [8]u8
		if at > 0 do word = load([8]u8, data, len(text) - 8)
		else do copy(word[:], text)
		hash = mix(hash, transmute(u64)word)
	}
	i := hash & SLOT_MASK
	for ; t.index[i] != 0; i = (i + 1) & SLOT_MASK {
		r := &t.rows[t.index[i] - 1]
		if r.hash == hash && r.text == text {
			r.agg = {r.agg.sum + a.sum, r.agg.count + a.count, min(r.agg.min, a.min), max(r.agg.max, a.max)}
			return .None
		}
	}
	if len(t.rows) + 1 >= SLOTS do return .Too_Many_Names
	append(&t.rows, Name{hash, strings.clone(text), a})
	t.index[i] = u32(len(t.rows))
	return .None
}

Table :: struct {
	slots:                  [^]Slot,
	used:                   [dynamic]u32,
	names:                  Name_Table,
	seed:                   u32,
	displaced, reseeded_at: int,
}

find_slot :: proc(t: ^Table, key: Bytes, home: u32) -> (u32, Error) {
	for i := home;; i = (i + 1) & SLOT_MASK {
		if same(t.slots[i].key, key) do return i, .None
		if same(t.slots[i].key, VACANT) {
			if len(t.used) + 1 >= SLOTS do return 0, .Too_Many_Names
			t.slots[i].key = key
			append(&t.used, i)
			if i != home do t.displaced += 1
			return i, .None
		}
	}
}

// Aggregates one row without assumptions about its name; returns the next row.
step :: proc(t: ^Table, data: [^]u8, at: u64) -> (next: u64, err: Error) {
	raw := load(Bytes, data, at)
	n := first(raw, ';')
	if n < 32 {
		w := load(u64, data, at + u64(n) + 1)
		if n == 0 || first(raw, '\n') < n || !value_ok(w) do return 0, .Malformed_Row
		key := name_key(raw, n)
		i := find_slot(t, key, hash_name(key, t.seed)) or_return
		value, skip := parse_value(w)
		bump(&t.slots[i], u32(value + BIAS) | COUNT_ONE)
		return at + u64(n) + 1 + skip, .None
	}
	// One pass finds the ';' and any newline before it.
	len: u64
	for {
		semi, line := first(raw, ';'), first(raw, '\n')
		if semi < 32 || line < 32 || len > NAME_MAX {
			if line < semi do return 0, .Malformed_Row
			len += u64(semi)
			break
		}
		len += 32
		raw = load(Bytes, data, at + len)
	}
	if len > NAME_MAX do return 0, .Malformed_Row
	w := load(u64, data, at + len + 1)
	if !value_ok(w) do return 0, .Malformed_Row
	v, skip := parse_value(w)
	add_name(&t.names, string(data[at:][:len]), {i64(v), 1, v, v}) or_return
	return at + len + 1 + skip, .None
}

drain :: proc(t: ^Table) {
	for i in t.used {
		s := &t.slots[i]
		count := s.acc >> 31
		s.count += count
		s.sum += i64(s.acc & u64(COUNT_ONE - 1)) - i64(count) * BIAS
		s.acc = 0
	}
}

reseed :: proc(t: ^Table) -> Error {
	if t.displaced == 0 || len(t.used) < t.reseeded_at * 2 do return .None
	t.reseeded_at = len(t.used)
	drain(t)
	rows := make([]Slot, len(t.used))
	defer delete(rows)
	for i, n in t.used {
		rows[n] = t.slots[i]
		t.slots[i] = free_slot()
	}
	owner := make([]u32, SLOTS)
	defer delete(owner)
	best, seed, fewest := t.seed, FIRST_SEED, max(int)
	for round in u32(1) ..= RESEED_TRIES {
		clashes := 0
		for &r in rows {
			i := hash_name(r.key, seed)
			if owner[i] == round do clashes += 1
			owner[i] = round
		}
		if clashes < fewest do fewest, best = clashes, seed
		if fewest == 0 || (round >= 8 && fewest > 16) do break
		seed = seed * 0x915f77f5 + 2
	}
	t.seed = best
	t.displaced = 0
	clear(&t.used)
	for &r in rows do t.slots[find_slot(t, r.key, hash_name(r.key, best)) or_return] = r
	return .None
}

@(cold)
lookup_group :: #force_no_inline proc "contextless" (t: ^Table, data: [^]u8, at: [8]u32) -> (out: [8]u32, ok: bool) {
	for p, c in at {
		raw := load(Bytes, data, p)
		n := first(raw, ';')
		if n == 32 do return
		key := name_key(raw, n)
		i := hash_name(key, t.seed)
		for !same(t.slots[i].key, key) {
			if same(t.slots[i].key, VACANT) do return
			i = (i + 1) & SLOT_MASK
		}
		out[c] = i
	}
	return out, true
}

// The low and high halves of eight words, one lane per word.
halves :: #force_inline proc "contextless" (x, y: Words) -> (Lanes, Lanes) {
	a, b := transmute(Lanes)x, transmute(Lanes)y
	return simd.shuffle(a, b, 0, 2, 8, 10, 4, 6, 12, 14), simd.shuffle(a, b, 1, 3, 9, 11, 5, 7, 13, 15)
}

shl :: #force_inline proc "contextless" (v: Lanes, $N: u32) -> Lanes {return simd.shl(v, Lanes(N))}
shr :: #force_inline proc "contextless" (v: Lanes, $N: u32) -> Lanes {return simd.shr(v, Lanes(N))}

// The hot loop. Returns false, with `pos` at the current group, on meeting an unknown name.
scan_known :: #force_no_inline proc "contextless" (t: ^Table, data: [^]u8, pos: ^[8]u32, rounds: u32) -> (known: bool, err: Error) #no_bounds_check {
	LOW :: Lanes(0xff)
	table := t.slots
	seeds := Lanes(t.seed)
	wrong: Lanes
	p := pos^
	n: [8]u32 = ---
	k: [8]Bytes = ---
	value, skip: Lanes
	known = true
	for _ in 0 ..< rounds {
		#unroll for c in 0 ..< 8 {
			raw := load(Bytes, data, p[c])
			n[c] = first(raw, ';')
			k[c] = name_key(raw, n[c])
		}
		gather :: #force_inline proc "contextless" (a, b, c, d: Bytes) -> (Words, Words) {
			x, y := transmute(Words)a, transmute(Words)b
			z, w := transmute(Words)c, transmute(Words)d
			return simd.shuffle(simd.shuffle(x, y, 0, 4, 0, 4), simd.shuffle(z, w, 0, 4, 0, 4), 0, 1, 4, 5),
				simd.shuffle(simd.shuffle(x, y, 1, 5, 1, 5), simd.shuffle(z, w, 1, 5, 1, 5), 0, 1, 4, 5)
		}
		x0, x1 := gather(k[0], k[1], k[4], k[5])
		y0, y1 := gather(k[2], k[3], k[6], k[7])
		lo, hi := halves(x0, y0)
		lo2, hi2 := halves(x1, y1)
		i := simd.to_array(shr((lo ~ lo2 ~ shl(hi ~ hi2, 3)) * seeds, HASH_SHIFT))
		diff: Bytes
		#unroll for c in 0 ..< 8 {
			diff |= table[i[c]].key ~ k[c]
		}
		if intrinsics.expect(!is_zero(diff), false) {
			i, known = lookup_group(t, data, p)
			if !known do break
		}
		v8: [8]u64 = ---
		#unroll for c in 0 ..< 8 {
			v8[c] = load(u64, data, p[c] + n[c])
		}
		a, b := halves(Words{v8[0], v8[1], v8[4], v8[5]}, Words{v8[2], v8[3], v8[6], v8[7]})
		neg := simd.lanes_eq(shr(a, 8) & LOW, Lanes('-'))
		text := simd.select(neg, shr(a, 16) | shl(b, 16), shr(a, 8) | shl(b, 24))
		brief := simd.lanes_eq(text & Lanes(0x1000), Lanes(0))
		v := simd.select(brief, shl(text, 8) | Lanes(0x30), text) ~ Lanes(0x302e3030)
		digits := v & Lanes(0x0f000f0f)
		line := simd.select(brief, shr(text, 24), simd.select(neg, shr(b, 16), shr(b, 8)))
		wrong |= (v & Lanes(0xf0fff0f0)) | ((digits + Lanes(0x06000606)) & Lanes(0x10001010)) | ((line ~ Lanes('\n')) & LOW)
		abs := (digits & LOW) * Lanes(100) + (shr(digits, 8) & LOW) * Lanes(10) + shr(digits, 24)
		bias := Lanes(BIAS | COUNT_ONE)
		value = simd.select(neg, bias - abs, bias + abs)
		skip = Lanes(6) + brief - neg
		// Volatile loads keep the compiler from turning these into lane extracts.
		values, skips := cast(^[8]u32)&value, cast(^[8]u32)&skip
		#unroll for c in 0 ..< 8 {
			p[c] += n[c] + intrinsics.volatile_load(&skips[c])
		}
		#unroll for c in 0 ..< 8 {
			bump(&table[i[c]], intrinsics.volatile_load(&values[c]))
		}
	}
	pos^ = p
	if simd.reduce_or(wrong) != 0 do err = .Malformed_Row
	return
}

next_row :: proc(data: [^]u8, at, end: u64) -> u64 {
	if at >= end do return end
	n := bytes.index_byte(data[at:end], '\n')
	return at + u64(n) + 1 if n >= 0 else end
}

scan :: proc(t: ^Table, data: [^]u8, start, end: u64) -> Error {
	pos, stop: [8]u32
	at := start
	for c in u64(0) ..< 8 {
		pos[c] = u32(at)
		at = end if c == 7 else max(at, next_row(data, start + (end - start) * (c + 1) / 8, end))
		stop[c] = u32(at)
	}
	for {
		least := max(u32)
		for c in 0 ..< 8 do least = min(least, stop[c] - min(pos[c], stop[c]))
		if least < SHORT_ROW do break
		if !(scan_known(t, data, &pos, least / SHORT_ROW) or_return) {
			for c in 0 ..< 8 {
				for r := 0; r < 8 && pos[c] < stop[c]; r += 1 do pos[c] = u32(step(t, data, u64(pos[c])) or_return)
			}
		}
	}
	for c in 0 ..< 8 {
		for pos[c] < stop[c] do pos[c] = u32(step(t, data, u64(pos[c])) or_return)
	}
	return .None
}

scan_block :: proc(t: ^Table, data: [^]u8, have: u64, is_first, last: bool) -> Error {
	start := 0 if is_first else next_row(data, 0, have)
	end := have if last else next_row(data, CORE, have)
	if start > ROW_MAX || (!last && end > CORE + ROW_MAX) do return .Malformed_Row
	if start < end do scan(t, data, start, end) or_return
	return reseed(t)
}

Job :: struct {
	fd:          linux.Fd,
	len, blocks: u64,
	next:        ^u64,
	table:       Table,
	err:         Error,
}

run_job :: proc(job: ^Job) {
	job.err = work(job)
	// A failed worker also stops the others from claiming more blocks.
	if job.err != .None do sync.atomic_store(job.next, job.blocks)
}

work :: proc(job: ^Job) -> Error {
	t := &job.table
	slots, _ := make([]Slot, SLOTS)
	slice.fill(slots, free_slot())
	t.slots = raw_data(slots)
	t.seed = FIRST_SEED
	for done := 1;; done += 1 {
		b := sync.atomic_add_explicit(job.next, 1, .Relaxed)
		if b >= job.blocks do break
		from := b * CORE
		rest := job.len - from
		last := b + 1 == job.blocks
		if rest >= VIEW {
			p, errno := linux.mmap(0, VIEW, {.READ}, {.PRIVATE}, job.fd, i64(from))
			if errno != .NONE do return .Map_Failed
			defer linux.munmap(p, VIEW)
			scan_block(t, cast([^]u8)p, VIEW, b == 0, last) or_return
		} else {
			tail := make([]u8, VIEW)
			defer delete(tail)
			slice.fill(tail, '\n')
			for got := u64(0); got < rest; {
				r, errno := linux.pread(job.fd, tail[got:rest], i64(from + got))
				if errno == .EINTR do continue
				if errno != .NONE || r <= 0 do return .Read_Failed
				got += u64(r)
			}
			scan_block(t, raw_data(tail), rest, b == 0, last) or_return
		}
		if done % DRAIN_BLOCKS == 0 do drain(t)
	}
	drain(t)
	return .None
}

put :: proc(out: ^strings.Builder, v: i64) {
	if v < 0 do strings.write_byte(out, '-')
	a := abs(v)
	strings.write_i64(out, a / 10)
	strings.write_byte(out, '.')
	strings.write_byte(out, u8('0' + a % 10))
}

run :: proc(path: string) -> Error {
	fd, errno := linux.open(strings.clone_to_cstring(path), {})
	stat: linux.Stat
	if errno != .NONE || linux.fstat(fd, &stat) != .NONE do return .Open_Failed
	size := u64(stat.size)
	blocks := (size + CORE - 1) / CORE
	width, _ := strconv.parse_int(os.get_env("BLOOD_THREADS", context.allocator))
	if width <= 0 do width = os.get_processor_core_count()
	width = min(width, int(blocks), 64)
	next: u64
	jobs := make([]Job, width)
	threads := make([dynamic]^thread.Thread)
	for &job in jobs do job = {fd = fd, len = size, blocks = blocks, next = &next}
	for w in 1 ..< width do append(&threads, thread.create_and_start_with_poly_data(&jobs[w], run_job))
	if width > 0 do run_job(&jobs[0])
	for t in threads do thread.join(t)

	all: Name_Table
	tenths :: proc(v: u32) -> i32 {return i32(v & (COUNT_ONE - 1)) - BIAS}
	for &job in jobs {
		if job.err != .None do return job.err
		t := &job.table
		for i in t.used {
			s := &t.slots[i]
			key := simd.to_array(s.key)
			add_name(&all, string(key[:first(s.key, ';')]), {s.sum, s.count, tenths(s.min), tenths(s.max)}) or_return
		}
		for r in t.names.rows do add_name(&all, r.text, r.agg) or_return
	}
	slice.sort_by(all.rows[:], proc(a, b: Name) -> bool {return a.text < b.text})
	out := strings.builder_make()
	strings.write_byte(&out, '{')
	for r, n in all.rows {
		if n > 0 do strings.write_string(&out, ", ")
		strings.write_string(&out, r.text)
		strings.write_byte(&out, '=')
		put(&out, i64(r.agg.min))
		strings.write_byte(&out, '/')
		count := i64(r.agg.count)
		put(&out, (r.agg.sum * 2 + count - (r.agg.sum * 2 + count) %% (count * 2)) / (count * 2))
		strings.write_byte(&out, '/')
		put(&out, i64(r.agg.max))
	}
	strings.write_string(&out, "}\n")
	if _, err := os.write_string(os.stdout, strings.to_string(out)); err != nil do return .Write_Failed
	return .None
}

main :: proc() {
	path := os.args[1] if len(os.args) > 1 else "measurements.txt"
	if err := run(path); err != .None {
		fmt.eprintfln("bloodline: %s: %v", path, err)
		os.exit(2)
	}
}
