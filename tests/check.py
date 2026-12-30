#!/usr/bin/env python3
"""Differential tests: compare a 1BRC binary with a slow, independent oracle.

usage: check.py BINARY [--seeds N]
"""
import os, random, re, subprocess, sys, tempfile
from concurrent.futures import ThreadPoolExecutor

SPAN = 1 << 21
CORE = SPAN - 4096


ROW = re.compile(rb"[^;\n]{1,100};-?[0-9]{1,2}\.[0-9]")


def oracle(data: bytes) -> bytes | None:
    """Expected stdout, or None if the input is malformed."""
    lines = data.split(b"\n")
    if lines[-1] == b"":
        lines.pop()
    if not all(map(ROW.fullmatch, lines)):
        return None
    agg = {}
    for line in lines:
        name, value = line.split(b";")
        v = int(value.replace(b".", b""))
        a = agg.setdefault(name, [v, v, 0, 0])
        a[0] = min(a[0], v); a[1] = max(a[1], v); a[2] += v; a[3] += 1
    f = lambda t: f"{'-' if t < 0 else ''}{abs(t) // 10}.{abs(t) % 10}".encode()
    # floor(mean + 1/2): nearest tenth, ties toward positive infinity
    row = lambda n, a: n + b"=" + f(a[0]) + b"/" + f((2 * a[2] + a[3]) // (2 * a[3])) + b"/" + f(a[1])
    return b"{" + b", ".join(row(n, agg[n]) for n in sorted(agg)) + b"}\n"


def fmt(t): return f"{'-' if t < 0 else ''}{abs(t) // 10}.{abs(t) % 10}".encode()


def name(r, lo, hi):
    n = r.randint(lo, hi)
    out = b""
    while len(out) < n:
        c = r.choice("abcdefghijklmnopqrstuvwxyzABCDEF -.'(),éüñøß東京Ω🌍").encode()
        if len(out) + len(c) <= n:
            out += c
    return out


def rows(r, names, size, lo=-999, hi=999):
    out, total = [], 0
    while total < size:
        line = r.choice(names) + b";" + fmt(r.randint(lo, hi)) + b"\n"
        out.append(line); total += len(line)
    return b"".join(out)


def cases(seeds):
    yield "empty", b""
    yield "one row", b"a;0.0\n"
    yield "no final newline", b"a;-0.1\nb;99.9"
    yield "minus zero", b"a;-0.0\n"
    yield "extremes", b"x;-99.9\nx;99.9\ny;-99.9\nz;99.9\n"
    yield "ties", b"p;0.1\np;0.2\nn;-0.1\nn;-0.2\nm;-0.1\nm;0.0\nq;0.0\nq;0.1\n"
    yield "every value", b"".join(b"v;" + fmt(t) + b"\n" for t in range(-999, 1000))
    yield "every name length", b"".join(b"L" * n + b";" + fmt(n) + b"\n" for n in range(1, 101)) * 3
    yield "shared prefixes", b"".join(b"same prefix here %d;1.0\n" % i for i in range(3000)) * 2
    yield "same 16 bytes, xor-equal words", b"abcdefghabcdefgh;1.0\nxxxxxxxxxxxxxxxx;2.0\nyyyyyyyyyyyyyyyy;3.0\n" * 50
    yield "nul bytes in names", (b"\0;1.0\n\0\0;2.0\n" + b"\0" * 32 + b";3.0\n" + b"\0" * 33 + b";4.0\n") * 40
    good = b"aa;1.0\nbb;-22.2\n" * 40
    for bad in (b"\n", b";1.0\n", b"x\n", b"x;\n", b"x;1\n", b"x;1.\n", b"x;.1\n", b"x;1.23\n", b"x;123.4\n", b"x;--1.0\n",
                b"x;+1.0\n", b"x;1,0\n", b"x;a.0\n", b"x;1.a\n", b"x;1a.0\n", b"x;1.0 \n", b"x;1.0\r\n", b"x;y;1.0\n", b"x;-.1\n",
                b"x;:.0\n", b"x;/.0\n", b"aa;1.0bb;2.0\n", b"aa\nbb;1.0\n", b"L" * 101 + b";1.0\n", b"L" * 5000 + b";1.0\n",
                b"L" * 5000, b"aa;1.0;\n", b"aa;9.99\n", b"aa;-1.0x\n", b"aa;11.0x\n"):
        for where, data in (("alone", bad), ("first", bad + good), ("middle", good + bad + good), ("last", good + bad), ("late", good * 4000 + bad + good * 4000)):
            yield f"bad row {bad[:12]!r} {where}", data
    for seed in range(seeds * 15):
        r = random.Random(~seed)
        data = bytearray(rows(r, [name(r, 1, 40) for _ in range(30)], r.choice([300, 9000, 60_000])))
        for _ in range(r.randint(1, 2)):
            data[r.randrange(len(data))] = r.choice(b";\n.-0959a\0:/ ")
        yield f"mutated {seed}", bytes(data)
    long = b"L" * 9000 + b";1.0\n"
    yield "long row over a block edge", rows(random.Random(1), [b"abc", b"de"], CORE - 4000) + long + good
    for seed in range(seeds):
        r = random.Random(seed)
        kinds = [(413, 3, 26), (10000, 1, 100), (10000, 4, 31), (50, 29, 34), (2000, 90, 100), (1, 1, 1), (26, 1, 2)]
        count, lo, hi = kinds[seed % len(kinds)]
        names = sorted({name(r, lo, hi) for _ in range(count)})  # sets of bytes have no stable order
        yield f"random {seed}: {count} names of {lo}-{hi}", rows(r, names, r.choice([5_000, 100_000, 3_000_000, 5_000_000]))
        # File length and row starts right around a block edge.
        base = rows(r, names[:400], CORE * r.randint(1, 2) - 300)
        edge = CORE * (len(base) // CORE + 1)
        pad = edge - len(base) + r.randint(-12, 12)
        while pad > 107: base += b"Q" * 40 + b";1.0\n"; pad -= 45
        if pad >= 7: base += b"Z" * (pad - 5) + b";1.0\n"
        yield f"edge {seed}", base
        yield f"edge+ {seed}", base + rows(r, names[:400], r.choice([10, 200, 4096, 9000]))


def main():
    binary = os.path.abspath(sys.argv[1])
    seeds = int(sys.argv[sys.argv.index("--seeds") + 1]) if "--seeds" in sys.argv else 28
    bad = done = refused = 0
    with tempfile.TemporaryDirectory() as d, ThreadPoolExecutor(4) as pool:
        def run(item):
            i, (label, data) = item
            path = f"{d}/{i}"
            with open(path, "wb") as f: f.write(data)
            want, fails = oracle(data), []
            for threads in (1, 2, 12):
                p = subprocess.run([binary, path], capture_output=True, env={**os.environ, "BLOOD_THREADS": str(threads)})
                if (p.returncode, p.stdout) != ((2, b"") if want is None else (0, want)):
                    fails.append(f"{label} threads={threads} exit={p.returncode} {p.stderr[:200]!r}")
            os.unlink(path)
            return fails, want is None
        for fails, invalid in pool.map(run, enumerate(cases(seeds))):
            done += 1; refused += invalid
            for f in fails: bad += 1; print("FAIL", f)
    print(f"{done} files ({refused} malformed) x 3 thread counts, {bad} failures")
    sys.exit(bad > 0)


main()
