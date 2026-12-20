#!/usr/bin/env python3
"""seal-b1-classes.py < LOG: the compiles the log-only B'1 prototype flags (with the exemption stand-ins), split by the
class of the non-exempt reason that flags them, and, when the log has SEAL-B1-STORED lines (prototype 3445f1510d and
later), the full rule-4 form: a compile is flagged when its own run is (`own`, which leaves out unchecked additions) or
when it read entries of a flagged module (`composed`); a missing marker is reported as unknown."""
import collections, re, sys

src = re.compile(r'SEAL-B1-SRC module=(\S+) src=(\S+) srcModule=(\S+) why=(.*)$')
stored_re = re.compile(r'SEAL-B1-STORED module=(\S+) own=(\d) composed=(\d) entries=(\d+) stored=(\S*) unknown=(\S*)')
mods = set()
per = collections.defaultdict(set)
srcs_by_class = collections.defaultdict(collections.Counter)
stored = {}
for line in sys.stdin:
    line = line.rstrip('\n')
    m = re.search(r'SEAL-B1 module=(\S+) ', line)
    if m:
        mods.add(m.group(1))
        continue
    m = stored_re.search(line)
    if m:
        stored[m.group(1)] = (m.group(2) == '1', m.group(3) == '1', int(m.group(4)),
                              [x for x in m.group(5).split(',') if x], [x for x in m.group(6).split(',') if x])
        continue
    m = src.search(line)
    if not m:
        continue
    mod, s, smod, why = m.groups()
    for w in (w.strip() for w in why.split(';')):
        if w.endswith('[exempt]'):
            continue
        if 'proof into' in w:
            cls = 'cast-argument proof (narrow rule 4)'
        elif w.startswith('whole value depends'):
            cls = 'whole value (rule 4 (a)+(b))'
        elif 'addDeclWithoutChecking' in w:
            cls = 'addDeclWithoutChecking (static rule 5)'
        else:
            cls = 'other: ' + w[:70]
        per[cls].add(mod)
        srcs_by_class[cls][(s, smod)] += 1
if not mods:
    print('UNKNOWN: no SEAL-B1 line')
    sys.exit(0)
mach = {m for m in mods if m.split('.')[0] not in ('Batteries', 'Iris', 'Qq')}
print('compiles', len(mods), 'machcsl', len(mach))
for cls, s in sorted(per.items(), key=lambda kv: -len(kv[1])):
    print(f'{len(s):6d} ({len(s & mach)} machcsl)  {cls}')
    for (sname, smod), n in srcs_by_class[cls].most_common(6):
        print(f'           {n:6d}  {sname}  [{smod}]')
union = lambda sets: set().union(*sets) if sets else set()
sound = union([s for c, s in per.items() if not c.startswith('cast-argument') and not c.startswith('addDecl')])
print(f'rule 4 (a)+(b), rule 5 by destination (no F0 site reaches a code-running environment), other primitives: '
      f'{len(sound)} ({len(sound & mach)} machcsl)')
if stored:
    own = {m for m, v in stored.items() if v[0]}
    comp = {m for m, v in stored.items() if v[1]}
    unk = {m for m, v in stored.items() if v[4]}
    print(f'STORED lines: {len(stored)}; own={len(own)} ({len(own & mach)} machcsl); composed (adds rule 4 (c)) = '
          f'{len(comp)} ({len(comp & mach)} machcsl); with an unknown marker: {len(unk)} ({len(unk & mach)} machcsl); '
          f'composed or unknown: {len(comp | unk)} ({len((comp | unk) & mach)} machcsl)')
    via = collections.Counter()
    for m, v in stored.items():
        if v[1] and not v[0]:
            for x in v[3]:
                via[x] += 1
    print('modules whose markers flag the most stored-only compiles:')
    for x, n in via.most_common(10):
        print(f'  {n:6d}  {x}')
