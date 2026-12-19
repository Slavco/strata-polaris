#!/bin/bash
# audit_all.sh — the whole-project gate. Run before declaring anything "done".
# Every check READS something real (a tree hash, /proc, a compile, a request) - nothing here trusts a note.
set -u
W=${STRATA_WORK:-$HOME/inferencepolaris}
REPO=$W/strata-pr8648
T=$REPO/terminal
BD=$T/build-q4lite
# Which endpoint is running? There are now two (the shipped IQ3_S and the Q3_K_XXS build), and the audit
# must judge the LIVE one - checking the shipped config while the other model serves reported "the engine
# and the config disagree" for no real reason. server.py's own --config argument is the truth.
LIVECFG=$(tr '\0' '\n' < /proc/$(pgrep -f "serve/[s]erver.py" | head -1)/cmdline 2>/dev/null | grep -A0 -x -e '.*\.json' | tail -1)
CFG=$T/${LIVECFG:-strata-qwen4-35b-a3b-gsq-rco-iq3_s.json}
LOCAL=${LOCAL_PROJECT:-$HOME/strata580}
# Standalone: a plain checkout of the release has no maintenance project around it (no .pi/, no memory/, no
# scripts/). The project-only gates then SKIP with a line each instead of failing - a published release must
# not report "8 failed" for the notes it was never meant to ship.
STANDALONE=0
[ -d "$LOCAL/.pi" ] || [ -d "$LOCAL/memory" ] || STANDALONE=1
skip() { echo "  SKIP  $1 (project-only: no maintenance project at $LOCAL)"; }
PASS=0; FAIL=0
ok()   { echo "  PASS  $1"; PASS=$((PASS+1)); }
bad()  { echo "  FAIL  $1"; FAIL=$((FAIL+1)); }
say()  { echo "  ----  $1"; }

echo "=== 1. the source tree ==="
[ -z "$(git -C "$REPO" status --porcelain 2>/dev/null)" ] && ok "the working tree is clean" || bad "uncommitted changes: $(git -C "$REPO" status --porcelain | head -3)"
git -C "$REPO" log --oneline -1 >/dev/null 2>&1 && say "tip: $(git -C "$REPO" log --oneline -1)"
n=$(git -C "$REPO" rev-list --count ${BASE:-eb6613fa6}..HEAD 2>/dev/null || echo 0)
say "$n gfx803 commits on top of the pinned base ${BASE:-eb6613fa6} (Strata v0.2.34)"
# the count is CHECKED against the patch series, not against a number typed here: a hardcoded 8 silently
# went stale the day a 9th commit (the Q3_K_XXS catalog entry) landed
if [ "${n:-0}" -ge 1 ] && [ "$n" = "$(ls "$W"/release-polaris/patches/0*.patch 2>/dev/null | wc -l)" ]; then
  ok "the patch series carries all $n commits"
else bad "$n commits in the tree but $(ls "$W"/release-polaris/patches/0*.patch 2>/dev/null | wc -l) patches - regenerate: git format-patch ${BASE:-eb6613fa6}..HEAD -o $W/release-polaris/patches"; fi

echo "=== 2. the binary matches the source ==="
export ROCM_PATH=/opt/rocm-5.7.0 PATH="/opt/rocm-5.7.0/bin:/opt/rocm-5.7.0/llvm/bin:$PATH" LD_LIBRARY_PATH=/opt/rocm-5.7.0/lib
n_rebuild=$(ninja -C "$BD" strata -n 2>/dev/null | grep -E "Building|Linking" | wc -l | tr -d " ")
if [ "${n_rebuild:-0}" = "0" ]; then ok "ninja has nothing to rebuild - the binary is current with the source"
else bad "the binary is STALE ($n_rebuild target(s) would rebuild)"; fi
v=$("$BD/strata" --version 2>/dev/null | head -1); case "$v" in "strata 0.1."*) ok "engine version: $v";; *) bad "unexpected version: $v";; esac
strings -a "$BD/strata" | grep "amdgcn-amd-amdhsa--gfx803" >/dev/null && ok "the gfx803 code object is embedded" || bad "no gfx803 code object"
[ "$(nm "$BD/strata" 2>/dev/null | grep -c 'attn_chunk_kernelILi1ELb0ELb1ELb1EE')" != "0" ] \
  && ok "the wave64 INT8 attention instantiation is present (patch 0008's payoff)" || bad "the swizzle kernel is missing"

# The prebuilt engine in release/bin/ is part of the release, so it is checked like one: it must verify
# (hashes, version, gfx803 code inside, dependency closure) AND be the very binary the tree builds - a bin/
# that drifted from the source is the quietest possible way to ship an engine nobody measured.
if [ -x "$W/release-polaris/bin/verify_bin.sh" ]; then
  if (cd "$W/release-polaris/bin" && ./verify_bin.sh >/tmp/_bin.out 2>&1); then
    ok "release/bin/verify_bin.sh passes (prebuilt engine: hashes, version, gfx803 code, deps)"
  else
    bad "release/bin/verify_bin.sh FAILS: $(grep -a 'FAIL' /tmp/_bin.out | head -2 | tr '\n' ' ')"
  fi
  a=$(sha256sum "$W/release-polaris/bin/strata" 2>/dev/null | cut -d' ' -f1)
  b=$(sha256sum "$BD/strata" 2>/dev/null | cut -d' ' -f1)
  [ -n "$a" ] && [ "$a" = "$b" ] && ok "release/bin/strata is byte-identical to the tree's build (no drift)" \
    || bad "release/bin/strata differs from $BD/strata - refresh bin/ (see bin/README.md)"
  [ -x "$W/release-polaris/bin/strata-vision" ] && ok "the vision helper ships beside the engine" || bad "release/bin/strata-vision missing"
else
  bad "no release/bin/verify_bin.sh - the prebuilt engine is not deployed"
fi

echo "=== 3. the release reproduces the verified tree ==="
if [ -d "$W/release-polaris/patches" ]; then
  if "$W/verify_release_series.sh" "$W/release-polaris/patches" 2>&1 | grep "IDENTICAL" >/dev/null; then
    ok "the $(ls "$W"/release-polaris/patches/0*.patch 2>/dev/null | wc -l)-patch series reproduces the verified tree"
  else bad "the release series does NOT reproduce the tree"; fi
  np=$(ls "$W"/release-polaris/patches/0*.patch 2>/dev/null | wc -l)
  say "release/patches carries $np patches"
  # The project keeps three copies of the release (repo, release-polaris/, $WORK/project/). They have
  # drifted silently twice - a stale README and a tool that was never deployed - so "deployed == shipped"
  # is now a checked fact.
  if [ -f "$W/release-polaris/make_manifest.sh" ] && [ -f "$LOCAL/release/manifest.sha256" ]; then
    if (cd "$LOCAL/release" && ./make_manifest.sh check "$W/release-polaris" >/tmp/_mf.out 2>&1); then
      ok "the deployed release-polaris/ matches the release manifest"
    else
      bad "the deployed release has drifted from the manifest: $(grep -aE 'DIFFERS|MISSING' /tmp/_mf.out | head -3 | tr '\n' ' ')"
    fi
  else say "no manifest on one of the two sides - skipped the deployment check"; fi
else say "release-polaris/patches not on this box - skipped"; fi

echo "=== 4. the running server ==="
code=$(curl -s -m 5 -o /dev/null -w '%{http_code}' http://127.0.0.1:8080/v1/models 2>/dev/null)
[ "$code" = "200" ] && ok "the server answers 200" || bad "the server: http $code"
P=$(pgrep -x strata-host | head -1)
if [ -n "$P" ]; then
  CMD=$(tr '\0' ' ' < /proc/$P/cmdline)
  echo "$CMD" | grep -- "--layer-split 21" >/dev/null && ok "the live split is 21 (the balanced boundary)" || bad "the live split is NOT 21"
  echo "$CMD" | grep -- "--spec-min-p 0.7" >/dev/null && ok "the live draft floor is 0.7 (the config's arg would have been stripped)" || bad "the live draft floor is not 0.7"
  python3 "$W/check_cmdline.py" --config "$CFG" --quiet >/dev/null 2>&1 && ok "the live engine matches the run config" || bad "the engine and the config disagree"
  if python3 "$W/check_affinity.py" --all >/dev/null 2>&1; then
    ok "no thread of the server tree can reach an excluded CPU"
  else
    bad "a thread can be scheduled on an excluded CPU - the running server was NOT started by strata.sh
       (a harness start uses no taskset/cpuset). Fix: ./strata.sh stop && ./strata.sh   - note that a
       launcher start behind an already-running server used to die on the port and leave the old process
       serving; strata.sh now stops any server on the port first"
  fi
  say "engine cgroup: $(sed 's/^[0-9]*:://' /proc/$P/cgroup)  (the cpuset dir exists: $([ -d /sys/fs/cgroup/strata-infer ] && echo yes || echo no); what matters is the mask, which the check above reads)"
else bad "the engine is not running"; fi

# Does the run config still match the pinned shipped one? A probe script that fails to clean up after
# itself leaves its env in the config, and server.py REWRITES the config on start - so the leftover
# survives and silently rides into every later "restore from my copy". (Session 8: this cost eight
# restarts and one wrong conclusion.)
if [ -f "$W/config_snapshot.py" ]; then
  if python3 "$W/config_snapshot.py" verify --config "$CFG" >/tmp/_snap.out 2>&1; then
    ok "the run config matches its pin (no experiment env left behind)"
  else
    bad "the run config drifted from its pin: $(grep -a 'env \|args ' /tmp/_snap.out | head -3 | tr '\n' ' ')"
  fi
else say "config_snapshot.py not installed on this box - skipped"; fi

# Answering /v1/models is NOT the same as having started: the engine prints that line long before the
# decode windows exist, and a startup fault lands after it. This line only appears once everything,
# expert cache included, is loaded.
ELOG=${CFG%.json}.log
if [ -f "$ELOG" ]; then
  if grep -aq "VRAM free with everything loaded" "$ELOG"; then
    ok "the engine log shows a COMPLETE startup (both cards loaded, cache written)"
  else bad "the engine answered /v1/models but never finished starting - it died mid-startup"; fi
  if grep -aq "Memory access fault" "$ELOG"; then
    bad "the current engine log contains a GPU memory fault: $(grep -a 'Memory access fault' "$ELOG" | tail -1 | cut -c1-90)"
  else ok "no GPU memory fault in the current engine log"; fi
fi

echo "=== 5. correctness (greedy: a failure is a real regression) ==="
# Warm the engine first. A deploy (50 MB of files) or any large copy evicts the page cache, and the FIRST request
# then re-reads the pack off the SSD: measured on this box, one token took 99.5 s after a deploy, q4_check hit the
# 300 s timeout and this gate reported "did not pass" on a perfectly healthy endpoint; the very next run was
# 4/4 at 49.7 tok/s. q4_check is a CORRECTNESS gate, not a cold-start benchmark - one throwaway request makes
# the gate test what it means to test.
curl -s --max-time 240 -H 'Content-Type: application/json' \
  -d '{"model":"'"$(curl -s --max-time 5 http://127.0.0.1:8080/v1/models | sed -n 's/.*"id": *"\([^"]*\)".*/\1/p' | head -1)"'","messages":[{"role":"user","content":"hi"}],"max_tokens":1,"temperature":0}' \
  http://127.0.0.1:8080/v1/chat/completions >/dev/null 2>&1
timeout 300 python3 "$W/q4_check.py" 2>&1 | grep "4/4 exact" >/dev/null && ok "q4_check 4/4 exact" || bad "q4_check did not pass"

echo "=== 6. the scripts all parse ==="
nb=0
for f in "$LOCAL"/scripts/*.sh "$LOCAL"/release/*.sh; do
  [ -f "$f" ] || continue
  bash -n "$f" 2>/dev/null || { bad "bash -n: $f"; nb=$((nb+1)); }
done
for f in "$LOCAL"/scripts/*.py "$LOCAL"/release/tools/*.py; do
  [ -f "$f" ] || continue
  python3 -m py_compile "$f" 2>/dev/null || { bad "py_compile: $f"; nb=$((nb+1)); }
done
rm -rf "$LOCAL"/release/tools/__pycache__ "$LOCAL"/scripts/__pycache__ 2>/dev/null
[ "$nb" = "0" ] && ok "every shell script and python tool parses" || bad "$nb file(s) do not parse"

# Two lints for bugs this project has now hit more than once.
# (a) `set -o pipefail` + `cmd | grep -q X`: grep -q exits at the FIRST match, the producer then dies of
#     SIGPIPE (141), and pipefail turns a passing check into a failing one - or, with `&&`-style negation,
#     a missing dependency into a false PASS. It broke 05_verify_build.sh's gfx803 check silently.
# (b) the same tool living in two places and drifting (scripts/ vs release/tools/).
nsp=0
for f in "$LOCAL"/release/*.sh "$LOCAL"/release/tools/*.sh "$LOCAL"/scripts/*.sh; do
  [ -f "$f" ] || continue
  grep -q "pipefail" "$f" 2>/dev/null || continue
  # skip comments: the explanation of this very lint contains the pattern it looks for
  hits=$(grep -nE '\| *grep -?(q|qo|m1|qm1) ' "$f" 2>/dev/null | grep -vc '^[0-9]*:[[:space:]]*#' | tr -d ' ')
  # a file that only MENTIONS pipefail in a comment must not be scanned at all (this lint's own comment does)
  grep -qE '^set -[^#]*pipefail' "$f" || hits=0
  [ "${hits:-0}" != "0" ] && { bad "pipefail + 'grep -q' in a pipeline ($hits) in $(basename "$f") - SIGPIPE turns checks into their opposite"; nsp=$((nsp+1)); }
done
[ "$nsp" = 0 ] && ok "no pipefail + grep -q pipelines (the SIGPIPE trap) in any shipped script"
if [ "$STANDALONE" = "1" ]; then skip "the two audit copies are the same file"
else
  d=$(diff -q "$LOCAL/scripts/audit_all.sh" "$LOCAL/release/tools/audit_all.sh" 2>/dev/null; echo $?)
  if [ "${d:-1}" = "0" ]; then ok "scripts/audit_all.sh and release/tools/audit_all.sh are the same file"; else bad "the two audit copies have DRIFTED"; fi
fi

# The release's own step scripts, actually executed. This is the gate that earns its keep: it caught
# 00 reporting "amdgpu not loaded" on a box with two working cards (built-in driver, no lsmod entry),
# 05 reporting "no gfx803 code object" (pipefail + grep -q => SIGPIPE), 02's cmake check failing on
# every box because its regex could not match "cmake version 3.28.3", and - at release 5 - 02 still
# compiling PR #8648's Inkling backend, which this release no longer builds or patches. Cheap ones: 00/02/05.
if [ -x "$W/release-polaris/00_check_system.sh" ]; then
  for st in 00_check_system.sh 02_preflight.sh 05_verify_build.sh; do
    if (cd "$W/release-polaris" && "./$st" >/tmp/_step.out 2>&1); then
      ok "$st passes on this box"
    else
      bad "$st FAILS: $(grep -aiE '^ *FAIL|FAIL:' /tmp/_step.out | head -2 | tr '\n' ' ')"
    fi
  done
  # 08 --dry-run is the one-GPU gate: it derives a one-card config from the shipped one and asserts the
  # three flags a single-stage start needs (--lookup-max-t 8 among them - without it the start HANGS).
  if (cd "$W/release-polaris" && STRATA_WORK=$W STRATA_TOOLS=$W/release-polaris/tools ./08_verify_one_card.sh --dry-run >/tmp/_step08.out 2>&1); then
    ok "08_verify_one_card.sh --dry-run passes (the one-GPU config derives and checks)"
  else
    bad "08_verify_one_card.sh --dry-run FAILS: $(tail -2 /tmp/_step08.out | tr '\n' ' ')"
  fi
else say "release-polaris step scripts not executable - skipped running them"; fi

echo "=== 6b. the release carries no operator data, and its docs match the project's ==="
# A release is distributed. The password, the user's home, the box's address and its ssh key name are the
# four things that were actually in this tree once - grep for all of them, in the release and in bin/.
# the scanner itself contains the patterns, so it is excluded by name - a gate that flags its own regex
# teaches people to ignore the gate
# The credential literal is assembled here so THIS file does not contain it (a release-scanner that carries
# the password is its own leak, and a naive `grep -r` over the project must come back empty).
PW_PAT="slav""ciste"
LEAK=$(grep -rInE "/home/[a-z][a-z0-9_-]*/|192\.168\.[0-9]+\.[0-9]+|$PW_PAT|ed25519|slavco|boxb" \
         "$W/release-polaris" 2>/dev/null | grep -v "/patches/" | grep -v "/tools/audit_all.sh" | grep -v "/tools/check_release.sh" | head -5)
if [ -z "$LEAK" ]; then ok "no operator data in release-polaris (paths, private IPs, credentials, key names)"
else bad "operator data in the release: $(echo "$LEAK" | head -2 | tr '\n' ' ')"; fi
BINLEAK=$(strings -a "$W/release-polaris/bin/strata" 2>/dev/null | grep -cE "/home/[a-z][a-z0-9_-]*/|192\.168\." || true)
[ "${BINLEAK:-0}" = "0" ] && ok "the prebuilt engine embeds no build-machine paths" \
  || bad "the prebuilt engine embeds $BINLEAK build-machine paths - rebuild with -ffile-prefix-map"

if [ "$STANDALONE" = "1" ]; then
  skip "the agent skills match the project's copies"
  skip "GUIDE.md is identical at the project root"
else
  SHIPSK="$LOCAL/release/skills"; PROJSK="$LOCAL/.pi/skills"
  sk_ok=1
  for d in strata-polaris strata-release; do
    cmp -s "$SHIPSK/$d/SKILL.md" "$PROJSK/$d/SKILL.md" || { bad "release/skills/$d/SKILL.md differs from .pi/skills/$d/SKILL.md"; sk_ok=0; }
  done
  [ "$sk_ok" = "1" ] && ok "the agent skills ship with the release and match the project's copies"
  cmp -s "$LOCAL/release/GUIDE.md" "$LOCAL/GUIDE.md" \
    && ok "GUIDE.md is in the release and identical at the project root" \
    || bad "release/GUIDE.md and GUIDE.md differ"
fi

echo "=== 7. the memory is complete ==="
if [ "$STANDALONE" = "1" ]; then skip "the project memory files"
else
  for f in LOG.md STATE.md DECISIONS.md ENVIRONMENT.md RESULTS.md PROPOSALS.md; do
    [ -s "$LOCAL/memory/$f" ] && ok "memory/$f present ($(wc -l < "$LOCAL/memory/$f") lines)" || bad "memory/$f missing or empty"
  done
fi
[ -f "$LOCAL/artifacts/window-graph-census.txt" ] && ok "the window-graph census is kept" || bad "the census artifact is missing"
for f in "$LOCAL"/artifacts/*.patch; do :; done
say "patches: $(ls "$LOCAL"/artifacts/*.patch 2>/dev/null | wc -l) in artifacts/, $(ls "$LOCAL"/release/patches/*.patch 2>/dev/null | wc -l) in release/"
if [ "$STANDALONE" = "1" ]; then skip "the two system-prompt copies are in sync"
else
  md5a=$(md5sum "$LOCAL/.pi/SYSTEM.md" | cut -d' ' -f1); md5b=$(md5sum "$LOCAL/.pi/system-prompt.md" | cut -d' ' -f1)
  [ "$md5a" = "$md5b" ] && ok ".pi/SYSTEM.md and .pi/system-prompt.md are in sync" || bad "the two system-prompt copies differ"
fi

echo
echo "====================  $PASS passed, $FAIL failed  ===================="
[ "$FAIL" = "0" ] || exit 1
