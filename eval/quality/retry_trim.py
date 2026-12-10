#!/usr/bin/env python3
"""retry_trim.py - Option-1 helper: remove finish_reason=="length" records so the
resume-based gen.py regenerates ONLY those ids (at the raised caps set by run_quality
RETRY mode). run_quality.sh backs up out/ -> out_full/ first, so this edits in place.

  retry_trim.py <suite> [<suite> ...]      (operates on every arm's file per suite)

Stdlib only. Reads/writes $QOUT/<suite>__<arm>.jsonl
"""
import os, sys, glob, json

QOUT = os.environ.get("QOUT", os.path.join(os.path.dirname(os.path.abspath(__file__)), "out"))
suites = sys.argv[1:]
if not suites:
    print("usage: retry_trim.py <suite> [...]", file=sys.stderr); sys.exit(2)

grand = 0
for su in suites:
    files = sorted(glob.glob(os.path.join(QOUT, f"{su}__*.jsonl")))
    if not files:
        print(f"  (no files for {su})"); continue
    for f in files:
        kept, removed = [], 0
        with open(f) as fh:
            for line in fh:
                s = line.strip()
                if not s:
                    continue
                try:
                    r = json.loads(s)
                except Exception:
                    kept.append(s + "\n"); continue          # keep anything unparsable
                if r.get("finish_reason") == "length":
                    removed += 1
                else:
                    kept.append(s + "\n")
        with open(f, "w") as fh:
            fh.writelines(kept)
        grand += removed
        print(f"  trim {os.path.basename(f):28s} removed={removed:<5} kept={len(kept)}")
print(f"retry_trim: dropped {grand} truncated records total -> gen.py will regenerate just those")
