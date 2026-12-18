#!/usr/bin/env bash
# check_release.sh — verify THIS release, in a plain checkout, with no project around it.
#
# The maintenance project has a heavier gate (`audit_all.sh`) that also checks its git tree, its notes and a
# live server. This one checks only what a release is responsible for:
#
#   1. the manifest matches the files that are here          (nothing missing, nothing edited by hand)
#   2. the prebuilt engine proves itself                     (or: cannot execute here -> static checks)
#   3. every shipped script parses / tool compiles           (a shipped script that does not parse is a trap)
#   4. the patch series is complete and applies              (offline: structure; with git: a real `git am`)
#   5. no operator data                                      (paths, private IPs, credentials, key names)
#   6. the docs and the skills are all present               (GUIDE, README, LICENSE/NOTICE, skills, patches)
#   7. the one-GPU recipe still derives                      (only when a run config is available)
#   8. the toolchain builds gfx803 code                      (only when ROCm 5.7 is on this machine)
#
#   ./tools/check_release.sh              # everything that can run here
#   ./tools/check_release.sh --offline    # skip the network (no `git am` against upstream)
#
# Exit 0 only when every check that ran passed. Skips are printed, never counted as passes.
set -uo pipefail
D="$(cd "$(dirname "$0")/.." && pwd)"          # the release root
R="${ROCM_PATH:-/opt/rocm-5.7.0}"
OFFLINE=0
[ "${1:-}" = "--offline" ] && OFFLINE=1
PASS=0; FAIL=0; SKIP=0
ok()   { echo "  PASS  $1"; PASS=$((PASS+1)); }
bad()  { echo "  FAIL  $1"; FAIL=$((FAIL+1)); }
skip() { echo "  SKIP  $1"; SKIP=$((SKIP+1)); }

echo "=== 1. the manifest matches the files here ==="
if [ -x "$D/make_manifest.sh" ] && [ -f "$D/manifest.sha256" ]; then
  if "$D/make_manifest.sh" check "$D" > /tmp/_cr_mf.out 2>&1; then
    ok "make_manifest.sh check: $(grep -c '' "$D/manifest.sha256") files match"
  else
    bad "the manifest does not match this tree: $(grep -aE 'MISSING|DIFFERS' /tmp/_cr_mf.out | head -3 | tr '\n' ' ')"
  fi
else
  bad "no make_manifest.sh / manifest.sha256 at the release root"
fi

echo "=== 2. the prebuilt engine ==="
if [ -x "$D/bin/verify_bin.sh" ]; then
  ( cd "$D/bin" && ./verify_bin.sh > /tmp/_cr_bin.out 2>&1 ); rc=$?
  case "$rc" in
    0) ok "verify_bin.sh: PREBUILT ENGINE OK" ;;
    2) skip "the engine cannot be executed here (no ROCm at $R); its static checks passed - run it on the card's box" ;;
    *) bad "verify_bin.sh FAILED: $(grep -a FAIL /tmp/_cr_bin.out | head -2 | tr '\n' ' ')" ;;
  esac
else
  bad "no bin/verify_bin.sh"
fi

echo "=== 3. every shipped script parses ==="
nbad=0
for f in "$D"/*.sh "$D"/tools/*.sh "$D"/bin/*.sh; do
  [ -f "$f" ] || continue
  bash -n "$f" 2>/dev/null || { bad "shell parse: ${f#$D/}"; nbad=$((nbad+1)); }
done
for f in "$D"/tools/*.py; do
  [ -f "$f" ] || continue
  python3 - "$f" <<'PY' >/dev/null 2>&1 || { bad "python parse: $(basename "$f")"; nbad=$((nbad+1)); }
import ast, sys
ast.parse(open(sys.argv[1], encoding="utf-8", errors="replace").read())
PY
done
find "$D" -name __pycache__ -type d -prune -exec rm -rf {} + 2>/dev/null
[ "$nbad" = "0" ] && ok "every .sh and .py parses"

echo "=== 4. the patch series is complete and applies ==="
np=$(ls "$D"/patches/0*.patch 2>/dev/null | wc -l)
[ "$np" = "15" ] && ok "15 patches" || bad "$np patches - the release documents 15"
if [ -f "$D/patches/strata_rocm57_shim.h" ]; then ok "the ROCm 5.7 shim is present"; else bad "patches/strata_rocm57_shim.h missing"; fi
if [ "$(grep -c "^Subject:.*PATCH 15/15" "$D"/patches/0015-*.patch 2>/dev/null)" -ge 1 ]; then ok "the series is numbered 1..15"; else bad "the patch numbering is broken"; fi
# a real apply, when git and the network are available (the strongest check the release makes)
if [ "$OFFLINE" = "1" ]; then
  skip "git am against upstream (--offline)"
elif ! command -v git >/dev/null 2>&1; then
  skip "git am against upstream (no git here)"
else
  # This runs whether or not the release sits in a git checkout: it clones upstream fresh and applies only
  # `patches/`, so it proves the SERIES, not this tree. That is exactly the check a reader of the repository
  # wants, so there is no reason to skip it in a clone.
  T=$(mktemp -d)
  if git clone -q --depth 1 --branch v0.2.34 https://github.com/Niko1221/Strata "$T/upstream" 2>/dev/null; then
    ( cd "$T/upstream" && git config user.email v@local && git config user.name v \
      && git am -q "$D"/patches/0*.patch ) >/dev/null 2>&1 \
      && ok "the 15 patches apply to a fresh clone of v0.2.34 ($(git -C "$T/upstream" rev-parse --short HEAD^{tree}))" \
      || bad "the series does not apply to a fresh v0.2.34 clone"
  else
    skip "git am against upstream (no network / clone failed)"
  fi
  rm -rf "$T"
fi

echo "=== 5. no operator data ==="
PW="slav""ciste"
LEAK=$(grep -rInE "/home/[a-z][a-z0-9_-]*/|192\.168\.[0-9]+\.[0-9]+|$PW|ed25519" "$D" 2>/dev/null \
        | grep -v "/patches/" | grep -v "/tools/check_release.sh" | grep -v "/tools/audit_all.sh" | head -3)
[ -z "$LEAK" ] && ok "no operator paths, addresses or credentials in the release" \
  || bad "operator data: $(echo "$LEAK" | head -2 | tr '\n' ' ')"
B=$(strings -a "$D/bin/strata" 2>/dev/null | grep -cE "/home/[a-z][a-z0-9_-]*/|192\.168\." || true)
[ "${B:-0}" = "0" ] && ok "the engine binary embeds no build-machine paths" || bad "the binary embeds $B build-machine paths"

echo "=== 6. the documentation and the skills ==="
for f in README.md GUIDE.md REFERENCE.md RELEASES.md AGENTS.md LICENSE NOTICE manifest.sha256; do
  [ -s "$D/$f" ] && ok "$f present" || bad "$f missing or empty"
done
# a README that points at a file which does not exist is worse than no README. Two precise shapes are
# checked: markdown LINKS (what a reader clicks) and inline mentions of the release's own top-level docs.
# Inline prose like `serve/server.py` describes upstream or the maintenance project, not this tree, so it is
# deliberately not checked.
missing=0
for doc in README.md GUIDE.md REFERENCE.md RELEASES.md AGENTS.md bin/README.md skills/*/SKILL.md; do
  [ -f "$D/$doc" ] || continue
  { grep -oE '\]\([^)#]+\)' "$D/$doc" | sed 's/^](//; s/)$//'
    grep -oE '`(README|GUIDE|REFERENCE|RELEASES)\.md`|`(AGENTS\.md|LICENSE|NOTICE|manifest\.sha256)`' "$D/$doc" | tr -d '`'
  } | sed 's/^\.\///' | grep -vE '^(https?:|mailto:|#)' | sort -u | while IFS= read -r ref; do
    [ -e "$D/$ref" ] || echo "$doc: $ref"
  done
done > /tmp/_cr_docs.out
if [ -s /tmp/_cr_docs.out ]; then
  while IFS= read -r line; do bad "$line"; missing=$((missing+1)); done < /tmp/_cr_docs.out
else
  ok "every file the docs point at exists"
fi

for s in strata-polaris strata-release; do
  if [ -s "$D/skills/$s/SKILL.md" ] && [ "$(head -3 "$D/skills/$s/SKILL.md" | grep -c "^name: $s")" -ge 1 ]; then
    ok "skills/$s/SKILL.md present with a valid name: frontmatter"
  else bad "skills/$s/SKILL.md missing or without frontmatter"; fi
done

echo "=== 7. the one-GPU recipe ==="
# find a run config wherever this checkout is: a fresh install has one under <root>/strata-pr8648/terminal/
CFG=""
for cand in "$D"/../terminal/strata-*.json "$D"/../strata-pr8648/terminal/strata-*.json \
            "${STRATA_WORK:-$HOME/inferencepolaris}"/strata-pr8648/terminal/strata-*.json; do
  [ -f "$cand" ] && { CFG=$cand; break; }
done
if [ -x "$D/08_verify_one_card.sh" ] && [ -n "${CFG:-}" ]; then
  if "$D/08_verify_one_card.sh" --dry-run >/tmp/_cr_one.out 2>&1; then ok "08_verify_one_card.sh --dry-run"; else bad "08_verify_one_card.sh --dry-run failed"; fi
else
  skip "one-GPU dry run (no run config beside the release yet - 06_setup_model.sh writes one)"
fi

echo "=== 8. the toolchain can build gfx803 code ==="
if [ -x "$R/llvm/bin/clang++" ] && [ -f "$R/lib/libamdhip64.so.5" ]; then
  T=$(mktemp -d)
  printf '#include <hip/hip_runtime.h>\n__global__ void p(int* o){*o=1;}\n' > "$T/p.cu"
  if "$R/llvm/bin/clang++" -x hip -c --offload-arch=gfx803 --rocm-path="$R" \
       --rocm-device-lib-path="$R/amdgcn/bitcode" -isystem "$R/include" "$T/p.cu" -o "$T/p.o" 2>/dev/null; then
    ok "a gfx803 HIP object builds with $R"
  else bad "clang at $R cannot build gfx803 code"; fi
  rm -rf "$T"
else
  skip "the gfx803 compile probe (no ROCm 5.7 at $R)"
fi

echo
echo "====================  $PASS passed, $FAIL failed, $SKIP skipped  ===================="
[ "$FAIL" = "0" ] || exit 1
echo "THIS RELEASE CHECKS OUT"
