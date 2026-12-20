import json
import os
import sys

base = '/work/jobtpl-relint/runs'
print('| Job | Head | What | Request (mem / CPU) | Peak memory | CPU mean / p95 | Result |')
print('|---|---|---|---|---|---|---|')
for d in sys.argv[1:]:
    p = os.path.join(base, d)
    inp = json.load(open(f'{p}/inputs.json'))
    job = json.load(open(f'{p}/build-job.json'))
    name = open(f'{p}/job-record.txt').read().split('\t')[1].strip().replace('job.batch/', '')
    req = job['spec']['template']['spec']['containers'][0]['resources']['requests']
    try:
        peak = f"{int(open(f'{p}/result/memory-peak.txt').read()) / 2**30:.2f} GiB"
    except Exception:
        peak = 'UNKNOWN (no memory.peak)'
    try:
        c = open(f'{p}/result/cpu-use.txt').read().split()
        cpu = f'{c[3]} / {c[5]}' if c[0] == 'intervals' and c[1] != '0' else 'UNKNOWN'
    except Exception:
        cpu = 'UNKNOWN (not sampled)'
    try:
        res = open(f'{p}/result/result.txt').read().split('\n')[0]
    except Exception:
        res = 'not fetched'
    what = sys.argv[0] and inp['mode']
    print(f"| {name} | {inp['source_revision'][:10]} | {what} | {req.get('memory')} / {req.get('cpu')} | {peak} | {cpu} | {res} |")
