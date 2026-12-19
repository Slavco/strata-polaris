---
name: strata-release
description: >
  Cut, verify and deploy the Strata-on-Polaris release in ./release/. Use whenever the engine tip moves,
  a patch is added, a release tool or doc changes, or someone asks "is the release still the thing we
  measured?" Covers the 14-patch series regeneration, the tree-hash proof, manifest.sha256, the four
  deployed copies, deploy_release.sh, the audit gate, and the drift traps this project has actually hit.
---

# Cutting / verifying the Strata-on-Polaris release

The release is **not a tarball of notes** — it is a proof-carrying artifact: a patch series that
reproduces a *tree hash*, a manifest that proves every deployed copy, and an audit that runs the release's
own steps. Trust the hashes, never the version string.

**Conventions used below.** `$WORK` = the install root (`STRATA_WORK`, default `$HOME/inferencepolaris`);
`$PROJECT` = the release checkout (whatever you cloned it to); `$STRATA_HOST` = the box that has the cards
(whatever ssh alias you gave it); `$MODELBOX` = the optional second machine holding the model files. Nothing
here assumes a particular user name or address — substitute your own.

**Using this skill from the published release, with no maintenance project around it?** What works standalone:
the tree-hash invariant (`tools/verify_release_series.sh`), the manifest (`make_manifest.sh`, and
`make_manifest.sh check <dir>`), `bin/verify_bin.sh`, `08_verify_one_card.sh`, and the release's own step
scripts. The **four copies** and `deploy_release.sh` are how the maintainer ships to their own box
(`STRATA_HOST`) — a deployment convenience, not part of the release's correctness.

## Current pinned state (keep this table honest)

| | |
|---|---|
| release | **Release 5** (the one-GPU release; engine unchanged from release 4) |
| engine branch | **`gfx803-0234`** in `$WORK/strata-pr8648` |
| base | **`eb6613fa6`** = upstream `main` at **Strata 0.2.34** (tag `v0.2.34`, engine **0.1.84**) — **no fork merge** |
| tip | **`df340ad55`** |
| commits since base | **14** |
| patch series | `release/patches/0001..0015` + `strata_rocm57_shim.h` |
| manifest | **61 files** (`release/manifest.sha256`) — includes `bin/`, `skills/` (depth 3), `REFERENCE.md`, `AGENTS.md` |
| prebuilt engine | `release/bin/`: `strata` (gfx803 wave64, q4_lite), `strata-vision`, `BUILD.json`, `SHA256SUMS`, `ldd.txt`, `verify_bin.sh`, `README.md`; installed by `04 --use-prebuilt` |
| audit | **39 passed, 0 failed** on the box (the script prints its own count — quote that) |
| one GPU | `tools/make_1card_config.py` derives + checks a one-card config; `08_verify_one_card.sh` proves it (derive → start → `q4_check` → restore) and its `--dry-run` is an audit gate. Needs `--lookup-max-t 8` |
| rollback tree | branch `gfx803-latest` (`8c3d8e820` + 14, tip `6f7944aeb`, engine 0.1.79) + `terminal/engine/strata.0.1.79` |
| git bundle | **none at release 4** — the box's checkout is a `blob:none` partial clone, so `git bundle create` exits 0 but omits every blob (40 KB). Do not ship it; upstream + `patches/` is the reproducible artifact |
| single card | needs `--lookup-max-t 8`; see `strata-polaris` skill §One card |

If a number here disagrees with the box, **the box wins** — and this table is a bug to fix.

## The four copies (they drift; that is why the release exists)

```
release/                         <- the source of truth in this repo (edit here; bin/ holds 51 MB of binaries)
$WORK/release-polaris/           <- the installed release on the box (bin/ included, -r in the deploy)
$WORK/<tool>                     <- flat copies the audit + step scripts call by bare name
$WORK/project/release/           <- the copy the audit's "does the project hang together" gates read
```

**`skills/` and `GUIDE.md` ship byte-identical to the maintenance project's copies**, and the audit compares
them: a divergent shipped guide is a lie about how to run the release. The skills carry no operator data — `$WORK`, `$PROJECT`, `$STRATA_HOST`, `$MODELBOX` and a pointer to
`memory/ENVIRONMENT.md` instead of this box's paths and address.

**`bin/` must be refreshed with the engine, and the audit enforces it.** After any engine commit and
rebuild: `cp $REPO/terminal/build-q4lite/strata release/bin/strata` (and `terminal/engine/strata-vision` if
it moved), regenerate `release/bin/SHA256SUMS` (the four artifacts: `strata`, `strata-vision`, `BUILD.json`,
`ldd.txt` — not the docs), then `make_manifest.sh` + `deploy_release.sh`. The gate compares
`bin/strata`'s sha256 with `terminal/build-q4lite/strata`: a drift there is the quietest possible way to ship
an engine nobody measured.

`$WORK` is `$WORK` (every tool honours `STRATA_WORK`).

## The one-command path

```bash
cd $PROJECT/release
./make_manifest.sh                 # re-cut the manifest AFTER your last edit (it covers itself)
cd ..
./release/deploy_release.sh        # ship + verify both copies + run the audit, or refuse
./release/deploy_release.sh --check   # verify only
```

`deploy_release.sh` pushes `release/` to `release-polaris/`, refreshes the flat `$WORK/` tools and
`strata.sh`, copies the whole project (scripts/memory/artifacts/AGENTS.md/PLAN.md and
`.pi/{SYSTEM.md,system-prompt.md,config.json,skills/}`) to `$WORK/project/`, verifies both release copies against the manifest, then runs `audit_all.sh` and
**refuses to print "verified" unless the summary line says 0 failed** (the audit ends in `echo`, so its
exit code is meaningless).

## The invariant: a tree hash, not a note

After ANY engine commit:

```bash
REPO=$WORK/strata-pr8648
SHIP=$PROJECT/release
git -C $REPO status --porcelain                 # must be empty
git -C $REPO format-patch eb6613fa6..gfx803-0234 -o /tmp/series   # NEVER hand-append
rm -f $SHIP/patches/0*.patch
cp /tmp/series/*.patch $SHIP/patches/           # the shim stays
$PROJECT/scripts/verify_release_series.sh $PROJECT/release/patches   # absolute path!
```

`verify_release_series.sh` builds a git **worktree** at the pinned base, `git am -3`s the series, and
compares the resulting **tree hash** with the verified tip. It must print **`IDENTICAL`**. It caught a
real drift once (the release silently omitted `88fa4f526`, so a fresh install built a different engine
from the one measured). It `cd`s into a worktree first, so **pass an absolute patch directory** or it
reports "the series does not apply".

## The gate

```bash
export STRATA_WORK=$WORK
LOCAL_PROJECT=$STRATA_WORK/project bash $STRATA_WORK/audit_all.sh
```

It reads reality, not notes: git tree clean; the commit count **equals** the patch count; `ninja -n` empty
(binary current with source); version / gfx803 code object / the swizzle instantiation present; the series
reproduces the tree; the deployed `release-polaris/` matches the manifest; the server answers 200; the live
`/proc/<engine>/cmdline` matches the run config (`--layer-split 21`, `--spec-min-p 0.7`); the whole server
tree is inside the cpuset; the config matches its pin; the engine log shows a **complete** startup and no
GPU memory fault; `q4_check` 4/4; every shell/python tool parses; no `set -o pipefail` + `grep -q` time
bombs; `scripts/audit_all.sh` == `release/tools/audit_all.sh`; the release's **`00`, `02` and `05`** step
scripts actually run and pass; **`08_verify_one_card.sh --dry-run`** derives and checks a one-GPU config;
memory files present; the two system-prompt copies byte-identical.

## Traps this project has actually hit

0. **A binary cannot be reviewed, so it is hashed and asked questions.** `bin/verify_bin.sh` is the review:
sha256 against `SHA256SUMS`, `--version` / `--families`, the gfx803 code object inside, the `BUILD.json`
stamp, and the dependency closure against `/opt/rocm-5.7.0`. `04 --use-prebuilt` refuses to install anything
unless it prints `PREBUILT ENGINE OK`. Do not ship a binary that has not been through it.
0b. **`cp` onto a running engine fails with "Text file busy"** — and a `set -uo pipefail` script that does not
check the `cp` will print "installed" anyway (that happened, once). Install by **rename**
(`cp` to a temp name, then `mv -f`) and **sha-verify the destination** afterwards; note that a running engine
keeps the old inode until restarted.
0c. **`scp` never deletes.** When the series changed length at the release-4 re-base (14 → 15, and two
   renames), the remote `release-polaris/patches/` kept the old files and the audit's count gate read
   "15 commits but **17** patches" — a gate firing on files that no longer existed locally.
   `deploy_release.sh` now `rm -f`s `0*.patch` on both remote copies before it copies.
1. **Hand-appending a patch** → the series no longer reproduces the tip. Always `format-patch`.
2. **`scp` without `-r`** silently skips directories (errors were sent to `/dev/null`), so
   `release/patches/` never reached `$WORK/project/release/`. The manifest gate caught it as
   "10 differ, 3 missing".
3. **`set -o pipefail` + `cmd | grep -q X`**: `grep -q` exits at the first match, the producer dies of
   SIGPIPE (141), and pipefail turns a **passing** check into a failing one. Worst case:
   `ldd x | grep -q "not found"` **passes silently when a dependency is missing**. The audit lints for it.
3b. **A step the gate does not run is a step that is already broken.** `02_preflight.sh` compiled PR #8648's
   Inkling backend as its toolchain proof and kept doing so after the re-base dropped the PR — where it
   fails on upstream's `__shared__ alignas(16)`. It was found only when release 5 ran it by hand. 00, 02,
   05 and 08's dry run are gates now; when you add a step, add it to the audit the same day.
4. **The audit's exit code is meaningless** (it ends with `echo`). Parse the `N failed` line —
   `deploy_release.sh` does.
5. **`server.py` rewrites the run config on start.** An experiment's env can survive its own cleanup, and
   every later "restore from my copy" restores the contaminated copy. Use
   `tools/config_snapshot.py save|verify|restore`, and treat the engine log line
   `VRAM free with everything loaded` — not `/v1/models` — as readiness.
6. **Docs drift more than code.** The recheck that produced release 3 found `README.md` still claiming
   "8-patch series, 37 files" and "31 gates" after the series had grown to 14 patches / 43 files / 30
   gates. A release doc is part of the manifest, so re-cut it after editing.
7. **The step scripts must be RUN, not read.** Running them found three broken checks: `00` checked
   `lsmod` for a built-in amdgpu, `02`'s CMake regex could never match `cmake version 3.28.3`, and `05`
   reported "no gfx803 object" through the SIGPIPE trap. The audit now runs `00` and `05`.
8. **Hardcoded counts go stale.** The audit derives the commit/patch count from git and `ls`; do not add a
   literal "8 patches" anywhere (the old PASS text did, and release 3 fixed it).
9. **`STRATA_WORK`**: if a tool looks at the wrong tree, that variable is the first thing to check.
10. **Single-card configs** are not part of the seven-step happy path; the README documents the
    `--lookup-max-t 8` requirement. Do not "fix" a single-card hang with `STRATA_COMMIT_BATCH=0` — it
    starts but refuses windows >8.

## What a release entry must contain

`release/RELEASES.md` gets a new section at the top: date, engine tip, commit count, patch count, manifest
count, **what changed** (per commit, with the measured effect and the RESULTS number), the numbers table
(old vs new), and any new caveat. `release/README.md`'s header, measured table, provenance and
troubleshooting table must agree with it. Measured claims only; quote interleaved A/B deltas, not single
absolutes, and remember the two regimes (draft acceptance decides ~28 vs ~45 tok/s).

## After deploying

1. `./release/deploy_release.sh --check` → both copies match, audit 0 failed.
2. On the box, from a **cold start**: `q4_check` 4/4, `/v1/models` model id, `/proc` flags.
3. (maintenance only) Update the project memory (`memory/RESULTS.md` for evidence, `LOG.md` for the narrative, `STATE.md`
   for the live truth, `DECISIONS.md` for why), then re-sync the project copy:
   `scp -rq scripts memory release artifacts $$STRATA_HOST:$WORK/project/`
   (or let `deploy_release.sh` do it).
4. Re-run the audit once more after the memory edit — the memory files are gates.

## Quick health checks

```bash
(cd release && ./tools/check_release.sh)               # THIS RELEASE CHECKS OUT  (portable)
grep -c '' release/manifest.sha256                     # 61
ls release/patches/0*.patch | wc -l                    # 15
(cd release/bin && ./verify_bin.sh)                    # PREBUILT ENGINE OK   (on the box;
                                                       #  --static-only elsewhere, exits 2 = not executed here)
git -C $REPO rev-list --count eb6613fa6..HEAD          # 15
git -C $REPO log --oneline -1                          # 6f7944aeb
bash -n release/*.sh release/tools/*.sh                # parse
python3 -m py_compile release/tools/*.py
```

If those disagree with the release docs, the docs are wrong — fix them, re-cut the manifest, deploy,
verify.

## Moving to a new upstream release (the release-4 procedure)

The re-base is a cherry-pick, not a merge, because the tree is meant to be **upstream + our patches only**:

```bash
cd $REPO
git fetch origin main --tags                       # find the tag: git ls-remote --tags origin | sort -V | tail
git worktree add ../strata-<ver> -b gfx803-<ver> <tag-commit>
cd ../strata-<ver>
git cherry-pick -x $(git -C $REPO log --reverse --format=%h <old-base>..<old-branch>)
```
Then **read every conflict against upstream's new structure** — do not resolve to "ours" blindly. At
0.2.34 three conflicts were semantic: run-grouped K/V appends (upstream 0.2.33), the `TreePlan16` plan
(0.2.34), and a rewritten `native_down_lds_kernel` (template params replaced our knob). Then:

1. Build with the documented recipe **plus** `-DSTRATA_BUILD_INKLING2=OFF`, fix what upstream's new code
   needs from this backend (0.2.34 needed three fixes, all in one commit), and commit them as ordinary
   commits of the series.
   Then re-prove the **one-GPU** path too: `tools/make_1card_config.py --config <cfg> --gpu 0` and
   `GPU=0 ./08_verify_one_card.sh` (and `GPU=1`). An engine bump can change the single-stage commit
   behaviour, and the symptom is a hang that looks like a broken model.
2. Proving anything — `q4_check` **4/4**, `battery.py` **14/14**, `bench.py --rounds 5` — before believing
   the port.
3. `git format-patch <new-base>..gfx803-<ver> -o release/patches` (delete the old `0*.patch` first),
   `BASE=<new-base> ./tools/verify_release_series.sh` → `IDENTICAL`.
4. Update **every** literal that pins the base: `release/03_get_strata.sh` (`BASE`), `release/04` (build
   flags), `release/05` (the version it expects), `scripts/audit_all.sh` **and** `release/tools/audit_all.sh`
   (they are compared byte-for-byte), `scripts/verify_release_series.sh` **and** its deployed copy
   (`BASE`, `HEAD_REF`), `release/README.md`, `release/RELEASES.md`, `.pi/SYSTEM.md` ==
   `.pi/system-prompt.md`, `AGENTS.md`, both skills, `strata-kernel-knowledge/README.md`, `memory/STATE.md`.
5. `make_manifest.sh` → `deploy_release.sh` → audit **39/39** → a live `q4_check` 4/4 on a cold start,
   plus `08_verify_one_card.sh --dry-run` and one real card run, and a refreshed `bin/`.

A literal left behind reads as a *failing gate*, not as a stale note: the audit's patch-count gate, its
engine-version gate and `verify_release_series.sh` all pin the base, and all three fired at the 0.2.34
re-base.
