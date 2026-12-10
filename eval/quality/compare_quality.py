#!/usr/bin/env python3
"""compare_quality.py - merge score_<suite>__<arm>.json into QUALITY.md.

  compare_quality.py [--out DIR] [--baseline baseline] [--out-file FILE]

Rows = suites, columns = arms (accuracy / pass@1 %), with Δpp vs the baseline
arm for every loop arm. Missing scores show as '-'.
"""
import os, sys, json, glob, argparse

HERE = os.path.dirname(os.path.abspath(__file__))
ARM_ORDER = ["baseline", "stock", "t1", "t2", "t3"]


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--out", default=os.path.join(HERE, "out"))
    ap.add_argument("--baseline", default="baseline")
    ap.add_argument("--out-file", default="")
    a = ap.parse_args()

    suites = ["aime24", "aime25", "gpqa", "humanevalplus", "lcb"]
    scores, arms_seen = {}, set()
    for f in glob.glob(os.path.join(a.out, "score_*__*.json")):
        try:
            d = json.load(open(f))
        except Exception:
            continue
        suites_row = d["suite"]; arm = d["arm"]
        scores.setdefault(suites_row, {})[arm] = d
        arms_seen.add(arm)

    arms = [x for x in ARM_ORDER if x in arms_seen] + sorted(x for x in arms_seen if x not in ARM_ORDER)
    out_file = a.out_file or os.path.join(a.out, "QUALITY.md")

    L = ["# Looped-Strata - HF quality suites (COMPARISON)", "",
         f"- baseline arm: `{a.baseline}` (production engine, stock)",
         f"- arms present: {', '.join(arms) or 'NONE'}",
         "- metric: AIME/GPQA = accuracy %, HumanEval+/LCB = pass@1 %",
         "- deltas are vs baseline (pp). GPQA uses an open mirror (see README.md).", ""]
    header = "| suite | " + " | ".join(arms) + " |"
    sep = "|---|" + "---:|" * len(arms)
    L += ["## Scores", "", header, sep]
    for s in suites:
        row = scores.get(s, {})
        if not row:
            continue
        base = (row.get(a.baseline) or {}).get("value")
        cells = []
        for arm in arms:
            v = (row.get(arm) or {}).get("value")
            if v is None:
                cells.append("-")
            elif arm == a.baseline or base is None or arm.startswith(a.baseline):
                cells.append(f"{v}")
            else:
                cells.append(f"{v} ({v-base:+.2f})")
        n = next((row[x].get("n") for x in arms if x in row), "")
        L.append(f"| {s} (n={n}) | " + " | ".join(cells) + " |")
    L.append("")

    # HumanEval+ detail: EvalPlus reports base-test and plus-test pass@1 separately.
    he = scores.get("humanevalplus", {})
    if any((he.get(x) or {}).get("base_pass@1") is not None for x in arms):
        L += ["## HumanEval+  (EvalPlus base vs plus tests)", "", header, sep]
        for rowlbl, key in (("base pass@1", "base_pass@1"), ("plus pass@1 (reported)", "value")):
            cells = []
            for arm in arms:
                v = (he.get(arm) or {}).get(key)
                cells.append("-" if v is None else f"{v}")
            L.append(f"| {rowlbl} | " + " | ".join(cells) + " |")
        L.append("")

    # one-line summary of the average looped delta on suites present for both
    loop_arms = [x for x in arms if x != a.baseline]
    if loop_arms:
        L.append("## Loop cost vs baseline (avg pp across measured suites)")
        for arm in loop_arms:
            deltas = []
            for s in suites:
                row = scores.get(s, {})
                b = (row.get(a.baseline) or {}).get("value"); v = (row.get(arm) or {}).get("value")
                if b is not None and v is not None:
                    deltas.append(v - b)
            if deltas:
                L.append(f"- **{arm}**: {sum(deltas)/len(deltas):+.2f}pp avg across {len(deltas)} suites")
        L.append("")

    # ---- token & latency accounting (read raw response files; dedupe by id+sample) ----
    def scan(suit, rm):
        p = os.path.join(a.out, f"{suit}__{rm}.jsonl")
        best = {}
        if os.path.exists(p):
            for ln in open(p):
                try:
                    rec = json.loads(ln)
                except Exception:
                    continue
                k = (rec.get("id"), rec.get("sample", 0))
                if rec.get("error"):
                    best.setdefault(k, rec)          # keep error only if no success
                else:
                    best[k] = rec                     # success wins / overrides
        pt = ct = tt = 0; lat = 0.0; cnt = 0
        for rec in best.values():
            if rec.get("error"):
                continue
            pt += rec.get("prompt_tokens") or 0
            ct += rec.get("completion_tokens") or 0
            tt += rec.get("total_tokens") or 0
            lat += rec.get("latency_s") or 0.0
            cnt += 1
        return {"pt": pt, "ct": ct, "tt": tt, "lat": lat, "cnt": cnt}

    toks = {s: {rm: scan(s, rm) for rm in arms} for s in suites}
    agg = {}
    for rm in arms:
        pt = sum(toks[s][rm]["pt"] for s in suites); ct = sum(toks[s][rm]["ct"] for s in suites)
        tt = sum(toks[s][rm]["tt"] for s in suites); lat = sum(toks[s][rm]["lat"] for s in suites)
        cnt = sum(toks[s][rm]["cnt"] for s in suites)
        agg[rm] = {"pt": pt, "ct": ct, "tt": tt, "lat": lat, "cnt": cnt,
                   "tok_s": (ct / lat if lat > 0 else None)}
    bb = agg.get(a.baseline, {})
    if any(agg[rm]["tt"] > 0 for rm in arms):
        L += ["## Tokens & time (summed across all suites)", "",
              "| arm | total tok | prompt tok | completion tok | decode tok/s | gen wall (s) | reqs |",
              "|---|---:|---:|---:|---:|---:|---:|"]
        for rm in arms:
            v = agg[rm]
            ds = f"{v['tok_s']:.1f}" if v["tok_s"] else "-"
            ttok = f"{v['tt']}"
            if rm != a.baseline and bb:
                if bb.get("tt"):
                    ttok += f" ({100*(v['tt']-bb['tt'])/bb['tt']:+.1f}%)"
                if bb.get("tok_s") and v["tok_s"]:
                    ds += f" ({100*(v['tok_s']-bb['tok_s'])/bb['tok_s']:+.1f}%)"
            L.append(f"| {rm} | {ttok} | {v['pt']} | {v['ct']} | {ds} | {v['lat']:.0f} | {v['cnt']} |")
        L += ["", "_decode tok/s = completion_tokens / sum(per-request wall). Loop arms trade tok/s for "
              "depth - watch the total-tok column: looping only pays off if total tokens drop._", "",
              "### total tokens per suite", "",
              "| suite | " + " | ".join(arms) + " |", "|---|" + "---:|" * len(arms)]
        for s in suites:
            if not any(toks[s][rm]["tt"] for rm in arms):
                continue
            bs = toks[s].get(a.baseline, {}).get("tt", 0); cells = []
            for rm in arms:
                val = toks[s][rm]["tt"]
                cells.append(f"{val} ({100*(val-bs)/bs:+.0f}%)" if (rm != a.baseline and bs) else f"{val}")
            L.append(f"| {s} | " + " | ".join(cells) + " |")
        L.append("")

    # ---- auto analysis ----
    if loop_arms and any(scores.get(s) for s in suites):
        bt = agg.get(a.baseline, {}).get("tt", 0)
        btok_s = agg.get(a.baseline, {}).get("tok_s")
        blat = agg.get(a.baseline, {}).get("lat", 0)
        L += ["## Analysis (auto)", ""]
        for arm in loop_arms:
            ds = []
            for s in suites:
                row = scores.get(s, {})
                b = (row.get(a.baseline) or {}).get("value"); v = (row.get(arm) or {}).get("value")
                if b is not None and v is not None:
                    ds.append(v - b)
            av = agg[arm]; bits = []
            if ds:
                avg = sum(ds) / len(ds); lo = min(ds); hi = max(ds)
                verdict = "quality-neutral" if abs(avg) < 0.5 else ("quality IMPROVED" if avg > 0 else "quality LOST")
                bits.append(f"quality {verdict} ({avg:+.2f}pp avg, {lo:+.2f}..{hi:+.2f} over {len(ds)} suites)")
            if bt and av["tt"]:
                tp = 100 * (av["tt"] - bt) / bt
                tv = "fewer tokens" if tp < -1 else ("more tokens" if tp > 1 else "same tokens")
                bits.append(f"total tokens {tp:+.1f}% vs baseline ({tv})")
            if btok_s and av["tok_s"]:
                bits.append(f"decode {100*(av['tok_s']-btok_s)/btok_s:+.1f}% tok/s")
            if av["lat"]:
                extra = f" (+{av['lat']-blat:.0f}s vs baseline)" if blat else ""
                bits.append(f"generation wall {av['lat']/60:.0f} min{extra}")
            L.append(f"- **{arm}**: " + "; ".join(bits))
        # recommendation: the loop arm closest to baseline quality, broken by fewer tokens
        def qavg(arm):
            vals = [((scores.get(s, {}).get(a.baseline) or {}).get("value"), (scores.get(s, {}).get(arm) or {}).get("value")) for s in suites]
            vals = [v - b for b, v in vals if b is not None and v is not None]
            return sum(vals) / len(vals) if vals else None
        scored = [(qavg(arm), agg[arm]["tt"], arm) for arm in loop_arms if qavg(arm) is not None]
        if scored:
            near = min(scored, key=lambda x: abs(x[0]))
            L.append("")
            L.append(f"**Bottom line:** `{near[2]}` is the closest to baseline quality ({near[0]:+.2f}pp). "
                     "A loop arm is a win only if it is ~quality-neutral AND uses fewer total tokens "
                     "(then it cuts cost despite lower tok/s); otherwise looping is not paying off here.")
            L.append("")

    L += ["_AIME24/25 are only 30/30 problems - high variance; treat small deltas as noise. "
          "HumanEval+ graded with EvalPlus 'plus' tests; LCB graded by stdout match on public+private "
          "cases in a rlimit sandbox (function-format problems run via their starter's stdin driver). "
          "These are NOT byte-identical to the HF blog harness - same-direction sanity check._", ""]

    txt = "\n".join(L)
    open(out_file, "w").write(txt)
    print(txt); print(f"[saved {out_file}]")


if __name__ == "__main__":
    main()
