# Prefill No-Loop Probe: Reject

## Method

- Engine: fork `Strata/build/strata`, `strata 0.1.70`; adapter SHA-256 `021b46c882468bd623b81a887ebd3ed2dcbc4c3a00a53e1ebb3b7c1d21230602`.
- Identical T2 config (`max-context=262144`, production flags unchanged), `ROUNDS=2`.
- `t2`: normal looped prefill. `t2pf1_pf1`: `STRATA_LOOP_PREFILL_PASSES=1` was verified in the actual engine child; prefill keeps pass 0 only and decode remains T2.
- Box noise band is approximately +/-5-9%; changes above are materially larger than noise.
- The initial `t2pf1.jsonl` is **invalid and excluded**: its launcher did not propagate the environment variable into `dgx_bench`'s server child. Corrected data are `t2pf1_pf1.jsonl` and `t2pf1_pf1.bench.out`.

## Results

| prompt / generation | metric | T2 full prefill | T2 prefill pass-0 | change |
|--:|--:|--:|--:|--:|
| 16384 / 256 | prefill | 1036.3 tok/s | 1383.3 tok/s | **+33.5%** |
| 16384 / 256 | TTFT | 16.00 s | 12.04 s | **-24.8%** |
| 16384 / 256 | decode | 48.0 tok/s | 40.6 tok/s | **-15.5%** |
| 4096 / 512 | prefill | 967.1 tok/s | 1267.7 tok/s | **+31.1%** |
| 4096 / 512 | TTFT | 4.31 s | 3.31 s | **-23.3%** |
| 4096 / 512 | decode | 53.0 tok/s | 43.1 tok/s | **-18.7%** |
| 512 / 1024 | prefill | 551.8 tok/s | 684.1 tok/s | **+24.0%** |
| 512 / 1024 | TTFT | 1.08 s | 0.87 s | **-19.5%** |
| 512 / 1024 | decode | 52.8 tok/s | 50.3 tok/s | -4.6% |

The prefill gain is real and matches the removed second core pass. It is not usable: output behavior collapses after decode begins.

| prompt / generation | normal T2 completion | prefill pass-0 completion |
|--:|--:|--:|
| 16384 / 256 | 256 / 256 tokens, `length` both rounds | 21 / 14 tokens, `stop` both rounds |
| 4096 / 512 | 512 / 512 tokens, `length` both rounds | 14 / 26 tokens, `stop` both rounds |
| 512 / 1024 | 778 / 783 tokens, `stop` | 38 / 25 tokens, `stop` |

The 5-prompt greedy battery also diverged: reasoning, knowledge, code and box-label replies matched control, but the train problem changed from the correct `11:30` solution to unrelated Python using an invented 60 km / one-hour premise. Full IFEval was intentionally not run: this hard early-EOS regression already rejects the configuration.

## Conclusion

`STRATA_LOOP_PREFILL_PASSES=1` buys 24-34% prefill throughput and 19-25% lower TTFT, but it leaves pass-1 GDN/QSA recurrent and KV state unseeded across the prompt. Once decode resumes at T2, that state mismatch causes early EOS, lower decode speed, and wrong answers. It is **not a production serving option**.

Making decode-only looping viable requires a new recurrent/KV state-seeding design and likely adapter training for a pass-0 prompt plus looped decode regime. It is not a configuration-only optimization.
