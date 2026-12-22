# Gemma 4 E2B and E4B on the Adreno 840, in Mojo

Google's on-device Gemma 4 models, [`google/gemma-4-E2B-it`](https://huggingface.co/google/gemma-4-E2B-it) (revision
`4adf1574`) and [`google/gemma-4-E4B-it`](https://huggingface.co/google/gemma-4-E4B-it) (revision `4ecc2ba6`), generate
text on the GPU of a Galaxy Z Fold (SM-F976U, Snapdragon 8 Elite Gen 5, Adreno 840, Android 17) in Samsung's Remote Test
Lab. Every GPU kernel is Mojo, compiled by the fork's adreno840 SPIR-V target. The program around them is Mojo too
(`DeviceContext`, built for Android by `android/build.py gemma4`) and runs on the phone. One program serves both
models; their sizes come from the manifest. Both checkpoints are Apache 2.0 and not gated. The weight matrices are
int4, or with `--storage int8` int8, which brings the outputs close to the bf16 models' at 1.5× the decode time (see
[int8](#int8)).

```
$ build/vla/venv/bin/python gemma4/run.py --model e2b --check --bf16
prompt: 19 tokens ('Explain in two sentences why the sky is blue.')
phone: weights: 1.212 GB in 1.0 s; 35 layers, hidden 1536 , context 2048
phone: decode: 46 steps, 27.44 ms/token ( 36.44 tokens/s )
output: "The sky appears blue due to a phenomenon called Rayleigh scattering, where shorter wavelengths of sunlight
are scattered more effectively by the Earth's atmosphere. These blue wavelengths are scattered across the sky, making
the sky appear blue to our eyes.<turn|>"
int4: phone logits within 1.71e-04 of the reference's (range -30.0 .. 21.4; median position 9.92e-05)
greedy: 47 of 47 phone tokens are the int4 reference's argmax
bf16: the original model's greedy choice agrees with the phone's token at 42 of 47 positions (teacher-forced on the
phone's tokens; first difference: position 22); mean KL(bf16 || int4) 0.2988
```

```
$ build/vla/venv/bin/python gemma4/run.py --model e2b --storage int8 --tokens 64 --check --bf16
phone: weights: 2.151 GB in 1.6 s; 35 layers, hidden 1536 , context 2048
phone: decode: 53 steps, 41.39 ms/token ( 24.16 tokens/s )
output: "The sky appears blue because of a phenomenon called Rayleigh scattering, where shorter wavelengths of sunlight
(blue and violet) are scattered more effectively by the Earth's atmosphere than longer wavelengths. This scattered blue
light reaches our eyes from all directions, making the sky appear blue.<turn|>"
int8: phone logits within 1.78e-04 of the reference's at 7 positions (all 262144 logits; range -30.0 .. 17.4; ...)
greedy: 54 of 54 phone tokens are the int8 reference's argmax
bf16: the original model's greedy choice agrees with the phone's token at 53 of 54 positions (teacher-forced on the
phone's tokens; first difference: position 58); mean KL(bf16 || int8) 0.0116
```

| | E2B | E4B |
|---|---|---|
| Decode, int4 | **28.1 ms a token (35.6 tokens/s)** | **53.8 ms a token (18.6 tokens/s)** |
| Decode, int8 | **41.1 ms a token (24.3 tokens/s)** | **83.0 ms a token (12.0 tokens/s)** |
| A 960-token prompt, batched prefill, int4 / int8 | **2.36 / 2.44 s** (int4: 406 tokens/s, 13× a token at a time) | **4.71 / 4.76 s** (204 tokens/s, 15×) |
| The same, projections on fp16 cooperative matrices ([`GEMMA4_GEMM=q`](#on-fp16-cooperative-matrices-gemma4_gemmq)), int4 / int8 | **1.41 / 1.43 s** (678 tokens/s) | **2.45 s** (int4; 393 tokens/s) |
| The same, KV-shared layers on the last row only ([pruned](#kv-shared-layers-on-the-last-row-only), the default), int4, on a QDC QRD (1.53 s unpruned there) | **0.55 s** (1,760 tokens/s) | not measured yet |
| Decode, int4, on that QRD after the 960-token prompt: [lanes a row](#lanes-a-row-for-the-int4-products) and the step [recorded and replayed](#a-recorded-step-replayed) (the defaults; 29.7–30.0 ms before) | **26.2–26.3 ms a token (38.1 tokens/s)** | not measured yet |
| On the GPU, int4 / int8 | 1.21 / 2.15 GB | 2.47 / 4.46 GB |
| bf16's greedy choice agrees, int4 → int8 (short, long prompt) | 42 of 47 → 53 of 54, 49 of 64 → 64 of 64 | 39 of 48 → 52 of 52, 55 of 64 → 64 of 64 |

- **Exact on its weights.** At every position checked, the phone's logits are within 1.9e-4 of transformers' own
  Gemma 4 layers running the same int4 or int8 weights (`reference.py`). That holds for all 262,144 logits, over a
  range of ±30. Every greedy token matches, in all checked runs (see [Checks](#checks) and [int8](#int8)). The long
  prompt crosses the 512-token sliding window and two prefill batches.
- **Against the bf16 models**, teacher-forced on the phone's tokens, the original weights' greedy choice agrees with
  int4 at 42 of 47 and 49 of 64 positions for E2B, and 39 of 48 and 55 of 64 for E4B (mean KL 0.30–0.62). The
  differences come from int4, not from the kernels. With int8 it agrees at 53 of 54 and 64 of 64 (E2B), and 52 of 52
  and 64 of 64 (E4B), with a mean KL of 0.003–0.012.
- **The weights never cross adb.** The phone downloads each checkpoint from Hugging Face itself: 10.2 GB in about 6
  minutes and 16.0 GB in about 15, matching Hugging Face's SHA-256 (`2db5482b…`, `cfbd3d2f…`). `gemma4_convert`
  (`convert.c`) then writes `gemma4.bin`, byte for byte the Mac's: SHA-256 `02bdea70…` (E2B, 1.213 GB) and
  `c6355f9c…` (E4B, 2.470 GB); with int8, `dbba9286…` (E2B, 2.151 GB, 11 s on the phone) and `3252f9fa…` (E4B,
  4.456 GB, 20 s).

## What is new in Gemma 4

The text model is not Gemma 3's, nor Gemma 3n's (no AltUp, LAuReL or activation sparsity). From `config.json` and
transformers 5.5.4's `modeling_gemma4.py`:

| | E2B | E4B |
|---|---|---|
| Layers, hidden | 35 × 1536 | 42 × 2560 |
| Query heads, KV heads | 8, 1 | 8, 2 |
| Sliding layers (window 512): head dim, RoPE | 256, θ 10⁴ | 256, θ 10⁴ |
| Full layers: where, head dim, RoPE | every 5th; 512, θ 10⁶ on the first quarter ("proportional") | every 6th; the same |
| Layers that reuse earlier K/V | the last 20 | the last 18 |
| MLP (GELU-tanh) | 6144; 12288 in the 20 K/V-sharing layers | 10240 |
| Per-layer input | 256 a layer: a 262144 × 8960 embedding | 262144 × 10752 |
| Vocabulary (tied head), final soft-cap | 262144, 30 | the same |

- **Norms:** RMS norms multiply by their weight, not Gemma 3's 1 + w. Every sub-layer's output is normed before its
  residual add. Q and K get an RMS norm over each head, and V one without a weight. Attention has no scale (1.0).
- **K/V sharing:** a layer at or past `num_hidden_layers - num_kv_shared_layers` has no K or V projection. It attends
  over the cache of the last earlier layer of its type, sliding or full (E2B: layers 13 and 14; E4B: 22 and 23). That
  layer filled it earlier in the same step.
- **Per-layer inputs:** each token also looks up a row of a second embedding: 256 values per layer, times 16. They are
  added to a projection of the token's scaled embedding (RMS-normed per layer), and the sum is divided by √2.
  After its MLP, each layer gates a 256-wide projection of the residual stream with its slice
  (GELU-tanh(W_g x) ⊙ slice). It then projects that back to the hidden size, norms it, adds it, and multiplies the
  residual stream by a learned layer scalar.

## Weights

`export.py` reads only `model.safetensors`' header (by HTTP range request) and writes the layout of `gemma4.bin`:
`recipe.txt` for `convert.c`, `manifest.txt` for the program, and the two RoPE tables. Those tables come from
transformers' own `Gemma4TextRotaryEmbedding` in fp32, so the proportional RoPE matches exactly.

| | Format | E2B | E4B |
|---|---|---|---|
| q/k/v (fused), o, gate/up (fused), down, per-layer gate and projection, per-layer input projection | int4, an fp16 scale per 64 | 1.00 GB | 2.11 GB |
| Output head (the tied embedding) | int4, an fp16 scale per 64 | 0.21 GB | 0.36 GB |
| Norms, layer scalars | fp32 (bf16 exactly) | < 1 MB | < 1 MB |
| **`gemma4.bin`, all on the GPU** | | **1.21 GB** | **2.47 GB** |
| Token embedding (input side) and per-layer embedding | bf16, left in `model.safetensors` | 0.8 + 4.7 GB | 1.3 + 5.6 GB |

- **int4** is `llama/kernels`' `gemv_q4` storage: symmetric, 8 weights a uint32, low nibble first. Each scale is the
  fp16 of max |w| / d for the d in 6.5 … 9 with the least squared error, as in `qwen3moe/convert.c`. The bf16 weights
  are quantized directly.
- **The two embeddings stay in the checkpoint.** For each token, the program reads its row of each from
  `model.safetensors` on the phone: 3 KB and 18 KB for E2B. They are exact, scaled on the CPU as transformers scales
  them in fp32, and copied to the GPU. The per-layer table alone is 4.7 GB; the GPU never needs more than a row of it.
- On the Mac, `fetch.py` keeps a sparse copy of `model.safetensors`: only the byte ranges something reads (4.6 GB of
  E2B's 10.2, 9.3 GB of E4B's 16.0), plus embedding rows on demand. `convert.c` runs on that copy unchanged and writes
  the same `gemma4.bin`.

`export.py --storage` picks each matrix's format. int8 is symmetric too, with int4's scale layout: an fp16 scale per
64 weights of a row (the fp16 of max |w| / 127), q = rint(w / scale) clamped to ±127, 4 weights a uint32, low byte
first, so plain int8 rows. A storage other than int4 keeps its recipe, manifest, RoPE tables and `gemma4.bin` in
`<model>/<storage>/`, on the Mac and on the phone; `model.safetensors` stays one per model.

| `--storage` | int8 | int4 | `gemma4.bin`, E2B | E4B |
|---|---|---|---|---|
| `int4` (the default) | | every matrix | 1.21 GB | 2.47 GB |
| `int8` | every matrix but the head | the head | 2.15 GB | 4.46 GB |
| `mixed` | attention, per-layer input matrices, MLPs of the layers with their own K/V | the head, MLPs of the layers that reuse K/V | 1.59 GB | 3.75 GB |

## How a token runs

`model.mojo`'s `step()` makes 3 + 12 per layer + 2 launches: 425 for E2B, 509 for E4B. Each matrix-vector kernel
(`gemv`, `gate_up_gelu`, `ple_gate`, `head`) comes in an int4 and an int8 form, and the step picks the one for each
matrix's storage; below, "int4" is either.
1. The per-layer inputs: `per_layer_model_projection` (int4), then `ple_prep`: per layer, scale by D^-½, RMS norm,
   add the embedding row × 16, divide by √2. Then `start`: the residual stream is the scaled embedding, and its first
   norm.
2. For each layer:
   1. q/k/v (int4; only q in a K/V-sharing layer);
   2. `qk_norm_rope`: Q and K norms and RoPE, and the scale-free V norm. K and V go into this layer's cache row.
   3. `attn_scores` (a thread per KV head and position computes the 8 or 4 query heads that share it, so each K row
      is read once) and `attn_values`, over the window's 512 positions or all of them, in the K/V-source layer's
      cache;
   4. o (int4), then `norm_add`: post-attention norm, residual add, and the pre-MLP norm;
   5. `gate_up_gelu` (gate and up rows of one int4 matrix, GELU-tanh × up), down (int4), `norm_add`;
   6. `ple_gate` (int4, GELU, × the layer's slice), the per-layer projection (int4, 256 wide), and `norm_add`: its
      norm and add, the layer scalar, and the next layer's input norm.
3. The head with the soft-cap (int4, 262144 rows), then `argmax`.

The host reads each next token (4 bytes) and its two embedding rows, then enqueues the next step. Activations and the
KV cache are fp32. The cache holds 2048 positions; only the 15 (E2B) or 24 (E4B) layers with their own K/V have one.

## Prefill

`Gemma4.prefill` runs the prompt in batches of up to 512 rows (`GEMMA4_PREFILL`, `run.py --prefill`). Only the
layers with their own K/V run on every row; the KV-shared layers after them run on the last row alone
([below](#kv-shared-layers-on-the-last-row-only)). In a batch:
- **Projections** are one matrix product each on the matrix units: llama's `p_gemm_q4`, which unpacks int4 into fp32 in
  shared memory and multiplies on KHR cooperative matrices (fp32, 64 × 64 × 8). The export's layout is already its
  layout. An int8 matrix goes to `kernels/p_gemm_q8.mojo`, the same kernel unpacking int8.
- **Attention** is on the matrix units too: qwen3's three kernels, for heads of 256 and 512, grouped KV heads, the
  sliding window, and batches that start mid-prompt. `p_scores_mma` computes Q Kᵀ per 64 rows and 64 keys, with K
  read straight from the cache. Then `p_softmax`, then `p_values_mma` (P V). A block reads only the keys in its rows'
  windows. The caches start zeroed, so keys past the prompt add 0 × 0.
- **Row kernels** (norms, residual adds, RoPE, GELU products) take every row of the batch at once.

The first version computed attention with scalar dot products: a workgroup per head and row. On the 960-token prompt,
it was 1.70 of 3.88 s. On the matrix units it is 0.28 s, and the whole prompt takes 2.36 s for E2B (4.71 s for E4B).

Per kernel on the 960-token prompt, each launch submitted and waited for alone (`step_profile.py --prefill`, so a
little above a normal run's total):

| Launches | E2B | E4B |
|---|---|---|
| gate/up (int4, matrix units) | 1.01 s (2.1 TFLOP/s) | 2.12 s (2.1 TFLOP/s) |
| down (int4, matrix units) | 0.58 s (1.8 TFLOP/s) | 1.25 s (1.8 TFLOP/s) |
| q/k/v and o (int4, matrix units) | 0.31 s | 0.65 s |
| attention: Q Kᵀ, softmax, P V | 0.28 s | 0.37 s |
| per-layer inputs: gates and projections (int4, matrix units) | 0.08 s | 0.15 s |
| norms, residual adds, RoPE, GELU products, head | 0.18 s | 0.30 s |
| **total** | **2.44 s** (a normal run: 2.36 s) | **4.85 s** (4.71 s) |

The int4 projections are 80–86% of a prompt. They run at the rate `p_gemm_q4` reaches for Llama (1.7–2.1 TFLOP/s).

### KV-shared layers on the last row only

Layers 15–34 of E2B (24–41 of E4B) compute no K or V: they read layers 13 and 14's caches. A prompt row's output
from those layers therefore reaches nothing but that row's own logits, and a prompt needs only its last row's. So
batches before the last stop after the last layer with its own K/V, and the last batch runs the KV-shared layers for
its last row alone, through `step()`'s layer (`Gemma4.layer`): matrix-vector products on fp32 activations, as every
generated token takes them. llama.cpp's Gemma 4 graph prunes the same rows (upstream PR #31356).
`GEMMA4_PRUNE=0` runs every row through every layer, as before.

In E2B those layers hold 70% of the projections' multiply-adds per row (their MLPs are 12,288 wide, against 6,144),
in E4B 42%. On a QDC SM8850 QRD (Adreno 840, Android 16), E2B int4, the post (960 tokens), `GEMMA4_GEMM=q`, one
warm-up then three runs, each after the GPU cooled to 45 °C:

| | Prompt | Decode |
|---|---|---|
| Before (the previous build) | 1.529–1.534 s | 30.4–31.0 ms/token |
| This build, `GEMMA4_PRUNE=0` | 1.531–1.534 s | 30.5–31.3 ms/token |
| **This build, pruned** | **0.544–0.548 s (2.8×, 1,760 tokens/s)** | 30.4–30.6 ms/token |
| llama.cpp b8e1f3f (Qualcomm's OpenCL branch), Q4_0, `llama-bench -p 960 -fa 1` | 0.594 s (1,617 tokens/s) | |
| The same with Qualcomm's binary kernel library | 0.502 s (1,911 tokens/s) | |

Checks, 16 greedy tokens and their logits:
- `GEMMA4_PRUNE=0` is bit-identical to the previous build.
- Pruned, the KV caches are unchanged (the layers that fill them are). Every decode row's logits are bit-identical,
  and the greedy tokens are the same.
- The prompt's own logits row moves by up to 0.41 (KL 2.8e-4) to the unpruned one. Against `reference.py` on the
  same int4 weights, its KL is 9.9e-4, against 2.7e-4 unpruned. The decode rows' KL on the same check is median
  7.5e-5, max 2.3e-3. The top-1 and top-10 match.

E4B takes the same code and is not yet measured. The Adreno 850 has its own section below.

### On the Adreno 850's matrix units: the whole prompt in one piece (E2B)

With `LKH_850=1 GEMMA4_GEMM=q`, a prompt of up to 4,096 tokens runs in one piece on fused kernels
(`Gemma4.prefill_w`, [`kernels/g85w.mojo`](kernels/g85w.mojo)), not in batches of 512 rows with separate products and
glue. `GEMMA4_WHOLE=0` brings the batches back. It is on for E2B; E4B needs `GEMMA4_WHOLE=1` and has not been run.

| tokens | batches of 512 | in one piece | |
|---|---|---|---|
| 512 | 154 ms | **67 ms** (7,660 tokens/s) | 2.3× |
| 1,024 | 313 ms | **128 ms** (8,020) | 2.5× |
| 2,048 | 639 ms | **235 ms** (8,730) | 2.7× |
| 4,096 | 1,363 ms | **472 ms** (8,670) | 2.9× |
| 4,096, every token different | 1,383 ms | **516 ms** (7,940) | 2.7× |

Qualcomm Device Cloud SM8975 (driver E17.52.10.04), int4, 2026-12-22. Each figure is the mean of prefills run three in
a row from at most 40 °C, after a warm-up, and includes reading the prompt's embedding rows from the checkpoint. The
4,096-token prompt has 876 different tokens; the last line's has 4,096, as `llama-bench`'s random prompts nearly do.
Against Qualcomm's OpenCL branch of llama.cpp (827398b, `llama-bench`, flash attention on), the same day on the same
phone, runs interleaved, each started at about 35 °C or below, random tokens for both:

| tokens/s | Mojo | llama.cpp + kernel library | llama.cpp, open kernels | Mojo / library |
|---|---|---|---|---|
| 4,096 tokens (3 rounds) | **7,924** (517 ms) | 2,966 | 1,997 | 2.67× |
| 512 tokens (2 rounds) | **7,030** (72.8 ms) | 2,966 | | 2.4× |

Micro-batches of 1,024 (2,910) and 2,048 (2,433) and the branch's 21 December commit e86a851 (2,933) are no faster for
llama.cpp at 4,096 tokens. On the text prompt Mojo took 467 ms in this session.

What changed, for each of the 15 layers that run on every row:
- **q/k/v** (`qkv_w`): the product, the norm over each head, RoPE, the attention's tiles and decode's fp16 cache in one
  kernel. A workgroup holds a whole head.
- **Attention** (`fa_w`): flash attention in one pass, over the last 512 positions or all of them. Its Q Kᵀ takes four
  tile products at a time. Fully unrolled, its subgroups' loads pushed each other out of the cache: 5.6 ms a
  sliding-window layer and 55.6 a full one at 4,096 rows, now 3.3 and 18.7 with the same arithmetic.
- **gate/up** with GELU, writing down's operand; the **per-layer gate** with its GELU product; and each sub-layer's
  **output norm, residual add and the next norm** in one pass (`norm_add_w`).
- **Embeddings:** only the rows of the prompt's different tokens go to the GPU, which gathers them (12 ms; every position's rows took 79).
- **Tilings** come from [`k850_table.mojo`](../lfm2/kernels/k850_table.mojo), measured by
  [`tuner/fused.py`](../tuner/README.md#the-adreno-850s-fused-products-fusedpy) for each product and prompt length.

One 4,096-token prefill by kind of kernel (`GEMMA4_PROFILE=1`, which waits after each launch and so adds about 120 ms):

| | gate/up | norms | down | attention, full | q/k/v | attention, sliding | o | per-layer gate | last row | embeddings, per-layer inputs |
|---|---|---|---|---|---|---|---|---|---|---|
| ms | 150 | 89 | 89 | 62 | 58 | 47 | 43 | 22 | 17 | 17 |

**Checks**, against the fp32 path (`LKH_850=0`, no `GEMMA4_GEMM`):
- The first four tokens are the same at 300, 512, 1,500 and 4,096 tokens. KL of their logits: at most 4.4e-4, except
  7.3e-3 for one row at 512 tokens, where the batches give 1.3e-2.
- 32 greedy tokens after the 4,096-token prompt: the first 19 are the same. At the 20th the fp32 path's two best tokens
  are 0.016 apart (KL 2.4e-4) and this path takes the other one.
- 40 prefills in a row leave bit-identical K/V caches in every layer. The norms sum through shared memory for this
  reason (`_sum64`).
- The tilings do not change the output: the tuned build's logits are bit-identical, at those four lengths, to the ones
  from before the table (2 × 2 tiles for everything but q/k/v).

### On fp16 cooperative matrices (`GEMMA4_GEMM=q`)

The 840 has no matrix unit, and its fp16 product (64 × 64 × 16) runs at twice the fp32 one's ceiling. With
`GEMMA4_GEMM=q` (`run.py --env GEMMA4_GEMM=q`), each projection of a batch uses `lfm2/kernels/lkh.mojo` instead, as
Qwen3-4B's `QWEN3_GEMM=q` does:
1. `pack_x` packs X into fp16 tiles in the layout the 840 reads fastest.
2. `gemm_hq` unpacks the int4 or int8 rows (a scale per 64) into fp16 shared memory inside the product.
   `gemma4.bin` keeps its one copy of each matrix, shared with decode.
3. K is split into chunks of 2048, each written as an fp16 partial product. `sum_parts` adds the chunks in fp32.

On the Fold, each run after the GPU cooled to 45 °C:

| Model, storage, prompt | Prompt, fp32 products | Prompt, `GEMMA4_GEMM=q` |
|---|---|---|
| E2B, int4, the post (960 tokens; 3 rounds) | 2.33–2.35 s | **1.41–1.42 s (1.65×, 678 tokens/s)** |
| E2B, int8, the post (3 rounds) | 2.40–2.41 s | **1.42–1.43 s (1.69×)** |
| E2B, int4, the sky (19 tokens; 2 rounds) | 311–315 ms | **167–169 ms (1.86×)** |
| E4B, int4, the post (3 rounds) | 4.66–4.67 s | **2.44–2.45 s (1.91×, 393 tokens/s)** |

Checked as in [Checks](#checks), against the reference on the same weights and against bf16:

| Model, storage, prompt | Max \|phone − reference\| | Greedy = reference | bf16 agrees | Mean KL(bf16 ‖ storage) |
|---|---|---|---|---|
| E2B, int4, the post | 0.57 (median position 0.28) | 64 of 64 | 49 of 64 | 0.62 |
| E2B, int8, the post | 0.47 (median position 0.29) | 64 of 64 | 64 of 64 | 0.0054 |
| E2B, int4, the sky | 0.78 (median position 0.13) | 47 of 47 | 42 of 47 | 0.30 |
| E4B, int4, the post | 0.77 (median position 0.30) | 63 of 64 | | |

The logits move by up to 0.8, against 1.2e-4 with fp32 products, because the 840 rounds every partial sum of an fp16
product to fp16. On the long prompt, the mean KL against the int4 reference over the 8 rows checked is 6.1e-4 (E2B)
and 4.8e-4 (E4B). Every greedy token of E2B is still the reference's. E4B's one exception is a near tie: at the 53rd
generated token, the reference's top two logits are 0.021 apart. For E2B, the agreement with bf16 and its KL are the
same as with fp32 products (E4B's bf16 check was not rerun). The per-layer gate reads the residual stream itself,
not a normed copy, in fp16. Its range held for these prompts: the logits stayed finite. Decode is unchanged.

Each product alone (`llama/bench_hq.mojo`, `android/build.py llamahq`), at 512 rows with `pack_x`:

| Projection (E2B) | `p_gemm_q4` | `gemm_hq`, int4 | `p_gemm_q8` | `gemm_hq`, int8 |
|---|---|---|---|---|
| q/k/v, 2560 × 1536 | 1.77 TFLOP/s | 4.06 | 1.76 | 4.26 |
| o, 1536 × 2048 | 2.04 | 3.70 | 1.93 | 3.60 |
| gate/up, 12288 × 1536 | 2.16 | 5.03 | 2.15 | 5.01 |
| down, 1536 × 6144 | 2.12 | 4.26 | 1.97 | 4.09 |

## Checks

`reference.py` runs transformers' own Gemma 4 text model on the Mac, a decoder layer at a time, in fp32. It uses
transformers' scaled embeddings (on just the rows used), `project_per_layer_inputs`, `Gemma4TextRotaryEmbedding`, the
causal and sliding-window masks of `masking_utils`, each `Gemma4TextDecoderLayer` with the `shared_kv_states` dict
those layers fill and read, and the final norm. The head is the tied embedding with the soft-cap, as in
`Gemma4ForCausalLM`. `reference.py --selftest` checks this driver against transformers' whole `Gemma4ForCausalLM` on
a tiny random model with E2B's structure. That model has sliding and full layers, proportional RoPE, K/V sharing, the
double-wide MLP and per-layer inputs, and its prompt is longer than its window. The two give identical logits (max
difference 0.0).

`run.py --check` has the phone write its logits after the prompt and after generated tokens. It keeps 8 rows of
1 MB each, because the bridge pulls 0.7 MB/s. It compares them with the reference's on the same int4 weights
(dequantized from `gemma4.bin`), and checks every generated token against the reference's argmax. `--bf16` runs the
checkpoint's own bf16 weights (in fp32) on the same tokens.

| Model, prompt | Prompt run | Max \|phone − reference\| (int4) | Greedy = reference (int4) | bf16 agrees | Mean KL(bf16 ‖ int4) |
|---|---|---|---|---|---|
| E2B, the sky (19 tokens) | a token at a time | 1.7e-4 (all 47 rows) | 47 of 47 | 42 of 47 | 0.30 |
| E2B, the sky | batched prefill | 1.3e-4 | 47 of 47 | | |
| E2B, the post (960 tokens) | batched prefill | 1.2e-4 | 64 of 64 | 49 of 64 | 0.62 |
| E4B, the sky | a token at a time | 1.6e-4 | 48 of 48 | 39 of 48 | 0.41 |
| E4B, the sky | batched prefill | 1.7e-4 | 48 of 48 | | |
| E4B, the post | batched prefill | 1.2e-4 | 64 of 64 | 55 of 64 | 0.34 |

The logits range over about ±30 (the soft-cap). "bf16 agrees" counts the positions where the original model's
argmax, teacher-forced on the phone's tokens, is the phone's token. The bf16 reference runs the checkpoint's bf16
weights in fp32 arithmetic. On E4B's sky prompt the first difference is the answer's first token.

The int4 weights' error is ordinary for 4 bits. Every quantized matrix sampled (E2B's head, per-layer input
projection, and the matrices of layers 0, 4, 14, 15, 20 and 34) is within 9.4–18% of its bf16 original (relative L2),
most of them about 10%. The differences come at a few positions where int4 flips a confident choice. On the sky
prompt, at position 22, bf16 says " because" (p = 0.98) and int4 says " due". At most positions both are nearly
certain of the same token. No single part dominates the error. With one group of matrices kept in bf16
(`reference.py --keep`), E2B's mean KL on the sky prompt goes from 0.30 to:

| bf16 for | Mean KL | Greedy agreement |
|---|---|---|
| nothing (the phone's int4) | 0.30 | 42 of 47 |
| the head | 0.26 | 40 of 47 |
| attention (q/k/v, o) | 0.26 | 41 of 47 |
| the MLPs | 0.23 | 41 of 47 |
| the per-layer input matrices | 0.22 | 41 of 47 |

So the gap to bf16 is int4 rounding, spread over the whole model. [int8](#int8) closes it.

## int8

`--storage int8` stores every matrix but the head in 8 bits. Both models then make the bf16 models' greedy choice at
every position of the long prompt and at all but one of the short prompt's. The mean KL is 25–130× smaller than
int4's:

| Model, prompt | Storage | Prompt run | Max \|phone − reference\| | Greedy = reference | bf16 agrees | Mean KL(bf16 ‖ storage) |
|---|---|---|---|---|---|---|
| E2B, the sky | int4 | a token at a time | 1.7e-4 | 47 of 47 | 42 of 47 | 0.30 |
| | **int8** | a token at a time | 1.8e-4 | 54 of 54 | **53 of 54** | **0.012** |
| | mixed | a token at a time | 1.9e-4 | 55 of 55 | 49 of 55 | 0.14 |
| E2B, the post | int4 | batched prefill | 1.2e-4 | 64 of 64 | 49 of 64 | 0.62 |
| | **int8** | batched prefill | 1.0e-4 | 64 of 64 | **64 of 64** | **0.0054** |
| | mixed | batched prefill | 1.3e-4 | 64 of 64 | 63 of 64 | 0.032 |
| E4B, the sky | int4 | a token at a time | 1.6e-4 | 48 of 48 | 39 of 48 | 0.41 |
| | **int8** | a token at a time | 1.7e-4 | 52 of 52 | **52 of 52** | **0.0031** |
| | mixed | a token at a time | 1.4e-4 | 54 of 54 | 52 of 54 | 0.038 |
| E4B, the post | int4 | batched prefill | 1.2e-4 | 64 of 64 | 55 of 64 | 0.34 |
| | **int8** | batched prefill | 1.6e-4 | 64 of 64 | **64 of 64** | **0.0033** |
| | mixed | batched prefill | 1.2e-4 | 64 of 64 | 59 of 64 | 0.022 |

Each storage's reference is `reference.py` on its own weights (dequantized from its `gemma4.bin`), as in
[Checks](#checks). The answers change with the weights, so the counts differ. E2B's sky answer now starts as bf16's
does ("The sky appears blue because of", where int4 says "due to"), and runs 54 tokens.

**Why int8, and why not the head.** The gap is spread over the model, so the storage was chosen by simulation first:
`reference.py`'s layers with the weights quantized in numpy from the bf16 checkpoint, on E2B's 960-token prompt,
teacher-forced on the phone's int4 tokens. A smaller int4 group barely helps, while 8 bits nearly close the gap. An
fp16 scale per 64 int8 weights costs 3% more bytes than one per row, cuts the KL 3.4×, and keeps int4's scale layout:

| Every quantized matrix as | Mean KL | bf16 argmax agrees | E2B bytes |
|---|---|---|---|
| int4, a scale per 64 (`int4`) | 0.62 | 49 of 64 | 1.21 GB |
| int4, a scale per 32 | 0.45 | 51 of 64 | 1.28 GB |
| int8, a scale per row | 0.0082 | 63 of 64 | 2.28 GB |
| int8, a scale per 64 | 0.0024 | 64 of 64 | 2.35 GB |

Then which matrices need the 8 bits: all int8 (a scale per 64) but one part left in int4.

| int4 for (the rest int8) | Mean KL | bf16 argmax agrees | Saves (E2B) |
|---|---|---|---|
| nothing | 0.0024 | 64 of 64 | |
| the head | 0.0085 | 62 of 64 | 0.20 GB |
| the per-layer input matrices (2% of the weights) | 0.12 | 56 of 64 | 0.02 GB |
| attention (q/k/v, o) | 0.22 | 52 of 64 | 0.14 GB |
| the MLPs | 0.17 | 53 of 64 | 0.78 GB |
| the MLPs of layers 0–14 | 0.12 | 54 of 64 | 0.21 GB |
| the MLPs of layers 15–34 (they reuse K/V; double-wide) | 0.033 | 60 of 64 | 0.57 GB |
| the head and the MLPs of layers 15–34 (`mixed`) | 0.036 | 61 of 64 | 0.77 GB |

Every part but the head costs 0.1–0.2 of KL in int4, even the per-layer input matrices at 2% of the weights. Better
int4 rounding (GPTQ, AWQ) would have to shrink the error of nearly every matrix as far as 8 bits do, which have a
16× finer step. It would also need a calibration set, and the phone's converter would have to reproduce the
rounding, or the phone would download a precomputed file instead of the checkpoint. The head is the exception: in
int4 it adds only 0.006, and keeping it int4 saves 0.20 GB (E2B) or 0.34 GB (E4B) of every token's reads. So `int8`
keeps it int4. On E4B's long prompt the same simulation gives 0.34 for int4, 0.0012 with every matrix int8, 0.0039
with the head int4 (`int8`), and 0.026 for `mixed`.

`mixed` also leaves the K/V-sharing layers' MLPs in int4, the largest block that costs little there (0.57 GB of
E2B's reads). On the phone it reaches 0.032 on E2B's long prompt but 0.14 on the sky prompt, where int8 gets 0.012
(E4B: 0.022 and 0.038, against 0.0033 and 0.0031). So `int8` is the one to use when the answers should be bf16's,
and `mixed` sits between.

**What it costs.** Prefill barely changes (2–4% more): `p_gemm_q8` unpacks int8 into the same fp32 tiles in shared
memory as `p_gemm_q4`, and the matrix products, not the weight reads, set its time. Decode reads 1.8× the bytes and
takes 1.5× as long, since the int8 matrix-vector products run at least as close to the memory's rate as int4's and
the rest of a step (norms, attention, launches) does not grow. One series on a second Galaxy Z Fold of the same model
and build (the first one's lab session ended), each run after 90 s idle (battery 27.1–29.4 °C at the start), 64
tokens generated or up to the end of turn. On that freshly wiped phone the first batched prefill took 16.4 s instead of
4.7, so each storage first ran once untimed.

| Model, storage | `gemma4.bin` | The sky, a token at a time: prompt, decode | The sky, batched: prompt, decode | The post (960 tokens), batched: prompt, decode |
|---|---|---|---|---|
| E2B, int4 | 1.21 GB | 0.53 s, 28.0 ms/token | 0.31 s, 28.1 ms/token | 2.35 s, 30.3 ms/token |
| E2B, **int8** | 2.15 GB | 0.76 s, **41.1 ms/token** | 0.31 s, 41.1 ms/token | **2.44 s**, 43.1 ms/token |
| E2B, mixed | 1.59 GB | 0.62 s, 33.1 ms/token | 0.32 s, 32.6 ms/token | 2.37 s, 35.5 ms/token |
| E4B, int4 | 2.47 GB | 1.03 s, 54.2 ms/token | 0.58 s, 54.6 ms/token | 4.68 s, 57.9 ms/token |
| E4B, **int8** | 4.46 GB | 1.53 s, **83.0 ms/token** | 0.58 s, 82.9 ms/token | **4.76 s**, 87.4 ms/token |
| E4B, mixed | 3.75 GB | 1.35 s, 73.0 ms/token | 0.59 s, 73.1 ms/token | 4.73 s, 76.2 ms/token |

int4's numbers match the first phone's ([Speed](#speed)) within 1%. int8 decodes at 1.47× int4's time on E2B and
1.53× on E4B; mixed at 1.18× and 1.35×.

Where an E2B decode step goes, int4 against int8 (`step_profile.py --storage`: each launch submitted and waited for
alone, so about 0.1 ms each of submission on top):

| Launches | int4 | int8 |
|---|---|---|
| gate/up + GELU | 12.9 ms | 20.6 ms |
| down | 9.3 ms | 12.7 ms |
| q/k/v and o | 9.8 ms | 14.5 ms |
| per-layer gate and projection | 7.5 ms | 7.0 ms |
| head + soft-cap (int4 in both) | 4.5 ms | 4.5 ms |
| norms, residual adds, attention, RoPE, the rest | 22.9 ms | 22.9 ms |
| **all 425 launches, each alone** | **66.9 ms** | **82.2 ms** |

The int8 gate/up launches read 1.07 GB in 20.6 ms, 52 GB/s even with each launch's submission counted.

## Speed

On the Galaxy Z Fold, each run after 90 s idle (battery 26.5–29.8 °C at the start), 64 tokens generated or up to
the end of turn:

| | E2B: prompt | E2B: decode | E4B: prompt | E4B: decode |
|---|---|---|---|---|
| The sky (19 tokens), a token at a time | 0.54 s | 28.1 ms/token | 1.05 s | 53.8 ms/token |
| The sky, batched prefill | 0.31 s | 28.4 ms/token | 0.58 s | 56.0 ms/token |
| The post (960 tokens), batched prefill | **2.36 s** (406 tokens/s) | 30.6 ms/token | **4.71 s** (204 tokens/s) | 58.0 ms/token |
| The post, a token at a time | 31.6 s (30 tokens/s) | 39.6 ms/token* | 69.4 s (14 tokens/s) | 90.8 ms/token* |

\* after 31 or 69 s of continuous work: the phone throttles.

- **Decode** reads all of `gemma4.bin` for every token: 1.21 GB in 28.1 ms (43 GB/s) for E2B, 2.47 GB in 53.8 ms
  (46 GB/s) for E4B. Llama 3.2 1B in int4 reads 51 GB/s on this GPU with the same `gemv_q4` arithmetic.
- **Context:** after 960 tokens a step takes 2.5 ms (E2B) or 4 ms (E4B) more. Attention then reads up to 512
  positions in the sliding layers and all 960 in the full ones, as fp32 K and V.
- **The prompt in batches** is 13–15× faster than a token at a time on 960 tokens, and 1.7–1.8× on 19.

Where a decode step goes (`step_profile.py`: each launch submitted and waited for alone, so each also pays about
0.1 ms of submission that a normal step, 64 launches a submission, does not):

| Launches | E2B | E4B |
|---|---|---|
| gate/up + GELU (int4) | 12.7 ms | 24.7 ms |
| down (int4) | 9.2 ms | 17.2 ms |
| q/k/v and o (int4) | 10.6 ms | 17.6 ms |
| head + soft-cap (int4, 262144 rows) | 4.5 ms | 7.9 ms |
| per-layer gate and projection (int4) | 7.0 ms | 8.6 ms |
| norms and residual adds (3 a layer) | 10.9 ms | 13.3 ms |
| attention scores and values, q/k norm + RoPE | 10.8 ms | 12.6 ms |
| the rest (per-layer inputs, argmax) | 1.5 ms | 1.0 ms |
| **all 425 / 509 launches, each alone** | **67.2 ms** | **102.9 ms** |
| a normal step | 28.1 ms | 53.8 ms |

The small launches each cost about the 0.1 ms floor here. Batched in a normal step, most of their cost disappears:
the step is not much more than the int4 matrix-vector products.

### Lanes a row for the int4 products

A 64-lane workgroup a row (`gemv`, `head`, `gate_up_gelu`, `ple_gate`) reads E2B's 1536-weight rows, 768 bytes, in
three 4-byte loads a lane. `g4k.gemv_r`, `gate_up_r` and `ple_gate_r` give a row 2^LOG lanes (`lanes_for`: 32 for
rows of 1024-2047 weights, 64 from 2048, 8 below) and load 16 bytes (32 weights) a lane a step. They are the default
for int4 matrices; `GEMMA4_GEMV=g4k` goes back, and int8 matrices keep the old kernels.

`bench_gemv.mojo` times each of E2B's shapes on the GPU alone (launches in one submission, each on its own slice of a
448 MB pool). On a QDC SM8850 QRD a plain 16-byte read of the pool runs at 68.7 GB/s:

| Shape | a row a workgroup | lanes a row (`lanes_for`) |
|---|---|---|
| gate/up + GELU, f = 12288 (20 layers) | 332 µs, 60.5 GB/s | 321 µs, 62.5 GB/s (32 lanes) |
| gate/up + GELU, f = 6144 (15 layers) | 172 µs, 58.4 GB/s | 159 µs, 63.1 GB/s |
| head, 262144 × 1536 | 4.60 ms, 46.5 GB/s | **3.18 ms, 67.4 GB/s** |
| down, 1536 × 12288 | 185 µs, 54.3 GB/s | 167 µs, 60.2 GB/s (64 lanes) |
| o, 1536 × 2048 | 35.6 µs, 47.0 GB/s | 30.1 µs, 55.5 GB/s |
| q/k/v, 2560 × 1536 | 44.5 µs, 46.9 GB/s | 36.6 µs, 57.0 GB/s |
| per-layer projection, 1536 × 256 | 15.4 µs, 13.6 GB/s | 6.3 µs, 33.0 GB/s (8 lanes) |

Every form matches the old kernel within 1e-6 of the largest output on random weights. In the model, E2B on the
same QRD after the 960-token prompt, each run after the GPU cooled to 45 °C:

| | Decode | One step on the GPU alone (one submission) |
|---|---|---|
| a row a workgroup (`GEMMA4_GEMV=g4k`) | 29.7–30.0 ms (33.5 tokens/s) | 28.2 ms |
| **lanes a row** | **28.3–28.4 ms (35.3 tokens/s)** | 25.7 ms |

The logits move by at most 3.2e-5 (the same tokens, the same KL to `reference.py`). A step saves 2.5 ms of GPU time
but 1.45 ms of decode: the host takes 13 ms to record a step's 425 launches (about 30 µs each, more while it also
submits), so the GPU now waits for it part of the time. E4B (64 lanes a row for its 2560-weight rows) is not yet
measured.

### A recorded step, replayed

With a driver plugin that has `M_driver_vulkan_graph_*` (`driver/`, from e6eae59), `Gemma4.decode` runs the first
step as usual, records the second, and from the third on replays it: one call, no launch encoded on the host. What
changes between steps goes through device memory, written before each replay: the token's two embedding rows
(`xin1`, `raw1`) and its position (`dpos`). The kernels that depend on the position read it from there
(`g4k.qk_norm_rope_d`, `attn_scores_d`, `attn_values_d`), and the scores' grid covers the longest span (the
512-position window, or the whole context in the full layers), its threads past this step's span doing nothing. The
three are loaded with the model, not in the first step (that took 170 ms). `GEMMA4_GRAPH=0`, or a plugin without
the calls, encodes every step as before.

The same QRD, the 960-token prompt, 48 tokens generated (47 decode steps, the first two included), each run after
the GPU cooled to 45 °C; the plugin built from `driver/` at e6eae59 or later:

| | Decode |
|---|---|
| encoded each step (`GEMMA4_GRAPH=0`) | 28.1–28.4 ms (35.4 tokens/s) |
| **replayed** | **26.2–26.3 ms (38.1 tokens/s)** |

A replayed step takes 25.8–26.4 ms, the time the GPU needs for it alone (25.7 ms): decode no longer waits for the
host. The first step takes 37 ms and the recorded one 31 ms. The logits are bit-identical to `GEMMA4_GRAPH=0`'s.

### A 4,096-token prompt

`export.py --context 4608` writes a manifest and RoPE tables for 4,608 positions to `ctx4608/`; that directory, with
a link to the same `gemma4.bin`, is the model directory. `prompts/long4k.txt` is 4,096 tokens with the chat template:
the start of `../BLOG-COOPMAT.md`, then the same request to summarize. E2B int4 on the same QRD, 64 tokens generated,
each run after the GPU cooled to 45 °C, against llama.cpp b8e1f3f (Qualcomm's `opencl/x2-unified-everything`
branch, `ggml-org/gemma-4-E2B-it-GGUF` Q4_0, with and without Qualcomm's kernel library):

| | Decode | Prompt |
|---|---|---|
| **This program** (graph replayed; `GEMMA4_GRAPH=0`: 29.5 tokens/s) | **30.8–31.1 tokens/s** (32.2–32.4 ms) | 2.57–2.60 s |
| llama.cpp (`llama-bench` tg64 at depth 4096; `llama-completion`: 27.7–28.6) | 28.6–28.8 tokens/s | 1.8 s (library) / 2.2 s |
| llama.cpp with Gemma 4's MTP drafter (`gemma-4-E2B-it-assistant`, `--spec-type draft-mtp`), 1 / 2 / 3 drafted tokens | 22.5 / 20.2 / 19.0 tokens/s (library) | |

The drafter is accepted for 33% of first drafts at this length (63–69% at 960 tokens), and llama.cpp's
draft-and-verify step costs about 59 ms against 35 ms for a plain step. Against `reference.py` at 4,096 tokens, the
greedy token agrees at all 16 positions checked (median KL 2e-4). At 4K a step takes 6 ms more than at 960 tokens:
attention reads every cached position as fp32 K and V.

## Run it

```bash
build/vla/venv/bin/python gemma4/export.py --model e2b        # build/gemma4/e2b: recipe, manifest, RoPE, tokenizer
build/vla/venv/bin/python gemma4/fetch.py --model e2b         # the Mac's sparse model.safetensors (4.6 GB of 10.2)
cc -O2 -ffp-contract=off -o build/gemma4/bin/convert gemma4/convert.c
(cd build/gemma4/e2b; ../bin/convert hf recipe.txt gemma4.bin)                       # for the reference
build/vla/venv/bin/python gemma4/export.py --model e2b --storage int8   # build/gemma4/e2b/int8: recipe, manifest, RoPE
(cd build/gemma4/e2b/int8; ../../bin/convert ../hf recipe.txt gemma4.bin)
build/vla/venv/bin/python gemma4/export.py --model e2b --context 4608   # build/gemma4/e2b/ctx4608: for prompts/long4k.txt
python3 android/build.py gemma4                               # build/android/gemma4: gemma4, gemma4_convert, runtime
D=/data/local/tmp/gemma4
adb push build/android/gemma4 $D/
adb push build/gemma4/e2b/manifest.txt build/gemma4/e2b/recipe.txt build/gemma4/e2b/rope_sliding.f32 \
    build/gemma4/e2b/rope_full.f32 $D/e2b/
adb shell "cd $D/e2b; curl -sSL -o model.safetensors https://huggingface.co/google/gemma-4-E2B-it/resolve/4adf15748de9e1a0097b6274cee9c15836c41c37/model.safetensors"
adb shell "cd $D/e2b; $D/gemma4/gemma4_convert . recipe.txt gemma4.bin"
adb push build/gemma4/e2b/int8/manifest.txt build/gemma4/e2b/int8/recipe.txt build/gemma4/e2b/int8/rope_sliding.f32 \
    build/gemma4/e2b/int8/rope_full.f32 $D/e2b/int8/
adb shell "cd $D/e2b/int8; $D/gemma4/gemma4_convert .. recipe.txt gemma4.bin"     # the same checkpoint, int8
build/vla/venv/bin/python gemma4/run.py --model e2b --check --bf16                 # the sky prompt
build/vla/venv/bin/python gemma4/run.py --model e2b --storage int8 --check --bf16
build/vla/venv/bin/python gemma4/run.py --model e2b --prefill --check --prompt-file gemma4/prompts/long.txt
build/vla/venv/bin/python gemma4/run.py --model e2b --prefill --check --prompt-file gemma4/prompts/long.txt \
    --env GEMMA4_GEMM=q                                       # the batches' projections on fp16 cooperative matrices
build/vla/venv/bin/python gemma4/step_profile.py --model e2b [--storage int8] [--prefill]   # time per kernel
```

E4B is the same with `e4b` and its revision, `4ecc2ba63bcac23ba4a767fc87025b1450f84c9c`. The phone needs no Python.
`run.py` tokenizes with the chat template on the Mac. It pushes the ids as a file, because a 960-token prompt's ids
on the `adb shell` line dropped the lab's bridge. Then it runs one plain command per `adb shell`.

## Follow-ups

- **Between int4 and int8.** int8 decodes at about 1.5× int4's time. A 5- or 6-bit storage, or GPTQ-style rounding
  for the int4 MLPs of `mixed`, could land in between; [int8](#int8) shows where the error comes from.
- **The rest of the prompt.** With the projections on fp16 cooperative matrices (`GEMMA4_GEMM=q`), attention and
  the row kernels are a larger share; `pack_x` could fuse into the norms and the GELU product that feed each
  projection.
- **Fewer decode launches.** A quarter of a step's launches are single-workgroup norms and residual adds; replayed,
  they cost GPU time only (a few µs each between the matrix-vector products), so fusing them saves less than before.
- **Speculative decoding.** A replayed step is at the GPU's time for reading the weights once; more tokens per read
  (a drafter, as `../lfm2`'s DSpark) is what is left for decode.
- **The Hexagon NPU for prefill**, as for π0's prefix (`../npu`).
- **Images and audio.** The checkpoints hold vision and audio towers; only the text model runs here.

## Files

| File | |
|---|---|
| `export.py` | `gemma4.bin`'s layout from `model.safetensors`' header: `recipe.txt`, `manifest.txt`, RoPE tables from transformers; `--storage` int4, int8 or mixed |
| `fetch.py` | the Mac's sparse copy of `model.safetensors`: the ranges `convert.c` and `reference.py` read, by HTTP range request |
| `convert.c` | `model.safetensors` to `gemma4.bin` (int4 with searched scales or int8, fp32 norms); macOS and Android, the same bytes |
| `kernels/g4k.mojo` | decode kernels (int4 and int8 matrix-vector products, norms, RoPE, attention, per-layer inputs, soft-capped head, argmax) and prefill's row and attention kernels |
| `kernels/g85w.mojo` | the Adreno 850's whole-prompt prefill: products fused with norms, RoPE, GELU and residual adds, one-pass flash attention |
| `kernels/p_gemm_q8.mojo` | prefill's int8 projections: `llama/kernels/prefill`'s `p_gemm_q4`, unpacking int8 |
| `model.mojo` | the weights, the embedding rows from the checkpoint, `step()`, `decode()` (recorded and replayed) and `layer()`, and `prefill()` |
| `gemma4.mojo` | the program: prompt, greedy decode, logits for checking, the phone's timings |
| `reference.py` | transformers' Gemma 4 text layers one at a time, on a storage's int4/int8 weights or bf16; `--selftest` against `Gemma4ForCausalLM` |
| `run.py` | tokenize (chat template), run on the phone, decode the text, check against `reference.py` |
| `step_profile.py` | time per kernel of a decode step or a prefill (`VK_SERVER_PROFILE=2`) |
| `bench_gemv.mojo` | the int4 matrix-vector kernels on E2B's shapes, and the plain-read ceiling |
| `prompts/long.txt` | the 960-token prompt: the start of this repo's Part 4 post, then "Summarize the text above in three sentences." |
| `prompts/long4k.txt` | the 4,096-token prompt: more of the same post, the same request |
