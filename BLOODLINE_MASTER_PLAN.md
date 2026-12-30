# BLOODLINE
## One billion rows. Fourteen languages. One reproducible experiment.
**Master development specification · 30 December 2026**

**Repository:** `bloodline` (proposed)  
**First public release:** target within 24 hours of kickoff  
**Expanded release:** target within 48–72 hours, subject to measured runtime and toolchain availability  
**Status:** proposed research project; no performance measurements have been collected yet.

---

## 1. Mission

Build an independently reproducible implementation and performance comparison of the One Billion Row Challenge (1BRC), with Blood as the principal subject. Determine how it compares with established systems languages and managed runtimes on identical data, comparable algorithms and controlled hardware.

Do not set out to prove superiority. Report where Blood is competitive, where it falls behind, what compiler limitations arise, and what changes improve performance. A negative result is still a useful result.

Primary questions:

1. How does Blood compare with C, C++, Rust, Zig, Go and Java under identical algorithmic constraints?
2. How much performance is attributable to parallelism, parsing, hash-table design, memory layout and SIMD?
3. How do memory usage, compilation cost, executable size and developer effort differ?
4. How does behavior change between x86-64 and ARM64?
5. Are Blood's compiler, standard library and safety abstractions mature enough for this workload?

Blood's upstream benchmark repository lists 1BRC as a pending benchmark at the time of initial research. Do not claim to be the first implementation without checking current upstream work and other public repositories. Recheck at kickoff and publication. This project is an independent study, not an entry in the closed original Java competition.

### References

- Original challenge and specification: https://github.com/gunnarmorling/1brc
- Blood compiler: https://github.com/anomalyco/blood
- Blood documentation: https://blood-lang.org/
- Blood benchmark project: https://github.com/anomalyco/blood-benchmarks

Pin revisions and toolchain versions once development begins. Verify actual Blood syntax, CLI commands, standard-library APIs, ownership rules, native target support and SIMD capabilities against the installed release. Never invent APIs or infer measured performance from promotional claims.

---

## 2. Release strategy

| Release | Must contain | Exclude until ready |
|---|---|---|
| v0.1.0, first 24h | Public repo; dataset and reference oracle; harness; Blood plus six primary language implementations where feasible; verified initial x86-64 measurements; limitations; article and raw data | Website, all 14 languages, cross-architecture claims without data |
| v0.2.0, 48–72h target | Extended language set; ARM64 runs where supported; improved optimization and profiling; updated article | Untested performance claims |
| v1.0.0 | All feasible benchmark classes; reproducibility audit; stable tools and documentation; static results website if useful | Unverified or incomparable leaderboard entries |

If the 24-hour deadline is at risk, prioritize a verified Blood run and comparison against C, Rust and Go, then publish an explicitly preliminary release. Add remaining primary languages shortly after. Never present missing rows as zero or substitute invented timings.

### Language matrix

| Priority | Language | Toolchain candidate | Why |
|---|---|---|---|
| P0 | Blood | Official pinned native release | Research subject |
| P0 | C | Clang or GCC | Native low-level baseline |
| P0 | C++ | Clang++ or G++ | Mature optimized native code |
| P0 | Rust | rustc/Cargo | Ownership and systems performance |
| P0 | Zig | Zig | Allocation control and native code |
| P0 | Go | Go | GC, concurrency and simplicity |
| P0 | Java | OpenJDK | Original challenge ecosystem |
| P1 | C# | .NET SDK | Managed runtime and SIMD |
| P1 | Swift | Swift toolchain | Native code, Apple ecosystem |
| P1 | D | LDC | Native code and systems abstractions |
| P1 | Odin | Odin | Data-oriented implementation |
| P1 | Julia | Julia | JIT and numerical tooling |
| P1 | Python | CPython | High-level reference and baseline |
| P1 | JavaScript | Node.js/V8 | Dynamic managed runtime baseline |

Choose and record actual supported compiler versions and targets; candidate tools are not promises of installation. An unsupported target is a documented N/A, not a failed speed test. A pure implementation must not delegate parsing or aggregation to a different language via FFI. Specify any necessary system calls, runtime libraries or accelerators transparently. No GPU or distributed processing in the primary comparison.

---

## 3. Problem and correctness contract

Read a UTF-8 text file with one record per line:

```text
Delhi;21.0
Guwahati;27.5
Delhi;-1.0
Guwahati;22.5
```

Expected result:

```text
{Delhi=-1.0/10.0/21.0, Guwahati=22.5/25.0/27.5}
```

Compute minimum, arithmetic mean and maximum for each station. Sort station names according to the original challenge contract and format all measurements with one decimal place. Output only the canonical result to stdout; diagnostics go to stderr.

- Use signed fixed-point integer tenths for exact parsing; e.g. -12.3 becomes -123.
- Use signed 64-bit sum and sufficiently wide count (64-bit preferred). One billion readings can overflow a 32-bit sum.
- Do not round partial means. Merge sums/counts first, then round final means using the upstream specification/oracle. Specifically test negative ties and reproducing the original Java reference behavior. Do not rely on generic language rounding defaults.
- Match original input limits, measurement ranges, name length and distinct-name assumptions only after reading the pinned upstream contract.
- Test ordering for non-ASCII station names against the reference; distinguish byte order, Unicode order and reference-language ordering rather than assuming they match universally.
- Valid challenge data is the timed workload. Define any additional malformed-input behavior separately; do not quietly drop records. If a fast parser assumes validated input, document that explicitly.
- Partition boundaries must be aligned to full records, with no duplicated/dropped line; support empty input and final line without newline in robustness tests if accepted by the extended contract. Treat CRLF as a separate compatibility test, not the default timed format.

### Datasets

Generate deterministic corpora using the upstream generator or a separately documented reproducible generator that preserves the challenge format. Record generator revision, command, seed where supported, bytes, SHA-256, row count and station count. Do not commit giant datasets; provide generation instructions. Use the exact same underlying file across languages.

| Corpus | Rows | Purpose |
|---|---:|---|
| tiny | 0–1,000 | Handcrafted correctness |
| small | 1,000,000 | Fast development and cross-checks |
| medium | 10,000,000 | Smoke benchmarks |
| large | 100,000,000 | Optimization |
| scale | 500,000,000 | Scaling curves, later release |
| full | 1,000,000,000 | Primary published experiment |

Full file size is generator-dependent (commonly around 13 GB). Check actual available disk; reserve headroom for dataset, builds and logs. Never allocate a full in-memory copy on a limited-memory machine. Create station-distribution variations later: uniform/skewed, high-cardinality, varying name lengths, and non-ASCII. Label synthetic variants explicitly.

### Oracle and tests

Use a pinned upstream reference implementation for supported datasets and a separately written slow oracle for hand-crafted and generated small cases. Cross-check the two before benchmarking. Record canonical output hashes and independently check row counts.

Required test groups:

- Positive/negative/zero readings, min/max, rounding ties, very large sums, singleton station.
- Shared name prefixes, hash collisions, long and non-ASCII names, many stations.
- Empty/single-line inputs, newline on chunk boundary, close-to-boundary records and final record.
- Thread counts 1, 2, 4, 8 and supported maximum; more workers than records.
- Random differential tests against oracle with reproducible seeds.
- Merge associativity and conservation of sum/count; deterministic canonical output.
- Bad input and I/O failure behavior for documented extended contract.
- Regression fixtures for every Blood compiler/runtime issue found.

A run that produces a mismatched result or exits nonzero is invalid. Do not rank it by speed. Validate every measured run, preferably hashing captured stdout outside the timed process.

---

## 4. Fair comparison tiers

Keep separate leaderboards. Do not mix variants into a single headline ranking.

### A — Idiomatic
Readable, normal language implementation; buffered I/O and ordinary standard-library dictionary; straightforward parsing and per-station aggregation. Initially single-threaded. Parallel idiomatic variants may be separately measured. Record line count and dependencies.

### B — Algorithmically equivalent
The primary comparative tier. All languages use the same key algorithmic design and fixed-point math: byte-oriented streaming/chunk reading, newline-safe partitioning, same worker count, local aggregation, final merge and canonical formatting. Agree on a specific hash algorithm/table scheme and load factor if comparing custom hash maps. Use collision-safe key equality. If a runtime cannot support an exact mechanism, document the deviation and avoid calling that row strictly equivalent.

### C — Unrestricted CPU optimization
Language-specific optimizations allowed, with correct generic output and the same input; compiler target tuning, mmap, SIMD, SWAR, branchless parsing, customized maps and native safe abstractions. No dataset-specific answers, station preloading from the dataset, external native parser/aggregator, discarded data or cached prior result. Separate safe-only and unsafe-enabled variants when applicable. State safety/FFI status per variant; Blood is pre-alpha and zero explicitly unsafe operations is not a guarantee of soundness.

Never claim that a benchmark establishes universal language speed. It describes a particular workload, hardware, toolchain, implementation and test conditions.

---

## 5. Implementation architecture

```text
Input file
  -> buffered reads / mmap (if API and platform support it)
  -> newline-aligned ranges or complete record chunks
  -> worker-local byte scanning and integer parsing
  -> worker-local aggregations
  -> deterministic merge
  -> reference-compatible sorted formatting
  -> stdout
```

Suggested record representation (pseudocode):

```text
Stats {
  min: i32
  max: i32
  sum: i64
  count: u64
}
```

Version ladder: baseline sequential; buffered byte parser; fixed-point parser; allocation reduction; parallel partitions; custom hash table; mmap variant; vectorized delimiter search; branch reduction; profile-driven layout and tuning. Keep each stage reproducible, with before/after measurements and regression tests. Use byte slices without copying where ownership permits; never hold views into mutable or released buffers. Avoid locks per row: use independent maps and one final merge.

### Blood-first technical spike (first 60–90 minutes)

1. Install official release following docs; record version, source commit if discoverable, target and install method.
2. Compile trivial CLI and correct tiny dataset.
3. Verify supported binary output/build options, file and byte-buffer APIs, string/map semantics, integer conversions, structured concurrency, SIMD primitives, and availability of mmap or read-at APIs.
4. Run unit and differential tests, then 1M and 10M rows.
5. Decide supported path based on actual observations. Prefer buffered reads when mmap is absent. If parallel APIs prove limited, publish a valid single-thread result first and mark parallel as pending.
6. If a compiler bug occurs, isolate a minimal reproducer with version, input, expected/actual result and diagnostic; do not patch compiler output or silently use C for Blood's hot path.
7. Profile before optimizing. Blood's API changes before 1.0; pin version, keep source buildable and document known issues.

Inspect upstream Blood skills/AGENTS instructions for working in upstream source. Do not modify or publish upstream code without following those repository rules.

---

## 6. Repository and interface

```text
bloodline/
├── README.md
├── LICENSE
├── CONTRIBUTING.md
├── AGENTS.md
├── METHODOLOGY.md
├── REPRODUCIBILITY.md
├── RESULTS.md
├── CHANGELOG.md
├── implementations/
│   ├── blood/{idiomatic,equivalent,optimized}/
│   ├── c/
│   ├── cpp/
│   ├── rust/
│   ├── zig/
│   ├── go/
│   ├── java/
│   └── ... (same tier convention)
├── benchmark/
│   ├── cli.py
│   ├── runner.py
│   ├── registry.toml
│   ├── metrics.py
│   ├── validate.py
│   └── report.py
├── datasets/
│   ├── manifest.json
│   ├── fixtures/
│   └── README.md
├── tests/
│   ├── differential/
│   ├── integration/
│   └── benchmark_harness/
├── scripts/
│   ├── bootstrap.sh
│   └── generate.py
├── results/
│   └── <campaign-id>/{environment.json,runs.jsonl,summary.csv,README.md}
├── research/
│   ├── compiler-issues/
│   ├── optimization-log.md
│   └── article.md
└── website/   # after measured results only
```

Use Python 3 and uv for the orchestration harness; Python is not involved in the timed native program's computation. Keep harness dependencies minimal. Each implementation must have a documented build/run command and supported options in a machine-readable registry. Do not require containers for primary runs; optional containerized correctness tests are useful.

Proposed common application CLI: `PROGRAM --input PATH --threads N`. Wrapper adapters may normalize differing language conventions, but should exec the target rather than include unrelated work in measured times. Build separately.

Example proposed commands (implement before documenting as supported):

```bash
uv run python -m benchmark.cli doctor
uv run python -m benchmark.cli generate --rows 1000000
uv run python -m benchmark.cli build --language blood --tier idiomatic
uv run python -m benchmark.cli verify --language blood --tier idiomatic
uv run python -m benchmark.cli run --languages blood,c,cpp,rust,zig,go,java \
  --tier equivalent --dataset full --threads 8 --runs 10 --cache warm
uv run python -m benchmark.cli report --campaign <campaign-id>
```

Do not launch full campaigns automatically with privileged operations. Provide dry-run command planning, explicit run limits, timeout, disk check, cancellation, cleanup, individual run receipts and resumable campaigns. Never alter a user's OS settings without consent.

---

## 7. Experimental methodology

### Hardware and controls

Primary machine: user's Acer Nitro V15, Intel 13th-generation i5, 16 GB RAM, Linux CachyOS, x86-64. Secondary: user's ARM64 MacBook Neo (8 GB shared memory, macOS). Confirm exact CPU model, core topology, ISA support, RAM, storage, OS/kernel, compiler/runtime versions, available disk, battery/power profile, filesystem and thermal state at runtime. Do not claim architecture alone causes differences across two different computers.

- Use AC power where possible; record power profile, performance governor, and background load.
- Avoid running competitors or unrelated heavy work simultaneously; randomize or interleave measured run order to reduce thermal bias.
- Begin with a manageable 1/available-threads grid; expand to 2/4/8 and available logical CPU count. Record heterogeneous core effects and actual worker counts. Separate affinity-pinned results from unpinned results.
- Record CPU target flags; report portable release and host-tuned variants separately where supported.
- Build optimized releases. Compiler-specific equivalent settings need not have identical flags; record source commit, commands, toolchain, profile-guided optimization and LTO if used.
- Use comparable timeout and failure criteria. Do not compare runs with different data, cache policy, worker count, optimization class or hardware as if identical.
- For JVM/.NET/V8/Julia, report process-start-to-exit timings including runtime initialization/JIT. If measuring warmed in-process throughput, use a distinct experiment and explain setup.
- Never call an ordinary second run a guaranteed warm-cache result on a machine smaller than the dataset. Verify/cache-characterize where possible; label as repeated-run cache state otherwise. Cold-cache attempts must use a documented method, should not require privileged cache drops silently, and may be omitted if not reproducible. No comparisons between known cold and warm conditions.

### Timing and sample strategy

Primary outcome: wall-clock duration from process launch through successful exit, including file I/O, parsing, aggregation and stdout formatting; exclude compilation and independent correctness verification. Capture stdout consistently without terminal overhead. Use a monotonic high-resolution clock. Record user and system CPU time, peak RSS with platform-correct units and exit status. Clean up captured outputs without affecting verified hashes.

For the first release, aim for 3–5 measured samples per primary configuration; state sample count and limited confidence, and prioritize at least 5 where feasible. For confirmed claims, collect 10+ samples, with median, min/max, standard deviation or MAD, and individual sample times. Use percentiles only with adequate sampling and disclose calculation method. If p95 is not meaningful for a small sample, omit it.

Optional metrics: process CPU utilization, hardware counters, branch/cache misses, energy, binary size, dependency footprint, build time and LOC. Report unavailable counters as null/N/A; profiling overhead must not contaminate primary wall-clock results. On Linux use appropriate perf/system tools where permitted. On macOS use supported platform tools and label differences. Energy measurements should be omitted unless measured reliably.

### Result record schema (required fields)

```json
{
  "campaign_id": "example-not-a-measurement",
  "language": "blood",
  "tier": "equivalent",
  "variant": "buffered",
  "toolchain_version": null,
  "git_commit": null,
  "build_command": null,
  "run_command": null,
  "machine_id": null,
  "dataset_sha256": null,
  "rows": 1000000000,
  "bytes": null,
  "threads_requested": 8,
  "threads_actual": null,
  "cache_policy": "repeated",
  "sample_index": 1,
  "wall_seconds": null,
  "user_cpu_seconds": null,
  "system_cpu_seconds": null,
  "peak_rss_bytes": null,
  "output_sha256": null,
  "correct": null,
  "exit_code": null,
  "status": "not_run"
}
```

Every result must derive from observed process output; example nulls are placeholders, never measurements. Throughput = rows/time, and byte throughput = bytes/time (label SI or IEC units). Compute speedup from matched configurations, and document denominator. Render charts from validated records only, with sample counts and units. Keep raw data append-only; corrections have provenance. Record failed attempts as failed/unsupported/timeouts rather than deleting them.

### Initial campaign (time-budgeted)

1. All available P0 languages: tiny → 1M correctness; 10M medium smoke; 100M screening.
2. Blood and earliest verified peers: one-thread idiomatic and equivalent, then selected multi-thread configurations.
3. Full-size campaign: matching primary configuration, 3–5 samples (more if time allows). Repeated-cache state explicitly labeled; true cold runs only if supported.
4. After first publication: 10+ samples, all feasible tiers, thread scaling, both machines and additional corpora.

A full factorial matrix of 14 languages × 3 tiers × 5 sizes × multiple thread counts × repeats is not a 24-hour deliverable. Schedule it in waves and report what is incomplete.

---

## 8. Sprint plan: first 24 hours

| Elapsed | Owner | Deliverable / checkpoint |
|---|---|---|
| 0–1h | User + Codex | Public repo initialized; license chosen; minimal registry, fixture/oracle and machine inventory; toolchain spike |
| 1–4h | Claude Code | Working Blood baseline, differential tests, parsing and buffered I/O; log compiler limits |
| 1–4h (parallel) | Codex | Harness, dataset manifest, robust timing, validation, JSONL receipts and harness tests |
| 4–7h | Claude Code + Codex | Verified C, C++, Rust, Zig, Go, Java as feasible; common algorithm design and thread contract |
| 7–11h | Claude Code | Blood equivalent/optimized variants; improve other variants fairly; profile bottlenecks |
| 7–11h (parallel) | Codex | Independent implementation audit and cross-language regression tests; correct output ordering and rounding |
| 11–16h | User + Codex | Run selected native x86-64 benchmark campaign; watch disk, thermals and correctness |
| 16–20h | Codex + user | Analyze results, check raw evidence, compare matched rows, note limitations; generate tables/plots |
| 20–24h | User + Claude Code | README, release tag, blog draft, review source and claims, publish initial result |
| 24–48h+ | Both | Additional languages, full repeats, ARM64, optimization comparisons, external feedback |

Parallel work recommendation for your external CLI agents: one owner per implementation directory; one owner for harness/registry changes; isolate worktrees or branches if needed. No agents overwrite each other's changes. The user merges and resolves conflicts. This document does not start or assign live agents.

### Stop/go decisions

- At 4h: if Blood cannot compile a correct tiny implementation, prioritize minimal repro and official API research; do not claim language performance.
- At 8h: if Blood and at least two peers are correct, start screening runs immediately.
- At 16h: if full runs are incomplete, publish only verifiable scale and corpus results with explicit labels, or delay full headline until enough matched data exists.
- At 24h: tag initial release only if reproducible, correctness passes and evidence supports claims. If not, publish a work-in-progress repository with no leaderboard and continue testing.

---

## 9. Publication plan

### Research article outline

Proposed title before results: **One Billion Rows, Multiple Languages: How Does Blood Compare?**
Use “14 languages” only if fourteen actually have verified measurements; otherwise use the measured count.

1. Motivation and background; distinguish independent study from original 1BRC.
2. Exact research question and hypotheses (hypotheses are not results).
3. Hardware, software, source revisions, workload and cache/timing policy.
4. Baseline implementation and shared algorithm.
5. Blood's typed effects, ownership, concurrency and SIMD as relevant to practical implementation; discuss actual limitations.
6. Measured results for comparable configurations with links to raw data and command lines.
7. Optimization progression, supported by profiler output and before/after measurements.
8. Memory, throughput, compiler maturity and trade-offs.
9. Threats to validity: proficiency, toolchain maturity, implementation quality, thermal/cache effects, small samples and machine differences.
10. Reproduction instructions, repository link, license, contributor acknowledgement and AI assistance disclosure.

Explain AI involvement accurately: AI-generated implementation portions, independent review, tests and what the author personally verified. Do not call it peer-reviewed research. Do not claim “first”, “fastest language” or general-purpose performance superiority without strong specific evidence.

### Distribution

- GitHub: public repo, tagged release, raw result artifacts, README and reproducible instructions. Choose an appropriate original-code license and preserve third-party licensing/attribution. Do not redistribute upstream code without following its license.
- Personal blog (user's existing site): complete technical article and charts.
- Reddit: r/programming / r/ProgrammingLanguages where relevant and permitted. Check each community's current rules before posting; avoid mass cross-posting or promotional spam.
- Hacker News: Show HN once an accessible, working project exists; check current submission guidelines.
- Blood upstream: share a relevant technical discussion or small reproducible bug report; avoid claiming results not yet accepted upstream.
- Public forums or author-linked communities: respond to substantive critiques, update results transparently.

No account publishing, repository push, tagging or external posting is performed by this specification. The user reviews actual measurements and drafts before publication.

### Draft announcement — use only after evidence is ready

> I’ve been experimenting with Blood, a new systems programming language, through the One Billion Row Challenge.
>
> Instead of testing it in isolation, I built a reproducible comparison with [verified languages], using the same dataset and documented benchmark conditions. The repo includes the implementations, correctness checks, raw timings and the optimization process.
>
> A few observations: [insert verified findings with conditions and units].
>
> This is an initial workload-specific comparison, not a general language ranking. I’d especially appreciate suggestions for making the implementations and methodology fairer.
>
> Code: [repository URL]  
> Write-up: [article URL]

---

## 10. Definition of done

### First release checklist

- [ ] Official Blood version and APIs validated; no hypothetical code presented as working.
- [ ] At least Blood plus matched peers measured on one machine.
- [ ] All published measurements passed verification; raw receipts and dataset manifest available.
- [ ] Build, test and run commands independently exercised.
- [ ] Compiler flags, platform, worker counts, cache policy and sample count recorded.
- [ ] Preliminary limitations and missing variants clearly disclosed.
- [ ] README, methodology, reproducibility and results documentation complete.
- [ ] Article claims match receipts; graphs generated from actual results.
- [ ] Public release and forum draft reviewed by user.

### Expanded release checklist

- [ ] All feasible language implementations and tiers; unsupported combinations documented.
- [ ] Scaling curves, 10+ repeat confirmation, additional memory/profiling evidence where available.
- [ ] ARM64 data independently collected and machine differences qualified.
- [ ] External feedback tracked with reproducible regression cases.
- [ ] Optional static benchmark website uses checked-in validated data only.
- [ ] No uncommitted required files or secrets; final source and result provenance audited.

---

## 11. Master prompt for Claude Code / Codex

Copy this specification into the root of the new repository and use this prompt. Run the agents in separate worktrees or explicitly assign non-overlapping paths.

```text
Implement BLOODLINE from BLOODLINE_MASTER_PLAN.md. Work on the first public
release within a 24-hour target, but never sacrifice correctness or fabricate
benchmark results. Read existing repo instructions and official Blood docs,
pin the installed tools, inspect available CPU, memory and storage and begin
with a small correct Blood implementation.

If assigned Blood/implementations: own only your allocated language paths,
write tests, establish the baseline, implement the shared algorithm and
profile before optimizing. Verify every version against the independent
oracle. Do not invent unsupported Blood APIs or silently delegate to C.

If assigned benchmark infrastructure: own benchmark/, datasets/, harness
tests and generated report tooling. Build the manifest, oracle validation,
dry-run/build/verify/run/report CLI, robust machine capture, raw JSONL
receipts, error handling and reproducibility docs. Independently audit
rounding, partition boundaries and output. Never run a full campaign on
unsupported hardware or spend hours without an explicit checkpoint.

Both: use incremental commits; keep published results tied to exact source
commits and flags; coordinate shared interfaces in the registry; leave other
agents' work untouched. Prioritize the Blood baseline and a small verified
comparison. Use larger corpora only after correctness passes. Distinguish
measured, pending, failed and unsupported entries. Record blockers with
minimal reproducers and fix or document them. Do not auto-push, tag or post
externally; prepare the evidence and publication draft for the user.

At every milestone report implemented paths, tests actually run, observed
results, known limitations, and next concrete actions. Finish with a
reproducible release candidate and a short list of any incomplete work.
```

**Start now:** initialize the repo, copy in this document, verify the Blood toolchain, create the smallest independent oracle and get the first verified run. Branding and web design can wait.
