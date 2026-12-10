# HF-quality comparison: baseline (PATH_TO_PRODUCTION_STRATA) vs looped-strata (t2/t3)

Scores the looped fork against the production engine on standard HF-style
suites, generation being the only GPU step:

| suite | source | n | metric | how graded |
|---|---|---|---|---|
| `aime24` | HuggingFaceH4/aime_2024 | 30 | accuracy % | last `\boxed{int}` == gold (tolerates `336^\circ`) |
| `aime25` | opencompass/AIME2025 (I+II) | 30 | accuracy % | same |
| `gpqa`   | ankner/gpqa (open mirror of GPQA) | 448 | accuracy % | best-of-4 letter `ANSWER: X` |
| `humanevalplus` | evalplus HumanEval+ | 164 | pass@1 % | official `evalplus.evaluate` (base **+ plus** tests) |
| `lcb`    | livecodebench/code_generation_lite `release_v6` | 272 | pass@1 % | run code, stdout==expected on public+private |

GPQA note: canonical `Idavidrein/gpqa` is gated; we use an open copy
(`ankner/gpqa`, full GPQA, options re-shuffled deterministically). Set
`GPQA_DATASET=<id>` to override. Numbers are a same-direction sanity check,
**not** byte-identical to any blog harness.

`t1` is intentionally absent: the loop engine rejects `--loop-passes 1`
(`loop_adapter: --loop-passes must be >= 2`). Loop arms are `t2`/`t3`.

## Files
- `run_quality.sh` - one-shot: image -> data -> generate (per arm) -> grade -> `QUALITY.md`.
- `run_quality_detached.sh` - detached launcher (survives OpenCode losing the :15100 backend).
- `prepare_data.py` - downloads + normalises suites -> `bench/quality/data/<suite>.jsonl` (in docker).
- `gen.py` - hits an OpenAI `/v1` endpoint, resumable -> `bench/quality/out/<suite>__<arm>.jsonl`. Records per-request `prompt/completion/total_tokens` + `latency_s`.
- `grade.py` - scores -> `bench/quality/out/score_<suite>__<arm>.json` (HE+ via evalplus CLI).
- `compare_quality.py` - merges scores -> `QUALITY.md` incl. a **Tokens & time** table (total tok, decode tok/s, wall; loop vs baseline).
- `preflight.sh` - READ-ONLY go/no-go check (starts/stops nothing) before the long run.
- `eval.Dockerfile` - `python:3.11-slim` + `datasets==2.20.0` + `evalplus` (+numpy).

## How it runs (no secrets to configure)
- The model is served on the HOST via `PATH_TO_STRATA_INSTALL/serve/server.py`.
- **baseline** arm = production engine (`EXE` unset -> `PATH_TO_PRODUCTION_STRATA-pr7079/.../strata`).
- **t2 / t3** arms = `PATH_TO_CHECKOUT/Strata/build/strata` + `--loop-adapter looped-adapter/ckpt_final.safetensors --loop-passes 2|3`.
- Data download + grading run in a `docker` container with `--network=host`
  (grading executes untrusted model code inside that container; HF/evalplus
  caches persist under `bench/quality/hfcache`).
- Generation uses a dedicated bench port `15299` (api_key dropped). It **stops
  the live `:15100` service** for the run, then either restores it (`POWER_OFF=0`)
  or shuts the box down once (`POWER_OFF=1`, the default).

## Commands
```sh
cd PATH_TO_CHECKOUT/eval/quality

./preflight.sh                               # go/no-go (read-only) - run this first
DRY=1 ./run_quality.sh                       # print the plan only (nothing runs)

# quick slice on ONE arm, keep the box up (great first run / pipeline check):
I_KNOW=1 POWER_OFF=0 SUITES="gpqa humanevalplus" LIMIT=20 ./run_quality.sh

# full study, all arms + all suites, then shutdown once:
I_KNOW=1 ./run_quality.sh
# or detached (recommended for the long full run):
I_KNOW=1 ./run_quality_detached.sh

# full HumanEval+ (evalplus needs all 164 for a meaningful pass@1):
I_KNOW=1 SUITES=humanevalplus ./run_quality.sh
```

Env knobs: `SUITES ARMS LIMIT N PORT LIVE_PORT POWER_OFF IMAGE FORCE_BUILD
AIME_MAXTOK GPQA_MAXTOK HE_MAXTOK LCB_MAXTOK HE_PARALLEL GPQA_DATASET
LCB_CONFIG LCB_MAX GEN_TIMEOUT HE_TIMEOUT THINKING N`.
`gen.py` is resumable: re-running fills missing problems and skips done ones.

## Outputs
`PATH_TO_CHECKOUT/bench/quality/out/`
- `<suite>__<arm>.jsonl` raw responses; `score_<suite>__<arm>.json` per cell;
  `QUALITY.md` the comparison table (+ HE+ base/plus table + avg loop Δpp).

## Already validated (offline, GPU-free)
- prepare_data writes all 5 suites with correct counts.
- graders score crafted gold responses at 100% (AIME/GPQA/HumanEval+ base+plus);
  the LCB sandbox runner executes without error.
- baseline live smoke against the running :15100 produced sane values.
- token + latency capture and the Tokens & time aggregate verified live
  (baseline decode ~103 tok/s on the production/MTP engine).
- `preflight.sh` returns GO on this machine (only an expected "GPU busy by live
  strata" warning, which run_quality stops first).
