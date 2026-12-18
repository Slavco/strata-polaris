#!/usr/bin/env python3
"""run_calibrate.py — run Strata's own hardware tuner on the Qwen4 run config.

`./setup.sh --calibrate` calibrates the install's DEFAULT config, which on this box was the stale
Qwen3.8-Flash-Next one (its model files are gone), so it failed on a missing mmproj. This calls the
very same setup.calibrate_config() on the config we actually run.

It measures the PCIe share, the draft depth, the CPU threads, the expert cache and (on 2+ cards) the
prompt chunks, 3 rounds each, ~15-30 min, and writes the winners into the config's args/env.

    ./run_calibrate.py [path-to-config.json]

MUST run under the terminal venv - setup.calibrate_config() imports jinja2, and the system python3
does not have it. Under system python3 it fails fast with "No module named 'jinja2'" and leaves the
config untouched:

    .../terminal/.venv/bin/python run_calibrate.py

Results are cached per hardware_key() and tagged with the engine_key() they were measured on, so an
engine rebuild invalidates them. A non-zero exit means the tuning did not finish - do NOT read an
unchanged args list as "the defaults were already fastest".
"""
import json
import pathlib
import sys

import os
TERMINAL = pathlib.Path(os.environ.get("STRATA_WORK", os.path.expanduser("~/inferencepolaris"))) / "strata-pr8648" / "terminal"
sys.path.insert(0, str(TERMINAL))
import setup  # noqa: E402

cfg = pathlib.Path(sys.argv[1]) if len(sys.argv) > 1 else (
    TERMINAL / "strata-qwen4-35b-a3b-gsq-rco-iq3_s.json")

if not cfg.is_file():
    sys.exit(f"no config at {cfg}")

before = json.loads(cfg.read_text(encoding="utf-8-sig"))
print("calibrating:", cfg.name, flush=True)
print("  args before:", " ".join(before["args"]), flush=True)

ok = setup.calibrate_config(cfg)

after = json.loads(cfg.read_text(encoding="utf-8-sig"))
print("\nCALIBRATE_RESULT", "ok" if ok else "failed", flush=True)
print("  args after :", " ".join(after["args"]), flush=True)
print("  env after  :", after.get("env"), flush=True)
changed = [a for a in after["args"] if a not in before["args"]]
print("  new/changed:", " ".join(changed) or "(none)", flush=True)
if not ok:
    print("\nCALIBRATION DID NOT FINISH - the config is unchanged. Read the log above;"
          " an unchanged args list here does NOT mean the defaults were fastest.", file=sys.stderr)
sys.exit(0 if ok else 1)
