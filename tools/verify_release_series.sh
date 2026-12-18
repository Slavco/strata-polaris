#!/bin/bash
# verify_release_series.sh — does release/patches/0*.patch, applied to the pinned base, reproduce the
# verified tree byte for byte? (The release's whole claim. Re-run after ANY new patch.)
#
# Cheap: a git worktree from the existing object store, no clone, no GPU.
set -u
# every path derives from STRATA_WORK (the project root on the box); REPO/PATCHDIR still override it
W=${STRATA_WORK:-$HOME/inferencepolaris}
REPO=${REPO:-$W/strata-pr8648}
PATCHDIR=${1:-${PATCHDIR:-$W/release-polaris/patches}}
# MUST be absolute: the script cd's into a worktree before `git am`, and a relative argument then resolves
# against the worktree - which reads as "the series is broken" when only the invocation was relative.
PATCHDIR=$(cd "$PATCHDIR" 2>/dev/null && pwd) || { echo "no such patch dir: $1"; exit 2; }
WT=/tmp/release-verify-wt
BASE=${BASE:-eb6613fa6}            # upstream main at the v0.2.34 release (Strata 0.2.34, engine 0.1.84)
HEAD_REF=${HEAD_REF:-gfx803-0234}  # the verified tip on this box

rm -rf "$WT"
git -C "$REPO" worktree prune
echo "=== the base ==="
git -C "$REPO" log --oneline -1 "$BASE"
echo "=== the verified tip ==="
git -C "$REPO" log --oneline -1 "$HEAD_REF"

echo "=== the patches ==="
ls "$PATCHDIR"/0*.patch | sed "s#$PATCHDIR/##"
n=$(ls "$PATCHDIR"/0*.patch | wc -l)
echo "  $n patches"

git -C "$REPO" worktree add --detach "$WT" "$BASE" >/dev/null 2>&1 || { echo "worktree add failed"; exit 1; }
cd "$WT" || exit 1
git -C "$WT" checkout --detach "$BASE" >/dev/null 2>&1

# git am needs an identity in a detached worktree
git -C "$WT" -c user.email=verify@local -c user.name=verify am -3 "$PATCHDIR"/0*.patch > /tmp/release-am.log 2>&1
rc=$?
echo "=== git am exit=$rc ==="
tail -4 /tmp/release-am.log
[ $rc -ne 0 ] && { echo "THE SERIES DOES NOT APPLY - the release is broken"; git -C "$WT" status --short | head; exit 1; }

echo "=== the tree the series produces vs the verified tree ==="
A=$(git -C "$WT" rev-parse HEAD^{tree})
B=$(git -C "$REPO" rev-parse "$HEAD_REF"^{tree})
echo "  series tree:  $A"
echo "  verified tree: $B"
if [ "$A" = "$B" ]; then
  echo "  IDENTICAL - the release reproduces the verified tree"
else
  echo "  DIFFERS - what changed (tree $A vs $B):"
  git -C "$REPO" diff --stat "$A" "$B" 2>/dev/null | tail -20 || git -C "$REPO" diff --stat "$A" "$B" | tail -20
fi

git -C "$REPO" worktree remove --force "$WT" 2>/dev/null || rm -rf "$WT"
echo "done"
