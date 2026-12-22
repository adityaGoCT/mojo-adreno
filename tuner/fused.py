"""Tunes the tilings of Llama's and Gemma 4's fused prefill products on the Adreno 850 and writes
lfm2/kernels/k850_table.mojo.

  export ANDROID_SERIAL=<phone>              # ADB_SERVER_SOCKET too for a remote one
  python3 tuner/fused.py run --model gemma4e2b   # build fused_bench, time every tiling at every prompt length, keep it
  python3 tuner/fused.py table               # every kept run of the device -> devices/fused-<device>.json, the table
  python3 tuner/fused.py report --device SM8975-E17.52.10.04

The kernels are the ones the models run (Llama's model3.layer_k, Gemma 4's model.prefill_w): KINDS and fused_bench.mojo. A
tiling is how many 64 x 64 tiles a workgroup takes down (WM) and across (WN): the space is small, so every tiling that
fits is timed and there is no cost model. Times are relative to a reference tiling in the same round (fused_bench.mojo);
several runs are combined by the median of their ratios. A tiling whose output differs from the reference's by one bit at
any length, in any run, is out everywhere.

A choice within TIE of the best goes to the tiling the shorter tuned length uses, so noise does not switch tilings (each
new one costs a pipeline). Prompt lengths between the tuned ones take the nearest (k850_table.tile)."""

import argparse
import json
import pathlib
import re
import statistics
import subprocess
import sys
import time

HERE = pathlib.Path(__file__).resolve().parent
ROOT = HERE.parent
sys.path.insert(0, str(ROOT / "android"))
import build as ab  # noqa: E402  android/build.py

OUT = ROOT / "build/tuner/fused"
DIR = "/data/local/tmp/tuner"
TIE = 0.015
ROWS = [128, 256, 384, 512, 640, 768, 1024, 1536, 2048, 3072, 4096]
KINDS = {"o": "ADD", "down": "ADD", "qkv": "ROPE", "gu": "GLU",  # product: its kernel in the table
         "mm": "MM", "hkv": "HEAD", "glu": "GLU", "pg": "GATE"}
MODELS = {  # kind, n, k, query heads, KV heads (gate|up: n = 2 F)
    "llama3b": [("o", 3072, 3072, 24, 8), ("down", 3072, 8192, 24, 8), ("qkv", 5120, 3072, 24, 8),
                ("gu", 16384, 3072, 24, 8)],
    # o of the sliding-window layers and of the full-attention ones, down, the per-layer projection
    "gemma4e2b": [("mm", 1536, 2048, 8, 1), ("mm", 1536, 4096, 8, 1), ("mm", 1536, 6144, 8, 1), ("mm", 1536, 256, 8, 1),
                  ("hkv", 2560, 1536, 8, 1), ("glu", 12288, 1536, 8, 1), ("pg", 256, 1536, 8, 1)],
}


def adb(*args):
    r = subprocess.run(["adb", *args], capture_output=True, text=True)
    if r.returncode:
        sys.exit(f"adb {' '.join(args)[:80]}: {r.stderr.strip() or r.stdout.strip()[-400:]}")
    return r.stdout


def device_key():
    """The chip and its driver build: what a choice of tiling depends on."""
    soc = adb("shell", "getprop ro.soc.model").strip()
    drv = adb("shell", "grep -a -o -m1 -E 'E[0-9]+\\.[0-9]+\\.[0-9]+\\.[0-9]+' /vendor/lib64/hw/vulkan.adreno.so").split()
    if not soc or not drv:
        sys.exit("no chip or driver version: is this an Adreno phone?")
    return f"{soc}-{drv[0]}"


def build():
    OUT.mkdir(parents=True, exist_ok=True)
    ab.mojo_object(HERE / "fused_bench.mojo", OUT / "fused_bench.o",
                   includes=[ROOT / "llama/kernels", ROOT / "llama/kernels/prefill", ROOT / "lfm2/kernels",
                             ROOT / "gemma4/kernels"])
    ab.link(OUT, "fused_bench", [OUT / "fused_bench.o"])


def parse(text):
    """{"kind n k rows": {"tiles": {tiling: [ms, ratio, TFLOP/s]}, "failed": {tiling: why}}}"""
    out = {}
    for line in text.splitlines():
        f = line.split()
        if f and f[0] in ("RESULT", "FAILED", "REF"):
            e = out.setdefault(" ".join(f[1:5]), {"tiles": {}, "failed": {}})
            if f[0] == "RESULT":
                e["tiles"][f[5]] = [float(v) for v in f[6:9]]
            elif f[0] == "FAILED":
                e["failed"][f[5]] = " ".join(f[6:])
            elif float(f[5]) > 0.02:
                sys.exit(f"the reference tiling is off by {f[5]} of the largest output: {line}")
    return out


def run(a):
    key = device_key()
    if not a.no_build:
        build()
    files = [str(OUT / "fused_bench"), *map(str, sorted(OUT.glob("*.so")))]
    adb("shell", f"mkdir -p {DIR}")
    adb("push", *files, f"{DIR}/")
    shapes = " ".join(",".join(map(str, v)) for v in MODELS[a.model] if v[0] in a.kinds.split(","))
    t0 = time.time()
    adb("shell", f"cd {DIR}; chmod +x fused_bench; MODULAR_DRIVER_PLUGINS=vulkan@{DIR}/libM_driver_vulkan.so "
                 f"./fused_bench {a.rounds} {a.max_c} {a.rows} {shapes} > fused.txt 2>&1")
    text = adb("shell", f"cat {DIR}/fused.txt")
    keep(key, a.model, text)
    print(text, f"{time.time() - t0:.0f} s on the phone")


def keep(key, model, text):
    got = parse(text)
    if not got:
        sys.exit("no results:\n" + text[-2000:])
    path = OUT / key / f"{model}.jsonl"
    path.parent.mkdir(parents=True, exist_ok=True)
    with path.open("a") as f:
        f.write(json.dumps(got) + "\n")
    print(f"-> {path}: {len(got)} shapes")


def combine(key, model):
    """Every kept run: {"kind n k rows": {tiling: [median ms, median ratio, runs]}} and the tilings that failed."""
    runs = [json.loads(l) for l in (OUT / key / f"{model}.jsonl").read_text().splitlines()]
    failed = {}
    for r in runs:
        for shape, e in r.items():
            for t, why in e["failed"].items():
                failed.setdefault(shape.split()[0], {}).setdefault(t, f"{shape}: {why}")
    out = {}
    order = lambda s: (list(KINDS).index(s.split()[0]), *map(int, s.split()[1:]))
    for shape in sorted({s for r in runs for s in r}, key=order):
        es = [r[shape]["tiles"] for r in runs if shape in r]
        out[shape] = {t: [round(statistics.median(e[t][0] for e in es if t in e), 4),
                          round(statistics.median(e[t][1] for e in es if t in e), 4), sum(t in e for e in es)]
                      for t in sorted({t for e in es for t in e}) if t not in failed.get(shape.split()[0], {})}
    return out, failed


def choose(shapes):
    """{shape: [the tiling, the fastest of at most two tiles down]}: the second serves the prompt lengths nearby that are
    not a multiple of 256 rows, which four tiles down do not divide."""
    picks, last = {}, {}
    for shape, tiles in shapes.items():  # each product's prompt lengths in increasing order
        kind = shape.rsplit(" ", 1)[0]
        both = []
        for slot, deepest in enumerate((4, 2)):
            q = {t: v[1] for t, v in tiles.items() if int(t) // 10 <= deepest}
            best = min(q, key=q.get)
            before = last.get((kind, slot))
            if before in q and q[before] <= q[best] * (1 + TIE):
                best = before
            last[(kind, slot)] = best
            both.append(best)
        picks[shape] = both
    return picks


def table(a):
    key = a.device or device_key()
    saved = HERE / "devices" / f"fused-{key}.json"
    data = json.loads(saved.read_text()) if saved.exists() else {"device": key, "models": {}}
    for model in MODELS:
        if (OUT / key / f"{model}.jsonl").exists():
            shapes, failed = combine(key, model)
            data["models"][model] = {"shapes": shapes, "failed": failed}
    saved.write_text(json.dumps(data, indent=1) + "\n")
    lines, bad = [], {}
    for model, m in data["models"].items():
        lines.append(f"        # {model}")
        for shape, (t, narrow) in choose(m["shapes"]).items():
            kind, n, k, rows = shape.split()
            ms, _, _ = m["shapes"][shape][t]
            rate = 2 * int(rows) * int(n) * int(k) / ms / 1e9
            lines.append(f"        Entry({KINDS[kind]}, {n}, {k}, {rows}, {t}, {narrow}),  # {kind}: {ms:.2f} ms, "
                         f"{rate:.1f} TFLOP/s")
        for kind, f in m["failed"].items():
            bad.setdefault(KINDS[kind], set()).update(f)
    out = "; ".join(f"{k} " + ", ".join(sorted(v)) for k, v in bad.items()) or "none"
    (ROOT / "lfm2/kernels/k850_table.mojo").write_text(TEMPLATE.replace("@KEY@", key).replace("@BAD@", out)
                                                       .replace("@ENTRIES@", "\n".join(lines)))
    print(f"-> lfm2/kernels/k850_table.mojo: {sum('Entry(' in l for l in lines)} entries")
    report(a, data)


def report(a, data=None):
    data = data or json.loads((HERE / "devices" / f"fused-{a.device or device_key()}.json").read_text())
    for model, m in data["models"].items():
        picks = choose(m["shapes"])
        print(model)
        for shape, tiles in m["shapes"].items():
            row = "  ".join(f"{t}{'*' if t == picks[shape][0] else ' '}{v[1]:.3f}"
                            for t, v in sorted(tiles.items(), key=lambda kv: kv[1][1]))
            print(f"  {shape:22s} {row}")
        for kind, f in m["failed"].items():
            for t, why in f.items():
                print(f"  out: {kind} {t}: {why}")


TEMPLATE = '''# Generated by tuner/fused.py table from tuner/devices/fused-@KEY@.json: for each fused prefill product
# and prompt length, the fastest tiling measured on @KEY@. Regenerate it for
# another chip or driver build (tuner/README.md). A tiling is WM x WN 64 x 64 tiles a workgroup, written as WM WN.
# Out for wrong results on this driver: @BAD@.
from std.math import log

comptime ADD = 0  # the residual add and its row sums of squares (lkh.gemm_k_add): Llama's o and down
comptime ROPE = 1  # RoPE and the attention layouts (lkh.gemm_k_rope): Llama's q|k|v
comptime GLU = 2  # gate|up and the gated activation (lkh.gemm_k_swiglu), n = 2 F
comptime MM = 3  # no epilogue, fp16 rows out (lkh.gemm_k): Gemma 4's o, down and per-layer projection
comptime HEAD = 4  # Gemma 4's q|k|v with its norms over whole heads (g85w.qkv_w): WN = head dim / 64
comptime GATE = 5  # Gemma 4's per-layer gate: GELU times the per-layer inputs (g85w.pleg_w)


@fieldwise_init
struct Entry(Copyable, Movable):
    var kind: Int
    var n: Int
    var k: Int
    var rows: Int
    var tile: Int  # the fastest
    var narrow: Int  # the fastest of at most two tiles down: prompt lengths that are not a multiple of 256 rows


def entries() -> List[Entry]:
    return [
@ENTRIES@
    ]


def fits(tile: Int, n: Int, rows: Int) -> Bool:
    return rows % (64 * (tile // 10)) == 0 and n % (64 * (tile % 10)) == 0


def tile(kind: Int, n: Int, k: Int, rows: Int) -> Int:
    """The tiling for an n x k product of `kind` over `rows` prompt rows (a multiple of 128): the nearest tuned entry's
    in log(n), log(k) and log(rows), as AdrenoBLAS selects its kernels, among those whose tiling divides the shape."""
    var best = 21 if kind == ADD else (14 if kind == HEAD else 22)  # divides every shape
    var near = 1e30
    for e in entries():
        if e.kind != kind:
            continue
        var t = e.tile if fits(e.tile, n, rows) else e.narrow
        if not fits(t, n, rows):
            continue
        var d = (abs(log(Float64(n) / Float64(e.n))) + abs(log(Float64(k) / Float64(e.k)))
                 + abs(log(Float64(rows) / Float64(e.rows))))
        if d < near:
            near = d
            best = t
    return best
'''


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("step", choices=["run", "table", "report"])
    ap.add_argument("--model", default="llama3b", choices=list(MODELS))
    ap.add_argument("--rows", default=",".join(map(str, ROWS)))
    ap.add_argument("--kinds", default=",".join(KINDS))
    ap.add_argument("--rounds", type=int, default=7)
    ap.add_argument("--max-c", type=int, default=50, help="the GPU's temperature before each prompt length")
    ap.add_argument("--no-build", action="store_true")
    ap.add_argument("--device", help="table, report: this device's results, no phone needed")
    a = ap.parse_args()
    {"run": run, "table": table, "report": report}[a.step](a)


if __name__ == "__main__":
    main()
