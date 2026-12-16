# π0 on the Adreno 850's matrix units (pi0/model85.mojo): AdrenoBLAS's recipes (adreno-gemm-worklog, AdrenoBLASLt) in
# Mojo, next to the kernels the LLM ports use (lfm2/kernels/lkh.mojo's 850 section, gemma4/kernels/g85.mojo).
#
#   projections  X W^T with X fp16 in lkh.pack_x's R tiles (64 x 16) and W fp16 in the same tiles (16 x 64 column
#                tiles of the n x k matrix, converted at load): both load straight from global memory into the
#                cooperative matrices, K known at compile time, one 64 x 64 accumulator a subgroup (mm_rck). K can
#                be split into chunks (grid z, partial C), summed by finish with bias, GELU, the residual add or
#                packing; with fp32 accumulators in one chunk that work happens in the epilogue instead (mm_epi).
#   GeGLU        Gemma's gate|up with gelu(gate) * up in the epilogue, written as the down product's X (geglu_rc).
#   attention    fp16 operands, fp32 accumulators. Gemma: scores Q K^T, a masked softmax writing P in fp16, then
#                P V (att_*); π0's Gemma has one K/V head for its 8 query heads, so the heads' query rows stack into
#                one product against the shared K (and V). SigLIP: its 16 heads of 72 are a batch of 48 small
#                products (3 images x 16 heads), dims padded to 80 (Q K^T) and 128 (P V), in one pass (fa).
from std.math import exp, sqrt
from std.memory import bitcast, stack_allocation
from max.gpu import barrier, block_idx, global_idx, grid_dim, thread_idx
from max.gpu.memory import AddressSpace
from max.gpu.compute.arch.mma_spirv import CoopMatrix, MATRIX_A, MATRIX_B, ACCUMULATOR

import lkh

comptime F32 = UnsafePointer[Float32, MutAnyOrigin]
comptime F16 = UnsafePointer[Float16, MutAnyOrigin]
comptime U32 = UnsafePointer[UInt32, MutAnyOrigin]
comptime I32 = UnsafePointer[Int32, MutAnyOrigin]

comptime NONE = 0
comptime GELU = 1


@always_inline
def gelu_tanh[width: SIMDLength](x: SIMD[DType.float32, width]) -> SIMD[DType.float32, width]:
    """gelu_pytorch_tanh: 0.5 x (1 + tanh(sqrt(2 / pi) (x + 0.044715 x^3))), tanh through exp."""
    var u = Float32(0.7978845608028654) * (x + Float32(0.044715) * x * x * x)
    return Float32(0.5) * x * (2 - 2 / (exp(2 * u) + 1))


@always_inline
def r_word(r: Int, c: Int, kk: Int) -> Int:
    """The word (pair of halves) where X[r, c] starts in lkh.pack_x's R tiles of k = kk columns (c even)."""
    return (((r // 64) * (kk // 16) + c // 16) * 1024 + (r % 64) * 16 + c % 16) // 2


comptime STL = 68  # stage_store's shared tile: 64 rows 68 floats apart
comptime SH32 = UnsafePointer[Float32, MutUntrackedOrigin, address_space=AddressSpace.SHARED]


@always_inline
def stage_store[NSG: Int](acc: CoopMatrix[DType.float32, 64, 64, ACCUMULATOR], st: SH32, dst: F32, ld: Int, sg: Int,
                          lane: Int):
    """An fp32 accumulator to global memory (dst, rows ld apart) through shared memory (st, 64 x STL floats) and
    16-byte stores, one of the workgroup's NSG subgroups at a time: the 850 stores an fp32 accumulator straight to
    global memory at ~6.5 GB/s, this way at ~21 (pi0/test85.mojo's store probe). Every thread of the workgroup calls
    it."""
    comptime for rd in range(NSG):
        if sg == rd:
            acc.store(st, STL)
        barrier()
        if sg == rd:
            for e in range(lane, 1024, 64):
                var r = e // 16
                var c = (e % 16) * 4
                dst.store(r * ld + c, st.load[width=4](r * STL + c))
        barrier()


# ---- projections ------------------------------------------------------------------------------------------------


def mm_part[WM: Int, WN: Int, BKS: Int, AD: DType = DType.float16, PAD: Int = 8](
    xa: F16, wq: U32, part: UnsafePointer[Scalar[AD], MutAnyOrigin], n: Int32, k: Int32, rows: Int32, kc: Int32
):
    """part[z] (rows x n of AD, the accumulator's type: fp16 or fp32; row-major) = X[:, z kc .. (z + 1) kc) W[:, z kc ..)^T: X in R tiles of k columns, W
    fp16 rows (n x k, as pairs of halves). Grid (n / (64 WN), rows / (64 WM), k / kc), 64 WM WN threads; kc a
    multiple of BKS, k of 8."""
    comptime BN = 64 * WN
    comptime T = 64 * WM * WN
    comptime LD = BKS + PAD
    var sb = stack_allocation[BN * LD, DType.float16, address_space=AddressSpace.SHARED]()
    var t = Int(thread_idx.x)
    var sg = t // 64
    var row0 = Int(block_idx.y) * 64 * WM + (sg // WN) * 64
    var colw = Int(block_idx.x) * BN
    var sc = (sg % WN) * 64
    var kk = Int(k)
    var k0 = Int(block_idx.z) * Int(kc)
    var abase = xa + (row0 // 64) * (kk // 16) * 1024
    var c0 = CoopMatrix[AD, 64, 64, ACCUMULATOR].zero()
    for kb in range(k0, k0 + Int(kc), BKS):
        lkh.unpack_wk[BN, T, BKS, 1, True, 64, lkh.FP16, LD](sb, wq, xa, colw, kb, kk, t)
        barrier()
        comptime for s in range(BKS // 16):
            var at = CoopMatrix[DType.float16, 64, 16, MATRIX_A].load(abase + (kb // 16 + s) * 1024, 16)
            var bt = CoopMatrix[DType.float16, 16, 64, MATRIX_B].load[row_major=False](
                sb.unsafe_offset(sc * LD + 16 * s), LD)
            c0 = at.multiply_add(bt, c0)
        barrier()
    var nn = Int(n)
    c0.store(part + (Int(block_idx.z) * Int(rows) + row0) * nn + colw + sc, nn)


def mm_rc[WM: Int, WN: Int, AD: DType = DType.float32](
    xa: F16, wt: F16, part: UnsafePointer[Scalar[AD], MutAnyOrigin], n: Int32, k: Int32, rows: Int32, kc: Int32
):
    """AdrenoBLAS's RC kernel: part[z] (rows x n of AD, row-major) = X[:, z kc ..) W[:, z kc ..)^T with X in R tiles
    (64 x 16 row-major, pack_x) and W tiled the same way (n x k: each 16 x 64 B tile column-major, K contiguous), both
    loaded straight from global memory into the matrix units: no shared memory, one 64 x 64 accumulator a subgroup.
    Grid (n / (64 WN), rows / (64 WM), k / kc), 64 WM WN threads; kc a multiple of 16."""
    var t = Int(thread_idx.x)
    var sg = t // 64
    var row0 = Int(block_idx.y) * 64 * WM + (sg // WN) * 64
    var col0 = Int(block_idx.x) * 64 * WN + (sg % WN) * 64
    var kt = Int(k) // 16
    var abase = xa + (row0 // 64) * kt * 1024
    var bbase = wt + (col0 // 64) * kt * 1024
    var k0 = Int(block_idx.z) * Int(kc) // 16
    var acc = CoopMatrix[AD, 64, 64, ACCUMULATOR].zero()
    for kb in range(k0, k0 + Int(kc) // 16):
        var a = CoopMatrix[DType.float16, 64, 16, MATRIX_A].load(abase + kb * 1024, 16)
        var b = CoopMatrix[DType.float16, 16, 64, MATRIX_B].load[row_major=False](bbase + kb * 1024, 16)
        acc = a.multiply_add(b, acc)
    var nn = Int(n)
    acc.store(part + (Int(block_idx.z) * Int(rows) + row0) * nn + col0, nn)


def mm_rck[WM: Int, WN: Int, AD: DType, K: Int, KC: Int, UN: Int = 1](
    xa: F16, wt: F16, part: UnsafePointer[Scalar[AD], MutAnyOrigin], n: Int32, rows: Int32, live: Int32
):
    """mm_rc with K (the operands' depth) and KC (a chunk's) known at compile time; UN: K steps per loop trip. Rows
    from `live` on are not computed (zeros)."""
    comptime KT = K // 16
    var t = Int(thread_idx.x)
    var sg = t // 64
    var row0 = Int(block_idx.y) * 64 * WM + (sg // WN) * 64
    var col0 = Int(block_idx.x) * 64 * WN + (sg % WN) * 64
    var k0 = Int(block_idx.z) * (KC // 16)
    var abase = xa + ((row0 // 64) * KT + k0) * 1024
    var bbase = wt + ((col0 // 64) * KT + k0) * 1024
    var acc = CoopMatrix[AD, 64, 64, ACCUMULATOR].zero()
    if row0 < Int(live):  # (outside the K loop: a run-time trip count made it ~20% slower)
        for kb in range(0, KC // 16, UN):
            comptime for u in range(UN):
                var a = CoopMatrix[DType.float16, 64, 16, MATRIX_A].load(abase + (kb + u) * 1024, 16)
                var b = CoopMatrix[DType.float16, 16, 64, MATRIX_B].load[row_major=False](bbase + (kb + u) * 1024, 16)
                acc = a.multiply_add(b, acc)
    var nn = Int(n)
    var dst = part + (Int(block_idx.z) * Int(rows) + row0) * nn + col0
    comptime if AD == DType.float32:
        var st = stack_allocation[64 * STL, DType.float32, address_space=AddressSpace.SHARED]()
        stage_store[WM * WN](rebind[CoopMatrix[DType.float32, 64, 64, ACCUMULATOR]](acc), st,
                             rebind[F32](dst), nn, sg, t % 64)
    else:
        acc.store(dst, nn)


comptime EPI_PACK = 1  # mm_epi: + bias, ACT, fp16 into R tiles xo (k = n): the next product's X
comptime EPI_RES = 2  # y[r, c] += acc + bias for rows r < count
comptime EPI_HEADS = 3  # SigLIP's q | k | v + bias into qv, kv, vt (vis_heads' layout)


def mm_epi[WM: Int, WN: Int, K: Int, EPI: Int, ACT: Int, BIAS: Bool](
    xa: F16, wt: F16, n: Int32, bias: F32, y: F32, ldy: Int32, count: Int32, xo: U32, qv: F16, kv: F16, vt: F16,
    live: Int32
):
    """mm_rck (fp32 accumulators, K in one piece) with finish's work in the epilogue instead of a partial C: each
    subgroup's accumulator goes through shared memory (one subgroup at a time) and on to its destination (EPI). Rows
    from `live` on are not computed."""
    comptime KT = K // 16
    var st = stack_allocation[64 * STL, DType.float32, address_space=AddressSpace.SHARED]()
    var t = Int(thread_idx.x)
    var sg = t // 64
    var lane = t % 64
    var row0 = Int(block_idx.y) * 64 * WM + (sg // WN) * 64
    var col0 = Int(block_idx.x) * 64 * WN + (sg % WN) * 64
    var abase = xa + (row0 // 64) * KT * 1024
    var bbase = wt + (col0 // 64) * KT * 1024
    var acc = CoopMatrix[DType.float32, 64, 64, ACCUMULATOR].zero()
    if row0 < Int(live):
        for kb in range(KT):
            var a = CoopMatrix[DType.float16, 64, 16, MATRIX_A].load(abase + kb * 1024, 16)
            var b = CoopMatrix[DType.float16, 16, 64, MATRIX_B].load[row_major=False](bbase + kb * 1024, 16)
            acc = a.multiply_add(b, acc)
    var nn = Int(n)
    comptime for rd in range(WM * WN):
        if sg == rd:
            acc.store(st, STL)
        barrier()
        if sg == rd:
            for e in range(lane, 1024, 64):
                var r: Int
                var c: Int
                comptime if EPI == EPI_PACK:  # lanes along an R tile's 16-column rows: coalesced 8-byte stores
                    r = (e % 256) // 4
                    c = (e // 256) * 16 + (e % 4) * 4
                elif EPI == EPI_HEADS:  # lanes down the rows: vt's columns are rows (patches)
                    r = e % 64
                    c = (e // 64) * 4
                else:  # lanes along the rows of y
                    r = e // 16
                    c = (e % 16) * 4
                var v = st.load[width=4](r * STL + c)
                var gr = row0 + r
                var gc = col0 + c
                comptime if BIAS:
                    v += bias.load[width=4](gc)
                comptime if ACT == GELU:
                    v = gelu_tanh(v)
                comptime if EPI == EPI_PACK:
                    xo.store(r_word(gr, gc, nn), bitcast[DType.uint32, 2](v.cast[DType.float16]()))
                elif EPI == EPI_RES:
                    if gr < Int(count):
                        var p = gr * Int(ldy) + gc
                        y.store(p, y.load[width=4](p) + v)
                else:
                    comptime VDIM = 1152
                    var which = gc // VDIM
                    var h = (gc % VDIM) // 72
                    var d = gc % 72
                    var b = (gr // 256) * 16 + h
                    var pp = gr % 256
                    var v16 = v.cast[DType.float16]()
                    if which == 0:
                        qv.store((b * 256 + pp) * 80 + d, v16)
                    elif which == 1:
                        kv.store((b * 256 + pp) * 80 + d, v16)
                    else:
                        comptime for i in range(4):
                            vt[(b * 128 + d + i) * 256 + pp] = v16[i]
        barrier()


def geglu_rc[WM: Int, K: Int](xa: F16, wt: F16, xo: U32, f: Int32, live: Int32):
    """Gemma's gate|up with GeGLU in the epilogue, operands as mm_rck's (W = [gate; up], 2f x K, tiled): a workgroup
    of WM x 2 subgroups takes rows 64 WM block_idx.y .., subgroup column 0 the gate's 64 columns 64 block_idx.x ..,
    column 1 the up's same columns; their fp16 accumulators meet in shared memory and gelu(gate) up goes to xo as R
    tiles with k = f (the down product's X). Grid (f / 64, rows / (64 WM)), 128 WM threads; rows from `live` on are
    not computed (zeros)."""
    comptime KT = K // 16
    var sb = stack_allocation[2 * 64 * lkh.LDS, DType.float16, address_space=AddressSpace.SHARED]()
    var t = Int(thread_idx.x)
    var sg = t // 64
    var l = t % 64
    var which = sg % 2
    var row0 = Int(block_idx.y) * 64 * WM + (sg // 2) * 64
    var colw = Int(block_idx.x) * 64
    var ff = Int(f)
    var abase = xa + (row0 // 64) * KT * 1024
    var bbase = wt + ((colw + which * ff) // 64) * KT * 1024
    var acc = CoopMatrix[DType.float16, 64, 64, ACCUMULATOR].zero()
    if row0 < Int(live):
        for kb in range(KT):
            var a = CoopMatrix[DType.float16, 64, 16, MATRIX_A].load(abase + kb * 1024, 16)
            var b = CoopMatrix[DType.float16, 16, 64, MATRIX_B].load[row_major=False](bbase + kb * 1024, 16)
            acc = a.multiply_add(b, acc)
    comptime for rd in range(WM):
        if sg // 2 == rd:
            acc.store(sb.unsafe_offset(which * 64 * lkh.LDS), lkh.LDS)
        barrier()
        if sg // 2 == rd:  # the gate subgroup's lanes take columns 0 .. 31 of their row, the up subgroup's 32 .. 63
            var cb = which * 32
            var dst = xo + (lkh.r_tile(row0 + l, colw + cb, ff)) // 2
            comptime for tl in range(2):
                comptime for hh in range(2):
                    var o = cb + 16 * tl + 8 * hh
                    var g = sb.load[width=8](l * lkh.LDS + o).cast[DType.float32]()
                    var u = sb.load[width=8](64 * lkh.LDS + l * lkh.LDS + o).cast[DType.float32]()
                    var w = bitcast[DType.uint32, 4]((gelu_tanh(g) * u).cast[DType.float16]())
                    comptime for e in range(4):
                        dst[tl * 512 + hh * 4 + e] = w[e]
        barrier()


def finish[ACT: Int, BIAS: Bool, RES: Bool, PACK: Bool, AD: DType = DType.float16, VW: Int = 8](
    part: UnsafePointer[Scalar[AD], MutAnyOrigin], chunks: Int32, rows: Int32, n: Int32, bias: F32, y: F32,
    ldy: Int32, xa: U32, count: Int32
):
    """v = (the sum of part's chunks, in fp32) + bias, activated (ACT); then RES: y[r, c] += v for rows r < count;
    PACK: v as fp16 into R tiles xa (k = n); else y[r, c] = v. A thread per VW columns of a row (n a multiple of VW;
    grid rows n / VW / 256, 256 threads). RES wants VW = 4: an 8-wide load and store of the same 32 bytes in one
    thread came out wrong in the first 16 bytes now and then (pi0/test85.mojo's race test)."""
    var e = global_idx.x
    var nn = Int(n)
    if e >= Int(rows) * (nn // VW):
        return
    var r = e // (nn // VW)
    var c = (e % (nn // VW)) * VW
    var v = part.load[width=VW](r * nn + c).cast[DType.float32]()
    for z in range(1, Int(chunks)):
        v += part.load[width=VW]((z * Int(rows) + r) * nn + c).cast[DType.float32]()
    comptime if BIAS:
        v += bias.load[width=VW](c)
    comptime if ACT == GELU:
        v = gelu_tanh(v)
    comptime if PACK:
        xa.store(r_word(r, c, nn), bitcast[DType.uint32, VW // 2](v.cast[DType.float16]()))
    elif RES:
        if r < Int(count):
            var p = r * Int(ldy) + c
            y.store(p, y.load[width=VW](p) + v)
    else:
        y.store(r * Int(ldy) + c, v)


def gemm_geglu[WM: Int, BKS: Int, PAD: Int = 8](xa: F16, wq: U32, xo: U32, f: Int32, k: Int32):
    """Gemma's gate|up with GeGLU fused (lkh.gemm_k_swiglu with gelu_pytorch_tanh): W = [gate; up] (2f x k fp16
    rows); a workgroup of WM x 2 subgroups takes gate rows 64 block_idx.x .. and the matching up rows; gelu(gate) up
    goes to xo as R tiles with k = f (the down product's X). Grid (f / 64, rows / (64 WM)), 128 WM threads."""
    comptime BN = 128
    comptime LD = BKS + PAD
    var sb = stack_allocation[lkh.sb_size[BN, LD](), DType.float16, address_space=AddressSpace.SHARED]()
    var t = Int(thread_idx.x)
    var sg = t // 64
    var l = t % 64
    var row0 = Int(block_idx.y) * 64 * WM + (sg // 2) * 64
    var colw = Int(block_idx.x) * 64
    var sc = (sg % 2) * 64
    var ff = Int(f)
    var c0 = lkh.k_loop[WM, 2, BKS, 1, True, 64, lkh.FP16, LD, True](sb, xa, wq, xa, Int(k), row0, colw, sc, t,
                                                                      ff - 64)
    comptime for rd in range(WM):
        if sg // 2 == rd:
            c0.store(sb.unsafe_offset((sg % 2) * 64 * lkh.LDS), lkh.LDS)
        barrier()
        if sg // 2 == rd:  # the gate subgroup's lanes take columns 0 .. 31 of their row, the up subgroup's 32 .. 63
            var cb = (sg % 2) * 32
            var dst = xo + (lkh.r_tile(row0 + l, colw + cb, ff)) // 2
            comptime for tl in range(2):
                comptime for hh in range(2):
                    var o = cb + 16 * tl + 8 * hh
                    var g = sb.load[width=8](l * lkh.LDS + o).cast[DType.float32]()
                    var u = sb.load[width=8](64 * lkh.LDS + l * lkh.LDS + o).cast[DType.float32]()
                    var w = bitcast[DType.uint32, 4]((gelu_tanh(g) * u).cast[DType.float16]())
                    comptime for e in range(4):
                        dst[tl * 512 + hh * 4 + e] = w[e]
        barrier()


# ---- rows: norms, packing ---------------------------------------------------------------------------------------


@always_inline
def _row_sum(red: UnsafePointer[Float32, MutUntrackedOrigin, address_space=AddressSpace.SHARED], t: Int,
             v: Float32) -> Float32:
    red[t] = v
    barrier()
    comptime for stage in range(6):
        if t < 32 >> stage:
            red[t] = red[t] + red[t + (32 >> stage)]
        barrier()
    var s = red[0]
    barrier()
    return s


def norm_pack[LN: Bool, F32OUT: Bool](x: F32, w: F32, b: F32, xa: U32, y: F32, d: Int32, eps: Float32):
    """Row block_idx.x of x (d apart): LN: LayerNorm (weight w, bias b); else Gemma's RMSNorm x / rms(x) (1 + w),
    in fp32; the result as fp16 into R tiles xa (k = d) and, F32OUT, as fp32 into y (d apart). 64 threads; d a
    multiple of 8."""
    var red = stack_allocation[64, DType.float32, address_space=AddressSpace.SHARED]()
    var r = Int(block_idx.x)
    var t = Int(thread_idx.x)
    var dd = Int(d)
    var src = x + r * dd
    var mean = Float32(0)
    comptime if LN:
        var s = Float32(0)
        for g in range(t, dd // 8, 64):
            s += src.load[width=8](8 * g).reduce_add()
        mean = _row_sum(red, t, s) / Float32(dd)
    var s2 = Float32(0)
    for g in range(t, dd // 8, 64):
        var v = src.load[width=8](8 * g) - mean
        s2 += (v * v).reduce_add()
    var inv = 1 / sqrt(_row_sum(red, t, s2) / Float32(dd) + eps)
    for g in range(t, dd // 8, 64):
        var v = (src.load[width=8](8 * g) - mean) * inv
        comptime if LN:
            v = v * w.load[width=8](8 * g) + b.load[width=8](8 * g)
        else:
            v = v * (1 + w.load[width=8](8 * g))
        xa.store(r_word(r, 8 * g, dd), bitcast[DType.uint32, 4](v.cast[DType.float16]()))
        comptime if F32OUT:
            y.store(r * dd + 8 * g, v)


def pack_pad(x: F32, xa: U32, k: Int32, ldx: Int32, kp: Int32, total: Int32):
    """X (rows x k fp32, ldx apart) -> R tiles of fp16 with kp columns, zeros beyond k; a thread per 8 columns of a
    row (total = rows kp / 8)."""
    var e = global_idx.x
    if e >= Int(total):
        return
    var kk = Int(kp)
    var r = e // (kk // 8)
    var c = (e % (kk // 8)) * 8
    var v = SIMD[DType.float32, 8](0)
    comptime for j in range(8):
        if c + j < Int(k):
            v[j] = x[r * Int(ldx) + c + j]
    xa.store(r_word(r, c, kk), bitcast[DType.uint32, 4](v.cast[DType.float16]()))


def pack_heads(o: F32, xa: U32, heads: Int32, hd: Int32, hdo: Int32, total: Int32):
    """Attention outputs (rows of heads x hdo fp32, head h's hd dims at h hdo) -> R tiles of the o projection's X
    (k = heads hd, head h at h hd); hd a multiple of 8. A thread per 8 columns of a row (total = rows heads hd / 8)."""
    var e = global_idx.x
    if e >= Int(total):
        return
    var kk = Int(heads) * Int(hd)
    var r = e // (kk // 8)
    var c = (e % (kk // 8)) * 8
    var h = c // Int(hd)
    var v = o.load[width=8](r * Int(heads) * Int(hdo) + h * Int(hdo) + c % Int(hd))
    xa.store(r_word(r, c, kk), bitcast[DType.uint32, 4](v.cast[DType.float16]()))


# ---- attention operands -----------------------------------------------------------------------------------------


@always_inline
def _chunks[AD: DType](src: UnsafePointer[Scalar[AD], MutAnyOrigin], j: Int, chunks: Int, stride: Int) -> Float32:
    """The sum of element j over `chunks` partial products `stride` apart, in fp32."""
    var v = src[j].cast[DType.float32]()
    for z in range(1, chunks):
        v += src[z * stride + j].cast[DType.float32]()
    return v


def rope_heads[AD: DType = DType.float16](part: UnsafePointer[Scalar[AD], MutAnyOrigin], chunks: Int32, rows: Int32, cos: F32, sin: F32, pos: I32, qh: F16, kh: F16, vt: F16,
               crow0: Int32, vld: Int32, qscale: Float32):
    """Gemma's q | k | v (8 heads of 256 | one | one) for row block_idx.x, the sum of part's chunks: RoPE
    (rotate-half, the tables' rows by position, 128 values each) on q and k; q times qscale into qh [8][rows][256];
    k into row crow0 + row of kh [.][256]; v into column crow0 + row of vt [256][vld]. 64 threads."""
    comptime HD = 256
    comptime W = 10 * HD
    var row = Int(block_idx.x)
    var t = Int(thread_idx.x)
    var rr = Int(rows)
    var p = Int(pos[row]) * (HD // 2)
    var src = part + row * W
    var cs = Int(chunks)
    var zs = rr * W
    for e in range(t, 9 * (HD // 2), 64):
        var h = e // (HD // 2)
        var i = e % (HD // 2)
        var a = _chunks[AD](src, h * HD + i, cs, zs)
        var b = _chunks[AD](src, h * HD + i + HD // 2, cs, zs)
        var c = cos[p + i]
        var s = sin[p + i]
        var ra = a * c - b * s
        var rb = b * c + a * s
        if h < 8:
            var d = (h * rr + row) * HD
            qh[d + i] = (ra * qscale).cast[DType.float16]()
            qh[d + i + HD // 2] = (rb * qscale).cast[DType.float16]()
        else:
            var d = (Int(crow0) + row) * HD
            kh[d + i] = ra.cast[DType.float16]()
            kh[d + i + HD // 2] = rb.cast[DType.float16]()
    for j in range(t, HD, 64):
        vt[j * Int(vld) + Int(crow0) + row] = _chunks[AD](src, 9 * HD + j, cs, zs).cast[DType.float16]()


def vis_heads(qkv: F32, qv: F16, kv: F16, vt: F16):
    """SigLIP's q | k | v (16 heads of 72 each, bias added) for row block_idx.x (image row / 256, patch row % 256)
    -> qv, kv [48][256][80] (batch image 16 + head; dims 72 .. 79 stay zero) and vt [48][128][256] (dims 72 .. 127
    stay zero). 64 threads."""
    comptime VD = 1152
    var row = Int(block_idx.x)
    var t = Int(thread_idx.x)
    var img = row // 256
    var p = row % 256
    for j in range(t, 3 * VD, 64):
        var which = j // VD
        var h = (j % VD) // 72
        var d = j % 72
        var b = img * 16 + h
        var v = qkv[row * 3 * VD + j].cast[DType.float16]()
        if which == 0:
            qv[(b * 256 + p) * 80 + d] = v
        elif which == 1:
            kv[(b * 256 + p) * 80 + d] = v
        else:
            vt[(b * 128 + d) * 256 + p] = v


# ---- attention --------------------------------------------------------------------------------------------------


def att_scores[HDP: Int, STAGE: Bool = False](q: F16, k: F16, s: F32, nq: Int32, ld: Int32, kstride: Int32):
    """S[b][i][j] = q_b[i] . k_b[j] (fp16 operands, fp32 accumulator) for query rows 64 block_idx.x .., keys 64
    block_idx.y .. of batch block_idx.z: q [B][nq][HDP], k rows of HDP (batch b's from row b kstride; 0: one K for
    every batch), S [B][nq][ld]. Grid (nq / 64, keys / 64, B), 64 threads."""
    var b = Int(block_idx.z)
    var i0 = Int(block_idx.x) * 64
    var j0 = Int(block_idx.y) * 64
    var qb = q + (b * Int(nq) + i0) * HDP
    var kb = k + (b * Int(kstride) + j0) * HDP
    var acc = CoopMatrix[DType.float32, 64, 64, ACCUMULATOR].zero()
    comptime for kk in range(0, HDP, 16):
        var at = CoopMatrix[DType.float16, 64, 16, MATRIX_A].load(qb + kk, HDP)
        var bt = CoopMatrix[DType.float16, 16, 64, MATRIX_B].load[row_major=False](kb + kk, HDP)
        acc = at.multiply_add(bt, acc)
    comptime if STAGE:  # (faster for SigLIP's short products, slower for Gemma's: shared memory limits occupancy)
        var st = stack_allocation[64 * STL, DType.float32, address_space=AddressSpace.SHARED]()
        stage_store[1](acc, st, s + (b * Int(nq) + i0) * Int(ld) + j0, Int(ld), 0, Int(thread_idx.x))
    else:
        acc.store(s + (b * Int(nq) + i0) * Int(ld) + j0, Int(ld))


def att_softmax[MASK: Bool](s: F32, p: U32, klev: F32, qlev: F32, nk: Int32, ld: Int32, qr: Int32, scale: Float32):
    """Row block_idx.x of S (ld apart): P = softmax(scale S) over the keys j < nk the row's query sees (MASK: klev[j]
    <= qlev[row % qr]; a query with qlev < 0 gets zeros), in fp16 into p (same layout, pairs as words); keys nk ..
    ld - 1 get zeros. 64 threads; ld even."""
    var red = stack_allocation[64, DType.float32, address_space=AddressSpace.SHARED]()
    var row = Int(block_idx.x)
    var t = Int(thread_idx.x)
    var n = Int(nk)
    var src = s + row * Int(ld)
    var level = Float32(0)
    comptime if MASK:
        level = qlev[row % Int(qr)]
    var hi: Float32 = -3.402823e38
    for j in range(t, n, 64):
        var ok = True
        comptime if MASK:
            ok = klev[j] <= level
        if ok:
            hi = max(hi, src[j])
    red[t] = hi
    barrier()
    comptime for stage in range(6):
        if t < 32 >> stage:
            red[t] = max(red[t], red[t + (32 >> stage)])
        barrier()
    hi = red[0]
    barrier()
    var tot = Float32(0)
    for j in range(t, n, 64):
        var ok = True
        comptime if MASK:
            ok = klev[j] <= level
        if ok:
            tot += exp((src[j] - hi) * scale)
    tot = _row_sum(red, t, tot)
    var inv = 1 / tot if tot > 0 else Float32(0)
    comptime if MASK:
        if level < 0:
            inv = 0
    for j in range(2 * t, Int(ld), 128):
        var v = SIMD[DType.float32, 2](0)
        comptime for e in range(2):
            var ok = j + e < n
            comptime if MASK:
                if ok:
                    ok = klev[j + e] <= level
            if ok:
                v[e] = exp((src[j + e] - hi) * scale) * inv
        p[(row * Int(ld) + j) // 2] = bitcast[DType.uint32, 1](v.cast[DType.float16]())[0]


def att_values[HDV: Int, STAGE: Bool = False](p: F16, vt: F16, o: F32, nq: Int32, nk: Int32, ld: Int32,
                                              vstride: Int32, vld: Int32, qr: Int32, hb: Int32, hdo: Int32,
                                              ldo: Int32):
    """O = P V for query rows 64 block_idx.x .. of batch block_idx.z and output dims 64 block_idx.y ..: P [B][nq][ld]
    fp16, V^T [dims][vld] (a dim's keys contiguous; batch b's from row b vstride, 0: one V for every batch), fp32
    accumulator over keys < nk (a multiple of 16). Query row i of batch b is head (b % hb) + i / qr of row
    (b / hb) qr + i % qr: stored at o[row ldo + head hdo + dim] (fp32). Grid (nq / 64, HDV / 64, B), 64 threads;
    qr a multiple of 64."""
    var b = Int(block_idx.z)
    var i0 = Int(block_idx.x) * 64
    var c0 = Int(block_idx.y) * 64
    var pb = p + (b * Int(nq) + i0) * Int(ld)
    var vb = vt + (b * Int(vstride) + c0) * Int(vld)
    var acc = CoopMatrix[DType.float32, 64, 64, ACCUMULATOR].zero()
    for t0 in range(0, Int(nk), 16):
        var a = CoopMatrix[DType.float16, 64, 16, MATRIX_A].load(pb + t0, Int(ld))
        var bm = CoopMatrix[DType.float16, 16, 64, MATRIX_B].load[row_major=False](vb + t0, Int(vld))
        acc = a.multiply_add(bm, acc)
    var q = Int(qr)
    var head = b % Int(hb) + i0 // q
    var row = (b // Int(hb)) * q + i0 % q
    comptime if STAGE:
        var st = stack_allocation[64 * STL, DType.float32, address_space=AddressSpace.SHARED]()
        stage_store[1](acc, st, o + row * Int(ldo) + head * Int(hdo) + c0, Int(ldo), 0, Int(thread_idx.x))
    else:
        acc.store(o + row * Int(ldo) + head * Int(hdo) + c0, Int(ldo))


def store_test[MODE: Int](s: F32, h: F16, ld: Int32):
    """Store-cost probe (pi0/test85.mojo): a zero 64 x 64 accumulator to row block block_idx.x (ld apart): MODE 0
    fp32 accumulator stored as fp32, 1 fp32 cast to fp16 and stored, 2 fp16 accumulator stored, 3 fp32 through
    shared memory then 16-byte global stores."""
    var base = Int(block_idx.x) * 64 * Int(ld)
    comptime if MODE == 0:
        var acc = CoopMatrix[DType.float32, 64, 64, ACCUMULATOR].zero()
        acc.store(s + base, Int(ld))
    elif MODE == 1:
        var acc = CoopMatrix[DType.float32, 64, 64, ACCUMULATOR].zero()
        acc.cast[DType.float16]().store(h + base, Int(ld))
    elif MODE == 2:
        var acc = CoopMatrix[DType.float16, 64, 64, ACCUMULATOR].zero()
        acc.store(h + base, Int(ld))
    else:
        var st = stack_allocation[64 * 68, DType.float32, address_space=AddressSpace.SHARED]()
        var acc = CoopMatrix[DType.float32, 64, 64, ACCUMULATOR].zero()
        acc.store(st, 68)
        barrier()
        var t = Int(thread_idx.x)
        for e in range(t, 64 * 16, 64):
            var r = e // 16
            var c = (e % 16) * 4
            s.store(base + r * Int(ld) + c, st.load[width=4](r * 68 + c))


def touch[T: Int](x: F32, n: Int32):
    """Launch-cost probe (pi0/test85.mojo): x[i] += 1 for i < n, workgroups of T threads."""
    var i = Int(block_idx.x) * T + Int(thread_idx.x)
    if i < Int(n):
        x[i] = x[i] + 1


comptime FA_THRESH = Float32(8)  # fa: a row's reference max moves only when a key beats it by this (e^8 fits fp16)
comptime NEG = Float32(-3.402823e38)


def fa[HDP: Int, HDV: Int, MASK: Bool](q: F16, k: F16, vt: F16, o: F32, klev: F32, qlev: F32, nq: Int32,
                                       kstride: Int32, vstride: Int32, vld: Int32, qr: Int32, hb: Int32, hdo: Int32,
                                       ldo: Int32, scale: Float32, tiles: Int32, ml: F32):
    """Attention in one pass (att_scores + att_softmax + att_values, layouts as theirs) for query rows 64
    block_idx.x .. of batch block_idx.z over `tiles` key tiles of 64 from tile block_idx.y tiles (a split of the keys,
    G = grid y). HDV / 64 subgroups (NSG), subgroup s owning output dims 64 s ... Per key tile: S = Q K^T into shared
    memory (each subgroup 64 / NSG keys); per row a reference max m, moved up (the row's accumulators and sum
    rescaled) only when a key beats it by FA_THRESH; P = exp(scale S - m) in fp16 (shared memory); O += P V. NSG
    threads per row for the softmax work. G = 1: O / l into o (att_values' layout); G > 1: unnormalized O into o at
    row ((y B + z) nq + i) HDV (fp32 rows of HDV) and (m, l) into ml, for att_combine. Grid (nq / 64, G, B)."""
    comptime NSG = HDV // 64
    comptime T = 64 * NSG
    comptime KW = 64 // NSG  # keys a subgroup multiplies for S
    comptime KPT = 64 // NSG  # keys a thread takes in the softmax work
    comptime LDP = 72
    var ss = stack_allocation[64 * STL, DType.float32, address_space=AddressSpace.SHARED]()
    var ps = stack_allocation[64 * LDP, DType.float16, address_space=AddressSpace.SHARED]()
    var red = stack_allocation[T, DType.float32, address_space=AddressSpace.SHARED]()
    var facs = stack_allocation[64, DType.float32, address_space=AddressSpace.SHARED]()
    var lrow = stack_allocation[64, DType.float32, address_space=AddressSpace.SHARED]()
    var flag = stack_allocation[1, DType.int32, address_space=AddressSpace.SHARED]()
    var t = Int(thread_idx.x)
    var sg = t // 64
    var lane = t % 64
    var r = t // NSG  # this thread's row in the softmax work
    var part = t % NSG
    var b = Int(block_idx.z)
    var i0 = Int(block_idx.x) * 64
    var qq = Int(qr)
    var qb = q + (b * Int(nq) + i0) * HDP
    var kb = k + b * Int(kstride) * HDP
    var vb = vt + (b * Int(vstride) + sg * 64) * Int(vld)
    var level = Float32(0)
    comptime if MASK:
        level = qlev[(i0 + r) % qq]
    var m = NEG
    var lp = Float32(0)
    if t == 0:
        flag[0] = 0
    var acc = CoopMatrix[DType.float32, 64, 64, ACCUMULATOR].zero()
    var jt0 = Int(block_idx.y) * Int(tiles)
    for jt in range(jt0, jt0 + Int(tiles)):
        var j0 = jt * 64
        var sacc = CoopMatrix[DType.float32, 64, KW, ACCUMULATOR].zero()
        comptime for kk in range(0, HDP, 16):
            var at = CoopMatrix[DType.float16, 64, 16, MATRIX_A].load(qb + kk, HDP)
            var bt = CoopMatrix[DType.float16, 16, KW, MATRIX_B].load[row_major=False](
                kb + (j0 + sg * KW) * HDP + kk, HDP)
            sacc = at.multiply_add(bt, sacc)
        sacc.store(ss.unsafe_offset(sg * KW), STL)
        barrier()
        var c0 = part * KPT
        var hi = NEG
        for i in range(KPT):
            var ok = True
            comptime if MASK:
                ok = klev[j0 + c0 + i] <= level
            if ok:
                hi = max(hi, ss[r * STL + c0 + i] * scale)
        red[t] = hi
        barrier()
        var rowmax = red[r * NSG]
        comptime for u in range(1, NSG):
            rowmax = max(rowmax, red[r * NSG + u])
        if rowmax > NEG and (m == NEG or rowmax > m + FA_THRESH):
            var fac = Float32(0)
            if m > NEG:
                fac = exp(m - rowmax)
                if part == 0:
                    flag[0] = 1
            m = rowmax
            lp *= fac
            if part == 0:
                facs[r] = fac
        elif part == 0:
            facs[r] = 1
        for i in range(KPT):
            var ok = True
            comptime if MASK:
                ok = klev[j0 + c0 + i] <= level
            var pv = Float32(0)
            if ok:
                pv = exp(ss[r * STL + c0 + i] * scale - m)
            lp += pv
            ps[r * LDP + c0 + i] = pv.cast[DType.float16]()
        barrier()
        if flag[0] != 0:  # rescale the accumulators' rows by facs (one subgroup at a time through ss)
            comptime for rd in range(NSG):
                if sg == rd:
                    acc.store(ss, STL)
                barrier()
                for e in range(t, 4096, T):
                    var rr = e // 64
                    ss[rr * STL + e % 64] = ss[rr * STL + e % 64] * facs[rr]
                barrier()
                if sg == rd:
                    acc = CoopMatrix[DType.float32, 64, 64, ACCUMULATOR].load(ss, STL)
                barrier()
            if t == 0:
                flag[0] = 0
        comptime for s4 in range(4):
            var a = CoopMatrix[DType.float16, 64, 16, MATRIX_A].load(ps.unsafe_offset(16 * s4), LDP)
            var bm = CoopMatrix[DType.float16, 16, 64, MATRIX_B].load[row_major=False](vb + j0 + 16 * s4, Int(vld))
            acc = a.multiply_add(bm, acc)
        barrier()
    red[t] = lp
    barrier()
    if part == 0:
        var l = red[r * NSG]
        comptime for u in range(1, NSG):
            l += red[r * NSG + u]
        lrow[r] = l
        facs[r] = m
    barrier()
    var g = Int(block_idx.y)
    var split = Int(grid_dim.y) > 1
    var head = b % Int(hb) + i0 // qq
    var row = (b // Int(hb)) * qq + i0 % qq
    var gbase = (g * Int(grid_dim.z) + b) * Int(nq) + i0  # split: the partial rows' first
    comptime for rd in range(NSG):
        if sg == rd:
            acc.store(ss, STL)
        barrier()
        if sg == rd:
            for e in range(lane, 1024, 64):
                var rr = e // 16
                var cc = (e % 16) * 4
                var v = ss.load[width=4](rr * STL + cc)
                if split:
                    o.store((gbase + rr) * HDV + rd * 64 + cc, v)
                else:
                    var l = lrow[rr]
                    v = v * (1 / l) if l > 0 else SIMD[DType.float32, 4](0)
                    o.store((row + rr) * Int(ldo) + head * Int(hdo) + rd * 64 + cc, v)
        barrier()
    if split and t < 64:
        ml[(gbase + t) * 2] = facs[t]
        ml[(gbase + t) * 2 + 1] = lrow[t]


def att_combine[HDV: Int](op: F32, ml: F32, o: F32, splits: Int32, rows: Int32, nq: Int32, qr: Int32, hb: Int32,
                          hdo: Int32, ldo: Int32):
    """fa's key splits summed: O = sum_g e^(m_g - M) O_g / sum_g e^(m_g - M) l_g for each of the rows (B nq) into o
    (att_values' layout). A thread per 4 dims of a row; grid rows HDV / 4 / 256, 256 threads."""
    var e = global_idx.x
    if e >= Int(rows) * (HDV // 4):
        return
    var i = e // (HDV // 4)
    var d = (e % (HDV // 4)) * 4
    var hi = NEG
    for g in range(Int(splits)):
        hi = max(hi, ml[(g * Int(rows) + i) * 2])
    var tot = Float32(0)
    var v = SIMD[DType.float32, 4](0)
    if hi > NEG:
        for g in range(Int(splits)):
            var mg = ml[(g * Int(rows) + i) * 2]
            if mg > NEG:
                var w = exp(mg - hi)
                tot += w * ml[(g * Int(rows) + i) * 2 + 1]
                v += w * op.load[width=4]((g * Int(rows) + i) * HDV + d)
    v = v * (1 / tot) if tot > 0 else SIMD[DType.float32, 4](0)
    var b = i // Int(nq)
    var ii = i % Int(nq)
    var q = Int(qr)
    var head = b % Int(hb) + ii // q
    var row = (b // Int(hb)) * q + ii % q
    o.store(row * Int(ldo) + head * Int(hdo) + d, v)
