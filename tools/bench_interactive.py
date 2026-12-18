#!/usr/bin/env python3
"""bench_interactive.py — measure the regime a person actually uses, not the worst one.

bench.py's "sustained" number is the mean of its medium/long cases: ~600-token prompts and 400-500
token answers. That is the SLOWEST thing the box does. The engine's own per-request log says why:
tokens accepted per verify window is flat (~1.57) at every shape, so tok/s is decided by how long a
window takes - and a window is 35 ms on a 50-token prompt and 59 ms on a 600-token one. Chat traffic
sits at 88-92% draft acceptance and 40-45 tok/s; the long-context cases sit at 73% and 27.

So a single mean hides a 1.7x spread, and every decision made on it is made in the wrong regime.
This script drives short-prompt conversations and reports the DISTRIBUTION, reading the numbers from
the engine's log (its own timing), not from client-side wall clock.

    python3 bench_interactive.py --rounds 3
    python3 bench_interactive.py --cases chat --rounds 5 --json out.json
"""
import argparse, json, os, re, statistics as st, subprocess, sys, time, urllib.request
from pathlib import Path

WORK = Path(os.environ.get("STRATA_WORK", os.path.expanduser("~/inferencepolaris")))
T = WORK / "strata-pr8648" / "terminal"
CFGNAME = os.environ.get("STRATA_CONFIG", "strata-qwen4-35b-a3b-gsq-rco-iq3_s.json")
CFG = T / CFGNAME
ELOG = T / os.environ.get("STRATA_ENGINE_LOG", CFGNAME[:-5] + ".log")


def live_engine_log(default):
    default = Path(default)
    """The log of the RUNNING server, from /proc - not the configured default.

    server.py runs with `--config <name>.json` and the config's own `log` key is where the engine writes;
    the file name alone is not reliable (a copy of the config logs elsewhere - the .1card configs do).
    Ask the process, read its config, and only then fall back. The project has read a dead endpoint's log
    twice, which shows up as "nan prompt t/s" or "0 engine line(s)" on a perfectly good server.
    """
    if os.environ.get("STRATA_ENGINE_LOG"):
        return default
    try:
        pids = subprocess.run(["pgrep", "-f", "serve/[s]erver.py"], capture_output=True, text=True).stdout.split()
        for pid in pids:
            args = [a.decode() for a in open(f"/proc/{pid}/cmdline", "rb").read().split(b"\0") if a]
            if "--config" in args:
                cfg = Path(args[args.index("--config") + 1])
                if not cfg.is_absolute():
                    # server.py resolves --config against ITS cwd, so ask the process, not our own default dir
                    try:
                        cfg = Path(os.readlink(f"/proc/{pid}/cwd")) / cfg
                    except OSError:
                        cfg = default.parent / cfg
                if not cfg.exists():
                    cfg = default.parent / Path(args[args.index("--config") + 1])
                try:
                    log = Path(json.loads(cfg.read_text()).get("log") or "")
                except Exception:
                    log = Path("")
                if not log.is_absolute() or not log.exists():
                    log = cfg.with_suffix(".log")
                if log.exists():
                    return log
    except Exception:
        pass
    return default


ELOG = live_engine_log(ELOG)
PORT = int(os.environ.get("STRATA_PORT", "8080"))

LINE = re.compile(
    r"prompt (\d+) tokens = (\d+) reused \+ (\d+) read in (\d+) ms \(([\d.]+) tok/s\), "
    r"(\d+) generated in (\d+) ms \(([\d.]+) tok/s\), drafts accepted (\d+) of (\d+)")

FILLER = ("Explain the difference between a physical CPU core and a logical processor, and why "
          "pinning a thread to a logical processor may still leave it sharing memory bandwidth. ")

CASES = {
    # name      prompt tokens (approx)   max_tokens   what it stands for
    "chat":     ("What is the difference between TCP and UDP? Answer in three short bullets.", 125),
    "story":    ("Write a scene about a lighthouse keeper who receives a letter dated next week.", 545),
    "qa":       (FILLER * 8, 400),          # the long-prompt case: bench.py's regime
}


def model_id() -> str:
    try:
        with urllib.request.urlopen(f"http://127.0.0.1:{PORT}/v1/models", timeout=10) as r:
            return json.load(r)["data"][0]["id"]
    except Exception:
        return "qwen4-35b-a3b"


def ask(model: str, prompt: str, max_tokens: int) -> bool:
    body = json.dumps({"model": model, "messages": [{"role": "user", "content": prompt}],
                       "max_tokens": max_tokens, "temperature": 0, "stream": False}).encode()
    req = urllib.request.Request(f"http://127.0.0.1:{PORT}/v1/chat/completions",
                                 data=body, headers={"Content-Type": "application/json"})
    try:
        with urllib.request.urlopen(req, timeout=600) as r:
            json.load(r)
        return True
    except Exception as e:
        print(f"    request failed: {e}", file=sys.stderr)
        return False


def new_lines(since: int):
    """The engine's log lines appended since byte offset `since`."""
    try:
        size = ELOG.stat().st_size
    except OSError:
        return since, []
    if size < since:                      # the log was truncated by a restart
        since = 0
    with open(ELOG, "rb") as f:
        f.seek(since)
        data = f.read()
    return size, [l for l in data.decode("utf-8", "ignore").splitlines() if LINE.search(l)]


def parse(rows):
    out = []
    for m in (LINE.search(l) for l in rows):
        if not m:
            continue
        pt, ru, rd, pms, pts, gt, gms, gts, acc, tst = m.groups()
        tst = max(1, int(tst))
        out.append(dict(prompt=int(pt), reused=int(ru), gen=int(gt), gen_ms=int(gms),
                        tok=float(gts), prompt_tok=float(pts), acc=int(acc), tst=tst,
                        accpct=100.0 * int(acc) / tst, win_ms=int(gms) / tst,
                        tok_per_win=int(gt) / tst))
    return out


def q(vals, p):
    if not vals:
        return float("nan")
    s = sorted(vals)
    return s[min(len(s) - 1, int(len(s) * p))]


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--rounds", type=int, default=3)
    ap.add_argument("--cases", default="chat,story,qa")
    ap.add_argument("--label", default="")
    ap.add_argument("--json", default="")
    a = ap.parse_args()
    want = [c.strip() for c in a.cases.split(",") if c.strip()]
    model = model_id()

    off, rows = new_lines(ELOG.stat().st_size if ELOG.exists() else 0), []
    off = ELOG.stat().st_size if ELOG.exists() else 0
    for r in range(a.rounds):
        for c in want:
            if c not in CASES:
                print(f"unknown case {c}", file=sys.stderr); return 2
            prompt, mt = CASES[c]
            t0 = time.time()
            if not ask(model, prompt, mt):
                return 1
            time.sleep(1.0)               # let the engine flush its line
            off, got = new_lines(off)
            rows.extend(got)
            print(f"  round {r+1} {c:6s} {time.time()-t0:5.1f}s wall  "
                  f"({len([x for x in got])} engine line(s))", flush=True)

    recs = parse(rows)
    if not recs:
        print("the engine logged nothing - is the server up?", file=sys.stderr)
        return 1
    tok = [x["tok"] for x in recs]
    print()
    print(f"=== {a.label or 'interactive profile'} — {len(recs)} requests ===")
    print(f"  {'case':8s} {'n':>3s} {'median':>7s} {'p90':>7s} {'max':>7s} {'accept%':>8s} "
          f"{'win ms':>7s} {'tok/win':>8s}")
    # the cases are told apart by what the engine reports: prompt length and answer length
    by = {}
    for x in recs:
        key = "qa" if x["prompt"] > 300 else ("story" if x["gen"] > 300 else "chat")
        by.setdefault(key, []).append(x)
    for c in want:
        g = by.get(c)
        if not g:
            continue
        print(f"  {c:8s} {len(g):3d} {q([x['tok'] for x in g], .5):7.1f} "
              f"{q([x['tok'] for x in g], .9):7.1f} {max(x['tok'] for x in g):7.1f} "
              f"{st.mean([x['accpct'] for x in g]):8.1f} {st.mean([x['win_ms'] for x in g]):7.1f} "
              f"{st.mean([x['tok_per_win'] for x in g]):8.2f}")
    print(f"  {'ALL':8s} {len(recs):3d} {q(tok, .5):7.1f} {q(tok, .9):7.1f} {max(tok):7.1f} "
          f"{st.mean([x['accpct'] for x in recs]):8.1f} {st.mean([x['win_ms'] for x in recs]):7.1f} "
          f"{st.mean([x['tok_per_win'] for x in recs]):8.2f}")
    print()
    print(f"  HEADLINE (median of all requests): {q(tok,.5):.1f} tok/s")
    print(f"  FAST TAIL (p90):                   {q(tok,.9):.1f} tok/s")
    print(f"  short-context only (chat+story):   "
          f"{q([x['tok'] for x in recs if x['prompt'] <= 300], .5):.1f} tok/s median")
    if a.json:
        Path(a.json).write_text(json.dumps(recs, indent=1))
        print(f"  raw: {a.json}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
