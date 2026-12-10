# Strata A/B loop-performance analysis
#
- generated 2026-12-06 20:10  out `PATH_TO_CHECKOUT/bench/a-b-2026-12-06-1955`
- A = build upstream loop add-on (v0.2.28) vs current loop engine (0.1.70).
- B = concurrent aggregate throughput of looped T=2 with --batch/--slots.
- single stream, box noise band +/-5-9%: read <±10% as noise.

## Environment
```
date: 2026-12-06 19:55:35
host: Linux HOSTNAME 7.0.0-44-generic #44-Ubuntu SMP PREEMPT_DYNAMIC Fri Nov  6 02:38:04 UTC 2026 x86_64 GNU/Linux
loop engine: strata 0.1.70
nvcc: Build cuda_12.8.r12.8/compiler.35583870_0
gpu: Tesla V100-SXM2-32GB, 32768 MiB;Tesla V100-SXM2-32GB, 32768 MiB
vram now: 30272 MiB 32178 MiB
disk: /dev/nvme0n1p2  1.8T  1.3T  462G  74% /
live service: active  cores: 20
```

## B - concurrent throughput (looped T=2, aggregate tok/s)
- excluded invalid harness data: `b_base` (client bug before HTTP dispatch; corrected rerun is tagged `b_base_fixed`).
| variant | C | ok/sent | agg tok/s | per-req tok/s | ttft p95 | lat p95 | err | out tok |
|---|---|---|---|---|---|---|---|---|
| b_base_fixed | 1 | 1/1 | 38.7 | 38.7 | 1.19 | 6.61 | 0 | 256 |
| b_base_fixed | 2 | 2/2 | 45.4 | 36.4 | 6.21 | 11.28 | 0 | 512 |
| b_base_fixed | 4 | 4/4 | 44.2 | 18.7 | 18.43 | 23.17 | 0 | 1024 |

- **b_base_fixed**: aggregate 38.7->45.4 tok/s (C sweep [1, 2, 4]), peak +17% vs C=1; errors=0.
- **b_batch2**: engine rejected it: `--loop-adapter does not support --batch > 0 yet`.
- **b_batch4**: engine rejected it: `--loop-adapter does not support --batch > 0 yet`.

## A - upstream v0.2.28 loop build & compatibility
- build status: `OK` (binary `strata 0.1.75.0` produced; `--version` fine; `--help` segfaults but is not on the serve path).
- **ROOT CAUSE of arm failure (source-backed, `engine/cmake/strata_geometry.cmake:36-43`):** the `--loop-adapter` looped-core adapter is compiled in ONLY for geometry `q4_lite` (Qwen4-35B-A3B-Loop). For every other geometry — **Flash-Next included** — the build compiles WITHOUT the adapter (`STRATA_WITH_LOOP` undefined). So the generic `strata` engine we must use for Qwen3.8-Flash-Next rejects `--loop-adapter` → `unknown argument` (a_0228.engine.log:3) and the server dies before ready.
- Same file (line 45) confirms the **0.2.2x decode / long-prompt 1.5-4x speed-ups are also `q4_lite`-only**, NOT flash_next. So upstream offers no free speed win for our model.
- Implication: the looped Qwen3.8-Flash-Next capability lives **only in our fork** (`feat/looped-qwen4exp`, engine 0.1.70). Building upstream cannot replace it.

## A static compat (upstream v0.2.28)
- cuda loop adapter: present
- inkling2 (Qwen3.8 engine) loop: present
- per-request / thinking-limited loop control (grep, top hits):
    PATH_TO_CHECKOUT/Strata-v0228/terminal/serve/test_inkling_effort_tail.py:1:"""#7241 (opt-in): the thinking level of Inkling-2-Mini at the END of the prompt, so a request that changes only the level keeps the cached conversation.
    PATH_TO_CHECKOUT/Strata-v0228/terminal/serve/test_inkling_effort_tail.py:56:        self.assertEqual(inkling_dialect.effort_tail({"enable_thinking": False}), ("low", TURN.format("0")))
    PATH_TO_CHECKOUT/Strata-v0228/terminal/serve/test_inkling_effort_tail.py:101:        think = self.render(chat(4), reasoning_effort="high")           # thinking: the model opens its own thinking turn
    PATH_TO_CHECKOUT/Strata-v0228/terminal/serve/test_inkling_effort_tail.py:104:        self.assertTrue(tools.endswith(TURN.format("0") + "<|message_model|><|content_thinking|><|end_message|>"), tools[-200:])
    PATH_TO_CHECKOUT/Strata-v0228/terminal/serve/test_inkling_effort_tail.py:112:        for kw in ({}, {"reasoning_effort": "high"}, {"reasoning_effort": "none"}, {"enable_thinking": False}):
    PATH_TO_CHECKOUT/Strata-v0228/terminal/serve/test_parser_json_args.py:41:    p = OutputParser(thinking=False, tools=SCHEMAS, stream_tools=stream, recover=recover)
    PATH_TO_CHECKOUT/Strata-v0228/terminal/serve/test_inkling_ckpt_position.py:3:With `--tail-role-token` (the app writes "effort_position": "end" for every model) a request at a non-default thinking level ends with a level turn
    PATH_TO_CHECKOUT/Strata-v0228/terminal/serve/test_effort_paths.py:1:"""serve/test_effort_paths.py - every way a client sets the thinking level reaches the model's prompt (mock engine, no GPU).
    PATH_TO_CHECKOUT/Strata-v0228/terminal/serve/test_effort_paths.py:91:                                    {"messages": MSG, "chat_template_kwargs": {"enable_thinking": False}}), "none")
    PATH_TO_CHECKOUT/Strata-v0228/terminal/serve/test_effort_paths.py:96:    def test_anthropic_output_config_and_thinking(self):
    PATH_TO_CHECKOUT/Strata-v0228/terminal/serve/test_effort_paths.py:104:                                                             "thinking": {"type": "enabled", "budget_tokens": budget}}), want)
    PATH_TO_CHECKOUT/Strata-v0228/terminal/serve/test_effort_paths.py:105:        self.assertEqual(self.level("/v1/messages", {"messages": MSG, "max_tokens": 50, "thinking": {"type": "disabled"}}),
- loop test present: yes

engine loop/batch flags:
```
whole K/V in pinned RAM; the freed VRAM goes to expert slots. 0 (default):
                       cache holds the rest, giving slots back as the context grows (one GPU, with
  --conversation-cache-slots N  --serve: at most N parked conversations (default 4)
                       short side requests do not take the slots a long one needs (default 0 = park any)
  --batch N / --slots N  --serve (opt-in): up to N requests decode together in batch slots (2..8
                       normally; --batch-mtp waves more through eight-row windows),
                       each slot with its own session (VRAM like the main one); docs/BATCHING.md
  --batch-mtp          --batch (opt-in, needs --mtp and --spec): each slot also verifies one MTP proposal per
                       window (STRATA_BATCH_MTP=1 does the same); works on one GPU and on a layer split (the
                       slot drafters sit on the last stage's GPU; not with --batch-groups); needs VRAM per slot
  --batch-groups G     --batch with a layer split: the slots in G groups pipelined through the GPUs
                       of the batched prompt path (default 64, or 24 on Windows Strix Halo with a
                       UD-Q4_K_XL set, where the batched path is quicker from 26 tokens; 0 = off)
  --prefill CHUNK      batched prompt processing in chunks of CHUNK tokens (needs --native); auto =
```

build log (tail):
```
 9854 |         const auto& lay = strata::kernels::cpu::expert_layout();
      |                     ^~~
PATH_TO_CHECKOUT/Strata-v0228/engine/src/program/generate.cpp:9880:21: warning: unused variable ‘lay’ [-Wunused-variable]
 9880 |         const auto& lay = strata::kernels::cpu::expert_layout();
      |                     ^~~
PATH_TO_CHECKOUT/Strata-v0228/engine/src/program/generate.cpp: In lambda function:
PATH_TO_CHECKOUT/Strata-v0228/engine/src/program/generate.cpp:10014:29: warning: unused variable ‘lay’ [-Wunused-variable]
10014 |                 const auto& lay = strata::kernels::cpu::expert_layout();
      |                             ^~~
PATH_TO_CHECKOUT/Strata-v0228/engine/src/program/generate.cpp: In lambda function:
PATH_TO_CHECKOUT/Strata-v0228/engine/src/program/generate.cpp:18925:30: warning: unused variable ‘w’ [-Wunused-variable]
18925 |                 const double w = (double) bt_windows, wall = std::chrono::duration<double, std::milli>(Clock::now() - bt_start).count();
      |                              ^
[100%] Linking CXX executable strata
[100%] Built target strata
```

## A - loop T=2 single-stream perf (current 0.1.70 vs upstream 0.2.28)
### current 0.1.70 (reference)

# ref_0170

| cell | n | prompt tok/s | decode tok/s | ttft s | wall s |
|---|---|---|---|---|---|
| 2048 T=0.0 n=256 | 1 | 806.7 | 49.5 | 2.61 | 7.8 |
| 16384 T=0.0 n=256 | 1 | 1051.7 | 49.8 | 15.56 | 20.7 |
| 4096 T=0.0 n=1024 | 1 | 968.6 | 51.0 | 4.35 | 23.2 |

- could not compute decode delta (one or both arms did not run).

- a_0228: loop-engaged evidence: yes -> loop-adapter PATH_TO_CHECKOUT/looped-adapter
- ref_0170: loop-engaged evidence: yes -> loop-adapter PATH_TO_CHECKOUT/looped-adapter

## Recommendation (production 'A + T=2'?)
- **A is NOT a viable shortcut.** Building upstream v0.2.28 for our `flash_next` model gives an engine that cannot run looped T=2 at all (loop + flash-next speedups are `q4_lite`/Qwen4-only). Looping Qwen3.8-Flash-Next requires **our 0.1.70 fork**. To use upstream's newer flash_next kernels we would have to **port our fork's loop patch onto the 0.1.75 base** (real rebase/port; payoff uncertain because the headline gains are q4-only).
- **B: concurrency is not a usable lever for looped T=2.** `--batch/--slots` is **rejected by the loop engine** (`does not support --batch > 0 yet`). Without batching, the loop server only overlaps requests weakly: aggregate 38.7 -> 45.4 tok/s at C=2 (server-level overlap, NOT batch), then **stalls at C=4** (per-req 18.7 tok/s, TTFT p95 18.4s). Net: no throughput win at depth.
- **Current reference (looped T=2, 0.1.70):** decode 49.5 / 49.8 / 51.0 tok/s; prefill 807 / 1052 / 969 tok/s (single-stream, ROUNDS=1).
- **Bottom line:** there is no free speed win for looped T=2 from either A or B on this box today (consistent with the tuning harness BACKLOG: single-stream knobs exhausted, layer-split dead on V100). Keep current 0.1.70 looped T=2; do not adopt "A" as a shortcut. Only paths to faster looped T=2 are engineering work: port fork loop patch to 0.1.75 flash_next, and/or implement loop+batch in the fork.

_logs: b_*.concurrent.jsonl (B), a_0228./ref_0170. summary+engine.log (A), A_BUILD.log (build). reboot to inspect._
