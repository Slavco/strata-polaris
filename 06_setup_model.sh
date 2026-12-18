#!/usr/bin/env bash
# 06_setup_model.sh — download Qwen4-35B-A3B GSQ-RCO IQ3_S from Hugging Face, prepare the pack
# (the experts + the trunk view + the tokenizer + the MTP runtime), and point the run config at
# the hand-built gfx803 engine.
#
# The model: ISTA-DASLab's GSQ-RCO IQ3_S GGUF (39.3 GB in 2 shards + a 0.9 GB mmproj). The pack
# preparation: setup splits the trunk view, extracts the experts (12.22 GiB), builds the 40x256
# expert profile and the MTP runtime from blk.40 INSIDE the model file (no download).
#
# The setup has no q4_lite engine for gfx803 (the signed feed has none, and the source-build path
# covers only hy4/inkling/ling32), so STRATA_ALLOW_NO_ENGINE=1 lets it prepare everything while
# the config points at OUR engine (06 fixes the config's exe/lib_dirs/gpu afterwards).
#
# Env: STRATA_WORK, STRATA_RELEASE, HF_HUB (the model repo, default ISTA-DASLab/Qwen4-35B-A3B-GSQ-RCO-GGUF)
set -uo pipefail
WORK="${STRATA_WORK:-$HOME/inferencepolaris}"
RELEASE="${STRATA_RELEASE:-$(cd "$(dirname "$0")" && pwd)}"
REPO="$WORK/strata-pr8648"
HF_HUB="${HF_HUB:-ISTA-DASLab/Qwen4-35B-A3B-GSQ-RCO-GGUF}"
MDIR="$WORK/models/ISTA-DASLab/Qwen4-35B-A3B-GSQ-RCO-GGUF"
BASE=https://huggingface.co/$HF_HUB/resolve/main

F1=Qwen4-35B-A3B-GSQ-RCO-IQ3_S-00001-of-00002.gguf
F2=Qwen4-35B-A3B-GSQ-RCO-IQ3_S-00002-of-00002.gguf
FM=mmproj-Qwen4-35B-A3B-BF16.gguf

mkdir -p "$MDIR" || exit 1

echo "=== 1. download the model files (39.3 GB, resumable; re-run to resume) ==="
for fn in "$F1" "$F2" "$FM"; do
  if [ -f "$MDIR/$fn" ] && [ "$(stat -c%s "$MDIR/$fn" 2>/dev/null)" -gt 1000000 ]; then
    echo "  $fn: present ($(stat -c%s "$MDIR/$fn" | awk '{printf "%.1f GB", $1/1e9}'))"
  else
    echo "  downloading $fn"
    curl -L -C - --retry 5 --retry-all-errors -o "$MDIR/$fn.part" "$BASE/$fn" \
      && mv "$MDIR/$fn.part" "$MDIR/$fn" || { echo "  DOWNLOAD FAILED: $fn"; exit 1; }
  fi
done
ls -la "$MDIR" | sed 's/^/  /'

echo "=== 2. the terminal venv (setup.py needs jinja2 et al) ==="
cd "$REPO/terminal" || exit 1
if [ ! -x .venv/bin/python ]; then
  python3 -m venv .venv && .venv/bin/pip install -q -U pip
  # setup.py installs its own deps on the first run; jinja2 is needed by the tuning path
  .venv/bin/pip install -q jinja2
fi

echo "=== 3. setup: the pack + the trunk view + the profile (STRATA_ALLOW_NO_ENGINE=1) ==="
export STRATA_ALLOW_NO_ENGINE=1
.venv/bin/python setup.py --yes --no-start \
  --family qwen4-35b-a3b --model GSQ-RCO-IQ3_S \
  --gguf-dir "$MDIR" \
  --mtp off --drafter off --vision cpu 2>&1 | tail -12

echo "=== 4. the MTP runtime from blk.40 inside the model file (no download) ==="
PREP="$WORK/Strata-data/models/qwen4-35b-a3b/prepared/GSQ-RCO-IQ3_S"
if [ -f "$PREP/trunk40-GSQ-RCO-IQ3_S.gguf" ] && [ ! -d "$PREP/mtp-rt-blk40" ]; then
  .venv/bin/python tools/qwen4_mtp_rt.py --gguf "$PREP/trunk40-GSQ-RCO-IQ3_S.gguf" \
    --out "$PREP/mtp-rt-blk40" --experts native 2>&1 | tail -3
else
  echo "  the MTP runtime already exists (or the trunk view is missing)"
fi

echo "=== 5. point the run config at OUR engine (the exe/lib_dirs/gpu) ==="
.venv/bin/python "$RELEASE/tools/apply_engine_config.py" \
  --config "$REPO/terminal/strata-qwen4-35b-a3b-gsq-rco-iq3_s.json" \
  --exe "$REPO/terminal/build-q4lite/strata" --gpus 0,1

echo "=== 6. the config check ==="
python3 - <<PYEOF
import json
c = json.load(open("$REPO/terminal/strata-qwen4-35b-a3b-gsq-rco-iq3_s.json"))
a = c["args"]
print("  exe:", c.get("exe", "MISSING"))
print("  gpu:", c.get("gpu"), " lib_dirs:", c.get("lib_dirs"))
print("  kv-resident:", a[a.index("--kv-resident")+1] if "--kv-resident" in a else "default")
print("  spec-min-p:", a[a.index("--spec-min-p")+1] if "--spec-min-p" in a else "default")
print("  pool-workers:", a[a.index("--pool-workers")+1] if "--pool-workers" in a else "default")
print("  env:", c.get("env"))
PYEOF
echo
echo "DONE - continue with ./strata.sh start (the first load takes ~2 min)"
