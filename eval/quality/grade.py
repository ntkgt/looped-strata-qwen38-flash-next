#!/usr/bin/env python3
"""grade.py - score generated responses. Stdlib-only (no GPU, no datasets).

Runs untrusted MODEL code with rlimits + wall-timeouts; intended to run INSIDE
the throwaway eval container (that container is the isolation boundary from the
host). Writes <OUT>/score_<suite>__<arm>.json:

  {"suite","arm","n","n_pass","metric","value",...}

metric/value:
  aime24/aime25   -> "accuracy"   (exact final-integer match)
  gpqa            -> "accuracy"   (best-of-4 letter match)
  humanevalplus   -> "pass@1"     (all EvalPlus 'plus' tests pass; base also reported)
  lcb             -> "pass@1"     (stdout matches on public+private cases)
"""
import os, sys, json, re, argparse, subprocess, tempfile

DATA = os.environ.get("QDATA", os.path.join(os.path.dirname(os.path.abspath(__file__)), "data"))
OUT = os.environ.get("QOUT", os.path.join(os.path.dirname(os.path.abspath(__file__)), "out"))


def load_jsonl(p):
    return [json.loads(l) for l in open(p) if l.strip()] if os.path.exists(p) else []


def code_from(resp):
    m = re.findall(r"```(?:python|py)?\s*\n(.*?)```", resp, re.DOTALL)
    return m[-1] if m else resp


def extract_int(text):
    m = re.findall(r"\\boxed\{([^}]*)\}", text)
    if m:
        s = m[-1].strip().replace(" ", "").replace("$", "")
        if re.fullmatch(r"-?\d+", s):
            return s.lstrip("0") or "0"
    nums = re.findall(r"\b(\d{1,3})\b", text)
    return nums[-1] if nums else None


def extract_letter(text):
    m = re.findall(r"ANSWER:\s*\(?([A-D])\)?", text, re.IGNORECASE)
    if m:
        return m[-1].upper()
    m = re.findall(r"\b([A-D])\b", text)
    return m[-1] if m else None


# ---- sandboxed exec (rlimits + wall timeout) ----
def run_py(code, stdin="", timeout=10, mem_mb=4096):
    import resource
    def _lim():
        try:
            resource.setrlimit(resource.RLIMIT_AS, (mem_mb * 1024 * 1024,) * 2)
            resource.setrlimit(resource.RLIMIT_CPU, (timeout + 2, timeout + 4))
        except Exception:
            pass
    with tempfile.NamedTemporaryFile("w", suffix=".py", delete=False) as f:
        f.write(code); path = f.name
    try:
        p = subprocess.run([sys.executable, path], input=stdin,
                           stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                           text=True, timeout=timeout + 4, preexec_fn=_lim)
        return p.returncode, p.stdout or "", False
    except subprocess.TimeoutExpired:
        return 124, "", True
    finally:
        os.unlink(path)


def grade_aime(suite, arm, probs, resp):
    n = ok = 0
    for pid, meta in probs.items():
        r = resp.get(pid)
        if r is None:
            continue
        n += 1
        got = extract_int(r)
        gold = extract_int(str(meta.get("answer", "")))  # tolerate '336^\circ' etc.
        if got is not None and gold is not None and got == gold:
            ok += 1
    return {"n": n, "n_pass": ok, "metric": "accuracy",
            "value": round(100.0 * ok / n, 2) if n else None}


def grade_gpqa(arm, probs, resp):
    n = ok = 0
    for pid, meta in probs.items():
        r = resp.get(pid)
        if r is None:
            continue
        n += 1
        got = extract_letter(r)
        if got == meta["answer"].upper():
            ok += 1
    return {"n": n, "n_pass": ok, "metric": "accuracy",
            "value": round(100.0 * ok / n, 2) if n else None}


def grade_he(arm, probs, resp):
    # Delegate to the official evalplus runner (needs `evalplus` in the image).
    # HumanEval+ requires a sample for EVERY problem; missing responses -> empty body.
    # solution must be the COMPLETE function (prompt stub + body), not just the body.
    import shutil
    work = tempfile.mkdtemp(prefix="he_")
    samp = os.path.join(work, "samples.jsonl")
    present = 0
    with open(samp, "w") as f:
        for tid, meta in probs.items():
            r = resp.get(tid)
            if r is not None:
                present += 1
            code = code_from(r) if r is not None else ""
            f.write(json.dumps({"task_id": tid, "solution": meta.get("question", "") + code}) + "\n")
    n = len(probs)
    try:
        p = subprocess.run(
            [sys.executable, "-m", "evalplus.evaluate", "--dataset", "humaneval",
             "--samples", samp, "--parallel", os.environ.get("HE_PARALLEL", "8")],
            cwd=work, capture_output=True, text=True,
            timeout=int(os.environ.get("HE_TIMEOUT", "3600")))
        vals = [float(x) for x in re.findall(r"pass@1:\s*([0-9]*\.?[0-9]+)", p.stdout)]
        if not vals:
            return {"n": present, "n_pass": 0, "metric": "pass@1", "value": None,
                    "error": (p.stderr or p.stdout)[-300:]}
        base = vals[0]
        plus = vals[1] if len(vals) > 1 else vals[0]
        return {"n": n, "n_pass": int(round(plus * n)), "metric": "pass@1",
                "value": round(plus * 100, 2), "base_pass@1": round(base * 100, 2)}
    except subprocess.TimeoutExpired:
        return {"n": n, "n_pass": 0, "metric": "pass@1", "value": None, "error": "evalplus timeout"}
    finally:
        shutil.rmtree(work, ignore_errors=True)


def grade_lcb(arm, probs, resp, timeout=8):
    n = p_pass = 0
    for pid, meta in probs.items():
        r = resp.get(pid)
        if r is None:
            continue
        n += 1
        code = code_from(r)
        allpass = True
        for t in meta.get("tests", []):
            rc, so, to = run_py(code, t["input"], timeout)
            if to or rc != 0 or (so.strip() != str(t["output"]).strip()):
                allpass = False; break
        if allpass:
            p_pass += 1
    return {"n": n, "n_pass": p_pass, "metric": "pass@1",
            "value": round(100.0 * p_pass / n, 2) if n else None}


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--suite", required=True)
    ap.add_argument("--arm", required=True)
    a = ap.parse_args()
    data_p = os.path.join(DATA, f"{a.suite}.jsonl")
    resp_p = os.path.join(OUT, f"{a.suite}__{a.arm}.jsonl")
    if not os.path.exists(data_p) or not os.path.exists(resp_p):
        print(f"missing data or responses for {a.suite}/{a.arm}", file=sys.stderr); sys.exit(2)
    probs = {p["id"]: p for p in load_jsonl(data_p)}
    resp = {}
    for r in load_jsonl(resp_p):
        if not r.get("error") and r.get("response"):
            resp[r["id"]] = r["response"]

    fn = {"aime24": lambda: grade_aime(a.suite, a.arm, probs, resp),
          "aime25": lambda: grade_aime(a.suite, a.arm, probs, resp),
          "gpqa": lambda: grade_gpqa(a.arm, probs, resp),
          "humanevalplus": lambda: grade_he(a.arm, probs, resp),
          "lcb": lambda: grade_lcb(a.arm, probs, resp)}.get(a.suite)
    if not fn:
        print(f"unknown suite {a.suite}", file=sys.stderr); sys.exit(2)
    res = fn()
    res = {"suite": a.suite, "arm": a.arm, "n_problems": len(probs), **res}
    sp = os.path.join(OUT, f"score_{a.suite}__{a.arm}.json")
    json.dump(res, open(sp, "w"))
    print(f"{a.suite:14s} {a.arm:6s}  {res['metric']}={res['value']}  "
          f"({res['n_pass']}/{res['n']}) -> {os.path.basename(sp)}")


if __name__ == "__main__":
    main()
