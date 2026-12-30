// JavaScript version for Node.js: same blocks, tables, validation and output as
// blood/main.blood, with a scalar inner loop. JavaScript has no SIMD and no 64-bit integer that
// is fast enough here, so rows are read a byte at a time. Workers are worker_threads.
// BLOOD_THREADS sets the worker count, as for the Blood program.
import { closeSync, fstatSync, openSync, readSync } from "node:fs";
import { availableParallelism } from "node:os";
import { Worker, isMainThread, parentPort, workerData } from "node:worker_threads";

const BLOCK = 1 << 21;
const NAME_MAX = 100;
const ROW_MAX = 107;
const SLOTS = 1 << 15;
const SLOT_MASK = SLOTS - 1;
const SEMI = 59, LINE = 10, DASH = 45, DOT = 46, ZERO = 48;

class BadInput extends Error {}

/** Open-addressing table over typed arrays; name bytes sit in one growing pool. */
class Table {
  index = new Int32Array(SLOTS);
  hashes = new Int32Array(SLOTS);
  at = new Int32Array(SLOTS);
  length = new Int32Array(SLOTS);
  min = new Int32Array(SLOTS).fill(0x7fffffff);
  max = new Int32Array(SLOTS).fill(-0x80000000);
  // Doubles hold these sums exactly: 1e9 rows * 999 is far below 2^53.
  sum = new Float64Array(SLOTS);
  count = new Float64Array(SLOTS);
  pool = new Uint8Array(1 << 16);
  used = 0;
  size = 1;

  /** Row number of the name `data[from, from + len)`. */
  find(data, from, len, hash) {
    let i = (hash ^ (hash >>> 15)) & SLOT_MASK;
    for (;;) {
      const n = this.index[i];
      if (n === 0) return this.insert(data, from, len, hash, i);
      if (this.hashes[n] === hash && this.length[n] === len) {
        const pool = this.pool, at = this.at[n];
        let k = 0;
        while (k < len && pool[at + k] === data[from + k]) k++;
        if (k === len) return n;
      }
      i = (i + 1) & SLOT_MASK;
    }
  }

  insert(data, from, len, hash, i) {
    if (this.size + 1 >= SLOTS) throw new BadInput("too many names");
    if (this.used + len > this.pool.length) {
      const bigger = new Uint8Array(this.pool.length * 2);
      bigger.set(this.pool);
      this.pool = bigger;
    }
    const n = this.size++;
    this.pool.set(data.subarray(from, from + len), this.used);
    this.at[n] = this.used;
    this.used += len;
    this.length[n] = len;
    this.hashes[n] = hash;
    this.index[i] = n;
    return n;
  }

  name(n) {
    return this.pool.subarray(this.at[n], this.at[n] + this.length[n]);
  }
}

const malformed = () => new BadInput("malformed row");

/** Aggregates the whole rows in `data[p, end)`. `data[end]` and a few bytes on are newlines. */
function scan(data, p, end, table) {
  const { min, max, sum, count } = table;
  while (p < end) {
    const from = p;
    let hash = 0;
    let b = data[p];
    while (b !== SEMI) {
      if (b === LINE) throw malformed();
      hash = Math.imul(hash ^ b, 0x01000193);
      b = data[++p];
    }
    const len = p - from;
    if (len === 0 || len > NAME_MAX) throw malformed();
    b = data[++p];
    const negative = b === DASH;
    if (negative) b = data[++p];
    let value = b - ZERO;
    if (value < 0 || value > 9) throw malformed();
    b = data[++p];
    if (b !== DOT) {
      const digit = b - ZERO;
      if (digit < 0 || digit > 9 || data[++p] !== DOT) throw malformed();
      value = value * 10 + digit;
    }
    const tenth = data[p + 1] - ZERO;
    if (tenth < 0 || tenth > 9 || data[p + 2] !== LINE) throw malformed();
    p += 3;
    value = value * 10 + tenth;
    if (negative) value = -value;
    const n = table.find(data, from, len, hash);
    if (value < min[n]) min[n] = value;
    if (value > max[n]) max[n] = value;
    sum[n] += value;
    count[n]++;
  }
}

function work({ path, size, shared }) {
  const next = new Int32Array(shared);
  const table = new Table();
  // Room for the byte before a block, its last row and the newlines that stop the scan.
  const data = new Uint8Array(1 + BLOCK + ROW_MAX + 16);
  const fd = openSync(path, "r");
  for (;;) {
    const start = Atomics.add(next, 0, 1) * BLOCK;
    if (start >= size) break;
    const first = Math.max(start - 1, 0);
    const want = Math.min(start + BLOCK + ROW_MAX, size) - first;
    for (let got = 0; got < want; ) {
      const n = readSync(fd, data, got, want - got, first + got);
      if (n === 0) throw new BadInput("file shrank");
      got += n;
    }
    data.fill(LINE, want, want + 16);
    // Rows belong to the block they start in.
    const begin = start === 0 ? 0 : data.indexOf(LINE) + 1;
    if (begin > ROW_MAX + 1) throw malformed();
    let end = want;
    if (start + BLOCK < size) {
      end = data.indexOf(LINE, start + BLOCK - 1 - first) + 1;
      if (end > want) throw malformed();
    }
    scan(data, begin, end, table);
  }
  closeSync(fd);
  return table;
}

/** Runs `work`, returning a message instead of throwing, for errors the user should see. */
function attempt(job) {
  try {
    return { table: work(job) };
  } catch (error) {
    if (!(error instanceof BadInput) && !error.code) throw error;
    Atomics.store(new Int32Array(job.shared), 0, 1 << 30); // no more blocks for anyone
    return { error: error.message };
  }
}

const tenths = (v) => `${v < 0 ? "-" : ""}${Math.trunc(Math.abs(v) / 10)}.${Math.abs(v) % 10}`;

async function run(path) {
  const fd = openSync(path, "r");
  const size = fstatSync(fd).size;
  closeSync(fd);
  let width = Number.parseInt(process.env.BLOOD_THREADS ?? "", 10);
  if (!(width > 0)) width = availableParallelism();
  width = Math.max(Math.min(width, 64, Math.ceil(size / BLOCK)), 1);
  const job = { path, size, shared: new SharedArrayBuffer(4) };
  const others = Array.from({ length: width - 1 }, () =>
    new Promise((resolve, reject) => {
      const worker = new Worker(new URL(import.meta.url), { workerData: job });
      worker.once("message", resolve);
      worker.once("error", reject);
    }));
  const results = [attempt(job), ...(await Promise.all(others))];
  const all = new Table();
  for (const { table, error } of results) {
    if (error) throw new BadInput(error);
    for (let n = 1; n < table.size; n++) {
      const at = table.at[n];
      const m = all.find(table.pool, at, table.length[n], table.hashes[n]);
      all.min[m] = Math.min(all.min[m], table.min[n]);
      all.max[m] = Math.max(all.max[m], table.max[n]);
      all.sum[m] += table.sum[n];
      all.count[m] += table.count[n];
    }
  }
  const rows = Array.from({ length: all.size - 1 }, (_, i) => i + 1);
  rows.sort((a, b) => Buffer.compare(all.name(a), all.name(b)));
  const out = [Buffer.from("{")];
  rows.forEach((n, i) => {
    if (i > 0) out.push(Buffer.from(", "));
    // Math.round takes ties toward positive infinity, but the quotient could round to a tie.
    const twice = all.sum[n] * 2 + all.count[n], by = all.count[n] * 2;
    const mean = (twice - (((twice % by) + by) % by)) / by;
    out.push(all.name(n), Buffer.from(`=${tenths(all.min[n])}/${tenths(mean)}/${tenths(all.max[n])}`));
  });
  out.push(Buffer.from("}\n"));
  process.stdout.write(Buffer.concat(out));
}

if (isMainThread) {
  const path = process.argv[2] ?? "measurements.txt";
  try {
    await run(path);
  } catch (error) {
    if (!(error instanceof BadInput) && !error.code) throw error;
    console.error(`bloodline: ${path}: ${error.message}`);
    process.exitCode = 2;
  }
} else {
  parentPort.postMessage(attempt(workerData));
}
