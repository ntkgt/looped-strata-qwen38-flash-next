#!/bin/sh
# =============================================================================
# eval_suite.sh - Looped Qwen3.8-Flash-Next (looped-strata) evaluation.
#
# Runs UNATTENDED and powers the PC off at the end. It stops the live :15100
# Strata (so any OpenCode on it is cut - expected), evaluates the looped fork
# engine across arms BACK-TO-BACK, writes a review, then `sudo shutdown -P now`.
# Launch it detached (run_eval_detached.sh) so it survives OpenCode stopping.
#
#   stock : fork build/strata, no --loop-adapter          (48L control)
#           (the engine rejects --loop-passes 1 with an adapter, so there is no T1)
#   t2    : + --loop-adapter A --loop-passes 2            (64 effective layers)
#   t3    : + --loop-adapter A --loop-passes 3            (80 effective layers)
#
# Metrics: speed via tools/dgx_bench.py (prefill=prompt_per_second,
# decode=predicted_per_second) -> loop-delta.md (T2/T3 vs t1); quality via the
# vendored offline IFEval -> ifeval_<arm>.score.json; greedy reply battery for
# qualitative parity. Read FINAL-REVIEW.md after reboot.
#
# Run:   ./eval_suite.sh                      full + shutdown (POWER_OFF=1 default)
#        POWER_OFF=0 ./eval_suite.sh          no power-off (foreground smoke)
#        CELLS=".." ROUNDS=2 IFEVAL_LIMIT=200 PORT=15199 ./eval_suite.sh
#
# Safety: only `systemctl stop/start strata.service` + `sudo shutdown -P now`;
# the unit file is never edited; live config/env are READ ONLY (we copy + swap exe).
# =============================================================================
set -u

# ---- paths (overridable) ----------------------------------------------------
STR="${STR:?set STR=<your Strata/terminal dir>}"          # proven server.py + venv + tools
SRC_CFG="${SRC_CFG:-$STR/strata-iq4_xs-v31-g.json}"   # live profile (args/env/drafting/gpu)
PY="${PY:-$STR/.venv/bin/python}"
SERVER="$STR/serve/server.py"
BENCH="${BENCH:-$STR/tools/dgx_bench.py}"

LOOP="${LOOP:?set LOOP=<your checkout dir>}"
ENGINE="${ENGINE:-$LOOP/Strata/build/strata}"         # the sm_70 looped fork build
# EXE="" keeps the source config's own exe (PATH_TO_PRODUCTION_STRATA production engine) for a baseline run.
EXE="${EXE-$ENGINE}"
EFFECTIVE_EXE="${EXE:-$(jq -r .exe "$SRC_CFG")}"   # what actually serves (fork for loop, production for baseline)
ADAPTER="${ADAPTER:-$LOOP/looped-adapter/ckpt_final.safetensors}"
ADAPTER_SHA="${ADAPTER_SHA:-021b46c882468bd623b81a887ebd3ed2dcbc4c3a00a53e1ebb3b7c1d21230602}"
IFEVAL="${IFEVAL:?set IFEVAL=<your vendored ifeval dir>}"
IFEVAL_PY="${IFEVAL_PY:-$IFEVAL/venv/bin/python}"

LIVE_PORT="${LIVE_PORT:-15100}"
PORT="${PORT:-15199}"                                  # bench arm port (loopback, no api_key)
ROUNDS="${ROUNDS:-2}"
CELLS="${CELLS:-4096:0:512,16384:0:512,512:0:1024}"    # prefill-heavy + decode-heavy
IFEVAL_LIMIT="${IFEVAL_LIMIT:-200}"                    # fixed paired subset; 541 = full
POWER_OFF="${POWER_OFF:-1}"
MODEL="${MODEL:-qwen3.8-flash-next-unsloth-ud-iq4_xs-v31}"

OUT="${OUT:-$LOOP/bench/loop-$(date +%Y-%m-%d-%H%M)}"
mkdir -p "$OUT"; export OUT
log(){ printf '\n=== [%s] %s ===\n' "$(date +%H:%M:%S)" "$*"; }
# NOTE: err + informational echoes go to STDERR, never stdout, so the command
# substitutions that capture machine tokens ($_sp=$(run_speed), $_ac=$(run_ifeval))
# are not polluted. The detached launcher redirects 2>&1, so stderr still lands in the log.
err(){ echo "ERR: $*" >>"$OUT/errors.log"; echo "ERR: $*" >&2; }
OVERALL=ok

# ---- preconditions (read-only, fail early, no shutdown) ---------------------
for f in "$SRC_CFG" "$SERVER" "$BENCH" "$ADAPTER" "$IFEVAL/run_ifeval.py"; do
  [ -f "$f" ] || { echo "missing: $f" >&2; exit 2; }
done
command -v jq >/dev/null 2>&1 || { echo "jq required" >&2; exit 2; }
if [ -n "$EXE" ]; then [ -x "$EXE" ] || { echo "engine not executable: $EXE" >&2; exit 2; }; fi
h=$(sha256sum "$ADAPTER" | cut -d' ' -f1)
[ "$h" = "$ADAPTER_SHA" ] || { echo "adapter SHA mismatch: $h" >&2; exit 2; }
echo "adapter SHA ok ($h). engine: $EFFECTIVE_EXE"

# ---- IFEval scorer deps (nltk punkt_tab/punkt) ------------------------------
# The vendored scorer calls nltk.word_tokenize -> needs punkt_tab (and punkt).
# Without them the --score step crashes with LookupError and the quality column
# silently vanishes (seen in baseline-2026-12-02-2339). Verify, best-effort fix.
"$IFEVAL_PY" - <<'PY' >/dev/null 2>>"$OUT/preflight.log" || err "IFEval deps (nltk punkt_tab/punkt) unavailable - quality scoring will fail (see preflight.log)"
import os,sys,nltk
dest=os.path.expanduser("~/nltk_data")
def have(p):
    try:
        nltk.data.find("tokenizers/"+p); return True
    except Exception:
        return False
for p in ("punkt_tab","punkt"):
    if not have(p):
        try: nltk.download(p, download_dir=dest, quiet=True)
        except Exception as e: print(p,"download error",e,file=sys.stderr)
sys.exit(0 if all(have(p) for p in ("punkt_tab","punkt")) else 1)
PY

# system snapshot for later review
{
  echo "date: $(date -Is)"
  _eff="$EFFECTIVE_EXE"; echo "engine: $_eff"; "$_eff" --version 2>/dev/null | head -1
  echo "--- free ---"; free -h
  echo "--- gpu ---"; nvidia-smi --query-gpu=index,name,power.limit,clocks.sm --format=csv 2>/dev/null
  echo "--- src cfg exe (read-only source) ---"; jq -r .exe "$SRC_CFG"
} > "$OUT/system.txt" 2>&1

# ---- arm configs (jq: only exe + user_args differ; api_key dropped) ---------
# baseline run (PATH_TO_PRODUCTION_STRATA production engine): set EXE="" ARMS="stock"
# NOTE: the fork engine REJECTS --loop-passes 1 ("must be >= 2"), so there is no
# "T1" arm; the within-loop control is the fork 'stock' arm (adapter off).
ARMS="${ARMS:-stock t2 t3}"
gen_cfg(){  # tag  loop_user_args_json
  _tag="$1"; _a="$2"
  jq -c --arg a "$_a" --arg x "$EXE" --argjson port "$PORT" --arg log "$OUT/$_tag.engine.log" \
     'del(.api_key) | .port=$port | .log=$log
      | (if $x == "" then . else .exe = $x end)
      | .user_args = (((.user_args) // []) + ($a|fromjson))' \
     "$SRC_CFG" > "$OUT/$_tag.config.json"
}
gen_cfg stock '[]'
gen_cfg t2    "[\"--loop-adapter\",\"$ADAPTER\",\"--loop-passes\",\"2\"]"
gen_cfg t3    "[\"--loop-adapter\",\"$ADAPTER\",\"--loop-passes\",\"3\"]"
echo "arm configs -> $OUT/*.config.json  arms=$ARMS exe=${EXE:-<source>}"

# ---- helpers (proven from ab_v23_speed.sh) ----------------------------------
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
  sleep 5; echo "down. VRAM: $(nvidia-smi --query-gpu=memory.used --format=csv,noheader | paste -sd' ')" >&2
}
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
rec_effective(){ _t="$1"; grep -a "engine started:" "$OUT/$_t.engine.log" 2>/dev/null|tail -1 \
    | tr '\0' ' ' > "$OUT/$_t.effective.cmdline" 2>/dev/null || true; }

start_server(){ _t="$1"; _cfg="$2"; SRV_PID=""
  wait_port_free || true
  ( setsid "$PY" "$SERVER" --engine strata --config "$_cfg" --port "$PORT" >"$OUT/$_t.server.out" 2>&1 & \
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
capture_text(){ _t="$1"; _cfg="$2"
  if ! start_server "$_t" "$_cfg"; then err "$_t: capture server down"; rec_effective "$_t"; stop_server "$_t"; return 1; fi
  rec_effective "$_t"; : > "$OUT/$_t.text"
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

run_speed(){ _t="$1"
  wait_port_free || true
  if "$PY" "$BENCH" --config "$OUT/$_t.config.json" --tag "$_t" --port "$PORT" \
        --rounds "$ROUNDS" --cells "$CELLS" --out "$OUT" >> "$OUT/$_t.bench.out" 2>&1; then echo speed-ok
  else err "$_t: bench attempt 1 failed (dgx_bench rc!=0) - last lines:"; tail -n 8 "$OUT/$_t.bench.out" 2>/dev/null >>"$OUT/errors.log"; tail -n 4 "$OUT/$_t.bench.out" 2>/dev/null >&2
       ensure_all_down; wait_port_free||true
       if "$PY" "$BENCH" --config "$OUT/$_t.config.json" --tag "$_t" --port "$PORT" \
             --rounds "$ROUNDS" --cells "$CELLS" --out "$OUT" >> "$OUT/$_t.bench.out" 2>&1; then echo speed-ok
       else err "$_t: bench FAILED after retry - last lines:"; tail -n 8 "$OUT/$_t.bench.out" 2>/dev/null >>"$OUT/errors.log"; echo speed-fail; fi; fi
  wait_port_free || true; }

run_ifeval(){ _t="$1"; _cfg="$2"
  if ! start_server "$_t" "$_cfg"; then err "$_t: ifeval server down"; stop_server "$_t"; echo acc-fail; return; fi
  if "$IFEVAL_PY" "$IFEVAL/run_ifeval.py" --port "$PORT" --model "$MODEL" \
        --limit "$IFEVAL_LIMIT" --out "$OUT/ifeval_$_t.jsonl" >> "$OUT/ifeval_$_t.run.out" 2>&1; then
    "$IFEVAL_PY" "$IFEVAL/run_ifeval.py" --score "$OUT/ifeval_$_t.jsonl" >> "$OUT/ifeval_$_t.run.out" 2>&1 && echo acc-ok || echo acc-score-fail
  else err "$_t: ifeval run failed"; echo acc-fail; fi
  stop_server "$_t"; }

# ---- run --------------------------------------------------------------------
ARM_STATUS=""
log "stopping the live service for the eval window"; ensure_all_down; prompts
for _t in $ARMS; do
  _sp=$(run_speed "$_t"); _tx=text-fail
  capture_text "$_t" "$OUT/$_t.config.json" && _tx=text-ok || err "$_t: text capture failed"
  _ac=$(run_ifeval "$_t" "$OUT/$_t.config.json")
  [ "$_sp" = speed-ok ] && [ "$_tx" = text-ok ] || OVERALL=partial
  [ "$_ac" = acc-ok ] || OVERALL=partial
  ARM_STATUS="$ARM_STATUS $_t=$_sp/$_tx/$_ac"
  log "ARM $_t done: $_sp/$_tx/$_ac"
done

# ---- aggregate --------------------------------------------------------------
log "aggregating results"
"$PY" - "$OUT" "$ARMS" <<'PY'
import json,os,csv,statistics,sys
out=sys.argv[1]; arms=sys.argv[2].split()
rows=[]
for a in arms:
    p=os.path.join(out,f"{a}.jsonl")
    if not os.path.exists(p): continue
    for line in open(p):
        line=line.strip()
        if not line: continue
        try: rows.append(json.loads(line))
        except Exception: pass
def med(rs,k):
    v=[r[k] for r in rs if r.get(k)]; return round(statistics.median(v),1) if v else None
cells=sorted({(r["len"],r["temp"],r["max_new"]) for r in rows})
with open(os.path.join(out,"results.csv"),"w",newline="") as f:
    w=csv.writer(f); w.writerow(["arm","cell","n","prefill_tok_s","decode_tok_s","ttft_s","wall_s"])
    for a in arms:
        for (l,t,mx) in cells:
            sel=[r for r in rows if r["arm"]==a and r["len"]==l and r["temp"]==t and r["max_new"]==mx and not r.get("cache_n")]
            if not sel: continue
            w.writerow([a,f"{l}T{t}n{mx}",len(sel),med(sel,"prompt_per_second"),med(sel,"predicted_per_second"),
                        med(sel,"ttft_s"),med(sel,"wall_s")])
def val(a,l,mx,k):
    sel=[r for r in rows if r["arm"]==a and r["len"]==l and r["max_new"]==mx and r.get(k) and not r.get("cache_n")]
    return med(sel,k)
# headline: looped (t2/t3) vs the within-loop control (T1 if present else fork stock)
ctrl = "t1" if "t1" in arms else ("stock" if "stock" in arms else None)
looped = [x for x in ("t2","t3") if x in arms]
if ctrl and looped:
    lines=[f"# Looped-Strata speed - delta vs {ctrl} (control)","","| cell | metric | {} | T=2 | Δ% | T=3 | Δ% |".format(ctrl),"|---|---:|---:|---:|---:|---:|---:|"]
    for (l,t,mx) in cells:
        for k,lab in (("predicted_per_second","decode"),("prompt_per_second","prefill")):
            c=val(ctrl,l,mx,k); d2=val("t2",l,mx,k); d3=val("t3",l,mx,k)
            p2=f"{(d2/c-1)*100:+.1f}%" if c and d2 else "n/a"
            p3=f"{(d3/c-1)*100:+.1f}%" if c and d3 else "n/a"
            lines.append(f"| {l}T{t}n{mx} | {lab} tok/s | {c} | {d2} | {p2} | {d3} | {p3} |")
else:
    lines=["# Looped-Strata speed","","_no control (stock) arm - production reference only; compare.py joins the loop run._","",
            "| cell | arm | decode tok/s | prefill tok/s |","|---|---|---:|---:|"]
    for (l,t,mx) in cells:
        for a in arms:
            d=val(a,l,mx,"predicted_per_second"); p=val(a,l,mx,"prompt_per_second")
            if d or p: lines.append(f"| {l}T{t}n{mx} | {a} | {d} | {p} |")
# IFEval accuracy table
ifl=["","## IFEval (offline, strict) - `IFEVAL_LIMIT` paired subset","", "| arm | prompt_strict % | inst_strict % |","|---|---:|---:|"]
for a in arms:
    sp=os.path.join(out,f"ifeval_{a}.score.json")
    if os.path.exists(sp):
        j=json.load(open(sp)); ifl.append(f"| {a} | {j.get('prompt_strict')} | {j.get('inst_strict')} |")
    else: ifl.append(f"| {a} | (none) | (none) |")
open(os.path.join(out,"loop-delta.md"),"w").write("\n".join(lines+ifl)+"\n")
print("\n".join(lines+ifl))
PY

# integrity: each arm's started engine must carry its exact --loop-* flags
log "integrity checks"
{
  FLOOR=$( [ -f "$OUT/stock.text" ] && [ -f "$OUT/t1.text" ] && diff "$OUT/stock.text" "$OUT/t1.text" | grep -c '^[<>]' || echo NA )
  echo "# greedy floor (stock vs t1) = $FLOOR  (T=1 should equal stock; expect small/0)"
  echo "# run-to-run decode noise on this box is +/-5-9% per cell (see the tuning harness BACKLOG 9)."
  for _t in $ARMS; do
    _ec="$OUT/$_t.effective.cmdline"; printf '# %-6s ' "$_t"
    case "$_t" in
      stock) grep -q -- '--loop-adapter' "$_ec" 2>/dev/null && echo "loop-adapter PRESENT (WRONG for stock)" || echo "no --loop-adapter (OK)";;
      t1)  grep -q -- '--loop-passes 1' "$_ec" 2>/dev/null && echo "--loop-passes 1 YES" || echo "MISSING --loop-passes 1";;
      t2)  grep -q -- '--loop-passes 2' "$_ec" 2>/dev/null && echo "--loop-passes 2 YES" || echo "MISSING --loop-passes 2";;
      t3)  grep -q -- '--loop-passes 3' "$_ec" 2>/dev/null && echo "--loop-passes 3 YES" || echo "MISSING --loop-passes 3";;
    esac
    grep -aq 'loop adapter loaded' "$OUT/$_t.engine.log" 2>/dev/null && printf '# %-6s engine said: loop adapter loaded (T)\n' "$_t" || { [ "$_t" = stock ] || printf '# %-6s WARN: no "loop adapter loaded" line\n' "$_t"; }
  done
} > "$OUT/checks.txt" 2>&1

# ---- FINAL-REVIEW.md --------------------------------------------------------
log "writing FINAL-REVIEW.md"
{ echo "# Looped-Strata evaluation - FINAL REVIEW"
  echo; echo "- out: $OUT  overall=$OVERALL"; echo "- arms:$ARM_STATUS"
  echo "- system: system.txt | per-arm cmdline: <arm>.effective.cmdline | raw: <arm>.jsonl"
  echo "- speed: results.csv + loop-delta.md (T2/T3 vs t1 control, V100 single-card peer tier)"
  echo "- quality: ifeval_<arm>.score.json | greedy replies: <arm>.text | integrity: checks.txt"
  echo "- adapter: $ADAPTER (SHA-verified) | engine: $EFFECTIVE_EXE$([ -n "$EXE" ] || echo '  (baseline = production engine, EXE unset)')"
  echo; echo "## Interpretation"
  echo " - loop-delta.md decode/prefill Δ% vs t1 = the recurrent-depth cost on V100 (direction check vs the 3090 card's ~-31%)."
  echo " - IFEval table = bounded no-regression check. stock==t1 confirms 'exact stock T=1'."
  echo " - HF's LiveCodeBench/GPQA/AIME (+8/+20pp) need the 64k code sandbox on H200 - NOT measured here (see EVAL_PLAN.md section 2/8)."
  echo; echo "## loop-delta (T2/T3 vs T1)"; cat "$OUT/loop-delta.md" 2>/dev/null
  echo; echo "## integrity"; cat "$OUT/checks.txt" 2>/dev/null
} > "$OUT/FINAL-REVIEW.md" 2>/dev/null

log "eval done: overall=$OVERALL arms:$ARM_STATUS"; echo "Read: $OUT/FINAL-REVIEW.md"

# ---- power off (unattended) -------------------------------------------------
if [ "$POWER_OFF" = "1" ]; then
  sync
  echo ">>> shutdown -P now in 30s (abort: sudo shutdown -c in another terminal)"
  _i=30; while [ "$_i" -gt 0 ]; do printf '  %02d..\r' "$_i"; sleep 1; _i=$((_i-1)); done; echo
  sudo -n shutdown -P now || shutdown -P now
else
  echo "POWER_OFF=0 : restoring live service on :$LIVE_PORT"
  if ! systemctl is-active strata.service >/dev/null 2>&1; then
    sudo -n systemctl start strata.service 2>/dev/null || \
      { setsid "$PY" "$SERVER" --engine strata --config "$SRC_CFG" --port "$LIVE_PORT" >/dev/null 2>&1 & }
  fi
fi
exit 0
