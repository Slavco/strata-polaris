# GUIDE — running Strata on Polaris (RX 570 / 580 / 590) from zero

This is the *do this, then that* document. It assumes a **fresh Pop!_OS / Ubuntu 24.04 box with one or two
Radeon RX 570/580/590 cards** and nothing installed. Every step says what it needs, how long it takes, what
you should see, and what to do when you do not.

`README.md` is the front door (what it is, requirements, quick start, by-hand build, checks).
`REFERENCE.md` is the deep material (every measured number, what was tried and closed). This guide is the
ordered path through all of it. Agent skills for the same material are in `skills/`.

---

## 0. What you are building

Strata's latest stable engine, built for **gfx803** (Polaris: RX 570/580/590) — a hardware generation the
upstream project does not support — serving **Qwen4-35B-A3B** (a 35B-parameter MoE, `q4_lite` geometry) from
two 8 GB cards, or one.

| | |
|---|---|
| engine | `strata` 0.1.84 = **Strata 0.2.34** (tag `v0.2.34`) + this release's 15 patches |
| backend | **wave64** (`STRATA_HIP_GFX906`) retargeted to `gfx803` — *not* the wave32 HIP path, which needs RDNA |
| toolchain | **ROCm 5.7**, the last ROCm line with gfx803 kernels |
| model | Qwen4-35B-A3B GSQ-RCO (IQ3_S or Q3_K_XXS; the geometry is compiled in, so one binary per geometry) |
| measured | 32.2 tok/s sustained on two cards, 31.2 on one; `q4_check` 4/4 and a 14-case battery 14/14 |

---

## 1. Checklist before you start

| need | why | check |
|---|---|---|
| 1–2× **gfx803** card (RX 570/580/590), 8 GB each | the kernel is compiled for that ISA | `lspci -n \| grep -i 1002:67df` |
| **in-kernel `amdgpu`** driver, user in `render` | `/dev/kfd` access | `ls -l /dev/kfd`, `groups \| grep render` |
| **~50 GB free disk** (ROCm 11 GB + model 36 GB + build ½ GB) | model + toolchain | `df -h /` |
| **32 GB RAM** (31 GiB works; 64 is comfortable) | 14 GB of experts are pinned | `free -g` |
| **Pop!_OS 24.04 / Ubuntu 24.04** (glibc ≥ 2.38) | the prebuilt binary needs it; **22.04 must build from source** | `ldd --version \| head -1` |
| `sudo` for three things: ROCm install, cpuset, GPU clocks | the launcher says when it needs it | — |

---

## 2. The fast path (about 30 minutes, no compiler)

```sh
git clone <this release>  ~/strata-release      # or unpack it
cd ~/strata-release

./00_check_system.sh          # OS / GPU / RAM / disk / ROCm presence        (~5 s)
./01_install_rocm57.sh        # ROCm 5.7 from AMD's debs into /opt/rocm-5.7.0 (~15 min, 1.5 GB download)
./02_preflight.sh             # the toolchain + a wave64 device compile       (~20 s)
./03_get_strata.sh            # Strata 0.2.34 from GitHub + this release's 15 patches (~2 min)
./bin/verify_bin.sh           # the prebuilt engine proves itself             (~5 s)
./04_build_engine.sh --use-prebuilt   # installs it          (seconds; skip the 30-45 min build)
./05_verify_build.sh          # version / gfx803 code / family               (~5 s)
./06_setup_model.sh           # model + pack + MTP runtime   (~37 GB download, the long pole)
SUDO_PASS=… ./strata.sh start # the server on 127.0.0.1:8080  (~1-2 min to load)
./07_calibrate_and_verify.sh  # the engine's own tuner + bench + correctness  (~20 min)
```

**Expect** at the end: `ready: http://127.0.0.1:8080/v1`, and

```sh
python3 tools/q4_check.py qwen4-35b-a3b-gsq-rco-iq3_s     # 4/4 exact at temperature 0
python3 tools/bench.py --rounds 3                         # sustained decode, see README for the band
```

## 3. The source path (30–45 minutes of compiling)

Identical, with one line changed:

```sh
./04_build_engine.sh          # instead of --use-prebuilt
```

It configures `-DSTRATA_HIP_GFX906=ON -DCMAKE_HIP_ARCHITECTURES=gfx803 -DSTRATA_GEOMETRY=q4_lite
-DSTRATA_BUILD_INKLING=OFF -DSTRATA_BUILD_INKLING2=OFF` and builds `strata`. `iq_kernels.cu` alone takes
>13 minutes; the whole build peaks at ~1.6 GB RSS per compile job. **Budget 30–45 min**, and check
`ps -eo pcpu,etime,comm | grep clang` before assuming it is stuck.

Both paths end in the same place: `strata-pr8648/terminal/build-q4lite/strata` — the path the run config and
`strata.sh` point at. After a source build, refresh the shipped binary if you are cutting a release:
`cp terminal/build-q4lite/strata bin/strata`, regenerate `bin/SHA256SUMS`, `make_manifest.sh`.

## 4. One GPU instead of two

One card is a **verified** configuration (14/14 battery on either card), not a degraded mode. Two things
change:

```sh
./tools/make_1card_config.py --config strata-qwen4-35b-a3b-gsq-rco-iq3_s.json --gpu 0
CFG=strata-qwen4-35b-a3b-gsq-rco-iq3_s.gpu0.json ./strata.sh start
```

`--lookup-max-t 8` is **mandatory** on one card: without it the start captures the 12-token window and then
hangs (GPU 100%, `/v1/models` silent) — a single stage holds all 40 layers. The tool sets it, drops the
two-stage `--pipeline-windows`, and adds the two flags that keep the start warning-free.

Measured one card: **31.2 tok/s** sustained (vs 32.2 on two), cold prefill **222 tok/s @20.3k** (vs ~365),
expert cache 86% hit. The device knob is the config's `gpu` key — **`HIP_VISIBLE_DEVICES` is overwritten** by
the launcher, so exporting it does nothing.

`./08_verify_one_card.sh` (or `GPU=1 …`) does the whole check and restores your two-card endpoint afterwards.

## 5. Day-to-day

```sh
SUDO_PASS=… ./strata.sh start     # start (sudo is for the cpuset + GPU clocks: ~+0.7 tok/s)
./strata.sh status                # up? which flags does the RUNNING engine have? is isolation holding?
./strata.sh shared                # two slots: +15% aggregate under concurrency, -13% per request
./strata.sh stop
```

The OpenAI-compatible endpoint is `http://127.0.0.1:8080/v1` (`/v1/chat/completions`, `/v1/messages`,
`/v1/models`). From another machine, tunnel it: `ssh -N -L 18080:127.0.0.1:8080 <the-box>`.

**Read `/proc`, not the config.** `server.py` rewrites several flags at start-up (`--spec`, `--spec-min-p`,
`--mtp`, `--vision`, `--layer-split`), so the config is a wish; `./strata.sh status` prints the facts and
`tools/check_cmdline.py` diffs them for you.

## 6. When something is wrong

| symptom | cause | fix |
|---|---|---|
| `GPU 0 … runs wave64; Strata's HIP kernels need wave32` | you built the **wave32** backend (`--backend hip`) | use this release's recipe (`STRATA_HIP_GFX906=ON`), not `setup.sh --backend hip` |
| start stops after `captured the 12-token window`, GPU 100% | one card without `--lookup-max-t 8` | add it (or use `make_1card_config.py`) |
| `windows past 8 tokens (-–lookup-max-t) need the batched GDN commit` | you reached for `STRATA_COMMIT_BATCH=0` | undo that; cap the window instead |
| `strata: error while loading shared libraries: libamdhip64.so.5` | ROCm not at `/opt/rocm-5.7.0`, or no `LD_LIBRARY_PATH` | `./01_install_rocm57.sh`; `strata.sh` sets the path |
| prebuilt engine: `GLIBC_2.38 not found` | distro too old | build from source (§3) |
| the model loads but refuses a GGUF | wrong **geometry** in the binary | `flash_next` and `q4_lite` are different builds, one per model |
| very slow decode | experts not resident (check the log's `expert cache hit rate`) | see README: residency is the lever, not kernels |
| `strata.sh` printed "gpu power: high" but nothing applied | started without `sudo` from a script | run with `SUDO_PASS=…` or from a tty |

Logs: the engine writes beside its run config (`$STRATA_WORK/strata-pr8648/terminal/<config>.log`). Grep for
`WARNING`, `error:`, `Memory access fault`, `HSA_STATUS_ERROR` — and note that `default` contains `fault`, so
grep exact patterns.

## 7. Verifying a release before you trust it

```sh
./tools/check_release.sh                  # THIS RELEASE alone, in a plain checkout: manifest, binary,
                                          # series applies to upstream, no operator data, docs + skills
./bin/verify_bin.sh                       # the prebuilt engine: hashes, version, gfx803 code, deps
./tools/verify_release_series.sh          # the 15 patches reproduce the tree (must print IDENTICAL)
./08_verify_one_card.sh --dry-run         # the one-GPU config derives and checks
./tools/audit_all.sh                      # the maintenance project's full gate (tree, server, notes)
```

`check_release.sh` is the portable one — run it on a fresh clone before trusting anything. `audit_all.sh` is
the *maintenance* gate: it also checks the project's git tree, its notes and a live server, and it skips those
sections (rather than failing) when they are not there.

`audit_all.sh` reads reality — git, `ninja -n`, `/proc`, a live request — and prints its own gate count; it
must end `N passed, 0 failed`. `deploy_release.sh` refuses to say "verified" unless it does.

## 8. Where the rest of the knowledge is

| file | what |
|---|---|
| `README.md` | the front door: requirements, quick start, by-hand build, how to check it works |
| `REFERENCE.md` | the deep material: every measured number, every closed lever, the release mechanics |
| `RELEASES.md` | what changed in each release and why |
| `bin/README.md` | the prebuilt engine: what it needs, how it was built, how to refresh it |
| `AGENTS.md` | the invariants an AI agent should read before touching anything |
| `skills/strata-polaris/SKILL.md` | the gfx803 skill for a coding agent (build / run / verify / pitfalls) |
| `skills/strata-release/SKILL.md` | how to cut, verify and deploy the next release |
| `patches/` | the 15 engine commits as `git am` patches, plus the ROCm 5.7 shim |
| `tools/` | the bench, the correctness checks, the config tools, the audit |
