#!/bin/sh
# =============================================================================
# eval_baseline.sh - the PATH_TO_PRODUCTION_STRATA COMPARISON BASELINE.
# Same harness as eval_suite.sh, EXE="" keeps the source config's own engine
# (the live PATH_TO_PRODUCTION_STRATA production build), a single "stock" arm, identical
# CELLS/ROUNDS/IFEVAL so the results are directly comparable to the loop run.
# Produces OUT/{stock.jsonl,results.csv,ifeval_stock.score.json,FINAL-REVIEW.md}.
#
#   ./eval_baseline.sh                full + shutdown (POWER_OFF=1 default)
#   POWER_OFF=0 ./eval_baseline.sh    no power-off (foreground smoke)
# Prefer run_baseline_detached.sh to survive OpenCode stopping.
# =============================================================================
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"

EXE="${EXE:-}"                                  # keep the source config exe (production)
ARMS="${ARMS:-stock}"                           # baseline has no --loop-adapter path
OUT="${OUT:-$HERE/../bench/baseline-$(date +%Y-%m-%d-%H%M)}"
case "$OUT" in /*) : ;; *) OUT="$(cd "$HERE" && pwd)/$OUT" ;; esac
export EXE ARMS OUT
# CELLS / ROUNDS / IFEVAL_LIMIT / PORT / POWER_OFF pass through untouched.

echo "BASELINE run: PATH_TO_PRODUCTION_STRATA engine, arm=stock -> $OUT"
exec sh "$HERE/eval_suite.sh" "$@"
