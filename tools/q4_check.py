#!/usr/bin/env python3
"""q4_check.py — correctness pass against the running Strata server on this box.

Independent of the repo: it only speaks the OpenAI API, so it works whatever engine or model is
loaded.  temperature 0, so a failure is a real regression, not sampling noise.

    ./q4_check.py [model-id]
"""
import json, re, sys, time, urllib.request

BASE = "http://127.0.0.1:8080/v1"
MODEL = sys.argv[1] if len(sys.argv) > 1 else "qwen4-35b-a3b-gsq-rco-iq3_s"


def chat(prompt, max_tokens=1200):
    body = json.dumps({"model": MODEL, "max_tokens": max_tokens, "temperature": 0,
                       "messages": [{"role": "user", "content": prompt}]}).encode()
    req = urllib.request.Request(BASE + "/chat/completions", data=body,
                                 headers={"Content-Type": "application/json"})
    t0 = time.time()
    with urllib.request.urlopen(req, timeout=1800) as r:
        d = json.loads(r.read())
    return d, time.time() - t0


CASES = [
    ("1234*5678", "What is 1234 multiplied by 5678? Work it out, then give the final answer on its "
     "own line exactly as: ANSWER: <number>", "7006652", r"ANSWER:\s*([0-9][0-9,]*)"),
    ("2^16", "What is 2 to the power of 16? Reply with ONLY the number.", "65536", r"([0-9]+)"),
    ("Apollo 11", "In what year did the Apollo 11 astronauts first walk on the Moon? "
     "Reply with just the year.", "1969", r"(19[0-9]{2}|20[0-9]{2})"),
    ("primes 40-60", "List every prime number between 40 and 60, as a comma separated list, "
     "nothing else.", "41, 43, 47, 53, 59", r"([0-9][0-9, ]*[0-9])"),
]

digits = lambda x: re.sub(r"[^0-9]", "", x)   # noqa: E731  - ignore separators and spacing


def extract(message, pattern):
    """Read the answer out of the reply.

    Look at the `content` field ONLY first. Searching the reasoning text as well is a trap that
    cost a false failure here: the correct answer '41, 43, 47, 53, 59' was read as '19' because
    the working said '57 = 3*19'.
    """
    content = (message.get("content") or "").strip().rstrip(".").strip()
    hits = re.findall(pattern, content)
    if hits:
        return hits[-1].strip().rstrip(",").strip()
    if content:
        return content
    reasoning = message.get("reasoning_content") or ""
    hits = re.findall(pattern, reasoning)
    return hits[-1].strip() if hits else ""


ok = 0
for name, prompt, want, pattern in CASES:
    try:
        d, dt = chat(prompt)
        m = d["choices"][0]["message"]
        got = extract(m, pattern)
        u = d.get("usage", {})
        ct = u.get("completion_tokens", 0) or 1
        good = bool(got) and digits(got) == digits(want)
        ok += good
        print(f"  {'PASS' if good else 'FAIL'}  {name:12s} want={want!r} got={got!r}  "
              f"({ct} tok in {dt:.1f}s = {ct/dt:.1f} tok/s)")
        if not good:
            print(f"        content: ...{(m.get('content') or '')[-220:]}")
    except Exception as e:
        print(f"  ERROR {name:12s} {type(e).__name__}: {e}")

print(f"\n  {ok}/{len(CASES)} exact at temperature 0")
sys.exit(0 if ok == len(CASES) else 1)
