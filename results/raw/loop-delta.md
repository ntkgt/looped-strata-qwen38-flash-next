# Looped-Strata speed - loop-delta vs t1 (control)

| cell | metric | t1 (T=1) | T=2 | Δ% | T=3 | Δ% |
|---|---:|---:|---:|---:|---:|---:|
| 512T0.0n1024 | decode tok/s | None | 53.5 | n/a | 40.3 | n/a |
| 512T0.0n1024 | prefill tok/s | None | 554.8 | n/a | 446.9 | n/a |
| 4096T0.0n512 | decode tok/s | None | 48.5 | n/a | 38.6 | n/a |
| 4096T0.0n512 | prefill tok/s | None | 963.3 | n/a | 767.0 | n/a |
| 16384T0.0n512 | decode tok/s | None | 51.9 | n/a | 39.5 | n/a |
| 16384T0.0n512 | prefill tok/s | None | 1026.1 | n/a | 827.5 | n/a |

## IFEval (offline, strict) - `IFEVAL_LIMIT` paired subset

| arm | prompt_strict % | inst_strict % |
|---|---:|---:|
| t1 | (none) | (none) |
| t2 | 82.0 | 87.42 |
| t3 | 83.5 | 88.05 |
