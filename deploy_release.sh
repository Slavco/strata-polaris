#!/bin/bash
# deploy_release.sh — push release/ to the box and PROVE every copy matches, in one command.
#
# MAINTAINER TOOL. It expects the maintenance project around it (the flat tool copies, $WORK/project/, the
# audit) and an ssh-reachable box in STRATA_HOST. Nothing in the release *needs* it: the numbered steps,
# bin/verify_bin.sh, tools/verify_release_series.sh and make_manifest.sh all work in a plain checkout.
#
# Why this exists: this project kept FOUR copies of the same scripts -
#   release/                    the source of truth (this repo)
#   $WORK/release-polaris/      the installed release
#   $WORK/<tool>                flat copies the audit and the step scripts invoke by name
#   $WORK/project/release/      the copy the audit reads for its "does the project hang together" gates
# and they drifted silently twice (a stale README, a tool that was never deployed, an audit whose new gate
# never reached the copy being run). `manifest.sha256` turns each of those into a checked fact; this script
# refreshes all of them and then checks.
#
#   ./deploy_release.sh              sync + verify
#   ./deploy_release.sh --check      verify only
set -u
D="$(cd "$(dirname "$0")" && pwd)"          # .../release
HOST="${STRATA_HOST:-}"   # REQUIRED: this script ships to the maintainer's own box
W="${STRATA_WORK_REMOTE:-$HOME/inferencepolaris}"

if [ -z "$HOST" ] && [ "${1:-}" != "--check" ]; then
  echo "STRATA_HOST is not set."
  echo "This is the MAINTAINER's deployment helper (it pushes release-polaris/, the flat tool copies and the"
  echo "project copy to one machine over ssh, then runs the audit there). It is not needed to use the release:"
  echo "00..08 and bin/verify_bin.sh work in place. Set STRATA_HOST=<ssh alias or host> to use it."
  exit 2
fi

if [ "${1:-}" = --check ]; then
  echo "=== verify only ==="
else
  echo "=== 1. push release/ -> $HOST:$W/release-polaris ==="
  # a `python3 -m py_compile` run leaves __pycache__ behind, and scp refuses a directory without -r, which
  # aborted the whole deploy. It is not release content: drop it here and on the remote copies.
  find "$D" -name __pycache__ -type d -prune -exec rm -rf {} + 2>/dev/null
  timeout 120 ssh "$HOST" "rm -rf $W/release-polaris/tools/__pycache__ $W/project/release/tools/__pycache__" 2>/dev/null
  # every top-level FILE, or a new one silently never reaches the box (GUIDE.md and then LICENSE/NOTICE both
  # made the manifest gate read "MISSING" on files that were simply never copied)
  timeout 300 scp -q "$D"/*.sh "$D"/*.md "$D"/LICENSE "$D"/NOTICE "$D"/manifest.sha256 "$HOST:$W/release-polaris/" || exit 1
  timeout 300 scp -q "$D"/tools/* "$HOST:$W/release-polaris/tools/" || exit 1
  # scp never deletes: a series that SHRANK or was renamed left the old files behind and the patch COUNT
  # gate read "15 commits but 17 patches". Mirror the directory: clear it first, then copy.
  timeout 120 ssh "$HOST" "rm -f $W/release-polaris/patches/0*.patch" || exit 1
  timeout 300 scp -q "$D"/patches/*.patch "$HOST:$W/release-polaris/patches/" || exit 1
  # bin/ (51 MB of prebuilt engine) and skills/ (the agent skills) are directories: -r, because scp silently
  # skips a directory without it and the manifest gate then reads "missing" on a file that was simply never
  # deployed. skills/ sits at depth 3, which is also why make_manifest scans depth 3.
  timeout 600 scp -q -r "$D"/bin "$D"/skills "$HOST:$W/release-polaris/" || exit 1

  echo "=== 2. the project copy (what the audit's doc gates read) - the WHOLE project, not just release/ ==="
  # The audit compares files across scripts/ and release/tools/; deploying only release/ left scripts/ stale
  # and the audit correctly reported its OWN copies as drifted. Ship everything the gates read.
  ROOT="$(cd "$D/.." && pwd)"
  timeout 300 scp -q "$D"/* "$HOST:$W/project/release/" 2>/dev/null
  # `scp` without -r SILENTLY skips directories (and 2>/dev/null hides the error), so the subdirs of
  # release/ never reached the project copy: the manifest grew a 13th patch and the gate then read as
  # "10 differ, 3 missing" on a file that had simply never been deployed. Ship the trees too.
  timeout 120 ssh "$HOST" "rm -f $W/project/release/patches/0*.patch" 2>/dev/null
  timeout 300 scp -q -r "$D"/patches "$D"/tools "$D"/skills "$HOST:$W/project/release/" 2>/dev/null
  timeout 600 scp -q -r "$D"/bin "$HOST:$W/project/release/" 2>/dev/null
  timeout 300 scp -q "$D"/tools/* "$HOST:$W/project/release/tools/" 2>/dev/null
  for sub in scripts memory artifacts; do
    timeout 300 scp -q "$ROOT/$sub"/* "$HOST:$W/project/$sub/" 2>/dev/null
  done
  # the kernel knowledge base is part of the project record (KERNEL-FLOW / IMPROVEMENTS / ENGINE-HEALTH)
  timeout 300 ssh "$HOST" "mkdir -p $W/project/strata-kernel-knowledge" && \
    timeout 300 scp -q "$ROOT"/strata-kernel-knowledge/* "$HOST:$W/project/strata-kernel-knowledge/" 2>/dev/null
  timeout 300 scp -q "$ROOT"/AGENTS.md "$ROOT"/PLAN.md "$ROOT"/GUIDE.md "$HOST:$W/project/" 2>/dev/null
  timeout 300 scp -q "$ROOT"/.pi/SYSTEM.md "$ROOT"/.pi/system-prompt.md "$ROOT"/.pi/config.json "$HOST:$W/project/.pi/" 2>/dev/null
  # the skills are part of the project record too; -r because scp silently skips directories without it
  timeout 300 ssh "$HOST" "mkdir -p $W/project/.pi/skills" && timeout 300 scp -q -r "$ROOT"/.pi/skills/* "$HOST:$W/project/.pi/skills/" 2>/dev/null
  timeout 300 ssh "$HOST" "mkdir -p $W/project/artifacts/upstream" && timeout 300 scp -q "$ROOT"/artifacts/upstream/*.md "$HOST:$W/project/artifacts/upstream/" 2>/dev/null

  echo "=== 3. refresh the FLAT copies in \$W (the audit and step scripts call tools by bare name) ==="
  timeout 300 ssh "$HOST" "W=$W; cd \$W && chmod +x release-polaris/*.sh release-polaris/tools/* 2>/dev/null;
    chmod +x release-polaris/bin/*.sh release-polaris/bin/strata* 2>/dev/null;
    n=0; for t in release-polaris/tools/*; do b=\$(basename \"\$t\");
      case \"\$b\" in *.py|*.sh) cp \"\$t\" \"\$W/\$b\" && n=\$((n+1));; esac; done;
    cp release-polaris/strata.sh \$W/strata.sh 2>/dev/null;
    echo \"  \$n flat tools + strata.sh refreshed\"" || exit 1
fi

echo "=== 4. verify every copy against the manifest ==="
rc=0
for target in "$W/release-polaris" "$W/project/release"; do
  timeout 200 ssh "$HOST" "cd $target && ./make_manifest.sh check . 2>&1 | tail -3" || rc=1
done
echo "=== 5. the whole-project gate, run from the deployed audit ==="
# The audit ends with an `echo`, so its EXIT CODE is meaningless - it printed "27 passed, 4 failed" and this
# script still said "deployed and verified". Read the summary line and decide from the number, not the code.
out=$(timeout 600 ssh "$HOST" "cd $W && LOCAL_PROJECT=$W/project ./audit_all.sh 2>&1 | tail -3")
echo "$out"
nf=$(printf '%s\n' "$out" | grep -aoE '[0-9]+ failed' | grep -aoE '[0-9]+' | head -1)
np=$(printf '%s\n' "$out" | grep -aoE '[0-9]+ passed' | grep -aoE '[0-9]+' | head -1)
if [ "${nf:-1}" != "0" ]; then
  echo "  NOT VERIFIED: $nf of $(( ${np:-0} + ${nf:-0} )) gates failed"
  exit 1
fi
echo "  all $np gates passed"
[ "$rc" = 0 ] && echo "deployed and verified" || echo "SOMETHING DID NOT MATCH - fix before shipping"
exit $rc
