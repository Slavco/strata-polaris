# strata-polaris

> **Strata on AMD Polaris — the port, the prebuilt engine, the measurements, and the receipts.**

**Strata on AMD Polaris GPUs — RX 570 / 580 / 590 (`gfx803`).**

[Strata](https://github.com/Niko1221/Strata) is a 2026 MoE inference engine. Upstream supports RDNA and
newer; it **cannot run on Polaris**: the main engine requires 32-lane waves, and AMD dropped `gfx803` kernels
with ROCm 6.0. This project makes it run — a **wave64 port** of upstream's engine, the **ROCm 5.7** toolchain
to match, a **prebuilt engine**, and the measurements that prove it.

It serves **Qwen4-35B-A3B** (35B parameters, MoE, `q4_lite` geometry) from **two 8 GB RX 580s at ~32 tok/s**,
or **from one card at ~31 tok/s**.

| | |
|---|---|
| engine | **Strata 0.2.34** (tag `v0.2.34` = `eb6613fa6`, engine **0.1.84**) + **15 patches**, tree `9e8f7884` |
| backend | **wave64** (`STRATA_HIP_GFX906`) retargeted to `gfx803` — *not* upstream's wave32 path |
| toolchain | **ROCm 5.7** (the last line with Polaris kernels), extracted to `/opt/rocm-5.7.0` |
| verified | `q4_check` **4/4**, an independent **14-case battery 14/14** (vision, SSE, 10.5k needle, concurrency), on **two cards and on either card alone** |
| ships | `bin/` (prebuilt engine), `patches/` (15 commits + the ROCm 5.7 shim), `tools/`, `skills/` for AI agents, `GUIDE.md`, `REFERENCE.md` |

**Contents** — [Requirements](#requirements) · [Quick start](#quick-start-the-20-minute-path) ·
[Build it by hand](#build-it-by-hand-no-scripts) · [Check it works](#check-it-works-2-minutes) ·
[One GPU](#one-gpu-instead-of-two) · [Use it with an AI agent](#use-it-with-an-ai-agent) ·
[What it measures](#what-it-measures) · [Troubleshooting](#troubleshooting) · [Licence and upstream](#licence-and-upstream)

---

## Requirements

**To run the prebuilt engine (`bin/`)** — checks it for you: `bin/verify_bin.sh`

| need | why |
|---|---|
| **x86_64 Linux, glibc ≥ 2.38**, `GLIBCXX_3.4.32` | the binary was built on Ubuntu 24.04; an Ubuntu 22.04 box (glibc 2.35) must build from source |
| **ROCm 5.7 at `/opt/rocm-5.7.0`** | the engine has no RPATH: it needs `LD_LIBRARY_PATH=/opt/rocm-5.7.0/lib` (the launcher sets it). `01_install_rocm57.sh` puts it there |
| **one or two RX 570/580/590** (gfx803, `1002:67df`) with the in-kernel `amdgpu` driver, user in `render` | `/dev/kfd` compute access — no DKMS, no NVIDIA, no apt ROCm |
| **32 GiB RAM**, **70 GB free disk** | ~16 GiB of experts are pinned in RAM; ROCm 11 GB + model 40 GB + pack 13 GB |

**To build it** — additionally CMake **3.x** (not 4: ROCm 5.7's CMake files are rejected by CMake 4), git,
python3, curl, and **30–45 minutes** on 48 threads (`iq_kernels.cu` alone is >13 min).

**To serve** — a Qwen4-35B-A3B GGUF. `06_setup_model.sh` fetches ISTA-DASLab's GSQ-RCO build (~37 GB) and
prepares the pack, the trunk view and the MTP draft runtime.

---

## Quick start (the 20-minute path)

Everything is a numbered script; each one says what it needs and fails loudly. `GUIDE.md` is the same path
with the reasoning.

```sh
# 0. look before you leap: OS, GPU, RAM, disk, ROCm presence
./00_check_system.sh

# 1. ROCm 5.7 from AMD's own debs into /opt/rocm-5.7.0 - no apt, no dpkg change, reversible (~15 min)
./01_install_rocm57.sh

# 2. prove the toolchain can build gfx803 code BEFORE the long build (~20 s)
./02_preflight.sh

# 3. Strata 0.2.34 from GitHub + this release's 15 patches (tree hash verified)
./03_get_strata.sh

# 4. the engine: install the prebuilt one (seconds) or build it (30-45 min)
./bin/verify_bin.sh && ./04_build_engine.sh --use-prebuilt
#   or: ./04_build_engine.sh

# 5. check the binary before trusting it with a 40 GB model
./05_verify_build.sh

# 6. the model: GGUF + pack + MTP runtime (~37 GB download, the long pole)
./06_setup_model.sh

# 7. serve, then tune and verify
SUDO_PASS=… ./strata.sh start          # sudo is for the cpuset + GPU clocks (~+0.7 tok/s)
./07_calibrate_and_verify.sh
```

Day to day it is one command:

```sh
SUDO_PASS=… ./strata.sh start     # http://127.0.0.1:8080/v1  (OpenAI-compatible)
./strata.sh status                # up? which flags does the RUNNING engine have? is the CPU isolation holding?
./strata.sh shared                # two slots: +15% aggregate under concurrency
./strata.sh stop
```

---

## Build it by hand (no scripts)

The scripts only call `cmake` and `ninja`. If you want the whole build in four commands — or you are on a
distribution whose ROCm lives elsewhere — this is the entire recipe, and it is what `04_build_engine.sh`
does:

```sh
R=/opt/rocm-5.7.0                                  # ROCm 5.7 (01_install_rocm57.sh puts it here)
S=$PWD/shim                                        # the ROCm 5.7 compat shim, from this release
mkdir -p "$S" && cp patches/strata_rocm57_shim.h "$S"/
git clone https://github.com/Niko1221/Strata && cd Strata
git checkout eb6613fa6                             # = tag v0.2.34
git am -3 ../patches/0*.patch                      # 15/15; tree becomes 9e8f7884…

cmake -S engine -B build -G Ninja \
  -DSTRATA_HIP_GFX906=ON -DCMAKE_HIP_ARCHITECTURES=gfx803 \
  -DSTRATA_GEOMETRY=q4_lite -DCMAKE_BUILD_TYPE=Release \
  -DSTRATA_BUILD_INKLING=OFF -DSTRATA_BUILD_INKLING2=OFF \
  -DSTRATA_BUILD_HY4=OFF -DSTRATA_BUILD_TESTS=OFF \
  -DSTRATA_Q6K_EXPERTS=ON -DSTRATA_PORTABLE=ON \
  -DCMAKE_C_COMPILER=$R/llvm/bin/clang -DCMAKE_CXX_COMPILER=$R/llvm/bin/clang++ \
  -DCMAKE_HIP_COMPILER=$R/llvm/bin/clang++ -DCMAKE_HIP_COMPILER_ROCM_ROOT=$R \
  -DCMAKE_PREFIX_PATH="$R" \
  -DCMAKE_CXX_FLAGS="-include $S/strata_rocm57_shim.h -I $S" \
  -DCMAKE_HIP_FLAGS="-include $S/strata_rocm57_shim.h -I $S --rocm-path=$R --rocm-device-lib-path=$R/amdgcn/bitcode"
ninja -C build strata
LD_LIBRARY_PATH=$R/lib ./build/strata --version      # strata 0.1.84
```

What each non-obvious flag is for:

| flag | why |
|---|---|
| `STRATA_HIP_GFX906=ON` | the **wave64** backend. It maps a CUDA warp to a logical half of the 64-lane wavefront — the right semantics for Polaris. Upstream's default HIP path needs 32-lane waves and refuses to start (`device.cu:61`) |
| `CMAKE_HIP_ARCHITECTURES=gfx803` | the ISA. The binary embeds 110 `amdgcn-amd-amdhsa--gfx803` code objects |
| `STRATA_GEOMETRY=q4_lite` | Qwen4-35B-A3B's geometry (40 trunk layers + the in-file MTP layer = `block_count` 41, hidden 2048, 256 experts top-8). **An engine is compiled for one geometry** and refuses a GGUF of another |
| `STRATA_BUILD_INKLING*`/`HY4`/`TESTS=OFF` | the Inkling shape engine is a separate program and its CMake calls `enable_language(CUDA)`, which dies on a box without nvcc |
| the shim (`-include`) | the wave64 backend targets HIP 7.14; ROCm 5.7 needs the compatibility header this release carries (`patches/strata_rocm57_shim.h`) |

The engine links Strata's kernels **statically** (`libstrata_*.a`); at runtime it needs only ROCm 5.7's
`libamdhip64.so.5` + `libhipblas.so.1` and the system C/C++ runtime — six shared libraries in total
(`bin/ldd.txt`).

---

## Check it works (2 minutes)

Three levels, cheapest first. All of them run anywhere; the ones that need the card say so.

```sh
./tools/check_release.sh      # the RELEASE itself: manifest, binary, series applies to upstream, no operator
                              # data, docs+skills, gfx803 compile probe   ->  THIS RELEASE CHECKS OUT
./bin/verify_bin.sh           # the prebuilt engine: hashes, --version, gfx803 code inside, deps
                              #   ->  PREBUILT ENGINE OK     (--static-only on a box without ROCm)
```

With the endpoint up, correctness and speed are one command each:

```sh
python3 tools/q4_check.py qwen4-35b-a3b-gsq-rco-iq3_s     # greedy arithmetic/logic/recall
                                                          #   ->  4/4 exact at temperature 0
python3 tools/bench.py --rounds 3                          # decode tok/s from the engine's own log
python3 tools/bench_prompt.py --tokens 2200                # COLD prompt throughput
```

What "working" looks like on two RX 580s: **4/4 exact**, sustained decode **32.2 tok/s** (headline 35.8),
cold prefill **375 tok/s at 91.9k tokens**, expert-cache hit **99.9%**, both cards busy, **0 warnings** in the
startup log. On one card: **31.2 tok/s** and 86% cache hit. The full tables are in
[`REFERENCE.md`](REFERENCE.md).

`tools/check_release.sh` is the one to trust before anything else — it also verifies that the 15 patches still
apply to a fresh `v0.2.34` clone and print the same tree hash.

---

## One GPU instead of two

One card is a **verified** configuration, not a degraded mode (`q4_check` 4/4 and the 14-case battery 14/14 on
*either* card):

```sh
./tools/make_1card_config.py --config strata-qwen4-35b-a3b-gsq-rco-iq3_s.json --gpu 0
CFG=strata-qwen4-35b-a3b-gsq-rco-iq3_s.gpu0.json ./strata.sh start
```

| | two cards | one card |
|---|---|---|
| sustained decode | 32.2 tok/s | **31.2 tok/s** |
| cold prefill @20.3k | ~365 tok/s | **222 tok/s** |
| expert cache | 5231 slots, 99.9% hit | 2881 slots, **86% hit** |

`--lookup-max-t 8` is **mandatory** on one card: without it the start captures the 12-token window and then
hangs (GPU at 100%, `/v1/models` silent) — one stage holds all 40 layers. The tool sets it, drops the
two-stage `--pipeline-windows`, and adds the flags that keep the start warning-free. `./08_verify_one_card.sh`
does the whole check and restores your two-card endpoint afterwards.

The device knob is the config's **`gpu` key** — `HIP_VISIBLE_DEVICES` is overwritten by the launcher, so
exporting it does nothing.

---

## Use it with an AI agent

`skills/` holds two agent skills, written as portable `SKILL.md` files (`name` + `description` frontmatter,
then instructions). Copy the folder wherever your harness looks for skills — `.claude/skills/`, `.pi/skills/`,
`.cursor/rules/`, or just paste the file into the conversation:

| skill | for |
|---|---|
| `skills/strata-polaris/SKILL.md` | building, running and verifying on gfx803: the ROCm tree gates, the wave64 recipe, the geometry trap, the one-card flag, the noise floors, and every approach already measured and closed |
| `skills/strata-release/SKILL.md` | cutting and verifying a release of this project: the tree-hash invariant, the manifest, the prebuilt binary, the drift traps |

There is also **`AGENTS.md`** at the repository root — the invariants an agent should read before touching
anything (run `tools/check_release.sh` first, never hand-edit `bin/`, verify the *running* engine from `/proc`,
never re-run a lever that `REFERENCE.md` lists as closed).

Typical things to ask an agent: *"build this release on my box and prove it serves"*, *"my one-card start
hangs after `captured the 12-token window` — fix it"*, *"is `--kv q4_0` worth trying here?"* (it is not —
it is in the closed table), *"move this to upstream Strata 0.2.35"*.

---

## What it measures

All numbers on 2× Sapphire Nitro+ RX 580 8 GB, Pop!_OS 24.04, ROCm 5.7, Qwen4-35B-A3B Q3_K_XXS; full tables,
per-case results and the closed levers in [`REFERENCE.md`](REFERENCE.md).

| metric | value |
|---|---|
| sustained decode (two cards) | **32.2 tok/s** (headline 35.8, acceptance 78%) |
| sustained decode (one card) | **31.2 tok/s** |
| cold prefill | **375 tok/s @91.9k tokens** (two cards), 222 @20.3k (one) |
| VRAM free with everything loaded | 792 + 894 MiB (two cards), 774 MiB (one) |
| correctness | `q4_check` **4/4**, battery **14/14**, 0 GPU faults |
| startup | **0 warnings**, ready in ~32 s (prebuilt, warm page cache) |

The honest caveat, from this project's own measurements: **a single mean hides two regimes.** Which one a
request lands in is decided by **draft acceptance** (r = +0.80 against tok/s) — near-deterministic output runs
at 45 tok/s, ordinary chat at ~28. Quote distributions, not one number, and never compare absolute tok/s
across sessions (identical builds re-measure ±5%).

---

## Troubleshooting

| symptom | cause | fix |
|---|---|---|
| `GPU 0 … runs wave64; Strata's HIP kernels need wave32` | you built upstream's **wave32** backend (`setup.sh --backend hip`) | use this release's recipe (`STRATA_HIP_GFX906=ON`) |
| start stops after `captured the 12-token window`, GPU 100% | one card without `--lookup-max-t 8` | see [One GPU](#one-gpu-instead-of-two) |
| `windows past 8 tokens (--lookup-max-t) need the batched GDN commit` | you reached for `STRATA_COMMIT_BATCH=0` | undo it; cap the lookup window instead |
| `error while loading shared libraries: libamdhip64.so.5` | ROCm is not at `/opt/rocm-5.7.0`, or no `LD_LIBRARY_PATH` | `./01_install_rocm57.sh`; `strata.sh` sets the path |
| the prebuilt engine: `GLIBC_2.38 not found` | distro too old | build from source — [by hand](#build-it-by-hand-no-scripts) |
| the model loads but the engine refuses the GGUF | wrong **geometry** in the binary | `flash_next` and `q4_lite` are different builds, one per model |
| very slow decode | experts not resident: read the log's `expert cache hit rate` | residency is the lever that pays, not kernels — `REFERENCE.md` |
| `strata.sh` printed "gpu power: high" but nothing applied | started without `sudo` from a script | run with `SUDO_PASS=…` or from a tty |

Logs sit beside the run config (`strata-pr8648/terminal/<config>.log`). Grep exact patterns —
`WARNING`, `error:`, `Memory access fault`, `HSA_STATUS_ERROR` (note `default` contains `fault`).

---

## Licence and upstream

**MIT.** Upstream Strata is MIT (`Copyright (c) 2026 Niko1221 and the Strata contributors`); the patches, the
prebuilt binaries and this project's own work are MIT as well. [`NOTICE`](NOTICE) says exactly what is whose:
the upstream commit, that `bin/` is a build of that MIT source, and the commands to reproduce that source from
public URLs. No model weights are redistributed — `06_setup_model.sh` fetches them from their publisher.

This is **not** an official Strata repository. Upstream does not support gfx803; the port lives here and
[`REFERENCE.md`](REFERENCE.md) §provenance explains what was changed and why. Four findings from this work are
worth filing upstream (two of them break *any* HIP build of the tree) — the analysis is in
`artifacts/upstream/` of the maintenance project.

**More**: [`GUIDE.md`](GUIDE.md) (the ordered path) · [`REFERENCE.md`](REFERENCE.md) (all measurements, closed
levers, release mechanics) · [`RELEASES.md`](RELEASES.md) (what changed, release by release) ·
[`bin/README.md`](bin/README.md) (the prebuilt engine) · [`skills/`](skills/) (agent skills).
