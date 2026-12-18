#!/usr/bin/env python3
"""bench_prompt.py — COLD prompt throughput, the number bench.py's `prefill` case does not measure.

Why this exists: bench.py reads the engine's own `prompt N tokens = X reused + Y read in Z ms (R tok/s)`
line. Its `prefill` case sends the SAME 2232-token text every round, so rounds 2+ are served from the
prefix cache (`2228 reused + 4 read in 106 ms (37.6 tok/s)`) and the reported "prompt tok/s" is the
speed of reading FOUR tokens - pure jitter. The cold line for the same case is
`0 reused + 2232 read in 12119 ms (184.2 tok/s)`.

This tool sends DISTINCT prompts (a unique nonce per prompt, so nothing is reused) and reports tok/s
computed only from lines with `0 reused`.

  usage: bench_prompt.py [--tokens 2200] [--n 3] [--label x]
"""
import argparse, json, pathlib, random, re, subprocess, sys, time, urllib.request

BASE = "http://127.0.0.1:8080/v1"
import os as _os
_W = _os.environ.get("STRATA_WORK", os.path.expanduser("~/inferencepolaris"))
# honour the endpoint under test: STRATA_ENGINE_LOG, or derive it from STRATA_CONFIG (a second endpoint
# logs beside its own config - reading the wrong log silently reports "0 tok read 0", not an error)
LOG = _os.environ.get("STRATA_ENGINE_LOG") or _os.path.join(
    _W, "strata-pr8648/terminal",
    (_os.environ.get("STRATA_CONFIG") or "strata-qwen4-35b-a3b-gsq-rco-iq3_s.json")[:-5] + ".log")


def live_engine_log(default):
    default = pathlib.Path(default)
    """The log of the RUNNING server, from /proc - not the configured default.

    server.py runs with `--config <name>.json` and the config's own `log` key is where the engine writes;
    the file name alone is not reliable (a copy of the config logs elsewhere - the .1card configs do).
    Ask the process, read its config, and only then fall back. The project has read a dead endpoint's log
    twice, which shows up as "nan prompt t/s" or "0 engine line(s)" on a perfectly good server.
    """
    if _os.environ.get("STRATA_ENGINE_LOG"):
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
                        cfg = pathlib.Path(_os.readlink(f"/proc/{pid}/cwd")) / cfg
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


LOG = live_engine_log(LOG)
SERVE = re.compile(r"prompt (\d+) tokens = (\d+) reused \+ (\d+) read in (\d+) ms \(([\d.]+) tok/s\)")
WORDS = ("alpha beta gamma delta epsilon zeta kappa sigma omega theta lambda mu pi rho tau phi chi psi "
         "eta iota").split()


def model_id():
    with urllib.request.urlopen(BASE + "/models", timeout=20) as r:
        return json.loads(r.read())["data"][0]["id"]


def log_size():
    try:
        return int(subprocess.run(["stat", "-c%s", LOG], capture_output=True, text=True).stdout.strip() or 0)
    except OSError:
        return 0


def cold_prompt(nouns, nonce):
    """`nouns` roughly-tokenised lines of varied text, prefixed by a unique nonce line."""
    out = [f"Archive reference {nonce}-{random.randint(0,99999):05d}: the following entries are unique."]
    for i in range(nouns):
        a, b = WORDS[(i + nonce) % len(WORDS)], WORDS[(i * 3 + nonce) % len(WORDS)]
        out.append(f"Entry {i}: {a} sensor {i*7%997} at station {i%37} logged {i*13%91} basis points of "
                   f"drift on a {b} afternoon; channel {i%7} was re-zeroed and record {i*11%8192} archived.")
    return "\n".join(out)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--tokens", type=int, default=2200)
    ap.add_argument("--n", type=int, default=3)
    ap.add_argument("--label", default="")
    a = ap.parse_args()
    mid = model_id()
    lines, walls = [], []
    for k in range(a.n):
        # ~5.6 tokens per entry line at this tokenizer; +1 nonce line
        body = json.dumps({"model": mid, "max_tokens": 2, "temperature": 0,
                           "messages": [{"role": "user", "content": cold_prompt(max(8, a.tokens // 5), 1000 * (k + 1))}]})
        mark = log_size()
        req = urllib.request.Request(BASE + "/chat/completions", data=body.encode(),
                                     headers={"Content-Type": "application/json"})
        t0 = time.time()
        obj = json.loads(urllib.request.urlopen(req, timeout=3600).read())
        wall = time.time() - t0
        time.sleep(0.8)
        try:
            tail = open(LOG, "rb").read()[mark:].decode("utf-8", "replace")
        except OSError:
            tail = ""
        m = [x for x in (SERVE.search(l) for l in tail.splitlines()) if x]
        cold = [x for x in m if x.group(2) == "0"]          # 0 reused = a genuine cold prefill
        if cold:
            pt, _, read, ms, tps = cold[-1].groups()
            lines.append((int(pt), int(read), int(ms), float(tps)))
        else:
            lines.append((0, 0, 0, float("nan")))
        walls.append(wall)
    print(f"cold prompt ({a.label}):")
    for (pt, read, ms, tps), w in zip(lines, walls):
        print(f"  prompt {pt:5d} tok  read {read:5d}  engine {ms:6d} ms  {tps:7.1f} tok/s   (client wall {w:.1f}s)")
    good = [t for *_, t in lines if t == t]
    if good:
        good.sort()
        print(f"  MEDIAN cold prompt: {good[len(good)//2]:.1f} tok/s   (min {good[0]:.1f}, max {good[-1]:.1f})")
    return 0


if __name__ == "__main__":
    sys.exit(main())
