# pi0npu85: π0 (lerobot/pi0_base) on an Adreno 850 phone with Gemma 2B's prefix on the Hexagon NPU (V85) and the rest
# on the GPU's matrix units: pi0/model85.mojo's SigLIP, projector and expert steps (Pi85(gemma=False): no Gemma 2B
# weights on the GPU), npu/export_pi0.py's fp16 graphs for the prefix, run by npu/pi0_prefix.cpp. pi0npu.mojo is the
# same split with pi0/model.mojo's fp32 GPU path. Built by npu/build.py pi085.
#
# The prefix: the embeddings read back from the GPU (fp32 -> fp16), the six graphs one after another on the NPU, and as
# each graph finishes, its three layers' K (fp16, as the NPU wrote them) and V (transposed on the CPU) copied into the
# expert's cache (kh / vt, rows 0..815) while the NPU runs the next graph.
#
#   pi0npu85 <model.safetensors> <ref dir> <graph dir> [runs]
#     PI0_NOCHECK=1   skip the check (timing only)
#     PI0_OUT=<f>     the action chunk (50 x 32 fp32) to a file
# <graph dir> holds the compiled parts (pi0npu_tool compile <dir> <i>, a part a process).
from std.ffi import external_call
from std.os import getenv
from std.sys import argv
from max.gpu.host import DeviceBuffer, DeviceContext

from check import Check, compare, fetch, now_ms, read_f32, read_i32, show, span
from model import ADIM, CHUNK, D, HD, KVROWS, L, PLEN, STEPS, VD, VROWS
from model85 import Pi85


struct Npu(Movable):
    """The prefix's graphs on the NPU (npu/pi0_prefix.cpp in this process)."""

    var rows: Int
    var parts: Int
    var load_ms: Float64
    var x: List[Float32]  # the embeddings read back from the GPU
    var vstage: List[Float16]  # every layer's V transposed, [L][HD][KVROWS], for the copies into vt

    def __init__(out self, graphs: String) raises:
        var dir = graphs
        self.load_ms = 0
        if external_call["pi0npu_open", Int32](dir.as_c_string_span(), Pointer(to=self.load_ms)) != 0:
            raise Error("pi0npu_open failed: " + npu_error())
        self.rows = Int(external_call["pi0npu_rows", Int32]())
        self.parts = Int(external_call["pi0npu_parts", Int32]())
        self.x = List[Float32](length=PLEN * D, fill=0)
        self.vstage = List[Float16](length=L * HD * KVROWS, fill=0)

    def set_rope(self, rope: List[Float32], pos: List[Int32], ok: List[Int32]) raises:
        if external_call["pi0npu_set_rope", Int32](rope.unsafe_ptr(), pos.unsafe_ptr(), ok.unsafe_ptr(),
                                                   Int32(PLEN)) != 0:
            raise Error("pi0npu_set_rope failed: " + npu_error())

    def prefix(mut self, ctx: DeviceContext, model: Pi85) raises -> Float64:
        """model.tx's embeddings -> every layer's K/V in model.kh / model.vt; the copies are enqueued, not waited for.
        Synchronizes the GPU first (it reads the embeddings back). Returns the NPU's time."""
        ctx.enqueue_copy(self.x.unsafe_ptr(), model.tx.create_sub_buffer[DType.float32](0, PLEN * D))
        ctx.synchronize()
        if external_call["pi0npu_set_x", Int32](self.x.unsafe_ptr(), Int32(PLEN)) != 0:
            raise Error("pi0npu_set_x failed: " + npu_error())
        if external_call["pi0npu_start", Int32]() != 0:
            raise Error("pi0npu_start failed: " + npu_error())
        for i in range(self.parts):
            if external_call["pi0npu_part_wait", Int32](Int32(i)) != 0:
                raise Error("the NPU's part " + String(i) + " failed: " + npu_error())
            var first = Int(external_call["pi0npu_part_first", Int32](Int32(i)))
            var last = Int(external_call["pi0npu_part_first", Int32](Int32(i + 1)))
            for l in range(first, last):
                var k = external_call["pi0npu_k16", UnsafePointer[Float16, MutAnyOrigin]](Int32(l))
                ctx.enqueue_copy(model.kh[l].create_sub_buffer[DType.float16](0, PLEN * HD), k)
                var v = self.vstage.unsafe_ptr().unsafe_offset(l * HD * KVROWS)
                external_call["pi0npu_vt16", NoneType](Int32(l), v, Int32(PLEN), Int32(KVROWS))
                ctx.enqueue_copy(model.vt[l], v)
        var ms = Float64(0)
        if external_call["pi0npu_finish", Int32](Pointer(to=ms)) != 0:
            raise Error("pi0npu_finish failed: " + npu_error())
        return ms

    def close(self):
        external_call["pi0npu_close", NoneType]()


def npu_error() -> String:
    var p = external_call["pi0npu_error", UnsafePointer[UInt8, MutAnyOrigin]]()
    var s = String()
    var i = 0
    while p[i] != 0:
        s += chr(Int(p[i]))
        i += 1
    return s


def fetch16(ctx: DeviceContext, buf: DeviceBuffer[DType.float16], n: Int) raises -> List[Float32]:
    var host = List[Float16](length=n, fill=0)
    ctx.enqueue_copy(host.unsafe_ptr(), buf.create_sub_buffer[DType.float16](0, n))
    ctx.synchronize()
    var out = List[Float32](length=n, fill=0)
    for i in range(n):
        out[i] = host[i].cast[DType.float32]()
    return out^


def check(ctx: DeviceContext, mut model: Pi85, mut npu: Npu, refdir: String, valid: List[Int]) raises:
    """Every stage against reference.py's tensors (the first run also creates the GPU pipelines)."""
    var tc = now_ms()
    model.vision()
    show("vision (SigLIP So400m, 3 x 256 x 1152)", compare(fetch(ctx, model.vxn, VROWS * VD), VD,
                                                           read_f32(refdir + "/vision.f32"), VD, span(VROWS), VD))
    model.embed()
    var tx = fetch(ctx, model.tx, PLEN * D)
    var prefix_ref = read_f32(refdir + "/prefix.f32")
    var want = List[Float32]()
    for r in valid:
        for j in range(D):
            want.append(prefix_ref[r * D + j])
    show("prefix embeddings (valid rows)", compare(tx, D, want, D, valid, D))
    var ms = npu.prefix(ctx, model)
    ctx.synchronize()
    print("prefix on the NPU (cold):", round(ms, 1), "ms")
    var kworst = Check()
    var vworst = Check()
    var kl = 0
    var vl = 0
    for l in range(L):
        var kref = read_f32(refdir + "/k" + String(l) + ".f32")
        var vref = read_f32(refdir + "/v" + String(l) + ".f32")
        var kg = fetch16(ctx, model.kh[l], PLEN * HD)
        var vfull = fetch16(ctx, model.vt[l], HD * KVROWS)
        var vg = List[Float32](length=PLEN * HD, fill=0)
        for r in range(PLEN):
            for j in range(HD):
                vg[r * HD + j] = vfull[j * KVROWS + r]
        var kw = List[Float32]()
        var vw = List[Float32]()
        for r in valid:
            for j in range(HD):
                kw.append(kref[r * HD + j])
                vw.append(vref[r * HD + j])
        var ck = compare(kg, HD, kw, HD, valid, HD)
        var cv = compare(vg, HD, vw, HD, valid, HD)
        if ck.err > kworst.err:
            kworst = ck.copy()
            kl = l
        if cv.err > vworst.err:
            vworst = cv.copy()
            vl = l
    show("prefix K cache (NPU, fp16), worst of 18 layers (layer " + String(kl) + ")", kworst)
    show("prefix V cache (NPU, fp16), worst of 18 layers (layer " + String(vl) + ")", vworst)
    for s in range(STEPS):
        model.step(s)
        var vt = fetch(ctx, model.vel, CHUNK * 64)
        var xt = fetch(ctx, model.xt, CHUNK * ADIM)
        show("step " + String(s) + " v_t", compare(vt, 64, read_f32(refdir + "/v_t" + String(s) + ".f32"), ADIM,
                                                   span(CHUNK), ADIM))
        if s == STEPS - 1:
            show("actions (50 x 32)", compare(xt, ADIM, read_f32(refdir + "/actions.f32"), ADIM, span(CHUNK), ADIM))
            var out = getenv("PI0_OUT")
            if out:
                var f = open(out, "w")
                f.write_bytes(Span(unsafe_ptr=xt.unsafe_ptr().unsafe_bitcast[UInt8](), length=CHUNK * ADIM * 4))
                f.close()
    print("checked in", round((now_ms() - tc) / 1e3, 2), "s (first run: pipelines created)")


def run(ctx: DeviceContext, path: String, refdir: String, graphs: String, runs: Int) raises:
    var t0 = now_ms()
    var model = Pi85(ctx, path, gemma=False)
    print("weights:", Float64(model.hbytes) / 1e9, "GB fp16 matrices on the device (no Gemma 2B: the prefix is on the",
          "NPU); loaded in", round((now_ms() - t0) / 1e3, 1), "s")
    var npu = Npu(graphs)
    print("npu:", npu.parts, "parts (fp16, HTP) loaded in", round(npu.load_ms / 1e3, 2), "s;", npu.rows, "rows a prefix")
    var pixels = read_f32(refdir + "/pixels.f32")
    var tokens = read_i32(refdir + "/tokens.i32")
    var mask = read_i32(refdir + "/lang_mask.i32")
    var state = read_f32(refdir + "/state.f32")
    var noise = read_f32(refdir + "/noise.f32")
    var rope = read_f32(refdir + "/rope.f32")
    model.set_inputs(pixels, tokens, mask, state, noise, rope)
    var valid = List[Int]()
    var ok = List[Int32](length=PLEN, fill=0)
    var pos = List[Int32](length=PLEN, fill=0)
    for r in range(PLEN):  # positions: cumsum(pad mask) - 1, as set_inputs gives the GPU
        if r < VROWS or mask[r - VROWS] != 0:
            valid.append(r)
            ok[r] = 1
        pos[r] = Int32(max(len(valid) - 1, 0))
    npu.set_rope(rope, pos, ok)
    print("prefix:", PLEN, "rows,", len(valid), "valid; chunk", CHUNK, "x", ADIM, ",", STEPS, "steps")
    if getenv("PI0_NOCHECK") == "":
        check(ctx, model, npu, refdir, valid)

    for r in range(runs):
        model.set_inputs(pixels, tokens, mask, state, noise, rope)
        var a = now_ms()
        model.vision()
        ctx.synchronize()
        var b = now_ms()
        model.embed()
        ctx.synchronize()
        var c = now_ms()
        var npu1 = npu.prefix(ctx, model)
        ctx.synchronize()
        var d = now_ms()
        for s in range(STEPS):
            model.step(s)
        ctx.synchronize()
        var e = now_ms()
        model.set_inputs(pixels, tokens, mask, state, noise, rope)
        var f0 = now_ms()
        model.vision()
        model.embed()
        var npu2 = npu.prefix(ctx, model)  # synchronizes the GPU first: it reads the embeddings back
        for s in range(STEPS):
            model.step(s)
        ctx.synchronize()
        var g = now_ms()
        print("run", r, ": vision", round(b - a, 1), "ms, projector+embed", round(c - b, 1), "ms, prefix",
              round(d - c, 1), "ms (NPU", round(npu1, 1), "ms), 10 steps", round(e - d, 1), "ms (",
              round((e - d) / 10, 1), "ms/step ); chunk", round(g - f0, 1), "ms (NPU", round(npu2, 1), "ms)")
    npu.close()


def main() raises:
    var args = argv()
    if len(args) < 4:
        raise Error("usage: pi0npu85 <model.safetensors> <ref dir> <graph dir> [runs]")
    var runs = Int(args[4]) if len(args) > 4 else 3
    var ctx = DeviceContext(api="vulkan")
    print("device:", ctx.name())
    run(ctx, String(args[1]), String(args[2]), String(args[3]), runs)
    print("done")
