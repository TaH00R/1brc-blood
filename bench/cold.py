"""Interleaved cold-cache runs: cold.py FILE EXPECTED_SHA256 ROUNDS BINARY...

Evicts FILE from the page cache before every run (no root needed). A binary named `ra` is the
read-only floor (read_only.c): it gets extra arguments and its output is not checked.
"""
import hashlib, os, random, statistics as S, subprocess, sys, tempfile, time
F, want, rounds, *B = sys.argv[1:]
swap = lambda: sum(int(l.split()[1]) for l in open("/proc/vmstat") if l.startswith("pswpout ")) * 4 / 1024
R = {b: [] for b in B}
for r in range(int(rounds)):
    order = B[:]; random.Random(r).shuffle(order)
    for b in order:
        floor = b.endswith("/ra")
        fd = os.open(F, os.O_RDONLY); os.posix_fadvise(fd, 0, 0, os.POSIX_FADV_DONTNEED); os.close(fd); time.sleep(.5)
        with tempfile.TemporaryFile() as out:
            s0 = swap(); t = time.perf_counter()
            p = subprocess.Popen([b, F] + (["12", "0"] if floor else []), stdout=out)
            _, status, ru = os.wait4(p.pid, 0); e = time.perf_counter() - t
            out.seek(0); ok = status == 0 and (floor or hashlib.sha256(out.read()).hexdigest() == want)
        R[b].append((e, ru.ru_maxrss / 1024, swap() - s0, ok))
for b, v in R.items():
    print(f"{b:18} median {S.median(x[0] for x in v):.2f}s  range {min(x[0] for x in v):.2f}-{max(x[0] for x in v):.2f}  peak RSS {max(x[1] for x in v):.0f} MiB  swapped out {S.median(x[2] for x in v):.0f} MiB/run  correct {all(x[3] for x in v)}")
