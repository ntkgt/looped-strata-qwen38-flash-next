#!/bin/sh
# =============================================================================
# perf_t2.sh - SHORT, single-stream performance probe for the Looped T=2 arm.
#   max-context is kept at the production value (262144) - NOT reduced.
#
# WHY: on this 2x V100 box the loop arm pays ~-33% decode tok/s. the tuning harness's
# BACKLOG shows the STOCK knobs are exhausted and `--layer-split` is dead on V100,
# and the box noise band is +/-5-9%. The loop penalty is STRUCTURAL (recurrent
# compute), so this probe only tests the knobs that could plausibly still help the
# LOOP arm single-stream at fixed context: deeper MTP/suffix speculation, and a
# lower --draft-conf (accept more draft tokens per verify step). Expect small /
# within-noise results; the real levers (upstream "loop-only-while-thinking" +
# engine update, or --batch concurrency for aggregate throughput) need an engine
# rebuild / a concurrent client and are documented, not benched here.
#
#   base : current T=2 launch (production SRC_CFG + DFlash2/MTP/peer 2-GPU)
#   spec : base + --spec 8 --suffix-draft 6 --mtp-max-t 8   (wider verify window)
#   conf : base + --draft-conf 0.30 in place (was 0.45; accept more per step)
#
# SPEED-ONLY. Restores the live service after (no shutdown by default).
#
#   DRY=1 ./perf_t2.sh          print configs + plan + ETA (no GPU)   <- inspect first
#   ./perf_t2.sh                run default variants
#   VARIANTS="base spec" ROUNDS=1 CELLS="2048:0:256,16384:0:256" ./perf_t2.sh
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
LIVE_PORT="${LIVE_PORT:-15100}"; PORT="${PORT:-15199}"
DRY="${DRY:-0}"; POWER_OFF="${POWER_OFF:-0}"
VARIANTS="${VARIANTS:-base spec conf}"
ROUNDS="${ROUNDS:-1}"                       # 1 = fast but single-shot (<±10% = noise). 3+ = provable but slower.
CELLS="${CELLS:-2048:0:256,16384:0:256,4096:0:1024}"
OPT_SPEC="${OPT_SPEC:-8}"; OPT_CONF="${OPT_CONF:-0.30}"
OUT="${OUT:-$LOOP/bench/perf-t2-$(date +%Y-%m-%d-%H%M)}"; mkdir -p "$OUT"; export OUT
log(){ printf '\n=== [%s] %s ===\n' "$(date +%H:%M:%S)" "$*"; }
err(){ echo "ERR: $*" >>"$OUT/errors.log"; echo "ERR: $*" >&2; }

for f in "$SRC_CFG" "$SERVER" "$BENCH" "$ADAPTER"; do [ -f "$f" ] || { echo "missing: $f" >&2; exit 2; }; done
command -v jq >/dev/null 2>&1 || { echo "jq required" >&2; exit 2; }
[ -x "$ENGINE" ] || { echo "engine not executable: $ENGINE" >&2; exit 2; }
h=$(sha256sum "$ADAPTER"|cut -d' ' -f1); [ "$h" = "$ADAPTER_SHA" ] || { echo "adapter SHA mismatch: $h" >&2; exit 2; }

all_srv(){ pgrep -f "serve/server.py" 2>/dev/null|tr '\n' ' '||true; }
all_eng(){ pgrep -f "strata --serve" 2>/dev/null|tr '\n' ' '||true; }
all_vis(){ pgrep -f "strata-vision" 2>/dev/null|tr '\n' ' '||true; }
ensure_all_down(){
  if systemctl is-active strata.service >/dev/null 2>&1; then echo "systemctl stop strata.service"; sudo -n systemctl stop strata.service 2>>"$OUT/errors.log"||err "cannot stop unit"; fi
  for p in $(all_srv) $(all_eng) $(all_vis); do kill -TERM "$p" 2>/dev/null||true; done
  _i=0; while ss -ltn "( sport = :$LIVE_PORT )" 2>/dev/null|grep -q LISTEN && [ "$_i" -lt 90 ]; do sleep 1; _i=$((_i+1)); done
  _i=0; while pgrep -f 'strata --serve' >/dev/null 2>&1 && [ "$_i" -lt 40 ]; do sleep 1; _i=$((_i+1)); done
  sleep 3; echo "down. VRAM: $(nvidia-smi --query-gpu=memory.used --format=csv,noheader|paste -sd' ')"; }
wait_port_free(){ _i=0
  while ss -ltn "( sport = :$PORT )" 2>/dev/null|grep -q LISTEN; do
    for p in $(ss -ltnp "( sport = :$PORT )" 2>/dev/null|grep -oE 'pid=[0-9]+'|cut -d= -f2|sort -u); do kill -TERM "$p" 2>/dev/null||true; done
    for p in $(all_srv) $(all_eng) $(all_vis); do kill -TERM "$p" 2>/dev/null||true; done
    _i=$((_i+1)); [ "$_i" -gt 60 ] && { err "port $PORT still bound"; return 1; }; sleep 1
  done; return 0; }

# ---- build variant configs (max-context UNTOUCHED; flags rewritten IN PLACE) --
log "writing configs -> $OUT/<variant>.config.json  variants='$VARIANTS'"
"$PY" - "$SRC_CFG" "$OUT" "$ENGINE" "$ADAPTER" "$PORT" "$VARIANTS" "$OPT_SPEC" "$OPT_CONF" <<'PY'
import json,sys
src,out,eng,adp,port,var,optspe,opconf=sys.argv[1:9]
cfg=json.load(open(src)); cfg.pop("api_key",None); cfg["exe"]=eng; cfg["port"]=int(port)
def rw(lst,flag,val):                       # rewrite a flag's value IN PLACE (append-dupes are dropped by server)
    for i,t in enumerate(lst):
        if t==flag and i+1<len(lst): lst[i+1]=str(val); return True
    return False
def build(v):
    c=json.loads(json.dumps(cfg)); c["log"]=f"{out}/{v}.engine.log"
    c["args"]=list(c.get("args") or []); c["user_args"]=list(c.get("user_args") or [])+["--loop-adapter",adp,"--loop-passes","2"]
    if v=="spec":
        for k in ("args","user_args"): rw(c[k],"--spec",optspe)
        for fl in ("--suffix-draft","--mtp-max-t"):
            if not any(t==fl for t in c["user_args"]+c["args"]): c["user_args"]+= [fl,"6" if fl=="--suffix-draft" else optspe]
    if v=="conf":
        for k in ("args","user_args"): rw(c[k],"--draft-conf",opconf)
    json.dump(c,open(f"{out}/{v}.config.json","w"),indent=1)
    a=c["args"]+c["user_args"]; d={}
    for i,t in enumerate(a):
        if t.startswith("--") and i+1<len(a) and not a[i+1].startswith("--"): d[t]=a[i+1]
    print(f"{v:5s} maxctx={d.get('--max-context')} spec={d.get('--spec')} draft-conf={d.get('--draft-conf')} suffix-draft={d.get('--suffix-draft')} mtp-max-t={d.get('--mtp-max-t')}")
for v in var.split(): build(v)
PY

if [ "$DRY" = "1" ]; then
  log "DRY RUN - no engine start, no bench, no systemctl change, no shutdown."
  echo "  out:$OUT  cells:$CELLS  rounds=$ROUNDS  max-context: UNCHANGED (production)"
  echo "  variants: $VARIANTS  (single-stream only; --batch concurrency is NOT exercised by dgx_bench)"
  echo "  ETA: dgx_bench reloads the engine per round. per variant ~ 2-4 min x rounds; $VARIANTS ->"
  echo "       ROUNDS=1 ~ 8-14 min, <=20 min worst case (cold page cache after reboot); + live restore ~2 min."
  echo "  NOTE: box noise band is +/-5-9% (BACKLOG 9); with ROUNDS=1 read <±10% as noise. Use ROUNDS=3 to make <8% deltas provable."
  exit 0
fi

log "stopping the live service for the window"; ensure_all_down
for _v in $VARIANTS; do
  wait_port_free||true; log "BENCH $_v"
  if "$PY" "$BENCH" --config "$OUT/$_v.config.json" --tag "$_v" --port "$PORT" --rounds "$ROUNDS" --cells "$CELLS" --out "$OUT" >> "$OUT/$_v.bench.out" 2>&1; then echo "  $_v ok"; else err "$_v bench failed:"; tail -n 8 "$OUT/$_v.bench.out" 2>/dev/null|tee -a "$OUT/errors.log" >&2; fi
  wait_port_free||true
done

log "aggregating -> $OUT/PERF-T2.md"
"$PY" - "$OUT" "$VARIANTS" "$ROUNDS" <<'PY'
import json,os,statistics,sys
out,var,rounds=sys.argv[1],sys.argv[2].split(),int(sys.argv[3])
def rows(t):
    p=os.path.join(out,f"{t}.jsonl"); r=[]
    if os.path.exists(p):
        for l in open(p):
            l=l.strip()
            if l:
                try: r.append(json.loads(l))
                except: pass
    return [x for x in r if not x.get("cache_n")]
def med(rs,k):
    v=[x[k] for x in rs if x.get(k)]; return round(statistics.median(v),1) if v else None
R={v:rows(v) for v in var}; B=R.get("base",[])
cells=sorted({(x["len"],x["max_new"]) for x in B+sum([R[v] for v in var],[])})
def pick(rs,l,mx,k):
    s=[x for x in rs if x["len"]==l and x["max_new"]==mx and x.get(k)]; return med(s,k)
nv=[v for v in var if v!="base"]
L=["# Looped T=2 performance probe (max-context=262144 kept)","#",
   f"- variants: {var}  rounds={rounds}  box noise band +/-5-9%; single round -> <±10% is noise.","",
   "| cell | metric | base | "+" | ".join(nv)+" |",
   "|---|---|---:|"+"---:|"*len(nv)]
for (l,mx) in cells:
    for k,lab in (("predicted_per_second","decode"),("prompt_per_second","prefill")):
        base=pick(B,l,mx,k)
        cells_row=[f"{pick(R[v],l,mx,k)}" for v in var if v!="base"]
        deltas=[]
        for v in var:
            if v=="base": continue
            d=pick(R[v],l,mx,k); deltas.append(f"{(d/base-1)*100:+.1f}%" if base and d else "n/a")
        L.append(f"| {l}n{mx} | {lab} | {base} | "+" | ".join(cells_row)+" |")
        L.append(f"|  | Δ% vs base |  | "+" | ".join(deltas)+" |")
open(os.path.join(out,"PERF-T2.md"),"w").write("\n".join(L)+"\n"); print("\n".join(L))
PY

if [ "$POWER_OFF" = "1" ]; then
  log "shutdown -P now in 15s"; sync; _i=15; while [ "$_i" -gt 0 ]; do printf '  %02d..\r' "$_i"; sleep 1; _i=$((_i-1)); done; echo; sudo -n shutdown -P now||shutdown -P now
else
  log "restoring live service on :$LIVE_PORT"; systemctl is-active strata.service >/dev/null 2>&1 || sudo -n systemctl start strata.service 2>/dev/null || { setsid "$PY" "$SERVER" --engine strata --config "$SRC_CFG" --port "$LIVE_PORT" >/dev/null 2>&1 & }
fi
log "done. read: $OUT/PERF-T2.md"; exit 0
