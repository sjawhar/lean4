#!/usr/bin/env python3
"""Print each v8 run's per-directory verdict and failing checks, from the queues named on the command line."""
import json
import pathlib
import subprocess
import sys
import tempfile

q = pathlib.Path('/legion/scratch/tmp/impl-3839/regcases/pcode/runtime/q')
pools = [pathlib.Path('/legion/scratch/tmp/impl-3839/gate-runtime/pool-state'),
         pathlib.Path('/legion/scratch/tmp/impl-3839/pool-state')]


def runs(names):
    out = {}
    for name in names:
        path = q / name
        if path.exists():
            for line in path.read_text().splitlines():
                if line.strip():
                    rec = json.loads(line)
                    if rec.get('run'):
                        out[rec['id']] = rec['run']
    return out


def find(run, *parts):
    for pool in pools:
        f = pool.joinpath(run, *parts)
        if f.exists():
            return f
    return None


for row, run in sorted(runs(sys.argv[1:]).items()):
    f = find(run, 'out', 'record.tar.zst')
    print(f'== {row} {run}')
    if not f:
        pool = find(run, 'pool.json')
        print(f'   no record: {json.loads(pool.read_text()).get("ended") if pool else "running"}')
        continue
    with tempfile.TemporaryDirectory(dir='/legion/scratch/tmp') as t:
        subprocess.run(['tar', '-I', 'zstd', '-xf', str(f), '-C', t], check=True)
        tp = pathlib.Path(t)
        patches = (tp / 'patches.tsv').read_text().split('\n') if (tp / 'patches.tsv').exists() else []
        bad = [p for p in patches if p and not p.endswith('\t0')]
        if bad:
            print('   patch failed:', bad)
        results = tp / 'results.tsv'
        if not results.exists():
            print('   no results.tsv:', sorted(p.name for p in tp.iterdir()))
            continue
        for line in results.read_text().splitlines()[1:]:
            d, _, rc = line.split('\t')[:3]
            log = tp / 'tests' / f'{d}.1.log'
            text = log.read_text(errors='replace').splitlines() if log.exists() else []
            fails = [x for x in text if x.startswith('FAIL') or 'checks, ' in x or ' tables, ' in x
                     or ' controls, ' in x or x.startswith('case lakeInline') or '.lean:' in x and 'error' in x]
            print(f'   {d} rc={rc}')
            for x in fails[:10]:
                print('     ' + x[:260])
