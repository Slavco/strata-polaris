#!/usr/bin/env python3
"""Pin the shipped run config, so an experiment cannot survive its own cleanup.

Why this exists (session 8): a probe script's restore line referenced an undefined variable, so
`cp "$OUT/config.ship.json" "$CFG"` silently did nothing. The experiment's `STRATA_HEAD_Q8_0=1`
stayed in the run config, and every later "restore from my saved copy" restored the CONTAMINATED
copy - because the copies were made from the already-contaminated file. Eight restarts and one
wrong conclusion later ("the shipped config no longer starts") the real cause was one env var.

Made worse by `serve/server.py`, which REWRITES the run config on start: it dropped the two
non-STRATA vars we had set (HIP_LAUNCH_BLOCKING, STRATA_VERIFY_DEBUG) and kept STRATA_HEAD_Q8_0,
so the surviving config looked clean at a glance and only the engine log gave it away.

  save     pin the current config as the reference (do this when you ship a change)
  verify   exit non-zero if the config drifted from the pin, and show the diff   (the audit runs this)
  restore put the config back to the pin
  show     print the pin's env / args

The pin lives in $WORK as strata-run-config.<basename>.pinned (+ .sha256).
"""
import argparse
import hashlib
import json
import os
import shutil
import sys

WORK = os.environ.get("STRATA_WORK", os.path.expanduser("~/inferencepolaris"))
DEFAULT_CFG = os.path.join(
    WORK, "strata-pr8648/terminal/strata-qwen4-35b-a3b-gsq-rco-iq3_s.json")


def pin_path(cfg: str) -> str:
    # NOT next to the config: that is inside the git work tree, and an untracked file there trips the
    # audit's "working tree is clean" gate. The pin is machine state, so it lives in $WORK.
    return os.path.join(WORK, "strata-run-config." + os.path.basename(cfg) + ".pinned")


def digest(path: str) -> str:
    with open(path, "rb") as f:
        return hashlib.sha256(f.read()).hexdigest()


def load(path: str) -> dict:
    # utf-8-sig: the config is written with a BOM by the control layer
    with open(path, encoding="utf-8-sig") as f:
        return json.load(f)


def norm(d: dict) -> dict:
    """Compare on content, not on formatting or key order."""
    return json.loads(json.dumps(d, sort_keys=True))


def diff(ref: dict, cur: dict):
    out = []
    keys = sorted(set(ref) | set(cur))
    for k in keys:
        a, b = ref.get(k, "<absent>"), cur.get(k, "<absent>")
        if k == "env" and isinstance(a, dict) and isinstance(b, dict):
            for e in sorted(set(a) | set(b)):
                x, y = a.get(e, "<absent>"), b.get(e, "<absent>")
                if x != y:
                    out.append(f"env {e}: pinned={x} now={y}")
        elif k == "args" and isinstance(a, list) and isinstance(b, list):
            if a != b:
                only_new = [x for x in b if x not in a]
                only_old = [x for x in a if x not in b]
                if only_new:
                    out.append(f"args added: {only_new}")
                if only_old:
                    out.append(f"args removed: {only_old}")
        elif a != b:
            out.append(f"{k}: pinned={a!r} now={b!r}")
    return out


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("what", choices=["save", "verify", "restore", "show"])
    ap.add_argument("--config", default=DEFAULT_CFG)
    a = ap.parse_args()
    cfg, pin = a.config, pin_path(a.config)

    if a.what == "save":
        shutil.copy2(cfg, pin)
        with open(pin + ".sha256", "w") as f:
            f.write(digest(pin) + "  " + os.path.basename(pin) + "\n")
        d = load(pin)
        print(f"pinned {cfg}")
        print(f"  env  : {sorted((d.get('env') or {}).items())}")
        print(f"  sha256 {digest(pin)[:16]}...")
        return 0

    if not os.path.exists(pin):
        print(f"FAIL: no pin at {pin} - run `config_snapshot.py save` once the config is right")
        return 2

    if a.what == "show":
        d = load(pin)
        print(json.dumps({"env": d.get("env"), "layer_split": d.get("layer_split"),
                          "args": d.get("args")}, indent=1))
        return 0

    if a.what == "restore":
        shutil.copy2(pin, cfg)
        print(f"restored {cfg} from the pin ({digest(cfg)[:16]}...)")
        return 0

    # verify
    d_ref, d_cur = norm(load(pin)), norm(load(cfg))
    if digest(pin) != open(pin + ".sha256").read().split()[0]:
        print("FAIL: the pin file itself does not match its recorded sha256")
        return 1
    if d_ref == d_cur:
        print(f"ok: the run config matches its pin ({digest(cfg)[:16]}...)")
        return 0
    print("FAIL: the run config has drifted from its pin - an experiment left something behind:")
    for line in diff(d_ref, d_cur):
        print("  " + line)
    print("  fix: python3 config_snapshot.py restore   (then restart the server)")
    return 1


if __name__ == "__main__":
    sys.exit(main())
