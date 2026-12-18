#!/usr/bin/env bash
# 02_preflight.sh — prove the toolchain can target gfx803 BEFORE the 30-45 minute engine build.
# Mirrors setup.py's hip_probe(), then compiles a device TU that exercises what THIS release builds:
# a 64-lane wavefront, the wave64-safe `alignas(16) __shared__` order the tree uses, and a wave shuffle.
# Run AFTER 01_install_rocm57.sh (the engine tree is only needed for step 4b).
#
# Env: STRATA_WORK (default $HOME/inferencepolaris)
set -uo pipefail
WORK="${STRATA_WORK:-$HOME/inferencepolaris}"
R=/opt/rocm-5.7.0
SRC="$WORK/strata-pr8648"
export PATH="$R/bin:$R/llvm/bin:$PATH"
export LD_LIBRARY_PATH="$R/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
fail=0

echo "=== 1. ROCm identity ==="
echo -n "  hipconfig --version : "; "$R/bin/hipconfig" --version 2>&1 | tail -1
echo -n "  clang               : "; "$R/llvm/bin/clang++" --version 2>&1 | head -1
# `grep -oE '^[0-9]+'` never matched: the line is "cmake version 3.28.3", so the digits are NOT at the
# start and cm was always empty - this check failed on every box since it was written. sed reads all of
# stdin, so it is also immune to the pipefail/SIGPIPE trap.
cm=$(cmake --version 2>/dev/null | sed -n '1s/^[^0-9]*\([0-9][0-9]*\).*/\1/p')
cm=${cm:-0}
if [ "${cm:-0}" -ge 1 ] && [ "${cm:-0}" -lt 4 ]; then echo "  OK: CMake major $cm (< 4 required)"; else echo "  FAIL: CMake major ${cm:-?} - ROCm 5.7 needs CMake 3"; fail=1; fi

echo "=== 2. rocminfo sees the Polaris cards ==="
if "$R/bin/rocminfo" 2>/dev/null | grep "gfx8" >/dev/null; then
  "$R/bin/rocminfo" 2>/dev/null | grep -E "gfx8|Marketing Name" | head -4 | sed 's/^/  /'
else
  echo "  FAIL: rocminfo lists no gfx8 card"; fail=1
fi

echo "=== 3. hip_probe equivalent (setup.py's own 2-line test) ==="
T=$(mktemp -d)
printf '#include <hip/hip_runtime.h>\n__global__ void probe(int* out) { *out = 1; }\n' > "$T/probe.cu"
if "$R/llvm/bin/clang++" -x hip -c -std=c++17 --offload-arch=gfx803 \
     --rocm-path="$R" --rocm-device-lib-path="$R/amdgcn/bitcode" \
     -isystem "$R/include" "$T/probe.cu" -o "$T/probe.o" 2>"$T/probe.err"; then
  echo "  OK: the gfx803 object built ($(stat -c%s "$T/probe.o") bytes)"
else
  echo "  FAIL:"; tail -15 "$T/probe.err"; fail=1
fi

echo "=== 4. a device TU with the wave64 idioms this tree uses ==="
# Releases <=3 compiled PR #8648's Inkling-2 backend here. That engine is NOT built by this release
# (-DSTRATA_BUILD_INKLING2=OFF) and its gfx803 support was the PR's, which the tree no longer carries -
# upstream's copy uses `__shared__ alignas(16)`, the attribute order ROCm 5.7's clang rejects
# ("alignas attribute cannot be applied to types"), so the old step now fails on an unrelated component.
# What matters for THIS release is that the compiler and device libs can build the wave64 idioms the
# engine uses: alignas BEFORE __shared__, a wave shuffle, and a 64-lane wavefront.
cat > "$T/wave64.cu" <<'CU'
#include <hip/hip_runtime.h>
__global__ void wave64_probe(float* out) {
    alignas(16) __shared__ float sh[64];        // the order the tree uses (PR #8648's fix)
    const int lane = threadIdx.x & 63;
    sh[lane] = (float) lane;
    __syncthreads();
    // ROCm 5.7 spells the wave shuffle __shfl_xor (the tree's __shfl_xor_sync spelling is mapped onto it
    // by platform/hip_compat/strata_hip.h), so the probe uses the runtime's own name here.
    float v = sh[lane] + __shfl_xor(sh[lane], 16, 64);   // HIP 5.7: (var, lane_mask, width)
    static_assert(__AMDGCN_WAVEFRONT_SIZE == 64, "gfx803 is a 64-lane wavefront");
    out[threadIdx.x] = v;
}
CU
if "$R/llvm/bin/clang++" -x hip -c -O2 -std=c++20 --offload-arch=gfx803 \
     --rocm-path="$R" --rocm-device-lib-path="$R/amdgcn/bitcode" \
     -isystem "$R/include" "$T/wave64.cu" -o "$T/wave64.o" 2>"$T/wave64.err"; then
  echo "  OK: the wave64 idioms compile for gfx803 ($(stat -c%s "$T/wave64.o") bytes)"
else
  echo "  FAIL:"; tail -15 "$T/wave64.err"; fail=1
fi

echo "=== 4b. the engine tree (03_get_strata.sh) ==="
if [ -d "$SRC/engine" ]; then
  echo "  OK: $SRC/engine present"
  if grep -q "STRATA_HIP_GFX906" "$SRC/engine/CMakeLists.txt" 2>/dev/null; then
    echo "  OK: the wave64 (STRATA_HIP_GFX906) backend is in the tree"
  else
    echo "  FAIL: the tree has no STRATA_HIP_GFX906 backend - is this the right checkout?"; fail=1
  fi
else
  echo "  NOTE: $SRC/engine missing - 03_get_strata.sh has not run yet (fine before it)"
fi

echo "=== 5. KFD compute access ==="
if [ -r /dev/kfd ]; then echo "  OK: /dev/kfd readable"; else echo "  FAIL: /dev/kfd not readable (the render/video groups)"; fail=1; fi

say() { printf '%s\n' "$*"; }
if [ $fail -eq 0 ]; then say "PREFLIGHT PASSED - continue with 04_build_engine.sh"; else say "PREFLIGHT FAILED"; fi
exit $fail
