#!/usr/bin/env bash
# verify_bin.sh — prove the prebuilt engine in this folder is the one this release measured, and that it
# can RUN on this machine. Exit 0 only when every check passes.
#
#   ./verify_bin.sh                # everything (run it on the card's box)
#   ./verify_bin.sh --static-only  # hashes + gfx803 code + stamp, WITHOUT executing it (any machine)
#   ./verify_bin.sh --no-ldd       # execute, but skip the dependency-closure check
#
# Exit codes: 0 verified, 1 a check failed, 2 the static checks passed but the binary could not be EXECUTED
# here (no ROCm 5.7 at $ROCM_PATH) - "not verified on this machine", not "broken".
#
# Why: a binary is the one artifact in the release that cannot be read. These checks are what a reader
# would do: hash it, ask it what it is, and resolve its dependencies against the ROCm tree it needs.
set -uo pipefail
D="$(cd "$(dirname "$0")" && pwd)"
R="${ROCM_PATH:-/opt/rocm-5.7.0}"
LDD=1
STATIC=0
for arg in "$@"; do
  case "$arg" in
    --no-ldd) LDD=0 ;;
    --static-only) STATIC=1 ;;
    *) echo "usage: $0 [--static-only] [--no-ldd]"; exit 1 ;;
  esac
done
fail=0
# Can this machine even load it? The engine NEEDs libamdhip64.so.5 from the ROCm tree (no RPATH).
ROCM_PRESENT=0
[ -e "$R/lib/libamdhip64.so.5" ] && ROCM_PRESENT=1
if [ "$STATIC" = "0" ] && [ "$ROCM_PRESENT" = "0" ]; then
  echo "  NOTE  no ROCm 5.7 at $R/lib - running the STATIC checks only"
  echo "        (set ROCM_PATH= to point at the tree, or run this on the card's box for the full check)"
  STATIC=1
fi
bad() { echo "  FAIL  $*"; fail=1; }
ok()  { echo "  PASS  $*"; }

echo "=== 1. the files are the ones the manifest lists ==="
if (cd "$D" && sha256sum -c SHA256SUMS --quiet); then ok "sha256sum -c SHA256SUMS"; else bad "a file does not match SHA256SUMS"; fi

if [ "$STATIC" = "0" ]; then
  echo "=== 2. what it says it is ==="
  V=$(LD_LIBRARY_PATH="$R/lib" "$D/strata" --version 2>/dev/null | head -1)
  case "$V" in
    "strata 0.1."*) ok "engine: $V" ;;
    "") bad "strata did not run (is ROCm 5.7 at $R? it needs LD_LIBRARY_PATH=$R/lib)" ;;
    *) bad "unexpected version line: $V" ;;
  esac
  F=$(LD_LIBRARY_PATH="$R/lib" "$D/strata" --families 2>/dev/null | tr '\n' ' ')
  case "$F" in *qwen4exp*) ok "families: $F" ;; *) bad "qwen4exp missing from --families: $F" ;; esac
else
  echo "=== 2. what it says it is (skipped: static-only) ==="
fi

echo "=== 3. it carries gfx803 code (this is a Polaris engine, not a generic one) ==="
n=$(strings -a "$D/strata" | grep -c "amdgcn-amd-amdhsa--gfx803" || true)
[ "${n:-0}" -ge 1 ] && ok "$n gfx803 code-object reference(s)" || bad "no gfx803 code object - wrong binary for an RX 570/580/590"

echo "=== 4. the build stamp matches the binary ==="
stamp=$(python3 - "$D/BUILD.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
print(d.get("version"), d.get("backend"), ",".join(d.get("archs") or []), d.get("geometry"))
PY
)
echo "  BUILD.json: $stamp"
case "$stamp" in
  "0.1.84 hip gfx803 q4_lite") ok "stamp agrees with the release (0.1.84 / hip / gfx803 / q4_lite)" ;;
  *) bad "BUILD.json describes a different build: $stamp" ;;
esac

if [ "$LDD" = "1" ] && [ "$STATIC" = "0" ]; then
  echo "=== 5. the dependency closure resolves against $R ==="
  missing=$(LD_LIBRARY_PATH="$R/lib" ldd "$D/strata" 2>/dev/null | grep "not found" || true)
  if [ -z "$missing" ]; then ok "every shared library resolves"; else bad "unresolved: $missing"; fi
  echo "  (the engine has no RPATH by design: it needs LD_LIBRARY_PATH=$R/lib, which release/strata.sh sets)"
fi

echo
if [ "$fail" != "0" ]; then echo "PREBUILT ENGINE NOT USABLE"; exit 1; fi
if [ "$STATIC" = "1" ]; then
  echo "PREBUILT ENGINE: STATIC CHECKS OK (not executed here - run it on the card's box for the full check)"
  exit 2
fi
echo "PREBUILT ENGINE OK"
exit 0
