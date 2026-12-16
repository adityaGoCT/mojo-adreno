# pi085: π0 (lerobot/pi0_base) on the Adreno 850's matrix units, pi0/model85.mojo's forward pass, built for Android
# by android/build.py vla (VLA_ONLY=pi085). Same example, checks and timing as pi0/pi0.mojo.
#
#   MODULAR_DRIVER_PLUGINS=vulkan@<dir>/libM_driver_vulkan.so pi085 <model.safetensors> <ref dir> [runs]
#     PI0_PROFILE=1   one more run, synchronized after every launch: the time of each kind of launch
#     PI0_OUT=<f>     the action chunk (50 x 32 fp32) to a file
#     PI0_NOCHECK=1   skip the check (timing only)
#     PI85_CH=a,b,c,d K chunks: Gemma's down, the expert's qkv, o and down (1, 2, 4, 8 or 16; default 1,2,8,8)
#     PI85_SYNC=1     wait after each prefix layer
#     PI85_PA=n       prefix rows computed (a multiple of 64 from 816 to 896; default 896)
#     PI85_FA=a,b     stages (v, g, e) whose attention is the one-pass p85.fa (default v; "none")
#     PI85_FUSE=0     finish as its own pass after every product (default: in the epilogue of fp32 one-chunk ones)
#     PI85_FC2=n      SigLIP fc2's K chunks (default 1: fused)
#     PI85_GRAPH=1    the timed chunk recorded once and replayed (run 0 plain, run 1 recording, then replays)
#     PI85_F32=a,b,.. the products accumulating in fp32 (Pi85.wide; "all"; default SigLIP's, the projector's, Gemma's)
#     PI85_SKIP=a,b,..operations to leave out, for timing (wrong results): products by name (v.qkv, g.down, ...),
#                     <stage>.fin / .norm / .att / .rope / .gu, v.heads (stage v, g or e)
from std.os import getenv
from std.sys import argv
from max.gpu.host import DeviceContext

from check import Check, compare, fetch, now_ms, read_f32, read_i32, show, span
from max.gpu.host import DeviceBuffer
from model import ADIM, CHUNK, D, HD, KVROWS, L, NLANG, PLEN, STEPS, VD, VROWS
from model85 import Pi85


def run(ctx: DeviceContext, path: String, refdir: String, runs: Int) raises:
    var t0 = now_ms()
    var model = Pi85(ctx, path)
    print("K chunks: Gemma down", model.ch_down, "; expert qkv", model.ch_eqkv, ", o", model.ch_eo, ", down",
          model.ch_edown, "; sync after prefix layers:", model.sync_layers)
    var f32 = String("fp32 accumulators:")
    for name in model.f32:
        f32 += " " + name
    print(f32 if len(model.f32) else "fp32 accumulators: none")
    print("weights:", Float64(model.hbytes) / 1e9, "GB fp16 matrices on the device; loaded in",
          round((now_ms() - t0) / 1e3, 1), "s")
    var pixels = read_f32(refdir + "/pixels.f32")
    var tokens = read_i32(refdir + "/tokens.i32")
    var mask = read_i32(refdir + "/lang_mask.i32")
    var state = read_f32(refdir + "/state.f32")
    var noise = read_f32(refdir + "/noise.f32")
    var rope = read_f32(refdir + "/rope.f32")
    model.set_inputs(pixels, tokens, mask, state, noise, rope)
    var valid = List[Int]()
    for r in range(PLEN):
        if r < VROWS or mask[r - VROWS] != 0:
            valid.append(r)
    print("prefix:", PLEN, "rows,", len(valid), "valid; chunk", CHUNK, "x", ADIM, ",", STEPS, "steps")

    if getenv("PI0_NOCHECK") == "":
        check(ctx, model, refdir, valid)
    time_runs(ctx, model, pixels, tokens, mask, state, noise, rope, runs)


def fetch16(ctx: DeviceContext, buf: DeviceBuffer[DType.float16], n: Int) raises -> List[Float32]:
    var host = List[Float16](length=n, fill=0)
    ctx.enqueue_copy(host.unsafe_ptr(), buf.create_sub_buffer[DType.float16](0, n))
    ctx.synchronize()
    var out = List[Float32](length=n, fill=0)
    for i in range(n):
        out[i] = host[i].cast[DType.float32]()
    return out^


def spread(name: String, got: List[Float32], want: List[Float32], cols: Int):
    """Where the error is: mean abs error, the share of values off by more than 1% of the largest, and the worst
    five (row, column, got, want)."""
    var big = Float32(0)
    for v in want:
        big = max(big, abs(v))
    var tot = Float64(0)
    var over = 0
    var top = List[Int]()
    for i in range(len(want)):
        var e = abs(got[i] - want[i])
        tot += Float64(e)
        if e > 0.01 * big:
            over += 1
    for _ in range(5):
        var bi = -1
        var be = Float32(-1)
        for i in range(len(want)):
            var e = abs(got[i] - want[i])
            if e > be and i not in top:
                be = e
                bi = i
        top.append(bi)
    print("  ", name, ": mean abs error", tot / Float64(len(want)), ";", over, "of", len(want), "off by > 1% of the largest")
    for i in top:
        print("     row", i // cols, "col", i % cols, ": got", got[i], "want", want[i])


def check(ctx: DeviceContext, mut model: Pi85, refdir: String, valid: List[Int]) raises:
    """Every stage against reference.py's tensors (the first run also creates the pipelines)."""
    var tc = now_ms()
    if model.vdebug:
        model.vision_debug()
    else:
        model.vision()
    var vgot = fetch(ctx, model.vxn, VROWS * VD)
    var vref = read_f32(refdir + "/vision.f32")
    show("vision (SigLIP So400m, 3 x 256 x 1152)", compare(vgot, VD, vref, VD, span(VROWS), VD))
    spread("vision", vgot, vref, VD)
    model.embed()
    var tx = fetch(ctx, model.tx, PLEN * D)
    show("image tokens (projector)", compare(tx, D, read_f32(refdir + "/image.f32"), D, span(VROWS), D))
    var prefix_ref = read_f32(refdir + "/prefix.f32")
    var want = List[Float32]()
    for r in valid:
        for j in range(D):
            want.append(prefix_ref[r * D + j])
    show("prefix embeddings (valid rows)", compare(tx, D, want, D, valid, D))
    model.prefix()
    var kworst = Check()
    var vworst = Check()
    var kl = 0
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
    show("prefix K cache, worst of 18 layers (layer " + String(kl) + ")", kworst)
    show("prefix V cache, worst of 18 layers", vworst)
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
        else:
            show("step " + String(s) + " x_t", compare(xt, ADIM, read_f32(refdir + "/x_t" + String(s) + ".f32"), ADIM,
                                                       span(CHUNK), ADIM))
    print("checked in", round((now_ms() - tc) / 1e3, 2), "s (first run: pipelines created)")


def time_runs(ctx: DeviceContext, mut model: Pi85, pixels: List[Float32], tokens: List[Int32], mask: List[Int32],
              state: List[Float32], noise: List[Float32], rope: List[Float32], runs: Int) raises:

    for r in range(runs):
        model.set_inputs(pixels, tokens, mask, state, noise, rope)
        var a = now_ms()
        model.vision()
        ctx.synchronize()
        var b = now_ms()
        model.embed()
        ctx.synchronize()
        var c = now_ms()
        model.prefix()
        ctx.synchronize()
        var d = now_ms()
        for s in range(STEPS):
            model.step(s)
        ctx.synchronize()
        var e = now_ms()
        model.set_inputs(pixels, tokens, mask, state, noise, rope)
        var f0 = now_ms()
        model.chunk()
        ctx.synchronize()
        var g = now_ms()
        print("run", r, ": vision", round(b - a, 1), "ms, projector+embed", round(c - b, 1), "ms, prefix",
              round(d - c, 1), "ms, 10 steps", round(e - d, 1), "ms (", round((e - d) / 10, 1), "ms/step ); chunk",
              round(g - f0, 1), "ms")
    if getenv("PI0_PROFILE") != "":
        model.set_inputs(pixels, tokens, mask, state, noise, rope)
        model.profiling = True
        ctx.synchronize()
        model.last = now_ms()
        model.vision()
        model.embed()
        model.prefix()
        for s in range(STEPS):
            model.step(s)
        model.profiling = False
        var total = 0.0
        for item in model.prof.items():
            total += item.value
        print("profile (synchronized after every launch):", round(total, 1), "ms")
        for item in model.prof.items():
            print("  ", item.key, round(item.value, 2), "ms")


def main() raises:
    var args = argv()
    if len(args) < 3:
        raise Error("usage: pi085 <model.safetensors> <ref dir> [runs]")
    var runs = Int(args[3]) if len(args) > 3 else 2
    var ctx = DeviceContext(api="vulkan")
    print("device:", ctx.name())
    run(ctx, String(args[1]), String(args[2]), runs)
    print("done")
