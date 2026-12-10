# Looped-Strata patch & how to apply

This project measures looped inference; it does **not** redistribute the engine
source. The recurrent-depth `--loop-adapter` support for **Qwen3.8-Flash-Next**
is not in upstream Strata — it lives on the fork branch below. This page tells you
what the patch is and every way to apply it.

## 0. What "the patch" is

- **Fork:** `alesha-pro/Strata`, branch **`feat/looped-qwen4exp`** (engine `0.1.70` base).
- **Upstream (MIT):** `Niko1221/Strata`.
- **Files that carry the loop feature** (present in the fork tree, absent/disabled upstream):
  - `engine/include/strata/kernels/loop_adapter.hpp`
  - `engine/src/kernels/cuda/loop_adapter.cu`
  - `engine/include/strata/inkling2/inkling2_loop.hpp`
  - `engine/src/inkling2/inkling2_loop.cpp`
  - `engine/cmake/strata_geometry.cmake` — gates `STRATA_WITH_LOOP` (see note in `results/04`)
  - `docs/LOOPED_ADAPTER.md`
  - `vllm_looped_qwen38/` — the data-center (vLLM FP8) plugin form of the same idea

> `--loop-passes` must be `>= 2` (the engine rejects `1` with an adapter). That is why
> this study has no `T=1` control arm — see `results/01` and `results/02`.

## 1. Build the patched engine (consumer CUDA)

The fork branch **is** the patched engine; building it is the apply step.

```sh
git clone -b feat/looped-qwen4exp https://github.com/alesha-pro/Strata.git
cd Strata/engine
cmake -B build -G Ninja -DCMAKE_BUILD_TYPE=Release \
      -DSTRATA_ENABLE_CUDA=ON -DSTRATA_BUILD_TESTS=OFF
cmake --build build --target strata --parallel
```

## 2. Get the adapter (SHA-256 pinned)

Download `ckpt_final.safetensors` + `ckpt_final.json` from
<https://huggingface.co/alesha-pro/Looped-Qwen3.8-Flash-Next> and verify:

```sh
echo "021b46c882468bd623b81a887ebd3ed2dcbc4c3a00a53e1ebb3b7c1d21230602  ckpt_final.safetensors" | sha256sum -c -
```

## 3. Enable looping at runtime (the deployment-level patch)

On an already-built patched engine, looping is switched on purely by arguments — no
per-model code change. Append to the engine run arguments:

```
--loop-adapter <adapter-path>/ckpt_final.safetensors --loop-passes 2
```

A serve run-config applies the same idea — add the two flags to `user_args` and, for the
peer (2-GPU) tier used in this study, the relevant env flags:

```jsonc
"env": {
  "STRATA_P2P_DECODE_SCATTER": "1",
  "STRATA_PEER_HEAD_SPLIT": "1",
  "STRATA_PEER_SHARED": "1",
  "STRATA_VERIFY_DEVICE_HITS": "1",
  "STRATA_PEER_IN_GRAPH": "1",
  "STRATA_DF2_PEER": "1"
}
```

Set `--loop-passes 2` for `T=2`, `3` for `T=3`. To reproduce this repo's harness against
your own paths, export the env vars the scripts need (`STR`, `LOOP`/`PROJ`, `SRC_CFG`,
`ENGINE`, `ADAPTER`, `IFEVAL`, `PORT`, …) — see each script header. The full unattended
driver is in [`../eval`](../eval/) (`EVAL_PLAN.md` is the methodology).

## 4. Data-center form (vLLM FP8) — no source fork

For `vLLM 0.34+` FP8, the same recurrent depth is a drop-in plugin from the fork
subdirectory `vllm_looped_qwen38/` (see its own README there).

## 5. Getting a plain source diff (optional)

We publish the fork reference rather than a committed `.patch` because the working
checkout is a **shallow (grafted) clone**, so a clean `upstream..fork` diff cannot be
produced from it offline. From a **full** clone of the fork you can generate one:

```sh
git fetch --unshallow origin
git log --oneline --up=niko1221/main          # find the base Strata commit
git diff <base-commit>..feat/looped-qwen4exp -- \
    engine/ docs/LOOPED_ADAPTER.md vllm_looped_qwen38/ > looped-strata.patch
```

Prefer building the branch (step 1) over applying a hand-made diff: the loop feature is
tightly coupled to the `0.1.70` engine, and the A/B in `results/04` shows a newer upstream
base does **not** compile the loop path for `flash_next`.
