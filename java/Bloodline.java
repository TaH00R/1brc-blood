import java.io.IOException;
import java.io.PrintStream;
import java.lang.foreign.Arena;
import java.lang.foreign.MemorySegment;
import java.lang.foreign.ValueLayout;
import java.nio.ByteBuffer;
import java.nio.ByteOrder;
import java.nio.channels.FileChannel;
import java.nio.channels.FileChannel.MapMode;
import java.nio.charset.StandardCharsets;
import java.nio.file.Path;
import java.nio.file.StandardOpenOption;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.List;
import java.util.concurrent.atomic.AtomicLong;
import jdk.incubator.vector.ByteVector;
import jdk.incubator.vector.VectorSpecies;

/**
 * Java port of blood/main.blood: same blocks, tables, hash, seed search, eight interleaved cursors
 * and row validation. See that file for why each step works. Names are matched with the Vector
 * API; hashes and values are computed per row in 64-bit integers, not in eight lanes, because
 * HotSpot does not keep that many vectors in registers. No Unsafe: every access is checked.
 * BLOOD_THREADS sets the worker count, as for the Blood program.
 */
public final class Bloodline {
    static final VectorSpecies<Byte> BYTES = ByteVector.SPECIES_256;
    static final ValueLayout.OfLong LONG = ValueLayout.JAVA_LONG_UNALIGNED.withOrder(ByteOrder.LITTLE_ENDIAN);
    static final ValueLayout.OfByte BYTE = ValueLayout.JAVA_BYTE;

    static final int SPAN = 1 << 21, CORE = SPAN - 4096, VIEW = SPAN + 4096;
    static final int SLOTS = 1 << 15, SLOT_MASK = SLOTS - 1;
    static final int FIRST_SEED = 0x9e3779b1, HASH_SHIFT = 32 - 15, SHORT_ROW = 38;
    static final int NAME_MAX = 100, ROW_MAX = 107, RESEED_TRIES = 200, BIAS = 1000, DRAIN_BLOCKS = 2;
    static final long COUNT_ONE = 1L << 31;
    static final byte[] KEEP = new byte[72];

    static { Arrays.fill(KEEP, 0, 33, (byte) 0xff); }

    static final class BadInput extends RuntimeException {
        BadInput(String why) { super(why, null, false, false); }
    }

    static BadInput malformed() { return new BadInput("malformed row"); }

    static final class Name {
        final long hash;
        final byte[] text;
        long sum, count;
        int min, max;

        Name(long hash, byte[] text) { this.hash = hash; this.text = text; min = Integer.MAX_VALUE; max = Integer.MIN_VALUE; }

        void add(long sum, long count, int min, int max) {
            this.sum += sum;
            this.count += count;
            this.min = Math.min(this.min, min);
            this.max = Math.max(this.max, max);
        }
    }

    /** Names of any length, used for long names and for the final merge. */
    static final class NameTable {
        final Name[] index = new Name[SLOTS];
        final List<Name> rows = new ArrayList<>();

        Name find(MemorySegment data, long at, int len) {
            long hash = len;
            int w = 0;
            for (; w + 8 <= len; w += 8) hash = mix(hash, data.get(LONG, at + w));
            if (w < len) {
                long tail = 0;
                if (w > 0) tail = data.get(LONG, at + len - 8);
                else for (int k = 0; k < len; k++) tail |= (data.get(BYTE, at + k) & 0xffL) << (8 * k);
                hash = mix(hash, tail);
            }
            int i = (int) hash & SLOT_MASK;
            for (Name n; (n = index[i]) != null; i = (i + 1) & SLOT_MASK) {
                if (n.hash == hash && n.text.length == len
                        && MemorySegment.mismatch(data, at, at + len, MemorySegment.ofArray(n.text), 0, len) < 0) return n;
            }
            if (rows.size() + 1 >= SLOTS) throw new BadInput("too many names");
            Name n = new Name(hash, data.asSlice(at, len).toArray(BYTE));
            rows.add(n);
            return index[i] = n;
        }

        static long mix(long hash, long word) {
            hash = (hash ^ word) * 0x9e3779b97f4a7c15L;
            return hash ^ (hash >>> 32);
        }
    }

    static int first(ByteVector v, byte c) {
        return Integer.numberOfTrailingZeros((int) v.eq(c).toLong());
    }

    static ByteVector nameKey(ByteVector raw, int len) {
        return raw.and(ByteVector.fromArray(BYTES, KEEP, 32 - len));
    }

    static int hash(ByteVector key, int seed) {
        var words = key.reinterpretAsLongs();
        long word = words.lane(0) ^ words.lane(1);
        return (((int) word ^ ((int) (word >>> 32) << 3)) * seed) >>> HASH_SHIFT;
    }

    /** The value in the low 32 bits, plus the row bytes after the ';' in the high 32. */
    static long parseValue(long w) {
        int dot = Long.numberOfTrailingZeros(~w & 0x10101000L);
        long sign = (~w << 59) >> 63;
        long digits = ((w & ~(sign & 0xff)) << (28 - dot)) & 0x0f000f0f00L;
        long abs = (digits * 0x640a0001L >>> 32) & 0x3ff;
        return (long) ((dot >>> 3) + 3) << 32 | (((abs ^ sign) - sign) & 0xffffffffL);
    }

    /** Zero if the 8 bytes after a ';' start with a well-formed value and its newline. */
    static long valueErrors(long w) {
        long u = w >>> (8 & -(((w & 0xff) - '.') >>> 63 & ((',' - (w & 0xff)) >>> 63)));
        long shift = (~u >>> 9) & 8;
        long x = (u << shift | (0x30 & -(shift >>> 3))) ^ 0x0a302e3030L;
        return (x & 0xfff0fff0f0L) | (((x & 0x0f000f0fL) + 0x06000606L) & 0x10001010L);
    }

    static final class Table {
        final byte[] keys = new byte[SLOTS * 32];
        final long[] packed = new long[SLOTS], sums = new long[SLOTS], counts = new long[SLOTS];
        final int[] mins = new int[SLOTS], maxs = new int[SLOTS];
        int[] used = new int[SLOTS];
        int size, seed = FIRST_SEED, displaced, reseededAt;
        long errors;
        final NameTable names = new NameTable();

        Table() {
            Arrays.fill(keys, (byte) ';');
            Arrays.fill(mins, Integer.MAX_VALUE);
        }

        ByteVector key(int i) { return ByteVector.fromArray(BYTES, keys, i * 32); }

        int findSlot(ByteVector key, int home) {
            for (int i = home;; i = (i + 1) & SLOT_MASK) {
                ByteVector have = key(i);
                if (have.eq(key).allTrue()) return i;
                if (have.eq((byte) ';').allTrue()) return ~i;
            }
        }

        int claim(ByteVector key, int home) {
            int i = findSlot(key, home);
            if (i >= 0) return i;
            i = ~i;
            if (size + 1 >= SLOTS) throw new BadInput("too many names");
            key.intoArray(keys, i * 32);
            used[size++] = i;
            if (i != home) displaced++;
            return i;
        }

        /** Aggregates the row at p and returns the next one. */
        int row(MemorySegment data, int p) {
            ByteVector raw = ByteVector.fromMemorySegment(BYTES, data, p, ByteOrder.LITTLE_ENDIAN);
            int n = first(raw, (byte) ';');
            ByteVector key = nameKey(raw, n);
            int i = hash(key, seed);
            if (!key.eq(key(i)).allTrue()) {
                if (n == 32) return longRow(data, p);
                i = newSlot(data, p, n, i);
            }
            long w = data.get(LONG, p + n + 1);
            errors |= valueErrors(w);
            long value = parseValue(w);
            int v = (int) value + BIAS;
            packed[i] += v | COUNT_ONE;
            if (v < mins[i]) mins[i] = v;
            if (v > maxs[i]) maxs[i] = v;
            return p + n + 1 + (int) (value >>> 32);
        }

        /** Takes no vectors: passing them to a call would allocate them on the heap for every row. */
        int newSlot(MemorySegment data, int p, int n, int home) {
            ByteVector raw = ByteVector.fromMemorySegment(BYTES, data, p, ByteOrder.LITTLE_ENDIAN);
            if (n == 0 || first(raw, (byte) '\n') < n) throw malformed();
            return claim(nameKey(raw, n), home);
        }

        int longRow(MemorySegment data, int p) {
            int semi = p + 32, tail;
            while ((tail = first(ByteVector.fromMemorySegment(BYTES, data, semi, ByteOrder.LITTLE_ENDIAN), (byte) ';')) == 32) {
                semi += 32;
                if (semi - p > NAME_MAX) throw malformed();
            }
            semi += tail;
            if (semi - p > NAME_MAX || nextRow(data, p, semi) != semi) throw malformed();
            long w = data.get(LONG, semi + 1);
            if (valueErrors(w) != 0) throw malformed();
            long value = parseValue(w);
            names.find(data, p, semi - p).add((int) value, 1, (int) value, (int) value);
            return semi + 1 + (int) (value >>> 32);
        }

        void drain() {
            for (int n = 0; n < size; n++) {
                int i = used[n];
                long count = packed[i] >>> 31;
                counts[i] += count;
                sums[i] += (packed[i] & (COUNT_ONE - 1)) - count * BIAS;
                packed[i] = 0;
            }
        }

        void reseed() {
            if (displaced == 0 || size < reseededAt * 2) return;
            reseededAt = size;
            drain();
            int[] owner = new int[SLOTS];
            int best = seed, next = FIRST_SEED, fewest = Integer.MAX_VALUE;
            for (int round = 1; round <= RESEED_TRIES; round++) {
                int clashes = 0;
                for (int n = 0; n < size; n++) {
                    int i = hash(key(used[n]), next);
                    if (owner[i] == round) clashes++;
                    owner[i] = round;
                }
                if (clashes < fewest) { fewest = clashes; best = next; }
                if (fewest == 0 || round >= 8 && fewest > 16) break;
                next = next * 0x915f77f5 + 2;
            }
            byte[] oldKeys = keys.clone();
            long[] oldSums = sums.clone(), oldCounts = counts.clone();
            int[] oldMins = mins.clone(), oldMaxs = maxs.clone(), old = used;
            Arrays.fill(keys, (byte) ';');
            int count = size;
            used = new int[SLOTS];
            size = displaced = 0;
            seed = best;
            for (int n = 0; n < count; n++) {
                ByteVector key = ByteVector.fromArray(BYTES, oldKeys, old[n] * 32);
                int i = claim(key, hash(key, seed));
                sums[i] = oldSums[old[n]];
                counts[i] = oldCounts[old[n]];
                mins[i] = oldMins[old[n]];
                maxs[i] = oldMaxs[old[n]];
            }
            // Slots that are free again must look untouched.
            boolean[] live = new boolean[SLOTS];
            for (int n = 0; n < size; n++) live[used[n]] = true;
            for (int n = 0; n < count; n++) {
                int i = old[n];
                if (!live[i]) { sums[i] = counts[i] = 0; mins[i] = Integer.MAX_VALUE; maxs[i] = 0; }
            }
        }

        void scan(MemorySegment data, int start, int end) {
            int[] pos = new int[8], stop = new int[8];
            int at = start;
            for (int c = 0; c < 8; c++) {
                pos[c] = at;
                at = c == 7 ? end : Math.max(at, nextRow(data, start + (int) ((long) (end - start) * (c + 1) / 8), end));
                stop[c] = at;
            }
            errors = 0;
            for (;;) {
                int least = Integer.MAX_VALUE;
                for (int c = 0; c < 8; c++) least = Math.min(least, stop[c] - pos[c]);
                // Rows can be longer than SHORT_ROW here, so rounds are bounded by the longest row.
                int rounds = least / ROW_MAX;
                if (rounds <= 0) break;
                rounds(data, pos, rounds);
                if (errors != 0) throw malformed();
            }
            for (int c = 0; c < 8; c++) while (pos[c] < stop[c]) pos[c] = checkedRow(data, pos[c]);
        }

        int checkedRow(MemorySegment data, int p) {
            int next = row(data, p);
            if (errors != 0) throw malformed();
            return next;
        }

        void rounds(MemorySegment data, int[] pos, int rounds) {
            int a = pos[0], b = pos[1], c = pos[2], d = pos[3], e = pos[4], f = pos[5], g = pos[6], h = pos[7];
            for (; rounds > 0; rounds--) {
                a = row(data, a);
                b = row(data, b);
                c = row(data, c);
                d = row(data, d);
                e = row(data, e);
                f = row(data, f);
                g = row(data, g);
                h = row(data, h);
            }
            pos[0] = a; pos[1] = b; pos[2] = c; pos[3] = d; pos[4] = e; pos[5] = f; pos[6] = g; pos[7] = h;
        }

        void scanBlock(MemorySegment data, int have, boolean isFirst, boolean last) {
            int start = isFirst ? 0 : nextRow(data, 0, have), end = last ? have : nextRow(data, CORE, have);
            if (start > ROW_MAX || !last && end > CORE + ROW_MAX) throw malformed();
            if (start < end) scan(data, start, end);
            reseed();
        }
    }

    static int nextRow(MemorySegment data, int at, int end) {
        for (; at < end; at++) if (data.get(BYTE, at) == '\n') return at + 1;
        return end;
    }

    static Table work(FileChannel file, long len, long blocks, AtomicLong next) throws IOException {
        Table t = new Table();
        int done = 0;
        for (long b; (b = next.getAndIncrement()) < blocks;) {
            long from = b * CORE, rest = len - from;
            boolean last = b + 1 == blocks;
            if (rest >= VIEW) {
                try (Arena arena = Arena.ofConfined()) {
                    t.scanBlock(file.map(MapMode.READ_ONLY, from, VIEW, arena), VIEW, b == 0, last);
                }
            } else {
                byte[] tail = new byte[VIEW];
                Arrays.fill(tail, (byte) '\n');
                ByteBuffer into = ByteBuffer.wrap(tail, 0, (int) rest);
                while (into.hasRemaining()) if (file.read(into, from + into.position()) < 0) throw new IOException("file shrank");
                try (Arena arena = Arena.ofConfined()) {
                    // Native memory, so that the hot loop only ever sees one kind of segment.
                    t.scanBlock(arena.allocateFrom(BYTE, tail), (int) rest, b == 0, last);
                }
            }
            if (++done % DRAIN_BLOCKS == 0) t.drain();
        }
        t.drain();
        return t;
    }

    static void put(StringBuilder out, long v) {
        if (v < 0) out.append('-');
        long a = Math.abs(v);
        out.append(a / 10).append('.').append(a % 10);
    }

    static int tenths(int v) { return v - BIAS; }

    static void run(String path) throws Exception {
        NameTable all = new NameTable();
        try (FileChannel file = FileChannel.open(Path.of(path), StandardOpenOption.READ)) {
            long len = file.size(), blocks = (len + CORE - 1) / CORE;
            String env = System.getenv("BLOOD_THREADS");
            int width = env != null && env.matches("[1-9][0-9]{0,4}") ? Integer.parseInt(env) : Runtime.getRuntime().availableProcessors();
            width = (int) Math.min(Math.min(width, 64), blocks);
            Table[] tables = new Table[width];
            Exception[] errors = new Exception[width];
            AtomicLong next = new AtomicLong();
            Thread[] threads = new Thread[width];
            for (int w = 0; w < width; w++) {
                int me = w;
                threads[w] = new Thread(() -> {
                    try {
                        tables[me] = work(file, len, blocks, next);
                    } catch (Exception e) {
                        errors[me] = e;
                        next.set(blocks); // stop the others from claiming more blocks
                    }
                });
                threads[w].start();
            }
            for (Thread t : threads) t.join();
            for (Exception e : errors) if (e != null) throw e;
            for (Table t : tables) {
                MemorySegment keys = MemorySegment.ofArray(t.keys);
                for (int n = 0; n < t.size; n++) {
                    int i = t.used[n];
                    all.find(keys, i * 32L, first(t.key(i), (byte) ';')).add(t.sums[i], t.counts[i], tenths(t.mins[i]), tenths(t.maxs[i]));
                }
                for (Name n : t.names.rows) all.find(MemorySegment.ofArray(n.text), 0, n.text.length).add(n.sum, n.count, n.min, n.max);
            }
        }
        all.rows.sort((a, b) -> Arrays.compareUnsigned(a.text, b.text));
        // ISO_8859_1 maps bytes to chars one to one, so names pass through unchanged.
        StringBuilder out = new StringBuilder("{");
        String gap = "";
        for (Name n : all.rows) {
            out.append(gap).append(new String(n.text, StandardCharsets.ISO_8859_1)).append('=');
            gap = ", ";
            put(out, n.min);
            put(out.append('/'), Math.floorDiv(n.sum * 2 + n.count, n.count * 2));
            put(out.append('/'), n.max);
        }
        PrintStream stdout = System.out;
        stdout.write(out.append("}\n").toString().getBytes(StandardCharsets.ISO_8859_1));
        stdout.flush();
        if (stdout.checkError()) throw new IOException("cannot write");
    }

    public static void main(String[] args) {
        String path = args.length > 0 ? args[0] : "measurements.txt";
        try {
            run(path);
        } catch (Exception e) {
            System.err.println("bloodline: " + path + ": " + e.getMessage());
            System.exit(2);
        }
    }
}
