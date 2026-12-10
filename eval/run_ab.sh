#!/usr/bin/sh
# =============================================================================
# run_ab.sh - autonomous A+B loop-performance run, then ANALYSIS, then power off.
#
#   B = concurrent aggregate throughput of the CURRENT looped T=2 engine (0.1.70)
#       with --batch/--slots (does looped T=2 scale by concurrency on this box?).
#   A = build upstream v0.2.28 (loop is now an official add-on) and measure loop T=2
#       single-stream vs the current 0.1.70 (is upstream loop faster? does it load?).
#
# Everything lives under the project dir. Stops the live service on :15100 for the
# whole window (this WILL drop the OpenCode backend - expected). No `set -e`: every
# section is guarded so we ALWAYS reach ANALYSIS + shutdown at the end.
#
#   DRY=1 ./run_ab.sh        plan + safe checks + ETA only (no GPU, no shutdown)
#   ./run_ab.sh              full run, ends with `shutdown -P now`
#   SHUTDOWN=0 ./run_ab.sh   full run but leave the box on (for debugging)
# =============================================================================
set -u
PROJ="${PROJ:?set PROJ=<your checkout dir>}"
STR="${STR:?set STR=<your Strata/terminal dir>}"
SRC_CFG="${SRC_CFG:-$STR/strata-iq4_xs-v31-g.json}"
PY="${PY:-$STR/.venv/bin/python}"; SERVER="$STR/serve/server.py"; BENCH="$STR/tools/dgx_bench.py"
LOOP_ENGINE="${LOOP_ENGINE:-$PROJ/Strata/build/strata}"
ADAPTER="${ADAPTER:-$PROJ/looped-adapter/ckpt_final.safetensors}"
ADAPTER_SHA="021b46c882468bd623b81a887ebd3ed2dcbc4c3a00a53e1ebb3b7c1d21230602"
A_URL="${A_URL:-https://github.com/Niko1221/Strata.git}"; A_REF="${A_REF:-v0.2.28}"
A_DIR="${A_DIR:-$PROJ/Strata-v0228}"; A_ENG="${A_ENG:-$A_DIR/build-cuda12/strata}"
NVCC="${NVCC:-nvcc}"; GXX="${GXX:-g++}"
LIVE_PORT="${LIVE_PORT:-15100}"; PORT="${PORT:-15199}"
DRY="${DRY:-0}"; SHUTDOWN="${SHUTDOWN:-1}"; J="${J:-12}"
READY_TIMEOUT="${READY_TIMEOUT:-600}"; CLONE_TIMEOUT="${CLONE_TIMEOUT:-1500}"; BUILD_TIMEOUT="${BUILD_TIMEOUT:-5400}"
B_CONC="${B_CONC:-1,2,4}"; B_MAXTOK="${B_MAXTOK:-256}"; B_PROMPTW="${B_PROMPTW:-300}"
A_CELLS="${A_CELLS:-2048:0:256,16384:0:256,4096:0:1024}"; A_ROUNDS="${A_ROUNDS:-1}"
OUT="${OUT:-$PROJ/bench/a-b-$(date +%Y-%m-%d-%H%M)}"; mkdir -p "$OUT"; export OUT SRC_CFG ADAPTER
log(){ printf '\n=== [%s] %s ===\n' "$(date +%H:%M:%S)" "$*"; }
err(){ echo "ERR: $*" | tee -a "$OUT/errors.log" >&2; }
vram(){ nvidia-smi --query-gpu=memory.used --format=csv,noheader 2>/dev/null | paste -sd' '; }
probe(){ "$PY" - "$PORT" <<'PY' 2>/dev/null
import sys,urllib.request
try: urllib.request.urlopen(f"http://127.0.0.1:{sys.argv[1]}/v1/models",timeout=5).read(); sys.exit(0)
except Exception: sys.exit(1)
PY
}

# ---------- safe preflight (no GPU, no service change) ----------
log "preflight -> $OUT"
for f in "$SRC_CFG" "$SERVER" "$BENCH" "$ADAPTER" "$LOOP_ENGINE" "$PY"; do [ -e "$f" ] || { err "missing $f"; DRY=2; }; done
[ -x "$A_ENG" ] && log "A engine already built: $A_ENG"
command -v cmake >/dev/null 2>&1 || { err "no cmake"; DRY=2; }
[ -x "$NVCC" ] || { err "no nvcc at $NVCC"; DRY=2; }
h=$(sha256sum "$ADAPTER" 2>/dev/null|cut -d' ' -f1); [ "$h" = "$ADAPTER_SHA" ] || { err "ADAPTER SHA mismatch: $h"; DRY=2; }
{ echo "date: $(date '+%F %T')"; echo "host: $(uname -a)";
  echo "loop engine: $("$LOOP_ENGINE" --version 2>&1|head -1)"; echo "nvcc: $("$NVCC" --version 2>&1|tail -1)";
  echo "gpu: $(nvidia-smi --query-gpu=name,memory.total --format=csv,noheader|paste -sd'; ')";
  echo "vram now: $(vram)"; echo "disk: $(df -h .|tail -1)";
  echo "live service: $(systemctl is-active strata.service 2>&1)  cores: $(nproc)"; } >"$OUT/VERSIONS.txt"
cat "$OUT/VERSIONS.txt"

# ---- configs for B and A (uses mkcfg; max-context untouched) ----
mk(){ "$PY" "$PROJ/eval/mkcfg.py" --out "$OUT" "$@"; }
mk --tag b_base   --engine "$LOOP_ENGINE" --loop 2 || err "mk b_base"
mk --tag b_batch2 --engine "$LOOP_ENGINE" --loop 2 --batch 2 || err "mk b_batch2"
mk --tag b_batch4 --engine "$LOOP_ENGINE" --loop 2 --batch 4 || err "mk b_batch4"

if [ "$DRY" != "0" ]; then
  log "DRY (=$DRY) - plan only. NOTHING stopped, NOTHING built, NO shutdown."
  cat <<EOF

PLAN
  PHASE B  (current loop engine 0.1.70, concurrency sweep, aggregate tok/s):
    b_base(loop,no-batch)  -> C=$B_CONC
    b_batch2(loop,--batch 2/slots 2) -> C=$B_CONC   [VRAM probe; 30/32GB already used -> OOM likely]
    b_batch4(loop,--batch 4/slots 4) -> C=$B_CONC   [higher risk of load OOM]
    each = server load ~60-90s + $B_CONC concurrency runs; failures recorded, run continues.
  PHASE A  (build upstream $A_REF then bench):
    clone $A_URL@$A_REF (timeout ${CLONE_TIMEOUT}s, recursive) -> $A_DIR
    build: cmake -S engine -B build-cuda12 -DCUDA_ARCH=70;75 STRATA_ENABLE_CUDA=ON ... (nvcc cuda-12.8, g++-13) + strata target -j$J  (~40 min, timeout ${BUILD_TIMEOUT}s)
    static compat: grep loop/per-request loop control -> A_PREP.md ; $A_ENG --help loop/batch -> A_FLAGS.txt
    perf: ref_0170 vs a_0228 loop T=2 single-stream (cells $A_CELLS rounds $A_ROUNDS). protocol mismatch -> arm skipped, recorded.
  AGGREGATE -> $OUT/ANALYSIS.md (A build/compat, A perf decode Δ, B throughput verdict, 'A+T=2' recommendation)
  THEN power off (SHUTDOWN=$SHUTDOWN)

ETA: B ~10-20 min ; A ~50-70 min (clone+~40 min build+perf) ; TOTAL ~60-95 min, then shutdown.
     (worst case if A build is slow/first-page-cache: up to ~2h)
EOF
  exit 0
fi

# ================= LIVE-GOING PATH =================
allp(){ pgrep -f "serve/server.py|strata --serve|strata-vision" 2>/dev/null|tr '\n' ' '||true; }
ensure_all_down(){
  systemctl is-active strata.service >/dev/null 2>&1 && sudo -n systemctl stop strata.service 2>>"$OUT/errors.log"||true
  for p in $(allp); do kill -TERM "$p" 2>/dev/null||true; done
  _i=0; while ss -ltn "( sport = :$LIVE_PORT or sport = :$PORT )" 2>/dev/null|grep -q LISTEN && [ "$_i" -lt 90 ]; do sleep 1; _i=$((_i+1)); done
  sleep 3; log "down. vram: $(vram)"; }
free_port(){ _i=0; while ss -ltn "( sport = :$PORT )" 2>/dev/null|grep -q LISTEN && [ "$_i" -lt 60 ]; do
  for p in $(ss -ltnp "( sport = :$PORT )" 2>/dev/null|grep -oE 'pid=[0-9]+'|cut -d= -f2|sort -u); do kill -TERM "$p" 2>/dev/null||true; done; sleep 1; _i=$((_i+1)); done; sleep 3; }

log "stopping live service for the window"; ensure_all_down

# ---------- PHASE B: concurrency sweep on current loop engine ----------
run_b(){ tag="$1"; conc="$2"; free_port
  log "B $tag: launching server (batch cfg)"
  "$PY" "$SERVER" --engine strata --config "$OUT/$tag.config.json" --port "$PORT" >>"$OUT/$tag.server.log" 2>&1 & spid=$!
  _i=0; while [ "$_i" -lt "$READY_TIMEOUT" ]; do kill -0 $spid 2>/dev/null||{ log "B $tag: server DIED (load fail/OOM?) see $tag.server.log"; return 1; }; probe && break; sleep 3; _i=$((_i+3)); done
  if [ "$_i" -ge "$READY_TIMEOUT" ]; then log "B $tag: NOT READY in ${READY_TIMEOUT}s (likely load OOM)"; kill -TERM $spid 2>/dev/null||true; return 1; fi
  log "B $tag: ready. vram $(vram)"; 
  "$PY" "$PROJ/eval/bench_concurrent.py" --port "$PORT" --concurrency "$conc" --max-tokens "$B_MAXTOK" --prompt-words "$B_PROMPTW" --timeout "${B_TIMEOUT:-480}" --tag "$tag" --out "$OUT" 2>&1|tee -a "$OUT/$tag.load.log" || err "$tag load err"
  log "B $tag: vram after load $(vram)"; kill -TERM $spid 2>/dev/null||true; sleep 5; free_port; }
log "PHASE B"; run_b b_base   "$B_CONC" || true; run_b b_batch2 "$B_CONC" || true; run_b b_batch4 "$B_CONC" || true
ensure_all_down

# ---------- PHASE A: build upstream v0.2.28 ----------
log "PHASE A: clone $A_REF"
if [ ! -d "$A_DIR/engine" ]; then
  timeout "$CLONE_TIMEOUT" git clone --depth 1 --branch "$A_REF" --recurse-submodules "$A_URL" "$A_DIR" >"$OUT/clone.log" 2>&1 \
    || { timeout 120 git -C "$A_DIR" submodule update --init --depth 1 >>"$OUT/clone.log" 2>&1||true; }
fi
[ -f "$A_DIR/engine/CMakeLists.txt" ] && log "clone ok (engine/CMakeLists.txt present)" || err "clone incomplete - see clone.log"

# static compat preflight -> A_PREP.md
{ echo "## A static compat (upstream $A_REF)";
  echo "- cuda loop adapter: $( [ -f "$A_DIR/engine/src/kernels/cuda/loop_adapter.cu" ] && echo present || echo MISSING)"
  echo "- inkling2 (Qwen3.8 engine) loop: $( [ -f "$A_DIR/engine/src/inkling2/inkling2_loop.cpp" ] && echo present || echo MISSING)"
  echo "- per-request / thinking-limited loop control (grep, top hits):"
  grep -rInE 'loop_?passes|loopCount|loop-count|per.?request|max_loop|thinking|think_only' "$A_DIR/app/host/src/lib/loop-runner.ts" "$A_DIR/terminal/serve" "$A_DIR/engine/include/strata/inkling2" 2>/dev/null | head -12 | sed 's/^/    /'
  echo "- loop test present: $( [ -f "$A_DIR/terminal/serve/test_loop_controls.py" ] && echo yes || echo no)"
} >"$OUT/A_PREP.md"; cat "$OUT/A_PREP.md"

# build
if [ -f "$A_DIR/engine/CMakeLists.txt" ]; then
  log "A: building (nice, -j$J, up to ${BUILD_TIMEOUT}s)"
  ( set -e
    timeout "$BUILD_TIMEOUT" cmake -S "$A_DIR/engine" -B "$A_DIR/build-cuda12" -DCMAKE_BUILD_TYPE=Release \
      -DCMAKE_CUDA_COMPILER="$NVCC" -DCMAKE_CUDA_HOST_COMPILER="$GXX" -DCMAKE_CXX_COMPILER="$GXX" \
      -DCMAKE_CUDA_ARCHITECTURES="70;75" -DSTRATA_ENABLE_CUDA=ON -DSTRATA_EXPERIMENTAL_SM60=ON -DSTRATA_BUILD_TESTS=OFF
    nice -n 10 timeout "$BUILD_TIMEOUT" cmake --build "$A_DIR/build-cuda12" --target strata -j "$J"
  ) >"$OUT/A_BUILD.log" 2>&1 && echo "OK" >"$OUT/A_BUILD_STATUS" || echo "FAIL" >"$OUT/A_BUILD_STATUS"
  log "A build status: $(cat "$OUT/A_BUILD_STATUS")"
fi

# A perf (only if binary exists): flags + reference vs arm
if [ -x "$A_ENG" ]; then
  "$A_ENG" --help 2>&1 | grep -iE 'loop|batch|slots' | head -40 >"$OUT/A_FLAGS.txt" || true
  log "flags:"; sed 's/^/  /' "$OUT/A_FLAGS.txt"
  mk --tag ref_0170_cfg --engine "$LOOP_ENGINE" --loop 2 || err "mk ref"
  mk --tag a_0228_cfg   --engine "$A_ENG"     --loop 2 || err "mk arm"
  log "A perf: reference current loop 0.1.70"
  "$PY" "$BENCH" --config "$OUT/ref_0170_cfg.json" --tag ref_0170 --port "$PORT" --rounds "$A_ROUNDS" --cells "$A_CELLS" --out "$OUT" >>"$OUT/ref_0170.bench.out" 2>&1 || err "ref bench failed"
  ensure_all_down
  log "A perf: arm upstream loop 0.2.28"
  "$PY" "$BENCH" --config "$OUT/a_0228_cfg.json" --tag a_0228 --port "$PORT" --rounds "$A_ROUNDS" --cells "$A_CELLS" --out "$OUT" >>"$OUT/a_0228.bench.out" 2>&1 || err "a bench failed (protocol mismatch?)"
  ensure_all_down
else
  echo "no built engine - skipped perf" >"$OUT/A_FLAGS.txt"
fi

# ---------- aggregate + power off ----------
log "ANALYSIS"
"$PY" "$PROJ/eval/analyze_ab.py" "$OUT" || err "analyze failed"
log "restoring live (best effort) then powering off"
systemctl is-active strata.service >/dev/null 2>&1 || sudo -n systemctl start strata.service 2>/dev/null || true
sync
if [ "$SHUTDOWN" = "1" ]; then
  echo "shutdown -P now in 15s"; _i=15; while [ "$_i" -gt 0 ]; do printf '  %02d..\r' "$_i"; sleep 1; _i=$((_i-1)); done; echo; sync
  sudo -n shutdown -P now || poweroff
else
  log "SHUTDOWN=0 - leaving box on. read $OUT/ANALYSIS.md"
fi
