#!/usr/bin/env bash
# strata.sh — start, stop and inspect the Strata Qwen4-35B-A3B server on Polaris.
# Standalone: no project assistance needed. Copy this file and the model files anywhere.
#
#   ./strata.sh start     start the server (foreground; Ctrl-C stops)
#   ./strata.sh shared    2 concurrent engine slots (+15% aggregate, -13% per request)
#   ./strata.sh stop      stop it
#   ./strata.sh status    is it up, and what does it think it is
#   ./strata.sh verify    the CPU/GPU/VRAM state after the startup
#
# The environment overrides (all optional):
#   STRATA_WORK       the install root    (default $HOME/inferencepolaris)
#   CFG               the run config       (default strata-qwen4-35b-a3b-gsq-rco-iq3_s.json)
#   MASK              the CPU mask        (default 0-23 = the first thread of every physical core)
#   STRATA_GPU_POWER  high|auto           (default high: the DPM pinned to the top state)
#   PORT              the server port     (default 8080)
#
# The tuning flags (the spec floor, the KV window, the pool workers) live in the run config:
#   $WORK/strata-pr8648/terminal/strata-qwen4-35b-a3b-gsq-rco-iq3_s.json
#
# ---------------------------------------------------------------------------
# THE SHIPPED CONFIG - what this box is meant to be running.
#
#   run config  strata-qwen4-35b-a3b-gsq-rco-iq3_s.json   (model id qwen4-35b-a3b-gsq-rco-iq3_s)
#   engine      $D/build-q4lite/strata   gfx803 / wave64 / ROCm 5.7
#   drafter     the MTP at $D/../mtp-rt-blk40 (a reduced 106,299-token draft head)
#
# The flags that matter, as they are in the RUNNING engine:
#
#   --serve --vision --expert-cache auto --prefill 4096 --vram-reserve-mib 512 --kv int8
#   --max-context 262144 --kv-resident 8192 --pipeline-windows 2 --layer-split 21
#   --spec 3 --spec-min-p 0.7 --pool-cores 1-7,12-19 --pool-workers 15
#   --aux-cpus 8-11,20-23 --host-core sibling
#
# Read them from /proc/<engine>/cmdline, not from the config: server.py rewrites several of the flags
# the config appears to set, so the config is a wish and /proc is the fact. `./strata.sh status` now
# prints them for you, with the per-thread placement, so "am I running the shipped config?" is one
# command instead of a memory test.
#
# Measured on this box and REJECTED - deliberately not in the config, so do not re-add them here:
#
#   --kv q4_0        correct (q4_check 4/4) and it did free the bytes, but the expert cache absorbed
#                    them: 26.0 tok/s against 26.8 / 27.1 controls, window time 72.6 vs 68.4/62.5 ms.
#                    Keep int8.                                  (measured; see README's closed levers)
#   --draft dflash2  DFlash2 RUNS here since engine 6f7944aeb (it is compiled in; the old "needs a
#                    wave32 GPU" gate is Inkling2's, not ours) - but it drafts 1.38-1.41 tokens a
#                    round against the MTP's 1.79-1.86, and it switches --pipeline-windows 2 OFF,
#                    because it drafts from the finished window's taps on every stage. Needs
#                    STRATA_DF2_PRIO=0 to start at all on ROCm 5.7.   (measured; see README)
#   STRATA_MTREE=1   bit-exact over 225 windows and free, but the chain-shaped tree wins nothing.
#                                                        (measured; see README's closed levers)
#   --spec 5 / 7     the drafting policy was measured out: 36.4 / 37.8 / 37.7 ms/token at K = 2/3/5.
#                                                                             PROPOSALS session 9
# ---------------------------------------------------------------------------
set -uo pipefail

# sudo, usable from a script. A plain `sudo` needs a tty, so a restart issued by a harness (nohup, no
# terminal) silently skipped the cpuset - and the launcher then fell back to taskset alone, which a
# thread can widen itself out of. Set SUDO_PASS (or have a cached credential / a tty) to get the cpuset.
SUDO="sudo"
if [ -n "${SUDO_PASS:-}" ]; then
  SUDO="sudo -S -p ''"
  _sudo() { printf '%s\n' "$SUDO_PASS" | sudo -S -p '' "$@"; }
else
  _sudo() { sudo "$@"; }
fi

WORK="${STRATA_WORK:-$HOME/inferencepolaris}"
D="$WORK/strata-pr8648/terminal"
CFG="${CFG:-strata-qwen4-35b-a3b-gsq-rco-iq3_s.json}"   # CFG=<other config> runs a different endpoint on the same launcher (same cpuset, clocks, IRQ pin)
PORT="${PORT:-8080}"
MASK="${MASK:-0-23}"
CG=/sys/fs/cgroup/strata-infer

MODE=start; PAR=""
case "${1:-start}" in
  shared) MODE=start; PAR="--parallel 2"
    echo "shared mode: 2 engine slots (+15% aggregate throughput, slower per request)"; shift ;;
  stop) pkill -f "serve/[s]erver.py" 2>/dev/null; pkill -x strata-host 2>/dev/null
    echo "stopped."; exit 0 ;;
  status)
    if curl -s --max-time 5 "http://127.0.0.1:$PORT/v1/models" | grep '"id"' >/dev/null; then
      echo "up: $(curl -s --max-time 5 "http://127.0.0.1:$PORT/v1/models" | head -c 120)"
      E=$(pgrep -x strata-host | head -1)
      if [ -n "$E" ]; then
        echo "engine pid $E  cgroup $(sed 's/^[0-9]*:://' /proc/$E/cgroup)"
        # The flags that are ACTUALLY in force. Not the run config: server.py rewrites several of
        # them, so the config is what we asked for and this is what the engine is doing.
        echo "live tuning flags (from /proc/$E/cmdline):"
        python3 - "$E" <<'PY'
import sys
cl = [x.decode("utf-8", "replace") for x in open(f"/proc/{sys.argv[1]}/cmdline", "rb").read().split(b"\0") if x]
KEEP = ("--expert-cache", "--prefill", "--vram-reserve-mib", "--kv", "--kv-resident", "--max-context",
        "--pipeline-windows", "--layer-split", "--spec", "--spec-min-p", "--pool-cores", "--pool-workers",
        "--aux-cpus", "--host-core", "--draft", "--draft-model", "--draft-fallback")
BOOL = ("--serve", "--vision", "--deterministic")
out = []
for i, a in enumerate(cl):
    if a in KEEP:
        v = cl[i + 1] if i + 1 < len(cl) and not cl[i + 1].startswith("--") else ""
        out.append((a + " " + v).rstrip())
    elif a in BOOL:
        out.append(a)
print("    " + "\n    ".join(out)) if out else print("    (no tuning flags in the cmdline at all)")
PY
        # The launcher's mask is on the PROCESS; the engine then pins each thread inside it, so the
        # main thread's own affinity is the host core (cpu 0), NOT the isolation mask. Printing only
        # that read as "mask 0" and looked like a fault. What matters is that no thread of ours can
        # reach an excluded CPU, so show every thread's placement.
        echo "thread placement (count  cpus) - every line must be inside $MASK:"
        for d in /proc/$E/task/*; do grep -h Cpus_allowed_list "$d/status" 2>/dev/null | cut -f2; done \
          | sort | uniq -c | sort -rn | sed 's/^/    /'
        outside=$(for d in /proc/$E/task/*; do grep -h Cpus_allowed_list "$d/status" 2>/dev/null | cut -f2; done \
          | python3 -c "
import sys
mask = set()
for r in '$MASK'.split(','):
    a, _, b = r.partition('-')
    mask |= set(range(int(a), int(b) + 1)) if b else {int(a)}
bad = set()
for line in sys.stdin:
    for r in line.strip().split(','):
        if not r: continue
        a, _, b = r.partition('-')
        bad |= (set(range(int(a), int(b) + 1)) if b else {int(a)})
print(sorted(bad - mask)[:8])
")
        echo "threads that can leave $MASK: $outside"
      fi
    else echo "down."; fi
    exit 0 ;;
  verify)
    echo "=== the standalone verification ==="
    BIN="$D/build-q4lite/strata"
    echo -n "  the engine binary: "; [ -x "$BIN" ] && echo "$BIN" || echo "MISSING at $BIN"
    echo -n "  the engine version + arch stamp: "
    ROCM_PATH=/opt/rocm-5.7.0 LD_LIBRARY_PATH=/opt/rocm-5.7.0/lib "$BIN" --version 2>/dev/null | head -1
    ARCH=$(strings -a "$BIN" 2>/dev/null | grep -o "amdgcn-amd-amdhsa--gfx803" | head -1)
    echo "  built for gfx803: ${ARCH:-NO - the wrong binary}"
    echo -n "  the run config: "; [ -f "$D/$CFG" ] && echo "OK" || echo "MISSING"
    # the model folder is whatever the run config says (own_gguf_dir), so nothing here carries a user path
    GGDIR=$(python3 -c 'import json,sys
try: print(json.load(open(sys.argv[1])).get("own_gguf_dir") or "")
except Exception: pass' "$D/$CFG" 2>/dev/null)
    echo -n "  the model files: "; if [ -n "$GGDIR" ]; then ls "$GGDIR"/*.gguf 2>/dev/null | wc -l; else echo "(own_gguf_dir not in the config)"; fi
    echo -n "  the pack: "; [ -f "$WORK/Strata-data/packs/qwen4-35b-a3b-gsq-rco-iq3_s/dense.bin" ] && echo OK || echo MISSING
    echo -n "  the MTP runtime: "; [ -d "$WORK/Strata-data/models/qwen4-35b-a3b/prepared/GSQ-RCO-IQ3_S/mtp-rt-blk40" ] && echo OK || echo MISSING

    # The check that catches the quietest class of bug on this box: the run config is NOT the engine's
    # command line. server.py rewrites --spec/--spec-min-p/--mtp/--batch-mtp and takes --layer-split from
    # a config KEY, so a config can ask for something the engine never sees (RESULTS 26: three published
    # A/Bs measured two identical engines this way).
    echo "  --- does the RUNNING engine match the config? ---"
    CK=""
    for c in "$WORK/check_cmdline.py" "$WORK/release/tools/check_cmdline.py" "$(dirname "$0")/tools/check_cmdline.py"; do
      [ -f "$c" ] && { CK="$c"; break; }
    done
    if [ -n "$CK" ]; then python3 "$CK" --config "$D/$CFG" || echo "  ^ the live engine does NOT match the config"; else
      echo "  (check_cmdline.py not found next to strata.sh or in tools/ - skipped)"; fi

    echo "  --- isolation, read from /proc (never from the flag list) ---"
    E=$(pgrep -x strata-host | head -1)
    [ -n "$E" ] && echo "  engine pid $E  main-thread mask $(grep Cpus_allowed_list /proc/$E/status | cut -f2)  cgroup $(sed 's/^[0-9]*:://' /proc/$E/cgroup)" \
      || echo "  the engine is not running"
    AF=""
    for c in "$WORK/check_affinity.py" "$WORK/release/tools/check_affinity.py" "$(dirname "$0")/tools/check_affinity.py"; do
      [ -f "$c" ] && { AF="$c"; break; }
    done
    if [ -n "$AF" ]; then
      # --all walks the server tree. A cpuset (strata.sh) clamps a thread that widens itself; a taskset
      # (ab.py, a hand start) does not - so this also tells you HOW the server was launched.
      python3 "$AF" --mask "$MASK" --all | sed 's/^/  /'
    else echo "  (check_affinity.py not found - skipped)"; fi

    echo "  --- the cards ---"
    for c in /sys/class/drm/card*/device; do
      [ -e "$c/power_dpm_force_performance_level" ] || continue
      LV=$(cat "$c/power_dpm_force_performance_level" 2>/dev/null)
      SP=$(cat "$c/current_link_speed" 2>/dev/null)
      WD=$(cat "$c/current_link_width" 2>/dev/null)
      echo "  $(readlink -f "$c"): level $LV  link $SP  width $WD"
    done

    echo "  --- a live request ---"
    curl -s --max-time 90 -H 'content-type: application/json' -d "{\
      \"model\":\"qwen4-35b-a3b-gsq-rco-iq3_s\",\
      \"messages\":[{\"role\":\"user\",\"content\":\"Reply with only the number: what is 27 * 43?\"}],\
      \"max_tokens\":16,\"temperature\":0}" \
      "http://127.0.0.1:$PORT/v1/chat/completions" | head -c 300; echo
    exit 0 ;;
  start) ;;
  *) echo "usage: $0 [start|shared|stop|status|verify]" >&2; exit 2 ;;
esac

export ROCM_PATH=/opt/rocm-5.7.0
export LD_LIBRARY_PATH=/opt/rocm-5.7.0/lib
export PATH="/usr/local/bin:/usr/bin:/bin"

echo "=== the machine-level setup ==="

# CPU isolation: create the cpuset once, join it, then exec - the server keeps this pid and the
# engine and strata-vision inherit the cgroup when they fork. A cpuset and not just taskset because
# a task CAN widen itself out of a taskset (Strata does) but cannot leave a cpuset.
if [ ! -d "$CG" ]; then
  _sudo bash -c "
    mkdir -p $CG 2>/dev/null
    grep -q cpuset /sys/fs/cgroup/cgroup.subtree_control || echo +cpuset > /sys/fs/cgroup/cgroup.subtree_control
    echo $MASK > $CG/cpuset.cpus" >/dev/null 2>&1 || true
fi
if [ -e "$CG/cgroup.procs" ]; then
  echo $$ | _sudo tee "$CG/cgroup.procs" >/dev/null 2>&1 \
    && echo "cpu isolation on: $MASK (SMT siblings excluded)" \
    || echo "WARN: could not join $CG (sudo needs a tty or a cached credential) - falling back to taskset only"
else
  echo "WARN: no cpuset at $CG - taskset only; a thread CAN widen itself back out (see check_affinity.py)"
fi

# GPU power: pin the cards' DPM to the highest state so the PCIe link stays at 8GT/s and the clocks
# stay at the top DPM bin. Measured +~0.6 tok/s sustained. STRATA_GPU_POWER=auto reverts.
if [ "${STRATA_GPU_POWER:-high}" != auto ]; then
  n=0
  for c in /sys/class/drm/card[0-9]*/device; do
    [ -f "$c/power_dpm_force_performance_level" ] || continue
    if echo high | _sudo tee "$c/power_dpm_force_performance_level" >/dev/null 2>&1; then n=$((n+1)); fi
  done
  if [ "$n" = 0 ]; then echo "WARN: could not set the GPU power level (needs sudo / SUDO_PASS) - the"
    echo "      cards may drop clocks between decode bursts (worth ~0.5 tok/s sustained)"; else
    echo "gpu power: high on $n card(s) (STRATA_GPU_POWER=auto reverts)"; fi
fi

# The IRQ affinity: the GPU interrupts off the worker cores' hyperthreads (measured neutral, free).
for irq in 89 90; do
  [ -e "/proc/irq/$irq/smp_affinity_list" ] && echo 46 | _sudo tee "/proc/irq/$irq/smp_affinity_list" >/dev/null 2>&1
done

# A second server behind a running one cannot bind the port, dies, and leaves the OLD process serving -
# which is how a harness-started server (no cpuset, no taskset) silently survives a "restart". Stop
# anything already answering before exec'ing ours.
if curl -s -m 3 "http://127.0.0.1:$PORT/v1/models" | grep '"id"' >/dev/null; then
  echo "a server is already up on :$PORT - stopping it first (its isolation may not be the launcher's)"
  pkill -f "serve/[s]erver.py" 2>/dev/null; pkill -x strata-host 2>/dev/null
  for _ in 1 2 3 4 5 6 7 8 9 10; do
    curl -s -m 3 "http://127.0.0.1:$PORT/v1/models" | grep '"id"' >/dev/null || break
    sleep 2
  done
fi

# The server must be in the cpuset too: the exec below inherits this shell's cgroup membership.
cd "$D" || exit 1
echo "starting Qwen4-35B-A3B on Polaris - the first load takes about 2 minutes"
exec taskset -c "$MASK" "$D/.venv/bin/python" serve/server.py \
     --engine strata --config "$CFG" --port "$PORT" $PAR
