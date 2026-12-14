# Microbenchmark of Gemma 4 E2B's decode matrix-vector products on the phone's Adreno: g4k's kernels (a 64-lane
# workgroup a row, a word of 8 weights a lane a step) against g4k.gemv_r and gate_up_r (R rows a workgroup, L = 64 / R
# lanes a row, a 16-byte block of 32 weights a lane a step, the row's sum by shuffle_xor), on E2B's int4 shapes.
# Each launch reads its own slice of a 448 MB pool, so no launch finds its weights in a cache; the GPU time of N
# launches in one submission
# comes from the driver plugin's VK_SERVER_PROFILE=1 line ("then waited X ms"), which run with
#
#   VK_SERVER_PROFILE=1 VK_SUBMIT_EVERY=100000 VK_BIG_LAUNCH=1000000000000 bench_gemv
#
# also prints a plain 16-byte read of the pool: the read ceiling. Before timing, each gemv_r form is checked against
# g4k's kernel on random weights.
from max.gpu import block_idx, global_idx, thread_idx
from max.gpu.host import DeviceBuffer, DeviceContext

import g4k

comptime F32 = UnsafePointer[Float32, MutAnyOrigin]
comptime F16 = UnsafePointer[Float16, MutAnyOrigin]
comptime U32 = UnsafePointer[UInt32, MutAnyOrigin]

comptime POOLW = 112 * 1024 * 1024  # words of int4 weights in the pool (448 MB)
comptime POOLS = 16 * 1024 * 1024  # fp16 scales
comptime RANDW = 8 * 1024 * 1024  # the pool's first words (and their scales) hold random values for the checks


def groups(n: Int, per: Int) -> Int:
    return (n + per - 1) // per


def read16(p: U32, dst: U32, per: Int32):
    """Each lane xors `per` 16-byte loads, 64 lanes apart: the read ceiling."""
    var t = Int(thread_idx.x)
    var base = Int(block_idx.x) * 64 * Int(per)
    var acc = SIMD[DType.uint32, 4](0)
    for k in range(Int(per)):
        acc ^= p.load[width=4]((base + k * 64 + t) * 4)
    if (acc[0] ^ acc[1] ^ acc[2] ^ acc[3]) == 0x12345:
        dst[t] = acc[0]


struct Bench:
    var ctx: DeviceContext
    var wq: DeviceBuffer[DType.uint32]
    var ws: DeviceBuffer[DType.float16]
    var x: DeviceBuffer[DType.float32]
    var y: DeviceBuffer[DType.float32]
    var y2: DeviceBuffer[DType.float32]

    def __init__(out self, ctx: DeviceContext) raises:
        self.ctx = ctx
        self.wq = ctx.enqueue_create_buffer[DType.uint32](POOLW)
        self.ws = ctx.enqueue_create_buffer[DType.float16](POOLS)
        self.x = ctx.enqueue_create_buffer[DType.float32](16384)
        self.y = ctx.enqueue_create_buffer[DType.float32](262144)
        self.y2 = ctx.enqueue_create_buffer[DType.float32](262144)
        self.wq.enqueue_fill(0x89ABCDEF)
        self.ws.enqueue_fill(Float16(0.01))
        var seed = UInt64(12345)
        var hw = List[UInt32](length=RANDW, fill=0)
        for i in range(RANDW):
            seed = seed * 6364136223846793005 + 1442695040888963407
            hw[i] = UInt32(seed >> 32)
        var hs = List[Float16](length=RANDW // 8, fill=0)
        for i in range(RANDW // 8):
            seed = seed * 6364136223846793005 + 1442695040888963407
            hs[i] = Float16(Float32(Int((seed >> 40) & 1023) + 64) * 2e-5)
        var hx = List[Float32](length=16384, fill=0)
        for i in range(16384):
            seed = seed * 6364136223846793005 + 1442695040888963407
            hx[i] = Float32(Int((seed >> 40) & 65535)) / 32768.0 - 1.0
        ctx.enqueue_copy(self.wq.create_sub_buffer[DType.uint32](0, RANDW), hw.unsafe_ptr())
        ctx.enqueue_copy(self.ws.create_sub_buffer[DType.float16](0, RANDW // 8), hs.unsafe_ptr())
        ctx.enqueue_copy(self.x, hx.unsafe_ptr())
        ctx.synchronize()

    def slot(self, i: Int, words: Int) -> Tuple[Int, Int]:
        """Launch i's weight and scale offsets: consecutive slices of the pool, 4 KB aligned, wrapping."""
        var region = groups(words, 1024) * 1024
        var n = max(1, (POOLW - RANDW) // region)
        var w = RANDW + (i % n) * region
        return (w, w // 8)

    def launch(self, kind: Int, log: Int, rows: Int, cols: Int, woff: Int, soff: Int, y: DeviceBuffer[DType.float32]) raises:
        """kind 0: plain gemv, 1: head (soft-cap), 2: gate/up + GELU (rows = 2 f). log 0: g4k's kernel."""
        var words = rows * cols // 8
        var wq = self.wq.create_sub_buffer[DType.uint32](woff, words)
        var ws = self.ws.create_sub_buffer[DType.float16](soff, words // 8)
        var ctx = self.ctx
        if log == 0:
            if kind == 0:
                ctx.enqueue_function[g4k.gemv[False]](wq, ws, self.x, y, Int32(cols), grid_dim=rows, block_dim=64)
            elif kind == 1:
                ctx.enqueue_function[g4k.head[False]](wq, ws, self.x, y, Int32(cols), Float32(30), grid_dim=rows,
                                                      block_dim=64)
            else:
                ctx.enqueue_function[g4k.gate_up_gelu[False]](wq, ws, self.x, y, Int32(cols), Int32(rows // 2),
                                                              grid_dim=rows // 2, block_dim=64)
            return
        comptime for LOG in range(1, 7):
            if log == LOG:
                comptime R = 64 >> LOG
                if kind == 2:
                    ctx.enqueue_function[g4k.gate_up_r[LOG]](wq, ws, self.x, y, Int32(cols), Int32(rows // 2),
                                                         grid_dim=groups(rows // 2, R), block_dim=64)
                elif kind == 1:
                    ctx.enqueue_function[g4k.gemv_r[LOG, 1]](wq, ws, self.x, y, Int32(cols), Int32(rows), Float32(30),
                                                         grid_dim=groups(rows, R), block_dim=64)
                else:
                    ctx.enqueue_function[g4k.gemv_r[LOG, 0]](wq, ws, self.x, y, Int32(cols), Int32(rows), Float32(30),
                                                         grid_dim=groups(rows, R), block_dim=64)

    def check(self, kind: Int, log: Int, rows: Int, cols: Int) raises -> Float32:
        """max |gemv_r - g4k| / max |g4k| on the random weights."""
        var n = rows // 2 if kind == 2 else rows
        self.launch(kind, 0, rows, cols, 0, 0, self.y)
        self.launch(kind, log, rows, cols, 0, 0, self.y2)
        var a = List[Float32](length=n, fill=0)
        var b = List[Float32](length=n, fill=0)
        self.ctx.enqueue_copy(a.unsafe_ptr(), self.y.create_sub_buffer[DType.float32](0, n))
        self.ctx.enqueue_copy(b.unsafe_ptr(), self.y2.create_sub_buffer[DType.float32](0, n))
        self.ctx.synchronize()
        var d = Float32(0)
        var m = Float32(0)
        for i in range(n):
            d = max(d, abs(a[i] - b[i]))
            m = max(m, abs(a[i]))
        return d / m

    def time(self, label: String, kind: Int, log: Int, rows: Int, cols: Int) raises:
        var words = rows * cols // 8
        var bytes = words * 4 + words // 8 * 2
        var n = max(4, min(2000, 400_000_000 // bytes))
        for i in range(2):
            var o = self.slot(i, words)
            self.launch(kind, log, rows, cols, o[0], o[1], self.y)
        self.ctx.synchronize()
        print("TIME", label, kind, log, rows, cols, n, bytes, flush=True)
        for i in range(n):
            var o = self.slot(i + 2, words)
            self.launch(kind, log, rows, cols, o[0], o[1], self.y)
        self.ctx.synchronize()


def main() raises:
    var ctx = DeviceContext()
    var b = Bench(ctx)
    # the read ceiling over the whole pool, 16 loads a lane
    var out = ctx.enqueue_create_buffer[DType.uint32](64)
    var per = 16
    var wg = POOLW // 4 // (64 * per)
    for _ in range(2):
        ctx.enqueue_function[read16](b.wq, out, Int32(per), grid_dim=wg, block_dim=64)
    ctx.synchronize()
    print("TIME read 9 0", POOLW // 4, 4, 8, POOLW * 4, flush=True)
    for _ in range(8):
        ctx.enqueue_function[read16](b.wq, out, Int32(per), grid_dim=wg, block_dim=64)
    ctx.synchronize()
    # (label, kind, rows, cols): E2B's shapes, kind 2's rows = 2 f (gate rows, then up rows)
    var labels: List[String] = ["gate_up f=12288", "gate_up f=6144", "head", "down 1536x12288", "down 1536x6144",
                                "o 1536x2048", "qkv 2560x1536", "q 2048x1536", "ple_proj 8960x1536", "pg 256x1536",
                                "pp 1536x256"]
    var kinds: List[Int] = [2, 2, 1, 0, 0, 0, 0, 0, 0, 0, 0]
    var rows: List[Int] = [24576, 12288, 262144, 1536, 1536, 1536, 2560, 2048, 8960, 256, 1536]
    var cols: List[Int] = [1536, 1536, 1536, 12288, 6144, 2048, 1536, 1536, 1536, 1536, 256]
    for s in range(len(labels)):
        var line = String("CHECK ") + labels[s] + ":"
        for log in range(1, 7):
            if cols[s] // 32 < (1 << log) or (kinds[s] == 2 and (rows[s] // 2) % (64 >> log) != 0):
                continue
            if kinds[s] == 1:  # the head's 262144 rows are past the random region; check the 2560-row shape
                line += " L" + String(1 << log) + " " + String(b.check(1, log, 2560, cols[s]))
            else:
                line += " L" + String(1 << log) + " " + String(b.check(kinds[s], log, rows[s], cols[s]))
        print(line, flush=True)
    for s in range(len(labels)):
        b.time(labels[s], kinds[s], 0, rows[s], cols[s])
        for log in range(1, 7):
            if cols[s] // 32 < (1 << log) or (kinds[s] == 2 and (rows[s] // 2) % (64 >> log) != 0):
                continue
            b.time(labels[s], kinds[s], log, rows[s], cols[s])
