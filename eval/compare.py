#!/usr/bin/env python3
"""compare.py - merge the PATH_TO_PRODUCTION_STRATA BASELINE run with the looped-strata run
into one performance + quality comparison (COMPARISON.md).

  python3 compare.py --baseline DIR --loop DIR [--out FILE]
  python3 compare.py --auto          # newest bench/baseline-* and bench/loop-*

It reads <arm>.jsonl (raw dgx_bench rows) + ifeval_<arm>.score.json from each dir,
aligns on the same (len,temp,max_new) cells, and reports decode/prefill tok/s and
IFEval strict scores with deltas:
  - loop T2/T3 vs BASELINE stock  (cross-engine "final" comparison)
  - loop T2/T3 vs loop T1         (pure recurrent-depth cost)
"""
import argparse, csv, glob, json, os, statistics, sys

LOOP_ARMS = ["stock", "t1", "t2", "t3"]
METRICS = [("predicted_per_second", "decode tok/s"), ("prompt_per_second", "prefill tok/s")]


def med(rows, k):
    v = [r[k] for r in rows if r.get(k)]
    return round(statistics.median(v), 1) if v else None


def gv(loop_dict, arm, cell, key):
    """Safe nested lookup: a loop run may omit arms (e.g. run only t1/t2/t3)."""
    a = loop_dict.get(arm, {})
    return a.get(cell, {}).get(key) if cell in a else None


def load_jsonl(d, arm):
    p = os.path.join(d, f"{arm}.jsonl")
    out = []
    if os.path.exists(p):
        for line in open(p):
            line = line.strip()
            if line:
                try:
                    out.append(json.loads(line))
                except Exception:
                    pass
    return out


def by_cell(rows):
    # cell -> {metric_key: median}, ignoring prompt-cache rows
    rows = [r for r in rows if not r.get("cache_n")]
    cells = sorted({(r["len"], r["temp"], r["max_new"]) for r in rows})
    res = {}
    for (l, t, mx) in cells:
        sel = [r for r in rows if r["len"] == l and r["temp"] == t and r["max_new"] == mx]
        res[(l, t, mx)] = {k: med(sel, k) for k, _ in METRICS}
        res[(l, t, mx)]["ttft_s"] = med(sel, "ttft_s")
    return res


def ifeval(d, arm):
    p = os.path.join(d, f"ifeval_{arm}.score.json")
    if os.path.exists(p):
        return json.load(open(p))
    return None


def pct(new, base):
    return f"{(new/base-1)*100:+.1f}%" if (new and base) else "n/a"


def pp(new, base):
    return f"{(new-base):+.2f}pp" if (new is not None and base is not None) else "n/a"


def latest(prefix):
    ds = [d for d in glob.glob(prefix) if os.path.isdir(d)]
    return max(ds, key=os.path.getmtime) if ds else None


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--baseline")
    ap.add_argument("--loop")
    ap.add_argument("--out")
    ap.add_argument("--auto", action="store_true")
    a = ap.parse_args()
    bench = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "bench")
    if a.auto:
        a.baseline = a.baseline or latest(os.path.join(bench, "baseline-*"))
        a.loop = a.loop or latest(os.path.join(bench, "loop-*"))
    if not a.baseline or not a.loop:
        print("need --baseline DIR --loop DIR (or --auto)", file=sys.stderr); sys.exit(2)
    if not os.path.isdir(a.baseline) or not os.path.isdir(a.loop):
        print(f"dir missing: baseline={a.baseline} loop={a.loop}", file=sys.stderr); sys.exit(2)
    out = a.out or os.path.join(a.loop, "COMPARISON.md")

    base = by_cell(load_jsonl(a.baseline, "stock"))
    loop = {arm: by_cell(load_jsonl(a.loop, arm)) for arm in LOOP_ARMS}
    present = [arm for arm in LOOP_ARMS if loop.get(arm)]
    # a within-loop control: T1 if the engine ever allowed it, else the fork 'stock' arm.
    control = "t1" if "t1" in present else ("stock" if "stock" in present else None)
    common = set(base)
    for arm in present:
        common &= set(loop[arm])
    common = sorted(common)

    L = ["# Looped-Strata vs PATH_TO_PRODUCTION_STRATA baseline - COMPARISON", ""]
    L += [f"- baseline: {a.baseline} (production engine, stock)",
          f"- loop    : {a.loop} (fork build; arms present: {', '.join(present) or 'NONE'})",
          f"- control : {control or 'NONE - use baseline stock as the reference'}",
          f"- comparable cells: {', '.join(f'{l}/{t}/{mx}' for (l,t,mx) in common) or 'NONE'}", ""]
    if not common:
        L += ["> No overlapping cells - check that both runs used the same CELLS.", "\n"]
    if not control:
        L += ["> No within-loop control: the fork engine rejects T=1 with an adapter "
              "('--loop-passes must be >= 2'), and this loop run carried no fork 'stock' arm. "
              "All deltas are vs the production BASELINE stock.", ""]

    for key, lab in METRICS:
        if control:
            L += [f"## {lab} (dgx_bench median)", "",
                  f"| cell | baseline | loop {control} | loop T2 | ΔT2 vs base | ΔT2 vs ctl | loop T3 | ΔT3 vs base | ΔT3 vs ctl |",
                  "|---|---:|---:|---:|---:|---:|---:|---:|---:|"]
        else:
            L += [f"## {lab} (dgx_bench median)", "",
                  "| cell | baseline | loop T2 | ΔT2 vs base | loop T3 | ΔT3 vs base |",
                  "|---|---:|---:|---:|---:|---:|"]
        for c in common:
            b = base[c].get(key)
            t2 = gv(loop, "t2", c, key); t3 = gv(loop, "t3", c, key)
            if control:
                ctl = gv(loop, control, c, key)
                L.append(f"| {c[0]}/{c[1]}/{c[2]} | {b} | {ctl} | {t2} | {pct(t2,b)} | {pct(t2,ctl)} "
                         f"| {t3} | {pct(t3,b)} | {pct(t3,ctl)} |")
            else:
                L.append(f"| {c[0]}/{c[1]}/{c[2]} | {b} | {t2} | {pct(t2,b)} | {t3} | {pct(t3,b)} |")
        L.append("")

    # quality: IFEval strict, baseline vs each present loop arm
    bq = ifeval(a.baseline, "stock")
    L += ["## Quality (offline IFEval, strict %)", "",
          "| arm | prompt_strict | inst_strict | Δprompt vs baseline |", "|---|---:|---:|---:|"]
    L.append(f"| baseline stock | {bq and bq.get('prompt_strict')} | {bq and bq.get('inst_strict')} | - |")
    for arm in present:
        q = ifeval(a.loop, arm)
        L.append(f"| loop {arm} | {q and q.get('prompt_strict')} | {q and q.get('inst_strict')} "
                 f"| {pp(q and q.get('prompt_strict'), bq and bq.get('prompt_strict'))} |")
    L.append("")

    # one-line headline on the longest decode cell
    if common:
        hd = max(common, key=lambda c: c[2])
        for key, lab in METRICS:
            b = base[hd].get(key); t2 = gv(loop, "t2", hd, key); t3 = gv(loop, "t3", hd, key)
            L.append(f"- **{lab} @ cell {hd[0]}/{hd[1]}/{hd[2]}**: baseline={b}  "
                     f"T2={t2} ({pct(t2,b)} vs baseline)  T3={t3} ({pct(t3,b)} vs baseline)")
    L += ["", "_Speed is single-active-GPU peer expert tier (V100, no --layer-split). "
          "IFEval measures instruction-following, not the HF 64k code-reasoning suites "
          "(LiveCodeBench/AIME/GPQA) - see EVAL_PLAN.md._", ""]

    txt = "\n".join(L)
    with open(out, "w") as f:
        f.write(txt)
    print(txt)
    print(f"\n[saved {out}]")


if __name__ == "__main__":
    main()
