#!/usr/bin/env bash
# 07_calibrate_and_verify.sh — tune, then prove what the machine is actually doing.
#
# Run AFTER the server is up and ready (06 + strata.sh start).
#
# Why the order below and not just "run the tuner":
#   * the tuner re-measures the prompt chunks, the PCIe share, the draft floor, the workers and the
#     expert cache (~70 min, an engine restart per candidate) - but it JUDGES THE PROMPT METRIC, and on a
#     GGUF build that number is the prefix-cache path (RESULTS 26): it reported "the split has no
#     winner" while 8% of decode sat on an unbalanced two-card split. So the split is balanced
#     separately, by measurement, with the engine's own per-stage timing.
#   * any setup/calibrate run resets exe / lib_dirs / gpu / layer_split -> apply_engine_config.py goes
#     right after it, every time.
#   * and the last step does not trust the config at all: it reads /proc. server.py rewrites
#     --spec / --spec-min-p / --mtp / --batch-mtp and takes --layer-split from a config KEY, so a config
#     can ask for something the engine never sees. That bug voided three published A/Bs here.
#
# Env: STRATA_WORK, SUDO_PASS (needed or the cpuset / clock floor / IRQ pin silently no-op - see README).
set -uo pipefail
WORK="${STRATA_WORK:-$HOME/inferencepolaris}"
T="$WORK/strata-pr8648/terminal"
CFG="$T/strata-qwen4-35b-a3b-gsq-rco-iq3_s.json"
ELOG="$T/strata-qwen4-35b-a3b-gsq-rco-iq3_s.log"
VENV="$T/.venv/bin/python"
PY=python3
# the tools live next to this script in release/tools/, or flat in $WORK (how this project runs them)
find_tool() { for c in "$WORK/$1" "$(dirname "$0")/tools/$1" "$WORK/release/tools/$1" "$WORK/release-polaris/tools/$1"; do [ -f "$c" ] && { echo "$c"; return; }; done; echo "$1"; }
BENCH=$(find_tool bench.py); BENCHP=$(find_tool bench_prompt.py); Q4=$(find_tool q4_check.py)
APPLY=$(find_tool apply_engine_config.py); BAL=$(find_tool balance_split.py)
CKCMD=$(find_tool check_cmdline.py); CKAFF=$(find_tool check_affinity.py)

restart() {
  "$WORK/strata.sh" stop >/dev/null 2>&1; sleep 4
  # SUDO_PASS matters even here: without a tty the cpuset join, the GPU clock floor and the IRQ pin all
  # silently no-op, and every number this script then prints is measured on a different machine.
  ( cd "$WORK" && SUDO_PASS="${SUDO_PASS:-}" nohup setsid ./strata.sh > /tmp/07_restart.log 2>&1 < /dev/null & )
  for _ in $(seq 1 40); do
    sleep 6
    [ "$(curl -s -m 5 -o /dev/null -w '%{http_code}' http://127.0.0.1:8080/v1/models 2>/dev/null)" = "200" ] || continue
    # /v1/models answers LONG before the engine can serve - it prints before the decode windows exist, so a
    # startup fault looks like a live-but-slow server. The log line below only appears once everything,
    # expert cache included, is loaded. This is the readiness test; the http code is not one.
    if grep -aq "VRAM free with everything loaded" "$ELOG" 2>/dev/null; then
      grep -qai "Memory access fault" "$ELOG" && { echo "  the engine logged a GPU memory fault this start"; return 1; }
      return 0
    fi
  done
  echo "  the server did not finish starting - see /tmp/07_restart.log and $ELOG"; return 1
}

cd "$WORK" || exit 1

SNAP="$(find_tool config_snapshot.py)"
BENCHI="$(find_tool bench_interactive.py)"

echo "=== 0. is the run config the one we think it is? ==="
# server.py REWRITES the config on start, so an experiment's env can survive its own cleanup and every
# later "restore from my copy" restores the contaminated copy. Pin it, verify it, restore from the pin.
if [ -f "$WORK/strata-run-config.$(basename "$CFG").pinned" ]; then
  "$PY" "$SNAP" verify --config "$CFG" || echo "  ^ drifted - restore before measuring anything"
else
  echo "  no pin yet - saving this config as the reference (do this once the config is right)"
  "$PY" "$SNAP" save --config "$CFG"
fi

echo "=== 1. Strata's own hardware tuner (~70 min; an engine restart per candidate) ==="
# MUST be the terminal venv: calibrate_config() imports jinja2, which system python3 lacks, and it then
# fails fast and leaves the config untouched - indistinguishable from "the defaults already won".
"$VENV" "$(find_tool run_calibrate.py)" "$CFG" 2>&1 | tail -6

echo "=== 2. re-point the config at OUR engine (calibrate resets these three) ==="
"$PY" "$APPLY" --config "$CFG" 2>&1 | tail -4 || echo "  apply_engine_config failed"

echo "=== 3. restart and measure the baseline ==="
restart || exit 1
"$PY" "$BENCH" --rounds 5 --label "post-calibration" 2>&1 | grep -E "HEADLINE|SUSTAINED|  (short|medium|long|prefill) "

echo "=== 4. the COLD prompt throughput (bench.py's prompt column is a prefix-cache artifact) ==="
"$PY" "$BENCHP" --n 3 --label "post-calibration" 2>&1 | tail -5

echo "=== 5. balance the two cards (the tuner judges this on the broken metric) ==="
# Reads STRATA_SPLIT_TIMING's per-stage GPU wait at a few boundaries and measures the best one. With
# --pipeline-windows 2 the stages overlap, so throughput is bounded by the SLOWER stage - which is what
# this flattens. ~20 min. Skip with SKIP_SPLIT=1.
if [ "${SKIP_SPLIT:-0}" != 1 ]; then
  "$PY" "$BAL" --rounds 3 2>&1 | tail -12
  restart || exit 1
  "$PY" "$BENCH" --rounds 3 --label "split-balanced" 2>&1 | grep -E "HEADLINE|SUSTAINED"
fi

echo "=== 6. the correctness pass (greedy; expect 4/4) ==="
"$PY" "$Q4" 2>&1 | tail -6

echo "=== 7. does the RUNNING engine match the config? (read from /proc, not from the JSON) ==="
if "$PY" "$CKCMD" --config "$CFG"; then :; else
  echo "  ^ the live engine does NOT match the config - server.py rewrites some of it"
fi
if "$PY" "$CKAFF" --all; then :; else
  echo "  ^ a thread can be scheduled on an excluded CPU. Was the server started by strata.sh (a cpuset"
  echo "    clamps a thread that widens itself) and not by hand or by ab.py (a taskset does not)?"
fi

echo "=== 8. the OTHER regime: what a person actually experiences ==="
# bench.py's sustained number is the mean of its long cases - the slowest shape the box does. Per-request
# decode over real traffic runs p50 ~33 / p90 ~42 / max ~45, and which regime you get is draft acceptance
# (r=+0.80), not a stall (expert cache 99.8% hit). Quote the distribution, not one mean.
"$PY" "$BENCHI" --rounds 3 --label "interactive profile" 2>&1 | grep -E "case |chat |story |qa |ALL |HEADLINE|FAST TAIL|short-context"

echo "=== 9. the cards as the kernel sees them ==="
for c in /sys/class/drm/card[0-9]*/device; do
  [ -e "$c/power_dpm_force_performance_level" ] || continue
  LV=$(cat "$c/power_dpm_force_performance_level" 2>/dev/null)
  SP=$(cat "$c/current_link_speed" 2>/dev/null)
  echo "  $(readlink -f "$c"): power level $LV, link $SP"
done
echo "  (level 'high' is the shipped setting: it holds sclk/mclk at the top DPM bin between bursts,"
echo "   worth ~+0.5 sustained. STRATA_GPU_POWER=auto ./strata.sh reverts it.)"

echo "=== 10. pin the tuned config, and say how to reach it ==="
"$PY" "$SNAP" save --config "$CFG"
echo "  the server binds 127.0.0.1:8080 only - from another machine use the ssh alias, not the address:"
echo "      ssh -N -L 18080:127.0.0.1:8080 <host>   then  http://127.0.0.1:18080/v1"
echo
echo "=== 11. the whole-project gate (source, binary, release, server, correctness, memory) ==="
if [ -f "$(find_tool audit_all.sh)" ]; then
  LOCAL_PROJECT="${LOCAL_PROJECT:-$WORK/project}" STRATA_WORK="$WORK" "$(find_tool audit_all.sh)" 2>&1 | tail -6
else
  echo "  audit_all.sh not found - skipped"
fi
