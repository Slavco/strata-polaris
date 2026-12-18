# AGENTS.md — strata-polaris

Instructions for an AI agent working in this repository. `README.md` explains the project to a human;
`GUIDE.md` is the ordered path; `REFERENCE.md` holds every measurement. This file is what to do, and what
never to do.

## What this repository is

A **wave64 port of Strata's engine to AMD Polaris (`gfx803`: RX 570/580/590)**, plus the ROCm 5.7 toolchain
recipe, a prebuilt engine, the measurement tools and the agent skills. Upstream (`Niko1221/Strata`) cannot run
on this hardware; this project is not upstream and upstream does not support it.

Facts an agent will otherwise get wrong:

* The engine is **`STRATA_HIP_GFX906` (wave64)**, not upstream's default HIP path (`STRATA_ENABLE_HIP`,
  wave32). A wave32 build **compiles and then refuses to start** on a 64-lane card.
* An engine is compiled for **one model geometry**. This build is `q4_lite` (Qwen4-35B-A3B). It refuses a
  GGUF of another geometry (`flash_next` is a different build).
* **ROCm 5.7 only** — the last line with `gfx803` kernels. ROCm 6+ has no code for the card.
* One GPU needs **`--lookup-max-t 8`**; without it the start hangs after `captured the 12-token window`
  (GPU 100%, `/v1/models` silent). `tools/make_1card_config.py` sets it correctly.
* The device knob is the run config's **`gpu`** key. `HIP_VISIBLE_DEVICES` is overwritten by the launcher.

## Before touching anything

```sh
./tools/check_release.sh      # the release checks itself: manifest, binary, patches apply to upstream,
                              # no operator data, docs+skills, gfx803 compile probe
./bin/verify_bin.sh           # the prebuilt engine (add --static-only where there is no ROCm)
```

If either fails, fix that before changing code — a release that does not check out makes every measurement
below it meaningless.

## Rules that have earned their place here

1. **Never hand-edit `bin/`.** It must stay byte-identical to the tree's build; `check_release.sh` and the
   maintenance audit both fail when it drifts. Refresh it with
   `cp <tree>/terminal/build-q4lite/strata bin/strata`, then `make_manifest.sh`.
2. **Never hand-append a patch.** Regenerate with `git format-patch <base>..HEAD`, and prove it with
   `tools/verify_release_series.sh` — it must print `IDENTICAL` (it compares **tree hashes**).
3. **Do not re-run a lever `REFERENCE.md` lists as closed.** It was measured, usually twice, with bracketed
   controls. If you believe it deserves another look, say which measurement you think was wrong.
4. **Measure with brackets.** Identical configs on this hardware differ by ±0.7 tok/s at 3 rounds and ±1.7 at
   2; a single arm is not a result. Quote interleaved A/B deltas, never single absolutes.
5. **Verify the RUNNING engine from `/proc/<pid>/cmdline`, not from the run config.** `server.py` rewrites
   several flags at start-up.
6. **The binary cannot be reviewed — so verify it**: `bin/verify_bin.sh` (hashes, version, gfx803 code, deps).
7. **Long builds**: 30–45 minutes, `iq_kernels.cu` alone >13. Run in the background with a log; check
   `ps -eo pcpu,etime,comm | grep clang` before calling it stuck.

## Where to look

| question | file |
|---|---|
| how do I run this end to end? | `GUIDE.md` |
| what is the number, and why is it that number? | `REFERENCE.md` |
| what changed, release by release? | `RELEASES.md` |
| what is inside the prebuilt engine? | `bin/README.md` |
| how does this project cut and verify a release? | `skills/strata-release/SKILL.md` |
| how do I build/run/debug on gfx803? | `skills/strata-polaris/SKILL.md` |

## Reporting a problem

State the hardware (card, RAM), the ROCm tree, the engine version (`bin/strata --version`), the **live** flags
from `/proc`, and what `tools/check_release.sh` said. A log excerpt beats a description: the engine prints its
own path decisions (`strata hc:`, `attn-query-swizzle:`, `expert cache`) at start-up.
