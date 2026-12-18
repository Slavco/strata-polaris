# Release history

## Release 5 — 2026-12-18

**The one-GPU release, and the first release that ships a working binary.** Each RX 580 alone is a verified
configuration; the release carries the tooling that makes it correct by construction (`bin/` with the
verified engine, `make_1card_config.py`, `08_verify_one_card.sh`). Engine unchanged from release 4 — tip
**`c1d60ca4d`**, **15 commits** on **`eb6613fa6`** (Strata 0.2.34, engine **0.1.84**), 15-patch series
verified **`IDENTICAL`**, **61 manifest files**, `deploy_release.sh` verified both copies, `audit_all.sh`
**39 gates, 0 failures**.

### Added

* **`bin/` — the verified prebuilt engine**, the Linux analogue of the engine package Strata's own setup
  downloads: `strata` (wave64 gfx803, geometry `q4_lite`, the exact binary every number here was measured
  on), `strata-vision`, `BUILD.json` in setup's schema, `SHA256SUMS`, `ldd.txt`, `verify_bin.sh` and a
  README. `04_build_engine.sh --use-prebuilt` runs `verify_bin.sh` first (hashes, version, gfx803 code
  inside, dependency closure) and installs by **rename** with a **sha check** — a plain `cp` onto a running
  engine fails with *Text file busy*, and the first version of the step printed "installed" anyway; that is
  fixed and is exactly the class of lie this project keeps finding. The audit has **three** gates for it:
  `verify_bin.sh` passes, `bin/strata` is **byte-identical to the tree's build**, and the vision helper ships
  beside the engine. Requirements are documented and checked: ROCm 5.7 at `/opt/rocm-5.7.0` +
  `LD_LIBRARY_PATH` (the engine has no RPATH), **glibc ≥ 2.38** / `GLIBCXX_3.4.32`, a gfx803 card, and the
  `q4_lite` model.
* **`GUIDE.md`** — the ordered path from a bare box to a served endpoint (prebuilt ~30 min / source 30–45 min,
  one GPU or two, day-to-day, a symptom→fix table, and how to verify a release). Identical at the project root,
  and the audit compares the two.
* **`skills/`** — the agent skills **inside the release**: `strata-polaris` (build/run/verify on gfx803) and
  `strata-release` (cut/verify/deploy), byte-identical to the project's `.pi/skills/*` and **sanitised**: no
  address, host alias, key name, home paths or provider names — `$WORK` / `$PROJECT` / `$STRATA_HOST` /
  `$MODELBOX` and a pointer to the address book instead.
* **Release hygiene** (session 18): a sudo password that had been written into 12 files and five session
  transcripts is gone everywhere (the scripts take `SUDO_PASS` from the environment); every `/home/<user>` path
  left the shipped tree (`$HOME`/`$STRATA_WORK`, and `strata.sh` reads the model folder from the config); the
  15 commits were **re-authored** to `Strata gfx803 <gfx803@localhost>` and the series no longer carries this
  box's run-config snapshots (tree `d60bba34…` → **`9e8f7884…`** by exactly those two deletions, tip
  **`c1d60ca4d`**). `make_manifest.sh` now scans depth 3 — it had silently never hashed `skills/<name>/SKILL.md`.
* **One-GPU coverage, measured on both cards** (`memory/RESULTS.md` 44). Each card run **alone** through
  the launcher: ready in **32 s**, **0 warnings**, `q4_check` **4/4**, the independent 14-case battery
  **14/14** (vision shapes + 4-digit OCR, SSE reassembly, a 10,517-token needle at 227/226 tok/s prefill,
  long-form, two concurrent requests), the other card idle. Throughput:
  **sustained 31.2 (card 0) / 31.1 (card 1)** against the pair's 32.2 (−3%, inside the ±0.7 floor);
  cold prefill **222.3 / 220.4 tok/s @20.3k** and **213.1 @91.9k** (~half the pair's, as expected);
  expert cache 2881/2871 of 10240 (28%) at an **85.9% hit rate**, 0.6% of routed experts over PCIe.
* **`tools/make_1card_config.py`** — derives a one-GPU config from a two-card one (or `--check`s a
  hand-made one). It sets `gpu: [N]`, `--lookup-max-t 8`, `--yarn-orig-ctx`, `--pool-workers 11`, drops
  `--pipeline-windows`, points `log` at the new file and prints every change. Verified by deriving from the
  shipped config: the result's `args` are **byte-identical** to the one-card config that was measured.
* **`08_verify_one_card.sh`** — the end-to-end proof: derive → `--check` → start through the launcher →
  `q4_check 4/4` → **restore the two-card endpoint**. `--dry-run` (derive + check only) is now an audit
  gate, so the one-GPU recipe cannot rot. Run it for real with `GPU=1`, twice (both cards).
* **The one-GPU failure modes, encoded rather than noted**: the default 12-token window still hangs a
  single-stage start on 0.1.84 (**re-confirmed**: the window captures in 65.6 ms, then `capture_commit()`
  never returns — GPU 100%, "still starting", `/v1/models` silent after 8 minutes); and
  **`HIP_VISIBLE_DEVICES` is not the device knob** — the launcher derives it from the config's `gpu` key,
  so exporting it yourself is overwritten.

### Fixed

* **Three instruments read the wrong engine log.** `bench.py`, `bench_interactive.py` and `bench_prompt.py`
  derived the log from a config *file name*, so on a one-card endpoint (or any second endpoint) they read
  another endpoint's log and reported `nan` / `0 engine line(s)` / "the engine logged nothing" on a
  perfectly healthy server. They now resolve the **running** server's log: `pgrep serve/server.py` →
  `/proc/<pid>/cmdline --config` → `/proc/<pid>/cwd` → the config's own `log` key, with the static default
  only as a last resort. This is the third log-path assumption to cost measurements here; it is now in the
  tool, not in the invocation.
* **`02_preflight.sh` no longer compiles PR #8648's Inkling backend.** That engine is not built by this
  release (`-DSTRATA_BUILD_INKLING2=OFF`) and its gfx803 support was the PR's, which the tree no longer
  carries — so the step was validating an unrelated component, and on 0.2.34 it **failed**: upstream's copy
  uses `__shared__ alignas(16)`, the attribute order ROCm 5.7's clang rejects, which is precisely the fix
  the PR used to carry. Step 4 now compiles a device TU with the idioms this release *does* build
  (`alignas(16) __shared__`, a wave shuffle, `static_assert(__AMDGCN_WAVEFRONT_SIZE == 64)`), and step 4b
  checks the tree really has the `STRATA_HIP_GFX906` backend. 02 is now an **executed audit gate** too,
  which is how the breakage was found.
* **`deploy_release.sh` prunes the remote patch directory** before copying. `scp` never deletes, so when the
  series changed length at the re-base the count gate read "15 commits but **17** patches".
* **The one-card configs are warning-free**: they carried `--pool-workers 15` and no yarn flag, which logged
  the pool warning and the 512k warning three times each. They now carry `--pool-workers 11` and
  `--yarn-orig-ctx 1048576` like the two-card endpoint.

### Verified as a release, not just as a tree

* **A fresh build with the release's own step 04** (scratch dir via the new `BD=` override, exactly the
  flags `04_build_engine.sh` ships): configure OK, ninja OK, `strata 0.1.84`, **110** gfx803 code-object
  strings, 20 swizzle symbols, 7 DFlash2 symbols, families `qwen4exp` — the same capabilities as the shipped
  binary — and then **started against the real model and `q4_check` 4/4 exact**. So the documented recipe, run
  from scratch, produces an engine that serves.
* **`03_get_strata.sh` is idempotent**: re-run against the existing checkout it reports the branch, the 15
  commits and the tip without touching anything.
* **The three remote copies match the 46-file manifest**, the series reproduces the tree (`IDENTICAL`), and
  the audit (which now executes `00`, `02`, `05` and `08 --dry-run`) reports **32 passed, 0 failed**.

### Notes

* The engine, binary and patch series are **unchanged from release 4** — this release is about the one-GPU
  configuration, its tooling and its evidence. `git diff eb6613fa6..gfx803-0234` is still the whole card
  support (24 files, +645/−57).
* Still open (unchanged): the engine-side `capture_commit()` fix for a single 40-layer stage at T=12, so one
  card would not need `--lookup-max-t 8`; and everything in `memory/PROPOSALS.md`.

## Release 4 — 2026-12-18

**The upstream re-base: Strata 0.2.34 (the latest stable release), our work and nothing else.**

Engine tip **`c1d60ca4d`**, **15 commits** on the base **`eb6613fa6`** (tag `v0.2.34` = Strata 0.2.34,
engine **0.1.84**), **15-patch series verified `IDENTICAL` by tree hash**, manifest regenerated.
`deploy_release.sh` ships and proves every copy; `audit_all.sh` is 30 gates.

### What changed

* **The base moved from our own merge to upstream's release.** Releases ≤3 sat on
  `8c3d8e820` = functora's `gfx803` branch (`f464cd92`, PR #8648) merged onto upstream `main`
  `68d642db5` (= v0.2.30). That merge brought 109 files of the **Inkling** engine's gfx803 work —
  a shape engine this project has never run (the PR's `./setup.sh --backend hip` build compiles and
  then refuses to start on a wave64 card). Release 4 drops it: the tree is `eb6613fa6` + `patches/`,
  and `git diff eb6613fa6 gfx803-0234` **is** the project's work, nothing else.
* **All 13 carried commits re-applied**, with three real conflict resolutions, not mechanical ones:
  * `verify.cpp` — 0.2.34 launches the K/V/indexer appends in **run groups** (`kKvAppendMaxGroups`,
    `run_first`/`run_ntok`) where 0.2.30 did a window at a time. The wave64 build has neither grouped
    kernel, so the whole grouped block is compiled out (`#if !defined(STRATA_HIP_GFX906)`) and
    `appended_q8_groups` stays false so the unbatched path runs — the same code path 0.2.30 took.
  * `stage_inputs` — 0.2.34 has **two** plan types (`TreePlan` and the 16-wide `TreePlan16`), so the
    parent array the PLE rows read is selected by which slot is set. `as_tree()` now answers `true` for
    a tree16 plan (a `TreePlan16` has no chain form: `run_tree16` routes a linear prefix to `run()`
    before it ever sets the slot).
  * `iq_kernels.cu` — upstream rewrote `native_down_lds_kernel` (it grew `LNT`/`R97_SUB8`/`MAX_CNT`
    template parameters); the rebased `STRATA_DOWN_SUB8_16` measurement knob was dropped in favour of
    upstream's `R97_SUB8`, which defaults off exactly as the knob did.
* **`c93422a55` was not carried** (14 → 13 commits before the two new ones). It is the device-side
  top-2 producer used to price the draft fork. Upstream restructured the whole MTP capture path
  (`record_step_body`, and its own device-side **top-4** producer for the R9700 planner), so carrying
  it means re-implementing an instrument on a hot path for a question already answered: the fork loses
  2–3× (RESULTS 35). The finding stands; the instrument does not.
* **Two new commits are Release 4's own porting**:
  * **`bcdec8d3e`** — the resolutions above, plus the `stage_inputs` parent selection.
  * **`c1d60ca4d`** — three gaps 0.2.31–0.2.34 introduced for this build: `gemm_r9700.inc` was included
    **before** `<cuda_runtime.h>` so its CUDA names (`cudaGetDevice`, `cudaSuccess`, `cudaStream_t`,
    `<<<>>>`) did not exist in any HIP build (moved after the system includes); `Gemm::bf16_out()`
    called `try_hipblaslt_bf16_out()` under `__HIPCC__` while that function is compiled only under
    `STRATA_HIPBLASLT_AVAILABLE` (ROCm 5.7's hipblaslt is never looked for) — guarded with the same
    macro; and `v_fma_mixlo_f16` in the GDN norm store knew only `__gfx900__` as "no v_fma_mix", so the
    gfx8 family is now listed beside it (clang rejected the instruction at assembly time).

### Measured on the re-based engine (0.1.84, 2x RX 580, Q3_K_XXS, the shipped launcher)

| metric | 0.1.79 (release 3) | **0.1.84 (release 4)** |
|---|---:|---:|
| sustained decode (5 rounds, mean of medium+long) | 32.5 | **32.2** |
| headline (median of cases) | ~33 | **35.8** |
| draft acceptance | 73% | **78%** (232/296) |
| `q4_check` greedy | 4/4 | **4/4** |
| the 14-case battery | 14/14 | **14/14** (incl. 10.5k needle at 292.9 tok/s prefill, vision, SSE, concurrency) |
| startup warnings | 0 | **0** |
| VRAM free with everything loaded | 792 / 894 MiB | **792 / 894 MiB** |

The re-base is therefore **free**: same throughput band, same correctness, same VRAM profile, on the
current stable release.

### Notes for whoever upgrades from release 3

* The branch is **`gfx803-0234`** (was `gfx803-latest`, which still holds the verified 0.1.79 tree for
  rollback: `git checkout gfx803-latest` + `ninja strata`).
* `04_build_engine.sh` now passes `-DSTRATA_BUILD_INKLING2=OFF` as well. Upstream's Inkling sub-project
  is not part of this release and, with `STRATA_HIP_GFX906` forcing `STRATA_ENABLE_CUDA=ON`, its
  CMakeLists is the thing that calls `enable_language(CUDA)` on a box with no nvcc.
* The ROCm 5.7 shim still carries `cudaDevAttrIntegrated` and `cudaMemset2DAsync`; `vram_guard_driver.hpp`
  needed no change (HIP 5.7 does have `hipDeviceProp_t::luid`, whatever ROCm 5.0 lacked).

## Release 3 — 2026-12-18

Engine tip **`6f7944aeb`**, **14 commits** on the base `8c3d8e820` (functora `gfx803` `f464cd92` merged
onto upstream `main` `68d642db5`), **14-patch series verified `IDENTICAL` by tree hash**, **43 files** in
the manifest. The release path is unchanged; this release carries six more engine commits and the
evidence that came with them.

### Added since release 2 — six engine commits

* **`a1bcdfa6e` — the Q3_K_XXS catalog entry.** A second endpoint for the same geometry: 3.00 bpw,
  **+14.2% decode** in a bracketed `XXS → IQ3_S → XXS` (sustained 34.3 / 33.1 vs 29.5), interactive
  median +19.9%, cold prompt −2.6%, 4/4 exact. The mechanism is **residency**, not kernels: **10067 of
  10240 experts fit in VRAM (98.3%)** against 8376 (81.8%), so the cache hits 99.9% instead of 99.1%.
  Quality against IQ3_S is **not established**.
* **`1dddc84d1` — the served-geometry expert bench** (`expdec_bench_q4` + `scripts/kbench.sh`): the
  expert family is 37–45% of a decode window and `down` is the weak phase (~34 GB/s vs gate/up's 60).
  Its follow-ups (A2 repack, occupancy, GCN4 packed math) are all measured closed — see `PROPOSALS.md`.
* **`e38fca5b4` + `8646d850e` — `run_tree` takes a layer split; `STRATA_MTREE`** verifies a window
  through the tree path. The chain-shaped plan reproduces the linear window **bit-for-bit on 225 windows
  across 5 prompts** (`--window-hashes`), at −0.30% paired cost. Default off; it is the bit-exact-state
  regression harness, not a speed win.
* **`c93422a55` — the device-side top-2 producer.** The draft-fork question is **priced and closed**:
  when the MTP's first draft is wrong, its runner-up is the right token **39.4%** of the time, but a
  sibling row is worth 5.9 ms against a measured row cost of **9.1–16.7 ms**. Tier B closes on
  arithmetic, not effort.
* **`6f7944aeb` — the DFlash2 head check** compared an **allocation** size (`row_bytes * n_out + 4096`,
  our own gfx803 tail) with a row **stride**, so it could never pass. Fixed; DFlash2 now **runs** on
  gfx803 (CLI and serve, zero faults), but it is the **worse** drafter (1.38–1.41 tokens/round vs the
  MTP's 1.79–1.86, no accepted token in 69% of rounds vs 43%) **and it switches `--pipeline-windows 2`
  off**, so it stays off the shipped endpoint. The old "no DFlash2 on wave32" anchor belonged to the
  Inkling2 backend we do not build.
* **Vision and 512k on the XXS endpoint**: shapes/colours and OCR verified with real images; the
  524288 context is verified by needle probes at ~150k / ~300k / ~470k, all PASS.

### Verified in this release's session — the whole endpoint, both card counts

A battery independent of `q4_check` (arithmetic chains, unit conversion, letter counting, logic, strict
JSON extraction + arithmetic, generated code **executed and checked**, long-form generation, SSE
reassembly, vision, a long-context needle, two concurrent requests):

| | **two cards** | **card 0 alone** | **card 1 alone** |
|---|---:|---:|---:|
| `q4_check` | **4/4** | **4/4** | **4/4** |
| independent battery | **14/14** | **14/14** | **14/14** |
| long-form decode | 29.7 tok/s | 29.7 tok/s | 29.9 tok/s |
| cold prompt (needle) | **333 tok/s @20.6k** | **228 tok/s @10.5k** | **209 tok/s @5.4k** |
| expert-cache hit | 99.9% | 88–92% | 88–92% |
| resident experts | 10067/10240 | 2881/10240 | 2870/10240 |
| GPU use | both 100%, 7.9/7.5 GB | card0 only | card1 only |

The battery's raw SSE row is 13/14 because it searches for a marker inside token-split `delta`s;
reassembling the deltas (31 chunks, `STREAM-OK` present) passes on all three runs. Everything else is
checked against a value computed by the test, not against the model's opinion.

**One-card finding (new, and it needs a config line):** the default single-card start **hangs** after
`captured the 12-token window` — one stage holds all 40 layers, the GPU spins at 100%, and the process
never reaches the server. `--lookup-max-t 8` removes the 12-token suffix window and the default batched
commit is then fine. `STRATA_COMMIT_BATCH=0` is **not** a fix: it lets startup finish, but the commit
then refuses windows past 8 tokens. Both cards were run individually with the cap and pass 4/4 + 14/14.

### Addendum 2026-12-18 (session 13b) — the kernel knowledge base and the zero-warning endpoint

* **`strata-kernel-knowledge/`** added to the project: `KERNEL-FLOW.md` (the complete gfx803 flow and the
  CUDA-vs-gfx803 coverage matrix), `IMPROVEMENTS.md` (measured hints only, with the closed table), and
  `ENGINE-HEALTH.md` (the health checklist and the warning triage).
* **Zero startup warnings** on the XXS endpoint: `--yarn-orig-ctx 1048576` (the GGUF declares 1,048,576;
  the flag is inert under `type=none`, so it only corrects the warning's comparison) and `--pool-workers 11`
  (measured: decode-neutral 32.5/32.3/32.8 over a 15/11/15 bracket, **cold prompt +10.2%**, 331.6/365.7/331.9
  tok/s; IQ3_S keeps 15). The log now has 0 warnings / 0 errors / 0 GPU faults, `q4_check` 4/4, audit 30/30.
* **DPP record corrected**: `row_shl/shr/ror/mirror/bcast` assemble for gfx803; `row_bfly` and `row_share`
  do not (compiler-verified). No performance change follows.
* **`MODEL-SUPPORT.md`** added to the knowledge base: the release builds **q4_lite** (Qwen4-35B-A3B); the
  same series with `-DSTRATA_GEOMETRY=flash_next` builds Flash-Next (measured 3.1 tok/s); Inkling/Hy4/
  Ling/Qwen3.6 are separate engines (Inkling has the PR's gfx803 backend; Ling has no gfx803 target; q36
  is preview). The patch is an engine port, not a model whitelist.

### Numbers

| | release 2 | **release 3** |
|---|---:|---:|
| engine tip | `04d80e04c` | **`6f7944aeb`** |
| patch series | 8 | **14** (verified `IDENTICAL`) |
| manifest | 37 files | **43 files** |
| correctness | 56/56 | **4/4 + 14/14**, two cards and each card alone |
| the audit | 31 gates | **30 gates, 0 failures** on this box (the audit prints its own count) |
| fastest endpoint | IQ3_S 30.6 sustained | **XXS 34.3 sustained** (+14.2%, bracketed) |

⚠️ Still true from release 2: **absolute tok/s is only comparable within a session**; quote interleaved
A/B deltas, and remember the two regimes (draft acceptance decides ~28 vs ~45 tok/s).

## Release 2 — 2026-12-16

Tree unchanged from release 1 (`04d80e04c`, 8 patches, verified `IDENTICAL` against the tree hash) — this
release changes the **tooling, the launcher and the claims**, because a long measurement session falsified
three things release 1 asserted and found four failure modes that had no guard.

### Corrected — release 1 stated these and they are wrong

* **The head Q8_0 fault was mis-diagnosed.** Release 1 said "the Q8_0 multi kernel at the odd NCOLS=5,
  reproduced standalone". It is not: the standalone repro runs clean at **every** ncols 1–8 (and on bytes
  dumped from the engine), the fault reproduces **with graph capture disabled and before any capture**, and
  `STRATA_HEAD_SKIP=1` — which skips the head GEMV entirely — **still faults**. `HEAD_HOST=1` starts clean,
  so it needs the device head path but is not caused by the head multiply. Also now priced: the conversion
  costs 515 MiB, which drops resident experts **8376 → 7924 (−5.4%)** against a ~3% gross gain.
* **`down_quad_kernel`'s "+60% on the MoE down projection" does not apply to decode here.** The window
  census shows `down_quad`/`gu_pair` appear **zero times** in the captured decode graph; the live path is
  `native_gu_lds_kernel` / `native_down_lds_kernel`. The patch still ships (it is correct, and it is used
  by other paths) but the headline is qualified.
* **`tools/map_fault.py` did not exist in the release** — the README said it shipped in `tools/`. It does now.

### Added — new knowledge, as gates and tools rather than as prose

* **Two throughput regimes** documented, and `tools/bench_interactive.py` to measure them: per-request
  decode **p50 32.9 / p90 41.8 / max 45.5 tok/s** over 46 real requests, driven by draft acceptance
  (r = +0.80), not by stalls (expert cache 99.8% hit). Plus `tools/ab_interactive.sh`.
* **A "measured closed" table** — 11 levers with their numbers, so nobody re-spends a day on them
  (rocBLAS table unreachable by design; `hipDeviceCanAccessPeer = 0` so expert-parallel has no P2P;
  the whole drafting-policy space flat; HGL; `ROUTE_TAIL_SKIP`; `ATTN_LANECELL`; …).
* **`tools/config_snapshot.py`** — pin / verify / restore the run config. This exists because
  `server.py` rewrites the config on start, so an experiment's env survives its own cleanup and every later
  "restore from my copy" restores the contaminated copy. It cost eight restarts and one wrong conclusion.
* **The launcher now works from a script**: `SUDO_PASS`, every root write through `tee`, real `WARN:`s
  instead of unconditional success text, and a stop-before-start so a start behind a running server can no
  longer die on the port and leave the old un-isolated process serving. **Worth +0.7 sustained** — release 1's
  isolation and clock settings were silently no-op'ing on any scripted restart.
* **Readiness is now a real check**: `/v1/models` answers long before the engine can serve, so `07` and the
  audit gate on the log line `VRAM free with everything loaded` and on "no GPU memory fault in this log".
* **`manifest.sha256` + `make_manifest.sh check <dir>`** — the project keeps three copies of the release and
  they drifted twice, silently.
* **Endpoint access documented**: the server binds `127.0.0.1:8080` only, so a LAN URL never worked (at any
  address); the tunnel recipe, and the fact that **both boxes are named `pop-os`**.
* Noise floors recorded per meter: **±0.7 tok/s** (bench.py, 5 rounds), **±1.5** (interactive, 3 rounds),
  **±12%** (bench.py's prompt column — do not decide on it).

### Numbers

| | release 1 | **release 2** |
|---|---:|---:|
| sustained decode | 30.1 | **30.6** |
| headline decode | 33.5 | **33.8** |
| correctness | 48/48 | **56/56** |
| the ladder | 21.0 → 30.1 (+43%) | **21.0 → 30.6 (+46%)** |
| the audit | — | **31 gates, 0 failures** (incl. running the release's own steps) |
| the release proven | 3 copies, drifted twice silently | **`manifest.sha256` + `deploy_release.sh`, 37 files, both copies verified identical** |

⚠️ Release 2 also records that **absolute tok/s is only comparable within a session**: the identical build
re-measured hours later at 29.1 / 31.5 with every controllable cause ruled out. Quote interleaved A/B
deltas, not single absolutes.

### Fixed — three of these were found by actually running the release's own steps

* **`00_check_system.sh` reported "amdgpu not loaded" on a box with two working RX 580s** — it checked
  `lsmod`, but Pop!_OS ships amdgpu **built into the kernel**, which has no `lsmod` entry. Now checks that
  the driver is bound to a PCI device and accepts either shape.
* **`02_preflight.sh`'s CMake check had never passed on any box**: `grep -oE '^[0-9]+'` cannot match
  `cmake version 3.28.3` (the digits are not at line start), so `cm` was always empty → `FAIL: CMake major ?`.
* **`05_verify_build.sh` reported "no gfx803 code object" while the audit reported the opposite** —
  `set -o pipefail` + `grep -q`: grep exits at the first match, the producer dies of SIGPIPE (141), pipefail
  inverts the result. **16 sites fixed across 7 scripts**, and the worst was
  `ldd | grep -q "not found"`, where the trap makes a missing dependency **pass silently**.
  `audit_all.sh` now lints for the pattern (this project had hit it twice).
* `audit_all.sh` now **runs** `00_check_system.sh` and `05_verify_build.sh` and fails if they fail — the
  gate that would have caught all three without anyone re-running them by hand.
* `verify_release_series.sh` aborted on a relative patch-dir argument (it `cd`s into a worktree first) and
  reported "THE SERIES DOES NOT APPLY - the release is broken" when only the invocation was relative.
* `verify_release_series.sh` and `map_fault.py` now honour `STRATA_WORK` (the README promised all tools do).
* `07_calibrate_and_verify.sh`: `ELOG` was referenced but never set; `find_tool` did not look in
  `release-polaris/tools/`, i.e. where the deployed release actually puts its tools.
* `strata.sh`: `$_sudo` was used as a variable where a function was defined (an `unbound variable` abort on
  the cpuset path), and the GPU-power/IRQ writes were plain redirects that silently failed without root.

---

## Release 1 — 2026-12-16 (earlier the same day)

The first packaged release: seven numbered steps from a fresh Pop!_OS box to a serving Strata on 2× RX 580,
the 8-patch gfx803 series, the launcher with cpuset isolation, and the first tool set (`ab.py`, `bench.py`,
`bench_prompt.py`, `q4_check.py`, `run_calibrate.py`, `apply_engine_config.py`, `balance_split.py`,
`check_cmdline.py`, `check_affinity.py`). Established the cold-prompt metric (the "prompt ~40 tok/s" figure
was a prefix-cache artifact) and the balanced `layer_split: "21"`.
