#!/usr/bin/env python3
"""prepare_data.py - download + normalise the HF quality suites into one
schema per line so gen/grade stay light (stdlib-only, GPU-free).

RUN THIS INSIDE THE DOCKER IMAGE (python:3.11 + datasets + evalplus), on the
host it has no deps. Writes <DATA>/<suite>.jsonl, one object per problem:

  {"id","suite","prompt","answer"?,"options"?,"entry_point"?,
   "base_tests"?,"plus_tests"?,"starter_code"?,"tests"?,"platform"?,"difficulty"?}

Suites: aime24, aime25, gpqa, humanevalplus, lcb.
GPQA uses an OPEN mirror by default (the canonical Idavidrein/gpqa is gated);
override with GPQA_DATASET. A missing/gated GPQA is skipped, not fatal.
"""
import os, sys, json, random, warnings
warnings.filterwarnings("ignore")

DATA = os.environ.get("QDATA", os.path.join(os.path.dirname(os.path.abspath(__file__)), "data"))
os.makedirs(DATA, exist_ok=True)

# ---- prompt templates (fixed for all arms so the comparison is apples-to-apples) ----
AIME_T = ("You are a careful competition mathematician. Solve the problem step by step. "
           "End with your final answer, an integer from 0 to 999, on its own line formatted as "
           "\\boxed{{INTEGER}}.\n\nProblem:\n{problem}\n")
GPQA_T = ("Answer the following graduate-level multiple-choice question. Think carefully, then "
          "give your final choice on a line exactly as 'ANSWER: <letter>'.\n\n{question}\n\n"
          "{options}\n")
HE_T = ("You are an expert Python programmer. Implement the function described below. "
        "Output ONLY the complete function code in a single ```python code block "
        "(include the def line). No tests, no explanation.\n\n{prompt}\n")
LCB_T = ("You are an expert competitive programmer. Write a correct Python solution. "
         "If the problem is interactive/functional, complete the provided starter code and keep its "
         "input/output handling; otherwise read from stdin and write to stdout. "
         "Output ONLY the Python code in one ```python code block.\n\n"
         "### Problem: {title}\n{content}\n\n### Starter code (may be empty; keep it unchanged)\n"
         "```python\n{starter}\n```\n")


def w(name, rows):
    p = os.path.join(DATA, f"{name}.jsonl")
    with open(p, "w") as f:
        for r in rows:
            f.write(json.dumps(r, ensure_ascii=False) + "\n")
    print(f"  wrote {name}.jsonl : {len(rows)} items")


# ---------------- AIME ----------------
def prep_aime24():
    from datasets import load_dataset
    ds = load_dataset("HuggingFaceH4/aime_2024", "default", split="train")
    rows = []
    for r in ds:
        rows.append({"id": f"aime24-{r['id']}", "suite": "aime24",
                     "prompt": AIME_T.format(problem=r["problem"]),
                     "answer": str(r["answer"]).strip()})
    w("aime24", rows)


def prep_aime25():
    from datasets import load_dataset
    rows = []
    for cfg in ("AIME2025-I", "AIME2025-II"):
        ds = load_dataset("opencompass/AIME2025", cfg, split="test")
        for i, r in enumerate(ds):
            rows.append({"id": f"aime25-{cfg[-2:]}-{i}", "suite": "aime25",
                         "prompt": AIME_T.format(problem=r["question"]),
                         "answer": str(r["answer"]).strip()})
    w("aime25", rows)


# ---------------- GPQA (diamond, open mirror, tolerant field mapping) ----------------
GPQA_Q = ("Question", "question", "Question (Format)", "problem")
GPQA_CORRECT = ("Correct Answer", "correct_answer", "Answer", "answer")
GPQA_WRONG = ("Incorrect Answer 1", "Incorrect Answer 2", "Incorrect Answer 3",
              "incorrect_answer_1", "incorrect_answer_2", "incorrect_answer_3")


def prep_gpqa():
    from datasets import load_dataset, get_dataset_split_names
    import zlib
    mirrors = [os.environ.get("GPQA_DATASET", ""), "ankner/gpqa", "hendrydong/gpqa_diamond_mc"]
    last = ""
    for ds_id in [m for m in mirrors if m]:
        try:
            split = get_dataset_split_names(ds_id, trust_remote_code=True)[0]
            ds = load_dataset(ds_id, None, split=split, streaming=True, trust_remote_code=True)
            cols = set(ds.features.keys())
            qk = next((k for k in GPQA_Q if k in cols), None)
            ck = next((k for k in GPQA_CORRECT if k in cols), None)
            if not (qk and ck):
                last = f"{ds_id}: missing Q/answer col (cols={sorted(cols)[:8]})"; continue
            rows = []
            for r in ds:
                q = str(r.get(qk) or "").strip()
                correct = str(r.get(ck) or "").strip()
                wrong = [str(r[k]).strip() for k in GPQA_WRONG if k in cols and r.get(k)]
                if not q or not correct or len(wrong) < 3:
                    continue
                opts = ([correct] + wrong)[:4]
                g = random.Random(zlib.crc32(q.encode())).sample(opts, len(opts))
                if correct not in g:
                    continue
                gold = chr(ord("A") + g.index(correct))
                rows.append({"id": f"gpqa-{len(rows)}", "suite": "gpqa",
                             "prompt": GPQA_T.format(question=q,
                                     options="\n".join(f"{chr(65+i)}. {o}" for i, o in enumerate(g))),
                             "answer": gold})
            if not rows:
                last = f"{ds_id}: parsed 0 usable questions"; continue
            w("gpqa", rows)
            print(f"  gpqa source: {ds_id} (split={split})")
            return
        except Exception as e:
            last = f"{ds_id}: {str(e)[:140]}"
    print(f"  SKIP gpqa ({last})  -- set GPQA_DATASET to a readable copy")


# ---------------- HumanEval+ (prompt here; TESTS re-fetched by grade via evalplus CLI) ----------------
def prep_humanevalplus():
    from evalplus.data import get_human_eval_plus
    probs = get_human_eval_plus()
    rows = []
    for tid in sorted(probs):
        p = probs[tid]
        rows.append({"id": tid, "suite": "humanevalplus", "entry_point": p["entry_point"],
                     "question": p["prompt"],                 # evalplus prompt stub (def+docstring)
                     "prompt": HE_T.format(prompt=p["prompt"])})
    w("humanevalplus", rows)


# ---------------- LiveCodeBench (official release config; default = release_v6) ----------------
def _lcb_decompress(s):
    import base64, zlib
    if not s:
        return []
    return json.loads(zlib.decompress(base64.b64decode(s.encode())).decode())


def prep_lcb():
    from datasets import load_dataset
    cfg = os.environ.get("LCB_CONFIG", "release_v6")
    filt = bool(os.environ.get("LCB_START") or os.environ.get("LCB_END"))
    start = os.environ.get("LCB_START", "1970-01-01")
    end = os.environ.get("LCB_END", "2999-12-31")
    cap = int(os.environ.get("LCB_MAX", "0"))
    from datasets import get_dataset_split_names
    get_split = get_dataset_split_names("livecodebench/code_generation_lite", cfg, trust_remote_code=True)[0]
    ds = load_dataset("livecodebench/code_generation_lite", cfg, split=get_split,
                      streaming=True, trust_remote_code=True)
    rows = []
    for r in ds:
        if filt:
            cd = (r.get("contest_date") or "")[:10]
            if not (start <= cd <= end):
                continue
        try:
            pub = json.loads(r["public_test_cases"]) if isinstance(r["public_test_cases"], str) else r["public_test_cases"]
        except Exception:
            pub = []
        try:
            prv = _lcb_decompress(r["private_test_cases"])
        except Exception:
            prv = []
        tests = [t for t in (pub + prv) if t.get("input") is not None and t.get("output") is not None]
        if not tests:
            continue
        rows.append({"id": f"lcb-{r['question_id']}", "suite": "lcb",
                     "prompt": LCB_T.format(title=r.get("question_title", ""),
                             content=r["question_content"], starter=r.get("starter_code", "")),
                     "starter_code": r.get("starter_code", ""),
                     "platform": r.get("platform", ""), "difficulty": r.get("difficulty", ""),
                     "tests": tests})
        if cap and len(rows) >= cap:
            break
    w("lcb", rows)


PREP = {"aime24": prep_aime24, "aime25": prep_aime25, "gpqa": prep_gpqa,
        "humanevalplus": prep_humanevalplus, "lcb": prep_lcb}

if __name__ == "__main__":
    sel = sys.argv[1:] or list(PREP)
    print(f"preparing -> {DATA}  suites: {sel}")
    for name in sel:
        try:
            PREP[name]()
        except Exception as e:
            print(f"  FAIL {name}: {e}", file=sys.stderr)
    print("done.")
