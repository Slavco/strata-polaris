#!/usr/bin/env python3
"""check_affinity.py — is the CPU isolation actually holding, read from /proc?

The rule this project learned the hard way: never verify isolation from the flag list, and never from
the engine's MAIN thread either - the engine deliberately re-pins that one onto a single host core, so
/proc/<pid>/status reads e.g. "24" on a perfectly isolated process. What matters is whether ANY thread of
ours can be scheduled on the SMT siblings we excluded from the mask (they steal execution units from the
pool workers).

    check_affinity.py                      # mask 0-23, the running engine
    check_affinity.py --mask 0-23 --pid N  # explicit
    check_affinity.py --all                # every process of our server tree, not just the engine

Exit 0 = no thread of the target can run on an excluded CPU. Exit 1 = at least one can.
"""
import argparse, os, pathlib, subprocess, sys


def parse_mask(text: str) -> set:
    """'0-23,48' -> {0..23, 48}.  '0-47' on a 48-cpu box = unrestricted."""
    out = set()
    for part in text.strip().split(","):
        part = part.strip()
        if not part:
            continue
        if "-" in part:
            a, _, b = part.partition("-")
            try:
                out.update(range(int(a), int(b) + 1))
            except ValueError:
                pass
        else:
            try:
                out.add(int(part))
            except ValueError:
                pass
    return out


def cpu_count() -> int:
    try:
        return os.cpu_count() or 1
    except Exception:
        return 1


def pids_of_tree(root: int) -> list:
    """root + all descendants (the server.py parent, the engine, strata-vision)."""
    children = {}
    for pid in [p for p in os.listdir("/proc") if p.isdigit()]:
        try:
            stat = pathlib.Path(f"/proc/{pid}/stat").read_text()
            ppid = int(stat.rsplit(")", 1)[1].split()[1])
            children.setdefault(ppid, []).append(int(pid))
        except Exception:
            continue
    seen, stack = [], [root]
    while stack:
        p = stack.pop()
        if p in seen:
            continue
        seen.append(p)
        stack.extend(children.get(p, []))
    return seen


def thread_masks(pid: int) -> dict:
    out = {}
    base = pathlib.Path(f"/proc/{pid}/task")
    if not base.is_dir():
        return out
    for t in base.iterdir():
        try:
            for line in (t / "status").read_text(errors="replace").splitlines():
                if line.startswith("Cpus_allowed_list:"):
                    name = (t / "comm").read_text(errors="replace").strip()
                    out[t.name] = (line.split(":", 1)[1].strip(), name)
                    break
        except Exception:
            continue
    return out


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--mask", default="0-23")
    ap.add_argument("--pid", type=int, default=0)
    ap.add_argument("--all", action="store_true", help="check the whole server process tree")
    ap.add_argument("--verbose", action="store_true")
    a = ap.parse_args()

    allowed = parse_mask(a.mask)
    all_cpus = set(range(cpu_count()))
    excluded = all_cpus - allowed
    if not excluded:
        print(f"  the mask covers every cpu ({a.mask}) - nothing is being excluded")
        return 0

    pid = a.pid
    if not pid:
        out = subprocess.run(["pgrep", "-f", "serve/[s]erver.py"], capture_output=True, text=True).stdout.split()
        if not out:
            out = subprocess.run(["pgrep", "-x", "strata-host"], capture_output=True, text=True).stdout.split()
        if not out:
            print("  no server/engine process is running - nothing to check")
            return 0
        pid = int(out[0])

    targets = pids_of_tree(pid) if a.all else [pid]
    if a.all:
        eng = subprocess.run(["pgrep", "-x", "strata-host"], capture_output=True, text=True).stdout.split()
        for e in eng:
            if int(e) not in targets:
                targets.extend(pids_of_tree(int(e)))

    bad, hist, nthreads = [], {}, 0
    for p in dict.fromkeys(targets):
        for tid, (m, comm) in thread_masks(p).items():
            nthreads += 1
            hist[m] = hist.get(m, 0) + 1
            if parse_mask(m) & excluded:
                bad.append((p, tid, comm, m))

    print(f"  mask {a.mask}: {len(allowed)} cpus allowed, {len(excluded)} excluded "
          f"(the SMT siblings), {nthreads} threads checked across {len(set(targets))} processes")
    for m, c in sorted(hist.items(), key=lambda x: -x[1])[:5]:
        print(f"    {c:4d} threads with mask {m}")
    if bad:
        print(f"  FAIL: {len(bad)} thread(s) can run on an excluded cpu:")
        for p, tid, comm, m in bad[:12]:
            print(f"    pid {p} tid {tid} {comm[:24]:24s} mask {m}")
        return 1
    print("  ok: no thread of ours can be scheduled on an excluded cpu")
    return 0


if __name__ == "__main__":
    sys.exit(main())
