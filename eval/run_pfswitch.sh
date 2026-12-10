#!/bin/sh
# =============================================================================
# run_pfswitch.sh - paired damage probe for STRATA_LOOP_PREFILL_PASSES.
#
# One engine, one config (loop T2), run BACK-TO-BACK in the SAME session so the
# ONLY difference is the prefill pass cap in the fork engine:
#   t2      : loop T2, env unset            (control: prefill loops, full T)
#   t2pf1   : loop T2, env STRATA_LOOP_PREFILL_PASSES=1  (prefill runs pass-0 only)
#
# Measures, per arm:
#   speed   : tools/dgx_bench.py  -> prefill(prompt_per_second) & decode(predicted_per_second)
#   text    : 5-prompt greedy battery -> shows whether the unseeded pass>0 GDN/QSA state
#             collapses decode (qualitative catastrophic-mismatch detector)
#   quality : vendored IFEval (skipped when QUICK=1)
#
# This stops the live :15100 Strata (cutting any OpenCode on it - expected) for the
# window. It does NOT power off by default; it restores strata.service at the end.
# Set POWER_OFF=1 to shut down instead. Launch detached if you must keep it running
# past an OpenCode stop (it survives because the engine is setsid'd).
#
#   QUICK=1 ./run_pfswitch.sh                 speed + 5-prompt greedy only (fast first look)
#   ./run_pfswitch.sh                          full (speed + greedy + IFEval, IFEVAL_LIMIT=150)
#   IFEVAL_LIMIT=200 CELLS="16384:0:256" ./run_pfswitch.sh
# =============================================================================
set -u

STR="${STR:?set STR=<your Strata/terminal dir>}"
SRC_CFG="${SRC_CFG:-$STR/strata-iq4_xs-v31-g.json}"
PY="${PY:-$STR/.venv/bin/python}"
SERVER="$STR/serve/server.py"
BENCH="${BENCH:-$STR/tools/dgx_bench.py}"

LOOP="${LOOP:?set LOOP=<your checkout dir>}"
ENGINE="${ENGINE:-$LOOP/Strata/build/strata}"
ADAPTER="${ADAPTER:-$LOOP/looped-adapter/ckpt_final.safetensors}"
ADAPTER_SHA="${ADAPTER_SHA:-021b46c882468bd623b81a887ebd3ed2dcbc4c3a00a53e1ebb3b7c1d21230602}"
IFEVAL="${IFEVAL:?set IFEVAL=<your vendored ifeval dir>}"
IFEVAL_PY="${IFEVAL_PY:-$IFEVAL/venv/bin/python}"

LIVE_PORT="${LIVE_PORT:-15100}"
PORT="${PORT:-15199}"
ROUNDS="${ROUNDS:-2}"
CELLS="${CELLS:-16384:0:256,4096:0:512,512:0:1024}"
IFEVAL_LIMIT="${IFEVAL_LIMIT:-150}"
QUICK="${QUICK:-0}"
POWER_OFF="${POWER_OFF:-0}"
MODEL="${MODEL:-qwen3.8-flash-next-unsloth-ud-iq4_xs-v31}"

OUT="${OUT:-$LOOP/bench/pfswitch-$(date +%Y-%m-%d-%H%M)}"
mkdir -p "$OUT"; export OUT
log(){ printf '\n=== [%s] %s ===\n' "$(date +%H:%M:%S)" "$*"; }
err(){ echo "ERR: $*" >>"$OUT/errors.log"; echo "ERR: $*" >&2; }

# ---- preconditions ----------------------------------------------------------
for f in "$SRC_CFG" "$SERVER" "$BENCH" "$ADAPTER" "$ENGINE"; do
  [ -f "$f" ] || { echo "missing: $f" >&2; exit 2; }
done
command -v jq >/dev/null 2>&1 || { echo "jq required" >&2; exit 2; }
[ "$QUICK" = 1 ] || [ -f "$IFEVAL/run_ifeval.py" ] || { echo "missing ifeval runner" >&2; exit 2; }
h=$(sha256sum "$ADAPTER" | cut -d' ' -f1)
[ "$h" = "$ADAPTER_SHA" ] || { echo "adapter SHA mismatch: $h" >&2; exit 2; }
if ! grep -aq STRATA_LOOP_PREFILL_PASSES "$ENGINE"; then
  echo "engine lacks the STRATA_LOOP_PREFILL_PASSES switch: $ENGINE (rebuild first)" >&2; exit 2; fi
echo "engine: $ENGINE ($("$ENGINE" --version 2>/dev/null|head -1)); adapter SHA ok"

# ---- one arm config (loop T2); only the server env differs per arm ----------
gen_cfg(){
  jq -c --arg x "$ENGINE" --argjson port "$PORT" --arg log "$OUT/t2.engine.log" \
     'del(.api_key) | .port=$port | .log=$log
      | .exe=$x | .user_args = (((.user_args)//[]) + ["--loop-adapter","'"$ADAPTER"'","--loop-passes","2"])' \
     "$SRC_CFG" > "$OUT/t2.config.json"
}
gen_cfg
echo "arm config -> $OUT/t2.config.json  (arms: t2 | t2pf1)"

# ---- helpers (from eval_suite.sh) ------------------------------------------
all_srv(){ pgrep -f "serve/server.py" 2>/dev/null|tr '\n' ' '||true; }
all_eng(){ pgrep -f "strata --serve" 2>/dev/null|tr '\n' ' '||true; }
all_vis(){ pgrep -f "strata-vision" 2>/dev/null|tr '\n' ' '||true; }
ensure_all_down(){
  if systemctl is-active strata.service >/dev/null 2>&1; then
    echo "systemctl stop strata.service" >&2; sudo -n systemctl stop strata.service 2>>"$OUT/errors.log" || err "cannot stop unit"
  fi
  for p in $(all_srv) $(all_eng) $(all_vis); do kill -TERM "$p" 2>/dev/null||true; done
  _i=0; while ss -ltn "( sport = :$LIVE_PORT )" 2>/dev/null|grep -q LISTEN && [ "$_i" -lt 90 ]; do sleep 1; _i=$((_i+1)); done
  _i=0; while pgrep -f 'strata --serve' >/dev/null 2>&1 && [ "$_i" -lt 40 ]; do sleep 1; _i=$((_i+1)); done
  sleep 5; echo "down. VRAM: $(nvidia-smi --query-gpu=memory.used --format=csv,noheader|paste -sd' ')" >&2; }
wait_port_free(){ _i=0
  while ss -ltn "( sport = :$PORT )" 2>/dev/null|grep -q LISTEN; do
    for p in $(ss -ltnp "( sport = :$PORT )" 2>/dev/null|grep -oE 'pid=[0-9]+'|cut -d= -f2|sort -u); do kill -TERM "$p" 2>/dev/null||true; done
    for p in $(all_srv) $(all_eng) $(all_vis); do kill -TERM "$p" 2>/dev/null||true; done
    _i=$((_i+1)); [ "$_i" -gt 60 ] && { err "port $PORT still bound"; return 1; }; sleep 1
  done; return 0; }
wait_health(){ _i=0; while [ "$_i" -lt 300 ]; do
    curl -fsS -m 5 "http://127.0.0.1:$PORT/health" 2>/dev/null|grep -q '"loaded"[[:space:]]*:[[:space:]]*true' && return 0
    [ -n "${SRV_PID:-}" ] && ! kill -0 "$SRV_PID" 2>/dev/null && { sleep 3; return 1; }
    sleep 2; _i=$((_i+2)); done; return 1; }
kill_group(){ _pg="$1"; [ -n "$_pg" ] && kill -TERM -"$_pg" 2>/dev/null||true; }

# start_server TAG ENVLINE  (ENVLINE is exported into the server child, e.g. "STRATA_LOOP_PREFILL_PASSES=1")
start_server(){ _t="$1"; _env="$2"; SRV_PID=""
  wait_port_free || true
  echo "server env for $_t: [$_env]" | tee -a "$OUT/$_t.envline.log" >&2
  ( case "$_env" in
      "") ;;
      STRATA_LOOP_PREFILL_PASSES=1) export STRATA_LOOP_PREFILL_PASSES=1 ;;
      *) echo "unsupported server env: $_env" >&2; exit 2 ;;
    esac
    setsid "$PY" "$SERVER" --engine strata --config "$OUT/t2.config.json" --port "$PORT" >"$OUT/$_t.server.out" 2>&1 & \
    echo $! > "$OUT/$_t.srvpid" )
  SRV_PID=$(cat "$OUT/$_t.srvpid" 2>/dev/null||echo "")
  wait_health; }
stop_server(){ _t="$1"
  kill_group "$(cat "$OUT/$_t.srvpid" 2>/dev/null||echo 0)"
  for p in $(all_eng) "$(cat "$OUT/$_t.srvpid" 2>/dev/null||echo 0)"; do kill -TERM "$p" 2>/dev/null||true; done
  _i=0; while pgrep -f 'strata --serve' >/dev/null 2>&1 && [ "$_i" -lt 40 ]; do sleep 1; _i=$((_i+1)); done
  wait_port_free || true; }

prompts(){ cat > "$OUT/prompts.jsonl" <<'J'
{"id":"reason","q":"A library's release notes say: A ships before B; C ships after A; D ships before B but after C; E ships right after D. Give the full order A-E, and show the two-step reasoning that pins D and E."}
{"id":"knowledge","q":"In one paragraph, explain why a GPU kernel that is memory-bandwidth-bound keeps its SM clock low while showing high GPU utilization. End with the single metric you would check first."}
{"id":"code","q":"Write a C++17 function `int longest_run(const std::string&)` returning the length of the longest run of equal characters, and a 3-line main that tests it on \"aaabbbccda\" (expect 3) and \"\" (expect 0)."}
{"id":"math","q":"A train leaves at 09:15 going 60 km/h. A second train leaves the same station at 10:00 going 90 km/h on the same line. At what time does the second catch the first? Show the arithmetic and give one final time."}
{"id":"multi","q":"Three boxes are labeled apples, oranges, and mixed, but every label is wrong. You may draw exactly one fruit from one box. Which box do you draw from and how do you relabel all three? Give the decisive reasoning in at most 120 words."}
J
}
capture_text(){ _t="$1"
  if ! start_server "$_t" "$2"; then err "$_t: capture server down"; stop_server "$_t"; return 1; fi
  : > "$OUT/$_t.text"
  while IFS= read -r _line; do
    [ -z "$_line" ] && continue
    _id=$(printf '%s' "$_line" | jq -r .id); _q=$(printf '%s' "$_line" | jq -r .q)
    echo "----- $_id (greedy) -----" >> "$OUT/$_t.text"
    jq -nc --arg m "$MODEL" --arg c "$_q" '{model:$m,messages:[{role:"user",content:$c}],temperature:0,max_tokens:900,stream:false,chat_template_kwargs:{enable_thinking:false}}' \
      | curl -fsS -m 600 -H 'Content-Type: application/json' -d @- "http://127.0.0.1:$PORT/v1/chat/completions" 2>>"$OUT/$_t.text" \
      | jq -r '.choices[0].message.content // "<<ERR>>"' >> "$OUT/$_t.text" 2>>"$OUT/$_t.text"
    echo >> "$OUT/$_t.text"
  done < "$OUT/prompts.jsonl"
  stop_server "$_t"; }

run_speed(){ _t="$1"; _env="$2"
  wait_port_free || true
  case "$_env" in
    "") "$PY" "$BENCH" --config "$OUT/t2.config.json" --tag "$_t" --port "$PORT" \
          --rounds "$ROUNDS" --cells "$CELLS" --out "$OUT" >> "$OUT/$_t.bench.out" 2>&1; _rc=$? ;;
    STRATA_LOOP_PREFILL_PASSES=1) STRATA_LOOP_PREFILL_PASSES=1 "$PY" "$BENCH" --config "$OUT/t2.config.json" --tag "$_t" --port "$PORT" \
          --rounds "$ROUNDS" --cells "$CELLS" --out "$OUT" >> "$OUT/$_t.bench.out" 2>&1; _rc=$? ;;
    *) err "$_t: unsupported bench env [$_env]"; _rc=2 ;;
  esac
  if [ "$_rc" -eq 0 ]; then echo speed-ok;
  else err "$_t: bench failed"; tail -n 8 "$OUT/$_t.bench.out" 2>>"$OUT/errors.log"; echo speed-fail; fi
  wait_port_free || true; }

run_ifeval(){ _t="$1"
  if ! start_server "$_t" "$2"; then err "$_t: ifeval server down"; stop_server "$_t"; echo acc-fail; return; fi
  if "$IFEVAL_PY" "$IFEVAL/run_ifeval.py" --port "$PORT" --model "$MODEL" \
        --limit "$IFEVAL_LIMIT" --out "$OUT/ifeval_$_t.jsonl" >> "$OUT/ifeval_$_t.run.out" 2>&1; then
    "$IFEVAL_PY" "$IFEVAL/run_ifeval.py" --score "$OUT/ifeval_$_t.jsonl" >> "$OUT/ifeval_$_t.run.out" 2>&1 && echo acc-ok || echo acc-score-fail
  else err "$_t: ifeval run failed"; echo acc-fail; fi
  stop_server "$_t"; }

# ---- run (same session, back-to-back: t2 then t2pf1) -----------------------
prompts
log "stopping the live service for the probe window"; ensure_all_down

log "ARM t2 (control: prefill loops)"; \
  SP_T2=$(run_speed t2 ""); capture_text t2 "" || err "t2 text failed"
[ "$QUICK" = 1 ] || AC_T2=$(run_ifeval t2 "")

log "ARM t2pf1 (prefill = pass-0 only)"; \
  SP_PF=$(run_speed t2pf1 "STRATA_LOOP_PREFILL_PASSES=1"); capture_text t2pf1 "STRATA_LOOP_PREFILL_PASSES=1" || err "t2pf1 text failed"
[ "$QUICK" = 1 ] || AC_PF=$(run_ifeval t2pf1 "STRATA_LOOP_PREFILL_PASSES=1")

# ---- compare ----------------------------------------------------------------
"$PY" - "$OUT" "$QUICK" <<'PY'
import json,sys,os
out=sys.argv[1]; quick=sys.argv[2]=="1"
def bench(t):
    p=os.path.join(out,t+".jsonl"); rows=[]
    if os.path.exists(p):
        for l in open(p):
            l=l.strip()
            if not l: continue
            try: rows.append(json.loads(l))
            except: pass
    d={}
    for r in rows:
        k=(r.get("len"),r.get("max_new"))
        d.setdefault(k,{})
        for lab,key in (("prefill","prompt_per_second"),("decode","predicted_per_second")):
            if key in r: d[k][lab]=r[key]
    return d
def pct(a,b):
    try: return 100.0*(b-a)/a
    except: return float("nan")
def sc(t):
    p=os.path.join(out,"ifeval_%s.score.json"%t)
    return json.load(open(p)) if os.path.exists(p) else None
A,B=bench("t2"),bench("t2pf1")
L=["# prefill-no-loop probe (t2 vs t2-prefill-pass-0)","",
   "engine env: STRATA_LOOP_PREFILL_PASSES = (unset) vs 1. Same config, same session.",
   "box noise band +/-5-9%; single round -> <10% is noise.","",
   "| cell (n/g) | metric | t2 | t2pf1 | delta |","|--:|--:|--:|--:|--:|"]
for k in sorted(set(A)|set(B)):
    a,b=A.get(k,{}),B.get(k,{})
    for lab in ("prefill","decode"):
        if lab in a and lab in b:
            L.append("| %dn%g | %s | %.1f | %.1f | %+.1f%% |"%(k[0],k[1],lab,a[lab],b[lab],pct(a[lab],b[lab])))
L.append("")
if not quick:
    sa,sb=sc("t2"),sc("t2pf1")
    if sa and sb:
        L+=["**IFEval** (n=%s)"%sb.get("n"),
            "| metric | t2 | t2pf1 | delta(pp) |","|--:|--:|--:|--:|"]
        for m in ("prompt_strict","inst_strict"):
            if m in sa and m in sb:
                L.append("| %s | %.2f | %.2f | %+.2f |"%(m,sa[m],sb[m],sb[m]-sa[m]))
    else: L.append("_IFEval score unavailable (see %s/ifeval_*.run.out)_"%out)
open(os.path.join(out,"PROBE.md"),"w").write("\n".join(L)+"\n")
print("\n".join(L))
PY

# ---- cleanup: restore live service OR power off ----------------------------
if [ "$POWER_OFF" = 1 ]; then
  log "POWER_OFF=1 -> shutting down"; sudo -n shutdown -P now || err "shutdown failed"
else
  log "restoring live service on :$LIVE_PORT"
  systemctl is-active strata.service >/dev/null 2>&1 || sudo -n systemctl start strata.service 2>>"$OUT/errors.log" \
    || { setsid "$PY" "$SERVER" --engine strata --config "$SRC_CFG" --port "$LIVE_PORT" >/dev/null 2>&1 & }
  log "done. review $OUT/PROBE.md"
fi
