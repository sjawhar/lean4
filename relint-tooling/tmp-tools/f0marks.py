#!/usr/bin/env python3
"""f0marks.py RUN_DIR ARM LABEL...: from the traced F0 logs (jobtpl-cutmod's slice-member.sh), the modules whose own
usage record names a reader past the seal (decision "its compile read imported data past the seal (...)"), with the
readers the decision names, and for each such module how many decisions name it as the closure module that compiled
them. Prints UNKNOWN for a label whose log it could not read or that has no decision line at all."""
import collections, os, re, subprocess, sys

run, arm, labels = sys.argv[1], sys.argv[2], sys.argv[3:]
H = '/work/jobtpl-cutmod'
DEC = re.compile(r'usage cutoff: decision (\S+): (\w+)(?:: (.*))?$')
OWN = re.compile(r'^its compile read imported data past the seal \((.*)\)$')
CLO = re.compile(r'^(\S+), of its closure, (.*)$')
for label in labels:
    p = subprocess.Popen([os.path.join(H, 'slice-member.sh'), run, f'{arm}/{label}.log'], stdout=subprocess.PIPE,
                         text=True, errors='replace')
    own, via, reasons, n = {}, collections.Counter(), collections.Counter(), 0
    for line in p.stdout:
        if 'usage cutoff: decision ' not in line:
            continue
        m = DEC.search(line.rstrip('\n'))
        if not m:
            continue
        n += 1
        mod, verdict, why = m.group(1), m.group(2), m.group(3) or ''
        if (o := OWN.match(why)):
            own.setdefault(mod, o.group(1))
        elif (c := CLO.match(why)):
            via[c.group(1)] += 1
            reasons[re.sub(r'\(.*\)', '(...)', c.group(2))[:100]] += 1
    p.wait()
    if n == 0:
        print(f'{label}\tUNKNOWN: no decision line (exit {p.returncode})')
        continue
    print(f'== {arm} {label}: {n} decisions; {len(own)} modules name a reader themselves; '
          f'{sum(via.values())} decisions compile through a closure module')
    for r, k in reasons.most_common(6):
        print(f'   closure reason x{k}: {r}')
    for mod, readers in sorted(own.items(), key=lambda kv: -via[kv[0]]):
        print(f'   {mod}\tclosure-compiled={via[mod]}\treaders: {readers[:300]}')
    others = [m for m in via if m not in own]
    for m in sorted(others, key=lambda m: -via[m])[:15]:
        print(f'   (closure module without an own-reader decision in this build) {m}\tclosure-compiled={via[m]}')
