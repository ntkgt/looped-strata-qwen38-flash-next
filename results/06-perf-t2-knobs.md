# Looped T=2 performance probe (max-context=262144 kept)
#
- variants: ['base', 'spec', 'conf']  rounds=1  box noise band +/-5-9%; single round -> <±10% is noise.

| cell | metric | base | spec | conf |
|---|---|---:|---:|---:|
| 2048n256 | decode | 47.5 | 48.2 | 44.5 |
|  | Δ% vs base |  | +1.5% | -6.3% |
| 2048n256 | prefill | 834.9 | 816.1 | 814.0 |
|  | Δ% vs base |  | -2.3% | -2.5% |
| 4096n1024 | decode | 47.7 | 56.5 | 47.1 |
|  | Δ% vs base |  | +18.4% | -1.3% |
| 4096n1024 | prefill | 966.3 | 963.3 | 965.7 |
|  | Δ% vs base |  | -0.3% | -0.1% |
| 16384n256 | decode | 52.2 | 47.4 | 49.6 |
|  | Δ% vs base |  | -9.2% | -5.0% |
| 16384n256 | prefill | 1091.6 | 1091.6 | 985.5 |
|  | Δ% vs base |  | +0.0% | -9.7% |
