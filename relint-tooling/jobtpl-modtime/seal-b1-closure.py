#!/usr/bin/env python3
"""seal-b1-closure.py EDGES.tsv.gz < LOG: the cost of (c) as a closure rule over marked modules. A module is marked when
its own run is flagged (`SEAL-B1-STORED ... own=1`); a compile is flagged when it is marked or any module of its import
closure is. The import graph is the header-parse graph of the machcsl closure (seal-survey-data/s5-edges.tsv.gz),
restricted to the compiles the log reports. Prints the counts beside the entry-read form (`composed=1`)."""
import collections, gzip, re, sys

edges_path = sys.argv[1]
stored = {}
pat = re.compile(r'SEAL-B1-STORED module=(\S+) own=(\d) composed=(\d) ')
imp_pat = re.compile(r' imports=(\S*)$')
logged = {}
for line in sys.stdin:
    m = pat.search(line)
    if m:
        stored[m.group(1)] = (m.group(2) == '1', m.group(3) == '1')
        i = imp_pat.search(line.rstrip('\n'))
        if i:
            logged[m.group(1)] = [x for x in i.group(1).split(',') if x]
if not stored:
    print('UNKNOWN: no SEAL-B1-STORED line')
    sys.exit(0)
imports = collections.defaultdict(list)
source = 'the compiles\' own headers (imports= in the log)'
if logged:
    for a, bs in logged.items():
        imports[a] = [b for b in bs if b in stored]
else:
  source = edges_path
  with gzip.open(edges_path, 'rt') as f:
    next(f)
    for line in f:
        a, b = line.rstrip('\n').split('\t')[:2]
        if a in stored and b in stored:
            imports[a].append(b)
missing = [m for m in stored if m not in imports and not m.startswith(('Init', 'Std', 'Lean', 'Lake'))]
marked = {m for m, v in stored.items() if v[0]}
importers = collections.defaultdict(list)
for a, bs in imports.items():
    for b in bs:
        importers[b].append(a)
closure = set(marked)
todo = list(marked)
while todo:
    x = todo.pop()
    for y in importers.get(x, ()):
        if y not in closure:
            closure.add(y)
            todo.append(y)
mach = {m for m in stored if m.split('.')[0] not in ('Batteries', 'Iris', 'Qq')}
entry = {m for m, v in stored.items() if v[1]}
print(f'graph: {source}; compiles {len(stored)} (machcsl tree {len(mach)}); modules with no import edge: {len(missing)}')
print(f'marked (own run flagged): {len(marked)} ({len(marked & mach)} machcsl)')
print(f'(c) entry-read form: {len(entry)} ({len(entry & mach)} machcsl)')
print(f'(c) closure over marked modules: {len(closure)} ({len(closure & mach)} machcsl)')
print(f'entry-read but not closure (must be 0): {len(entry - closure)}')
