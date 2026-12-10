#!/bin/sh
# =============================================================================
# run_all.sh - the FULL study in ONE session: PATH_TO_PRODUCTION_STRATA BASELINE, then the
# looped-strata run, then compare.py, and the PC powers off ONLY at the very end.
#
# Both sub-runs are invoked with POWER_OFF=0 (no per-run shutdown, they just
# restore the live service between them), so OpenCode is only offline during
# the window. compare.py merges the newest bench/baseline-* + bench/loop-* into
# COMPARISON.md (performance + quality). Then a single `sudo shutdown -P now`.
#
#   ./run_all.sh                     full study, then shutdown
#   POWER_OFF=0 ./run_all.sh         skip the final shutdown (dev smoke)
#   CELLS=".." ROUNDS=1 IFEVAL_LIMIT=200 ./run_all.sh   lighter
#
# Run it detached in practice (run_all_detached.sh) so it survives OpenCode
# losing :15100 mid-run.
# =============================================================================
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
POWER_OFF="${POWER_OFF:-1}"
BENCH_ROOT="$HERE/../bench"

log(){ printf '\n==================== [%s] %s ====================\n' "$(date +%H:%M:%S)" "$*"; }

# a baseline dir is reusable if it has real speed rows + a scored IFEval and ran the
# PRODUCTION engine (not the fork). Lets us salvage a completed baseline and skip it.
valid_baseline(){ _d="$1"
  [ -d "$_d" ] || return 1
  [ -s "$_d/stock.jsonl" ] || return 1
  [ -s "$_d/ifeval_stock.score.json" ] || return 1
  _c="$_d/stock.effective.cmdline"
  [ -s "$_c" ] || return 1
  grep -q -- '--serve' "$_c" 2>/dev/null || return 1
  grep -q '/looped-strata-qwen38-flash-next/' "$_c" 2>/dev/null && return 1   # must NOT be the fork engine
  return 0
}

log "PHASE 1/4: baseline (PATH_TO_PRODUCTION_STRATA production engine, arm=stock)"
if [ "${SKIP_BASELINE:-1}" = "1" ]; then BL=$(ls -1dt "$BENCH_ROOT"/baseline-* 2>/dev/null | head -1); else BL=""; fi
if [ -n "$BL" ] && valid_baseline "$BL"; then
  log "PHASE 1/4: baseline REUSED (valid) -> $BL  (force re-run: SKIP_BASELINE=0)"
else
  BL=""; if ! POWER_OFF=0 sh "$HERE/eval_baseline.sh"; then echo "WARN: baseline phase returned non-zero" >&2; fi
fi

log "PHASE 2/4: looped-strata (fork build; LOOP_ARMS default stock/t2/t3 - engine rejects T=1, so fork 'stock' is the control)"
if ! POWER_OFF=0 ARMS="${LOOP_ARMS:-stock t2 t3}" sh "$HERE/eval_suite.sh"; then echo "WARN: loop phase returned non-zero" >&2; fi

log "PHASE 3/4: compare -> COMPARISON.md (newest baseline-* + loop-*)"
[ -n "${BL:-}" ] || BL=$(ls -1dt "$BENCH_ROOT"/baseline-* 2>/dev/null | head -1)
LP=$(ls -1dt "$BENCH_ROOT"/loop-* 2>/dev/null | head -1)
if [ -n "$BL" ] && [ -n "$LP" ]; then
  python3 "$HERE/compare.py" --baseline "$BL" --loop "$LP" || echo "WARN: compare.py failed" >&2
else
  echo "WARN: missing a run dir (baseline='$BL' loop='$LP'); compare --auto fallback" >&2
  python3 "$HERE/compare.py" --auto || echo "WARN: compare.py --auto failed" >&2
fi

log "PHASE 4/4: study complete"
{
  echo "# run_all study - $(date -Is)"
  echo "- baseline dir: $BL"
  echo "- loop dir    : $LP"
  echo "- comparison  : $LP/COMPARISON.md"
  [ -f "$LP/COMPARISON.md" ] && { echo; echo "## COMPARISON (head)"; head -40 "$LP/COMPARISON.md"; }
} >> "$BENCH_ROOT/run_all.summary.log" 2>/dev/null || true

if [ "$POWER_OFF" = "1" ]; then
  sync
  echo ">>> study done; shutdown -P now in 60s (abort: sudo shutdown -c in another terminal)"
  _i=60; while [ "$_i" -gt 0 ]; do printf '  %02d..\r' "$_i"; sleep 1; _i=$((_i-1)); done; echo
  sudo -n shutdown -P now || shutdown -P now
else
  echo "POWER_OFF=0 : NO shutdown. Read $LP/COMPARISON.md"
fi
exit 0
