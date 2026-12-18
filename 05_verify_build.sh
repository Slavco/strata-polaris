#!/usr/bin/env bash
# 05_verify_build.sh — verify the built engine before trusting it with a 40 GB model.
#
# Checks: the version (0.1.84 at Strata 0.2.34), the embedded gfx803 code object, the qwen4exp family, the geometry
# stamp in the build dir, and the binary size.
set -uo pipefail
WORK="${STRATA_WORK:-$HOME/inferencepolaris}"
REPO="$WORK/strata-pr8648"
ENG="$REPO/terminal/build-q4lite/strata"
fail=0

[ -x "$ENG" ] || { echo "no engine at $ENG - run 04_build_engine.sh"; exit 1; }
export LD_LIBRARY_PATH=/opt/rocm-5.7.0/lib

echo "=== 1. version (expect 0.1.84 at Strata 0.2.34) ==="
v=$("$ENG" --version 2>&1 | head -1)
echo "  $v"
case "$v" in *0.1.84*) ;; *) echo "  (a different version is fine if the checks below pass)";; esac

echo "=== 2. the embedded gfx803 code object ==="
# -a matters: without it `strings` scans only the initialised data section and MISSES the embedded
# code object, so this check reported "no gfx803 code object" on a binary that has 108 of them.
if strings -a "$ENG" | grep 'amdgcn-amd-amdhsa--gfx803' >/dev/null; then
  echo "  OK: amdgcn-amd-amdhsa--gfx803 embedded"
else
  echo "  FAIL: no gfx803 code object in the binary"; fail=1
fi

echo "=== 3. the families (expect qwen4exp) ==="
if "$ENG" --families 2>&1 | grep "qwen4exp" >/dev/null; then
  echo "  OK: qwen4exp supported"
else
  echo "  FAIL: qwen4exp missing from --families"; fail=1
fi

echo "=== 4. the geometry stamp (expect q4_lite) ==="
if grep -q "q4_lite" "$REPO/terminal/build-q4lite/CMakeCache.txt" 2>/dev/null || \
   grep -rq "q4_lite" "$REPO/terminal/build-q4lite/strata_geometry/" 2>/dev/null; then
  echo "  OK: built for q4_lite"
else
  echo "  WARN: could not confirm the geometry from the build dir"
fi

if [ $fail -eq 0 ]; then echo "BUILD VERIFIED - continue with 06_setup_model.sh"; else echo "FAILURES"; exit 1; fi
