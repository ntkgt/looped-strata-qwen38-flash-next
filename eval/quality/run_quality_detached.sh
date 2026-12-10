#!/usr/bin/env bash
# run_quality_detached.sh - launch the HF-quality study fully detached so it
# keeps running (and powers off) even after OpenCode loses the :15100 backend.
#   I_KNOW=1 ./eval/quality/run_quality_detached.sh
#   passes through: SUITES ARMS LIMIT N PORT POWER_OFF GPQA_DATASET LCB_START LCB_END ...
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SUITE="$HERE/run_quality.sh"
if [ "${I_KNOW:-0}" != "1" ]; then
  echo "NOT launching. Stops the live :15100 Strata, runs AIME/GPQA/HumanEval+/LCB for"
  echo "baseline + fork t2/t3 (generation ~1-3h depending on SUITES/LIMIT), grades in a"
  echo "docker sandbox, then shuts down once (default). OpenCode loses its backend mid-run."
  echo "Re-run:   I_KNOW=1 $0                 (add POWER_OFF=0 to keep the box up)"
  echo "Quick run: I_KNOW=1 SUITES='aime24 gpqa' LIMIT=20 POWER_OFF=0 $0"
  echo "tunables: SUITES ARMS LIMIT N AIME_MAXTOK LCB_START LCB_END GPQA_DATASET PORT"
  exit 0
fi
[ -f "$SUITE" ] || { echo "missing $SUITE"; exit 2; }
TS="$(date +%Y-%m-%d-%H%M)"; RUNLOG="$HERE/quality-$TS.log"; PIDF="$HERE/quality.pid"
cd "$HERE"
setsid nohup bash "$SUITE" >"$RUNLOG" 2>&1 < /dev/null &
echo $! > "$PIDF"; disown 2>/dev/null || true
echo "launched detached quality study: pid=$(cat "$PIDF")"
echo "live log : $RUNLOG"
echo "output   : $HERE/out/QUALITY.md   (+ out/score_*.json, out/<suite>__<arm>.jsonl)"
