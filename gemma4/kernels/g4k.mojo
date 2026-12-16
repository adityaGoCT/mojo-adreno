# Gemma 4 (E2B, E4B) decode kernels: one token through a layer, for any of the two models' sizes (runtime arguments).
# A layer: RMS norms that carry their own scale (not Gemma 3's 1 + w), q/k norms over each head and a scale-free v
# norm, RoPE from a table (cos | sin of the head's first half), attention with scale 1 over a sliding window of 512
# or all positions, norms after attention and the MLP before each residual add, a GELU-tanh MLP, and the per-layer
# input: a 256-wide gate from the residual stream times this layer's slice of the per-layer embedding, projected back,
# normed and added; then the layer scalar. The int4 storage is llama/kernels' gemv_q4's: an fp16 scale per 64
# weights of a row, 8 weights a uint32 as 4-bit two's complement, low nibble first. The matrix-vector kernels also
# take int8 (their Q8 parameter): the same scales, 4 weights a uint32, low byte first.
#
# Every workgroup is one 64-lane subgroup unless noted. As in qwen3moe/kernels/moek.mojo: loops before a subgroup sum
# run the same number of iterations in every lane (guards inside), and reductions after divergent work use shared
# memory and barriers.
from std.collections import Array
from std.math import exp, rsqrt
from std.memory import stack_allocation
from max.gpu import barrier, block_idx, global_idx, thread_idx
from max.gpu.compute.arch.mma_spirv import CoopMatrix, MATRIX_A, MATRIX_B, ACCUMULATOR
from max.gpu.memory import AddressSpace
from max.gpu.primitives.warp import shuffle_xor, sum as warp_sum

comptime F32 = UnsafePointer[Float32, MutAnyOrigin]
comptime F16 = UnsafePointer[Float16, MutAnyOrigin]
comptime U32 = UnsafePointer[UInt32, MutAnyOrigin]
comptime I32 = UnsafePointer[Int32, MutAnyOrigin]

comptime G = 64  # weights per int4 scale
comptime EPS = Float32(1e-6)
comptime PL = 256  # the per-layer input's width


@always_inline
def dot_row[Q8: Bool](wq: U32, ws: F16, row: Int, cols: Int, x: F32, t: Int) -> Float32:
    """Lane t's share of W[row] . x for a row of `cols` weights, int4 (8 a uint32) or int8 (Q8: 4 a uint32, low byte
    first), an fp16 scale per 64 of either; 64 lanes take words t, t + 64, ... Every lane runs the same number of
    iterations (a 256-wide int4 row is 32 words: half the lanes skip the body)."""
    comptime PER = 4 if Q8 else 8  # weights a word
    var words = cols // PER
    var acc = Float32(0)
    for i in range((words + 63) // 64):
        var wi = i * 64 + t
        if wi < words:
            var word = wq[row * words + wi]
            var part = Float32(0)
            comptime for j in range(PER):
                comptime if Q8:
                    var q = Int32((word >> UInt32(8 * j)) & 255) ^ 128
                    part += Float32(q - 128) * x[wi * 4 + j]
                else:
                    var q = Int32((word >> UInt32(4 * j)) & 15) ^ 8
                    part += Float32(q - 8) * x[wi * 8 + j]
            acc += part * ws[row * (cols // G) + wi // (G // PER)].cast[DType.float32]()
    return acc


@always_inline
def gelu_tanh(x: Float32) -> Float32:
    """GELU, tanh form (gelu_pytorch_tanh): 0.5 x (1 + tanh(u)) = x / (1 + exp(-2u)),
    u = sqrt(2/pi) (x + 0.044715 x^3)."""
    var u = Float32(0.7978845608028654) * (x + Float32(0.044715) * x * x * x)
    return x / (1 + exp(-2 * u))


@always_inline
def softcap(x: Float32, cap: Float32) -> Float32:
    """cap * tanh(x / cap), tanh(z) = 1 - 2 / (exp(2z) + 1)."""
    return cap * (1 - 2 / (exp(2 * x / cap) + 1))


def gemv[Q8: Bool](wq: U32, ws: F16, x: F32, y: F32, cols: Int32):
    """y[r] = W[r] . x, int4 or int8 W: a workgroup a row."""
    var r = Int(block_idx.x)
    var t = Int(thread_idx.x)
    var s = warp_sum(dot_row[Q8](wq, ws, r, Int(cols), x, t))
    if t == 0:
        y[r] = s


def head[Q8: Bool](wq: U32, ws: F16, x: F32, y: F32, cols: Int32, cap: Float32):
    """The output head with Gemma's final soft-cap: y[r] = cap tanh(W[r] . x / cap)."""
    var r = Int(block_idx.x)
    var t = Int(thread_idx.x)
    var s = warp_sum(dot_row[Q8](wq, ws, r, Int(cols), x, t))
    if t == 0:
        y[r] = softcap(s, cap)


def gate_up_gelu[Q8: Bool](wq: U32, ws: F16, x: F32, a: F32, cols: Int32, f: Int32):
    """a[j] = gelu_tanh(gate[j] . x) * (up[j] . x): gate row j and up row f + j of the fused matrix, workgroup j."""
    var j = Int(block_idx.x)
    var t = Int(thread_idx.x)
    var g = warp_sum(dot_row[Q8](wq, ws, j, Int(cols), x, t))
    var u = warp_sum(dot_row[Q8](wq, ws, Int(f) + j, Int(cols), x, t))
    if t == 0:
        a[j] = gelu_tanh(g) * u


def ple_gate[Q8: Bool](wq: U32, ws: F16, x: F32, ple: F32, off: Int32, a: F32, cols: Int32):
    """a[r] = gelu_tanh(per_layer_input_gate[r] . x) * ple[off + r], r < 256: this layer's per-layer input gate."""
    var r = Int(block_idx.x)
    var t = Int(thread_idx.x)
    var s = warp_sum(dot_row[Q8](wq, ws, r, Int(cols), x, t))
    if t == 0:
        a[r] = gelu_tanh(s) * ple[Int(off) + r]


# The int4 matrix-vector products with 2^LOG lanes a row (64 / 2^LOG rows a workgroup) and a 16-byte block of 32
# weights a lane a step (gemma4/bench_gemv.mojo measured them against gemv, head, gate_up_gelu and ple_gate above on
# E2B's shapes): a 64-lane workgroup a row reads E2B's 1536-weight rows (768 bytes) in three loads a lane, so the
# 262144-row head ran at 46 GB/s; with 16-32 lanes a row it reads 67 GB/s, the 840's plain-read ceiling being 69.
# lanes_for(cols) picks 2^LOG.


def lanes_for(cols: Int) -> Int:
    """The LOG for a row of `cols` int4 weights: 64 lanes from 2048 weights, 32 from 1024, else 8."""
    return 6 if cols >= 2048 else (5 if cols >= 1024 else 3)


@always_inline
def dot16[L: Int](wq: U32, ws: F16, row: Int, cols: Int, x: F32, u: Int) -> Float32:
    """Lane u's (of L) share of W[row] . x, W int4 with an fp16 scale per 64: 16-byte blocks (32 weights, half a
    scale group) u, u + L, ... Every lane runs the same number of iterations (guards inside)."""
    var blocks = cols // 32
    var wr = wq + row * (cols // 8)
    var sr = ws + row * (cols // G)
    var acc = Float32(0)
    for i in range((blocks + L - 1) // L):
        var b = i * L + u
        if b < blocks:
            var w4 = wr.load[width=4](b * 4)
            var part = Float32(0)
            comptime for k in range(4):
                var xv = x.load[width=8](b * 32 + k * 8)
                comptime for e in range(8):
                    var q = Int32((w4[k] >> UInt32(4 * e)) & 15) ^ 8
                    part += Float32(q - 8) * xv[e]
            acc += part * sr[b // 2].cast[DType.float32]()
    return acc


@always_inline
def group_sum[LOG: Int](v: Float32) -> Float32:
    """The sum over each aligned group of 2^LOG lanes."""
    var s = v
    comptime for st in range(LOG):
        s += shuffle_xor(s, UInt32((1 << LOG) >> (st + 1)))
    return s


def gemv_r[LOG: Int, EPI: Int](wq: U32, ws: F16, x: F32, y: F32, cols: Int32, rows: Int32, cap: Float32):
    """Y[r] = W[r] . x, int4 W, 2^LOG lanes a row; EPI 1: Gemma's soft-cap of it (the head); EPI 2: y[r] += it."""
    comptime L = 1 << LOG
    var t = Int(thread_idx.x)
    var r = Int(block_idx.x) * (64 // L) + t // L
    var u = t % L
    var s = group_sum[LOG](dot16[L](wq, ws, min(r, Int(rows) - 1), Int(cols), x, u))
    if u == 0 and r < Int(rows):
        comptime if EPI == 1:
            y[r] = softcap(s, cap)
        elif EPI == 2:
            y[r] += s
        else:
            y[r] = s


def gate_up_r[LOG: Int, SILU: Bool = False](wq: U32, ws: F16, x: F32, a: F32, cols: Int32, f: Int32):
    """The gate_up_gelu above for int4, 2^LOG lanes a row: 64 / 2^LOG values of j a workgroup (f a multiple).
    SILU: silu(gate) * up instead (Llama)."""
    comptime L = 1 << LOG
    var t = Int(thread_idx.x)
    var j = Int(block_idx.x) * (64 // L) + t // L
    var u = t % L
    var g = group_sum[LOG](dot16[L](wq, ws, j, Int(cols), x, u))
    var up = group_sum[LOG](dot16[L](wq, ws, Int(f) + j, Int(cols), x, u))
    if u == 0:
        comptime if SILU:
            a[j] = g / (1 + exp(-g)) * up
        else:
            a[j] = gelu_tanh(g) * up


def ple_gate_r[LOG: Int](wq: U32, ws: F16, x: F32, ple: F32, off: Int32, a: F32, cols: Int32):
    """The ple_gate above for int4, 2^LOG lanes a row (its 256 rows a multiple of 64 / 2^LOG)."""
    comptime L = 1 << LOG
    var t = Int(thread_idx.x)
    var r = Int(block_idx.x) * (64 // L) + t // L
    var u = t % L
    var s = group_sum[LOG](dot16[L](wq, ws, r, Int(cols), x, u))
    if u == 0:
        a[r] = gelu_tanh(s) * ple[Int(off) + r]


def ple_prep(proj: F32, raw: F32, w: F32, ple: F32, dscale: Float32):
    """The per-layer inputs of a token: for layer l (workgroup l), v = proj[l] * D^-0.5 (per_layer_model_projection's
    output, scaled), then (rmsnorm(v) * w + raw[l] * 16) / sqrt(2), raw being the token's per-layer embedding row."""
    var l = Int(block_idx.x)
    var t = Int(thread_idx.x)
    var v = SIMD[DType.float32, 4]()
    comptime for k in range(4):
        v[k] = proj[l * PL + t + 64 * k] * dscale
    var r = rsqrt(warp_sum((v * v).reduce_add()) / Float32(PL) + EPS)
    comptime for k in range(4):
        var i = l * PL + t + 64 * k
        ple[i] = (v[k] * r * w[t + 64 * k] + raw[i] * Float32(16)) * Float32(0.7071067811865476)


def rmsnorm(x: F32, w: F32, y: F32, n: Int32):
    """y = x / rms(x) * w (eps 1e-6), n a multiple of 64: one workgroup."""
    var lane = Int(thread_idx.x)
    var ss: Float32 = 0
    for j in range(lane, Int(n), 64):
        var v = x[j]
        ss += v * v
    var r = rsqrt(warp_sum(ss) / Float32(Int(n)) + EPS)
    for j in range(lane, Int(n), 64):
        y[j] = x[j] * r * w[j]


def start(xin: F32, x: F32, w: F32, xn: F32, n: Int32):
    """A step's first kernel: the residual stream x = the token's scaled embedding, and xn = rmsnorm(x) * w."""
    var lane = Int(thread_idx.x)
    var ss: Float32 = 0
    for j in range(lane, Int(n), 64):
        var v = xin[j]
        x[j] = v
        ss += v * v
    var r = rsqrt(warp_sum(ss) / Float32(Int(n)) + EPS)
    for j in range(lane, Int(n), 64):
        xn[j] = xin[j] * r * w[j]


def norm_add(x: F32, y: F32, w: F32, scale: F32, wn: F32, xn: F32, n: Int32, flags: Int32):
    """x = (x + rmsnorm(y) * w) [* scale[0] if flags & 1]; then [if flags & 2] xn = rmsnorm(x) * wn. One workgroup: a
    sub-layer's output norm and residual add, the layer scalar, and the next norm."""
    var lane = Int(thread_idx.x)
    var ss: Float32 = 0
    for j in range(lane, Int(n), 64):
        var v = y[j]
        ss += v * v
    var r = rsqrt(warp_sum(ss) / Float32(Int(n)) + EPS)
    var sc = scale[0] if (flags & 1) != 0 else Float32(1)
    var ss2: Float32 = 0
    for j in range(lane, Int(n), 64):
        var v = (x[j] + y[j] * r * w[j]) * sc
        x[j] = v
        ss2 += v * v
    if (flags & 2) != 0:
        var r2 = rsqrt(warp_sum(ss2) / Float32(Int(n)) + EPS)
        for j in range(lane, Int(n), 64):
            xn[j] = x[j] * r2 * wn[j]


def qk_norm_rope(qkv: F32, wq: F32, wk: F32, table: F32, kc: F32, vc: F32, pos: Int32, heads: Int32, kvh: Int32,
                 hd: Int32):
    """A workgroup a head of the fused q|k|v row: query heads 0 .. heads-1 (RMS norm with wq, RoPE, in place), key heads
    (RMS norm with wk, RoPE, into K cache row `pos`), value heads (RMS norm without a scale, into the V cache). A cache
    row is kvh * hd floats. Lane d holds elements d + 64 k of the head's first half and their partners hd / 2 later;
    the table row of `pos` holds cos | sin of the first half."""
    _qk_norm_rope(qkv, wq, wk, table, kc, vc, Int(pos), heads, kvh, hd, kc.bitcast[Float16](),
                  vc.bitcast[Float16]())  # unused (no fp16 copies)


def qk_norm_rope_d(qkv: F32, wq: F32, wk: F32, table: F32, kc: F32, vc: F32, pos: I32, heads: Int32, kvh: Int32,
                   hd: Int32):
    """qk_norm_rope at the position in pos[0] (device memory: a recorded decode step's position)."""
    _qk_norm_rope(qkv, wq, wk, table, kc, vc, Int(pos[0]), heads, kvh, hd, kc.bitcast[Float16](),
                  vc.bitcast[Float16]())  # unused (no fp16 copies)


def qk_norm_rope_h(qkv: F32, wq: F32, wk: F32, table: F32, kc: F32, vc: F32, kh: F16, vh: F16, pos: Int32,
                   heads: Int32, kvh: Int32, hd: Int32):
    """qk_norm_rope, also writing the K and V rows into fp16 copies of the caches (kh, vh) for dattn_split16."""
    _qk_norm_rope[True](qkv, wq, wk, table, kc, vc, Int(pos), heads, kvh, hd, kh, vh)


def qk_norm_rope_hd(qkv: F32, wq: F32, wk: F32, table: F32, kc: F32, vc: F32, kh: F16, vh: F16, pos: I32,
                    heads: Int32, kvh: Int32, hd: Int32):
    _qk_norm_rope[True](qkv, wq, wk, table, kc, vc, Int(pos[0]), heads, kvh, hd, kh, vh)


@always_inline
def _qk_norm_rope[H16: Bool = False](qkv: F32, wq: F32, wk: F32, table: F32, kc: F32, vc: F32, p: Int, heads: Int32,
                                    kvh: Int32, hd: Int32, kh: F16, vh: F16):
    var h = Int(block_idx.x)
    var d = Int(thread_idx.x)
    var n = Int(hd)
    var half = n // 2
    var nh = Int(heads)
    var kv = Int(kvh)
    var row = Int(kvh) * n
    var base = h * n
    var ss: Float32 = 0
    for e in range(d, half, 64):
        var a = qkv[base + e]
        var b = qkv[base + e + half]
        ss += a * a + b * b
    var r = rsqrt(warp_sum(ss) / Float32(n) + EPS)
    if h >= nh + kv:
        var at = p * row + (h - nh - kv) * n
        var dst = vc + at
        for e in range(d, half, 64):
            var a = qkv[base + e] * r
            var b = qkv[base + e + half] * r
            dst[e] = a
            dst[e + half] = b
            comptime if H16:
                vh[at + e] = a.cast[DType.float16]()
                vh[at + e + half] = b.cast[DType.float16]()
        return
    var w = wq if h < nh else wk
    var at = p * row + (h - nh) * n
    var dst = (qkv + base) if h < nh else (kc + at)
    for e in range(d, half, 64):
        var a = qkv[base + e] * r * w[e]
        var b = qkv[base + e + half] * r * w[e + half]
        var c = table[p * n + e]
        var s = table[p * n + half + e]
        var lo = a * c - b * s
        var hi = b * c + a * s
        dst[e] = lo
        dst[e + half] = hi
        comptime if H16:
            if h >= nh:
                kh[at + e] = lo.cast[DType.float16]()
                kh[at + e + half] = hi.cast[DType.float16]()


def attn_scores[NQ: Int](q: F32, kc: F32, y: F32, pos: Int32, first: Int32, kvh: Int32, hd: Int32, capacity: Int32):
    """q . k (scale 1) for cached positions first .. pos: a thread per KV head g and position t computes the NQ query
    heads g NQ .. g NQ + NQ - 1 that share it, so each cached K row is read once. Head h's scores at
    y[h capacity + t]."""
    _attn_scores[NQ](q, kc, y, Int(pos), Int(first), kvh, hd, capacity)


def attn_scores_d[NQ: Int](q: F32, kc: F32, y: F32, pos: I32, window: Int32, kvh: Int32, hd: Int32, capacity: Int32):
    """attn_scores at the position in pos[0], over its window (window 0: every position): the grid covers the longest
    span (kvh * window or kvh * capacity threads), and threads past this step's span do nothing."""
    var p = Int(pos[0])
    _attn_scores[NQ](q, kc, y, p, max(0, p - Int(window) + 1) if window > 0 else 0, kvh, hd, capacity)


@always_inline
def _attn_scores[NQ: Int](q: F32, kc: F32, y: F32, pos: Int, first: Int, kvh: Int32, hd: Int32, capacity: Int32):
    var i = global_idx.x
    var length = pos - first + 1
    var n = Int(hd)
    if i < Int(kvh) * length:
        var g = i // length
        var t = first + i % length
        var k = kc + (t * Int(kvh) * n + g * n)
        var qg = q + g * NQ * n
        var acc = SIMD[DType.float32, NQ](0)
        for d in range(0, n, 4):
            var kv = k.load[width=4](d)
            comptime for j in range(NQ):
                acc[j] += (qg.load[width=4](j * n + d) * kv).reduce_add()
        comptime for j in range(NQ):
            y[(NQ * g + j) * Int(capacity) + t] = acc[j]


def attn_values(scores: F32, vc: F32, y: F32, pos: Int32, first: Int32, nq: Int32, kvh: Int32, hd: Int32,
                capacity: Int32):
    """softmax(scores[first .. pos]) V for 64 of a query head's dimensions a workgroup (hd / 64 a head; query head h
    reads KV head h / nq)."""
    _attn_values(scores, vc, y, Int(pos), Int(first), nq, kvh, hd, capacity)


def attn_values_d(scores: F32, vc: F32, y: F32, pos: I32, window: Int32, nq: Int32, kvh: Int32, hd: Int32,
                  capacity: Int32):
    """attn_values at the position in pos[0], over its window (window 0: every position)."""
    var p = Int(pos[0])
    _attn_values(scores, vc, y, p, max(0, p - Int(window) + 1) if window > 0 else 0, nq, kvh, hd, capacity)


@always_inline
def _attn_values(scores: F32, vc: F32, y: F32, pos: Int, first: Int, nq: Int32, kvh: Int32, hd: Int32,
                 capacity: Int32):
    var sp = stack_allocation[64, Float32, address_space=AddressSpace.SHARED]()
    var lane = Int(thread_idx.x)
    var n = Int(hd)
    var chunks = n // 64
    var h = Int(block_idx.x) // chunks
    var d = (Int(block_idx.x) % chunks) * 64 + lane
    var f = first
    var cnt = pos - f + 1
    var s = scores + (h * Int(capacity) + f)
    var highest: Float32 = -3.402823e38
    for t0 in range(0, cnt, 64):
        if t0 + lane < cnt:
            highest = max(highest, s[t0 + lane])
    sp[lane] = highest
    barrier()
    comptime for stage in range(6):
        if lane < 32 >> stage:
            sp[lane] = max(sp[lane], sp[lane + (32 >> stage)])
        barrier()
    highest = sp[0]
    barrier()
    var row = Int(kvh) * n
    var v = vc + (f * row + (h // Int(nq)) * n + d)
    var total: Float32 = 0
    var value: Float32 = 0
    for t0 in range(0, cnt, 64):
        sp[lane] = exp(s[t0 + lane] - highest) if t0 + lane < cnt else 0
        barrier()
        for k in range(min(64, cnt - t0)):
            var p = sp[k]
            total += p
            value += p * v[(t0 + k) * row]
        barrier()
    y[h * n + d] = value / total

# ---- decode attention split over chunks of positions (flash decoding) ------------------------------------------------
# attn_scores + attn_values above give each query head's 64-dimension slice its own workgroup, and each of those runs
# the whole span: at a 4,096-token context that is 64 workgroups a full layer, each walking 4,096 positions, with the
# softmax done 8 times a head. Here a workgroup takes DCH positions of one KV head for all its query heads (K and V
# read once), and dattn_merge combines the chunks' partial outputs (as ../../llama/kernels/lg.mojo's attn_split).

comptime DCH = 32  # positions a workgroup
comptime DNEG = Float32(-3.0e38)


def dattn_split[HD: Int, NQ: Int](q: F32, kc: F32, vc: F32, po: F32, pml: F32, pos: Int32, window: Int32, kvh: Int32,
                                  capacity: Int32):
    """Part 1: workgroup (c, g) takes KV head g's positions in chunk first / DCH + c (those in first .. pos; window 0:
    first = 0) for its NQ query heads: scores (scale 1), the chunk's softmax, P V. Each head's unnormalized output to
    po[(h capacity / DCH + chunk) HD ..], its (max, sum) to pml. Grid: (chunks of the span, kvh), block 64."""
    _dattn_split[HD, NQ, DType.float32](q, kc, vc, po, pml, Int(pos), window, kvh, capacity)


def dattn_split_d[HD: Int, NQ: Int](q: F32, kc: F32, vc: F32, po: F32, pml: F32, pos: I32, window: Int32, kvh: Int32,
                                    capacity: Int32):
    """dattn_split at the position in pos[0]: the grid covers the longest span; chunks past it do nothing."""
    _dattn_split[HD, NQ, DType.float32](q, kc, vc, po, pml, Int(pos[0]), window, kvh, capacity)


def dattn_split16[HD: Int, NQ: Int](q: F32, kc: F16, vc: F16, po: F32, pml: F32, pos: Int32, window: Int32,
                                    kvh: Int32, capacity: Int32):
    """dattn_split over the fp16 copies of the caches (half the bytes)."""
    _dattn_split[HD, NQ, DType.float16](q, kc, vc, po, pml, Int(pos), window, kvh, capacity)


def dattn_split16_d[HD: Int, NQ: Int](q: F32, kc: F16, vc: F16, po: F32, pml: F32, pos: I32, window: Int32,
                                      kvh: Int32, capacity: Int32):
    _dattn_split[HD, NQ, DType.float16](q, kc, vc, po, pml, Int(pos[0]), window, kvh, capacity)


@always_inline
def _dattn_split[HD: Int, NQ: Int, KT: DType](q: F32, kc: UnsafePointer[Scalar[KT], MutAnyOrigin],
                                              vc: UnsafePointer[Scalar[KT], MutAnyOrigin], po: F32, pml: F32,
                                              pos: Int, window: Int32, kvh: Int32, capacity: Int32):
    comptime LPP = 64 // DCH  # lanes a position for the scores
    comptime SPAN = HD // LPP  # the dimensions a lane takes there
    comptime VW = HD // 64  # P V: dimensions a lane
    var first = max(0, pos - Int(window) + 1) if Int(window) > 0 else 0
    var c = first // DCH + Int(block_idx.x)
    if c * DCH > pos:
        return
    var g = Int(block_idx.y)
    var t = Int(thread_idx.x)
    var row = Int(kvh) * HD
    var qs = stack_allocation[NQ * HD, Float32, address_space=AddressSpace.SHARED]()
    var ps = stack_allocation[NQ * DCH, Float32, address_space=AddressSpace.SHARED]()
    var qg = q + g * NQ * HD
    for i in range(t, NQ * HD, 64):
        qs[i] = qg[i]
    barrier()
    var k = t // LPP
    var e = t % LPP
    var p = c * DCH + k
    var valid = p >= first and p <= pos
    var kr = kc + (min(max(p, first), pos) * row + g * HD + e * SPAN)
    var acc = SIMD[DType.float32, NQ](0)
    for d in range(0, SPAN, 8):
        var kv = kr.load[width=8](d).cast[DType.float32]()
        comptime for j in range(NQ):
            acc[j] += (qs.load[width=8](j * HD + e * SPAN + d) * kv).reduce_add()
    var ms = SIMD[DType.float32, NQ](0)
    var ls = SIMD[DType.float32, NQ](0)
    comptime for j in range(NQ):
        var sj = acc[j]
        comptime for st in range(6):
            comptime if (1 << st) < LPP:
                sj += shuffle_xor(sj, UInt32(1 << st))
        var v = sj if valid else DNEG
        var m = v
        comptime for st in range(6):
            m = max(m, shuffle_xor(m, UInt32(32 >> st)))
        var w = exp(v - m) if valid else Float32(0)
        var l = w if e == 0 else Float32(0)
        comptime for st in range(6):
            l += shuffle_xor(l, UInt32(32 >> st))
        if e == 0:
            ps[j * DCH + k] = w
        ms[j] = m
        ls[j] = l
    barrier()
    var lo = max(first - c * DCH, 0)
    var hi = min(pos - c * DCH + 1, DCH)
    var out = Array[SIMD[DType.float32, VW], NQ](fill=SIMD[DType.float32, VW](0))
    var vr = vc + (g * HD + VW * t)
    for kk in range(lo, hi):
        var vv = vr.load[width=VW]((c * DCH + kk) * row).cast[DType.float32]()
        comptime for j in range(NQ):
            out[j] += ps[j * DCH + kk] * vv
    var slots = Int(capacity) // DCH
    comptime for j in range(NQ):
        var h = g * NQ + j
        po.store((h * slots + c) * HD + VW * t, out[j])
        if t == 0:
            pml[(h * slots + c) * 2] = ms[j]
            pml[(h * slots + c) * 2 + 1] = ls[j]


def dattn_merge[HD: Int](po: F32, pml: F32, y: F32, pos: Int32, window: Int32, capacity: Int32):
    """Part 2: head block_idx.x's output y[h HD ..] from dattn_split's chunks, each rescaled to the largest max.
    Grid: heads, block 64."""
    _dattn_merge[HD](po, pml, y, Int(pos), window, capacity)


def dattn_merge_d[HD: Int](po: F32, pml: F32, y: F32, pos: I32, window: Int32, capacity: Int32):
    _dattn_merge[HD](po, pml, y, Int(pos[0]), window, capacity)


@always_inline
def _dattn_merge[HD: Int](po: F32, pml: F32, y: F32, pos: Int, window: Int32, capacity: Int32):
    comptime VW = HD // 64
    var h = Int(block_idx.x)
    var t = Int(thread_idx.x)
    var first = max(0, pos - Int(window) + 1) if Int(window) > 0 else 0
    var base = h * (Int(capacity) // DCH)
    var m = DNEG
    for c in range(first // DCH, pos // DCH + 1):
        m = max(m, pml[(base + c) * 2])
    var l = Float32(0)
    var acc = SIMD[DType.float32, VW](0)
    for c in range(first // DCH, pos // DCH + 1):
        var f = exp(pml[(base + c) * 2] - m)
        l += pml[(base + c) * 2 + 1] * f
        acc += po.load[width=VW]((base + c) * HD + t * VW) * f
    y.store(h * HD + t * VW, acc / l)


def to_h_rows(src: F32, dst: F16, start: Int32, n: Int32):
    """dst[start + e] = fp16(src[start + e]) for e < n: prefill's cache rows into the fp16 copies."""
    var e = global_idx.x
    if e < Int(n):
        dst[Int(start) + e] = src[Int(start) + e].cast[DType.float16]()


def argmax(logits: F32, n: Int32, dst: I32, slot: Int32):
    """Greedy: the index of the largest logit (the lowest among equals) into dst[slot]. One 256-thread workgroup."""
    var sv = stack_allocation[256, Float32, address_space=AddressSpace.SHARED]()
    var si = stack_allocation[256, Int32, address_space=AddressSpace.SHARED]()
    var t = Int(thread_idx.x)
    var best: Float32 = -3.402823e38
    var bi = Int32(0)
    for j in range(t, Int(n), 256):
        var v = logits[j]
        if v > best:
            best = v
            bi = Int32(j)
    sv[t] = best
    si[t] = bi
    barrier()
    comptime for stage in range(8):
        if t < 128 >> stage:
            var o = t + (128 >> stage)
            if sv[o] > sv[t] or (sv[o] == sv[t] and si[o] < si[t]):
                sv[t] = sv[o]
                si[t] = si[o]
        barrier()
    if t == 0:
        dst[Int(slot)] = si[0]


# ---- prefill: up to PMAX prompt rows at once, row t at position p0 + t --------------------------------------------
# The projections are llama/kernels/prefill's p_gemm_q4 (cooperative matrices, fp32, rows padded to 128); these are the
# row kernels around them.


def p_ple_prep(proj: F32, raw: F32, w: F32, ple: F32, dscale: Float32, layers: Int32):
    """ple_prep for layer l (block x) of row t (block y)."""
    var l = Int(block_idx.x)
    var off = Int(block_idx.y) * Int(layers) * PL
    var t = Int(thread_idx.x)
    var v = SIMD[DType.float32, 4]()
    comptime for k in range(4):
        v[k] = proj[off + l * PL + t + 64 * k] * dscale
    var r = rsqrt(warp_sum((v * v).reduce_add()) / Float32(PL) + EPS)
    comptime for k in range(4):
        var i = off + l * PL + t + 64 * k
        ple[i] = (v[k] * r * w[t + 64 * k] + raw[i] * Float32(16)) * Float32(0.7071067811865476)


def p_start(xin: F32, x: F32, w: F32, xn: F32, n: Int32):
    """start for row t (workgroup t)."""
    var o = Int(block_idx.x) * Int(n)
    var lane = Int(thread_idx.x)
    var ss: Float32 = 0
    for j in range(lane, Int(n), 64):
        var v = xin[o + j]
        x[o + j] = v
        ss += v * v
    var r = rsqrt(warp_sum(ss) / Float32(Int(n)) + EPS)
    for j in range(lane, Int(n), 64):
        xn[o + j] = xin[o + j] * r * w[j]


def p_norm_add(x: F32, y: F32, w: F32, scale: F32, wn: F32, xn: F32, n: Int32, flags: Int32):
    """norm_add for row t (workgroup t)."""
    var o = Int(block_idx.x) * Int(n)
    var lane = Int(thread_idx.x)
    var ss: Float32 = 0
    for j in range(lane, Int(n), 64):
        var v = y[o + j]
        ss += v * v
    var r = rsqrt(warp_sum(ss) / Float32(Int(n)) + EPS)
    var sc = scale[0] if (flags & 1) != 0 else Float32(1)
    var ss2: Float32 = 0
    for j in range(lane, Int(n), 64):
        var v = (x[o + j] + y[o + j] * r * w[j]) * sc
        x[o + j] = v
        ss2 += v * v
    if (flags & 2) != 0:
        var r2 = rsqrt(warp_sum(ss2) / Float32(Int(n)) + EPS)
        for j in range(lane, Int(n), 64):
            xn[o + j] = x[o + j] * r2 * wn[j]


def p_qk_norm_rope(qkv: F32, wq: F32, wk: F32, table: F32, kc: F32, vc: F32, p0: Int32, heads: Int32, kvh: Int32,
                   hd: Int32, stride: Int32):
    """qk_norm_rope for head h (block x) of row t (block y) at position p0 + t; rows of `stride` floats."""
    var h = Int(block_idx.x)
    var tr = Int(block_idx.y)
    var d = Int(thread_idx.x)
    var p = Int(p0) + tr
    var n = Int(hd)
    var half = n // 2
    var nh = Int(heads)
    var kv = Int(kvh)
    var row = kv * n
    var base = tr * Int(stride) + h * n
    var ss: Float32 = 0
    for e in range(d, half, 64):
        var a = qkv[base + e]
        var b = qkv[base + e + half]
        ss += a * a + b * b
    var r = rsqrt(warp_sum(ss) / Float32(n) + EPS)
    if h >= nh + kv:
        var dst = vc + (p * row + (h - nh - kv) * n)
        for e in range(d, half, 64):
            dst[e] = qkv[base + e] * r
            dst[e + half] = qkv[base + e + half] * r
        return
    var w = wq if h < nh else wk
    var dst = (qkv + base) if h < nh else (kc + (p * row + (h - nh) * n))
    for e in range(d, half, 64):
        var a = qkv[base + e] * r * w[e]
        var b = qkv[base + e + half] * r * w[e + half]
        var c = table[p * n + e]
        var s = table[p * n + half + e]
        dst[e] = a * c - b * s
        dst[e + half] = b * c + a * s


def p_gelu_mul(gu: F32, a: F32, f: Int32, count: Int32):
    """a[t, j] = gelu_tanh(gu[t, j]) * gu[t, f + j] for rows t < count: the fused gate|up product's rows of 2 f."""
    var i = global_idx.x
    var n = Int(f)
    if i < Int(count) * n:
        var t = i // n
        var j = i % n
        a[t * n + j] = gelu_tanh(gu[t * 2 * n + j]) * gu[t * 2 * n + n + j]


def p_ple_gate_mul(g: F32, ple: F32, off: Int32, a: F32, count: Int32, layers: Int32):
    """a[t, r] = gelu_tanh(g[t, r]) * ple[t, off + r], r < 256: the per-layer input gate of rows t < count."""
    var i = global_idx.x
    if i < Int(count) * PL:
        var t = i // PL
        var r = i % PL
        a[i] = gelu_tanh(g[i]) * ple[t * Int(layers) * PL + Int(off) + r]


# Prefill attention on the matrix units (qwen3/kernels/qwen3p.mojo's p_scores_mma, p_softmax and p_values_mma, for
# Gemma's heads of 256 and 512, grouped KV heads, the sliding window and batches that start at p0). For the 64 rows
# of a block, the keys run from the 64-aligned start of the block's first row's window to the end of its last row's
# 64: scores[row, h, key] for those keys (rows of `capacity` keys), then probabilities with zeros outside each row's
# own keys, then P V. Rows past `count` and keys past the prompt get probability 0; the V cache starts zeroed, so
# they add 0, never NaN.


@always_inline
def _key_lo(pa: Int, window: Int) -> Int:
    """The first key a 64-row block starting at position pa reads: its first row's window start, 64-aligned."""
    return (max(0, pa - window + 1) // 64) * 64 if window > 0 else 0


def p_scores_mma[HD: Int](qkv: F32, kc: F32, y: F32, p0: Int32, window: Int32, nq: Int32, kvh: Int32, stride: Int32,
                          heads: Int32, capacity: Int32):
    """S = Q K^T (scale 1) for head block_idx.y and the 64 rows from 64 block_idx.x, 64 keys a tile: Q from the
    q|k|v rows (`stride` floats apart), K read column-major from the cache (rows of kvh HD)."""
    var h = Int(block_idx.y)
    var i0 = Int(block_idx.x) * 64
    var pa = Int(p0) + i0
    var ld = Int(heads) * Int(capacity)
    var row = Int(kvh) * HD
    var g = h // Int(nq)
    var st = Int(stride)
    for j0 in range(_key_lo(pa, Int(window)), pa + 64, 64):
        var acc = CoopMatrix[DType.float32, 64, 64, ACCUMULATOR].zero()
        for k in range(0, HD, 8):  # the 840's fp32 product: 64 x 64 x 8
            var at = CoopMatrix[DType.float32, 64, 8, MATRIX_A].load(qkv.unsafe_offset(i0 * st + h * HD + k), st)
            var bt = CoopMatrix[DType.float32, 8, 64, MATRIX_B].load[row_major=False](
                kc.unsafe_offset(j0 * row + g * HD + k), row)
            acc = at.multiply_add(bt, acc)
        acc.store(y.unsafe_offset(i0 * ld + h * Int(capacity) + j0), ld)


def p_softmax(scores: F32, p0: Int32, count: Int32, window: Int32, heads: Int32, capacity: Int32):
    """Head block_idx.x's scores of row block_idx.y, in place, to probabilities over keys first .. p (p = p0 + row),
    and zeros for the rest of the keys its block reads. Padding rows (row >= count) get zeros only."""
    var sp = stack_allocation[64, Float32, address_space=AddressSpace.SHARED]()
    var lane = Int(thread_idx.x)
    var r = Int(block_idx.y)
    var s = scores + (r * Int(heads) * Int(capacity) + Int(block_idx.x) * Int(capacity))
    var w = Int(window)
    var p = Int(p0) + r
    var pa = Int(p0) + (r // 64) * 64
    var lo = _key_lo(pa, w)
    var first = max(0, p - w + 1) if w > 0 else 0
    var last = p if r < Int(count) else first - 1  # no keys for a padding row
    var highest: Float32 = -3.402823e38
    for t0 in range(first, last + 1, 64):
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
    for t0 in range(first, last + 1, 64):  # each lane rereads only what it wrote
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
    var inv = 1 / sp[0] if last >= first else Float32(0)
    for t0 in range(lo, pa + 64, 64):
        var t = t0 + lane
        s[t] = s[t] * inv if (t >= first and t <= last) else 0


def p_values_mma[HD: Int](pr: F32, vc: F32, y: F32, p0: Int32, window: Int32, nq: Int32, kvh: Int32, heads: Int32,
                          capacity: Int32):
    """Attention output for the 64 rows from 64 block_idx.x and columns 64 (block_idx.y % (HD / 64)) of head
    block_idx.y / (HD / 64): P V on the matrix units over the keys the block reads, V straight from the cache.
    Output rows of heads HD."""
    comptime C = HD // 64
    var h = Int(block_idx.y) // C
    var c = Int(block_idx.y) % C
    var i0 = Int(block_idx.x) * 64
    var pa = Int(p0) + i0
    var ld = Int(heads) * Int(capacity)
    var row = Int(kvh) * HD
    var g = h // Int(nq)
    var acc = CoopMatrix[DType.float32, 64, 64, ACCUMULATOR].zero()
    for t0 in range(_key_lo(pa, Int(window)), pa + 64, 8):  # the 840's fp32 product: 64 x 64 x 8
        var a = CoopMatrix[DType.float32, 64, 8, MATRIX_A].load(pr.unsafe_offset(i0 * ld + h * Int(capacity) + t0), ld)
        var b = CoopMatrix[DType.float32, 8, 64, MATRIX_B].load(vc.unsafe_offset(t0 * row + g * HD + c * 64), row)
        acc = a.multiply_add(b, acc)
    var oy = Int(heads) * HD
    acc.store(y.unsafe_offset(i0 * oy + h * HD + c * 64), oy)
