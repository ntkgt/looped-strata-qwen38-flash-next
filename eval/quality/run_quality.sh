#!/bin/bash
# =============================================================================
# run_quality.sh - HF-style QUALITY comparison: AIME24/25, GPQA, HumanEval+,
# LiveCodeBench, across BASELINE (PATH_TO_PRODUCTION_STRATA production engine) and the
# looped-strata FORK arms (t2/t3). Generation is the only GPU step.
#
# Model runs on the HOST via the proven serve/server.py; data download +
# grading (incl. running untrusted model code) run in a python:3.11 docker
# container with --network=host so it reaches the engine on 127.0.0.1:$PORT.
#
#   I_KNOW=1 ./run_quality.sh                 full, then shutdown (POWER_OFF=1)
#   I_KNOW=1 POWER_OFF=0 ./run_quality.sh     full, restore live service, no shutdown
#   SUITES="aime24 gpqa" LIMIT=20 ./run_quality.sh   quick slice
#   DRY=1 ./run_quality.sh                     print the plan only (no GPU/systemctl/docker)
#   RETRY=truncate I_KNOW=1 ./run_quality.sh    Option-1: re-run ONLY finish_reason=="length"
#                                              items (backup out/->out_full/, bump caps, skip HE+).
#                                              gen.py is resume-based so just those ids regenerate.
#   (tunables: SUITES ARMS LIMIT N AIME_MAXTOK GPQA_MAXTOK LCB_MAXTOK GEN_SUITES ...)
#   See README.md for the full menu + how baseline(PATH_TO_PRODUCTION_STRATA) vs loop(t2/t3) map.
#   NOTE: t1 is intentionally absent - the loop engine rejects --loop-passes 1.
#
# Reuses the SAME arm-config trick as eval_suite.sh: EXE="" keeps the production
# engine (baseline); fork arms add --loop-adapter + --loop-passes. api_key is
# dropped so the bench port needs no auth. Only systemctl stop/start + shutdown.
# =============================================================================
set -u

LOOP="${LOOP:?set LOOP=<your checkout dir>}"
STR="${STR:?set STR=<your Strata/terminal dir>}"
SRC_CFG="${SRC_CFG:-$STR/strata-iq4_xs-v31-g.json}"
PY="${PY:-$STR/.venv/bin/python}"
SERVER="$STR/serve/server.py"
ENGINE="${ENGINE:-$LOOP/Strata/build/strata}"
ADAPTER="${ADAPTER:-$LOOP/looped-adapter/ckpt_final.safetensors}"
HERE="$(cd "$(dirname "$0")" && pwd)"

LIVE_PORT="${LIVE_PORT:-15100}"
PORT="${PORT:-15299}"                     # bench port (loopback, api_key dropped)
MODEL="${MODEL:-$(jq -r .model_name "$SRC_CFG" 2>/dev/null || echo model)}"
ARMS="${ARMS:-baseline t2 t3}"
SUITES="${SUITES:-aime24 aime25 gpqa humanevalplus lcb}"
LIMIT="${LIMIT:-0}"; N="${N:-1}"
POWER_OFF="${POWER_OFF:-1}"
IMAGE="${IMAGE:-strata-quality:latest}"

# ---- generation token caps + (optional) RETRY-truncate mode -----------------
RETRY="${RETRY:-}"                     # "" = full ; "truncate" = regenerate only length-truncated ids
if [ "$RETRY" = "truncate" ]; then
  AIME_MAXTOK="${AIME_MAXTOK:-4096}"; GPQA_MAXTOK="${GPQA_MAXTOK:-3072}"; LCB_MAXTOK="${LCB_MAXTOK:-3072}"
  GEN_SUITES="${GEN_SUITES:-gpqa aime24 aime25 lcb}"     # humanevalplus had ~0 truncation -> skip regen
else
  AIME_MAXTOK="${AIME_MAXTOK:-3072}"; GPQA_MAXTOK="${GPQA_MAXTOK:-1024}"; LCB_MAXTOK="${LCB_MAXTOK:-2048}"
  GEN_SUITES="${GEN_SUITES:-$SUITES}"
fi
HE_MAXTOK="${HE_MAXTOK:-1024}"; HE_TEMP="${HE_TEMP:-0.1}"; GEN_TIMEOUT="${GEN_TIMEOUT:-900}"
# forwarded into the container so gen.py picks them up (docker does NOT inherit host env)
GENENV="-e AIME_MAXTOK=$AIME_MAXTOK -e GPQA_MAXTOK=$GPQA_MAXTOK -e LCB_MAXTOK=$LCB_MAXTOK -e HE_MAXTOK=$HE_MAXTOK -e HE_TEMP=$HE_TEMP -e GEN_TIMEOUT=$GEN_TIMEOUT"

QHOST="$LOOP/bench/quality"; QCTR="/work/bench/quality"
mkdir -p "$QHOST/data" "$QHOST/out" "$QHOST/hfcache"
log(){ printf '\n=== [%s] %s ===\n' "$(date +%H:%M:%S)" "$*"; }
err(){ echo "ERR: $*" | tee -a "$QHOST/errors.log" >&2; }

# ---- preconditions ----------------------------------------------------------
for f in "$SRC_CFG" "$SERVER" "$ADAPTER"; do [ -f "$f" ] || { echo "missing $f" >&2; exit 2; }; done
command -v jq >/dev/null || { echo "jq required" >&2; exit 2; }
command -v docker >/dev/null || { echo "docker required" >&2; exit 2; }
docker info >/dev/null 2>&1 || { echo "docker not usable (perms? add user to docker group)" >&2; exit 2; }
TOK="${HF_TOKEN:-}"

# ---- DRY: print the plan, touch nothing (no GPU, no systemctl, no docker) ---
if [ "${DRY:-0}" = "1" ]; then
  echo "DRY RUN - plan only. No engine start, no docker, no systemctl, no shutdown."
  echo "  mode       : $([ "$RETRY" = truncate ] && echo 'RETRY-truncate (regen only finish=length items)' || echo 'FULL')"
  echo "  image      : $IMAGE"
  echo "  host dir   : $QHOST   (container /work)"
  echo "  bench port : $PORT      live port: $LIVE_PORT"
  echo "  gen suites : $GEN_SUITES   (grade/compare all: $SUITES)"
  echo "  caps tok/s : AIME=$AIME_MAXTOK GPQA=$GPQA_MAXTOK LCB=$LCB_MAXTOK HE=$HE_MAXTOK(temp $HE_TEMP)"
  echo "  LIMIT=$LIMIT  N=$N  POWER_OFF=$POWER_OFF"
  echo "  arms:"
  for _t in $ARMS; do
    case "$_t" in
      baseline|stock) echo "    $_t -> PRODUCTION default engine ($(jq -r .exe "$SRC_CFG" 2>/dev/null || echo "$SRC_CFG"))  [EXE unset, no loop flags]";;
      t2) echo "    $_t -> $ENGINE --loop-passes 2";;
      t3) echo "    $_t -> $ENGINE --loop-passes 3";;
      *)  echo "    $_t -> $ENGINE --loop-passes 2 (generic loop arm)";;
    esac
  done
  if [ "$RETRY" = "truncate" ]; then
    echo "  steps: [skip prepare] -> backup out/->out_full/ -> retry_trim(drop finish=length ids for gen suites)"
    echo "         -> [stop live; per-arm start :$PORT, gen ONLY missing ids at raised caps, stop]"
    echo "         -> grade(all) -> compare -> QUALITY.md -> analyze_fair -> FAIR.md -> $( [ "$POWER_OFF" = 1 ] && echo 'shutdown -P now' || echo "restore live" )"
  else
    echo "  steps: build image -> prepare_data(all) -> [stop live; per-arm gen all suites, stop] -> grade(all)"
    echo "         -> compare -> QUALITY.md -> analyze_fair -> FAIR.md -> $( [ "$POWER_OFF" = 1 ] && echo 'shutdown -P now' || echo "restore live on :$LIVE_PORT" )"
  fi
  exit 0
fi

# ---- host engine helpers (mirrors eval_suite.sh) ----------------------------
all_srv(){ pgrep -f "serve/server.py" 2>/dev/null|tr '\n' ' '||true; }
all_eng(){ pgrep -f "strata --serve" 2>/dev/null|tr '\n' ' '||true; }
all_vis(){ pgrep -f "strata-vision" 2>/dev/null|tr '\n' ' '||true; }
ensure_all_down(){
  if systemctl is-active strata.service >/dev/null 2>&1; then
    echo "systemctl stop strata.service"; sudo -n systemctl stop strata.service 2>>"$QHOST/errors.log" || err "cannot stop unit"
  fi
  for p in $(all_srv) $(all_eng) $(all_vis); do kill -TERM "$p" 2>/dev/null||true; done
  _i=0; while ss -ltn "( sport = :$LIVE_PORT )" 2>/dev/null|grep -q LISTEN && [ "$_i" -lt 90 ]; do sleep 1; _i=$((_i+1)); done
  _i=0; while pgrep -f 'strata --serve' >/dev/null 2>&1 && [ "$_i" -lt 40 ]; do sleep 1; _i=$((_i+1)); done
  sleep 5; echo "down. VRAM: $(nvidia-smi --query-gpu=memory.used --format=csv,noheader|paste -sd' ')"
}
wait_port_free(){ _i=0; while ss -ltn "( sport = :$PORT )" 2>/dev/null|grep -q LISTEN; do
    for p in $(ss -ltnp "( sport = :$PORT )" 2>/dev/null|grep -oE 'pid=[0-9]+'|cut -d= -f2|sort -u); do kill -TERM "$p" 2>/dev/null||true; done
    _i=$((_i+1)); [ "$_i" -gt 60 ] && { err "port $PORT still bound"; return 1; }; sleep 1; done; return 0; }
wait_health(){ _i=0; while [ "$_i" -lt 300 ]; do
    curl -fsS -m5 "http://127.0.0.1:$PORT/health" 2>/dev/null|grep -q '"loaded"[[:space:]]*:[[:space:]]*true' && return 0
    [ -n "${SRV_PID:-}" ] && ! kill -0 "$SRV_PID" 2>/dev/null && { sleep 3; return 1; }; sleep 2; _i=$((_i+2)); done; return 1; }
start_server(){ _t="$1"
  wait_port_free || true
  ( setsid "$PY" "$SERVER" --engine strata --config "$QHOST/$_t.config.json" --port "$PORT" >"$QHOST/$_t.server.out" 2>&1 & echo $! > "$QHOST/$_t.srvpid" )
  SRV_PID=$(cat "$QHOST/$_t.srvpid" 2>/dev/null||echo ""); wait_health; }
stop_server(){ _t="$1"; _pg="$(cat "$QHOST/$_t.srvpid" 2>/dev/null||echo 0)"
  [ -n "$_pg" ] && kill -TERM -"$_pg" 2>/dev/null||true
  for p in $(all_eng) "$_pg"; do kill -TERM "$p" 2>/dev/null||true; done
  _i=0; while pgrep -f 'strata --serve' >/dev/null 2>&1 && [ "$_i" -lt 40 ]; do sleep 1; _i=$((_i+1)); done; wait_port_free||true; }

gen_cfg(){ _t="$1"; _exe="$2"; _largs="$3"
  jq -c --arg a "$_largs" --arg x "$_exe" --argjson port "$PORT" --arg log "$QHOST/$_t.engine.log" \
     'del(.api_key) | .port=$port | .log=$log
      | (if $x=="" then . else .exe=$x end)
      | .user_args = (((.user_args) // []) + ($a|fromjson))' "$SRC_CFG" > "$QHOST/$_t.config.json"; }
LOOP2="[\"--loop-adapter\",\"$ADAPTER\",\"--loop-passes\",\"2\"]"
LOOP3="[\"--loop-adapter\",\"$ADAPTER\",\"--loop-passes\",\"3\"]"

dc(){ docker run --rm --network=host -v "$LOOP":/work -v "$QHOST/hfcache":/root/.cache \
        -e QDATA="$QCTR/data" -e QOUT="$QCTR/out" ${TOK:+-e HF_TOKEN="$TOK"} \
        ${GENENV:-} \
        "$IMAGE" python "/work/eval/quality/$1" "${@:2}"; }

# ---- 1. image + data (GPU-free) --------------------------------------------
log "build eval image (once)"; docker image inspect "$IMAGE" >/dev/null 2>&1 && [ "${FORCE_BUILD:-0}" != 1 ] \
  && echo "image exists: $IMAGE" || docker build -t "$IMAGE" -f "$HERE/eval.Dockerfile" "$HERE" || { echo "docker build failed" >&2; exit 2; }
if [ "$RETRY" = "truncate" ]; then
  if [ ! -e "$QHOST/out_full" ]; then cp -a "$QHOST/out" "$QHOST/out_full" && echo "backed up $QHOST/out -> $QHOST/out_full"; else echo "out_full/ already exists (keeping original)"; fi
  if [ "${SKIP_TRIM:-0}" = 1 ]; then
    log "RETRY-truncate RESUME (SKIP_TRIM=1): keeping every existing record (incl already re-truncated-at-raised-cap ones); gen.py will fill only the MISSING ids"
  else
    log "RETRY-truncate: data unchanged (skip prepare_data); dropping finish=length ids for [$GEN_SUITES]"
    dc retry_trim.py $GEN_SUITES || err "retry_trim failed"
  fi
else
  log "prepare datasets -> $QHOST/data"; dc prepare_data.py ${SUITES} || err "prepare_data had failures"
fi

# ---- 2. generate per arm (the GPU step) ------------------------------------
log "stopping the live service for the eval window"; ensure_all_down
for _t in $ARMS; do
  case "$_t" in
    baseline|stock) gen_cfg "$_t" "" '[]';;
    t2) gen_cfg "$_t" "$ENGINE" "$LOOP2";;
    t3) gen_cfg "$_t" "$ENGINE" "$LOOP3";;
    *)  gen_cfg "$_t" "$ENGINE" "$LOOP2";;
  esac
  log "ARM $_t: start engine"; if ! start_server "$_t"; then err "$_t: engine failed to become healthy"; continue; fi
  for _s in $GEN_SUITES; do
    log "  gen $_s / $_t"; dc gen.py --suite "$_s" --arm "$_t" \
        --base-url "http://127.0.0.1:$PORT/v1" --model "$MODEL" --n "$N" --limit "$LIMIT" \
        || err "$_t $_s: gen failed"
  done
  stop_server "$_t"
done

# ---- 3. grade (offline; runs model code in the container sandbox) ----------
log "grading"
for _t in $ARMS; do for _s in $SUITES; do
  [ -f "$QHOST/out/${_s}__${_t}.jsonl" ] || continue
  dc grade.py --suite "$_s" --arm "$_t" || err "$_t $_s: grade failed"
done; done

# ---- 4. compare + fair/truncation analysis ---------------------------------
log "compare -> QUALITY.md"; dc compare_quality.py --out "$QCTR/out" --baseline baseline || err "compare failed"
log "truncation-aware analysis -> FAIR.md"; dc analyze_fair.py --out "$QCTR/out" --baseline baseline || err "analyze_fair failed"
log "quality study done -> $QHOST/out/QUALITY.md  (+ FAIR.md)"

# ---- 5. power / restore ----------------------------------------------------
restore_live(){
  if ! systemctl is-active strata.service >/dev/null 2>&1; then
    sudo -n systemctl start strata.service 2>/dev/null || { setsid "$PY" "$SERVER" --engine strata --config "$SRC_CFG" --port "$LIVE_PORT" >/dev/null 2>&1 & }
  fi
  echo "live service restore requested on :$LIVE_PORT"
}
if [ "$POWER_OFF" = "1" ] && [ -f "$QHOST/out/QUALITY.md" ]; then
  sync; echo ">>> quality + analysis done; shutdown -P now in 60s (abort: sudo shutdown -c)"; _i=60
  while [ "$_i" -gt 0 ]; do printf '  %02d..\r' "$_i"; sleep 1; _i=$((_i-1)); done; echo
  sudo -n shutdown -P now || shutdown -P now
elif [ "$POWER_OFF" = "1" ]; then
  echo "!!! POWER_OFF=1 but $QHOST/out/QUALITY.md is MISSING -> run did NOT complete; NOT shutting down."
  echo "    Check $QHOST/errors.log and the run log. Restoring live service so you can debug."
  restore_live
else
  echo "POWER_OFF=0 : restoring live service on :$LIVE_PORT"; restore_live
fi
exit 0
