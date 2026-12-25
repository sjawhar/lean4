#!/usr/bin/env python3
"""parity.py PLANS_DIR CONFIG.json WS_DIR [MODULE...]: compares each module plan (`lake usage-setup`) with the
`setup.json` that Lake's build wrote for the module (WS_DIR/.lake/build/ir/<module path>.setup.json): the same name,
`isModule`, `package?`, options, import slots (each module and its kind: `[[olean]]`, `[[olean, server], [ir.sig,
ir]]` or with the private `.olean` too), and the same shared libraries and plugins, in order, by file name. With
MODULE arguments, only those modules. Prints each difference; exit 0 only when at least one module was compared and
none differs."""
import json
import os
import sys


def dotted(n):
    return '.'.join(n)


def main(plan_path, config_path, ws, only):
    plans = [json.load(open(os.path.join(plan_path, f))) for f in sorted(os.listdir(plan_path))]
    config = json.load(open(config_path))
    lib_names = {(dotted(p['name']), dotted(l['name'])): l['libName']
                 for p in config['packages'] for l in p['libraries']}

    def ref_file(r):
        if r['kind'] == 'shared':
            return f"lib{lib_names[(dotted(r['package']), dotted(r['library']))]}.so"
        if r['kind'] == 'lakeShared':
            return 'libLake_shared.so'
        return f"{r['name']}.so"

    compared, bad = 0, 0
    for m in plans:
        name = dotted(m['module'])
        if only and name not in only:
            continue
        p = os.path.join(ws, '.lake', 'build', 'ir', *m['module'][:-1], m['module'][-1] + '.setup.json')
        if not os.path.exists(p):
            print(f'{name}: no setup.json at {p}')
            bad += 1
            continue
        s = json.load(open(p))
        diffs = []
        if s.get('name') != name:
            diffs.append(f"name {s.get('name')!r}")
        if s.get('isModule') != m['isModule']:
            diffs.append(f"isModule {s.get('isModule')} against {m['isModule']}")
        if s.get('package?', s.get('package')) != m['packageId']:
            diffs.append(f"package {s.get('package?', s.get('package'))!r} against {m['packageId']!r}")
        if s.get('options', {}) != m['options']:
            diffs.append(f"options {s.get('options')} against {m['options']}")
        # each slot kind by the shape of its rows (`PlanSlot.shape`)
        kinds = {(1,): 'legacy', (2, 2): 'module', (3, 2): 'all', (1, 0): 'olean', (1, 2): 'oleanIr',
                 (1, 1): 'oleanIrSig', (0, 2): 'irOnly'}
        # an entry is the parts arrays, or an object with them as `arts` beside its record and its origin; a toolchain
        # module's entry (origin `toolchain`) is no slot of the plan
        rows = lambda v: v['arts'] if isinstance(v, dict) else v
        shape = lambda v: tuple(len(r) for r in rows(v))
        lake_slots = sorted((k, kinds.get(shape(v), f'?{shape(v)}')) for k, v in s.get('importArts', {}).items()
                            if not (isinstance(v, dict) and v.get('origin') == 'toolchain'))
        plan_slots = sorted((dotted(x['module']), x['kind']) for x in m['slots'])
        if lake_slots != plan_slots:
            diffs.append(f'slots {lake_slots} against {plan_slots}')
        if 'refusal' in m['loads']:
            diffs.append(f"loads refused: {m['loads']['refusal']['reason']}")
        else:
            for field in ('dynlibs', 'plugins'):
                # a plugin is an object with its path
                lake = [os.path.basename(x['path'] if isinstance(x, dict) else x) for x in s.get(field, [])]
                planned = [ref_file(r) for r in m['loads'][field]]
                if lake != planned:
                    diffs.append(f'{field} {lake} against {planned}')
        compared += 1
        if diffs:
            bad += 1
            print(f'{name}: ' + '; '.join(diffs))
        else:
            print(f'{name}: same')
    if compared == 0:
        print('UNKNOWN: no module compared')
        return 2
    print(f'compared {compared}, differing {bad}')
    return 1 if bad else 0


if __name__ == '__main__':
    sys.exit(main(sys.argv[1], sys.argv[2], sys.argv[3], set(sys.argv[4:])))
