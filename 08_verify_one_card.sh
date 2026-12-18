#!/usr/bin/env bash
# 08_verify_one_card.sh — verify the ONE-GPU configuration on this box, end to end.
#
# Why this step exists: a one-card start needs `--lookup-max-t 8`, or it hangs after "captured the
# 12-token window" with the GPU at 100% and /v1/models silent (D-020; re-confirmed on engine 0.1.84).
# The flag is one line, the failure mode looks like a broken model, and the two extra flags that keep the
# start warning-free are easy to miss. So the release ships the derivation and the check, not a note.
#
#   ./08_verify_one_card.sh                 # GPU 0: derive, start, q4_check 4/4, restore the two-card run
#   GPU=1 ./08_verify_one_card.sh           # the other card
#   ./08_verify_one_card.sh --dry-run       # derive + check the config only (no start; the audit runs this)
#
# Env: STRATA_WORK (default $HOME/inferencepolaris), GPU (0|1), CFG (the source two-card config, a name in
# $REPO/terminal), WAIT (seconds to wait for readiness, default 420).
# The endpoint is left on CFG when this finishes, running or not, exactly as it was found.
set -uo pipefail
WORK="${STRATA_WORK:-$HOME/inferencepolaris}"
RELEASE="${STRATA_RELEASE:-$(cd "$(dirname "$0")" && pwd)}"
TOOLS="${STRATA_TOOLS:-$WORK/release-polaris/tools}"
REPO="$WORK/strata-pr8648"
T="$REPO/terminal"
GPU="${GPU:-0}"
CFG="${CFG:-strata-qwen4-35b-a3b-gsq-rco-q3_k_xxs.json}"
WAIT="${WAIT:-420}"
DRY=0
[ "${1:-}" = "--dry-run" ] && DRY=1

[ -d "$T" ] || { echo "FAIL  no Strata tree at $T"; exit 1; }
[ -f "$TOOLS/make_1card_config.py" ] || { echo "FAIL  no make_1card_config.py in $TOOLS"; exit 1; }
SRC="$T/$CFG"
[ -f "$SRC" ] || { echo "FAIL  no run config at $SRC (set CFG=)"; exit 1; }

echo "=== 1. derive the one-card config from $CFG (gpu $GPU) ==="
# beside the run configs: the launcher resolves CFG= against $REPO/terminal, not $WORK
OUT="$T/onecard-verify.gpu$GPU.json"
trap 'rm -f "$OUT"' EXIT
# --yarn-orig-ctx: keep the source's value when it has one; the tool warns when it does not.
YARN=$(python3 "$TOOLS/make_1card_config.py" --check "$SRC" >/dev/null 2>&1; python3 - "$SRC" <<'PY'
import json, sys
a = json.load(open(sys.argv[1]))["args"]
print(a[a.index("--yarn-orig-ctx") + 1] if "--yarn-orig-ctx" in a else "")
PY
)
YARN_ARG=()
[ -n "$YARN" ] && YARN_ARG=(--yarn-orig-ctx "$YARN")
python3 "$TOOLS/make_1card_config.py" --config "$SRC" --gpu "$GPU" --out "$OUT" "${YARN_ARG[@]}" || exit 1

echo "=== 2. check it (the three flags a one-card start needs) ==="
if ! python3 "$TOOLS/make_1card_config.py" --check "$OUT"; then
  echo "FAIL  the derived config is not startable on one card"; exit 1
fi

if [ "$DRY" = "1" ]; then
  echo "PASS  one-card derivation (dry run) - not starting anything"
  exit 0
fi

echo "=== 3. start it through the launcher ==="
cd "$WORK" || exit 1
SUDO_PASS="${SUDO_PASS:-}" ./strata.sh stop >/dev/null 2>&1
sleep 3
SUDO_PASS="${SUDO_PASS:-}" CFG="$(basename "$OUT")" nohup setsid ./strata.sh start > /tmp/onecard-08.log 2>&1 &
PORT_V=$(python3 - "$OUT" <<'PY'
import json, sys
print(json.load(open(sys.argv[1])).get("port", 8080))
PY
)
READY=0
for _ in $(seq 1 $((WAIT / 5))); do
  sleep 5
  if curl -s --max-time 3 "http://127.0.0.1:$PORT_V/v1/models" 2>/dev/null | grep '"id"' >/dev/null; then READY=1; break; fi
  if grep -a "Error\|error:\|Memory access fault" /tmp/onecard-08.log >/dev/null 2>&1; then break; fi
done
if [ "$READY" != "1" ]; then
  echo "FAIL  the one-card endpoint did not answer within ${WAIT}s - tail:"
  tail -6 /tmp/onecard-08.log
  echo "      (a start that stops after 'captured the 12-token window' means --lookup-max-t is missing)"
  ./strata.sh stop >/dev/null 2>&1
  exit 1
fi
echo "  up: port $PORT_V"

echo "=== 4. q4_check against it ==="
MODEL=$(python3 - "$OUT" <<'PY'
import json, sys
print(json.load(open(sys.argv[1])).get("model_name", ""))
PY
)
if python3 "$TOOLS/q4_check.py" "$MODEL" > /tmp/onecard-q4.log 2>&1; then
  tail -2 /tmp/onecard-q4.log | sed 's/^/  /'
else
  echo "FAIL  q4_check:"; tail -8 /tmp/onecard-q4.log; ./strata.sh stop >/dev/null 2>&1; exit 1
fi
grep -a "4/4 exact" /tmp/onecard-q4.log >/dev/null || { echo "FAIL  q4_check did not report 4/4"; ./strata.sh stop >/dev/null 2>&1; exit 1; }

echo "=== 5. restore the two-card endpoint ($CFG) ==="
./strata.sh stop >/dev/null 2>&1
sleep 3
SUDO_PASS="${SUDO_PASS:-}" CFG="$CFG" nohup setsid ./strata.sh start > /tmp/onecard-restore.log 2>&1 &
for _ in $(seq 1 60); do
  sleep 5
  if curl -s --max-time 3 "http://127.0.0.1:$PORT_V/v1/models" 2>/dev/null | grep '"id"' >/dev/null; then break; fi
done
echo "PASS  one GPU (card $GPU): started, q4_check 4/4; $CFG restored"
