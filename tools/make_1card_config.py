#!/usr/bin/env python3
"""make_1card_config.py — derive a ONE-GPU run config from a two-card one, correctly.

A one-card start on gfx803 needs three things that are easy to forget, and each of them fails in a way
that does not look like the thing that is wrong:

  --lookup-max-t 8     WITHOUT IT THE START HANGS. One stage holds all 40 layers; the default 12-token
                       suffix window is captured (65 ms) and then capture_commit() never returns - the
                       GPU sits at 100%, the server prints "still starting", /v1/models never answers.
                       With windows 1,2,3,4,5,8 the default batched commit is fine.
                       (STRATA_COMMIT_BATCH=0 is NOT the fix: it starts and then refuses windows > 8.)
  --yarn-orig-ctx N    the file's declared context. Without it a --max-context past the family default
                       (262144) logs a warning on every stage - a false positive, but it hides real ones.
  --pool-workers 11    the engine's own recommendation on a 2-socket box; on the XXS endpoint decode is
                       neutral and the cold prompt is +10%. Also removes the startup pool warning.

and the device selection belongs in the config, NOT in the environment: server.py derives
HIP_VISIBLE_DEVICES for the engine from the `gpu` key, so exporting it yourself is overwritten.

    make_1card_config.py --config strata-....json --gpu 0
    make_1card_config.py --config strata-....json --gpu 1 --out strata-...1cardB.json
    make_1card_config.py --check strata-...1card.json      # verify a hand-made one-card config

The tool never starts anything and never edits the source config; it writes a new file and prints what it
changed. Exit 0 on success, 2 on a usage error, 1 when --check finds a missing flag.
"""
import argparse
import json
import os
import pathlib
import sys

LOOKUP_MAX_T = 8          # the one-card ceiling: windows 1,2,3,4,5,8 (see the docstring)
POOL_WORKERS = 11         # D-021: the engine's recommendation on this box, measured decode-neutral on XXS


def flag_value(args, name):
    """The value of `--name VALUE` in an args list, or None. A bare flag (no value) returns ''."""
    if name not in args:
        return None
    i = args.index(name)
    if i + 1 < len(args) and not args[i + 1].startswith("--"):
        return args[i + 1]
    return ""


def set_flag(args, name, value):
    """Set `--name value`, appending it if absent. Returns (args, what_happened)."""
    if name in args:
        i = args.index(name)
        old = flag_value(args, name)
        if i + 1 < len(args) and not args[i + 1].startswith("--"):
            args[i + 1] = str(value)
        else:
            args.insert(i + 1, str(value))
        return args, f"{name} {old} -> {value}" if old != str(value) else f"{name} {value} (kept)"
    args.extend([name, str(value)])
    return args, f"{name} {value} (added)"


def derive(src, gpu, out, workers, yarn_ctx, max_context):
    cfg = json.loads(pathlib.Path(src).read_text())
    if "args" not in cfg or not isinstance(cfg["args"], list):
        raise SystemExit(f"{src}: no `args` list - not a Strata run config")
    args = list(cfg["args"])
    changes = []

    args, w = set_flag(args, "--lookup-max-t", LOOKUP_MAX_T)
    changes.append(w)

    # --pipeline-windows overlaps the TWO stages across windows; one stage has nothing to overlap, and the
    # second verifier it arms is a second set of window buffers for no gain. Drop it (the engine clamps 2
    # and ignores it on one stage, but a config that claims a two-stage lever is a config that lies).
    if "--pipeline-windows" in args:
        i = args.index("--pipeline-windows")
        drop = [args.pop(i)]
        if i < len(args) and not args[i].startswith("--"):
            drop.append(args.pop(i))
        changes.append(" ".join(drop) + " (removed - it overlaps two stages, inert on one)")
    if workers:
        args, w = set_flag(args, "--pool-workers", workers)
        changes.append(w)

    ctx = max_context or flag_value(args, "--max-context")
    if yarn_ctx:
        args, w = set_flag(args, "--yarn-orig-ctx", yarn_ctx)
        changes.append(w)
    elif flag_value(args, "--yarn-orig-ctx") is None:
        changes.append("--yarn-orig-ctx MISSING - a --max-context past 262144 will warn on every stage "
                       "(pass --yarn-orig-ctx with the file's declared context)")
    if max_context:
        args, w = set_flag(args, "--max-context", max_context)
        changes.append(w)

    cfg["args"] = args
    cfg["gpu"] = [gpu]
    # `layer_split` is inert on one GPU; "auto" keeps the file honest instead of claiming a boundary
    if "layer_split" in cfg:
        changes.append(f"layer_split {cfg['layer_split']} -> auto (inert on one GPU)")
        cfg["layer_split"] = "auto"

    out = pathlib.Path(out)
    if "log" in cfg:
        old_log = cfg["log"]
        cfg["log"] = str(out.with_suffix(".log"))
        changes.append(f"log {pathlib.Path(old_log).name} -> {pathlib.Path(cfg['log']).name}")
    out.parent.mkdir(parents=True, exist_ok=True)
    out.write_text(json.dumps(cfg, indent=1) + "\n")
    return cfg, changes, ctx


def check(path):
    """Assert a config is startable on one GPU. Returns a list of problems (empty = good)."""
    cfg = json.loads(pathlib.Path(path).read_text())
    args = cfg.get("args") or []
    problems = []
    gpu = cfg.get("gpu")
    if not (isinstance(gpu, list) and len(gpu) == 1 and isinstance(gpu[0], int)):
        problems.append(f"gpu is {gpu!r}, a one-card config needs exactly one int, e.g. [0]")
    v = flag_value(args, "--lookup-max-t")
    if v in (None, ""):
        problems.append("no --lookup-max-t: a single-stage start HANGS after 'captured the 12-token window'")
    else:
        try:
            if int(v) > LOOKUP_MAX_T:
                problems.append(f"--lookup-max-t {v} > {LOOKUP_MAX_T}: the one-card commit cannot cover it")
        except ValueError:
            problems.append(f"--lookup-max-t {v!r} is not a number")
    if flag_value(args, "--yarn-orig-ctx") in (None, ""):
        problems.append("no --yarn-orig-ctx: a --max-context past 262144 warns on every stage")
    pw = flag_value(args, "--pool-workers")
    if pw in (None, ""):
        problems.append("no --pool-workers: the engine's 2-socket warning fires at start")
    if not problems:
        print(f"  OK  {path}: gpu {gpu}, --lookup-max-t {v}, --pool-workers {pw}, "
              f"--max-context {flag_value(args, '--max-context')}, "
              f"--yarn-orig-ctx {flag_value(args, '--yarn-orig-ctx')}")
    return problems


def main():
    ap = argparse.ArgumentParser(description="derive (or check) a one-GPU Strata run config")
    ap.add_argument("--config", help="the two-card run config to derive from")
    ap.add_argument("--gpu", type=int, choices=(0, 1), help="the card the one-GPU endpoint runs on")
    ap.add_argument("--out", help="where to write it (default: beside the source, <stem>.gpu<N>.json)")
    ap.add_argument("--pool-workers", type=int, default=POOL_WORKERS,
                    help=f"the pool worker count (default {POOL_WORKERS}; 0 leaves the source's value)")
    ap.add_argument("--yarn-orig-ctx", type=int, default=None,
                    help="the GGUF's declared context (keeps the source's value when omitted)")
    ap.add_argument("--max-context", type=int, default=None, help="override --max-context")
    ap.add_argument("--check", metavar="CONFIG", help="only verify an existing one-card config")
    ap.add_argument("--json", action="store_true", help="print the derived path only (for scripts)")
    a = ap.parse_args()

    if a.check:
        problems = check(a.check)
        for p in problems:
            print(f"  FAIL  {p}")
        return 0 if not problems else 1
    if not a.config or a.gpu is None:
        ap.error("--config and --gpu are required (or use --check CONFIG)")

    src = pathlib.Path(a.config)
    out = pathlib.Path(a.out) if a.out else src.with_name(f"{src.stem}.gpu{a.gpu}.json")
    cfg, changes, ctx = derive(src, a.gpu, out, a.pool_workers or 0, a.yarn_orig_ctx, a.max_context)
    if a.json:
        print(out)
        return 0
    print(f"wrote {out}")
    for c in changes:
        print(f"  {c}")
    args = cfg["args"]
    print(f"  gpu {cfg['gpu']}  max-context {flag_value(args, '--max-context')}  "
          f"yarn-orig-ctx {flag_value(args, '--yarn-orig-ctx')}")
    problems = check(out)
    for p in problems:
        print(f"  WARNING  {p}")
    print("\nstart it with:  CFG=%s ./strata.sh start" % out.name)
    print("then verify:    python3 q4_check.py %s" % cfg.get("model_name", "<model id>"))
    return 0


if __name__ == "__main__":
    sys.exit(main())
