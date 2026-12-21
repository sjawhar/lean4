#!/usr/bin/env python3
"""records.py: helpers of tests/lake/tests/usageSetup.

  records.py manifest OUT PATH=MODULE...   writes a source manifest (`SourceManifest`) of the given sources
  records.py swap-deps DIR LIBRARY OUT     copies the library records of DIR to OUT, with LIBRARY's first two deps
                                           swapped, each file named by its bytes' digest again
  records.py loads PLANS MODULE            prints MODULE's planned shared libraries and plugins, by kind and name
"""
import hashlib
import json
import os
import sys


def write_named(out, obj):
    data = (json.dumps(obj, separators=(',', ':'), ensure_ascii=False) + '\n').encode()
    with open(os.path.join(out, hashlib.sha256(data).hexdigest() + '.json'), 'wb') as f:
        f.write(data)


def main(cmd, args):
    if cmd == 'manifest':
        out, entries = args[0], args[1:]
        sources = [{'module': m.split('.'), 'path': p} for p, m in (e.split('=') for e in entries)]
        with open(out, 'w') as f:
            json.dump({'kind': 'SourceManifest', 'sources': sources, 'version': 1}, f, separators=(',', ':'))
        return 0
    if cmd == 'swap-deps':
        src, lib, out = args
        os.makedirs(out, exist_ok=True)
        swapped = 0
        for name in sorted(os.listdir(src)):
            r = json.loads(open(os.path.join(src, name)).read())
            if '.'.join(r['library']['library']) == lib:
                if len(r['deps']) < 2:
                    print(f'UNKNOWN: {lib} has {len(r["deps"])} deps, nothing to swap')
                    return 2
                r['deps'][0], r['deps'][1] = r['deps'][1], r['deps'][0]
                swapped += 1
            write_named(out, r)
        print(f'swapped {swapped}')
        return 0 if swapped == 1 else 2
    if cmd == 'loads':
        plans, mod = args
        p = os.path.join(plans, mod + '.json')
        for m in [json.load(open(p))] if os.path.exists(p) else []:
            if '.'.join(m['module']) == mod:
                for field in ('dynlibs', 'plugins'):
                    names = []
                    for r in m['loads'].get(field, []):
                        names.append('.'.join(r.get('library', r.get('module', ['Lake_shared']))))
                    print(f'{field}: {" ".join(names)}')
                return 0
        print(f'UNKNOWN: no plan of {mod}')
        return 2
    print(f'unknown command {cmd}')
    return 2


if __name__ == '__main__':
    sys.exit(main(sys.argv[1], sys.argv[2:]))
