# Gemma 4's prompt in one piece on the Adreno 850's matrix units (model.mojo's prefill_w): every product with its
# epilogue fused, as llama/model3.mojo's layer_k does for Llama. Gemma norms each sub-layer's output before its residual
# add, q, k and v per head, and scales attention by 1, so the epilogues differ from Llama's:
#   ple_w        the per-layer inputs: ple_proj's product, its norm a layer at a time, the token's embedding row added
#   qkv_w        q|k|v: its product, the norms over each head, RoPE, the attention's tiles and decode's fp16 cache
#   fa_w         flash attention in one pass for heads of 256 (sliding window) and 512 (all positions)
#   lkh.gemm_k   o, down and the per-layer projection: fp16 rows
#   lkh.gemm_k_swiglu[GELU]  gate|up with the gated GELU, writing down's packed X
#   pleg_w       the per-layer gate: its product, GELU times the per-layer input, packed
#   norm_add_w   a sub-layer's output norm, the residual add, the layer scalar, and the next product's packed X
#
# All products take lkh's R tiles (X) and repack_q4's int4 panels (W). M: the prompt's rows padded to 128. A workgroup
# that norms a head holds the whole head: HD / 64 subgroups side by side, a 64 x 64 tile each; every lane keeps its row
# of the tile in registers between the sum of squares and the epilogue, so a tile passes through shared memory once.
#
# Layouts (halves): Q [H][M/64][HD/16][64][16], K the same by KV head (both with each head's dims in the order 0, HD/2,
# 1, HD/2 + 1, ..: RoPE's pairs side by side), V^T [KVH][HD/64][M/16][64][16] (row = dim, k = position), O lkh's R tiles
# of the [M, H HD] attention output, per-layer inputs [layer][M/64][16][64][16].
from std.collections import Array
from std.math import exp, rsqrt
from std.memory import bitcast, stack_allocation
from max.gpu import barrier, block_idx, global_idx, thread_idx
from max.gpu.memory import AddressSpace
from max.gpu.compute.arch.mma_spirv import CoopMatrix, MATRIX_A, MATRIX_B, ACCUMULATOR
from max.gpu.primitives.warp import sum as warp_sum

import lkh
from g4k import gelu_tanh, EPS, PL
from lkh import LDS, SH16, r_tile

comptime F32 = UnsafePointer[Float32, MutAnyOrigin]
comptime F16 = UnsafePointer[Float16, MutAnyOrigin]
comptime U32 = UnsafePointer[UInt32, MutAnyOrigin]
comptime I32 = UnsafePointer[Int32, MutAnyOrigin]
comptime SH32 = UnsafePointer[Float32, MutUntrackedOrigin, address_space=AddressSpace.SHARED]
comptime Tile = CoopMatrix[DType.float16, 64, 64, ACCUMULATOR]
comptime Row = Array[SIMD[DType.float16, 16], 4]  # a lane's row of its subgroup's tile
comptime STAGE = 2 * 64 * LDS  # two staged tiles


@always_inline
def _put(dst: U32, at: Int, v: SIMD[DType.float16, 16]):
    """16 halves to dst (words) at half `at`: 32-bit stores (lkh.pack_x says why)."""
    var w = bitcast[DType.uint32, 8](v)
    comptime for e in range(8):
        dst[at // 2 + e] = w[e]


@always_inline
def _rows[SGS: Int](c0: Tile, sb: SH16, sg: Int, l: Int) -> Row:
    """Each lane's row of its subgroup's tile, through shared memory two subgroups at a time."""
    var row = Row(fill=0)
    comptime for rd in range((SGS + 1) // 2):
        if sg // 2 == rd:
            c0.store(sb.unsafe_offset((sg % 2) * 64 * LDS), LDS)
        barrier()
        if sg // 2 == rd:
            comptime for j in range(4):
                row[j] = sb.load[width=16]((sg % 2) * 64 * LDS + l * LDS + 16 * j)
        barrier()
    return row^


@always_inline
def _rms_inv[WN: Int](row: Row, red: SH32, t: Int, mul: Float32) -> Float32:
    """1 / rms of (mul times) the row that the WN subgroups of this subgroup row hold."""
    var ss = Float32(0)
    comptime for j in range(4):
        var v = row[j].cast[DType.float32]() * mul
        ss += (v * v).reduce_add()
    red[t] = ss
    barrier()
    var first = (t // (64 * WN)) * (64 * WN) + t % 64
    var tot = Float32(0)
    comptime for s in range(WN):
        tot += red[first + 64 * s]
    barrier()
    return rsqrt(tot / Float32(64 * WN) + EPS)


@always_inline
def _sum64(v: Float32, red: SH32, t: Int) -> Float32:
    """The sum of v over the thread's 64 (its row of a norm), through shared memory. Not warp_sum: with it norm_add_w
    after o (SCALE False, NEXT True) gave a wrong row now and then on driver E17.52.10.04 (a launch in three, one row of
    4,096); this and a tree of shuffles give the same sums every time, in the same time."""
    red[t] = v
    barrier()
    var a = SIMD[DType.float32, 4](0)
    comptime for i in range(16):
        a += red.load[width=4]((t // 64) * 64 + 4 * i)
    barrier()
    return a.reduce_add()


@always_inline
def _bf16(w: UInt32) -> SIMD[DType.float32, 2]:
    return bitcast[DType.float32, 2](SIMD[DType.uint32, 2](w << 16, w & 0xFFFF0000))


def embed_w(e: U32, at: I32, x: F32, xa: U32, d: Int32, count: Int32, total: Int32, scale: Float32):
    """The prompt's scaled token embeddings: position r's bf16 row e[at[r]] (two values a word) times `scale` to the
    residual stream x (fp32) and to X (fp16 R tiles) for ple_w; rows count .. are zero. 8 values a thread; total =
    rows d / 8."""
    var i = global_idx.x
    if i >= Int(total):
        return
    var n = Int(d)
    var r = i // (n // 8)
    var c = (i % (n // 8)) * 8
    var v = SIMD[DType.float32, 8](0)
    if r < Int(count):
        var w = e.load[width=4]((Int(at[r]) * n + c) // 2)
        comptime for j in range(4):
            var p = _bf16(w[j])
            v[2 * j] = p[0]
            v[2 * j + 1] = p[1]
        v *= scale
    x.store(r * n + c, v)
    xa.store(r_tile(r, c, n) // 2, bitcast[DType.uint32, 4](v.cast[DType.float16]()))


def ple_w[WM: Int](xa: F16, wq: U32, ws: F16, raw: U32, at: I32, w: F32, ple: U32, k: Int32, rows: Int32,
                   count: Int32, layers: Int32, dscale: Float32):
    """The per-layer inputs of layer block_idx.x (g4k.p_ple_prep): (norm(X W^T dscale) w + 16 raw) / sqrt 2, raw the
    token's bf16 embedding row raw[at[position]] [layers][256]. Grid (layers, rows / (64 WM)), 256 WM threads."""
    var sb = stack_allocation[STAGE, DType.float16, address_space=AddressSpace.SHARED]()
    var red = stack_allocation[256 * WM, DType.float32, address_space=AddressSpace.SHARED]()
    var t = Int(thread_idx.x)
    var sg = t // 64
    var l = t % 64
    var ly = Int(block_idx.x)
    var row0 = Int(block_idx.y) * 64 * WM + (sg // 4) * 64
    var sc = (sg % 4) * 64
    var c0 = lkh.k_loop[WM, 4, 32, 1, True, 64, lkh.Q4, 40, REG=True, PANEL=True](sb, xa, wq, ws, Int(k), row0, ly * PL,
                                                                                 sc, t)
    var row = _rows[4 * WM](c0, sb, sg, l)
    var r = _rms_inv[4](row, red, t, dscale) * dscale
    var pos = row0 + l
    var src = (Int(at[pos]) * Int(layers) * PL + ly * PL + sc) // 2 if pos < Int(count) else 0
    var base = ly * Int(rows) * PL
    comptime for j in range(4):
        var e = SIMD[DType.float32, 16](0)
        if pos < Int(count):
            var h = raw.load[width=8](src + 8 * j)
            comptime for i in range(8):
                var p = _bf16(h[i])
                e[2 * i] = p[0]
                e[2 * i + 1] = p[1]
        var v = (row[j].cast[DType.float32]() * r * w.load[width=16](sc + 16 * j) + e * 16) * Float32(
            0.7071067811865476)
        _put(ple, base + r_tile(pos, sc + 16 * j, PL), v.cast[DType.float16]())


def norm_w(x: F32, w: F32, xa: U32, d: Int32):
    """xa = the packed fp16 X of rmsnorm(x) w for row 4 block_idx.x + subgroup (d a multiple of 512); 256 threads."""
    var red = stack_allocation[256, DType.float32, address_space=AddressSpace.SHARED]()
    var t = Int(thread_idx.x)
    var l = t % 64
    var n = Int(d)
    var r = Int(block_idx.x) * 4 + t // 64
    var ss = Float32(0)
    for c in range(8 * l, n, 512):
        var v = x.load[width=8](r * n + c)
        ss += (v * v).reduce_add()
    var q = rsqrt(_sum64(ss, red, t) / Float32(n) + EPS)
    for c in range(8 * l, n, 512):
        var v = x.load[width=8](r * n + c) * q * w.load[width=8](c)
        xa.store(r_tile(r, c, n) // 2, bitcast[DType.uint32, 4](v.cast[DType.float16]()))


def norm_add_w[GR: Int, SCALE: Bool, NEXT: Bool](x: F32, y: F16, w: F32, scale: F32, wn: F32, xa: U32, d: Int32):
    """g4k.p_norm_add on fp16 rows y: x = (x + rmsnorm(y) w) [scale[0]], and the next product's packed X: rmsnorm(x) wn
    (NEXT) or x itself. d = 512 GR; each lane keeps its GR runs of 8 values in registers. Four rows a workgroup, a
    subgroup each (their runs in a tile are adjacent). Grid rows / 4, 256 threads."""
    var red = stack_allocation[256, DType.float32, address_space=AddressSpace.SHARED]()
    var t = Int(thread_idx.x)
    var l = t % 64
    var n = Int(d)
    var r = Int(block_idx.x) * 4 + t // 64
    var v = Array[SIMD[DType.float32, 8], GR](fill=0)
    var ss = Float32(0)
    comptime for g in range(GR):
        var u = y.load[width=8](r * n + 512 * g + 8 * l).cast[DType.float32]()
        v[g] = u
        ss += (u * u).reduce_add()
    var q = rsqrt(_sum64(ss, red, t) / Float32(n) + EPS)
    var sc = Float32(1)
    comptime if SCALE:
        sc = scale[0]
    var s2 = Float32(0)
    comptime for g in range(GR):
        var c = 512 * g + 8 * l
        var u = (x.load[width=8](r * n + c) + v[g] * q * w.load[width=8](c)) * sc
        x.store(r * n + c, u)
        v[g] = u
        s2 += (u * u).reduce_add()
    var q2 = Float32(1)
    comptime if NEXT:
        q2 = rsqrt(_sum64(s2, red, t) / Float32(n) + EPS)
    comptime for g in range(GR):
        var c = 512 * g + 8 * l
        var u = v[g]
        comptime if NEXT:
            u = u * q2 * wn.load[width=8](c)
        xa.store(r_tile(r, c, n) // 2, bitcast[DType.uint32, 4](u.cast[DType.float16]()))


def qkv_w[WM: Int, HD: Int](
    xa: F16, wq: U32, ws: F16, qt: U32, kt: U32, vt: U32, kc: U32, vc: U32, qn: F32, kn: F32, table: F32, h: Int32,
    kvh: Int32, k: Int32, rows: Int32
):
    """g4k.p_qk_norm_rope fused into the q|k|v product: head block_idx.x (q heads, then k, then v) for 64 WM rows. q
    and k (W's rows permuted, repack_q4's perm: a tile holds whole rotation pairs) normed over the head, times qn / kn,
    rotated by table (cos | sin) into Q and K tiles; v normed into V^T tiles; k and v also into decode's fp16 caches kc
    and vc ([position][KVH HD], in the true order). Grid (h + 2 kvh, rows / (64 WM)), WM HD threads."""
    comptime WN = HD // 64
    comptime HALF = HD // 2
    var sb = stack_allocation[STAGE, DType.float16, address_space=AddressSpace.SHARED]()
    var red = stack_allocation[64 * WM * WN, DType.float32, address_space=AddressSpace.SHARED]()
    var t = Int(thread_idx.x)
    var sg = t // 64
    var l = t % 64
    var hh = Int(block_idx.x)
    var row0 = Int(block_idx.y) * 64 * WM + (sg // WN) * 64
    var wc = sg % WN
    var c0 = lkh.k_loop[WM, WN, 32, 1, True, 64, lkh.Q4, 40, REG=True, PANEL=True](sb, xa, wq, ws, Int(k), row0, hh * HD,
                                                                                  wc * 64, t)
    var row = _rows[WM * WN](c0, sb, sg, l)
    var r = _rms_inv[WN](row, red, t, 1)
    var nh = Int(h)
    var nkv = Int(kvh)
    var M = Int(rows)
    var pos = row0 + l
    if hh >= nh + nkv:  # v
        var g = hh - nh - nkv
        var at = (pos * nkv + g) * HD + 64 * wc
        var st = (sg % 2) * 64 * LDS
        comptime for j in range(4):
            row[j] = (row[j].cast[DType.float32]() * r).cast[DType.float16]()
            _put(vc, at + 16 * j, row[j])
        var base = g * HD * M
        comptime for rd in range((WM * WN + 1) // 2):
            if sg // 2 == rd:
                comptime for j in range(4):
                    sb.store(st + l * LDS + 16 * j, row[j])
            barrier()
            if sg // 2 == rd:  # lane l now takes dim l's 64 positions
                comptime for j in range(4):
                    var v = SIMD[DType.float16, 16](0)
                    comptime for i in range(16):
                        v[i] = sb[st + (16 * j + i) * LDS + l]
                    _put(vt, base + r_tile(64 * wc + l, row0 + 16 * j, M), v)
            barrier()
    else:
        var isq = hh < nh
        var g = hh if isq else hh - nh
        var base = g * M * HD
        comptime for j in range(4):
            var i = 32 * wc + 8 * j  # the pairs' true dims i .. i + 7 (and + HALF)
            var ab = (row[j].cast[DType.float32]() * r).deinterleave()
            var a: SIMD[DType.float32, 8]
            var b: SIMD[DType.float32, 8]
            if isq:
                a = ab[0] * qn.load[width=8](i)
                b = ab[1] * qn.load[width=8](i + HALF)
            else:
                a = ab[0] * kn.load[width=8](i)
                b = ab[1] * kn.load[width=8](i + HALF)
            var c = table.load[width=8](pos * HD + i)
            var s = table.load[width=8](pos * HD + HALF + i)
            var ra = (a * c - b * s).cast[DType.float16]()
            var rb = (b * c + a * s).cast[DType.float16]()
            var at = base + r_tile(pos, 64 * wc + 16 * j, HD)
            if isq:
                _put(qt, at, ra.interleave(rb))
            else:
                _put(kt, at, ra.interleave(rb))
                var dst = ((pos * nkv + g) * HD + i) // 2
                var wa = bitcast[DType.uint32, 4](ra)
                var wb = bitcast[DType.uint32, 4](rb)
                comptime for e in range(4):
                    kc[dst + e] = wa[e]
                    kc[dst + HALF // 2 + e] = wb[e]


def pleg_w[WM: Int, WN: Int](xa: F16, wq: U32, ws: F16, ple: F16, xo: U32, layer: Int32, k: Int32, rows: Int32):
    """The per-layer gate (g4k.p_ple_gate_mul): gelu(X W^T) times the layer's per-layer inputs, both and the output in R
    tiles of 256 columns. Grid (4 / WN, rows / (64 WM)), 64 WM WN threads."""
    var sb = stack_allocation[STAGE, DType.float16, address_space=AddressSpace.SHARED]()
    var t = Int(thread_idx.x)
    var sg = t // 64
    var row0 = Int(block_idx.y) * 64 * WM + (sg // WN) * 64
    var colw = Int(block_idx.x) * 64 * WN
    var sc = (sg % WN) * 64
    var c0 = lkh.k_loop[WM, WN, 32, 1, True, 64, lkh.Q4, 40, REG=True, PANEL=True](sb, xa, wq, ws, Int(k), row0, colw,
                                                                                  sc, t)
    var row = _rows[WM * WN](c0, sb, sg, t % 64)
    var base = Int(layer) * Int(rows) * PL
    comptime for j in range(4):
        var at = r_tile(row0 + t % 64, colw + sc + 16 * j, PL)
        var v = lkh.gelu16[16](row[j].cast[DType.float32]()) * ple.load[width=16](base + at).cast[DType.float32]()
        _put(xo, at, v.cast[DType.float16]())


@always_inline
def _iota16[at: Int]() -> SIMD[DType.int32, 16]:
    var v = SIMD[DType.int32, 16](0)
    comptime for i in range(16):
        v[i] = Int32(at + i)
    return v


comptime BIAS = Float32(4)  # l85.fa1's: how far a row's reference starts above its running maximum


def fa_w[HD: Int](qt: F16, kt: F16, vt: F16, o: U32, m_rows: Int32, nq: Int32, window: Int32, heads: Int32):
    """l85.fa1 for heads of 256 or 512: query rows 64 (M / 64 - 1 - block_idx.y) .. (the longest rows first) of 256 of a
    head's output dims (block_idx.x: a head's halves next to each other for HD 512; heads that share K and V run side by
    side, so its tiles come from the cache), over the keys of the last `window`
    positions (0: all). Four subgroups: each holds the output's 64 x 64 tile for its 64 dims, and in each pass takes one
    of four key blocks: its scores (scale 1), the softmax against a per-row reference that moves only when a later
    maximum passes it, P in shared memory two key blocks at a time, and every subgroup adds P V for its dims. HD 512
    computes its scores twice: the 850 holds eight 64 x 64 matrices a workgroup (a tile and a score tile for each of
    four subgroups); sixteen hang it. Grid (heads HD / 256, M / 64), 256 threads."""
    comptime C = 4
    comptime KS = HD // 16
    var M = Int(m_rows)
    var W = Int(window)
    var z = Int(block_idx.x) // (HD // 256)
    var g = z // Int(nq)
    var t = Int(thread_idx.x)
    var sg = t // 64
    var ds = (Int(block_idx.x) % (HD // 256)) * 4 + sg  # the 64-dim slice of the output this subgroup holds
    var l = t % 64
    var qb = M // 64 - 1 - Int(block_idx.y)
    var kb0 = max(0, 64 * qb - W + 1) // 64 if W > 0 else 0
    var qa = qt + (z * M + qb * 64) * HD
    var kbase = kt + g * M * HD
    var vbase = vt + g * HD * M + ds * (M // 16) * 1024
    var sh = stack_allocation[STAGE, DType.float16, address_space=AddressSpace.SHARED]()
    var stat = stack_allocation[2 * 64 * C, DType.float32, address_space=AddressSpace.SHARED]()
    var sb = (sg % 2) * 64 * LDS
    var sr = sb + l * LDS
    var r: Float32 = 0
    var lsum: Float32 = 0
    var acc = Tile.zero()
    var done = Row(fill=0)
    for it in range((qb - kb0) // C + 1):
        var kb = kb0 + it * C + sg
        var valid = kb <= qb
        var kq = min(kb, qb)
        var s = Tile.zero()
        # Four tile products at a time, in step for HD 256: with all KS unrolled the subgroups' loads of Q and K push each
        # other out of the cache (4,096 rows: 5.6 ms for HD 256 and 55.6 for 512; this, 3.3 and 18.7).
        for k0 in range(0, KS, 4):
            comptime for kk in range(4):
                var a = CoopMatrix[DType.float16, 64, 16, MATRIX_A].load(qa + (k0 + kk) * 1024, 16)
                var b = CoopMatrix[DType.float16, 16, 64, MATRIX_B].load[row_major=False](
                    kbase + (kq * KS + k0 + kk) * 1024, 16)
                s = a.multiply_add(b, s)
            comptime if HD == 256:
                barrier()
        var row = _rows[C](s, sh, sg, l)
        # this row's keys of the block: up to its own position, from its window's start
        var hi = l if kb == qb else 63
        var lo = 64 * (qb - kb) + l - W + 1 if W > 0 else 0
        if not valid:
            hi = -1
        var bm: Float32 = -1e30
        comptime for j in range(4):  # keys outside [lo, hi] score -65504: their exp is 0
            var c = _iota16[16 * j]()
            row[j] = (c.le(Int32(hi)) & c.ge(Int32(lo))).select(row[j], SIMD[DType.float16, 16](-65504))
            bm = max(bm, row[j].reduce_max().cast[DType.float32]())
        stat[2 * t] = bm
        stat[2 * t + 1] = lsum
        barrier()
        var mn: Float32 = -1e30
        var tot: Float32 = 0
        comptime for e in range(C):
            mn = max(mn, stat[2 * (64 * e + l)])
            tot += stat[2 * (64 * e + l) + 1]
        barrier()
        var full = tot > 2048
        if it == 0:
            r = mn + BIAS
        var over = mn > r or full
        if warp_sum(Int32(1) if over else Int32(0)) != 0:  # the same for every subgroup: they hold the same rows
            var rn = r
            if over:
                rn = max(mn, r if full else mn) + BIAS
            var f = exp(r - rn)
            var ar = _rows[C](acc, sh, sg, l)  # the sums so far move to registers, rescaled; the matrix restarts
            comptime for j in range(4):
                done[j] = ((done[j].cast[DType.float32]() + ar[j].cast[DType.float32]()) * f).cast[DType.float16]()
            acc = Tile.zero()
            lsum *= f
            r = rn
        var p = Row(fill=0)
        comptime for j in range(4):
            var e = exp(row[j].cast[DType.float32]() - r)
            lsum += e.reduce_add()
            p[j] = e.cast[DType.float16]()
        comptime for rd in range(C // 2):  # two key blocks' P at a time
            if sg // 2 == rd:
                comptime for j in range(4):
                    sh.store(sr + 16 * j, p[j])
            barrier()
            comptime for tt in range(2):
                var kv = min(kb0 + it * C + 2 * rd + tt, qb)  # past the diagonal that P tile is all zero
                comptime for kc in range(4):
                    var pa = CoopMatrix[DType.float16, 64, 16, MATRIX_A].load(
                        sh.unsafe_offset(tt * 64 * LDS + kc * 16), LDS)
                    var vb = CoopMatrix[DType.float16, 16, 64, MATRIX_B].load[row_major=False](
                        vbase + (kv * 4 + kc) * 1024, 16)
                    acc = pa.multiply_add(vb, acc)
            barrier()
    stat[t] = lsum
    barrier()
    var total: Float32 = 0
    comptime for e in range(C):
        total += stat[64 * e + l]
    barrier()
    var inv = 1 / total
    var out = _rows[C](acc, sh, sg, l)
    comptime for j in range(4):
        _put(o, r_tile(qb * 64 + l, z * HD + ds * 64 + 16 * j, Int(heads) * HD),
             ((done[j].cast[DType.float32]() + out[j].cast[DType.float32]()) * inv).cast[DType.float16]())

