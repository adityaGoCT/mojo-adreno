# Llama 3.x kernels of any size, for llama/model3.mojo. llama/kernels and kernels/prefill compile Llama 3.2 1B's shapes
# in (llama_vk.c shares them); these take the sizes as arguments, and the head dim HD and the query heads a KV head as
# parameters. The KV cache is position-major ([position][kvh HD]), as gemma4/kernels' attention reads it, and q is
# scaled by 1 / sqrt(HD) as it is rotated (those kernels' scores leave the scale out).
from std.collections import Array
from std.math import exp, sqrt
from std.memory import bitcast, stack_allocation
from max.gpu import barrier, block_idx, global_idx, thread_idx
from max.gpu.memory import AddressSpace
from max.gpu.primitives.warp import shuffle_xor
from max.gpu.compute.arch.mma_spirv import CoopMatrix, MATRIX_A, MATRIX_B, ACCUMULATOR

comptime F32 = UnsafePointer[Float32, MutAnyOrigin]
comptime F16 = UnsafePointer[Float16, MutAnyOrigin]
comptime U32 = UnsafePointer[UInt32, MutAnyOrigin]
comptime I32 = UnsafePointer[Int32, MutAnyOrigin]
comptime EPS = Float32(1e-5)
comptime T = 256  # rmsnorm's threads


def fill(b: U32, n: Int32, seed: UInt32, mask: UInt32, bits: UInt32):
    """b[i] = (a hash of i and seed) & mask | bits, for i < n: synthetic weights for timing (llama3's LLAMA_SYNTH)."""
    var i = global_idx.x
    if i < Int(n):
        var x = UInt32(i) * 2654435761 ^ seed
        x ^= x >> 16
        x *= 0x7FEB352D
        x ^= x >> 15
        x *= 0x846CA68B
        x ^= x >> 16
        b[i] = (x & mask) | bits


def embed(e: F16, x: F32, row: Int32, d: Int32):
    """x = row `row` of an fp16 embedding chunk (d wide)."""
    var i = global_idx.x
    if i < Int(d):
        x[i] = e[Int(row) * Int(d) + i].cast[DType.float32]()


def rmsnorm(x: F32, w: F16, y: F32, d: Int32):
    """y = x / sqrt(mean(x^2) + eps) w for row block_idx.x of x and y (rows of d), 256 threads a row; the sums in
    llama/kernels/rmsnorm.mojo's order."""
    var ss = stack_allocation[T, Float32, address_space=AddressSpace.SHARED]()
    var t = Int(thread_idx.x)
    var n = Int(d)
    var base = Int(block_idx.x) * n
    var acc = Float32(0)
    for i in range(t, n, T):
        var v = x[base + i]
        acc += v * v
    ss[t] = acc
    barrier()
    var s = T // 2
    while s > 0:
        if t < s:
            ss[t] = ss[t] + ss[t + s]
        barrier()
        s //= 2
    var scale = 1.0 / sqrt(ss[0] / Float32(n) + EPS)
    for i in range(t, n, T):
        y[base + i] = x[base + i] * scale * w[i].cast[DType.float32]()


def rmsnorm_pack(x: F32, w: F16, xa: U32, d: Int32):
    """rmsnorm's y for row block_idx.x, written as fp16 straight into lkh.pack_x's R tiles (xa as pairs of halves), the
    X of the projection that follows: no fp32 copy and no separate pack_x. 256 threads a row, 8 values a thread a
    step (d: a multiple of 16)."""
    var ss = stack_allocation[T, Float32, address_space=AddressSpace.SHARED]()
    var t = Int(thread_idx.x)
    var n = Int(d)
    var r = Int(block_idx.x)
    var base = r * n
    var acc = Float32(0)
    for i in range(t, n, T):
        var v = x[base + i]
        acc += v * v
    ss[t] = acc
    barrier()
    var s = T // 2
    while s > 0:
        if t < s:
            ss[t] = ss[t] + ss[t + s]
        barrier()
        s //= 2
    var scale = 1.0 / sqrt(ss[0] / Float32(n) + EPS)
    for c in range(8 * t, n, 8 * T):
        var y = x.load[width=8](base + c) * scale * w.load[width=8](c).cast[DType.float32]()
        var at = ((r // 64) * (n // 16) + c // 16) * 1024 + (r % 64) * 16 + c % 16
        xa.store(at // 2, bitcast[DType.uint32, 4](y.cast[DType.float16]()))


def norm_scale(x: F32, sc: F32, d: Int32):
    """sc[row] = 1 / sqrt(mean(x^2) + eps) for row block_idx.x (rmsnorm's sums, in its order); 256 threads a row."""
    var ss = stack_allocation[T, Float32, address_space=AddressSpace.SHARED]()
    var t = Int(thread_idx.x)
    var n = Int(d)
    var base = Int(block_idx.x) * n
    var acc = Float32(0)
    for i in range(t, n, T):
        var v = x[base + i]
        acc += v * v
    ss[t] = acc
    barrier()
    var s = T // 2
    while s > 0:
        if t < s:
            ss[t] = ss[t] + ss[t + s]
        barrier()
        s //= 2
    if t == 0:
        sc[Int(block_idx.x)] = 1.0 / sqrt(ss[0] / Float32(n) + EPS)


def norm_pack_t(x: F32, w: F16, sc: F32, xa: U32, d: Int32):
    """rmsnorm_pack, tiled: x sc[row] w for a 64 x 64 block (grid (d / 64, rows / 64), 256 threads), staged in shared
    memory and written as whole R tiles (lkh.pack_t's pattern)."""
    var sb = stack_allocation[2048, DType.uint32, address_space=AddressSpace.SHARED]()
    var t = Int(thread_idx.x)
    var n = Int(d)
    var cb = Int(block_idx.x)
    var rb = Int(block_idx.y)
    comptime for half in range(2):
        var r = t // 8 + 32 * half
        var c = (t % 8) * 8
        var y = x.load[width=8]((64 * rb + r) * n + 64 * cb + c) * sc[64 * rb + r] * w.load[width=8](
            64 * cb + c).cast[DType.float32]()
        var v = bitcast[DType.uint32, 4](y.cast[DType.float16]())
        comptime for e in range(4):
            sb[r * 32 + c // 2 + e] = v[e]
    barrier()
    var dst = xa + ((rb * (n // 16) + cb * 4) * 1024) // 2
    comptime for j in range(8):
        var q = t + 256 * j
        dst[q] = sb[(q % 512) // 8 * 32 + (q // 512) * 8 + q % 8]


def rope[HD: Int](qkv: F32, cos: F32, sin: F32, kc: F32, vc: F32, kh: F16, vh: F16, p0: Int32, h: Int32, kvh: Int32,
                  stride: Int32, scale: Float32):
    """RoPE for row block_idx.y of qkv (rows `stride` floats apart: h q heads | kvh k heads | kvh v heads of HD), at
    position p0 + row: q rotated in place and times `scale`; k rotated and, with v, stored at that position of the
    cache ([position][kvh HD]). A thread a rotated pair (grid: (h + kvh) HD / 2 threads by rows). The tables: [position]
    [HD / 2] (transformers' cos and sin, whose two halves are equal). K and V also go to the fp16 cache kh, vh (decode's
    attention reads that one: attn_split16)."""
    _rope[HD](qkv, cos, sin, kc, vc, kh, vh, Int(p0), h, kvh, stride, scale)


def rope_d[HD: Int](qkv: F32, cos: F32, sin: F32, kc: F32, vc: F32, kh: F16, vh: F16, pos: I32, h: Int32, kvh: Int32,
                    stride: Int32, scale: Float32):
    """rope for one row at the position in pos[0] (device memory: a recorded decode step's position)."""
    _rope[HD](qkv, cos, sin, kc, vc, kh, vh, Int(pos[0]), h, kvh, stride, scale)


def kv_half(kc: F32, vc: F32, kh: F16, vh: F16, total: Int32):
    """kh, vh = fp16 copies of the first `total` floats of the K and V caches (same [position][kvh HD] layout), four a
    thread (total: a multiple of 4). For a prompt whose K and V only went to kc, vc (the Adreno 850 path,
    Llama3.layer_k): decode's attention reads kh, vh (attn_split16), as rope and rope_pack write them on the other paths."""
    var i = global_idx.x * 4
    if i < Int(total):
        kh.store(i, kc.load[width=4](i).cast[DType.float16]())
        vh.store(i, vc.load[width=4](i).cast[DType.float16]())


@always_inline
def _rope[HD: Int](qkv: F32, cos: F32, sin: F32, kc: F32, vc: F32, kh: F16, vh: F16, p0: Int, h: Int32, kvh: Int32,
                   stride: Int32, scale: Float32):
    comptime HALF = HD // 2
    var t = global_idx.x
    var nh = Int(h)
    var nkv = Int(kvh)
    if t >= (nh + nkv) * HALF:
        return
    var row = Int(block_idx.y)
    var p = p0 + row
    var base = row * Int(stride)
    var isq = t < nh * HALF
    var e = t if isq else t - nh * HALF
    var hh = e // HALF
    var i = e % HALF
    var off = base + (0 if isq else nh * HD) + hh * HD + i
    var a = qkv[off]
    var b = qkv[off + HALF]
    var c = cos[p * HALF + i]
    var s = sin[p * HALF + i]
    var ra = a * c - b * s
    var rb = b * c + a * s
    if isq:
        qkv[off] = ra * scale
        qkv[off + HALF] = rb * scale
    else:
        var dst = p * nkv * HD + hh * HD + i
        kc[dst] = ra
        kc[dst + HALF] = rb
        var vo = base + (nh + nkv) * HD + hh * HD + i
        var va = qkv[vo]
        var vb = qkv[vo + HALF]
        vc[dst] = va
        vc[dst + HALF] = vb
        kh[dst] = ra.cast[DType.float16]()
        kh[dst + HALF] = rb.cast[DType.float16]()
        vh[dst] = va.cast[DType.float16]()
        vh[dst + HALF] = vb.cast[DType.float16]()


def rope_pack[HD: Int](qkv: F32, cos: F32, sin: F32, kc: F32, vc: F32, kh: F16, vh: F16, qp: F32, h: Int32,
                       kvh: Int32, stride: Int32, rows: Int32, scale: Float32, p0: Int32):
    """rope for the prompt (row at position p0 + row), also writing q (scaled) as p_scores_packed's fp32 A tiles,
    [head][rows / 64][HD / 8][64][8] (each 64 x 8 tile contiguous). K and V go into the cache, as rope's.
    (Writing k transposed too, for B tiles of contiguous keys, cost more in scattered 4-byte stores than it saved.)"""
    comptime HALF = HD // 2
    var t = global_idx.x
    var nh = Int(h)
    var nkv = Int(kvh)
    if t >= (nh + nkv) * HALF:
        return
    var row = Int(block_idx.y)
    var base = row * Int(stride)
    var isq = t < nh * HALF
    var e = t if isq else t - nh * HALF
    var hh = e // HALF
    var i = e % HALF
    var off = base + (0 if isq else nh * HD) + hh * HD + i
    var a = qkv[off]
    var b = qkv[off + HALF]
    var pos = Int(p0) + row
    var c = cos[pos * HALF + i]
    var s = sin[pos * HALF + i]
    var ra = a * c - b * s
    var rb = b * c + a * s
    var nr = Int(rows)
    if isq:
        ra *= scale
        rb *= scale
        qkv[off] = ra
        qkv[off + HALF] = rb
        var tile = (hh * (nr // 64) + row // 64) * (HD // 8)
        qp[((tile + i // 8) * 64 + row % 64) * 8 + i % 8] = ra
        qp[((tile + (i + HALF) // 8) * 64 + row % 64) * 8 + (i + HALF) % 8] = rb
    else:
        var dst = pos * nkv * HD + hh * HD + i
        kc[dst] = ra
        kc[dst + HALF] = rb
        var vo = base + (nh + nkv) * HD + hh * HD + i
        var va = qkv[vo]
        var vb = qkv[vo + HALF]
        vc[dst] = va
        vc[dst + HALF] = vb
        kh[dst] = ra.cast[DType.float16]()
        kh[dst + HALF] = rb.cast[DType.float16]()
        vh[dst] = va.cast[DType.float16]()
        vh[dst + HALF] = vb.cast[DType.float16]()


comptime CH = 64  # attn_split's positions a workgroup (its 64 lanes, one a position, in the softmax)
comptime NEG = Float32(-3.0e38)


def attn_split[HD: Int, NQ: Int](q: F32, kc: F32, vc: F32, po: F32, pml: F32, pos: Int32, kvh: Int32,
                                 capacity: Int32):
    """Decode attention split over positions (flash decoding), part 1: workgroup (c, g) takes KV head g's positions
    c CH .. c CH + CH - 1 (those <= pos) for its NQ query heads: their scores (q already scaled), softmax within the
    chunk, and P V. Writes each head's unnormalized output to po[(h capacity / CH + c) HD ..] and its (max, sum) to
    pml. K and V rows are read once, HD / 4 lanes a row (16-byte loads). Grid: (chunks, kvh)."""
    _attn_split[HD, NQ, DType.float32](q, kc, vc, po, pml, Int(pos), kvh, capacity)


def attn_split_d[HD: Int, NQ: Int](q: F32, kc: F32, vc: F32, po: F32, pml: F32, pos: I32, kvh: Int32,
                                   capacity: Int32):
    """attn_split at the position in pos[0]: the grid covers capacity / CH chunks; those past it do nothing."""
    _attn_split[HD, NQ, DType.float32](q, kc, vc, po, pml, Int(pos[0]), kvh, capacity)


def attn_split16[HD: Int, NQ: Int](q: F32, kh: F16, vh: F16, po: F32, pml: F32, pos: Int32, kvh: Int32,
                                   capacity: Int32):
    """attn_split over the fp16 cache (half the bytes; 8-byte loads)."""
    _attn_split[HD, NQ, DType.float16](q, kh, vh, po, pml, Int(pos), kvh, capacity)


def attn_split16_d[HD: Int, NQ: Int](q: F32, kh: F16, vh: F16, po: F32, pml: F32, pos: I32, kvh: Int32,
                                     capacity: Int32):
    _attn_split[HD, NQ, DType.float16](q, kh, vh, po, pml, Int(pos[0]), kvh, capacity)


@always_inline
def _attn_split[HD: Int, NQ: Int, KT: DType](q: F32, kc: UnsafePointer[Scalar[KT], MutAnyOrigin],
                                             vc: UnsafePointer[Scalar[KT], MutAnyOrigin], po: F32, pml: F32, pos: Int,
                                             kvh: Int32, capacity: Int32):
    comptime LP = HD // 4  # lanes a position
    comptime PP = 64 // LP  # positions a pass
    var c = Int(block_idx.x)
    var g = Int(block_idx.y)
    if c * CH > pos:
        return
    var sc = stack_allocation[NQ * CH, Float32, address_space=AddressSpace.SHARED]()
    var t = Int(thread_idx.x)
    var e = t % LP
    var grp = t // LP
    var nkv = Int(kvh)
    var row = nkv * HD
    var qs = Array[SIMD[DType.float32, 4], NQ](fill=SIMD[DType.float32, 4](0))
    comptime for j in range(NQ):
        qs[j] = q.load[width=4]((g * NQ + j) * HD + 4 * e)
    for i in range(CH // PP):
        var k = i * PP + grp
        var p = c * CH + k
        var kv = kc.load[width=4](min(p, pos) * row + g * HD + 4 * e).cast[DType.float32]()
        comptime for j in range(NQ):
            var d = (qs[j] * kv).reduce_add()
            comptime for st in range(5):
                comptime if (1 << st) < LP:
                    d += shuffle_xor(d, UInt32(1 << st))
            if e == 0:
                sc[j * CH + k] = d if p <= pos else NEG
    barrier()
    var ms = Array[Float32, NQ](fill=Float32(0))
    var ls = Array[Float32, NQ](fill=Float32(0))
    comptime for j in range(NQ):
        var v = sc[j * CH + t]
        var m = v
        comptime for st in range(6):
            m = max(m, shuffle_xor(m, UInt32(32 >> st)))
        var w = exp(v - m) if v > NEG else Float32(0)
        var l = w
        comptime for st in range(6):
            l += shuffle_xor(l, UInt32(32 >> st))
        sc[j * CH + t] = w
        ms[j] = m
        ls[j] = l
    barrier()
    var acc = Array[SIMD[DType.float32, 4], NQ](fill=SIMD[DType.float32, 4](0))
    for i in range(CH // PP):
        var k = i * PP + grp
        var p = c * CH + k
        var vv = vc.load[width=4](min(p, pos) * row + g * HD + 4 * e).cast[DType.float32]()
        comptime for j in range(NQ):
            acc[j] += sc[j * CH + k] * vv
    var slots = Int(capacity) // CH
    comptime for j in range(NQ):
        var a = acc[j]
        comptime for st in range(3):
            comptime if (LP << st) < 64:
                comptime for x in range(4):
                    a[x] += shuffle_xor(a[x], UInt32(LP << st))
        var h = g * NQ + j
        if grp == 0:
            po.store((h * slots + c) * HD + 4 * e, a)
        if t == 0:
            pml[(h * slots + c) * 2] = ms[j]
            pml[(h * slots + c) * 2 + 1] = ls[j]


def attn_merge[HD: Int](po: F32, pml: F32, y: F32, pos: Int32, capacity: Int32):
    """Decode attention part 2: head block_idx.x's output y[h HD ..] from attn_split's chunks (each rescaled to the
    largest max)."""
    _attn_merge[HD](po, pml, y, Int(pos), capacity)


def attn_merge_d[HD: Int](po: F32, pml: F32, y: F32, pos: I32, capacity: Int32):
    _attn_merge[HD](po, pml, y, Int(pos[0]), capacity)


@always_inline
def _attn_merge[HD: Int](po: F32, pml: F32, y: F32, pos: Int, capacity: Int32):
    comptime W = HD // 64  # dims a lane
    var h = Int(block_idx.x)
    var t = Int(thread_idx.x)
    var slots = Int(capacity) // CH
    var n = pos // CH + 1
    var base = h * slots
    var m = NEG
    for c in range(n):
        m = max(m, pml[(base + c) * 2])
    var l = Float32(0)
    var acc = SIMD[DType.float32, W](0)
    for c in range(n):
        var f = exp(pml[(base + c) * 2] - m)
        l += pml[(base + c) * 2 + 1] * f
        acc += po.load[width=W]((base + c) * HD + t * W) * f
    y.store(h * HD + t * W, acc / l)


def attn_scores[NQ: Int](q: F32, kc: F32, y: F32, pos: Int32, kvh: Int32, hd: Int32, capacity: Int32):
    """gemma4's g4k.attn_scores for any number of query heads a KV head (its SIMD accumulator is NQ wide, and a SIMD
    width must be a power of two: Llama 3.2 3B has 3): q . k (q already scaled) for cached positions 0 .. pos, a
    thread per KV head g and position t for its NQ query heads. Head h's scores at y[h capacity + t]."""
    _attn_scores[NQ](q, kc, y, Int(pos), kvh, hd, capacity)


def attn_scores_d[NQ: Int](q: F32, kc: F32, y: F32, pos: I32, kvh: Int32, hd: Int32, capacity: Int32):
    """attn_scores at the position in pos[0]: the grid covers kvh * capacity threads, and those past this step's
    span do nothing."""
    _attn_scores[NQ](q, kc, y, Int(pos[0]), kvh, hd, capacity)


@always_inline
def _attn_scores[NQ: Int](q: F32, kc: F32, y: F32, pos: Int, kvh: Int32, hd: Int32, capacity: Int32):
    comptime W = 1 if NQ == 1 else (2 if NQ == 2 else (4 if NQ <= 4 else 8))
    var i = global_idx.x
    var length = pos + 1
    var n = Int(hd)
    if i < Int(kvh) * length:
        var g = i // length
        var t = i % length
        var k = kc + (t * Int(kvh) * n + g * n)
        var qg = q + g * NQ * n
        var acc = SIMD[DType.float32, W](0)
        for d in range(0, n, 4):
            var kv = k.load[width=4](d)
            comptime for j in range(NQ):
                acc[j] += (qg.load[width=4](j * n + d) * kv).reduce_add()
        comptime for j in range(NQ):
            y[(NQ * g + j) * Int(capacity) + t] = acc[j]


def p_add(x: F32, y: F32, total: Int32):
    """x += y for the first `total` values (the residual stream)."""
    var i = global_idx.x
    if i < Int(total):
        x[i] = x[i] + y[i]


# ---- the prompt's attention on the matrix units, Llama's case (no window, positions from 0) -------------------------
# gemma4's p_scores_mma / p_softmax / p_values_mma with three changes. The scores are [head][row][key] (rows `capacity`
# apart, where gemma4's are [row][head][key], heads x capacity apart), so P V reads its A tiles 2 KB apart instead of
# 48 KB. A score workgroup computes one 64 x 64 tile (grid: row blocks x heads x key blocks, the blocks above the
# diagonal exiting at once), not a row block's every key block in turn: 8x the workgroups. And q comes as contiguous
# 64 x 8 A tiles, which rope_pack writes as it rotates it.


def p_scores_packed[HD: Int](qp: F32, kc: F32, y: F32, nq: Int32, kvh: Int32, rows: Int32, capacity: Int32,
                             p0: Int32):
    """p_scores with q from rope_pack (A tiles contiguous, 64 x 8 fp32) and K column-major from the position-major
    cache, the rows at positions p0 .. (p0 a multiple of 64). Grid: row blocks x heads x key blocks (to the last row's
    position)."""
    var i = Int(block_idx.x)
    var j = Int(block_idx.z)
    if j > Int(p0) // 64 + i:
        return
    var h = Int(block_idx.y)
    var nr = Int(rows)
    var g = h // Int(nq)
    var row = Int(kvh) * HD
    var qa = qp + (h * (nr // 64) + i) * (HD // 8) * 512
    var acc = CoopMatrix[DType.float32, 64, 64, ACCUMULATOR].zero()
    comptime for d in range(0, HD, 8):
        var at = CoopMatrix[DType.float32, 64, 8, MATRIX_A].load(qa.unsafe_offset((d // 8) * 512), 8)
        var bt = CoopMatrix[DType.float32, 8, 64, MATRIX_B].load[row_major=False](
            kc.unsafe_offset(64 * j * row + g * HD + d), row)
        acc = at.multiply_add(bt, acc)
    var cap = Int(capacity)
    acc.store(y.unsafe_offset((h * nr + 64 * i) * cap + 64 * j), cap)


def p_softmax(scores: F32, count: Int32, rows: Int32, capacity: Int32, p0: Int32):
    """Head block_idx.x's scores of row block_idx.y (p_scores' layout), in place, to probabilities over keys 0 .. p0 +
    row, and zeros for the rest of its block's keys. Padding rows (row >= count) get zeros only."""
    var sp = stack_allocation[64, Float32, address_space=AddressSpace.SHARED]()
    var lane = Int(thread_idx.x)
    var r = Int(block_idx.y)
    var s = scores + (Int(block_idx.x) * Int(rows) + r) * Int(capacity)
    var last = Int(p0) + r if r < Int(count) else -1  # no keys for a padding row
    var highest: Float32 = -3.402823e38
    for t0 in range(0, last + 1, 64):
        if t0 + lane <= last:
            highest = max(highest, s[t0 + lane])
    sp[lane] = highest
    barrier()
    comptime for stage in range(6):
        if lane < 32 >> stage:
            sp[lane] = max(sp[lane], sp[lane + (32 >> stage)])
        barrier()
    highest = sp[0]
    barrier()
    var total: Float32 = 0
    for t0 in range(0, last + 1, 64):  # each lane rereads only what it wrote
        if t0 + lane <= last:
            var e = exp(s[t0 + lane] - highest)
            s[t0 + lane] = e
            total += e
    sp[lane] = total
    barrier()
    comptime for stage in range(6):
        if lane < 32 >> stage:
            sp[lane] += sp[lane + (32 >> stage)]
        barrier()
    var inv = 1 / sp[0] if last >= 0 else Float32(0)
    for t0 in range(0, Int(p0) + (r // 64) * 64 + 64, 64):
        var t = t0 + lane
        s[t] = s[t] * inv if t <= last else 0


def p_values[HD: Int](pr: F32, vc: F32, y: F32, nq: Int32, kvh: Int32, heads: Int32, rows: Int32, capacity: Int32,
                      p0: Int32):
    """Attention output for rows 64 block_idx.x .. and columns 64 (block_idx.y % (HD / 64)) of head block_idx.y /
    (HD / 64): P V over the keys up to the block's last row, P from p_softmax (rows `capacity` apart), V straight from
    the cache; fp32 cooperative products. y: rows of heads HD."""
    comptime C = HD // 64
    var h = Int(block_idx.y) // C
    var c = Int(block_idx.y) % C
    var i0 = Int(block_idx.x) * 64
    var cap = Int(capacity)
    var row = Int(kvh) * HD
    var g = h // Int(nq)
    var pbase = pr + (h * Int(rows) + i0) * cap
    var acc = CoopMatrix[DType.float32, 64, 64, ACCUMULATOR].zero()
    for t0 in range(0, Int(p0) + i0 + 64, 8):  # the 840's fp32 product: 64 x 64 x 8
        var a = CoopMatrix[DType.float32, 64, 8, MATRIX_A].load(pbase.unsafe_offset(t0), cap)
        var b = CoopMatrix[DType.float32, 8, 64, MATRIX_B].load(vc.unsafe_offset(t0 * row + g * HD + c * 64), row)
        acc = a.multiply_add(b, acc)
    var oy = Int(heads) * HD
    acc.store(y.unsafe_offset(i0 * oy + h * HD + c * 64), oy)


# ---- the prompt's attention with the operands in the 840's fast layouts -------------------------------------------
# The 840's cooperative products run fastest with A as contiguous 64 x 8 tiles and B with its rows (N) contiguous. For
# one Qwen3-4B layer over a 4,096-token prompt (32 heads of 128): Q K^T from rope_pack's packed q and K transposed (kt,
# [kv head][HD][capacity], keys contiguous) takes 34 ms where p_scores_packed (K column-major from the position-major
# cache) takes 108; P V with P as packed A tiles 30-38 where p_values (P rows `capacity` apart) takes 107. The scores go
# key-major, so that p_softmax_t (a lane a row) reads and writes contiguously: 55 ms where p_softmax takes 66 (and 105
# writing packed tiles a row a workgroup). The three: 119 ms against 274, the same output within 2e-6.
# A flash kernel (scores on chip) loses here: the driver keeps one accumulator alive at a time (it runs out of registers
# for an O accumulator held across the S products, even 64 x 16 with 64 x 16), so O has to pass through shared memory
# every key block, and that costs more than the score matrix's trip through memory (vla/kernels/vattn.mojo's form,
# 476 ms). Nor does it pay to have the scores kernel also emit each 64-key tile's row max and sum, so that the softmax
# reads the scores once: the softmax drops to 37 ms, but the tile's trip through shared memory for the stats (the
# driver will not store one accumulator twice) adds as much to the scores kernel (30 -> 41-52 ms).


def p_scores_t[HD: Int](qp: F32, kt: F32, y: F32, nq: Int32, kvh: Int32, rows: Int32, capacity: Int32, p0: Int32):
    """Q K^T with q from rope_pack (packed A tiles) and K from kt ([kv head][HD][capacity], keys contiguous). The scores
    go key-major for p_softmax_t: [head][rows / 64][capacity][64], the 64 rows of a key contiguous. Grid: row blocks x
    heads x key blocks (to the last row's position), block 64."""
    var i = Int(block_idx.x)
    var j = Int(block_idx.z)
    if j > Int(p0) // 64 + i:
        return
    var h = Int(block_idx.y)
    var nr = Int(rows)
    var g = h // Int(nq)
    var cap = Int(capacity)
    var qa = qp + (h * (nr // 64) + i) * (HD // 8) * 512
    var kb = kt + g * HD * cap + 64 * j
    var acc = CoopMatrix[DType.float32, 64, 64, ACCUMULATOR].zero()
    comptime for d in range(0, HD, 8):
        var at = CoopMatrix[DType.float32, 64, 8, MATRIX_A].load(qa.unsafe_offset((d // 8) * 512), 8)
        var bt = CoopMatrix[DType.float32, 8, 64, MATRIX_B].load(kb.unsafe_offset(d * cap), cap)
        acc = at.multiply_add(bt, acc)
    acc.store[row_major=False](y.unsafe_offset(((h * (nr // 64) + i) * cap + 64 * j) * 64), 64)


def p_softmax_t(st: F32, pk: F32, count: Int32, rows: Int32, capacity: Int32, p0: Int32):
    """The softmax of p_scores_t's rows, lane r taking row 64 block_idx.x + r of head block_idx.y: a pass for the
    maximum and the sum (online), then P = exp(s - max) / sum as packed A tiles for p_values_pk, [head][rows / 64]
    [capacity / 8][64][8]. Keys past the row (to its block's end) and padding rows (row >= count) get zeros. Every
    read and write is contiguous across the lanes."""
    var r = Int(thread_idx.x)
    var i = Int(block_idx.x)
    var h = Int(block_idx.y)
    var cap = Int(capacity)
    var blk = (h * (Int(rows) // 64) + i) * cap
    var s = st + blk * 64 + r
    var out = pk + blk * 64 + r * 8
    var row = 64 * i + r
    var last = Int(p0) + row if row < Int(count) else -1
    var end = Int(p0) + 64 * i + 64
    var m = Float32(-3.0e38)
    var l = Float32(0)
    for k0 in range(0, end, 8):
        var x = SIMD[DType.float32, 8]()
        comptime for e in range(8):
            x[e] = s[(k0 + e) * 64]
        comptime for e in range(8):
            if k0 + e > last:
                x[e] = Float32(-3.0e38)
        var mn = max(m, x.reduce_max())
        l = l * exp(m - mn) + exp(x - mn).reduce_add()
        m = mn
    var inv = 1 / l if last >= 0 else Float32(0)
    for k0 in range(0, end, 8):
        var p = SIMD[DType.float32, 8]()
        comptime for e in range(8):
            var x = s[(k0 + e) * 64]
            p[e] = exp(x - m) * inv if k0 + e <= last else Float32(0)
        out.unsafe_offset(k0 * 64).store(p)


def p_values_pk[HD: Int](pk: F32, vc: F32, y: F32, nq: Int32, kvh: Int32, heads: Int32, rows: Int32, capacity: Int32,
                         p0: Int32):
    """p_values with P from p_softmax_t (packed A tiles); V straight from the position-major cache (B rows
    contiguous). Grid: (rows / 64, heads x HD / 64), block 64."""
    comptime C = HD // 64
    var h = Int(block_idx.y) // C
    var c = Int(block_idx.y) % C
    var i0 = Int(block_idx.x) * 64
    var cap = Int(capacity)
    var row = Int(kvh) * HD
    var g = h // Int(nq)
    var pa = pk + (h * (Int(rows) // 64) + i0 // 64) * (cap // 8) * 512
    var acc = CoopMatrix[DType.float32, 64, 64, ACCUMULATOR].zero()
    for t0 in range(0, Int(p0) + i0 + 64, 8):
        var a = CoopMatrix[DType.float32, 64, 8, MATRIX_A].load(pa.unsafe_offset((t0 // 8) * 512), 8)
        var b = CoopMatrix[DType.float32, 8, 64, MATRIX_B].load(vc.unsafe_offset(t0 * row + g * HD + c * 64), row)
        acc = a.multiply_add(b, acc)
    var oy = Int(heads) * HD
    acc.store(y.unsafe_offset(i0 * oy + h * HD + c * 64), oy)


def k_transpose(kc: F32, kt: F32, p_from: Int32, p_to: Int32, width: Int32, capacity: Int32):
    """kt[c][p] = kc[p][c] for positions p_from .. p_to - 1 (width values a position: kv heads x HD), for p_scores_t.
    Consecutive threads take consecutive positions of a column: the writes are contiguous."""
    var e = global_idx.x
    var n = Int(p_to) - Int(p_from)
    if e >= n * Int(width):
        return
    var c = e // n
    var p = Int(p_from) + e % n
    kt[c * Int(capacity) + p] = kc[p * Int(width) + c]
