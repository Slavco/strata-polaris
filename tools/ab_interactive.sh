#!/bin/bash
# ab_interactive.sh — A/B engine args on the INTERACTIVE profile, with controls bracketing the run.
#
# Same discipline as the other A/B scripts (control first, control last, interleaved arms), but it
# measures with bench_interactive.py, which reports the short-prompt regime where the box actually
# spends its life - and prints the window time, which is what decides tok/s.
#
#   ./ab_interactive.sh "gpu 1,0|--gpu 1,0" "gpu 0,1|--gpu 0,1"
#
# Each arm is "label|config-json-patch" where the patch is a python expression applied to the loaded
# config dict, or empty for the shipped config. Rounds: $ROUNDS (default 3).
set -u
W=${STRATA_WORK:-$HOME/inferencepolaris}
T=$W/strata-pr8648/terminal
CFG=$T/strata-qwen4-35b-a3b-gsq-rco-iq3_s.json
ELOG=$T/strata-qwen4-35b-a3b-gsq-rco-iq3_s.log
SNAP=$W/strata-run-config.$(basename "$CFG").pinned
ROUNDS=${ROUNDS:-3}
OUT=${OUT:-/tmp/abi}
mkdir -p "$OUT"
cd "$W" || exit 1
[ -f "$SNAP" ] || { echo "no config pin at $SNAP - run: python3 config_snapshot.py save"; exit 2; }

run_arm() {           # $1 label, $2 python patch (may be empty)
  local label="$1" patch="${2:-}"
  cp "$SNAP" "$CFG"
  if [ -n "$patch" ]; then
    python3 - "$CFG" "$patch" <<'PY' || { echo "  patch failed: $2"; return 1; }
import json, sys
p, expr = sys.argv[1], sys.argv[2]
d = json.load(open(p, encoding="utf-8-sig"))
exec(expr)
json.dump(d, open(p, "w", encoding="utf-8"), indent=1)
PY
  fi
  : > "$ELOG" 2>/dev/null || true
  ./strata.sh stop >/dev/null 2>&1; sleep 5
  SUDO_PASS="${SUDO_PASS:-}" nohup setsid ./strata.sh > "$OUT/${label// /_}.start.log" 2>&1 < /dev/null &
  disown 2>/dev/null || true
  local i r=TIMEOUT
  for i in $(seq 1 30); do
    sleep 6
    [ "$(curl -s -m 5 -o /dev/null -w '%{http_code}' http://127.0.0.1:8080/v1/models 2>/dev/null)" = "200" ] && { r=UP; break; }
    grep -qi "Memory access fault" "$ELOG" 2>/dev/null && { r=FAULT; break; }
  done
  if [ "$r" != UP ]; then printf "  %-22s %s\n" "$label" "$r"; return 1; fi
  # sample what the desktop is doing to the cards while we measure
  ( for i in $(seq 1 90); do
      printf "%s %s\n" "$(cat /sys/class/drm/card0/device/gpu_busy_percent 2>/dev/null)" \
                       "$(cat /sys/class/drm/card1/device/gpu_busy_percent 2>/dev/null)"
      sleep 2
    done ) > "$OUT/${label// /_}.busy" &
  local s=$!
  python3 bench_interactive.py --rounds "$ROUNDS" --label "$label" 2>&1 | tee "$OUT/${label// /_}.bench"
  kill $s 2>/dev/null
  local b0=$(awk '{s+=$1; n++} END{if(n)printf "%.0f", s/n; else print "-"}' "$OUT/${label// /_}.busy" 2>/dev/null)
  local b1=$(awk '{s+=$2; n++} END{if(n)printf "%.0f", s/n; else print "-"}' "$OUT/${label// /_}.busy" 2>/dev/null)
  echo "  (desktop GPU busy during this arm: card0 ${b0}%  card1 ${b1}%)"
  cp "$ELOG" "$OUT/${label// /_}.engine.log" 2>/dev/null
}

echo "=== control (shipped config) ==="
run_arm "control-a" ""
for spec in "$@"; do
  label="${spec%%|*}"; patch="${spec#*|}"
  [ "$patch" = "$spec" ] && patch=""
  echo "=== arm: $label ==="
  run_arm "$label" "$patch"
done
echo "=== control again (the drift check) ==="
run_arm "control-b" ""

echo
echo "================= summary ================="
for f in "$OUT"/*.bench; do
  [ -f "$f" ] || continue
  n=$(basename "$f" .bench)
  printf "  %-24s median %s  p90 %s  win_ms %s\n" "$n" \
    "$(grep -a 'HEADLINE' "$f" | grep -oE '[0-9]+\.[0-9]+' | head -1)" \
    "$(grep -a 'FAST TAIL' "$f" | grep -oE '[0-9]+\.[0-9]+' | head -1)" \
    "$(grep -aE '^  ALL' "$f" | awk '{print $(NF-1)}')"
done
cp "$SNAP" "$CFG"
echo "(the config is restored to the pin; restart the server to go back to it)"
