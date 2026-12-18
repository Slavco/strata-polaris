#!/usr/bin/env python3
import re, sys
import os
_W = os.environ.get("STRATA_WORK", os.path.expanduser("~/inferencepolaris"))
LOG = os.environ.get(
    "STRATA_ENGINE_LOG",
    os.path.join(_W, "strata-pr8648/terminal/strata-qwen4-35b-a3b-gsq-rco-iq3_s.log"))
lines = open(LOG, errors="replace").read().splitlines()
fl_idx = [i for i, l in enumerate(lines) if "Memory access fault" in l]
fi = fl_idx[-1]
m = re.search(r"address (0x[0-9a-f]+)", lines[fi]); fault = int(m.group(1), 16)
node = int(re.search(r"node-(\d+)", lines[fi]).group(1)); gpu = node - 1
prev_fault = fl_idx[-2] if len(fl_idx) >= 2 else 0
print(f"fault {hex(fault)} on GPU {gpu} at line {fi} (prev fault at {prev_fault})")
allocs = []
for i in range(prev_fault, fi):
    m = re.match(r"native dense alloc: dev (\d+) ptr (0x[0-9a-f]+) bytes (\d+)", lines[i].strip())
    if m and int(m.group(1)) == gpu:
        allocs.append((int(m.group(2), 16), int(m.group(3))))
print(f"GPU-{gpu} allocations in this run: {len(allocs)}")
inside = [(p, b) for (p, b) in allocs if p <= fault < p + b]
for p, b in inside:
    print(f"  fault INSIDE: ptr {hex(p)} bytes {b} (offset {fault - p})")
below = [a for a in allocs if a[0] + a[1] <= fault]
above = [a for a in allocs if a[0] > fault]
if below:
    p, b = below[-1]
    print(f"  nearest below: {hex(p)} (+{b} B) ends {hex(p+b)}; over-read past end: {fault - (p+b)} B")
if above:
    p, b = above[0]
    print(f"  nearest above: {hex(p)} (+{b} B); gap from the fault: {p - fault} B")
