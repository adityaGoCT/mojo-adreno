# test85: pi0/kernels/p85.mojo's kernels on random data against CPU references, on the phone.
#   MODULAR_DRIVER_PLUGINS=vulkan@<dir>/libM_driver_vulkan.so test85   (TEST85=bench or probes: timings too)
from std.math import exp, sqrt
from std.os import getenv
from std.random import random_float64, seed
from std.time import perf_counter_ns
from max.gpu.host import DeviceBuffer, DeviceContext, Dim

import lkh
import p85


def rnd(n: Int, scale: Float64 = 1.0) -> List[Float32]:
    var v = List[Float32](length=n, fill=0)
    for i in range(n):
        v[i] = Float32((random_float64() * 2 - 1) * scale)
    return v^


def h16(v: List[Float32]) -> List[Float16]:
    var o = List[Float16](length=len(v), fill=0)
    for i in range(len(v)):
        o[i] = v[i].cast[DType.float16]()
    return o^


def up32(ctx: DeviceContext, v: List[Float32]) raises -> DeviceBuffer[DType.float32]:
    var b = ctx.enqueue_create_buffer[DType.float32](len(v))
    ctx.enqueue_copy(b, v.unsafe_ptr())
    return b


def up16(ctx: DeviceContext, v: List[Float16]) raises -> DeviceBuffer[DType.float16]:
    var b = ctx.enqueue_create_buffer[DType.float16](len(v))
    ctx.enqueue_copy(b, v.unsafe_ptr())
    return b


def get16(ctx: DeviceContext, b: DeviceBuffer[DType.float16], n: Int) raises -> List[Float32]:
    var h = List[Float16](length=n, fill=0)
    ctx.enqueue_copy(h.unsafe_ptr(), b.create_sub_buffer[DType.float16](0, n))
    ctx.synchronize()
    var o = List[Float32](length=n, fill=0)
    for i in range(n):
        o[i] = h[i].cast[DType.float32]()
    return o^


def get32(ctx: DeviceContext, b: DeviceBuffer[DType.float32], n: Int) raises -> List[Float32]:
    var h = List[Float32](length=n, fill=0)
    ctx.enqueue_copy(h.unsafe_ptr(), b.create_sub_buffer[DType.float32](0, n))
    ctx.synchronize()
    return h^


def report(name: String, got: List[Float32], want: List[Float32]):
    var err = 0.0
    var big = 0.0
    var at = 0
    for i in range(len(want)):
        var e = abs(Float64(got[i]) - Float64(want[i]))
        if e > err:
            err = e
            at = i
        big = max(big, abs(Float64(want[i])))
    print(name, ": max abs error", err, "at", at, "(got", got[at], "want", want[at], "); largest", big)


def unpack(xa: List[Float32], rows: Int, k: Int) -> List[Float32]:
    var o = List[Float32](length=rows * k, fill=0)
    for r in range(rows):
        for c in range(k):
            o[r * k + c] = xa[lkh.r_tile(r, c, k)]
    return o^


def main() raises:
    var ctx = DeviceContext(api="vulkan")
    print("device:", ctx.name())
    seed(7)

    # ---- projection: pack_x -> mm_part (1 and 2 chunks) -> finish (bias, residual) -----------------------------
    comptime R = 128
    comptime N = 192
    comptime K = 1152
    var x = rnd(R * K)
    var w = rnd(N * K, 0.05)
    var bias = rnd(N)
    var y0 = rnd(R * N)
    var xd = up32(ctx, x)
    var xa = ctx.enqueue_create_buffer[DType.float16](256 * 1152)
    var wd = up16(ctx, h16(w))
    var part = ctx.enqueue_create_buffer[DType.float16](2 * R * N)
    var bd = up32(ctx, bias)
    var yd = up32(ctx, y0)
    ctx.enqueue_function[lkh.pack_x](xd, xa.create_sub_buffer[DType.uint32](0, R * K // 2), Int32(K),
                                     Int32(R * K // 8), grid_dim=(R * K // 8 + 255) // 256, block_dim=256)
    var want = List[Float32](length=R * N, fill=0)
    for r in range(R):
        for c in range(N):
            var s = Float64(0)
            for j in range(K):
                s += Float64(x[r * K + j].cast[DType.float16]().cast[DType.float32]()) * Float64(
                    w[c * K + j].cast[DType.float16]().cast[DType.float32]())
            want[r * N + c] = Float32(s)
    var wq = wd.create_sub_buffer[DType.uint32](0, N * K // 2)
    ctx.enqueue_function[p85.mm_part[2, 1, 128]](xa, wq, part, Int32(N), Int32(K), Int32(R), Int32(K),
                                                 grid_dim=Dim(N // 64, R // 128, 1), block_dim=128)
    report("mm_part[2,1,128] 1 chunk", get16(ctx, part, R * N), want)
    ctx.enqueue_function[p85.mm_part[1, 1, 64]](xa, wq, part, Int32(N), Int32(K), Int32(R), Int32(K // 2),
                                                grid_dim=Dim(N // 64, R // 64, 2), block_dim=64)
    var p2 = get16(ctx, part, 2 * R * N)
    var sum2 = List[Float32](length=R * N, fill=0)
    for i in range(R * N):
        sum2[i] = p2[i] + p2[R * N + i]
    report("mm_part[1,1,64] 2 chunks", sum2, want)
    var part32 = ctx.enqueue_create_buffer[DType.float32](2 * R * N)
    ctx.enqueue_function[p85.mm_part[2, 1, 128, DType.float32]](xa, wq, part32, Int32(N), Int32(K), Int32(R), Int32(K),
                                                                grid_dim=Dim(N // 64, R // 128, 1), block_dim=128)
    report("mm_part[2,1,128] fp32 accumulator", get32(ctx, part32, R * N), want)
    ctx.enqueue_function[p85.finish[p85.NONE, True, True, False]](
        part, Int32(2), Int32(R), Int32(N), bd, yd, Int32(N), xa.create_sub_buffer[DType.uint32](0, 8), Int32(R),
        grid_dim=(R * N // 8 + 255) // 256, block_dim=256)
    var wres = List[Float32](length=R * N, fill=0)
    for r in range(R):
        for c in range(N):
            wres[r * N + c] = y0[r * N + c] + want[r * N + c] + bias[c]
    report("finish bias + residual (2 chunks)", get32(ctx, yd, R * N), wres)

    # ---- LayerNorm into R tiles and fp32 ---------------------------------------------------------------------
    comptime NR = 64
    var lx = rnd(NR * K, 3.0)
    var lw = rnd(K)
    var lb = rnd(K)
    var lxd = up32(ctx, lx)
    var lwd = up32(ctx, lw)
    var lbd = up32(ctx, lb)
    var ly = ctx.enqueue_create_buffer[DType.float32](NR * K)
    ctx.enqueue_function[p85.norm_pack[True, True]](lxd, lwd, lbd, xa.create_sub_buffer[DType.uint32](0, NR * K // 2),
                                                    ly, Int32(K), Float32(1e-6), grid_dim=NR, block_dim=64)
    var lwant = List[Float32](length=NR * K, fill=0)
    for r in range(NR):
        var m = Float64(0)
        for j in range(K):
            m += Float64(lx[r * K + j])
        m /= K
        var v = Float64(0)
        for j in range(K):
            v += (Float64(lx[r * K + j]) - m) ** 2
        var inv = 1 / sqrt(v / K + 1e-6)
        for j in range(K):
            lwant[r * K + j] = Float32((Float64(lx[r * K + j]) - m) * inv * Float64(lw[j]) + Float64(lb[j]))
    report("layernorm fp32", get32(ctx, ly, NR * K), lwant)
    report("layernorm R tiles", unpack(get16(ctx, xa, NR * K), NR, K), lwant)

    # ---- SigLIP attention: one image, 16 heads of 72 ----------------------------------------------------------
    comptime P = 256
    comptime VD = 1152
    var qkv = rnd(P * 3 * VD, 2.0)
    var qkvd = up32(ctx, qkv)
    var qv = ctx.enqueue_create_buffer[DType.float16](16 * P * 80)
    var kv = ctx.enqueue_create_buffer[DType.float16](16 * P * 80)
    var vt = ctx.enqueue_create_buffer[DType.float16](16 * 128 * P)
    for b in [qv, kv, vt]:
        ctx.enqueue_memset(b, Float16(0))
    var sc = ctx.enqueue_create_buffer[DType.float32](16 * P * P)
    var pr = ctx.enqueue_create_buffer[DType.float16](16 * P * P)
    var o = ctx.enqueue_create_buffer[DType.float32](P * 16 * 128)
    var lev = ctx.enqueue_create_buffer[DType.float32](P)
    var scale = Float32(1 / sqrt(72.0))
    ctx.enqueue_function[p85.vis_heads](qkvd, qv, kv, vt, grid_dim=P, block_dim=64)
    ctx.enqueue_function[p85.att_scores[80]](qv, kv, sc, Int32(P), Int32(P), Int32(P), grid_dim=Dim(4, 4, 16),
                                            block_dim=64)
    ctx.enqueue_function[p85.att_softmax[False]](sc, pr.create_sub_buffer[DType.uint32](0, 16 * P * P // 2), lev, lev,
                                                 Int32(P), Int32(P), Int32(P), scale, grid_dim=16 * P, block_dim=64)
    ctx.enqueue_function[p85.att_values[128]](pr, vt, o, Int32(P), Int32(P), Int32(P), Int32(128), Int32(P), Int32(P),
                                              Int32(16), Int32(128), Int32(16 * 128), grid_dim=Dim(4, 2, 16),
                                              block_dim=64)
    ctx.enqueue_function[p85.pack_heads](o, xa.create_sub_buffer[DType.uint32](0, P * VD // 2), Int32(16), Int32(72),
                                         Int32(128), Int32(P * VD // 8), grid_dim=(P * VD // 8 + 255) // 256,
                                         block_dim=256)
    var awant = List[Float32](length=P * VD, fill=0)
    var hq = List[Float64](length=P, fill=0)
    for h in range(16):
        for i in range(P):
            var mx = -1e300
            for j in range(P):
                var s = Float64(0)
                for d in range(72):
                    s += Float64(qkv[i * 3 * VD + h * 72 + d].cast[DType.float16]().cast[DType.float32]()) * Float64(
                        qkv[j * 3 * VD + VD + h * 72 + d].cast[DType.float16]().cast[DType.float32]())
                hq[j] = s * Float64(scale)
                mx = max(mx, hq[j])
            var tot = 0.0
            for j in range(P):
                hq[j] = exp(hq[j] - mx)
                tot += hq[j]
            for d in range(72):
                var acc = 0.0
                for j in range(P):
                    acc += hq[j] / tot * Float64(qkv[j * 3 * VD + 2 * VD + h * 72 + d])
                awant[i * VD + h * 72 + d] = Float32(acc)
    report("SigLIP attention (vis_heads .. pack_heads)", unpack(get16(ctx, xa, P * VD), P, VD), awant)
    fa_check(ctx)
    var extra = getenv("TEST85")  # bench: mm_rck tile shapes; probes: launch, store, attention-part and idle-row costs
    if extra == "bench":
        bench(ctx)
    elif extra == "probes":
        launch_probe(ctx)
        store_probe(ctx)
        att_parts(ctx)
        gu_live(ctx)
    print("done")


def fa_case[HDP: Int, HDV: Int, MASK: Bool](ctx: DeviceContext, name: String, bsz: Int, nq: Int, nk: Int,
                                            kstride: Int, vstride: Int, vld: Int, qr: Int, hb: Int, hdo: Int,
                                            ldo: Int, orows: Int, klev: List[Float32], qlev: List[Float32],
                                            scale: Float32, splits: Int, qmag: Float64) raises:
    """fa (splits key groups, att_combine when > 1) against att_scores / att_softmax / att_values on random q, k, v
    (q scaled by qmag: larger scores, more reference-max moves)."""
    var kb_n = (bsz if kstride else 1) * max(kstride, nk) * HDP
    var vb_n = (bsz if vstride else 1) * max(vstride, HDV) * vld
    var qd = up16(ctx, h16(rnd(bsz * nq * HDP, qmag)))
    var kd = up16(ctx, h16(rnd(kb_n, 1.0)))
    var vd = up16(ctx, h16(rnd(vb_n, 1.0)))
    var kl = up32(ctx, klev)
    var ql = up32(ctx, qlev)
    var sc = ctx.enqueue_create_buffer[DType.float32](bsz * nq * nk)
    var pr = ctx.enqueue_create_buffer[DType.float16](bsz * nq * nk)
    var o1 = ctx.enqueue_create_buffer[DType.float32](orows * ldo)
    var o2 = ctx.enqueue_create_buffer[DType.float32](orows * ldo)
    var op = ctx.enqueue_create_buffer[DType.float32](max(splits, 1) * bsz * nq * HDV)
    var ml = ctx.enqueue_create_buffer[DType.float32](max(splits, 1) * bsz * nq * 2)
    ctx.enqueue_memset(o1, Float32(0))
    ctx.enqueue_memset(o2, Float32(0))
    var a = (Int32(nq), Int32(nk), Int32(kstride), Int32(vstride), Int32(vld), Int32(qr), Int32(hb), Int32(hdo),
             Int32(ldo))
    var tiles = Int32(nk // 64 // splits)
    for rep in range(11):
        if rep == 1:
            ctx.synchronize()
        var t0 = now_ms()
        ctx.enqueue_function[p85.att_scores[HDP]](qd, kd, sc, a[0], a[1], a[2], grid_dim=Dim(nq // 64, nk // 64, bsz),
                                                  block_dim=64)
        ctx.enqueue_function[p85.att_softmax[MASK]](sc, pr.create_sub_buffer[DType.uint32](0, bsz * nq * nk // 2), kl,
                                                    ql, a[1], a[1], a[5], scale, grid_dim=bsz * nq, block_dim=64)
        ctx.enqueue_function[p85.att_values[HDV]](pr, vd, o1, a[0], a[1], a[1], a[3], a[4], a[5], a[6], a[7], a[8],
                                                  grid_dim=Dim(nq // 64, HDV // 64, bsz), block_dim=64)
    ctx.synchronize()
    var t1 = now_ms()
    for _ in range(10):
        if splits == 1:
            ctx.enqueue_function[p85.fa[HDP, HDV, MASK]](qd, kd, vd, o2, kl, ql, a[0], a[2], a[3], a[4], a[5], a[6],
                                                         a[7], a[8], scale, tiles, ml, grid_dim=Dim(nq // 64, 1, bsz),
                                                         block_dim=HDV)
        else:
            ctx.enqueue_function[p85.fa[HDP, HDV, MASK]](qd, kd, vd, op, kl, ql, a[0], a[2], a[3], a[4], a[5], a[6],
                                                         a[7], a[8], scale, tiles, ml,
                                                         grid_dim=Dim(nq // 64, splits, bsz), block_dim=HDV)
            ctx.enqueue_function[p85.att_combine[HDV]](op, ml, o2, Int32(splits), Int32(bsz * nq), a[0], a[5], a[6],
                                                       a[7], a[8], grid_dim=(bsz * nq * HDV // 4 + 255) // 256,
                                                       block_dim=256)
    ctx.synchronize()
    var t2 = now_ms()
    ctx.synchronize()
    var t3 = now_ms()
    for _ in range(10):
        ctx.enqueue_function[p85.att_scores[HDP]](qd, kd, sc, a[0], a[1], a[2], grid_dim=Dim(nq // 64, nk // 64, bsz),
                                                  block_dim=64)
        ctx.enqueue_function[p85.att_softmax[MASK]](sc, pr.create_sub_buffer[DType.uint32](0, bsz * nq * nk // 2), kl,
                                                    ql, a[1], a[1], a[5], scale, grid_dim=bsz * nq, block_dim=64)
        ctx.enqueue_function[p85.att_values[HDV]](pr, vd, o1, a[0], a[1], a[1], a[3], a[4], a[5], a[6], a[7], a[8],
                                                  grid_dim=Dim(nq // 64, HDV // 64, bsz), block_dim=64)
    ctx.synchronize()
    var t4 = now_ms()
    report(name + " (splits " + String(splits) + ", q x " + String(qmag) + "): fa vs the 3 kernels",
           get32(ctx, o2, orows * ldo), get32(ctx, o1, orows * ldo))
    print("   3 kernels", round((t4 - t3) / 10, 3), "ms, fa", round((t2 - t1) / 10, 3), "ms")


def fa_check(ctx: DeviceContext) raises:
    var none = List[Float32](length=1024, fill=0)
    for qm in [1.0, 6.0]:
        fa_case[80, 128, False](ctx, "SigLIP", 48, 256, 256, 256, 128, 256, 256, 16, 128, 16 * 128, 768, none, none,
                                Float32(1 / sqrt(72.0)), 1, qm)
    var kl = List[Float32](length=960, fill=1e30)
    var ql = List[Float32](length=896, fill=-1)
    for i in range(783):
        kl[i] = 0
        ql[i] = 0
    for qm in [0.1, 1.0]:
        fa_case[256, 256, True](ctx, "Gemma prefix", 1, 8 * 896, 896, 0, 0, 960, 896, 1, 256, 2048, 896, kl, ql,
                                Float32(1), 1, qm)
    var ql2 = List[Float32](length=64, fill=-1)
    for i in range(64):
        if i < 50:
            kl[896 + i] = 2
            ql2[i] = 2
        elif i == 50:
            kl[896 + i] = 1
            ql2[i] = 1
    for sp in [1, 3, 5, 15]:
        fa_case[256, 256, True](ctx, "expert", 1, 8 * 64, 960, 0, 0, 960, 64, 1, 256, 2048, 64, kl, ql2, Float32(1),
                                sp, 0.1)
    fa_case[256, 256, True](ctx, "expert", 1, 8 * 64, 960, 0, 0, 960, 64, 1, 256, 2048, 64, kl, ql2, Float32(1), 5,
                            1.0)


def launch_probe(ctx: DeviceContext) raises:
    """200 dependent tiny launches back to back: the GPU's cost of one launch (with the plugin's barrier), and of
    its workgroups."""
    var x = ctx.enqueue_create_buffer[DType.float32](1 << 22)
    ctx.enqueue_memset(x, Float32(0))
    comptime for T in [64, 256, 1024]:
        for threads in [4096, 65536, 262144, 1048576]:
            var wg = threads // T
            var best = 1e30
            for rep in range(4):
                ctx.synchronize()
                var t0 = now_ms()
                for _ in range(100):
                    ctx.enqueue_function[p85.touch[T]](x, Int32(threads), grid_dim=wg, block_dim=T)
                ctx.synchronize()
                if rep > 0:
                    best = min(best, (now_ms() - t0) / 100)
            print("launch probe:", wg, "workgroups of", T, "(", threads, "threads ):", round(best * 1000, 1),
                  "us a launch")


def store_probe(ctx: DeviceContext) raises:
    """768 workgroups each storing one 64 x 64 tile (ld 256): what an accumulator's store costs."""
    var s32 = ctx.enqueue_create_buffer[DType.float32](768 * 64 * 256)
    var s16 = ctx.enqueue_create_buffer[DType.float16](768 * 64 * 256)
    comptime for mode in range(4):
        var best = 1e30
        for rep in range(8):
            ctx.synchronize()
            var t0 = now_ms()
            for _ in range(10):
                ctx.enqueue_function[p85.store_test[mode]](s32, s16, Int32(256), grid_dim=768, block_dim=64)
            ctx.synchronize()
            if rep > 0:
                best = min(best, (now_ms() - t0) / 10)
        print("store probe", ["fp32 acc, fp32 store", "fp32 acc cast to fp16, store", "fp16 acc, fp16 store",
                              "fp32 via shared memory, 16-byte stores"][mode], ":", round(best, 3), "ms for 768 tiles")


def att_parts(ctx: DeviceContext) raises:
    """The expert's attention kernels one at a time (8 heads x 64 rows against 896 keys; 20 launches back to back)."""
    var nq = 8 * 64
    var nk = 896
    var qd = up16(ctx, h16(rnd(nq * 256, 0.1)))
    var kd = up16(ctx, h16(rnd(960 * 256, 1.0)))
    var vd = up16(ctx, h16(rnd(256 * 960, 1.0)))
    var lev = up32(ctx, List[Float32](length=1024, fill=0))
    var sc = ctx.enqueue_create_buffer[DType.float32](nq * nk)
    var pr = ctx.enqueue_create_buffer[DType.float16](nq * nk)
    var prw = pr.create_sub_buffer[DType.uint32](0, nq * nk // 2)
    var o = ctx.enqueue_create_buffer[DType.float32](64 * 2048)
    for kind in range(4):
        var best = 1e30
        for rep in range(6):
            ctx.synchronize()
            var t0 = now_ms()
            for _ in range(20):
                if kind == 0 or kind == 3:
                    ctx.enqueue_function[p85.att_scores[256]](qd, kd, sc, Int32(nq), Int32(nk), Int32(0),
                                                              grid_dim=Dim(nq // 64, nk // 64, 1), block_dim=64)
                if kind == 1 or kind == 3:
                    ctx.enqueue_function[p85.att_softmax[True]](sc, prw, lev, lev, Int32(nk), Int32(nk), Int32(64),
                                                                Float32(1), grid_dim=nq, block_dim=64)
                if kind == 2 or kind == 3:
                    ctx.enqueue_function[p85.att_values[256]](pr, vd, o, Int32(nq), Int32(nk), Int32(nk), Int32(0),
                                                              Int32(960), Int32(64), Int32(1), Int32(256), Int32(2048),
                                                              grid_dim=Dim(nq // 64, 4, 1), block_dim=64)
            ctx.synchronize()
            if rep > 0:
                best = min(best, (now_ms() - t0) / 20)
        print("expert", ["scores", "softmax", "values", "all three"][kind], round(best * 1000, 1), "us")


def tile16(w: List[Float32], n: Int, k: Int) -> List[Float16]:
    """W (n x k) in pack_x's R tiles: the B operand of p85.mm_rc."""
    var o = List[Float16](length=n * k, fill=0)
    for r in range(n):
        for c in range(k):
            o[lkh.r_tile(r, c, k)] = w[r * k + c].cast[DType.float16]()
    return o^


def rc_check(ctx: DeviceContext) raises:
    comptime R = 128
    comptime N = 256
    comptime K = 1152
    var x = rnd(R * K)
    var w = rnd(N * K, 0.05)
    var xd = up32(ctx, x)
    var xa = ctx.enqueue_create_buffer[DType.float16](R * K)
    ctx.enqueue_function[lkh.pack_x](xd, xa.create_sub_buffer[DType.uint32](0, R * K // 2), Int32(K),
                                     Int32(R * K // 8), grid_dim=(R * K // 8 + 255) // 256, block_dim=256)
    var wt = up16(ctx, tile16(w, N, K))
    var part = ctx.enqueue_create_buffer[DType.float32](2 * R * N)
    var want = List[Float32](length=R * N, fill=0)
    for r in range(R):
        for c in range(N):
            var acc = Float64(0)
            for j in range(K):
                acc += Float64(x[r * K + j].cast[DType.float16]().cast[DType.float32]()) * Float64(
                    w[c * K + j].cast[DType.float16]().cast[DType.float32]())
            want[r * N + c] = Float32(acc)
    ctx.enqueue_function[p85.mm_rc[2, 2]](xa, wt, part, Int32(N), Int32(K), Int32(R), Int32(K),
                                          grid_dim=Dim(N // 128, R // 128, 1), block_dim=256)
    report("mm_rc[2,2] fp32", get32(ctx, part, R * N), want)
    ctx.enqueue_function[p85.mm_rc[1, 1]](xa, wt, part, Int32(N), Int32(K), Int32(R), Int32(K // 2),
                                          grid_dim=Dim(N // 64, R // 64, 2), block_dim=64)
    var p2 = get32(ctx, part, 2 * R * N)
    for i in range(R * N):
        p2[i] += p2[R * N + i]
    report("mm_rc[1,1] fp32, 2 chunks", p2, want)


def race(ctx: DeviceContext) raises:
    """SigLIP's fc2 (768 x 1152 x 4352, fp32 accumulators) then the residual add, 20 times without host syncs
    between the launches: each repetition's y against the synced result."""
    comptime R = 768
    comptime N = 1152
    comptime K = 4352
    var x = rnd(R * K)
    var w = rnd(N * K, 0.02)
    var y0 = rnd(R * N, 10.0)
    var bias = rnd(N)
    var xd = up32(ctx, x)
    var xa = ctx.enqueue_create_buffer[DType.float16](R * K)
    var wd = up16(ctx, h16(w))
    var wq = wd.create_sub_buffer[DType.uint32](0, N * K // 2)
    var part = ctx.enqueue_create_buffer[DType.float32](R * N)
    var y0d = up32(ctx, y0)
    var y = ctx.enqueue_create_buffer[DType.float32](R * N)
    var bd = up32(ctx, bias)
    var xw = xa.create_sub_buffer[DType.uint32](0, R * K // 2)
    ctx.enqueue_function[lkh.pack_x](xd, xw, Int32(K), Int32(R * K // 8), grid_dim=(R * K // 8 + 255) // 256,
                                     block_dim=256)
    ctx.synchronize()
    ctx.enqueue_function[p85.mm_part[2, 1, 128, DType.float32]](xa, wq, part, Int32(N), Int32(K), Int32(R), Int32(K),
                                                                grid_dim=Dim(N // 64, R // 128, 1), block_dim=128)
    ctx.synchronize()
    var ph = get32(ctx, part, R * N)
    var want = List[Float32](length=R * N, fill=0)
    for i in range(R * N):
        want[i] = y0[i] + ph[i] + bias[i % N]
    for variant in range(4):
        var bad_reps = 0
        var bad_vals = 0
        for rep in range(20):
            ctx.enqueue_copy(y, y0d)
            if variant >= 1:
                ctx.enqueue_function[lkh.pack_x](xd, xw, Int32(K), Int32(R * K // 8),
                                                 grid_dim=(R * K // 8 + 255) // 256, block_dim=256)
            ctx.enqueue_function[p85.mm_part[2, 1, 128, DType.float32]](
                xa, wq, part, Int32(N), Int32(K), Int32(R), Int32(K), grid_dim=Dim(N // 64, R // 128, 1),
                block_dim=128)
            if variant == 2:
                ctx.synchronize()
            if variant == 3:
                ctx.enqueue_function[p85.finish[p85.NONE, True, True, False, DType.float32, 4]](
                    part, Int32(1), Int32(R), Int32(N), bd, y, Int32(N), xw, Int32(R),
                    grid_dim=(R * N // 4 + 255) // 256, block_dim=256)
            else:
                ctx.enqueue_function[p85.finish[p85.NONE, True, True, False, DType.float32]](
                    part, Int32(1), Int32(R), Int32(N), bd, y, Int32(N), xw, Int32(R),
                    grid_dim=(R * N // 8 + 255) // 256, block_dim=256)
            var pg = get32(ctx, part, R * N)
            var pbad = 0
            var first = -1
            for i in range(R * N):
                if pg[i] != ph[i]:
                    pbad += 1
                    if first < 0:
                        first = i
            if pbad > 0:
                print("   rep", rep, ": product differs in", pbad, "values; first at row", first // N, "col", first % N,
                      "(", pg[first], "vs", ph[first], ")")
            var got = get32(ctx, y, R * N)
            var nb = 0
            for i in range(R * N):
                if abs(got[i] - want[i]) > 1e-3 * (abs(want[i]) + 1):
                    if nb < 2 and rep < 1:
                        print("     bad: row", i // N, "col", i % N, "(i % 8 =", String(i % 8) + ", i % 32 =", String(i % 32) + ") got",
                              got[i], "want", want[i], "y0", y0[i], "product + bias", ph[i] + bias[i % N], "bias",
                              bias[i % N])
                    nb += 1
            if nb > 0:
                bad_reps += 1
                bad_vals += nb
        print("race test", ["copy, product, residual", "copy, pack, product, residual",
                            "copy, pack, product, SYNC, residual", "copy, product, 4-wide residual"][variant], ":", bad_reps, "of 20 repetitions wrong,",
              bad_vals, "values")


def now_ms() -> Float64:
    return Float64(perf_counter_ns()) / 1e6


def bench_one[WM: Int, WN: Int, AD: DType, K: Int, CH: Int](ctx: DeviceContext, xa: DeviceBuffer[DType.float16],
                                                              w: DeviceBuffer[DType.float16], p: DeviceBuffer[AD],
                                                              rows: Int, n: Int, name: String) raises:
    var best = 1e30
    var tot = 0.0
    for rep in range(12):
        ctx.synchronize()
        var t0 = now_ms()
        for _ in range(5):
            ctx.enqueue_function[p85.mm_rck[WM, WN, AD, K, K // CH]](xa, w, p, Int32(n), Int32(rows), Int32(rows),
                                                                    grid_dim=Dim(n // (64 * WN), rows // (64 * WM), CH),
                                                                    block_dim=64 * WM * WN)
        ctx.synchronize()
        if rep > 1:
            var dt = (now_ms() - t0) / 5
            best = min(best, dt)
            tot += dt
    print(name, rows, "x", n, "x", K, ": [", WM, WN, String(AD), "] chunks", CH, ":", round(best, 3), "ms best,",
          round(tot / 10, 3), "mean,", round(2.0 * Float64(rows * n * K) / best / 1e9, 2), "TFLOP/s")


def gu_live(ctx: DeviceContext) raises:
    """geglu_rc[2, 2048] at Gemma's gate|up (896 rows) computing all rows or the first 832, on random X and W, and on
    X with garbage (huge values) in rows 816 .. 895."""
    var xr = rnd(896 * 2048, 1.0)
    var xa = up16(ctx, h16(xr))
    var w = up16(ctx, h16(rnd(32768 * 2048, 0.05)))
    var xo = ctx.enqueue_create_buffer[DType.float16](896 * 16384)
    var xow = xo.create_sub_buffer[DType.uint32](0, 896 * 16384 // 2)
    for cs in range(4):
        var live = 896 if cs % 2 == 0 else 832
        if cs == 2:
            for i in range(816 * 2048, 896 * 2048):
                xr[i] = Float32(30000.0 if i % 2 == 0 else -30000.0)
            xa = up16(ctx, h16(xr))
        var best = 1e30
        var tot = 0.0
        for rep in range(8):
            ctx.synchronize()
            var t0 = now_ms()
            for _ in range(3):
                ctx.enqueue_function[p85.geglu_rc[2, 2048]](xa, w, xow, Int32(16384), Int32(live),
                                                            grid_dim=Dim(256, 7), block_dim=256)
            ctx.synchronize()
            if rep > 0:
                var dt = (now_ms() - t0) / 3
                best = min(best, dt)
                tot += dt
        print("gu", "random X" if cs < 2 else "rows 816.. huge", "live", live, ":", round(best, 3), "ms best,",
              round(tot / 7, 3), "mean")


def bench(ctx: DeviceContext) raises:
    """mm_rck at Gemma's down shape, 5 launches back to back per sample: tile shapes, accumulators, K chunks."""
    var xa = ctx.enqueue_create_buffer[DType.float16](896 * 16384)
    var w = ctx.enqueue_create_buffer[DType.float16](32768 * 2048)
    ctx.enqueue_memset(xa, Float16(0.01))
    ctx.enqueue_memset(w, Float16(0.01))
    var p32 = ctx.enqueue_create_buffer[DType.float32](4 * 896 * 2048)
    var p16 = ctx.enqueue_create_buffer[DType.float16](4 * 896 * 2048)
    comptime K = 16384
    bench_one[2, 2, DType.float16, K, 1](ctx, xa, w, p16, 896, 2048, "down")
    bench_one[2, 2, DType.float16, K, 2](ctx, xa, w, p16, 896, 2048, "down")
    bench_one[2, 2, DType.float16, K, 4](ctx, xa, w, p16, 896, 2048, "down")
    bench_one[2, 1, DType.float16, K, 1](ctx, xa, w, p16, 896, 2048, "down")
    bench_one[2, 2, DType.float32, K, 1](ctx, xa, w, p32, 896, 2048, "down")
    bench_one[2, 2, DType.float32, K, 2](ctx, xa, w, p32, 896, 2048, "down")
    bench_one[2, 2, DType.float32, K, 4](ctx, xa, w, p32, 896, 2048, "down")
    bench_one[2, 1, DType.float32, K, 1](ctx, xa, w, p32, 896, 2048, "down")
    bench_one[2, 1, DType.float32, K, 2](ctx, xa, w, p32, 896, 2048, "down")
    bench_one[1, 1, DType.float32, K, 1](ctx, xa, w, p32, 896, 2048, "down")
    bench_one[1, 1, DType.float32, K, 2](ctx, xa, w, p32, 896, 2048, "down")
    bench_one[1, 2, DType.float32, K, 1](ctx, xa, w, p32, 896, 2048, "down")
    bench_one[1, 1, DType.float32, 2048, 1](ctx, xa, w, p32, 896, 2560, "qkv")
    bench_one[2, 1, DType.float32, 2048, 1](ctx, xa, w, p32, 896, 2560, "qkv")
    bench_one[2, 2, DType.float32, 2048, 1](ctx, xa, w, p32, 896, 2560, "qkv")
    bench_one[2, 2, DType.float16, 2048, 1](ctx, xa, w, p16, 896, 2560, "qkv")
