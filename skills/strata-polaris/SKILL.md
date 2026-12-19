---
name: strata-polaris
description: >
  Build, run and verify Strata with Polaris gfx803 (RX 570 / 580 / 590) GPU support on the remote
  Pop!_OS box that hosts the cards. Use whenever working on the gfx803 engine build, the ROCm 5.7
  toolchain, hipBLAS/rocBLAS for Polaris, the wave32-vs-wave64 engine gate, choosing a model geometry
  (flash_next vs q4_lite), or launching Strata against Qwen3.8-Flash-Next or Qwen4-35B-A3B on the two
  RX 580s. Covers the gates setup.py applies to a ROCm tree, deb-extraction install, the wave64 build
  recipe, the STRATA_ALLOW_NO_ENGINE workaround, and moving big models on a USB stick.
---

# Strata on Polaris (gfx803)

Everything here was verified on a real Polaris box (`$STRATA_HOST`), Pop!_OS 24.04,
kernel 7.1.5, 2x RX 580 8 GB, ROCm 5.7 at `/opt/rocm-5.7.0`.

**Conventions used below.** `$WORK` = the install root (`STRATA_WORK`, default `$HOME/inferencepolaris`);
`$PROJECT` = the release checkout (whatever you cloned it to); `$STRATA_HOST` = the box that has the cards
(whatever ssh alias you gave it); `$MODELBOX` = the optional second machine holding the model files. Nothing
here assumes a particular user name or address — substitute your own.

**Working source (since session 14) = upstream Strata at the latest stable release + our patches only:**
base **`eb6613fa6`** (tag **`v0.2.34`**, Strata 0.2.34, engine **0.1.84**), branch **`gfx803-0234`**, 15
patches, tip **`df340ad55`**. **There is no fork merge any more**: upstream has no gfx803 code
(`git grep gfx803 eb6613fa6` is empty), the PR #8648 branch and its Inkling engine are not in the tree, and
`git diff eb6613fa6..gfx803-0234` is the whole card support. The old branch `gfx803-latest`
(`8c3d8e820`, engine 0.1.79) is kept for rollback; the 0.1.79 binary is `terminal/engine/strata.0.1.79`.

**The patch is not a model whitelist.** The fourteen commits make the **main `strata` engine's wave64
backend** build/run on gfx803. A model is supported only when its **geometry** is compiled into a build,
its **quant types** have kernels, its paths are **wave64-safe**, it **fits** the memory tier, and it was
**tested**. `qwen4exp` models (Flash-Next, Qwen4-35B) are the patched engine, **one binary per geometry**;
Inkling/Hy4/Ling/Qwen3.6 run in **separate engine programs** with their own backends — and the Inkling
engine's gfx803 HIP backend was **PR #8648's** work, which is **not in this tree any more** (session 14:
the branch is upstream + our patches, so `strata-inkling` is upstream's CUDA/other-card engine only).
Full matrix and per-model checklist: `strata-kernel-knowledge/MODEL-SUPPORT.md`.

## ⚠️ Check the GEOMETRY, and check upstream `main` — not just the PR branch

An engine is compiled for **one** geometry (`cmake/strata_geometry.cmake`) and refuses a GGUF of
another at load. Two models can share a `general.architecture` and still need different engines:

| Model | `general.architecture` | geometry needed |
|---|---|---|
| Qwen3.8-Flash-Next IQ3_S | `qwen4exp` | `flash_next` — 48 layers, 2560, 512 experts top-10 |
| **Qwen4-35B-A3B GSQ-RCO IQ3_S** | **also `qwen4exp`** | **`q4_lite`** — 40 trunk + 1 in-file MTP (= `block_count` 41), 2048, 256 experts top-8 |

Read the header before building (`scripts/gguf_meta.py <file> --geom q4_lite` checks every field and
explains the 41-vs-40 MTP subtlety).

**Model support lands in upstream `main`, so the base is upstream — never a fork.** `GSQ-RCO-IQ3_S`
(and, since 0.2.32, the whole ISTA-DASLab K-quant family including `GSQ-RCO-Q3_K_XXS`) exists only in
upstream's `qwen4_family.GGUF_BUILDS`, and `ENGINE_FEATURE_MIN["gsq_rco"] = "0.1.76"` is a *real* gate:
that pack contains IQ2 expert types (`native_experts.txt` columns 2/3 show ggml types 17/22) which
0.1.75.2 has no kernels for. The branch is therefore built like this:

```sh
git fetch https://github.com/Niko1221/Strata.git main:refs/remotes/upstream/main --tags
git config user.email you@local; git config user.name you     # repo-local, NOT --global
git checkout -b gfx803-<ver> <release-commit>                 # e.g. eb6613fa6 = v0.2.34
git am -3 release/patches/0*.patch                            # our 14 patches
```

Releases ≤3 merged functora's `gfx803` branch here; that is history now (D-022). The old conflict notes
(`docs/AMD_HIP.md`, `docs/bench-results/README.md`, `test_no_debugger_children.py`) are kept only for
anyone reproducing the old tree.

Conflicts hit and how they resolved: `docs/AMD_HIP.md` (both sides added a *different* new section at
the same spot — keep both); `docs/bench-results/README.md` (**generated** — take either side then run
`python tools/bench_results_index.py`); `test_no_debugger_children.py` (union: upstream's two new
entries **plus** our bumped `setup.py: 24`, which the ROCm source build needs).

**Upstream 0.1.79 does not link the wave64 backend.** Four kernels (`gdn_deferred_flush`,
`gdn_step_norm_groups_deferred`, `kv_append_q8_groups`, `native_qsa_indexer_append_groups`) are defined
under `#if !defined(__HIPCC__)` but called from sites gated on `!defined(STRATA_USE_HIP)` — and the
wave64 build defines **neither**, so it fails at link time. Nobody upstream builds it. Fix by routing
wave64 onto the fallback paths upstream already ships (each has one): early-out `init_gdn_deferred`,
force `deferred = false`, leave `appended_q8_groups` false, and skip the indexer `if (ok) { … }`
**including its `return`** — dropping only the call would silently skip the indexer append.

## Running a model setup has no engine for: `STRATA_ALLOW_NO_ENGINE=1`

`build_shape_engine_source()` covers only **hy4 / inkling / ling32** — `q4_lite` is in neither that nor
`own_shape` — so setup reports *"gfx803: no engine build for it"* / *"the update feed has no engine for
Qwen Qwen4-35B-A3B for this computer"* and stops. With `STRATA_ALLOW_NO_ENGINE=1` it still does all the
real work (trunk view via `tools/qwen4_split_gguf.py`, pack via `tools/iq_pack.py`, the **40x256**
expert profile, tokenizer, start script) and ends "All set.". Then hand-edit the run config:

| key | setup left it as | must become |
|---|---|---|
| `exe` | `component:strata-q4-lite` | the built binary's path |
| `lib_dirs` | `[]` | `["/opt/rocm-5.7.0/lib"]` — **empty = the engine cannot find ROCm** |
| `gpu` | `0` | `[0, 1]`, plus `"layer_split": "auto"` for both cards |

Start without the wrapper's `--open`:
`.venv/bin/python serve/server.py --engine strata --config <cfg> --port 8080`.

## Measured on this box — the memory tier decides, not the GPU

| Model | Decode | Prompt | Cache hit | Why |
|---|---|---|---|---|
| Qwen4-35B-A3B IQ3_S (`q4_lite`) | **~22.3 tok/s** | 29–38 tok/s | **94–98%** | 12.2 GiB of experts fits in 16 GB VRAM |
| Qwen3.8-Flash-Next IQ3_S (`flash_next`) | 3.1 tok/s | 4.3 tok/s | 62% | 50 GB of experts streams off NVMe |

Same cards, same ROCm — a **7x** difference purely from fitting the memory hierarchy. Both 3/3 exact
at temperature 0. VRAM ends ~8.50 + 7.88 GB of 8.59 (both cards genuinely loaded).

## ⚠️ Read this first: PR #8648 alone does NOT run Qwen3.8-Flash-Next on gfx803

`./setup.sh --backend hip` **builds** a gfx803 engine cleanly, and that engine then **refuses to run**:

```
strata generate: GPU 0 (AMD Radeon RX 580 Series, gfx803) runs wave64; Strata's HIP kernels need wave32
```

That is `arch_problem()` at **`engine/src/core/device.cu:61`** — `if (p.warpSize != 32) refuse`.
**`device.cu` is not one of PR #8648's 73 changed files.** The PR's gfx803 work is real but scoped to
the **`strata-inkling`** shape engine (Inkling-2-Mini), which has its own HIP backend under
`engine/src/inkling2/hip/` and never reaches this gate. The main `strata` engine — the one that runs
`qwen4exp` / Qwen3.8-Flash-Next — still hard-requires wave32, and Polaris is wave64.

**What actually works:** build the repo's *other* HIP backend — the **wave64** one written for gfx906 —
retargeted at gfx803. It maps "a CUDA warp to a logical half of the 64-lane wavefront", has no wave32
gate (it requires `warpSize == 64` instead), and gfx906/gfx803 share every relevant trait (wave64, no
WMMA, no packed byte arithmetic).

**No build needed if the release's `bin/` verifies:** `release/bin/verify_bin.sh` then
`release/04_build_engine.sh --use-prebuilt` installs the shipped engine (sha-checked, installed by rename so a
running engine is not a "Text file busy" failure). The prebuilt needs **glibc ≥ 2.38** / `GLIBCXX_3.4.32`
and ROCm 5.7 at `/opt/rocm-5.7.0`; on an older distro build from source with the recipe below.

```sh
R=/opt/rocm-5.7.0; S=$WORK/gfx803-wave64-shim
export ROCM_PATH=$R PATH="$R/bin:$R/llvm/bin:$PATH" LD_LIBRARY_PATH="$R/lib"
cmake -S engine -B terminal/build-906 -G Ninja \
  -DSTRATA_HIP_GFX906=ON -DCMAKE_HIP_ARCHITECTURES=gfx803 -DCMAKE_BUILD_TYPE=Release \
  -DSTRATA_BUILD_INKLING=OFF -DSTRATA_BUILD_INKLING2=OFF -DSTRATA_BUILD_HY4=OFF -DSTRATA_BUILD_TESTS=OFF \
  -DSTRATA_Q6K_EXPERTS=ON -DSTRATA_PORTABLE=ON \
  -DCMAKE_C_COMPILER=$R/llvm/bin/clang -DCMAKE_CXX_COMPILER=$R/llvm/bin/clang++ \
  -DCMAKE_HIP_COMPILER=$R/llvm/bin/clang++ -DCMAKE_HIP_COMPILER_ROCM_ROOT=$R \
  -DCMAKE_PREFIX_PATH=$R \
  -DCMAKE_CXX_FLAGS="-include $S/strata_rocm57_shim.h -I $S" \
  -DCMAKE_HIP_FLAGS="-include $S/strata_rocm57_shim.h -I $S --rocm-path=$R --rocm-device-lib-path=$R/amdgcn/bitcode"
ninja -C terminal/build-906 strata          # 148/148
```

Four gotchas on that path, all solved:

1. **`-DSTRATA_BUILD_INKLING=OFF -DSTRATA_BUILD_INKLING2=OFF` is required.** `STRATA_HIP_GFX906` forces
   `STRATA_ENABLE_CUDA=ON`, and `src/inkling2/CMakeLists.txt` then calls `enable_language(CUDA)` →
   "Failed to find nvcc". The Inkling engine is not part of this release and its gfx803 code was the PR's.
2. **The gfx906 compat layer targets HIP 7.14, not ROCm 5.7**, and lives in a *different* directory
   (`include/strata/platform/hip_compat/`) from the one PR #8648 fixed (`include/strata/hip_compat/`).
   Without a shim the build dies with 100+ errors — but they are mostly a **cascade** from two missing
   definitions. The shim supplies: `<cstdint>`/`<cstddef>`, `__forceinline__`, the PR's own
   `bits/chrono_io.h` `<format>` stand-in, `HIPBLAS_COMPUTE_32F`→`HIPBLAS_R_32F`, and
   `CUDA_R_16BF`→`HIPBLAS_R_16B` / `CUDA_R_32F`→`HIPBLAS_R_32F` (hipBLAS 1.x's `hipblasGemmEx` takes
   `hipblasDatatype_t`, not the unified `hipDataType` ROCm 6 introduced).
3. **`platform/hip_compat/cublas_v2.h` must be guarded** — its `CUDA_R_*` defines are unguarded, so they
   override the shim. Wrap them in `#ifndef` (`.orig` kept beside it).
4. **ROCm 5.7's CLR aborts on `cudaMemcpyToSymbol` for the FP16-activation device globals**
   (`Cannot create GlobalVar Obj for symbol: …g_act_f16`). Guard those call sites out under
   `STRATA_HIP_GFX906` in `src/prefill/kernels.cu` (3 sites) and `src/prefill/gemm.cu` (2 sites) —
   semantically right, since the FP16 activation image is a *gfx103x rocBLAS* concern and gfx803 always
   takes the BF16 path. Without this the engine starts and then SIGABRTs.

**Measured outcome** (see the release README's measured tables): loads the 83 GB IQ3_S pack, splits layers across both
cards, **3.1 tok/s decode / 4.3 tok/s prompt**, 3/3 exact answers at temperature 0.

## Measured result on this box

| | |
|---|---|
| Decode | **3.1 tok/s** |
| Prompt (cold) | **4.3 tok/s** |
| VRAM | 7.98 GB + 7.76 GB of 8.59 GB — both cards loaded |
| Expert cache hit | 62.2% |
| Storage per request | **19 981 MB read for 58 587 MB of expert reads** → the SSD is the bottleneck |
| Correctness | `17*3`→51, `237*48`→11376, additive primaries→"red, green, blue" — all exact |

## Fixed facts

| Item | Value |
|---|---|
| Source | `https://github.com/functora/Strata.git` branch `gfx803`, PR head `5cc2612b8e7c1a65858400238bd3e7d3b12fda11` |
| PR state | **closed, not merged** — community code, not a release |
| Checkout | `$WORK/strata-pr8648` |
| ROCm | **5.7 only** — the last line with gfx803 kernels. The PR's `ROCM_SOURCE_LINES` gate is **gone from the tree** (it was PR #8648's `terminal/` plumbing); the requirement is unchanged in practice and the build is the hand-run `cmake` above |
| ROCm prefix | `/opt/rocm-5.7.0` (hardcoded in `libamdhip64.so.5` RUNPATH) |
| CMake | **major 3 required** — ROCm 5.7 uses `cmake_minimum_required(VERSION 3.3)`, rejected by CMake 4 |
| Build command | `ROCM_PATH=/opt/rocm-5.7.0 ./setup.sh --backend hip` |
| Install policy | local only — never system-wide |

## Why ROCm 5.7 and nothing newer

AMD dropped gfx803 libraries in ROCm 6.0; ROCm 7 TheRock wheels contain no gfx803 code, and the update
feed has no `strata-inkling` for the card. So there is no prebuilt engine — **setup compiles one from
source**. Confirmed empirically: `rocblas_3.1.0.50700` ships **54 `*_gfx803.hsaco`** Tensile objects —
*fallback kernels only, no tuned ones*, so GEMM works but is not fast.

## The gate: what makes setup.py accept a ROCm tree

`rocm_source_build()` walks `rocm_source_candidates()` = `$ROCM_PATH` (default `/opt/rocm`) → its two
parents → `/opt/rocm-*` → the prefix of `hipcc` on `PATH`. For each candidate it requires **all** of:

| Check | Function | Must exist |
|---|---|---|
| hipBLAS libs | `rocm_hipblas_dirs()` | `lib*/libhipblas.so*` in `lib`, `lib64`, `lib/x86_64-linux-gnu` or `lib/x86_64-unknown-linux-gnu` |
| HIP dev files | `rocm_dev_missing()` | `lib/{,64,x86_64-unknown-linux-gnu}/cmake/hip-lang/hip-lang-config.cmake` **and** `include/hip/hip_runtime.h` |
| version | `rocm_version()` | `include/rocm-core/rocm_version.h` (`ROCM_VERSION_MAJOR/MINOR`) else `bin/hipconfig --version`, in 5.0–5.7 |
| compiler | `rocm_clang()` | `llvm/bin/clang++` (also tries `lib/llvm/bin`, `lib64/llvm/bin`, `bin`) |
| device libs | `rocm_bitcode()` | `amdgcn/bitcode/*.bc` (override with `ROCM_DEVICE_LIBS`) |
| it compiles | `hip_probe()` | a 2-line HIP program builds with `--offload-arch=gfx803` |

If no candidate passes and a Nix flake is present, setup **re-executes itself** inside
`nix develop` (`os.execvpe`) — set `STRATA_NIX_DEVSHELL=1` to stop that loop when you have a real ROCm.

## Installing ROCm 5.7 on a non-supported distro (the method that works)

Pop!_OS 24.04 is not a ROCm 5.7 target (AMD publishes only `focal`/`jammy`). `apt install` risks
AMD's `libdrm-amdgpu`/Mesa stack and `amdgpu-dkms` (which will not build against kernel 7.1.5)
landing on a working desktop.

**Instead: extract the debs.** `setup.py` only probes *files in a tree* — it never consults dpkg.

```sh
# manifest: 22 packages, 1.52 GB, from https://repo.radeon.com/rocm/apt/5.7
# rocm-core rocm-llvm rocm-device-libs comgr hsa-rocr hsa-rocr-dev hsakmt-roct-dev
# hipcc hip-dev hip-runtime-amd rocblas rocblas-dev rocsolver rocsolver-dev
# hipblas hipblas-dev rocm-smi-lib rocminfo rocm-cmake rocprim-dev roctracer rocrand
sudo mkdir -p /opt/rocm-5.7.0
cd $WORK/debs
for d in *.deb; do sudo dpkg-deb -x "$d" / ; done      # debs carry opt/rocm-5.7.0/... internally
sudo ln -sfn /opt/rocm-5.7.0 /opt/rocm
```

Three traps this method must get right (all verified with `readelf`/`dpkg-deb -c`):

1. **`hip-rocclr` is not a package** in the 5.7 repo — `hip-runtime-amd` *`Provides: hip-rocclr`*.
   The ROCm repo alone satisfies the whole closure; the amdgpu repo is not needed.
2. **`libhipblas.so.1` has `NEEDED librocsolver.so.0`** → `rocsolver` is mandatory, not optional.
3. **`libamdhip64.so.5` has `RUNPATH [$ORIGIN:/opt/rocm-5.7.0/lib]`** → extract to exactly that path.

`libhsa-runtime64` does **not** need `libhsakmt.so` (statically linked; only `libhsakmt.a` ships), so
no `hsakmt-roct` runtime package is required — and none exists for 5.7.

Distro-provided runtime deps, all present on Pop!_OS 24.04:
`libdrm_amdgpu.so.1 libdrm.so.2 libelf.so.1 libnuma.so.1 libstdc++.so.6 libgcc_s.so.1 libtinfo.so.6 libpci.so.3`.

## Pre-flight: prove the compiler can target gfx803 before the long build

This is exactly `setup.py`'s `hip_probe()`. Run it first — a 20-minute build failing on a bad ROCm
is a wasted 20 minutes.

```sh
R=/opt/rocm-5.7.0
printf '#include <hip/hip_runtime.h>\n__global__ void probe(int* o){*o=1;}\n' > /tmp/probe.cu
$R/llvm/bin/clang++ -x hip -c -std=c++17 --offload-arch=gfx803 \
  --rocm-path=$R --rocm-device-lib-path=$R/amdgcn/bitcode -isystem $R/include \
  /tmp/probe.cu -o /tmp/probe.o && echo "gfx803 OK"
```

Fuller compile of the actual Inkling-2 HIP backend (the PR's own validation command):

```sh
cd $WORK/strata-pr8648
R=/opt/rocm-5.7.0
$R/llvm/bin/clang++ -x hip -c -O3 -std=c++20 --offload-arch=gfx803 \
  --rocm-path=$R --rocm-device-lib-path=$R/amdgcn/bitcode \
  -I engine -I engine/include -I engine/include/strata/hip_compat -I engine/src/inkling2 \
  -I engine/src/inkling2/hip -DINKLING_ENABLE_HIP=1 \
  engine/src/inkling2/hip/ink_hip_backend.hip.cpp -o /tmp/ink.o
```

## What gfx803 changes in the engine (from the PR diff)

- `alignas(16) __shared__` — attribute **before** the storage class; ROCm 5.7's clang rejects the
  other order ("an attribute list cannot appear here").
- `engine/include/strata/hip_compat/bits/chrono_io.h` (new) — stands in for libstdc++ 13's `<format>`
  that `<chrono>` pulls in and ROCm 5.7's clang cannot parse.
- `engine/include/strata/hip_compat/cublas_v2.h` — hipBLAS **1.x** shim: no workspace API, no math-mode
  API; compute type is named per GEMM and the workspace call is a no-op.
- `hip_unsloth_wmma.hpp` — `__builtin_bit_cast` instead of a float→`__bf16` cast (absent in clang 17).
- `vram_guard_driver.hpp` — copy the adapter LUID only if device properties have one (ROCm 5.x has no `luid`).
- `engine/cmake/hip_backend.cmake` — gfx803 joins `_strata_hip_unvalidated`; `STRATA_HIP_DPP` is
  defined **only for gfx10+**. That gate is correct but it is a *build* gate, not a hardware limit: the
  engine's DPP variants use gfx10-only `v_permlanex16` / DPP16 `row_xmask`, whereas **gfx803 does have
  DPP row ops** — but **only some**: `v_mov_b32_dpp` with `row_shl`, `row_shr`, `row_ror`, `row_mirror`,
  `row_bcast:15/31` assembles for gfx803; **`row_bfly` and `row_share` do not** (*not a valid operand*).
  `v_perm_b32`, `ds_swizzle_b32`, `ds_bpermute_b32`, `s_memtime`, `s_memrealtime` all assemble
  (re-verified 2026-12-18, `hipcc -c` + `llvm-mc`). There is no one-instruction-per-step butterfly, so
  the portable `__shfl_xor_sync` path (5 steps → `ds_bpermute`) is what runs; it is not the bottleneck.

### Two more gaps the 0.1.79 merge introduced

- **`cudaDevAttrIntegrated`** — a new Strix Halo (gfx1151) probe in `src/kernels/cuda/qsa_select.cu`.
  `platform/hip_compat/strata_hip.h` maps `cudaDeviceGetAttribute()` and the other `cudaDevAttr*` names
  but not this one. HIP 5.7 has `hipDeviceAttributeIntegrated`; on an RX 580 it reads 0 (discrete), so
  the Strix-Halo path correctly stays off. Add to the shim.
- **`cudaMemset2DAsync`** → `hipMemset2DAsync` (used by `src/core/session.cpp` for the GDN deferred
  table).
- **`__builtin_cpu_supports("f16c")`** in `src/q4lite/q4_moe_cpu.cpp` — clang 17 rejects the string
  (newer clang accepts it). Every AVX2+FMA CPU has F16C and the kernels carry
  `__attribute__((target("avx2,fma,f16c")))` anyway, so drop just the runtime probe.

Worth noting: these are all *naming* gaps between HIP 7.14 (what the wave64 backend targets) and
HIP 5.7 (what gfx803 needs). The first build attempt showed 100+ errors, but they were a **cascade**
from two missing definitions (`uint8_t`, `__forceinline__`) — fix those and it collapses to a handful.

## Tuning a 2-card Polaris box — what actually works

Measure first. `scripts/bench.py` (fixed 4-case workload, 3 rounds, **median**, reads the engine's own
`… (N tok/s)` lines rather than client latency) and `scripts/ab.py` (set/unset engine args **and env**
in the run config, restart, bench). `ab.py --unset --flag` removes the flag **and its value** — it used
to strand a bare `0.35` on the command line, and the engine's response to a stray token is to print its
**help text and exit**, which looks like an unrelated crash. `ab.py.orphans()` now validates the arg
list before writing it, and unknown flags infer value-taking from the shape of the list.

**3 rounds is enough for decode, not for prompt — see "Measure twice" below.** Then:

**Report `SUSTAINED`, not just the cross-case median.** `bench.py` prints both. The median across cases
averages `short` (19 tok) and `prefill` (48 tok) — which finish before the CPU expert pool does any
sustained work, so they measure MTP and the prologue — with the two long cases that actually exercise
it. The CPU-pinning win (+4.6%) was **invisible** in the headline and only showed up in SUSTAINED. A
metric that averages over insensitive cases will talk you out of a real optimization.

| Change | Effect here | Note |
|---|---|---|
| **MTP on** | **+23%** | see below — free to build on GSQ packs |
| **`--pipeline-windows 2`** | **+7% more, prefill 47→74 tok/s** | off by default on non-gfx12; must be asked for |
| `--pool-workers 11` | −4% | setup's generic 2-socket hint was **wrong here** |
| `STRATA_MTP_STAGE0=1` | −9% | the 0.1.44 "drafter on card 0" finding does **not** transfer to Polaris |
| `--trim-stage-weights` | −2% | no gain |
| Strata's own **calibrate** | keeps the win | chose `--pcie-frac 0.35 --spec-min-p 0.70 --pool-workers 7` |
| **GSQ-RCO draft-layer upgrade** | **+14% more** (peak 41.1) | `tools/gsq_mtp_patch.py --workers 8`, then **rebuild mtp-rt** — see below |
| **`--pool-workers 11` on the XXS endpoint** | decode **neutral** (32.5/32.3/32.8 over 15/11/15), **cold prompt +10.2%** (331.6/365.7/331.9), and it removes the startup pool warning | worker count is **endpoint-specific**: IQ3_S keeps 15 (its decode measurement); bracket it per endpoint |

**`STRATA_Q4_OPT` needs no caveat on this card.** Under `__HIPCC__`, `q4_opt_enabled()` is true only
for `rdna23_active()` (**RX 7900 XT / RX 6700 XT** only) or `q4_arch_enabled()` (`STRATA_Q4_ARCH=1`),
and `STRATA_HALO_Q4_BUILD` is not compiled in — so gfx803 already runs the unpatched reference paths.
Measured: `STRATA_Q4_OPT=0` changes nothing (27.2 → 27.2). Read `q4_opt.hpp` before benchmarking it.

**Treat setup's hardware hints as hypotheses.** It suggests `--pool-workers 11` on a 2-socket Xeon;
measured here 11 → 26.6 and calibration picked 7.

### Measure twice before believing a story

**On this box decode tok/s reproduces to ±0.1–0.4 at 3 rounds; prompt tok/s does not — it swung
41.2 → 36.3 (12%) on identical settings.** So: **decode is trustworthy at 3 rounds, prompt needs ≥5**
(or a repeated run) before any decision. Steady-state decode is memory-bound and flat; prompt
throughput depends on prefill chunking, PCIe scheduling and page-cache warmth.

This caught a real error here. An A/B appeared to show a clean trade-off — old tuning better at prompt,
new better at decode — and the explanation wrote itself ("`--pcie-frac` helps prompt, `--spec-min-p`
helps decode"). Testing the *combination* came out worse on **both** axes, which cannot happen if the
knobs are independent. Re-running all three configs in reverse order showed the prompt "advantage" was
one lucky sample. **A fully-formed sensible explanation is not evidence; a second measurement is.**

Rule of thumb: if a result is *physically implausible* (worse on both than either parent, a gain that
appears only in one ordering), distrust the measurement before theorising about the mechanism.

Rule out the hardware first: `/opt/rocm-5.7.0/bin/rocm-smi --showtemp --showclocks` (note: `rocm-smi`
is **not on sudo's `secure_path`** — use the absolute path).

### `--pipeline-windows 2`

The auto rule enables it only for **gfx12** (`#if defined(STRATA_USE_HIP)` + `decode_defaults_arch_ok()`)
— the wave64 build defines neither macro, so it stays off unless passed explicitly. It requires MTP on
with `--spec >= 2`, so **do MTP first**. The engine will warn that on two stages the drafter should sit
on the first card (`STRATA_MTP_STAGE0=1`); on gfx803 that measured **worse** — ignore the warning here.

### MTP on a GSQ-RCO pack is free

`mtp_in_file: True` — the draft layer is **blk.40 inside shard 1**, so the runtime is built locally,
**no download** (the Unsloth builds instead fetch BF16 MTP tensors from HF):

```sh
tools/qwen4_mtp_rt.py --gguf <shard1> --out <prepared>/mtp-rt-blk40 --experts native
```

Gotchas: **`--mtp` is a config key, not an arg** — `server.py` expands it to `--mtp <rt> --spec 3
--spec-min-p 0.5` at start, so `--drafter off` does **not** disable MTP, only `--mtp off` does.
`qwen4_fit.mtp_spec_k` gives K=3 on every card. It costs ~370 expert-cache slots and a little prompt
speed, and pays back far more in decode (~70% draft acceptance here).

### Upgrading the GSQ-RCO draft layer (+14%)

Packs published before 2026-12-07 carry an **earlier** draft layer in the file's last 464 MiB.
`tools/gsq_mtp_patch.py` range-fetches only that stretch and writes it in, checking the whole new file
against its pinned SHA-256. The engine must be **stopped** (it refuses while `drafter_source.in_use`).

**Always rebuild the mtp runtime afterwards.** `mtp-rt-blk40` was built from the OLD blk.40, so
skipping this makes the entire upgrade a **silent no-op**:

```bash
"$T/.venv/bin/python" tools/qwen4_mtp_rt.py --gguf <shard1> --out <prepared>/mtp-rt-blk40 --experts native
```

**Pass `--workers 8`.** `mtp_fetch.ranged()` reads sequentially when `workers <= 1` and the tool
defaults to `--workers 0`. One connection to the HF CDN managed **0.075 MB/s** here while the WiFi link
itself does ~1.3 MB/s — **per-connection throttling, not a slow link**. Parallel ranges gave
**0.47 MB/s (6x)**. This applies to *every* fetch on this box. The tool buffers the stretch in memory
and writes at the end, so **there is no resume** — killing it loses all progress.

`scripts/run_mtp_patch.sh` does the whole sequence: stop server → patch → verify hash → rebuild runtime.

### Calibration: `setup.sh --calibrate` tunes the WRONG config

It targets the install's **default** config. If an older model's config is still sitting in `terminal/`
and its files are gone, calibration dies on a missing mmproj. Archive stale configs, or call the same
tuner directly on the config you care about:

```python
sys.path.insert(0, ".../terminal"); import setup
setup.calibrate_config(pathlib.Path(".../strata-qwen4-35b-a3b-gsq-rco-iq3_s.json"))
```

**Run it under the terminal venv** — `calibrate_config()` imports `jinja2`, which system `python3`
lacks. Under system python3 it fails fast with `No module named 'jinja2'` and leaves the config
untouched, which is indistinguishable from "the defaults were already fastest" unless you check the
exit status:

```bash
.../terminal/.venv/bin/python run_calibrate.py        # NOT python3 run_calibrate.py
```

Results are cached per `hardware_key()` and tagged with the `engine_key()` they were measured on, so an
engine rebuild invalidates them — but a **model/draft-layer change does not**, so re-calibrate manually
after upgrading the draft layer (that changed `--spec-min-p 0.70 → 0.5` and dropped `--pcie-frac`).

(`scripts/run_calibrate.py` does this.) Calibration rewrites `args`/`env` but leaves
`exe`/`lib_dirs`/`gpu` alone — still, **any** setup run resets those three, so re-run
`scripts/apply_engine_config.py` after every setup or calibrate.

## CPU isolation — do it in the launcher, with a cpuset

**Ship this:** the engine's placement flags in the run config (`--pool-cores`, `--pool-workers`,
`--aux-cpus`, `--host-core sibling` — see the table below) **and** isolation enforced outside the
process. `scripts/start_strata.sh` is the canonical launcher: it creates `/sys/fs/cgroup/strata-infer` with `cpuset.cpus=0-23`, moves its
own shell into it, then `exec`s the server — so the server keeps that pid and the engine and
`strata-vision` inherit the cgroup when they fork.

**A cpuset, not just `taskset` — this is the part that matters.** A task may widen its own affinity back
out of a taskset, and Strata does exactly that with a background helper thread
(`threads outside the mask: ['…:0-47']`). Proven on this box:

| the task calls `sched_setaffinity(0-47)` | result |
|---|---|
| under `taskset -c 0-23` | **succeeds** — the mask becomes `0-47`, the task left |
| inside a cpuset of `0-23` | **silently clamped** back to `0-23` — it cannot leave |

So "the pinning stays true at OS level for the life of the process" needs a cpuset. It survives engine
restarts, engine flag drift, threads the engine never names, and covers the separate `strata-vision`
process (16 threads).

**Mask `0-23` = the first thread of every physical core.** Topology here (2x Xeon E5-2650 v4,
12c/24t each, SMT siblings are N and N+24): socket 0 = `0-11` + siblings `24-35`; socket 1 = `12-23` +
`36-47`. Excluding the siblings `24-47` is **where the gain comes from** — nothing of ours then shares a
hyperthread with a worker. Worth **+4% sustained decode (27.2 → 28.2)** and nothing on the headline.
BIOS reports ONE NUMA node, so the engine's NUMA placement does nothing at all
("left as is: one NUMA node") and the mask is the only lever.

### The engine's own pinning subsystem (measured, reverted once, re-shipped in session 4)

Strata has first-class knobs — reverted once (RESULTS 9, "simpler config"), **re-shipped in session 4**
when the ask became maximum tok/s (re-measured 28.4 vs 28.0 sustained, plus 29.1/29.4 warm on the
shipped config):

| knob | effect |
|---|---|
| `--pool-cores LIST` / `STRATA_POOL_CORES` | pin the CPU expert pool to exactly these logical CPUs, one worker per physical core. Syntax `0-7,12-19`, `2-14:2` |
| `--aux-cpus SET` / `STRATA_AUX_CPUS` | where the ~29 threads that are neither worker nor host go. **Off by default** |
| `--host-core first\|last\|sibling` | which core the spinning host thread takes |

The pool is built with `pin=true` already, but **default placement puts every worker on the first N
physical cores — all on socket 0 — and lets aux threads roam all 48 CPUs.**

**Ship both together — the mask alone is not enough.** Sustained decode by config, 5 rounds per arm,
the only metric that reproduces:

| config | n | sustained |
|---|---:|---:|
| no mask, engine default placement | 2 | 27.25 |
| mask `0-23`, engine default placement | 3 | 28.07 |
| mask + `--pool-cores 1-7,12-19 --pool-workers 15 --aux-cpus 8-11,20-23` | 4 | 28.65 |
| **mask + the above + `--host-core sibling`** | **6** | **29.00** |

So the engine-side placement is worth **+3.3% on top of the mask**, and `--host-core sibling` (the
spinning host thread moves onto the SMT sibling of core 0, freeing a whole physical core for the pool)
is the last 1.2%. Two findings that survive from the earlier, smaller-sample pass:

- **The gain is isolation, not cores.** 7 workers confined to socket 0 *tied* 15 spread across both
  sockets. Under NPS0 interleaving every socket sees 50% remote pages either way, and at 94-98%
  expert-cache hit the pool is barely loaded.
- **`--aux-cpus` without an OS mask made prompt *worse*** (34.5 vs 37.9) — aux threads landed on the
  siblings of worker cores and stole execution units. Confining them is only safe once the siblings are
  out of the mask.

### Also measured and rejected (do not re-try)

| lever | sustained | verdict |
|---|---:|---|
| `STRATA_HC_Q8=1` (HC planes as Q8_0; upstream +2.5-4% RDNA4, +9% Strix Halo) | 27.2 | **no win on Polaris** — halves the bytes, and bytes are not the limit (RESULTS 26) |
| `STRATA_HC_SPLIT=0` (the plain HC read, no cp.async staging) | 26.6 | **worse** — the staged read is right even on a card with no copy engine |
| `STRATA_HC_PERSIST=1` | — | refuses at init: "written for 32-lane waves (this card runs 64)". A port, not a knob |
| `STRATA_GFX906_ATTN_QUERY_SWIZZLE=1` | — | **no-op today**: the kernel is compiled in, the runtime arch-name check says "gfx906". Widen `qsa_decode_attn.cu:965` first |
| `--pool-workers 8` (the calibrator's decode pick) | 28.8 | **neutral** vs 15 (28.9/29.8) and −0.3% cold prompt — the old "prompt halved" objection was the cache artifact |
| `--prefill 8192` | 28.9 | no change, prompt unchanged too |
| move the amdgpu MSI IRQs off cpu28/29 → cpu46/47 | 29.1 vs 29.2 | **no difference** |
| `governor=performance` + `scaling_min_freq=2.9G` + C3 off | 28.6 | no gain |

The IRQ case is instructive: the kernel had put **both GPU interrupts on cpu28/cpu29, which are the SMT
siblings of cpu4 and cpu5 — two of the seven worker cores** (siblings are N and N+24). Real contention
in principle, 1.5k/s × a few µs ≈ 0.5% of one core, unmeasurable in practice. Kept anyway: free and
principled. **`[ -w /proc/irq/N/smp_affinity_list ]` is always false unprivileged** — it silently
disabled that launcher block; gate on `-e` and let sudo fail loudly.

### Verify from /proc, never from the flag list

```bash
./start_strata.sh --verify          # or: python3 ab.py --show-affinity
```

Two traps, both hit for real:

- `/proc/<engine>/status` shows the **main thread's** mask, which the engine re-pins to the host core —
  it reads `0` even when isolation is perfect. Check the never-repinned `server.py` parent, and the
  cgroup line; the real proof is **"any thread of ours outside 0-23? none"**.
- `/proc/<pid>/cgroup` is formatted `0::/path`, so `sed 's/^:://'` does **not** strip it — use
  `sed 's/^[0-9]*:://'`. A check that cannot succeed will report failure on a working setup.
- Likewise `chown $USER ...` **inside `sudo bash -c`** expands `$USER` to **root** and delegates nothing.

### CPU levers that looked promising and were measured to nothing

- **IRQ affinity.** `irqbalance` is **inactive** on this box, so moves would stick — but the rate on the
  inference cores is only **139/s** (USB `xhci_hcd`). The GPU MSI interrupts (1190/s + 511/s, the ones
  that would matter) already land on cpu28/29, outside the mask. **Cumulative `/proc/interrupts` counts
  mislead**: 12.2M on one core looks alarming until you divide by 10.5 h of uptime. Always measure a
  **rate during a real generation**.
- **Frequency / idle state.** `governor=schedutil` (1.2–2.9 GHz) with C1E (10 µs) and C3 (40 µs) enabled.
  `performance` + `scaling_min_freq=2900000` + C3 off on the inference cores: **no gain** (28.6 vs 28.55).
  Reverted — do not keep a change that "should" help but measures flat; it costs heat and power.
  `scripts/cpu_freq_pin.sh apply|revert|show` (touches 0-23 only, so the desktop is untouched).

### The engine's process name is `strata-host`

`comm` is **`strata-host`**, not `strata` — `pkill -x strata` matches **nothing**. Use
`pkill -x strata-host`. (Killing `server.py` does tear the child down, so this stays invisible until an
orphan holds 8 GB of VRAM.)

## Polaris build gotchas (found the hard way)

### ROCm 5.7's clang cannot find C++ headers when gcc-14 runtime is present but `libstdc++-14-dev` is not

**Symptom** — every HIP compile dies on:

```
/opt/rocm-5.7.0/llvm/lib/clang/17.0.0/include/cuda_wrappers/cmath:27:15:
  fatal error: 'cmath' file not found
```

**Cause.** ROCm's clang picks the **newest** GCC install it can see. Pop!_OS 24.04 ships `gcc-14` +
`libgcc-14-dev` (so `/usr/lib/gcc/x86_64-linux-gnu/14/` exists) but only **`libstdc++-13-dev`** —
there is **no `/usr/include/c++/14`**. clang resolves its C++ include directory to that missing path.

**Fix (no system change).** Pin clang to the GCC whose C++ headers really exist, via a config file
next to the binary (clang reads `<binary-name>.cfg` from its own directory):

```sh
for b in clang clang++ clang-17; do
  printf '# Pin clang to the GCC whose C++ headers exist.\n--gcc-install-dir=/usr/lib/gcc/x86_64-linux-gnu/13\n' \
    | sudo tee /opt/rocm-5.7.0/llvm/bin/$b.cfg
  sudo chmod 644 /opt/rocm-5.7.0/llvm/bin/$b.cfg
done
```

**This clang reads the `.cfg` as a plain argument list, NOT the LLVM section grammar.** Both
`*: [ --flag ]` and `[ --flag ]` fail — clang takes `*:` and `[...]` literally as filenames.
One flag per line; `#` comments are fine. (`--gcc-toolchain=/usr` does **not** work; only
`--gcc-install-dir` does.) `apt install libstdc++-14-dev` is the alternative, at the cost of a
system change.

### `rocsparse` is mandatory and easy to omit from a hand-built manifest

`libhipblas.so.1` has **`NEEDED librocsparse.so.0`**, and it is *not* a `Depends:` of the `hipblas`
deb. `01_install_rocm57.sh` step 7 catches exactly this with a full `ldd` sweep over
`/opt/rocm-5.7.0/lib/*.so*` — keep that check.

### Prove ROCm sees Polaris before building anything

```sh
LD_LIBRARY_PATH=/opt/rocm-5.7.0/lib /opt/rocm-5.7.0/bin/rocminfo | grep -E 'gfx803|Marketing'
# expect per card: Name: gfx803 / Marketing Name: AMD Radeon RX 580 Series
```

### The engine's own compile line confirms the gfx803 path

```
-DSTRATA_HIP_ARCHS="gfx803"   --offload-arch=gfx803   -DSTRATA_USE_HIP=1
-I <repo>/engine/include/strata/hip_compat          <- the chrono_io/<format> shim, must be present
-include <repo>/engine/include/strata/hip_compat/cuda_runtime.h
```

Critically: **`-DSTRATA_HIP_DPP` must be ABSENT on gfx803** — the engine's DPP variants need gfx10-only
`v_permlanex16`/DPP16. Its absence is the proof that the portable wave-shuffle kernels are being compiled
instead of those variants. (Do **not** conclude from this that Polaris lacks DPP: `v_mov_b32_dpp` with
`row_shl`/`row_shr`/`row_ror`/`row_mirror`/`row_bcast` are gfx803; `row_bfly` is **not** — see the note
above and `strata-kernel-knowledge/KERNEL-FLOW.md` §6.4 for the 2026-12-18 compiler matrix.)

### Build time reality

`[145/151] src/kernels/cuda/iq_kernels.cu` alone ran **>13 min single-threaded** at ~1.6 GB RSS
(`-O3` + `-amdgpu-early-inline-all` across the IQ quant templates). The docs' "10-20 minutes" is the
optimistic end — budget 30-45 min. Before killing a job that looks stuck, check
`ps -eo pcpu,etime,comm | grep clang` for a busy compiler.

## Expected runtime behaviour on Polaris

```
[ink-hip] DFlash 2: needs a wave32 GPU (RDNA): no drafter
```

**This line comes from the Inkling2 backend, not from the engine we build.** The q4_lite/wave64 engine
has DFlash2 **compiled in and linked** (`STRATA_HAVE_DFLASH2=1`, 123 df2 symbols, `df2_select_tree_kernel`
included), and since `6f7944aeb` (which fixed a head check comparing an *allocation* with a row *stride* —
our own 4 KiB tail) **it runs on gfx803**: CLI and serve, zero faults, 144 drafting rounds. It is still
**not shipped**, on two independent grounds: it drafts **worse** than the MTP (1.38–1.41 tokens/round vs
1.79–1.86, no accepted token in 69% of rounds vs 43%, and a 2–4× costlier drafting round), and it
turns `--pipeline-windows 2` **off** (it drafts from the finished window's taps on every stage). The
old "DFlash2 needs wave32" anchor in the project's notes was about the Inkling2 backend; do not quote
it as a hardware limit of this engine. (`drafting.py:973 qwen4_arch_ok()` knows only NVIDIA sm_75+ and
Intel SYCL, so the *launcher* silently maps an explicit `--draft dflash2` to `mtp`; the flags are
absent from `/proc/<pid>/cmdline`.)

Also: no WMMA, no dot4/dot8 (compiler-verified). DPP row ops *do* exist on gfx803 (`v_mov_b32_dpp`
row_shl/row_shr, `v_perm_b32`, `ds_swizzle`, `s_memtime`/`s_memrealtime`); the engine's `STRATA_HIP_DPP`
path is off because *it* uses gfx10-only `v_permlanex16`, which is a different statement.

### The zero-warning startup (2026-12-18)

The live XXS endpoint logs **0 warnings, 0 errors, 0 GPU faults**. Two startup warnings were false
positives and are removed with supported settings — keep them:

| warning | fix | why it is true |
|---|---|---|
| `--max-context 524288 is past the model's trained context of 262144` | add `--yarn-orig-ctx 1048576` | the 262144 is the family default when the GGUF has no `rope.original_context_length`; this file declares `context_length = 1,048,576`, and 512k is needle-verified at 150/300/470k. Under `type=none` the engine resets the scaling config after reading the value, so the flag changes only the warning's comparison — the rotation is unchanged |
| `15 CPU expert workers … Recommended: --pool-workers 11` | `--pool-workers 11` (XXS only) | measured: decode neutral (32.5/32.3/32.8 over 15/11/15), cold prompt **+10.2%** (331.6/365.7/331.9). IQ3_S keeps 15 |

Grepping the log: `default` contains `fault`, and `armed by default` contains `fail` — use `WARNING`,
`warning:`, `error:`, `Memory access fault`, `HSA_STATUS_ERROR`. Full detail:
`strata-kernel-knowledge/ENGINE-HEALTH.md`.

Verify the build stamp afterwards — `BUILD.json` beside the engine should read
`"backend": "hip", "archs": ["gfx803"], "rocm": "5.7"`.

## GPU sanity checks (no ROCm needed)

KFD already enumerates Polaris via the in-kernel `amdgpu` driver — **no DKMS required**:

```sh
ls /sys/devices/virtual/kfd/kfd/topology/nodes/
for n in /sys/devices/virtual/kfd/kfd/topology/nodes/*/properties; do grep -E '^(simd_count|vendor_id|device_id)' $n; done
python3 -c "import os; fd=os.open('/dev/kfd',os.O_RDWR); print('kfd ok'); os.close(fd)"
```

Healthy values for an RX 580: `vendor_id 4098` (0x1002), `device_id 26591` (0x67DF = Polaris 20 XT),
`simd_count 144`. Node 0 is the CPU/fake node (`simd_count 0`). The user must be in group `render`.

NVIDIA is **absent** on this box (no device, no module, no `/dev/nvidia*`; only the `nvtop` TUI).

## The test model and its fit problem

`$HOME/inference/models/ISTA-DASLab/Qwen3.8-Flash-Next-GSQ-RCO-GGUF`
— `general.architecture = qwen4exp`, IQ3_S (`file_type 26`), 2 shards (54.8 + 28.8 GB), 262K context,
48 layers, **512 experts / 10 active**, hybrid SSM + hyper-connections + sparse indexer (`top_k 2048`) + PLE.
Strata's **default geometry is `flash_next`**, so this model is the engine's primary target.

⚠️ **`docs/MODELS.md` says IQ3_S needs 50 GB of experts in RAM + ~10 GB.** This box has **31 GB RAM +
2x8 GB VRAM**. Consequences:

- Expect `--low-ram` mode (source checkouts force it with `--low-ram on|off`; `strata launch` has no
  such flag), with most experts streamed from SSD → **very low tok/s**.
- Shard 2 (28.8 GB) is a lookup table that stays on SSD by design.
- Vision runs on the **CPU** (card < 24 GB) — pass `--vision cpu`, or `--vision off` to save RAM.
- Realistic speed tiers for 32 GB RAM + 12–16 GB GPU is the **Coder** pack (23 GB experts).
- Reference point from the PR: an RX 570 (4 GB VRAM, 47 GB RAM) got **7.10 tok/s** on the much smaller
  Inkling-2-Mini IQ3_S — 3.7x llama.cpp CPU, 3.8x llama.cpp Vulkan on the same file.

Do not report a slow IQ3_S run as a failure of gfx803 support; report it as a memory-tier result and
say which tier the box is actually in.

## Running it

```bash
ssh "$STRATA_HOST"
cd $WORK && ./strata.sh          # start (foreground, Ctrl-C stops)
cd $WORK && ./strata.sh shared   # 2 engine slots: +15% total throughput
cd $WORK && ./strata.sh status   # up? which mask? which cgroup?
cd $WORK && ./strata.sh stop
# ready in ~2 min -> http://127.0.0.1:8080/v1  model id: qwen4-35b-a3b-gsq-rco-iq3_s
```

`strata.sh` is the entry point: it sets the ROCm 5.7 paths, creates and joins the cpuset, parks the GPU
IRQs and `exec`s the server under `taskset`. Everything else (model, engine binary, tuning flags) lives
in `strata-qwen4-35b-a3b-gsq-rco-iq3_s.json`. `start_strata.sh` is the same thing with `--verify` and
`--no-pin` for experiments — use it when A/B-ing, not day to day.

**There are two endpoints and only one runs at a time** (8 GB a card does not fit two):

```bash
# the shipped IQ3_S (the launcher default, 262144 ctx, text-only)
./strata.sh
# the Q3_K_XXS endpoint (524288 ctx, vision) — +14.2% decode, bracketed, quality not established
CFG=strata-qwen4-35b-a3b-gsq-rco-q3_k_xxs.json ./strata.sh
```

The model id follows the config (`qwen4-35b-a3b-gsq-rco-iq3_s` / `...-q3_k_xxs`); `/v1/models` is the
truth about which one is live.

## One card on this build — **cap the lookup window at 8**

One RX 580 is supported — **one GPU is a measured, shipped configuration** (RESULTS 44, session 15), with
one config line. The default 12-token suffix window makes the single-stage start **hang** in
`capture_all()` → `capture_commit()`: one stage holds all 40 layers, the GPU sits at 100% and the log stops
after `captured the 12-token window` (reproduced with and without `--pipeline-windows 2`, with
`--pcie-frac 1`, and **re-confirmed on engine 0.1.84**: the 12-token window captures in 65.6 ms and the
start then never returns — "still starting (187 s)", `/v1/models` silent, GPU 100%). Add:

```json
"gpu": [0],                     // or [1]
"layer_split": "auto",          // inert on one GPU
"args": [ … , "--lookup-max-t", "8", "--yarn-orig-ctx", "1048576", "--pool-workers", "11" ]
```

With windows 1,2,3,4,5,8 the default **batched** commit is fine. `STRATA_COMMIT_BATCH=0` is **not** the
fix: it completes startup but the per-layer commit then refuses any window past 8 tokens
(`verify commit: windows past 8 tokens (--lookup-max-t) need the batched GDN commit`). The two extra flags
are what keep the one-card endpoint **warning-free** like the two-card one (pool warning + 512k warning,
three times each otherwise — D-021's settings apply to one card too).

**Derive it, don't hand-edit it:** `tools/make_1card_config.py --config <two-card cfg> --gpu 0` writes a
config with all three flags, drops the two-stage `--pipeline-windows`, points `log` at the new file and
prints every change (`--check <cfg>` validates a hand-made one). `08_verify_one_card.sh` runs the whole
proof — derive, start through the launcher, `q4_check 4/4`, then **restore the two-card endpoint**;
`--dry-run` is an audit gate, so the recipe cannot rot.

Working single-card configs live beside the shipped one:
`strata-qwen4-35b-a3b-gsq-rco-q3_k_xxs.1card.json` (gpu `[0]`) and `.1cardB.json` (gpu `[1]`).

**The config's `gpu` key is the knob — not `HIP_VISIBLE_DEVICES`.** The launcher derives
`HIP_VISIBLE_DEVICES` for the engine from the config (`serve/qwen4_kind.py:161`, `server.hip_visible`), so
exporting it yourself is overwritten (`gpu [0,1]` put `HIP_VISIBLE_DEVICES=0,1` into the child env even with
`HIP_VISIBLE_DEVICES=0` in the shell). With `gpu [0]` the engine comes up with **one enumerated device** —
verified: `HIP_VISIBLE_DEVICES=0` in `/proc/<engine>/environ`, **zero** `CUDA1` lines in the log, the other
card idle at 150 MB, ready in 32 s, 0 warnings, `q4_check` 4/4. A one-GPU box is therefore covered at the
runtime level too, not merely by "only card 0 is used".

**Measured on each card ALONE on engine 0.1.84** (the current engine; the older 0.1.79 numbers were
26.7–34.2 tok/s / 225 tok/s @10.5k):

| | card 0 | card 1 (the Main stage, Gen1 link) | two cards |
|---|---|---|---|
| start / warnings | 32 s / **0** | 32 s / **0** | — / 0 |
| `q4_check` / battery | **4/4** / **14/14** | **4/4** / **14/14** | 4/4 / 14/14 |
| sustained decode | **31.2** | **31.1** | 32.2 |
| headline | 32.7 | 32.8 | 35.8 |
| cold prefill @20.3k | **222.3** | **220.4** | ~365 |
| cold prefill @91.9k | **213.1** | — | 375.9 |
| expert cache | 2881/10240 (28.1%), **85.8% hit** | 2871/10240 (28.0%), **85.9% hit** | 5231, 99.9% |
| VRAM free / other card idle | 774 MiB / 160 MB | 774 MiB / 435 MB | 792+894 MiB |

Decode barely moves (−3%, inside the ±0.7 floor) because it is acceptance/latency-bound and 85.9% of the
expert lookups still come from VRAM (0.6% of routed experts cross PCIe); **prefill halves**, because it is
compute-bound on the card. The two cards are **interchangeable** — card 1's permanent Gen1 link (D-012)
costs nothing measurable. Two cards remain the default because prefill and the fast tail are better.

## Context size: `context_length` is NOT the trained context

The GGUF field `qwen4exp.context_length` (1048576 here) is the **KV capacity**, not what the model was
trained on. Ask the engine instead — it warns when you pass `--max-context` past the trained length:

```
WARNING: --max-context 524288 is past the model's trained context of 262144 and no rope scaling is
active ... To extend the context: --rope-scaling yarn --rope-scale 2 (what setup writes above 262144)
```

**`setup.sh` writes those yarn flags automatically above 262144; a hand-edited run config does not have
them.** So a big context on a hand-built config silently runs pure extrapolation.

Cost on this box — **context is a host-RAM decision, not a VRAM one**, because `--kv-resident` keeps a
fixed window resident and streams the rest from pinned RAM:

| `--max-context` | KV pinned RAM | RAM avail | VRAM |
|---|---:|---:|---|
| 131072 | 0.64 GiB | 8.5 GiB | unchanged |
| **262144 (shipped)** | **1.29 GiB** | **7.3 GiB** | unchanged |
| 524288 | 2.58 GiB | 4.7 GiB | unchanged |

Throughput was identical across all three (sustained 28.1–28.4). **Shipped 262144**: double the old
context, exactly the trained length, so no YaRN and no extrapolation. YaRN applies a magnitude
correction (1.069315 at factor 2) to cos/sin at *every* position, so it perturbs short contexts too —
do not enable it just to raise the ceiling.

## Throughput levers: what is left and what is closed

| lever | verdict |
|---|---|
| `--batch 2` / `server.py --parallel 2` | **+15% aggregate** with 2 concurrent requests (30.6 vs 26.7 tok/s), **−13% on a lone request**. Without it, concurrency gains **nothing** (98% - requests just queue). `--batch-groups 2` adds nothing over plain `--batch 2` |
| `--kv-resident` | **dead lever here.** Shrinking 16384 → 4096 drops KV VRAM hit 99.6% → 89% with no decode change, because the **expert cache is already at 99.7%** and freed VRAM has nothing left to buy |
| `--prefill 8192` | no change (28.9 vs 29.0) |
| GPU IRQ placement | no difference (29.1 vs 29.2) |
| governor / C-states | no gain |

**`--kv-resident` cannot be measured with the standard benchmark.** Its help says "min 20480" but that is
**stale** — `engine/src/core/layer.cpp:814` lowered the floor to **4096**. More importantly the standard
cases top out at 2232 tokens, which fits inside any window, so the streaming path never runs and every
arm reports 99%+ KV VRAM hit. Use `bench.py --cases long` (8k / 14k cells, 400 tokens of decode) or you
are benchmarking nothing. `ab.py` passes `--cases` through.

**Concurrency must be measured as AGGREGATE tok/s** — `scripts/bench_concurrent.py --n 1,2,4`. Per-request
tok/s always falls with n and that alone means nothing; if aggregate is flat, the GPUs are saturated and
the extra slot only adds latency.

## GPU power + the card-1 PCIe curiosity (session 4)

- **Card 1 (`04:00.0`, the Main stage) runs its PCIe link at 2.5GT/s (Gen1) x16 permanently** — idle
  and under load — while card 0 runs 8GT/s x16. `power_dpm_force_performance_level=high` does NOT
  move the PCIe domain. Quantified harmless (29.1 sustained with Gen1); not worth a reboot to chase.
- **`power_dpm_force_performance_level=high` on both cards is still worth ~+0.5 sustained** — two
  interleaved 5-round pairs: 29.4/29.0 vs auto 28.9/28.4. Mechanism: sclk/mclk held max between
  decode bursts. Shipped in both launchers; `STRATA_GPU_POWER=auto ./strata.sh` reverts; costs idle
  power. `rocm-smi` power readout is unsupported on this card — measure with bench.py, not rocm-smi.
- Clocks under load are already at the top bin (sclk 1250/1240, mclk 2200) — no clock headroom.
- **`STRATA_SPLIT_CPU_SHARE`** (the CPU prefill share the engine arms by default on two-card splits,
  "not measured on HIP" upstream): measured ON (default) beats OFF here — 29.4/40.1 vs 29.0/38.6.
  Leave the default.

## The spec knobs on GGUF builds — read this before any spec A/B

`serve/qwen4_kind.py` **strips `--spec` and `--spec-min-p` from the config's `args`** on GGUF builds
and re-appends them from the `qwen4_mtp_spec` key (int) and the hardcoded `GGUF_SPEC_MIN_P = "0.5"`. So:

- `ab.py --set "--spec 4"` is a **silent no-op** — set the `qwen4_mtp_spec` key instead (edit the JSON).
- `--spec-min-p` is not tunable via config on GGUF builds at all.
- Measured: `qwen4_mtp_spec: 4` **loses** (26.2 vs 28.0 sustained; draft acceptance 63% -> 53%). K=3 is right.
- `--pipeline-windows` is hard-clamped to max 2 (`generate.cpp:4344`) — never test 3.
- `--lookup-chain 2` measured neutral here (28.0 vs 28.0) — left out.
- ab.py traps: `--unset "--flag"` fails for a bare flag (use `--unset=--flag`); `./ab.py` lost its
  exec bit on the remote once — `python3 ab.py` is the robust spelling.

### Session 7: min-p is NOT in the args at all — and neither is the config's value

`serve/qwen4_kind.py:301-340` strips `--mtp/--spec/--spec-min-p/--batch-mtp` and re-appends
`qwen4_family.gguf_spec_args()`, which returns `["--spec", K, "--spec-min-p", GGUF_SPEC_MIN_P]` with
**`GGUF_SPEC_MIN_P = "0.5"` hardcoded at `terminal/strata_control/qwen4_family.py:1314`**. So:

- writing `--spec-min-p 0.7` in the run config is **decorative** — three published A/Bs (RESULTS 5, 20,
  21) were null tests because of this;
- to set it for real: patch that constant (a terminal/ Python file — **not** in the engine patch series,
  so a `git checkout` of `terminal/` silently reverts it), **or** send it per request without a restart:
  `sampling: {"strata_tune": {"spec_min_p": 0.7}}` (server.py:1634 → engine generate.cpp:20804). That is
  how the engine's own calibrator sweeps it, which is why the calibrator's numbers were valid;
- **verify from `/proc/<strata-host>/cmdline`, never from the config** — the same rule the project already
  has for CPU affinity now applies to engine args. `--spec`, `--spec-min-p`, `--mtp`, `--batch-mtp`,
  `--vision`, `--layer-split` are all rewritten by server.py.

### Session 7: `bench.py`'s "prompt t/s" is a prefix-cache artifact — use `bench_prompt.py`

`bench.py` reads the engine's `prompt N tokens = X reused + Y read in Z ms (R tok/s)` line, and its
`prefill` case sends the **same** 2232-token text every round. From round 2 that line is
`2228 reused + 4 read in 106 ms (37.6 tok/s)` — it is timing the read of **four tokens**. Consequences:

| | the artifact said | the truth (cold, `scripts/bench_prompt.py`) |
|---|---|---|
| prompt throughput | ~40 tok/s | **184 @2.2k, 277 @9.8k, 340 @20.3k tokens** |
| reproducibility | "±12%, needs ≥5 rounds" | **±0.1%** (339.4/339.5/339.9) |
| bottleneck | storage / page cache | compute — `/proc/<pid>/io` moved **1.2 MB/s** over a 60 s prefill |

Anything prompt-side must be measured with distinct prompts (the tool prefixes a nonce and reports only
`0 reused` lines). This one artifact caused a real wrong decision: RESULTS 20 rejected the calibrator's
`--pool-workers 8` because "the prompt halved (16.1 vs 41.2)" — re-measured, workers 8 costs **0.3%**.

### Session 7: the engine's own instruments that nobody was using

- **`STRATA_VERIFY_NODES=1`** prints the captured window graph's node count per T. On this box:
  **1072 nodes (Main stage: 17 layers + head + drafter), 813 (stage 0: 23 layers), +31 nodes from T=1→5.**
  Against 55.6 ms of GPU-reach wait the measured kernels sum to ~20-30 ms, so **the residual is per-node
  latency/dispatch, not bytes** — aim fusion at node count. The per-node *names* need
  `#if defined(STRATA_USE_HIP)` at `core/verify.cpp:4427` widened (our build does not define that macro),
  so today you get counts only.
- The engine **announces its own path decisions** at startup — grep the run log for `strata hc:`,
  `attn-query-swizzle:`, `off here`. That is how `STRATA_HC_PERSIST` (refuses: "written for 32-lane
  waves") and the swizzle no-op were found, in seconds, with no rebuild.

### Session 7: the wave64 backend is excluded from upstream's AMD optimizations by *namespace*

Our build defines `__HIPCC__` + `STRATA_HIP_GFX906`, forces `STRATA_ENABLE_CUDA=ON`, and does **not**
define `STRATA_USE_HIP`. In `engine/src`: **509 sites test `defined(STRATA_USE_HIP)`**, 182 test
`STRATA_HIP_GFX906`. Before assuming a feature is unavailable on Polaris, check *which* gate blocks it:

| feature | gate | really hardware-blocked? |
|---|---|---|
| `STRATA_GFX906_ATTN_QUERY_SWIZZLE` / `_REDUCE12` (INT8 batched attention; `docs/AMD_HIP.md` says "compiled only into this build") | `qsa_decode_attn.cu:965` `gfx_arch_is(gcnArchName,"gfx906") && warpSize==64` | **no** — `nm` shows `attn_chunk_kernelILi1ELb0ELb1ELb1EE` in our gfx803 object; we fail a *string compare* |
| `STRATA_VERIFY_HGL` (launch the graph from a helper thread so the host can serve CPU doorbells) | `verify.cpp:4-6`: `#if !defined(STRATA_HIP_GFX906)` | no — disabled for our backend by name |
| `STRATA_FUSE_HITS`, `STRATA_ONE_TOKEN_COMMIT`, the node-name listing | `#if defined(STRATA_USE_HIP)` | no |
| `STRATA_HC_PERSIST`, megakernel GDN | `warpSize != 32` | yes (HC_PERSIST's barrier also wants `s_memrealtime`, gfx9+) |

Do **not** flip `STRATA_USE_HIP` globally (509 sites). Widen the one predicate you care about, behind a
patch in `artifacts/`, and measure.

## Two cards, one bottleneck: `--layer-split` and why `auto` is wrong here (session 7b, +7.9% headline)

With **`--pipeline-windows 2`** the two stages run *different windows at the same time*, so decode
throughput is bounded by the **slower stage, not by the sum of them**. `layer_split: "auto"` put the
boundary at layer 23 and left the box badly unbalanced:

```
STRATA_SPLIT_TIMING=1  (free, prints per request - run this before touching the split)
stage 0: wait for the GPU 30.22 ms/window     <- CUDA0, layers 0-22
stage 1: wait for the GPU 24.99 ms/window     <- CUDA1, layers 23-39 + the head + the drafter
```

`--layer-split K` sets **K = the FIRST LAYER of the later GPU** (not a layer count!), and on a GGUF build
it comes from the **config key `layer_split`**, not from `args` — `ab.py --set "--layer-split 21"` edits
an arg that server.py then overrides with the key. Moving the boundary to 21 flattened the stages
(27.8 / 26.4) and gave **+3.6% sustained / +7.9% headline**, with expert residency unchanged (81%).
`scripts/ab_split.sh` does the sweep with a control arm first AND last.

**Do not trust the calibrator's split sweep on this box**: it judges the prompt metric, which is a
prefix-cache artifact (above), and it reported "no winner" while 8% sat on the table.

## What a decode window is actually made of (the census — read before optimising a kernel)

`STRATA_VERIFY_NODES=2` now prints kernel names in our build (the gate is widened in commit
`04d80e04c`). A 1-token window on stage 0 = **988 nodes**:

| share | what |
|---:|---|
| 18.8% | plumbing: `wait_flag_ge_kernel` ×63, `doorbell_publish` ×21, `copy_*_from_mapped` ×55, `rebase_ptrs`, `fetch_blobs` |
| 17.0% | the HC chain: `gr_norm_split` + `gr_down_staged` + `gr_up_fast` + `swiglu_entries`, ×42 each |
| 14.9% | activation quantize: `native_quantize_q8_1` ×63 + `quantize_q8_1` ×63 + `native_swiglu_quantize_q8_1` ×21 |
| 13.3% | dense MMVQ (Q8_0 ×78, Q5_K ×30, Q6_K ×8, Q4_K ×8, IQ4_XS ×7) |
| **7.7%** | **the expert GEMVs: `native_gu_lds_kernel<18\|21\|22,1,true>`, `native_down_lds_kernel<21,256,...>`** |
| 5.5% / 4.9% / 4.4% | BF16 GEMV / GDN / attn+rope+norm |

Two things this settles:

1. **`gu_pair_kernel` / `down_pair_kernel` / `down_quad_kernel` appear ZERO times in the captured window
   graphs.** The MoE path decode really runs is the **LDS family in `iq_kernels.cu`**. Any kernel work on
   the s2_expert_grouped pair/quad kernels is work on a path this box barely takes (the CPU-pool / miss
   tier) — which is why phase 1's +60% standalone moved end-to-end throughput by ~1%. Redo the analysis
   against `native_down_lds_kernel<21,256,false,false,false>`.
2. **~50% of the window is plumbing + quantize + the HC chain, not matmul.** Fuse for *node count*.
   `STRATA_HC_PERSIST` (a wave64 port) is now justified by 168 nodes → 42, not by bytes (the bytes were
   measured to not matter, RESULTS 26).

## Noise floor: ship only from an interleaved pair (session 7b)

Single arms on this box scatter **±1.0 tok/s**, not the ±0.4 recorded earlier — that figure came from
repeating the *same* config, not from comparing arms. Concretely: `STRATA_COPY_HIP_PRIO=1` measured
**+2.05** in a 2-round screen and **no effect** in an interleaved 3-round pair (off 28.5/29.4 vs on
27.4/29.6). Also: the first arm of a session reads ~1 tok/s low (warming), so **run the control first
AND last** and judge against the later one. A screen is still worth 45 min — it closes levers fast — but
it never ships anything by itself.

## Measured and closed in session 7b (add to the do-not-re-try list)

| lever | result |
|---|---|
| `STRATA_ATTN_LANECELL=1` | **23.9 vs 28.4 — a 16% loss** |
| `STRATA_COPY_HIP_PRIO=1` | no effect (see above) |
| `STRATA_GU_NT512=1` | neutral, even though `iq_kernels.cu:6940` writes it for "n_embd 2048 model (Qwen4-35B-A3B's ... GGUFs)" |
| `STRATA_QFUSE_HC=1`, `STRATA_L2_PF=1`, `STRATA_VERIFY_QDEDUP=1` | neutral |
| HGL (`STRATA_VERIFY_HGL` guard removed + `STRATA_VERIFY_ASYNC_LAUNCH=1`) | **compiles and runs correctly on the wave64 backend** (a fact — nobody upstream builds it), but −0.7 sustained. Not shipped |
| `STRATA_GFX906_ATTN_REDUCE12=1` on top of the swizzle | no gain over the swizzle alone |
| `STRATA_SPEC_DEPTH=1` | prints `0/0 0/0 0/0 0/0 0/0` on this build — the counters never fill here; find why before relying on it |
| `STRATA_SPEC_TRACE=<file>` | no file created in serve mode with our args — check the condition at `generate.cpp:23808` |

## Profiling a running engine (the gfx803 story)

- **ROCm 5.7's rocprofiler is broken for gfx803** — v2 dies at init (`ImportMetrics: bad block name
  'GRBM', GFXIP is not supported`), v1 collects nothing. Patching a `<gfx803 base="gfx8">` alias into
  `rocprofiler/lib/{gfx_metrics,metrics}.xml` does not help (`.orig`s kept). Installed by deb
  extraction: `rocprofiler`, `rocprofiler-dev`, `hsa-amd-aqlprofile`, `roctracer`+`-dev`.
- **Use the engine's own profiler instead**: `STRATA_DECODE_TIMING=1` with `--serve` prints the full
  window breakdown (GPU-reach wait / per-layer host / CPU experts / VRAM hits / PCIe / draft host
  time) per request into the engine log. `STRATA_VERIFY_PROFILE=1` hangs the prompt path on this
  build — do not combine them. It costs ~10% decode while on; remove afterwards.
- See RESULTS 13 for the measured window breakdown and the kernel-headroom analysis (GPU verify
  runs at ~15 GB/s effective of ~210 GB/s peak → 2–3x decode headroom for better Polaris kernels).
- **Kernel workbench**: `artifacts/bench_moe.cu` — the MoE hit-path kernels extracted verbatim
  (q4_lite blob layout) + variants, hipEvent-timed on the real hardware. First win shipped:
  `down_quad_kernel` (commit `1bce5f170`, +60% on the down projection — `down_pair_kernel` idles
  lanes 16..31 whenever FF/32 < 32). RESULTS 14 has the numbers; the gu kernel measured 116 GB/s
  and is fine as-is (per-pair warps are the right shape; fewer, fatter warps lose).

## Upstream

Real upstream is **`https://github.com/Niko1221/Strata.git`**; `github.com/functora/Strata` is the fork
holding the PR #8648 `gfx803` branch and **its `main` is older than what we merged** — patching against
it gives false "does not apply" results. The `upstream` remote config was lost and recovered from the
reflog (`git reflog show --all | grep fetch`).

The wave64 link breakage is **still present on current upstream main** and both patches apply cleanly to
it: `artifacts/upstream-issue.md` (paste-ready), `artifacts/upstream-wave64-linkfix.patch` (16 lines),
`artifacts/gfx803-wave64-port.patch` (full port). No `gh` CLI and no GitHub credentials on the box, so
filing needs a human.

Setup flags that matter on this box: `--gguf-dir <folder with the shards>` (uses existing files, no
re-download), `--gpus all`, `--vision cpu`, `--low-ram auto`, **`--mtp off --drafter off`** (no drafter
is possible on gfx803 and it frees ~1 GB VRAM; note `--drafter off` alone does *not* stop the 5.21 GB
MTP download — `--mtp off` does), `--yes --no-start`, and `--check` for a dry run of the fit table.

## Remote-work mechanics

```sh
ssh "$STRATA_HOST"                                   # passwordless
printf '%s\n' "$SUDO_PASS" | sudo -S -p '' <cmd>   # sudo, password from the environment (never in a file)
export PATH="$PATH:/sbin:/usr/sbin"         # /sbin is NOT on the non-interactive ssh PATH
```

Long jobs: `nohup bash -c '...' >log 2>&1 &` then poll the log. Never block on a 50-minute download.
`bash -set` is a trap — it parses as `-s -e -t` and `-t` exits immediately, silently discarding a
heredoc script. Use `bash -s`.

**`pkill -f` matches your own command line.** `pkill -f "serve/server.py"` and
`pkill -f gsq_mtp_patch` each killed the ssh session that ran them — and once killed a download
mid-flight, losing 23% of it. Use the bracket trick (`pkill -f "serve/[s]erver.py"`) or put the work
in a script file and run that. Same reason: **heredocs over ssh are fragile** — write a commit message
to a file and `git commit -F <file>`.

Network: `repo.radeon.com` is ~0.4 MB/s and **link-limited** (parallel streams do not help), but the
**HuggingFace CDN throttles per connection** — one stream got 0.075 MB/s where 8 got 0.47 MB/s on the
same WiFi. So: never parallelise radeon fetches, **always** parallelise HF fetches (`--workers 8`).

## Cleanup discipline

Before deleting anything under `$HOME/inference`: `git status` every repo, salvage uncommitted
work (`git diff` + targeted `tar`) to `$HOME/inference/_salvage/` **and** a local copy in
`artifacts/salvage/`, record an inventory, then delete. `/home` is **not** a separate mount — all
deletions free space on `/`.

## Profiling the dense GEMV path (phase 3)

- The dense decode projections run `native_mmvq(type, weights, x_q8_1, y, n_in, n_out, ncols, cs)`
  on the GGUFs ORIGINAL quant types (the loader keeps `native_data` per tensor; activations are
  quantized to Q8_1 by `native_quantize_q8_1`). Native weights are sized by
  `native_mmvq_weight_bytes(type, ne0, ne1)` — padded rows, NOT the raw GGUF bytes; a harness that
  allocates the GGUF size faults.
- Benchmark them standalone by linking `libstrata_kernels.a` (`artifacts/bench_dense.cu`) with real
  tensor bytes pulled by `artifacts/extract_weights.py` (GGUF header walk; the tokenizer KV array is
  248,320 tokens — bound-check it).
- Measured on the RX 580s: the dense kernels run 100–136 GB/s at T=1 and degrade ~2.5x at T=4
  (per-column dequant ALU). The Q6_K output head alone is 3–8.3 ms of the 74.7 ms window; a Q8_0
  head measured 2.1x faster at T=2 and scales flat with T (weights-bound), at +123 MB VRAM.
- rocprofiler is broken on gfx803; roctracer HSA hooking did not fire; the engine
  STRATA_DECODE_TIMING=1 and standalone hipEvent harnesses are the working tools.

## The expert kernels: which family actually runs, and what can never help (session 8)

`iq_kernels.cu`'s `exp_mode()` picks the MoE kernel family, and under `STRATA_HIP_GFX906` the default is
**7** — the LDS kernels (`native_gu_lds_kernel`, `native_down_lds_kernel`). The census proves it: those
are the only expert kernels in the captured window graph. Consequences that save whole experiments:

* **`STRATA_GU_NT512` can never help this box.** `native_down_lds_kernel`'s `static_assert` restricts
  `NT=512` to `TD ∈ {8,12,13,14}` (the K-quant and Q8_0 formats). Our experts are **IQ3_S = TD 21**. It
  measured neutral, and now we know why without measuring.
* **The LDS kernels are already lane-balanced for our shape.** For TD=21 with `n_ff=512`:
  `n_items = (512/256) × ipb(8) = 16`, which selects `use_sub16` — 16-lane sub-warps, two rows per warp,
  every lane active. The lane-idle defect `down_quad` fixed lived in the *other* family (`s2_expert_grouped`),
  which decode does not use here.
* Modes to know: `0` = the CUDA layout, `2` = R2 (the declared fallback), `5` = LDS gate/up,
  `7` = default, **`8` = mode 7's gate/up with SwiGLU and the q8_1 quantize fused in the epilogue**
  (Volta's default). `STRATA_EXP_MODE=N` switches between them at runtime — the only way to *price* the
  expert class, since rocprofiler is broken on gfx803.

## Pricing a kernel family without a profiler (the method, session 8)

rocprofiler v2 aborts on gfx803, v1 collects nothing, and the engine has no per-kernel timer — but many
kernel families ship a **variant switch**, so flipping one prices that family:
`STRATA_GR_FAST=0` (the HC fast path: worth ~+1.2), `STRATA_HC_SPLIT=0` (plain vs staged HC read),
`STRATA_GR_UNFUSED`, `STRATA_OLD_GROUPED`, `STRATA_GROUPED_PAIR_MIN_HITS=100000`, `STRATA_SELECT_OLD`,
`STRATA_TOPK_OLD`, `STRATA_EXP_MODE=…`, `STRATA_MMVQ_WAVE=0` (the dense MMVQ's CUDA layout),
`STRATA_TSUM`, `STRATA_IQ_STAGE_TABLES`. `scripts/price_nodes.sh` runs the screen.

Two traps: **`STRATA_HEAD_SKIP=1` is not a pricing instrument** — skipping the output head produces
garbage text, which collapses draft acceptance and makes the tok/s meaningless; and
**`STRATA_MTP_FULL_HEAD`** is inert unless a `draft_vocab.bin` exists (ours does not).

## The release is an artifact: verify it, do not trust the notes (session 8)

`release/patches/` was hand-maintained and silently fell behind — it omitted `88fa4f526`, so a fresh
install built a different engine than the measured one. The rule now:

```sh
git -C $REPO format-patch eb6613fa6..gfx803-0234 -o /tmp/series     # regenerate, never hand-append
$WORK/verify_release_series.sh $WORK/release-polaris/patches        # must print: IDENTICAL
```

It builds a git **worktree** at the pinned base, `git am -3`s the series, and compares the resulting
**tree hash** with the verified tip. Cheap (no clone, no GPU) and it is the only check that catches a
missing commit. `scripts/audit_all.sh` runs it as one gate of a whole-project check (tree clean, binary
not stale, gfx803 object present, server matches config, q4_check 4/4, every script parses, memory files
present, the two system-prompt copies in sync).

## The verification tools that now exist (use them, do not re-derive)

| tool | answers |
|---|---|
| `tools/check_cmdline.py` | does `/proc/<engine>/cmdline` + `environ` match the run config? (server.py rewrites `--spec`/`--spec-min-p`/`--mtp`/`--batch-mtp`; `--layer-split` comes from the **key**) |
| `tools/check_affinity.py --all` | can ANY thread of our process tree reach an excluded CPU? (ignores the main thread, which the engine re-pins on purpose; also detects a taskset-started server) |
| `tools/bench_prompt.py` | COLD prompt tok/s (distinct prompts, only `0 reused` lines) |
| `tools/balance_split.py` | the balanced two-card boundary, by measuring `STRATA_SPLIT_TIMING` |
| `scripts/price_nodes.sh` | price a kernel family by its variant switch |
| `scripts/verify_release_series.sh` | does the release reproduce the verified tree? |
| `scripts/audit_all.sh` | everything above, as one gate |
| `strata-kernel-knowledge/KERNEL-FLOW.md` | the complete kernel flow + the CUDA-vs-gfx803 coverage matrix |
| `strata-kernel-knowledge/ENGINE-HEALTH.md` | the health checklist and the warning triage (the zero-warning config) |
| `strata-kernel-knowledge/IMPROVEMENTS.md` | the measured improvement hints and the closed table |
| `strata-kernel-knowledge/MODEL-SUPPORT.md` | which models the gfx803 patch covers, which need a different build/engine, and the per-model checklist |

Note: `server.py` also injects **`STRATA_ROUTE_TAIL_SKIP=0`** into the engine's environment
(`strata_control/speed_switches.py:57`) — the engine's own default is rank 7 on CUDA/gfx1200+. It is a
documented speed switch ("skip a missed expert that every token of the window routes that low", changes
the output) that has never been tried here; set it in the config's `env` to test.

## The head Q8_0 fault: the recorded diagnosis was wrong (session 8, RESULTS 28 §9)

For two sessions this was written down as "the Q8_0 multi kernel faults at **NCOLS ≥ 5**". It is not.
Two measurements kill it:

1. `artifacts/repro_ncols.cu` (links the engine's own `libstrata_kernels.a`; checks `hipGetLastError()`
   after the launch **and** `hipDeviceSynchronize()` after execution; checksums **every** column; can pad
   every buffer; `STRATA_MMVQ_WAVE=0` switches to the CUDA-layout kernel) runs the **real head shape**
   `2048 × 248320` type 8 clean at **every ncols 1-8**, with column 0 invariant in `ncols` (so the stride
   is right). Build it with `scripts/build_repro.sh` — it lifts the engine's own compile line out of
   `build.ninja` and needs `-lstrata_pf_fp4` plus **no** `-lnuma`.
2. `scripts/head_q8_bisect.sh`: the fault fires **with the capture disabled** and at **T=3**, and the log
   shows it happens **before any graph is captured** (`STRATA_VERIFY_NODES=2` prints no graph lines).

Where it actually is: map the faulting address against the engine's unconditional `native dense alloc:`
trace lines and against the `q8 allocated at 0x...` line the head hook prints — the fault sits
**0.5-2.7 MiB BELOW the head's Q8_0 buffer**, 1.36 GB above the nearest traced allocation. An under-read
or a wrong base pointer, not an over-read past the end. The conversion itself completes.

And note the economics before re-opening it: the head is 3-8 ms of a ~74 ms window (~3-4%), the conversion
costs **+117.5 MiB on the Main card**, and that measurably cuts expert residency (**81% → 77%**). Against
a ±0.7 tok/s noise floor the net may not be measurable at all.

## Noise floors on this box — the numbers that decide how to measure (session 8)

| design | observed spread | consequence |
|---|---|---|
| 2 rounds/arm, single measurement | **±1.7 tok/s** | three "wins" (`HC_SPLIT=0` +1.7, `FUSE_WAIT=1` +1.6, `DEVICE_PLAN` +0.7) **all reversed** at 3 rounds |
| 3 rounds/arm, **identical** config measured 3× | **±0.7 tok/s** (28.5 / 29.2 / 28.7) | anything under ~1.5 needs a bracketed A/B/A/B |
| session warm-up | the first arm reads ~1 tok/s low | run a control **first and last** and judge against the later one |

So: **a screen is for choosing what to test, never for shipping.** And when a variant switch exists, price
the family with it (`scripts/price_nodes.sh`) instead of guessing from node counts — nodes are not time.

## The release is an artifact with a proof, and the box has an audit

```sh
# after ANY engine commit (the series is 15 patches at tip df340ad55 today):
git -C $REPO format-patch eb6613fa6..gfx803-0234 -o /tmp/series     # regenerate - never hand-append
rm -f $RELEASE/patches/0*.patch && cp /tmp/series/*.patch $RELEASE/patches/   # replace wholesale
$WORK/verify_release_series.sh $WORK/release-polaris/patches          # must print: IDENTICAL
LOCAL_PROJECT=$WORK/project $WORK/audit_all.sh                        # prints its gate count; must be 0 failed
```

The full release procedure - docs, manifest, deploy, the four copies, the traps - is the
**`strata-release`** skill (`skills/strata-release/SKILL.md`). The invariant is a **tree hash**, never
a note: `release/patches/` must reproduce `gfx803-0234` exactly (61 files in the manifest at release 5).

`verify_release_series.sh` caught a real drift (a missing commit → a fresh install built a different
engine). `audit_all.sh` checks: the tree is clean and the gfx803 commit count **matches the patch
series** (it derives both counts — 14 today — instead of hardcoding one); `ninja -n`
is empty (the binary matches the source); the version / gfx803 object / swizzle instantiation are present;
the release reproduces the tree; the server answers and its `/proc` cmdline matches the config; the
isolation holds across the whole server tree; `q4_check` 4/4; every script parses; every memory file
exists; the project's own agent prompt is kept in sync. It reads the project files from
`$WORK/project/` (keep that copy synced — `scp -rq scripts memory release artifacts "$STRATA_HOST":.../project/`).

Two traps in writing such a script, both hit here: `set -o pipefail` makes
`strings | grep -m1 ... || echo NO` fire the `||` (grep SIGPIPEs `strings`), and passing a flag a tool does
not have (`--quiet` to `check_affinity.py`) makes argparse exit 2, which reads as "the check failed".

## A probe's "restore" must come from the PIN, not from a copy it made itself (session 9 - cost 8 restarts)

The worst failure mode in this project is not a crash, it is a **control arm that is not a control**. What
happened: a probe script ended with `cp "$OUT/config.ship.json" "$CFG"` and `OUT` was never set, so under
`set -u` the script aborted at that line - the experiment's `STRATA_HEAD_Q8_0=1` stayed in the run config,
and every later script copied its "pristine" baseline **from that already-contaminated file**. Eight
restarts, all faithfully measured, produced a confident and completely wrong conclusion ("the shipped
config no longer starts").

Two things made it worse, and both are general:

* **`serve/server.py` rewrites the run config on start.** It dropped `HIP_LAUNCH_BLOCKING` and
  `STRATA_VERIFY_DEBUG` (not `STRATA_*`) and kept `STRATA_HEAD_Q8_0` - so the file looked clean and only the
  **engine log** (`STRATA_HEAD_Q8_0=1: converting on device 1`) admitted it.
* A server that answers `/v1/models` has **not** necessarily started: that line prints long before the
  decode windows exist. A startup fault looks like a live server to a `curl` check.

```sh
python3 config_snapshot.py save                       # when you ship a config change
python3 config_snapshot.py verify                     # before believing any measurement
python3 config_snapshot.py restore                    # after an experiment
grep -a "VRAM free with everything loaded" <engine log>   # the server REALLY came up
```

`audit_all.sh` now gates all three. **And when a result is surprising, diff the whole startup log against a
known-good one before running anything else** - that diff is what found this, in one command:

```sh
diff <(sed 's/0x[0-9a-f]*//g; s/[0-9][0-9.]*//g' /tmp/good.log) <(sed 's/0x[0-9a-f]*//g; s/[0-9][0-9.]*//g' /tmp/bad.log)
```

## There are TWO throughput regimes - quote a distribution, not a number (session 9)

Per-request decode over 46 real requests: **p50 32.9, p90 41.8, max 45.5 tok/s; 17% of requests >= 40.**
`bench.py`'s "sustained" is the mean of its long cases = the slowest shape; the live progress line is
`server.py`'s rolling 32-sample window with prefill excluded. Both are correct, they answer different
questions, and the operator watching the UI sees the fast one.

**Which regime you get is draft acceptance** (fast fifth 89%, slow fifth 73%; r = +0.80 against tok/s),
i.e. how predictable the answer is - not stalls (expert cache 99.8% hit, KV streaming 99.8%), not context
length (r = -0.18), not prompt reuse (r = -0.26).

Do not try to fix this with the drafting knobs; they are measured out. **ms per generated token is 36.4 /
37.8 / 37.7 at `qwen4_mtp_spec` K = 2 / 3 / 5** - flat across a 2.5x change in depth, because deeper windows
buy cheaper rows and acceptance decays exactly as fast. `--lookup-max-t`, `--suffix-draft`, both, and
`--gpu 1,0` are all inside control drift. The ceiling is **drafter accuracy at depth >= 2**.

```sh
python3 bench_interactive.py --rounds 3            # median/p90/max + acceptance + window cost
SUDO_PASS=... ROUNDS=5 ./ab_interactive.sh "arm|d[\"args\"]+=[\"--flag\",\"2\"]"
```

`qwen4_mtp_spec` is a **config key**, so draft depth is tunable without touching python - but note
`serve/qwen4_kind.py:329` strips `--mtp --spec --spec-min-p` from `args` on a GGUF build and re-adds them
from `qwen4_family`, so putting `--spec 5` in `args` does nothing. Noise floor on this meter: **±1.5 tok/s
at 3 rounds** - worse than bench.py's ±0.7, so use 5+ rounds.

## Restart the server WITH sudo, or the isolation and the clocks silently do nothing (session 8)

`strata.sh` does three root-only things: join the cpuset (`sudo`, needs a tty), write
`power_dpm_force_performance_level` (worth ~+0.5-0.7 sustained), and park the GPU IRQs. Started from a
script (`nohup setsid ./strata.sh &`) with no tty and no cached credential, **all three failed silently
while the launcher still printed "gpu power: high on both cards"** - the `echo` was unconditional. Measured
consequence: 29.9 → **30.6** sustained once it actually applied.

```sh
SUDO_PASS=<pw> ./strata.sh          # scripted restart, everything applied   (or run it from a tty)
./strata.sh verify                  # then READ the masks: check_affinity.py --all
```

Two related traps found the same day:
* a launcher start **behind an already-running server** cannot bind the port, dies, and leaves the OLD
  (harness-started, unisolated) process serving - `strata.sh` now stops anything on the port first;
* `/proc/<engine>/cgroup` shows the *session* scope even when the cpuset join worked, while every thread's
  mask is correctly inside `0-23`. **Read the per-thread masks (`check_affinity.py --all`), never the
  cgroup line** - that is what `audit_all.sh` does.

## Cutting a release (session 10) — and the trap that hid three bugs in the release's own steps

```sh
cd release && ./make_manifest.sh          # re-cut the manifest AFTER your last edit (it covers itself)
cd .. && ./release/deploy_release.sh      # ship + verify both copies + run the audit, or refuse
./release/deploy_release.sh --check       # verify only
```

Four copies of the same scripts exist (repo, `release-polaris/`, flat `$WORK/`, `project/`) and they drift
silently. `manifest.sha256` + `deploy_release.sh` make "did I deploy it?" a checked fact, and the deploy
**refuses to print "verified" unless the audit reports zero failures**.

**`set -o pipefail` + `cmd | grep -q X` inverts your checks.** `grep -q` exits at the first match, the
producer dies of SIGPIPE (141), and pipefail makes the pipeline fail — so a passing check reports failure.
Worse in the `&&`-negated form: `ldd x | grep -q "not found"` **passes silently when a dependency is
missing**. Use `cmd | grep X >/dev/null` (plain grep reads all of stdin). This bit the project twice; the
audit now lints for it.

**Run the release's own steps, don't just read them.** That one habit found three broken checks in a
release everyone believed was fine: `00` reported "amdgpu not loaded" on a box with two working cards (it
checked `lsmod`; Pop!_OS builds amdgpu in, `=y`, no `lsmod` entry — check the PCI bind instead), `02`'s
CMake gate had **never passed on any box** (`grep -oE '^[0-9]+'` cannot match `cmake version 3.28.3`), and
`05` denied the gfx803 code object the audit could see (the pipefail trap above). The audit now runs `00`
and `05` as gates.

**Generalise it: never trust a success signal that isn't the thing you meant.** `grep -q`'s exit code
through a pipe, `/v1/models` answering, a script whose last command is `echo` (so its exit code is
meaningless) — all three lied in one session.

## Wiring an endpoint into local Pi (session 11c) — one command, and why it is a tunnel

```sh
./scripts/pi_endpoint.sh          # tunnel + provider + a real pi round trip
./scripts/pi_endpoint.sh status   # which endpoint the box is serving right now
./scripts/pi_endpoint.sh off
```

The box's Strata server binds `127.0.0.1:8080` **there**, so a LAN URL never works; the tunnel
(`127.0.0.1:18080 -> the box's 8080`, systemd **user** service, enabled, linger on) fixes that and survives the
next DHCP move because it goes through the ssh alias, not an address. 18080 because 8080 is taken locally.

Provider `strata-polaris` in `~/.pi/agent/models.json` carries **both** endpoints — `...q3_k_xxs`
(524288 ctx, `input: [text,image]`) and `...iq3_s` (262144, text) — but **only one answers**, whichever
config the box last started: 8 GB per card does not fit two. So when Pi reports a model id that "doesn't
work", first check what is actually serving:

```sh
curl -s http://127.0.0.1:18080/v1/models      # the live model id
```

The compat block that matters for this engine: `maxTokensField: "max_tokens"`,
`supportsDeveloperRole: false`, `thinkingFormat: "qwen-chat-template"`,
`thinkingTokenBudgetField: "thinking_budget_tokens"`.

## Two Phase-20 ideas that are now closed, so nobody re-derives them

* **A gfx803 rocBLAS tuning table cannot help this build.** `engine/CMakeLists.txt:106` makes
  `STRATA_ENABLE_HIP` and `STRATA_HIP_GFX906` mutually exclusive (`FATAL_ERROR`), and the table is gated on
  the former. Our binary has zero rocBLAS symbols; the prompt path is the engine's own FP16 kernels plus
  `hipblasSgemm`. Widening one predicate is possible (that is how the INT8 attention path was opened),
  flipping the backend is not.
* **Expert-parallel across the two cards has no P2P to sit on.** `hipDeviceCanAccessPeer` = **0 both ways**
  (`artifacts/p2p_probe.cu`), so cross-card rows are host-staged at 3.5-8.9 GB/s. The ~2x estimate also
  assumed decode is weight-bandwidth-bound; it is latency-bound, and swapping the whole expert kernel family
  moves <1.5 tok/s. Revised: single-digit percent, for an engine redesign.

## Command discipline

- **Every ssh/tool call gets an explicit timeout** — nothing hangs waiting (user instruction).
- Heredocs over ssh execute backticks and metacharacters locally: write files with the write tool
  and scp them instead.
