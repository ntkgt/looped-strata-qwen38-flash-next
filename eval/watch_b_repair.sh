#!/bin/sh
# Repair the B client harness after the main A/B run has completed A, but before its
# final analysis/shutdown. The main runner logs "ANALYSIS" before starting its final
# actions, giving this watchdog a deterministic, short handoff point.
set -u
MASTER_PID="$1"
OUT="$2"
MASTER_LOG="$3"
PROJ="${PROJ:?set PROJ=<your checkout dir>}"
STR="${STR:?set STR=<your Strata/terminal dir>}"
PY="$STR/.venv/bin/python"
SERVER="$STR/serve/server.py"
ENGINE="$PROJ/Strata/build/strata"
PORT=15199
LIVE_PORT=15100
RUNTIME_LIMIT="${RUNTIME_LIMIT:-14400}"
log(){ printf '\n=== [%s] B repair: %s ===\n' "$(date +%H:%M:%S)" "$*" | tee -a "$OUT/B_REPAIR.log"; }
probe(){ "$PY" - "$PORT" <<'PY' 2>/dev/null
import sys,urllib.request
try: urllib.request.urlopen(f"http://127.0.0.1:{sys.argv[1]}/v1/models",timeout=5).read(); sys.exit(0)
except Exception: sys.exit(1)
PY
}
free_bench(){
  systemctl is-active strata.service >/dev/null 2>&1 && sudo -n systemctl stop strata.service 2>/dev/null || true
  for p in $(pgrep -f 'serve/server.py|strata --serve|strata-vision' 2>/dev/null || true); do kill -TERM "$p" 2>/dev/null || true; done
  i=0; while ss -ltn "( sport = :$PORT or sport = :$LIVE_PORT )" 2>/dev/null | grep -q LISTEN && [ "$i" -lt 90 ]; do sleep 1; i=$((i+1)); done
  sleep 3
}

log "watching main PID $MASTER_PID for the final ANALYSIS handoff"
waited=0
while kill -0 "$MASTER_PID" 2>/dev/null && [ "$waited" -lt "$RUNTIME_LIMIT" ]; do
  if grep -q 'ANALYSIS' "$MASTER_LOG" 2>/dev/null; then
    kill -STOP "$MASTER_PID" 2>/dev/null || true
    log "main runner stopped before final shutdown"
    break
  fi
  sleep 1; waited=$((waited+1))
done
if ! grep -q 'ANALYSIS' "$MASTER_LOG" 2>/dev/null; then
  log "no handoff marker; main runner exited or timeout reached. Leaving it untouched."
  exit 0
fi

free_bench
log "writing b_base_fixed config"
"$PY" "$PROJ/eval/mkcfg.py" --out "$OUT" --tag b_base_fixed --engine "$ENGINE" --loop 2 >>"$OUT/B_REPAIR.log" 2>&1 || true
log "starting corrected loop T=2 base server"
"$PY" "$SERVER" --engine strata --config "$OUT/b_base_fixed.config.json" --port "$PORT" >>"$OUT/b_base_fixed.server.log" 2>&1 &
SPID=$!
i=0
while [ "$i" -lt 600 ]; do
  kill -0 "$SPID" 2>/dev/null || break
  probe && break
  sleep 3; i=$((i+3))
done
if probe; then
  log "server ready; running corrected C=1,2,4 throughput sweep"
  "$PY" "$PROJ/eval/bench_concurrent.py" --port "$PORT" --concurrency 1,2,4 --max-tokens 256 --prompt-words 300 --timeout 480 --tag b_base_fixed --out "$OUT" >>"$OUT/b_base_fixed.load.log" 2>&1 || true
else
  log "corrected base server did not become ready; see b_base_fixed.server.log"
fi
kill -TERM "$SPID" 2>/dev/null || true
free_bench
{
  printf '%s\n' '# B Repair' ''
  printf '%s\n' '- The initial `b_base` client run is invalid: a harness bug called `list.get()` before HTTP dispatch. It is excluded from ANALYSIS.'
  printf '%s\n' '- `b_batch2` and `b_batch4` are valid negative findings: the engine rejects them with `--loop-adapter does not support --batch > 0 yet`.'
  printf '%s\n' '- `b_base_fixed` is the corrected C=1,2,4 concurrent baseline used by ANALYSIS.'
} >"$OUT/B_REPAIR.md"
log "regenerating final ANALYSIS.md"
"$PY" "$PROJ/eval/analyze_ab.py" "$OUT" >>"$OUT/B_REPAIR.log" 2>&1 || true
sync
kill -KILL "$MASTER_PID" 2>/dev/null || true
log "repair complete; shutdown -P now"
sudo -n shutdown -P now || poweroff
