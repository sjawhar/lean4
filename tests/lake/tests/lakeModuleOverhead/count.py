#!/usr/bin/env python3
"""Lake's work per module job beyond the work the build shares between its modules, counted, not timed.

`python3 count.py LAKE`: packages of N = 3 and N = 30 modules that each import only Lean, each with its own Lake cache
and store. Per N: a fresh build, where every module's decision finds no entry and every compile's self-check reads the
closure's records, then a build after the build directory is removed, where every decision keeps. Each build's bytes
read and read calls are those `/proc/self/io` adds for the build (the `lake` process and every process it waited for,
the `lean` compiles included), so a slow disk changes none of them. The marginal work of one module, (work at 30 - work
at 3) / 27, must stay under a tenth of the bytes of the toolchain's contribution records (`.qcontrib`): the build reads,
hashes and indexes the closure's records once (`Lake.Usage.Memo`), not once per module job.
"""
import os
import subprocess
import sys
import time

LAKE = sys.argv[1]
SIZES = (3, 30)


def io():
    d = {}
    with open("/proc/self/io") as f:
        for line in f:
            k, v = line.split(":")
            d[k] = int(v)
    return d


def lake_build(pkg, cache, label):
    # Eight compiles at once (`Lake.buildSlotCount`): 30 compiles importing Lean at once exceed a test Job's memory
    env = dict(os.environ, LAKE_CACHE_DIR=cache, LEAN_NUM_THREADS="8")
    env.pop("LAKE_USAGE_DECISIONS", None)
    a = io()
    t = time.monotonic()
    r = subprocess.run([LAKE, "build"], cwd=pkg, env=env, capture_output=True, text=True)
    t = time.monotonic() - t
    b = io()
    if r.returncode != 0:
        print(f"{label}: lake build failed ({r.returncode})\n{r.stdout[-4000:]}\n{r.stderr[-4000:]}")
        sys.exit(1)
    return {"bytes": b["rchar"] - a["rchar"], "reads": b["syscr"] - a["syscr"], "s": t}


def package(n):
    pkg = os.path.abspath(f"work/p{n}")
    os.makedirs(os.path.join(pkg, "P"), exist_ok=True)
    with open(os.path.join(pkg, "lakefile.toml"), "w") as f:
        f.write('name = "p"\ndefaultTargets = ["P"]\n[[lean_lib]]\nname = "P"\nglobs = ["P.+"]\n')
    for i in range(1, n + 1):
        with open(os.path.join(pkg, "P", f"M{i}.lean"), "w") as f:
            f.write(f"import Lean\ndef x{i} := {i}\n")
    return pkg


def main():
    prefix = subprocess.run(["lean", "--print-prefix"], capture_output=True, text=True, check=True).stdout.strip()
    records = 0
    count = 0
    for root, _, files in os.walk(os.path.join(prefix, "lib", "lean")):
        for f in files:
            if f.endswith(".qcontrib"):
                records += os.path.getsize(os.path.join(root, f))
                count += 1
    if count == 0:
        print(f"UNKNOWN: the toolchain at {prefix} has no .qcontrib, so the bound is not defined")
        return 1
    print(f"toolchain records: {count} files, {records} bytes; bound per module: {records // 10} bytes")
    work = {}
    for n in SIZES:
        pkg = package(n)
        cache = os.path.abspath(f"work/cache{n}")
        fresh = lake_build(pkg, cache, f"N={n} fresh")
        subprocess.run(["rm", "-rf", os.path.join(pkg, ".lake", "build")], check=True)
        keep = lake_build(pkg, cache, f"N={n} keep")
        work[n] = {"fresh": fresh, "keep": keep}
        for k, w in work[n].items():
            print(f"N={n} {k}: {w['bytes']} bytes, {w['reads']} read calls, {w['s']:.1f} s")
    small, big = SIZES
    bad = False
    for k in ("fresh", "keep"):
        marginal = (work[big][k]["bytes"] - work[small][k]["bytes"]) // (big - small)
        calls = (work[big][k]["reads"] - work[small][k]["reads"]) // (big - small)
        secs = (work[big][k]["s"] - work[small][k]["s"]) / (big - small)
        ok = marginal < records // 10
        bad = bad or not ok
        print(f"{k}: one more module reads {marginal} bytes in {calls} read calls ({secs:.2f} s of wall time), "
              f"{'under' if ok else 'NOT under'} the bound {records // 10}")
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main())
