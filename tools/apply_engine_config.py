#!/usr/bin/env python3
"""apply_engine_config.py — point a Strata run config at OUR hand-built gfx803 engine.

Why this is needed: setup has no way to obtain a q4_lite engine for gfx803
(build_shape_engine_source covers only hy4/inkling/ling32, and the signed feed has no gfx803 build),
so with STRATA_ALLOW_NO_ENGINE=1 it writes a config whose `exe` is the unresolvable
`component:strata-q4-lite`, leaves `lib_dirs` EMPTY (the engine then cannot find ROCm), and picks a
single GPU. Every one of those has to be corrected - and setup rewrites the config on each run
(--mtp on, --calibrate, ...), so this is re-applied after each of them rather than hand-edited.

    ./apply_engine_config.py [--config PATH] [--exe PATH] [--gpus 0,1] [--dry-run]
"""
import argparse, json, shutil, sys
from pathlib import Path

import os
TERMINAL = Path(os.environ.get("STRATA_WORK", os.path.expanduser("~/inferencepolaris"))) / "strata-pr8648" / "terminal"
DEFAULT_CFG = TERMINAL / "strata-qwen4-35b-a3b-gsq-rco-iq3_s.json"
DEFAULT_EXE = TERMINAL / "build-q4lite" / "strata"
ROCM_LIB = "/opt/rocm-5.7.0/lib"


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--config", default=str(DEFAULT_CFG))
    ap.add_argument("--exe", default=str(DEFAULT_EXE))
    ap.add_argument("--gpus", default="0,1")
    ap.add_argument("--layer-split", default="auto")
    ap.add_argument("--dry-run", action="store_true")
    a = ap.parse_args()

    cfg_path = Path(a.config)
    if not cfg_path.is_file():
        sys.exit(f"no run config at {cfg_path}")
    if not Path(a.exe).is_file():
        sys.exit(f"engine binary not built yet: {a.exe}\n  (run scripts/07_build_q4lite_engine.sh)")

    cfg = json.loads(cfg_path.read_text(encoding="utf-8-sig"))
    before = {k: cfg.get(k) for k in ("exe", "lib_dirs", "gpu", "layer_split")}
    gpus = [int(x) for x in a.gpus.split(",") if x.strip() != ""]

    cfg["exe"] = str(a.exe)
    cfg["lib_dirs"] = [ROCM_LIB] if ROCM_LIB not in (cfg.get("lib_dirs") or []) else cfg["lib_dirs"]
    # one GPU -> "gpu": N ; several -> "gpu": [N, ...] plus an explicit split policy
    cfg["gpu"] = gpus[0] if len(gpus) == 1 else gpus
    if len(gpus) > 1:
        cfg["layer_split"] = a.layer_split
    cfg.setdefault("gpus_asked", True)

    changed = {k: (before[k], cfg.get(k)) for k in before if before[k] != cfg.get(k)}
    if not changed:
        print("  already correct, nothing to do")
        return 0
    for k, (old, new) in changed.items():
        print(f"  {k:12s} {old!r}  ->  {new!r}")
    if a.dry_run:
        print("  (--dry-run: not written)")
        return 0

    backup = cfg_path.with_suffix(cfg_path.suffix + ".before-engine-patch")
    shutil.copy2(cfg_path, backup)
    cfg_path.write_text(json.dumps(cfg, indent=1), encoding="utf-8")
    print(f"  written ({backup.name} keeps the previous copy)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
