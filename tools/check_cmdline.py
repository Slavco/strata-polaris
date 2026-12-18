#!/usr/bin/env python3
"""check_cmdline.py — does the RUNNING engine actually have the args and env the run config says?

Why this exists (RESULTS 26): on a GGUF build `serve/qwen4_kind.py` STRIPS `--mtp`, `--spec`,
`--spec-min-p` and `--batch-mtp` from the config's args and re-appends its own, built from the
`qwen4_mtp_spec` key and the hardcoded `GGUF_SPEC_MIN_P`. So a run config can carry `--spec-min-p 0.7`
while the engine runs 0.5 - and three published A/Bs measured two identical engines without knowing.
The project already had the rule "verify CPU affinity from /proc, never from the flag list"; this is the
same rule applied to engine arguments.

Usage:
    check_cmdline.py                      # the shipped config, the running engine
    check_cmdline.py --config F --pid N
    check_cmdline.py --cmdline-file F     # a /proc/<pid>/cmdline dump (for tests / an offline box)

Exit 0 = the live engine matches the config (modulo the flags server.py is known to rewrite).
Exit 1 = something the config asks for is not in effect, or an env var did not reach the process.
"""
import argparse, json, os, pathlib, subprocess, sys

# Flags server.py rewrites on a GGUF build: the config's value is DECORATIVE, so a difference here is
# expected - but it must be VISIBLE, because it is the exact trap that voided three tuning A/Bs.
REWRITTEN = {"--spec", "--spec-min-p", "--mtp", "--batch-mtp"}
# Flags whose value comes from a config KEY rather than from args.
FROM_KEY = {"--layer-split": "layer_split"}
# Flags whose value takes an argument (used to pair flag -> value out of a flat list).
VALUE_FLAGS = {
    "--pack": 1, "--native": 1, "--native-dense-gguf": 1, "--mtp": 1, "--spec": 1, "--spec-min-p": 1,
    "--prefill": 1, "--vram-reserve-mib": 1, "--kv": 1, "--kv-resident": 1, "--max-context": 1,
    "--pool-cores": 1, "--pool-workers": 1, "--aux-cpus": 1, "--host-core": 1, "--expert-cache": 1,
    "--layer-split": 1, "--pcie-frac": 1, "--lookup-max-t": 1, "--lookup-sizes": 1,
    "--lookup-chain": 1, "--mtp-max-t": 1, "--mtp-window": 1, "--suffix-draft": 1, "--batch": 1,
    "--pipeline-windows": 1, "--expert-profile": 1, "--ram-experts-gb": 1, "--resident-experts": 1,
    "--conversation-cache-mib": 1, "--memory-limit-mib": 1, "--pcie-mode": 1, "--split-device": 1,
}


def pairs_of(argv):
    """flat argv -> {flag: value or None}, tolerant of unknown flags (value iff the next token is not a flag)"""
    out, i = {}, 0
    while i < len(argv):
        a = argv[i]
        if a.startswith("--"):
            n = VALUE_FLAGS.get(a)
            if n is None:
                n = 1 if (i + 1 < len(argv) and not argv[i + 1].startswith("--")) else 0
            out[a] = argv[i + 1] if n == 1 else None
            i += 1 + n
        else:
            i += 1
    return out


def engine_cmdline(pid):
    raw = pathlib.Path(f"/proc/{pid}/cmdline").read_bytes()
    return [x.decode("utf-8", "replace") for x in raw.split(b"\0") if x]


def engine_env(pid):
    raw = pathlib.Path(f"/proc/{pid}/environ").read_bytes()
    d = {}
    for x in raw.split(b"\0"):
        if not x:
            continue
        k, _, v = x.decode("utf-8", "replace").partition("=")
        d[k] = v
    return d


def find_engine():
    out = subprocess.run(["pgrep", "-x", "strata-host"], capture_output=True, text=True).stdout.split()
    return int(out[0]) if out else None


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--config", default=os.path.expanduser("~/inferencepolaris/strata-pr8648/terminal/"
                                                            "strata-qwen4-35b-a3b-gsq-rco-iq3_s.json"))
    ap.add_argument("--pid", type=int, default=0)
    ap.add_argument("--cmdline-file", default="")
    ap.add_argument("--quiet", action="store_true")
    a = ap.parse_args()

    cfg = json.loads(pathlib.Path(a.config).read_text(encoding="utf-8-sig"))
    want_args = cfg.get("args") or []
    want_env = dict(cfg.get("env") or {})

    if a.cmdline_file:
        live = [x for x in pathlib.Path(a.cmdline_file).read_text().split("\0") if x]
        live_env, pid = {}, 0
    else:
        pid = a.pid or find_engine()
        if not pid:
            print("  engine is not running - nothing to compare (start it, or pass --cmdline-file)")
            return 0
        live, live_env = engine_cmdline(pid), engine_env(pid)

    W, L = pairs_of(want_args), pairs_of(live)
    bad = 0

    # 1. args the config asks for that are NOT in the live command line
    missing = [f for f in W if f not in L and f not in REWRITTEN and f not in FROM_KEY]
    # 2. values that differ (same flag, different value) - same exclusion
    differ = [(f, W[f], L[f]) for f in W
              if f in L and W[f] is not None and L[f] is not None and W[f] != L[f]
              and f not in REWRITTEN and f not in FROM_KEY]
    # 3. the decorative ones: show config vs live
    deco = [(f, W.get(f), L.get(f)) for f in sorted(REWRITTEN) if f in W or f in L]
    # 4. key-driven flags
    keyed = []
    for flag, key in FROM_KEY.items():
        if key in cfg or flag in L:
            keyed.append((flag, cfg.get(key, "(key absent)"), L.get(flag, "(not in the engine)")))
    # 5. env that did not reach the process
    env_bad = [(k, v) for k, v in want_env.items() if live_env.get(k) != v]
    env_extra = [k for k in live_env if k.startswith("STRATA_") and k not in want_env
                 and k not in ("STRATA_HOME",)]

    if not a.quiet:
        print(f"  engine pid {pid or 'offline'}  config {os.path.basename(a.config)}")
    if missing:
        bad = 1
        print(f"  MISSING from the live engine ({len(missing)}): {' '.join(missing)}")
    if differ:
        bad = 1
        for f, w, l in differ:
            print(f"  DIFFERS: {f} config='{w}' live='{l}'")
    for flag, kv, lv in keyed:
        if str(kv) != str(lv):
            bad = 1
            print(f"  DIFFERS (from the config KEY '{flag[2:]}'): key='{kv}' live='{lv}'")
        elif not a.quiet:
            print(f"  ok key-driven: {flag} = {lv}")
    for f, w, l in deco:
        if w is not None and str(w) != str(l):
            print(f"  NOTE decorative: config {f}='{w}' but the engine runs '{l}' "
                  f"(server.py rewrites it - set the config KEY or GGUF_SPEC_MIN_P)")
        elif not a.quiet and l is not None:
            print(f"  ok rewritten-flag: {f} = {l}")
    if env_bad:
        bad = 1
        for k, v in env_bad:
            print(f"  ENV NOT IN THE PROCESS: {k}={v} (live: {live_env.get(k, 'absent')})")
    if env_extra and not a.quiet:
        print(f"  env in the process but not in the config: {', '.join(sorted(env_extra))}")
    if not bad and not a.quiet:
        print("  the live engine matches the config")
    return bad


if __name__ == "__main__":
    sys.exit(main())
