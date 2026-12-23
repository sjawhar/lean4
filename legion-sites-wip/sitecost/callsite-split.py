#!/usr/bin/env python3
"""callsite-split.py DIR ARM LIB FN: samples whose innermost libLake frame is FN, by the address in FN (the PC when
FN is the leaf, else the return address after FN's call), in sampled CPU ms a build. Uses gate-sites.py's Lib and
full_frames on the raw `.samples` files against LIB (the arm's libLake_shared.so)."""
import collections
import glob
import importlib.util
import os
import sys

spec = importlib.util.spec_from_file_location(
    'gs', '/legion/scratch/tmp/impl-3839/hotpath/gate-p1/gate-sites.py')
gs = importlib.util.module_from_spec(spec)
spec.loader.exec_module(gs)


def main():
    d, arm, libpath, fn = sys.argv[1:5]
    lib = gs.Lib(libpath)
    files = [f for f in sorted(glob.glob(os.path.join(d, f'prof-r*-{arm}.samples'))) if os.path.getsize(f) > 0]
    by = collections.Counter()
    for f in files:
        maps = gs.lake_maps(f)
        for line in open(f):
            if not line.startswith('S '):
                continue
            full = gs.full_frames(line, maps, lib)
            if not full:
                continue
            name, addr, leaf = full[0]
            if name == fn:
                by[(hex(addr), leaf)] += 1
    builds = len(files)
    print(f'== {arm} {fn}: {sum(by.values()) * 50 / builds:.0f} ms a build over {builds} builds')
    for (addr, leaf), n in by.most_common(30):
        print(f'{n * 50 / builds:8.0f}  {addr}  {"pc" if leaf else "ret"}')


if __name__ == '__main__':
    main()
