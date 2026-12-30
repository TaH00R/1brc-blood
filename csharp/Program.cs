// C# port of blood/main.blood: same blocks, tables, hash, seed search, eight-lane loop and row
// validation. See that file for why each step works. The scanning code uses unsafe pointers, and
// mmap comes from libc because .NET's memory-mapped files cost far more per block.
// BLOOD_THREADS sets the worker count, as for the Blood program.
using System.Numerics;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using System.Runtime.Intrinsics;
using System.Runtime.Intrinsics.X86;
using Bytes = System.Runtime.Intrinsics.Vector256<byte>;
using Lanes = System.Runtime.Intrinsics.Vector256<uint>;
using Microsoft.Win32.SafeHandles;

string path = args.Length > 0 ? args[0] : "measurements.txt";
try
{
    Bloodline.Run(path);
    return 0;
}
catch (Exception e) when (e is IOException or InvalidDataException or UnauthorizedAccessException)
{
    Console.Error.WriteLine($"bloodline: {path}: {e.Message}");
    return 2;
}

[StructLayout(LayoutKind.Sequential, Size = 64)]
struct Slot
{
    public Bytes Key;
    public ulong Packed;
    public long Sum;
    public ulong Count;
    public uint Min, Max;

    public static Slot Free => new() { Key = Vector256.Create((byte)';'), Min = uint.MaxValue };

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    public void Bump(uint v)
    {
        Packed += v;
        if (v < Min) Min = v;
        if (v > Max) Max = v;
    }
}

record struct Agg(long Sum, ulong Count, int Min, int Max);
record struct Name(ulong Hash, byte[] Text, Agg Agg);

/// <summary>Names of any length, used for long names and for the final merge.</summary>
sealed class NameTable
{
    readonly uint[] index = new uint[Table.Slots];
    public readonly List<Name> Rows = [];

    public void Add(ReadOnlySpan<byte> name, Agg a)
    {
        ulong hash = (ulong)name.Length;
        var rest = name;
        for (; rest.Length >= 8; rest = rest[8..]) hash = Mix(hash, MemoryMarshal.Read<ulong>(rest));
        if (rest.Length > 0)
        {
            Span<byte> tail = stackalloc byte[8];
            tail.Clear();
            if (name.Length >= 8) name[^8..].CopyTo(tail); else rest.CopyTo(tail);
            hash = Mix(hash, MemoryMarshal.Read<ulong>(tail));
        }
        uint i = (uint)hash & Table.SlotMask;
        var rows = CollectionsMarshal.AsSpan(Rows);
        for (; index[i] != 0; i = (i + 1) & Table.SlotMask)
        {
            ref Name r = ref rows[(int)index[i] - 1];
            if (r.Hash == hash && name.SequenceEqual(r.Text))
            {
                r.Agg = new(r.Agg.Sum + a.Sum, r.Agg.Count + a.Count, Math.Min(r.Agg.Min, a.Min), Math.Max(r.Agg.Max, a.Max));
                return;
            }
        }
        if (Rows.Count + 1 >= Table.Slots) throw new InvalidDataException("too many names");
        Rows.Add(new(hash, name.ToArray(), a));
        index[i] = (uint)Rows.Count;
    }

    static ulong Mix(ulong hash, ulong word)
    {
        hash = (hash ^ word) * 0x9e3779b97f4a7c15;
        return hash ^ (hash >> 32);
    }
}

sealed unsafe class Table
{
    public const int Span = 1 << 21, Core = Span - 4096, View = Span + 4096;
    public const int Slots = 1 << 15;
    public const uint SlotMask = Slots - 1;
    const uint FirstSeed = 0x9e3779b1, ShortRow = 38, ReseedTries = 200, CountOne = 1u << 31;
    const int HashShift = 32 - 15, NameMax = 100, RowMax = 107, Bias = 1000;

    static readonly byte* Keep = MakeKeep();

    readonly Slot* slots = (Slot*)NativeMemory.AlignedAlloc((nuint)(Slots * sizeof(Slot)), 1 << 21);
    readonly List<uint> used = [];
    readonly NameTable names = new();
    uint seed = FirstSeed;
    int displaced, reseededAt;

    public Table() => new Span<Slot>(slots, Slots).Fill(Slot.Free);

    static byte* MakeKeep()
    {
        byte* k = (byte*)NativeMemory.AllocZeroed(72);
        new Span<byte>(k, 33).Fill(0xff);
        return k;
    }

    static InvalidDataException Malformed() => new("malformed row");

    /// <summary>Index of the first c in v, or 32.</summary>
    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    static uint First(Bytes v, byte c) => (uint)BitOperations.TrailingZeroCount(Vector256.Equals(v, Vector256.Create(c)).ExtractMostSignificantBits());

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    static Bytes NameKey(Bytes raw, uint len) => raw & Vector256.Load(Keep + 32 - len);

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    static int ParseValue(ulong w, out uint skip)
    {
        int dot = BitOperations.TrailingZeroCount(~w & 0x10101000);
        long sign = (long)(~w << 59) >> 63;
        ulong digits = ((w & ~((ulong)sign & 0xff)) << (28 - dot)) & 0x0f000f0f00;
        long abs = (long)((digits * 0x640a0001 >> 32) & 0x3ff);
        skip = (uint)(dot >> 3) + 3;
        return (int)((abs ^ sign) - sign);
    }

    static bool ValueOk(ulong w)
    {
        ulong u = (w & 0xff) == '-' ? w >> 8 : w;
        ulong x = ((u & 0x1000) == 0 ? u << 8 | 0x30 : u) ^ 0x0a302e3030;
        return ((x & 0xfff0fff0f0) | (((x & 0x0f000f0f) + 0x06000606) & 0x10001010)) == 0;
    }

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    static uint HashName(Bytes key, uint seed)
    {
        ulong word = key.AsUInt64()[0] ^ key.AsUInt64()[1];
        return (((uint)word ^ ((uint)(word >> 32) << 3)) * seed) >> HashShift;
    }

    uint FindSlot(Bytes key, uint home)
    {
        for (uint i = home; ; i = (i + 1) & SlotMask)
        {
            if (slots[i].Key == key) return i;
            if (slots[i].Key == Slot.Free.Key)
            {
                if (used.Count + 1 >= Slots) throw new InvalidDataException("too many names");
                slots[i].Key = key;
                used.Add(i);
                if (i != home) displaced++;
                return i;
            }
        }
    }

    /// <summary>Aggregates one row without assumptions about its name; returns the next row.</summary>
    uint Step(byte* data, uint at)
    {
        var raw = Vector256.Load(data + at);
        uint len = First(raw, (byte)';'), skip;
        if (len < 32)
        {
            ulong w = *(ulong*)(data + at + len + 1);
            if (len == 0 || First(raw, (byte)'\n') < len || !ValueOk(w)) throw Malformed();
            var key = NameKey(raw, len);
            int value = ParseValue(w, out skip);
            slots[FindSlot(key, HashName(key, seed))].Bump((uint)(value + Bias) | CountOne);
            return at + len + 1 + skip;
        }
        var name = new ReadOnlySpan<byte>(data + at, NameMax + 1);
        int n = name.IndexOf((byte)';');
        if (n < 0 || name[..n].Contains((byte)'\n')) throw Malformed();
        ulong tail = *(ulong*)(data + at + n + 1);
        if (!ValueOk(tail)) throw Malformed();
        int v = ParseValue(tail, out skip);
        names.Add(name[..n], new(v, 1, v, v));
        return at + (uint)n + 1 + skip;
    }

    public void Drain()
    {
        foreach (uint i in used)
        {
            ref Slot s = ref slots[i];
            ulong count = s.Packed >> 31;
            s.Count += count;
            s.Sum += (long)(s.Packed & (CountOne - 1)) - (long)count * Bias;
            s.Packed = 0;
        }
    }

    void Reseed()
    {
        if (displaced == 0 || used.Count < reseededAt * 2) return;
        reseededAt = used.Count;
        Drain();
        var rows = new Slot[used.Count];
        for (int n = 0; n < rows.Length; n++)
        {
            rows[n] = slots[used[n]];
            slots[used[n]] = Slot.Free;
        }
        var owner = new uint[Slots];
        uint best = seed, next = FirstSeed;
        int fewest = int.MaxValue;
        for (uint round = 1; round <= ReseedTries; round++)
        {
            int clashes = 0;
            foreach (ref Slot r in rows.AsSpan())
            {
                uint i = HashName(r.Key, next);
                if (owner[i] == round) clashes++;
                owner[i] = round;
            }
            if (clashes < fewest) (fewest, best) = (clashes, next);
            if (fewest == 0 || round >= 8 && fewest > 16) break;
            next = next * 0x915f77f5 + 2;
        }
        seed = best;
        displaced = 0;
        used.Clear();
        foreach (ref Slot r in rows.AsSpan()) slots[FindSlot(r.Key, HashName(r.Key, best))] = r;
    }

    [MethodImpl(MethodImplOptions.NoInlining)]
    bool LookupGroup(byte* data, uint* at, uint* found)
    {
        for (int c = 0; c < 8; c++)
        {
            var raw = Vector256.Load(data + at[c]);
            uint len = First(raw, (byte)';');
            if (len == 32) return false;
            var key = NameKey(raw, len);
            uint i = HashName(key, seed);
            for (; slots[i].Key != key; i = (i + 1) & SlotMask)
                if (slots[i].Key == Slot.Free.Key) return false;
            found[c] = i;
        }
        return true;
    }

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    static Bytes Row(byte* p, out uint n)
    {
        var raw = Vector256.Load(p);
        n = First(raw, (byte)';');
        return NameKey(raw, n);
    }

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    static Lanes Join(Vector128<ulong> a, Vector128<ulong> b) => Vector256.Create(a, b).AsUInt32();

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    static Vector128<ulong> Two(byte* a, byte* b) => Sse2.UnpackLow(Vector128.CreateScalarUnsafe(*(ulong*)a), Vector128.CreateScalarUnsafe(*(ulong*)b));

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    static Lanes Even(Lanes x, Lanes y) => Avx.Shuffle(x.AsSingle(), y.AsSingle(), 0x88).AsUInt32();

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    static Lanes Odd(Lanes x, Lanes y) => Avx.Shuffle(x.AsSingle(), y.AsSingle(), 0xdd).AsUInt32();

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    static Lanes Pick(Lanes mask, Lanes a, Lanes b) => Avx2.BlendVariable(b.AsByte(), a.AsByte(), mask.AsByte()).AsUInt32();

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    static Lanes Times(Lanes digit, short by) => Avx2.MultiplyAddAdjacent(digit.AsInt16(), Vector256.Create((int)by).AsInt16()).AsUInt32();

    /// <summary>The hot loop. Returns false, with pos at the current group, on an unknown name.</summary>
    [MethodImpl(MethodImplOptions.NoInlining | MethodImplOptions.AggressiveOptimization)]
    bool ScanKnown(byte* data, uint* pos, uint rounds)
    {
        Slot* slots = this.slots;
        uint* i = stackalloc uint[8], value = stackalloc uint[8], skip = stackalloc uint[8];
        var seeds = Vector256.Create(seed);
        var low = Vector256.Create(0xffu);
        var wrong = Lanes.Zero;
        bool known = true;
        byte* p0 = data + pos[0], p1 = data + pos[1], p2 = data + pos[2], p3 = data + pos[3];
        byte* p4 = data + pos[4], p5 = data + pos[5], p6 = data + pos[6], p7 = data + pos[7];
        for (; rounds > 0; rounds--)
        {
            var k0 = Row(p0, out uint n0);
            var k1 = Row(p1, out uint n1);
            var k2 = Row(p2, out uint n2);
            var k3 = Row(p3, out uint n3);
            var k4 = Row(p4, out uint n4);
            var k5 = Row(p5, out uint n5);
            var k6 = Row(p6, out uint n6);
            var k7 = Row(p7, out uint n7);
            Vector128<ulong> l0 = k0.GetLower().AsUInt64(), l1 = k1.GetLower().AsUInt64(), l2 = k2.GetLower().AsUInt64(), l3 = k3.GetLower().AsUInt64();
            Vector128<ulong> l4 = k4.GetLower().AsUInt64(), l5 = k5.GetLower().AsUInt64(), l6 = k6.GetLower().AsUInt64(), l7 = k7.GetLower().AsUInt64();
            Lanes x0 = Join(Sse2.UnpackLow(l0, l1), Sse2.UnpackLow(l4, l5)), y0 = Join(Sse2.UnpackLow(l2, l3), Sse2.UnpackLow(l6, l7));
            Lanes x1 = Join(Sse2.UnpackHigh(l0, l1), Sse2.UnpackHigh(l4, l5)), y1 = Join(Sse2.UnpackHigh(l2, l3), Sse2.UnpackHigh(l6, l7));
            var mixed = Even(x0, y0) ^ Even(x1, y1) ^ ((Odd(x0, y0) ^ Odd(x1, y1)) << 3);
            Vector256.Store((mixed * seeds) >>> HashShift, i);
            Slot* s0 = slots + i[0], s1 = slots + i[1], s2 = slots + i[2], s3 = slots + i[3];
            Slot* s4 = slots + i[4], s5 = slots + i[5], s6 = slots + i[6], s7 = slots + i[7];
            var diff = (s0->Key ^ k0) | (s1->Key ^ k1) | (s2->Key ^ k2) | (s3->Key ^ k3) | (s4->Key ^ k4) | (s5->Key ^ k5) | (s6->Key ^ k6) | (s7->Key ^ k7);
            if (diff != Bytes.Zero)
            {
                uint* at = value;
                at[0] = (uint)(p0 - data); at[1] = (uint)(p1 - data); at[2] = (uint)(p2 - data); at[3] = (uint)(p3 - data);
                at[4] = (uint)(p4 - data); at[5] = (uint)(p5 - data); at[6] = (uint)(p6 - data); at[7] = (uint)(p7 - data);
                if (!LookupGroup(data, at, i)) { known = false; break; }
                s0 = slots + i[0]; s1 = slots + i[1]; s2 = slots + i[2]; s3 = slots + i[3];
                s4 = slots + i[4]; s5 = slots + i[5]; s6 = slots + i[6]; s7 = slots + i[7];
            }
            p0 += n0; p1 += n1; p2 += n2; p3 += n3; p4 += n4; p5 += n5; p6 += n6; p7 += n7;
            Lanes x = Join(Two(p0, p1), Two(p4, p5)), y = Join(Two(p2, p3), Two(p6, p7));
            Lanes a = Even(x, y), b = Odd(x, y);
            var neg = Vector256.Equals((a >>> 8) & low, Vector256.Create((uint)'-'));
            var text = Pick(neg, (a >>> 16) | (b << 16), (a >>> 8) | (b << 24));
            var brief = Vector256.Equals(text & Vector256.Create(0x1000u), Lanes.Zero);
            var v = Pick(brief, (text << 8) | Vector256.Create(0x30u), text) ^ Vector256.Create(0x302e3030u);
            var digits = v & Vector256.Create(0x0f000f0fu);
            var line = Pick(brief, text >>> 24, Pick(neg, b >>> 16, b >>> 8));
            wrong |= (v & Vector256.Create(0xf0fff0f0u)) | ((digits + Vector256.Create(0x06000606u)) & Vector256.Create(0x10001010u))
                | ((line ^ Vector256.Create((uint)'\n')) & low);
            var abs = Times(digits & low, 100) + Times((digits >>> 8) & low, 10) + (digits >>> 24);
            var bias = Vector256.Create(Bias | CountOne);
            Pick(neg, bias - abs, bias + abs).Store(value);
            (Vector256.Create(6u) + brief - neg).Store(skip);
            p0 += skip[0]; p1 += skip[1]; p2 += skip[2]; p3 += skip[3]; p4 += skip[4]; p5 += skip[5]; p6 += skip[6]; p7 += skip[7];
            s0->Bump(value[0]); s1->Bump(value[1]); s2->Bump(value[2]); s3->Bump(value[3]);
            s4->Bump(value[4]); s5->Bump(value[5]); s6->Bump(value[6]); s7->Bump(value[7]);
        }
        pos[0] = (uint)(p0 - data); pos[1] = (uint)(p1 - data); pos[2] = (uint)(p2 - data); pos[3] = (uint)(p3 - data);
        pos[4] = (uint)(p4 - data); pos[5] = (uint)(p5 - data); pos[6] = (uint)(p6 - data); pos[7] = (uint)(p7 - data);
        if (wrong != Lanes.Zero) throw Malformed();
        return known;
    }

    static int NextRow(byte* data, int at, int end)
    {
        if (at >= end) return end;
        int n = new ReadOnlySpan<byte>(data + at, end - at).IndexOf((byte)'\n');
        return n < 0 ? end : at + n + 1;
    }

    void Scan(byte* data, int start, int end)
    {
        uint* pos = stackalloc uint[8], stop = stackalloc uint[8];
        int at = start;
        for (int c = 0; c < 8; c++)
        {
            pos[c] = (uint)at;
            at = c == 7 ? end : Math.Max(at, NextRow(data, start + (int)((long)(end - start) * (c + 1) / 8), end));
            stop[c] = (uint)at;
        }
        for (; ; )
        {
            uint least = uint.MaxValue;
            for (int c = 0; c < 8; c++) least = Math.Min(least, stop[c] - Math.Min(pos[c], stop[c]));
            if (least < ShortRow) break;
            if (!ScanKnown(data, pos, least / ShortRow))
                for (int c = 0; c < 8; c++)
                    for (int r = 0; r < 8 && pos[c] < stop[c]; r++) pos[c] = Step(data, pos[c]);
        }
        for (int c = 0; c < 8; c++)
            while (pos[c] < stop[c]) pos[c] = Step(data, pos[c]);
    }

    public void ScanBlock(byte* data, int have, bool isFirst, bool last)
    {
        int start = isFirst ? 0 : NextRow(data, 0, have), end = last ? have : NextRow(data, Core, have);
        if (start > RowMax || !last && end > Core + RowMax) throw Malformed();
        if (start < end) Scan(data, start, end);
        Reseed();
    }

    public void AddTo(NameTable all)
    {
        static int Tenths(uint v) => (int)(v & (CountOne - 1)) - Bias;
        foreach (uint i in used)
        {
            Slot* s = slots + i;
            all.Add(new(s, (int)First(s->Key, (byte)';')), new(s->Sum, s->Count, Tenths(s->Min), Tenths(s->Max)));
        }
        foreach (var r in names.Rows) all.Add(r.Text, r.Agg);
    }
}

static unsafe partial class Bloodline
{
    const int DrainBlocks = 2;

    [DllImport("libc", SetLastError = true)] static extern nint mmap(nint addr, nint len, int prot, int flags, SafeFileHandle fd, long offset);
    [DllImport("libc")] static extern int munmap(nint addr, nint len);

    static Table Work(SafeFileHandle file, long len, long blocks, ref long next)
    {
        var t = new Table();
        int done = 0;
        for (long b; (b = Interlocked.Increment(ref next) - 1) < blocks;)
        {
            long from = b * Table.Core, rest = len - from;
            bool last = b + 1 == blocks;
            if (rest >= Table.View)
            {
                nint map = mmap(0, Table.View, 1 /* PROT_READ */, 2 /* MAP_PRIVATE */, file, from);
                if (map == -1) throw new IOException(Marshal.GetLastPInvokeErrorMessage());
                try { t.ScanBlock((byte*)map, Table.View, b == 0, last); } finally { munmap(map, Table.View); }
            }
            else
            {
                var tail = GC.AllocateUninitializedArray<byte>(Table.View, pinned: true);
                Array.Fill(tail, (byte)'\n');
                for (int got = 0; got < rest;)
                {
                    int r = RandomAccess.Read(file, tail.AsSpan(got, (int)rest - got), from + got);
                    if (r == 0) throw new IOException("file shrank");
                    got += r;
                }
                fixed (byte* p = tail) t.ScanBlock(p, (int)rest, b == 0, last);
            }
            if (++done % DrainBlocks == 0) t.Drain();
        }
        t.Drain();
        return t;
    }

    static void Put(List<byte> o, long v)
    {
        if (v < 0) o.Add((byte)'-');
        long a = Math.Abs(v);
        if (a >= 1000) o.Add((byte)('0' + a / 1000));
        if (a >= 100) o.Add((byte)('0' + a / 100 % 10));
        o.AddRange([(byte)('0' + a / 10 % 10), (byte)'.', (byte)('0' + a % 10)]);
    }

    static long Mean(long sum, ulong count)
    {
        var (q, r) = Math.DivRem(sum * 2 + (long)count, (long)count * 2);
        return r < 0 ? q - 1 : q;
    }

    public static void Run(string path)
    {
        using var file = File.OpenHandle(path);
        long len = RandomAccess.GetLength(file), blocks = (len + Table.Core - 1) / Table.Core;
        if (!int.TryParse(Environment.GetEnvironmentVariable("BLOOD_THREADS"), out int width) || width <= 0) width = Environment.ProcessorCount;
        width = (int)Math.Min(Math.Min(width, 64), blocks);
        var tables = new Table?[width];
        var errors = new Exception?[width];
        long next = 0;
        void Job(int w)
        {
            // A failed worker also stops the others from claiming more blocks.
            try { tables[w] = Work(file, len, blocks, ref next); }
            catch (Exception e) { errors[w] = e; Volatile.Write(ref next, blocks); }
        }
        var threads = Enumerable.Range(1, Math.Max(width - 1, 0)).Select(w => new Thread(() => Job(w))).ToArray();
        foreach (var t in threads) t.Start();
        if (width > 0) Job(0);
        foreach (var t in threads) t.Join();
        foreach (var e in errors) if (e != null) throw e;
        var all = new NameTable();
        foreach (var t in tables) t!.AddTo(all);
        all.Rows.Sort((a, b) => a.Text.AsSpan().SequenceCompareTo(b.Text));
        List<byte> o = [(byte)'{'];
        foreach (var r in all.Rows)
        {
            if (o.Count > 1) o.AddRange(", "u8);
            o.AddRange(r.Text);
            o.Add((byte)'=');
            Put(o, r.Agg.Min);
            o.Add((byte)'/');
            Put(o, Mean(r.Agg.Sum, r.Agg.Count));
            o.Add((byte)'/');
            Put(o, r.Agg.Max);
        }
        o.AddRange("}\n"u8);
        using var stdout = Console.OpenStandardOutput();
        stdout.Write(CollectionsMarshal.AsSpan(o));
    }
}
