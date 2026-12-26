#!/usr/bin/env python3
"""Wait for the 28 v7 mutation-row runs, then print each row's per-directory verdict and failing checks."""
import json
import pathlib
import subprocess
import tarfile
import tempfile
import time

q = pathlib.Path('/legion/scratch/tmp/impl-3839/regcases/pcode/runtime/q')
pools = [pathlib.Path('/legion/scratch/tmp/impl-3839/pool-state'),
         pathlib.Path('/legion/scratch/tmp/impl-3839/gate-runtime/pool-state')]


def runs():
    out = {}
    for name in ['q-rows7-a.submitted.jsonl', 'q-rows7-rest.submitted.jsonl']:
        path = q / name
        if path.exists():
            for line in path.read_text().splitlines():
                if line.strip():
                    rec = json.loads(line)
                    out[rec['id']] = rec['run']
    return out


def record(run):
    for pool in pools:
        f = pool / run / 'out' / 'record.tar.zst'
        if f.exists():
            return f
    return None


def ended(run):
    for pool in pools:
        p = pool / run / 'pool.json'
        if p.exists() and json.loads(p.read_text()).get('ended'):
            return json.loads(p.read_text())['ended']
    return None


def collecting(run):
    return subprocess.run(['pgrep', '-f', f'collect {run}'], capture_output=True).returncode == 0


while True:
    r = runs()
    pending = [i for i, run in r.items() if run and not record(run) and (collecting(run) or not ended(run))]
    if len(r) >= 28 and not pending:
        break
    time.sleep(120)

for row, run in sorted(runs().items()):
    f = record(run)
    print(f'== {row} {run}')
    if not f:
        print(f'   no record: {ended(run)}')
        continue
    with tempfile.TemporaryDirectory(dir='/legion/scratch/tmp') as t:
        subprocess.run(['tar', '-I', 'zstd', '-xf', str(f), '-C', t], check=True)
        tp = pathlib.Path(t)
        patches = (tp / 'patches.tsv').read_text().split('\n')
        bad = [p for p in patches if p and not p.endswith('\t0')]
        if bad:
            print('   patch failed:', bad)
        for line in (tp / 'results.tsv').read_text().splitlines()[1:]:
            d, _, rc = line.split('\t')[:3]
            log = tp / 'tests' / f'{d}.1.log'
            text = log.read_text(errors='replace').splitlines() if log.exists() else []
            fails = [x for x in text if x.startswith('FAIL') or 'checks, ' in x or ' tables, ' in x
                     or x.startswith('case lakeInline') or 'error: ' in x and 'expected' in x]
            print(f'   {d} rc={rc}')
            for x in fails[:8]:
                print('     ' + x[:220])
