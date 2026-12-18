# REFERENCE — the measured numbers, the closed levers, and the release mechanics

This is the reference behind [`README.md`](README.md) and [`GUIDE.md`](GUIDE.md): every measured number,
every approach that was tried and closed, the tuning that shipped, and how this release is packaged and
verified. Nothing here is needed to *run* the project — but everything here was measured on the hardware,
so it is where the answers to "why is it like that?" live.

---

## The measured results on 2x RX 580 8 GB

| metric | value |
|---|---:|
| sustained decode | **30.6 tok/s** |
| headline decode | **33.8 tok/s** |
| **cold** prompt (nothing cached) | **184 tok/s @2.2k, 277 @9.8k, 366 @20.3k tokens** |
| per-request decode, 46 real requests | **p50 32.9 · p90 41.8 · max 45.5 tok/s** (17% of requests ≥ 40) |
| draft acceptance | **73%** shipped (62% before the `spec-min-p` fix) |
| correctness | **4/4 exact** (greedy; 56/56 across every config and kernel change) |
| the whole-project ladder | 21.0 → 30.6 sustained (+46%), 21.0 → 33.8 headline (+61%) |
| **second endpoint: Q3_K_XXS** (3.00 bpw) | **sustained 34.3 / 33.1 vs 29.5** for IQ3_S in a bracketed `XXS → IQ3_S → XXS` (**+14.2%**), interactive median +19.9%, cold prompt −2.6%, 4/4 exact — residency 10067/10240 experts (98.3%) vs 8376 (81.8%). Quality vs IQ3_S **not established** |
| **one card** (either RX 580, engine 0.1.84) | **`q4_check` 4/4 + the 14-case battery 14/14 on EACH card**, ready in 32 s, **0 warnings**, vision + SSE + a 10.5k needle all pass, the other card idle — **sustained 31.2 (card 0) / 31.1 (card 1)** against the pair's 32.2 (−3%), cold prefill **222.3 / 220.4 tok/s @20.3k** and **213.1 @91.9k** (~half the pair's), expert cache 2881/10240 (28%) at an **85.9% hit rate**. **Requires `--lookup-max-t 8`** (see *One card* below) |
| **engine 0.1.84 (Strata 0.2.34 re-base)** | **sustained 32.2 tok/s, headline 35.8, acceptance 78%** (5 rounds, Q3_K_XXS, the shipped launcher), `q4_check` **4/4 exact**, the battery **14/14**, **0 warnings** in the startup log — i.e. the re-base costs nothing measurable against 0.1.79's 32.5 |
| the audit | `tools/audit_all.sh` — **39 gates, 0 failures** on this box, including *running* the release's own step scripts (00, 02, 05, 08) and the `bin/` drift check |

⚠️ **There are two throughput regimes and one number hides both.** Which one a request lands in is decided
by **draft acceptance** (r = +0.80 against tok/s): near-deterministic output runs at 89–92% acceptance and
**45 tok/s**, ordinary chat at 66–75% and **~28**. It is not stalls (expert cache 99.8% hit, KV streaming
99.8%), not context length (r = −0.18), not prompt reuse (r = −0.26). `tools/bench_interactive.py` prints
the distribution instead of one mean — read it before concluding the box is slow.

⚠️ **Absolute tok/s is only comparable within a session.** The same verified build re-measured hours later
at 29.1 / 31.5 with no regression (clocks, IRQs, cpuset, temps 49/61 °C, CPU 99.4% idle, disk 71 MiB/107 s,
hit rates 99.9%, fresh restart — all checked). **Quote interleaved A/B deltas, never single absolutes.**

⚠️ **Do not quote a "prompt ~40 tok/s" number for this box.** That figure came from a benchmark case that
resends the same text, so from round 2 on it times the engine reading **four** tokens out of a prefix
cache (`2228 reused + 4 read in 106 ms`). `tools/bench_prompt.py` sends distinct prompts and reports only
`0 reused` lines; on that metric prefill is 184-366 tok/s and reproduces to ±0.1%.

## The final tuned configuration (what 07 lands on)

```
config KEY  "layer_split": "21"          <- NOT auto: see the note below
config KEY  "qwen4_mtp_spec": 3
args        --kv-resident 8192 --pipeline-windows 2 --pool-cores 1-7,12-19 --aux-cpus 8-11,20-23
            --host-core sibling --pool-workers 15 --prefill 4096 --vram-reserve-mib 512
            --kv int8 --max-context 262144 --expert-cache auto
env         STRATA_SPEC_COST=1, STRATA_GFX906_ATTN_QUERY_SWIZZLE=1
source      GGUF_SPEC_MIN_P = "0.7" in terminal/strata_control/qwen4_family.py
launcher    strata.sh: the cpuset 0-23 + the GPU power level high + the IRQ affinity
```

Three of those are worth the explanation, because each was found by measurement and each is a trap:

* **`layer_split: "21"`, not `auto`.** With `--pipeline-windows 2` the two cards run *different* verify
  windows at once, so throughput is bounded by the **slower stage**, not by their sum. `auto` balances
  the *model*, not the *machine*: it left stage 0 at 30.2 ms/window against stage 1's 25.0 - about 8% of
  decode idle. Moving the boundary to layer 21 flattened them (27.8 / 26.4). Read it yourself with
  `STRATA_SPLIT_TIMING=1`; `tools/balance_split.py` finds it by measurement.
* **`STRATA_GFX906_ATTN_QUERY_SWIZZLE=1`.** The wave64 backend already compiles upstream's INT8 batched
  attention path, but a runtime check required the literal arch name `gfx906`, so gfx803 never reached it
  (patch 0007 widens it). Measured +1.4 sustained / +2.3 headline. `..._REDUCE12` adds nothing here.
* **`GGUF_SPEC_MIN_P` is a source constant, not an arg.** `serve/qwen4_kind.py` strips
  `--spec/--spec-min-p/--mtp/--batch-mtp` from the run config and re-appends its own, so writing
  `--spec-min-p 0.7` into `args` does nothing at all. Set the constant (patch 0006) or send
  `sampling.strata_tune: {"spec_min_p": 0.7}` per request. Its real effect here is +10 points of draft
  acceptance and -24% draft work; the throughput effect is only ~+0.35 tok/s.

`pool-workers 15` (not the calibrator's 8) - re-measured on the cold-prompt metric, workers 8 costs 0.3%
and is decode-neutral, so the old "8 halves the prompt" reason was the cache artifact; 15 stays because
the control arm measured highest.

## Which models this release runs

The release builds the **q4_lite** geometry (Qwen4-35B-A3B), which is what the measured numbers above
are. The same 14-patch series and wave64 recipe with `-DSTRATA_GEOMETRY=flash_next` (the default) build
the **Flash-Next** engine — the project measured Qwen3.8-Flash-Next IQ3_S at **3.1 tok/s** (83 GB,
SSD-bound). It is a **separate binary**: the engine refuses a GGUF of another geometry.

The other Strata families are **separate engine programs**, not this patch: Inkling-2-Mini has the PR's
own gfx803 HIP backend (`strata-inkling`, PR-measured 7.10 tok/s on an RX 570); Hy4-Flash is
source-buildable by setup but untested on wave64 and starts at 61.8 GB; Ling-3.2-Air has **no gfx803 HIP
target**; Qwen3.6/Ornith (`strata-q36`) are **preview** — the engine does not run them yet. Full matrix and
the per-model checklist: `strata-kernel-knowledge/MODEL-SUPPORT.md`.

## The head Q8_0 conversion (opt-in, and **not usable on gfx803 yet**)

The output head ships as Q6_K. `STRATA_HEAD_Q8_0=1` converts it to Q8_0 at load: the dequant drops from
~5 ops/weight to ~1 and the head GEMV runs 2.1x faster (2.12 vs 3.06 ms/row). The conversion itself is
sound — bit-faithful against the engine's own Q6_K bit walk, and it verifies on both devices.

**It faults on gfx803, and the earlier explanation of the fault was wrong.** Two sessions of notes blamed
"the Q8_0 multi kernel at the odd NCOLS=5, reproduced standalone". That has been falsified, and the
correction matters because it sends the search somewhere different:

| test | result | what it rules out |
|---|---|---|
| `artifacts/repro_ncols.cu` at the real head shape, ncols 1–8 | **clean** (launch error *and* post-sync error checked, every output column checksummed) | the "NCOLS≥5 over-read" theory |
| the same repro on bytes **dumped from the engine** | clean | a data/conversion bug |
| capture disabled, T=3 | **still faults**, and *before* any capture | the graph-capture theory |
| `STRATA_HEAD_SKIP=1` (skip the head GEMV entirely) | **still faults** | **the head GEMV is not the faulting kernel** |
| `STRATA_MMVQ_WAVE=0` (CUDA-layout dense kernel) | still faults | the wave64 dense MMVQ kernel |
| `STRATA_HEAD_WIDE2=1` | still faults | the wide-2 head path |
| `STRATA_HEAD_HOST=1` (head on the host) | **starts clean** | — it needs the *device* head path |

The fault address sits 0.5–2.7 MiB **below** the head buffer, but note the allocation
(`engine/src/core/native_head.cpp:315-317`): `cudaMalloc(q8_bytes + 2 MiB)` and then the pointer is
**aligned up to 2 MiB**, so 0–2 MiB of padding lies below it — "below the pointer" straddles inside and
outside the allocation, which is why the offset was so misleading.

**And it is not worth the VRAM even if fixed**: the conversion costs 515 MiB, which drops CUDA1's expert
cache from 3602 to 3150 slots and **resident experts from 8376 to 7924 (−5.4%)** — against a ~3% gross head
gain. Left dormant on those numbers. `tools/map_fault.py` (now actually shipped in `tools/`) maps a fault
address onto the traced allocations; `STRATA_HEAD_Q8_DUMP=<file>` writes the converted bytes for the repro.

## Measurement discipline (this is the part that was wrong most often)

Every shipped change here is an **interleaved A/B with control arms first and last**. Noise floors, measured
on *identical* configs so they are honest:

| meter | rounds | noise floor |
|---|---|---|
| `bench.py` (decode) | 3 | ±0.7 tok/s |
| `bench.py` (decode) | 5 | ±0.4–0.7 |
| `bench.py` (prompt) | any | **±12%** — do not decide on it |
| `bench_interactive.py` | 3 | **±1.5 tok/s** |

Two rules that came out of being wrong:

* **Never ship from a screen.** A 2-round screen once produced "+1.7 / +1.6 / +0.7" for three arms that all
  came out **negative** under bracketed confirmation. `STRATA_DRAFT_COSTS_LEARN` looked **+0.6** in a
  5-round screen with the arm between the controls, and measured **−0.45** under 2-rotation confirmation.
* **A control is only a control if the config really went back.** `serve/server.py` **rewrites the run
  config on start**, so an experiment's env can survive its own cleanup — and then every later "restore from
  my saved copy" restores the contaminated copy, because the copies were made from it. That cost eight
  restarts and one confidently-stated wrong conclusion here.

```sh
python3 tools/config_snapshot.py save       # pin the config when you ship a change
python3 tools/config_snapshot.py verify     # before believing any measurement
python3 tools/config_snapshot.py restore    # after an experiment
grep -a "VRAM free with everything loaded" <engine log>   # the server REALLY came up
```

**Answering `/v1/models` is not proof of a started server** — that line prints long before the decode
windows exist, so a startup fault looks like a live-but-slow box. Gate on the log line above
(`audit_all.sh` does). And when a result is surprising, **diff the whole startup log against a known-good
one** before running anything else — that one command is what found the contamination.

## What is already measured closed (don't spend a day on these)

| lever | verdict |
|---|---|
| `STRATA_HEAD_Q8_0` | faults on gfx803; costs −5.4% resident experts anyway — dormant |
| gfx803 **rocBLAS tuning table** | **unreachable by design**: `CMakeLists.txt:106` makes `STRATA_ENABLE_HIP` and `STRATA_HIP_GFX906` mutually exclusive (`FATAL_ERROR`); 0 rocBLAS symbols in our binary |
| **expert-parallel** across the cards | `hipDeviceCanAccessPeer = 0` **both ways** (no P2P on this board), and decode is latency-bound not bandwidth-bound → single-digit %, for an engine redesign |
| draft **policy**: depth K=2…5, floor, `--lookup-max-t`, `--suffix-draft`, `STRATA_DRAFT_COSTS_LEARN` | all measured flat — **ms/token is 36.4 / 37.8 / 37.7 at K = 2 / 3 / 5**. The ceiling is drafter *accuracy*, not policy |
| `--pipeline-windows` wider, `--pool-workers 8` | no gain (the old "workers 8 halves the prompt" was the cache artifact) |
| `STRATA_HC_Q8`, `STRATA_HC_SPLIT=0`, `STRATA_ATTN_LANECELL`, `STRATA_COPY_HIP_PRIO`, `STRATA_GU_NT512`, `STRATA_QFUSE_HC`, `STRATA_L2_PF`, `STRATA_VERIFY_QDEDUP` | neutral or a loss (`ATTN_LANECELL` −4.5) |
| **HGL** (`STRATA_VERIFY_ASYNC_LAUNCH`) on the wave64 backend | compiles and runs correctly, **no gain** (−0.7) |
| `STRATA_ROUTE_TAIL_SKIP=7` | **−2.0** (99.7% residency leaves nothing to skip) |
| `--gpu 1,0` (which card is stage 0) | a wash — and it cannot escape the desktop, because **both** render nodes are shared |
| the whole expert kernel family (`STRATA_EXP_MODE` 0/2/5/7/8) | default 7 is best; mode 8 looked +1.6 and did not replicate |

And a census correction that changed this project's direction: **`gu_pair_kernel`, `down_pair_kernel` and
`down_quad_kernel` appear ZERO times in the captured decode graph.** The live MoE decode path is
`native_gu_lds_kernel<18|21|22,1,true>` / `native_down_lds_kernel<21,256,…>`. The census (`artifacts/
window-graph-census.txt`, 988 nodes) also prices the window: 18.8% plumbing, 17.0% the hyper-connection
chain, 14.9% activation quantize, 13.3% dense MMVQ, 7.7% expert GEMVs.

## Reaching the endpoint from another machine

The server binds **`127.0.0.1:8080` only**, so a LAN URL for this box does not answer from elsewhere. The
port-forward route survives a DHCP change too, because it goes through the ssh alias:

```sh
ssh -N -L 18080:127.0.0.1:8080 <the-box> &   # then baseUrl http://127.0.0.1:18080/v1
```

Use a local port that is free — and note **both boxes in this project are named `pop-os`** (the workstation
and the GPU box), so `hostname` does not tell you which one you are on; check for
`$HOME/inferencepolaris`. Binding the server beyond loopback also needs `allowed_hosts` /
`$STRATA_ALLOWED_HOSTS` (it has DNS-rebinding protection).

## Running a second endpoint (a different quant of the same model)

`strata.sh` takes `CFG=`, so any run config gets the same cpuset, clock floor and IRQ pin — which is what
makes a cross-model A/B honest:

```sh
CFG=strata-qwen4-35b-a3b-gsq-rco-q3_k_xxs.json SUDO_PASS=… ./strata.sh      # the 3.00 bpw build
STRATA_CONFIG=strata-qwen4-35b-a3b-gsq-rco-q3_k_xxs.json python3 tools/bench.py --rounds 5
```

Measured on 2× RX 580 (bracketed `XXS → IQ3_S → XXS`, identical tuning): **sustained 34.3 / 33.1 vs the
shipped model's 29.5 (+14%)**, interactive median +20%, **cold prompt −2.6%**, 4/4 exact. The reason is
residency, not speed: **10067 of 10240 experts fit in VRAM (98.3%) against 8376 (81.8%)**, so the expert cache
hits 99.9% instead of 99.1% and stops waiting on PCIe. Quality against IQ3_S is **not** established, and
`max-context` is 131072 there vs 262144. Only one endpoint runs at a time.

**XXS tuning differs in two places** (measured 2026-12-18; see `strata-kernel-knowledge/ENGINE-HEALTH.md`):
`--pool-workers 11` (decode-neutral — 32.5/32.3/32.8 over a 15/11/15 bracket — and **+10.2% cold prompt**,
365.7 vs 331.6 tok/s; 15 stays on IQ3_S), and `--yarn-orig-ctx 1048576` (the file declares 1M, so the 512k
context warning is a false positive; inert under `type=none`). With both, the XXS startup logs **0 warnings
and 0 errors**.

Adding a quant of the same architecture is mostly catalog work: `tools/qwen4_split_gguf.py`,
`tools/qwen4_mtp_rt.py` and `tools/strata_pack.py` are catalog-free, and the engine answers the only question
that can stop you up front — `strata --expert-support <gu>,<down>,<n_embd>,<n_ff>` for each expert type pair
the file uses. Three things to watch: a new GGUF variant needs **three** coordinated edits
(`qwen4_family.GGUF_BUILDS`, its `GGUF_QUANTS` row, and `qwen4_fit.GGUF_QUANT_NAMES`, which a test pins equal
to the first); `setup.py --mtp off` leaves `"mtp": false` in the run config, which then **silently strips
`--mtp` and `--spec-min-p`** from every start; and the second shard of these GGUFs is one **shared** n-gram
table (`ngram/Qwen4-35B-A3B-ngram-Q8_0.gguf`, `n_tensors=1`, `per_layer_token_embd.weight`), not a per-quant
download — 911 + 1 = 912 tensors is the check that it is the right one.



Every tool honours `STRATA_WORK` (default `$HOME/inferencepolaris`) — if a tool looks for the wrong
tree, that variable is the first thing to check.

| symptom | cause | fix |
|---|---|---|
| every HIP compile dies on "cmath file not found" | ROCm's clang picked gcc-14 whose libstdc++-14-dev is missing | 01's clang .cfg pin (`--gcc-install-dir`) |
| configure: "unsupported GCC version" | CMake 4 | CMake 3.x |
| link: undefined gdn_deferred_flush etc. | the wave64 backend at 0.1.79 | the release's patch series fixes it |
| the engine starts then "runs wave64; need wave32" | the default wave32 HIP path | the wave64 build (04's STRATA_HIP_GFX906=ON) |
| setup: "no q4_lite engine for gfx803" | expected | STRATA_ALLOW_NO_ENGINE=1 + 06's config fix |
| a random page fault at startup | a kernel over-read past a page-aligned buffer | the head's q8 pad + the native_mmvq_weight_bytes tail pad (both in the patches) |
| the decode fine but the prompt halved | usually an artifact: the bench case is served from the prefix cache | measure with `tools/bench_prompt.py` (cold, distinct prompts) |
| a tuning flag has no effect, twice | server.py rewrote it, or a config KEY owns it | `tools/check_cmdline.py` - compare /proc/<engine>/cmdline with the config |
| the two cards under-used, decode capped | `layer_split: auto` left the stages unbalanced | `tools/balance_split.py`, or read `STRATA_SPLIT_TIMING=1` and set the key |
| `STRATA_VERIFY_NODES` prints "1066 x type0" | the name listing is gated on `STRATA_USE_HIP` | patch 0007 widens it for the wave64 backend |
| a thread lands on an SMT sibling | started by hand / by `ab.py`: a taskset can be widened out of | start with `strata.sh` (a cpuset clamps); `tools/check_affinity.py --all` proves it |
| **one card** hangs at startup after `captured the 12-token window` | a single stage holds all 40 layers; the 12-token window **captures** (65.6 ms on 0.1.84) and `capture_commit()` then never returns (GPU 100%, "still starting", `/v1/models` silent) | add `"--lookup-max-t", "8"` to the config's `args` (keep the default batched commit); also add `"--yarn-orig-ctx", "1048576"` and `--pool-workers 11` for a warning-free single-card start |
| one card with `STRATA_COMMIT_BATCH=0` starts, then errors `windows past 8 tokens ... need the batched GDN commit` | the per-layer commit cannot cover the 12-token window | the same cap: `--lookup-max-t 8`; do not ship the per-layer commit |
| the server up but idle after a run | the engine died on a GPU page fault | the log: strata-qwen4-35b-a3b-gsq-rco-iq3_s.log next to the server |
| isolation/clocks "applied" but the box is slow | started from a script: the root-only writes and the cpuset silently failed | `SUDO_PASS=… ./strata.sh`, then `tools/check_affinity.py --all` |
| a control arm behaves like an experiment | `server.py` rewrote the config and kept the experiment's env | `tools/config_snapshot.py verify` / `restore`; pin before measuring |
| the server answers but never serves | `/v1/models` answers long before the decode windows exist | gate on the log line `VRAM free with everything loaded` |
| a start "succeeded" but nothing changed | a launcher start behind a running server died on the port | `strata.sh` now stops the port first; `./strata.sh stop` then start |
| the UI shows 45 tok/s, the bench shows 28 | two regimes: draft acceptance, not a regression | `tools/bench_interactive.py` (median/p90/max + acceptance) |
| a LAN URL for the box times out | the server binds `127.0.0.1` only | tunnel: `ssh -N -L 18080:127.0.0.1:8080 <the-box>` |
| the box moved and ssh refuses the host key | DHCP reassigned the address | compare the key fingerprint to the stored one **before** trusting it, then pin it |
| an optimization helps in a screen and not in confirmation | it was noise | bracket with controls, ≥3 rounds (±0.7), ≥5 for anything small |

## The layout after the install

```
$HOME/inferencepolaris/
├── strata-pr8648/              the repo (gfx803-latest, the patches applied)
│   ├── terminal/               the server + the venv + the run config + build-q4lite/strata
│   └── engine/                 the source
├── Strata-data/                the pack (the experts + the trunk view + the profile + the MTP runtime)
├── models/ISTA-DASLab/...      the GGUFs (39.3 GB)
└── gfx803-wave64-shim/         the ROCm 5.7 compat shim
/opt/rocm-5.7.0/                ROCm 5.7 (the deb extraction)
```

## The files in this release

```
00_check_system.sh     the system/GPU/RAM/disk/ROCm checks
01_install_rocm57.sh   ROCm 5.7 by deb extraction + the clang .cfg pin + the ldd sweep
02_preflight.sh        the toolchain + the gfx803 probe + rocminfo
03_get_strata.sh       clone upstream at the pinned release + the patch series + the shim
04_build_engine.sh     the q4_lite wave64 engine (the cmake + ninja recipe)
05_verify_build.sh     the build verification
06_setup_model.sh      the model download + setup + the MTP runtime + the config fix
strata.sh              the launcher (start/shared/stop/status)
07_calibrate_and_verify.sh  the tuner + the cold bench + the split balance + the /proc checks
08_verify_one_card.sh  the one-GPU configuration: derive, start, q4_check, restore (--dry-run for the audit)
patches/               the 15 gfx803 commits as git-am patches + the ROCm 5.7 shim
bin/                   the verified prebuilt engine: strata, strata-vision, BUILD.json, SHA256SUMS, ldd.txt,
                       verify_bin.sh (+ README) - `04 --use-prebuilt` installs it, the audit proves it is current
README.md              the front door: pitch, requirements, quick start, by-hand build, how to check it works
GUIDE.md               the step-by-step path from a bare box to a served endpoint
REFERENCE.md           this file: every measured number, every closed lever, the release mechanics
AGENTS.md              the invariants an AI agent should read before touching anything
LICENSE  NOTICE        MIT (upstream's and this port's) and what is whose: the upstream commit, what the
                       patches are, that bin/ is a build of that MIT source, and how to get that source
skills/                the agent skills, ready to drop into a harness: strata-polaris (build/run/verify on
                       gfx803) and strata-release (cut/verify/deploy a release)
tools/
  ab.py                restart the server with an env/arg change and bench it (the A/B workhorse)
  bench.py             the fixed 4-case decode bench (SUSTAINED decides)
  bench_prompt.py      COLD prompt throughput (distinct prompts, only `0 reused` lines)
  q4_check.py          the greedy correctness pass
  run_calibrate.py     the engine's own tuner, on OUR config (must run under the terminal venv)
  apply_engine_config.py  re-points exe/lib_dirs/gpu/layer_split after any setup run
  balance_split.py     finds the two-card boundary by measuring the per-stage wait
  check_cmdline.py     does the RUNNING engine match the config? (server.py rewrites some flags)
  check_affinity.py    is the cpuset isolation still holding? (read from /proc, per thread)
  config_snapshot.py   pin / verify / restore the run config (kills the contaminated-control failure mode)
  bench_interactive.py the short-prompt regime: per-request tok/s from the ENGINE log, as a distribution
  ab_interactive.sh    the same control-bracketed A/B discipline on that profile
  map_fault.py         map a GPU fault address onto the engine's traced allocations
  audit_all.sh         the whole-project gate: source, binary, release, server, correctness, memory
  verify_release_series.sh  does patches/ still reproduce the verified tree? (tree hash, not trust)
  check_release.sh     verify the RELEASE alone, in a plain checkout: manifest, binary, series-applies,
                       no operator data, docs+skills, the one-GPU recipe, the gfx803 compile probe
  make_1card_config.py derive or check a one-GPU run config (--lookup-max-t 8 + the warning-free flags)
```

## Release engineering (what packaging this release found, which the measurements did not)

Packaging release 2 meant re-running the release's own steps on the box — and **three of them were broken**,
each in a way that would have cost a fresh installer hours:

| step | symptom | cause |
|---|---|---|
| `00_check_system.sh` | `FAIL: amdgpu not loaded` on a box with **two working RX 580s** | it checked `lsmod`, but Pop!_OS ships amdgpu **built into the kernel** (=y), which has no `lsmod` entry. Now it checks that the driver is **bound to a PCI device**, and accepts either shape. |
| `02_preflight.sh` | `FAIL: CMake major ?` — **on every box, always** | `cmake --version \| head -1 \| grep -oE '^[0-9]+'` cannot match `cmake version 3.28.3`: the digits are not at the start of the line. The check had never once passed. |
| `05_verify_build.sh` | `FAIL: no gfx803 code object` while the audit said the opposite | **`set -o pipefail` + `grep -q`**: `grep -q` exits at the first match, the producer dies of SIGPIPE (141), and pipefail turns a passing check into a failing one. |

The third is a **class**, not a bug, and this project had now hit it twice — so it is a lint:

```
PASS  no pipefail + grep -q pipelines (the SIGPIPE trap) in any shipped script
```

16 sites were fixed across 7 scripts. Note the nastiest instance was `ldd "$l" | grep -q "not found"` —
where the SIGPIPE makes a **missing dependency pass silently**, the opposite of a false alarm.

Two more gates came out of the same pass:

* **`manifest.sha256` + `make_manifest.sh check <dir>`** — the project keeps four copies of the same
  scripts (repo, `release-polaris/`, flat `$WORK/`, `project/`) and they drifted silently three times:
  a stale README, a tool never deployed, and an audit whose new gate never reached the copy being run.
* **The audit now *runs* the release's cheap steps** (`00`, `02`, `05`) and fails if they fail. That is the
  gate that would have caught all three bugs above without anyone thinking to re-run them by hand.

Release 5 added the fourth instance of the same lesson, and it is the sharpest one:

| step | symptom | cause |
|---|---|---|
| `02_preflight.sh` | `PREFLIGHT FAILED` **after the re-base**, with 20 errors in `ink_hip_codecs.hip.h` | step 4 still compiled **PR #8648's Inkling backend** — an engine this release neither builds (`-DSTRATA_BUILD_INKLING2=OFF`) nor patches. Upstream's copy uses `__shared__ alignas(16)`, the attribute order ROCm 5.7's clang rejects: exactly the fix the PR used to carry. The step had been validating an unrelated component since release 4, and nobody ran it because the audit only executed `00` and `05`. |

Step 4 now compiles a device TU with the idioms **this** release builds — `alignas(16) __shared__`,
`__shfl_xor(v, 16, 64)`, `static_assert(__AMDGCN_WAVEFRONT_SIZE == 64)` — and step 4b asserts the tree
actually carries the `STRATA_HIP_GFX906` backend. **02 joined `00`/`05` as an executed gate** (32 gates then; **35** once the `bin/` checks landed).
The generic rule, now learned four times: *a release step that is not executed by the gate is a step that
is already broken, and you will find out on someone else's fresh box.*

And `deploy_release.sh` — one command that pushes everything, refreshes the flat copies, verifies both
copies against the manifest, runs the audit, and **refuses to say "verified" unless the gate count says
zero failures** (it previously printed "deployed and verified" next to "4 failed", because `audit_all.sh`
ends in an `echo` and its exit code is meaningless).

## The provenance

The patch series was generated from the project's `gfx803-0234` branch, where every commit is
verified on 2x RX 580 (Release 4: rebased onto Strata 0.2.34 = `eb6613fa6`): `25d53e3e0` (the wave64 port: 33+/10− across 6 files), `d1d0866b2` (the
static-analysis fixes), `1bce5f170` (`down_quad_kernel`, +60% on the MoE down projection **in isolation — note that the window
census later showed `down_quad`/`gu_pair` appear ZERO times in the captured decode graph on this geometry;
the live MoE decode path is `native_gu_lds_kernel` / `native_down_lds_kernel`, so that +60% is not
contributing to decode here**),
`66d348274` (the head -> Q8_0 conversion + the single-pass head scratch fix), `4f411db76` (the
allocation traces + the dump), `88fa4f526` (the warp indexing fix + the 2 MB-aligned head buffer),
`bc1f6ccce` (`GGUF_SPEC_MIN_P` settable), `04d80e04c` (the two gate widenings), `a1bcdfa6e`
(the Q3_K_XXS catalog entry), `1dddc84d1` (the served-geometry kernel bench), `e38fca5b4` (`run_tree`
takes a layer split), `8646d850e` (`STRATA_MTREE`) and `6f7944aeb` (the DFlash2 head check). Two commits exist only in
Release 4: `bcdec8d3e` (the port re-resolved against 0.2.34's run-grouped K/V + indexer append and its
`TreePlan16`) and `c1d60ca4d` (the gfx8 `v_fma_mix` guard and the hipBLASLt / include-order fixes
0.2.31–0.2.34 need). `c93422a55` (the device-side top-2 producer) was **not carried**: upstream
restructured the whole MTP capture path (`record_step_body`) and added its own device-side top-4
producer, so the instrument would have had to be re-implemented on a hot path; its finding (the draft
fork loses by 2–3×) stands and is recorded in RESULTS 35. The base is **`eb6613fa6`** = Strata
**0.2.34**, engine **0.1.84**, tip **`c1d60ca4d`**.

Reproduce the verified tree exactly: `git clone https://github.com/Niko1221/Strata`, `git checkout
eb6613fa6`, then `git am -3 patches/0*.patch` — `verify_release_series.sh` proves the result's tree hash is
`IDENTICAL` to the verified tip — and that was checked twice: on the box (git worktree over the shared
object store) and **independently**, from a fresh `git clone --depth 1 --branch v0.2.34` on another machine
(`9e8f788420fed4086efb9e670ce72ed4a79f073d` both times).

**No git bundle at Release 4.** Releases 2–3 shipped `strata-polaris.bundle`; the box's checkout is a
`blob:none` *partial* clone (it was cloned with `--filter=blob:none`), and `git bundle create` there exits 0
while writing commits and trees **without the blobs** — 40 KB instead of 139 MB. A bundle that cannot
restore a worktree is worse than none, so it is not shipped: the upstream commit plus the patch series is
the reproducible artifact, and the tree-hash check is what certifies it.
**Check it**: `scripts/verify_release_series.sh` builds a worktree from the base, applies the series, and
compares the resulting TREE HASH with the verified tip - it must print `IDENTICAL`. (It caught a real
drift: the release was silently missing `88fa4f526`, so a fresh install would have shipped an engine
without the head-conversion warp indexing fix.)
