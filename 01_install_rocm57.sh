#!/usr/bin/env bash
# 01_install_rocm57.sh — install ROCm 5.7 by extracting AMD's jammy debs into /opt/rocm-5.7.0.
#
# Why extraction and not apt: Pop!_OS/Ubuntu-24.04-class systems are not ROCm 5.7 target distros
# (AMD ships only focal/jammy). apt would risk AMD's libdrm-amdgpu/Mesa stack and amdgpu-dkms
# landing on a working desktop. terminal/setup.py only probes FILES in a tree - it never consults
# dpkg - so a plain dpkg-deb -x reproduces the real layout and passes every gate. Fully reversible:
# rm -rf /opt/rocm-5.7.0 /opt/rocm
#
# The path is NOT arbitrary: libamdhip64.so.5 carries RUNPATH [$ORIGIN:/opt/rocm-5.7.0/lib].
#
# Env overrides:
#   STRATA_WORK   the work dir for the debs (default $HOME/inferencepolaris)
#   SUDO          the sudo command (default: sudo -p '')
set -uo pipefail

WORK="${STRATA_WORK:-$HOME/inferencepolaris}"
DEBS="$WORK/debs"
PREFIX=/opt/rocm-5.7.0
REPO=https://repo.radeon.com/rocm/apt/5.7/pool/main
SUDO() { if [ -n "${SUDO_PASS:-}" ]; then echo "$SUDO_PASS" | sudo -S -p '' "$@"; else sudo -p '' "$@"; fi }

# the 22 packages this build needs (1.52 GB total). rocsparse is NOT a Depends of hipblas but IS
# its NEEDED library - the trap that cost a debugging session. hip-runtime-amd Provides: hip-rocclr,
# so the ROCm repo alone satisfies the whole closure (no amdgpu repo, no DKMS).
PACKAGES="rocm-core rocm-llvm rocm-device-libs comgr hsa-rocr hsa-rocr-dev hsakmt-roct-dev
hipcc hip-dev hip-runtime-amd rocblas rocblas-dev rocsparse rocsparse-dev rocsolver rocsolver-dev
hipblas hipblas-dev rocm-smi-lib rocminfo rocm-cmake rocprim-dev roctracer rocrand"

mkdir -p "$DEBS"
cd "$DEBS" || exit 1

echo "=== 1. download the debs (1.52 GB, resumable) ==="
# NOTE: repo.radeon.com is LINK-limited (~0.4-1.3 MB/s): parallel streams do NOT help there.
while read -r pkg rest; do
  case "$pkg" in ''|'#'*) continue;; esac
  url=$(grep -m1 "^$pkg	" "$0" | awk '{print $2}')
  [ -z "$url" ] && continue
  fn=$(basename "$url")
  if [ -s "$fn" ] && dpkg-deb -f "$fn" Package >/dev/null 2>&1; then
    echo "  $fn: already fetched"
  else
    echo "  fetching $fn"
    curl -s --retry 5 --retry-all-errors -L -o "$fn" "$url" || { echo "  DOWNLOAD FAILED: $url"; exit 1; }
  fi
done <<MANIFEST
rocm-core	$REPO/r/rocm-core/rocm-core_5.7.0.50700-63~22.04_amd64.deb
rocm-llvm	$REPO/r/rocm-llvm/rocm-llvm_17.0.0.23352.50700-63~22.04_amd64.deb
rocm-device-libs	$REPO/r/rocm-device-libs/rocm-device-libs_1.0.0.50700-63~22.04_amd64.deb
comgr	$REPO/c/comgr/comgr_2.5.0.50700-63~22.04_amd64.deb
hsa-rocr	$REPO/h/hsa-rocr/hsa-rocr_1.11.0.50700-63~22.04_amd64.deb
hsa-rocr-dev	$REPO/h/hsa-rocr-dev/hsa-rocr-dev_1.11.0.50700-63~22.04_amd64.deb
hsakmt-roct-dev	$REPO/h/hsakmt-roct-dev/hsakmt-roct-dev_20230704.2.5268.50700-63~22.04_amd64.deb
hipcc	$REPO/h/hipcc/hipcc_1.0.0.50700-63~22.04_amd64.deb
hip-dev	$REPO/h/hip-dev/hip-dev_5.7.31921.50700-63~22.04_amd64.deb
hip-runtime-amd	$REPO/h/hip-runtime-amd/hip-runtime-amd_5.7.31921.50700-63~22.04_amd64.deb
rocblas	$REPO/r/rocblas/rocblas_3.1.0.50700-63~22.04_amd64.deb
rocblas-dev	$REPO/r/rocblas-dev/rocblas-dev_3.1.0.50700-63~22.04_amd64.deb
rocsparse	$REPO/r/rocsparse/rocsparse_2.5.4.50700-63~22.04_amd64.deb
rocsparse-dev	$REPO/r/rocsparse-dev/rocsparse-dev_2.5.4.50700-63~22.04_amd64.deb
rocsolver	$REPO/r/rocsolver/rocsolver_3.23.0.50700-63~22.04_amd64.deb
rocsolver-dev	$REPO/r/rocsolver-dev/rocsolver-dev_3.23.0.50700-63~22.04_amd64.deb
hipblas	$REPO/h/hipblas/hipblas_1.1.0.50700-63~22.04_amd64.deb
hipblas-dev	$REPO/h/hipblas-dev/hipblas-dev_1.1.0.50700-63~22.04_amd64.deb
rocm-smi-lib	$REPO/r/rocm-smi-lib/rocm-smi-lib_5.0.0.50700-63~22.04_amd64.deb
rocminfo	$REPO/r/rocminfo/rocminfo_1.0.0.50700-63~22.04_amd64.deb
rocm-cmake	$REPO/r/rocm-cmake/rocm-cmake_0.10.0.50700-63~22.04_amd64.deb
rocprim-dev	$REPO/r/rocprim-dev/rocprim-dev_2.13.1.50700-63~22.04_amd64.deb
roctracer	$REPO/r/roctracer/roctracer_4.1.0.50700-63~22.04_amd64.deb
rocrand	$REPO/r/rocrand/rocrand_2.10.17.50700-63~22.04_amd64.deb
MANIFEST

echo "=== 2. verify every deb is a readable archive ==="
for d in ./*.deb; do dpkg-deb -f "$d" Package >/dev/null 2>&1 || { echo "  CORRUPT: $d"; exit 1; }; done
echo "  $(ls ./*.deb | wc -l) debs OK"

echo "=== 3. extract into / (the debs carry opt/rocm-5.7.0/... internally) ==="
SUDO mkdir -p "$PREFIX"
for d in ./*.deb; do
  printf '  %-58s ' "$(basename "$d")"
  SUDO dpkg-deb -x "$d" / && echo ok || echo FAILED
done

echo "=== 4. /opt/rocm symlink (setup.py globs /opt/rocm* and defaults ROCM_PATH=/opt/rocm) ==="
SUDO ln -sfn "$PREFIX" /opt/rocm

echo "=== 5. pin ROCm's clang to the GCC whose C++ headers exist ==="
# ROCm's clang picks the newest GCC it can see. Ubuntu 24.04-class boxes have gcc-14 + libgcc-14-dev
# but only libstdc++-13-dev, so /usr/include/c++/14 does not exist and every HIP compile dies on
# "fatal error: 'cmath' file not found". clang reads <binary>.cfg from its own directory, and THIS
# clang parses the .cfg as a PLAIN argument list (one flag per line; the LLVM "*: [ ... ]" grammar
# is NOT accepted). --gcc-toolchain=/usr does not work; --gcc-install-dir does.
gccdir=""
for v in /usr/lib/gcc/x86_64-linux-gnu/*/; do
  vv=$(basename "$v"); [ -f "/usr/include/c++/$vv/cmath" ] && gccdir="$vv"
done
if [ -n "$gccdir" ]; then
  for b in clang clang++ clang-17; do
    printf '# pin clang to the GCC whose C++ headers exist\n--gcc-install-dir=/usr/lib/gcc/x86_64-linux-gnu/%s\n' "$gccdir" \
      | SUDO tee "$PREFIX/llvm/bin/$b.cfg" >/dev/null
    SUDO chmod 644 "$PREFIX/llvm/bin/$b.cfg"
  done
  echo "  clang .cfg pinned to gcc-$gccdir"
else
  echo "  WARN: no /usr/lib/gcc/x86_64-linux-gnu/<v> with C++ headers found - the builds may fail"
fi

echo "=== 6. the ldd sweep: every lib in $PREFIX/lib resolves ==="
export LD_LIBRARY_PATH="$PREFIX/lib"
miss=0
for l in "$PREFIX"/lib/*.so*; do
  ldd "$l" 2>/dev/null | grep "not found" >/dev/null && { echo "  MISSING deps: $(basename "$l")"; ldd "$l" | grep "not found"; miss=1; }
done
[ $miss -eq 0 ] && echo "  all libraries resolve"

echo "=== 7. identity ==="
"$PREFIX/bin/hipconfig" --version 2>&1 | tail -1
echo "=== 8. rocminfo sees the Polaris cards ==="
"$PREFIX/bin/rocminfo" 2>/dev/null | grep -E "gfx8|Marketing" | head -4 || echo "  rocminfo found no cards (check 00_check_system.sh step 3)"
echo "DONE - continue with 02_preflight.sh"
