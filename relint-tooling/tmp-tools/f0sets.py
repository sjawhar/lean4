#!/usr/bin/env python3
"""f0sets.py RUN_DIR [BASE_SETS]: per build label, the modules arm U (v5 base) and arm B (the head) rebuilt, and each
module only one arm rebuilt, with B's decision reason classified as the sealed-reader rule's cases. Reads
RUN_DIR/result/F0{U,B}1/<label>.json; streams the traced logs with jobtpl-cutmod's slice-member.sh. Prints UNKNOWN for
a label it could not read, and fails if it read no label at all."""
import glob, json, os, re, subprocess, sys

run = sys.argv[1]
H = '/work/jobtpl-cutmod'
DEC = re.compile(r'usage cutoff: decision (\S+): (\w+)(?:: (.*))?$')
CLASSES = [
    ('own record names a reader', re.compile(r'^its compile read imported data past the seal')),
    ('closure holds a reader module', re.compile(r', of its closure, read imported data past the seal')),
    ('closure holds a module with no record', re.compile(r', of its closure, has no usage record Lake can read')),
    ('closure holds an incomplete record', re.compile(r', of its closure, has a usage record that may')),
]


def built(arm, label):
    p = os.path.join(run, 'result', arm, f'{label}.json')
    return set(json.load(open(p))['built']) if os.path.exists(p) else None


def decisions(arm, label):
    dec = {}
    p = subprocess.Popen([os.path.join(H, 'slice-member.sh'), run, f'{arm}/{label}.log'], stdout=subprocess.PIPE,
                         text=True, errors='replace')
    for line in p.stdout:
        if 'usage cutoff: decision ' not in line:
            continue
        m = DEC.search(line.rstrip('\n'))
        if m:
            dec.setdefault(m.group(1), (m.group(2), m.group(3) or ''))
    p.wait()
    return dec


def classify(reason):
    for name, rx in CLASSES:
        if rx.search(reason):
            return name
    return 'other: ' + re.sub(r'\b[A-Z_][\w]*(?:\.[\w\'«»]+)+', 'M', reason)[:120]


labels = sorted({os.path.basename(f)[:-5] for f in glob.glob(os.path.join(run, 'result', 'F0*1', '*.json'))
                 if not f.endswith('.analysis.json')})
if not labels:
    print(f'UNKNOWN: no build label under {run}/result/F0U1 or F0B1')
    sys.exit(2)
for label in labels:
    u, b = built('F0U1', label), built('F0B1', label)
    if u is None or b is None:
        print(f'{label}\tUNKNOWN: U={"missing" if u is None else len(u)} B={"missing" if b is None else len(b)}')
        continue
    extra, missing = sorted(b - u), sorted(u - b)
    print(f'{label}\tbase={len(u)}\thead={len(b)}\tbase_only={len(missing)}\thead_only={len(extra)}')
    if extra or missing:
        dec = decisions('F0B1', label)
        counts = {}
        for m in extra:
            c = classify(dec.get(m, ('?', 'no decision line'))[1])
            counts.setdefault(c, []).append(m)
        for c, ms in sorted(counts.items(), key=lambda kv: -len(kv[1])):
            print(f'  head-only {len(ms)}: {c}: e.g. {ms[:3]}')
            for m in ms[:3]:
                print(f'    {m}: {dec.get(m, ("?", ""))[1][:220]}')
        for m in missing[:10]:
            print(f'  base-only: {m}: head decided {dec.get(m, ("?", "no decision line"))}')
