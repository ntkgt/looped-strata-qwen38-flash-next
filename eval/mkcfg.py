#!/usr/bin/env python3
"""mkcfg.py - build serve config JSONs for the A/B run from the production config.

Loads SRC_CFG, swaps the engine `exe`, keeps max-context at the production value, and
appends the loop adapter / batch flags. Existing flags (e.g. --spec) are rewritten IN
PLACE because the server merge is first-wins on duplicate flags (BACKLOG 7); genuinely
new flags (--batch, --slots, --loop-*) are appended only when absent.

  mkcfg.py --out DIR --tag b_base  [--engine EXE] [--loop 2] [--batch N] [--batch-mtp] [--set FLAG VAL ...]
"""
from __future__ import annotations
import argparse, json, os, sys

SRC_CFG = os.environ.get("SRC_CFG") or (os.environ.get("STR","") + "/strata-iq4_xs-v31-g.json")
ADAPTER = os.environ.get("ADAPTER", "looped-adapter/ckpt_final.safetensors")

def rw(lst, flag, val):
    for i, t in enumerate(lst):
        if t == flag and i + 1 < len(lst):
            lst[i + 1] = str(val); return True
    return False

def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--out", required=True); ap.add_argument("--tag", required=True)
    ap.add_argument("--engine", default="")
    ap.add_argument("--port", type=int, default=int(os.environ.get("PORT", 15199)))
    ap.add_argument("--loop", default="", help="loop passes N to enable loop adapter (empty=loop off)")
    ap.add_argument("--batch", default=""); ap.add_argument("--batch-mtp", action="store_true")
    ap.add_argument("--set", nargs="*", default=[], help="FLAG VALUE [FLAG VALUE ...] rewrite-or-append")
    ap.add_argument("--append", nargs="*", default=[], help="raw extra tokens appended verbatim")
    a = ap.parse_args()
    cfg = json.loads(open(SRC_CFG).read()); cfg.pop("api_key", None)
    if a.engine: cfg["exe"] = a.engine
    cfg["port"] = a.port
    cfg["log"] = f"{a.out}/{a.tag}.engine.log"
    args = list(cfg.get("args") or [])
    uargs = list(cfg.get("user_args") or [])
    both = lambda fl: any(t == fl for t in args + uargs)
    if a.loop:
        if not both("--loop-adapter"): uargs += ["--loop-adapter", ADAPTER]
        if not both("--loop-passes"):  uargs += ["--loop-passes", str(a.loop)]
    if a.batch:
        if not both("--batch"):  uargs += ["--batch", str(a.batch)]
        if not both("--slots"):  uargs += ["--slots", str(a.batch)]
    if a.batch_mtp and not both("--batch-mtp"): uargs += ["--batch-mtp"]
    pairs = a.set
    for i in range(0, len(pairs) - 1, 2):
        fl, val = pairs[i], pairs[i + 1]
        if not rw(args, fl, val): rw(uargs, fl, val)
        elif not both(fl): uargs += [fl, str(val)]
        if not both(fl): uargs += [fl, str(val)]
    if a.append: uargs += list(a.append)
    cfg["args"] = args; cfg["user_args"] = uargs
    os.makedirs(a.out, exist_ok=True)
    path = f"{a.out}/{a.tag}.config.json"
    json.dump(cfg, open(path, "w"), indent=1)
    eff = args + uargs; d = {}
    for i, t in enumerate(eff):
        if t.startswith("--") and i + 1 < len(eff) and not eff[i + 1].startswith("--"): d[t] = eff[i + 1]
    print(f"{path}  exe={cfg['exe']}  maxctx={d.get('--max-context')}  loop={d.get('--loop-passes','-')}  "
          f"batch={d.get('--batch','-')}  slots={d.get('--slots','-')}  spec={d.get('--spec','-')}")

if __name__ == "__main__":
    sys.exit(main())
