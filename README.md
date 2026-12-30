# One Billion Rows in Blood

A [One Billion Row Challenge](https://github.com/gunnarmorling/1brc) solver in
[Blood](https://github.com/anomalyco/blood), a pre-alpha language, and ports of it to 13 others.

The task: read a text file of a billion `station;temperature` rows, then print the minimum, mean and
maximum for every station. This solver does it in **3.26 seconds** on a laptop, using 45 MiB of memory.

**Write-up:** [One Billion Rows in Blood](https://arch.tahoor.dev/blogs/one-billion-rows/)

## Results

Median times on an Intel i5-13420H with 12 threads. The 1B file was read from disk with a cold
cache. The other files were already in memory.

| Language | 1B rows | 100M rows | 50M rows, 10,000 stations | 20M rows, long names |
|---|---:|---:|---:|---:|
| **Blood** | 3.26 s | 67.2 ms | 132.5 ms | 178.4 ms |
| C | 3.31 s | 65.5 ms | 124.2 ms | 167.3 ms |
| C++ | 3.28 s | 76.0 ms | 145.9 ms | 185.6 ms |
| Rust | 3.26 s | 68.5 ms | 126.7 ms | 175.2 ms |
| Zig | 3.28 s | 68.3 ms | 127.5 ms | 182.0 ms |
| D | 3.29 s | 65.5 ms | 127.2 ms | 207.0 ms |
| Odin | 3.25 s | 65.1 ms | 126.1 ms | 202.2 ms |
| Swift | 3.25 s | 65.3 ms | 140.0 ms | 242.4 ms |
| Go | 3.29 s | 78.6 ms | 187.8 ms | 217.6 ms |
| C# | 3.28 s | 65.8 ms | 136.8 ms | 211.8 ms |
| Julia | 3.51 s | 236.6 ms | 300.8 ms | 415.2 ms |
| Java | 5.26 s | 536.8 ms | 826.5 ms | 1,364.3 ms |
| JavaScript | 8.13 s | 658.1 ms | 607.5 ms | 588.1 ms |
| Python | 53.32 s | 5,150 ms | 4,244 ms | 2,323 ms |

- The ten compiled versions tie on 1B rows because they are all waiting for the SSD.
- Blood through Julia run the same eight-lane SIMD algorithm. Java, JavaScript and Python use
  different inner loops, so don't compare them as if they ran the same code.
- This is one workload on one laptop, and the design was tuned in Blood first. It is not a ranking
  of languages.

[MEASUREMENTS.md](MEASUREMENTS.md) has the method, every optimization step, what the ports needed
and the limits. Raw output is in [results/](results/).

## How it works

1. Workers claim 2 MiB blocks of the file from a shared counter, and map and unmap each one.
2. Inside a block, eight cursors each take one row per pass. Names are matched and values parsed
   with AVX2.
3. Each worker has its own hash table, and looks for a hash seed that gives every name its own slot.
4. The tables are merged, sorted and printed.

Every row is checked. A malformed file is refused with exit code 2.

## Run it

You need Linux on an x86-64 CPU with AVX2, plus Blood and the compilers for the versions you want.
[MEASUREMENTS.md](MEASUREMENTS.md#reproduce) says where each one is expected.

```sh
./build.sh blood c rust                 # or ./build.sh for all 14
build/bloodline_blood data/100m.txt     # BLOOD_THREADS=4 sets the number of workers
python3 tests/check.py build/bloodline_blood
```

The test files are not in this repository. Upstream's
[`gen_1brc.c`](https://github.com/anomalyco/blood/blob/main/bench/1brc/gen_1brc.c) makes the
413-station files and `bench/gen10k.c` makes the other two:

```sh
mkdir -p data
gen_1brc 100000000 data/100m.txt
gen_1brc 1000000000 data/1b.txt         # 13.8 GB
gen10k 50000000 24 > data/10k_50m.txt
gen10k 20000000 100 > data/10klong_20m.txt
```

`bench/all.sh` runs the full comparison, which takes about 14 minutes.

## Credit

The eight-cursor SIMD design, the masked 32-byte name keys, the vector value parsing and the shuffle
order come from studying upstream's `blood_1brc.blood`. Upstream also maps the
file in pieces and packs the row count with the sum. The 2 MiB blocks, seed search, lane passing,
collision lookup and long-name table are this project's.

## License

[MIT](LICENSE), the same as upstream, whose copyright line is included for the parts credited above.
