#!/usr/bin/env python3
"""gen.py - generate model responses for a suite against an OpenAI /v1 endpoint.

Stdlib-only (urllib), so it runs anywhere (we run it in the eval container with
--network=host to reach the served engine). Resumable: existing ids are skipped.

  gen.py --suite humanevalplus --arm t2 \
         --base-url http://127.0.0.1:15299/v1 --model <model_id>

Reads <DATA>/<suite>.jsonl, writes <OUT>/<suite>__<arm>.jsonl:
  {"id","suite","arm","sample","response","finish_reason","prompt_tokens"}

Sampling defaults mimic HF conventions (greedy for math/lcb/gpqa, low temp for
HE+); all overridable. THINKING=1 enables the Qwen thinking template; N>1 gives
pass@N samples.
"""
import os, sys, json, time, argparse, urllib.request

DATA = os.environ.get("QDATA", os.path.join(os.path.dirname(os.path.abspath(__file__)), "data"))
OUT = os.environ.get("QOUT", os.path.join(os.path.dirname(os.path.abspath(__file__)), "out"))
os.makedirs(OUT, exist_ok=True)

# suite -> (temperature, max_tokens). max_tokens kept modest so the whole grid
# fits an unattended window; raise per-suite via the env vars below.
DEFAULTS = {
    "aime24":  (0.0, int(os.environ.get("AIME_MAXTOK", 3072))),
    "aime25":  (0.0, int(os.environ.get("AIME_MAXTOK", 3072))),
    "gpqa":    (0.0, int(os.environ.get("GPQA_MAXTOK", 1024))),
    "humanevalplus": (float(os.environ.get("HE_TEMP", 0.1)), int(os.environ.get("HE_MAXTOK", 1024))),
    "lcb":     (0.0, int(os.environ.get("LCB_MAXTOK", 2048))),
}


def call(url, key, model, prompt, temp, maxtok, thinking, timeout):
    body = {"model": model, "messages": [{"role": "user", "content": prompt}],
            "temperature": temp, "max_tokens": maxtok, "stream": False}
    body["chat_template_kwargs"] = {"enable_thinking": bool(thinking)}
    hdr = {"Content-Type": "application/json"}
    if key:
        hdr["Authorization"] = f"Bearer {key}"
    req = urllib.request.Request(url, data=json.dumps(body).encode(), headers=hdr)
    t0 = time.time()
    with urllib.request.urlopen(req, timeout=timeout) as r:
        j = json.loads(r.read())
    wall = time.time() - t0
    ch = j["choices"][0]
    usage = j.get("usage") or {}
    return (ch["message"].get("content") or ""), ch.get("finish_reason"), usage, wall


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--suite", required=True)
    ap.add_argument("--arm", required=True)
    ap.add_argument("--base-url", default="http://127.0.0.1:15299/v1")
    ap.add_argument("--model", default="model")
    ap.add_argument("--key", default="")
    ap.add_argument("--n", type=int, default=int(os.environ.get("N", 1)))
    ap.add_argument("--limit", type=int, default=int(os.environ.get("QLIMIT", 0)))
    ap.add_argument("--timeout", type=int, default=int(os.environ.get("GEN_TIMEOUT", 900)))
    ap.add_argument("--thinking", type=int, default=int(os.environ.get("THINKING", 0)))
    a = ap.parse_args()
    if a.thinking:
        a.arm = a.arm + "+think"

    data_p = os.path.join(DATA, f"{a.suite}.jsonl")
    out_p = os.path.join(OUT, f"{a.suite}__{a.arm}.jsonl")
    if not os.path.exists(data_p):
        print(f"missing {data_p} (run prepare_data.py {a.suite})", file=sys.stderr); sys.exit(2)
    problems = [json.loads(l) for l in open(data_p) if l.strip()]
    if a.limit:
        problems = problems[:a.limit]

    done = set()
    if os.path.exists(out_p):
        for l in open(out_p):
            try:
                r = json.loads(l); done.add((r["id"], r["sample"]))
            except Exception:
                pass
    temp, maxtok = DEFAULTS.get(a.suite, (0.0, 1024))
    url = a.base_url.rstrip("/") + "/chat/completions"
    fo = open(out_p, "a"); t0 = time.time(); n_done = 0
    n_ok = 0; tok_p = tok_c = tok_t = 0; lat_sum = 0.0
    print(f"gen suite={a.suite} arm={a.arm} -> {out_p}  ({len(problems)} probs, n={a.n}, temp={temp}, maxtok={maxtok})")
    for prob in problems:
        for s in range(a.n):
            if (prob["id"], s) in done:
                continue
            resp = fr = None; u = {}; lat = None; err = ""
            for attempt in range(3):
                try:
                    resp, fr, u, lat = call(url, a.key, a.model, prob["prompt"], temp, maxtok, a.thinking, a.timeout)
                    err = ""; break
                except Exception as e:
                    err = str(e)[:160]; print(f"  [{prob['id']}#{s}] try{attempt+1} {err}", flush=True); time.sleep(5)
            fo.write(json.dumps({"id": prob["id"], "suite": a.suite, "arm": a.arm, "sample": s,
                                 "response": resp or "", "finish_reason": fr,
                                 "prompt_tokens": u.get("prompt_tokens"), "completion_tokens": u.get("completion_tokens"),
                                 "total_tokens": u.get("total_tokens"),
                                 "latency_s": (round(lat, 3) if lat else None), "error": err}, ensure_ascii=False) + "\n")
            fo.flush(); n_done += 1
            if not err:
                n_ok += 1
                tok_p += u.get("prompt_tokens") or 0; tok_c += u.get("completion_tokens") or 0
                tok_t += u.get("total_tokens") or 0; lat_sum += (lat or 0)
            if n_done % 20 == 0:
                el = time.time() - t0
                print(f"  {n_done} done, {el:.0f}s | tok p/c/t={tok_p}/{tok_c}/{tok_t} | "
                      f"decode~{tok_c/max(lat_sum,1e-9):.1f} tok/s", flush=True)
    fo.close()
    el = time.time() - t0
    dt = f"{tok_c/max(lat_sum,1e-9):.1f}" if lat_sum else "-"
    print(f"gen done: {n_ok}/{n_done} ok in {el:.0f}s -> {out_p}  | "
          f"total_tokens={tok_t} (prompt={tok_p} completion={tok_c})  decode~{dt} tok/s")


if __name__ == "__main__":
    main()
