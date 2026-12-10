# Looped-Strata × Qwen3.8-Flash-Next — V100 measurement & eval harness

Project slug: `looped-strata-qwen38-flash-next`

This project evaluates **looped-Strata** (the `--loop-adapter` recurrent-depth
engine feature) applied to **Qwen3.8-Flash-Next** (`T = 1 / 2 / 3` overlay) on
**2× Tesla V100-SXM2-32GB (sm_70)**. It holds the *results* and the *evaluation
harness* — it is **not** the engine. The looped engine + its patch live in the
upstream fork; what they are and how to build/apply them is documented in
[`patches/APPLY.md`](patches/APPLY.md) (see also [Provenance](#provenance--license)).

> 日本語: このリポジトリは Looped Qwen3.8-Flash-Next を **2×V100** で走らせた
> **速度・品質の測定結果**と**評価ハーネス（再現実行スクリプト）**の公開です。
> エンジン本体と patch は upstream フォーク側にあります。エンジン/モデル本体の
> 再配布はこのリポジトリには含みません（重さ・ライセンス上）。

---

## TL;DR (what we measured on V100)

Looping trades **speed for quality** on this box, but the trade is favorable for
reasoning/code:

- **Speed cost is structural** (recurrent depth): decode **−33% (T2)**, **−50% (T3)**;
  prefill **−25…−33% (T2)**. Matches the direction & order of the HF card's RTX-3090
  `−31%`. Single-card compute (V100 has no measured `--layer-split`).
- **Quality goes UP on hard suites** (HF-style, vs the stock baseline engine):
  **+8.31 pp avg (T2)** / **+9.18 pp avg (T3)** across AIME/GPQA/LCB, with
  **−29% total tokens** — so looping can cut cost despite lower tok/s.
- **Instruction-following is roughly flat**: IFEval `prompt_strict` −3.00 pp (T2) /
  −1.50 pp (T3) vs baseline.
- **No free lunch from upstream**: upstream `v0.2.28` cannot run looped Flash-Next at
  all (the loop adapter is compiled only for the `q4_lite` geometry), and
  `--batch/--slots` is rejected by the loop engine. See [`results/04`](results/04-upstream-ab.md).
- **Prefill-only looping is a trap**: capping prefill to one pass buys +24…34%
  prefill / −19…25% TTFT but **collapses decode** (early-EOS, wrong answers) → rejected.
  See [`results/05`](results/05-prefill-noloop.md).

## Setup

| item | value |
|---|---|
| GPUs | 2× Tesla V100-SXM2-32GB (`sm_70`), CUDA 12.8 |
| Model | `Qwen3.8-Flash-Next` Unsloth **UD-IQ4_XS-v31** pack |
| Engine | looped Strata fork `feat/looped-qwen4exp`, engine **0.1.70** |
| Adapter | `ckpt_final.safetensors` — 268 MB FP32 overlay, `70.2M` params |
| Adapter SHA-256 | `021b46c882468bd623b81a887ebd3ed2dcbc4c3a00a53e1ebb3b7c1d21230602` |
| Compute mode | peer expert tier (single-active-GPU), **no `--layer-split`** on V100 |
| Baseline engine | `PATH_TO_PRODUCTION_STRATA` production stock build (same box, same day) |

> Box decode noise band is ±5–9% run-to-run; we used medians over ≥2 rounds and only
> treat >10% deltas as real. Cells with `ROUNDS=1` (the knob probes) are single-shot.

## Results

Speed (looped `T2/T3` vs production stock baseline, `dgx_bench` medians):

| cell | decode base → T2 | decode base → T3 | prefill base → T2 | prefill base → T3 |
|---|---|---|---|---|
| 512 / 1024 | 80.8 → 53.5 (**−33.8%**) | → 40.3 (−50.1%) | 738.0 → 554.8 (−24.8%) | → 446.9 (−39.4%) |
| 4096 / 512 | 75.6 → 48.5 (−35.8%) | → 38.6 (−48.9%) | 1341.8 → 963.3 (−28.2%) | → 767.0 (−42.8%) |
| 16384 / 512 | 76.9 → 51.9 (−32.5%) | → 39.5 (−48.6%) | 1528.6 → 1026.1 (−32.9%) | → 827.5 (−45.9%) |

Quality (HF-style, accuracy % / pass@1 %, Δ vs baseline):

| suite (n) | baseline | T2 | T3 |
|---|---:|---:|---:|
| AIME 2024 (30) | 30.0 | 33.33 (+3.33) | 36.67 (+6.67) |
| AIME 2025 (30) | 30.0 | 46.67 (**+16.67**) | 46.67 (**+16.67**) |
| GPQA (448) | 32.14 | 46.21 (**+14.07**) | 47.54 (**+15.40**) |
| HumanEval+ (164) | 92.7 | 92.1 (−0.60) | 91.5 (−1.20) |
| LiveCodeBench v6 (1054) | 29.7 | 37.76 (**+8.06**) | 38.05 (**+8.35**) |
| **avg Δpp** | — | **+8.31** | **+9.18** |
| IFEval `prompt_strict` (200) | 85.0 | 82.0 (−3.00) | 83.5 (−1.50) |

**Honest caveat** ([`results/03`](results/03-quality-truncation-fair.md)): on the tiny
AIME suites (n=30) and GPQA, restricting scoring to items where *both* arms finished
without hitting `max_tokens` pulls the headline toward **parity** — some of the gain is a
truncation artifact (the baseline truncates far more on LCB: 27.6% vs 1.3%). AIME deltas
especially should be read as high-variance.

Full documents:

| file | topic |
|---|---|
| [`results/01-speed-vs-baseline.md`](results/01-speed-vs-baseline.md) | looped T2/T3 vs production baseline (speed + IFEval) |
| [`results/02-hf-quality.md`](results/02-hf-quality.md) | HF-style suites (AIME/GPQA/HumanEval+/LCB) + token/time |
| [`results/03-quality-truncation-fair.md`](results/03-quality-truncation-fair.md) | truncation-aware re-scoring (the honest view) |
| [`results/04-upstream-ab.md`](results/04-upstream-ab.md) | upstream v0.2.28 build A/B + `--batch` verdict |
| [`results/05-prefill-noloop.md`](results/05-prefill-noloop.md) | `STRATA_LOOP_PREFILL_PASSES=1` probe (rejected) |
| [`results/06-perf-t2-knobs.md`](results/06-perf-t2-knobs.md) | speculation/conf knobs on T2 (mostly noise) |
| `results/raw/` | `results-speed.csv`, `ifeval_*.score.json`, `loop-delta.md` |

## What this harness does

[`eval/`](eval/) is the unattended driver that produced the numbers:

- `eval_suite.sh` — per-arm (`stock`/`t2`/`t3`) server bring-up, `dgx_bench` speed
  cells, offline **IFEval**, greedy prompt battery, integrity checks. `EVAL_PLAN.md`
  is the full methodology (arms, hypotheses, success criteria).
- `compare.py` — merges the baseline run with the loop run → speed + IFEval `COMPARISON.md`.
- `quality/` — HF-style suites (AIME24/25, GPQA, HumanEval+, LiveCodeBench v6) via a
  Docker grading sandbox: `prepare_data.py` (downloads) → `gen.py` (serves + samples)
  → `grade.py` → `compare_quality.py` / `analyze_fair.py`. See `quality/README.md`.
- `perf_t2.sh`, `run_pfswitch.sh`, `run_ab.sh` — the focused probes in `results/04–06`.

```sh
cd eval
# read EVAL_PLAN.md and the script headers FIRST: several arms STOP the live :15100
# service and one-shot runs default to `sudo shutdown -P now`. Use POWER_OFF=0 for a smoke.
DRY=1 ./perf_t2.sh                       # print plan only, nothing runs
QUICK=1 ./quality/preflight.sh           # read-only go/no-go
```

All local paths in the scripts come from environment variables
(`STR`, `LOOP`, `PROJ`, `SRC_CFG`, `ENGINE`, `ADAPTER`, `IFEVAL`, `PORT`, …); the script
headers document them and several abort with a clear message if a required one is unset.

## Not included here (by design)

- **Engine + loop patch** → the fork (branch `feat/looped-qwen4exp`); build/apply steps
  in [`patches/APPLY.md`](patches/APPLY.md). This project runs a **0.1.70 fork**;
  upstream's loop path does not support `flash_next`.
- **Adapter weights** (`ckpt_final.safetensors`, 268 MB) → Hugging Face (SHA-256 above).
- **Base model / GGUF packs**, and the **HF dataset files** (`eval/quality/data/*.jsonl`)
  → re-fetched on demand by `prepare_data.py` (avoid redistributing gated/licensed data).
- **IFEval vendor** — expected at `PATH_TO_TUNING_HARNESS/vendor/ifeval`.

## Provenance & license

- Engine fork: **<https://github.com/alesha-pro/Strata>**, branch `feat/looped-qwen4exp`
- Upstream (MIT): **<https://github.com/Niko1221/Strata>**
- Adapter + 64k evals (HF): **<https://huggingface.co/alesha-pro/Looped-Qwen3.8-Flash-Next>**
- Recurrent-depth architecture inspiration: **<https://github.com/jasontitus/loopedqwen>** (MIT)

The harness and analysis in *this* repo are MIT-licensed (see [`LICENSE`](LICENSE)); third-party
model weights, datasets and the Strata engine remain under their respective licenses. The
numbers here are measurements from one V100 box — a same-direction sanity check, not
byte-identical to the HF blog harness (different hardware, GPQA open mirror, thinking-sampling
protocol).
