#!/usr/bin/env python3
"""The usageBookkeeping test's dump and checks of the `.usage` records Lake packed in .lake/build/lib/lean.

  rows.py dump MODULE...
      Prints each MODULE's `readModules` rows, one per line, as `readModules MODULE EXT READ DIGEST`, sorted: the rows the
      cutoff reads, which must be the same with and without the bookkeeping tag (compare this dump across toolchains).
  rows.py check MODULE:EXT:READ,... ...
      Checks that each MODULE's `importBookkeeping` is exactly the listed (EXT, READ) pairs (EXT by its last component),
      and that each of its pairs also has a `readModules` row.
"""
import json
import os
import sys

LIB = os.path.join('.lake', 'build', 'lib', 'lean')


def part(pack_path, tag):
    with open(pack_path, 'rb') as f:
        data = f.read()
    nl = data.index(b'\n')
    words = data[:nl].decode().split(' ')
    assert words[:2] == ['lake-usepack', '1'], words
    off = nl + 1
    for w in words[2:]:
        t, rest = w.split('=', 1)
        if rest == '-':
            continue
        n = int(rest.split(':', 1)[0])
        if t == tag:
            return data[off:off + n]
        off += n
    raise SystemExit(f'{pack_path} has no part {tag}')


def usage(mod):
    return json.loads(part(os.path.join(LIB, *mod.split('.')) + '.usepack', 'u'))


def dotted(n):
    return '.'.join(str(c) for c in n)


def main(argv):
    if argv[0] == 'dump':
        for mod in argv[1:]:
            rows = sorted(f'readModules {mod} {dotted(e)} {dotted(m)} {d}' for e, m, d in usage(mod)['readModules'])
            print('\n'.join(rows) if rows else f'readModules {mod} none')
    elif argv[0] == 'check':
        for spec in argv[1:]:
            mod, pairs = spec.split(':', 1)
            u = usage(mod)
            assert 'importBookkeeping' in u, f'{mod}: the record has no importBookkeeping'
            got = sorted((dotted(e).split('.')[-1], dotted(m)) for e, m in u['importBookkeeping'])
            want = sorted(tuple(p.split(':')) for p in pairs.split(',') if p)
            assert got == want, f'{mod}: importBookkeeping {got}, expected {want}'
            rows = {(dotted(e), dotted(m)) for e, m, _ in u['readModules']}
            for e, m in u['importBookkeeping']:
                assert (dotted(e), dotted(m)) in rows, f'{mod}: {dotted(e)} {dotted(m)} has no readModules row'
            print(f'ok {mod} importBookkeeping {got}')
    else:
        raise SystemExit(f'unknown command {argv[0]}')


if __name__ == '__main__':
    main(sys.argv[1:])
