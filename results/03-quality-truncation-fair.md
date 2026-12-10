# Truncation-aware analysis (auto)

- `finish=length` means the response hit `max_tokens` BEFORE writing its final answer;
  the plain grader then extracts from a partial answer, under-scoring that arm.
- FAIR = accuracy on the subset where BOTH the baseline and the loop arm finished with `stop`.

## Truncation rate (finish_reason=length)

| suite | baseline | t2 | t3 |
|---|---:|---:|---:|
| aime24 | 43.3% (13/30) | 33.3% (10/30) | 30.0% (9/30) |
| aime25 | 56.7% (17/30) | 30.0% (9/30) | 36.7% (11/30) |
| gpqa | 30.1% (135/448) | 21.4% (96/448) | 21.2% (95/448) |
| humanevalplus | 0.6% (1/164) | 0.0% (0/164) | 0.6% (1/164) |
| lcb | 27.6% (291/1054) | 1.3% (14/1054) | 2.4% (25/1054) |

## Accuracy suites - full (as graded) vs fair (both wrote an answer)

| suite | pair | stop∩stop n | base full | loop full | base fair | loop fair | Δfair |
|---|---|---:|---:|---:|---:|---:|---:|
| gpqa | baseline vs t2 | 301 | 70.1 | 71.4 | 87.0 | 85.7 | -1.3 |
| gpqa | baseline vs t3 | 301 | 70.1 | 71.7 | 86.7 | 85.0 | -1.7 |
| aime24 | baseline vs t2 | 16 | 40.0 | 43.3 | 68.8 | 62.5 | -6.2 |
| aime24 | baseline vs t3 | 16 | 40.0 | 46.7 | 68.8 | 68.8 | +0.0 |
| aime25 | baseline vs t2 | 13 | 40.0 | 53.3 | 92.3 | 84.6 | -7.7 |
| aime25 | baseline vs t3 | 12 | 40.0 | 53.3 | 91.7 | 91.7 | +0.0 |

_The 'full' columns reproduce the headline QUALITY.md (still affected by truncation); 'fair' removes it. If fair ≈ parity, the headline gain was a truncation artifact._

## Code suites (lcb / humanevalplus) - reported pass@1 + truncation only

| suite | baseline | t2 | t3 |
|---|---:|---:|---:|
| humanevalplus | 92.7  (trunc 0.6%) | 92.1  (trunc 0.0%) | 91.5  (trunc 0.6%) |
| lcb | 35.48  (trunc 27.6%) | 38.43  (trunc 1.3%) | 38.52  (trunc 2.4%) |

_LCB/HumanEval+ pass@1 needs the sandbox/evalplus to recompute, so these are not
fair-restated here; use their truncation % to judge how much the headline is suspect._
