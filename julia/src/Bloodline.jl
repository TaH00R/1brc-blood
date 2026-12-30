"""
Julia port of blood/main.blood: same blocks, tables, hash, seed search, eight-lane loop and row
validation. See that file for why each step works. Vector operations are LLVM instructions through
`Base.llvmcall`, and the scanning code uses raw pointers. There are no dependencies. It is a
package so that Julia can cache its compiled code. BLOOD_THREADS sets the number of tasks.
"""
module Bloodline

const Bytes = NTuple{32,VecElement{UInt8}}
const Lanes = NTuple{8,VecElement{UInt32}}
const Words = NTuple{4,VecElement{UInt64}}
const Data = Ptr{UInt8}

const SPAN = 1 << 21
const CORE = SPAN - 4096
const VIEW = SPAN + 4096
const SLOTS = 1 << 15
const SLOT_MASK = SLOTS - 1
const FIRST_SEED = 0x9e3779b1
const HASH_SHIFT = 32 - 15
const SHORT_ROW = 38
const NAME_MAX = 100
const ROW_MAX = 107
const RESEED_TRIES = 200
const BIAS = 1000
const COUNT_ONE = UInt32(1) << 31
const DRAIN_BLOCKS = 2
const SEMI = UInt8(';')
const LINE = UInt8('\n')

struct BadInput <: Exception
    why::String
end
Base.showerror(io::IO, e::BadInput) = print(io, e.why)
@noinline malformed() = throw(BadInput("malformed row"))

# --- Vectors ---------------------------------------------------------------------------------

for (name, op) in ((:vadd, "add"), (:vsub, "sub"), (:vmul, "mul"), (:vand, "and"), (:vor, "or"), (:vxor, "xor"), (:vshl, "shl"), (:vshr, "lshr"))
    for (T, ir) in ((Lanes, "<8 x i32>"), (Bytes, "<32 x i8>"))
        code = "%r = $op $ir %0, %1\nret $ir %r"
        @eval @inline $name(a::$T, b::$T) = Base.llvmcall($code, $T, Tuple{$T,$T}, a, b)
    end
end
for (from, a) in ((Bytes, "<32 x i8>"), (Lanes, "<8 x i32>"), (Words, "<4 x i64>")), (to, b) in ((Bytes, "<32 x i8>"), (Lanes, "<8 x i32>"), (Words, "<4 x i64>"))
    from === to && continue
    code = "%r = bitcast $a %0 to $b\nret $b %r"
    @eval @inline cast(::Type{$to}, x::$from) = Base.llvmcall($code, $to, Tuple{$from}, x)
end
@inline bytes(x) = ntuple(_ -> VecElement(x % UInt8), Val(32))
@inline lanes(x) = ntuple(_ -> VecElement(x % UInt32), Val(8))
"All ones in the lanes where `a` equals `b`."
@inline veq(a::Lanes, b::Lanes) = Base.llvmcall("""
    %m = icmp eq <8 x i32> %0, %1
    %r = sext <8 x i1> %m to <8 x i32>
    ret <8 x i32> %r""", Lanes, Tuple{Lanes,Lanes}, a, b)
@inline eqmask(a::Bytes, b::Bytes) = Base.llvmcall("""
    %m = icmp eq <32 x i8> %0, %1
    %r = bitcast <32 x i1> %m to i32
    ret i32 %r""", UInt32, Tuple{Bytes,Bytes}, a, b)
@inline pick(m::Lanes, a::Lanes, b::Lanes) = Base.llvmcall("""
    %m = icmp slt <8 x i32> %0, zeroinitializer
    %r = select <8 x i1> %m, <8 x i32> %1, <8 x i32> %2
    ret <8 x i32> %r""", Lanes, Tuple{Lanes,Lanes,Lanes}, m, a, b)
@inline evens(a::Lanes, b::Lanes) = Base.llvmcall("""
    %r = shufflevector <8 x i32> %0, <8 x i32> %1, <8 x i32> <i32 0, i32 2, i32 8, i32 10, i32 4, i32 6, i32 12, i32 14>
    ret <8 x i32> %r""", Lanes, Tuple{Lanes,Lanes}, a, b)
@inline odds(a::Lanes, b::Lanes) = Base.llvmcall("""
    %r = shufflevector <8 x i32> %0, <8 x i32> %1, <8 x i32> <i32 1, i32 3, i32 9, i32 11, i32 5, i32 7, i32 13, i32 15>
    ret <8 x i32> %r""", Lanes, Tuple{Lanes,Lanes}, a, b)
"A load the compiler may not turn back into a lane extract."
@inline volatile(p::Ptr{UInt32}, i) = Base.llvmcall("""
    %r = load volatile i32, ptr %0
    ret i32 %r""", UInt32, Tuple{Ptr{UInt32}}, p + 4i)

@inline load(::Type{T}, p::Ptr, at=0) where {T} = unsafe_load(Ptr{T}(p + at))
"Index of the first `c` in `v`, or 32."
@inline first_of(v::Bytes, c::UInt8) = trailing_zeros(eqmask(v, bytes(c)))
@inline same(a::Bytes, b::Bytes) = eqmask(a, b) == 0xffffffff

const KEEP = UInt8[i <= 33 ? 0xff : 0x00 for i in 1:72]
@inline name_key(raw::Bytes, keep::Data, len) = vand(raw, load(Bytes, keep, 32 - len))

# --- Rows ------------------------------------------------------------------------------------

@inline function parse_value(w::UInt64)
    dot = trailing_zeros(~w & 0x10101000)
    sign = ((~w << 59) % Int64) >> 63
    digits = ((w & ~((sign % UInt64) & 0xff)) << ((28 - dot) & 63)) & 0x0f000f0f00
    abs = (((digits * 0x640a0001) >> 32) & 0x3ff) % Int64
    return (abs ⊻ sign) - sign, (dot >> 3) + 3
end

function value_ok(w::UInt64)
    u = w & 0xff == UInt8('-') ? w >> 8 : w
    x = (u & 0x1000 == 0 ? (u << 8) | 0x30 : u) ⊻ 0x0a302e3030
    return (x & 0xfff0fff0f0) | (((x & 0x0f000f0f) + 0x06000606) & 0x10001010) == 0
end

@inline function hash_name(key::Bytes, seed::UInt32)
    words = cast(Words, key)
    word = words[1].value ⊻ words[2].value
    return Int((((word % UInt32) ⊻ (((word >> 32) % UInt32) << 3)) * seed) >> HASH_SHIFT)
end

mutable struct Name
    const hash::UInt64
    const at::Int
    const len::Int
    sum::Int64
    count::Int64
    min::Int64
    max::Int64
end

"Names of any length, used for long names and for the final merge."
struct NameTable
    index::Vector{UInt32}
    rows::Vector{Name}
    names::Vector{UInt8}
end
NameTable() = NameTable(zeros(UInt32, SLOTS), Name[], UInt8[])
text(t::NameTable, r::Name) = view(t.names, r.at+1:r.at+r.len)

@inline mix(h::UInt64, w::UInt64) = (h = (h ⊻ w) * 0x9e3779b97f4a7c15; h ⊻ (h >> 32))

function add!(t::NameTable, p::Data, len::Int, sum, count, low, high)
    hash = len % UInt64
    w = 0
    while w + 8 <= len
        hash = mix(hash, load(UInt64, p, w))
        w += 8
    end
    if w < len
        tail = UInt64(0)
        if w > 0
            tail = load(UInt64, p, len - 8)
        else
            for k in 0:len-1
                tail |= UInt64(unsafe_load(p + k)) << 8k
            end
        end
        hash = mix(hash, tail)
    end
    i = (hash % Int) & SLOT_MASK
    while (n = t.index[i+1]) != 0
        r = t.rows[n]
        if r.hash == hash && r.len == len && (GC.@preserve t @ccall memcmp((pointer(t.names) + r.at)::Ptr{UInt8}, p::Ptr{UInt8}, len::Csize_t)::Cint) == 0
            r.sum += sum
            r.count += count
            r.min = min(r.min, low)
            r.max = max(r.max, high)
            return
        end
        i = (i + 1) & SLOT_MASK
    end
    length(t.rows) + 1 < SLOTS || throw(BadInput("too many names"))
    push!(t.rows, Name(hash, length(t.names), len, sum, count, low, high))
    append!(t.names, unsafe_wrap(Array, p, len))
    t.index[i+1] = length(t.rows)
    return
end

# --- Slots: 64 bytes each, holding key, packed, sum, count, min and max -----------------------

struct Slot
    key::Bytes
    packed::UInt64
    sum::Int64
    count::UInt64
    min::UInt32
    max::UInt32
end
const FREE = Slot(bytes(SEMI), 0, 0, 0, typemax(UInt32), 0)
@assert sizeof(Slot) == 64

mutable struct Table
    const slots::Ptr{Slot}
    const keep::Data
    const buffer::Ptr{UInt32}
    const used::Vector{Int}
    const names::NameTable
    seed::UInt32
    displaced::Int
    reseeded_at::Int
end

function Table()
    memory = Ref{Ptr{Cvoid}}()
    size = SLOTS * sizeof(Slot)
    (@ccall posix_memalign(memory::Ptr{Ptr{Cvoid}}, (1 << 21)::Csize_t, (size + 4096)::Csize_t)::Cint) == 0 || throw(OutOfMemoryError())
    slots = Ptr{Slot}(memory[])
    for i in 1:SLOTS
        unsafe_store!(slots, FREE, i)
    end
    return Table(slots, pointer(KEEP), Ptr{UInt32}(memory[] + size), Int[], NameTable(), FIRST_SEED, 0, 0)
end

@inline key_at(slots::Ptr{Slot}, i) = load(Bytes, slots + 64i)

@inline function bump(slots::Ptr{Slot}, i, v::UInt32)
    p = slots + 64i
    unsafe_store!(Ptr{UInt64}(p + 32), load(UInt64, p, 32) + v)
    v < load(UInt32, p, 56) && unsafe_store!(Ptr{UInt32}(p + 56), v)
    v > load(UInt32, p, 60) && unsafe_store!(Ptr{UInt32}(p + 60), v)
    return
end

function find_slot(t::Table, key::Bytes, home::Int)
    i = home
    while true
        have = key_at(t.slots, i)
        same(have, key) && return i
        if same(have, bytes(SEMI))
            length(t.used) + 1 < SLOTS || throw(BadInput("too many names"))
            unsafe_store!(Ptr{Bytes}(t.slots + 64i), key)
            push!(t.used, i)
            t.displaced += i != home
            return i
        end
        i = (i + 1) & SLOT_MASK
    end
end

"Aggregates one row without assumptions about its name; returns the next row."
function step(t::Table, data::Data, at::Int)
    raw = load(Bytes, data, at)
    len = first_of(raw, SEMI)
    if len < 32
        w = load(UInt64, data, at + len + 1)
        (len == 0 || first_of(raw, LINE) < len || !value_ok(w)) && malformed()
        key = name_key(raw, t.keep, len)
        value, skip = parse_value(w)
        bump(t.slots, find_slot(t, key, hash_name(key, t.seed)), ((value + BIAS) % UInt32) | COUNT_ONE)
        return at + len + 1 + skip
    end
    semi = find_byte(data, SEMI, at, at + NAME_MAX + 1)
    (semi < 0 || find_byte(data, LINE, at, semi) >= 0) && malformed()
    w = load(UInt64, data, semi + 1)
    value_ok(w) || malformed()
    value, skip = parse_value(w)
    add!(t.names, data + at, semi - at, value, 1, value, value)
    return semi + 1 + skip
end

function find_byte(data::Data, byte::UInt8, from::Int, to::Int)
    from < to || return -1
    p = @ccall memchr((data + from)::Ptr{UInt8}, byte::Cint, (to - from)::Csize_t)::Ptr{UInt8}
    return p == C_NULL ? -1 : p - data |> Int
end

function next_row(data::Data, at::Int, to::Int)
    n = find_byte(data, LINE, at, to)
    return n < 0 ? to : n + 1
end

function drain(t::Table)
    for i in t.used
        s = unsafe_load(t.slots, i + 1)
        count = s.packed >> 31
        sum = s.sum + Int64(s.packed & (COUNT_ONE - 1)) - Int64(count) * BIAS
        unsafe_store!(t.slots, Slot(s.key, 0, sum, s.count + count, s.min, s.max), i + 1)
    end
end

function reseed(t::Table)
    (t.displaced == 0 || length(t.used) < 2t.reseeded_at) && return
    t.reseeded_at = length(t.used)
    drain(t)
    rows = [unsafe_load(t.slots, i + 1) for i in t.used]
    foreach(i -> unsafe_store!(t.slots, FREE, i + 1), t.used)
    owner = zeros(Int, SLOTS)
    best, next, fewest = t.seed, FIRST_SEED, typemax(Int)
    for round in 1:RESEED_TRIES
        clashes = 0
        for r in rows
            i = hash_name(r.key, next) + 1
            clashes += owner[i] == round
            owner[i] = round
        end
        if clashes < fewest
            fewest, best = clashes, next
        end
        (fewest == 0 || (round >= 8 && fewest > 16)) && break
        next = next * 0x915f77f5 + UInt32(2)
    end
    t.seed = best
    t.displaced = 0
    empty!(t.used)
    for r in rows
        unsafe_store!(t.slots, r, find_slot(t, r.key, hash_name(r.key, best)) + 1)
    end
end

"Slots of the names at `at`, or `nothing` if any is new or longer than a slot holds."
@noinline function lookup_group(t::Table, data::Data, at::NTuple{8,Int})
    out = MVec()
    for c in 1:8
        raw = load(Bytes, data, at[c])
        len = first_of(raw, SEMI)
        len == 32 && return nothing
        key = name_key(raw, t.keep, len)
        i = hash_name(key, t.seed)
        while !same(key_at(t.slots, i), key)
            same(key_at(t.slots, i), bytes(SEMI)) && return nothing
            i = (i + 1) & SLOT_MASK
        end
        out.x = Base.setindex(out.x, i, c)
    end
    return out.x
end
mutable struct MVec
    x::NTuple{8,Int}
    MVec() = new(ntuple(_ -> 0, 8))
end

"""
`@eight c expr` is the tuple of `expr` for c = 1 to 8. It is a macro and not a closure because
closures over reassigned variables keep them on the heap.
"""
macro eight(name, body)
    put(x, c) = x === name ? c : x isa Expr ? Expr(x.head, map(a -> put(a, c), x.args)...) : x
    return esc(Expr(:tuple, (put(body, c) for c in 1:8)...))
end
@inline words(a, b, c, d) = cast(Lanes, (VecElement(a), VecElement(b), VecElement(c), VecElement(d)))
@inline shl(v::Lanes, n) = vshl(v, lanes(n))
@inline shr(v::Lanes, n) = vshr(v, lanes(n))

"The hot loop. Returns the positions, and false on meeting an unknown name in the current group."
@noinline function scan_known(t::Table, data::Data, p::NTuple{8,Int}, rounds::Int)
    slots, keep, seeds = t.slots, t.keep, lanes(t.seed)
    values, skips = t.buffer, t.buffer + 32
    zero, low = lanes(0), lanes(0xff)
    wrong = zero
    known = true
    for _ in 1:rounds
        raw = @eight c load(Bytes, data, p[c])
        n = @eight c first_of(raw[c], SEMI)
        k = @eight c name_key(raw[c], keep, n[c])
        w = @eight c cast(Words, k[c])
        x0, y0 = words(w[1][1].value, w[2][1].value, w[5][1].value, w[6][1].value), words(w[3][1].value, w[4][1].value, w[7][1].value, w[8][1].value)
        x1, y1 = words(w[1][2].value, w[2][2].value, w[5][2].value, w[6][2].value), words(w[3][2].value, w[4][2].value, w[7][2].value, w[8][2].value)
        mixed = vxor(vxor(evens(x0, y0), evens(x1, y1)), shl(vxor(odds(x0, y0), odds(x1, y1)), 3))
        homes = shr(vmul(mixed, seeds), HASH_SHIFT)
        i = @eight c Int(homes[c].value)
        d = @eight c vxor(key_at(slots, i[c]), k[c])
        diff = vor(vor(vor(d[1], d[2]), vor(d[3], d[4])), vor(vor(d[5], d[6]), vor(d[7], d[8])))
        if !same(diff, bytes(0))
            found = lookup_group(t, data, p)
            if found === nothing
                known = false
                break
            end
            i = found
        end
        q = @eight c p[c] + n[c]
        v8 = @eight c load(UInt64, data, q[c])
        x, y = words(v8[1], v8[2], v8[5], v8[6]), words(v8[3], v8[4], v8[7], v8[8])
        a, b = evens(x, y), odds(x, y)
        neg = veq(vand(shr(a, 8), low), lanes('-'))
        text = pick(neg, vor(shr(a, 16), shl(b, 16)), vor(shr(a, 8), shl(b, 24)))
        brief = veq(vand(text, lanes(0x1000)), zero)
        v = vxor(pick(brief, vor(shl(text, 8), lanes(0x30)), text), lanes(0x302e3030))
        digits = vand(v, lanes(0x0f000f0f))
        line = pick(brief, shr(text, 24), pick(neg, shr(b, 16), shr(b, 8)))
        bad = vor(vand(v, lanes(0xf0fff0f0)), vand(vadd(digits, lanes(0x06000606)), lanes(0x10001010)))
        wrong = vor(wrong, vor(bad, vand(vxor(line, lanes(LINE)), low)))
        abs = vadd(vadd(vmul(vand(digits, low), lanes(100)), vmul(vand(shr(digits, 8), low), lanes(10))), shr(digits, 24))
        base = lanes(BIAS | COUNT_ONE)
        unsafe_store!(Ptr{Lanes}(values), pick(neg, vsub(base, abs), vadd(base, abs)))
        unsafe_store!(Ptr{Lanes}(skips), vsub(vadd(lanes(6), brief), neg))
        p = @eight c q[c] + Int(volatile(skips, c - 1))
        @eight c bump(slots, i[c], volatile(values, c - 1))
    end
    same(cast(Bytes, wrong), bytes(0)) || malformed()
    return p, known
end

function scan(t::Table, data::Data, start::Int, stop::Int)
    from, to = Vector{Int}(undef, 8), Vector{Int}(undef, 8)
    at = start
    for c in 1:8
        from[c] = at
        at = c == 8 ? stop : max(at, next_row(data, start + (stop - start) * c ÷ 8, stop))
        to[c] = at
    end
    while true
        rounds = max(minimum(c -> to[c] - from[c], 1:8), 0) ÷ SHORT_ROW
        rounds == 0 && break
        p, known = scan_known(t, data, (@eight c from[c]), rounds)
        from .= p
        if !known
            for c in 1:8, _ in 1:8
                from[c] < to[c] && (from[c] = step(t, data, from[c]))
            end
        end
    end
    for c in 1:8
        while from[c] < to[c]
            from[c] = step(t, data, from[c])
        end
    end
end

function scan_block(t::Table, data::Data, have::Int, is_first::Bool, is_last::Bool)
    start = is_first ? 0 : next_row(data, 0, have)
    stop = is_last ? have : next_row(data, CORE, have)
    (start > ROW_MAX || (!is_last && stop > CORE + ROW_MAX)) && malformed()
    start < stop && scan(t, data, start, stop)
    reseed(t)
end

function work(file::RawFD, size::Int, blocks::Int, next::Threads.Atomic{Int})
    t = Table()
    done = 0
    while (b = Threads.atomic_add!(next, 1)) < blocks
        from, rest, is_last = b * CORE, size - b * CORE, b + 1 == blocks
        if rest >= VIEW
            # PROT_READ, MAP_PRIVATE
            p = @ccall mmap(C_NULL::Ptr{Cvoid}, VIEW::Csize_t, 1::Cint, 2::Cint, file::RawFD, from::Int64)::Ptr{UInt8}
            p == Ptr{UInt8}(-1) && systemerror("mmap")
            try
                scan_block(t, p, VIEW, b == 0, is_last)
            finally
                @ccall munmap(p::Ptr{Cvoid}, VIEW::Csize_t)::Cint
            end
        else
            tail = fill(LINE, VIEW)
            GC.@preserve tail begin
                got = 0
                while got < rest
                    r = @ccall pread(file::RawFD, (pointer(tail) + got)::Ptr{UInt8}, (rest - got)::Csize_t, (from + got)::Int64)::Cssize_t
                    r < 0 && systemerror("read")
                    r == 0 && throw(BadInput("file shrank"))
                    got += r
                end
                scan_block(t, pointer(tail), rest, b == 0, is_last)
            end
        end
        done += 1
        done % DRAIN_BLOCKS == 0 && drain(t)
    end
    drain(t)
    return t
end

function put(out::IO, v)
    print(out, v < 0 ? "-" : "", abs(v) ÷ 10, '.', abs(v) % 10)
end

function run(path::String, out::IO)
    file = open(path)
    size = Int(filesize(file))
    blocks = cld(size, CORE)
    width = something(tryparse(Int, get(ENV, "BLOOD_THREADS", "")), 0)
    width = min(width > 0 ? width : Threads.nthreads(), 64, blocks)
    next = Threads.Atomic{Int}(0)
    results = Vector{Union{Table,Exception}}(undef, width)
    @sync for w in 1:width
        Threads.@spawn results[w] = try
            work(fd(file), size, blocks, next)
        catch e
            next[] = blocks  # stop the others from claiming more blocks
            e isa Exception ? e : ErrorException("unknown")
        end
    end
    close(file)
    all = NameTable()
    for t in results
        t isa Exception && throw(t)
        for i in t.used
            s = unsafe_load(t.slots, i + 1)
            tenths(v) = Int(v & (COUNT_ONE - 1)) - BIAS
            add!(all, Data(t.slots + 64i), Int(first_of(s.key, SEMI)), s.sum, s.count, tenths(s.min), tenths(s.max))
        end
        for r in t.names.rows
            GC.@preserve t add!(all, pointer(t.names.names) + r.at, r.len, r.sum, r.count, r.min, r.max)
        end
    end
    buffer = IOBuffer()
    print(buffer, '{')
    for (n, r) in enumerate(sort!(all.rows; by=r -> text(all, r)))
        n > 1 && print(buffer, ", ")
        write(buffer, text(all, r))
        print(buffer, '=')
        put(buffer, r.min)
        print(buffer, '/')
        put(buffer, fld(2r.sum + r.count, 2r.count))
        print(buffer, '/')
        put(buffer, r.max)
    end
    print(buffer, "}\n")
    write(out, take!(buffer))
    return
end

function (@main)(args)
    path = isempty(args) ? "measurements.txt" : args[1]
    try
        run(path, stdout)
    catch e
        e isa Union{BadInput,SystemError} || rethrow()
        println(stderr, "bloodline: ", path, ": ", sprint(showerror, e))
        return 2
    end
    return 0
end

# Compile the program into the package image, by running it once on a small file.
if ccall(:jl_generating_output, Cint, ()) == 1
    mktemp() do path, io
        for n in 1:40_000
            print(io, "station ", n % 700, n % 50 == 0 ? " with a name of over 32 bytes" : "", ';', n % 90 - 40, '.', n % 10, '\n')
        end
        close(io)
        run(path, IOBuffer())
    end
end

end
