#!/bin/sh
# =============================================================================
# preflight.sh - READ-ONLY go/no-go check before the (long) quality run.
# It does NOT start/stop any engine and does NOT touch the live service, except
# one optional 1-call smoke against the already-running :15100 (harmless).
#   ./preflight.sh
# Exit 0 = GO, 1 = problems to fix first.
# =============================================================================
set -u
LOOP="${LOOP:?set LOOP=<your checkout dir>}"
STR="${STR:?set STR=<your Strata/terminal dir>}"
SRC_CFG="${SRC_CFG:-$STR/strata-iq4_xs-v31-g.json}"
SERVER="$STR/serve/server.py"; PY="${PY:-$STR/.venv/bin/python}"
ENGINE="${ENGINE:-$LOOP/Strata/build/strata}"
ADAPTER="${ADAPTER:-$LOOP/looped-adapter/ckpt_final.safetensors}"
IMAGE="${IMAGE:-strata-quality:latest}"
LIVE_PORT="${LIVE_PORT:-15100}"; PORT="${PORT:-15299}"
QHOST="$LOOP/bench/quality"
FAIL=0; WARN=0
ok(){ echo "  [OK]   $*"; }; wa(){ echo "  [WARN] $*"; WARN=$((WARN+1)); }; fa(){ echo "  [FAIL] $*"; FAIL=$((FAIL+1)); }
PRODEXE="$(jq -r .exe "$SRC_CFG" 2>/dev/null || echo "")"

echo "== run_quality.sh preflight =="
echo "-- files --"
for f in "$SRC_CFG" "$SERVER" "$ADAPTER" "$ENGINE" "$PY"; do
  [ -f "$f" ] && ok "$f" || fa "missing $f"; done
[ -x "$ENGINE" ] && ok "fork engine executable" || fa "fork engine not executable"
[ -x "$PY" ] && ok "terminal venv python" || fa "venv python not executable"
if [ -n "$PRODEXE" ]; then [ -x "$PRODEXE" ] && ok "baseline engine: $PRODEXE" || fa "baseline engine not executable: $PRODEXE"; else wa "SRC_CFG has no .exe (baseline = server default engine)"; fi
SZ="$([ -f "$ADAPTER" ] && stat -c%s "$ADAPTER" 2>/dev/null || echo 0)"; [ "$SZ" -gt 1000000 ] && ok "adapter ${SZ}B" || fa "adapter too small/missing ($SZ)"
if "$ENGINE" --help 2>&1 | grep -qi -- "--loop-passes"; then ok "fork engine accepts --loop-passes (t2/t3 usable; t1 is intentionally excluded)"; else fa "fork engine does NOT expose --loop-passes"; fi

echo "-- tooling --"
for c in jq curl ss pgrep nproc docker nvidia-smi df; do command -v "$c" >/dev/null && ok "$c" || fa "$c not found"; done
if docker info >/dev/null 2>&1; then ok "docker usable"; else fa "docker not usable (permissions / not running)"; fi
docker image inspect "$IMAGE" >/dev/null 2>&1 && ok "image $IMAGE present" || wa "image $IMAGE absent (run_quality.sh will build it - needs network)"
if sudo -n true 2>/dev/null; then ok "sudo -n (needed for systemctl stop + final shutdown)"; else wa "sudo -n not passwordless -> systemctl/shutdown steps may prompt or fail"; fi

echo "-- engine startup flags sanity (server.py) --"
"$PY" "$SERVER" --help 2>&1 | grep -qi -- "--config" && ok "server.py --config supported" || wa "could not confirm server.py --config"

echo "-- ports --"
ss -ltn "( sport = :$PORT )" 2>/dev/null | grep -q LISTEN && wa "bench port $PORT already in use (run_quality will try to free it)" || ok "bench port $PORT free"
if ss -ltn "( sport = :$LIVE_PORT )" 2>/dev/null | grep -q LISTEN; then ok "live :$LIVE_PORT is up (the run will stop it, then restore/shutdown)"; else wa "live :$LIVE_PORT not up now"; fi

echo "-- GPU (informational; the run needs BOTH GPUs mostly free) --"
if command -v nvidia-smi >/dev/null && nvidia-smi -L >/dev/null 2>&1; then
  nvidia-smi --query-gpu=index,memory.used,memory.total,utilization.gpu --format=csv,noheader 2>/dev/null | sed 's/^/     /'
  BUSY="$(nvidia-smi --query-compute-apps=used_memory --format=csv,noheader 2>/dev/null | awk '{s+=$1} END{print s+0}')"
  if [ "${BUSY:-0}" -gt 500 ]; then wa "GPU already using ${BUSY} MiB (live strata?) - run_quality will stop it first"; else ok "no significant GPU compute in use"; fi
else fa "nvidia-smi unavailable"; fi

echo "-- data (prepare_data will (re)build these if absent) --"
for s in aime24 aime25 gpqa humanevalplus lcb; do
  n=$([ -f "$QHOST/data/$s.jsonl" ] && wc -l < "$QHOST/data/$s.jsonl" 2>/dev/null || echo 0)
  if [ "${n:-0}" -gt 0 ]; then ok "$s.jsonl n=$n"; else wa "$s.jsonl absent (will be downloaded by prepare_data)"; fi
done
[ -d "$QHOST/hfcache" ] && ok "hfcache dir present (datasets/evalplus cache persists)" || wa "hfcache absent (first run re-downloads; ~7min for LCB)"

echo "-- disk / token --"
FREE_GB="$(df -BG "$QHOST" 2>/dev/null | awk 'NR==2{gsub("G","",$4);print $4}')"
if [ -n "${FREE_GB:-}" ] && [ "${FREE_GB:-0}" -lt 10 ]; then wa "only ${FREE_GB}G free on bench volume"; else ok "bench volume free: ${FREE_GB:-?}G"; fi
[ -n "${HF_TOKEN:-}" ] && ok "HF token present" || wa "no HF token (open mirrors used; gated datasets unavailable)"

echo "-- optional live 1-call smoke (:$LIVE_PORT, no stop) --"
KEY="${STRATA_API_KEY:-}"
if ss -ltn "( sport = :$LIVE_PORT )" 2>/dev/null | grep -q LISTEN && [ -n "$KEY" ]; then
  RESP="$(curl -fsS -m60 -H "Authorization: Bearer $KEY" -H "Content-Type: application/json" \
          -d '{"model":"model","messages":[{"role":"user","content":"Reply with the integer in \\boxed{}: 2+2"}],"temperature":0,"max_tokens":64}' \
          http://127.0.0.1:$LIVE_PORT/v1/chat/completions 2>/dev/null)"
  CT="$(printf '%s' "$RESP" | jq -r '.choices[0].message.content // "NONE"' 2>/dev/null)"
  CTOK="$(printf '%s' "$RESP" | jq -r '.usage.completion_tokens // "NONE"' 2>/dev/null)"
  if [ "$CT" != "NONE" ] && [ "$CTOK" != "NONE" ]; then ok "live chat returned content + usage.completion_tokens=$CTOK (token capture path OK)"; else fa "live chat/usage failed: $(printf '%s' "$RESP" | head -c120)"; fi
else wa "skipped live smoke (no listener or no api key)"; fi

echo
echo "== estimate (default full run: ARMS='baseline t2 t3', all suites, N=1) =="
echo "   generation ~2.4h + ~3.6h + ~4.8h ~= 10.8h ; + prepare/grade ~0.5-1h  =>  ~11-12h wall (+/-30%)"
echo
if [ "$FAIL" -eq 0 ]; then echo "RESULT: GO ($WARN warnings)"; exit 0; else echo "RESULT: NO-GO ($FAIL failures, $WARN warnings)"; exit 1; fi
