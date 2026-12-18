#!/usr/bin/env python3
"""balance_split.py — find the layer boundary that balances the two cards, by measuring.

Why (RESULTS 27): with `--pipeline-windows 2` the two stages run DIFFERENT verify windows at the same
time, so decode throughput is bounded by the SLOWER stage, not by the sum of them. setup's `auto` split
balanced the model, not the machine: on this box it left stage 0 waiting 30.2 ms/window against stage 1's
25.0, i.e. ~8% of decode sitting on the table. The engine's own calibrator does sweep the split, but it
judges the PROMPT metric - and on a GGUF build that number is the prefix-cache path (RESULTS 26), so it
finds "no winner" every time.

Method: read the per-stage GPU wait from STRATA_SPLIT_TIMING=1 at a few candidate boundaries, model each
stage as (per-layer cost x layers) + the fixed head/drafter cost on the main stage, solve for the
boundary where the two stages take the same time, then MEASURE that candidate against the current one.
The model is only used to pick which candidates to measure - the decision is always a measurement.

    balance_split.py                      # sweep around the current split
    balance_split.py --candidates 23,21,20,19
    balance_split.py --dry-run            # print the plan and the model, change nothing
"""
import argparse, json, os, re, shutil, subprocess, sys, time
from pathlib import Path

WORK = Path(os.environ.get("STRATA_WORK", os.path.expanduser("~/inferencepolaris")))
TERMINAL = WORK / "strata-pr8648" / "terminal"
CFG = TERMINAL / "strata-qwen4-35b-a3b-gsq-rco-iq3_s.json"
ELOG = TERMINAL / "strata-qwen4-35b-a3b-gsq-rco-iq3_s.log"
STAGE = re.compile(r"stage (\d): \d+ windows; per window: wait for the GPU ([\d.]+) ms")
SUSTAINED = re.compile(r"SUSTAINED decode ([\d.]+) tok/s")
HEADLINE = re.compile(r"HEADLINE  decode ([\d.]+) tok/s")


AB = next((str(c) for c in [WORK / "ab.py", Path(__file__).resolve().parent / "ab.py",
                            WORK / "release-polaris" / "tools" / "ab.py",
                            WORK / "release" / "tools" / "ab.py"] if Path(c).is_file()), "ab.py")


def sh(cmd, cwd=str(WORK), timeout=2400):
    return subprocess.run(cmd, shell=True, cwd=cwd, capture_output=True, text=True, timeout=timeout).stdout


def read_cfg():
    return json.loads(CFG.read_text(encoding="utf-8-sig"))


def write_cfg(cfg):
    shutil.copy2(CFG, CFG.with_suffix(".json.before-split"))
    CFG.write_text(json.dumps(cfg, indent=1), encoding="utf-8")


def set_split(k: str):
    cfg = read_cfg()
    cfg["layer_split"] = k
    env = dict(cfg.get("env") or {})
    env["STRATA_SPLIT_TIMING"] = "1"
    cfg["env"] = env
    write_cfg(cfg)


def measure(label: str, rounds: int):
    """restart with the current config, bench, and return (sustained, stage0_ms, stage1_ms)."""
    sh(f'python3 "{AB}" --label split_{label} --rounds {rounds} > /tmp/balance_{label}.log 2>&1', timeout=3600)
    out = Path(f"/tmp/balance_{label}.log").read_text(errors="replace")
    sus = SUSTAINED.search(out) or HEADLINE.search(out)
    try:
        log = ELOG.read_bytes()[-400000:].decode("utf-8", "replace")
    except OSError:
        log = ""
    stages = {}
    for m in STAGE.finditer(log):
        stages[int(m.group(1))] = float(m.group(2))       # the last (most complete) reading wins
    return (float(sus.group(1)) if sus else float("nan")), stages


def solve(n_layers: int, pts):
    """pts: [(K, t0, t1)] -> (a0, a1, H, K*). a0/a1 = per-layer ms, H = the fixed main-stage cost."""
    if len(pts) < 2 or any(not p[1] or not p[2] for p in pts):
        return None
    (k1, t10, t11), (k2, t20, t21) = pts[0], pts[1]
    a0 = (t10 - t20) / (k1 - k2) if k1 != k2 else t10 / max(k1, 1)
    a1 = (t21 - t11) / (k1 - k2) if k1 != k2 else 0.0
    H = t11 - a1 * (n_layers - k1)
    if a0 <= 0 or a1 <= 0:
        return None
    kstar = (a1 * n_layers + H) / (a0 + a1)
    return a0, a1, H, kstar


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--candidates", default="", help="comma list of K values (the first layer of card 1)")
    ap.add_argument("--rounds", type=int, default=2)
    ap.add_argument("--layers", type=int, default=40, help="trunk layers (q4_lite Qwen4-35B-A3B: 40)")
    ap.add_argument("--dry-run", action="store_true")
    a = ap.parse_args()

    cfg = read_cfg()
    cur = str(cfg.get("layer_split", "auto"))
    print(f"  current layer_split: {cur}   (K = the FIRST layer of the second card)")

    if a.candidates:
        cands = [c.strip() for c in a.candidates.split(",") if c.strip()]
    else:
        base = int(cur) if cur.isdigit() else a.layers // 2
        cands = [cur if cur.isdigit() else str(base), str(base - 2), str(base - 4)]
        cands = list(dict.fromkeys([c for c in cands if 2 <= int(c) < a.layers]))
    print(f"  candidates to measure: {cands}")
    if a.dry_run:
        print("  (--dry-run: nothing restarted)")
        return 0

    results = []
    for k in cands:
        set_split(k)
        sus, stages = measure(f"k{k}", a.rounds)
        t0, t1 = stages.get(0, float("nan")), stages.get(1, float("nan"))
        print(f"  K={k:>3}: sustained {sus:5.1f} tok/s   stage0 {t0:5.2f} ms   stage1 {t1:5.2f} ms"
              f"   max {max([x for x in (t0, t1) if x == x] or [0]):5.2f}")
        results.append((k, sus, t0, t1))

    # the model, from the two arms with the widest separation, to suggest a better candidate
    pts = [(int(k), t0, t1) for k, _, t0, t1 in results if t0 == t0 and t1 == t1]
    extra = ""
    if len(pts) >= 2:
        s = solve(a.layers, sorted(pts, key=lambda p: -abs(p[0] - pts[0][0])))
        if s:
            a0, a1, H, kstar = s
            extra = (f"\n  model: card0 {a0:.3f} ms/layer, card1 {a1:.3f} ms/layer + {H:.2f} ms "
                     f"fixed (head + drafter) -> balanced at K={kstar:.1f}")
            cand2 = str(max(2, min(a.layers - 2, int(round(kstar)))))
            if cand2 not in [r[0] for r in results]:
                set_split(cand2)
                sus, stages = measure(f"k{cand2}", a.rounds)
                t0, t1 = stages.get(0, float("nan")), stages.get(1, float("nan"))
                print(f"  K={cand2:>3}: sustained {sus:5.1f} tok/s   stage0 {t0:5.2f} ms   stage1 {t1:5.2f} ms")
                results.append((cand2, sus, t0, t1))

    best = max(results, key=lambda r: (r[1] if r[1] == r[1] else -1))
    print(f"\n  best measured: K={best[0]} at {best[1]:.1f} tok/s")
    if best[0] != cur:
        set_split(best[0])
        cfg = read_cfg()
        env = dict(cfg.get("env") or {})
        env.pop("STRATA_SPLIT_TIMING", None)          # it costs a little; keep the shipped env clean
        cfg["env"] = env
        write_cfg(cfg)
        print(f"  layer_split -> {best[0]} (STRATA_SPLIT_TIMING removed; "
              f"{CFG.with_suffix('.json.before-split').name} keeps the old config)")
        print("  restart with ./strata.sh stop && ./strata.sh   and re-verify with q4_check.py")
    else:
        cfg = read_cfg(); env = dict(cfg.get("env") or {}); env.pop("STRATA_SPLIT_TIMING", None)
        cfg["env"] = env; write_cfg(cfg)
        print("  the current split is already the best measured")
    print(extra)
    return 0


if __name__ == "__main__":
    sys.exit(main())
