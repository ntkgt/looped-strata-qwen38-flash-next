#!/usr/bin/env python3
"""analyze_ab.py OUT - turn the A/B run artifacts into ANALYSIS.md (written into OUT)."""
from __future__ import annotations
import glob, json, os, re, sys, datetime

OUT = sys.argv[1]
def read(p):
    try: return open(p, encoding="utf-8", errors="replace").read()
    except Exception: return None
def jsonl(p):
    r=[]
    if os.path.exists(p):
        for l in open(p, encoding="utf-8", errors="replace"):
            l=l.strip()
            if l:
                try: r.append(json.loads(l))
                except: pass
    return r
def md_table(headers, rows):
    L=["| "+" | ".join(headers)+" |", "|"+"|".join(["---"]*len(headers))+"|"]
    for r in rows: L.append("| "+" | ".join(str(x) for x in r)+" |")
    return "\n".join(L)

L=[f"# Strata A/B loop-performance analysis", "#",
   f"- generated {datetime.datetime.now():%Y-%m-%d %H:%M}  out `{OUT}`",
   "- A = build upstream loop add-on (v0.2.28) vs current loop engine (0.1.70).",
   "- B = concurrent aggregate throughput of looped T=2 with --batch/--slots.",
   "- single stream, box noise band +/-5-9%: read <±10% as noise.", ""]

# ---------- VERSIONS / hardware ----------
v=read(f"{OUT}/VERSIONS.txt")
if v: L+=["## Environment","```",v.strip(),"```",""]

# ---------- PHASE B ----------
L+=["## B - concurrent throughput (looped T=2, aggregate tok/s)"]
btags=sorted(set(
    [os.path.basename(p)[: -len(".concurrent.jsonl")] for p in glob.glob(f"{OUT}/b_*.concurrent.jsonl")]
    + [os.path.basename(p)[: -len(".config.json")] for p in glob.glob(f"{OUT}/b_*.config.json")]
))
invalid_btags=[]
valid_btags=[]
for t in btags:
    rs=jsonl(f"{OUT}/{t}.concurrent.jsonl")
    if any("AttributeError: 'list' object has no attribute 'get'" in " ".join(r.get("err_samples") or []) for r in rs):
        invalid_btags.append(t)
    else:
        valid_btags.append(t)
if invalid_btags:
    L.append("- excluded invalid harness data: " + ", ".join(f"`{t}`" for t in invalid_btags)
             + " (client bug before HTTP dispatch; corrected rerun is tagged `b_base_fixed`).")
if valid_btags:
    rows=[]
    for t in valid_btags:
        for r in jsonl(f"{OUT}/{t}.concurrent.jsonl"):
            rows.append([t, r.get("C"), f"{r.get('ok')}/{r.get('sent')}", r.get("agg_out_tok_per_s"),
                         r.get("per_req_tok_per_s"), r.get("ttft_p95"), r.get("lat_p95"),
                         r.get("errors"), r.get("out_tokens")])
    L+=[md_table(["variant","C","ok/sent","agg tok/s","per-req tok/s","ttft p95","lat p95","err","out tok"], rows)]
    # verdict per variant
    L.append("")
    for t in valid_btags:
        rs=jsonl(f"{OUT}/{t}.concurrent.jsonl")
        if not rs:
            slog=read(f"{OUT}/{t}.engine.log") or read(f"{OUT}/{t}.server.log") or ""
            if "--loop-adapter does not support --batch > 0 yet" in slog:
                L.append(f"- **{t}**: engine rejected it: `--loop-adapter does not support --batch > 0 yet`.")
            else:
                L.append(f"- **{t}**: no data (server likely failed to load / OOM).")
            continue
        byC={r["C"]:r for r in rs}
        okany=any(r.get("ok") for r in rs)
        a1=byC.get(1,{}).get("agg_out_tok_per_s"); aM=max((r.get("agg_out_tok_per_s") or 0) for r in rs)
        if not okany:
            L.append(f"- **{t}**: all requests failed at every C -> engine could not serve at these flags (OOM/unsupported).")
        else:
            gain=(aM/a1-1)*100 if a1 else None
            L.append(f"- **{t}**: aggregate {a1}->{aM} tok/s (C sweep {sorted(byC)}), peak {'+%.0f%%'%gain if gain is not None else 'n/a'} vs C=1; "
                     f"errors={sum(r.get('errors',0) for r in rs)}.")
else:
    L+=["- no B data."]
L.append("")

# ---------- PHASE A build/compat ----------
L+=["## A - upstream v0.2.28 loop build & compatibility"]
prep=read(f"{OUT}/A_PREP.md"); flags=read(f"{OUT}/A_FLAGS.txt"); build=read(f"{OUT}/A_BUILD.log")
st=read(f"{OUT}/A_BUILD_STATUS") or "(no status file)"
L+=[f"- build status: `{st.strip()}`"]
if prep: L+=["",prep.strip()]
if flags: L+=["",f"engine loop/batch flags:\n```\n{flags.strip()}\n```"]
if build:
    tail="\n".join(build.strip().splitlines()[-15:])
    L+=["",f"build log (tail):\n```\n{tail}\n```"]
L.append("")

# ---------- PHASE A perf (current 0.1.70 loop vs 0.2.28 loop) ----------
L+=["## A - loop T=2 single-stream perf (current 0.1.70 vs upstream 0.2.28)"]
ref=read(f"{OUT}/ref_0170.summary.md"); a=read(f"{OUT}/a_0228.summary.md")
if ref: L+=["### current 0.1.70 (reference)","",ref.strip()]
if a: L+=["","### upstream 0.2.28","",a.strip()]
# quick delta if both have decode medians on the long-gen cell
def decode_of(md):
    d={}
    if not md: return d
    for line in md.splitlines():
        m=re.match(r"\|\s*(\d+)\s*T=[\d.]+\s*n=(\d+)\s*\|\s*\d+\s*\|\s*([\d.-]+)\s*\|\s*([\d.-]+)\s*\|",line)
        if m: d[(int(m.group(1)),int(m.group(2)))]=float(m.group(4))
    return d
dr,da=decode_of(ref),decode_of(a)
if dr and da:
    rows=[]
    for k in sorted(set(dr)&set(da)):
        rows.append([f"{k[0]}n{k[1]}", dr[k], da[k], f"{(da[k]/dr[k]-1)*100:+.1f}%"])
    L+=["","decoded decode tok/s (Δ = 0.2.28 vs 0.1.70):","",
        md_table(["cell","0.1.70","0.2.28","Δ"],rows)]
else:
    L+=["","- could not compute decode delta (one or both arms did not run)."]
L.append("")

# ---------- loop engaged? ----------
eng=0.0
for t in ("a_0228","ref_0170"):
    log=read(f"{OUT}/{t}.engine.log") or read(f"{OUT}/{t}.server.log") or ""
    hit=re.findall(r"(?i)loop[^\n]{0,60}(?:adapter|pass|recurren|inkling)",log)[:3]
    L.append(f"- {t}: loop-engaged evidence: {'yes -> '+hit[0].strip() if hit else 'none found in log'}")
L.append("")

# ---------- RECOMMENDATION ----------
L+=["## Recommendation (production 'A + T=2'?)"]
build_ok = os.path.exists(f"{OUT}/a_0228.summary.md")
b_has_gain=False
for _t in valid_btags:
    _rs=jsonl(f"{OUT}/{_t}.concurrent.jsonl")
    _c1=[r.get("agg_out_tok_per_s") for r in _rs if r.get("C")==1 and r.get("agg_out_tok_per_s")]
    _pk=[r.get("agg_out_tok_per_s") for r in _rs if r.get("agg_out_tok_per_s")]
    if _c1 and _pk and max(_pk) > 1.10*_c1[0]:
        b_has_gain=True; break
L+=["- **B (concurrency under looped T=2):** "
    +("some variant raised aggregate throughput >10% vs C=1 - batch is worth pursuing; see table."
       if b_has_gain else "no >10% aggregate gain from --batch, or batch failed to load - looped T=2 does NOT scale by concurrency on this box (expected: compute-bound + no VRAM headroom).")]
if build_ok:
    dmin=None
    if dr and da:
        dd=[(da[k]/dr[k]-1)*100 for k in set(dr)&set(da)]
        dmin=max(dd) if dd else None
    L+=[f"- **A (upstream loop):** built and served. decode vs current loop: {'best cell %+.1f%%'%dmin if dmin is not None else 'no clean delta'} "
        "(the -33% structural loop cost is only recoverable if upstream's thinking-limited / per-request looping is wired - check A_FLAGS for a per-request loop control)."]
else:
    L+=["- **A (upstream loop):** did NOT produce a usable arm (build or load failed - see logs). Cannot recommend A yet; resolve build/protocol first."]
L+=["- **Bottom line:** see the decode deltas + B verdict above; adopt 'A + T=2' only if A's decode is within ~10% of 0.1.70 (parity) AND you accept the token-count savings, or if A_FLAGS exposes thinking-limited looping that recovers the penalty."]
L.append("")
L.append("_logs: b_*.concurrent.jsonl (B), a_0228./ref_0170. summary+engine.log (A), A_BUILD.log (build). reboot to inspect._")

open(f"{OUT}/ANALYSIS.md","w").write("\n".join(L)+"\n")
print("WROTE", f"{OUT}/ANALYSIS.md")
print("\n".join(L))
