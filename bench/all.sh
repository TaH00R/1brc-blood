#!/bin/bash
# The full comparison of all versions, one program at a time. Takes about 12 minutes.
cd "$(dirname "$0")/.." || exit 1
fast=(blood c cpp rust zig d odin swift go csharp)
bins() { printf 'build/bloodline_%s ' "$@"; }
hash=136eeb99f5bc39946b2d3a36ca8e4c18e436e7f98567f4724d91f3b1e2503533
date -Is; uptime
for file in 100m 10k_50m 10klong_20m; do
    echo "== $file cached, compiled versions, 25 rounds"
    python3 bench/warm.py data/$file.txt 25 $(bins "${fast[@]}") 2> /dev/null
    echo "== $file cached, managed runtimes, 7 rounds"
    python3 bench/warm.py data/$file.txt 7 $(bins java julia javascript) 2> /dev/null
    echo "== $file cached, Python, 3 rounds"
    python3 bench/warm.py data/$file.txt 3 $(bins python) 2> /dev/null
done
echo "== 100m, 1 thread pinned, 7 rounds"
python3 bench/one_thread.py data/100m.txt 100000000 7 $(bins "${fast[@]}")
echo "== 1b cold, 5 rounds"
python3 bench/cold.py data/1b.txt $hash 5 $(bins "${fast[@]}" java julia javascript) 2> /dev/null
echo "== 1b cold, Python, 2 rounds"
python3 bench/cold.py data/1b.txt $hash 2 $(bins python)
date -Is; uptime
