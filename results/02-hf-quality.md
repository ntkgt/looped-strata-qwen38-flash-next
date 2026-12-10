# Looped-Strata - HF quality suites (COMPARISON)

- baseline arm: `baseline` (production engine, stock)
- arms present: baseline, t2, t3
- metric: AIME/GPQA = accuracy %, HumanEval+/LCB = pass@1 %
- deltas are vs baseline (pp). GPQA uses an open mirror (see README.md).

## Scores

| suite | baseline | t2 | t3 |
|---|---:|---:|---:|
| aime24 (n=30) | 30.0 | 33.33 (+3.33) | 36.67 (+6.67) |
| aime25 (n=30) | 30.0 | 46.67 (+16.67) | 46.67 (+16.67) |
| gpqa (n=448) | 32.14 | 46.21 (+14.07) | 47.54 (+15.40) |
| humanevalplus (n=164) | 92.7 | 92.1 (-0.60) | 91.5 (-1.20) |
| lcb (n=1054) | 29.7 | 37.76 (+8.06) | 38.05 (+8.35) |

## HumanEval+  (EvalPlus base vs plus tests)

| suite | baseline | t2 | t3 |
|---|---:|---:|---:|
| base pass@1 | 96.3 | 97.6 | 96.3 |
| plus pass@1 (reported) | 92.7 | 92.1 | 91.5 |

## Loop cost vs baseline (avg pp across measured suites)
- **t2**: +8.31pp avg across 5 suites
- **t3**: +9.18pp avg across 5 suites

## Tokens & time (summed across all suites)

| arm | total tok | prompt tok | completion tok | decode tok/s | gen wall (s) | reqs |
|---|---:|---:|---:|---:|---:|---:|
| baseline | 2592920 | 773885 | 1819035 | 99.7 | 18241 | 1726 |
| t2 | 1840360 (-29.0%) | 773885 | 1066475 | 64.8 (-35.0%) | 16449 | 1726 |
| t3 | 1856818 (-28.4%) | 773885 | 1082933 | 50.1 (-49.8%) | 21630 | 1726 |

_decode tok/s = completion_tokens / sum(per-request wall). Loop arms trade tok/s for depth - watch the total-tok column: looping only pays off if total tokens drop._

### total tokens per suite

| suite | baseline | t2 | t3 |
|---|---:|---:|---:|
| aime24 | 79414 | 72914 (-8%) | 67834 (-15%) |
| aime25 | 86412 | 71477 (-17%) | 73678 (-15%) |
| gpqa | 546909 | 509689 (-7%) | 520173 (-5%) |
| humanevalplus | 58950 | 58043 (-2%) | 56931 (-3%) |
| lcb | 1821235 | 1128237 (-38%) | 1138202 (-38%) |

## Analysis (auto)

- **t2**: quality quality IMPROVED (+8.31pp avg, -0.60..+16.67 over 5 suites); total tokens -29.0% vs baseline (fewer tokens); decode -35.0% tok/s; generation wall 274 min (+-1792s vs baseline)
- **t3**: quality quality IMPROVED (+9.18pp avg, -1.20..+16.67 over 5 suites); total tokens -28.4% vs baseline (fewer tokens); decode -49.8% tok/s; generation wall 361 min (+3389s vs baseline)

**Bottom line:** `t2` is the closest to baseline quality (+8.31pp). A loop arm is a win only if it is ~quality-neutral AND uses fewer total tokens (then it cuts cost despite lower tok/s); otherwise looping is not paying off here.

_AIME24/25 are only 30/30 problems - high variance; treat small deltas as noise. HumanEval+ graded with EvalPlus 'plus' tests; LCB graded by stdout match on public+private cases in a rlimit sandbox (function-format problems run via their starter's stdin driver). These are NOT byte-identical to the HF blog harness - same-direction sanity check._
