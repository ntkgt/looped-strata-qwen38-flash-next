# Looped Qwen3.8-Flash-Next — looped-strata Evaluation Plan

Goal: on **this** box (2x Tesla V100-SXM2-32GB, sm_70, CUDA 12.8, UD-IQ4_XS-v31 pack),
answer the two questions the Hugging Face model card raises, using only what the
`PATH_TO_TUNING_HARNESS` harness can reproduce offline:

1. **Speed cost of looping** — how much prefill/decode `tok/s` drops at `T=2`/`T=3`
   versus stock/`T=1`, for the same weights on the same cards.
2. **Quality does not regress** — does the frozen base + `268 MB` overlay keep the
   same instruction-following quality (a bounded, self-contained accuracy A/B), and
   where do the looped replies differ from stock on fixed reasoning/code/math prompts.

Everything runs **unattended**: the suite stops the live `:15100` Strata (so this very
OpenCode loses its backend — expected), runs every arm back-to-back, writes a review,
and then `sudo shutdown -P now`. The launch wrapper detaches with `setsid nohup` so it
survives the OpenCode session dying.

---

## 1. What the HF model card claims (the reference)

From <https://huggingface.co/alesha-pro/Looped-Qwen3.8-Flash-Next>:

- `ckpt_final.safetensors` is a **pure 268 MB FP32 overlay** (`70.2 M` params, `0.056%`
  of base): core layers `[16..31]` run `T` recurrent passes, coda LoRAs on `[32..39]`,
  zero base-weight edits. `--loop-passes 1` = exact stock `T=1`.
- **Consumer RTX 3090 speed** (UD-IQ4_XS, RAM expert arena, DFlash2, 512 new tok):
  - 1x 3090: stock `T=1` (48L) `1,743` prefill / `132.6` decode → **looped `T=2` (64L)
    `1,205` prefill / `90.5–92.1` decode** (prefill `-31%`, decode `-31%`).
  - 2x 3090 `--layer-split auto` (K=25): `T=1` `3,390–3,508` / `171–193` → `T=2`
    `2,128–2,149` / `98–100` (decode `+23%` vs one card, still below stock `T=1`).
- **64k accuracy (vLLM FP8 / H200, `max_tokens=65536`, thinking sampling):**
  LiveCodeBench v6 `+8.00pp`, GPQA-Diamond `0.00pp`, AIME2025 `-3.34pp`,
  HumanEval+ Think `+0.61pp` → **+0.96pp total (731 items)**, `-34.2%` output tokens.
  Budget `24k` Gate-2: LiveCodeBench `+20pp`, AIME `+10pp`, GPQA `+4pp`.

**Hypotheses to test here (V100):**
- H1 (speed): `T=2`/`T=3` prefill and decode fall roughly proportionally to the extra
  core passes (`T` weighs the `[16..31]` block; ~`48 -> 64 -> 80` effective layers),
  mirroring the 3090 `-31%` order on our `16k:512` prefill and `512:1024` decode cells.
- H2 (quality): IFEval `prompt_strict`/`inst_strict` for `stock` / `T=1` / `T=2` / `T=3`
  stay within run-to-run noise (the overlay is opt-in; `T=1` must equal `stock`).
  Any arm that moves accuracy beyond the greedy floor is flagged for manual review.

## 2. Why the exact HF suites are not re-run here (and what we do instead)

`LiveCodeBench v6 / GPQA-Diamond / AIME2025 / HumanEval+` need their gated datasets, a
Python **code-execution sandbox**, and the 64k thinking-sampling protocol on FP8 H200.
That is out of scope for a single unattended V100 run that must finish and power off.
The `the tuning harness` repo already vendors a **reproducible, offline** accuracy harness —
`vendor/ifeval` (Google `instruction_following_eval`, strict code checker) — which is
what we use as the bounded quality signal. Speed is measured with the repo's own
`tools/dgx_bench.py` (`prompt_per_second` = prefill, `predicted_per_second` = decode).
Faithful HF-suite reproduction is listed as a follow-up (section 8).

## 3. Arms (one server per arm, all from the live `strata-iq4_xs-v31-g.json`)

Derived by `jq` exactly like `ab_v23_speed.sh`: **only** `exe` + `user_args`/`env`
differ, `api_key` dropped, fixed bench `PORT`. Never edit the unit file.

| tag     | exe                | `user_args` (loop)                              | meaning |
|---------|--------------------|-------------------------------------------------|---------|
| `stock` | fork `build/strata`| (none)                                           | baseline 48L on the looped build |
| `t1`    | fork `build/strata`| `--loop-adapter A --loop-passes 1`              | adapter loaded, exact stock `T=1` (control for loop cost) |
| `t2`    | fork `build/strata`| `--loop-adapter A --loop-passes 2`              | 64 effective layers |
| `t3`    | fork `build/strata`| `--loop-adapter A --loop-passes 3`              | 80 effective layers |

`A = PATH_TO_CHECKOUT/looped-adapter/ckpt_final.safetensors` (SHA-verified).
`stock` vs `t1` is the HF "exact stock `T=1`" sanity check; `t1` is the **control** the
`T=2`/`T=3` decode/prefill deltas are computed against, isolating recurrent-depth cost.

## 4. Speed measurement (`tools/dgx_bench.py`)

Cells chosen to mirror the HF consumer test shape (mid/long prefill + long decode) at a
bounded unattended runtime: `CELLS="4096:0:512,16384:0:512,512:0:1024"`, `ROUNDS=2`.
Per arm it writes `<arm>.jsonl` (raw) + `<arm>.summary.md`; the aggregate reads all
arms and emits:

- `results.csv` — per-cell `prompt_tok_s` (prefill), `decode_tok_s` (predicted), `ttft_s`, `wall_s` medians.
- `loop-delta.md` — **`T=2`/`T=3` vs `t1`** decode *and* prefill `tok/s` `Δ%` per cell,
  the headline "how much does looping slow it down" number.

Note (from the tuning repo): decode on this box is **±5–9% run-to-run** even at identical
argv; trust only deltas larger than that, hence `ROUNDS>=2` and medians.

## 5. Accuracy measurement (offline IFEval, vendored)

For each arm: bring the server up on `PORT` (no `api_key`), run
`vendor/ifeval/run_ifeval.py --port P --model M --limit N --out ifeval_<arm>.jsonl`
(resumable), then `--score` → `ifeval_<arm>.score.json` (`prompt_strict`, `inst_strict`).
`IFEVAL_LIMIT=200` default = a fixed paired subset across arms (fast, comparable A/B);
set `IFEVAL_LIMIT=541` for the full tuning-repo-comparable figure (slower). Then a
greedy `capture_text` battery (reason/knowledge/code/math/multi) per arm gives a
qualitative side-by-side, with `stock` vs `t1` as the run-to-run floor.

## 6. Success criteria

- **Speed:** `loop-delta.md` shows a monotonic `t1 > t2 > t3` drop in both prefill and
  decode, quantifying the recurrent-depth cost on V100 (expect roughly tens of %,
  consistent in *direction* with the 3090 card's `-31%`).
- **Quality:** `stock` and `t1` IFEval are statistically tied (confirms `T=1` = stock);
  `t2`/`t3` within the greedy floor on IFEval, or a clearly documented `Δpp` if they move.
- **Integrity:** every arm's `<arm>.effective.cmdline` contains its exact `--loop-*`
  flags (a missing flag = harness failure, never a result); `errors.log` empty.

## 7. How to run (NOT run yet — created only)

```sh
cd PATH_TO_CHECKOUT
# review, then launch fully detached so it survives OpenCode stopping (:15100 dies):
I_KNOW=1 ./eval/run_eval_detached.sh          # -> background eval_suite.sh + sudo shutdown -P now
# tuning knobs:  CELLS=... ROUNDS=2 IFEVAL_LIMIT=200 PORT=15199
# no power-off (restore live for a smoke):  POWER_OFF=0 ./eval/eval_suite.sh   (foreground)
```

Read afterwards (after reboot): `PATH_TO_CHECKOUT/bench/loop-<date>/FINAL-REVIEW.md`,
`loop-delta.md`, `results.csv`, `ifeval-*.score.json`, `<arm>.text`, `errors.log`.

## 8. Limits & faithful follow-up

- IFEval measures instruction-following, **not** the HF card's LiveCodeBench/GPQA/AIME
  code-reasoning gains; a V100 pass/fail here cannot confirm `+8pp`/`+20pp` and is not
  meant to. This run bounds **speed cost** + **no-regression**, nothing more.
- V100 has **no measured `--layer-split`**; we keep the proven peer expert-tier
  (`--peer-device 1`) single-active-GPU compute, so `T=2/3` costs are the single-card
  path, not the 2x-3090 `K=25` cyclic number.
- Faithful HF suites (`evalplus`, `livecodebench`, `AIME` with 64k thinking sampling +
  code sandbox) = separate, interactive effort, gated behind dataset download + sandbox.

## 9. Safety

- Only `systemctl stop/start strata.service` + `sudo shutdown -P now` touch the system;
  the unit file is never edited (matches `the tuning harness` policy).
- `POWER_OFF=1` default powers off after the review is written; `POWER_OFF=0` restores
  the live service for a foreground smoke test. The launch wrapper aborts without
  `I_KNOW=1`.

## 10. PATH_TO_PRODUCTION_STRATA baseline + final comparison

The same `eval_suite.sh` is parameterized (`EXE`, `ARMS`) so the baseline shares one
code path with the loop run — identical `CELLS/ROUNDS/IFEVAL`, so results align cell-for-cell:

- `eval_baseline.sh` → `EXE=""` (keeps the live `strata-iq4_xs-v31-g.json` production
  engine, `PATH_TO_BASELINE_ENGINE`), `ARMS="stock"`, `OUT=bench/baseline-*`.
- `run_baseline_detached.sh` → same detached + `sudo shutdown -P now` semantics.

Because each run powers the PC off, execute them across reboots, then compare (read-only):

```sh
# 1) baseline (production engine)  -> shutdown -> reboot
I_KNOW=1 ./eval/run_baseline_detached.sh
# 2) loop (fork, stock/t1/t2/t3)   -> shutdown -> reboot
I_KNOW=1 ./eval/run_eval_detached.sh
# 3) merge newest baseline-* + loop-* into COMPARISON.md (no shutdown)
python3 ./eval/compare.py --auto
#   -> bench/loop-*/COMPARISON.md : decode/prefill tok/s (Δ vs baseline AND vs T1)
#      + IFEval strict % (Δpp vs baseline), both performance and quality
```

`compare.py` reports two deltas per cell to separate the two questions:
- **Δ looped vs baseline** = the end-to-end looped-strata effect vs the current production box.
- **Δ T2/T3 vs T1** = the pure recurrent-depth cost (same build, only `--loop-passes`).
Quality side: `IFEval prompt_strict/inst_strict` for baseline `stock` vs loop `stock/t1/t2/t3`;
`stock`/`t1` should track the baseline (frozen base), with `T2/T3` deltas quantified in pp.

