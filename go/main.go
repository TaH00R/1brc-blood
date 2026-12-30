// Go port of blood/main.blood: same blocks, tables, hash, seed search, eight-lane loop and row
// validation. See that file for why each step works. SIMD comes from the experimental
// simd/archsimd package (GOEXPERIMENT=simd). `unsafe` is used for loads and table access in the
// scanning code. BLOOD_THREADS sets the worker count, as for the Blood program.
package main

import (
	"bytes"
	"encoding/binary"
	"errors"
	"fmt"
	"io"
	"math"
	"math/bits"
	"os"
	"runtime"
	"slices"
	"strconv"
	"sync"
	"sync/atomic"
	"syscall"
	"unsafe"

	"simd/archsimd"
)

type (
	byteLanes = archsimd.Uint8x32
	lanes     = archsimd.Uint32x8
)

const (
	span        = 1 << 21
	core        = span - 4096
	view        = span + 4096
	slotCount   = 1 << 15
	slotMask    = slotCount - 1
	firstSeed   = 0x9e3779b1
	hashShift   = 32 - 15
	shortRow    = 38
	nameMax     = 100
	rowMax      = 107
	reseedTries = 200
	bias        = 1000
	countOne    = 1 << 31
	drainBlocks = 2
)

var (
	keep = func() (k [72]byte) {
		for i := range 33 {
			k[i] = 0xff
		}
		return
	}()
	errMalformed = errors.New("malformed row")
	errNames     = errors.New("too many names")
)

type slot struct {
	key      byteLanes
	packed   uint64
	sum      int64
	count    uint64
	min, max uint32
}

type agg struct {
	sum      int64
	count    uint64
	min, max int32
}

type name struct {
	hash uint64
	text []byte
	agg  agg
}

func at8(p unsafe.Pointer, i uint64) byteLanes {
	return archsimd.LoadUint8x32Array((*[32]byte)(unsafe.Add(p, i)))
}

func at64(p unsafe.Pointer, i uint64) uint64 { return *(*uint64)(unsafe.Add(p, i)) }

// first is the index of the first c in v, or 32.
func first(v, c byteLanes) uint32 { return uint32(bits.TrailingZeros32(v.Equal(c).ToBits())) }

func nameKey(raw byteLanes, n uint32) byteLanes {
	return raw.And(at8(unsafe.Pointer(&keep), uint64(32-n)))
}

func same(a, b byteLanes) bool { return a.Xor(b).IsZero() }

func parseValue(w uint64) (int32, uint64) {
	dot := bits.TrailingZeros64(^w & 0x10101000)
	sign := int64(^w<<59) >> 63
	digits := ((w &^ (uint64(sign) & 0xff)) << ((28 - dot) & 63)) & 0x0f000f0f00
	abs := int64((digits * 0x640a0001 >> 32) & 0x3ff)
	return int32((abs ^ sign) - sign), uint64(dot>>3) + 3
}

func valueOK(w uint64) bool {
	u := w
	if w&0xff == '-' {
		u = w >> 8
	}
	if u&0x1000 == 0 {
		u = u<<8 | 0x30
	}
	x := u ^ 0x0a302e3030
	return x&0xfff0fff0f0|((x&0x0f000f0f)+0x06000606)&0x10001010 == 0
}

func hashName(key byteLanes, seed uint32) uint64 {
	k := key.AsUint64x4().GetLo()
	word := k.GetElem(0) ^ k.GetElem(1)
	return uint64((uint32(word) ^ uint32(word>>32)<<3) * seed >> hashShift)
}

func bump(s *slot, v uint32) {
	s.packed += uint64(v)
	s.min = min(s.min, v)
	s.max = max(s.max, v)
}

// nameTable holds names of any length: long names, and all names in the final merge.
type nameTable struct {
	index []uint32
	rows  []name
}

func mix(hash, word uint64) uint64 {
	hash = (hash ^ word) * 0x9e3779b97f4a7c15
	return hash ^ hash>>32
}

func (t *nameTable) add(text []byte, a agg) error {
	if t.index == nil {
		t.index = make([]uint32, slotCount)
	}
	hash := uint64(len(text))
	rest := text
	for ; len(rest) >= 8; rest = rest[8:] {
		hash = mix(hash, binary.LittleEndian.Uint64(rest))
	}
	if len(rest) > 0 {
		var tail [8]byte
		if len(text) >= 8 {
			tail = [8]byte(text[len(text)-8:])
		} else {
			copy(tail[:], rest)
		}
		hash = mix(hash, binary.LittleEndian.Uint64(tail[:]))
	}
	i := hash & slotMask
	for ; t.index[i] != 0; i = (i + 1) & slotMask {
		r := &t.rows[t.index[i]-1]
		if r.hash == hash && bytes.Equal(r.text, text) {
			r.agg = agg{r.agg.sum + a.sum, r.agg.count + a.count, min(r.agg.min, a.min), max(r.agg.max, a.max)}
			return nil
		}
	}
	if len(t.rows)+1 >= slotCount {
		return errNames
	}
	t.rows = append(t.rows, name{hash, bytes.Clone(text), a})
	t.index[i] = uint32(len(t.rows))
	return nil
}

type table struct {
	slots                 []slot
	used                  []uint32
	names                 nameTable
	seed                  uint32
	displaced, reseededAt int
}

func freeSlot() slot { return slot{key: archsimd.BroadcastUint8x32(';'), min: math.MaxUint32} }

func (t *table) findSlot(key byteLanes, home uint64) (uint64, error) {
	vacant := archsimd.BroadcastUint8x32(';')
	for i := home; ; i = (i + 1) & slotMask {
		if same(t.slots[i].key, key) {
			return i, nil
		}
		if same(t.slots[i].key, vacant) {
			if len(t.used)+1 >= slotCount {
				return 0, errNames
			}
			t.slots[i].key = key
			t.used = append(t.used, uint32(i))
			if i != home {
				t.displaced++
			}
			return i, nil
		}
	}
}

// step aggregates one row without assumptions about its name and returns the next row.
func (t *table) step(data []byte, at uint64) (uint64, error) {
	base := unsafe.Pointer(&data[0])
	semis, lines := archsimd.BroadcastUint8x32(';'), archsimd.BroadcastUint8x32('\n')
	raw := at8(base, at)
	if n := first(raw, semis); n < 32 {
		w := at64(base, at+uint64(n)+1)
		if n == 0 || first(raw, lines) < n || !valueOK(w) {
			return 0, errMalformed
		}
		key := nameKey(raw, n)
		i, err := t.findSlot(key, hashName(key, t.seed))
		if err != nil {
			return 0, err
		}
		v, skip := parseValue(w)
		bump(&t.slots[i], uint32(v+bias)|countOne)
		return at + uint64(n) + 1 + skip, nil
	}
	archsimd.ClearAVXUpperBits()
	n := bytes.IndexByte(data[at:at+nameMax+1], ';')
	if n < 0 || bytes.IndexByte(data[at:at+uint64(n)], '\n') >= 0 {
		return 0, errMalformed
	}
	semi := at + uint64(n)
	w := at64(base, semi+1)
	if !valueOK(w) {
		return 0, errMalformed
	}
	v, skip := parseValue(w)
	// Without this, every SSE instruction in the calls below is slowed by the dirty AVX state.
	archsimd.ClearAVXUpperBits()
	return semi + 1 + skip, t.names.add(data[at:semi], agg{int64(v), 1, v, v})
}

func (t *table) drain() {
	for _, i := range t.used {
		s := &t.slots[i]
		n := s.packed >> 31
		s.count += n
		s.sum += int64(s.packed&(countOne-1)) - int64(n)*bias
		s.packed = 0
	}
}

func (t *table) reseed() error {
	if t.displaced == 0 || len(t.used) < t.reseededAt*2 {
		return nil
	}
	t.reseededAt = len(t.used)
	t.drain()
	rows := make([]slot, len(t.used))
	for n, i := range t.used {
		rows[n], t.slots[i] = t.slots[i], freeSlot()
	}
	owner := make([]uint32, slotCount)
	best, fewest, seed := t.seed, math.MaxInt, uint32(firstSeed)
	for round := uint32(1); round <= reseedTries; round++ {
		clashes := 0
		for n := range rows {
			i := hashName(rows[n].key, seed)
			if owner[i] == round {
				clashes++
			}
			owner[i] = round
		}
		if clashes < fewest {
			fewest, best = clashes, seed
		}
		if fewest == 0 || round >= 8 && fewest > 16 {
			break
		}
		seed = seed*0x915f77f5 + 2
	}
	t.seed, t.displaced, t.used = best, 0, t.used[:0]
	for n := range rows {
		i, err := t.findSlot(rows[n].key, hashName(rows[n].key, best))
		if err != nil {
			return err
		}
		t.slots[i] = rows[n]
	}
	return nil
}

//go:noinline
func (t *table) lookupGroup(base unsafe.Pointer, at, out *[8]uint32) bool {
	vacant := archsimd.BroadcastUint8x32(';')
	for c, p := range at {
		raw := at8(base, uint64(p))
		n := first(raw, vacant)
		if n == 32 {
			return false
		}
		key := nameKey(raw, n)
		i := hashName(key, t.seed)
		for !same(t.slots[i].key, key) {
			if same(t.slots[i].key, vacant) {
				return false
			}
			i = (i + 1) & slotMask
		}
		out[c] = uint32(i)
	}
	return true
}

func join(a, b archsimd.Uint64x2) lanes {
	var v archsimd.Uint64x4
	return v.SetLo(a).SetHi(b).AsUint32x8()
}

func word(p unsafe.Pointer, i uint64) archsimd.Uint64x2 {
	return archsimd.Uint64x2{}.SetElem(0, at64(p, i))
}

// scanKnown is the hot loop. It returns false, with pos at the current group, on meeting an
// unknown name. The lanes are spelled out because Go keeps arrays of vectors in memory.
//
//go:noinline
func (t *table) scanKnown(base unsafe.Pointer, pos *[8]uint32, rounds uint32) (bool, error) {
	set := archsimd.BroadcastUint32x8
	semis := archsimd.BroadcastUint8x32(';')
	zero, low, seeds := set(0), set(0xff), set(t.seed)
	dash, digit2, pad, zeros := set('-'), set(0x1000), set(0x30), set(0x302e3030)
	nibbles, rest, carry, carried := set(0x0f000f0f), set(0xf0fff0f0), set(0x06000606), set(0x10001010)
	newline, hundred, ten, six, base1000 := set('\n'), set(100).AsInt16x16(), set(10).AsInt16x16(), set(6), set(bias|countOne)
	slots := (*[slotCount]slot)(t.slots)
	wrong := zero
	known := true
	var value, skip, homes [8]uint32
	p0, p1, p2, p3 := uint64(pos[0]), uint64(pos[1]), uint64(pos[2]), uint64(pos[3])
	p4, p5, p6, p7 := uint64(pos[4]), uint64(pos[5]), uint64(pos[6]), uint64(pos[7])
	for ; rounds > 0; rounds-- {
		r0, r1, r2, r3 := at8(base, p0), at8(base, p1), at8(base, p2), at8(base, p3)
		n0, n1, n2, n3 := first(r0, semis), first(r1, semis), first(r2, semis), first(r3, semis)
		k0, k1, k2, k3 := nameKey(r0, n0), nameKey(r1, n1), nameKey(r2, n2), nameKey(r3, n3)
		r4, r5, r6, r7 := at8(base, p4), at8(base, p5), at8(base, p6), at8(base, p7)
		n4, n5, n6, n7 := first(r4, semis), first(r5, semis), first(r6, semis), first(r7, semis)
		k4, k5, k6, k7 := nameKey(r4, n4), nameKey(r5, n5), nameKey(r6, n6), nameKey(r7, n7)

		l0, l1, l4, l5 := k0.AsUint64x4().GetLo(), k1.AsUint64x4().GetLo(), k4.AsUint64x4().GetLo(), k5.AsUint64x4().GetLo()
		x0, x1 := join(l0.InterleaveLo(l1), l4.InterleaveLo(l5)), join(l0.InterleaveHi(l1), l4.InterleaveHi(l5))
		l2, l3, l6, l7 := k2.AsUint64x4().GetLo(), k3.AsUint64x4().GetLo(), k6.AsUint64x4().GetLo(), k7.AsUint64x4().GetLo()
		y0, y1 := join(l2.InterleaveLo(l3), l6.InterleaveLo(l7)), join(l2.InterleaveHi(l3), l6.InterleaveHi(l7))
		lo := x0.ConcatPermuteScalarsGrouped(0, 2, 4, 6, y0).Xor(x1.ConcatPermuteScalarsGrouped(0, 2, 4, 6, y1))
		hi := x0.ConcatPermuteScalarsGrouped(1, 3, 5, 7, y0).Xor(x1.ConcatPermuteScalarsGrouped(1, 3, 5, 7, y1))
		lo.Xor(hi.ShiftAllLeft(3)).Mul(seeds).ShiftAllRight(hashShift).StoreArray(&homes)
		s0, s1, s2, s3 := &slots[homes[0]&slotMask], &slots[homes[1]&slotMask], &slots[homes[2]&slotMask], &slots[homes[3]&slotMask]
		s4, s5, s6, s7 := &slots[homes[4]&slotMask], &slots[homes[5]&slotMask], &slots[homes[6]&slotMask], &slots[homes[7]&slotMask]
		diff := s0.key.Xor(k0).Or(s1.key.Xor(k1)).Or(s2.key.Xor(k2)).Or(s3.key.Xor(k3)).
			Or(s4.key.Xor(k4)).Or(s5.key.Xor(k5)).Or(s6.key.Xor(k6)).Or(s7.key.Xor(k7))
		if !diff.IsZero() {
			at := [8]uint32{uint32(p0), uint32(p1), uint32(p2), uint32(p3), uint32(p4), uint32(p5), uint32(p6), uint32(p7)}
			if !t.lookupGroup(base, &at, &homes) {
				known = false
				break
			}
			s0, s1, s2, s3 = &slots[homes[0]&slotMask], &slots[homes[1]&slotMask], &slots[homes[2]&slotMask], &slots[homes[3]&slotMask]
			s4, s5, s6, s7 = &slots[homes[4]&slotMask], &slots[homes[5]&slotMask], &slots[homes[6]&slotMask], &slots[homes[7]&slotMask]
		}
		p0, p1, p2, p3 = p0+uint64(n0), p1+uint64(n1), p2+uint64(n2), p3+uint64(n3)
		p4, p5, p6, p7 = p4+uint64(n4), p5+uint64(n5), p6+uint64(n6), p7+uint64(n7)
		x := join(word(base, p0).InterleaveLo(word(base, p1)), word(base, p4).InterleaveLo(word(base, p5)))
		y := join(word(base, p2).InterleaveLo(word(base, p3)), word(base, p6).InterleaveLo(word(base, p7)))
		a, b := x.ConcatPermuteScalarsGrouped(0, 2, 4, 6, y), x.ConcatPermuteScalarsGrouped(1, 3, 5, 7, y)
		neg := a.ShiftAllRight(8).And(low).Equal(dash)
		text := a.ShiftAllRight(16).Or(b.ShiftAllLeft(16)).IfElse(neg, a.ShiftAllRight(8).Or(b.ShiftAllLeft(24)))
		brief := text.And(digit2).Equal(zero)
		v := text.ShiftAllLeft(8).Or(pad).IfElse(brief, text).Xor(zeros)
		digits := v.And(nibbles)
		line := text.ShiftAllRight(24).IfElse(brief, b.ShiftAllRight(16).IfElse(neg, b.ShiftAllRight(8)))
		wrong = wrong.Or(v.And(rest)).Or(digits.Add(carry).And(carried)).Or(line.Xor(newline).And(low))
		abs := digits.And(low).AsInt16x16().DotProductPairs(hundred).
			Add(digits.ShiftAllRight(8).And(low).AsInt16x16().DotProductPairs(ten)).AsUint32x8().Add(digits.ShiftAllRight(24))
		base1000.Sub(abs).IfElse(neg, base1000.Add(abs)).StoreArray(&value)
		six.Add(brief.ToInt32x8().AsUint32x8()).Sub(neg.ToInt32x8().AsUint32x8()).StoreArray(&skip)
		p0, p1, p2, p3 = p0+uint64(skip[0]), p1+uint64(skip[1]), p2+uint64(skip[2]), p3+uint64(skip[3])
		p4, p5, p6, p7 = p4+uint64(skip[4]), p5+uint64(skip[5]), p6+uint64(skip[6]), p7+uint64(skip[7])
		bump(s0, value[0])
		bump(s1, value[1])
		bump(s2, value[2])
		bump(s3, value[3])
		bump(s4, value[4])
		bump(s5, value[5])
		bump(s6, value[6])
		bump(s7, value[7])
	}
	*pos = [8]uint32{uint32(p0), uint32(p1), uint32(p2), uint32(p3), uint32(p4), uint32(p5), uint32(p6), uint32(p7)}
	if !wrong.AsUint8x32().IsZero() {
		return false, errMalformed
	}
	return known, nil
}

func nextRow(data []byte, at, end uint64) uint64 {
	if at < end {
		if n := bytes.IndexByte(data[at:end], '\n'); n >= 0 {
			return at + uint64(n) + 1
		}
	}
	return end
}

func (t *table) scan(data []byte, start, end uint64) error {
	var pos, stop [8]uint32
	at := start
	for c := range uint64(8) {
		pos[c] = uint32(at)
		if c == 7 {
			at = end
		} else {
			at = max(at, nextRow(data, start+(end-start)*(c+1)/8, end))
		}
		stop[c] = uint32(at)
	}
	run := func(c, rows int) error {
		for ; rows > 0 && pos[c] < stop[c]; rows-- {
			next, err := t.step(data, uint64(pos[c]))
			if err != nil {
				return err
			}
			pos[c] = uint32(next)
		}
		return nil
	}
	for {
		least := uint32(math.MaxUint32)
		for c := range 8 {
			least = min(least, stop[c]-min(pos[c], stop[c]))
		}
		if least < shortRow {
			break
		}
		known, err := t.scanKnown(unsafe.Pointer(&data[0]), &pos, least/shortRow)
		if err != nil {
			return err
		}
		for c := 0; !known && c < 8; c++ {
			if err := run(c, 8); err != nil {
				return err
			}
		}
	}
	for c := range 8 {
		if err := run(c, math.MaxInt); err != nil {
			return err
		}
	}
	return nil
}

func (t *table) scanBlock(data []byte, have uint64, isFirst, last bool) error {
	start, end := uint64(0), have
	if !isFirst {
		start = nextRow(data, 0, have)
	}
	if !last {
		end = nextRow(data, core, have)
	}
	if start > rowMax || !last && end > core+rowMax {
		return errMalformed
	}
	if start < end {
		if err := t.scan(data, start, end); err != nil {
			return err
		}
	}
	return t.reseed()
}

func work(file *os.File, size, blocks uint64, next *atomic.Uint64) (*table, error) {
	t := &table{slots: make([]slot, slotCount), seed: firstSeed}
	for i := range t.slots {
		t.slots[i] = freeSlot()
	}
	for done := 1; ; done++ {
		b := next.Add(1) - 1
		if b >= blocks {
			break
		}
		from, last := b*core, b+1 == blocks
		if size-from >= view {
			data, err := syscall.Mmap(int(file.Fd()), int64(from), view, syscall.PROT_READ, syscall.MAP_PRIVATE)
			if err != nil {
				return nil, err
			}
			err = t.scanBlock(data, view, b == 0, last)
			syscall.Munmap(data)
			if err != nil {
				return nil, err
			}
		} else {
			tail := bytes.Repeat([]byte{'\n'}, view)
			if _, err := io.ReadFull(io.NewSectionReader(file, int64(from), int64(size-from)), tail[:size-from]); err != nil {
				return nil, err
			}
			if err := t.scanBlock(tail, size-from, b == 0, last); err != nil {
				return nil, err
			}
		}
		if done%drainBlocks == 0 {
			t.drain()
		}
	}
	t.drain()
	return t, nil
}

func put(out []byte, v int64) []byte {
	if v < 0 {
		out, v = append(out, '-'), -v
	}
	return append(strconv.AppendInt(out, v/10, 10), '.', byte('0'+v%10))
}

func mean(sum int64, count uint64) int64 {
	d := int64(count) * 2
	n := sum*2 + int64(count)
	if n%d < 0 {
		return n/d - 1
	}
	return n / d
}

func run(path string) error {
	file, err := os.Open(path)
	if err != nil {
		return err
	}
	info, err := file.Stat()
	if err != nil {
		return err
	}
	size := uint64(info.Size())
	blocks := (size + core - 1) / core
	width, err := strconv.ParseUint(os.Getenv("BLOOD_THREADS"), 10, 32)
	if err != nil || width == 0 {
		width = uint64(runtime.NumCPU())
	}
	width = min(width, blocks, 64)
	tables, errs := make([]*table, width), make([]error, width)
	var next atomic.Uint64
	var wait sync.WaitGroup
	for w := range width {
		wait.Go(func() {
			if tables[w], errs[w] = work(file, size, blocks, &next); errs[w] != nil {
				next.Store(blocks) // stop the others from claiming more blocks
			}
		})
	}
	wait.Wait()
	if err := errors.Join(errs...); err != nil {
		return err
	}
	var all nameTable
	tenths := func(v uint32) int32 { return int32(v&(countOne-1)) - bias }
	for _, t := range tables {
		for _, i := range t.used {
			s := &t.slots[i]
			var key [32]byte
			s.key.StoreArray(&key)
			if err := all.add(key[:bytes.IndexByte(key[:], ';')], agg{s.sum, s.count, tenths(s.min), tenths(s.max)}); err != nil {
				return err
			}
		}
		for _, r := range t.names.rows {
			if err := all.add(r.text, r.agg); err != nil {
				return err
			}
		}
	}
	slices.SortFunc(all.rows, func(a, b name) int { return bytes.Compare(a.text, b.text) })
	out := []byte{'{'}
	for n, r := range all.rows {
		if n > 0 {
			out = append(out, ", "...)
		}
		out = put(append(append(out, r.text...), '='), int64(r.agg.min))
		out = put(append(out, '/'), mean(r.agg.sum, r.agg.count))
		out = put(append(out, '/'), int64(r.agg.max))
	}
	_, err = os.Stdout.Write(append(out, "}\n"...))
	return err
}

func main() {
	path := "measurements.txt"
	if len(os.Args) > 1 {
		path = os.Args[1]
	}
	if err := run(path); err != nil {
		fmt.Fprintf(os.Stderr, "bloodline: %s: %v\n", path, err)
		os.Exit(2)
	}
}
