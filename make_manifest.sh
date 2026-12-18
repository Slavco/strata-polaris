#!/bin/bash
# make_manifest.sh — write (and check) a sha256 manifest of the release.
#
# Why: this project keeps THREE copies of the release - the one in the repo, the one deployed on the box as
# release-polaris/, and a copy under $WORK/project/. They drifted silently twice (a stale README, a tool that
# was never deployed). A manifest turns "did I deploy it?" into one command.
#
#   ./make_manifest.sh            write release/manifest.sha256
#   ./make_manifest.sh check DIR  verify DIR against the manifest (exit 1 on any difference)
set -u
D="$(cd "$(dirname "$0")" && pwd)"
cd "$D" || exit 1

if [ "${1:-}" = check ]; then
  TARGET="${2:?usage: make_manifest.sh check <dir>}"
  M="$D/manifest.sha256"
  [ -f "$M" ] || { echo "no manifest at $M - run: ./make_manifest.sh"; exit 2; }
  [ -d "$TARGET" ] || { echo "no such dir: $TARGET"; exit 2; }
  bad=0; miss=0
  while read -r hash path; do
    [ -f "$TARGET/$path" ] || { echo "  MISSING  $path"; miss=$((miss+1)); continue; }
    h=$(sha256sum "$TARGET/$path" | cut -d' ' -f1)
    [ "$h" = "$hash" ] || { echo "  DIFFERS  $path"; bad=$((bad+1)); }
  done < "$M"
  n=$(grep -c "" "$M")
  if [ "$bad" = 0 ] && [ "$miss" = 0 ]; then echo "  ok: $TARGET matches the manifest ($n files)"; exit 0; fi
  echo "  $bad differ, $miss missing, of $n - $TARGET is NOT the shipped release"
  exit 1
fi

: > manifest.sha256
for f in $(find . -maxdepth 3 -type f \
    ! -name manifest.sha256 ! -name '*.bundle' ! -name '*.pyc' \
    ! -path './.git/*' ! -path '*/__pycache__/*' | sed 's|^\./||' | sort); do
  sha256sum "$f" >> manifest.sha256
done
echo "wrote manifest.sha256 ($(grep -c '' manifest.sha256) files)"
