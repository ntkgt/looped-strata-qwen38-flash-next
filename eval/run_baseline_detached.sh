#!/usr/bin/env bash
# Detached launcher for the PATH_TO_PRODUCTION_STRATA baseline eval (survives OpenCode stopping).
# Runs eval_baseline.sh via setsid nohup, then sudo shutdown -P now when done.
#
#   I_KNOW=1 ./eval/run_baseline_detached.sh
# passes through: CELLS ROUNDS IFEVAL_LIMIT PORT POWER_OFF OUT ...
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SUITE="$HERE/eval_baseline.sh"

if [ "${I_KNOW:-0}" != "1" ]; then
  echo "NOT launching. Baseline stops the live :15100 Strata and powers the PC off at the end."
  echo "Re-run with:  I_KNOW=1 $0"
  echo "(tunables: CELLS ROUNDS IFEVAL_LIMIT PORT POWER_OFF OUT)"
  exit 0
fi
[ -x "$SUITE" ] || { echo "missing $SUITE"; exit 2; }

TS="$(date +%Y-%m-%d-%H%M)"
RUNLOG="$HERE/baseline-launch-$TS.log"
PIDF="$HERE/baseline.pid"
cd "$HERE"
setsid nohup /bin/sh "$SUITE" >"$RUNLOG" 2>&1 < /dev/null &
echo $! > "$PIDF"; disown 2>/dev/null || true

echo "launched detached baseline: eval_baseline.sh  pid=$(cat "$PIDF")"
echo "live log : $RUNLOG"
echo "output   : $HERE/../bench/baseline-*/FINAL-REVIEW.md (after reboot)"
echo "then run:  python3 $HERE/compare.py --auto   to merge with the loop run."
