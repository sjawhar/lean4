#!/usr/bin/env python3
"""fetch-split.py DIR ARM FN [FN...]: for samples whose innermost libLake frame is one of FN, count the leaf chain below
it (the non-libLake frames between the PC and that frame, innermost first), in sampled CPU ms a build. Reads the
symbolized `.frames` files (`t TAB tid TAB leaf ; frame ; ...`, innermost first) of the arm's sampled rounds, at
50 ms a sample, as gate-sites.py does. Only the frames inward of the first libLake frame are read, so stale return
addresses further out do not count."""
import collections
import glob
import os
import sys


def main():
    d, arm, fns = sys.argv[1], sys.argv[2], set(sys.argv[3:])
    files = sorted(glob.glob(os.path.join(d, f'prof-r*-{arm}.frames')))
    files = [f for f in files if os.path.getsize(f) > 0]
    chains = collections.Counter()
    tops = collections.Counter()
    for f in files:
        for line in open(f):
            parts = line.rstrip('\n').split('\t')
            if len(parts) < 3:
                continue
            frames = [x.strip() for x in parts[2].split(' ; ')]
            below = []
            for fr in frames:
                if ':' not in fr and fr != '?':
                    if fr in fns:
                        chains[(fr, ' < '.join(below[:3]) or '(own code)')] += 1
                        tops[fr] += 1
                    break
                below.append(fr.split('@@')[0])
    builds = len(files)
    print(f'== {arm}: {builds} sampled builds; ms a build = samples x 50 / builds')
    for fn, n in tops.most_common():
        print(f'{n * 50 / builds:8.0f}  {fn}')
    for (fn, chain), n in chains.most_common(40):
        print(f'{n * 50 / builds:8.0f}  {fn} <= {chain}')


if __name__ == '__main__':
    main()
