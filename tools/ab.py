#!/usr/bin/env python3
"""ab.py — restart the server with extra/overridden engine args and benchmark it.

Tuning without a controlled A/B is guesswork, and the engine only reads its settings from the run
config at start. This edits the config's `args` (idempotently: pairs are replaced, not appended),
restarts the server, waits for /v1/models, runs bench.py, and prints one comparable line.

    ./ab.py --label "pipeline 2" --set "--pipeline-windows 2"
    ./ab.py --label "baseline"   --unset "--pipeline-windows --trim-stage-weights"
"""
import argparse, json, os, signal, subprocess, sys, time, urllib.request
from pathlib import Path

WORK = Path(os.environ.get("STRATA_WORK", os.path.expanduser("~/inferencepolaris")))
T = WORK / "strata-pr8648" / "terminal"
CFG = T / "strata-qwen4-35b-a3b-gsq-rco-iq3_s.json"
ENV = T / "strata-qwen4-35b-a3b-gsq-rco-iq3_s.log"
RUNLOG = str(WORK / "ab_run.log")
PORT = 8080

VALUE_FLAGS = {  # engine flags that consume a following value (so --set knows to take the next token)
    "--pipeline-windows": 1, "--trim-stage-weights": 0, "--pool-workers": 1, "--prefill": 1,
    "--spec": 1, "--spec-min-p": 1, "--expert-cache": 1, "--kv-resident": 1,
    "--vram-reserve-mib": 1, "--layer-split": 1, "--batch": 1, "--spec-follow": 1,
    "--expert-cache-device1": 1, "--prefill-pipe": 1, "--pcie-frac": 1, "--mtp": 1,
    "--adapt-min-gain": 1, "--ram-keep-gib": 1, "--max-context": 1, "--kv": 1,
}
# A flag missing from this table is decided by INSPECTION, not by guessing: in this engine's arg list a
# value always immediately follows its flag, so "the next token does not start with --" means it is that
# flag's value. This exists because `--unset --pcie-frac` used to drop the flag and strand a bare `0.35`
# on the command line - the engine then printed its help and exited, which looks like an unrelated crash.


def _takes_value(args, i):
    """Whether args[i] (a flag) is followed by its value: the table when known, the shape when not."""
    flag = str(args[i])
    if flag in VALUE_FLAGS:
        return VALUE_FLAGS[flag] == 1
    return i + 1 < len(args) and not str(args[i + 1]).startswith("--")


def orphans(args):
    """Tokens with no flag in front of them - i.e. stranded flag values, which the engine rejects."""
    out, i = [], 0
    while i < len(args):
        a = str(args[i])
        if not a.startswith("--"):
            out.append((i, a))
            i += 1
            continue
        i += 2 if _takes_value(args, i) else 1
    return out


def parse_set(pairs):
    """['--pipeline-windows','2','--trim-stage-weights'] -> {'--pipeline-windows':'2','--trim-stage-weights':None}"""
    out, i = {}, 0
    while i < len(pairs):
        flag = pairs[i]
        if flag in VALUE_FLAGS:
            n = VALUE_FLAGS[flag]
        else:  # unknown flag: it takes a value iff the next token is not another flag
            n = 1 if i + 1 < len(pairs) and not pairs[i + 1].startswith("--") else 0
        out[flag] = pairs[i + 1] if n == 1 else None
        i += 1 + n
    return out


def apply_args(args, sets, unsets):
    """Replace/remove flag(+value) pairs in an engine args list, keeping everything else in order."""
    res, i = [], 0
    while i < len(args):
        a = args[i]
        if a in unsets:
            i += 2 if _takes_value(args, i) else 1        # drop the stranded value too
            continue
        if a in sets:
            v = sets[a]
            res.append(a)
            if v is not None:
                res.append(str(v))
            i += 2 if _takes_value(args, i) else 1
            continue
        res.append(a)
        i += 1
    for f, v in sets.items():          # not already present -> append
        if f not in res:
            res.append(f)
            if v is not None:
                res.append(str(v))
    return res


def stop():
    # NOTE the engine sets its own process title: `comm` is **strata-host**, not `strata`, so
    # `pkill -x strata` matches nothing. Killing server.py does tear the child down, but pinning the
    # name here means an orphan cannot keep 8 GB of VRAM hostage.
    subprocess.run(["pkill", "-f", "serve/[s]erver.py"])
    subprocess.run(["pkill", "-x", "strata-host"])
    subprocess.run(["pkill", "-x", "strata"])
    for _ in range(30):
        if subprocess.run(["pgrep", "-f", "[s]erve/server.py"], capture_output=True).returncode != 0 \
                and subprocess.run(["pgrep", "-x", "strata-host"], capture_output=True).returncode != 0:
            break
        time.sleep(2)
    time.sleep(3)


def start(cpuset=None):
    """Launch the server. With `cpuset` (e.g. '0-7,12-19') the whole process tree is pinned by the
    KERNEL, not just by the engine's own per-thread pins: every thread inherits the mask, including the
    ROCm driver threads and the python server, and the engine is written to respect it - it drops
    --pool-cores entries 'the process may not use' and widens helper threads only to 'the set the
    process was started with (a taskset is kept)'."""
    env = {"ROCM_PATH": "/opt/rocm-5.7.0", "LD_LIBRARY_PATH": "/opt/rocm-5.7.0/lib",
           "PATH": "/usr/local/bin:/usr/bin:/bin", "HOME": str(Path.home())}
    cmd = [str(T / ".venv/bin/python"), "serve/server.py", "--engine", "strata",
           "--config", CFG.name, "--port", str(PORT)]
    if cpuset:
        cmd = ["taskset", "-c", cpuset] + cmd
    with open(RUNLOG, "w") as log:
        subprocess.Popen(cmd, cwd=str(T), env=env, stdout=log, stderr=subprocess.STDOUT,
                         start_new_session=True)


def show_affinity(want=None):
    """Prove the pinning from /proc: the engine process mask and the mask of every one of its threads.
    The engine pins its own workers, so a per-thread histogram is the only way to see who is where."""
    out = {}
    pids = subprocess.run(["pgrep", "-x", "strata-host"], capture_output=True, text=True).stdout.split()
    if not pids:   # older/newer title, or the title was not set: fall back to the binary path
        pids = subprocess.run(["pgrep", "-f", "build-q4lite/[s]trata"], capture_output=True, text=True).stdout.split()
    for pid in pids:
        try:
            proc = Path("/proc") / pid
            pmask = (proc / "status").read_text().split("Cpus_allowed_list:")[1].split("\n")[0].strip()
            threads = {}
            for t in (proc / "task").iterdir():
                try:
                    m = (t / "status").read_text().split("Cpus_allowed_list:")[1].split("\n")[0].strip()
                except Exception:
                    continue
                threads[m] = threads.get(m, 0) + 1
            out[pid] = (pmask, threads)
        except Exception:
            pass
    if not out:
        print("  affinity: no `strata` process found")
        return
    for pid, (pmask, threads) in out.items():
        print(f"  engine pid {pid}: process mask = {pmask}")
        for m, n in sorted(threads.items(), key=lambda kv: -kv[1]):
            print(f"     {n:3d} thread(s) -> {m}")
    if want:
        # /proc/<engine>/status shows the MAIN thread's mask, which the engine re-pins to the host core
        # (CPU 0), so it is NOT the inherited taskset. The server.py parent is never re-pinned: its mask
        # is the taskset, and every thread inherits it. Check that, plus that no thread escaped the mask.
        srv = subprocess.run(["pgrep", "-f", "[s]erve/server.py"], capture_output=True, text=True).stdout.split()
        got = None
        if srv:
            try:
                got = (Path("/proc") / srv[0] / "status").read_text()\
                      .split("Cpus_allowed_list:")[1].split("\n")[0].strip()
            except Exception:
                got = None
        norm = lambda s: {int(x) for r in s.split(",")
                          for x in (range(int(r.split("-")[0]), int(r.split("-")[-1]) + 1) if "-" in r else [r])}
        print("  server.py mask (the inherited taskset, never re-pinned):", got)
        print("  OS mask matches the requested set:", "YES" if got and norm(got) == norm(want) else f"NO (got {got})")
        escaped = [f"{pid}:{m}" for pid, (_, th) in out.items() for m in th if not norm(m) <= norm(want)]
        print("  threads outside the mask:", escaped or "none - the kernel is holding every thread inside")
    return out


def wait_ready(timeout=900):
    t0 = time.time()
    while time.time() - t0 < timeout:
        try:
            with urllib.request.urlopen(f"http://127.0.0.1:{PORT}/v1/models", timeout=5) as r:
                if r.status == 200:
                    return True
        except Exception:
            pass
        time.sleep(5)
    return False


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--label", default="")
    # one quoted string, not nargs="*": argparse stops consuming at the next token that looks like an
    # option, and every flag here starts with "--".
    #   ./ab.py --set "--pipeline-windows 2 --trim-stage-weights" --unset "--pool-workers"
    ap.add_argument("--set", default="", dest="sets")
    ap.add_argument("--unset", default="", dest="unsets")
    ap.add_argument("--rounds", type=int, default=3)
    ap.add_argument("--bench-only", action="store_true")
    # engine environment variables, written into the config's "env" map:
    #   ./ab.py --env "STRATA_MTP_STAGE0=1"      ./ab.py --unset-env "STRATA_MTP_STAGE0"
    ap.add_argument("--env", default="", dest="envs")
    ap.add_argument("--unset-env", default="", dest="unenvs")
    # OS-level pin of the whole process tree at launch (the kernel enforces it, every thread inherits):
    #   ./ab.py --taskset "0-7,12-19"
    ap.add_argument("--taskset", default="", dest="cpuset",
                    help="launch the server under taskset -c LIST, so the affinity is enforced by the OS")
    ap.add_argument("--cases", default="std", choices=("std", "long", "both"),
                    help="which bench.py case set to run (long = 8k/14k cells, what --kv-resident needs)")
    ap.add_argument("--show-affinity", action="store_true", dest="show_aff",
                    help="print the engine process mask and a per-thread mask histogram from /proc, then exit")
    a = ap.parse_args()

    if a.show_aff and not a.cpuset:
        show_affinity()
        return 0

    cfg = json.loads(CFG.read_text(encoding="utf-8-sig"))
    if not a.bench_only:
        sets = parse_set(a.sets.split())
        cfg["args"] = apply_args(cfg["args"], sets, set(a.unsets.split()))
        bad = orphans(cfg["args"])
        if bad:
            sys.exit(f"ab.py produced a broken arg list - stranded values at {bad}.\n"
                     f"  Add the flag to VALUE_FLAGS in ab.py (it consumes a value) and retry.")
        env = dict(cfg.get("env") or {})
        for pair in filter(None, a.envs.replace(",", " ").split()):
            k, _, v = pair.partition("=")
            env[k] = v
        for k in a.unenvs.replace(",", " ").split():
            env.pop(k, None)
        if env:
            cfg["env"] = env
        else:
            cfg.pop("env", None)
        if a.envs or a.unenvs:
            print(f"  env now: {env}")
        CFG.write_text(json.dumps(cfg, indent=1), encoding="utf-8")
        print(f"  args now: {' '.join(cfg['args'])[:300]}")
        stop()
        start(a.cpuset or None)
        if not wait_ready():
            print("  SERVER DID NOT COME UP"); print(subprocess.run(
                ["tail", "-20", RUNLOG], capture_output=True, text=True).stdout)
            return 1
        time.sleep(4)
        if a.cpuset:
            print(f"\n  --- OS-level pin requested: {a.cpuset} ---")
            show_affinity(a.cpuset)

    print(f"\n=== {a.label or 'run'} ===")
    r = subprocess.run(["python3", str(WORK / "bench.py"),
                        "--rounds", str(a.rounds), "--label", a.label or "", "--cases", a.cases],
                       cwd=str(WORK))
    # did the engine actually take the pipeline? say so rather than leave it to be guessed
    tail = ENV.read_text(errors="replace")[-4000:] if ENV.exists() else ""
    for kw in ("pipeline", "pool workers", "pool_workers", "expert pool", "CPU workers", "aux cpus"):
        for line in tail.splitlines():
            if kw in line.lower():
                print(f"  engine said: {line.strip()[:170]}")
                break
    return r.returncode


if __name__ == "__main__":
    sys.exit(main())
