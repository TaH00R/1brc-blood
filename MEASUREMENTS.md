# Measurements and changes

One Billion Row Challenge in Blood, measured on 30 December 2026 on one laptop. These numbers
describe this machine, these inputs and these programs. They are not a ranking of languages.

## Summary

Against the three programs that upstream publishes, with the desktop apps closed:

| Test (median) | This solver | Upstream Blood | Upstream C | Upstream Rust |
|---|---:|---:|---:|---:|
| 1B rows, cold cache | 3.28 s | 3.23 s | 4.66 s * | 4.79 s * |
| 1B rows, peak memory (RSS) | 46 MiB | 324 MiB | 8,765 MiB * | 8,627 MiB * |
| 100M rows, 413 stations, cached | 70.2 ms | 73.4 ms | 115.1 ms | 117.3 ms |
| 50M rows, 10,000 stations, cached | 126.4 ms | 223.1 ms | 143.3 ms | 147.0 ms |
| 20M rows, 10,000 mostly long names, cached | 182.0 ms | 279.0 ms | 182.3 ms | 183.2 ms |

\* Not repeated in the quiet session. From an earlier one with apps open, when both Blood programs were
7-11% slower.

- **1B rows is a tie with upstream Blood.** The ranges overlap and the SSD is the limit.
- **Cached, this solver takes 4% less time than upstream Blood** on the standard data, 43% less with
  10,000 stations and 35% less with long names.
- **Against 13 other languages, Blood is among the leaders.** See the next section.
- Both Blood programs reject malformed rows. Upstream's C and Rust programs do not check their input.

In this table and in "Earlier results against upstream", "upstream Blood", "C" and "Rust" are the three programs in `bench/1brc` of
[anomalyco/blood](https://github.com/anomalyco/blood). The C and Rust ones use a simpler algorithm,
so those columns compare programs, not languages. The next section compares languages.

## All 14 languages

Every version uses the same blocks and row validation, passes the same tests and gives identical
output. They fall into three groups, which should not be ranked against each other as if they ran
the same code:

- **Same algorithm:** Blood, C, C++, Rust, Zig, D, Odin, Swift, Go, C# and Julia run the same
  eight-lane SIMD loop with the same tables, hash and seed search.
- **Partly the same:** Java has the same tables, hash and eight cursors. It matches names with SIMD
  but parses values one row at a time.
- **Different inner loop:** JavaScript reads a byte at a time. Python pushes every per-row step into
  C built-ins and uses processes instead of threads.

**Measured with the desktop apps closed** (99.6% idle before the start). Only the window manager, one
terminal, audio and Docker with an idle database were running.

Cached files, 12 threads, median ms from process start to exit. Compiled versions: 25 rounds.
Java, Julia and JavaScript: 7 rounds. Python: 3 rounds.

| Language | 100M rows, 413 stations | 50M rows, 10,000 stations | 20M rows, long names |
|---|---:|---:|---:|
| Blood | 67.2 | 132.5 | 178.4 |
| C | 65.5 | 124.2 | 167.3 |
| C++ | 76.0 | 145.9 | 185.6 |
| Rust | 68.5 | 126.7 | 175.2 |
| Zig | 68.3 | 127.5 | 182.0 |
| D | 65.5 | 127.2 | 207.0 |
| Odin | 65.1 | 126.1 | 202.2 |
| Swift | 65.3 | 140.0 | 242.4 |
| Go | 78.6 | 187.8 | 217.6 |
| C# (compiled ahead of time) | 65.8 | 136.8 | 211.8 |
| Julia | 236.6 | 300.8 | 415.2 |
| Java | 536.8 | 826.5 | 1,364.3 |
| JavaScript | 658.1 | 607.5 | 588.1 |
| Python | 5,150 | 4,244 | 2,323 |

1B rows with a cold cache (5 rounds, Python 2), and one pinned thread on 100M rows (7 rounds):

| Language | 1B median | 1B range | Peak RSS | Instr/row | Cycles/row | Source lines |
|---|---:|---:|---:|---:|---:|---:|
| Blood | 3.26 s | 3.25-3.36 | 45 MiB | 47.6 | 15.0 | 725 |
| C | 3.31 s | 3.24-3.42 | 65 MiB | 41.2 | 14.8 | 372 |
| C++ | 3.28 s | 3.27-3.35 | 46 MiB | 45.7 | 14.5 | 404 |
| Rust | 3.26 s | 3.25-3.36 | 45 MiB | 44.1 | 14.7 | 539 |
| Zig | 3.28 s | 3.26-3.35 | 50 MiB | 46.9 | 14.1 | 502 |
| D | 3.29 s | 3.25-3.41 | 50 MiB | 47.3 | 13.5 | 473 |
| Odin | 3.25 s | 3.24-3.38 | 44 MiB | 39.9 | 14.5 | 496 |
| Swift | 3.25 s | 3.24-3.33 | 51 MiB | 41.8 | 14.3 | 481 |
| Go | 3.29 s | 3.26-3.34 | 55 MiB | 59.8 | 16.8 | 597 |
| C# | 3.28 s | 3.23-3.35 | 47 MiB | 44.6 | 13.3 | 485 |
| Julia | 3.51 s | 3.49-3.56 | 330 MiB | - | - | 520 |
| Java | 5.26 s | 5.05-5.38 | 192 MiB | - | - | 404 |
| JavaScript | 8.13 s | 8.07-8.17 | 217 MiB | - | - | 207 |
| Python | 53.32 s | 53.14-53.51 | 71 MiB (largest process) | - | - | 161 |

- **On the standard file, eight of the ten compiled versions are within about 5% of each other.**
  Blood is 3% behind the fastest. C++ is 17% behind and Go 21%.
- **From disk, the ten compiled versions tie** at 3.25-3.31 s, because the SSD is the limit.
- **C had the lowest median on the other two files**, and Blood was 7% behind it on both. On 10,000
  stations Blood's own median moved between 126 and 133 ms within this session, so that gap is not
  exact.
- **Julia, Java and JavaScript pay for start-up and JIT compilation**, which weighs heavily on
  short runs. Julia starts from cached machine code, so it pays less.

Raw output: [`results/2026-12-30-quiet.txt`](results/2026-12-30-quiet.txt). The same comparison with
the desktop apps open is in
[`results/2026-12-30-all-languages.txt`](results/2026-12-30-all-languages.txt). It gave the same
overall picture, with cached times mostly 2-15% higher and 1B times that varied much more.

### Safety and special flags

| Language | Toolchain | Notes |
|---|---|---|
| Blood | 0.0.26 | No `std.Unsafe` |
| C, C++ | clang 23.1.7 | Unchecked |
| Rust | 1.100.1 | `unsafe` in the scanning code |
| Zig | 0.17.1 | `ReleaseFast`, no safety checks; the tests also pass in `ReleaseSafe` |
| D | LDC 1.43.0 | `-release`, unchecked pointers in the scanning code |
| Odin | dev-2026-12a | Unchecked pointers in the scanning code |
| Swift | 6.4.4 | Unsafe pointers; AVX2 through the compiler's C intrinsics header |
| Go | 1.27.5 | `unsafe` loads; SIMD needs `GOEXPERIMENT=simd` |
| C# | .NET 11.0.1 | Native AOT, `unsafe` code, `mmap` called from libc |
| Julia | 1.13.6 | LLVM instructions through `llvmcall`, raw pointers |
| Java | Temurin 27.0.1.1 | No unsafe code: every access is checked. Vector API is an incubator module |
| JavaScript | Node.js 26.15.0 | No SIMD in the language |
| Python | CPython 3.14.10 | Standard library only |

### What the ports needed

| Language | Problem | Fix | Effect |
|---|---|---|---|
| Swift | Generic SIMD operators did not become vector instructions | Intrinsics in the hot loop | 100M: 4.15 s to 0.08 s |
| Julia | Closures over reassigned variables were kept on the heap | A macro that expands the lanes | 100M: 17.2 s to 0.57 s |
| Go | SSE code after AVX code ran slowly | Clear the upper register halves before library calls | Long names: 11.1 to 4.2 billion cycles |
| Zig, D | LLVM packed cursor sums into vectors | 64-bit positions | 10M: 183 to 143 million cycles |
| Rust | `contains` on bytes has no SIMD | Find ';' and newline in one pass | Long names: level with C and Blood |
| Java | Vectors passed to a slow-path method were allocated for every row | Pass offsets instead | About 120 bytes per row to none |
| D | GC arrays are not aligned enough for AVX2 | Aligned allocation | Fixed a crash |
| JavaScript | Synchronous writes to a pipe could fail with `EAGAIN` | Stream the output | Fixed lost output |

64-bit positions did not help Blood, C, C++, Rust or Odin, so those keep 32 bits.


## Earlier three-language comparison

This was measured before the other languages existed and before the Rust port was fixed, so the
section above replaces it. It is kept as a record.

`c/main.c` and `rust/main.rs` are ports of `blood/main.blood`: same blocks, tables, hash, seed
search, eight-lane loop and row validation. All three produce identical output and pass the same
tests. Medians of two sessions on the same day; the laptop was noisier than in "Earlier results against upstream", so
compare only within a row.

| Test | Session | Blood | C | Rust |
|---|---|---:|---:|---:|
| 100M rows, 413 stations, cached | 1 (50 rounds) | 92.8 ms | 87.9 ms | 88.8 ms |
| | 2 (60 rounds) | 80.7 ms | 77.9 ms | 77.7 ms |
| 50M rows, 10,000 stations, cached | 1 (25 rounds) | 150.1 ms | 150.1 ms | 145.6 ms |
| | 2 (30 rounds) | 146.1 ms | 134.0 ms | 139.5 ms |
| 20M rows, mostly long names, cached | 1 (20 rounds) | 207.4 ms | 211.9 ms | 250.6 ms |
| | 2 (30 rounds) | 184.6 ms | 193.6 ms | 213.7 ms |
| 1B rows, cold cache | 1 (5 rounds) | 3.58 s | 3.75 s | 3.70 s |
| 1B rows, peak RSS | 1 | 47 MiB | 55 MiB | 47 MiB |

| | Blood | C | Rust |
|---|---:|---:|---:|
| Instructions per row, one thread | 47.6 | 41.2 | 44.1 |
| Cycles per row, one thread | 15.3 | 15.1 | 14.9 |
| Stripped binary | 466 KB | 23 KB | 427 KB |
| Clean build, median of 3 | 1.26 s | 0.23 s | 0.36 s |
| Source lines | 725 | 372 | 533 |

- **On the standard data the three are within about 5%.** C and Rust had the lower median in both
  sessions. One-thread cycles per row differ by less than 3%.
- **With 10,000 stations** the sessions disagree: a tie in one, C 8% faster than Blood in the other.
- **On long names Blood was fastest in both sessions**, 2-5% ahead of C and 14-17% ahead of Rust.
  The Rust gap turned out to be the port: a slow byte search, since fixed.
- **From disk they tie**, because the SSD is the limit.
- **Most of the gap to upstream's C and Rust programs was the algorithm, not the language.** They
  took about 134 ms on the standard file.

The safety levels differ. The Blood solver uses no `std.Unsafe`: its array accesses are checked
unless the compiler proves them in range (its pre-alpha ownership checker has known gaps). The C
port is unchecked. The Rust port uses `unsafe` for `mmap`, AVX2 intrinsics and unchecked loads in
the scanning code, and safe Rust elsewhere. Line counts depend on formatting: the C is dense.

Raw output: [`results/2026-12-30-same-algorithm.txt`](results/2026-12-30-same-algorithm.txt) and
[`results/2026-12-30-same-algorithm-2.txt`](results/2026-12-30-same-algorithm-2.txt).

## Setup

| | |
|---|---|
| CPU | Intel i5-13420H, 4 P-cores (8 threads) + 4 E-cores, 12 threads used |
| Memory | 15.3 GiB, about 7-9 GiB available, desktop apps running |
| Disk | WDC WDS250G2B0C NVMe, Btrfs with `compress=zstd:1` |
| OS | CachyOS, Linux 7.4.0-2, `powersave` governor, on AC power, huge pages `always` |
| Blood | 0.0.26, `blood build --release` (default CPU target, x86-64-v3) |
| C | clang 23.1.7, `-O3 -march=x86-64-v3 -pthread` |
| Rust | rustc 1.100.1, `-O -C target-cpu=x86-64-v3` |
| Upstream source | commit `1147dfd94b430f32570260d816b2a4e47ca49df1` |

| File in `data/` | Rows | Bytes | SHA-256 starts |
|---|---:|---:|---|
| `10m.txt` | 10,000,000 | 137,956,128 | `0de3aa2d` |
| `100m.txt` | 100,000,000 | 1,379,533,788 | `151e63df` |
| `1b.txt` | 1,000,000,000 | 13,795,314,997 | `b63f549d` |
| `10k_50m.txt` | 50,000,000 | 1,020,908,905 | `ec712a6b` |
| `10klong_20m.txt` | 20,000,000 | 1,170,488,892 | `40cff2ef` |

The first three come from upstream's deterministic generator (413 stations). The `10m` and `1b`
hashes match the ones upstream published. The last two have 10,000 random names each, of 4-24 and
4-100 bytes.

**Method.** Wall time runs from process start to exit. Programs are interleaved in shuffled order.
Cached runs discard one warm-up round. Cold runs evict the file from the page cache first.
Background load was only controlled in the quiet
session. Treat differences of a few percent as noise.

## Earlier results against upstream

Measured with desktop apps open. The Summary has newer numbers from a quiet machine.

Raw output: [`results/2026-12-30-final.txt`](results/2026-12-30-final.txt) and
[`results/2026-12-30-final-2.txt`](results/2026-12-30-final-2.txt).

### Cached, 12 threads

CPU time is summed over all threads.

| File | Rounds | Program | Median ms | Min ms | User ms | System ms |
|---|---:|---|---:|---:|---:|---:|
| 100M, 413 stations | 40 | this solver | 75.6 | 70.0 | 610 | 130 |
| | | this solver, no validation | 72.9 | 68.6 | 570 | 140 |
| | | upstream Blood | 83.2 | 75.4 | 600 | 130 |
| | | C | 134.5 | 128.9 | 1,040 | 100 |
| | | Rust | 134.7 | 130.0 | 1,060 | 100 |
| 50M, 10,000 stations | 15 | this solver | 137.0 | 129.6 | 1,240 | 120 |
| | | this solver, no validation | 147.6 | 131.4 | 1,280 | 120 |
| | | upstream Blood | 236.1 | 220.1 | 2,140 | 110 |
| | | C | 158.7 | 148.9 | 1,390 | 70 |
| | | Rust | 161.0 | 153.5 | 1,420 | 80 |
| 20M, long names | 15 | this solver | 181.8 | 175.8 | 1,790 | 110 |
| | | this solver, no validation | 174.1 | 169.3 | 1,690 | 110 |
| | | upstream Blood | 282.8 | 274.8 | 2,790 | 110 |
| | | C | 165.5 | 159.3 | 1,570 | 80 |
| | | Rust | 168.4 | 164.0 | 1,610 | 80 |

Validation cost about 4% on two files. On the third the validated build measured faster, which is noise.

### 1B rows, cold cache, 5 rounds

| Program | Median | Range | Peak RSS | Swapped out per run |
|---|---:|---:|---:|---:|
| this solver | 3.51 s | 3.44-4.59 | 50 MiB | 1 MiB |
| upstream Blood | 3.58 s | 3.43-4.43 | 346 MiB | 36 MiB |
| C | 4.66 s | 4.43-5.50 | 8,765 MiB | 186 MiB |
| Rust | 4.79 s | 4.52-5.24 | 8,627 MiB | 179 MiB |
| only reading the file | 3.51 s | 3.34-3.68 | 19 MiB | 13 MiB |

Two earlier sets of 5 rounds gave 3.51 and 3.46 s for this solver (the first without validation),
3.41 and 3.55 s for upstream Blood, and 4.37 and 4.79 s for C. Peak RSS counts mapped file pages,
which the kernel can reclaim. Swap counts are system-wide.

### One thread pinned to a P-core, 100M rows, 9 rounds

| Program | Instructions/row | Cycles/row | Branch misses/row |
|---|---:|---:|---:|
| this solver | 47.6 | 15.1 | 0.0004 |
| this solver, no validation | 44.6 | 14.4 | 0.0004 |
| upstream Blood | 36.0 | 16.0 | 0.0010 |

User-mode only. This solver runs more instructions than upstream but needs fewer cycles.

## What changed, step by step

All on the 100M file. Each time is next to upstream's from the same session, because sessions
differ in background load; compare within a row, not down a column. Instructions and cycles are
single one-thread runs.

| Version | Change | Time ms | Upstream ms | Instr/row | Cycles/row |
|---|---|---:|---:|---:|---:|
| v1 | Scalar parsing, 4 cursors, 1 MiB reads into a buffer | 135.4 | 82.8 | 62.7 | 19.3 |
| v2 | One shared file mapping instead of reads | 114.9 | 78.7 | 62.7 | 18.6 |
| v3 | 8 cursors with SIMD, each thread maps its own 1 MiB blocks | 89.2 | 86.1 | 57.7 | 18.9 |
| v4 | Seed search, miss path moved out of the hot loop | 86.8 | 85.1 | 42.1 | 16.7 |
| v5 | Word order that suits cheap AVX2 shuffles | 78.8 | 85.1 | 36.1 | 16.1 |
| v6 | Cursors in scalar registers, no end check per iteration, 16-byte hash | 77.6 | 82.6 | 40.3 | 16.7 |
| v7 | Value and skip lanes passed through memory | 73.5 | 82.6 | 44.9 | 13.0 |
| v8 | Row count packed into each value | 71.4 | 76.9 | 42.5 | 13.4 |
| v9 | 2 MiB blocks | 68.1 | 76.9 | - | - |
| v10 | Displaced names looked up inside the hot loop | 69.1 | 79.1 | - | - |
| v11 | Own table for names of 32 bytes and up | 70.9 | 79.1 | - | - |
| v12 | Full row validation (final) | 75.6 | 83.2 | 47.6 | 15.1 |

v1-v3 are hyperfine means of 15 runs; the rest are medians of 20-40 interleaved runs.

v10 and v11 target the other files:

| Version | 10,000 stations ms | C, same session | Long names ms | C, same session |
|---|---:|---:|---:|---:|
| v9 | 142.1 | 140.9 | 299.2 | 162.7 |
| v10 | 130.8 | 140.9 | 242.2 | 162.7 |
| v11 | 125.1 | 140.7 | 189.4 | 180.5 |

### Why the changes helped

- **Small mapped blocks.** Unmapping the whole 1.4 GB file at once took about 35 ms on one thread.
  Threads that map and unmap their own blocks share that work.
- **Seed search.** Two or three of the 413 names normally share a slot, and each hit cost a branch miss and a
  slow group. Every worker now tries seeds until the names it has seen stop colliding, so nothing
  is tuned to the dataset. Branch misses fell from 957,000 to 38,000.
- **Lanes through memory.** Extracting vector lanes one by one overloaded one CPU port. One vector
  store and eight loads avoid that: more instructions, fewer cycles.
- **Count packed with the value.** One addition updates both the sum and the row count.
- **In-loop lookup.** One displaced name used to send its whole group of eight down the slow path,
  which hurt most with 10,000 stations.
- **Validation.** Names are checked once, when first added. Values are checked in SIMD on every row.

### What each difference from upstream is worth

`bench/differences.py` builds versions of the solver that do single things upstream's way. Two passes
of 14 interleaved rounds, with the laptop in use; each cell is the median of pass 1 / pass 2 in ms.

| Version | 100M, 413 stations | 50M, 10,000 stations | 20M, long names |
|---|---:|---:|---:|
| This solver | 71.0 / 70.0 | 130.3 / 133.3 | 178.8 / 186.2 |
| No lookup of displaced names in the loop | 74.1 / 71.4 | 145.5 / 147.1 | 236.2 / 265.3 |
| Slow path checks bytes one by one | 76.2 / 71.9 | 133.3 / 135.7 | 196.1 / 208.2 |
| 32 MiB mappings | 78.5 / 76.2 | 131.3 / 134.5 | 180.3 / 194.6 |
| Lanes extracted one by one | 75.6 / 75.4 | 133.8 / 133.4 | 174.6 / 183.7 |
| No seed search | 77.0 / 72.5 | 132.3 / 129.2 | 179.0 / 185.0 |
| Hash of 8 bytes and the length | 73.9 / 68.9 | 136.7 / 134.6 | 176.7 / 192.8 |
| Long names hashed by 16 bytes and length | 73.8 / 70.2 | 134.1 / 131.2 | 165.2 / 176.3 |
| All seven upstream's way | 108.9 / 105.8 | 220.6 / 222.7 | 230.3 / 251.8 |
| All but the lookup of displaced names | 92.9 / 94.9 | 140.1 / 139.0 | 185.7 / 191.5 |
| All but the faster slow path | 93.4 / 92.4 | 163.0 / 155.7 | 223.1 / 232.5 |
| Upstream's solver | 80.4 / 78.5 | 225.6 / 227.8 | 286.6 / 320.6 |

- With 10,000 stations the seven differences account for the gap, and the lookup for most of it.
- On the other two files the "all seven" version does not match upstream, so other differences matter.
- The long-name hash is slower than upstream's on this file. It reads the whole name, which protects
  against many long names with the same start.
- On 1B rows, 32 MiB mappings raise peak RSS from 47 to 344 MiB.

Raw output: [`results/2026-12-30-differences.txt`](results/2026-12-30-differences.txt).

### Tried and not kept

| Idea | Result |
|---|---|
| Smaller tables on 100M (4,096 / 8,192 / 16,384 slots, against 72.1 ms at 32,768) | 85.9 / 73.2 / 70.1 ms. 16,384 was within noise and leaves less room for 10,000 stations |
| 512 KiB blocks | 74.0 ms, against 71.4 at 1 MiB and 68.1 at 2 MiB |
| `--opt 3 --lto thin` | 69.7 ms against 71.4: within noise |
| Profile-guided build | 69.5 ms against 71.4: within noise |
| Slot numbers through memory as well (v7a) | 75.4 ms, against 73.5 without |
| Read-ahead on the cold 1B file | 3.24-3.70 s, against 3.56-3.71 without; it slowed cached reads from 44 to about 52 ms |

### Reading strategies

Reading only, no parsing, 100M file cached, 12 threads, average of 9 passes in one process:

| Strategy | ms |
|---|---:|
| Positioned reads of 64 / 256 / 1,024 KiB | 43.8 / 44.1 / 82.9 |
| Map and unmap 1 / 4 / 32 / 128 MiB blocks | 44.1 / 50.7 / 55.9 / 68.3 |
| The same with `MAP_POPULATE`, 1 / 32 MiB | 83.2 / 75.5 |

## Correctness

- `tests/check.py` compares the solver with a separate Python implementation: 666 files, 329 of
  them malformed, each at 1, 2 and 12 threads, with 0 failures. All 14
  versions pass the suite, with 180 to 882 files each: fewer for the ones that start slowly.
- The C, C++ and Odin ports also pass with address sanitizers (leak checks off), Zig with safety
  checks on, and Rust with debug assertions.
- All 14 versions give the same output on the three cached files, and the published answer on 1B rows.
- It covers empty files, missing final newlines, rounding ties, every value from -99.9 to 99.9,
  names of 1 to 100 bytes, 10,000 stations, rows on block edges and random corruption.
- On the 10M, 100M and both 10,000-station files the output is identical to the C program's.
- On 1B rows the output matches upstream's published answer.

## Limits

- One laptop, one day. Background load was only controlled in the quiet session.
- The solver was tuned on this CPU. Not tested on AMD or ARM.
- Names over 100 bytes are refused, as the challenge allows. Upstream accepts longer ones.
- UTF-8 is not checked, and the file must not shrink during a run.
- The design was tuned in Blood first. Each port then got a short tuning pass, not an equal effort.
- One author, one workload: this does not show which language is faster in general.
- Peak RSS for Python is its largest single process, not the total of all 12.

## Credit

The eight-cursor SIMD design, the masked 32-byte keys, the vector value parsing and the shuffle
order come from studying upstream's MIT-licensed `blood_1brc.blood`. Upstream also maps the
file in pieces and packs the row count with the sum. The 2 MiB blocks, seed search, lane passing,
collision lookup and long-name table are this project's.

## Reproduce

```sh
./build.sh                    # all versions, or name some: ./build.sh blood c rust
python3 tests/check.py build/bloodline_blood
bench/all.sh                  # the full comparison, about 14 minutes
python3 bench/warm.py data/100m.txt 40 build/bloodline_blood build/ref_blood build/ref_c build/ref_rust
```

`bench/gen10k.c` writes the two 10,000-station files; `README.md` has the commands.

`build.sh` expects Blood in `~/.blood`, and clang, Rust, Go, Node.js and Python on the `PATH`. Zig,
LDC, Odin, Swift, .NET, the JDK and Julia are the official archives, unpacked in `toolchains/zig`,
`ldc`, `odin`, `swift`, `dotnet`, `jdk` and `julia`. On Arch-based systems Swift also needs
`toolchains/lib/libncurses.so.6` linked to `/usr/lib/libncursesw.so.6`.

`build/ref_*` are upstream's programs, built from the commit above with the flags in Setup.
`build/`, `data/` and `toolchains/` are not in git.
