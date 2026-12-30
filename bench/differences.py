#!/usr/bin/env python3
"""Builds versions of blood/main.blood that do single things the way upstream's solver does.

usage: differences.py OUT_DIR

  no-X    our solver with X done upstream's way
  only-X  everything done upstream's way except X
  none    everything done upstream's way

This shows how much each difference is worth. The versions copy upstream's approach, not its code.
"""
import pathlib, subprocess, sys

ROOT = pathlib.Path(__file__).resolve().parent.parent
SOURCE = (ROOT / "blood/main.blood").read_text()


def between(text, start, end):
    i = text.index(start)
    return text[i:text.index(end, i)]


STEP = between(SOURCE, "/// Aggregates the row at `at` without", "@overflow(wrap)\npriv fn add_long")
BLOCK_LOOP = between(SOURCE, "        let b = next.fetch_add(1,", "    }\n    drain(mut t)\n    t\n}")
LONG_HASH = between(SOURCE, "    // `len >= 32`, so the last word", "    let v = value.to_i32()")

# Each difference: (text in our solver, upstream's way) pairs.
WAYS = {
    # Map 32 MiB at a time instead of 2. Scanning still goes block by block.
    "small-blocks": [(BLOCK_LOOP, """\
        let first = next.fetch_add(16, std.sync.Ordering.Relaxed)
        if first >= job.blocks { break }
        let whole = 15 * CORE + VIEW
        if job.len - first * CORE >= whole {
            let map = job.fd.mmap_ro_fd_at(first * CORE, whole)?
            let _adv = try std.ReadMap.advise(map, .Sequential)
            for k in 0..16u64 {
                scan_block(map.view_of()[k * CORE..k * CORE + VIEW], VIEW, first + k, job, mut t)
                if t.bad { break }
                if k % DRAIN_BLOCKS == 1 { drain(mut t) }
            }
            std.ReadMap.close(move map)?
        } else {
            for b in first..std.num.min(first + 16, job.blocks) {
                let from = b * CORE
                let have = std.num.min(job.len - from, VIEW)
                let part = std.bytes.Bytes.with_capacity(VIEW)
                while part.len() < have {
                    let n = part.read_at(job.fd.raw_fd(), from + part.len(), have - part.len())?
                    if n == 0 { fail std.os.Errno { code: 5 } }
                }
                part.resize(VIEW, '\\n')
                scan_block(part.view_of(), have, b, job, mut t)
                if t.bad { break }
                drain(mut t)
            }
        }
        if t.bad { break }
""")],
    # Keep the first seed.
    "seed-search": [("    if t.displaced == 0 || t.used.len() < t.reseeded_at * 2 { return }",
                     "    if t.reseeded_at == 0 { return }")],
    # Hash the first 8 bytes and the length instead of the first 16 bytes.
    "wide-hash": [
        ("    let word = key_word(key, 0) ^ key_word(key, 8)\n    (((word.to_u32() ^ ((word >> 32).to_u32() << 3)) * seed)",
         "    let word = key_word(key, 0)\n    (((word.to_u32() ^ (word >> 32).to_u32() ^ semi_at(key)) * seed)"),
        (between(SOURCE, "        let (lo2, hi2) = halves([", "        let homes: [u32; 8]"),
         "        let mixed = lo ^ hi ^ std.simd.u32x8.from_array([n0, n1, n2, n3, n4, n5, n6, n7])\n"),
    ],
    # A group with a displaced name goes to the slow path, one row per cursor.
    "slot-lookup": [
        ("            let found = lookup_group(data, keep, [p0, p1, p2, p3, p4, p5, p6, p7], seed, slots)",
         "            let found: [u32; 8] = [ABSENT; 8]"),
        ("                for _ in 0..8u64 {\n                    if pos[c] < stop[c]", "                for _ in 0..1u64 {\n                    if pos[c] < stop[c]"),
    ],
    # The slow path looks for the newline, then the ';', and checks the value byte by byte.
    "simd-slow-path": [(STEP, """\
priv fn parse_bytes(data: [u8], from: u64, end: u64) -> Option<i64> {
    if from >= end || end - from > 5 { return .None }
    let p = from
    let neg = data[p] == '-'
    if neg { p += 1 }
    let rem = end - p
    if rem != 3 && rem != 4 { return .None }
    if data[p] < '0' || data[p] > '9' { return .None }
    let acc = (data[p] - '0').to_i64()
    p += 1
    if rem == 4 {
        if data[p] < '0' || data[p] > '9' { return .None }
        acc = acc * 10 + (data[p] - '0').to_i64()
        p += 1
    }
    if data[p] != '.' || data[p + 1] < '0' || data[p + 1] > '9' { return .None }
    acc = acc * 10 + (data[p + 1] - '0').to_i64()
    .Some(if neg { -acc } else { acc })
}

@overflow(wrap)
priv fn step(data: [u8], keep: [u8], at: u64, mut t: Table) -> u64 {
    let end = data.find_byte(at, at + ROW_MAX, '\\n')
    let semi = data.find_byte(at, end, ';')
    let len = semi - at
    let .Some(value) = parse_bytes(data, semi + 1, end) else { t.bad = true; return STOP }
    if len == 0 || len > NAME_MAX || data[end] != '\\n' { t.bad = true; return STOP }
    if len < 32 {
        let name: [u8; 32] = [0; 32]
        for i in 0..len { name[i] = data[at + i] }
        name[len] = ';'
        let key = std.simd.u8x32.from_array(name)
        let i = find_slot(mut t, key, hash_name(key, t.seed))
        bump(mut t.slots.slice_mut(0, SLOTS), i, (value + BIAS).to_u32() | COUNT_ONE)
    } else {
        add_long(mut t.long, data, at, len, value)
    }
    end + 1
}

""")],
    # 16,384 slots for long names, hashed by their first 16 bytes and length.
    "long-names": [
        (LONG_HASH, "    let mix = (std.bytes.load_u64_le(data, at) + (std.bytes.load_u64_le(data, at + 8) << 1)) ^ len\n"
                    "    let hash = (mix * 0x517c_c1b7_2722_0a95) >> 50\n"),
        ("    let i = hash & SLOT_MASK\n    loop {\n        let n = t.index[i]", "    let i = hash & (SLOT_MASK >> 1)\n    loop {\n        let n = t.index[i]"),
        ("        i = (i + 1) & SLOT_MASK\n    }\n    assert t.rows.len() + 1 < SLOTS", "        i = (i + 1) & (SLOT_MASK >> 1)\n    }\n    assert t.rows.len() + 1 < SLOTS / 2"),
        ("t.index = Vec.filled(SLOTS, 0)", "t.index = Vec.filled(SLOTS / 2, 0)"),
    ],
    # Let the compiler take values out of the vector one lane at a time.
    "lanes": [("std.u64.black_box(0) & 7", "0")],
}


def version(changed):
    text = SOURCE
    for name in changed:
        for ours, theirs in WAYS[name]:
            assert ours in text, (name, ours[:60])
            text = text.replace(ours, theirs)
    return text


def main():
    out = pathlib.Path(sys.argv[1]).resolve()
    versions = {f"no-{w}": [w] for w in WAYS}
    versions |= {f"only-{w}": [x for x in WAYS if x != w] for w in WAYS}
    versions["none"] = list(WAYS)
    for name, changed in versions.items():
        folder = out / "src" / name
        folder.mkdir(parents=True, exist_ok=True)
        (folder / "main.blood").write_text(version(changed))
        (folder / "package.blood").write_text((ROOT / "blood/package.blood").read_text())
        subprocess.run([pathlib.Path.home() / ".blood/bin/blood", "build", "bloodline.main", "--release", "-o", out / name],
                       cwd=folder, check=True, stdout=subprocess.DEVNULL)
        print("built", name)


main()
