#!/usr/bin/env python3
"""slice-compare.py OLD_RESULT NEW_RESULT: compares two slice Jobs' results (each a fetched `result/` directory of
slice-run.sh, one arm each). Prints, per measured build of both, the modules rebuilt and wall time old and new, the
builds where new rebuilds more (with the modules new built that old did not), and the extensions whose state each arm's
modules record (`readstates.txt`), with the counts."""
import json, os, re, sys


def form_dir(result):
    forms = [d for d in os.listdir(result) if d.startswith('F0') and os.path.isdir(os.path.join(result, d))]
    if len(forms) != 1:
        sys.exit(f'{result}: expected one form directory, found {forms}')
    return os.path.join(result, forms[0])


def builds(form):
    rows = {}
    labels = ['cold-1'] + [json.loads(l)['label'] for l in open(os.path.join(form, 'edits.jsonl'))
                           if 'stopped' not in json.loads(l)]
    for label in labels:
        m = json.load(open(os.path.join(form, label + '.json')))
        log = open(os.path.join(form, label + '.log'), errors='replace').read()
        built = set(re.findall(r'Built ([A-Za-z0-9_.\']+)', log))
        rows[label] = (m, built)
    return rows


def readstates(form):
    p = os.path.join(form, 'readstates.txt')
    if not os.path.exists(p):
        return {}
    out = {}
    for line in open(p):
        k, _, v = line.rstrip().rpartition(' ')
        out[k] = int(v)
    return out


old, new = (form_dir(r) for r in sys.argv[1:3])
bo, bn = builds(old), builds(new)
more = []
print(f"{'build':<16} {'old built':>9} {'new built':>9} {'old wall':>9} {'new wall':>9}")
for label in bo:
    if label not in bn:
        print(f'{label:<16} (missing in new)')
        continue
    (mo, so), (mn, sn) = bo[label], bn[label]
    print(f"{label:<16} {mo['modules_built']:>9} {mn['modules_built']:>9} {mo['wall_s']:>9.1f} {mn['wall_s']:>9.1f}"
          f"{'' if mo['exit'] == 0 and mn['exit'] == 0 else '  exit ' + str(mo['exit']) + '/' + str(mn['exit'])}")
    if mn['modules_built'] > mo['modules_built']:
        more.append((label, sorted(sn - so)))
print()
print(f'builds where new rebuilds more: {len(more)}')
for label, extra in more:
    print(f'  {label}: {len(extra)} more, e.g. {extra[:10]}')
ro, rn = readstates(old), readstates(new)
print()
print('readStates: extension, modules recording it old / new')
for k in sorted(set(ro) | set(rn), key=lambda k: -rn.get(k, 0)):
    print(f'  {k}: {ro.get(k, 0)} / {rn.get(k, 0)}')
