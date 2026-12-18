#!/usr/bin/env bash
# 00_check_system.sh — verify this PC can run Strata on Polaris BEFORE downloading anything.
#
# Checks: the OS family, the kernel amdgpu driver, the Polaris GPU(s), 32 GiB+ RAM, the disk space,
# the required tools, and whether a usable ROCm 5.7 is already present (if not, 01 installs it).
# Exits non-zero on a hard failure; warnings do not stop the pipeline.
set -uo pipefail
fail=0

say()  { printf '%s\n' "$*"; }
ok()   { printf '  OK: %s\n' "$*"; }
warn() { printf '  WARN: %s\n' "$*"; }
bad()  { printf '  FAIL: %s\n' "$*"; fail=1; }

say "=== 1. operating system ==="
if [ -r /etc/os-release ]; then
  . /etc/os-release
  say "  ${PRETTY_NAME:-unknown}"
  case "${ID:-} ${ID_LIKE:-}" in
    *ubuntu*|*debian*|*pop*) ok "apt/deb-based distribution (ROCm 5.7 jammy debs apply)" ;;
    *) warn "not an apt-based distro - 01_install_rocm57.sh extracts debs with dpkg-deb; dpkg must exist" ;;
  esac
else
  bad "no /etc/os-release"
fi

say "=== 2. kernel + amdgpu driver (in-kernel; no DKMS wanted) ==="
uname -r
# amdgpu can be a MODULE (=m) or BUILT INTO the kernel (=y). Pop!_OS ships it built in, so `lsmod` shows
# nothing and the old check reported "amdgpu not loaded" on a box with two working RX 580s. What actually
# matters is that the driver is BOUND to the PCI device, so check that first and accept either shape.
bound=$(for d in /sys/bus/pci/devices/*/driver; do
          t=$(readlink -f "$d" 2>/dev/null) || continue
          case "$t" in *amdgpu*) echo "$d";; esac
        done | head -1)
if [ -n "$bound" ]; then
  ok "amdgpu bound to a PCI device ($(basename "$(dirname "$bound")"))"
elif lsmod 2>/dev/null | grep '^amdgpu ' >/dev/null; then
  ok "amdgpu module loaded"
elif [ -d /sys/module/amdgpu ]; then
  ok "amdgpu present in the kernel (built-in, no lsmod entry)"
else
  bad "amdgpu is not driving anything: no bound device, no module, no /sys/module/amdgpu"
  echo "       hint: if the cards are driven by another driver (vfio-pci?), the box is not ready"
fi

say "=== 3. GPU: Polaris (Ellesmere, 1002:67df) — one or more ==="
n=0
if command -v lspci >/dev/null; then
  for d in $(lspci -d 1002:67df 2>/dev/null | wc -l); do n=$d; done
  [ "$n" -ge 1 ] && ok "$n Polaris GPU(s) (1002:67df)" || bad "no Polaris GPU found (lspci -d 1002:67df)"
else
  warn "lspci missing (pciutils) - cannot enumerate GPUs"
fi
if [ -d /sys/kernel/debug ]; then true; fi
# KFD compute nodes: the real requirement (the render nodes come with them)
kfd=0
for k in /sys/kernel/debug/dri/*/amdgpu_dev_info /sys/class/drm/card*/device; do :; done
for r in /dev/dri/renderD*; do [ -e "$r" ] && kfd=$((kfd+1)); done
[ "$kfd" -ge 1 ] && ok "$kfd render node(s) present" || bad "no /dev/dri/renderD* render nodes"
if [ -w /dev/kfd ] || [ -r /dev/kfd ]; then ok "/dev/kfd accessible"; else warn "/dev/kfd not accessible as this user (add yourself to the render/video groups)"; fi

say "=== 4. RAM: 32 GiB+ recommended (the model keeps ~16 GiB of experts in RAM) ==="
ram_kb=$(awk '/MemTotal/ {print $2}' /proc/meminfo)
ram_gib=$((ram_kb / 1048576))
[ "$ram_gib" -ge 30 ] && ok "${ram_gib} GiB RAM" || warn "${ram_gib} GiB RAM - 32 GiB+ recommended (the engine pins ~16 GiB of experts + ~1.3 GiB of KV)"

say "=== 5. disk: 70 GB+ free on the install path (ROCm 11 + the model 40 + the pack 13 + the build 5) ==="
free_gb=$(df -BG --output=avail "$HOME" | tail -1 | tr -dc '0-9')
[ "$free_gb" -ge 60 ] && ok "${free_gb} GiB free on $HOME" || warn "${free_gb} GiB free on $HOME - 70+ recommended"

say "=== 6. tools ==="
for t in git curl cmake ninja python3 dpkg-deb; do
  command -v "$t" >/dev/null && ok "$t: $(command -v "$t")" || bad "$t missing (git curl cmake ninja python3 dpkg-deb)"
done
cm=$(cmake --version 2>/dev/null | head -1 | grep -oE '^[0-9]+')
[ "${cm:-0}" -ge 1 ] && [ "${cm:-0}" -lt 4 ] && ok "CMake major $cm (< 4, required for ROCm 5.7's cmake files)" || { [ "${cm:-0}" -ge 4 ] && bad "CMake major $cm - ROCm 5.7 needs CMake 3 (apt install cmake=3.x or a conda env)"; }

say "=== 7. ROCm 5.7 present? ==="
if [ -x /opt/rocm-5.7.0/bin/hipconfig ]; then
  v=$(/opt/rocm-5.7.0/bin/hipconfig --version 2>&1 | tail -1)
  ok "ROCm 5.7 already at /opt/rocm-5.7.0 ($v) - 01 can be skipped"
elif [ -d /opt/rocm ] && [ -x /opt/rocm/bin/hipconfig ]; then
  warn "a ROCm exists at /opt/rocm ($( /opt/rocm/bin/hipconfig --version 2>&1 | tail -1)) - 5.7 is required; 01 installs it alongside"
else
  say "  not present - 01_install_rocm57.sh will install 5.7 into /opt/rocm-5.7.0 (no apt changes)"
fi

say "=== 8. libstdc++ headers (the clang .cfg pin target) ==="
g=""
for v in /usr/lib/gcc/x86_64-linux-gnu/*/; do
  vv=$(basename "$v"); [ -f "/usr/include/c++/$vv/cmath" ] && g="$vv"
done
[ -n "$g" ] && ok "libstdc++ headers for gcc-$g (the clang .cfg pin target)" || warn "no /usr/include/c++/<ver>/cmath found - the clang .cfg pin in 01 will need a fix"

say
if [ "$fail" -eq 0 ]; then say "ALL CHECKS PASSED - continue with 01_install_rocm57.sh"; else say "FAILURES PRESENT - fix them first"; fi
exit $fail
