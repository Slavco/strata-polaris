#!/usr/bin/env bash
# 03_get_strata.sh — fetch Strata from GitHub at the pinned release and apply this release's patch series
# (the gfx803 wave64 port + the kernel fixes). Idempotent: skips the steps already done.
#
# Refs this release is pinned to (the same refs the patches were generated against):
#   upstream main  eb6613fa6   https://github.com/Niko1221/Strata   = the v0.2.34 release (engine 0.1.84)
#
# There is no fork merge any more.  Releases up to Release 3 merged functora's `gfx803` branch (PR #8648,
# f464cd92) because the model catalog we needed lived only in the fork's main - that is long upstream, and
# the PR's own gfx803 work is the INKLING engine, which this project does not run.  Release 4 is plain
# upstream plus patches/0*.patch; nothing in the series depends on the fork.
#
# Env: STRATA_WORK (default $HOME/inferencepolaris); STRATA_RELEASE (this release's dir).
set -uo pipefail
WORK="${STRATA_WORK:-$HOME/inferencepolaris}"
RELEASE="${STRATA_RELEASE:-$(cd "$(dirname "$0")" && pwd)}"
REPO="$WORK/strata-pr8648"
UPSTREAM=https://github.com/Niko1221/Strata
BASE=${BASE:-eb6613fa6}
BRANCH=${BRANCH:-gfx803-0234}

mkdir -p "$WORK"
if [ -d "$REPO/.git" ]; then
  echo "repo exists at $REPO - skipping the clone"
else
  echo "=== cloning $UPSTREAM ==="
  git clone "$UPSTREAM" "$REPO" || exit 1
fi
cd "$REPO" || exit 1

echo "=== 1. the remote ==="
git remote get-url origin >/dev/null 2>&1 || git remote add origin "$UPSTREAM"
git fetch origin main --tags || exit 1

echo "=== 2. the pinned base ($BASE, Strata 0.2.34) ==="
git rev-parse --verify "$BASE^{commit}" >/dev/null 2>&1 || { echo "  the base commit $BASE is not in the repo (fetch origin main again)"; exit 1; }
git log --oneline -1 "$BASE" | sed 's/^/  /'

echo "=== 3. branch $BRANCH at the base, then the series ==="
if git rev-parse --verify "$BRANCH" >/dev/null 2>&1; then
  git checkout "$BRANCH" >/dev/null 2>&1 || { echo "  branch $BRANCH exists but cannot be checked out (another worktree?)"; exit 1; }
  echo "  branch $BRANCH exists - checked out"
else
  git checkout -b "$BRANCH" "$BASE" || exit 1
fi

echo "=== 4. apply the release's patch series (git am, 3-way) ==="
n_patches=$(ls "$RELEASE"/patches/0*.patch | wc -l)
n_have=$(git rev-list --count "$BASE"..HEAD 2>/dev/null || echo 0)
if [ "$n_have" = "$n_patches" ]; then
  echo "  the series is already applied ($n_have commits)"
else
  # a fresh branch at the base: apply.  Anything else: say so rather than guessing.
  if [ "$n_have" = "0" ]; then
    git -c user.email="${GIT_EMAIL:-you@local}" -c user.name="${GIT_NAME:-you}" \
        am -3 "$RELEASE"/patches/0*.patch || { echo "  git am failed - resolve and 'git am --continue'"; exit 1; }
    echo "  applied $n_patches patches"
  else
    echo "  the branch has $n_have commits against $n_patches patches - regenerate the series:"
    echo "    git format-patch $BASE..HEAD -o $RELEASE/patches"
    exit 1
  fi
fi

echo "=== 5. the ROCm 5.7 compat shim (the wave64 build's -include header) ==="
SHIM_DIR="${STRATA_SHIM_DIR:-$WORK/gfx803-wave64-shim}"
mkdir -p "$SHIM_DIR"
cp "$RELEASE/patches/strata_rocm57_shim.h" "$SHIM_DIR/strata_rocm57_shim.h"
echo "  shim at $SHIM_DIR/strata_rocm57_shim.h"

echo "=== 6. git identity (repo-local, never global) ==="
git config user.email  >/dev/null 2>&1 || git config user.email "you@local"
git config user.name   >/dev/null 2>&1 || git config user.name  "you"

echo "=== the result ==="
git log --oneline -6
echo
echo "the engine tip: $(git rev-parse --short HEAD) on $(git branch --show-current)"
echo "continue with 04_build_engine.sh"
