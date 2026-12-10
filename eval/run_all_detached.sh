#!/usr/bin/env bash
# run_all_detached.sh - launch the FULL study (baseline -> loop -> compare ->
# single final shutdown) fully DETACHED, so it keeps going (and powers off the
# PC) even after OpenCode loses the :15100 backend during the run.
#
#   I_KNOW=1 ./eval/run_all_detached.sh
#   passes through: CELLS ROUNDS IFEVAL_LIMIT PORT POWER_OFF ...
#
# Guarded: refuses without I_KNOW=1 (takes the live model offline + powers off).
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SUITE="$HERE/run_all.sh"

if [ "${I_KNOW:-0}" != "1" ]; then
  echo "NOT launching. Runs baseline (REUSED if a valid one exists) THEN loop (t1/t2/t3) THEN compare, then a SINGLE shutdown."
  echo "OpenCode goes offline for the whole window (~1.5h with baseline reuse, ~2-3h fresh) - by design."
  echo "Re-run with:  I_KNOW=1 $0"
  echo "(tunables: CELLS ROUNDS IFEVAL_LIMIT PORT POWER_OFF SKIP_BASELINE=0 LOOP_ARMS='stock t2 t3')"
  exit 0
fi
[ -x "$SUITE" ] || { echo "missing $SUITE"; exit 2; }

TS="$(date +%Y-%m-%d-%H%M)"
RUNLOG="$HERE/run-all-$TS.log"
PIDF="$HERE/run_all.pid"
cd "$HERE"
setsid nohup /bin/sh "$SUITE" >"$RUNLOG" 2>&1 < /dev/null &
echo $! > "$PIDF"; disown 2>/dev/null || true

echo "launched detached full study: run_all.sh  pid=$(cat "$PIDF")"
echo "live log : $RUNLOG"
echo "output   : $HERE/../bench/loop-*/COMPARISON.md  (baseline-* also under bench/)"
echo "the study powers off ONCE at the very end (abort: sudo shutdown -c)."
