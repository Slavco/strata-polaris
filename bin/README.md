# bin — the prebuilt engine this release measured

This folder is the Linux analogue of the ready-made engine package Strata's own setup downloads: the
**engine binary, the vision helper and the build stamp**, built for **gfx803 (Polaris: RX 570 / 580 / 590)**
from **Strata 0.2.34** (commit `eb6613fa6`, engine **0.1.84**) plus this release's 14 patches
(tip `df340ad55`, geometry **`q4_lite`**).

Use it when you do not want to spend 30–45 minutes compiling — or as the reference for what the recipe in
`04_build_engine.sh` produces. Everything else in the release works the same either way.

| file | what it is |
|---|---|
| `strata` | the engine (**wave64 `STRATA_HIP_GFX906`, gfx803, geometry `q4_lite`**), 50.6 MB, stripped-free release build |
| `strata-vision` | the picture reader `server.py` spawns for image input (`vision.exe` in the run config), 557 KB |
| `BUILD.json` | the build stamp in setup's own schema: `backend hip`, `archs ["gfx803"]`, `version 0.1.84`, `lib_dirs ["/opt/rocm-5.7.0/lib"]`, plus `geometry`, the Strata release/commit and the ROCm version |
| `SHA256SUMS` | the checksums `verify_bin.sh` checks |
| `ldd.txt` | the resolved dependency closure on the box that built it (20 libraries, 0 unresolved) |
| `verify_bin.sh` | hashes the files, asks the binary what it is, checks gfx803 code is inside, then resolves the dependency closure |

## What it needs to run (all of it checked by `verify_bin.sh`)

* **ROCm 5.7 at `/opt/rocm-5.7.0`** — the last ROCm line with gfx803 kernels (`01_install_rocm57.sh` puts it
  there). The engine has **no RPATH**: it needs `LD_LIBRARY_PATH=/opt/rocm-5.7.0/lib`, which `strata.sh` and
  `verify_bin.sh` set for you.
* **glibc ≥ 2.38** and **libstdc++ with `GLIBCXX_3.4.32`** (what Pop!_OS 24.04 / Ubuntu 24.04 / Debian 13
  ship). An Ubuntu 22.04 box (glibc 2.35) **cannot run this binary** — build it there with
  `04_build_engine.sh` instead, the same recipe works.
* A **gfx803 card** with the in-kernel `amdgpu` driver and `/dev/kfd` access (the `render` group).
* **The `q4_lite` model**: Qwen4-35B-A3B (GSQ-RCO, any of its quants). The geometry is compiled in — an
  engine refuses a GGUF of another geometry at load, so this binary will not run Qwen3.8-Flash-Next
  (that needs `-DSTRATA_GEOMETRY=flash_next`).
* The model's pack, trunk view, expert profile and MTP runtime, i.e. `06_setup_model.sh` has run.

## Use it

```sh
./verify_bin.sh                      # 5 checks on the card's box; must print PREBUILT ENGINE OK
./verify_bin.sh --static-only        # hashes + gfx803 code + stamp, without executing it (any machine)
../04_build_engine.sh --use-prebuilt # installs it where the release expects the engine
```

`verify_bin.sh` exits **0** verified, **1** a check failed, **2** the static checks passed but the binary
could not be *executed* here (no ROCm at `$ROCM_PATH`) — that last one means "not verified on this machine",
which is not the same as "broken", and the message says so.

`--use-prebuilt` copies `strata` to `strata-pr8648/terminal/build-q4lite/strata` and `strata-vision` to
`strata-pr8648/terminal/engine/strata-vision` (the two paths `strata.sh` and the run config point at), after
`verify_bin.sh` passes. Without the flag, `04_build_engine.sh` builds from source as before.

## Where it came from

```
base        eb6613fa6   Strata 0.2.34 (tag v0.2.34), engine 0.1.84
patches     release/patches/0001..0014  (branch gfx803-0234, tip df340ad55)
configure   -DSTRATA_HIP_GFX906=ON -DCMAKE_HIP_ARCHITECTURES=gfx803 \
            -DSTRATA_GEOMETRY=q4_lite -DSTRATA_BUILD_INKLING=OFF -DSTRATA_BUILD_INKLING2=OFF \
            -DCMAKE_CXX_FLAGS / -DCMAKE_HIP_FLAGS: -include patches/strata_rocm57_shim.h
toolchain   ROCm 5.7.31921 (clang 17, pinned to gcc-13's C++ headers), CMake 3.28
```

The exact binary in this folder is the one the release's numbers were measured on: `q4_check` 4/4, the
14-case battery 14/14, **sustained 32.2 tok/s** on two cards and **31.2 / 31.1** on either card alone, cold
prefill 375.9 tok/s @91.9k (two cards) / 222 tok/s @20.3k (one card). Its sha256 is in `SHA256SUMS`, and
`audit_all.sh` fails if `bin/strata` stops being byte-identical to the tree's current build.

**After any engine change, refresh this folder**: `cp terminal/build-q4lite/strata $RELEASE/bin/strata`,
regenerate `SHA256SUMS`, re-run `make_manifest.sh` and `deploy_release.sh`. The audit has a gate for it.
