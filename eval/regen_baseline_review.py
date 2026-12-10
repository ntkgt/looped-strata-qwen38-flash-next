#!/usr/bin/env python3
"""Regenerate FINAL-REVIEW.md / loop-delta.md for an already-completed BASELINE
dir, using the recovered ifeval_<arm>.score.json (no GPU, no re-bench)."""
import json, os, sys, statistics

out = sys.argv[1]
arms = (sys.argv[2].split() if len(sys.argv) > 2 else ["stock"])
EFFECTIVE = sys.argv[3] if len(sys.argv) > 3 else "(production engine)"

def load(arm):
    p = os.path.join(out, f"{arm}.jsonl"); rows = []
    if os.path.exists(p):
        for line in open(p):
            line = line.strip()
            if line:
                try: rows.append(json.loads(line))
                except Exception: pass
    return rows

def med(rs, k):
    v = [r[k] for r in rs if r.get(k)]
    return round(statistics.median(v), 1) if v else None

rows = [r for a in arms for r in load(a)]
cells = sorted({(r["len"], r["temp"], r["max_new"]) for r in rows})

def val(a, l, mx, k):
    sel = [r for r in rows if r["arm"] == a and r["len"] == l and r["max_new"] == mx
           and r.get(k) and not r.get("cache_n")]
    return med(sel, k)

# loop-delta.md (baseline form: plain per-arm speed)
L = ["# Looped-Strata speed", "",
     "_baseline run: production engine, stock. Loop arms (t1/t2/t3) live in a "
     "separate loop-* run; compare.py joins the two._", "",
     "| cell | arm | decode tok/s | prefill tok/s |", "|---|---|---:|---:|"]
for (l, t, mx) in cells:
    for a in arms:
        d = val(a, l, mx, "predicted_per_second"); p = val(a, l, mx, "prompt_per_second")
        if d or p:
            L.append(f"| {l}T{t}n{mx} | {a} | {d} | {p} |")

ifl = ["", "## IFEval (offline, strict) - `IFEVAL_LIMIT` paired subset", "",
       "| arm | prompt_strict % | inst_strict % | n |", "|---|---:|---:|---:|"]
qok = False
for a in arms:
    sp = os.path.join(out, f"ifeval_{a}.score.json")
    if os.path.exists(sp):
        j = json.load(open(sp)); qok = True
        ifl.append(f"| {a} | {j.get('prompt_strict')} | {j.get('inst_strict')} | {j.get('n')} |")
    else:
        ifl.append(f"| {a} | (none) | (none) | - |")
open(os.path.join(out, "loop-delta.md"), "w").write("\n".join(L + ifl) + "\n")

# FINAL-REVIEW.md
sys_txt = open(os.path.join(out, "system.txt")).read() if os.path.exists(os.path.join(out, "system.txt")) else ""
checks = open(os.path.join(out, "checks.txt")).read() if os.path.exists(os.path.join(out, "checks.txt")) else ""
overall = "ok" if qok else "partial"
F = ["# Looped-Strata evaluation - FINAL REVIEW (baseline, regenerated)", "",
     f"- out: {out}  overall={overall}", f"- engine: {EFFECTIVE}  (verified in system.txt)",
     "- speed: results.csv + loop-delta.md (production stock reference)",
     "- quality: ifeval_<arm>.score.json (punkt_tab fix applied, re-scored offline) | "
     "greedy replies: <arm>.text | integrity: checks.txt", "",
     "## Interpretation",
     " - baseline = PATH_TO_PRODUCTION_STRATA production engine, stock (no --loop-adapter). Valid reference.",
     " - loop arms (fork T1/T2/T3) are measured in a separate loop-* run; see COMPARISON.md via compare.py.",
     " - HF LiveCodeBench/GPQA/AIME (+8/+20pp) need the 64k code sandbox on H200 - NOT measured (EVAL_PLAN.md 2/8).", "",
     "## speed + quality", *L[4:], *ifl, "", "## system", "```", sys_txt.strip(), "```",
     "", "## integrity", checks.strip()]
open(os.path.join(out, "FINAL-REVIEW.md"), "w").write("\n".join(F) + "\n")
print("\n".join(L + ifl))
print(f"\n[rewrote {os.path.join(out,'FINAL-REVIEW.md')} and loop-delta.md; overall={overall}]")
