"""Python version: same blocks, validation and output as blood/main.blood, different inner loop.

CPython cannot run the eight-lane loop. Instead every per-row step is a call that CPython runs in
C: split a block into names and values, turn values into integers with a dictionary, and append
each one to the list of its name. Each list is then summed once per block. Only the standard
library is used. Workers are processes, because of the global interpreter lock.
BLOOD_THREADS sets the worker count, as for the Blood program.
"""

import multiprocessing as mp
import os
import sys
from collections import defaultdict, deque

BLOCK = 1 << 22
ROW_MAX = 107  # longest valid row, with its newline
NAME_MAX = 100

# Every valid value, in tenths. Looking a value up is also what validates it.
VALUES = {
    b"%b%b.%d" % (sign, whole, tenth): (-1 if sign else 1) * (int(whole) * 10 + tenth)
    for sign in (b"", b"-")
    for whole in [b"%d" % n for n in range(100)] + [b"%02d" % n for n in range(10)]
    for tenth in range(10)
}


class BadInput(Exception):
    pass


def add(table, name, low, high, total, count):
    have = table.get(name)
    if have is None:
        table[name] = [low, high, total, count]
        return
    if low < have[0]:
        have[0] = low
    if high > have[1]:
        have[1] = high
    have[2] += total
    have[3] += count


def scan(data, lists, table):
    """Aggregates whole rows; only the last may lack its newline."""
    if data.endswith(b"\n"):
        data = data[:-1]
    # Every newline becomes ";\n", so fields alternate between "\n<name>" and "<value>". A row with
    # too few or too many ';' puts a field where it fails the checks below.
    fields = (b"\n" + data.replace(b"\n", b";\n")).split(b";")
    if len(fields) % 2:
        raise BadInput("malformed row")
    try:
        values = map(VALUES.__getitem__, fields[1::2])
        deque(map(list.append, map(lists.__getitem__, fields[::2]), values), maxlen=0)
    except KeyError:
        raise BadInput("malformed row") from None
    for name, values in lists.items():
        if values:
            if name not in table and not (name.startswith(b"\n") and 1 < len(name) <= NAME_MAX + 1):
                raise BadInput("malformed row")
            add(table, name, min(values), max(values), sum(values), len(values))
            values.clear()


def work(path, size, counter):
    table, lists = {}, defaultdict(list)
    with open(path, "rb", buffering=0) as file:
        while True:
            with counter.get_lock():
                block = counter.value
                counter.value += 1
            start = block * BLOCK
            if start >= size:
                return table
            # One byte before the block shows whether a row starts exactly at `start`.
            first = max(start - 1, 0)
            want = min(start + BLOCK + ROW_MAX, size) - first
            data = os.pread(file.fileno(), want, first)
            while len(data) < want:
                more = os.pread(file.fileno(), want - len(data), first + len(data))
                if not more:
                    raise OSError("file shrank")
                data += more
            begin = 0 if start == 0 else data.find(b"\n") + 1
            if start and begin == 0:
                raise BadInput("malformed row")
            end = len(data)
            if start + BLOCK < size:
                end = data.find(b"\n", start + BLOCK - 1 - first) + 1
                if end == 0:
                    raise BadInput("malformed row")
            if begin < end:
                scan(data[begin:end], lists, table)


def child(pipe, *args):
    try:
        pipe.send(work(*args))
    except (BadInput, OSError) as error:
        pipe.send(error)


def tenths(value):
    return f"{'-' if value < 0 else ''}{abs(value) // 10}.{abs(value) % 10}"


def run(path):
    size = os.stat(path).st_size
    with open(path, "rb"):
        pass
    try:
        width = int(os.environ.get("BLOOD_THREADS", "0"))
    except ValueError:
        width = 0
    if width <= 0:
        width = os.cpu_count()
    width = max(min(width, 64, (size + BLOCK - 1) // BLOCK), 1)
    context = mp.get_context("fork")
    counter = context.Value("Q", 0)
    if width == 1:
        tables = [work(path, size, counter)]
    else:
        pipes, children = [], []
        for _ in range(width):
            ours, theirs = context.Pipe(duplex=False)
            process = context.Process(target=child, args=(theirs, path, size, counter))
            process.start()
            theirs.close()
            pipes.append(ours)
            children.append(process)
        tables = [pipe.recv() for pipe in pipes]
        for process in children:
            process.join()
    merged = {}
    for table in tables:
        if isinstance(table, Exception):
            raise table
        for name, row in table.items():
            add(merged, name, *row)
    # Floor division rounds ties toward positive infinity once half a unit is added.
    cells = (
        b"%b=%b/%b/%b" % (name[1:], tenths(low).encode(), tenths((total * 2 + count) // (count * 2)).encode(), tenths(high).encode())
        for name, (low, high, total, count) in sorted(merged.items())
    )
    sys.stdout.buffer.write(b"{" + b", ".join(cells) + b"}\n")
    sys.stdout.buffer.flush()


def main():
    path = sys.argv[1] if len(sys.argv) > 1 else "measurements.txt"
    try:
        run(path)
    except (BadInput, OSError) as error:
        print(f"bloodline: {path}: {error}", file=sys.stderr)
        sys.exit(2)


if __name__ == "__main__":
    main()
