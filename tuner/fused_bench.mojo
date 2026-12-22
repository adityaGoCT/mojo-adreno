# fused_bench: times the tilings of the fused prefill products on the Adreno 850's matrix units, the device side of
# tuner/fused.py. These are the kernels Llama's model3.layer_k and Gemma 4's prefill_w run (int4 weights in panels,
# dequantized in registers): o and down with the residual add (lkh.gemm_k_add), q|k|v with RoPE (gemm_k_rope), gate|up
# with SwiGLU (gemm_k_swiglu); mm, no epilogue (gemm_k: Gemma's o, down and per-layer projection), hkv, q|k|v with norms
# over heads of 256 (g85w.qkv_w), glu, gate|up with GELU, and pg, the per-layer gate (g85w.pleg_w).
#
#   MODULAR_DRIVER_PLUGINS=vulkan@<dir>/libM_driver_vulkan.so fused_bench <rounds> <max C> <rows,rows,..> <kind,n,k,h,kvh> ...
#
# kind: o, down, qkv, gu (n = 2 F), mm, hkv, glu (n = 2 F) or pg. A tiling is WM x WN subgroups of 64 threads a workgroup, each computing one 64 x 64
# tile of the product, so every tiling does the same arithmetic: each one's outputs must equal the reference tiling's bit
# for bit, or it is out. The reference (the tiling that fits every prompt length) is itself checked against llama's fp32
# kernel p_gemm_q4 for o, down and mm. Then `rounds` rounds over the tilings in turn, each round starting one further on, so
# heat and clock changes hit all of them alike; a timing is at least 15 ms of back-to-back launches over NW copies of
# the weights (a layer's weights are cold in a prefill, one copy would stay in the cache). Before each prompt length it
# waits until the GPU is at most <max C> with no thermal cap. Output:
#   RESULT <kind> <n> <k> <rows> <WM><WN> <median ms> <median of its time over the reference's in the same round> <TFLOP/s>
#   FAILED <kind> <n> <k> <rows> <WM><WN> <why>          REF <kind> <n> <k> <rows> <largest error / largest output>
from std.memory import bitcast
from std.sys import argv
from std.time import perf_counter_ns, sleep
from max.gpu.host import DeviceBuffer, DeviceContext, Dim

import g85w
import lg
import lkh
import p_gemm_q4

comptime GS = 64  # weights a scale
comptime HD = 128  # the head dim (Llama 3.2 3B's)
comptime NW = 4  # copies of the weights


def now_ms() -> Float64:
    return Float64(perf_counter_ns()) / 1e6


def groups(n: Int, k: Int) -> Int:
    return (n + k - 1) // k


def tilings(kind: String) -> List[Int]:
    """WM WN, the reference first."""
    if kind == "qkv":
        return [22, 11, 12, 21, 41, 42]
    if kind == "hkv":  # a head across
        return [14, 24]
    if kind == "gu" or kind == "glu":  # a gate column of subgroups and an up one
        return [22, 12, 42]
    return [21, 11, 12, 22, 14, 41, 24, 42]


def fits(t: Int, n: Int, rows: Int) -> Bool:
    return rows % (64 * (t // 10)) == 0 and n % (64 * (t % 10)) == 0


struct Bench(Movable):
    var ctx: DeviceContext
    var kind: String
    var n: Int
    var k: Int
    var h: Int
    var kvh: Int
    var rows: Int
    var wq: DeviceBuffer[DType.uint32]
    var ws: DeviceBuffer[DType.float16]
    var pw: List[DeviceBuffer[DType.uint32]]
    var ps: List[DeviceBuffer[DType.float16]]
    var x: DeviceBuffer[DType.float32]
    var xa: DeviceBuffer[DType.float16]
    var cs: DeviceBuffer[DType.float32]
    var sn: DeviceBuffer[DType.float32]
    var outs: List[DeviceBuffer[DType.uint32]]  # the kernel's outputs as words: y, ss | q, k, v tiles, K, V | xo
    var per: List[Int]  # words a row of each

    def __init__(out self, ctx: DeviceContext, kind: String, n: Int, k: Int, h: Int, kvh: Int, maxr: Int) raises:
        self.ctx = ctx
        self.kind = kind
        self.n = n
        self.k = k
        self.h = h
        self.kvh = kvh
        self.rows = maxr
        self.wq = ctx.enqueue_create_buffer[DType.uint32](n * k // 8)
        self.ws = ctx.enqueue_create_buffer[DType.float16](n * k // GS)
        self.pw = List[DeviceBuffer[DType.uint32]]()
        self.ps = List[DeviceBuffer[DType.float16]]()
        self.x = ctx.enqueue_create_buffer[DType.float32](maxr * k)
        self.xa = ctx.enqueue_create_buffer[DType.float16](maxr * k)
        var tab = maxr * HD // 2 if kind == "qkv" else (maxr * 256 if kind == "hkv" else 1)
        self.cs = ctx.enqueue_create_buffer[DType.float32](tab)
        self.sn = ctx.enqueue_create_buffer[DType.float32](tab)
        if kind == "qkv":
            self.per = [h * HD // 2, kvh * HD // 2, kvh * HD // 2, kvh * HD, kvh * HD]
        elif kind == "hkv":
            self.per = [h * 128, kvh * 128, kvh * 128, kvh * 128, kvh * 128]
        elif kind == "gu" or kind == "glu":
            self.per = [n // 4]
        elif kind == "mm" or kind == "pg":
            self.per = [n // 2]
        else:
            self.per = [n, n // 64]
        self.outs = List[DeviceBuffer[DType.uint32]]()
        for p in self.per:
            self.outs.append(ctx.enqueue_create_buffer[DType.uint32](maxr * p))
        # int4 words at random, scales in 2^-7 .. 2^-6, X and the RoPE tables +- 0.25 .. 0.5
        self.fill(self.wq, 1, 0xFFFFFFFF, 0)
        self.fill(self.ws.create_sub_buffer[DType.uint32](0, n * k // GS // 2), 2, 0x03FF03FF, 0x20002000)
        self.fill(self.x.create_sub_buffer[DType.uint32](0, maxr * k), 3, 0x807FFFFF, 0x3E800000)
        self.fill(self.cs.create_sub_buffer[DType.uint32](0, tab), 4, 0x807FFFFF, 0x3E800000)
        self.fill(self.sn.create_sub_buffer[DType.uint32](0, tab), 5, 0x807FFFFF, 0x3E800000)
        for _ in range(NW):
            var wp = ctx.enqueue_create_buffer[DType.uint32](n * k // 8)
            var sp = ctx.enqueue_create_buffer[DType.float16](n * k // GS)
            ctx.enqueue_function[lkh.repack_q4[4]](self.wq, self.ws, wp, sp, Int32(n), Int32(k), Int32(0), Int32(HD),
                                                  grid_dim=groups(n * k // 32, 256), block_dim=256)
            self.pw.append(wp)
            self.ps.append(sp)
        ctx.synchronize()

    def fill(self, b: DeviceBuffer[DType.uint32], seed: UInt32, mask: UInt32, bits: UInt32) raises:
        self.ctx.enqueue_function[lg.fill](b, Int32(len(b)), seed, mask, bits, grid_dim=groups(len(b), 256),
                                           block_dim=256)

    def shape(mut self, rows: Int) raises:
        self.rows = rows
        var c = rows * self.k // 8
        self.ctx.enqueue_function[lkh.pack_x](self.x, self.xa.create_sub_buffer[DType.uint32](0, rows * self.k // 2),
                                              Int32(self.k), Int32(c), grid_dim=groups(c, 256), block_dim=256)
        self.ctx.synchronize()

    def add[WM: Int, WN: Int](self, w: Int) raises:
        var y = self.outs[0].create_sub_buffer[DType.float32](0, self.rows * self.n)
        var ss = self.outs[1].create_sub_buffer[DType.float32](0, self.rows * (self.n // 64))
        self.ctx.enqueue_function[lkh.gemm_k_add[WM, WN, 32, 1, True, GS, lkh.Q4, 8, True, True]](
            self.xa, self.pw[w], self.ps[w], y, ss, Int32(self.n), Int32(self.k), Int32(self.rows),
            grid_dim=Dim(self.n // (64 * WN), self.rows // (64 * WM)), block_dim=64 * WM * WN)

    def rope[WM: Int, WN: Int](self, w: Int) raises:
        var kc = self.outs[3].create_sub_buffer[DType.float32](0, self.rows * self.per[3])
        var vc = self.outs[4].create_sub_buffer[DType.float32](0, self.rows * self.per[4])
        self.ctx.enqueue_function[lkh.gemm_k_rope[WM, WN, 32, HD=HD]](
            self.xa, self.pw[w], self.ps[w], self.outs[0], self.outs[1], self.outs[2], kc, vc, self.cs, self.sn,
            Int32(self.h), Int32(self.kvh), Int32(self.k), Int32(self.rows), Float32(0.08838834764831845),
            grid_dim=Dim(self.n // (64 * WN), self.rows // (64 * WM)), block_dim=64 * WM * WN)

    def mm[WM: Int, WN: Int](self, w: Int) raises:
        var y = self.outs[0].create_sub_buffer[DType.float16](0, self.rows * self.n)
        self.ctx.enqueue_function[lkh.gemm_k[WM, WN, 32, 1, True, GS, lkh.Q4, 8, True, True]](
            self.xa, self.pw[w], self.ps[w], y, Int32(self.n), Int32(self.k), Int32(self.rows),
            grid_dim=Dim(self.n // (64 * WN), self.rows // (64 * WM)), block_dim=64 * WM * WN)

    def pg[WM: Int, WN: Int](self, w: Int) raises:  # X's first 256 columns stand in for the per-layer inputs
        self.ctx.enqueue_function[g85w.pleg_w[WM, WN]](
            self.xa, self.pw[w], self.ps[w], self.xa, self.outs[0], Int32(0), Int32(self.k), Int32(self.rows),
            grid_dim=Dim(self.n // (64 * WN), self.rows // (64 * WM)), block_dim=64 * WM * WN)

    def hkv[WM: Int](self, w: Int) raises:  # the RoPE table's numbers stand in for the norms' weights too
        self.ctx.enqueue_function[g85w.qkv_w[WM, 256]](
            self.xa, self.pw[w], self.ps[w], self.outs[0], self.outs[1], self.outs[2], self.outs[3], self.outs[4],
            self.cs, self.sn, self.cs, Int32(self.h), Int32(self.kvh), Int32(self.k), Int32(self.rows),
            grid_dim=Dim(self.h + 2 * self.kvh, self.rows // (64 * WM)), block_dim=256 * WM)

    def swiglu[WM: Int, GELU: Bool](self, w: Int) raises:
        self.ctx.enqueue_function[lkh.gemm_k_swiglu[WM, 32, 1, True, REG=True, PANEL=True, GELU=GELU]](
            self.xa, self.pw[w], self.ps[w], self.outs[0], Int32(self.n // 2), Int32(self.k),
            grid_dim=Dim(self.n // 128, self.rows // (64 * WM)), block_dim=128 * WM)

    def launch(self, t: Int, w: Int) raises:
        if self.kind == "gu":
            if t == 12:
                self.swiglu[1, False](w)
            elif t == 22:
                self.swiglu[2, False](w)
            else:
                self.swiglu[4, False](w)
        elif self.kind == "glu":
            if t == 12:
                self.swiglu[1, True](w)
            elif t == 22:
                self.swiglu[2, True](w)
            else:
                self.swiglu[4, True](w)
        elif self.kind == "hkv":
            if t == 14:
                self.hkv[1](w)
            else:
                self.hkv[2](w)
        elif self.kind == "qkv":
            if t == 11:
                self.rope[1, 1](w)
            elif t == 12:
                self.rope[1, 2](w)
            elif t == 21:
                self.rope[2, 1](w)
            elif t == 22:
                self.rope[2, 2](w)
            elif t == 41:
                self.rope[4, 1](w)
            else:
                self.rope[4, 2](w)
        elif self.kind == "mm":
            if t == 11:
                self.mm[1, 1](w)
            elif t == 12:
                self.mm[1, 2](w)
            elif t == 21:
                self.mm[2, 1](w)
            elif t == 22:
                self.mm[2, 2](w)
            elif t == 14:
                self.mm[1, 4](w)
            elif t == 41:
                self.mm[4, 1](w)
            elif t == 24:
                self.mm[2, 4](w)
            else:
                self.mm[4, 2](w)
        elif self.kind == "pg":
            if t == 11:
                self.pg[1, 1](w)
            elif t == 12:
                self.pg[1, 2](w)
            elif t == 21:
                self.pg[2, 1](w)
            elif t == 22:
                self.pg[2, 2](w)
            elif t == 14:
                self.pg[1, 4](w)
            elif t == 41:
                self.pg[4, 1](w)
            elif t == 24:
                self.pg[2, 4](w)
            else:
                self.pg[4, 2](w)
        else:
            if t == 11:
                self.add[1, 1](w)
            elif t == 12:
                self.add[1, 2](w)
            elif t == 21:
                self.add[2, 1](w)
            elif t == 22:
                self.add[2, 2](w)
            elif t == 14:
                self.add[1, 4](w)
            elif t == 41:
                self.add[4, 1](w)
            elif t == 24:
                self.add[2, 4](w)
            else:
                self.add[4, 2](w)

    def run_once(self, t: Int) raises -> List[List[UInt32]]:
        """Every output of tiling t from zeroed buffers (o and down: y += the product), as words."""
        for b in self.outs:
            b.enqueue_fill(0)
        self.launch(t, 0)
        var got = List[List[UInt32]]()
        for i in range(len(self.outs)):
            var c = self.rows * self.per[i]
            var host = List[UInt32](length=c, fill=0)
            self.ctx.enqueue_copy(host.unsafe_ptr(), self.outs[i].create_sub_buffer[DType.uint32](0, c))
            self.ctx.synchronize()
            got.append(host^)
        return got^

    def reference_error(self, y: List[UInt32]) raises -> Float64:
        """o, down (fp32 y) and mm (fp16): the reference tiling's y against p_gemm_q4's (fp32 sums), largest error over
        largest output."""
        var c = self.rows * self.n
        var yr = self.ctx.enqueue_create_buffer[DType.float32](c)
        self.ctx.enqueue_function[p_gemm_q4.p_gemm_q4](self.wq, self.ws, self.x, yr, Int64(self.n), Int64(self.k),
                                                       grid_dim=Dim(self.n // 128, self.rows // 128), block_dim=256)
        var host = List[Float32](length=c, fill=0)
        self.ctx.enqueue_copy(host.unsafe_ptr(), yr)
        self.ctx.synchronize()
        var worst = Float32(0)
        var top = Float32(1e-30)
        for i in range(c):
            var v = (bitcast[DType.float16, 2](y[i // 2])[i % 2].cast[DType.float32]() if self.kind == "mm"
                     else bitcast[DType.float32](y[i]))
            var d = abs(v - host[i])
            if not (d <= 1e30):
                return 1e30
            worst = max(worst, d)
            top = max(top, abs(host[i]))
        return Float64(worst / top)

    def time(self, t: Int, reps: Int) raises -> Float64:
        var t0 = now_ms()
        for r in range(reps):
            self.launch(t, r % NW)
        self.ctx.synchronize()
        return (now_ms() - t0) / Float64(reps)


def median(v: List[Float64]) -> Float64:
    var s = v.copy()
    sort(s)
    return s[len(s) // 2] if len(s) % 2 == 1 else (s[len(s) // 2 - 1] + s[len(s) // 2]) / 2


def read_int(path: String) -> Int:
    try:
        return Int(String(open(path, "r").read().strip()))
    except:
        return -1


def cool(zone: String, maxc: Int) raises -> Int:
    """Waits (at most 5 minutes) for the GPU at <= maxc C and power level 0 allowed; its temperature in C."""
    for _ in range(300):
        var t = read_int(zone)
        if t < 0 or (t <= maxc * 1000 and read_int("/sys/class/kgsl/kgsl-3d0/thermal_pwrlevel") <= 0):
            return t // 1000
        sleep(1.0)
    print("still hot after 5 minutes")
    return read_int(zone) // 1000


def gpu_zone() -> String:
    for i in range(200):
        var z = "/sys/class/thermal/thermal_zone" + String(i)
        try:
            if String(open(z + "/type", "r").read().strip()) == "gpuss-0":
                return z + "/temp"
        except:
            pass
    return ""


def main() raises:
    var args = argv()
    var rounds = Int(args[1])
    var maxc = Int(args[2])
    var rowsl = List[Int]()
    var maxr = 0
    for s in String(args[3]).split(","):
        rowsl.append(Int(s))
        maxr = max(maxr, Int(s))
    var zone = gpu_zone()
    var ctx = DeviceContext(api="vulkan")
    print("device:", ctx.name())
    for a in range(4, len(args)):
        var f = String(args[a]).split(",")
        var kind = String(f[0])
        var n = Int(f[1])
        var k = Int(f[2])
        var b = Bench(ctx, kind, n, k, Int(f[3]), Int(f[4]), maxr)
        var ts = tilings(kind)
        var rf = ts[0]
        for t in ts:  # the pipelines (the driver compiles each at its first launch), at rows every tiling fits
            b.shape(256)
            b.launch(t, 0)
        ctx.synchronize()
        for rows in rowsl:
            var head = kind + " " + String(n) + " " + String(k) + " " + String(rows)
            b.shape(rows)
            var expect = b.run_once(rf)
            if kind == "o" or kind == "down" or kind == "mm":
                print("REF", head, b.reference_error(expect[0]))
            var ok = List[Int]()
            for t in ts:
                if not fits(t, n, rows):
                    continue
                if t != rf:
                    var got = b.run_once(t)
                    var bad = 0
                    var total = 0
                    for i in range(len(expect)):
                        total += len(expect[i])
                        for j in range(len(expect[i])):
                            bad += 1 if got[i][j] != expect[i][j] else 0
                    if bad:
                        print("FAILED", head, t, bad, "of", total, "output words differ from the reference tiling's")
                        continue
                ok.append(t)
            var temp = cool(zone, maxc)
            var ms0 = b.time(rf, NW)
            var reps = max(NW, min(128, Int(15 / max(ms0, 0.01)) + 1))
            for t in ok:
                _ = b.time(t, 2)
            var ms = List[List[Float64]]()
            var q = List[List[Float64]]()
            for _ in ok:
                ms.append(List[Float64]())
                q.append(List[Float64]())
            for r in range(rounds):
                var got = List[Float64](length=len(ok), fill=0)
                for i in range(len(ok)):
                    var at = (i + r) % len(ok)
                    got[at] = b.time(ok[at], reps)
                for i in range(len(ok)):
                    ms[i].append(got[i])
                    q[i].append(got[i] / got[0])
            var flop = 2.0 * Float64(rows) * Float64(n) * Float64(k)
            for i in range(len(ok)):
                var m = median(ms[i])
                print("RESULT", head, ok[i], round(m, 4), round(median(q[i]), 4), round(flop / m / 1e9, 2))
            print("SHAPE", head, ":", reps, "launches a timing, from", temp, "C to", read_int(zone) // 1000, "C")
