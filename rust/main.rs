//! Rust port of blood/main.blood: same blocks, tables, hash, seed search, eight-lane loop and row
//! validation. See that file for why each step works. `unsafe` covers mmap, AVX2 intrinsics and
//! the unchecked loads in the scanning code; everything else is safe Rust with no crates.
//! BLOOD_THREADS sets the worker count, as for the Blood program.
use std::arch::{asm, x86_64::*};
use std::fs::File;
use std::io::{self, Write};
use std::os::fd::AsRawFd;
use std::os::unix::fs::FileExt;
use std::sync::atomic::{AtomicU64, Ordering};

const SPAN: usize = 1 << 21;
const CORE: usize = SPAN - 4096;
const VIEW: usize = SPAN + 4096;
const SLOTS: usize = 1 << 15;
const SLOT_MASK: usize = SLOTS - 1;
const FIRST_SEED: u32 = 0x9e37_79b1;
const HASH_SHIFT: i32 = 32 - 15;
const SHORT_ROW: u32 = 38;
const NAME_MAX: usize = 100;
const ROW_MAX: usize = 107;
const STOP: usize = SPAN;
const RESEED_TRIES: u32 = 200;
const BIAS: i32 = 1000;
const COUNT_ONE: u32 = 1 << 31;
const DRAIN_BLOCKS: u64 = 2;

static KEEP: [u8; 72] = {
    let mut k = [0; 72];
    let mut i = 0;
    while i < 33 {
        k[i] = 0xff;
        i += 1;
    }
    k
};

unsafe extern "C" {
    fn mmap(addr: *mut u8, len: usize, prot: i32, flags: i32, fd: i32, offset: i64) -> *mut u8;
    fn munmap(addr: *mut u8, len: usize) -> i32;
}

/// A read-only view of `VIEW` bytes of the file.
struct Map(*mut u8);

impl Map {
    fn new(file: &File, from: usize) -> io::Result<Map> {
        // PROT_READ, MAP_PRIVATE
        let p = unsafe { mmap(std::ptr::null_mut(), VIEW, 1, 2, file.as_raw_fd(), from as i64) };
        if p as isize == -1 { Err(io::Error::last_os_error()) } else { Ok(Map(p)) }
    }
    fn bytes(&self) -> &[u8] {
        unsafe { std::slice::from_raw_parts(self.0, VIEW) }
    }
}

impl Drop for Map {
    fn drop(&mut self) {
        unsafe { munmap(self.0, VIEW) };
    }
}

#[repr(C, align(64))]
#[derive(Clone, Copy)]
struct Slot {
    key: __m256i,
    packed: u64,
    sum: i64,
    count: u64,
    min: u32,
    max: u32,
}

#[derive(Clone, Copy)]
struct Agg {
    sum: i64,
    count: u64,
    min: i32,
    max: i32,
}

struct Name {
    hash: u64,
    at: usize,
    len: usize,
    agg: Agg,
}

/// Names of any length, used for long names and for the final merge.
#[derive(Default)]
struct NameTable {
    index: Vec<u32>,
    rows: Vec<Name>,
    names: Vec<u8>,
}

struct Table {
    slots: Vec<Slot>,
    used: Vec<u32>,
    names: NameTable,
    seed: u32,
    displaced: usize,
    reseeded_at: usize,
    bad: bool,
}

#[inline(always)]
fn load64(d: &[u8], at: usize) -> u64 {
    debug_assert!(at + 8 <= d.len());
    unsafe { d.as_ptr().add(at).cast::<u64>().read_unaligned() }
}

#[inline(always)]
fn load32(d: &[u8], at: usize) -> __m256i {
    debug_assert!(at + 32 <= d.len());
    unsafe { _mm256_loadu_si256(d.as_ptr().add(at).cast()) }
}

#[inline(always)]
fn first(v: __m256i, c: u8) -> u32 {
    unsafe { (_mm256_movemask_epi8(_mm256_cmpeq_epi8(v, _mm256_set1_epi8(c as i8))) as u32).trailing_zeros() }
}

#[inline(always)]
fn name_key(raw: __m256i, len: u32) -> __m256i {
    unsafe { _mm256_and_si256(raw, load32(&KEEP, 32 - len as usize)) }
}

#[inline(always)]
fn same(a: __m256i, b: __m256i) -> bool {
    unsafe { _mm256_movemask_epi8(_mm256_cmpeq_epi8(a, b)) == -1 }
}

fn vacant() -> __m256i {
    unsafe { _mm256_set1_epi8(b';' as i8) }
}

fn free_slot() -> Slot {
    Slot { key: vacant(), packed: 0, sum: 0, count: 0, min: u32::MAX, max: 0 }
}

#[inline(always)]
fn parse_value(w: u64) -> (i32, usize) {
    let dot = (!w & 0x1010_1000).trailing_zeros();
    let sign = ((!w << 59) as i64) >> 63;
    let digits = ((w & !(sign as u64 & 0xff)) << (28u32.wrapping_sub(dot) & 63)) & 0x0f_000f_0f00;
    let abs = ((digits.wrapping_mul(0x640a_0001) >> 32) & 0x3ff) as i64;
    (((abs ^ sign) - sign) as i32, (dot as usize >> 3) + 3)
}

fn value_ok(w: u64) -> bool {
    let u = if w as u8 == b'-' { w >> 8 } else { w };
    let x = (if u & 0x1000 == 0 { (u << 8) | 0x30 } else { u }) ^ 0x0a_302e_3030;
    ((x & 0xff_f0ff_f0f0) | (((x & 0x0f00_0f0f) + 0x0600_0606) & 0x1000_1010)) == 0
}

#[inline(always)]
fn hash_name(key: __m256i, seed: u32) -> usize {
    let word = unsafe { _mm256_extract_epi64::<0>(key) ^ _mm256_extract_epi64::<1>(key) } as u64;
    ((word as u32 ^ (((word >> 32) as u32) << 3)).wrapping_mul(seed) >> HASH_SHIFT) as usize
}

#[inline(always)]
fn bump(s: &mut Slot, v: u32) {
    s.packed = s.packed.wrapping_add(v as u64);
    if v < s.min { s.min = v }
    if v > s.max { s.max = v }
}

fn tenths(v: u32) -> i32 {
    (v & (COUNT_ONE - 1)) as i32 - BIAS
}

impl NameTable {
    fn add(&mut self, name: &[u8], a: Agg) {
        if self.index.is_empty() { self.index = vec![0; SLOTS] }
        let mix = |h: u64, w: u64| {
            let h = (h ^ w).wrapping_mul(0x9e37_79b9_7f4a_7c15);
            h ^ (h >> 32)
        };
        let mut hash = name.len() as u64;
        let mut words = name.chunks_exact(8);
        for w in &mut words { hash = mix(hash, u64::from_le_bytes(w.try_into().unwrap())) }
        let rest = words.remainder();
        if let (false, Some(w)) = (rest.is_empty(), name.last_chunk()) {
            hash = mix(hash, u64::from_le_bytes(*w));
        } else if !rest.is_empty() {
            let mut w = [0; 8];
            w[..rest.len()].copy_from_slice(rest);
            hash = mix(hash, u64::from_le_bytes(w));
        }
        let mut i = hash as usize & SLOT_MASK;
        while self.index[i] != 0 {
            let r = &mut self.rows[self.index[i] as usize - 1];
            if r.hash == hash && r.len == name.len() && self.names[r.at..r.at + r.len] == *name {
                r.agg.sum += a.sum;
                r.agg.count += a.count;
                r.agg.min = r.agg.min.min(a.min);
                r.agg.max = r.agg.max.max(a.max);
                return;
            }
            i = (i + 1) & SLOT_MASK;
        }
        assert!(self.rows.len() + 1 < SLOTS);
        self.rows.push(Name { hash, at: self.names.len(), len: name.len(), agg: a });
        self.names.extend_from_slice(name);
        self.index[i] = self.rows.len() as u32;
    }
}

impl Table {
    fn new() -> Table {
        Table { slots: vec![free_slot(); SLOTS], used: Vec::with_capacity(1024), names: NameTable::default(),
                seed: FIRST_SEED, displaced: 0, reseeded_at: 0, bad: false }
    }

    fn find_slot(&mut self, key: __m256i, home: usize) -> usize {
        let mut i = home & SLOT_MASK;
        loop {
            if same(self.slots[i].key, key) { return i }
            if same(self.slots[i].key, vacant()) {
                assert!(self.used.len() + 1 < SLOTS);
                self.slots[i].key = key;
                self.used.push(i as u32);
                self.displaced += (i != home) as usize;
                return i;
            }
            i = (i + 1) & SLOT_MASK;
        }
    }

    fn step(&mut self, data: &[u8], at: usize) -> usize {
        let raw = load32(data, at);
        let len = first(raw, b';');
        if len < 32 {
            let n = len as usize;
            let w = load64(data, at + n + 1);
            if n == 0 || first(raw, b'\n') < len || !value_ok(w) {
                self.bad = true;
                return STOP;
            }
            let key = name_key(raw, len);
            let (value, skip) = parse_value(w);
            let i = self.find_slot(key, hash_name(key, self.seed));
            bump(&mut self.slots[i], (value + BIAS) as u32 | COUNT_ONE);
            return at + n + 1 + skip;
        }
        // One pass finds the ';' and any newline before it: `contains` has no SIMD for bytes.
        let (mut semi, mut chunk) = (at, raw);
        let bad = loop {
            let (n, line) = (first(chunk, b';'), first(chunk, b'\n'));
            if n < 32 || line < 32 || semi - at > NAME_MAX {
                semi += n as usize;
                break line < n;
            }
            semi += 32;
            chunk = load32(data, semi);
        };
        if bad || semi - at > NAME_MAX || !value_ok(load64(data, semi + 1)) {
            self.bad = true;
            return STOP;
        }
        let (v, skip) = parse_value(load64(data, semi + 1));
        self.names.add(&data[at..semi], Agg { sum: v as i64, count: 1, min: v, max: v });
        semi + 1 + skip
    }

    fn drain(&mut self) {
        for &i in &self.used {
            let s = &mut self.slots[i as usize];
            let count = s.packed >> 31;
            s.count += count;
            s.sum += (s.packed & (COUNT_ONE as u64 - 1)) as i64 - count as i64 * BIAS as i64;
            s.packed = 0;
        }
    }

    fn reseed(&mut self) {
        if self.displaced == 0 || self.used.len() < self.reseeded_at * 2 { return }
        self.reseeded_at = self.used.len();
        self.drain();
        let slots = &mut self.slots;
        let rows: Vec<Slot> = self.used.drain(..).map(|i| std::mem::replace(&mut slots[i as usize], free_slot())).collect();
        let mut owner = vec![0u32; SLOTS];
        let (mut best, mut fewest, mut seed) = (self.seed, usize::MAX, FIRST_SEED);
        for round in 1..=RESEED_TRIES {
            let mut clashes = 0;
            for r in &rows {
                let i = hash_name(r.key, seed);
                clashes += (owner[i] == round) as usize;
                owner[i] = round;
            }
            if clashes < fewest { (fewest, best) = (clashes, seed) }
            if fewest == 0 || (round >= 8 && fewest > 16) { break }
            seed = seed.wrapping_mul(0x915f_77f5).wrapping_add(2);
        }
        self.seed = best;
        self.displaced = 0;
        for r in rows {
            let i = self.find_slot(r.key, hash_name(r.key, best));
            self.slots[i] = r;
        }
    }

    fn scan(&mut self, data: &[u8], start: usize, end: usize) {
        let (mut pos, mut stop) = ([0u32; 8], [0u32; 8]);
        let mut at = start;
        for c in 0..8 {
            pos[c] = at as u32;
            at = if c == 7 { end } else { at.max(next_row(data, start + (end - start) * (c + 1) / 8, end)) };
            stop[c] = at as u32;
        }
        loop {
            let rounds = (0..8).map(|c| stop[c].saturating_sub(pos[c])).min().unwrap() / SHORT_ROW;
            if rounds == 0 { break }
            match unsafe { scan_known(data, &mut pos, rounds, self.seed, &mut self.slots) } {
                ScanEnd::Done => {}
                ScanEnd::Malformed => {
                    self.bad = true;
                    return;
                }
                ScanEnd::Unknown => {
                    for c in 0..8 {
                        for _ in 0..8 {
                            if pos[c] < stop[c] { pos[c] = self.step(data, pos[c] as usize) as u32 }
                        }
                    }
                }
            }
        }
        for c in 0..8 {
            while pos[c] < stop[c] { pos[c] = self.step(data, pos[c] as usize) as u32 }
        }
    }

    fn scan_block(&mut self, data: &[u8], have: usize, is_first: bool, last: bool) {
        let start = if is_first { 0 } else { next_row(data, 0, have) };
        let end = if last { have } else { next_row(data, CORE, have) };
        if start > ROW_MAX || (!last && end > CORE + ROW_MAX) {
            self.bad = true;
            return;
        }
        if start < end { self.scan(data, start, end) }
        if !self.bad { self.reseed() }
    }
}

fn next_row(data: &[u8], at: usize, end: usize) -> usize {
    data[at.min(end)..end].iter().position(|&b| b == b'\n').map_or(end, |i| at + i + 1)
}

#[inline(never)]
fn lookup_group(data: &[u8], at: [u32; 8], seed: u32, slots: &[Slot]) -> Option<[u32; 8]> {
    let mut out = [0; 8];
    for c in 0..8 {
        let raw = load32(data, at[c] as usize);
        let len = first(raw, b';');
        if len == 32 { return None }
        let key = name_key(raw, len);
        let mut i = hash_name(key, seed);
        while !same(slots[i].key, key) {
            if same(slots[i].key, vacant()) { return None }
            i = (i + 1) & SLOT_MASK;
        }
        out[c] = i as u32;
    }
    Some(out)
}

enum ScanEnd { Done, Unknown, Malformed }

#[repr(align(32))]
struct Lanes([u32; 8]);

macro_rules! each { ($c:ident => $body:expr) => {{ let mut $c = 0; while $c < 8 { $body; $c += 1; } }}; }
macro_rules! pair { ($f:ident, $a:expr, $b:expr, $c:expr, $d:expr) => { _mm256_inserti128_si256::<1>(_mm256_castsi128_si256($f($a, $b)), $f($c, $d)) }; }

/// # Safety
/// `data` must hold `VIEW` bytes, `slots` `SLOTS` slots, and every `pos` plus `rounds * SHORT_ROW`
/// must stay within `SPAN`.
#[inline(never)]
unsafe fn scan_known(data: &[u8], pos: &mut [u32; 8], rounds: u32, seed: u32, slots: &mut [Slot]) -> ScanEnd {
    unsafe {
        let even = |x, y| _mm256_castps_si256(_mm256_shuffle_ps::<0x88>(_mm256_castsi256_ps(x), _mm256_castsi256_ps(y)));
        let odd = |x, y| _mm256_castps_si256(_mm256_shuffle_ps::<0xdd>(_mm256_castsi256_ps(x), _mm256_castsi256_ps(y)));
        let set = |x: u32| _mm256_set1_epi32(x as i32);
        let sel = |m, a, b| _mm256_blendv_epi8(b, a, m);
        let or = |a, b| _mm256_or_si256(a, b);
        let and = |a, b| _mm256_and_si256(a, b);
        let xor = |a, b| _mm256_xor_si256(a, b);
        let add = |a, b| _mm256_add_epi32(a, b);
        let base = data.as_ptr();
        let table = slots.as_mut_ptr();
        let zero = _mm256_setzero_si256();
        let byte = set(0xff);
        let mut wrong = zero;
        let mut p = *pos;
        let mut n = [0u32; 8];
        let mut value = Lanes([0; 8]);
        let mut skip = Lanes([0; 8]);
        let mut end = ScanEnd::Done;
        for _ in 0..rounds {
            let mut k = [zero; 8];
            each!(c => {
                let raw = _mm256_loadu_si256(base.add(p[c] as usize).cast());
                n[c] = first(raw, b';');
                k[c] = name_key(raw, n[c]);
            });
            let l = |j: usize| _mm256_castsi256_si128(k[j]);
            let x0 = pair!(_mm_unpacklo_epi64, l(0), l(1), l(4), l(5));
            let y0 = pair!(_mm_unpacklo_epi64, l(2), l(3), l(6), l(7));
            let x1 = pair!(_mm_unpackhi_epi64, l(0), l(1), l(4), l(5));
            let y1 = pair!(_mm_unpackhi_epi64, l(2), l(3), l(6), l(7));
            let mixed = xor(xor(even(x0, y0), even(x1, y1)), _mm256_slli_epi32::<3>(xor(odd(x0, y0), odd(x1, y1))));
            let homes = _mm256_srli_epi32::<HASH_SHIFT>(_mm256_mullo_epi32(mixed, set(seed)));
            let (h0, h1) = (_mm256_castsi256_si128(homes), _mm256_extracti128_si256::<1>(homes));
            let mut i = [
                _mm_cvtsi128_si32(h0) as u32, _mm_extract_epi32::<1>(h0) as u32, _mm_extract_epi32::<2>(h0) as u32, _mm_extract_epi32::<3>(h0) as u32,
                _mm_cvtsi128_si32(h1) as u32, _mm_extract_epi32::<1>(h1) as u32, _mm_extract_epi32::<2>(h1) as u32, _mm_extract_epi32::<3>(h1) as u32,
            ];
            let mut all = _mm256_set1_epi8(-1);
            each!(c => all = and(all, _mm256_cmpeq_epi8((*table.add(i[c] as usize)).key, k[c])));
            if _mm256_movemask_epi8(all) != -1 {
                match lookup_group(data, p, seed, std::slice::from_raw_parts(table, SLOTS)) {
                    Some(found) => i = found,
                    None => {
                        end = ScanEnd::Unknown;
                        break;
                    }
                }
            }
            let w = |j: usize| _mm_loadl_epi64(base.add(p[j] as usize + n[j] as usize).cast());
            let x = pair!(_mm_unpacklo_epi64, w(0), w(1), w(4), w(5));
            let y = pair!(_mm_unpacklo_epi64, w(2), w(3), w(6), w(7));
            let (a, b) = (even(x, y), odd(x, y));
            let neg = _mm256_cmpeq_epi32(and(_mm256_srli_epi32::<8>(a), byte), set(b'-' as u32));
            let text = sel(neg, or(_mm256_srli_epi32::<16>(a), _mm256_slli_epi32::<16>(b)), or(_mm256_srli_epi32::<8>(a), _mm256_slli_epi32::<24>(b)));
            let brief = _mm256_cmpeq_epi32(and(text, set(0x1000)), zero);
            let v = xor(sel(brief, or(_mm256_slli_epi32::<8>(text), set(0x30)), text), set(0x302e_3030));
            let digits = and(v, set(0x0f00_0f0f));
            let line = sel(brief, _mm256_srli_epi32::<24>(text), sel(neg, _mm256_srli_epi32::<16>(b), _mm256_srli_epi32::<8>(b)));
            wrong = or(or(wrong, and(v, set(0xf0ff_f0f0))),
                       or(and(add(digits, set(0x0600_0606)), set(0x1000_1010)), and(xor(line, set(b'\n' as u32)), byte)));
            let abs = add(add(_mm256_madd_epi16(and(digits, byte), set(100)), _mm256_madd_epi16(and(_mm256_srli_epi32::<8>(digits), byte), set(10))),
                          _mm256_srli_epi32::<24>(digits));
            let bias = set(BIAS as u32 | COUNT_ONE);
            _mm256_store_si256(value.0.as_mut_ptr().cast(), sel(neg, _mm256_sub_epi32(bias, abs), add(bias, abs)));
            _mm256_store_si256(skip.0.as_mut_ptr().cast(), _mm256_sub_epi32(add(set(6), brief), neg));
            // Keep the compiler from turning the loads below back into lane extracts.
            asm!("/* {0} {1} */", in(reg) value.0.as_mut_ptr(), in(reg) skip.0.as_mut_ptr(), options(nostack, preserves_flags));
            each!(c => p[c] = p[c].wrapping_add(n[c]).wrapping_add(skip.0[c]));
            each!(c => bump(&mut *table.add(i[c] as usize), value.0[c]));
        }
        *pos = p;
        if _mm256_testz_si256(wrong, wrong) == 0 { ScanEnd::Malformed } else { end }
    }
}

fn work(file: &File, len: usize, blocks: u64, next: &AtomicU64) -> io::Result<Table> {
    let mut t = Table::new();
    let mut done = 0;
    while !t.bad {
        let b = next.fetch_add(1, Ordering::Relaxed);
        if b >= blocks { break }
        let from = b as usize * CORE;
        let last = b + 1 == blocks;
        if len - from >= VIEW {
            let map = Map::new(file, from)?;
            t.scan_block(map.bytes(), VIEW, b == 0, last);
        } else {
            let mut tail = vec![b'\n'; VIEW];
            file.read_exact_at(&mut tail[..len - from], from as u64)?;
            t.scan_block(&tail, len - from, b == 0, last);
        }
        done += 1;
        if done % DRAIN_BLOCKS == 0 { t.drain() }
    }
    t.drain();
    Ok(t)
}

fn mean(sum: i64, count: u64) -> i64 {
    (sum * 2 + count as i64).div_euclid(count as i64 * 2)
}

fn put(out: &mut Vec<u8>, v: i64) {
    let a = v.unsigned_abs();
    write!(out, "{}{}.{}", if v < 0 { "-" } else { "" }, a / 10, a % 10).unwrap();
}

fn run(path: &str) -> io::Result<()> {
    let file = File::open(path)?;
    let len = file.metadata()?.len() as usize;
    let blocks = len.div_ceil(CORE) as u64;
    let width = std::env::var("BLOOD_THREADS").ok().and_then(|v| v.parse().ok()).filter(|&n: &u64| n > 0)
        .unwrap_or_else(|| std::thread::available_parallelism().map_or(1, |n| n.get() as u64));
    let next = AtomicU64::new(0);
    let tables = std::thread::scope(|s| {
        let job = || work(&file, len, blocks, &next);
        let others: Vec<_> = (1..width.min(64).min(blocks)).map(|_| s.spawn(job)).collect();
        let mine = job();
        std::iter::once(mine).chain(others.into_iter().map(|h| h.join().unwrap())).collect::<io::Result<Vec<Table>>>()
    })?;
    if tables.iter().any(|t| t.bad) { return Err(io::Error::new(io::ErrorKind::InvalidData, "malformed row")) }
    let mut all = NameTable::default();
    for t in &tables {
        for &i in &t.used {
            let s = &t.slots[i as usize];
            let mut key = [0u8; 32];
            unsafe { _mm256_storeu_si256(key.as_mut_ptr().cast(), s.key) };
            all.add(&key[..first(s.key, b';') as usize], Agg { sum: s.sum, count: s.count, min: tenths(s.min), max: tenths(s.max) });
        }
        for r in &t.names.rows { all.add(&t.names.names[r.at..r.at + r.len], r.agg) }
    }
    let name = |r: &Name| &all.names[r.at..r.at + r.len];
    all.rows.sort_unstable_by(|a, b| name(a).cmp(name(b)));
    let mut out = Vec::with_capacity(all.names.len() + all.rows.len() * 32 + 8);
    out.push(b'{');
    for (n, r) in all.rows.iter().enumerate() {
        if n > 0 { out.extend_from_slice(b", ") }
        out.extend_from_slice(name(r));
        out.push(b'=');
        put(&mut out, r.agg.min as i64);
        out.push(b'/');
        put(&mut out, mean(r.agg.sum, r.agg.count));
        out.push(b'/');
        put(&mut out, r.agg.max as i64);
    }
    out.extend_from_slice(b"}\n");
    io::stdout().write_all(&out)
}

fn main() {
    let path = std::env::args().nth(1).unwrap_or_else(|| "measurements.txt".into());
    if let Err(e) = run(&path) {
        eprintln!("bloodline: {path}: {e}");
        std::process::exit(2);
    }
}
