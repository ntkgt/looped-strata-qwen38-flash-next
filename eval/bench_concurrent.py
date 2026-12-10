#!/usr/bin/env python3
"""bench_concurrent.py - aggregate-throughput load client for a running Strata server.

Client-only: it does NOT start/stop the server (the orchestrator owns that lifecycle).
It fires N concurrent streaming chat completions at /v1/chat/completions (same shape as
dgx_bench) and measures AGGREGATE throughput - the metric `--batch/--slots` is meant to
move. Standard library only.

Per run it reports:
  - agg_out_tok_per_s : total generated tokens / (t_first_request - t_last_request)  (throughput)
  - per_req tok/s      : median per-request decode-ish rate
  - ttft p50/p95, lat p50/p95
  - errors (HTTP/timeout/connection), finish_reason histogram

Aggregate throughput only rises if the engine batches; if --batch is a no-op (or the loop
engine cannot batch) agg_out_tok_per_s is flat across concurrency and errors may climb.
"""
from __future__ import annotations
import argparse, http.client, json, statistics, sys, threading, time, urllib.parse

def one(port: int, prompt: str, max_tokens: int, results: list, timeout: int):
    body = json.dumps({"messages": [{"role": "user", "content": prompt}],
                       "max_tokens": max_tokens, "temperature": 0.0, "stream": True,
                       "chat_template_kwargs": {"enable_thinking": False}}).encode()
    rec = {"ok": False, "ttft": None, "tok": 0, "wall": None, "err": None, "finish": None}
    t0 = time.time()
    try:
        c = http.client.HTTPConnection("127.0.0.1", port, timeout=timeout)
        c.request("POST", "/v1/chat/completions", body=body,
                  headers={"Content-Type": "application/json", "Accept": "text/event-stream"})
        r = c.getresponse()
        if r.status != 200:
            rec["err"] = f"http {r.status}: {r.read(200).decode('utf-8','replace')}"
        else:
            while True:
                line = r.readline()
                if not line:
                    break
                line = line.decode("utf-8", "replace").strip()
                if not line.startswith("data:"):
                    continue
                data = line[5:].strip()
                if data == "[DONE]":
                    break
                try:
                    obj = json.loads(data)
                except ValueError:
                    continue
                for ch in obj.get("choices") or []:
                    d = ch.get("delta") or {}
                    piece = d.get("content") or d.get("reasoning_content") or ""
                    if piece and rec["ttft"] is None:
                        rec["ttft"] = time.time() - t0
                    if ch.get("finish_reason"):
                        rec["finish"] = ch["finish_reason"]
                if obj.get("usage"):
                    rec["tok"] = int(obj["usage"].get("completion_tokens") or rec["tok"])
            rec["ok"] = True
        c.close()
    except Exception as e:
        rec["err"] = f"{type(e).__name__}: {e}"
    rec["wall"] = round(time.time() - t0, 3)
    results.append(rec)

def pctl(v, p):
    if not v:
        return None
    v = sorted(v); i = min(len(v) - 1, int(round((p / 100.0) * (len(v) - 1))))
    return v[i]

def run_concurrency(port, prompts, max_tokens, C, timeout):
    results = []
    ths = []
    t0 = time.time()
    for k in range(C):
        ths.append(threading.Thread(target=one, args=(port, prompts[k % len(prompts)], max_tokens, results, timeout)))
    for t in ths: t.start()
    for t in ths: t.join()
    total_wall = time.time() - t0
    ok = [r for r in results if r["ok"] and r["ttft"] is not None]
    errs = [r for r in results if r["err"]]
    tok = sum(r["tok"] for r in ok)
    first = min((r["ttft"] for r in ok), default=None)
    finish_hist = {}
    for r in ok:
        finish_hist[r["finish"]] = finish_hist.get(r["finish"], 0) + 1
    row = {"C": C, "sent": len(results), "ok": len(ok), "errors": len(errs),
           "out_tokens": tok, "wall_s": round(total_wall, 2),
           "agg_out_tok_per_s": round(tok / total_wall, 1) if total_wall > 0 else None,
           "ttft_first_s": round(first, 2) if first is not None else None,
           "ttft_p50": round(pctl([r["ttft"] for r in ok], 50), 2) if ok else None,
           "ttft_p95": round(pctl([r["ttft"] for r in ok], 95), 2) if ok else None,
           "lat_p50": round(pctl([r["wall"] for r in ok], 50), 2) if ok else None,
           "lat_p95": round(pctl([r["wall"] for r in ok], 95), 2) if ok else None,
           "per_req_tok_per_s": round(statistics.median([r["tok"] / r["wall"] for r in ok if r["wall"] and r["tok"]]), 1) if ok else None,
           "finish_hist": finish_hist,
           "err_samples": [e["err"] for e in errs[:3]]}
    return row

def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--port", type=int, default=15199)
    ap.add_argument("--concurrency", default="1,2,4")
    ap.add_argument("--max-tokens", type=int, default=256)
    ap.add_argument("--prompt-words", type=int, default=300)
    ap.add_argument("--rounds", type=int, default=1)
    ap.add_argument("--timeout", type=int, default=1800)
    ap.add_argument("--tag", default="arm")
    ap.add_argument("--out", required=True)
    a = ap.parse_args()
    words = ("river stone market lantern copper winter garden signal harbor needle orbit velvet canyon ember ledger "
             "quartz meadow anchor violet thunder cedar marble piston ribbon cobalt falcon glacier hollow ivory juniper "
             "kernel lattice mirror nectar oasis pepper quarry raven saddle tundra umber vessel willow xenon yellow "
             "zephyr basalt cinder dune elm fjord granite heather inlet jetty kiln lagoon mesa niche opal prairie quill").split()
    long_prompt = ("Explain in long detail the history, science, and culture of the following items. Keep writing and "
                   "do not stop early.\n\n" + " ".join(words[i % len(words)] for i in range(a.prompt_words)))
    prompts = [f"Request nonce {k:04x}. {long_prompt}" for k in range(max(8, 2 * max(int(c) for c in a.concurrency.split(","))))]
    Cs = [int(c) for c in a.concurrency.split(",")]
    rows = []
    for rnd in range(a.rounds):
        for C in Cs:
            r = run_concurrency(a.port, prompts, a.max_tokens, C, a.timeout)
            r["round"] = rnd; r["tag"] = a.tag
            rows.append(r)
            print(f"[{a.tag}] C={C}: ok {r['ok']}/{r['sent']} agg {r['agg_out_tok_per_s']} tok/s "
                  f"ttft p95 {r['ttft_p95']} lat p95 {r['lat_p95']} err {r['errors']}", flush=True)
            with open(f"{a.out}/{a.tag}.concurrent.jsonl", "a") as f:
                f.write(json.dumps(r) + "\n")
    return 0

if __name__ == "__main__":
    sys.exit(main())
