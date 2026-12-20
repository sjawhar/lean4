#!/usr/bin/env python3
"""Make a Lean source tarball of COMMIT from the lean4 clone REPO, with a minimal shallow .git whose HEAD is COMMIT
(commit and root tree objects only), so that `git rev-parse HEAD` and Lean's githash work in a build Job.

Streams: `git archive` into tarfile's stream mode into `zstd`, one member at a time, so the process holds no whole
archive (the pod's in-process memory limit is 1 GiB).

Usage: mksrc.py REPO COMMIT OUT.tar.zst
"""
import subprocess
import sys
import tarfile
import io
import zlib

repo, commit, out = sys.argv[1:]
commit = subprocess.check_output(['git', '-C', repo, 'rev-parse', commit + '^{commit}'], text=True).strip()
tree = subprocess.check_output(['git', '-C', repo, 'rev-parse', commit + '^{tree}'], text=True).strip()


def loose(kind, oid):
    body = subprocess.check_output(['git', '-C', repo, 'cat-file', kind, oid])
    return zlib.compress(f'{kind} {len(body)}\0'.encode() + body)


extra = {
    './.git/HEAD': b'ref: refs/heads/source\n',
    './.git/config': b'[core]\n\trepositoryformatversion = 0\n\tbare = false\n',
    './.git/refs/heads/source': (commit + '\n').encode(),
    './.git/shallow': (commit + '\n').encode(),
    f'./.git/objects/{commit[:2]}/{commit[2:]}': loose('commit', commit),
    f'./.git/objects/{tree[:2]}/{tree[2:]}': loose('tree', tree),
}
archive = subprocess.Popen(['git', '-C', repo, 'archive', '--format=tar', '--prefix=./', commit], stdout=subprocess.PIPE)
# -19 had not finished after 4 minutes on a 2-CPU session pod.
zstd = subprocess.Popen(['zstd', '-q', '-3', '-T0', '-o', out, '-f'], stdin=subprocess.PIPE)
with tarfile.open(fileobj=archive.stdout, mode='r|') as src, \
        tarfile.open(fileobj=zstd.stdin, mode='w|', format=tarfile.PAX_FORMAT) as dst:
    for m in src:
        dst.addfile(m, src.extractfile(m) if m.isfile() else None)
    dirs = sorted({p.rsplit('/', 1)[0] for p in extra} | {'./.git/refs', './.git/objects'})
    for d in dirs:
        ti = tarfile.TarInfo(d)
        ti.type, ti.mode = tarfile.DIRTYPE, 0o755
        dst.addfile(ti)
    for path, data in extra.items():
        ti = tarfile.TarInfo(path)
        ti.size, ti.mode = len(data), 0o644
        dst.addfile(ti, io.BytesIO(data))
zstd.stdin.close()
if archive.wait() != 0 or zstd.wait() != 0:
    sys.exit(f'mksrc: git archive exited {archive.returncode}, zstd exited {zstd.returncode}')
print(commit, tree)
