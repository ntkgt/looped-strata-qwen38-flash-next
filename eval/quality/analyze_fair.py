#!/usr/bin/env python3
"""analyze_fair.py - truncation-aware re-read of a completed run (read-only, stdlib).

Two things a plain QUALITY.md hides:
  (A) truncation: what fraction of responses hit finish_reason=="length" (cut off by
      max_tokens before writing the final answer). The accuracy/pass@1 grader then
      extracts from a partial answer -> the truncated arm is under-scored.
  (B) for the ACCURACY suites (gpqa, aime24, aime25) we can recompute accuracy from
      the stored responses without re-running anything, so we ALSO report a FAIR
      comparison restricted to the subset where BOTH the baseline and the loop arm
      finished with finish_reason=="stop" (i.e. both actually wrote an answer).

lcb / humanevalplus need code execution / evalplus to grade, so they are only shown
with their truncation % (their reported pass@1 stays as-is).

Writes $QOUT/FAIR.md.

  analyze_fair.py [--out DIR] [--data DIR] [--baseline baseline]
"""
import os, sys, json, glob, argparse, re

ARM_ORDER = ["baseline", "stock", "t1", "t2", "t3"]


def load_jsonl(p):
    return [json.loads(l) for l in open(p)] if os.path.exists(p) else []


def eint(t):
    m = re.findall(r"\\boxed\{([^}]*)\}", t or "")
    if m:
        s = m[-1].strip().replace(" ", "").replace("$", "")
        if re.fullmatch(r"-?\d+", s):
            return s.lstrip("0") or "0"
    n = re.findall(r"\b(\d{1,3})\b", t or "")
    return n[-1] if n else None


def eletter(t):
    m = re.findall(r"ANSWER:\s*\(?([A-D])\)?", t or "", re.IGNORECASE)
    if m:
        return m[-1].upper()
    m = re.findall(r"\b([A-D])\b", t or "")
    return m[-1] if m else None


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--out", default=os.environ.get("QOUT", os.path.join(os.path.dirname(os.path.abspath(__file__)), "out")))
    ap.add_argument("--data", default=os.environ.get("QDATA", os.path.join(os.path.dirname(os.path.abspath(__file__)), "data")))
    ap.add_argument("--baseline", default="baseline")
    a = ap.parse_args()

    suites = ["aime24", "aime25", "gpqa", "humanevalplus", "lcb"]
    acc_suites = {"gpqa": eletter, "aime24": eint, "aime25": eint}

    arms_seen = set()
    for f in glob.glob(os.path.join(a.out, "*__*.jsonl")):
        arms_seen.add(os.path.basename(f).split("__", 1)[1][:-6])
    arms = [x for x in ARM_ORDER if x in arms_seen] + sorted(x for x in arms_seen if x not in ARM_ORDER)
    if a.baseline not in arms:
        arms = [a.baseline] + arms

    # responses[ suite ][ arm ] = { id -> (response, finish_reason, error) }
    resp = {}
    for s in suites:
        resp[s] = {}
        for arm in arms:
            d = {}
            for r in load_jsonl(os.path.join(a.out, f"{s}__{arm}.jsonl")):
                d[r["id"]] = (r.get("response", ""), r.get("finish_reason"), r.get("error", ""))
            resp[s][arm] = d

    def trunc(s, arm):
        d = resp[s][arm]
        if not d:
            return None, 0, 0
        ln = sum(1 for _, fr, _ in d.values() if fr == "length")
        return round(100.0 * ln / len(d), 1), ln, len(d)

    # gold
    def golds(s):
        return {g["id"]: g.get("answer") for g in load_jsonl(os.path.join(a.data, f"{s}.jsonl"))}

    L = ["# Truncation-aware analysis (auto)", "",
         "- `finish=length` means the response hit `max_tokens` BEFORE writing its final answer;",
         "  the plain grader then extracts from a partial answer, under-scoring that arm.",
         "- FAIR = accuracy on the subset where BOTH the baseline and the loop arm finished with `stop`.", ""]

    # (A) truncation table
    L += ["## Truncation rate (finish_reason=length)", "", "| suite | " + " | ".join(arms) + " |", "|---|" + "---:|" * len(arms)]
    for s in suites:
        cells = []
        for arm in arms:
            pct, ln, n = trunc(s, arm)
            cells.append(f"{pct}% ({ln}/{n})" if pct is not None else "-")
        L.append(f"| {s} | " + " | ".join(cells) + " |")
    L.append("")

    # (B) accuracy suites FULL vs FAIR (recomputed from stored responses)
    L += ["## Accuracy suites - full (as graded) vs fair (both wrote an answer)", "",
          "| suite | pair | stop∩stop n | base full | loop full | base fair | loop fair | Δfair |",
          "|---|---|---:|---:|---:|---:|---:|---:|"]
    for s in acc_suites:
        ex = acc_suites[s]
        g = golds(s)
        base = resp[s].get(a.baseline, {})

        def acc_on(ids, arm):
            d = resp[s][arm]
            ok = 0
            for i in ids:
                r = d.get(i)
                if not r or r[2]:
                    continue
                got = ex(r[0])
                want = str(g.get(i, "")).strip().upper() if s == "gpqa" else eint(str(g.get(i, "")))
                if got is not None and want and got == want:
                    ok += 1
            return ok
        allids = list(g)
        bf_full = acc_on(allids, a.baseline)
        for arm in arms:
            if arm == a.baseline:
                continue
            lf_full = acc_on(allids, arm)
            stop_ids = [i for i in allids
                        if base.get(i) and base[i][1] == "stop"
                        and resp[s][arm].get(i) and resp[s][arm][i][1] == "stop"]
            if stop_ids:
                bf = acc_on(stop_ids, a.baseline); lf = acc_on(stop_ids, arm); n = len(stop_ids)
                d = 100.0 * (lf - bf) / n
                L.append(f"| {s} | {a.baseline} vs {arm} | {n} | {100.0*bf_full/len(allids):.1f} | "
                         f"{100.0*lf_full/len(allids):.1f} | {100.0*bf/n:.1f} | {100.0*lf/n:.1f} | {d:+.1f} |")
            else:
                L.append(f"| {s} | {a.baseline} vs {arm} | 0 | {100.0*bf_full/len(allids):.1f} | "
                         f"{100.0*lf_full/len(allids):.1f} | - | - | - |")
    L += ["", "_The 'full' columns reproduce the headline QUALITY.md (still affected by truncation);"
          " 'fair' removes it. If fair ≈ parity, the headline gain was a truncation artifact._", ""]

    # (C) code suites: score kept from score json, truncation shown, no fair recompute
    L += ["## Code suites (lcb / humanevalplus) - reported pass@1 + truncation only", "",
          "| suite | " + " | ".join(arms) + " |", "|---|" + "---:|" * len(arms)]
    for s in ("humanevalplus", "lcb"):
        cells = []
        for arm in arms:
            sc = os.path.join(a.out, f"score_{s}__{arm}.json")
            v = json.load(open(sc)).get("value") if os.path.exists(sc) else None
            pct, _, _ = trunc(s, arm)
            cells.append(f"{v}  (trunc {pct}%)" if v is not None else "-")
        L.append(f"| {s} | " + " | ".join(cells) + " |")
    L += ["", "_LCB/HumanEval+ pass@1 needs the sandbox/evalplus to recompute, so these are not",
          "fair-restated here; use their truncation % to judge how much the headline is suspect._", ""]

    txt = "\n".join(L)
    out = os.path.join(a.out, "FAIR.md")
    open(out, "w").write(txt)
    print(txt); print(f"[saved {out}]")


if __name__ == "__main__":
    main()
