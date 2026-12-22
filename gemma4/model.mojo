# Gemma 4 E2B / E4B (google/gemma-4-E2B-it, -E4B-it) text decode as MAX DeviceContext launches of gemma4/kernels.
# One program for both: the sizes come from export.py's manifest. int4 or int8 projections and head (gemma4.bin, each
# matrix as export.py's storage picks), fp32 activations and KV cache. The token embedding and the per-layer
# embedding stay in the checkpoint's model.safetensors (bf16): the host reads a token's two rows from there and copies
# them to the GPU.
#
# Per token: the per-layer inputs (per_layer_model_projection of the scaled embedding, normed, plus the token's
# per-layer embedding row), then 35 (E2B) or 42 (E4B) layers of 12 launches, the soft-capped head and argmax. Layers
# past num_hidden_layers - num_kv_shared_layers compute no K and V: they attend over the cache of the last earlier
# layer of their type (sliding or full), which that layer filled earlier in the same step.
from std.collections import Dict
from std.ffi import OwnedDLHandle
from std.math import sqrt
from std.os import getenv
from std.memory import bitcast
from std.time import perf_counter_ns
from max.gpu.host import DeviceBuffer, DeviceContext, Dim

import g4k
import g85
import g85w
import k850_table
import lkh
import lk850
import p_gemm_q4
import p_gemm_q8

comptime PL = 256  # the per-layer input's width
comptime PMAX = 512  # prompt rows a prefill batch holds (a multiple of p_gemm_q4's 128)
comptime PAD = 128  # positions past the context that a padded prefill batch touches
# GEMMA4_GEMM=q: prefill projections on fp16 cooperative matrices (lfm2/kernels/lkh.mojo) instead of p_gemm_q4 /
# p_gemm_q8's fp32 ones: X packed into fp16 R tiles (pack_x), the int4 or int8 rows unpacked into fp16 shared memory
# inside the product (gemm_hq: 2 x 1 subgroups, 128 rows x 64 columns a workgroup), K in chunks of GCH whose fp16
# partial products are added in fp32 (sum_parts). The 840 rounds every partial sum of an fp16 product to fp16.
comptime GCH = 2048
comptime WHOLE = 4096  # the longest prompt prefill_w runs in one piece


def groups(n: Int, per: Int) -> Int:
    return (n + per - 1) // per


@fieldwise_init
struct LayerPlan(Copyable, Movable):
    var sliding: Bool
    var f: Int  # MLP width
    var src: Int  # the layer whose K/V cache this one reads (itself unless shared)
    var hd: Int  # head dim


struct Gemma4(Movable):
    var ctx: DeviceContext
    var D: Int
    var L: Int
    var H: Int
    var KVH: Int
    var V: Int
    var CAP: Int
    var WIN: Int
    var softcap: Float32
    var plan: List[LayerPlan]
    var checkpoint: String  # model.safetensors
    var embed_offset: Int
    var ple_offset: Int
    var words: Dict[String, DeviceBuffer[DType.uint32]]
    var halves: Dict[String, DeviceBuffer[DType.float16]]
    var floats: Dict[String, DeviceBuffer[DType.float32]]
    var int8: Dict[String, Bool]  # the matrices stored as int8 (the rest are int4)
    var bytes: Int
    var kc: Dict[Int, DeviceBuffer[DType.float32]]
    var vc: Dict[Int, DeviceBuffer[DType.float32]]
    var rope_s: DeviceBuffer[DType.float32]
    var rope_f: DeviceBuffer[DType.float32]
    var xin: DeviceBuffer[DType.float32]  # [CAP, D]: each position's scaled token embedding
    var plein: DeviceBuffer[DType.float32]  # [CAP, L * PL]: each position's per-layer embedding row
    var x: DeviceBuffer[DType.float32]
    var xn: DeviceBuffer[DType.float32]
    var qkv: DeviceBuffer[DType.float32]
    var att: DeviceBuffer[DType.float32]
    var tmp: DeviceBuffer[DType.float32]
    var act: DeviceBuffer[DType.float32]
    var proj: DeviceBuffer[DType.float32]
    var ple: DeviceBuffer[DType.float32]
    var pga: DeviceBuffer[DType.float32]
    var scores: DeviceBuffer[DType.float32]
    var dsplit: Bool  # decode attention on g4k.dattn_split / dattn_merge (GEMMA4_DATTN=old: attn_scores / attn_values)
    var kv16: Bool  # ... over fp16 copies of the K/V caches (GEMMA4_KV16=0: the fp32 caches)
    var k16: Dict[Int, DeviceBuffer[DType.float16]]  # each own-KV layer's K cache in fp16 (written with the fp32 one)
    var v16: Dict[Int, DeviceBuffer[DType.float16]]
    var po: DeviceBuffer[DType.float32]  # dattn_split's partial outputs: [heads][capacity / DCH][head dim]
    var pml: DeviceBuffer[DType.float32]  # and each chunk's (max, sum)
    var logits: DeviceBuffer[DType.float32]
    var tok: DeviceBuffer[DType.int32]
    # prefill: rows of up to PMAX tokens
    var px: DeviceBuffer[DType.float32]
    var pxn: DeviceBuffer[DType.float32]
    var pqkv: DeviceBuffer[DType.float32]
    var patt: DeviceBuffer[DType.float32]
    var ptmp: DeviceBuffer[DType.float32]
    var pgu: DeviceBuffer[DType.float32]
    var pa: DeviceBuffer[DType.float32]
    var pproj: DeviceBuffer[DType.float32]
    var pple: DeviceBuffer[DType.float32]
    var ppg: DeviceBuffer[DType.float32]
    var ppa: DeviceBuffer[DType.float32]
    var pscores: DeviceBuffer[DType.float32]  # [PMAX rows, H, CAP + PAD keys]
    var prof: Bool  # GEMMA4_PROFILE=1: prefill waits after each kind of launch and adds its time to times[kind]
    var times: Dict[String, Float64]
    var mark: Float64
    var gemmq: Bool  # GEMMA4_GEMM=q: prefill projections on lkh's fp16 cooperative matrices
    var shared0: Int  # the first layer that reads an earlier layer's K/V cache (L if none)
    var prune: Bool  # prefill runs layers shared0.. on the prompt's last row only (GEMMA4_PRUNE=0: on every row)
    var rows_r: Bool  # int4 matrix-vector products on g4k's gemv_r family (GEMMA4_GEMV=g4k: gemv, a row a workgroup)
    # decode() records one step and replays it (the driver plugin's M_driver_vulkan_graph_*; GEMMA4_GRAPH=0: off):
    # the step reads its token's rows from xin1 / raw1 and its position from dpos, which the host writes before each
    # replay; the position-dependent kernels are g4k's _d forms, with grids for the longest span.
    var graphs: Bool
    var lib: OwnedDLHandle  # the driver plugin (MODULAR_DRIVER_PLUGINS' path), for the graph calls
    var graph: Int  # the recorded step's id; 0 before the first decode(), -1 after it (the second records)
    var xin1: DeviceBuffer[DType.float32]
    var raw1: DeviceBuffer[DType.float32]
    var dpos: DeviceBuffer[DType.int32]
    var xa: DeviceBuffer[DType.float16]  # lkh's X: fp16 R tiles of up to PMAX rows of the widest k
    var part: DeviceBuffer[DType.float16]  # lkh's fp16 partial products, a K chunk each

    var pan: lk850.Panels  # the Adreno 850's int4 panels (lk850.make_panels; LKH_850=1)
    var gfa: Bool  # LKH_850=1 (LKH_GFA=0: off): the prompt's attention on fp16 matrix products (g85)
    var qh: DeviceBuffer[DType.float16]  # g85: the batch's q rows in fp16
    var ph: DeviceBuffer[DType.float16]  # g85: P in fp16, [row][head][CAP + PAD]
    # LKH_850=1 with int4 weights, unless GEMMA4_WHOLE=0: a prompt of up to WHOLE rows from position 0 in one piece on
    # g85w's fused kernels (prefill_w), from repack_q4's panels of the layers that run on every row
    var fused: Bool
    var wpan: lk850.Panels
    var wb: List[DeviceBuffer[DType.float16]]  # prefill_w's buffers
    var wrow: List[DeviceBuffer[DType.uint32]]  # upload_w's: the distinct tokens' embedding rows, per-layer rows
    var wat: DeviceBuffer[DType.int32]  # and each position's row number
    var kh: Dict[Int, DeviceBuffer[DType.float16]]  # g85: each own-KV layer's K cache in fp16
    var vth: Dict[Int, DeviceBuffer[DType.float16]]  # g85: and its V cache transposed

    def __init__(out self, ctx: DeviceContext, dir: String, checkpoint: String) raises:
        """dir: export.py's manifest.txt, rope tables and convert's gemma4.bin; checkpoint: model.safetensors."""
        self.ctx = ctx
        self.pan = lk850.Panels()
        self.wpan = lk850.Panels()
        self.wb = List[DeviceBuffer[DType.float16]]()
        self.wrow = List[DeviceBuffer[DType.uint32]]()
        self.wat = ctx.enqueue_create_buffer[DType.int32](1)
        self.fused = False
        self.checkpoint = checkpoint
        var lines = open(dir + "/manifest.txt", "r").read().splitlines()
        var head = lines[0].split(" ")
        if len(head) < 2 or head[0] != "gemma4":
            raise Error(dir + "/manifest.txt: not a gemma4 manifest")
        var cfg = Dict[String, String]()
        for i in range(2, len(head) - 1, 2):
            cfg[String(head[i])] = String(head[i + 1])
        self.D = Int(cfg["D"])
        self.L = Int(cfg["L"])
        self.H = Int(cfg["H"])
        self.KVH = Int(cfg["KVH"])
        self.V = Int(cfg["V"])
        self.CAP = Int(cfg["CAP"])
        self.WIN = Int(cfg["WINDOW"])
        self.softcap = Float32(Float64(cfg["SOFTCAP"]))
        self.plan = List[LayerPlan]()
        self.embed_offset = -1
        self.ple_offset = -1
        self.words = Dict[String, DeviceBuffer[DType.uint32]]()
        self.halves = Dict[String, DeviceBuffer[DType.float16]]()
        self.floats = Dict[String, DeviceBuffer[DType.float32]]()
        self.int8 = Dict[String, Bool]()
        self.bytes = 0
        self.kc = Dict[Int, DeviceBuffer[DType.float32]]()
        self.vc = Dict[Int, DeviceBuffer[DType.float32]]()
        var maxhd = 0
        var maxf = 0
        for i in range(1, len(lines)):
            var f = lines[i].split(" ")
            if f[0] == "layer":
                var lp = LayerPlan(f[2] == "sliding", Int(f[3]), Int(f[4]), Int(f[5]))
                maxhd = max(maxhd, lp.hd)
                maxf = max(maxf, lp.f)
                self.plan.append(lp^)
            elif f[0] == "table":
                if f[1] == "embed":
                    self.embed_offset = Int(f[2])
                else:
                    self.ple_offset = Int(f[2])
        if len(self.plan) != self.L or self.embed_offset < 0 or self.ple_offset < 0:
            raise Error("manifest.txt: layers or tables missing")
        self.shared0 = self.L
        for l in range(self.L - 1, -1, -1):
            if self.plan[l].src != l:
                self.shared0 = l
            else:
                break
        self.prune = getenv("GEMMA4_PRUNE") != "0"
        self.rows_r = getenv("GEMMA4_GEMV") != "g4k"
        self.graph = 0
        self.graphs = False
        self.lib = OwnedDLHandle()
        if getenv("GEMMA4_GRAPH") != "0":
            var spec = getenv("MODULAR_DRIVER_PLUGINS")
            var at = spec.find("@")
            if at >= 0:
                self.lib = OwnedDLHandle(String(spec[byte=at + 1:]))
                self.graphs = self.lib.check_symbol("M_driver_vulkan_graph_begin")
        self.dsplit = getenv("GEMMA4_DATTN") != "old"
        self.kv16 = self.dsplit and getenv("GEMMA4_KV16") != "0"
        if self.graphs and not self.dsplit:  # loaded now (the driver compiles each, ~50 ms), not in the first step
            _ = ctx.compile_function[g4k.qk_norm_rope_d]()
            if self.H // self.KVH == 8:
                _ = ctx.compile_function[g4k.attn_scores_d[8]]()
            else:
                _ = ctx.compile_function[g4k.attn_scores_d[4]]()
            _ = ctx.compile_function[g4k.attn_values_d]()
        var D = self.D
        for l in range(self.L):
            if self.plan[l].src == l:  # zeroed: prefill's P V reads V rows past the prompt (times probability 0)
                var n = (self.CAP + PAD) * self.KVH * self.plan[l].hd
                self.kc[l] = ctx.enqueue_create_buffer[DType.float32](n)
                self.vc[l] = ctx.enqueue_create_buffer[DType.float32](n)
                self.kc[l].enqueue_fill(0)
                self.vc[l].enqueue_fill(0)
        self.k16 = Dict[Int, DeviceBuffer[DType.float16]]()
        self.v16 = Dict[Int, DeviceBuffer[DType.float16]]()
        if self.kv16:
            for l in range(self.L):
                if self.plan[l].src == l:
                    var n = (self.CAP + PAD) * self.KVH * self.plan[l].hd
                    self.k16[l] = ctx.enqueue_create_buffer[DType.float16](n)
                    self.v16[l] = ctx.enqueue_create_buffer[DType.float16](n)
                    self.k16[l].enqueue_fill(0)
                    self.v16[l].enqueue_fill(0)
        if self.CAP % g4k.DCH != 0:
            raise Error("the context must be a multiple of " + String(g4k.DCH))
        self.po = ctx.enqueue_create_buffer[DType.float32](self.H * (self.CAP // g4k.DCH) * maxhd)
        self.pml = ctx.enqueue_create_buffer[DType.float32](self.H * (self.CAP // g4k.DCH) * 2)
        self.rope_s = ctx.enqueue_create_buffer[DType.float32](self.CAP * 256)
        self.rope_f = ctx.enqueue_create_buffer[DType.float32](self.CAP * 512)
        # PMAX rows past the context: a prefill batch's padding rows (p_gemm_q4 reads rows in 128s)
        self.xin = ctx.enqueue_create_buffer[DType.float32]((self.CAP + PMAX) * D)
        self.plein = ctx.enqueue_create_buffer[DType.float32]((self.CAP + PMAX) * self.L * PL)
        self.x = ctx.enqueue_create_buffer[DType.float32](D)
        self.xn = ctx.enqueue_create_buffer[DType.float32](D)
        self.xin1 = ctx.enqueue_create_buffer[DType.float32](D)
        self.raw1 = ctx.enqueue_create_buffer[DType.float32](self.L * PL)
        self.dpos = ctx.enqueue_create_buffer[DType.int32](4)
        self.qkv = ctx.enqueue_create_buffer[DType.float32]((self.H + 2 * self.KVH) * maxhd)
        self.att = ctx.enqueue_create_buffer[DType.float32](self.H * maxhd)
        self.tmp = ctx.enqueue_create_buffer[DType.float32](D)
        self.act = ctx.enqueue_create_buffer[DType.float32](maxf)
        self.proj = ctx.enqueue_create_buffer[DType.float32](self.L * PL)
        self.ple = ctx.enqueue_create_buffer[DType.float32](self.L * PL)
        self.pga = ctx.enqueue_create_buffer[DType.float32](PL)
        self.scores = ctx.enqueue_create_buffer[DType.float32](self.H * self.CAP)
        self.logits = ctx.enqueue_create_buffer[DType.float32](self.V)
        self.tok = ctx.enqueue_create_buffer[DType.int32](4)
        self.px = ctx.enqueue_create_buffer[DType.float32](PMAX * D)
        self.pxn = ctx.enqueue_create_buffer[DType.float32](PMAX * D)
        self.pqkv = ctx.enqueue_create_buffer[DType.float32](PMAX * (self.H + 2 * self.KVH) * maxhd)
        self.patt = ctx.enqueue_create_buffer[DType.float32](PMAX * self.H * maxhd)
        self.ptmp = ctx.enqueue_create_buffer[DType.float32](PMAX * D)
        self.pgu = ctx.enqueue_create_buffer[DType.float32](PMAX * 2 * maxf)
        self.pa = ctx.enqueue_create_buffer[DType.float32](PMAX * maxf)
        self.pproj = ctx.enqueue_create_buffer[DType.float32](PMAX * self.L * PL)
        self.pple = ctx.enqueue_create_buffer[DType.float32](PMAX * self.L * PL)
        self.ppg = ctx.enqueue_create_buffer[DType.float32](PMAX * PL)
        self.ppa = ctx.enqueue_create_buffer[DType.float32](PMAX * PL)
        self.pscores = ctx.enqueue_create_buffer[DType.float32](PMAX * self.H * (self.CAP + PAD))
        self.gfa = lk850.on850() and getenv("LKH_GFA") != "0"
        self.qh = ctx.enqueue_create_buffer[DType.float16](PMAX * self.H * maxhd if self.gfa else 2)
        self.ph = ctx.enqueue_create_buffer[DType.float16](PMAX * self.H * (self.CAP + PAD) if self.gfa else 2)
        self.kh = Dict[Int, DeviceBuffer[DType.float16]]()
        self.vth = Dict[Int, DeviceBuffer[DType.float16]]()
        if self.gfa:
            for l in range(self.L):
                if self.plan[l].src == l:
                    var n = (self.CAP + PAD) * self.KVH * self.plan[l].hd
                    self.kh[l] = ctx.enqueue_create_buffer[DType.float16](n)
                    self.vth[l] = ctx.enqueue_create_buffer[DType.float16](n)
        self.gemmq = False
        self.prof = getenv("GEMMA4_PROFILE") == "1"
        self.times = Dict[String, Float64]()
        self.mark = 0
        var maxq = (self.H + 2 * self.KVH) * maxhd
        self.xa = ctx.enqueue_create_buffer[DType.float16](PMAX * max(D, maxf, self.H * maxhd))
        self.part = ctx.enqueue_create_buffer[DType.float16](PMAX * max(
            groups(D, GCH) * max(2 * maxf, self.L * PL, maxq), groups(max(maxf, self.H * maxhd), GCH) * D))
        self.load(dir)
        self.pan = lk850.make_panels[64](self.ctx, self.words, self.halves, dir + "/manifest.txt")
        if lk850.on850() and getenv("GEMMA4_WHOLE") != "0":
            self.make_wpan()

    def load(mut self, dir: String) raises:
        """gemma4.bin's tensors, as the manifest lists them ("<name> <offset> <bytes> <dtype> <shape>"), each in a
        device buffer of its type (int8 weights as uint32 words, like int4's); and the two RoPE tables."""
        var lines = open(dir + "/manifest.txt", "r").read().splitlines()
        var f = open(dir + "/gemma4.bin", "r")
        for i in range(1, len(lines)):
            var p = lines[i].split(" ")
            if len(p) != 5 or p[0] == "layer" or p[0] == "table":
                continue
            var name = String(p[0])
            var n = Int(p[2])
            _ = f.seek(Int(p[1]))
            var data = f.read_bytes(n)
            if len(data) != n:
                raise Error("gemma4.bin: short read of " + name)
            if p[3] == "u32" or p[3] == "i8":  # int4 or int8 weights, as uint32 words
                var b = self.ctx.enqueue_create_buffer[DType.uint32](n // 4)
                self.ctx.enqueue_copy(b, data.unsafe_ptr().unsafe_bitcast[UInt32]())
                self.words[name] = b
                if p[3] == "i8":
                    self.int8[String(name[byte=:name.byte_length() - 2])] = True
            elif p[3] == "f16":
                var b = self.ctx.enqueue_create_buffer[DType.float16](n // 2)
                self.ctx.enqueue_copy(b, data.unsafe_ptr().unsafe_bitcast[Float16]())
                self.halves[name] = b
            else:
                var b = self.ctx.enqueue_create_buffer[DType.float32](n // 4)
                self.ctx.enqueue_copy(b, data.unsafe_ptr().unsafe_bitcast[Float32]())
                self.floats[name] = b
            self.ctx.synchronize()  # `data` goes away
            self.bytes += n
        f.close()
        for which in range(2):
            var path = dir + ("/rope_sliding.f32" if which == 0 else "/rope_full.f32")
            var width = 256 if which == 0 else 512
            var data = open(path, "r").read_bytes()
            if len(data) != self.CAP * width * 4:
                raise Error(path + ": not " + String(self.CAP) + " rows")
            self.ctx.enqueue_copy(self.rope_s if which == 0 else self.rope_f,
                                  data.unsafe_ptr().unsafe_bitcast[Float32]())
            self.ctx.synchronize()

    def upload(self, p0: Int, ids: List[Int]) raises:
        """The rows of tokens ids (at positions p0 ..) from model.safetensors: the token embedding times sqrt(D), as
        Gemma4TextScaledWordEmbedding computes it in fp32, and the per-layer embedding row (its scale, 16, is
        ple_prep's)."""
        var n = len(ids)
        if p0 + n > self.CAP:
            raise Error("positions beyond " + String(self.CAP))
        var D = self.D
        var W = self.L * PL
        var xs = List[Float32](length=n * D, fill=0)
        var ps = List[Float32](length=n * W, fill=0)
        self.rows(ids, xs, ps)
        self.ctx.enqueue_copy(self.xin.create_sub_buffer[DType.float32](p0 * D, n * D), xs.unsafe_ptr())
        self.ctx.enqueue_copy(self.plein.create_sub_buffer[DType.float32](p0 * W, n * W), ps.unsafe_ptr())
        self.ctx.synchronize()

    def rows(self, ids: List[Int], mut xs: List[Float32], mut ps: List[Float32]) raises:
        """Upload's host part: the tokens' scaled embedding rows into xs, their per-layer embedding rows into ps."""
        var n = len(ids)
        var D = self.D
        var W = self.L * PL
        var scale = Float32(sqrt(Float64(D)))
        var f = open(self.checkpoint, "r")
        for i in range(n):
            if ids[i] < 0 or ids[i] >= self.V:
                raise Error("token id out of range")
            _ = f.seek(self.embed_offset + ids[i] * D * 2)
            var e = f.read_bytes(D * 2)
            _ = f.seek(self.ple_offset + ids[i] * W * 2)
            var p = f.read_bytes(W * 2)
            if len(e) != D * 2 or len(p) != W * 2:
                raise Error("model.safetensors: short read")
            var eh = e.unsafe_ptr().unsafe_bitcast[UInt16]()
            for j in range(D):
                xs[i * D + j] = bitcast[DType.float32](UInt32(eh[j]) << 16) * scale
            var ph = p.unsafe_ptr().unsafe_bitcast[UInt16]()
            for j in range(W):
                ps[i * W + j] = bitcast[DType.float32](UInt32(ph[j]) << 16)
        f.close()

    def tick(mut self, kind: String) raises:
        """GEMMA4_PROFILE=1: wait for the launches so far and add the time since the last tick to times[kind]."""
        if self.prof:
            self.ctx.synchronize()
            var now = Float64(perf_counter_ns()) / 1e6
            self.times[kind] = self.times.get(kind, 0.0) + now - self.mark
            self.mark = now

    def report(self) raises:
        for e in self.times.items():
            print("profile:", e.key, round(e.value, 1), "ms")

    def gemv(self, name: String, x: DeviceBuffer[DType.float32], y: DeviceBuffer[DType.float32], cols: Int,
             rows: Int) raises:
        """y = W x for the int4 or int8 matrix `name` (rows x cols): a workgroup a row."""
        if name in self.int8:
            self.ctx.enqueue_function[g4k.gemv[True]](self.words[name + ".q"], self.halves[name + ".s"], x, y,
                                                      Int32(cols), grid_dim=rows, block_dim=64)
        elif self.rows_r:
            self.gemv_r[0](self.words[name + ".q"], self.halves[name + ".s"], x, y, cols, rows)
        else:
            self.ctx.enqueue_function[g4k.gemv[False]](self.words[name + ".q"], self.halves[name + ".s"], x, y,
                                                       Int32(cols), grid_dim=rows, block_dim=64)

    def gemv_r[EPI: Int](self, wq: DeviceBuffer[DType.uint32], ws: DeviceBuffer[DType.float16],
                         x: DeviceBuffer[DType.float32], y: DeviceBuffer[DType.float32], cols: Int, rows: Int) raises:
        """Y = W x (EPI 1: soft-capped) for an int4 W of `rows` x `cols`, on g4k.gemv_r's lanes for that width."""
        var log = g4k.lanes_for(cols)
        if log == 6:
            self.ctx.enqueue_function[g4k.gemv_r[6, EPI]](wq, ws, x, y, Int32(cols), Int32(rows), self.softcap,
                                                          grid_dim=rows, block_dim=64)
        elif log == 5:
            self.ctx.enqueue_function[g4k.gemv_r[5, EPI]](wq, ws, x, y, Int32(cols), Int32(rows), self.softcap,
                                                          grid_dim=groups(rows, 2), block_dim=64)
        else:
            self.ctx.enqueue_function[g4k.gemv_r[3, EPI]](wq, ws, x, y, Int32(cols), Int32(rows), self.softcap,
                                                          grid_dim=groups(rows, 8), block_dim=64)

    def head(self, x: DeviceBuffer[DType.float32]) raises:
        """The soft-capped logits of x (a final-normed row), and their argmax into tok[0]."""
        if "head" in self.int8:
            self.ctx.enqueue_function[g4k.head[True]](self.words["head.q"], self.halves["head.s"], x, self.logits,
                                                      Int32(self.D), self.softcap, grid_dim=self.V, block_dim=64)
        elif self.rows_r:
            self.gemv_r[1](self.words["head.q"], self.halves["head.s"], x, self.logits, self.D, self.V)
        else:
            self.ctx.enqueue_function[g4k.head[False]](self.words["head.q"], self.halves["head.s"], x, self.logits,
                                                       Int32(self.D), self.softcap, grid_dim=self.V, block_dim=64)
        self.ctx.enqueue_function[g4k.argmax](self.logits, Int32(self.V), self.tok, Int32(0), grid_dim=1,
                                              block_dim=256)

    def step(self, pos: Int) raises:
        """The token at `pos` (its rows uploaded) through the model: logits, and their argmax into tok[0]."""
        var D = self.D
        var W = self.L * PL
        self.step_core(self.xin.create_sub_buffer[DType.float32](pos * D, D),
                       self.plein.create_sub_buffer[DType.float32](pos * W, W), pos, False)

    def decode(mut self, pos: Int, token: Int) raises:
        """Step() for `token` at `pos` as a recorded graph: its rows into xin1 / raw1 and pos into dpos, then the
        graph (recorded, and run, by the first call)."""
        var D = self.D
        var W = self.L * PL
        if pos >= self.CAP:
            raise Error("positions beyond " + String(self.CAP))
        var xs = List[Float32](length=D, fill=0)
        var ps = List[Float32](length=W, fill=0)
        self.rows([token], xs, ps)
        var hp: List[Int32] = [Int32(pos), 0, 0, 0]
        self.ctx.enqueue_copy(self.xin1, xs.unsafe_ptr())
        self.ctx.enqueue_copy(self.raw1, ps.unsafe_ptr())
        self.ctx.enqueue_copy(self.dpos, hp.unsafe_ptr())
        self.ctx.synchronize()
        if self.graph > 0:
            if self.lib.call["M_driver_vulkan_graph_launch", Int32](Int32(self.graph), Int32(1)) != 0:
                raise Error("M_driver_vulkan_graph_launch failed")
            return
        if self.graph == 0:  # the first step runs as usual: it loads the _d kernels (a graph cannot)
            self.step_core(self.xin1, self.raw1, pos, True)
            self.graph = -1
            return
        if self.lib.call["M_driver_vulkan_graph_begin", Int32]() != 0:
            raise Error("M_driver_vulkan_graph_begin failed")
        self.step_core(self.xin1, self.raw1, pos, True)
        var g = self.lib.call["M_driver_vulkan_graph_end", Int32]()
        if g <= 0:
            raise Error("M_driver_vulkan_graph_end failed")
        self.graph = Int(g)

    def step_core(self, xin: DeviceBuffer[DType.float32], raw: DeviceBuffer[DType.float32], pos: Int,
                  dev: Bool) raises:
        """Step()'s launches on the token rows xin and raw; dev: the position from dpos (a recordable step)."""
        var ctx = self.ctx
        var D = self.D
        self.gemv("ple_proj", xin, self.proj, D, self.L * PL)
        ctx.enqueue_function[g4k.ple_prep](self.proj, raw, self.floats["ple_norm"], self.ple,
                                           Float32(1.0 / sqrt(Float64(D))), grid_dim=self.L, block_dim=64)
        ctx.enqueue_function[g4k.start](xin, self.x, self.floats["l0.in_norm"], self.xn, Int32(D), grid_dim=1,
                                        block_dim=64)
        for l in range(self.L):
            self.layer(l, pos, self.x, self.xn, self.ple, dev)
        self.head(self.xn)

    def dattn[HD: Int, NQ: Int](self, src: Int, pos: Int, win: Int32, chunks: Int, dev: Bool) raises:
        """Decode attention over the caches of layer src into att: g4k.dattn_split (fp16 or fp32 caches), then
        dattn_merge. dev: the position from dpos."""
        var ctx = self.ctx
        var KVH = Int32(self.KVH)
        var cap = Int32(self.CAP)
        var p = Int32(pos)
        if self.kv16 and dev:
            ctx.enqueue_function[g4k.dattn_split16_d[HD, NQ]](self.qkv, self.k16[src], self.v16[src], self.po,
                                                              self.pml, self.dpos, win, KVH, cap,
                                                              grid_dim=Dim(chunks, self.KVH), block_dim=64)
        elif self.kv16:
            ctx.enqueue_function[g4k.dattn_split16[HD, NQ]](self.qkv, self.k16[src], self.v16[src], self.po, self.pml,
                                                            p, win, KVH, cap, grid_dim=Dim(chunks, self.KVH),
                                                            block_dim=64)
        elif dev:
            ctx.enqueue_function[g4k.dattn_split_d[HD, NQ]](self.qkv, self.kc[src], self.vc[src], self.po, self.pml,
                                                            self.dpos, win, KVH, cap, grid_dim=Dim(chunks, self.KVH),
                                                            block_dim=64)
        else:
            ctx.enqueue_function[g4k.dattn_split[HD, NQ]](self.qkv, self.kc[src], self.vc[src], self.po, self.pml, p,
                                                          win, KVH, cap, grid_dim=Dim(chunks, self.KVH), block_dim=64)
        if dev:
            ctx.enqueue_function[g4k.dattn_merge_d[HD]](self.po, self.pml, self.att, self.dpos, win, cap,
                                                        grid_dim=self.H, block_dim=64)
        else:
            ctx.enqueue_function[g4k.dattn_merge[HD]](self.po, self.pml, self.att, p, win, cap, grid_dim=self.H,
                                                      block_dim=64)

    def layer(self, l: Int, pos: Int, x: DeviceBuffer[DType.float32], xn: DeviceBuffer[DType.float32],
              ple: DeviceBuffer[DType.float32], dev: Bool = False) raises:
        """Layer l for the token at `pos` (one row): x the residual stream, xn its input norm on entry and the
        next layer's on exit (the final norm after the last layer), ple the token's per-layer inputs. dev: the
        position from dpos, and attention grids for the longest span (a recordable step)."""
        var ctx = self.ctx
        var D = self.D
        var H = self.H
        var KVH = self.KVH
        var p = Int32(pos)
        var n = "l" + String(l) + "."
        var hd = self.plan[l].hd
        var f = self.plan[l].f
        var src = self.plan[l].src
        var own = src == l
        var heads = (H + 2 * KVH) if own else H
        var qn = self.floats[n + "q_norm"]
        var kn = self.floats[n + "k_norm"] if own else qn
        self.gemv(n + "qkv", xn, self.qkv, D, heads * hd)
        var table = self.rope_s if self.plan[l].sliding else self.rope_f
        var kc = self.kc[src]
        var vc = self.vc[src]
        if self.dsplit:
            var win = self.WIN if self.plan[l].sliding else 0
            if self.kv16:
                if dev:
                    ctx.enqueue_function[g4k.qk_norm_rope_hd](self.qkv, qn, kn, table, kc, vc, self.k16[src],
                                                              self.v16[src], self.dpos, Int32(H), Int32(KVH),
                                                              Int32(hd), grid_dim=heads, block_dim=64)
                else:
                    ctx.enqueue_function[g4k.qk_norm_rope_h](self.qkv, qn, kn, table, kc, vc, self.k16[src],
                                                             self.v16[src], p, Int32(H), Int32(KVH), Int32(hd),
                                                             grid_dim=heads, block_dim=64)
            elif dev:
                ctx.enqueue_function[g4k.qk_norm_rope_d](self.qkv, qn, kn, table, kc, vc, self.dpos, Int32(H),
                                                         Int32(KVH), Int32(hd), grid_dim=heads, block_dim=64)
            else:
                ctx.enqueue_function[g4k.qk_norm_rope](self.qkv, qn, kn, table, kc, vc, p, Int32(H), Int32(KVH),
                                                       Int32(hd), grid_dim=heads, block_dim=64)
            var chunks: Int  # the grid: the longest span's chunks (dev), or this step's
            if dev:
                chunks = (self.WIN // g4k.DCH + 1) if self.plan[l].sliding else self.CAP // g4k.DCH
            else:
                var first = max(0, pos - self.WIN + 1) if self.plan[l].sliding else 0
                chunks = pos // g4k.DCH - first // g4k.DCH + 1
            if hd == 256 and H // KVH == 8:
                self.dattn[256, 8](src, pos, Int32(win), chunks, dev)
            elif hd == 512 and H // KVH == 8:
                self.dattn[512, 8](src, pos, Int32(win), chunks, dev)
            elif hd == 256 and H // KVH == 4:
                self.dattn[256, 4](src, pos, Int32(win), chunks, dev)
            elif hd == 512 and H // KVH == 4:
                self.dattn[512, 4](src, pos, Int32(win), chunks, dev)
            else:
                raise Error("decode attention: head dim 256 or 512, 4 or 8 query heads a KV head")
        elif dev:
            var win = self.WIN if self.plan[l].sliding else 0
            var most = KVH * (self.WIN if self.plan[l].sliding else self.CAP)
            ctx.enqueue_function[g4k.qk_norm_rope_d](self.qkv, qn, kn, table, kc, vc, self.dpos, Int32(H), Int32(KVH),
                                                     Int32(hd), grid_dim=heads, block_dim=64)
            if H // KVH == 8:
                ctx.enqueue_function[g4k.attn_scores_d[8]](self.qkv, kc, self.scores, self.dpos, Int32(win),
                                                           Int32(KVH), Int32(hd), Int32(self.CAP),
                                                           grid_dim=groups(most, 64), block_dim=64)
            elif H // KVH == 4:
                ctx.enqueue_function[g4k.attn_scores_d[4]](self.qkv, kc, self.scores, self.dpos, Int32(win),
                                                           Int32(KVH), Int32(hd), Int32(self.CAP),
                                                           grid_dim=groups(most, 64), block_dim=64)
            else:
                raise Error("query heads per KV head: 4 or 8")
            ctx.enqueue_function[g4k.attn_values_d](self.scores, vc, self.att, self.dpos, Int32(win), Int32(H // KVH),
                                                    Int32(KVH), Int32(hd), Int32(self.CAP), grid_dim=H * hd // 64,
                                                    block_dim=64)
        else:
            ctx.enqueue_function[g4k.qk_norm_rope](self.qkv, qn, kn, table, kc, vc, p, Int32(H), Int32(KVH), Int32(hd),
                                                   grid_dim=heads, block_dim=64)
            var first = max(0, pos - self.WIN + 1) if self.plan[l].sliding else 0
            var span = KVH * (pos - first + 1)
            if H // KVH == 8:
                ctx.enqueue_function[g4k.attn_scores[8]](self.qkv, kc, self.scores, p, Int32(first), Int32(KVH),
                                                         Int32(hd), Int32(self.CAP), grid_dim=groups(span, 64),
                                                         block_dim=64)
            elif H // KVH == 4:
                ctx.enqueue_function[g4k.attn_scores[4]](self.qkv, kc, self.scores, p, Int32(first), Int32(KVH),
                                                         Int32(hd), Int32(self.CAP), grid_dim=groups(span, 64),
                                                         block_dim=64)
            else:
                raise Error("query heads per KV head: 4 or 8")
            ctx.enqueue_function[g4k.attn_values](self.scores, vc, self.att, p, Int32(first), Int32(H // KVH),
                                                  Int32(KVH), Int32(hd), Int32(self.CAP), grid_dim=H * hd // 64,
                                                  block_dim=64)
        self.gemv(n + "o", self.att, self.tmp, H * hd, D)
        var sc = self.floats[n + "scalar"]
        ctx.enqueue_function[g4k.norm_add](x, self.tmp, self.floats[n + "post_attn_norm"], sc,
                                           self.floats[n + "pre_ff_norm"], xn, Int32(D), Int32(2),
                                           grid_dim=1, block_dim=64)
        if n + "gu" in self.int8:
            ctx.enqueue_function[g4k.gate_up_gelu[True]](self.words[n + "gu.q"], self.halves[n + "gu.s"], xn,
                                                         self.act, Int32(D), Int32(f), grid_dim=f, block_dim=64)
        elif self.rows_r and g4k.lanes_for(D) == 5:
            ctx.enqueue_function[g4k.gate_up_r[5]](self.words[n + "gu.q"], self.halves[n + "gu.s"], xn, self.act,
                                                   Int32(D), Int32(f), grid_dim=f // 2, block_dim=64)
        elif self.rows_r and g4k.lanes_for(D) == 6:
            ctx.enqueue_function[g4k.gate_up_r[6]](self.words[n + "gu.q"], self.halves[n + "gu.s"], xn, self.act,
                                                   Int32(D), Int32(f), grid_dim=f, block_dim=64)
        else:
            ctx.enqueue_function[g4k.gate_up_gelu[False]](self.words[n + "gu.q"], self.halves[n + "gu.s"],
                                                          xn, self.act, Int32(D), Int32(f), grid_dim=f,
                                                          block_dim=64)
        self.gemv(n + "down", self.act, self.tmp, f, D)
        ctx.enqueue_function[g4k.norm_add](x, self.tmp, self.floats[n + "post_ff_norm"], sc, sc, xn,
                                           Int32(D), Int32(0), grid_dim=1, block_dim=64)
        if n + "pg" in self.int8:
            ctx.enqueue_function[g4k.ple_gate[True]](self.words[n + "pg.q"], self.halves[n + "pg.s"], x,
                                                     ple, Int32(l * PL), self.pga, Int32(D), grid_dim=PL,
                                                     block_dim=64)
        elif self.rows_r and g4k.lanes_for(D) == 5:
            ctx.enqueue_function[g4k.ple_gate_r[5]](self.words[n + "pg.q"], self.halves[n + "pg.s"], x, ple,
                                                    Int32(l * PL), self.pga, Int32(D), grid_dim=PL // 2,
                                                    block_dim=64)
        elif self.rows_r and g4k.lanes_for(D) == 6:
            ctx.enqueue_function[g4k.ple_gate_r[6]](self.words[n + "pg.q"], self.halves[n + "pg.s"], x, ple,
                                                    Int32(l * PL), self.pga, Int32(D), grid_dim=PL, block_dim=64)
        else:
            ctx.enqueue_function[g4k.ple_gate[False]](self.words[n + "pg.q"], self.halves[n + "pg.s"], x,
                                                      ple, Int32(l * PL), self.pga, Int32(D), grid_dim=PL,
                                                      block_dim=64)
        self.gemv(n + "pp", self.pga, self.tmp, PL, D)
        var wn = self.floats["l" + String(l + 1) + ".in_norm"] if l + 1 < self.L else self.floats["final_norm"]
        ctx.enqueue_function[g4k.norm_add](x, self.tmp, self.floats[n + "ple_norm"], sc, wn, xn,
                                           Int32(D), Int32(3), grid_dim=1, block_dim=64)

    def gemm(self, name: String, x: DeviceBuffer[DType.float32], y: DeviceBuffer[DType.float32], n: Int, k: Int,
             rows: Int) raises:
        """y[rows, n] = x[rows, k] W^T for the int4 or int8 matrix `name` (n x k), on cooperative matrices."""
        if self.gemmq:
            var chunks = groups(k, GCH)
            if rows * k > len(self.xa) or chunks * rows * n > len(self.part):
                raise Error("lkh: a buffer is too small")
            self.ctx.enqueue_function[lkh.pack_x](x, self.xa.create_sub_buffer[DType.uint32](0, rows * k // 2),
                                                  Int32(k), Int32(rows * k // 8),
                                                  grid_dim=groups(rows * k // 8, 256), block_dim=256)
            var grid = Dim(n // 64, rows // 128, chunks)
            if lk850.on850() and name in self.int8:
                chunks = lk850.gemm[64, lkh.Q8](self.ctx, self.xa, self.words[name + ".q"], self.halves[name + ".s"],
                                               self.part, n, k, rows)
            elif lk850.on850():
                chunks = lk850.gemm_p[64](self.ctx, self.pan, name, self.xa, self.words[name + ".q"], self.halves[name + ".s"],
                                               self.part, n, k, rows)
            elif name in self.int8:
                self.ctx.enqueue_function[lkh.gemm_hq[2, 1, GCH, 64, 4, False, 64, lkh.Q8]](
                    self.xa, self.words[name + ".q"], self.halves[name + ".s"], self.part, Int32(n), Int32(k),
                    Int32(rows), grid_dim=grid, block_dim=128)
            else:
                self.ctx.enqueue_function[lkh.gemm_hq[2, 1, GCH, 64, 4, False, 64, lkh.Q4]](
                    self.xa, self.words[name + ".q"], self.halves[name + ".s"], self.part, Int32(n), Int32(k),
                    Int32(rows), grid_dim=grid, block_dim=128)
            self.ctx.enqueue_function[lkh.sum_parts](self.part, y, Int32(rows * n), Int32(chunks),
                                                     grid_dim=groups(rows * n // 8, 256), block_dim=256)
            return
        if name in self.int8:
            self.ctx.enqueue_function[p_gemm_q8.p_gemm_q8](self.words[name + ".q"], self.halves[name + ".s"], x, y,
                                                           Int64(n), Int64(k), grid_dim=Dim(n // 128, rows // 128),
                                                           block_dim=256)
        else:
            self.ctx.enqueue_function[p_gemm_q4.p_gemm_q4](self.words[name + ".q"], self.halves[name + ".s"], x, y,
                                                           Int64(n), Int64(k), grid_dim=Dim(n // 128, rows // 128),
                                                           block_dim=256)

    def prefill(mut self, p0: Int, count: Int) raises:
        """Positions p0 .. p0 + count - 1 (rows uploaded) in batches of up to PMAX rows: each projection one matrix
        product on the matrix units, attention a workgroup per head and row over the KV cache (which the batch fills
        first). The last row's logits and argmax as step() leaves them.

        Layers shared0.. compute no K or V, so a row's output there feeds only that row's logits: with self.prune
        (llama.cpp's gemma4 graph prunes the same way) batches before the last stop at shared0, and the last runs
        those layers for its last row alone, as step() does."""
        var c0 = 0
        while c0 < count:
            var c = min(PMAX, count - c0)
            self.prefill_batch(p0 + c0, c, c0 + c == count)
            c0 += c

    def make_wpan(mut self) raises:
        """prefill_w's int4 panels (lkh.repack_q4; q's and k's rows with RoPE's pairs side by side), if it can run: int4
        products with a scale per 64, KV-shared layers pruned, fp16 caches, D 1536 or 2560. By default for E2B only
        (D 1536): GEMMA4_WHOLE=1 tries E4B, not run on a phone yet."""
        if self.int8 or not self.prune or self.shared0 == self.L or not self.kv16:
            return
        if self.D != 1536 and not (self.D == 2560 and getenv("GEMMA4_WHOLE") == "1"):
            return
        var H = self.H
        self.panel("ple_proj", self.L * PL, self.D, 0, 128)
        for l in range(self.shared0):
            var n = "l" + String(l) + "."
            var hd = self.plan[l].hd
            var f = self.plan[l].f
            if self.plan[l].src != l or (hd != 256 and hd != 512):
                return
            self.panel(n + "qkv", (H + 2 * self.KVH) * hd, self.D, (H + self.KVH) * hd, hd)
            self.panel(n + "o", self.D, H * hd, 0, hd)
            self.panel(n + "gu", 2 * f, self.D, 0, hd)
            self.panel(n + "down", self.D, f, 0, hd)
            self.panel(n + "pg", PL, self.D, 0, hd)
            self.panel(n + "pp", self.D, PL, 0, hd)
        self.ctx.synchronize()
        self.fused = True

    def panel(mut self, name: String, n: Int, k: Int, perm: Int, hd: Int) raises:
        if len(self.words[name + ".q"]) != n * k // 8 or len(self.halves[name + ".s"]) != n * k // 64:
            raise Error("panel " + name + ": not int4 with a scale per 64")
        var wp = self.ctx.enqueue_create_buffer[DType.uint32](n * k // 8)
        var sp = self.ctx.enqueue_create_buffer[DType.float16](n * k // 64)
        self.ctx.enqueue_function[lkh.repack_q4[4]](self.words[name + ".q"], self.halves[name + ".s"], wp, sp, Int32(n),
                                                   Int32(k), Int32(perm), Int32(hd), grid_dim=groups(n * k // 32, 256),
                                                   block_dim=256)
        self.wpan.w[name] = wp
        self.wpan.s[name] = sp

    def mm_w(self, name: String, x: DeviceBuffer[DType.float16], y: DeviceBuffer[DType.float16], n: Int, k: Int,
             M: Int) raises:
        """y[M, n] (fp16 rows) = x W^T from the panels, on k850_table's tiling."""
        var t = k850_table.tile(k850_table.MM, n, k, M)
        if t == 11:
            self.mm_t[1, 1](name, x, y, n, k, M)
        elif t == 12:
            self.mm_t[1, 2](name, x, y, n, k, M)
        elif t == 14:
            self.mm_t[1, 4](name, x, y, n, k, M)
        elif t == 21:
            self.mm_t[2, 1](name, x, y, n, k, M)
        elif t == 24:
            self.mm_t[2, 4](name, x, y, n, k, M)
        elif t == 41:
            self.mm_t[4, 1](name, x, y, n, k, M)
        elif t == 42:
            self.mm_t[4, 2](name, x, y, n, k, M)
        else:
            self.mm_t[2, 2](name, x, y, n, k, M)

    def mm_t[WM: Int, WN: Int](self, name: String, x: DeviceBuffer[DType.float16], y: DeviceBuffer[DType.float16],
                               n: Int, k: Int, M: Int) raises:
        self.ctx.enqueue_function[lkh.gemm_k[WM, WN, 32, 1, True, 64, lkh.Q4, 8, True, True]](
            x, self.wpan.w[name], self.wpan.s[name], y, Int32(n), Int32(k), Int32(M),
            grid_dim=Dim(n // (64 * WN), M // (64 * WM)), block_dim=64 * WM * WN)

    def gate_w(self, name: String, x: DeviceBuffer[DType.float16], ple: DeviceBuffer[DType.float16],
               xo: DeviceBuffer[DType.uint32], l: Int, M: Int) raises:
        """The per-layer gate, on k850_table's tiling."""
        var t = k850_table.tile(k850_table.GATE, PL, self.D, M)
        if t == 11:
            self.gate_t[1, 1](name, x, ple, xo, l, M)
        elif t == 12:
            self.gate_t[1, 2](name, x, ple, xo, l, M)
        elif t == 14:
            self.gate_t[1, 4](name, x, ple, xo, l, M)
        elif t == 21:
            self.gate_t[2, 1](name, x, ple, xo, l, M)
        elif t == 24:
            self.gate_t[2, 4](name, x, ple, xo, l, M)
        elif t == 41:
            self.gate_t[4, 1](name, x, ple, xo, l, M)
        elif t == 42:
            self.gate_t[4, 2](name, x, ple, xo, l, M)
        else:
            self.gate_t[2, 2](name, x, ple, xo, l, M)

    def gate_t[WM: Int, WN: Int](self, name: String, x: DeviceBuffer[DType.float16], ple: DeviceBuffer[DType.float16],
                                 xo: DeviceBuffer[DType.uint32], l: Int, M: Int) raises:
        self.ctx.enqueue_function[g85w.pleg_w[WM, WN]](
            x, self.wpan.w[name], self.wpan.s[name], ple, xo, Int32(l), Int32(self.D), Int32(M),
            grid_dim=Dim(4 // WN, M // (64 * WM)), block_dim=64 * WM * WN)

    def glu_t[WM: Int](self, name: String, x: DeviceBuffer[DType.float16], xo: DeviceBuffer[DType.uint32], f: Int,
                       M: Int) raises:
        self.ctx.enqueue_function[lkh.gemm_k_swiglu[WM, 32, 1, True, REG=True, PANEL=True, GELU=True]](
            x, self.wpan.w[name], self.wpan.s[name], xo, Int32(f), Int32(self.D),
            grid_dim=Dim(f // 64, M // (64 * WM)), block_dim=128 * WM)

    def qkv_t[WM: Int, HD: Int](self, l: Int, x: DeviceBuffer[DType.float16], q: DeviceBuffer[DType.uint32],
                                k: DeviceBuffer[DType.uint32], v: DeviceBuffer[DType.uint32], M: Int) raises:
        var n = "l" + String(l) + "."
        var kc = self.k16[l].create_sub_buffer[DType.uint32](0, len(self.k16[l]) // 2)
        var vc = self.v16[l].create_sub_buffer[DType.uint32](0, len(self.v16[l]) // 2)
        self.ctx.enqueue_function[g85w.qkv_w[WM, HD]](
            x, self.wpan.w[n + "qkv"], self.wpan.s[n + "qkv"], q, k, v, kc, vc, self.floats[n + "q_norm"],
            self.floats[n + "k_norm"], self.rope_s if self.plan[l].sliding else self.rope_f, Int32(self.H),
            Int32(self.KVH), Int32(self.D), Int32(M), grid_dim=Dim(self.H + 2 * self.KVH, M // (64 * WM)),
            block_dim=WM * HD)

    def norm_add_w[SCALE: Bool, NEXT: Bool](self, l: Int, norm: String, next: String, y: DeviceBuffer[DType.float16],
                                            xa: DeviceBuffer[DType.uint32], M: Int) raises:
        var n = "l" + String(l) + "."
        if self.D == 1536:
            self.ctx.enqueue_function[g85w.norm_add_w[3, SCALE, NEXT]](
                self.px, y, self.floats[n + norm], self.floats[n + "scalar"], self.floats[next], xa, Int32(self.D),
                grid_dim=M // 4, block_dim=256)
        elif self.D == 2560:
            self.ctx.enqueue_function[g85w.norm_add_w[5, SCALE, NEXT]](
                self.px, y, self.floats[n + norm], self.floats[n + "scalar"], self.floats[next], xa, Int32(self.D),
                grid_dim=M // 4, block_dim=256)
        else:
            raise Error("prefill_w: hidden size 1536 or 2560")

    def upload_w(mut self, ids: List[Int]) raises:
        """The rows the prompt's distinct tokens have in the checkpoint (bf16, two a word) to wrow: token rows [u][D] and
        the first shared0 layers' per-layer rows [u][shared0][PL]; each position's row number to wat; and the last
        token's own rows for step()'s kernels."""
        var n = len(ids)
        var D = self.D
        var W = self.shared0 * PL
        var seen = Dict[Int, Int]()
        var uniq = List[Int]()
        var at = List[Int32](length=n, fill=0)
        for i in range(n):
            if ids[i] < 0 or ids[i] >= self.V:
                raise Error("token id out of range")
            if ids[i] not in seen:
                seen[ids[i]] = len(uniq)
                uniq.append(ids[i])
            at[i] = Int32(seen[ids[i]])
        var u = len(uniq)
        if len(self.wrow) == 0 or len(self.wrow[0]) < u * D // 2:
            self.wrow = [self.ctx.enqueue_create_buffer[DType.uint32](u * D // 2),
                         self.ctx.enqueue_create_buffer[DType.uint32](u * W // 2)]
        if len(self.wat) < n:
            self.wat = self.ctx.enqueue_create_buffer[DType.int32](n)
        var eh = List[UInt8](unsafe_uninit_length=u * D * 2)
        var ph = List[UInt8](unsafe_uninit_length=u * W * 2)
        var f = open(self.checkpoint, "r")
        for i in range(u):
            _ = f.seek(self.embed_offset + uniq[i] * D * 2)
            var a = f.read(Span(unsafe_ptr=eh.unsafe_ptr() + i * D * 2, length=D * 2))
            _ = f.seek(self.ple_offset + uniq[i] * self.L * PL * 2)
            var b = f.read(Span(unsafe_ptr=ph.unsafe_ptr() + i * W * 2, length=W * 2))
            if a != D * 2 or b != W * 2:
                raise Error("model.safetensors: short read")
        f.close()
        self.ctx.enqueue_copy(self.wrow[0].create_sub_buffer[DType.uint8](0, u * D * 2), eh.unsafe_ptr())
        self.ctx.enqueue_copy(self.wrow[1].create_sub_buffer[DType.uint8](0, u * W * 2), ph.unsafe_ptr())
        self.ctx.enqueue_copy(self.wat.create_sub_buffer[DType.int32](0, n), at.unsafe_ptr())
        var xs = List[Float32](length=D, fill=0)
        var ps = List[Float32](length=self.L * PL, fill=0)
        self.rows([ids[n - 1]], xs, ps)
        self.ctx.enqueue_copy(self.xin1, xs.unsafe_ptr())
        self.ctx.enqueue_copy(self.raw1, ps.unsafe_ptr())
        self.ctx.synchronize()
        _ = eh^  # the copies read these until here (Mojo would free each after its last use)
        _ = ph^
        _ = at^
        _ = xs^
        _ = ps^

    def prompt(mut self, ids: List[Int]) raises:
        """The whole prompt from position 0: in one piece on the fused kernels where they apply, else in batches."""
        if self.fused and self.gemmq and groups(len(ids), 128) * 128 <= min(WHOLE, self.CAP):
            self.prefill_w(ids)
            return
        self.upload(0, ids)
        self.tick("embedding rows")
        self.prefill(0, len(ids))

    def prefill_w(mut self, ids: List[Int]) raises:
        """The prompt in one piece: layers 0 .. shared0 - 1 on every row, seven products a layer with g85w's epilogues,
        then the KV-shared layers on the last row, as prefill() (pruned) does."""
        var ctx = self.ctx
        var n = len(ids)
        var D = self.D
        var H = self.H
        var KVH = self.KVH
        var M = groups(n, 128) * 128
        var maxhd = 0
        var maxf = 0
        for l in range(self.shared0):
            maxhd = max(maxhd, self.plan[l].hd)
            maxf = max(maxf, self.plan[l].f)
        if len(self.px) < M * D:
            self.px = ctx.enqueue_create_buffer[DType.float32](M * D)
        var kmax = max(max(D, maxf), H * maxhd)
        if len(self.wb) == 0 or len(self.wb[0]) < M * kmax:
            self.wb = [ctx.enqueue_create_buffer[DType.float16](M * kmax),  # a product's packed X
                       ctx.enqueue_create_buffer[DType.float16](M * D),  # fp16 rows out
                       ctx.enqueue_create_buffer[DType.float16](M * max(H * maxhd, maxf)),  # Q; then down's packed X
                       ctx.enqueue_create_buffer[DType.float16](M * KVH * maxhd),  # K
                       ctx.enqueue_create_buffer[DType.float16](M * KVH * maxhd),  # V^T
                       ctx.enqueue_create_buffer[DType.float16](M * self.shared0 * PL)]  # per-layer inputs
        var xa = self.wb[0]
        var y = self.wb[1]
        var xa32 = xa.create_sub_buffer[DType.uint32](0, len(xa) // 2)
        var q32 = self.wb[2].create_sub_buffer[DType.uint32](0, len(self.wb[2]) // 2)
        var k32 = self.wb[3].create_sub_buffer[DType.uint32](0, len(self.wb[3]) // 2)
        var v32 = self.wb[4].create_sub_buffer[DType.uint32](0, len(self.wb[4]) // 2)
        var ple = self.wb[5]
        var ple32 = ple.create_sub_buffer[DType.uint32](0, len(ple) // 2)
        self.upload_w(ids)
        self.tick("embedding rows")
        ctx.enqueue_function[g85w.embed_w](self.wrow[0], self.wat, self.px, xa32, Int32(D), Int32(n), Int32(M * D // 8),
                                           Float32(sqrt(Float64(D))), grid_dim=groups(M * D // 8, 256), block_dim=256)
        ctx.enqueue_function[g85w.ple_w[1]](xa, self.wpan.w["ple_proj"], self.wpan.s["ple_proj"], self.wrow[1], self.wat,
                                            self.floats["ple_norm"], ple32, Int32(D), Int32(M), Int32(n),
                                            Int32(self.shared0), Float32(1.0 / sqrt(Float64(D))),
                                            grid_dim=Dim(self.shared0, M // 64), block_dim=256)
        self.tick("per-layer inputs")
        ctx.enqueue_function[g85w.norm_w](self.px, self.floats["l0.in_norm"], xa32, Int32(D), grid_dim=M // 4,
                                          block_dim=256)
        self.tick("norms")
        for l in range(self.shared0):
            var nm = "l" + String(l) + "."
            var hd = self.plan[l].hd
            var f = self.plan[l].f
            if hd == 256:
                if k850_table.tile(k850_table.HEAD, 10 * hd, D, M) == 24:
                    self.qkv_t[2, 256](l, xa, q32, k32, v32, M)
                else:
                    self.qkv_t[1, 256](l, xa, q32, k32, v32, M)
            else:
                self.qkv_t[1, 512](l, xa, q32, k32, v32, M)
            self.tick("q/k/v + norms, rope")
            var a = (Int32(M), Int32(H // KVH), Int32(self.WIN if self.plan[l].sliding else 0), Int32(H))
            if hd == 256:
                ctx.enqueue_function[g85w.fa_w[256]](self.wb[2], self.wb[3], self.wb[4], xa32, a[0], a[1], a[2], a[3],
                                                     grid_dim=Dim(H, M // 64), block_dim=256)
            else:
                ctx.enqueue_function[g85w.fa_w[512]](self.wb[2], self.wb[3], self.wb[4], xa32, a[0], a[1], a[2], a[3],
                                                     grid_dim=Dim(2 * H, M // 64), block_dim=256)
            self.tick("attention, sliding" if self.plan[l].sliding else "attention, full")
            self.mm_w(nm + "o", xa, y, D, H * hd, M)
            self.tick("o")
            self.norm_add_w[False, True](l, "post_attn_norm", nm + "pre_ff_norm", y, xa32, M)
            self.tick("norms")
            var gt = k850_table.tile(k850_table.GLU, 2 * f, D, M)
            var xb = self.wb[2]  # the attention is done with Q: gate|up writes down's X there
            var xb32 = q32
            if gt == 12:
                self.glu_t[1](nm + "gu", xa, xb32, f, M)
            elif gt == 42:
                self.glu_t[4](nm + "gu", xa, xb32, f, M)
            else:
                self.glu_t[2](nm + "gu", xa, xb32, f, M)
            self.tick("gate/up + gelu")
            self.mm_w(nm + "down", xb, y, D, f, M)
            self.tick("down")
            self.norm_add_w[False, False](l, "post_ff_norm", nm + "post_ff_norm", y, xa32, M)
            self.tick("norms")
            self.gate_w(nm + "pg", xa, ple, q32, l, M)
            self.mm_w(nm + "pp", self.wb[2], y, D, PL, M)
            self.tick("per-layer gate")
            self.norm_add_w[True, True](l, "ple_norm", "l" + String(l + 1) + ".in_norm", y, xa32, M)
            self.tick("norms")
        # the KV-shared layers for the last row alone, as a decode step runs them
        var x1 = self.px.create_sub_buffer[DType.float32]((n - 1) * D, D)
        self.gemv("ple_proj", self.xin1, self.proj, D, self.L * PL)
        ctx.enqueue_function[g4k.ple_prep](self.proj, self.raw1, self.floats["ple_norm"], self.ple,
                                           Float32(1.0 / sqrt(Float64(D))), grid_dim=self.L, block_dim=64)
        ctx.enqueue_function[g4k.rmsnorm](x1, self.floats["l" + String(self.shared0) + ".in_norm"], self.xn, Int32(D),
                                          grid_dim=1, block_dim=64)
        for l in range(self.shared0, self.L):
            self.layer(l, n - 1, x1, self.xn, self.ple)
        self.head(self.xn)
        self.tick("last row")

    def attention_h(self, l: Int, p0: Int, count: Int, R: Int, hd: Int, stride: Int, own: Bool, win: Int32) raises:
        """The batch's attention with g85's fp16 matrix products: q (and, for a layer with its own K/V, the caches) in
        fp16, S = Q K^T in fp32, P in fp16, P V into patt."""
        var ctx = self.ctx
        var H = self.H
        var KVH = self.KVH
        var src = self.plan[l].src
        var kcap = self.CAP + PAD
        var pk = p0 + R  # the batch reads keys 0 .. p0 + R - 1
        if pk > kcap:
            raise Error("g85: positions past the cache")
        var nq = Int32(H // KVH)
        var qh32 = self.qh.create_sub_buffer[DType.uint32](0, len(self.qh) // 2)
        ctx.enqueue_function[g85.to_h](self.pqkv, qh32, Int32(R), Int32(H * hd), Int32(stride), Int32(H * hd),
                                       grid_dim=groups(R * H * hd // 2, 256), block_dim=256)
        var kh = self.kh[src]
        var vt = self.vth[src]
        if own:
            var w = KVH * hd
            ctx.enqueue_function[g85.to_h](self.kc[src], kh.create_sub_buffer[DType.uint32](0, len(kh) // 2), Int32(pk),
                                           Int32(w), Int32(w), Int32(w), grid_dim=groups(pk * w // 2, 256),
                                           block_dim=256)
            ctx.enqueue_function[g85.vt_h](self.vc[src], vt.create_sub_buffer[DType.uint32](0, len(vt) // 2),
                                           Int32(pk), Int32(w), Int32(kcap), grid_dim=groups(pk * w // 2, 256),
                                           block_dim=256)
        if hd == 256:
            ctx.enqueue_function[g85.p_scores_h[256]](self.qh, kh, self.pscores, Int32(p0), win, nq, Int32(KVH),
                                                      Int32(H), Int32(kcap), grid_dim=Dim(R // 64, H, pk // 64),
                                                      block_dim=64)
        else:
            ctx.enqueue_function[g85.p_scores_h[512]](self.qh, kh, self.pscores, Int32(p0), win, nq, Int32(KVH),
                                                      Int32(H), Int32(kcap), grid_dim=Dim(R // 64, H, pk // 64),
                                                      block_dim=64)
        ctx.enqueue_function[g85.p_softmax_h](self.pscores, self.ph.create_sub_buffer[DType.uint32](0, len(self.ph) // 2),
                                              Int32(p0), Int32(count), win, Int32(H), Int32(kcap),
                                              grid_dim=Dim(H, R), block_dim=64)
        if hd == 256:
            ctx.enqueue_function[g85.p_values_h[256]](self.ph, vt, self.patt, Int32(p0), win, nq, Int32(KVH),
                                                      Int32(H), Int32(kcap), grid_dim=Dim(R // 64, H * 4),
                                                      block_dim=64)
        else:
            ctx.enqueue_function[g85.p_values_h[512]](self.ph, vt, self.patt, Int32(p0), win, nq, Int32(KVH),
                                                      Int32(H), Int32(kcap), grid_dim=Dim(R // 64, H * 8),
                                                      block_dim=64)

    def prefill_batch(mut self, p0: Int, count: Int, final: Bool) raises:
        var ctx = self.ctx
        var D = self.D
        var H = self.H
        var KVH = self.KVH
        var W = self.L * PL
        var R = groups(count, 128) * 128
        var c = Int32(count)
        var xin = self.xin.create_sub_buffer[DType.float32](p0 * D, R * D)
        var raw = self.plein.create_sub_buffer[DType.float32](p0 * W, R * W)
        self.gemm("ple_proj", xin, self.pproj, W, D, R)
        ctx.enqueue_function[g4k.p_ple_prep](self.pproj, raw, self.floats["ple_norm"], self.pple,
                                             Float32(1.0 / sqrt(Float64(D))), Int32(self.L),
                                             grid_dim=Dim(self.L, count), block_dim=64)
        self.tick("per-layer inputs")
        ctx.enqueue_function[g4k.p_start](xin, self.px, self.floats["l0.in_norm"], self.pxn, Int32(D),
                                          grid_dim=count, block_dim=64)
        self.tick("norms")
        for l in range(self.L):
            if self.prune and l == self.shared0:
                if not final:
                    return  # the later layers' rows feed no K/V and no logits
                var last = count - 1
                var x1 = self.px.create_sub_buffer[DType.float32](last * D, D)
                var xn1 = self.pxn.create_sub_buffer[DType.float32](last * D, D)
                var ple1 = self.pple.create_sub_buffer[DType.float32](last * W, W)
                for k in range(l, self.L):
                    self.layer(k, p0 + last, x1, xn1, ple1)
                self.head(xn1)
                self.tick("last row")
                return
            var n = "l" + String(l) + "."
            var hd = self.plan[l].hd
            var f = self.plan[l].f
            var src = self.plan[l].src
            var own = src == l
            var heads = (H + 2 * KVH) if own else H
            var stride = heads * hd
            var qn = self.floats[n + "q_norm"]
            var kn = self.floats[n + "k_norm"] if own else qn
            var kc = self.kc[src]
            var vc = self.vc[src]
            self.gemm(n + "qkv", self.pxn, self.pqkv, stride, D, R)
            self.tick("q/k/v")
            var table = self.rope_s if self.plan[l].sliding else self.rope_f
            ctx.enqueue_function[g4k.p_qk_norm_rope](self.pqkv, qn, kn, table, kc, vc, Int32(p0), Int32(H),
                                                     Int32(KVH), Int32(hd), Int32(stride),
                                                     grid_dim=Dim(heads, count), block_dim=64)
            if own and self.kv16:  # decode reads the fp16 copies (and so do layers shared0.. for the last row)
                var w = KVH * hd
                ctx.enqueue_function[g4k.to_h_rows](kc, self.k16[l], Int32(p0 * w), Int32(count * w),
                                                    grid_dim=groups(count * w, 64), block_dim=64)
                ctx.enqueue_function[g4k.to_h_rows](vc, self.v16[l], Int32(p0 * w), Int32(count * w),
                                                    grid_dim=groups(count * w, 64), block_dim=64)
            self.tick("q/k norm + rope")
            var win = Int32(self.WIN if self.plan[l].sliding else 0)
            var kcap = Int32(self.CAP + PAD)
            var nq = Int32(H // KVH)
            if self.gfa:
                self.attention_h(l, p0, count, R, hd, stride, own, win)
            else:
                if hd == 256:
                    ctx.enqueue_function[g4k.p_scores_mma[256]](self.pqkv, kc, self.pscores, Int32(p0), win, nq,
                                                                Int32(KVH), Int32(stride), Int32(H), kcap,
                                                                grid_dim=Dim(R // 64, H), block_dim=64)
                elif hd == 512:
                    ctx.enqueue_function[g4k.p_scores_mma[512]](self.pqkv, kc, self.pscores, Int32(p0), win, nq,
                                                                Int32(KVH), Int32(stride), Int32(H), kcap,
                                                                grid_dim=Dim(R // 64, H), block_dim=64)
                else:
                    raise Error("head dim: 256 or 512")
                ctx.enqueue_function[g4k.p_softmax](self.pscores, Int32(p0), c, win, Int32(H), kcap,
                                                    grid_dim=Dim(H, R), block_dim=64)
                if hd == 256:
                    ctx.enqueue_function[g4k.p_values_mma[256]](self.pscores, vc, self.patt, Int32(p0), win, nq,
                                                                Int32(KVH), Int32(H), kcap,
                                                                grid_dim=Dim(R // 64, H * 4), block_dim=64)
                else:
                    ctx.enqueue_function[g4k.p_values_mma[512]](self.pscores, vc, self.patt, Int32(p0), win, nq,
                                                                Int32(KVH), Int32(H), kcap,
                                                                grid_dim=Dim(R // 64, H * 8), block_dim=64)
            self.tick("attention, sliding" if self.plan[l].sliding else "attention, full")
            self.gemm(n + "o", self.patt, self.ptmp, D, H * hd, R)
            self.tick("o")
            var sc = self.floats[n + "scalar"]
            ctx.enqueue_function[g4k.p_norm_add](self.px, self.ptmp, self.floats[n + "post_attn_norm"], sc,
                                                 self.floats[n + "pre_ff_norm"], self.pxn, Int32(D), Int32(2),
                                                 grid_dim=count, block_dim=64)
            self.tick("norms")
            self.gemm(n + "gu", self.pxn, self.pgu, 2 * f, D, R)
            self.tick("gate/up")
            ctx.enqueue_function[g4k.p_gelu_mul](self.pgu, self.pa, Int32(f), c, grid_dim=groups(count * f, 64),
                                                 block_dim=64)
            self.tick("gelu")
            self.gemm(n + "down", self.pa, self.ptmp, D, f, R)
            self.tick("down")
            ctx.enqueue_function[g4k.p_norm_add](self.px, self.ptmp, self.floats[n + "post_ff_norm"], sc, sc, self.pxn,
                                                 Int32(D), Int32(0), grid_dim=count, block_dim=64)
            self.tick("norms")
            self.gemm(n + "pg", self.px, self.ppg, PL, D, R)
            ctx.enqueue_function[g4k.p_ple_gate_mul](self.ppg, self.pple, Int32(l * PL), self.ppa, c,
                                                     Int32(self.L), grid_dim=groups(count * PL, 64), block_dim=64)
            self.gemm(n + "pp", self.ppa, self.ptmp, D, PL, R)
            self.tick("per-layer gate")
            var wn = self.floats["l" + String(l + 1) + ".in_norm"] if l + 1 < self.L else self.floats["final_norm"]
            ctx.enqueue_function[g4k.p_norm_add](self.px, self.ptmp, self.floats[n + "ple_norm"], sc, wn, self.pxn,
                                                 Int32(D), Int32(3), grid_dim=count, block_dim=64)
            self.tick("norms")
        self.head(self.pxn.create_sub_buffer[DType.float32]((count - 1) * D, D))
