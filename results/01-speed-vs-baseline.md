# Looped-Strata vs PATH_TO_PRODUCTION_STRATA baseline - COMPARISON

- baseline: ../bench/baseline-2026-12-02-2339 (production engine, stock)
- loop    : ../bench/loop-2026-12-03-0027 (fork build; arms present: t2, t3)
- control : NONE - use baseline stock as the reference
- comparable cells: 512/0.0/1024, 4096/0.0/512, 16384/0.0/512

> No within-loop control: the fork engine rejects T=1 with an adapter ('--loop-passes must be >= 2'), and this loop run carried no fork 'stock' arm. All deltas are vs the production BASELINE stock.

## decode tok/s (dgx_bench median)

| cell | baseline | loop T2 | ΔT2 vs base | loop T3 | ΔT3 vs base |
|---|---:|---:|---:|---:|---:|
| 512/0.0/1024 | 80.8 | 53.5 | -33.8% | 40.3 | -50.1% |
| 4096/0.0/512 | 75.6 | 48.5 | -35.8% | 38.6 | -48.9% |
| 16384/0.0/512 | 76.9 | 51.9 | -32.5% | 39.5 | -48.6% |

## prefill tok/s (dgx_bench median)

| cell | baseline | loop T2 | ΔT2 vs base | loop T3 | ΔT3 vs base |
|---|---:|---:|---:|---:|---:|
| 512/0.0/1024 | 738.0 | 554.8 | -24.8% | 446.9 | -39.4% |
| 4096/0.0/512 | 1341.8 | 963.3 | -28.2% | 767.0 | -42.8% |
| 16384/0.0/512 | 1528.6 | 1026.1 | -32.9% | 827.5 | -45.9% |

## Quality (offline IFEval, strict %)

| arm | prompt_strict | inst_strict | Δprompt vs baseline |
|---|---:|---:|---:|
| baseline stock | 85.0 | 89.94 | - |
| loop t2 | 82.0 | 87.42 | -3.00pp |
| loop t3 | 83.5 | 88.05 | -1.50pp |

- **decode tok/s @ cell 512/0.0/1024**: baseline=80.8  T2=53.5 (-33.8% vs baseline)  T3=40.3 (-50.1% vs baseline)
- **prefill tok/s @ cell 512/0.0/1024**: baseline=738.0  T2=554.8 (-24.8% vs baseline)  T3=446.9 (-39.4% vs baseline)

_Speed is single-active-GPU peer expert tier (V100, no --layer-split). IFEval measures instruction-following, not the HF 64k code-reasoning suites (LiveCodeBench/AIME/GPQA) - see EVAL_PLAN.md._
