#!/usr/bin/env python3
"""decision-reasons.py RUN_DIR LABEL: for a traced slice run with arms F0U1 and F0B1, compares the modules each arm
rebuilt at build LABEL (for example h10-e371c142) and counts, per arm, the reason of each module's decision line
(`usage cutoff: decision M: compile: REASON`), and of the `usage cutoff: key M: none: REASON` refusals. Prints the
fix-only and base-only modules with their reasons. The logs are streamed from RUN_DIR/result.tar.zst (slice-member.sh),
never extracted."""
import collections, json, os, re, subprocess, sys

run, label = sys.argv[1], sys.argv[2]
here = os.path.dirname(os.path.abspath(__file__))
DEC = re.compile(r'usage cutoff: decision (\S+): (\w+)(?:: (.*))?$')
KEY = re.compile(r'usage cutoff: key (\S+): none: (.*)$')


def arm_data(arm):
    built = set(json.load(open(os.path.join(run, 'result', arm, f'{label}.json')))['built'])
    dec, key = {}, {}
    p = subprocess.Popen([os.path.join(here, 'slice-member.sh'), run, f'{arm}/{label}.log'], stdout=subprocess.PIPE,
                         text=True, errors='replace')
    for line in p.stdout:
        if 'usage cutoff: ' not in line:
            continue
        line = line.rstrip('\n')
        m = DEC.search(line)
        if m:
            dec.setdefault(m.group(1), (m.group(2), m.group(3) or ''))
            continue
        m = KEY.search(line)
        if m:
            key.setdefault(m.group(1), m.group(2))
    p.wait()
    return built, dec, key


def shape(reason):
    return re.sub(r'\b[A-Z_][\w]*(?:\.[\w\'«»]+)+', 'M', reason)[:160]


u_built, u_dec, u_key = arm_data('F0U1')
b_built, b_dec, b_key = arm_data('F0B1')
print(f'{label}: base rebuilt {len(u_built)}, fix rebuilt {len(b_built)}, base-only {len(u_built - b_built)}, '
      f'fix-only {len(b_built - u_built)}')
for name, built, dec in (('base', u_built, u_dec), ('fix', b_built, b_dec)):
    c = collections.Counter(shape(dec.get(m, ('(no decision line)', ''))[1] or dec.get(m, ('(no decision line)',))[0])
                            for m in built)
    print(f'-- {name}: first decision reason of each rebuilt module')
    for r, n in c.most_common():
        print(f'   {n:6d}  {r}')
fix_only = sorted(b_built - u_built)
c = collections.Counter(shape(b_dec.get(m, ('(no decision line)', ''))[1]) for m in fix_only)
print('-- fix-only modules by reason')
for r, n in c.most_common():
    print(f'   {n:6d}  {r}')
print('-- fix-only modules whose reason does not name specCacheExt:')
for m in fix_only:
    r = b_dec.get(m, ('(no decision line)', ''))[1]
    if 'specCacheExt' not in r:
        print('  ', m, '|', r[:200])
print('-- base-only modules:')
for m in sorted(u_built - b_built):
    print('  ', m, '|', u_dec.get(m), '|', b_dec.get(m))
same = sorted(u_built & b_built)
print(f'-- modules both rebuilt: {len(same)}; with the same reason: '
      f'{sum(1 for m in same if u_dec.get(m) == b_dec.get(m))}')
for m in same:
    if u_dec.get(m) != b_dec.get(m):
        print('  ', m, '| base', u_dec.get(m), '| fix', b_dec.get(m))
for name, key in (('base', u_key), ('fix', b_key)):
    c = collections.Counter(shape(r) for r in key.values())
    print(f'-- {name}: key refusals {sum(c.values())}', c.most_common(5))
