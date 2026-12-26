#!/usr/bin/env python3
"""collect_runs.py LBP_DIR RUN...: collects already-submitted l22-laketests runs into root/pool-state, one collector per
run, for runs whose submitter's own collectors were lost."""
import json
import pathlib
import subprocess
import sys

root = pathlib.Path('/legion/scratch/tmp/impl-3839')
lbp = pathlib.Path(sys.argv[1])
env = {
    'POOL_STATE': str(root / 'pool-state'),
    'POOL_CACHE': str(root / 'pool-cache'),
    'POOL_MANAGER_KUBECONFIG': '/legion/scratch/tmp/multikueue-kubeconfig',
    'OMP_SESSION_ID': '01a27165-e401-75d1-9146-605110249f07',
}
import os
env = os.environ | env
logs = root / 'collect-logs'
logs.mkdir(exist_ok=True)
procs = []
for run in sys.argv[2:]:
    handle = (logs / f'{run}.log').open('w')
    procs.append((run, subprocess.Popen(['pool/submit.sh', '--collect', run], cwd=lbp, env=env, stdout=handle,
                                        stderr=subprocess.STDOUT), handle))
for run, proc, handle in procs:
    code = proc.wait()
    handle.close()
    print(json.dumps({'run': run, 'collect_rc': code}), flush=True)
