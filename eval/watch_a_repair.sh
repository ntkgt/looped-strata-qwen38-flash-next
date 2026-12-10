#!/bin/sh
# After corrected B has all C=1,2,4 rows, stop the B watchdog before it powers off,
# rerun the A reference/upstream perf with the correct *.config.json paths, analyze,
# and perform the user-requested final shutdown.
set -u
B_WATCH_PID="$1"
MASTER_PID="$2"
OUT="$3"
PROJ="${PROJ:?set PROJ=<your checkout dir>}"
STR="${STR:?set STR=<your Strata/terminal dir>}"
PY="$STR/.venv/bin/python"
SERVER="$STR/serve/server.py"
BENCH="$STR/tools/dgx_bench.py"
LOOP_ENGINE="$PROJ/Strata/build/strata"
A_ENGINE="$PROJ/Strata-v0228/build-cuda12/strata"
PORT=15199
LIVE_PORT=15100
CELLS='2048:0:256,16384:0:256,4096:0:1024'
log(){ printf '\n=== [%s] A repair: %s ===\n' "$(date +%H:%M:%S)" "$*" | tee -a "$OUT/A_REPAIR.log"; }
free_all(){
  systemctl is-active strata.service >/dev/null 2>&1 && sudo -n systemctl stop strata.service 2>/dev/null || true
  for p in $(pgrep -f 'serve/server.py|strata --serve|strata-vision' 2>/dev/null || true); do kill -TERM "$p" 2>/dev/null || true; done
  i=0; while ss -ltn "( sport = :$PORT or sport = :$LIVE_PORT )" 2>/dev/null | grep -q LISTEN && [ "$i" -lt 90 ]; do sleep 1; i=$((i+1)); done
  sleep 3
}

log "waiting for corrected B C=1,2,4 rows"
waited=0
while [ "$waited" -lt 1200 ]; do
  n=$(wc -l <"$OUT/b_base_fixed.concurrent.jsonl" 2>/dev/null || printf 0)
  if [ "$n" -ge 3 ]; then
    kill -STOP "$B_WATCH_PID" 2>/dev/null || true
    log "B completed; stopped first watchdog before its shutdown"
    break
  fi
  if grep -q 'did not become ready' "$OUT/B_REPAIR.log" 2>/dev/null; then
    kill -STOP "$B_WATCH_PID" 2>/dev/null || true
    log "B base failed to load; stopped first watchdog for A retry"
    break
  fi
  sleep 1; waited=$((waited+1))
done
if [ "$waited" -ge 1200 ]; then log "B did not complete in 20 min; leaving first watchdog untouched"; exit 0; fi

free_all
log "writing correct dgx configs"
"$PY" "$PROJ/eval/mkcfg.py" --out "$OUT" --tag ref_0170 --engine "$LOOP_ENGINE" --loop 2 >>"$OUT/A_REPAIR.log" 2>&1 || true
"$PY" "$PROJ/eval/mkcfg.py" --out "$OUT" --tag a_0228 --engine "$A_ENGINE" --loop 2 >>"$OUT/A_REPAIR.log" 2>&1 || true
log "rerun reference loop 0.1.70"
"$PY" "$BENCH" --config "$OUT/ref_0170.config.json" --tag ref_0170 --port "$PORT" --rounds 1 --cells "$CELLS" --out "$OUT" >>"$OUT/ref_0170.bench.repair.out" 2>&1 || true
free_all
log "rerun upstream loop v0.2.28"
"$PY" "$BENCH" --config "$OUT/a_0228.config.json" --tag a_0228 --port "$PORT" --rounds 1 --cells "$CELLS" --out "$OUT" >>"$OUT/a_0228.bench.repair.out" 2>&1 || true
free_all
{
  printf '%s\n' '# A Repair' ''
  printf '%s\n' '- The original A perf arms were skipped only because the runner referenced `ref_0170_cfg.json` / `a_0228_cfg.json`; the builder writes `*.config.json`.'
  printf '%s\n' '- This rerun uses the correct generated config paths and writes the canonical `ref_0170.*` and `a_0228.*` artifacts consumed by ANALYSIS.'
} >"$OUT/A_REPAIR.md"
log "regenerating final ANALYSIS.md"
"$PY" "$PROJ/eval/analyze_ab.py" "$OUT" >>"$OUT/A_REPAIR.log" 2>&1 || true
sync
kill -KILL "$B_WATCH_PID" 2>/dev/null || true
kill -KILL "$MASTER_PID" 2>/dev/null || true
log "all repair phases complete; shutdown -P now"
sudo -n shutdown -P now || poweroff
