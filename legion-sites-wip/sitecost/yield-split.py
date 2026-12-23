#!/usr/bin/env python3
"""yield-split.py DIR ARM LEAF: samples whose leaf frame contains LEAF (e.g. sched_yield), by the non-libLake
frames between the leaf and the innermost libLake frame and by that frame, in sampled CPU ms a build (50 ms a
sample over the arm's sampled builds, as gate-sites.py)."""
import collections
import glob
import os
import sys


def main():
    d, arm, leaf = sys.argv[1], sys.argv[2], sys.argv[3]
    files = [f for f in sorted(glob.glob(os.path.join(d, f'prof-r*-{arm}.frames'))) if os.path.getsize(f) > 0]
    by = collections.Counter()
    total = 0
    for f in files:
        for line in open(f):
            parts = line.rstrip('\n').split('\t')
            if len(parts) < 3:
                continue
            frames = [x.strip() for x in parts[2].split(' ; ')]
            if not frames or leaf not in frames[0]:
                continue
            total += 1
            below = []
            lake = '(no Lake frame)'
            for fr in frames:
                if ':' not in fr and fr != '?':
                    lake = fr
                    break
                below.append(fr.split('@@')[0].split(':')[-1])
            by[(' < '.join(below[1:3]), lake)] += 1
    builds = len(files)
    print(f'== {arm}: leaf {leaf}: {total * 50 / builds:.0f} ms a build over {builds} builds')
    for (chain, lake), n in by.most_common(25):
        print(f'{n * 50 / builds:8.0f}  {lake}  <= {chain}')


if __name__ == '__main__':
    main()
