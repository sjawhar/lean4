#!/usr/bin/env python3
"""Usage: wait_model.py <count> <grep-regex> <submitted.jsonl>...: wait until <count> runs are submitted and each has a
record or ended, then print each run's patch failures, per-directory rc, and every test log's lines matching the regex."""
import json
import pathlib
import re
import subprocess
import sys
import tempfile
import time

pools = [pathlib.Path('/legion/scratch/tmp/impl-3839/pool-state'),
         pathlib.Path('/legion/scratch/tmp/impl-3839/gate-runtime/pool-state')]
count, pattern, files = int(sys.argv[1]), re.compile(sys.argv[2]), [pathlib.Path(f) for f in sys.argv[3:]]


def runs():
    out = {}
    for path in files:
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


def ended(run):
    p = find(run, 'pool.json')
    return json.loads(p.read_text()).get('ended') if p else None


def collecting(run):
    return subprocess.run(['pgrep', '-f', f'collect {run}'], capture_output=True).returncode == 0


while True:
    r = runs()
    if len(r) >= count and all(find(run, 'out', 'record.tar.zst') or (ended(run) and not collecting(run))
                               for run in r.values()):
        break
    time.sleep(60)

for name, run in sorted(runs().items()):
    print(f'== {name} {run}')
    f = find(run, 'out', 'record.tar.zst')
    if not f:
        print(f'   no record: {ended(run)}')
        continue
    with tempfile.TemporaryDirectory(dir='/legion/scratch/tmp') as t:
        subprocess.run(['tar', '-I', 'zstd', '-xf', str(f), '-C', t], check=True)
        tp = pathlib.Path(t)
        for line in (tp / 'patches.tsv').read_text().splitlines():
            if line and not line.endswith('\t0'):
                print('   patch failed:', line)
        for line in (tp / 'results.tsv').read_text().splitlines()[1:]:
            d, _, rc = line.split('\t')[:3]
            print(f'   {d} rc={rc}')
        for log in sorted((tp / 'tests').glob('*.log')):
            print(f'   -- {log.name}')
            lines = [x for x in log.read_text(errors='replace').splitlines() if pattern.search(x)]
            for x in lines[:40]:
                print('     ' + x[:260])
            if len(lines) > 40:
                print(f'     ... {len(lines) - 40} more matching lines')
        build = tp / 'lake-build.log'
        if build.exists():
            errs = [x for x in build.read_text(errors='replace').splitlines() if 'error' in x.lower()]
            for x in errs[:10]:
                print('   build: ' + x[:240])
