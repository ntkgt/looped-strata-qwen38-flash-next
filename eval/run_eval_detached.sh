#!/usr/bin/env bash
# =============================================================================
# run_eval_detached.sh - launch eval_suite.sh FULLY DETACHED so it keeps
# running (and shuts the PC off) even after OpenCode loses the :15100 backend.
#
# The eval stops strata.service, so THIS OpenCode session will stop responding
# the moment the suite brings down :15100. That is expected: the detached job
# is independent of this shell and completes + `sudo shutdown -P now` on its own.
#
#   I_KNOW=1 ./eval/run_eval_detached.sh
#   passes through: CELLS ROUNDS IFEVAL_LIMIT PORT POWER_OFF OUT ...
#
# Guarded: refuses without I_KNOW=1 (it will take the live model offline).
# =============================================================================
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SUITE="$HERE/eval_suite.sh"

if [ "${I_KNOW:-0}" != "1" ]; then
  echo "NOT launching. This stops the live :15100 Strata and powers the PC off at the end."
  echo "OpenCode will lose its backend mid-run - by design."
  echo "Re-run with:  I_KNOW=1 $0"
  echo "(tunables: CELLS ROUNDS IFEVAL_LIMIT PORT POWER_OFF OUT)"
  exit 0
fi

[ -x "$SUITE" ] || { echo "missing $SUITE"; exit 2; }

TS="$(date +%Y-%m-%d-%H%M)"
RUNLOG="$HERE/eval-launch-$TS.log"
PIDF="$HERE/eval.pid"

# fully detach: new session (setsid), no hangup, stdin from /dev/null, own pgroup.
cd "$HERE"
setsid nohup /bin/sh "$SUITE" >"$RUNLOG" 2>&1 < /dev/null &
echo $! > "$PIDF"
disown 2>/dev/null || true

echo "launched detached: eval_suite.sh  pid=$(cat "$PIDF")"
echo "live log : $RUNLOG"
echo "output   : $HERE/bench/loop-*/FINAL-REVIEW.md (after reboot)"
echo "the suite will sudo shutdown -P now when done (abort: sudo shutdown -c)."
