"""Interleaved user-mode counters on one pinned P-core: one_thread.py FILE ROWS ROUNDS BINARY..."""
import os, statistics as S, subprocess, sys
F, rows, rounds, *B = sys.argv[1:]
E = ["instructions", "cycles", "branch-misses"]
R = {b: [] for b in B}
for r in range(int(rounds)):
    for b in B if r % 2 else B[::-1]:
        p = subprocess.run(["taskset", "-c", "2", "perf", "stat", "-x,", "-e", ",".join(f"cpu_core/{e}/u" for e in E), b, F],
                           stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, text=True, env={**os.environ, "BLOOD_THREADS": "1"})
        R[b].append([int(l.split(",")[0]) / int(rows) for l in p.stderr.splitlines() if "cpu_core" in l])
for b, v in R.items():
    i, c, m = (S.median(x[k] for x in v) for k in range(3))
    print(f"{b:18} per row: {i:5.1f} instructions  {c:5.1f} cycles (min {min(x[1] for x in v):.1f})  {m:.4f} branch misses")
