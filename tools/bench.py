#!/usr/bin/env python3
"""bench.py — repeatable throughput benchmark for the running Strata server.

Why this exists: tuning without a fixed measurement is guesswork. This pins the workload, runs
several rounds, reports the MEDIAN (not the mean - one stalled round must not move the headline
number), and reads the engine's own accounting out of its log so the client's latency is not
confused with the engine's token rate.

    ./bench.py [--rounds 3] [--model ID] [--log PATH] [--label note]

Reports, per case: prompt tok/s and decode tok/s, from the engine's own lines.
"""
import argparse, json, os, pathlib, re, statistics, subprocess, sys, time, urllib.request

BASE = "http://127.0.0.1:8080/v1"

# fixed, deliberately varied: a short chat turn, a medium factual one, a long generation, and a
# big prompt (exercises prefill, which is the path the tuning changes most)
CASES = [
    ("short",   "Reply with only the number: what is 27 * 43?", 64),
    ("medium",  "Explain in two short paragraphs what a mixture-of-experts transformer is and why "
                "it is cheaper to run than a dense model of the same total size.", 400),
    ("long",    "Write a detailed, structured explanation of how speculative decoding works: the "
                "drafter, the verifier, why the target model's output distribution is preserved "
                "exactly, and where it stops paying off. Aim for a thorough answer.", 1200),
    ("prefill", ("Summarise the following in one sentence. " * 1) +
                "The quick brown fox jumps over the lazy dog. " * 220, 48),
]

SUSTAINED = ("medium", "long")   # the cases long enough to be in steady state (see the HEADLINE note)

# Long-context cases. `--kv-resident` keeps N cells of each QSA layer in VRAM and streams the rest from
# pinned RAM, so NOTHING shorter than N cells can measure it - the standard CASES top out at 2232
# tokens and never touch the streaming path. "The quick brown fox..." is ~10.15 tokens per repetition
# (220 reps = 2232 tokens), so 800 reps is ~8.1k cells.
FOX = "The quick brown fox jumps over the lazy dog. "
LONG_CASES = [
    # Ask for a LONG answer: "summarise in one sentence" stopped at 78 tokens, which barely reads the
    # KV back. 400 tokens at a 14k context is the regime where --kv-resident can actually bite.
    ("ctx8k",  ("Below is a long passage. Write a detailed multi-paragraph analysis of it, at least "
                "300 words.\n\n" + FOX * 800), 400),
    ("ctx14k", ("Below is a long passage. Write a detailed multi-paragraph analysis of it, at least "
                "300 words.\n\n" + FOX * 1400), 400),
]

SERVE_LINE = re.compile(
    r"prompt (\d+) tokens = \d+ reused \+ (\d+) read in (\d+) ms \(([\d.]+) tok/s\), "
    r"(\d+) generated in (\d+) ms \(([\d.]+) tok/s\)(?:, drafts accepted (\d+) of (\d+))?")


def live_engine_log(default):
    default = pathlib.Path(default)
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
                cfg = pathlib.Path(args[args.index("--config") + 1])
                if not cfg.is_absolute():
                    # server.py resolves --config against ITS cwd, so ask the process, not our own default dir
                    try:
                        cfg = pathlib.Path(os.readlink(f"/proc/{pid}/cwd")) / cfg
                    except OSError:
                        cfg = default.parent / cfg
                if not cfg.exists():
                    cfg = default.parent / pathlib.Path(args[args.index("--config") + 1])
                try:
                    log = pathlib.Path(json.loads(cfg.read_text()).get("log") or "")
                except Exception:
                    log = pathlib.Path("")
                if not log.is_absolute() or not log.exists():
                    log = cfg.with_suffix(".log")
                if log.exists():
                    return log
    except Exception:
        pass
    return default


def model_id():
    with urllib.request.urlopen(BASE + "/models", timeout=20) as r:
        return json.loads(r.read())["data"][0]["id"]


def log_size(path):
    try:
        return subprocess.run(["stat", "-c%s", path], capture_output=True, text=True).stdout.strip()
    except OSError:
        return "0"


def read_new_lines(path, since_bytes):
    """The engine's serve lines appended since we started this request."""
    try:
        with open(path, "rb") as f:
            f.seek(int(since_bytes))
            tail = f.read().decode("utf-8", "replace")
    except OSError:
        return []
    return [SERVE_LINE.search(l) for l in tail.splitlines() if SERVE_LINE.search(l)]


def run_case(model, prompt, max_tokens, log):
    body = json.dumps({"model": model, "max_tokens": max_tokens, "temperature": 0,
                       "messages": [{"role": "user", "content": prompt}]}).encode()
    req = urllib.request.Request(BASE + "/chat/completions", data=body,
                                 headers={"Content-Type": "application/json"})
    mark = log_size(log) if log else "0"
    t0 = time.time()
    with urllib.request.urlopen(req, timeout=3600) as r:
        d = json.loads(r.read())
    wall = time.time() - t0
    u = d.get("usage", {})
    time.sleep(0.6)                      # let the engine flush its accounting line
    got = read_new_lines(log, mark) if log else []
    m = got[-1] if got else None   # a second endpoint may log elsewhere: degrade, do not crash
    if m:
        ptok, _, pms, pt_s, ctok, cms, ct_s, acc, tot = m.groups()
        return dict(prompt_tok=int(ptok), decode_tok=int(ctok),
                    prompt_tps=float(pt_s), decode_tps=float(ct_s),
                    accept=(f"{acc}/{tot}" if acc else "-"), wall=wall)
    ct = u.get("completion_tokens", 0)
    return dict(prompt_tok=u.get("prompt_tokens", 0), decode_tok=ct,
                prompt_tps=float("nan"), decode_tps=(ct / wall if wall else 0),
                accept="-", wall=wall)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--rounds", type=int, default=3)
    ap.add_argument("--model", default=None)
    default_log = pathlib.Path(os.environ.get("STRATA_WORK", os.path.expanduser("~/inferencepolaris"))) / "strata-pr8648/terminal" / (os.environ.get("STRATA_ENGINE_LOG") or (os.environ.get("STRATA_CONFIG", "strata-qwen4-35b-a3b-gsq-rco-iq3_s.json")[:-5] + ".log"))
    ap.add_argument("--log", default=None, help="the engine log to read; default: the RUNNING server's own (from /proc)"),
    ap.add_argument("--label", default="")
    ap.add_argument("--cases", default="std", choices=("std", "long", "both"),
                    help="long = 8k/14k cell contexts, the only ones that exercise --kv-resident")
    a = ap.parse_args()
    cases = {"std": CASES, "long": LONG_CASES, "both": CASES + LONG_CASES}[a.cases]

    model = a.model or model_id()
    log = pathlib.Path(a.log) if a.log else live_engine_log(default_log)
    print(f"bench: model={model} rounds={a.rounds} {a.label}")
    print(f"  log {log}")
    print(f"  {'case':9s} {'prompt tok':>10s} {'prompt t/s':>11s} {'decode tok':>10s} "
          f"{'decode t/s':>11s} {'accept':>8s} {'wall s':>7s}")
    totals = []
    for name, prompt, mt in cases:
        runs = [run_case(model, prompt, mt, str(log)) for _ in range(a.rounds)]
        med = lambda k: statistics.median(r[k] for r in runs)          # noqa: E731
        print(f"  {name:9s} {med('prompt_tok'):10.0f} {med('prompt_tps'):11.1f} "
              f"{med('decode_tok'):10.0f} {med('decode_tps'):11.1f} "
              f"{runs[-1]['accept']:>8s} {med('wall'):7.1f}")
        totals.append((name, med("decode_tps"), med("prompt_tps")))

    dec = [t[1] for t in totals if t[1] == t[1]]
    pre = [t[2] for t in totals if t[2] == t[2]]
    # The median ACROSS cases is a poor headline here: `short` (19 tok) and `prefill` (48 tok) finish
    # before the CPU expert pool is doing sustained work, so they mostly measure MTP and the prologue.
    # CPU-pinning / worker-count changes show up in the long generations, which is what SUSTAINED reports.
    sus = [t[1] for t in totals if t[0] in SUSTAINED and t[1] == t[1]]
    print(f"\n  HEADLINE  decode {statistics.median(dec):.1f} tok/s (median of cases)   "
          f"prompt {statistics.median(pre):.1f} tok/s")
    if sus:
        print(f"  SUSTAINED decode {statistics.mean(sus):.1f} tok/s (mean of {', '.join(SUSTAINED)} - the "
              f"steady-state cases, where CPU pool changes show)")
    print("  note: decode reproduces to +-0.4 at 3 rounds; PROMPT does not (12% swings seen) - use >=5 "
          "rounds before deciding on a prompt number.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
