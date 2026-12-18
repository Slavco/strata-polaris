#!/usr/bin/env bash
# 04_build_engine.sh — build the q4_lite wave64 gfx803 engine for Qwen4-35B-A3B (30-45 min).
#
# Why THIS geometry: an engine is compiled for ONE model geometry and refuses a GGUF of another at
# load. Qwen4-35B-A3B's GGUF reports qwen4exp / block_count 41 / hidden 2048 / 256 experts top-8,
# which is exactly include/strata/core/geometries/q4_lite.hpp: "the trunk is 40 layers" + the MTP
# layer shipped inside the model file as blk.40 (40 trunk + 1 MTP = 41).
#
# Why wave64 (STRATA_HIP_GFX906): Polaris runs 64-lane waves; the repo's wave64 backend maps a CUDA
# warp to a logical half of the 64-lane wavefront, and the default wave32 HIP path needs RDNA.
# Why STRATA_BUILD_INKLING / INKLING2 = OFF: the Inkling sub-project is a separate engine (its own HIP
# backend, and upstream's version calls enable_language(CUDA) and dies on a no-nvcc box). It is not
# what this release runs, and since Release 4 the tree does not even carry the PR's Inkling gfx803 code.
# Why the shim: the wave64 backend targets HIP 7.14; ROCm 5.7 needs the compat shim
# (patches/strata_rocm57_shim.h, force-included).
#
#   ./04_build_engine.sh --use-prebuilt   # skip the build: install release/bin's verified engine
#
# The prebuilt path exists because the binary is the one artifact a reader cannot check by reading: bin/ ships
# strata + strata-vision + BUILD.json + SHA256SUMS, and --use-prebuilt runs bin/verify_bin.sh (hashes, version,
# gfx803 code inside, dependency closure) BEFORE installing anything. If it does not prove itself, nothing is
# copied and this step tells you to build from source instead.
#
# Env: STRATA_WORK, STRATA_RELEASE, STRATA_SHIM_DIR (see 03); BD= to build into a scratch dir.
set -uo pipefail
WORK="${STRATA_WORK:-$HOME/inferencepolaris}"
RELEASE="${STRATA_RELEASE:-$(cd "$(dirname "$0")" && pwd)}"
SHIM_DIR="${STRATA_SHIM_DIR:-$WORK/gfx803-wave64-shim}"
REPO="$WORK/strata-pr8648"
R=/opt/rocm-5.7.0
BD="${BD:-build-q4lite}"   # override to build a scratch dir and compare against the shipped binary
export ROCM_PATH=$R PATH="$R/bin:$R/llvm/bin:$PATH" LD_LIBRARY_PATH="$R/lib"

[ -d "$REPO/engine" ] || { echo "no repo at $REPO - run 03_get_strata.sh"; exit 1; }
[ -f "$SHIM_DIR/strata_rocm57_shim.h" ] || { echo "no shim at $SHIM_DIR - run 03_get_strata.sh"; exit 1; }

if [ "${1:-}" = "--use-prebuilt" ]; then
  BIN="$RELEASE/bin"
  echo "=== the prebuilt engine in $BIN ==="
  [ -d "$BIN" ] || { echo "  no bin/ in $RELEASE - build from source instead"; exit 1; }
  ( cd "$BIN" && ./verify_bin.sh ) || { echo "  the prebuilt engine does not verify - build from source instead"; exit 1; }
  mkdir -p "$REPO/terminal/$BD" "$REPO/terminal/engine"
  # replace by rename, never by overwriting: `cp` onto a RUNNING engine fails with "Text file busy" - and a
  # step that then printed "installed" would be the exact class of lie this project keeps finding. The rename
  # swaps the directory entry (allowed while the old inode executes) and the check below proves it landed.
  place() {   # place <src> <dst>
    local src="$1" dst="$2" tmp
    tmp="$(dirname "$dst")/.$(basename "$dst").new.$$"
    if ! cp "$src" "$tmp" || ! chmod +x "$tmp" || ! mv -f "$tmp" "$dst"; then
      rm -f "$tmp"; echo "  FAIL  could not install $dst"; return 1
    fi
    if [ "$(sha256sum "$src" | cut -d' ' -f1)" != "$(sha256sum "$dst" | cut -d' ' -f1)" ]; then
      echo "  FAIL  $dst does not match $src after install"; return 1
    fi
    return 0
  }
  place "$BIN/strata" "$REPO/terminal/$BD/strata" || exit 1
  place "$BIN/strata-vision" "$REPO/terminal/engine/strata-vision" || exit 1
  # the stamp setup.py reads (archs / lib_dirs / version) - a stale one is how an install ends up pointing
  # at an engine it does not have
  place "$BIN/BUILD.json" "$REPO/terminal/engine/BUILD.json" || exit 1
  echo "  installed (sha-verified): terminal/$BD/strata + terminal/engine/{strata-vision,BUILD.json}"
  if pgrep -x strata-host >/dev/null 2>&1; then
    echo "  NOTE: an engine is RUNNING - it keeps the old binary until restarted: ./strata.sh stop && ./strata.sh start"
  fi
  echo "PREBUILT ENGINE INSTALLED - continue with 05_verify_build.sh"
  exit 0
fi

cd "$REPO" || exit 1

echo "=== configure (geometry q4_lite, wave64, gfx803) into terminal/$BD ==="
cmake -S engine -B "terminal/$BD" -G Ninja \
  -DSTRATA_HIP_GFX906=ON -DCMAKE_HIP_ARCHITECTURES=gfx803 \
  -DSTRATA_GEOMETRY=q4_lite \
  -DCMAKE_BUILD_TYPE=Release \
  -DSTRATA_BUILD_INKLING=OFF -DSTRATA_BUILD_INKLING2=OFF -DSTRATA_BUILD_HY4=OFF -DSTRATA_BUILD_TESTS=OFF \
  -DSTRATA_Q6K_EXPERTS=ON -DSTRATA_PORTABLE=ON \
  -DCMAKE_C_COMPILER=$R/llvm/bin/clang -DCMAKE_CXX_COMPILER=$R/llvm/bin/clang++ \
  -DCMAKE_HIP_COMPILER=$R/llvm/bin/clang++ -DCMAKE_HIP_COMPILER_ROCM_ROOT=$R \
  -DCMAKE_PREFIX_PATH="$R" \
  -DCMAKE_CXX_FLAGS="-include $SHIM_DIR/strata_rocm57_shim.h -I $SHIM_DIR" \
  -DCMAKE_HIP_FLAGS="-include $SHIM_DIR/strata_rocm57_shim.h -I $SHIM_DIR --rocm-path=$R --rocm-device-lib-path=$R/amdgcn/bitcode" \
  > "$WORK/cfg_q4lite.log" 2>&1
rc=$?
if [ $rc -eq 0 ]; then echo "  configure OK"; else echo "  configure FAILED (rc=$rc)"; tail -25 "$WORK/cfg_q4lite.log"; exit 1; fi
grep -iE "geometry|q4_opt|loop|gfx803|gfx906 compat" "$WORK/cfg_q4lite.log" | sed 's/^/  /'

echo "=== build (30-45 min: iq_kernels.cu alone takes >13 min; ~1.6 GB RSS per compile job) ==="
if ninja -C "terminal/$BD" strata > "$WORK/build_q4lite.log" 2>&1; then
  echo "  build OK"
else
  echo "  build FAILED:"; tail -25 "$WORK/build_q4lite.log"; exit 1
fi

echo "=== the binary ==="
ls -la "terminal/$BD/strata"
"terminal/$BD/strata" --version 2>&1 | head -1
strings "terminal/$BD/strata" | grep -oE 'amdgcn-amd-amdhsa--gfx[0-9]+' | sort -u | sed 's/^/  code object: /'
"terminal/$BD/strata" --families 2>&1 | head -2 | sed 's/^/  /'
echo
echo "DONE - continue with 05_verify_build.sh"
