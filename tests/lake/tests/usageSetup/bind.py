#!/usr/bin/env python3
"""bind.py PLAN.json CONFIG.json WS SYSROOT OUT: writes the setup bindings (`SetupBindings`) of a module plan, as
a binder would: each import slot's files in the layout of Lake's build directory under WS (`.lake/build/lib/lean`), in
the slot's shape; each library shared library in `.lake/build/lib`; Lake's own in SYSROOT/lib/lean. Each module's own shared
library is in `.lake/build/lib/lean`, by its planned name. The fixture has a single package. Exit 2 when the plan cannot be bound here."""
import hashlib
import json
import os
import sys


def main(plan_path, config_path, ws, sysroot, out):
    m = json.load(open(plan_path))
    module = '.'.join(m['module'])
    config = json.load(open(config_path))
    lib_names = {('.'.join(l['name'])): l['libName'] for p in config['packages'] for l in p['libraries']}
    if 'refusal' in m['loads']:
        print(f'UNKNOWN: no bindable plan of {module}')
        return 2
    lib = os.path.join(ws, '.lake', 'build', 'lib', 'lean')
    arts = []
    for s in m['slots']:
        base = os.path.join(lib, *s['module'])
        o, srv, prv, sig, ir = (base + e for e in ('.olean', '.olean.server', '.olean.private', '.ir.sig', '.ir'))
        # each slot kind's rows (`PlanSlot.shape`, `HandedSlot.rows?`)
        paths = {'legacy': [[o]], 'module': [[o, srv], [sig, ir]], 'all': [[o, srv, prv], [sig, ir]],
                 'olean': [[o], []], 'oleanIr': [[o], [sig, ir]], 'oleanIrSig': [[o], [sig]],
                 'irOnly': [[], [sig, ir]]}.get(s['kind'])
        if paths is None:
            raise SystemExit(f"UNKNOWN: {module}'s slot of {s['module']} is of kind {s['kind']}, "
                             "which this binder does not place")
        arts.append({'module': s['module'], 'paths': paths})

    def file(r):
        if r['kind'] == 'shared':
            return os.path.join(ws, '.lake', 'build', 'lib', f"lib{lib_names['.'.join(r['library'])]}.so")
        if r['kind'] == 'lakeShared':
            return os.path.join(sysroot, 'lib', 'lean', 'libLake_shared.so')
        if r['kind'] == 'module':
            return os.path.join(lib, f"{r['name']}.so")
        raise SystemExit(f'UNKNOWN: {module} loads a {r["kind"]} library, which this binder does not place')
    rec = {'kind': 'SetupBindings', 'version': 1, 'importArts': arts,
           'dynlibs': [file(r) for r in m['loads']['dynlibs']], 'plugins': [file(r) for r in m['loads']['plugins']]}
    with open(out, 'w') as f:
        json.dump(rec, f)
    return 0


if __name__ == '__main__':
    sys.exit(main(*sys.argv[1:6]))
