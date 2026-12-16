# π0 (lerobot/pi0_base) on the Adreno 850's matrix units: pi0/model.mojo's forward pass (same stages, inputs and
# masks) with AdrenoBLAS's recipes, as pi0/kernels/p85.mojo describes. Every projection's weights are fp16 (the
# checkpoint's values rounded once at load) in K-contiguous tiles, its X fp16 in the same tiles (pack_x), its
# products on the matrix units with fp16 accumulators over K chunks summed in fp32; the residual streams, norms and
# softmax stay fp32. The suffix's small projections (state, action in/out, time MLP) stay on vla/kernels' fp32 path.
#
#   vision()  SigLIP So400m over the 3 cameras (768 rows): LayerNorm -> qkv (+ bias) -> 48 attention batches ->
#             o (+ bias, residual) -> LayerNorm -> fc1 (+ bias, GELU, packed) -> fc2 (+ bias, residual)
#   prefix()  Gemma 2B's 18 layers over 896 rows (816 used): RMSNorm -> qkv -> RoPE into the fp16 K cache and
#             transposed V -> attention (8 query heads x 896 rows against the one K/V head) -> o (+ residual) ->
#             RMSNorm -> gate|up with GeGLU -> down (+ residual)
#   step(s)   the expert's 18 layers on the 64 suffix rows against the prefix's cache and its own K/V, split-K on
#             the narrow products (64 rows leave few column blocks)
from std.collections import Dict
from std.ffi import OwnedDLHandle
from std.math import cos, exp, sin, sqrt
from std.os import getenv
from std.sys import size_of
from max.gpu.host import DeviceBuffer, DeviceContext, Dim

from host import AUTO, WIDE, Scratch, Weights, attend, groups, lin, one
from safetensors import Checkpoint
import lkh
import p85
import vrow
import vgemm
from vgemm import NONE, SILU
from model import (ADIM, AROWS, CHUNK, D, ED, EF, EMBED, EP, EPS_G, EPS_V, F, GP, H, HD, IMG, INF, KP, KVROWS, L,
                   MAXPOS, NCAM, NLANG, NPATCH, PATCH, PLEN, PROWS, QKV, STATE_ROW, STEPS, VD, VF, VH, VHD, VL, VP,
                   VROWS, now_ms)

comptime VKP = 640  # a patch's 588 values, zero-padded to a multiple of 128
comptime VFP = 4352  # SigLIP's MLP width 4304, zero-padded to a multiple of 128
comptime VQ = 80  # SigLIP's head dim 72 padded for Q K^T (16-deep steps)
comptime VV = 128  # ... and for P V (64-wide tiles)
comptime NB = NCAM * VH  # SigLIP's attention batches: 3 images x 16 heads
comptime PA = (PLEN + 63) // 64 * 64  # 832: the expert's K and V rows follow the prefix's from here
comptime XA = PROWS * D  # the largest R-tile X but the MLPs' (halves)
comptime XB = PROWS * F  # the down products' X
comptime OUT = PROWS * D  # attention outputs (fp32)
comptime SC = H * PROWS * PROWS  # scores / probabilities: the prefix's 8 x 896 rows of 896 keys (largest)
comptime F16 = DType.float16  # the products' accumulators: fp16 (1.5x the fp32 rate with K known at compile time) ...
comptime F32 = DType.float32  # ... or fp32, by product (PI85_F32)


struct Pi85(Movable):
    var ctx: DeviceContext
    var w: Weights[DType.uint16, False]  # norms, biases, positions (fp32); the suffix's small projections (bf16)
    var h: Dict[String, DeviceBuffer[DType.float16]]  # the big matrices, fp16 in pack_x's tiles, zero-padded
    var s: Scratch  # for the small projections (host.lin)
    var path: String
    var embed_offset: Int
    var hbytes: Int  # fp16 weight bytes on the device
    # inputs
    var pix: DeviceBuffer[DType.float32]
    var lang: List[Float32]
    var langd: DeviceBuffer[DType.float32]  # lang on the device (a graph cannot copy from the host)
    var lib: OwnedDLHandle  # the driver plugin (MODULAR_DRIVER_PLUGINS' path), for the graph calls
    var graphs: Bool  # run chunk() as a recorded graph (PI85_GRAPH=1; no faster: the GPU, not launching, is the limit)
    var graph: Int  # its id; 0 before the first chunk(), -1 after it (recorded by the second)
    var st: DeviceBuffer[DType.float32]
    var xt: DeviceBuffer[DType.float32]
    # shared scratch
    var xa: DeviceBuffer[DType.float16]  # R tiles: a product's X
    var xb: DeviceBuffer[DType.float16]  # R tiles: fc2's and the down products' X
    var part: DeviceBuffer[DType.float32]  # the products' partial C (fp32 accumulators) ...
    var part16: DeviceBuffer[DType.float16]  # ... the same memory for fp16 ones
    var f32: List[String]  # the products with fp32 accumulators (PI85_F32: names as in wide())
    var sc: DeviceBuffer[DType.float32]  # attention scores
    var pr: DeviceBuffer[DType.float16]  # attention probabilities
    var o: DeviceBuffer[DType.float32]  # attention outputs
    # vision
    var xp: DeviceBuffer[DType.float32]
    var vx: DeviceBuffer[DType.float32]
    var vxn: DeviceBuffer[DType.float32]
    var vq: DeviceBuffer[DType.float32]
    var qv: DeviceBuffer[DType.float16]
    var kv: DeviceBuffer[DType.float16]
    var vtv: DeviceBuffer[DType.float16]
    # prefix and expert
    var tx: DeviceBuffer[DType.float32]
    var qh: DeviceBuffer[DType.float16]
    var kh: List[DeviceBuffer[DType.float16]]  # per layer: K after RoPE, [KVROWS][HD]
    var vt: List[DeviceBuffer[DType.float16]]  # per layer: V transposed, [HD][KVROWS]
    var sp: DeviceBuffer[DType.float32]
    var at: DeviceBuffer[DType.float32]
    var eh: DeviceBuffer[DType.float32]
    var xe: DeviceBuffer[DType.float32]
    var xen: DeviceBuffer[DType.float32]
    var vel: DeviceBuffer[DType.float32]  # v_t, [64][64]
    # tables and masks
    var rcos: DeviceBuffer[DType.float32]
    var rsin: DeviceBuffer[DType.float32]
    var temb: DeviceBuffer[DType.float32]
    var klev: DeviceBuffer[DType.float32]
    var qlev: DeviceBuffer[DType.float32]
    var eqlev: DeviceBuffer[DType.float32]
    var ppos: DeviceBuffer[DType.int32]
    var epos: DeviceBuffer[DType.int32]
    var prefix_valid: Int
    # K chunks of the products (PI85_CH=<down>,<expert qkv>,<expert o>,<expert down>)
    var ch_down: Int
    var ch_eqkv: Int
    var ch_eo: Int
    var ch_edown: Int
    var pa: Int  # the prefix rows computed, a multiple of 64 from PLEN to PROWS (PI85_PA, default PROWS: with 832 a
    # 2-row-tile workgroup's idle subgroup made Gemma's gate|up ~1.5x slower, pi0/test85.mojo's gu_live)
    var fa_on: List[String]  # stages whose attention runs as p85.fa (PI85_FA: v, g, e; default v)
    var fuse: Bool  # finish in the products' epilogues where possible (PI85_FUSE=0: no)
    var ch_fc2: Int  # SigLIP fc2's K chunks (PI85_FC2, default 1)
    var sync_layers: Bool  # wait after each prefix layer (PI85_SYNC=1; costs ~40 ms)
    var vdebug: Bool  # PI85_VDEBUG=1: SigLIP's matrices also as bf16 for vla/kernels' fp32 path (vision_debug)
    var skip: List[String]  # PI85_SKIP: operations left out, to time the rest (results are wrong)
    var prof: Dict[String, Float64]
    var profiling: Bool
    var last: Float64

    def __init__(out self, ctx: DeviceContext, path: String, gemma: Bool = True) raises:
        """gemma=False: no Gemma 2B weights on the device; the prefix's K/V come from elsewhere (pi0npu85: the NPU)."""
        self.ctx = ctx
        self.w = Weights[DType.uint16, False](ctx)
        self.h = Dict[String, DeviceBuffer[DType.float16]]()
        var vdbg = getenv("PI85_VDEBUG") == "1"  # (the fp32 path's SigLIP needs a larger staging buffer)
        self.s = Scratch(ctx, VROWS * VFP if vdbg else AROWS * 2 * EF, 4 * PROWS * D, 0, 256, 448, 64, 8192)
        self.path = path
        self.embed_offset = 0
        self.hbytes = 0
        self.pix = ctx.enqueue_create_buffer[DType.float32](NCAM * 3 * IMG * IMG)
        self.lang = List[Float32](length=NLANG * D, fill=0)
        self.langd = ctx.enqueue_create_buffer[DType.float32](NLANG * D)
        self.graph = 0
        self.graphs = False
        self.lib = OwnedDLHandle()
        if getenv("PI85_GRAPH") == "1":
            var spec = getenv("MODULAR_DRIVER_PLUGINS")
            var at = spec.find("@")
            if at >= 0:
                self.lib = OwnedDLHandle(String(spec[byte=at + 1:]))
                self.graphs = self.lib.check_symbol("M_driver_vulkan_graph_begin")
        self.st = ctx.enqueue_create_buffer[DType.float32](AROWS * ADIM)
        self.xt = ctx.enqueue_create_buffer[DType.float32](AROWS * ADIM)
        self.xa = ctx.enqueue_create_buffer[DType.float16](max(XA, VROWS * VD))
        self.xb = ctx.enqueue_create_buffer[DType.float16](max(XB, VROWS * VFP))
        self.part = ctx.enqueue_create_buffer[DType.float32](max(8 * PROWS * D, VROWS * VFP))
        self.part16 = self.part.create_sub_buffer[DType.float16](0, 2 * len(self.part))
        self.f32 = List[String]()
        var f32 = getenv("PI85_F32", "patch,v.qkv,v.o,v.fc1,v.fc2,proj,g.qkv,g.o,g.down")
        if f32 == "all":
            f32 = "patch,v.qkv,v.o,v.fc1,v.fc2,proj,g.qkv,g.o,g.down,e.qkv,e.o,e.down"
        for name in f32.split(","):
            if name:
                self.f32.append(String(name))
        self.sc = ctx.enqueue_create_buffer[DType.float32](SC)
        self.pr = ctx.enqueue_create_buffer[DType.float16](SC)
        self.o = ctx.enqueue_create_buffer[DType.float32](max(OUT, VROWS * VH * VV))
        self.xp = ctx.enqueue_create_buffer[DType.float32](VROWS * KP)
        self.vx = ctx.enqueue_create_buffer[DType.float32](VROWS * VD)
        self.vxn = ctx.enqueue_create_buffer[DType.float32](VROWS * VD)
        self.vq = ctx.enqueue_create_buffer[DType.float32](VROWS * 3 * VD)
        self.qv = ctx.enqueue_create_buffer[DType.float16](NB * NPATCH * VQ)
        self.kv = ctx.enqueue_create_buffer[DType.float16](NB * NPATCH * VQ)
        self.vtv = ctx.enqueue_create_buffer[DType.float16](NB * VV * NPATCH)
        self.tx = ctx.enqueue_create_buffer[DType.float32](PROWS * D)
        self.qh = ctx.enqueue_create_buffer[DType.float16](H * PROWS * HD)
        self.kh = List[DeviceBuffer[DType.float16]]()
        self.vt = List[DeviceBuffer[DType.float16]]()
        for _ in range(L):
            self.kh.append(ctx.enqueue_create_buffer[DType.float16](KVROWS * HD))
            self.vt.append(ctx.enqueue_create_buffer[DType.float16](HD * KVROWS))
        self.sp = ctx.enqueue_create_buffer[DType.float32](AROWS * ED)
        self.at = ctx.enqueue_create_buffer[DType.float32](AROWS * 2 * ED)
        self.eh = ctx.enqueue_create_buffer[DType.float32](AROWS * ED)
        self.xe = ctx.enqueue_create_buffer[DType.float32](AROWS * ED)
        self.xen = ctx.enqueue_create_buffer[DType.float32](AROWS * ED)
        self.vel = ctx.enqueue_create_buffer[DType.float32](AROWS * 64)
        self.rcos = ctx.enqueue_create_buffer[DType.float32](MAXPOS * HD // 2)
        self.rsin = ctx.enqueue_create_buffer[DType.float32](MAXPOS * HD // 2)
        self.temb = ctx.enqueue_create_buffer[DType.float32](STEPS * ED)
        self.klev = ctx.enqueue_create_buffer[DType.float32](KVROWS)
        self.qlev = ctx.enqueue_create_buffer[DType.float32](PROWS)
        self.eqlev = ctx.enqueue_create_buffer[DType.float32](AROWS)
        self.ppos = ctx.enqueue_create_buffer[DType.int32](PROWS)
        self.epos = ctx.enqueue_create_buffer[DType.int32](AROWS)
        self.prefix_valid = 0
        self.ch_down = 1
        self.ch_eqkv = 2
        self.ch_eo = 8
        self.ch_edown = 8
        var ch = getenv("PI85_CH")
        if ch:
            var f = ch.split(",")
            self.ch_down = Int(f[0])
            self.ch_eqkv = Int(f[1])
            self.ch_eo = Int(f[2])
            self.ch_edown = Int(f[3])
        self.sync_layers = getenv("PI85_SYNC") == "1"
        self.fuse = getenv("PI85_FUSE") != "0"
        self.pa = Int(getenv("PI85_PA", String(PROWS)))
        if self.pa % 64 != 0 or self.pa < PLEN or self.pa > PROWS:
            raise Error("PI85_PA: a multiple of 64 from " + String(PLEN) + " to " + String(PROWS))
        self.fa_on = List[String]()
        for item in getenv("PI85_FA", "v").split(","):
            self.fa_on.append(String(item))
        self.ch_fc2 = Int(getenv("PI85_FC2", "1"))
        self.vdebug = getenv("PI85_VDEBUG") == "1"
        self.skip = List[String]()
        for name in getenv("PI85_SKIP").split(","):
            if name:
                self.skip.append(String(name))
        self.prof = Dict[String, Float64]()
        self.profiling = False
        self.last = 0
        for buf in [self.st, self.xt, self.at, self.eh, self.xe, self.xen, self.tx, self.vel]:
            ctx.enqueue_memset(buf, Float32(0))
        for buf in [self.qv, self.kv, self.vtv, self.xa, self.xb]:
            ctx.enqueue_memset(buf, Float16(0))
        for l in range(L):
            ctx.enqueue_memset(self.kh[l], Float16(0))
            ctx.enqueue_memset(self.vt[l], Float16(0))
        self.load(path, gemma)
        self.time_embedding()

    # ---- weights -------------------------------------------------------------------------------------------

    def up16(mut self, ck: Checkpoint, f: FileHandle, key: String, names: List[String], k: Int, kp: Int = 0,
             np: Int = 0) raises:
        """The fp32 tensors `names` (rows of k values), concatenated by rows, as fp16 W (np >= their rows x kp >= k,
        zeros beyond) in pack_x's tiles (p85.mm_rck's B): the device buffer h[key]. Each tensor starts at a row
        that is a multiple of 64."""
        var kpad = kp if kp > 0 else k
        if kpad % 16 != 0:
            raise Error(key + ": k must pad to a multiple of 16")
        var n = 0
        for nm in names:
            if ck.dtypes[nm] != "F32":
                raise Error(key + ": expected fp32, got " + ck.dtypes[nm])
            n += ck.sizes[nm] // 4 // k
        var npad = np if np > 0 else n
        if npad % 64 != 0:
            raise Error(key + ": rows must pad to a multiple of 64")
        var buf = self.ctx.enqueue_create_buffer[DType.float16](npad * kpad)
        self.ctx.enqueue_memset(buf, Float16(0))
        var at = 0
        for nm in names:
            if at % 64 != 0:
                raise Error(key + ": a tensor starts inside a 64-row tile")
            var raw = ck.read(f, nm)
            var src = raw.unsafe_ptr().unsafe_bitcast[Float32]()
            var rows = len(raw) // 4 // k
            var rpad = (rows + 63) // 64 * 64
            var host = List[Float16](length=rpad * kpad, fill=0)
            var dst = host.unsafe_ptr()
            var kt = kpad // 16
            for r in range(rows):
                var sr = src + r * k
                var base = (r // 64) * kt * 1024 + (r % 64) * 16
                for c in range(kt):
                    var d = dst + base + c * 1024
                    if 16 * c + 16 <= k:
                        d.store(0, sr.load[width=16](16 * c).cast[DType.float16]())
                    else:
                        for j in range(16):
                            if 16 * c + j < k:
                                d[j] = sr[16 * c + j].cast[DType.float16]()
            self.ctx.enqueue_copy(buf.create_sub_buffer[DType.float16](at * kpad, rpad * kpad), host.unsafe_ptr())
            self.ctx.synchronize()
            at += rows
        self.hbytes += npad * kpad * 2
        self.h[key] = buf

    def pad32(mut self, key: String, n: Int, npad: Int) raises:
        """floats[key] (n values) zero-padded to npad, in place."""
        var buf = self.ctx.enqueue_create_buffer[DType.float32](npad)
        self.ctx.enqueue_memset(buf, Float32(0))
        self.ctx.enqueue_copy(buf.create_sub_buffer[DType.float32](0, n), self.w.floats[key])
        self.w.floats[key] = buf

    def load(mut self, path: String, gemma: Bool = True) raises:
        var ck = Checkpoint(path)
        var f = open(path, "r")
        var pe = VP + "embeddings."
        self.up16(ck, f, "patch.w", one(pe + "patch_embedding.weight"), KP, VKP)
        self.w.upload(ck, f, "patch.b", one(pe + "patch_embedding.bias"), mode=WIDE)
        self.w.upload(ck, f, "pos", one(pe + "position_embedding.weight"), mode=WIDE)
        for l in range(VL):
            var p = VP + "encoder.layers." + String(l) + "."
            var v = "v" + String(l) + "."
            for nm in ["layer_norm1.weight", "layer_norm1.bias", "layer_norm2.weight", "layer_norm2.bias",
                       "self_attn.out_proj.bias", "mlp.fc1.bias", "mlp.fc2.bias"]:
                self.w.upload(ck, f, v + String(nm), one(p + String(nm)), mode=WIDE)
            self.pad32(v + "mlp.fc1.bias", VF, VFP)
            self.up16(ck, f, v + "qkv.w", [p + "self_attn.q_proj.weight", p + "self_attn.k_proj.weight",
                                          p + "self_attn.v_proj.weight"], VD)
            self.w.upload(ck, f, v + "qkv.b", [p + "self_attn.q_proj.bias", p + "self_attn.k_proj.bias",
                                          p + "self_attn.v_proj.bias"], mode=WIDE)
            self.up16(ck, f, v + "o.w", one(p + "self_attn.out_proj.weight"), VD)
            self.up16(ck, f, v + "fc1.w", one(p + "mlp.fc1.weight"), VD, 0, VFP)
            self.up16(ck, f, v + "fc2.w", one(p + "mlp.fc2.weight"), VF, VFP)
            if self.vdebug:
                self.w.upload(ck, f, "r." + v + "qkv.w", [p + "self_attn.q_proj.weight", p + "self_attn.k_proj.weight",
                                                  p + "self_attn.v_proj.weight"], VD, mode=AUTO)
                self.w.upload(ck, f, "r." + v + "o.w", one(p + "self_attn.out_proj.weight"), VD, mode=AUTO)
                self.w.upload(ck, f, "r." + v + "fc1.w", one(p + "mlp.fc1.weight"), VD, mode=AUTO)
                self.w.upload(ck, f, "r." + v + "fc2.w", one(p + "mlp.fc2.weight"), VF, mode=AUTO)
        self.w.upload(ck, f, "post.w", one(VP + "post_layernorm.weight"), mode=WIDE)
        self.w.upload(ck, f, "post.b", one(VP + "post_layernorm.bias"), mode=WIDE)
        var mm = "paligemma_with_expert.paligemma.model.multi_modal_projector.linear."
        self.up16(ck, f, "proj.w", one(mm + "weight"), VD)
        self.w.upload(ck, f, "proj.b", one(mm + "bias"), mode=WIDE)
        for l in range(L):
            for which in range(0 if gemma else 1, 2):  # Gemma 2B, then the expert
                var p = (GP if which == 0 else EP) + "layers." + String(l) + "."
                var t = ("g" if which == 0 else "e") + String(l) + "."
                var width = D if which == 0 else ED
                self.w.upload(ck, f, t + "in", one(p + "input_layernorm.weight"), mode=WIDE)
                self.w.upload(ck, f, t + "post", one(p + "post_attention_layernorm.weight"), mode=WIDE)
                self.up16(ck, f, t + "qkv", [p + "self_attn.q_proj.weight", p + "self_attn.k_proj.weight",
                                            p + "self_attn.v_proj.weight"], width)
                self.up16(ck, f, t + "o", one(p + "self_attn.o_proj.weight"), H * HD)
                self.up16(ck, f, t + "gu", [p + "mlp.gate_proj.weight", p + "mlp.up_proj.weight"], width)
                self.up16(ck, f, t + "down", one(p + "mlp.down_proj.weight"), F if which == 0 else EF)
        self.w.upload(ck, f, "enorm", one(EP + "norm.weight"), mode=WIDE)
        var kdim: List[Int] = [ADIM, ADIM, ED, 2 * ED, ED]
        var projs: List[String] = ["state_proj", "action_in_proj", "action_out_proj", "action_time_mlp_in",
                                   "action_time_mlp_out"]
        for i in range(len(projs)):
            self.w.upload(ck, f, projs[i] + ".w", one(projs[i] + ".weight"), kdim[i], mode=AUTO)
            self.w.upload(ck, f, projs[i] + ".b", one(projs[i] + ".bias"), mode=WIDE)
        f.close()
        if ck.dtypes[EMBED] != "F32":
            raise Error("the embedding is not fp32")
        self.embed_offset = ck.offsets[EMBED]

    def time_embedding(mut self) raises:
        """As pi0/model.mojo: each Euler step's sinusoidal time embedding, computed on the CPU in float64."""
        var host = List[Float32](length=STEPS * ED, fill=0)
        comptime HALF = ED // 2
        for s in range(STEPS):
            var t = Float64(Float32(1.0 + Float64(s) * (-1.0 / Float64(STEPS))))
            for i in range(HALF):
                var step = 1.0 / Float64(HALF - 1)
                var frac = Float64(i) * step if i < HALF // 2 else 1.0 - Float64(HALF - 1 - i) * step
                var period = 0.004 * (4.0 / 0.004) ** frac
                var x = 1.0 / period * 2.0 * 3.141592653589793 * t
                host[s * ED + i] = Float32(sin(x))
                host[s * ED + HALF + i] = Float32(cos(x))
        self.ctx.enqueue_copy(self.temb, host.unsafe_ptr())
        self.ctx.synchronize()

    # ---- inputs (as pi0/model.mojo) ------------------------------------------------------------------------

    def set_inputs(mut self, pixels: List[Float32], tokens: List[Int32], lang_mask: List[Int32], state: List[Float32],
                   noise: List[Float32], rope: List[Float32]) raises:
        var ctx = self.ctx
        ctx.enqueue_copy(self.pix, pixels.unsafe_ptr())
        ctx.enqueue_copy(self.st.create_sub_buffer[DType.float32](0, ADIM), state.unsafe_ptr())
        ctx.enqueue_copy(self.xt.create_sub_buffer[DType.float32](0, CHUNK * ADIM), noise.unsafe_ptr())
        ctx.enqueue_copy(self.rcos, rope.unsafe_ptr())
        ctx.enqueue_copy(self.rsin, rope.unsafe_ptr() + MAXPOS * HD // 2)
        var f = open(self.path, "r")
        var scale = Float32(sqrt(Float64(D)))
        for r in range(NLANG):
            _ = f.seek(self.embed_offset + Int(tokens[r]) * D * 4)
            var row = f.read_bytes(D * 4)
            var src = row.unsafe_ptr().unsafe_bitcast[Float32]()
            for j in range(D):
                self.lang[r * D + j] = src[j] * scale
        f.close()
        ctx.enqueue_copy(self.langd, self.lang.unsafe_ptr())
        var klev = List[Float32](length=KVROWS, fill=INF)
        var qlev = List[Float32](length=PROWS, fill=-1)
        var ppos = List[Int32](length=PROWS, fill=0)
        var valid = 0
        for r in range(PLEN):
            var ok = r < VROWS or lang_mask[r - VROWS] != 0
            if ok:
                valid += 1
                klev[r] = 0
                qlev[r] = 0
            ppos[r] = Int32(max(valid - 1, 0))
        var eqlev = List[Float32](length=AROWS, fill=-1)
        var epos = List[Int32](length=AROWS, fill=0)
        for i in range(AROWS):
            if i < CHUNK:
                epos[i] = Int32(valid + 1 + i)
                eqlev[i] = 2
                klev[PA + i] = 2
            elif i == STATE_ROW:
                epos[i] = Int32(valid)
                eqlev[i] = 1
                klev[PA + i] = 1
            else:
                epos[i] = Int32(valid + i)
        ctx.enqueue_copy(self.klev, klev.unsafe_ptr())
        ctx.enqueue_copy(self.qlev, qlev.unsafe_ptr())
        ctx.enqueue_copy(self.eqlev, eqlev.unsafe_ptr())
        ctx.enqueue_copy(self.ppos, ppos.unsafe_ptr())
        ctx.enqueue_copy(self.epos, epos.unsafe_ptr())
        ctx.synchronize()
        self.prefix_valid = valid

    # ---- launches ------------------------------------------------------------------------------------------

    def tick(mut self, label: String) raises:
        if not self.profiling:
            return
        self.ctx.synchronize()
        var t = now_ms()
        self.prof[label] = self.prof.get(label, 0.0) + t - self.last
        self.last = t

    def on(self, name: String) -> Bool:
        return name not in self.skip

    def wide(self, name: String) -> Bool:
        """Whether product `name` accumulates in fp32: patch, v.qkv, v.o, v.fc1, v.fc2, proj, g.qkv, g.o, g.down,
        e.qkv, e.o, e.down (PI85_F32, a comma list or "all"; default SigLIP's, the projector's and Gemma's: the
        expert's in fp16 left the actions as close to PyTorch's, SigLIP's or Gemma's in fp16 did not). Gate|up (GeGLU)
        is always fp16."""
        return name in self.f32

    def mm[K: Int, CH: Int, AD: DType](self, x: DeviceBuffer[DType.float16], w: String, n: Int, rows: Int,
                                       live: Int) raises:
        """part[z] = X[:, chunk z] W[:, chunk z]^T for CH chunks of K (p85.mm_rck): X R tiles of K columns, W = h[w]
        tiled; AD the accumulators' type (part or part16)."""
        comptime KC = K // CH
        comptime assert K % CH == 0 and KC % 16 == 0, "mm: K chunks"
        if n % 64 != 0 or rows % 64 != 0:
            raise Error("mm " + w + ": shapes")
        if CH * rows * n > len(self.part) or len(self.h[w]) < n * K or len(x) < rows * K:
            raise Error("mm " + w + ": buffers")
        var wt = self.h[w]
        var p = self.part.create_sub_buffer[AD](0, len(self.part) * 4 // size_of[AD]())
        var ctx = self.ctx
        comptime if AD == DType.float32:  # (pi0/test85.mojo's sweep at Gemma's down and qkv)
            if rows % 128 == 0 and K >= 8192:
                ctx.enqueue_function[p85.mm_rck[2, 1, AD, K, KC]](x, wt, p, Int32(n), Int32(rows), Int32(live),
                                                                 grid_dim=Dim(n // 64, rows // 128, CH), block_dim=128)
            else:
                ctx.enqueue_function[p85.mm_rck[1, 1, AD, K, KC]](x, wt, p, Int32(n), Int32(rows), Int32(live),
                                                                 grid_dim=Dim(n // 64, rows // 64, CH), block_dim=64)
        else:
            if rows % 128 == 0 and n % 128 == 0:
                ctx.enqueue_function[p85.mm_rck[2, 2, AD, K, KC]](x, wt, p, Int32(n), Int32(rows), Int32(live),
                                                                 grid_dim=Dim(n // 128, rows // 128, CH), block_dim=256)
            elif rows % 128 == 0:
                ctx.enqueue_function[p85.mm_rck[2, 1, AD, K, KC]](x, wt, p, Int32(n), Int32(rows), Int32(live),
                                                                 grid_dim=Dim(n // 64, rows // 128, CH), block_dim=128)
            else:
                ctx.enqueue_function[p85.mm_rck[1, 1, AD, K, KC]](x, wt, p, Int32(n), Int32(rows), Int32(live),
                                                                 grid_dim=Dim(n // 64, rows // 64, CH), block_dim=64)

    def mmc[K: Int, AD: DType](self, x: DeviceBuffer[DType.float16], w: String, n: Int, rows: Int, ch: Int,
                               live: Int) raises:
        """mm with the chunk count ch (1, 2, 4, 8 or 16) chosen at run time."""
        if ch == 1:
            self.mm[K, 1, AD](x, w, n, rows, live)
            return
        comptime for c in [2, 4, 8, 16]:
            comptime if K % (16 * c) == 0:
                if ch == c:
                    self.mm[K, c, AD](x, w, n, rows, live)
                    return
        raise Error("mmc " + w + ": " + String(ch) + " chunks (1, 2, 4, 8 or 16 that split K into multiples of 16)")

    def prod[K: Int](self, name: String, x: DeviceBuffer[DType.float16], w: String, n: Int, rows: Int,
                     ch: Int = 1, live: Int = 0) raises:
        """Product `name` (see wide) into part (fp32) or part16; rows from live (if not 0) on not computed."""
        if not self.on(name):
            return
        if self.wide(name):
            self.mmc[K, F32](x, w, n, rows, ch, live if live else rows)
        else:
            self.mmc[K, F16](x, w, n, rows, ch, live if live else rows)

    def fin[ACT: Int, BIAS: Bool, RES: Bool, PACK: Bool](self, name: String, bias: String,
                                                        y: DeviceBuffer[DType.float32],
                                                        out_x: DeviceBuffer[DType.float16], n: Int, rows: Int,
                                                        ldy: Int, chunks: Int = 1, count: Int = 0) raises:
        """p85.finish over product `name`'s chunks: + floats[bias] (BIAS), activated, into y (+= with RES) or packed
        into out_x (PACK)."""
        if not self.on(String(name[byte=0:1]) + ".fin"):
            return
        var b = self.w.floats[bias] if BIAS else self.w.floats["pos"]
        var xw = out_x.create_sub_buffer[DType.uint32](0, len(out_x) // 2)
        comptime VW = 4 if RES else 8  # (see p85.finish)
        var a = (Int32(chunks), Int32(rows), Int32(n), Int32(ldy), Int32(count if count else rows))
        if self.wide(name):
            self.ctx.enqueue_function[p85.finish[ACT, BIAS, RES, PACK, F32, VW]](
                self.part, a[0], a[1], a[2], b, y, a[3], xw, a[4], grid_dim=groups(rows * n // VW, 256), block_dim=256)
        else:
            self.ctx.enqueue_function[p85.finish[ACT, BIAS, RES, PACK, F16, VW]](
                self.part16, a[0], a[1], a[2], b, y, a[3], xw, a[4], grid_dim=groups(rows * n // VW, 256),
                block_dim=256)

    def pf[K: Int, ACT: Int, BIAS: Bool, RES: Bool, PACK: Bool](self, name: String, x: DeviceBuffer[DType.float16],
                                                                w: String, bias: String, y: DeviceBuffer[DType.float32],
                                                                out_x: DeviceBuffer[DType.float16], n: Int, rows: Int,
                                                                ldy: Int, ch: Int = 1, live: Int = 0) raises:
        """prod + fin, as one launch (p85.mm_epi) when the product accumulates in fp32 in one chunk (PI85_FUSE=0:
        never); rows from live (if not 0) on are not computed (RES: not added)."""
        comptime assert RES or PACK, "pf: RES or PACK"
        var lv = live if live else rows
        if not (self.fuse and ch == 1 and self.wide(name)):
            self.prod[K](name, x, w, n, rows, ch, lv)
            self.fin[ACT, BIAS, RES, PACK](name, bias, y, out_x, n, rows, ldy, ch, lv)
            return
        if not self.on(name):
            return
        comptime EPI = p85.EPI_RES if RES else p85.EPI_PACK
        self.epi[K, EPI, ACT, BIAS](x, w, n, rows, bias, y, ldy, lv, out_x, lv)

    def epi[K: Int, EPI: Int, ACT: Int, BIAS: Bool](self, x: DeviceBuffer[DType.float16], w: String, n: Int, rows: Int,
                                                   bias: String, y: DeviceBuffer[DType.float32], ldy: Int, count: Int,
                                                   out_x: DeviceBuffer[DType.float16], live: Int = 0) raises:
        """p85.mm_epi launch (tiles as mm's fp32 ones); rows from live (if not 0) on not computed."""
        if n % 64 != 0 or rows % 64 != 0 or len(self.h[w]) < n * K or len(x) < rows * K:
            raise Error("epi " + w + ": shapes")
        var b = self.w.floats[bias] if BIAS else self.w.floats["pos"]
        var xo = out_x.create_sub_buffer[DType.uint32](0, len(out_x) // 2)
        var a = (Int32(n), Int32(ldy), Int32(count))
        var ctx = self.ctx
        if rows % 128 == 0 and K >= 8192:
            ctx.enqueue_function[p85.mm_epi[2, 1, K, EPI, ACT, BIAS]](
                x, self.h[w], a[0], b, y, a[1], a[2], xo, self.qv, self.kv, self.vtv, Int32(live if live else rows), grid_dim=Dim(n // 64, rows // 128),
                block_dim=128)
        else:
            ctx.enqueue_function[p85.mm_epi[1, 1, K, EPI, ACT, BIAS]](
                x, self.h[w], a[0], b, y, a[1], a[2], xo, self.qv, self.kv, self.vtv, Int32(live if live else rows), grid_dim=Dim(n // 64, rows // 64),
                block_dim=64)

    def rope(self, name: String, chunks: Int, rows: Int, pos: DeviceBuffer[DType.int32], l: Int, crow0: Int) raises:
        """p85.rope_heads over product `name`'s chunks: q into qh, k and v into layer l's cache from row crow0."""
        if not self.on(String(name[byte=0:1]) + ".rope"):
            return
        var a = (Int32(chunks), Int32(rows), Int32(crow0), Int32(KVROWS), Float32(0.0625))
        if self.wide(name):
            self.ctx.enqueue_function[p85.rope_heads[F32]](self.part, a[0], a[1], self.rcos, self.rsin, pos, self.qh,
                                                           self.kh[l], self.vt[l], a[2], a[3], a[4], grid_dim=rows,
                                                           block_dim=64)
        else:
            self.ctx.enqueue_function[p85.rope_heads[F16]](self.part16, a[0], a[1], self.rcos, self.rsin, pos,
                                                           self.qh, self.kh[l], self.vt[l], a[2], a[3], a[4],
                                                           grid_dim=rows, block_dim=64)

    def norm[LN: Bool, F32OUT: Bool = False](self, x: DeviceBuffer[DType.float32], w: String, b: String,
                                             y: DeviceBuffer[DType.float32], rows: Int, d: Int, eps: Float32) raises:
        """LayerNorm (LN) or Gemma's RMSNorm of x's rows into xa's R tiles (and y, F32OUT)."""
        var bb = self.w.floats[b] if LN else self.w.floats[w]
        self.ctx.enqueue_function[p85.norm_pack[LN, F32OUT]](
            x, self.w.floats[w], bb, self.xa.create_sub_buffer[DType.uint32](0, rows * d // 2), y, Int32(d), eps,
            grid_dim=rows, block_dim=64)

    def attention[HDP: Int, HDV: Int, MASK: Bool, STAGE: Bool = False](self, q: DeviceBuffer[DType.float16], k: DeviceBuffer[DType.float16],
                                                  v: DeviceBuffer[DType.float16], qlev: DeviceBuffer[DType.float32],
                                                  batches: Int, nq: Int, nk: Int, kstride: Int, vstride: Int, vld: Int,
                                                  qr: Int, hb: Int, hdo: Int, ldo: Int, scale: Float32) raises:
        """Scores, masked softmax and P V (p85.att_*) into self.o: batches of nq query rows against nk keys."""
        var ctx = self.ctx
        if batches * nq * nk > len(self.sc):
            raise Error("attention: scores buffer")
        ctx.enqueue_function[p85.att_scores[HDP, STAGE]](q, k, self.sc, Int32(nq), Int32(nk), Int32(kstride),
                                                  grid_dim=Dim(nq // 64, nk // 64, batches), block_dim=64)
        ctx.enqueue_function[p85.att_softmax[MASK]](self.sc, self.pr.create_sub_buffer[DType.uint32](0, len(self.pr) // 2),
                                                    self.klev, qlev, Int32(nk), Int32(nk), Int32(qr), scale,
                                                    grid_dim=batches * nq, block_dim=64)
        ctx.enqueue_function[p85.att_values[HDV, STAGE]](self.pr, v, self.o, Int32(nq), Int32(nk), Int32(nk), Int32(vstride),
                                                  Int32(vld), Int32(qr), Int32(hb), Int32(hdo), Int32(ldo),
                                                  grid_dim=Dim(nq // 64, HDV // 64, batches), block_dim=64)

    def att[HDP: Int, HDV: Int, MASK: Bool, STAGE: Bool = False](self, which: String, q: DeviceBuffer[DType.float16],
                                                                k: DeviceBuffer[DType.float16],
                                                                v: DeviceBuffer[DType.float16],
                                                                qlev: DeviceBuffer[DType.float32], batches: Int, nq: Int,
                                                                nk: Int, kstride: Int, vstride: Int, vld: Int, qr: Int,
                                                                hb: Int, hdo: Int, ldo: Int, scale: Float32) raises:
        """Attention into self.o: p85.fa (one pass) when `which` (v, g or e) is in fa_on (PI85_FA, default v: the
        one-pass kernel ties or loses at Gemma's shapes), else the three kernels (attention)."""
        if which not in self.fa_on:
            self.attention[HDP, HDV, MASK, STAGE](q, k, v, qlev, batches, nq, nk, kstride, vstride, vld, qr, hb, hdo, ldo,
                                                  scale)
            return
        self.ctx.enqueue_function[p85.fa[HDP, HDV, MASK]](q, k, v, self.o, self.klev, qlev, Int32(nq), Int32(kstride),
                                                          Int32(vstride), Int32(vld), Int32(qr), Int32(hb),
                                                          Int32(hdo), Int32(ldo), scale, Int32(nk // 64), self.o,
                                                          grid_dim=Dim(nq // 64, 1, batches), block_dim=HDV)

    def geglu[K: Int](self, x: DeviceBuffer[DType.float16], w: String, f: Int, rows: Int, live: Int = 0) raises:
        """gelu(gate) * up into xb's R tiles (p85.geglu_rc)."""
        if not self.on(String(w[byte=0:1]) + ".gu"):
            return
        var wt = self.h[w]
        var xo = self.xb.create_sub_buffer[DType.uint32](0, rows * f // 2)
        if rows % 128 == 0:
            self.ctx.enqueue_function[p85.geglu_rc[2, K]](x, wt, xo, Int32(f), Int32(live if live else rows), grid_dim=Dim(f // 64, rows // 128),
                                                          block_dim=256)
        else:
            self.ctx.enqueue_function[p85.geglu_rc[1, K]](x, wt, xo, Int32(f), Int32(live if live else rows), grid_dim=Dim(f // 64, rows // 64),
                                                          block_dim=128)

    def lin[ACT: Int, BIAS: Bool, RES: Bool](self, w: String, b: String, x: DeviceBuffer[DType.float32],
                                             y: DeviceBuffer[DType.float32], rows: Int, n: Int, k: Int, ldx: Int,
                                             ldy: Int) raises:
        lin[DType.uint16, False, ACT, BIAS, RES](self.w, self.s, w, b, x, y, rows, n, k, ldx, ldy, 0)

    # ---- the forward pass ----------------------------------------------------------------------------------

    def vision_patch(mut self) raises:
        """The patch embedding (+ positions) into self.vx."""
        var ctx = self.ctx
        ctx.enqueue_function[vrow.patchify](self.pix, self.xp, Int32(IMG), Int32(PATCH), Int32(VROWS * KP),
                                            grid_dim=groups(VROWS * KP, 256), block_dim=256)
        ctx.enqueue_function[p85.pack_pad](self.xp, self.xa.create_sub_buffer[DType.uint32](0, VROWS * VKP // 2),
                                           Int32(KP), Int32(KP), Int32(VKP), Int32(VROWS * VKP // 8),
                                           grid_dim=groups(VROWS * VKP // 8, 256), block_dim=256)
        self.prod[VKP]("patch", self.xa, "patch.w", VD, VROWS)
        self.fin[p85.NONE, True, False, False]("patch", "patch.b", self.vx, self.xa, VD, VROWS, VD)
        ctx.enqueue_function[vrow.add_rows[DType.float32]](self.vx, self.w.floats["pos"], Int32(NPATCH), Int32(VD),
                                                           Int32(VROWS * VD), grid_dim=groups(VROWS * VD, 256),
                                                           block_dim=256)
        self.tick("v.patch")

    def vision(mut self) raises:
        """The images through SigLIP So400m; the post-layernorm output in self.vxn (fp32) and xa (R tiles)."""
        self.vision_patch()
        for l in range(VL):
            self.vision_layer(l)
        self.norm[True, True](self.vx, "post.w", "post.b", self.vxn, VROWS, VD, EPS_V)
        self.tick("v.norm")

    def vision_layer(mut self, l: Int) raises:
        """SigLIP layer l on self.vx."""
        var ctx = self.ctx
        var scale = Float32(1 / sqrt(Float64(VHD)))
        var v = "v" + String(l) + "."
        if self.on("v.norm"):
            self.norm[True](self.vx, v + "layer_norm1.weight", v + "layer_norm1.bias", self.vx, VROWS, VD, EPS_V)
        self.tick("v.norm")
        if self.fuse and self.wide("v.qkv"):
            if self.on("v.qkv"):
                self.epi[VD, p85.EPI_HEADS, p85.NONE, True](self.xa, v + "qkv.w", 3 * VD, VROWS, v + "qkv.b", self.vq,
                                                            0, 0, self.xb)
        else:
            self.prod[VD]("v.qkv", self.xa, v + "qkv.w", 3 * VD, VROWS)
            self.fin[p85.NONE, True, False, False]("v.qkv", v + "qkv.b", self.vq, self.xa, 3 * VD, VROWS, 3 * VD)
            if self.on("v.heads"):
                ctx.enqueue_function[p85.vis_heads](self.vq, self.qv, self.kv, self.vtv, grid_dim=VROWS, block_dim=64)
        self.tick("v.qkv")
        if self.on("v.att"):
            self.att[VQ, VV, False, True]("v", self.qv, self.kv, self.vtv, self.qlev, NB, NPATCH, NPATCH, NPATCH, VV,
                                          NPATCH, NPATCH, VH, VV, VH * VV, scale)
            ctx.enqueue_function[p85.pack_heads](self.o, self.xa.create_sub_buffer[DType.uint32](0, VROWS * VD // 2),
                                                 Int32(VH), Int32(VHD), Int32(VV), Int32(VROWS * VD // 8),
                                                 grid_dim=groups(VROWS * VD // 8, 256), block_dim=256)
        self.tick("v.attention")
        self.pf[VD, p85.NONE, True, True, False]("v.o", self.xa, v + "o.w", v + "self_attn.out_proj.bias", self.vx,
                                                 self.xa, VD, VROWS, VD)
        self.tick("v.o")
        if self.on("v.norm"):
            self.norm[True](self.vx, v + "layer_norm2.weight", v + "layer_norm2.bias", self.vx, VROWS, VD, EPS_V)
        self.tick("v.norm")
        self.pf[VD, p85.GELU, True, False, True]("v.fc1", self.xa, v + "fc1.w", v + "mlp.fc1.bias", self.vx,
                                                 self.xb, VFP, VROWS, VFP)
        self.tick("v.fc1")
        self.pf[VFP, p85.NONE, True, True, False]("v.fc2", self.xb, v + "fc2.w", v + "mlp.fc2.bias", self.vx,
                                                  self.xa, VD, VROWS, VD, self.ch_fc2)
        self.tick("v.fc2")

    def ref_layer(mut self, l: Int, x: DeviceBuffer[DType.float32], xn: DeviceBuffer[DType.float32],
                  qkv: DeviceBuffer[DType.float32], att: DeviceBuffer[DType.float32],
                  hbuf: DeviceBuffer[DType.float32]) raises:
        """SigLIP layer l on x as pi0/model.mojo runs it (fp32 activations, bf16 weights; PI85_VDEBUG=1)."""
        var v = "v" + String(l) + "."
        var r = "r." + v
        var ctx = self.ctx
        var scale = Float32(1 / sqrt(Float64(VHD)))
        ctx.enqueue_function[vrow.layernorm[DType.float32]](x, self.w.floats[v + "layer_norm1.weight"],
                                                            self.w.floats[v + "layer_norm1.bias"], xn, Int32(VD),
                                                            Int32(VD), Int32(VD), EPS_V, grid_dim=VROWS, block_dim=64)
        self.lin[NONE, True, False](r + "qkv.w", v + "qkv.b", xn, qkv, VROWS, 3 * VD, VD, VD, 3 * VD)
        attend[False, VHD](ctx, qkv, qkv, qkv, att, self.klev, self.qlev, 3 * VD, 3 * VD, VD, VD, 2 * VD, NPATCH, VH,
                           1, NPATCH, NCAM, NPATCH, scale)
        self.lin[NONE, True, True](r + "o.w", v + "self_attn.out_proj.bias", att, x, VROWS, VD, VD, VD, VD)
        ctx.enqueue_function[vrow.layernorm[DType.float32]](x, self.w.floats[v + "layer_norm2.weight"],
                                                            self.w.floats[v + "layer_norm2.bias"], xn, Int32(VD),
                                                            Int32(VD), Int32(VD), EPS_V, grid_dim=VROWS, block_dim=64)
        self.lin[NONE, True, False](r + "fc1.w", v + "mlp.fc1.bias", xn, hbuf, VROWS, VF, VD, VD, VFP)
        self.lin[vgemm.GELU, True, True](r + "fc2.w", v + "mlp.fc2.bias", hbuf, x, VROWS, VD, VF, VFP, VD)

    def cmp(self, name: String, got: List[Float32], want: List[Float32], rows: Int, cols: Int, gld: Int,
            wld: Int) raises:
        """Max abs error of got's rows x cols (gld apart) against want's (wld apart), with its place."""
        var err = Float32(0)
        var at = 0
        var big = Float32(0)
        var bad = 0
        for r in range(rows):
            for c in range(cols):
                var g = got[r * gld + c]
                var w = want[r * wld + c]
                var e = abs(g - w)
                big = max(big, abs(w))
                if e > err:
                    err = e
                    at = r * cols + c
                if e > 0.05 * (abs(w) + 1):
                    bad += 1
        var r = at // cols
        var c = at % cols
        print("    ", name, ": max abs error", err, "at row", r, "col", c, "(got", got[r * gld + c], "want",
              String(want[r * wld + c]) + "); largest", big, ";", bad, "values off by > 5%")

    def get32(self, b: DeviceBuffer[DType.float32], n: Int) raises -> List[Float32]:
        var h = List[Float32](length=n, fill=0)
        self.ctx.enqueue_copy(h.unsafe_ptr(), b.create_sub_buffer[DType.float32](0, n))
        self.ctx.synchronize()
        return h^

    def tiles(self, b: DeviceBuffer[DType.float16], rows: Int, k: Int) raises -> List[Float32]:
        """R tiles of rows x k, unpacked to row-major fp32."""
        var h = List[Float16](length=rows * k, fill=0)
        self.ctx.enqueue_copy(h.unsafe_ptr(), b.create_sub_buffer[DType.float16](0, rows * k))
        self.ctx.synchronize()
        var o = List[Float32](length=rows * k, fill=0)
        for r in range(rows):
            for c in range(k):
                o[r * k + c] = h[lkh.r_tile(r, c, k)].cast[DType.float32]()
        return o^

    def vision_debug(mut self) raises:
        """PI85_VDEBUG=1: each SigLIP layer from the same input through vision_layer and ref_layer (the fp32 path),
        then on from ref_layer's output; prints each layer's error and the worst row."""
        var ctx = self.ctx
        var n = VROWS * VD
        var xr = ctx.enqueue_create_buffer[DType.float32](n)
        var xn = ctx.enqueue_create_buffer[DType.float32](n)
        var qkv = ctx.enqueue_create_buffer[DType.float32](VROWS * 3 * VD + 64)
        var att = ctx.enqueue_create_buffer[DType.float32](n)
        var hb = ctx.enqueue_create_buffer[DType.float32](VROWS * VFP)
        self.vision_patch()
        var a = List[Float32](length=n, fill=0)
        var b = List[Float32](length=n, fill=0)
        for l in range(VL):
            ctx.enqueue_copy(xr, self.vx)
            self.vision_layer(l)
            self.ref_layer(l, xr, xn, qkv, att, hb)
            ctx.enqueue_copy(a.unsafe_ptr(), self.vx)
            ctx.enqueue_copy(b.unsafe_ptr(), xr)
            ctx.synchronize()
            var err = Float32(0)
            var at = 0
            var big = Float32(0)
            var tot = Float64(0)
            for i in range(n):
                var e = abs(a[i] - b[i])
                tot += Float64(e)
                big = max(big, abs(b[i]))
                if e > err:
                    err = e
                    at = i
            var r = at // VD
            var rn = Float64(0)
            var rmax = Float32(0)
            for j in range(VD):
                rn += Float64(b[r * VD + j]) ** 2
                rmax = max(rmax, abs(b[r * VD + j]))
            print("  layer", l, ": max abs error", err, "at row", r, "col", at % VD, "(got", a[at], "want", String(b[at]) +
                  "); mean", tot / Float64(n), "; largest", big, "; worst row's norm", sqrt(rn), "max", rmax)
            ctx.enqueue_copy(self.vx, xr)
        self.norm[True, True](self.vx, "post.w", "post.b", self.vxn, VROWS, VD, EPS_V)
        ctx.synchronize()

    def embed(mut self) raises:
        """The prefix rows in self.tx: the projector over vision()'s R tiles, then the 48 language rows."""
        self.prod[VD]("proj", self.xa, "proj.w", D, VROWS)
        self.fin[p85.NONE, True, False, False]("proj", "proj.b", self.tx, self.xa, D, VROWS, D)
        self.ctx.enqueue_copy(self.tx.create_sub_buffer[DType.float32](VROWS * D, NLANG * D), self.langd)
        self.tick("c.projector+language")

    def chunk(mut self) raises:
        """vision, embed, prefix and the 10 steps on set_inputs()' inputs, as a recorded graph when graphs (the
        second call records it, later calls replay it: inputs live in device buffers, scalars are fixed)."""
        if self.graphs and self.graph > 0:
            if self.lib.call["M_driver_vulkan_graph_launch", Int32](Int32(self.graph), Int32(1)) != 0:
                raise Error("M_driver_vulkan_graph_launch failed")
            return
        var record = self.graphs and self.graph < 0
        if record:
            self.ctx.synchronize()
            if self.lib.call["M_driver_vulkan_graph_begin", Int32]() != 0:
                raise Error("M_driver_vulkan_graph_begin failed")
        self.vision()
        self.embed()
        self.prefix()
        for s in range(STEPS):
            self.step(s)
        if record:
            var g = self.lib.call["M_driver_vulkan_graph_end", Int32]()
            if g <= 0:
                raise Error("M_driver_vulkan_graph_end failed")
            self.graph = Int(g)
        elif self.graphs:
            self.graph = -1

    def prefix(mut self) raises:
        """Gemma 2B's 18 layers over the prefix: every layer's K (after RoPE) and V in rows / columns 0 .. 895 of
        kh / vt."""
        var ctx = self.ctx
        for l in range(L):
            var g = "g" + String(l) + "."
            if self.on("g.norm"):
                self.norm[False](self.tx, g + "in", g + "in", self.tx, self.pa, D, EPS_G)
            self.tick("g.norm")
            self.prod[D]("g.qkv", self.xa, g + "qkv", QKV, PROWS, 1, self.pa)
            self.rope("g.qkv", 1, self.pa, self.ppos, l, 0)
            self.tick("g.qkv+rope")
            if l == L - 1:
                break  # only the last layer's K and V are used
            if self.on("g.att"):
                self.att[HD, HD, True]("g", self.qh, self.kh[l], self.vt[l], self.qlev, 1, H * self.pa, self.pa, 0, 0,
                                             KVROWS, self.pa, 1, HD, H * HD, Float32(1))
                ctx.enqueue_function[lkh.pack_x](self.o, self.xa.create_sub_buffer[DType.uint32](0, self.pa * H * HD // 2),
                                                 Int32(H * HD), Int32(self.pa * H * HD // 8),
                                                 grid_dim=groups(self.pa * H * HD // 8, 256), block_dim=256)
            self.tick("g.attention")
            self.pf[H * HD, p85.NONE, False, True, False]("g.o", self.xa, g + "o", "", self.tx, self.xa, D, PROWS, D,
                                                          1, self.pa)
            self.tick("g.o")
            if self.on("g.norm"):
                self.norm[False](self.tx, g + "post", g + "post", self.tx, self.pa, D, EPS_G)
            self.tick("g.norm")
            self.geglu[D](self.xa, g + "gu", F, PROWS, self.pa)
            self.tick("g.gate_up")
            self.pf[F, p85.NONE, False, True, False]("g.down", self.xb, g + "down", "", self.tx, self.xa, D, PROWS, D,
                                                     self.ch_down, self.pa)
            self.tick("g.down")
            if self.sync_layers:
                ctx.synchronize()

    def step(mut self, s: Int) raises:
        """Euler step s: the expert's velocity for x_t at t = 1 - s / 10 into self.vel, then x_t += -0.1 v_t."""
        var ctx = self.ctx
        self.lin[NONE, True, False]("action_in_proj.w", "action_in_proj.b", self.xt, self.at, AROWS, ED, ADIM, ADIM,
                                    2 * ED)
        ctx.enqueue_function[vrow.fill_cols](self.at, self.temb, Int32(2 * ED), Int32(ED), Int32(ED), Int32(s * ED),
                                             Int32(AROWS * ED), grid_dim=groups(AROWS * ED, 256), block_dim=256)
        self.lin[NONE, True, False]("action_time_mlp_in.w", "action_time_mlp_in.b", self.at, self.eh, AROWS, ED,
                                    2 * ED, 2 * ED, ED)
        self.lin[SILU, True, False]("action_time_mlp_out.w", "action_time_mlp_out.b", self.eh, self.xe, AROWS, ED,
                                    ED, ED, ED)
        self.lin[NONE, True, False]("state_proj.w", "state_proj.b", self.st, self.sp, AROWS, ED, ADIM, ADIM, ED)
        ctx.enqueue_copy(self.xe.create_sub_buffer[DType.float32](STATE_ROW * ED, ED),
                         self.sp.create_sub_buffer[DType.float32](0, ED))
        self.tick("e.suffix")
        for l in range(L):
            var e = "e" + String(l) + "."
            if self.on("e.norm"):
                self.norm[False](self.xe, e + "in", e + "in", self.xe, AROWS, ED, EPS_G)
            self.prod[ED]("e.qkv", self.xa, e + "qkv", QKV, AROWS, self.ch_eqkv)
            self.rope("e.qkv", self.ch_eqkv, AROWS, self.epos, l, PA)
            self.tick("e.qkv+rope")
            if self.on("e.att"):
                self.att[HD, HD, True]("e", self.qh, self.kh[l], self.vt[l], self.eqlev, 1, H * AROWS, PA + AROWS, 0, 0,
                                             KVROWS, AROWS, 1, HD, H * HD, Float32(1))
                ctx.enqueue_function[lkh.pack_x](self.o, self.xa.create_sub_buffer[DType.uint32](0, AROWS * H * HD // 2),
                                                 Int32(H * HD), Int32(AROWS * H * HD // 8),
                                                 grid_dim=groups(AROWS * H * HD // 8, 256), block_dim=256)
            self.tick("e.attention")
            self.prod[H * HD]("e.o", self.xa, e + "o", ED, AROWS, self.ch_eo)
            self.fin[p85.NONE, False, True, False]("e.o", "", self.xe, self.xa, ED, AROWS, ED, self.ch_eo)
            self.tick("e.o")
            if self.on("e.norm"):
                self.norm[False](self.xe, e + "post", e + "post", self.xe, AROWS, ED, EPS_G)
            self.geglu[ED](self.xa, e + "gu", EF, AROWS)
            self.tick("e.gate_up")
            self.prod[EF]("e.down", self.xb, e + "down", ED, AROWS, self.ch_edown)
            self.fin[p85.NONE, False, True, False]("e.down", "", self.xe, self.xa, ED, AROWS, ED, self.ch_edown)
            self.tick("e.down")
        ctx.enqueue_function[vrow.rmsnorm[DType.float32]](self.xe, self.w.floats["enorm"], self.xen, Int32(ED),
                                                          Int32(ED), Int32(ED), EPS_G, Float32(1), grid_dim=AROWS,
                                                          block_dim=64)
        self.lin[NONE, True, False]("action_out_proj.w", "action_out_proj.b", self.xen, self.vel, AROWS, ADIM, ED, ED,
                                    64)
        ctx.enqueue_function[vrow.euler](self.xt, self.vel, Int32(ADIM), Int32(64), Int32(ADIM), Float32(-0.1),
                                         Int32(CHUNK * ADIM), grid_dim=groups(CHUNK * ADIM, 256), block_dim=256)
        self.tick("e.out")
