#!/usr/bin/env python3
"""The hook-arm check before any build.

(1) Each file that is the same at the hook head and at b59c2366 is the same at hook-arm and at #44's new head.
(2) Each file that the hook changes from b59c2366 keeps every hook hunk: the hunks of
    `git diff b59c2366 f6121bbd -- <file>` equal those of `git diff 13c39f4f hook-arm -- <file>`.
Exits 1 when either fails.
"""
import re
import subprocess
import sys

repo = '/legion/scratch/tmp/impl-3839/hookarm/repo'
BASE = 'b59c2366b7a13a2e2aa24efcd156aaf5642ae705'
NEW = '544f033d80bc3b4ab13b5993674a2390e5c91add'
HOOK = 'f6121bbd9656eaeabc8a4165690336fbea627563'
ARM = sys.argv[1]


def git(*args):
    return subprocess.run(['git', '-C', repo, *args], check=True, text=True, capture_output=True,
                          errors='surrogateescape').stdout


def blobs(commit):
    out = {}
    for line in git('ls-tree', '-r', '--full-tree', commit).splitlines():
        meta, path = line.split('\t', 1)
        mode, _, sha = meta.split()
        out[path] = (mode, sha)
    return out


def hunks(a, b, path):
    """The file's hunks, each as its changed lines only, so hunks match wherever their line numbers land."""
    text = git('diff', '--no-renames', '--no-ext-diff', '-U0', a, b, '--', path)
    out, cur = [], None
    for line in text.splitlines():
        if line.startswith('@@'):
            cur = []
            out.append(cur)
        elif cur is not None and line[:1] in '+-' and not line.startswith(('+++ ', '--- ')):
            cur.append(line)
        elif line.startswith('Binary files'):
            out.append([line])
    return [tuple(h) for h in out]


base, new, hook, arm = blobs(BASE), blobs(NEW), blobs(HOOK), blobs(ARM)
paths = set(base) | set(new) | set(hook) | set(arm)
failures = 0
same = [p for p in paths if hook.get(p) == base.get(p)]
bad1 = [p for p in same if arm.get(p) != new.get(p)]
print(f'(1) files the same at f6121bbd and b59c2366: {len(same)}; of them, differing between hook-arm and {NEW[:8]}: '
      f'{len(bad1)}')
for p in sorted(bad1):
    print(f'    DIFFERS {p}: hook-arm={arm.get(p)} {NEW[:8]}={new.get(p)}')
failures += len(bad1)

changed = sorted(p for p in paths if hook.get(p) != base.get(p))
touched_by_44 = {p for p in paths if new.get(p) != base.get(p)}
bad2 = 0
hunk_total = 0
both = [p for p in changed if p in touched_by_44]
for p in changed:
    want = hunks(BASE, HOOK, p)
    got = hunks(NEW, ARM, p)
    hunk_total += len(want)
    if want != got:
        bad2 += 1
        missing = [h for h in want if h not in got]
        print(f'    HUNKS DIFFER {p}: {len(want)} hook hunks, {len(got)} at hook-arm, {len(missing)} missing')
print(f'(2) files the hook changes from b59c2366: {len(changed)} ({hunk_total} hunks); of them also changed by #44: '
      f'{len(both)}; files whose hook hunks differ at hook-arm: {bad2}')
for p in both:
    print(f'    both: {p}')
failures += bad2
print('CHECK PASS' if failures == 0 else f'CHECK FAIL ({failures})')
sys.exit(1 if failures else 0)
