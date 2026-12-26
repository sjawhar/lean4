#!/usr/bin/env python3
"""Submit each row of a JSON queue as an l22-laketests gate, record it, then collect them all."""
import json
import os
import pathlib
import re
import subprocess
import sys

root = pathlib.Path('/legion/scratch/tmp/impl-3839')
queue_path = pathlib.Path(sys.argv[1])
out = queue_path.with_suffix('.submitted.jsonl')
rows = json.loads(queue_path.read_text())
done = set()
if out.exists():
    done = {json.loads(line)['id'] for line in out.read_text().splitlines() if line.strip()}
env = os.environ | {
    'POOL_STATE': str(root / 'pool-state'),
    'POOL_CACHE': str(root / 'pool-cache'),
    'POOL_MANAGER_KUBECONFIG': '/legion/scratch/tmp/multikueue-kubeconfig',
    'OMP_SESSION_ID': '01a27165-e401-75d1-9146-605110249f07',
    'OMP_SESSION_TITLE': 'Legion implementer · LINUX-3839 ' + queue_path.stem,
}
collectors = []
failed = 0
for row in rows:
    if row['id'] in done:
        continue
    cmd = ['pool/submit.sh', '--no-wait', '--cut-commit', row['cut']]
    for name, path in row['inputs']:
        cmd += ['--input', f'{name}={path}']
    for key, value in row['env'].items():
        cmd += ['--env', f'{key}={value}']
    cmd += row.get('options', []) + ['l22-laketests']
    proc = subprocess.run(cmd, cwd=root / 'lbp', env=env | {'L22_TC': row['tc']}, text=True,
                          capture_output=True)
    text = proc.stdout + proc.stderr
    run = re.search(r'submit: run (\S+)', text)
    job = re.search(r'created Job (\S+)', text)
    record = {'id': row['id'], 'run': run.group(1) if run else None, 'job': job.group(1) if job else None,
              'rc': proc.returncode}
    with out.open('a') as f:
        f.write(json.dumps(record) + '\n')
    print(json.dumps(record), flush=True)
    if proc.returncode or not job:
        print(text[-3000:], flush=True)
        failed = 1
        break
    log = (root / 'gate-logs')
    log.mkdir(exist_ok=True)
    handle = (log / f"{row['id']}.collect.log").open('w')
    collectors.append((row['id'], subprocess.Popen(['pool/submit.sh', '--collect', record['run']],
                                                   cwd=root / 'lbp', env=env, stdout=handle,
                                                   stderr=subprocess.STDOUT), handle))
    if row.get('wait'):
        name, collector, opened = collectors.pop()
        code = collector.wait()
        opened.close()
        print(json.dumps({'id': name, 'collect_rc': code}), flush=True)
for name, proc, handle in collectors:
    code = proc.wait()
    handle.close()
    print(json.dumps({'id': name, 'collect_rc': code}), flush=True)
sys.exit(failed)
